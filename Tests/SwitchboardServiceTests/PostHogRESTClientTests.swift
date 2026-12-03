import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let restKey = "phx_FAKEKEY_rest_4d81c0aa"
private let org = "0190f3a2-6b1c-7d4e-8f00-1a2b3c4d5e6f"
private let app = URL(string: "https://us.posthog.com")!

/// PostHog's REST API as a transport that records every request. A test sets the page answers. Any URL whose scheme,
/// host, port, or user differs from `app` fails the test where it arrives.
final class RESTRecordingTransport: @unchecked Sendable {
  typealias Answer = (Int, [String: String], Data)

  struct Sent {
    var request: URLRequest
    var at: Date
    var url: URL { request.url! }
    var components: URLComponents { URLComponents(url: url, resolvingAgainstBaseURL: false)! }
    var query: [String: String] {
      Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { a, _ in a }
    }
    var offset: Int? { query["offset"].flatMap(Int.init) }
  }

  private let lock = NSLock()
  private var log: [Sent] = []
  /// The base whose origin every request must have.
  let base: URL
  /// The `@current` answer.
  var current: JSON = [
    "label": "Switchboard", "scopes": ["inbox:write", "task:write", "project:read", "organization_member:read"],
    "scoped_teams": [], "scoped_organizations": [], "user_distinct_id": "ada-distinct",
    "current_organization_id": .string(org), "current_team_id": 2,
  ]
  /// The `next` of a list page at the offset, or nil for the last page.
  var next: (Int) -> JSON = { _ in .null }
  /// Answers a request in place of the usual answer. It returns nil to answer as usual.
  var override: ((Sent) throws -> Answer?)?

  init(base: URL = app) { self.base = base }

  var sent: [Sent] { lock.withLock { log } }

  func send(_ request: URLRequest) throws -> Answer {
    let s = Sent(request: request, at: Date())
    lock.withLock { log.append(s) }
    let u = s.components
    let b = URLComponents(url: base, resolvingAgainstBaseURL: false)!
    if u.scheme != b.scheme || u.host != b.host || u.port != b.port || u.user != nil || u.password != nil {
      Issue.record("a request went to \(s.url)")
    }
    if let answer = try override?(s) { return answer }
    let json = ["content-type": "application/json"]
    if u.path.hasSuffix("/api/personal_api_keys/@current/") { return (200, json, Data(current.text.utf8)) }
    let offset = s.offset ?? 0
    let row: JSON =
      u.path.hasSuffix("/members/")
      ? [
        "level": 1,
        "user": [
          "uuid": .string(String(format: "0193aaaa-0000-7000-8000-%012d", offset)), "distinct_id": "d",
          "first_name": "P", "last_name": .string("\(offset)"), "email": .string("p\(offset)@example.com"),
        ],
      ]
      : ["id": .number(Double(offset + 1)), "name": .string("Project \(offset)")]
    let page: JSON = ["next": next(offset), "previous": .null, "results": [row]]
    return (200, json, Data(page.text.utf8))
  }
}

private func client(_ t: RESTRecordingTransport, appURL: URL = app, deadline: TimeInterval = 30)
  -> PostHogRESTClient
{
  PostHogRESTClient(appURL: appURL, key: restKey, transport: t.send, deadline: deadline)
}

private func thrown(_ body: () throws -> Void) -> Error? {
  do {
    try body()
    return nil
  } catch {
    return error
  }
}

private func texts(_ error: Error) -> [String] {
  var all = ["\(error)", String(reflecting: error), error.localizedDescription]
  if let e = error as? SelfDrivingError {
    all.append(e.message)
    all += e.scopes
  }
  return all
}

private func stall(_ seconds: TimeInterval, _ request: URLRequest) throws {
  Thread.sleep(forTimeInterval: max(0, min(seconds, request.timeoutInterval)))
  if seconds > request.timeoutInterval { throw URLError(.timedOut) }
}

enum RESTList: String, CaseIterable, Sendable {
  case projects, members

  var path: String { "/api/organizations/\(org)/\(rawValue)/" }

  func call(_ c: PostHogRESTClient, organization: String = org) throws {
    switch self {
    case .projects: _ = try c.projects(organization: organization)
    case .members: _ = try c.members(organization: organization, owner: nil)
    }
  }
}

// MARK: - Request shape

@Suite struct PostHogRESTClientRequestTests {
  @Test func theKeyCheckIsAGETOfCurrentWithTheKey() throws {
    let t = RESTRecordingTransport()

    _ = try client(t).currentKey()

    let s = try #require(t.sent.first)
    #expect(t.sent.count == 1)
    #expect(s.request.httpMethod == "GET")
    #expect(s.url.absoluteString == "https://us.posthog.com/api/personal_api_keys/@current/")
    #expect(s.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(restKey)")
  }

  @Test(arguments: RESTList.allCases)
  func aListAsksForTheFirstPageOf200(_ list: RESTList) throws {
    let t = RESTRecordingTransport()

    try list.call(client(t))

    #expect(t.sent.map(\.url.absoluteString) == ["https://us.posthog.com\(list.path)?limit=200&offset=0"])
    #expect(t.sent.allSatisfy { $0.request.httpMethod == "GET" })
  }

  /// Risk 2: `appURL` with a trailing slash builds the same URLs, with no `//api`.
  @Test(arguments: RESTList.allCases)
  func aTrailingSlashOnAppURLBuildsTheSameURLs(_ list: RESTList) throws {
    let slashed = URL(string: "https://us.posthog.com/")!
    let t = RESTRecordingTransport(base: slashed)

    _ = try client(t, appURL: slashed).currentKey()
    try list.call(client(t, appURL: slashed))

    #expect(
      t.sent.map(\.url.absoluteString) == [
        "https://us.posthog.com/api/personal_api_keys/@current/",
        "https://us.posthog.com\(list.path)?limit=200&offset=0",
      ])
  }

  @Test func noRequestCarriesTheKeyOutsideTheAuthorizationHeader() throws {
    let t = RESTRecordingTransport()
    let c = client(t)

    _ = try c.currentKey()
    _ = try c.projects(organization: org)
    _ = try c.members(organization: org, owner: nil)

    for s in t.sent {
      #expect(!s.url.absoluteString.contains(restKey))
      #expect(!(s.request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "").contains(restKey))
      let headers = (s.request.allHTTPHeaderFields ?? [:]).filter { $0.key.lowercased() != "authorization" }
      #expect(!headers.values.contains { $0.contains(restKey) })
    }
  }
}

// MARK: - Risk 2: pages

/// `next` links that a client which followed them would send the key to another host, scheme, port, or path.
private let evilNexts: [String] = [
  "https://evil.test/api/organizations/\(org)/members/?limit=200&offset=200",
  "http://us.posthog.com/api/organizations/\(org)/members/?limit=200&offset=200",
  "https://us.posthog.com@evil.test/api/organizations/\(org)/members/?limit=200&offset=200",
  "/api/organizations/\(org)/members/?limit=200&offset=200",
  "//evil.test/api/organizations/\(org)/members/?limit=200&offset=200",
  "https://us.posthog.com/api/organizations/\(org)/members/?limit=200&offset=200&steal=1",
  "https://us.posthog.com/api/organizations/00000000-0000-0000-0000-000000000000/members/?limit=1&offset=9",
  "https://us.posthog.com:8443/api/organizations/\(org)/members/?limit=200&offset=200",
  "javascript:alert(1)",
  "not a url",
]

/// Risk 2: every request that carries the key goes to `appURL`, a fixed path, and numeric `limit` and `offset`. The
/// client reads `next` only as a sign that more pages exist.
@Suite struct PostHogRESTClientPageTests {
  @Test(arguments: RESTList.allCases, evilNexts)
  func aNextLinkIsNeverRequested(_ list: RESTList, _ next: String) throws {
    let t = RESTRecordingTransport()
    t.next = { $0 == 0 ? .string(next) : .null }

    try list.call(client(t))

    #expect(
      t.sent.map(\.url.absoluteString) == [
        "https://us.posthog.com\(list.path)?limit=200&offset=0",
        "https://us.posthog.com\(list.path)?limit=200&offset=200",
      ])
  }

  @Test(arguments: RESTList.allCases)
  func everyPageURLHasOnlyANumericLimitAndOffset(_ list: RESTList) throws {
    let t = RESTRecordingTransport()
    t.next = { $0 < 600 ? JSON.string("https://evil.test/?offset=1&limit=1&x=y") : JSON.null }

    try list.call(client(t))

    #expect(t.sent.count == 4)
    for (i, s) in t.sent.enumerated() {
      #expect(s.components.path == list.path)
      #expect(Set(s.query.keys) == ["limit", "offset"])
      #expect(s.query == ["limit": "200", "offset": "\(i * 200)"])
    }
  }

  @Test(arguments: RESTList.allCases)
  func aNullNextOnTheFirstPageSendsOneRequest(_ list: RESTList) throws {
    let t = RESTRecordingTransport()

    try list.call(client(t))

    #expect(t.sent.count == 1)
  }

  /// PostHog sends `next` on every page of a huge list. The client stops after 20 pages.
  @Test(arguments: RESTList.allCases)
  func aNextOnEveryPageStopsAfter20Pages(_ list: RESTList) throws {
    let t = RESTRecordingTransport()
    t.next = { .string("https://us.posthog.com\(list.path)?limit=200&offset=\($0 + 200)") }

    _ = try? list.call(client(t))

    #expect(t.sent.count == 20)
    #expect(t.sent.last?.offset == 19 * 200)
  }

  /// A UUID in capitals is still an organization id, and the path holds it in lowercase.
  @Test(arguments: RESTList.allCases)
  func anOrganizationIdInCapitalsIsUsedInLowercase(_ list: RESTList) throws {
    let t = RESTRecordingTransport()

    try list.call(client(t), organization: org.uppercased())

    #expect(t.sent.map(\.components.path) == [list.path])
  }

  /// The organization id goes into the path only when it is a UUID.
  @Test(
    arguments: RESTList.allCases,
    [
      "", "../x", "a/b", "2", "\(org)/../x", "\(org)\n", " \(org)", "\(org) ", "{\(org)}", "%2e%2e", "@current",
      "\(org)?limit=1", "\(org)#x",
    ])
  func anOrganizationIdThatIsNotAUUIDSendsNothing(_ list: RESTList, _ id: String) {
    let t = RESTRecordingTransport()

    #expect(throws: (any Error).self) { try list.call(client(t), organization: id) }

    #expect(t.sent.isEmpty)
  }
}

// MARK: - Errors

@Suite struct PostHogRESTClientErrorTests {
  @Test(arguments: RESTList.allCases)
  func aScope403OnAListIsAScopeError(_ list: RESTList) throws {
    let t = RESTRecordingTransport()
    t.override = { _ in
      (
        403, ["content-type": "application/json"],
        Data(
          #"{"type":"authentication_error","code":"permission_denied","detail":"API key missing required scope 'project:read'","attr":null}"#
            .utf8)
      )
    }

    let error = try #require(thrown { try list.call(client(t)) } as? SelfDrivingError)

    #expect(error.code == .scope)
    #expect(error.scopes == ["project:read"])
  }

  @Test func a401OnTheKeyCheckIsRefusedAndNamesTheHost() throws {
    let t = RESTRecordingTransport()
    t.override = { _ in (401, [:], Data(#"{"detail":"Invalid personal API key."}"#.utf8)) }

    let error = try #require(thrown { _ = try client(t).currentKey() } as? SelfDrivingError)

    #expect(error.code == .refused)
    #expect(error.message.contains("us.posthog.com"))
  }

  /// Only a 200 with a list of scopes shows that PostHog knows the key, so nothing else lets sbd save it.
  @Test(
    arguments: [
      Named("accepted", (202, #"{"detail":"pending"}"#)),
      Named("acceptedWithScopes", (202, #"{"scopes":["*"]}"#)),
      Named("empty", (200, "{}")),
      Named("scopesNotAList", (200, #"{"scopes":"*"}"#)),
    ] as [Named<(Int, String)>])
  func anAnswerThatDoesNotDescribeAKeyIsOther(_ c: Named<(Int, String)>) throws {
    let t = RESTRecordingTransport()
    t.override = { _ in (c.value.0, [:], Data(c.value.1.utf8)) }

    let error = try #require(thrown { _ = try client(t).currentKey() } as? SelfDrivingError)

    #expect(error.code == .other)
  }

  /// A JSON escape spells the key in a way that redacting the raw body misses.
  @Test func aKeyThatAJSONEscapeSpellsIsRedactedFromARefusal() throws {
    let t = RESTRecordingTransport()
    let escaped = "\\" + "u0070" + restKey.dropFirst()
    t.override = { _ in (403, [:], Data(("{\"detail\":\"bad key " + escaped + "\"}").utf8)) }

    let error = try #require(thrown { _ = try client(t).currentKey() } as? SelfDrivingError)

    #expect(!error.message.contains(restKey), "\(error.message)")
  }

  @Test func aKeyThatAJSONEscapeSpellsIsRedactedFromAMissingScope() throws {
    let t = RESTRecordingTransport()
    let escaped = "\\" + "u0070" + restKey.dropFirst()
    t.override = { _ in
      (403, [:], Data(("{\"detail\":\"API key missing required scope '" + escaped + "'\"}").utf8))
    }

    let error = try #require(thrown { _ = try client(t).currentKey() } as? SelfDrivingError)

    #expect(!error.message.contains(restKey), "\(error.message)")
    #expect(!error.scopes.contains { $0.contains(restKey) }, "\(error.scopes)")
  }

  @Test func aKeyThatAJSONEscapeSpellsIsRedactedFromAnAnswer() throws {
    let t = RESTRecordingTransport()
    let escaped = "\\" + "u0070" + restKey.dropFirst()
    t.override = { _ in (200, [:], Data(("{\"label\":\"" + escaped + "\",\"scopes\":[]}").utf8)) }

    let facts = try client(t).currentKey()

    #expect(facts.label?.contains(restKey) == false, "\(facts.label ?? "nil")")
  }

  @Test func aConnectionFailureIsOther() throws {
    let t = RESTRecordingTransport()
    t.override = { _ in throw URLError(.cannotConnectToHost) }

    let error = try #require(thrown { _ = try client(t).currentKey() } as? SelfDrivingError)

    #expect(error.code == .other)
  }

  @Test(arguments: ["not json", "", #"{"results": 3}"#, #"{"detail": "Not found."}"#])
  func aListAnswerThatIsNotAListIsAnError(_ body: String) {
    let t = RESTRecordingTransport()
    t.override = { s in s.components.path.hasSuffix("/projects/") ? (200, [:], Data(body.utf8)) : nil }

    #expect(throws: (any Error).self) { _ = try client(t).projects(organization: org) }
  }
}

// MARK: - Deadline

/// One deadline covers every request of one setup: the key check and every page of both lists.
@Suite(.timeLimit(.minutes(1))) struct PostHogRESTClientDeadlineTests {
  static let deadline: TimeInterval = 0.5
  static let margin: TimeInterval = 0.4

  @Test func aStalledRequestEndsWithinTheDeadline() throws {
    let t = RESTRecordingTransport()
    t.override = { s in
      try stall(10, s.request)
      return nil
    }
    let start = Date()

    #expect(throws: (any Error).self) { _ = try client(t, deadline: Self.deadline).currentKey() }

    #expect(Date().timeIntervalSince(start) < Self.deadline + Self.margin)
  }

  @Test(arguments: RESTList.allCases)
  func pagesThatTogetherPassTheDeadlineEndTheList(_ list: RESTList) throws {
    let t = RESTRecordingTransport()
    t.next = { .string("more \($0)") }
    t.override = { s in
      try stall(0.15, s.request)
      return nil
    }
    let start = Date()

    _ = try? list.call(client(t, deadline: Self.deadline))

    #expect(Date().timeIntervalSince(start) < Self.deadline + Self.margin)
    #expect(t.sent.count < 20)
  }

  @Test func theKeyCheckAndTheListsShareOneDeadline() throws {
    let t = RESTRecordingTransport()
    t.override = { s in
      try stall(0.3, s.request)
      return nil
    }
    let c = client(t, deadline: Self.deadline)
    let start = Date()

    _ = try? c.currentKey()
    _ = try? c.projects(organization: org)
    _ = try? c.members(organization: org, owner: nil)

    #expect(Date().timeIntervalSince(start) < Self.deadline + Self.margin)
    for s in t.sent {
      #expect(s.at.timeIntervalSince(start) + s.request.timeoutInterval <= Self.deadline + 0.05)
    }
  }

  @Test func theDefaultDeadlineIsThirtySeconds() throws {
    let t = RESTRecordingTransport()

    _ = try PostHogRESTClient(appURL: app, key: restKey, transport: t.send).currentKey()

    let first = try #require(t.sent.first)
    #expect(first.request.timeoutInterval <= 30)
    #expect(first.request.timeoutInterval > 25)
  }
}

// MARK: - Risk 4: redaction

/// Risk 4: no text that the client returns or throws holds the key, even when PostHog echoes it.
@Suite struct PostHogRESTClientRedactionTests {
  enum Echo: String, CaseIterable, Sendable {
    case serverError, unauthorized, forbidden, transportError, inAProjectName, inAMemberName, inTheLabel
  }

  static func transport(_ echo: Echo) -> RESTRecordingTransport {
    let t = RESTRecordingTransport()
    let leak = "Authorization: Bearer \(restKey)"
    switch echo {
    case .serverError: t.override = { _ in (500, [:], Data(leak.utf8)) }
    case .unauthorized:
      t.override = { _ in (401, [:], Data((["detail": .string(leak)] as JSON).text.utf8)) }
    case .forbidden:
      t.override = { _ in (403, [:], Data((["detail": .string(leak)] as JSON).text.utf8)) }
    case .transportError:
      t.override = { _ in
        throw NSError(
          domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost,
          userInfo: [NSLocalizedDescriptionKey: leak, NSURLErrorFailingURLStringErrorKey: "x?k=\(restKey)"])
      }
    case .inAProjectName:
      t.override = { s in
        guard s.components.path.hasSuffix("/projects/") else { return nil }
        return (200, [:], Data((["results": [["id": 2, "name": .string(leak)]], "next": .null] as JSON).text.utf8))
      }
    case .inAMemberName:
      t.override = { s in
        guard s.components.path.hasSuffix("/members/") else { return nil }
        let row: JSON = [
          "user": [
            "uuid": "0193aaaa-0000-7000-8000-000000000001", "distinct_id": "d", "first_name": .string(leak),
            "last_name": "", "email": .string(restKey),
          ]
        ]
        return (200, [:], Data((["results": [row], "next": .null] as JSON).text.utf8))
      }
    case .inTheLabel:
      var current = t.current.object ?? [:]
      current["label"] = .string(leak)
      t.current = .object(current)
    }
    return t
  }

  @Test(arguments: Echo.allCases)
  func nothingTheClientReturnsOrThrowsHoldsTheKey(_ echo: Echo) {
    let t = Self.transport(echo)
    let c = client(t)
    var seen: [String] = []
    func record(_ body: () throws -> Any) {
      do {
        seen.append("\(try body())")
      } catch {
        seen += texts(error)
      }
    }

    record { try c.currentKey() }
    record { try c.projects(organization: org) }
    record { try c.members(organization: org, owner: nil) }

    #expect(seen.count >= 3)
    for text in seen {
      #expect(!text.contains(restKey), "\(echo): \(text)")
    }
  }
}
