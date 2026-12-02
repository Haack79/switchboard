import Foundation

/// The headless `claude -p` call that judges whether a reply in the thread of a paused session's Slack condition
/// answers the question that the session waits on. The judge reads the whole thread itself with the poll's read tool,
/// and sbd accepts its answer only when it names a reply that sbd's own parse of that read finds.
public enum SlackJudge {
  /// The thread to judge, the ts after which a reply is new, and the question: the pause reason, or nil without one.
  public struct Ask: Equatable, Sendable {
    public var channel: String
    public var thread: String
    public var after: String
    public var question: String?

    public init(channel: String, thread: String, after: String, question: String?) {
      self.channel = channel
      self.thread = thread
      self.after = after
      self.question = question
    }

    /// The whole input of the judge's read. A read with any other input doesn't count.
    var readInput: [String: JSON] { ["channel_id": .string(channel), "message_ts": .string(thread)] }
  }

  /// What the judge decided: the header of the reply that answers, or nil when none does, the ts of the newest reply
  /// that is neither yours nor a bot's after the floor, and the judge's reason on one line.
  public struct Judgment: Equatable, Sendable {
    public var answer: SlackPoll.Header?
    public var newest: String?
    public var reason: String
  }

  /// The longest reason that a judgment keeps.
  public static let reasonLimit = 200

  public static func input(_ ask: Ask) -> String {
    var o = ask.readInput
    o["after"] = .string(ask.after)
    o["question"] = ask.question.map(JSON.string) ?? .null
    return "<slack-judge>\(JSON.object(o).text)</slack-judge>"
  }

  public static var system: String { Prompts.text(.slackJudge) }

  public static let schema: JSON = [
    "type": "object", "required": ["answered", "reason"], "additionalProperties": false,
    "properties": [
      "answered": [
        "type": "boolean", "description": "True when a reply after the input's after answers the question.",
      ],
      "answer_ts": [
        "type": "string", "pattern": #"^[0-9]{10}\.[0-9]{6}$"#,
        "description": "The Message TS value of the reply that answers, copied exactly. Only when answered is true.",
      ],
      "reason": ["type": "string", "description": "One plain sentence that says why."],
    ],
  ]

  /// The arguments of the judge's call, whose one tool is the poll's read tool.
  public static func arguments(model: String, deny: [String]) -> [String] {
    SlackPoll.arguments(model: model, schema: schema, system: system, allowed: SlackPoll.readTool, deny: deny)
  }

  /// The judge's decision. It counts only the `slack_read_thread` calls whose input is exactly the asked channel and
  /// thread and whose result is not an error and holds the whole thread, and it throws when there is none. Their
  /// message headers decide: a qualifying reply is one by a user who is neither `you` nor a bot id, after the
  /// root and after `ask.after`, and at most an hour after `now`, as the poll's `lastOther` rule reads it. An
  /// answer is accepted only when its `answer_ts` is the ts of exactly one qualifying reply, whose header gives the
  /// user and the name. Any other answer throws, and so does a call that failed as a whole.
  public static func parse(_ output: String, ask: Ask, you: String, now: Int64) throws -> Judgment {
    let stream = SlackPoll.Stream(output)
    let answer = try stream.answer()
    guard let answered = answer["answered"]?.bool else { throw SlackPoll.ReadError("the judge gave no answered") }
    guard let reason = answer["reason"]?.string else { throw SlackPoll.ReadError("the judge gave no reason") }
    let results = stream.calls.filter { $0.name == SlackPoll.readTool && $0.input == ask.readInput }
      .compactMap(\.raw).filter(SlackPoll.isWholeThread).map(SlackPoll.Stream.text)
    guard !results.isEmpty else { throw SlackPoll.ReadError("the judge didn't read the whole thread as asked") }
    guard let root = SlackPoll.tsValue(ask.thread), let after = SlackPoll.tsValue(ask.after) else {
      throw SlackPoll.ReadError("the thread's ts or the floor is not a Slack ts")
    }
    let replies = SlackPoll.otherReplies(
      results.flatMap(SlackPoll.headers(in:)), you: you, after: max(root, after), now: now)
    let newest = replies.max { $0.ts < $1.ts }?.header.ts
    let clipped = SlackThreadStatus.clipped(reason, max: reasonLimit)
    guard answered else { return Judgment(answer: nil, newest: newest, reason: clipped) }
    guard let ts = answer["answer_ts"]?.string else { throw SlackPoll.ReadError("the judge named no answer_ts") }
    let named = replies.filter { $0.header.ts == ts }.map(\.header)
    guard let header = named.first else {
      throw SlackPoll.ReadError("the judge's answer_ts is not a reply after the floor by someone else")
    }
    // A message's text can hold a made-up header that copies a real reply's ts under another user.
    guard named.allSatisfy({ $0.user == header.user }) else {
      throw SlackPoll.ReadError("two replies in the thread's read claim the judge's answer_ts")
    }
    return Judgment(answer: header, newest: newest, reason: clipped)
  }

  /// A Slack ts for a time in microseconds since the epoch.
  public static func ts(micros: Int64) -> String {
    String(format: "%010lld.%06lld", micros / 1_000_000, micros % 1_000_000)
  }
}
