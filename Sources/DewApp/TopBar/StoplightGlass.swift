import AppKit

/// A stoplight's picture: the glass light macOS 27 draws for its own window buttons, in the light's color. Measured from
/// macOS's own buttons, drawn at 2x:
/// - Light windows: the color, a little milky, lets what's under it through more toward its bottom (99 % opaque at the
///   top, 80 % two thirds down); a darker line round its left and right sides, the color deepened; and a soft shadow of
///   the color falling under it.
/// - Dark windows: the color, opaque, deepest a third of the way down and lighter above and below that; a light line round
///   its top and bottom, the color made brighter.
/// - Both: a soft glow low in the middle, as light through a bead of glass.
/// - In a window that isn't key, the same glass with no color: a pale gray, 30 to 40 % opaque, with the darker sides
///   (light), or white at 16 to 20 % with the light top and bottom (dark).
/// The picture is the light plus `margin` round it, for the shadow. Drawn once for each color, appearance, size and scale.
// Design exception C1 (X18): the stoplights are glass, as macOS 27 draws its own window buttons, so the fade down the face,
// the glow, the rim and the shadow are gradients (2026-12-07).
@MainActor
enum StoplightGlass {
  /// Room round the light, each side, for its shadow (macOS's own picture has the same).
  static let margin: CGFloat = 4

  private static let space = CGColorSpace(name: CGColorSpace.displayP3)!
  private static var cache: [String: CGImage] = [:]

  /// The light `diameter` points across, `color` (resolved for the window's appearance; nil in a window that isn't key),
  /// in a light or dark window, at `scale` pixels a point.
  static func image(color: CGColor?, diameter: CGFloat, dark: Bool, scale: CGFloat) -> CGImage? {
    let rgb = color.flatMap(components)
    let key = [rgb.map { $0.map { String(format: "%.4f", $0) }.joined(separator: ",") } ?? "none",
               dark ? "dark" : "light", "\(diameter)", "\(scale)"].joined(separator: "|")
    if let image = cache[key] { return image }
    guard let image = draw(rgb: rgb, diameter: diameter, dark: dark, scale: scale) else { return nil }
    cache[key] = image
    return image
  }

  /// The color's red, green and blue in Display P3, each held to 0...1.
  private static func components(_ color: CGColor) -> [CGFloat]? {
    guard let p3 = color.converted(to: space, intent: .defaultIntent, options: nil), let c = p3.components, c.count >= 3 else {
      return nil
    }
    return c.prefix(3).map { min(max($0, 0), 1) }
  }

  private static func color(_ rgb: [CGFloat], _ alpha: CGFloat) -> CGColor {
    CGColor(colorSpace: space, components: rgb.map { min(max($0, 0), 1) } + [alpha])!
  }

  /// `rgb` toward white by `amount` (0 leaves it, 1 is white).
  private static func lift(_ rgb: [CGFloat], _ amount: CGFloat) -> [CGFloat] { rgb.map { $0 + (1 - $0) * amount } }
  /// `rgb` deepened: each channel raised to `power`, so a strong color darkens and keeps its hue.
  private static func deepen(_ rgb: [CGFloat], _ power: CGFloat) -> [CGFloat] { rgb.map { pow($0, power) } }
  /// `rgb` at full strength: its brightest channel kept, the others pulled down, so the hue's own color is what's left.
  private static func saturate(_ rgb: [CGFloat]) -> [CGFloat] {
    let top = max(rgb.max() ?? 1, 0.001)
    return rgb.map { top * pow($0 / top, 2) }
  }
  private static func gray(_ level: CGFloat) -> [CGFloat] { [level, level, level] }

  /// Stops from the top of the light (0) to its bottom (1).
  private typealias Stops = [(at: CGFloat, rgb: [CGFloat], alpha: CGFloat)]

  private struct Recipe {
    var face: Stops
    /// The line just inside the edge: its inner half and its outer half.
    var rimInner: (rgb: [CGFloat], alpha: CGFloat)
    var rimOuter: (rgb: [CGFloat], alpha: CGFloat)
    /// The rim shows on the left and right sides (light windows), or the top and bottom (dark).
    var rimOnSides: Bool
    var shadow: (rgb: [CGFloat], alpha: CGFloat)?
    /// A soft white glow low in the middle, as light through a bead of glass: how far down its center is (0 top, 1
    /// bottom) and how strong it is there.
    var glow: (at: CGFloat, strength: CGFloat)?
  }

  private static func recipe(rgb: [CGFloat]?, dark: Bool) -> Recipe {
    switch (rgb, dark) {
    case let (rgb?, false):
      // The color a little milky, as glass; more of what's under it shows toward the bottom.
      let face = lift(rgb, 0.18).map { $0 * 0.95 }
      return Recipe(face: [(0, face, 0.99), (0.32, face, 0.98), (0.52, face, 0.89), (0.8, face, 0.80), (1, face, 0.84)],
                    rimInner: (deepen(face, 1.15).map { $0 * 0.94 }, 0.97), rimOuter: (deepen(face, 3.3).map { $0 * 0.85 }, 0.96),
                    rimOnSides: true, shadow: (saturate(face), 0.14), glow: (0.78, 0.08))
    case let (rgb?, true):
      // The rim is the color made brighter, not only white over it: a yellow's stays yellow.
      return Recipe(face: [(0, lift(rgb, 0.12), 1), (0.1, lift(rgb, 0.11), 1), (0.33, rgb, 1), (0.52, lift(rgb, 0.03), 1),
                           (0.72, lift(rgb, 0.05), 1), (1, lift(rgb, 0.05), 1)],
                    rimInner: (rgb.map { $0 * 0.7 + 0.36 }, 1), rimOuter: (rgb.map { $0 * 0.69 + 0.46 }, 1), rimOnSides: false, shadow: nil,
                    glow: (0.74, 0.13))
    case (nil, false):
      let face: [CGFloat] = [0.847, 0.847, 0.890]
      return Recipe(face: [(0, face, 0.36), (0.3, face, 0.40), (0.5, face, 0.37), (0.62, face, 0.33), (0.75, face, 0.30),
                           (1, face, 0.31)],
                    rimInner: (gray(0.41), 0.18), rimOuter: (gray(0.38), 0.48), rimOnSides: true, shadow: nil, glow: nil)
    case (nil, true):
      let face = gray(0.92)
      return Recipe(face: [(0, face, 0.20), (0.4, face, 0.20), (0.55, face, 0.18), (0.75, face, 0.16), (1, face, 0.16)],
                    rimInner: (gray(0.75), 0.41), rimOuter: (gray(0.72), 0.94), rimOnSides: false, shadow: nil, glow: nil)
    }
  }

  private static func gradient(_ stops: [(at: CGFloat, color: CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map(\.color) as CFArray, locations: stops.map(\.at))!
  }

  private static func draw(rgb: [CGFloat]?, diameter: CGFloat, dark: Bool, scale: CGFloat) -> CGImage? {
    let side = diameter + 2 * margin
    let pixels = Int((side * scale).rounded())
    guard pixels > 0, let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    // Points, y down.
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: 0, y: side)
    ctx.scaleBy(x: 1, y: -1)
    let recipe = recipe(rgb: rgb, dark: dark)
    let light = CGRect(x: margin, y: margin, width: diameter, height: diameter)
    let circle = CGPath(ellipseIn: light, transform: nil)
    let radius = diameter / 2
    let center = CGPoint(x: light.midX, y: light.midY)

    // The shadow: the light's shape cast down a little and blurred, kept outside the light (the face lets what's under
    // it through). A shadow's offset and blur are in pixels, up, whatever the drawing's scale and flip.
    if let shadow = recipe.shadow {
      ctx.saveGState()
      ctx.addRect(CGRect(x: 0, y: 0, width: side, height: side))
      ctx.addPath(circle)
      ctx.clip(using: .evenOdd)
      ctx.setShadow(offset: CGSize(width: 0, height: -1 * scale), blur: 2.5 * scale, color: color(shadow.rgb, shadow.alpha))
      ctx.addPath(circle)
      ctx.setFillColor(color(shadow.rgb, 1))
      ctx.fillPath()
      ctx.restoreGState()
    }

    ctx.saveGState()
    ctx.addPath(circle)
    ctx.clip()
    // The face, top to bottom.
    ctx.drawLinearGradient(gradient(recipe.face.map { ($0.at, color($0.rgb, $0.alpha)) }),
                           start: CGPoint(x: center.x, y: light.minY), end: CGPoint(x: center.x, y: light.maxY),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    // The glow: wider than tall (0.45 of the light across each way, 0.3 up and down), flat in its middle.
    if let glow = recipe.glow {
      ctx.saveGState()
      ctx.translateBy(x: center.x, y: light.minY + glow.at * diameter)
      ctx.scaleBy(x: 1, y: 0.3 / 0.45)
      let white = [CGFloat](repeating: 1, count: 3)
      ctx.drawRadialGradient(gradient([(0, color(white, glow.strength)), (0.5, color(white, glow.strength * 0.8)), (1, color(white, 0))]),
                             startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 0.45 * diameter, options: [])
      ctx.restoreGState()
    }
    // The rim: a line 1 pt in from the edge (its inner and outer halves), faded out away from the sides it shows on.
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    let inner = recipe.rimInner, outer = recipe.rimOuter
    ctx.drawRadialGradient(gradient([(0, color(inner.rgb, 0)), (0.2, color(inner.rgb, inner.alpha)), (0.5, color(inner.rgb, inner.alpha)),
                                     (0.5, color(outer.rgb, outer.alpha)), (1, color(outer.rgb, outer.alpha))]),
                           startCenter: center, startRadius: radius - 1, endCenter: center, endRadius: radius,
                           options: [.drawsAfterEndLocation])
    ctx.setBlendMode(.destinationIn)
    let shown = CGColor(gray: 0, alpha: 1), hidden = CGColor(gray: 0, alpha: 0)
    let fade = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2), colors: [shown, shown, hidden, hidden, shown, shown] as CFArray,
                          locations: [0, 0.08, 0.28, 0.72, 0.92, 1])!
    let (from, to) = recipe.rimOnSides
      ? (CGPoint(x: light.minX, y: center.y), CGPoint(x: light.maxX, y: center.y))
      : (CGPoint(x: center.x, y: light.minY), CGPoint(x: center.x, y: light.maxY))
    ctx.drawLinearGradient(fade, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.endTransparencyLayer()
    ctx.restoreGState()
    return ctx.makeImage()
  }
}
