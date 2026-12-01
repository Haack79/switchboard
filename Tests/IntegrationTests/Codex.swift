import CryptoKit
import Foundation
import SwitchboardCore
import Testing

/// The real codex tier. `SB_TEST_CODEX=1 bin/test --filter CodexTests` turns
/// it on. SB_TEST_CODEX_PATH picks the codex binary. Without it, the tier
/// uses the one on PATH. The tier never reads or writes the user's ~/.codex:
/// each test makes its own CODEX_HOME.
enum CodexTier {
  static let enabled = ProcessInfo.processInfo.environment["SB_TEST_CODEX"] != nil
  static let codex: String? = {
    if let path = ProcessInfo.processInfo.environment["SB_TEST_CODEX_PATH"] { return findExecutable(path) }
    return findExecutable("codex")
  }()
}

/// A command hook that sbd passes to codex with `-c`. Codex 0.161 runs a hook
/// from the command line only when the config also holds the hook's trusted
/// hash under its key (codex-rs/hooks/src/engine/discovery.rs).
struct CodexHook {
  /// The event as codex's config names it, such as SessionStart.
  var event: String
  var command: String
  var timeout: Int?

  /// The event as codex's trust keys and hashes name it, such as session_start.
  var label: String {
    event.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1_$2", options: .regularExpression).lowercased()
  }

  /// The timeout that codex gives the hook. Codex clamps SessionEnd and
  /// Interrupt hooks to 1 to 3 s with a default of 1 s. Every other hook
  /// defaults to 600 s.
  var effectiveTimeout: Int {
    ["SessionEnd", "Interrupt"].contains(event) ? min(max(timeout ?? 1, 1), 3) : max(timeout ?? 600, 1)
  }

  /// Codex hashes the hook's normalized identity: SHA-256 over compact JSON
  /// with sorted keys, the same bytes that `JSON.text` writes.
  var trustedHash: String {
    let identity: JSON = [
      "event_name": .string(label),
      "hooks": [
        ["type": "command", "command": .string(command), "timeout": .number(Double(effectiveTimeout)), "async": false]
      ],
    ]
    return "sha256:" + SHA256.hash(data: Data(identity.text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// The trust key of the hook when it is the only handler of the event's
  /// only group in the config file `source`. Hooks from `-c` belong to a
  /// file that doesn't exist, named `/<session-flags>/config.toml`.
  func key(source: String = "/<session-flags>/config.toml") -> String { "\(source):\(label):0:0" }
}

/// The `-c` arguments that sbd passes to codex.
enum CodexFlags {
  /// The hooks, at most one per event, and then their trust unless
  /// `trusted` is false. Codex merges `hooks.state` into the user's own
  /// table, so the user's trust for their own hooks stays.
  static func hooks(_ hooks: [CodexHook], trusted: Bool = true) -> [String] {
    precondition(Set(hooks.map(\.event)).count == hooks.count, "one hook per event")
    var args: [String] = []
    for hook in hooks {
      let timeout = hook.timeout.map { ",timeout=\($0)" } ?? ""
      args += ["-c", "hooks.\(hook.event)=[{hooks=[{type=\"command\",command=\(toml(hook.command))\(timeout)}]}]"]
    }
    if trusted {
      let state = hooks.map { "\(toml($0.key()))={trusted_hash=\(toml($0.trustedHash))}" }
      args += ["-c", "hooks.state={\(state.joined(separator: ","))}"]
    }
    return args
  }

  /// Trusts the folder as a project, which also loads the folder's own
  /// `.codex` hooks as untrusted ones. Codex ignores the dotted form
  /// `projects."<path>".trust_level`, because the dots in the path break the
  /// key path, so this passes an inline table.
  static func trustProject(_ path: String) -> [String] {
    ["-c", "projects={\(toml(path))={trust_level=\"trusted\"}}"]
  }

  /// A TOML basic string. JSON writes one, because `JSON.text` escapes no slash.
  static func toml(_ text: String) -> String { JSON.string(text).text }
}

/// A fresh CODEX_HOME and a git repo to run codex in, removed afterwards.
/// Both are real paths, because codex keys projects and trust by path.
final class CodexScratch {
  let base: String
  let home: String
  let repo: String

  init() throws {
    let made = FileManager.default.temporaryDirectory.appendingPathComponent("sb-codex-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
    guard let real = realpath(made, nil) else { throw TestError(description: "can't resolve \(made)") }
    base = String(cString: real)
    free(real)
    home = "\(base)/home"
    repo = "\(base)/repo"
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    try makeRepo(repo)
  }

  deinit { try? FileManager.default.removeItem(atPath: base) }

  /// Makes a git repo at the path.
  func makeRepo(_ path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    let git = try runCommand("/usr/bin/git", ["init", "-q", path])
    if git.status != 0 { throw TestError(description: "git init failed: \(git.problem)") }
  }

  /// Writes the file, making its folder first.
  func write(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
      atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
  }

  /// The hooks that codex finds in `cwd` with the arguments, as
  /// `codex app-server`'s `hooks/list` reports them. It needs no login.
  func hooks(_ args: [String], cwd: String? = nil) throws -> [JSON] {
    guard let codex = CodexTier.codex else {
      throw TestError(description: "can't find codex. Set SB_TEST_CODEX_PATH to its path")
    }
    let folder = cwd ?? repo
    // Process passes its arguments in decomposed Unicode, which changes the
    // bytes that codex hashes. sbd starts an agent from a script file, which
    // keeps them, so this does too.
    let script = "\(base)/app-server.sh"
    try (["exec", codex, "app-server"] + args).map(shellQuote).joined(separator: " ")
      .write(toFile: script, atomically: true, encoding: .utf8)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = [script]
    p.currentDirectoryURL = URL(fileURLWithPath: folder)
    p.environment = ProcessInfo.processInfo.environment.merging(["CODEX_HOME": home]) { $1 }
    let input = Pipe()
    let output = Pipe()
    p.standardInput = input
    p.standardOutput = output
    p.standardError = output
    try p.run()
    // Ending the process closes its output, which ends the read below.
    let stop = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: stop)
    defer {
      stop.cancel()
      try? input.fileHandleForWriting.close()
      if p.isRunning { p.terminate() }
      p.waitUntilExit()
    }
    let requests: [JSON] = [
      [
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": ["clientInfo": ["name": "sb-tests", "version": "0"], "capabilities": ["experimentalApi": true]],
      ],
      ["jsonrpc": "2.0", "method": "initialized"],
      ["jsonrpc": "2.0", "id": 2, "method": "hooks/list", "params": ["cwds": [.string(folder)]]],
    ]
    input.fileHandleForWriting.write(Data(requests.map { $0.text + "\n" }.joined().utf8))
    // codex app-server exits when its input closes, before it answers, so
    // the input stays open until the answer arrives.
    var received = Data()
    while true {
      let chunk = output.fileHandleForReading.availableData
      if chunk.isEmpty {
        throw TestError(
          description: "codex app-server ended without listing hooks:\n\(String(decoding: received, as: UTF8.self))")
      }
      received.append(chunk)
      for line in String(decoding: received, as: UTF8.self).split(separator: "\n") {
        guard let reply = JSON.parse(String(line)), reply["id"]?.int == 2 else { continue }
        if let error = reply["error"] { throw TestError(description: "hooks/list failed: \(error.text)") }
        let found = reply["result"]?["data"]?.array?.first
        if let errors = found?["errors"]?.array, !errors.isEmpty {
          throw TestError(description: "codex reported hook errors: \(JSON.array(errors).text)")
        }
        return found?["hooks"]?.array ?? []
      }
    }
  }
}
