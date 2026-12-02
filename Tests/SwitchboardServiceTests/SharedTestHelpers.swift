import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

extension CustomTestStringConvertible where Self: RawRepresentable, Self.RawValue == String {
  var testDescription: String { rawValue }
}

/// A machine with no files, no folders, and no processes. Each double gives its own `run`.
protocol InertMachine: Machine {}

extension InertMachine {
  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? { nil }
  func size(_ path: String) -> UInt64? { nil }
  func exists(_ path: String) -> Bool { false }
  func isFolder(_ path: String) -> Bool { false }
  func modified(_ path: String) -> Date? { nil }
  func list(_ folder: String) -> [String] { [] }
  func createFolder(_ path: String) throws {}
  func signal(_ pid: Int, _ signal: Int32) {}
}

func session(_ id: String, _ kind: SessionKind) -> Session {
  var s = makeSession(id, name: "\(kind.rawValue) \(id)")
  switch kind {
  case .manager: s.manager = true
  case .operator:
    s.manager = true
    s.isOperator = true
  case .chat: s.chat = "Flags"
  case .work: break
  }
  return s
}

func isUnread(_ error: any Error) -> Bool { (error as? HostUnread)?.hostName == "mini" }

func live(_ pid: Int) -> PaneRow { PaneRow(pid: pid, dead: false, clients: 0) }

/// Waits until the process's arguments, as `ps` shows them, start with `prefix`. A process that renames itself
/// shows its new name there. The arguments of bash before its exec contain the prefix too, but not at the start.
func waitForArgs(_ p: Process, prefix: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
  let deadline = Date().addingTimeInterval(10)
  while Date() < deadline {
    try #require(
      p.isRunning, "\(p.processIdentifier) exited before its arguments started with \(prefix)",
      sourceLocation: sourceLocation)
    let r = try runCommand("/bin/ps", ["-o", "args=", "-p", String(p.processIdentifier)])
    if r.stdout.hasPrefix(prefix) { return }
    Thread.sleep(forTimeInterval: 0.05)
  }
  Issue.record("\(p.processIdentifier)'s arguments never started with \(prefix)", sourceLocation: sourceLocation)
  throw CancellationError()
}

/// Puts this Mac's lsof on the box's PATH, which holds only `box-bin`, /usr/bin, and /bin. macOS keeps lsof in
/// /usr/sbin.
func addLsof(_ b: SiteBench) throws {
  let path = "\(b.home)/box-bin/lsof"
  try Data("#!/bin/sh\nexec /usr/sbin/lsof \"$@\"\n".utf8).write(to: URL(fileURLWithPath: path))
  chmod(path, 0o755)
}
