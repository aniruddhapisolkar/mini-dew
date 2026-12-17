import AppKit
import DewCore
import QuartzCore

// What a Tips card leaves in the main window, under its panel (UI/Hints/HintSpotlight.swift and TourFinale.swift, in
// Core Animation): the card's shadow, the control lit with the rows' tint (a hint card) or circled by hand with the
// agents' marker arrow from the card to it (a tour card), and the walkthrough's band of light at its end. In the window,
// not the panel: a panel reaching from the card to its control would take the clicks meant for the sidebar between them,
// and here they sit under modals by themselves. None of it takes clicks.
//
// In this order: the card lands, the circle draws round, then the line draws out of the card and its head arrives on
// the circle, one
// stroke at a time. Calm: one pass, no pulse. With Reduce Motion or animations off they fade in, already whole.

/// The marker's sizes and paths (`HintMarker`): the agents' arrow, from where the placement's line leaves the card to the
/// hand-drawn circle round the control.
enum HintMarker {
  static let width: CGFloat = 4
  /// How much further a tour card sits from its control with the marker, so the line has room to travel.
  static let room: CGFloat = 56
  /// How much lower than level a card beside its control sits, so the line swooshes.
  static let drop: CGFloat = 48
  static let headLength: CGFloat = 11
  /// Each side of the head off the line, radians.
  static let spread: CGFloat = 0.5

  struct Arrow: Equatable {
    var start, control1, control2, neck, end: CGPoint
    /// The direction it arrives in, radians: for the head.
    var angle: CGFloat
  }

  static func arrow(_ line: HintLine, landingOn circle: HandCircle) -> Arrow {
    let start = line.start
    let out: CGVector = line.horizontal ? CGVector(dx: line.end.x >= start.x ? 1 : -1, dy: 0)
      : CGVector(dx: 0, dy: line.end.y >= start.y ? 1 : -1)
    let back = CGVector(dx: -out.dx, dy: -out.dy)
    let reach = circle.reach + 5
    let end = line.horizontal
      ? CGPoint(x: circle.center.x + back.dx * (circle.halfWidth(right: back.dx > 0) + reach),
                y: min(max(line.end.y, circle.center.y - circle.ry * 0.4), circle.center.y + circle.ry * 0.4))
      : CGPoint(x: min(max(line.end.x, circle.center.x - circle.rx * 0.4), circle.center.x + circle.rx * 0.4), y: circle.center.y + back.dy * (circle.ry + reach))
    let length = max(1, hypot(end.x - start.x, end.y - start.y))
    let neckLength = min(AgentPointingLayout.arrowNeck, length * 0.2)
    let neck = CGPoint(x: end.x + back.dx * neckLength, y: end.y + back.dy * neckLength)
    let rest = length - neckLength
    return Arrow(start: start,
                 control1: CGPoint(x: start.x + out.dx * rest * 0.45, y: start.y + out.dy * rest * 0.45),
                 control2: CGPoint(x: neck.x + back.dx * rest * 0.4, y: neck.y + back.dy * rest * 0.4),
                 neck: neck, end: end, angle: atan2(out.dy, out.dx))
  }

  /// The swoosh to its neck, then straight on to where the head is.
  static func line(_ arrow: Arrow) -> CGPath {
    let p = CGMutablePath()
    p.move(to: arrow.start)
    p.addCurve(to: arrow.neck, control1: arrow.control1, control2: arrow.control2)
    p.addLine(to: arrow.end)
    return p
  }

  /// The head's two strokes, each from the tip back out, in the order a pen draws them.
  static func wings(_ arrow: Arrow) -> (CGPath, CGPath) {
    let (end, angle) = (arrow.end, arrow.angle)
    func wing(_ side: CGFloat) -> CGPath {
      let p = CGMutablePath()
      p.move(to: end)
      p.addLine(to: CGPoint(x: end.x - headLength * cos(angle + side * spread), y: end.y - headLength * sin(angle + side * spread)))
      return p
    }
    return (wing(-1), wing(1))
  }
}

/// A control circled by hand with the marker (`HandCircle`): one smooth, slightly egg-shaped oval, a touch fuller to
/// the left, that holds the whole control; the pen starts thin a little inside, at the top left, swells as it joins the
/// oval, goes round, and runs on over its start along the outside, thinning out.
struct HandCircle {
  static let width: CGFloat = 3.5
  let center: CGPoint
  let rx: CGFloat
  let ry: CGFloat
  /// How far past `rx` / `ry` the stroke reaches.
  let reach: CGFloat
  private let roundness: CGFloat
  private let inset: CGFloat
  private static let turns: CGFloat = 1.12
  private static let begin: CGFloat = -.pi / 2 - 0.7
  private static let merge: CGFloat = 0.2
  private static let egg: CGFloat = 0.04
  private static let tilt: CGFloat = -0.012

  /// - Parameter hug: a big block (the open workspace list): a squarer oval close round it, not a round one that runs
  ///   over the title above it and out of the sidebar.
  init(around rect: CGRect, within bounds: CGRect, hug: Bool = false) {
    let (w, h) = (rect.width / 2, rect.height / 2)
    let wide = rect.width > rect.height * 2.2
    roundness = hug ? 6 : wide ? 2.6 : 2
    var rx = hug ? w + 16 : wide ? w + max(10, rect.width * 0.08) : w + max(6, rect.width * 0.2)
    let margin = 3 + Self.width / 2 + rx * Self.egg
    var midX = rect.midX
    let overLeft = (bounds.minX + margin) - (midX - rx), overRight = (midX + rx) - (bounds.maxX - margin)
    if overLeft > 0 { rx -= overLeft / 2; midX += overLeft / 2 }
    if overRight > 0 { rx -= overRight / 2; midX -= overRight / 2 }
    var ry = hug ? h + 10 : wide ? h + max(8, rect.height * 0.3) : h + max(6, rect.height * 0.2)
    if wide && !hug {
      let across = pow(min(w / max(rx, 1), 0.97), roundness)
      ry = min(max(h / pow(max(0.05, 0.94 - across), 1 / roundness), h + 4), h + 5)
    }
    let vMargin = 3 + Self.width / 2
    var midY = rect.midY
    let overTop = (bounds.minY + vMargin) - (midY - ry), overBottom = (midY + ry) - (bounds.maxY - vMargin)
    if overTop > 0 { ry -= overTop / 2; midY += overTop / 2 }
    if overBottom > 0 { ry -= overBottom / 2; midY -= overBottom / 2 }
    ry = max(ry, h + 3)
    midY = min(max(midY, bounds.minY + vMargin + ry), bounds.maxY - vMargin - ry)
    center = CGPoint(x: midX, y: midY)
    self.rx = rx
    self.ry = ry
    inset = min(max(rx, ry) * 0.05, 4.5)
    reach = Self.width / 2
  }

  /// How far the oval reaches to the right or the left of its middle (it is a little fuller to the left).
  func halfWidth(right: Bool) -> CGFloat { rx * (right ? 1 - Self.egg : 1 + Self.egg) }

  /// The stroke as points, with how far along it each is (0…1).
  func samples() -> [(point: CGPoint, along: CGFloat)] {
    let steps = max(200, Int((rx + ry) * 2.4 * Self.turns))
    return (0...steps).map { i in
      let f = CGFloat(i) / CGFloat(steps)
      let t = Self.begin + f * Self.turns * 2 * .pi
      let out = -inset * (1 - Self.smoothstep(0, Self.merge, f))
      let (c, s) = (cos(t), sin(t))
      let x = (rx * (c < 0 ? 1 + Self.egg : 1 - Self.egg) + out) * copysign(pow(abs(c), 2 / roundness), c)
      let y = (ry + out) * copysign(pow(abs(s), 2 / roundness), s)
      return (CGPoint(x: center.x + x * cos(Self.tilt) - y * sin(Self.tilt), y: center.y + x * sin(Self.tilt) + y * cos(Self.tilt)), f)
    }
  }

  /// How thick the pen is at `along`, as a share of `width`: thin as it starts, full, thinning out at the end.
  static func pressure(_ along: CGFloat) -> CGFloat {
    min(1, 0.25 + 0.75 * smoothstep(0, 0.14, along)) * min(1, 0.35 + 0.65 * (1 - smoothstep(0.93, 1, along)))
  }

  static func smoothstep(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat {
    let t = min(max((x - a) / (b - a), 0), 1)
    return t * t * (3 - 2 * t)
  }

  /// The stroke in pieces, each as thick as the pen is there (`HandCircleStroke.pieces`): the thin ends in short pieces,
  /// the full middle in one.
  func pieces() -> [(points: [CGPoint], along: [CGFloat], width: CGFloat)] {
    let samples = samples()
    var pieces: [(points: [CGPoint], along: [CGFloat], width: CGFloat)] = []
    var start = 0
    while start < samples.count - 1 {
      let pressure = Self.pressure(samples[start].along)
      var end = start + 1
      while end < samples.count - 1, abs(Self.pressure(samples[end].along) - pressure) < 0.06 { end += 1 }
      let range = start...end
      pieces.append((range.map { samples[$0].point }, range.map { samples[$0].along },
                     Self.width * Self.pressure(samples[(start + end) / 2].along)))
      start = end
    }
    return pieces
  }
}

/// When the circle and line start to draw (`HintConnectorTiming`).
@MainActor
enum HintConnectorTiming {
  /// After a card comes in: once it has settled.
  static let lead: Duration = .milliseconds(Int((0.03 + HintStageMotion.settleTime + 0.08) * 1000))
  /// After the tour's card has glided to the next step: it has landed already, so a breath.
  static let afterGlide: Duration = .milliseconds(80)
}

/// The in-window layer (`HintSpotlightLayer`): told by its presenter when the card, its place or its stage changed.
@MainActor
final class HintSpotlightView: NSView {
  weak var presenter: HintPresenter?
  weak var app: AppState?
  private let cardShadow = StillLayer()
  private let plate = CAShapeLayer()
  /// The circle and the arrow, drawn afresh for each card (`connectorSerial`), as one group with its soft shadow.
  private var connector: CALayer?
  private var drawnSerial = -1
  private var drawn = false
  private var drawTask: Task<Void, Never>?
  private var shownPlacement: HintPlacement?
  private var shownContent: HintPresenter.Content?
  private var sweepLayer: CAGradientLayer?
  /// The card's shadow is out while the tour's card holds for the next step or glides there.
  private var shadowAway = false
  /// Told whenever the spotlight starts or stops drawing (a card shadow/connector or the finale sweep).
  var onActiveChanged: ((Bool) -> Void)?
  var isActiveDrawing: Bool { shownContent != nil || sweepLayer != nil }

  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = false
    for sub in [cardShadow, plate] as [CALayer] {
      sub.opacity = 0
      layer?.addSublayer(sub)
    }
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    shownPlacement = nil
    sync(animated: false)
  }

  private var moves: Bool { AnimationPolicy.app.enabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

  /// Follows the presenter: the shadow under the card (its stage's motion with it), the lit control, the circle and arrow.
  func sync(animated: Bool) {
    guard let presenter, let app, let content = presenter.content, let placement = presenter.placement else {
      clear()
      return
    }
    onActiveChanged?(true)
    let palette = app.palette
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let scale = window?.backingScaleFactor ?? 2
    let stage = presenter.stage
    // While the tour's card waits for the next step or is on its way there, its shadow steps out (a 0.15 s ease-out);
    // it comes back, made afresh, where the card has landed, so it never travels on a clock of its own and trails the
    // card as a ghost.
    let away = presenter.holding || presenter.gliding
    // The card's shadow.
    if !away, placement != shownPlacement || content.isTour != shownContent?.isTour {
      let reach = HintCardShadowMetrics.reach
      let shape = HintCardShape(side: placement.side, tip: placement.tip)
      cardShadow.contents = HintArt.cardShadow(size: placement.card.size, shape: shape, dark: dark, soft: content.isTour && dark, scale: scale)
      cardShadow.contentsScale = scale
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      cardShadow.transform = CATransform3DIdentity
      cardShadow.frame = placement.card.insetBy(dx: -reach, dy: -reach)
      CATransaction.commit()
    }
    if away {
      shadowAway = true
      // motion: the shadow steps out while the card holds and glides to the next step
      LayerMotion.set(cardShadow, "opacity", to: 0, animation: animated ? .easeOut(duration: 0.15) : nil, gated: false)
    } else if shadowAway {
      shadowAway = false
      // motion: the shadow fades back in under the card once it has landed
      LayerMotion.set(cardShadow, "opacity", to: stage == .shown || stage == .mastered ? 1 : 0,
                          animation: animated ? .easeOut(duration: 0.15) : nil, gated: false)
    } else {
      stageShadow(stage, placement: placement, animated: animated)
    }
    // The control lit like a selected row (a hint card): comes and goes with the card.
    if let target = placement.target, let fill = placement.plate {
      plate.isHidden = false
      plate.frame = bounds
      plate.path = Shapes.continuousAsSwiftUI(target, radius: min(placement.targetRadius, target.height / 2))
      plate.fillColor = content.color(palette).opacity(fill).cgColor(in: appearance)
      // motion: the tip cards' timing is hand-tuned (card, then circle, then arrow), and paced by the tour's own waits
      LayerMotion.set(plate, "opacity", to: stage == .shown || stage == .mastered ? 1 : 0,
                          animation: animated ? .easeOut(duration: 0.2) : nil, gated: false)
    } else {
      plate.isHidden = true
    }
    // The circle and the arrow (a tour card); a hint card's line and ring are the clean thin ones (`HintConnector`'s
    // `thin: !content.isTour`: a 1.5 pt line and a ring concentric with the control, never the marker).
    let thin = !content.isTour || HintLook.line != .marker
    let marks = thin ? placement.line != nil || placement.target != nil : placement.line != nil && placement.target != nil
    // (Not while the card waits for the window or is on its way to the next step: they draw once it has landed.)
    if placement.plate == nil, marks, !away {
      let color = content.color(palette)
      func build(keepsProgress: Bool) {
        if thin {
          buildThinConnector(line: placement.line, target: placement.target, radius: placement.targetRadius, color: color,
                             appearance: appearance, keepsProgress: keepsProgress)
        } else if let line = placement.line, let target = placement.target {
          // The open workspace list is a tall block: the circle hugs it.
          let hug: Bool = { if case .tour(let model) = content { return model.anchor == .workspaceRow && model.rowOpen && WorkspaceRowLayout.shared.isList }; return false }()
          buildConnector(line: line, target: target, color: color, appearance: appearance, dark: dark, hug: hug, keepsProgress: keepsProgress)
        }
      }
      if presenter.connectorSerial != drawnSerial {
        drawnSerial = presenter.connectorSerial
        build(keepsProgress: false)
      } else if placement != shownPlacement || color != shownContent?.color(palette) {
        // The card moved (a resize, the sidebar): its circle and arrow follow at once, as drawn as they were.
        build(keepsProgress: true)
      }
      let done: Bool = { if case .tour(let model) = content { return model.result != nil }; return false }()
      if let connector {
        let showing: CGFloat = stage == .shown && (drawn || moves) && !done ? 1 : 0
        // motion: a step's circle and arrow leave as its result shows, quicker than the card's own exit
        let curve: Animation? = !animated ? nil : done ? .easeOut(duration: 0.15) : .easeOut(duration: moves ? 0.16 : 0.22)
        // motion: the tip cards' timing is hand-tuned (card, then circle, then arrow), and paced by the tour's own waits
        LayerMotion.set(connector, "opacity", to: showing, animation: curve, gated: false)
      }
    } else {
      removeConnector()
    }
    // (Away, nothing is drawn for this place: where the card lands, the shadow is made afresh.)
    shownPlacement = away ? nil : placement
    shownContent = content
  }

  /// The shadow follows the card's stage (`HintStageEffect` with `fadesIn`): it fades in as the fill does, and scales
  /// about the card's tip with it.
  private func stageShadow(_ stage: HintStage, placement: HintPlacement, animated: Bool) {
    let moving = animated && moves
    var scale: CGFloat = 1
    switch stage {
    case .hidden: scale = moves ? HintCardMetrics.settleScale : 1
    case .leaving: scale = moving ? 0.97 : 1
    case .home: scale = moving ? 0.2 : 1
    case .shown, .mastered: scale = 1
    }
    let gone = stage == .leaving || stage == .home
    let opacity: CGFloat = stage == .hidden || gone ? 0 : 1
    let curve = animated ? HintStageMotion.animation(to: stage) : nil
    let fade: Animation? = animated ? (stage == .shown ? AnimationPolicy.app(.easeOut(duration: HintStageMotion.appearTime)) : curve) : nil
    // motion: the tip cards' timing is hand-tuned (card, then circle, then arrow), and paced by the tour's own waits
    LayerMotion.set(cardShadow, "opacity", to: opacity, animation: fade, gated: false)
    // About the card's tip, in the shadow's picture (the card sits `reach` inside it).
    let reach = HintCardShadowMetrics.reach
    let about = stage == .leaving ? CGPoint(x: 0.5, y: 0.5) : placement.home
    let size = cardShadow.bounds.size
    let point = CGPoint(x: reach + about.x * placement.card.width, y: reach + about.y * placement.card.height)
    let flipped = cardShadow.contentsAreFlipped()
    let dx = point.x - cardShadow.anchorPoint.x * size.width
    let dy = (flipped ? point.y : size.height - point.y) - cardShadow.anchorPoint.y * size.height
    var t = CATransform3DMakeTranslation(dx, dy, 0)
    t = CATransform3DScale(t, scale, scale, 1)
    t = CATransform3DTranslate(t, -dx, -dy, 0)
    // motion: the same
    LayerMotion.replace(cardShadow, "transform", to: NSValue(caTransform3D: scale == 1 ? CATransform3DIdentity : t), animation: curve, gated: false)
  }

  private func clear() {
    shadowAway = false
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    cardShadow.removeAllAnimations()
    cardShadow.opacity = 0
    plate.removeAllAnimations()
    plate.opacity = 0
    CATransaction.commit()
    removeConnector()
    shownPlacement = nil
    shownContent = nil
    onActiveChanged?(sweepLayer != nil)
  }

  private func removeConnector() {
    drawTask?.cancel()
    drawTask = nil
    connector?.removeFromSuperlayer()
    connector = nil
    drawnSerial = -1
    drawn = false
  }

  // MARK: The circle and the arrow

  /// The line takes 0.3 s; the circle before it, 0.45 s (a hand takes a little longer round a circle than a machine round
  /// a ring), each stroke of the head 0.07 s. They start after the presenter's `connectorLead` (`HintConnectorTiming`).
  private static let lineTime = 0.3, overlap = 0.06, circleTime = 0.45, wingTime = 0.07

  /// The group: the circle's pieces, the line and the head's two strokes, at 90 % with the marker's soft shadow; drawn
  /// in after `lead` (or whole, `keepsProgress`, where it already was).
  private func buildConnector(line: HintLine, target: CGRect, color: NSColor, appearance: NSAppearance, dark: Bool, hug: Bool = false,
                              keepsProgress: Bool = false) {
    let wasDrawn = keepsProgress && drawn
    let opacity = connector?.opacity ?? 0
    connector?.removeFromSuperlayer()
    drawTask?.cancel()
    let group = CALayer()
    group.frame = bounds
    group.allowsGroupOpacity = true
    group.opacity = keepsProgress ? opacity : 0
    group.shadowColor = NSColor.black.cgColor
    group.shadowOpacity = Float(dark ? 0.4 : 0.16)
    group.shadowRadius = 1.5
    let ink = color.cgColor(in: appearance)
    let circle = HandCircle(around: target, within: bounds, hug: hug)
    let arrow = HintMarker.arrow(line, landingOn: circle)
    var circlePieces: [(CAShapeLayer, [CGFloat], [CGFloat])] = []
    for piece in circle.pieces() {
      let shape = CAShapeLayer()
      let path = CGMutablePath()
      path.addLines(between: piece.points)
      shape.path = path
      shape.fillColor = nil
      shape.strokeColor = ink
      shape.lineWidth = piece.width
      shape.lineCap = .round
      shape.lineJoin = .round
      shape.strokeEnd = wasDrawn ? 1 : 0
      // How far along its own length each of its points is, for the pen's pace.
      var lengths: [CGFloat] = [0]
      for i in 1..<piece.points.count {
        lengths.append(lengths[i - 1] + hypot(piece.points[i].x - piece.points[i - 1].x, piece.points[i].y - piece.points[i - 1].y))
      }
      let total = max(lengths.last ?? 1, 0.0001)
      circlePieces.append((shape, piece.along, lengths.map { $0 / total }))
      group.addSublayer(shape)
    }
    func stroke(_ path: CGPath) -> CAShapeLayer {
      let shape = CAShapeLayer()
      shape.path = path
      shape.fillColor = nil
      shape.strokeColor = ink
      shape.lineWidth = HintMarker.width
      shape.lineCap = .round
      shape.lineJoin = .round
      shape.strokeEnd = wasDrawn ? 1 : 0
      group.addSublayer(shape)
      return shape
    }
    let lineLayer = stroke(HintMarker.line(arrow))
    let (first, second) = HintMarker.wings(arrow)
    let wing1 = stroke(first), wing2 = stroke(second)
    layer?.addSublayer(group)
    Shadow.setOffset(down: 0.5, on: group)
    connector = group
    guard !wasDrawn else { return }
    drawn = false
    let moves = self.moves
    let lead = presenter?.connectorLead ?? HintConnectorTiming.lead
    drawTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: moves ? lead : .milliseconds(120))
      guard let self, !Task.isCancelled, self.connector === group else { return }
      self.drawn = true
      let all = [lineLayer, wing1, wing2] + circlePieces.map { $0.0 }
      guard moves else {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shape in all { shape.strokeEnd = 1 }
        CATransaction.commit()
        // (Whole, faded in: `.animation(moves ? nil : .easeOut(duration: 0.22), value: drawn)`.)
        self.sync(animated: true)
        return
      }
      self.sync(animated: true)
      // On the connector's clock (Slow motion slows the window's, `DeveloperSpeed`).
      let now = group.convertTime(CACurrentMediaTime(), from: nil)
      let speed = Motion.duration(1) > 0 ? 1 / Motion.duration(1) : 1
      // The circle: 0 → 1 along the whole stroke on an ease-in-out, each piece drawing its share.
      for (shape, along, share) in circlePieces {
        shape.strokeEnd = 1
        shape.add(Self.circleAnimation(along: along, share: share, begin: now, speed: speed), forKey: "draw")
      }
      let afterCircle = Self.circleTime - Self.overlap
      func draw(_ shape: CAShapeLayer, delay: Double, duration: Double) {
        shape.strokeEnd = 1
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = 0
        animation.toValue = 1
        animation.duration = duration  // motion: the marker's strokes, hand-tuned, at the app's length through `speed`
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0, 0, 0.58, 1)
        animation.beginTime = now + delay / speed  // motion: the designed delay at the app's length through `speed`
        animation.speed = Float(speed)
        animation.fillMode = .backwards
        shape.add(animation, forKey: "draw")
      }
      draw(lineLayer, delay: afterCircle, duration: Self.lineTime)
      draw(wing1, delay: afterCircle + Self.lineTime, duration: Self.wingTime)
      draw(wing2, delay: afterCircle + Self.lineTime + Self.wingTime, duration: Self.wingTime)
    }
  }

  // MARK: The thin line and ring

  /// A hint card's connector (`HintConnector` with `thin`): the line (`HintLineShape`) in the color, 1.5 pt with round
  /// ends, drawn out of the card over 0.3 s; then the ring round the control (`HintRingShape`, `HintLook.ringWidth`),
  /// concentric with it, drawn both ways from where the line meets it over 0.22 s, starting 0.06 s before the line ends.
  /// No shadow. Whole and faded in with Reduce Motion or animations off.
  private func buildThinConnector(line: HintLine?, target: CGRect?, radius: CGFloat, color: NSColor, appearance: NSAppearance,
                                  keepsProgress: Bool) {
    let wasDrawn = keepsProgress && drawn
    let opacity = connector?.opacity ?? 0
    connector?.removeFromSuperlayer()
    drawTask?.cancel()
    let group = CALayer()
    group.frame = bounds
    group.allowsGroupOpacity = true
    group.opacity = keepsProgress ? opacity : 0
    let ink = color.cgColor(in: appearance)
    var lineLayer: CAShapeLayer?
    if let line {
      let shape = CAShapeLayer()
      shape.path = Self.linePath(line)
      shape.fillColor = nil
      shape.strokeColor = color.opacity(HintLook.lineOpacity).cgColor(in: appearance)
      shape.lineWidth = 1.5
      shape.lineCap = .round
      shape.lineJoin = .round
      shape.strokeEnd = wasDrawn ? 1 : 0
      group.addSublayer(shape)
      lineLayer = shape
    }
    var ringLayer: CAShapeLayer?
    if let target {
      let r = min(radius, target.height / 2, target.width / 2)
      if HintLook.ringFill {
        // A breath of the color inside, as the ring closes.
        let fill = CAShapeLayer()
        fill.path = Shapes.continuousAsSwiftUI(target, radius: r)
        fill.fillColor = color.opacity(0.08).cgColor(in: appearance)
        group.addSublayer(fill)
      }
      // The ring as a line of points starting opposite where the line meets it, so its drawn part (centered on 0.5)
      // grows both ways from the meeting point.
      let from = line?.end ?? CGPoint(x: target.minX, y: target.midY)
      let shape = CAShapeLayer()
      shape.path = Self.ringPath(target, radius: r, from: from)
      shape.fillColor = nil
      shape.strokeColor = ink
      shape.lineWidth = HintLook.ringWidth
      shape.lineCap = .round
      shape.lineJoin = .round
      shape.strokeStart = wasDrawn ? 0 : 0.5
      shape.strokeEnd = wasDrawn ? 1 : 0.5
      group.addSublayer(shape)
      ringLayer = shape
    }
    layer?.addSublayer(group)
    connector = group
    guard !wasDrawn else { return }
    drawn = false
    let moves = self.moves
    let lead = presenter?.connectorLead ?? HintConnectorTiming.lead
    let hasLine = line != nil
    drawTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: moves ? lead : .milliseconds(120))
      guard let self, !Task.isCancelled, self.connector === group else { return }
      self.drawn = true
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      lineLayer?.strokeEnd = 1
      ringLayer?.strokeStart = 0
      ringLayer?.strokeEnd = 1
      CATransaction.commit()
      self.sync(animated: true)
      guard moves else { return }
      // On the connector's clock (Slow motion slows the window's, `DeveloperSpeed`).
      let now = group.convertTime(CACurrentMediaTime(), from: nil)
      let speed = Motion.duration(1) > 0 ? 1 / Motion.duration(1) : 1
      let easeInOut = CAMediaTimingFunction(name: .easeInEaseOut)
      func draw(_ shape: CAShapeLayer, _ key: String, from: CGFloat, to: CGFloat, delay: Double, duration: Double) {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration  // motion: a hint's thin line and ring (`HintConnector`), at the app's length through `speed`
        animation.timingFunction = easeInOut
        animation.beginTime = now + delay / speed  // motion: the designed delay at the app's length through `speed`
        animation.speed = Float(speed)
        animation.fillMode = .backwards
        shape.add(animation, forKey: key)
      }
      if let lineLayer { draw(lineLayer, "strokeEnd", from: 0, to: 1, delay: 0, duration: Self.lineTime) }
      if let ringLayer {
        let delay = hasLine ? Self.lineTime - Self.overlap : 0
        draw(ringLayer, "strokeStart", from: 0.5, to: 0, delay: delay, duration: Self.ringTime)
        draw(ringLayer, "strokeEnd", from: 0.5, to: 1, delay: delay, duration: Self.ringTime)
      }
    }
  }

  private static let ringTime = 0.22

  /// The line (`HintLineShape`, `HintLook.route`'s default "corners"): straight when the card's edge and the control are
  /// level, else out from the card, a rounded corner, across (at `bend` when given), a rounded corner, and in to the ring.
  static func linePath(_ line: HintLine) -> CGPath {
    let path = CGMutablePath()
    let a = line.start, b = line.end
    let dx = b.x - a.x, dy = b.y - a.y
    path.move(to: a)
    let turn = line.horizontal ? abs(dy) : abs(dx)
    let r = min(HintCardMetrics.lineCorner, abs(dx) / 2, abs(dy) / 2)
    guard turn >= 1 else {
      path.addLine(to: b)
      return path
    }
    if HintLook.route == .curve {
      if line.horizontal {
        path.addCurve(to: b, control1: CGPoint(x: a.x + dx * 0.55, y: a.y), control2: CGPoint(x: b.x - dx * 0.55, y: b.y))
      } else {
        path.addCurve(to: b, control1: CGPoint(x: a.x, y: a.y + dy * 0.55), control2: CGPoint(x: b.x, y: b.y - dy * 0.55))
      }
      return path
    }
    guard r >= 1 else {
      path.addLine(to: b)
      return path
    }
    let sx: CGFloat = dx > 0 ? 1 : -1, sy: CGFloat = dy > 0 ? 1 : -1
    if line.horizontal, let bend = line.bend, abs(b.x - bend) >= 2, abs(a.x - bend) >= 2 {
      let c = min(HintCardMetrics.lineBendCorner, abs(b.x - bend), abs(a.x - bend), abs(dy) / 2)
      path.addLine(to: CGPoint(x: bend - sx * c, y: a.y))
      path.addQuadCurve(to: CGPoint(x: bend, y: a.y + sy * c), control: CGPoint(x: bend, y: a.y))
      path.addLine(to: CGPoint(x: bend, y: b.y - sy * c))
      path.addQuadCurve(to: CGPoint(x: bend + sx * c, y: b.y), control: CGPoint(x: bend, y: b.y))
      path.addLine(to: b)
    } else if line.horizontal {
      let midX = (a.x + b.x) / 2
      path.addLine(to: CGPoint(x: midX - sx * r, y: a.y))
      path.addQuadCurve(to: CGPoint(x: midX, y: a.y + sy * r), control: CGPoint(x: midX, y: a.y))
      path.addLine(to: CGPoint(x: midX, y: b.y - sy * r))
      path.addQuadCurve(to: CGPoint(x: midX + sx * r, y: b.y), control: CGPoint(x: midX, y: b.y))
      path.addLine(to: b)
    } else {
      let midY = (a.y + b.y) / 2
      path.addLine(to: CGPoint(x: a.x, y: midY - sy * r))
      path.addQuadCurve(to: CGPoint(x: a.x + sx * r, y: midY), control: CGPoint(x: a.x, y: midY))
      path.addLine(to: CGPoint(x: b.x - sx * r, y: midY))
      path.addQuadCurve(to: CGPoint(x: b.x, y: midY + sy * r), control: CGPoint(x: b.x, y: midY))
      path.addLine(to: b)
    }
    return path
  }

  /// The control's continuous rounded outline as a closed line of points, starting opposite the point nearest `from`.
  static func ringPath(_ rect: CGRect, radius: CGFloat, from: CGPoint) -> CGPath {
    // The outline's points: its lines as they are, its curves in short steps.
    var points: [CGPoint] = []
    var current = CGPoint.zero, first = CGPoint.zero
    Shapes.continuousAsSwiftUI(rect, radius: radius).applyWithBlock { element in
      let e = element.pointee
      switch e.type {
      case .moveToPoint:
        current = e.points[0]; first = current; points.append(current)
      case .addLineToPoint:
        current = e.points[0]; points.append(current)
      case .addQuadCurveToPoint:
        let c = e.points[0], to = e.points[1]
        for i in 1...12 {
          let t = CGFloat(i) / 12, u = 1 - t
          points.append(CGPoint(x: u * u * current.x + 2 * u * t * c.x + t * t * to.x, y: u * u * current.y + 2 * u * t * c.y + t * t * to.y))
        }
        current = to
      case .addCurveToPoint:
        let c1 = e.points[0], c2 = e.points[1], to = e.points[2]
        for i in 1...12 {
          let t = CGFloat(i) / 12, u = 1 - t
          let x = u * u * u * current.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * to.x
          let y = u * u * u * current.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * to.y
          points.append(CGPoint(x: x, y: y))
        }
        current = to
      case .closeSubpath:
        current = first
      @unknown default:
        break
      }
    }
    if let last = points.last, let head = points.first, hypot(last.x - head.x, last.y - head.y) < 0.01 { points.removeLast() }
    guard points.count > 2 else { return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil) }
    // How far along the outline each point is.
    var along: [CGFloat] = [0]
    for i in 1..<points.count { along.append(along[i - 1] + hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)) }
    let total = along[along.count - 1] + hypot(points[0].x - points[points.count - 1].x, points[0].y - points[points.count - 1].y)
    let nearest = points.indices.min { hypot(points[$0].x - from.x, points[$0].y - from.y) < hypot(points[$1].x - from.x, points[$1].y - from.y) } ?? 0
    // The point half the outline away from the nearest one.
    let opposite = (along[nearest] + total / 2).truncatingRemainder(dividingBy: total)
    let start = along.firstIndex { $0 >= opposite } ?? 0
    let path = CGMutablePath()
    path.move(to: points[start])
    for k in 1...points.count { path.addLine(to: points[(start + k) % points.count]) }
    return path
  }

  /// One piece of the circle drawing in as the pen passes it: the whole stroke's progress runs 0 → 1 on an ease-in-out
  /// over `circleTime`, and this piece's end follows where that progress is along it (by length, as a stroke end is).
  private static func circleAnimation(along: [CGFloat], share: [CGFloat], begin: CFTimeInterval, speed: Double) -> CAAnimation {
    let curve = CAMediaTimingFunction(controlPoints: 0.42, 0, 0.58, 1)
    let steps = 60
    var times: [NSNumber] = [], values: [NSNumber] = []
    for i in 0...steps {
      let t = Double(i) / Double(steps)
      let progress = CGFloat(ease(curve, t))
      var value: CGFloat = 0
      if let first = along.first, let last = along.last {
        if progress <= first { value = 0 } else if progress >= last { value = 1 } else {
          var k = 1
          while k < along.count - 1, along[k] < progress { k += 1 }
          let f = (progress - along[k - 1]) / max(along[k] - along[k - 1], 0.0001)
          value = share[k - 1] + (share[k] - share[k - 1]) * f
        }
      }
      times.append(NSNumber(value: t))
      values.append(NSNumber(value: Double(value)))
    }
    let animation = CAKeyframeAnimation(keyPath: "strokeEnd")
    animation.keyTimes = times
    animation.values = values
    animation.duration = circleTime  // motion: the hand's circle, 0.45 s, at the app's length through `speed`
    animation.calculationMode = .linear
    animation.beginTime = begin  // motion: the caller's start, at the app's length through `speed`
    animation.speed = Float(speed)
    animation.fillMode = .backwards
    return animation
  }

  /// The curve's progress at time `t` (0…1).
  private static func ease(_ curve: CAMediaTimingFunction, _ t: Double) -> Double {
    var c1: [Float] = [0, 0], c2: [Float] = [0, 0]
    curve.getControlPoint(at: 1, values: &c1)
    curve.getControlPoint(at: 2, values: &c2)
    let (x1, y1, x2, y2) = (Double(c1[0]), Double(c1[1]), Double(c2[0]), Double(c2[1]))
    func bezier(_ s: Double, _ a: Double, _ b: Double) -> Double { 3 * a * s * (1 - s) * (1 - s) + 3 * b * s * s * (1 - s) + s * s * s }
    var low = 0.0, high = 1.0
    for _ in 0..<30 {
      let mid = (low + high) / 2
      if bezier(mid, x1, x2) < t { low = mid } else { high = mid }
    }
    return bezier((low + high) / 2, y1, y2)
  }

  // MARK: The walkthrough's end

  /// The intro's band of light after Get started (`TourFinaleSweep`): a soft band, tilted 20°, across the whole window
  /// from left to right in 0.8 s at an even pace. Always neutral, never the accent: white, added as light on a dark window
  /// and laid over a light one.
  func sweep() {
    sweepLayer?.removeFromSuperlayer()
    guard let host = layer, bounds.width > 0 else { return }
    onActiveChanged?(true)
    let dark = ColorMath.isDark(effectiveAppearance)
    let color = NSColor.white.withAlphaComponent(dark ? 0.12 : 0.45).cgColor
    let width = max(188, bounds.width * 0.2)
    let band = CAGradientLayer()
    band.colors = [NSColor.clear.cgColor, color, NSColor.clear.cgColor]
    band.locations = [0, 0.5, 1]
    band.startPoint = CGPoint(x: 0, y: 0.5)
    band.endPoint = CGPoint(x: 1, y: 0.5)
    band.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height * 2)
    if dark { band.compositingFilter = "plusL" }
    // Its middle moves from 1.5 widths left of the window to 2.5 widths past its right edge (`-width * 2 + (w + 4w)·at`,
    // the band's left edge), at the window's middle height.
    let fromX = -width * 2 + width / 2, toX = -width * 2 + bounds.width + width * 4 + width / 2
    let midY = bounds.midY
    host.addSublayer(band)
    sweepLayer = band
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    // 20° clockwise on screen, whichever way the layer's y runs.
    band.transform = CATransform3DMakeRotation(20 * .pi / 180 * (band.contentsAreFlipped() ? 1 : -1), 0, 0, 1)
    band.position = CGPoint(x: toX, y: midY)
    CATransaction.commit()
    let move = CABasicAnimation(keyPath: "position.x")
    move.fromValue = fromX
    move.toValue = toX
    move.duration = 0.8  // motion: the intro's band of light after Get started, now across the window as the walkthrough ends
    move.timingFunction = CAMediaTimingFunction(name: .linear)
    move.speed = Float(1 / max(Motion.duration(1), 0.0001))
    move.fillMode = .both
    move.isRemovedOnCompletion = false
    band.add(move, forKey: "sweep")
    let length = Motion.duration(0.8)
    Task { @MainActor [weak self, weak band] in
      try? await Task.sleep(for: .seconds(length + 0.05))
      band?.removeFromSuperlayer()
      if let self, self.sweepLayer === band {
        self.sweepLayer = nil
        self.onActiveChanged?(self.isActiveDrawing)
      }
    }
  }
}
