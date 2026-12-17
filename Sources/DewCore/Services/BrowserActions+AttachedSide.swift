import Foundation

/// Pages paired with a main page. Any page can be attached to a main page as its side page (`BrowserTab.attachedToID`),
/// a main page having at most one: the two share the main page's row and show together, side by side. The attached page
/// is that main page's alone: it isn't in the Side section, no other page shows it beside it, and no pick of a side
/// page finds it (`Workspace.secondaryTabs`). Showing a main page without one puts back the loose side page shown last
/// (`WorkspaceLiveState.lastLooseSide`), or closes the split screen: Side is empty for it. Not in Agents, whose split
/// screen is its threads' (`showBesideThread`).
extension BrowserActions {
  /// Whether `page` can be attached to main page `main`: two pages of one workspace, outside Agents, `main` in Main;
  /// `page` from either section (no need to move it to Side first), one page alone
  /// (no subpages, not a subpage) and not a main page with a side page of its own.
  public func canAttach(_ page: BrowserTab, to main: BrowserTab) -> Bool {
    // (Not an unused New Page: the page it joins taking its pane would prune it on the way, and one with a pair would go
    // with the next page shown.)
    guard let workspace = page.workspace, main.workspace === workspace, !workspace.isAgents, page !== main,
          !page.isFavorite, !main.isFavorite, !main.displayInSideView, !page.isFreshNewPage, !main.isFreshNewPage
    else { return false }
    let single = page.parent == nil && !page.childTabs.contains { !$0.liveState.pendingDeletion }
    let hasOwnSide = !page.displayInSideView && workspace.attachedSide(of: page) != nil
    return single && !hasOwnSide && !page.liveState.pendingDeletion && !main.liveState.pendingDeletion
  }

  /// Attaches `page` to main page `main` (a drop on the middle of its row, "Split with" in a row's menu): a main page goes
  /// to Side first. Another page attached to `main` lets go of it (a loose side page again). With `main` shown, or `page`
  /// the page shown (it goes beside `main`, which comes forward), the pair shows at once; anywhere else, `page` leaves the
  /// split screen it showed in. One Undo.
  @discardableResult
  public func attach(_ page: BrowserTab, to main: BrowserTab) -> Bool {
    guard canAttach(page, to: main), let workspace = page.workspace, workspace.attachedSide(of: main) !== page else { return false }
    let current = workspace === library.currentWorkspace
    let panel = current ? fx.rightPanelShown : nil
    let wasShown = workspace.primaryTab === page
    // The loose side page to go back to: not `page`, which Side shows on its way there (`setSecondary`).
    let looseBefore = workspace.liveState.lastLooseSide.flatMap { $0 === page ? nil : $0 }
    undoablePairing(in: workspace, title: "Paired") {
      suppressingSidePageMemorySync {
        // Its main page first, so the page going to Side isn't the page shown (`mainLetsGo` would pick another).
        if wasShown { setPrimary(main, in: workspace, followsPair: false) }
        if !page.displayInSideView {
          if wasShown {
            toggleTabInSideView(page, userInitiated: false)
          } else {
            // A main page that isn't shown goes to Side without showing there (no pane, no use stamped, no split screen
            // of its own): Side and the split screen stay as they are, an unused New Page there too.
            page.liveState.sideTrip = nil
            // A side page isn't pinned, paired or not (`PinnedSection.canPin`): the pair's Undo gives the pin back.
            unpinGoingToSide(page, withSubpages: false)
            page.displayInSideView = true
            page.collapseChildren = false
            reorderForPinnedList(page)
            FolderLayout.normalize(workspace)
          }
        }
        workspace.liveState.lastLooseSide = looseBefore
        for other in workspace.allSideTabs where other !== page && other.attachedToID == main.id { other.attachedToID = nil }
        page.attachedToID = main.id
        if workspace.primaryTab === main {
          var savedPanel = panel
          if preferences.autoCollapseAskDew, wasShown, savedPanel?.view == .assistant { savedPanel?.showing = false }
          workspace.liveState.beforePair = workspace.liveState.beforePair ?? .init(panel: savedPanel)
          followPair(from: nil, to: main, in: workspace)
          workspace.liveState.focusedOn = wasShown ? .secondary : .primary
        } else if current {
          letGoOfAttached(in: workspace, panel: panel)
        }
      }
    }
    return true
  }

  /// `side` is no longer attached to a main page (⋯ → Separate): a main page of its own, right under the page it was
  /// paired with. Shown beside it, the split screen closes, as leaving a pair does.
  /// One Undo.
  @discardableResult
  public func detach(_ side: BrowserTab) -> Bool {
    guard let workspace = side.workspace, side.attachedToID != nil else { return false }
    let main = workspace.attachedMain(of: side)
    let wasShown = workspace.secondaryTab === side
    let current = workspace === library.currentWorkspace
    undoablePairing(in: workspace, title: "Separated") {
      side.attachedToID = nil
      guard let main else { return }
      // As a drop right under it: in its folder (or none) and on its side of the hairline, as `dropPages` places one.
      let slot = DropSlot(tab: main, above: false)
      TabDropResolver.drop(side, slot: slot, sub: false, actions: self)
      if side.parent == nil { side.setMembership(slot.membership) }
      TabDropResolver.settlePin(of: side, at: slot, actions: self)
      FolderLayout.normalize(workspace)
      guard wasShown else { return }
      workspace.liveState.beforePair = nil
      if workspace.liveState.focusedOn == .secondary { workspace.liveState.focusedOn = .primary }
      if current, fx.isSplitScreenOpen { fx.restoreRightPanel(RightPanelShown(showing: false, view: .sideWebView)) }
    }
    return true
  }

  /// Main page `main` is now shown in `workspace` (it was `previous`): its attached side page comes beside it, opening the
  /// split screen; with none, Side lets go of another page's attached one (`letGoOfAttached`), the panel back as it was
  /// before a pair took it. Only for the workspace the window shows.
  func followPair(from previous: BrowserTab?, to main: BrowserTab?, in workspace: Workspace) {
    guard workspace === library.currentWorkspace, !workspace.isAgents else { return }
    if let main, let side = workspace.attachedSide(of: main) {
      if workspace.liveState.beforePair == nil {
        var panel = fx.rightPanelShown
        if preferences.autoCollapseAskDew, previous !== main, panel?.view == .assistant { panel?.showing = false }
        workspace.liveState.beforePair = .init(panel: panel)
      } else if preferences.autoCollapseAskDew, let previous, previous !== main, workspace.liveState.beforePair?.panel?.view == .assistant {
        // Ask Dew saved on another pair's page doesn't come back on this one.
        workspace.liveState.beforePair?.panel?.showing = false
      }
      setSecondary(side, in: workspace)
      if !fx.isSplitScreenOpen { fx.setSplitScreen(open: true) }
      return
    }
    let before = workspace.liveState.beforePair
    workspace.liveState.beforePair = nil
    letGoOfAttached(in: workspace, panel: before?.panel)
  }

  /// Side shows no page attached to a main page other than the one shown: it goes back to the loose side page shown
  /// last (`lastLooseSide`), or none (Side empty for this page), and the split screen closes: a pair's split screen
  /// doesn't become the general one. The loose side page shows when it's opened again. A right panel the pair took from
  /// another view (`panel`: an extension's, the to-dos) gets it back.
  func letGoOfAttached(in workspace: Workspace, panel: RightPanelShown?) {
    guard let shown = workspace.secondaryTab, let owner = workspace.attachedMain(of: shown),
          owner !== workspace.primaryTab else { return }
    let back = workspace.liveState.lastLooseSide.flatMap {
      $0 !== shown && workspace.secondaryTabs.contains($0) && !$0.liveState.pendingDeletion ? $0 : nil
    }
    setSecondary(back, in: workspace)
    if workspace.liveState.focusedOn == .secondary, back == nil { workspace.liveState.focusedOn = .primary }
    guard workspace === library.currentWorkspace else { return }
    // The right panel showing something else now (an extension's, the to-dos) stays as it is.
    func isSplit(_ p: RightPanelShown) -> Bool { p.view == .sideWebView || p.view == .home }
    if let now = fx.rightPanelShown, now.showing, !isSplit(now) { return }
    if let panel, panel.showing, !isSplit(panel), !(preferences.autoCollapseAskDew && panel.view == .assistant) {
      fx.restoreRightPanel(panel)
    } else {
      fx.restoreRightPanel(RightPanelShown(showing: false, view: .sideWebView))
    }
  }
}
