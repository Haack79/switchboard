import Foundation

/// Starts threads with more stack than the 512 KB that a secondary thread gets by default.
enum LargeStackThread {
  /// A debug build of a request such as a poll that clears a PR's conflict has used more than 512 KB.
  static let stackSize = 8 << 20

  static func start(_ body: @escaping @Sendable () -> Void) {
    let thread = Thread(block: body)
    thread.stackSize = stackSize
    thread.start()
  }
}
