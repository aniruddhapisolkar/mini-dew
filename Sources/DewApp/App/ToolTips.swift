import AppKit
import DewCore

extension AppState {
  /// Keycaps of the shortcut a hint shows for a command (`ShortcutStore.displayShortcut`: the active mapping, the
  /// user's remaps, none when it has none). Reading it in a view's body updates the view when the mapping changes.
  func keycaps(_ id: CommandID) -> [String] { commandSystem?.env.shortcuts.keycaps(for: id) ?? [] }
  /// The command's keys as sentences name them ("⌘Y"); nil when it has none, and the sentence leaves keys out.
  func glyphs(_ id: CommandID) -> String? { commandSystem?.env.shortcuts.glyphs(for: id) }

  /// Keycaps of a fixed key that isn't a command's shortcut (⌘Esc leaving focus mode), spelled like the others.
  func keycaps(_ shortcut: Shortcut) -> [String] { commandSystem?.env.shortcuts.keycaps(for: shortcut) ?? shortcut.strings }
}

/// Tells Dew's tooltips (`DewToolTipCenter`) when to stay hidden. The tooltip itself reads no app state: Settings and
/// the other command modals draw in a hosting view that has none.
@MainActor
enum ToolTipGate {
  /// Watches a window's state, from when it is registered (`BrowserWindows.add`).
  static func watch(_ app: AppState) {
    DewToolTipCenter.shared.gate = { [weak services = app.services] window, layer in
      guard layer != .standalone, let windows = services?.windows else { return true }
      let apps = windows.open
      // A tile dragged from under the pointer sends no hover change: the tooltip would ride along beside the ghost.
      // ⌥⌘N's bar floats over another app: no Dew tooltip shows with it.
      if apps.contains(where: { $0.sidebar.isDragging }) { return false }
      if services?.commandSystem?.env.modals.modal?.isQuickSearch == true { return false }
      guard layer == .base else { return true }
      // A modal covers the window's own controls (its own show: `dewToolTipLayer(.modal)`). The tooltip's window is
      // the main window, or a popover of it.
      var root = window
      while let parent = root.parent { root = parent }
      guard let app = apps.first(where: { $0.window === root }) else { return true }
      // A folder's peek is out beside the sidebar, where its rows' tooltips go.
      return !coveredByModal(app) && app.sidebar.peekItemID == nil
    }
    // The floating sidebar shown over the top bar and the page: the pointer on it isn't on their buttons.
    DewToolTipCenter.shared.coveredByPanel = { [weak services = app.services] window, point in
      guard let app = services?.windows.open.first(where: { $0.window === window }),
            app.layout.leftPanelFloatingEnabled, app.layout.sidebarVisible else { return false }
      // A strip's panel: the band it covers across the window, not a column's width.
      if app.layout.sidebarPlacement.isHorizontal, let size = window.contentView?.bounds.size {
        let strip = ShellGeometry(ShellGeometry.Input(app: app, size: size)).strip
        return strip?.contains(CGPoint(x: point.x, y: size.height - point.y)) ?? false
      }
      let width = app.sidebar.liveResizeWidth ?? app.layout.savedLeftPanelWidth
      return ShellGeometry.isOverFloatingSidebar(point.x, windowWidth: window.frame.width, sidebarWidth: width,
                                                 sidebarOnRight: app.layout.sidebarOnRight)
    }
    // A sidebar on the right: tooltips asked for on a control's trailing side open toward the page.
    DewToolTipCenter.shared.mirroredSides = { [weak services = app.services] window, point in
      var root = window
      while let parent = root.parent { root = parent }
      guard let app = services?.windows.open.first(where: { $0.window === root }), app.layout.sidebarOnRight,
            app.layout.sidebarVisible, let width = root.contentView?.bounds.width else { return false }
      let column = app.sidebar.liveResizeWidth ?? app.layout.savedLeftPanelWidth
      let reach = app.layout.leftPanelFloatingEnabled ? ShellGeometry.floatingSidebarPanelMaxX(sidebarWidth: column) : column
      return window === root && point.x >= width - reach
    }
    track(app)
  }

  /// A modal is up over the main window's controls: one of the window's own (Peek, Dew's questions; a page's card covers
  /// only its page), or a command modal drawn in this window (Lazy Search, Settings; not an extension's pop-up, a
  /// mini-window's modal or ⌥⌘N's bar, which are drawn elsewhere).
  private static func coveredByModal(_ app: AppState) -> Bool {
    if app.cards.coversWindow { return true }
    guard app.isActiveWindow, let modals = app.commandSystem?.env.modals else { return false }
    return CommandModalLayer.showsContent(modals)
  }

  /// What the gate reads in one window.
  private struct Inputs: Equatable {
    var modal: Bool
    var peek: Bool
    var dragging: Bool
    var quickSearch: Bool
  }

  private static var last: [ObjectIdentifier: Inputs] = [:]

  /// A change to what the gate reads takes the shown tooltips away (they come back when the pointer does). Only a
  /// change: the same value written again (no drag, still no drag) leaves a waiting tooltip alone.
  private static func track(_ app: AppState) {
    let id = ObjectIdentifier(app)
    let inputs = withObservationTracking {
      DewToolTipCenter.shared.reduceHints = app.preferences.reduceHints
      return Inputs(modal: coveredByModal(app), peek: app.sidebar.peekItemID != nil, dragging: app.sidebar.isDragging,
                    quickSearch: app.commandSystem?.env.modals.modal?.isQuickSearch == true)
    } onChange: { [weak app] in
      Task { @MainActor in
        guard let app, !app.isClosed else {
          last[id] = nil
          return
        }
        track(app)
      }
    }
    if let before = last[id], before != inputs {
      // A folder's peek closing covers nothing new: the tooltip of the control the pointer went to meanwhile stays,
      // and shows now if its wait ended under the peek.
      var peekClosed = before, peekOpened = before
      peekClosed.peek = false
      peekOpened.peek = true
      if before.peek, peekClosed == inputs {
        DewToolTipCenter.shared.retryGated()
      } else if !before.peek, peekOpened == inputs {
        // A folder's peek opening: the shown tooltips go, a waiting one waits on for the peek to close. This runs a
        // turn after the peek opened, and the pointer may have gone onto a control meanwhile.
        DewToolTipCenter.shared.dismissShown()
      } else {
        DewToolTipCenter.shared.dismissAll()
      }
    }
    last[id] = inputs
  }
}
