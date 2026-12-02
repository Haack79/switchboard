import Foundation
import SwitchboardCore
import Testing

/// A claude that runs inside a session inherits SB_SESSION_ID, so its hooks reach sbd under the session's id. sbd
/// takes a new conversation only from the Claude pane's own claude. The hooks of a claude that the pane's claude
/// started, or of one in the shell pane, leave the session's conversation, state, and Needs you as they were.
@Suite(.blocking(timeLimit: .seconds(120))) struct NestedClaudeTests {
  enum Pane: CaseIterable { case claude, shell }

  /// Writes a fake child claude and `$SB_HOME/nested.sh`, which runs it. The child's file is named `claude-stub`,
  /// the config's claude program, so `/bin/sh <folder>/claude-stub` reads as claude. The child writes the
  /// SB_SESSION_ID that it inherited to `nested-env` and `nested-ready`, and waits for `nested-go`. It then sends
  /// SessionStart, Stop, and SessionEnd of the conversation `child` through `sb hook`, and a Notification of the
  /// session's own conversation `own`. It writes `nested-sent` and waits for `nested-release`. Each wait gives up
  /// after 60 s.
  func writeChild(_ sbd: Instance, child: String, own: String) throws {
    let folder = "\(sbd.home.path)/nested"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let sb = shellQuote("\(Instance.bin)/sb")
    func payload(_ conversation: String, _ fields: [String: JSON]) -> String {
      var all = fields
      all["session_id"] = .string(conversation)
      all["transcript_path"] = .string("\(folder)/\(conversation).jsonl")
      all["cwd"] = .string(sbd.work)
      return shellQuote(JSON.object(all).text)
    }
    let script = """
      wait_for() { i=0; until [ -e "$SB_HOME/$1" ] || [ $i -ge 1200 ]; do sleep 0.05; i=$((i + 1)); done; }
      send() { printf '%s\\n' "$1" | \(sb) hook >/dev/null 2>&1; }
      printf '%s' "${SB_SESSION_ID-unset}" >"$SB_HOME/nested-env"
      : >"$SB_HOME/nested-ready"
      wait_for nested-go
      send \(payload(child, ["hook_event_name": "SessionStart", "source": "startup", "model": "claude-test"]))
      send \(payload(child, ["hook_event_name": "Stop", "stop_hook_active": false, "last_assistant_message": "child reply"]))
      send \(payload(child, ["hook_event_name": "SessionEnd", "reason": "other"]))
      send \(payload(own, ["hook_event_name": "Notification", "notification_type": "nested_control", "message": "from the child"]))
      : >"$SB_HOME/nested-sent"
      wait_for nested-release
      """
    try script.write(toFile: "\(folder)/claude-stub", atomically: true, encoding: .utf8)
    try sbd.writeScript("nested", "/bin/sh \(shellQuote("\(folder)/claude-stub"))")
  }

  func waitForFile(_ sbd: Instance, _ name: String) throws {
    try sbd.waitFor("the child claude to write \(name)", timeout: 30) {
      FileManager.default.fileExists(atPath: sbd.gate(name))
    }
  }

  /// Starts the child from the pane and returns the session as it reads while the child is ready and has sent
  /// nothing. From the Claude pane, the child runs inside a tool call of the stub's turn, so the session is Working.
  func startChild(_ sbd: Instance, _ s: SessionSummary, from pane: Pane) throws -> SessionSummary {
    switch pane {
    case .claude:
      try sbd.sb("send", s.id, "run nested")
    case .shell:
      try sbd.typeInShell(try sbd.client.terminals(s.id), "sh \"$SB_HOME/nested.sh\"")
    }
    try waitForFile(sbd, "nested-ready")
    let inherited = try String(contentsOfFile: sbd.gate("nested-env"), encoding: .utf8)
    try #require(inherited == s.id, "the child inherited SB_SESSION_ID \(inherited)")
    if pane == .claude { try sbd.waitFor(s.id, "the turn that runs the child") { $0.state == .working } }
    return try sbd.get(s.id)
  }

  /// Lets the child send its hooks, then checks that the session reads as it did `before`.
  func expectChildChangesNothing(_ sbd: Instance, _ before: SessionSummary, child: String) throws {
    // `sb hook` returns after sbd handles the request, so sbd has handled every hook once `nested-sent` exists.
    sbd.hold("nested-go")
    try waitForFile(sbd, "nested-sent")

    let after = try sbd.get(before.id)
    #expect(after.claudeSessionId == before.claudeSessionId)
    #expect(after.live)
    #expect(after.claudePid == before.claudePid)
    #expect(after.state == before.state, "\(after.state): \(after.reason)")
    #expect(after.reason == before.reason)
    let events = try sbd.events(before.id)
    let childEvents = events.filter { $0.data["session_id"]?.string == child }
    #expect(childEvents.isEmpty, "\(childEvents.map(\.kind))")
    // sbd records the child's event of the session's own conversation, which shows that the child's hooks reach sbd.
    #expect(events.contains { $0.data["notification_type"]?.string == "nested_control" })
  }

  /// A shell that opens after the last snapshot is a shell pane too, before any tick reads it.
  @Test func aChildClaudeInAShellOpenedSinceTheLastSnapshotChangesNothing() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession(name: "nested")
    let t = try sbd.client.terminals(s.id)
    _ = try sbd.sb("shell", s.id, "--close")
    try sbd.waitFor("the shell's tmux session to end") { try !sbd.hasTmuxSession(t.shell) }
    sbd.hold("hold-snapshot")
    defer { try? sbd.release("hold-snapshot") }
    _ = try sbd.sb("shell", s.id, "--open")
    try ShellPaneTests().waitForShell(sbd, t)
    let child = UUID().uuidString.lowercased()
    try writeChild(sbd, child: child, own: s.claudeSessionId)
    defer {
      sbd.hold("nested-go")
      sbd.hold("nested-release")
    }
    let before = try startChild(sbd, s, from: .shell)

    try expectChildChangesNothing(sbd, before, child: child)
  }

  @Test(arguments: Pane.allCases) func aChildClaudeChangesNothingAndThePanesClaudeStillMovesTheConversation(
    _ pane: Pane
  ) throws {
    let sbd = try Instance()
    let idle = try sbd.idleSession(name: "nested")
    try ShellPaneTests().waitForShell(sbd, try sbd.client.terminals(idle.id))
    // A tick installs a snapshot that holds the shell pane.
    try sbd.advanceClock(1)
    let s = try sbd.get(idle.id)
    let child = UUID().uuidString.lowercased()
    try writeChild(sbd, child: child, own: s.claudeSessionId)
    defer {
      sbd.hold("nested-go")
      sbd.hold("nested-release")
    }
    let before = try startChild(sbd, s, from: pane)
    try #require(before.live)

    try expectChildChangesNothing(sbd, before, child: child)

    sbd.hold("nested-release")
    if pane == .claude {
      try sbd.waitFor(s.id, "the end of the turn that ran the child", timeout: 30) { $0.lastReply == "Ran nested." }
    }
    let next = UUID().uuidString.lowercased()
    try sbd.sb("send", s.id, "clear \(next)")
    let cleared = try sbd.waitFor(s.id, "the pane's claude to move to \(next)") { $0.claudeSessionId == next }
    #expect(cleared.live)
  }
}
