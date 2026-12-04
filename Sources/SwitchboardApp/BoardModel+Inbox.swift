import AppKit
import SwitchboardCore

/// An action on the current Inbox item, saved at the click.
struct InboxAdvance: Equatable {
  let item: String
  /// The Inbox's ids at the click, in list order.
  let order: [String]
  /// `inboxFocus` at the click.
  let focus: String?
  /// For a card answer, the session's other cards that were in `answering` at the click. Empty otherwise.
  var cards: Set<Int64> = []
}

extension BoardModel {
  /// The focused Inbox session while it exists, else the first item. A session
  /// that leaves the list on its own, such as one that starts a turn, stays
  /// shown. An action that the user takes on the item moves the Inbox on.
  var currentInboxItem: String? {
    sessions.contains { $0.id == inboxFocus } ? inboxFocus : triage.first?.id
  }

  /// Moves the Inbox's focus to the next item when `id` is the current one,
  /// because the user set that item aside.
  func stepInboxPast(_ id: String) {
    guard currentInboxItem == id else { return }
    advanceInbox(InboxAdvance(item: id, order: triage.map(\.id), focus: inboxFocus), record: .replace)
  }

  /// The session that the Session menu's Acknowledge acts on: the current
  /// Inbox item while the Inbox shows, else the selected session.
  var acknowledgeTarget: SessionSummary? {
    visibleView == .inbox ? sessions.first { $0.id == currentInboxItem } : selected
  }

  /// Opens a Board card. A session in the Inbox list is focused there and
  /// scrolled into view. Any other session opens directly, because the Inbox
  /// has no row for it.
  func openFromBoard(_ id: String) {
    guard triage.contains(where: { $0.id == id }) else {
      selection = id
      return
    }
    navigate {
      show(.inbox)
      inboxFocus = id
    }
    inboxOpenedFromBoard = id
    inboxJumps += 1
  }

  /// Focuses the Inbox item `step` places after the current one. With `wrap`,
  /// the step goes around the end of the list, else it stops there.
  func moveInbox(by step: Int, wrap: Bool = true) {
    guard let next = ListStep.step(triage.map(\.id), from: currentInboxItem, by: step, wrap: wrap) else { return }
    inboxFocus = next
    inboxJumps += 1
  }

  /// Moves to the next Inbox item while the Inbox shows. Otherwise selects
  /// the next session that needs you, after the selected one.
  func selectNextNeedingYou() {
    let showingInbox = visibleView == .inbox
    let list = showingInbox ? triage : needsUser
    guard !list.isEmpty else { return }
    if showingInbox {
      moveInbox(by: 1)
      resignInboxField()
    } else if let current = selection, let i = list.firstIndex(where: { $0.id == current }) {
      selection = list[(i + 1) % list.count].id
    } else {
      selection = list[0].id
    }
  }

  /// The advance for an action on `id`, saved at the click, or nil when the action doesn't move the Inbox on. It
  /// moves on only when the Inbox shows `id` as its current item, `id` is in the list, no multi-selection replaces
  /// the Inbox, a Board double-click didn't open `id`, and `finishes` says the action leaves nothing open on it.
  /// `cards` names the session's other cards that the action's batch answers.
  func inboxAdvance(for id: String, finishes: Bool = true, cards: Set<Int64> = []) -> InboxAdvance? {
    // `triage` sorts every session, so the cheap checks run first.
    guard finishes, inboxShows(id) else { return nil }
    let order = triage.map(\.id)
    guard order.contains(id), currentInboxItem == id else { return nil }
    return InboxAdvance(item: id, order: order, focus: inboxFocus, cards: cards)
  }

  /// Moves to the successor of the acted item when the user is still where they acted: the Inbox shows, no
  /// multi-selection replaces it, the focus has not moved, a Board double-click didn't reopen the item, and no
  /// card that the action answered was refused.
  /// A nil advance does nothing.
  func completeInboxAdvance(_ advance: InboxAdvance?) {
    guard let advance, inboxShows(advance.item), inboxFocus == advance.focus,
      !advance.cards.contains(where: { cardErrors[$0] != nil })
    else { return }
    advanceInbox(advance, record: .push)
  }

  /// Focuses the item after `advance.item` in the order the user saw, scrolls to it, and takes the keyboard
  /// focus from a field that the Inbox reuses for the next item. With no other item, the focus clears, so the
  /// Inbox shows its empty state once the acted item leaves the list.
  func advanceInbox(_ advance: InboxAdvance, record: NavRecord) {
    let next = ListStep.successor(of: advance.item, in: advance.order, remaining: triage.map(\.id))
    navigate(record) { inboxFocus = next }
    // The Inbox still shows the item as its first one, so this navigation added no history entry for it.
    if next == nil, record == .push, location.place == .inbox(advance.item) { inboxAnsweredLast = advance.item }
    inboxJumps += 1
    if visibleView == .inbox { resignInboxField() }
  }

  /// Whether the Inbox can move on from `id`: the Inbox shows, no multi-selection replaces it, and a Board
  /// double-click didn't open `id`.
  private func inboxShows(_ id: String) -> Bool {
    visibleView == .inbox && !showsMultiSelectionPane && inboxOpenedFromBoard != id
  }

  /// A field in the item that scrolls away would keep the keystrokes. A sheet or another window that is key keeps
  /// its own field.
  private func resignInboxField() { NSApp.switchboardWindow?.makeFirstResponder(nil) }

  /// The shown Inbox session when it is not in the Inbox list, such as one Claude works on after an answer.
  var leftInboxItem: SessionSummary? {
    guard let id = currentInboxItem, !triage.contains(where: { $0.id == id }) else { return nil }
    return sessions.first { $0.id == id }
  }
}
