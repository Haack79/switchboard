import Foundation
import SwitchboardCore

extension BoardModel {
  /// Pauses one session with no reason, condition, or message.
  func pause(_ id: String) { perform("pause", ["session": .string(id)]) }

  /// Pauses one session until `until`, when sbd resumes it. sbd reads only whole seconds, so the formatter writes
  /// no fractions.
  func pause(_ id: String, until: Date) {
    perform("pause", ["session": .string(id), "until": .string(ISO8601DateFormatter().string(from: until))])
  }

  /// Moves the reminder of a paused session to `at`, in whole seconds as `pause(_:until:)` sends it.
  func remindAgain(_ id: String, at: Date) {
    perform("pause-reminder", ["session": .string(id), "at": .string(ISO8601DateFormatter().string(from: at))])
  }

  /// Moves the reminder of a paused session to `after` ms from now. It sends the interval as a duration, so sbd
  /// keeps it as the pause's `remindAfter` and the next reminder offers the same interval.
  func remindAgain(_ id: String, after: Int64) {
    perform("pause-reminder", ["session": .string(id), "at": .string(Pause.interval(after))])
  }

  /// Stops reminding. The session stays paused, and sbd keeps watching its condition.
  func clearReminder(_ id: String) { perform("pause-reminder", ["session": .string(id), "clear": true]) }

  /// Drops the answer that sbd found in Slack. The session stays paused, and sbd judges later replies.
  func keepWaiting(_ id: String) { perform("pause-keep-waiting", ["session": .string(id)]) }

  func pauseGroup(_ id: String) { sendToGroup("pause", id) }

  /// Resumes each paused member with the message in its own pause.
  func resumeGroup(_ id: String) { sendToGroup("resume", id) }

  /// A group pause or resume succeeds even when some members fail, so the failures come back in its rows.
  private func sendToGroup(_ op: String, _ id: String) {
    perform(
      op, ["group": .string(id)],
      then: { result in
        guard let report = try? JSONCoding.convert(result, to: PauseReport.self) else { return }
        let failed = report.sessions.filter { $0.result == .failed }.map { "\($0.name): \($0.error ?? "failed")" }
        if !failed.isEmpty { self.actionError = "\(op): \(failed.joined(separator: "; "))" }
      })
  }
}
