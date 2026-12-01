import Foundation
import SwitchboardCore

/// A GitHub GraphQL API that answers each status read of `prId` with an open draft PR in `repo`. The PR conflicts
/// with main until a test sets `mergeable`.
final class StatusReads: @unchecked Sendable {
  static let repo = "acme/widgets"
  static let prId = "PR_42"

  private let lock = NSLock()
  private var answered = 0
  private var down = false
  private var mergeableValue = "CONFLICTING"

  /// How many status reads named the PR and got an answer.
  var reads: Int { lock.withLock { answered } }

  /// While true, every request fails, as when GitHub can't be reached.
  var failing: Bool {
    get { lock.withLock { down } }
    set { lock.withLock { down = newValue } }
  }

  /// The PR's `mergeable` in each answer, as GitHub sends it.
  var mergeable: String {
    get { lock.withLock { mergeableValue } }
    set { lock.withLock { mergeableValue = newValue } }
  }

  func answer(_ request: URLRequest) throws -> (Int, [String: String], Data) {
    if failing { throw URLError(.notConnectedToInternet) }
    let body = JSON.parse(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
    let ids = body?["variables"]?["ids"]?.array?.compactMap(\.string) ?? []
    var data: [String: JSON] = ["rateLimit": ["cost": 1]]
    if body?["query"]?.string == GitHub.statusQuery, ids.contains(Self.prId) {
      lock.withLock { answered += 1 }
      let node = self.node
      data["nodes"] = .array(ids.map { $0 == Self.prId ? node : .null })
    }
    return (200, [:], Data(JSON.object(["data": .object(data)]).text.utf8))
  }

  private var node: JSON {
    [
      "id": .string(Self.prId), "number": 42, "state": "OPEN", "isDraft": true, "mergeable": .string(mergeable),
      "headRefName": "haacked/dlq", "baseRefName": "main", "body": "",
      "repository": ["nameWithOwner": .string(Self.repo), "defaultBranchRef": ["name": "main"]],
    ]
  }
}
