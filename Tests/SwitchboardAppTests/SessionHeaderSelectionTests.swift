import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A work session named for the title check, in a checkout of PostHog/posthog, so the link line starts with the repo.
private func namedWork() -> SessionSummary {
  var s = notedSession([])
  s.name = "selectable-session-header-text"
  s.repository = "PostHog/posthog"
  return s
}

/// The header's text accepts a drag selection and ⌘C. AppKit asks the view under the pointer for its right-click
/// menu. Only selectable text answers with the text menu that holds Copy.
@MainActor
@Suite struct SessionHeaderSelectionTests {
  private let width: CGFloat = 1024
  private let host: NSHostingView<AnyView>
  private let window: NSWindow

  init() {
    _ = NSApplication.shared
    let model = offlineModel()
    host = NSHostingView(
      rootView: AnyView(
        SessionHeader(session: namedWork(), conversationsMenu: nil).environmentObject(model).inlineLinks(model)
          .frame(width: width)))
    let size = host.fittingSize
    window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.layoutSubtreeIfNeeded()
  }

  /// The titles of the right-click menu at a point that is `left` from the header's left edge and `top` from its
  /// top edge.
  private func menu(left: CGFloat, top: CGFloat) -> [String] {
    let local = NSPoint(x: left, y: host.isFlipped ? top : host.bounds.height - top)
    guard let superview = host.superview, let hit = host.hitTest(host.convert(local, to: superview)) else {
      Issue.record("Nothing in the header at \(local).")
      return []
    }
    let event = NSEvent.mouseEvent(
      with: .rightMouseDown, location: host.convert(local, to: nil), modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    return event.flatMap { hit.menu(for: $0) }?.items.map(\.title) ?? []
  }

  /// The header's top padding is 8 pt. The title's line is about 20 pt tall.
  @Test func theTitleIsSelectable() {
    #expect(menu(left: 20, top: 18).contains("Copy"))
  }

  /// The link line is the header's last line, above its 8 pt bottom padding, and starts with the repo.
  @Test func theRepoLabelIsSelectable() {
    #expect(menu(left: 20, top: host.bounds.height - 14).contains("Copy"))
  }
}
