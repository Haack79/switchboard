import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct ShownMainViews {
  /// The view picker and the View menu offer every main view, in order.
  @Test func listsEveryMainView() {
    #expect(offlineModel().shownMainViews == MainView.allCases)
  }
}
