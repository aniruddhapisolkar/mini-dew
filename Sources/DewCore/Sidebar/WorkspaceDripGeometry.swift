import CoreGraphics
import Foundation

/// The workspace row's opening as one liquid shape, a merge of three references,
/// sampled at any time `t` (seconds) so a display link can draw it frame by frame (`WorkspaceRowView`):
///
/// 1. **Pour** (Gopu Das's "Pour-Out"): a drop of the row's material swells out of the bottom of the title icon's
///    circle, joined to it by a thick liquid neck.
/// 2. **Drip** (Rohan Kulkarni's tab bar): it sinks; the neck thins to a thread and snaps; the drop falls the rest of
///    the way and lands on the row's middle line with a small, damped bounce (squash, rebound, settle).
/// 3. **Spread** (Ronas IT's liquid tab bar): the landed dot stretches left and right at the same time into the row,
///    a touch past its edges and back, its corners easing from the dot's round to the page rows' 10 pt.
///
/// The neck is a metaball bridge (Hiroyuki Sato's construction, as on varun.ca/metaballs): curves tangent to both circles
/// whose waist narrows with distance and breaks past `breakFactor`. Everything is geometry, no blur: crisp at any scale.
/// Coordinates are y-down (the row view's).
public struct WorkspaceDripGeometry: Sendable {
  /// The title icon's circle (its lifted bubble): the drop leaves from it.
  public var source: CGPoint
  public var sourceRadius: CGFloat
  /// The row's final rectangle.
  public var row: CGRect
  public var rowCornerRadius: CGFloat

  public init(source: CGPoint, sourceRadius: CGFloat, row: CGRect, rowCornerRadius: CGFloat) {
    self.source = source
    self.sourceRadius = sourceRadius
    self.row = row
    self.rowCornerRadius = rowCornerRadius
  }

  // MARK: Timeline (s)

  public static let pourEnd: Double = 0.12
  public static let dripEnd: Double = 0.27
  public static let land: Double = 0.34
  /// The spread starts once the bounce has settled, so the round drop and the row's shape agree there (an ellipse
  /// turning into a capsule mid-squash jumps).
  public static let bounceEnd: Double = 0.45
  public static let spreadStart: Double = 0.45
  public static let spreadEnd: Double = 0.67
  /// The tiles fade in; then the moving shape hands over to the row's still background (its light comes with it).
  public static let contentIn: ClosedRange<Double> = 0.57...0.67
  public static let lightIn: ClosedRange<Double> = 0.67...0.73
  public static let duration: Double = 0.73

  /// The drop's radius once out (a little smaller than the bubble it leaves).
  public static let dropRadius: CGFloat = 9
  /// The neck breaks when the centers are farther apart than the source's radius plus this many drop radii.
  public static let breakFactor: CGFloat = 2.2
  /// Over its last points before it breaks, the neck thins to nothing (a finite neck vanishing jumps).
  public static let taperDistance: CGFloat = 6

  /// Where the drop lands: under the icon, kept a drop's width inside the row.
  public var landX: CGFloat { min(max(source.x, row.minX + Self.dropRadius + 4), row.maxX - Self.dropRadius - 4) }

  /// The region outside `shape` as a non-zero fill covers it, within `bounds` grown by 200 pt: where the moving row's
  /// shadow may show (`WorkspaceRowView`, our glass: never under its translucent fill). A boolean subtract: the drop and
  /// its neck overlap on purpose, and an even-odd `bounds + shape` counted their overlap as outside.
  public static func outside(of shape: CGPath, in bounds: CGRect) -> CGPath {
    CGPath(rect: bounds.insetBy(dx: -200, dy: -200), transform: nil).subtracting(shape, using: .winding)
  }

  // MARK: Sampling

  public struct Frame {
    public var path: CGPath
    /// The row's tiles, 0…1.
    public var contentAlpha: CGFloat
    /// The edge light, 0…1.
    public var lightAlpha: CGFloat
    public var isFinished: Bool
  }

  public func frame(at t: Double) -> Frame {
    let contentAlpha = CGFloat(Self.progress(t, Self.contentIn))
    let lightAlpha = CGFloat(Self.progress(t, Self.lightIn))
    if t >= Self.spreadStart {
      return Frame(path: spreadPath(at: t), contentAlpha: contentAlpha, lightAlpha: lightAlpha, isFinished: t >= Self.duration)
    }
    let (center, radius, squash) = drop(at: t)
    let path = CGMutablePath()
    let rx = radius * (1 + squash), ry = radius * (1 - squash)
    Self.addEllipse(to: path, center: center, rx: rx, ry: ry)
    if let bridge = Self.bridge(c1: source, r1: sourceRadius, c2: center, r2: radius, breakFactor: Self.breakFactor,
                                taper: Self.taperDistance) {
      path.addPath(bridge)
    }
    return Frame(path: path, contentAlpha: contentAlpha, lightAlpha: lightAlpha, isFinished: false)
  }

  /// The final shape: the row.
  public var restingPath: CGPath { Self.roundedRect(row, radius: rowCornerRadius) }

  /// The drop's center, radius and squash (+ wider and flatter) at `t`, before the spread.
  func drop(at t: Double) -> (CGPoint, CGFloat, CGFloat) {
    let r0 = Self.dropRadius
    let inside = source.y + sourceRadius * 0.45
    let out = source.y + sourceRadius + 4
    let breakY = source.y + sourceRadius + r0 * Self.breakFactor + 1.5
    let landY = row.midY
    // The drop drifts from under the icon to its landing x while it falls (most icons sit right above it).
    let x = { (u: Double) in source.x + (landX - source.x) * CGFloat(u) }
    if t < Self.pourEnd {
      let u = Self.easeOut(t / Self.pourEnd)
      return (CGPoint(x: source.x, y: inside + (out - inside) * CGFloat(u)), 5 + (r0 - 1 - 5) * CGFloat(u), 0)
    }
    if t < Self.dripEnd {
      let u = Self.easeInOut((t - Self.pourEnd) / (Self.dripEnd - Self.pourEnd))
      let y = out + (min(breakY, landY) - out) * CGFloat(u)
      return (CGPoint(x: x(u * 0.5), y: y), r0 - 1 + CGFloat(u), CGFloat(u) * -0.08)
    }
    let from = min(breakY, landY)
    let fall = Self.land - Self.dripEnd
    if t < Self.land {
      let u = (t - Self.dripEnd) / fall
      return (CGPoint(x: x(0.5 + u * 0.5), y: from + (landY - from) * CGFloat(u * u)), r0, -0.08 * CGFloat(1 - u))
    }
    // Landed: a damped spring carrying the fall's speed on (no kink at the landing), at most a few points past the line
    // and back; the drop squashes as it's pushed down and stretches a little as it rebounds.
    let v0 = 2 * Double(landY - from) / fall
    let offset = Self.landingOffset(at: t - Self.land, speed: v0)
    let fade = 1 - Self.easeInOut((t - Self.land) / (Self.bounceEnd - Self.land))
    let squash = max(-0.06, min(0.18, 0.05 * offset)) * fade
    return (CGPoint(x: landX, y: landY + CGFloat(offset * fade)), r0, CGFloat(squash))
  }

  /// A damped spring's offset (points, + down) `tau` s after landing at `speed` pt/s: ζ 0.55, a 0.13 s period.
  static func landingOffset(at tau: Double, speed: Double) -> Double {
    let zeta = 0.55, omega = 2 * Double.pi / 0.13
    let wd = omega * (1 - zeta * zeta).squareRoot()
    let amplitude = min(speed / wd, 3)
    return amplitude * exp(-zeta * omega * tau) * sin(wd * tau)
  }

  /// The settled dot stretching both ways into the row: both edges start and finish together on a smooth ease out,
  /// bulging at most 2 pt past the row on the way (an absolute bulge, not a share of each edge's travel);
  /// it grows to the row's height first, then its corners ease to the row's. At its start it is the round drop exactly.
  func spreadPath(at t: Double) -> CGPath {
    let u = min(1, max(0, (t - Self.spreadStart) / (Self.spreadEnd - Self.spreadStart)))
    let r = Self.dropRadius
    let center = CGPoint(x: landX, y: row.midY)
    let wide = Self.easeOut(u)
    let tall = Self.easeOut(min(1, u / 0.55))
    let bulge = CGFloat(2 * sin(.pi * u) * u)
    let left = (center.x - r) + (row.minX - (center.x - r)) * CGFloat(wide) - bulge
    let right = (center.x + r) + (row.maxX - (center.x + r)) * CGFloat(wide) + bulge
    let h = 2 * r + (row.height - 2 * r) * CGFloat(tall) + bulge * 0.5
    let rect = CGRect(x: left, y: center.y - h / 2, width: max(1, right - left), height: max(1, h))
    let corner = (h / 2) + (rowCornerRadius - h / 2) * CGFloat(u * u)
    return Self.roundedRect(rect, radius: min(corner, rect.height / 2, rect.width / 2))
  }

  // MARK: Shapes (same direction, so overlapping parts fill as one)

  /// A rounded rectangle drawn clockwise (y-down) from the top edge, always with the same elements (paths of it animate
  /// into each other).
  public static func roundedRect(_ r: CGRect, radius: CGFloat) -> CGPath {
    let c = max(0, min(radius, r.width / 2, r.height / 2))
    let k: CGFloat = 0.5523
    let p = CGMutablePath()
    p.move(to: CGPoint(x: r.minX + c, y: r.minY))
    p.addLine(to: CGPoint(x: r.maxX - c, y: r.minY))
    p.addCurve(to: CGPoint(x: r.maxX, y: r.minY + c), control1: CGPoint(x: r.maxX - c + c * k, y: r.minY),
               control2: CGPoint(x: r.maxX, y: r.minY + c - c * k))
    p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - c))
    p.addCurve(to: CGPoint(x: r.maxX - c, y: r.maxY), control1: CGPoint(x: r.maxX, y: r.maxY - c + c * k),
               control2: CGPoint(x: r.maxX - c + c * k, y: r.maxY))
    p.addLine(to: CGPoint(x: r.minX + c, y: r.maxY))
    p.addCurve(to: CGPoint(x: r.minX, y: r.maxY - c), control1: CGPoint(x: r.minX + c - c * k, y: r.maxY),
               control2: CGPoint(x: r.minX, y: r.maxY - c + c * k))
    p.addLine(to: CGPoint(x: r.minX, y: r.minY + c))
    p.addCurve(to: CGPoint(x: r.minX + c, y: r.minY), control1: CGPoint(x: r.minX, y: r.minY + c - c * k),
               control2: CGPoint(x: r.minX + c - c * k, y: r.minY))
    p.closeSubpath()
    return p
  }

  /// An ellipse drawn clockwise (y-down): right, bottom, left, top.
  static func addEllipse(to p: CGMutablePath, center c: CGPoint, rx: CGFloat, ry: CGFloat) {
    let k: CGFloat = 0.5523
    p.move(to: CGPoint(x: c.x + rx, y: c.y))
    p.addCurve(to: CGPoint(x: c.x, y: c.y + ry), control1: CGPoint(x: c.x + rx, y: c.y + ry * k), control2: CGPoint(x: c.x + rx * k, y: c.y + ry))
    p.addCurve(to: CGPoint(x: c.x - rx, y: c.y), control1: CGPoint(x: c.x - rx * k, y: c.y + ry), control2: CGPoint(x: c.x - rx, y: c.y + ry * k))
    p.addCurve(to: CGPoint(x: c.x, y: c.y - ry), control1: CGPoint(x: c.x - rx, y: c.y - ry * k), control2: CGPoint(x: c.x - rx * k, y: c.y - ry))
    p.addCurve(to: CGPoint(x: c.x + rx, y: c.y), control1: CGPoint(x: c.x + rx * k, y: c.y - ry), control2: CGPoint(x: c.x + rx, y: c.y - ry * k))
    p.closeSubpath()
  }

  /// The liquid neck between two circles (closed, clockwise like the ellipse), or nil once they're too far apart (it has
  /// snapped), one is empty, or one holds the other.
  public static func bridge(c1: CGPoint, r1: CGFloat, c2: CGPoint, r2: CGFloat, breakFactor: CGFloat, taper: CGFloat = 0,
                            handleSize: CGFloat = 2.4, spread: CGFloat = 0.5) -> CGPath? {
    let d = hypot(c2.x - c1.x, c2.y - c1.y)
    let maxDistance = r1 + r2 * breakFactor
    guard r1 > 0, r2 > 0, d <= maxDistance, d > abs(r1 - r2) else { return nil }
    // Over the last `taper` points the neck's attachments close in on its axis, so its waist reaches nothing just as it
    // breaks.
    let left = taper > 0 ? min(1, (maxDistance - d) / taper) : 1
    let v = spread * CGFloat(pow(Double(left), 0.8))
    guard v > 0.005 else { return nil }
    var u1: CGFloat = 0, u2: CGFloat = 0
    if d < r1 + r2 {
      u1 = acos(max(-1, min(1, (r1 * r1 + d * d - r2 * r2) / (2 * r1 * d))))
      u2 = acos(max(-1, min(1, (r2 * r2 + d * d - r1 * r1) / (2 * r2 * d))))
    }
    let between = atan2(c2.y - c1.y, c2.x - c1.x)
    let maxSpread = acos(max(-1, min(1, (r1 - r2) / d)))
    let a1 = between + u1 + (maxSpread - u1) * v
    let a2 = between - u1 - (maxSpread - u1) * v
    let a3 = between + .pi - u2 - (.pi - u2 - maxSpread) * v
    let a4 = between - .pi + u2 + (.pi - u2 - maxSpread) * v
    func at(_ c: CGPoint, _ a: CGFloat, _ r: CGFloat) -> CGPoint { CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a)) }
    let p1 = at(c1, a1, r1), p2 = at(c1, a2, r1), p3 = at(c2, a3, r2), p4 = at(c2, a4, r2)
    let total = r1 + r2
    let d2 = min(v * handleSize, hypot(p3.x - p1.x, p3.y - p1.y) / total) * min(1, d * 2 / total)
    let h1 = at(p1, a1 - .pi / 2, r1 * d2), h2 = at(p2, a2 + .pi / 2, r1 * d2)
    let h3 = at(p3, a3 + .pi / 2, r2 * d2), h4 = at(p4, a4 - .pi / 2, r2 * d2)
    let path = CGMutablePath()
    // p1 → p3 along one side, across inside the drop to p4, back along the other side to p2, across inside the source.
    let quad = [p1, p3, p4, p2]
    var area: CGFloat = 0
    for i in 0..<4 { let a = quad[i], b = quad[(i + 1) % 4]; area += a.x * b.y - b.x * a.y }
    if area >= 0 {
      path.move(to: p1); path.addCurve(to: p3, control1: h1, control2: h3)
      path.addLine(to: p4); path.addCurve(to: p2, control1: h4, control2: h2)
    } else {
      path.move(to: p2); path.addCurve(to: p4, control1: h2, control2: h4)
      path.addLine(to: p3); path.addCurve(to: p1, control1: h3, control2: h1)
    }
    path.closeSubpath()
    return path
  }

  // MARK: Easing

  static func progress(_ t: Double, _ range: ClosedRange<Double>) -> Double {
    min(1, max(0, (t - range.lowerBound) / (range.upperBound - range.lowerBound)))
  }

  static func easeOut(_ u: Double) -> Double { 1 - pow(1 - min(1, max(0, u)), 3) }
  static func easeInOut(_ u: Double) -> Double {
    let x = min(1, max(0, u))
    return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
  }

  /// Ease out past 1 and back (`overshoot` 1.2 ≈ 3 % past): a calm single overshoot, no wobble.
  static func easeOutBack(_ u: Double, overshoot c1: Double) -> Double {
    let x = min(1, max(0, u)), c3 = c1 + 1
    return 1 + c3 * pow(x - 1, 3) + c1 * pow(x - 1, 2)
  }

  /// Piecewise smooth (cosine-eased) interpolation through `values` at `times`.
  static func keyframes(_ u: Double, times: [Double], values: [Double]) -> Double {
    guard let last = times.indices.last else { return 0 }
    if u <= times[0] { return values[0] }
    for i in 1...last where u <= times[i] {
      let s = (u - times[i - 1]) / (times[i] - times[i - 1])
      let e = (1 - cos(.pi * s)) / 2
      return values[i - 1] + (values[i] - values[i - 1]) * e
    }
    return values[last]
  }
}
