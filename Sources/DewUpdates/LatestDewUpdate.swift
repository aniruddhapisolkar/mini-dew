import AppKit
import DewCore
import Sparkle

/// Update Dew from the newer-engine alert: Sparkle's standard update window, with no engine and no Dew window. Sparkle
/// only moves to a higher build, which is the newer Dew the data needs. Installing relaunches into it; any other end
/// of the check (up to date, Remind me later, an error) quits.
@MainActor
final class LatestDewUpdate: NSObject, SPUUpdaterDelegate {
  private static var current: LatestDewUpdate?
  private var controller: SPUStandardUpdaterController?

  static func run() -> Never {
    let update = LatestDewUpdate()
    current = update
    let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: update, userDriverDelegate: nil)
    update.controller = controller
    do {
      try controller.updater.start()
    } catch {
      NSLog("Dew: updater didn't start: %@", String(describing: error))
      exit(0)
    }
    controller.updater.checkForUpdates()
    NSApp.run()
    exit(0)
  }

  /// The feed Dew's own updater reads (`SparkleAppUpdater`): the nightly one when Nightly updates is on, since nightly
  /// builds get a newer Chromium first and are the likeliest to have written the data this build refuses.
  func feedURLString(for updater: SPUUpdater) -> String? { NightlyUpdates.feedURL() }

  /// Through `terminate`, not `exit`: an update Sparkle was told to install on quit installs then.
  func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
    Task { @MainActor in NSApp.terminate(nil) }
  }
}
