import AppKit

/// The last hide or show asked of each part, so a delayed "now it's faded, hide it" runs only for the latest ask: hide,
/// show and hide again within one fade leaves the first hide's callback stale, and it would otherwise cut the second
/// fade short.
struct FadeTickets {
  private var counts: [ObjectIdentifier: Int] = [:]

  /// A new ticket for `part`, voiding its earlier ones. Take one on every show and hide.
  mutating func take(_ part: AnyObject) -> Int {
    let id = ObjectIdentifier(part)
    let next = (counts[id] ?? 0) &+ 1
    counts[id] = next
    return next
  }

  /// Nothing was asked of `part` since `ticket`.
  func isCurrent(_ ticket: Int, for part: AnyObject) -> Bool { counts[ObjectIdentifier(part)] == ticket }
}

extension NSView {
  /// The subview of this view that holds `view` (or is it), if any.
  func fadingChild(holding view: NSView) -> NSView? {
    var next: NSView? = view
    while let candidate = next, candidate !== self {
      if candidate.superview === self { return candidate }
      next = candidate.superview
    }
    return nil
  }

  /// A click at `point` (in the superview's coordinates) given to the front-most subview that isn't on its way out: a
  /// view being removed is skipped and the click lands on what's under it; nil when none takes it.
  func hitSubviews(_ point: NSPoint, skipping going: (NSView) -> Bool) -> NSView? {
    let local = convert(point, from: superview)
    for part in subviews.reversed() where !going(part) {
      if let hit = part.hitTest(local) { return hit }
    }
    return nil
  }
}
