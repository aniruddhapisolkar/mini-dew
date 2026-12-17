import AppKit
import CoreImage
import DewCore
import QuartzCore

/// A tile pressed into the glass (Sidebar/Rows/Embossed.swift's `PressedInGlass` and `PressedInLight`, on Core Animation):
/// inside its rounded shape, a shadow along the edges that face up and left and a light along the ones that face down and
/// right, meeting on a line from the bottom-left corner's curve (63° round from the left side) to the middle of the right
/// side. The shadow is a 5 pt stroke, blurred 2 pt, 0.75 pt down, black at 14 % (50 % dark); the light a 4 pt stroke,
/// blurred 1.5 pt, 0.5 pt up, white at 90 % (16 % dark); each shaded by one linear gradient at right angles to the line,
/// fading out just where the other starts. Masked to the shape. Never takes the pointer.
///
/// A workspace open in another window shows this on its workspace row tile (the column's tile can take it too). A layer, so it sits between a
/// tile's chip and its icon. Baked (no blur at rest): the whole look is drawn once into a picture, its
/// contents, and drawn again only when the tile's size, corner, light or dark, or the screen's scale changes; tiles of
/// the same look share one picture.
final class PressedInGlass: StillLayer {
  /// What the shown picture was drawn for.
  private var drawn: Key?

  override init() {
    super.init()
    actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "contents": NSNull(), "hidden": NSNull(),
               "contentsScale": NSNull()]
    contentsGravity = .resize
  }

  override init(layer: Any) { super.init(layer: layer) }

  /// Room round the tile for the 5 pt stroke's outer half and its 2 pt blur.
  static let pad: CGFloat = 10

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Lays it over `rect` (its superlayer's coordinates) with `cornerRadius`, dark or light. Add it to its superlayer
  /// first: its view's window gives the screen's scale. The picture is drawn top-down (a layer's picture shows upright
  /// in a flipped view's layer and an unflipped one alike), so the shadow falls down on screen either way. The scale is
  /// read here only: every view showing one lays out again from `viewDidChangeBackingProperties` (a window moved to a
  /// screen of another scale), so this runs again and redraws when the scale changed.
  @MainActor
  func update(rect: CGRect, cornerRadius: CGFloat, dark: Bool) {
    let scale = Picture.screenScale(of: self)
    let key = Key(width: rect.width, height: rect.height, cornerRadius: cornerRadius, dark: dark, scale: scale)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    frame = rect
    if drawn != key {
      drawn = key
      contentsScale = scale
      contents = Picture.image(key)
    }
    CATransaction.commit()
  }

  // MARK: The picture

  struct Key: Hashable {
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    let dark: Bool
    let scale: CGFloat
  }

  /// The baked pictures: drawn on the main thread, kept by look.
  @MainActor
  enum Picture {
    /// The scale of the screen the layer is on: its nearest view's window's, else the main screen's.
    static func screenScale(of layer: CALayer) -> CGFloat {
      var l: CALayer? = layer
      while let current = l {
        if let view = current.delegate as? NSView, let window = view.window { return window.backingScaleFactor }
        l = current.superlayer
      }
      return NSScreen.main?.backingScaleFactor ?? 2
    }

    /// Baked pictures by look (tiles of one size and appearance share one; a handful at most in use).
    private static var pictures: [Key: CGImage] = [:]

    static func image(_ key: Key) -> CGImage? {
      if let cached = pictures[key] { return cached }
      guard let image = draw(key) else { return nil }
      if pictures.count >= 32 { pictures.removeAll() }
      pictures[key] = image
      return image
    }

    /// Core Image in sRGB (as the layers composite), only while drawing a picture.
    private static let blurContext: CIContext = {
      let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
      return CIContext(options: [.workingColorSpace: srgb, .outputColorSpace: srgb])
    }()

    private static let pad = PressedInGlass.pad
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// A bitmap `size` points at `scale`, drawn top-down in points.
    private static func context(_ size: CGSize, scale: CGFloat) -> CGContext? {
      let width = Int((size.width * scale).rounded()), height = Int((size.height * scale).rounded())
      guard width > 0, height > 0,
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
      context.scaleBy(x: scale, y: scale)
      context.translateBy(x: 0, y: size.height)
      context.scaleBy(x: 1, y: -1)
      return context
    }

    /// The tile's look: each stroke shaded by its gradient and blurred (`PressedInGlass`'s `.stroke(gradient)` and
    /// `.blur`), moved up or down, all cut to the tile's shape (`.mask(shape)`).
    private static func draw(_ key: Key) -> CGImage? {
      let size = CGSize(width: key.width, height: key.height)
      guard size.width > 0, size.height > 0, let out = context(size, scale: key.scale) else { return nil }
      let local = CGRect(origin: .zero, size: size)
      let axis = Axis(size: size, cornerRadius: key.cornerRadius)
      out.addPath(Shapes.continuous(local, radius: key.cornerRadius))
      out.clip()
      for (width, blur, dy, stops) in [
        (CGFloat(5), CGFloat(2), CGFloat(0.75), axis.shadowStops(peak: key.dark ? 0.5 : 0.14)),
        (CGFloat(4), CGFloat(1.5), CGFloat(-0.5), axis.lightStops(peak: key.dark ? 0.16 : 0.9)),
      ] {
        // The whole stroke is drawn and blurred (half of it lies outside the tile, and its blur bleeds back in), so its
        // surface is the tile grown by `pad`; the gradient keeps the tile's own unit points.
        let surface = CGSize(width: size.width + 2 * pad, height: size.height + 2 * pad)
        guard let part = stroke(surface: surface, tile: local, width: width, cornerRadius: key.cornerRadius, axis: axis,
                                stops: stops, scale: key.scale, blur: blur) else { continue }
        // Upright in the top-down space: shown `dy` points down (the shadow) or up (the light).
        let place = CGRect(x: -pad, y: -pad + dy, width: surface.width, height: surface.height)
        out.saveGState()
        out.translateBy(x: place.minX, y: place.maxY)
        out.scaleBy(x: 1, y: -1)
        out.draw(part, in: CGRect(origin: .zero, size: place.size))
        out.restoreGState()
      }
      return out.makeImage()
    }

    /// One stroke on its padded surface: the gradient inside the stroke's outline, blurred `blur` points.
    private static func stroke(surface: CGSize, tile: CGRect, width: CGFloat, cornerRadius: CGFloat, axis: Axis,
                               stops: [(color: CGColor, location: CGFloat)], scale: CGFloat, blur: CGFloat) -> CGImage? {
      guard let c = context(surface, scale: scale) else { return nil }
      let path = Shapes.continuous(tile.offsetBy(dx: pad, dy: pad), radius: cornerRadius)
      c.addPath(path.copy(strokingWithWidth: width, lineCap: .butt, lineJoin: .miter, miterLimit: 10))
      c.clip()
      func point(_ u: CGPoint) -> CGPoint { CGPoint(x: u.x * tile.width + pad, y: u.y * tile.height + pad) }
      guard let gradient = CGGradient(colorsSpace: srgb, colors: stops.map(\.color) as CFArray,
                                      locations: stops.map(\.location)) else { return nil }
      // As a gradient layer: its end colors carry on past its ends.
      c.drawLinearGradient(gradient, start: point(axis.start), end: point(axis.end),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
      guard let sharp = c.makeImage() else { return nil }
      let extent = CGRect(x: 0, y: 0, width: sharp.width, height: sharp.height)
      let blurred = CIImage(cgImage: sharp).applyingGaussianBlur(sigma: Double(blur * scale))
      return blurContext.createCGImage(blurred.cropped(to: extent), from: extent)
    }
  }

  /// `PressedInLight`: where the shadow ends and the light starts, and the shading across the tile. One linear gradient at
  /// right angles to the line from the bottom-left corner's curve (63° round) to the middle of the right side, from the
  /// tile's farthest point on the shadow's side to its farthest on the light's.
  struct Axis {
    let start: CGPoint
    let end: CGPoint
    /// Where the line falls between `start` and `end`.
    let line: CGFloat

    init(size: CGSize, cornerRadius: CGFloat) {
      let w = max(size.width, 1), h = max(size.height, 1)
      let r = min(cornerRadius, w / 2, h / 2)
      let turn = 63 * Double.pi / 180
      let a = CGPoint(x: r - r * cos(turn), y: h - r + r * sin(turn))
      let b = CGPoint(x: w, y: h / 2)
      let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
      let length = max(hypot(b.x - a.x, b.y - a.y), 0.001)
      let n = CGVector(dx: (a.y - b.y) / length, dy: (b.x - a.x) / length)
      let reach = [CGPoint(x: 0, y: 0), CGPoint(x: w, y: 0), CGPoint(x: 0, y: h), CGPoint(x: w, y: h)]
        .map { ($0.x - mid.x) * n.dx + ($0.y - mid.y) * n.dy }
      let near = reach.min() ?? -1, far = reach.max() ?? 1
      start = CGPoint(x: (mid.x + near * n.dx) / w, y: (mid.y + near * n.dy) / h)
      end = CGPoint(x: (mid.x + far * n.dx) / w, y: (mid.y + far * n.dy) / h)
      line = -near / max(far - near, 0.001)
    }

    /// Black: full over the top-left, still 80 % three quarters of the way to the line, none on it.
    func shadowStops(peak: Double) -> [(color: CGColor, location: CGFloat)] {
      [(NSColor.black.withAlphaComponent(peak).cgColor, 0), (NSColor.black.withAlphaComponent(peak * 0.8).cgColor, line * 0.75),
       (NSColor.black.withAlphaComponent(0).cgColor, line), (NSColor.black.withAlphaComponent(0).cgColor, 1)]
    }

    /// White: none on the line, three quarters of it a quarter of the way to the bottom-right corner, full there.
    func lightStops(peak: Double) -> [(color: CGColor, location: CGFloat)] {
      [(NSColor.white.withAlphaComponent(0).cgColor, 0), (NSColor.white.withAlphaComponent(0).cgColor, line),
       (NSColor.white.withAlphaComponent(peak * 0.75).cgColor, line + (1 - line) * 0.25), (NSColor.white.withAlphaComponent(peak).cgColor, 1)]
    }
  }
}
