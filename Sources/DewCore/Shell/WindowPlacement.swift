import CoreGraphics

/// Where a browser window saved at the last quit comes back (`MainWindowController.restoreFrame`).
public enum WindowPlacement {
  /// `saved` fitted into the display it is mostly on: the visible frame it overlaps most (not merely the first it
  /// touches, which moved a window left on a second display with a sliver on the first onto the first); none (that
  /// display is gone) → `fallback`, the main display's. At least `minSize`, at most the display's size, inside it.
  public static func restoredFrame(_ saved: CGRect, displays: [CGRect], fallback: CGRect?, minSize: CGSize) -> CGRect {
    var frame = saved
    guard let visible = display(for: saved, among: displays) ?? fallback else { return frame }
    frame.size.width = min(max(frame.width, minSize.width), visible.width)
    frame.size.height = min(max(frame.height, minSize.height), visible.height)
    frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
    frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
    return frame
  }

  /// The display `frame` overlaps most (by area), nil when it overlaps none.
  public static func display(for frame: CGRect, among displays: [CGRect]) -> CGRect? {
    var best: (frame: CGRect, area: CGFloat)?
    for display in displays {
      let overlap = display.intersection(frame)
      guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
      let area = overlap.width * overlap.height
      if area > (best?.area ?? 0) { best = (display, area) }
    }
    return best?.frame
  }

  /// Whether `MainWindowController.restoreFrame`'s `alreadySized` branch should still apply `expected` to `current`.
  /// Freshly created windows (`earlyShown == nil`) correct any difference from `expected`. Adopted early splash windows
  /// (`earlyShown != nil`) only do so while untouched (`!earlyAdjusted && current == earlyShown`), preserving any move
  /// or resize — including a move away and back — made after the early window appeared.
  public static func shouldApplyExpectedFrame(current: CGRect, expected: CGRect, earlyShown: CGRect?,
                                              earlyAdjusted: Bool = false) -> Bool {
    guard current != expected else { return false }
    if earlyAdjusted { return false }
    if let earlyShown { return current == earlyShown }
    return true
  }
}
