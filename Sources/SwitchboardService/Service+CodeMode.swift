import Foundation
import SwitchboardCore

/// A resume that claude refuses because the conversation started in Code Mode and Code Mode is off now.
extension Service {
  /// sbd reads the dead pane of a launch this recent only, so an upgrade doesn't resume sessions that died long ago.
  static let codeModeRefusalWindowMs: Int64 = 5 * 60_000

  /// Reads the dead Claude pane of each resume whose claude exited before SessionStart, once per launch, and records
  /// the Code Mode refusal that it finds. It captures the panes off the state queue.
  func noteCodeModeRefusals() {
    let now = nowMs()
    let due: [(id: String, pane: String, launch: Int64, site: any SessionSite)] = queue.sync {
      entries.keys.sorted().compactMap { id in
        guard let e = entries[id], let launch = e.facts.lastLaunch, e.facts.lastResumeTrigger != nil,
          !e.facts.startedSinceLaunch, now - launch < Service.codeModeRefusalWindowMs,
          e.codeModeChecked != launch, e.facts.codeModeRefusedLaunch != launch, Pause.blocker(e.session) == nil,
          claudeState(id) == .stopped, let site = try? site(of: id)
        else { return nil }
        return (id, paneName(id, .claude), launch, site)
      }
    }
    guard !due.isEmpty else { return }
    let screens = due.map { ($0, try? $0.site.deadScreen($0.pane)) }
    queue.sync {
      for case (let s, let screen?) in screens {
        guard let e = entries[s.id], e.facts.lastLaunch == s.launch, e.codeModeChecked != s.launch,
          e.facts.codeModeRefusedLaunch != s.launch, claudeState(s.id) == .stopped
        else { continue }
        entries[s.id]?.codeModeChecked = s.launch
        if let cause = CodeModeRefusal(screen: screen) { recordCodeModeRefusal(s.id, cause, launchedAt: s.launch) }
      }
    }
  }

  /// Puts the refused launch's prompt back at the front of the queue and records `code_mode_refused`. A launch that
  /// had Code Mode off makes later launches turn it on and resumes again. A launch that had it on already leaves the
  /// session in Needs you with the reason, because no setting of sbd's can turn Code Mode on there.
  func recordCodeModeRefusal(_ id: String, _ cause: CodeModeRefusal, launchedAt: Int64) {
    guard let e = entries[id] else { return }
    let retry = e.session.codeMode != true
    var data: [String: JSON] = [
      "cause": .string(cause.rawValue), "launch": .number(Double(launchedAt)), "retry": .bool(retry),
    ]
    data["prompt"] = requeueLaunchPrompt(id, e.facts.lastLaunchPrompt).map(JSON.string)
    if retry {
      do {
        try update(id) { $0.codeMode = true }
      } catch {
        logLine("\(id): can't turn Code Mode on for its resumes: \(error)")
        data["retry"] = false
      }
    }
    record(id, "code_mode_refused", .object(data))
    guard data["retry"]?.bool == true else { return }
    do {
      try launch(id, prompt: nil, trigger: e.facts.lastResumeTrigger ?? .pending)
    } catch {
      logLine("\(id): can't resume with Code Mode on: \(error)")
    }
  }
}
