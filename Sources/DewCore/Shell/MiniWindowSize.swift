import CoreGraphics

/// The size a new mini-window opens at, from the size kept for new ones (`popoutInitialFrameSize`).
public enum MiniWindowSize {
  /// - Parameters:
  ///   - saved: the kept size; nil when none was kept.
  ///   - visible: the usable area of the display it opens on (`NSScreen.visibleFrame.size`).
  ///   - displays: every display's full size (`NSScreen.frame.size`).
  /// - Returns: the kept size, fitted to `visible` and never under `Metrics.miniWindowMin`. A kept size at least as big
  ///   as a whole display in both directions was never chosen by the person: it was saved while a mini-window was in
  ///   full screen (before 2026-11-06), so the default stands in for it.
  public static func initial(saved: CGSize?, visible: CGSize, displays: [CGSize]) -> CGSize {
    var size = saved ?? Metrics.miniWindowDefault
    if displays.contains(where: { size.width >= $0.width && size.height >= $0.height }) {
      size = Metrics.miniWindowDefault
    }
    return CGSize(width: max(min(size.width, visible.width), Metrics.miniWindowMin.width),
                  height: max(min(size.height, visible.height), Metrics.miniWindowMin.height))
  }
}
