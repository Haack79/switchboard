import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A due pause's actions in the Inbox and the pause banner. A reminder offers Resume, Remind Me Again, and Clear
/// Reminder. An answer from Slack offers Resume and Keep Waiting. The views show them for the session's `pauseDue`,
/// which sbd's verdict sets. `PauseCoreTests.Due` covers when a pause is due.
@Suite struct PauseDueActionsTests {
  // MARK: The buttons for each due kind

  @Test func aReminderOffersResumeRemindMeAgainAndClearReminder() {
    #expect(PauseDueActions.actions(.reminder) == [.resume, .remindAgain, .clearReminder])
  }

  @Test func anAnswerOffersResumeAndKeepWaiting() {
    #expect(PauseDueActions.actions(.answer) == [.resume, .keepWaiting])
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
}
