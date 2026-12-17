import AppKit
import Foundation

/// In-memory `CommandContext` for previews, snapshots and unit tests. It keeps a small but coherent model (workspaces,
/// tabs, history) and records every action in `log`.
@MainActor
public final class PreviewCommandContext: CommandContext {
  /// Downloads running (Log out's and ⌘Q's cards say they'll stop).
  public var activeDownloadCount = 0
  public var workspaces: [WorkspaceSummary]
  public var archivedWorkspaces: [WorkspaceSummary] = []
  public var currentWorkspaceID: UUID?
  public var tabs: [TabSummary]
  public var recentlyClosedTabs: [TabSummary] = []
  public var primaryTabID: UUID?
  public var secondaryTabID: UUID?
  public var miniWindowTabID: UUID?
  public var selectedTabIDs: [UUID] = []
  public var hoveredTabID: UUID?
  public var focusedArea: FocusArea {
    get { commandPane ?? keyboardArea }
    set { keyboardArea = newValue }
  }
  private var keyboardArea: FocusArea = .primary
  public var commandPane: FocusArea?
  /// Tests close the split screen (or put another side view in its place) by setting it false.
  public var sidePageShown = true
  public var isEditableFocused = false
  public var focusedPageHost: String?
  public var chrome = ChromeState()
  public var history: [HistoryEntry] = [] {
    didSet { sortedHistory = history.sorted { $0.visitScore > $1.visitScore } }
  }
  private var sortedHistory: [HistoryEntry] = []
  public var visits: [HistoryVisitEntry] = []
  /// Hindsight, when a test gives it one (History's "In page text", Settings).
  public var hindsight: (any HindsightControlling)?
  private var lastRemovedHistory: ([HistoryVisitEntry], @MainActor () -> Void)?
  private var lastRemovedShelfItems: ([ShelfItem], @MainActor () -> Void)?
  public var activeExtensions: [ExtensionSummary] = []
  public var colorScheme: ColorSchemeSetting = .magic
  public var customTheme: CustomTheme = .default
  /// As the app: the current workspace is incognito.
  public var themeLockedByIncognito: Bool { workspaces.first { $0.id == currentWorkspaceID }?.isPrivate == true }
  /// How many times the theme picker was asked for (tests).
  public var themePickerRequests = 0
  public func showThemePicker() {
    colorScheme = .custom
    themePickerRequests += 1
  }
  /// The workspaces whose picker was asked for, in order (tests).
  public var workspaceThemePickerRequests: [UUID] = []
  public func showWorkspaceThemePicker(_ workspaceID: UUID) { workspaceThemePickerRequests.append(workspaceID) }
  public var notificationSetting: WebNotificationSetting = .all
  public var sidebarPlacement: SidebarPlacement = .left
  public var sidebarSpacing: SidebarSpacing = .default
  public var textSize: TextSize = .default
  public var appIcon: AppIconChoice = .dew
  public var highRefreshRate: HighRefreshRate = .pluggedIn
  public var pageUnloadDelay: PageUnloadDelay = .standard
  public var newPagePosition: NewPagePosition = .top
  public var favoriteRows = BrowserLibrary.defaultFavoriteRows
  public var workspaceSwitchLanding: WorkspaceSwitchLanding = .lastVisited
  /// What `setHighRefreshRate` answers (tests: an engine without patch 0027 answers false).
  public var highRefreshRateIsLive = true
  /// Developer mode (tests turn it on).
  public var developerMode = false
  public var showsDeveloperMode: Bool { developerMode }
  /// An engine with FedCM (tests turn it on): Websites › "Sign-in prompts" exists.
  public var signInPromptsAvailable = false
  public var buttonLayout = ButtonLayout.standard
  public var showsSignInPrompts: Bool { signInPromptsAvailable }
  /// Nightly updates' store: none (a copy without a beta feed) unless a test gives one.
  public var nightlyUpdatesDefaults: UserDefaults?
  public var activePageRunsWithoutDew = false
  public var activePageIsChromium = true
  public var developerActions: [DeveloperAction] = []
  public func performDeveloperAction(_ action: DeveloperAction) { developerActions.append(action) }
  public var taskManagerShown = 0
  public func showTaskManager() { taskManagerShown += 1 }
  public var developerSpeedFactor: Double = 1
  public func setDeveloperSpeedFactor(_ factor: Double) { developerSpeedFactor = factor }
  public var developerSlowsWholeClock = true
  public func setDeveloperSlowsWholeClock(_ on: Bool) { developerSlowsWholeClock = on }
  @discardableResult
  public func setHighRefreshRate(_ mode: HighRefreshRate) -> Bool {
    highRefreshRate = mode
    record("setHighRefreshRate(\(mode.rawValue))")
    return highRefreshRateIsLive
  }
  public var downloadsFolder: URL? = URL(fileURLWithPath: "/Users/preview/Downloads", isDirectory: true)
  public var defaultBrowserStatus: DefaultBrowserStatus = .dew
  public var preferredLanguage = "English (US)"
  public var languagesWithTranslationDisabled: [String] = []
  public var appsOpenedWithoutAsking: [String] = []
  /// "Always open in" rules (Settings › Pages & Links renders and tests), kept in the order they're added.
  public var linkRules: [LinkRule] = []
  public var linkPreviewMode: LinkPreviewMode = .always
  public func saveLinkRule(_ rule: LinkRule) { linkRules.append(rule); record("saveLinkRule(\(rule.text))") }
  public func updateLinkRule(_ rule: LinkRule) {
    if let i = linkRules.firstIndex(where: { $0.id == rule.id }) { linkRules[i] = rule }
    record("updateLinkRule(\(rule.text))")
  }
  public func removeLinkRule(id: UUID) { linkRules.removeAll { $0.id == id }; record("removeLinkRule(\(id))") }
  public func makeDefaultBrowser() async -> Bool { defaultBrowserStatus = .dew; record("makeDefaultBrowser"); return true }
  public var boolPreferences: [AppPreference: Bool] = [.enableAutoHideTopbar: true, .enableAnimations: true, .enableNudges: true]
  public var websiteData: [WebsiteDataRecord] = []
  public var images: [URL: NSImage] = [:]
  public var favoriteIDs: [UUID] = []
  /// Summaries of favorites (`tab(_:)` finds them; they're not among `tabs`, as in the app).
  public var favorites: [TabSummary] = []
  public private(set) var activeFavoriteID: UUID?

  /// Every action, e.g. `"closeTab(<id>)"`, `"toast:Link copied"`.
  public private(set) var log: [String] = []
  public private(set) var toasts: [ToastRequest] = []
  public private(set) var scripts: [(tabID: UUID, script: String)] = []
  public var terminated = false
  public var modalPresented = false

  public init(workspaces: [WorkspaceSummary] = [], tabs: [TabSummary] = [], currentWorkspaceID: UUID? = nil, primaryTabID: UUID? = nil) {
    self.workspaces = workspaces
    self.tabs = tabs
    self.currentWorkspaceID = currentWorkspaceID ?? workspaces.first?.id
    self.primaryTabID = primaryTabID
  }

  /// A populated sample (3 workspaces, a handful of tabs, history) for previews and snapshots.
  public static func sample() -> PreviewCommandContext {
    let work = WorkspaceSummary(title: "Work", icon: "💼", tabCount: 3, lastAccessed: Date())
    let personal = WorkspaceSummary(title: "Personal", icon: "🏠", tabCount: 2, lastAccessed: Date(timeIntervalSinceNow: -3600))
    let research = WorkspaceSummary(title: "Research", icon: "r.circle.fill", tabCount: 1, lastAccessed: Date(timeIntervalSinceNow: -86400))
    func tab(_ title: String, _ url: String, _ ws: WorkspaceSummary, accessed: TimeInterval, audio: Bool = false) -> TabSummary {
      TabSummary(workspaceID: ws.id, title: title, url: URL(string: url), faviconURL: FaviconURL.forPage(URL(string: url)!), isPlayingAudio: audio,
                 lastAccessed: Date(timeIntervalSinceNow: -accessed))
    }
    let tabs = [
      tab("GitHub", "https://github.com", work, accessed: 10),
      tab("Linear – Issues", "https://linear.app/team/issues", work, accessed: 600),
      tab("Figma", "https://figma.com/files", work, accessed: 7200),
      tab("YouTube – lo-fi beats", "https://youtube.com/watch?v=jfKfPfyJRdk", personal, accessed: 60, audio: true),
      tab("The Verge", "https://theverge.com", personal, accessed: 5000),
      tab("arXiv – Attention Is All You Need", "https://arxiv.org/abs/1706.03762", research, accessed: 90000),
    ]
    let context = PreviewCommandContext(workspaces: [work, personal, research], tabs: tabs, currentWorkspaceID: work.id, primaryTabID: tabs[0].id)
    context.history = [
      HistoryEntry(url: URL(string: "https://github.com")!, lastVisitTitle: "GitHub", visitScore: 4200, lastVisit: Date(), linkedTabIDs: [tabs[0].id]),
      HistoryEntry(url: URL(string: "https://news.ycombinator.com")!, lastVisitTitle: "Hacker News", visitScore: 3100, lastVisit: Date()),
      HistoryEntry(url: URL(string: "https://developer.apple.com/documentation/swiftui")!, lastVisitTitle: "SwiftUI | Apple Developer Documentation",
                   visitScore: 1800, lastVisit: Date()),
      HistoryEntry(url: URL(string: "https://www.google.com/search?q=swift+concurrency")!, lastVisitTitle: "swift concurrency - Google Search",
                   visitScore: 300, lastVisit: Date()),
    ]
    return context
  }

  private func record(_ entry: String) { log.append(entry) }

  // MARK: State

  public func tab(_ id: UUID) -> TabSummary? {
    tabs.first { $0.id == id } ?? recentlyClosedTabs.first { $0.id == id } ?? favorites.first { $0.id == id }
  }

  public func historyEntries() -> [HistoryEntry] { sortedHistory }
  public func historyVisits() -> [HistoryVisitEntry] { visits.sorted { $0.visitDate > $1.visitDate } }
  public func workspaceTopHits(_ workspaceID: UUID) -> [HistoryEntry] {
    let workspaceTabs = tabs(inWorkspace: workspaceID)
    let ids = Set(workspaceTabs.compactMap(\.historyEntryID))
    let urls = Set(workspaceTabs.filter { $0.historyEntryID == nil }.compactMap(\.url))
    return sortedHistory.filter { ids.contains($0.id) || (!urls.isEmpty && urls.contains($0.url)) }
  }

  // MARK: Pages

  @discardableResult public func createTab(url: URL, options: TabOpenOptions) -> UUID? {
    let tab = TabSummary(workspaceID: options.workspaceID ?? currentWorkspaceID, title: "", url: url, isInSideView: options.inSide,
                         parentID: options.parentID, lastAccessed: Date(), isFreshNewPage: BrowserTab.isNewPageAddress(url.absoluteString))
    tabs.append(tab)
    if options.switchToTab { if options.inSide { secondaryTabID = tab.id } else { primaryTabID = tab.id } }
    record("createTab(\(url.absoluteString),side:\(options.inSide),last:\(options.createLast))")
    return tab.id
  }

  public func navigate(tabID: UUID, to url: URL) {
    if let i = tabs.firstIndex(where: { $0.id == tabID }) { tabs[i].url = url; tabs[i].isFreshNewPage = false }
    record("navigate(\(tabID),\(url.absoluteString))")
  }

  @discardableResult public func newPage(inSide: Bool) -> UUID? {
    if let fresh = tabs.first(where: { $0.workspaceID == currentWorkspaceID && $0.isFreshNewPage && $0.isInSideView == inSide }) {
      let activeID = inSide ? secondaryTabID : primaryTabID
      if activeID != fresh.id || (inSide && !sidePageShown) { goToTab(fresh.id) }
      return fresh.id
    }
    record("newPage(side:\(inSide))")
    return createTab(url: BrowserTab.newPageURL, options: TabOpenOptions(inSide: inSide, createLast: true))
  }

  public func goToTab(_ tabID: UUID) {
    guard let tab = tab(tabID) else { return }
    currentWorkspaceID = tab.workspaceID
    // A Side page brought forward opens the split on it, as the app's does (`BrowserActions.goToTab`).
    if tab.isInSideView { secondaryTabID = tabID; sidePageShown = true } else { primaryTabID = tabID }
    record("goToTab(\(tabID))")
  }

  public func duplicateTab(_ tabID: UUID, inSide: Bool, switchToTab: Bool) { record("duplicateTab(\(tabID),side:\(inSide))") }
  public func duplicateTabHere(_ tabID: UUID, inSide: Bool) { record("duplicateTabHere(\(tabID),side:\(inSide))") }
  public func toggleTabInSideView(_ tabID: UUID, stackUndo: Bool) {
    if let i = tabs.firstIndex(where: { $0.id == tabID }) { tabs[i].isInSideView.toggle() }
    undoChangeCount += 1; stackFlags.append(stackUndo)
    record("toggleTabInSideView(\(tabID))")
  }

  public func closeTab(_ tabID: UUID, source: ActionOrigin, stackUndo: Bool, userInitiated: Bool, canUndo: Bool) {
    if let i = tabs.firstIndex(where: { $0.id == tabID }) {
      var tab = tabs.remove(at: i)
      tab.isPendingDeletion = true
      tab.timeDeleted = Date()
      recentlyClosedTabs.insert(tab, at: 0)
    }
    if primaryTabID == tabID { primaryTabID = nil }
    if secondaryTabID == tabID { secondaryTabID = nil }
    if canUndo { undoChangeCount += 1; stackFlags.append(stackUndo) }
    closeSources.append(source)
    record("closeTab(\(tabID))")
  }

  /// The source each `closeTab` was given, in order.
  public private(set) var closeSources: [ActionOrigin] = []
  /// Pages a link's mini-window shows as already open where it went (`previewsAlreadyOpenPage`).
  public var alreadyOpenPreviews: Set<UUID> = []
  public func previewsAlreadyOpenPage(_ tabID: UUID) -> Bool { alreadyOpenPreviews.contains(tabID) }
  /// Pages with unsaved changes: closing them asks first ("Leave site?"), recorded, then goes on as Leave would.
  public var unsavedPages: Set<UUID> = []
  public func askBeforeClosing(_ tabIDs: [UUID], go: @escaping @MainActor () -> Void) {
    if tabIDs.contains(where: unsavedPages.contains) { record("askBeforeClosing(\(tabIDs))") }
    go()
  }

  public func discardNewPage(_ tabID: UUID) {
    closeTab(tabID, source: .app, stackUndo: false, userInitiated: false, canUndo: false)
  }

  public func dropNewPageAfterSidePick(_ tabID: UUID, sideBefore: UUID?) { record("dropNewPageAfterSidePick(\(tabID))") }

  public func renameTab(_ tabID: UUID, title: String) {
    if let i = tabs.firstIndex(where: { $0.id == tabID }) {
      tabs[i].overriddenTitle = title.isEmpty ? nil : title
      tabs[i].pageName = tabs[i].overriddenTitle
    }
    record("renameTab(\(tabID),\(title))")
  }
  public func setTabPinned(_ tabIDs: [UUID], pinned: Bool) {
    for id in tabIDs { if let i = tabs.firstIndex(where: { $0.id == id }) { tabs[i].isPinned = pinned } }
    pagesActedOn += tabIDs
    record("setTabLocked(\(tabIDs.count),\(pinned))")
  }
  public func setKeepLoaded(_ tabID: UUID, _ on: Bool) {
    if let i = tabs.firstIndex(where: { $0.id == tabID }) { tabs[i].keepLoaded = on }
    record("setKeepLoaded(\(tabID),\(on))")
  }
  public func editPinnedURL(_ tabID: UUID, urlString: String) { record("editLockedURL(\(tabID),\(urlString))") }
  public func goBackToPinnedURL(_ tabIDs: [UUID]) { record("goBackToLockedURL(\(tabIDs))") }
  public func moveTab(_ tabID: UUID, toWorkspace workspaceID: UUID, stackUndo: Bool) {
    if let i = tabs.firstIndex(where: { $0.id == tabID }) { tabs[i].workspaceID = workspaceID }
    undoChangeCount += 1; stackFlags.append(stackUndo)
    record("moveTab(\(tabID),\(workspaceID))")
  }
  public func movePages(_ tabIDs: [UUID], up: Bool) { record("movePages(\(tabIDs), up: \(up))") }
  public func makeSubtab(_ tabID: UUID) { record("makeSubtab(\(tabID))") }
  public func removeSubtab(_ tabID: UUID) { record("removeSubtab(\(tabID))") }
  public var canMakeNewFolder = true
  public func newFolder() { record("newFolder") }
  public func tidyWorkspace(_ workspaceID: UUID) { record("tidyWorkspace(\(workspaceID))") }
  public func goToNextTab(primary: Bool) { record("goToNextTab(primary:\(primary))") }
  public func goToPreviousTab(primary: Bool) { record("goToPreviousTab(primary:\(primary))") }
  public func goToPreviousLastAccessedTab(from tabID: UUID) { record("goToPreviousLastAccessedTab") }
  public func goToNextLastAccessedTab(from tabID: UUID) { record("goToNextLastAccessedTab") }
  public func freeTabs(inWorkspaces workspaceIDs: [UUID]) { record("freeTabs(\(workspaceIDs.count))") }

  // MARK: Web content

  public func reload(_ tabID: UUID, ignoringCache: Bool) { record("reload(\(tabID),ignoringCache:\(ignoringCache))") }
  public func goBack(_ tabID: UUID) { record("goBack(\(tabID))") }
  public func goForward(_ tabID: UUID) { record("goForward(\(tabID))") }
  public func startFind(_ tabID: UUID) { record("startFind(\(tabID))") }
  public var pageWidthFitAvailable = false
  public func canFitPageWidth(_ tabID: UUID) -> Bool { pageWidthFitAvailable }
  public func fitPageWidth(_ tabID: UUID) { record("fitPageWidth(\(tabID))") }
  public func zoom(_ tabID: UUID, _ action: ZoomAction) { pagesActedOn.append(tabID); record("zoom(\(action))") }
  public func setAudioMuted(_ tabID: UUID, muted: Bool) {
    if let i = tabs.firstIndex(where: { $0.id == tabID }) { tabs[i].isAudioMuted = muted }
    record("setAudioMuted(\(tabID),\(muted))")
  }
  public func togglePictureInPicture(_ tabID: UUID) { record("togglePictureInPicture(\(tabID))") }
  public func showDevTools(_ tabID: UUID) { record("showDevTools(\(tabID))") }
  public func showDevToolsConsole(_ tabID: UUID) { record("showDevToolsConsole(\(tabID))") }
  public func startAgentPick(_ tabID: UUID) { record("startAgentPick(\(tabID))") }
  public func printPage(_ tabID: UUID) { record("printPage(\(tabID))") }
  public func runPageFocusScript(_ tabID: UUID, script: String, mainFrameOnly: Bool) {
    scripts.append((tabID, script))
    record("runPageFocusScript(\(tabID),mainFrameOnly:\(mainFrameOnly))")
  }

  // MARK: Workspaces

  @discardableResult public func createWorkspace(title: String, icon: String, isPrivate: Bool, switchTo: Bool) -> UUID? {
    let workspace = WorkspaceSummary(title: title, icon: icon, isPrivate: isPrivate, closesWhenEmpty: isPrivate, lastAccessed: Date())
    workspaces.append(workspace)
    if switchTo { currentWorkspaceID = workspace.id; primaryTabID = nil; secondaryTabID = nil }
    record("createWorkspace(\(title),private:\(isPrivate))")
    return workspace.id
  }
  public func leaveEmptyQuick() { record("leaveEmptyQuick") }
  @discardableResult public func openQuick() -> UUID? {
    let quick = workspaces.first(where: \.isQuick) ?? {
      let ws = WorkspaceSummary(id: Workspace.quickWorkspaceId, title: Workspace.quickTitle, icon: Workspace.quickIcon, isSpecial: true,
                                lastAccessed: Date(), isQuick: true)
      workspaces.append(ws)
      return ws
    }()
    currentWorkspaceID = quick.id
    record("openQuick")
    return newPage(inSide: false)
  }
  @discardableResult public func createPrivateWorkspace() -> UUID? {
    createWorkspace(title: "Ninja Notes", icon: "🥷", isPrivate: true, switchTo: true)
  }
  public func startEditingWorkspace(_ workspaceID: UUID, attribute: WorkspaceEditAttribute) { record("startEditingWorkspace(\(attribute))") }
  public var lastWorkspaceSwitchOpensNewPage: Bool?
  public func goToWorkspace(_ workspaceID: UUID) { goToWorkspace(workspaceID, opensNewPage: true) }
  public func goToWorkspace(_ workspaceID: UUID, opensNewPage: Bool) {
    lastWorkspaceSwitchOpensNewPage = opensNewPage
    currentWorkspaceID = workspaceID
    record("goToWorkspace(\(workspaceID))")
  }
  public var folders: [FolderSummary] = []
  public func openFolder(_ folderID: UUID) { record("openFolder(\(folderID))") }
  /// Tweaks (tests): the library user commands come from.
  public var tweakLibrary: BrowserLibrary?
  public var shelfLibrary: BrowserLibrary?
  /// The pages a call acted on whose log line doesn't name them (pin, zoom, Dew's AI actions), in order: tests check a
  /// command acted on the page it was given (`PageCommandsTests`).
  public private(set) var pagesActedOn: [UUID] = []
  public func exportShelves() { record("exportShelves") }
  public func runAICommand(_ prompt: String, tabID: UUID?) { record("runAICommand(\(prompt))") }
  /// Whether the app takes a question from Lazy Search (tests: false is a refusal, signed out or the like).
  public var acceptsDewAgentQuestions = true
  public func askDewFromSearch(_ text: String, tabID: UUID?, byAgent: Bool, notTyped: Bool) -> Bool {
    record("askDewFromSearch(\(text),tab:\(tabID.map { "\($0)" } ?? "nil")\(byAgent ? ",byAgent" : notTyped ? ",notTyped" : ""))")
    return acceptsDewAgentQuestions
  }
  public func askHelpFromSearch(_ text: String, byAgent: Bool, notTyped: Bool) -> Bool {
    record("askHelpFromSearch(\(text)\(byAgent ? ",byAgent" : ""))")
    return acceptsDewAgentQuestions
  }
  public func changeSettingFromSearch(key: String, to value: String) { record("changeSettingFromSearch(\(key),\(value))") }
  public func isFavorite(_ tabID: UUID) -> Bool { favorites.contains { $0.id == tabID } || madeFavorites.contains(tabID) }
  /// Pages that can be pinned as favorites (tests), and those pinned since.
  public var favoritable: Set<UUID> = []
  public private(set) var madeFavorites: [UUID] = []
  public func canMakeFavorite(_ tabID: UUID) -> Bool { favoritable.contains(tabID) && !isFavorite(tabID) }
  public func makeFavorite(_ tabID: UUID) { madeFavorites.append(tabID); record("pinAsApplet(\(tabID))") }
  public func unfavorite(_ tabID: UUID) { madeFavorites.removeAll { $0 == tabID }; record("unfavorite(\(tabID))") }
  public func goToFavorite(_ tabID: UUID) { activeFavoriteID = tabID; record("goToFavorite(\(tabID))") }
  public func favoriteRowsRaised(from: Int, to: Int) { record("favoriteRowsRaised(\(from), \(to))") }
  public func goToNextWorkspace() { goToNextWorkspace(opensNewPage: true) }
  public func goToNextWorkspace(opensNewPage: Bool) {
    lastWorkspaceSwitchOpensNewPage = opensNewPage
    record("goToNextWorkspace")
  }
  public func goToPreviousWorkspace() { goToPreviousWorkspace(opensNewPage: true) }
  public func goToPreviousWorkspace(opensNewPage: Bool) {
    lastWorkspaceSwitchOpensNewPage = opensNewPage
    record("goToPreviousWorkspace")
  }
  public func goToLastAccessedWorkspace() { record("goToLastAccessedWorkspace") }
  public func moveWorkspaceUp(_ workspaceID: UUID) { record("moveWorkspaceUp") }
  public func moveWorkspaceDown(_ workspaceID: UUID) { record("moveWorkspaceDown") }
  public func archiveWorkspace(_ workspaceID: UUID) {
    if let i = workspaces.firstIndex(where: { $0.id == workspaceID }) {
      var workspace = workspaces.remove(at: i)
      workspace.archivedAt = Date()
      archivedWorkspaces.insert(workspace, at: 0)
    }
    record("archiveWorkspace(\(workspaceID))")
  }
  public func unarchiveWorkspace(_ workspaceID: UUID) {
    if let i = archivedWorkspaces.firstIndex(where: { $0.id == workspaceID }) {
      var workspace = archivedWorkspaces.remove(at: i)
      workspace.archivedAt = nil
      workspaces.append(workspace)
    }
    record("unarchiveWorkspace(\(workspaceID))")
  }
  public func deleteWorkspace(_ workspaceID: UUID, undoable: Bool) {
    workspaces.removeAll { $0.id == workspaceID }
    archivedWorkspaces.removeAll { $0.id == workspaceID }
    record("deleteWorkspace(\(workspaceID))")
  }
  public func clearWorkspace(_ workspaceID: UUID) { record("clearWorkspace(\(workspaceID))") }

  // MARK: Chrome

  public func setLeftPanel(showing: Bool, floating: Bool) {
    chrome.leftPanelShowing = showing
    chrome.leftPanelFloating = floating
    record("setLeftPanel(showing:\(showing),floating:\(floating))")
  }
  public func toggleSplitScreen() { chrome.rightPanelShowing.toggle(); record("toggleSplitScreen") }
  public func toggleSideView(_ kind: SideViewKind) {
    if chrome.sideView == kind && chrome.rightPanelShowing { chrome.rightPanelShowing = false } else { chrome.sideView = kind; chrome.rightPanelShowing = true }
    record("toggleSideView(\(kind))")
  }
  private var focusModeCache: Bool?
  /// Emulates `AppFocusState.setFocusMode` (sidebar cache/hide/restore, top bar hidden on exit).
  public func setFocusMode(_ on: Bool, curve: Animation) {
    guard chrome.focusMode != on else { return }
    chrome.focusMode = on
    if on {
      focusModeCache = chrome.leftPanelShowing && !chrome.leftPanelFloating
      chrome.leftPanelShowing = false
      chrome.leftPanelFloating = true
    } else {
      let cache = focusModeCache ?? false
      focusModeCache = nil
      chrome.leftPanelFloating = !cache
      chrome.leftPanelShowing = cache
      chrome.topBarShowing = false
    }
    record(curve == .slowSmooth ? "setFocusMode(\(on))" : "setFocusMode(\(on), \(curve == .fastSnap ? "fastSnap" : "curve"))")
  }
  public func setTopBarShowing(_ showing: Bool) { chrome.topBarShowing = showing; record("setTopBarShowing(\(showing))") }
  @discardableResult public func setKeyboardFocus(_ area: FocusArea) -> Bool {
    focusedArea = area
    record("setKeyboardFocus(\(area))")
    return true
  }
  public func toggleFullScreen() { record("toggleFullScreen") }
  public func openNewWindow() { record("openNewWindow") }
  public func openNewPrivateWindow() { record("openNewPrivateWindow") }
  public func closeWindow() { record("closeWindow") }
  public var hasOtherBrowserWindow = false
  public var isPrivateWindowOnItsWorkspace = false
  public func setPoppedOut(_ tabID: UUID, _ poppedOut: Bool) {
    if let i = tabs.firstIndex(where: { $0.id == tabID }) { tabs[i].isPoppedOut = poppedOut }
    record("setPoppedOut(\(tabID),\(poppedOut))")
  }
  public func closeMiniWindow(_ tabID: UUID) {
    if let i = tabs.firstIndex(where: { $0.id == tabID }) { tabs[i].isPoppedOut = false }
    record("closeMiniWindow(\(tabID))")
  }
  public func showMiniWindowWorkspaceList(_ tabID: UUID) { record("showMiniWindowWorkspaceList(\(tabID))") }
  public func openInMiniWindow(_ url: URL) { record("openInMiniWindow(\(url.absoluteString))") }
  public func openInMiniWindow(tabID: UUID) { record("openInMiniWindow(tab: \(tabID))") }
  public func showQuickSearch() { record("showQuickSearch") }
  public func undo() { undoChangeCount += 1; record("undo") }
  /// Counts the closes and moves that would register an Undo; `stackFlags` is what each was passed.
  public private(set) var undoChangeCount = 0
  public private(set) var stackFlags: [Bool] = []
  public func reopenClosedPage() { record("reopenClosedPage") }
  /// Closed pages that can't come back where they were (closed without an Undo): `reopenClosedTab` answers false.
  public var unrestorableTabIDs: Set<UUID> = []
  public func reopenClosedTab(_ tabID: UUID) -> Bool {
    guard !unrestorableTabIDs.contains(tabID), let i = recentlyClosedTabs.firstIndex(where: { $0.id == tabID }) else { return false }
    var tab = recentlyClosedTabs.remove(at: i)
    tab.isPendingDeletion = false
    tabs.append(tab)
    record("reopenClosedTab(\(tabID))")
    return true
  }
  public func showToast(_ toast: ToastRequest) { toasts.append(toast); record("toast:\(toast.title)") }
  public func terminateApp() { terminated = true; record("terminateApp") }

  // MARK: Preferences

  public func boolPreference(_ key: AppPreference) -> Bool { boolPreferences[key] ?? false }
  public func setBoolPreference(_ key: AppPreference, _ value: Bool) { boolPreferences[key] = value; record("setBoolPreference(\(key),\(value))") }

  // MARK: Optional

  public func image(for url: URL) async -> NSImage? { images[url] }
  public func modalPresentationDidChange(isPresented: Bool) { modalPresented = isPresented; record("modalPresented(\(isPresented))") }
  public func bringWindowForwardFromMiniWindow() { miniWindowTabID = nil; record("bringWindowForward") }
  public func returnToMiniWindow(_ tabID: UUID) { miniWindowTabID = tabID; record("returnToMiniWindow(\(tabID))") }
  public func websiteDataInventory(profileID: UUID?) async -> WebsiteDataInventory {
    WebsiteDataInventory(records: profileID == nil ? websiteData : [], includesSiteStorage: true)
  }
  public func clearWebsiteData(domains: [String]?, profileID: UUID?) async -> WebsiteDataClearResult {
    if let domains { websiteData.removeAll { domains.contains($0.domain) } } else { websiteData = [] }
    record("clearWebsiteData(\(domains?.count ?? -1))")
    return .cleared
  }
  public func clearAllCookies() { record("clearAllCookies") }
  public func clearHistory() { history = []; visits = []; record("clearHistory") }
  public func removeHistory(urls: [URL], pages: Int, title: String?, restored: @escaping @MainActor () -> Void) {
    let removed = visits.filter { urls.contains($0.url) }
    visits.removeAll { urls.contains($0.url) }
    lastRemovedHistory = (removed, restored)
    record("removeHistory(\(urls.count))")
  }
  /// Undo of the last `removeHistory` (its toast's Undo).
  public func undoRemoveHistory() {
    guard let (removed, restored) = lastRemovedHistory else { return }
    visits += removed
    lastRemovedHistory = nil
    restored()
  }
  public func removeFromShelves(_ ids: [String], toastTitle: String, menuName: String, subtitle: String?, restored: @escaping @MainActor () -> Void) {
    lastRemovedShelfItems = (shelfLibrary?.removeShelfItems(ids) ?? [], restored)
    record("removeFromShelves(\(ids.count))")
  }
  /// Undo of the last `removeFromShelves` (its toast's Undo).
  public func undoRemoveFromShelves() {
    guard let (removed, restored) = lastRemovedShelfItems else { return }
    shelfLibrary?.restoreRemovedShelfItems(removed)
    lastRemovedShelfItems = nil
    restored()
  }
  public func toggleExtensionPopup(_ extensionID: String) { record("toggleExtensionPopup(\(extensionID))") }
  public func importUnpackedExtension() { record("importUnpackedExtension") }
  public func copyToPasteboard(_ string: String) { record("copy:\(string)"); pasteboard = string; pasteboardConcealed = false }
  /// Records no secret, only that one was copied.
  public func copySecretToPasteboard(_ string: String) {
    record("copySecret")
    pasteboard = string
    pasteboardConcealed = true
    pasteboardChangeCount += 1
  }
  /// The fake clipboard's text is marked concealed (a password manager's copy).
  public var pasteboardConcealed = false
  /// What the fake clipboard holds (`copyToPasteboard` sets it).
  public var pasteboard: String?
  public func pasteboardString() -> String? { pasteboard }
  /// Bumped by tests to say something new was copied.
  public var pasteboardChangeCount = 1
  public func pasteboardTextChangeCount() -> Int? { pasteboard == nil || pasteboardConcealed ? nil : pasteboardChangeCount }
  public func openURLExternally(_ url: URL) { record("openExternally(\(url.absoluteString))") }
  public func performAIAction(_ action: AIAction, tabID: UUID?) { pagesActedOn += tabID.map { [$0] } ?? []; record("ai(\(action.rawValue))") }
  public func performBackendAction(_ action: BackendAction) { record("backend(\(action.rawValue))") }
  public func rewordPage(_ tabID: UUID?, prompt: String) { record("reword(\(tabID?.uuidString ?? "nil"),\(prompt))") }
  /// Canned omnibox answers per extension id.
  public var omniboxResults: [String: OmniboxResult] = [:]
  public func omniboxSuggestions(extensionID: String, text: String) async -> OmniboxResult { omniboxResults[extensionID] ?? OmniboxResult() }
  public func omniboxInputEntered(extensionID: String, text: String, currentTab: Bool, inSide: Bool) {
    record("omnibox(\(extensionID),\(text),current:\(currentTab),side:\(inSide))")
  }
  public func startWalkthrough() { record("startWalkthrough") }
  public func endWalkthrough() { record("endWalkthrough") }
  public var hasWhatsNew = false
  public func showWhatsNew() { record("showWhatsNew") }
  public func hideTip() { record("hideTip") }
  public func handlePopup(_ popupID: UUID, action: PopupAction) { record("handlePopup(\(action))") }
  public func overrideModeDidChange(_ on: Bool) { record("overrideMode(\(on))") }
  public var isShowingUIModal = false
  /// Mini-window asking "Open subpage?" (tests).
  public var promptingMiniWindowTabID: UUID?
  public func isMiniWindowPrompting(_ tabID: UUID) -> Bool { promptingMiniWindowTabID == tabID }
  public var popupModalTabID: UUID?
  public var popupModalIsPeek = false
  public var inspectsSignInPopups = false
  public var popupModalURL: URL?
  public var peekInFront: (url: URL?, title: String)?
  public func dismissToast(id: String) { toasts.removeAll { $0.id == id }; record("dismissToast(\(id))") }
  public var peekIsFinding = false
  public func startFindInPeek() { record("startFindInPeek"); peekIsFinding = true }

  public func clearLog() { log = []; toasts = []; scripts = [] }
}
