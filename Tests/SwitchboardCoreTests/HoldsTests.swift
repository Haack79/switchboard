import Foundation
import Testing

@testable import SwitchboardCore

@Suite struct HoldsTests {
  let now: Int64 = 10 * Attention.dayMs

  /// A session with an open manual wait, a dependency on another session's PR, a running job, and failed checks.
  func held() -> (Session, SessionFacts) {
    var s = Session(id: "s1", name: "one", cwd: "/tmp", claudeSessionId: "u1", created: 0)
    s.waits = [Wait(id: "w1", kind: .manual, until: now + 60_000, note: "ask Alex", created: 20)]
    var f = SessionFacts()
    f.prompts = 1
    f.lastReply = "Done."
    f.lastActivity = now - 1000
    f.pr = samplePR(checks: "FAILURE")
    f.dependencies = [Dependency(via: .body, repo: "acme/widgets", number: 7, state: .open, session: "s2")]
    f.jobs = 1
    return (s, f)
  }

  @Test func listsEachHoldInTheInboxOrder() {
    let (s, f) = held()

    let holds = Attention.holds(s, f, now: now, stateOf: { _ in nil })

    #expect(holds.map(\.kind) == [.wait, .dependency, .job, .pr])
  }

  @Test func theInboxAndTheBoardEachTakeTheFirstHoldTheyShow() {
    let (s, f) = held()
    let holds = Attention.holds(s, f, now: now, stateOf: { _ in nil })

    #expect(Attention.rules(s, f, now: now, stateOf: { _ in nil }).reason == holds[0].verdict?.reason)
    #expect(BoardColumn.waitingOn(holds)?.line == holds[0].line)
  }

  @Test func theBoardSkipsAHoldWithoutALine() {
    var (s, f) = held()
    s.waits = nil
    f.waitOutcome = "CI passed"

    let holds = Attention.holds(s, f, now: now, stateOf: { _ in nil })

    #expect(holds[0].kind == .wait && holds[0].line == nil)
    #expect(BoardColumn.waitingOn(holds)?.holder == .session)
  }

  @Test func aQuestionInTheLastReplyIsTheLastHold() {
    var (s, f) = held()
    s.waits = nil
    f.lastReply = "Which color do you want?"

    let holds = Attention.holds(s, f, now: now, stateOf: { _ in nil })

    #expect(holds.map(\.kind) == [.dependency, .job, .pr, .question])
  }
}
