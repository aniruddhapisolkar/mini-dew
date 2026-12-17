// The theme's colors, as NSColor.
import AppKit
import Observation

extension ColorSchemeSetting {
  /// Appearance forced on web content: light/dark force it, system and magic follow the system
  /// (magic does not force pages dark). nil = follow system. Custom's is its own Light / Dark / Auto
  /// (`CustomTheme.Appearance.webViewColorScheme`), so it's nil here.
  public var webViewColorScheme: ColorScheme? {
    switch self {
    case .light: return .light
    case .dark: return .dark
    case .system, .magic, .custom: return nil
    }
  }
}

extension CustomTheme.Appearance {
  /// What web pages get: Light and Dark force it, as the Light and Dark themes do; Auto follows the
  /// Mac (nil).
  public var webViewColorScheme: ColorScheme? {
    switch self {
    case .auto: return nil
    case .light: return .light
    case .dark: return .dark
    }
  }
}

/// The app theme (docs/app-ui.md), its outputs NSColor. The owner feeds it the active page's colors (`apply(page:)`),
/// the wallpaper (`apply(wallpaper:)`) and a few UI states, and views read the resulting colors. The app's views
/// observe it.
///
/// Outputs are computed once per input change and cached, so view bodies never run HSLuv (dynamic colors are
/// additionally memoised per appearance).
@MainActor
@Observable
public final class Palette {
  // MARK: Inputs

  /// Theme setting (`Preferences.colorScheme`).
  public var setting: ColorSchemeSetting {
    didSet { if oldValue != setting { recompute() } }
  }

  /// Whether the system appearance is dark. Update it
  /// from `NSApp.effectiveAppearance`; it affects the page-color rules.
  public var systemIsDark: Bool {
    didSet { if oldValue != systemIsDark { updatePageState(); recompute() } }
  }

  /// Magic + focus mode + no sidebar + no top bar (+ not animating).
  /// Allows monochrome (favicon) accents.
  public var includeFaviconColor: Bool {
    didSet { if oldValue != includeFaviconColor { recompute() } }
  }

  /// Wallpaper shown (or onboarding): the new-page wallpaper drives the colors.
  public var showsWallpaper: Bool {
    didSet { if !suppressRecompute, oldValue != showsWallpaper { recompute() } }
  }

  /// New-page backgrounds on screen now (`backdropAppeared`, `backdropDisappeared`): the wallpaper drives the colors
  /// while any is. Counted, since two can show at once (a Dew Agent chat's tab and the one replacing it, a page beside
  /// another): otherwise one going away would turn the wallpaper off under the other, and the frame and sidebar would
  /// take the page's color instead.
  /// Frosted ones (`NewPageBackdrop.Frost`: a Dew Agent chat's tab, the Agents hub's pages) and plain ones (a New Page, an
  /// empty workspace) apart: the frame takes the picture's frosted color, the one those pages show, only while every
  /// background on screen is frosted, else its raw average. The palette picks from the counts, not the last background
  /// to appear.
  private var frostedShown = 0
  private var plainShown = 0

  public func backdropAppeared(frosted: Bool = false) {
    if frosted { frostedShown += 1 } else { plainShown += 1 }
    backdropsChanged()
  }

  public func backdropDisappeared(frosted: Bool = false) {
    if frosted { frostedShown = max(0, frostedShown - 1) } else { plainShown = max(0, plainShown - 1) }
    backdropsChanged()
  }

  /// A background on screen turned frosted or plain in place (a reused view whose page changed kind).
  public func backdropChangedKind(frosted: Bool) {
    if frosted {
      plainShown = max(0, plainShown - 1)
      frostedShown += 1
    } else {
      frostedShown = max(0, frostedShown - 1)
      plainShown += 1
    }
    backdropsChanged()
  }

  /// The appearance the frosted backgrounds' veil is drawn in (the app's frost reads its view's appearance): white in
  /// light, black in dark. Reported by them again when it changes.
  public var frostVeilDark = false {
    didSet { if oldValue != frostVeilDark, frostedOnly { recompute() } }
  }

  /// Every background on screen is frosted: the frame takes the frosted color.
  private var frostedOnly = false {
    didSet { if oldValue != frostedOnly { recompute() } }
  }

  private func backdropsChanged() {
    frostedOnly = frostedShown > 0 && plainShown == 0
    showsWallpaper = frostedShown + plainShown > 0
  }

  /// The window's frame is Liquid Glass (macOS 26+, not in full screen; `AppState.frameIsGlass`): the frame shows
  /// what's behind the window through glass tinted with `background`, so views drawn on it (the sidebar, the
  /// stoplights row) leave it clear (`frameFill`) and highlight with a translucent chip (`frameHighlight`).
  public var glassFrame = false

  /// An incognito workspace is current (`AppState.updatePalette`): the chrome takes the Ink glass look (`InkGlass`),
  /// dark whatever the theme and the Mac's appearance are, and Magic takes no color from the
  /// page or the wallpaper meanwhile. Only Dew's chrome: web content keeps its own colors (`webContentColorScheme`).
  public var incognito: Bool {
    didSet { if oldValue != incognito { recompute() } }
  }

  /// The Custom theme's colors (`Preferences.customTheme`), used while `setting` is `.custom`.
  public var customTheme: CustomTheme = .default {
    didSet { if oldValue != customTheme { recompute() } }
  }

  // MARK: Outputs on the frame

  /// How much of `background` fills the glass frame (and a mini-window's glass) in a dark or light window: 85 % dark,
  /// 65 % light, fixed rather than a Clear ↔ Tinted slider. The views pass the appearance they render
  /// in (the theme's, Magic's from the page, or the system's, live). The rest is the desktop through the glass, frosted
  /// as much as System Settings › Appearance › Liquid Glass says (`NSGlassTintAmount`, which AppKit reads at launch).
  /// With max glass, `--dew-glass-fill=` (`MaxGlass.fill`) replaces both, for every glass style alike.
  public static func glassFillOpacity(dark: Bool) -> Double {
    if let fill = MaxGlass.fill { return fill.opacity(dark: dark) }
    return dark ? 0.85 : 0.65
  }

  /// How much of `background` fills the frame's glass here: almost opaque in incognito (`InkGlass.glassFillOpacity`),
  /// else by appearance (`glassFillOpacity(dark:)`), a touch more for a bold Custom theme (`frameGlassBoost`).
  /// With max glass, `--dew-glass-fill=` is exact here (no Custom boost), so glass is compared at one fill;
  /// incognito keeps its own.
  public func frameGlassFillOpacity(dark: Bool) -> Double {
    if !incognito, let fill = MaxGlass.fill { return fill.opacity(dark: dark) }
    return incognito ? InkGlass.glassFillOpacity : min(1, Self.glassFillOpacity(dark: dark) + frameGlassBoost)
  }

  /// Fill for views drawn on the frame or the floating sidebar's panel that hide what's under them (the tab list's
  /// section headers): the frame color, or nothing on glass (the glass is under them).
  public var frameFill: NSColor { glassFrame ? .clear : background }

  /// Hover / pseudo-selection chip on the frame (workspace tiles, rows): `background.highlighted(.low)`, or on glass a
  /// translucent black that darkens a light window's glass and a translucent white that brightens a dark one's. The
  /// appearance follows the frame's lightness (Magic's frames are snapped to dark or light ones, `roundedToHPLuv`), so
  /// the chip always contrasts with the theme's part of the glass; over any desktop it changes the lightness by at least
  /// a `highlighted(.low)` step. Not a white chip on light glass: at 50 % it's invisible over a near-white
  /// frame.
  public var frameHighlight: NSColor { glassFrame ? Self.glassHighlight : highlightedBackground(background) }

  /// Selected workspace tile fill when not incognito (`accentComplement.opacity(0.25)`), memoised per
  /// `accentComplement` so `Equatable` tile snapshots preserve identity when the accent is unchanged.
  public var accentTileSelection: NSColor {
    let source = accentComplement
    if let memo = tileAccentMemo, memo.accent == source { return memo.color }
    let color = source.opacity(0.25)
    tileAccentMemo = (source, color)
    return color
  }

  /// The selected page's pill and the selected workspace tile, on the frame: their accent tint (nil), or plain glass:
  /// in incognito the neutral white of the Ink glass look (`InkGlass.selection` / `tileSelection`); where the theme has
  /// no accent of its own to give (Magic with no page, last page or wallpaper accent; a Personal theme whose color is
  /// gray), the same glass tinted with what the sidebar shows (`MagicGlass`), never a fallback accent, which would be
  /// a random color. The Agents hub's rows follow page rows: the accent Magic shows there, the last page's, tints
  /// them as it tints the hub's buttons.
  public var neutralSelection: (page: NSColor, tile: NSColor)? {
    if incognito { return (InkGlass.selection, InkGlass.tileSelection) }
    let richer = setting != .custom
    return plainGlassSelection ? (MagicGlass.selection(on: background, richer: richer), MagicGlass.tileSelection(on: background, richer: richer)) : nil
  }

  private static let glassHighlight = NSColor.dynamic(light: NSColor.black.opacity(0.08), dark: NSColor.white.opacity(0.1))

  // MARK: Outputs

  /// Window frame color (behind cards, sidebar and top bar).
  public private(set) var background: NSColor = .staticBackground
  /// Title-bar pill color.
  public private(set) var titleBar: NSColor = .staticBackground
  /// Accent (mandarin unless magic found a page/wallpaper accent).
  public private(set) var accent: NSColor = .accentMain
  /// Secondary accent (fig, or the accent re-hued to 273.2).
  public private(set) var accentAlt: NSColor = .accentSide
  /// Raspberry, or the accent in magic mode.
  public private(set) var accentComplement: NSColor = .accentComplement
  /// No accent of the theme's own (Magic with nothing lending one, Personal's gray): the selection is plain glass
  /// (`neutralSelection`).
  public private(set) var plainGlassSelection = false
  /// Accent for "here" modifiers (pink fallback).
  public private(set) var accentHereModifier: NSColor = Swatch.raspberry
  /// The Custom theme's frame gradient, top-leading to bottom-trailing (nil: the frame is `background`, flat).
  public private(set) var frameGradient: [NSColor]?
  /// How much grain lies over the frame (the Custom theme's, 0 otherwise): the grain layer's opacity.
  public private(set) var frameGrain: Double = 0
  /// How much more of `background` fills the frame's glass (the Custom theme's: up to 4 points at full intensity, so a
  /// bold theme reads a little more solid, deliberately only slightly; 0 otherwise).
  public private(set) var frameGlassBoost: Double = 0
  /// Window appearance; nil = follow the system.
  public private(set) var preferredColorScheme: ColorScheme?
  /// Title-bar appearance; nil = follow the system.
  public private(set) var titleBarColorScheme: ColorScheme?

  /// `preferredColorScheme`, with "follow the system" spelled out (the system's appearance, `systemIsDark`): what a
  /// window's root asks for, never nil. Asked for nil, a window kept the last scheme it was given, so one that had been
  /// dark (the Dark theme, a dark page in Magic, an incognito workspace) stayed dark on a light Mac after going back to
  /// following the system.
  public var resolvedColorScheme: ColorScheme { preferredColorScheme ?? (systemIsDark ? .dark : .light) }

  /// Appearance forced on web content (nil = follow system; magic never forces it).
  /// Appearance forced on web content (nil = follow system; magic never forces it; Personal's Light / Dark force it, its
  /// Auto follows the system). The same in an incognito window: only Dew's chrome goes dark there, and the engine has one
  /// scheme for every profile.
  public var webContentColorScheme: ColorScheme? {
    setting == .custom ? customTheme.appearance.webViewColorScheme : setting.webViewColorScheme
  }

  // MARK: State

  @ObservationIgnored private var page: PageColors?
  @ObservationIgnored private var wallpaper: WallpaperColors?
  @ObservationIgnored private var pageColor: PageColor?
  @ObservationIgnored private var pageTitleColor: RGBA?
  @ObservationIgnored private var pageAccentColor: RGBA?
  @ObservationIgnored private var lastPageColor: PageColor?
  @ObservationIgnored private var lastPageTitleColor: RGBA?
  @ObservationIgnored private var lastPageAccentColor: RGBA?
  @ObservationIgnored private var lastInputs: Inputs?
  @ObservationIgnored private var suppressRecompute = false
  @ObservationIgnored private var magicAccentMemo: (source: RGBA, color: NSColor)?
  @ObservationIgnored private var magicAccentAltMemo: (source: RGBA, color: NSColor)?
  @ObservationIgnored private var matchedStaticBgMemo: (accent: NSColor, color: NSColor)?
  @ObservationIgnored private var backgroundHighlightMemo: (bg: NSColor, color: NSColor)?
  @ObservationIgnored private var tileAccentMemo: (accent: NSColor, color: NSColor)?

  private func highlightedBackground(_ bg: NSColor) -> NSColor {
    if let memo = backgroundHighlightMemo, memo.bg == bg { return memo.color }
    let color = bg.highlighted(.low)
    backgroundHighlightMemo = (bg, color)
    return color
  }

  private func matchedStaticBackground(to targetAccent: NSColor) -> NSColor {
    if let memo = matchedStaticBgMemo, memo.accent == targetAccent { return memo.color }
    let color = NSColor.staticBackground.matchHue(to: targetAccent)
    matchedStaticBgMemo = (targetAccent, color)
    return color
  }

  @inline(__always)
  private func write<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<Palette, T>, _ newValue: T) {
    if Self.writesEqualUpdates || self[keyPath: keyPath] != newValue {
      self[keyPath: keyPath] = newValue
    }
  }
  /// The target saturation (`ColorMath.colorfulTargetSaturation`), fixed at creation.
  @ObservationIgnored public let colorfulTargetSaturation: Double

  public init(setting: ColorSchemeSetting = .magic, systemIsDark: Bool = false, includeFaviconColor: Bool = false, showsWallpaper: Bool = false,
              incognito: Bool = false) {
    self.setting = setting
    self.systemIsDark = systemIsDark
    self.includeFaviconColor = includeFaviconColor
    self.showsWallpaper = showsWallpaper
    self.incognito = incognito
    self.colorfulTargetSaturation = ColorMath.colorfulTargetSaturation(systemIsDark: systemIsDark)
    recompute()
  }

  /// Convenience for the `NSApp.effectiveAppearance` observer. The same appearance again writes
  /// nothing: an observed property's write tells its observers even when the value is the same.
  public func updateSystemAppearance(_ appearance: NSAppearance) {
    let dark = ColorMath.isDark(appearance)
    if Self.writesEqualUpdates || dark != systemIsDark { systemIsDark = dark }
  }

  /// `DEW_PALETTE_WRITE_ALWAYS=1` (set once by the app, `AppState.paletteWritesAlways`): every input written re-derives
  /// and rewrites the outputs, even when they come out the same (for perf comparisons). Off: an update whose outputs
  /// equal the current ones writes no state, so nothing redraws.
  public static var writesEqualUpdates = false

  /// The page colors last fed with `apply(page:)` (diagnostics / E2E).
  public var appliedPage: PageColors? { page }

  /// Feed the active page's colors. `nil` = no active tab or a new page: clears the page colors
  /// *and* the previous-page memory. A page with no colors yet keeps showing the previous
  /// page's colors until its own arrive.
  public func apply(page: PageColors?) {
    self.page = page
    updatePageState()
    recompute()
  }

  /// Feed the wallpaper colors (used while `showsWallpaper`).
  public func apply(wallpaper: WallpaperColors?) {
    self.wallpaper = wallpaper
    recompute()
  }

  /// Atomically updates wallpaper colors and `showsWallpaper` with a single `recompute()` pass.
  public func apply(wallpaper: WallpaperColors?, showsWallpaper: Bool) {
    self.wallpaper = wallpaper
    if Self.writesEqualUpdates || self.showsWallpaper != showsWallpaper {
      suppressRecompute = true
      defer { suppressRecompute = false }
      self.showsWallpaper = showsWallpaper
    }
    recompute()
  }

  // MARK: Page state

  private func updatePageState() {
    guard let page else {
      pageColor = nil
      pageTitleColor = nil
      pageAccentColor = nil
      lastPageColor = nil
      lastPageTitleColor = nil
      lastPageAccentColor = nil
      return
    }
    let newPageColor = page.pageColor(systemIsDark: systemIsDark)
    if newPageColor != pageColor {
      if let pageColor { lastPageColor = pageColor }
      pageColor = newPageColor
    }
    let newTitleColor = page.pageTitleColor
    if newTitleColor != pageTitleColor {
      if let pageTitleColor { lastPageTitleColor = pageTitleColor }
      pageTitleColor = newTitleColor
    }
    let newAccent = page.accentCandidate(targetSaturation: colorfulTargetSaturation)
    if newAccent != pageAccentColor {
      if let pageAccentColor { lastPageAccentColor = pageAccentColor }
      pageAccentColor = newAccent
    }
  }

  // MARK: Derivation

  private struct Inputs: Equatable {
    var incognito: Bool
    var setting: ColorSchemeSetting
    var systemIsDark: Bool
    var pageColor: PageColor?
    var titleSource: TitleSource?
    var accentSource: RGBA?
    var plainGlassSelection: Bool
    var customTheme: CustomTheme?
  }

  /// Title color: a concrete color, or the wallpaper's light/dark neutral pair.
  private enum TitleSource: Equatable {
    case color(RGBA)
    case neutral(light: RGBA, dark: RGBA)
  }

  private func recompute() {
    // Frosted backgrounds alone on screen: the picture's colors as the frost shows them (`NewPageBackdrop.Frost`).
    let activeWallpaper = showsWallpaper ? wallpaper.map { frostedOnly ? NewPageBackdrop.Frost.veiled($0, dark: frostVeilDark) : $0 } : nil
    let effectivePageColor: PageColor? = activeWallpaper.flatMap(wallpaperFrame) ?? pageColor ?? lastPageColor

    var titleSource: TitleSource?
    if let neutral = activeWallpaper?.neutral {
      titleSource = .neutral(light: neutral, dark: activeWallpaper?.neutralDark ?? neutral)
    } else if let title = pageTitleColor ?? lastPageTitleColor {
      titleSource = .color(title)
    }

    var pageAccent = pageAccentColor ?? lastPageAccentColor
    if !includeFaviconColor, pageAccent?.isBasicallyMonochrome == true {
      pageAccent = nil
    }
    let accentSource = pageAccent ?? activeWallpaper?.accent

    // Non-magic outputs don't depend on the page, so page changes don't republish them; nor do incognito's.
    let isMagic = setting == .magic && !incognito
    // The selection is plain glass where the accent would be a fallback: Magic with no accent source, Personal's gray.
    // Everywhere else rows take the accent, the hub's as a page's (70).
    let isCustom = setting == .custom && !incognito
    let selectionIsPlain = isMagic ? accentSource == nil : isCustom && !customTheme.hasOwnAccent
    // Magic's outputs read the Mac's appearance only through the page color (in `pageColor`, from `updatePageState` and
    // `wallpaperFrame`) and for a wallpaper's neutral title color when no page color sets the window's appearance
    // (`titleBar` below). Elsewhere a light ↔ dark change gives the same outputs: they aren't written again.
    let readsSystem: Bool
    if Self.writesEqualUpdates {
      readsSystem = isMagic
    } else if case .neutral? = titleSource, isMagic {
      if case .color? = effectivePageColor { readsSystem = false } else { readsSystem = true }
    } else {
      readsSystem = false
    }
    let inputs = Inputs(incognito: incognito, setting: setting, systemIsDark: readsSystem && systemIsDark, pageColor: isMagic ? effectivePageColor : nil,
                        titleSource: isMagic ? titleSource : nil, accentSource: isMagic ? accentSource : nil,
                        plainGlassSelection: selectionIsPlain,
                        customTheme: isCustom ? customTheme : nil)
    guard inputs != lastInputs else { return }
    lastInputs = inputs

    write(\.plainGlassSelection, inputs.plainGlassSelection)
    guard !incognito else {
      // Ink glass: the frame and the toolbar bands ink, the brand accents (their dark shades), always dark.
      write(\.frameGradient, nil)
      write(\.frameGrain, 0)
      write(\.frameGlassBoost, 0)
      write(\.background, InkGlass.frame)
      write(\.titleBar, InkGlass.band)
      write(\.accent, .accentMain)
      write(\.accentAlt, .accentSide)
      write(\.accentComplement, .accentComplement)
      write(\.accentHereModifier, Swatch.raspberry)
      write(\.preferredColorScheme, .dark)
      write(\.titleBarColorScheme, .dark)
      return
    }

    if setting == .custom {
      applyCustom(customTheme)
      return
    }

    write(\.frameGradient, nil)
    write(\.frameGrain, 0)
    write(\.frameGlassBoost, 0)

    guard setting == .magic else {
      write(\.background, .staticBackground)
      write(\.titleBar, Self.staticTitleBar)
      write(\.accent, .accentMain)
      write(\.accentAlt, .accentSide)
      write(\.accentComplement, .accentComplement)
      write(\.accentHereModifier, Swatch.raspberry)
      let scheme: ColorScheme? = setting == .light ? .light : setting == .dark ? .dark : nil
      write(\.preferredColorScheme, scheme)
      write(\.titleBarColorScheme, scheme)
      return
    }

    // accent / accentHereModifier: (page accent ?? wallpaper accent)?.monoChromeSafe ?? fallback
    // The same page accent gives the same color (a deepened one is a new dynamic color each time it's made, and an
    // accent that changes re-renders what reads it).
    let magicAccent: NSColor? = accentSource.map { source in
      if let memo = magicAccentMemo, memo.source == source { return memo.color }
      let color = Self.monoChromeSafeColor(source)
      magicAccentMemo = (source, color)
      return color
    }
    let nextAccent: NSColor = magicAccent ?? .accentMain
    write(\.accent, nextAccent)
    write(\.accentHereModifier, magicAccent ?? Swatch.raspberry)
    write(\.accentComplement, nextAccent)

    // accentAlt: fig when the accent is monochrome, else the accent re-hued to 273.2; with no accent source, fig itself,
    // as Light and Dark (re-hued mandarin is a washed lavender, #C6ACFF, that the Side drop area's lightened text all but
    // loses on Magic's sidebar).
    let nextAccentAlt: NSColor
    if let accentSource {
      if let memo = magicAccentAltMemo, memo.source == accentSource {
        nextAccentAlt = memo.color
      } else {
        let color = Self.accentAlt(for: accentSource)
        magicAccentAltMemo = (accentSource, color)
        nextAccentAlt = color
      }
    } else {
      nextAccentAlt = .accentSide
    }
    write(\.accentAlt, nextAccentAlt)

    // background: page color; the static background is hue-matched to the accent
    let nextBackground: NSColor
    switch effectivePageColor {
    case nil:
      nextBackground = .staticBackground
    case .staticBackground?:
      nextBackground = matchedStaticBackground(to: nextAccent)
    case .color(let color)?:
      nextBackground = Self.isStaticBackground(color) ? matchedStaticBackground(to: nextAccent) : NSColor(themeRGBA: color)
    }
    write(\.background, nextBackground)

    // Appearance: from page color lightness; static background (or none) follows the system.
    let nextScheme: ColorScheme?
    switch effectivePageColor {
    case .color(let color)?:
      nextScheme = color.prefersLightScheme ? .light : .dark
    case .staticBackground?, nil:
      nextScheme = nil
    }
    write(\.preferredColorScheme, nextScheme)

    // titleBar: page title color ?? background.highlighted(.low), and the appearance on it.
    let nextTitleBar: NSColor
    let nextTitleScheme: ColorScheme?
    switch titleSource {
    case nil:
      nextTitleBar = highlightedBackground(nextBackground)
      nextTitleScheme = nil
    case .color(let color)?:
      nextTitleBar = NSColor(themeRGBA: color)
      nextTitleScheme = color.prefersLightScheme ? .light : .dark
    case let .neutral(light, dark)?:
      // The wallpaper's neutral for the window's appearance (the wallpaper average's, else the Mac's), chosen here with
      // its own appearance: a light/dark pair resolved by the window while the appearance came from the Mac gave dark
      // controls on the dark neutral of a dark wallpaper on a light Mac (and the reverse).
      let windowIsDark = nextScheme.map { $0 == .dark } ?? systemIsDark
      let resolved = (windowIsDark ? dark : light).highlighted(.low)
      nextTitleBar = NSColor(themeRGBA: resolved)
      nextTitleScheme = resolved.prefersLightScheme ? .light : .dark
    }
    write(\.titleBar, nextTitleBar)
    write(\.titleBarColorScheme, nextTitleScheme)
  }

  /// The Custom theme (`CustomTheme`): its frame color and gradient on the HSLuv rails, its accent (mandarin for a gray
  /// main dot), its grain, and its appearance (auto follows the Mac, so its colors are light/dark pairs).
  private func applyCustom(_ theme: CustomTheme) {
    let fixedDark: Bool? = theme.appearance == .auto ? nil : theme.appearance == .dark
    func color(_ make: (Bool) -> RGBA) -> NSColor {
      if let fixedDark { return NSColor(themeRGBA: make(fixedDark)) }
      return .dynamic(light: make(false), dark: make(true))
    }
    let nextBackground = color { theme.frameColor(dark: $0) }
    write(\.background, nextBackground)
    write(\.titleBar, highlightedBackground(nextBackground))
    if theme.isGradient, let light = theme.frameGradient(dark: false), let dark = theme.frameGradient(dark: true) {
      let stops = zip(light, dark).map { pair in
        if let fixedDark { return NSColor(themeRGBA: fixedDark ? pair.1 : pair.0) }
        return .dynamic(light: pair.0, dark: pair.1)
      }
      write(\.frameGradient, stops)
    } else {
      write(\.frameGradient, nil)
    }
    write(\.frameGrain, theme.grainOpacity)
    write(\.frameGlassBoost, 0.04 * theme.intensity)
    let nextAccent: NSColor
    let nextAccentAlt: NSColor
    if let lightAccent = theme.accent(dark: false), let darkAccent = theme.accent(dark: true) {
      nextAccent = color { $0 ? darkAccent : Palette.readableOnLight(lightAccent) }
      nextAccentAlt = color { ($0 ? darkAccent : Palette.readableOnLight(lightAccent)).withHue(273.2) }
    } else {
      nextAccent = .accentMain
      nextAccentAlt = .accentSide
    }
    write(\.accent, nextAccent)
    write(\.accentAlt, nextAccentAlt)
    write(\.accentComplement, nextAccent)
    write(\.accentHereModifier, theme.hasOwnAccent ? nextAccent : Swatch.raspberry)
    let nextScheme = fixedDark.map { $0 ? ColorScheme.dark : .light }
    write(\.preferredColorScheme, nextScheme)
    write(\.titleBarColorScheme, nextScheme)
  }

  /// The frame color from the wallpaper (New Page, an empty workspace, setup): its average when that is light on a light
  /// Mac or dark on a dark one, else its neutral for the Mac's appearance, else the static background. With no website to
  /// follow, Magic follows the Mac, so an empty workspace isn't light on a dark Mac under a light wallpaper.
  private func wallpaperFrame(_ wallpaper: WallpaperColors) -> PageColor? {
    guard let average = wallpaper.average else { return nil }
    if average.prefersLightScheme != systemIsDark { return .color(average) }
    if let neutral = systemIsDark ? wallpaper.neutralDark : wallpaper.neutral, neutral.prefersLightScheme != systemIsDark {
      return .color(neutral)
    }
    return .staticBackground
  }

  private static let staticTitleBar = NSColor.staticBackground.highlighted(.low)
  private static let staticBackgroundHexes: Set<String> = [BrandColor.zero.rgba(dark: false).hex, BrandColor.zero.rgba(dark: true).hex]

  /// Compares the page color's hex with `staticBackground`'s (either appearance).
  private static func isStaticBackground(_ color: RGBA) -> Bool {
    staticBackgroundHexes.contains(color.hex)
  }

  private static func monoChromeSafeColor(_ color: RGBA) -> NSColor {
    guard color.isBasicallyMonochrome else {
      let light = Palette.readableOnLight(color)
      return light == color ? NSColor(themeRGBA: color) : .dynamic(light: light, dark: color)
    }
    return .dynamic(light: Palette.readableOnLight(color.monoChromeSafe(isDark: false)), dark: color.monoChromeSafe(isDark: true))
  }

  /// A light window's accent, deep enough to read at 3:1 on its light glass (Palette.swift's, line for line).
  public nonisolated static func readableOnLight(_ color: RGBA) -> RGBA {
    // (Opaque: a translucent page color could reach it by no lightness, and would stay faint.)
    let opaque = RGBA(r: color.r, g: color.g, b: color.b)
    return opaque.adjustedForContrast(over: [lightGlass], minimum: Contrast.icon) ?? opaque
  }

  /// The light glass an accent is read on (the command bar's, measured 2026-11-26).
  nonisolated static let lightGlass = RGBA(r: 0.988, g: 0.984, b: 0.984)

  private static func accentAlt(for source: RGBA) -> NSColor {
    // The accent's light shade re-hued, so it reads as the accent does.
    let light = readableOnLight(source.monoChromeSafe(isDark: false))
    let dark = source.monoChromeSafe(isDark: true)
    let lightAlt = light.isBasicallyMonochrome ? nil : light.withHue(273.2)
    let darkAlt = dark.isBasicallyMonochrome ? nil : dark.withHue(273.2)
    switch (lightAlt, darkAlt) {
    case let (l?, d?):
      return .dynamic(light: l, dark: d)
    case (nil, nil):
      return .accentSide
    default:
      let fig = BrandColor.fig.nsColor
      let lightColor = lightAlt.map(NSColor.init(themeRGBA:)) ?? fig
      let darkColor = darkAlt.map(NSColor.init(themeRGBA:)) ?? fig
      return .dynamic { ColorMath.isDark($0) ? darkColor : lightColor }
    }
  }
}

/// The selection where the theme has no accent to give (`Palette.neutralSelection`: Magic with nothing lending one, a
/// gray Personal theme): Palette.swift's `MagicGlass`, line for line, as NSColor. Light windows: a light neutral veil
/// the glass's own tint carries through; dark windows: the frame's color a step lighter and a little richer,
/// see-through.
public enum MagicGlass {
  /// Light windows: how much black deepens the glass under the pill and the tile.
  static let lightPill = 0.12, lightTile = 0.12
  /// Dark windows: HSLuv lightness step up, saturation added, and how much of it covers (contrast with the sidebar about
  /// 1.4, a regular workspace's selection's).
  static let darkPillStep = 22.0, darkTileStep = 24.0, darkRicher = 15.0, darkPillOpacity = 0.7, darkTileOpacity = 0.72

  /// The selected page's pill over `background`.
  /// `richer` false on a gray frame (a gray Personal theme, 71): saturating gray only brings out a stray hue (mauve).
  public static func selection(on background: NSColor, richer: Bool = true) -> NSColor {
    .dynamic(light: NSColor.black.opacity(lightPill),
             dark: background.darken(by: darkPillStep).saturate(by: richer ? darkRicher : 0).opacity(darkPillOpacity))
  }

  /// The selected workspace tile (and the open favorite) over `background`: a touch deeper than the pill.
  public static func tileSelection(on background: NSColor, richer: Bool = true) -> NSColor {
    .dynamic(light: NSColor.black.opacity(lightTile),
             dark: background.darken(by: darkTileStep).saturate(by: richer ? darkRicher : 0).opacity(darkTileOpacity))
  }
}

/// Incognito's look, "Ink glass": the Liquid Glass frame kept but almost opaque ink; neutral white selections; the
/// toolbar bands ink too. Dark whatever the theme and the Mac's appearance are (`Palette.incognito`). No line around the
/// window: the ink frame, the top bar's tag and the hat-and-glasses icon say incognito.
public enum InkGlass {
  /// The frame (`#121216`); on glass it fills `glassFillOpacity` of it.
  public static let frame = NSColor(hexLiteral: "121216")
  /// How much of `frame` fills the glass: almost opaque (dark windows' glass is 85 %), a little of the desktop shows.
  public static let glassFillOpacity = 0.94
  /// The cards' toolbar bands, under the URL row (`#18181c`).
  public static let band = NSColor(hexLiteral: "18181c")
  /// A new incognito page (`#141417`).
  public static let newPage = NSColor(hexLiteral: "141417")
  /// The selected page's pill (white 9 %) and the selected workspace tile (white 12 %).
  public static let selection = NSColor.white.opacity(0.09)
  public static let tileSelection = NSColor.white.opacity(0.12)
  /// The top bar's "Incognito" tag: fig's dark value (the catalog's: the ink glass is always dark) at 16 % under
  /// `#d9d1ff`.
  public static let tag = BrandColor.fig.nsColor(dark: true).opacity(0.16)
  public static let tagText = NSColor(hexLiteral: "d9d1ff")
  /// Lazy Search's "Incognito" banner: fig's dark value at 14 % (`IncognitoSearchBanner`).
  public static let searchBanner = BrandColor.fig.nsColor(dark: true).opacity(0.14)
  /// Secondary text on ink (`#96969d`).
  public static let mutedText = NSColor(hexLiteral: "96969d")
  /// Text on ink (`#ececee`).
  public static let text = NSColor(hexLiteral: "ececee")
}
