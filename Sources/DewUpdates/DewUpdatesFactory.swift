import DewCore
import Foundation

/// Entry point resolved via `NSClassFromString("DewUpdatesFactory")` when `DewUpdates.framework` is loaded lazily.
@objc(DewUpdatesFactory)
public final class DewUpdatesFactory: NSObject, DewUpdatesDriverFactory, Sendable {
  public override init() { super.init() }

  @MainActor
  public func makeUpdater() -> any AppUpdaterDriver {
    SparkleAppUpdater()
  }

  @MainActor
  public func runLatestUpdateAndExit() -> Never {
    LatestDewUpdate.run()
  }
}
