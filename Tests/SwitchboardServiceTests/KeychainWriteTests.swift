import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let pasted = "phx_PASTEDKEY_kcwrite_5e1b7a"
private let service = SelfDriving.keychainService

/// A stub of /usr/bin/security in a new folder, so no test reads or writes the login Keychain. It keeps its items as
/// files under `items/<service>/<account>`. `find-generic-password -s` prints the attribute block of the first item, or
/// exits 44 when there is none. `-w` prints the item's password. `-i` reads one `add-generic-password` line from stdin
/// and stores it, or fails as the write mode says. It logs each run's arguments and each `-i` run's stdin.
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

  let dir: String
  var path: String { "\(dir)/security" }

  init() throws {
    dir = FileManager.default.temporaryDirectory.appendingPathComponent("kc-write-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let script = #"""
      #!/bin/sh
      dir='\#(dir)'
      items="$dir/items"
      printf '%s\n' "$*" >> "$dir/calls.log"
      if [ -f "$dir/fail.sh" ]; then . "$dir/fail.sh"; fi
      mode=$(cat "$dir/write-mode" 2>/dev/null || echo store)
      case "$1" in
      find-generic-password)
        shift
        svc=""
        reveal=0
        while [ $# -gt 0 ]; do
          case "$1" in
          -s) svc="$2"; shift 2 ;;
          -w) reveal=1; shift ;;
          *) shift ;;
          esac
        done
        acct=$(ls "$items/$svc" 2>/dev/null | head -n 1)
        if [ -z "$acct" ] && [ ! -f "$dir/attributes" ]; then
          echo 'security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain.' >&2
          exit 44
        fi
        if [ "$reveal" = 1 ]; then
          if [ -f "$dir/read-value" ]; then cat "$dir/read-value"; else cat "$items/$svc/$acct"; fi
          printf '\n'
          exit 0
        fi
        if [ -f "$dir/attributes" ]; then cat "$dir/attributes"; exit 0; fi
        printf 'keychain: "/Users/sbtest/Library/Keychains/login.keychain-db"\n'
        printf 'version: 512\nclass: "genp"\nattributes:\n'
        printf '    0x00000007 <blob>="%s"\n' "$svc"
        printf '    0x00000008 <blob>=<NULL>\n'
        printf '    "acct"<blob>="%s"\n' "$acct"
        printf '    "cdat"<timedate>=0x32303236313230323130303030305A00  "20261202100000Z"\n'
        printf '    "svce"<blob>="%s"\n' "$svc"
        exit 0
        ;;
      -i)
        input=$(cat)
        printf '%s\n--end--\n' "$input" >> "$dir/stdin.log"
        case "$mode" in
        silent)
          echo 'security: SecKeychainItemCreateFromContent (<default>): The specified item already exists in the keychain.' >&2
          exit 0
          ;;
        failEcho)
          printf 'security: add-generic-password failed: %s\n' "$input" >&2
          exit 1
          ;;
        hang)
          exec sleep 30
          ;;
        stdoutEchoNoStore)
          printf '%s\n' "$input"
          exit 0
          ;;
        stdoutEcho)
          printf '%s\n' "$input"
          ;;
        esac
        set -f
        set -- $input
        cmd="$1"
        shift
        svc=""
        acct=""
        pw=""
        while [ $# -gt 0 ]; do
          case "$1" in
          -s) svc="$2"; shift 2 ;;
          -a) acct="$2"; shift 2 ;;
          -w) pw="$2"; shift 2 ;;
          *) shift ;;
          esac
        done
        if [ "$cmd" != add-generic-password ] || [ -z "$svc" ] || [ -z "$acct" ] || [ -z "$pw" ]; then
          echo "security: the stub can't run that command" >&2
          exit 0
        fi
        mkdir -p "$items/$svc"
        printf '%s' "$pw" > "$items/$svc/$acct"
        exit 0
        ;;
      esac
      echo "security stub: unexpected arguments" >&2
      exit 2
      """#
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
  }

  func seed(account: String, password: String) throws {
    try FileManager.default.createDirectory(atPath: "\(dir)/items/\(service)", withIntermediateDirectories: true)
    try password.write(toFile: "\(dir)/items/\(service)/\(account)", atomically: true, encoding: .utf8)
  }

  /// Prints this text for every `find-generic-password` without `-w`, whatever the store holds.
  func attributes(_ text: String) throws {
    try text.write(toFile: "\(dir)/attributes", atomically: true, encoding: .utf8)
  }

  func write(_ mode: WriteMode) throws {
    try mode.rawValue.write(toFile: "\(dir)/write-mode", atomically: true, encoding: .utf8)
  }

  /// Makes every `-w` read print this value in place of the stored password.
  func readBack(_ value: String) throws {
    try value.write(toFile: "\(dir)/read-value", atomically: true, encoding: .utf8)
  }

  /// The arguments of each run, one line per run.
  var calls: [String] { lines("calls.log") }

  /// What each `-i` run read from stdin.
  var stdin: [String] {
    let text = (try? String(contentsOfFile: "\(dir)/stdin.log", encoding: .utf8)) ?? ""
    return text.components(separatedBy: "\n--end--\n").filter { !$0.isEmpty }
  }

  /// The accounts that hold a `switchboard-posthog` item, with each item's password.
  var items: [String: String] {
    let folder = "\(dir)/items/\(service)"
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
    return Dictionary(
      uniqueKeysWithValues: names.map {
        ($0, (try? String(contentsOfFile: "\(folder)/\($0)", encoding: .utf8)) ?? "")
      })
  }

  var writes: [String] { calls.filter { $0 == "-i" || $0.hasPrefix("-i ") } }

  private func lines(_ name: String) -> [String] {
    ((try? String(contentsOfFile: "\(dir)/\(name)", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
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

    try Keychain.setGenericPassword(service: service, account: "haacked", password: pasted, security: stub.path)

    #expect(stub.calls == ["-i"])
    #expect(stub.stdin == ["add-generic-password -U -s switchboard-posthog -a haacked -w \(pasted)"])
    #expect(stub.items == ["haacked": pasted])
  }

  @Test func aFailedWriteNamesTheStatusAndNeitherTheKeyNorStdout() throws {
    let stub = try KeychainStub()
    try stub.write(.failEcho)

    let error = try #require(
      thrown {
        try Keychain.setGenericPassword(service: service, account: "haacked", password: pasted, security: stub.path)
      })

    #expect(texts(error).contains { $0.contains("1") })
    for text in texts(error) {
      #expect(!text.contains(pasted), "\(text)")
    }
  }

  @Test func aWriteThatPrintsTheKeyOnStdoutDoesNotCarryItIntoAnError() throws {
    let stub = try KeychainStub()
    try stub.write(.stdoutEchoNoStore)

    let error = thrown {
      try Keychain.setGenericPassword(service: service, account: "haacked", password: pasted, security: stub.path)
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
      try Keychain.setGenericPassword(service: service, account: "haacked", password: pasted, security: stub.path)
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
