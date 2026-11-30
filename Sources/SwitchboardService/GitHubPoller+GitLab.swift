import Foundation
import SwitchboardCore

/// Looks up and reads GitLab merge requests. The token comes from `glab`, or
/// from `GITLAB_TOKEN` in config.json's `env`, or from the process environment
/// for the host that variable applies to. A failure of one merge request is
/// logged once per host until a later read succeeds. GitHub's requests are
/// caught around these calls, and the GitHub error is rethrown after the
/// merge requests are read.
extension GitHubPoller {
  /// The node id of each key's merge request, or nil when the project has
  /// none. A key whose request failed is left out, so the next poll asks again.
  func lookUpGitLab(_ keys: [PRKey]) -> [PRKey: String?] {
    var found: [PRKey: String?] = [:]
    for key in keys {
      do {
        switch key {
        case .gitlabBranch(let host, let project, let branch, let source):
          found[key] = try gitlabBranchID(host: host, project: project, branch: branch, source: source)
        case .gitlabNumber(let host, let project, let number):
          found[key] = try gitlabNumberID(host: host, project: project, number: number)
        case .branch, .number:
          break
        }
      } catch {
        logGitLabFailure(key, error)
      }
    }
    return found
  }

  /// Reads each merge request and stores it. Returns the ids GitLab reports
  /// gone. A merge request whose read fails in another way keeps its last read.
  func readGitLab(_ ids: [String], now: Int64) -> Set<String> {
    var gone: Set<String> = []
    for id in ids {
      guard let ref = GitLab.ref(id) else { continue }
      do {
        let (status, json) = try gitlabGET(
          ref.host, "projects/\(GitLab.pathID(ref.project))/merge_requests/\(ref.number)")
        if status == 404 {
          gone.insert(id)
          continue
        }
        guard status == 200, let json else {
          logGitLabOnce(
            "status \(ref.host)",
            "gitlab: \(ref.project)!\(ref.number) answered \(status) \(GitHub.message(json))")
          continue
        }
        let approvals = gitlabApprovals(ref)
        let project = try gitlabProject(ref.host, ref.project)
        guard
          let pr = GitLab.pullRequest(
            mr: json, approvals: approvals, host: ref.host, project: ref.project,
            defaultBranch: project?.defaultBranch, mergeTrain: project?.mergeTrains == true)
        else {
          continue
        }
        clearGitLabLog(ref.host)
        store(pr, comments: [], polled: now)
      } catch {
        let host = ref.host
        logGitLabOnce("error \(host)", "gitlab: \(error)")
      }
    }
    return gone
  }

  /// Merges the merge request when its head is still `pr.headSha`. GitLab
  /// refuses the merge otherwise. Returns by throwing GitLab's error.
  func mergeGitLab(_ pr: PullRequest) throws {
    guard let ref = GitLab.ref(pr.id) else { throw APIError("\(pr.url) is not a GitLab merge request") }
    let (status, json) = try gitlabSend(
      ref.host, "projects/\(GitLab.pathID(ref.project))/merge_requests/\(ref.number)/merge", method: "PUT",
      body: .object(["sha": .string(pr.headSha)]))
    guard status == 200 || status == 201 else {
      throw APIError("GitLab answered \(status) \(GitHub.message(json))")
    }
  }

  private func gitlabBranchID(host: String, project: String, branch: String, source: String) throws -> String? {
    // The source project is the one the session pushes to. Another fork can
    // have an open merge request from a branch of the same name.
    guard let sourceID = try gitlabProject(host, source)?.id else { return nil }
    let opened = try gitlabMergeRequests(host: host, project: project, branch: branch, state: "opened")
    // Another fork's open merge request must not hide this project's merged one.
    let ours = opened.filter { $0["source_project_id"]?.int == sourceID }
    let list =
      ours.isEmpty
      ? try gitlabMergeRequests(host: host, project: project, branch: branch, state: "all") : ours
    guard let mr = GitLab.choose(list, sourceProjectID: sourceID), let number = mr["iid"]?.int else { return nil }
    return GitLab.page(host: host, project: project, number: number)
  }

  private func gitlabNumberID(host: String, project: String, number: Int) throws -> String? {
    let (status, _) = try gitlabGET(host, "projects/\(GitLab.pathID(project))/merge_requests/\(number)")
    if status == 404 { return nil }
    guard status == 200 else { throw APIError("GitLab \(host) \(project)!\(number) answered \(status)") }
    return GitLab.page(host: host, project: project, number: number)
  }

  private func gitlabMergeRequests(host: String, project: String, branch: String, state: String) throws -> [JSON] {
    let (status, json) = try gitlabGET(
      host, "projects/\(GitLab.pathID(project))/merge_requests",
      [
        "source_branch": branch, "state": state, "scope": "all", "order_by": "created_at", "sort": "desc",
        "per_page": "20",
      ])
    if status == 404 { return [] }
    guard status == 200, let list = json?.array else {
      throw APIError("GitLab \(host) \(project) merge requests answered \(status) \(GitHub.message(json))")
    }
    return list
  }

  /// The project's id, default branch, and whether it uses a merge train, or
  /// nil when GitLab has no such project. Cached for the life of this sbd.
  /// The default branch is what blocks a merge request that targets another
  /// branch. A merge train keeps the Merge button hidden, because the merge
  /// API merges at once and skips the train.
  private func gitlabProject(_ host: String, _ project: String) throws -> GitLabProjectInfo? {
    let key = "\(host)\n\(project.lowercased())"
    if let info = gitlabProjects[key] { return info }
    let (status, json) = try gitlabGET(host, "projects/\(GitLab.pathID(project))")
    if status == 404 { return nil }
    guard status == 200, let id = json?["id"]?.int else {
      throw APIError("GitLab \(host) projects/\(project) answered \(status) \(GitHub.message(json))")
    }
    let info = GitLabProjectInfo(
      id: id, defaultBranch: json?["default_branch"]?.string,
      mergeTrains: json?["merge_trains_enabled"]?.bool == true)
    gitlabProjects[key] = info
    return info
  }

  /// The approvals object, or nil when the read failed. A 404 means the
  /// merge request needs no approval rules.
  private func gitlabApprovals(_ ref: GitLab.Ref) -> JSON? {
    do {
      let (status, json) = try gitlabGET(
        ref.host, "projects/\(GitLab.pathID(ref.project))/merge_requests/\(ref.number)/approvals")
      if status == 404 { return .object(["approvals_required": .number(0), "approved": .bool(false)]) }
      guard status == 200 else {
        logGitLabOnce("status \(ref.host)", "gitlab: approvals for \(ref.project)!\(ref.number) answered \(status)")
        return nil
      }
      return json
    } catch {
      logGitLabOnce("error \(ref.host)", "gitlab: approvals for \(ref.project)!\(ref.number): \(error)")
      return nil
    }
  }

  private func gitlabGET(_ host: String, _ path: String, _ query: [String: String] = [:]) throws -> (Int, JSON?) {
    try gitlabSend(host, path, method: "GET", query: query, body: nil)
  }

  private func gitlabSend(_ host: String, _ path: String, method: String, query: [String: String] = [:], body: JSON?)
    throws -> (Int, JSON?)
  {
    if gitlabHTTP.withLock({ $0.pausedUntil }) > nowMs() { throw APIError("paused after a GitLab rate limit") }
    if gitlabHTTP.withLock({ $0.unreachableUntil[host] ?? 0 }) > nowMs() {
      throw APIError("GitLab \(host) is unreachable")
    }
    if gitlabHTTP.withLock({ $0.unauthorizedUntil[host] ?? 0 }) > nowMs() {
      throw APIError("GitLab \(host) rejected the token")
    }
    guard let url = gitlabURL(host, path, query) else { throw APIError("bad GitLab url \(host) \(path)") }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.httpMethod = method
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let body {
      request.httpBody = Data(body.text.utf8)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let token = try gitlabCredential(host)
    func attempt(_ token: String) throws -> (Int, [String: String], Data) {
      var req = request
      req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      do {
        return try client.transport(req)
      } catch {
        let until = nowMs() + 60_000
        gitlabHTTP.withLock { $0.unreachableUntil[host] = max($0.unreachableUntil[host] ?? 0, until) }
        throw error
      }
    }
    var (status, headers, data) = try attempt(token)
    // A 401 drops the cached token and asks glab once more. GitLab accepts a
    // personal access token and an OAuth token as Bearer. If glab returns the
    // same token, the read stays unauthorized until the stored token changes.
    if status == 401 {
      gitlabHTTP.withLock { $0.credentials[host] = nil }
      if let fresh = gitlabToken(host), fresh != token {
        gitlabHTTP.withLock { $0.credentials[host] = fresh }
        (status, headers, data) = try attempt(fresh)
      }
      if status == 401 {
        let until = nowMs() + 60_000
        gitlabHTTP.withLock { $0.unauthorizedUntil[host] = max($0.unauthorizedUntil[host] ?? 0, until) }
      }
    }
    if status == 429 {
      let header = headers.first { $0.key.lowercased() == "retry-after" }?.value
      let retry = Double(header ?? "") ?? 60
      let until = nowMs() + Int64(retry * 1000)
      gitlabHTTP.withLock { $0.pausedUntil = max($0.pausedUntil, until) }
      throw APIError("GitLab rate limit")
    }
    if status == 200 { clearGitLabLog(host) }
    return (status, JSON.parse(data))
  }

  private func gitlabURL(_ host: String, _ path: String, _ query: [String: String]) -> URL? {
    var text = "https://\(host)/api/v4/\(path)"
    if !query.isEmpty {
      let items = query.keys.sorted().map { key in
        let value =
          query[key]?.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? ""
        return "\(key.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? key)=\(value)"
      }
      text += "?" + items.joined(separator: "&")
    }
    return URL(string: text)
  }

  /// Unreserved characters, so a branch name's slash is encoded and `%2F` in
  /// a project id is left to the path, which is already encoded.
  private var queryAllowed: CharacterSet {
    CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
  }

  private func gitlabCredential(_ host: String) throws -> String {
    if let cached = gitlabHTTP.withLock({ $0.credentials[host] }) { return cached }
    guard let token = gitlabToken(host) else {
      throw APIError("no GitLab token for \(host); run `glab auth login`")
    }
    gitlabHTTP.withLock { $0.credentials[host] = token }
    return token
  }

  /// What `glab config get token` did. A failure is not the same as a missing
  /// command or a blank line, so each one is logged on its own.
  private enum GlabToken {
    case value(String)
    case missing
    case failed(String)
    case empty
  }

  /// `glab config get token` for the host, else a token from config.json's
  /// `env`, else the process environment when that variable applies to the
  /// host. glab is run without `GITLAB_TOKEN`, `GITLAB_ACCESS_TOKEN`, and
  /// `OAUTH_TOKEN`, because it would print the environment's token for every
  /// host and skip the host check below.
  private func gitlabToken(_ host: String) -> String? {
    switch glabToken(host) {
    case .value(let token):
      return token
    case .missing:
      logGitLabOnce(
        "missing",
        "gitlab: can't find \(gitlab.glab); merge requests aren't read until glab is installed and signed in")
    case .failed(let problem):
      logGitLabOnce("glab-failed \(host)", "gitlab: glab config get token --host \(host) failed: \(problem)")
    case .empty:
      logGitLabOnce("glab-empty \(host)", "gitlab: glab printed no token for \(host)")
    }
    return gitlabTokenFromEnvironment(host)
  }

  private func glabToken(_ host: String) -> GlabToken {
    guard let glab = findExecutable(gitlab.glab) else { return .missing }
    var env = ProcessInfo.processInfo.environment
    for key in ["GITLAB_TOKEN", "GITLAB_ACCESS_TOKEN", "OAUTH_TOKEN"] { env[key] = nil }
    guard let result = try? runCommand(glab, ["config", "get", "token", "--host", host], env: env) else {
      return .failed("couldn't run \(gitlab.glab)")
    }
    guard result.status == 0 else { return .failed(result.problem) }
    let token = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    if token.isEmpty || token.contains(where: \.isWhitespace) { return .empty }
    return .value(token)
  }

  private func logGitLabOnce(_ key: String, _ line: String) {
    let first = gitlabHTTP.withLock { state -> Bool in
      if state.logged.contains(key) { return false }
      state.logged.insert(key)
      return true
    }
    if first { logLine(line) }
  }

  /// One line per host for a skipped, paused, or rejected read. The next 200 clears it.
  private func logGitLabFailure(_ key: PRKey, _ error: Error) {
    switch key {
    case .gitlabBranch(let host, _, _, _), .gitlabNumber(let host, _, _):
      logGitLabOnce("error \(host)", "gitlab: \(error)")
    case .branch, .number:
      logLine("gitlab: \(error)")
    }
  }

  private func clearGitLabLog(_ host: String) {
    gitlabHTTP.withLock { state in
      state.logged.remove("error \(host)")
      state.logged.remove("status \(host)")
    }
  }

  /// `GITLAB_TOKEN` in config.json's `env` applies first. The launchd agent
  /// sets only `SB_HOME`, so it never sees the user's shell. The process
  /// environment is the fallback. The token applies to gitlab.com, or to the
  /// host `GITLAB_HOST` names.
  private func gitlabTokenFromEnvironment(_ host: String) -> String? {
    if let token = gitlabToken(in: service.config.env, host: host) { return token }
    return gitlabToken(in: ProcessInfo.processInfo.environment, host: host)
  }

  private func gitlabToken(in env: [String: String], host: String) -> String? {
    let named = env["GITLAB_HOST"] ?? env["GITLAB_URI"] ?? env["GL_HOST"]
    let applies = named.map { gitlabHost($0) == host } ?? (host == "gitlab.com")
    guard applies else { return nil }
    for key in ["GITLAB_TOKEN", "GITLAB_ACCESS_TOKEN", "OAUTH_TOKEN"] {
      let token = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !token.isEmpty, !token.contains(where: \.isWhitespace) { return token }
    }
    return nil
  }

  /// The host of a GitLab address, which may be a bare hostname or a URL.
  private func gitlabHost(_ text: String) -> String {
    if let host = URL(string: text)?.host?.lowercased(), text.contains("://") { return host }
    return text.lowercased().split(separator: "/").first.map(String.init) ?? text.lowercased()
  }
}
