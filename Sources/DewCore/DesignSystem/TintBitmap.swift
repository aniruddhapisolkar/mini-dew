import AppKit

/// An 8-bit bitmap for a glyph drawn in an ink (an SF Symbol in a color, a key cap in the accent), kept as a layer's
/// contents, in a color space that holds the ink. Inks inside sRGB (grays, label colors, the system's colors), or none
/// given, draw in sRGB, byte for byte as the old device-RGB bitmaps did. An ink past sRGB (the brand's Display P3 colors:
/// mandarin, raspberry, fig, and the accents made from them) draws in Display P3: an sRGB bitmap clipped mandarin to a
/// duller orange than a mandarin fill next to it. Either way the bitmap is 4 bytes a pixel.
public enum TintBitmap {

  /// Whether `ink`, as `appearance` draws it (the current drawing appearance when nil), is past sRGB.
  public static func isPastSRGB(_ ink: NSColor, in appearance: NSAppearance? = nil) -> Bool {
    var resolved: NSColor?
    if let appearance {
      appearance.performAsCurrentDrawingAppearance { resolved = ink.usingColorSpace(.extendedSRGB) }
    } else {
      resolved = ink.usingColorSpace(.extendedSRGB)
    }
    guard let c = resolved else { return false }
    return isOutside(c.redComponent) || isOutside(c.greenComponent) || isOutside(c.blueComponent)
  }

  /// A component outside 0…1, past a hair of rounding.
  private static func isOutside(_ component: CGFloat) -> Bool {
    let slack: CGFloat = 1.0 / 1024
    return component < -slack || component > 1 + slack
  }

  /// The color space for a bitmap drawn in `inks`: Display P3 when any is past sRGB, else sRGB.
  public static func space(for inks: [NSColor], in appearance: NSAppearance? = nil) -> NSColorSpace {
    inks.contains { isPastSRGB($0, in: appearance) } ? .displayP3 : .sRGB
  }

  /// A bitmap of `pixelsWide` × `pixelsHigh` in `space(for: inks)`, with `draw` run in an AppKit context on it in points:
  /// `points` across the whole bitmap (as an `NSBitmapImageRep`'s `size`), y up from the bottom left, in `appearance`
  /// (dynamic colors resolve to it) when given. Nil for an empty size.
  ///
  /// The bitmap is the device-RGB rep the glyphs always had, retagged before drawing: an AppKit context on a rep whose
  /// `size` is in points carries the scale in its base transform, so shadows (blur and offset) stay in points. A
  /// `CGContext` scaled with `scaleBy` left them in pixels: a 2x key cap's shadow came out half as wide.
  public static func image(pixelsWide: Int, pixelsHigh: Int, points: CGSize, inks: [NSColor], appearance: NSAppearance? = nil,
                           draw: () -> Void) -> CGImage? {
    guard pixelsWide > 0, pixelsHigh > 0, points.width > 0, points.height > 0,
          let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: space(for: inks, in: appearance)) else { return nil }
    rep.size = points
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    if let appearance { appearance.performAsCurrentDrawingAppearance(draw) } else { draw() }
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage
  }
}
