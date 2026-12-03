import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

/// One PR that the fake GitHub of `StackReads` holds, in acme/widgets.
private struct FakePR {
  var number: Int
  var head: String
  var base: String
  var state: PRState = .open
  var draft = false
  var owner = "acme"
  var createdAt = "2026-11-01T00:00:00Z"
  /// When the PR merged or closed. The fake sends it as mergedAt for a merged PR and as closedAt for a closed one.
  var endedAt: String?
}

/// A service whose sessions name settled PRs that the poller read a second ago, so no status read is due. GitHub is a
/// fake that answers each `repository(owner:name:) { pullRequests(headRefName:|baseRefName:) }` alias from `table`,
/// whichever query holds it, and answers every other request with a 502. `served` records each alias it answered,
/// as (direction, branch), where the direction is "up" for headRefName and "down" for baseRefName.
private final class StackReads {
  let h: PollerHarness
  let table: OSAllocatedUnfairLock<[FakePR]>
  let served = OSAllocatedUnfairLock(initialState: [(direction: String, branch: String)]())
  /// The branches whose reads GitHub fails with an INTERNAL error on the read's alias.
  let failing = OSAllocatedUnfairLock(initialState: Set<String>())

  init(_ table: [FakePR]) throws {
    h = try PollerHarness()
    self.table = OSAllocatedUnfairLock(initialState: table)
    h.poller.client.transport = { [table = self.table, served, failing] req in
      Self.answer(req, table: table, served: served, failing: failing)
    }
  }

  var poller: GitHubPoller { h.poller }
  var reads: [(direction: String, branch: String)] { served.withLock { $0 } }

  /// The session's PR as the fake table holds it, read once so the poller has it.
  func pr(_ number: Int) throws -> PullRequest {
    let fake = try #require(table.withLock { $0.first { $0.number == number } })
    var pr = PullRequest(
      id: "PR_\(number)", number: number, url: "https://github.com/acme/widgets/pull/\(number)", repo: "acme/widgets",
      title: "PR \(number)", state: fake.state, draft: fake.draft, head: fake.head, headSha: "sha\(number)",
      base: fake.base, defaultBranch: "main", reviewDecision: .approved, checks: "SUCCESS",
      mergedAt: fake.state == .merged ? fake.endedAt : nil, closedAt: fake.endedAt, reviewDecisionRead: true)
    pr.headOwner = fake.owner
    pr.createdAt = fake.createdAt
    return pr
  }

  /// Adds session `id`, named `name`, whose PR is `pr`, and stores the PR in the poller's cache as read a second ago.
  func addSession(_ id: String, name: String, pr: PullRequest) {
    h.service.queue.sync {
      var s = Session(id: id, name: name, cwd: h.home.path, claudeSessionId: "uuid-\(id)", created: 0)
      s.started = true
      var entry = Service.Entry(session: s)
      entry.facts.pr = pr
      h.service.entries[id] = entry
    }
    poller.queue.sync { poller.store(pr, comments: [], polled: nowMs() - 1_000) }
  }

  /// Replaces session `id`'s PR in its facts, in the poller's cache, and in the fake table.
  func change(_ id: String, to pr: PullRequest) {
    table.withLock { t in
      for i in t.indices where t[i].number == pr.number {
        t[i].head = pr.head
        t[i].base = pr.base
      }
    }
    h.service.queue.sync { h.service.entries[id]?.facts.pr = pr }
    poller.queue.sync { poller.store(pr, comments: [], polled: nowMs() - 1_000) }
  }

  /// Runs one poll, which must not fail: a failure means the poll sent a request that the fake doesn't answer.
  func poll() throws {
    let result = poller.poll(all: false)
    try #require(result["error"] == nil, "the poll failed: \(result)")
  }

  func stack(_ id: String) -> PRStack? { h.service.queue.sync { h.service.summary(id).stack } }

  private static func answer(
    _ req: URLRequest, table: OSAllocatedUnfairLock<[FakePR]>,
    served: OSAllocatedUnfairLock<[(direction: String, branch: String)]>, failing: OSAllocatedUnfairLock<Set<String>>
  ) -> (Int, [String: String], Data) {
    let body = JSON.parse(String(decoding: req.httpBody ?? Data(), as: UTF8.self))
    guard let query = body?["query"]?.string, let variables = body?["variables"] else { return Self.badGateway }
    let aliases = Self.aliases(query)
    guard !aliases.isEmpty else { return Self.badGateway }
    let prs = table.withLock { $0 }
    var data: [String: JSON] = ["rateLimit": ["cost": 1]]
    var errors: [JSON] = []
    for alias in aliases {
      let owner = variables[alias.owner]?.string ?? ""
      let name = variables[alias.name]?.string ?? ""
      let branch = variables[alias.branch]?.string ?? ""
      guard "\(owner)/\(name)" == "acme/widgets" else {
        data[alias.alias] = ["pullRequests": ["nodes": []]]
        continue
      }
      if failing.withLock({ $0.contains(branch) }) {
        data[alias.alias] = .null
        errors.append(["type": "INTERNAL", "path": [.string(alias.alias)]])
        continue
      }
      let up = alias.field == "headRefName"
      served.withLock { $0.append((up ? "up" : "down", branch)) }
      let matches =
        up
        ? Array(prs.filter { $0.head == branch }.sorted { $0.createdAt > $1.createdAt }.prefix(5))
        : Array(prs.filter { $0.base == branch }.prefix(10))
      data[alias.alias] = ["pullRequests": ["nodes": .array(matches.map(Self.node))]]
    }
    let response: JSON = errors.isEmpty ? ["data": .object(data)] : ["data": .object(data), "errors": .array(errors)]
    return (200, [:], Data(response.text.utf8))
  }

  private static let badGateway = (502, [String: String](), Data(#"{"message":"bad gateway"}"#.utf8))

  private static func node(_ pr: FakePR) -> JSON {
    [
      "id": .string("PR_\(pr.number)"), "number": .number(Double(pr.number)), "title": .string("PR \(pr.number)"),
      "url": .string("https://github.com/acme/widgets/pull/\(pr.number)"), "state": .string(pr.state.rawValue),
      "isDraft": .bool(pr.draft), "createdAt": .string(pr.createdAt),
      "mergedAt": pr.state == .merged ? pr.endedAt.map(JSON.string) ?? .null : .null,
      "closedAt": pr.state == .open ? .null : pr.endedAt.map(JSON.string) ?? .null, "headRefName": .string(pr.head),
      "baseRefName": .string(pr.base), "headRepositoryOwner": ["login": .string(pr.owner)],
    ]
  }

  /// Each `alias: repository(owner: $o, name: $n) { pullRequests(headRefName|baseRefName: $b ...` in the query.
  private static func aliases(_ query: String) -> [(
    alias: String, owner: String, name: String, field: String, branch: String
  )] {
    let pattern =
      #"(\w+)\s*:\s*repository\(\s*owner\s*:\s*\$(\w+)\s*,\s*name\s*:\s*\$(\w+)\s*\)\s*\{\s*pullRequests\(\s*(headRefName|baseRefName)\s*:\s*\$(\w+)"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let text = query as NSString
    return regex.matches(in: query, range: NSRange(location: 0, length: text.length)).map { m in
      let group = { (i: Int) in text.substring(with: m.range(at: i)) }
      return (group(1), group(2), group(3), group(4), group(5))
    }
  }
}

/// A stack of four in acme/widgets: #101 on main, #102 on #101, #103 on #102, and the draft #104 on #103.
private let fourStack = [
  FakePR(number: 101, head: "feat/a", base: "main"),
  FakePR(number: 102, head: "feat/b", base: "feat/a"),
  FakePR(number: 103, head: "feat/c", base: "feat/b"),
  FakePR(number: 104, head: "feat/d", base: "feat/c", draft: true),
]

private func isoAgo(hours: Double) -> String {
  ISO8601DateFormatter().string(from: Date().addingTimeInterval(-hours * 3600))
}

/// The poller walks each session PR's stack after the status reads, and `Service.summary` shows it as `stack`.
@Suite struct PRStackPollTests {
  /// s1 owns #102 and s2, named other, owns #103 of `fourStack`.
  fileprivate func twoSessions() throws -> StackReads {
    let r = try StackReads(fourStack)
    r.addSession("s1", name: "first", pr: try r.pr(102))
    r.addSession("s2", name: "other", pr: try r.pr(103))
    return r
  }

  @Test func aSessionsSummaryGetsItsWholeStackBottomFirst() throws {
    let r = try StackReads(fourStack)
    r.addSession("s1", name: "first", pr: try r.pr(102))

    try r.poll()

    let stack = try #require(r.stack("s1"))
    #expect(stack.entries.map(\.number) == [101, 102, 103, 104])
    #expect(stack.current == 1)
    #expect(stack.position == 2)
    #expect(stack.count == 4)
    #expect(stack.base == "main")
  }

  @Test func theStackCarriesEachEntrysStateAndDraft() throws {
    let r = try StackReads(fourStack)
    r.addSession("s1", name: "first", pr: try r.pr(102))

    try r.poll()

    let stack = try #require(r.stack("s1"))
    #expect(stack.entries.map(\.draft) == [false, false, false, true])
    #expect(stack.entries.allSatisfy { $0.state == .open })
  }

  @Test func anEntryThatAnotherSessionOwnsCarriesThatSessionsId() throws {
    let r = try twoSessions()

    try r.poll()

    let stack = try #require(r.stack("s1"))
    #expect(stack.entries.first { $0.number == 103 }?.session == "s2")
  }

  @Test func theSessionsOwnEntryCarriesNoSession() throws {
    let r = try twoSessions()

    try r.poll()

    let stack = try #require(r.stack("s1"))
    #expect(stack.entries[stack.current].number == 102)
    #expect(stack.entries[stack.current].session == nil)
  }

  @Test func entriesThatNoSessionOwnsCarryNoSession() throws {
    let r = try twoSessions()

    try r.poll()

    let stack = try #require(r.stack("s1"))
    #expect(stack.entries.filter { [101, 104].contains($0.number) }.map(\.session) == [nil, nil])
  }

  /// Each session in a stack sees the other one in its own stack.
  @Test func theOtherSessionsStackCarriesThisSessionsId() throws {
    let r = try twoSessions()

    try r.poll()

    let stack = try #require(r.stack("s2"))
    #expect(stack.position == 3)
    #expect(stack.entries.first { $0.number == 102 }?.session == "s1")
  }

  @Test func aPROnTheDefaultBranchWithNoChildrenGetsNoStack() throws {
    let r = try StackReads([FakePR(number: 201, head: "feat/solo", base: "main")])
    r.addSession("s1", name: "first", pr: try r.pr(201))

    try r.poll()

    try #require(!r.reads.isEmpty, "the poll never walked the PR's stack")
    #expect(r.stack("s1") == nil)
  }

  /// GitHub has no acme/widgets merge request, and a read would send it the GitLab project's path and branch.
  @Test func aStackedMergeRequestSendsGitHubNoStackRead() throws {
    let r = try StackReads(fourStack)
    var pr = try r.pr(102)
    pr.id = "https://gitlab.com/acme/widgets/-/merge_requests/102"
    pr.url = pr.id
    r.addSession("s1", name: "first", pr: pr)

    try r.poll()

    #expect(r.reads.isEmpty)
    #expect(r.stack("s1") == nil)
  }

  /// A single PR's stack is nil, and the poller keeps that answer as long as it keeps a stack.
  @Test(arguments: [(fourStack, 102), ([FakePR(number: 201, head: "feat/solo", base: "main")], 201)])
  fileprivate func aStackIsNotReadAgainBeforeTheRefreshInterval(_ table: [FakePR], _ number: Int) throws {
    let r = try StackReads(table)
    r.addSession("s1", name: "first", pr: try r.pr(number))
    try r.poll()
    let first = r.reads.count
    try #require(first > 0)

    try r.poll()

    #expect(r.reads.count == first)
  }

  @Test func theStackStaysInTheSummaryBetweenReads() throws {
    let r = try StackReads(fourStack)
    r.addSession("s1", name: "first", pr: try r.pr(102))
    try r.poll()

    try r.poll()

    #expect(r.stack("s1")?.count == 4)
  }

  @Test func theRefreshIntervalIsTenMinutesByDefault() throws {
    let h = try PollerHarness()

    #expect(h.poller.stackRefreshMs == 600_000)
  }

  @Test func aStackIsReadAgainOnceTheRefreshIntervalPassed() throws {
    let r = try StackReads(fourStack)
    r.poller.stackRefreshMs = 0
    r.addSession("s1", name: "first", pr: try r.pr(102))
    try r.poll()
    let first = r.reads.count
    try #require(first > 0)

    try r.poll()

    #expect(r.reads.count > first)
  }

  /// GitHub retargets #102 to main after #101 merges and its branch is deleted, so the next poll walks again.
  @Test func aNewBaseReadsTheStackAgainBeforeTheInterval() throws {
    let r = try StackReads(fourStack)
    r.addSession("s1", name: "first", pr: try r.pr(102))
    try r.poll()
    let first = r.reads.count
    try #require(first > 0)
    var pr = try r.pr(102)
    pr.base = "main"
    r.change("s1", to: pr)

    try r.poll()

    #expect(r.reads.count > first)
    #expect(r.stack("s1")?.entries.map(\.number) == [102, 103, 104])
  }

  @Test func aNewHeadReadsTheStackAgainBeforeTheInterval() throws {
    let r = try StackReads(fourStack)
    r.addSession("s1", name: "first", pr: try r.pr(102))
    try r.poll()
    let first = r.reads.count
    try #require(first > 0)
    var pr = try r.pr(102)
    pr.head = "feat/b2"
    r.change("s1", to: pr)

    try r.poll()

    #expect(r.reads.count > first)
    #expect(r.stack("s1")?.entries.map(\.number) == [101, 102])
  }

  /// Two sessions in one stack share the round's reads, so no branch is read twice in one direction in one poll.
  @Test func twoSessionsInOneStackReadEachBranchOnce() throws {
    let r = try twoSessions()

    try r.poll()

    let reads = r.reads.map { "\($0.direction) \($0.branch)" }
    try #require(!reads.isEmpty)
    #expect(reads.count == Set(reads).count, "reads: \(reads)")
  }

  /// Two sbd processes send the same query for the same sessions. A round sends each walk's reads in the walk's
  /// order. It takes the walks in the order of their PRs' ids.
  @Test func aRoundSendsItsReadsInAFixedOrder() throws {
    let r = try StackReads([
      FakePR(number: 201, head: "feat/one", base: "release/one"),
      FakePR(number: 301, head: "feat/two", base: "release/two"),
      FakePR(number: 401, head: "feat/three", base: "release/three"),
      FakePR(number: 501, head: "feat/four", base: "release/four"),
    ])
    r.addSession("s0", name: "fourth", pr: try r.pr(501))
    r.addSession("s1", name: "second", pr: try r.pr(301))
    r.addSession("s3", name: "third", pr: try r.pr(401))
    r.addSession("s2", name: "first", pr: try r.pr(201))

    try r.poll()

    #expect(
      r.reads.map { "\($0.direction) \($0.branch)" } == [
        "up release/one", "down feat/one", "up feat/one", "up release/two", "down feat/two", "up feat/two",
        "up release/three", "down feat/three", "up feat/three", "up release/four", "down feat/four", "up feat/four",
      ])
  }

  /// #701 heads develop, the base of the session's #702, which was created on 2026-11-01. #701 is #702's parent only
  /// when it merged after that.
  @Test(arguments: [("2026-10-02T00:00:00Z", false), ("2026-11-02T00:00:00Z", true)])
  func aPRThatMergedBeforeThePRWasCreatedIsNotItsParent(_ mergedAt: String, _ parent: Bool) throws {
    let r = try StackReads([
      FakePR(
        number: 701, head: "develop", base: "main", state: .merged, createdAt: "2026-10-01T00:00:00Z", endedAt: mergedAt
      ),
      FakePR(number: 702, head: "feat/x", base: "develop"),
    ])
    r.addSession("s1", name: "first", pr: try r.pr(702))

    try r.poll()

    #expect(r.stack("s1")?.entries.map(\.number) == (parent ? [701, 702] : nil))
  }

  /// A finished PR's stack shows for a day after the PR merged or closed. A PR in the stack still builds on it.
  @Test(arguments: [(PRState.merged, 2.0, true), (.merged, 48.0, false), (.closed, 2.0, true), (.closed, 48.0, false)])
  func aFinishedPRsStackIsReadOnlyForADay(_ state: PRState, _ hoursAgo: Double, _ read: Bool) throws {
    var table = fourStack
    table[1].state = state
    table[1].endedAt = isoAgo(hours: hoursAgo)
    let r = try StackReads(table)
    r.addSession("s1", name: "first", pr: try r.pr(102))

    try r.poll()

    #expect(r.reads.isEmpty != read)
    #expect((r.stack("s1") != nil) == read)
  }

  /// A read that GitHub fails leaves its PR without a stack until a later poll walks it again. The walk of a PR
  /// that doesn't need the read still ends in the same poll, though it needs another round.
  @Test func aFailedReadStopsOnlyTheWalksThatNeedIt() throws {
    let r = try StackReads(
      fourStack + [
        FakePR(number: 201, head: "feat/x", base: "main"), FakePR(number: 202, head: "feat/y", base: "feat/x"),
        FakePR(number: 203, head: "feat/z", base: "feat/y"),
      ])
    r.addSession("s1", name: "first", pr: try r.pr(102))
    r.addSession("s2", name: "other", pr: try r.pr(202))
    r.failing.withLock { $0 = ["feat/a"] }

    let result = r.poller.poll(all: false)

    #expect(result["error"] == nil)
    #expect(result["stacksError"] != nil)
    #expect(r.stack("s1") == nil)
    #expect(r.stack("s2")?.entries.map(\.number) == [201, 202, 203])

    r.failing.withLock { $0 = [] }
    try r.poll()

    #expect(r.stack("s1")?.count == 4)
  }

  @Test func aRefreshWhoseReadFailedKeepsTheLastStack() throws {
    let r = try StackReads(fourStack)
    r.poller.stackRefreshMs = 0
    r.addSession("s1", name: "first", pr: try r.pr(102))
    try r.poll()
    r.failing.withLock { $0 = ["feat/c"] }

    let result = r.poller.poll(all: false)

    #expect(result["stacksError"] != nil)
    #expect(r.stack("s1")?.count == 4)
  }

  /// Two PRs that each build on the other end the walk, and the poll reads each branch once.
  @Test func aCycleEndsTheWalk() throws {
    let r = try StackReads([
      FakePR(number: 501, head: "feat/x", base: "feat/y"), FakePR(number: 502, head: "feat/y", base: "feat/x"),
    ])
    r.addSession("s1", name: "first", pr: try r.pr(501))

    try r.poll()

    let reads = r.reads.map { "\($0.direction) \($0.branch)" }
    #expect(reads.count == Set(reads).count, "reads: \(reads)")
    #expect(r.stack("s1")?.entries.map(\.number).sorted() == [501, 502])
  }

  /// A chain of 13 PRs, each on the one before it, with #601 on main.
  fileprivate static let longChain = (1...13).map { i in
    FakePR(number: 600 + i, head: "chain/\(i)", base: i == 1 ? "main" : "chain/\(i - 1)")
  }

  @Test func theWalkDownStopsAtTheLimit() throws {
    let r = try StackReads(Self.longChain)
    r.addSession("s1", name: "first", pr: try r.pr(601))

    try r.poll()

    #expect(r.reads.filter { $0.direction == "down" }.count == PRStack.limit)
    let stack = try #require(r.stack("s1"))
    #expect(stack.entries.map(\.number) == Array(601...611))
  }

  @Test func theWalkUpStopsAtTheLimit() throws {
    let r = try StackReads(Self.longChain)
    r.addSession("s1", name: "first", pr: try r.pr(613))

    try r.poll()

    // The walk also reads the PRs that head #613's head branch. That read is not a step up.
    #expect(r.reads.filter { $0.direction == "up" && $0.branch != "chain/13" }.count == PRStack.limit)
    let stack = try #require(r.stack("s1"))
    #expect(stack.entries.map(\.number) == Array(603...613))
  }

  /// The closed or open #101 heads feature, and #102 builds on feature. The open #103 also heads feature and is newer.
  /// `PRStack.parent` therefore picks #103 as #102's parent, and #101's stack holds only #101.
  @Test(arguments: [PRState.closed, .open])
  func aPRThatLosesItsHeadToANewerOpenPRHasNoStack(_ state: PRState) throws {
    let r = try StackReads([
      FakePR(
        number: 101, head: "feature", base: "main", state: state, createdAt: "2026-11-01T00:00:00Z",
        endedAt: state == .open ? nil : isoAgo(hours: 2)),
      FakePR(number: 102, head: "feat/x", base: "feature", createdAt: "2026-11-02T00:00:00Z"),
      FakePR(number: 103, head: "feature", base: "release", createdAt: "2026-11-03T00:00:00Z"),
    ])
    r.addSession("s1", name: "first", pr: try r.pr(101))
    r.addSession("s2", name: "other", pr: try r.pr(102))

    try r.poll()

    #expect(r.stack("s1") == nil)
    #expect(r.stack("s2")?.entries.map(\.number) == [103, 102])
  }

  /// #302 builds on the session's #301, and #303 builds on #302's head. The newer open #304 also heads that branch.
  /// #304 is therefore #303's parent. A closed #302 then has nothing above it and leaves the stack. An open #302 stays
  /// without #303.
  @Test(arguments: [(PRState.closed, nil), (.open, [301, 302])])
  func aChildThatLosesItsHeadToANewerOpenPRLosesItsChildren(_ state: PRState, _ shown: [Int]?) throws {
    let r = try StackReads([
      FakePR(number: 301, head: "feat/one", base: "main"),
      FakePR(
        number: 302, head: "feat/two", base: "feat/one", state: state, createdAt: "2026-11-02T00:00:00Z",
        endedAt: state == .open ? nil : isoAgo(hours: 2)),
      FakePR(number: 303, head: "feat/three", base: "feat/two", createdAt: "2026-11-03T00:00:00Z"),
      FakePR(number: 304, head: "feat/two", base: "main", createdAt: "2026-11-04T00:00:00Z"),
    ])
    r.addSession("s1", name: "first", pr: try r.pr(301))

    try r.poll()

    #expect(r.stack("s1")?.entries.map(\.number) == shown)
    #expect(!r.reads.contains { $0.direction == "down" && $0.branch == "feat/three" })
  }

  /// Ten closed PRs build on the session's #1, and the open #12 builds on #2, which closed after #12 was created.
  /// Closed PRs don't count toward `PRStack.limit`. The walk therefore reads on below them.
  @Test func closedChildrenDoNotStopTheWalkDown() throws {
    let r = try StackReads(
      [FakePR(number: 1, head: "feat/1", base: "main")]
        + (2...11).map {
          FakePR(number: $0, head: "feat/\($0)", base: "feat/1", state: .closed, endedAt: isoAgo(hours: 2))
        }
        + [FakePR(number: 12, head: "feat/12", base: "feat/2", createdAt: "2026-11-02T00:00:00Z")])
    r.addSession("s1", name: "first", pr: try r.pr(1))

    try r.poll()

    #expect(r.stack("s1")?.entries.map(\.number) == [1, 2, 12])
  }

  /// A chain of closed PRs longer than the read limit builds on the session's #800, with the open #900 on top.
  @Test func theWalkDownSendsAtMostTheReadLimit() throws {
    let closed = GitHubPoller.stackDownReadLimit + 5
    let r = try StackReads(
      [FakePR(number: 800, head: "feat/top", base: "main")]
        + (1...closed).map { i in
          FakePR(
            number: 800 + i, head: "closed/\(i)", base: i == 1 ? "feat/top" : "closed/\(i - 1)", state: .closed,
            endedAt: isoAgo(hours: 2))
        }
        + [FakePR(number: 900, head: "feat/open", base: "closed/\(closed)")])
    r.addSession("s1", name: "first", pr: try r.pr(800))

    try r.poll()

    #expect(r.reads.filter { $0.direction == "down" }.count == GitHubPoller.stackDownReadLimit)
  }

  /// A child from a fork joins the stack, but its head is a branch of the fork, so the walk reads no PR on it.
  @Test func theWalkDoesNotGoDownFromAForkChild() throws {
    let r = try StackReads([
      FakePR(number: 401, head: "feat/one", base: "main"),
      FakePR(number: 402, head: "feat/two", base: "feat/one", owner: "someone-else"),
      FakePR(number: 403, head: "feat/three", base: "feat/two"),
    ])
    r.addSession("s1", name: "first", pr: try r.pr(401))

    try r.poll()

    #expect(!r.reads.contains { $0.direction == "down" && $0.branch == "feat/two" })
    #expect(r.stack("s1")?.entries.map(\.number) == [401, 402])
  }

  /// The session's PR comes from a fork, so its head is a branch of the fork, and the walk reads no PR on it.
  @Test func theWalkDoesNotGoDownFromAForkPR() throws {
    let r = try StackReads([
      FakePR(number: 411, head: "feat/one", base: "main"),
      FakePR(number: 412, head: "feat/two", base: "feat/one", owner: "someone-else"),
      FakePR(number: 413, head: "feat/three", base: "feat/two"),
    ])
    r.addSession("s1", name: "first", pr: try r.pr(412))

    try r.poll()

    #expect(!r.reads.contains { $0.direction == "down" })
    #expect(r.stack("s1")?.entries.map(\.number) == [411, 412])
  }

  /// A PR that an older sbd recorded has no head owner until a status read gives one, and a walk then reads its
  /// children.
  @Test func aNewHeadOwnerWalksTheStackAgain() throws {
    let r = try StackReads(fourStack)
    var pr = try r.pr(102)
    pr.headOwner = nil
    r.addSession("s1", name: "first", pr: pr)
    try r.poll()
    #expect(r.stack("s1")?.entries.map(\.number) == [101, 102])

    r.change("s1", to: try r.pr(102))
    try r.poll()

    #expect(r.stack("s1")?.entries.map(\.number) == [101, 102, 103, 104])
  }

  /// An entry names another session only when that session is on the same host, isn't marked done, and has a PR in
  /// the entry's repo.
  @Test(arguments: ["host", "done", "repo"])
  func anEntryOfASessionOnAnotherHostOrMarkedDoneCarriesNoSession(_ change: String) throws {
    let r = try twoSessions()
    try r.poll()

    r.h.service.queue.sync {
      if change == "host" { r.h.service.entries["s2"]?.session.host = "box" }
      if change == "done" { r.h.service.entries["s2"]?.session.done = true }
      if change == "repo" { r.h.service.entries["s2"]?.facts.pr?.repo = "acme/gadgets" }
    }

    let stack = try #require(r.stack("s1"))
    #expect(stack.entries.first { $0.number == 103 }?.session == nil)
  }

  /// The walk of a PR whose stack the poller never read counts under `first`, and its requests read no PR.
  @Test func aFirstWalkCountsUnderFirst() throws {
    let r = try StackReads(fourStack)
    r.addSession("s1", name: "first", pr: try r.pr(102))

    try r.poll()

    let reads = r.poller.usageReport()["reads"]
    #expect(reads?.object.map { Set($0.keys) } == ["first"])
    #expect(reads?["first"]?["acme"]?["reads"]?.int == 0)
    #expect((reads?["first"]?["acme"]?["requests"]?.double ?? 0) > 0)
  }

  @Test func aRefreshCountsUnderIdle() throws {
    let r = try StackReads(fourStack)
    r.poller.stackRefreshMs = 0
    r.addSession("s1", name: "first", pr: try r.pr(102))
    try r.poll()

    try r.poll()

    #expect((r.poller.usageReport()["reads"]?["idle"]?["acme"]?["requests"]?.double ?? 0) > 0)
  }

  /// `sb poll --all` walks every stack before the interval and counts the walk under `poll`.
  @Test func sbPollAllWalksTheStackAgain() throws {
    let r = try StackReads(fourStack)
    r.addSession("s1", name: "first", pr: try r.pr(102))
    try r.poll()
    let first = r.reads.count
    let before = r.poller.usageReport()["reads"]?["poll"]?["acme"]?["requests"]?.double ?? 0

    // The fake answers the status read that `--all` sends with a 502, so the poll reports an error.
    _ = r.poller.poll(all: true)

    #expect(r.reads.count > first)
    #expect((r.poller.usageReport()["reads"]?["poll"]?["acme"]?["requests"]?.double ?? 0) > before + 1)
  }

  /// The stack is display only: a PR that no session owns never becomes a dependency of the session.
  @Test func aStackPRWithoutASessionAddsNoDependency() throws {
    let r = try StackReads(fourStack)
    r.addSession("s1", name: "first", pr: try r.pr(102))

    try r.poll()

    let dependencies = r.h.service.queue.sync { r.h.service.entries["s1"]?.facts.dependencies ?? [] }
    #expect(!dependencies.contains { [101, 103, 104].contains($0.number) })
  }
}
