import Foundation

// The theme's inputs (the setting, the page's and the wallpaper's colors), read by the Palette (Palette.swift) and the
// engine.

/// The user's theme setting. Persist the raw value; default `.magic`.
public enum ColorSchemeSetting: String, CaseIterable, Codable, Sendable {
  case light, dark, system, magic
  /// Your own colors, picked with the theme picker (`CustomTheme`); called Personal.
  case custom

  public static let `default`: ColorSchemeSetting = .magic

  public var icon: String {
    switch self {
    case .light: return "☀️"
    case .dark: return "🌙"
    case .system: return "💻"
    case .magic: return "🔮"
    case .custom: return "🎨"
    }
  }

  public var title: String {
    switch self {
    case .light: return "Light"
    case .dark: return "Dark"
    case .system: return "System"
    case .magic: return "Magic"
    case .custom: return "Personal"
    }
  }

  /// Plain text: the Change color scheme picker and Settings show it as is (no
  /// Markdown).
  public var subtitle: String {
    switch self {
    case .light, .dark: return ""
    case .system: return "Switches between Light and Dark with your Mac."
    case .magic: return "Matches the colors of the page you're on."
    case .custom: return "Your own colors, from the theme picker."
    }
  }

  /// "🔮 Magic" etc.
  public var displayTitle: String { "\(icon) \(title)" }
}

/// The page tint that drives the magic theme: either the brand static background (dynamic light/dark
/// asset) or a concrete, already quantised color.
public enum PageColor: Hashable, Sendable {
  case staticBackground
  case color(RGBA)
}

/// Raw color inputs of the active page, as reported by the engine.
public struct PageColors: Equatable, Sendable {
  /// Sampled color of the page's top rows (`BrowserState.pageTopColor`).
  public var sampledTop: RGBA?
  /// `<meta name="theme-color">` (`BrowserState.themeColor`).
  public var themeColor: RGBA?
  /// Page / under-page background color.
  public var background: RGBA?
  /// Favicon key color (`KeyColorExtraction.colors(of:precision: .low, adjustAccent: true).accent`).
  public var faviconAccent: RGBA?
  /// Site-specific accent override, raw (old: Slack sidebar theme color).
  public var accentOverride: RGBA?

  public init(sampledTop: RGBA? = nil, themeColor: RGBA? = nil, background: RGBA? = nil, faviconAccent: RGBA? = nil, accentOverride: RGBA? = nil) {
    self.sampledTop = sampledTop
    self.themeColor = themeColor
    self.background = background
    self.faviconAccent = faviconAccent
    self.accentOverride = accentOverride
  }

  /// Inputs from the engine's page state (`pageTopColor`, `themeColor`); background and favicon
  /// accent come from elsewhere (under-page color, `KeyColorExtraction` on the favicon).
  public init(state: BrowserState, background: RGBA? = nil, faviconAccent: RGBA? = nil, accentOverride: RGBA? = nil) {
    self.init(sampledTop: state.pageTopColor, themeColor: state.themeColor, background: background, faviconAccent: faviconAccent, accentOverride: accentOverride)
  }

  /// `BrowserTab.pageColor`: sampled top ?? theme ?? background (each `roundedToHPLuv`); near-white or
  /// unsaturated light pages → static background, light pages on a dark system → static
  /// background, otherwise the color `.highlighted(.low)`.
  public func pageColor(systemIsDark: Bool) -> PageColor? {
    guard let raw = sampledTop ?? themeColor ?? background else { return nil }
    let color = raw.roundedToHPLuv()
    let hp = color.hpluv
    if hp.lightness > 98 || hp.pastelSaturation < 10 && hp.lightness > 30 { return .staticBackground }
    if hp.lightness > 65 && systemIsDark { return .staticBackground }
    return .color(color.highlighted(.low))
  }

  /// Title-bar color: sampled top ?? background (both `roundedToHPLuv`). Theme color is not used.
  public var pageTitleColor: RGBA? {
    (sampledTop ?? background)?.roundedToHPLuv()
  }

  /// Color of the toolbar band atop the page's card (the unified top bar, any theme): sampled top ?? theme color ??
  /// background, unrounded, so the band meets the page's top without a seam.
  public var toolbarColor: RGBA? {
    sampledTop ?? themeColor ?? background
  }

  /// `BrowserTab.updatePageAccentColor`: override ?? theme color → accent ?? sampled top → accent ??
  /// favicon accent (each `roundedToAccent(failable: true)`; raw inputs, not quantised).
  public func accentCandidate(targetSaturation: Double = ColorMath.defaultColorfulTargetSaturation) -> RGBA? {
    if let override = accentOverride?.roundedToAccent(failable: true, targetSaturation: targetSaturation) { return override }
    if let theme = themeColor?.roundedToAccent(failable: true, targetSaturation: targetSaturation) { return theme }
    if let top = sampledTop?.roundedToAccent(failable: true, targetSaturation: targetSaturation) { return top }
    return faviconAccent
  }

  /// `Palette.pageAccentColor` for this page (without the previous-page memory): monochrome
  /// candidates (only possible from the favicon) are dropped unless `includeFaviconColor`.
  public func pageAccentColor(includeFaviconColor: Bool, targetSaturation: Double = ColorMath.defaultColorfulTargetSaturation) -> RGBA? {
    guard let candidate = accentCandidate(targetSaturation: targetSaturation) else { return nil }
    return !includeFaviconColor && candidate.isBasicallyMonochrome ? nil : candidate
  }
}

/// Colors derived from the new-page wallpaper. See `KeyColorExtraction.colors(of:)`.
public struct WallpaperColors: Equatable, Sendable {
  /// Image average color, `roundedToHPLuv` → palette background.
  public var average: RGBA?
  /// Best light-appearance background color among the key colors (`roundedToHPLuv`).
  public var neutral: RGBA?
  /// Best dark-appearance background color (`neutral` is the light one).
  public var neutralDark: RGBA?
  /// Most colorful key color (lightness/saturation adjusted) → palette accent.
  public var accent: RGBA?
  /// 5th key color.
  public var mid: RGBA?

  public init(average: RGBA? = nil, neutral: RGBA? = nil, neutralDark: RGBA? = nil, accent: RGBA? = nil, mid: RGBA? = nil) {
    self.average = average
    self.neutral = neutral
    self.neutralDark = neutralDark
    self.accent = accent
    self.mid = mid
  }

  /// `ImageColors.isBasicallyMonochrome`.
  public var isBasicallyMonochrome: Bool {
    accent == mid && accent?.isBasicallyMonochrome == true
  }
}
