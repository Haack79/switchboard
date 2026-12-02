import Foundation
import SwitchboardCore

/// What sbd does in each agent's own way for a session: the command that it starts, the account and the hooks that a
/// launch passes, the words of a launch, the conversation file that sbd reads, and a held permission request's
/// answer. `features` lists what else sbd does for the agent. sbd does none of the other features for it.
protocol AgentAdapter {
  var conversation: any Conversation.Type { get }
  var features: Set<AgentFeature> { get }

  /// The command that starts the agent at the session's site.
  func command(for session: Session, in service: Service) -> String
  /// Sets the variables of a local pane's `env` that pick the account in `folder`. Without a folder, the account is
  /// the one that `env` or sbd's own environment picks.
  func env(_ env: inout [String: String], account folder: String?)
  /// Gets sbd's hooks ready for a launch of the session, and returns the words after the command and the pane's
  /// environment of the launch.
  func launch(_ id: String, _ session: Session, _ launch: AgentLaunch, in service: Service) throws -> LaunchSpec
  /// What a held PermissionRequest hook prints for the decision.
  func hookOutput(_ decision: Decision) -> JSON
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
  /// A message can carry images.
  case images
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

  /// The settings file that the launch passes. A local session's file runs this build's `sb hook`. A host's file
  /// runs the host's shim, and sbd writes it when it connects to the host.
  private func installHooks(_ id: String, _ session: Session, in service: Service) throws -> String {
    guard session.host == nil else { return "\(try service.site(for: session).sbFolder())/claude-settings.json" }
    try service.writeClaudeSettings(id, session)
    return service.home.claudeSettings(id)
  }

  func launch(_ id: String, _ session: Session, _ launch: AgentLaunch, in service: Service) throws -> LaunchSpec {
    let settings = try installHooks(id, session, in: service)
    let local = session.host == nil
    let window =
      switch session.kind {
      case .manager: service.config.manager.autoCompactWindow
      case .operator: service.operatorSettings.autoCompactWindow
      case .work, .chat: 0
      }
    return LaunchSpec(
      resume: launch.resume, conversation: session.claudeSessionId, settings: settings,
      mcpArgs: local ? service.launchMCPArgs(id, session) : [], noChrome: local && session.kind == .operator,
      model: launch.model, claudeArgs: local ? session.launchSettings.args(current: service.config.claudeArgs) : [],
      permissionMode: launch.permissionMode, appendedPrompt: launch.appendedPrompt, prompt: launch.prompt,
      baseEnv: launch.env, autoCompactWindow: window)
  }

  func hookOutput(_ decision: Decision) -> JSON { decision.hookOutput }
}

/// OpenAI's Codex CLI, which runs only on this Mac. sbd passes its hooks and their trust with `-c` words, so
/// nothing is written to the account's files. Codex has none of the `AgentFeature`s.
struct CodexAdapter: AgentAdapter {
  var conversation: any Conversation.Type { CodexRollout.self }
  var features: Set<AgentFeature> { [] }

  func command(for session: Session, in service: Service) -> String { service.config.codex }

  /// The pane gets no Claude variable, so a claude that the model runs uses its own default account, and `sb`
  /// doesn't take the model's shell for Claude Code's.
  func env(_ env: inout [String: String], account folder: String?) {
    env["CLAUDE_CONFIG_DIR"] = nil
    env["CLAUDECODE"] = nil
    if let folder { CodexAccount(folder: folder).apply(to: &env) }
  }

  /// A resume opens the thread that SessionStart or the thread scan reported. Auto mode hands each permission
  /// request to Codex's reviewer.
  func launch(_ id: String, _ session: Session, _ launch: AgentLaunch, in service: Service) throws -> LaunchSpec {
    let words = CodexLaunch(
      thread: launch.resume ? session.claudeSessionId : nil, hookCommand: service.hookCommand,
      project: service.codexProject(session), socket: service.home.socket,
      reviewer: launch.permissionMode == PermissionMode.auto, instructions: launch.appendedPrompt, model: launch.model,
      prompt: launch.prompt
    ).words
    return LaunchSpec(args: words, env: launch.env)
  }

  /// Codex fails a hook whose decision has any key besides `behavior` and `message`.
  func hookOutput(_ decision: Decision) -> JSON {
    var fields: [String: JSON]
    switch decision {
    case .allow: fields = ["behavior": "allow"]
    case .deny(let message):
      fields = ["behavior": "deny"]
      if let message { fields["message"] = .string(message) }
    }
    return ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": .object(fields)]]
  }
}

extension Service {
  /// The adapter of the agent that runs the session, which the session stored when sbd created it. It reads no
  /// state, so any queue may call it.
  func adapter(for session: Session) -> any AgentAdapter {
    session.agent == .codex ? CodexAdapter() : ClaudeAdapter()
  }

  /// The last word of the command that starts the session's agent, which names the agent's process.
  func program(for session: Session) -> String { adapter(for: session).program(for: session, in: self) }
}
