import Foundation

/// When a page card's toolbar band crossfades to a new look (`ToolbarBandFillView.show`). The band follows the page's
/// sampled top color, and a busy page is sampled again every 1-8 s, mostly to a color that looks the same: each of those
/// replayed the 0.2 s crossfade (a new layer, an animation and its commits) for a change nobody can see. Now only a change
/// past a just-noticeable distance fades; a smaller one takes the new color at once, and one under a single 8-bit step is
/// left as drawn. Any change anyone can see fades exactly as before.
public enum ToolbarBandFade {
  /// CIE76 ΔE past which a change fades. The band's own measurement already treats this as no visible difference: an
  /// edge whose points are all within it is drawn as one flat color, and a gradient may stray this far from any measured
  /// point (`PageTopEdge.Limits.reconstruction`). Under the commonly quoted CIE76 just-noticeable difference (≈2.3).
  public static let fadeDistance = PageTopEdge.Limits.reconstruction
  /// CIE76 ΔE under which the band isn't redrawn at all: less than one 8-bit step of any gray (≈0.27 at black, ≈0.35 at
  /// white), i.e. jitter in the measured column means, not a color the page changed to.
  public static let skipDistance = 0.25
  /// The points across the band its gradient is drawn from (`ToolbarBandFillView.configure`), and so where two looks are
  /// compared, with every stop of either (`locations(_:_:)`). Not fewer: CIELAB distance between two straight sRGB ramps can
  /// peak between their ends (two dark ramps 1.92 apart at 9 points are 2.43 apart at 30/32).
  public static let samplePoints = 33

  public enum Step: Hashable, Sendable {
    /// Left as drawn.
    case skip
    /// The new color at once, on the layer already shown (no new layer, no animation).
    case snap
    /// The new look fades in over the old one (0.2 s), as before.
    case fade
  }

  /// What a change of `distance` (ΔE76, `distance(_:_:)`) does. `everySample`: the kill switch, every change fades.
  public static func step(distance: Double, everySample: Bool = false) -> Step {
    if everySample || distance > fadeDistance { return .fade }
    return distance < skipDistance ? .skip : .snap
  }

  /// The band's colors at `samplePoints` points across it, left to right.
  public static func samples(_ appearance: ToolbarAppearance) -> [RGBA] {
    (0..<samplePoints).map { appearance.color(at: Double($0) / Double(samplePoints - 1)) }
  }

  /// Where two bands are compared, left to right: the `samplePoints` points the band is drawn from, and every stop of either
  /// (a stop sits at a measured column's center, which needn't be one of those points: with 64 columns it never is).
  public static func locations(_ a: ToolbarAppearance, _ b: ToolbarAppearance) -> [Double] {
    var at = Set((0..<samplePoints).map { Double($0) / Double(samplePoints - 1) })
    for appearance in [a, b] {
      if case .gradient(let stops) = appearance { at.formUnion(stops.map { min(1, max(0, $0.location)) }) }
    }
    return at.sorted()
  }

  /// The largest CIE76 ΔE between two bands' looks (`locations(_:_:)`); infinite when either has a color that isn't opaque.
  public static func distance(_ a: ToolbarAppearance, _ b: ToolbarAppearance) -> Double {
    let at = locations(a, b)
    return distance(at.map(a.color(at:)), at.map(b.color(at:)))
  }

  /// The largest CIE76 ΔE between two bands' colors at the same points (one color stands for a flat band, all across
  /// it). Infinite when either has none, or a color that isn't opaque: such a change is never taken for a small one.
  public static func distance(_ a: [RGBA], _ b: [RGBA]) -> Double {
    guard !a.isEmpty, !b.isEmpty, (a + b).allSatisfy({ $0.a >= 1 - 1e-6 }) else { return .infinity }
    let count = max(a.count, b.count)
    guard a.count == count || a.count == 1, b.count == count || b.count == 1 else { return .infinity }
    var worst = 0.0
    for i in 0..<count {
      let x = a[a.count == 1 ? 0 : i], y = b[b.count == 1 ? 0 : i]
      worst = max(worst, ColorMath.deltaE(x.lab, y.lab))
    }
    return worst
  }
}
