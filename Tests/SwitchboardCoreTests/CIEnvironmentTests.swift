import Foundation
import Testing

/// GitHub's macOS runners refuse backtrace-on-crash for every process. With `SWIFT_BACKTRACE` set, each process
/// prints the refusal on its stderr. Tests that read a tool's stderr then fail. CI takes its environment from the
/// workflows and the `bin` scripts, so neither may set the variable.
@Test func noCIFileSetsSwiftBacktrace() throws {
  let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  var scanned = 0
  for folder in [".github", "bin"] {
    let base = root.appendingPathComponent(folder)
    for path in try FileManager.default.subpathsOfDirectory(atPath: base.path) {
      guard let text = try? String(contentsOf: base.appendingPathComponent(path), encoding: .utf8) else { continue }
      scanned += 1
      for (index, line) in text.components(separatedBy: .newlines).enumerated() where line.contains("SWIFT_BACKTRACE") {
        Issue.record("\(folder)/\(path):\(index + 1) mentions SWIFT_BACKTRACE")
      }
    }
  }
  #expect(scanned > 0)
}
