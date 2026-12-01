import Foundation

/// The pure parts of sbd's client for PostHog's MCP endpoint: the headers, the `exec` command, reply parsing, and
/// the error classifier.
public enum PostHogMCP {
  /// The tools that change PostHog data. An operation of any other tool sends `x-posthog-read-only: true`.
  public static let writeTools: Set<String> = ["inbox-report-actions-run"]

  /// Whether an operation of the tool sends the read-only header. Only an exact member of `writeTools` doesn't.
  public static func readOnly(tool: String) -> Bool { !writeTools.contains(tool) }

  /// The command of the `exec` tool that calls `tool`. The arguments are compact JSON, so the command is one line,
  /// as `exec` requires.
  public static func execCommand(tool: String, args: JSON) -> String { "call --json \(tool) \(args.text)" }

  /// The headers of every request of an operation of `tool`. `session` is the `Mcp-Session-Id` that initialize
  /// answered, or nil for initialize itself.
  public static func headers(key: String, projectId: Int, tool: String, session: String?) -> [String: String] {
    var headers = [
      "Authorization": "Bearer \(key)",
      "x-posthog-project-id": "\(projectId)",
      "Accept": "application/json, text/event-stream",
      "Content-Type": "application/json",
      // The server otherwise picks a mode from the client's name, and only the cli mode has `exec`.
      "x-posthog-mcp-mode": "cli",
    ]
    if readOnly(tool: tool) { headers["x-posthog-read-only"] = "true" }
    if let session { headers["Mcp-Session-Id"] = session }
    return headers
  }

  /// The `result` of the JSON-RPC answer whose id is `id`. A `text/event-stream` body is read as server-sent
  /// events, and any other body as JSON. A JSON-RPC error or an `isError` tool result throws a classified error.
  public static func reply(body: Data, contentType: String?, id: Int) throws -> JSON {
    let message: JSON?
    if contentType?.lowercased().hasPrefix("text/event-stream") == true {
      var parser = SSEParser()
      // The second feed ends a last event that has no blank line after it.
      let events = parser.feed(body) + parser.feed(Data("\n\n".utf8))
      message = events.lazy.compactMap { JSON.parse($0.data) }.first { $0["id"]?.int == id }
    } else {
      message = JSON.parse(body).flatMap { $0["id"]?.int == id || $0["error"] != nil ? $0 : nil }
    }
    guard let message, message.object != nil else {
      throw SelfDrivingError(
        code: .other,
        message: "PostHog's answer is not JSON-RPC: \(oneLine(String(decoding: body, as: UTF8.self), max: 300))")
    }
    if let error = message["error"] {
      throw classify(status: 200, text: error["message"]?.string ?? error.text)
    }
    guard let result = message["result"] else {
      throw SelfDrivingError(code: .other, message: "PostHog's answer has no result")
    }
    if result["isError"]?.bool == true { throw classify(status: 200, text: text(of: result)) }
    return result
  }

  /// The text blocks of a tool result, joined.
  public static func text(of result: JSON) -> String {
    (result["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
  }

  /// The error for an answer with this HTTP status and text. Text that names a missing scope is a `scope` error at
  /// any status.
  public static func classify(status: Int, text: String) -> SelfDrivingError {
    let excerpt = oneLine(text, max: 300)
    if text.contains("missing the required scope") {
      let names = scopes(in: text)
      return SelfDrivingError(
        code: .scope,
        message:
          "The PostHog key is missing the scope(s) \(names.joined(separator: ", ")). Add them to the key: \(SelfDriving.keyScopes)",
        scopes: names)
    }
    switch status {
    case 401, 403:
      return SelfDrivingError(code: .refused, message: "PostHog refused the key (HTTP \(status)): \(excerpt)")
    case 200..<300: return SelfDrivingError(code: .other, message: "PostHog: \(excerpt)")
    default: return SelfDrivingError(code: .other, message: "PostHog answered HTTP \(status): \(excerpt)")
    }
  }

  /// The scope names in PostHog's text: the comma-separated list after "scope(s): " up to the next period.
  public static func scopes(in text: String) -> [String] {
    guard let start = text.range(of: "scope(s): ")?.upperBound else { return [] }
    let rest = text[start...]
    let list = rest[..<(rest.firstIndex(of: ".") ?? rest.endIndex)]
    return list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  /// The text with every copy of the key replaced by `[key]`.
  public static func redact(_ text: String, key: String) -> String {
    key.isEmpty ? text : text.replacingOccurrences(of: key, with: "[key]")
  }
}
