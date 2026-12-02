import Foundation

/// A config.json section that sbd reads leniently. A bad value logs a line and keeps its default. So a typo can't
/// make sbd ignore all of config.json.
struct SettingsSection {
  let name: String
  let fields: [String: JSON]

  /// Nil when the section is missing or null. A value that is not an object logs a line and is nil too.
  init?(_ json: JSON?, name: String) {
    guard let json, json != .null else { return nil }
    guard let fields = json.object else {
      logLine("skipping \(name): its value must be an object")
      return nil
    }
    self.name = name
    self.fields = fields
  }

  /// The field's value when `read` accepts it. A present value that `read` refuses, null included, logs a line.
  func field<T>(_ key: String, must: String, _ read: (JSON) -> T?) -> T? {
    guard let value = fields[key] else { return nil }
    if let accepted = read(value) { return accepted }
    logLine("skipping \(name).\(key): its value must be \(must)")
    return nil
  }

  var model: String? { field("model", must: "a model name") { $0.string.flatMap { $0.isEmpty ? nil : $0 } } }

  /// The `timeoutSeconds` field when it is above 0, capped at `max`.
  func timeoutSeconds(max: Double) -> Double? {
    field("timeoutSeconds", must: "a number of seconds above 0") { $0.double.flatMap { $0 > 0 ? min($0, max) : nil } }
  }
}
