import Foundation
import Testing

@testable import SwitchboardCore

/// An open issue in `repo`, on GitLab's `host` or, with no host, on GitHub.
private func issue(
  _ repo: String, _ number: Int, host: String? = nil, assignees: [String] = [], author: String? = nil
) -> InboxIssue {
  InboxIssue(
    repo: repo, number: number, title: "Invoice PDF currency",
    url: Issues.url(repo: repo, number: number, host: host) ?? "", assignees: assignees, author: author,
    createdAt: "2026-11-01T10:00:00Z", updatedAt: "2026-11-10T10:00:00Z", host: host)
}

/// A work session that lists `issues`, in a checkout of `repository`.
private func session(_ id: String, repository: String?, issues: [SessionIssue]) -> SessionSummary {
  var s = SessionSummary(
    id: id, name: id, cwd: "/tmp/\(id)", repo: nil, branch: nil, claudeSessionId: id, state: .working, reason: "",
    since: 0, lastActivity: 0, live: true, claudePid: nil, attached: false, lastReply: nil, waits: [], notes: [])
  s.repository = repository
  s.repositoryRead = true
  s.issues = issues
  return s
}

/// A GitHub issue keeps the id, ref, URL, and source key it had before GitLab issues, and a GitLab issue with the
/// same path and number never shares them.
@Suite struct IssueForgeTests {
  @Test func aGitHubIssueKeepsItsIdRefAndURL() {
    let github = issue("acme/ledger", 7)

    #expect(github.id == "acme/ledger#7")
    #expect(github.ref == "acme/ledger#7")
    #expect(github.url == "https://github.com/acme/ledger/issues/7")
    #expect(github.issueRef == IssueRef(repo: "acme/ledger", number: 7))
  }

  @Test func aGitLabIssueIsNamedByItsHostAndPage() {
    let gitlab = issue("acme/billing/ledger", 7, host: "gitlab.com")

    #expect(gitlab.id == "gitlab.com/acme/billing/ledger#7")
    #expect(gitlab.ref == "https://gitlab.com/acme/billing/ledger/-/issues/7")
    #expect(gitlab.issueRef == IssueRef(repo: "acme/billing/ledger", number: 7, host: "gitlab.com"))
  }

  @Test func theSamePathOnBothForgesIsTwoIssues() {
    let github = issue("acme/ledger", 7)
    let gitlab = issue("acme/ledger", 7, host: "gitlab.com")
    var cache = IssueCache()

    cache.merge([github, gitlab], source: "both", full: true)

    #expect(github.id != gitlab.id)
    #expect(cache.issues.count == 2)
  }

  @Test func aGitHubSourceKeepsItsKeyAndAGitLabSourceStartsWithItsHost() {
    #expect(IssueSource(name: "Acme/Ledger", label: "bug").key == "acme/ledger label:bug")
    #expect(
      IssueSource(name: "Acme/Ledger", label: "bug", host: "GitLab.com").key == "gitlab.com/acme/ledger label:bug")
  }

  @Test(arguments: [
    ("acme/ledger", "gitlab.example.com:8443", "https://gitlab.example.com:8443/acme/ledger/-/issues/3"),
    ("acme/billing/ledger", "gitlab.com", "https://gitlab.com/acme/billing/ledger/-/issues/3"),
  ])
  func aGitLabIssueURLIsItsProjectsIssuePage(_ repo: String, _ host: String, _ url: String) {
    #expect(Issues.url(repo: repo, number: 3, host: host) == url)
  }

  @Test(arguments: [("acme", "gitlab.com"), ("acme/../x", "gitlab.com"), ("acme/ledger", "gitlab.com/x")])
  func aGitLabURLNeedsAProjectPathAndAHost(_ repo: String, _ host: String) {
    #expect(Issues.url(repo: repo, number: 3, host: host) == nil)
  }

  @Test func anIssueSetOnAGitLabHostLinksToGitLab() {
    let set = IssueRef(repo: "acme/billing/ledger", number: 9, host: "gitlab.com")

    let shown = Issues.shown(set: set, pr: nil, branch: nil)

    #expect(shown?.first?.url == "https://gitlab.com/acme/billing/ledger/-/issues/9")
    #expect(shown?.first?.host == "gitlab.com")
  }

  @Test func eachForgeAssignsToItsOwnLogin() {
    let inbox = IssueInbox(viewer: "robin-k", gitlabViewers: ["gitlab.com": "rkim"], team: IssueTeam())

    #expect(inbox.bucket(of: issue("acme/ledger", 1, assignees: ["robin-k"])) == .mine)
    #expect(inbox.bucket(of: issue("acme/ledger", 2, host: "gitlab.com", assignees: ["rkim"])) == .mine)
    #expect(inbox.bucket(of: issue("acme/ledger", 3, host: "gitlab.com", assignees: ["robin-k"])) == .other)
    #expect(inbox.bucket(of: issue("acme/ledger", 4, host: "gitlab.example.com", assignees: ["rkim"])) == .other)
  }

  @Test func aGitLabIssueTrustsTheUsersGitLabLogin() {
    let inbox = IssueInbox(viewer: "robin-k", gitlabViewers: ["gitlab.com": "rkim"], team: IssueTeam())

    #expect(inbox.trusts(issue("acme/ledger", 1, host: "gitlab.com", author: "rkim")))
    #expect(!inbox.trusts(issue("acme/ledger", 2, host: "gitlab.com", author: "robin-k")))
  }

  @Test func aSessionOnAGitLabIssueWorksOnTheGitLabIssueOnly() {
    let github = issue("acme/ledger", 7)
    let gitlab = issue("acme/ledger", 7, host: "gitlab.com")
    let worker = session(
      "s1", repository: "acme/ledger", issues: [SessionIssue(repo: nil, number: 7, via: .set, host: "gitlab.com")])

    let listed = IssueInbox(viewer: nil, team: IssueTeam()).list([github, gitlab], sessions: [worker])

    #expect(listed.first { $0.issue.id == gitlab.id }?.bucket == .workedOn)
    #expect(listed.first { $0.issue.id == github.id }?.bucket != .workedOn)
  }

  @Test func aCacheFromBeforeGitLabSourcesReads() throws {
    let text = #"{"viewer":"robin-k","issues":[],"polls":{},"marks":[],"dismissed":{},"sourceErrors":{}}"#

    let cache = try JSONCoding.decode(IssueCache.self, from: text)

    #expect(cache.viewer == "robin-k")
    #expect(cache.gitlabViewers == nil)
  }

  @Test func aPollKeepsTheGitLabLoginsItDidNotRead() {
    var cache = IssueCache()
    var first = IssuePoll(started: 1, ended: 2, since: "2026-11-01T00:00:00Z")
    first.gitlabViewers = ["gitlab.com": "rkim"]
    var second = IssuePoll(started: 3, ended: 4, since: "2026-11-01T00:00:00Z")
    second.gitlabViewers = ["gitlab.example.com": "robin"]

    cache.apply(first, sources: [])
    cache.apply(second, sources: [])

    #expect(cache.gitlabViewers == ["gitlab.com": "rkim", "gitlab.example.com": "robin"])
  }

  @Test func aMarkOnAGitLabIssueHidesOnlyThatIssue() {
    let github = issue("acme/ledger", 7)
    let gitlab = issue("acme/ledger", 7, host: "gitlab.com")
    let mark = IssueMark(repo: "acme/ledger", number: 7, pr: 3, host: "gitlab.com")

    let listed = IssueInbox(viewer: nil, team: IssueTeam()).list([github, gitlab], sessions: [], marks: [mark])

    #expect(listed.map(\.issue.id) == [github.id])
  }
}
