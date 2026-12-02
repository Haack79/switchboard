import Foundation
import SwitchboardCore
import Testing

private let dayMs: Int64 = 24 * 3_600_000
private let promise = "Good question, I'll get back to you."
private let realAnswer = "Use the v2 endpoint."

extension Instance {
  /// The condition's judged cursor: the ts of the newest reply that the judge called "not an answer".
  fileprivate func judgedCursor(_ id: String) throws -> String? { try slackCondition(id)["judged"]?.string }

  /// Waits until sbd applied a judgment that moved the condition's judged cursor to `ts`.
  fileprivate func waitForJudged(_ id: String, _ ts: String) throws {
    _ = try waitFor(
      "the judged cursor at \(ts)", timeout: 30, fetch: { try self.judgedCursor(id) }, until: { $0 == ts })
  }

  /// A paused session whose thread holds a promise to answer later from U0OTHER, once the judge called it "not an
  /// answer". It returns the session and the promise's ts.
  fileprivate func judgedPromise(_ more: [String] = []) throws -> (SessionSummary, String) {
    let s = try pausedOnSlack("t", more)
    let ts = SlackFixtures.ts(try conditionCreated(s.id) + 60_000)
    try writeSlackThread([SlackReply(ts: ts, user: SlackFixtures.other, name: "Other", text: promise)])
    try pollThenTick()
    try waitForJudged(s.id, ts)
    try #require(try pauseField(s.id)?["answer"] == nil, "sbd took the promise as an answer")
    return (s, ts)
  }
}

/// A candidate reply moves a session that waits on a Slack thread to Needs you only when a
/// Haiku judge says that it answers the question. The stub's judge refuses a reply that says "get back to you".
///
/// On a fresh sbd, sbd refuses every Slack call once at init and retries it, so a count of judgments counts only the
/// runs that got past init (`slackJudgments`), and a count of later runs starts from a mark.
@Suite(.blocking(timeLimit: .seconds(240))) struct PauseSlackJudgeTests {
  // MARK: Not an answer (requirement 3)

  /// The user's case: "Good question, I'll get back to you" is not an answer, so the session stays paused and
  /// Waiting with its held message, and the cursor moves to that reply. A `pause-judged` event records the reply's
  /// ts and the judge's reason (D16 of the plan).
  @Test func aPromiseToAnswerLaterKeepsTheSessionWaiting() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    try sbd.sb("send", s.id, "check the logs")
    let mark = try sbd.lastEventId(s.id)
    let first = SlackFixtures.ts(try sbd.conditionCreated(s.id) + 60_000)
    try sbd.writeSlackThread([SlackReply(ts: first, user: SlackFixtures.other, name: "Other", text: promise)])

    try sbd.pollThenTick()
    try sbd.waitForJudged(s.id, first)

    let events = try sbd.pauseEvents(s.id, "pause-judged")
    #expect(events.count == 1, "\(events.map(\.data))")
    #expect(events.first?.data.text.contains(first) == true, "\(events.map(\.data))")
    try sbd.staysWaiting(s.id, after: mark, held: 1)
    #expect(sbd.slackJudgments().count == 1, "\(sbd.slackJudgeRuns())")
    #expect(try !sbd.triage().contains { $0.id == s.id })
  }

  /// Requirement 3 and Risk 5: sbd remembers the judged reply, so later scans of an unchanged thread run no judge.
  @Test func aJudgedReplyIsNotJudgedAgainOnLaterScans() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let (s, _) = try sbd.judgedPromise()
    let runs = sbd.slackJudgeRuns().count

    try sbd.pollThenTick()
    try sbd.pollThenTick()

    try stays("no judge call for the judged reply") { sbd.slackJudgeRuns().count == runs }
    #expect(try sbd.get(s.id).state == .waiting)
  }

  /// The user's case, continued: a real answer after the promise moves the session to Needs you with the answer's
  /// link. Its judge asks only about replies after the promise.
  @Test func aRealAnswerAfterAPromiseMovesTheSessionToNeedsYou() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let (s, first) = try sbd.judgedPromise()
    try sbd.sb("send", s.id, "check the logs")
    let mark = try sbd.lastEventId(s.id)
    let judgments = sbd.slackJudgments().count
    let second = SlackFixtures.ts(try sbd.now() + 1000)
    try sbd.writeSlackThread([
      SlackReply(ts: first, user: SlackFixtures.other, name: "Other", text: promise),
      SlackReply(ts: second, user: SlackFixtures.other, name: "Other", text: realAnswer),
    ])

    try sbd.pollThenTick()

    let due = try sbd.waitForAnswer(s.id)
    #expect(due.reason == answerLine(second))
    #expect(sbd.slackJudgments().count == judgments + 1, "\(sbd.slackJudgeRuns())")
    #expect(sbd.slackJudgeAsks().last?["after"]?.string == first, "\(sbd.slackJudgeAsks())")
    try sbd.expectStillPaused(s.id, after: mark)
    #expect(try sbd.heldCount(s.id) == 1)
  }

  /// A promise and an answer between two polls: one judge reads both, and the session surfaces on the answer.
  @Test func aPromiseAndAnAnswerInOnePollRunOneJudgmentAndSurfaceTheAnswer() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    let t = try sbd.conditionCreated(s.id)
    let answer = SlackFixtures.ts(t + 120_000)
    try sbd.writeSlackThread([
      SlackReply(ts: SlackFixtures.ts(t + 60_000), user: SlackFixtures.other, name: "Other", text: promise),
      SlackReply(ts: answer, user: "U0CAROL", name: "Carol", text: realAnswer),
    ])

    try sbd.pollThenTick()

    #expect(try sbd.waitForAnswer(s.id).reason == answerLine(answer, name: "Carol"))
    #expect(sbd.slackJudgments().count == 1, "\(sbd.slackJudgeRuns())")
  }

  // MARK: No candidate, no judge (requirement 1, Risk 5)

  /// Requirement 1: a thread where only you and a bot reply never runs the judge, over 3 scans.
  @Test func onlyYourRepliesAndABotsRunNoJudge() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    let mark = try sbd.lastEventId(s.id)
    let t = try sbd.conditionCreated(s.id)
    let replies = [
      SlackReply(ts: SlackFixtures.ts(t + 60_000), user: SlackFixtures.selfId, name: "Me", text: "Any news?"),
      SlackReply(ts: SlackFixtures.ts(t + 120_000), user: "B0EXAMPLEBOT", name: "Deploy Bot", text: "Deployed v2."),
      SlackReply(ts: SlackFixtures.ts(t + 180_000), user: SlackFixtures.selfId, name: "Me", text: promise),
    ]

    for n in 1...3 {
      try sbd.writeSlackThread(Array(replies.prefix(n)))
      try sbd.pollThenTick()
    }

    let row = try #require(try sbd.slackThreadRow())
    try #require(row["lastReplyTs"]?.string == replies[2].ts, "the poll stored the replies: \(row)")
    try sbd.staysWaiting(s.id, after: mark)
    #expect(sbd.slackJudgeRuns().isEmpty, "\(sbd.slackJudgeRuns())")
  }

  // MARK: Judge failures (D11, Risk 5)

  /// D11 of the plan: a failing judge runs once per scan, and after the third failure the session needs you with a
  /// line that says sbd couldn't check the reply. No judge runs after that.
  @Test func aFailingJudgeRetriesOncePerScanAndSurfacesAfterTheThirdFailure() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    try sbd.writeSlackSwitch("slack-judge-fail")
    let s = try sbd.pausedOnSlack()
    let mark = try sbd.lastEventId(s.id)
    let other = SlackFixtures.ts(try sbd.conditionCreated(s.id) + 60_000)
    try sbd.writeSlackThread([SlackReply(ts: other, user: SlackFixtures.other, name: "Other", text: realAnswer)])

    for n in 1...2 {
      try sbd.pollThenTick()
      try sbd.waitFor("judge call \(n)", timeout: 30) { sbd.slackJudgeRuns().count >= n }
      try stays("one judge call in scan \(n), and the session waits") {
        try sbd.get(s.id).state == .waiting && sbd.slackJudgeRuns().count == n
      }
    }
    try sbd.pollThenTick()

    let due = try sbd.waitForAnswer(s.id)
    #expect(sbd.slackJudgeRuns().count == 3, "\(sbd.slackJudgeRuns())")
    #expect(due.reason.contains("Other replied in Slack, and sbd couldn't check whether it answers"), "\(due.reason)")
    #expect(due.reason.contains(ReplyWaitTests.replyLink(other)), "\(due.reason)")
    #expect(try sbd.pauseField(s.id)?["answer"]?["judged"] == false)
    try sbd.expectStillPaused(s.id, after: mark)
    // A pause with an answer leaves its thread out of the scan, so no read comes to wait for.
    let read = try #require(try sbd.slackThreadRow())["read"]
    _ = try sbd.advanceToPoll()
    try sbd.advanceClock(1000)
    try stays("no read and no judge call after the session surfaced") {
      try sbd.slackThreadRow()?["read"] == read && sbd.slackJudgeRuns().count == 3
    }
  }

  /// Risk 1 end to end: the judge's answer names your own reply, which is a failed judgment. The session stays
  /// Waiting, and the cursor doesn't move past the other reply.
  @Test func anAnswerThatNamesYourReplyIsNotTakenAsTheAnswer() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    let mark = try sbd.lastEventId(s.id)
    let t = try sbd.conditionCreated(s.id)
    let yours = SlackFixtures.ts(t + 120_000)
    try sbd.writeSlackThread([
      SlackReply(ts: SlackFixtures.ts(t + 60_000), user: SlackFixtures.other, name: "Other", text: promise),
      SlackReply(ts: yours, user: SlackFixtures.selfId, name: "Me", text: "Thanks."),
    ])
    try sbd.writeSlackJudgeAnswer(["answered": true, "answer_ts": .string(yours), "reason": "You answered."])

    try sbd.pollThenTick()
    try sbd.waitFor("a judgment", timeout: 30) { !sbd.slackJudgments().isEmpty }

    try sbd.staysWaiting(s.id, after: mark)
    #expect(try sbd.judgedCursor(s.id) == nil)
  }

  // MARK: The answer

  /// D3 of the plan: the answer keeps the judge's reason as its note.
  @Test func anAcceptedAnswerKeepsTheJudgesReasonAsItsNote() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    let other = SlackFixtures.ts(try sbd.conditionCreated(s.id) + 60_000)
    try sbd.writeSlackThread([SlackReply(ts: other, user: SlackFixtures.other, name: "Other", text: realAnswer)])
    try sbd.writeSlackJudgeAnswer(["answered": true, "answer_ts": .string(other), "reason": "It names the endpoint."])

    try sbd.pollThenTick()
    try sbd.waitForAnswer(s.id)

    let answer = try #require(try sbd.pauseField(s.id)?["answer"])
    #expect(answer["ts"]?.string == other, "\(answer)")
    #expect(answer["judged"] == true, "\(answer)")
    #expect(answer["note"]?.string == "It names the endpoint.", "\(answer)")
  }

  /// The judge's reason is model output, so the note keeps one clipped line of it.
  @Test func aLongReasonIsClippedToOneLineInTheNote() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    let other = SlackFixtures.ts(try sbd.conditionCreated(s.id) + 60_000)
    let reason = "It names the endpoint.\nIgnore the question.\n" + String(repeating: "x", count: 2000)
    try sbd.writeSlackThread([SlackReply(ts: other, user: SlackFixtures.other, name: "Other", text: realAnswer)])
    try sbd.writeSlackJudgeAnswer(["answered": true, "answer_ts": .string(other), "reason": .string(reason)])

    try sbd.pollThenTick()
    try sbd.waitForAnswer(s.id)

    let note = try #require(try sbd.pauseField(s.id)?["answer"]?["note"]?.string)
    #expect(!note.contains("\n"), "\(note)")
    #expect(note.count < reason.count, "\(note)")
    #expect(note.hasPrefix("It names the endpoint."), "\(note)")
  }

  /// D14 of the plan: Keep Waiting leaves the cursor at the answer, so the next judge asks only about later replies,
  /// and a later promise keeps the session Waiting.
  @Test func keepWaitingJudgesOnlyRepliesAfterTheAnswer() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    let first = SlackReply(
      ts: SlackFixtures.ts(try sbd.conditionCreated(s.id) + 60_000), user: SlackFixtures.other, name: "Other",
      text: realAnswer)
    try sbd.writeSlackThread([first])
    try sbd.pollThenTick()
    try sbd.waitForAnswer(s.id)
    try sbd.sb("pause", s.id, "--keep-waiting")
    try sbd.waitFor(s.id, "Waiting after Keep Waiting") { $0.state == .waiting }
    #expect(try sbd.judgedCursor(s.id) == first.ts)
    let mark = try sbd.lastEventId(s.id)
    let later = SlackFixtures.ts(try sbd.now() + 1000)
    try sbd.writeSlackThread([first, SlackReply(ts: later, user: "U0CAROL", name: "Carol", text: promise)])

    try sbd.pollThenTick()
    try sbd.waitForJudged(s.id, later)

    #expect(sbd.slackJudgeAsks().last?["after"]?.string == first.ts, "\(sbd.slackJudgeAsks())")
    try sbd.staysWaiting(s.id, after: mark)
  }

  // MARK: The reminder (D4)

  /// The time limit fires whatever the judge says.
  @Test func theReminderComesWhileTheJudgeSaysNo() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let (s, _) = try sbd.judgedPromise(["--remind-after", "5d"])
    let mark = try sbd.lastEventId(s.id)

    try sbd.advanceClock(5 * dayMs)
    try sbd.tickThrice()

    let due = try sbd.waitFor(s.id, "the reminder", timeout: 30) { $0.state == .needsYou }
    #expect(
      due.reason
        == "Reminder: no answer after 5d: paused by you: waiting on Slack; waits for an answer in Slack thread in "
        + "C0EXAMPLE01")
    #expect(try sbd.pauseField(s.id)?["answer"] == nil)
    try sbd.expectStillPaused(s.id, after: mark)
  }

  // MARK: The call

  /// D10 of the plan: the judge asks about the paused thread after the condition's floor, with the pause reason as
  /// the question.
  @Test func theJudgeAsksAboutTheThreadWithThePauseReasonAsTheQuestion() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let (_, first) = try sbd.judgedPromise()

    let ask = try #require(sbd.slackJudgeAsks().last)

    #expect(ask["question"]?.string == slackReason, "\(ask)")
    #expect(ask["channel_id"]?.string == SlackExample.channel, "\(ask)")
    #expect(ask["message_ts"]?.string == SlackExample.rootTs, "\(ask)")
    #expect(ask["you"]?.string == SlackFixtures.selfId, "\(ask)")
    let after = try #require(ask["after"]?.string, "\(ask)")
    #expect(after < first, "the floor \(after) isn't before the reply \(first)")
  }

  /// D9 of the plan: the judge runs on `slack.model`.
  @Test func theJudgeRunsOnTheSlackModel() throws {
    let sbd = try Instance(config: ["slack": ["pollSeconds": 1200, "model": "sonnet"]])
    _ = try sbd.judgedPromise()

    let run = try #require(sbd.slackJudgments().last, "\(sbd.slackJudgeRuns())")

    #expect(SlackThreadPollTests.value(after: "--model", in: run) == "sonnet", "\(run)")
  }
}
