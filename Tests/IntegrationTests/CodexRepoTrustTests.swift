import Foundation
import SwitchboardCore
import Testing

/// Stage 3's guard for Stage 6: sbd pre-trusts the session's repo with `-c projects={…}`, which would override the
/// user's own `trust_level = "untrusted"` for it. So sbd refuses to launch codex in a repo that the account's
/// config.toml marks untrusted, and says so. Codex keys trust by the main checkout's real path, and a user can
/// write the path or the table in several ways.
@Suite(.blocking(timeLimit: .seconds(120))) struct CodexRepoTrustTests {
  enum Form: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// `[projects."<real path>"]` with `trust_level = "untrusted"` under it.
    case dottedTable
    /// `[projects.'<real path>']`, a literal-string key.
    case literalKey
    /// `projects = { "<real path>" = { trust_level = "untrusted" } }`.
    case inlineTable
    /// The dotted table with the path through /tmp, a link to /private/tmp.
    case linkedPath
    /// `projects."<real path>".trust_level = "untrusted"` at the top level.
    case dottedKey
    var testDescription: String { rawValue }
  }

  static func toml(_ form: Form, _ repo: String) -> String {
    let realRepo = real(repo)
    switch form {
    case .dottedTable: return "model = \"gpt-5\"\n\n[projects.\"\(realRepo)\"]\ntrust_level = \"untrusted\"\n"
    case .literalKey: return "[projects.'\(realRepo)']\ntrust_level = \"untrusted\"\n"
    case .inlineTable: return "projects = { \"\(realRepo)\" = { trust_level = \"untrusted\" } }\n"
    case .linkedPath:
      let linked = realRepo.hasPrefix("/private/tmp/") ? String(realRepo.dropFirst("/private".count)) : realRepo
      return "[projects.\"\(linked)\"]\ntrust_level = \"untrusted\"\n"
    case .dottedKey: return "projects.\"\(realRepo)\".trust_level = \"untrusted\"\n"
    }
  }

  func writeConfig(_ sbd: Instance, _ text: String) throws {
    try text.write(toFile: "\(sbd.codexHome)/config.toml", atomically: true, encoding: .utf8)
  }

  func expectRefused(_ sbd: Instance, _ r: CommandResult, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(r.status != 0, "sb new succeeded: \(r.stdout)", sourceLocation: sourceLocation)
    #expect(r.stderr.contains("untrusted"), "\(r.stderr)", sourceLocation: sourceLocation)
    #expect(sbd.codexLaunches().isEmpty, "\(sbd.codexLaunches())", sourceLocation: sourceLocation)
  }

  @Test(arguments: Form.allCases) func aRepoThatTheUserMarkedUntrustedIsRefused(_ form: Form) throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    try writeConfig(sbd, Self.toml(form, repo))

    let r = try sbd.run(["new", "--account", Instance.codexName, "--prompt", "hello", repo])

    expectRefused(sbd, r)
  }

  /// codex keys a linked worktree's trust by its main checkout.
  @Test func aWorktreeOfAnUntrustedRepoIsRefused() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    try sbd.git(
      repo, "-c", "user.name=sb", "-c", "user.email=sb@example.com", "commit", "-q", "--allow-empty", "-m", "first")
    let tree = try sbd.addWorktree(repo, "kid")
    try writeConfig(sbd, Self.toml(.dottedTable, repo))

    let r = try sbd.run(["new", "--account", Instance.codexName, "--prompt", "hello", tree])

    expectRefused(sbd, r)
  }

  /// A session already made refuses at its next launch when the user marks the repo untrusted after creation.
  @Test func aResumeAfterTheUserMarksTheRepoUntrustedIsRefused() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    let s = try sbd.idleCodex(repo)
    try sbd.stop(s.id)
    let launches = sbd.codexLaunches().count
    try writeConfig(sbd, Self.toml(.dottedTable, repo))

    let r = try sbd.run(["send", s.id, "again"])

    _ = try sbd.waitFor(
      "the refusal", timeout: 15,
      fetch: { () -> String? in
        let text = r.stderr + (try sbd.events(s.id).map(\.data.text).joined(separator: "\n"))
        return text.contains("untrusted") ? text : nil
      }
    ) { _ in true }
    #expect(sbd.codexLaunches().count == launches)
  }

  /// Another repo's untrusted entry, or this repo's trusted one, doesn't stop the launch.
  @Test(arguments: [false, true]) func anEntryThatDoesNotMarkThisRepoUntrustedLaunches(_ trusted: Bool) throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    let other = try sbd.makeRepo("other")
    try writeConfig(
      sbd,
      trusted
        ? "[projects.\"\(real(repo))\"]\ntrust_level = \"trusted\"\n"
        : "[projects.\"\(real(other))\"]\ntrust_level = \"untrusted\"\n")

    _ = try sbd.idleCodex(repo)

    #expect(sbd.codexLaunches().count == 1)
  }
}
