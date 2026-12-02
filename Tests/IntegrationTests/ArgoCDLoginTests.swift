import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// A private sbd whose `argocd` section points at a FakeArgoCD, a FakeKeychain, and a BrowserStub, so no test reaches
/// ArgoCD or Cognito, reads the login Keychain, or opens a browser. The callback port is a free port, never 8085, so
/// parallel tests and a real login on this Mac don't collide.
private struct ArgoCDSetup {
  let sbd: Instance
  let fake: FakeArgoCD
  let keychain: FakeKeychain
  let browser: BrowserStub
  let callbackPort: Int
  let url: String

  init(
    browser kind: BrowserStub.Kind = .loggingIn, loginTimeoutSeconds: Int = 30, url: String? = nil,
    loginExpSeconds: Int = 3600, wrongState: Bool = false
  ) throws {
    fake = try FakeArgoCD()
    fake.loginExpSeconds = loginExpSeconds
    fake.wrongState = wrongState
    try #require(fake.url.hasPrefix("http://127.0.0.1:"))
    self.url = url ?? fake.url
    sbd = try Instance(startingSbd: false)
    keychain = try FakeKeychain(in: sbd.home.path)
    browser = try BrowserStub(kind, in: sbd.home.path)
    callbackPort = try #require(LocalPort.free())
    try sbd.set(
      "argocd",
      to: [
        "url": .string(self.url), "callbackPort": .number(Double(callbackPort)),
        "loginTimeoutSeconds": .number(Double(loginTimeoutSeconds)), "security": .string(keychain.path),
        "open": .string(browser.path),
      ])
    try sbd.startSbd()
  }

  /// The Keychain account: the URL's host and port.
  var account: String {
    let c = URLComponents(string: url)
    return "\(c?.host ?? ""):\(c?.port ?? 0)"
  }

  func login(_ extra: String...) throws -> CommandResult { try sbd.run(["argocd", "login"] + extra, timeout: 90) }

  func status(_ extra: String...) throws -> CommandResult { try sbd.run(["argocd", "status"] + extra, timeout: 60) }

  func statusJSON() throws -> (status: Int32, value: ArgoCDStatus) {
    let r = try status("--json")
    return (r.status, try JSONCoding.decode(ArgoCDStatus.self, from: r.stdout))
  }

  /// A Keychain item that an earlier login stored.
  func seedLogin(_ refreshToken: String = "sbtest-refresh-seeded") throws {
    let login = ArgoCDStoredLogin(
      refreshToken: refreshToken, user: nil, loggedInAtMs: Int64(Date().timeIntervalSince1970 * 1000))
    try keychain.store(try login.encoded(), account: account)
  }
}

/// sbd's ArgoCD login: `sb argocd login` and `sb argocd status` against a fake ArgoCD and IdP.
@Suite(.blocking(timeLimit: .seconds(180))) struct ArgoCDLoginTests {
  // MARK: Login

  @Test func loginThenStatus() throws {
    let s = try ArgoCDSetup()

    let login = try s.login()
    let status = try s.status()

    #expect(login.status == 0, "\(text(login))")
    #expect(login.stdout.contains("Opening your browser to log in to ArgoCD. If it doesn't open, visit:"))
    #expect(login.stdout.contains(s.fake.issuer + "/authorize?"))
    #expect(status.status == 0, "\(text(status))")
    #expect(status.stdout == "Logged in to ArgoCD at \(s.fake.url) as \(FakeArgoCD.username).\n")
  }

  /// The login ends with the status line, whose user is userinfo's `username` as in `sb argocd status`.
  @Test func loginPrintsTheStatusLine() throws {
    let s = try ArgoCDSetup()

    let login = try s.login()

    #expect(login.status == 0, "\(text(login))")
    #expect(
      login.stdout.hasSuffix("Logged in to ArgoCD at \(s.fake.url) as \(FakeArgoCD.username).\n"), "\(login.stdout)")
  }

  /// The browser goes to the IdP with the CLI client, an S256 challenge, and a redirect to the listener's address.
  @Test func theLoginUsesTheCLIClientAndTheLoopbackRedirect() throws {
    let s = try ArgoCDSetup()

    _ = try s.login()

    let authorize = try #require(s.fake.authorizeRequests.first)
    #expect(authorize["client_id"] == FakeArgoCD.clientID)
    #expect(authorize["redirect_uri"] == "http://127.0.0.1:\(s.callbackPort)/callback")
    #expect(authorize["code_challenge_method"] == "S256")
    #expect(s.fake.codeGrants.count == 1)
    #expect(s.browser.calls.count == 1)
  }

  /// The item is named for the URL's host and port, so this test's login never touches the real item.
  @Test func theLoginStoresTheRefreshTokenInTheKeychain() throws {
    let s = try ArgoCDSetup()

    _ = try s.login()

    let stored = try #require(s.keychain.value(account: s.account))
    #expect(ArgoCDStoredLogin.decode(stored)?.refreshToken == s.fake.issuedRefreshTokens.first)
  }

  @Test func loginJSONPrintsOnlyTheStatus() throws {
    let s = try ArgoCDSetup()

    let login = try s.login("--json")

    #expect(login.status == 0, "\(text(login))")
    #expect(try JSONCoding.decode(ArgoCDStatus.self, from: login.stdout).state == .loggedIn)
    #expect(login.stderr.contains(s.fake.issuer + "/authorize?"))
  }

  // MARK: Status

  @Test(arguments: [[String](), ["status"]])
  func statusWithoutLogin(_ words: [String]) throws {
    let s = try ArgoCDSetup()

    let r = try s.sbd.run(["argocd"] + words, timeout: 60)

    #expect(r.status == 1, "\(text(r))")
    #expect(r.stdout == "Not logged in to ArgoCD. Run sb argocd login.\n")
  }

  @Test func statusJSONWithoutLogin() throws {
    let s = try ArgoCDSetup()

    let (status, value) = try s.statusJSON()

    #expect(status == 1)
    #expect(value.state == .loggedOut)
    #expect(value.url == s.fake.url)
  }

  @Test func statusJSONAfterLogin() throws {
    let s = try ArgoCDSetup()
    _ = try s.login()

    let (status, value) = try s.statusJSON()

    #expect(status == 0)
    #expect(value.state == .loggedIn)
    #expect(value.user == FakeArgoCD.username)
    #expect(value.expiresAtMs != nil)
  }

  // MARK: Failures

  /// A callback whose state is not the login's ends the login before any token request.
  @Test func stateMismatchRejected() throws {
    let s = try ArgoCDSetup(wrongState: true)

    let login = try s.login()

    #expect(login.status != 0, "\(text(login))")
    #expect(login.stderr.contains("the login's callback had the wrong state"), "\(text(login))")
    #expect(s.fake.authorizeRequests.count == 1)
    #expect(s.fake.tokenRequests.isEmpty)
    #expect(s.keychain.value(account: s.account) == nil)
  }

  @Test func callbackTimeout() throws {
    let s = try ArgoCDSetup(browser: .idle, loginTimeoutSeconds: 2)
    let started = Date()

    let login = try s.login()

    #expect(login.status != 0, "\(text(login))")
    #expect(Date().timeIntervalSince(started) < 60 * Instance.timeoutScale)
    #expect(s.keychain.value(account: s.account) == nil)
    let freed = try s.sbd.waitFor(
      "the listener to free its port", fetch: { try? LocalPort.listen(s.callbackPort) }, until: { _ in true })
    close(freed)
  }

  /// A port that another program holds ends the login before the browser opens, with the fix in the error.
  @Test func portInUse() throws {
    let s = try ArgoCDSetup()
    let holder = try LocalPort.listen(s.callbackPort)
    defer { close(holder) }

    let login = try s.login()

    #expect(login.status != 0, "\(text(login))")
    let port = s.callbackPort
    #expect(
      (login.stdout + login.stderr).contains(
        "127.0.0.1:\(port) is in use, so sbd can't receive the login. Close what holds it (lsof -i :\(port)) and run sb argocd login again"
      ), "\(text(login))")
    #expect(s.browser.calls.isEmpty)
  }

  @Test func keychainWriteFailureFailsTheLogin() throws {
    let s = try ArgoCDSetup()
    s.keychain.failWrites()

    let login = try s.login()

    #expect(login.status != 0, "\(text(login))")
    #expect((login.stdout + login.stderr).contains("security exited with status 45"))
    #expect(try s.statusJSON().value.state == .loggedOut)
  }

  // MARK: Refresh

  /// The login's id_token has 30 s left, so the first `token()` refreshes it with the stored refresh token. The refresh's
  /// id_token has an hour, so the second does not.
  @Test func refreshGrantNearExpiry() throws {
    let s = try ArgoCDSetup(loginExpSeconds: 30)
    _ = try s.login()
    let loginRefresh = try #require(s.fake.issuedRefreshTokens.first)

    let first = try s.status()
    let second = try s.status()

    #expect(first.status == 0, "\(text(first))")
    #expect(second.status == 0, "\(text(second))")
    #expect(s.fake.refreshGrants == [loginRefresh])
  }

  /// Cognito sends no refresh token on a refresh, so the item keeps the login's.
  @Test func aRefreshKeepsTheStoredRefreshToken() throws {
    let s = try ArgoCDSetup(loginExpSeconds: 30)
    _ = try s.login()
    let before = s.keychain.value(account: s.account)

    _ = try s.status()

    #expect(s.fake.refreshGrants.count == 1)
    #expect(s.keychain.value(account: s.account) == before)
  }

  /// sbd keeps the id_token only in memory, so a restart costs one refresh.
  @Test func aRestartRefreshesFromTheKeychain() throws {
    let s = try ArgoCDSetup()
    _ = try s.login()
    s.sbd.stopSbd()
    try s.sbd.startSbd()

    let status = try s.status()

    #expect(status.status == 0, "\(text(status))")
    #expect(s.fake.refreshGrants == s.fake.issuedRefreshTokens)
  }

  @Test func refreshFailureMeansLoginNeeded() throws {
    let s = try ArgoCDSetup(loginExpSeconds: 30)
    _ = try s.login()
    s.fake.rejectRefresh = true

    let status = try s.status()
    let json = try s.statusJSON()

    #expect(status.status == 1, "\(text(status))")
    #expect(status.stdout.hasPrefix("The ArgoCD login expired"))
    #expect(status.stdout.hasSuffix("Run sb argocd login.\n"))
    #expect(json.status == 1)
    #expect(json.value.state == .expired)
    #expect(s.keychain.value(account: s.account) != nil)
  }

  @Test func argocdUnreachable() throws {
    let closed = "http://127.0.0.1:\(try #require(LocalPort.free()))"
    let s = try ArgoCDSetup(url: closed)
    try s.seedLogin()

    let status = try s.status()
    let json = try s.statusJSON()

    #expect(status.status == 1, "\(text(status))")
    #expect(status.stdout.hasPrefix("Can't reach ArgoCD at \(closed): "), "\(status.stdout)")
    #expect(status.stdout.hasSuffix(". It is on the PostHog tailnet, so check Tailscale.\n"), "\(status.stdout)")
    #expect(json.status == 1)
    #expect(json.value.state == .unreachable)
  }

  // MARK: sbd stays responsive

  /// The login waits off the state queue, so sbd answers `sb ls` while it waits.
  @Test func sbdAnswersWhileLoginWaits() throws {
    let s = try ArgoCDSetup(browser: .idle, loginTimeoutSeconds: Int(10 * Instance.timeoutScale))
    let login = try BackgroundSb(s.sbd, ["argocd", "login"])
    try s.sbd.waitFor("the login's listener") { LocalPort.accepts(s.callbackPort) }
    let started = Date()

    let ls = try s.sbd.run(["ls"], timeout: 10)

    #expect(ls.status == 0, "\(text(ls))")
    #expect(Date().timeIntervalSince(started) < 5 * Instance.timeoutScale)
    #expect(login.isRunning)
    #expect(try login.finish(within: 60).status != 0)
  }

  // MARK: Secrets

  /// No code, verifier, id_token, refresh token, or value written to the Keychain appears in sbd's log, in
  /// any `sb` output with or without `--json`, or in the arguments of any `security` run. The base64 value matters
  /// on its own, because `security`'s overflow leak prints that form. The fake echoes the refresh token in its
  /// rejection.
  @Test func noSecretInAnyOutput() throws {
    let s = try ArgoCDSetup(loginExpSeconds: 30)
    var seen: [String] = []
    func run(_ args: String...) throws {
      let r = try s.sbd.run(args, timeout: 90)
      seen.append("sb \(args.joined(separator: " ")): exit \(r.status)\n\(r.stdout)\n\(r.stderr)")
    }

    try run("argocd", "login")
    try run("argocd", "status")
    try run("argocd", "status", "--json")
    try run("argocd", "login", "--json")
    s.fake.rejectRefresh = true
    try run("argocd", "status")
    try run("argocd", "status", "--json")
    try run("argocd")
    seen.append("sbd.log: \(try String(contentsOfFile: s.sbd.home.log, encoding: .utf8))")
    seen.append("security argv: \(s.keychain.calls.joined(separator: "\n"))")
    seen.append("open argv: \(s.browser.calls.joined(separator: "\n"))")

    let secrets =
      s.fake.issuedCodes + s.fake.receivedVerifiers + s.fake.issuedIDTokens + s.fake.issuedRefreshTokens
      + s.keychain.written
    #expect(s.fake.issuedCodes.count == 2)
    #expect(s.fake.receivedVerifiers.count == 2)
    #expect(s.fake.issuedIDTokens.count >= 3)
    #expect(s.fake.issuedRefreshTokens.count == 2)
    #expect(s.keychain.written.count == 2)
    #expect(secrets.allSatisfy { $0.count >= 20 })
    #expect(s.keychain.calls.contains("-i"))
    #expect(!s.keychain.calls.contains { $0.contains("add-generic-password") })
    for output in seen {
      for secret in secrets {
        #expect(!output.contains(secret), "\(output)")
      }
    }
  }
}
