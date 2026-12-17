import AppKit
import DewCore
import QuartzCore

/// `pulsing(_:intensity:)`: an undamped spring (response 1 s, damping 0, or 2 s for `.mega`) toward `intensity`× (and
/// −4° for `.strong`), so the layer swings between 1× and twice the step, once a period, for as long as it's on; drawn
/// as its cosine, about `center` (the layer's own points). Nothing with animations off.
@MainActor
enum Pulse {
  static let key = "dew.pulse"

  /// The scale the spring heads for.
  enum Intensity: CGFloat { case soft = 1.01, regular = 1.05, strong = 1.1, mega = 1.5 }

  static func set(_ on: Bool, on layer: CALayer, intensity: Intensity = .regular, center: CGPoint? = nil) {
    layer.removeAnimation(forKey: key)
    guard on, AnimationPolicy.app.enabled else { return }
    let step = intensity.rawValue - 1
    let turns = intensity == .strong
    let c = center ?? CGPoint(x: layer.bounds.midX, y: layer.bounds.midY)
    // About `c`, whatever the layer's anchor point.
    let dx = c.x - layer.bounds.width * layer.anchorPoint.x, dy = c.y - layer.bounds.height * layer.anchorPoint.y
    let steps = 48
    var values: [NSValue] = []
    for i in 0...steps {
      let k = 1 - cos(2 * Double.pi * Double(i) / Double(steps))  // 0 → 2 → 0
      var t = CATransform3DMakeTranslation(dx, dy, 0)
      if turns { t = CATransform3DRotate(t, CGFloat(-4 * k * Double.pi / 180), 0, 0, 1) }
      t = CATransform3DScale(t, CGFloat(1 + step * k), CGFloat(1 + step * k), 1)
      t = CATransform3DTranslate(t, -dx, -dy, 0)
      values.append(NSValue(caTransform3D: t))
    }
    let pulse = CAKeyframeAnimation(keyPath: "transform")
    pulse.values = values
    pulse.duration = intensity == .mega ? 2 : 1  // motion: as designed — a loop
    pulse.repeatCount = .infinity
    pulse.calculationMode = .linear
    layer.add(pulse, forKey: key)
  }
}
