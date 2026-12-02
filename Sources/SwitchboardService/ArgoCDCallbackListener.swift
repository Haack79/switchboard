import Foundation
import SwitchboardCore
import os

/// One login's callback: an HTTP listener on 127.0.0.1 that waits for the browser to come back with the code. It
/// accepts on a thread of its own, so the browser can come back before anyone waits on `result`.
final class ArgoCDCallbackListener: @unchecked Sendable {
  private let fd: Int32
  private let expectedState: String
  private let deadline: Date
  private let outcome = OSAllocatedUnfairLock<Result<String, Error>?>(initialState: nil)
  private let done = DispatchSemaphore(value: 0)
  private let closed = DispatchSemaphore(value: 0)
  /// The connection that `serve` reads now. The accept loop closes it under this lock, so `cancel` never shuts down
  /// a descriptor that the process has reused.
  private let reading = OSAllocatedUnfairLock<Int32?>(initialState: nil)

  /// Binds the port at once, so a port in use throws here.
  init(port: Int, expectedState: String, deadline: Date) throws {
    do {
      fd = try LocalPort.listen(port)
    } catch is LocalPort.InUse {
      throw APIError(
        "127.0.0.1:\(port) is in use, so sbd can't receive the login. Close what holds it (lsof -i :\(port)) and run sb argocd login again"
      )
    }
    self.expectedState = expectedState
    self.deadline = deadline
    let thread = Thread { [self] in acceptLoop() }
    thread.name = "argocd-callback"
    thread.start()
  }

  /// Waits for the code, the login's failure, or the deadline.
  func result() throws -> String {
    done.wait()
    done.signal()
    return try outcome.withLock { $0 }!.get()
  }

  /// Ends the login with the error, unless it already ended, ends a read in progress, and waits up to a second for the
  /// port to close, so a new login can bind it at once.
  func cancel(_ error: Error) {
    finish(.failure(error))
    reading.withLock { client in if let client { shutdown(client, SHUT_RDWR) } }
    if closed.wait(timeout: .now() + 1) == .success { closed.signal() }
  }

  private func finish(_ result: Result<String, Error>) {
    let first = outcome.withLock { o in
      guard o == nil else { return false }
      o = result
      return true
    }
    if first { done.signal() }
  }

  private var finished: Bool { outcome.withLock { $0 != nil } }

  private func acceptLoop() {
    defer {
      close(fd)
      closed.signal()
    }
    while !finished {
      if Date() >= deadline {
        finish(.failure(APIError("the login didn't finish within the time limit. Run sb argocd login again")))
        return
      }
      var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      guard poll(&pfd, 1, 250) == 1 else { continue }
      let client = accept(fd, nil, nil)
      guard client >= 0 else { continue }
      reading.withLock { $0 = client }
      serve(client)
      reading.withLock { current in
        current = nil
        close(client)
      }
    }
  }

  private func serve(_ client: Int32) {
    UnixSocket.configure(client, timeout: 5)
    guard let head = Self.readHead(client) else { return }
    let parts = head.prefix { $0 != "\r" && $0 != "\n" }.split(separator: " ")
    guard parts.count >= 2 else { return reply(client, 400, "Switchboard couldn't read that request.") }
    guard parts[0] == "GET" else { return reply(client, 405, "Switchboard's login takes only GET.") }
    switch ArgoCDCallback.parse(target: String(parts[1]), expectedState: expectedState) {
    case .notCallback:
      reply(client, 404, "Not found.")
    case .stateMismatch:
      reply(client, 400, "This login page doesn't belong to the login that Switchboard started.")
      finish(.failure(APIError("the login's callback had the wrong state, so sbd stopped the login")))
    case .idpError(let message):
      reply(client, 400, "The login failed. See sb argocd login for the reason.")
      finish(.failure(APIError(message)))
    case .code(let code):
      reply(client, 200, "Switchboard is logged in to ArgoCD. You can close this tab.")
      finish(.success(code))
    }
  }

  /// The request line and headers, at most 8 KB.
  private static func readHead(_ client: Int32) -> String? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while data.count < 8192 {
      let n = read(client, &buffer, buffer.count)
      guard n > 0 else { break }
      data.append(contentsOf: buffer[0..<n])
      if data.range(of: Data("\r\n\r\n".utf8)) != nil { break }
    }
    return data.isEmpty ? nil : String(decoding: data, as: UTF8.self)
  }

  private func reply(_ client: Int32, _ status: Int, _ text: String) {
    let reason = [200: "OK", 400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed"][status] ?? "Error"
    let body = "<!doctype html><html><body><p>\(text)</p></body></html>"
    let response =
      "HTTP/1.1 \(status) \(reason)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    try? UnixSocket.write(client, Data(response.utf8))
  }
}
