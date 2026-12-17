import AppKit

/// A shimmer band on a `CAGradientLayer` mask: 30 % / 100 % / 30 % black, its band running from `start` to `end` and
/// sweeping from the top left (-0.3, -0.3)…(0, 0) to the bottom right (1, 1)…(1.3, 1.3).
///
/// The band is laid out in the frame's points, as SwiftUI's `LinearGradient` lays it out: square to the line from p to
/// p + 0.3 × (w, h), so on a long, low label it stands nearly upright and sweeps left to right. `CAGradientLayer` lays
/// its gradient out in the unit square, so the same unit points there give a band along the label's diagonal that
/// sweeps from top to bottom (the rename nudge's was, found by hand 26 Nov 2026). The end point is moved so the band
/// stands upright: the offset c × (w², h²), c = 0.3 (w² + h²) / (w⁴ + h⁴) (0.3 × (1, 1) when square).
enum ShimmerBand {
  static let band: CGFloat = 0.3

  /// The mask's colors: the band at full strength, the rest at 30 %.
  static var colors: [CGColor] {
    [NSColor.black.withAlphaComponent(0.3).cgColor, NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.3).cgColor]
  }

  /// The band's start and end points (unit) on a mask of `size`: where it rests once it has swept (`moved`, also the look
  /// with animations off), or where its sweep starts.
  static func points(size: CGSize, moved: Bool) -> (start: CGPoint, end: CGPoint) {
    let w = max(size.width, 1), h = max(size.height, 1)
    let c = band * (w * w + h * h) / (w * w * w * w + h * h * h * h)
    let start = moved ? CGPoint(x: 1, y: 1) : CGPoint(x: -band, y: -band)
    return (start, CGPoint(x: start.x + c * w * w, y: start.y + c * h * h))
  }

  /// Sets `mask` at rest and returns the sweep's two animations (`startPoint`, `endPoint`) from the top left, linear, at
  /// no length yet: the caller gives them their timing.
  static func sweep(_ mask: CAGradientLayer) -> [CABasicAnimation] {
    let from = points(size: mask.bounds.size, moved: false), to = points(size: mask.bounds.size, moved: true)
    mask.startPoint = to.start
    mask.endPoint = to.end
    return [("startPoint", from.start, to.start), ("endPoint", from.end, to.end)].map { key, from, to in
      let animation = CABasicAnimation(keyPath: key)
      animation.fromValue = NSValue(point: from)
      animation.toValue = NSValue(point: to)
      animation.timingFunction = CAMediaTimingFunction(name: .linear)
      return animation
    }
  }
}
