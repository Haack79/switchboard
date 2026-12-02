import Foundation
import Testing

@testable import SwitchboardCore

/// `git rev-list --left-right --count <base>...HEAD` prints the base's count first, then HEAD's.
@Suite struct BranchDivergenceParse {
  @Test func readsTheBasesCountAsBehindAndHeadsAsAhead() {
    #expect(
      BranchDivergence(base: "origin/main", revListCount: "3\t1\n")
        == BranchDivergence(base: "origin/main", ahead: 1, behind: 3))
  }

  @Test func readsZeroCounts() {
    #expect(
      BranchDivergence(base: "origin/main", revListCount: "0\t0") == .init(base: "origin/main", ahead: 0, behind: 0))
  }

  @Test(arguments: ["", "3", "3\t1\t2", "x\t1", "3\ty", "fatal: bad revision"])
  func refusesOutputThatIsNotTwoCounts(_ output: String) {
    #expect(BranchDivergence(base: "origin/main", revListCount: output) == nil, "\(output)")
  }
}

/// The remote whose repo gh opens PRs in.
@Suite struct GitHubBaseRemote {
  static let urls = [
    "remote.origin.url": "https://github.com/me/posthog.git",
    "remote.upstream.url": "https://github.com/PostHog/posthog.git",
    "remote.fork.url": "https://github.com/fork/posthog.git",
  ]

  @Test func theRemoteThatGhMarkedAsTheBaseComesFirst() {
    let config = Self.urls.merging(["remote.fork.gh-resolved": "base"]) { $1 }
    #expect(GitHub.baseRemote(config: config) == "fork")
  }

  @Test func upstreamComesBeforeOrigin() {
    #expect(GitHub.baseRemote(config: Self.urls) == "upstream")
  }

  @Test func originServesWithoutUpstream() {
    #expect(GitHub.baseRemote(config: ["remote.origin.url": "https://github.com/me/posthog.git"]) == "origin")
  }

  @Test func anotherRemoteAloneIsNoBase() {
    #expect(GitHub.baseRemote(config: ["remote.fork.url": "https://github.com/fork/posthog.git"]) == nil)
  }
}
