import Foundation

// Design exception P4 (X22): on a GPU that can't draw the intro at full size in time, it is drawn at a lower resolution
// rather than dropping frames or being skipped (2026-12-10).
/// How large the onboarding intros' glass (`GlassIntro`) is drawn on a GPU that can't draw it at the screen's full size
/// in time. Its cost goes with the pixels it draws: on a slow non-Apple GPU or extreme display it is drawn smaller and
/// the screen scales it up; Apple's GPUs always draw it at full size.
public enum IntroResolution {
  /// The share of a frame its measured GPU time may take and still show on time: the GPU's timestamps span the work
  /// WindowServer slots in beside it, so on an Intel UHD 630 frames up to ~14.5 ms (at 60 Hz) showed on time and 16+ ms
  /// missed some.
  public static let playableShare = 0.87
  /// What putting the full-screen glass on the screen adds to each frame while it plays (WindowServer's share, not in
  /// the probe), per million of the screen's pixels: measured ~1 ms on an Intel UHD 630 (4–7 ms at Retina size,
  /// nothing to speak of at 1x).
  public static let compositeMsPerMegapixel = 1.0
  /// The most of the playable share WindowServer's allowance takes (`compositeMs`). Measured only on a UHD 630 up to
  /// 6.4 million pixels: on a 5K or 6K screen it would take the whole frame, and every GPU, however fast, would draw
  /// at the floor.
  public static let compositeMaxShare = 0.5
  /// The smallest scale it is drawn at (per side), however slow the GPU: below it the glass loses its fine detail.
  public static let minimumScale = 0.35
  /// What a scale is rounded down to, so near-equal measurements draw at the same size.
  public static let step = 0.05

  /// The scale (per side, of the screen's pixels) to draw at, from a frame measured off screen at `probeScale` once the
  /// GPU's clock has risen (`GlassIntro.measure`): `probeMs` of GPU time, every pass drawn at that scale. 1 when the full
  /// size fits a `frameInterval` (seconds) with `screenPixels` to put on the screen.
  public static func scale(probeMs: Double, probeScale: Double, frameInterval: Double, screenPixels: Double) -> Double {
    guard probeMs > 0, probeScale > 0, frameInterval > 0 else { return 1 }
    let fullMs = probeMs / (probeScale * probeScale)
    let budgetMs = frameInterval * 1000 * playableShare - compositeMs(frameInterval: frameInterval, screenPixels: screenPixels)
    if fullMs <= budgetMs { return 1 }
    let fits = (budgetMs / fullMs).squareRoot()
    return max(minimumScale, (fits / step).rounded(.down) * step)
  }

  /// WindowServer's share of a frame (ms) for a screen of `screenPixels`, at most `compositeMaxShare` of the playable
  /// share: what's left for the glass is never nothing.
  public static func compositeMs(frameInterval: Double, screenPixels: Double) -> Double {
    min(compositeMsPerMegapixel * screenPixels / 1_000_000, frameInterval * 1000 * playableShare * compositeMaxShare)
  }
}
