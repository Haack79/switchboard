import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A due pause's actions in the Inbox and the pause banner. A reminder offers Resume, Remind Me Again, and Clear
/// Reminder. An answer from Slack offers Resume and Keep Waiting. A pause that isn't due offers none of them.
@Suite struct PauseDueActionsTests {
  /// 2027-01-15 08:00 UTC.
  static let now: Int64 = 1_800_000_000_000
  static let day: Int64 = 86_400_000

  /// A pause whose reminder came at `remindAt`, after the `remindAfter` that the user gave.
  static func reminderPause(remindAt: Int64 = now, remindAfter: Int64? = 5 * day) -> Pause {
    Pause(by: .you, reason: "waiting on Slack", since: 0, remindAt: remindAt, remindAfter: remindAfter)
  }

  /// A pause whose Slack condition got an answer, judged or surfaced without a judgment.
  static func answerPause(judged: Bool = true, remindAt: Int64? = nil) -> Pause {
    var pause = Pause(by: .you, reason: "waiting on Slack", since: 0, remindAt: remindAt)
    pause.answer = Pause.Answer(
      ts: "1800000000.000100", user: "U0ALICE", name: "Alice",
      link: "https://acme.slack.com/archives/C0123/p1800000000000100?thread_ts=1799990000.000100&cid=C0123",
      judged: judged, note: judged ? "gives the date" : "the judge timed out")
    return pause
  }

  static func session(_ pause: Pause?, name: String = "flags") -> SessionSummary {
    var s = needsItem("s1")
    s.name = name
    s.pause = pause
    return s
  }

  // MARK: The buttons for each due kind

  @Test func aReminderOffersResumeRemindMeAgainAndClearReminder() {
    #expect(PauseDueActions.actions(.reminder) == [.resume, .remindAgain, .clearReminder])
  }

  @Test func anAnswerOffersResumeAndKeepWaiting() {
    #expect(PauseDueActions.actions(.answer) == [.resume, .keepWaiting])
  }

  /// Keep Waiting applies to an answer that sbd surfaced after the judge failed, too.
  @Test(arguments: [true, false])
  func aSessionWithAnAnswerOffersTheAnswerButtonsWhetherOrNotTheJudgeRan(_ judged: Bool) {
    let s = Self.session(Self.answerPause(judged: judged))

    #expect(PauseDueActions.actions(for: s, now: Self.now) == [.resume, .keepWaiting])
  }

  /// `Pause.due` ranks the answer first, so the reminder's buttons don't show beside it.
  @Test func anAnswerWithAPassedReminderOffersTheAnswerButtons() {
    let s = Self.session(Self.answerPause(remindAt: Self.now - Self.day))

    #expect(PauseDueActions.actions(for: s, now: Self.now) == [.resume, .keepWaiting])
  }

  @Test func aReminderAtNowIsDueAndOffersTheReminderButtons() {
    let s = Self.session(Self.reminderPause(remindAt: Self.now))

    #expect(PauseDueActions.actions(for: s, now: Self.now) == [.resume, .remindAgain, .clearReminder])
  }

  @Test func aReminderOneMillisecondAwayOffersNoDueButtons() {
    let s = Self.session(Self.reminderPause(remindAt: Self.now + 1))

    #expect(PauseDueActions.actions(for: s, now: Self.now).isEmpty)
  }

  @Test func aPauseWithoutAReminderOrAnswerOffersNoDueButtons() {
    let s = Self.session(Pause(by: .you, since: 0))

    #expect(PauseDueActions.actions(for: s, now: Self.now).isEmpty)
  }

  @Test func aSessionThatIsNotPausedOffersNoDueButtons() {
    #expect(PauseDueActions.actions(for: Self.session(nil), now: Self.now).isEmpty)
  }

  // MARK: Remind Me Again's first item

  @Test(arguments: [(Int64(432_000_000), "In 5d"), (129_600_000, "In 36h"), (5_400_000, "In 90m"), (90_000, "In 90s")])
  func remindMeAgainStartsWithTheIntervalTheUserGave(_ after: Int64, _ title: String) {
    #expect(PauseDueActions.remindAgainTitle(Self.reminderPause(remindAfter: after)) == title)
  }

  /// A reminder that the user set at a time has no interval to repeat, so the menu shows only the time presets.
  @Test func remindMeAgainHasNoIntervalItemWhenTheUserGaveATime() {
    #expect(PauseDueActions.remindAgainTitle(Self.reminderPause(remindAfter: nil)) == nil)
  }

  // MARK: Accessibility

  static let everyAction: [PauseDueActions.Action] = [.resume, .remindAgain, .clearReminder, .keepWaiting]

  @Test(arguments: [PauseDueActions.Action.resume, .remindAgain, .clearReminder, .keepWaiting])
  func eachButtonsLabelNamesTheSession(_ action: PauseDueActions.Action) {
    #expect(PauseDueActions.label(action, session: "flags").contains("flags"))
  }

  @Test func eachButtonHasItsOwnLabel() {
    let labels = Self.everyAction.map { PauseDueActions.label($0, session: "flags") }

    #expect(Set(labels).count == labels.count)
  }

  /// The Board card's Resume button reads the same.
  @Test func resumesLabelMatchesTheBoardCardsResumeButton() {
    #expect(PauseDueActions.label(.resume, session: "flags") == "Resume flags")
  }

  // MARK: The banner's line

  @Test func theBannerShowsTheReminderLineOfADuePause() {
    let pause = Self.reminderPause()

    #expect(PauseBanner.text(pause, now: Self.now) == pause.line(now: Self.now))
  }

  @Test func theBannerShowsTheAnswerLineOfAnAnsweredPause() {
    let pause = Self.answerPause()

    #expect(PauseBanner.text(pause, now: Self.now) == pause.line(now: Self.now))
  }

  @Test func theBannerShowsThePauseLineWhileThePauseWaits() {
    let pause = Self.reminderPause(remindAt: Self.now + Self.day)

    #expect(PauseBanner.text(pause, now: Self.now) == pause.line)
  }
}
