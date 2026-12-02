import Foundation
import SwitchboardCore

/// Reads and writes of the login Keychain through `security`.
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

  /// Runs `<security> find-generic-password -s <service> -w`, which prints the item's password. `timedOut` is true
  /// when the run outlasted its 10 s limit, which can cut stdout short whatever the status.
  static func genericPassword(service: String, security: String = "/usr/bin/security") -> (read: Read, timedOut: Bool) {
    let r: CommandResult
    do {
      r = try runCommand(security, ["find-generic-password", "-s", service, "-w"], timeout: 10)
    } catch {
      return (.cannotRun(error), false)
    }
    if r.status == itemNotFound { return (.notFound, r.timedOut) }
    guard let failure = failure(status: r.status, stderr: r.stderr) else { return (.found(r.stdout), r.timedOut) }
    return (.failed(failure, stdout: r.stdout), r.timedOut)
  }

  /// Why a write or a lookup failed. Its message holds the status and stderr, never stdout.
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  /// The account of the service's item, or nil when the Keychain has none. An item without an account line answers
  /// an empty account, which no caller can pass on. It runs
  /// `<security> find-generic-password -s <service>`, which prints the item's attributes but not its password.
  static func account(service: String, security: String) throws -> String? {
    let r = try run(security, ["find-generic-password", "-s", service])
    if r.status == itemNotFound { return nil }
    if let failure = failure(status: r.status, stderr: r.stderr) { throw Failure(description: failure) }
    return account(attributes: r.stdout) ?? ""
  }

  /// The value of the `"acct"<blob>=` line of `find-generic-password`'s attributes: the text inside its quotes, or
  /// the rest of the line when it has none, such as `<NULL>` or a hex form. nil when no such line exists.
  static func account(attributes: String) -> String? {
    let prefix = "\"acct\"<blob>="
    for line in attributes.split(whereSeparator: \.isNewline) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard trimmed.hasPrefix(prefix) else { continue }
      let value = trimmed.dropFirst(prefix.count)
      if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { return String(value.dropFirst().dropLast()) }
      return String(value)
    }
    return nil
  }

  /// Adds or updates (`-U`) the service's item for the account. The password goes to `<security> -i` on stdin, so
  /// no argv that `ps` shows holds it. The caller must pass words that need no quoting. `security -i` can exit 0
  /// after its command failed, so the caller reads the item back.
  static func setGenericPassword(service: String, account: String, password: String, security: String) throws {
    let command = "add-generic-password -U -s \(service) -a \(account) -w \(password)\n"
    let r = try run(security, ["-i"], input: Data(command.utf8))
    guard r.status == 0 else {
      // `security -i` can echo the command line, which holds the password, on stderr.
      let stderr = r.stderr.replacingOccurrences(of: password, with: "[key]")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw Failure(description: "security exited with status \(r.status): \(stderr)")
    }
  }

  /// Runs `security` with a 10 s limit. It throws when `security` outlasts the limit.
  private static func run(_ security: String, _ args: [String], input: Data? = nil) throws -> CommandResult {
    let r = try runCommand(security, args, input: input, timeout: 10)
    if r.timedOut { throw Failure(description: "\(security) did not answer within 10 s") }
    return r
  }

  /// Why `security find-generic-password` failed, or nil when it succeeded or found no item.
  static func failure(status: Int32, stderr: String) -> String? {
    guard status != 0, status != itemNotFound else { return nil }
    return "security exited with status \(status): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
  }
}
