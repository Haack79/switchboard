import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

/// A poller whose session names a PR. GitHub answers every request with a 502, and it records the stack size of the
/// thread that sends each status read.
private final class StatusReadStacks {
  let h: PollerHarness
  let sizes = OSAllocatedUnfairLock(initialState: [Int]())
  let sent = DispatchSemaphore(value: 0)

  init() throws {
    h = try PollerHarness()
    h.service.queue.sync {
      var s = Session(id: "s1", name: "s1", cwd: h.home.path, claudeSessionId: "uuid-s1", created: 0)
      s.started = true
      var entry = Service.Entry(session: s)
      entry.facts.pr = cachePR()
      h.service.entries["s1"] = entry
    }
    h.poller.store(cachePR(), comments: [], polled: nowMs() - 1_000)
    h.poller.client.transport = { [sizes, sent] req in
      if JSON.parse(String(decoding: req.httpBody ?? Data(), as: UTF8.self))?["query"]?.string == GitHub.statusQuery {
        sizes.withLock { $0.append(pthread_get_stacksize_np(pthread_self())) }
        sent.signal()
      }
      return (502, [:], Data(#"{"message":"bad gateway"}"#.utf8))
    }
  }

  var poller: GitHubPoller { h.poller }

  func expectLargeStacks() throws {
    let sizes = sizes.withLock { $0 }
    try #require(!sizes.isEmpty, "the cycle sent no status read")
    #expect(sizes.allSatisfy { $0 >= LargeStackThread.stackSize }, "stacks of \(sizes.map { $0 / 1024 }) KB")
  }
}

/// The poller runs each cycle on a thread with `LargeStackThread.stackSize` of stack, whatever thread asks for it.
@Suite struct PollCycleThreadTests {
  @Test func aPollRunsTheCycleOnALargeStackThread() throws {
    let r = try StatusReadStacks()

    _ = r.poller.poll(all: true)

    try r.expectLargeStacks()
  }

  @Test func aReadWakeRunsTheCycleOnALargeStackThread() throws {
    let r = try StatusReadStacks()

    r.poller.queue.sync { r.poller.requestRead(["PR_7"], after: 0, trigger: .event) }

    try #require(r.sent.wait(timeout: .now() + 10) == .success, "the wake sent no status read")
    try r.expectLargeStacks()
  }
}
