import Foundation
import SwitchboardCore

/// `sb argocd`: sbd's login to ArgoCD.
func argoCD(_ a: Args) {
  switch a.positional.first {
  case nil, "status":
    guard a.positional.count <= 1 else { die(argoCDUsage) }
    finish(decode(call("argocd-status", timeout: 60), as: ArgoCDStatus.self), a)
  case "login":
    guard a.positional.count == 1 else { die(argoCDUsage) }
    let start = decode(call("argocd-login-start", timeout: 60), as: ArgoCDLoginStart.self)
    // With --json, stdout holds only the answer, so the URL goes to stderr.
    let say: (String) -> Void = a.json ? warn : { print($0) }
    say("Opening your browser to log in to ArgoCD. If it doesn't open, visit:\n  \(start.url)")
    if let error = start.openError { warn("The browser didn't open: \(error)") }
    let result = call("argocd-login-wait", ["id": .string(start.id)], timeout: TimeInterval(start.timeoutSeconds + 30))
    finish(decode(result, as: ArgoCDStatus.self), a)
  default:
    die(argoCDUsage)
  }
}

private let argoCDUsage = "usage: sb argocd [status] [--json] | login [--json]"

/// Prints the status and exits 0 only when sbd is logged in.
private func finish(_ status: ArgoCDStatus, _ a: Args) -> Never {
  if a.json {
    printJSON((try? JSON(encoding: status)) ?? [:])
  } else {
    print(status.line)
  }
  exit(status.state == .loggedIn ? 0 : 1)
}
