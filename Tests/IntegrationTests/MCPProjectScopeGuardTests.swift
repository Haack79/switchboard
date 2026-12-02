import Foundation
import SwitchboardCore
import Testing

/// A server scoped to Flags refuses the calls that take a `project` argument naming Billing. MCPScopedToolTests and
/// MCPPauseToolTests cover the other tools that take the argument. The Flags chat runs the server, Flags holds
/// `member`, and Billing holds `outside`. A scoped `move_to_project` is refused whenever `no_project` is missing, and
/// sbd refuses every top-up that a scoped server sends, so each case checks its own refusal text.
@Suite(.blocking(timeLimit: .seconds(120))) struct MCPProjectScopeGuardTests: MCPToolServerSuite {
  /// Each tool that takes `project` and that no other suite covers, with arguments that would act on Billing.
  enum ProjectTool: String, CaseIterable, Sendable {
    case moveToProject = "move_to_project"
    case addSchedule = "add_schedule"

    var refusal: String {
      switch self {
      case .moveToProject: "moves sessions only to"
      case .addSchedule: "can't add or edit a top-up"
      }
    }

    func args(_ s: Scope, billing: JSON) -> [String: JSON] {
      switch self {
      case .moveToProject: ["sessions": [.string(s.member.id)], "project": billing]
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

  @Test(arguments: ProjectTool.allCases)
  func aScopedServerRefusesTheCallsThatTakeAProjectArgument(_ tool: ProjectTool) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let chat = try sbd.chatOf("Flags")
    let before = try groupList(sbd)
    let mcp = try scopedClient(sbd, s, chat: chat)

    let result = try mcp.call(tool.rawValue, tool.args(s, billing: .string(s.other.name)))

    #expect(result.isError, "\(result.text)")
    #expect(result.text.contains(tool.refusal), "\(result.text)")
    #expect(try groupList(sbd) == before)
    #expect(try sbd.get(chat).schedules == nil)
  }
}
