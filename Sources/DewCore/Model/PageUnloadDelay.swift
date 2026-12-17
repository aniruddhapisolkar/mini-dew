import Foundation

/// Settings › Advanced "Unload after": how long a page stays loaded once you've left it (it's hidden) before automatic
/// page suspension frees it (`SuspensionPolicy.tabsToSuspend`). Counted from when you left the page, not from when you
/// opened it, so a page always gets the whole wait after you switch away. For anyone who never picks: 12 hours, the
/// wait before there was a choice, or 1 hour on a Mac with 8 GB of memory or less (`standard(forMemory:)`), where a
/// dozen pages left loaded all day is most of what macOS can give an app. This Mac's own, like the switch itself: a Mac
/// with little memory wants a short wait, another Mac of the same account may not.
///
/// Stored as its number of seconds (`Preferences.Keys.pageUnloadDelay`); a stored number that's no longer a choice
/// reads as the nearest one.
public enum PageUnloadDelay: Int, Sendable, CaseIterable, Codable {
  case threeMinutes = 180
  case fiveMinutes = 300
  case tenMinutes = 600
  case fifteenMinutes = 900
  case thirtyMinutes = 1800
  case oneHour = 3600
  case twoHours = 7200
  case sixHours = 21600
  case twelveHours = 43200

  /// The wait before there was a choice, and the default on a Mac with more than 8 GB.
  public static let standard: PageUnloadDelay = .twelveHours

  /// The default for a Mac with `bytes` of memory, for anyone who never picked: 1 hour at 8 GB or less (a base M1–M3),
  /// else 12 hours.
  public static func standard(forMemory bytes: UInt64) -> PageUnloadDelay {
    bytes <= 8 << 30 ? .oneHour : .standard
  }

  /// This Mac's default (`standard(forMemory:)`).
  public static var standardOnThisMac: PageUnloadDelay { standard(forMemory: ProcessInfo.processInfo.physicalMemory) }

  public var seconds: TimeInterval { TimeInterval(rawValue) }

  /// As Settings' menu lists it.
  public var title: String {
    let minutes = rawValue / 60
    if minutes < 60 { return "\(minutes) minutes" }
    let hours = minutes / 60
    return hours == 1 ? "1 hour" : "\(hours) hours"
  }

  /// Its word for `dew settings` and Dew Agent ("3m", "1h").
  public var name: String {
    let minutes = rawValue / 60
    return minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h"
  }

  public init?(name: String) {
    guard let delay = Self.allCases.first(where: { $0.name == name }) else { return nil }
    self = delay
  }

  /// The choice nearest a stored number of seconds (a choice dropped since, or a value written by hand).
  public init(nearest seconds: Int) {
    // Clamped first: a number written by hand (Int.min) can't overflow the distances.
    let seconds = min(max(seconds, Self.threeMinutes.rawValue), Self.twelveHours.rawValue)
    self = Self.allCases.min { abs($0.rawValue - seconds) < abs($1.rawValue - seconds) } ?? .standard
  }
}
