import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let pasted = "phx_PASTEDKEY_kcwrite_5e1b7a"
private let service = SelfDriving.keychainService

/// A copy of IntegrationTests/Fixtures/security-stub in a new folder, so no test reads or writes the login Keychain.
/// The fixture's header says how it answers.
struct KeychainStub {
  /// How `security -i` answers.
  enum WriteMode: String {
    /// Stores the item and exits 0.
    case store
    /// Stores nothing and exits 0, as `security -i` does when its command fails.
    case silent
    /// Exits 1 with stderr that echoes the command line, key included.
    case failEcho
    /// Prints the command line on stdout, then stores the item.
    case stdoutEcho
    /// Prints the command line on stdout, stores nothing, and exits 0.
    case stdoutEchoNoStore
    /// Sleeps 30 s, past sbd's 10 s limit.
    case hang
  }

  static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("IntegrationTests/Fixtures/security-stub").path

  let dir: String
  var path: String { "\(dir)/security-stub" }
  private var state: String { "\(dir)/security-state" }

  init() throws {
    dir = FileManager.default.temporaryDirectory.appendingPathComponent("kc-write-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: "\(dir)/security-state", withIntermediateDirectories: true)
    try FileManager.default.copyItem(atPath: Self.fixture, toPath: "\(dir)/security-stub")
  }

  /// Makes every run exit with the status after it prints the text to stdout and stderr.
  func fail(status: Int32, stdout: String = "", stderr: String = "") throws {
    try "printf '%s' '\(stdout)'\nprintf '%s' '\(stderr)' >&2\nexit \(status)\n".write(
      toFile: "\(state)/fail.sh", atomically: true, encoding: .utf8)
  }

  func seed(account: String, password: String) throws {
    try FileManager.default.createDirectory(atPath: "\(state)/items/\(service)", withIntermediateDirectories: true)
    try password.write(toFile: "\(state)/items/\(service)/\(account)", atomically: true, encoding: .utf8)
  }

  /// Prints this text for every `find-generic-password` without `-w`, whatever the store holds.
  func attributes(_ text: String) throws {
    try text.write(toFile: "\(state)/attributes", atomically: true, encoding: .utf8)
  }

  func write(_ mode: WriteMode) throws {
    try mode.rawValue.write(toFile: "\(state)/write-mode", atomically: true, encoding: .utf8)
  }

  /// Makes every `-w` read print this value in place of the stored password.
  func readBack(_ value: String) throws {
    try value.write(toFile: "\(state)/read-value", atomically: true, encoding: .utf8)
  }

  /// The arguments of each run, one line per run.
  var calls: [String] { lines("calls.log") }

  /// What each `-i` run read from stdin.
  var stdin: [String] {
    let text = (try? String(contentsOfFile: "\(state)/stdin.log", encoding: .utf8)) ?? ""
    return text.components(separatedBy: "\n--end--\n").filter { !$0.isEmpty }
  }

  /// The accounts that hold a `switchboard-posthog` item, with each item's password.
  var items: [String: String] {
    let folder = "\(state)/items/\(service)"
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
    return Dictionary(
      uniqueKeysWithValues: names.map {
        ($0, (try? String(contentsOfFile: "\(folder)/\($0)", encoding: .utf8)) ?? "")
      })
  }

  var writes: [String] { calls.filter { $0 == "-i" || $0.hasPrefix("-i ") } }

  private func lines(_ name: String) -> [String] {
    ((try? String(contentsOfFile: "\(state)/\(name)", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }
}

private func thrown(_ body: () throws -> Void) -> Error? {
  do {
    try body()
    return nil
  } catch {
    return error
  }
}

/// Every text an error offers to a log line, an op reply, or `sb`.
private func texts(_ error: Error) -> [String] {
  var all = ["\(error)", String(reflecting: error), error.localizedDescription]
  if let e = error as? SelfDrivingError { all.append(e.message) }
  return all
}

/// The attribute block of a `switchboard-posthog` item whose account line is `line`.
private func block(account line: String) -> String {
  """
  keychain: "/Users/sbtest/Library/Keychains/login.keychain-db"
  version: 512
  class: "genp"
  attributes:
      0x00000007 <blob>="switchboard-posthog"
      0x00000008 <blob>=<NULL>
      \(line)
      "svce"<blob>="switchboard-posthog"

  """
}

// MARK: - The account lookup

@Suite struct KeychainAccountTests {
  @Test func theLookupAsksForTheItemWithoutItsPassword() throws {
    let stub = try KeychainStub()
    try stub.seed(account: "haacked", password: pasted)

    _ = try Keychain.account(service: service, security: stub.path)

    #expect(stub.calls == ["find-generic-password -s switchboard-posthog"])
  }

  /// The first `<blob>=` line names the service. Only the `"acct"` line names the account.
  @Test(arguments: ["haacked", "phil.haack-2_x", "a", String(repeating: "a", count: 64)])
  func theAccountIsReadFromTheAcctLine(_ account: String) throws {
    let stub = try KeychainStub()
    try stub.seed(account: account, password: pasted)

    #expect(try Keychain.account(service: service, security: stub.path) == account)
  }

  /// Only exit 44 means that no item exists. Any other failure, such as a locked Keychain, throws.
  @Test func aLookupThatFailsOtherwiseThrows() throws {
    let stub = try KeychainStub()
    try stub.fail(status: 51, stderr: "security: the keychain is locked")

    #expect(throws: (any Error).self) { try Keychain.account(service: service, security: stub.path) }
  }

  @Test func noItemIsNoAccount() throws {
    let stub = try KeychainStub()

    #expect(try Keychain.account(service: service, security: stub.path) == nil)
  }
}

// MARK: - The write

@Suite struct KeychainSetGenericPasswordTests {
  /// Risk 3: `ps` shows argv, so the key goes only to stdin.
  @Test func theWriteRunsSecurityDashIWithTheCommandOnStdin() throws {
    let stub = try KeychainStub()

    try Keychain.setGenericPassword(
      service: service, account: "haacked", value: pasted, valueCharacters: SelfDriving.keyCharacters,
      security: stub.path)

    #expect(stub.calls == ["-i"])
    #expect(stub.stdin == ["add-generic-password -U -s switchboard-posthog -a haacked -w \(pasted)"])
    #expect(stub.items == ["haacked": pasted])
  }

  @Test func aFailedWriteNamesTheStatusAndNeitherTheKeyNorStdout() throws {
    let stub = try KeychainStub()
    try stub.write(.failEcho)

    let error = try #require(
      thrown {
        try Keychain.setGenericPassword(
          service: service, account: "haacked", value: pasted, valueCharacters: SelfDriving.keyCharacters,
          security: stub.path)
      })

    #expect("\(error)".contains("status 1"), "\(error)")
    for text in texts(error) {
      #expect(!text.contains(pasted), "\(text)")
    }
  }

  @Test func aWriteThatPrintsTheKeyOnStdoutDoesNotCarryItIntoAnError() throws {
    let stub = try KeychainStub()
    try stub.write(.stdoutEchoNoStore)

    let error = thrown {
      try Keychain.setGenericPassword(
        service: service, account: "haacked", value: pasted, valueCharacters: SelfDriving.keyCharacters,
        security: stub.path)
    }

    for text in error.map(texts) ?? [] {
      #expect(!text.contains(pasted), "\(text)")
    }
  }

  @Test(.timeLimit(.minutes(1))) func aWriteThatHangsFailsAfterTheLimit() throws {
    let stub = try KeychainStub()
    try stub.write(.hang)
    let start = Date()

    #expect(throws: (any Error).self) {
      try Keychain.setGenericPassword(
        service: service, account: "haacked", value: pasted, valueCharacters: SelfDriving.keyCharacters,
        security: stub.path)
    }

    #expect(Date().timeIntervalSince(start) < 20)
  }
}

// MARK: - Risk 3: the save

/// Risk 3: these tests check four things after a save. `PostHogKey.read` returns the key. No argv holds it. There is
/// one item. Every failure is an error that holds no key.
@Suite struct PostHogKeySaveTests {
  @Test func withNoItemTheKeyIsSavedUnderTheUsersAccount() throws {
    let stub = try KeychainStub()

    try PostHogKey.save(pasted, security: stub.path)

    #expect(stub.items == [NSUserName(): pasted])
    #expect(try PostHogKey.read(security: stub.path) == pasted)
  }

  @Test(arguments: [NSUserName(), "phil.haack-2", "switchboard"])
  func anExistingItemIsUpdatedUnderItsOwnAccount(_ account: String) throws {
    let stub = try KeychainStub()
    try stub.seed(account: account, password: "phx_OLDKEY_kcwrite_000000")

    try PostHogKey.save(pasted, security: stub.path)

    #expect(stub.items == [account: pasted])
    #expect(stub.stdin.first?.contains(" -a \(account) ") == true)
  }

  /// An account that `security -i` can't take as one word is refused before any write, so no second item appears.
  @Test(arguments: [
    "has space", "quo\"te", "it's", "semi;colon", "dollar$x", "at@host", "tab\there", String(repeating: "a", count: 65),
    "ümlaut",
  ])
  func anExistingItemWhoseAccountIsUnsafeIsRefusedAndNothingIsWritten(_ account: String) throws {
    let stub = try KeychainStub()
    try stub.seed(account: account, password: "phx_OLDKEY_kcwrite_000000")

    let error = try #require(thrown { try PostHogKey.save(pasted, security: stub.path) })

    #expect(stub.writes.isEmpty)
    #expect(texts(error).contains { $0.contains("delete-generic-password -s switchboard-posthog") })
    #expect(stub.items == [account: "phx_OLDKEY_kcwrite_000000"])
  }

  /// An item exists, so sbd must write under its account. `security` prints an account with bytes it can't show as hex.
  /// It prints `<NULL>` for an empty account. sbd can't pass either back, so it refuses. An account it can't read never
  /// falls back to the user's account, which would add a second item.
  @Test(arguments: [
    #""acct"<blob>=0x706869406861636B  "phi@hack""#, #""acct"<blob>=0x00616263  "\000abc""#,
    #""acct"<blob>="a"b""#, #""acct"<blob>=<NULL>"#,
  ])
  func anAccountLineThatIsNotPlainTextIsRefused(_ line: String) throws {
    let stub = try KeychainStub()
    try stub.attributes(block(account: line))

    #expect(throws: (any Error).self) { try PostHogKey.save(pasted, security: stub.path) }

    #expect(stub.writes.isEmpty)
  }

  /// A failed lookup leaves the account unknown, so sbd writes nothing rather than guess one.
  @Test func aFailedAccountLookupIsRefusedAndNothingIsWritten() throws {
    let stub = try KeychainStub()
    try stub.fail(status: 51, stderr: "security: the keychain is locked")

    let error = try #require(thrown { try PostHogKey.save(pasted, security: stub.path) })

    #expect(texts(error).contains { $0.contains("couldn't read the login Keychain") }, "\(texts(error))")
    #expect(stub.writes.isEmpty)
  }

  /// `security -i` can exit 0 although its command failed, so only the read-back shows the failure.
  @Test func aWriteThatStoresNothingButExitsZeroFails() throws {
    let stub = try KeychainStub()
    try stub.write(.silent)

    let error = try #require(thrown { try PostHogKey.save(pasted, security: stub.path) })

    #expect(texts(error).contains { $0.contains("couldn't save the key") })
  }

  @Test(arguments: ["phx_OTHERKEY_kcwrite_999999", "", "   "])
  func aReadBackOfAnotherKeyOrNothingFails(_ value: String) throws {
    let stub = try KeychainStub()
    try stub.readBack(value)

    let error = try #require(thrown { try PostHogKey.save(pasted, security: stub.path) })

    #expect(texts(error).contains { $0.contains("couldn't save the key") })
    for text in texts(error) {
      #expect(!text.contains(pasted), "\(text)")
      #expect(value.trimmingCharacters(in: .whitespaces).isEmpty || !text.contains(value), "\(text)")
    }
  }

  enum Leak: String, CaseIterable, Sendable {
    case failEcho, stdoutEchoNoStore, stdoutEcho
  }

  /// `security` echoes the key on stderr or stdout. No error holds it.
  @Test(arguments: Leak.allCases)
  func aSaveWhoseSecurityEchoesTheKeyLeavesItOutOfEveryError(_ leak: Leak) throws {
    let stub = try KeychainStub()
    try stub.write(KeychainStub.WriteMode(rawValue: leak.rawValue)!)
    if leak == .stdoutEcho { try stub.readBack("phx_OTHERKEY_kcwrite_999999") }

    let error = try #require(thrown { try PostHogKey.save(pasted, security: stub.path) })

    for text in texts(error) {
      #expect(!text.contains(pasted), "\(leak): \(text)")
    }
  }

  @Test(arguments: [KeychainStub.WriteMode.store, .silent, .failEcho, .stdoutEcho])
  func noRunOfSecurityHasTheKeyInItsArguments(_ mode: KeychainStub.WriteMode) throws {
    let stub = try KeychainStub()
    try stub.seed(account: "haacked", password: "phx_OLDKEY_kcwrite_000000")
    try stub.write(mode)

    _ = thrown { try PostHogKey.save(pasted, security: stub.path) }

    #expect(!stub.calls.isEmpty)
    #expect(stub.calls.allSatisfy { !$0.contains(pasted) }, "\(stub.calls)")
  }

  @Test func aSecurityThatCannotRunFailsWithoutAWrite() {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString)").path

    #expect(throws: (any Error).self) { try PostHogKey.save(pasted, security: path) }
  }
}
