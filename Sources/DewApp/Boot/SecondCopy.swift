import AppKit

/// A second Dew on a profile another one owns (`ProfileLock` held elsewhere). macOS hands links
/// and files to a running Dew through Apple Events, so a second process only comes from `open -n` or a second copy of
/// the app. It starts nothing (no engine, no clean-up, no logs, no run record): it brings the owner forward and quits.
@MainActor
enum SecondCopy {
  static func showOwnerAndQuit(ownerPID: Int32?) -> Never {
    NSLog("Dew: this profile is open in Dew (pid %d): showing it", ownerPID ?? -1)
    if let ownerPID, let owner = NSRunningApplication(processIdentifier: ownerPID),
       owner.bundleIdentifier == Bundle.main.bundleIdentifier {
      NSApp.yieldActivation(to: owner)
      owner.activate(from: .current, options: [.activateAllWindows])
    }
    exit(0)
  }
}
