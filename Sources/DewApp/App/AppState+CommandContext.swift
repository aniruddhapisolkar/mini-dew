import AppKit
import DewCore
import UniformTypeIdentifiers

/// `CommandContext` conformance (the command system's protocol): value snapshots of the live model, actions routed to
/// `BrowserActions` / `TabRuntime` / shell state. History comes from the in-memory `HistoryIndex` (O(1) reads).
extension AppState: CommandContext {

  // MARK: Per-page profiles (Settings › Advanced › Experimental)

  func pageProfileChoices(_ tabIDs: [UUID]) -> [PageProfileChoice] {
    let pages = tabIDs.compactMap { library.tab(withID: $0) }
    guard library.perPageProfiles, let first = pages.first, let workspace = first.workspace,
          pages.allSatisfy({ !$0.isFavorite && !$0.isPlaygroundPractice && $0.workspace.map(BrowserLibrary.takesPageProfiles) == true })
    else { return [] }
    let workspaceProfile = workspace.profileID ?? BrowserProfile.personalID
    let inUse = Set(pages.map { library.profileID(of: $0) })
    return library.profiles.map {
      PageProfileChoice(id: $0.id, name: $0.name, isWorkspaces: $0.id == workspaceProfile, isCurrent: inUse == [$0.id])
    }
  }

  func setPageProfile(_ profileID: UUID, tabIDs: [UUID]) {
    actions.setPageProfile(profileID, for: tabIDs.compactMap { library.tab(withID: $0) })
  }

  // MARK: State: workspaces & tabs

  var workspaces: [WorkspaceSummary] { library.workspaces.map(summary(of:)) }

  var numberedWorkspaceIDs: [UUID] { drawnWorkspaces.map(\.id) }

  var archivedWorkspaces: [WorkspaceSummary] {
    library.archivedWorkspaces
      .sorted { ($0.archivedTimestamp ?? .distantPast) > ($1.archivedTimestamp ?? .distantPast) }
      .map(summary(of:))
  }

  var currentWorkspaceID: UUID? { currentWorkspace?.id }

  /// The folders of the visible workspaces, as they show; laid out only for workspaces that have any.
  var folders: [FolderSummary] {
    library.visibleWorkspaces.filter { !$0.folders.isEmpty }.flatMap { ws in
      FolderLayout.entries(of: ws).compactMap { entry in
        entry.folder.map { FolderSummary(id: $0.id, name: $0.displayName, icon: $0.icon, workspaceID: ws.id, pageCount: entry.families.count) }
      }
    }
  }

  /// Lazy Search's "Folders" row: its workspace, the folder open, scrolled into view.
  func openFolder(_ folderID: UUID) {
    guard let ws = library.workspaces.first(where: { $0.folder(withID: folderID) != nil }),
          let folder = ws.folder(withID: folderID) else { return }
    if currentWorkspace !== ws { actions.goToWorkspace(ws, opensNewPage: false) }
    folder.isCollapsed = false
    refreshDisplayedTabs(immediately: true)
    DispatchQueue.main.async { [weak self] in self?.dragController.tabList?.scrollToFolder(folderID, animated: true) }
  }

  /// Tabs of the open workspaces, then of archived ones (the Archived Workspaces modal reads them through
  /// `tabs(inWorkspace:)`; Lazy Search only offers tabs of visible workspaces).
  var tabs: [TabSummary] {
    var total = 0
    for ws in library.workspaces { total += ws.tabs.count }
    for ws in library.archivedWorkspaces { total += ws.tabs.count }
    var out: [TabSummary] = []
    out.reserveCapacity(total)
    for ws in library.workspaces {
      for tab in ws.tabs { out.append(summary(of: tab, includeHistoryEntryID: false)) }
    }
    for ws in library.archivedWorkspaces {
      for tab in ws.tabs { out.append(summary(of: tab, includeHistoryEntryID: false)) }
    }
    return out
  }

  var recentlyClosedTabs: [TabSummary] {
    actions.recentlyClosed.filter { $0.liveState.pendingDeletion && $0.workspace?.tabs.contains($0) != true }.map(summary(of:))
  }

  func tab(_ id: UUID) -> TabSummary? { findTab(id).map(summary(of:)) }

  /// The workspaces the sidebar lists, in its order: what `dew workspaces` numbers and AppleScript's `workspaces` are.
  var sidebarWorkspaces: [WorkspaceSummary] { workspaces }

  /// A workspace's pages in sidebar order, pages being closed left out: what `dew tabs` numbers and AppleScript's `tabs`
  /// of a window or workspace are.
  func pages(inWorkspace workspaceID: UUID) -> [TabSummary] { tabs(inWorkspace: workspaceID).filter { !$0.isPendingDeletion } }

  /// Same result as filtering `tabs` by `workspaceID` (the summary's `workspaceID` is nil while pending deletion),
  /// but only the matching tabs are summarized (command rows call this while the command bar opens).
  /// The workspace's own list (a page is in exactly its workspace's `tabs`), not every page of every workspace filtered.
  func tabs(inWorkspace workspaceID: UUID) -> [TabSummary] {
    guard let workspace = library.workspace(withID: workspaceID) else { return [] }
    return workspace.tabs.filter { !$0.liveState.pendingDeletion }.map(summary(of:))
  }

  func visiblePageIDs(inWorkspace workspaceID: UUID, side: Bool) -> [UUID] {
    guard let workspace = library.workspace(withID: workspaceID) else { return [] }
    let list: [BrowserTab]
    if side {
      list = workspace.secondaryTabs
    } else {
      list = workspace.folders.isEmpty ? workspace.primaryTabs : FolderLayout.shownOrder(of: workspace, keeping: workspace.primaryTab)
    }
    return list.filter { !$0.liveState.pendingDeletion && $0.parent?.collapseChildren != true }.map(\.id)
  }

  func tabFlags(inWorkspace workspaceID: UUID) -> [TabFlags] {
    guard let workspace = library.workspace(withID: workspaceID) else { return [] }
    return workspace.tabs.filter { !$0.liveState.pendingDeletion }.map {
      TabFlags(id: $0.id, isFreshNewPage: $0.isFreshNewPage, isInSideView: $0.displayInSideView, isPinned: $0.pinned)
    }
  }

  var primaryTabID: UUID? { mainPaneTab?.id }
  var secondaryTabID: UUID? { currentWorkspace?.secondaryTab?.id }

  /// The mini-window the person is acting in, which wins over the main window for ⌥O, ⇧⌥O and every mini-window target:
  /// the key window's, the mini-window itself or a window of its own (its sheet, a popover or panel shown from it);
  /// else the one the key being handled came from (`KeyboardFocusResolver.keyEventWindow`). Either way round a
  /// mini-window wins: a key typed at the main window as a mini-window took the keyboard is the mini-window's, and so
  /// is one from a mini-window while the main window is key.
  var miniWindowTabID: UUID? {
    let minis = effects.miniWindows
    if let key = NSApp.keyWindow, let tabID = minis.tabID(owning: key) { return tabID }
    return commandSystem?.resolver.keyEventWindow.flatMap { minis.tabID(owning: $0) }
  }

  var selectedTabIDs: [UUID] {
    get { currentWorkspace?.liveState.selection.map(\.id) ?? [] }
    set {
      guard let ws = currentWorkspace else { return }
      ws.liveState.selection = newValue.compactMap { id in ws.tabs.first { $0.id == id } }
    }
  }

  var hoveredTabID: UUID? { currentWorkspace?.liveState.hoveringTab?.id }

  // MARK: State: focus & chrome

  /// The web area that is actually first responder in the key main window (`.app` when native UI or the window
  /// itself has focus); other windows fall back to the workspace's focused pane.
  var focusedArea: FocusArea {
    if let commandPane { return commandPane }
    if let window, window.isKeyWindow, let responder = window.firstResponder {
      if let area = webArea(containing: responder) { return area }
      // The find bar's field: its page's area, as a page's own field has (⌘W from a side page's bar is done with it).
      if let tabID = FindFieldRegistry.tabID(editingIn: responder) {
        if tabID == displayedPrimaryTab?.id { return .primary }
        if tabID == displayedSecondaryTab?.id { return .secondary }
      }
      // The real engine moves focus into the page asynchronously: right after `setKeyboardFocus` the window is still
      // first responder, so a just-requested web area counts as focused for a moment.
      if responder === window, let pending = pendingKeyboardFocus, pending.until > Date() { return pending.area }
      return .app
    }
    switch currentWorkspace?.liveState.focusedOn ?? .primary {
    case .primary: return .primary
    case .secondary: return .secondary
    case .app: return .app
    }
  }

  var sidePageShown: Bool { rightPanel.isShowingOrOpening && rightPanel.sideViewType == .sideWebView }

  var isEditableFocused: Bool { focusedTab?.liveState.isEditableFocused ?? false }
  /// The typing ring and "Currently typing" icon show for a page field being typed in (`CommandSettings.showsTypingIndicator`).
  var showsTypingIndicator: Bool { commandSystem?.env.settings.settings.showsTypingIndicator ?? true }
  var focusedPageHost: String? { focusedTab?.url?.host() }

  var chrome: ChromeState {
    var chrome = ChromeState(leftPanelShowing: layout.showLeftPanel, leftPanelFloating: layout.leftPanelFloatingEnabled,
                             rightPanelShowing: rightPanel.isShowingOrOpening, sideView: sideViewKind,
                             topBarShowing: pageToolbarVisible, focusMode: focus.focusMode, isSmallWindow: layout.isSmallWindow)
    chrome.splitScreenShowing = rightPanel.isShowingOrOpening && rightPanel.sideViewType == .sideWebView
    return chrome
  }

  /// Opening counts as showing (`RightPanelState.isShowingOrOpening`): a command run right after another's open sees it.
  private var sideViewKind: SideViewKind? {
    guard rightPanel.isShowingOrOpening else { return nil }
    switch rightPanel.sideViewType {
    case .cheatSheet: return .cheatSheet
    case .extensions: return .extensions
    case .downloadManager: return .downloadManager
    case .assistant: return .assistant
    default: return nil
    }
  }

  // MARK: State: data

  func historyEntries() -> [HistoryEntry] { historyIndex.entries }

  func historyVisits() -> [HistoryVisitEntry] { (try? HistoryStore.recentVisits(in: database)) ?? [] }

  func workspaceTopHits(_ workspaceID: UUID) -> [HistoryEntry] { historyIndex.workspaceTopHits(workspaceID) }

  var activeExtensions: [ExtensionSummary] {
    extensions?.activeExtensionSummaries
      ?? engine.extensions.installed.filter(\.isEnabled).map { ExtensionSummary(id: $0.id, name: $0.name, hasPopup: $0.hasPopup) }
  }

  // MARK: Actions: pages

  @discardableResult
  func createTab(url: URL, options: TabOpenOptions) -> UUID? {
    // An address typed in Lazy Search opens here, even one with an "always open in" rule: those are for links from other
    // apps (typed addresses are Lazy Search's to decide).
    let ws = options.workspaceID.flatMap { library.workspace(withID: $0) } ?? currentWorkspace
    let parent = options.parentID.flatMap(findTab)
    guard let tab = actions.createTab(in: ws, url: url, switchToTab: options.switchToTab, displayInSideView: options.inSide,
                                      parent: parent, placement: options.createLast ? .sectionEdge : .nextToOpener) else { return nil }
    if let allowHTTPSUpgrade = options.commandBarPreloadUpgrade {
      runtime.bindCommandBarSubmission(tabID: tab.id, url: url, allowHTTPSUpgrade: allowHTTPSUpgrade)
    }
    if options.switchToTab, ws === currentWorkspace { refreshDisplayedTabs(immediately: true) }
    return tab.id
  }

  func navigate(tabID: UUID, to url: URL) {
    navigate(tabID: tabID, to: url, commandBarPreloadUpgrade: nil)
  }

  func navigate(tabID: UUID, to url: URL, commandBarPreloadUpgrade: Bool?) {
    guard let tab = findTab(tabID) else { return }
    let hadBrowser = runtime.browser(for: tab) != nil
    if !hadBrowser, let allowHTTPSUpgrade = commandBarPreloadUpgrade {
      runtime.bindCommandBarSubmission(tabID: tab.id, url: url, allowHTTPSUpgrade: allowHTTPSUpgrade)
    }
    let isDisplayed = displayedPrimaryTab === tab || displayedSecondaryTab === tab
    runtime.navigate(tab, to: url, startsHidden: isDisplayed ? false : nil)
    if !hadBrowser, displayedPrimaryTab === tab, runtime.browser(for: tab) != nil,
       !requiresSignIn, onboarding == nil, presentationHold == nil {
      attachPrimaryBrowserImmediately?(tab)
      runtime.activate(tab)
    }
  }

  @discardableResult
  func newPage(inSide: Bool) -> UUID? {
    let id = actions.newPage(inSide: inSide, openCommandBar: false)?.id
    // From a page (⌘T): the page left behind hides its engine view (~17 ms with 1,131 open pages) after the window's
    // commit of the New Page and the command bar, so that frame goes out first. (Callers that switch workspaces have
    // synced already, on the workspace change.)
    refreshDisplayedTabs(immediately: true, engineAfterCommit: true)
    return id
  }

  func goToTab(_ tabID: UUID) {
    guard let tab = findTab(tabID) else { return }
    if let ws = tab.workspace, ws.archivedTimestamp != nil {
      // A page of an archived workspace: open a copy here rather than jumping into the archive (not across the private
      // browsing boundary, `BrowserActions.canMove`).
      if let url = tab.url, let here = currentWorkspace, actions.canMove(tab, to: here) {
        actions.createTab(in: here, url: url, switchToTab: true, placement: .sectionEdge)
      }
      return
    }
    actions.goToTab(tab)
  }

  func duplicateTab(_ tabID: UUID, inSide: Bool, switchToTab: Bool) {
    guard let tab = findTab(tabID) else { return }
    // A favorite is in no workspace: its copy is a page in the one in front, so Duplicate still makes one.
    if tab.isFavorite {
      actions.duplicateTab(tab, in: currentWorkspace, switchToTab: switchToTab, openInSide: inSide)
    } else {
      actions.duplicateTab(tab, belowTab: inSide == tab.displayInSideView ? tab : nil, switchToTab: switchToTab, openInSide: inSide)
    }
  }

  func duplicateTabHere(_ tabID: UUID, inSide: Bool) {
    guard let tab = findTab(tabID) else { return }
    actions.duplicateTab(tab, in: currentWorkspace, switchToTab: true, openInSide: inSide)
  }

  func toggleTabInSideView(_ tabID: UUID, stackUndo: Bool) {
    guard let tab = findTab(tabID) else { return }
    actions.toggleTabInSideView(tab, roundTrip: true, stackUndo: stackUndo)
  }

  func askBeforeClosing(_ tabIDs: [UUID], go: @escaping @MainActor () -> Void) {
    actions.askBeforeLeaving(tabIDs.compactMap(findTab).flatMap(actions.pagesClosing(with:)), .close, go: go)
  }

  func askBeforeClosingWorkspace(_ workspaceID: UUID, go: @escaping @MainActor () -> Void) {
    actions.askBeforeLeaving(library.workspace(withID: workspaceID)?.tabs ?? [], .close, go: go)
  }

  func askBeforeMoving(_ tabIDs: [UUID], toWorkspace workspaceID: UUID, go: @escaping @MainActor () -> Void) {
    guard let ws = library.workspace(withID: workspaceID) else { go(); return }
    actions.askBeforeMoving(tabIDs.compactMap(findTab), to: ws, go: go)
  }

  func closeTab(_ tabID: UUID, source: ActionOrigin, stackUndo: Bool, userInitiated: Bool, canUndo: Bool) {
    guard let tab = findTab(tabID) else { return }
    // Mark as done on a favorite leaves it (back to the workspace's page); it stays pinned and loaded.
    if tab.isFavorite {
      if activeFavorite === tab { actions.leaveFavorite() }
      return
    }
    // Done by the person in a link's mini-window over another app's window (D, ⌘W, its ✓): as its close light, back to
    // that app, as the window closes (`MiniWindowRegistry.closingByPerson`). Not a command or script's.
    let miniWindows = effects.miniWindows
    if userInitiated, source != .commandLine { miniWindows.closingByPerson = tab.id }
    actions.removeTab(tab, userInitiated: userInitiated, canUndo: canUndo, stackUndo: stackUndo)
    miniWindows.closingByPerson = nil
    // A Done command run by its key that took a page: one signal per gesture (the first page of a selection).
    if source == .keyboardShortcut, userInitiated, !stackUndo, tab.liveState.pendingDeletion { actions.hints.signal(.doneByKey) }
  }

  func reopenClosedTab(_ tabID: UUID) -> Bool {
    guard let tab = actions.recentlyClosed.first(where: { $0.id == tabID }) else { return false }
    return actions.restoreClosedPage(tab)
  }

  func discardNewPage(_ tabID: UUID) {
    guard let tab = findTab(tabID) else { return }
    actions.discardNewPage(tab)
  }

  func dropNewPageAfterSidePick(_ tabID: UUID, sideBefore: UUID?) {
    guard let tab = findTab(tabID) else { return }
    actions.dropNewPageAfterSidePick(tab, sideBefore: sideBefore)
  }

  // MARK: Favorites

  var editsFavorites: Bool { actions.editsFavorites(in: currentWorkspace) }
  var favoritePlacesLeft: Int { actions.favoritePlacesLeft }
  var favoriteURLs: [URL] { library.favorites(for: currentWorkspace).compactMap(\.url) }
  var favoriteIDs: [UUID] { library.favorites(for: currentWorkspace).map(\.id) }
  func goToFavorite(_ tabID: UUID) { library.allFavorites.first { $0.id == tabID }.map(actions.goToFavorite) }
  func favoriteRowsRaised(from: Int, to: Int) { revealFavoriteRows(upTo: to) }
  func isFavorite(_ tabID: UUID) -> Bool { library.allFavorites.contains { $0.id == tabID } }
  func previewsAlreadyOpenPage(_ tabID: UUID) -> Bool { findTab(tabID).map(effects.miniWindows.showsAlreadyOpenPage) ?? false }
  func canMakeFavorite(_ tabID: UUID) -> Bool { findTab(tabID).map(actions.canMakeFavorite) ?? false }
  func makeFavorite(_ tabID: UUID) {
    guard let tab = findTab(tabID) else { return }
    actions.makeFavorite(tab)
  }
  func unfavorite(_ tabID: UUID) {
    guard let tab = findTab(tabID) else { return }
    actions.unfavorite(tab)
  }
  func addFavorite(_ choice: FavoriteChoice) { actions.addFavorite(choice) }
  var favoritePickerHistory: [HistoryEntry] { historyIndex.entries }

  func customizeButtons() {
    commandSystem?.env.modals.dismiss()
    withAppAnimation(.fastSnap) { buttonEditing.isEditing = true }
  }

  var buttonLayout: ButtonLayout { preferences.buttonLayout }

  func renameTab(_ tabID: UUID, title: String) {
    guard let tab = findTab(tabID) else { return }
    actions.renameTab(tab, as: title)
  }

  func setTabPinned(_ tabIDs: [UUID], pinned: Bool) {
    let tabs = tabIDs.compactMap(findTab)
    if tabs.count == 1, let tab = tabs.first {
      if tab.pinned != pinned { actions.togglePin(tab) }
    } else {
      actions.pinTabs(tabs, pinned: pinned)
    }
  }

  func setKeepLoaded(_ tabID: UUID, _ on: Bool) {
    guard let tab = findTab(tabID) else { return }
    actions.setKeepLoaded(on, for: tab)
  }

  func editPinnedURL(_ tabID: UUID, urlString: String) {
    guard let tab = findTab(tabID), let url = URL(string: urlString) else { return }
    tab.pinnedURL = url
  }

  /// A click on a favorite's tile (`BrowserActions.clickFavorite`): shows it, or takes the open one home when its press
  /// was a single plain click on it (`goesHome`, `pressGoesHome(_:on:)` at the press).
  func clickFavorite(_ tab: BrowserTab, goesHome: Bool) {
    if let home = actions.clickFavorite(tab, goesHome: goesHome) { runtime.navigate(tab, to: home) }
  }

  /// Whether this press on `tab`'s tile goes home when it's let go (`BrowserActions.clickGoesHome`).
  func pressGoesHome(_ event: NSEvent, on tab: BrowserTab) -> Bool {
    actions.clickGoesHome(tab, clickCount: event.clickCount,
                          plain: event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty)
  }

  func goBackToPinnedURL(_ tabIDs: [UUID]) {
    for tab in tabIDs.compactMap(findTab) {
      if let url = actions.resetToPinnedURL(tab) { runtime.navigate(tab, to: url) }
    }
  }

  func moveTab(_ tabID: UUID, toWorkspace workspaceID: UUID, stackUndo: Bool) {
    guard let tab = findTab(tabID), let ws = library.workspace(withID: workspaceID) else { return }
    actions.moveTab(tab, to: ws, stackUndo: stackUndo)
  }

  func movePages(_ tabIDs: [UUID], up: Bool) { actions.movePages(tabIDs.compactMap(findTab), up: up) }
  func sendPagesAcross(_ tabIDs: [UUID], toSide: Bool) {
    actions.sendPagesAcross(tabIDs.compactMap(findTab), toSide: toSide)
  }
  func makeSubtab(_ tabID: UUID) { findTab(tabID).map { actions.makeSubtab($0) } }

  var canMakeNewFolder: Bool { currentWorkspace.map(actions.canMakeNewFolder(in:)) ?? false }
  func newFolder() {
    // Folders in Junk drawer too (Organize makes them there).
    guard let ws = currentWorkspace else { return }
    switch actions.newFolder(in: ws) {
    case .folder(let folder)?:
      sidebar.renamingFolderItemID = folder.id
      actions.hints.signal(.folderMade)
    case .divider(let divider)?: sidebar.renamingFolderItemID = divider.id
    case nil: break
    }
  }
  func removeSubtab(_ tabID: UUID) { findTab(tabID).map { actions.removeSubtab($0) } }
  func goToNextTab(primary: Bool) { actions.goToNextTab(primary: primary) }
  func goToPreviousTab(primary: Bool) { actions.goToPreviousTab(primary: primary) }
  func goToPreviousLastAccessedTab(from tabID: UUID) { findTab(tabID).map { actions.goToPreviousLastAccessedTab(from: $0) } }
  func goToNextLastAccessedTab(from tabID: UUID) { findTab(tabID).map { actions.goToNextLastAccessedTab(from: $0) } }

  func freeTabs(inWorkspaces workspaceIDs: [UUID]) {
    for ws in workspaceIDs.compactMap({ library.workspace(withID: $0) }) {
      for tab in ws.tabs where tab.liveState.miniWindowID == nil && !runtime.visibleTabIDs.contains(tab.id) {
        effects.unload(tab)
      }
    }
  }

  // MARK: Actions: web content

  func reload(_ tabID: UUID, ignoringCache: Bool) { reload(tabID, ignoringCache: ignoringCache, byPerson: true) }
  /// `byPerson` false: an agent's or a script's reload (`dew reload`, AppleScript), which the third-party cookie nudge
  /// doesn't count as the person's.
  func reload(_ tabID: UUID, ignoringCache: Bool, byPerson: Bool) {
    findTab(tabID).map { runtime.reload($0, ignoringCache: ignoringCache, byPerson: byPerson) }
  }
  func goBack(_ tabID: UUID) { findTab(tabID).map { runtime.goBack($0) } }
  func goForward(_ tabID: UUID) { findTab(tabID).map { runtime.goForward($0) } }

  func startFind(_ tabID: UUID) {
    guard let tab = findTab(tabID) else { return }
    if tab.liveState.findQuery.isEmpty, let s = NSPasteboard(name: .find).string(forType: .string) { tab.liveState.findQuery = s }
    FindBar.setShown(true, for: tab.liveState)
    tab.liveState.findFocusRequests += 1
  }

  private func zoomBrowser(_ id: UUID) -> (any BrowserHandle)? {
    if id == popupModalTabID { return shownPeek }
    return runtime.browser(forTabID: id)
  }

  func canFitPageWidth(_ tabID: UUID) -> Bool { zoomBrowser(tabID)?.canFitPageWidth == true }
  func fitPageWidth(_ tabID: UUID) { zoomBrowser(tabID)?.fitPageWidth() }

  func zoom(_ tabID: UUID, _ action: ZoomAction) {
    guard let browser = zoomBrowser(tabID) else { return }
    if action == .reset, browser.cancelPageWidthFit() { return }
    // A Peek has only its temporary fit to undo: its zoom level is its site's, shared with that site's tabs.
    if tabID == popupModalTabID { return }
    // Page zoom ±10 % within 50–300 % (Chromium level = log(factor) / log(1.2)); "text zoom" has no Chromium
    // equivalent and maps to page zoom.
    let factor = pow(1.2, browser.state.zoomLevel)
    let newFactor: Double
    switch action {
    case .zoomIn, .textIn: newFactor = min(3, factor + 0.1)
    case .zoomOut, .textOut: newFactor = max(0.5, factor - 0.1)
    case .reset: newFactor = 1
    }
    // The site's level is the person's now: Dew no longer takes back one it set from settings there (dropped first, so
    // the zoom this reports can't be taken for Dew's).
    runtime.siteZoomsFromSettings.drop(host: browser.state.url?.host() ?? (findTab(tabID) ?? runtime.anyTab(withID: tabID))?.url?.host(),
                                       profile: browser.profile)
    browser.setZoomLevel(log(newFactor) / log(1.2))
    // ⌘+ / ⌘− on this Mac: suggestions may offer it for the person's other Macs (c2).
    if action != .reset, let tab = findTab(tabID) ?? runtime.anyTab(withID: tabID),
       let signal = SuggestionSignal.zoomed(url: tab.url) { services.record(signal, page: tab) }
  }

  func setAudioMuted(_ tabID: UUID, muted: Bool) { findTab(tabID).flatMap { runtime.browser(for: $0) }?.setAudioMuted(muted) }
  // A page with no workspace while it has a browser (a popup adopted before it's placed) is only the runtime's.
  func togglePictureInPicture(_ tabID: UUID) { (findTab(tabID) ?? runtime.anyTab(withID: tabID)).map(togglePictureInPicture(of:)) }
  // A Peek's or sign-in popup's page has no tab: its popup id (`popupModalID`) finds it.
  func showDevTools(_ tabID: UUID) { (findTab(tabID).flatMap { runtime.browser(for: $0) } ?? popupModalBrowser(id: tabID))?.toggleDevTools() }
  func showDevToolsConsole(_ tabID: UUID) {
    (findTab(tabID).flatMap { runtime.browser(for: $0) } ?? popupModalBrowser(id: tabID))?.showDevToolsConsole()
  }
  func startAgentPick(_ tabID: UUID) {
    guard let tab = findTab(tabID) else { return }
    AppExtras.appChat?.startPick(tab, hiding: false, in: self)
  }
  func printPage(_ tabID: UUID) { printTarget(tabID)?.printPage() }
  /// What File › Print prints: a Peek or a pop-up up over the page in the key window is what's in front (its own keys
  /// have no ⌘P, so it's the menu's), else the page.
  func printTarget(_ tabID: UUID) -> (any BrowserHandle)? {
    if popupModalTabID != nil, let popup = cards.focusedPopup { return popup.handle }
    return findTab(tabID).flatMap { runtime.browser(for: $0) }
  }

  func runPageFocusScript(_ tabID: UUID, script: String, mainFrameOnly: Bool) {
    guard let browser = findTab(tabID).flatMap({ runtime.browser(for: $0) }) ?? popupModalBrowser(id: tabID) else { return }
    // Never in what's under an error card or a certificate warning (another site's page, on WebKit).
    guard runtime.errorCard(shownBy: browser) == nil else { return }
    browser.runFocusScript(script, mainFrameOnly: mainFrameOnly)
  }

  // MARK: Actions: workspaces

  @discardableResult
  func createWorkspace(title: String, icon: String, isPrivate: Bool, switchTo: Bool) -> UUID? {
    let ws = actions.createWorkspace(title: title, icon: icon, isPrivate: isPrivate, goTo: switchTo, editTitle: title.isEmpty)
    return ws.id
  }

  @discardableResult
  func openQuick() -> UUID? {
    let id = actions.openQuick()?.id
    // As ⌘T's: the New Page and the command bar's frame go out first, the page left behind after it.
    refreshDisplayedTabs(immediately: true, engineAfterCommit: true)
    return id
  }

  func leaveEmptyQuick() {
    guard let quick = currentWorkspace, quick.isQuick else { return }
    actions.leaveEmptiedQuick(quick)
  }

  @discardableResult
  func createPrivateWorkspace() -> UUID? { actions.createPrivateWorkspace().id }

  func startEditingWorkspace(_ workspaceID: UUID, attribute: WorkspaceEditAttribute) {
    guard let ws = library.workspace(withID: workspaceID) else { return }
    if ws !== currentWorkspace { actions.goToWorkspace(ws, userInitiated: false) }
    if !layout.showLeftPanel { withAppAnimation(.fastSnap) { layout.showLeftPanel = true } }
    ws.liveState.editingAttribute = WorkspaceLiveState.EditingAttribute(rawValue: attribute.rawValue)
  }

  func goToWorkspace(_ workspaceID: UUID) { library.workspace(withID: workspaceID).map { actions.goToWorkspace($0) } }
  func goToWorkspace(_ workspaceID: UUID, opensNewPage: Bool) {
    library.workspace(withID: workspaceID).map { actions.goToWorkspace($0, opensNewPage: opensNewPage) }
  }

  /// A workspace picked by hand (its tile in the sidebar, the bottom bar or the workspace row): Quick opens as Q does, a
  /// New Page with Lazy Search over it, as its keyboard shortcut does; any other workspace is gone to.
  func pickWorkspace(_ workspace: Workspace) {
    if workspace.isQuick, let env = commandSystem?.env {
      env.run(.goToQuick)
    } else {
      actions.goToWorkspace(workspace)
    }
  }
  func goToNextWorkspace() { actions.goToNextWorkspace() }
  func goToNextWorkspace(opensNewPage: Bool) { actions.goToNextWorkspace(opensNewPage: opensNewPage) }
  func goToPreviousWorkspace() { actions.goToPreviousWorkspace() }
  func goToPreviousWorkspace(opensNewPage: Bool) { actions.goToPreviousWorkspace(opensNewPage: opensNewPage) }
  func goToLastAccessedWorkspace() { actions.goToLastAccessedWorkspace() }
  func moveWorkspaceUp(_ workspaceID: UUID) { library.workspace(withID: workspaceID).map { actions.moveWorkspaceUp($0) } }
  func moveWorkspaceDown(_ workspaceID: UUID) { library.workspace(withID: workspaceID).map { actions.moveWorkspaceDown($0) } }
  func archiveWorkspace(_ workspaceID: UUID) { library.workspace(withID: workspaceID).map { actions.archiveWorkspace($0) } }

  func unarchiveWorkspace(_ workspaceID: UUID) {
    guard let ws = library.archivedWorkspaces.first(where: { $0.id == workspaceID }) else { return }
    actions.unarchiveWorkspace(ws)
  }

  func deleteWorkspace(_ workspaceID: UUID, undoable: Bool) {
    guard let ws = library.workspace(withID: workspaceID) ?? library.archivedWorkspaces.first(where: { $0.id == workspaceID }) else { return }
    actions.deleteWorkspace(ws, undoable: undoable)
  }

  func clearWorkspace(_ workspaceID: UUID) { library.workspace(withID: workspaceID).map { actions.clearWorkspace($0) } }
  func clearablePageCount(inWorkspace workspaceID: UUID) -> Int {
    library.workspace(withID: workspaceID).map { PinnedSection.clearTargets(in: $0).count } ?? 0
  }

  // MARK: Actions: chrome

  func setLeftPanel(showing: Bool, floating: Bool) {
    withAppAnimation(.fastSnap) {
      layout.leftPanelFloatingEnabled = floating
      layout.showLeftPanel = showing
    }
    updateMouseShield()
  }

  /// ⌘→. Not in an animated transaction (`withAppAnimation`): the root's own animation for the panel's width
  /// (`.fastSnap`) moves the cards, as it does the open's width step. In one, on macOS 26, the root's waiting update
  /// ran inside the change, before the new width was stored: the root missed it and the window stayed open.
  func toggleSplitScreen() {
    if !rightPanel.isShowingOrOpening, currentWorkspace?.secondaryTab != nil { rightPanel.sideViewType = .sideWebView }
    rightPanel.toggleShowing()
    refreshDisplayedTabs()
  }

  /// The plus/minus button always targets a side page. The panel shortcut can still restore any panel.
  func toggleSidePage() {
    if rightPanel.isShowingOrOpening && rightPanel.sideViewType == .home {
      rightPanel.showing = false
    } else {
      rightPanel.toggleSideView(.sideWebView)
    }
    refreshDisplayedTabs()
  }

  func toggleSideView(_ kind: SideViewKind) {
    let type: SideViewType
    switch kind {
    case .cheatSheet: type = .cheatSheet
    case .extensions: type = .extensions
    case .downloadManager: type = .downloadManager
    case .assistant: type = .assistant
    }
    // Not in an animated transaction, as ⌘→ (`toggleSplitScreen`): the root's width animation moves the cards, and a new
    // side view comes in at once. In one, on macOS 26, the cheat sheet's own key (C) left the window open about 1 close in
    // 2 at a half-second rhythm.
    rightPanel.toggleSideView(type)
    refreshDisplayedTabs()
    // The cheat sheet came up (the same command hides it again: that isn't opening it).
    if kind == .cheatSheet, rightPanel.isShowingOrOpening, rightPanel.sideViewType == .cheatSheet { actions.hints.signal(.cheatSheetOpened) }
  }

  /// A side view's ✕ (Downloads, Extensions, Ask Dew): the panel closes and opens next on the side home
  /// (`RightPanelState.closeToHome`), as `toggleSideView` closes it (not in an animated transaction).
  func closeSideViewToHome() {
    rightPanel.closeToHome()
    refreshDisplayedTabs()
  }

  func setFocusMode(_ on: Bool, curve: Animation) {
    withFocusModeToggle(curve) { _ = focus.setFocusMode(on) }
  }

  func setTopBarShowing(_ showing: Bool) { withAppAnimation(.fastSnap) { layout.showTopBar = showing } }

  @discardableResult
  func setKeyboardFocus(_ area: FocusArea) -> Bool {
    guard let ws = currentWorkspace else { return false }
    switch area {
    case .primary:
      if let tab = mainPaneTab, focusGame(of: tab, area: .primary, in: ws) { return true }
      guard let tab = mainPaneTab, let browser = runtime.browser(for: tab) else { return false }
      ws.liveState.focusedOn = .primary
      runtime.activate(tab)
      pendingKeyboardFocus = (.primary, Date().addingTimeInterval(0.5))
      if !runtime.defersFocus(of: tab, explicit: true, in: window) { browser.focusContent() }
    case .secondary:
      if let tab = ws.secondaryTab, splitScreenShowsSideTab, focusGame(of: tab, area: .secondary, in: ws) { return true }
      guard let tab = ws.secondaryTab, splitScreenShowsSideTab, let browser = runtime.browser(for: tab) else { return false }
      ws.liveState.focusedOn = .secondary
      runtime.activate(tab)
      pendingKeyboardFocus = (.secondary, Date().addingTimeInterval(0.5))
      if !runtime.defersFocus(of: tab, explicit: true, in: window) { browser.focusContent() }
    case .app:
      pendingKeyboardFocus = nil
      ws.liveState.focusedOn = .app
      window?.makeFirstResponder(nil)
    }
    return true
  }

  /// "Catch the Raccoon!" (the "No internet!" card, in either pane or a mini-window, or the game page's offer in the
  /// side pane): the game's page (`DewPage.catchTheRaccoon`) in Main, with the keyboard. The one this workspace has,
  /// brought to Main if it sits in the split screen, else a new one. The page the button was on stays where it is, except
  /// in a mini-window: that page goes back to the main window first (`returnFromMiniWindow`, as its way back does) and
  /// the game opens over it there, so the game ending (`raccoonGameIsOver`) lands on it in Main as anywhere else. The
  /// window it goes back to is the one showing its workspace, or for a favorite (in no workspace) the active one, as
  /// `returnFromMiniWindow` picks it.
  func playCatchTheRaccoon(offeredBy origin: BrowserTab? = nil) {
    if let origin, origin.liveState.miniWindowID != nil {
      effects.returnFromMiniWindow(origin)
      guard origin.liveState.miniWindowID == nil else { return }
      let target = origin.workspace.flatMap(services.windows.window(showing:)) ?? activeApp
      return target.playCatchTheRaccoon(offeredBy: origin)
    }
    guard let ws = currentWorkspace else { return }
    var game = ws.tabs.first(where: { $0.dewPage == .catchTheRaccoon })
    if let open = game {
      if open.displayInSideView { actions.toggleTabInSideView(open) } else { actions.goToTab(open) }
    } else {
      game = actions.createTab(in: ws, url: DewPage.catchTheRaccoon.url, switchToTab: true)
    }
    // The page that offered it (never the game's own): the game closes when that page loads again (`raccoonGameIsOver`).
    if let origin, origin.dewPage == nil {
      game?.liveState.raccoonOfferedBy = origin.id
      runtime.errorRetry.refresh(origin.id)   // it counts as shown while its game is: its card's retries go on
    }
    ws.liveState.focusedOn = .primary
    refreshDisplayedTabs(immediately: true)
    // A game already drawn takes the keyboard now; a new one takes it when its page is in (`RaccoonGameWebView`).
    setKeyboardFocus(.primary)
  }

  /// The page that offered Catch the Raccoon loaded again (the internet is back): that page is shown, and the game's page
  /// closes (its view going gives every row back). A game opened by its address has no such page and stays. So does a
  /// game's page with pages under it (they would go with it, and nothing brings them back) or a pinned one.
  func raccoonGameIsOver(_ game: BrowserTab) {
    guard let id = game.liveState.raccoonOfferedBy, let page = library.tab(withID: id) else { return }
    game.liveState.raccoonOfferedBy = nil
    actions.goToTab(page)
    if !game.pinned, !game.childTabs.contains(where: { !$0.liveState.pendingDeletion }) {
      actions.removeTab(game, userInitiated: false, canUndo: false)
    }
    refreshDisplayedTabs(immediately: true)
  }

  /// Catch the Raccoon says which of the pages its tabs are named after a raccoon is out at the sidebar for (`raid`) and
  /// which it has (`taken`): the rows show what is taken (`raccoonsHave`), and the window's raccoon layer shows the trip
  /// between the game and the rows (`RaccoonLayerView`).
  func raccoons(raid: Int, taken: Int, of pages: [UUID]) {
    raccoonsHave(taken, of: pages)
    let raided = RaccoonGame.raidFlags(raid, count: pages.count), have = RaccoonGame.takenFlags(taken, count: pages.count)
    var indexes: [UUID: Int] = [:], out: Set<UUID> = [], fromEdge: Set<UUID> = [], fromTop: Set<UUID> = [], gone: Set<UUID> = []
    for (index, id) in pages.enumerated() where index < have.count {
      indexes[id] = index
      if raided.out[index] { out.insert(id) }
      if raided.fromEdge[index] { fromEdge.insert(id) }
      if raided.fromTop[index] { fromTop.insert(id) }
      if have[index] { gone.insert(id) }
    }
    ensureOverlayLayer?(.raccoon)
    raccoonLayer?.update(raid: out, fromEdge: fromEdge, fromTop: fromTop, taken: gone, indexes: indexes)
  }

  /// Catch the Raccoon's page is in, with the sidebar's rows as its tabs: the window goes dark around the game, the light
  /// works over the sidebar too, and its raccoons may come out for the rows (`RaccoonLayerView.begin`).
  func raccoonGameBegan(_ game: BrowserTab, pages: [UUID], sprites: RaccoonSprites?) {
    guard let web = RaccoonGameWebView.game(for: game.id) else { return }
    ensureOverlayLayer?(.raccoon)
    raccoonLayer?.begin(game: web, pages: pages, sprites: sprites)
  }

  /// Catch the Raccoon says which of the pages its tabs are named after a raccoon has now (`RaccoonGame.takenFlags`): those
  /// pages' sidebar rows show it (`TabLiveState.takenByRaccoon`). A look only: no page is closed, moved or renamed.
  func raccoonsHave(_ mask: Int, of pages: [UUID]) {
    let flags = RaccoonGame.takenFlags(mask, count: pages.count)
    for (index, id) in pages.enumerated() {
      guard let page = library.tab(withID: id) else { continue }
      let taken = index < flags.count && flags[index]
      if page.liveState.takenByRaccoon != taken { page.liveState.takenByRaccoon = taken }
    }
  }

  /// Catch the Raccoon on page `tab` took the keyboard (its launch, or a click on it): that page's pane is the focused
  /// one, as a page's own focus change does (`TabRuntime.focusChanged`), so a modal closing gives the keyboard back to it.
  func gameTookKeyboard(_ tab: BrowserTab) {
    guard let ws = currentWorkspace else { return }
    if tab.id == displayedSecondaryTab?.id { ws.liveState.focusedOn = .secondary }
    else if tab.id == displayedPrimaryTab?.id { ws.liveState.focusedOn = .primary }
  }

  /// The page is Catch the Raccoon's: the keyboard goes to the game (the page has no engine view).
  private func focusGame(of tab: BrowserTab, area: FocusArea, in ws: Workspace) -> Bool {
    guard let game = RaccoonGameWebView.game(for: tab.id), let window, game.window === window else { return false }
    ws.liveState.focusedOn = area == .secondary ? .secondary : .primary
    runtime.activate(tab)
    pendingKeyboardFocus = nil
    window.makeFirstResponder(game)
    return true
  }

  /// ⌃⌘F acts on the key window, as in macOS: for a sheet or a child window, the window it belongs to. A mini-window
  /// goes in or out of its own full screen; a page's video window ends its full screen (the page goes back to its
  /// pane); a browser window (any of them, not only this one) toggles its own; another window toggles its own when it
  /// can go full screen (Preferences can't: nothing happens). With no key window, this browser window.
  func toggleFullScreen() {
    guard var key = NSApp.keyWindow else {
      window?.toggleFullScreen(nil)
      return
    }
    while let up = key.sheetParent ?? key.parent { key = up }
    if effects.miniWindows.tabID(for: key) != nil {
      key.toggleFullScreen(nil)
    } else if let video = services.windows?.open.flatMap(\.htmlFullscreenWindows).first(where: { $0.window === key }) {
      video.end()
    } else if let tab = runtime.tab(inOwnFullscreenWindow: key) {
      runtime.browser(for: tab)?.exitFullscreen()  // the engine's own video window (WebKit's)
    } else if services.windows?.open.contains(where: { $0.window === key }) == true || Self.canGoFullScreen(key) {
      key.toggleFullScreen(nil)
    }
  }

  /// A window macOS lets go full screen: one asking for it, or a resizable one that doesn't opt out.
  private static func canGoFullScreen(_ window: NSWindow) -> Bool {
    let behavior = window.collectionBehavior
    if behavior.contains(.fullScreenPrimary) { return true }
    if behavior.contains(.fullScreenNone) || behavior.contains(.fullScreenAuxiliary) { return false }
    return window.styleMask.contains(.resizable)
  }

  func openNewWindow() { services.windows.openNewWindow() }
  func openNewPrivateWindow() { services.windows.openNewWindow(private: true) }

  /// Close Window (⇧⌘W, File › Close Window) closes the window in front, where it otherwise went to the browser window
  /// behind (with only one browser window, Dew quit). A mini-window closes as its close light does (quietly, its page
  /// kept in its workspace). Another window of Dew's that isn't a browser window (DevTools, a page's full-screen video)
  /// gets the close request ⇧⌘W sends it there (`KeyEventPipeline`, `.other` windows: `performClose`). A browser window,
  /// or a sheet or child window of one, closes that browser window (the last one: everything, and the app quits).
  func closeWindow() {
    if var key = NSApp.keyWindow {
      while let up = key.sheetParent ?? key.parent { key = up }
      if let mini = effects.miniWindows.controller(for: key) {
        // Through its controller, never a library lookup that could miss and close the browser window behind instead.
        if let tab = mini.tab { effects.closeMiniWindow(tab) } else { key.close() }
        return
      }
      if !(key is MainWindow) {
        key.performClose(nil)
        return
      }
    }
    services.windows.close(self)
  }

  var hasOtherBrowserWindow: Bool { services.windows.open.contains { $0 !== self && !$0.isClosed } }
  var isPrivateWindowOnItsWorkspace: Bool {
    guard let id = privateWindowWorkspaceID, let workspace = currentWorkspace else { return false }
    return workspace.id == id && workspace.isPrivate
  }
  func setPoppedOut(_ tabID: UUID, _ poppedOut: Bool) {
    guard let tab = findTab(tabID) else { return }
    if poppedOut { effects.openMiniWindows(for: [tab]) } else { effects.returnFromMiniWindow(tab) }
  }

  func closeMiniWindow(_ tabID: UUID) {
    guard let tab = findTab(tabID) else { return }
    effects.closeMiniWindow(tab)
  }

  func showMiniWindowWorkspaceList(_ tabID: UUID) { effects.miniWindows.toggleWorkspaceList(tabID: tabID) }

  /// From ⌥⌘N's bar: Dew asks to become active while the bar still has the keyboard (`requestActivation`), the
  /// mini-window opens on the bar's display and takes the keyboard from the bar, then the bar goes. Not the bar first:
  /// the main window had the keyboard in between, and a key typed right as the page opened went there (a D marked the
  /// main window's page as done).
  func openInMiniWindow(_ url: URL) {
    MiniWindowRegistry.requestActivation(on: services.quickSearchScreen?())
    effects.openLinkFromOtherApp(url, screen: services.quickSearchScreen?())
    services.hideQuickSearch?()
  }

  func showQuickSearch() { services.showQuickSearch?() }

  func openInMiniWindow(tabID: UUID) {
    guard let tab = findTab(tabID) else { return }
    MiniWindowRegistry.requestActivation(on: services.quickSearchScreen?())
    effects.openInMiniWindow(tab, screen: services.quickSearchScreen?())
    services.hideQuickSearch?()
  }

  func showToastSoon(_ toast: ToastRequest) {
    DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.showToast(toast) } }
  }

  func showToast(_ toast: ToastRequest) {
    let role: Toast.IconColorRole
    switch toast.sentiment {
    case .negative: role = .failure
    case .positive: role = .success
    case .default: role = toast.primary ? .accent : .accentAlt
    }
    // `importance` never makes a toast sticky (only an explicit `sticky:` argument would, and requests carry none),
    // and every toast can be dismissed, so the ✕ shows whenever there is no main action. `showDismiss` would only swap
    // in a caller's dismissable main action, which requests don't have. (Mapping critical → sticky and showDismiss → ✕ left e.g. the focus-mode toasts without
    // a ✕ and never auto-dismissed.)
    // The request's key (the shortcut nudge's "Hit ⌥ N", "Shortcuts disabled"'s "Hold fn") was dropped here, so the
    // nudge said "try the Dew way" without naming the key.
    let reveal = toast.revealURL.map { url in
      Toast.Action(title: "Show in Finder", plain: true) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
    toasts.post(Toast(id: toast.id ?? UUID().uuidString, title: toast.title, text: toast.subtitle ?? "",
                      icon: toast.icon ?? Toast.defaultIcon, iconColorRole: role, action: reveal,
                      keys: toast.shortcut?.strings ?? [], keysLabel: toast.shortcutText))
  }

  func dismissToast(id: String) { toasts.dismiss(id: id) }

  func terminateApp() { NSApp.terminate(nil) }

  // MARK: Preferences

  func boolPreference(_ key: AppPreference) -> Bool { preferences.bool(key) }

  func setBoolPreference(_ key: AppPreference, _ value: Bool) {
    let changed = preferences.bool(key) != value
    preferences.setBool(key, value)
    preferenceDidChange(key)
    // A switch flipped (docs/analytics.md). Not its own (its off is `analytics_turned_off`).
    if changed, key != .shareUsageStats { Analytics.capture(.settingChanged(key.rawValue, on: value)) }
  }

  var colorScheme: ColorSchemeSetting {
    get { preferences.colorScheme }
    set {
      guard !themeLockedByIncognito else { return }
      preferences.colorScheme = newValue
      updatePalette()
    }
  }

  var customTheme: CustomTheme {
    get { preferences.customTheme }
    set {
      guard !themeLockedByIncognito else { return }
      preferences.customTheme = newValue
      updatePalette()
    }
  }

  /// Incognito's window keeps its own dark look: the theme isn't changed from there (another Mac's sync still is).
  var themeLockedByIncognito: Bool { showsIncognito }
  var showsClassicSidebar: Bool { preferences.classicSidebarShown }

  // MARK: Developer mode (`DeveloperTools`)

  var showsDeveloperMode: Bool { preferences.developerModeShown }
  var showsSignInPrompts: Bool { engine.supportsSignInPrompts }
  var developerMode: Bool { preferences.developerMode }
  private var developerPage: (any BrowserHandle)? { activeTabID.flatMap { findTab($0) }.flatMap { runtime.browser(for: $0) } }
  var activePageRunsWithoutDew: Bool {
    guard preferences.developerMode, let id = activeTabID, let tab = findTab(id) else { return false }
    return tab.liveState.runsWithoutDewSite != nil
  }
  var activePageIsChromium: Bool { developerPage?.pageEngine == .chromium }
  func performDeveloperAction(_ action: DeveloperAction) { services.developer.perform(action, in: self) }
  func showTaskManager() { TaskManagerWindow.show(app: self) }
  var developerSpeedFactor: Double { preferences.developerSpeedFactor }
  func setDeveloperSpeedFactor(_ factor: Double) {
    guard preferences.developerSpeedFactor != factor else { return }
    preferences.developerSpeedFactor = factor
    services.developer.speedsChanged()
  }
  var developerSlowsWholeClock: Bool { preferences.developerSlowsWholeClock }
  func setDeveloperSlowsWholeClock(_ on: Bool) {
    guard preferences.developerSlowsWholeClock != on else { return }
    preferences.developerSlowsWholeClock = on
    services.developer.speedsChanged()
  }

  /// In incognito the picker shows `ThemePickerView.incognitoMessage` and stays on the theme in use. The app's theme:
  /// over a workspace with colors of its own, the window shows the app's while it's open (`effectiveTheme`).
  func showThemePicker() {
    if preferences.colorScheme != .custom { colorScheme = .custom }
    commandSystem?.env.modals.dismiss()
    themePickerWorkspaceID = nil
    showsThemePicker = true
    updatePalette()
  }

  /// Opening the picker alone leaves the workspace on its current theme until the first edit.
  func showWorkspaceThemePicker(_ workspaceID: UUID) {
    guard let ws = library.workspace(withID: workspaceID), WorkspaceTheme.allows(ws) else { return }
    if ws !== currentWorkspace { actions.goToWorkspace(ws, userInitiated: false) }
    commandSystem?.env.modals.dismiss()
    themePickerWorkspaceID = ws.id
    showsThemePicker = true
    updatePalette()
  }

  /// Settings tiles share one live picker. A color tile sets the workspace's starting colors before the
  /// picker opens. A new workspace being named hands its naming to the picker (`WorkspaceLiveState.handOffNaming`): the
  /// typed name isn't saved yet, and the settings come back when the picker is put away (`endNamingHandoff`). Any other
  /// closes as settings do.
  func openWorkspaceThemePicker(fromSettingsOf ws: Workspace, preset: CustomTheme.Preset? = nil) {
    guard WorkspaceTheme.allows(ws) else { return }
    if ws.liveState.handOffNaming() {
      namingHandoffWorkspaceID = ws.id
    } else {
      ws.liveState.editingAttribute = nil
    }
    if let preset {
      let base = ws.theme ?? WorkspaceTheme.seed(from: preferences.customTheme)
      setWorkspaceTheme(base.taking(preset), for: ws.id)
    }
    showWorkspaceThemePicker(ws.id)
  }

  /// The picker put away after a new workspace's settings handed it their naming: they open again with the typed name
  /// in the field and the workspace as new as it was (Return names it and finishes making it; a click outside cancels
  /// it if nothing was put in it), while it's still this window's workspace. Otherwise the typed name is kept as its
  /// name, as closing the settings keeps it.
  func endNamingHandoff(reopen: Bool = true) {
    guard let id = namingHandoffWorkspaceID else { return }
    namingHandoffWorkspaceID = nil
    guard let ws = library.workspace(withID: id) else { return }
    let kept = library.workspaces.contains(ws)
    if reopen, !isClosed, kept, ws === currentWorkspace, ws.liveState.resumeNaming() { return }
    guard let handoff = ws.liveState.dropNamingHandoff(), kept else { return }
    let typed = handoff.typedTitle.trimmingCharacters(in: .whitespaces)
    if !typed.isEmpty, typed != ws.title { actions.editWorkspace(ws, title: typed, icon: ws.icon ?? "") }
  }

  /// Saves a workspace's own colors (nil: back on the app's theme), with the app's light or dark
  /// (`WorkspaceTheme.saved`), or the light or dark they already had (a later build's). Refused for Dew's own workspaces,
  /// incognito and archived ones, checked as it saves: a drag's last step may land after the workspace went incognito.
  func setWorkspaceTheme(_ theme: CustomTheme?, for workspaceID: UUID) {
    guard let ws = library.workspace(withID: workspaceID), library.workspaces.contains(ws), WorkspaceTheme.allows(ws) else { return }
    ws.theme = theme.map { WorkspaceTheme.saved($0, over: ws.theme) }
    updatePalette()
  }

  /// What's New is the app delegate's (it holds the notes this build came with).
  var hasWhatsNew: Bool { (NSApp.delegate as? AppDelegate)?.hasWhatsNew ?? false }

  func showWhatsNew() { (NSApp.delegate as? AppDelegate)?.showWhatsNew(nil) }

  var highRefreshRate: HighRefreshRate { preferences.highRefreshRate }

  var pageUnloadDelay: PageUnloadDelay {
    get { preferences.pageUnloadDelay }
    set { preferences.pageUnloadDelay = newValue }
  }

  var newPagePosition: NewPagePosition {
    get { preferences.newPagePosition }
    set { preferences.newPagePosition = newValue }
  }

  var favoriteRows: Int {
    get { preferences.favoriteRows }
    set { preferences.favoriteRows = newValue }
  }

  var workspaceSwitchLanding: WorkspaceSwitchLanding {
    get { preferences.workspaceSwitchLanding }
    set { preferences.workspaceSwitchLanding = newValue }
  }

  @discardableResult
  func setHighRefreshRate(_ mode: HighRefreshRate) -> Bool {
    preferences.highRefreshRate = mode
    return HighRefreshRateWatch.shared?.setMode(mode) ?? false
  }

  /// The Dock's icon, as Settings' App icon cards pick it (`AppIconController`, kept in the Mac's settings).
  var appIcon: AppIconChoice {
    get { AppIconController.shared.choice }
    set { AppIconController.shared.select(newValue) }
  }

  /// Every window's sidebar moves (the setting is app-wide), at once: animated, a sidebar would sweep across the page
  /// to the other side, a hidden one too, from past one edge to past the other.
  var sidebarPlacement: SidebarPlacement {
    get { preferences.sidebarPlacement }
    set {
      guard newValue != preferences.sidebarPlacement else { return }
      // Outside any animation; nothing in the shell animates the side changing by itself (`ShellAnimations`).
      preferences.sidebarPlacement = newValue
      for app in allWindows {
        app.layout.sidebarPlacement = newValue
        // A strip's drop-down isn't kept for when it's back.
        app.sidebar.stripDropDown = nil
        app.layout.showingStripDropDown = false
        // Back to a column: a small window's sidebar floats again.
        if let width = app.window?.frame.width { app.layout.updateWindowWidth(width) }
      }
      for app in allWindows { app.updateMouseShield() }
    }
  }

  /// Every window's sidebar takes the new row spacing at once (`DewSidebarSpacing.apply`).
  var sidebarSpacing: SidebarSpacing {
    get { preferences.sidebarSpacing }
    set {
      guard newValue != preferences.sidebarSpacing else { return }
      preferences.sidebarSpacing = newValue
      DewSidebarSpacing.apply(newValue)
    }
  }

  /// Every window's own text takes the new size at once (`DewType.apply`), Settings too while it's open; a signed-out
  /// welcome screen stays at Default (`AppServices.showsSignedOutWelcome`).
  var textSize: TextSize {
    get { preferences.textSize }
    set {
      guard newValue != preferences.textSize else { return }
      preferences.textSize = newValue
      DewType.apply(services.showsSignedOutWelcome ? .default : newValue)
    }
  }

  var notificationSetting: WebNotificationSetting {
    get { preferences.notificationSetting }
    set {
      preferences.notificationSetting = newValue
      let needsFilter = newValue != .all
      if PageScripts.notificationFilterNeeded != needsFilter {
        PageScripts.notificationFilterNeeded = needsFilter
        if let passwords { passwords.onUserScriptsChanged() } else { engine.setUserScripts(PageScripts.all) }
      }
      enginePreferences.applyDefaultContentSettings()
      updateNotificationMuting()
    }
  }

  var downloadsFolder: URL? {
    get { preferences.downloadsFolder }
    set { preferences.downloadsFolder = newValue }
  }

  var defaultBrowserStatus: DefaultBrowserStatus { DefaultBrowser.status }

  var preferredLanguage: String {
    get { preferences.preferredLanguage }
    set { preferences.preferredLanguage = newValue }
  }

  var languagesWithTranslationDisabled: [String] {
    get { preferences.languagesWithTranslationDisabled }
    set { preferences.languagesWithTranslationDisabled = newValue }
  }

  var appsOpenedWithoutAsking: [String] {
    get { preferences.appsOpenedWithoutAsking }
    set { preferences.appsOpenedWithoutAsking = newValue }
  }

  var linkRules: [LinkRule] { library.linkRules }
  var linkPreviewMode: LinkPreviewMode {
    get { library.linkPreviewMode }
    set { library.linkPreviewMode = newValue }
  }
  func saveLinkRule(_ rule: LinkRule) {
    library.saveLinkRule(rule)
    actions.hints.signal(.linkRuleSaved)
  }
  func updateLinkRule(_ rule: LinkRule) { library.updateLinkRule(rule) }
  func removeLinkRule(id: UUID) { library.removeLinkRule(id: id) }
  var tweakLibrary: BrowserLibrary? { library }
  var shelfLibrary: BrowserLibrary? { library }

  @discardableResult func openShelf(_ shelfID: String) -> Bool {
    guard let source = library.shelfOpenSource(shelfID) else { return false }
    return actions.openShelf(source) != nil
  }

  /// Export bookmarks: the save panel ("Dew Bookmarks 2026-11-16.html"), then the file built and written off the main
  /// actor, and a toast with its count and Show in Finder.
  func exportShelves() {
    Task { @MainActor [weak self] in
      let panel = NSSavePanel()
      panel.title = "Export bookmarks"
      panel.message = "A bookmarks file other browsers can import."
      panel.prompt = "Export"
      panel.nameFieldStringValue = ShelfExport.defaultFileName()
      panel.allowedContentTypes = [.html]
      panel.canCreateDirectories = true
      guard await panel.beginAsync() == .OK, let url = panel.url, let library = self?.library else { return }
      let file = await library.exportShelves()
      let result = await Task.detached(priority: .userInitiated) { () -> Result<Void, Error> in
        Result { try Data(file.html.utf8).write(to: url, options: .atomic) }
      }.value
      switch result {
      case .success:
        self?.toasts.post(ShelfExport.doneToast(pages: file.pages, fileName: url.lastPathComponent) {
          NSWorkspace.shared.activateFileViewerSelecting([url])
        })
      case .failure(let error):
        self?.toasts.post(ShelfExport.failedToast(error))
      }
    }
  }

  func removeFromShelves(_ ids: [String], toastTitle: String, menuName: String, subtitle: String?, restored: @escaping @MainActor () -> Void) {
    let removed = library.removeShelfItems(ids)
    guard !removed.isEmpty else { return }
    // Unknown: `restored` is the caller's.
    effects.registerUndo(title: toastTitle, menuName: menuName, stack: false, scope: .unknown, undo: { [weak self] in
      self?.library.restoreRemovedShelfItems(removed)
      restored()
    }, cleanup: nil)
    effects.present(toast: ActionToast(title: toastTitle, subtitle: subtitle, icon: "books.vertical", showsUndo: true))
  }
  func moveOnShelves(_ pages: [ShelfPickerRequest.Page], to folderID: String, placeName: String, madeShelf: Bool) {
    let move = library.movePages(pages.map { ($0.url, $0.title) }, to: folderID, madeShelf: madeShelf)
    guard move.removedCopies > 0 else { return }
    let title = "Moved to \(placeName)"
    // Shelves' items only (`BrowserLibrary.undoMove`): no page or workspace.
    effects.registerUndo(title: title, menuName: "Move to Folder", stack: false, scope: .none, undo: { [weak self] in self?.library.undoMove(move) },
                         cleanup: nil)
    effects.present(toast: ActionToast(title: title, subtitle: pages.count == 1 ? pages[0].title : "\(pages.count) pages",
                                       icon: "books.vertical", showsUndo: true))
  }
  func renameShelfPage(_ id: String, to title: String) {
    guard let url = library.shelfItem(id)?.url else { return }
    // The page's own title: an open page's (not a name given it), else what history last saw it called.
    let key = ShelfItem.addressKey(url)
    if let open = library.allTabsIncludingArchived.first(where: { $0.url.map(ShelfItem.addressKey) == key }),
       let own = open.title, !own.isEmpty {
      renameShelfPage(url: url, to: title, ownTitle: own)
      return
    }
    let history = history
    Task { @MainActor [weak self] in
      let own = try? await history.item(for: url)?.title
      self?.renameShelfPage(url: url, to: title, ownTitle: own)
    }
  }

  /// The rename, and open pages showing the name a visit gave them take the new one, or their own title back (else a
  /// Save page there would keep the old name again).
  private func renameShelfPage(url: URL, to title: String, ownTitle: String?) {
    let before = library.shelvedPages(for: url).first(where: \.keepsTitle)?.title
    library.renameShelfPage(url: url, to: title, ownTitle: ownTitle)
    let after = library.shelvedPages(for: url).first(where: \.keepsTitle)?.title
    guard let before, before != after else { return }
    let key = ShelfItem.addressKey(url)
    for tab in library.allTabsIncludingArchived where tab.overriddenTitle == before && tab.overriddenTitleAddress == key {
      let fromVisit = tab.overriddenTitleFromVisit
      tab.overriddenTitle = after
      if after == nil { tab.overriddenTitleAddress = nil } else { tab.overriddenTitleFromVisit = fromVisit }
    }
  }
  func startHidePick(_ tabID: UUID) {
    guard let tab = findTab(tabID) else { return }
    AppExtras.appChat?.startPick(tab, hiding: true, in: self)
  }

  func makeDefaultBrowser() async -> Bool {
    let was = DefaultBrowser.isDew
    let made = await DefaultBrowser.makeDewDefault()
    if made, !was { Analytics.capture(.defaultBrowserSet(from: "settings")) }
    return made
  }

  // MARK: Optional

  /// Through the favicon cache: `data:` URLs (pages that draw their icon), the icons kept on disk, network retries. A
  /// private page's icon (open, archived or closed; its favicon or its site's from Google) is never fetched here: only
  /// one already on this Mac (`offlineImage`).
  func image(for url: URL) async -> NSImage? {
    if isPrivateIcon(url) { return await offlineImage(for: url) }
    return await FaviconLoader.shared.image(for: url)
  }

  /// A private page's icon (open, archived or closed; its favicon or its site's from Google): only looked up on this
  /// Mac, by every command view (`CommandImageCache.isOfflineOnly`).
  func isPrivateIcon(_ url: URL) -> Bool {
    FaviconLoader.isPrivateIcon(url, among: library.allTabsIncludingArchived + actions.recentlyClosed, isPrivate: runtime.isPrivate)
  }

  /// An icon from this Mac only (Lazy Search in private browsing, an archived incognito workspace's pages): a page's
  /// engine image in memory, else the favicon cache's memory and disk.
  func offlineImage(for url: URL) async -> NSImage? {
    await FaviconLoader.shared.offlineImage(for: url, among: library.allTabsIncludingArchived + actions.recentlyClosed)
  }

  /// While a command modal is up the window (not the page) is first responder and pages ignore mouse moves; afterwards
  /// focus returns to the displayed page.
  func modalPresentationDidChange(isPresented: Bool) {
    updateMouseShield()
    if isPresented {
      // A modal shown in a mini-window takes the keyboard there (`MiniWindowController.questionDidChange`).
      if commandSystem?.env.modals.showingInMiniWindow == true { return }
      if let window, !(window.firstResponder is NSTextView) { window.makeFirstResponder(nil) }
    } else if let tab = focusedTab, let game = RaccoonGameWebView.game(for: tab.id), let window, game.window === window {
      // The focused page is Catch the Raccoon's: the keyboard goes back to the game (the page has no engine view), unless
      // Esc gave it to Dew (`KeyboardMonitor.handKeyboardBack`): then it stays Dew's until the game is clicked.
      if !game.gaveKeyboardBack { window.makeFirstResponder(game) }
    } else {
      refocusDisplayedPage()
    }
  }

  /// A command modal presented from the key mini-window shows here: this window comes forward with the keyboard, so the
  /// bar takes the typing instead of the mini-window's page. Never activates Dew from another app.
  func bringWindowForwardFromMiniWindow() {
    guard NSApp.isActive else { return }
    if window == nil { services.windows.showActiveWindow() }
    guard let window, !window.isKeyWindow else { return }
    window.makeKeyAndOrderFront(nil)
  }

  /// That modal was canceled: the mini-window it came from has the keyboard again, in front, if it's still open and
  /// this window still has the keyboard (nothing else was picked meanwhile).
  func returnToMiniWindow(_ tabID: UUID) {
    guard NSApp.isActive, window?.isKeyWindow == true, let mini = effects.miniWindows.window(for: tabID), mini.isVisible else { return }
    mini.makeKeyAndOrderFront(nil)
  }

  var profiles: [BrowserProfile] { library.profiles }

  /// Preferences › Websites › Data for a persistent profile (nil is Personal).
  func websiteDataInventory(profileID: UUID?) async -> WebsiteDataInventory {
    guard let profile = websiteDataProfile(profileID) else { return WebsiteDataInventory() }
    return await engine.websiteDataInventory(profile: profile)
  }

  /// "Clear data (N websites)": those sites' cookies and storage; "Clear data (all websites)": the whole profile.
  /// The person's own act, so live sync sends the sites it empties marked `cleared`: the server takes them, however many
  /// (`LiveSyncService.websiteDataCleared`), and they go from the account's other Macs too.
  @discardableResult
  func clearWebsiteData(domains: [String]?, profileID: UUID?) async -> WebsiteDataClearResult {
    guard let profile = library.profile(withID: profileID) else { return .failed }
    let result: WebsiteDataClearResult
    if let domains {
      result = await engine.deleteWebsiteData(sites: domains, profile: profile.engineProfile)
    } else {
      result = await engine.clearWebsiteData(profile: profile.engineProfile)
    }
    if result.cookiesCleared { liveSync?.websiteDataCleared(profile: profile, sites: domains) }
    return result
  }

  /// The command clears cookies throughout the open account, leaving other website storage in place.
  func clearAllCookies() {
    Task { @MainActor in
      var allCleared = true
      for profile in library.profiles {
        guard await engine.clearCookies(profile: profile.engineProfile) else {
          allCleared = false
          continue
        }
        liveSync?.websiteDataCleared(profile: profile, sites: nil)
      }
      effects.present(toast: allCleared
        ? ActionToast(title: "Cookies cleared", icon: "checkmark.circle.fill", sentiment: .positive)
        : ActionToast(title: "Couldn't clear all cookies", icon: "exclamationmark.triangle.fill", sentiment: .negative))
    }
  }

  /// The Chromium profile of a known profile (nil: Personal's, the shared one).
  private func websiteDataProfile(_ profileID: UUID?) -> ProfileKind? {
    guard let profile = library.profile(withID: profileID) else { return nil }
    return profile.engineProfile
  }

  func clearHistory() {
    // The pages closed lately go from Recent Pages with it (their Undo stays).
    actions.historyCleared()
    Task { @MainActor in
      try? await history.clear()
      liveSync?.historyCleared(since: nil)
      // What suggestions saw goes with history.
      services.suggestions.clearLog()
      await historyIndex.reload(from: history)
    }
  }

  func removeHistory(urls: [URL], pages: Int, title: String?, restored: @escaping @MainActor () -> Void) {
    Task { @MainActor in
      guard let removed = try? await history.remove(urls: urls), !removed.isEmpty else { return }
      let toastTitle = pages == 1 ? "Removed from history" : "Removed \(pages) pages from history"
      // ⌘Z or the toast's Undo, also once History is closed.
      // Unknown: `restored` is the caller's.
      effects.registerUndo(title: toastTitle, menuName: "Remove from History", stack: false, scope: .unknown, undo: { [weak self] in
        // Back in History's list at once, as the removal left it at once (waiting for the database first made Undo start
        // a quarter second late); the database catches up behind it.
        restored()
        Task { @MainActor in
          guard let self else { return }
          try? await self.history.restore(removed)
          await self.reloadHistoryIndexAfterHistoryAnimates()
        }
      }, cleanup: nil)
      effects.present(toast: ActionToast(title: toastTitle, subtitle: title.flatMap { $0.isEmpty ? nil : $0 }, icon: "clock", showsUndo: true))
      // A site whose last pages these were: what suggestions saw of it goes too, as with Clear history (c1). On its own,
      // so History's and Lazy Search's reload doesn't wait for it.
      Task { @MainActor in await services.suggestions.pagesLeftHistory(urls, history: history) }
      await reloadHistoryIndexAfterHistoryAnimates()
    }
  }

  /// The command bar's index of all history, reloaded once History's rows have slid (0.6 s): applying it on the main
  /// thread mid-slide dropped frames.
  private func reloadHistoryIndexAfterHistoryAnimates() async {
    try? await Task.sleep(for: .milliseconds(800))
    await historyIndex.reload(from: history)
  }

  func toggleExtensionPopup(_ extensionID: String) { extensions?.togglePopup(extensionID) }
  func importUnpackedExtension() { extensions?.loadUnpacked() }

  func handlePopup(_ popupID: UUID, action: PopupAction) {
    let modals = cards.focusedPresenter
    guard case let (handle, sourceID)? = cards.focusedPopup else { return }
    let isPeek = runtime.isPeek(handle)
    // A Peek in a mini-window only closes or pops out to a mini-window of its own: no keeping it
    // as a page or sending it to split screen from there.
    let peekInMiniWindow = isPeek && modals !== self.modals
    switch action {
    case .close where isPeek:
      modals.dismissPopup(browserID: handle.id)
      runtime.closePeek(handle)
    case .close:
      runtime.closePopup(handle)
      modals.dismissPopup(browserID: handle.id)
    case .keepAsPage:
      guard isPeek, !peekInMiniWindow else { return }
      modals.dismissPopup(browserID: handle.id)
      runtime.keepPeek(handle)
      refreshDisplayedTabs(immediately: true)
    case .sendToSplitScreen:
      guard !peekInMiniWindow else { return }
      modals.dismissPopup(browserID: handle.id)
      runtime.adoptPopup(handle, inSide: true, asChildOf: nil)
      refreshDisplayedTabs(immediately: true)
    case .sendToMiniWindow:
      modals.dismissPopup(browserID: handle.id)
      if let tab = runtime.adoptPopup(handle, inSide: false, asChildOf: findTab(sourceID)) {
        effects.openMiniWindows(for: [tab])
      }
    }
    updateMouseShield()
  }

  func overrideModeDidChange(_ on: Bool) { focus.overrideMode = on }

  // MARK: Tips

  /// Help › Restart walkthrough (setup's end starts the first one itself: `OnboardingSystem.finish`).
  func startWalkthrough() {
    let pendingCohort = (NSApp.delegate as? AppDelegate)?.onboarding?.consumePendingWalkthroughCohort()
    hints?.restartTour(cohort: pendingCohort)
  }
  func endWalkthrough() { hints?.tourSkip() }
  func hideTip() { hints?.hideTip() }
  var isShowingTip: Bool { hints?.isShowingTip ?? false }

  /// The main window's; a mini-window's questions hold only its own keys (`isMiniWindowPrompting`).
  var isShowingUIModal: Bool { cards.coversWindow || cards.focusedPageCard != nil }

  func isMiniWindowPrompting(_ tabID: UUID) -> Bool { effects.miniWindows.isPrompting(tabID) }

  /// The popup on top in the key window: the main window's, or a mini-window's over its page. Not while something
  /// covers it ("Open subpage?", a command modal): its commands stand down then.
  var popupModalTabID: UUID? {
    let miniTabID = miniWindowTabID
    if let miniTabID, effects.miniWindows.prompt(for: miniTabID)?.request != nil { return nil }
    if let commandModals = commandSystem?.env.modals, CommandModalLayer.showsContent(commandModals, miniWindowTabID: miniTabID) { return nil }
    guard let popup = cards.focusedPopup else { return nil }
    return Self.popupModalID(popup.handle.id)
  }

  /// The popup on top (`popupModalTabID`) is a Peek.
  var popupModalIsPeek: Bool { shownPeek != nil }

  /// A sign-in popup's page is marked to keep its DevTools in a window of its own when it shows (`AppEffects.presentPopup`).
  var inspectsSignInPopups: Bool { engine.keepsDevToolsInOwnWindow }

  var popupModalURL: URL? {
    guard popupModalTabID != nil, let popup = cards.focusedPopup else { return nil }
    return popup.handle.state.url
  }

  /// The Peek on top in the key window, the command bar open over it or not.
  var peekInFront: (url: URL?, title: String)? {
    guard let popup = cards.focusedPopup, runtime.isPeek(popup.handle) else { return nil }
    return (popup.handle.state.url, popup.handle.state.title)
  }

  /// The Peek on top in the key window, if one is.
  var shownPeek: (any BrowserHandle)? {
    guard popupModalTabID != nil, let popup = cards.focusedPopup, runtime.isPeek(popup.handle) else { return nil }
    return popup.handle
  }

  func startFindInPeek() {
    guard let peek = shownPeek, let find = runtime.peekFind(for: peek) else { return }
    if find.findQuery.isEmpty, let s = NSPasteboard(name: .find).string(forType: .string) { find.findQuery = s }
    FindBar.setShown(true, for: find)
    find.findFocusRequests += 1
  }

  var peekIsFinding: Bool { shownPeek.flatMap { runtime.peekFind(for: $0) }?.isFinding == true }

  /// Stable pseudo tab id for a popup browser (popups have no model tab until adopted).
  static func popupModalID(_ id: BrowserID) -> UUID {
    UUID(uuid: (0x50, 0x4F, 0x50, 0x55, 0, 0, 0x40, 0, 0x80, 0, 0, 0,
                UInt8(truncatingIfNeeded: id.rawValue >> 24), UInt8(truncatingIfNeeded: id.rawValue >> 16),
                UInt8(truncatingIfNeeded: id.rawValue >> 8), UInt8(truncatingIfNeeded: id.rawValue)))
  }

  // MARK: Helpers

  /// This browser window (more windows: each state's own).
  var mainWindow: NSWindow? { window }

  /// Web area whose browser view contains `responder` (keyboard focus snapshot).
  func webArea(containing responder: NSResponder) -> FocusArea? {
    guard var view = responder as? NSView else { return nil }
    // Catch the Raccoon holds the keyboard: its page's area (the page has no engine view).
    if let game = RaccoonGameWebView.game(containing: view), let tabID = game.gameTabID {
      if tabID == displayedPrimaryTab?.id { return .primary }
      if tabID == displayedSecondaryTab?.id { return .secondary }
    }
    let primary = displayedPrimaryTab.flatMap { runtime.browser(for: $0)?.view }
    let secondary = displayedSecondaryTab.flatMap { runtime.browser(for: $0)?.view }
    while true {
      if let primary, view === primary { return .primary }
      if let secondary, view === secondary { return .secondary }
      guard let parent = view.superview else { return nil }
      view = parent
    }
  }

  /// Live engine browser whose view contains `responder`: the displayed pages first, then pop-outs / popup modals / any
  /// live tab (keyboard focus reads that browser's editable state).
  func browserHandle(containing responder: NSResponder) -> (any BrowserHandle)? {
    guard let view = responder as? NSView else { return nil }
    func owns(_ tab: BrowserTab?) -> (any BrowserHandle)? {
      guard let tab, let browser = runtime.browser(for: tab), view.isDescendant(of: browser.view) else { return nil }
      return browser
    }
    if let b = owns(displayedPrimaryTab) ?? owns(displayedSecondaryTab) { return b }
    if let window = view.window, let tabID = effects.miniWindows.tabID(for: window), let b = owns(findTab(tabID)) { return b }
    if let b = popupModalBrowser(containing: responder) { return b }
    // Any other page of an open workspace, or a favorite: among the pages with a browser now, not every page.
    return runtime.pageBrowser(containing: view)
  }

  /// The popup modal behind a `popupModalID`, in the main window or a mini-window.
  func popupModalBrowser(id: UUID) -> (any BrowserHandle)? {
    for presenter in cards.presentersWithMiniWindows {
      for case .popup(let handle, _) in presenter.stack where Self.popupModalID(handle.id) == id { return handle }
    }
    return nil
  }

  /// A popup modal's page (it has no tab) whose view contains `responder`, in the main window or its mini-window.
  func popupModalBrowser(containing responder: NSResponder) -> (any BrowserHandle)? {
    guard let view = responder as? NSView else { return nil }
    for presenter in cards.presenters(for: view.window) {
      for case .popup(let handle, _) in presenter.stack where view.isDescendant(of: handle.view) { return handle }
    }
    return nil
  }

  /// The off-the-record profile of a private page (`TabRuntime.isPrivate`): its browser's, else the one it gets; nil for
  /// a page that isn't private.
  func privateProfile(of tab: BrowserTab) -> ProfileKind? {
    guard runtime.isPrivate(tab) else { return nil }
    return pageProfile(of: tab)
  }

  /// The profile a page runs in (shared, its workspace's "separate cookies" one, or its private one).
  func pageProfile(of tab: BrowserTab) -> ProfileKind {
    runtime.browser(for: tab)?.profile ?? runtime.expectedProfile(for: tab)
  }

  /// Open tab, or a recently closed one still in limbo.
  func findTab(_ id: UUID) -> BrowserTab? {
    library.tab(withID: id) ?? actions.recentlyClosed.first { $0.id == id }
      ?? library.archivedWorkspaces.lazy.flatMap(\.tabs).first { $0.id == id }
  }

  private func summary(of ws: Workspace) -> WorkspaceSummary {
    let iconName: String
    switch ws.workspaceIcon {
    case .symbolOrEmoji(let s): iconName = s
    case .image(_, let fallback), .favicon(_, let fallback): iconName = fallback
    }
    var summary = WorkspaceSummary(id: ws.id, title: ws.displayTitle, icon: iconName, iconURL: ws.iconURL, isSpecial: ws.isSpecial,
                                   isPrivate: ws.isPrivate, hasOwnProfile: ws.hasOwnDataStore, closesWhenEmpty: ws.closesWhenEmpty,
                                   archivedAt: ws.archivedTimestamp, tabCount: ws.tabs.count, lastAccessed: ws.liveState.lastAccessed,
                                   profileID: ws.profileID, isQuick: ws.isQuick, isAgents: ws.isAgents,
                                   glyph: SpecialWorkspaceGlyph.glyph(for: ws)?.rawValue)
    summary.hasOwnTheme = ws.theme != nil
    return summary
  }

  private func summary(of tab: BrowserTab) -> TabSummary {
    summary(of: tab, includeHistoryEntryID: true)
  }

  private func summary(of tab: BrowserTab, includeHistoryEntryID: Bool) -> TabSummary {
    let entry = includeHistoryEntryID ? historyIndex.entryID(for: tab.url) : nil
    let children = tab.childTabs
    let childIDs = children.isEmpty ? [] : children.map(\.id)
    let browser = runtime.browser(for: tab)
    let isPrivate = tab.isPrivatePage || browser?.profile.isIncognito == true
    var snapshot = TabSummary(id: tab.id, workspaceID: tab.liveState.pendingDeletion ? nil : tab.workspace?.id, title: tab.title ?? "",
                      overriddenTitle: tab.overriddenTitle, url: tab.url, faviconURL: tab.faviconURL, isInSideView: tab.displayInSideView,
                      parentID: tab.parent?.id, childIDs: childIDs, isPinned: tab.pinned, pinnedURL: tab.pinnedURL,
                      canGoBackToPinnedURL: tab.canGoBackToPinnedURL, isPlayingAudio: tab.liveState.isAudible,
                      isAudioMuted: tab.liveState.isMuted, lastAccessed: tab.lastAccessed, isFreshNewPage: tab.isFreshNewPage,
                      isPendingDeletion: tab.liveState.pendingDeletion, timeDeleted: tab.liveState.timeDeleted,
                      isPoppedOut: tab.liveState.miniWindowID != nil,
                      historyEntryID: entry,
                      isPrivate: isPrivate, privateWorkspaceID: tab.privateWorkspaceID)
    snapshot.pageName = tab.pageName
    snapshot.canPin = PinnedSection.canPin(tab)
    snapshot.keepLoaded = tab.keepLoaded
    snapshot.canKeepLoaded = BrowserActions.canKeepLoaded(tab)
    if let state = browser?.state {
      snapshot.isCapturingCamera = state.isCapturingCamera
      snapshot.isCapturingMicrophone = state.isCapturingMicrophone
    }
    return snapshot
  }
}

extension AppState {
  /// The reveal's rows as the grid shows them: none once the rows went below what the raises reached.
  var favoriteRowsRevealShown: Int {
    preferences.favoriteRows >= sidebar.favoriteRowsRevealTop ? sidebar.favoriteRowsReveal : 0
  }

  /// How long the new rows' room stays open before it settles back (the open and close moves are on top of it).
  static let favoriteRowsRevealHold: TimeInterval = 1.6

  /// "Favorite rows" raised here to `rows`: the sidebar's grid opens for a moment by all the room the rows now have,
  /// every row past the favorites' own up to `rows`, their places as the empty places a dragged page shows, then
  /// settles back (`Favorites`, `Sidebar`). A raise while one shows opens it further and holds again, so steps toward a
  /// goal grow it a row at a time. Only where the grid is on screen: the sidebar's column, shown; not the top or bottom
  /// strip, nor a hidden sidebar. None with "Allow animations" off (design rule M1).
  func revealFavoriteRows(upTo rows: Int) {
    guard rows > 0, AnimationPolicy.app.enabled, layout.showLeftPanel, !sidebarPlacement.isHorizontal,
          actions.showsFavorites(in: currentWorkspace) else { return }
    sidebar.favoriteRowsRevealEnd?.cancel()
    sidebar.favoriteRowsReveal = rows
    sidebar.favoriteRowsRevealTop = rows
    let end = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.sidebar.favoriteRowsRevealEnd = nil
      self.sidebar.favoriteRowsReveal = 0
    }
    sidebar.favoriteRowsRevealEnd = end
    // Held once it has opened: the open move's length, then the hold.
    DispatchQueue.main.asyncAfter(deadline: .now() + Motion.response(Animation.slowSmoothResponse) + Self.favoriteRowsRevealHold,
                                  execute: end)
  }
}
