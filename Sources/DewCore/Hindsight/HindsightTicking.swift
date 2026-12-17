import Foundation

/// When Hindsight's periodic tick runs. A page is only in front of the
/// person while Dew is the active app (`HindsightReading`), so a tick while it isn't reads nothing: the tick runs only
/// while Dew is active, and the app's own activation check starts the new front period at once when it comes back. Only
/// the keep period's daily prune is time-based with Dew in the background: it's looked at on its own, slower timer.
public enum HindsightTicking {
  /// Whether the 2 s tick runs: while Dew is the active app, or always with the kill switch
  /// (`DEW_HINDSIGHT_TICK_ALWAYS=1`).
  public static func runs(appActive: Bool, always: Bool) -> Bool { always || appActive }

  /// How often the daily prune is looked at while watching, Dew active or not (it runs once a day, `HindsightService.prune`).
  public static let pruneCheckInterval: TimeInterval = 3600
}
