import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

/// GitLab reads go through the GitHub client's replaceable transport and a `glab` script, so a merge that
/// drops the head sha, or a 500 treated as a missing merge request, fails here.
@Suite struct GitHubPollerGitLabTests {
  private let page = "https://gitlab.com/acme/widgets/-/merge_requests/4"

  @Test func mergeSendsTheHeadShaAndIgnoresTheEnvironmentToken() throws {
    setenv("GITLAB_TOKEN", "secret", 1)
    defer { unsetenv("GITLAB_TOKEN") }
    let h = try PollerHarness(glabBody: strip)
    var header: String?
    var body: String?
    h.poller.client.transport = { req in
      header = req.value(forHTTPHeaderField: "Authorization")
      body = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
      return (200, [:], Data(#"{"state":"merged"}"#.utf8))
    }
    try h.poller.mergeGitLab(mr())
    #expect(header == "Bearer good-token")
    #expect(body?.contains("\"sha\":\"abc123\"") == true)
  }

  @Test func aFailedGlabFallsBackToConfigEnv() throws {
    let h = try PollerHarness(glabBody: "echo no >&2\nexit 1\n", env: ["GITLAB_TOKEN": "from-config"])
    var header: String?
    h.poller.client.transport = { req in
      header = req.value(forHTTPHeaderField: "Authorization")
      return (200, [:], Data(#"{"state":"merged"}"#.utf8))
    }
    try h.poller.mergeGitLab(mr())
    #expect(header == "Bearer from-config")
  }

  @Test func aServerErrorIsNotAMissingMergeRequest() throws {
    let h = try signedIn()
    let id = page
    h.poller.store(stored(id), comments: [], polled: 1)
    var calls = 0
    h.poller.client.transport = { _ in
      calls += 1
      return (500, [:], Data(#"{"message":"no"}"#.utf8))
    }
    #expect(h.poller.readGitLab([id], now: 2).isEmpty)
    #expect(calls == 1)
    #expect(h.poller.prs[id]?.pr.headSha == "head1")
  }

  @Test func aMissingMergeRequestIsReportedGone() throws {
    let h = try signedIn()
    h.poller.client.transport = { _ in (404, [:], Data()) }
    #expect(h.poller.readGitLab([page], now: 2) == [page])
  }

  @Test func anUnreachableHostIsSkippedUntilThePauseEnds() throws {
    let h = try signedIn()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    h.poller.client.transport = { _ in
      calls.withLock { $0 += 1 }
      throw URLError(.cannotConnectToHost)
    }
    _ = h.poller.readGitLab([page], now: 1)
    _ = h.poller.readGitLab([page], now: 2)
    #expect(calls.withLock { $0 } == 1)
  }

  /// A GitHub request that throws still looks up and reads the merge request.
  @Test func aGitHubFailureStillReadsTheMergeRequest() throws {
    let h = try signedIn()
    let gitlab = "\(h.home.path)/gitlab"
    let github = "\(h.home.path)/github"
    try gitRepo(gitlab, origin: "https://gitlab.com/acme/widgets.git")
    try gitRepo(github, origin: "https://github.com/acme/widgets.git")
    h.service.queue.sync {
      h.service.entries["gl"] = Service.Entry(session: session("gl", cwd: gitlab))
      var gh = Service.Entry(session: session("gh", cwd: github))
      let pr = cachePR()
      gh.facts.pr = pr
      h.service.entries["gh"] = gh
      h.poller.store(pr, comments: [], polled: 1)
    }
    var statusReads = 0
    h.poller.client.transport = { req in
      let url = try #require(req.url)
      if url.host == "127.0.0.1" {
        let body = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
        if body.contains("query Status") { statusReads += 1 }
        throw APIError("github down")
      }
      return try gitlabReply(url)
    }

    let result = h.poller.poll(all: true)

    #expect(statusReads == 1)
    #expect(result["error"]?.string?.contains("github down") == true)
    let pr = try #require(h.poller.prs[page]?.pr)
    #expect(pr.number == 4)
    #expect(pr.defaultBranch == "main")
    #expect(pr.headSha == "abc")
  }

  @Test func anOpenMergeRequestFromAnotherForkDoesNotHideOurs() throws {
    let h = try signedIn()
    h.poller.client.transport = { req in try forkHidesOurs(try #require(req.url)) }
    let key = PRKey.gitlabBranch(
      host: "gitlab.com", project: "acme/widgets", branch: "feature", source: "acme/widgets")

    let found = h.poller.lookUpGitLab([key])

    #expect(found[key] == page)
  }

  @Test func aGitLabComTokenIsNotSentToAnotherHost() throws {
    let h = try PollerHarness(glabBody: "echo no >&2\nexit 1\n", env: ["GITLAB_TOKEN": "from-config"])
    var calls = 0
    h.poller.client.transport = { _ in
      calls += 1
      return (200, [:], Data())
    }

    _ = h.poller.readGitLab(["https://gitlab.example.com/acme/widgets/-/merge_requests/4"], now: 1)

    #expect(calls == 0)
  }

  @Test func aRejectedTokenIsRetriedOnceWithTheNextToken() throws {
    let h = try PollerHarness(glabBody: glabTokens)
    var headers: [String] = []
    h.poller.client.transport = { req in
      let header = req.value(forHTTPHeaderField: "Authorization") ?? ""
      headers.append(header)
      if header == "Bearer first-token" { return (401, [:], Data(#"{"message":"401"}"#.utf8)) }
      return (200, [:], Data(#"{"state":"merged"}"#.utf8))
    }

    try h.poller.mergeGitLab(mr())

    #expect(headers == ["Bearer first-token", "Bearer second-token"])
  }

  @Test func aRateLimitSkipsTheNextRequestUntilThePauseEnds() throws {
    let h = try signedIn()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    h.poller.client.transport = { _ in
      calls.withLock { $0 += 1 }
      return (429, ["retry-after": "60"], Data())
    }

    _ = h.poller.readGitLab([page], now: 1)
    _ = h.poller.readGitLab([page], now: 2)

    #expect(calls.withLock { $0 } == 1)
  }

  @Test func aRemoteHostDoesNotReadAGitLabProjectItMayReadOnGitHub() throws {
    let h = try PollerHarness(
      glabBody: "echo good-token\n",
      hosts: ["mini": ["kind": "ssh", "destination": "haacked@mini.local", "repos": ["acme/widgets": "~/widgets"]]])
    var calls = 0
    h.poller.client.transport = { _ in
      calls += 1
      return (200, [:], Data())
    }
    h.poller.queue.sync {
      var tracked = GitHubPoller.Tracked(transcript: .init(claudeSessionId: "u-m1"))
      tracked.host = "mini"
      tracked.branch.key = .gitlabBranch(
        host: "gitlab.com", project: "acme/widgets", branch: "feature", source: "acme/widgets")
      h.poller.tracked["m1"] = tracked
    }
    h.service.queue.sync {
      var s = session("m1", cwd: "/srv/repo")
      s.host = "mini"
      h.service.entries["m1"] = Service.Entry(session: s)
    }

    _ = h.poller.poll(all: true)

    #expect(calls == 0)
    #expect(h.poller.prs[page] == nil)
  }

  @Test func anMRURLAndABareNumberInAGitLabSessionResolveToGitLab() throws {
    let h = try signedIn()
    let recorded = "https://gitlab.com/acme/widgets/-/merge_requests/9"
    h.poller.queue.sync {
      var branch = GitHubPoller.Tracked(transcript: .init(claudeSessionId: "u-branch"))
      branch.branch.key = .gitlabBranch(
        host: "gitlab.com", project: "acme/widgets", branch: "feature", source: "acme/widgets")
      h.poller.tracked["branch"] = branch
      var stored = GitHubPoller.Tracked(transcript: .init(claudeSessionId: "u-stored"))
      stored.recordedPRId = recorded
      h.poller.tracked["stored"] = stored
    }
    h.service.queue.sync {
      var url = session("url", cwd: h.home.path)
      url.waits = [
        Wait(
          id: "url", kind: .merge,
          pr: Wait.PullRequest(repository: "acme/widgets", number: 4, host: "gitlab.com"), created: 1)
      ]
      var bare = session("branch", cwd: h.home.path)
      bare.waits = [Wait(id: "bare", kind: .ci, pr: Wait.PullRequest(number: 12), created: 1)]
      var missing = session("stored", cwd: h.home.path)
      missing.waits = [Wait(id: "missing", kind: .ci, pr: Wait.PullRequest(number: 8), created: 1)]
      h.service.entries["url"] = Service.Entry(session: url)
      h.service.entries["branch"] = Service.Entry(session: bare)
      h.service.entries["stored"] = Service.Entry(session: missing)
    }

    let keys = h.poller.queue.sync { h.poller.interests().keys }

    #expect(keys.contains(.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 4)))
    #expect(keys.contains(.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 12)))
    #expect(keys.contains(.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 8)))
  }

  @Test func aGitHubFollowUpAndAGitLabFollowUpWithTheSamePathBothStay() throws {
    let h = try signedIn()
    h.service.queue.sync {
      h.service.entries["gh"] = Service.Entry(session: followup("gh", host: nil))
      h.service.entries["gl"] = Service.Entry(session: followup("gl", host: "gitlab.com"))
    }

    let interest = h.poller.queue.sync { h.poller.interests() }

    #expect(interest.merges.count == 2)
    #expect(interest.keys.contains(.number(repo: "acme/widgets", number: 12)))
    #expect(interest.keys.contains(.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 12)))
  }

  private func signedIn() throws -> PollerHarness {
    try PollerHarness(glabBody: "echo good-token\n")
  }

  private func mr() -> PullRequest {
    var pr = cachePR()
    pr.id = page
    pr.url = page
    pr.headSha = "abc123"
    return pr
  }

  private func stored(_ id: String) -> PullRequest {
    var pr = cachePR()
    pr.id = id
    pr.url = id
    return pr
  }

  private func session(_ id: String, cwd: String) -> Session {
    var s = Session(id: id, name: id, cwd: cwd, claudeSessionId: "uuid-\(id)", created: 0)
    s.started = true
    return s
  }

  private func followup(_ id: String, host: String?) -> Session {
    var s = session(id, cwd: "/tmp/\(id)")
    s.followup = Followup(
      prompt: "go", trigger: .merge(Wait.PullRequest(repository: "acme/widgets", number: 12, host: host)))
    return s
  }
}

private let strip = """
  if [ -n "$GITLAB_TOKEN" ] || [ -n "$GITLAB_ACCESS_TOKEN" ] || [ -n "$OAUTH_TOKEN" ]; then
    echo leaked >&2
    exit 2
  fi
  echo good-token
  """

private let glabTokens = """
  dir=$(dirname "$0")
  n=$(cat "$dir/runs" 2>/dev/null || echo 0)
  n=$((n + 1))
  echo "$n" > "$dir/runs"
  if [ "$n" -eq 1 ]; then echo first-token; else echo second-token; fi
  """

private func forkHidesOurs(_ url: URL) throws -> (Int, [String: String], Data) {
  let path = url.path
  let query = url.query ?? ""
  if path.hasSuffix("/projects/acme/widgets") {
    return (200, [:], Data(#"{"id":7,"default_branch":"main"}"#.utf8))
  }
  let fork = #"{"iid":5,"state":"opened","source_project_id":99,"source_branch":"feature"}"#
  let ours = #"{"iid":4,"state":"merged","source_project_id":7,"source_branch":"feature"}"#
  if query.contains("state=opened") { return (200, [:], Data("[\(fork)]".utf8)) }
  if query.contains("state=all") { return (200, [:], Data("[\(fork),\(ours)]".utf8)) }
  return (500, [:], Data())
}

private func gitRepo(_ path: String, origin: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  let script = """
    git init -q -b main . &&
    git config user.email t@example.com &&
    git config user.name t &&
    git commit -q --allow-empty -m first &&
    git checkout -q -b feature &&
    git remote add origin \(origin)
    """
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/bin/sh")
  p.arguments = ["-c", script]
  p.currentDirectoryURL = URL(fileURLWithPath: path)
  try p.run()
  p.waitUntilExit()
  if p.terminationStatus != 0 { throw APIError("git init failed in \(path)") }
}

private func gitlabReply(_ url: URL) throws -> (Int, [String: String], Data) {
  let path = url.path
  let ours = """
    {"iid":4,"state":"opened","title":"Fix","source_branch":"feature","target_branch":"main","sha":"abc",\
    "source_project_id":7,"detailed_merge_status":"mergeable","author":{"username":"ada"}}
    """
  let fork = """
    {"iid":5,"state":"opened","title":"Other","source_branch":"feature","target_branch":"main","sha":"def",\
    "source_project_id":99,"detailed_merge_status":"mergeable"}
    """
  if path.hasSuffix("/approvals") {
    return (200, [:], Data(#"{"approvals_required":0,"approved":true}"#.utf8))
  }
  if path.hasSuffix("/merge_requests/4") { return (200, [:], Data(ours.utf8)) }
  if path.hasSuffix("/merge_requests") { return (200, [:], Data("[\(fork),\(ours)]".utf8)) }
  if path.hasSuffix("/projects/acme/widgets") {
    return (200, [:], Data(#"{"id":7,"default_branch":"main"}"#.utf8))
  }
  return (500, [:], Data())
}
