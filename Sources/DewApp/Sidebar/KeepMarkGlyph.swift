import AppKit
import DewCore
import QuartzCore

/// Keep loaded's mark: a mug with three curls of steam, unequal and at different heights (the design round's B4,
/// 2026-12-06; three curls, since two read like a plug). Drawn by Dew (design rule I6): one ink, each part cut 1 pt
/// clear of the parts behind it (the mug cuts its handle and the steam), in a 16 pt square, y down.
///
/// On a kept page's row it moves (`TabActionButton.movingGlyph`): hovered, the curls rise one after another on
/// `spring(duration: 0.38, bounce: 0.3)` and settle back together on `spring(duration: 0.23, bounce: 0)`; with "Allow
/// Animations" off, at once. Where it can't move (the page's menu, the command bar, the warning) it's the symbol
/// `DewSymbol.keepLoaded`, made from `outline`.
@MainActor
final class KeepMarkGlyph {
  // Design exception S6: the mug is centered on its handle's middle, not on its ink's (2026-12-06), so the line through
  // the words' middle runs through the handle and the steam rises above; its ink's middle would sit the cup low.

  /// Its side on a row at Default text size, beside the row icons' 13 pt glyphs; it grows with them (`RowSize.symbol`).
  static let rowSide: CGFloat = 14
  /// How far the row's mug sits below the middle of its button, in points: the square centered left the handle's middle
  /// 0.6 pt above the title's (2026-12-06).
  static let rowDrop: CGFloat = 0.5

  /// The still mug (the warning, the command bar, menus), which those center by its picture: the picture carries this
  /// much room under the mug (a fraction of the symbol's height), so centered, its handle's middle sits on the words'
  /// middle. Measured against the warning's 22 pt title and a command bar row's 13 pt one (2026-12-06): with none the
  /// handle sat 2.5 pt and 1 pt low; at 0.18, 0.5 pt high in both; 0.145 brings both within a quarter point.
  static let roomBelow: CGFloat = 0.145

  /// The still mug for AppKit's own menus (the page's menu), which center an item's picture in its row: the symbol at the
  /// menu font's size with `roomBelow` under it, a template the menu tints.
  static var menuImage: NSImage? {
    // text-size: an NSMenu's item, at the menu's own size (macOS draws native menus; they never scale).
    let pointSize = NSFont.menuFont(ofSize: 0).pointSize
    guard let symbol = NSImage.symbol(named: DewSymbol.keepLoaded.rawValue)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)) else { return nil }
    let size = symbol.size
    let below = (size.height * roomBelow).rounded()
    let image = NSImage(size: CGSize(width: size.width, height: size.height + below), flipped: false) { _ in
      symbol.draw(in: CGRect(x: 0, y: below, width: size.width, height: size.height))
      return true
    }
    image.isTemplate = true
    return image
  }

  /// The glyph's square: the mug, and a layer per curl over it.
  let layer = StillLayer()
  private let mug = StillLayer()
  private let curls: [StillLayer]
  private(set) var isOpen = false
  /// Short hover-intent wait before sending steam curls up on hover.
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var opening: [DispatchWorkItem] = []
  private var drawn: Drawn?

  private struct Drawn: Equatable {
    var side: CGFloat
    var ink: CGColor
    var scale: CGFloat
    var down: Bool
  }

  init() {
    curls = Self.steam.map { _ in StillLayer() }
    layer.actions = ["bounds": NSNull(), "position": NSNull()]
    hoverIntent.onChange = { [weak self] open in self?.apply(open: open) }
    for part in [mug] + curls {
      part.anchorPoint = .zero
      part.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer.addSublayer(part)
    }
  }

  /// Its square at `frame` (in the layer it's in), in `ink` resolved for `appearance`, at `scale` pixels a point.
  func place(_ frame: CGRect, ink: NSColor, appearance: NSAppearance, scale: CGFloat) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.frame = frame
    let side = min(frame.width, frame.height)
    // Every picture is the square and the room above it the steam rises into (`headroom`): y runs down or up as the
    // view it's in does, the pictures upright either way.
    let down = Shadow.runsDown(layer)
    let key = Drawn(side: side, ink: ink.cgColor(in: appearance), scale: scale, down: down)
    if key != drawn {
      drawn = key
      let room = Self.headroom * side / 16
      let box = CGRect(x: 0, y: down ? -room : 0, width: side, height: side + room)
      // Bounds and position, not the frame: a curl risen (its transform) stays risen through a redraw for the other
      // appearance, where setting the frame would undo its rise.
      for (i, part) in ([mug] + curls).enumerated() {
        let showing = i == 0 ? Self.mugParts : [i - 1]
        part.contents = Self.image(side: side, ink: ink, appearance: appearance, scale: scale, showing: showing)
        part.bounds = CGRect(origin: .zero, size: box.size)
        part.position = box.origin
        part.contentsScale = scale
      }
    }
    CATransaction.commit()
  }

  /// Steam rising after a brief hover dwell, or settled immediately on exit.
  func set(open: Bool) {
    hoverIntent.setHovering(open)
  }

  private func apply(open: Bool) {
    guard open != isOpen else { return }
    isOpen = open
    for work in opening { work.cancel() }
    opening = []
    // Back all together; one at a time on the way up, all at once when nothing animates.
    guard open, AnimationPolicy.app.enabled else {
      for i in curls.indices { move(i, up: open) }
      return
    }
    for (i, rise) in Self.rises.enumerated() {
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.isOpen else { return }
        self.move(i, up: true)
      }
      opening.append(work)
      if rise.delay > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + rise.delay, execute: work)
      } else {
        work.perform()
      }
    }
  }

  private func move(_ i: Int, up: Bool) {
    let side = drawn?.side ?? Self.rowSide
    let rise = up ? Self.rises[i].dy * side / 16 : 0
    let animation = AnimationPolicy.app(up ? .spring(duration: 0.38, bounce: 0.3) : .spring(duration: 0.23, bounce: 0))
    LayerMotion.set(curls[i], "transform.translation.y", to: (drawn?.down ?? true) ? -rise : rise, animation: animation)
  }

  // MARK: The drawing

  /// One part: a filled outline, or a line with round ends.
  enum Part {
    case fill(CGPath, evenOdd: Bool)
    case stroke(CGPath, width: CGFloat)

    /// Its shape as a filled outline (non-zero).
    var body: CGPath {
      switch self {
      case .fill(let path, let evenOdd): return evenOdd ? path.normalized(using: .evenOdd) : path
      case .stroke(let path, let width): return path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
      }
    }
  }

  /// The curls, left to right: (x at the foot, foot, top). The right one drifted off, higher than the others.
  static let steam: [(x: CGFloat, bottom: CGFloat, top: CGFloat)] = [(3.1, 4.6, 2.0), (6.5, 4.2, 0.4), (9.9, 3.1, 1.1)]
  /// How far each curl rises when hovered (points in the 16 pt square), and when it starts.
  static let rises: [(dy: CGFloat, delay: Double)] = [(1.0, 0), (1.4, 0.05), (0.9, 0.1)]
  /// Room above the square in every picture: the middle curl's round end, and the rise.
  static let headroom: CGFloat = 2.5
  /// The mug's parts in `parts` (its handle, then the mug), after the steam.
  static var mugParts: Set<Int> { [steam.count, steam.count + 1] }

  /// Back to front: the steam, the handle, the mug.
  static var parts: [Part] {
    let curls = steam.map { curl -> Part in
      // An S that sways less the shorter it is, its top a little right of its foot.
      let (x, bottom, top) = (curl.x, curl.bottom, curl.top)
      let h = bottom - top
      let sway = 0.8 * (h / 3.2).squareRoot()
      let p = CGMutablePath()
      p.move(to: CGPoint(x: x, y: bottom))
      p.addCurve(to: CGPoint(x: x + 0.2, y: top), control1: CGPoint(x: x - sway, y: bottom - 0.31 * h),
                 control2: CGPoint(x: x + 1.2 * sway, y: bottom - 0.56 * h))
      return .stroke(p, width: 1.35)
    }
    let handle = CGMutablePath()
    handle.addPath(CGPath(roundedRect: CGRect(x: 9.2, y: 7, width: 5.2, height: 5.2), cornerWidth: 2.4, cornerHeight: 2.4, transform: nil))
    handle.addPath(CGPath(roundedRect: CGRect(x: 10.6, y: 8.4, width: 2.4, height: 2.4), cornerWidth: 1.1, cornerHeight: 1.1, transform: nil))
    // Square-ish top corners, round bottom ones.
    let mug = CGMutablePath()
    mug.move(to: CGPoint(x: 2.6, y: 5.8))
    mug.addLine(to: CGPoint(x: 10.5, y: 5.8))
    mug.addQuadCurve(to: CGPoint(x: 11.4, y: 6.7), control: CGPoint(x: 11.4, y: 5.8))
    mug.addArc(tangent1End: CGPoint(x: 11.4, y: 14.8), tangent2End: CGPoint(x: 1.7, y: 14.8), radius: 3)
    mug.addArc(tangent1End: CGPoint(x: 1.7, y: 14.8), tangent2End: CGPoint(x: 1.7, y: 5.8), radius: 3)
    mug.addLine(to: CGPoint(x: 1.7, y: 6.7))
    mug.addQuadCurve(to: CGPoint(x: 2.6, y: 5.8), control: CGPoint(x: 1.7, y: 5.8))
    mug.closeSubpath()
    return curls + [.fill(handle, evenOdd: true), .fill(mug, evenOdd: false)]
  }

  /// The still mark as one outline (y down, in the 16 pt square): each part with the halo of every part in front of it
  /// (its outline grown by 1 pt) cut away.
  static var outline: CGPath {
    var shape: CGPath = CGMutablePath()
    for part in parts {
      let body = part.body
      let halo = body.union(body.copy(strokingWithWidth: 2, lineCap: .round, lineJoin: .round, miterLimit: 10))
      shape = shape.subtracting(halo).union(body)
    }
    return shape
  }

  /// The mark `side` pt square and `headroom` above it, in `ink` resolved for `appearance`, at `scale`: every part cut
  /// by the halos in front of it, only the parts in `showing` filled (nil: all).
  static func image(side: CGFloat, ink: NSColor, appearance: NSAppearance, scale: CGFloat, showing: Set<Int>? = nil) -> CGImage? {
    let k = side * scale / 16
    let width = Int((side * scale).rounded(.up))
    let height = Int(((16 + headroom) * k).rounded(.up))
    guard width > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    // Points of the 16 pt square, y down, the headroom above it.
    c.translateBy(x: 0, y: CGFloat(height) - headroom * k)
    c.scaleBy(x: k, y: -k)
    c.setFillColor(CGColor(gray: 0, alpha: 1))
    for (i, part) in parts.enumerated() {
      let body = part.body
      c.setBlendMode(.clear)
      c.addPath(body)
      c.fillPath()
      c.addPath(body)
      c.setLineWidth(2)
      c.setLineJoin(.round)
      c.setStrokeColor(CGColor(gray: 0, alpha: 1))
      c.strokePath()
      c.setBlendMode(.normal)
      if showing?.contains(i) ?? true {
        c.addPath(body)
        c.fillPath()
      }
    }
    // The ink over the drawing only.
    c.setBlendMode(.sourceIn)
    c.setFillColor(ink.cgColor(in: appearance))
    c.fill(CGRect(x: 0, y: -headroom, width: 16, height: 16 + headroom))
    return c.makeImage()
  }
}
