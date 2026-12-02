import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// `Service.isOtherClaude` tells whether a claude other than the Claude pane's own sent a hook, from the pid of the
/// `sb hook` that carried it. Only the Claude pane's own claude may move the session to another conversation. A
/// claude that another claude started, or one that runs in the session's shell pane, inherits SB_SESSION_ID too, and
/// sbd drops its hooks.
@Suite struct HookSenderTests {
  static let tmux = 10
  static let claudePaneShell = 100
  static let paneClaude = 101
  static let shellPane = 200

  /// launchd, the tmux server, the Claude pane's shell with the pane's claude under it, and the shell pane.
  static let panes = [
    "1 0 1 /sbin/launchd",
    "\(tmux) 1 \(tmux) /opt/homebrew/bin/tmux -S /tmp/sbt/tmux.sock new-session -d",
    "\(claudePaneShell) \(tmux) \(claudePaneShell) /bin/zsh -c source \"$SB_HOME/sessions/swb_a/claude.sh\"",
    "\(paneClaude) \(claudePaneShell) \(claudePaneShell) /Users/x/.local/bin/claude --session-id 1111 --settings /x/s.json",
    "\(shellPane) \(tmux) \(shellPane) /bin/zsh -l",
  ]

  struct Case: CustomTestStringConvertible, Sendable {
    let name: String
    /// Rows after the panes, as `ps -o pid,ppid,pgid,command` prints them.
    let rows: [String]
    let peer: Int
    var base = HookSenderTests.panes
    var program = "claude"
    var shellPane: Int? = HookSenderTests.shellPane
    var testDescription: String { name }
  }

  static let paneClaudeCases: [Case] = [
    Case(
      name: "sb under sh under the pane's claude",
      rows: ["102 \(paneClaude) 102 /bin/sh -c /x/bin/sb hook", "103 102 102 /x/bin/sb hook"], peer: 103),
    Case(name: "sb directly under the pane's claude", rows: ["103 \(paneClaude) 103 /x/bin/sb hook"], peer: 103),
    Case(
      name: "sb under a forked copy of the pane's claude, as a bash command substitution forks one",
      rows: [
        "105 \(paneClaude) \(claudePaneShell) /Users/x/.local/bin/claude --session-id 1111 --settings /x/s.json",
        "106 105 \(claudePaneShell) /bin/sh -c /x/bin/sb hook", "107 106 \(claudePaneShell) /x/bin/sb hook",
      ],
      peer: 107),
    Case(
      name: "a session with no shell pane",
      rows: ["102 \(paneClaude) 102 /bin/sh -c /x/bin/sb hook", "103 102 102 /x/bin/sb hook"], peer: 103,
      shellPane: nil),
    Case(
      name: "the pane's claude in interpreter form",
      rows: [
        "\(paneClaude) \(claudePaneShell) \(claudePaneShell) node /opt/homebrew/lib/claude --session-id 1111",
        "102 \(paneClaude) 102 /bin/sh -c /x/bin/sb hook", "103 102 102 /x/bin/sb hook",
      ],
      peer: 103, base: Array(panes.prefix(3)) + [panes[4]]),
    Case(
      name: "the test stub as the pane's claude",
      rows: [
        "\(paneClaude) \(claudePaneShell) \(claudePaneShell) /bin/bash /repo/Tests/IntegrationTests/Fixtures/claude-stub --settings /x/s.json",
        "102 \(paneClaude) 102 /bin/sh -c /x/bin/sb hook", "103 102 102 /x/bin/sb hook",
      ],
      peer: 103, base: Array(panes.prefix(3)) + [panes[4]], program: "claude-stub"),
    Case(
      name: "a process that names claude only in its second word, between sb and the pane's claude",
      rows: ["102 \(paneClaude) 102 /usr/bin/less /tmp/claude", "103 102 102 /x/bin/sb hook"], peer: 103),
  ]

  @Test(arguments: paneClaudeCases) func thePanesOwnClaudeIsNotAnOtherClaude(_ c: Case) {
    #expect(!Service.isOtherClaude(peer: c.peer, in: table(c), program: c.program, shellPane: c.shellPane))
  }

  static let otherClaudeCases: [Case] = [
    Case(
      name: "a claude that the Bash tool of the pane's claude started",
      rows: [
        "110 \(paneClaude) 110 /bin/bash -c claude -p hi", "111 110 110 /Users/x/.local/bin/claude -p hi",
        "112 111 110 /bin/sh -c /x/bin/sb hook", "113 112 110 /x/bin/sb hook",
      ],
      peer: 113),
    Case(
      name: "a child claude with the pane's claude's command line, with a shell between them",
      rows: [
        "110 \(paneClaude) 110 /bin/bash -c claude",
        "111 110 110 /Users/x/.local/bin/claude --session-id 1111 --settings /x/s.json",
        "113 111 111 /x/bin/sb hook",
      ],
      peer: 113),
    Case(
      name: "a child claude with sb directly under it",
      rows: ["111 \(paneClaude) 111 /Users/x/.local/bin/claude -p hi", "113 111 111 /x/bin/sb hook"], peer: 113),
    Case(
      name: "a grandchild claude",
      rows: [
        "111 \(paneClaude) 111 /Users/x/.local/bin/claude -p one", "120 111 120 /bin/bash -c claude -p two",
        "121 120 120 /Users/x/.local/bin/claude -p two", "122 121 120 /x/bin/sb hook",
      ],
      peer: 122),
    Case(
      name: "a child claude in interpreter form",
      rows: [
        "110 \(paneClaude) 110 /bin/bash -c claude -p hi", "111 110 110 node /opt/homebrew/lib/claude -p hi",
        "112 111 110 /bin/sh -c /x/bin/sb hook", "113 112 110 /x/bin/sb hook",
      ],
      peer: 113),
    Case(
      name: "a nested test stub under the test stub",
      rows: [
        "\(paneClaude) \(claudePaneShell) \(claudePaneShell) /bin/bash /repo/Tests/IntegrationTests/Fixtures/claude-stub --settings /x/s.json",
        "110 \(paneClaude) 110 sh /tmp/sbt/nested.sh", "111 110 110 /bin/sh /tmp/sbt/nested/claude-stub",
        "112 111 110 /tmp/sbt/bin/sb hook",
      ],
      peer: 112, base: Array(panes.prefix(3)) + [panes[4]], program: "claude-stub"),
    Case(
      name: "a claude in the shell pane's shell",
      rows: [
        "210 \(shellPane) 210 /Users/x/.local/bin/claude", "211 210 211 /bin/sh -c /x/bin/sb hook",
        "212 211 211 /x/bin/sb hook",
      ],
      peer: 212),
    Case(
      name: "a claude below another shell in the shell pane",
      rows: [
        "205 \(shellPane) 205 /bin/bash", "210 205 210 /Users/x/.local/bin/claude",
        "212 210 210 /x/bin/sb hook",
      ],
      peer: 212),
    Case(
      name: "a claude that the shell pane runs as its own process",
      rows: ["212 \(shellPane) 212 /x/bin/sb hook"], peer: 212,
      base: Array(panes.prefix(4)) + ["\(shellPane) \(tmux) \(shellPane) /Users/x/.local/bin/claude"]),
  ]

  @Test(arguments: otherClaudeCases) func anyOtherClaudeIsAnOtherClaude(_ c: Case) {
    #expect(Service.isOtherClaude(peer: c.peer, in: table(c), program: c.program, shellPane: c.shellPane))
  }

  static let unknownCases: [Case] = [
    Case(
      name: "sb with no claude above it",
      rows: ["400 1 400 /usr/sbin/cron", "401 400 400 /bin/sh -c /x/bin/sb hook", "402 401 400 /x/bin/sb hook"],
      peer: 402),
    Case(
      name: "sb in the shell pane with no claude above it",
      rows: ["211 \(shellPane) 211 /bin/sh -c /x/bin/sb hook", "212 211 211 /x/bin/sb hook"], peer: 212),
    Case(name: "a peer that the table does not list", rows: [], peer: 999),
    Case(name: "a peer whose parent the table does not list", rows: ["500 99999 500 /x/bin/sb hook"], peer: 500),
    Case(
      name: "a claude that is not the program",
      rows: ["102 \(paneClaude) 102 /bin/sh -c /x/bin/sb hook", "103 102 102 /x/bin/sb hook"], peer: 103,
      program: "claude-stub"),
  ]

  @Test(arguments: unknownCases) func aPeerWithNoClaudeAboveItIsNotAnOtherClaude(_ c: Case) {
    #expect(!Service.isOtherClaude(peer: c.peer, in: table(c), program: c.program, shellPane: c.shellPane))
  }

  @Test(.timeLimit(.minutes(1))) func aParentCycleWithNoClaudeEnds() {
    let table = ProcessTable.parse(
      ["600 601 600 /bin/sh", "601 600 600 /bin/sh", "602 600 600 /x/bin/sb hook"].joined(separator: "\n"))

    #expect(!Service.isOtherClaude(peer: 602, in: table, program: "claude", shellPane: nil))
  }

  private func table(_ c: Case) -> ProcessTable { ProcessTable.parse((c.base + c.rows).joined(separator: "\n")) }
}
