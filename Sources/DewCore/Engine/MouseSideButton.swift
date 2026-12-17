import AppKit

/// A mouse's Back and Forward side buttons: AppKit's button numbers 3 and 4 (`NSEvent.buttonNumber`; 2 is the middle
/// button, which keeps its own meanings). Pressed with the pointer over a page, that page goes back or forward, as the
/// top bar's Back and Forward do; over Dew's chrome (the sidebar, the top bar), nothing does, as in Chrome. Never past
/// the page's history: with nothing that way, nothing happens. A navigation swipe goes the same way (`init(swipeDeltaX:)`).
public enum MouseSideButton: Sendable, Equatable {
  case back, forward

  public init?(buttonNumber: Int) {
    switch buttonNumber {
    case 3: self = .back
    case 4: self = .forward
    default: return nil
    }
  }

  /// The side button held in a pressed-buttons mask (`NSEvent.pressedMouseButtons`, WebKit's `buttonNumber` for a link
  /// it activates: 8 Back, 16 Forward). WebKit follows the link under the pointer on a side button's click; Chromium
  /// doesn't, and Dew cancels it (the button goes back or forward instead).
  public init?(pressedButtons mask: Int) {
    if mask & 8 != 0 { self = .back } else if mask & 16 != 0 { self = .forward } else { return nil }
  }

  /// A navigation swipe (`NSEvent` type `.swipe`): a three-finger trackpad swipe while Swipe between pages is set to
  /// three fingers, and what Logi Options+ sends for a Logitech mouse's Back and Forward buttons. `deltaX` +1 is Back,
  /// -1 Forward, as in Chrome (its window's `-swipeWithEvent:` turns +1 into a swipe left, Back); an up or down one
  /// (`deltaX` 0) is nil.
  public init?(swipeDeltaX dx: CGFloat) {
    if dx > 0 { self = .back } else if dx < 0 { self = .forward } else { return nil }
  }

  /// What the button went down over.
  public enum Under: Sendable, Equatable {
    /// The page itself, drawn by `engine`: its engine had the press.
    case page(PageEngine)
    /// A page's view that its engine didn't give the press to (`PageInputViewHandle`: Chromium's input view hidden).
    case dew
  }

  /// Whether Dew moves the page. Chromium does it itself for a press its page had (on the mouse-up, once the page let it
  /// be: a page that cancels its `mouseup` keeps it, as in Chrome), so Dew moving it too would go two steps, unless
  /// Chromium's page has no history that way (`engineCanGo`: its `BrowserState.canGoBack` / `canGoForward`), where
  /// Chromium does nothing and the tab's own may still go (the page an engine switch left). WebKit leaves the buttons
  /// to the app (Dew keeps them from a WebKit page, `MouseSideButtons`, so it can't cancel them), and a press no engine
  /// had moves nothing unless Dew moves it.
  public static func dewMovesThePage(under: Under, engineCanGo: Bool) -> Bool { under != .page(.chromium) || !engineCanGo }
}

/// A page whose engine takes presses in input views of its own inside the handle's `view` (Chromium's: the page's, and
/// docked DevTools').
@MainActor public protocol PageInputViewHandle: AnyObject {
  /// A press on `view` reaches the engine: one of its input views has it and is shown. Chromium keeps the page's hidden
  /// while it counts the page hidden though Dew shows it (a page shown while Dew's window was on another desktop, until
  /// its first click), and AppKit then gives the press to the view around it.
  func pressReachesEngine(on view: NSView) -> Bool
}
