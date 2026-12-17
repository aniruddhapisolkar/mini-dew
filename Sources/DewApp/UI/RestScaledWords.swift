import AppKit
import CoreText
import DewCore

/// Words as SwiftUI draws a `Text` inside a `BouncyButtonStyle` label at rest,
/// with public API only (Core Text, Core Graphics, Core Animation). Not RenderBox: SwiftUI hands such a `Text` to Core
/// Animation as its own layer, and the button's rest `.scaleEffect(0.9999)` is that layer's transform, so Core Animation's
/// own filtering moves the words' edges by a level. Read once (macOS 26.6.2, 1x), and copied here:
/// - **The picture:** an alpha-only bitmap of the glyphs, filled in the color's gray at the color's alpha (so primary at
///   38 % stores 0.85 × 0.38), the line's top at the picture's top (its baseline `height − ascent` from the bottom),
///   glyph origin 0, subpixel positioning and quantisation on. Byte for byte SwiftUI's (0 of 1,168 for "Add favorites"
///   13 pt). Core Animation tints it with the color at full alpha; here the tint is baked into premultiplied BGRA, which
///   composites the same. Core Text rounds the baseline up to a whole device pixel (the same on
///   macOS 26 and 27), so the ½ pt this once added didn't show at 1x but put the words a device pixel high at 2x.
/// - **The layer:** the words' own frame (`Text`'s, the label's minus its 2 pt padding each side), anchor at its top-left,
///   at `center + k × (origin − center)` with a scale `k` transform, `center` being the button label's center (the whole
///   box), linear filters, not opaque.
///
/// Measured against SwiftUI's bouncy `Text`: 1 px of 30,488 over 7 cases (13/11 pt, 38/60/100 %, secondary)
/// in light and dark; the app's labels were 1,317. Only `DEW_RENDER=public` (`RenderPath`) uses it: the top bar's title (13 pt medium, 0 px against SwiftUI's for three titles,
/// its group's 80 % as the layer's own opacity or its parent's).
@MainActor
final class RestScaledWords {
  /// `BouncyButtonStyle`'s scale at rest.
  static let restScale: CGFloat = 0.9999
  static var enabled: Bool { RenderPath.chosen == .public }

  let layer = CALayer()
  private var drawn: (String, CGFloat, CGFloat, CGColor, CGSize, CGFloat)?

  init() {
    layer.isOpaque = false
    layer.anchorPoint = .zero
    layer.contentsGravity = .topLeft
    layer.actions = ["position": NSNull(), "bounds": NSNull(), "transform": NSNull(), "contents": NSNull(), "hidden": NSNull()]
  }

  /// `text` at `size` pt (system font) in `color`, in the words' own `frame` (the parent layer's coordinates), scaled
  /// at rest about `center` (the button label's center, same coordinates). `animation`: the curve a move to a new place
  /// runs on (the top bar's pill moving its words with a shell change); nil: there at once.
  func update(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor, frame: CGRect, center: CGPoint,
              appearance: NSAppearance, scale: CGFloat, animation: Animation? = nil) {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let resolved = color.cgColor(in: appearance).converted(to: srgb, intent: .defaultIntent, options: nil) ?? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    let box = CGSize(width: ceil(frame.width * scale) / scale, height: ceil(frame.height * scale) / scale)
    if drawn.map({ $0.0 != text || $0.1 != size || $0.2 != weight.rawValue || $0.3 != resolved || $0.4 != box || $0.5 != scale }) ?? true {
      layer.contents = Self.picture(text, size: size, weight: weight, color: resolved, box: box, scale: scale)
      layer.contentsScale = scale
      drawn = (text, size, weight.rawValue, resolved, box, scale)
    }
    place(frame: CGRect(origin: frame.origin, size: box), center: center, animation: animation)
  }

  /// Puts the words' layer at `frame` (its picture's box), scaled at rest about `center`, without redrawing it: also while
  /// it's hidden, so a move that shows it again runs from where the last layout had it, not from an old place.
  func place(frame: CGRect, center: CGPoint, animation: Animation? = nil) {
    let k = Self.restScale
    layer.setAffineTransform(CGAffineTransform(scaleX: k, y: k))
    // The anchor is the top-left corner, so the layer's frame origin is its position. Set without a curve, a move with the
    // shell put the words at their new place in the pill at once while the pill's other parts moved there.
    let position = CGPoint(x: center.x + k * (frame.minX - center.x), y: center.y + k * (frame.minY - center.y))
    LayerMotion.set(layer, frame: CGRect(origin: position, size: frame.size), animation: animation)
  }

  /// SwiftUI's mask (above), tinted: premultiplied BGRA, the color at full alpha times the mask.
  static func picture(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: CGColor, box: CGSize, scale: CGFloat) -> CGImage? {
    let width = Int((box.width * scale).rounded()), height = Int((box.height * scale).rounded())
    guard width > 0, height > 0,
          let mask = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                               bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return nil }
    let c = color.components ?? [0, 0, 0, 1]
    let rgb = c.count >= 4 ? Array(c[0..<3]) : [c[0], c[0], c[0]]
    let alpha = c.last ?? 1
    mask.scaleBy(x: scale, y: scale)
    mask.setAllowsFontSubpixelPositioning(true)
    mask.setShouldSubpixelPositionFonts(true)
    mask.setAllowsFontSubpixelQuantization(true)
    mask.setShouldSubpixelQuantizeFonts(true)
    mask.setShouldAntialias(true)
    mask.setFillColor(gray: (rgb[0] + rgb[1] + rgb[2]) / 3, alpha: alpha)
    mask.textMatrix = .identity
    // text-size: `size` is the caller's, already at the Text size it draws at.
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]))
    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
    _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
    // Not `+ ½`: at 2x that's a whole device pixel up (macOS 27's top bar title).
    let baseline = box.height - ascent
    for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
      let count = CTRunGetGlyphCount(run)
      var glyphs = [CGGlyph](repeating: 0, count: count), positions = [CGPoint](repeating: .zero, count: count)
      CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
      CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
      guard let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { continue }
      // swiftlint:disable:next force_cast
      CTFontDrawGlyphs(font as! CTFont, glyphs, positions.map { CGPoint(x: $0.x, y: baseline + $0.y) }, count, mask)
    }
    guard let maskImage = mask.makeImage(),
          let out = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
    let all = CGRect(x: 0, y: 0, width: width, height: height)
    out.clip(to: all, mask: maskImage)
    out.setFillColor(CGColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1))
    out.fill(all)
    return out.makeImage()
  }
}
