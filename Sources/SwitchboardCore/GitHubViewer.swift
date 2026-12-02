import Foundation

/// The GitHub user whose token sbd reads GitHub with.
public struct GitHubViewer: Codable, Equatable, Sendable {
  public var login: String
  /// The profile's display name. nil when the user set none.
  public var name: String?

  public init(login: String, name: String?) {
    self.login = login
    self.name = name
  }

  /// Whether `name` is the viewer's display name or login. Trunk names a person by display name, and by login when
  /// they set none.
  public func isNamed(_ name: String) -> Bool {
    [self.name, login].compactMap { $0 }.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
  }
}

extension GitHub {
  public static let viewerQuery = """
    query Viewer {
      rateLimit { cost }
      viewer { login name }
    }
    """

  /// The viewer of a viewer response. nil when the response has none.
  public static func parseViewer(_ response: JSON) -> GitHubViewer? {
    guard let viewer = response["data"]?["viewer"], let login = viewer["login"]?.string else { return nil }
    let name = viewer["name"]?.string?.trimmingCharacters(in: .whitespaces)
    return GitHubViewer(login: login, name: name?.isEmpty == false ? name : nil)
  }
}
