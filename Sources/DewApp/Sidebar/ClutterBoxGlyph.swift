import AppKit
import DewCore
import QuartzCore

/// The All workspaces tile's glyph, on Core Animation: a box so stuffed with pages that its lid can't close, resting
/// crooked on a ball, a pencil and a page. Opened (the tile hovered, or its sheet up), the lid lifts and the clutter
/// hops, one piece after another, then settles back.
///
/// Drawn in a 24 pt square, 1 pt low in it (the lid's room to lift). Every part is cut 1 pt clear of the parts in front
/// of it: each part in front masks everything behind it with "all but its outline grown by 1 pt" (no compositing
/// filter), the mask moving with the part. Back to front: the page, the pencil, the ball, the lid, the box; the box's
/// handle slot is cut through it (even-odd), its halo leaves the slot alone.
///
/// Motion: each part turned about its pivot and moved, out with `spring(duration: part.duration, bounce: 0.3)` one at a
/// time (`delay`), back all together with `spring(duration: 0.23, bounce: 0)`. The springs add on top of a running one
/// (`LayerMotion`), so a quick pass of the pointer never sends a piece below where it rests. "Allow Animations" off:
/// everything at once.
@MainActor
final class ClutterBoxGlyph {
  /// The glyph's square (its frame is `size` × `size`).
  let layer = StillLayer()
  /// The 24 pt drawing, scaled to the square and 1 pt low in it.
  private let drawing = StillLayer()
  private var layersByID: [String: (shape: StillShapeLayer, mask: StillShapeLayer?)] = [:]
  /// The parts out of the box now.
  private var raised: Set<String> = []
  private var opening: [DispatchWorkItem] = []
  private(set) var isOpen = false
  private var size: CGFloat = 0

  init() {
    drawing.anchorPoint = .zero
    drawing.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
    layer.addSublayer(drawing)
    // Front to back, each part's container holding the parts behind it under its halo's mask.
    var host: CALayer = drawing
    for part in Self.parts.reversed() {
      let shape = StillShapeLayer()
      shape.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
      shape.anchorPoint = CGPoint(x: part.motion.pivot.x / 24, y: part.motion.pivot.y / 24)
      shape.position = part.motion.pivot
      let filled = CGMutablePath()
      filled.addPath(part.body)
      if let holes = part.holes { filled.addPath(holes) }
      shape.path = filled
      shape.fillRule = .evenOdd
      var mask: StillShapeLayer?
      if part.id != Self.parts.first?.id {
        // What's behind this part: in a container masked by everything but this part's outline grown by 1 pt.
        let behind = StillLayer()
        behind.anchorPoint = .zero
        behind.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        behind.position = .zero
        let m = StillShapeLayer()
        m.bounds = shape.bounds
        m.anchorPoint = shape.anchorPoint
        m.position = shape.position
        let cover = CGMutablePath()
        // Wide enough past the drawing that the mask, turned and moved with its part, still covers it all.
        cover.addRect(CGRect(x: -24, y: -24, width: 72, height: 72))
        cover.addPath(Self.halo(part.body))
        m.path = cover
        m.fillRule = .evenOdd
        m.fillColor = NSColor.black.cgColor
        behind.mask = m
        host.addSublayer(behind)
        host.addSublayer(shape)
        host = behind
        mask = m
      } else {
        host.addSublayer(shape)
      }
      layersByID[part.id] = (shape, mask)
    }
  }

  /// Its frame (in the layer it's in), size and color.
  func place(_ frame: CGRect, color: NSColor, appearance: NSAppearance) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.frame = frame
    // Its sublayers top-down, as the drawing is (whichever way the view it's in runs), read from the view tree:
    // `contentsAreFlipped()` is only right once AppKit has flipped the view's layer in its window, so a box placed
    // before that would stay upside down.
    if !Shadow.runsDown(layer) { layer.isGeometryFlipped.toggle() }
    size = min(frame.width, frame.height)
    let scale = size / 24
    drawing.position = CGPoint(x: 0, y: scale)
    drawing.transform = CATransform3DMakeScale(scale, scale, 1)
    let ink = color.cgColor(in: appearance)
    for entry in layersByID.values { entry.shape.fillColor = ink }
    CATransaction.commit()
  }

  /// Lid up and clutter hopped (`open`), or back in the box.
  func set(open: Bool) {
    guard open != isOpen else { return }
    isOpen = open
    for work in opening { work.cancel() }
    opening = []
    guard open else {
      // Back in all together; a piece still waiting its turn just never comes out.
      for id in raised { move(id, up: false) }
      raised = []
      return
    }
    // Out a piece at a time; all at once when nothing animates ("Allow Animations" off).
    guard AnimationPolicy.app.enabled else {
      for part in Self.parts where part.motion != .still && !raised.contains(part.id) {
        raised.insert(part.id)
        move(part.id, up: true)
      }
      return
    }
    for part in Self.parts where part.motion != .still {
      let id = part.id
      let work = DispatchWorkItem { [weak self] in self?.raise(id) }
      opening.append(work)
      if part.delay > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + part.delay, execute: work)
      } else {
        work.perform()
      }
    }
  }

  /// Its turn come: part `id` out, unless the box closed meanwhile.
  private func raise(_ id: String) {
    guard isOpen, !raised.contains(id) else { return }
    raised.insert(id)
    move(id, up: true)
  }

  /// One part (and the mask it lays over the parts behind it) to its place, open or at rest.
  private func move(_ id: String, up: Bool) {
    guard let part = Self.parts.first(where: { $0.id == id }), let layers = layersByID[id] else { return }
    let motion = part.motion
    let p: CGFloat = up ? 1 : 0
    // Through the policy, so at the app's length (`Motion`); the stagger (`part.delay`) stays as designed.
    let animation = AnimationPolicy.app(up ? .spring(duration: part.duration, bounce: 0.3) : .spring(duration: 0.23, bounce: 0))
    for l in [layers.shape, layers.mask].compactMap({ $0 }) {
      LayerMotion.set(l, "transform.rotation.z", to: motion.degrees * p * .pi / 180, animation: animation)
      LayerMotion.set(l, "transform.translation.x", to: motion.dx * p, animation: animation)
      LayerMotion.set(l, "transform.translation.y", to: motion.dy * p, animation: animation)
    }
  }

  // MARK: The drawing

  struct Motion: Equatable {
    var dx: CGFloat
    var dy: CGFloat
    var degrees: CGFloat
    var pivot: CGPoint
    static let still = Motion(dx: 0, dy: 0, degrees: 0, pivot: .zero)
  }

  struct Part {
    let id: String
    /// The part's outline, in the 24 pt drawing.
    let body: CGPath
    /// Holes cut through it (even-odd), which its halo leaves alone.
    var holes: CGPath? = nil
    let motion: Motion
    let delay: Double
    var duration: Double = 0.38
  }

  /// Back to front: the clutter, the lid on top of it, the box in front of everything.
  static let parts: [Part] = [
    Part(id: "page", body: roundedRect(center: CGPoint(x: 15, y: 9.2), width: 4, height: 3.6, radius: 0.8, degrees: 18),
         motion: Motion(dx: 0.3, dy: -1.4, degrees: 10, pivot: CGPoint(x: 15, y: 9.2)), delay: 0.06),
    Part(id: "pencil", body: pencil, motion: Motion(dx: 0, dy: -1.6, degrees: 8, pivot: CGPoint(x: 11.5, y: 8.9)), delay: 0.10),
    Part(id: "ball", body: CGPath(ellipseIn: CGRect(x: 6.3, y: 8.1, width: 3, height: 3), transform: nil),
         motion: Motion(dx: -0.2, dy: -1.8, degrees: 0, pivot: CGPoint(x: 7.8, y: 9.6)), delay: 0.14),
    // Hinged at its left end; it tips up 6° more and lifts 1.3 pt as the pile pushes it.
    Part(id: "lid", body: lid, motion: Motion(dx: 0, dy: -1.3, degrees: -6, pivot: CGPoint(x: 4.4, y: 7.4)), delay: 0, duration: 0.42),
    Part(id: "box", body: boxOutline, holes: boxSlot, motion: .still, delay: 0),
  ]

  /// The outline grown by 1 pt all round: the outline filled and stroked 2 pt wide, round joins.
  private static func halo(_ body: CGPath) -> CGPath {
    body.union(body.copy(strokingWithWidth: 2, lineCap: .butt, lineJoin: .round, miterLimit: 10))
  }

  private static func rotation(_ degrees: CGFloat, about pivot: CGPoint) -> CGAffineTransform {
    CGAffineTransform(translationX: -pivot.x, y: -pivot.y)
      .concatenating(CGAffineTransform(rotationAngle: degrees * .pi / 180))
      .concatenating(CGAffineTransform(translationX: pivot.x, y: pivot.y))
  }

  private static func turned(_ path: CGPath, _ degrees: CGFloat, about pivot: CGPoint) -> CGPath {
    var t = rotation(degrees, about: pivot)
    return path.copy(using: &t) ?? path
  }

  /// A continuous rounded rectangle turned `degrees` about its center (SwiftUI's path also where the radius is half the
  /// short side: the pencil, the lid, the slot).
  private static func roundedRect(center: CGPoint, width: CGFloat, height: CGFloat, radius: CGFloat, degrees: CGFloat) -> CGPath {
    let rect = CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
    return turned(Shapes.continuousAsSwiftUI(rect, radius: radius), degrees, about: center)
  }

  /// A capsule from (10.6, 10.4) up to (12.4, 7.4), 1.7 pt thick.
  private static var pencil: CGPath {
    let from = CGPoint(x: 10.6, y: 10.4), to = CGPoint(x: 12.4, y: 7.4), thickness: CGFloat = 1.7
    let length = hypot(to.x - from.x, to.y - from.y) + thickness
    let degrees = atan2(to.y - from.y, to.x - from.x) * 180 / .pi
    return roundedRect(center: CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2), width: length, height: thickness,
                       radius: thickness / 2, degrees: degrees)
  }

  /// A bar 15.6 × 2.1 pt from its hinge at (4.4, 7.4), tipped 9° up off the pile.
  private static var lid: CGPath {
    turned(Shapes.continuousAsSwiftUI(CGRect(x: 4.4, y: 5.3, width: 15.6, height: 2.1), radius: 1.05), -9, about: CGPoint(x: 4.4, y: 7.4))
  }

  /// The box: square-ish top corners, round bottom ones.
  private static var boxOutline: CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 6.2, y: 11))
    p.addLine(to: CGPoint(x: 17.8, y: 11))
    p.addQuadCurve(to: CGPoint(x: 19, y: 12.2), control: CGPoint(x: 19, y: 11))
    p.addArc(tangent1End: CGPoint(x: 19, y: 20), tangent2End: CGPoint(x: 5, y: 20), radius: 3.5)
    p.addArc(tangent1End: CGPoint(x: 5, y: 20), tangent2End: CGPoint(x: 5, y: 11), radius: 3.5)
    p.addLine(to: CGPoint(x: 5, y: 12.2))
    p.addQuadCurve(to: CGPoint(x: 6.2, y: 11), control: CGPoint(x: 5, y: 11))
    p.closeSubpath()
    return p
  }

  /// The box's handle slot.
  private static var boxSlot: CGPath {
    Shapes.continuousAsSwiftUI(CGRect(x: 9.55, y: 13.1, width: 4.9, height: 1.7), radius: 0.85)
  }
}
