import Foundation
import SwitchboardCore

/// PostHog's MCP endpoint on 127.0.0.1 for one test. It answers `initialize` with a new `Mcp-Session-Id`, the
/// `notifications/initialized` notification with 202, and a `tools/call` of `exec` with the output of the inner tool
/// that `call --json <tool> <args>` names. It records every request with its headers and body. Each connection gets
/// its own thread, so a held run call does not hold the other requests.
final class FakePostHog: @unchecked Sendable {
  struct Request {
    var method: String
    var path: String
    /// The headers, by lowercased name.
    var headers: [String: String]
    var body: JSON?
    /// The session id that the fake sent in its answer to this initialize.
    var answeredSession: String?

    var rpc: String? { body?["method"]?.string }
    var session: String? { headers["mcp-session-id"] }
    var readOnly: String? { headers["x-posthog-read-only"] }
    var authorization: String? { headers["authorization"] }
    var command: String? { body?["params"]?["arguments"]?["command"]?.string }
    /// The session of the operation that sent this request: the one it carries, or the one its initialize got.
    var operation: String? { session ?? answeredSession }

    var tool: String? { call?.tool }
    var args: JSON? { call?.args }

    private var call: (tool: String, args: JSON?)? {
      guard let command, command.hasPrefix("call --json ") else { return nil }
      let rest = command.dropFirst("call --json ".count)
      guard let space = rest.firstIndex(of: " ") else { return (String(rest), nil) }
      return (String(rest[..<space]), JSON.parse(String(rest[rest.index(after: space)...])))
    }
  }

  struct Reply {
    var status: Int
    var body: String
  }

  static let listTool = "inbox-reports-list"
  static let retrieveTool = "inbox-reports-retrieve"
  static let runTool = "inbox-report-actions-run"

  /// The replies under Tests/SwitchboardCoreTests/Fixtures/selfdriving.
  static let fixtures = Instance.root.appendingPathComponent("Tests/SwitchboardCoreTests/Fixtures/selfdriving").path

  static func recorded(_ name: String) throws -> String {
    try String(contentsOfFile: "\(fixtures)/\(name)", encoding: .utf8)
  }

  /// Where a reply body holds this text, the fake puts the request's Authorization header.
  static let echoAuthorization = "{authorization}"

  private let fd: Int32
  let port: Int
  private let lock = NSLock()
  private var log: [Request] = []
  private var sessions = 0
  private var listOutput: String
  private var runOutput: String
  private var details: [String: String] = [:]
  private let unclaimed: JSON
  private var failure: Reply?
  private var toolFailures: [String: Reply] = [:]
  private var toolErrors: [String: String] = [:]
  private var holding: Set<String> = []
  private var held = 0
  private let gate = DispatchSemaphore(value: 0)
  private var droppingRuns = false
  private var sse = false

  /// It answers the list with list-results.json, a retrieve of any id with report-unclaimed.json under that id, and a
  /// run with run.json, until a test sets other replies.
  init() throws {
    listOutput = try FakePostHog.recorded("list-results.json")
    runOutput = try FakePostHog.recorded("run.json")
    guard let detail = JSON.parse(try FakePostHog.recorded("report-unclaimed.json")) else {
      throw TestError(description: "report-unclaimed.json is not JSON")
    }
    unclaimed = detail
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
        bind(listener, p, len) == 0 && listen(listener, 16) == 0 && getsockname(listener, p, &len) == 0
      }
    }
    guard bound else {
      close(listener)
      throw TestError(description: "can't listen on 127.0.0.1")
    }
    fd = listener
    port = Int(UInt16(bigEndian: addr.sin_port))
    // The thread holds the fake weakly, so deinit closes the socket, which ends the thread's accept.
    Thread.detachNewThread { [weak self] in
      while true {
        let client = accept(listener, nil, nil)
        if client < 0 {
          if errno == EINTR { continue }
          return
        }
        Thread.detachNewThread { [weak self] in
          defer { close(client) }
          self?.handle(client)
        }
      }
    }
  }

  deinit {
    close(fd)
    release()
  }

  /// The URL for config.json's `selfDriving.url`.
  var url: String { "http://127.0.0.1:\(port)/mcp" }

  var requests: [Request] { lock.withLock { log } }

  /// The tools/call requests of the inner tool.
  func calls(of tool: String) -> [Request] { requests.filter { $0.rpc == "tools/call" && $0.tool == tool } }

  var runCalls: [Request] { calls(of: FakePostHog.runTool) }

  /// Every request of the operation whose session is `session`, its initialize included.
  func operation(_ session: String?) -> [Request] { requests.filter { $0.operation == session } }

  // MARK: Replies

  func replyList(_ output: String) { lock.withLock { listOutput = output } }

  func replyRun(_ output: String) { lock.withLock { runOutput = output } }

  /// Answers a retrieve of the id with this output.
  func replyDetail(_ id: String, _ output: String) { lock.withLock { details[id] = output } }

  /// Answers a retrieve of the id with report-unclaimed.json under that id, with `work_state` set to the value, or
  /// left out when it is nil.
  func replyDetail(_ id: String, workState: JSON?) {
    var detail = unclaimed.object ?? [:]
    detail["id"] = .string(id)
    detail["work_state"] = workState
    replyDetail(id, JSON.object(detail).text)
  }

  /// Answers every later request with this status and body.
  func fail(status: Int, body: String) { lock.withLock { failure = Reply(status: status, body: body) } }

  /// Answers every later tools/call of the inner tool with this status and body.
  func fail(tool: String, status: Int, body: String) {
    lock.withLock { toolFailures[tool] = Reply(status: status, body: body) }
  }

  /// Answers every later tools/call of the inner tool with an `isError` result that holds the text.
  func toolError(_ tool: String, _ text: String) { lock.withLock { toolErrors[tool] = text } }

  func clearFailures() {
    lock.withLock {
      failure = nil
      toolFailures = [:]
      toolErrors = [:]
    }
  }

  /// Records each later tools/call of the inner tool and answers it only after `release`.
  func hold(_ tool: String) { lock.withLock { _ = holding.insert(tool) } }

  /// Answers every held call, and holds no later call.
  func release() {
    let count = lock.withLock { () -> Int in
      holding = []
      defer { held = 0 }
      return held
    }
    for _ in 0..<count { gate.signal() }
  }

  /// Records each later run call and closes its connection without an answer.
  func dropRuns() { lock.withLock { droppingRuns = true } }

  /// Sends every later answer that has a body as a text/event-stream.
  func answerWithSSE() { lock.withLock { sse = true } }

  // MARK: HTTP

  private func handle(_ client: Int32) {
    guard var request = read(client) else { return }
    let id = request.body?["id"] ?? .null
    var sessionHeader: String?
    let (answer, hold, drop) = lock.withLock { () -> (Reply?, Bool, Bool) in
      if let failure { return (failure, false, false) }
      switch request.rpc {
      case "initialize":
        sessions += 1
        sessionHeader = "fake-session-\(sessions)"
        let result: JSON = [
          "protocolVersion": "2025-06-18", "capabilities": ["tools": [:]],
          "serverInfo": ["name": "posthog", "version": "fake"],
        ]
        return (Reply(status: 200, body: message(id, result: result)), false, false)
      case "notifications/initialized":
        return (Reply(status: 202, body: ""), false, false)
      case "tools/call":
        let tool = request.tool ?? ""
        if tool == FakePostHog.runTool, droppingRuns { return (nil, false, true) }
        if let reply = toolFailures[tool] { return (reply, false, false) }
        if let text = toolErrors[tool] {
          let result: JSON = ["isError": true, "content": [["type": "text", "text": .string(text)]]]
          return (Reply(status: 200, body: message(id, result: result)), false, false)
        }
        let output: String
        switch tool {
        case FakePostHog.listTool: output = listOutput
        case FakePostHog.retrieveTool:
          let reportId = request.args?["id"]?.string ?? ""
          var detail = unclaimed.object ?? [:]
          detail["id"] = .string(reportId)
          output = details[reportId] ?? JSON.object(detail).text
        case FakePostHog.runTool: output = runOutput
        default: output = "{}"
        }
        let result: JSON = ["content": [["type": "text", "text": .string(output)]]]
        let hold = holding.contains(tool)
        if hold { held += 1 }
        return (Reply(status: 200, body: message(id, result: result)), hold, false)
      default:
        return (Reply(status: 400, body: #"{"error":"unexpected request"}"#), false, false)
      }
    }
    request.answeredSession = sessionHeader
    lock.withLock { log.append(request) }
    if drop { return }
    if hold { gate.wait() }
    guard let answer else { return }
    let body = answer.body.replacingOccurrences(
      of: FakePostHog.echoAuthorization, with: request.authorization ?? "")
    write(client, answer.status, body: body, session: sessionHeader)
  }

  private func message(_ id: JSON, result: JSON) -> String {
    JSON.object(["jsonrpc": "2.0", "id": id, "result": result]).text
  }

  private func read(_ client: Int32) -> Request? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    let separator = Data("\r\n\r\n".utf8)
    var headerEnd: Range<Data.Index>?
    var headers: [String: String] = [:]
    var requestLine = ""
    var length = 0
    while true {
      let n = recv(client, &buffer, buffer.count, 0)
      if n <= 0 { return nil }
      data.append(buffer, count: n)
      if headerEnd == nil, let range = data.range(of: separator) {
        headerEnd = range
        let lines = String(decoding: data[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        requestLine = lines.first ?? ""
        for line in lines.dropFirst() {
          guard let colon = line.firstIndex(of: ":") else { continue }
          headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        length = Int(headers["content-length"] ?? "0") ?? 0
      }
      if let end = headerEnd, data.count - end.upperBound >= length { break }
    }
    let parts = requestLine.split(separator: " ").map(String.init)
    let body = headerEnd.flatMap { JSON.parse(Data(data[$0.upperBound...])) }
    return Request(
      method: parts.first ?? "", path: parts.count > 1 ? parts[1] : "", headers: headers, body: body,
      answeredSession: nil)
  }

  private func write(_ client: Int32, _ status: Int, body: String, session: String?) {
    let streaming = lock.withLock { sse } && !body.isEmpty
    let type = streaming ? "text/event-stream" : "application/json"
    let text = streaming ? "event: message\ndata: \(body)\n\n" : body
    var head = "HTTP/1.1 \(status) Fake\r\nContent-Type: \(type)\r\n"
    if let session { head += "Mcp-Session-Id: \(session)\r\n" }
    head += "Content-Length: \(text.utf8.count)\r\nConnection: close\r\n"
    try? UnixSocket.write(client, Data((head + "\r\n" + text).utf8))
  }
}

/// A stub of /usr/bin/security for config.json's `selfDriving.security`, so no test reads the login Keychain. It
/// appends its arguments to a log beside it, then prints a key or fails as the test sets.
struct FakeSecurity {
  let path: String
  private let callsFile: String

  init(in dir: String, key: String) throws {
    path = "\(dir)/security-stub"
    callsFile = "\(dir)/security-calls.log"
    try answer(key: key)
  }

  /// Prints the key and a newline, as `security find-generic-password -w` does.
  func answer(key: String) throws {
    try write("printf '%s\\n' '\(key)'\nexit 0")
  }

  /// Exits with the status after it prints the text to stdout and stderr.
  func fail(status: Int32, stdout: String = "", stderr: String = "") throws {
    try write("printf '%s' '\(stdout)'\nprintf '%s' '\(stderr)' >&2\nexit \(status)")
  }

  /// The arguments of each run, one line per run.
  var calls: [String] {
    ((try? String(contentsOfFile: callsFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }

  private func write(_ body: String) throws {
    let script = "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '\(callsFile)'\n\(body)\n"
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
  }
}
