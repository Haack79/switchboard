import Foundation

/// The head commit's checks that did not pass, as a read after the rollup failed shows them.
public struct FailedChecks: Codable, Equatable, Sendable {
  /// The check runs that failed, timed out, went stale, or need action. A cancelled run is left out. The list can
  /// miss a run when the commit has more suites or failed runs than the read's pages hold.
  public var failed: [FailedCheck]
  /// Whether at least one check run was cancelled and nothing else failed: no check run ended another way that
  /// fails the rollup, and no status failed. GitHub's rollup counts a cancelled run as a failure.
  public var onlyCancelled: Bool

  public init(failed: [FailedCheck], onlyCancelled: Bool) {
    self.failed = failed
    self.onlyCancelled = onlyCancelled
  }

  /// The failed checks that the base branch requires to pass.
  public var required: [FailedCheck] { failed.filter(\.required) }
}

public struct FailedCheck: Codable, Equatable, Sendable {
  public var name: String
  /// GitHub's conclusion, such as FAILURE or TIMED_OUT.
  public var conclusion: String
  /// Whether the PR's base branch requires the check to pass.
  public var required: Bool

  public init(name: String, conclusion: String, required: Bool) {
    self.name = name
    self.conclusion = conclusion
    self.required = required
  }
}

extension GitHub {
  /// The check run conclusions other than CANCELLED that make GitHub's rollup fail.
  static let failingConclusions = ["ACTION_REQUIRED", "FAILURE", "STALE", "STARTUP_FAILURE", "TIMED_OUT"]

  /// The checks of a PR's head commit that did not pass. `isRequired` needs the PR, so a request reads one PR:
  /// `$ids` holds only `$id`. The counts cover every check run and status. The suites list names only the failed
  /// runs, up to 100 in each suite. A PostHog/posthog commit has about 60 to 100 suites and about 300 check runs.
  public static let failedChecksQuery = """
    query FailedChecks($ids: [ID!]!, $id: ID!) {
      rateLimit { cost }
      nodes(ids: $ids) {
        ... on PullRequest {
          id
          commits(last: 1) {
            nodes {
              commit {
                oid
                statusCheckRollup {
                  state
                  contexts(first: 1) {
                    checkRunCountsByState { state count }
                    statusContextCountsByState { state count }
                  }
                }
                checkSuites(first: 100) {
                  nodes {
                    checkRuns(first: 100, filterBy: {conclusions: [\(failingConclusions.joined(separator: ", "))]}) {
                      nodes { name conclusion isRequired(pullRequestId: $id) }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    """

  /// One node of a failed checks response: the head commit and rollup state that the read saw, and the checks. nil
  /// when the node isn't a PR or lacks the counts.
  public static func parseFailedChecks(_ node: JSON) -> (head: String, checks: String?, read: FailedChecks)? {
    guard node["id"]?.string != nil, let commit = nodes(node["commits"]).first?["commit"],
      let head = commit["oid"]?.string, let contexts = commit["statusCheckRollup"]?["contexts"],
      let runs = contexts["checkRunCountsByState"]?.array, let statuses = contexts["statusContextCountsByState"]?.array
    else { return nil }
    func count(_ counts: [JSON], _ states: [String]) -> Int {
      counts.filter { states.contains($0["state"]?.string ?? "") }.reduce(0) { $0 + ($1["count"]?.int ?? 0) }
    }
    let failed = nodes(commit["checkSuites"]).flatMap { nodes($0["checkRuns"]) }.compactMap { run -> FailedCheck? in
      guard let name = run["name"]?.string, let conclusion = run["conclusion"]?.string else { return nil }
      return FailedCheck(name: name, conclusion: conclusion, required: run["isRequired"]?.bool == true)
    }
    let onlyCancelled =
      count(runs, ["CANCELLED"]) > 0 && count(runs, failingConclusions) == 0
      && count(statuses, ["ERROR", "FAILURE"]) == 0
    return (
      head, commit["statusCheckRollup"]?["state"]?.string, FailedChecks(failed: failed, onlyCancelled: onlyCancelled)
    )
  }
}
