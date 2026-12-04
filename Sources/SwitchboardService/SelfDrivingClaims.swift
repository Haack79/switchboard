import Foundation
import SwitchboardCore

/// The PostHog claims that sbd makes for local sessions on self-driving reports. PostHog's claims never expire, so
/// sbd keeps a record of each claim in the store until a release succeeds or PostHog says the claim is gone. Every
/// attach and release runs on `queue`, so no two of them act on one record at once. Every read and write of a record
/// runs on the state queue. A start runs on the caller's thread and writes the report's record only while it holds
/// the report's action slot, and a settle skips a `claiming` record whose slot is held. Each other change reads the
/// record again on the state queue.
final class SelfDrivingClaims: @unchecked Sendable {
  let queue = DispatchQueue(label: "sbd.selfdriving-claims")
  unowned let service: Service
  let poller: SelfDrivingPoller
  /// When each report's record may next call PostHog after a failure, and the wait after the next one. Only `queue`
  /// reads and writes it.
  private var retries: [String: (at: Int64, wait: Int64)] = [:]
  /// Why each report's last call failed. Only `queue` reads and writes it.
  private var failures: [String: String] = [:]
  private var timer: DispatchSourceTimer?

  static let firstWaitMs: Int64 = 30_000
  static let longestWaitMs: Int64 = 30 * 60_000

  init(service: Service, poller: SelfDrivingPoller) {
    self.service = service
    self.poller = poller
  }

  /// Settles the records that a crash or a failed call left, now and on a timer. The timer ticks every
  /// `pollSeconds`, at most a minute, whether or not the view shows, and 0 turns it off.
  func start() {
    kick()
    let seconds = min(poller.currentSettings.pollSeconds, 60)
    guard seconds > 0 else { return }
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now() + seconds, repeating: seconds)
    t.setEventHandler { [self] in settleAll() }
    t.resume()
    timer = t
  }

  /// Settles every record on `queue` without waiting.
  func kick() {
    queue.async { [self] in settleAll() }
  }

  /// Waits for the work that `queue` holds, such as the release of a session that was just removed.
  func waitForQueue() {
    queue.sync {}
  }

  // MARK: Start

  /// `selfdriving-start`: claims the report and starts a session on it in manual mode. It answers `heldBy` when
  /// someone else holds the report. Every check that can fail without PostHog runs before the claim. A failure after
  /// the claim releases it.
  func start(_ args: JSON) throws -> SelfDrivingStart {
    let id = args["id"]?.string ?? ""
    let path = args["path"]?.string
    let group = args["group"]?.string
    let takeover = args["takeoverClaimId"]?.string
    return try poller.withActionSlot(id) { s in
      try start(id: id.lowercased(), path: path, group: group, takeover: takeover, s)
    }
  }

  private func start(id: String, path: String?, group: String?, takeover: String?, _ s: SelfDrivingSettings)
    throws -> SelfDrivingStart
  {
    try service.queue.sync {
      if let session = service.sessionWorking(onReport: id) {
        throw APIError("\(service.mention(session)) already works on this report")
      }
    }
    let client = try SelfDrivingPoller.client(s)
    var detail = try SelfDrivingPoller.detail(client, id: id, s)
    guard detail.report.id.lowercased() == id else {
      throw APIError("PostHog answered report \(detail.report.id) for \(id), so sbd started nothing")
    }
    detail.report.posthogURL = SelfDriving.reportPage(detail.report, appURL: s.appURL, projectId: s.projectId)
    let branch = SelfDriving.branch(for: detail.report, prefix: service.config.branchPrefix)
    let repository = detail.report.repoSlug.flatMap { Issues.validRepo($0) ? $0 : nil }
    let repo = try service.worktreeCheckout(of: repository, path: path, branch: branch)
    let (groupId, preset) = try service.queue.sync {
      let presets = service.issueSettings.allPresets
      return (
        try group.map { try service.lookupGroup(["group": .string($0)]) },
        IssuePreset.choose(presets, last: nil, default: service.issueSettings.defaultPreset) ?? presets[0]
      )
    }
    if let takeover {
      guard let holder = detail.holder, holder.claimId == takeover else {
        if let holder = detail.holder { return SelfDrivingStart(heldBy: heldBy(holder, client, s)) }
        throw APIError("no one holds the report any more, so sbd took nothing over. Start it again")
      }
    } else if detail.workState != "unclaimed" {
      if let holder = detail.holder { return SelfDrivingStart(heldBy: heldBy(holder, client, s)) }
      throw SelfDrivingError(
        code: .other,
        message: "PostHog says the report is \(detail.workState ?? "in no known state"), so sbd didn't start a session")
    }
    var record = SelfDrivingClaim(reportId: id, projectId: s.projectId, url: s.url, state: .claiming)
    try service.queue.sync {
      guard try service.store.selfDrivingClaims().allSatisfy({ $0.reportId != id }) else {
        throw APIError("sbd still has to release its last claim of this report, so it didn't claim it again")
      }
      try service.store.save(claim: record)
    }
    let answer: JSON
    do {
      answer = try takeover.map { try client.takeOver(id: id, claimId: $0) } ?? client.claim(id: id)
    } catch let error as SelfDrivingError where error.isClaimConflict {
      try delete(record)
      if let holder = try SelfDrivingPoller.detail(client, id: id, s).holder {
        return SelfDrivingStart(heldBy: heldBy(holder, client, s))
      }
      throw error
    } catch {
      // PostHog may have made the claim. The record stays `claiming`, so the next settle finds out and releases it.
      logLine("self-driving: the claim of report \(id) failed: \(error)")
      kick()
      throw error
    }
    let claimed = (try? InboxReportDetail.parse(answer, appURL: s.appURL, projectId: s.projectId))?.holder
    guard let claimed, claimed.isSwitchboards else {
      guard let claimed else {
        kick()
        throw APIError("PostHog's answer to the claim names no holder, so sbd started no session")
      }
      // PostHog resumed a claim that another actor of the key's owner made, which isn't sbd's to release.
      try delete(record)
      return SelfDrivingStart(heldBy: heldBy(claimed, client, s))
    }
    record.claimId = claimed.claimId
    try service.queue.sync { try service.store.save(claim: record) }
    logLine("self-driving: claimed report \(id) as \(claimed.claimId ?? "")")
    service.waitAtGate("hold-selfdriving-session")
    let session: SessionSummary
    do {
      session = try service.newSession(
        NewSession(
          path: repo, branch: branch, name: SelfDriving.sessionName(for: detail.report), worktree: true,
          prompt: SelfDriving.sessionPrompt(detail, preset: preset), group: groupId, manualMode: true))
    } catch {
      record.state = .releasing
      try? service.queue.sync { try service.store.save(claim: record) }
      queue.sync { settle(id) }
      throw error
    }
    let started: SessionSummary
    do {
      started = try service.queue.sync {
        record.session = session.id
        record.state = .held
        try service.store.save(claim: record)
        let found = service.entries[session.id]?.facts.links ?? []
        try service.update(session.id) {
          $0.selfDrivingReport = SelfDrivingReportRef(reportId: id, url: detail.report.posthogURL)
          _ = try? $0.addLink(
            url: detail.report.posthogURL, title: "PostHog report", by: .you, found: found, now: nowMs())
        }
        return service.summary(session.id)
      }
    } catch {
      // A record that names no live session is released by the next settle.
      kick()
      throw error
    }
    poller.refreshLater()
    return SelfDrivingStart(started: started)
  }

  /// The holder as `heldBy` answers it. `isYou` compares the holder with the key's owner, and a failed read of the
  /// owner leaves it false.
  private func heldBy(_ holder: ReportClaim, _ client: PostHogClient, _ s: SelfDrivingSettings) -> ReportHolder {
    var isYou = false
    if let person = holder.personDistinctId,
      let rest = try? PostHogRESTClient(appURL: SelfDrivingPoller.httpURL(s.appURL, setting: "appURL"), key: client.key)
    {
      isYou = (try? rest.currentKey().userDistinctId) == person
    }
    return ReportHolder(
      name: holder.person ?? "Someone", since: holder.claimedAt, claimId: holder.claimId, isYou: isYou)
  }

  // MARK: Release

  /// `selfdriving-release`: releases the claim of the session and keeps the session. It attaches the session's PR
  /// first. A release that fails stays queued, and the error says so.
  func release(_ args: JSON) throws -> JSON {
    let (session, report) = try service.queue.sync {
      let session = try service.lookup(["session": args["session"] ?? .null])
      guard var record = try service.store.selfDrivingClaims().first(where: { $0.session == session }),
        record.state == .held
      else {
        throw APIError("\(service.mention(session)) holds no PostHog claim")
      }
      record.state = .releasing
      record.finalPR = service.entries[session]?.facts.pr?.url
      try service.store.save(claim: record)
      return (session, record.reportId)
    }
    let failure = queue.sync { () -> String? in
      retries[report] = nil
      settle(report)
      return failures[report]
    }
    let left = try service.queue.sync { try service.store.selfDrivingClaims().contains { $0.reportId == report } }
    if left {
      throw APIError("PostHog didn't release the claim yet, and sbd tries again later: \(failure ?? "")")
    }
    return ["released": .string(report), "session": .string(session)]
  }

  /// Marks the claim of a session that is going away for release, with the session's PR to attach first. It runs on
  /// the state queue.
  func releaseRemoved(_ session: String, pr: String?) {
    var marked = false
    logFailure("can't mark the PostHog claim of \(session) for release") {
      guard var record = try service.store.selfDrivingClaims().first(where: { $0.session == session }),
        record.state != .releasing
      else { return }
      record.state = .releasing
      record.finalPR = pr
      try service.store.save(claim: record)
      marked = true
    }
    if marked { kick() }
  }

  /// How many claims sbd still has to release: each `releasing` record, and each `claiming` record that no start
  /// holds. It runs on the state queue.
  func waiting() -> Int {
    let records = (try? service.store.selfDrivingClaims()) ?? []
    return records.filter {
      $0.state == .releasing || ($0.state == .claiming && !poller.holdsActionSlot($0.reportId))
    }.count
  }

  // MARK: Settling

  private enum Step {
    case none
    case reconcile(SelfDrivingClaim)
    case attach(SelfDrivingClaim, String)
    case release(SelfDrivingClaim)
  }

  /// Settles each record. It runs on `queue`.
  private func settleAll() {
    let reports = service.queue.sync { ((try? service.store.selfDrivingClaims()) ?? []).map(\.reportId) }
    for report in reports { settle(report) }
  }

  /// Moves the report's record one step toward its end. It runs on `queue`.
  private func settle(_ report: String) {
    let due = retries[report].map { nowMs() >= $0.at } ?? true
    switch nextStep(report, due: due) {
    case .none: break
    case .reconcile(let record): reconcile(record)
    case .attach(let record, let url): attach(record, url)
    case .release(let record): release(record)
    }
  }

  /// What the record needs next. One state-queue step reads the record, the report's action slot, and the
  /// sessions, so a start that ends meanwhile is never read half done.
  private func nextStep(_ report: String, due: Bool) -> Step {
    service.queue.sync {
      guard var record = try? service.store.selfDrivingClaims().first(where: { $0.reportId == report }) else {
        return .none
      }
      switch record.state {
      case .claiming:
        guard !poller.holdsActionSlot(report) else { return .none }
        return due ? .reconcile(record) : .none
      case .held:
        guard let session = record.session, let entry = service.entries[session] else {
          record.state = .releasing
          logFailure("can't save the claim of report \(report)") { try service.store.save(claim: record) }
          return due ? .release(record) : .none
        }
        guard let url = entry.facts.pr?.url, SelfDriving.isAttachablePR(url), !record.attachedPRs.contains(url) else {
          return .none
        }
        return .attach(record, url)
      case .releasing:
        return due ? .release(record) : .none
      }
    }
  }

  /// Settles a `claiming` record that no start holds. sbd may have sent the claim, so it reads the report and
  /// releases only an agent claim under sbd's client name, which must be the recorded claim when the record has one.
  /// Any other holder isn't sbd's, so the record goes without a release.
  private func reconcile(_ record: SelfDrivingClaim) {
    do {
      let client = try client(for: record)
      let s = poller.currentSettings
      let holder = try InboxReportDetail.parse(
        try client.report(id: record.reportId), appURL: s.appURL, projectId: record.projectId
      ).holder
      guard let holder, holder.isSwitchboards, record.claimId == nil || holder.claimId == record.claimId else {
        logLine("self-driving: report \(record.reportId) holds no claim of sbd's, so sbd dropped its record")
        try drop(record)
        return
      }
      var releasing = record
      releasing.claimId = holder.claimId
      releasing.state = .releasing
      guard try replace(record, with: releasing) else { return }
      release(releasing)
    } catch {
      failed(record, error)
    }
  }

  /// Attaches the PR of a held record's session. A failed attach waits for the next settle.
  private func attach(_ record: SelfDrivingClaim, _ url: String) {
    guard let claimId = record.claimId else { return }
    do {
      _ = try client(for: record).attach(id: record.reportId, claimId: claimId, prs: [url])
      logLine("self-driving: attached \(url) to the claim of report \(record.reportId)")
      try modify(record.reportId) { $0.attachedPRs.append(url) }
    } catch let error as SelfDrivingError where error.isClaimGone {
      gone(record)
    } catch {
      logLine("self-driving: the attach of \(url) to report \(record.reportId) failed: \(error)")
    }
  }

  /// Attaches the record's final PR when sbd hasn't, then releases the claim. A success, or PostHog's answer that
  /// the claim is gone, deletes the record. Any other failure keeps it for a later settle.
  private func release(_ record: SelfDrivingClaim) {
    guard let claimId = record.claimId else {
      logFailure("can't drop the claim of report \(record.reportId)") { try drop(record) }
      return
    }
    do {
      let client = try client(for: record)
      if let pr = record.finalPR, SelfDriving.isAttachablePR(pr), !record.attachedPRs.contains(pr) {
        _ = try client.attach(id: record.reportId, claimId: claimId, prs: [pr])
        logLine("self-driving: attached \(pr) to the claim of report \(record.reportId)")
        try modify(record.reportId) { $0.attachedPRs.append(pr) }
      }
      _ = try client.release(id: record.reportId, claimId: claimId)
      logLine("self-driving: released the claim of report \(record.reportId)")
      try drop(record)
    } catch let error as SelfDrivingError where error.isClaimGone {
      gone(record)
    } catch {
      failed(record, error)
    }
  }

  private func gone(_ record: SelfDrivingClaim) {
    logLine("self-driving: PostHog says the claim of report \(record.reportId) is no longer active")
    logFailure("can't drop the claim of report \(record.reportId)") { try drop(record) }
  }

  /// Waits before the record's next call: 30 s after the first failure, doubling to at most 30 minutes.
  private func failed(_ record: SelfDrivingClaim, _ error: Error) {
    let wait = retries[record.reportId].map { min($0.wait * 2, Self.longestWaitMs) } ?? Self.firstWaitMs
    retries[record.reportId] = (nowMs() + wait, wait)
    failures[record.reportId] = "\(error)"
    logLine("self-driving: the claim of report \(record.reportId) waits \(wait / 1000) s to be settled: \(error)")
  }

  /// A client for the record's endpoint and project, with the key that the current settings read.
  private func client(for record: SelfDrivingClaim) throws -> PostHogClient {
    try SelfDrivingPoller.client(
      url: record.url, projectId: record.projectId, security: poller.currentSettings.security)
  }

  // MARK: Records

  /// Deletes the report's record. On `queue`, `drop` also forgets the report's failures.
  private func delete(_ record: SelfDrivingClaim) throws {
    try service.queue.sync { try service.store.deleteClaim(report: record.reportId) }
  }

  /// Deletes the report's record and forgets its failures. It runs on `queue`.
  private func drop(_ record: SelfDrivingClaim) throws {
    try delete(record)
    retries[record.reportId] = nil
    failures[record.reportId] = nil
  }

  /// Saves `new` when the stored record is still `old`, and returns whether it did.
  private func replace(_ old: SelfDrivingClaim, with new: SelfDrivingClaim) throws -> Bool {
    try service.queue.sync {
      guard try service.store.selfDrivingClaims().first(where: { $0.reportId == old.reportId }) == old else {
        return false
      }
      try service.store.save(claim: new)
      return true
    }
  }

  /// Changes the report's stored record, when there is one.
  private func modify(_ report: String, _ change: (inout SelfDrivingClaim) -> Void) throws {
    try service.queue.sync {
      guard var record = try service.store.selfDrivingClaims().first(where: { $0.reportId == report }) else { return }
      change(&record)
      try service.store.save(claim: record)
    }
  }
}
