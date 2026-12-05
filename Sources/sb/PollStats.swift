import Foundation
import SwitchboardCore

/// Prints `sb poll --stats`: the totals, then one line for each trigger and owner of the PR reads, then when the last
/// poll finished and what keeps the poll from keeping up.
func printPollStats(_ result: JSON) {
  let report = decode(result, as: GitHubUsage.Report.self)
  func rate(_ value: Double) -> String { String(format: "%.1f", value) }
  print(
    "\(report.requests) requests and \(report.points) points in \(rate(report.hours)) h"
      + " (\(rate(report.requestsPerHour)) requests and \(rate(report.pointsPerHour)) points an hour)")
  for trigger in ReadTrigger.allCases {
    for (owner, r) in (report.reads[trigger.rawValue] ?? [:]).sorted(by: { $0.key < $1.key }) {
      print(
        "  \(trigger.rawValue) \(owner): \(r.reads) reads, \(rate(r.requestsPerHour)) requests"
          + " and \(rate(r.pointsPerHour)) points an hour")
    }
  }
  guard let health = result["health"].map({ decode($0, as: PollHealth.self) }) else { return }
  let now = nowMs()
  // A late poll's own line already says when the last poll finished.
  if health.stalledSince == nil || health.stalledSince != health.lastPoll {
    print(
      health.lastPoll.map { "The last poll finished \(ago($0, now: now)) ago." }
        ?? "No poll has finished since sbd started.")
  }
  for line in health.lines(now: now) { print(line) }
}

/// Prints a warning on stderr for each line of sbd's poll health, as the app shows a banner for each. A sbd that can't
/// answer adds no warning, because the command already printed what sbd answered.
func warnPollHealth() {
  guard let answer = try? client.call("poll-health", [:], timeout: 5),
    let health = try? JSONCoding.convert(answer, to: PollHealth.self)
  else { return }
  for line in health.lines() { warn(line) }
}
