import AppKit
import CoreGraphics
import Foundation

/// The pictures of a drawn symbol (`dew symbol`): AppKit and CoreGraphics only, so a renderer outside the app draws
/// exactly what the app shows.
public enum DrawnSymbolPreview {
  /// Beside it at real size when the place gives none: the top bar's own glyphs.
  public static let defaultNeighbors = ["circle.circle", "arrow.down.circle", "rectangle.split.2x1", "magnifyingglass"]

  static let paper = CGColor(srgbRed: 1, green: 252 / 255, blue: 250 / 255, alpha: 1)
  static let night = CGColor(srgbRed: 0x15 / 255, green: 0x17 / 255, blue: 0x1E / 255, alpha: 1)
  static let lightInk = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.85)
  static let darkInk = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85)

  /// What the drawer sees (PNG, 760 × 380 px): left, the drawing large on the 120-unit grid with the guide circle (100)
  /// and square (90); right, at 16 points (2x) beside `neighbors`, then at 32 points beside the first two of them.
  public static func drawer(_ outline: CGPath, neighbors: [String] = defaultNeighbors, weight: NSFont.Weight = .regular) -> Data? {
    let width = 760, height = 380
    guard let ctx = context(width, height) else { return nil }
    ctx.setFillColor(paper)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // The grid: 3 px a unit, y down from (10, 370).
    ctx.saveGState()
    ctx.translateBy(x: 10, y: 370)
    ctx.scaleBy(x: 3, y: -3)
    ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.06))
    ctx.setLineWidth(1 / 3)
    for i in stride(from: 0, through: 120, by: 10) {
      ctx.move(to: CGPoint(x: CGFloat(i), y: 0)); ctx.addLine(to: CGPoint(x: CGFloat(i), y: 120))
      ctx.move(to: CGPoint(x: 0, y: CGFloat(i))); ctx.addLine(to: CGPoint(x: 120, y: CGFloat(i)))
    }
    ctx.strokePath()
    ctx.setStrokeColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 1, alpha: 0.35))
    ctx.setLineWidth(2 / 3)
    ctx.stroke(CGRect(x: 15, y: 15, width: 90, height: 90))
    ctx.strokeEllipse(in: CGRect(x: 10, y: 10, width: 100, height: 100))
    ctx.addPath(outline)
    ctx.setFillColor(CGColor(gray: 0, alpha: 0.85))
    ctx.fillPath()
    ctx.restoreGState()
    // Real sizes, 2 px a point: 16 pt along y 130 (points), 32 pt along y 60.
    for (pointSize, y, pitch, count) in [(CGFloat(16), CGFloat(130), CGFloat(28), 6), (32, 60, 48, 3)] {
      var x: CGFloat = 200
      drawSymbol(outline, in: ctx, center: CGPoint(x: x, y: y), pointSize: pointSize, scale: 2, ink: lightInk.cgColor)
      for name in neighbors.prefix(count - 1) {
        x += pitch
        drawSF(name, in: ctx, center: CGPoint(x: x, y: y), pointSize: pointSize, weight: weight, scale: 2, ink: lightInk)
      }
    }
    return png(ctx)
  }

  /// The top bar's row at `pointSize` (2x), light over dark: `items` are SF Symbol names or nil for the drawing.
  public static func strip(_ outline: CGPath, items: [String?], pointSize: CGFloat = 16, weight: NSFont.Weight = .regular) -> Data? {
    let pitch: CGFloat = 35, band: CGFloat = 40, scale: CGFloat = 2
    let width = Int((CGFloat(items.count) * pitch + 16) * scale), height = Int(band * 2 * scale)
    guard let ctx = context(width, height) else { return nil }
    for (i, (bg, ink)) in [(paper, lightInk), (night, darkInk)].enumerated() {
      let y0 = CGFloat(1 - i) * band
      ctx.setFillColor(bg)
      ctx.fill(CGRect(x: 0, y: y0 * scale, width: CGFloat(width), height: band * scale))
      for (j, item) in items.enumerated() {
        let c = CGPoint(x: 8 + pitch * (CGFloat(j) + 0.5), y: y0 + band / 2)
        if let item {
          drawSF(item, in: ctx, center: c, pointSize: pointSize, weight: weight, scale: scale, ink: ink)
        } else {
          drawSymbol(outline, in: ctx, center: c, pointSize: pointSize, scale: scale, ink: ink.cgColor)
        }
      }
    }
    return png(ctx)
  }

  /// The outline at `pointSize`, its ink box centered on `center` (points, y up), its top left on a pixel.
  static func drawSymbol(_ outline: CGPath, in ctx: CGContext, center: CGPoint, pointSize: CGFloat, scale: CGFloat, ink: CGColor) {
    let k = pointSize / 100
    let box = outline.boundingBoxOfPath
    let w = box.width * k, h = box.height * k
    let left = ((center.x - w / 2) * scale).rounded() / scale
    let top = ((center.y + h / 2) * scale).rounded() / scale
    var t = CGAffineTransform(translationX: left * scale, y: top * scale).scaledBy(x: k * scale, y: -k * scale)
      .translatedBy(x: -box.minX, y: -box.minY)
    guard let placed = outline.copy(using: &t) else { return }
    ctx.saveGState()
    ctx.addPath(placed)
    ctx.setFillColor(ink)
    ctx.fillPath()
    ctx.restoreGState()
  }

  static func drawSF(_ name: String, in ctx: CGContext, center: CGPoint, pointSize: CGFloat, weight: NSFont.Weight, scale: CGFloat,
                     ink: NSColor) {
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)) else { return }
    let s = image.size
    let rect = CGRect(x: ((center.x - s.width / 2) * scale).rounded(), y: ((center.y - s.height / 2) * scale).rounded(),
                      width: s.width * scale, height: s.height * scale)
    let tinted = NSImage(size: s, flipped: false) { r in
      image.draw(in: r)
      ink.set()
      r.fill(using: .sourceIn)
      return true
    }
    var proposed = CGRect(origin: .zero, size: rect.size)
    guard let cg = tinted.cgImage(forProposedRect: &proposed, context: nil, hints: [.ctm: AffineTransform(scale: scale)]) else { return }
    ctx.draw(cg, in: rect)
  }

  static func context(_ width: Int, _ height: Int) -> CGContext? {
    CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  }

  static func png(_ ctx: CGContext) -> Data? {
    guard let image = ctx.makeImage() else { return nil }
    return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
  }
}
