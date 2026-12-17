import Foundation

/// Favorites: up to `BrowserLibrary.favoriteLimit` pages kept above a workspace's pages. The workspaces on a profile
/// share its set (`FavoriteScope`). A favorite is one live page for every workspace of its set (like a desktop app):
/// opening it shows it in the main pane of the current workspace, whose own page waits underneath until the user goes to
/// a page or another workspace.
extension BrowserActions {
  /// Every workspace shows favorites; a private one only while the shared set has some, as nothing is added there:
  /// without any, the space stays empty.
  public func showsFavorites(in workspace: Workspace?) -> Bool {
    guard let workspace else { return false }
    return editsFavorites(in: workspace) || !library.favorites(in: workspace.favoriteScope).isEmpty
  }

  /// Favorites are made, added and unfavorited in every workspace but a private one, which only opens the shared set's.
  public func editsFavorites(in workspace: Workspace?) -> Bool {
    workspace?.editableFavoriteScope != nil
  }

  public func favoritePlacesLeft(in workspace: Workspace?) -> Int {
    guard let scope = workspace?.editableFavoriteScope else { return 0 }
    return library.favoritePlacesLeft(in: scope)
  }

  /// In the current workspace's set.
  public var favoritePlacesLeft: Int { favoritePlacesLeft(in: library.currentWorkspace) }

  /// A real page of a workspace that edits favorites, while its set has room (not one in a mini-window).
  public func canMakeFavorite(_ tab: BrowserTab) -> Bool {
    guard let workspace = tab.workspace, favoritePlacesLeft(in: workspace) > 0 else { return false }
    // (The tour's practice pages stay in the Playground.)
    return tab.url != nil && !tab.isNewPage && !tab.liveState.pendingDeletion
      && tab.liveState.miniWindowID == nil && tab.dewPage != .agentThread && !library.agentThreadSourceIsPrivate(tab)
      && !tab.isPlaygroundPractice
  }

  /// A workspace that shows `scope`'s set: the current one if it does, else the most recently used workspace on the
  /// set's profile (a private one only when there's no other: a notification click shouldn't land in one).
  func workspace(showing scope: FavoriteScope) -> Workspace? {
    if library.currentWorkspace?.favoriteScope == scope { return library.currentWorkspace }
    let live = library.workspaces.filter { $0.archivedTimestamp == nil && $0.favoriteScope == scope }
    let candidates = live.contains { !$0.isPrivate } ? live.filter { !$0.isPrivate } : live
    return candidates.max { ($0.liveState.lastAccessed ?? .distantPast) < ($1.liveState.lastAccessed ?? .distantPast) }
  }

  /// Where the pages a favorite opens go (its links, its popups sent to the side or popped out): the current workspace when
  /// it shows the favorite's set and isn't private, else the most recently used one that does, else (the shared set) Quick.
  /// From a private workspace they follow the usual browser behavior: they stay in the favorite's
  /// profile, signed in, with `window.opener`, as an installed web app's links open in a normal window — never as private
  /// pages. Nil for a favorite of a profile no workspace is on.
  public func workspace(forLinksOf favorite: BrowserTab) -> Workspace? {
    guard favorite.isFavorite, let scope = favorite.favoriteScope else { return nil }
    if let current = library.currentWorkspace, current.editableFavoriteScope == scope { return current }
    let live = library.workspaces.filter { $0.archivedTimestamp == nil && !$0.isSpecial && $0.editableFavoriteScope == scope }
    if let recent = live.max(by: { ($0.liveState.lastAccessed ?? .distantPast) < ($1.liveState.lastAccessed ?? .distantPast) }) {
      return recent
    }
    // The shared set's links with no workspace of the person's on it: Quick, where pages without a home go, on
    // Personal as the set is.
    return scope == .shared ? ensureQuick() : nil
  }

  /// Favorites whose set no workspace shows (its own workspace archived, deleted, made private or back on the shared profile)
  /// stop running: they're exempt from suspension, and nothing could show them.
  public func unloadUnshownFavorites() {
    for (scope, tabs) in library.favoriteSets where workspace(showing: scope) == nil {
      for tab in tabs where tab.liveState.hasBrowser {
        if library.activeFavorite === tab { library.activeFavorite = nil }
        fx.unload(tab)
        sendFavoriteHome(tab)
      }
    }
  }

  /// Pins a page into its workspace's set: it leaves the workspace's list (subpages stay there, outdented) and keeps its
  /// live page, so a page on screen stays on screen, now as the open favorite. The workspace shows the next page of its
  /// list. Where it was is remembered (`favoriteOrigin`) for unfavoriting.
  @discardableResult
  public func makeFavorite(_ tab: BrowserTab, at index: Int? = nil) -> Bool {
    guard canMakeFavorite(tab), let workspace = tab.workspace, let scope = workspace.editableFavoriteScope,
          let position = workspace.tabs.firstIndex(of: tab) else { return false }
    let isCurrent = workspace === library.currentWorkspace
    let wasShown = isCurrent && library.activeFavorite == nil && !tab.displayInSideView && workspace.primaryTab === tab
    let parent = tab.parent
    let familyPosition = parent.flatMap { workspace.tabs.firstIndex(of: $0) } ?? position
    let origin = FavoriteOrigin(workspaceID: workspace.id,
                              previousTabID: workspace.tabs[..<familyPosition].last { $0.parent == nil }?.id,
                              parentTabID: parent?.id,
                              previousSiblingID: parent.flatMap { p in workspace.tabs[..<position].last { $0.parent === p }?.id })
    let side = tab.displayInSideView
    if tab === (side ? workspace.secondaryTab : workspace.primaryTab) {
      let list = (side ? workspace.secondaryTabs : workspace.primaryTabs).filter { !$0.liveState.pendingDeletion }
      let successor = list.firstIndex(of: tab).flatMap { i in list[(i + 1)...].first ?? list[..<i].last }
      if side {
        workspace.secondaryTab = successor
        if successor == nil && isCurrent { fx.setSplitScreen(open: false) }
      } else {
        workspace.primaryTab = successor
      }
      if isCurrent, !wasShown, let successor { fx.didActivate(successor) }
    }
    for child in tab.childTabs where child.parent === tab { child.parent = nil }
    if tab.parent != nil { tab.parent = nil }
    tab.collapseChildren = false
    tab.displayInSideView = false
    // A favorite is never freed anyway, and its row keeps no mark: unfavorited, it unloads as any page until kept again.
    tab.keepLoaded = false
    // Back at its first page goes nowhere (it would mark the favorite as done and go to the page that opened it).
    tab.liveState.opener = nil
    workspace.selectionRemove(tab)
    workspace.removeFromTabs(tab)
    library.insertFavorite(tab, in: scope, at: index)
    tab.favoriteOrigin = origin
    checkToClosePrivateWorkspace(workspace)
    if wasShown, library.currentWorkspace?.favoriteScope == scope {
      library.activeFavorite = tab
      fx.didActivate(tab)
    }
    Analytics.capture(.favoriteAdded(from: "page"))
    return true
  }

  /// Unfavorites a favorite. A subpage made a favorite goes back under its parent while that is still a page of a workspace with the
  /// same set (wherever it is now, in its main or side list), after the subpage it followed: first if it was the first
  /// (right after its old parent if that has become a subpage since), last if that subpage is gone.
  /// Otherwise the page goes back where it was as a top-level page (its workspace, after the page it followed: a
  /// subpage after the subpage it followed, else where its family was), while that workspace still exists with the same
  /// set; otherwise, and for a favorite that was never a page, it goes to the bottom of `fallback` (default: the current
  /// workspace). Never into a private workspace (`editableFavoriteScope`). It keeps its live page; a favorite on screen
  /// stays on screen when it lands in the current workspace.
  public func unfavorite(_ tab: BrowserTab, otherwise fallback: Workspace? = nil) {
    guard tab.isFavorite, let scope = tab.favoriteScope else { return }
    func eligible(_ ws: Workspace?) -> Workspace? {
      guard let ws, ws.editableFavoriteScope == scope, library.workspaces.contains(ws), ws.archivedTimestamp == nil else { return nil }
      return ws
    }
    let origin = tab.favoriteOrigin
    let parent = origin.flatMap { returningParent(for: $0, in: eligible) }
    // Pinned from External links (an earlier build): it goes back to Junk drawer, where External links' pages went.
    let originWorkspace = eligible(origin.flatMap { library.workspace(withID: LinkRule.target($0.workspaceID)) })
    guard let destination = parent?.workspace ?? originWorkspace ?? eligible(fallback ?? library.currentWorkspace)
            ?? eligible(library.currentWorkspace) else { return }
    // The page it goes after (and after that page's subpages, for a top-level page); else first or the bottom.
    var below: BrowserTab?
    var index = destination.tabs.count
    if let origin, let parent {
      let family = destination.tabs.filter { $0.parent === parent }
      below = family.first { $0.id == origin.previousSiblingID }
      if below == nil, origin.previousSiblingID == nil || origin.parentTabID != parent.id {
        below = ([parent] + family).first { $0.id == origin.parentTabID }
      }
    } else if let origin, destination === originWorkspace {
      below = [origin.previousSiblingID, origin.previousTabID].lazy.compactMap { id in destination.tabs.first { $0.id == id } }.first
      if below == nil && origin.previousTabID == nil { index = 0 }
    }
    let wasActive = library.activeFavorite === tab
    library.removeFavorite(tab)
    Analytics.capture(.favoriteRemoved)
    tab.favoriteOrigin = nil
    // Its home address was the favorite's: a page that wasn't pinned goes back without one.
    if !tab.pinned { tab.pinnedURL = nil }
    if let parent {
      tab.displayInSideView = parent.displayInSideView
      // Back under a side page: nothing is pinned in Side (`PinnedSection.canPin`).
      if tab.displayInSideView, !destination.isAgents { unpinGoingToSide(tab, withSubpages: false) }
      tab.parent = parent
    }
    if parent != nil || below != nil {
      index = CreateTabUseCase.insertionIndex(for: tab, in: destination, belowTab: below)
    }
    destination.insertIntoTabs(tab, at: index)
    // On its lock's side of the hairline, whatever changed there while it was a favorite (`PinnedSection`).
    leaveFolderAcrossHairline(tab)
    FolderLayout.normalize(destination)
    // (With Classic sidebar on and "Keep pinned pages on top": among the pinned pages, as before.)
    if tab.pinned { reorderForPinnedList(tab) }
    let isCurrent = destination === library.currentWorkspace
    if wasActive && isCurrent {
      if let parent, parent.collapseChildren { parent.collapseChildren = false }
      if tab.displayInSideView {
        destination.liveState.focusedOn = .secondary
        setSecondary(tab, in: destination)
        fx.setSplitScreen(open: true)
      } else {
        destination.liveState.focusedOn = .primary
        setPrimary(tab, in: destination)
      }
    } else {
      if !tab.displayInSideView && destination.primaryTab == nil { destination.primaryTab = tab }
      if wasActive, let page = library.currentWorkspace?.activeTab { fx.didActivate(page) }
    }
    if !isCurrent {
      fx.present(toast: .init(title: "Back in \(destination.titleWithIcon())", icon: "star.slash", primary: true, showsUndo: false))
    }
  }

  /// Unpins a favorite to the bottom of `workspace` (one that shows its set), whatever it was before it was a favorite: a drag
  /// out of the tiles puts it where it's dropped next. It keeps its live page; the open favorite stays
  /// on screen when `workspace` is the current one.
  public func unfavorite(_ tab: BrowserTab, into workspace: Workspace) {
    guard canUnfavorite(tab, into: workspace) else { return }
    tab.favoriteOrigin = nil
    unfavorite(tab, otherwise: workspace)
  }

  /// `workspace` can take the favorite as a page: it edits its set (not a private one), the user can edit it (a shared
  /// workspace's member may not), and it's in the library, not archived (what `unfavorite` itself requires of a
  /// destination).
  public func canUnfavorite(_ tab: BrowserTab, into workspace: Workspace) -> Bool {
    guard tab.isFavorite, let scope = tab.favoriteScope else { return false }
    return workspace.editableFavoriteScope == scope && workspace.archivedTimestamp == nil && library.workspaces.contains(workspace)
  }

  /// The page a subpage made a favorite goes back under: its parent, or the parent's parent if the parent has become a subpage
  /// since (one level of subpages; its subpages went there too), while that is a page of a workspace `eligible` accepts
  /// that can have subpages (not shared). Nil once the parent is gone, a favorite, or one of those.
  private func returningParent(for origin: FavoriteOrigin, in eligible: (Workspace?) -> Workspace?) -> BrowserTab? {
    guard let id = origin.parentTabID, let parent = library.tab(withID: id) else { return nil }
    let root = parent.parent ?? parent
    guard eligible(root.workspace) != nil, !root.isFavorite,
          !root.liveState.pendingDeletion else { return nil }
    return root
  }

  /// Shows a favorite in the main pane (the workspace's main page stays where it is, pseudo-active). From a workspace that
  /// doesn't show its set (a notification click, `window.focus()`), it first goes to one that does.
  public func goToFavorite(_ tab: BrowserTab) {
    guard tab.isFavorite, let scope = tab.favoriteScope else { return }
    if library.currentWorkspace?.favoriteScope != scope {
      guard let target = workspace(showing: scope) else { return }
      goToWorkspace(target, userInitiated: false)
    }
    guard let workspace = library.currentWorkspace, workspace.favoriteScope == scope else { return }
    workspace.liveState.focusedOn = .primary
    noteAccessed(tab)
    voluntaryChange = true
    if library.activeFavorite !== tab { library.activeFavorite = tab }
    fx.didActivate(tab)
    Analytics.capture(.favoriteOpened)
  }

  /// A click on a favorite's tile: shows it, where its page is. One that began on the favorite already open here
  /// (`clickGoesHome`, read at the press), after its page left its home address (a link, a sign-in, an app its portal
  /// opened), takes it home too: the address to load, which the caller navigates to.
  public func clickFavorite(_ tab: BrowserTab, goesHome: Bool) -> URL? {
    let home = goesHome && isOpenFavorite(tab) && tab.liveState.hasBrowser
    // Shown as any click shows it (the keyboard to its page), then home.
    goToFavorite(tab)
    return home ? resetToPinnedURL(tab) : nil
  }

  /// Whether a press on `tab`'s tile goes home when it's let go (`clickFavorite`): a single plain click on the favorite
  /// already open here. Read at the press: a double-click's second click lands on a favorite its first click opened, which
  /// only shows it; so does a click with ⌘, ⇧, ⌥ or ⌃ held (`plain` false).
  public func clickGoesHome(_ tab: BrowserTab, clickCount: Int = 1, plain: Bool = true) -> Bool {
    clickCount <= 1 && plain && isOpenFavorite(tab)
  }

  /// `tab` is the favorite open in the current workspace's main pane.
  func isOpenFavorite(_ tab: BrowserTab) -> Bool {
    library.activeFavorite === tab && library.currentWorkspace?.favoriteScope == tab.favoriteScope
  }

  /// A favorite whose page was let go of (Free, its set shown nowhere) is at its home address again: it opens there next
  /// time, as after a relaunch (`SessionStore`). The page it had gone to leaves nothing on its tile: that page's name and
  /// icon go too, so the tile shows its home's until it's open.
  func sendFavoriteHome(_ tab: BrowserTab) {
    guard tab.isFavorite, tab.canGoBackToPinnedURL, let home = tab.pinnedURL else { return }
    tab.url = home
    tab.title = nil
    tab.faviconURL = nil
    tab.liveState.faviconImage = nil
    tab.liveState.faviconAccentColor = nil
  }

  /// Back from the open favorite to the page shown before it (⌘W / ⌘D on a favorite: it stays a favorite and loaded).
  public func leaveFavorite() {
    guard library.activeFavorite != nil else { return }
    library.activeFavorite = nil
    if let page = library.currentWorkspace?.activeTab { fx.didActivate(page) }
  }

  /// A new favorite at `url` in the current workspace's set, opened at once unless `open` is false.
  @discardableResult
  public func addFavorite(url: URL, title: String? = nil, open: Bool = true) -> BrowserTab? {
    guard let scope = library.currentWorkspace?.editableFavoriteScope, favoritePlacesLeft > 0 else { return nil }
    let tab = BrowserTab(url: url, title: title)
    library.insertFavorite(tab, in: scope)
    if open { goToFavorite(tab) }
    return tab
  }

  /// A picker choice: a page of the current workspace that is that app / site / address is made a favorite (with its live page,
  /// out of the list), the shown page first, else the most recently used; otherwise a new favorite.
  @discardableResult
  public func addFavorite(_ choice: FavoriteChoice) -> BrowserTab? {
    guard let workspace = library.currentWorkspace, favoritePlacesLeft > 0 else { return nil }
    let candidates = workspace.tabs.filter { FavoritePicker.page($0.url, isFor: choice) && canMakeFavorite($0) }
    let page = candidates.first { $0 === workspace.primaryTab && library.activeFavorite == nil }
      ?? candidates.max { ($0.lastAccessed ?? .distantPast) < ($1.lastAccessed ?? .distantPast) }
    guard let page else {
      let added = addFavorite(url: choice.url, title: choice.kind == .address ? nil : choice.name)
      if added != nil { Analytics.capture(.favoriteAdded(from: "new")) }
      return added
    }
    makeFavorite(page)
    goToFavorite(page)
    return page
  }

  /// The main pane is about to show one of the workspace's pages: the open favorite closes.
  func endFavoriteForMainPage(in workspace: Workspace) {
    guard library.activeFavorite != nil, workspace === library.currentWorkspace else { return }
    library.activeFavorite = nil
  }
}
