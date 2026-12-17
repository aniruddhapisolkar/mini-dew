import AppKit
import DewCore

/// Shapes the agent draws over a page, as Core Graphics paths (the dart and the corner brackets; the arms and the box
/// from AgentBoxShapes.swift).
enum AgentShapes {
  static let dartSize = CGSize(width: 18, height: 18)
  static let dartEdge: CGFloat = 2
  private static let wing: CGFloat = 16.5, spread: CGFloat = 8.5, notch: CGFloat = 12.5
  private static let tipRadius: CGFloat = 2.4, wingRadius: CGFloat = 2.8, tailRadius: CGFloat = 5

  private static func at(_ along: CGFloat, _ across: CGFloat) -> CGPoint {
    let k: CGFloat = 0.7071
    return CGPoint(x: 0.6 + (along + across) * k, y: 0.6 + (along - across) * k)
  }

  private static func unit(_ a: CGPoint, _ b: CGPoint) -> CGVector {
    let l = hypot(b.x - a.x, b.y - a.y)
    return CGVector(dx: (b.x - a.x) / l, dy: (b.y - a.y) / l)
  }

  private static func halfAngles(_ c: [CGPoint]) -> [CGFloat] {
    let n = c.count
    return (0..<n).map { i in
      let u = unit(c[i], c[(i + n - 1) % n]), v = unit(c[i], c[(i + 1) % n])
      return acos(max(-1, min(1, u.dx * v.dx + u.dy * v.dy))) / 2
    }
  }

  /// A paper dart pointing up and left, its tip on `origin` (top-left coordinates, y down), each corner rounded.
  static func dart(at origin: CGPoint) -> CGPath {
    let sharp = [(0, 0), (wing, spread), (notch, 0), (wing, -spread)].map { a, b -> CGPoint in
      let p = at(a, b)
      return CGPoint(x: origin.x + p.x, y: origin.y + p.y)
    }
    let radii = [tipRadius, wingRadius, tailRadius, wingRadius]
    let halves = halfAngles(sharp)
    let corners = sharp.indices.map { i -> CGPoint in
      guard i != 2, radii[i] > 0 else { return sharp[i] }
      let b = sharp[i], u = unit(b, sharp[(i + 3) % 4]), v = unit(b, sharp[(i + 1) % 4])
      let out = CGVector(dx: -(u.dx + v.dx), dy: -(u.dy + v.dy))
      let size = hypot(out.dx, out.dy), push = radii[i] / sin(halves[i]) - radii[i]
      return CGPoint(x: b.x + out.dx / size * push, y: b.y + out.dy / size * push)
    }
    return rounded(corners, radii: radii)
  }

  private static func rounded(_ corners: [CGPoint], radii: [CGFloat]) -> CGPath {
    let n = corners.count
    func length(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(b.x - a.x, b.y - a.y) }
    let halves = halfAngles(corners)
    let reach = (0..<n).map { radii[$0] > 0 ? radii[$0] / tan(halves[$0]) : 0 }
    let scale: [CGFloat] = (0..<n).map { i in
      let before = (i + n - 1) % n, after = (i + 1) % n
      let s1 = reach[i] + reach[before] > 0 ? 0.9 * length(corners[before], corners[i]) / (reach[i] + reach[before]) : 1
      let s2 = reach[i] + reach[after] > 0 ? 0.9 * length(corners[i], corners[after]) / (reach[i] + reach[after]) : 1
      return min(1, s1, s2)
    }
    let p = CGMutablePath()
    let last = corners[n - 1], first = corners[0]
    p.move(to: CGPoint(x: (last.x + first.x) / 2, y: (last.y + first.y) / 2))
    for i in 0..<n {
      let r = reach[i] * scale[i] * tan(halves[i])
      if r > 0.01 { p.addArc(tangent1End: corners[i], tangent2End: corners[(i + 1) % n], radius: r) } else { p.addLine(to: corners[i]) }
    }
    p.closeSubpath()
    return p
  }

  /// The corner brackets of what agents point out: four quarter-rounded corners with arms, the stroke inside `rect`.
  static func brackets(in rect: CGRect, radius: CGFloat, inset: CGFloat = 1.25) -> CGPath {
    let box = rect.insetBy(dx: inset, dy: inset)
    let r = min(radius, box.width / 4, box.height / 4)
    let ax = AgentBrackets.arm(side: box.width, radius: r), ay = AgentBrackets.arm(side: box.height, radius: r)
    let (x0, y0, x1, y1) = (box.minX, box.minY, box.maxX, box.maxY)
    let p = CGMutablePath()
    func corner(_ from: CGPoint, _ start: CGPoint, _ tip: CGPoint, _ end: CGPoint, _ to: CGPoint) {
      p.move(to: from); p.addLine(to: start); p.addQuadCurve(to: end, control: tip); p.addLine(to: to)
    }
    corner(CGPoint(x: x0, y: y0 + ay), CGPoint(x: x0, y: y0 + r), CGPoint(x: x0, y: y0), CGPoint(x: x0 + r, y: y0), CGPoint(x: x0 + ax, y: y0))
    corner(CGPoint(x: x1 - ax, y: y0), CGPoint(x: x1 - r, y: y0), CGPoint(x: x1, y: y0), CGPoint(x: x1, y: y0 + r), CGPoint(x: x1, y: y0 + ay))
    corner(CGPoint(x: x1, y: y1 - ay), CGPoint(x: x1, y: y1 - r), CGPoint(x: x1, y: y1), CGPoint(x: x1 - r, y: y1), CGPoint(x: x1 - ax, y: y1))
    corner(CGPoint(x: x0 + ax, y: y1), CGPoint(x: x0 + r, y: y1), CGPoint(x: x0, y: y1), CGPoint(x: x0, y: y1 - r), CGPoint(x: x0, y: y1 - ay))
    return p
  }

  /// A light agent color on a light page gets a thin dark edge (black at 40 %, 1.5 pt wider) so it shows on white
  /// (`AgentLightEdge.needed`: under 2 : 1 against white).
  static func needsLightEdge(_ color: NSColor, appearance: NSAppearance) -> Bool {
    guard !ColorMath.isDark(appearance), let c = color.usingColorSpace(.sRGB) else { return false }
    func lin(_ v: CGFloat) -> Double { let v = Double(v); return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    let luminance = 0.2126 * lin(c.redComponent) + 0.7152 * lin(c.greenComponent) + 0.0722 * lin(c.blueComponent)
    return 1.05 / (luminance + 0.05) < 2
  }
}
