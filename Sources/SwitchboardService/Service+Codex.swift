import Foundation
import SwitchboardCore

/// What sbd learns of a running Codex session without a hook: Codex's own approval dialog from the pane's title, a
/// launch whose hooks never ran, the thread that such a launch started, and that thread's replies.
extension Service {
  /// How long a prompt waits for its SessionStart before sbd records `hooks-missing`.
  static let hooksMissingMs: Int64 = 15_000

  /// The pane title's mark while Codex's own approval dialog shows, as in `[ . ] Action Required | <title>`.
  static let codexActionTitle = "] Action Required"

  /// The longest wait between two thread scans of one launch. The wait doubles after each scan, from one second.
  static let codexScanMaxGapMs: Int64 = 16_000

  /// The newest activity that a hookless Codex session's rollout shows is recorded only once it is this much
  /// newer than the session's own, or half the idle stop time when that is shorter, so a running turn records no
  /// event per tick. A new reply is recorded at once.
  var codexActivityGapMs: Int64 { min(60_000, Int64(config.idleStopSeconds) * 500) }

  /// Runs on each tick, on the state queue, for each local Codex session whose codex runs.
  func superviseCodexSessions(now: Int64) {
    for id in entries.keys.sorted() {
      guard let e = entries[id], e.session.agent == .codex, e.session.host == nil, case .running = claudeState(id)
      else { continue }
      noteCodexDialog(id)
      if !e.facts.hooksMissing, !e.facts.startedSinceLaunch,
        let since = e.facts.promptOnItsWaySince, now - since >= Self.hooksMissingMs
      {
        record(
          id, "hooks-missing",
          [
            "reason":
              "codex took a prompt and ran none of Switchboard's hooks, so sbd follows its thread from the rollout"
          ])
      }
    }
  }

  /// One tick's reads of a hookless Codex session's rollouts.
  private struct CodexRead {
    var id: String
    var session: Session
    /// The rollout that the session's last SessionStart or `thread-adopted` named.
    var named: String?
    var follow: CodexFollow
    var scan: Bool
    var now: Int64
    var threads: [CodexRollout.Meta]?
  }

  /// Follows the rollouts of each local Codex session whose codex runs none of sbd's hooks: scans for the thread
  /// of a session that has none, and reads the tail of the thread's rollout. It reads the files off the state
  /// queue. The scan waits longer after each scan, and it reads no rollout twice in one launch. The tail read
  /// reads only what the rollout gained.
  func followCodexRollouts() {
    let due: [CodexRead] = queue.sync {
      let now = nowMs()
      return entries.keys.sorted().compactMap { id in
        guard let e = entries[id], e.session.agent == .codex, e.session.host == nil, e.facts.hooksMissing,
          let launch = e.facts.lastLaunch, case .running = claudeState(id)
        else { return nil }
        let follow = e.codexFollow.flatMap { $0.launch == launch ? $0 : nil } ?? CodexFollow(launch: launch)
        let thread = e.session.claudeSessionId
        let scan = thread.isEmpty && !e.facts.threadAmbiguous && now >= follow.nextScan
        guard scan || !thread.isEmpty else { return nil }
        return CodexRead(
          id: id, session: e.session, named: follow.rollout ?? e.facts.transcriptPath, follow: follow, scan: scan,
          now: now)
      }
    }
    guard !due.isEmpty else { return }
    let done = due.map(readRollouts)
    queue.sync {
      let now = nowMs()
      for r in done {
        guard let e = entries[r.id], e.facts.hooksMissing, e.facts.lastLaunch == r.follow.launch else { continue }
        var follow = r.follow
        if r.scan {
          follow.nextScan = now + follow.scanGap
          follow.scanGap = min(follow.scanGap * 2, Self.codexScanMaxGapMs)
        }
        entries[r.id]?.codexFollow = follow
        if let threads = r.threads, e.session.claudeSessionId.isEmpty, !e.facts.threadAmbiguous {
          adoptThread(r.id, from: threads)
        }
        if !r.session.claudeSessionId.isEmpty, e.session.claudeSessionId == r.session.claudeSessionId,
          let tail = follow.tail?.tail
        {
          applyTail(tail, to: r.id, offset: 0, quietMs: codexActivityGapMs)
        }
      }
    }
  }

  /// Does one session's reads. It reads no state of the queue.
  private func readRollouts(_ read: CodexRead) -> CodexRead {
    var r = read
    if r.scan, let home = r.session.claudeConfigDir {
      r.threads = CodexRollout.threads(
        home: home, since: r.follow.launch, now: r.now, on: mac.machine, cache: &r.follow.scanned)
    }
    if !r.session.claudeSessionId.isEmpty,
      let rollout = (try? transcriptFile(r.session, named: r.named, on: mac.machine)) as? CodexRollout
    {
      if rollout.path != r.follow.rollout { r.follow.tail = nil }
      r.follow.rollout = rollout.path
      r.follow.tail = rollout.follow(r.follow.tail) ?? r.follow.tail
    }
    return r
  }

  /// Records `action-required` when the pane's title starts or stops showing Codex's own approval dialog. While
  /// a card holds the request, Codex shows no dialog.
  private func noteCodexDialog(_ id: String) {
    guard let e = entries[id], let title = paneRow(id, .claude)?.title else { return }
    let shown = title.contains(Self.codexActionTitle)
    let marked = e.facts.openPermission?.tool == Attention.notificationPromptTool
    if shown, !marked, e.facts.openPermission == nil, e.facts.cards.isEmpty {
      record(id, "action-required", ["shown": true])
    } else if !shown, marked {
      record(id, "action-required", ["shown": false])
    }
  }

  /// Adopts the thread of a Codex session whose hooks never ran: the one rollout in the account's day folders since
  /// the launch whose thread the interactive CLI started in the session's folder, which no other session owns or
  /// could own. Another Codex session with no thread in the same folder and account, launched before the rollout
  /// started, could own it. More than one candidate, or a candidate that another session could own, records
  /// `thread-ambiguous` once per launch and adopts nothing.
  private func adoptThread(_ id: String, from threads: [CodexRollout.Meta]) {
    guard let e = entries[id], let home = e.session.claudeConfigDir else { return }
    let cwd = realFolder(e.session.cwd)
    let codex = entries.values.filter { $0.session.agent == .codex && $0.session.host == nil }
    let owned = Set(codex.map(\.session.claudeSessionId))
    let rivals = codex.filter {
      $0.session.id != id && $0.session.claudeSessionId.isEmpty && $0.session.claudeConfigDir == home
        && realFolder($0.session.cwd) == cwd
    }
    let candidates = threads.filter { $0.isTUI && $0.cwd == cwd && !owned.contains($0.id) }
    guard let first = candidates.first else { return }
    let contested = rivals.contains { rival in (rival.facts.lastLaunch ?? .max) <= first.started }
    guard candidates.count == 1, !contested else {
      record(
        id, "thread-ambiguous",
        [
          "reason": .string(
            "can't tell which Codex thread is this session's: \(candidates.count) started in \(cwd) since its launch, and \(rivals.count) other session(s) there have no thread"
          ),
          "threads": .array(candidates.map { .string($0.id) }),
        ])
      return
    }
    try? update(id) { $0.claudeSessionId = first.id }
    record(id, "thread-adopted", ["thread": .string(first.id), "transcript_path": .string(first.path)])
  }

  /// The folder with its links resolved, as Codex writes a rollout's `cwd`.
  private func realFolder(_ path: String) -> String { ((try? mac.realPath(path)) ?? nil) ?? path }
}

/// What sbd keeps in memory between ticks to follow the rollouts of one launch of a Codex session that runs none of
/// its hooks.
struct CodexFollow {
  var launch: Int64
  var scanned = CodexRollout.ScanCache()
  var nextScan: Int64 = 0
  var scanGap: Int64 = 1_000
  /// The thread's rollout, once a read found it.
  var rollout: String?
  var tail: CodexRollout.Followed?
}
