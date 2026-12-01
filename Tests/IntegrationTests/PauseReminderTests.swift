import Foundation
import SwitchboardCore
import Testing

private let hourMs: Int64 = 3_600_000
private let dayMs: Int64 = 24 * hourMs

extension Instance {
  fileprivate func remindAt(_ id: String) throws -> Int64? {
    try pauseField(id)?["remindAt"]?.int.map(Int64.init)
  }

  fileprivate func remindAfter(_ id: String) throws -> Int64? {
    try pauseField(id)?["remindAfter"]?.int.map(Int64.init)
  }

  /// Advances the clock by `ms`, then lets three ticks pass.
  fileprivate func advanceAndTick(_ ms: Int64) throws {
    try advanceClock(ms)
    try tickThrice()
  }

  /// Advances the clock to the reminder and waits until the session needs you.
  @discardableResult
  fileprivate func reachReminder(_ id: String, after ms: Int64) throws -> SessionSummary {
    try advanceAndTick(ms)
    return try waitFor(id, "the reminder") { $0.state == .needsYou }
  }

  fileprivate func pauseReminderEvents(_ id: String, after mark: Int64) throws -> [Event] {
    try events(id, after: mark).filter { $0.kind == "pause-reminder" }
  }
}

/// `sb pause --remind-after`: a paused session moves to Needs you when the reminder comes, and stays paused with
/// its messages held.
@Suite(.blocking(timeLimit: .seconds(120))) struct PauseReminderTests {
  // MARK: Setting a reminder

  @Test func aReminderAloneKeepsTheSessionWaitingAndSaysWhenItReminds() throws {
    let sbd = try Instance()
    let before = try sbd.now()

    let s = try sbd.pausedStopped("t", ["--reason", "waiting on the deploy", "--remind-after", "5d"])

    let at = try #require(try sbd.remindAt(s.id))
    #expect(at >= before + 5 * dayMs)
    #expect(at <= (try sbd.now()) + 5 * dayMs)
    #expect(try sbd.remindAfter(s.id) == 5 * dayMs)
    let after = try sbd.get(s.id)
    #expect(after.state == .waiting)
    #expect(after.reason == "Paused by you: waiting on the deploy; reminds you at \(Wait.formatTime(at))")
  }

  @Test func getShowsTheReminderOnThePausedLine() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--reason", "waiting on the deploy", "--remind-after", "5d"])
    let at = try #require(try sbd.remindAt(s.id))

    let line = try #require(try sbd.sb("get", s.id).split(separator: "\n").first { $0.contains("paused:") })

    #expect(line.contains("reminds you at \(Wait.formatTime(at))"), "\(line)")
  }

  /// D22 of the plan: the wire key is `remindAfter`, apart from the CLI flag.
  @Test func thePauseRequestReadsRemindAfter() throws {
    let sbd = try Instance()
    let s = try sbd.liveIdle()

    _ = try sbd.client.call("pause", ["session": .string(s.id), "remindAfter": "5d"])

    try sbd.waitForPausedExit(s.id)
    #expect(try sbd.remindAfter(s.id) == 5 * dayMs)
    #expect(try sbd.remindAt(s.id) != nil)
  }

  /// A second pause replaces the whole pause, so a pause without `--remind-after` drops the reminder.
  @Test func aSecondPauseWithoutRemindAfterDropsTheReminder() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--remind-after", "1d"])
    try #require(try sbd.remindAt(s.id) != nil)

    try sbd.pauseJSON(s.id, ["--reason", "hold on"])

    #expect(try sbd.remindAt(s.id) == nil)
    #expect(try sbd.remindAfter(s.id) == nil)
    let mark = try sbd.lastEventId(s.id)
    try sbd.advanceAndTick(2 * dayMs)
    #expect(try sbd.get(s.id).state == .waiting)
    try sbd.expectStillPaused(s.id, after: mark)
  }

  // MARK: The reminder

  @Test func theReminderMovesTheSessionToNeedsYouAndKeepsItPaused() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--reason", "waiting on the deploy", "--remind-after", "5d"])
    try sbd.sb("send", s.id, "check the logs")
    let mark = try sbd.lastEventId(s.id)

    let due = try sbd.reachReminder(s.id, after: 5 * dayMs)

    #expect(due.reason == "Reminder: still paused after 5d: paused by you: waiting on the deploy")
    try sbd.expectStillPaused(s.id, after: mark)
    #expect(try sbd.heldCount(s.id) == 1)
    #expect(try sbd.triage().contains { $0.id == s.id })
  }

  @Test func theReminderDoesNotComeBeforeItsTime() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--remind-after", "5d"])
    let mark = try sbd.lastEventId(s.id)

    try sbd.advanceAndTick(5 * dayMs - hourMs)

    #expect(try sbd.get(s.id).state == .waiting)
    #expect(try !sbd.triage().contains { $0.id == s.id })
    try sbd.expectStillPaused(s.id, after: mark)
  }

  @Test func aMessageSentAfterTheReminderIsHeldAndStartsNothing() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--remind-after", "1d"])
    try sbd.reachReminder(s.id, after: dayMs)
    let mark = try sbd.lastEventId(s.id)

    let reply = try #require(JSON.parse(try sbd.sb("send", "--json", s.id, "check the logs")))

    #expect(reply["held"] != nil, "\(reply.text)")
    #expect(reply["delivery"] == "queued")
    try sbd.tickThrice()
    #expect(try sbd.heldCount(s.id) == 1)
    try sbd.expectStillPaused(s.id, after: mark)
  }

  @Test func theReminderStillComesAfterARestart() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--remind-after", "1d"])
    let at = try #require(try sbd.remindAt(s.id))

    sbd.stopSbd()
    try sbd.startSbd()

    #expect(try sbd.remindAt(s.id) == at)
    let mark = try sbd.lastEventId(s.id)
    try sbd.reachReminder(s.id, after: dayMs)
    try sbd.expectStillPaused(s.id, after: mark)
  }

  /// A PR condition can't resume the session before the reminder, so the reminder comes first and the condition
  /// stays.
  @Test func aReminderComesBeforeAPRConditionThatHasNotMerged() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--until", "#1190", "--remind-after", "1d"])
    let at = try #require(try sbd.remindAt(s.id))
    #expect(
      try sbd.get(s.id).reason == "Paused by you; resumes when #1190 merges; reminds you at \(Wait.formatTime(at))")
    let mark = try sbd.lastEventId(s.id)

    let due = try sbd.reachReminder(s.id, after: dayMs)

    #expect(due.reason.hasPrefix("Reminder: still paused after 1d: paused by you"), "\(due.reason)")
    #expect(try sbd.pauseField(s.id)?["until"]?["kind"] == "merge")
    try sbd.expectStillPaused(s.id, after: mark)
  }

  /// D6 of the plan: a time condition after the reminder is allowed. The reminder comes first, and the time still
  /// resumes the session.
  @Test func aTimeConditionAfterTheReminderResumesTheSessionAfterTheReminder() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--until", "3h", "--remind-after", "2h"])
    #expect(try sbd.pauseField(s.id)?["until"]?["kind"] == "date")
    #expect(try sbd.remindAt(s.id) != nil)
    let mark = try sbd.lastEventId(s.id)

    try sbd.reachReminder(s.id, after: 2 * hourMs)
    try sbd.expectStillPaused(s.id, after: mark)
    try sbd.advanceClock(hourMs)

    try sbd.waitForPrompts(s.id, after: mark, count: 1)
    #expect(try sbd.pauseField(s.id) == nil)
  }

  // MARK: Remind me again and clear

  @Test func remindAgainReturnsTheSessionToWaitingUntilTheNewTime() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--remind-after", "1d"])
    try sbd.reachReminder(s.id, after: dayMs)
    let mark = try sbd.lastEventId(s.id)
    let before = try sbd.now()

    try sbd.sb("pause", s.id, "--remind-again", "1d")

    let waiting = try sbd.waitFor(s.id, "Waiting after Remind me again") { $0.state == .waiting }
    let at = try #require(try sbd.remindAt(s.id))
    #expect(at >= before + dayMs)
    #expect(waiting.reason.hasSuffix("reminds you at \(Wait.formatTime(at))"), "\(waiting.reason)")
    #expect(try sbd.pauseReminderEvents(s.id, after: mark).count == 1)
    try sbd.advanceAndTick(dayMs - hourMs)
    #expect(try sbd.get(s.id).state == .waiting)
    try sbd.reachReminder(s.id, after: hourMs)
    try sbd.expectStillPaused(s.id, after: mark)
  }

  enum NewReminder: String, CaseIterable, Sendable { case remindAgain, secondPause }

  /// The next reminder can have the reason of the one that the user acknowledged, and the acknowledgment must not
  /// hide it. The acknowledgment holds for an hour, so each reminder comes within it.
  @Test(arguments: NewReminder.allCases)
  func anAcknowledgedReminderDoesNotHideTheNextOne(_ next: NewReminder) throws {
    let sbd = try Instance()
    let halfHour: Int64 = 30 * 60_000
    let s = try sbd.pausedStopped("t", ["--remind-after", "30m"])
    let first = try sbd.reachReminder(s.id, after: halfHour)
    try sbd.sb("ack", s.id)
    try sbd.waitFor(s.id, "Waiting after the ack") { $0.state == .waiting }

    switch next {
    case .remindAgain: try sbd.sb("pause", s.id, "--remind-again", "30m")
    case .secondPause: try sbd.pauseJSON(s.id, ["--remind-after", "30m"])
    }
    let second = try sbd.reachReminder(s.id, after: halfHour)

    #expect(second.reason == first.reason)
  }

  @Test func clearReminderKeepsTheSessionPausedAndWaiting() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--reason", "waiting on the deploy", "--remind-after", "1d"])
    try sbd.reachReminder(s.id, after: dayMs)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("pause", s.id, "--clear-reminder")

    let waiting = try sbd.waitFor(s.id, "Waiting after Clear reminder") { $0.state == .waiting }
    #expect(waiting.reason == "Paused by you: waiting on the deploy")
    #expect(try sbd.remindAt(s.id) == nil)
    let cleared = try sbd.pauseReminderEvents(s.id, after: mark)
    #expect(cleared.count == 1)
    #expect(cleared.first?.data["clear"] == true, "\(cleared.map(\.data))")
    try sbd.advanceAndTick(3 * dayMs)
    #expect(try sbd.get(s.id).state == .waiting)
    try sbd.expectStillPaused(s.id, after: mark)
  }

  /// D22 of the plan: the `pause-reminder` op takes `at` or `clear`.
  @Test func thePauseReminderRequestTakesAtOrClear() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--remind-after", "1d"])
    let before = try sbd.now()

    _ = try sbd.client.call("pause-reminder", ["session": .string(s.id), "at": "2d"])

    let at = try #require(try sbd.remindAt(s.id))
    #expect(at >= before + 2 * dayMs)
    #expect(at <= (try sbd.now()) + 2 * dayMs)

    _ = try sbd.client.call("pause-reminder", ["session": .string(s.id), "clear": true])

    #expect(try sbd.remindAt(s.id) == nil)
    #expect(try sbd.pauseField(s.id) != nil)
  }

  // MARK: Resuming

  @Test func resumeAfterTheReminderEndsThePauseAndDeliversTheHeldMessage() throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--remind-after", "1d"])
    try sbd.sb("send", s.id, "check the logs")
    try sbd.reachReminder(s.id, after: dayMs)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("resume", s.id)

    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 2) == [defaultResume, "check the logs"])
    #expect(try sbd.pauseField(s.id) == nil)
    #expect(try sbd.heldCount(s.id) == nil)
  }

  // MARK: Refusals

  enum BadReminder: String, CaseIterable, Sendable { case unreadable, pastTime, timeConditionFirst, timeConditionAtIt }

  /// sbd refuses the reminder before it pauses anything, so claude keeps running.
  @Test(arguments: BadReminder.allCases)
  func aReminderThatCantBeUsedIsRefusedAndLeavesTheSessionRunning(_ bad: BadReminder) throws {
    let sbd = try Instance()
    let s = try sbd.liveIdle()
    let pid = try #require(s.claudePid)
    let args: [String]
    switch bad {
    case .unreadable: args = ["--remind-after", "soon"]
    case .pastTime: args = ["--remind-after", "2020-01-01 09:00"]
    case .timeConditionFirst: args = ["--until", "2h", "--remind-after", "3h"]
    case .timeConditionAtIt: args = ["--until", "3h", "--remind-after", "3h"]
    }

    let r = try sbd.run(["pause", s.id] + args)

    #expect(r.status != 0, "\(r.stdout)")
    if bad == .timeConditionFirst || bad == .timeConditionAtIt {
      #expect(r.stderr.contains("before the reminder"), "\(r.stderr)")
    }
    #expect(try sbd.pauseField(s.id) == nil)
    #expect(try !sbd.events(s.id).contains { $0.kind == "paused" })
    #expect(sbd.runs(pid))
  }

  /// D7 of the plan: each member would raise its own reminder, so a group pause refuses one before it pauses any
  /// member.
  @Test func aGroupPauseWithARemindAfterIsRefusedBeforeAnyMemberIsPaused() throws {
    let sbd = try Instance()
    let a = try sbd.liveIdle("alpha")
    let b = try sbd.liveIdle("bravo")
    _ = try sbd.sb("group", "add", "--json", "Flags", a.id, b.id)

    let r = try sbd.run(["pause", "--group", "Flags", "--remind-after", "5d", "--json"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains("--remind-after works on one session, not a group"), "\(r.stderr)")
    for id in [a.id, b.id] {
      #expect(try sbd.pauseField(id) == nil, "\(id)")
      #expect(try sbd.get(id).live, "\(id)")
    }
  }

  enum ModeRefusal: String, CaseIterable, Sendable {
    case remindAgainWithReason, remindAgainWithUntil, clearWithRemindAfter, remindAgainAndClear, remindAgainInThePast
  }

  /// `--remind-again` and `--clear-reminder` change only the reminder, so each refuses any other `pause` flag and
  /// leaves the pause as it was.
  @Test(arguments: ModeRefusal.allCases)
  func aReminderModeFlagWithAnotherFlagIsRefusedAndLeavesThePause(_ refusal: ModeRefusal) throws {
    let sbd = try Instance()
    let s = try sbd.pausedStopped("t", ["--reason", "one", "--remind-after", "1d"])
    let before = try #require(try sbd.pauseField(s.id))
    let args: [String]
    switch refusal {
    case .remindAgainWithReason: args = ["--remind-again", "2d", "--reason", "two"]
    case .remindAgainWithUntil: args = ["--remind-again", "2d", "--until", "3d"]
    case .clearWithRemindAfter: args = ["--clear-reminder", "--remind-after", "2d"]
    case .remindAgainAndClear: args = ["--remind-again", "2d", "--clear-reminder"]
    case .remindAgainInThePast: args = ["--remind-again", "2020-01-01 09:00"]
    }

    let r = try sbd.run(["pause", s.id] + args)

    #expect(r.status != 0, "\(r.stdout)")
    #expect(try sbd.pauseField(s.id) == before)
    #expect(try sbd.events(s.id).filter { $0.kind == "paused" }.count == 1)
  }

  enum NotPaused: String, CaseIterable, Sendable { case remindAgain, clearReminder }

  @Test(arguments: NotPaused.allCases)
  func aReminderModeFlagOnASessionThatIsNotPausedIsRefusedAndPausesNothing(_ mode: NotPaused) throws {
    let sbd = try Instance()
    let s = try sbd.liveIdle()
    let pid = try #require(s.claudePid)
    let args = mode == .remindAgain ? ["--remind-again", "1d"] : ["--clear-reminder"]

    let r = try sbd.run(["pause", s.id] + args)

    #expect(r.status != 0, "\(r.stdout)")
    #expect(try sbd.pauseField(s.id) == nil)
    #expect(try !sbd.events(s.id).contains { $0.kind == "paused" })
    #expect(sbd.runs(pid))
  }

  @Test func thePauseReminderRequestRefusesASessionThatIsNotPaused() throws {
    let sbd = try Instance()
    let s = try sbd.liveIdle()

    let refusal: String
    do {
      _ = try sbd.client.call("pause-reminder", ["session": .string(s.id), "at": "1d"])
      refusal = "no error"
    } catch {
      refusal = "\(error)"
    }

    #expect(refusal != "no error")
    #expect(!refusal.contains("unknown request"), "sbd has no pause-reminder op: \(refusal)")
    #expect(try sbd.pauseField(s.id) == nil)
  }
}
