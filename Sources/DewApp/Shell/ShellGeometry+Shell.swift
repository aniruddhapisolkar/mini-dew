import AppKit
import DewCore

// Out of RootView.swift, so `dew ui state` (DewCommands+UIState.swift) uses it too.
extension AppState {
  /// A web split keeps both page bars. A single page never reveals a second bar over the page.
  var sidebarPageBars: Bool? {
    guard sidebarAddressSelected, !buttonEditing.isEditing else { return nil }
    if splitScreenShowsSideTab { return true }
    return showsSidebarAddress ? false : nil
  }

  var pageToolbarVisible: Bool { sidebarPageBars ?? layout.currentShowTopBar }

  enum StoplightPlacement { case left, rightSidebar, island }

  /// A hidden page bar alone can move the controls to the right, but only a sidebar address
  /// opts into the corner. Customizing temporarily puts the address back on the page.
  var stoplightPlacement: StoplightPlacement {
    guard layout.sidebarOnRight else { return .left }
    guard showsSidebarAddress else { return pageToolbarVisible ? .left : .rightSidebar }
    return preferences.stoplightIsland && !isFullScreen ? .island : .rightSidebar
  }

  // Customizing temporarily moves the field, but collapsing still enters Focus.
  var sidebarCollapseEntersFocus: Bool {
    sidebarAddressSelected && layout.showLeftPanel && !layout.leftPanelFloatingEnabled && !focus.focusMode && !layout.isSmallWindow
  }

  // In Focus or a web split, the field travels with the panel even offscreen.
  var showsSidebarAddress: Bool {
    !buttonEditing.isEditing && (sidebarCollapseEntersFocus || ((focus.focusMode || splitScreenShowsSideTab) && sidebarAddressSelected))
  }
}

extension ShellGeometry.Input {
  /// The shell's geometry inputs for a window of this size (the command layer's: `CommandLayerRoot`); the same as the
  /// root's (`shell(of:windowSize:)`).
  @MainActor init(app: AppState, size: CGSize) { self = .shell(of: app, windowSize: size) }

  /// What `RootView` lays the shell out with in a window `windowSize` big; `dew ui state` reads its frames from the
  /// same (`DewUIState.Layout`).
  @MainActor
  static func shell(of app: AppState, windowSize: CGSize, hasNotch: Bool? = nil) -> ShellGeometry.Input {
    var input = ShellGeometry.Input(
      layout: app.layout,
      windowSize: windowSize,
      sidebarWidth: app.sidebar.liveResizeWidth,
      rightPanelWidth: app.rightPanel.showing ? app.rightPanel.width : 0,
      rightPanelOverlay: app.rightPanel.showHover,
      edgeToEdge: app.isFullScreen && app.focus.focusMode,
      hasNotch: hasNotch ?? ((NSScreen.main?.safeAreaInsets.top ?? 0) > 0),
      stripRail: !app.workspaceRow.isOn)
    if let pageBars = app.sidebarPageBars {
      // Only a visible web split gets its own bars. A chat or an empty panel needs no duplicate navigation.
      // RootView samples state before it has a window size, so visibility must come from the pane state.
      input.topBarVisible = pageBars
      input.topBarDocked = pageBars
      // Keep popovers and pointers attached to the controls they reveal. Top-edge hover alone never reveals them.
      let layout = app.layout
      if !input.sidebarDocked && (layout.showingExtensionPopover || layout.showingExtensionPrompt
          || (!pageBars && (layout.showingTranslatorPopover || layout.guideHoldsTopBar || layout.pointHoldsTopBar))) {
        input.sidebarVisible = true
      }
    }
    return input
  }
}
