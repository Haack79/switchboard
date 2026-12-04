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
  /// comment replaces an earlier one. Each entry that fails or doesn't fit adds a line to `dropped`.
  static func read(_ list: JSON?, _ dropped: inout [String]) -> [ReviewCall] {
    var calls: [ReviewCall] = []
    for call in TriageCard.keep(list, "review call", max: .max, &dropped, parse) {
      if let i = calls.firstIndex(where: { $0.id == call.id }) { calls[i] = call } else { calls.append(call) }
    }
    return TriageCard.cap(calls, "review call", max: MergeDetails.maxThreadDetails, &dropped)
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
    return ReviewCall(target: target, url: thread, verdict: Verdict(legit: legit, reason: reason))
  }
}
