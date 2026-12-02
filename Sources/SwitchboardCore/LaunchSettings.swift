import Foundation

/// config.json's `env` and `claudeArgs` as they were when a local session first started. `env` holds the values as
/// config.json wrote them, before sbd expands a `~`.
public struct LaunchSettings: Codable, Equatable, Sendable {
  public var env: [String: String]
  public var claudeArgs: [String]

  public init(env: [String: String], claudeArgs: [String]) {
    self.env = env
    self.claudeArgs = claudeArgs
  }

  /// The current env plus each saved key that the current env lacks. A key that the current env has keeps its
  /// current value, whatever that value is. A saved key in `PaneEnvironment.fallsBack` stays out, so the pane gets
  /// sbd's or a terminal's value once config.env drops it.
  public func merged(env current: [String: String]) -> [String: String] {
    current.merging(env.filter { !PaneEnvironment.fallsBack.contains($0.key) }) { current, _ in current }
  }

  /// The saved claudeArgs, which replace the current list, because a list of flags and values can't be merged.
  public func args(current: [String]) -> [String] { claudeArgs }
}

extension Optional where Wrapped == LaunchSettings {
  /// `current` unchanged without a snapshot.
  public func merged(env current: [String: String]) -> [String: String] {
    self?.merged(env: current) ?? current
  }

  /// `current` unchanged without a snapshot.
  public func args(current: [String]) -> [String] { self?.args(current: current) ?? current }
}

/// The variables that a local pane gets from somewhere other than config.env when config.env lacks them.
public enum PaneEnvironment {
  /// The variables that panes get from sbd's own environment.
  public static let inherited = ["HOME", "USER", "LOGNAME", "LANG", "TMPDIR", "SSH_AUTH_SOCK"]

  /// tmux's default `update-environment` list, which sbd's tmux.conf leaves as it is. tmux copies these variables
  /// from each terminal that attaches.
  static let copiedFromTerminals = [
    "DISPLAY", "KRB5CCNAME", "MSYSTEM", "SSH_ASKPASS", "SSH_AUTH_SOCK", "SSH_AGENT_PID", "SSH_CONNECTION",
    "WAYLAND_DISPLAY", "WINDOWID", "XAUTHORITY", "XDG_CURRENT_DESKTOP", "XDG_SESSION_DESKTOP", "XDG_SESSION_TYPE",
  ]

  /// The variables that a launch never takes from a session's saved launch settings.
  public static let fallsBack = Set(inherited + copiedFromTerminals)
}
