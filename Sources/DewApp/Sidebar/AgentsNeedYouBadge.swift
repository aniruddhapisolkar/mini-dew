import AppKit
import DewCore

/// The Agents tile's ✋ (`AgentsNeedYouBadge`, in AppKit), seen from any workspace while an agent needs the person: the
/// hand symbol (semibold) in the accent, ringed in `ring` (the bar's color) so it reads over the tile's corner at 1x.
/// The ring is the glyph drawn 1.5 pt out in eight directions behind it.
@MainActor
enum AgentsNeedYouBadge {
  /// The badge's picture and its size (the glyph's, plus 1.5 pt each side for the ring).
  static func image(size: CGFloat = 11, accent: NSColor, ring: NSColor, appearance: NSAppearance, scale: CGFloat) -> (image: CGImage, size: CGSize)? {
    guard let glyph = SymbolImages.image("hand.raised.fill", pointSize: size, weight: .semibold, color: accent, appearance: appearance, scale: scale),
          let ringGlyph = SymbolImages.image("hand.raised.fill", pointSize: size, weight: .semibold, color: ring, appearance: appearance, scale: scale)
    else { return nil }
    let canvas = CGSize(width: glyph.size.width + 3, height: glyph.size.height + 3)
    guard let image = Raster.draw(size: canvas, scale: scale, appearance: appearance, inks: [accent, ring], {
      guard let context = NSGraphicsContext.current?.cgContext else { return }
      let base = CGRect(x: 1.5, y: 1.5, width: glyph.size.width, height: glyph.size.height)
      for i in 0..<8 {
        let angle = Double(i) * .pi / 4
        // y up here: the ring's angle turns y down.
        context.draw(ringGlyph.image, in: base.offsetBy(dx: 1.5 * cos(angle), dy: -1.5 * sin(angle)))
      }
      context.draw(glyph.image, in: base)
    }) else { return nil }
    return (image, canvas)
  }
}
