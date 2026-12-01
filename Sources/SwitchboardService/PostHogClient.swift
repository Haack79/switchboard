import Foundation
import SwitchboardCore

/// A client for PostHog's MCP endpoint. Each operation opens a fresh MCP session (initialize, then
/// `notifications/initialized`) and makes exactly one `tools/call` of `exec`. Nothing is retried, so a failed run
/// is never sent twice. Every request of one operation shares one deadline: each request's timeout is the time left,
/// and no request is sent once none is left. URLSession's timeout counts only idle time, so the default transport
/// also cancels a request that runs past it.
struct PostHogClient {
  typealias Transport = (URLRequest) throws -> (Int, [String: String], Data)

  static let listTool = "inbox-reports-list"
  static let retrieveTool = "inbox-reports-retrieve"
  static let runTool = "inbox-report-actions-run"

  let url: URL
  let projectId: Int
  /// Called once per operation, before its first request.
  let key: () throws -> String
  let transport: Transport
  let deadline: TimeInterval

  init(
    url: URL, projectId: Int, key: @escaping () throws -> String,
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
      tool: Self.listTool,
      args: [
        "suggested_reviewers": .string(reviewers.joined(separator: ",")), "view": "actionable", "unclaimed": true,
        "sort": "priority", "include_source_metadata": false, "limit": 200,
      ])
  }

  /// The `inbox-reports-retrieve` answer for the report.
  func report(id: String) throws -> JSON {
    try operation(tool: Self.retrieveTool, args: ["id": .string(id)])
  }

  /// Starts PostHog's cloud agent on the report, as the inbox's Implement button does.
  func run(id: String) throws -> SelfDrivingRun {
    let answer = try operation(tool: Self.runTool, args: ["id": .string(id), "action": "implement"])
    do {
      return try SelfDrivingRun.parse(answer)
    } catch {
      throw SelfDrivingError(code: .other, message: "\(error)")
    }
  }

  /// Calls `tool` through `exec` in a session of its own and returns the tool's output as JSON. Every error it throws
  /// is a `SelfDrivingError` whose message holds no copy of the key.
  func operation(tool: String, args: JSON) throws -> JSON {
    let key: String
    do {
      key = try self.key()
    } catch let error as SelfDrivingError {
      throw error
    } catch {
      throw SelfDrivingError(code: .other, message: "can't read the PostHog key: \(error)")
    }
    do {
      var mcp = MCPOperation(client: self, key: key, tool: tool)
      return try mcp.call(args)
    } catch let error as SelfDrivingError {
      throw SelfDrivingError(
        code: error.code, message: PostHogMCP.redact(error.message, key: key),
        scopes: error.scopes.map { PostHogMCP.redact($0, key: key) })
    } catch {
      throw SelfDrivingError(
        code: .other,
        message: PostHogMCP.redact("the request to PostHog failed: \(error.localizedDescription)", key: key))
    }
  }
}

/// One operation's three requests under one deadline.
private struct MCPOperation {
  let client: PostHogClient
  let key: String
  let tool: String
  let end: Date
  var session: String?

  init(client: PostHogClient, key: String, tool: String) {
    self.client = client
    self.key = key
    self.tool = tool
    end = Date().addingTimeInterval(client.deadline)
  }

  mutating func call(_ args: JSON) throws -> JSON {
    let initialize: JSON = [
      "jsonrpc": "2.0", "id": 1, "method": "initialize",
      "params": [
        "protocolVersion": .string(MCPToolServer.protocolVersion), "capabilities": [:],
        "clientInfo": ["name": "sbd", "version": "1"],
      ],
    ]
    let (_, headers) = try send(initialize, id: 1)
    session = headers.first { $0.key.lowercased() == "mcp-session-id" }?.value
    _ = try send(["jsonrpc": "2.0", "method": "notifications/initialized"], id: nil)
    let command = PostHogMCP.execCommand(tool: tool, args: args)
    let call: JSON = [
      "jsonrpc": "2.0", "id": 2, "method": "tools/call",
      "params": ["name": "exec", "arguments": ["command": .string(command)]],
    ]
    let (result, _) = try send(call, id: 2)
    let text = PostHogMCP.text(of: result)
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
    for (name, value) in PostHogMCP.headers(key: key, projectId: client.projectId, tool: tool, session: session) {
      request.setValue(value, forHTTPHeaderField: name)
    }
    request.httpBody = Data(message.text.utf8)
    let (status, headers, data) = try client.transport(request)
    let body = PostHogMCP.redact(String(decoding: data, as: UTF8.self), key: key)
    guard (200..<300).contains(status) else { throw PostHogMCP.classify(status: status, text: body) }
    guard let id else { return (.null, headers) }
    let contentType = headers.first { $0.key.lowercased() == "content-type" }?.value
    return (try PostHogMCP.reply(body: Data(body.utf8), contentType: contentType, id: id), headers)
  }
}

/// The PostHog key in the login Keychain.
enum PostHogKey {
  /// The exit status of `security find-generic-password` when no item matches.
  private static let itemNotFound: Int32 = 44

  /// Runs `<security> find-generic-password -s switchboard-posthog -w` and returns the trimmed key. No error holds
  /// what the program printed to stdout.
  static func read(security: String) throws -> String {
    let r: CommandResult
    do {
      r = try runCommand(security, ["find-generic-password", "-s", SelfDriving.keychainService, "-w"], timeout: 10)
    } catch {
      throw SelfDrivingError(code: .other, message: "can't run \(security): \(error.localizedDescription)")
    }
    let key = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    if r.timedOut {
      throw SelfDrivingError(code: .other, message: "\(security) did not answer within 10 s")
    }
    if r.status == itemNotFound || (r.status == 0 && key.isEmpty) {
      throw SelfDrivingError(
        code: .noKey, message: "The login Keychain has no PostHog key (item \(SelfDriving.keychainService))")
    }
    guard r.status == 0 else {
      let stderr = PostHogMCP.redact(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines), key: key)
      throw SelfDrivingError(
        code: .other, message: "\(security) exited with status \(r.status): \(oneLine(stderr, max: 300))")
    }
    return key
  }
}
