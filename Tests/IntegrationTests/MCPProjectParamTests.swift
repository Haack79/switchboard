import Foundation
import SwitchboardCore
import Testing

/// The `project` and `no_project` arguments reach sbd as its unchanged `group` and `ungrouped` keys. Each call here
/// must change sbd's state the way the old argument did. Flags holds `member`, Billing holds `outside`, and `loose`
/// is in no project.
@Suite(.blocking(timeLimit: .seconds(120))) struct MCPProjectParamTests: MCPToolServerSuite {
  /// A server for every session, or one scoped to Flags.
  enum ServerKind: CaseIterable, Sendable { case unscoped, scoped }

  func server(_ sbd: Instance, _ s: Scope, _ kind: ServerKind, caller: String? = nil) throws -> MCPClient {
    let env = caller.map { inside($0) } ?? [:]
    switch kind {
    case .unscoped: return try MCPClient(sbd, env: env)
    case .scoped: return try MCPClient(sbd, group: s.group.id, env: env)
    }
  }

  func project(_ sbd: Instance, _ id: String) throws -> GroupSummary? {
    try groupList(sbd).groups.first { $0.id == id }
  }

  func flags(_ s: Scope, _ how: Naming) -> JSON { .string(name(s.group.id, s.group.name, how)) }

  /// The session that runs the server's claude: the Manager for an unscoped server, the Flags chat for a scoped one.
  func pauser(_ sbd: Instance, _ kind: ServerKind) throws -> String {
    try kind == .unscoped ? managerID(sbd) : sbd.chatOf("Flags")
  }

  // MARK: Each tool with `project`

  @Test(arguments: ServerKind.allCases, Naming.allCases)
  func sendToProjectOpensACardForTheNamedProjectsMembers(_ kind: ServerKind, _ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try server(sbd, s, kind, caller: s.loose.id)

    let pending = try mcp.call("send_to_project", ["project": flags(s, how), "text": "Rebase on main."]).decode(
      GroupSend.self)

    #expect(pending.group == s.group.id)
    #expect(pending.targets.map(\.id) == [s.member.id])
    #expect(try sbd.cards().map(\.id) == [try #require(pending.pending)])
  }

  @Test(arguments: Naming.allCases) func removeProjectRemovesOnlyTheNamedProject(_ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd)

    let result = try mcp.call("remove_project", ["project": flags(s, how)])

    #expect(!result.isError, "\(result.text)")
    #expect(result.json?["removed"]?.string == s.group.id, "\(result.text)")
    #expect(try groupList(sbd).groups.map(\.id) == [s.other.id])
    #expect(try sbd.get(s.member.id).group == nil)
    #expect(try sbd.get(s.outside.id).group == s.other.id)
  }

  @Test(arguments: Naming.allCases) func moveToProjectMovesTheSessionsIntoTheNamedProject(_ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd)

    let moved = try mcp.call(
      "move_to_project",
      ["sessions": [.string(s.loose.id)], "project": .string(name(s.other.id, s.other.name, how))]
    ).decode([SessionSummary].self)

    #expect(moved.map(\.group) == [s.other.id])
    #expect(try sbd.get(s.loose.id).group == s.other.id)
    #expect(try sbd.get(s.member.id).group == s.group.id)
  }

  @Test(arguments: ServerKind.allCases) func moveToProjectWithNoProjectMovesTheSessionsOut(_ kind: ServerKind) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try server(sbd, s, kind)

    let moved = try mcp.call("move_to_project", ["sessions": [.string(s.member.id)], "no_project": true]).decode(
      [SessionSummary].self)

    #expect(moved.map(\.group) == [nil])
    #expect(try sbd.get(s.member.id).group == nil)
    #expect(try project(sbd, s.group.id)?.sessions == [])
  }

  @Test(arguments: ServerKind.allCases, Naming.allCases)
  func addProjectNoteNotesTheNamedProject(_ kind: ServerKind, _ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try server(sbd, s, kind)

    let noted = try mcp.call("add_project_note", ["project": flags(s, how), "text": "Ask Ana first."]).decode(
      GroupSummary.self)

    #expect(noted.id == s.group.id)
    #expect(try project(sbd, s.group.id)?.notes.map(\.text) == ["Ask Ana first."])
    #expect(try project(sbd, s.other.id)?.notes.isEmpty == true)
  }

  @Test(arguments: ServerKind.allCases, Naming.allCases)
  func addProjectArtifactLinksTheNamedProject(_ kind: ServerKind, _ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try server(sbd, s, kind)

    let result = try mcp.call("add_project_artifact", ["project": flags(s, how), "url": .string(artifactPageURL)])

    #expect(!result.isError, "\(result.text)")
    #expect(try sbd.groupLinks(s.group.id).map(\.url) == [artifactPageURL])
    #expect(try sbd.groupLinks(s.other.id).isEmpty)
  }

  @Test(arguments: ServerKind.allCases, Naming.allCases)
  func removeProjectArtifactRemovesTheNamedProjectsLink(_ kind: ServerKind, _ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let id = try sbd.addGroupLink(group: s.group.id, url: artifactPageURL, by: .claude)
    let mcp = try server(sbd, s, kind)

    let result = try mcp.call("remove_project_artifact", ["project": flags(s, how), "link": .string(id)])

    #expect(!result.isError, "\(result.text)")
    #expect(try sbd.groupLinks(s.group.id).isEmpty)
  }

  @Test(arguments: ServerKind.allCases, Naming.allCases)
  func pausePausesTheNamedProjectsMembers(_ kind: ServerKind, _ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try server(sbd, s, kind, caller: try pauser(sbd, kind))

    let result = try mcp.call("pause", ["project": flags(s, how)])

    #expect(!result.isError, "\(result.text)")
    #expect(sbd.results(result.json) == [s.member.id: "paused"], "\(result.text)")
    #expect(try sbd.pauseField(s.member.id) != nil)
    #expect(try sbd.pauseField(s.outside.id) == nil)
  }

  @Test(arguments: ServerKind.allCases, Naming.allCases)
  func resumeResumesTheNamedProjectsMembers(_ kind: ServerKind, _ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    try sbd.pauseJSON(s.member.id)
    try sbd.pauseJSON(s.outside.id)
    let mcp = try server(sbd, s, kind, caller: try pauser(sbd, kind))

    let result = try mcp.call("resume", ["project": flags(s, how)])

    #expect(!result.isError, "\(result.text)")
    #expect(try sbd.pauseField(s.member.id) == nil)
    #expect(try sbd.pauseField(s.outside.id) != nil)
  }

  /// The `topup` argument of `add_schedule`, with `project` set to `ref` and `extra` merged in.
  func topup(_ ref: JSON, _ extra: [String: JSON] = [:]) -> JSON {
    let base: [String: JSON] = [
      "project": ref, "repo": "acme/widgets", "target": 2, "template": "Fix {url}: {title}",
      "rubric": "Bugs before features.",
    ]
    return .object(base.merging(extra) { $1 })
  }

  @Test(arguments: Naming.allCases) func addScheduleWithATopupGatesOnTheNamedProject(_ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let op = try OperatorTests().openOperator(sbd)
    let mcp = try MCPClient(sbd)

    let row = try mcp.call(
      "add_schedule", ["session": .string(op.id), "every": "1h", "prompt": "tick", "topup": topup(flags(s, how))]
    ).decode(ScheduleRow.self)

    #expect(row.schedule.gate?.group == s.group.id)
    #expect(try sbd.get(op.id).schedules?.map(\.gate?.group) == [s.group.id])
  }

  /// The server rewrites only an object `topup`. Any other value must reach sbd unchanged and fail, not turn the
  /// call into a plain schedule.
  @Test(arguments: [JSON.string("Flags"), .array([]), .number(1)])
  func aTopupThatIsNotAnObjectStoresNoSchedule(_ topup: JSON) throws {
    let sbd = try Instance()
    _ = try scope(sbd)
    let op = try OperatorTests().openOperator(sbd)
    let mcp = try MCPClient(sbd)

    let result = try mcp.call(
      "add_schedule", ["session": .string(op.id), "every": "1h", "prompt": "tick", "topup": topup])

    #expect(result.isError, "\(result.text)")
    #expect(try sbd.get(op.id).schedules == nil)
  }

  // MARK: The old argument names

  /// A tool that once took `group`, called with only the old key on an unscoped server.
  enum OldGroupCall: String, CaseIterable, Sendable {
    case sendToProject, removeProject, moveToProject, addProjectNote, addProjectArtifact, pause, resume, addSchedule
  }

  /// No MCP argument alias exists (Decision 6), so the old key names no project and the call changes nothing.
  @Test(arguments: OldGroupCall.allCases) func anOldGroupArgumentAloneChangesNothing(_ call: OldGroupCall) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let op = try OperatorTests().openOperator(sbd)
    try sbd.pauseJSON(s.outside.id)
    let before = try groupList(sbd)
    let mcp = try MCPClient(sbd, env: inside(call == .sendToProject ? s.loose.id : managerID(sbd)))
    let (tool, args): (String, [String: JSON]) =
      switch call {
      case .sendToProject: ("send_to_project", ["group": "Flags", "text": "Rebase on main."])
      case .removeProject: ("remove_project", ["group": "Flags"])
      case .moveToProject: ("move_to_project", ["sessions": [.string(s.loose.id)], "group": "Flags"])
      case .addProjectNote: ("add_project_note", ["group": "Flags", "text": "Ask Ana first."])
      case .addProjectArtifact: ("add_project_artifact", ["group": "Flags", "url": .string(artifactPageURL)])
      case .pause: ("pause", ["group": "Flags"])
      case .resume: ("resume", ["group": "Billing"])
      case .addSchedule:
        (
          "add_schedule",
          [
            "session": .string(op.id), "every": "1h", "prompt": "tick",
            "topup": [
              "group": .string(s.group.id), "repo": "acme/widgets", "target": 2, "template": "Fix {url}",
              "rubric": "Bugs first.",
            ],
          ]
        )
      }

    let result = try mcp.call(tool, args)

    #expect(result.isError, "\(result.text)")
    #expect(try groupList(sbd) == before)
    #expect(try sbd.cards().isEmpty)
    #expect(try sbd.pauseField(s.member.id) == nil)
    #expect(try sbd.pauseField(s.outside.id) != nil)
    #expect(try sbd.get(op.id).schedules == nil)
  }

  @Test(arguments: ServerKind.allCases) func anOldUngroupedArgumentAloneMovesNothing(_ kind: ServerKind) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try server(sbd, s, kind)

    let result = try mcp.call("move_to_project", ["sessions": [.string(s.member.id)], "ungrouped": true])

    #expect(result.isError, "\(result.text)")
    #expect(try sbd.get(s.member.id).group == s.group.id)
  }

  /// A scoped server fills in its own project when `project` is missing, so an old `group` key that names another
  /// project must not reach sbd.
  @Test func aScopedNoteWithAnOldGroupArgumentNotesTheScopesProject() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id)

    _ = try mcp.call("add_project_note", ["group": .string(s.other.id), "text": "Ask Ana first."])

    #expect(try project(sbd, s.other.id)?.notes.isEmpty == true)
  }

  @Test func aScopedArtifactWithAnOldGroupArgumentLeavesTheOtherProjectAlone() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id)

    _ = try mcp.call("add_project_artifact", ["group": .string(s.other.id), "url": .string(artifactPageURL)])

    #expect(try sbd.groupLinks(s.other.id).isEmpty)
  }

  @Test func aScopedRemoveArtifactWithAnOldGroupArgumentLeavesTheOtherProjectsLink() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let theirs = try sbd.addGroupLink(group: s.other.id, url: artifactPageURL, by: .claude)
    let mcp = try MCPClient(sbd, group: s.group.id)

    let result = try mcp.call("remove_project_artifact", ["group": .string(s.other.id), "link": .string(theirs)])

    #expect(result.isError, "\(result.text)")
    #expect(try sbd.groupLinks(s.other.id).map(\.id) == [theirs])
  }

  @Test func aScopedSendWithAnOldGroupArgumentTargetsTheScopesProject() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id, env: inside(s.loose.id))

    let result = try mcp.call("send_to_project", ["group": .string(s.other.id), "text": "Rebase on main."])

    let pending = try? result.decode(GroupSend.self)
    #expect(pending == nil || pending?.group == s.group.id, "\(result.text)")
    #expect(!(pending?.targets.map(\.id).contains(s.outside.id) ?? false), "\(result.text)")
  }

  @Test func aScopedPauseWithAnOldGroupArgumentPausesNothing() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id, env: inside(try sbd.chatOf("Flags")))

    let result = try mcp.call("pause", ["group": .string(s.other.id)])

    #expect(result.isError, "\(result.text)")
    #expect(try sbd.pauseField(s.outside.id) == nil)
    #expect(try sbd.pauseField(s.member.id) == nil)
  }

  // MARK: Empty and doubled arguments

  enum EmptyProjectCall: String, CaseIterable, Sendable { case removeProject, pause, addProjectNote }

  @Test(arguments: EmptyProjectCall.allCases) func anEmptyProjectChangesNothing(_ call: EmptyProjectCall) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let before = try groupList(sbd)
    let mcp = try MCPClient(sbd, env: inside(try managerID(sbd)))
    let (tool, args): (String, [String: JSON]) =
      switch call {
      case .removeProject: ("remove_project", ["project": ""])
      case .pause: ("pause", ["project": ""])
      case .addProjectNote: ("add_project_note", ["project": "", "text": "Ask Ana first."])
      }

    let result = try mcp.call(tool, args)

    #expect(result.isError, "\(result.text)")
    #expect(try groupList(sbd) == before)
    #expect(try sbd.pauseField(s.member.id) == nil)
    #expect(try sbd.pauseField(s.outside.id) == nil)
  }

  /// With both keys, `project` decides, and the old `group` key never reaches sbd.
  enum DoubledCall: String, CaseIterable, Sendable {
    case removeProject, moveToProject, moveToNoProject, addProjectNote, pause, addSchedule
  }

  @Test(arguments: DoubledCall.allCases) func projectWinsOverAnOldGroupArgument(_ call: DoubledCall) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let op = try OperatorTests().openOperator(sbd)
    let mcp = try MCPClient(sbd, env: inside(try managerID(sbd)))
    let billingID = JSON.string(s.other.id)
    let flagsID = JSON.string(s.group.id)

    switch call {
    case .removeProject:
      let result = try mcp.call("remove_project", ["project": flagsID, "group": billingID])
      #expect(!result.isError, "\(result.text)")
      #expect(try groupList(sbd).groups.map(\.id) == [s.other.id])
    case .moveToProject:
      let result = try mcp.call(
        "move_to_project", ["sessions": [.string(s.loose.id)], "project": billingID, "group": flagsID])
      #expect(!result.isError, "\(result.text)")
      #expect(try sbd.get(s.loose.id).group == s.other.id)
    case .moveToNoProject:
      let result = try mcp.call(
        "move_to_project", ["sessions": [.string(s.member.id)], "no_project": true, "group": billingID])
      #expect(!result.isError, "\(result.text)")
      #expect(try sbd.get(s.member.id).group == nil)
    case .addProjectNote:
      let result = try mcp.call("add_project_note", ["project": flagsID, "group": billingID, "text": "Ask Ana first."])
      #expect(!result.isError, "\(result.text)")
      #expect(try project(sbd, s.group.id)?.notes.map(\.text) == ["Ask Ana first."])
      #expect(try project(sbd, s.other.id)?.notes.isEmpty == true)
    case .pause:
      let result = try mcp.call("pause", ["project": flagsID, "group": billingID])
      #expect(!result.isError, "\(result.text)")
      #expect(try sbd.pauseField(s.member.id) != nil)
      #expect(try sbd.pauseField(s.outside.id) == nil)
    case .addSchedule:
      let result = try mcp.call(
        "add_schedule",
        ["session": .string(op.id), "every": "1h", "prompt": "tick", "topup": topup(flagsID, ["group": billingID])])
      #expect(!result.isError, "\(result.text)")
      #expect(try result.decode(ScheduleRow.self).schedule.gate?.group == s.group.id)
    }
  }
}
