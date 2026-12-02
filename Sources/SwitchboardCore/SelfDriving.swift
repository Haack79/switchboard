import Foundation

/// config.json's `selfDriving` section: the PostHog project and reviewers whose self-driving inbox reports sbd lists.
public struct SelfDrivingSettings: Codable, Equatable, Sendable {
  public var enabled = false
  public var projectId = 2
  /// The user UUIDs of the PostHog people whose suggested reports the list holds.
  public var reviewers: [String] = []
  /// The report tags that the app's "flags" filter keeps.
  public var tags = ["feature-flags", "cohorts", "realtime-cohorts"]
  /// PostHog's MCP endpoint. A test points it at a fake on 127.0.0.1.
  public var url = "https://mcp.posthog.com/mcp"
  /// The PostHog app that the links open.
  public var appURL = "https://us.posthog.com"
  /// How often sbd reads the list while it is shown. 0 turns the timer off.
  public var pollSeconds: Double = 600
  /// The program that sbd runs to read the key from the login Keychain. A test points it at a stub, so no test reads
  /// the user's Keychain.
  public var security = "/usr/bin/security"

  public init() {}

  /// Whether the app shows the Self-driving view. A missing or bad key does not hide it, because the view shows how
  /// to add one.
  public var shown: Bool { enabled && projectId > 0 && !reviewers.isEmpty }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = SelfDrivingSettings()
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
    projectId = try c.decodeIfPresent(Int.self, forKey: .projectId) ?? d.projectId
    reviewers = try c.decodeIfPresent([String].self, forKey: .reviewers) ?? d.reviewers
    tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? d.tags
    url = try c.decodeIfPresent(String.self, forKey: .url) ?? d.url
    appURL = try c.decodeIfPresent(String.self, forKey: .appURL) ?? d.appURL
    pollSeconds = try c.decodeIfPresent(Double.self, forKey: .pollSeconds) ?? d.pollSeconds
    security = try c.decodeIfPresent(String.self, forKey: .security) ?? d.security
  }
}

/// One row of PostHog's self-driving inbox.
public struct InboxReport: Codable, Equatable, Identifiable, Sendable {
  public var id: String
  public var title: String
  public var summaryLead: String?
  /// `P0` to `P4`, or nil when PostHog sends none.
  public var priority: String?
  public var tags: [String]
  /// owner/name
  public var repoSlug: String?
  /// Whether one of the configured reviewers is a suggested reviewer of the report.
  public var isSuggestedReviewer: Bool
  /// An ISO 8601 time, as PostHog sends it.
  public var createdAt: String?
  /// The report's page in PostHog.
  public var posthogURL: String

  /// `createdAt` in ms, or nil when it is missing or not a time.
  public var createdMs: Int64? { createdAt.flatMap(GitHubEventStream.milliseconds) }

  public init(
    id: String, title: String, summaryLead: String? = nil, priority: String? = nil, tags: [String] = [],
    repoSlug: String? = nil, isSuggestedReviewer: Bool = false, createdAt: String? = nil, posthogURL: String
  ) {
    self.id = id
    self.title = title
    self.summaryLead = summaryLead
    self.priority = priority
    self.tags = tags
    self.repoSlug = repoSlug
    self.isSuggestedReviewer = isSuggestedReviewer
    self.createdAt = createdAt
    self.posthogURL = posthogURL
  }

  /// A report from PostHog's snake-case fields. A missing or empty `_posthogUrl` falls back to the report's link.
  public init(posthog value: JSON, appURL: String, projectId: Int) throws {
    guard let id = value["id"]?.string, !id.isEmpty else {
      throw SelfDrivingError(code: .other, message: "PostHog sent a report without an id")
    }
    self.id = id
    title = value["title"]?.string ?? ""
    summaryLead = value["summary_lead"]?.string
    priority = value["priority"]?.string
    tags = value["tags"]?.array?.compactMap(\.string) ?? []
    repoSlug = value["repo_slug"]?.string
    isSuggestedReviewer = value["is_suggested_reviewer"]?.bool ?? false
    createdAt = value["created_at"]?.string
    posthogURL =
      value["_posthogUrl"]?.string.flatMap { $0.isEmpty ? nil : $0 }
      ?? SelfDriving.reportURL(appURL: appURL, projectId: projectId, id: id)
  }

  /// The reports of an `inbox-reports-list` answer, which is an object with `results` or a bare array.
  public static func list(from value: JSON, appURL: String, projectId: Int) throws -> [InboxReport] {
    guard let rows = value.array ?? value["results"]?.array else {
      throw SelfDrivingError(
        code: .other, message: "PostHog's list of reports is neither a list nor an object with results")
    }
    return try rows.map { try InboxReport(posthog: $0, appURL: appURL, projectId: projectId) }
  }
}

/// A report as `inbox-reports-retrieve` answers it: the row and the fields that only the detail has.
public struct InboxReportDetail: Codable, Equatable, Sendable {
  public var report: InboxReport
  /// Markdown.
  public var summary: String
  public var signalCount: Int?
  /// `unclaimed`, `working`, `in_review`, or `done`, or nil when PostHog sends none.
  public var workState: String?
  /// The name or email of the person who claimed the report.
  public var assignee: String?
  public var implementationPRURL: String?

  public static func parse(_ value: JSON, appURL: String, projectId: Int) throws -> InboxReportDetail {
    let report = try InboxReport(posthog: value, appURL: appURL, projectId: projectId)
    return InboxReportDetail(
      report: report, summary: value["summary"]?.string ?? report.summaryLead ?? "",
      signalCount: value["signal_count"]?.int, workState: value["work_state"]?.string,
      assignee: value["assignee"].flatMap(person),
      implementationPRURL: value["implementation_pr_url"]?.string.flatMap { $0.isEmpty ? nil : $0 })
  }

  /// PostHog sends a claim object whose `user` holds the person. An older answer sends a string.
  private static func person(_ value: JSON) -> String? {
    if let text = value.string { return text.isEmpty ? nil : text }
    let user = value["user"] ?? value
    let name = [user["first_name"]?.string, user["last_name"]?.string].compactMap { $0 }.joined(separator: " ")
      .trimmingCharacters(in: .whitespaces)
    if !name.isEmpty { return name }
    return user["email"]?.string.flatMap { $0.isEmpty ? nil : $0 }
  }
}

/// What `inbox-report-actions-run` started. A set `runError` means PostHog made the task but its run did not start.
public struct SelfDrivingRun: Codable, Equatable, Sendable {
  public var taskURL: String
  public var runError: String?

  public init(taskURL: String, runError: String?) {
    self.taskURL = taskURL
    self.runError = runError
  }

  public static func parse(_ value: JSON) throws -> SelfDrivingRun {
    guard let taskURL = value["task_url"]?.string, !taskURL.isEmpty else {
      throw SelfDrivingError(
        code: .other,
        message: "PostHog's answer to the run has no task_url, so the run may have started. Check the report in PostHog"
      )
    }
    return SelfDrivingRun(taskURL: taskURL, runError: value["run_error"]?.string.flatMap { $0.isEmpty ? nil : $0 })
  }
}

/// Why a read or a run of PostHog failed. Its description is its message, which never holds the key.
public struct SelfDrivingError: Error, Codable, Equatable, Sendable, CustomStringConvertible, LocalizedError {
  public enum Code: String, Codable, Sendable {
    /// The login Keychain has no key.
    case noKey
    /// PostHog refused the key.
    case refused
    /// The key lacks a scope that the tool needs.
    case scope
    case other
  }

  public var code: Code
  public var message: String
  /// The scopes that a `scope` error names.
  public var scopes: [String]

  public init(code: Code, message: String, scopes: [String] = []) {
    self.code = code
    self.message = message
    self.scopes = scopes
  }

  /// The `scope` error for a key that lacks the scopes, named as PostHog's key page names them.
  public static func missingScopes(_ scopes: [String]) -> SelfDrivingError {
    SelfDrivingError(
      code: .scope,
      message:
        "The PostHog key is missing \(scopes.map(PostHogScopes.label).joined(separator: ", ")). Add them to the key in PostHog. The key needs \(SelfDriving.keyScopes). \(SelfDriving.scopeDelay)",
      scopes: scopes)
  }

  /// The error itself when it is a `SelfDrivingError`, else an `other` error with its text.
  public init(wrapping error: Error) {
    if let error = error as? SelfDrivingError {
      self = error
    } else {
      self.init(code: .other, message: "\(error)")
    }
  }

  public var description: String { message }
  public var errorDescription: String? { message }
}

/// The cached list as the `selfdriving` op answers it, with the settings that the app draws it with.
public struct SelfDrivingList: Codable, Equatable, Sendable {
  public var shown: Bool
  /// In `SelfDriving.sorted` order.
  public var reports: [InboxReport]
  /// When the last read succeeded, in ms, or nil before one has.
  public var polledAt: Int64?
  /// Whether a read is running.
  public var reading: Bool
  /// Why the last read failed, or nil when it succeeded.
  public var error: SelfDrivingError?
  public var tags: [String]
  /// The PostHog app that the links open, such as `https://eu.posthog.com`.
  public var appURL: String
  public var inboxURL: String
  public var projectId: Int
  public var reviewers: [String]
  public var enabled: Bool

  public init(
    settings: SelfDrivingSettings, reports: [InboxReport], polledAt: Int64?, reading: Bool, error: SelfDrivingError?
  ) {
    shown = settings.shown
    self.reports = reports
    self.polledAt = polledAt
    self.reading = reading
    self.error = error
    tags = settings.tags
    appURL = settings.appURL
    inboxURL = SelfDriving.inboxURL(appURL: settings.appURL, projectId: settings.projectId)
    projectId = settings.projectId
    reviewers = settings.reviewers
    enabled = settings.enabled
  }
}

public enum SelfDriving {
  /// The Keychain item that holds the PostHog key.
  public static let keychainService = "switchboard-posthog"

  /// The scopes that the key needs, as PostHog's key page names them.
  public static let keyScopes = PostHogScopes.required.map(PostHogScopes.label).joined(separator: ", ")

  /// The command that saves a key. It prompts for the key without echo.
  public static let keyCommand = "sb self-driving key"

  /// How long PostHog takes to apply a scope that the user adds to a key.
  public static let scopeDelay = "A new scope can take about 2 minutes to work."

  /// How to add a reviewer whom the member list doesn't show.
  public static let reviewerFlagHint = "add reviewers with sb self-driving settings --reviewer <user UUID>"

  /// What the pane and `sb self-driving setup` say when PostHog lists only the key's owner.
  public static let membersLimitedHint =
    "Your organization shows non-admins only themselves. Ask an admin, or \(reviewerFlagHint)."

  /// What sbd and sb say while the settings hide the view.
  public static let offHint =
    "Self-driving is off. Set it up in Settings ▸ Self-driving, or run sb self-driving setup to list projects and reviewers, then sb self-driving settings --enable --project <id> --reviewer <user UUID>"

  /// The page where the user makes a personal API key. PostHog takes no list of scopes in the URL. No preset holds
  /// exactly `PostHogScopes.required`. The `agent_cli` preset holds them and more, which the user can turn off.
  public static func keyURL(appURL: String) -> String { "\(appURL)/settings/user-api-keys?preset=agent_cli" }

  /// Whether the text could be a personal API key: 8 to 200 ASCII letters, digits, underscores, and hyphens. sbd
  /// refuses anything else before it sends or saves it, which also keeps `security -i`'s command line unambiguous.
  public static func isKeyShaped(_ key: String) -> Bool {
    (8...200).contains(key.utf8.count) && key.utf8.allSatisfy(isWordByte)
  }

  /// Whether sbd can pass the Keychain account to `security -i` as one word: 1 to 64 letters, digits, dots,
  /// underscores, and hyphens.
  public static func isSafeAccount(_ account: String) -> Bool {
    (1...64).contains(account.utf8.count) && account.utf8.allSatisfy { isWordByte($0) || $0 == 0x2E }
  }

  private static func isWordByte(_ b: UInt8) -> Bool {
    (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) || b == 0x5F || b == 0x2D
  }

  public static func inboxURL(appURL: String, projectId: Int) -> String { "\(appURL)/project/\(projectId)/inbox" }

  public static func reportURL(appURL: String, projectId: Int, id: String) -> String {
    "\(inboxURL(appURL: appURL, projectId: projectId))/reports/\(id)"
  }

  /// Whether the id is 1 to 64 ASCII hex digits and hyphens. sbd refuses any other id before it reads the key.
  public static func isReportId(_ id: String) -> Bool {
    (1...64).contains(id.utf8.count)
      && id.utf8.allSatisfy {
        (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0) || $0 == 0x2D
      }
  }

  /// P0 to P4 first, then a missing or unknown priority. Within a priority, newest first, then by id.
  public static func sorted(_ reports: [InboxReport]) -> [InboxReport] {
    let keyed = reports.map { (report: $0, rank: rank($0.priority), at: $0.createdMs ?? 0) }
    return keyed.sorted { a, b in
      if a.rank != b.rank { return a.rank < b.rank }
      if a.at != b.at { return a.at > b.at }
      return a.report.id < b.report.id
    }.map(\.report)
  }

  private static func rank(_ priority: String?) -> Int {
    ["P0", "P1", "P2", "P3", "P4"].firstIndex { $0 == priority } ?? 5
  }

  /// Whether one of the report's tags equals one of the configured tags, ignoring case.
  public static func matches(_ reportTags: [String], tags: [String]) -> Bool {
    let wanted = Set(tags.map { $0.lowercased() })
    return reportTags.contains { wanted.contains($0.lowercased()) }
  }

  /// The title without its conventional-commit prefix, such as `feat(flags)!: `. A title that is only a prefix stays
  /// whole.
  public static func plainTitle(_ title: String) -> String {
    guard let match = title.prefixMatch(of: #/[a-z]+(\([^)]*\))?!?:\s*/#.ignoresCase()) else { return title }
    let rest = title[match.range.upperBound...]
    return rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? title : String(rest)
  }
}
