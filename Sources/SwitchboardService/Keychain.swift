import Foundation
import SwitchboardCore

/// Reads of the login Keychain through `security`.
enum Keychain {
  enum Read {
    /// What `security` printed to stdout, untrimmed.
    case found(String)
    /// The Keychain has no item for the service.
    case notFound
    /// `security` exited with another status. The message names the status and holds stderr, never stdout.
    /// `stdout` holds what `security` printed there anyway, so that a caller can redact a copy of it from other text.
    case failed(String, stdout: String)
    /// `security` did not start.
    case cannotRun(Error)
  }

  /// The exit status of `security find-generic-password` when no item matches.
  private static let itemNotFound: Int32 = 44

  /// Runs `<security> find-generic-password -s <service> [-a <account>] -w`, which prints the item's password.
  /// `timedOut` is true when the run outlasted its 10 s limit, which can cut stdout short whatever the status.
  static func genericPassword(service: String, account: String? = nil, security: String = "/usr/bin/security") -> (
    read: Read, timedOut: Bool
  ) {
    let r: CommandResult
    do {
      let accountArgs = account.map { ["-a", $0] } ?? []
      r = try runCommand(security, ["find-generic-password", "-s", service] + accountArgs + ["-w"], timeout: 10)
    } catch {
      return (.cannotRun(error), false)
    }
    if r.status == itemNotFound { return (.notFound, r.timedOut) }
    guard let failure = failure(status: r.status, stderr: r.stderr) else { return (.found(r.stdout), r.timedOut) }
    return (.failed(failure, stdout: r.stdout), r.timedOut)
  }

  /// Why `security find-generic-password` failed, or nil when it succeeded or found no item.
  static func failure(status: Int32, stderr: String) -> String? {
    guard status != 0, status != itemNotFound else { return nil }
    return "security exited with status \(status): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
  }
}
