import Foundation
import SwitchboardCore
import Testing
import os

/// A key that PostHog would never accept. It is distinctive enough that a search for it finds only a leak.
private let fakeKey = "phx_FAKEKEY_sbtest_7f3e9c21d0"
private let reviewer = "01991b99-37a2-0000-f5df-b09b03210908"
private let otherReviewer = "0179f65d-1090-0000-2a9c-4e8901b967bb"
private let reportId = "0a1b2c3d-0000-4000-8000-000000000001"

/// The fixture list in the order that the view shows it: by priority, then newest first.
private let sortedFixtureIds = [
  "0a1b2c3d-0000-4000-8000-000000000002", "0a1b2c3d-0000-4000-8000-000000000003",
  "0a1b2c3d-0000-4000-8000-000000000001", "0a1b2c3d-0000-4000-8000-000000000006",
  "0a1b2c3d-0000-4000-8000-000000000004", "0a1b2c3d-0000-4000-8000-000000000005",
]

/// PostHog's answer to a key that can't read the project.
private let noAccessBody = #"{"detail":"You do not have permission to perform this action."}"#

private let missingScopeText =
  #"Tool "inbox-reports-list" exists, but this MCP connection is missing the required scope(s): inbox:read. Create a personal API key with these scopes and connect again."#

/// A private sbd whose `selfDriving` section points at a FakePostHog and a FakeSecurity, so no test reaches PostHog
/// or reads the login Keychain. The timer is off unless a test sets `pollSeconds`.
private struct SelfDrivingHarness {
  let sbd: Instance
  let fake: FakePostHog
  let security: FakeSecurity

  init(enabled: Bool = true, reviewers: [String] = [reviewer], pollSeconds: Double = 0) throws {
    fake = try FakePostHog()
    try #require(fake.url.hasPrefix("http://127.0.0.1:"))
    sbd = try Instance(startingSbd: false)
    security = try FakeSecurity(in: sbd.home.path, key: fakeKey)
    try sbd.set(
      "selfDriving",
      to: [
        "enabled": .bool(enabled), "projectId": 2, "reviewers": .array(reviewers.map(JSON.string)),
        "url": .string(fake.url), "appURL": .string(fake.appURL), "security": .string(security.path),
        "pollSeconds": .number(pollSeconds),
      ])
    try sbd.startSbd()
  }

  /// `sb self-driving --json`, which reads sbd's cached list.
  func list() throws -> SelfDrivingList {
    try JSONCoding.decode(SelfDrivingList.self, from: try sbd.sb("self-driving", "--json"))
  }

  func refresh() throws -> SelfDrivingList {
    try sbd.client.call("selfdriving-refresh", ["maxAgeSeconds": 0], as: SelfDrivingList.self, timeout: 60)
  }

  func run(_ id: String) throws -> SelfDrivingRun {
    try sbd.client.call("selfdriving-run", ["id": .string(id)], as: SelfDrivingRun.self, timeout: 60)
  }

  func configText() throws -> String { try String(contentsOfFile: sbd.home.config, encoding: .utf8) }

  func section() throws -> [String: JSON] { try #require(try sbd.config()["selfDriving"]?.object) }

  /// What `sb` printed, its errors included.
  func output(_ args: String...) throws -> String {
    let r = try sbd.run(args)
    return r.stdout + r.stderr
  }
}

/// A `selfdriving-run` call on a global queue, for a run that the fake holds.
private final class BackgroundRun: Sendable {
  private let outcome = OSAllocatedUnfairLock<String?>(initialState: nil)
  private let done = DispatchSemaphore(value: 0)

  init(_ sbd: Instance, _ id: String) {
    let client = sbd.client
    DispatchQueue.global().async { [outcome, done] in
      let result: String
      do {
        let reply = try client.call("selfdriving-run", ["id": .string(id)], timeout: 60)
        result = "ok \(reply.text)"
      } catch {
        result = "failed \(error)"
      }
      outcome.withLock { $0 = result }
      done.signal()
    }
  }

  /// How the call ended, once it ends within the seconds, or nil.
  func wait(_ seconds: Double) -> String? {
    guard done.wait(timeout: .now() + seconds * Instance.timeoutScale) == .success else { return nil }
    return outcome.withLock { $0 }
  }
}

/// sbd's PostHog self-driving reports: `sb self-driving`, the five `selfdriving` ops, and the guards on Run.
@Suite(.blocking(timeLimit: .seconds(120))) struct SelfDrivingTests {
  // MARK: The list

  @Test func aRefreshListsTheReportsInPriorityOrder() throws {
    let s = try SelfDrivingHarness()

    _ = try s.refresh()
    let list = try s.list()

    #expect(list.shown)
    #expect(list.error == nil)
    #expect(list.reports.map(\.id) == sortedFixtureIds)
  }

  @Test func theListCallAsksPostHogForTheConfiguredReviewersWithTheKey() throws {
    let s = try SelfDrivingHarness(reviewers: [reviewer, otherReviewer])

    _ = try s.refresh()

    let call = try #require(s.fake.calls(of: FakePostHog.listTool).first)
    #expect(call.args?["suggested_reviewers"] == .string("\(reviewer),\(otherReviewer)"))
    #expect(call.args?["limit"] == 200)
    #expect(s.fake.requests.allSatisfy { $0.authorization == "Bearer \(fakeKey)" })
    #expect(s.fake.requests.allSatisfy { $0.headers["x-posthog-project-id"] == "2" })
    #expect(s.fake.requests.allSatisfy { $0.headers["x-posthog-mcp-mode"] == "cli" })
    #expect(s.security.calls == ["find-generic-password -s switchboard-posthog -w"])
  }

  @Test func everyRequestOfARefreshAndAShowIsReadOnly() throws {
    let s = try SelfDrivingHarness()

    _ = try s.refresh()
    _ = try s.sbd.sb("self-driving", "show", reportId, "--json")

    #expect(s.fake.requests.count == 6)
    #expect(s.fake.requests.allSatisfy { $0.readOnly == "true" })
  }

  @Test func theListIsHiddenUntilSettingsEnableItWithAProjectAndAReviewer() throws {
    let s = try SelfDrivingHarness(enabled: false, reviewers: [])
    #expect(try !s.list().shown)

    try s.sbd.sb("self-driving", "settings", "--enable", "--project", "2")
    #expect(try !s.list().shown)

    try s.sbd.sb("self-driving", "settings", "--reviewer", reviewer)

    #expect(try s.list().shown)
  }

  @Test func settingsThatShowTheListStartARefresh() throws {
    let s = try SelfDrivingHarness(enabled: false, reviewers: [])

    try s.sbd.sb("self-driving", "settings", "--enable", "--project", "2", "--reviewer", reviewer)

    try s.sbd.waitFor("the list read") { !s.fake.calls(of: FakePostHog.listTool).isEmpty }
  }

  @Test func theTimerReadsTheListWhileItIsShown() throws {
    let s = try SelfDrivingHarness(pollSeconds: 1)

    try s.sbd.waitFor("the timer's read") { try s.list().reports.map(\.id) == sortedFixtureIds }
  }

  @Test func theTimerDoesNotReadAHiddenList() throws {
    let s = try SelfDrivingHarness(enabled: false, pollSeconds: 1)

    Thread.sleep(forTimeInterval: 3)

    #expect(s.fake.requests.isEmpty)
    #expect(s.security.calls.isEmpty)
  }

  @Test func theTextListShowsEachReportsPriorityAndTitleInOrder() throws {
    let s = try SelfDrivingHarness()
    _ = try s.refresh()

    let out = try s.sbd.sb("self-driving")

    let first = try #require(out.range(of: "Static cohort import drops rows"))
    let later = try #require(out.range(of: "Cache flag definitions per team"))
    #expect(first.lowerBound < later.lowerBound)
    #expect(out.contains("P0"))
  }

  @Test func showPrintsTheReportsSummaryAndState() throws {
    let s = try SelfDrivingHarness()

    let detail = try JSONCoding.decode(
      InboxReportDetail.self, from: try s.sbd.sb("self-driving", "show", reportId, "--json"))

    #expect(detail.report.id == reportId)
    #expect(detail.summary.contains("Flag definitions load on every request."))
    #expect(detail.workState == "unclaimed")
    #expect(s.fake.calls(of: FakePostHog.retrieveTool).first?.args == ["id": .string(reportId)])
  }

  /// A client can send any whole number, and one this far from 0 would overflow when sbd turns it into ms. A
  /// negative age reads the list again.
  @Test(arguments: [(1e17, 1), (-1e17, 2)])
  func aRefreshWithAnAgeFarFromZeroAnswers(_ seconds: Double, _ reads: Int) throws {
    let s = try SelfDrivingHarness()
    _ = try s.refresh()

    let list = try s.sbd.client.call(
      "selfdriving-refresh", ["maxAgeSeconds": .number(seconds)], as: SelfDrivingList.self, timeout: 60)

    #expect(list.reports.map(\.id) == sortedFixtureIds)
    #expect(s.fake.calls(of: FakePostHog.listTool).count == reads)
  }

  @Test func sbRefreshReadsTheList() throws {
    let s = try SelfDrivingHarness()

    try s.sbd.sb("self-driving", "refresh")

    #expect(s.fake.calls(of: FakePostHog.listTool).count == 1)
  }

  @Test func aFailedRefreshKeepsTheLastReportsAndSetsTheError() throws {
    let s = try SelfDrivingHarness()
    _ = try s.refresh()
    s.fake.fail(status: 500, body: "Internal Server Error")

    let list = try s.refresh()

    #expect(list.reports.map(\.id) == sortedFixtureIds)
    #expect(list.error?.code == .other)
  }

  @Test func aRefreshAfterAFailureClearsTheError() throws {
    let s = try SelfDrivingHarness()
    s.fake.fail(status: 500, body: "Internal Server Error")
    _ = try s.refresh()
    s.fake.clearFailures()

    let list = try s.refresh()

    #expect(list.error == nil)
    #expect(list.reports.map(\.id) == sortedFixtureIds)
  }

  // MARK: Settings

  @Test func settingsSaveTheSectionAndKeepTheEndpointAndTheStub() throws {
    let s = try SelfDrivingHarness(enabled: false, reviewers: [])

    try s.sbd.sb(
      "self-driving", "settings", "--enable", "--project", "7", "--reviewer", reviewer, "--reviewer", otherReviewer,
      "--tag", "web-analytics", "--tag", "replay")

    let section = try s.section()
    #expect(section["enabled"] == true)
    #expect(section["projectId"] == 7)
    #expect(section["reviewers"] == .array([.string(reviewer), .string(otherReviewer)]))
    #expect(section["tags"] == ["web-analytics", "replay"])
    #expect(section["url"] == .string(s.fake.url))
    #expect(section["security"] == .string(s.security.path))
  }

  @Test(arguments: [
    ["--reviewer", "not-a-uuid"], ["--reviewer", "\(reviewer)x"], ["--reviewer", reviewer, "--reviewer", "team-flags"],
    ["--project", "0"], ["--project", "-1"], ["--tag", "   "],
  ])
  func badSettingsAreRefusedAndLeaveConfigJSONAsItWas(_ args: [String]) throws {
    let s = try SelfDrivingHarness()
    let before = try s.configText()

    let r = try s.sbd.run(["self-driving", "settings", "--enable"] + args)

    #expect(r.status != 0)
    #expect(try s.configText() == before)
  }

  /// The app sends `selfdriving-settings` without `sb`, so sbd itself refuses a bad value.
  @Test(arguments: [
    ["projectId": 0] as [String: JSON], ["projectId": -1], ["projectId": "2"], ["projectId": 1.5],
    ["reviewers": ["not-a-uuid"]], ["reviewers": [.string(reviewer), "team-flags"]], ["reviewers": .string(reviewer)],
    ["tags": ["   "]], ["tags": []],
  ])
  func badSettingsSentToSbdAreRefusedAndLeaveConfigJSONAsItWas(_ args: [String: JSON]) throws {
    let s = try SelfDrivingHarness()
    let before = try s.configText()

    #expect(throws: (any Error).self) { try s.sbd.client.call("selfdriving-settings", args) }

    #expect(try s.configText() == before)
  }

  @Test func aRefusedReviewerIsNamedInTheError() throws {
    let s = try SelfDrivingHarness()

    let r = try s.sbd.run(["self-driving", "settings", "--reviewer", "team-flags"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("team-flags"))
  }

  /// A setting that can change which reports PostHog lists.
  enum ListChange: String, CaseIterable, Sendable {
    case project, reviewers, disabled, url, appURL
  }

  /// The last list belongs to the old settings, so a change that can change which reports PostHog lists drops its
  /// reports, read time, and error. PostHog refuses the read under the new settings.
  @Test(arguments: ListChange.allCases)
  func aChangeToWhichReportsPostHogListsDropsTheLastList(_ change: ListChange) throws {
    let s = try SelfDrivingHarness()
    _ = try s.refresh()
    s.fake.fail(status: 403, body: noAccessBody)
    let before = try s.refresh()
    try #require(before.reports.map(\.id) == sortedFixtureIds)
    try #require(before.error != nil)
    var args: [String: JSON] = ["tags": ["replay"]]
    switch change {
    case .project: args = ["projectId": 7]
    case .reviewers: args = ["reviewers": [.string(otherReviewer)]]
    case .disabled: args = ["enabled": false]
    case .url, .appURL:
      var section = try s.section()
      section[change.rawValue] = .string(change == .url ? "\(s.fake.url)/other" : "https://eu.posthog.com")
      try s.sbd.set("selfDriving", to: .object(section))
    }

    let saved = try s.sbd.client.call("selfdriving-settings", args, as: SelfDrivingList.self)
    if saved.shown { try s.sbd.waitFor("the read under the new settings") { try s.list().error != nil } }
    let list = try s.list()

    #expect(saved.reports.isEmpty)
    #expect(saved.polledAt == nil)
    #expect(list.reports.isEmpty)
    #expect(list.polledAt == nil)
    let error: SelfDrivingError.Code? = saved.shown ? .refused : nil
    #expect(list.error?.code == error)
  }

  /// The app filters by tags, and only the timer reads `pollSeconds`, so a change to them keeps the last list.
  @Test(arguments: ["tags", "pollSeconds"])
  func aChangeToTagsOrPollSecondsKeepsTheLastList(_ key: String) throws {
    let s = try SelfDrivingHarness()
    _ = try s.refresh()
    s.fake.fail(status: 403, body: noAccessBody)
    var args: [String: JSON] = ["tags": ["replay"]]
    if key == "pollSeconds" {
      var section = try s.section()
      section["pollSeconds"] = 3600
      try s.sbd.set("selfDriving", to: .object(section))
      args = ["enabled": true]
    }

    let saved = try s.sbd.client.call("selfdriving-settings", args, as: SelfDrivingList.self)

    #expect(saved.reports.map(\.id) == sortedFixtureIds)
    #expect(saved.polledAt != nil)
  }

  /// A read that started under the old settings ends after the change. Its reports are the old project's, so the list
  /// drops them.
  @Test func aReadThatStartedBeforeAChangeLeavesNothingInTheList() throws {
    let s = try SelfDrivingHarness()
    s.fake.hold(FakePostHog.listTool)
    defer { s.fake.release() }
    _ = try s.sbd.client.call("selfdriving-settings", ["tags": ["replay"]])
    try s.sbd.waitFor("the held list read") { s.fake.calls(of: FakePostHog.listTool).count == 1 }
    s.fake.fail(tool: FakePostHog.listTool, status: 403, body: noAccessBody)
    _ = try s.sbd.client.call("selfdriving-settings", ["projectId": 7])

    s.fake.release()
    try s.sbd.waitFor("the read under project 7") { try s.list().error != nil }

    let list = try s.list()
    #expect(list.projectId == 7)
    #expect(list.reports.isEmpty)
    #expect(list.error?.code == .refused)
    #expect(s.fake.calls(of: FakePostHog.listTool).count == 2)
  }

  // MARK: Errors

  @Test func aMissingKeychainItemIsNoKeyAndSendsNothing() throws {
    let s = try SelfDrivingHarness()
    try s.security.fail(status: 44, stderr: "security: The specified item could not be found in the keychain.")

    let list = try s.refresh()

    #expect(list.error?.code == .noKey)
    #expect(s.fake.requests.isEmpty)
    #expect(try s.output("self-driving").contains("sb self-driving key"))
    #expect(try !s.output("self-driving").contains("security add-generic-password"))
  }

  @Test func anEmptyKeyIsNoKey() throws {
    let s = try SelfDrivingHarness()
    try s.security.fail(status: 0)

    #expect(try s.refresh().error?.code == .noKey)
    #expect(s.fake.requests.isEmpty)
  }

  @Test func a401IsRefused() throws {
    let s = try SelfDrivingHarness()
    s.fake.fail(status: 401, body: #"{"type":"authentication_error","detail":"Invalid personal API key."}"#)

    let list = try s.refresh()

    #expect(list.error?.code == .refused)
    #expect(try s.output("self-driving").contains("sb self-driving key"))
    #expect(try !s.output("self-driving").contains("security add-generic-password"))
  }

  @Test func theScopeTextIsAScopeErrorWithItsNames() throws {
    let s = try SelfDrivingHarness()
    s.fake.toolError(FakePostHog.listTool, missingScopeText)

    let list = try s.refresh()

    #expect(list.error?.code == .scope)
    #expect(list.error?.scopes == ["inbox:read"])
    #expect(try s.output("self-driving").contains("Inbox: Read"))
  }

  @Test func showOfAReportThatPostHogRefusesFails() throws {
    let s = try SelfDrivingHarness()
    s.fake.fail(status: 401, body: #"{"detail":"Invalid personal API key."}"#)

    let r = try s.sbd.run(["self-driving", "show", reportId, "--json"])

    #expect(r.status != 0)
  }

  // MARK: Run

  @Test func aRunReturnsTheTaskLinkAndReadsTheListAgain() throws {
    let s = try SelfDrivingHarness()

    let run = try s.run(reportId)

    #expect(run.taskURL == "https://us.posthog.com/project/2/tasks/7c000000-0000-4000-8000-000000000001")
    #expect(run.runError == nil)
    #expect(s.fake.runCalls.count == 1)
    #expect(s.fake.runCalls.first?.args == ["id": .string(reportId), "action": "implement"])
    try s.sbd.waitFor("the list read after the run") { !s.fake.calls(of: FakePostHog.listTool).isEmpty }
  }

  /// The check before a run is its own read-only session, and only the run's own session drops the header.
  @Test func aRunFirstReadsTheReportReadOnlyInASessionOfItsOwn() throws {
    let s = try SelfDrivingHarness()

    _ = try s.run(reportId)

    let retrieve = try #require(s.fake.calls(of: FakePostHog.retrieveTool).first)
    let run = try #require(s.fake.runCalls.first)
    let tools = s.fake.requests.filter { $0.rpc == "tools/call" }.compactMap(\.tool)
    #expect(Array(tools.prefix(2)) == [FakePostHog.retrieveTool, FakePostHog.runTool])
    #expect(retrieve.session != nil)
    #expect(retrieve.session != run.session)
    #expect(s.fake.operation(retrieve.session).count == 3)
    #expect(s.fake.operation(retrieve.session).allSatisfy { $0.readOnly == "true" })
    #expect(s.fake.operation(run.session).count == 3)
    #expect(s.fake.operation(run.session).allSatisfy { $0.readOnly == nil })
  }

  @Test func aRunWhoseRunDidNotStartReturnsTheRunError() throws {
    let s = try SelfDrivingHarness()
    s.fake.replyRun(try FakePostHog.recorded("run-error.json"))

    let run = try s.run(reportId)

    #expect(run.runError == "The sandbox could not start: no capacity")
    #expect(run.taskURL == "https://us.posthog.com/project/2/tasks/7c000000-0000-4000-8000-000000000002")
  }

  /// Risk 3: sbd runs only when PostHog says `unclaimed` right before the run. Unknown means refuse.
  @Test(arguments: [
    JSON?.none, .null, .string(""), "working", "in_progress", "in_review", "done", "Unclaimed", "UNCLAIMED",
    "unclaimed ", " unclaimed", "potential", .bool(true), .number(0),
  ])
  func aRunOfAReportThatIsNotUnclaimedIsRefusedWithoutARunCall(_ workState: JSON?) throws {
    let s = try SelfDrivingHarness()
    s.fake.replyDetail(reportId, workState: workState)

    #expect(throws: (any Error).self) { try s.run(reportId) }

    #expect(s.fake.calls(of: FakePostHog.retrieveTool).count == 1)
    #expect(s.fake.runCalls.isEmpty)
  }

  @Test func aRunOfAClaimedReportWithAnAssigneeIsRefused() throws {
    let s = try SelfDrivingHarness()
    s.fake.replyDetail(reportId, try FakePostHog.recorded("report-claimed.json"))

    #expect(throws: (any Error).self) { try s.run(reportId) }

    #expect(s.fake.runCalls.isEmpty)
  }

  @Test(arguments: [500, 404, 401])
  func aRunWhoseCheckFailsIsRefusedWithoutARunCall(_ status: Int) throws {
    let s = try SelfDrivingHarness()
    s.fake.fail(tool: FakePostHog.retrieveTool, status: status, body: #"{"detail":"nope"}"#)

    #expect(throws: (any Error).self) { try s.run(reportId) }

    #expect(s.fake.runCalls.isEmpty)
  }

  @Test func aRunWhoseCheckIsAToolErrorIsRefusedWithoutARunCall() throws {
    let s = try SelfDrivingHarness()
    s.fake.toolError(FakePostHog.retrieveTool, "Not found.")

    #expect(throws: (any Error).self) { try s.run(reportId) }

    #expect(s.fake.runCalls.isEmpty)
  }

  /// The id must match `^[0-9a-fA-F-]{1,64}$`. sbd refuses any other id before it reads the key or sends a request.
  @Test func aRunOfAMalformedIdIsRefusedBeforeAnyRequest() throws {
    let s = try SelfDrivingHarness()
    let ids = [
      "", "abc123\n", "\nabc123", "abc123\r", "../abc", "abc 123", "abc;rm", "g123", "0a1b2c3d_0000",
      String(repeating: "a", count: 65), "ａｂｃ", "abc\u{0}", "abc%20",
    ]

    for id in ids {
      #expect(throws: (any Error).self, "\(id.debugDescription)") { try s.run(id) }
    }
    #expect(throws: (any Error).self) { try s.sbd.client.call("selfdriving-run", [:]) }
    #expect(throws: (any Error).self) { try s.sbd.client.call("selfdriving-run", ["id": 42]) }

    #expect(s.fake.requests.isEmpty)
    #expect(s.security.calls.isEmpty)
  }

  @Test(arguments: [String(repeating: "a", count: 64), "ABCDEF-0123", "7"])
  func anIdOfHexDigitsAndHyphensUpTo64LongIsRun(_ id: String) throws {
    let s = try SelfDrivingHarness()

    _ = try s.run(id)

    #expect(s.fake.runCalls.map { $0.args?["id"] } == [.string(id)])
  }

  /// Risk 2: a second run of an id while the first is in flight is refused at once, so PostHog sees one run call.
  /// A refused call that waited for the first would also end in an error, so the test times the refusal.
  @Test func twoConcurrentRunsOfOneIdSendOneRunCall() throws {
    let s = try SelfDrivingHarness()
    s.fake.hold(FakePostHog.runTool)
    defer { s.fake.release() }
    let first = BackgroundRun(s.sbd, reportId)
    try s.sbd.waitFor("the first run call") { s.fake.runCalls.count == 1 }
    let start = Date()

    #expect(throws: (any Error).self) {
      try s.sbd.client.call("selfdriving-run", ["id": .string(reportId)], timeout: 10)
    }

    #expect(Date().timeIntervalSince(start) < 5 * Instance.timeoutScale)
    s.fake.release()
    let outcome = try #require(first.wait(30))
    #expect(outcome.hasPrefix("ok"), "\(outcome)")
    Thread.sleep(forTimeInterval: 1)
    #expect(s.fake.runCalls.count == 1)
  }

  @Test func aRefreshDuringARunAnswersAndSendsNoRunCall() throws {
    let s = try SelfDrivingHarness()
    s.fake.hold(FakePostHog.runTool)
    defer { s.fake.release() }
    let first = BackgroundRun(s.sbd, reportId)
    try s.sbd.waitFor("the run call") { s.fake.runCalls.count == 1 }

    let list = try s.sbd.client.call(
      "selfdriving-refresh", ["maxAgeSeconds": 0], as: SelfDrivingList.self, timeout: 10)

    #expect(list.reports.map(\.id) == sortedFixtureIds)
    #expect(s.fake.runCalls.count == 1)
    s.fake.release()
    #expect(try #require(first.wait(30)).hasPrefix("ok"))
    Thread.sleep(forTimeInterval: 1)
    #expect(s.fake.runCalls.count == 1)
  }

  @Test func aRunOfAnotherIdWhileOneIsInFlightIsSent() throws {
    let s = try SelfDrivingHarness()
    s.fake.hold(FakePostHog.runTool)
    defer { s.fake.release() }
    let first = BackgroundRun(s.sbd, reportId)
    try s.sbd.waitFor("the first run call") { s.fake.runCalls.count == 1 }
    let second = BackgroundRun(s.sbd, "0a1b2c3d-0000-4000-8000-000000000002")
    try s.sbd.waitFor("the second run call") { s.fake.runCalls.count == 2 }

    s.fake.release()

    #expect(try #require(first.wait(30)).hasPrefix("ok"))
    #expect(try #require(second.wait(30)).hasPrefix("ok"))
  }

  @Test func aRunWhoseConnectionDropsIsSentOnce() throws {
    let s = try SelfDrivingHarness()
    s.fake.dropRuns()

    #expect(throws: (any Error).self) { try s.run(reportId) }
    Thread.sleep(forTimeInterval: 1)

    #expect(s.fake.runCalls.count == 1)
  }

  @Test(arguments: [500, 502, 404])
  func aRunThatFailsIsSentOnce(_ status: Int) throws {
    let s = try SelfDrivingHarness()
    s.fake.fail(tool: FakePostHog.runTool, status: status, body: #"{"detail":"failed"}"#)

    #expect(throws: (any Error).self) { try s.run(reportId) }
    Thread.sleep(forTimeInterval: 1)

    #expect(s.fake.runCalls.count == 1)
  }

  @Test func aRunThatPostHogRefusesReturnsPostHogsText() throws {
    let s = try SelfDrivingHarness()
    s.fake.toolError(FakePostHog.runTool, "409 report_action_run_active: a run already works on the pull request")

    let error = try #require(throws: (any Error).self) { try s.run(reportId) }

    #expect("\(error)".contains("report_action_run_active"))
    #expect(s.fake.runCalls.count == 1)
  }

  @Test func sbHasNoRunCommand() throws {
    let s = try SelfDrivingHarness()

    let r = try s.sbd.run(["self-driving", "run", reportId])

    #expect(r.status != 0)
    #expect(s.fake.runCalls.isEmpty)
  }

  // MARK: Key hygiene

  enum Leak: String, CaseIterable, Sendable {
    case clean, serverError, unauthorized, toolError
  }

  /// Risk 4: the fake echoes the Authorization header into its error bodies. The key is in no op reply, no `sb`
  /// output, and no line of sbd's log.
  @Test(arguments: Leak.allCases)
  func theKeyAppearsInNoReplyOutputOrLog(_ leak: Leak) throws {
    let s = try SelfDrivingHarness()
    let echo = "the request had Authorization: \(FakePostHog.echoAuthorization)"
    switch leak {
    case .clean: break
    case .serverError: s.fake.fail(status: 500, body: echo)
    case .unauthorized: s.fake.fail(status: 401, body: #"{"detail":"\#(echo)"}"#)
    case .toolError:
      s.fake.toolError(FakePostHog.listTool, echo)
      s.fake.toolError(FakePostHog.retrieveTool, echo)
      s.fake.toolError(FakePostHog.runTool, echo)
    }
    var seen: [String] = []
    func reply(_ op: String, _ args: [String: JSON]) {
      do {
        seen.append("\(op): \(try s.sbd.client.call(op, args, timeout: 60).text)")
      } catch {
        seen.append("\(op) failed: \(error)")
      }
    }

    reply("selfdriving-refresh", ["maxAgeSeconds": 0])
    reply("selfdriving", [:])
    reply("selfdriving-report", ["id": .string(reportId)])
    reply("selfdriving-run", ["id": .string(reportId)])
    reply("selfdriving-settings", ["tags": ["feature-flags"]])
    for args in [
      ["self-driving", "--json"], ["self-driving"], ["self-driving", "show", reportId, "--json"],
      ["self-driving", "show", reportId], ["self-driving", "refresh"],
    ] {
      let r = try s.sbd.run(args)
      seen.append("sb \(args.joined(separator: " ")): \(r.stdout)\(r.stderr)")
    }
    seen.append("sbd.log: \(try String(contentsOfFile: s.sbd.home.log, encoding: .utf8))")

    #expect(s.fake.requests.contains { $0.authorization == "Bearer \(fakeKey)" })
    for text in seen {
      #expect(!text.contains(fakeKey), "\(text)")
    }
  }
}
