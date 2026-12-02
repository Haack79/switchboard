import Foundation
import SwitchboardCore

/// `sb audit` prints each session whose state, Inbox item, last reply, and Board line disagree. `--fresh` first
/// reads every PR from GitHub and compares each session's transcript with the reply that sbd recorded.
func audit(_ a: Args) {
  let fresh = a.switches.contains("--fresh")
  if fresh {
    let polled = try? client.call("poll", ["all": true], timeout: 300)
    if let polled {
      if let error = polled["error"]?.string { warn("sb poll --all failed, so the PR reads may be old: \(error)") }
    } else {
      warn("sb poll --all got no answer, so the PR reads may be old")
    }
  }
  let sessions = decode(call("ls"), as: [SessionSummary].self)
  let found = sessions.compactMap { s -> (SessionSummary, [InboxAudit.Finding])? in
    var findings = InboxAudit.check(s)
    if fresh, InboxAudit.comparesTranscript(s), let reply = transcriptReply(s),
      let finding = InboxAudit.transcriptFinding(s, transcriptReply: reply)
    {
      findings.append(finding)
    }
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

/// The last reply in the session's transcript, or nil when sbd can't read the transcript.
private func transcriptReply(_ s: SessionSummary) -> String? {
  guard let answer = try? client.call("reply", ["session": .string(s.id)], timeout: 60),
    answer["source"]?.string == "transcript"
  else { return nil }
  return answer["reply"]?.string
}
