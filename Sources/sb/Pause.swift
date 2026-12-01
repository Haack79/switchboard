import Foundation
import SwitchboardCore

/// `sb pause <session|group> [--until WHEN] [--reason R] [--message M] [--remind-after WHEN] [--json]`, or
/// `sb resume <session|group> [--message M | --prompt M] [--json]`, with `--group G` in place of the ref. Each `--k`
/// in `flags` that is given goes to sbd as `k`, and `extra` goes as it is. sbd reads WHEN on its own clock, and
/// refuses `--message` with `--prompt`. `timeout` is how long sb waits for sbd's answer, in seconds.
///
/// It sends the ref as `session`, which sbd reads as a group when no session matches it, or `--group` as `group`.
/// A group prints one line per session, such as `paused  s4k2p  flag-cache`.
func targetCommand(
  _ op: String, _ a: Args, flags: [String], extra: [String: JSON] = [:], timeout: TimeInterval = 60
) {
  var args = whoAsks().merging(extra) { $1 }
  for flag in flags {
    if let value = a.values["--\(flag)"] { args[flag] = .string(value) }
  }
  if let group = a.values["--group"] {
    if !a.positional.isEmpty { die("\(op) takes a session or --group, not both") }
    args["group"] = .string(group)
  } else {
    args["session"] = .string(a.session(op))
  }
  let result = call(op, args, timeout: timeout)
  if a.json { return printJSON(result) }
  guard result["sessions"] != nil else { return printSession(summary(result)) }
  for row in decode(result, as: PauseReport.self).sessions {
    let what = row.result.rawValue.replacingOccurrences(of: "_", with: " ")
    print("\(what)  \(row.session)  \(row.name)\(row.error.map { ": \($0)" } ?? "")".printable)
  }
}

/// `sb pause <session> --remind-again WHEN` or `sb pause <session> --clear-reminder`, which change only the
/// reminder of a paused session. Each refuses every other `pause` flag.
func pauseReminderCommand(_ a: Args) {
  let again = a.values["--remind-again"]
  let clear = a.switches.contains("--clear-reminder")
  if again != nil && clear { die("--remind-again and --clear-reminder don't go together") }
  refuseOtherPauseFlags(a, mode: clear ? "--clear-reminder" : "--remind-again", changes: "the reminder")
  var extra = whoAsks()
  if let again { extra["at"] = .string(again) } else { extra["clear"] = true }
  sessionCommand("pause-reminder", a, extra: extra)
}

/// `sb pause <session> --keep-waiting`, which drops the answer that sbd found for the session's Slack condition and
/// keeps the pause. It refuses every other `pause` flag.
func pauseKeepWaitingCommand(_ a: Args) {
  refuseOtherPauseFlags(a, mode: "--keep-waiting", changes: "the answer")
  sessionCommand("pause-keep-waiting", a, extra: whoAsks())
}

/// Ends sb when `a` has a `pause` flag other than `mode`, the flag of a command that changes only one part of a
/// pause.
private func refuseOtherPauseFlags(_ a: Args, mode: String, changes part: String) {
  let valued = ["--until", "--reason", "--message", "--remind-after", "--remind-again", "--group"]
  let switches = ["--clear-reminder", "--keep-waiting"]
  let given = valued.filter { a.values[$0] != nil } + switches.filter { a.switches.contains($0) }
  if let flag = given.first(where: { $0 != mode }) {
    die("\(mode) changes only \(part), so it doesn't go with \(flag)")
  }
}

/// The `paused:` line of `sb get`, such as `paused:  by Manager 5m ago: free CPU; 2 messages held`.
func printPause(_ s: SessionSummary) {
  guard let pause = s.pause else { return }
  let count = s.heldMessages ?? 0
  let held = count == 0 ? "" : "; \(count) message\(count == 1 ? "" : "s") held"
  print("  paused:  by \(pause.byText) \(ago(pause.since)) ago\(pause.detail)\(held)".printable)
}

/// The `queued:` line of `sb get` for a session that is not paused and has messages in sbd's queue. A paused
/// session counts them on its `paused:` line.
func printQueue(_ s: SessionSummary) {
  guard s.pause == nil, let count = s.heldMessages, count > 0 else { return }
  let waits = count == 1 ? "1 message waits" : "\(count) messages wait"
  let wait =
    s.live
    ? "for the turn to end"
    : s.claudePid != nil ? "for claude to start" : "for claude's next start. sb open \(s.id) starts it"
  print("  queued:  \(waits) \(wait)")
}
