import Foundation
import SwitchboardCore
import Testing

/// A server scoped to Flags refuses a `project` argument that names Billing, however it names it, for every tool
/// that takes the argument. The Flags chat runs the server, Flags holds `member`, and Billing holds `outside`.
@Suite(.blocking(timeLimit: .seconds(120))) struct MCPProjectScopeGuardTests: MCPToolServerSuite {
  /// Each tool that takes `project`, with arguments that would act on Billing.
  enum ProjectTool: String, CaseIterable, Sendable {
    case sendToProject = "send_to_project"
    case moveToProject = "move_to_project"
    case addProjectNote = "add_project_note"
    case addProjectArtifact = "add_project_artifact"
    case removeProjectArtifact = "remove_project_artifact"
    case pause
    case resume
    case addSchedule = "add_schedule"

    func args(_ s: Scope, billing: JSON, link: String) -> [String: JSON] {
      switch self {
      case .sendToProject: ["project": billing, "text": "Rebase on main."]
      case .moveToProject: ["sessions": [.string(s.member.id)], "project": billing]
      case .addProjectNote: ["project": billing, "text": "Ask Ana first."]
      case .addProjectArtifact: ["project": billing, "url": "https://claude.ai/artifact/BillingPage"]
      case .removeProjectArtifact: ["project": billing, "link": .string(link)]
      case .pause: ["project": billing]
      case .resume: ["project": billing]
      case .addSchedule:
        [
          "every": "1h", "prompt": "tick",
          "topup": [
            "project": billing, "repo": "acme/widgets", "target": 2, "template": "Fix {url}: {title}",
            "rubric": "Bugs before features.",
          ],
        ]
      }
    }
  }

  @Test(arguments: ProjectTool.allCases, Naming.allCases)
  func aScopedServerRefusesAProjectArgumentThatNamesAnotherProject(_ tool: ProjectTool, _ how: Naming) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let chat = try sbd.chatOf("Flags")
    let link = try sbd.addGroupLink(group: s.other.id, url: artifactPageURL, by: .claude)
    if tool == .resume { try sbd.pauseJSON(s.outside.id) }
    let before = try groupList(sbd)
    let mcp = try scopedClient(sbd, s, chat: chat)
    let billing = JSON.string(name(s.other.id, s.other.name, how))

    let result = try mcp.call(tool.rawValue, tool.args(s, billing: billing, link: link))

    #expect(result.isError, "\(result.text)")
    #expect(!result.text.contains("no tool"), "\(result.text)")
    #expect(try groupList(sbd) == before)
    #expect(try sbd.cards().isEmpty)
    #expect(try (sbd.pauseField(s.outside.id) != nil) == (tool == .resume))
    #expect(try sbd.pauseField(s.member.id) == nil)
    #expect(try sbd.get(chat).schedules == nil)
  }
}
