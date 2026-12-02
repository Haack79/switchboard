import Foundation
import SwitchboardCore

/// `sb argocd`: sbd's login to ArgoCD. The requests wait on ArgoCD, the IdP, or the browser, so they run off the
/// state queue.
extension Service {
  func argoCDRequest(_ op: String, _ args: JSON) throws -> JSON {
    guard let argoCD else { throw APIError("sbd's ArgoCD login hasn't started") }
    switch op {
    case "argocd-login-start":
      return try JSON(encoding: argoCD.startLogin())
    case "argocd-login-wait":
      guard let id = args["id"]?.string else { throw APIError("argocd-login-wait takes the id of a login") }
      return try JSON(encoding: argoCD.waitForLogin(id: id))
    case "argocd-status":
      return try JSON(encoding: argoCD.status())
    default:
      throw APIError("unknown request \(op)")
    }
  }
}
