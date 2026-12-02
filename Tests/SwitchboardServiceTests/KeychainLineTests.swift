import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let service = "switchboard-argocd"
private let account = "127.0.0.1:18080"
private let prefix = "add-generic-password -U -s \(service) -a \(account) -w "

/// The longest line, newline included, that `security -i` runs as one command with its own exit status. Measured on
/// macOS 27 with a read-only lookup: a 4096-byte line runs, but `security` then reads its newline as an empty
/// command, which sets the exit status to 0 whatever the first command did. A 4097-byte line splits, and `security`
/// prints the overflow to stderr as an unknown command.
private let maxLineBytes = 4095

/// The longest value whose line fits.
private let maxValueBytes = maxLineBytes - prefix.utf8.count - 1

private func line(_ value: String, service s: String = service, account a: String = account) throws -> String {
  try Keychain.addCommandLine(service: s, account: a, value: value)
}

/// A folder of its own under the temporary folder, removed by the caller.
private func scratch() throws -> String {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sbtest-keychain-\(UUID().uuidString)").path
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  return dir
}

/// A /bin/sh script at dir/security that runs the body.
private func stub(in dir: String, _ body: String) throws -> String {
  let path = "\(dir)/security"
  try "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
  return path
}

@Suite struct KeychainLineTests {
  @Test func lineExact() throws {
    #expect(try line("QUJD") == "add-generic-password -U -s switchboard-argocd -a 127.0.0.1:18080 -w QUJD\n")
  }

  @Test func aLineAtTheLimitPasses() throws {
    let value = String(repeating: "A", count: maxValueBytes)

    #expect(try line(value).utf8.count == maxLineBytes)
  }

  @Test(arguments: [1, 2, 500])
  func refusesLineOver4095Bytes(_ extra: Int) {
    let value = String(repeating: "A", count: maxValueBytes + extra)

    #expect(throws: (any Error).self) { try line(value) }
  }

  /// Only base64 characters can't end the value's word or start another command on the line.
  @Test(arguments: [" ", "\"", "'", "\n", "\r", "\\", "\t", ";", "$", "`", "-", "_", "é", "\u{0}", "#"])
  func refusesNonBase64Value(_ character: String) {
    #expect(throws: (any Error).self) { try line("QUJD\(character)RUY=") }
  }

  @Test func refusesAnEmptyValue() {
    #expect(throws: (any Error).self) { try line("") }
  }

  @Test(arguments: ["", " ", "a b", "a\"b", "a'b", "a\nb", "a/b", "a\\b", "a;b", "é", "a\tb", "a$b"])
  func refusesUnsafeAccount(_ unsafe: String) {
    #expect(throws: (any Error).self) { try line("QUJD", account: unsafe) }
  }

  @Test(arguments: ["", " ", "a b", "a\"b", "a\nb", "a/b", "a\\b", "é"])
  func refusesUnsafeService(_ unsafe: String) {
    #expect(throws: (any Error).self) { try line("QUJD", service: unsafe) }
  }

  /// The hosts that a config can name all pass, so the guard never refuses a real login.
  @Test(arguments: ["argocd-internal.hedgehog-kitefin.ts.net", "127.0.0.1:18080", "argocd.example.com"])
  func takesAnAccountThatIsAHost(_ host: String) throws {
    #expect(try line("QUJD", account: host).contains(" -a \(host) "))
  }

  /// The error of a refused line names neither the token nor its base64 form, because sbd logs it. The long token's
  /// base64 form is too long, and the token with a space isn't base64.
  @Test(
    arguments: [
      Named("tooLong", Data(String(repeating: "sbtest-refresh-secret-", count: 300).utf8).base64EncodedString()),
      Named("withASpace", "sbtest-refresh-secret with space"),
    ] as [Named<String>])
  func errorOmitsValue(_ value: Named<String>) {
    do {
      _ = try line(value.value)
      Issue.record("the line was taken")
    } catch {
      #expect(!"\(error)".contains(value.value))
      #expect(!"\(error)".contains("sbtest-refresh-secret"))
      #expect(!"\(error)".contains("c2J0ZXN0"))
    }
  }

  /// A Cognito refresh token is about 1.8 KB, so the stored login fits one line with room to spare.
  @Test func aStoredLoginWithACognitoSizedRefreshTokenFitsOneLine() throws {
    let login = ArgoCDStoredLogin(
      refreshToken: String(repeating: "eyJjdHkiOiJKV1QiLCJlbmMiOiJBMjU2R0NNIi", count: 50),
      user: "someone.with.a.long.name@posthog.com", loggedInAtMs: 1_800_000_000_000)

    let text = try Keychain.addCommandLine(
      service: ArgoCD.keychainService, account: ArgoCDSettings().keychainAccount, value: try login.encoded())

    #expect(text.utf8.count <= maxLineBytes)
  }
}

extension KeychainLineTests {
  @Suite struct KeychainWriteTests {
    /// `ps` shows a process's arguments, so the value goes on stdin and the arguments are only `-i`.
    @Test func setWritesTheValueOnStdinOnly() throws {
      let dir = try scratch()
      defer { try? FileManager.default.removeItem(atPath: dir) }
      let security = try stub(in: dir, "printf '%s\\n' \"$*\" > '\(dir)/argv'\ncat > '\(dir)/stdin'\nexit 0")

      try Keychain.setGenericPassword(service: service, account: account, value: "c2J0ZXN0", security: security)

      #expect(try String(contentsOfFile: "\(dir)/argv", encoding: .utf8) == "-i\n")
      #expect(try String(contentsOfFile: "\(dir)/stdin", encoding: .utf8) == "\(prefix)c2J0ZXN0\n")
    }

    /// `security` can print the value on stdout or stderr, so a failure names only the exit status.
    @Test func setFailureNamesOnlyTheStatus() throws {
      let dir = try scratch()
      defer { try? FileManager.default.removeItem(atPath: dir) }
      let security = try stub(
        in: dir,
        "line=$(cat)\nprintf 'security: unknown command \"%s\"\\n' \"$line\" >&2\nprintf '%s' \"$line\"\nexit 45"
      )

      #expect {
        try Keychain.setGenericPassword(
          service: service, account: account, value: "c2J0ZXN0LXNlY3JldA==", security: security)
      } throws: { error in
        "\(error)" == "security exited with status 45"
      }
    }

    @Test func setRefusesAnUnsafeLineWithoutRunningSecurity() throws {
      let dir = try scratch()
      defer { try? FileManager.default.removeItem(atPath: dir) }
      let security = try stub(in: dir, "touch '\(dir)/ran'\nexit 0")

      #expect(throws: (any Error).self) {
        try Keychain.setGenericPassword(service: service, account: account, value: "not base64", security: security)
      }
      #expect(!FileManager.default.fileExists(atPath: "\(dir)/ran"))
    }

    @Test(
      arguments: [
        Named("withoutAnAccount", (String?.none, "find-generic-password -s switchboard-posthog -w")),
        Named(
          "withAnAccount",
          (String?.some("127.0.0.1:18080"), "find-generic-password -s switchboard-posthog -a 127.0.0.1:18080 -w")),
      ] as [Named<(String?, String)>])
    func readPassesTheAccountOnlyWhenGiven(_ c: Named<(String?, String)>) throws {
      let dir = try scratch()
      defer { try? FileManager.default.removeItem(atPath: dir) }
      let security = try stub(in: dir, "printf '%s\\n' \"$*\" > '\(dir)/argv'\nprintf 'QUJD\\n'\nexit 0")

      _ = Keychain.genericPassword(service: "switchboard-posthog", account: c.value.0, security: security)

      #expect(try String(contentsOfFile: "\(dir)/argv", encoding: .utf8) == c.value.1 + "\n")
    }
  }
}
