import AppKit
import DewCore

/// SF Symbols as layer contents (`Image(systemName:)` with `.font(.system(size:weight:))` and a foreground style):
/// AppKit's own bitmap of the symbol in the ink, rendered once per symbol, size, weight, color, appearance and scale.
/// A layer shows one with `apply(to:)`; `image` is for drawing a symbol into something else.
@MainActor
enum SymbolImages {
  struct Rendered {
    let image: CGImage
    let size: CGSize
    let scale: CGFloat
    /// The ink's alpha, which `image`'s alpha carries on top of the glyph's coverage.
    var inkAlpha: CGFloat = 1
    /// A full-color picture, not a glyph to tint: Dew Agent's mark (`DewMark.drawsMark`). Shown as it is, never as a mask.
    var isPicture = false

    /// Where the symbol's frame goes when it's centered in `container` (points, y down), on a pixel at `scale`: a bitmap
    /// started on a half point is resampled over two pixels at 1x, soft.
    func origin(centeredIn container: CGRect, scale: CGFloat) -> CGPoint {
      CGPoint(x: Pixel.round(container.midX - size.width / 2, scale: scale), y: Pixel.round(container.midY - size.height / 2, scale: scale))
    }

    /// Shows the symbol as `layer`'s contents.
    func apply(to layer: CALayer) {
      layer.contents = image
      layer.contentsScale = scale
    }
  }

  private struct Key: Hashable {
    var name: String
    var pointSize: CGFloat
    var weight: CGFloat
    var color: String
    var scale: CGFloat
  }

  private static var cache: [Key: Rendered] = [:]

  /// At most this many bitmaps kept: past it the cache starts again (a symbol is re-rendered in about half a millisecond).
  /// A walk through every command bar row, recent pages and Lazy Search kept about 300 at 1x or 2x.
  static let cacheLimit = 1024

  private struct InkKey: Hashable {
    var name: String
    var pointSize: CGFloat
    var weight: CGFloat
    var scale: CGFloat
  }

  private static var inkMiddles: [InkKey: CGPoint] = [:]

  /// The middle of `rendered`'s ink (`name` at `pointSize` and `weight`, as `image` drew it), in points from its top
  /// left (y down), for centering a symbol by what it shows rather than by AppKit's image, whose margins are uneven (the
  /// workspace tile's star sat a pixel low by its frame). The bitmap's bytes are read once per symbol, size, weight and
  /// scale, when a workspace icon first asks (`WorkspaceIconImage`), never per draw or layout, and the same in any
  /// color: the glyph's coverage over 1/8, whatever the ink's alpha (the cutoff scaled by it). The image's own middle
  /// when it has no ink.
  static func inkMiddle(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, of rendered: Rendered) -> CGPoint {
    let key = InkKey(name: name, pointSize: pointSize, weight: weight.rawValue, scale: rendered.scale)
    if let known = inkMiddles[key] { return known }
    let cutoff = Int((32 * min(1, max(0, rendered.inkAlpha))).rounded())
    let middle = IconGlyph.inkPixels(rendered.image, cutoff: cutoff).map { CGPoint(x: $0.midX / rendered.scale, y: $0.midY / rendered.scale) }
      ?? CGPoint(x: rendered.size.width / 2, y: rendered.size.height / 2)
    inkMiddles[key] = middle
    return middle
  }

  private static var inkAboveBottom: [InkKey: CGFloat] = [:]

  /// How far down AppKit's own picture of `name` at `pointSize` and `weight` (`height` points tall) the middle of its ink
  /// sits, in points, for a view that shows that picture and places it by its ink, as beside words (design rule S6):
  /// `inkMiddle` counted from the bottom, where both pictures start, since the measured bitmap rounds up to whole pixels
  /// at the top. Measured once per symbol and size from a bitmap that isn't kept: only the number is. Nil for an unknown
  /// symbol.
  static func inkMiddle(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, inPictureOfHeight height: CGFloat,
                        appearance: NSAppearance) -> CGFloat? {
    let key = InkKey(name: name, pointSize: pointSize, weight: weight.rawValue, scale: 2)
    if let known = inkAboveBottom[key] { return height - known }
    guard let rendered = render(name, pointSize: pointSize, weight: weight, color: .labelColor, appearance: appearance, scale: 2) else { return nil }
    let above = rendered.size.height - inkMiddle(name, pointSize: pointSize, weight: weight, of: rendered).y
    inkAboveBottom[key] = above
    return height - above
  }

  private static var spoken: [String: (isSymbol: Bool, name: String?)] = [:]

  /// Dew's upright classic extensions puzzle symbol (C1-smooth vector outline matched to the top bar's 1.4 pt stroke).
  static let extensionsPuzzleSymbol = "dew.extensions.puzzle"

  /// Whether `name` is an SF Symbol, and what VoiceOver calls it (its description: "Search", "Forward"); not a symbol
  /// (an emoji, a letter), or one with no description: nil. Looked up once per name.
  static func spokenName(_ name: String) -> (isSymbol: Bool, name: String?) {
    if let known = spoken[name] { return known }
    if name == Self.extensionsPuzzleSymbol {
      let found: (isSymbol: Bool, name: String?) = (true, "Extensions")
      spoken[name] = found
      return found
    }
    // Dew's own pin (`DewSymbol.pin`…) is the system's pin turned: VoiceOver says the system symbol's name ("Pin").
    if name.hasPrefix("dew."), DewSymbol(rawValue: name) != nil { return spokenName(String(name.dropFirst(4))) }
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    let found = (isSymbol: image != nil, name: image?.accessibilityDescription.map(titleCased))
    spoken[name] = found
    return found
  }

  /// A symbol's description with each word capitalized: AppKit says "split view horizontally left", "report", "link";
  /// this gives "Split View Horizontally Left", "Report", "Link". A name SwiftUI gave a symbol of
  /// its own ("Paste" for doc.on.clipboard) isn't carried.
  static func titleCased(_ text: String) -> String {
    var out = ""
    var upper = true
    for character in text {
      out += upper ? character.uppercased() : String(character)
      upper = character == " " || character == "-"
    }
    return out
  }

  private struct FitKey: Hashable {
    var name: String
    var pointSize: CGFloat
    var weight: CGFloat
    var box: CGSize
    var scale: CGFloat
  }

  /// Each fitted symbol's point size and its ink as drawn there (points from its image's top left, y down).
  private static var fits: [FitKey: (pointSize: CGFloat, ink: CGRect)] = [:]

  /// `name` fitted to `box` by its ink (`.resizable().aspectRatio(.fit)` on a symbol): AppKit's own bitmap at the point
  /// size whose ink fits, never a bitmap scaled. AppKit rasterises a symbol on whole pixels of its own image and resamples
  /// that raster when it's drawn at another size or a fraction of a pixel off, so a symbol scaled to a box came out soft
  /// (a 1.5 pt stroke over three or four pixels at 1x).
  /// - The point size starts at `pointSize` times the fit of its ink at `pointSize`, in quarter points, and steps down until
  ///   the ink fits the box: the rows and columns it covers past 1/8, read at 2x even for a 1x screen (half a pixel: at 1x
  ///   a curve's outer column is under 1/8, and a disc fitted there came out a pixel wider than its box). So 1x and 2x pick
  ///   one point size.
  /// - The bitmap kept is the one at `scale` (made again at 1x); `ink`, where its ink is in it to a fraction of a pixel
  ///   (points from its top left, y down), for centering it.
  /// - Found once per symbol, size, weight, box and scale; no bitmap but the one kept stays in the cache.
  static func fitted(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, in box: CGSize, color: NSColor,
                     appearance: NSAppearance, scale: CGFloat) -> (rendered: Rendered, ink: CGRect)? {
    let key = FitKey(name: name, pointSize: pointSize, weight: weight.rawValue, box: box, scale: scale)
    if let fit = fits[key] {
      return image(name, pointSize: fit.pointSize, weight: weight, color: color, appearance: appearance, scale: scale).map { ($0, fit.ink) }
    }
    guard box.width > 0, box.height > 0, pointSize > 0 else { return nil }
    let probe = max(scale, 2)
    // Measured in opaque black, so the size found doesn't depend on which color asks first.
    func measured(_ size: CGFloat, at scale: CGFloat) -> (rendered: Rendered, ink: (whole: CGRect, exact: CGRect))? {
      render(name, pointSize: size, weight: weight, color: .black, appearance: appearance, scale: scale).flatMap { r in ink(of: r).map { (r, $0) } }
    }
    guard let start = measured(pointSize, at: probe)?.ink.whole, start.width > 0, start.height > 0 else { return nil }
    var size = max(1, ((pointSize * min(box.width / start.width, box.height / start.height)) * 4).rounded(.down) / 4)
    while let m = measured(size, at: probe) {
      if m.ink.whole.width <= box.width + 0.001 && m.ink.whole.height <= box.height + 0.001 || size <= 1 {
        // The bitmap at the screen's scale in the color asked for, centered by its ink (in black at that scale: the one
        // measured at 2x).
        guard let exact = probe == scale ? m.ink.exact : measured(size, at: scale)?.ink.exact,
              let shown = image(name, pointSize: size, weight: weight, color: color, appearance: appearance, scale: scale) else { return nil }
        fits[key] = (size, exact)
        return (shown, exact)
      }
      size -= 0.25
    }
    return nil
  }

  /// Where `rendered` has ink, in points from its top left (y down): `whole`, the rows and columns with coverage over 1/8
  /// (the cutoff scaled by the ink's alpha, as `inkMiddle`'s); `exact`, the same with each edge moved in by how little of
  /// its outermost row or column is covered. A soft edge row is a whole pixel of `whole`, which at 1x centered a glyph up
  /// to a pixel off; `exact` reads a curve's tangent column as almost nothing, so a disc fitted by it came out a pixel big.
  private static func ink(of rendered: Rendered) -> (whole: CGRect, exact: CGRect)? {
    let image = rendered.image
    let w = image.width, h = image.height
    guard w > 0, h > 0 else { return nil }
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drew else { return nil }
    // Coverage 0...1 of the glyph itself: alpha over the ink's own alpha. Rows run from the picture's top.
    let full = max(1, 255 * min(1, max(0, rendered.inkAlpha)))
    var rows = [CGFloat](repeating: 0, count: h), columns = [CGFloat](repeating: 0, count: w)
    for row in 0..<h {
      for x in 0..<w {
        let a = min(1, CGFloat(pixels[(row * w + x) * 4 + 3]) / full)
        if a > rows[row] { rows[row] = a }
        if a > columns[x] { columns[x] = a }
      }
    }
    let cutoff: CGFloat = 1.0 / 8
    guard let top = rows.firstIndex(where: { $0 > cutoff }), let bottom = rows.lastIndex(where: { $0 > cutoff }),
          let left = columns.firstIndex(where: { $0 > cutoff }), let right = columns.lastIndex(where: { $0 > cutoff }) else { return nil }
    let minX = CGFloat(left) + 1 - columns[left], maxX = CGFloat(right) + columns[right]
    let minY = CGFloat(top) + 1 - rows[top], maxY = CGFloat(bottom) + rows[bottom]
    let s = rendered.scale
    return (CGRect(x: CGFloat(left) / s, y: CGFloat(top) / s, width: CGFloat(right - left + 1) / s, height: CGFloat(bottom - top + 1) / s),
            CGRect(x: minX / s, y: minY / s, width: max(0, maxX - minX) / s, height: max(0, maxY - minY) / s))
  }

  private struct HeightKey: Hashable {
    var name: String
    var height: CGFloat
    var weight: CGFloat
  }

  private static var heights: [HeightKey: CGFloat] = [:]

  /// The point size at which `name`'s image is `height` tall, or the closest to it (in quarter points): for a symbol
  /// shown at a given height (a badge, a hat), drawn at its own size rather than scaled to it. AppKit sizes a symbol's
  /// image in whole points, so the size the image's growth predicts is checked a point either side, quarter by
  /// quarter (one guess put a 14 pt hat at 13). Only images are made, nothing drawn; kept per symbol, height and
  /// weight. Nil for an unknown symbol.
  static func pointSize(_ name: String, imageHeight height: CGFloat, weight: NSFont.Weight = .regular) -> CGFloat? {
    let key = HeightKey(name: name, height: height, weight: weight.rawValue)
    if let known = heights[key] { return known }
    guard height > 0, let probe = symbolImage(name, pointSize: height, weight: weight), probe.size.height > 0 else { return nil }
    let guess = max(1, (height * height / probe.size.height * 4).rounded() / 4)
    var best = (size: guess, off: CGFloat.infinity)
    for step in -4...4 {
      let size = guess + CGFloat(step) / 4
      guard size >= 1, let image = symbolImage(name, pointSize: size, weight: weight) else { continue }
      let off = abs(image.size.height - height)
      // The closest height; between equals, the size nearer the guess.
      if off < best.off - 0.001 || abs(off - best.off) <= 0.001 && abs(size - guess) < abs(best.size - guess) { best = (size, off) }
    }
    heights[key] = best.size
    return best.size
  }

  /// `name` whose image is `height` tall (`pointSize(_:imageHeight:)`), as `image` draws it: a badge or a hat shown at a
  /// height, at its own size, not a bitmap of another size scaled to it. Its size is whole pixels, about `height` tall.
  /// For a symbol (an SF Symbol or one of Dew's symbol sets): another of Dew's images takes no point size, and comes out
  /// at its own.
  static func image(_ name: String, imageHeight height: CGFloat, weight: NSFont.Weight = .regular, color: NSColor,
                    appearance: NSAppearance, scale: CGFloat) -> Rendered? {
    pointSize(name, imageHeight: height, weight: weight).flatMap {
      image(name, pointSize: $0, weight: weight, color: color, appearance: appearance, scale: scale)
    }
  }

  /// The symbol (an SF Symbol, else one of Dew's own: `DewSymbol`, DewCore's catalog) at `pointSize` and `weight`.
  private static func symbolImage(_ name: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage? {
    (NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? DewImage.nsImage(named: name))?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight, scale: .medium))
  }

  /// `name` at `pointSize` in `color`, resolved in `appearance`; nil for an unknown symbol.
  static func image(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, color: NSColor,
                    appearance: NSAppearance, scale: CGFloat) -> Rendered? {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("symbols.image", launchTally) }
    // Dew Agent's icon: the picked mark, in gray only for the closed chat button (`DewMark.drawsMark`).
    if DewMark.drawsMark(name) {
      let side = DewMark.side(forPointSize: pointSize)
      guard let mark = DewMarkImage.image(points: side, monochrome: name == DewMark.monochrome, appearance: appearance, scale: scale) else { return nil }
      return Rendered(image: mark, size: CGSize(width: side, height: side), scale: scale, isPicture: true)
    }
    let key = key(name, pointSize: pointSize, weight: weight, color: color, appearance: appearance, scale: scale)
    if let cached = cache[key] { return cached }
    guard let rendered = render(name, pointSize: pointSize, weight: weight, color: color, appearance: appearance, scale: scale) else { return nil }
    store(rendered, key: key)
    return rendered
  }

  private static func key(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor, appearance: NSAppearance,
                          scale: CGFloat) -> Key {
    let resolved = resolve(color, in: appearance)
    return Key(name: name, pointSize: pointSize, weight: weight.rawValue,
               color: "\(resolved.redComponent),\(resolved.greenComponent),\(resolved.blueComponent),\(resolved.alphaComponent)",
               scale: scale)
  }

  private static func resolve(_ color: NSColor, in appearance: NSAppearance) -> NSColor {
    var resolved = color
    appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.extendedSRGB) ?? color }
    return resolved
  }

  private static func store(_ rendered: Rendered, key: Key) {
    if cache.count >= cacheLimit { cache.removeAll(keepingCapacity: true) }
    cache[key] = rendered
  }

  /// `name` at `pointSize` drawn into a bitmap of its own, not kept (`image` keeps it).
  private static func render(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor, appearance: NSAppearance,
                             scale: CGFloat) -> Rendered? {
    let resolved = resolve(color, in: appearance)
    if name == Self.extensionsPuzzleSymbol {
      return renderExtensionsPuzzle(pointSize: pointSize, color: resolved, appearance: appearance, scale: scale)
    }
    // Monochrome: one color over the whole glyph, its cut-outs left clear (a one-color palette painted every layer:
    // `questionmark.circle.fill` came out a plain disc with no "?").
    guard let symbol = symbolImage(name, pointSize: pointSize, weight: weight) else { return nil }
    symbol.isTemplate = true
    let size = symbol.size
    // Keep loaded's still mug: room under it (`KeepMarkGlyph.roomBelow`), so whatever centers it centers its handle.
    let below = name == DewSymbol.keepLoaded.rawValue ? (size.height * KeepMarkGlyph.roomBelow * scale).rounded() / scale : 0
    // The bitmap is whole pixels, the symbol drawn in it at the screen's scale from its bottom left, and its size (what a
    // layer is sized to) is those pixels. Where AppKit's size isn't whole pixels (a fractional point size, as the
    // stoplights' glyph drawn at 12 × its fit), a bitmap made to fill its whole pixels and then shown at the fractional
    // size was resampled twice.
    let pixels = CGSize(width: (size.width * scale).rounded(.up), height: (size.height * scale).rounded(.up) + below * scale)
    let pixelSize = CGSize(width: pixels.width / scale, height: pixels.height / scale)
    // In Display P3 when the ink is past sRGB (mandarin and the other brand colors), else sRGB as before (`TintBitmap`).
    let drawn = TintBitmap.image(pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height), points: pixelSize, inks: [resolved],
                                 appearance: appearance) {
      // The template's coverage at the color's alpha, then the color over it (`Tint`).
      Tint.draw(symbol, in: CGRect(origin: CGPoint(x: 0, y: below), size: size), color: resolved)
    }
    guard let cg = drawn else { return nil }
    return Rendered(image: cg, size: pixelSize, scale: scale, inkAlpha: resolved.alphaComponent)
  }

  /// Renders Dew's upright classic extensions puzzle (`extensionsPuzzleSymbol`: top knob, right knob, left notch)
  /// with C1-tangent arcs at the top bar's 1.4 pt rounded outline weight.
  private static func renderExtensionsPuzzle(pointSize: CGFloat, color: NSColor, appearance: NSAppearance,
                                             scale: CGFloat) -> Rendered? {
    let canvas: CGFloat = max(12, (pointSize * 1.45).rounded())
    let pixels = Int((canvas * scale).rounded(.up))
    let pixelSize = CGSize(width: CGFloat(pixels) / scale, height: CGFloat(pixels) / scale)
    let unit = pointSize / 15.5
    let strokeW = 1.42 * unit
    let drawn = TintBitmap.image(pixelsWide: pixels, pixelsHigh: pixels, points: pixelSize, inks: [color], appearance: appearance) {
      guard let ctx = NSGraphicsContext.current?.cgContext else { return }
      ctx.setStrokeColor(color.cgColor)
      ctx.setLineWidth(strokeW)
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)

      // Smooth C1-tangent puzzle tab/notch along segment p0 -> p1. For a clockwise path in y-up coords, left normal
      // (-uy, ux) points outside the polygon (+1 = outward knob, -1 = inward notch, 0 = flat).
      func addPuzzleSegment(_ path: CGMutablePath, from p0: CGPoint, to p1: CGPoint, tab: Int,
                            knobR: CGFloat = 1.78, knobD: CGFloat = 1.65, fillet: CGFloat = 0.55) {
        if tab == 0 { path.addLine(to: p1); return }
        let dx = p1.x - p0.x, dy = p1.y - p0.y
        let len = hypot(dx, dy)
        guard len > 0.01 else { path.addLine(to: p1); return }
        let ux = dx / len, uy = dy / len
        let sign = CGFloat(tab)
        let nx = -uy * sign, ny = ux * sign
        let mx = (p0.x + p1.x) / 2, my = (p0.y + p1.y) / 2
        let r = knobR * unit, d = knobD * unit, f = fillet * unit
        let xf = sqrt(max(0.01, (r + f) * (r + f) - (d - f) * (d - f)))
        let f1 = CGPoint(x: mx - ux * xf + nx * f, y: my - uy * xf + ny * f)
        let cb = CGPoint(x: mx + nx * d, y: my + ny * d)
        let f2 = CGPoint(x: mx + ux * xf + nx * f, y: my + uy * xf + ny * f)
        let e1 = CGPoint(x: mx - ux * xf, y: my - uy * xf)
        let t1 = CGPoint(x: f1.x + (cb.x - f1.x) * (f / (r + f)), y: f1.y + (cb.y - f1.y) * (f / (r + f)))
        let t2 = CGPoint(x: f2.x + (cb.x - f2.x) * (f / (r + f)), y: f2.y + (cb.y - f2.y) * (f / (r + f)))
        let e2 = CGPoint(x: mx + ux * xf, y: my + uy * xf)
        path.addLine(to: e1)
        path.addArc(center: f1, radius: f, startAngle: atan2(e1.y - f1.y, e1.x - f1.x),
                    endAngle: atan2(t1.y - f1.y, t1.x - f1.x), clockwise: sign < 0)
        path.addArc(center: cb, radius: r, startAngle: atan2(t1.y - cb.y, t1.x - cb.x),
                    endAngle: atan2(t2.y - cb.y, t2.x - cb.x), clockwise: sign > 0)
        path.addArc(center: f2, radius: f, startAngle: atan2(t2.y - f2.y, t2.x - f2.x),
                    endAngle: atan2(e2.y - f2.y, e2.x - f2.x), clockwise: sign < 0)
        path.addLine(to: p1)
      }

      let cx = pixelSize.width / 2, cy = pixelSize.height / 2
      let bw = 11.4 * unit, bh = 11.4 * unit
      let rect = CGRect(x: cx - bw / 2 - 1.4 * unit, y: cy - bh / 2 - 1.4 * unit, width: bw, height: bh)
      let x0 = rect.minX, x1 = rect.maxX, y0 = rect.minY, y1 = rect.maxY
      let r = 2.0 * unit
      let path = CGMutablePath()
      path.move(to: CGPoint(x: x0 + r, y: y1))
      addPuzzleSegment(path, from: CGPoint(x: x0 + r, y: y1), to: CGPoint(x: x1 - r, y: y1), tab: 1)
      path.addArc(center: CGPoint(x: x1 - r, y: y1 - r), radius: r, startAngle: .pi / 2, endAngle: 0, clockwise: true)
      addPuzzleSegment(path, from: CGPoint(x: x1, y: y1 - r), to: CGPoint(x: x1, y: y0 + r), tab: 1)
      path.addArc(center: CGPoint(x: x1 - r, y: y0 + r), radius: r, startAngle: 0, endAngle: -.pi / 2, clockwise: true)
      addPuzzleSegment(path, from: CGPoint(x: x1 - r, y: y0), to: CGPoint(x: x0 + r, y: y0), tab: 0)
      path.addArc(center: CGPoint(x: x0 + r, y: y0 + r), radius: r, startAngle: -.pi / 2, endAngle: -.pi, clockwise: true)
      addPuzzleSegment(path, from: CGPoint(x: x0, y: y0 + r), to: CGPoint(x: x0, y: y1 - r), tab: -1)
      path.addArc(center: CGPoint(x: x0 + r, y: y1 - r), radius: r, startAngle: .pi, endAngle: .pi / 2, clockwise: true)
      path.closeSubpath()
      ctx.addPath(path)
      ctx.strokePath()
    }
    guard let cg = drawn else { return nil }
    return Rendered(image: cg, size: pixelSize, scale: scale, inkAlpha: color.alphaComponent)
  }
}

/// The app's E2E click targets and UI anchors (UIAnchors.swift's registry, which the specs and Help's guides read): a
/// view registers under its id.
@MainActor
enum ViewAnchors {
  /// Tags `view` under `id` while it's in a window, for E2E tests only (under `--e2e`, not a perf run's
  /// `--e2e-frames=off`).
  ///
  /// A view tagged again from the same place with another id drops the id it had from there: a reused row (a divider
  /// shown for another one, a send button that became Stop) no longer reports its old id. Ids it got from other places
  /// stay (a view can carry two), and so do ids from the same place in the same run-loop turn (a loop giving one view
  /// several ids).
  ///
  /// An id Help's guides may point at (`UIAnchors.catalog`): tagged under one, the view is tagged in every build, as
  /// `anchor` does.
  ///
  /// A setup button keeps the id in every build as its `focusKey`: a list made again gives the focus to the new view
  /// with the same id.
  static func tag(_ view: NSView, _ id: String, fileID: StaticString = #fileID, line: UInt = #line) {
    (view as? SetupButton)?.focusKey = id
    guard isAnchor(id) ? UIAnchors.enabled : UIAnchors.underE2E else { return }
    place(view, id, site: "\(fileID):\(line)")
  }

  /// The catalog's ids and its patterns' fixed parts, read once.
  private static let cataloged: (ids: Set<String>, prefixes: [String]) = {
    let entries = UIAnchors.catalog
    return (Set(entries.filter { !$0.isPattern }.map(\.id)), entries.filter(\.isPattern).map(\.prefix))
  }()

  /// `settings.<key>` for a Settings row titled `title` (`UIAnchors.settingPlaces`' label, or an AI feature's switch
  /// that syncs, `when: feature.syncs`). "Search from any app" carries its keys in its title ("… with ⌥Space"). A row
  /// with no setting of its own that Settings' search jumps to (Default browser, Site Search, App icon, Folders…) is
  /// `preferences.find.<id>`, by the same titles.
  static func settingAnchor(forRowTitle title: String) -> String? {
    if let key = settingTitles[title] { return "settings.\(key)" }
    if title.hasPrefix("Search from anywhere") { return "settings.search-from-any-app" }
    return SettingsSearch.rowAnchor(forTitle: title).map { "preferences.find.\($0)" }
  }

  private static let settingTitles: [String: String] = {
    var byTitle: [String: String] = [:]
    for (key, place) in UIAnchors.settingPlaces where place.category != nil { byTitle[place.label] = key }
    for feature in AIFeature.synced { byTitle[feature.title] = feature.settingKey }
    return byTitle
  }()

  /// `id` is one Help's guides may point at (`UIAnchors.Entry.matches`).
  static func isAnchor(_ id: String) -> Bool {
    cataloged.ids.contains(id) || cataloged.prefixes.contains { id.hasPrefix($0) && id.count > $0.count }
  }

  /// Tags `view` under `id` in every build (`.uiAnchor`: what Help's guides may point at, `UIAnchors.catalog`); none with
  /// `--ui-anchors=off`. Ids, reuse and places as `tag`'s.
  static func anchor(_ view: NSView, _ id: String, fileID: StaticString = #fileID, line: UInt = #line) {
    guard UIAnchors.enabled else { return }
    place(view, id, site: "\(fileID):\(line)")
  }

  /// `anchor` only while `shown` (`.uiAnchor(_:when:)`: a row's buttons, on the row in front or under the pointer), so a
  /// long list doesn't carry a probe per row; not shown, this place's probe goes.
  static func anchor(_ view: NSView, _ id: String, when shown: Bool, fileID: StaticString = #fileID, line: UInt = #line) {
    let site = "\(fileID):\(line)"
    guard UIAnchors.enabled, shown else {
      for case let probe as Probe in view.subviews where probe.site == site { probe.removeFromSuperview() }
      return
    }
    place(view, id, site: site)
  }

  private static func place(_ view: NSView, _ id: String, site: String) {
    let now = turn
    var has = false
    for case let probe as Probe in view.subviews {
      if probe.id == id {
        has = true
        if probe.site == site { probe.turn = now }
      } else if probe.site == site, probe.turn != now {
        probe.removeFromSuperview()
      }
    }
    // Tagging again under the same id keeps one probe.
    if has { return }
    let probe = Probe(id: id, site: site, turn: now)
    probe.frame = view.bounds
    probe.autoresizingMask = [.width, .height]
    view.addSubview(probe)
  }

  /// Takes every tag off `view` (what it marked isn't shown any more).
  static func untag(_ view: NSView) {
    for probe in view.subviews where probe is Probe { probe.removeFromSuperview() }
  }

  /// Takes the tag `id` off `view`, keeping its others (a row's button that is also a Help anchor).
  static func untag(_ view: NSView, id: String) {
    for case let probe as Probe in view.subviews where probe.id == id { probe.removeFromSuperview() }
  }

  /// The run-loop turn tags are made in: it moves on once the turn that tagged ends.
  private static var currentTurn = 0
  private static var turnEnding = false
  private static var turn: Int {
    if !turnEnding {
      turnEnding = true
      DispatchQueue.main.async {
        currentTurn += 1
        turnEnding = false
      }
    }
    return currentTurn
  }

  private final class Probe: NSView {
    let id: String
    /// Where it was tagged from and in which turn (`tag`).
    let site: String
    var turn: Int
    init(id: String, site: String, turn: Int) {
      self.id = id
      self.site = site
      self.turn = turn
      super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated(unsafe) private var sizeObserver: NSObjectProtocol?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window != nil { UIAnchors.register(self, id: id) } else { UIAnchors.unregister(self, id: id) }
    }

    /// Its view's whole bounds, always: an NSScrollView tiles its own subviews and never resizes others by their
    /// autoresizing mask, so a probe on one (the Workspaces sheet's strip, a Settings page's `preferences.<page>.list`)
    /// stayed as wide as the view was when tagged, or zero, and was never found.
    override func viewDidMoveToSuperview() {
      super.viewDidMoveToSuperview()
      if let sizeObserver { NotificationCenter.default.removeObserver(sizeObserver) }
      sizeObserver = nil
      guard let host = superview else { return }
      frame = host.bounds
      host.postsFrameChangedNotifications = true
      sizeObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: host,
                                                            queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, let host = self.superview, self.frame != host.bounds else { return }
          self.frame = host.bounds
        }
      }
    }

    deinit {
      if let sizeObserver { NotificationCenter.default.removeObserver(sizeObserver) }
    }
  }
}

extension NSImage {
  /// An SF Symbol by name, else one of Dew's own symbols (`DewSymbol`, DewCore's catalog: the diagonal pin), for code that
  /// takes a symbol's name and draws it itself (menus, Settings' shortcut rows, `IconGlyph`).
  static func symbol(named name: String) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? DewImage.nsImage(named: name)
  }
}
