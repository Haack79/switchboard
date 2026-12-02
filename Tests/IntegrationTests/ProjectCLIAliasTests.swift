import Foundation
import SwitchboardCore
import Testing

/// \`sb project …\`, \`--project\`, and \`--no-project\`, and the old spellings \`sb group …\`, \`--group\`, and
/// \`--ungrouped\`. sb reads each old spelling as an alias of its new name. An alias gives the same result as the new
/// name and writes nothing to stderr. An argument that sb reads as literal text, or as the value of another flag,
/// stays as typed.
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

  /// Alpha holds \`a\`, Beta holds \`b\`, and \`loose\` is in no project.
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

  /// The fixture's names that \`sb ls --json <args>\` lists. A session the fixture didn't make is left out.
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

  @Test(arguments: projectFlags) func lsWithAnUnknownProjectExitsNonZero(_ flag: String) throws {
    let t = try two()

    let r = try t.sbd.run(["ls", "--json", flag, "Nope"])

    #expect(r.status != 0, "\(r.stdout)")
  }

  // MARK: Command words

  @Test func everyCommandWordPrintsTheSameProjectList() throws {
    let t = try two()

    let texts = try Self.commandWords.map { try quiet(t.sbd, [$0, "ls"]) }
    let jsons = try Self.commandWords.map { try quiet(t.sbd, [$0, "ls", "--json"]) }
    let bare = try Self.commandWords.map { try quiet(t.sbd, [$0]) }

    #expect(Set(texts).count == 1, "\(texts)")
    #expect(Set(jsons).count == 1, "\(jsons)")
    #expect(Set(bare) == Set(texts), "\(bare)")
  }

  @Test func everyCommandWordShowsTheSameProject() throws {
    let t = try two()

    let texts = try Self.commandWords.map { try quiet(t.sbd, [$0, "show", t.alpha.id]) }
    let jsons = try Self.commandWords.map { try quiet(t.sbd, [$0, "show", "--json", t.alpha.id]) }

    #expect(Set(texts).count == 1, "\(texts)")
    #expect(Set(jsons).count == 1, "\(jsons)")
    #expect(try decode(GroupSummary.self, jsons[2]).id == t.alpha.id)
  }

  @Test func projectLsNamesTheLastRowNoProject() throws {
    let t = try two()

    let text = try quiet(t.sbd, ["project", "ls"])

    #expect(text.contains(BoardRows.ungroupedTitle), "\(text)")
    #expect(BoardRows.ungroupedTitle == "No Project")
    #expect(!text.contains("Ungrouped"), "\(text)")
  }

  @Test(arguments: commandWords) func anUnknownSubcommandPrintsTheProjectUsage(_ word: String) throws {
    let sbd = try Instance()

    let r = try sbd.run([word, "bogus"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("sb project"), "\(r.stderr)")
    #expect(!r.stderr.lowercased().contains("group"), "\(r.stderr)")
  }

  // MARK: project move

  @Test(arguments: commandWords) func moveToAProjectWorksUnderEveryCommandWord(_ word: String) throws {
    let t = try two()

    let moved = try decode(
      [SessionSummary].self, quiet(t.sbd, [word, "move", "--json", t.loose.id, "--to", "Alpha"]))

    #expect(moved.map(\.group) == [t.alpha.id])
    #expect(try t.sbd.get(t.loose.id).group == t.alpha.id)
  }

  @Test(arguments: ["group", "project"], noProjectFlags)
  func moveWithNoProjectTakesTheSessionOutOfItsProject(_ word: String, _ flag: String) throws {
    let t = try two()

    let moved = try decode([SessionSummary].self, quiet(t.sbd, [word, "move", "--json", t.a.id, flag]))

    #expect(moved.map(\.id) == [t.a.id])
    #expect(moved.map(\.group) == [nil])
    #expect(try t.sbd.get(t.a.id).group == nil)
  }

  // MARK: new

  @Test(arguments: projectFlags) func newWithAProjectFlagJoinsTheProject(_ flag: String) throws {
    let t = try two()

    let s = try decode(SessionSummary.self, quiet(t.sbd, ["new", "--json", flag, "Alpha", "--name", "n", t.sbd.work]))

    #expect(s.group == t.alpha.id)
    #expect(try t.sbd.get(s.id).group == t.alpha.id)
  }

  /// The Operator's stored commands put the flag after the folder, as `sb new <folder> --group <id>`.
  @Test(arguments: projectFlags) func newWithAProjectFlagAfterTheFolderJoinsTheProject(_ flag: String) throws {
    let t = try two()

    let s = try decode(SessionSummary.self, quiet(t.sbd, ["new", t.sbd.work, flag, t.alpha.id, "--json"]))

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

  @Test(arguments: projectFlags) func newWithAnUnknownProjectExitsNonZeroAndStartsNothing(_ flag: String) throws {
    let sbd = try Instance()
    let before = try sbd.client.sessions().count

    let r = try sbd.run(["new", "--json", flag, "Nope", sbd.work])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(try sbd.client.sessions().count == before)
  }

  // MARK: send

  @Test(arguments: projectFlags) func sendWithAProjectFlagSendsToEachMember(_ flag: String) throws {
    let sbd = try Instance()
    let a = try sbd.new(name: "alpha")
    let b = try sbd.new(name: "bravo")
    let outside = try sbd.new(name: "outside")
    _ = try addGroup(sbd, "Flags", a.id, b.id)

    let result = try decode(GroupSend.self, quiet(sbd, ["send", "--json", flag, "Flags", "--yes", "Rebase on main."]))

    #expect(result.sent)
    #expect(Set(result.targets.map(\.id)) == [a.id, b.id])
    #expect(try sent(sbd, a.id) == ["Rebase on main."])
    #expect(try sent(sbd, b.id) == ["Rebase on main."])
    #expect(try sent(sbd, outside.id).isEmpty)
  }

  // MARK: pause and resume

  @Test(arguments: projectFlags) func pauseWithAProjectFlagPausesEachMember(_ flag: String) throws {
    let sbd = try Instance()
    let live = try sbd.liveIdle("busy")
    let g = try sbd.addGroup("Flags", [live.id])

    let report = try #require(JSON.parse(try quiet(sbd, ["pause", flag, "Flags", "--reason", "x", "--json"])))

    #expect(report["group"]?.string == g.id, "\(report.text)")
    #expect(sbd.results(report) == [live.id: "paused"], "\(report.text)")
    try sbd.waitForPausedExit(live.id)
    #expect(try sbd.get(live.id).reason == "Paused by you: x")
  }

  @Test(arguments: projectFlags) func resumeWithAProjectFlagResumesEachPausedMember(_ flag: String) throws {
    let sbd = try Instance()
    let paused = try sbd.pausedStopped("held")
    let g = try sbd.addGroup("Flags", [paused.id])

    let report = try #require(JSON.parse(try quiet(sbd, ["resume", flag, "Flags", "--json"])))

    #expect(report["group"]?.string == g.id, "\(report.text)")
    #expect(Set(sbd.results(report).keys) == [paused.id], "\(report.text)")
    #expect(try sbd.pauseField(paused.id) == nil)
  }

  @Test(arguments: projectFlags) func aPauseWithBothASessionAndAProjectFlagIsRefused(_ flag: String) throws {
    let sbd = try Instance()
    let live = try sbd.liveIdle("busy")
    _ = try sbd.addGroup("Flags", [live.id])

    let r = try sbd.run(["pause", live.id, flag, "Flags", "--json"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(try sbd.pauseField(live.id) == nil)
  }

  /// \`--keep-waiting\` changes only the answer of a pause, so it refuses every other \`pause\` flag.
  @Test(arguments: projectFlags) func keepWaitingRefusesAProjectFlag(_ flag: String) throws {
    let sbd = try Instance()
    let s = try sbd.new(name: "held")
    _ = try sbd.addGroup("Flags", [s.id])

    let r = try sbd.run(["pause", s.id, "--keep-waiting", flag, "Flags"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains("doesn't go with --project"), "\(r.stderr)")
  }

  // MARK: schedule --topup

  let topup = TopupGateTests()

  /// \`sb schedule <op> --every 30m --topup <flag> Queue --repo … --target 1 --template-file … --rubric-file … --json\`.
  func topupArgs(_ op: String, _ files: TopupGateTests.GateFiles, flag: String?) -> [String] {
    let project = flag.map { [$0, TopupGateTests.groupName] } ?? []
    return ["schedule", op, "--every", "30m", "--topup"] + project + [
      "--repo", TopupGateTests.repo, "--target", "1", "--template-file", files.template, "--rubric-file",
      files.rubric, TopupGateTests.prompt, "--json",
    ]
  }

  @Test(arguments: projectFlags) func aTopupWithAProjectFlagStoresTheProjectsIdInItsGate(_ flag: String) throws {
    let sbd = try Instance()
    let g = try topup.addGroup(sbd)
    let op = try topup.operatorHelpers.openOperator(sbd)

    let row = try JSONCoding.decode(
      ScheduleRow.self, from: quiet(sbd, topupArgs(op.id, try topup.gateFiles(sbd), flag: flag)))

    #expect(row.schedule.gate?.group == g.id, "\(row.schedule)")
  }

  @Test func aTopupWithoutAProjectFailsNamingTheProjectFlag() throws {
    let sbd = try Instance()
    _ = try topup.addGroup(sbd)
    let op = try topup.operatorHelpers.openOperator(sbd)

    let r = try sbd.run(topupArgs(op.id, try topup.gateFiles(sbd), flag: nil))

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains("--project"), Comment(rawValue: r.stderr))
    #expect(try sbd.get(op.id).schedules == nil)
  }

  /// Without \`--topup\`, sb would otherwise drop the flag or join its value to the prompt of a plain schedule.
  @Test(arguments: projectFlags) func aProjectFlagWithoutTopupFails(_ flag: String) throws {
    let sbd = try Instance()
    _ = try topup.addGroup(sbd)
    let op = try topup.operatorHelpers.openOperator(sbd)

    let r = try sbd.run(
      ["schedule", op.id, "--every", "30m", flag, TopupGateTests.groupName, TopupGateTests.prompt, "--json"])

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

  @Test(arguments: projectFlags) func planAttachWithAProjectFlagGivesThePlanToTheProject(_ flag: String) throws {
    let (_, sbd, flags) = try planned()

    let out = try quiet(sbd, ["plan", "attach", "--json", sbd.planFile, flag, "Flags"])

    let id = try #require(JSON.parse(out)?["id"]?.string, "\(out)")
    #expect(try sbd.plan(id).group == flags.id)
  }

  @Test(arguments: projectFlags) func planLsWithAProjectFlagListsOnlyThatProjectsPlans(_ flag: String) throws {
    let (_, sbd, _) = try planned()
    let s = try sbd.new(name: "owner")
    let onProject = try sbd.attachPlan(sbd.planFile, group: "Flags")
    _ = try sbd.attachPlan(sbd.planFile, session: s.id)

    let out = try quiet(sbd, ["plan", "ls", "--json", flag, "Flags"])

    #expect(try #require(JSON.parse(out)?.array).compactMap { $0["id"]?.string } == [onProject])
  }

  @Test(arguments: projectFlags) func planProposalsWithAProjectFlagReadsThatProject(_ flag: String) throws {
    let (_, sbd, _) = try planned()
    _ = try sbd.attachPlan(sbd.planFile, group: "Flags")

    let known = try quiet(sbd, ["plan", "proposals", "--json", flag, "Flags"])
    let unknown = try sbd.run(["plan", "proposals", "--json", flag, "Nope"])

    #expect(JSON.parse(known)?.array != nil, "\(known)")
    #expect(unknown.status != 0, "\(unknown.stdout)")
  }

  // MARK: docket

  @Test(arguments: projectFlags) func docketWithAProjectFlagPutsTheReviewInTheProject(_ flag: String) throws {
    let docket = try DocketHome()
    let sbd = try Instance(config: docket.config)
    let flags = try addGroup(sbd, "Flags")

    let s = try decode(SessionSummary.self, quiet(sbd, ["docket", "--json", flag, "Flags", "o/r#1"]))

    #expect(s.group == flags.id)
  }

  @Test(arguments: projectFlags) func docketWithAnUnknownProjectIsRefusedBeforeDocketRuns(_ flag: String) throws {
    let docket = try DocketHome()
    let sbd = try Instance(config: docket.config)

    let r = try sbd.run(["docket", "--json", flag, "nosuch", "o/r#1"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(docket.calls().isEmpty)
  }

  // MARK: mcp-server

  /// \`sb mcp-server [<flag> <project>]\` against the instance's sbd.
  func server(_ sbd: Instance, _ scope: [String]) throws -> MCPClient {
    try MCPClient(command: "\(Instance.bin)/sb", args: ["mcp-server"] + scope, env: sbd.environment())
  }

  /// A running project chat's claude respawns its server from the stored \`mcp-server --group <id>\`, so that
  /// spelling must give a scoped server too.
  @Test(arguments: projectFlags) func aServerWithAProjectFlagLeavesOutTheToolsThatSpanProjects(_ flag: String) throws {
    let sbd = try Instance()
    let flags = try addGroup(sbd, "Flags")

    let all = Set(try server(sbd, []).toolNames())
    let scoped = Set(try server(sbd, [flag, flags.id]).toolNames())

    #expect(MCPToolServerTests.unscopedOnly.isSubset(of: all))
    #expect(scoped.isDisjoint(with: MCPToolServerTests.unscopedOnly), "\(scoped.sorted())")
    #expect(scoped == all.subtracting(MCPToolServerTests.unscopedOnly).subtracting(MCPToolServerTests.managerOnly))
  }

  @Test(arguments: projectFlags) func aServerWithAProjectFlagListsOnlyTheProjectsSessions(_ flag: String) throws {
    let t = try two()
    let mcp = try server(t.sbd, [flag, t.alpha.id])

    let list = try #require(try mcp.call("list_sessions").json?.array)

    let ids = Set(list.compactMap { $0["id"]?.string })
    #expect(ids.contains(t.a.id), "\(ids)")
    #expect(!ids.contains(t.b.id), "\(ids)")
    #expect(!ids.contains(t.loose.id), "\(ids)")
  }

  /// A project flag with no value must stop the server, not start one with no scope.
  @Test(arguments: projectFlags) func aServerWithAProjectFlagButNoValueExitsNonZero(_ flag: String) throws {
    let sbd = try Instance()

    let r = try sbd.run(["mcp-server", flag], timeout: 30)

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains("needs a value"), "\(r.stderr)")
  }

  // MARK: Literal text

  @Test(arguments: projectFlags + noProjectFlags) func renameKeepsAProjectFlagInTheName(_ flag: String) throws {
    let sbd = try Instance()
    let s = try sbd.new(name: "alpha")
    _ = try addGroup(sbd, "Flags")

    try quiet(sbd, ["rename", s.id, "new", flag, "Flags"])

    #expect(try sbd.get(s.id).name == "new \(flag) Flags")
    #expect(try sbd.get(s.id).group == nil)
  }

  @Test(arguments: projectFlags + noProjectFlags) func sessionNoteKeepsAProjectFlagInItsText(_ flag: String) throws {
    let sbd = try Instance()
    let s = try sbd.new(name: "alpha")
    _ = try addGroup(sbd, "Flags")

    try quiet(sbd, ["note", s.id, "a", flag, "Flags"])

    #expect(try sbd.get(s.id).notes.map(\.text) == ["a \(flag) Flags"])
    #expect(try sbd.get(s.id).group == nil)
  }

  @Test(arguments: projectFlags + noProjectFlags) func sendKeepsAProjectFlagInItsText(_ flag: String) throws {
    let sbd = try Instance()
    let s = try sbd.new(name: "alpha")
    _ = try addGroup(sbd, "Flags")

    try quiet(sbd, ["send", s.id, "hi", flag, "Flags"])

    #expect(try sent(sbd, s.id) == ["hi \(flag) Flags"])
    #expect(try sbd.get(s.id).group == nil)
  }

  @Test(arguments: commandWords, projectFlags + noProjectFlags)
  func noteKeepsAProjectFlagInItsText(_ word: String, _ flag: String) throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")

    let noted = try decode(GroupSummary.self, quiet(sbd, [word, "note", "--json", "Flags", "a", flag, "b"]))

    #expect(noted.notes.map(\.text) == ["a \(flag) b"])
  }

  @Test(arguments: commandWords, projectFlags + noProjectFlags)
  func describeKeepsAProjectFlagInItsText(_ word: String, _ flag: String) throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")

    let described = try decode(
      GroupSummary.self, quiet(sbd, [word, "describe", "--json", "Flags", "a", flag, "b"]))

    #expect(described.description == "a \(flag) b")
  }

  @Test(arguments: commandWords) func describeClearUnderEveryCommandWordClearsTheDescription(_ word: String) throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")
    try quiet(sbd, ["group", "describe", "Flags", "Ships the flag cache."])

    let cleared = try decode(GroupSummary.self, quiet(sbd, [word, "describe", "Flags", "--clear", "--json"]))

    #expect(cleared.description == nil)
  }

  /// A project flag that is the value of another flag stays that flag's value.
  @Test(arguments: projectFlags + noProjectFlags) func newKeepsAProjectFlagThatIsThePromptsValue(_ flag: String) throws
  {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")

    let s = try decode(SessionSummary.self, quiet(sbd, ["new", "--json", "--prompt", flag, sbd.work]))

    #expect(s.group == nil)
    try sbd.waitFor(s.id, "the reply to the prompt") { $0.lastReply == "Done: \(flag)" }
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
  /// "project" in the error can come only from the error's own text.
  enum Refusal: String, CaseIterable, Sendable {
    case duplicateName, unknownInLs, unknownInNew, unknownInRm, unknownInMove, unknownInShow

    func args(_ sbd: Instance) -> [String] {
      switch self {
      case .duplicateName: ["group", "add", "Flags"]
      case .unknownInLs: ["ls", "--group", "Nope"]
      case .unknownInNew: ["new", "--group", "Nope", sbd.work]
      case .unknownInRm: ["group", "rm", "Nope"]
      case .unknownInMove: ["group", "move", sbd.work, "--to", "Nope"]
      case .unknownInShow: ["group", "show", "Nope"]
      }
    }
  }

  @Test(arguments: Refusal.allCases) func aRefusalSaysProjectNotGroup(_ refusal: Refusal) throws {
    let sbd = try Instance()
    _ = try addGroup(sbd, "Flags")
    var args = refusal.args(sbd)
    if refusal == .unknownInMove { args[2] = try sbd.new(name: "loose").id }

    let r = try sbd.run(args)

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.lowercased().contains("project"), "\(r.stderr)")
    #expect(!r.stderr.lowercased().contains("group"), "\(r.stderr)")
  }
}
