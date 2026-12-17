import AppKit
import DewCore

extension SymbolImages {
  private struct DrawnKey: Hashable {
    var id: UUID
    var svg: String
    var pointSize: CGFloat
    var weight: CGFloat
    var color: String
    var scale: CGFloat
  }

  private static var drawnCache: [DrawnKey: Rendered] = [:]

  /// A drawn symbol (`DrawnSymbol`) as an SF Symbol of `pointSize` and `weight` is drawn: a bitmap in the ink, as
  /// `image` gives one, of its outline at pointSize/100. Its size is the ink's box rounded up to whole pixels (the box
  /// `DrawnSymbolOutline.estimatedBox` holds while the outline is made), the ink centered in it, so a caller centers it by
  /// its frame as it does an SF Symbol. Nil when the symbol isn't here (not synced yet) or can't be drawn: the caller
  /// then shows its own icon.
  static func drawn(_ id: UUID, pointSize: CGFloat, weight: NSFont.Weight = .regular, color: NSColor, appearance: NSAppearance,
                    scale: CGFloat) -> Rendered? {
    guard pointSize > 0, scale > 0, let symbol = DrawnSymbolCatalog.symbol(id),
          let outline = DrawnSymbolCatalog.outline(id, weight: weight.rawValue) else { return nil }
    var resolved = color
    appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.extendedSRGB) ?? color }
    let key = DrawnKey(id: id, svg: symbol.svg, pointSize: pointSize, weight: weight.rawValue,
                       color: "\(resolved.redComponent),\(resolved.greenComponent),\(resolved.blueComponent),\(resolved.alphaComponent)",
                       scale: scale)
    if let cached = drawnCache[key] { return cached }
    if drawnCache.count > 512 { drawnCache.removeAll() }
    let box = outline.boundingBoxOfPath
    guard box.width > 0, box.height > 0 else { return nil }
    let k = pointSize / 100
    let ink = CGSize(width: box.width * k, height: box.height * k)
    // Whole pixels, as `image`'s bitmaps are (a hair under a pixel's edge isn't another pixel).
    let size = CGSize(width: ((ink.width * scale) - 0.0001).rounded(.up) / scale, height: ((ink.height * scale) - 0.0001).rounded(.up) / scale)
    // The outline's y runs down from its top; the bitmap's runs up. The ink centered in the rounded box.
    var place = CGAffineTransform(translationX: (size.width - ink.width) / 2, y: size.height - (size.height - ink.height) / 2)
      .scaledBy(x: k, y: -k)
      .translatedBy(x: -box.minX, y: -box.minY)
    guard let placed = outline.copy(using: &place),
          let fill = CGColor(colorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!,
                             components: [resolved.redComponent, resolved.greenComponent, resolved.blueComponent, resolved.alphaComponent]),
          let picture = Raster.draw(size: size, scale: scale, appearance: appearance, inks: [resolved], {
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            ctx.addPath(placed)
            ctx.setFillColor(fill)
            ctx.fillPath()
          })
    else { return nil }
    let rendered = Rendered(image: picture, size: size, scale: scale, inkAlpha: resolved.alphaComponent)
    drawnCache[key] = rendered
    return rendered
  }
}
