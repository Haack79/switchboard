import AppKit
import SwitchboardCore

/// What a drop on a terminal pastes, as Terminal.app and iTerm2 paste a drop: the escaped paths of the dropped
/// files, or the dragged text.
@MainActor
enum TerminalDrop {
  /// The escaped paths, separated by a space and followed by one. Nil when a path holds a Unicode control
  /// character, because SwiftTerm, tmux, the shell, or claude would read it as a key.
  static func text(paths: [String]) -> String? {
    let controls = paths.contains { $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
    guard !paths.isEmpty, !controls else { return nil }
    return paths.map(Attachments.escapedPath).joined(separator: " ") + " "
  }

  /// Copy when the pane takes drops and the drag holds file URLs, image promises, or text. A promise of another
  /// kind of file, such as a screen recording, is refused, so a large file never moves into the drops folder.
  static func operation(for pasteboard: NSPasteboard, acceptsDrops: Bool) -> NSDragOperation {
    guard acceptsDrops else { return [] }
    let pastes =
      !pasteboard.fileURLs.isEmpty || !FilePromises.imagePromises(pasteboard).isEmpty
      || !(pasteboard.string(forType: .string) ?? "").isEmpty
    return pastes ? .copy : []
  }
}
