import Foundation
import Testing

@testable import SwitchboardCore

/// `removeDoneAfterDays` in config.json. Absent or 0 turns the sweep off. A bad value keeps 0 and leaves the other
/// keys alone.
@Suite struct RemoveDoneAfterDaysConfigTests {
  func config(_ days: String) throws -> Config {
    try JSONCoding.decode(Config.self, from: #"{"liveCap": 7, "removeDoneAfterDays": \#(days)}"#)
  }

  @Test func theSettingIsOffByDefault() throws {
    #expect(try JSONCoding.decode(Config.self, from: "{}").removeDoneAfterDays == 0)
  }

  @Test(arguments: [("0", 0), ("1", 1), ("7", 7), ("365", 365), ("null", 0)])
  func aWholeNumberInRangeSetsTheAge(_ text: String, _ expected: Int) throws {
    #expect(try config(text).removeDoneAfterDays == expected)
  }

  @Test(arguments: ["1.5", "-1", "366", "\"7\"", "true"])
  func aBadValueKeepsTheSweepOffAndTheRestOfTheConfig(_ text: String) throws {
    let config = try config(text)

    #expect(config.removeDoneAfterDays == 0)
    #expect(config.liveCap == 7)
  }
}
