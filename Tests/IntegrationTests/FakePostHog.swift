import Foundation
import SwitchboardCore

/// PostHog's MCP endpoint and the REST routes that self-driving setup reads, on 127.0.0.1 for one test. It answers
/// `initialize` with a new `Mcp-Session-Id`, the `notifications/initialized` notification with 202, and a `tools/call`
/// of `exec` with the output of the inner tool that `call --json <tool> <args>` names. A GET of a REST route answers as
/// PostHog's REST API does. Its list routes page by `limit` and `offset`. It records every request with its headers and
/// body. Each connection gets its own thread, so a held run call does not hold the other requests.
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

    /// The path without its query.
    var pathOnly: String { String(path.split(separator: "?", maxSplits: 1).first ?? "") }
    /// The query's values by name.
    var query: [String: String] {
      guard let q = path.split(separator: "?", maxSplits: 1).dropFirst().first else { return [:] }
      var values: [String: String] = [:]
      for pair in q.split(separator: "&") {
        let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        values[String(kv[0])] = kv.count > 1 ? String(kv[1]).removingPercentEncoding ?? String(kv[1]) : ""
      }
      return values
    }
    /// The REST route of a GET, or nil for any other request.
    var route: Route? { method == "GET" ? Route(path: pathOnly) : nil }
    /// The organization id in the path of a list route.
    var organization: String? {
      guard route?.isOrganization == true else { return nil }
      return String(pathOnly.split(separator: "/")[2])
    }
    /// The project id in the path of the project route.
    var projectId: Int? {
      guard route == .project else { return nil }
      return Int(pathOnly.split(separator: "/")[2])
    }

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

  /// A REST route of PostHog's API that self-driving setup reads.
  enum Route: String, CaseIterable, Sendable {
    case currentKey, projects, members, project

    /// PostHog refuses these routes to a key that is limited to projects.
    var isOrganization: Bool { self == .projects || self == .members }

    init?(path: String) {
      if path == "/api/personal_api_keys/@current/" {
        self = .currentKey
        return
      }
      let parts = path.split(separator: "/", omittingEmptySubsequences: false)
      if parts.count == 5, parts[1] == "api", parts[2] == "projects", Int(parts[3]) != nil, parts[4] == "" {
        self = .project
        return
      }
      guard parts.count == 6, parts[0] == "", parts[1] == "api", parts[2] == "organizations", parts[5] == "" else {
        return nil
      }
      switch parts[4] {
      case "projects": self = .projects
      case "members": self = .members
      default: return nil
      }
    }
  }

  /// The organization that the key's `current_organization_id` names.
  static let orgId = "0190f3a2-6b1c-7d4e-8f00-1a2b3c4d5e6f"
  static let otherOrgId = "0190f3a2-6b1c-7d4e-8f00-00000000000b"
  /// The key owner, Ada Lovelace.
  static let ownerUUID = "0193aaaa-0000-7000-8000-000000000001"
  static let ownerDistinctId = "ada-distinct-id"
  /// Grace Hopper, a member who isn't the key owner.
  static let memberUUID = "01991b99-37a2-0000-f5df-b09b03210908"
  /// Barbara Liskov, another member.
  static let otherMemberUUID = "0179f65d-1090-0000-2a9c-4e8901b967bb"
  static let requiredScopes = PostHogScopes.required

  /// A row of `/api/organizations/{id}/members/`.
  static func memberRow(_ uuid: String, first: String, last: String, email: String, distinct: String? = nil) -> JSON {
    [
      "id": .string(UUID().uuidString.lowercased()), "level": 1, "joined_at": "2026-01-01T00:00:00Z",
      "user": [
        "uuid": .string(uuid), "distinct_id": .string(distinct ?? "distinct-\(uuid)"), "first_name": .string(first),
        "last_name": .string(last), "email": .string(email),
      ],
    ]
  }

  /// The members in PostHog's order, which is not sorted by name.
  static let defaultMembers: [JSON] = [
    memberRow(memberUUID, first: "Grace", last: "Hopper", email: "grace@example.com"),
    memberRow(ownerUUID, first: "Ada", last: "Lovelace", email: "ada@example.com", distinct: ownerDistinctId),
    memberRow(otherMemberUUID, first: "Barbara", last: "Liskov", email: "barbara@example.com"),
  ]

  static let defaultProjects: [JSON] = [["id": 7, "name": "Flags"], ["id": 2, "name": "Default project"]]

  /// `/api/personal_api_keys/@current/` for a key with the four scopes and no scoped teams or organizations.
  static let defaultCurrentKey: JSON = [
    "id": "0193bbbb-0000-7000-8000-000000000001", "label": "Switchboard test", "mask_value": "phx_...d0",
    "scopes": .array(requiredScopes.map(JSON.string)), "scoped_teams": [], "scoped_organizations": [],
    "user_distinct_id": .string(ownerDistinctId), "current_organization_id": .string(orgId), "current_team_id": 2,
    "created_at": "2026-12-01T10:00:00Z", "last_used_at": .null,
  ]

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
  private var currentKey = FakePostHog.defaultCurrentKey
  private var projectRows = FakePostHog.defaultProjects
  /// Answers the projects route with a bare array, which ignores `limit` and `offset`.
  private var projectsBare = false
  private var memberRows = FakePostHog.defaultMembers
  /// When set, every members page holds one new member and this `next`.
  private var membersForever: String?
  /// When set, the first members page carries this `next` in place of the one the fake builds.
  private var membersFirstNext: JSON?
  private var routeFailures: [Route: Reply] = [:]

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

  /// The URL for config.json's `selfDriving.appURL`, where the REST routes answer.
  var appURL: String { "http://127.0.0.1:\(port)" }

  var requests: [Request] { lock.withLock { log } }

  /// The tools/call requests of the inner tool.
  func calls(of tool: String) -> [Request] { requests.filter { $0.rpc == "tools/call" && $0.tool == tool } }

  var runCalls: [Request] { calls(of: FakePostHog.runTool) }

  /// The GETs of the REST route.
  func restCalls(_ route: Route) -> [Request] { requests.filter { $0.route == route } }

  /// Every GET, whatever its path.
  var gets: [Request] { requests.filter { $0.method == "GET" } }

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
      routeFailures = [:]
    }
  }

  // MARK: REST replies

  /// Answers `@current` with the default key's fields, changed by `changes`. A null value stays null.
  func replyCurrentKey(_ changes: [String: JSON]) {
    lock.withLock {
      var fields = FakePostHog.defaultCurrentKey.object ?? [:]
      for (name, value) in changes { fields[name] = value }
      currentKey = .object(fields)
    }
  }

  /// Answers the projects route with these rows, paged, or as a bare array.
  func replyProjects(_ rows: [JSON], bare: Bool = false) {
    lock.withLock {
      projectRows = rows
      projectsBare = bare
    }
  }

  /// Answers the members route with these rows, paged by `limit` and `offset`.
  func replyMembers(_ rows: [JSON]) { lock.withLock { memberRows = rows } }

  /// Answers every members page with one new member and this `next`, so the list never ends.
  func replyMembersForever(next: String) { lock.withLock { membersForever = next } }

  /// Puts this `next` on the first members page, whatever the rows hold.
  func replyMembersFirstNext(_ next: JSON) { lock.withLock { membersFirstNext = next } }

  /// Answers every later GET of the route with this status and body.
  func fail(_ route: Route, status: Int, body: String) {
    lock.withLock { routeFailures[route] = Reply(status: status, body: body) }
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
      if request.method == "GET" {
        guard let route = request.route else {
          return (Reply(status: 404, body: #"{"type":"invalid_request","detail":"Not found."}"#), false, false)
        }
        return (restReply(route, request), false, false)
      }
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

  /// The REST answer. The caller holds the lock.
  private func restReply(_ route: Route, _ request: Request) -> Reply {
    if let reply = routeFailures[route] { return reply }
    // PostHog answers a key that is limited to projects only on project routes.
    let scopedTeams = PostHogKeyFacts(posthog: currentKey).scopedTeams
    if !scopedTeams.isEmpty, route.isOrganization {
      return Reply(
        status: 403, body: #"{"detail":"API keys with scoped projects are only supported on project-based endpoints."}"#
      )
    }
    switch route {
    case .project:
      let id = request.projectId ?? 0
      if !scopedTeams.isEmpty && !scopedTeams.contains(id) {
        return Reply(
          status: 403, body: #"{"detail":"API key does not have access to the requested project: ID \#(id)."}"#)
      }
      guard let row = projectRows.first(where: { $0["id"]?.int == id }) else {
        return Reply(status: 404, body: #"{"detail":"Not found."}"#)
      }
      return Reply(status: 200, body: row.text)
    case .currentKey:
      return Reply(status: 200, body: currentKey.text)
    case .projects:
      if projectsBare { return Reply(status: 200, body: JSON.array(projectRows).text) }
      return page(projectRows, request, firstNext: nil)
    case .members:
      if let next = membersForever {
        let offset = Int(request.query["offset"] ?? "") ?? 0
        let uuid = String(format: "0193dddd-0000-7000-8000-%012d", offset)
        let row = FakePostHog.memberRow(uuid, first: "Member", last: "\(offset)", email: "m\(offset)@example.com")
        return Reply(status: 200, body: JSON.object(["next": .string(next), "results": [row]]).text)
      }
      return page(memberRows, request, firstNext: membersFirstNext)
    }
  }

  /// One page of `rows` by the request's `limit` and `offset`, with a `next` that names the following page.
  private func page(_ rows: [JSON], _ request: Request, firstNext: JSON?) -> Reply {
    let limit = max(1, Int(request.query["limit"] ?? "") ?? 100)
    let offset = max(0, Int(request.query["offset"] ?? "") ?? 0)
    let slice = offset < rows.count ? Array(rows[offset..<min(rows.count, offset + limit)]) : []
    var next: JSON =
      offset + limit < rows.count
      ? .string("\(appURL)\(request.pathOnly)?limit=\(limit)&offset=\(offset + limit)") : .null
    if offset == 0, let firstNext { next = firstNext }
    let body: JSON = ["count": .number(Double(rows.count)), "next": next, "previous": .null, "results": .array(slice)]
    return Reply(status: 200, body: body.text)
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
