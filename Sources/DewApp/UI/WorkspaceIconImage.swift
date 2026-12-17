import AppKit
import DewCore

/// A workspace's icon as an image, in Core Graphics: an emoji as text, a letter as `<x>.circle.fill`, an SF Symbol, the
/// catalog's own symbols (`SidebarGlyph`), at the font's size and never clipped; with `maxGlyphWidth`, a symbol wider
/// than that is fitted to 6 pt less; a loaded image or site icon filled into `size` and rounded by
/// `imageCornerRadius`, its fallback glyph until it loads.
@MainActor
enum WorkspaceIconImage {
  struct Drawn {
    let image: CGImage
    /// From the box's top left (a glyph overflows its box, centered).
    let frame: CGRect
    var scale: CGFloat = 2
    /// An SF Symbol at its own size: the symbol, and where its image is in `image` (points from the top left).
    var symbol: SymbolImages.Rendered? = nil
    var symbolOrigin: CGPoint = .zero
    /// The symbol's ink middle in its image (points, y down: `SymbolImages.inkMiddle`).
    var symbolInkMiddle: CGPoint?

    /// For an SF Symbol at its own size: where `frame` starts across so the symbol's ink is centered on `midX` (the
    /// glyph's own width, not the box's), on a pixel (an ink middle can be a quarter point at 2x). Centering the box and
    /// snapping the glyph inside it put an odd-width glyph half a point over, a pixel right on screen (measured:
    /// house.fill, 21 pt, in the workspace title's 25 pt column). Nil for anything else.
    func ownWidthMinX(centeredOn midX: CGFloat) -> CGFloat? {
      symbol.map { Pixel.round(midX - (symbolInkMiddle?.x ?? $0.size.width / 2) - symbolOrigin.x, scale: scale) }
    }

    /// Shows the icon in `layer`, sized to `frame`.
    func apply(to layer: CALayer) {
      layer.contents = image
      layer.contentsScale = scale
    }
  }

  /// An always-there workspace's icon grayed while it's empty (Quick, `Workspace.isGrayedOut`), baked once into the
  /// picture: `.saturation(0)` (its colors' saturation blended to none, its shape (alpha) kept) and, on a light theme
  /// (`light`), `.brightness(-0.45)`, darkened toward the "+" beside it (a pale gray vanished there). No filter on the
  /// layer; the caller's layer opacity (`grayedOpacity`) does the rest.
  static func grayed(_ drawn: Drawn, light: Bool = false) -> Drawn {
    let image = drawn.image
    let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return drawn }
    ctx.draw(image, in: rect)
    ctx.setBlendMode(.saturation)
    ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
    ctx.fill(rect)
    // Back to the icon's own shape: the gray fill covered its transparent parts too.
    ctx.setBlendMode(.destinationIn)
    ctx.draw(image, in: rect)
    if light { darken(ctx, by: 0.45) }
    guard let out = ctx.makeImage() else { return drawn }
    // The picture itself, never the symbol's shape: the gray is baked into it.
    return Drawn(image: out, frame: drawn.frame, scale: drawn.scale)
  }

  /// `.brightness(-amount)` on the context's pixels, as `ShelfPlaceholder.dimmed` reads it (Core Image's
  /// `CIColorControls` brightness in its linear working space: each channel less `amount`, clamped at 0), alpha kept.
  private static func darken(_ ctx: CGContext, by amount: CGFloat) {
    guard let data = ctx.data else { return }
    let p = data.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * ctx.height)
    var table = [UInt8](repeating: 0, count: 256)
    for i in 0..<256 {
      let c = CGFloat(i) / 255
      let lin = c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
      let shifted = max(0, lin - amount)
      let enc = shifted <= 0.0031308 ? shifted * 12.92 : 1.055 * pow(shifted, 1 / 2.4) - 0.055
      table[i] = UInt8(max(0, min(255, (enc * 255).rounded())))
    }
    for y in 0..<ctx.height {
      let row = p + y * ctx.bytesPerRow
      for x in 0..<ctx.width {
        let px = row + x * 4
        let a = Int(px[3])
        guard a > 0 else { continue }
        // Premultiplied: the color itself shifts, then is multiplied by its alpha again.
        for c in 0..<3 {
          let straight = min(255, Int(px[c]) * 255 / a)
          px[c] = UInt8(Int(table[straight]) * a / 255)
        }
      }
    }
  }

  /// The grayed icon's opacity (`grayedOutWorkspaceIcon`): 45 % (60 % on a light theme), a little more (70 %, 80 % light)
  /// while it's the one shown or under the pointer.
  static func grayedOpacity(emphasized: Bool, light: Bool) -> CGFloat {
    emphasized ? (light ? 0.8 : 0.7) : (light ? 0.6 : 0.45)
  }

  /// The image the icon shows, if loaded (`SidebarIconView.imageURL`); reading it follows the loader.
  static func loadedImage(_ icon: WorkspaceIcon) -> NSImage? {
    let url: URL? = switch icon {
    case .symbolOrEmoji: nil
    case .image(let url, _): url
    case .favicon(let site, _): FaviconLoader.faviconURL(forSite: site)
    }
    return url.flatMap { FaviconLoader.shared.entry(for: $0).image }
  }

  /// The icon drawn, with `loaded` (`loadedImage(icon)` as its view's observation read it) for an image or site icon:
  /// drawing reads no state of its own, so a view that draws it in `layout()` reads the loader only in
  /// its observation, which also draws it again once the image loads. With `glyph`
  /// (`SpecialWorkspaceGlyph.glyph(for:)`, read with the icon), Dew's own workspaces draw their tile's glyph at rest in
  /// its place, `fontSize` × 4/3 square as the tiles' (15 pt → 20), centered on the box, in `color` or the label's
  /// (so the Agent hub's title shows its own glyph, not the Dew mark it has stored).
  static func draw(_ icon: WorkspaceIcon, glyph special: SpecialWorkspaceGlyph? = nil, loaded: NSImage?, color: NSColor?, fontSize: CGFloat,
                   weight: NSFont.Weight, box: CGFloat, imageCornerRadius: CGFloat?, maxGlyphWidth: CGFloat?, appearance: NSAppearance,
                   scale: CGFloat) -> Drawn? {
    if let special { return still(special, color: color, side: fontSize * 4 / 3, box: box, appearance: appearance, scale: scale) }
    switch icon {
    case .symbolOrEmoji(let s):
      return glyph(s, color: color, fontSize: fontSize, weight: weight, box: box, maxGlyphWidth: maxGlyphWidth, appearance: appearance, scale: scale)
    case .image(_, let fallback), .favicon(_, let fallback):
      if let image = loaded {
        return render(CGSize(width: box, height: box), box: CGSize(width: box, height: box), appearance: appearance, scale: scale) { rect in
          NSBezierPath(roundedRect: rect, xRadius: imageCornerRadius ?? 0, yRadius: imageCornerRadius ?? 0).addClip()
          let s = image.size
          let k = max(rect.width / max(1, s.width), rect.height / max(1, s.height))
          image.draw(in: CGRect(x: rect.midX - s.width * k / 2, y: rect.midY - s.height * k / 2, width: s.width * k, height: s.height * k))
        }
      }
      return glyph(fallback, color: color, fontSize: fontSize, weight: weight, box: box, maxGlyphWidth: maxGlyphWidth, appearance: appearance, scale: scale)
    }
  }

  /// For callers not yet handed the image (their files' owners move them to `draw(_:loaded:…)`): reads the loader here.
  static func draw(_ icon: WorkspaceIcon, glyph special: SpecialWorkspaceGlyph? = nil, color: NSColor?, fontSize: CGFloat, weight: NSFont.Weight,
                   box: CGFloat, imageCornerRadius: CGFloat?, maxGlyphWidth: CGFloat?, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    draw(icon, glyph: special, loaded: loadedImage(icon), color: color, fontSize: fontSize, weight: weight, box: box,
         imageCornerRadius: imageCornerRadius, maxGlyphWidth: maxGlyphWidth, appearance: appearance, scale: scale)
  }

  /// A special workspace's glyph at rest, `side` square, centered on the box, in `color` or the label's.
  private static func still(_ glyph: SpecialWorkspaceGlyph, color: NSColor?, side: CGFloat, box: CGFloat, appearance: NSAppearance,
                            scale: CGFloat) -> Drawn? {
    let ink = color ?? .labelColor
    return render(CGSize(width: side, height: side), box: CGSize(width: side, height: side), appearance: appearance, scale: scale, ink: ink) { rect in
      guard let c = NSGraphicsContext.current?.cgContext else { return }
      c.saveGState()
      // Points, y down.
      c.translateBy(x: 0, y: rect.height)
      c.scaleBy(x: 1, y: -1)
      SpringGlyph.drawStill(glyph, in: c, size: rect.size)
      c.restoreGState()
      // Its ink over its shape only.
      ink.setFill()
      rect.fill(using: .sourceIn)
    }.map { drawn in
      Drawn(image: drawn.image, frame: CGRect(x: (box - side) / 2, y: (box - side) / 2, width: side, height: side), scale: scale)
    }
  }

  private static func glyph(_ s: String, color: NSColor?, fontSize: CGFloat, weight: NSFont.Weight, box: CGFloat, maxGlyphWidth: CGFloat?,
                            appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    let boxSize = CGSize(width: box, height: box)
    let ink = color ?? .labelColor
    switch SidebarGlyph.resolve(s) {
    case .mark:
      // The Dew mark (Dew Agent's icon) at a glyph's size, in its own colors, centered on whole pixels.
      guard let mark = SymbolImages.image(DewMark.symbol, pointSize: fontSize, weight: weight, color: ink, appearance: appearance, scale: scale) else {
        return nil
      }
      let at = CGPoint(x: IconGlyph.halfUp((box - mark.size.width) / 2, scale: scale), y: IconGlyph.halfUp((box - mark.size.height) / 2, scale: scale))
      let frame = CGRect(x: min(0, at.x), y: min(0, at.y), width: max(box, at.x + mark.size.width) - min(0, at.x),
                         height: max(box, at.y + mark.size.height) - min(0, at.y))
      return render(frame.size, box: frame.size, appearance: appearance, scale: scale) { rect in
        // The picture's y runs up.
        NSGraphicsContext.current?.cgContext.draw(mark.image, in: CGRect(x: rect.minX + at.x - frame.minX, y: rect.maxY - (at.y - frame.minY) - mark.size.height,
                                                                         width: mark.size.width, height: mark.size.height))
      }.map { Drawn(image: $0.image, frame: frame, scale: scale) }
    case .emoji(let emoji):
      // text-size: a workspace's glyph is an icon at the caller's size (callers grow it with `DewType.icon`).
      let text = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: fontSize, weight: weight)])
      let t = text.size()
      // The emoji at its natural size centered in the box: its frame is the text's size rounded up to whole points,
      // its origin on the pixel grid with a half going right and DOWN. Centered at the unrounded size, the bitmap glyph
      // was drawn on a fraction of a pixel: resampled, its ink a row high (measured: every sidebar's workspace
      // tile). The line sits at the frame's top.
      let frame = CGSize(width: ceil(t.width), height: ceil(t.height))
      return render(CGSize(width: max(box, frame.width), height: max(box, frame.height)), box: boxSize, appearance: appearance, scale: scale) { rect in
        // The context's y runs up: the frame's top is its maxY; a half pixel goes down the screen, to the smaller y.
        let x = ((rect.midX - frame.width / 2) * scale + 0.5).rounded(.down) / scale
        let top = ((rect.midY + frame.height / 2) * scale - 0.5).rounded(.up) / scale
        text.draw(at: CGPoint(x: x, y: top - t.height))
      }
    case .symbol(let name):
      guard var image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: fontSize, weight: weight)) else { return nil }
      // Monochrome, in one foreground color (a one-color palette filled a symbol's cut-outs).
      image.isTemplate = true
      if let maxGlyphWidth, image.size.width > maxGlyphWidth {
        // Too wide: fitted at 6 pt less by SwiftUI's rule for a resizable symbol (`.aspectRatio(contentMode: .fit)`):
        // by (w − 4) : (h − 2) of its image's size, the image 2 pt in at each side and 1 pt at the top and bottom of
        // that frame (8 of 8; on a test Mac: house.fill 12.5 pt in 15 pt 186 against the ink
        // fit's 5,007, the `</>` tile glyph and star.fill closer too). The frame's origin on a pixel.
        let target = maxGlyphWidth - 6
        let s = image.size
        let k = target / max(1, s.width - 4)
        let fitted = CGSize(width: target, height: (s.height - 2) * k)
        let at = CGPoint(x: IconGlyph.halfUp((box - fitted.width) / 2, scale: scale), y: IconGlyph.halfUp((box - fitted.height) / 2, scale: scale))
        // Where the whole image goes, from the box's top left (y down).
        let whole = CGRect(x: at.x - 2 * k, y: at.y - k, width: s.width * k, height: s.height * k)
        // AppKit's own bitmap at the point size that makes the image that size (a symbol's image grows with its point
        // size), in quarter points, centered where the scaled image was, on whole pixels: never a bitmap scaled to it.
        let point = max(1, (fontSize * k * 4).rounded() / 4)
        guard let symbol = SymbolImages.image(name, pointSize: point, weight: weight, color: ink, appearance: appearance, scale: scale) else { return nil }
        let placed = CGRect(origin: CGPoint(x: IconGlyph.halfUp(whole.midX - symbol.size.width / 2, scale: scale),
                                            y: IconGlyph.halfUp(whole.midY - symbol.size.height / 2, scale: scale)), size: symbol.size)
        let frame = CGRect(x: min(0, placed.minX), y: min(0, placed.minY), width: 0, height: 0)
        let canvas = CGSize(width: max(box, placed.maxX) - frame.minX, height: max(box, placed.maxY) - frame.minY)
        guard let drawn = render(canvas, box: canvas, appearance: appearance, scale: scale, ink: ink, { rect in
          // The picture's y runs up.
          NSGraphicsContext.current?.cgContext.draw(symbol.image, in: CGRect(x: rect.minX + placed.minX - frame.minX,
                                                                              y: rect.maxY - (placed.minY - frame.minY) - placed.height,
                                                                              width: placed.width, height: placed.height))
        }) else { return nil }
        return Drawn(image: drawn.image, frame: CGRect(origin: frame.origin, size: canvas), scale: scale)
      }
      // At its own size, its ink's middle on the box's (AppKit's image has uneven
      // margins, and centered by its frame the tile's star sat a pixel low), its origin on a pixel (a half going right and
      // down; drawn on the half, the glyph came out blurred a pixel left, measured). The ink is measured once
      // per symbol, size, weight and scale (`SymbolImages.inkMiddle`).
      let symbol = SymbolImages.image(name, pointSize: fontSize, weight: weight, color: ink, appearance: appearance, scale: scale)
      let s = symbol?.size ?? image.size
      let middle = symbol.map { SymbolImages.inkMiddle(name, pointSize: fontSize, weight: weight, of: $0) }
        ?? CGPoint(x: s.width / 2, y: s.height / 2)
      let at = CGPoint(x: IconGlyph.halfUp(box / 2 - middle.x, scale: scale), y: IconGlyph.halfUp(box / 2 - middle.y, scale: scale))
      let frame = CGRect(x: min(0, at.x), y: min(0, at.y), width: max(box, at.x + s.width) - min(0, at.x),
                         height: max(box, at.y + s.height) - min(0, at.y))
      guard let drawn = render(frame.size, box: frame.size, appearance: appearance, scale: scale, ink: ink, { rect in
        // The picture's y runs up.
        let target = CGRect(x: rect.minX + at.x - frame.minX, y: rect.maxY - (at.y - frame.minY) - s.height, width: s.width, height: s.height)
        if let symbol, let ctx = NSGraphicsContext.current?.cgContext {
          // The symbol's own picture in its frame (already in the ink).
          ctx.draw(symbol.image, in: target)
        } else {
          Tint.draw(image, in: target, color: ink)
        }
      }) else { return nil }
      return Drawn(image: drawn.image, frame: frame, scale: scale, symbol: symbol,
                   symbolOrigin: CGPoint(x: at.x - frame.minX, y: at.y - frame.minY), symbolInkMiddle: middle)
    case .custom(let symbol):
      guard let image = DewImage.nsImage(named: symbol.rawValue) else { return nil }
      let height = fontSize * 1.2
      // `SymbolImages`' bitmap at the point size whose image is that tall, centered on whole pixels, not a bitmap scaled to
      // it. (It takes any of Dew's own images: one that isn't a symbol set, as the Tidy broom's art, would come out at its
      // own size, not the height. No workspace icon is one; the scaled draw below is for a name it doesn't know.)
      if let drawn = SymbolImages.image(symbol.rawValue, imageHeight: height, weight: weight, color: ink, appearance: appearance, scale: scale) {
        let at = CGPoint(x: IconGlyph.halfUp((box - drawn.size.width) / 2, scale: scale), y: IconGlyph.halfUp((box - drawn.size.height) / 2, scale: scale))
        let frame = CGRect(x: min(0, at.x), y: min(0, at.y), width: max(box, at.x + drawn.size.width) - min(0, at.x),
                           height: max(box, at.y + drawn.size.height) - min(0, at.y))
        return render(frame.size, box: frame.size, appearance: appearance, scale: scale, ink: ink) { rect in
          // The picture's y runs up.
          NSGraphicsContext.current?.cgContext.draw(drawn.image, in: CGRect(x: rect.minX + at.x - frame.minX,
                                                                           y: rect.maxY - (at.y - frame.minY) - drawn.size.height,
                                                                           width: drawn.size.width, height: drawn.size.height))
        }.map { Drawn(image: $0.image, frame: frame, scale: scale) }
      }
      let size = CGSize(width: image.size.width * height / max(1, image.size.height), height: height)
      return render(CGSize(width: max(box, ceil(size.width)), height: max(box, ceil(size.height))), box: boxSize, appearance: appearance,
                    scale: scale, ink: ink) { rect in
        let target = CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
        Tint.draw(image, in: target, color: ink)
      }
    }
  }

  /// `ink`: the color it's drawn in, when known: one past sRGB (the brand's P3 accents) gets a Display P3 bitmap
  /// (`TintBitmap`); none, sRGB.
  private static func render(_ canvas: CGSize, box: CGSize, appearance: NSAppearance, scale: CGFloat, ink: NSColor? = nil,
                             _ body: (CGRect) -> Void) -> Drawn? {
    guard let image = TintBitmap.image(pixelsWide: Int(ceil(canvas.width * scale)), pixelsHigh: Int(ceil(canvas.height * scale)),
                                       points: canvas, inks: ink.map { [$0] } ?? [], appearance: appearance, draw: {
      body(CGRect(x: (canvas.width - box.width) / 2, y: (canvas.height - box.height) / 2, width: box.width, height: box.height))
    }) else { return nil }
    // On whole pixels, a half going right and down: centered on a half point, a 1x screen resamples the bitmap and blurs it.
    let snap = { (v: CGFloat) in IconGlyph.halfUp(v, scale: scale) }
    return Drawn(image: image, frame: CGRect(x: snap((box.width - canvas.width) / 2), y: snap((box.height - canvas.height) / 2),
                                             width: canvas.width, height: canvas.height), scale: scale)
  }
}
