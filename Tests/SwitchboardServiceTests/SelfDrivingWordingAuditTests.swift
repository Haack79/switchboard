import Foundation
import Testing

/// Self-driving's reviewers are PostHog people, sbd alone touches the Keychain, and no hint sends the user to Terminal
/// to add the key.
@Suite struct SelfDrivingWordingAuditTests {
  static let readme = URL(fileURLWithPath: SourceAudit.sources).deletingLastPathComponent()
    .appendingPathComponent("README.md").path

  static func texts() throws -> [(file: String, text: String)] {
    try SourceAudit.sourceFiles() + [("README.md", try String(contentsOfFile: readme, encoding: .utf8))]
  }

  /// PostHog's `suggested_reviewers` filter takes user UUIDs, so nothing calls a reviewer a team.
  @Test(arguments: ["team UUID", "team UUIDs", "Team UUIDs", "for your teams", "teams whose"])
  func noTextCallsAReviewerATeam(_ phrase: String) throws {
    let hits = try Self.texts().filter { $0.text.contains(phrase) }.map(\.file)

    #expect(hits.isEmpty, "\(phrase): \(hits)")
  }

  /// The app and `sb self-driving key` save the key, so no hint names the manual `security` command.
  @Test func noTextNamesTheManualKeychainCommand() throws {
    let phrase = "security add-generic-password"
    let hits = try SourceAudit.sourceFiles().filter { $0.text.contains(phrase) }.map(\.file)

    #expect(hits.isEmpty, "\(phrase): \(hits)")
  }

  /// An item that the app wrote with `SecItemAdd` would trust only the app. sbd's headless read of it could then
  /// prompt.
  @Test(arguments: [
    "SecItemAdd", "SecItemCopyMatching", "SecItemUpdate", "find-generic-password", "add-generic-password",
  ])
  func theAppNeverTouchesTheKeychain(_ call: String) throws {
    let hits = try SourceAudit.sourceFiles().filter { $0.file.hasPrefix(SourceAudit.app) && $0.text.contains(call) }
      .map(\.file)

    #expect(hits.isEmpty, "\(call): \(hits)")
  }
}
