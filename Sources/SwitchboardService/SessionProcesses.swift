import Foundation
import SwitchboardCore

/// Which processes that still run after a session's panes close are the session's own.
enum SessionProcesses {
  /// The start time, in microseconds since the epoch, of each user that is a leftover of the session. A leftover's
  /// parent is pid 1, so no process waits on it. It is not a zombie, and it started at or after `since`, which is in
  /// milliseconds since the epoch. Its environment holds the session's `SB_SESSION_ID`, so the session started it.
  /// The Bash tool runs each command in a new POSIX session, so the environment is the only link between the
  /// session and a watcher that a Bash command starts. A process whose environment the kernel leaves out, as
  /// `ProcessTable.environment(of:)` describes, is never a leftover. A pid in `sparing` is never a leftover. A table
  /// parsed from `ps` holds start time 0, so it gives no leftover.
  static func leftovers(
    _ users: [FolderUser], in table: ProcessTable, sessionId: String, startedSince since: Int64,
    sparing: Set<Int> = [], environment: (Int) -> [String] = { ProcessTable.environment(of: pid_t($0)) }
  ) -> [Int: Int64] {
    let marker = "SB_SESSION_ID=\(sessionId)"
    var found: [Int: Int64] = [:]
    for user in users where !sparing.contains(user.pid) {
      guard let row = table.row(user.pid), Service.isOrphan(row), row.startTime >= since * 1000,
        environment(user.pid).contains(marker)
      else { continue }
      found[user.pid] = row.startTime
    }
    return found
  }
}
