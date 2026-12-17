import AppKit

/// Everything the command registry, the keyboard pipeline, Lazy Search and the modals need from the app.
///
/// The app's state root (`AppState`) conforms to this protocol; `PreviewCommandContext` is an in-memory fake for
/// previews and tests. All ids are the app's stable model UUIDs. Snapshot getters (`tabs`, `workspaces`…) are called
/// often (every command-bar keystroke), so they should be cheap (cache/derive incrementally when possible).
///
/// Requirements without a default implementation are the **core** the app must implement. Requirements with a
/// default (see the extension at the bottom) are optional features that fall back to a no-op or a stub.
@MainActor
public protocol CommandContext: AnyObject {
  // MARK: - State: workspaces & tabs

  /// Non-archived workspaces in sidebar order.
  var workspaces: [WorkspaceSummary] { get }
  /// The workspaces ⌘1…⌘9 go to, in order: the ones this window's sidebar draws (`SidebarWorkspaces`; a quick
  /// workspace another window shows as its "+" isn't one of them).
  var numberedWorkspaceIDs: [UUID] { get }
  /// Archived workspaces, newest archive first.
  var archivedWorkspaces: [WorkspaceSummary] { get }
  /// The sidebar folders of the open workspaces, in sidebar order.
  var folders: [FolderSummary] { get }
  var currentWorkspaceID: UUID? { get }
  /// Open tabs of all workspaces, in workspace order then tree order (excludes recently closed tabs).
  var tabs: [TabSummary] { get }
  /// Recently closed ("limbo") tabs that can still be undone, most recent first.
  var recentlyClosedTabs: [TabSummary] { get }
  func tab(_ id: UUID) -> TabSummary?
  /// `tabs.filter { $0.workspaceID == workspaceID }` (default); apps with many tabs should avoid summarizing them all.
  func tabs(inWorkspace workspaceID: UUID) -> [TabSummary]
  /// Visible pages of `workspaceID` in sidebar order (respecting folder order, closed folders and collapsed subpages).
  func visiblePageIDs(inWorkspace workspaceID: UUID, side: Bool) -> [UUID]
  /// The few facts command rows ask of a workspace's tabs (is there one, a clearable one, a fresh New Page), without
  /// summarizing them: `tabs(inWorkspace:)` builds a summary of every page for a yes/no, several times as the command
  /// bar or the cheat sheet opens (shell-perf: 9 ms of ⌘T's key handler on a 492-page workspace).
  func tabFlags(inWorkspace workspaceID: UUID) -> [TabFlags]

  /// Main-area tab of the current workspace.
  var primaryTabID: UUID? { get }
  /// Split-screen tab of the current workspace.
  var secondaryTabID: UUID? { get }
  /// The tab of the key pop-out mini-window, if the key window is a mini-window.
  var miniWindowTabID: UUID? { get }
  /// Multi-select selection of the current workspace (empty = not in select mode).
  var selectedTabIDs: [UUID] { get set }
  /// Tab row under the mouse in the sidebar (multi-select targets it).
  var hoveredTabID: UUID? { get }

  // MARK: - State: focus & chrome

  /// Which web area is first responder (`.app` = native UI or the window itself); `commandPane` while that is set.
  var focusedArea: FocusArea { get }
  /// The pane a command run from a page's own native field acts on (the New Page's own search field): while set,
  /// `focusedArea` reads it, so the command finds that field's page and pane as a key typed in the page would.
  var commandPane: FocusArea? { get set }
  /// The split screen shows the Side Page now (opening counts): not once it closed, nor with another side view in its
  /// place, though `secondaryTabID` still names the page it shows when it opens again.
  var sidePageShown: Bool { get }
  /// The focused web area has an editable element focused (from the engine's `BrowserState.isEditableFocused`).
  var isEditableFocused: Bool { get }
  /// Host of the page in the focused area (Google Docs special cases).
  var focusedPageHost: String? { get }
  var chrome: ChromeState { get }

  // MARK: - State: data

  /// All history items sorted by `visitScore` descending.
  func historyEntries() -> [HistoryEntry]
  /// All visits, newest first (History filter).
  func historyVisits() -> [HistoryVisitEntry]
  /// History items visited in a workspace, grouped by item, summed score descending (empty-state Top Hits).
  func workspaceTopHits(_ workspaceID: UUID) -> [HistoryEntry]
  /// Active (enabled, pinned) extensions.
  var activeExtensions: [ExtensionSummary] { get }

  // MARK: - Actions: pages

  /// Create a tab loading `url` (in the current workspace unless `options.workspaceID`). Returns the new tab id.
  @discardableResult func createTab(url: URL, options: TabOpenOptions) -> UUID?
  /// Navigate an existing tab.
  func navigate(tabID: UUID, to url: URL)
  /// Navigate an existing tab from Lazy Search, optionally binding command-bar spare-preload adoption when the tab has
  /// no live browser yet (New Page / unloaded tab).
  func navigate(tabID: UUID, to url: URL, commandBarPreloadUpgrade: Bool?)
  /// Create a fresh `dew://newpage` tab and switch to it.
  @discardableResult func newPage(inSide: Bool) -> UUID?
  /// Switch to a tab (switching workspace if needed).
  func goToTab(_ tabID: UUID)
  /// The Duplicate page commands: a copy right below the page, in its workspace.
  func duplicateTab(_ tabID: UUID, inSide: Bool, switchToTab: Bool)
  /// Settings › Advanced › Experimental "Per-page profiles": the profiles these pages can be put on, for Change page
  /// profile's list; none while the switch is off or the pages can't have one (`BrowserLibrary.takesPageProfiles`).
  func pageProfileChoices(_ tabIDs: [UUID]) -> [PageProfileChoice]
  /// Puts the pages on a profile of their own; their workspace's has them follow it again (`BrowserActions.setPageProfile`).
  func setPageProfile(_ profileID: UUID, tabIDs: [UUID])
  /// Lazy Search's ⌘ Duplicate: a copy in the current workspace after the shown page, opened in the main or side
  /// view. A page from another workspace is copied here, not jumped to.
  func duplicateTabHere(_ tabID: UUID, inSide: Bool)
  /// Move a tab between the main list and the split-screen list (⇧→ / ⇧←, undoable). `stackUndo` merges with the
  /// previous undo step (multi-select).
  func toggleTabInSideView(_ tabID: UUID, stackUndo: Bool)
  /// ⇧→ / ⇧← (Send page to side / main) on these pages, those not on that side already, in this order: one undo step,
  /// which the exact reverse within a few seconds takes off (`BrowserActions.sendPagesAcross`).
  func sendPagesAcross(_ tabIDs: [UUID], toSide: Bool)
  /// Mark as done. `stackUndo` merges with the previous undo step (multi-select).
  func closeTab(_ tabID: UUID, source: ActionOrigin, stackUndo: Bool, userInitiated: Bool, canUndo: Bool)
  /// Before Done closes these pages (with the subpages that go with them): a page with unsaved changes asks first, all in
  /// one question (`BrowserActions.askBeforeLeaving`). `go` runs at once when none would ask, after Leave otherwise,
  /// never after Stay.
  func askBeforeClosing(_ tabIDs: [UUID], go: @escaping @MainActor () -> Void)
  /// The same before a workspace is archived or deleted: every page in it.
  func askBeforeClosingWorkspace(_ workspaceID: UUID, go: @escaping @MainActor () -> Void)
  /// The same before pages move to another workspace: those that open again there, in other cookies.
  func askBeforeMoving(_ tabIDs: [UUID], toWorkspace workspaceID: UUID, go: @escaping @MainActor () -> Void)
  /// An unused New Page is given up (Esc on its command bar): it goes as one left for another page does, without an
  /// Undo, back to what was shown before it.
  func discardNewPage(_ tabID: UUID)
  /// A page picked into Side from a Main New Page's command bar: that New Page goes as Esc's would, Main back on the page
  /// it showed before (`BrowserActions.dropNewPageAfterSidePick`); `sideBefore` is what the split screen showed as the bar
  /// opened (nil while it was closed).
  func dropNewPageAfterSidePick(_ tabID: UUID, sideBefore: UUID?)
  func renameTab(_ tabID: UUID, title: String)
  func setTabPinned(_ tabIDs: [UUID], pinned: Bool)
  /// "Keep loaded" on (after its warning: `BrowserActions.setKeepLoaded`) or off.
  func setKeepLoaded(_ tabID: UUID, _ on: Bool)
  func editPinnedURL(_ tabID: UUID, urlString: String)
  func goBackToPinnedURL(_ tabIDs: [UUID])
  func moveTab(_ tabID: UUID, toWorkspace workspaceID: UUID, stackUndo: Bool)
  /// ⌥K / ⌥J on these pages, in this order: one undo step, a run of them on the same pages too (`BrowserActions.movePages`).
  func movePages(_ tabIDs: [UUID], up: Bool)
  func makeSubtab(_ tabID: UUID)
  func removeSubtab(_ tabID: UUID)
  func newFolder()
  /// New Folder can make one here: not in Agents, nor for a selection of only Side pages.
  var canMakeNewFolder: Bool { get }
  func tidyWorkspace(_ workspaceID: UUID)
  /// `dew://recovery-code`: the one open, else a new page with it.
  func openRecoveryCodePage()
  /// The last Set Up with Dew can still be put back (its record is kept a week on this Mac).
  var canPutBackSetup: Bool { get }
  /// Puts the last setup back, as its Put it back does.
  func putBackSetup()
  func goToNextTab(primary: Bool)
  func goToPreviousTab(primary: Bool)
  func goToPreviousLastAccessedTab(from tabID: UUID)
  func goToNextLastAccessedTab(from tabID: UUID)
  /// Unload the web contents of every loaded tab in these workspaces (keeps the tab models).
  func freeTabs(inWorkspaces workspaceIDs: [UUID])

  // MARK: - Actions: web content (engine)

  func reload(_ tabID: UUID, ignoringCache: Bool)
  func goBack(_ tabID: UUID)
  func goForward(_ tabID: UUID)
  /// Show the find bar for the tab (prefilled from the find pasteboard).
  func startFind(_ tabID: UUID)
  func zoom(_ tabID: UUID, _ action: ZoomAction)
  func canFitPageWidth(_ tabID: UUID) -> Bool
  func fitPageWidth(_ tabID: UUID)
  func setAudioMuted(_ tabID: UUID, muted: Bool)
  func togglePictureInPicture(_ tabID: UUID)
  /// Chrome's ⌥⌘I: DevTools opens, closes when docked, comes forward when it's a window of its own.
  func showDevTools(_ tabID: UUID)
  /// Chrome's ⌥⌘J: DevTools opens on its Console (an open one comes forward as it is, as in Chrome).
  func showDevToolsConsole(_ tabID: UUID)
  /// "Send to agent": picking mode over the page (the app's agent picker).
  func startAgentPick(_ tabID: UUID)
  func printPage(_ tabID: UUID)
  /// Runs a keyboard-focus script (`PageFocusScripts`) in the tab's page: every frame, or its main frame alone.
  func runPageFocusScript(_ tabID: UUID, script: String, mainFrameOnly: Bool)

  // MARK: - Actions: workspaces

  @discardableResult func createWorkspace(title: String, icon: String, isPrivate: Bool, switchTo: Bool) -> UUID?
  /// Q: Quick (the one inbox) with a New Page that remembers where Q was pressed (`BrowserActions.openQuick`); the
  /// caller opens the command bar. The New Page's id.
  @discardableResult func openQuick() -> UUID?
  /// The window shows Quick and it's empty: Quick closes back where the window came from, as with its last page
  /// (`BrowserActions.leaveEmptiedQuick`).
  func leaveEmptyQuick()
  /// New incognito workspace (private, closing when emptied) with a random name/icon no workspace has, switched to.
  @discardableResult func createPrivateWorkspace() -> UUID?
  func startEditingWorkspace(_ workspaceID: UUID, attribute: WorkspaceEditAttribute)
  func goToWorkspace(_ workspaceID: UUID)
  func goToWorkspace(_ workspaceID: UUID, opensNewPage: Bool)
  /// Shows the folder: its workspace, the folder open, in view.
  func openFolder(_ folderID: UUID)
  func goToNextWorkspace()
  func goToNextWorkspace(opensNewPage: Bool)
  func goToPreviousWorkspace()
  func goToPreviousWorkspace(opensNewPage: Bool)
  func goToLastAccessedWorkspace()
  func moveWorkspaceUp(_ workspaceID: UUID)
  func moveWorkspaceDown(_ workspaceID: UUID)
  func archiveWorkspace(_ workspaceID: UUID)
  func unarchiveWorkspace(_ workspaceID: UUID)
  func deleteWorkspace(_ workspaceID: UUID, undoable: Bool)
  /// Mark as done the workspace's pages that aren't pinned, nor above its hairline (`PinnedSection`), after
  /// the "sweep sweep" confirmation.
  func clearWorkspace(_ workspaceID: UUID)
  /// How many pages `clearWorkspace` would close (the confirmation's count).
  func clearablePageCount(inWorkspace workspaceID: UUID) -> Int

  // MARK: - Actions: chrome

  func setLeftPanel(showing: Bool, floating: Bool)
  /// Split screen on/off.
  func toggleSplitScreen()
  /// Show a side view in the right panel, or hide the panel if that view is already showing.
  func toggleSideView(_ kind: SideViewKind)
  /// Apply the focus-mode layout change (old focus-mode command body: entering caches whether the sidebar was docked,
  /// hides it and makes it floating; leaving restores it and hides the top bar) — `AppFocusState.setFocusMode`.
  /// Don't post a toast: the command posts "Focus mode activated" / "Left Focus mode". The shell moves on `curve`:
  /// slowSmooth for Focus itself (`setFocusMode(_:)`), the sidebar toggle's fastSnap when it enters or leaves Focus.
  func setFocusMode(_ on: Bool, curve: Animation)
  func setTopBarShowing(_ showing: Bool)
  /// Make the web view of `area` first responder. Returns whether focus is now on `area`.
  @discardableResult func setKeyboardFocus(_ area: FocusArea) -> Bool
  func toggleFullScreen()
  /// New Window: another browser window on the same session, showing a workspace no window
  /// shows (a new workspace when every one is shown).
  func openNewWindow()
  /// New Private Window (⇧⌘N in Classic): another browser window on a new private workspace.
  func openNewPrivateWindow()
  /// Close Window (⇧⌘W): the active browser window; the last one quits the app, as its close light does.
  func closeWindow()
  /// Another browser window than this one is open (mini-windows and panels aren't browser windows).
  var hasOtherBrowserWindow: Bool { get }
  /// This window was opened as a private window (New Private Window) and still shows the private workspace it was
  /// opened on.
  var isPrivateWindowOnItsWorkspace: Bool { get }
  /// Pop a tab out into / back from a mini-window.
  func setPoppedOut(_ tabID: UUID, _ poppedOut: Bool)
  /// A mini-window closes as its close light closes it: the page stays where it is, unseen, and the keyboard goes where
  /// that light sends it (the app a link came from, else the Dew window behind).
  func closeMiniWindow(_ tabID: UUID)
  /// M in a mini-window: its header's workspace list ("Keep in <workspace>" ⌄), for a link from another app.
  func showMiniWindowWorkspaceList(_ tabID: UUID)
  /// An address picked in ⌥⌘N's bar: opened as a link from another app (its site's workspace, in a mini-window).
  func openInMiniWindow(_ url: URL)
  /// An open page picked in ⌥⌘N's bar: shown in a mini-window (popped out), not copied.
  func openInMiniWindow(tabID: UUID)
  /// ⌥⌘N's bar, floating alone (`searchFromAnyApp` run from inside Dew: its command-bar row, or its keys over a mini-window).
  func showQuickSearch()

  // MARK: - Favorites (pages pinned above every shared-profile workspace's pages)
  /// The current workspace's favorites can be added and unpinned (any workspace but a private one, which only opens the
  /// shared set's; its own set when it has its own profile).
  var editsFavorites: Bool { get }
  /// Free places in the current workspace's set.
  var favoritePlacesLeft: Int { get }
  /// The current workspace's favorites' URLs, in order.
  var favoriteURLs: [URL] { get }
  /// The current workspace's favorites' ids, in order (the tiles' order).
  var favoriteIDs: [UUID] { get }
  /// Opens a favorite in the main pane, like a click on its tile.
  func goToFavorite(_ tabID: UUID)
  func isFavorite(_ tabID: UUID) -> Bool
  /// A link's mini-window shows the page it found already open where the link went (`MiniWindowState.alreadyOpen`).
  func previewsAlreadyOpenPage(_ tabID: UUID) -> Bool
  func canMakeFavorite(_ tabID: UUID) -> Bool
  func makeFavorite(_ tabID: UUID)
  func unfavorite(_ tabID: UUID)
  /// Pins the picker's choice (a matching open page, else a new favorite) and opens it.
  func addFavorite(_ choice: FavoriteChoice)
  /// History, best first, for the picker's "Your most visited".
  var favoritePickerHistory: [HistoryEntry] { get }
  /// "Customize Buttons": the top bar and the title bar turn editable in place ("Your buttons").
  func customizeButtons()
  /// The person's buttons and icons: Settings › General › Look's Reset buttons and Reset icons show while they differ
  /// from Dew's own (Settings' search finds those rows only then).
  var buttonLayout: ButtonLayout { get }
  /// App-level undo stack (reopen closed tabs, undo moves…).
  func undo()
  /// Goes up with every undoable action registered and every undo (`UndoStack.changeCount`). A batch passes `stackUndo`
  /// only once this moved since it began, so its first step that registers one starts the batch.
  var undoChangeCount: Int { get }
  /// The page marked as done last comes back (its step of the undo stack, wherever it is, with its batch); what was
  /// done since stays done. Nothing when no closed page is left to undo.
  func reopenClosedPage()
  /// A closed page picked from Recent Pages comes back where it was and is shown (`BrowserActions.restoreClosedPage`).
  /// False when it can't: the caller opens its address instead, as before.
  func reopenClosedTab(_ tabID: UUID) -> Bool
  func showToast(_ toast: ToastRequest)
  /// `showToast` once the current event is handled: for a toast that comes with a shell motion (focus mode), so its
  /// post doesn't lay out the window a second time inside the motion's first frame (shell-perf).
  func showToastSoon(_ toast: ToastRequest)
  /// Removes a live toast (`showToast` ignores a request whose id is still on screen).
  func dismissToast(id: String)
  func terminateApp()

  // MARK: - Preferences owned by the app

  func boolPreference(_ key: AppPreference) -> Bool
  func setBoolPreference(_ key: AppPreference, _ value: Bool)
  var colorScheme: ColorSchemeSetting { get set }
  /// The Custom theme's colors (default: `CustomTheme.default`, unsaved).
  var customTheme: CustomTheme { get set }
  /// Shows the theme picker over the window, switching to the Custom theme (default: nothing).
  func showThemePicker()
  /// Shows the theme picker for a workspace's own colors (`Workspace.theme`), leaving the app's theme as it is
  /// (default: nothing).
  func showWorkspaceThemePicker(_ workspaceID: UUID)
  /// An incognito workspace is current: its window keeps its own dark look, so the theme isn't changed from it (the
  /// picker shows `ThemePickerView.incognitoMessage`; `colorScheme` and `customTheme` take no writes). Default: false.
  var themeLockedByIncognito: Bool { get }
  /// The account has Classic sidebar's switch (`Preferences.classicSidebarShown`; default: it has).
  var showsClassicSidebar: Bool { get }
  /// Developer mode (`DeveloperMode`; defaults below: none).
  var showsDeveloperMode: Bool { get }
  /// Websites › "Sign-in prompts" exists: the engine has FedCM (Chromium patch 0055, `BrowserEngine.supportsSignInPrompts`;
  /// default below: no).
  var showsSignInPrompts: Bool { get }
  /// Where General › "Nightly updates" is kept (`NightlyUpdates`), nil in a copy without a beta feed, where the switch
  /// doesn't exist (default below: the Mac's settings when this build carries one).
  var nightlyUpdatesDefaults: UserDefaults? { get }
  var developerMode: Bool { get }
  var activePageRunsWithoutDew: Bool { get }
  var activePageIsChromium: Bool { get }
  func performDeveloperAction(_ action: DeveloperAction)
  /// Task Manager's window: opened, or brought to the front.
  func showTaskManager()
  /// Developer mode's Speed (`Preferences.developerSpeedFactor`), and setting it (a choice, or the Developer menu's
  /// slider).
  var developerSpeedFactor: Double { get }
  func setDeveloperSpeedFactor(_ factor: Double)
  /// Speed slows the whole clock (`Preferences.developerSlowsWholeClock`), and setting it (its checkbox).
  var developerSlowsWholeClock: Bool { get }
  func setDeveloperSlowsWholeClock(_ on: Bool)
  var notificationSetting: WebNotificationSetting { get set }
  /// Where the sidebar sits in every window (`SidebarPlacement`; app-wide, this Mac's only).
  var sidebarPlacement: SidebarPlacement { get set }
  /// Vertical spacing of page rows in the sidebar (`SidebarSpacing`; app-wide, this Mac's only). Setting it resizes open windows at once.
  var sidebarSpacing: SidebarSpacing { get set }
  /// How big Dew's own text is (`TextSize`; app-wide, this Mac's only). Setting it resizes open windows at once.
  var textSize: TextSize { get set }
  /// Settings › General › Look "App icon": Dew's icon in the Dock (`AppIconController`; this Mac's own). Setting it puts
  /// the pick on the Dock at once, as a click on its card does.
  var appIcon: AppIconChoice { get set }
  /// Settings › Advanced "High refresh rate" (`HighRefreshRate`).
  var highRefreshRate: HighRefreshRate { get }
  /// Changes "High refresh rate". True when pages follow it now; false when it takes a restart (an engine without
  /// Chromium patch 0027).
  @discardableResult
  func setHighRefreshRate(_ mode: HighRefreshRate) -> Bool
  /// Settings › Advanced "Unload after" (`PageUnloadDelay`): how long a page you left stays loaded (this Mac's own).
  var pageUnloadDelay: PageUnloadDelay { get set }
  /// Settings › Pages & Links "Open new pages at" (`NewPagePosition`): top or bottom of the list.
  var newPagePosition: NewPagePosition { get set }
  /// "Favorite rows" (`Preferences.favoriteRows`): how many rows of favorites a set may fill. Only Dew Agent changes it.
  var favoriteRows: Int { get set }
  /// Settings › Pages & Links "When switching workspaces" (`WorkspaceSwitchLanding`): last visited page or new page.
  var workspaceSwitchLanding: WorkspaceSwitchLanding { get set }
  /// The person raised "Favorite rows" here (Dew Agent's card, `dew settings`; never sync): the sidebar's grid shows the
  /// new rows' room for a moment.
  func favoriteRowsRaised(from: Int, to: Int)
  /// "File download location": the folder downloads go to, or `nil` for "Ask me first".
  var downloadsFolder: URL? { get set }
  /// "Preferred Language": the language pages are translated to.
  var preferredLanguage: String { get set }
  /// Page languages (ISO 639 codes) the translator no longer offers for by itself ("Don't show for <Language>").
  var languagesWithTranslationDisabled: [String] { get set }
  /// Preferences › External links "Apps pages open without asking": bundle ids of the apps "Always allow opening
  /// <App>" was ticked for.
  var appsOpenedWithoutAsking: [String] { get set }
  /// The system's default web browser (Preferences › External links).
  var defaultBrowserStatus: DefaultBrowserStatus { get }
  /// Preferences › External links: the "always open in" rules (`LinkRule`), in order, and how links from other apps
  /// preview (`LinkPreviewMode`). Defaults: none, and always.
  var linkRules: [LinkRule] { get }
  var linkPreviewMode: LinkPreviewMode { get set }
  /// Adds a rule, or puts it in the place of the one with the same match and text.
  func saveLinkRule(_ rule: LinkRule)
  /// Saves an edited rule in its place.
  func updateLinkRule(_ rule: LinkRule)
  func removeLinkRule(id: UUID)
  /// Settings › Tweaks and the tweak commands: the library whose tweaks they show and change (`BrowserLibrary+Tweaks`).
  /// Default: none.
  var tweakLibrary: BrowserLibrary? { get }
  /// Shelves (`BrowserLibrary+Shelves`): the library whose shelves the Save commands and the
  /// Shelves modal show and change. Default: none.
  var shelfLibrary: BrowserLibrary? { get }
  /// Takes these off Shelves (`BrowserLibrary.removeShelfItems`), with an Undo toast (`toastTitle`, `subtitle`) that puts
  /// them back; ⌘Z too, and Edit ▸ Undo ("Undo \(menuName)"). `restored` runs once Undo put them back.
  func removeFromShelves(_ ids: [String], toastTitle: String, menuName: String, subtitle: String?, restored: @escaping @MainActor () -> Void)
  /// The shelf picker's pick (`BrowserLibrary.movePages`): the pages to `folderID` and only there. When that took copies
  /// off other places, a "Moved to <placeName>" toast with Undo (which also takes `folderID` away when the pick made it,
  /// `madeShelf`, and it's left empty).
  func moveOnShelves(_ pages: [ShelfPickerRequest.Page], to folderID: String, placeName: String, madeShelf: Bool)
  /// Shelves' rename of a page row (`BrowserLibrary.renameShelfPage`), the page's own title looked up for an empty name.
  func renameShelfPage(_ id: String, to title: String)
  /// Shelves' Open: the shelf's pages as a folder in the current workspace (`BrowserActions.openShelf`). False when
  /// there's nothing to open.
  @discardableResult func openShelf(_ shelfID: String) -> Bool
  /// Export bookmarks (`ShelfExport`): a save panel, then the file written off the main actor and a toast with its count.
  func exportShelves()
  /// "Hide something on this page": hiding mode over the tab's page (the app's agent picker, hiding).
  func startHidePick(_ tabID: UUID)
  /// An AI command (`CommandTweakStep.ask`): its prompt sent to Dew Agent with the page (`tabID`'s), placeholders filled.
  func runAICommand(_ prompt: String, tabID: UUID?)
  /// Lazy Search's Ask Dew row: the typed text as a question about `tabID`'s page (the one in front when nil), as typed
  /// (no placeholders); `byAgent` when another agent typed it or chose the row; `notTyped` when the person didn't type it
  /// all (what the bar opened with, then added to: a job it plans waits for Start). False when it's refused here (Ask
  /// Dew Agent off, signed out, a private page, Dew Agent still working on another question), having said why: the bar stays
  /// open with the text.
  func askDewFromSearch(_ text: String, tabID: UUID?, byAgent: Bool, notTyped: Bool) -> Bool
  /// Lazy Search's Help row (or the Ask Dew row, on how to do something): Dew Agent's Help mode with the typed text asked,
  /// as `askDewFromSearch` asks (whose it is, refused while a chat works, false when refused).
  func askHelpFromSearch(_ text: String, byAgent: Bool, notTyped: Bool) -> Bool
  /// A setting's row, chosen: changes it (the person's own act, as in Settings; never another agent's, `AgentInput`),
  /// with a toast that undoes it, kept in Help's list of changes so Dew Agent can undo it too.
  func changeSettingFromSearch(key: String, to value: String)
  /// Asks macOS to make Dew the default browser (the system confirms); true once it is.
  func makeDefaultBrowser() async -> Bool

  // MARK: - Optional (defaults provided)

  /// Favicon image for a favicon/image URL (cached by the app). `nil` → the row shows its fallback glyph.
  func image(for url: URL) async -> NSImage?
  /// Called when a modal is presented or dismissed: the app should make the window first responder while a modal is
  /// up and return focus to the page afterwards, and ignore page mouse-moves.
  func modalPresentationDidChange(isPresented: Bool)
  /// A modal presented from the key mini-window shows in this browser window: it comes forward and becomes key, while
  /// Dew is the active app (`ModalCenter.bringBrowserWindowForward`).
  func bringWindowForwardFromMiniWindow()
  /// That modal was canceled: `tabID`'s mini-window, if still open, comes back in front and key (`ModalCenter.returnToMiniWindow`).
  func returnToMiniWindow(_ tabID: UUID)
  /// The profiles (`BrowserProfile`), Personal first.
  var profiles: [BrowserProfile] { get }
  /// Websites with stored data in a profile (`nil` = Personal, the shared one).
  func websiteDataInventory(profileID: UUID?) async -> WebsiteDataInventory
  @discardableResult
  func clearWebsiteData(domains: [String]?, profileID: UUID?) async -> WebsiteDataClearResult
  func clearAllCookies()
  func clearHistory()
  /// History's Remove: these addresses leave history, with an Undo toast counting `pages` (History's rows; a row can
  /// stand for look-alike addresses) and naming the page by `title` when it's one; `restored` runs once Undo put them
  /// back.
  func removeHistory(urls: [URL], pages: Int, title: String?, restored: @escaping @MainActor () -> Void)
  func toggleExtensionPopup(_ extensionID: String)
  func importUnpackedExtension()
  func copyToPasteboard(_ string: String)
  /// A password or card number on the clipboard (`SecretClipboard.copy`): this Mac only, concealed and transient, so
  /// clipboard managers don't keep it, Universal Clipboard doesn't send it, and Paste and Go doesn't offer it; cleared
  /// 90 seconds later if nothing was copied since (`SecretClipboardClear`).
  func copySecretToPasteboard(_ string: String)
  /// The clipboard's text, if any ("Paste link as new page").
  func pasteboardString() -> String?
  /// The clipboard's change count while it holds text or a link that isn't marked concealed (a password manager's copy),
  /// else nil. Reads only what kind of thing is there, not the thing: Paste and Go offers its row without reading the
  /// clipboard (no paste prompt from macOS until it's picked), and never offers a secret (`SecretClipboard`).
  func pasteboardTextChangeCount() -> Int?
  /// Opens the system share sheet / Mail etc. for pages (backend-free part of sharing).
  func openURLExternally(_ url: URL)
  /// Summarize / reword / translate / Dew Agent (Dew backend features).
  func performAIAction(_ action: AIAction, tabID: UUID?)
  /// Lazy Search Reword filter: rewrite the page with a Dew Agent prompt (backend).
  func rewordPage(_ tabID: UUID?, prompt: String)
  /// `chrome.omnibox.onInputChanged` of an extension (typed after "{keyword} " in Lazy Search).
  func omniboxSuggestions(extensionID: String, text: String) async -> OmniboxResult
  /// Hindsight: History searches what it kept, Settings turns it on and off. Nil where there's
  /// none (previews, tests without it).
  var hindsight: (any HindsightControlling)? { get }
  /// `chrome.omnibox.onInputEntered` (`currentTab` = Replace, else a new foreground tab; `inSide` = split screen).
  func omniboxInputEntered(extensionID: String, text: String, currentTab: Bool, inSide: Bool)
  /// Features that need the Dew backend (account, sync, sharing, upgrade…).
  func performBackendAction(_ action: BackendAction)
  /// Downloads running now (paused ones too): another account's data opening stops them.
  var activeDownloadCount: Int { get }
  /// Dew Agent's chats with a run going (`BrowserLibrary.dewAgentRunningThreadCount`): "Quitting Dew?" says they stop.
  var dewAgentRunningChatCount: Int { get }
  /// With "Continue agents after restarts" on, what quitting does to the agents working now (`AgentsAtRestart`); nil
  /// with it off ("Quitting Dew?" then says Dew Agent's chats stop, as before).
  var agentsAtRestart: AgentsAtRestart? { get }
  /// Help › Restart walkthrough: the tour again, in the Playground.
  func startWalkthrough()
  /// "Skip tour".
  func endWalkthrough()
  /// This build has notes of recent updates to show (a published build; default: none).
  var hasWhatsNew: Bool { get }
  /// Shows them, as What's New in the app menu does (default: nothing).
  func showWhatsNew()
  /// "Hide tip": the hint on screen goes, as its "Got it!" would take it.
  func hideTip()
  /// A hint or the tour's card is on screen ("Hide tip" has something to hide).
  var isShowingTip: Bool { get }
  /// A `window.open` popup shown in the `.popup` modal: close it, or adopt it as a split-screen tab / mini-window.
  func handlePopup(_ popupID: UUID, action: PopupAction)
  /// The override key (fn/⌃) was pressed/released: mirror into `AppFocusState.overrideMode` (whose sidebar peek asks
  /// `CommandEnvironment.overrideGivesDewTheKeys`) and the dim overlay.
  func overrideModeDidChange(_ on: Bool)
  /// An app modal (page prompt, confirmation, popup) is showing: app shortcuts are off like for any modal.
  var isShowingUIModal: Bool { get }
  /// The mini-window showing `tabID` asks something over its page ("Open subpage?"): its shortcuts are off.
  func isMiniWindowPrompting(_ tabID: UUID) -> Bool
  /// The `window.open` popup shown in the app's popup modal, if any (the popup mapping applies: D / ⇧→ / ⌥O).
  var popupModalTabID: UUID? { get }
  /// That popup is a Peek (a link shown over its page): Esc closes it too, and it can be kept as a page.
  var popupModalIsPeek: Bool { get }
  /// A sign-in popup's page (a popup that isn't a Peek) can be inspected: its DevTools is a window of its own
  /// (`BrowserEngine.keepsDevToolsInOwnWindow`; default below: no, ⌥⌘I and ⌥⌘J find no page).
  var inspectsSignInPopups: Bool { get }
  /// The address that popup shows ("<Site> is using ⌘K" over a Peek names the Peek's site, not the page under it).
  var popupModalURL: URL? { get }
  /// The Peek on top in the key window, also while the command bar is open over it (`popupModalTabID` stands down
  /// then): its page's address and title. Copy page link copies its link, not the page under it.
  var peekInFront: (url: URL?, title: String)? { get }
  /// ⌘F over a Peek: its find bar.
  func startFindInPeek()
  /// The Peek's find bar is open (Esc in its field closes the bar, not the Peek).
  var peekIsFinding: Bool { get }
}

/// `keepAsPage`: a Peek only (⌥→, ⌘O in Classic), it becomes a subpage of its page.
public enum PopupAction: Sendable { case close, sendToSplitScreen, sendToMiniWindow, keepAsPage }

/// Suggestions an omnibox extension returned (`suggest(...)` results + `setDefaultSuggestion` description).
public struct OmniboxResult: Sendable, Hashable {
  public struct Suggestion: Sendable, Hashable {
    public var content: String
    public var description: String
    public init(content: String, description: String) { self.content = content; self.description = description }
  }
  public var defaultDescription: String?
  public var suggestions: [Suggestion]
  public init(defaultDescription: String? = nil, suggestions: [Suggestion] = []) {
    self.defaultDescription = defaultDescription; self.suggestions = suggestions
  }
}

public enum ZoomAction: Sendable { case zoomIn, zoomOut, textIn, textOut, reset }

public enum AIAction: String, Sendable {
  case summarize, reword, translate, toggleAssistant, toggleVoiceRecording
  /// Dew Agent in Help mode (Help's "Ask how to do anything", the command bar's "How do I…").
  case askHelp
  /// Set Up with Dew: a chat that lays out the whole browser, applied once the person checks it.
  case setUp
}

/// Who opens links from other apps.
public enum DefaultBrowserStatus: Sendable, Equatable {
  /// Dew is the default browser.
  case dew
  /// A link router ("Choosy", "Velja"…) is: it can hand links to Dew, so the external-link settings apply.
  case linkRouter
  case other

  public var isDew: Bool { self == .dew }
  /// External-link settings can take effect.
  public var routesLinksToDew: Bool { self != .other }
}

public enum BackendAction: String, Sendable {
  case checkForUpdates, logOut, resetAccount, resetNudges
}

public extension CommandContext {
  /// Focus mode on or off on its own curve (slowSmooth).
  func setFocusMode(_ on: Bool) { setFocusMode(on, curve: .slowSmooth) }

  /// With the address in a docked sidebar, its collapse button doubles as Focus.
  /// A second press, including from a sidebar revealed on hover, restores the dock.
  /// On the sidebar toggle's own curve (fastSnap), not Focus's: the sidebar slides as it does with the address on top.
  func toggleSidebarFocusIfNeeded() -> Bool {
    guard sidebarAddressSelected else { return false }
    let state = chrome
    guard !state.isSmallWindow else { return false }
    if state.focusMode {
      setFocusMode(false, curve: .fastSnap)
      if chrome.leftPanelFloating { setLeftPanel(showing: true, floating: false) }
    } else if state.leftPanelShowing && !state.leftPanelFloating {
      setFocusMode(true, curve: .fastSnap)
    } else {
      return false
    }
    return true
  }

  var sidebarAddressSelected: Bool {
    !sidebarPlacement.isHorizontal && boolPreference(.addressBarInSidebar)
  }
  /// Stoplight island only applies with the address in a right sidebar; elsewhere its switch is hidden, its value kept.
  var offersStoplightIsland: Bool { sidebarPlacement == .right && sidebarAddressSelected }

  func goToWorkspace(_ workspaceID: UUID, opensNewPage: Bool) { goToWorkspace(workspaceID) }
  func goToNextWorkspace(opensNewPage: Bool) { goToNextWorkspace() }
  func goToPreviousWorkspace(opensNewPage: Bool) { goToPreviousWorkspace() }
  func askBeforeClosing(_ tabIDs: [UUID], go: @escaping @MainActor () -> Void) { go() }
  func askBeforeClosingWorkspace(_ workspaceID: UUID, go: @escaping @MainActor () -> Void) { go() }
  func askBeforeMoving(_ tabIDs: [UUID], toWorkspace workspaceID: UUID, go: @escaping @MainActor () -> Void) { go() }
}

public extension CommandContext {
  func toggleTabInSideView(_ tabID: UUID) { toggleTabInSideView(tabID, stackUndo: false) }
  /// One step for them all: the first that moves starts it.
  func sendPagesAcross(_ tabIDs: [UUID], toSide: Bool) {
    let before = undoChangeCount
    for id in tabIDs where tab(id)?.isInSideView == !toSide {
      toggleTabInSideView(id, stackUndo: undoChangeCount > before)
    }
  }
}

public extension CommandContext {
  var numberedWorkspaceIDs: [UUID] { visibleWorkspaces.map(\.id) }
  var linkRules: [LinkRule] { [] }
  var linkPreviewMode: LinkPreviewMode {
    get { .always }
    set {}
  }
  func saveLinkRule(_ rule: LinkRule) {}
  func updateLinkRule(_ rule: LinkRule) {}
  func removeLinkRule(id: UUID) {}
  var tweakLibrary: BrowserLibrary? { nil }
  var shelfLibrary: BrowserLibrary? { nil }
  func removeFromShelves(_ ids: [String], toastTitle: String, menuName: String, subtitle: String?, restored: @escaping @MainActor () -> Void) {
    shelfLibrary?.removeShelfItems(ids)
  }
  /// No one to tell when Undo puts them back.
  func removeFromShelves(_ ids: [String], toastTitle: String, menuName: String, subtitle: String?) {
    removeFromShelves(ids, toastTitle: toastTitle, menuName: menuName, subtitle: subtitle, restored: {})
  }
  func moveOnShelves(_ pages: [ShelfPickerRequest.Page], to folderID: String, placeName: String, madeShelf: Bool) {
    shelfLibrary?.movePages(pages.map { ($0.url, $0.title) }, to: folderID, madeShelf: madeShelf)
  }
  func renameShelfPage(_ id: String, to title: String) {
    guard let library = shelfLibrary, let url = library.shelfItems[id]?.url else { return }
    library.renameShelfPage(url: url, to: title, ownTitle: nil)
  }
  @discardableResult func openShelf(_ shelfID: String) -> Bool { false }
  func exportShelves() {}
  func startHidePick(_ tabID: UUID) {}
  func runAICommand(_ prompt: String, tabID: UUID?) {}
  func askDewFromSearch(_ text: String, tabID: UUID?, byAgent: Bool, notTyped: Bool) -> Bool { false }
  func askHelpFromSearch(_ text: String, byAgent: Bool, notTyped: Bool) -> Bool { false }
  func changeSettingFromSearch(key: String, to value: String) {}
}

public extension CommandContext {
  func dismissToast(id: String) {}
  func showToastSoon(_ toast: ToastRequest) { showToast(toast) }
  func openNewPrivateWindow() {}
  var hasOtherBrowserWindow: Bool { false }
  var isPrivateWindowOnItsWorkspace: Bool { false }
}

/// The Custom theme (`ColorSchemeSetting.custom`) and its picker. The app keeps the theme in its preferences and shows the
/// picker over its window; elsewhere (previews, tests) nothing happens.
public extension CommandContext {
  var customTheme: CustomTheme {
    get { .default }
    set {}
  }

  /// Shows the theme picker (on Magic's HSLuv rails) over the window, switching to the Custom theme.
  func showThemePicker() {}

  func showWorkspaceThemePicker(_ workspaceID: UUID) {}

  var themeLockedByIncognito: Bool { false }
  var showsClassicSidebar: Bool { true }
  var nightlyUpdatesDefaults: UserDefaults? { NightlyUpdates.isAvailable() ? .standard : nil }
}

/// Developer mode (`DeveloperMode`): QA tools in the Developer menu and the command bar's Developer section. The app
/// keeps the switch and runs the tools; elsewhere (previews, tests) there are none.
public extension CommandContext {
  /// Settings shows the "Developer mode" switch (`Preferences.developerModeShown`).
  var showsDeveloperMode: Bool { false }
  /// No engine with FedCM here (previews, tests).
  var showsSignInPrompts: Bool { false }
  /// Developer mode is on (`Preferences.developerMode`): the Developer menu and section show.
  var developerMode: Bool { false }
  /// The page the tools act on (the key mini-window's, else the focused pane's) runs without Dew's page scripts
  /// (`BrowserHandle.runsWithoutDew`).
  var activePageRunsWithoutDew: Bool { false }
  /// The page the tools act on is a Chromium page (the tools that read the engine need one).
  var activePageIsChromium: Bool { false }
  func performDeveloperAction(_ action: DeveloperAction) {}
  func showTaskManager() {}
  /// Developer mode's Speed (`DeveloperSpeed`), Normal and slowing the whole clock elsewhere.
  var developerSpeedFactor: Double { 1 }
  func setDeveloperSpeedFactor(_ factor: Double) {}
  var developerSlowsWholeClock: Bool { true }
  func setDeveloperSlowsWholeClock(_ on: Bool) {}
}

public extension CommandContext {
  /// Speed as a choice: the one its factor is exactly, nil between two (the slider's).
  var developerSpeed: DeveloperSpeed? { DeveloperSpeed.matching(developerSpeedFactor) }
  /// Speed at `speed`, slowing the whole clock or only Dew's moves (a spec's setup, a self-test's).
  func setDeveloperSpeed(_ speed: DeveloperSpeed, wholeClock: Bool = true) {
    setDeveloperSlowsWholeClock(wholeClock)
    setDeveloperSpeedFactor(speed.lengthFactor)
  }
}

public extension CommandContext {
  /// One of Dew's own pages (`DewPage`): the one open in this workspace, if there is one, else a new page at the end.
  func openDewPage(_ page: DewPage) {
    if let open = tabs.first(where: { DewPage.page($0.url) == page && $0.workspaceID == currentWorkspaceID }) {
      goToTab(open.id)
    } else {
      createTab(url: page.url, options: TabOpenOptions(createLast: true))
    }
  }
}

public extension CommandContext {
  var folders: [FolderSummary] { [] }
  func openFolder(_ folderID: UUID) {}
}

public extension CommandContext {
  func pageProfileChoices(_ tabIDs: [UUID]) -> [PageProfileChoice] { [] }
  func setPageProfile(_ profileID: UUID, tabIDs: [UUID]) {}
}

public extension CommandContext {
  /// New Folder: one holding the selected pages (a divider when they're all in one folder), else an empty one at the end
  /// of Main; its name ready to type.
  func newFolder() {}
  var canMakeNewFolder: Bool { true }
  /// Tidy: the workspace's loose pages put in order with Dew's plan, with one Undo.
  func tidyWorkspace(_ workspaceID: UUID) {}
  func openRecoveryCodePage() {}
  /// Without the app's model (previews, tests): the pages that aren't pinned.
  func clearablePageCount(inWorkspace workspaceID: UUID) -> Int {
    tabs(inWorkspace: workspaceID).filter { !$0.isPinned }.count
  }
  var canPutBackSetup: Bool { false }
  func putBackSetup() {}
}

public extension CommandContext {
  var editsFavorites: Bool { false }
  var favoritePlacesLeft: Int { 0 }
  var favoriteURLs: [URL] { [] }
  var favoriteIDs: [UUID] { [] }
  func goToFavorite(_ tabID: UUID) {}
  func favoriteRowsRaised(from: Int, to: Int) {}
  func isFavorite(_ tabID: UUID) -> Bool { false }
  func previewsAlreadyOpenPage(_ tabID: UUID) -> Bool { false }
  func canMakeFavorite(_ tabID: UUID) -> Bool { false }
  func makeFavorite(_ tabID: UUID) {}
  func unfavorite(_ tabID: UUID) {}
  func addFavorite(_ choice: FavoriteChoice) {}
  var favoritePickerHistory: [HistoryEntry] { [] }
  func customizeButtons() {}
  var buttonLayout: ButtonLayout { .standard }
}

public extension CommandContext {
  func image(for url: URL) async -> NSImage? { nil }
  func modalPresentationDidChange(isPresented: Bool) {}
  func bringWindowForwardFromMiniWindow() {}
  func returnToMiniWindow(_ tabID: UUID) {}
  var profiles: [BrowserProfile] { [.personal()] }
  func websiteDataInventory(profileID: UUID?) async -> WebsiteDataInventory { WebsiteDataInventory() }
  func clearWebsiteData(domains: [String]?, profileID: UUID?) async -> WebsiteDataClearResult { .failed }
  func clearAllCookies() {}
  func clearHistory() {}
  func removeHistory(urls: [URL], pages: Int, title: String?, restored: @escaping @MainActor () -> Void) {}
  func toggleExtensionPopup(_ extensionID: String) {}
  func importUnpackedExtension() {}
  func copyToPasteboard(_ string: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(string, forType: .string)
  }
  func copySecretToPasteboard(_ string: String) { SecretClipboard.copy(string) }
  func pasteboardString() -> String? { NSPasteboard.general.string(forType: .string) }
  func pasteboardTextChangeCount() -> Int? { SecretClipboard.offerableTextChangeCount(.general) }

  func openURLExternally(_ url: URL) { NSWorkspace.shared.open(url) }
  func performAIAction(_ action: AIAction, tabID: UUID?) {
    showToast(ToastRequest(title: "Dew Agent is not available yet", subtitle: "This feature needs the Dew backend.", icon: DewMark.symbol, sentiment: .negative))
  }
  func rewordPage(_ tabID: UUID?, prompt: String) { performAIAction(.reword, tabID: tabID) }
  func omniboxSuggestions(extensionID: String, text: String) async -> OmniboxResult { OmniboxResult() }
  var hindsight: (any HindsightControlling)? { nil }
  func omniboxInputEntered(extensionID: String, text: String, currentTab: Bool, inSide: Bool) {}
  func performBackendAction(_ action: BackendAction) {
    showToast(ToastRequest(title: "Not available yet", subtitle: "This feature needs the Dew backend.", icon: "icloud.slash", sentiment: .negative))
  }
  var activeDownloadCount: Int { 0 }
  var dewAgentRunningChatCount: Int { 0 }
  var agentsAtRestart: AgentsAtRestart? { nil }
  func startWalkthrough() {}
  func endWalkthrough() {}
  var hasWhatsNew: Bool { false }
  func showWhatsNew() {}
  func hideTip() {}
  var isShowingTip: Bool { false }
  func handlePopup(_ popupID: UUID, action: PopupAction) {}
  func overrideModeDidChange(_ on: Bool) {}
  var isShowingUIModal: Bool { false }
  func isMiniWindowPrompting(_ tabID: UUID) -> Bool { false }
  var popupModalTabID: UUID? { nil }
  var popupModalIsPeek: Bool { false }
  var inspectsSignInPopups: Bool { false }
  var popupModalURL: URL? { nil }
  var peekInFront: (url: URL?, title: String)? { nil }
  func startFindInPeek() {}
  var peekIsFinding: Bool { false }
  func navigate(tabID: UUID, to url: URL, commandBarPreloadUpgrade: Bool?) { navigate(tabID: tabID, to: url) }
}

public extension CommandContext {
  var currentWorkspace: WorkspaceSummary? { workspaces.first { $0.id == currentWorkspaceID } }
  var visibleWorkspaces: [WorkspaceSummary] { workspaces }
  var primaryTab: TabSummary? { primaryTabID.flatMap(tab) }
  var secondaryTab: TabSummary? { secondaryTabID.flatMap(tab) }
  /// The key mini-window's tab, else the tab of the focused area; with native UI
  /// focused, the main tab (or the split tab when only the split screen shows a page).
  var activeTabID: UUID? {
    if let miniWindowTabID { return miniWindowTabID }
    switch focusedArea {
    case .primary: return primaryTabID
    case .secondary: return secondaryTabID
    case .app: return primaryTabID ?? (chrome.rightPanelShowing && chrome.sideView == nil ? secondaryTabID : nil)
    }
  }
  /// The key mini-window's tab, else the main tab.
  var miniWindowOrPrimaryTabID: UUID? { miniWindowTabID ?? primaryTabID }
  var isSelectMode: Bool { !selectedTabIDs.isEmpty }
  func tabs(inWorkspace workspaceID: UUID) -> [TabSummary] { tabs.filter { $0.workspaceID == workspaceID } }
  func visiblePageIDs(inWorkspace workspaceID: UUID, side: Bool) -> [UUID] {
    tabs(inWorkspace: workspaceID).filter { $0.isInSideView == side }.map(\.id)
  }
  func tabFlags(inWorkspace workspaceID: UUID) -> [TabFlags] { tabs(inWorkspace: workspaceID).map(TabFlags.init) }
}
