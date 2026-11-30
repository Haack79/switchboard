import Foundation

/// The stack of PRs that a PR belongs to: the PRs it builds on, the PR, and
/// the PRs that build on it. Only `sb get` and the app show it. Attention,
/// the Board column, and the merge blocker never read it.
public struct PRStack: Codable, Equatable, Sendable {
  /// One PR of the stack.
  public struct Entry: Codable, Equatable, Sendable {
    /// owner/name.
    public var repo: String
    public var number: Int
    public var title: String
    public var url: String
    public var state: PRState
    public var draft: Bool
    /// The indent of the row. A PR's first child keeps the PR's depth, and
    /// each later child is one deeper.
    public var depth: Int
    /// The other session whose PR this is. The builder leaves it nil.
    public var session: String?

    /// Takes the state, draft flag, and title of `pr`, which sbd may have read more recently than the walk.
    public mutating func refresh(from pr: PullRequest) {
      state = pr.state
      draft = pr.draft
      title = pr.title
    }

    /// The PR's state in one word: draft for an open draft, else open, merged, or closed.
    public var stateName: String { state == .open && draft ? "draft" : state.rawValue.lowercased() }

    init(_ node: Node, depth: Int) {
      repo = node.repo
      number = node.number
      title = node.title
      url = node.url
      state = node.state
      draft = node.draft
      self.depth = depth
      session = nil
    }
  }

  /// One PR as the stack walk reads it from GitHub.
  public struct Node: Equatable, Sendable {
    /// owner/name of the repo that the PR merges into.
    public var repo: String
    public var number: Int
    public var title: String
    public var url: String
    public var state: PRState
    public var draft: Bool
    public var head: String
    public var base: String
    /// The login that owns the head branch's repo. nil when GitHub gives none,
    /// as for a deleted fork.
    public var headOwner: String?
    /// When the PR was opened, as GitHub sends it.
    public var createdAt: String
    /// When the PR merged or closed, as GitHub sends it. nil for an open PR.
    public var endedAt: String?

    public init(
      repo: String, number: Int, title: String, url: String, state: PRState, draft: Bool, head: String, base: String,
      headOwner: String?, createdAt: String, endedAt: String?
    ) {
      self.repo = repo
      self.number = number
      self.title = title
      self.url = url
      self.state = state
      self.draft = draft
      self.head = head
      self.base = base
      self.headOwner = headOwner
      self.createdAt = createdAt
      self.endedAt = endedAt
    }

    /// The time that a PR in `state` ended: `mergedAt` for a merged PR, `closedAt` for a closed one, nil for an
    /// open one.
    public static func endedAt(_ state: PRState, mergedAt: String?, closedAt: String?) -> String? {
      switch state {
      case .open: nil
      case .merged: mergedAt
      case .closed: closedAt
      }
    }

    /// Whether the head branch lives in the repo that the PR merges into.
    public var fromBaseRepo: Bool { headOwner?.lowercased() == GitHub.ownerAndName(repo).owner.lowercased() }

    /// Whether the PR was open when `child` was created. A PR that merged or closed earlier, such as an old release
    /// PR whose head is a long-lived branch, can't be the PR that `child` builds on. A missing time counts as not
    /// open.
    func wasOpen(whenCreated child: Node) -> Bool {
      guard state != .open else { return true }
      guard let endedAt, !child.createdAt.isEmpty else { return false }
      return endedAt > child.createdAt
    }
  }

  /// Bottom first: the PR nearest the stack's base, then the PRs above it,
  /// depth first.
  public var entries: [Entry]
  /// The index of the PR whose stack this is.
  public var current: Int
  /// The branch that the bottom PR merges into.
  public var base: String
  /// The current PR's place in its own chain, counted from 1 at the bottom.
  public var position: Int
  /// The number of PRs in the stack, branches included.
  public var count: Int

  /// The most PRs that the walk takes above the current PR, and the most below it.
  public static let limit = 10

  /// The parent of `node` among `nodes`, which are in `node`'s repo: the PR from the base repo whose head
  /// branch is `node`'s base and that was open when `node` was created. An open one wins, then the newest. nil
  /// when `node` merges into `defaultBranch`.
  public static func parent(of node: Node, in nodes: some Sequence<Node>, defaultBranch: String) -> Node? {
    guard node.base != defaultBranch else { return nil }
    return nodes.filter { $0.head == node.base && $0.fromBaseRepo && $0.wasOpen(whenCreated: node) }
      .max {
        ($0.state == .open ? 1 : 0, $0.createdAt, $0.number) < ($1.state == .open ? 1 : 0, $1.createdAt, $1.number)
      }
  }

  /// The stack of `current` out of the PRs that the walk read, or nil when the
  /// stack has only `current`.
  ///
  /// A PR's parent is the PR in the same repo whose head branch is the PR's
  /// base, unless that base is `defaultBranch`. A fork PR is never a parent.
  /// A merged or closed PR is a parent only when it ended after the PR was
  /// created. When several PRs head that branch, an open one wins, then the
  /// newest.
  /// A closed PR above `current` stays only when an open or merged PR builds
  /// on it. The walk takes the `limit` nearest PRs each way and visits no PR
  /// twice.
  public static func build(current: Node, nodes: [Node], defaultBranch: String) -> PRStack? {
    var pool: [Int: Node] = [:]
    for node in nodes where Dependencies.sameRepo(node.repo, current.repo) { pool[node.number] = node }
    pool[current.number] = current

    func parent(of node: Node) -> Node? { PRStack.parent(of: node, in: pool.values, defaultBranch: defaultBranch) }
    var children: [Int: [Node]] = [:]
    for node in pool.values.sorted(by: { $0.number < $1.number }) {
      if let parent = parent(of: node) { children[parent.number, default: []].append(node) }
    }

    var visited: Set<Int> = [current.number]
    var ancestors: [Node] = []
    var top = current
    while ancestors.count < limit, let next = parent(of: top), visited.insert(next.number).inserted {
      ancestors.append(next)
      top = next
    }

    // A closed PR stays only when an open or merged PR builds on it, directly or through other closed PRs.
    var kept: [Int: [Node]] = [:]
    func keep(_ node: Node) -> Bool {
      for child in children[node.number] ?? [] where visited.insert(child.number).inserted {
        if keep(child) { kept[node.number, default: []].append(child) }
      }
      return node.state != .closed || kept[node.number] != nil
    }
    _ = keep(current)

    var nearest: Set<Int> = []
    var level = [current]
    while !level.isEmpty {
      level = Array(level.flatMap { kept[$0.number] ?? [] }.prefix(limit - nearest.count))
      nearest.formUnion(level.map(\.number))
    }

    // The cap can cut the only open or merged PR above a closed PR, so the closed rule applies again.
    func shown(_ node: Node) -> Bool {
      nearest.contains(node.number) && (node.state != .closed || (kept[node.number] ?? []).contains(where: shown))
    }

    var entries = ancestors.reversed().map { Entry($0, depth: 0) } + [Entry(current, depth: 0)]
    func lay(_ node: Node, depth: Int) {
      for (i, child) in (kept[node.number] ?? []).filter(shown).enumerated() {
        let childDepth = i == 0 ? depth : depth + 1
        entries.append(Entry(child, depth: childDepth))
        lay(child, depth: childDepth)
      }
    }
    lay(current, depth: 0)

    guard entries.count > 1 else { return nil }
    return PRStack(
      entries: entries, current: ancestors.count, base: (ancestors.last ?? current).base,
      position: ancestors.count + 1, count: entries.count)
  }

  /// The stack in one line for `sb get`, such as `2 of 4 (#101 merged, #102 open <, #103 open (session s3))`.
  /// `<` marks the current PR.
  public func line() -> String {
    let prs = entries.enumerated().map { i, entry in
      var text = "#\(entry.number) \(entry.stateName)"
      if i == current { text += " <" }
      if let session = entry.session { text += " (session \(session))" }
      return text
    }
    return "\(position) of \(count) (\(prs.joined(separator: ", ")))"
  }
}
