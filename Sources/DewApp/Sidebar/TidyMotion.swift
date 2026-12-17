import AppKit
import DewCore

/// Tidy at work (Rows/WorkspaceActionsRow.swift's `TidyWaveLine` and `TidyBroomButton.sweeping`, on Core Animation): the
/// actions row's hairline becomes an oscilloscope's trace in the accent (a 3.2 pt glow at 22 % under a 1.1 pt line at
/// 90 %, 3.6 pt high, a 22 pt wave running at 1.15 a second), written in from the left over 0.7 s with its front leaning
/// in from the flat line; when the plan lands it rings down over 1 s and the plain hairline comes back. The broom sweeps:
/// its tip runs up the swoosh's curve and back every 1.1 s, leaning up to 17°. The loops run in the render server, as
/// keyframes made once. Reduced motion: the trace still and drawn at once, the broom at rest.
@MainActor
final class TidyWave {
  let layer = StillLayer()
  private let glow = StillShapeLayer()
  private let line = StillShapeLayer()
  private let rest = StillLayer()
  private let ahead = StillLayer()
  private var startedAt: CFTimeInterval?
  private var width: CGFloat = 0
  private var settleToken = 0
  static let drawIn = 0.7, ringDown = 1.0, restInk = 0.14
  static let amplitude: CGFloat = 3.6
  static let speed = 1.15
  private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || !AnimationPolicy.app.enabled }

  init() {
    for l in [glow, line] {
      l.fillColor = nil
      l.lineCap = .round
      l.lineJoin = .round
      l.actions = ["path": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(), "frame": NSNull(), "opacity": NSNull()]
    }
    glow.lineWidth = 3.2
    line.lineWidth = 1.1
    for l in [rest, ahead] { l.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "opacity": NSNull()] }
    layer.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
    for l in [rest, ahead, glow, line] as [CALayer] { layer.addSublayer(l) }
    glow.isHidden = true
    line.isHidden = true
    ahead.isHidden = true
  }

  /// The trace across `width` at `mid` height (the hairline's place), in `accent` and the row's ink.
  func place(frame: CGRect, accent: NSColor, appearance: NSAppearance, in view: NSView) {
    layer.frame = frame
    width = frame.width
    let mid = frame.height / 2
    // The 0.5 pt line's edges go on pixels: none at 1x (no hairline there), one pixel at 2x
    // (`Pixel.swiftUIEdges`).
    let hair = Pixel.swiftUIEdges(CGRect(x: frame.minX, y: frame.minY + mid - 0.25, width: width, height: 0.5), in: view)
      .map { $0.offsetBy(dx: -frame.minX, dy: -frame.minY) }
    rest.frame = hair ?? CGRect(x: 0, y: mid, width: width, height: 0)
    rest.isHidden = hair == nil
    rest.backgroundColor = NSColor.labelColor.opacity(Self.restInk).cgColor(in: appearance)
    ahead.backgroundColor = rest.backgroundColor
    glow.frame = layer.bounds
    line.frame = layer.bounds
    glow.strokeColor = accent.opacity(0.22).cgColor(in: appearance)
    line.strokeColor = accent.opacity(0.9).cgColor(in: appearance)
  }

  /// The trace with its front at `front`, `t` seconds in, at `level` (1 running, ringing down to 0).
  private func path(t: Double, front: CGFloat, level: Double) -> CGPath {
    let mid = layer.bounds.height / 2
    let amplitude = Self.amplitude * level
    let phase = reduceMotion ? 0 : Self.speed * t
    let steps = max(Int(front / 1.5), 2)
    let path = CGMutablePath()
    for i in 0...steps {
      let x = front * CGFloat(i) / CGFloat(steps)
      let envelope = front >= width ? 1 : min(1, max(0, (front - x) / 10))
      let point = CGPoint(x: x, y: mid - amplitude * envelope * sin(2 * .pi * (x / 22 - phase)))
      if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
    }
    return path
  }

  private func keyframes(from t0: Double, duration: Double, fps: Double = 60, path: (Double) -> CGPath) -> CAKeyframeAnimation {
    let count = max(2, Int(duration * fps) + 1)
    let animation = CAKeyframeAnimation(keyPath: "path")
    animation.values = (0..<count).map { path(t0 + duration * Double($0) / Double(count - 1)) }
    animation.duration = duration  // motion: as designed — Tidy's trace tracks real work
    animation.calculationMode = .linear
    return animation
  }

  /// Tidy began (or the row shows a workspace Tidy is working on).
  func start() {
    guard startedAt == nil, width >= 24 else { return }
    settleToken += 1
    let now = CACurrentMediaTime()
    startedAt = now
    for l in [glow, line] { l.removeAllAnimations(); l.isHidden = false; l.opacity = 1 }
    rest.removeAllAnimations()
    rest.opacity = 0
    if reduceMotion {
      let still = path(t: 0, front: width, level: 1)
      glow.path = still
      line.path = still
      return
    }
    // The beam's way across, the flat line ahead of it.
    let drawIn = keyframes(from: 0, duration: Self.drawIn) { t in self.path(t: t, front: self.width * min(1, t / Self.drawIn), level: 1) }
    let period = 1 / Self.speed
    let loop = keyframes(from: Self.drawIn, duration: period) { t in self.path(t: t, front: self.width, level: 1) }
    loop.repeatCount = .infinity
    loop.beginTime = layer.convertTime(now, from: nil) + Self.drawIn  // motion: as designed — Tidy's trace
    loop.fillMode = .backwards
    let full = path(t: Self.drawIn, front: width, level: 1)
    for l in [glow, line] {
      l.path = full
      l.add(drawIn, forKey: "dew.tidy.in")
      l.add(loop, forKey: "dew.tidy.loop")
    }
    ahead.isHidden = false
    ahead.frame = CGRect(x: width, y: rest.frame.minY, width: 0, height: 0.5)
    let shrink = CABasicAnimation(keyPath: "bounds.size.width")
    shrink.fromValue = width
    shrink.toValue = 0
    shrink.duration = Self.drawIn  // motion: as designed — Tidy's trace
    let slide = CABasicAnimation(keyPath: "position.x")
    slide.fromValue = width / 2
    slide.toValue = width
    slide.duration = Self.drawIn  // motion: as designed — Tidy's trace
    ahead.add(shrink, forKey: "dew.tidy.ahead")
    ahead.add(slide, forKey: "dew.tidy.slide")
  }

  /// The plan landed: the trace rings down and the hairline comes back.
  func settle() {
    guard let startedAt else { return }
    self.startedAt = nil
    ahead.isHidden = true
    let now = CACurrentMediaTime()
    let t0 = now - startedAt
    if reduceMotion {
      stop()
      return
    }
    let level = { (d: Double) in d >= 1 ? 0 : exp(-4.2 * d) * (1 - d) }
    let ring = keyframes(from: t0, duration: Self.ringDown) { t in
      self.path(t: t, front: self.width, level: level((t - t0) / Self.ringDown))
    }
    let back = CAKeyframeAnimation(keyPath: "opacity")
    let steps = 30
    back.values = (0...steps).map { Float(1 - level(Double($0) / Double(steps))) }
    back.duration = Self.ringDown  // motion: as designed — Tidy's trace
    for l in [glow, line] {
      l.removeAllAnimations()
      l.path = path(t: t0 + Self.ringDown, front: width, level: 0)
      l.add(ring, forKey: "dew.tidy.ring")
    }
    rest.opacity = 1
    rest.add(back, forKey: "dew.tidy.back")
    settleToken += 1
    let token = settleToken
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.ringDown + 0.1) { [weak self] in
      guard let self, self.settleToken == token else { return }
      self.stop()
    }
  }

  /// At rest: the plain hairline.
  func stop() {
    startedAt = nil
    for l in [glow, line] { l.removeAllAnimations(); l.isHidden = true }
    ahead.removeAllAnimations()
    ahead.isHidden = true
    rest.removeAllAnimations()
    rest.opacity = 1
  }

  var isRunning: Bool { startedAt != nil }
}

/// The broom sweeping over its still swoosh (`TidyBroomButton.sweeping`): the right-hand bristles' tip (14.99, 22.68 in
/// the 24 pt drawing) runs 85 % of the way up the swoosh's curve and back, the broom leaning up to 17° about it.
@MainActor
final class TidyBroom {
  let layer = StillLayer()
  private let swoosh = StillLayer()
  private let body = StillLayer()
  static let glyph: CGFloat = 15

  init() {
    for l in [layer, swoosh, body] { l.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "transform": NSNull()] }
    layer.addSublayer(swoosh)
    layer.addSublayer(body)
    layer.isHidden = true
  }

  private static func swooshPoint(_ u: Double) -> CGPoint {
    let p: [(x: Double, y: Double)] = [(21.61, 19.79), (21.05, 21.31), (19.6, 22.41), (17.98, 22.72)]
    let v = 1 - u
    let k = [v * v * v, 3 * v * v * u, 3 * v * u * u, u * u * u]
    return CGPoint(x: zip(k, p).reduce(0) { $0 + $1.0 * $1.1.x }, y: zip(k, p).reduce(0) { $0 + $1.0 * $1.1.y })
  }

  func show(frame: CGRect, ink: (NSImage) -> CGImage?) {
    layer.frame = frame
    let box = CGRect(origin: .zero, size: frame.size)
    swoosh.frame = box
    if let image = DewImage.nsImage(named: DewSymbol.tidyBroomSwoosh.rawValue) { swoosh.contents = ink(image) }
    // The body turns about the bristles' tip.
    let anchor = CGPoint(x: 14.99 / 24, y: 22.68 / 24)
    // The row's layers are flipped (y down), as the drawing is.
    body.anchorPoint = anchor
    body.bounds = box
    body.position = CGPoint(x: box.width * anchor.x, y: box.height * anchor.y)
    if let image = DewImage.nsImage(named: DewSymbol.tidyBroomBody.rawValue) { body.contents = ink(image) }
  }

  func start() {
    guard layer.isHidden else { return }
    layer.isHidden = false
    let unit = Self.glyph / 24
    let rest = Self.swooshPoint(1)
    let period = 1.1, fps = 60.0
    let count = Int(period * fps) + 1
    let values: [NSValue] = (0..<count).map { k in
      let t = period * Double(k) / Double(count - 1)
      let phase = sin(t * 2 * .pi / period)
      let along = 0.85 * (0.5 - 0.5 * phase)
      let at = Self.swooshPoint(1 - along)
      var m = CATransform3DMakeTranslation((at.x - rest.x) * unit, (at.y - rest.y) * unit, 0)
      m = CATransform3DRotate(m, -17 * along / 0.85 * .pi / 180, 0, 0, 1)
      return NSValue(caTransform3D: m)
    }
    let sweep = CAKeyframeAnimation(keyPath: "transform")
    sweep.values = values
    sweep.duration = period  // motion: as designed — the broom's loop
    sweep.repeatCount = .infinity
    // The loop's start: where the clock's sine is now (`context.date.timeIntervalSinceReferenceDate`).
    sweep.timeOffset = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
    body.add(sweep, forKey: "dew.tidy.sweep")
  }

  func stop() {
    body.removeAllAnimations()
    layer.isHidden = true
  }
}
