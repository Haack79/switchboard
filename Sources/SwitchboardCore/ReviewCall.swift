import Foundation

/// A session's call on one open review thread of its PR: whether the comment names a real problem that the PR should
/// fix, and why. `id` is the comment id that `ReplyTarget.parse` reads from `url`, the same parser that gives
/// `MergeReview.Thread.rootId`.
public struct ReviewCall: Codable, Equatable, Sendable {
  /// The call as a thread of the "Before you merge" panel carries it.
  public struct Verdict: Codable, Equatable, Sendable {
    public var legit: Bool
    public var reason: String
  }

  public var id: Int64
  /// The thread's URL, as the session's card wrote it.
  public var url: String
  public var legit: Bool
  public var reason: String

  public var verdict: Verdict { Verdict(legit: legit, reason: reason) }

  /// The calls that a card's `reviewCalls` names, up to `MergeDetails.maxThreadDetails`. A later call on the same
  /// comment replaces an earlier one. Each entry that fails or doesn't fit adds a line to `dropped`.
  static func read(_ list: JSON?, _ dropped: inout [String]) -> [ReviewCall] {
    var calls: [ReviewCall] = []
    for call in TriageCard.keep(list, "review call", max: .max, &dropped, parse) {
      if let i = calls.firstIndex(where: { $0.id == call.id }) { calls[i] = call } else { calls.append(call) }
    }
    let max = MergeDetails.maxThreadDetails
    if calls.count > max {
      dropped.append("review calls after the first \(max)")
      calls = Array(calls.prefix(max))
    }
    return calls
  }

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
    guard let legit = raw["legit"]?.bool else { throw APIError("its legit is not true or false") }
    guard let reason = TriageCard.nonEmptyLine(raw["reason"], max: TriageCard.lineLength) else {
      throw APIError("it has no reason")
    }
    return ReviewCall(id: target.id, url: thread, legit: legit, reason: reason)
  }
}
