import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

@Suite struct LoadingSummaryTests {
  /// `load` records events off the state queue. A summary block that those events queued would read `entries` while
  /// `load` still writes it, so no turn summary starts until `load` finishes.
  @Test func aTurnThatEndsWhileLoadingStartsNoSummaryUntilLoadFinishes() throws {
    let h = try PollerHarness()
    let service = h.service
    let cwd = "\(h.home.path)/work/s1"
    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    var s = Session(id: "s1", name: "widgets", cwd: cwd, claudeSessionId: "c-s1", created: 5)
    s.started = true
    s.claudeConfigDir = "\(cwd)/claude"
    try service.store.save(s)
    func turn() {
      _ = service.record("s1", "UserPromptSubmit", ["hook_event_name": "UserPromptSubmit", "prompt": "Open it."])
      _ = service.record("s1", "Stop", ["hook_event_name": "Stop", "last_assistant_message": "Opened #42."])
    }

    service.loading = true
    service.queue.sync { service.entries["s1"] = Service.Entry(session: s) }
    turn()
    #expect(service.entries["s1"]?.summaryAttempt == 0)

    service.queue.sync {
      service.loading = false
      turn()
    }
    service.queue.sync {}
    let e = try #require(service.queue.sync { service.entries["s1"] })
    #expect(e.summaryAttempt != 0 && e.summaryAttempt == e.facts.lastStop)
  }
}
