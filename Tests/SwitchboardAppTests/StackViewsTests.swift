import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let repo = "acme/widgets"
/// The session whose header shows the stack.
private let me = "s1"

/// Every test builds its nodes here, so a change to Node's initializer changes only this function.
private func node(
  _ number: Int, head: String, base: String, state: PRState = .open, draft: Bool = false
) -> PRStack.Node {
  PRStack.Node(
    repo: repo, number: number, title: "PR \(number)", url: "https://github.com/\(repo)/pull/\(number)",
    state: state, draft: draft, head: head, base: base, headOwner: "acme",
    createdAt: ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(number))))
}

/// A linear chain on `base`: PR n's head branch is "b<n>", and each PR after the first targets the head of the PR
/// before it.
private func chain(_ numbers: ClosedRange<Int>, on base: String = "main") -> [PRStack.Node] {
  numbers.map { n in node(n, head: "b\(n)", base: n == numbers.lowerBound ? base : "b\(n - 1)") }
}

/// The stack of the node numbered `current`. It fails the test when the nodes make no stack.
private func stack(_ current: Int, _ nodes: [PRStack.Node], defaultBranch: String = "main") throws -> PRStack {
  let node = try #require(nodes.first { $0.number == current })
  return try #require(PRStack.build(current: node, nodes: nodes, defaultBranch: defaultBranch))
}

/// #1 <- #2 <- #3 and #1 <- #2 <- #4: two PRs build on #2, so #4 branches and is indented one level.
private func fanOut() -> [PRStack.Node] {
  chain(1...3) + [node(4, head: "b4", base: "b2")]
}

/// #1 merged, #2 open (this session's PR), #3 open, #4 draft.
private func mixed() -> [PRStack.Node] {
  [
    node(1, head: "b1", base: "main", state: .merged),
    node(2, head: "b2", base: "b1"),
    node(3, head: "b3", base: "b2"),
    node(4, head: "b4", base: "b3", draft: true),
  ]
}

private func rows(_ stack: PRStack, names: [String: String] = [:]) -> [StackRow] {
  StackRow.rows(of: stack, session: me, names: SessionNames(live: names, removed: [:]))
}

private func row(_ number: Int, in rows: [StackRow]) throws -> StackRow {
  try #require(rows.first { $0.number == number })
}

private func helpLines(_ stack: PRStack) -> [String] {
  StackChip.help(for: stack).split(separator: "\n").map(String.init)
}

/// The chip after the PR link: its "N of M" text and its help.
@Suite struct StackChipText {
  @Test func showsThePositionOfTheCountForAChain() throws {
    #expect(StackChip.text(for: try stack(2, chain(1...4))) == "2 of 4")
  }

  @Test func showsTheBottomPRAsOne() throws {
    #expect(StackChip.text(for: try stack(1, chain(1...3))) == "1 of 3")
  }

  @Test func showsTheTopPRAsTheCount() throws {
    #expect(StackChip.text(for: try stack(4, chain(1...4))) == "4 of 4")
  }

  /// Position counts the PR's own chain from the bottom. The total counts every row, the branch included.
  @Test func countsABranchInTheTotalButNotInThePosition() throws {
    #expect(StackChip.text(for: try stack(2, fanOut())) == "2 of 4")
  }

  @Test(arguments: [(2, 4), (1, 4), (3, 4)])
  func matchesTheStacksPositionAndCount(_ current: Int, _ last: Int) throws {
    let s = try stack(current, chain(1...last))

    #expect(StackChip.text(for: s) == "\(s.position) of \(s.count)")
  }
}

@Suite struct StackChipHelp {
  @Test func hasOneLinePerPR() throws {
    let s = try stack(2, fanOut())

    #expect(helpLines(s).count == s.count)
  }

  /// The help lists the PRs in the popover's order: the top of the stack first.
  @Test func listsTheTopOfTheStackFirst() throws {
    let s = try stack(2, chain(1...4))

    let numbers = helpLines(s).map { line in
      s.entries.first { line.hasPrefix("#\($0.number) ") }?.number
    }

    #expect(numbers == [4, 3, 2, 1])
  }

  @Test func namesEachPRsTitle() throws {
    let s = try stack(2, chain(1...3))
    let lines = helpLines(s)

    for (line, entry) in zip(lines, s.entries.reversed()) {
      #expect(line.contains(entry.title))
    }
  }

  @Test func marksOnlyTheCurrentPR() throws {
    let s = try stack(2, chain(1...4))

    let marked = helpLines(s).filter { $0.contains("this PR") }

    #expect(marked.count == 1)
    #expect(marked.first?.hasPrefix("#2 ") == true)
  }

  @Test func namesTheStateOfAMergedPR() throws {
    let line = helpLines(try stack(2, mixed())).first { $0.hasPrefix("#1 ") }

    #expect(line?.contains("merged") == true)
  }

  @Test func namesTheStateOfADraftPR() throws {
    let line = helpLines(try stack(2, mixed())).first { $0.hasPrefix("#4 ") }

    #expect(line?.contains("draft") == true)
  }

  @Test func namesTheStateOfAClosedPR() throws {
    let nodes = [
      node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", state: .closed),
      node(3, head: "b3", base: "b2"),
    ]

    let line = helpLines(try stack(3, nodes)).first { $0.hasPrefix("#2 ") }

    #expect(line?.contains("closed") == true)
  }

  @Test func namesNoStateForAnOpenPR() throws {
    let line = try #require(helpLines(try stack(2, mixed())).first { $0.hasPrefix("#3 ") })

    #expect(!line.contains("merged") && !line.contains("closed") && !line.contains("draft"))
  }
}

/// The popover's rows. The stack's entries are bottom first, and the rows list the top of the stack first.
@Suite struct StackRowOrder {
  @Test func listsTheTopOfAChainFirst() throws {
    let s = try stack(2, chain(1...4))

    #expect(rows(s).map(\.number) == [4, 3, 2, 1])
  }

  @Test func reversesTheEntriesOfAFanOut() throws {
    let s = try stack(2, fanOut())

    #expect(rows(s).map(\.number) == s.entries.reversed().map(\.number))
  }

  @Test func hasOneRowPerEntry() throws {
    let s = try stack(2, fanOut())

    #expect(rows(s).count == s.count)
  }

  @Test func showsEachPRsTitle() throws {
    let s = try stack(2, chain(1...3))

    #expect(rows(s).map(\.title) == s.entries.reversed().map(\.title))
  }
}

@Suite struct StackRowIndent {
  @Test func indentsEachRowByItsEntrysDepth() throws {
    let s = try stack(2, fanOut())
    let all = rows(s)

    for entry in s.entries {
      #expect(try row(entry.number, in: all).indent == entry.depth)
    }
  }

  @Test func indentsTheBranchThatIsNotTheFirstChild() throws {
    let all = rows(try stack(2, fanOut()))

    #expect(try row(4, in: all).indent == 1)
    #expect(try row(3, in: all).indent == 0)
  }

  @Test func indentsNoRowOfAChain() throws {
    #expect(rows(try stack(2, chain(1...4))).allSatisfy { $0.indent == 0 })
  }
}

@Suite struct StackRowCurrent {
  @Test func highlightsOnlyTheCurrentRow() throws {
    let all = rows(try stack(2, chain(1...4)))

    #expect(all.filter(\.highlighted).map(\.number) == [2])
  }

  @Test func givesTheCurrentRowNoLink() throws {
    #expect(try row(2, in: rows(try stack(2, chain(1...4)))).link == nil)
  }

  /// Service never names the session itself, but the row must not offer to select the session the user already sees.
  @Test func givesTheCurrentRowNoSessionButtonEvenWhenItsEntryNamesASession() throws {
    var s = try stack(2, chain(1...4))
    s.entries[s.current].session = "s9"

    #expect(try row(2, in: rows(s)).session == nil)
  }

  @Test func givesTheCurrentRowNoLinkEvenWhenItsEntryNamesASession() throws {
    var s = try stack(2, chain(1...4))
    s.entries[s.current].session = "s9"

    #expect(try row(2, in: rows(s)).link == nil)
  }
}

@Suite struct StackRowLink {
  @Test func linksEveryOtherRowToItsPR() throws {
    let s = try stack(2, chain(1...4))
    let all = rows(s)

    for entry in s.entries where entry.number != 2 {
      #expect(try row(entry.number, in: all).link == URL(string: entry.url))
    }
  }

  @Test(arguments: [PRState.merged, .closed])
  func linksAPRThatIsNotOpen(_ state: PRState) throws {
    let nodes = [node(1, head: "b1", base: "main", state: state), node(2, head: "b2", base: "b1")]
    let s = try stack(2, nodes)

    #expect(try row(1, in: rows(s)).link == URL(string: "https://github.com/\(repo)/pull/1"))
  }

  /// The row opens its URL in the browser, so a URL that is not https gets no link, as the header's PR link does.
  @Test(arguments: ["http://github.com/acme/widgets/pull/1", "javascript:alert(1)", "file:///tmp/x", ""])
  func givesARowWhoseURLIsNotHTTPSNoLink(_ url: String) throws {
    var nodes = chain(1...2)
    nodes[0].url = url

    #expect(try row(1, in: rows(try stack(2, nodes))).link == nil)
  }
}

/// A row gets a button that selects another session only when that session owns the row's PR.
@Suite struct StackRowSession {
  @Test func givesARowAnotherSessionOwnsASessionButton() throws {
    var s = try stack(2, chain(1...4))
    s.entries[2].session = "s3"

    #expect(try row(3, in: rows(s)).session == "s3")
  }

  @Test func givesARowNoOneOwnsNoSessionButton() throws {
    var s = try stack(2, chain(1...4))
    s.entries[2].session = "s3"

    let all = rows(s)

    #expect(try row(1, in: all).session == nil)
    #expect(try row(4, in: all).session == nil)
  }

  /// A stack where only some PRs have sessions gets buttons on those rows only.
  @Test func givesButtonsOnlyToTheRowsWithSessions() throws {
    var s = try stack(2, chain(1...4))
    s.entries[0].session = "s0"
    s.entries[3].session = "s4"

    let buttons = rows(s).filter { $0.session != nil }.map(\.number)

    #expect(buttons == [4, 1])
  }

  @Test func givesARowThatNamesTheCurrentSessionNoSessionButton() throws {
    var s = try stack(2, chain(1...4))
    s.entries[2].session = me

    #expect(try row(3, in: rows(s)).session == nil)
  }

  @Test func givesNoRowASessionButtonWhenNoEntryNamesASession() throws {
    #expect(rows(try stack(2, chain(1...4))).allSatisfy { $0.session == nil })
  }

  @Test func namesTheSessionInTheButtonsHelp() throws {
    var s = try stack(2, chain(1...4))
    s.entries[2].session = "s3"

    let help = try row(3, in: rows(s, names: ["s3": "Cache the flag lookups"])).sessionHelp

    #expect(help == "Show session Cache the flag lookups")
  }

  /// The app may not list the session yet, as right after another session opens the PR.
  @Test func namesTheSessionsIdWhenTheAppDoesNotKnowItsName() throws {
    var s = try stack(2, chain(1...4))
    s.entries[2].session = "s3"

    #expect(try row(3, in: rows(s)).sessionHelp == "Show session s3")
  }

  @Test func givesARowWithoutAButtonNoButtonHelp() throws {
    #expect(try row(3, in: rows(try stack(2, chain(1...4)))).sessionHelp == nil)
  }
}

/// A merged row is secondary, a closed-unmerged row uses the warning color, and an open or draft row is plain.
@Suite struct StackRowStyle {
  @Test func stylesAMergedRowAsMerged() throws {
    #expect(try row(1, in: rows(try stack(2, mixed()))).style == .merged)
  }

  @Test func stylesAClosedRowInTheMiddleAsClosed() throws {
    let nodes = [
      node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", state: .closed),
      node(3, head: "b3", base: "b2"),
    ]

    #expect(try row(2, in: rows(try stack(3, nodes))).style == .closed)
  }

  @Test func stylesAClosedRowAboveTheCurrentPRAsClosed() throws {
    let nodes = [
      node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", state: .closed),
      node(3, head: "b3", base: "b2"),
    ]

    #expect(try row(2, in: rows(try stack(1, nodes))).style == .closed)
  }

  @Test func stylesAnOpenRowAsPlain() throws {
    #expect(try row(3, in: rows(try stack(2, mixed()))).style == .plain)
  }

  @Test func stylesADraftRowAsPlain() throws {
    #expect(try row(4, in: rows(try stack(2, mixed()))).style == .plain)
  }

  @Test func givesOpenDraftMergedAndClosedRowsFourDifferentGlyphs() throws {
    let nodes = [
      node(1, head: "b1", base: "main", state: .merged),
      node(2, head: "b2", base: "b1", state: .closed),
      node(3, head: "b3", base: "b2"),
      node(4, head: "b4", base: "b3", draft: true),
    ]
    let all = rows(try stack(3, nodes))

    let glyphs = try [1, 2, 3, 4].map { try row($0, in: all).symbol }

    #expect(Set(glyphs).count == 4)
  }

  @Test func givesTwoOpenRowsTheSameGlyph() throws {
    let all = rows(try stack(2, chain(1...3)))

    #expect(try row(1, in: all).symbol == row(3, in: all).symbol)
  }
}

/// The caption under the last row names the branch that the bottom PR merges into.
@Suite struct StackPopoverCaption {
  @Test func namesTheDefaultBranch() throws {
    #expect(StackPopover.caption(for: try stack(2, chain(1...3))).contains("main"))
  }

  @Test func namesALongLivedBaseThatNoPRHeads() throws {
    let s = try stack(2, chain(1...3, on: "develop"))

    #expect(StackPopover.caption(for: s).contains("develop"))
  }
}
