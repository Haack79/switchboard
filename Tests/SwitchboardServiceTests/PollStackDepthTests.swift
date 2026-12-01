import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let sessionId = "s1"

private final class BodyBox {
  let body: () -> Void
  init(_ body: @escaping () -> Void) { self.body = body }
}

/// Runs `body` on a thread whose stack is `size` bytes filled with a pattern, and returns how many bytes of the stack
/// `body` wrote. A frame that reserves more than it writes counts only the part that it wrote.
private func peakStack(size: Int = 2 << 20, _ body: @escaping () -> Void) throws -> Int {
  let pattern: UInt8 = 0xA5
  guard let memory = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), memory != MAP_FAILED
  else { throw POSIXError(.ENOMEM) }
  defer { munmap(memory, size) }
  memset(memory, Int32(pattern), size)
  var attr = pthread_attr_t()
  pthread_attr_init(&attr)
  defer { pthread_attr_destroy(&attr) }
  pthread_attr_setstack(&attr, memory, size)
  let box = Unmanaged.passRetained(BodyBox(body)).toOpaque()
  var thread: pthread_t?
  let created = pthread_create(
    &thread, &attr,
    { arg in
      Unmanaged<BodyBox>.fromOpaque(arg).takeRetainedValue().body()
      return nil
    }, box)
  guard created == 0, let thread else { throw POSIXError(POSIXErrorCode(rawValue: created) ?? .EINVAL) }
  pthread_join(thread, nil)
  let bytes = memory.assumingMemoryBound(to: UInt8.self)
  var low = 0
  while low < size, bytes[low] == pattern { low += 1 }
  return size - low
}

@Suite struct PollStackDepthTests {
  /// sbd serves each request on a thread with a 512 KB stack. Above `handle` sit `Server.serve` and the thread's
  /// entry. Painting misses the part of the deepest frame that it reserves but never writes, which for
  /// `Attention.openPR` is up to 17 KB in a debug build. 64 KB of headroom covers both.
  static let budget = 448 * 1024

  /// A poll that clears a draft PR's conflict records a `pr` event. The reply then decides the session's state.
  /// The event's fold then starts the turn's summary, which evaluates the session again.
  @Test func aPollThatStartsATurnSummaryFitsAServerThread() throws {
    let h = try PollerHarness()
    let (home, service, poller) = (h.home, h.service, h.poller)
    let github = StatusReads()
    poller.client.transport = github.answer

    let cwd = "\(home.path)/work/\(sessionId)"
    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    var s = Session(id: sessionId, name: "widgets", cwd: cwd, claudeSessionId: "c-\(sessionId)", created: 5)
    s.started = true
    s.claudeConfigDir = "\(cwd)/claude"
    try service.store.save(s)
    let pr = PullRequest(
      id: StatusReads.prId, number: 42, url: "https://github.com/\(StatusReads.repo)/pull/42", repo: StatusReads.repo,
      title: "Count the DLQ lookups",
      draft: true, head: "haacked/dlq", headSha: "abc123", mergeable: .conflicting, checks: "SUCCESS",
      author: "haacked")
    let prJSON = try JSON(encoding: pr)
    service.queue.sync {
      service.entries[sessionId] = Service.Entry(session: s)
      _ = service.record(sessionId, "UserPromptSubmit", ["hook_event_name": "UserPromptSubmit", "prompt": "Open it."])
      // The conflict decides the state when the turn ends. The Stop then starts no summary.
      _ = service.record(sessionId, "pr", ["pr": prJSON, "comments": []])
      _ = service.record(sessionId, "Stop", ["hook_event_name": "Stop", "last_assistant_message": "Opened #42."])
    }
    _ = poller.poll(all: true)
    let before = service.queue.sync { service.entries[sessionId]?.summaryAttempt }
    try #require(before == 0, "the conflict decides the state, so no summary started yet")

    github.mergeable = "MERGEABLE"
    var answer: Response?
    let peak = try peakStack {
      service.handle(Request(op: "poll", args: ["all": true]), origin: .mac, caller: .inProcess, hookGone: { false }) {
        answer = $0
      }
    }
    service.queue.sync {}
    service.triageJobs.waitUntilAllOperationsAreFinished()
    service.queue.sync {}

    #expect(answer?.ok == true)
    let (attempt, stop, ran) = service.queue.sync {
      let e = service.entries[sessionId]
      let triage = (try? service.store.events(session: sessionId, kinds: ["triage"])) ?? []
      let lastStop = e.map { Int($0.facts.lastStop) }
      let ran = triage.contains { $0.data["skipped"] == nil && $0.data["stop"]?.int == lastStop }
      return (e?.summaryAttempt, e?.facts.lastStop, ran)
    }
    try #require(attempt != 0 && attempt == stop, "the poll must start the turn's summary")
    try #require(ran, "the summary must run, not skip")
    #expect(peak <= Self.budget, "the poll used \(peak / 1024) KB of stack")
  }
}
