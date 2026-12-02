import Foundation
import SwitchboardCore

/// `sb audit` prints each session whose state, Inbox item, last reply, and Board line disagree. `--fresh` first
/// reads every PR from GitHub and compares each session's transcript with the reply that sbd recorded.
func audit(_ a: Args) {
  let fresh = a.switches.contains("--fresh")
  if fresh {
    let polled = try? client.call("poll", ["all": true], timeout: 300)
    if let error = polled == nil ? "sbd gave no answer" : polled?["error"]?.string {
      warn("sb poll --all failed, so the PR reads may be old: \(error)")
    }
  }
  let sessions = decode(call("ls"), as: [SessionSummary].self)
  var unread: [String] = []
  let found = sessions.compactMap { s -> (SessionSummary, [InboxAudit.Finding])? in
    var findings = InboxAudit.check(s)
    if fresh, InboxAudit.comparesTranscript(s) {
      switch transcriptReply(s) {
      case .reply(let reply):
        if let finding = InboxAudit.transcriptFinding(s, transcriptReply: reply) { findings.append(finding) }
      case .unread: unread.append(s.name)
      case .turnRunning: break
      }
    }
    return findings.isEmpty ? nil : (s, findings)
  }
  if !unread.isEmpty {
    warn(
      "sb audit --fresh couldn't read the transcript of \(unread.joined(separator: ", ")), so it didn't compare their replies"
    )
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

private enum TranscriptRead {
  case reply(String)
  /// sbd can't read the session's transcript.
  case unread
  /// A turn is running, so the transcript holds text that no Stop recorded yet.
  case turnRunning
}

/// The last reply in the session's transcript.
private func transcriptReply(_ s: SessionSummary) -> TranscriptRead {
  guard let answer = try? client.call("reply", ["session": .string(s.id)], timeout: 60) else {
    // sbd answers with an error when neither the transcript nor the Stop hook has a reply, and then they agree.
    return s.lastReply == nil ? .reply("") : .unread
  }
  if answer["turnRunning"]?.bool == true { return .turnRunning }
  guard answer["source"]?.string == "transcript", let reply = answer["reply"]?.string else { return .unread }
  return .reply(reply)
}
