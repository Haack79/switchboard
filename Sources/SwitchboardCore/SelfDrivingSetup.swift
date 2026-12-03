import Foundation

/// The scopes that self-driving needs from a PostHog personal API key, and PostHog's rules for which held scopes cover
/// them.
public enum PostHogScopes {
  /// `inbox:write` covers the `inbox:read` that the list and the report need. `task:write` starts a run.
  /// `project:read` and `organization_member:read` fill the setup pane's pickers.
  public static let required = ["inbox:write", "task:write", "project:read", "organization_member:read"]

  /// The scope as PostHog's key page names it, such as "Organization member: Read".
  public static func label(_ scope: String) -> String {
    let parts = scope.split(separator: ":", maxSplits: 1).map { $0.replacingOccurrences(of: "_", with: " ") }
    guard parts.count == 2 else { return scope }
    return "\(capitalized(parts[0])): \(capitalized(parts[1]))"
  }

  private static func capitalized(_ word: String) -> String { word.prefix(1).uppercased() + word.dropFirst() }

  /// The scopes of `required` that `held` doesn't cover, in `required` order. The rules match PostHog's server. `*`
  /// covers every scope. `x:write` covers `x:read`. A held `task:<action>` covers `inbox:<action>`. Scopes match
  /// case-sensitively, because PostHog's are lowercase.
  public static func missing(held: [String], required: [String] = required) -> [String] {
    let held = Set(held)
    if held.contains("*") { return [] }
    return required.filter { !covered($0, by: held) }
  }

  private static func covered(_ scope: String, by held: Set<String>) -> Bool {
    let parts = scope.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2 else { return held.contains(scope) }
    let objects = parts[0] == "inbox" ? ["inbox", "task"] : [parts[0]]
    let actions = parts[1] == "read" ? ["read", "write"] : [parts[1]]
    return objects.contains { object in actions.contains { held.contains("\(object):\($0)") } }
  }
}

/// A PostHog project that the key can read.
public struct PostHogProject: Codable, Equatable, Identifiable, Sendable {
  public var id: Int
  public var name: String

  public init(id: Int, name: String) {
    self.id = id
    self.name = name
  }
}

/// A member of the key's PostHog organization, whom the setup pane offers as a reviewer.
public struct PostHogMember: Codable, Equatable, Sendable {
  public var uuid: String
  public var name: String
  public var email: String
  /// Whether the member owns the key.
  public var isKeyOwner: Bool

  public init(uuid: String, name: String, email: String, isKeyOwner: Bool = false) {
    self.uuid = uuid
    self.name = name
    self.email = email
    self.isKeyOwner = isKeyOwner
  }
}

/// What `GET /api/personal_api_keys/@current/` says about a key.
public struct PostHogKeyFacts: Equatable, Sendable {
  public var label: String?
  public var scopes: [String]
  /// The project ids that the key is limited to, or empty when it reaches every project.
  public var scopedTeams: [Int]
  /// The organization ids that the key is limited to, or empty when it reaches every organization.
  public var scopedOrganizations: [String]
  public var userDistinctId: String?
  /// The organization that the key's owner last opened in PostHog.
  public var currentOrganizationId: String?

  public init(
    label: String? = nil, scopes: [String], scopedTeams: [Int] = [], scopedOrganizations: [String] = [],
    userDistinctId: String? = nil, currentOrganizationId: String? = nil
  ) {
    self.label = label
    self.scopes = scopes
    self.scopedTeams = scopedTeams
    self.scopedOrganizations = scopedOrganizations
    self.userDistinctId = userDistinctId
    self.currentOrganizationId = currentOrganizationId
  }

  public init(posthog value: JSON) {
    label = value["label"]?.string
    scopes = value["scopes"]?.strings ?? []
    scopedTeams = value["scoped_teams"]?.array?.compactMap(\.int) ?? []
    scopedOrganizations = value["scoped_organizations"]?.strings ?? []
    userDistinctId = value["user_distinct_id"]?.string
    currentOrganizationId = value["current_organization_id"]?.string
  }

  /// The organization whose projects and members setup lists. A key limited to one organization uses it. Otherwise
  /// the owner's current organization, when the key reaches it. Otherwise nil.
  public var organization: String? {
    if scopedOrganizations.count == 1 { return scopedOrganizations[0] }
    guard let current = currentOrganizationId, scopedOrganizations.isEmpty || scopedOrganizations.contains(current)
    else { return nil }
    return current
  }
}

/// What the setup pane and `sb self-driving setup` show for a key: whether it works, and the projects and members it
/// can read. It never holds the key.
public struct SelfDrivingSetup: Codable, Equatable, Sendable {
  /// Why the key doesn't work, or nil when it does. A `scope` error names the missing scopes in `scopes`.
  public var keyError: SelfDrivingError?
  /// The key's label in PostHog.
  public var keyLabel: String?
  public var organizationId: String?
  public var projects: [PostHogProject] = []
  /// Why the project list is missing or cut short.
  public var projectsError: String?
  /// Sorted by name, then email.
  public var members: [PostHogMember] = []
  /// Why the member list is missing or cut short.
  public var membersError: String?
  /// Whether PostHog listed only the key's owner, as it does for a non-admin when the organization hides its members.
  public var membersLimited = false

  public init(keyError: SelfDrivingError? = nil, keyLabel: String? = nil) {
    self.keyError = keyError
    self.keyLabel = keyLabel
  }

  /// The missing scopes, which only a `scope` error names.
  public var missingScopes: [String] { keyError?.code == .scope ? keyError?.scopes ?? [] : [] }

  /// One row of the reviewer picker.
  public struct ReviewerRow: Equatable, Identifiable, Sendable {
    /// The stored spelling for a stored reviewer, else PostHog's.
    public var uuid: String
    public var name: String
    public var email: String
    public var isKeyOwner: Bool
    /// Whether the member list doesn't hold this stored reviewer.
    public var unknown: Bool
    public var id: String { uuid.lowercased() }
  }

  /// The stored reviewers first, in their order, then the other members. UUIDs match without regard to case. A stored
  /// reviewer that no member matches stays as an unknown row, so a save never drops it.
  public static func reviewerRows(stored: [String], members: [PostHogMember]) -> [ReviewerRow] {
    var byId: [String: PostHogMember] = [:]
    for member in members where byId[member.uuid.lowercased()] == nil { byId[member.uuid.lowercased()] = member }
    var seen = Set<String>()
    var rows: [ReviewerRow] = []
    for uuid in stored where seen.insert(uuid.lowercased()).inserted {
      let member = byId[uuid.lowercased()]
      rows.append(
        ReviewerRow(
          uuid: uuid, name: member?.name ?? "", email: member?.email ?? "", isKeyOwner: member?.isKeyOwner ?? false,
          unknown: member == nil))
    }
    for member in members where seen.insert(member.uuid.lowercased()).inserted {
      rows.append(
        ReviewerRow(
          uuid: member.uuid, name: member.name, email: member.email, isKeyOwner: member.isKeyOwner, unknown: false))
    }
    return rows
  }
}

/// `selfdriving-key`'s answer: whether sbd saved the key, and what the key can see.
public struct SelfDrivingKeyResult: Codable, Equatable, Sendable {
  public var saved: Bool
  public var setup: SelfDrivingSetup

  public init(saved: Bool, setup: SelfDrivingSetup) {
    self.saved = saved
    self.setup = setup
  }
}

/// The pure parts of sbd's client for PostHog's REST API: the error classifier and the list parsers.
public enum PostHogREST {
  /// The error for a REST answer that isn't a 2xx. The caller must redact `body` first.
  public static func classify(status: Int, body: String, host: String) -> SelfDrivingError {
    let detail = JSON.parse(body)?["detail"]?.string
    let excerpt = oneLine(detail ?? body, max: 300)
    switch status {
    case 401:
      return SelfDrivingError(
        code: .refused,
        message: "PostHog at \(host) doesn't know this key. Check that it's a personal API key from this region.")
    case 403:
      if let detail, let match = detail.firstMatch(of: #/API key missing required scope '([^']+)'/#) {
        return .missingScopes([String(match.1)])
      }
      return SelfDrivingError(code: .refused, message: "PostHog refused the key: \(excerpt)")
    default:
      return SelfDrivingError(code: .other, message: "PostHog answered HTTP \(status): \(excerpt)")
    }
  }

  /// The rows of one page of a list, which PostHog sends as `{results, next}` or as a bare array. `more` is true
  /// when `next` says that another page exists.
  public static func page(_ value: JSON) throws -> (rows: [JSON], more: Bool) {
    if let rows = value.array { return (rows, false) }
    guard let rows = value["results"]?.array else {
      throw SelfDrivingError(code: .other, message: "PostHog's list is neither a list nor an object with results")
    }
    let next = value["next"]
    return (rows, next != nil && next != .null)
  }

  public static func project(_ value: JSON) -> PostHogProject? {
    guard let id = value["id"]?.int else { return nil }
    return PostHogProject(id: id, name: value["name"]?.string ?? "Project \(id)")
  }

  /// A member row, whose `user` holds the person. `owner` is the key's `user_distinct_id`.
  public static func member(_ value: JSON, owner: String?) -> PostHogMember? {
    let user = value["user"] ?? value
    guard let uuid = user["uuid"]?.string, !uuid.isEmpty else { return nil }
    let name = [user["first_name"]?.string, user["last_name"]?.string].compactMap { $0 }.joined(separator: " ")
      .trimmingCharacters(in: .whitespaces)
    let distinctId = user["distinct_id"]?.string
    return PostHogMember(
      uuid: uuid, name: name, email: user["email"]?.string ?? "",
      isKeyOwner: owner != nil && distinctId == owner)
  }

  /// Sorts members by name and then by email. The comparison ignores case. A member without a name sorts by email.
  public static func sorted(_ members: [PostHogMember]) -> [PostHogMember] {
    members.sorted {
      let a = ($0.name.isEmpty ? $0.email : $0.name).lowercased()
      let b = ($1.name.isEmpty ? $1.email : $1.name).lowercased()
      return a != b ? a < b : $0.email.lowercased() < $1.email.lowercased()
    }
  }
}
