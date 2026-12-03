import CryptoKit
import Foundation

/// The words of a Codex launch after the codex command:
/// `[resume <thread>] --no-daemon -c … [--approve-for-me] [-m <model>] [-- <prompt>]`.
///
/// `--no-daemon` runs the thread in the pane's own process, so the pane's environment reaches the hooks and the
/// model's shell, and SIGTERM ends the thread. Each hook comes with `-c hooks.<Event>`, and `-c hooks.state`
/// trusts exactly those hooks by the hash that Codex computes, so no hook of the account or the repo runs
/// without the user's own trust. The repo is trusted with an inline table, because Codex ignores the dotted form
/// `projects."<path>".trust_level`. The `sb` permission profile lets the model's shell reach only sbd's
/// socket. sbd never passes `--dangerously-bypass-hook-trust`, `--yolo`, `-s`, or network access.
///
/// Process passes its arguments in decomposed Unicode, which changes the bytes that Codex hashes. So the words go
/// into the pane's launcher script, never into a Process's arguments.
public struct CodexLaunch: Equatable, Sendable {
  /// The thread that a resume opens, or nil for a new thread.
  public var thread: String?
  /// The command of every hook, such as `'/path/to/sb' hook`.
  public var hookCommand: String
  /// The main checkout of the session's repo, with links resolved, or the folder outside a repo.
  public var project: String
  /// sbd's socket, which the permission profile opens to the model's shell.
  public var socket: String
  /// True in auto mode, where Codex's reviewer decides each permission request.
  public var reviewer: Bool
  /// Switchboard's instructions, which Codex's `developer_instructions` carries. They replace any that the
  /// account's config.toml sets.
  public var instructions: String?
  public var model: String?
  public var prompt: String?

  public init(
    thread: String?, hookCommand: String, project: String, socket: String, reviewer: Bool, instructions: String?,
    model: String?, prompt: String?
  ) {
    self.thread = thread
    self.hookCommand = hookCommand
    self.project = project
    self.socket = socket
    self.reviewer = reviewer
    self.instructions = instructions
    self.model = model
    self.prompt = prompt
  }

  public var words: [String] {
    // A thread id that is not a UUID could be read as a codex option, so it never reaches the command line.
    var words = (thread.flatMap { UUID(uuidString: $0) == nil ? nil : ["resume", $0] } ?? []) + ["--no-daemon"]
    let hooks = CodexHook.switchboard(command: hookCommand)
    for hook in hooks { words += ["-c", "hooks.\(hook.event)=\(hook.table)"] }
    let state = hooks.map { "\(Self.toml($0.key))={trusted_hash=\(Self.toml($0.trustedHash))}" }
    words += ["-c", "hooks.state={\(state.joined(separator: ","))}"]
    words += ["-c", "projects={\(Self.toml(project))={trust_level=\"trusted\"}}"]
    words += [
      "-c", "features.network_proxy=true", "-c", #"default_permissions="sb""#,
      "-c",
      #"permissions={sb={extends=":workspace",network={enabled=true,unix_sockets={"# + Self.toml(socket)
        + #"="allow"}}}}"#,
    ]
    if let instructions, !instructions.isEmpty { words += ["-c", "developer_instructions=\(Self.toml(instructions))"] }
    if reviewer { words.append("--approve-for-me") }
    if let model, !model.isEmpty { words += ["-m", model] }
    // `--` keeps a prompt that starts with a dash from reading as an option.
    if let prompt, !prompt.isEmpty { words += ["--", prompt] }
    return words
  }

  /// A TOML basic string. JSON writes one, because `JSON.text` escapes no slash, once DEL is escaped, which TOML
  /// requires and JSON does not.
  static func toml(_ text: String) -> String {
    JSON.string(text).text.replacingOccurrences(of: "\u{7F}", with: "\\u007F")
  }
}

/// A command hook that sbd passes to Codex with `-c`. Codex runs a hook from the command line only when the config
/// also holds the hook's trusted hash under its key.
struct CodexHook: Equatable, Sendable {
  /// The event as Codex's config names it, such as SessionStart.
  var event: String
  var command: String
  var timeout: Int

  /// The events whose hooks sbd passes: the ones that `SessionFacts` folds, and Interrupt, which ends a turn
  /// that Escape stopped. Codex sends no Stop then.
  static let events = [
    "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Stop",
    "Interrupt",
  ]
  /// Codex clamps the timeout of these events' hooks to 1 to 3 s and warns at start about a longer one.
  static let shortEvents: Set = ["SessionEnd", "Interrupt"]

  /// sbd's hook for each event. A PermissionRequest hook waits as long as a card holds it.
  static func switchboard(command: String) -> [CodexHook] {
    events.map {
      CodexHook(
        event: $0, command: command,
        timeout: $0 == "PermissionRequest" ? Card.holdSeconds : shortEvents.contains($0) ? 3 : 30)
    }
  }

  /// The event as Codex's trust keys and hashes name it, such as session_start.
  var label: String {
    event.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1_$2", options: .regularExpression).lowercased()
  }

  /// The hook's config, one group with one command handler.
  var table: String {
    "[{hooks=[{type=\"command\",command=\(CodexLaunch.toml(command)),timeout=\(timeout)}]}]"
  }

  /// The trust key of the only handler of the event's only group in the config that `-c` makes.
  var key: String { "/<session-flags>/config.toml:\(label):0:0" }

  /// Codex's hash of the hook's normalized identity: SHA-256 over compact JSON with sorted keys, which
  /// `JSON.text` writes.
  var trustedHash: String {
    let identity: JSON = [
      "event_name": .string(label),
      "hooks": [["type": "command", "command": .string(command), "timeout": .number(Double(timeout)), "async": false]],
    ]
    return "sha256:" + SHA256.hash(data: Data(identity.text.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}

/// Reads an account's Codex `config.toml`.
public enum CodexConfig {
  /// The project paths that the config marks `trust_level = "untrusted"`, as written. It reads the forms that
  /// TOML allows for the key `projects.<path>.trust_level`: a table header, a dotted key, and an inline table,
  /// with basic or literal strings. It skips any line that it can't read.
  public static func untrustedProjects(_ toml: String) -> [String] {
    var table: [String] = []
    var found: [String] = []
    var lines = toml.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).makeIterator()
    while let raw = lines.next() {
      var s = Scanner(String(raw))
      s.skipSpaces()
      if s.atEnd || s.peek == "#" { continue }
      if s.peek == "[" {
        s.advance()
        let array = s.peek == "["
        if array { s.advance() }
        if let path = s.keyPath() { table = path }
        continue
      }
      guard let key = s.keyPath(), s.take("=") else { continue }
      s.skipSpaces()
      // A multi-line string can hold text that reads as a table, so its lines are skipped.
      for quote in [String(repeating: "\"", count: 3), "'''"] where s.rest.hasPrefix(quote) {
        if !s.rest.dropFirst(3).contains(quote) {
          while let next = lines.next(), !next.contains(quote) {}
        }
      }
      for (path, value) in s.values(at: table + key) where value == "untrusted" {
        if path.count == 3, path[0] == "projects", path[2] == "trust_level" { found.append(path[1]) }
      }
    }
    return found
  }

  /// Reads one line of TOML from its start.
  private struct Scanner {
    var chars: [Character]
    var i = 0

    init(_ text: String) { chars = Array(text) }

    var atEnd: Bool { i >= chars.count }
    var peek: Character? { atEnd ? nil : chars[i] }
    var rest: String { String(chars[min(i, chars.count)...]) }

    mutating func advance() { i += 1 }

    mutating func skipSpaces() { while let c = peek, c == " " || c == "\t" { i += 1 } }

    mutating func take(_ c: Character) -> Bool {
      skipSpaces()
      guard peek == c else { return false }
      i += 1
      return true
    }

    /// A dotted key of bare, basic, and literal parts.
    mutating func keyPath() -> [String]? {
      var parts: [String] = []
      repeat {
        skipSpaces()
        guard let part = key() else { return nil }
        parts.append(part)
      } while take(".")
      return parts
    }

    mutating func key() -> String? {
      if peek == "\"" || peek == "'" { return string() }
      let start = i
      while let c = peek, c.isLetter || c.isNumber || c == "_" || c == "-" { i += 1 }
      return i > start ? String(chars[start..<i]) : nil
    }

    /// A one-line basic or literal string.
    mutating func string() -> String? {
      guard let quote = peek else { return nil }
      let start = i
      i += 1
      while let c = peek, c != quote {
        i += quote == "\"" && c == "\\" ? 2 : 1
      }
      guard peek == quote else { return nil }
      i += 1
      let body = String(chars[(start + 1)..<(i - 1)])
      return quote == "'" ? body : JSON.parse("\"\(body)\"")?.string
    }

    /// The strings that the value holds, each with its full key. An inline table's values count, and other values
    /// are skipped.
    mutating func values(at path: [String]) -> [([String], String)] {
      skipSpaces()
      if peek == "\"" || peek == "'" { return string().map { [(path, $0)] } ?? [] }
      guard take("{") else { return [] }
      var out: [([String], String)] = []
      while !take("}") {
        guard let key = keyPath(), take("=") else { return out }
        out += values(at: path + key)
        guard take(",") || peekAfterSpaces == "}" else { return out }
      }
      return out
    }

    var peekAfterSpaces: Character? {
      var j = i
      while j < chars.count, chars[j] == " " || chars[j] == "\t" { j += 1 }
      return j < chars.count ? chars[j] : nil
    }
  }
}
