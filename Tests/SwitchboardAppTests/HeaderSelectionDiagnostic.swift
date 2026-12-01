import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct HeaderSelectionDiagnostic {
  @Test func describeSelectionField() {
    _ = NSApplication.shared
    let host = NSHostingView(rootView: AnyView(Text("selectable text").textSelection(.enabled).padding(8)))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let hit = host.hitTest(host.convert(NSPoint(x: 20, y: host.isFlipped ? 16 : host.bounds.height - 16), to: host.superview!))
    var out = "DIAG os=\(ProcessInfo.processInfo.operatingSystemVersionString) hit=\(hit.map { "\(type(of: $0))" } ?? "nil")\n"
    if let field = hit as? NSTextField {
      out += "DIAG selectable=\(field.isSelectable) editable=\(field.isEditable) enabled=\(field.isEnabled) accepts=\(field.acceptsFirstResponder)\n"
    }
    var cls: AnyClass? = hit.map { type(of: $0) }
    while let c = cls, c != NSView.self {
      var count: UInt32 = 0
      let methods = class_copyMethodList(c, &count)
      var list: [String] = []
      if let methods { for i in 0..<Int(count) { list.append(NSStringFromSelector(method_getName(methods[i]))) } }
      free(methods)
      out += "DIAG class \(NSStringFromClass(c)): \(list.sorted().joined(separator: " "))\n"
      if c == NSTextField.self { break }
      cls = class_getSuperclass(c)
    }
    print(out)
    Issue.record(Comment(rawValue: out))
  }
}
