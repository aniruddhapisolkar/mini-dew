import AppKit

/// The modifier keys of the last click in the app's windows (pages included), for the link it opened
/// (`TabRuntime.linkClickModifiers`): Chromium tells how a link opens (a ⌘-click: a background page), not every key that
/// was held, and a ⌘⌥-click opens it in Peek. A page opens the link a moment after the click, when ⌥ may be up already.
@MainActor
final class LinkClickModifiers {
  static let shared = LinkClickModifiers()
  /// How long after its click a link still counts as opened by it.
  static let clickWindow: TimeInterval = 1

  private var last: (flags: NSEvent.ModifierFlags, time: TimeInterval)?
  /// Where the last mouse-down landed (Tidy Downloads: a download the person started from a page).
  private var lastDown: Down?
  /// The last mouse-down of the person's (or the tests' posted one): not one `dew ui` sends (`WindowInput.isSending` /
  /// `isOwn`). Address and card suggestions open only after it.
  private var personDown: Down?

  /// A mouse-down: its window held weakly. A click that closes its window (a mini-window's pip.exit or Done) is the last
  /// mouse-down until the next one, and held strongly the closed window lived on until a click landed elsewhere.
  private struct Down {
    weak var window: NSWindow?
    let location: NSPoint
    let time: TimeInterval
  }
  private var monitor: Any?
  /// A mouse button went down in one of Dew's windows (Tips: the person is using Dew).
  var onMouseDown: ((NSEvent) -> Void)?

  private init() {
    // Pointer action: link-command-click, link-shift-click, link-peek
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
      nonisolated(unsafe) let e = event
      MainActor.assumeIsolated {
        self?.last = (e.modifierFlags, e.timestamp)
        if e.type == .leftMouseUp, WindowInput.isOwn(e) { WindowInput.ownMouseUpHandled() }
        guard e.type == .leftMouseDown else { return }
        let down = Down(window: e.window, location: e.locationInWindow, time: e.timestamp)
        self?.lastDown = down
        self?.onMouseDown?(e)
        if !WindowInput.isSending, !WindowInput.isOwn(e) { self?.personDown = down }
      }
      return event
    }
  }

  /// The last mouse-down (a person's, or the tests' posted one: a page can't make one) landed on `view` in the last
  /// `seconds`: the view is shown, and it (or a view inside it) is what's under that point, not another page's view in
  /// the same place or Dew's own overlays over it (a toast, the sidebar).
  func clicked(in view: NSView, within seconds: TimeInterval) -> Bool {
    guard let down = lastDown, ProcessInfo.processInfo.systemUptime - down.time <= seconds else { return false }
    return Self.landed(down, on: view)
  }

  /// When the person's last mouse-down (not `dew ui`'s) landed on `view`, as `systemUptime`; nil when it landed elsewhere.
  func personClickTime(in view: NSView) -> TimeInterval? {
    guard let down = personDown, Self.landed(down, on: view) else { return nil }
    return down.time
  }

  private static func landed(_ down: Down, on view: NSView) -> Bool {
    guard let window = down.window, window === view.window, !view.isHiddenOrHasHiddenAncestor,
          view.bounds.contains(view.convert(down.location, from: nil)), let content = window.contentView else { return false }
    // From the frame view, as the click went: the toast layer sits beside the content view there (`ToastLayer`).
    guard let hit = (content.superview ?? content).hitTest(down.location) else { return false }
    return hit === view || hit.isDescendant(of: view)
  }

  /// The keys held at the last click while its link may still be opening, with the keys held now.
  func current() -> NSEvent.ModifierFlags {
    guard let last, ProcessInfo.processInfo.systemUptime - last.time < Self.clickWindow else { return NSEvent.modifierFlags }
    return last.flags.union(NSEvent.modifierFlags)
  }
}
