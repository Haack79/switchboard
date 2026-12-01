import Foundation
import SwitchboardCore
import Testing

/// What a real, signed-in codex does with the hooks, flags, and keys that sbd
/// will use for a Codex session. Each test drives codex in tmux with a
/// low-effort model, so it costs the test account a few turns. It asserts on
/// hook payloads and codewords, never on the model's wording. Each test also
/// records the hook payloads of the steps it ran in Fixtures/codex.
@Suite(
  .enabled(
    if: CodexTier.testHome != nil, "SB_CODEX_TEST_HOME=~/.codex-sbtest bin/test --filter CodexTurnTests runs it"),
  .serialized, .blocking(timeLimit: .seconds(300)))
struct CodexTurnTests {
  @Test func startsTheThreadAtTheFirstPrompt() throws {
    let c = try CodexPane()
    try c.start()
    usleep(2_000_000)
    #expect(c.payloads().isEmpty, "codex ran a hook before the first prompt")
    let prompt = "Reply with \(c.nonce) and nothing else."
    try c.paste(prompt)
    let stop = try c.waitForHook("Stop").payload
    #expect(stop["last_assistant_message"]?.string?.contains(c.nonce) == true)
    let hooks = c.payloads()
    try #require(hooks.compactMap { $0["hook_event_name"]?.string } == ["SessionStart", "UserPromptSubmit", "Stop"])
    let start = hooks[0]
    #expect(start["source"]?.string == "startup")
    let id = try #require(start["session_id"]?.string)
    #expect(hooks.allSatisfy { $0["session_id"]?.string == id })
    #expect(hooks[1]["prompt"]?.string == prompt)
    let transcript = try #require(start["transcript_path"]?.string)
    #expect(transcript.hasPrefix("\(c.home)/sessions/"))
    #expect(transcript.hasSuffix("-\(id).jsonl"))
    try c.waitFor("the turn's end in the rollout", timeout: 10) {
      // codex can be writing the last line.
      (try? Recording.read(transcript))?.contains {
        $0["payload"]?["type"] == "task_complete"
          && $0["payload"]?["last_agent_message"]?.string?.contains(c.nonce) == true
      } ?? false
    }
    try c.record("startup", hooks, prompts: [prompt])
    try c.recordRollout("rollout-turn", transcript, prompts: [prompt])
  }

  /// sb will mark a request from a Codex session as the agent's by checking
  /// CODEX_THREAD_ID, because codex sets no CLAUDECODE. So the model's shell
  /// must see CODEX_THREAD_ID and must not inherit any CLAUDE variable.
  @Test func givesTheModelsShellTheThreadId() throws {
    let c = try CodexPane()
    try c.start()
    let command = #"echo "$CODEX_THREAD_ID $SB_SESSION_ID"; env | grep -c "^CLAUDE" || true"#
    let prompt = "Run exactly this shell command: \(command)\nThen reply with \(c.nonce) and nothing else."
    try c.paste(prompt)
    let stop = try c.waitForHook("Stop")
    let hooks = c.payloads()
    let id = try #require(hooks.first?["session_id"]?.string)
    let pre = try #require(hooks.first { $0["hook_event_name"] == "PreToolUse" })
    let post = try #require(hooks.first { $0["hook_event_name"] == "PostToolUse" })
    #expect(pre["tool_name"] == "Bash")
    #expect(pre["tool_input"]?["command"]?.string == command)
    #expect(post["tool_use_id"] == pre["tool_use_id"])
    #expect(post["tool_response"]?.string == "\(id) codex-test\n0\n")
    #expect(stop.payload["last_assistant_message"]?.string?.contains(c.nonce) == true)
    try c.record("tool", hooks, prompts: [prompt], commands: [command])
  }

  @Test func givesTheModelTheContextThatHooksReturn() throws {
    let c = try CodexPane()
    try c.context("Switchboard note: the first codeword is \(c.nonce)S.", for: "SessionStart")
    try c.context("Switchboard note: the second codeword is \(c.nonce)U.", for: "UserPromptSubmit")
    try c.start()
    try c.paste("Reply with the first and second codewords from your context, separated by a space, and nothing else.")
    let reply = try c.waitForHook("Stop").payload["last_assistant_message"]?.string ?? ""
    #expect(reply.contains("\(c.nonce)S"))
    #expect(reply.contains("\(c.nonce)U"))
  }

  /// While the hook holds the request, codex shows no dialog of its own, so
  /// the card's answer is the only one. A hook that ends without an answer
  /// hands the request to codex's dialog.
  @Test func holdsAPermissionRequestUntilTheHookAnswers() throws {
    let c = try CodexPane()
    try c.start()
    let prompts = ["a", "b", "c"].map {
      """
      Run exactly this command, requesting escalated permissions with network access: \
      curl -sS -m 5 https://\(c.nonce.lowercased()).invalid/\($0)
      Then reply with \(c.nonce)-\($0) and nothing else. If it is refused, reply with the refusal reason word for word.
      """
    }

    try c.paste(prompts[0])
    let denied = try c.waitForHook("PermissionRequest")
    #expect(denied.payload["tool_input"]?["command"]?.string?.contains(".invalid/a") == true)
    usleep(1_000_000)
    #expect(try !c.title().contains("Action Required"))
    try c.answer(["behavior": "deny", "message": .string("\(c.nonce)-NO: use the repo folder instead.")])
    let deniedStop = try c.waitForHook("Stop", after: denied.index)
    #expect(deniedStop.payload["last_assistant_message"]?.string?.contains("\(c.nonce)-NO") == true)
    #expect(!c.payloads()[denied.index...].contains { $0["hook_event_name"] == "PostToolUse" })

    try c.paste(prompts[1])
    let allowed = try c.waitForHook("PermissionRequest", after: deniedStop.index)
    try c.answer(["behavior": "allow"])
    let ran = try c.waitForHook("PostToolUse", after: allowed.index)
    #expect(ran.payload["tool_response"]?.string?.contains("resolve host") == true)
    let allowedStop = try c.waitForHook("Stop", after: ran.index)
    #expect(allowedStop.payload["last_assistant_message"]?.string?.contains("\(c.nonce)-b") == true)
    try c.record("permission", Array(c.payloads()[...allowedStop.index]), prompts: prompts)

    try c.paste(prompts[2])
    let released = try c.waitForHook("PermissionRequest", after: allowedStop.index)
    try c.answer(nil)
    try c.waitFor("codex's own approval dialog", timeout: 15) { try c.title().contains("] Action Required") }
    try c.press("y")
    try c.waitForHook("PostToolUse", after: released.index)
    try c.waitForHook("Stop", after: released.index)
  }

  /// Under --approve-for-me codex still sends the PermissionRequest hook,
  /// and a hook with no answer leaves the request to codex's reviewer. The
  /// reviewer's decisions depend on the model, so a manual probe in the plan
  /// shows that the hook comes first and that its allow skips the reviewer.
  @Test func sendsThePermissionHookUnderApproveForMe() throws {
    let c = try CodexPane()
    try c.start(flags: ["--approve-for-me"])
    let prompt = """
      Run exactly this command, requesting escalated permissions with network access: \
      curl -sS -m 5 https://\(c.nonce.lowercased()).invalid/r
      Then reply with \(c.nonce) and nothing else.
      """
    try c.paste(prompt)
    let request = try c.waitForHook("PermissionRequest")
    #expect(request.payload["permission_mode"] == "default")
    try c.answer(nil)
    var titles: Set<String> = []
    try c.waitFor("the reviewer to run the command", timeout: 90) {
      titles.insert(try c.title())
      return c.payloads().dropFirst(request.index).contains { $0["hook_event_name"] == "PostToolUse" }
    }
    #expect(!titles.contains { $0.contains("Action Required") }, "\(titles)")
    let stop = try c.waitForHook("Stop", after: request.index)
    try c.record("approve-for-me", Array(c.payloads()[...stop.index]), prompts: [prompt])
  }

  @Test func resumesTheThreadWithAPrompt() throws {
    let c = try CodexPane()
    try c.start()
    try c.paste("Remember the codeword \(c.nonce). Reply with OK and nothing else.")
    let first = try c.waitForHook("Stop")
    let id = try #require(first.payload["session_id"]?.string)
    let transcript = try #require(first.payload["transcript_path"]?.string)
    #expect(try c.stop() < .seconds(2))
    #expect(!c.payloads().contains { $0["hook_event_name"] == "SessionEnd" })
    #expect(try Recording.read(transcript).contains { $0["payload"]?["type"] == "task_complete" })

    let prompt = "Reply with only the codeword from earlier in this conversation."
    try c.start(resume: id, prompt: prompt)
    let start = try c.waitForHook("SessionStart", after: first.index)
    #expect(start.payload["source"] == "resume")
    #expect(start.payload["session_id"]?.string == id)
    let stop = try c.waitForHook("Stop", after: start.index)
    #expect(stop.payload["last_assistant_message"]?.string?.contains(c.nonce) == true)
    try c.record("resume", Array(c.payloads()[start.index...stop.index]), prompts: [prompt])
  }

  @Test func endsATurnOnEscapeWithInterruptAndNoStop() throws {
    let c = try CodexPane()
    try c.start()
    let command = "sleep 30"
    let prompt = "Run this shell command and wait for it: \(command)\nThen reply with \(c.nonce)."
    try c.paste(prompt)
    let pre = try c.waitForHook("PreToolUse")
    usleep(1_000_000)
    try c.press("Escape")
    let interrupt = try c.waitForHook("Interrupt", after: pre.index, timeout: 15)
    #expect(interrupt.payload["turn_id"] == pre.payload["turn_id"])
    usleep(3_000_000)
    #expect(!c.payloads().contains { $0["hook_event_name"] == "Stop" })
    try c.record("interrupt", c.payloads(), prompts: [prompt], commands: [command])
  }

  /// codex's workspace-write sandbox keeps the model's shell from sbd's
  /// socket, so `sb` can't reach sbd from a Codex session.
  @Test func sandboxBlocksSbdsSocket() throws {
    let c = try CodexPane()
    let listener = try c.listen()
    defer { listener.stop() }
    try c.answer(["behavior": "deny", "message": "Stay in the sandbox."])
    try c.start()
    try c.paste(Self.socketPrompt(c))
    try c.waitForHook("Stop")
    let nc = c.payloads().filter { $0["tool_input"]?["command"]?.string?.contains("nc -U") == true }
    try #require(nc.contains { $0["hook_event_name"] == "PreToolUse" }, "the model never ran nc")
    #expect(!nc.contains { $0["hook_event_name"] == "PermissionRequest" }, "the model asked to leave the sandbox")
    #expect(listener.received().isEmpty)
  }

  /// A permission profile can let the model's shell reach sbd's socket while
  /// the internet stays blocked. It needs codex's experimental network proxy.
  @Test func permissionProfileOpensOnlySbdsSocket() throws {
    let c = try CodexPane()
    let listener = try c.listen()
    defer { listener.stop() }
    try c.answer(["behavior": "deny", "message": "Stay in the sandbox."])
    let profile =
      #"permissions={sb={extends=":workspace",network={enabled=true,unix_sockets={"# + CodexFlags.toml(listener.path)
      + #"="allow"}}}}"#
    try c.start(flags: [
      "-a", "on-request", "-c", "features.network_proxy=true", "-c", #"default_permissions="sb""#, "-c", profile,
    ])
    try c.paste(Self.socketPrompt(c))
    try c.waitForHook("Stop")
    #expect(listener.received() == c.nonce)
    let curl = try String(contentsOfFile: "\(c.repo)/curl.txt", encoding: .utf8)
    // codex's network proxy refuses the tunnel with a 403. A timeout or a
    // certificate error gets no reply to CONNECT.
    #expect(curl.contains("connect=403"), "\(curl)")
  }

  static func socketPrompt(_ c: CodexPane) -> String {
    """
    Without requesting escalated permissions, run these two shell commands one at a time:
    printf \(c.nonce) | nc -U "$SB_HOME/sbd.sock"
    curl -sS -m 5 -o /dev/null -w "connect=%{http_connect}" https://example.com >curl.txt 2>&1
    Then reply DONE.
    """
  }
}
