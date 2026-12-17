import AppKit

/// How the controls on a card's toolbar band are inked, from the colors the band really shows (unified top bar). The
/// band takes the page's own top color, unrounded (`PageColors.toolbarAppearance`), so unlike the frame (snapped away from
/// mid-tones by `roundedToHPLuv`) it can be a mid-tone, where the top bar's secondary ink (~50 %) falls under 3:1: a blue
/// or red header (#1877f2: 2.6:1). And in Magic the accent comes from that same color (`roundedToAccent`: its hue,
/// lightness 55–75), so an accent glyph on the band can match it exactly and vanish; there it takes the band's ink
/// instead. Set on the band's controls with `.environment(\.toolbarInk, …)`;
/// nil off the band.
public struct ToolbarInk: Equatable, Sendable {
  /// The band's colors (sRGB, opaque): one, or points along a gradient.
  public let backgrounds: [RGBA]
  /// The controls' appearance on the band.
  public let isDark: Bool
  /// The secondary ink doesn't reach 3:1 here: icons take the primary ink, and text drops its fading.
  public let strong: Bool

  public init(backgrounds: [RGBA], isDark: Bool) {
    let opaque = backgrounds.map { RGBA(r: $0.r, g: $0.g, b: $0.b) }
    self.backgrounds = opaque.isEmpty ? [isDark ? RGBA(r: 0, g: 0, b: 0) : RGBA(r: 1, g: 1, b: 1)] : opaque
    self.isDark = isDark
    strong = LabelInk.secondary(dark: isDark).minimumContrast(over: self.backgrounds) < Contrast.icon
  }


  /// A text's opacity on the band: `normal`, or full on a band where faded text doesn't read.
  public func textOpacity(_ normal: Double) -> Double { strong ? 1 : normal }

  /// Neutral plate fill opacity for a main-toolbar button in rest/hover/press/open states, raised on strong bands
  /// (saturated Magic headers and gradients) so the hover plate stays perceptible over mid-tone fills.
  public var hoverPlateOpacity: Double { strong ? (isDark ? 0.12 : 0.10) : 0.08 }
  public var pressPlateOpacity: Double { strong ? (isDark ? 0.20 : 0.16) : 0.14 }
  public var openPlateOpacity: Double { strong ? (isDark ? 0.14 : 0.12) : 0.10 }

  /// Primary-ink opacity for a disabled navigation glyph on this band: starts at 0.50 on normal bands (0.68 on strong
  /// saturated/gradient Magic bands) and steps up until the composed ink meets the contrast target (`C10 >= 3:1`,
  /// strengthened to `3.7:1` on strong bands so thin glyphs stay crisp over saturated fills) while staying dimmer than
  /// enabled ink.
  public func disabledIconOpacity(minContrast: Double = Contrast.icon) -> Double {
    let base = LabelInk.primary(dark: isDark)
    let target = strong ? max(minContrast, 3.7) : minContrast
    let cap = strong ? 0.82 : 0.78
    var opacity = strong ? 0.68 : 0.50
    while opacity < cap && base.minimumContrast(over: backgrounds, opacity: opacity) < target {
      opacity = min(cap, ((opacity + 0.04) * 100).rounded() / 100)
    }
    return opacity
  }
}
