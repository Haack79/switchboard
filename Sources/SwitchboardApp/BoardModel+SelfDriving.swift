import AppKit
import SwitchboardCore

/// The action on a report, Run in PostHog, as the detail pane's footer shows it.
enum ReportAction: Equatable {
  /// The run is on its way to PostHog. Run ignores clicks until sbd answers.
  case starting
  /// PostHog made the task. A set `runError` means its run did not start.
  case ran(SelfDrivingRun)
  /// sbd or PostHog refused the run, with the reason. The run may still have made a task, so the app never sends it
  /// again on its own. Run shows again only after a fresh read of the report says that no one has claimed it.
  case failed(String)

  /// What the footer says under the button, or nil for a run that is on its way or started cleanly.
  var message: String? {
    switch self {
    case .starting: nil
    case .ran(let run): run.runError.map { "The task exists but its run did not start: \($0)" }
    case .failed(let reason): reason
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
    if selfDrivingList != list { selfDrivingList = list }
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
  /// so this read's answer lands after any earlier read's. A refusal replaces the earlier detail, so Run hides when
  /// the read fails.
  func reloadReport(_ id: String) {
    loadingReports.insert(id)
    readReport(id)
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

  /// Whether the detail pane offers Run for the report: only when its detail has loaded and PostHog says that no one
  /// has claimed it. A missing or unknown `work_state` hides Run.
  func showsRun(for id: String) -> Bool {
    guard case .success(let detail) = reportDetails[id] else { return false }
    return detail.workState == "unclaimed"
  }

  /// Starts PostHog's cloud agent run on the report. It sends one `selfdriving-run` and never sends it again: a
  /// click while the run is on its way, or after it started, does nothing. The footer's Open run button opens the
  /// task.
  func runReport(_ report: InboxReport) {
    let id = report.id
    guard showsRun(for: id) else { return }
    switch reportActions[id] {
    case .starting, .ran: return
    case .failed, nil: break
    }
    reportFocus = id
    keptReports[id] = report
    reportActions[id] = .starting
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

  /// The report of a failed run stays in `keptReports`, so the detail pane shows the failure until the user focuses
  /// another report. A run that timed out may have made a task, so the report's detail is read again, and Run stays hidden
  /// until that read says unclaimed.
  private func failRun(_ id: String, _ reason: String) {
    reportActions[id] = .failed(reason)
    reportDetails[id] = nil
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
