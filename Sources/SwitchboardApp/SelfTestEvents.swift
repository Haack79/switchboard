import AppKit

/// The events and view searches that the self-tests share. Each self-test delivers its events its own way.
extension NSEvent {
  /// A key event in `window`. `ignoringModifiers` is the text without modifiers, which defaults to `chars`.
  static func key(
    _ type: EventType, _ chars: String, ignoringModifiers: String? = nil, code: UInt16, flags: ModifierFlags = [],
    isRepeat: Bool = false, timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime, in window: NSWindow
  ) -> NSEvent? {
    keyEvent(
      with: type, location: .zero, modifierFlags: flags, timestamp: timestamp, windowNumber: window.windowNumber,
      context: nil, characters: chars, charactersIgnoringModifiers: ignoringModifiers ?? chars, isARepeat: isRepeat,
      keyCode: code)
  }

  /// A press of the left button, or one of its drags or releases, at `point` in `window`'s coordinates.
  static func mouse(
    _ type: EventType, at point: NSPoint, flags: ModifierFlags = [], count: Int = 1,
    timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime, in window: NSWindow
  ) -> NSEvent? {
    mouseEvent(
      with: type, location: point, modifierFlags: flags, timestamp: timestamp, windowNumber: window.windowNumber,
      context: nil, eventNumber: 0, clickCount: count, pressure: 1)
  }
}

extension NSView {
  /// The first view of type `T` that `match` accepts, from this view down, depth first in subview order.
  func firstDescendant<T: NSView>(_: T.Type, where match: (T) -> Bool = { _ in true }) -> T? {
    if let view = self as? T, match(view) { return view }
    for subview in subviews {
      if let found = subview.firstDescendant(T.self, where: match) { return found }
    }
    return nil
  }

  /// Every view of type `T` from this view down. The search does not look inside a match.
  func descendants<T: NSView>(_: T.Type) -> [T] {
    (self as? T).map { [$0] } ?? subviews.flatMap { $0.descendants(T.self) }
  }

  /// The nearest view of type `T` that holds this view.
  func ancestor<T: NSView>(_: T.Type) -> T? {
    var next = superview
    while let view = next, !(view is T) { next = view.superview }
    return next as? T
  }
}
