import Foundation
import SwitchboardCore

/// A stub of /usr/bin/security for config.json's `selfDriving.security`, so no test reads or writes the login
/// Keychain. It keeps its items as files under `security-state/items/<service>/<account>`.
///
/// - `find-generic-password -s <service> -w` prints the first item's password, or exits 44 when there is none.
/// - `find-generic-password -s <service>` prints that item's attribute block, as the real `security` does. The block's
///   first `<blob>=` line names the service, and only the `"acct"` line names the account.
/// - `-i` reads one `add-generic-password -U -s <service> -a <account> -w <password>` line from stdin and stores it,
///   or fails as `write(_:)` says.
///
/// It logs each run's arguments and each `-i` run's stdin.
struct FakeSecurity {
  /// How `security -i` answers.
  enum WriteMode: String, CaseIterable, Sendable {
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

  let path: String
  private let state: String

  /// A stub whose store holds `key` under `account`, or nothing when `key` is nil.
  init(in dir: String, key: String?, account: String = NSUserName()) throws {
    path = "\(dir)/security-stub"
    state = "\(dir)/security-state"
    try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    if let key { try answer(key: key, account: account) }
  }

  /// Makes the store hold only `key` under `account`, and ends any `fail`.
  func answer(key: String, account: String = NSUserName()) throws {
    try remove("fail.sh")
    try clearItems()
    try seed(account: account, key: key)
  }

  /// Adds an item to the store.
  func seed(account: String, key: String, service: String = SelfDriving.keychainService) throws {
    try FileManager.default.createDirectory(atPath: "\(state)/items/\(service)", withIntermediateDirectories: true)
    try key.write(toFile: "\(state)/items/\(service)/\(account)", atomically: true, encoding: .utf8)
  }

  func clearItems() throws { try remove("items") }

  /// Makes every run exit with the status after it prints the text to stdout and stderr.
  func fail(status: Int32, stdout: String = "", stderr: String = "") throws {
    try "printf '%s' '\(stdout)'\nprintf '%s' '\(stderr)' >&2\nexit \(status)\n".write(
      toFile: "\(state)/fail.sh", atomically: true, encoding: .utf8)
  }

  func write(_ mode: WriteMode) throws {
    try mode.rawValue.write(toFile: "\(state)/write-mode", atomically: true, encoding: .utf8)
  }

  /// Makes every `-w` read print this value in place of the stored password.
  func readBack(_ value: String) throws {
    try value.write(toFile: "\(state)/read-value", atomically: true, encoding: .utf8)
  }

  /// Prints this text for every `find-generic-password` without `-w`, whatever the store holds.
  func attributes(_ text: String) throws {
    try text.write(toFile: "\(state)/attributes", atomically: true, encoding: .utf8)
  }

  /// The arguments of each run, one line per run.
  var calls: [String] {
    ((try? String(contentsOfFile: "\(state)/calls.log", encoding: .utf8)) ?? "").split(separator: "\n").map(
      String.init)
  }

  /// The `-i` runs.
  var writes: [String] { calls.filter { $0 == "-i" || $0.hasPrefix("-i ") } }

  /// What each `-i` run read from stdin.
  var stdin: [String] {
    let text = (try? String(contentsOfFile: "\(state)/stdin.log", encoding: .utf8)) ?? ""
    return text.components(separatedBy: "\n--end--\n").filter { !$0.isEmpty }
  }

  /// The `switchboard-posthog` items by account.
  var items: [String: String] {
    let folder = "\(state)/items/\(SelfDriving.keychainService)"
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
    return Dictionary(
      uniqueKeysWithValues: names.map {
        ($0, (try? String(contentsOfFile: "\(folder)/\($0)", encoding: .utf8)) ?? "")
      })
  }

  private func remove(_ name: String) throws {
    let target = "\(state)/\(name)"
    if FileManager.default.fileExists(atPath: target) { try FileManager.default.removeItem(atPath: target) }
  }

  private var script: String {
    let dir = state
    return #"""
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
  }
}
