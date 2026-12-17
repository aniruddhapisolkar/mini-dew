import AppKit
import DewCore

/// `FaviconInk`: a site icon drawn in one dark or light color on a see-through background (a black checklist, GitHub's
/// cat) gets a faint plate where it doesn't reach 3:1 on the surface: white at 80 % under a dark icon, black at 70 %
/// under a light one.
struct FaviconInk: Sendable {
  /// WCAG relative luminance of the icon's opaque pixels, averaged.
  let luminance: Double

  /// The icon's ink, measured once per image (memoised); nil for a colorful icon or one with its own background.
  static func of(_ image: NSImage) -> FaviconInk? {
    if let hit = cache.object(forKey: image) { return hit.ink }
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("faviconInk.measure", launchTally) }
    let ink = measure(image)
    cache.setObject(Box(ink), forKey: image)
    return ink
  }

  /// The plate on a dark or light surface: nil where the icon reads (3:1).
  func plate(onDark: Bool) -> NSColor? {
    let surface = onDark ? 0.03 : 0.85
    let contrast = (max(luminance, surface) + 0.05) / (min(luminance, surface) + 0.05)
    guard contrast < Contrast.icon else { return nil }
    return luminance < 0.18 ? NSColor.white.withAlphaComponent(0.8) : NSColor.black.withAlphaComponent(0.7)
  }

  /// `FaviconInk.measure`: the image at 32 × 32; at least a fifth see-through, under a tenth of the opaque pixels
  /// colored (channel spread over 0.2) or more than 15 L* from their mean lightness.
  static func measure(_ image: NSImage) -> FaviconInk? {
    let side = 32
    guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
    guard let data = context.data else { return nil }
    let pixels = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
    var clear = 0, colorful = 0
    var luminances: [Double] = [], lightnesses: [Double] = []
    for i in 0..<(side * side) {
      let alpha = Double(pixels[i * 4 + 3]) / 255
      if alpha < 0.1 { clear += 1; continue }
      guard alpha >= 0.5 else { continue }
      let r = Double(pixels[i * 4]) / 255 / alpha, g = Double(pixels[i * 4 + 1]) / 255 / alpha, b = Double(pixels[i * 4 + 2]) / 255 / alpha
      if max(r, g, b) - min(r, g, b) > 0.2 { colorful += 1 }
      let color = RGBA(r: r, g: g, b: b)
      luminances.append(color.relativeLuminance)
      lightnesses.append(color.lab.l)
    }
    let opaque = Double(luminances.count)
    guard opaque > 0, Double(clear) >= Double(side * side) / 5, Double(colorful) < opaque / 10 else { return nil }
    let meanLightness = lightnesses.reduce(0, +) / opaque
    guard Double(lightnesses.filter { abs($0 - meanLightness) > 15 }.count) < opaque / 10 else { return nil }
    return FaviconInk(luminance: luminances.reduce(0, +) / opaque)
  }

  private final class Box {
    let ink: FaviconInk?
    init(_ ink: FaviconInk?) { self.ink = ink }
  }

  nonisolated(unsafe) private static let cache: NSCache<NSImage, Box> = {
    let cache = NSCache<NSImage, Box>()
    cache.countLimit = 1000
    return cache
  }()
}
