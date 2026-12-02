import Foundation
import SwitchboardCore
import Testing

/// The tool names and the text of `sb mcp-server` now that groups are projects. The server keeps no alias for an old
/// tool name, because claude calls only the tools that its current list holds.
@Suite(.blocking(timeLimit: .seconds(120))) struct MCPProjectToolNamesTests: MCPToolServerSuite {
  static let projectTools: Set<String> = [
    "send_to_project", "list_projects", "add_project", "remove_project", "move_to_project", "add_project_note",
    "add_project_artifact", "remove_project_artifact", "suggest_projects",
  ]
  static let groupTools = [
    "send_group", "list_groups", "add_group", "remove_group", "move_to_group", "add_group_note", "add_group_artifact",
    "remove_group_artifact", "suggest_groups",
  ]

  /// The text has no "group" in any form. Each project here has a name without it.
  func saysNoGroup(_ text: String) -> Bool { !text.lowercased().contains("group") }

  @Test func anUnscopedServerListsEveryProjectToolAndNoGroupTool() throws {
    let sbd = try Instance()
    let mcp = try MCPClient(sbd)

    let names = Set(try mcp.toolNames())

    #expect(Self.projectTools.isSubset(of: names), "\(Self.projectTools.subtracting(names))")
    #expect(names.isDisjoint(with: Self.groupTools), "\(names.intersection(Self.groupTools))")
  }

  @Test func aScopedServerListsTheProjectToolsExceptTheOnesThatSpanProjects() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id)

    let names = Set(try mcp.toolNames())

    #expect(names.isDisjoint(with: ["add_project", "remove_project", "suggest_projects"]), "\(names.sorted())")
    #expect(
      Self.projectTools.subtracting(["add_project", "remove_project", "suggest_projects"]).isSubset(of: names),
      "\(names.sorted())")
    #expect(names.isDisjoint(with: Self.groupTools), "\(names.sorted())")
  }

  /// Decision 6 of the plan: an old name gets the server's "no tool" error, the same as any unknown tool.
  @Test(arguments: groupTools) func anOldToolNameIsNoTool(_ old: String) throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")
    let mcp = try MCPClient(sbd)

    let reply = try mcp.request("tools/call", ["name": .string(old), "arguments": ["project": "Flags"]])

    #expect(reply["result"] == nil, "\(reply.text)")
    #expect(reply["error"]?["message"]?.string == "no tool \(old)", "\(reply.text)")
    #expect(try groupList(sbd).groups.map(\.name) == ["Flags"])
  }

  @Test(arguments: ["add_project", "remove_project", "suggest_projects"])
  func aScopedServerRefusesAToolThatSpansProjectsInProjectWords(_ tool: String) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let before = try groupList(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id)
    let args: [String: JSON] =
      switch tool {
      case "add_project": ["name": "Fresh"]
      case "remove_project": ["project": .string(s.group.id)]
      default: [:]
      }

    let result = try mcp.call(tool, args)

    #expect(result.isError, "\(result.text)")
    #expect(!result.text.contains("no tool"), "\(result.text)")
    #expect(result.text.contains("project"), "\(result.text)")
    #expect(saysNoGroup(result.text), "\(result.text)")
    #expect(try groupList(sbd) == before)
  }

  @Test func theUnscopedInstructionsNameSendToProject() throws {
    let sbd = try Instance()

    let instructions = try #require(try MCPClient(sbd).initialized["instructions"]?.string)

    #expect(instructions.contains("send_to_project"), "\(instructions)")
    #expect(!instructions.contains("send_group"), "\(instructions)")
  }

  @Test func theScopedInstructionsNameTheProject() throws {
    let sbd = try Instance()
    let s = try scope(sbd)

    let instructions = try #require(try MCPClient(sbd, group: s.group.id).initialized["instructions"]?.string)

    #expect(instructions.contains("project Flags"), "\(instructions)")
    #expect(instructions.contains("send_to_project"), "\(instructions)")
    #expect(saysNoGroup(instructions), "\(instructions)")
  }

  /// The model follows the instruction in the answer, so it must name the tool that the list holds.
  @Test func aSendToProjectAnswerTellsClaudeToCallSendToProject() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, env: inside(s.loose.id))

    let result = try mcp.call("send_to_project", ["project": "Flags", "text": "Rebase on main."])

    let instruction = try #require(result.json?["instruction"]?.string, "\(result.text)")
    #expect(instruction.contains("send_to_project"), "\(instruction)")
    #expect(!instruction.contains("send_group"), "\(instruction)")
  }

  @Test func sendToProjectWithoutACallerPointsTheUserAtTheProjectFlag() throws {
    let sbd = try Instance()
    _ = try scope(sbd)
    let mcp = try MCPClient(sbd)

    let result = try mcp.call("send_to_project", ["project": "Flags", "text": "Rebase on main."])

    #expect(result.isError, "\(result.text)")
    #expect(result.text.contains("sb send --project"), "\(result.text)")
    #expect(saysNoGroup(result.text), "\(result.text)")
  }

  @Test func aScopedServerWhoseProjectIsGoneSaysSo() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id)
    try sbd.sb("group", "rm", s.group.id)

    let result = try mcp.call("list_sessions")

    #expect(result.isError, "\(result.text)")
    #expect(result.text.contains("project Flags is gone"), "\(result.text)")
  }

  @Test func aScopedGetSessionOutsideTheProjectSaysItIsNotInTheProject() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id)

    let result = try mcp.call("get_session", ["session": .string(s.outside.id)])

    #expect(result.isError, "\(result.text)")
    #expect(result.text.contains("is not in project Flags"), "\(result.text)")
  }

  @Test(arguments: Naming.allCases) func aScopedNoteForAnotherProjectSaysItIsNotTheProject(_ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id)

    let result = try mcp.call(
      "add_project_note", ["project": .string(name(s.other.id, s.other.name, how)), "text": "Ask Ana first."])

    #expect(result.isError, "\(result.text)")
    #expect(result.text.contains("is not project Flags"), "\(result.text)")
  }

  @Test func aScopedMoveToAnotherProjectSaysItMovesOnlyToNoProject() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id)

    let result = try mcp.call(
      "move_to_project", ["sessions": [.string(s.member.id)], "project": .string(s.other.id)])

    #expect(result.isError, "\(result.text)")
    #expect(result.text.contains("No Project"), "\(result.text)")
    #expect(saysNoGroup(result.text), "\(result.text)")
  }

  /// The plan names this refusal's text.
  @Test(arguments: ["pause", "resume"]) func aPauseWithNoTargetAsksForASessionOrAProject(_ tool: String) throws {
    let sbd = try Instance()
    let mcp = try MCPClient(sbd)

    let result = try mcp.call(tool, [:])

    #expect(result.isError, "\(result.text)")
    #expect(result.text.contains("name exactly one of session and project"), "\(result.text)")
  }
}
