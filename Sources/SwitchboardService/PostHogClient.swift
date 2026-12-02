import Foundation
import SwitchboardCore

/// A client for PostHog's MCP endpoint. Each operation opens a fresh MCP session (initialize, then
/// `notifications/initialized`) and makes exactly one `tools/call` of `exec`. Nothing is retried, so a failed run
/// is never sent twice. Every request of one operation shares one deadline: each request's timeout is the time left,
/// and no request is sent once none is left. URLSession's timeout counts only idle time, so the default transport
/// also cancels a request that runs past it.
struct PostHogClient {
  /// Sends a request and answers its status, its headers, and its body. The header names are lowercase, as
  /// `httpRequest` gives them.
  typealias Transport = (URLRequest) throws -> (Int, [String: String], Data)

  let url: URL
  let projectId: Int
  let key: String
  let transport: Transport
  let deadline: TimeInterval

  init(
    url: URL, projectId: Int, key: String,
    transport: @escaping Transport = { try httpRequest($0, limit: $0.timeoutInterval) }, deadline: TimeInterval = 30
  ) {
    self.url = url
    self.projectId = projectId
    self.key = key
    self.transport = transport
    self.deadline = deadline
  }

  /// The `inbox-reports-list` answer for the teams' actionable, unclaimed reports.
  func list(reviewers: [String]) throws -> JSON {
    try operation(
      tool: PostHogMCP.listTool,
      args: [
        "suggested_reviewers": .string(reviewers.joined(separator: ",")), "view": "actionable", "unclaimed": true,
        "sort": "priority", "include_source_metadata": false, "limit": 200,
      ])
  }

  /// The `inbox-reports-retrieve` answer for the report.
  func report(id: String) throws -> JSON {
    try operation(tool: PostHogMCP.retrieveTool, args: ["id": .string(id)])
  }

  /// Starts PostHog's cloud agent on the report, as the inbox's Implement button does.
  func run(id: String) throws -> SelfDrivingRun {
    try SelfDrivingRun.parse(try operation(tool: PostHogMCP.runTool, args: ["id": .string(id), "action": "implement"]))
  }

  /// Calls `tool` through `exec` in a session of its own and returns the tool's output as JSON. Every error it throws
  /// is a `SelfDrivingError` whose message holds no copy of the key.
  func operation(tool: String, args: JSON) throws -> JSON {
    do {
      var mcp = MCPOperation(client: self, tool: tool)
      return try mcp.call(args)
    } catch {
      let error = SelfDrivingError(wrapping: error)
      throw SelfDrivingError(
        code: error.code, message: PostHogMCP.redact(error.message, key: key),
        scopes: error.scopes.map { PostHogMCP.redact($0, key: key) })
    }
  }
}

/// One operation's three requests under one deadline.
private struct MCPOperation {
  let client: PostHogClient
  let tool: String
  let end: Date
  var session: String?

  init(client: PostHogClient, tool: String) {
    self.client = client
    self.tool = tool
    end = Date().addingTimeInterval(client.deadline)
  }

  mutating func call(_ args: JSON) throws -> JSON {
    let (_, headers) = try send(
      MCPClient.request(id: 1, method: "initialize", params: MCPClient.initializeParams), id: 1)
    session = headers["mcp-session-id"]
    _ = try send(MCPClient.initialized, id: nil)
    let command = PostHogMCP.execCommand(tool: tool, args: args)
    let call = MCPClient.request(
      id: 2, method: "tools/call", params: MCPClient.toolCall(name: "exec", arguments: ["command": .string(command)]))
    let (result, _) = try send(call, id: 2)
    let text = MCPClient.text(of: result)
    guard let output = JSON.parse(text) else {
      throw SelfDrivingError(
        code: .other, message: "PostHog's \(tool) answered text that isn't JSON: \(oneLine(text, max: 300))")
    }
    return output
  }

  /// Sends one request and returns the JSON-RPC result, or null for a notification. The body is redacted before it is
  /// read, so no error text holds the key.
  private func send(_ message: JSON, id: Int?) throws -> (JSON, [String: String]) {
    let left = end.timeIntervalSinceNow
    guard left > 0 else {
      throw SelfDrivingError(code: .other, message: "PostHog did not answer within \(Int(client.deadline)) s")
    }
    var request = URLRequest(url: client.url, timeoutInterval: left)
    request.httpMethod = "POST"
    for (name, value) in PostHogMCP.headers(key: client.key, projectId: client.projectId, tool: tool, session: session)
    {
      request.setValue(value, forHTTPHeaderField: name)
    }
    request.httpBody = Data(message.text.utf8)
    let status: Int
    let headers: [String: String]
    let data: Data
    do {
      (status, headers, data) = try client.transport(request)
    } catch {
      throw SelfDrivingError(code: .other, message: "the request to PostHog failed: \(error.localizedDescription)")
    }
    let body = PostHogMCP.redact(String(decoding: data, as: UTF8.self), key: client.key)
    guard (200..<300).contains(status) else { throw PostHogMCP.classify(status: status, text: body) }
    guard let id else { return (.null, headers) }
    return (try PostHogMCP.reply(body: Data(body.utf8), contentType: headers["content-type"], id: id), headers)
  }
}

/// The PostHog key in the login Keychain.
enum PostHogKey {
  /// Runs `<security> find-generic-password -s switchboard-posthog -w` and returns the trimmed key. No error holds
  /// what the program printed to stdout.
  static func read(security: String) throws -> String {
    let noKey = SelfDrivingError(
      code: .noKey, message: "The login Keychain has no PostHog key (item \(SelfDriving.keychainService))")
    let (read, timedOut) = Keychain.genericPassword(service: SelfDriving.keychainService, security: security)
    if timedOut { throw SelfDrivingError(code: .other, message: "\(security) did not answer within 10 s") }
    switch read {
    case .cannotRun(let error):
      throw SelfDrivingError(code: .other, message: "can't run \(security): \(error.localizedDescription)")
    case .found(let stdout):
      let key = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !key.isEmpty else { throw noKey }
      return key
    case .notFound:
      throw noKey
    case .failed(let reason, let stdout):
      let key = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      throw SelfDrivingError(code: .other, message: oneLine(PostHogMCP.redact(reason, key: key), max: 300))
    }
  }
}
