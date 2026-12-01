import Foundation
import SwitchboardCore

/// sbd's cache of PostHog self-driving inbox reports. One list read runs at a time, on `queue`. A run of a report
/// runs on the caller's thread, so a refresh never waits for it. `lock` guards every field, so any thread may read
/// the cache. The cache lives only in memory.
final class SelfDrivingPoller: @unchecked Sendable {
  let queue = DispatchQueue(label: "sbd.selfdriving")
  private let lock = NSLock()
  private var settings: SelfDrivingSettings
  private var reports: [InboxReport] = []
  private var polledAt: Int64?
  private var reading = false
  private var error: SelfDrivingError?
  /// The lowercased ids of the reports whose run is in flight.
  private var runs: Set<String> = []
  private var timer: DispatchSourceTimer?

  init(settings: SelfDrivingSettings) {
    self.settings = settings
  }

  /// Reads the list now, and again every `pollSeconds`, while the view is shown.
  func start() {
    let seconds = lock.withLock { settings.pollSeconds }
    guard seconds > 0 else { return }
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now(), repeating: seconds)
    t.setEventHandler { [self] in read() }
    t.resume()
    timer = t
  }

  /// Replaces the settings that `selfdriving-settings` saved.
  func update(_ settings: SelfDrivingSettings) {
    lock.withLock { self.settings = settings }
  }

  func list() -> SelfDrivingList {
    lock.withLock {
      SelfDrivingList(settings: settings, reports: reports, polledAt: polledAt, reading: reading, error: error)
    }
  }

  /// Reads the list when the last good read is older than `age` ms, after a read that runs now ends. The caller
  /// must not be on `queue` or the service's state queue.
  func refresh(olderThan age: Int64) -> SelfDrivingList {
    queue.sync {
      if GitHub.elapsed(since: lock.withLock({ polledAt }), age, now: nowMs()) { read() }
    }
    return list()
  }

  /// Starts a read without waiting for it.
  func refreshLater() {
    queue.async { [self] in read() }
  }

  /// The report's detail, read from PostHog.
  func report(id: String) throws -> InboxReportDetail {
    try Self.requireReportId(id)
    let s = try shownSettings()
    let client = try Self.client(s, key: try PostHogKey.read(security: s.security))
    return try Self.detail(client, id: id, s)
  }

  /// Starts PostHog's cloud agent on the report. It refuses a second run of the report while one is in flight, and
  /// a report that a fresh read-only retrieve doesn't show as `unclaimed`. A failed run is never retried.
  func run(id: String) throws -> SelfDrivingRun {
    try Self.requireReportId(id)
    let s = try shownSettings()
    let slot = id.lowercased()
    guard lock.withLock({ runs.insert(slot).inserted }) else {
      throw APIError("a run of this report is already starting")
    }
    defer { lock.withLock { _ = runs.remove(slot) } }
    let client = try Self.client(s, key: try PostHogKey.read(security: s.security))
    let state = try Self.detail(client, id: id, s).workState
    guard state == "unclaimed" else {
      throw SelfDrivingError(
        code: .other, message: "PostHog says the report is \(state ?? "in no known state"), so sbd didn't start a run")
    }
    let run: SelfDrivingRun
    do {
      run = try client.run(id: id)
    } catch let error as SelfDrivingError {
      logLine("self-driving: the run of report \(id) failed (\(error.code.rawValue)): \(error.message)")
      throw error
    }
    logLine("self-driving: started a run of report \(id)")
    refreshLater()
    return run
  }

  private func shownSettings() throws -> SelfDrivingSettings {
    let s = lock.withLock { settings }
    guard s.shown else {
      throw APIError(
        "Self-driving is off. Turn it on with sb self-driving settings --enable --project <id> --reviewer <team UUID>")
    }
    return s
  }

  /// Reads the list on `queue`. A failed read keeps the last reports and sets `error`.
  private func read() {
    let s = lock.withLock { settings }
    guard s.shown else { return }
    lock.withLock { reading = true }
    do {
      let client = try Self.client(s, key: try PostHogKey.read(security: s.security))
      let fresh = try Self.parsed {
        try InboxReport.list(from: try client.list(reviewers: s.reviewers), appURL: s.appURL, projectId: s.projectId)
      }
      lock.withLock {
        reports = SelfDriving.sorted(fresh)
        polledAt = nowMs()
        error = nil
        reading = false
      }
    } catch {
      let failure = Self.classified(error)
      lock.withLock {
        self.error = failure
        reading = false
      }
      logLine("self-driving: the list read failed (\(failure.code.rawValue)): \(failure.message)")
    }
  }

  private static func detail(_ client: PostHogClient, id: String, _ s: SelfDrivingSettings) throws -> InboxReportDetail
  {
    try parsed { try InboxReportDetail.parse(try client.report(id: id), appURL: s.appURL, projectId: s.projectId) }
  }

  private static func requireReportId(_ id: String) throws {
    guard SelfDriving.isReportId(id) else { throw APIError("a report id is 1 to 64 hex digits and hyphens") }
  }

  private static func client(_ s: SelfDrivingSettings, key: String) throws -> PostHogClient {
    guard let url = URL(string: s.url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
      throw SelfDrivingError(code: .other, message: "selfDriving.url \(s.url) is not an http or https URL")
    }
    return PostHogClient(url: url, projectId: s.projectId, key: { key })
  }

  /// Runs a parse of PostHog's answer. A parse that fails throws an `other` error.
  private static func parsed<T>(_ body: () throws -> T) throws -> T {
    do {
      return try body()
    } catch let error as SelfDrivingError {
      throw error
    } catch {
      throw SelfDrivingError(code: .other, message: "\(error)")
    }
  }

  private static func classified(_ error: Error) -> SelfDrivingError {
    error as? SelfDrivingError ?? SelfDrivingError(code: .other, message: "\(error)")
  }
}
