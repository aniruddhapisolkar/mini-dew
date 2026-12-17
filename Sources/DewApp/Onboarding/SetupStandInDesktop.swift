import AppKit
import DewCore

/// The stand-in desktop under the sign-in and setup card in snapshots: the Mac's purple wallpaper (what the
/// mocks were rendered over), filling the window (aspect fill, clipped), else the shell's stand-in (`StandInDesktop`).
/// The card fills its window, so this only shows through its glass. Never hit.
@MainActor
final class SetupStandInDesktop: NSView {
  /// The wallpaper's file (a 6016 × 6016 HEIC on macOS 26 and 27).
  private static let wallpaperURL: URL? = ["Mac Purple.heic", "Mac Purple.png"].lazy
    .map { URL(fileURLWithPath: "/System/Library/Desktop Pictures/\($0)") }
    .first { FileManager.default.fileExists(atPath: $0.path) }

  /// The wallpaper as an `NSImage` of the file, made only while a stand-in desktop shows (snapshots and E2E). Drawn
  /// from AppKit's own layer contents for it and shrunk by Core Animation: decoded small by ImageIO (an 8-bit thumbnail
  /// at the window's pixels), and at full size in 8 bits, every pixel of it came out a level off the reference capture
  /// (a capture of the Dew Agent setup). Shrunk with Core Animation's plain linear filter (`minificationFilter`
  /// linear), no mipmaps (probed on macOS 27 at 2x); with mipmaps (trilinear) the picture's grain came out smoothed,
  /// ±1 level in most of the window's pixels. Handed over as the file's own decoded picture (its CGImage, Display P3,
  /// 8-bit), so Core Animation color-matches it to the display itself: AppKit's `layerContents` (and any picture
  /// redrawn into sRGB, the display's space or half floats first) came out about half a level off in each channel
  /// (R −0.44, G +0.35, B −0.63) in 91 % of the wallpaper's pixels; the CGImage is within one level in 99.7 % with no
  /// bias (probed on macOS 27, 2x).
  private static let wallpaper: NSImage? = wallpaperURL.flatMap { NSImage(contentsOf: $0) }

  private let picture = StillLayer()
  private let fallback: StandInDesktop?

  override init(frame frameRect: NSRect) {
    fallback = SetupStandInDesktop.wallpaperURL == nil ? StandInDesktop() : nil
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.masksToBounds = true
    if let fallback {
      addSubview(fallback)
    } else {
      picture.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
      picture.contentsGravity = .resize
      picture.minificationFilter = .linear
      layer?.addSublayer(picture)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    fallback?.frame = bounds
    guard fallback == nil else { return }
    guard let image = Self.wallpaper else { return }
    let scale = window?.backingScaleFactor ?? 2
    if picture.contents == nil {
      if let decoded = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
        picture.contents = decoded
        picture.contentsScale = 1
      } else {
        picture.contents = image.layerContents(forContentsScale: scale)
        picture.contentsScale = image.recommendedLayerContentsScale(scale)
      }
    }
    let aspect = image.size.width / max(1, image.size.height)
    // Aspect fill from the top left corner, not centered: the picture grows past the window and is cut by it, so the
    // window shows the picture's top left (a 1200 × 680 window: its top 680 rows of a 1200 × 1200 fill; centered, it sat
    // 260 pt lower).
    let fill = max(bounds.width, bounds.height * aspect)
    picture.frame = CGRect(x: 0, y: 0, width: fill, height: fill / aspect)
  }
}
