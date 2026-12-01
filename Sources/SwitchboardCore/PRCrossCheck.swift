import Foundation

/// Checks the options of an Inbox item against what sbd knows of the PRs that they ask to merge. A reply can pass
/// on a claim, such as another session's "approved and ready to merge", that sbd's own data contradicts.
public enum PRCrossCheck {
  /// What sbd knows of one PR.
  public struct KnownPR: Equatable, Sendable {
    /// owner/name.
    public var repo: String
    public var number: Int
    /// What keeps the PR from merging, in plain words. Empty when sbd knows of nothing.
    public var blockers: [String]
    /// The name of the other session whose PR this is.
    public var owner: String?

    public init(repo: String, number: Int, blockers: [String], owner: String? = nil) {
      self.repo = repo
      self.number = number
      self.blockers = blockers
      self.owner = owner
    }

    public init(_ pr: PullRequest, owner: String? = nil) {
      self.init(repo: pr.repo, number: pr.number, blockers: pr.blockers, owner: owner)
    }

    public init(_ pr: PRSummary) { self.init(repo: pr.repo, number: pr.number, blockers: pr.blockers) }

    public init(_ entry: PRStack.Entry) {
      self.init(repo: entry.repo, number: entry.number, blockers: entry.blockers)
    }

    public func same(repo other: String, number n: Int) -> Bool {
      number == n && Dependencies.sameRepo(repo, other)
    }
  }

  /// The item sources whose options come from text that a session or the model wrote. sbd builds the others from
  /// its own facts.
  static let checked: Set<TriageSource> = [.summary, .fallback, .session]

  /// Asks to merge or enqueue. Past tenses are left out, because "#5 merged" reports and does not ask.
  static let mergeVerb = try! NSRegularExpression(
    pattern: #"\b(?:merge|merging|enqueue|enqueuing|enqueueing|queue|queuing|queueing|land|landing|ship|shipping)\b"#,
    options: [.caseInsensitive])
  static let negation = try! NSRegularExpression(
    pattern: #"\b(?:no|not|never|hold|wait|skip|later|cancel|don['’]?t|won['’]?t)\b"#, options: [.caseInsensitive])

  /// Adds a warning callout for each PR that an option or the title asks to merge while sbd's facts show a
  /// blocker. Each such option, unless it says no, loses its recommendation and gets a caution, so it is never
  /// the main option. An option that names no PR answers the title, so it takes the title's PRs and verb. A merge
  /// action acts on `own`. A bare `#N` names a PR in `repo`. `lookup` gives what sbd knows of any other PR, or
  /// nil when it knows nothing.
  public static func apply(
    to item: inout TriageItem, repo: String?, own: KnownPR?, lookup: (_ repo: String, _ number: Int) -> KnownPR?
  ) {
    guard checked.contains(item.source) else { return }
    var blocked: [KnownPR] = []
    /// The blocked PRs that `refs` name, when `text` asks to merge.
    func known(_ refs: [Wait.PullRequest], in text: String) -> [KnownPR] {
      guard !refs.isEmpty, matches(mergeVerb, text) else { return [] }
      return refs.compactMap { ref -> KnownPR? in
        guard let target = ref.repository ?? repo else { return nil }
        if let own, own.same(repo: target, number: ref.number) { return own }
        return lookup(target, ref.number)
      }.filter { !$0.blockers.isEmpty }
    }
    /// The blocked PRs that a question asks to merge.
    func asked(_ question: String) -> [KnownPR] {
      let prs = known(refs(in: question), in: question)
      note(prs)
      return prs
    }
    /// The blocked PRs that an option asks to merge, or the question's when the option names no PR. An option that
    /// names only PRs from the question takes those. Empty when the label says no. The PRs get a callout either way.
    func acting(_ label: String, _ message: String?, question: [KnownPR]) -> [KnownPR] {
      let text = [label, message ?? ""].joined(separator: "\n")
      let named = refs(in: text)
      let prs: [KnownPR]
      if named.isEmpty {
        prs = question
      } else if matches(mergeVerb, text) {
        prs = known(named, in: text)
      } else {
        prs = question.filter { q in
          named.contains { r in (r.repository ?? repo).map { q.same(repo: $0, number: r.number) } ?? false }
        }
      }
      note(prs)
      return matches(negation, label) ? [] : prs
    }
    func note(_ prs: [KnownPR]) {
      for pr in prs where !blocked.contains(where: { $0.same(repo: pr.repo, number: pr.number) }) { blocked.append(pr) }
    }
    let titlePRs = asked(item.title)
    for i in item.options.indices {
      let option = item.options[i]
      var prs = acting(option.label, option.message, question: titlePRs)
      if option.action == .merge, let own, !own.blockers.isEmpty,
        !prs.contains(where: { $0.same(repo: own.repo, number: own.number) })
      {
        prs.append(own)
        note([own])
      }
      guard !prs.isEmpty else { continue }
      item.options[i].recommended = false
      item.options[i].caution = prs.map { title($0, repo: repo) }.joined(separator: "; ")
    }
    for d in item.decisions.indices {
      let question = asked(item.decisions[d].question)
      for o in item.decisions[d].options.indices
      where !acting(item.decisions[d].options[o].label, nil, question: question).isEmpty {
        item.decisions[d].options[o].recommended = false
      }
    }
    item.callouts += blocked.map { pr in
      var body = "GitHub showed this at Switchboard's last check. It can differ from what the reply says."
      if let owner = pr.owner { body += " It is \(owner)'s PR." }
      return Callout(kind: .warning, title: title(pr, repo: repo), body: body)
    }
  }

  /// "#144914: review required, conflicts with master", with owner/name when the PR is in another repo.
  static func title(_ pr: KnownPR, repo: String?) -> String {
    let same = repo.map { Dependencies.sameRepo($0, pr.repo) } ?? false
    let ref = Wait.PullRequest(repository: same ? nil : pr.repo, number: pr.number).text
    return "\(ref): \(pr.blockers.joined(separator: ", "))"
  }

  /// What keeps a PR from merging, in plain words. `status` already counts a change request that GitHub's review
  /// decision leaves out.
  static func blockers(status: PRStatus, mergeable: Mergeable?, base: String?, checks: String?) -> [String] {
    var out: [String]
    switch status {
    case .merged: return ["already merged"]
    case .closed: return ["closed"]
    case .draft: out = ["draft"]
    case .changesRequested: out = ["changes requested"]
    case .reviewRequired: out = ["review required"]
    case .approved, .notApproved: out = []
    }
    if mergeable == .conflicting { out.append("conflicts with \(base ?? "its base")") }
    if ChecksRollup(checks) == .failed { out.append("checks failed") }
    return out
  }

  static func refs(in text: String) -> [Wait.PullRequest] {
    Dependencies.prRef.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
      Range($0.range, in: text).flatMap { Wait.PullRequest(parsing: String(text[$0])) }
    }
  }

  private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
    regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
  }
}

extension PullRequest {
  /// What keeps the PR from merging, in plain words, such as "review required" or "conflicts with master". Empty
  /// when sbd knows of nothing.
  public var blockers: [String] {
    PRCrossCheck.blockers(status: status, mergeable: mergeable, base: base, checks: checks)
  }
}

extension PRSummary {
  /// What keeps the PR from merging, as `PullRequest.blockers` gives it.
  public var blockers: [String] {
    PRCrossCheck.blockers(status: status, mergeable: mergeable, base: base, checks: checks)
  }
}

extension PRStack.Entry {
  /// What the stack walk knows keeps the PR from merging: its state and draft flag.
  public var blockers: [String] {
    switch state {
    case .merged: ["already merged"]
    case .closed: ["closed"]
    case .open: draft ? ["draft"] : []
    }
  }
}
