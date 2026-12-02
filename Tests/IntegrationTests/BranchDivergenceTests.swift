import Foundation
import SwitchboardCore
import Testing

/// The poller counts the commits between a work session's HEAD and its base: the open PR's base, else the remote's
/// default branch. It counts again when HEAD or the base ref moves, without any activity in the session.
@Suite(.blocking(timeLimit: .seconds(120))) struct BranchDivergenceTests {
  /// Makes `origin/main` the remote's default branch, at the session's `main`.
  func trackMain(_ sbd: Instance, _ s: SessionSummary) throws {
    _ = try sbd.git(s.cwd, "update-ref", "refs/remotes/origin/main", "main")
    _ = try sbd.git(s.cwd, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
  }

  /// Moves `ref` one empty commit forward, as a fetch of a new commit on the remote would.
  func advance(_ ref: String, in dir: String) throws {
    let tip = try Repos.git(dir, Repos.identity + ["commit-tree", "\(ref)^{tree}", "-p", ref, "-m", "upstream"])
    try Repos.git(dir, "update-ref", ref, tip)
  }

  @Test func countsTheCommitsAheadOfAndBehindTheDefaultBranch() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let s = try sbd.session(in: "PostHog/charts", branch: "haacked/behind")
    try trackMain(sbd, s)
    try sbd.poll(all: true)
    #expect(try sbd.get(s.id).divergence == BranchDivergence(base: "origin/main", ahead: 0, behind: 0))

    try Repos.commit(s.cwd, "mine")
    try sbd.poll()
    #expect(try sbd.get(s.id).divergence == BranchDivergence(base: "origin/main", ahead: 1, behind: 0))

    try advance("refs/remotes/origin/main", in: s.cwd)
    try advance("refs/remotes/origin/main", in: s.cwd)
    try sbd.poll()
    #expect(try sbd.get(s.id).divergence == BranchDivergence(base: "origin/main", ahead: 1, behind: 2))
  }

  @Test func aFolderWithoutARemoteDefaultBranchHasNoCount() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let s = try sbd.session(in: "PostHog/charts", branch: "haacked/behind")
    try sbd.poll(all: true)

    #expect(try sbd.get(s.id).divergence == nil)
  }

  /// A PR on the default branch changes only what the count is for, not the ref it reads, so the poll after the PR
  /// appears must count again without any commit or fetch.
  @Test func aPRBasedOnTheDefaultBranchStillCountsOnThePollAfterItAppears() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    github.change(DepotTests.number) { $0["baseRefName"] = "main" }
    let s = try sbd.session(in: DepotTests.posthog, branch: DepotTests.branch)
    try trackMain(sbd, s)
    try sbd.poll(all: true)
    try sbd.waitFor(s.id, "the PR") { $0.pr?.number == DepotTests.number }
    try sbd.poll()

    #expect(try sbd.get(s.id).divergence == BranchDivergence(base: "origin/main", ahead: 0, behind: 0))
  }

  /// The PR's base is another branch of the stack, so the count is against that branch, not the default branch.
  /// Once the PR merges, the session has no count, even before the next poll counts again.
  @Test func anOpenPRCountsAgainstItsBaseAndAMergedOneHasNoCount() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    github.change(DepotTests.number) { $0["baseRefName"] = "haacked/base" }
    let s = try sbd.session(in: DepotTests.posthog, branch: DepotTests.branch)
    try trackMain(sbd, s)
    _ = try sbd.git(s.cwd, "update-ref", "refs/remotes/origin/haacked/base", "main")
    try advance("refs/remotes/origin/haacked/base", in: s.cwd)
    try sbd.poll(all: true)
    try sbd.waitFor(s.id, "the PR") { $0.pr?.number == DepotTests.number }
    // The poll that found the PR counted against the default branch, so the PR's base drops that count.
    #expect(try sbd.get(s.id).divergence == nil)
    try sbd.poll()

    #expect(try sbd.get(s.id).divergence == BranchDivergence(base: "origin/haacked/base", ahead: 0, behind: 1))

    github.change(DepotTests.number) { $0["state"] = "MERGED" }
    try sbd.poll(all: true)
    try sbd.waitFor(s.id, "the merged PR") { $0.pr?.state == .merged }

    #expect(try sbd.get(s.id).divergence == nil)
  }
}
