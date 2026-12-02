import Foundation
import SwitchboardCore
import os

/// Sends requests to GitLab's API with the user's `glab` token. Every caller shares one token per host, the 401
/// retry, and the pauses. A request can run off the poller's queue, so the state sits behind a lock. No request
/// or `glab` call runs while the lock is held.
final class GitLabClient {
  unowned let service: Service
  let settings: GitLabSettings

  /// How long a host that rejected its token, could not be reached, or has no token is skipped.
  static let hostPauseMs: Int64 = 60_000
  static let maxOutagePauseMs: Int64 = 900_000

  /// Sends one HTTP request and returns the status, the headers, and the body. Tests replace it.
  var transport: (URLRequest) throws -> (Int, [String: String], Data) = { try httpRequest($0) }

  /// The environment a token and a `glab` child read. Tests replace it so they don't change the process environment.
  var environment: () -> [String: String] = { ProcessInfo.processInfo.environment }

  /// Writes one line to sbd's log. Tests replace it to count the lines.
  var log: (String) -> Void = { logLine($0) }

  private struct HTTPState {
    var credentials: [String: String] = [:]
    var pausedUntil: Int64 = 0
    var unreachableUntil: [String: Int64] = [:]
    /// How many requests to a host failed in a row, so its pause doubles on each outage.
    var outageStreak: [String: Int] = [:]
    /// When a host's token was rejected, so the next polls skip it instead of asking glab again.
    var unauthorizedUntil: [String: Int64] = [:]
    /// When a host had no token, so the next polls skip it instead of running glab again.
    var noTokenUntil: [String: Int64] = [:]
    /// Log lines already printed, so a missing glab or a dead host doesn't fill the log every poll.
    var logged: Set<String> = []
  }
  private let http = OSAllocatedUnfairLock(initialState: HTTPState())

  init(service: Service, settings: GitLabSettings) {
    self.service = service
    self.settings = settings
  }

  /// Pauses the host after a failed request, for twice as long as the failure before it, up to 15 minutes.
  /// Returns the pause in milliseconds.
  @discardableResult
  func recordOutage(_ host: String, now: Int64 = nowMs()) -> Int64 {
    http.withLock { state in
      if let until = state.unreachableUntil[host], until > now { return until - now }
      let streak = state.outageStreak[host, default: 0]
      state.outageStreak[host] = streak + 1
      let pause = min(Self.hostPauseMs << min(streak, 4), Self.maxOutagePauseMs)
      state.unreachableUntil[host] = now + pause
      return pause
    }
  }

  /// Any answer from the host, whatever its status, ends the run of failures.
  func recordAnswer(_ host: String) {
    http.withLock { $0.outageStreak[host] = nil }
  }

  /// The later time until which every GitLab request waits, after a rate limit.
  var pausedUntil: Int64 { http.withLock { $0.pausedUntil } }

  func get(_ host: String, _ path: String, _ query: [String: String] = [:]) throws -> (Int, JSON?) {
    try send(host, path, method: "GET", query: query, body: nil)
  }

  func send(_ host: String, _ path: String, method: String, query: [String: String] = [:], body: JSON?) throws -> (
    Int, JSON?
  ) {
    if http.withLock({ $0.pausedUntil }) > nowMs() { throw APIError("paused after a GitLab rate limit") }
    if http.withLock({ $0.unreachableUntil[host] ?? 0 }) > nowMs() {
      throw APIError("GitLab \(host) is unreachable")
    }
    if http.withLock({ $0.unauthorizedUntil[host] ?? 0 }) > nowMs() {
      throw APIError("GitLab \(host) rejected the token")
    }
    guard let url = url(host, path, query) else { throw APIError("bad GitLab url \(host) \(path)") }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.httpMethod = method
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let body {
      request.httpBody = Data(body.text.utf8)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let token = try credential(host)
    func attempt(_ token: String) throws -> (Int, [String: String], Data) {
      var req = request
      req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      do {
        let answer = try transport(req)
        recordAnswer(host)
        return answer
      } catch {
        recordOutage(host)
        throw error
      }
    }
    var (status, headers, data) = try attempt(token)
    // A 401 drops the cached token and asks glab once more. GitLab accepts a
    // personal access token and an OAuth token as Bearer. If glab returns the
    // same token, the read stays unauthorized until the stored token changes.
    if status == 401 {
      http.withLock { $0.credentials[host] = nil }
      if let fresh = tokenForHost(host), fresh != token {
        http.withLock { $0.credentials[host] = fresh }
        (status, headers, data) = try attempt(fresh)
      }
      if status == 401 {
        let until = nowMs() + Self.hostPauseMs
        http.withLock { $0.unauthorizedUntil[host] = max($0.unauthorizedUntil[host] ?? 0, until) }
      }
    }
    if status == 429 {
      let header = headers["retry-after"]
      let parsed = Double(header ?? "").flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
      let retry = min(parsed ?? 60, 3600)
      let until = nowMs() + Int64(retry * 1000)
      http.withLock { $0.pausedUntil = max($0.pausedUntil, until) }
      throw APIError("GitLab rate limit")
    }
    return (status, JSON.parse(data))
  }

  func logOnce(_ key: String, _ line: String) {
    let first = http.withLock { state -> Bool in
      if state.logged.contains(key) { return false }
      state.logged.insert(key)
      return true
    }
    if first { log(line) }
  }

  /// One line per lookup key for a failed lookup, until `forget(lookup:)` clears it. A key of its own keeps a
  /// lookup that succeeds from letting a failing one log on every poll.
  func logFailure(_ key: PRKey, _ error: Error) {
    logOnce(Self.lookupLogKey(key), "gitlab: \(error)")
  }

  func forget(lookup key: PRKey) { forget(Self.lookupLogKey(key)) }

  private static func lookupLogKey(_ key: PRKey) -> String { "lookup \(key)" }

  /// Lets `key`'s line print again the next time it fails.
  func forget(_ key: String) {
    _ = http.withLock { $0.logged.remove(key) }
  }

  private func credential(_ host: String) throws -> String {
    if let cached = http.withLock({ $0.credentials[host] }) { return cached }
    if http.withLock({ $0.noTokenUntil[host] ?? 0 }) > nowMs() {
      throw APIError("no GitLab token for \(host)")
    }
    guard let token = tokenForHost(host) else {
      let until = nowMs() + Self.hostPauseMs
      http.withLock { $0.noTokenUntil[host] = max($0.noTokenUntil[host] ?? 0, until) }
      throw APIError("no GitLab token for \(host); run `glab auth login`")
    }
    http.withLock { $0.credentials[host] = token }
    return token
  }

  /// What `glab config get token` did. A failure is not the same as a missing
  /// command or a blank line, so each one is logged on its own.
  private enum GlabToken {
    case value(String)
    case missing
    case failed(String)
    case empty
    /// glab printed its root-level token, which it falls back to for a host it has no entry for.
    case notForHost
  }

  /// `glab config get token` for the host, else a token from config.json's
  /// `env`, else the process environment when that variable applies to the
  /// host. glab is run without `GITLAB_TOKEN`, `GITLAB_ACCESS_TOKEN`, and
  /// `OAUTH_TOKEN`, because it would print the environment's token for every
  /// host and skip the host check below.
  private func tokenForHost(_ host: String) -> String? {
    switch glabToken(host) {
    case .value(let token):
      return token
    case .missing:
      logOnce(
        "missing",
        "gitlab: can't find \(settings.glab); merge requests aren't read until glab is installed and signed in")
    case .failed(let problem):
      logOnce("glab-failed \(host)", "gitlab: glab config get token --host \(host) failed: \(problem)")
    case .empty:
      logOnce("glab-empty \(host)", "gitlab: glab printed no token for \(host)")
    case .notForHost:
      logOnce("glab-root \(host)", "gitlab: glab has no token stored for \(host), only one for every host")
    }
    return tokenFromEnvironment(host)
  }

  /// `glab config get token --host` falls back to the token in glab's root config, or in a `.glab-cli` folder of
  /// the working directory, when the host has none. That token was not stored for the host, so a token that
  /// matches it is refused, and a GitLab host never gets a token meant for another.
  private func glabToken(_ host: String) -> GlabToken {
    guard let glab = findExecutable(settings.glab) else { return .missing }
    var env = environment()
    for key in Self.tokenVariables { env[key] = nil }
    guard let result = try? runCommand(glab, ["config", "get", "token", "--host", host], env: env) else {
      return .failed("couldn't run \(settings.glab)")
    }
    guard result.status == 0 else { return .failed(result.problem) }
    let token = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    if token.isEmpty || token.contains(where: \.isWhitespace) { return .empty }
    guard let root = try? runCommand(glab, ["config", "get", "token"], env: env), root.status == 0 else {
      return .failed("couldn't read glab's root config")
    }
    if root.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == token { return .notForHost }
    return .value(token)
  }

  /// `GITLAB_TOKEN` in config.json's `env` applies first. The launchd agent
  /// sets only `SB_HOME`, so it never sees the user's shell. The process
  /// environment is the fallback. The token applies to one host: the first of
  /// `GITLAB_HOST`, `GITLAB_URI`, and `GL_HOST`, or gitlab.com when none is set.
  private func tokenFromEnvironment(_ host: String) -> String? {
    if let token = token(in: service.config.env, host: host) { return token }
    return token(in: environment(), host: host)
  }

  private func token(in env: [String: String], host: String) -> String? {
    let named = env["GITLAB_HOST"] ?? env["GITLAB_URI"] ?? env["GL_HOST"]
    let applies = named.map { GitLab.hostName($0) == host } ?? (host == "gitlab.com")
    guard applies else { return nil }
    for key in Self.tokenVariables {
      let token = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !token.isEmpty, !token.contains(where: \.isWhitespace) { return token }
    }
    return nil
  }

  private func url(_ host: String, _ path: String, _ query: [String: String]) -> URL? {
    var text = "https://\(host)/api/v4/\(path)"
    if !query.isEmpty {
      let items = query.keys.sorted().map { key in
        let value =
          query[key]?.addingPercentEncoding(withAllowedCharacters: Self.queryAllowed) ?? ""
        return "\(key.addingPercentEncoding(withAllowedCharacters: Self.queryAllowed) ?? key)=\(value)"
      }
      text += "?" + items.joined(separator: "&")
    }
    return URL(string: text)
  }

  /// Unreserved characters, so a branch name's slash is encoded and `%2F` in
  /// a project id is left to the path, which is already encoded.
  private static let queryAllowed: CharacterSet = {
    CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
  }()

  /// The environment variables glab and this client read a token from, in priority order.
  private static let tokenVariables = ["GITLAB_TOKEN", "GITLAB_ACCESS_TOKEN", "OAUTH_TOKEN"]
}
