import AppKit
import ImageIO
import UniformTypeIdentifiers

/// In-process window capture without Screen Recording permission (our own windows only).
/// `CGWindowListCreateImage` is unavailable to Swift in the macOS 15 SDK, so it is resolved with dlsym.
/// Web content only appears when Chromium's GPU runs in-process (`--in-process-gpu`).
/// Shared by `dew screenshot` and the E2E tests (`E2ECapture`, which adds the tests' own captures).
@MainActor
enum WindowServerCapture {
  typealias CreateImageFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
  static let createImage: CreateImageFn? = {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil } // RTLD_DEFAULT
    return unsafeBitCast(sym, to: CreateImageFn.self)
  }()

  /// Captures a single window (kCGWindowListOptionIncludingWindow, best resolution); `framing` keeps the window
  /// server's shadow and border around it.
  static func windowImage(_ window: NSWindow, framing: Bool = false) -> CGImage? {
    guard let fn = createImage, window.windowNumber > 0 else { return nil }
    let includingWindow: UInt32 = 1 << 3
    let boundsIgnoreFraming: UInt32 = framing ? 0 : 1 << 0
    let bestResolution: UInt32 = 1 << 3
    return fn(.null, includingWindow, UInt32(window.windowNumber), boundsIgnoreFraming | bestResolution)?.takeRetainedValue()
  }

  static func pngData(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest) ? data as Data : nil
  }

  struct Pixel: Equatable, Sendable {
    var r: Int, g: Int, b: Int, a: Int
    init(r: Int, g: Int, b: Int, a: Int = 255) { self.r = r; self.g = g; self.b = b; self.a = a }
  }

  /// Reads one pixel. `point` is in window points from the TOP-LEFT of the captured image; `scale` = backing scale.
  static func pixel(_ image: CGImage, atTopLeftPoint point: CGPoint, scale: CGFloat) -> Pixel? {
    let x = Int((point.x * scale).rounded(.down)), y = Int((point.y * scale).rounded(.down))
    guard x >= 0, y >= 0, x < image.width, y < image.height, let crop = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
    var buf = [UInt8](repeating: 0, count: 4)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: &buf, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return Pixel(r: Int(buf[0]), g: Int(buf[1]), b: Int(buf[2]), a: Int(buf[3]))
  }
}
