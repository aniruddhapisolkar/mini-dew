import AppKit
import DewCore

/// Draws into a bitmap at the screen's scale, in an appearance (dynamic colors resolve to it), for a layer's contents.
@MainActor
enum Raster {
  /// The bitmap `draw` makes for `size`: whole pixels at `scale`, its size those pixels in points (a hair over a whole pixel
  /// is not another one). A layer showing it is sized to this, not to `size`: a fractional size squeezed the bitmap by
  /// under a pixel, resampling every edge in it.
  static func size(_ size: CGSize, scale: CGFloat) -> CGSize {
    CGSize(width: ((size.width * scale) - 0.0001).rounded(.up) / scale, height: ((size.height * scale) - 0.0001).rounded(.up) / scale)
  }

  /// `body` drawn at 1:1 in a bitmap of `size(size, scale:)` (y up from its bottom left): never stretched to fill the
  /// whole pixels, so a fractional size leaves a sliver clear at the top and right rather than resampling the picture,
  /// and the caller shows it at `size(size, scale:)`. `fill`: a picture (a photo, a site's icon, text in a layer sized
  /// to `size`) stretched over the whole pixels, as a layer of `size` stretches it back: filling its edge matters more
  /// than resampling it. `inks`: the colors it draws, so one past sRGB (the brand's P3 accents) gets a Display P3 bitmap
  /// (`TintBitmap`); none, sRGB.
  static func draw(size: CGSize, scale: CGFloat, appearance: NSAppearance, fill: Bool = false, inks: [NSColor] = [],
                   _ body: () -> Void) -> CGImage? {
    let whole = fill ? size : Self.size(size, scale: scale)
    let pixels = fill ? CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
      : CGSize(width: (whole.width * scale).rounded(), height: (whole.height * scale).rounded())
    guard size.width > 0, size.height > 0 else { return nil }
    return TintBitmap.image(pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height), points: whole, inks: inks,
                            appearance: appearance, draw: body)
  }
}
