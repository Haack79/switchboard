import AppKit
import UniformTypeIdentifiers

/// Image file promises on a drag pasteboard, such as the one that the screenshot thumbnail offers.
@MainActor
enum FilePromises {
  /// The drag types of a view that takes files, image promises, and text.
  static let draggedTypes: [NSPasteboard.PasteboardType] =
    [.fileURL, .string] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

  /// AppKit's call that writes a promise's files into the folder and runs the reader once for each file, on the
  /// queue. AppKit allows it only during `performDragOperation` and the calls around it.
  typealias ReceiveFiles =
    (NSFilePromiseReceiver, URL, OperationQueue, @escaping @Sendable (URL, (any Error)?) -> Void) -> Void

  /// The `ReceiveFiles` that a view uses outside the tests.
  nonisolated static func receivePromisedFiles(
    _ promise: NSFilePromiseReceiver, into folder: URL, queue: OperationQueue,
    reader: @escaping @Sendable (URL, (any Error)?) -> Void
  ) {
    promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue, reader: reader)
  }

  /// The drag's promises, when every file that they promise is an image. A drag that also promises another kind
  /// of file, such as a screen recording, gets an empty list.
  static func imagePromises(_ pasteboard: NSPasteboard) -> [NSFilePromiseReceiver] {
    let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
    let images = promises.allSatisfy { promise in
      !promise.fileTypes.isEmpty && promise.fileTypes.allSatisfy { UTType($0)?.conforms(to: .image) == true }
    }
    return images ? promises : []
  }

  /// Creates a folder in `parent` with a new UUID as its name. Then it receives the promises into the folder and
  /// calls `done` on the main queue with the folder, the files, and whether any promise failed. The files are in the
  /// order of the promises. A failed promise's file is not among them. Returns false, and receives nothing, when it
  /// can't create the folder.
  static func receive(
    _ promises: [NSFilePromiseReceiver], intoNewFolderIn parent: URL, attributes: [FileAttributeKey: Any]? = nil,
    receiveFiles: ReceiveFiles, then done: @escaping @MainActor (_ folder: URL, _ files: [URL], _ failed: Bool) -> Void
  ) -> Bool {
    let folder = parent.appendingPathComponent(UUID().uuidString)
    guard
      (try? FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: true, attributes: attributes)) != nil
    else { return false }
    receive(promises, into: folder, receiveFiles: receiveFiles) { done(folder, $0, $1) }
    return true
  }

  /// Receives the promised files into the folder and calls `done` on the main queue with the URLs of the files
  /// that arrived and whether any promise failed. The URLs are in the order of the promises. Each promise writes one
  /// file per promised type. AppKit says to ignore the URL that a failed reader gets. Every promise writes into the
  /// same folder, so that URL can name another promise's file.
  private static func receive(
    _ promises: [NSFilePromiseReceiver], into folder: URL, receiveFiles: ReceiveFiles,
    then done: @escaping @MainActor (_ files: [URL], _ failed: Bool) -> Void
  ) {
    let received = Received(expected: promises.map(\.fileTypes.count))
    let group = DispatchGroup()
    let queue = OperationQueue()
    for (index, promise) in promises.enumerated() {
      for _ in promise.fileTypes { group.enter() }
      receiveFiles(promise, folder, queue) { url, error in
        if received.add(error == nil ? url : nil, at: index) { group.leave() }
      }
    }
    group.notify(queue: .main) {
      let (files, failed) = received.result
      MainActor.assumeIsolated { done(files, failed) }
    }
  }

  /// What each promise's reader got. The readers add to it from the operation queue's threads. A nil file stands
  /// for a reader that got an error.
  private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private let expected: [Int]
    private var files: [[URL?]]

    init(expected: [Int]) {
      self.expected = expected
      files = Array(repeating: [], count: expected.count)
    }

    /// Adds the file and returns true, or returns false for a reader call beyond the count that the promise named.
    func add(_ url: URL?, at index: Int) -> Bool {
      lock.withLock {
        guard files[index].count < expected[index] else { return false }
        files[index].append(url)
        return true
      }
    }

    var result: (files: [URL], failed: Bool) {
      lock.withLock {
        let all = files.flatMap { $0 }
        return (all.compactMap { $0 }, all.contains(nil))
      }
    }
  }
}
