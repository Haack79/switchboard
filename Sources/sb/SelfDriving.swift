import Foundation
import SwitchboardCore

/// `sb self-driving`: the PostHog self-driving inbox reports that sbd caches. It has no run command, because each
/// run creates a real cloud task.
func selfDriving(_ a: Args) {
  let words = Array(a.positional.dropFirst())
  switch a.positional.first {
  case nil:
    printSelfDrivingList(call("selfdriving"), a)
  case "refresh":
    printSelfDrivingList(call("selfdriving-refresh", ["maxAgeSeconds": 0], timeout: 60), a)
  case "show":
    guard words.count == 1 else { die("usage: sb self-driving show <id> [--json]") }
    let result = call("selfdriving-report", ["id": .string(words[0])], timeout: 60)
    if a.json { return printJSON(result) }
    printReport(decode(result, as: InboxReportDetail.self))
  case "settings":
    var args: [String: JSON] = [:]
    if a.switches.contains("--enable") { args["enabled"] = true }
    if let project = a.values["--project"] {
      guard let id = Int(project) else { die("--project takes a PostHog project id, such as 2") }
      args["projectId"] = .number(Double(id))
    }
    if let reviewers = a.allValues["--reviewer"] { args["reviewers"] = .array(reviewers.map(JSON.string)) }
    if let tags = a.allValues["--tag"] { args["tags"] = .array(tags.map(JSON.string)) }
    let result = call(args.isEmpty ? "selfdriving" : "selfdriving-settings", args)
    if a.json { return printJSON(result) }
    let list = decode(result, as: SelfDrivingList.self)
    print(
      "enabled: \(list.enabled ? "yes" : "no")\(list.shown ? "" : " (hidden until it has a project and a reviewer)")")
    print("project: \(list.projectId)")
    print("reviewers: \(list.reviewers.isEmpty ? "none" : list.reviewers.joined(separator: ", "))")
    print("tags: \(list.tags.joined(separator: ", "))")
  default:
    die("usage: sb self-driving [--json] | show <id> [--json] | refresh | settings")
  }
}

private func printSelfDrivingList(_ result: JSON, _ a: Args) {
  if a.json { return printJSON(result) }
  let list = decode(result, as: SelfDrivingList.self)
  guard list.shown else {
    return print(
      "Self-driving is off. Turn it on with: sb self-driving settings --enable --project <id> --reviewer <team UUID>")
  }
  if let error = list.error { printSelfDrivingError(error) }
  for r in list.reports {
    let age = r.createdMs.map { ago($0) } ?? "?"
    let repo = r.repoSlug.map { "  \($0)" } ?? ""
    print(
      "\((r.priority ?? "--").padding(toLength: 3, withPad: " ", startingAt: 0)) \(age.padding(toLength: 4, withPad: " ", startingAt: 0))  \(SelfDriving.plainTitle(r.title))\(repo)  \(r.id)"
    )
  }
  if list.reports.isEmpty && list.error == nil {
    print(list.polledAt == nil ? "No reports read yet. sb self-driving refresh reads them." : "No reports.")
  }
}

/// The error, then the steps that fix a missing, refused, or short-scoped key.
private func printSelfDrivingError(_ error: SelfDrivingError) {
  warn(error.message)
  switch error.code {
  case .noKey, .refused, .scope:
    let settings = SelfDrivingSettings()
    warn(
      """
      Make a personal API key at \(SelfDriving.keyURL(appURL: settings.appURL)) with the scopes \(SelfDriving.keyScopes). \
      A new scope can take about 2 minutes to work. Then add the key to the login Keychain, which prompts for it:
        \(SelfDriving.keyCommand)
      """)
  case .other:
    break
  }
}

private func printReport(_ d: InboxReportDetail) {
  let r = d.report
  print(SelfDriving.plainTitle(r.title))
  let facts = [
    r.priority, r.repoSlug, r.createdMs.map { "\(ago($0)) ago" }, d.signalCount.map { "\($0) signals" },
    r.tags.isEmpty ? nil : r.tags.joined(separator: ", "),
  ].compactMap { $0 }
  print(facts.joined(separator: " · "))
  print("state: \(d.workState ?? "unknown")\(d.assignee.map { ", claimed by \($0)" } ?? "")")
  if let pr = d.implementationPRURL { print("pull request: \(pr)") }
  print(r.posthogURL)
  print("")
  print(d.summary)
}
