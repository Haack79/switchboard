import Foundation
import SwitchboardCore

/// `sb open-shell [on|off]`.
func openShell(_ a: Args) {
  onOffSetting(
    a, "open-shell", key: "openShell", absent: true, on: "New sessions open a shell.",
    off: "New sessions open without a shell.", keeps: "Sessions that already exist keep their shell.")
}
