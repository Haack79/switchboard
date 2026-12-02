import Foundation
import SwitchboardCore
import Testing

/// `sb project …`, `--project`, and `--no-project`, and the old spellings `sb group …`, `--group`, and
/// `--ungrouped`. sb reads each old spelling as an alias of its new name. An alias gives the same result as the new
/// name and writes nothing to stderr. An argument that sb reads as literal text, or as the value of another flag,
/// stays as typed. `Args.init` maps every alias in one place, so only `ls` and `mcp-server` check both spellings,
/// and each other command runs with `--project`.
@Suite(.blocking(timeLimit: .seconds(180))) struct ProjectCLIAliasTests {
  /// The two spellings of the valued flag that names a project.
  static let projectFlags = ["--group", "--project"]
  /// The two spellings of the switch that means no project.
  static let noProjectFlags = ["--ungrouped", "--no-project"]
  /// The words that each start the project commands.
  static let commandWords = ["group", "groups", "project", "projects"]

  /// Runs sb, and returns its stdout. It throws when sb fails, and records an issue when sb writes to stderr.
  @discardableResult
  func quiet(_ sbd: Instance, _ args: [String], env: [String: String] = [:]) throws -> String {
    let r = try sbd.run(args, env: env)
    let command = "sb \(args.joined(separator: " "))"
    guard r.status == 0 else { throw TestError(description: "\(command) failed: \(r.stderr)") }
    #expect(r.stderr.isEmpty, "\(command) wrote to stderr: \(r.stderr)")
    return r.stdout
  }

  /// Alpha holds `a`, Beta holds `b`, and `loose` is in no project.
  struct Two {
    let sbd: Instance
    let alpha: GroupSummary
    let beta: GroupSummary
    let a: SessionSummary
    let b: SessionSummary
    let loose: SessionSummary

    /// The fixture's names by session id.
    var names: [String: String] { [a.id: "a", b.id: "b", loose.id: "loose"] }
  }

  func two() throws -> Two {
    let sbd = try Instance()
    let a = try sbd.new(name: "pa-a")
    let b = try sbd.new(name: "pa-b")
    let loose = try sbd.new(name: "pa-loose")
    let alpha = try addGroup(sbd, "Alpha", a.id)
    let beta = try addGroup(sbd, "Beta", b.id)
    return Two(sbd: sbd, alpha: alpha, beta: beta, a: a, b: b, loose: loose)
  }

  /// The fixture's names that `sb ls --json <args>` lists. A session the fixture didn't make is left out.
  func listed(_ t: Two, _ args: [String]) throws -> Set<String> {
    Set(try decode([SessionSummary].self, quiet(t.sbd, ["ls", "--json"] + args)).compactMap { t.names[$0.id] })
  }

  // MARK: ls

  @Test func lsReadsEachSpellingOfTheProjectFilters() throws {
    let t = try two()
    let cases: [([String], Set<String>)] = [
      (["--project", "Alpha"], ["a"]),
      (["--group", "Alpha"], ["a"]),
      (["--project", t.alpha.id], ["a"]),
      (["--group", t.alpha.id], ["a"]),
      (["--project", "Alpha,Beta"], ["a", "b"]),
      (["--project", "Alpha", "--project", "Beta"], ["a", "b"]),
      (["--project", "Alpha", "--group", "Beta"], ["a", "b"]),
      (["--group", "Alpha", "--project", "Beta"], ["a", "b"]),
      (["--no-project"], ["loose"]),
      (["--ungrouped"], ["loose"]),
      (["--project", "Alpha", "--no-project"], ["a", "loose"]),
      (["--group", "Alpha", "--no-project"], ["a", "loose"]),
      (["--project", "Alpha", "--ungrouped"], ["a", "loose"]),
    ]

    for (args, names) in cases {
      let command = "sb ls --json \(args.joined(separator: " "))"
      do {
        #expect(try listed(t, args) == names, "\(command)")
      } catch {
        Issue.record("\(command): \(error)")
      }
    }
  }

  @Test func lsWithAnUnknownProjectExitsNonZero() throws {
    let t = try two()

    for flag in Self.projectFlags {
      do {
        let r = try t.sbd.run(["ls", "--json", flag, "Nope"])
        #expect(r.status != 0, "\(flag): \(r.stdout)")
      } catch {
        Issue.record("\(flag): \(error)")
      }
    }
  }

  // MARK: Command words

  @Test func everyCommandWordListsAndShowsTheSameProjects() throws {
    let t = try two()

    let texts = try Self.commandWords.map { try quiet(t.sbd, [$0, "ls"]) }
    let jsons = try Self.commandWords.map { try quiet(t.sbd, [$0, "ls", "--json"]) }
    let bare = try Self.commandWords.map { try quiet(t.sbd, [$0]) }
    let shown = try Self.commandWords.map { try quiet(t.sbd, [$0, "show", t.alpha.id]) }
    let shownJSON = try Self.commandWords.map { try quiet(t.sbd, [$0, "show", "--json", t.alpha.id]) }

    #expect(Set(texts).count == 1, "\(texts)")
    #expect(Set(jsons).count == 1, "\(jsons)")
    #expect(Set(bare) == Set(texts), "\(bare)")
    #expect(Set(shown).count == 1, "\(shown)")
    #expect(Set(shownJSON).count == 1, "\(shownJSON)")
    #expect(try decode(GroupSummary.self, shownJSON[2]).id == t.alpha.id)
  }

  @Test func projectLsNamesTheLastRowNoProject() throws {
    let t = try two()

    let text = try quiet(t.sbd, ["project", "ls"])

    #expect(text.contains(BoardRows.ungroupedTitle), "\(text)")
    #expect(BoardRows.ungroupedTitle == "No Project")
    #expect(!text.contains("Ungrouped"), "\(text)")
  }

  @Test func anUnknownSubcommandPrintsTheProjectUsage() throws {
    let sbd = try Instance()

    for word in Self.commandWords {
      do {
        let r = try sbd.run([word, "bogus"])
        #expect(r.status != 0, "\(word)")
        #expect(r.stderr.contains("sb project"), "\(word): \(r.stderr)")
        #expect(!r.stderr.lowercased().contains("group"), "\(word): \(r.stderr)")
      } catch {
        Issue.record("\(word): \(error)")
      }
    }
  }

  // MARK: project move

  @Test func projectMoveMovesTheSessionIntoTheProject() throws {
    let t = try two()

    let moved = try decode(
      [SessionSummary].self, quiet(t.sbd, ["project", "move", "--json", t.loose.id, "--to", "Alpha"]))

    #expect(moved.map(\.group) == [t.alpha.id])
    #expect(try t.sbd.get(t.loose.id).group == t.alpha.id)
  }

  @Test func moveWithNoProjectTakesTheSessionOutOfItsProject() throws {
    let t = try two()

    let moved = try decode([SessionSummary].self, quiet(t.sbd, ["project", "move", "--json", t.a.id, "--no-project"]))

    #expect(moved.map(\.id) == [t.a.id])
    #expect(moved.map(\.group) == [nil])
    #expect(try t.sbd.get(t.a.id).group == nil)
  }

  // MARK: new

  @Test func newWithAProjectFlagJoinsTheProject() throws {
    let t = try two()

    let s = try decode(
      SessionSummary.self, quiet(t.sbd, ["new", "--json", "--project", "Alpha", "--name", "n", t.sbd.work]))

    #expect(s.group == t.alpha.id)
    #expect(try t.sbd.get(s.id).group == t.alpha.id)
  }

  /// The Operator's stored commands put the old flag after the folder, as `sb new <folder> --group <id>`.
  @Test func newWithAGroupFlagAfterTheFolderJoinsTheProject() throws {
    let t = try two()

    let s = try decode(SessionSummary.self, quiet(t.sbd, ["new", t.sbd.work, "--group", t.alpha.id, "--json"]))

    #expect(s.group == t.alpha.id)
  }

  /// Both spellings land in one list in the order given, and the last value wins, as a repeated flag's does.
  @Test func newWithBothSpellingsJoinsTheLastProjectNamed() throws {
    let t = try two()
    let cases: [([String], String)] = [
      (["--group", "Alpha", "--project", "Beta"], t.beta.id),
      (["--project", "Alpha", "--group", "Beta"], t.beta.id),
      (["--project", "Beta", "--group", "Alpha"], t.alpha.id),
      (["--group", "Beta", "--project", "Alpha"], t.alpha.id),
    ]

    for (flags, expected) in cases {
      let command = "sb new --json \(flags.joined(separator: " "))"
      do {
        let s = try decode(SessionSummary.self, quiet(t.sbd, ["new", "--json"] + flags + [t.sbd.work]))
        #expect(s.group == expected, "\(command)")
      } catch {
        Issue.record("\(command): \(error)")
      }
    }
  }

  @Test func newWithAnUnknownProjectExitsNonZeroAndStartsNothing() throws {
    let sbd = try Instance()
    let before = try sbd.client.sessions().count

    let r = try sbd.run(["new", "--json", "--project", "Nope", sbd.work])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(try sbd.client.sessions().count == before)
  }

  // MARK: send

  @Test func sendWithAProjectFlagSendsToEachMember() throws {
    let sbd = try Instance()
    let a = try sbd.new(name: "alpha")
    let b = try sbd.new(name: "bravo")
    let outside = try sbd.new(name: "outside")
    _ = try addGroup(sbd, "Flags", a.id, b.id)

    let result = try decode(
      GroupSend.self, quiet(sbd, ["send", "--json", "--project", "Flags", "--yes", "Rebase on main."]))

    #expect(result.sent)
    #expect(Set(result.targets.map(\.id)) == [a.id, b.id])
    #expect(try sent(sbd, a.id) == ["Rebase on main."])
    #expect(try sent(sbd, b.id) == ["Rebase on main."])
    #expect(try sent(sbd, outside.id).isEmpty)
  }

  // MARK: pause and resume

  @Test func pauseWithAProjectFlagPausesEachMember() throws {
    let sbd = try Instance()
    let live = try sbd.liveIdle("busy")
    let g = try sbd.addGroup("Flags", [live.id])

    let report = try #require(JSON.parse(try quiet(sbd, ["pause", "--project", "Flags", "--reason", "x", "--json"])))

    #expect(report["group"]?.string == g.id, "\(report.text)")
    #expect(sbd.results(report) == [live.id: "paused"], "\(report.text)")
    try sbd.waitForPausedExit(live.id)
    #expect(try sbd.get(live.id).reason == "Paused by you: x")
  }

  @Test func resumeWithAProjectFlagResumesEachPausedMember() throws {
    let sbd = try Instance()
    let paused = try sbd.pausedStopped("held")
    let g = try sbd.addGroup("Flags", [paused.id])

    let report = try #require(JSON.parse(try quiet(sbd, ["resume", "--project", "Flags", "--json"])))

    #expect(report["group"]?.string == g.id, "\(report.text)")
    #expect(Set(sbd.results(report).keys) == [paused.id], "\(report.text)")
    #expect(try sbd.pauseField(paused.id) == nil)
  }

  @Test func aPauseWithBothASessionAndAProjectFlagIsRefused() throws {
    let sbd = try Instance()
    let live = try sbd.liveIdle("busy")
    _ = try sbd.addGroup("Flags", [live.id])

    let r = try sbd.run(["pause", live.id, "--project", "Flags", "--json"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(try sbd.pauseField(live.id) == nil)
  }

  /// `--keep-waiting` changes only the answer of a pause, so it refuses every other `pause` flag. The refusal names the
  /// new flag even when the command line gives the old one.
  @Test func keepWaitingRefusesAGroupFlagNamingTheProjectFlag() throws {
    let sbd = try Instance()
    let s = try sbd.new(name: "held")
    _ = try sbd.addGroup("Flags", [s.id])

    let r = try sbd.run(["pause", s.id, "--keep-waiting", "--group", "Flags"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains("doesn't go with --project"), "\(r.stderr)")
  }

  // MARK: schedule --topup

  let topup = TopupGateTests()

  /// `sb schedule <op> --every 30m --topup [--project Queue] --repo … --target 1 --template-file … --rubric-file …
  /// --json`.
  func topupArgs(_ op: String, _ files: TopupGateTests.GateFiles, project: Bool) -> [String] {
    let project = project ? ["--project", TopupGateTests.groupName] : []
    return ["schedule", op, "--every", "30m", "--topup"] + project + [
      "--repo", TopupGateTests.repo, "--target", "1", "--template-file", files.template, "--rubric-file",
      files.rubric, TopupGateTests.prompt, "--json",
    ]
  }

  @Test func aTopupWithAProjectFlagStoresTheProjectsIdInItsGate() throws {
    let sbd = try Instance()
    let g = try topup.addGroup(sbd)
    let op = try topup.operatorHelpers.openOperator(sbd)

    let row = try JSONCoding.decode(
      ScheduleRow.self, from: quiet(sbd, topupArgs(op.id, try topup.gateFiles(sbd), project: true)))

    #expect(row.schedule.gate?.group == g.id, "\(row.schedule)")
  }

  @Test func aTopupWithoutAProjectFailsNamingTheProjectFlag() throws {
    let sbd = try Instance()
    _ = try topup.addGroup(sbd)
    let op = try topup.operatorHelpers.openOperator(sbd)

    let r = try sbd.run(topupArgs(op.id, try topup.gateFiles(sbd), project: false))

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains("--project"), Comment(rawValue: r.stderr))
    #expect(try sbd.get(op.id).schedules == nil)
  }

  /// Without `--topup`, sb would otherwise drop the flag or join its value to the prompt of a plain schedule.
  @Test func aProjectFlagWithoutTopupFails() throws {
    let sbd = try Instance()
    _ = try topup.addGroup(sbd)
    let op = try topup.operatorHelpers.openOperator(sbd)

    let r = try sbd.run(
      ["schedule", op.id, "--every", "30m", "--project", TopupGateTests.groupName, TopupGateTests.prompt, "--json"])

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(try sbd.get(op.id).schedules == nil)
  }

  // MARK: plan

  /// A GitHub-backed sbd with the project Flags and a plan file that names no PR.
  func planned() throws -> (github: FakeGitHub, sbd: Instance, flags: GroupSummary) {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let flags = try sbd.addGroup("Flags")
    try sbd.writePlan(sbd.planFile, "# Flag evaluations\n\nNo work yet.\n")
    return (github, sbd, flags)
  }

  @Test func planAttachWithAProjectFlagGivesThePlanToTheProject() throws {
    let (_, sbd, flags) = try planned()

    let out = try quiet(sbd, ["plan", "attach", "--json", sbd.planFile, "--project", "Flags"])

    let id = try #require(JSON.parse(out)?["id"]?.string, "\(out)")
    #expect(try sbd.plan(id).group == flags.id)
  }

  @Test func planLsWithAProjectFlagListsOnlyThatProjectsPlans() throws {
    let (_, sbd, _) = try planned()
    let s = try sbd.new(name: "owner")
    let onProject = try sbd.attachPlan(sbd.planFile, group: "Flags")
    _ = try sbd.attachPlan(sbd.planFile, session: s.id)

    let out = try quiet(sbd, ["plan", "ls", "--json", "--project", "Flags"])

    #expect(try #require(JSON.parse(out)?.array).compactMap { $0["id"]?.string } == [onProject])
  }

  @Test func planProposalsWithAProjectFlagReadsThatProject() throws {
    let (_, sbd, _) = try planned()
    _ = try sbd.attachPlan(sbd.planFile, group: "Flags")

    let known = try quiet(sbd, ["plan", "proposals", "--json", "--project", "Flags"])
    let unknown = try sbd.run(["plan", "proposals", "--json", "--project", "Nope"])

    #expect(JSON.parse(known)?.array != nil, "\(known)")
    #expect(unknown.status != 0, "\(unknown.stdout)")
  }

  // MARK: docket

  @Test func docketWithAProjectFlagPutsTheReviewInTheProject() throws {
    let docket = try DocketHome()
    let sbd = try Instance(config: docket.config)
    let flags = try addGroup(sbd, "Flags")

    let s = try decode(SessionSummary.self, quiet(sbd, ["docket", "--json", "--project", "Flags", "o/r#1"]))

    #expect(s.group == flags.id)
  }

  @Test func docketWithAnUnknownProjectIsRefusedBeforeDocketRuns() throws {
    let docket = try DocketHome()
    let sbd = try Instance(config: docket.config)

    let r = try sbd.run(["docket", "--json", "--project", "nosuch", "o/r#1"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(docket.calls().isEmpty)
  }

  // MARK: mcp-server

  /// `sb mcp-server [<flag> <project>]` against the instance's sbd.
  func server(_ sbd: Instance, _ scope: [String]) throws -> MCPClient {
    try MCPClient(command: "\(Instance.bin)/sb", args: ["mcp-server"] + scope, env: sbd.environment())
  }

  /// A running project chat's claude respawns its server from the stored `mcp-server --group <id>`, so that
  /// spelling must give a scoped server too.
  @Test func aServerWithAProjectFlagIsScopedToTheProject() throws {
    let t = try two()
    let all = Set(try server(t.sbd, []).toolNames())
    let expected = all.subtracting(MCPToolServerTests.unscopedOnly).subtracting(MCPToolServerTests.managerOnly)
    #expect(MCPToolServerTests.unscopedOnly.isSubset(of: all))

    for flag in Self.projectFlags {
      do {
        let mcp = try server(t.sbd, [flag, t.alpha.id])
        let scoped = Set(try mcp.toolNames())
        let list = try #require(try mcp.call("list_sessions").json?.array, "\(flag)")
        let ids = Set(list.compactMap { $0["id"]?.string })

        #expect(scoped == expected, "\(flag): \(scoped.sorted())")
        #expect(ids.contains(t.a.id), "\(flag): \(ids)")
        #expect(!ids.contains(t.b.id), "\(flag): \(ids)")
        #expect(!ids.contains(t.loose.id), "\(flag): \(ids)")
      } catch {
        Issue.record("\(flag): \(error)")
      }
    }
  }

  /// A project flag with no value must stop the server, not start one with no scope.
  @Test func aServerWithAProjectFlagButNoValueExitsNonZero() throws {
    let sbd = try Instance()

    for flag in Self.projectFlags {
      do {
        let r = try sbd.run(["mcp-server", flag], timeout: 30)
        #expect(r.status != 0, "\(flag): \(r.stdout)")
        #expect(r.stderr.contains("needs a value"), "\(flag): \(r.stderr)")
      } catch {
        Issue.record("\(flag): \(error)")
      }
    }
  }

  // MARK: Literal text

  /// Every spelling of the project flags, because the alias must stop where the literal text starts.
  static let allFlags = projectFlags + noProjectFlags

  /// Runs `body` once for each flag, and records a failure under the flag's name.
  func eachFlag(_ body: (String) throws -> Void) {
    for flag in Self.allFlags {
      do {
        try body(flag)
      } catch {
        Issue.record("\(flag): \(error)")
      }
    }
  }

  @Test func renameKeepsAProjectFlagInTheName() throws {
    let sbd = try Instance()
    let s = try sbd.new(name: "alpha")
    _ = try addGroup(sbd, "Flags")

    eachFlag { flag in
      try quiet(sbd, ["rename", s.id, "new", flag, "Flags"])

      #expect(try sbd.get(s.id).name == "new \(flag) Flags")
      #expect(try sbd.get(s.id).group == nil, "\(flag)")
    }
  }

  @Test func sessionNoteKeepsAProjectFlagInItsText() throws {
    let sbd = try Instance()
    let s = try sbd.new(name: "alpha")
    _ = try addGroup(sbd, "Flags")

    eachFlag { flag in _ = try quiet(sbd, ["note", s.id, "a", flag, "Flags"]) }

    #expect(try sbd.get(s.id).notes.map(\.text) == Self.allFlags.map { "a \($0) Flags" })
    #expect(try sbd.get(s.id).group == nil)
  }

  @Test func sendKeepsAProjectFlagInItsText() throws {
    let sbd = try Instance()
    let s = try sbd.new(name: "alpha")
    _ = try addGroup(sbd, "Flags")

    eachFlag { flag in _ = try quiet(sbd, ["send", s.id, "hi", flag, "Flags"]) }

    #expect(try sent(sbd, s.id) == Self.allFlags.map { "hi \($0) Flags" })
    #expect(try sbd.get(s.id).group == nil)
  }

  @Test func noteKeepsAProjectFlagInItsText() throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")

    eachFlag { flag in
      let noted = try decode(GroupSummary.self, quiet(sbd, ["project", "note", "--json", "Flags", "a", flag, "b"]))

      #expect(noted.notes.last?.text == "a \(flag) b")
    }
  }

  @Test func describeKeepsAProjectFlagInItsText() throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")

    eachFlag { flag in
      let described = try decode(
        GroupSummary.self, quiet(sbd, ["project", "describe", "--json", "Flags", "a", flag, "b"]))

      #expect(described.description == "a \(flag) b")
    }
  }

  @Test func describeClearUnderEveryCommandWordClearsTheDescription() throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")

    for word in Self.commandWords {
      do {
        try quiet(sbd, ["project", "describe", "Flags", "Ships the flag cache."])

        let cleared = try decode(GroupSummary.self, quiet(sbd, [word, "describe", "Flags", "--clear", "--json"]))

        #expect(cleared.description == nil, "\(word)")
      } catch {
        Issue.record("\(word): \(error)")
      }
    }
  }

  /// A project flag that is the value of another flag stays that flag's value.
  @Test func newKeepsAProjectFlagThatIsThePromptsValue() throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")

    eachFlag { flag in
      let s = try decode(SessionSummary.self, quiet(sbd, ["new", "--json", "--prompt", flag, sbd.work]))

      #expect(s.group == nil, "\(flag)")
      try sbd.waitFor(s.id, "the reply to the prompt") { $0.lastReply == "Done: \(flag)" }
    }
  }

  // MARK: Output text

  @Test func getNamesTheProjectOfAMember() throws {
    let t = try two()

    let text = try quiet(t.sbd, ["get", t.a.id])

    let lines = text.split(separator: "\n").map(String.init)
    let line = try #require(lines.first { $0.hasPrefix("  project:") }, "\(text)")
    #expect(line.contains("Alpha"), "\(line)")
    #expect(line.contains(t.alpha.id), "\(line)")
    #expect(!lines.contains { $0.hasPrefix("  group:") }, "\(text)")
  }

  @Test func getNamesTheProjectOfAChat() throws {
    let sbd = try Instance()
    let flags = try addGroup(sbd, "Flags")
    let c = try chat(sbd, "Flags")

    let text = try quiet(sbd, ["get", c.id])

    #expect(text.contains("chat of: project \(flags.id)"), "\(text)")
    #expect(!text.contains("chat of: group"), "\(text)")
  }

  @Test func helpNamesProjectsAndNoGroups() throws {
    let sbd = try Instance(startingSbd: false)

    let text = try quiet(sbd, ["help"])

    let groupLines = text.split(separator: "\n").filter {
      $0.range(of: #"\b(groups?|ungrouped)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
    #expect(groupLines.isEmpty, "\(groupLines.joined(separator: "\n"))")
    #expect(text.contains("--no-project"))
    #expect(text.contains("project ls"))
  }

  // MARK: sbd errors

  /// A failing project command whose error must say "project" and never "group". Each one uses an old spelling, so
  /// "project" in the error can come only from the error's own text. None of them changes sbd's state, so they share
  /// one sbd, which holds the project Flags and a session in no project.
  enum Refusal: String, CaseIterable, Sendable {
    case duplicateName, unknownInLs, unknownInNew, unknownInRm, unknownInMove, unknownInShow

    func args(_ sbd: Instance, loose: String) -> [String] {
      switch self {
      case .duplicateName: ["group", "add", "Flags"]
      case .unknownInLs: ["ls", "--group", "Nope"]
      case .unknownInNew: ["new", "--group", "Nope", sbd.work]
      case .unknownInRm: ["group", "rm", "Nope"]
      case .unknownInMove: ["group", "move", loose, "--to", "Nope"]
      case .unknownInShow: ["group", "show", "Nope"]
      }
    }
  }

  @Test func aRefusalSaysProjectNotGroup() throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")
    let loose = try sbd.new(name: "loose")

    for refusal in Refusal.allCases {
      do {
        let r = try sbd.run(refusal.args(sbd, loose: loose.id))

        #expect(r.status != 0, "\(refusal): \(r.stdout)")
        #expect(r.stderr.lowercased().contains("project"), "\(refusal): \(r.stderr)")
        #expect(!r.stderr.lowercased().contains("group"), "\(refusal): \(r.stderr)")
      } catch {
        Issue.record("\(refusal): \(error)")
      }
    }
  }
}
