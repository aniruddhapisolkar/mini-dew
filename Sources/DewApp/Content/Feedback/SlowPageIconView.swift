import AppKit
import DewCore

// The slow page's hourglass (SlowPageOverlay.swift shows it): kept apart so the app (docs/app-ui.md) shares
// it.

final class SlowPageIconView: NSView {
  private let shape = CAShapeLayer()
  private var stopped: Bool?
  private var animates = false

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    shape.fillColor = nil
    shape.lineWidth = 1.45 * 1.5
    shape.lineCap = .round
    shape.lineJoin = .round
    layer?.addSublayer(shape)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shape.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
    shape.position = CGPoint(x: bounds.midX, y: bounds.midY)  // it turns about its center
    CATransaction.commit()
  }

  func update(stopped: Bool, dark: Bool, animates: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shape.strokeColor = (dark ? NSColor(white: 1, alpha: 0.55) : NSColor(white: 0, alpha: 0.5)).cgColor
    if self.stopped != stopped {
      shape.path = stopped ? Self.cross : Self.hourglass
    }
    CATransaction.commit()
    let flips = !stopped && animates
    if self.stopped != stopped || self.animates != flips {
      shape.removeAnimation(forKey: "flip")
      if flips { shape.add(Self.flip(), forKey: "flip") }
    }
    self.stopped = stopped
    self.animates = flips
  }

  /// Held for 70 % of 2.4 s, turned over (clockwise) by 85 %, held again; the glyph is the same upside down, so the
  /// restart doesn't show.
  private static func flip() -> CAKeyframeAnimation {
    let a = CAKeyframeAnimation(keyPath: "transform.rotation.z")
    a.values = [0, 0, -CGFloat.pi, -CGFloat.pi]
    a.keyTimes = [0, 0.7, 0.85, 1]
    a.timingFunctions = [CAMediaTimingFunction(name: .linear), CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .linear)]
    // motion: as designed — a loop while the page is slow (its period isn't a move)
    a.duration = 2.4
    a.repeatCount = .infinity
    a.isRemovedOnCompletion = false
    return a
  }

  /// A point of the design's 16-unit square (y down) in the 24 pt layer (y up).
  private static func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * 1.5, y: (16 - y) * 1.5) }

  private static let hourglass: CGPath = {
    let path = CGMutablePath()
    path.move(to: p(4.25, 1.9)); path.addLine(to: p(11.75, 1.9))
    path.move(to: p(4.25, 14.1)); path.addLine(to: p(11.75, 14.1))
    path.move(to: p(5.1, 1.9))
    path.addCurve(to: p(10.9, 8), control1: p(5.1, 5), control2: p(10.9, 5.4))
    path.addCurve(to: p(5.1, 14.1), control1: p(10.9, 10.6), control2: p(5.1, 11))
    path.move(to: p(10.9, 1.9))
    path.addCurve(to: p(5.1, 8), control1: p(10.9, 5), control2: p(5.1, 5.4))
    path.addCurve(to: p(10.9, 14.1), control1: p(5.1, 10.6), control2: p(10.9, 11))
    return path
  }()

  private static let cross: CGPath = {
    let path = CGMutablePath()
    path.move(to: p(4.3, 4.3)); path.addLine(to: p(11.7, 11.7))
    path.move(to: p(11.7, 4.3)); path.addLine(to: p(4.3, 11.7))
    return path
  }()
}
