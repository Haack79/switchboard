import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The client keeps the failure of GitHub's requests until GitHub answers one, for the app's banner, `sb ls`, and
/// `sb triage`.
@Suite struct GitHubClientFailureTests {
  /// A client whose gh runs `gh` as a bash script, or a gh that doesn't exist when `gh` is nil.
  private func client(gh: String?) throws -> GitHubClient {
    var settings = GitHubSettings()
    settings.url = "https://github.invalid"
    settings.gh = "/nonexistent/gh"
    if let gh {
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gh-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      settings.gh = dir.appendingPathComponent("gh").path
      try "#!/bin/bash\n\(gh)\n".write(toFile: settings.gh, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: settings.gh)
    }
    return GitHubClient(settings: settings)
  }

  private func signedIn(answering status: @escaping () -> Int) throws -> GitHubClient {
    let c = try client(gh: "echo token")
    c.transport = { _ in (status(), [:], Data(#"{"message":"answer"}"#.utf8)) }
    return c
  }

  private func send(_ c: GitHubClient) {
    var stats = GitHubPoller.Stats()
    _ = try? c.send(try c.apiRequest("repos/acme/widgets"), stats: &stats)
  }

  @Test func aMissingGhFailsWithTheCommandThatInstallsIt() throws {
    let c = try client(gh: nil)

    send(c)

    #expect(c.failure?.error == "can't find /nonexistent/gh")
    #expect(c.failure?.fix?.contains("brew install gh") == true, "\(String(describing: c.failure))")
  }

  @Test func aSignedOutGhFailsWithTheCommandThatSignsIn() throws {
    let c = try client(gh: "echo 'no oauth token found for github.com' >&2; exit 1")

    send(c)

    #expect(c.failure?.error == "gh auth token failed: no oauth token found for github.com")
    #expect(c.failure?.fix == GitHubLoginError.signIn)
  }

  /// A revoked token gets a 401, and so does the token that gh gives on the retry.
  @Test func aRefusedTokenFailsWithTheCommandThatSignsIn() throws {
    let c = try signedIn { 401 }

    send(c)

    #expect(c.failure?.error == "GitHub answered 401 answer")
    #expect(c.failure?.fix == GitHubLoginError.signIn)
  }

  @Test func aRateLimitIsAFailure() throws {
    let c = try client(gh: "echo token")
    c.transport = { _ in (429, ["retry-after": "60"], Data(#"{"message":"slow down"}"#.utf8)) }

    send(c)
    let limited = try #require(c.failure)
    send(c)

    #expect(limited.error.hasPrefix("GitHub rate limit"), "\(limited)")
    #expect(
      c.failure?.error.hasPrefix("paused after a GitHub core rate limit") == true, "\(String(describing: c.failure))")
    #expect(c.failure?.since == limited.since)
  }

  /// Each failure keeps the start of the failures, so the banner says how long GitHub has failed.
  @Test func aFailureKeepsTheStartUntilGitHubAnswers() throws {
    var status = 502
    let c = try signedIn { status }

    send(c)
    let first = try #require(c.failure)
    Thread.sleep(forTimeInterval: 0.01)
    status = 503
    send(c)

    #expect(c.failure?.error == "GitHub answered 503 answer")
    #expect(c.failure?.since == first.since)
    status = 200
    send(c)
    #expect(c.failure == nil)
  }

  /// GitHub refuses a repo that the token can't read, while it answers the others.
  @Test(arguments: [403, 404]) func aRefusalOfOneRepoClearsTheFailure(status: Int) throws {
    var answer = 502
    let c = try signedIn { answer }
    send(c)
    try #require(c.failure != nil)

    answer = status
    send(c)

    #expect(c.failure == nil)
  }
}
