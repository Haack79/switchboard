import Foundation
import Testing

@testable import SwitchboardCore

/// The ages that Settings ▸ General offers for `removeDoneAfterDays`, and how it and `sb auto-remove` name them.
@Suite struct AutoRemoveStatusTests {
  @Test func theChoicesAreNeverAndThePresets() {
    #expect(AutoRemoveStatus.choices(including: 7) == [0, 1, 3, 7, 14, 30])
    #expect(AutoRemoveStatus.choices(including: 0) == [0, 1, 3, 7, 14, 30])
  }

  /// A picker without a tag for the current value would show nothing selected.
  @Test func anAgeFromConfigJsonThatIsNoPresetIsAChoiceToo() {
    #expect(AutoRemoveStatus.choices(including: 5) == [0, 1, 3, 5, 7, 14, 30])
  }

  @Test func labels() {
    #expect(AutoRemoveStatus.label(0) == "Never")
    #expect(AutoRemoveStatus.label(1) == "After 1 day")
    #expect(AutoRemoveStatus.label(14) == "After 14 days")
  }

  @Test func sentences() {
    #expect(AutoRemoveStatus.sentence(0) == "Done sessions stay until you remove them.")
    #expect(AutoRemoveStatus.sentence(1).contains("Done for 1 day,"))
    #expect(AutoRemoveStatus.sentence(7).contains("Done for 7 days,"))
  }
}
