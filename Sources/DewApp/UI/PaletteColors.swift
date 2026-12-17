import AppKit
import DewCore

/// The palette's colors as plain values, for the update loop (docs/app-ui.md): a view reads them through a
/// value-compared `StateObservation` (`PaletteColors.observe`) into a stored copy and lays out and draws from that
/// copy, never from the @Observable palette. A palette write that changes none of them lays nothing out.
struct PaletteColors: Equatable {
  var background: NSColor = .staticBackground
  /// Words on an accent fill (`HintInk.onAccentFill`): Light or Dark's own background in Magic, never its tint.
  var onAccent: NSColor = .staticBackground
  var accent: NSColor = .accentMain
  var accentAlt: NSColor = .accentSide
  var incognito = false
  var glassFrame = false
  var frameGlassBoost: Double = 0
  var resolvedColorScheme: ColorScheme = .light

  init() {}

  @MainActor init(_ palette: Palette?) {
    guard let palette else { return }
    background = palette.background
    onAccent = HintInk.onAccentFill(palette)
    accent = palette.accent
    accentAlt = palette.accentAlt
    incognito = palette.incognito
    glassFrame = palette.glassFrame
    frameGlassBoost = palette.frameGlassBoost
    resolvedColorScheme = palette.resolvedColorScheme
  }

  /// `Palette.frameFill`.
  var frameFill: NSColor { glassFrame ? .clear : background }

  /// `Palette.frameGlassFillOpacity(dark:)`.
  @MainActor func frameGlassFillOpacity(dark: Bool) -> Double {
    if !incognito, let fill = MaxGlass.fill { return fill.opacity(dark: dark) }
    return incognito ? InkGlass.glassFillOpacity : min(1, Palette.glassFillOpacity(dark: dark) + frameGlassBoost)
  }

  /// Follows `palette()`'s colors: `apply` gets the new copy each time one of them changes (not at the start: the view
  /// takes `PaletteColors(palette())` itself as it's made).
  @MainActor static func observe(_ palette: @escaping @MainActor () -> Palette?, fileID: String = #fileID, line: Int = #line,
                                 _ apply: @escaping @MainActor (PaletteColors) -> Void) -> StateObservation {
    StateObservation(value: { PaletteColors(palette()) }, changed: { _ in apply(PaletteColors(palette())) },
                    fileID: fileID, line: line)
  }
}
