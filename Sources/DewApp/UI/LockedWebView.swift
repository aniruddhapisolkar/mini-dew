import AppKit
import DewCore
import WebKit

/// The view's web view (DewAgentHTMLView.swift's `LockedWebView`): it takes a click in a window that isn't in front, as the
/// chat's own controls do, and passes the scroll wheel on to the chat while the whole page shows.
final class LockedWebView: WKWebView {
  /// The page is taller than the view: the wheel scrolls it. Otherwise the chat scrolls past it.
  var scrollsInside = false
  /// Its page plays with single keys (Catch the Raccoon: Space, arrows, P, M, Esc): while it has the keyboard, those go
  /// straight to it, before Dew's single-key shortcuts (Space opens Lazy Search); keys with ⌘, ⌃ or ⌥ still go through
  /// Dew (`KeyboardMonitor.gameTakes`).
  var takesKeys = false
  /// The page whose card shows this game (Catch the Raccoon): Dew's focus finds the game by its page
  /// (`RaccoonGameWebView.game(for:)`, `AppState.webArea(containing:)`).
  var gameTabID: UUID?
  /// Called when it takes the keyboard (Dew's own `makeFirstResponder` or the person's click), so Dew's focused pane
  /// follows the game.
  var tookKeyboard: (() -> Void)?
  /// Esc on the game handed the keyboard back to Dew (`KeyboardMonitor.handKeyboardBack`): a modal closing doesn't give
  /// it to the game again. Over when the game takes the keyboard (a click on it).
  var gaveKeyboardBack = false

  override func becomeFirstResponder() -> Bool {
    let took = super.becomeFirstResponder()
    if took {
      gaveKeyboardBack = false
      tookKeyboard?()
    }
    return took
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  // Pointer action: none — passes scrolls through a locked view
  override func scrollWheel(with event: NSEvent) {
    if scrollsInside { super.scrollWheel(with: event) } else { nextResponder?.scrollWheel(with: event) }
  }
}
