import Foundation

extension BrowserActions {
  /// Free (unload), the person's own (a page's menu, a select-mode selection's, a favorite's): a page a pane shows leaves
  /// it first, so nothing makes it again, and nothing takes its place. The pane shows what it shows with no page (the
  /// main pane the empty workspace's backdrop, Side its home); the page stays in its list, unloaded. The main page of a
  /// pair takes its attached side page with it, and the pair's split screen closes (`letGoOfAttached`); the open
  /// favorite closes without bringing back the page under it, which would load a page nobody asked for, and a favorite is
  /// back at its home address (`sendFavoriteHome`). The keyboard
  /// goes to the pane still showing a page. Every other unload (automatic suspension, closing, archiving, a profile move)
  /// leaves the selection as it is, so a workspace still goes back to the page used last.
  /// `sideGoes`: whether an attached side page is unloaded with its main page (Task Manager's: only one it named); one
  /// that isn't still leaves Side with the pair.
  public func unloadByHand(_ pages: [BrowserTab], sideGoes: (BrowserTab) -> Bool = { _ in true }) {
    var unloads: [BrowserTab] = []
    func add(_ page: BrowserTab) { if !unloads.contains(where: { $0 === page }) { unloads.append(page) } }
    for page in pages {
      add(page)
      if let side = leavePanes(page), sideGoes(side) { add(side) }
    }
    for page in unloads {
      fx.unload(page)
      sendFavoriteHome(page)
    }
  }

  /// `page` stops being shown or selected in the window's workspace: returns the side page attached to it when it was
  /// that workspace's main page (it goes too).
  private func leavePanes(_ page: BrowserTab) -> BrowserTab? {
    if page.isFavorite {
      let workspace: Workspace
      if library.activeFavorite === page, let current = library.currentWorkspace {
        library.activeFavorite = nil
        workspace = current
      } else if let shown = fx.closeFavoriteInOtherWindow(page) {
        // Open in another window (its right-click doesn't make it the active one): it closes onto no page there too.
        workspace = shown
      } else {
        return nil
      }
      if let under = workspace.primaryTab { workspace.liveState.unloadedMain = under }
      setPrimary(nil, in: workspace)
      settleKeyboard(in: workspace)
      return nil
    }
    guard let workspace = page.workspace else { return nil }
    var attached: BrowserTab?
    if workspace.primaryTab === page {
      attached = workspace.attachedSide(of: page)
      workspace.liveState.unloadedMain = page
      setPrimary(nil, in: workspace)
      // Another window's workspace: `followPair` runs only for the active window's, so Side lets go of the pair's page
      // here, or that window would go on showing it, and make it again.
      if let attached, workspace.secondaryTab === attached { setSecondary(nil, in: workspace) }
    }
    if workspace.secondaryTab === page {
      workspace.liveState.unloadedSide = page
      setSecondary(nil, in: workspace)
    }
    settleKeyboard(in: workspace)
    return attached
  }

  /// The keyboard goes to the pane that still shows a page: Side, beside an empty main pane, so ⌘W and the page
  /// commands reach the page that has the keys; the main page, beside an empty Side.
  private func settleKeyboard(in workspace: Workspace) {
    let mainShown = workspace.primaryTab != nil || (workspace === library.currentWorkspace && library.activeFavorite != nil)
    let sideShown = workspace.secondaryTab != nil && workspace === library.currentWorkspace
      && fx.rightPanelShown == RightPanelShown(showing: true, view: .sideWebView)
    if !mainShown, sideShown, let side = workspace.secondaryTab {
      workspace.liveState.focusedOn = .secondary
      fx.didActivate(side)
    } else if workspace.liveState.focusedOn == .secondary, workspace.secondaryTab == nil {
      workspace.liveState.focusedOn = .primary
    }
  }
}
