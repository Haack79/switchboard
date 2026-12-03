import CryptoKit
import Foundation
import Testing

@testable import SwitchboardCore

/// One rollout line of `type` with `payload`, written at `time`.
private func line(_ type: String, _ payload: JSON, at time: String = "2026-12-02T10:00:00.000Z") -> String {
  JSON.object(["timestamp": .string(time), "type": .string(type), "payload": payload]).text
}

private func eventMsg(_ payload: JSON, at time: String = "2026-12-02T10:00:00.000Z") -> String {
  line("event_msg", payload, at: time)
}

/// A message in the form of Codex 0.172, which wraps it in an `item_completed` event.
private func item(_ type: String, _ text: String, at time: String = "2026-12-02T10:00:00.000Z") -> String {
  eventMsg(
    [
      "type": "item_completed", "item": ["type": .string(type), "content": [["type": "Text", "text": .string(text)]]],
    ], at: time)
}

private func rollout(_ lines: [String]) throws -> CodexRollout {
  let path = "\(try tempFolder())/rollout-2026-12-02T10-00-00-t1.jsonl"
  try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
  return CodexRollout(path: path, machine: LocalMachine())
}

private let oldForm = [
  eventMsg(["type": "user_message", "message": "fix the bug"], at: "2026-12-02T10:00:00.000Z"),
  eventMsg(["type": "agent_message", "message": "Looking"], at: "2026-12-02T10:00:01.000Z"),
  eventMsg(["type": "token_count", "info": .null], at: "2026-12-02T10:00:02.000Z"),
  eventMsg(["type": "agent_message", "message": "Fixed it"], at: "2026-12-02T10:00:03.000Z"),
  eventMsg(["type": "task_complete", "last_agent_message": "Fixed it"], at: "2026-12-02T10:00:04.000Z"),
]

private let newForm = [
  item("UserMessage", "fix the bug", at: "2026-12-02T10:00:00.000Z"),
  line("response_item", ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "x"]]]),
  item("AgentMessage", "Fixed it", at: "2026-12-02T10:00:03.000Z"),
  eventMsg(["type": "task_complete", "last_agent_message": "Fixed it"], at: "2026-12-02T10:00:04.000Z"),
]

@Suite struct CodexRolloutMessages {
  @Test func theOldFormGivesThePromptAndEachReplyInOrder() throws {
    let messages = try rollout(oldForm).messages(limit: 10, mark: nil)

    #expect(messages.map(\.role) == [.user, .assistant, .assistant])
    #expect(messages.map(\.text) == ["fix the bug", "Looking", "Fixed it"])
  }

  @Test func theNewFormReadsItemCompletedAndSkipsResponseItems() throws {
    let messages = try rollout(newForm).messages(limit: 10, mark: nil)

    #expect(messages.map(\.text) == ["fix the bug", "Fixed it"])
    #expect(messages.map(\.role) == [.user, .assistant])
  }

  @Test func theLimitKeepsTheNewestMessages() throws {
    let messages = try rollout(oldForm).messages(limit: 2, mark: nil)

    #expect(messages.map(\.text) == ["Looking", "Fixed it"])
  }

  @Test func aMarkReadsBackToTheSentPromptAndMarksIt() throws {
    let mark = SentMark(sent: 7, conversation: "t1", from: 0, before: nil, text: "fix the bug")

    let messages = try rollout(oldForm).messages(limit: 1, mark: mark)

    #expect(messages.map(\.text) == ["fix the bug", "Looking", "Fixed it"])
    #expect(messages.map(\.sent) == [7, nil, nil])
  }

  @Test func aMarkThatStartsAfterThePromptMarksNothing() throws {
    let r = try rollout(oldForm)
    let from = try #require(LocalMachine().size(r.path)) - 1
    let mark = SentMark(sent: 7, conversation: "t1", from: from, before: nil, text: "fix the bug")

    #expect(r.messages(limit: 10, mark: mark).allSatisfy { $0.sent == nil })
  }

  @Test func aMessageCarriesItsLinesTime() throws {
    let messages = try rollout(oldForm).messages(limit: 1, mark: nil)

    #expect(messages.first?.t == Transcript.milliseconds("2026-12-02T10:00:03.000Z"))
  }

  @Test(arguments: [oldForm, newForm])
  func thePromptCountsAsAUserMessage(_ lines: [String]) throws {
    let r = try rollout(lines)

    #expect(r.hasUserMessage(holding: "fix the bug", from: 0))
    #expect(!r.hasUserMessage(holding: "Fixed it", from: 0))
  }

  @Test(arguments: [oldForm, newForm])
  func theTailsReplyIsTheTurnsLastMessage(_ lines: [String]) throws {
    let tail = try rollout(lines).tail()

    #expect(tail.lastReply == "Fixed it")
    #expect(tail.lastActivity == Transcript.milliseconds("2026-12-02T10:00:04.000Z"))
  }

  @Test func aTurnStillRunningGivesItsNewestAgentMessage() throws {
    let tail = try rollout(Array(oldForm.prefix(2))).tail()

    #expect(tail.lastReply == "Looking")
  }

  @Test func theContextIsTheAgentsMessagesNewestLast() throws {
    let context = try rollout(oldForm).context(anchor: .end, steps: 5)

    #expect(context.anchored)
    #expect(context.steps.map(\.text) == ["Looking", "Fixed it"])
  }
}

/// A `session_meta` line.
private func meta(
  id: String = "t1", cwd: String = "/repo", originator: String = "codex-tui", source: JSON = "cli",
  parent: JSON = .null
) -> Data {
  Data(
    line(
      "session_meta",
      [
        "id": .string(id), "timestamp": "2026-12-02T10:00:00.000Z", "cwd": .string(cwd),
        "originator": .string(originator), "source": source, "parent_thread_id": parent,
      ]
    ).utf8)
}

@Suite struct CodexThreadMeta {
  @Test func theInteractiveCLIsThreadIsTUI() throws {
    let m = try #require(CodexRollout.meta(meta(), path: "/p"))

    #expect(m == CodexRollout.Meta(id: "t1", path: "/p", started: 1_796_205_600_000, cwd: "/repo", isTUI: true))
  }

  @Test func execIsNotTUI() throws {
    #expect(try #require(CodexRollout.meta(meta(originator: "codex_exec", source: "exec"), path: "/p")).isTUI == false)
  }

  @Test func anIDEIsNotTUI() throws {
    #expect(try #require(CodexRollout.meta(meta(source: "vscode"), path: "/p")).isTUI == false)
  }

  @Test func theReviewerIsNotTUI() throws {
    let guardian = meta(source: ["subagent": ["other": "guardian"]], parent: "t0")

    #expect(try #require(CodexRollout.meta(guardian, path: "/p")).isTUI == false)
  }

  @Test func aLineThatIsNotSessionMetaIsNoThread() {
    #expect(CodexRollout.meta(Data(eventMsg(["type": "user_message", "message": "x"]).utf8), path: "/p") == nil)
  }

  @Test func theNameGivesTheLocalStartTime() throws {
    let started = try #require(CodexRollout.startTime("rollout-2026-12-02T10-00-05-0199aa.jsonl"))
    var c = DateComponents(year: 2026, month: 12, day: 2, hour: 10, minute: 0, second: 5)
    c.timeZone = .current

    #expect(started == Int64(try #require(Calendar(identifier: .gregorian).date(from: c)).timeIntervalSince1970 * 1000))
  }

  @Test func theScanListsOnlyThreadsThatStartedSinceTheLaunch() throws {
    let home = try tempFolder()
    let since = Transcript.milliseconds("2026-12-02T10:00:00.000Z")!
    for folder in CodexRollout.dayFolders(home: home, from: since, to: since) {
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      for (id, time) in [("old", "2026-12-02T09:58:00.000Z"), ("new", "2026-12-02T10:00:01.000Z")] {
        let text = line(
          "session_meta",
          ["id": .string(id), "timestamp": .string(time), "cwd": "/repo", "originator": "codex-tui", "source": "cli"])
        try (text + "\n").write(toFile: "\(folder)/rollout-x-\(id).jsonl", atomically: true, encoding: .utf8)
      }
    }

    var cache = CodexRollout.ScanCache()
    let threads = CodexRollout.threads(home: home, since: since, now: since + 1000, on: LocalMachine(), cache: &cache)

    #expect(threads.map(\.id) == ["new"])
  }
}

@Suite struct CodexUntrustedProjects {
  @Test(arguments: [
    "[projects.\"/repo\"]\ntrust_level = \"untrusted\"",
    "[projects.'/repo']\ntrust_level = 'untrusted'",
    "projects.\"/repo\".trust_level = \"untrusted\"",
    "projects = { \"/repo\" = { trust_level = \"untrusted\" } }",
    "[projects]\n\"/repo\" = { trust_level = \"untrusted\" }",
    "[projects]\n\"/repo\".trust_level = \"untrusted\"",
    "[projects.\"/repo\"] # mine\r\ntrust_level = \"untrusted\" # for now\r\n",
    "[[profiles]]\nname = \"x\"\n[projects.\"/repo\"]\ntrust_level = \"untrusted\"",
  ])
  func eachFormOfTheKeyIsRead(_ toml: String) {
    #expect(CodexConfig.untrustedProjects(toml) == ["/repo"])
  }

  @Test func aTrustedProjectIsNotListed() {
    #expect(CodexConfig.untrustedProjects("[projects.\"/repo\"]\ntrust_level = \"trusted\"").isEmpty)
  }

  @Test func anUntrustedValueUnderAnotherKeyIsNotListed() {
    #expect(CodexConfig.untrustedProjects("[other.\"/repo\"]\ntrust_level = \"untrusted\"").isEmpty)
  }

  @Test func aTableHeaderInsideAMultiLineStringIsSkipped() {
    let toml = "note = \"\"\"\n[projects.\"/repo\"]\n\"\"\"\ntrust_level = \"untrusted\""

    #expect(CodexConfig.untrustedProjects(toml).isEmpty)
  }

  @Test func aPathWithAnEscapedQuoteKeepsIt() {
    #expect(CodexConfig.untrustedProjects(#"projects."/a\"b".trust_level = "untrusted""#) == [#"/a"b"#])
  }
}

@Suite struct CodexLaunchWords {
  private func launch(
    thread: String? = nil, reviewer: Bool = false, instructions: String? = nil, model: String? = nil,
    prompt: String? = nil
  ) -> [String] {
    CodexLaunch(
      thread: thread, hookCommand: "'/bin/sb' hook", project: "/repo", socket: "/sb/sbd.sock", reviewer: reviewer,
      instructions: instructions, model: model, prompt: prompt
    ).words
  }

  /// The value of the last `-c developer_instructions=`, as the TOML basic string reads.
  private func instructions(_ words: [String]) -> String? {
    let key = "developer_instructions="
    return words.last { $0.hasPrefix(key) }.flatMap { JSON.parse(String($0.dropFirst(key.count)))?.string }
  }

  @Test func theInstructionsPassAsATOMLStringBeforeThePrompt() throws {
    let text = "Say \"hi\" to C:\\tmp/é\n\tthen stop.\u{7F}"

    let words = launch(instructions: text, prompt: "go")

    #expect(instructions(words) == text)
    let at = try #require(words.firstIndex { $0.hasPrefix("developer_instructions=") })
    #expect(at < words.firstIndex(of: "--")!)
    #expect(!words[at].contains("\u{7F}"), "TOML requires DEL escaped")
  }

  @Test func noInstructionsPassNoWord() {
    #expect(!launch(instructions: "").contains { $0.hasPrefix("developer_instructions") })
    #expect(!launch().contains { $0.hasPrefix("developer_instructions") })
  }

  @Test func aResumeStartsWithTheThread() {
    let thread = "0197a3c2-5b1e-7c4a-9d2f-3e8b6a1c4d70"
    #expect(Array(launch(thread: thread).prefix(3)) == ["resume", thread, "--no-daemon"])
  }

  @Test func aThreadThatIsNotAUUIDPassesNoResume() {
    #expect(Array(launch(thread: "--dangerously-bypass-approvals-and-sandbox").prefix(1)) == ["--no-daemon"])
  }

  @Test func aNewThreadPassesNoResume() {
    #expect(launch().first == "--no-daemon")
  }

  @Test func thePromptFollowsADoubleDashAtTheEnd() {
    #expect(Array(launch(model: "gpt-5", prompt: "-x").suffix(4)) == ["-m", "gpt-5", "--", "-x"])
  }

  @Test func anEmptyPromptOrModelPassesNoWord() {
    let words = launch(model: "", prompt: "")

    #expect(!words.contains("--") && !words.contains("-m"))
  }

  @Test func onlyTheReviewerPassesApproveForMe() {
    #expect(launch(reviewer: true).contains("--approve-for-me"))
    #expect(!launch().contains("--approve-for-me"))
  }

  @Test func eachHookHasTheTrustedHashOfItsOwnTable() throws {
    let words = launch()
    let state = try #require(words.first { $0.hasPrefix("hooks.state=") })
    for hook in CodexHook.switchboard(command: "'/bin/sb' hook") {
      #expect(words.contains("hooks.\(hook.event)=\(hook.table)"))
      #expect(state.contains("\"\(hook.key)\"={trusted_hash=\"\(hook.trustedHash)\"}"))
    }
  }

  @Test func theHashIsSHA256OfTheSortedCompactIdentity() {
    let hook = CodexHook(event: "SessionStart", command: "sb hook", timeout: 30)

    #expect(hook.label == "session_start")
    #expect(hook.key == "/<session-flags>/config.toml:session_start:0:0")
    #expect(
      hook.trustedHash
        == "sha256:"
        + sha256(
          #"{"event_name":"session_start","hooks":[{"async":false,"command":"sb hook","timeout":30,"type":"command"}]}"#
        ))
  }

  @Test func shortEventsWaitAtMostThreeSeconds() {
    for hook in CodexHook.switchboard(command: "c") where CodexHook.shortEvents.contains(hook.event) {
      #expect(hook.timeout <= 3)
    }
  }
}

private func sha256(_ text: String) -> String {
  SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

@Suite struct CodexSystemPrompt {
  @Test func claudeKeepsTheWholePrompt() {
    let settings = TriageSettings()

    #expect(settings.systemPrompt(for: .claude) == settings.systemPrompt)
    #expect(settings.systemPrompt.hasPrefix(TriageSettings.choiceGuidance))
  }

  @Test func codexGetsTheDefaultPromptWithoutAskUserQuestion() {
    let codex = TriageSettings().systemPrompt(for: .codex)

    #expect(!codex.contains("AskUserQuestion"), "\(codex)")
    #expect(codex.hasPrefix(TriageSettings.codexDecisions))
    #expect(codex.contains("sb summary set"))
  }

  @Test func aCustomPromptGetsTheCodexChoiceRule() {
    var settings = TriageSettings()
    settings.systemPrompt = "\(TriageSettings.choiceGuidance) Run the tests first."

    #expect(settings.systemPrompt(for: .codex) == "\(TriageSettings.codexChoice) Run the tests first.")
  }

  @Test func aCustomPromptWithoutTheChoiceRuleGoesUnchanged() {
    var settings = TriageSettings()
    settings.systemPrompt = "Run the tests first."

    #expect(settings.systemPrompt(for: .codex) == "Run the tests first.")
  }
}

/// A machine that records each path that it reads from.
private final class ReadCounter: ForwardingMachine, @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []

  var reads: [String] { lock.withLock { paths } }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    lock.withLock { paths.append(path) }
    return LocalMachine().read(path, from: offset, count: count)
  }
}

@Suite struct CodexThreadScanCache {
  private func write(_ id: String, cwd: String = "/repo", source: JSON = "cli", in folder: String) throws -> String {
    let text = line(
      "session_meta",
      [
        "id": .string(id), "timestamp": "2026-12-02T10:00:01.000Z", "cwd": .string(cwd), "originator": "codex-tui",
        "source": source,
      ])
    let path = "\(folder)/rollout-x-\(id).jsonl"
    try (text + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    return path
  }

  @Test func aLaterScanReadsNoRolloutThatAnEarlierScanReadWhole() throws {
    let home = try tempFolder()
    let since = Transcript.milliseconds("2026-12-02T10:00:00.000Z")!
    let folder = try #require(CodexRollout.dayFolders(home: home, from: since, to: since).first)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    _ = try write("mine", in: folder)
    _ = try write("ide", source: "vscode", in: folder)
    try "{\"type\":\"event_msg\"}\n".write(toFile: "\(folder)/rollout-x-junk.jsonl", atomically: true, encoding: .utf8)
    let machine = ReadCounter()
    var cache = CodexRollout.ScanCache()

    let first = CodexRollout.threads(home: home, since: since, now: since, on: machine, cache: &cache)
    let readsAfterFirst = machine.reads.count
    let second = CodexRollout.threads(home: home, since: since, now: since, on: machine, cache: &cache)

    #expect(readsAfterFirst == 3)
    #expect(machine.reads.count == readsAfterFirst, "\(machine.reads)")
    #expect(Set(second.map(\.id)) == Set(first.map(\.id)))
    #expect(Set(second.map(\.id)) == ["mine", "ide"])
  }

  /// Codex may have written only part of the first line, so the scan reads the rollout again until the line ends.
  @Test func aRolloutWithAnUnfinishedFirstLineIsReadAgain() throws {
    let home = try tempFolder()
    let since = Transcript.milliseconds("2026-12-02T10:00:00.000Z")!
    let folder = try #require(CodexRollout.dayFolders(home: home, from: since, to: since).first)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let path = try write("late", in: folder)
    let whole = try String(contentsOfFile: path, encoding: .utf8)
    try String(whole.prefix(40)).write(toFile: path, atomically: true, encoding: .utf8)
    var cache = CodexRollout.ScanCache()

    #expect(CodexRollout.threads(home: home, since: since, now: since, on: LocalMachine(), cache: &cache).isEmpty)
    try whole.write(toFile: path, atomically: true, encoding: .utf8)

    #expect(
      CodexRollout.threads(home: home, since: since, now: since, on: LocalMachine(), cache: &cache).map(\.id) == [
        "late"
      ])
  }
}

@Suite struct CodexRolloutFollow {
  private func append(_ lines: [String], to rollout: CodexRollout) throws {
    let handle = try #require(FileHandle(forWritingAtPath: rollout.path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
  }

  @Test func anUnchangedRolloutIsNotReadAgain() throws {
    let first = try rollout(newForm)
    let machine = ReadCounter()
    let r = CodexRollout(path: first.path, machine: machine)
    let earlier = try #require(r.follow(nil))
    let reads = machine.reads.count

    #expect(r.follow(earlier) == earlier)
    #expect(machine.reads.count == reads)
  }

  @Test func aGrownRolloutReadsOnlyItsNewLinesAndKeepsTheReply() throws {
    let r = try rollout(newForm)
    let earlier = try #require(r.follow(nil))
    #expect(earlier.tail.lastReply == "Fixed it")
    let tool = line("response_item", ["type": "function_call_output"], at: "2026-12-02T10:00:09.000Z")
    try append([tool], to: r)

    let grown = try #require(r.follow(earlier))

    #expect(grown.tail.lastReply == "Fixed it")
    #expect(grown.tail.lastActivity == Transcript.milliseconds("2026-12-02T10:00:09.000Z"))
    #expect(grown.tail == CodexRollout(path: r.path, machine: LocalMachine()).tail())
  }

  @Test func aNewReplyAfterTheEarlierReadIsFound() throws {
    let r = try rollout(newForm)
    let earlier = try #require(r.follow(nil))
    try append(
      [eventMsg(["type": "task_complete", "last_agent_message": "Later"], at: "2026-12-02T10:00:20.000Z")], to: r)

    #expect(r.follow(earlier)?.tail.lastReply == "Later")
  }

  /// A line that Codex had only begun at the earlier read is read whole at the next one.
  @Test func aLineUnfinishedAtTheEarlierReadIsReadWhenItEnds() throws {
    let r = try rollout(newForm)
    let reply = eventMsg(["type": "task_complete", "last_agent_message": "Split"], at: "2026-12-02T10:00:30.000Z")
    let cut = reply.index(reply.startIndex, offsetBy: 25)
    let handle = try #require(FileHandle(forWritingAtPath: r.path))
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(reply[..<cut].utf8))
    let earlier = try #require(r.follow(nil))
    #expect(earlier.tail.lastReply == "Fixed it")
    try handle.write(contentsOf: Data((String(reply[cut...]) + "\n").utf8))
    try handle.close()

    #expect(r.follow(earlier)?.tail.lastReply == "Split")
  }

  @Test func aShrunkRolloutIsReadWhole() throws {
    let r = try rollout(newForm)
    let earlier = try #require(r.follow(nil))
    try (oldForm.prefix(2).joined(separator: "\n") + "\n").write(toFile: r.path, atomically: true, encoding: .utf8)

    #expect(r.follow(earlier)?.tail.lastReply == "Looking")
  }
}
