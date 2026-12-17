import AppKit
import ImageIO

/// Decodes favicons and remote workspace icons for the sidebar, at most `maxPixelSize` on the long edge.
///
/// They are drawn at ≤ 40 pt (80 px at 2×), but sites serve icons of any size. On a real profile, 19 icons had largest
/// representations totaling 9.7 Mpx; one was about 2,900² px. Each full-size icon was decoded, and kept, several times
/// (ImageIO, Core Graphics, the rendered layer), which cost the main process ~138 MB. The decode also ran at draw time,
/// on the main thread.
///
/// Here each icon is decoded once, off the main thread, into a small bitmap:
/// - ImageIO's thumbnail of the largest representation (multi-image .ico files included);
/// - formats ImageIO can't read (SVG) are rendered into a bitmap of that size.
public enum IconDecoding {
  /// 96 px covers the largest use (40 pt workspace icons at 2×) with a margin.
  public static let maxPixelSize = 96

  public static func image(from data: Data, maxPixelSize: Int = maxPixelSize) -> NSImage? {
    if let cgImage = thumbnail(from: data, maxPixelSize: maxPixelSize) {
      return NSImage(cgImage: cgImage, size: NSSize(width: CGFloat(cgImage.width) / 2, height: CGFloat(cgImage.height) / 2))
    }
    return rendered(from: data, maxPixelSize: maxPixelSize)
  }

  /// ImageIO thumbnail (≤ `maxPixelSize`, never upscaled) of the source's largest image; nil when ImageIO can't read it.
  public static func thumbnail(from data: Data, maxPixelSize: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let count = CGImageSourceGetCount(source)
    guard count > 0 else { return nil }
    var best = 0, bestArea = -1
    for index in 0..<count {
      let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
      let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
      let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
      if width * height > bestArea { best = index; bestArea = width * height }
    }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                    kCGImageSourceShouldCacheImmediately: true,
                                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize]
    return CGImageSourceCreateThumbnailAtIndex(source, best, options as CFDictionary)
  }

  /// Vector images (and anything else NSImage reads but ImageIO doesn't) drawn once into a small bitmap.
  private static func rendered(from data: Data, maxPixelSize: Int) -> NSImage? {
    guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
    let aspect = image.size.width / image.size.height
    let width = max(1, aspect >= 1 ? maxPixelSize : Int((CGFloat(maxPixelSize) * aspect).rounded()))
    let height = max(1, aspect >= 1 ? Int((CGFloat(maxPixelSize) / aspect).rounded()) : maxPixelSize)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.restoreGraphicsState()
    let out = NSImage(size: NSSize(width: CGFloat(width) / 2, height: CGFloat(height) / 2))
    out.addRepresentation(rep)
    return out
  }
}
