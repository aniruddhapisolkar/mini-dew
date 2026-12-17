import Foundation

/// Settings › Advanced "High refresh rate": when pages draw at the display's rate (120 FPS on a ProMotion display)
/// instead of 60. "When plugged in" is the default for anyone who never chose (`Preferences.storedHighRefreshRate`); Off
/// was the earlier default and stays for anyone who turned the old switch off. Scrolling runs at the
/// display's rate either way: only pages' own frames (rAF, style, layout, paint) are held to 60
/// (`EnginePreferences.throttleTo60HzFeature`). Not so in a Chromium PDF: its pages only move on its own frames (the
/// PDF is drawn on the main thread), so a Chromium PDF always runs at the display's rate, whatever this says
/// (the renderer helper's `DewMainFrameRate.h`); at rest it draws no frames, so it costs nothing then.
///
/// "When plugged in" switches as the Mac is plugged in or unplugged, without a reload, on an engine with Chromium patch
/// 0027 (`dew_main_frame_full_rate_v1`); on an engine without it, the choice is made at launch (the power source of
/// that moment) and holds until the next launch. macOS Low Power Mode caps pages at 30 frames a second on top of any of
/// these (Chromium's Energy Saver, `DewEngineCore`'s `ApplyEnergySaver`).
public enum HighRefreshRate: String, Sendable, CaseIterable, Codable {
  case off
  case on
  case pluggedIn

  public var title: String {
    switch self {
    case .off: return "Off"
    case .on: return "Always"
    case .pluggedIn: return "When plugged in"
    }
  }

  /// Whether pages draw at the display's rate right now. `onBattery` is `MacHealth.onBattery()`: nil for a Mac without a
  /// battery, which is always plugged in.
  public func pagesAtFullRate(onBattery: Bool?) -> Bool {
    switch self {
    case .off: return false
    case .on: return true
    case .pluggedIn: return onBattery != true
    }
  }
}

/// Measurement and tests only: a power source Dew takes as the Mac's instead of asking macOS, so "When plugged in" can be
/// tried on a Mac that can't be unplugged (a CI Mac, a desktop). `--power-source=battery|ac` at launch, else the
/// environment's `DEW_POWER_SOURCE`; anything else (or neither, as in normal use) leaves it to macOS.
public enum PowerSourceOverride {
  public static let launchSwitch = "power-source"
  public static let environmentKey = "DEW_POWER_SOURCE"

  /// true: on battery; false: plugged in; nil: no override.
  public static func onBattery(_ value: String?) -> Bool? {
    switch value?.lowercased() {
    case "battery": return true
    case "ac", "plugged-in", "pluggedin": return false
    default: return nil
    }
  }

  public static func onBattery(switchValue: String?, environment: [String: String]) -> Bool? {
    onBattery(switchValue) ?? onBattery(environment[environmentKey])
  }
}
