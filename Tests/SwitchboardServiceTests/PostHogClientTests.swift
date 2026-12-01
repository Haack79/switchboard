import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .appendingPathComponent("SwitchboardCoreTests/Fixtures/selfdriving")

private func fixture(_ name: String) throws -> String {
  try String(contentsOf: fixtures.appendingPathComponent(name), encoding: .utf8)
}

private let fakeKey = "phx_FAKEKEY_9f3c2e7a"
private let reviewers = ["01991b99-37a2-0000-f5df-b09b03210908", "0179f65d-1090-0000-2a9c-4e8901b967bb"]
private let reportId = "0a1b2c3d-0000-4000-8000-000000000001"
private let listTool = "inbox-reports-list"
private let retrieveTool = "inbox-reports-retrieve"
private let runTool = "inbox-report-actions-run"
/// No request leaves the process, because the transport is a fake. The port is still one that nothing listens on.
private let endpoint = URL(string: "http://127.0.0.1:9/mcp")!

private let missingScopeText =
  #"Tool "inbox-report-actions-run" exists, but this MCP connection is missing the required scope(s): inbox:write, task:write. Create a personal API key with these scopes and connect again."#

/// Sleeps as URLSession waits for a server that stalls: for the stall, or until the request's timeout, when it
/// throws as URLSession does.
private func stall(_ seconds: TimeInterval, _ request: URLRequest) throws {
  Thread.sleep(forTimeInterval: max(0, min(seconds, request.timeoutInterval)))
  if seconds > request.timeoutInterval { throw URLError(.timedOut) }
}

/// The transport of PostHogClient, as PostHog's MCP endpoint answers. It records every request with the time it
/// arrived. initialize answers with a new session id, the notification with 202, and a tools/call of `exec` with
/// the text that `outputs` holds for the inner tool.
final class RecordingTransport: @unchecked Sendable {
  typealias Answer = (Int, [String: String], Data)

  struct Sent {
    var request: URLRequest
    var at: Date
    var body: JSON?

    var method: String? { body?["method"]?.string }
    func header(_ name: String) -> String? { request.value(forHTTPHeaderField: name) }
    var command: String? { body?["params"]?["arguments"]?["command"]?.string }

    /// The inner tool and its arguments, from `call --json <tool> <args>`.
    var call: (tool: String, args: JSON?)? {
      guard let command, command.hasPrefix("call --json ") else { return nil }
      let rest = command.dropFirst("call --json ".count)
      guard let space = rest.firstIndex(of: " ") else { return (String(rest), nil) }
      return (String(rest[..<space]), JSON.parse(String(rest[rest.index(after: space)...])))
    }
  }

  private let lock = NSLock()
  private var log: [Sent] = []
  private var sessions = 0
  /// The tool output that a tools/call answers with, by inner tool.
  var outputs: [String: String]
  /// Answers a request in place of the usual answer. It returns nil to answer as usual.
  var override: ((Sent) throws -> Answer?)?
  /// Sends every answer with a body as a text/event-stream.
  var sse = false

  init() throws {
    outputs = [
      listTool: try fixture("list-results.json"), retrieveTool: try fixture("report-unclaimed.json"),
      runTool: try fixture("run.json"),
    ]
  }

  var sent: [Sent] { lock.withLock { log } }
  var calls: [Sent] { sent.filter { $0.method == "tools/call" } }

  func send(_ request: URLRequest) throws -> Answer {
    let sent = Sent(request: request, at: Date(), body: request.httpBody.flatMap { JSON.parse($0) })
    lock.withLock { log.append(sent) }
    if let answer = try override?(sent) { return answer }
    return standard(sent)
  }

  func standard(_ sent: Sent) -> Answer {
    let id = sent.body?["id"] ?? .null
    switch sent.method {
    case "initialize":
      let session = lock.withLock { () -> String in
        sessions += 1
        return "sess-\(sessions)"
      }
      let result: JSON = [
        "protocolVersion": "2025-06-18", "capabilities": ["tools": [:]],
        "serverInfo": ["name": "posthog", "version": "test"],
      ]
      return answer(["jsonrpc": "2.0", "id": id, "result": result], headers: ["mcp-session-id": session])
    case "notifications/initialized":
      return (202, [:], Data())
    case "tools/call":
      let text = sent.call.flatMap { outputs[$0.tool] } ?? "{}"
      let result: JSON = ["content": [["type": "text", "text": .string(text)]]]
      return answer(["jsonrpc": "2.0", "id": id, "result": result])
    default:
      return (400, ["content-type": "application/json"], Data(#"{"error":"unexpected"}"#.utf8))
    }
  }

  func answer(_ message: JSON, status: Int = 200, headers: [String: String] = [:]) -> Answer {
    if sse {
      let body = "event: message\ndata: \(message.text)\n\n"
      return (status, headers.merging(["content-type": "text/event-stream"]) { $1 }, Data(body.utf8))
    }
    return (status, headers.merging(["content-type": "application/json"]) { $1 }, Data(message.text.utf8))
  }
}

private func client(
  _ transport: RecordingTransport, deadline: TimeInterval = 30, key: @escaping () throws -> String = { fakeKey }
) -> PostHogClient {
  PostHogClient(url: endpoint, projectId: 2, key: key, transport: transport.send, deadline: deadline)
}

private func thrown(_ body: () throws -> Void) -> Error? {
  do {
    try body()
    return nil
  } catch {
    return error
  }
}

/// Every text an error offers to a log line, an op reply, or `sb`.
private func texts(_ error: Error) -> [String] {
  var all = ["\(error)", String(describing: error), String(reflecting: error), error.localizedDescription]
  if let e = error as? SelfDrivingError { all.append(e.message) }
  return all
}

// MARK: - The read-only header

/// Risk 1: the header is absent on every request of an operation if and only if the operation's tool is exactly the
/// write tool. Each operation sends initialize, the notification, and one call.
@Suite struct PostHogClientReadOnlyGuardTests {
  @Test func aListSaysReadOnlyOnAllThreeRequests() throws {
    let t = try RecordingTransport()

    _ = try client(t).list(reviewers: reviewers)

    #expect(t.sent.map(\.method) == ["initialize", "notifications/initialized", "tools/call"])
    #expect(t.sent.map { $0.header("x-posthog-read-only") } == ["true", "true", "true"])
    #expect(t.calls.first?.call?.tool == listTool)
  }

  @Test func aRetrieveSaysReadOnlyOnAllThreeRequests() throws {
    let t = try RecordingTransport()

    _ = try client(t).report(id: reportId)

    #expect(t.sent.map(\.method) == ["initialize", "notifications/initialized", "tools/call"])
    #expect(t.sent.map { $0.header("x-posthog-read-only") } == ["true", "true", "true"])
    #expect(t.calls.first?.call?.tool == retrieveTool)
  }

  @Test func aRunLeavesOutTheReadOnlyHeaderOnAllThreeRequests() throws {
    let t = try RecordingTransport()

    _ = try client(t).run(id: reportId)

    #expect(t.sent.map(\.method) == ["initialize", "notifications/initialized", "tools/call"])
    #expect(t.sent.allSatisfy { $0.header("x-posthog-read-only") == nil })
    #expect(t.calls.first?.call?.tool == runTool)
  }

  @Test(arguments: [
    listTool, retrieveTool, "inbox-report-actions-run ", " inbox-report-actions-run", "INBOX-REPORT-ACTIONS-RUN",
    "inbox-report-actions-list", "inbox-report-actions-run-x", "inbox-report-artefacts-create",
  ])
  func anOperationOfAnyOtherToolSaysReadOnlyOnAllThreeRequests(_ tool: String) throws {
    let t = try RecordingTransport()

    _ = try? client(t).operation(tool: tool, args: ["id": .string(reportId)])

    #expect(t.sent.count == 3)
    #expect(t.sent.allSatisfy { $0.header("x-posthog-read-only") == "true" }, "\(tool)")
  }

  @Test func anOperationOfTheWriteToolLeavesOutTheHeaderOnAllThreeRequests() throws {
    let t = try RecordingTransport()

    _ = try client(t).operation(tool: runTool, args: ["id": .string(reportId), "action": "implement"])

    #expect(t.sent.count == 3)
    #expect(t.sent.allSatisfy { $0.header("x-posthog-read-only") == nil })
  }
}

// MARK: - Request shape

@Suite struct PostHogClientRequestTests {
  @Test func everyRequestIsAPOSTToTheEndpoint() throws {
    let t = try RecordingTransport()

    _ = try client(t).list(reviewers: reviewers)

    #expect(t.sent.map { $0.request.httpMethod } == ["POST", "POST", "POST"])
    #expect(t.sent.allSatisfy { $0.request.url == endpoint })
  }

  @Test func everyRequestCarriesTheKeyTheProjectTheModeAndTheContentTypes() throws {
    let t = try RecordingTransport()

    _ = try client(t).list(reviewers: reviewers)

    for s in t.sent {
      #expect(s.header("Authorization") == "Bearer \(fakeKey)", "\(s.method ?? "")")
      #expect(s.header("x-posthog-project-id") == "2", "\(s.method ?? "")")
      #expect(s.header("x-posthog-mcp-mode") == "cli", "\(s.method ?? "")")
      #expect(s.header("Accept") == "application/json, text/event-stream", "\(s.method ?? "")")
      #expect(s.header("Content-Type") == "application/json", "\(s.method ?? "")")
    }
  }

  @Test func theNotificationAndTheCallCarryTheSessionThatInitializeAnswered() throws {
    let t = try RecordingTransport()

    _ = try client(t).list(reviewers: reviewers)

    #expect(t.sent.map { $0.header("Mcp-Session-Id") } == [nil, "sess-1", "sess-1"])
  }

  @Test func theNotificationHasNoId() throws {
    let t = try RecordingTransport()

    _ = try client(t).list(reviewers: reviewers)

    let notification = try #require(t.sent.first { $0.method == "notifications/initialized" })
    #expect(notification.body?["id"] == nil)
  }

  @Test func theCallIsTheExecToolWithOneCommand() throws {
    let t = try RecordingTransport()

    _ = try client(t).list(reviewers: reviewers)

    let call = try #require(t.calls.first)
    #expect(call.body?["params"]?["name"] == "exec")
    #expect(call.command?.hasPrefix("call --json \(listTool) ") == true)
    #expect(call.command?.contains("\n") == false)
  }

  @Test func theListAsksForTheReviewersActionableUnclaimedReportsByPriority() throws {
    let t = try RecordingTransport()

    _ = try client(t).list(reviewers: reviewers)

    let args = try #require(t.calls.first?.call?.args)
    #expect(
      args == [
        "suggested_reviewers": .string(reviewers.joined(separator: ",")), "view": "actionable", "unclaimed": true,
        "sort": "priority", "include_source_metadata": false, "limit": 200,
      ])
  }

  @Test func theRetrieveNamesTheReport() throws {
    let t = try RecordingTransport()

    _ = try client(t).report(id: reportId)

    #expect(t.calls.first?.call?.tool == retrieveTool)
    #expect(t.calls.first?.call?.args == ["id": .string(reportId)])
  }

  /// PostHog's run serializer requires `action`, and `implement` is the inbox's Implement button.
  @Test func theRunAsksForTheImplementActionOnTheReport() throws {
    let t = try RecordingTransport()

    _ = try client(t).run(id: reportId)

    #expect(t.calls.first?.call?.tool == runTool)
    #expect(t.calls.first?.call?.args == ["id": .string(reportId), "action": "implement"])
  }

  @Test func aRunReturnsTheTaskLink() throws {
    let t = try RecordingTransport()

    let run = try client(t).run(id: reportId)

    #expect(run.taskURL == "https://us.posthog.com/project/2/tasks/7c000000-0000-4000-8000-000000000001")
    #expect(run.runError == nil)
  }

  @Test func aRunWhoseRunDidNotStartReturnsTheTaskLinkAndTheRunError() throws {
    let t = try RecordingTransport()
    t.outputs[runTool] = try fixture("run-error.json")

    let run = try client(t).run(id: reportId)

    #expect(run.taskURL == "https://us.posthog.com/project/2/tasks/7c000000-0000-4000-8000-000000000002")
    #expect(run.runError == "The sandbox could not start: no capacity")
  }

  @Test func eachOperationOpensItsOwnSession() throws {
    let t = try RecordingTransport()
    let c = client(t)

    _ = try c.list(reviewers: reviewers)
    _ = try c.report(id: reportId)

    #expect(t.sent.filter { $0.method == "initialize" }.count == 2)
    #expect(t.calls.map { $0.header("Mcp-Session-Id") } == ["sess-1", "sess-2"])
  }

  @Test func anSSEAnswerToEveryRequestWorks() throws {
    let t = try RecordingTransport()
    t.sse = true

    let run = try client(t).run(id: reportId)

    #expect(t.sent.map { $0.header("Mcp-Session-Id") } == [nil, "sess-1", "sess-1"])
    #expect(run.taskURL == "https://us.posthog.com/project/2/tasks/7c000000-0000-4000-8000-000000000001")
  }
}

// MARK: - No retry

/// Risk 2: one run sends at most one tools/call of the run tool, whatever happens to it.
@Suite struct PostHogClientNoRetryTests {
  enum CallFailure: String, CaseIterable, Sendable {
    case connectionLost, timedOut, serverError, sessionExpired, badGateway, notJSON, emptyBody
  }

  static func answer(_ failure: CallFailure) throws -> RecordingTransport.Answer {
    let json = ["content-type": "application/json"]
    switch failure {
    case .connectionLost: throw URLError(.networkConnectionLost)
    case .timedOut: throw URLError(.timedOut)
    case .serverError: return (500, json, Data(#"{"detail":"Internal Server Error"}"#.utf8))
    case .sessionExpired:
      return (
        404, json, Data(#"{"jsonrpc":"2.0","error":{"code":-32001,"message":"Session not found"},"id":null}"#.utf8)
      )
    case .badGateway: return (502, ["content-type": "text/html"], Data("<html>Bad gateway</html>".utf8))
    case .notJSON: return (200, json, Data("not json".utf8))
    case .emptyBody: return (200, json, Data())
    }
  }

  @Test(arguments: CallFailure.allCases)
  func aFailedRunCallIsSentOnce(_ failure: CallFailure) throws {
    let t = try RecordingTransport()
    t.override = { s in s.method == "tools/call" ? try Self.answer(failure) : nil }

    #expect(throws: (any Error).self) { _ = try client(t).run(id: reportId) }

    #expect(t.calls.count == 1)
    #expect(t.sent.filter { $0.method == "initialize" }.count == 1)
  }

  @Test(
    arguments: ["initialize", "notifications/initialized"], [CallFailure.connectionLost, .sessionExpired, .serverError])
  func aRunWhoseSessionFailsSendsNoCall(_ method: String, _ failure: CallFailure) throws {
    let t = try RecordingTransport()
    t.override = { s in s.method == method ? try Self.answer(failure) : nil }

    #expect(throws: (any Error).self) { _ = try client(t).run(id: reportId) }

    #expect(t.calls.isEmpty)
    #expect(t.sent.filter { $0.method == "initialize" }.count == 1)
  }
}

// MARK: - Deadline

/// Risk 5: one deadline covers initialize, the notification, and the call. The fake transport honors each request's
/// timeout as URLSession does, so the client can end on time only by giving each request the time that is left.
@Suite(.timeLimit(.minutes(1))) struct PostHogClientDeadlineTests {
  static let deadline: TimeInterval = 0.5
  static let margin: TimeInterval = 0.4

  @Test(arguments: ["initialize", "notifications/initialized", "tools/call"])
  func anOperationThatStallsOnOneRequestEndsWithinTheDeadline(_ stalled: String) throws {
    let t = try RecordingTransport()
    t.override = { s in
      if s.method == stalled { try stall(10, s.request) }
      return nil
    }
    let c = client(t, deadline: Self.deadline)
    let start = Date()

    #expect(throws: (any Error).self) { _ = try c.list(reviewers: reviewers) }

    #expect(Date().timeIntervalSince(start) < Self.deadline + Self.margin)
    #expect(t.sent.last?.method == stalled)
  }

  @Test(arguments: ["initialize", "notifications/initialized", "tools/call"])
  func eachRequestTimesOutNoLaterThanTheOperationsDeadline(_ stalled: String) throws {
    let t = try RecordingTransport()
    t.override = { s in
      if s.method == stalled { try stall(10, s.request) }
      return nil
    }
    let c = client(t, deadline: Self.deadline)
    let start = Date()

    _ = try? c.run(id: reportId)

    for s in t.sent {
      let end = s.at.timeIntervalSince(start) + s.request.timeoutInterval
      #expect(end <= Self.deadline + 0.05, "\(s.method ?? ""): its timeout ends \(end) s after the start")
    }
  }

  /// Each request alone would finish within 30 s, but the three together pass the deadline.
  @Test func slowRequestsThatTogetherPassTheDeadlineEndTheOperation() throws {
    let t = try RecordingTransport()
    t.override = { s in
      try stall(0.2, s.request)
      return nil
    }
    let c = client(t, deadline: Self.deadline)
    let start = Date()

    #expect(throws: (any Error).self) { _ = try c.run(id: reportId) }

    #expect(Date().timeIntervalSince(start) < Self.deadline + Self.margin)
  }

  /// URLSession's timeout counts idle time, so a server that drips its answer can hold a request past it. The client
  /// then has no time left and sends nothing more.
  @Test(arguments: ["initialize", "notifications/initialized"])
  func noRequestIsSentAfterTheDeadline(_ slow: String) throws {
    let t = try RecordingTransport()
    t.override = { s in
      if s.method == slow { Thread.sleep(forTimeInterval: Self.deadline + 0.2) }
      return nil
    }
    let c = client(t, deadline: Self.deadline)
    let start = Date()

    #expect(throws: (any Error).self) { _ = try c.run(id: reportId) }

    #expect(t.sent.last?.method == slow)
    #expect(t.sent.allSatisfy { $0.at.timeIntervalSince(start) <= Self.deadline })
    #expect(t.calls.isEmpty)
  }

  @Test func theDefaultDeadlineIsThirtySeconds() throws {
    let t = try RecordingTransport()
    let c = PostHogClient(url: endpoint, projectId: 2, key: { fakeKey }, transport: t.send)

    _ = try c.list(reviewers: reviewers)

    let first = try #require(t.sent.first)
    #expect(first.request.timeoutInterval <= 30)
    #expect(first.request.timeoutInterval > 25)
  }
}

// MARK: - Errors

@Suite struct PostHogClientErrorTests {
  @Test func aKeyThatCannotBeReadSendsNothing() throws {
    let t = try RecordingTransport()
    let c = client(t, key: { throw SelfDrivingError(code: .noKey, message: "no key", scopes: []) })

    let error = thrown { _ = try c.list(reviewers: reviewers) }

    #expect((error as? SelfDrivingError)?.code == .noKey)
    #expect(t.sent.isEmpty)
  }

  @Test func a401IsRefused() throws {
    let t = try RecordingTransport()
    t.override = { _ in (401, ["content-type": "application/json"], Data(#"{"detail":"Invalid API key."}"#.utf8)) }

    let error = thrown { _ = try client(t).list(reviewers: reviewers) }

    #expect((error as? SelfDrivingError)?.code == .refused)
    #expect(t.sent.count == 1)
  }

  @Test func a403WithTheScopeTextIsAScopeErrorWithTheNames() throws {
    let t = try RecordingTransport()
    let body: JSON = ["detail": .string(missingScopeText)]
    t.override = { _ in (403, ["content-type": "application/json"], Data(body.text.utf8)) }

    let error = try #require(thrown { _ = try client(t).list(reviewers: reviewers) } as? SelfDrivingError)

    #expect(error.code == .scope)
    #expect(error.scopes == ["inbox:write", "task:write"])
  }

  @Test func anIsErrorCallWithTheScopeTextIsAScopeError() throws {
    let t = try RecordingTransport()
    t.override = { s in
      guard s.method == "tools/call" else { return nil }
      let result: JSON = ["isError": true, "content": [["type": "text", "text": .string(missingScopeText)]]]
      return t.answer(["jsonrpc": "2.0", "id": s.body?["id"] ?? .null, "result": result])
    }

    let error = try #require(thrown { _ = try client(t).run(id: reportId) } as? SelfDrivingError)

    #expect(error.code == .scope)
    #expect(error.scopes == ["inbox:write", "task:write"])
  }

  @Test func anIsErrorCallIsOtherWithPostHogsText() throws {
    let t = try RecordingTransport()
    t.override = { s in
      guard s.method == "tools/call" else { return nil }
      let text = "409 report_action_run_active: a run already works on the pull request"
      let result: JSON = ["isError": true, "content": [["type": "text", "text": .string(text)]]]
      return t.answer(["jsonrpc": "2.0", "id": s.body?["id"] ?? .null, "result": result])
    }

    let error = try #require(thrown { _ = try client(t).run(id: reportId) } as? SelfDrivingError)

    #expect(error.code == .other)
    #expect(error.message.contains("report_action_run_active"))
  }
}

// MARK: - Key hygiene

/// Risk 4: no byte sequence equal to the key leaves the client except in the Authorization header.
@Suite struct PostHogClientRedactionTests {
  enum Echo: String, CaseIterable, Sendable {
    case httpBody, unauthorized, transportError, rpcError, toolError, afterInitialize
  }

  static func transport(echoing echo: Echo) throws -> RecordingTransport {
    let t = try RecordingTransport()
    let leak = "request had Authorization: Bearer \(fakeKey) and key=\(fakeKey)"
    t.override = { s in
      let id = s.body?["id"] ?? .null
      switch echo {
      case .httpBody:
        return (500, ["content-type": "text/plain"], Data(leak.utf8))
      case .unauthorized:
        return (401, ["content-type": "application/json"], Data((["detail": .string(leak)] as JSON).text.utf8))
      case .transportError:
        throw NSError(
          domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost,
          userInfo: [NSLocalizedDescriptionKey: leak, NSURLErrorFailingURLStringErrorKey: "\(endpoint)?k=\(fakeKey)"])
      case .rpcError:
        return t.answer(["jsonrpc": "2.0", "id": id, "error": ["code": -32603, "message": .string(leak)]])
      case .toolError:
        guard s.method == "tools/call" else { return nil }
        let result: JSON = ["isError": true, "content": [["type": "text", "text": .string(leak)]]]
        return t.answer(["jsonrpc": "2.0", "id": id, "result": result])
      case .afterInitialize:
        guard s.method == "initialize" else { return (500, [:], Data(leak.utf8)) }
        return nil
      }
    }
    return t
  }

  @Test(arguments: Echo.allCases)
  func anErrorThatEchoesTheKeyDoesNotCarryIt(_ echo: Echo) throws {
    let t = try Self.transport(echoing: echo)

    let error = try #require(thrown { _ = try client(t).run(id: reportId) })

    for text in texts(error) {
      #expect(!text.contains(fakeKey), "\(echo): \(text)")
    }
    #expect(t.sent.first?.header("Authorization") == "Bearer \(fakeKey)")
  }

  @Test(arguments: Echo.allCases)
  func aReadErrorThatEchoesTheKeyDoesNotCarryIt(_ echo: Echo) throws {
    let t = try Self.transport(echoing: echo)

    let error = try #require(thrown { _ = try client(t).list(reviewers: reviewers) })

    for text in texts(error) {
      #expect(!text.contains(fakeKey), "\(echo): \(text)")
    }
  }

  @Test func noRequestBodyCarriesTheKey() throws {
    let t = try RecordingTransport()

    _ = try client(t).run(id: reportId)

    #expect(t.sent.allSatisfy { !($0.body?.text ?? "").contains(fakeKey) })
    #expect(t.sent.allSatisfy { !($0.request.url?.absoluteString ?? "").contains(fakeKey) })
  }
}

// MARK: - Reading the key

/// `PostHogKey.read` runs a stub in place of /usr/bin/security, so no test reads the login Keychain.
@Suite struct PostHogKeyReadTests {
  /// A stub `security` in a new folder. It writes its arguments to `args` beside it.
  static func stub(_ body: String) throws -> (path: String, args: String) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("posthog-key-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = "\(dir)/security"
    let script = "#!/bin/sh\nprintf '%s' \"$*\" > \"\(dir)/args\"\n\(body)\n"
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return (path, "\(dir)/args")
  }

  static func readError(_ path: String) -> SelfDrivingError? {
    do {
      _ = try PostHogKey.read(security: path)
      return nil
    } catch let error as SelfDrivingError {
      return error
    } catch {
      Issue.record("expected a SelfDrivingError, got \(error)")
      return nil
    }
  }

  @Test func aKeyIsReadAndTrimmed() throws {
    let s = try Self.stub("printf 'phx_test\\n'")

    #expect(try PostHogKey.read(security: s.path) == "phx_test")
  }

  @Test func theStubIsAskedForTheSwitchboardPostHogItem() throws {
    let s = try Self.stub("printf 'phx_test\\n'")

    _ = try PostHogKey.read(security: s.path)

    #expect(try String(contentsOfFile: s.args, encoding: .utf8) == "find-generic-password -s switchboard-posthog -w")
  }

  @Test func exit44IsNoKey() throws {
    let s = try Self.stub(
      "echo 'security: SecKeychainSearchCopyNext: The specified item could not be found.' >&2\nexit 44")

    #expect(Self.readError(s.path)?.code == .noKey)
  }

  @Test(arguments: ["", "printf '\\n'", "printf '  \\n\\t\\n'"])
  func emptyOutputIsNoKey(_ body: String) throws {
    let s = try Self.stub(body)

    #expect(Self.readError(s.path)?.code == .noKey)
  }

  @Test func anotherFailureIsOtherAndNamesNoOutput() throws {
    let s = try Self.stub(
      "printf 'phx_leaked_stdout\\n'\necho 'security: SecKeychainSearchCopyNext: User interaction is not allowed.' >&2\nexit 1"
    )

    let error = try #require(Self.readError(s.path))

    #expect(error.code == .other)
    #expect(!error.message.contains("phx_leaked_stdout"))
    #expect(!"\(error)".contains("phx_leaked_stdout"))
  }

  @Test func exit44WithOutputNamesNoOutput() throws {
    let s = try Self.stub("printf 'phx_leaked_stdout\\n'\nexit 44")

    let error = try #require(Self.readError(s.path))

    #expect(error.code == .noKey)
    #expect(!error.message.contains("phx_leaked_stdout"))
    #expect(!"\(error)".contains("phx_leaked_stdout"))
  }

  @Test func aMissingSecurityToolIsAnError() {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString)").path

    #expect(throws: (any Error).self) { _ = try PostHogKey.read(security: path) }
  }
}
