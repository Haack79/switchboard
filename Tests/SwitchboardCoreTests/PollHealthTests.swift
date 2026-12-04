import Foundation
import Testing

@testable import SwitchboardCore

@Suite struct PollHealthTests {
  @Test func aPollThatKeepsUpHasNoLines() {
    #expect(PollHealth(lastPoll: 1_000).lines(now: 2_000).isEmpty)
  }

  @Test func aStalledPollSaysHowLongItRanAndWhatItWaitsOn() {
    let health = PollHealth(stalledSince: 60_000, step: "git rev-list in /w", lastPoll: 0)

    #expect(
      health.lines(now: 360_000)
        == ["sbd's GitHub poll hasn't finished for 5m, waiting on git rev-list in /w, so PR status may be out of date."]
    )
  }

  /// A poll that never starts, such as one behind a held queue, leaves only the end of the last poll.
  @Test func aLatePollSaysWhenTheLastPollFinished() {
    let health = PollHealth(stalledSince: 0, lastPoll: 0)

    #expect(health.lines(now: 300_000) == ["sbd's last GitHub poll finished 5m ago, so PR status may be out of date."])
  }

  @Test func aStallNamesTheRepoTheCommandAndWhenGitRunsThereAgain() {
    let stall = GitStall(repo: "/r/.git", host: "mini", command: "status", seconds: 30, at: 0, retryAt: 600_000)

    #expect(
      PollHealth(stalls: [stall]).lines(now: 60_000) == [
        "git status in /r/.git on mini didn't answer within 30 s 1m ago. sbd runs no git there until it retries in 9m, "
          + "so its sessions' branch and folder facts may be out of date."
      ])
  }

  /// A short poll interval still gives a slow poll a minute.
  @Test func aPollCountsAsStalledAfterThreeIntervalsAndAtLeastAMinute() {
    #expect(PollHealth.stalledAfterMs(pollSeconds: 30) == 90_000)
    #expect(PollHealth.stalledAfterMs(pollSeconds: 5) == 60_000)
  }
}
