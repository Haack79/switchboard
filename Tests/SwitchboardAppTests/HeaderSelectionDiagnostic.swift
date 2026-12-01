import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct HeaderSelectionDiagnostic {
  @Test func describeHit() {
    _ = NSApplication.shared
    let model = offlineModel()
    var s = notedSession([])
    s.name = "selectable-session-header-text"
    s.repository = "PostHog/posthog"
    let host = NSHostingView(rootView: AnyView(SessionHeader(session: s, conversationsMenu: nil).environmentObject(model).inlineLinks(model).frame(width: 1024)))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    var out = "DIAG os=\(ProcessInfo.processInfo.operatingSystemVersionString) bounds=\(host.bounds) flipped=\(host.isFlipped)\n"
    func tree(_ v: NSView, _ d: Int) {
      out += String(repeating: "  ", count: d) + "\(type(of: v)) \(v.frame) menu=\(v.menu?.items.map(\.title) ?? [])\n"
      for c in v.subviews { tree(c, d + 1) }
    }
    tree(host, 0)
    for top in [CGFloat(18), host.bounds.height - 14] {
      let local = NSPoint(x: 20, y: host.isFlipped ? top : host.bounds.height - top)
      let hit = host.hitTest(host.convert(local, to: host.superview!))
      var chain = ""
      var v: NSView? = hit
      while let x = v { chain += "\(type(of: x)) > "; v = x.superview }
      let event = NSEvent.mouseEvent(with: .rightMouseDown, location: host.convert(local, to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
      out += "DIAG top=\(top) hit=\(chain) menu=\(hit?.menu(for: event)?.items.map(\.title) ?? ["nil"])\n"
      out += "DIAG hostmenu=\(host.menu(for: event)?.items.map(\.title) ?? ["nil"])\n"
      if let hit {
        out += "DIAG accepts=\(hit.acceptsFirstResponder) copy=\(hit.responds(to: #selector(NSText.copy(_:)))) classMenu=\(type(of: hit).defaultMenu?.items.map(\.title) ?? ["nil"]) super=\(String(describing: class_getSuperclass(type(of: hit))))\n"
        out += "DIAG firstResponder=\(window.makeFirstResponder(hit)) menuAfter=\(hit.menu(for: event)?.items.map(\.title) ?? ["nil"])\n"
      }
      for sub in host.subviews {
        let c = NSPoint(x: sub.frame.midX, y: sub.frame.midY)
        let e2 = NSEvent.mouseEvent(with: .rightMouseDown, location: host.convert(c, to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        out += "DIAG sub \(type(of: sub)) \(sub.frame) hit=\(host.hitTest(host.convert(c, to: host.superview!)).map { "\(type(of: $0))" } ?? "nil") menu=\(sub.menu(for: e2)?.items.prefix(3).map(\.title) ?? ["nil"])\n"
      }
    }
    print(out)
    Issue.record(Comment(rawValue: out))
  }
}
