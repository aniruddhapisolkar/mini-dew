import AppKit
import DewCore

/// A mouse's Back and Forward side buttons (`MouseSideButton`) in a browser window or a mini-window: the page under the
/// pointer goes back or forward, as the top bar's buttons do. A Chromium page the press reached moves itself (Chromium's
/// own handling, after the page had its say); Dew moves a WebKit page (`WebKitBrowserHandle` stops WebKit following a
/// link under the pointer), a Chromium page whose input view Chromium keeps hidden (`PageInputViewHandle`: the press
/// never reaches it), a Chromium page with no history that way whose tab has some (the page an engine switch left), and
/// a page under one of Dew's own views over it (an error card, its cover; the Peek in front of it, if any). Over Dew's
/// chrome (the sidebar, the top bar) nothing moves, as in Chrome. Only along the page's own history: Back never closes
/// a subpage to return to its opener as the top bar's Back does. A navigation swipe (a three-finger swipe set to swipe
/// between pages; Logi Options+'s Back and Forward) goes to the same page, always by Dew, and no engine sees it.
@MainActor
enum MouseSideButtons {
  private static var monitor: Any?
  /// Where each side button went down: AppKit gives its mouse-up to the view that had the mouse-down (Chromium's page
  /// moves on that up wherever it comes), so what the press is over is read there, not where the button comes up.
  /// `taken`: a WebKit page's press, which Dew keeps from WebKit.
  private static var downs: [MouseSideButton: (window: Int, point: NSPoint, taken: Bool)] = [:]

  /// Once per app.
  static func install() {
    guard monitor == nil else { return }
    // Pointer action: mouse-back-forward
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp, .swipe]) { event in
      if event.type == .swipe {
        guard let button = MouseSideButton(swipeDeltaX: event.deltaX), let window = event.window else { return event }
        let location = event.locationInWindow
        let taken = MainActor.assumeIsolated { () -> Bool in
          guard app(of: window) != nil else { return false }
          pressed(button, swipe: true, at: location, in: window)
          return true
        }
        return taken ? nil : event
      }
      guard let button = MouseSideButton(buttonNumber: event.buttonNumber) else { return event }
      let (type, number, location, window) = (event.type, event.windowNumber, event.locationInWindow, event.window)
      let taken = MainActor.assumeIsolated { () -> Bool in
        if type == .otherMouseDown {
          let taken = window.map { overWebKitPage(location, in: $0) } ?? false
          downs[button] = (number, location, taken)
          return taken
        }
        let down = downs.removeValue(forKey: button).flatMap { $0.window == number ? $0 : nil }
        guard let window else { return down?.taken ?? false }
        let point = down?.point ?? location
        let taken = down?.taken ?? overWebKitPage(point, in: window)
        pressed(button, swipe: false, at: point, in: window)
        return taken
      }
      return taken ? nil : event
    }
  }

  /// A press at `point` is a WebKit page's. WebKit follows the link under the pointer on a side button's click, and that
  /// link's navigation stops the Back or Forward Dew started a moment before (its policy check is still under way), so a
  /// WebKit page never gets the press, and can't cancel it (WKWebView has no native hook for that; a page script could
  /// tell, which Dew doesn't do).
  private static func overWebKitPage(_ point: NSPoint, in window: NSWindow) -> Bool {
    guard let app = app(of: window), let hit = (window.contentView?.superview ?? window.contentView)?.hitTest(point) else { return false }
    return app.browserHandle(containing: hit)?.pageEngine == .webkit
  }

  private static func app(of window: NSWindow) -> AppState? {
    if let controller = window.windowController as? MainWindowController, controller.app.window === window { return controller.app }
    return (window.windowController as? MiniWindowController)?.app
  }

  private static func pressed(_ button: MouseSideButton, swipe: Bool, at point: NSPoint, in window: NSWindow) {
    guard let app = app(of: window) else { return }
    // From the frame view, as the press went: the toast layer sits beside the content view there (`ToastLayer`).
    let root = window.contentView?.superview ?? window.contentView
    if let hit = root?.hitTest(point), let page = app.browserHandle(containing: hit) {
      let reached = (page as? any PageInputViewHandle)?.pressReachesEngine(on: hit) ?? true
      let engineCanGo = button == .back ? page.state.canGoBack : page.state.canGoForward
      // A swipe Dew always moves: no engine in Dew's windows does (Chrome's handling of it is its own window's, which
      // Dew's aren't), and Dew keeps it from a WebKit page, which would move itself too.
      guard swipe || MouseSideButton.dewMovesThePage(under: reached ? .page(page.pageEngine) : .dew, engineCanGo: engineCanGo) else { return }
      go(button, in: page, app: app)
      return
    }
    // Over Dew's own view: only where it covers a shown page; over the sidebar or the top bar, nothing.
    guard let tab = shownTab(at: point, in: window, app: app) else { return }
    if let peek = topPopup(in: window, app: app) { return go(button, in: peek, app: app) }
    go(button, in: tab, app: app)
  }

  /// A page shown in `window` whose card has `point`, though Dew's own view over it (an error card, its cover) took the
  /// press: the main or split page, or a mini-window's.
  private static func shownTab(at point: NSPoint, in window: NSWindow, app: AppState) -> BrowserTab? {
    let shown: [BrowserTab]
    if let id = app.effects.miniWindows.tabID(for: window) {
      shown = app.findTab(id).map { [$0] } ?? []
    } else {
      shown = [app.displayedPrimaryTab, app.displayedSecondaryTab].compactMap { $0 }
    }
    return shown.first { tab in
      guard let view = app.runtime.browser(for: tab)?.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
      return view.convert(view.bounds, to: nil).contains(point)
    }
  }

  /// A Peek (or pop-up) in front of the window's pages: a press over a page behind it goes to it, as Esc does.
  private static func topPopup(in window: NSWindow, app: AppState) -> (any BrowserHandle)? {
    let list = app.effects.miniWindows.tabID(for: window).flatMap { app.effects.miniWindows.modals(for: $0) } ?? app.modals
    if case .popup(let handle, _)? = list.current { return handle }
    return nil
  }

  private static func go(_ button: MouseSideButton, in page: any BrowserHandle, app: AppState) {
    if let tab = app.runtime.tab(for: page) { return go(button, in: tab, app: app) }
    // A Peek or pop-up: no tab, its own history only.
    switch button {
    case .back: if page.state.canGoBack { page.goBack() }
    case .forward: if page.state.canGoForward { page.goForward() }
    }
  }

  private static func go(_ button: MouseSideButton, in tab: BrowserTab, app: AppState) {
    switch button {
    case .back: if tab.liveState.canGoBack { app.runtime.goBack(tab) }  // the page an engine switch left included
    case .forward: if tab.liveState.canGoForward { app.runtime.goForward(tab) }
    }
  }
}
