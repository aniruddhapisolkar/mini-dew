import AppKit
import DewCore

// The notes' Core Animation view.

final class NowPlayingNotesView: NSView {
  /// The view's box: wide and tall enough for every note's whole way.
  static let size = CGSize(width: 30, height: 34)
  /// Where the icon's top center is in the box, from the box's top left: the notes' start.
  static let origin = CGPoint(x: 15, y: 28)
  /// One note's way, in points from the icon's top center (x to the right, y up), over its `life`.
  private struct Note {
    let pair: Bool
    /// When in the loop it comes out.
    let at: CFTimeInterval
    /// Four places, passed through on a curve, slowing down.
    let way: [CGPoint]
    let scale: (from: CGFloat, to: CGFloat)
    /// Its lean, in degrees counter-clockwise.
    let lean: (from: CGFloat, to: CGFloat)
  }

  /// A note comes out every `period / 3`; each is in the air for `life`.
  private static let period: CFTimeInterval = 2.7
  private static let life: CFTimeInterval = 2.1
  private static let notes = [
    Note(pair: true, at: 0, way: [CGPoint(x: 0, y: -2), CGPoint(x: -2.5, y: 6), CGPoint(x: -4.5, y: 13.5), CGPoint(x: -6.5, y: 20)],
         scale: (0.45, 1), lean: (3, 12)),
    Note(pair: false, at: 0.9, way: [CGPoint(x: 1, y: -2), CGPoint(x: 3.5, y: 5), CGPoint(x: 4.5, y: 10.5), CGPoint(x: 7, y: 15)],
         scale: (0.4, 0.78), lean: (-5, -15)),
    Note(pair: false, at: 1.8, way: [CGPoint(x: -1, y: -2), CGPoint(x: -2.5, y: 7), CGPoint(x: -0.5, y: 15), CGPoint(x: -1.5, y: 22)],
         scale: (0.4, 0.88), lean: (2, -6)),
  ]

  /// Holds the notes: its opacity lets them go together when the music stops.
  private let air = CALayer()
  private let shapes: [CAShapeLayer]
  /// The notes are asked to lift.
  private(set) var isRising = false
  /// For the tests: every note has its loop, and the air shows them.
  var isLooping: Bool { air.opacity == 1 && shapes.allSatisfy { $0.animation(forKey: "rise") != nil } }
  /// For the tests: no note has a loop left.
  var isStill: Bool { shapes.allSatisfy { $0.animation(forKey: "rise") == nil } }
  /// Counts starts and stops: only the last stop's fade may take the loop away.
  private var turn = 0

  override init(frame: NSRect) {
    shapes = Self.notes.map { note in
      let shape = CAShapeLayer()
      shape.path = note.pair ? Self.pair : Self.single
      shape.opacity = 0  // in the air only while its animation says so
      return shape
    }
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = false
    layer?.addSublayer(air)
    shapes.forEach(air.addSublayer)
    setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  /// Nothing to click: what's under the notes takes the pointer.
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    // The icon's top center, in the layer (y up).
    air.position = CGPoint(x: Self.origin.x, y: bounds.height - Self.origin.y)
    CATransaction.commit()
  }

  /// A layer that left the window lost its animations: the loop starts again when it's back.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil, isRising { start() }
  }

  func update(rising: Bool, ink color: CGColor) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for shape in shapes { shape.fillColor = color }
    CATransaction.commit()
    guard rising != isRising else { return }
    isRising = rising
    if rising { start() } else { stop() }
  }

  private func start() {
    turn += 1
    air.removeAnimation(forKey: "leave")
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    air.opacity = 1
    CATransaction.commit()
    let now = air.convertTime(CACurrentMediaTime(), from: nil)
    for (shape, note) in zip(shapes, Self.notes) {
      shape.removeAnimation(forKey: "rise")
      shape.add(Self.rise(note, from: now), forKey: "rise")
    }
  }

  /// The notes in the air fade where they are (0.3 s), then the loop goes.
  private func stop() {
    turn += 1
    let ended = turn
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      guard let self, self.turn == ended else { return }
      for shape in self.shapes { shape.removeAnimation(forKey: "rise") }
    }
    let leave = CABasicAnimation(keyPath: "opacity")
    leave.fromValue = air.presentation()?.opacity ?? air.opacity
    leave.toValue = 0
    leave.duration = Motion.duration(0.3)
    air.opacity = 0
    air.add(leave, forKey: "leave")
    CATransaction.commit()
  }

  /// One note's loop: its way up over `life`, then out of sight until the loop comes round.
  private static func rise(_ note: Note, from now: CFTimeInterval) -> CAAnimation {
    let slowing = CAMediaTimingFunction(name: .easeOut)
    let way = CAKeyframeAnimation(keyPath: "position")
    way.values = note.way.map { NSValue(point: $0) }
    way.calculationMode = .cubic
    way.timingFunction = slowing
    let scale = CABasicAnimation(keyPath: "transform.scale")
    scale.fromValue = note.scale.from
    scale.toValue = note.scale.to
    scale.timingFunction = slowing
    let lean = CABasicAnimation(keyPath: "transform.rotation.z")
    lean.fromValue = note.lean.from * .pi / 180
    lean.toValue = note.lean.to * .pi / 180
    lean.timingFunction = slowing
    // In quickly, then thinning all the way.
    let opacity = CAKeyframeAnimation(keyPath: "opacity")
    opacity.values = [0, 0.7, 0.55, 0]
    opacity.keyTimes = [0, 0.12, 0.55, 1]
    let parts: [CAAnimation] = [way, scale, lean, opacity]
    // 30 fps keeps the slow 20 pt drift visually smooth without pinning a 120 Hz display's WindowServer at 120 fps.
    let frameRate = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    for part in parts {
      // motion: as designed — the notes rise in a loop while music plays (its period isn't a move)
      part.duration = life
      part.preferredFrameRateRange = frameRate
    }
    let loop = CAAnimationGroup()
    loop.animations = parts
    loop.duration = period  // motion: as designed — a loop
    loop.repeatCount = .infinity
    loop.beginTime = now + note.at  // motion: as designed — a loop's stagger
    loop.isRemovedOnCompletion = false
    loop.preferredFrameRateRange = frameRate
    return loop
  }

  // MARK: The notes' shapes

  /// A point of a note's drawing (its own box, y down) about the box's center, y up.
  private static func p(_ x: CGFloat, _ y: CGFloat, in box: CGSize) -> CGPoint { CGPoint(x: x - box.width / 2, y: box.height / 2 - y) }

  /// A note's head: an oval tipped up to the right.
  private static func head(at center: CGPoint, radii: CGSize) -> CGPath {
    var tipped = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: 22 * .pi / 180)
    return CGPath(ellipseIn: CGRect(x: -radii.width, y: -radii.height, width: radii.width * 2, height: radii.height * 2), transform: &tipped)
  }

  /// A stem, up from `foot` (its lower left corner in the drawing).
  private static func stem(from foot: CGPoint, width: CGFloat, height: CGFloat) -> CGPath {
    CGPath(rect: CGRect(origin: foot, size: CGSize(width: width, height: height)), transform: nil)
  }

  /// The parts as one outline: they overlap, and a part drawn the other way round would cut a hole where they do.
  private static func joined(_ parts: [CGPath]) -> CGPath {
    parts.dropFirst().reduce(parts[0]) { $0.union($1) }
  }

  /// ♪ in a 9 × 11 box: a head, its stem, a flag.
  private static let single: CGPath = {
    let box = CGSize(width: 9, height: 11)
    let flag = CGMutablePath()
    flag.move(to: p(5.75, 1, in: box))
    flag.addCurve(to: p(8.4, 6.8, in: box), control1: p(6, 3, in: box), control2: p(8.7, 3.5, in: box))
    flag.addCurve(to: p(5.75, 4.4, in: box), control1: p(8, 5.2, in: box), control2: p(6.7, 4.5, in: box))
    flag.closeSubpath()
    return joined([head(at: p(3.1, 8.9, in: box), radii: CGSize(width: 2.55, height: 1.9)),
                   stem(from: p(4.6, 9, in: box), width: 1.15, height: 8), flag])
  }()

  /// ♫ in an 11 × 11 box: two heads, their stems, a beam across.
  private static let pair: CGPath = {
    let box = CGSize(width: 11, height: 11)
    let radii = CGSize(width: 2.45, height: 1.8)
    let beam = CGMutablePath()
    beam.move(to: p(4.05, 2.2, in: box))
    beam.addLine(to: p(10.55, 1, in: box))
    beam.addLine(to: p(10.55, 3.3, in: box))
    beam.addLine(to: p(4.05, 4.5, in: box))
    beam.closeSubpath()
    return joined([head(at: p(2.7, 9.1, in: box), radii: radii), head(at: p(8.1, 8.1, in: box), radii: radii),
                   stem(from: p(4.05, 9.2, in: box), width: 1.1, height: 7), stem(from: p(9.45, 8.2, in: box), width: 1.1, height: 7), beam])
  }()
}
