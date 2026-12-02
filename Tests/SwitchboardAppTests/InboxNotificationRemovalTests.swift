import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// D16 of the plan `inbox-status-alignment.md`: the app removes a session's delivered notification when the session
/// leaves the Inbox.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct FreshnessNotificationRemoval {
  /// A model that has applied `list`, then `next`, and the session ids of each call that removed notifications
  /// during the second refresh.
  private func removals(from list: [SessionSummary], to next: [SessionSummary]) -> [Set<String>] {
    let model = appliedModel(list)
    model.notifier = { _ in }
    var removed: [Set<String>] = []
    model.unnotifier = { removed.append($0) }

    model.apply(.success(next), followups: nil)

    return removed
  }

  @Test func aSessionThatStopsNeedingYouRemovesItsNotification() {
    let removed = removals(from: [needsItem("a")], to: [needsItem("a", state: .working)])

    #expect(removed == [["a"]])
  }

  @Test func aSessionThatLeavesTheListRemovesItsNotification() {
    let removed = removals(
      from: [needsItem("a"), needsItem("b", state: .working)], to: [needsItem("b", state: .working)])

    #expect(removed == [["a"]])
  }

  @Test func aSessionThatLosesItsItemRemovesItsNotification() {
    var done = needsItem("a", state: .done)
    done.triage = nil

    let removed = removals(from: [needsItem("a")], to: [done])

    #expect(removed == [["a"]])
  }

  @Test func aSessionThatStillNeedsYouKeepsItsNotification() {
    let removed = removals(from: [needsItem("a")], to: [needsItem("a")])

    #expect(removed.flatMap { $0 }.isEmpty)
  }

  @Test func aSessionThatNeverNeededYouRemovesNothing() {
    let removed = removals(from: [needsItem("a", state: .working)], to: [needsItem("a", state: .waiting)])

    #expect(removed.flatMap { $0 }.isEmpty)
  }

  @Test func aSessionThatStartsNeedingYouRemovesNothing() {
    let removed = removals(from: [needsItem("a", state: .working)], to: [needsItem("a")])

    #expect(removed.flatMap { $0 }.isEmpty)
  }

  @Test func sessionsThatLeaveTogetherAreRemovedInOneCall() {
    let removed = removals(
      from: [needsItem("a"), needsItem("b"), needsItem("c")],
      to: [needsItem("a", state: .working), needsItem("c")])

    #expect(removed == [["a", "b"]])
  }

  @Test func aSessionIsRemovedOnlyOnTheRefreshThatItLeaves() {
    let model = appliedModel([needsItem("a")])
    model.notifier = { _ in }
    var removed: [Set<String>] = []
    model.unnotifier = { removed.append($0) }
    model.apply(.success([needsItem("a", state: .working)]), followups: nil)

    model.apply(.success([needsItem("a", state: .working)]), followups: nil)

    #expect(removed == [["a"]])
  }

  @Test func aSessionThatReturnsToTheInboxNotifiesAgainAfterItsRemoval() {
    let model = appliedModel([needsItem("a")])
    var notified: [String] = []
    model.notifier = { notified.append($0.id) }
    model.unnotifier = { _ in }
    model.apply(.success([needsItem("a", state: .working)]), followups: nil)

    model.apply(.success([needsItem("a")]), followups: nil)

    #expect(notified == ["a"])
  }

  @Test func aFailedRefreshRemovesNothing() {
    let model = appliedModel([needsItem("a")])
    model.notifier = { _ in }
    var removed: [Set<String>] = []
    model.unnotifier = { removed.append($0) }

    model.apply(.failure(Boom()), followups: nil)

    #expect(removed.flatMap { $0 }.isEmpty)
  }
}
