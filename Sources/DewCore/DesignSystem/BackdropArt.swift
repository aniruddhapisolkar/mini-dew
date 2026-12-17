import CoreGraphics
import Foundation
import ImageIO

/// The new page's dithered pictures, one per background and theme,
/// shipped in DewCore's resources as `Backdrops/<name>.png` (made by a generator outside this
/// repository). Each is small on purpose (560 × 370 dots) and drawn scaled up without smoothing, so its dots stay
/// crisp. Loaded once per name and kept: the top bar reads colors from it on every redraw over a new page.
public final class BackdropArt: @unchecked Sendable {
  public let image: CGImage
  private let width: Int, height: Int
  /// RGBA, 8 bits a channel, rows top to bottom.
  private let pixels: [UInt8]

  private init?(image: CGImage) {
    let width = image.width, height = image.height
    guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    var buffer = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
      guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width * 4, space: space,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard drawn else { return nil }
    self.image = image
    self.width = width
    self.height = height
    pixels = buffer
    average = RGBA(r: 0, g: 0, b: 0)
    average = averaged()
  }

  /// The picture's average color over a 16:10 box (a fine grid, as it is dots of few colors). Not `roundedToHPLuv`
  /// like a gradient look's: that rounding takes a loud color to a dark one (it was made for desktop pictures), and
  /// Lavender's light clouds on a violet sky would have got the dark top bar, white symbols over white clouds.
  public private(set) var average: RGBA

  private func averaged() -> RGBA {
    let size = CGSize(width: 16, height: 10), columns = 160, rows = 100
    var r = 0.0, g = 0.0, b = 0.0
    for row in 0..<rows {
      for column in 0..<columns {
        let c = color(at: CGPoint(x: (Double(column) + 0.5) / Double(columns) * size.width,
                                  y: (Double(row) + 0.5) / Double(rows) * size.height), in: size)
        r += c.r; g += c.g; b += c.b
      }
    }
    let n = Double(columns * rows)
    return RGBA(r: r / n, g: g / n, b: b / n)
  }

  /// The picture called `name`, or nil when it isn't shipped.
  public static func named(_ name: String) -> BackdropArt? {
    lock.lock()
    defer { lock.unlock() }
    if let known = cache[name] { return known }
    let art = load(name)
    cache[name] = art
    return art
  }

  /// The dot under `point` in a `size` box the picture fills (aspect fill, centered, as `NewPageBackdropView` draws it).
  public func color(at point: CGPoint, in size: CGSize) -> RGBA {
    guard size.width > 0, size.height > 0 else { return RGBA(r: 0, g: 0, b: 0) }
    let scale = max(size.width / CGFloat(width), size.height / CGFloat(height))
    let x = (point.x - (size.width - CGFloat(width) * scale) / 2) / scale
    let y = (point.y - (size.height - CGFloat(height) * scale) / 2) / scale
    let column = min(width - 1, max(0, Int(x))), row = min(height - 1, max(0, Int(y)))
    let i = (row * width + column) * 4
    return RGBA(r: Double(pixels[i]) / 255, g: Double(pixels[i + 1]) / 255, b: Double(pixels[i + 2]) / 255)
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var cache: [String: BackdropArt?] = [:]

  private static func load(_ name: String) -> BackdropArt? {
    guard let url = Bundle.dewCore.url(forResource: name, withExtension: "png"),
          let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    return BackdropArt(image: image)
  }
}
