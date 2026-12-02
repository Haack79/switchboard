import Foundation
import SwitchboardCore

/// Sends the requests of one PostHog operation under one deadline. Each request's timeout is the time left. It sends no
/// request once no time is left. URLSession's timeout counts only idle time, so the default transport also cancels a
/// request that runs past it. No body or error it returns holds the key.
struct PostHogHTTP {
  /// Sends a request and answers its status, its headers, and its body. The header names are lowercase, as
  /// `httpRequest` gives them.
  typealias Transport = (URLRequest) throws -> (Int, [String: String], Data)

  /// The real network. It cancels a request at the request's timeout.
  static let live: Transport = { try httpRequest($0, limit: $0.timeoutInterval) }

  let key: String
  let transport: Transport
  /// The seconds that all of the operation's requests share.
  let deadline: TimeInterval
  let end: Date

  init(key: String, transport: @escaping Transport, deadline: TimeInterval) {
    self.key = key
    self.transport = transport
    self.deadline = deadline
    end = Date().addingTimeInterval(deadline)
  }

  /// Sends the request with the time left as its timeout. It redacts the body before the caller reads it.
  func send(_ request: URLRequest) throws -> (status: Int, headers: [String: String], body: String) {
    let left = end.timeIntervalSinceNow
    guard left > 0 else {
      throw SelfDrivingError(code: .other, message: "PostHog did not answer within \(Int(deadline)) s")
    }
    var request = request
    request.timeoutInterval = left
    let status: Int
    let headers: [String: String]
    let data: Data
    do {
      (status, headers, data) = try transport(request)
    } catch {
      throw SelfDrivingError(
        code: .other,
        message: "the request to PostHog failed: \(PostHogMCP.redact(error.localizedDescription, key: key))")
    }
    return (status, headers, PostHogMCP.redact(String(decoding: data, as: UTF8.self), key: key))
  }
}
