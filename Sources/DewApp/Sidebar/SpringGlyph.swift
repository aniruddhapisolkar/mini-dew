import AppKit
import DewCore
import QuartzCore

/// A glyph drawn the way the All workspaces box is, in Core Graphics: one color, every part cut 1 pt clear of the
/// parts behind it (its halo erases what's under it), and on `open` the parts spring out one after another, then settle
/// back together. Dew's own workspaces' tiles draw theirs with it (`SpecialWorkspaceGlyph`).
///
/// Each part moves on its own spring (the maths of `spring(duration:bounce:)`). The parts can't be layers moved by Core
/// Animation: a part cuts through the parts behind it as it moves (`destinationOut`), fades on its spring, and a
/// weave's threads change shape. So the picture is drawn each frame of its host view's display link while a part moves,
/// once when still, into a bitmap that masks a layer filled with the ink (the color changes without a redraw, at its
/// own color space). The springs run on the display's clock.
@MainActor
final class SpringGlyph {
  /// The glyph's square (its frame is `size` × `size`): the ink, masked by the drawing.
  let layer = StillLayer()
  private let drawing = StillLayer()
  private(set) var glyph: SpecialWorkspaceGlyph?
  private var design = SpringGlyphDesign(parts: [])
  private var springs: [[SpringGlyphSegment]] = []
  /// Frames are drawn until this time; after it every part is at its target and nothing moves (0: still).
  private var movingUntil: CFTimeInterval = 0
  private(set) var isOpen = false
  private var scale: CGFloat = 2
  private var link: CADisplayLink?
  /// What the still picture was drawn from: drawn again only when one of them changes.
  private var stillKey: StillKey?

  private struct StillKey: Equatable {
    var glyph: SpecialWorkspaceGlyph
    var open: Bool
    var size: CGSize
    var scale: CGFloat
  }

  init() {
    drawing.anchorPoint = .zero
    drawing.position = .zero
    layer.mask = drawing
  }

  /// Shows `glyph` in `frame` (in the layer it's in), in `color`, open (its parts out) or at rest; `host` ticks its
  /// frames while a part moves. A new glyph starts where it rests (or open), not the old one's parts moving into it;
  /// the same one springs to `open` from where it shows now.
  func show(_ glyph: SpecialWorkspaceGlyph, open: Bool, frame: CGRect, color: NSColor, appearance: NSAppearance, scale: CGFloat,
            host: NSView) {
    if glyph != self.glyph {
      self.glyph = glyph
      design = glyph.design
      isOpen = open
      let target: CGFloat = open ? 1 : 0
      springs = design.parts.map { _ in [SpringGlyphSegment(start: 0, from: target, velocity: 0, to: target, duration: 0, bounce: 0)] }
      stopTicking()
      stillKey = nil
    } else if open != isOpen {
      isOpen = open
      retarget(open)
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.frame = frame
    drawing.bounds = CGRect(origin: .zero, size: frame.size)
    layer.backgroundColor = color.cgColor(in: appearance)
    CATransaction.commit()
    if scale != self.scale { stillKey = nil }
    self.scale = scale
    if movingUntil > 0 {
      if link == nil { startTicking(host) }
      draw(at: CACurrentMediaTime())
    } else {
      let key = StillKey(glyph: glyph, open: isOpen, size: frame.size, scale: scale)
      guard key != stillKey else { return }
      stillKey = key
      draw(at: .infinity)
    }
  }

  /// `glyph` at rest into `c` (points, y down, `size` square), in black, for a title or a list: no layer, no springs;
  /// the caller tints it.
  static func drawStill(_ glyph: SpecialWorkspaceGlyph, in c: CGContext, size: CGSize) {
    let still = SpringGlyph()
    still.design = glyph.design
    still.springs = still.design.parts.map { _ in [SpringGlyphSegment(start: 0, from: 0, velocity: 0, to: 0, duration: 0, bounce: 0)] }
    still.draw(in: c, size: size, at: .infinity)
  }

  /// Stops its frames (its host leaves the window or is thrown away).
  func stop() {
    stopTicking()
    if movingUntil > 0 {
      movingUntil = 0
      stillKey = nil
    }
  }

  // MARK: Springs

  /// Out a part at a time, with its own spring; back in all together, quickly and without a bounce, so a quick pass of
  /// the pointer never sends a part past where it rests. All at once when nothing animates.
  private func retarget(_ open: Bool) {
    let now = CACurrentMediaTime()
    let target: CGFloat = open ? 1 : 0
    var end = now
    let animate = AnimationPolicy.app.enabled
    for (i, part) in design.parts.enumerated() where springs.indices.contains(i) {
      let start = open && animate ? now + Motion.duration(part.delay) : now
      // A part still waiting its turn to come out never does.
      var chain = springs[i].filter { $0.start <= now }
      if chain.isEmpty { chain = [springs[i][0]] }
      let from = SpringGlyphSegment.value(chain, at: start), velocity = SpringGlyphSegment.velocity(chain, at: start)
      let segment = SpringGlyphSegment(start: start, from: from, velocity: velocity, to: target,
                                       duration: animate ? Motion.duration(open ? part.duration : 0.23) : 0, bounce: open ? part.bounce : 0)
      chain.append(segment)
      // Only the last two matter: the running one and the one that takes over from it.
      springs[i] = Array(chain.suffix(2))
      end = max(end, segment.start + segment.settles)
    }
    stillKey = nil
    // Nothing animates (Allow Animations off): every part is already where it ends, so no frames tick.
    guard end > now else {
      movingUntil = 0
      stopTicking()
      return
    }
    // The whole run counts as motion, as every Core Animation motion of the app's does.
    ShellPerfCounters.motion(end - now)
    movingUntil = end
  }

  private func startTicking(_ host: NSView) {
    let link = host.displayLink(target: SpringGlyphTicker(self), selector: #selector(SpringGlyphTicker.tick(_:)))
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  private func stopTicking() {
    link?.invalidate()
    link = nil
  }

  fileprivate func tick(_ link: CADisplayLink) {
    let time = link.targetTimestamp
    guard movingUntil > 0, time < movingUntil else {
      // Settled: every part where it rests, no frames ticking.
      stop()
      if let glyph { stillKey = StillKey(glyph: glyph, open: isOpen, size: layer.bounds.size, scale: scale) }
      draw(at: .infinity)
      return
    }
    draw(at: time)
  }

  // MARK: Drawing

  /// The picture at `time` (`.infinity`: where everything rests), as the mask's contents.
  private func draw(at time: CFTimeInterval) {
    let size = layer.bounds.size
    let w = Int((size.width * scale).rounded(.up)), h = Int((size.height * scale).rounded(.up))
    guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    // Points, y down.
    c.translateBy(x: 0, y: CGFloat(h))
    c.scaleBy(x: scale, y: -scale)
    draw(in: c, size: size, at: time)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    drawing.contents = c.makeImage()
    drawing.contentsScale = scale
    CATransaction.commit()
  }

  /// Back to front, each part on its spring, its halo erased from what's behind it.
  private func draw(in c: CGContext, size canvasSize: CGSize, at time: CFTimeInterval) {
    let unit = min(canvasSize.width, canvasSize.height) / 24
    // The 24 pt drawing, moved by the design's offset and scaled about its middle, then to the frame.
    let base = CGAffineTransform(translationX: -12, y: -12 + design.offsetY)
      .concatenating(CGAffineTransform(scaleX: design.scale, y: design.scale))
      .concatenating(CGAffineTransform(translationX: 12, y: 12))
      .concatenating(CGAffineTransform(scaleX: unit, y: unit))
    let ink = CGColor(gray: 0, alpha: 1)
    func fill(_ path: CGPath) {
      c.addPath(path)
      c.fillPath()
    }
    func stroke(_ path: CGPath, width: CGFloat, cap: CGLineCap) {
      c.setLineWidth(width)
      c.setLineCap(cap)
      c.setLineJoin(.round)
      c.addPath(path)
      c.strokePath()
    }
    var placed: [String: CGAffineTransform] = [:]
    for (i, part) in design.parts.enumerated() where springs.indices.contains(i) {
      let progress = SpringGlyphSegment.value(springs[i], at: time)
      var transform = part.motion.transform(progress)
      if let parent = part.parent, let ride = placed[parent] { transform = transform.concatenating(ride) }
      placed[part.id] = transform
      let alpha = part.fade.alpha(progress)
      guard alpha > 0.001 else { continue }
      c.saveGState()
      defer { c.restoreGState() }
      c.concatenate(transform.concatenating(base))
      c.setAlpha(alpha)
      c.setFillColor(ink)
      c.setStrokeColor(ink)
      if part.cut {
        c.setBlendMode(.destinationOut)
        for path in part.body { fill(path) }
        continue
      }
      if let weave = part.weave {
        for piece in weave.pieces(progress) {
          c.setBlendMode(.destinationOut)
          stroke(piece.halo, width: 2, cap: .butt)
          c.setBlendMode(.normal)
          fill(piece.fill)
          for end in piece.ends { fill(end) }
        }
        continue
      }
      // The halo: the part and 1 pt around it, erased.
      c.setBlendMode(.destinationOut)
      for path in part.body {
        fill(path)
        stroke(path, width: 2 + part.round, cap: .round)
      }
      // The part itself, its corners rounded by `round`.
      c.setBlendMode(.normal)
      for path in part.body {
        fill(path)
        if part.round > 0 { stroke(path, width: part.round, cap: .round) }
      }
      if !part.holes.isEmpty {
        c.setBlendMode(.destinationOut)
        for hole in part.holes { fill(hole) }
      }
    }
  }
}

/// The display link's target (it keeps its target alive: this keeps the glyph weak). The link runs on the main run loop.
@MainActor
private final class SpringGlyphTicker: NSObject {
  weak var glyph: SpringGlyph?
  init(_ glyph: SpringGlyph) { self.glyph = glyph }
  @objc func tick(_ link: CADisplayLink) {
    guard let glyph else {
      link.invalidate()
      return
    }
    glyph.tick(link)
  }
}

// MARK: - Designs

/// A glyph's parts, back to front, in a 24 pt square (`SpringGlyphDesign`).
struct SpringGlyphDesign {
  var parts: [SpringGlyphPart]
  /// Moves the drawing down (or up) in its square.
  var offsetY: CGFloat = 0
  /// Scales the drawing about the square's middle.
  var scale: CGFloat = 1

  init(offsetY: CGFloat = 0, scale: CGFloat = 1, parts: [SpringGlyphPart]) {
    self.parts = parts
    self.offsetY = offsetY
    self.scale = scale
  }
}

/// One part of a design (`SpringGlyphPart`).
struct SpringGlyphPart {
  enum Fade {
    /// Always there.
    case none
    /// In with the spring, out with it.
    case appear
    /// Out with the spring.
    case disappear
    /// There only past halfway open (a part that swaps in), or only before it.
    case openHalf, shutHalf
    /// There for most of the way, then gone at the end (a link that becomes something else).
    case tail

    func alpha(_ p: CGFloat) -> CGFloat {
      let c = min(1, max(0, p))
      switch self {
      case .none: return 1
      case .appear: return c
      case .disappear: return 1 - c
      case .openHalf: return p > 0.5 ? 1 : 0
      case .shutHalf: return p > 0.5 ? 0 : 1
      case .tail: return p < 0.7 ? 1 : max(0, (1 - p) / 0.3)
      }
    }
  }

  var id: String
  var body: [CGPath]
  /// Cut through the part (they show what's behind the glyph, not the parts behind it).
  var holes: [CGPath] = []
  /// Rounds the part's corners by this much (a stroke of the part's own color).
  var round: CGFloat = 0
  /// Erases its shape from the parts behind it instead of drawing.
  var cut = false
  var motion = SpringGlyphMotion()
  var delay: Double = 0
  var duration: Double = 0.38
  var bounce: Double = 0.3
  var fade = Fade.none
  /// Rides that part (listed before it): its own motion is on top of the parent's.
  var parent: String?
  var weave: SpringGlyphWeave?

  init(_ id: String, _ body: [CGPath], holes: [CGPath] = [], round: CGFloat = 0, cut: Bool = false, motion: SpringGlyphMotion = .init(),
       delay: Double = 0, duration: Double = 0.38, bounce: Double = 0.3, fade: Fade = .none, parent: String? = nil,
       weave: SpringGlyphWeave? = nil) {
    self.id = id
    self.body = body
    self.holes = holes
    self.round = round
    self.cut = cut
    self.motion = motion
    self.delay = delay
    // motion: the design's own length; `SpringGlyph.retarget` scales it (and the delay) with `Motion.duration`.
    self.duration = duration
    self.bounce = bounce
    self.fade = fade
    self.parent = parent
    self.weave = weave
  }
}

/// How a part moves when the glyph opens: scaled and turned about `pivot`, then moved by (`dx`, `dy`) (`SpringGlyphMotion`).
struct SpringGlyphMotion {
  var dx: CGFloat = 0
  var dy: CGFloat = 0
  var degrees: CGFloat = 0
  var pivot = CGPoint(x: 12, y: 12)
  /// Its scale open, and at rest.
  var scale = CGSize(width: 1, height: 1)
  var restScale = CGSize(width: 1, height: 1)

  init(dx: CGFloat = 0, dy: CGFloat = 0, degrees: CGFloat = 0, pivot: CGPoint = CGPoint(x: 12, y: 12),
       scale: CGSize = CGSize(width: 1, height: 1), restScale: CGSize = CGSize(width: 1, height: 1)) {
    self.dx = dx
    self.dy = dy
    self.degrees = degrees
    self.pivot = pivot
    self.scale = scale
    self.restScale = restScale
  }

  /// `progress` 0 at rest, 1 open (a spring takes it a little past 1 and back).
  func transform(_ p: CGFloat) -> CGAffineTransform {
    let sx = restScale.width + (scale.width - restScale.width) * p, sy = restScale.height + (scale.height - restScale.height) * p
    return CGAffineTransform(translationX: -pivot.x, y: -pivot.y)
      .concatenating(CGAffineTransform(scaleX: sx, y: sy))
      .concatenating(CGAffineTransform(rotationAngle: degrees * p * .pi / 180))
      .concatenating(CGAffineTransform(translationX: pivot.x + dx * p, y: pivot.y + dy * p))
  }
}

/// One spring from `from` to `to`, starting at `start` with `velocity`, on the curve of `spring(duration:bounce:)`:
/// mass 1, stiffness (2π / duration)², damping 4π (1 − bounce) / duration.
struct SpringGlyphSegment {
  var start: TimeInterval
  var from: CGFloat
  var velocity: CGFloat
  var to: CGFloat
  var duration: Double
  var bounce: Double

  /// Time until it is within a thousandth of its target.
  var settles: TimeInterval { duration <= 0 ? 0 : 1.2 * duration / max(0.05, 1 - bounce) }

  func value(_ t: TimeInterval) -> CGFloat {
    if duration <= 0 || t >= settles { return to }
    if t <= 0 { return from }
    let w = 2 * Double.pi / duration, zeta = 1 - bounce, x0 = Double(from - to), v0 = Double(velocity)
    let x: Double
    if zeta < 1 {
      let wd = w * (1 - zeta * zeta).squareRoot()
      x = exp(-zeta * w * t) * (x0 * cos(wd * t) + (v0 + zeta * w * x0) / wd * sin(wd * t))
    } else {
      x = exp(-w * t) * (x0 + (v0 + w * x0) * t)
    }
    return to + CGFloat(x)
  }

  static func value(_ chain: [SpringGlyphSegment], at time: TimeInterval) -> CGFloat {
    guard let segment = chain.last(where: { $0.start <= time }) ?? chain.first else { return 0 }
    return segment.value(time - segment.start)
  }

  static func velocity(_ chain: [SpringGlyphSegment], at time: TimeInterval) -> CGFloat {
    (value(chain, at: time + 0.001) - value(chain, at: time - 0.001)) / 0.002
  }
}

/// Threads woven over and under each other. Each strand is y = f(x, progress). A strand is cut into pieces at the
/// midpoints between its crossings, so each piece holds at most one; at a crossing the strand climbing (y falling) goes
/// over, unless `depth` says otherwise. Pieces are drawn back to front, each with a halo along its sides only, so a
/// strand's pieces join.
struct SpringGlyphWeave {
  typealias Strand = (CGFloat, CGFloat) -> CGFloat
  var from: CGFloat
  var to: CGFloat
  var width: CGFloat
  var strands: [Strand]
  /// Which strand is in front at a crossing (higher is in front): (strand, x, progress).
  var depth: ((Int, CGFloat, CGFloat) -> CGFloat)?

  init(from: CGFloat, to: CGFloat, width: CGFloat, strands: [Strand], depth: ((Int, CGFloat, CGFloat) -> CGFloat)? = nil) {
    self.from = from
    self.to = to
    self.width = width
    self.strands = strands
    self.depth = depth
  }

  struct Piece {
    var z: CGFloat
    var fill: CGPath
    var halo: CGPath
    var ends: [CGPath]
  }

  func pieces(_ p: CGFloat) -> [Piece] {
    let n = 120, span = to - from
    let ys = strands.map { f in (0...n).map { k in f(from + span * CGFloat(k) / CGFloat(n), p) } }
    func slope(_ i: Int, _ x: CGFloat) -> CGFloat { (strands[i](x + 0.01, p) - strands[i](x - 0.01, p)) / 0.02 }
    var crossings = strands.map { _ in [(x: CGFloat, z: CGFloat)]() }
    for i in strands.indices {
      for j in strands.indices where j > i {
        for k in 0..<n {
          let d0 = ys[i][k] - ys[j][k], d1 = ys[i][k + 1] - ys[j][k + 1]
          // Two strands lying on each other for a step (both meeting at an end) cross nowhere in it.
          guard d0 != d1, d0 == 0 || d0 * d1 < 0 else { continue }
          let x = from + span * (CGFloat(k) + d0 / (d0 - d1)) / CGFloat(n)
          crossings[i].append((x, depth?(i, x, p) ?? -slope(i, x)))
          crossings[j].append((x, depth?(j, x, p) ?? -slope(j, x)))
        }
      }
    }
    var pieces: [Piece] = []
    for (i, f) in strands.enumerated() {
      let cs = crossings[i].sorted { $0.x < $1.x }
      var cuts = [from]
      for c in cs.indices.dropLast() { cuts.append((cs[c].x + cs[c + 1].x) / 2) }
      cuts.append(to)
      for q in 0..<(cuts.count - 1) {
        let a = cuts[q], b = cuts[q + 1]
        let inside = cs.filter { $0.x >= a && $0.x <= b }
        let z = inside.map(\.z).max() ?? (-1e9 + CGFloat(i))
        let startEnd = q == 0, endEnd = q == cuts.count - 2
        // Pieces of one strand overlap a little where they meet, so no hairline shows between them.
        let aa = startEnd ? a : a - 0.5, bb = endEnd ? b : b + 0.5
        let steps = max(6, Int(((bb - aa) * 3).rounded(.up)))
        var left: [CGPoint] = [], right: [CGPoint] = []
        for s in 0...steps {
          let x = aa + (bb - aa) * CGFloat(s) / CGFloat(steps), y = f(x, p)
          let dy = (f(x + 0.01, p) - f(x - 0.01, p)) / 0.02, len = (1 + dy * dy).squareRoot()
          let nx = -dy / len * width / 2, ny = 1 / len * width / 2
          left.append(CGPoint(x: x + nx, y: y + ny))
          right.append(CGPoint(x: x - nx, y: y - ny))
        }
        let fill = CGMutablePath(), halo = CGMutablePath()
        fill.addLines(between: left + right.reversed())
        fill.closeSubpath()
        halo.addLines(between: left)
        halo.addLines(between: right)
        var ends: [CGPath] = []
        for (real, x) in [(startEnd, aa), (endEnd, bb)] where real {
          let end = CGPath(ellipseIn: CGRect(x: x - width / 2, y: f(x, p) - width / 2, width: width, height: width), transform: nil)
          ends.append(end)
          halo.addPath(end)
        }
        pieces.append(Piece(z: z, fill: fill, halo: halo, ends: ends))
      }
    }
    return pieces.sorted { $0.z < $1.z }
  }
}

/// Shapes for designs, in the 24 pt square, as `CGPath`s.
enum GlyphShape {
  static func rotated(_ path: CGPath, _ degrees: CGFloat, about pivot: CGPoint) -> CGPath {
    guard degrees != 0 else { return path }
    return applying(path, CGAffineTransform(translationX: -pivot.x, y: -pivot.y)
      .concatenating(CGAffineTransform(rotationAngle: degrees * .pi / 180))
      .concatenating(CGAffineTransform(translationX: pivot.x, y: pivot.y)))
  }

  /// `path` moved by `transform`.
  static func applying(_ path: CGPath, _ transform: CGAffineTransform) -> CGPath {
    var t = transform
    return path.copy(using: &t) ?? path
  }

  /// A rounded rectangle by its top-left corner (SwiftUI's continuous corners, `Shapes.continuousAsSwiftUI`).
  static func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, rotated degrees: CGFloat = 0,
                   about pivot: CGPoint? = nil) -> CGPath {
    rotated(Shapes.continuousAsSwiftUI(CGRect(x: x, y: y, width: w, height: h), radius: r), degrees,
            about: pivot ?? CGPoint(x: x + w / 2, y: y + h / 2))
  }

  /// A rounded rectangle by its center.
  static func centered(_ cx: CGFloat, _ cy: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, rotated degrees: CGFloat = 0) -> CGPath {
    rect(cx - w / 2, cy - h / 2, w, h, r, rotated: degrees)
  }

  static func circle(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(ellipseIn: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r), transform: nil)
  }

  /// A capsule `thickness` thick from one point to another (round ends past both: circular corners).
  static func capsule(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ thickness: CGFloat) -> CGPath {
    let length = hypot(x2 - x1, y2 - y1) + thickness
    let degrees = atan2(y2 - y1, x2 - x1) * 180 / .pi
    let r = thickness / 2
    return rotated(CGPath(roundedRect: CGRect(x: (x1 + x2) / 2 - length / 2, y: (y1 + y2) / 2 - r, width: length, height: thickness),
                          cornerWidth: r, cornerHeight: r, transform: nil),
                   degrees, about: CGPoint(x: (x1 + x2) / 2, y: (y1 + y2) / 2))
  }

  /// A band `width` wide along a circle of radius `r`, from one angle to another (degrees, clockwise from 3 o'clock).
  static func band(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat, _ width: CGFloat, from a1: CGFloat, to a2: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let center = CGPoint(x: cx, y: cy)
    p.addArc(center: center, radius: r + width / 2, startAngle: a1 * .pi / 180, endAngle: a2 * .pi / 180, clockwise: false)
    p.addArc(center: center, radius: r - width / 2, startAngle: a2 * .pi / 180, endAngle: a1 * .pi / 180, clockwise: true)
    p.closeSubpath()
    return p
  }

  /// A polygon through the points (rounded by the part's `round`).
  static func polygon(_ points: [CGPoint]) -> CGPath {
    let p = CGMutablePath()
    p.addLines(between: points)
    p.closeSubpath()
    return p
  }
}
