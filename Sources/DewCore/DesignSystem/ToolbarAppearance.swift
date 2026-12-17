import Foundation

/// A measurement of the rendered page's top edge, the strip the toolbar band meets (unified top bar): the engine's top-color
/// capture split into columns across the page's width. Raw numbers only; `toolbarAppearance()` decides what the band can
/// show. The Magic palette keeps using the engine's dominant top color (`BrowserState.pageTopColor`).
public struct PageTopEdge: Equatable, Sendable {
  public struct Column: Equatable, Sendable {
    /// Mean color of the column's pixels (sRGB).
    public var mean: RGBA
    /// Means of the strip's first and last pixel rows in the column: a line along the page's top shows as a difference.
    public var top: RGBA
    public var bottom: RGBA
    /// RMS distance of the column's pixels from `mean`, on the channel that varies most (0...1).
    public var deviation: Double
    /// Share of the column's pixels within 8/255 of `mean` on every channel.
    public var withinTolerance: Double

    public init(mean: RGBA, top: RGBA? = nil, bottom: RGBA? = nil, deviation: Double = 0, withinTolerance: Double = 1) {
      self.mean = mean
      self.top = top ?? mean
      self.bottom = bottom ?? mean
      self.deviation = deviation
      self.withinTolerance = withinTolerance
    }
  }

  /// Left to right, equal widths, covering `start...end` of the page's width.
  public var columns: [Column]
  /// Mean colors of the first and last few pixel columns: the edge's real ends (the columns' means sit at their centers).
  public var leading: RGBA
  public var trailing: RGBA
  /// The measured part of the page's width (0...1). A classic scrollbar's gutter is left out; the band carries the
  /// nearest measured color over it (a gradient's stops then start or end inside 0...1).
  public var start: Double
  public var end: Double

  public init(columns: [Column], leading: RGBA? = nil, trailing: RGBA? = nil, start: Double = 0, end: Double = 1) {
    self.columns = columns
    self.leading = leading ?? columns.first?.mean ?? RGBA(r: 1, g: 1, b: 1)
    self.trailing = trailing ?? columns.last?.mean ?? RGBA(r: 1, g: 1, b: 1)
    self.start = start
    self.end = end
  }

  /// Limits for an edge the band can continue, so the top bar blends with gradient page tops. They accept smooth ramps
  /// such as Slack's header and reject
  /// text, logos, photos, hard two-color splits and lines along the top, which keep the existing fallback.
  enum Limits {
    /// A column's own variation (sRGB, 0...1): noise and dither pass, detail doesn't.
    static let columnDeviation = 3.0 / 255
    static let columnWithinTolerance = 0.95
    /// First pixel row against last, per channel.
    static let topToBottom = 3.0 / 255
    /// Neighboring columns (CIE76 ΔE): a ramp changes gradually; an edge between two colors doesn't.
    static let neighborDifference = 8.0
    /// A column against the midpoint of its neighbors (ΔE): no kinks.
    static let curvature = 3.0
    /// Stops the band may draw, and how far (ΔE) their interpolation may stray from any measured point.
    static let maxStops = 8
    static let reconstruction = 2.0
    /// The engine's measurements are single-precision: a value exactly on a limit must pass.
    static let slack = 1e-6
  }

  /// What the band shows for this edge: one color when the edge is flat (its exact mean, rather than the engine's
  /// quantised dominant color), a gradient when it is a smooth ramp whose every point takes the same control appearance,
  /// else nil (the caller falls back to the dominant color, the theme color and the background).
  public func toolbarAppearance() -> ToolbarAppearance? {
    guard columns.count >= 2, start < end else { return nil }
    for c in columns {
      guard c.deviation <= Limits.columnDeviation + Limits.slack, c.withinTolerance >= Limits.columnWithinTolerance - Limits.slack,
            c.top.maxChannelDistance(to: c.bottom) <= Limits.topToBottom + Limits.slack else { return nil }
    }
    let width = end - start
    var points: [(x: Double, color: RGBA)] = [(start, leading)]
    for (i, c) in columns.enumerated() {
      points.append((start + width * (Double(i) + 0.5) / Double(columns.count), c.mean))
    }
    points.append((end, trailing))
    let labs = points.map(\.color.lab)
    for i in 1..<labs.count where ColorMath.deltaE(labs[i - 1], labs[i]) > Limits.neighborDifference { return nil }
    for i in 1..<(points.count - 1) {
      let mid = points[i - 1].color.mixed(with: points[i + 1].color, fraction: 0.5)
      if ColorMath.deltaE(labs[i], mid.lab) > Limits.curvature { return nil }
    }

    // Flat: every pair of measured points (columns and ends) within the reconstruction limit.
    let mean = RGBA.mean(columns.map(\.mean))
    if Self.maxPairwiseDifference(labs) <= Limits.reconstruction {
      return .solid(mean)
    }
    // One appearance for the controls across the whole row: a ramp from light to dark would leave them unreadable at one
    // end. Per-control appearances are a possible follow-up. The appearance follows lightness (HSLuv's L is CIELAB's L*),
    // so the darkest and lightest points decide for all of them.
    let light = mean.prefersLightScheme
    guard let darkest = labs.indices.min(by: { labs[$0].l < labs[$1].l }),
          let lightest = labs.indices.max(by: { labs[$0].l < labs[$1].l }),
          points[darkest].color.prefersLightScheme == light, points[lightest].color.prefersLightScheme == light else { return nil }
    // Over a scrollbar's gutter (outside `start...end`) a gradient carries its end colors on.
    guard let stops = Self.simplified(points, labs: labs, tolerance: Limits.reconstruction, maxStops: Limits.maxStops) else {
      return nil
    }
    return .gradient(stops)
  }

  static func maxPairwiseDifference(_ labs: [ColorMath.Lab]) -> Double {
    var worst = 0.0
    for i in labs.indices {
      for j in labs.indices where j > i { worst = max(worst, ColorMath.deltaE(labs[i], labs[j])) }
    }
    return worst
  }

  /// The fewest stops (Douglas–Peucker) whose linear interpolation stays within `tolerance` (ΔE) of every point, or nil
  /// when that takes more than `maxStops`.
  static func simplified(_ points: [(x: Double, color: RGBA)], labs: [ColorMath.Lab], tolerance: Double,
                         maxStops: Int) -> [ToolbarAppearance.Stop]? {
    var keep = Array(repeating: false, count: points.count)
    keep[0] = true
    keep[points.count - 1] = true
    var segments = [(0, points.count - 1)]
    while let (a, b) = segments.popLast() {
      guard b - a > 1 else { continue }
      var worst = 0.0, worstIndex = -1
      for i in (a + 1)..<b {
        let t = (points[i].x - points[a].x) / max(1e-9, points[b].x - points[a].x)
        let error = ColorMath.deltaE(labs[i], points[a].color.mixed(with: points[b].color, fraction: t).lab)
        if error > worst { worst = error; worstIndex = i }
      }
      if worst > tolerance {
        keep[worstIndex] = true
        if keep.lazy.filter({ $0 }).count > maxStops { return nil }
        segments.append((a, worstIndex))
        segments.append((worstIndex, b))
      }
    }
    return points.indices.filter { keep[$0] }.map { ToolbarAppearance.Stop(location: points[$0].x, color: points[$0].color) }
  }
}

/// The look of a page card's toolbar band (unified top bar): one color, or a left-to-right gradient that continues the
/// page's top edge. Draw gradients in sRGB, interpolating the encoded components like CSS gradients.
public enum ToolbarAppearance: Equatable, Sendable {
  case solid(RGBA)
  case gradient([Stop])

  public struct Stop: Equatable, Sendable {
    /// 0...1 across the band, left to right.
    public var location: Double
    public var color: RGBA
    public init(location: Double, color: RGBA) {
      self.location = location
      self.color = color
    }
  }

  /// The band's controls take light UI (dark symbols). A gradient is only accepted when every stop agrees.
  public var prefersLightScheme: Bool {
    switch self {
    case .solid(let c): c.prefersLightScheme
    case .gradient(let stops): stops.first?.color.prefersLightScheme ?? true
    }
  }

  /// The color at `location` (0...1): the solid color, or the gradient's interpolation.
  public func color(at location: Double) -> RGBA {
    switch self {
    case .solid(let c):
      return c
    case .gradient(let stops):
      guard let first = stops.first, let last = stops.last else { return RGBA(r: 1, g: 1, b: 1) }
      if location <= first.location { return first.color }
      for (a, b) in zip(stops, stops.dropFirst()) where location <= b.location {
        return a.color.mixed(with: b.color, fraction: (location - a.location) / max(1e-9, b.location - a.location))
      }
      return last.color
    }
  }
}

extension PageColors {
  /// The band's look: the measured top edge when it is flat or a smooth ramp, else `toolbarColor` (dominant top color ??
  /// theme color ?? background).
  public func toolbarAppearance(edge: PageTopEdge?) -> ToolbarAppearance? {
    if let appearance = edge?.toolbarAppearance() { return appearance }
    return toolbarColor.map { .solid($0) }
  }
}

// MARK: - Color difference

extension ColorMath {
  /// CIELAB (D65).
  public struct Lab: Equatable, Sendable {
    public var l: Double, a: Double, b: Double
  }

  /// CIE76 color difference.
  public static func deltaE(_ x: Lab, _ y: Lab) -> Double {
    let dl = x.l - y.l, da = x.a - y.a, db = x.b - y.b
    return (dl * dl + da * da + db * db).squareRoot()
  }
}

extension RGBA {
  /// CIELAB (D65) of the sRGB color (alpha ignored).
  public var lab: ColorMath.Lab {
    func linear(_ c: Double) -> Double {
      let c = Swift.min(1, Swift.max(0, c))
      return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    let lr = linear(r), lg = linear(g), lb = linear(b)
    let x = (0.4124564 * lr + 0.3575761 * lg + 0.1804375 * lb) / 0.95047
    let y = 0.2126729 * lr + 0.7151522 * lg + 0.0721750 * lb
    let z = (0.0193339 * lr + 0.1191920 * lg + 0.9503041 * lb) / 1.08883
    func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
    let fx = f(x), fy = f(y), fz = f(z)
    return ColorMath.Lab(l: 116 * fy - 16, a: 500 * (fx - fy), b: 200 * (fy - fz))
  }

  /// Linear interpolation of the encoded sRGB components (how CSS gradients and the band's gradient mix).
  public func mixed(with other: RGBA, fraction t: Double) -> RGBA {
    RGBA(r: r + (other.r - r) * t, g: g + (other.g - g) * t, b: b + (other.b - b) * t, a: a + (other.a - a) * t)
  }

  /// The largest per-channel difference (0...1).
  func maxChannelDistance(to other: RGBA) -> Double {
    Swift.max(abs(r - other.r), abs(g - other.g), abs(b - other.b))
  }

  /// Component-wise mean (opaque white for none).
  static func mean(_ colors: [RGBA]) -> RGBA {
    guard !colors.isEmpty else { return RGBA(r: 1, g: 1, b: 1) }
    let n = Double(colors.count)
    return RGBA(r: colors.reduce(0) { $0 + $1.r } / n, g: colors.reduce(0) { $0 + $1.g } / n,
                b: colors.reduce(0) { $0 + $1.b } / n, a: colors.reduce(0) { $0 + $1.a } / n)
  }
}
