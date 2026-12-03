import Foundation
import SwitchboardCore
import Testing

/// The key in the stub's store before a test pastes one.
private let storedKey = "phx_STOREDKEY_sbsetup_4b1d9e"
/// The key that a test pastes. It differs from `storedKey`, so a test that reads it back can't pass by reading the old
/// one.
private let pastedKey = "phx_PASTEDKEY_sbsetup_8c2a7f"
private let otherKey = "phx_OTHERKEY_sbsetup_0d93e1"

private let owner = FakePostHog.ownerUUID
private let grace = FakePostHog.memberUUID
private let barbara = FakePostHog.otherMemberUUID
private let thirdOrg = "0190f3a2-6b1c-7d4e-8f00-00000000000c"

/// An error body that holds the request's Authorization header.
private let echo = "the request had Authorization: \(FakePostHog.echoAuthorization)"

extension SelfDrivingSetup {
  /// "ok" for a working key, else the key error's code.
  fileprivate var keyStatus: String { keyError?.code.rawValue ?? "ok" }
  fileprivate var keyMessage: String { keyError?.message ?? "" }
}

/// A private sbd whose `selfDriving` section points `url` and `appURL` at a FakePostHog and `security` at a
/// FakeSecurity, so no test reaches PostHog or touches the login Keychain.
private struct KeySetupHarness {
  let sbd: Instance
  let fake: FakePostHog
  let security: FakeSecurity

  /// `appURL` replaces the fake's app URL. A `{port}` in it becomes the fake's port.
  init(
    stored: String? = storedKey, account: String = NSUserName(), enabled: Bool = false, reviewers: [String] = [],
    appURL: String? = nil
  ) throws {
    fake = try FakePostHog()
    sbd = try Instance(startingSbd: false)
    security = try FakeSecurity(in: sbd.home.path, key: stored, account: account)
    try sbd.set(
      "selfDriving",
      to: [
        "enabled": .bool(enabled), "projectId": 2, "reviewers": .array(reviewers.map(JSON.string)),
        "url": .string(fake.url),
        "appURL": .string(appURL?.replacingOccurrences(of: "{port}", with: "\(fake.port)") ?? fake.appURL),
        "security": .string(security.path),
        "pollSeconds": 0,
      ])
    try sbd.startSbd()
  }

  func key(_ text: String, save: Bool = true) throws -> SelfDrivingKeyResult {
    try sbd.client.call(
      "selfdriving-key", ["key": .string(text), "save": .bool(save)], as: SelfDrivingKeyResult.self, timeout: 90)
  }

  /// Whether sbd saved the key, and the whole answer as text, whether sbd answered `saved: false` or refused the op.
  func keyOutcome(_ text: String, save: Bool = true) -> (saved: Bool, text: String) {
    do {
      let r = try key(text, save: save)
      return (r.saved, try JSON(encoding: r).text)
    } catch {
      return (false, "\(error)")
    }
  }

  func setup() throws -> SelfDrivingSetup {
    try sbd.client.call("selfdriving-setup", [:], as: SelfDrivingSetup.self, timeout: 60)
  }

  /// The setup, and the whole answer as text, whether sbd answered or refused the op.
  func setupOutcome() -> (setup: SelfDrivingSetup?, text: String) {
    do {
      let s = try setup()
      return (s, try JSON(encoding: s).text)
    } catch {
      return (nil, "\(error)")
    }
  }

  func refresh() throws -> SelfDrivingList {
    try sbd.client.call("selfdriving-refresh", ["maxAgeSeconds": 0], as: SelfDrivingList.self, timeout: 60)
  }

  /// Runs `sb` with the text on its stdin, as `printf key | sb self-driving key` does.
  func sb(_ args: [String], stdin: String) throws -> CommandResult {
    try runCommand(
      "\(Instance.bin)/sb", args, env: sbd.environment(), input: Data(stdin.utf8),
      timeout: 120 * Instance.timeoutScale)
  }

  func section() throws -> [String: JSON] { try #require(try sbd.config()["selfDriving"]?.object) }

  func configText() throws -> String { try String(contentsOfFile: sbd.home.config, encoding: .utf8) }

  /// The GETs of the two list routes.
  var listGets: [FakePostHog.Request] { fake.restCalls(.projects) + fake.restCalls(.members) }
}

/// `selfdriving-key`: the save rule, the Keychain write, and what the answer says.
@Suite(.blocking(timeLimit: .seconds(120))) struct SelfDrivingKeyOpTests {
  // MARK: Saves

  @Test func aWorkingKeyIsWrittenOnceThroughDashIWithTheKeyOnlyOnStdin() throws {
    let s = try KeySetupHarness(stored: nil)

    let r = try s.key(pastedKey)

    #expect(r.saved)
    #expect(r.setup.keyStatus == "ok")
    #expect(s.security.writes == ["-i"])
    #expect(s.security.stdin.count == 1)
    #expect(s.security.stdin.first?.contains(pastedKey) == true)
    #expect(s.security.calls.allSatisfy { !$0.contains(pastedKey) }, "\(s.security.calls)")
    #expect(s.security.items == [NSUserName(): pastedKey])
  }

  @Test func aSavedKeyAnswersTheProjectsAndMembersItSees() throws {
    let s = try KeySetupHarness(stored: nil)

    let r = try s.key(pastedKey)

    #expect(Set(r.setup.projects.map(\.id)) == [2, 7])
    #expect(Set(r.setup.members.map(\.uuid)) == [owner, grace, barbara])
    #expect(r.setup.organizationId == FakePostHog.orgId)
  }

  /// The check uses the pasted key, not the stored one.
  @Test func everyRequestOfTheCheckCarriesThePastedKey() throws {
    let s = try KeySetupHarness()

    _ = try s.key(pastedKey, save: false)

    #expect(!s.fake.gets.isEmpty)
    #expect(s.fake.gets.allSatisfy { $0.authorization == "Bearer \(pastedKey)" })
  }

  @Test func aCheckWithoutSaveWritesNothingAndAnswersWhatTheKeySees() throws {
    let s = try KeySetupHarness()

    let r = try s.key(pastedKey, save: false)

    #expect(!r.saved)
    #expect(r.setup.keyStatus == "ok")
    #expect(!r.setup.projects.isEmpty)
    #expect(s.security.writes.isEmpty)
    #expect(s.security.items == [NSUserName(): storedKey])
  }

  /// sbd trims leading and trailing whitespace from a paste or `printf` before it checks and saves the key.
  @Test func aKeyWithWhitespaceAtTheEndsIsSavedTrimmed() throws {
    let s = try KeySetupHarness(stored: nil)

    let r = try s.key("  \(pastedKey)\n")

    #expect(r.saved)
    #expect(s.security.items == [NSUserName(): pastedKey])
    #expect(s.fake.restCalls(.currentKey).first?.authorization == "Bearer \(pastedKey)")
  }

  // MARK: Scopes

  @Test func aKeyWithoutProjectReadIsSavedAndAnswersScopeWithoutAProjectsRequest() throws {
    let s = try KeySetupHarness(stored: nil)
    s.fake.replyCurrentKey(["scopes": ["inbox:write", "task:write", "organization_member:read"]])

    let r = try s.key(pastedKey)

    #expect(r.saved)
    #expect(r.setup.keyStatus == "scope")
    #expect(r.setup.missingScopes == ["project:read"])
    #expect(s.fake.restCalls(.projects).isEmpty)
    #expect(!r.setup.members.isEmpty)
    #expect(s.security.items == [NSUserName(): pastedKey])
  }

  @Test func aKeyWithNoScopesNamesAllFourAtOnceAndListsNothing() throws {
    let s = try KeySetupHarness(stored: nil)
    s.fake.replyCurrentKey(["scopes": []])

    let r = try s.key(pastedKey)

    #expect(r.setup.keyStatus == "scope")
    #expect(r.setup.missingScopes == FakePostHog.requiredScopes)
    #expect(s.listGets.isEmpty)
  }

  /// PostHog's legacy fallback lets a held `task:write` cover `inbox:write`.
  @Test func aKeyWithTaskWriteButNoInboxScopeIsOK() throws {
    let s = try KeySetupHarness(stored: nil)
    s.fake.replyCurrentKey(["scopes": ["task:write", "project:read", "organization_member:read"]])

    #expect(try s.key(pastedKey).setup.keyStatus == "ok")
  }

  // MARK: Refusals write nothing

  @Test(arguments: [true, false])
  func a401WritesNothingNamesTheHostAndSaysWhetherTheSavedKeyIsUnchanged(_ hasStored: Bool) throws {
    let s = try KeySetupHarness(stored: hasStored ? storedKey : nil)
    s.fake.fail(
      .currentKey, status: 401,
      body: #"{"type":"authentication_error","code":"authentication_failed","detail":"Invalid personal API key."}"#)

    let r = try s.key(pastedKey)

    #expect(!r.saved)
    #expect(r.setup.keyStatus == "refused")
    #expect(r.setup.keyMessage.contains("127.0.0.1"))
    #expect(r.setup.keyMessage.hasSuffix("The saved key is unchanged.") == hasStored, "\(r.setup.keyMessage)")
    #expect(s.security.writes.isEmpty)
    #expect(s.security.items == (hasStored ? [NSUserName(): storedKey] : [:]))
    #expect(s.listGets.isEmpty)
  }

  @Test(arguments: [
    (403, #"{"type":"authentication_error","detail":"This action requires 2FA."}"#, "refused"),
    (500, "Internal Server Error", "other"), (404, "Not found", "other"),
  ])
  func anotherFailureOfTheCheckWritesNothing(_ status: Int, _ body: String, _ code: String) throws {
    let s = try KeySetupHarness()
    s.fake.fail(.currentKey, status: status, body: body)

    let r = try s.key(pastedKey)

    #expect(!r.saved)
    #expect(r.setup.keyStatus == code)
    #expect(r.setup.keyMessage.hasSuffix("The saved key is unchanged."), "\(r.setup.keyMessage)")
    #expect(s.security.writes.isEmpty)
    #expect(s.security.items == [NSUserName(): storedKey])
  }

  @Test func a403SaysPostHogsDetail() throws {
    let s = try KeySetupHarness()
    s.fake.fail(.currentKey, status: 403, body: #"{"detail":"This action requires 2FA."}"#)

    #expect(try s.key(pastedKey).setup.keyMessage.contains("This action requires 2FA."))
  }

  @Test func aCheckThatCannotReachPostHogWritesNothing() throws {
    let s = try KeySetupHarness(appURL: "http://127.0.0.1:9")

    let r = try s.key(pastedKey)

    #expect(!r.saved)
    #expect(r.setup.keyStatus == "other")
    #expect(r.setup.keyMessage.hasSuffix("The saved key is unchanged."), "\(r.setup.keyMessage)")
    #expect(s.security.writes.isEmpty)
    #expect(s.security.items == [NSUserName(): storedKey])
  }

  /// A refused key leaves the stored one in use.
  @Test func afterARefusedKeyTheListStillReadsWithTheStoredKey() throws {
    let s = try KeySetupHarness(enabled: true, reviewers: [grace])
    s.fake.fail(.currentKey, status: 401, body: #"{"detail":"Invalid personal API key."}"#)
    _ = try s.key(pastedKey)

    _ = try s.refresh()

    #expect(s.fake.calls(of: FakePostHog.listTool).last?.authorization == "Bearer \(storedKey)")
  }

  // MARK: Risk 7: appURL

  /// The key goes to `appURL`, so sbd sends it only to an `http` or `https` URL with a host. Each bad value names
  /// the fake's port, so a request that sbd sent despite the check would reach the fake.
  @Test(arguments: [
    "ftp://127.0.0.1:{port}", "file:///tmp", "127.0.0.1:{port}", "https://", "http:/127.0.0.1:{port}",
    "javascript:alert(1)", "",
  ])
  func aBadAppURLSendsTheKeyNowhereAndWritesNothing(_ appURL: String) throws {
    let s = try KeySetupHarness(appURL: appURL)

    let (saved, text) = s.keyOutcome(pastedKey)
    let setup = s.setupOutcome()

    #expect(!saved, "\(text)")
    #expect(text.contains("is not an http or https URL"), "\(text)")
    #expect(setup.text.contains("is not an http or https URL"), "\(setup.text)")
    #expect(s.fake.requests.isEmpty)
    #expect(s.security.writes.isEmpty)
    #expect(s.security.items == [NSUserName(): storedKey])
  }

  // MARK: Key format

  /// The format check runs before any request or write.
  @Test(arguments: [
    "", "   ", "phx_abc", String(repeating: "a", count: 201), "phx_abc def12", "phx_abc\"def12", "phx_abc'def12",
    "phx_abc;def12", "phx_écrire12", "phx_١٢٣٤٥٦٧٨", "\(pastedKey)\ndelete-generic-password -s switchboard-posthog",
    "\(pastedKey) -a other", "phx_abc\rdef12",
  ])
  func aMalformedKeyMakesNoRequestAndNoWrite(_ text: String) throws {
    let s = try KeySetupHarness()

    let (saved, answer) = s.keyOutcome(text)

    #expect(!saved)
    #expect(answer.contains("doesn't look like a PostHog personal API key"), "\(answer)")
    #expect(s.fake.requests.isEmpty)
    #expect(s.security.writes.isEmpty)
    #expect(s.security.items == [NSUserName(): storedKey])
  }

  @Test(arguments: [[:] as [String: JSON], ["key": 42], ["key": .null], ["key": ["phx_abcdefgh"]]])
  func aRequestWithoutAKeyStringIsRefusedBeforeAnyRequest(_ args: [String: JSON]) throws {
    let s = try KeySetupHarness()
    var args = args
    args["save"] = true

    #expect(throws: (any Error).self) { try s.sbd.client.call("selfdriving-key", args, timeout: 30) }

    #expect(s.fake.requests.isEmpty)
    #expect(s.security.writes.isEmpty)
  }

  @Test func aRequestWithoutSaveOnlyChecks() throws {
    let s = try KeySetupHarness()

    let r = try s.sbd.client.call("selfdriving-key", ["key": .string(pastedKey)], timeout: 90)

    #expect(r["saved"] == false, "\(r.text)")
    #expect(!s.fake.gets.isEmpty)
    #expect(s.security.writes.isEmpty)
    #expect(s.security.items == [NSUserName(): storedKey])
  }

  @Test(arguments: [JSON.string("true"), 1, .null, ["x"]])
  func aSaveThatIsNotABoolIsRefusedBeforeAnyRequest(_ save: JSON) throws {
    let s = try KeySetupHarness()

    #expect(throws: (any Error).self) {
      try s.sbd.client.call("selfdriving-key", ["key": .string(pastedKey), "save": save], timeout: 30)
    }

    #expect(s.fake.requests.isEmpty)
    #expect(s.security.writes.isEmpty)
  }

  /// A client that puts the key in `save` gets an error without it.
  @Test func aSaveThatIsNotABoolLeavesItsValueOutOfTheError() throws {
    let s = try KeySetupHarness()

    do {
      _ = try s.sbd.client.call(
        "selfdriving-key", ["key": .string("phx_DECOYKEY_000000"), "save": .string(pastedKey)], timeout: 30)
      Issue.record("sbd took a save that isn't a bool")
    } catch {
      #expect(!"\(error)".contains(pastedKey), "\(error)")
    }
  }

  // MARK: Risk 3: the Keychain item

  @Test(arguments: [NSUserName(), "phil.haack-2", "switchboard"])
  func anExistingItemIsUpdatedUnderItsOwnAccount(_ account: String) throws {
    let s = try KeySetupHarness(account: account)

    let r = try s.key(pastedKey)

    #expect(r.saved)
    #expect(s.security.items == [account: pastedKey])
    #expect(s.security.stdin.first?.contains(" -a \(account) ") == true)
  }

  /// Writing under another account would add a second item, so sbd refuses an account it can't pass safely.
  @Test(arguments: ["has space", "quo\"te", "it's", "semi;colon", String(repeating: "a", count: 65)])
  func anExistingItemWhoseAccountIsUnsafeIsRefusedAndNothingIsWritten(_ account: String) throws {
    let s = try KeySetupHarness(account: account)

    let (saved, text) = s.keyOutcome(pastedKey)

    #expect(!saved)
    #expect(text.contains("security delete-generic-password -s switchboard-posthog"), "\(text)")
    #expect(s.security.writes.isEmpty)
    #expect(s.security.items == [account: storedKey])
  }

  @Test(arguments: [otherKey, ""])
  func aReadBackOfAnotherKeyOrNothingIsNotSaved(_ readBack: String) throws {
    let s = try KeySetupHarness(stored: nil)
    try s.security.readBack(readBack)

    let (saved, text) = s.keyOutcome(pastedKey)

    #expect(!saved)
    #expect(text.contains("couldn't save the key"), "\(text)")
    #expect(!text.contains(pastedKey))
    #expect(!text.contains(otherKey))
  }

  /// `security -i` can exit 0 although its command failed.
  @Test func aWriteThatExitsZeroButStoresNothingIsNotSaved() throws {
    let s = try KeySetupHarness(stored: nil)
    try s.security.write(.silent)

    let (saved, text) = s.keyOutcome(pastedKey)

    #expect(!saved)
    #expect(text.contains("couldn't save the key"), "\(text)")
  }

  @Test(arguments: [FakeSecurity.WriteMode.failEcho, .stdoutEchoNoStore])
  func aWriteThatEchoesTheKeyFailsWithoutIt(_ mode: FakeSecurity.WriteMode) throws {
    let s = try KeySetupHarness(stored: nil)
    try s.security.write(mode)

    let (saved, text) = s.keyOutcome(pastedKey)

    #expect(!saved)
    #expect(!text.contains(pastedKey), "\(text)")
  }

  // MARK: Parity with the list

  /// After a save, the MCP list reads with the saved key, which differs from the key the stub held before.
  @Test func afterASaveTheListReadsWithTheSavedKey() throws {
    let s = try KeySetupHarness(enabled: true, reviewers: [grace])
    try #require(try s.key(pastedKey).saved)

    _ = try s.refresh()

    #expect(s.fake.calls(of: FakePostHog.listTool).last?.authorization == "Bearer \(pastedKey)")
  }

  @Test func aSaveWhileTheViewIsShownStartsARead() throws {
    let s = try KeySetupHarness(stored: nil, enabled: true, reviewers: [grace])

    try #require(try s.key(pastedKey).saved)

    try s.sbd.waitFor("the list read after the save") { !s.fake.calls(of: FakePostHog.listTool).isEmpty }
  }
}

/// `selfdriving-setup`: what the stored key can see.
@Suite(.blocking(timeLimit: .seconds(120))) struct SelfDrivingSetupOpTests {
  @Test func withNoKeychainItemSetupIsNoKeyAndSendsNothing() throws {
    let s = try KeySetupHarness(stored: nil)

    let setup = try s.setup()

    #expect(setup.keyStatus == "noKey")
    #expect(s.fake.requests.isEmpty)
    #expect(s.security.writes.isEmpty)
  }

  @Test func withAKeySetupListsTheProjectsAndMembersWithTheStoredKey() throws {
    let s = try KeySetupHarness()

    let setup = try s.setup()

    #expect(setup.keyStatus == "ok")
    #expect(setup.keyLabel == "Switchboard test")
    #expect(setup.organizationId == FakePostHog.orgId)
    #expect(Set(setup.projects.map(\.id)) == [2, 7])
    #expect(s.fake.gets.allSatisfy { $0.authorization == "Bearer \(storedKey)" })
    #expect(s.listGets.allSatisfy { $0.organization == FakePostHog.orgId })
    #expect(s.security.writes.isEmpty)
  }

  @Test func membersSortByNameThenEmailAndMarkTheKeyOwner() throws {
    let s = try KeySetupHarness()
    s.fake.replyMembers(
      FakePostHog.defaultMembers + [
        FakePostHog.memberRow(
          "0193aaaa-0000-7000-8000-0000000000a2", first: "Ada", last: "Lovelace", email: "aaa@example.com")
      ])

    let setup = try s.setup()

    #expect(
      setup.members.map(\.name) == ["Ada Lovelace", "Ada Lovelace", "Barbara Liskov", "Grace Hopper"])
    #expect(setup.members.prefix(2).map(\.email) == ["aaa@example.com", "ada@example.com"])
    #expect(setup.members.filter(\.isKeyOwner).map(\.uuid) == [owner])
  }

  @Test func aKeyScopedToProjectsListsOnlyThoseProjects() throws {
    let s = try KeySetupHarness()
    s.fake.replyCurrentKey(["scoped_teams": [7]])

    let setup = try s.setup()

    #expect(setup.projects.map(\.id) == [7])
    #expect(setup.projectsError == nil)
    #expect(s.fake.restCalls(.projects).isEmpty)
    #expect(s.fake.restCalls(.project).map(\.pathOnly) == ["/api/projects/7/"])
  }

  /// A deleted project, or one that answers without an id, is left out, and setup names it instead of saying that the
  /// list stopped at its limit.
  @Test func aKeyScopedToAProjectThatPostHogDoesNotReturnNamesIt() throws {
    let s = try KeySetupHarness()
    s.fake.replyCurrentKey(["scoped_teams": [7, 99]])

    let setup = try s.setup()

    #expect(setup.projects.map(\.id) == [7])
    #expect(setup.projectsError == "PostHog didn't return project 99, which the key names.")
  }

  /// When every scoped project fails, the error still names the projects.
  @Test func aKeyScopedOnlyToAProjectThatPostHogDoesNotReturnNamesIt() throws {
    let s = try KeySetupHarness()
    s.fake.replyCurrentKey(["scoped_teams": [99]])

    let setup = try s.setup()

    #expect(setup.projects.isEmpty)
    #expect(
      setup.projectsError?.contains("PostHog didn't return project 99") == true, "\(setup.projectsError ?? "nil")")
  }

  @Test func aKeyScopedToProjectsSaysWhyItListsNoMembers() throws {
    let s = try KeySetupHarness()
    s.fake.replyCurrentKey(["scoped_teams": [7]])

    let setup = try s.setup()

    #expect(setup.membersError?.contains("limited to projects") == true, "\(setup.membersError ?? "nil")")
    #expect(s.fake.restCalls(.members).isEmpty)
    #expect(setup.keyStatus == "ok")
  }

  @Test func membersAcrossTwoPagesAreAllListed() throws {
    let s = try KeySetupHarness()
    let rows = (0..<201).map {
      FakePostHog.memberRow(
        String(format: "0193eeee-0000-7000-8000-%012d", $0), first: "P", last: "\($0)", email: "p\($0)@example.com")
    }
    s.fake.replyMembers(rows)

    let setup = try s.setup()

    #expect(setup.members.count == 201)
    #expect(s.fake.restCalls(.members).map { $0.query["offset"] } == ["0", "200"])
    #expect(s.fake.restCalls(.members).allSatisfy { $0.query["limit"] == "200" })
  }

  @Test func aBareArrayOfProjectsIsRead() throws {
    let s = try KeySetupHarness()
    s.fake.replyProjects(FakePostHog.defaultProjects, bare: true)

    #expect(Set(try s.setup().projects.map(\.id)) == [2, 7])
  }

  /// Names with quotes, backslashes, and other scripts survive the parse and the op's JSON.
  @Test func escapedCharactersInNamesSurvive() throws {
    let s = try KeySetupHarness()
    s.fake.replyProjects([["id": 2, "name": "Flags \"beta\" \\ ✓"]])
    s.fake.replyMembers([FakePostHog.memberRow(grace, first: "Grâce \"G\"", last: "O'Hopper", email: "g@example.com")])

    let setup = try s.setup()

    #expect(setup.projects.map(\.name) == ["Flags \"beta\" \\ ✓"])
    #expect(setup.members.map(\.name) == ["Grâce \"G\" O'Hopper"])
  }

  @Test func onlyTheKeyOwnerInTheMembersIsLimited() throws {
    let s = try KeySetupHarness()
    s.fake.replyMembers([FakePostHog.defaultMembers[1]])

    let setup = try s.setup()

    #expect(setup.membersLimited)
    #expect(setup.members.map(\.uuid) == [owner])
  }

  @Test func membersBeyondTheKeyOwnerAreNotLimited() throws {
    let s = try KeySetupHarness()

    #expect(try !s.setup().membersLimited)
  }

  // MARK: The organization rule

  @Test func aKeyLimitedToOtherOrganizationsSaysSoAndListsNothing() throws {
    let s = try KeySetupHarness()
    s.fake.replyCurrentKey(["scoped_organizations": [.string(FakePostHog.otherOrgId), .string(thirdOrg)]])

    let (_, text) = s.setupOutcome()

    #expect(text.contains("limited to other organizations"), "\(text)")
    #expect(s.listGets.isEmpty)
  }

  @Test func aKeyScopedToOneOrganizationListsThatOrganization() throws {
    let s = try KeySetupHarness()
    s.fake.replyCurrentKey(["scoped_organizations": [.string(FakePostHog.otherOrgId)]])

    _ = try s.setup()

    #expect(!s.listGets.isEmpty)
    #expect(s.listGets.allSatisfy { $0.organization == FakePostHog.otherOrgId })
  }

  /// Risk 2: an organization id goes into a request path only when it is a UUID. Otherwise setup answers `other`.
  @Test(arguments: [JSON.string("../x"), "a/b", "", "2", .string("\(FakePostHog.orgId)/../x")])
  func anOrganizationThatIsNotAUUIDAnswersOtherAndMakesNoListRequest(_ current: JSON) throws {
    let s = try KeySetupHarness()
    s.fake.replyCurrentKey(["current_organization_id": current])

    let setup = try s.setup()

    #expect(setup.keyStatus == "other", "\(setup.keyMessage)")
    #expect(setup.keyMessage.contains("isn't a UUID"), "\(setup.keyMessage)")
    #expect(setup.organizationId == nil)
    #expect(s.listGets.isEmpty)
    #expect(s.fake.gets.allSatisfy { $0.route == .currentKey }, "\(s.fake.gets.map(\.path))")
  }

  @Test func aKeyWithNoCurrentOrganizationMakesNoListRequest() throws {
    let s = try KeySetupHarness()
    s.fake.replyCurrentKey(["current_organization_id": .null])

    let setup = try s.setup()

    #expect(setup.projectsError?.contains("limited to other organizations") == true)
    #expect(s.listGets.isEmpty)
  }

  // MARK: Per-list errors

  @Test func aScope403OnProjectsSetsOnlyTheProjectsError() throws {
    let s = try KeySetupHarness()
    s.fake.fail(.projects, status: 403, body: #"{"detail":"API key missing required scope 'project:read'"}"#)

    let setup = try s.setup()

    #expect(setup.projectsError != nil)
    #expect(setup.keyStatus == "ok")
    #expect(!setup.members.isEmpty)
  }

  @Test func aFailedMembersReadSetsOnlyTheMembersError() throws {
    let s = try KeySetupHarness()
    s.fake.fail(.members, status: 500, body: "Internal Server Error")

    let setup = try s.setup()

    #expect(setup.membersError != nil)
    #expect(setup.keyStatus == "ok")
    #expect(!setup.projects.isEmpty)
  }

  // MARK: Risk 2: pages

  @Test func aMembersListThatNeverEndsStopsAt20PagesAndSaysSo() throws {
    let s = try KeySetupHarness()
    s.fake.replyMembersForever(next: "\(s.fake.appURL)/api/evil/?steal=1")

    let setup = try s.setup()

    #expect(s.fake.restCalls(.members).count == 20)
    #expect(!setup.members.isEmpty)
    #expect(setup.membersError == "The key can read more reviewers than the list shows.")
    #expect(!s.fake.gets.contains { $0.pathOnly.hasPrefix("/api/evil") })
  }

  @Test(arguments: [
    "/api/evil/?steal=1", "http://127.0.0.1:9/api/organizations/x/members/", "https://evil.test/api/",
  ])
  func aNextLinkIsNeverRequested(_ next: String) throws {
    let s = try KeySetupHarness()
    s.fake.replyMembersFirstNext(.string(next.hasPrefix("/") ? "\(s.fake.appURL)\(next)" : next))

    _ = try s.setup()

    #expect(!s.fake.gets.contains { $0.pathOnly.hasPrefix("/api/evil") })
    #expect(s.fake.restCalls(.members).allSatisfy { Set($0.query.keys) == ["limit", "offset"] })
  }
}

/// `sb self-driving setup`, `key`, and `settings --disable`.
@Suite(.blocking(timeLimit: .seconds(120))) struct SelfDrivingSetupCLITests {
  @Test func setupPrintsTheProjectsAndTheReviewersToPick() throws {
    let s = try KeySetupHarness()

    let out = try s.sbd.sb("self-driving", "setup")

    #expect(out.contains("projects:"))
    #expect(out.contains("2  Default project"))
    #expect(out.contains("7  Flags"))
    #expect(out.contains("reviewers you can pick:"))
    #expect(out.contains("\(grace)  Grace Hopper  grace@example.com"))
  }

  @Test func setupJSONIsTheOpsAnswer() throws {
    let s = try KeySetupHarness()

    let printed = try JSONCoding.decode(SelfDrivingSetup.self, from: try s.sbd.sb("self-driving", "setup", "--json"))

    #expect(printed == (try s.setup()))
  }

  @Test func setupWithNoKeySaysSoWithoutTheManualKeychainCommand() throws {
    let s = try KeySetupHarness(stored: nil)

    let r = try s.sbd.run(["self-driving", "setup"])

    #expect((r.stdout + r.stderr).contains("no PostHog key"), "\(r.stdout)\(r.stderr)")
    #expect(!(r.stdout + r.stderr).contains("security add-generic-password"))
  }

  @Test func keyReadsTheKeyFromStdinAndSavesIt() throws {
    let s = try KeySetupHarness(stored: nil)

    let r = try s.sb(["self-driving", "key"], stdin: "\(pastedKey)\n")

    #expect(r.status == 0, "\(r.stderr)")
    #expect(s.security.items == [NSUserName(): pastedKey])
  }

  @Test func keyCheckChecksWithoutWriting() throws {
    let s = try KeySetupHarness()

    let r = try s.sb(["self-driving", "key", "--check"], stdin: "\(pastedKey)\n")

    #expect(r.status == 0, "\(r.stderr)")
    #expect(s.fake.restCalls(.currentKey).first?.authorization == "Bearer \(pastedKey)")
    #expect(s.security.writes.isEmpty)
    #expect(s.security.items == [NSUserName(): storedKey])
  }

  /// A key given as an argument would land in shell history and `ps`.
  @Test func keyRefusesAKeyGivenAsAnArgument() throws {
    let s = try KeySetupHarness()

    let r = try s.sb(["self-driving", "key", pastedKey], stdin: "\(pastedKey)\n")

    #expect(r.status != 0)
    #expect(s.fake.requests.isEmpty)
    #expect(s.security.writes.isEmpty)
  }

  /// A misspelled --check would otherwise save the key.
  @Test(arguments: [["--check-only"], ["--chek"], ["--project", "2"]])
  func keyRefusesAFlagItDoesNotTake(_ flags: [String]) throws {
    let s = try KeySetupHarness()

    let r = try s.sb(["self-driving", "key"] + flags, stdin: "\(pastedKey)\n")

    #expect(r.status != 0)
    #expect(s.fake.requests.isEmpty)
    #expect(s.security.writes.isEmpty)
  }

  @Test func keyOfARefusedKeySaysPostHogDoesNotKnowIt() throws {
    let s = try KeySetupHarness()
    s.fake.fail(.currentKey, status: 401, body: #"{"detail":"Invalid personal API key."}"#)

    let r = try s.sb(["self-driving", "key"], stdin: "\(pastedKey)\n")

    #expect((r.stdout + r.stderr).contains("doesn't know this key"), "\(r.stdout)\(r.stderr)")
    #expect(r.status != 0)
    #expect(s.security.writes.isEmpty)
  }

  @Test func keyWithJSONFailsForARefusedKey() throws {
    let s = try KeySetupHarness()
    s.fake.fail(.currentKey, status: 401, body: #"{"detail":"Invalid personal API key."}"#)

    let r = try s.sb(["self-driving", "key", "--json"], stdin: "\(pastedKey)\n")

    #expect(JSON.parse(r.stdout)?["saved"] == false, "\(r.stdout)")
    #expect(r.status != 0)
  }

  @Test func disableTurnsTheFeatureOff() throws {
    let s = try KeySetupHarness(enabled: true, reviewers: [grace])

    try s.sbd.sb("self-driving", "settings", "--disable")

    #expect(try s.section()["enabled"] == false)
  }

  @Test func enableAndDisableTogetherDieAndLeaveConfigAsItWas() throws {
    let s = try KeySetupHarness()
    let before = try s.configText()

    let r = try s.sbd.run(["self-driving", "settings", "--enable", "--disable"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("pass --enable or --disable, not both"))
    #expect(try s.configText() == before)
  }

  @Test func theCLIFlagsStillTurnTheFeatureOn() throws {
    let s = try KeySetupHarness()

    try s.sbd.sb("self-driving", "settings", "--enable", "--project", "2", "--reviewer", grace)

    #expect(try s.sbd.client.call("selfdriving", [:], as: SelfDrivingList.self).shown)
  }

  @Test func aMissingKeyHintNamesSbSelfDrivingKeyAndThePresetLink() throws {
    let s = try KeySetupHarness(stored: nil, enabled: true, reviewers: [grace])
    _ = try s.refresh()

    let r = try s.sbd.run(["self-driving"])
    let out = r.stdout + r.stderr

    #expect(out.contains("sb self-driving key"), "\(out)")
    #expect(out.contains("/settings/user-api-keys?preset=agent_cli"), "\(out)")
    #expect(!out.contains("security add-generic-password"), "\(out)")
  }

  @Test func theOffHintPointsAtSettings() throws {
    let s = try KeySetupHarness()

    let out = try s.sbd.sb("self-driving")

    #expect(out.contains("Settings ▸ Self-driving"))
    #expect(out.contains("sb self-driving setup"))
  }

  /// Parity: the pane's save sends `selfdriving-settings` with all four fields, as `saveSelfDrivingSettings` builds
  /// them. The CLI's flags for the same picks leave config.json's section the same.
  @Test func thePanesSaveAndTheCLIFlagsSaveTheSameSection() throws {
    let cli = try KeySetupHarness()
    let pane = try KeySetupHarness()

    try cli.sbd.sb(
      "self-driving", "settings", "--enable", "--project", "7", "--reviewer", grace, "--reviewer", barbara, "--tag",
      "feature-flags")
    _ = try pane.sbd.client.call(
      "selfdriving-settings",
      [
        "enabled": true, "projectId": 7, "reviewers": [.string(grace), .string(barbara)],
        "tags": ["feature-flags"],
      ])

    let fields = ["enabled", "projectId", "reviewers", "tags"]
    #expect(fields.map { try? cli.section()[$0] } == fields.map { try? pane.section()[$0] })
  }
}

/// Risk 4: the key reaches no reply, `sb` output, log line, activity event, or `security` argument.
@Suite(.blocking(timeLimit: .seconds(120))) struct SelfDrivingSetupKeyHygieneTests {
  enum Leak: String, CaseIterable, Sendable {
    case saved, refused, serverError, listsEcho, labelEcho, securityEcho, stdoutEcho
  }

  @Test(arguments: Leak.allCases)
  func theKeyAppearsNowhereAfterASaveOrARefusal(_ leak: Leak) throws {
    let s = try KeySetupHarness()
    try s.sbd.sb("activity", "on")
    switch leak {
    case .saved: break
    case .refused: s.fake.fail(.currentKey, status: 401, body: #"{"detail":"\#(echo)"}"#)
    case .serverError: s.fake.fail(.currentKey, status: 500, body: echo)
    case .listsEcho:
      s.fake.fail(.projects, status: 500, body: echo)
      s.fake.fail(.members, status: 403, body: #"{"detail":"\#(echo)"}"#)
    case .labelEcho: s.fake.replyCurrentKey(["label": .string(echo)])
    case .securityEcho: try s.security.write(.failEcho)
    case .stdoutEcho: try s.security.write(.stdoutEchoNoStore)
    }
    var seen: [String] = []

    seen.append("check: \(s.keyOutcome(pastedKey, save: false).text)")
    seen.append("save: \(s.keyOutcome(pastedKey).text)")
    seen.append("setup: \(s.setupOutcome().text)")
    for args in [["self-driving", "setup"], ["self-driving", "setup", "--json"]] {
      let r = try s.sbd.run(args)
      seen.append("sb \(args.joined(separator: " ")): \(r.stdout)\(r.stderr)")
    }
    for args in [["self-driving", "key", "--json"], ["self-driving", "key", "--check"]] {
      let r = try s.sb(args, stdin: "\(pastedKey)\n")
      seen.append("sb \(args.joined(separator: " ")): \(r.stdout)\(r.stderr)")
    }
    seen.append("sbd.log: \(try String(contentsOfFile: s.sbd.home.log, encoding: .utf8))")
    seen += try s.sbd.activityRows().map { "activity: \($0.data.text)" }
    seen += s.security.calls.map { "security argv: \($0)" }

    #expect(s.fake.gets.contains { $0.authorization == "Bearer \(pastedKey)" })
    for text in seen {
      #expect(!text.contains(pastedKey), "\(leak): \(text)")
      #expect(!text.contains(storedKey), "\(leak): \(text)")
    }
  }
}
