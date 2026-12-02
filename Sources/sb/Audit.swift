import Foundation
import SwitchboardCore

/// `sb audit` prints each session whose state, Inbox item, last reply, and Board line disagree.
func audit(_ a: Args) {
  let sessions = decode(call("ls"), as: [SessionSummary].self)
  let found = sessions.compactMap { s -> (SessionSummary, [InboxAudit.Finding])? in
    let findings = InboxAudit.check(s)
    return findings.isEmpty ? nil : (s, findings)
  }
  if a.json {
    let rows = found.map { s, findings -> JSON in
      [
        "id": .string(s.id), "name": .string(s.name), "url": s.url.map(JSON.string) ?? .null,
        "findings": (try? JSON(encoding: findings)) ?? [],
      ]
    }
    return printJSON(.array(rows))
  }
  if found.isEmpty { return print("No findings in \(sessions.count) session\(sessions.count == 1 ? "" : "s").") }
  for (s, findings) in found {
    for finding in findings { print("\(s.name) (\(s.id)): \(finding.check.rawValue): \(finding.text)") }
  }
}
