import AppKit
import SwitchboardCore

/// The action on a report, Run in PostHog or Start Session, as the detail pane's footer shows it.
enum ReportAction: Equatable {
  enum Kind: Equatable {
    case run
    case start
  }

  /// The run or the start is on its way to sbd. Both buttons ignore clicks until sbd answers.
  case starting(Kind)
  /// PostHog made the task. A set `runError` means its run did not start.
  case ran(SelfDrivingRun)
  /// sbd claimed the report and started the session.
  case sessionStarted(id: String, name: String)
  /// sbd claimed nothing, because someone holds the report.
  case held(ReportHolder)
  /// sbd or PostHog refused the action, with the reason. A failed run may still have made a task, so the app never
  /// sends it again on its own. Run shows again only after a fresh read of the report says that no one has claimed it.
  case failed(Kind, String)

  /// What the footer says under the buttons in red, or nil for an action that is on its way or went through.
  var message: String? {
    switch self {
    case .starting, .sessionStarted, .held: nil
    case .ran(let run): run.runError.map { "The task exists but its run did not start: \($0)" }
    case .failed(_, let reason): reason
    }
  }

  /// What VoiceOver announces when the action changes: the refusal, the started session, or the holder.
  func announcement(now: Int64) -> String? {
    switch self {
    case .sessionStarted(_, let name): "Started \(name)"
    case .held(let holder): SelfDrivingView.holderLine(holder, now: now)
    case .starting, .ran, .failed: message
    }
  }

  /// Whether the report has no action on its way or done, so Run and Start may send.
  var allowsAction: Bool {
    switch self {
    case .starting, .ran, .sessionStarted: false
    case .held, .failed: true
    }
  }
}

extension BoardModel {
  /// The shown P0 and P1 reports, which the list header counts in red.
  var urgentReportCount: Int { shownReports.filter { $0.priority == "P0" || $0.priority == "P1" }.count }

  /// The focused report while the list shows it, else the first row. A report whose action started or failed stays
  /// current while it keeps the focus, even after a list refresh drops it.
  var currentReport: InboxReport? {
    if let id = reportFocus {
      if let report = shownReports.first(where: { $0.id == id }) { return report }
      if let kept = keptReports[id] { return kept }
    }
    return shownReports.first
  }

  func moveReport(by step: Int, wrap: Bool = true) {
    guard let next = ListStep.step(shownReports.map(\.id), from: currentReport?.id, by: step, wrap: wrap) else {
      return
    }
    reportFocus = next
    reportJumps += 1
  }

  /// Publishes sbd's answer when it differs from the one shown. An answer that hides the main view moves it to the
  /// Inbox, and a selected session stays selected.
  func apply(selfDrivingList list: SelfDrivingList) {
    if selfDrivingList != list {
      selfDrivingList = list
      rereadClaimedDetails(of: list.reports)
    }
    guard !shownMainViews.contains(mainView) else { return }
    withNavVia("auto") { navigate(.replace) { mainView = .inbox } }
  }

  /// Reads the list off the main thread. sbd reads PostHog first when its last read is older than `seconds`.
  func refreshSelfDriving(olderThan seconds: Int) {
    let send = send
    selfDrivingWork.async {
      let reply = try? send("selfdriving-refresh", ["maxAgeSeconds": .number(Double(seconds))])
      let list = reply.flatMap { try? JSONCoding.convert($0, to: SelfDrivingList.self) }
      Task { @MainActor in if let list { self.apply(selfDrivingList: list) } }
    }
  }

  /// Reads the report's detail from PostHog through sbd into `reportDetails`, unless the detail has loaded or a read
  /// of it is on its way. A refused read is tried again on the next call.
  func loadReport(_ id: String) {
    if case .success = reportDetails[id] { return }
    guard loadingReports.insert(id).inserted else { return }
    readReport(id)
  }

  /// Reads the report's detail again, even when it has loaded or a read of it is on its way. `reportWork` is serial,
  /// so this read's answer lands after any earlier read's. Run hides until the read lands. A refusal replaces the
  /// earlier detail, so Run stays hidden when the read fails.
  func reloadReport(_ id: String) {
    loadingReports.insert(id)
    readReport(id)
  }

  /// Reads again each listed report whose loaded detail says that someone holds it. The list holds only the reports
  /// that PostHog says no one holds, so such a detail is older than the list.
  private func rereadClaimedDetails(of reports: [InboxReport]) {
    for report in reports where !loadingReports.contains(report.id) {
      guard case .success(let detail) = reportDetails[report.id], detail.workState != "unclaimed" else { continue }
      reloadReport(report.id)
    }
  }

  private func readReport(_ id: String) {
    let send = send
    reportWork.async {
      let result: Result<InboxReportDetail, APIError>
      do {
        let reply = try send("selfdriving-report", ["id": .string(id)])
        result = .success(try JSONCoding.convert(reply, to: InboxReportDetail.self))
      } catch {
        result = .failure(APIError("\(error)"))
      }
      Task { @MainActor in
        self.loadingReports.remove(id)
        self.reportDetails[id] = result
      }
    }
  }

  /// Whether the report's detail has loaded, no read of it is on its way, and PostHog says that no one has claimed it.
  /// It answers false when `work_state` is missing or unknown. `showsStart` adds the action checks and decides
  /// whether the footer offers Start and Run.
  func showsRun(for id: String) -> Bool {
    guard !loadingReports.contains(id), case .success(let detail) = reportDetails[id] else { return false }
    return detail.workState == "unclaimed"
  }

  /// Starts PostHog's cloud agent run on the report. It sends one `selfdriving-run` and never sends it again: a
  /// click while the run is on its way, or after it started, does nothing. The footer's Open run button opens the
  /// task.
  func runReport(_ report: InboxReport) {
    let id = report.id
    guard showsStart(for: id) else { return }
    begin(.run, on: report)
    perform(
      "selfdriving-run", ["id": .string(id)], on: selfDrivingWork,
      then: { reply in
        guard let run = try? JSONCoding.convert(reply, to: SelfDrivingRun.self) else {
          self.failRun(
            id, "sbd's answer to the run isn't a run, so the run may have started. Check the report in PostHog")
          return
        }
        self.reportActions[id] = .ran(run)
        self.refreshSelfDriving(olderThan: 0)
      },
      failed: { self.failRun(id, "\($0)") })
  }

  /// Whether the footer offers Start and Run: the detail says unclaimed, no action is on its way or done, and no
  /// session works on the report.
  func showsStart(for id: String) -> Bool { showsRun(for: id) && mayAct(on: id) }

  /// Whether neither Run nor Start of the report is on its way or done, and no session works on it.
  private func mayAct(on id: String) -> Bool {
    reportSession(for: id) == nil && (reportActions[id]?.allowsAction ?? true)
  }

  /// Keeps the report in the pane and marks its action as on its way.
  private func begin(_ kind: ReportAction.Kind, on report: InboxReport) {
    reportFocus = report.id
    keptReports[report.id] = report
    reportActions[report.id] = .starting(kind)
  }

  /// The session that Open Session selects: one that the app lists, else the one that this app's start made.
  func openSession(for id: String) -> String? {
    if let listed = reportSession(for: id) { return listed.id }
    if case .sessionStarted(let session, _) = reportActions[id] { return session }
    return nil
  }

  /// Drops the action of each report whose started session the app listed and `list` no longer holds, and reads the
  /// report again, so Start shows only once a fresh read says that no one holds the report. A started session that
  /// the app never listed keeps its action, because the app can't tell it from one that sbd has not listed yet.
  func forgetStartsOfRemovedSessions(keeping list: [SessionSummary]) {
    let gone = Set(allSessions.map(\.id)).subtracting(list.map(\.id))
    guard !gone.isEmpty else { return }
    for (id, action) in reportActions {
      guard case .sessionStarted(let session, _) = action, gone.contains(session) else { continue }
      reportActions[id] = nil
      reloadReport(id)
    }
  }

  /// The session that works on the report, live or stopped, by the report's id in any case, as sbd's
  /// `sessionWorking(onReport:)` finds it.
  func reportSession(for id: String) -> SessionSummary? {
    allSessions.first { $0.selfDrivingReport?.matches(id) == true }
  }

  /// Whether Start needs a folder from the user: the report has no `validRepoSlug`, as sbd reads it.
  func reportNeedsFolder(_ report: InboxReport) -> Bool { report.validRepoSlug == nil }

  /// The project that Start uses for the report: the user's pick, else the group that holds the most sessions in the
  /// report's repository. A report without a usable slug has no default.
  func reportGroup(_ report: InboxReport) -> String? {
    reportGroupPicks[report.id]
      ?? report.validRepoSlug.flatMap { KnownRepos.preferredGroup(repository: $0, sessions: allSessions) }
  }

  /// The holder line under the footer's buttons: sbd's `heldBy` answer, else the person whose claim the loaded detail
  /// names when the detail says that someone works on the report.
  func reportHolderLine(for id: String, now: Int64) -> String? {
    if case .held(let holder) = reportActions[id] { return SelfDrivingView.holderLine(holder, now: now) }
    guard case .success(let detail) = reportDetails[id], detail.workState != "unclaimed",
      let claim = detail.holder, let name = claim.person
    else { return nil }
    return SelfDrivingView.holderLine(name: name, sinceMs: claim.claimedAtMs, now: now)
  }

  /// The confirmation's Take Over button: takes the report over from the holder that the pane shows. A report that
  /// names no repository asks `chooseFolder` for the folder when no earlier start of it sent one, because sbd needs
  /// it for every start.
  func confirmTakeover(of report: InboxReport, chooseFolder: () -> String?) {
    confirmingTakeover = nil
    guard case .held(let holder) = reportActions[report.id], let claim = holder.claimId else { return }
    var path: String?
    if reportNeedsFolder(report), reportPaths[report.id] == nil {
      guard let chosen = chooseFolder() else { return }
      path = chosen
    }
    startReportSession(report, path: path, takeoverClaimId: claim)
  }

  /// The confirmation's Cancel button, which sends nothing.
  func cancelTakeover() { confirmingTakeover = nil }

  /// Whether the pane offers Take Over: sbd answered that another person holds the report, and PostHog named the
  /// claim, which a takeover must send.
  func showsTakeOver(for id: String) -> Bool {
    guard case .held(let holder) = reportActions[id], !holder.isYou, let claim = holder.claimId else { return false }
    return !claim.isEmpty
  }

  /// Starts a local session on the report through sbd, which claims the report in PostHog first. The app sends only
  /// the id, `path`, the project (`group`, else `reportGroup`), and `takeoverClaimId`, because sbd builds the
  /// prompt from its own read. Without `takeoverClaimId`, it sends only when the pane offers Start. With it, it sends
  /// only when the pane shows another person's claim with that id. A takeover without `path` sends the folder that the
  /// report's last start sent, because sbd resolves the checkout again. A report that needs a folder sends nothing
  /// without a path.
  func startReportSession(
    _ report: InboxReport, path: String? = nil, group: String? = nil, takeoverClaimId: String? = nil
  ) {
    let id = report.id
    let path = path ?? (takeoverClaimId == nil ? nil : reportPaths[id])
    guard reportSession(for: id) == nil, path?.isEmpty == false || !reportNeedsFolder(report) else { return }
    if let takeoverClaimId {
      guard showsTakeOver(for: id), case .held(let holder) = reportActions[id], holder.claimId == takeoverClaimId
      else { return }
    } else {
      guard showsStart(for: id) else { return }
    }
    begin(.start, on: report)
    sendStart(report, path: path, group: group, takeoverClaimId: takeoverClaimId)
  }

  /// Clones the report's repository with `issues-clone` into the first repo root, then starts the report there in
  /// `reportGroup`.
  func cloneAndStartReport(_ report: InboxReport) {
    let id = report.id
    guard let slug = report.validRepoSlug, showsStart(for: id) else { return }
    begin(.start, on: report)
    perform(
      "issues-clone", ["repo": .string(slug)], on: selfDrivingWork,
      then: { result in
        guard let path = result["path"]?.string else {
          self.reportActions[id] = .failed(.start, "sbd's answer to the clone names no folder")
          return
        }
        self.sendStart(report, path: path, group: nil, takeoverClaimId: nil)
      },
      failed: { self.reportActions[id] = .failed(.start, "\($0)") })
  }

  private func sendStart(_ report: InboxReport, path: String?, group: String?, takeoverClaimId: String?) {
    let id = report.id
    var args: [String: JSON] = ["id": .string(id)]
    if let path {
      args["path"] = .string(path)
      reportPaths[id] = path
    }
    if let group = group ?? reportGroup(report) { args["group"] = .string(group) }
    if let takeoverClaimId { args["takeoverClaimId"] = .string(takeoverClaimId) }
    perform(
      "selfdriving-start", args, on: selfDrivingWork,
      then: { reply in
        let answer = try? JSONCoding.convert(reply, to: SelfDrivingStart.self)
        if let session = answer?.started {
          self.reportActions[id] = .sessionStarted(id: session.id, name: session.name)
          self.refreshSelfDriving(olderThan: 0)
        } else if let holder = answer?.heldBy {
          self.reportActions[id] = .held(holder)
          self.reloadReport(id)
        } else {
          self.failStart(id, "sbd's answer to the start names no session and no holder. Check the report in PostHog")
        }
      },
      failed: { self.failStart(id, "\($0)") })
  }

  /// A refused start reads the report again, because a takeover that sbd refused can leave the report unclaimed or
  /// held by someone new. The shown detail stays until the new read lands.
  private func failStart(_ id: String, _ reason: String) {
    reportActions[id] = .failed(.start, reason)
    reloadReport(id)
  }

  /// Releases the PostHog claim of the session's report and keeps the session. sbd's refusal shows in the banner.
  func releaseReport(session: String) {
    perform("selfdriving-release", ["session": .string(session)], on: selfDrivingWork)
  }

  /// The report of a failed run stays in `keptReports`, so the detail pane shows the failure until the user focuses
  /// another report. A run that timed out may have made a task, so the report's detail is read again, and Run stays hidden
  /// until that read says unclaimed.
  private func failRun(_ id: String, _ reason: String) {
    reportActions[id] = .failed(.run, reason)
    reloadReport(id)
  }

  /// Reads what the stored key can see into `selfDrivingSetup`. A refusal from sbd shows as the key's error. With
  /// `keepingOnFailure`, an `other` error, such as an outage, leaves the loaded setup on screen.
  func loadSelfDrivingSetup(keepingOnFailure keep: Bool = false) {
    selfDrivingSetupRequests += 1
    let request = selfDrivingSetupRequests
    selfDrivingSetupLoading = true
    let send = send
    selfDrivingWork.async {
      let setup = Self.decode(SelfDrivingSetup.self, Result { try send("selfdriving-setup", [:]) }) {
        SelfDrivingSetup(keyError: $0)
      }
      Task { @MainActor in
        guard request == self.selfDrivingSetupRequests else { return }
        if keep, setup.keyError?.code == .other {
          self.selfDrivingSetupLoading = false
        } else {
          self.replaceSelfDrivingSetup(setup)
        }
      }
    }
  }

  /// Sends a pasted key to sbd, which checks it and saves it when `save` is true. A saved key's answer replaces
  /// `selfDrivingSetup`. A save that failed for a reason other than a refused key rereads the setup, because the
  /// write can land before its read-back fails.
  /// `done` gets the answer, or sbd's refusal as an unsaved answer.
  func checkSelfDrivingKey(_ key: String, save: Bool, done: @escaping (SelfDrivingKeyResult) -> Void) {
    let send = send
    selfDrivingWork.async {
      let reply = Result { try send("selfdriving-key", ["key": .string(key), "save": .bool(save)]) }
      let answer = Self.decode(SelfDrivingKeyResult.self, reply) {
        SelfDrivingKeyResult(saved: false, setup: SelfDrivingSetup(keyError: $0))
      }
      Task { @MainActor in
        if answer.saved {
          self.replaceSelfDrivingSetup(answer.setup)
        } else if save, answer.setup.keyError?.code != .refused {
          self.loadSelfDrivingSetup(keepingOnFailure: true)
        }
        done(answer)
      }
    }
  }

  /// Shows a setup answer and drops the answers of the reads that started before it.
  private func replaceSelfDrivingSetup(_ setup: SelfDrivingSetup) {
    selfDrivingSetupRequests += 1
    selfDrivingSetupLoading = false
    selfDrivingSetup = setup
  }

  /// sbd's reply as `T`, or `failure` of an `other` error for a refusal or a reply that isn't a `T`.
  private nonisolated static func decode<T: Decodable>(
    _ type: T.Type, _ reply: Result<JSON, Error>, failure: (SelfDrivingError) -> T
  ) -> T {
    do {
      return try JSONCoding.convert(try reply.get(), to: T.self)
    } catch {
      return failure(SelfDrivingError(code: .other, message: "\(error)"))
    }
  }

  /// Saves Settings ▸ Self-driving. `done` gets sbd's refusal, or nil, so the pane can show it.
  func saveSelfDrivingSettings(
    enabled: Bool, projectId: Int, reviewers: [String], tags: [String], done: @escaping (String?) -> Void
  ) {
    let args: [String: JSON] = [
      "enabled": .bool(enabled), "projectId": .number(Double(projectId)),
      "reviewers": .array(reviewers.map(JSON.string)), "tags": .array(tags.map(JSON.string)),
    ]
    perform(
      "selfdriving-settings", args,
      then: { reply in
        if let list = try? JSONCoding.convert(reply, to: SelfDrivingList.self) { self.apply(selfDrivingList: list) }
        done(nil)
      },
      failed: { done("\($0)") })
  }
}
