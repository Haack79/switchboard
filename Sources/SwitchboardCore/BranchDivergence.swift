/// How far a session's HEAD is from the branch that its work merges into, as git in the session's folder counts it.
/// git compares HEAD with a remote-tracking branch, so the counts are as fresh as the folder's last fetch.
public struct BranchDivergence: Codable, Equatable, Sendable {
  /// The remote-tracking branch that git compares HEAD with, such as "origin/main".
  public var base: String
  /// The commits on HEAD that `base` lacks.
  public var ahead: Int
  /// The commits on `base` that HEAD lacks.
  public var behind: Int

  public init(base: String, ahead: Int, behind: Int) {
    self.base = base
    self.ahead = ahead
    self.behind = behind
  }

  /// The counts in the output of `git rev-list --left-right --count <base>...HEAD`, which prints the base's count
  /// first. Nil unless the output is two counts.
  public init?(base: String, revListCount output: String) {
    let fields = output.split(whereSeparator: \.isWhitespace)
    guard fields.count == 2, let behind = Int(fields[0]), let ahead = Int(fields[1]) else { return nil }
    self.init(base: base, ahead: ahead, behind: behind)
  }
}
