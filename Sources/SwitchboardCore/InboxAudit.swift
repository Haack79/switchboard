import Foundation

/// Checks whether the parts of a session's summary agree: its state, its Inbox item, its last reply, and its Board
/// placement. `sb audit` runs it over every session.
public enum InboxAudit {
  public enum Check: String, Codable, CaseIterable, Sendable {
    /// The last reply ends in a question that no prompt answered, and the session has no item and the user did not
    /// set it aside.
    case unansweredQuestion = "unanswered-question"
    /// A rule item's summary is its title again, while the session has a last reply to summarize.
    case summaryRepeatsTitle = "summary-repeats-title"
    /// A rule item offers the answers to the session's question beside the rule's own message.
    case mixedButtons = "mixed-buttons"
    /// The Board says that the user holds a Waiting card whose line names a dependency or a background job.
    case boardLine = "board-line"
    /// A rule item offers to send the session a message while its background job or subagent runs.
    case sendWhileBusy = "send-while-busy"
    /// The session has an item outside an Inbox state, or an Inbox state without an item.
    case itemState = "item-state"
    /// A paused session's Board column comes from its PR.
    case pausedColumn = "paused-column"
  }

  public struct Finding: Codable, Equatable, Sendable {
    public var check: Check
    public var text: String

    public init(_ check: Check, _ text: String) {
      self.check = check
      self.text = text
    }
  }

  public static func check(_ s: SessionSummary) -> [Finding] {
    let setAside =
      s.acknowledged == true || s.requested == true || s.snoozedUntil != nil || s.pause != nil || s.queued == true
    return questionFindings(s, setAside: setAside) + itemFindings(s) + boardFindings(s, setAside: setAside)
  }

  private static func questionFindings(_ s: SessionSummary, setAside: Bool) -> [Finding] {
    guard Triage.summarizes(s.kind), s.triage == nil, !setAside, s.replyAnswered != true,
      [.waiting, .readyForReview].contains(s.state),
      case .question(let question) = Attention.classify(s.lastReply ?? "")
    else { return [] }
    return [
      Finding(.unansweredQuestion, "asks \"\(question)\" and has no Inbox item (\(s.state.title): \(s.reason))")
    ]
  }

  private static func itemFindings(_ s: SessionSummary) -> [Finding] {
    let inInboxState = AttentionState.inbox.contains(s.state)
    guard let item = s.triage else {
      guard Triage.summarizes(s.kind), inInboxState else { return [] }
      return [Finding(.itemState, "is in \(s.state.title) without an item: \(s.reason)")]
    }
    var out: [Finding] = []
    if !inInboxState {
      out.append(Finding(.itemState, "has the item \"\(item.title)\" while its state is \(s.state.title)"))
    }
    guard item.source == .rule else { return out }
    if !(s.lastReply ?? "").isEmpty, normalized(item.summary).hasPrefix(normalized(item.title)) {
      out.append(Finding(.summaryRepeatsTitle, "the summary of \"\(item.title)\" says nothing about its last reply"))
    }
    let ruleSends = item.options.contains {
      $0.action == .send && !Triage.offerAnswers.contains($0.message ?? $0.label)
    }
    guard ruleSends else { return out }
    if let ask = Triage.replyAskCallout(item) {
      out.append(Finding(.mixedButtons, "\"\(item.title)\" also carries \"\(ask.title)\" beside the rule's button"))
    }
    if (s.backgroundJobs ?? 0) > 0 || (s.subagents ?? 0) > 0 {
      out.append(
        Finding(.sendWhileBusy, "\"\(item.title)\" offers to message the session while its background work runs"))
    }
    return out
  }

  private static func boardFindings(_ s: SessionSummary, setAside: Bool) -> [Finding] {
    guard let board = s.board else { return [] }
    var out: [Finding] = []
    // `BoardColumn.waitingOn` gives a card without a wait the line of a dependency that holds its PR, else of a job.
    // A stuck dependency's line is the hold that `blockedPR` puts in the Inbox, so the user does hold it.
    let namesAnotherHold =
      s.dependencies?.first(where: \.holds).map { $0.problem == nil } ?? ((s.backgroundJobs ?? 0) > 0)
    if board.column == .waiting, board.holder == .you, !setAside, s.waits.isEmpty, namesAnotherHold,
      let line = board.line
    {
      out.append(Finding(.boardLine, "the Board says you hold it, and its line is \"\(line)\" (\(s.reason))"))
    }
    if s.pause != nil, board.column != .waiting, board.column != .done {
      out.append(Finding(.pausedColumn, "is paused and shows in the \(board.column.title) column"))
    }
    return out
  }

  private static let titleEnd = CharacterSet(charactersIn: ".…").union(.whitespacesAndNewlines)

  /// The text in lower case, without the mark that a cut title or a sentence ends with.
  private static func normalized(_ text: String) -> String {
    text.lowercased().replacingOccurrences(of: "; ", with: ": ").trimmingCharacters(in: titleEnd)
  }
}
