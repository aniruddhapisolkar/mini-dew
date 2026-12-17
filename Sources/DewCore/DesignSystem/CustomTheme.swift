import CoreGraphics
import Foundation

/// The Custom theme:
/// one to three color dots dragged around a picker, an intensity, a grain and light / dark / auto, and the whole app
/// takes it: the frame (a gradient when there's more than one dot), the accent and the new page.
///
/// The twist: every color goes through Magic's HSLuv rails, so no pick can look bad. A dot
/// only chooses a hue and how colorful it is; the theme decides the rest:
/// - the frame is an HPLuv pastel snapped to the light band (L 86…95) or the dark band (L 12…17), like Magic's
///   `roundedToHPLuv` frames, so text on it always reads and nothing turns neon or muddy; past the intensity new themes
///   start at, the bold end (`boldness`) lets it go to a clearly colored frame (light down to L 80, dark up to L 22),
///   still with labels that read;
/// - every dot of a gradient shares that lightness and colorfulness, and the gradient runs round the HSLuv hue circle
///   (not through gray), so two dots can't clash or mix to mud;
/// - the accent is the main dot at full HSLuv saturation and an accent lightness, like Magic's `roundedToAccent`; a
///   near-gray main dot keeps Dew's mandarin.
public struct CustomTheme: Codable, Hashable, Sendable {
  /// ◐ / ☀️ / 🌙: follow the Mac, always light, always dark.
  public enum Appearance: String, Codable, CaseIterable, Sendable {
    case auto, light, dark

    public var title: String {
      switch self {
      case .auto: return "Auto"
      case .light: return "Light"
      case .dark: return "Dark"
      }
    }

    /// Whether this appearance is dark on a Mac whose appearance is `systemIsDark`.
    public func isDark(systemIsDark: Bool) -> Bool {
      switch self {
      case .auto: return systemIsDark
      case .light: return false
      case .dark: return true
      }
    }
  }

  /// A dot on the picker: its HSLuv hue (the angle round the picker's center) and how colorful it is (the distance from
  /// the center: 0 = gray, 1 = as colorful as the theme allows).
  public struct Dot: Codable, Hashable, Sendable {
    public var hue: Double
    public var chroma: Double

    public init(hue: Double, chroma: Double) {
      self.hue = CustomTheme.wrapHue(hue)
      self.chroma = min(1, max(0, chroma))
    }

    private enum CodingKeys: String, CodingKey { case hue, chroma }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      self.init(hue: try c.decode(Double.self, forKey: .hue), chroma: try c.decode(Double.self, forKey: .chroma))
    }
  }

  /// The dots, main first (the big one; it gives the accent). 1…`maxDots`.
  public var dots: [Dot] {
    didSet { dots = Self.clampDots(dots) }
  }
  /// How strong the color is: 0 barely there, 1 as strong as the rails allow (the wave slider).
  public var intensity: Double {
    didSet { intensity = min(1, max(0, intensity)) }
  }
  /// Film grain over the frame: 0 none, 1 the most (the grain dial).
  public var grain: Double {
    didSet { grain = min(1, max(0, grain)) }
  }
  public var appearance: Appearance

  public static let maxDots = 3

  public init(dots: [Dot], intensity: Double = 0.55, grain: Double = 0, appearance: Appearance = .auto) {
    self.dots = Self.clampDots(dots)
    self.intensity = min(1, max(0, intensity))
    self.grain = min(1, max(0, grain))
    self.appearance = appearance
  }

  private enum CodingKeys: String, CodingKey { case dots, intensity, grain, appearance }

  /// Saved themes are clamped like set ones (an empty dot list gets the default dot).
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(dots: (try? c.decode([Dot].self, forKey: .dots)) ?? [],
              intensity: (try? c.decode(Double.self, forKey: .intensity)) ?? 0.55,
              grain: (try? c.decode(Double.self, forKey: .grain)) ?? 0,
              appearance: (try? c.decode(Appearance.self, forKey: .appearance)) ?? .auto)
  }

  /// The first Custom theme: Dew's mandarin morning, soft.
  public static let `default` = CustomTheme(dots: [Dot(hue: 40, chroma: 0.8)], intensity: 0.5)

  public var main: Dot { dots[0] }
  public var isGradient: Bool { dots.count > 1 }

  // MARK: Rails

  /// The frame's calm lightness: light band 93 (barely) → 86 (full), dark band 14 → 17, Magic's dark frames (lifting
  /// dark frames past 17 only makes them charcoal; their color comes from saturation instead). The frame itself goes
  /// on from there over the bold end (`boldness`); the new page keeps this.
  public func frameLightness(dark: Bool) -> Double {
    dark ? 14 + 3 * intensity : 93 - 7 * intensity
  }

  /// Where new themes and the presets start: up to here the frame is the calm pastel, past it the bold end begins.
  public static let calmIntensity = 0.55

  /// 0…1: how far into the bold end the intensity is: 0 up to `calmIntensity`, easing to 1 at full. There the color
  /// owns the window more: a light frame
  /// sits up to 6 points darker and takes up to 72 % of its hue's own HSLuv saturation, a dark one up to 5 points lighter.
  public var boldness: Double {
    let x = min(1, max(0, (intensity - Self.calmIntensity) / (1 - Self.calmIntensity)))
    return x * x * (3 - 2 * x)
  }

  /// The frame's saturation at full chroma: some color even when barely there. Light frames use HPLuv's pastel scale
  /// (all of it at full); dark ones HSLuv's, as HPLuv holds almost no color that dark.
  public func framePastel(dark: Bool) -> Double {
    dark ? min(95, 60 + 35 * intensity) : min(100, 48 + 52 * intensity)
  }

  /// A dot's frame color. Yellows (round 87°) sit up to 4 points lighter in a light frame, where they'd turn khaki;
  /// cool and near-gray dots a little lighter too (`lightLift`).
  public func frameColor(_ dot: Dot, dark: Bool) -> RGBA { frameColor(dot, dark: dark, shift: 0) }

  /// The widest the frame's lightness gets, the gradient's run included: light 79…95, dark 12…23.
  static let lightBand = 79.0...95.0
  static let darkBand = 12.0...23.0

  /// A dot's frame color `shift` points of lightness off its own (the gradient's run), kept inside the bands.
  func frameColor(_ dot: Dot, dark: Bool, shift: Double) -> RGBA {
    let saturation = dot.chroma * framePastel(dark: dark)
    let bold = boldness
    if dark {
      // Reds to oranges (round 20°) slide to maroon when saturated that dark: they stop at 68.
      let warmCap = 95 - 27 * Self.bump(dot.hue, center: 20, width: 30)
      let lightness = frameLightness(dark: true) + 5 * bold + shift
      return RGBA(hsluv: HSLuvColor(hue: dot.hue, saturation: min(saturation, warmCap),
                                    lightness: min(Self.darkBand.upperBound, max(Self.darkBand.lowerBound, lightness))))
    }
    let calm = min(95, frameLightness(dark: false) + 4 * Self.bump(dot.hue, center: 87, width: 25) + Self.lightLift(dot))
    // The bold end's darker frame: yellows (round 87°) give up half of it, where they'd turn mustard, and near-grays
    // most of it (a gray has no color to show for it: Paper and Stone at full only went dingy).
    let drop = 6 * bold * (1 - 0.5 * Self.bump(dot.hue, center: 87, width: 35)) * min(1, dot.chroma / 0.35)
    let lightness = min(Self.lightBand.upperBound, max(Self.lightBand.lowerBound, calm - drop + shift))
    let pastel = RGBA(hpluv: HPLuvColor(hue: dot.hue, pastelSaturation: saturation, lightness: lightness))
    guard bold > 0 else { return pastel }
    // The bold end's color: from the pastel towards the hue's own saturation (HSLuv, which HPLuv's pastel scale stops
    // well short of), the neon hues less of it, as their accents are.
    let own = pastel.hsluv.saturation
    let target = dot.chroma * (72 - 22 * Self.neonRisk(hue: dot.hue))
    return RGBA(hsluv: HSLuvColor(hue: dot.hue, saturation: own + max(0, target - own) * bold, lightness: lightness))
  }

  /// How much lighter a dot's light frame sits than the intensity alone gives: cool hues (blues round 245°) up to 3
  /// points and near-grays up to 2.5, as a cool or gray pastel at the band's middle reads as a dull gray next to a
  /// white page (it brightens Sky, Stone and Mist).
  static func lightLift(_ dot: Dot) -> Double {
    3 * bump(dot.hue, center: 245, width: 60) + 2.5 * max(0, 1 - dot.chroma / 0.35)
  }

  /// The frame's color where one color is needed (chips, the title bar, the glass's fill under a gradient): the main dot's.
  public func frameColor(dark: Bool) -> RGBA { frameColor(main, dark: dark) }

  /// The frame gradient, `count` samples from the first dot to the last, round the hue circle the short way and with
  /// chroma blended; nil with one dot.
  public func frameGradient(dark: Bool, count: Int = 17) -> [RGBA]? {
    guard isGradient else { return nil }
    // The run also falls 4 points of lightness (light: 2 above the frame to 2 below; dark: 1 below to 1 above, the far
    // end a little brighter), still inside the bands, so it reads as depth as well as hue (two pastels at one
    // lightness read as one flat wash).
    let samples = Self.samples(dots, count: count)
    return samples.enumerated().map { index, dot in
      let t = Double(index) / Double(max(1, samples.count - 1))
      return frameColor(dot, dark: dark, shift: dark ? -1 + 2 * t : 2 - 4 * t)
    }
  }

  /// Whether the main dot is colorful enough to give an accent (else Dew's mandarin stays).
  public var hasOwnAccent: Bool { main.chroma >= 0.18 }

  /// The accent: the main dot's hue at full HSLuv saturation and an accent lightness (Magic's `roundedToAccent` range,
  /// 55…75), lighter in a dark window; nil when the main dot is near gray. The hues that turn neon at full saturation
  /// (`neonRisk`: greens, violet to magenta) give up to 18 points of saturation, and in a light window sit up to 12
  /// points darker, so they read as ink, not as a highlighter; oranges sit up to 4 points lighter there.
  public func accent(dark: Bool) -> RGBA? {
    guard hasOwnAccent else { return nil }
    // Yellows turn towards amber rather than darker (a dark yellow is olive).
    let hue = main.hue - 10 * Self.bump(main.hue, center: 87, width: 25)
    // Neon hues also give up some saturation, in both appearances (a dark window's lime and magenta glowed too).
    let risk = Self.neonRisk(hue: main.hue)
    let saturation = 100 - 18 * risk
    if dark { return RGBA(hsluv: HSLuvColor(hue: hue, saturation: saturation, lightness: 70)) }
    // Oranges (round 40°) sit up to 4 points lighter: at 62 they read as brown, not as Dew's mandarin.
    return RGBA(hsluv: HSLuvColor(hue: hue, saturation: saturation, lightness: 62 - 12 * risk + 4 * Self.bump(main.hue, center: 40, width: 35)))
  }

  /// 0…1: how neon a hue gets at full HSLuv saturation (greens round 130°; violet to magenta, all of 285°…335°).
  static func neonRisk(hue: Double) -> Double {
    let magenta = min(1, max(0, 1 - (abs(hueDistance(hue, 310)) - 25) / 20))
    return min(1, max(bump(hue, center: 130, width: 45), magenta))
  }

  /// Degrees between two hues the short way round (0…180).
  public static func hueDistance(_ a: Double, _ b: Double) -> Double {
    var d = abs(wrapHue(a) - wrapHue(b))
    if d > 180 { d = 360 - d }
    return d
  }

  /// 1 at `center`, falling to 0 `width` degrees away round the hue circle.
  static func bump(_ hue: Double, center: Double, width: Double) -> Double {
    var d = abs(wrapHue(hue) - center)
    if d > 180 { d = 360 - d }
    return max(0, 1 - d / width)
  }

  /// A dot as the picker draws it: bright enough to see what it picks (the frame's own color is too pale to read).
  public static func swatch(_ dot: Dot) -> RGBA {
    RGBA(hsluv: HSLuvColor(hue: dot.hue, saturation: 18 + 82 * dot.chroma, lightness: 68))
  }

  /// Grain layer opacity for `grain`.
  public var grainOpacity: Double { grain * 0.5 }

  // MARK: Picker geometry

  /// The dot at `point` in a picker of `size` (y down): hue by angle round the center (0° to the right, counting
  /// anticlockwise as on a color wheel), chroma by distance (the circle that fits, less a margin, is full chroma).
  public static func dot(at point: CGPoint, in size: CGSize) -> Dot {
    let center = CGPoint(x: size.width / 2, y: size.height / 2)
    let dx = Double(point.x - center.x), dy = Double(center.y - point.y)
    let radius = Double(pickerRadius(in: size))
    let hue = atan2(dy, dx) * 180 / .pi
    let distance = (dx * dx + dy * dy).squareRoot()
    return Dot(hue: hue, chroma: radius > 0 ? distance / radius : 0)
  }

  /// Where `dot` sits in a picker of `size`.
  public static func point(of dot: Dot, in size: CGSize) -> CGPoint {
    let radius = Double(pickerRadius(in: size)) * dot.chroma
    let angle = dot.hue * .pi / 180
    return CGPoint(x: size.width / 2 + CGFloat(cos(angle) * radius), y: size.height / 2 - CGFloat(sin(angle) * radius))
  }

  /// The full-chroma radius: the inscribed circle less room for a dot.
  public static func pickerRadius(in size: CGSize) -> CGFloat {
    max(1, min(size.width, size.height) / 2 - 22)
  }

  /// A new dot to add, as colorful as the main dot: 60° on from a lone dot (a neighbor, not a clash), else in the middle
  /// of the widest gap round the hue circle, so it never lands on another dot (the real app's first run put Dusk's third
  /// dot almost on its main one).
  public func nextDot() -> Dot {
    let chroma = max(0.4, main.chroma)
    guard dots.count > 1 else { return Dot(hue: main.hue + 60, chroma: chroma) }
    let hues = dots.map(\.hue).sorted()
    var best = (gap: -1.0, middle: 0.0)
    for (index, hue) in hues.enumerated() {
      let next = index + 1 < hues.count ? hues[index + 1] : hues[0] + 360
      let gap = next - hue
      if gap > best.gap { best = (gap, hue + gap / 2) }
    }
    return Dot(hue: best.middle, chroma: chroma)
  }

  // MARK: Helpers

  static func wrapHue(_ hue: Double) -> Double {
    let h = hue.truncatingRemainder(dividingBy: 360)
    return h < 0 ? h + 360 : h
  }

  private static func clampDots(_ dots: [Dot]) -> [Dot] {
    let kept = Array(dots.prefix(maxDots))
    return kept.isEmpty ? [Dot(hue: 40, chroma: 0.8)] : kept
  }

  /// `count` dots along the path through `dots`, each leg the short way round the hue circle.
  static func samples(_ dots: [Dot], count: Int) -> [Dot] {
    guard dots.count > 1, count > 1 else { return Array(repeating: dots[0], count: max(1, count)) }
    let legs = dots.count - 1
    return (0..<count).map { index in
      let t = Double(index) / Double(count - 1) * Double(legs)
      let leg = min(legs - 1, Int(t))
      let f = t - Double(leg)
      let a = dots[leg], b = dots[leg + 1]
      var delta = b.hue - a.hue
      if delta > 180 { delta -= 360 }
      if delta < -180 { delta += 360 }
      return Dot(hue: a.hue + delta * f, chroma: a.chroma + (b.chroma - a.chroma) * f)
    }
  }
}

// MARK: - Presets

extension CustomTheme {
  /// A named starting point (the picker's swatches).
  public struct Preset: Hashable, Sendable, Identifiable {
    public var name: String
    public var theme: CustomTheme
    public var id: String { name }
  }

  /// One color each, round the hue circle.
  public static let colorPresets: [Preset] = [
    Preset(name: "Blush", theme: CustomTheme(dots: [Dot(hue: 0, chroma: 0.6)])),
    Preset(name: "Mandarin", theme: CustomTheme(dots: [Dot(hue: 40, chroma: 0.8)])),
    Preset(name: "Butter", theme: CustomTheme(dots: [Dot(hue: 72, chroma: 0.7)])),
    Preset(name: "Sage", theme: CustomTheme(dots: [Dot(hue: 128, chroma: 0.5)])),
    Preset(name: "Lagoon", theme: CustomTheme(dots: [Dot(hue: 195, chroma: 0.6)])),
    Preset(name: "Sky", theme: CustomTheme(dots: [Dot(hue: 240, chroma: 0.6)])),
    Preset(name: "Lilac", theme: CustomTheme(dots: [Dot(hue: 285, chroma: 0.5)])),
  ]

  /// Two or three colors each, at least 60° apart round the hue circle so the gradient shows.
  public static let gradientPresets: [Preset] = [
    Preset(name: "Sunrise", theme: CustomTheme(dots: [Dot(hue: 45, chroma: 0.85), Dot(hue: 345, chroma: 0.7)])),
    Preset(name: "Peach sky", theme: CustomTheme(dots: [Dot(hue: 30, chroma: 0.65), Dot(hue: 235, chroma: 0.6)])),
    Preset(name: "Meadow", theme: CustomTheme(dots: [Dot(hue: 70, chroma: 0.65), Dot(hue: 140, chroma: 0.55)])),
    Preset(name: "Tide", theme: CustomTheme(dots: [Dot(hue: 230, chroma: 0.6), Dot(hue: 165, chroma: 0.55)])),
    Preset(name: "Dusk", theme: CustomTheme(dots: [Dot(hue: 265, chroma: 0.6), Dot(hue: 340, chroma: 0.55)])),
    Preset(name: "Aurora", theme: CustomTheme(dots: [Dot(hue: 160, chroma: 0.55), Dot(hue: 235, chroma: 0.6), Dot(hue: 295, chroma: 0.55)])),
    Preset(name: "Orchard", theme: CustomTheme(dots: [Dot(hue: 12, chroma: 0.65), Dot(hue: 70, chroma: 0.7), Dot(hue: 130, chroma: 0.5)])),
  ]

  /// Quiet ones: near-grays, warm and cool.
  public static let quietPresets: [Preset] = [
    Preset(name: "Paper", theme: CustomTheme(dots: [Dot(hue: 70, chroma: 0.12)])),
    Preset(name: "Stone", theme: CustomTheme(dots: [Dot(hue: 60, chroma: 0.15), Dot(hue: 230, chroma: 0.15)])),
    Preset(name: "Mist", theme: CustomTheme(dots: [Dot(hue: 280, chroma: 0.3), Dot(hue: 220, chroma: 0.25)])),
    Preset(name: "Clay", theme: CustomTheme(dots: [Dot(hue: 25, chroma: 0.35)])),
  ]

  /// The picker's pages of swatches, 7 at most each.
  public static let presetPages: [[Preset]] = [colorPresets, gradientPresets, quietPresets]

  /// The page `theme` shows first: the one with its preset, else the gradients for a gradient, else the colors.
  public static func presetPage(for theme: CustomTheme) -> Int {
    presetPages.firstIndex { $0.contains { theme.uses($0) } } ?? (theme.isGradient ? 1 : 0)
  }

  /// This theme with `preset`'s colors (the dots), keeping its own intensity, grain and appearance.
  public func taking(_ preset: Preset) -> CustomTheme {
    var theme = self
    theme.dots = preset.theme.dots
    return theme
  }

  /// Whether this theme's colors are `preset`'s.
  public func uses(_ preset: Preset) -> Bool { dots == preset.theme.dots }
}

// MARK: - JSON

extension CustomTheme {
  /// The theme as JSON with sorted keys (stable, so a synced record only changes when the theme does).
  public var json: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
  }
}

extension CustomTheme {
  /// The theme in words, for a card that changes it (`HelpSettingChange.word(_:key:)`): its colors by name, main
  /// first ("Blue and pink"), how strong, and its look ("Blue and pink, 55% strong, follows the Mac").
  public var summary: String {
    let colors = colorNames
    let look: String
    switch appearance {
    case .auto: look = "follows the Mac"
    case .light: look = "always light"
    case .dark: look = "always dark"
    }
    return "\(colors), \(Int((intensity * 100).rounded()))% strong, \(look)"
  }

  /// Its colors by name: a swatch's own name when they're one of the picker's ("Lilac"), else by hue, main first
  /// ("Blue and pink").
  public var colorNames: String {
    if let preset = Self.presetPages.joined().first(where: { uses($0) }) { return preset.name }
    var names: [String] = []
    for dot in dots {
      let name = Self.colorName(dot)
      if !names.contains(name) { names.append(name) }
    }
    let words = names.enumerated().map { $0.offset == 0 ? $0.element : $0.element.lowercased() }
    return words.count > 1 ? words.dropLast().joined(separator: ", ") + " and " + words[words.count - 1] : words.first ?? "Gray"
  }

  /// A dot's color by name: its HSLuv hue's (red near 12°, orange 40°, yellow 85°, green 128°, blue 255°…), or gray when
  /// it has almost no color.
  static func colorName(_ dot: Dot) -> String {
    guard dot.chroma >= 0.12 else { return "Gray" }
    let bands: [(below: Double, name: String)] = [(25, "Red"), (60, "Orange"), (100, "Yellow"), (150, "Green"), (210, "Teal"),
                                                  (265, "Blue"), (300, "Purple"), (345, "Pink"), (361, "Red")]
    return bands.first { dot.hue < $0.below }?.name ?? "Red"
  }
}
