import SwiftUI
import SwitchboardCore

extension View {
  /// The main window's toolbar. macOS 26 draws each group in its own capsule and puts the system's gap between groups.
  /// Earlier versions draw no capsules and get no spacers. Apply it to the split view's detail column. On the split
  /// view itself, SwiftUI puts every spacer in the sidebar's part of the toolbar. `showsSessionItems` is true while a
  /// session view adds its items, in the session's own view or beside the Inbox. The view picker and the filter then
  /// show icons only on every version. Import Sessions then hides. On macOS 26 a session's items fit beside the sidebar
  /// and the labeled picker only in a window wider than 1024 pt.
  @ViewBuilder func mainToolbar(showsSessionItems: Bool) -> some View {
    if #available(macOS 26, *) {
      toolbar {
        NavHistoryControls()
        // A spacer with the navigation placement lands after the picker, so the picker takes the default placement.
        ToolbarSpacer(.fixed)
        ToolbarItem { ViewPicker(compact: showsSessionItems) }
        ToolbarSpacer(.flexible)
        TrailingItems(compact: showsSessionItems)
      }
    } else {
      toolbar {
        NavHistoryControls()
        ToolbarItem(placement: .navigation) { ViewPicker(compact: showsSessionItems) }
        ToolbarItem(placement: .navigation) { SessionFilterMenu(compact: showsSessionItems) }
        AccountItems()
        if !showsSessionItems { ToolbarItem { ImportButton() } }
        ToolbarItem { NewSessionButton() }
      }
    }
  }
}

/// The filter, the Manager and account, Import, and New Session, with a gap between each group. They sit in their own
/// `ToolbarContent` because the macOS 26 SDK's toolbar builder takes at most 10 items in one block. A compact toolbar
/// shows the filter's icon only and hides Import.
@available(macOS 26, *)
private struct TrailingItems: ToolbarContent {
  let compact: Bool

  var body: some ToolbarContent {
    ToolbarItem { SessionFilterMenu(compact: compact) }
    ToolbarSpacer(.fixed)
    AccountItems()
    ToolbarSpacer(.fixed)
    if !compact {
      ToolbarItem { ImportButton() }
      ToolbarSpacer(.fixed)
    }
    ToolbarItem { NewSessionButton() }
  }
}

/// The Manager and account buttons, which share one capsule.
private struct AccountItems: ToolbarContent {
  var body: some ToolbarContent {
    ToolbarItemGroup {
      ManagerButton()
      AccountMenu()
    }
  }
}

/// Inbox, Board, Issues, and Loops. No segment is selected while a session is selected. A compact picker shows a
/// symbol in each segment. Its help and each segment's accessibility label carry the counts.
private struct ViewPicker: View {
  @EnvironmentObject var model: BoardModel
  let compact: Bool

  var body: some View {
    // The Loops count changes with the time alone, while sbd's `ls` answer stays the same.
    TimelineView(.everyMinute) { _ in
      let now = nowMs()
      Picker(
        "View",
        selection: Binding(
          get: { model.selected == nil ? model.mainView : nil },
          set: { if let view = $0 { model.show(view) } })
      ) {
        ForEach(MainView.allCases, id: \.self) { view in
          segment(view, count: model.viewCount(view, now: now)).tag(MainView?.some(view))
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      // The segmented control keeps its old text when its segments change to images. Each mode therefore gets a new control.
      .id(compact)
      .clickAnchor("view-picker")
      .help(
        compact ? "\(MainView.allCases.map { label($0, now: now) }.joined(separator: ", ")). \(Self.help)" : Self.help)
    }
  }

  private func label(_ view: MainView, now: Int64) -> String {
    ContentView.viewLabel(view.title, model.viewCount(view, now: now))
  }

  /// The Inbox's tray fills while the Inbox holds items.
  @ViewBuilder private func segment(_ view: MainView, count: Int) -> some View {
    let label = ContentView.viewLabel(view.title, count)
    let symbol = view == .inbox && count > 0 ? "tray.full" : view.symbol
    if compact {
      Image(nsImage: NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage())
    } else {
      Text(label)
    }
  }

  private static var help: String {
    "Show the Inbox (\(AppShortcut.showInbox.glyphs)), the Board (\(AppShortcut.showBoard.glyphs)), Issues (\(AppShortcut.showIssues.glyphs)), or Loops (\(AppShortcut.showLoops.glyphs))"
  }
}

private struct ImportButton: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    Button {
      model.showingImport = true
    } label: {
      Label("Import Sessions", systemImage: "square.and.arrow.down")
    }
    .help(AppShortcut.importSessions.help("Import Claude sessions that run outside Switchboard"))
  }
}

private struct NewSessionButton: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    Button {
      model.openNewSession()
    } label: {
      Label("New Session", systemImage: "plus")
    }
    .help(AppShortcut.newSession.help("Start a session"))
  }
}
