import Foundation

/// Engine-wide settings that follow the user's preferences (applied at launch and whenever they change):
/// - Appearance: Light/Dark override page appearance, and so do the Custom theme's Light / Dark; System, Magic and
///   Custom's Auto follow macOS in every profile.
/// - Advanced › "Third-party cookies": Chrome's "Block third-party cookies" when off.
/// - Websites › "Sign-in prompts": Chromium's FEDERATED_IDENTITY_API default for every profile (FedCM's own prompts).
/// - Websites › Default: the default permission of every site (Chrome gets it as the default content setting of every
/// profile; site rows are per-origin settings on top).
/// - Advanced › "Notifications — From webpages: Never": notifications blocked by default for every site.
@MainActor
public final class EnginePreferences {
  public let engine: any BrowserEngine
  public let preferences: Preferences
  private let defaultPreference: () -> PagePreference
  private var appliedColorScheme: BrowserColorScheme?

  public init(engine: any BrowserEngine, preferences: Preferences, defaultPreference: @escaping () -> PagePreference) {
    self.engine = engine
    self.preferences = preferences
    self.defaultPreference = defaultPreference
  }

  public func applyAll() {
    applyColorScheme()
    applyThirdPartyCookies()
    applyDefaultContentSettings()
    applySignInPrompts()
  }

  /// Magic follows macOS for pages; only its native frame follows the sampled page color. Custom's Light / Dark force it
  /// as the Light and Dark themes do, its Auto follows macOS.
  public func applyColorScheme() {
    let scheme: BrowserColorScheme
    switch preferences.colorScheme {
    case .light: scheme = .light
    case .dark: scheme = .dark
    case .system, .magic: scheme = .system
    case .custom:
      switch preferences.customTheme.appearance {
      case .auto: scheme = .system
      case .light: scheme = .light
      case .dark: scheme = .dark
      }
    }
    guard scheme != appliedColorScheme else { return }
    engine.setColorScheme(scheme)
    appliedColorScheme = scheme
  }

  public func applyThirdPartyCookies() {
    engine.setThirdPartyCookiesAllowed(preferences.allowThirdPartyCookies)
  }

  /// FedCM's prompts that a site shows on its own (One Tap): allowed or blocked for every site, at once. Chromium never
  /// applies this to a sign-in button the person clicks (FedCM's active mode).
  public func applySignInPrompts() {
    engine.setDefaultContentSetting(.signInPrompts, value: preferences.allowSignInPrompts ? .allow : .block)
  }

  /// Websites › Default and the notification setting.
  public func applyDefaultContentSettings() {
    for (kind, value) in Self.defaultContentSettings(defaultPreference(), notifications: preferences.notificationSetting) {
      engine.setDefaultContentSetting(kind, value: value)
    }
  }

  /// The engine defaults for the default website preferences; "Never" blocks notifications whatever the default row says.
  public static func defaultContentSettings(_ preference: PagePreference, notifications: WebNotificationSetting)
    -> [(ContentSettingKind, ContentSettingValue)] {
    SitePreferenceRules.contentSettings(for: preference).map { kind, value in
      kind == .notifications && notifications == .none ? (kind, .block) : (kind, value)
    }
  }
}

public extension EnginePreferences {
  /// Chromium features chosen by preferences at launch (they need a restart):
  /// Advanced "High refresh rate" not drawing pages at full rate at launch (`HighRefreshRate.pagesAtFullRate`)
  /// = `ThrottleMainFrameTo60Hz`, Chromium's equivalent of WebKit's
  /// `PreferPageRenderingUpdatesNear60FPSEnabled`: pages render (rAF, main-thread frames) at 60 Hz on a ProMotion display
  /// while scrolling stays at the display's rate, except a Chromium PDF's, which moves only on main frames: PDF renderers
  /// always run at full rate (`HighRefreshRate`). An engine with Chromium patch 0027 always gets the feature (the engine
  /// adds it, `DewEngineSettings.liveMainFrameRate`) and lifts it per renderer while pages are at full rate, so the
  /// choice and the power source switch it without a restart.
  nonisolated static let throttleTo60HzFeature = "ThrottleMainFrameTo60Hz"

  /// Pages' own tools for agents (WebMCP, `document.modelContext`; `dew tools`): off in Chromium 154 (experimental), and
  /// it shows every site the API, so only with Settings › AI "Allow agents" on at launch.
  nonisolated static let webMCPFeature = "WebMCP"

  /// `onBattery` is the power source at launch (`MacHealth.onBattery()`, nil: a Mac without a battery), for "When plugged
  /// in". On an engine without patch 0027 this choice holds until the next launch.
  static func launchFeatures(_ preferences: Preferences, onBattery: Bool?) -> [String] {
    (preferences.highRefreshRate.pagesAtFullRate(onBattery: onBattery) ? [] : [throttleTo60HzFeature])
      + (preferences.allowCommandLineControl ? [webMCPFeature] : [])
  }
}
