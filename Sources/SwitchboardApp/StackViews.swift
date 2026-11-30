import SwiftUI
import SwitchboardCore

/// The chip after the PR link in the session header of a PR that belongs to a stack. It shows the PR's place in the
/// stack, and a click opens `StackPopover` with the whole stack.
struct StackChip: View {
  let stack: PRStack
  /// The session whose header shows the chip.
  let session: String
  @State private var showing = false

  /// The PR's place in its own chain and the number of PRs in the stack, such as "2 of 4".
  static func text(for stack: PRStack) -> String { "\(stack.position) of \(stack.count)" }

  /// One line per PR, top of the stack first, each "#N title" with the PR's state when it is not open.
  static func help(for stack: PRStack) -> String {
    stack.entries.indices.reversed().map { i in
      let entry = stack.entries[i]
      let notes = [StackRow.state(of: entry), i == stack.current ? "this PR" : nil].compactMap { $0 }
      let line = "#\(entry.number) \(entry.title)"
      return notes.isEmpty ? line : "\(line) (\(notes.joined(separator: ", ")))"
    }.joined(separator: "\n")
  }

  var body: some View {
    Button {
      showing = true
    } label: {
      HStack(spacing: 2) {
        Image(systemName: "square.stack")
        Text(Self.text(for: stack))
      }
    }
    .buttonStyle(.borderless)
    .foregroundStyle(.secondary)
    .accessibilityLabel("Stack of pull requests, \(Self.text(for: stack))")
    .help(Self.help(for: stack))
    .clickAnchor("stack-chip")
    .popover(isPresented: $showing, arrowEdge: .bottom) {
      StackPopover(stack: stack, session: session) { showing = false }
    }
  }
}

/// One row of `StackPopover`.
struct StackRow: Equatable, Identifiable {
  /// A merged row is secondary. A closed row uses the warning color, because a PR above it targets the branch of a
  /// PR that closed.
  enum Style { case plain, merged, closed }

  var number: Int
  var title: String
  var symbol: String
  /// The state that the glyph shows, for VoiceOver.
  var state: String
  var style: Style
  var indent: Int
  /// The row of the PR whose header opened the popover.
  var highlighted: Bool
  /// The PR on GitHub. The highlighted row has none.
  var link: URL?
  /// The other session whose PR this is.
  var session: String?
  var sessionHelp: String?

  var id: Int { number }

  /// The rows of `stack`, top of the stack first. `session` is the session whose header opened the popover, so no row
  /// offers to select it.
  static func rows(of stack: PRStack, session: String, names: SessionNames) -> [StackRow] {
    stack.entries.enumerated().reversed().map { i, entry in
      let current = i == stack.current
      let owner = current ? nil : entry.session.flatMap { $0 == session ? nil : $0 }
      return StackRow(
        number: entry.number, title: entry.title, symbol: symbol(of: entry), state: state(of: entry) ?? "open",
        style: style(of: entry),
        indent: entry.depth, highlighted: current, link: current ? nil : URL(httpsOnly: entry.url), session: owner,
        sessionHelp: owner.map { "Show session \(names.name($0))" })
    }
  }

  /// The state that the chip's help names, or nil for an open PR.
  static func state(of entry: PRStack.Entry) -> String? {
    switch entry.state {
    case .open: entry.draft ? "draft" : nil
    case .merged: "merged"
    case .closed: "closed"
    }
  }

  private static func symbol(of entry: PRStack.Entry) -> String {
    switch entry.state {
    case .open: entry.draft ? "circle.dashed" : "arrow.triangle.pull"
    case .merged: "arrow.triangle.merge"
    case .closed: "xmark.circle"
    }
  }

  private static func style(of entry: PRStack.Entry) -> Style {
    switch entry.state {
    case .open: .plain
    case .merged: .merged
    case .closed: .closed
    }
  }
}

/// The PRs of a stack, top first, with the branch that the bottom PR merges into under the last row.
struct StackPopover: View {
  let stack: PRStack
  let session: String
  let close: () -> Void
  @EnvironmentObject var model: BoardModel

  static func caption(for stack: PRStack) -> String { "Merges into \(stack.base)" }

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.xSmall) {
      ForEach(StackRow.rows(of: stack, session: session, names: model.sessionNames)) { row in
        HStack(spacing: Spacing.small) {
          label(row)
          if let id = row.session {
            Button {
              close()
              model.selectUnlisted(id)
            } label: {
              Image(systemName: "arrow.right.circle")
            }
            .buttonStyle(.borderless)
            .help(row.sessionHelp ?? "")
            .accessibilityLabel(row.sessionHelp ?? "")
            .clickAnchor("stack-row-\(row.number)-session")
          }
        }
        .padding(.leading, CGFloat(row.indent) * Spacing.medium)
        .padding(.horizontal, Spacing.xSmall)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          row.highlighted ? Color.accentColor.opacity(Design.badgeTint) : .clear,
          in: RoundedRectangle(cornerRadius: Radius.small))
      }
      Text(Self.caption(for: stack)).font(.caption).foregroundStyle(.secondary).padding(.horizontal, Spacing.xSmall)
    }
    .padding(Spacing.medium)
    .frame(width: 380)
    // The header's line of links sets the caption font, and the popover would inherit it.
    .font(.body)
  }

  private func label(_ row: StackRow) -> some View {
    HStack(spacing: Spacing.xSmall) {
      Image(systemName: row.symbol).accessibilityLabel(row.state)
      if let url = row.link {
        PRLink(text: "#\(row.number) \(row.title)", url: url).lineLimit(1).truncationMode(.tail)
      } else {
        Text(verbatim: "#\(row.number) \(row.title)").lineLimit(1).truncationMode(.tail)
      }
    }
    .foregroundStyle(color(row.style))
    .accessibilityAddTraits(row.highlighted ? .isSelected : [])
    .help(row.title)
    .clickAnchor("stack-row-\(row.number)")
  }

  private func color(_ style: StackRow.Style) -> AnyShapeStyle {
    switch style {
    case .plain: AnyShapeStyle(.primary)
    case .merged: AnyShapeStyle(.secondary)
    case .closed: AnyShapeStyle(.orange)
    }
  }
}
