import Foundation
import SwitchboardCore

/// A read of a PR's failed checks, with the head commit and rollup state it belongs to and when the poller read it.
struct CachedFailedChecks {
  var head: String
  var checks: String?
  var read: Int64
  var value: FailedChecks

  /// Whether the read belongs to `pr`'s head commit and rollup state.
  func matches(_ pr: PullRequest) -> Bool { head == pr.headSha && checks == pr.checks }
}

extension GitHubPoller {
  /// Reads the failed checks of each open PR whose rollup failed, when no read matches the PR's head and rollup
  /// state, or once per idle interval besides. A read that saw a newer head than the status read waits for the next
  /// status read. A rerun at the same head can change which checks fail without moving
  /// the head or the rollup. `all` reads every such PR. A request reads one PR, because `isRequired` needs the PR.
  /// A failed read keeps the last one. Returns the first failure.
  func readFailedChecks(all: Bool, now: Int64, stats: inout Stats) -> String? {
    let due = prs.filter { id, read in
      guard read.pr.state == .open, ChecksRollup(read.pr.checks) == .failed else { return false }
      guard let cached = failedChecks[id] else { return true }
      guard cached.matches(read.pr) else { return cached.read < read.polled }
      return all || GitHub.elapsed(since: cached.read, settings.idleMs, now: now)
    }
    var failure: String?
    for id in due.keys.sorted() {
      readNodes(
        [id], GitHub.failedChecksQuery, with: ["id": .string(id)], what: "failed checks", stats: &stats,
        failure: &failure
      ) { id, node, response, _ in
        guard let (head, checks, value) = GitHub.parseFailedChecks(node) else {
          throw APIError("GitHub failed to read the failed checks of \(id): \(GitHub.message(response))")
        }
        failedChecks[id] = CachedFailedChecks(head: head, checks: checks, read: now, value: value)
      }
    }
    return failure
  }

  /// Sets each PR's failed checks from the read that matches it. A status read rebuilds the PR without them.
  func applyFailedChecks() {
    for (id, read) in prs {
      guard let cached = failedChecks[id], cached.matches(read.pr) else { continue }
      prs[id]!.pr.failedChecks = Box(cached.value)
    }
  }

  /// Keeps the reads that match a PR in `prs`, and the reads newer than the PR's last status read.
  func pruneFailedChecks() {
    failedChecks = failedChecks.filter { id, cached in
      prs[id].map { cached.matches($0.pr) || cached.read >= $0.polled } ?? false
    }
  }
}
