import AppKit

/// `dew`'s guard against a page's native list menu (a `<select>`'s, which runs a nested run loop until someone picks):
/// one that opens while `dew` sends a page input is closed at once, unless the person opened it themselves. DevTools
/// input doesn't go through `NSApp` (its events never reach a local monitor or become the current event, its keys carry
/// window 0), so the person's input is what does.
public enum DewNativeLists {
  /// A real press or release this recent is the person's.
  public static let personWithin: TimeInterval = 1

  /// The events that tell the person is acting: presses and releases of the mouse and keys.
  public static let personEvents: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                                           .otherMouseDown, .otherMouseUp, .keyDown, .keyUp]

  /// Whether a list menu that just began tracking is closed: not while a mouse button is down, nor within
  /// `personWithin` of the person's last real (windowed) press or release, wherever it was seen (`personInputAt`: a
  /// local monitor's; `currentEvent`: `NSApp`'s at the time).
  public static func closes(pressedMouseButtons: Int, personInputAt: TimeInterval?,
                            currentEvent: (type: NSEvent.EventType, windowNumber: Int, timestamp: TimeInterval)?, now: TimeInterval) -> Bool {
    if pressedMouseButtons != 0 { return false }
    if let at = personInputAt, now - at < personWithin { return false }
    guard let event = currentEvent else { return true }
    return !(personEvents.contains(NSEvent.EventTypeMask(type: event.type)) && event.windowNumber != 0 && now - event.timestamp < personWithin)
  }
}
