import Foundation
import SwitchboardCore
import Testing

/// A project chat's CLAUDE.md and the notices that a running chat hears carry only the description that the chat
/// guide trusts. sbd rewrites the guide and tells the chat when the trusted description changes, not when the raw
/// text changes. So a description that Claude wrote never reaches the chat, and the user's acceptance of Claude's
/// text puts it in the guide and sends one notice.
@Suite(.blocking(timeLimit: .seconds(120))) struct ChatGuideTrustTests {
  let described = GroupDescriptionTests()
  let shared = GroupTests()

  static let claudeText = "Claude's text."
  static let userText = "The user's text."
  /// A phrase of each notice about the description: the user changed or cleared it, or it lost its trust.
  static let noticeMarks = ["this project's description", "a description that the user wrote or approved"]

  @discardableResult
  func add(_ sbd: Instance, _ name: String, description: String, by author: Author) throws -> GroupSummary {
    try sbd.client.call(
      "group-add", ["name": .string(name), "description": .string(description), "by": .string(author.rawValue)],
      as: GroupSummary.self)
  }

  @discardableResult
  func describe(_ sbd: Instance, _ group: String, _ text: String, by author: Author) throws -> GroupSummary {
    try sbd.client.call(
      "group-describe", ["group": .string(group), "text": .string(text), "by": .string(author.rawValue)],
      as: GroupSummary.self)
  }

  /// The request that the app's Accept button sends: the text it shows, with `by: you`. It stands in for the app
  /// until sbd can tell the app from other clients.
  func accept(_ sbd: Instance, _ group: String, _ text: String) throws {
    try describe(sbd, group, text, by: .you)
  }

  func guide(_ chat: SessionSummary) throws -> String {
    try String(contentsOfFile: "\(chat.cwd)/CLAUDE.md", encoding: .utf8)
  }

  /// The messages sent to the chat that tell it about the project's description.
  func descriptionNotices(_ sbd: Instance, _ chat: SessionSummary) throws -> [String] {
    try sent(sbd, chat.id).filter { text in Self.noticeMarks.contains { text.contains($0) } }
  }

  // MARK: A Claude description stays out

  /// The two requests that store a description that Claude wrote.
  enum ClaudeWrite: String, CaseIterable, CustomTestStringConvertible {
    case add, describe
    var testDescription: String { rawValue }
  }

  @Test(arguments: ClaudeWrite.allCases)
  func aNewChatOfAProjectWithAClaudeDescriptionGetsTheGuideAlone(_ write: ClaudeWrite) throws {
    let sbd = try Instance()
    switch write {
    case .add: try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    case .describe:
      _ = try addGroup(sbd, "Flags")
      try describe(sbd, "Flags", Self.claudeText, by: .claude)
    }

    let c = try chat(sbd, "Flags")

    #expect(try guide(c) == Chat.guide)
  }

  @Test func aClaudeDescribeOfAProjectWithoutADescriptionTellsTheChatNothing() throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")
    let c = try described.liveChat(sbd, "Flags")

    try describe(sbd, "Flags", Self.claudeText, by: .claude)

    let notices = try descriptionNotices(sbd, c)
    #expect(notices.isEmpty, "\(notices)")
    #expect(try guide(c) == Chat.guide)
  }

  @Test func aClaudeDescribeOverTheUsersDescriptionKeepsClaudesTextOutOfTheChat() throws {
    let sbd = try Instance()
    try add(sbd, "Flags", description: Self.userText, by: .you)
    let c = try described.liveChat(sbd, "Flags")

    try describe(sbd, "Flags", Self.claudeText, by: .claude)

    let text = try guide(c)
    #expect(!text.contains(Self.claudeText), "\(text)")
    let texts = try sent(sbd, c.id)
    #expect(!texts.contains { $0.contains(Self.claudeText) }, "\(texts)")
    let untrusted = SessionGroup(
      id: "g", name: "Flags", description: Self.claudeText, descriptionBy: .claude, created: 0)
    let notices = try descriptionNotices(sbd, c)
    #expect(notices == [Chat.describedNotice(group: untrusted)], "\(notices)")
  }

  /// Claude's rewrite of the user's text keeps the text and makes Claude its author, so the guide no longer trusts it.
  @Test func aClaudeRewriteOfTheSameTextTakesItOutOfTheChatGuide() throws {
    let sbd = try Instance()
    try add(sbd, "Flags", description: Self.userText, by: .you)
    let c = try described.liveChat(sbd, "Flags")
    try #require(try guide(c).contains(Self.userText))

    try describe(sbd, "Flags", Self.userText, by: .claude)

    #expect(try guide(c) == Chat.guide)
  }

  @Test func sbdLeavesAClaudeDescriptionOutOfTheChatGuideAtEachStart() throws {
    let sbd = try Instance()
    try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    let c = try chat(sbd, "Flags")
    try "stale \(Self.claudeText)".write(toFile: "\(c.cwd)/CLAUDE.md", atomically: true, encoding: .utf8)

    try sbd.restart(setting: "tickSeconds", to: 0.2)

    #expect(try guide(c) == Chat.guide)
  }

  /// `sb manager end --new` on a project chat writes the guide for the chat that it starts in its place.
  @Test func aChatStartedInPlaceOfAnEndedOneLeavesAClaudeDescriptionOut() throws {
    let sbd = try Instance()
    try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    let c = try described.liveChat(sbd, "Flags")
    try "stale \(Self.claudeText)".write(toFile: "\(c.cwd)/CLAUDE.md", atomically: true, encoding: .utf8)

    let answer = try #require(JSON.parse(try sbd.sb("manager", "end", c.id, "--new", "--json")))
    try #require(answer["started"]?["id"]?.string != nil, "\(answer.text)")

    #expect(try guide(c) == Chat.guide)
  }

  /// A merge of two projects without a description writes "Merged from" as Claude's, so it stays out of the
  /// survivor's chat.
  @Test func aMergeDescriptionStaysOutOfTheSurvivorsChat() throws {
    let l = try shared.linkedGroups()
    let c = try described.liveChat(l.sbd, "Flags")

    _ = try shared.accept(l.sbd, shared.mergeId(l.flags, l.docs))

    let survivor = try described.listed(l.sbd, l.flags.id)
    let merged = try #require(survivor.description)
    try #require(survivor.descriptionBy == .claude)
    #expect(try guide(c) == Chat.guide)
    let texts = try sent(l.sbd, c.id)
    #expect(!texts.contains { $0.contains(merged) }, "\(texts)")
  }

  // MARK: Accepting a Claude description

  @Test func acceptingAClaudeDescriptionPutsItInTheChatGuide() throws {
    let sbd = try Instance()
    let g = try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    let c = try described.liveChat(sbd, "Flags")
    try #require(try !guide(c).contains(Self.claudeText))

    try accept(sbd, g.id, Self.claudeText)

    let text = try guide(c)
    #expect(text.hasPrefix(Chat.guide))
    #expect(text.hasSuffix("> \(Self.claudeText)"), "\(text)")
  }

  @Test func acceptingAClaudeDescriptionTellsTheChatOnce() throws {
    let sbd = try Instance()
    let g = try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    let c = try described.liveChat(sbd, "Flags")

    try accept(sbd, g.id, Self.claudeText)

    let notices = try descriptionNotices(sbd, c)
    #expect(notices.count == 1, "\(notices)")
    #expect(notices.first?.contains(Self.claudeText) == true, "\(notices)")
  }

  @Test func acceptingTheSameDescriptionAgainSendsNoSecondNotice() throws {
    let sbd = try Instance()
    let g = try add(sbd, "Flags", description: Self.claudeText, by: .claude)
    let c = try described.liveChat(sbd, "Flags")

    try accept(sbd, g.id, Self.claudeText)
    try accept(sbd, g.id, Self.claudeText)

    let notices = try descriptionNotices(sbd, c)
    #expect(notices.count == 1, "\(notices)")
  }
}
