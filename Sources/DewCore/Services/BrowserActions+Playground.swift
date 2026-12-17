import Foundation

/// The tour's Playground 🛝 (`Workspace.playgroundWorkspaceID`): made when the tour starts, put away when it ends. Both
/// are the tour's doing, not the person's: no toast, no Undo, nothing in Recent Pages, and nothing reported to Tips.
extension BrowserActions {
  /// The Playground, if there is one (open or, by some other build's mistake, archived).
  public var playground: Workspace? { library.workspace(withID: Workspace.playgroundWorkspaceID) }

  /// Makes the Playground with its practice pages right after `home` (the workspace the person is on), or gives back
  /// the one there is: never two. `restoringPages`: one left over with pages missing gets them back (a tour that
  /// starts again has all three); false while a tour is under way, where a page marked done stays done.
  @discardableResult
  public func makePlayground(after home: Workspace?, restoringPages: Bool = true) -> Workspace {
    hints.automated {
      let workspace: Workspace
      if let existing = playground {
        workspace = existing
        if library.archivedWorkspaces.contains(existing) { WorkspaceArchivalUseCase.unarchive(existing, in: library) }
        guard restoringPages else { return workspace }
      } else {
        workspace = Workspace(id: Workspace.playgroundWorkspaceID, title: PlaygroundPages.workspaceTitle, icon: PlaygroundPages.workspaceIcon)
        let index = home.flatMap { library.workspaces.firstIndex(of: $0) }.map { $0 + 1 }
          ?? library.workspaces.firstIndex(where: \.isSpecial) ?? library.workspaces.count
        library.insertIntoWorkspaces(workspace, at: index)
      }
      let present = Set(workspace.tabs.compactMap { $0.isPlaygroundPractice ? $0.url : nil })
      for (index, page) in PlaygroundPages.pages.enumerated() {
        let url = PlaygroundPages.url(for: page)
        guard !present.contains(url) else { continue }
        workspace.insertIntoTabs(BrowserTab(url: url, title: page.title), at: min(index, workspace.tabs.count))
      }
      if workspace.primaryTab == nil || workspace.primaryTab?.workspace !== workspace {
        workspace.primaryTab = workspace.primaryTabs.first
      }
      return workspace
    }
  }

  /// Stages ephemeral tour practice pages (`pages`) at the top of the Pages section in `workspace` (the user's own
  /// regular non-private workspace), using `Workspace.insertPracticeTab` so no existing real page's `sortKey` or
  /// LiveSync record is touched. `needsFrontPage`: when true and `workspace` has no active page (`.fresh`), shows the
  /// first staged page (`Page one`) in front so `Page two` still has to be found in Lazy Search. On `.imported`
  /// (`needsFrontPage == false`), the user's active page stays untouched.
  @discardableResult
  public func stagePracticePages(in workspace: Workspace, needsFrontPage: Bool,
                                 pages: [PlaygroundPages.Page]) -> [BrowserTab] {
    hints.automated {
      let baseIndex = PinnedSection.isEnabled ? PinnedSection.boundaryIndex(in: workspace) : 0
      var insertOffset = 0
      var staged: [BrowserTab] = []
      for page in pages {
        let url = PlaygroundPages.url(for: page)
        if let existing = workspace.tabs.first(where: { $0.isPlaygroundPractice && $0.url == url }) {
          staged.append(existing)
          continue
        }
        let tab = BrowserTab(url: url, title: page.title)
        workspace.insertPracticeTab(tab, at: min(baseIndex + insertOffset, workspace.tabs.count))
        insertOffset += 1
        staged.append(tab)
      }
      if needsFrontPage, workspace.primaryTab == nil || workspace.primaryTab?.workspace !== workspace {
        workspace.primaryTab = staged.first ?? workspace.primaryTabs.first
      }
      return staged
    }
  }

  /// Removes a single practice tab during `Show me`, detaching any genuine subpages first so they are never closed.
  @discardableResult
  public func removePracticeTabForShowMe(_ tab: BrowserTab) -> Bool {
    guard tab.isPlaygroundPractice, let workspace = tab.workspace else { return false }
    return hints.automated {
      for child in TabRemovalUseCase.orderedChildren(of: tab, in: workspace) where !child.isPlaygroundPractice {
        child.parent = nil
      }
      return removeTab(tab, userInitiated: true)
    }
  }

  /// Sweeps every ephemeral tour practice page from all open and archived workspaces, detaching genuine subpages first,
  /// repairing `primaryTab`/`secondaryTab`, invalidating practice-only close Undos/reopens, clearing Recent Pages, and
  /// cleaning up any legacy Playground workspace left by an older build. Never modifies genuine pages or pages the user
  /// navigated to a real URL.
  @discardableResult
  public func sweepPracticePages(home: Workspace? = nil) -> Bool {
    practiceSweepGeneration += 1
    let hadLegacyPlayground = playground != nil
    let swept = hints.automated { () -> Bool in
      var removedAny = false
      let allWorkspaces = library.workspaces + library.archivedWorkspaces.filter { !library.workspaces.contains($0) }
      for workspace in allWorkspaces where !workspace.isPlayground {
        let practice = workspace.tabs.filter(\.isPlaygroundPractice)
        guard !practice.isEmpty else { continue }
        removedAny = true
        for tab in practice {
          for child in TabRemovalUseCase.orderedChildren(of: tab, in: workspace) where !child.isPlaygroundPractice {
            child.parent = nil
          }
          tab.liveState.pendingDeletion = true
          workspace.selectionRemove(tab)
          workspace.removePracticeTab(tab)
          fx.unload(tab)
        }
        if let primary = workspace.primaryTab, !workspace.tabs.contains(where: { $0 === primary }) {
          workspace.primaryTab = workspace.primaryTabs.first
        }
        if let secondary = workspace.secondaryTab, !workspace.tabs.contains(where: { $0 === secondary }) {
          workspace.secondaryTab = workspace.secondaryTabs.first
          if workspace.secondaryTab == nil, workspace === library.currentWorkspace {
            let asksDew = fx.rightPanelShown.map { $0.showing && $0.view == .assistant } == true
            if !asksDew { fx.setSplitScreen(open: false) }
          }
        }
      }
      forgetPracticePages()
      return removedAny
    }
    let legacyGone = putAwayPlayground(home: home)
    return legacyGone || (!hadLegacyPlayground && swept)
  }

  /// Whether any workspace (open or archived) still holds a tour practice page.
  public var hasAnyPracticePages: Bool {
    library.workspaces.contains { $0.tabs.contains(where: \.isPlaygroundPractice) }
      || library.archivedWorkspaces.contains { $0.tabs.contains(where: \.isPlaygroundPractice) }
  }

  /// Puts the Playground away, silently (`BrowserActions.putAwayPlayground`): what the person opened there goes back
  /// to the workspace they came from. Legacy cleanup kept for profiles upgraded mid-tour from an earlier build.
  @discardableResult
  public func putAwayPlayground(home: Workspace? = nil) -> Bool {
    practiceSweepGeneration += 1
    guard let playground else {
      forgetPracticePages()
      return true
    }
    return hints.automated {
      // Where its pages can go: an ordinary workspace for an ordinary Playground.
      let library = self.library
      let takes: (Workspace) -> Bool = { workspace in
        if workspace === playground || workspace.isBuiltIn { return false }
        return library.workspaces.contains(workspace)
      }
      let back = [home].compactMap { $0 }.first { takes($0) && $0.isPrivate == playground.isPrivate }
        ?? library.workspaces.first { takes($0) && !$0.isPrivate }
      if library.archivedWorkspaces.contains(playground) { WorkspaceArchivalUseCase.unarchive(playground, in: library) }
      // What the person opened there is theirs: it goes home, in its order, before anything is removed.
      let kept = playground.tabs.filter { !$0.isPlaygroundPractice && !$0.isFreshNewPage }
      // No workspace of their own to take them (everything else private or gone): one is made for them. (Not for an
      // incognito Playground's pages: nothing ordinary can take those.)
      if !kept.isEmpty, let target = back ?? (playground.isPrivate ? nil : CreateWorkspaceUseCase().execute(.init(library: library, title: "Home", icon: "🏠"))) {
        // A folder they made there comes along, so its pages are still in it (a folder of practice pages only goes).
        let folders = playground.folders.filter { folder in kept.contains { $0.folderID == folder.id } }
        // (A page moved to another workspace leaves its folder there: noted first, and put back once the folder came too.)
        let memberships = Dictionary(uniqueKeysWithValues: kept.compactMap { tab in tab.membership.map { (ObjectIdentifier(tab), $0) } })
        for tab in kept where tab.workspace === playground && tab.parent.map({ kept.contains($0) }) != true {
          moveTab(tab, to: target, canUndo: false)
        }
        for tab in kept where tab.workspace === playground { moveTab(tab, to: target, canUndo: false) }
        for folder in folders {
          let members = kept.filter { memberships[ObjectIdentifier($0)]?.folderID == folder.id && $0.workspace === target }
          guard !members.isEmpty else { continue }
          playground.removeFolder(folder)
          target.insertFolder(folder)
          for tab in members { tab.setMembership(memberships[ObjectIdentifier(tab)]) }
        }
        if !folders.isEmpty { FolderLayout.normalize(target) }
      }
      // Only the practice pages (and an untouched New Page) are removed.
      for tab in playground.tabs where tab.isPlaygroundPractice || tab.isFreshNewPage {
        tab.liveState.pendingDeletion = true
        playground.removeFromTabs(tab)
        fx.unload(tab)
      }
      forgetPracticePages()
      // A page that couldn't move stays where it is, in a Playground that stays too.
      guard playground.tabs.isEmpty else {
        if playground.primaryTab.map({ !playground.tabs.contains($0) }) ?? true { playground.primaryTab = playground.primaryTabs.first }
        return false
      }
      playground.primaryTab = nil
      playground.secondaryTab = nil
      if library.currentWorkspace === playground {
        if let back, !library.isShownInOtherWindow(back) { goToWorkspace(back, userInitiated: false) } else { goToLastAccessedWorkspace() }
      }
      library.removeFromWorkspaces(playground)
      sidePageMemory.forget(playground.id)
      if library.currentWorkspace === playground {
        library.currentWorkspace = library.workspaces.first { !library.isShownInOtherWindow($0) } ?? library.workspaces.first
      }
      unloadUnshownFavorites()
      return true
    }
  }

  /// The practice pages marked done during the tour leave Recent Pages: nothing of the Playground can be opened again
  /// from there (their Undo does nothing once the Playground is gone: `removingTab`).
  private func forgetPracticePages() {
    forgetClosed { $0.isPlaygroundPractice }
  }
}
