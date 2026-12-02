import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct ShownMainViews {
  /// The view picker and the View menu offer every main view but Self-driving, in order, until sbd's `selfdriving`
  /// answer shows it.
  @Test func listsEveryMainViewButSelfDrivingBeforeTheFirstAnswer() {
    #expect(offlineModel().shownMainViews == MainView.allCases.filter { $0 != .selfDriving })
  }

  @Test func listsEveryMainViewInOrderOnceSelfDrivingShows() {
    #expect(selfDrivingModel().shownMainViews == MainView.allCases)
  }
}
