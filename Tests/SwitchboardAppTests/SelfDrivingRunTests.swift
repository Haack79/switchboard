import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// Long enough for a request that the model queues to reach `send`.
private func grace() async { try? await Task.sleep(nanoseconds: 300_000_000) }

private let first = reportFixture("0f1e2d3c-0000-4000-8000-00000000000a", priority: "P0")
private let second = reportFixture("0f1e2d3c-0000-4000-8000-00000000000b", priority: "P1")

private let started = SelfDrivingRun(taskURL: "https://us.posthog.com/project/2/tasks/t1", runError: nil)

/// What sbd answers when PostHog says the key lacks a scope. It reaches the app as plain text.
private let scopeRefusal = PostHogMCP.classify(
  status: 403, text: "API key missing the required scope(s): task:write. Add it to the key."
).message

/// Loads `report`'s detail with `workState` through `selfdriving-report` and waits until it lands. With `again`, it
/// reads a detail that has loaded again, as the run's failure does.
@MainActor
private func load(
  _ model: BoardModel, _ sbd: FakeSelfDrivingSbd, _ report: InboxReport, workState: String?, again: Bool = false
) async throws {
  let loads = sbd.count("selfdriving-report")
  sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(report, workState: workState)))
  if again { model.reloadReport(report.id) } else { model.loadReport(report.id) }
  await settle { sbd.count("selfdriving-report") > loads && model.reportDetails[report.id] != nil }
  await grace()
}

/// A model on `sbd` whose list holds `first` and `second`, focused on `first`, whose detail is unclaimed.
@MainActor
private func runnable(_ sbd: FakeSelfDrivingSbd) async throws -> BoardModel {
  let model = selfDrivingModel([first, second])
  model.send = sbd.send
  model.show(.selfDriving)
  model.reportFocus = first.id
  try await load(model, sbd, first, workState: "unclaimed")
  try #require(model.showsRun(for: first.id))
  return model
}

@MainActor
@Suite struct SelfDrivingRunTests {
  // MARK: The run state machine

  @Test func aReportWithNoRunIsIdle() async throws {
    let model = try await runnable(FakeSelfDrivingSbd())

    #expect(model.reportActions[first.id] == nil)
  }

  @Test func runSendsOneRunRequestWithTheReportsId() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    let model = try await runnable(sbd)

    model.runReport(first)
    await settle { model.reportActions[first.id] == .ran(started) }
    await grace()

    #expect(sbd.count("selfdriving-run") == 1)
    #expect(sbd.sent.value.first { $0.op == "selfdriving-run" }?.args == ["id": .string(first.id)])
  }

  /// A double click, or Return pressed twice, while the first run is on its way sends no second run (Risk 2).
  @Test func aSecondRunWhileStartingSendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd(holdsRun: true)
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    defer { for _ in 0..<3 { sbd.runGate?.signal() } }
    let model = try await runnable(sbd)

    model.runReport(first)
    await sbd.sent.wait(for: "selfdriving-run")
    #expect(model.reportActions[first.id] == .starting)
    model.runReport(first)
    model.runReport(first)
    await grace()
    sbd.runGate?.signal()
    await settle { model.reportActions[first.id] == .ran(started) }
    await grace()

    #expect(sbd.count("selfdriving-run") == 1)
    #expect(model.reportActions[first.id] == .ran(started))
  }

  @Test func aSuccessHoldsTheTaskURLAndRefreshesTheList() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    sbd.reply("selfdriving-refresh", try JSON(encoding: selfDrivingListFixture([first, second])))
    let model = try await runnable(sbd)

    model.runReport(first)
    await sbd.sent.wait(for: "selfdriving-refresh")
    await settle { model.reportActions[first.id] == .ran(started) }

    #expect(model.reportActions[first.id] == .ran(started))
    #expect(model.reportActions[first.id]?.message == nil)
    #expect(sbd.count("selfdriving-run") == 1)
  }

  @Test func aScopeRefusalSaysWhichScopesToAdd() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-run", scopeRefusal)
    let model = try await runnable(sbd)

    model.runReport(first)
    await settle { model.reportActions[first.id]?.message != nil }

    let message = try #require(model.reportActions[first.id]?.message)
    #expect(message.contains("Task: Write"), "\(message)")
    #expect(message.contains("Inbox: Write") || message.contains(SelfDriving.keyScopes), "\(message)")
  }

  /// The footer shows the refusal, so the window's banner stays clear.
  @Test func aRefusalShowsInTheFooterAndNotTheBanner() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-run", PostHogMCP.classify(status: 409, text: "report_action_run_active").message)
    let model = try await runnable(sbd)

    model.runReport(first)
    await settle { model.reportActions[first.id]?.message != nil }

    #expect(model.reportActions[first.id]?.message?.contains("report_action_run_active") == true)
    #expect(model.actionError == nil)
  }

  /// A failed run may have made a task, so nothing sends it again (Risk 2).
  @Test(arguments: [
    "PostHog answered HTTP 502: bad gateway", "sbd closed the connection",
    "PostHog didn't answer within 30 s, so the run may have started. Check the report in PostHog",
  ])
  func aFailedRunIsNotSentAgain(_ refusal: String) async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-run", refusal)
    let model = try await runnable(sbd)

    model.runReport(first)
    await settle { model.reportActions[first.id]?.message != nil }
    await grace()

    #expect(sbd.count("selfdriving-run") == 1)
  }

  @Test func aRunErrorSaysTheTaskExistsAndKeepsTheTaskURL() async throws {
    let sbd = FakeSelfDrivingSbd()
    let failedRun = SelfDrivingRun(taskURL: started.taskURL, runError: "no sandbox capacity")
    sbd.reply("selfdriving-run", try JSON(encoding: failedRun))
    let model = try await runnable(sbd)

    model.runReport(first)
    await settle { model.reportActions[first.id] == .ran(failedRun) }

    #expect(model.reportActions[first.id] == .ran(failedRun))
    let message = try #require(model.reportActions[first.id]?.message)
    #expect(message.lowercased().contains("the task exists but its run did not start"), "\(message)")
  }

  /// Run is the footer's button, but the model refuses a run that the button would not offer (Risk 3).
  @Test(arguments: ["working", "in_review", "done"])
  func aClaimedReportSendsNoRun(_ workState: String) async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    let model = selfDrivingModel([first])
    model.send = sbd.send
    try await load(model, sbd, first, workState: workState)

    model.runReport(first)
    await grace()

    #expect(sbd.count("selfdriving-run") == 0)
    #expect(model.reportActions[first.id] == nil)
  }

  /// A run that timed out may have made a task. Run stays hidden until a fresh read of the report says unclaimed.
  @Test func aFailedRunReadsTheReportAgainBeforeRunShows() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse(
      "selfdriving-run", "PostHog didn't answer within 30 s, so the run may have started. Check the report in PostHog")
    let model = try await runnable(sbd)
    let loads = sbd.count("selfdriving-report")
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "working")))

    model.runReport(first)
    await settle { sbd.count("selfdriving-report") > loads && model.reportDetails[first.id] != nil }
    await grace()

    #expect(model.reportActions[first.id]?.message != nil)
    #expect(!model.showsRun(for: first.id))
    model.runReport(first)
    await grace()
    #expect(sbd.count("selfdriving-run") == 1)
  }

  /// Once the task exists, Run turns into Open run, so another call makes no second task (Risk 2).
  @Test func aRunAfterTheTaskExistsSendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    let model = try await runnable(sbd)
    model.runReport(first)
    await settle { model.reportActions[first.id] == .ran(started) }

    model.runReport(first)
    await grace()

    #expect(sbd.count("selfdriving-run") == 1)
  }

  /// A refused re-read replaces the unclaimed detail, so Run hides until a read says unclaimed again.
  @Test func aRefusedReReadHidesRun() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = try await runnable(sbd)
    sbd.refuse("selfdriving-report", "PostHog answered HTTP 502: bad gateway")

    model.reloadReport(first.id)
    await settle { !model.showsRun(for: first.id) }

    #expect(!model.showsRun(for: first.id))
  }

  // MARK: The report stays in view after its run

  /// The list asks PostHog for unclaimed reports, so the refresh after a run drops the report.
  @MainActor
  private func ranAndDropped() async throws -> (BoardModel, FakeSelfDrivingSbd) {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    sbd.reply("selfdriving-refresh", try JSON(encoding: selfDrivingListFixture([second])))
    let model = try await runnable(sbd)
    model.runReport(first)
    await sbd.sent.wait(for: "selfdriving-refresh")
    await settle {
      model.reportActions[first.id] == .ran(started)
        && model.selfDrivingList?.reports.contains { $0.id == first.id } == false
    }
    try #require(model.selfDrivingList?.reports.map(\.id) == [second.id])
    return (model, sbd)
  }

  @Test func afterARunTheDroppedReportStaysCurrentWithItsRun() async throws {
    let (model, _) = try await ranAndDropped()

    #expect(model.currentReport?.id == first.id)
    #expect(model.reportActions[first.id] == .ran(started))
  }

  /// A plain refresh of the list must not take the report out of the detail pane either.
  @Test func aLaterListReplyKeepsTheReportCurrent() async throws {
    let (model, _) = try await ranAndDropped()

    model.apply(selfDrivingList: selfDrivingListFixture([second]))

    #expect(model.currentReport?.id == first.id)
  }

  /// Open run comes from the run state, so a claimed re-read hides only the Run button.
  @Test(arguments: ["working", "in_review", "done"])
  func aClaimedReReadKeepsOpenRun(_ workState: String) async throws {
    let (model, sbd) = try await ranAndDropped()

    try await load(model, sbd, first, workState: workState, again: true)

    #expect(!model.showsRun(for: first.id))
    #expect(model.reportActions[first.id] == .ran(started))
    #expect(model.currentReport?.id == first.id)
  }

  /// A run that fails after a list refresh dropped its report keeps the report and the failure in the detail pane.
  /// A refusal and an answer that isn't a run both fail the run.
  @Test(arguments: [
    "PostHog answered HTTP 502: bad gateway",
    "sbd's answer to the run isn't a run, so the run may have started. Check the report in PostHog",
  ])
  func aFailedRunKeepsTheDroppedReportCurrentUntilAnotherIsFocused(_ reason: String) async throws {
    let sbd = FakeSelfDrivingSbd(holdsRun: true)
    if reason.hasPrefix("PostHog") { sbd.refuse("selfdriving-run", reason) }
    defer { sbd.runGate?.signal() }
    let model = try await runnable(sbd)

    model.runReport(first)
    await sbd.sent.wait(for: "selfdriving-run")
    model.apply(selfDrivingList: selfDrivingListFixture([second]))
    sbd.runGate?.signal()
    await settle { model.reportActions[first.id] == .failed(reason) }

    #expect(model.currentReport?.id == first.id)
    #expect(model.reportActions[first.id] == .failed(reason))
    model.reportFocus = second.id
    model.reportFocus = first.id
    #expect(model.keptReports[first.id] == nil)
    #expect(model.currentReport?.id == second.id)
  }

  @Test func focusingAnotherReportDropsTheKeptCopy() async throws {
    let (model, _) = try await ranAndDropped()

    model.reportFocus = second.id
    #expect(model.currentReport?.id == second.id)
    model.reportFocus = first.id

    #expect(model.currentReport?.id == second.id)
  }

  // MARK: When Run shows (Risk 3)

  @Test func runIsHiddenBeforeTheDetailLoads() {
    let model = selfDrivingModel([first])
    model.reportFocus = first.id

    #expect(!model.showsRun(for: first.id))
  }

  @Test func runIsHiddenWhenTheDetailFailsToLoad() async {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-report", "PostHog answered HTTP 404: not found")
    let model = selfDrivingModel([first])
    model.send = sbd.send
    model.reportFocus = first.id

    model.loadReport(first.id)
    await settle { model.reportDetails[first.id] != nil }
    await grace()

    #expect(!model.showsRun(for: first.id))
  }

  /// Only exactly `unclaimed` shows Run. A missing state, a null assignee with `in_review`, and any other text
  /// hide it.
  @Test(
    arguments: zip(
      [
        nil, "in_review", "working", "done", "in_progress", "claimed", "", "Unclaimed", "UNCLAIMED", " unclaimed",
        "unclaimed ", "unclaimed",
      ] as [String?],
      [false, false, false, false, false, false, false, false, false, false, false, true]))
  func runShowsOnlyForAnUnclaimedDetail(_ workState: String?, _ shows: Bool) async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = selfDrivingModel([first])
    model.send = sbd.send
    model.reportFocus = first.id

    try await load(model, sbd, first, workState: workState)

    #expect(model.showsRun(for: first.id) == shows)
  }

  /// A detail loaded for one report says nothing about another.
  @Test func anUnclaimedDetailShowsRunOnlyForItsReport() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = selfDrivingModel([first, second])
    model.send = sbd.send

    try await load(model, sbd, first, workState: "unclaimed")

    #expect(model.showsRun(for: first.id))
    #expect(!model.showsRun(for: second.id))
  }

  // MARK: Detail reads

  /// The pane asks for the detail each time it shows the report. A loaded detail stays, so sbd reads PostHog once.
  @Test func aLoadedDetailIsNotReadAgain() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = try await runnable(sbd)
    let loads = sbd.count("selfdriving-report")

    model.loadReport(first.id)
    await grace()

    #expect(sbd.count("selfdriving-report") == loads)
  }

  @Test func aSecondLoadWhileTheFirstIsOnItsWaySendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "unclaimed")))
    let model = selfDrivingModel([first])
    model.send = sbd.send

    model.loadReport(first.id)
    model.loadReport(first.id)
    await settle { model.reportDetails[first.id] != nil }
    await grace()

    #expect(sbd.count("selfdriving-report") == 1)
  }

  @Test func aRefusedLoadIsReadAgain() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-report", "PostHog answered HTTP 502: bad gateway")
    let model = selfDrivingModel([first])
    model.send = sbd.send
    model.loadReport(first.id)
    await settle { model.reportDetails[first.id] != nil }
    await grace()

    try await load(model, sbd, first, workState: "unclaimed")

    #expect(sbd.count("selfdriving-report") == 2)
    #expect(model.showsRun(for: first.id))
  }
}
