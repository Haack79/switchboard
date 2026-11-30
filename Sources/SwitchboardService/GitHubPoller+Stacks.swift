import Foundation
import SwitchboardCore

/// The stack of each session's PR, which only `sb get` and the app show. A walk reads, in rounds of aliased queries,
/// the PRs whose head is a stack PR's base and the PRs whose base is a stack PR's head.
extension GitHubPoller {
  /// A PR's stack as one walk read it.
  struct CachedStack {
    /// The PR's head and base when the walk read it.
    var head: String
    var base: String
    /// When the walk read it, in ms.
    var read: Int64
    /// nil when no other PR builds on the PR or under it.
    var stack: PRStack?
  }

  /// The stack of the PR with node id `prId` as the last walk read it. It takes the stacks' lock, not `queue`.
  func stack(of prId: String) -> PRStack? { stacks.withLock { $0[prId]?.stack } }

  /// Walks the stack of each session PR that is open, or that merged or closed within the last day, when the poller
  /// has no stack for it, its head or base changed, or `stackRefreshMs` passed. With `all`, it walks each of them. The walks share each read of one
  /// poll. A walk whose read failed keeps the PR's last stack, so the next poll walks it again. Returns the first
  /// failure.
  func readStacks(_ sessions: [Watched], all: Bool, now: Int64, stats: inout Stats) -> String? {
    var shown: [String: PullRequest] = [:]
    for s in sessions {
      guard let pr = currentPR(s), pr.defaultBranch != nil else { continue }
      if pr.state == .open || pr.endedAt.map({ now - $0 < Attention.dayMs }) == true { shown[pr.id] = pr }
    }
    let cached = stacks.withLock { [shown] cache in
      cache = cache.filter { shown[$0.key] != nil }
      return cache
    }
    var walks = shown.values.compactMap { pr -> StackWalk? in
      if all { return StackWalk(pr, trigger: .poll) }
      guard let last = cached[pr.id], last.head == pr.head, last.base == pr.base else {
        return StackWalk(pr, trigger: .first)
      }
      return GitHub.elapsed(since: last.read, stackRefreshMs, now: now) ? StackWalk(pr, trigger: .idle) : nil
    }
    var answers: [StackRead: [PRStack.Node]] = [:]
    var asked: Set<StackRead> = []
    var failure: String?
    var stopped = false
    while !walks.isEmpty && !stopped {
      let wanted = Set(walks.flatMap(\.pending)).subtracting(asked)
      asked.formUnion(wanted)
      for chunk in GitHub.chunks(Array(wanted), size: GitHub.lightChunkSize) {
        let before = stats
        defer {
          let served = walks.filter { !Set($0.pending).isDisjoint(with: chunk) }.map {
            GitHubUsage.Read(trigger: $0.trigger, owner: GitHub.ownerAndName($0.pr.repo).owner.lowercased())
          }
          client.share(
            requests: stats.requests - before.requests, points: stats.points - before.points, among: served,
            countsReads: false)
        }
        do {
          let (query, variables) = GitHub.stackQuery(chunk)
          let response = try client.request(query, variables, stats: &stats)
          let found = GitHub.parseStack(response, chunk)
          if found.count < chunk.count {
            failure = failure ?? "GitHub failed to read a stack: \(GitHub.message(response))"
          }
          answers.merge(found) { $1 }
        } catch {
          failure = "stacks: \(error)"
          stopped = true
          break
        }
      }
      var next: [StackWalk] = []
      for var walk in walks where walk.pending.allSatisfy({ answers[$0] != nil }) {
        walk.advance(answers)
        guard walk.pending.isEmpty else {
          next.append(walk)
          continue
        }
        let id = walk.pr.id
        let read = CachedStack(
          head: walk.pr.head, base: walk.pr.base, read: now,
          stack: PRStack.build(current: walk.current, nodes: walk.nodes, defaultBranch: walk.defaultBranch))
        stacks.withLock { $0[id] = read }
      }
      walks = next
    }
    return failure
  }
}

/// One PR's walk through its stack in one poll. The first round reads the PR's own head branch, for the PR's head
/// owner, which a status read doesn't give. It also reads the first step each way.
private struct StackWalk {
  let pr: PullRequest
  /// Why the poll walks the PR's stack, for `GitHubUsage`.
  let trigger: ReadTrigger
  let defaultBranch: String
  /// The PR as the read of its own head branch shows it. Until then, or when that read misses it, the PR without a
  /// head owner, which `PRStack.build` never takes as a parent.
  var current: PRStack.Node
  /// Every PR that the walk read.
  var nodes: [PRStack.Node] = []
  /// The highest PR that the walk reached.
  var top: PRStack.Node
  var visited: Set<Int>
  var above = 0
  var below = 0
  var own: StackRead?
  var up: StackRead?
  var down: [StackRead]

  /// The reads that the walk waits on.
  var pending: [StackRead] { [own, up].compactMap { $0 } + down }

  init(_ pr: PullRequest, trigger: ReadTrigger) {
    self.pr = pr
    self.trigger = trigger
    defaultBranch = pr.defaultBranch ?? ""
    current = PRStack.Node(
      repo: pr.repo, number: pr.number, title: pr.title, url: pr.url, state: pr.state, draft: pr.draft, head: pr.head,
      base: pr.base, headOwner: nil, createdAt: pr.createdAt ?? "")
    top = current
    visited = [pr.number]
    own = .up(repo: pr.repo, branch: pr.head)
    up = pr.base == defaultBranch ? nil : .up(repo: pr.repo, branch: pr.base)
    down = pr.head == defaultBranch ? [] : [.down(repo: pr.repo, branch: pr.head)]
  }

  /// Takes the answers to `pending`, which must all be in `answers`, and sets the next reads. The walk goes up
  /// through each parent that `PRStack.parent` picks, and down breadth first through every child from the base
  /// repo, until it holds `PRStack.limit` PRs that way.
  mutating func advance(_ answers: [StackRead: [PRStack.Node]]) {
    if let own {
      let found = answers[own] ?? []
      nodes += found
      if let node = found.first(where: { $0.number == pr.number }) { current = node }
      self.own = nil
    }
    if let up {
      nodes += answers[up] ?? []
      self.up = nil
      if let parent = PRStack.parent(of: top, in: nodes, defaultBranch: defaultBranch),
        visited.insert(parent.number).inserted
      {
        above += 1
        top = parent
        if above < PRStack.limit && parent.base != defaultBranch {
          self.up = .up(repo: pr.repo, branch: parent.base)
        }
      }
    }
    var next: Set<StackRead> = []
    for read in down {
      let children = answers[read] ?? []
      nodes += children
      below += children.count
      for child in children
      where child.fromBaseRepo && child.head != defaultBranch && visited.insert(child.number).inserted {
        next.insert(.down(repo: pr.repo, branch: child.head))
      }
    }
    down = below < PRStack.limit ? Array(next) : []
  }
}
