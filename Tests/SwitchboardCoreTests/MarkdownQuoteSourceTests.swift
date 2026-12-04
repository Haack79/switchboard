import Foundation
import Testing

@testable import SwitchboardCore

/// The `source` of each quote that no other quote encloses, in document order. It looks inside list items,
/// `<details>` elements, and footnotes, because a terminal quote button can sit on a quote in any of them.
private func outermostQuoteSources(_ blocks: [MarkdownBlock]) -> [String] {
  blocks.flatMap { block -> [String] in
    switch block {
    case .quote(_, _, let source): [source]
    case .list(_, let items): items.flatMap { outermostQuoteSources($0.blocks) }
    case .details(_, _, let inner): outermostQuoteSources(inner)
    case .footnotes(let notes): notes.flatMap { outermostQuoteSources($0.blocks) }
    default: []
    }
  }
}

private func terminalQuoteTexts(_ markdown: String) -> [String] {
  MarkdownBlock.sourceBlocks(in: markdown).filter { $0.kind == .quote }.map(\.text)
}

/// A Markdown text with `quotes` outermost quotes. The name keeps test names readable when the text holds
/// a carriage return or an invisible separator.
struct QuoteSourceShape: CustomTestStringConvertible, Sendable {
  let name: String
  let markdown: String
  let quotes: Int

  var testDescription: String { name }

  static let all: [QuoteSourceShape] = [
    .init(name: "top-level quote", markdown: "> Could someone from feature flags review #146157?", quotes: 1),
    .init(name: "quote with a link and inline code", markdown: "> Run `bin/test` on [#1](https://x.example)", quotes: 1),
    .init(name: "quote that opens a list item", markdown: "- > one\n  > two", quotes: 1),
    .init(name: "quote that opens a numbered item", markdown: "1. > one\n   > two", quotes: 1),
    .init(name: "quote indented in a list item", markdown: "- item\n\n  > quoted inside a list", quotes: 1),
    .init(name: "lazy continuation line", markdown: "> one\ntwo", quotes: 1),
    .init(name: "marker without a space", markdown: ">tight\n> loose", quotes: 1),
    .init(name: "CRLF line endings", markdown: "> one\r\n> two\r\n\r\nafter", quotes: 1),
    .init(name: "lone CR line endings", markdown: "> one\r> two\r\rafter", quotes: 1),
    .init(name: "nested quote", markdown: "> outer\n> > inner", quotes: 1),
    .init(name: "list inside a quote with a quote inside it", markdown: "> - a\n>   > b", quotes: 1),
    .init(name: "GitHub alert", markdown: "> [!NOTE]\n> body", quotes: 1),
    .init(
      name: "quote in details, then a top-level quote",
      markdown: "<details>\n\n> in details\n\n</details>\n\n> top", quotes: 2),
    .init(name: "quote opening a footnote definition", markdown: "Text[^1]\n\n[^1]: > in note", quotes: 1),
    .init(name: "quote indented in a footnote definition", markdown: "Text[^1]\n\n[^1]: note\n\n    > in note", quotes: 1),
    .init(name: "U+2028 in a paragraph above a quote", markdown: "a\u{2028}b\n\n> quote", quotes: 1),
    .init(name: "form feed in a paragraph above a quote", markdown: "a\u{000C}b\n\n> quote", quotes: 1),
    .init(name: "U+2028 inside a quote line", markdown: "> a\u{2028}b\n> c", quotes: 1),
    .init(name: "fenced code inside a quote", markdown: "> ```swift\n> let x = 1\n> ```", quotes: 1),
    .init(name: "fenced code holding a marker, then a quote", markdown: "```\n> not a quote\n```\n\n> yes", quotes: 1),
    .init(name: "quote that interrupts a paragraph", markdown: "para\n> quote", quotes: 1),
    .init(name: "two quotes split by a blank line", markdown: "> one\n\n> two", quotes: 2),
    .init(name: "trailing newline", markdown: "> one\n", quotes: 1),
  ]
}

/// A character that Swift's `Character.isNewline` reads as a line break and cmark-gfm does not.
struct NonBreakingNewline: CustomTestStringConvertible, Sendable {
  let name: String
  let character: String

  var testDescription: String { name }

  static let all: [NonBreakingNewline] = [
    .init(name: "VT", character: "\u{000B}"),
    .init(name: "FF", character: "\u{000C}"),
    .init(name: "NEL", character: "\u{0085}"),
    .init(name: "U+2028", character: "\u{2028}"),
    .init(name: "U+2029", character: "\u{2029}"),
  ]
}

@Suite struct MarkdownQuoteSourceTests {
  // MARK: - parse fills source

  @Test func anAlertsSourceKeepsItsMarkerLine() {
    #expect(
      MarkdownBlock.parse("> [!NOTE]\n> Body text.") == [
        .quote([.paragraph("Body text.")], alert: .note, source: "[!NOTE]\nBody text.")
      ])
  }

  @Test func aQuoteThatOpensAListItemDropsTheItemsIndent() {
    #expect(
      MarkdownBlock.parse("- > one\n  > two") == [
        .list(number: nil, items: [.init(checked: nil, blocks: [.quote([.paragraph("one\ntwo")], source: "one\ntwo")])])
      ])
  }

  @Test func aLazyContinuationLineIsPartOfTheSource() {
    #expect(MarkdownBlock.parse("> one\ntwo") == [.quote([.paragraph("one\ntwo")], source: "one\ntwo")])
  }

  @Test func windowsLineEndingsBecomeNewlinesInTheSource() {
    #expect(
      MarkdownBlock.parse("> one\r\n> two\r\n\r\nafter") == [
        .quote([.paragraph("one\ntwo")], source: "one\ntwo"), .paragraph("after"),
      ])
  }

  @Test func aNestedQuoteKeepsItsMarkerInTheOuterSourceAndHasNoSourceOfItsOwn() {
    #expect(
      MarkdownBlock.parse("> outer\n> > inner") == [
        .quote([.paragraph("outer"), .quote([.paragraph("inner")], source: "")], source: "outer\n> inner")
      ])
  }

  @Test func aQuoteInDetailsAndAQuoteAfterItEachCarryTheirOwnText() {
    #expect(
      MarkdownBlock.parse("<details>\n\n> in details\n\n</details>\n\n> top") == [
        .details(
          summary: "Details", open: false, blocks: [.quote([.paragraph("in details")], source: "in details")]),
        .quote([.paragraph("top")], source: "top"),
      ])
  }

  @Test func aMarkerWithoutASpaceLosesOnlyTheMarker() {
    #expect(outermostQuoteSources(MarkdownBlock.parse(">tight\n> loose")) == ["tight\nloose"])
  }

  @Test func aFencedCodeBlockInAQuoteKeepsItsFences() {
    #expect(
      outermostQuoteSources(MarkdownBlock.parse("> ```swift\n> let x = 1\n> ```")) == ["```swift\nlet x = 1\n```"])
  }

  // MARK: - parity with sourceBlocks

  /// The card's copy button and the terminal's copy button give the same text for the same quote. Both paths
  /// share one line split, so this test cannot catch a wrong split. The separator tests below catch that.
  @Test(arguments: QuoteSourceShape.all)
  func parsedQuoteSourcesMatchTheTerminalsQuoteTexts(_ shape: QuoteSourceShape) {
    let terminal = terminalQuoteTexts(shape.markdown)

    let card = outermostQuoteSources(MarkdownBlock.parse(shape.markdown))

    #expect(terminal.count == shape.quotes, "The input has no quote for the paths to agree on.")
    #expect(card == terminal)
  }

  // MARK: - cmark-gfm's line breaks

  @Test(arguments: NonBreakingNewline.all)
  func aSeparatorInAParagraphAboveAQuoteLeavesTheTerminalsQuoteTextWhole(_ separator: NonBreakingNewline) {
    let markdown = "a\(separator.character)b\n\n> quote"

    #expect(MarkdownBlock.sourceBlocks(in: markdown) == [SourceBlock(kind: .quote, text: "quote")])
  }

  @Test(arguments: NonBreakingNewline.all)
  func aSeparatorInAParagraphAboveAQuoteLeavesTheParsedSourceWhole(_ separator: NonBreakingNewline) {
    let markdown = "a\(separator.character)b\n\n> quote"

    #expect(outermostQuoteSources(MarkdownBlock.parse(markdown)) == ["quote"])
  }

  @Test(arguments: NonBreakingNewline.all)
  func aSeparatorInsideAQuoteLineStaysInTheTerminalsQuoteText(_ separator: NonBreakingNewline) {
    let markdown = "> a\(separator.character)b"

    #expect(MarkdownBlock.sourceBlocks(in: markdown) == [SourceBlock(kind: .quote, text: "a\(separator.character)b")])
  }

  @Test(arguments: NonBreakingNewline.all)
  func aSeparatorInsideAQuoteLineStaysInTheParsedSource(_ separator: NonBreakingNewline) {
    let markdown = "> a\(separator.character)b"

    #expect(outermostQuoteSources(MarkdownBlock.parse(markdown)) == ["a\(separator.character)b"])
  }

  @Test(arguments: ["> one\r> two", "> one\r\n> two", "> one\n> two", "> one\n> two\n"])
  func eachLineBreakCmarkCountsSplitsTheSource(_ markdown: String) {
    #expect(terminalQuoteTexts(markdown) == ["one\ntwo"])
    #expect(outermostQuoteSources(MarkdownBlock.parse(markdown)) == ["one\ntwo"])
  }
}
