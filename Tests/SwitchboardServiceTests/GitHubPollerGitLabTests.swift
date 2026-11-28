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
      h.service.entries["gh"] = Service.Entry(session: session("gh", cwd: github))
    }
    h.poller.client.transport = { req in
      let url = try #require(req.url)
      if url.host == "127.0.0.1" { throw APIError("github down") }
      return try gitlabReply(url)
    }

    let result = h.poller.poll(all: true)

    #expect(result["error"]?.string?.contains("github down") == true)
    let pr = try #require(h.poller.prs[page]?.pr)
    #expect(pr.number == 4)
    #expect(pr.defaultBranch == "main")
    #expect(pr.headSha == "abc")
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
}

private let strip = """
  if [ -n "$GITLAB_TOKEN" ] || [ -n "$GITLAB_ACCESS_TOKEN" ] || [ -n "$OAUTH_TOKEN" ]; then
    echo leaked >&2
    exit 2
  fi
  echo good-token
  """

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
