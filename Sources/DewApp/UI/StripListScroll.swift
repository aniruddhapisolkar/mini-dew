import AppKit
import DewCore

/// A vertical list inside a sideways strip (a Shelves card's pages, a workspaces sheet card's): up and down scroll the
/// list, and a sideways scroll goes to the strip around it, as if the list weren't there (`ScrollAxisRouter`: a trackpad
/// gesture goes the way its first move leans, momentum included; a wheel's tick the way it leans). The strip is a
/// `CardStripScroll`. Its own `scrollWheel` keeps AppKit's responsive scrolling off, as the strip's does.
class StripListScroll: NSScrollView {
  private var router = ScrollAxisRouter<NSEvent>()
#if DEW_E2E
  /// The scroll events each list was handed, by list (E2E: which card a swipe's events reached).
  static var eventCounts: [ObjectIdentifier: Int] = [:]
#endif

  // Pointer action: none — a scroll goes up the list or sideways along the strip
  override func scrollWheel(with event: NSEvent) {
#if DEW_E2E
    Self.eventCounts[ObjectIdentifier(self), default: 0] += 1
#endif
    for routed in router.take(event, kind: Self.kind(event), dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, time: event.timestamp) {
      if routed.sideways, let strip = enclosingScrollView { strip.scrollWheel(with: routed.event) } else { super.scrollWheel(with: routed.event) }
    }
  }

  /// What `event` is to its gesture, from its momentum phase if it has one, else its phase; a wheel's tick has neither.
  static func kind(_ event: NSEvent) -> ScrollAxisRouter<NSEvent>.Kind {
    let momentum = event.momentumPhase
    if !momentum.isEmpty {
      if momentum.contains(.began) { return .momentumStart }
      return momentum.contains(.ended) || momentum.contains(.cancelled) ? .momentumEnd : .momentumMove
    }
    let phase = event.phase
    if phase.isEmpty { return .wheel }
    if phase.contains(.began) || phase.contains(.mayBegin) { return .start }
    return phase.contains(.ended) || phase.contains(.cancelled) ? .end : .move
  }
}

/// The sideways strip a `StripListScroll` hands its sideways scrolls to. Its own `scrollWheel` keeps AppKit's responsive
/// scrolling off: with it on, the strip followed a gesture from the event stream once it began, so a sideways gesture a
/// card's list handed it took the gestures after it as well (an up and down swipe over a card right after a sideways
/// one went to the strip, and the card's pages didn't move), and one sent to the window moved it by its first event only.
class CardStripScroll: NSScrollView {
  // Pointer action: none — the strip scrolls sideways
  override func scrollWheel(with event: NSEvent) { super.scrollWheel(with: event) }
}
