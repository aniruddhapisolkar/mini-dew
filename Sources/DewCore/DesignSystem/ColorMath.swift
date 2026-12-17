import AppKit
import Synchronization

// Theme color maths on the engine value type `RGBA` (pure, Sendable); `NSColor`'s versions
// (dynamic, resolved per appearance) are below.
//
// Fidelity note: colors are read with their *raw* components in whatever color space they
// live in (Display P3 for mandarin / raspberry / fig), fed into the sRGB-based HSLuv maths, and
// results are built with `NSColor(red:green:blue:alpha:)` (extended sRGB) (see
// `NSColor.themeRGBA(in:)`). Deliberate: the derived colors are tuned to exactly these values.

/// Amount for `highlighted(_:)`, in HSLuv lightness points.
public enum HighlightAmount: Double, CaseIterable, Sendable {
  case low = 3
  case mild = 5
  case medium = 14
  case strong = 20
  case extreme = 30
}

/// Shared theme-maths constants.
public enum ColorMath {
  /// The target saturation: raspberry's HPLuv pastel saturation, resolved in the appearance
  /// current at launch. Raspberry is Display P3, read raw.
  public static func colorfulTargetSaturation(systemIsDark: Bool) -> Double {
    (systemIsDark ? raspberryDarkRaw : raspberryLightRaw).hpluv.pastelSaturation
  }

  /// Target used when no appearance is known (light raspberry).
  public static let defaultColorfulTargetSaturation: Double = colorfulTargetSaturation(systemIsDark: false)

  /// Raw Display-P3 components of the raspberry from before the brand's colors changed:
  /// deliberately kept as they were so Magic's accent scores (`colorfulTargetSaturation`) don't move with the brand's
  /// colors.
  static let raspberryLightRaw = RGBA(r: 1.000, g: 0.300, b: 0.439)
  static let raspberryDarkRaw = RGBA(r: 1.000, g: 0.470, b: 0.575)

  /// How close a color is to a vivid accent.
  public static func colorfulScore(pastelSaturation: Double, lightness: Double, targetSaturation: Double = defaultColorfulTargetSaturation) -> Double {
    guard pastelSaturation > 5 && lightness < 98 && lightness > 3 else { return 0.4 }
    return proximityScore(saturation: pastelSaturation, lightness: lightness, targetSaturation: targetSaturation, targetLightness: 60)
  }

  static func proximityScore(saturation: Double, lightness: Double, targetSaturation: Double, targetLightness: Double) -> Double {
    let saturationScore = pow(1 - (abs(saturation - targetSaturation) / targetSaturation), 2)
    let lightnessScore = pow(1 - (abs(lightness - targetLightness) / 100), 2)
    return 0.5 * saturationScore + 0.5 * lightnessScore
  }

  /// Dark-appearance test for light/dark pairs (exact name match).
  public static func isDark(_ appearance: NSAppearance) -> Bool {
    switch appearance.name {
    case .darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark:
      return true
    default:
      return false
    }
  }
}

// MARK: - RGBA (pure value maths)

extension RGBA {
  public init(hsluv: HSLuvColor, alpha: Double = 1) {
    let rgb = HSLuv.rgb(hsluv)
    self.init(r: rgb.red, g: rgb.green, b: rgb.blue, a: alpha)
  }

  public init(hpluv: HPLuvColor, alpha: Double = 1) {
    let rgb = HSLuv.rgb(hpluv)
    self.init(r: rgb.red, g: rgb.green, b: rgb.blue, a: alpha)
  }

  public var hsluv: HSLuvColor { HSLuv.hsluv(red: r, green: g, blue: b) }
  public var hpluv: HPLuvColor { HSLuv.hpluv(red: r, green: g, blue: b) }

  /// "One step" lighter/darker in HSLuv lightness. Very dark colors
  /// jump up by 2.5x the amount, dark ones get darker, light ones lighter, near-white darker.
  public func highlighted(_ amount: HighlightAmount) -> RGBA {
    let hsl = hsluv
    var lightness = hsl.lightness
    let changeAmount = amount.rawValue
    let thresholdAmount = Swift.max(10, changeAmount)
    switch lightness.rounded() {
    case ..<thresholdAmount:
      lightness += changeAmount * 2.5
    case ..<50:
      lightness -= changeAmount
    case 50...100 - thresholdAmount:
      lightness += changeAmount
    default:
      lightness -= changeAmount
    }
    return RGBA(hsluv: HSLuvColor(hue: hsl.hue, saturation: hsl.saturation, lightness: lightness), alpha: a)
  }

  public func highlighted(_ amount: HighlightAmount?) -> RGBA {
    guard let amount else { return self }
    return highlighted(amount)
  }

  /// Like `highlighted` but threshold = amount and no 2.5x jump.
  public func highlightedUncapped(_ amount: HighlightAmount?) -> RGBA {
    guard let amount = amount?.rawValue else { return self }
    let hsl = hsluv
    var lightness = hsl.lightness
    switch lightness.rounded() {
    case ..<amount:
      lightness += amount
    case ..<50:
      lightness -= amount
    case 50...100 - amount:
      lightness += amount
    default:
      lightness -= amount
    }
    return RGBA(hsluv: HSLuvColor(hue: hsl.hue, saturation: hsl.saturation, lightness: lightness), alpha: a)
  }

  /// For one appearance: HSLuv lightness + amount (clamped),
  /// inverted (darkened) in dark appearances unless `invertInDarkMode` is false.
  public func lighten(by amount: Double, isDark: Bool = false, invertInDarkMode: Bool = true) -> RGBA {
    let hsl = hsluv
    let delta = isDark && invertInDarkMode ? -amount : amount
    let lightness = Swift.min(100, Swift.max(0, hsl.lightness + delta))
    return RGBA(hsluv: HSLuvColor(hue: hsl.hue, saturation: hsl.saturation, lightness: lightness), alpha: a)
  }

  public func darken(by amount: Double, isDark: Bool = false, invertInDarkMode: Bool = true) -> RGBA {
    lighten(by: -amount, isDark: isDark, invertInDarkMode: invertInDarkMode)
  }

  /// Rotates the HSLuv hue.
  public func rotateHue(by amount: Double) -> RGBA {
    let hsl = hsluv
    return RGBA(hsluv: HSLuvColor(hue: (hsl.hue + amount).truncatingRemainder(dividingBy: 360), saturation: hsl.saturation, lightness: hsl.lightness), alpha: a)
  }

  /// Adds HSLuv saturation (clamped 0...100).
  public func saturate(by amount: Double) -> RGBA {
    let hsl = hsluv
    return RGBA(hsluv: HSLuvColor(hue: hsl.hue, saturation: Swift.min(100, Swift.max(0, hsl.saturation + amount)), lightness: hsl.lightness), alpha: a)
  }

  public func withHue(_ hue: Double) -> RGBA {
    let hsl = hsluv
    return RGBA(hsluv: HSLuvColor(hue: hue, saturation: hsl.saturation, lightness: hsl.lightness), alpha: a)
  }

  public func withLightness(_ lightness: Double) -> RGBA {
    let hsl = hsluv
    return RGBA(hsluv: HSLuvColor(hue: hsl.hue, saturation: hsl.saturation, lightness: lightness), alpha: a)
  }

  public func withSaturation(_ saturation: Double) -> RGBA {
    let hsl = hsluv
    return RGBA(hsluv: HSLuvColor(hue: hsl.hue, saturation: saturation, lightness: hsl.lightness), alpha: a)
  }

  /// Takes `other`'s HPLuv hue, keep own pastel saturation
  /// and lightness. With a threshold, hues further apart than it are left unchanged.
  public func matchHue(to other: RGBA, threshold: Double? = nil) -> RGBA {
    let own = hpluv
    var toMatchHue = other.hpluv.hue
    if let threshold, abs(Swift.min(toMatchHue - own.hue, own.hue - toMatchHue + 360)) > threshold {
      toMatchHue = own.hue
    }
    return RGBA(hpluv: HPLuvColor(hue: toMatchHue, pastelSaturation: own.pastelSaturation, lightness: own.lightness), alpha: a)
  }

  /// Quantises page colors to very dark (L ≤ 15) or very light
  /// (L ≥ 85) pastels; near-white keeps its HSLuv saturation, pure white passes through.
  public func roundedToHPLuv() -> RGBA {
    let hp = hpluv
    var pastel = hp.pastelSaturation
    var lightness = hp.lightness
    var saturation = hsluv.saturation

    lightness = Swift.min(Swift.max(0, lightness), 100)

    if lightness.rounded() < 90 && (saturation / 3).rounded() * 3 > 70 {
      lightness = Swift.min(lightness, 15)
    }
    if 15..<50 ~= lightness.rounded() {
      lightness = 15
    }
    if 50..<85 ~= lightness.rounded() {
      lightness = 85
    }
    if lightness > 99.99 {
      return RGBA(hsluv: HSLuvColor(hue: 0, saturation: 0, lightness: 100), alpha: a)
    }
    if lightness > 98 {
      saturation = Swift.min(Swift.max(0, saturation), 100)
      return RGBA(hsluv: HSLuvColor(hue: hp.hue, saturation: saturation, lightness: lightness), alpha: a)
    }
    pastel = Swift.min(Swift.max(0, pastel), 100)
    return RGBA(hpluv: HPLuvColor(hue: hp.hue, pastelSaturation: pastel, lightness: lightness), alpha: a)
  }

  /// Full HSLuv saturation, lightness clamped to 55...75.
  /// When `failable`, colors with `colorfulScore < 0.45` (grays, near-black/white) return nil.
  public func roundedToAccent(failable: Bool = true, targetSaturation: Double = ColorMath.defaultColorfulTargetSaturation) -> RGBA? {
    let hp = hpluv
    if failable && ColorMath.colorfulScore(pastelSaturation: hp.pastelSaturation, lightness: hp.lightness, targetSaturation: targetSaturation) < 0.45 {
      return nil
    }
    let newLightness = 55..<75 ~= hp.lightness.rounded() ? hp.lightness : Swift.min(Swift.max(hp.lightness, 55), 75)
    return RGBA(hsluv: HSLuvColor(hue: hp.hue, saturation: 100, lightness: newLightness), alpha: a)
  }

  /// `colorfulScore` against the given target pastel saturation.
  public func colorfulScore(targetSaturation: Double = ColorMath.defaultColorfulTargetSaturation) -> Double {
    let hp = hpluv
    return ColorMath.colorfulScore(pastelSaturation: hp.pastelSaturation, lightness: hp.lightness, targetSaturation: targetSaturation)
  }

  /// Closeness to a muted near-black (dark) / near-white (light).
  public func backgroundScore(isDark: Bool) -> Double {
    let hsl = hsluv
    return ColorMath.proximityScore(saturation: hsl.saturation, lightness: hsl.lightness, targetSaturation: 40, targetLightness: isDark ? 0 : 100)
  }

  /// HPLuv pastel saturation < 5, or L > 98, or L < 3.
  public var isBasicallyMonochrome: Bool {
    let hp = hpluv
    return hp.pastelSaturation < 5 || hp.lightness > 98 || hp.lightness < 3
  }

  /// For one appearance: monochrome colors are moved to a readable
  /// mid lightness (dark: ½(max(L, 100−L) + 50), light: 100 − that); others pass through.
  public func monoChromeSafe(isDark: Bool) -> RGBA {
    guard isBasicallyMonochrome else { return self }
    let hsl = hsluv
    let darkModeLightness = 0.5 * (Swift.max(hsl.lightness, 100 - hsl.lightness) + 50)
    let lightModeLightness = 100 - darkModeLightness
    return RGBA(hsluv: HSLuvColor(hue: hsl.hue, saturation: hsl.saturation, lightness: isDark ? darkModeLightness : lightModeLightness), alpha: a)
  }

  /// Light UI on colors with HSLuv lightness (rounded) ≥ 50.
  public var prefersLightScheme: Bool {
    hsluv.lightness.rounded() >= 50
  }

  // MARK: Hex

  /// Upper-case `RRGGBB`, or `AARRGGBB` when not opaque (same ARGB order `init?(hex:)` parses).
  /// Channels are clamped to 0...1 and rounded.
  public var hex: String {
    func byte(_ v: Double) -> Int { Int((Swift.min(1, Swift.max(0, v)) * 255).rounded()) }
    let rgb = String(format: "%02X%02X%02X", byte(r), byte(g), byte(b))
    return byte(a) == 255 ? rgb : String(format: "%02X", byte(a)) + rgb
  }

  /// Parses `RGB` (12-bit), `RRGGBB` or `AARRGGBB` (ARGB). Leading or
  /// trailing non-alphanumerics (e.g. `#`) are ignored. Returns nil for other lengths or non-hex.
  public init?(hex: String) {
    let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    guard [3, 6, 8].contains(hex.count), hex.allSatisfy(\.isHexDigit), let int = UInt64(hex, radix: 16) else { return nil }
    let alpha, red, green, blue: UInt64
    switch hex.count {
    case 3:
      (alpha, red, green, blue) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
    case 6:
      (alpha, red, green, blue) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
    default:
      (alpha, red, green, blue) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
    }
    self.init(r: Double(red) / 255, g: Double(green) / 255, b: Double(blue) / 255, a: Double(alpha) / 255)
  }
}

// MARK: - Operation cache (`ColorOperationCache`)

/// The operations `Color` applies per appearance. Values are the parameters that affect the result.
enum ColorOperation: Hashable, Sendable {
  case highlight(amount: Double, uncapped: Bool)
  case lighten(amount: Double, invertInDarkMode: Bool, isDark: Bool)
  case rotateHue(Double)
  case saturate(Double)
  case withLightness(Double)
  case withSaturation(Double)
  case withHue(Double)
  case roundedToHPLuv
  case monoChromeSafe(isDark: Bool)
  case matchHue(RGBA, threshold: Double?)

  func apply(to c: RGBA) -> RGBA {
    switch self {
    case let .highlight(amount, uncapped):
      guard let amount = HighlightAmount(rawValue: amount) else { return c }
      return uncapped ? c.highlightedUncapped(amount) : c.highlighted(amount)
    case let .lighten(amount, invert, isDark): return c.lighten(by: amount, isDark: isDark, invertInDarkMode: invert)
    case let .rotateHue(amount): return c.rotateHue(by: amount)
    case let .saturate(amount): return c.saturate(by: amount)
    case let .withLightness(l): return c.withLightness(l)
    case let .withSaturation(s): return c.withSaturation(s)
    case let .withHue(h): return c.withHue(h)
    case .roundedToHPLuv: return c.roundedToHPLuv()
    case let .monoChromeSafe(isDark): return c.monoChromeSafe(isDark: isDark)
    case let .matchHue(other, threshold): return c.matchHue(to: other, threshold: threshold)
    }
  }
}

/// Bounded, thread-safe memo table for per-appearance color operations (2000
/// entries). Dynamic colors are re-resolved on every draw, so this
/// keeps HSLuv out of the render path. When full it is cleared (bounded, O(1) amortised).
final class ColorOperationCache: Sendable {
  private struct Key: Hashable, Sendable {
    let color: RGBA
    let operation: ColorOperation
  }

  let limit: Int
  private let storage = Mutex<[Key: RGBA]>([:])

  init(limit: Int = 2000) {
    self.limit = limit
  }

  var count: Int { storage.withLock { $0.count } }

  func value(for color: RGBA, operation: ColorOperation) -> RGBA {
    let key = Key(color: color, operation: operation)
    if let hit = storage.withLock({ $0[key] }) { return hit }
    let value = operation.apply(to: color)
    storage.withLock { table in
      if table.count >= limit { table.removeAll(keepingCapacity: true) }
      table[key] = value
    }
    return value
  }

  func removeAll() {
    storage.withLock { $0.removeAll() }
  }

  /// Process-wide memo table used by `Color` operations. A pure-function cache, not a service.
  static let colorOperations = ColorOperationCache()
}

// MARK: - NSColor resolution

extension NSColor {
  /// Color built from theme maths: extended sRGB, as `NSColor(red:green:blue:alpha:)` builds it.
  convenience init(themeRGBA c: RGBA) {
    self.init(red: c.r, green: c.g, blue: c.b, alpha: c.a)
  }

  /// Components the theme maths sees for this color in `appearance`: the raw components of the
  /// resolved `CGColor` (not converted to sRGB), exactly like the old
  /// `NSColor(cgColor: cgColor).getRed(...)`. Grays expand to (w, w, w); other color models are
  /// converted to sRGB.
  func themeRGBA(in appearance: NSAppearance) -> RGBA? {
    var cgColor: CGColor?
    appearance.performAsCurrentDrawingAppearance {
      cgColor = self.cgColor
    }
    return cgColor.flatMap(Self.themeRGBA(of:))
  }

  static func themeRGBA(of cgColor: CGColor) -> RGBA? {
    guard let components = cgColor.components, let model = cgColor.colorSpace?.model else { return nil }
    switch model {
    case .rgb where components.count >= 3:
      return RGBA(r: components[0], g: components[1], b: components[2], a: components.count > 3 ? components[3] : 1)
    case .monochrome where components.count >= 1:
      return RGBA(r: components[0], g: components[0], b: components[0], a: components.count > 1 ? components[1] : 1)
    default:
      guard let srgb = CGColorSpace(name: CGColorSpace.extendedSRGB),
            let converted = cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
            let c = converted.components, c.count >= 3 else { return nil }
      return RGBA(r: c[0], g: c[1], b: c[2], a: c.count > 3 ? c[3] : 1)
    }
  }
}

// The theme color maths on `NSColor` (docs/app-ui.md): dynamic providers and memoised operations. SwiftUI's
// `ColorScheme`, as a plain value with the same cases.

/// A window's or a view's appearance (SwiftUI's `ColorScheme`, the app's own type).
public enum ColorScheme: Hashable, Sendable, CaseIterable {
  case light, dark

  /// The AppKit appearance for it: with Increase Contrast on, the high-contrast one.
  public var appearance: NSAppearance? {
    let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    switch self {
    case .dark: return NSAppearance(named: contrast ? .accessibilityHighContrastDarkAqua : .darkAqua)
    case .light: return NSAppearance(named: contrast ? .accessibilityHighContrastAqua : .aqua)
    }
  }
}

extension NSColor {
  /// A theme-maths color (extended sRGB), public for the app's app module (`NSColor(themeRGBA:)` is DewCore's own).
  public static func theme(_ rgba: RGBA) -> NSColor { NSColor(themeRGBA: rgba) }

  /// A color whose value is computed per appearance (`NSColor(name:dynamicProvider:)`).
  public static func dynamic(_ provider: @escaping @Sendable (NSAppearance) -> NSColor) -> NSColor {
    NSColor(name: nil, dynamicProvider: provider)
  }

  /// A light/dark pair.
  public static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
    .dynamic { ColorMath.isDark($0) ? dark : light }
  }

  /// Light/dark pair of theme-maths values.
  public static func dynamic(light: RGBA, dark: RGBA) -> NSColor {
    guard light != dark else { return NSColor(themeRGBA: light) }
    let lightColor = NSColor(themeRGBA: light), darkColor = NSColor(themeRGBA: dark)
    return .dynamic { ColorMath.isDark($0) ? darkColor : lightColor }
  }

  /// From hex (`RGB`, `RRGGBB` or `AARRGGBB`, sRGB).
  public convenience init?(hex: String) {
    guard let rgba = RGBA(hex: hex) else { return nil }
    self.init(themeRGBA: rgba)
  }

  /// From hex, for compile-time literals.
  convenience init(hexLiteral: String) {
    self.init(themeRGBA: RGBA(hex: hexLiteral) ?? RGBA(r: 0, g: 0, b: 0, a: 0))
  }

  /// Components as the theme maths sees them in `appearance`.
  public func rgba(for appearance: NSAppearance) -> RGBA {
    themeRGBA(in: appearance) ?? RGBA(r: 0, g: 0, b: 0, a: 0)
  }

  /// Gamut-mapped sRGB components in `appearance` (for `BrowserConfig.backgroundColor` etc.).
  public func srgbRGBA(for appearance: NSAppearance) -> RGBA {
    var converted: NSColor?
    appearance.performAsCurrentDrawingAppearance { converted = self.usingColorSpace(.sRGB) }
    guard let converted else { return rgba(for: appearance) }
    return RGBA(r: converted.redComponent, g: converted.greenComponent, b: converted.blueComponent, a: converted.alphaComponent)
  }

  public func isBasicallyMonochrome(for appearance: NSAppearance) -> Bool { rgba(for: appearance).isBasicallyMonochrome }

  /// The color scheme to use on this color in `appearance`.
  public func preferredColorScheme(for appearance: NSAppearance) -> ColorScheme {
    rgba(for: appearance).prefersLightScheme ? .light : .dark
  }

  /// Applies `operation` per appearance, memoised.
  func applying(_ operation: @escaping @Sendable (_ isDark: Bool) -> ColorOperation) -> NSColor {
    let source = self
    return .dynamic { appearance in
      guard let rgba = source.themeRGBA(in: appearance) else { return source }
      let result = ColorOperationCache.colorOperations.value(for: rgba, operation: operation(ColorMath.isDark(appearance)))
      return NSColor(themeRGBA: result)
    }
  }

  public func highlighted(_ amount: HighlightAmount) -> NSColor {
    applying { _ in .highlight(amount: amount.rawValue, uncapped: false) }
  }

  public func highlighted(_ amount: HighlightAmount?) -> NSColor {
    guard let amount else { return self }
    return highlighted(amount)
  }

  public func highlightedUncapped(_ amount: HighlightAmount?) -> NSColor {
    guard let amount else { return self }
    return applying { _ in .highlight(amount: amount.rawValue, uncapped: true) }
  }

  public func lighten(by amount: Double, invertInDarkMode: Bool = true) -> NSColor {
    applying { .lighten(amount: amount, invertInDarkMode: invertInDarkMode, isDark: $0) }
  }

  public func darken(by amount: Double, invertInDarkMode: Bool = true) -> NSColor {
    lighten(by: -amount, invertInDarkMode: invertInDarkMode)
  }

  public func rotateHue(by amount: Double) -> NSColor { applying { _ in .rotateHue(amount) } }
  public func saturate(by amount: Double) -> NSColor { applying { _ in .saturate(amount) } }
  public func withHue(_ hue: Double) -> NSColor { applying { _ in .withHue(hue) } }
  public func withLightness(_ lightness: Double) -> NSColor { applying { _ in .withLightness(lightness) } }
  public func withSaturation(_ saturation: Double) -> NSColor { applying { _ in .withSaturation(saturation) } }
  public var roundedToHPLuv: NSColor { applying { _ in .roundedToHPLuv } }
  public var monoChromeSafe: NSColor { applying { .monoChromeSafe(isDark: $0) } }

  /// `matchHue(to:threshold:)` with both colors resolved in the same appearance.
  public func matchHue(to other: NSColor, threshold: Double? = nil) -> NSColor {
    let source = self, target = other
    return .dynamic { appearance in
      guard let rgba = source.themeRGBA(in: appearance) else { return source }
      guard let toMatch = target.themeRGBA(in: appearance) else { return source }
      return NSColor(themeRGBA: ColorOperationCache.colorOperations.value(for: rgba, operation: .matchHue(toMatch, threshold: threshold)))
    }
  }

  /// SwiftUI's `Color.opacity(_:)`: the same color at `alpha` times its own alpha, per appearance.
  public func opacity(_ alpha: Double) -> NSColor {
    let source = self
    return .dynamic { appearance in
      var resolved = source
      appearance.performAsCurrentDrawingAppearance { resolved = source.usingColorSpace(.extendedSRGB) ?? source }
      return resolved.withAlphaComponent(resolved.alphaComponent * alpha)
    }
  }

  /// SwiftUI's `colorMultiply(_:)` on a view drawn in this color: each component, alpha too, times `other`'s, both as
  /// the appearance draws them. White × a color is that color; black × anything stays black.
  public func multiplied(by other: NSColor) -> NSColor {
    let source = self, tint = other
    return .dynamic { appearance in
      var a = source, b = tint
      appearance.performAsCurrentDrawingAppearance {
        a = source.usingColorSpace(.extendedSRGB) ?? source
        b = tint.usingColorSpace(.extendedSRGB) ?? tint
      }
      guard a.colorSpace == .extendedSRGB, b.colorSpace == .extendedSRGB else { return source }
      return NSColor(colorSpace: .extendedSRGB,
                     components: [a.redComponent * b.redComponent, a.greenComponent * b.greenComponent,
                                  a.blueComponent * b.blueComponent, a.alphaComponent * b.alphaComponent], count: 4)
    }
  }

  /// This color as `appearance` draws it (a `CGColor` for a layer, which doesn't follow the appearance by itself).
  ///
  /// A color outside sRGB (the brand's Display P3 swatches: raspberry, mandarin, fig, and the accents made from them)
  /// comes back as a `CGColor` made from its extended-sRGB components. Core Animation clamps an NSColor's own `cgColor`
  /// (and a Display P3 or `converted(to:)` one) to sRGB before blending it, while one made with
  /// `CGColor(colorSpace: extendedSRGB, components:)` blends unclamped: raspberry at 25 % on the light frame is red
  /// 255, not the 249 a clamped one gives (measured on a test Mac, 19 Nov 2026).
  public func cgColor(in appearance: NSAppearance) -> CGColor {
    var color = cgColor
    appearance.performAsCurrentDrawingAppearance { color = self.cgColor }
    return Self.composable(color)
  }

  private static let extendedSRGB = CGColorSpace(name: CGColorSpace.extendedSRGB)

  /// `color` as Core Animation blends it unclamped: remade from its extended-sRGB components when they're outside sRGB.
  public static func composable(_ color: CGColor) -> CGColor {
    guard let space = color.colorSpace, space.model == .rgb, space.name != CGColorSpace.sRGB,
          let ext = extendedSRGB,
          let converted = space.name == CGColorSpace.extendedSRGB ? color : color.converted(to: ext, intent: .defaultIntent, options: nil),
          let c = converted.components, c.count == 4, c[0..<3].contains(where: { $0 > 1 || $0 < 0 }) else { return color }
    return CGColor(colorSpace: ext, components: c) ?? color
  }
}
