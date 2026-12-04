import Foundation
import SwitchboardCore

/// The Operator chat: the one conversation that the user always has, for asking Switchboard to start and manage
/// sessions. `plans/operator-chat.md` in the notes repo describes it.
extension Service {
  /// config.json's `operatorChat`, as `currentConfig` reads it, so that a change reaches the chat's next start.
  var operatorChatSettings: OperatorChatSettings { currentConfig?.operatorChat ?? config.operatorChat }

  /// Gives the operator its new name once. An operator that an older sbd named Operator becomes Follow-through, so
  /// that the Operator chat can take the name. Its id addresses its waits, schedules, reports, and events, so they
  /// stay. It runs at start, before any request can create the chat.
  func migrateOperatorName() {
    for e in entries.values where e.session.kind == .operator && e.session.name == Manager.operatorChatName {
      let id = e.session.id
      if let other = entries.values.first(where: { $0.session.id != id && $0.session.name == Manager.operatorName }) {
        logLine(
          "renaming the operator \(id) to \(Manager.operatorName), which \(other.session.id) also has. "
            + "Rename \(other.session.id) so that `sb get \(Manager.operatorName)` finds the operator")
      }
      do {
        try update(id) { $0.name = Manager.operatorName }
        record(id, "renamed", ["name": .string(Manager.operatorName), "from": .string(Manager.operatorChatName)])
      } catch {
        logLine("can't rename the operator \(id) to \(Manager.operatorName): \(error)")
      }
    }
  }

  /// Refuses a request on the Operator chat with `refusal`, which names what to do instead. It runs on the state
  /// queue.
  func refuseOnOperatorChat(_ id: String, _ refusal: @autoclosure () -> String) throws {
    guard entries[id]?.session.kind == .operatorChat else { return }
    throw APIError(refusal())
  }

  static let operatorChatStays = "because it stays for your next request"

  static var operatorChatPauseRefusal: String {
    "the Operator chat can't be paused, because it holds no standing work. To hold the follow-through, pause "
      + "\(Manager.operatorName) with: sb pause \(Manager.operatorName)"
  }

  static var operatorChatDoneRefusal: String {
    "the Operator chat can't be marked done, \(operatorChatStays). Mark the sessions that it started done instead"
  }

  static var operatorChatRemovalRefusal: String {
    "the Operator chat can't be removed or ended, \(operatorChatStays). To stop its claude, run: "
      + "sb stop \(Manager.operatorChatName)"
  }

  static var operatorChatScheduleRefusal: String {
    "the Operator chat holds no schedules, because it holds no standing work. Add the schedule on "
      + "\(Manager.operatorName) instead, such as: sb schedule \(Manager.operatorName) --every 30m \"<prompt>\""
  }

  static var operatorChatWaitRefusal: String {
    "this wait would stay on the Operator chat, which holds no standing work. Set a wait that resumes without --here, "
      + "which sbd hands to \(Manager.operatorName), or use --then report --needs-you, whose question reaches the Inbox"
  }

  static var operatorChatSendRefusal: String {
    "only the user writes to the Operator chat. To hand standing work to the background session, send it to "
      + "\(Manager.operatorName): sb send \(Manager.operatorName) \"<text>\""
  }
}
