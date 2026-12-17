import AppKit
import DewCore

/// A click on empty chrome: the top bar's empty space (its strips, `TopBarChromeNSView`, a mini-window's header too) or
/// the sidebar's (under the page list, a list row that does nothing, the sidebar's margins). Under Modern it leaves the
/// page's field (design rule M12): the page keeps the keyboard, no field has it, and Space and Dew's single keys work
/// at once (`KeyEventPipeline.leavePageFieldForChromeClick`). Classic is unchanged: the caret comes back, as in Chrome.
/// A click on a control (a button, a row, the address) does only what it does.
@MainActor
enum EmptyChromeClick {
  /// The app whose browser window or mini-window `window` is.
  private static func app(of window: NSWindow) -> AppState? {
    if let controller = window.windowController as? MainWindowController, controller.app.window === window { return controller.app }
    return (window.windowController as? MiniWindowController)?.app
  }

  private static func pipeline(in window: NSWindow) -> KeyEventPipeline? {
    guard window.isKeyWindow else { return nil }
    return app(of: window)?.commandSystem?.pipeline
  }

  /// A click on empty chrome in `window` would leave the page's field: Modern, a page shown and nothing of Dew's on top.
  static func leavesField(in window: NSWindow) -> Bool {
    pipeline(in: window)?.emptyChromeClickLeavesField ?? false
  }

  /// The page has `window`'s keyboard (its web view is the first responder).
  static func pageHasKeyboard(in window: NSWindow) -> Bool {
    pipeline(in: window)?.pageHasKeyboard ?? false
  }

  /// The click landed (no drag): leaves the page's field under Modern.
  static func clicked(in window: NSWindow) {
    pipeline(in: window)?.leavePageFieldForChromeClick()
  }

  private static var pageClicks: Any?

  /// A click that lands in a page a firm leave holds (`KeyEventPipeline.pageWasClicked`) ends the hold for the whole
  /// page, in a frame the hold's own listeners aren't in too. Once per app.
  static func install() {
    guard pageClicks == nil else { return }
    // Pointer action: none — a click in a page ends a firm leave's hold there; the click goes on as it was
    pageClicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
      if let window = event.window { MainActor.assumeIsolated { pageClicked(event, in: window) } }
      return event
    }
  }

  private static func pageClicked(_ event: NSEvent, in window: NSWindow) {
    guard let app = app(of: window), let pipeline = app.commandSystem?.pipeline, !pipeline.heldPageTabIDs.isEmpty,
          let frame = window.contentView?.superview,
          let hit = frame.hitTest(frame.convert(event.locationInWindow, from: nil)) else { return }
    for id in pipeline.heldPageTabIDs {
      let browser = app.library.tab(withID: id).flatMap { app.runtime.browser(for: $0) } ?? app.popupModalBrowser(id: id)
      if let view = browser?.view, hit === view || hit.isDescendant(of: view) { pipeline.pageWasClicked(id) }
    }
  }
}

/// Empty chrome behind SwiftUI (the sidebar's margins and the room between its parts): a click that reaches it, past
/// every control drawn on top, is `EmptyChromeClick`'s. Nothing else: not a drag, a menu or hover.
final class EmptyChromeClickNSView: NSView {
  override var mouseDownCanMoveWindow: Bool { false }

  // Pointer action: empty-chrome-click
  override func mouseDown(with event: NSEvent) {
    // Pointer action: empty-chrome-click
    guard event.clickCount == 1, let window else { return super.mouseDown(with: event) }
    EmptyChromeClick.clicked(in: window)
  }
}
