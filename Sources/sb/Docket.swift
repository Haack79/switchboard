import Foundation
import SwitchboardCore

func docket(_ a: Args) {
  guard let pr = a.positional.first, a.positional.count == 1 else { die("docket needs one pull request") }
  var args = a.strings(["--existing": "existing", "--name": "name", "--project": "group"])
  args["pr"] = .string(pr)
  // A review started inside a session records that session as its parent.
  args["parent"] = (a.values["--parent"] ?? ProcessInfo.processInfo.environment["SB_SESSION_ID"]).map(JSON.string)
  printSessionAnswer(a, call("docket-start", args, timeout: DocketSettings.startWaitSeconds))
}

func printDocket(_ d: DocketSummary) {
  let state = d.closed ? "closed" : d.review?.state ?? "starting"
  print("  docket:  \(state)  \(d.pullRequest)  \(d.url)".printable)
  if let title = d.review?.title { print("  title:   \(title)".printable) }
  if let detail = d.review?.progress?.detail { print("  doing:   \(detail)".printable) }
  if let notes = d.review?.notesPath { print("  notes:   \(notes)".printable) }
  if let error = d.review?.error, !error.isEmpty { print("  error:   \(error)".printable) }
  if let problem = d.problem { print("  problem: \(problem)".printable) }
}
