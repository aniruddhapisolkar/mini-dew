import AppKit
import DewCore

extension AppState {
  /// A click on a page's row (TabRow): ⌘ toggles it in the selection, ⇧ extends the selection to it; a pop-up page
  /// shows its pop-up; a side page shows in the side pane (or toggles it, or takes the focus); the current main page
  /// takes the focus; any other page is gone to.
  func clickTabRow(_ tab: BrowserTab, favoriteOpen: Bool) {
    // Tips: a click that brings another page to the front is a pointer switch (whichever branch below does it).
    let before = focusedTab?.id
    defer { noteSidebarClick(before: before) }
    // Pointer action: page-command-click
    if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
      actions.toggleSelection(tab)
      return
    }
    // ⇧-click: the pages from the last one picked to this one.
    // Pointer action: page-shift-click
    if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
      actions.extendSelection(to: tab)
      return
    }
    guard let workspace = tab.workspace else { return }
    if let popup = runtime.popupHandle(for: tab) {
      actions.goToTab(tab)
      // A Peek already drawn, under a pop-up of its page's (or an extension's window) over it, stays under it.
      if !effects.peekIsDrawn(popup, for: tab) { effects.presentPopup(popup, for: tab) }
      return
    }
    // Agents: a thread's chat opens in the middle, one of its pages beside it.
    // An archived thread's chat clicked comes back to Chats.
    if workspace.isAgents, actions.openInHub(tab, click: true) {
      refreshDisplayedTabs()
      return
    }
    // A page of another workspace than the window's goes to that workspace and page.
    let inPlace = workspace === currentWorkspace
    if tab.displayInSideView {
      if inPlace && workspace.secondaryTab === tab && rightPanel.sideViewType == .sideWebView && rightPanel.showing {
        if workspace.liveState.focusedOn == .secondary {
          // Not in an animated transaction, as ⌘→ (`AppState.toggleSplitScreen`): the root's width animation moves it.
          rightPanel.toggleShowing()
          refreshDisplayedTabs()
        } else {
          workspace.liveState.focusedOn = .secondary
          syncEngineVisibility()
        }
        return
      }
      rightPanel.sideViewType = .sideWebView
      actions.goToTab(tab)
      return
    }
    if tab.isPrimary && inPlace && !favoriteOpen {
      workspace.liveState.focusedOn = .primary
      syncEngineVisibility()
      return
    }
    actions.goToTab(tab)
  }
}
