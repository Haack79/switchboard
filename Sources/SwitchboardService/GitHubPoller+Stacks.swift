import Foundation
import SwitchboardCore

/// The stack of each session's PR, which only `sb get` and the app show. A walk reads, in rounds of aliased queries,
/// the PRs whose head is a stack PR's base or head and the PRs whose base is a stack PR's head.
extension GitHubPoller {
  /// The most reads of PRs' children that one walk sends. A read of a closed PR's children counts toward it. A long
  /// chain of closed PRs therefore still ends the walk.
  static let stackDownReadLimit = 3 * PRStack.limit

  /// A PR's stack as one walk read it.
  struct CachedStack {
    /// The PR's head, base, and head owner when the walk read it.
    var head: String
    var base: String
    var headOwner: String?
    /// When the walk read it, in ms.
    var read: Int64
    /// nil when no other PR builds on the PR or under it.
    var stack: PRStack?
  }

  /// The stack of the PR with node id `prId` as the last walk read it. It takes the stacks' lock, not `queue`.
  func stack(of prId: String) -> PRStack? { stacks.withLock { $0[prId]?.stack } }

  /// Walks the stack of each session's GitHub PR that is open, or that merged or closed within the last day, when
  /// the poller has no stack for it, its head, base, or head owner changed, or `stackRefreshMs` passed. With `all`,
  /// it walks each of them. The walks share each read of one poll. A walk whose read failed keeps the PR's last
  /// stack, so the next poll walks it again. A merge request has no stack, because the walk reads GitHub. Returns
  /// the first failure.
  func readStacks(_ sessions: [Watched], all: Bool, now: Int64, stats: inout Stats) -> String? {
    var shown: [String: (pr: PullRequest, defaultBranch: String)] = [:]
    for s in sessions {
      guard let pr = currentPR(s), !GitLab.isMR(pr.id), let defaultBranch = pr.defaultBranch else { continue }
      if pr.state == .open || pr.endedAt.map({ now - $0 < Attention.dayMs }) == true {
        shown[pr.id] = (pr, defaultBranch)
      }
    }
    let cached = stacks.withLock { [shown] cache in
      cache = cache.filter { shown[$0.key] != nil }
      return cache
    }
    // Walks and reads go in a fixed order. Every sbd process then sends the same query for the same sessions.
    var walks = shown.values.sorted { $0.pr.id < $1.pr.id }.compactMap { entry -> StackWalk? in
      let pr = entry.pr
      let walk = { (trigger: ReadTrigger) in StackWalk(pr, defaultBranch: entry.defaultBranch, trigger: trigger) }
      if all { return walk(.poll) }
      guard let last = cached[pr.id], last.head == pr.head, last.base == pr.base, last.headOwner == pr.headOwner else {
        return walk(.first)
      }
      return GitHub.elapsed(since: last.read, stackRefreshMs, now: now) ? walk(.idle) : nil
    }
    var answers: [StackRead: [PRStack.Node]] = [:]
    var asked: Set<StackRead> = []
    var failure: String?
    rounds: while !walks.isEmpty {
      let wanted = walks.flatMap(\.pending).filter { asked.insert($0).inserted }
      for chunk in GitHub.chunks(wanted, size: GitHub.lightChunkSize) {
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
          failure = failure ?? "stacks: \(error)"
          break rounds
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
          head: walk.pr.head, base: walk.pr.base, headOwner: walk.pr.headOwner, read: now,
          stack: PRStack.build(current: walk.current, nodes: walk.nodes, defaultBranch: walk.defaultBranch))
        stacks.withLock { $0[id] = read }
      }
      walks = next
    }
    return failure
  }
}

/// One PR's walk through its stack in one poll. The first round reads the first step each way.
private struct StackWalk {
  let pr: PullRequest
  /// Why the poll walks the PR's stack, for `GitHubUsage`.
  let trigger: ReadTrigger
  let defaultBranch: String
  /// The PR as its status read shows it.
  let current: PRStack.Node
  /// Every PR that the walk read.
  var nodes: [PRStack.Node] = []
  /// The highest PR that the walk reached.
  var top: PRStack.Node
  var visited: Set<Int>
  var above = 0
  /// The number of PRs below the current PR that are not closed.
  var below = 0
  var downReads = 0
  var up: StackRead?
  /// The PRs whose children the walk reads next.
  var down: [PRStack.Node]

  /// The reads that the walk waits on. Each read of a PR's children goes in the same round as a read of the PRs that
  /// head the PR's head branch. `PRStack.parent` may pick one of those as the children's parent.
  var pending: [StackRead] {
    [up].compactMap { $0 }
      + down.flatMap { [StackRead.down(repo: pr.repo, branch: $0.head), .up(repo: pr.repo, branch: $0.head)] }
  }

  init(_ pr: PullRequest, defaultBranch: String, trigger: ReadTrigger) {
    self.pr = pr
    self.trigger = trigger
    self.defaultBranch = defaultBranch
    current = PRStack.Node(
      repo: pr.repo, number: pr.number, title: pr.title, url: pr.url, state: pr.state, draft: pr.draft, head: pr.head,
      base: pr.base, headOwner: pr.headOwner, createdAt: pr.createdAt ?? "",
      endedAt: pr.state.endedAt(mergedAt: pr.mergedAt, closedAt: pr.closedAt))
    top = current
    visited = [pr.number]
    up = pr.base == defaultBranch ? nil : .up(repo: pr.repo, branch: pr.base)
    // A fork PR's head is a branch of the fork, so no PR in the base repo builds on it.
    down = pr.head == defaultBranch || !current.fromBaseRepo ? [] : [current]
    downReads = down.count
  }

  /// Takes the answers to `pending`, which must all be in `answers`, and sets the next reads. The walk goes up
  /// through each parent that `PRStack.parent` picks. It goes down breadth first through each child from the base
  /// repo whose parent `PRStack.parent` picks is the PR above it. It stops going down once it holds `PRStack.limit`
  /// PRs below that are not closed, or once it has sent `stackDownReadLimit` reads of children.
  mutating func advance(_ answers: [StackRead: [PRStack.Node]]) {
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
    let reads = down.map { (parent: $0, children: answers[.down(repo: pr.repo, branch: $0.head)] ?? []) }
    nodes += down.flatMap { answers[.up(repo: pr.repo, branch: $0.head)] ?? [] } + reads.flatMap(\.children)
    // The status read gives the current PR's state, which may be newer than the state that a stack read gave.
    let pool = nodes.filter { $0.number != current.number } + [current]
    var next: [PRStack.Node] = []
    for (parent, children) in reads {
      for child in children
      where PRStack.parent(of: child, in: pool, defaultBranch: defaultBranch)?.number == parent.number
        && visited.insert(child.number).inserted
      {
        // `PRStack.build` drops a closed PR unless an open or merged PR builds on it.
        // A closed PR therefore does not count toward `PRStack.limit`.
        if child.state != .closed { below += 1 }
        if child.fromBaseRepo && child.head != defaultBranch { next.append(child) }
      }
    }
    down = below < PRStack.limit ? Array(next.prefix(GitHubPoller.stackDownReadLimit - downReads)) : []
    downReads += down.count
  }
}
