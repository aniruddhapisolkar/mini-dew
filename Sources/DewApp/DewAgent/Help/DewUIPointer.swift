import AppKit
import DewCore

/// What Help's guides (`GuidePlayer`) and agents' points in Dew's own UI (`UIPointPlayer`, `dew point --ui`) share:
/// finding a control by its anchor in one window and its own, the hidden chrome it's in, and where its card goes. Both
/// draw the box with `GuideMarkWindow` and the card's notched glass (`GuideCardGlass`), so the person learns one look.
@MainActor
enum DewUIPointer {
  /// The anchor on screen, in `main` or one of its own windows: a popover or panel (searched first: they're over it),
  /// never another browser window, a mini-window or a page in full screen, whose controls have the same ids.
  static func locate(_ id: String, main: NSWindow) -> (window: NSWindow, screen: NSRect)? {
    // A window with no parent counts too: popovers (the workspace's settings) and Dew's panels have none. Other browser
    // windows, mini-windows and full-screen pages are left out by their class below.
    func ownedByMain(_ window: NSWindow) -> Bool {
      var parent = window.parent
      while let p = parent { if p === main { return true }; parent = p.parent }
      return window.parent == nil
    }
    let own = NSApp.windows.filter { window in
      window !== main && window.isVisible && !(window is MainWindow) && !(window is MiniWindow) && !(window is HTMLFullscreenWindow)
        && !(window is GuideMarkWindow) && !(window is GuideCardPanel) && !(window is any UIPointerSkipped) && ownedByMain(window)
    }
    for window in own + [main] {
      guard let rect = UIAnchors.visibleFrame(id, in: window) else { continue }
      return (window, window.convertToScreen(rect))
    }
    return nil
  }

  /// The hidden chrome `id` is in, if it's hidden now: the top bar or the sidebar, which show while something points
  /// into them, as hovering their edge would show them. Hidden, they stay laid out (their controls have frames), so it's
  /// whether they show, not whether the control is found.
  static func hiddenChrome(_ id: String, app: AppState) -> (topBar: Bool, sidebar: Bool) {
    let layout = app.layout
    // A split keeps both page bars visible. Reveal the sidebar only for controls that stayed there.
    if app.showsSidebarAddress {
      if id.hasPrefix("extension.pinned.") || id.hasPrefix("extension.overflow.") { return (false, !layout.sidebarVisible) }
      if id.hasPrefix("topbar."), let item = ButtonLayout.BuiltIn(rawValue: String(id.dropFirst("topbar.".count))),
         app.preferences.buttonLayout.place(of: item) != .titleBar {
        return (false, !layout.sidebarVisible)
      }
    }
    let topBar = id.hasPrefix("topbar.") && !app.pageToolbarVisible
    let inSidebar = id.hasPrefix("sidebar.") || id.hasPrefix("tabRow.") || id.hasPrefix("applets") || id.hasPrefix("workspaceRow.")
      || id.hasPrefix("workspaceTitle.")
    // A strip (the sidebar at the top or bottom) has no page rows, title or applets' grid: nothing to hold it out for (the
    // card then says its target isn't on screen, as for anything else missing).
    return (topBar, inSidebar && !layout.sidebarVisible && !layout.sidebarPlacement.isHorizontal)
  }

  /// Where a card of `size` goes beside `target` (screen) in `window`, clear of it and of `avoid`, and its notch towards
  /// it; centered near the window's top with nothing to point at.
  static func card(size: NSSize, near target: NSRect?, in window: NSWindow, avoid: [NSRect])
    -> (frame: NSRect, notch: (edge: GuideCardPlacement.Edge, offset: CGFloat)?) {
    let bounds = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
    var avoid = avoid
    // Close to the box, the card's notch a few points off it.
    if let target { avoid.append(target.insetBy(dx: -GuideMarkWindow.outset, dy: -GuideMarkWindow.outset)) }
    let frame = GuideCardPlacement.place(size: size, near: target, in: window.frame, screen: bounds, avoid: avoid, gap: 1)
    let glass = frame.insetBy(dx: GuideCardPanel.inset, dy: GuideCardPanel.inset)
    let notch = target.flatMap {
      GuideCardPlacement.notch(card: glass, control: $0.insetBy(dx: -GuideMarkWindow.outset, dy: -GuideMarkWindow.outset),
                               margin: GuideCardShape.halfBase + Metrics.tabRowCornerRadius)
    }
    return (frame, notch)
  }

  /// The box's window over `window`, a level above it, showing `box` (screen).
  static func showMark(_ mark: GuideMarkWindow, over window: NSWindow, box: NSRect, done: Bool, color: NSColor = GuideMarkModel.dewAgent) {
    // Set only when it changes: setting a window's level, even to the same one, isn't free. On every tick of a point
    // (6 a second) it cost Dew 1–2% of a core, where the cost test (`ui point: a point costs little`) allows 1%.
    let level = NSWindow.Level(rawValue: max(window.level.rawValue, NSWindow.Level.normal.rawValue) + 1)
    if mark.level != level { mark.level = level }
    if mark.frame != window.frame { mark.setFrame(window.frame, display: false) }
    mark.show(box: box, done: done, color: color)
    if !mark.isVisible { mark.orderFront(nil) }
  }
}

/// A card window of Dew's own that `DewUIPointer` never looks in for a control (an agent's point-out card,
/// `UIPointCardPanel`, in a build with agents).
protocol UIPointerSkipped: NSWindow {}
