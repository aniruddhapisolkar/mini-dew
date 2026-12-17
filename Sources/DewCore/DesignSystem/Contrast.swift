import AppKit
import Synchronization

// Readability checks for ink (text, glyphs) on the colors the theme picks at run time: Magic takes the toolbar band, the
// frame and the accent from the page, so an ink chosen for the usual look can land on a fill of its own lightness
// (dark text on a dark background, a light icon on a light one). WCAG 2 contrast on sRGB, with
// translucent ink composited over the fill: 4.5:1 for text, 3:1 for icons and other meaningful marks.

public enum Contrast {
  /// Ordinary text (WCAG 1.4.3).
  public static let text = 4.5
  /// Icons, glyphs and state marks (WCAG 1.4.11).
  public static let icon = 3.0
}

extension RGBA {
  /// WCAG relative luminance of the color as sRGB (alpha ignored).
  public var relativeLuminance: Double {
    func linear(_ c: Double) -> Double {
      let c = Swift.min(1, Swift.max(0, c))
      return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
  }

  /// WCAG contrast ratio (1...21) between two opaque sRGB colors.
  public func contrastRatio(with other: RGBA) -> Double {
    let a = relativeLuminance, b = other.relativeLuminance
    return (Swift.max(a, b) + 0.05) / (Swift.min(a, b) + 0.05)
  }

  /// This color, at `opacity` of its alpha, over the opaque `background`.
  public func composited(over background: RGBA, opacity: Double = 1) -> RGBA {
    let t = Swift.min(1, Swift.max(0, a * opacity))
    return RGBA(r: background.r + (r - background.r) * t, g: background.g + (g - background.g) * t,
                b: background.b + (b - background.b) * t)
  }

  /// The lowest contrast of this ink, drawn at `opacity`, over any of `backgrounds` (21 for none).
  public func minimumContrast(over backgrounds: [RGBA], opacity: Double = 1) -> Double {
    backgrounds.map { composited(over: $0, opacity: opacity).contrastRatio(with: $0) }.min() ?? 21
  }

  /// This color with its HSLuv lightness moved the least (hue and saturation kept) for it to reach `minimum` over every
  /// background at `opacity`: itself when it already does, nil when no lightness does.
  public func adjustedForContrast(over backgrounds: [RGBA], minimum: Double, opacity: Double = 1) -> RGBA? {
    if minimumContrast(over: backgrounds, opacity: opacity) >= minimum { return self }
    let hsl = hsluv
    for step in 1...100 {
      for direction in [-1.0, 1.0] {
        let lightness = hsl.lightness + direction * Double(step)
        guard (0...100).contains(lightness) else { continue }
        let candidate = RGBA(hsluv: HSLuvColor(hue: hsl.hue, saturation: hsl.saturation, lightness: lightness), alpha: a)
        if candidate.minimumContrast(over: backgrounds, opacity: opacity) >= minimum { return candidate }
      }
    }
    return nil
  }

  /// Ink for this opaque fill, drawn at `opacity`: `preferred` when it reaches `minimum` on it, else `preferred` with its
  /// lightness moved until it does (hue kept: a tag keeps its color), else near-black or white, whichever contrasts more.
  public func readableInk(preferring preferred: RGBA? = nil, minimum: Double = Contrast.text, opacity: Double = 1) -> RGBA {
    if let preferred, let adjusted = preferred.adjustedForContrast(over: [self], minimum: minimum, opacity: opacity) {
      return adjusted
    }
    return Self.inkBlack.contrastRatio(with: self) >= Self.inkWhite.contrastRatio(with: self) ? Self.inkBlack : Self.inkWhite
  }

  static let inkBlack = RGBA(r: 0.1, g: 0.1, b: 0.1)
  static let inkWhite = RGBA(r: 1, g: 1, b: 1)
}

/// The system's label inks as sRGB with their alpha, for contrast maths (`NSColor.labelColor`, `secondaryLabelColor`,
/// which `Color.primary` / `.secondary` draw with), resolved once per appearance.
public enum LabelInk {
  public static func primary(dark: Bool) -> RGBA { dark ? primaryDark : primaryLight }
  public static func secondary(dark: Bool) -> RGBA { dark ? secondaryDark : secondaryLight }

  private static let primaryLight = resolve(.labelColor, dark: false, fallback: RGBA(r: 0, g: 0, b: 0, a: 0.85))
  private static let primaryDark = resolve(.labelColor, dark: true, fallback: RGBA(r: 1, g: 1, b: 1, a: 0.85))
  private static let secondaryLight = resolve(.secondaryLabelColor, dark: false, fallback: RGBA(r: 0, g: 0, b: 0, a: 0.5))
  private static let secondaryDark = resolve(.secondaryLabelColor, dark: true, fallback: RGBA(r: 1, g: 1, b: 1, a: 0.55))

  private static func resolve(_ color: NSColor, dark: Bool, fallback: RGBA) -> RGBA {
    guard let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) else { return fallback }
    return color.srgbRGBA(in: appearance) ?? fallback
  }
}

extension NSColor {
  /// sRGB components (gamut-mapped) of the color as drawn in `appearance`, for contrast maths.
  func srgbRGBA(in appearance: NSAppearance) -> RGBA? {
    var converted: NSColor?
    appearance.performAsCurrentDrawingAppearance {
      converted = self.usingColorSpace(.sRGB)
    }
    guard let converted else { return nil }
    return RGBA(r: converted.redComponent, g: converted.greenComponent, b: converted.blueComponent, a: converted.alphaComponent)
  }
}

/// Memo of `RGBA.readableInk` for dynamic colors, which resolve on every draw (a pure-function cache, like
/// `ColorOperationCache`).
final class ReadableInkCache: Sendable {
  private struct Key: Hashable {
    var surface: RGBA
    var preferred: RGBA?
    var minimum: Double
    var opacity: Double
  }

  private let storage = Mutex<[Key: RGBA]>([:])

  func ink(on surface: RGBA, preferring preferred: RGBA?, minimum: Double, opacity: Double) -> RGBA {
    let key = Key(surface: surface, preferred: preferred, minimum: minimum, opacity: opacity)
    if let hit = storage.withLock({ $0[key] }) { return hit }
    let value = surface.readableInk(preferring: preferred, minimum: minimum, opacity: opacity)
    storage.withLock { table in
      if table.count >= 1000 { table.removeAll(keepingCapacity: true) }
      table[key] = value
    }
    return value
  }

  static let shared = ReadableInkCache()
}

// The contrast maths on NSColor (docs/app-ui.md).

public extension NSColor {
  /// This ink, to be drawn at `opacity`, where it reads on `fill` (`minimum`, text by default); else with its lightness
  /// moved until it does, else near-black or white (`RGBA.readableInk`). Resolved per appearance; a translucent fill is
  /// taken over the appearance's window background.
  func readable(on fill: NSColor, minimum: Double = Contrast.text, opacity: Double = 1) -> NSColor {
    let ink = self
    return .dynamic { appearance in
      guard let rawFill = fill.srgbRGBA(in: appearance) else { return ink }
      let base = ColorMath.isDark(appearance) ? RGBA(r: 0.12, g: 0.12, b: 0.12) : RGBA(r: 1, g: 1, b: 1)
      let surface = rawFill.composited(over: base)
      let preferred = ink.srgbRGBA(in: appearance)
      let chosen = ReadableInkCache.shared.ink(on: surface, preferring: preferred, minimum: minimum, opacity: opacity)
      return chosen == preferred ? ink : chosen.nsColor
    }
  }

  /// This color laid over `base` (itself over the appearance's window background), as one opaque color.
  func flattened(over base: NSColor) -> NSColor {
    let top = self, bottom = base
    return .dynamic { appearance in
      guard let t = top.srgbRGBA(in: appearance), let b = bottom.srgbRGBA(in: appearance) else { return top }
      let window = ColorMath.isDark(appearance) ? RGBA(r: 0.12, g: 0.12, b: 0.12) : RGBA(r: 1, g: 1, b: 1)
      return t.composited(over: b.composited(over: window)).nsColor
    }
  }
}
