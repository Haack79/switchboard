import Foundation
import SwitchboardCore
import Testing

/// config.json's `removeDoneAfterDays`, the `auto-remove` op, and `sb auto-remove`. A tick starts a sweep at most
/// once an hour, and right after a set. The sweep hands each work session that has been Done for the age to the
/// removal job with the arguments of `sb rm --done --worktree`, after `rm`'s checks. A session that the checks refuse
/// stays and is listed in the run's `skipped`.
@Suite(.blocking(timeLimit: .seconds(240))) struct AutoRemoveDoneTests {
  static let hourMs: Int64 = 3_600_000
  static let dayMs = Attention.dayMs

  func status(_ sbd: Instance) throws -> AutoRemoveStatus {
    try sbd.client.call("auto-remove", as: AutoRemoveStatus.self)
  }

  func setDays(_ sbd: Instance, _ days: Int) throws {
    #expect(try sbd.client.call("auto-remove", ["days": .number(Double(days))])["days"]?.int == days)
  }

  /// Moves sbd's clock forward by `ms` and waits for a sweep that started at the new time or later. A sweep that
  /// still runs when the clock moves makes the next tick start the new one.
  @discardableResult
  func sweep(_ sbd: Instance, after ms: Int64) throws -> AutoRemoveRun {
    let target = try sbd.now() + ms
    try sbd.advanceClock(ms)
    var run: AutoRemoveRun?
    try sbd.waitFor("an auto-remove sweep at \(target) or later", timeout: 60) {
      run = try status(sbd).lastRun
      return (run?.at ?? 0) >= target
    }
    return try #require(run)
  }

  func skip(_ run: AutoRemoveRun, _ id: String) -> RemovalPlan.Skip? { run.skipped.first { $0.id == id } }

  // MARK: The setting

  @Test func theSettingIsOffByDefaultAndRemovesNothing() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    try sbd.markSessionDone(s.id)

    try sbd.advanceClock(31 * Self.dayMs)
    Thread.sleep(forTimeInterval: Instance.tickSeconds * 5)

    let shown = try status(sbd)
    #expect(shown.days == 0)
    #expect(shown.lastRun == nil)
    #expect(try sbd.listedIds().contains(s.id))
    #expect(try sbd.removal(s.id) == nil)
  }

  @Test func aSetSavesTheSettingAndSurvivesARestart() throws {
    let sbd = try Instance()

    let printed = try #require(JSON.parse(try sbd.sb("auto-remove", "7", "--json")))

    #expect(printed["days"] == 7)
    #expect(try sbd.config()["removeDoneAfterDays"] == 7)
    sbd.stopSbd()
    try sbd.startSbd()
    #expect(try status(sbd).days == 7)
    let off = try sbd.sb("auto-remove", "off")
    #expect(off.contains("Done sessions stay until you remove them."), "\(off)")
    #expect(try sbd.config()["removeDoneAfterDays"] == 0)
  }

  @Test func aReadPrintsTheSettingAndChangesNothing() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 3])
    let before = try String(contentsOfFile: sbd.home.config, encoding: .utf8)

    let read = try sbd.sb("auto-remove")

    #expect(read.contains("Done for 3 days"), "\(read)")
    #expect(try String(contentsOfFile: sbd.home.config, encoding: .utf8) == before)
  }

  @Test(arguments: ["0.5", "-1", "366", "soon"]) func aBadAgeIsRefused(_ word: String) throws {
    let sbd = try Instance()

    #expect(throws: TestError.self) { try sbd.sb("auto-remove", word) }
    #expect(throws: (any Error).self) {
      try sbd.client.call("auto-remove", ["days": JSON.parse(word) ?? .string(word)])
    }
    #expect(try status(sbd).days == 0)
  }

  /// A session that read injected instructions could otherwise have sbd delete the user's sessions.
  @Test func aSetRefusesToRunInsideClaudeCodeAndAReadDoesNot() throws {
    let sbd = try Instance()

    #expect(throws: TestError.self) { try sbd.sb("auto-remove", "1", env: ["CLAUDECODE": "1"]) }
    #expect(try status(sbd).days == 0)
    _ = try sbd.sb("auto-remove", env: ["CLAUDECODE": "1"])
  }

  // MARK: The age

  @Test func aSessionDoneForLessThanTheAgeStays() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1])
    let s = try sbd.idleSession()
    try sbd.markSessionDone(s.id)

    let run = try sweep(sbd, after: Self.dayMs - Self.hourMs)

    #expect(run.queued.isEmpty)
    #expect(skip(run, s.id) == nil)
    #expect(try sbd.listedIds().contains(s.id))
    #expect(try sbd.removal(s.id) == nil)
  }

  @Test func aSessionDoneForTheAgeIsRemoved() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1])
    let s = try sbd.idleSession()
    try sbd.markSessionDone(s.id)

    let run = try sweep(sbd, after: Self.dayMs + Self.hourMs)

    #expect(run.queued == [s.id])
    try sbd.waitUntilGone(s.id)
  }

  @Test func aSessionThatIsNotDoneStays() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1])
    let s = try sbd.idleSession()
    try sbd.markSessionDone(s.id)
    try sbd.sb("undone", s.id)
    try sbd.waitFor(s.id, "not Done") { $0.state != .done }

    let run = try sweep(sbd, after: 2 * Self.dayMs)

    #expect(run.queued.isEmpty)
    #expect(try sbd.listedIds().contains(s.id))
  }

  /// The age counts from the last time the session entered Done, so an undone session starts over.
  @Test func undoneResetsTheClock() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1])
    let s = try sbd.idleSession()
    try sbd.markSessionDone(s.id)
    try sweep(sbd, after: 20 * Self.hourMs)
    try sbd.sb("undone", s.id)
    try sbd.waitFor(s.id, "not Done") { $0.state != .done }
    try sbd.markSessionDone(s.id)

    let early = try sweep(sbd, after: 5 * Self.hourMs)

    #expect(early.queued.isEmpty)
    #expect(try sbd.listedIds().contains(s.id))

    let late = try sweep(sbd, after: 20 * Self.hourMs)

    #expect(late.queued == [s.id])
    try sbd.waitUntilGone(s.id)
  }

  /// A restart replays every event under the session as it is now, which is marked done, so the replay alone would
  /// date Done from the session's first event. sbd keeps the time that the session entered Done with the session.
  @Test func aRestartKeepsTheTimeASessionEnteredDone() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1])
    let s = try sbd.idleSession()
    try sbd.advanceClock(3 * Self.dayMs)
    try sbd.markSessionDone(s.id)
    let doneAt = try sbd.now()

    sbd.stopSbd()
    try sbd.startSbd()
    let early = try sweep(sbd, after: doneAt + Self.dayMs - Self.hourMs - (try sbd.now()))

    #expect(early.queued.isEmpty, Comment(rawValue: "\(early)"))
    #expect(try sbd.listedIds().contains(s.id))

    let late = try sweep(sbd, after: 2 * Self.hourMs)

    #expect(late.queued == [s.id], Comment(rawValue: "\(late)"))
  }

  @Test func aSetStartsASweepAtTheNextTick() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    try sbd.markSessionDone(s.id)
    try sbd.advanceClock(2 * Self.dayMs)

    try setDays(sbd, 1)

    try sbd.waitFor("a sweep after the set", timeout: 60) { try status(sbd).lastRun != nil }
    #expect(try status(sbd).lastRun?.queued == [s.id])
    try sbd.waitUntilGone(s.id)
  }

  /// The Removing row's Undo cancels the queued removal. The next sweep leaves the session while it stays in the
  /// same Done state, and takes it once it has been Done for the age again.
  @Test func anUndoneDeleteKeepsTheSessionUntilItIsDoneAgain() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1, "removalDelaySeconds": 600])
    let s = try sbd.idleSession()
    try sbd.markSessionDone(s.id)
    #expect(try sweep(sbd, after: 2 * Self.dayMs).queued == [s.id])
    #expect(cancelled(try sbd.cancelRemoval([s.id])) == [s.id])

    let kept = try sweep(sbd, after: 2 * Self.hourMs)

    #expect(kept.queued.isEmpty)
    #expect(skip(kept, s.id) != nil, Comment(rawValue: "\(kept)"))
    #expect(try sbd.removal(s.id) == nil)
    try sbd.sb("undone", s.id)
    try sbd.waitFor(s.id, "not Done") { $0.state != .done }
    try sbd.markSessionDone(s.id)
    #expect(try sweep(sbd, after: 2 * Self.dayMs).queued == [s.id])
  }

  /// A session that was Done before sbd recorded `doneSince` gets it at the first tick of the sbd that first sees it,
  /// and counts its age from there. The replay alone would date Done from the session's first event, which is 3 days
  /// older here.
  @Test func aSessionDoneBeforeTheUpgradeCountsFromTheFirstStart() throws {
    let sbd = try Instance(config: ["snapshotEvery": 0])
    let s = try sbd.idleSession()
    try sbd.markSessionDone(s.id)
    sbd.stopSbd()
    let store = try Store(path: sbd.home.database)
    var stored = try #require(try store.sessions().first { $0.id == s.id })
    stored.doneSince = nil
    try store.save(stored)
    #expect(try sbd.sqlite("UPDATE events SET t = t - \(3 * Self.dayMs) WHERE session = '\(s.id)'").status == 0)
    try sbd.startSbd()
    let startedAt = try sbd.now()
    try setDays(sbd, 1)

    let early = try sweep(sbd, after: startedAt + Self.dayMs - Self.hourMs - (try sbd.now()))

    #expect(early.queued.isEmpty, Comment(rawValue: "\(early)"))

    let late = try sweep(sbd, after: 2 * Self.hourMs)

    #expect(late.queued == [s.id], Comment(rawValue: "\(late)"))
  }

  // MARK: Safety

  /// A turn that runs past the age, with no hook since, would stop if the job took the session.
  @Test func aDoneSessionWhoseTurnRunsIsSkipped() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1])
    let s = try LiveCapTests().busySession(sbd, name: "busy", seconds: 60)
    try sbd.markSessionDone(s.id)

    let run = try sweep(sbd, after: 2 * Self.dayMs)

    #expect(run.queued.isEmpty, Comment(rawValue: "\(run)"))
    let reason = try #require(skip(run, s.id)?.reason, Comment(rawValue: "\(run)"))
    #expect(reason.contains("turn"), Comment(rawValue: reason))
    #expect(try sbd.removal(s.id) == nil)
  }

  /// `rm`'s checks refuse a worktree with uncommitted files, so the sweep leaves the session and its worktree and
  /// reports why. The next sweep reports it again.
  @Test func aSessionWhoseWorktreeHasUncommittedFilesIsSkippedAndReported() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1])
    let repo = try sbd.repoWithOrigin()
    let dirty = try sbd.worktreeSession(repo, branch: "haacked/dirty")
    try "x".write(toFile: "\(dirty.cwd)/notes.txt", atomically: true, encoding: .utf8)
    try sbd.markSessionDone(dirty.id)

    let run = try sweep(sbd, after: 2 * Self.dayMs)

    #expect(run.queued.isEmpty)
    let reason = try #require(skip(run, dirty.id)?.reason, Comment(rawValue: "\(run)"))
    #expect(reason.contains("uncommitted"), Comment(rawValue: reason))
    #expect(try sbd.removal(dirty.id) == nil)
    #expect(FileManager.default.fileExists(atPath: "\(dirty.cwd)/notes.txt"))
    let printed = try sbd.sb("auto-remove")
    #expect(printed.contains(dirty.id) && printed.contains("uncommitted"), "\(printed)")

    let again = try sweep(sbd, after: 2 * Self.hourMs)

    #expect(skip(again, dirty.id) != nil, Comment(rawValue: "\(again)"))
    let log = try String(contentsOfFile: sbd.home.log, encoding: .utf8)
    #expect(log.components(separatedBy: "auto-remove skipped \(dirty.id):").count == 2, Comment(rawValue: log))
  }

  @Test func aSessionWithUnpushedCommitsIsSkipped() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1])
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo, branch: "haacked/unpushed")
    try sbd.commit(s.cwd, "work.txt")
    try sbd.markSessionDone(s.id)

    let run = try sweep(sbd, after: 2 * Self.dayMs)

    #expect(run.queued.isEmpty)
    #expect(skip(run, s.id) != nil, Comment(rawValue: "\(run)"))
    #expect(try sbd.listedIds().contains(s.id))
  }

  @Test func aSessionWithAnOpenToDoIsSkipped() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1])
    let s = try sbd.idleSession()
    try sbd.addTodo(s.id, "Tell Alex the fix shipped")
    try sbd.markSessionDone(s.id)

    let run = try sweep(sbd, after: 2 * Self.dayMs)

    #expect(run.queued.isEmpty)
    let reason = try #require(skip(run, s.id)?.reason, Comment(rawValue: "\(run)"))
    #expect(reason.contains("open to-do"), Comment(rawValue: reason))
    #expect(try sbd.listedIds().contains(s.id))
  }

  /// The removal job keeps a session that the sweep queued when the session left Done before the job reached it.
  @Test func theJobKeepsAQueuedSessionThatLeftDone() throws {
    let s = try MergedPRRepo(config: ["removalDelaySeconds": 600])
    let merged = try s.merged(.breaker, push: true)
    try s.pollUntilDone(merged)
    try setDays(s.sbd, 1)
    #expect(try sweep(s.sbd, after: 2 * Self.dayMs).queued == [merged.id])
    s.github.change(RemovalPR.breaker.number) { $0["state"] = "OPEN" }
    try s.sbd.poll(all: true)
    try s.sbd.waitFor(merged.id, "not Done") { $0.state != .done }

    try s.sbd.advanceClock(601_000)

    try s.sbd.waitFor("the job to drop the removal") { try s.sbd.removal(merged.id) == nil }
    #expect(try s.sbd.listedIds().contains(merged.id))
    #expect(FileManager.default.fileExists(atPath: merged.cwd))
    let log = try String(contentsOfFile: s.sbd.home.log, encoding: .utf8)
    #expect(log.components(separatedBy: "auto-remove dropped \(merged.id):").count == 2, Comment(rawValue: log))
  }

  /// The removal job keeps a session that the sweep queued when a turn started before the job reached it, as a prompt
  /// typed in the session's pane starts one.
  @Test func theJobKeepsAQueuedSessionWhoseTurnRuns() throws {
    let sbd = try Instance(
      idleStopSeconds: 100 * 86_400, config: ["removeDoneAfterDays": 1, "removalDelaySeconds": 3])
    let s = try sbd.idleSession()
    try sbd.markSessionDone(s.id)
    #expect(try sweep(sbd, after: 2 * Self.dayMs).queued == [s.id])

    try sbd.postHook(s.id, "UserPromptSubmit", ["prompt": "one more thing"])

    try sbd.waitFor("the job to drop the removal", timeout: 30) { try sbd.removal(s.id) == nil }
    #expect(try sbd.listedIds().contains(s.id))
    let log = try String(contentsOfFile: sbd.home.log, encoding: .utf8)
    #expect(log.contains("auto-remove dropped \(s.id): the turn of"), Comment(rawValue: log))
  }

  /// A session that leaves Done after the sweep queued it loses the queued removal, so coming back to Done starts its
  /// age over.
  @Test func leavingDoneDropsAQueuedRemoval() throws {
    let sbd = try Instance(config: ["removeDoneAfterDays": 1, "removalDelaySeconds": 600])
    let s = try sbd.idleSession()
    try sbd.markSessionDone(s.id)
    #expect(try sweep(sbd, after: 2 * Self.dayMs).queued == [s.id])

    try sbd.sb("undone", s.id)
    try sbd.waitFor("the removal to drop") { try sbd.removal(s.id) == nil }
    try sbd.markSessionDone(s.id)
    try sbd.advanceClock(601_000)

    #expect(try sbd.removal(s.id) == nil)
    #expect(try sbd.listedIds().contains(s.id))
  }

  /// A clean worktree whose PR merged goes with its local branch, as `sb rm --done --worktree` removes it. The
  /// remote branch stays.
  @Test func aMergedSessionGoesWithItsWorktreeAndBranch() throws {
    let s = try MergedPRRepo()
    let merged = try s.merged(.breaker, push: true)
    try s.pollUntilDone(merged)
    try setDays(s.sbd, 1)

    let run = try sweep(s.sbd, after: 2 * Self.dayMs)

    #expect(run.queued == [merged.id], Comment(rawValue: "\(run)"))
    try s.sbd.waitUntilGone(merged.id)
    #expect(!FileManager.default.fileExists(atPath: merged.cwd))
    #expect(try !s.sbd.localBranch(s.repo, RemovalPR.breaker.branch))
    #expect(try s.sbd.git(s.origin, "branch", "--list", RemovalPR.breaker.branch).contains(RemovalPR.breaker.branch))
  }
}
