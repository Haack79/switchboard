import Foundation
import SwitchboardCore

extension Service {
  /// How often sbd runs `InboxAudit` over every session.
  static let auditEveryMs: Int64 = 60_000

  /// Runs the audit when `auditEveryMs` passed since the last one. The first tick only starts the count, so the
  /// first audit reads PRs that the poller read since sbd started.
  func auditIfDue(now: Int64) {
    guard !loading else { return }
    guard let last = audited else {
      audited = now
      return
    }
    guard now - last >= Self.auditEveryMs else { return }
    audited = now
    // `summary` takes about 190 KB of stack in a debug build, and the tick's thread has 512 KB. A state-queue
    // thread runs the block with nothing else on its stack.
    queue.async { [self] in runAudit(summaries(), now: now) }
  }

  /// Logs each finding in `sessions` that the last audit didn't log, with the session's summary saved as JSON under
  /// `Home.audit`. A finding that goes away and comes back is logged again.
  func runAudit(_ sessions: [SessionSummary], now: Int64) {
    var found: Set<String> = []
    for s in sessions where s.state != .notStarted {
      for finding in InboxAudit.check(s) {
        let key = "\(s.id) \(finding.check.rawValue)"
        found.insert(key)
        guard !auditLogged.contains(key) else { continue }
        let saved = saveAudit(s, finding, now: now)
        logLine(
          "audit: \(s.name) (\(s.id)): \(finding.check.rawValue): \(finding.text)\(saved.map { "; \($0)" } ?? "")")
      }
    }
    auditLogged = found
  }

  /// Saves the finding and the summary it came from. Returns the file's path, or nil when the write failed.
  private func saveAudit(_ s: SessionSummary, _ finding: InboxAudit.Finding, now: Int64) -> String? {
    let path = "\(home.audit)/\(s.id)-\(finding.check.rawValue)-\(now).json"
    do {
      let json: JSON = ["finding": try JSON(encoding: finding), "summary": try JSON(encoding: s)]
      try FileManager.default.createDirectory(atPath: home.audit, withIntermediateDirectories: true)
      try Data(json.text.utf8).write(to: URL(fileURLWithPath: path))
      return path
    } catch {
      logLine("can't save the audit of \(s.id): \(error)")
      return nil
    }
  }
}
