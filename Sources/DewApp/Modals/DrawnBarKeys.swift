import AppKit
import DewCore
import QuartzCore

/// The command bar's key caps drawn in one pass, on Core Animation: a strip of keys (`BarKeys`) as one layer with one
/// picture, instead of nine layers a key (its side, the emboss's shadow and light, the glass, its tint, rim and glyph,
/// `BarKeycap`). `DEW_COMMAND_ROWS_OLD=1` keeps the layers. Flipped in process by the E2E test of both arms
/// (CommandBarKeysSuites.swift).
enum CommandBarKeys {
  /// Off with `DEW_COMMAND_ROWS_OLD=1` (the layers, as before). Flipped in process by the E2E test of both arms.
  @MainActor static var drawn = ProcessInfo.processInfo.environment["DEW_COMMAND_ROWS_OLD"] != "1"

  /// A cap's top (`BarKeycap`: the glyph with 5 pt each side, at least 20 × 18) and the travel its side shows under it.
  static let travel: CGFloat = 2
  static let spacing: CGFloat = 4
  static func capSize(_ glyph: CGSize) -> CGSize { CGSize(width: max(20, glyph.width + 10), height: max(18, glyph.height)) }
}

/// What a drawn strip shows, made on the main actor once per strip (`BarKeys.update`): every picture and color it
/// draws with, so the drawing itself (`KeyStripDrawing.render`, also for the frames of a press) reads nothing else.
struct KeyStripSpec {
  struct Key {
    /// The key's layout box (its top and the side under it) in the strip, top-down points.
    var frame: CGRect
    /// The top's size (the box less the travel).
    var top: CGSize
    /// The glyph in its two inks: secondary (quiet) and primary at 85 % (emphasized); its size in points.
    var quietGlyph: CGImage?
    var emphasizedGlyph: CGImage?
    var glyphSize: CGSize
  }

  var keys: [Key]
  /// The strip's layout size.
  var size: CGSize
  var scale: CGFloat
  /// Room round the strip for the emboss's shadow.
  var bleed: CGFloat
  var side: CGColor
  var glassTop: CGColor
  var glassBottom: CGColor
  var rim: CGColor
  /// The emboss (`Emboss`'s baked pictures) for each key's top, one each, in the keys' order.
  var shadows: [KeyStripShadow?]
  var lights: [CGImage?]
}

/// The emboss's shadow for one key's top: `Emboss.shadowSlice`, stretched between its corners as its layer's
/// `contentsCenter` stretches it.
struct KeyStripShadow {
  var image: CGImage
  var center: CGRect
  /// The picture's size where it's drawn, in points, its top left `Emboss.reach` up and left of the top's.
  var size: CGSize
}

/// What animates in a strip: each key's press (0 up, 1 down), its tint's share (the tint fades in with the press), the
/// strip's emphasis (0 quiet, 1 emphasized); and each key's tint color (kept while it fades out).
struct KeyStripState: Equatable {
  var presses: [CGFloat] = []
  var tinted: [CGFloat] = []
  var emphasis: CGFloat = 0
  var tints: [CGColor?] = []

  /// From `self` to `other` by `t` (a spring's overshoot past 1 included).
  func mixed(to other: KeyStripState, _ t: CGFloat) -> KeyStripState {
    func lerp(_ a: [CGFloat], _ b: [CGFloat]) -> [CGFloat] {
      (0..<max(a.count, b.count)).map { i in
        let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
        return x + (y - x) * t
      }
    }
    let tints = (0..<max(self.tints.count, other.tints.count)).map { i -> CGColor? in
      (i < other.tints.count ? other.tints[i] : nil) ?? (i < self.tints.count ? self.tints[i] : nil)
    }
    return KeyStripState(presses: lerp(presses, other.presses), tinted: lerp(tinted, other.tinted),
                             emphasis: emphasis + (other.emphasis - emphasis) * t, tints: tints)
  }

  static func == (a: KeyStripState, b: KeyStripState) -> Bool {
    a.presses == b.presses && a.tinted == b.tinted && a.emphasis == b.emphasis
      && a.tints.count == b.tints.count && zip(a.tints, b.tints).allSatisfy { x, y in
        switch (x, y) {
        case (nil, nil): return true
        case let (x?, y?): return x == y
        default: return false
        }
      }
  }
}

/// The drawing, in one pass over the strip: per key, as `BarKeycap`'s layers stack (and `DrawnBarKeys` draws), its
/// side, the emboss's shadow, the glass top, its tint and rim, the emboss's light and its glyph; the key as a group at
/// 85 % unless emphasized. Pure Core Graphics on what the spec holds, so it runs as well for a press's frames
/// (`KeyStripLayer.display` on the presentation layer).
enum KeyStripDrawing {
  static func render(_ spec: KeyStripSpec, _ state: KeyStripState) -> CGImage? {
    let scale = spec.scale, bleed = spec.bleed
    let canvas = CGSize(width: spec.size.width + 2 * bleed, height: spec.size.height + 2 * bleed)
    let pixelsW = Int((canvas.width * scale).rounded(.up)), pixelsH = Int((canvas.height * scale).rounded(.up))
    guard pixelsW > 0, pixelsH > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    // Top-down points, the strip's top left `bleed` in.
    ctx.translateBy(x: 0, y: CGFloat(pixelsH))
    ctx.scaleBy(x: scale, y: -scale)
    ctx.translateBy(x: bleed, y: bleed)
    let emphasis = min(1, max(0, state.emphasis))
    for (i, key) in spec.keys.enumerated() {
      let press = i < state.presses.count ? state.presses[i] : 0
      let shown = min(1, max(0, press))
      let tinted = min(1, max(0, i < state.tinted.count ? state.tinted[i] : 0))
      let tint = i < state.tints.count ? state.tints[i] : nil
      ctx.saveGState()
      // The key as a group (its layer's opacity): 85 % unless emphasized.
      ctx.setAlpha(0.85 + 0.15 * emphasis)
      ctx.beginTransparencyLayer(auxiliaryInfo: nil)
      // The side, the whole key's box.
      let box = key.frame
      ctx.addPath(Shapes.continuous(CGRect(origin: box.origin, size: box.size), radius: 5.5))
      ctx.setFillColor(spec.side)
      ctx.fillPath()
      // The top, down by its press.
      let top = CGRect(x: box.minX, y: box.minY + CommandBarKeys.travel * press, width: key.top.width, height: key.top.height)
      let topPath = Shapes.continuous(top, radius: 5)
      // The emboss's shadow, fading out as it goes down.
      if shown < 1, i < spec.shadows.count, let shadow = spec.shadows[i] {
        ctx.saveGState()
        ctx.setAlpha(1 - shown)
        drawStretched(shadow.image, center: shadow.center, scale: scale,
                      in: CGRect(x: top.minX - KeyStripLayer.reach, y: top.minY - KeyStripLayer.reach,
                                 width: shadow.size.width, height: shadow.size.height), ctx: ctx)
        ctx.restoreGState()
      }
      // The glass: white from the top to the bottom.
      if let gradient = CGGradient(colorsSpace: space, colors: [spec.glassTop, spec.glassBottom] as CFArray, locations: [0, 1]) {
        ctx.saveGState()
        ctx.addPath(topPath)
        ctx.clip()
        ctx.drawLinearGradient(gradient, start: CGPoint(x: top.midX, y: top.minY), end: CGPoint(x: top.midX, y: top.maxY), options: [])
        ctx.restoreGState()
      }
      // A tint through the glass, faded in with the press.
      if let tint, tinted > 0 {
        ctx.saveGState()
        ctx.setAlpha(tinted)
        ctx.addPath(topPath)
        ctx.setFillColor(tint)
        ctx.fillPath()
        ctx.restoreGState()
      }
      // The rim, inside the edge.
      ctx.addPath(Shapes.continuous(top.insetBy(dx: 0.25, dy: 0.25), radius: 4.75))
      ctx.setStrokeColor(spec.rim)
      ctx.setLineWidth(0.5)
      ctx.strokePath()
      // The emboss's light, fading out as it goes down.
      if shown < 1, i < spec.lights.count, let light = spec.lights[i] {
        ctx.saveGState()
        ctx.setAlpha(1 - shown)
        drawUpright(light, in: CGRect(x: top.minX, y: top.minY, width: CGFloat(light.width) / scale,
                                      height: CGFloat(light.height) / scale), ctx: ctx)
        ctx.restoreGState()
      }
      // The glyph, centered on the top (where its layer sat), in its ink: secondary, primary at 85 % emphasized, the one
      // over the other while the emphasis changes.
      let g = key.glyphSize
      let glyphRect = CGRect(x: top.minX + (top.width - g.width) / 2, y: top.minY + (top.height - g.height) / 2, width: g.width, height: g.height)
      if emphasis < 1, let quiet = key.quietGlyph {
        ctx.saveGState()
        ctx.setAlpha(1 - emphasis)
        drawUpright(quiet, in: glyphRect, ctx: ctx)
        ctx.restoreGState()
      }
      if emphasis > 0, let loud = key.emphasizedGlyph {
        ctx.saveGState()
        ctx.setAlpha(emphasis)
        drawUpright(loud, in: glyphRect, ctx: ctx)
        ctx.restoreGState()
      }
      ctx.endTransparencyLayer()
      ctx.restoreGState()
    }
    return ctx.makeImage()
  }

  /// `image` the right way up in `rect` (the context's y runs down).
  private static func drawUpright(_ image: CGImage, in rect: CGRect, ctx: CGContext) {
    ctx.saveGState()
    ctx.translateBy(x: rect.minX, y: rect.maxY)
    ctx.scaleBy(x: 1, y: -1)
    ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
    ctx.restoreGState()
  }

  /// `image` over `rect` with its corners kept and its middle (`center`, unit rect, as a layer's `contentsCenter`)
  /// stretched: the nine pieces.
  private static func drawStretched(_ image: CGImage, center: CGRect, scale: CGFloat, in rect: CGRect, ctx: CGContext) {
    let w = CGFloat(image.width), h = CGFloat(image.height)
    // Whole pixels of the picture for each cap.
    let left = (center.minX * w).rounded(), right = ((1 - center.maxX) * w).rounded()
    let topCap = (center.minY * h).rounded(), bottom = ((1 - center.maxY) * h).rounded()
    let columns: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
      (0, left, rect.minX, rect.minX + left / scale),
      (left, w - right, rect.minX + left / scale, rect.maxX - right / scale),
      (w - right, w, rect.maxX - right / scale, rect.maxX),
    ]
    let rows: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
      (0, topCap, rect.minY, rect.minY + topCap / scale),
      (topCap, h - bottom, rect.minY + topCap / scale, rect.maxY - bottom / scale),
      (h - bottom, h, rect.maxY - bottom / scale, rect.maxY),
    ]
    for (sx0, sx1, dx0, dx1) in columns where sx1 > sx0 && dx1 > dx0 {
      for (sy0, sy1, dy0, dy1) in rows where sy1 > sy0 && dy1 > dy0 {
        guard let piece = image.cropping(to: CGRect(x: sx0, y: sy0, width: sx1 - sx0, height: sy1 - sy0)) else { continue }
        drawUpright(piece, in: CGRect(x: dx0, y: dy0, width: dx1 - dx0, height: dy1 - dy0), ctx: ctx)
      }
    }
  }
}

/// One drawn strip: its picture at rest, and a press's frames drawn from `progress`, a property of its own that Core
/// Animation springs from 0 to 1 (`from` → `to`): the presentation layer draws each frame (`needsDisplay(forKey:)`). At
/// rest (`progress` 1, the model layer) it shows `rest`, drawn once per state.
final class KeyStripLayer: CALayer {
  /// Room round the strip for the emboss's shadow (`Emboss.reach`).
  static let reach: CGFloat = 8

  @NSManaged var progress: CGFloat
  var spec: KeyStripSpec?
  var from = KeyStripState()
  var to = KeyStripState()
  var rest: CGImage?

  override init() {
    super.init()
    progress = 1
  }

  override init(layer: Any) {
    super.init(layer: layer)
    if let other = layer as? KeyStripLayer {
      spec = other.spec
      from = other.from
      to = other.to
      rest = other.rest
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override class func needsDisplay(forKey key: String) -> Bool {
    key == "progress" || super.needsDisplay(forKey: key)
  }

  override class func defaultValue(forKey key: String) -> Any? {
    key == "progress" ? NSNumber(value: 1.0) : super.defaultValue(forKey: key)
  }

  /// No implicit animation: a press's spring is added by `BarKeys`.
  override class func defaultAction(forKey event: String) -> CAAction? { NSNull() }

  override func display() {
    let t = progress
    if t == 1, let rest {
      contents = rest
      return
    }
    guard let spec else { return }
    contents = KeyStripDrawing.render(spec, from.mixed(to: to, t))
  }
}
