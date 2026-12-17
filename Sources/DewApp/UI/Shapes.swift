import CoreGraphics
import DewCore
import QuartzCore

/// Shapes the app draws (rounded rectangles and friends, as `CGPath`s).
enum Shapes {
  /// A rounded rect in the window's corner style (`WindowCorners`): continuous from macOS 26 (Apple's "squircle", the
  /// curve of SwiftUI's `RoundedRectangle(style: .continuous)` and Core Animation's `.continuous` corners), circular
  /// before.
  static func roundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
    WindowCorners.layerCurve == .continuous ? continuous(rect, radius: radius) : circular(rect, radius: radius)
  }

  /// A filled continuous rounded rect, or a capsule (radius half the shorter side): `layer` on `rect`, its own
  /// background in Core Animation's continuous corner, the radius at most half the shorter side. Its fill is its
  /// `backgroundColor`; its sublayers and contents aren't cut (no `masksToBounds`). Checked against a reference capture
  /// at 1x: 0 px off at every whole-point size tried, rounded
  /// rects and capsules; `continuous(_:radius:)` filled in a shape layer was 33-54 levels off at every corner, and a
  /// circular corner is no better. Strokes, dashes, masks and shadow paths stay on the path.
  static func fill(_ layer: CALayer, _ rect: CGRect, radius: CGFloat) {
    layer.frame = rect
    layer.cornerRadius = max(0, min(radius, rect.width / 2, rect.height / 2))
    layer.cornerCurve = .continuous
  }

  /// Several `fill(_:_:radius:)`s of one color in `container` (its sublayers, made as needed and kept in order): what a
  /// row of `RoundedRectangle(…).fill(c)` siblings is, where the app drew them as one path. `container`'s own opacity
  /// goes on each piece as it's drawn, not on the group (`allowsGroupOpacity` off), as one shape layer's did.
  static func fills(_ container: CALayer, _ shapes: [(rect: CGRect, radius: CGFloat)], color: CGColor) {
    container.allowsGroupOpacity = false
    var pieces = container.sublayers ?? []
    while pieces.count < shapes.count {
      let piece = StillLayer()
      container.addSublayer(piece)
      pieces.append(piece)
    }
    for (k, piece) in pieces.enumerated() {
      piece.isHidden = k >= shapes.count
      guard k < shapes.count else { continue }
      fill(piece, shapes[k].rect, radius: shapes[k].radius)
      piece.backgroundColor = color
    }
  }

  static func circular(_ rect: CGRect, radius: CGFloat) -> CGPath {
    let r = max(0, min(radius, rect.width / 2, rect.height / 2))
    return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
  }

  /// Apple's continuous corner: each corner reaches 1.52866 × radius along its edges, as three cubics (the constants of
  /// UIKit's continuous rounded rect). A radius too big for the rect is reduced so the corners fit.
  static func continuous(_ rect: CGRect, radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    guard rect.width > 0, rect.height > 0 else { return path }
    let limit = min(rect.width, rect.height) / 2 / 1.52866483
    let r = max(0, min(radius, limit))
    guard r > 0 else {
      path.addRect(rect)
      return path
    }
    let (minX, minY, maxX, maxY) = (rect.minX, rect.minY, rect.maxX, rect.maxY)
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
    // The path runs as SwiftUI's `RoundedRectangle` path does, so a dashed or trimmed stroke falls in the same place:
    // from the middle of the right edge, toward maxY, round each corner clockwise (y grows downward in the views that
    // use it), back to the start. Started at the top edge's left end instead, every dashed outline's dashes sit 3 pt
    // off.
    path.move(to: p(maxX, (minY + maxY) / 2))
    path.addLine(to: p(maxX, maxY - 1.52866483 * r))
    path.addCurve(to: p(maxX - 0.07491100 * r, maxY - 0.63149606 * r),
                  control1: p(maxX, maxY - 1.08849323 * r), control2: p(maxX, maxY - 0.86840689 * r))
    path.addCurve(to: p(maxX - 0.63149606 * r, maxY - 0.07491100 * r),
                  control1: p(maxX - 0.16906933 * r, maxY - 0.37282392 * r), control2: p(maxX - 0.37282392 * r, maxY - 0.16906933 * r))
    path.addCurve(to: p(maxX - 1.52866483 * r, maxY),
                  control1: p(maxX - 0.86840689 * r, maxY), control2: p(maxX - 1.08849323 * r, maxY))
    path.addLine(to: p(minX + 1.52866483 * r, maxY))
    path.addCurve(to: p(minX + 0.63149606 * r, maxY - 0.07491100 * r),
                  control1: p(minX + 1.08849323 * r, maxY), control2: p(minX + 0.86840689 * r, maxY))
    path.addCurve(to: p(minX + 0.07491100 * r, maxY - 0.63149606 * r),
                  control1: p(minX + 0.37282392 * r, maxY - 0.16906933 * r), control2: p(minX + 0.16906933 * r, maxY - 0.37282392 * r))
    path.addCurve(to: p(minX, maxY - 1.52866483 * r),
                  control1: p(minX, maxY - 0.86840689 * r), control2: p(minX, maxY - 1.08849323 * r))
    path.addLine(to: p(minX, minY + 1.52866483 * r))
    path.addCurve(to: p(minX + 0.07491100 * r, minY + 0.63149606 * r),
                  control1: p(minX, minY + 1.08849323 * r), control2: p(minX, minY + 0.86840689 * r))
    path.addCurve(to: p(minX + 0.63149606 * r, minY + 0.07491100 * r),
                  control1: p(minX + 0.16906933 * r, minY + 0.37282392 * r), control2: p(minX + 0.37282392 * r, minY + 0.16906933 * r))
    path.addCurve(to: p(minX + 1.52866483 * r, minY),
                  control1: p(minX + 0.86840689 * r, minY), control2: p(minX + 1.08849323 * r, minY))
    path.addLine(to: p(maxX - 1.52866483 * r, minY))
    path.addCurve(to: p(maxX - 0.63149606 * r, minY + 0.07491100 * r),
                  control1: p(maxX - 1.08849323 * r, minY), control2: p(maxX - 0.86840689 * r, minY))
    path.addCurve(to: p(maxX - 0.07491100 * r, minY + 0.63149606 * r),
                  control1: p(maxX - 0.37282392 * r, minY + 0.16906933 * r), control2: p(maxX - 0.16906933 * r, minY + 0.37282392 * r))
    path.addCurve(to: p(maxX, minY + 1.52866483 * r),
                  control1: p(maxX, minY + 0.86840689 * r), control2: p(maxX, minY + 1.08849323 * r))
    path.addLine(to: p(maxX, (minY + maxY) / 2))
    path.closeSubpath()
    return path
  }

  /// SwiftUI's `Path(roundedRect:cornerRadius:style: .continuous)` exactly, also when the radius is too big for the
  /// continuous corners to fit (`continuous` shrinks the radius then, which comes out squarer than SwiftUI's). SwiftUI
  /// keeps the radius (up to half the shorter side) and, on an axis with less than 1.52866 × radius of room (half that
  /// side), starts the corner at the side's middle and pulls its first two control points in: 1.08849 → 0.96 and
  /// 0.86841 → 0.82 (× radius) when the room is just the radius, in between linearly, the rest of the corner as usual
  /// (read from SwiftUI's own path on macOS 26.6.2: 10 × 2 at radius 1 and 0.8, and the clutter box's slot).
  static func continuousAsSwiftUI(_ rect: CGRect, radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    guard rect.width > 0, rect.height > 0 else { return path }
    let r = max(0, min(radius, rect.width / 2, rect.height / 2))
    guard r > 0 else {
      path.addRect(rect)
      return path
    }
    // Per axis: where the corner starts (×r), and its first two control points (×r).
    func axis(_ room: CGFloat) -> (start: CGFloat, c1: CGFloat, c2: CGFloat) {
      let q = min(1.52866483, room / r)
      guard q < 1.52866483 else { return (1.52866483, 1.08849323, 0.86840689) }
      let f = (q - 1) / 0.52866483
      return (q, 0.96 + f * (1.08849323 - 0.96), 0.82 + f * (0.86840689 - 0.82))
    }
    let v = axis(rect.height / 2), h = axis(rect.width / 2)
    let (minX, minY, maxX, maxY) = (rect.minX, rect.minY, rect.maxX, rect.maxY)
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
    // The same run as `continuous`: from the right edge's middle toward maxY, each corner clockwise.
    path.move(to: p(maxX, (minY + maxY) / 2))
    path.addLine(to: p(maxX, maxY - v.start * r))
    path.addCurve(to: p(maxX - 0.07491100 * r, maxY - 0.63149606 * r),
                  control1: p(maxX, maxY - v.c1 * r), control2: p(maxX, maxY - v.c2 * r))
    path.addCurve(to: p(maxX - 0.63149606 * r, maxY - 0.07491100 * r),
                  control1: p(maxX - 0.16906933 * r, maxY - 0.37282392 * r), control2: p(maxX - 0.37282392 * r, maxY - 0.16906933 * r))
    path.addCurve(to: p(maxX - h.start * r, maxY),
                  control1: p(maxX - h.c2 * r, maxY), control2: p(maxX - h.c1 * r, maxY))
    path.addLine(to: p(minX + h.start * r, maxY))
    path.addCurve(to: p(minX + 0.63149606 * r, maxY - 0.07491100 * r),
                  control1: p(minX + h.c1 * r, maxY), control2: p(minX + h.c2 * r, maxY))
    path.addCurve(to: p(minX + 0.07491100 * r, maxY - 0.63149606 * r),
                  control1: p(minX + 0.37282392 * r, maxY - 0.16906933 * r), control2: p(minX + 0.16906933 * r, maxY - 0.37282392 * r))
    path.addCurve(to: p(minX, maxY - v.start * r),
                  control1: p(minX, maxY - v.c2 * r), control2: p(minX, maxY - v.c1 * r))
    path.addLine(to: p(minX, minY + v.start * r))
    path.addCurve(to: p(minX + 0.07491100 * r, minY + 0.63149606 * r),
                  control1: p(minX, minY + v.c1 * r), control2: p(minX, minY + v.c2 * r))
    path.addCurve(to: p(minX + 0.63149606 * r, minY + 0.07491100 * r),
                  control1: p(minX + 0.16906933 * r, minY + 0.37282392 * r), control2: p(minX + 0.37282392 * r, minY + 0.16906933 * r))
    path.addCurve(to: p(minX + h.start * r, minY),
                  control1: p(minX + h.c2 * r, minY), control2: p(minX + h.c1 * r, minY))
    path.addLine(to: p(maxX - h.start * r, minY))
    path.addCurve(to: p(maxX - 0.63149606 * r, minY + 0.07491100 * r),
                  control1: p(maxX - h.c1 * r, minY), control2: p(maxX - h.c2 * r, minY))
    path.addCurve(to: p(maxX - 0.07491100 * r, minY + 0.63149606 * r),
                  control1: p(maxX - 0.37282392 * r, minY + 0.16906933 * r), control2: p(maxX - 0.16906933 * r, minY + 0.37282392 * r))
    path.addCurve(to: p(maxX, minY + v.start * r),
                  control1: p(maxX, minY + v.c2 * r), control2: p(maxX, minY + v.c1 * r))
    path.addLine(to: p(maxX, (minY + maxY) / 2))
    path.closeSubpath()
    return path
  }
}
