import Foundation
import SwitchboardCore

/// Setup checks a key, saves it to the login Keychain, and lists the projects and members that the key can read. Setup
/// runs whether or not the view shows, because setup is how the user gets there.
extension SelfDrivingPoller {
  /// What the stored key can see. It never writes.
  func setup() -> SelfDrivingSetup {
    let s = currentSettings
    let key: String
    do {
      key = try PostHogKey.read(security: s.security)
    } catch {
      return SelfDrivingSetup(keyError: SelfDrivingError(wrapping: error))
    }
    return Self.setup(key: key, appURL: s.appURL).setup
  }

  /// Checks a pasted key, and saves it when `save` is true and PostHog knows it. A key that is short on scopes still
  /// saves, because the user adds scopes to the same key in PostHog. Any other answer saves nothing.
  func checkKey(_ text: String, save: Bool) -> SelfDrivingKeyResult {
    let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let s = currentSettings
    guard SelfDriving.isKeyShaped(key) else {
      return refused(
        SelfDrivingError(code: .refused, message: "That doesn't look like a PostHog personal API key."), s)
    }
    var (setup, known) = Self.setup(key: key, appURL: s.appURL)
    guard known else {
      return refused(
        setup.keyError ?? SelfDrivingError(code: .other, message: "PostHog didn't say whether it knows the key"), s)
    }
    guard save else { return SelfDrivingKeyResult(saved: false, setup: setup) }
    do {
      try PostHogKey.save(key, security: s.security)
    } catch {
      setup.keyError = SelfDrivingError(wrapping: error)
      return SelfDrivingKeyResult(saved: false, setup: setup)
    }
    logLine("self-driving: saved a PostHog key to the login Keychain")
    if s.shown { refreshLater() }
    return SelfDrivingKeyResult(saved: true, setup: setup)
  }

  /// A key that sbd didn't save. The message says so when a key is stored.
  private func refused(_ error: SelfDrivingError, _ s: SelfDrivingSettings) -> SelfDrivingKeyResult {
    var error = error
    let stored = try? Keychain.account(service: SelfDriving.keychainService, security: s.security)
    if stored != nil { error.message += " The saved key is unchanged." }
    return SelfDrivingKeyResult(saved: false, setup: SelfDrivingSetup(keyError: error))
  }

  /// What the key can see. `known` is true when PostHog answered for the key, which is the only answer that lets sbd
  /// save it.
  static func setup(
    key: String, appURL: String,
    transport: @escaping PostHogHTTP.Transport = PostHogHTTP.live
  ) -> (setup: SelfDrivingSetup, known: Bool) {
    let client: PostHogRESTClient
    let facts: PostHogKeyFacts
    do {
      client = PostHogRESTClient(appURL: try httpURL(appURL, setting: "appURL"), key: key, transport: transport)
      facts = try client.currentKey()
    } catch {
      return (SelfDrivingSetup(keyError: SelfDrivingError(wrapping: error)), false)
    }
    let missing = PostHogScopes.missing(held: facts.scopes)
    var setup = SelfDrivingSetup(
      keyError: missing.isEmpty ? nil : .missingScopes(missing), keyLabel: facts.label)
    guard let organization = facts.organization else {
      let reason =
        "The key is limited to other organizations than the one you last opened in PostHog. Open one of them in PostHog, then check again."
      setup.projectsError = reason
      setup.membersError = reason
      return (setup, true)
    }
    setup.organizationId = organization
    let projects = list("projects", needs: "project:read", missing: missing) {
      try client.projects(organization: organization)
    }
    setup.projects =
      facts.scopedTeams.isEmpty ? projects.rows : projects.rows.filter { facts.scopedTeams.contains($0.id) }
    setup.projectsError = projects.error
    let members = list("reviewers", needs: "organization_member:read", missing: missing) {
      try client.members(organization: organization, owner: facts.userDistinctId)
    }
    setup.members = PostHogREST.sorted(members.rows)
    setup.membersLimited = members.rows.count == 1 && members.rows[0].isKeyOwner
    setup.membersError = members.error
    if members.refused && !facts.scopedTeams.isEmpty {
      setup.membersError =
        "This key is limited to projects, and PostHog lists organization members only for keys with organization access. Use a key with access to the whole organization, or \(SelfDriving.reviewerFlagHint)."
    }
    return (setup, true)
  }

  /// One list that setup reads, unless the key lacks the scope that it needs. `refused` is true when PostHog
  /// refused the read, which it does for the members of a key that is limited to projects.
  private static func list<Row>(
    _ what: String, needs scope: String, missing: [String], read: () throws -> (rows: [Row], cut: Bool)
  ) -> (rows: [Row], error: String?, refused: Bool) {
    if missing.contains(scope) {
      return ([], "Add the \(PostHogScopes.label(scope)) scope to the key to list its \(what).", false)
    }
    do {
      let (rows, cut) = try read()
      let limit = PostHogRESTClient.pageSize * PostHogRESTClient.maxPages
      return (rows, cut ? "PostHog has more than \(limit) \(what), so the list stops there." : nil, false)
    } catch {
      let error = SelfDrivingError(wrapping: error)
      return ([], error.message, error.code != .other)
    }
  }
}
