import Foundation
import Testing

/// GitHub's macOS runners refuse backtrace-on-crash for every process. With `SWIFT_BACKTRACE` set, each process
/// prints the refusal on its stderr, and tests that read a tool's stderr fail.
@Test func noWorkflowSetsSwiftBacktrace() throws {
  let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent(".github/workflows")
  let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    .filter { $0.hasSuffix(".yml") || $0.hasSuffix(".yaml") }
  #expect(!names.isEmpty)
  for name in names {
    let lines = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
      .components(separatedBy: .newlines)
    for (index, line) in lines.enumerated() where line.contains("SWIFT_BACKTRACE") {
      Issue.record("\(name):\(index + 1) sets SWIFT_BACKTRACE")
    }
  }
}
