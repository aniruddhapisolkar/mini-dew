import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The new page's dithered pictures, one per background and theme,
/// shipped in DewCore's resources as `Backdrops/<name>.png` (made by a generator outside this
/// repository). Each is small on purpose (560 × 370 dots) and drawn scaled up without smoothing, so its dots stay
/// crisp. Also holds a user-uploaded custom homepage background (`smoothScaling == true`, drawn with linear filtering).
/// Loaded once per name and kept: the top bar reads colors from it on every redraw over a new page.
public final class BackdropArt: @unchecked Sendable {
  public static let customPrefix = "custom:"
  public let image: CGImage
  public let smoothScaling: Bool
  private let width: Int, height: Int
  /// RGBA, 8 bits a channel, rows top to bottom.
  private let pixels: [UInt8]

  public init?(image: CGImage, smoothScaling: Bool = false) {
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
    self.smoothScaling = smoothScaling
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

  /// The picture called `name`, or nil when it isn't shipped or registered.
  public static func named(_ name: String) -> BackdropArt? {
    lock.lock()
    defer { lock.unlock() }
    if name.hasPrefix(customPrefix) { return customCache[name] }
    if let known = cache[name] { return known }
    let art = load(name)
    cache[name] = art
    return art
  }

  /// Registers a user-uploaded custom homepage background under `name` (must start with `customPrefix`).
  public static func registerCustom(name: String, art: BackdropArt) {
    lock.lock()
    customCache[name] = art
    lock.unlock()
  }

  /// Removes a registered custom homepage background from memory.
  public static func removeCustom(name: String) {
    lock.lock()
    customCache.removeValue(forKey: name)
    lock.unlock()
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
  nonisolated(unsafe) private static var customCache: [String: BackdropArt] = [:]

  private static func load(_ name: String) -> BackdropArt? {
    guard let url = Bundle.dewCore.url(forResource: name, withExtension: "png"),
          let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    return BackdropArt(image: image, smoothScaling: false)
  }
}

/// Persists a user-uploaded homepage background image inside the account's data directory and registers it with
/// `BackdropArt` under `"custom:<filename>"` so every open New Page updates cleanly and retains its image across launches.
public enum HomepageBackgroundStore {
  public struct Installed: Sendable {
    public let filename: String
    public let displayName: String
    public let artName: String
    public let art: BackdropArt
  }

  public enum StoreError: LocalizedError {
    case unreadableImage
    case encodeFailed

    public var errorDescription: String? {
      switch self {
      case .unreadableImage: return "Couldn't read that image file."
      case .encodeFailed: return "Couldn't save that background image."
      }
    }
  }

  public static let maxPixelSize = 3840

  public static func directory(in dataDirectory: URL) -> URL {
    dataDirectory.appendingPathComponent("HomepageBackground", isDirectory: true)
  }

  public static func artName(for filename: String) -> String {
    BackdropArt.customPrefix + filename
  }

  /// Loads `sourceURL`, applies EXIF orientation, caps the longest edge at `maxPixelSize`, saves it atomically inside
  /// `HomepageBackground/`, deletes `oldFilename`, and registers the decoded `BackdropArt` in memory.
  public static func install(from sourceURL: URL, in dataDirectory: URL, replacing oldFilename: String?) throws -> Installed {
    guard let image = decodeOrientedImage(from: sourceURL, maxPixelSize: maxPixelSize),
          let art = BackdropArt(image: image, smoothScaling: true) else {
      throw StoreError.unreadableImage
    }
    let hasAlpha = switch image.alphaInfo {
    case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: true
    default: false
    }
    let ext = hasAlpha ? "png" : "jpg"
    let uti = (hasAlpha ? UTType.png : UTType.jpeg).identifier as CFString
    let filename = "bg-\(UUID().uuidString).\(ext)"
    let dir = directory(in: dataDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let dest = dir.appendingPathComponent(filename)
    let data = NSMutableData()
    guard let writer = CGImageDestinationCreateWithData(data, uti, 1, nil) else {
      throw StoreError.encodeFailed
    }
    let options: CFDictionary? = hasAlpha ? nil : ([kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
    CGImageDestinationAddImage(writer, image, options)
    guard CGImageDestinationFinalize(writer) else {
      throw StoreError.encodeFailed
    }
    try (data as Data).write(to: dest, options: .atomic)
    if let oldFilename, oldFilename != filename {
      remove(filename: oldFilename, in: dataDirectory)
    }
    let name = artName(for: filename)
    BackdropArt.registerCustom(name: name, art: art)
    return Installed(filename: filename, displayName: sourceURL.lastPathComponent, artName: name, art: art)
  }

  /// Ensures `filename` (if present on disk) is loaded and registered in `BackdropArt`.
  @discardableResult
  public static func activate(filename: String?, in dataDirectory: URL) -> String? {
    guard let filename, !filename.isEmpty else { return nil }
    let name = artName(for: filename)
    if BackdropArt.named(name) != nil { return name }
    let file = directory(in: dataDirectory).appendingPathComponent(filename)
    guard let image = decodeOrientedImage(from: file, maxPixelSize: maxPixelSize),
          let art = BackdropArt(image: image, smoothScaling: true) else { return nil }
    BackdropArt.registerCustom(name: name, art: art)
    return name
  }

  /// Deletes the saved image file (if any) and clears its entry from `BackdropArt`.
  public static func remove(filename: String?, in dataDirectory: URL) {
    guard let filename, !filename.isEmpty else { return }
    BackdropArt.removeCustom(name: artName(for: filename))
    let file = directory(in: dataDirectory).appendingPathComponent(filename)
    try? FileManager.default.removeItem(at: file)
  }

  private static func decodeOrientedImage(from url: URL, maxPixelSize: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
      return nil
    }
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
    let h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
    let targetMax = max(w, h) > 0 ? min(max(w, h), maxPixelSize) : maxPixelSize
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: targetMax,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
  }
}
