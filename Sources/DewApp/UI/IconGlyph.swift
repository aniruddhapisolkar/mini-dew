import AppKit
import DewCore

/// An `IconSpec` drawn as an image (DewCore/UI/Icons/IconGlyph.swift's `IconGlyph`, in Core Graphics), by the same rules:
/// glyphs (SF Symbols, the catalog's own, emoji) in a `size` × `height` box and never clipped to it, a symbol at the
/// font's size (or, `templateRendering`, scaled to fit the box), a loaded remote image filled into the box and clipped to
/// `imageCornerRadius`; an image not loaded yet shows its fallback glyph. The Dew mark's fallback (`DewMark.symbol`:
/// a page's icon in Lazy Search and the command bar) is the quiet placeholder while the image is still looked for, and the
/// Dew mark once it's known to be missing (`CommandImageCache.foundNothing`; `DewMarkGlyph`, `FaviconPlaceholder`).
@MainActor
enum IconGlyph {
  struct Drawn {
    let image: CGImage
    /// Where the image goes, from the box's top left (a glyph wider than its box overflows it, centered).
    let frame: CGRect
    var scale: CGFloat = 2
    /// An SF Symbol drawn at its own size (`natural`): the symbol as `SymbolImages` draws it.
    var symbol: SymbolImages.Rendered? = nil

    /// Shows the icon in `layer`, sized to `frame`.
    func apply(to layer: CALayer) {
      layer.contents = image
      layer.contentsScale = scale
    }
  }

  struct Style {
    var color: NSColor?
    var fontSize: CGFloat
    var weight: NSFont.Weight = .regular
    var size: CGFloat
    var height: CGFloat
    var imageCornerRadius: CGFloat?
    var templateRendering = false
    var wantsAccent = false
    /// The key caps' theme (`.shortcuts`); nil: the static colors.
    var palette: Palette? = nil
  }

  static func draw(_ icon: IconSpec, _ style: Style, cache: CommandImageCache?, offline: Bool, appearance: NSAppearance,
                   scale: CGFloat) -> Drawn? {
    switch icon {
    case .symbol(let name):
      return text(name, style, appearance: appearance, scale: scale)
    case .custom(let name):
      return custom(name, style, appearance: appearance, scale: scale)
    case .favicon(let page, let fallback):
      let url = FaviconURL.forPage(page)
      if let url, let image = cache?.image(for: url, wantsAccent: style.wantsAccent, offline: offline) {
        return remote(image, style, scale: scale, plateOn: appearance)
      }
      if fallback == DewMark.symbol, let url, let cache, !cache.foundNothing(for: url) {
        return placeholder(style, appearance: appearance, scale: scale)
      }
      return text(fallback, style, appearance: appearance, scale: scale)
    case .image(let url, let fallback):
      if let image = cache?.image(for: url, wantsAccent: style.wantsAccent, offline: offline) { return remote(image, style, scale: scale) }
      if fallback == DewMark.symbol, let cache, !cache.foundNothing(for: url) {
        return placeholder(style, appearance: appearance, scale: scale)
      }
      return text(fallback, style, appearance: appearance, scale: scale)
    case .asset(let name):
      guard let image = NSImage(named: name) else { return nil }
      return fitted(image, in: CGSize(width: style.size, height: style.height), tint: nil, appearance: appearance, scale: scale)
    case .workspaceGlyph(let id):
      guard let glyph = SpecialWorkspaceGlyph(rawValue: id) else { return nil }
      return workspaceGlyph(glyph, style, appearance: appearance, scale: scale)
    case .drawn(let id):
      return drawn(id, style, appearance: appearance, scale: scale)
    }
  }

  /// A drawn symbol (`SymbolImages.drawn`) at the font's size and weight, as an SF Symbol is (`natural`): never scaled to
  /// the box. Nil when it isn't here: the caller shows its own icon.
  // Design exception I6: a symbol drawn for the person is still, as the SF Symbols beside it are: no parts springing out
  // on hover.
  /// While its outline is still being made off the main thread, an empty picture the size it will be (its estimated
  /// box at the font's size, rounded up to whole pixels as `SymbolImages.drawn` rounds it): the slot is held, not filled with another icon that then swaps.
  private static func drawn(_ id: String, _ style: Style, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    guard let uuid = DrawnSymbol.id(from: id) else { return nil }
    let box = CGSize(width: style.size, height: style.height)
    if case .pending = DrawnSymbolCatalog.state(uuid, weight: style.weight.rawValue) {
      guard let svg = DrawnSymbolCatalog.symbol(uuid)?.svg,
            let estimate = DrawnSymbolOutline.estimatedBox(svg, weight: style.weight.rawValue) else { return nil }
      let k = style.fontSize / 100
      let size = CGSize(width: ((k * estimate.width * scale) - 0.0001).rounded(.up) / scale,
                        height: ((k * estimate.height * scale) - 0.0001).rounded(.up) / scale)
      return natural(NSImage(size: size), box: box, tint: nil, appearance: appearance, scale: scale)
    }
    guard let symbol = SymbolImages.drawn(uuid, pointSize: style.fontSize, weight: style.weight, color: style.color ?? .labelColor,
                                          appearance: appearance, scale: scale) else { return nil }
    return natural(NSImage(cgImage: symbol.image, size: symbol.size), box: box, tint: nil,
                   appearance: appearance, scale: scale, symbol: symbol, ink: style.color ?? .labelColor)
  }

  /// `IconGlyph`'s `.workspaceGlyph`: the tile's glyph at rest, square on the box's smaller side and centered, in the
  /// style's color or the label's (`WorkspaceIconImage`'s still glyph).
  private static func workspaceGlyph(_ glyph: SpecialWorkspaceGlyph, _ style: Style, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    let side = min(style.size, style.height)
    let ink = style.color ?? .labelColor
    let square = CGSize(width: side, height: side)
    return render(square, box: square, appearance: appearance, scale: scale, ink: ink) { rect in
      guard let c = NSGraphicsContext.current?.cgContext else { return }
      c.saveGState()
      // `SpringGlyph`'s canvas: points, y down.
      c.translateBy(x: 0, y: rect.height)
      c.scaleBy(x: 1, y: -1)
      SpringGlyph.drawStill(glyph, in: c, size: rect.size)
      c.restoreGState()
      // Its ink over its shape only.
      ink.setFill()
      rect.fill(using: .sourceIn)
    }.map { drawn in
      Drawn(image: drawn.image, frame: CGRect(x: (style.size - side) / 2, y: (style.height - side) / 2, width: side, height: side),
            scale: scale)
    }
  }

  /// `DewMarkGlyph(size:height:)`: the mark of the pick as last applied (`DewImage.logoChoice`), square, fitted in the
  /// `size` × `height` box and centered, in the surface's Light or Dark.
  /// `glyph`: Dew Agent's icon in a glyph's place (a custom symbol, `.custom(DewMark.symbol)`), the mark at the font's
  /// size as a glyph is, within the box when there is one.
  private static func dewMark(_ style: Style, monochrome: Bool = false, glyph: Bool = false, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    let boxSide = min(style.size, style.height)
    let side = !glyph ? boxSide : boxSide > 0 ? min(boxSide, DewMark.side(forPointSize: style.fontSize)) : DewMark.side(forPointSize: style.fontSize)
    guard side > 0, let image = DewMarkImage.image(points: side, icon: DewImage.logoChoice, monochrome: monochrome, appearance: appearance, scale: scale) else {
      return nil
    }
    return Drawn(image: image, frame: CGRect(x: (style.size - side) / 2, y: (style.height - side) / 2, width: side, height: side),
                 scale: scale)
  }

  /// `FaviconPlaceholder(size:)` in the box: `app.fill` stretched to `size` square at 10 %, centered.
  private static func placeholder(_ style: Style, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    let side = style.size
    let pixels = Int((side * scale).rounded())
    guard pixels > 0, let symbol = SymbolImages.image("app.fill", pointSize: side, color: .labelColor, appearance: appearance, scale: scale),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.setAlpha(0.1)
    context.interpolationQuality = .high
    context.draw(symbol.image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    guard let image = context.makeImage() else { return nil }
    return Drawn(image: image, frame: CGRect(x: 0, y: (style.height - side) / 2, width: side, height: side), scale: scale)
  }

  private static func text(_ name: String, _ style: Style, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    guard !name.isEmpty else { return nil }
    // The Dew mark as a symbol (a page's fallback icon): filling its box.
    if DewMark.drawsMark(name) { return dewMark(style, monochrome: name == DewMark.monochrome, appearance: appearance, scale: scale) }
    let box = CGSize(width: style.size, height: style.height)
    // Moved Side Page buttons use the same drawn glyph in the title bar and sidebar rows.
    if name == BarButtons.panelSymbol(false) || name == BarButtons.panelSymbol(true) {
      let size = TopBarButton.panelSize
      guard let image = TopBarButton.panelImage(name, ink: style.color ?? .labelColor, appearance: appearance, scale: scale) else { return nil }
      return Drawn(image: image, frame: CGRect(x: (box.width - size.width) / 2, y: (box.height - size.height) / 2,
                                               width: size.width, height: size.height), scale: scale)
    }
    switch IconTextKind.classify(name) {
    case .emoji(let emoji):
      // text-size: an icon at the caller's size (its symbols too): callers grow it with `DewType.icon`.
      let string = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: style.fontSize)])
      let s = string.size()
      let canvas = CGSize(width: max(box.width, ceil(s.width)), height: max(box.height, ceil(s.height)))
      return render(canvas, box: box, appearance: appearance, scale: scale) { rect in
        string.draw(at: CGPoint(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2))
      }
    case .custom(let symbol):
      return custom(symbol.rawValue, style, appearance: appearance, scale: scale)
    case .symbol(let symbol):
      let config = NSImage.SymbolConfiguration(pointSize: style.fontSize, weight: style.weight)
      guard let image = NSImage.symbol(named: symbol)?.withSymbolConfiguration(config) else { return nil }
      let tint = style.color ?? .labelColor
      if style.templateRendering {
        return fittedSymbol(symbol, style, box: box, tint: tint, appearance: appearance, scale: scale)
      }
      return natural(image, box: box, tint: tint, appearance: appearance, scale: scale,
                     symbol: SymbolImages.image(symbol, pointSize: style.fontSize, weight: style.weight, color: tint, appearance: appearance, scale: scale))
    }
  }

  private static func custom(_ name: String, _ style: Style, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    // Dew Agent's icon, the Dew mark as a custom symbol: at a glyph's size.
    if DewMark.drawsMark(name) { return dewMark(style, monochrome: name == DewMark.monochrome, glyph: true, appearance: appearance, scale: scale) }
    guard let image = DewImage.nsImage(named: name) else { return nil }
    // A symbol asset at the font's point size and weight (scaling the whole image, its padding with it, to 1.2 × the
    // size drew Settings' AI tab glyph 18 × 19 px against the reference capture's 21 × 21 at 19 pt medium; measured
    // 19 Nov).
    if let symbol = image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: style.fontSize, weight: style.weight)) {
      // `SymbolImages`' own bitmap of it (its catalog's symbols too), drawn on whole pixels, not a tinted copy drawn again.
      let tint = style.color ?? .labelColor
      return natural(symbol, box: CGSize(width: style.size, height: style.height), tint: tint, appearance: appearance, scale: scale,
                     symbol: SymbolImages.image(name, pointSize: style.fontSize, weight: style.weight, color: tint, appearance: appearance, scale: scale))
    }
    // At the font's size (the catalog's symbols are drawn as text would be), never scaled to the box.
    let height = style.fontSize * 1.2
    let sized = NSImage(size: CGSize(width: image.size.width * height / max(1, image.size.height), height: height), flipped: false) { rect in
      image.draw(in: rect)
      return true
    }
    return natural(sized, box: CGSize(width: style.size, height: style.height), tint: style.color ?? .labelColor,
                   appearance: appearance, scale: scale)
  }

  /// A glyph at its own size, centered on the box (overflowing it when wider), its origin on a pixel, a half going right
  /// and down (drawn on the half, the glyph came out blurred a pixel left).
  /// `symbol`: the same SF Symbol from `SymbolImages`, drawn in its own frame.
  /// `ink`: the color `symbol` is already drawn in, when `tint` is nil.
  private static func natural(_ image: NSImage, box: CGSize, tint: NSColor?, appearance: NSAppearance, scale: CGFloat,
                              symbol: SymbolImages.Rendered? = nil, ink: NSColor? = nil) -> Drawn? {
    // The symbol's own frame when there is one.
    let s = symbol?.size ?? image.size
    // From the box's top left, y down.
    let at = CGPoint(x: halfUp((box.width - s.width) / 2, scale: scale), y: halfUp((box.height - s.height) / 2, scale: scale))
    let frame = CGRect(x: min(0, at.x), y: min(0, at.y), width: max(box.width, at.x + s.width) - min(0, at.x),
                       height: max(box.height, at.y + s.height) - min(0, at.y))
    guard frame.width > 0, frame.height > 0,
          let drawn = render(frame.size, box: frame.size, appearance: appearance, scale: scale, ink: tint ?? ink, { rect in
            // The picture's y runs up.
            let target = CGRect(x: rect.minX + at.x - frame.minX, y: rect.maxY - (at.y - frame.minY) - s.height, width: s.width, height: s.height)
            if let symbol, let ctx = NSGraphicsContext.current?.cgContext {
              // The symbol's own picture in its frame (already in the ink).
              ctx.draw(symbol.image, in: target)
            } else {
              draw(image, in: target, tint: tint)
            }
          }) else { return nil }
    return Drawn(image: drawn.image, frame: frame, scale: scale, symbol: symbol)
  }

  /// An image (a bundled asset) fitted in the box, keeping its aspect, centered. Symbols are fitted by `fittedSymbol`.
  private static func fitted(_ image: NSImage, in box: CGSize, tint: NSColor?, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    let s = image.size
    guard s.width > 0, s.height > 0 else { return nil }
    let k = min(box.width / s.width, box.height / s.height)
    let whole = CGRect(x: (box.width - s.width * k) / 2, y: (box.height - s.height * k) / 2, width: s.width * k, height: s.height * k)
    let dx = max(0, -whole.minX, whole.maxX - box.width), dy = max(0, -whole.minY, whole.maxY - box.height)
    let canvas = CGSize(width: box.width + 2 * ceil(dx), height: box.height + 2 * ceil(dy))
    return render(canvas, box: box, appearance: appearance, scale: scale, ink: tint) { rect in
      draw(image, in: whole.offsetBy(dx: rect.minX, dy: rect.minY), tint: tint)
    }
  }

  /// A symbol fitted to the box by its ink (`SymbolImages.fitted`: AppKit's bitmap at the point size that fits, never
  /// scaled), its ink centered in the box and its origin on a pixel. The picture is the symbol's own; a glyph overflowing
  /// the box overflows it, centered.
  private static func fittedSymbol(_ name: String, _ style: Style, box: CGSize, tint: NSColor, appearance: NSAppearance,
                                   scale: CGFloat) -> Drawn? {
    guard let (symbol, ink) = SymbolImages.fitted(name, pointSize: style.fontSize, weight: style.weight, in: box, color: tint,
                                                  appearance: appearance, scale: scale) else { return nil }
    let at = CGPoint(x: halfUp(box.width / 2 - ink.midX, scale: scale), y: halfUp(box.height / 2 - ink.midY, scale: scale))
    return Drawn(image: symbol.image, frame: CGRect(origin: at, size: symbol.size), scale: scale)
  }

  /// `value` on a pixel, a half going up (right, or down the screen), also below zero (a glyph wider than its box):
  /// SwiftUI's rounding of a view's origin.
  static func halfUp(_ value: CGFloat, scale: CGFloat) -> CGFloat {
    ((value * scale) + 0.5).rounded(.down) / scale
  }

  private static var inkCache: [String: CGRect] = [:]

  /// Where `image` draws ink, in its points (y up): the pixels of the image as `render` draws it (the path every glyph
  /// takes, in its appearance) at 8 × its size, alpha over 1/8. Kept per symbol and size.
  static func inkBounds(_ image: NSImage, key: String, appearance: NSAppearance) -> CGRect? {
    let s = image.size
    guard s.width > 0, s.height > 0 else { return nil }
    if let known = inkCache[key] { return known }
    let k: CGFloat = 8
    guard let drawn = render(s, box: s, appearance: appearance, scale: k, { rect in
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
          }) else { return nil }
    guard let ink = inkPixels(drawn.image) else { return nil }
    let h = CGFloat(drawn.image.height)
    let px = CGFloat(drawn.image.width) / s.width
    let rect = CGRect(x: ink.minX / px, y: (h - ink.maxY) / px, width: ink.width / px, height: ink.height / px)
    inkCache[key] = rect
    return rect
  }

  /// The box of `image`'s ink in its pixels, from its top left (y down): the pixels with alpha over `cutoff` (1/8 by
  /// default).
  nonisolated static func inkPixels(_ image: CGImage, cutoff: Int = 32) -> CGRect? {
    let w = image.width, h = image.height
    guard w > 0, h > 0 else { return nil }
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let drewInto = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drewInto else { return nil }
    // The context's rows run from the top of the picture.
    var minX = w, maxX = -1, minRow = h, maxRow = -1
    for row in 0..<h {
      for x in 0..<w where Int(pixels[row * w * 4 + x * 4 + 3]) > cutoff {
        minX = min(minX, x); maxX = max(maxX, x); minRow = min(minRow, row); maxRow = max(maxRow, row)
      }
    }
    guard maxX >= minX, maxRow >= minRow else { return nil }
    return CGRect(x: minX, y: minRow, width: maxX - minX + 1, height: maxRow - minRow + 1)
  }

  /// A loaded image `.fill`ed into the box, clipped to it and its corners.
  /// `plateOn`: a page's site icon (`.favicon`), which may get `FaviconPlate` on that appearance: a black (or white)
  /// see-through icon on a surface of its own lightness sits on a faint plate 1.5 pt bigger (white at 80 % under a dark
  /// icon, black at 70 % under a light one), its corners 1.5 pt rounder.
  private static func remote(_ image: NSImage, _ style: Style, scale: CGFloat, plateOn appearance: NSAppearance? = nil) -> Drawn? {
    let box = CGSize(width: style.size, height: style.height)
    let s = image.size
    guard s.width > 0, s.height > 0 else { return nil }
    let k = max(box.width / s.width, box.height / s.height)
    let w = s.width * k, h = s.height * k
    var plate: NSColor?
    if let appearance { plate = FaviconInk.of(image)?.plate(onDark: ColorMath.isDark(appearance)) }
    let canvas = plate == nil ? box : CGSize(width: box.width + 3, height: box.height + 3)
    return render(canvas, box: box, appearance: NSAppearance(named: .aqua)!, scale: scale) { rect in
      if let plate {
        let radius = (style.imageCornerRadius ?? 3) + 1.5
        plate.setFill()
        NSBezierPath(roundedRect: rect.insetBy(dx: -1.5, dy: -1.5), xRadius: radius, yRadius: radius).fill()
      }
      if let radius = style.imageCornerRadius {
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
      } else {
        NSBezierPath(rect: rect).addClip()
      }
      image.draw(in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
    }
  }

  private static func draw(_ image: NSImage, in rect: CGRect, tint: NSColor?) {
    guard let tint else { image.draw(in: rect); return }
    // A template's shape in the tint (`foregroundColor`).
    let tinted = NSImage(size: rect.size, flipped: false) { r in
      Tint.draw(image, in: r, color: tint)
      return true
    }
    tinted.draw(in: rect)
  }

  /// Draws into a `canvas`-sized image (y up), `body` given the box centered in it.
  /// `ink`: the color it's drawn in, when known: one past sRGB (the brand's P3 accents) gets a Display P3 bitmap
  /// (`TintBitmap`); none, sRGB.
  private static func render(_ canvas: CGSize, box: CGSize, appearance: NSAppearance, scale: CGFloat, ink: NSColor? = nil,
                             _ body: (CGRect) -> Void) -> Drawn? {
    guard canvas.width > 0, canvas.height > 0,
          let image = TintBitmap.image(pixelsWide: Int(ceil(canvas.width * scale)), pixelsHigh: Int(ceil(canvas.height * scale)),
                                       points: canvas, inks: ink.map { [$0] } ?? [], appearance: appearance, draw: {
      body(CGRect(x: (canvas.width - box.width) / 2, y: (canvas.height - box.height) / 2, width: box.width, height: box.height))
    }) else { return nil }
    return Drawn(image: image, frame: CGRect(x: (box.width - canvas.width) / 2, y: (box.height - canvas.height) / 2,
                                             width: canvas.width, height: canvas.height), scale: scale)
  }
}
