import Foundation
import SwitchboardCore
import Testing

/// Issues 661, 662, 663, and 691: sbd decides who sent a request from the process that connected, not from the
/// request's `by`, `insideClaude`, `caller`, or `from`. Only the app beside sbd, or sbd itself, acts for the user.
/// Each instance runs the sbd that trusts the C `Switchboard` beside it, so the test's `sb` and `client` are a
/// terminal's, and `appCall` is the app's.
@Suite(.blocking(timeLimit: .seconds(300))) struct CallerCheckTests {
  /// A request that only the user may send, and the words of sbd's refusal of it.
  struct UserOnly: Sendable, CustomTestStringConvertible {
    let op: String
    let args: @Sendable (_ session: String) -> [String: JSON]
    let refusal: String
    var testDescription: String { op }
  }

  static let userOnly: [UserOnly] = [
    UserOnly(
      op: "answer", args: { ["session": .string($0), "behavior": "allow"] }, refusal: "only you can answer a card"),
    UserOnly(op: "merge", args: { ["session": .string($0)] }, refusal: "only you can merge"),
    UserOnly(
      op: "review", args: { ["session": .string($0), "reviewers": ["octocat"]] },
      refusal: "only you can request a review"),
    UserOnly(
      op: "decision-answer", args: { ["session": .string($0), "decision": "d1", "answer": "yes"] },
      refusal: "only you can answer a session's decisions"),
    UserOnly(
      op: "draft-post", args: { ["session": .string($0), "ref": "summary:1", "draft": 1] },
      refusal: "only you can post a reply"),
    UserOnly(op: "ack", args: { ["session": .string($0)] }, refusal: "sbd can't tell which session sent the request"),
    UserOnly(
      op: "resolve-note", args: { ["session": .string($0), "note": "n1", "by": "you"] },
      refusal: "Only you can resolve a to-do."),
  ]

  private func work(_ sbd: Instance) throws -> SessionSummary {
    try decode(SessionSummary.self, sbd.sb("new", sbd.work, "--name", "work", "--json"))
  }

  /// A terminal's request that says it is the user's is still refused, and the app's request gets past the check.
  @Test(arguments: userOnly)
  func aTerminalIsNotTheUser(_ request: UserOnly) throws {
    let sbd = try Instance(besideApp: true)
    let s = try work(sbd)
    let args = request.args(s.id).merging(["by": "you", "insideClaude": false]) { $1 }

    let terminal = Result { try sbd.client.call(request.op, args) }
    let app = try sbd.appFailure(request.op, args)

    guard case .failure(let error) = terminal else {
      Issue.record("sbd took the terminal's \(request.op)")
      return
    }
    #expect("\(error)".contains(request.refusal), "\(error)")
    #expect(!app.contains(request.refusal), "\(app)")
  }

  /// A terminal's `choose` of Allow on a permission card is refused, and the app's answers the card.
  @Test func aTerminalCanNotChooseAllowOnACard() throws {
    let sbd = try Instance(besideApp: true)
    let s = try sbd.new(prompt: "perm touch x")
    _ = try sbd.waitFor(s.id, "the card") { !$0.cards.isEmpty }
    let args: [String: JSON] = ["session": .string(s.id), "option": "allow", "by": "you", "insideClaude": false]

    let terminal = Result { try sbd.client.call("choose", args) }

    guard case .failure(let error) = terminal else {
      Issue.record("sbd took the terminal's choose")
      return
    }
    #expect("\(error)".contains(InsideAgentAuthorTests.chooseRefusal), "\(error)")
    #expect(try sbd.cards().count == 1)
    _ = try sbd.appCall("choose", args)
    try sbd.waitFor("the card to close") { try sbd.cards().isEmpty }
  }

  /// Issue 663: a terminal's pause of the Manager is Claude's, so sbd refuses it, and the app's pause goes through.
  @Test func aTerminalCanNotPauseTheManager() throws {
    let sbd = try Instance(besideApp: true)
    let manager = try sbd.appCall("manager", [:])
    let id = try #require(manager["id"]?.string, "\(manager.text)")
    try sbd.waitFor(id, "claude's pid") { $0.claudePid != nil }
    let args: [String: JSON] = ["session": .string(id), "by": "you", "insideClaude": false]

    let terminal = Result { try sbd.client.call("pause", args) }

    guard case .failure(let error) = terminal else {
      Issue.record("sbd took the terminal's pause")
      return
    }
    #expect("\(error)".contains("only the user can pause the Manager"), "\(error)")
    #expect(try sbd.get(id).pause == nil)
    let app = try sbd.appFailure("pause", args)
    #expect(!app.contains("only the user can pause"), "\(app)")
  }

  /// Issue 663: a pane's `sb ack` of its own session is refused with CLAUDECODE and SB_SESSION_ID unset, both in
  /// the pane and from a process that leaves the pane's process tree for launchd.
  @Test(arguments: [false, true])
  func aSessionCanNotAcknowledgeItselfWithItsVariablesUnset(_ escapes: Bool) throws {
    let sbd = try Instance(besideApp: true)
    let s = try work(sbd)
    try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
    let ack = "env -u CLAUDECODE -u SB_SESSION_ID '\(Instance.bin)/sb' ack \(s.id)"
    // The subshell exits at once, so launchd adopts the backgrounded sb before it connects.
    let command =
      escapes ? "( sleep 1; \(ack) >\"$SB_HOME/escaped.out\" 2>&1 & ); sleep 3; cat \"$SB_HOME/escaped.out\"" : ack
    try sbd.writeScript("ack", command)

    try sbd.appCall("send", ["session": .string(s.id), "text": "run ack"])
    let r = try sbd.scriptResult("ack")

    #expect(r.stdout.contains("acknowledge itself") || r.stderr.contains("acknowledge itself"), "\(r)")
    #expect(try sbd.events(s.id, kind: "ack").isEmpty)
  }

  /// Issue 662: a script card's Allow from a terminal is refused, and the app's Allow stores the script.
  @Test func onlyTheAppAllowsAScript() throws {
    let sbd = try Instance(besideApp: true)
    let s = try work(sbd)
    try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
    try sbd.writeScript(
      "propose", "'\(Instance.bin)/sb' schedule \(s.id) --every 1h --script 'echo from-the-card'")
    try sbd.appCall("send", ["session": .string(s.id), "text": "run propose"])
    _ = try sbd.scriptResult("propose")
    let card = try sbd.waitFor(
      "the script card", fetch: { try sbd.client.session(s.id).cards.first { $0.kind == .script } },
      until: { _ in true })
    let allow: [String: JSON] = ["session": .string(s.id), "card": .number(Double(card.id)), "behavior": "allow"]

    let terminal = try sbd.run("allow", s.id, "--card", String(card.id))
    let scripts = { (try sbd.client.session(s.id).schedules ?? []).filter { $0.runner == .script } }

    #expect(terminal.status != 0, "\(terminal.stdout)")
    #expect(try scripts().isEmpty)
    try sbd.appCall("answer", allow)
    #expect(try scripts().map(\.prompt) == ["echo from-the-card"])
  }

  /// Issue 691: a script run's `sb send` comes from the run's session, and a send from a process that leaves the
  /// run names no session and is Claude's.
  @Test func aScriptRunsSendIsTheSessions() throws {
    let sbd = try Instance(besideApp: true)
    let s = try work(sbd)
    let target = try decode(SessionSummary.self, sbd.sb("new", sbd.work, "--name", "target", "--json"))
    let sb = "'\(Instance.bin)/sb'"
    let command =
      "\(sb) send \(target.id) from-the-run; ( sleep 1; \(sb) send \(target.id) from-the-escape & ); sleep 3"
    let made = try sbd.appCall(
      "schedule",
      ["session": .string(s.id), "every": "1h", "prompt": .string(command), "runner": "script", "by": "you"])
    let id = try #require(made["schedule"]?["id"]?.string)

    try sbd.sb("schedule", "run", id)
    let sent = try sbd.waitFor(
      "both sends", fetch: { try sbd.events(target.id, kind: "sent") }, until: { $0.count >= 2 })

    let run = try #require(sent.first { $0.data["text"]?.string == "from-the-run" })
    let escape = try #require(sent.first { $0.data["text"]?.string == "from-the-escape" })
    #expect(run.data["from"]?.string == s.id, "\(run.data.text)")
    #expect(run.data["by"]?.string == "claude", "\(run.data.text)")
    #expect(escape.data["from"] == nil, "\(escape.data.text)")
    #expect(escape.data["by"]?.string == "claude", "\(escape.data.text)")
  }
}
