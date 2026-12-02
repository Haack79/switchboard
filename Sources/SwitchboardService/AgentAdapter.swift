import Foundation
import SwitchboardCore

/// What sbd does in each agent's own way for a session: the command that it starts, the account and the hooks that a
/// launch passes, the words of a launch, and the conversation file that sbd reads. `features` lists what else sbd
/// does for the agent. sbd does none of the other features for it.
protocol AgentAdapter {
  var conversation: any Conversation.Type { get }
  var features: Set<AgentFeature> { get }

  /// The command that starts the agent at the session's site.
  func command(for session: Session, in service: Service) -> String
  /// Sets the variables of a local pane's `env` that pick the account in `folder`. Without a folder, the account is
  /// the one that `env` or sbd's own environment picks.
  func env(_ env: inout [String: String], account folder: String?)
  /// Gets sbd's hooks ready for a launch of the session and returns where the launch finds them.
  func installHooks(_ id: String, _ session: Session, in service: Service) throws -> String
  /// The words after the command and the pane's environment of one launch.
  func launch(_ id: String, _ session: Session, _ launch: AgentLaunch, in service: Service) -> LaunchSpec
}

extension AgentAdapter {
  /// The last word of the command, which names the agent's process.
  func program(for session: Session, in service: Service) -> String {
    (command(for: session, in: service) as NSString).lastPathComponent
  }
}

/// What sbd does only for an agent that has it.
enum AgentFeature: CaseIterable {
  /// sbd holds a paste until the prompt box on the screen shows empty.
  case promptBox
  /// sbd types a card's answer into the agent's own dialog once the card's hook closed, and watches the screen for
  /// the dialog to close.
  case dialogTyping
  /// sbd trusts the folders that it made in the account, and raises a card for the trust dialog on the screen.
  case trustDialog
  /// sbd asks the agent which turns sit idle.
  case idleProbe
  /// sbd records the account of a turn that ended in a StopFailure, whose login may have failed.
  case stopFailure
  /// An allow can switch the session to auto mode.
  case autoModeExtra
  /// An allow can apply the request's always-allow rule.
  case alwaysAllowExtra
}

extension AllowExtra {
  /// The feature that an agent needs for an allow to apply the extra.
  var feature: AgentFeature {
    switch self {
    case .autoMode: .autoModeExtra
    case .always: .alwaysAllowExtra
    }
  }
}

/// What sbd decided for one launch of a session's agent, whatever the agent.
struct AgentLaunch {
  var resume: Bool
  /// What `installHooks` returned.
  var hooks: String
  var permissionMode: String?
  var model: String?
  var appendedPrompt: String?
  var prompt: String?
  /// The pane's environment before the agent adds its own variables.
  var env: [String: String]
}

/// Claude Code.
struct ClaudeAdapter: AgentAdapter {
  var conversation: any Conversation.Type { ClaudeTranscript.self }
  var features: Set<AgentFeature> { Set(AgentFeature.allCases) }

  func command(for session: Session, in service: Service) -> String { service.claudeCommand(for: session) }

  func env(_ env: inout [String: String], account folder: String?) {
    if env["CLAUDE_CONFIG_DIR"] == nil, let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] {
      env["CLAUDE_CONFIG_DIR"] = dir
    }
    if let folder { ClaudeAccount(folder: folder).apply(to: &env) }
  }

  /// A local session's settings file runs this build's `sb hook`. A host's file runs the host's shim, and sbd writes
  /// it when it connects to the host.
  func installHooks(_ id: String, _ session: Session, in service: Service) throws -> String {
    guard session.host == nil else { return "\(try service.site(for: session).sbFolder())/claude-settings.json" }
    try service.writeClaudeSettings(id, session)
    return service.home.claudeSettings(id)
  }

  func launch(_ id: String, _ session: Session, _ launch: AgentLaunch, in service: Service) -> LaunchSpec {
    let local = session.host == nil
    let window =
      switch session.kind {
      case .manager: service.config.manager.autoCompactWindow
      case .operator: service.operatorSettings.autoCompactWindow
      case .work, .chat: 0
      }
    return LaunchSpec(
      resume: launch.resume, conversation: session.claudeSessionId, settings: launch.hooks,
      mcpArgs: local ? service.launchMCPArgs(id, session) : [], noChrome: local && session.kind == .operator,
      model: launch.model, claudeArgs: local ? session.launchSettings.args(current: service.config.claudeArgs) : [],
      permissionMode: launch.permissionMode, appendedPrompt: launch.appendedPrompt, prompt: launch.prompt,
      baseEnv: launch.env, autoCompactWindow: window)
  }
}

extension Service {
  /// The adapter of the agent that runs the session. `requireStartable` refuses a session on a Codex account, so
  /// Claude runs every session. It reads no state, so any queue may call it.
  func adapter(for session: Session) -> any AgentAdapter { ClaudeAdapter() }

  /// The last word of the command that starts the session's agent, which names the agent's process.
  func program(for session: Session) -> String { adapter(for: session).program(for: session, in: self) }
}
