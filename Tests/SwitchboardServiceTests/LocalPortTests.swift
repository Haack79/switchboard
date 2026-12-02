import Foundation
import Testing

@testable import SwitchboardService

@Suite struct LocalPortTests {
  @Test func listenBindsLoopbackOnly() throws {
    let port = try #require(LocalPort.free())
    let fd = try LocalPort.listen(port)
    defer { close(fd) }
    var addr = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)

    let named = withUnsafeMutablePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) == 0 }
    }

    #expect(named)
    #expect(addr.sin_addr.s_addr == inet_addr("127.0.0.1"))
    #expect(Int(UInt16(bigEndian: addr.sin_port)) == port)
  }

  @Test func listenAcceptsConnections() throws {
    let port = try #require(LocalPort.free())
    let fd = try LocalPort.listen(port)
    defer { close(fd) }

    #expect(LocalPort.accepts(port))
  }

  @Test func listenThrowsWhenPortHeld() throws {
    let port = try #require(LocalPort.free())
    let holder = try LocalPort.listen(port)
    defer { close(holder) }

    #expect {
      let second = try LocalPort.listen(port)
      close(second)
    } throws: { error in
      "\(error)".contains("127.0.0.1:\(port)") && "\(error)".contains("in use")
    }
  }

  /// SO_REUSEADDR lets a new listener take the port as soon as the last one closes.
  @Test func aClosedListenersPortBindsAgainAtOnce() throws {
    let port = try #require(LocalPort.free())
    let first = try LocalPort.listen(port)
    #expect(LocalPort.accepts(port))
    close(first)

    let second = try LocalPort.listen(port)

    close(second)
  }
}
