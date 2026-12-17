import AppKit

/// The window a key window holds the keyboard for: the window itself, or for one of its own sheets or child panels (a
/// popover, Dew's list under a split button's ⌄, a peek) the window it belongs to, the top of its sheet and child
/// parents. A window's own panel taking the keyboard leaves that window where it was: still the one in use, with its
/// lights colored and its corner cards in place, as macOS keeps a window active under its popover.
@MainActor
public enum KeyboardOwner {
  /// The top of `window`'s sheet and child parents (the window itself when it has none).
  public static func owner(of window: NSWindow) -> NSWindow {
    var top = window
    while let up = top.sheetParent ?? top.parent { top = up }
    return top
  }
}
