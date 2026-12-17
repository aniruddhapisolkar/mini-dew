import CoreGraphics
import Foundation
import CoreImage
import Metal

/// Key-color extraction for wallpapers and favicons: Lanczos downscale to fit 200pt, `CIKMeans` (3 passes,
/// non-perceptual), `CIAreaAverage`. Rendered components are read raw into the theme maths.
/// Synchronous and CPU/GPU bound: call off the main actor. The Core Image contexts are shared while in use
/// (`CIContext` is thread-safe; creating one — and its Metal device — per call cost more than the extraction itself),
/// and let go once idle (`SharedContexts`).
public enum KeyColorExtraction {
  /// `averageColor`'s context (no color management) and `keyColors`' context (Display P3 working/output space, on the
  /// GPU Dew draws on, `MetalDevice.preferred`, when there is one), shared between calls.
  static let shared = SharedContexts(releaseAfter: SharedContexts.keepAlways ? nil : SharedContexts.idleRelease) {
    let average = CIContext(options: [.workingColorSpace: NSNull()])
    guard let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) else { return (average, nil) }
    let options: [CIContextOption: Any] = [.workingColorSpace: colorSpace, .outputColorSpace: colorSpace]
    return (average, MetalDevice.preferred.map { CIContext(mtlDevice: $0, options: options) } ?? CIContext(options: options))
  }

  /// The two shared contexts, made on first use and let go `releaseAfter` seconds after the last call ended (a call
  /// in that time keeps them). Once they had run one favicon, their Metal shader and pipeline caches stayed in Dew's
  /// memory for as long as it ran (~150 MB at rest); a burst of favicons (a workspace's pages loading) still shares
  /// one pair. Thread-safe: callers run on any thread, at the same time.
  final class SharedContexts: @unchecked Sendable {
    /// Seconds without a call before the contexts go.
    static let idleRelease: TimeInterval = 10
    /// Kill switch: `DEW_KEYCOLOR_CONTEXTS_ALWAYS=1` keeps the contexts for the app's life, as before.
    static let keepAlways = ProcessInfo.processInfo.environment["DEW_KEYCOLOR_CONTEXTS_ALWAYS"] == "1"

    private let lock = NSLock()
    private let make: () -> (CIContext, CIContext?)
    private let releaseAfter: TimeInterval?
    /// Runs a release after `releaseAfter` seconds (tests run it themselves).
    private let releaseLater: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    private var contexts: (CIContext, CIContext?)?
    private var inUse = 0
    private var generation = 0
    private var madeCount = 0
    /// How many times the contexts were made (tests).
    var made: Int { lock.withLock { madeCount } }

    /// `releaseAfter` nil: never let go.
    init(releaseAfter: TimeInterval?, releaseLater: (@Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void)? = nil,
         make: @escaping () -> (CIContext, CIContext?)) {
      self.releaseAfter = releaseAfter
      let queue = DispatchQueue(label: "dew.keycolor.contexts", qos: .utility)
      self.releaseLater = releaseLater ?? { delay, release in queue.asyncAfter(deadline: .now() + delay, execute: release) }
      self.make = make
    }

    /// Whether the contexts are held now (tests).
    var isHeld: Bool { lock.withLock { contexts != nil } }

    /// Runs `body` with the contexts, making them if they were let go.
    func use<T>(_ body: (_ average: CIContext, _ keyColors: CIContext?) -> T) -> T {
      let pair: (CIContext, CIContext?) = lock.withLock {
        inUse += 1
        generation += 1
        if let pair = contexts { return pair }
        let pair = make()
        contexts = pair
        madeCount += 1
        return pair
      }
      defer { finished() }
      return body(pair.0, pair.1)
    }

    private func finished() {
      let idleSince: Int? = lock.withLock {
        inUse -= 1
        return inUse == 0 ? generation : nil
      }
      guard let idleSince, let releaseAfter else { return }
      releaseLater(releaseAfter) { [weak self] in self?.release(ifIdleSince: idleSince) }
    }

    /// Lets the contexts go now unless a call runs (tests).
    func letGoIfIdle() { release(ifIdleSince: lock.withLock { generation }) }

    /// Lets the contexts go if no call started since `generation` and none runs.
    private func release(ifIdleSince generation: Int) {
      let pair: (CIContext, CIContext?)? = lock.withLock {
        guard inUse == 0, self.generation == generation else { return nil }
        defer { contexts = nil }
        return contexts
      }
      _ = pair   // released here, outside the lock
    }
  }

  /// Where the Core Image work runs.
  public enum Renderer: Sendable {
    /// The shared contexts (GPU when available): fast for repeated small inputs such as favicons; they keep caches
    /// until idle (`SharedContexts`).
    case shared
    /// Software contexts created for the call and released with it, so no GPU resources or caches outlive it (one-off
    /// extractions from large images such as the new-page wallpaper: the shared Metal contexts kept ~360 MB after one
    /// 3024² input). Same filters and options, same colors.
    case scopedSoftware
  }

  /// Number of k-means clusters.
  public enum Precision: Int, Sendable {
    /// Wallpapers.
    case high = 10
    /// Favicons.
    case low = 5
  }

  /// Wallpaper / favicon colors: `average` (rounded), `accent` (most colorful, adjusted),
  /// `neutral` light/dark (best background candidates, rounded) and `mid`.
  public static func colors(of image: CGImage, precision: Precision = .high, adjustAccent: Bool = true, targetSaturation: Double = ColorMath.defaultColorfulTargetSaturation,
                            renderer: Renderer = .shared) -> WallpaperColors {
    var result = WallpaperColors()
    let (average, extracted): (RGBA?, [RGBA]?) = {
      func run(_ averageContext: CIContext, _ keyColorsContext: CIContext?) -> (RGBA?, [RGBA]?) {
        (averageColor(of: image, rounded: true, context: averageContext), keyColors(of: image, count: precision.rawValue, context: keyColorsContext))
      }
      return renderer == .shared ? shared.use(run) : run(softwareAverageContext(), softwareKeyColorsContext())
    }()
    result.average = average

    guard let extracted, !extracted.isEmpty else { return result }

    var accent = extracted.max { $0.colorfulScore(targetSaturation: targetSaturation) < $1.colorfulScore(targetSaturation: targetSaturation) }
    if adjustAccent, let current = accent {
      let hp = current.hpluv
      if hp.pastelSaturation > 5 && hp.lightness < 98 && hp.lightness > 3 {
        accent = current.withLightness(hp.lightness > 55 && hp.lightness < 65 ? hp.lightness : 65).withSaturation(100)
      }
    }
    result.accent = accent

    func neutral(isDark: Bool) -> RGBA? {
      extracted
        .map { (color: $0, score: $0.backgroundScore(isDark: isDark)) }
        .filter { $0.score < 0.9 }
        .max { $0.score < $1.score }?
        .color
        .roundedToHPLuv()
    }
    // `neutral` only exists when both variants do.
    if let light = neutral(isDark: false), let dark = neutral(isDark: true) {
      result.neutral = light
      result.neutralDark = dark
    }
    result.mid = extracted.count > 4 ? extracted[4] : nil
    return result
  }

  /// `NSImage.averageColor(croppedToTop200:rounded:)`.
  public static func averageColor(of image: CGImage, croppedToTop200: Bool = false, rounded: Bool = false) -> RGBA? {
    shared.use { average, _ in averageColor(of: image, croppedToTop200: croppedToTop200, rounded: rounded, context: average) }
  }

  private static func averageColor(of image: CGImage, croppedToTop200: Bool = false, rounded: Bool, context: CIContext) -> RGBA? {
    guard var input = downscaled(CIImage(cgImage: image)) else { return nil }
    if croppedToTop200 {
      input = input.cropped(to: CGRect(x: input.extent.origin.x, y: input.extent.height - 200, width: input.extent.width, height: 200))
    }
    let extent = CIVector(x: input.extent.origin.x, y: input.extent.origin.y, z: input.extent.width, w: input.extent.height)
    guard let filter = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: input, kCIInputExtentKey: extent]),
          let output = filter.outputImage else { return nil }

    var bitmap = [UInt8](repeating: 0, count: 4)
    context.render(output, toBitmap: &bitmap, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
    let color = RGBA(bitmap)
    return rounded ? color.roundedToHPLuv() : color
  }

  /// `NSImage.extractKeyNSColors(number:rounded:)`: `count` k-means cluster colors.
  public static func keyColors(of image: CGImage, count: Int, rounded: Bool = false) -> [RGBA]? {
    shared.use { _, keyColors in self.keyColors(of: image, count: count, rounded: rounded, context: keyColors) }
  }

  private static func keyColors(of image: CGImage, count: Int, rounded: Bool = false, context: CIContext?) -> [RGBA]? {
    guard count > 0 else { return [] }
    guard let input = downscaled(CIImage(cgImage: image)),
          let filter = CIFilter(name: "CIKMeans") else { return nil }
    filter.setValue(input, forKey: kCIInputImageKey)
    filter.setValue(count, forKey: "inputCount")
    filter.setValue(CIVector(cgRect: input.extent), forKey: kCIInputExtentKey)
    filter.setValue(3, forKey: "inputPasses")
    filter.setValue(false, forKey: "inputPerceptual")
    guard let raw = filter.outputImage, let context else { return nil }
    let output = raw.settingAlphaOne(in: raw.extent)

    var bitmap = [UInt8](repeating: 0, count: count * 4)
    context.render(output, toBitmap: &bitmap, rowBytes: count * 4, bounds: CGRect(x: 0, y: 0, width: count, height: 1),
                   format: .RGBA8, colorSpace: nil)
    var colors: [RGBA] = []
    colors.reserveCapacity(count)
    for index in 0..<count {
      let base = index * 4
      let color = RGBA(r: Double(bitmap[base]) / 255, g: Double(bitmap[base + 1]) / 255,
                       b: Double(bitmap[base + 2]) / 255, a: Double(bitmap[base + 3]) / 255)
      colors.append(rounded ? color.roundedToHPLuv() : color)
    }
    return colors
  }

  /// The shared average context's options on the software renderer.
  private static func softwareAverageContext() -> CIContext {
    CIContext(options: [.workingColorSpace: NSNull(), .useSoftwareRenderer: true, .cacheIntermediates: false])
  }

  /// The shared key-colors context's options on the software renderer.
  private static func softwareKeyColorsContext() -> CIContext? {
    guard let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
    return CIContext(options: [.workingColorSpace: colorSpace, .outputColorSpace: colorSpace, .useSoftwareRenderer: true, .cacheIntermediates: false])
  }

  private static func downscaled(_ image: CIImage) -> CIImage? {
    let width = image.extent.width, height = image.extent.height
    guard width > 0, height > 0 else { return nil }
    let scale = min(200 / width, 200 / height)
    if scale >= 1.0 { return image }
    guard let scaleFilter = CIFilter(name: "CILanczosScaleTransform") else { return nil }
    scaleFilter.setValue(image, forKey: kCIInputImageKey)
    scaleFilter.setValue(scale, forKey: kCIInputScaleKey)
    scaleFilter.setValue(1.0, forKey: kCIInputAspectRatioKey)
    return scaleFilter.outputImage
  }
}

private extension RGBA {
  init(_ bitmap: [UInt8]) {
    self.init(r: Double(bitmap[0]) / 255, g: Double(bitmap[1]) / 255, b: Double(bitmap[2]) / 255, a: Double(bitmap[3]) / 255)
  }
}
