import AppKit
import DewCore

/// Whether Dew may make itself the active app. `--no-activate` (scripts/dev-app.sh, an agent's dev instance) and
/// background test runs (`--e2e-background`) never do, so the user's front app and keyboard focus stay where they are;
/// windows still open, behind it. Clicking one activates the app as macOS always does.
enum AppActivation {
  static let neverActivates = TestLaunch.isBackground || DevLaunch.noActivate
  /// Started by the `dew` command line tool (`--background`): the launch itself (its activation, the sign-in intro) stays
  /// behind the app in front, until the user brings Dew forward (`applicationDidBecomeActive`). Only the launch: a link
  /// opened from another app or a download's folder panel still comes forward, as it does in the app they use.
  nonisolated(unsafe) static var startedInBackground = ProcessInfo.processInfo.arguments.contains("--background")
  /// `dew` commands running Dew's own actions now (`DewCommands.commandsThatKeepFocusAway`, a moment each): what they cause
  /// doesn't take the user's focus.
  nonisolated(unsafe) static var dewCommandsRunning = 0

  static var suppressed: Bool { neverActivates || dewCommandsRunning > 0 }
  /// For what belongs to the launch.
  static var suppressedAtLaunch: Bool { suppressed || startedInBackground }

  @MainActor static func activate(ignoringOtherApps: Bool = false) {
    guard !suppressed else { return }
    if ignoringOtherApps { NSApp.activate(ignoringOtherApps: true) } else { NSApp.activate() }
  }
}
