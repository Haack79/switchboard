import Foundation

/// A session's call on one open review thread of its PR: whether the comment names a real problem that the PR should
/// fix, and why. `target` is what `ReplyTarget.parse` reads from `url`. The same parser gives
/// `MergeReview.Thread.rootId`.
public struct ReviewCall: Codable, Equatable, Sendable {
  /// The call as a thread of the "Before you merge" panel carries it.
  public struct Verdict: Codable, Equatable, Sendable {
    public var legit: Bool
    public var reason: String

    public var label: String { legit ? "Legit" : "Not legit" }
  }

  public var target: ReplyTarget
  /// The thread's URL, as the session's card wrote it.
  public var url: String
  public var verdict: Verdict

  public var id: Int64 { target.id }

  /// The calls that a card's `reviewCalls` names, up to `MergeDetails.maxThreadDetails`. A later call on the same
  /// comment of the same PR replaces an earlier one. Each entry that fails or doesn't fit adds a line to `dropped`.
  static func read(_ list: JSON?, _ dropped: inout [String]) -> [ReviewCall] {
    var calls: [ReviewCall] = []
    for call in TriageCard.keep(list, "review call", max: .max, &dropped, parse) {
      let same = calls.firstIndex {
        $0.id == call.id && $0.target.matches(repo: call.target.repo, pr: call.target.pr)
      }
      if let same { calls[same] = call } else { calls.append(call) }
    }
    return TriageCard.cap(calls, "review call", max: MergeDetails.maxThreadDetails, &dropped)
  }

  /// Why sbd drops a call for the session whose PR is `pr`, or nil when the call is on that PR. The reason never
  /// names the PR, because a host that may set a session's card may not see every repository.
  public static func dropReason(_ call: ReviewCall, pr: PullRequest?) -> String? {
    guard let pr else { return "the session has no PR" }
    if pr.gitlabHost != nil { return "the session's PR is a GitLab merge request, which has no GitHub review threads" }
    return call.target.matches(pr) ? nil : "it is not on the session's PR"
  }

  /// Event JSON stores a number as a Double, which holds every whole number up to 2^53 exactly.
  static let maxID: Int64 = 1 << 53

  static func parse(_ raw: JSON) throws -> ReviewCall {
    guard let thread = raw["thread"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !thread.isEmpty else {
      throw APIError("it has no thread URL")
    }
    guard thread.count <= TriageDrafts.replyToLength else {
      throw APIError("its thread URL has \(thread.count) characters, and one has at most \(TriageDrafts.replyToLength)")
    }
    guard let target = try? ReplyTarget.parse(thread), target.kind == .reviewComment else {
      throw APIError("its thread \"\(oneLine(thread, max: 80))\" is not the URL of a review comment on a pull request")
    }
    guard target.id <= maxID else {
      throw APIError("its comment id \(target.id) is above \(maxID), the largest id that sbd can store")
    }
    guard let legit = raw["legit"]?.bool else { throw APIError("its legit is not true or false") }
    guard let reason = TriageCard.nonEmptyLine(raw["reason"], max: TriageCard.lineLength) else {
      throw APIError("it has no reason")
    }
    return ReviewCall(target: target, url: thread, verdict: Verdict(legit: legit, reason: reason))
  }
}
