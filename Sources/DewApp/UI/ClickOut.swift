import AppKit

/// A click out on a modal's backdrop or scrim (the dim under the card): a press and its release both where the window's
/// hit test gives the backdrop itself. AppKit hands a mouse event that nothing in the card takes (its padding, its
/// words, the room between its buttons) up the responder chain, which reached the scrim holding the card (a
/// mini-window's question) or the backdrop beside it (the main window's modal layer): without this a click anywhere on
/// the card closed it.
@MainActor
struct ClickOut {
  private var pressed = false

  /// The press: on the view itself, not on anything inside it.
  mutating func down(_ event: NSEvent, on view: NSView) { pressed = Self.isOwn(event, view) }

  /// The release: a click out when the press was one and the release is on the view itself too.
  mutating func up(_ event: NSEvent, on view: NSView) -> Bool {
    defer { pressed = false }
    return pressed && Self.isOwn(event, view)
  }

  /// The window's own hit test at the event's point gives `view` itself: not a view inside it (the card a scrim holds),
  /// nor one over it (the card above a backdrop). The frame view takes the window's coordinates.
  static func isOwn(_ event: NSEvent, _ view: NSView) -> Bool {
    guard let window = view.window, event.window === window, let frameView = window.contentView?.superview else { return false }
    return frameView.hitTest(event.locationInWindow) === view
  }
}
