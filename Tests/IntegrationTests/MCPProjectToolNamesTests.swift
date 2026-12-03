import Foundation
import SwitchboardCore
import Testing

/// The server keeps no alias for an old tool name, because claude calls only the tools that its current list holds.
@Suite(.blocking(timeLimit: .seconds(120))) struct MCPProjectToolNamesTests: MCPToolServerSuite {
  static let groupTools = [
    "send_group", "list_groups", "add_group", "remove_group", "move_to_group", "add_group_note", "add_group_artifact",
    "remove_group_artifact", "suggest_groups",
  ]

  /// An old name gets the server's "no tool" error, the same as any unknown tool.
  @Test func anOldToolNameIsNoTool() throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")
    let mcp = try MCPClient(sbd)

    for old in Self.groupTools {
      do {
        let reply = try mcp.request("tools/call", ["name": .string(old), "arguments": ["project": "Flags"]])
        #expect(reply["result"] == nil, "\(old): \(reply.text)")
        #expect(reply["error"]?["message"]?.string == "no tool \(old)", "\(old): \(reply.text)")
      } catch {
        Issue.record("\(old): \(error)")
      }
    }

    #expect(try groupList(sbd).groups.map(\.name) == ["Flags"])
  }
}
