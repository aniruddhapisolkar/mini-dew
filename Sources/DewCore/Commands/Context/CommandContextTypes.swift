import Foundation

// Value types the command system, Lazy Search and modals read from the app. They are snapshots: the app builds them
// from its live models when asked (cheap structs; no references into the model graph).

/// Which web area has keyboard focus.
public enum FocusArea: String, Sendable, Hashable, CaseIterable {
  case primary, secondary, app

  /// `⌘;` cycling: primary → secondary (if available); secondary/app → primary.
  public func nextFocus(includePrimary: Bool, includeSecondary: Bool) -> FocusArea {
    switch self {
    case .primary: return includeSecondary ? .secondary : .primary
    case .secondary, .app: return includePrimary ? .primary : .secondary
    }
  }
}

public struct TabSummary: Identifiable, Hashable, Sendable {
  public var id: UUID
  public var workspaceID: UUID?
  /// Page title as reported by the engine.
  public var title: String
  /// User-set custom title (rename).
  public var overriddenTitle: String?
  /// `overriddenTitle` when it was given to the page showing now (`BrowserTab.pageName`): what Save page keeps.
  public var pageName: String?
  public var url: URL?
  public var faviconURL: URL?
  /// Lives in the split-screen (side) list.
  public var isInSideView: Bool
  public var parentID: UUID?
  public var childIDs: [UUID]
  public var isPinned: Bool
  /// It may be pinned (`PinnedSection.canPin`): not a page in the Side section (Agents aside).
  public var canPin = true
  /// "Keep loaded" (`BrowserTab.keepLoaded`), and whether it's offered (`BrowserActions.canKeepLoaded`).
  public var keepLoaded = false
  public var canKeepLoaded = false
  public var pinnedURL: URL?
  /// Current URL differs from the pinned URL (fragment-only differences don't count).
  public var canGoBackToPinnedURL: Bool
  public var isPlayingAudio: Bool
  public var isCapturingCamera: Bool = false
  public var isCapturingMicrophone: Bool = false
  public var isAudioMuted: Bool
  public var lastAccessed: Date?
  /// `dew://newpage` without a generated report.
  public var isFreshNewPage: Bool
  /// Recently closed ("limbo"): still undoable.
  public var isPendingDeletion: Bool
  public var timeDeleted: Date?
  /// Currently shown in a pop-out mini-window.
  public var isPoppedOut: Bool
  /// History entry of the tab's current page (joins Lazy Search top hits with open tabs).
  public var historyEntryID: UUID?
  /// Private browsing (`TabRuntime.isPrivate`): in a private workspace, closed from one, or with an off-the-record
  /// browser. Lazy Search leaves such pages out unless the current workspace is private.
  public var isPrivate: Bool
  /// The private workspace the page is in or was closed from (a closed private page opens again only there).
  public var privateWorkspaceID: UUID?
  /// Set when it names a pop-up or Peek over the page (`--tab popup-<id>`, `dew tabs`): the page (`id`, its thread and
  /// session) is the pop-up's opener; `url` and `title` are the pop-up's own.
  public var popup: Popup?

  /// A pop-up or Peek over a page, by its browser (`TabRuntime.AgentPopup`).
  public struct Popup: Hashable, Sendable {
    public var browser: BrowserID
    public var isPeek: Bool
    /// The opener's own address and title, which `url` and `title` stand in for.
    public var openerURL: URL?
    public var openerTitle: String
    /// The pop-ups and Peeks between the opener and this one (`TabRuntime.AgentPopup.openedVia`), outermost first.
    public var via: [BrowserID]

    public init(browser: BrowserID, isPeek: Bool, openerURL: URL?, openerTitle: String, via: [BrowserID] = []) {
      self.browser = browser; self.isPeek = isPeek; self.openerURL = openerURL; self.openerTitle = openerTitle; self.via = via
    }

    /// Its name in `dew` (`--tab popup-4417`): its browser's id, as the markers have it (`popup-<id>` anchors).
    public var ref: String { "popup-\(browser.rawValue)" }
    /// "pop-up" or "Peek", in what `dew` says.
    public var kind: String { isPeek ? "Peek" : "pop-up" }

    /// The browser id a `popup-<id>` ref names; nil for any other ref.
    public static func browser(inRef ref: String) -> BrowserID? {
      let lower = ref.lowercased()
      guard lower.hasPrefix("popup-"), let raw = Int(lower.dropFirst("popup-".count)) else { return nil }
      return BrowserID(raw)
    }
  }

  /// The opener page itself, when this names a pop-up over it.
  public var opener: TabSummary {
    guard let popup else { return self }
    var page = self
    page.popup = nil
    page.url = popup.openerURL
    page.title = popup.openerTitle
    return page
  }

  public init(
    id: UUID = UUID(), workspaceID: UUID? = nil, title: String = "", overriddenTitle: String? = nil, url: URL? = nil,
    faviconURL: URL? = nil, isInSideView: Bool = false, parentID: UUID? = nil, childIDs: [UUID] = [], isPinned: Bool = false,
    pinnedURL: URL? = nil, canGoBackToPinnedURL: Bool = false, isPlayingAudio: Bool = false,
    isAudioMuted: Bool = false, lastAccessed: Date? = nil, isFreshNewPage: Bool = false, isPendingDeletion: Bool = false,
    timeDeleted: Date? = nil, isPoppedOut: Bool = false, historyEntryID: UUID? = nil,
    isPrivate: Bool = false, privateWorkspaceID: UUID? = nil
  ) {
    self.id = id; self.workspaceID = workspaceID; self.title = title; self.overriddenTitle = overriddenTitle; self.url = url
    self.faviconURL = faviconURL; self.isInSideView = isInSideView; self.parentID = parentID; self.childIDs = childIDs
    self.isPinned = isPinned; self.pinnedURL = pinnedURL; self.canGoBackToPinnedURL = canGoBackToPinnedURL
    self.isPlayingAudio = isPlayingAudio; self.isAudioMuted = isAudioMuted; self.lastAccessed = lastAccessed
    self.isFreshNewPage = isFreshNewPage; self.isPendingDeletion = isPendingDeletion; self.timeDeleted = timeDeleted
    self.isPoppedOut = isPoppedOut; self.historyEntryID = historyEntryID
    self.isPrivate = isPrivate || privateWorkspaceID != nil; self.privateWorkspaceID = privateWorkspaceID
  }

  /// It may go into a mini-window (`DewPage.canPopOut`), or it's in one and may come back.
  public var canToggleMiniWindow: Bool { isPoppedOut || DewPage.canPopOut(url) }

  /// `dew://newpage…`.
  public var isNewPage: Bool { url.map { BrowserTab.isNewPageAddress($0.absoluteString) } ?? false }

  /// "New Page" for new pages, custom title, decoded search terms for engine searches, page title.
  public var userFacingTitle: String? {
    if isNewPage { return "New Page" }
    if let overriddenTitle, !overriddenTitle.isEmpty { return overriddenTitle }
    if let url, let terms = SearchEngine.searchTerms(inEngineURL: url.absoluteString) { return terms }
    return title.isEmpty ? nil : title
  }

  /// The page's icon in lists (Lazy Search, Archived Workspaces): its favicon, else its site's from Google's service, else
  /// the globe. A private page's never names its site to Google; show it with `\.commandImagesOffline` so its favicon
  /// comes only from this Mac (`LazySearchOptionsBuilder.pageIcon`).
  public var rowIcon: IconSpec { LazySearchOptionsBuilder.pageIcon(favicon: faviconURL, page: url, isPrivate: isPrivate) }

  public var rowTitle: String {
    if let userFacingTitle { return userFacingTitle }
    if let host = url?.host, !host.isEmpty { return host }
    if let string = url?.absoluteString, !string.isEmpty { return string }
    return "Unnamed page"
  }

  /// Subtitle text used by page commands (`overriddenTitle ?? title ?? url`).
  public var commandSubtitle: String {
    if let overriddenTitle { return overriddenTitle }
    if !title.isEmpty { return title }
    return url?.absoluteString ?? ""
  }
}

public struct WorkspaceSummary: Identifiable, Hashable, Sendable {
  public var id: UUID
  public var title: String
  /// Emoji, SF symbol name or `x.circle.fill` letter icon (`IconView` rules).
  public var icon: String
  /// Uploaded icon image, if any.
  public var iconURL: URL?
  /// Dew's own (Junk drawer, Agents): can't be archived/deleted.
  public var isSpecial: Bool
  /// Quick (the one inbox): its name, icon and settings are Dew's; nothing in it is pinned.
  public var isQuick: Bool
  /// Agents (the hub, where agents' threads are): its name, icon and settings are Dew's.
  public var isAgents: Bool
  /// Offered where a person picks a workspace to move pages to (`Workspace.isMoveTarget`).
  public var isMoveTarget: Bool { !isAgents }
  /// The glyph its sidebar tile draws, if it is one of Dew's own (`SpecialWorkspaceGlyph.glyph(for:)`'s raw value):
  /// `iconSpec` shows it.
  public var glyph: String?
  public var isPrivate: Bool
  /// On a profile other than Personal (and not private): the workspace has a persistent Chromium profile of that
  /// profile's.
  public var hasOwnProfile: Bool
  /// Its profile (`BrowserProfile`); nil: Personal.
  public var profileID: UUID?
  /// It has colors of its own (`Workspace.theme`).
  public var hasOwnTheme: Bool = false
  /// Incognito, closing once its last page goes (`Workspace.closesWhenEmpty`).
  public var closesWhenEmpty: Bool
  public var archivedAt: Date?
  /// Open (non-pending) pages.
  public var tabCount: Int
  public var lastAccessed: Date?
  /// The tour's Playground (`Workspace.playgroundWorkspaceID`).
  public var isPlayground: Bool { id == Workspace.playgroundWorkspaceID }
  /// One of Dew's own (Junk drawer, Agent hub, the Playground): can't be archived or deleted.
  public var isBuiltIn: Bool { isSpecial || isPlayground }

  /// The workspaces a waypoint can name: the open ones but incognito ones and the tour's Playground, then Junk drawer.
  /// Never Agents, the agents' hub, unless it is `kept`: an older rule that names it keeps showing where its links go
  /// until it's moved or removed.
  public static func linkRuleChoices(_ workspaces: [WorkspaceSummary], keeping kept: UUID? = nil) -> [WorkspaceSummary] {
    let open = workspaces.filter { !$0.isPrivate }
    return open.filter { !$0.isBuiltIn } + open.filter { $0.isSpecial && (!$0.isAgents || $0.id == kept) }
  }

  /// "Other links open in"'s first choice, the workspace the active window shows (`OpenInWorkspace.currentWorkspace`).
  public static let currentWorkspaceLinkFallbackTitle = "Current workspace"

  /// "Other links open in"'s choices (Waypoints' footer): Current workspace first (a divider under it), then the person's
  /// workspaces, no incognito one, then Junk drawer last, the default. Picking Junk drawer saves its id, so an older Mac
  /// sends those links to its Junk drawer; it's the one shown for the default (`.junkDrawer`) too (`selectedLinkFallback`).
  public static func linkFallbackChoices(_ workspaces: [WorkspaceSummary]) -> [(title: String, place: PagePreference.OpenInWorkspace)] {
    let own: [(title: String, place: PagePreference.OpenInWorkspace)] = workspaces.filter { !$0.isBuiltIn && !$0.isPrivate }
      .map { (IconText.titleWithIcon($0), PagePreference.OpenInWorkspace(workspaceID: $0.id)) }
    let junk = workspaces.first(where: \.isQuick).map { IconText.titleWithIcon($0) } ?? "\(Workspace.quickTitle) \(Workspace.quickIcon)"
    return [(currentWorkspaceLinkFallbackTitle, .currentWorkspace)] + own
      + [(junk, PagePreference.OpenInWorkspace(workspaceID: Workspace.quickWorkspaceId))]
  }

  /// The choice of `choices` (`linkFallbackChoices`) that `openIn` names, by the workspace its links open in: the word,
  /// Junk drawer's id and External links' old one all select Junk drawer. Nil for a workspace that isn't a choice.
  public static func selectedLinkFallback(_ openIn: PagePreference.OpenInWorkspace,
                                          in choices: [(title: String, place: PagePreference.OpenInWorkspace)]) -> Int? {
    if openIn == .currentWorkspace { return choices.firstIndex { $0.place == .currentWorkspace } }
    guard let id = openIn.workspaceID else { return nil }
    return choices.firstIndex { $0.place.workspaceID == id }
  }

  public init(id: UUID = UUID(), title: String, icon: String = "", iconURL: URL? = nil, isSpecial: Bool = false, isPrivate: Bool = false,
              hasOwnProfile: Bool = false, closesWhenEmpty: Bool = false, archivedAt: Date? = nil,
              tabCount: Int = 0, lastAccessed: Date? = nil, profileID: UUID? = nil, isQuick: Bool = false, isAgents: Bool = false,
              glyph: String? = nil) {
    self.id = id; self.title = title; self.icon = icon; self.iconURL = iconURL; self.isSpecial = isSpecial; self.isPrivate = isPrivate
    self.hasOwnProfile = hasOwnProfile
    self.profileID = profileID
    self.isQuick = isQuick
    self.isAgents = isAgents
    self.glyph = glyph
    self.closesWhenEmpty = closesWhenEmpty; self.archivedAt = archivedAt; self.tabCount = tabCount; self.lastAccessed = lastAccessed
  }

  public var iconSpec: IconSpec {
    if let glyph { return .workspaceGlyph(glyph) }
    if let iconURL { return .image(iconURL, fallback: "circle.dashed") }
    if Workspace.isIncognitoIcon(icon) { return .custom(DewSymbol.incognito.rawValue) }
    // The Dew mark (the Agent hub's icon) at a glyph's size, as a custom symbol is.
    if DewMark.drawsMark(icon) { return .custom(icon) }
    return DewSymbol(rawValue: icon).map { .custom($0.rawValue) } ?? .symbol(icon)
  }
}

/// A sidebar folder, for Lazy Search ("Open [folder]").
public struct FolderSummary: Identifiable, Hashable, Sendable {
  public var id: UUID
  public var name: String
  /// An emoji or an SF Symbol name; nil: the folder symbol.
  public var icon: String?
  public var workspaceID: UUID
  /// Its pages (not subpages).
  public var pageCount: Int
  public init(id: UUID, name: String, icon: String?, workspaceID: UUID, pageCount: Int) {
    self.id = id; self.name = name; self.icon = icon; self.workspaceID = workspaceID; self.pageCount = pageCount
  }
}

/// A history item (one per URL) with its accumulated visit score.
public struct HistoryEntry: Identifiable, Hashable, Sendable {
  public var id: UUID
  public var url: URL
  /// Custom title given to the page (in SigmaOS, or an older import's short bookmark name).
  public var overriddenTitle: String?
  /// Last non-empty visit title.
  public var lastVisitTitle: String
  /// `visitCountScore` (+100 per visit).
  public var visitScore: Double
  public var lastVisit: Date?
  public var faviconURL: URL?
  /// Tabs whose visits reference this item (open or recently closed). Used to exclude items that are open.
  public var linkedTabIDs: [UUID]

  public init(id: UUID = UUID(), url: URL, overriddenTitle: String? = nil, lastVisitTitle: String = "", visitScore: Double = 100,
              lastVisit: Date? = nil, faviconURL: URL? = nil, linkedTabIDs: [UUID] = []) {
    self.id = id; self.url = url; self.overriddenTitle = overriddenTitle; self.lastVisitTitle = lastVisitTitle; self.visitScore = visitScore
    self.lastVisit = lastVisit; self.faviconURL = faviconURL; self.linkedTabIDs = linkedTabIDs
  }

  /// `historyItem.overriddenTitle ?? last non-empty visit title`.
  public var displayTitle: String { overriddenTitle ?? lastVisitTitle }
}

/// A single visit (History filter of Lazy Search).
public struct HistoryVisitEntry: Hashable, Sendable {
  public var url: URL
  public var title: String
  public var visitDate: Date
  public var faviconURL: URL?
  public init(url: URL, title: String, visitDate: Date, faviconURL: URL? = nil) {
    self.url = url; self.title = title; self.visitDate = visitDate; self.faviconURL = faviconURL
  }
}

public struct ExtensionSummary: Identifiable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var iconURL: URL?
  public var omniboxKeyword: String?
  public var hasPopup: Bool
  public init(id: String, name: String, iconURL: URL? = nil, omniboxKeyword: String? = nil, hasPopup: Bool = true) {
    self.id = id; self.name = name; self.iconURL = iconURL; self.omniboxKeyword = omniboxKeyword; self.hasPopup = hasPopup
  }
}

/// Right-panel ("side view") content kinds commands toggle.
public enum SideViewKind: String, Sendable, Hashable {
  case cheatSheet, extensions, downloadManager, assistant
}

/// Shell layout flags commands read.
public struct ChromeState: Sendable, Hashable {
  public var leftPanelShowing: Bool
  /// Sidebar is in "floating" mode (hidden; reveals on hover).
  public var leftPanelFloating: Bool
  public var rightPanelShowing: Bool
  public var sideView: SideViewKind?
  public var topBarShowing: Bool
  public var focusMode: Bool
  public var isSmallWindow: Bool
  public var walkthroughComplete: Bool
  /// Walkthrough "pages" step hides Top Hits / Active Media / Workspaces / Recent sections.
  public var walkthroughOnPagesStep: Bool
  /// The right panel shows (or is opening on) the split screen, the Side page, and nothing else in its place.
  public var splitScreenShowing = false

  public init(leftPanelShowing: Bool = true, leftPanelFloating: Bool = false, rightPanelShowing: Bool = false, sideView: SideViewKind? = nil,
              topBarShowing: Bool = true, focusMode: Bool = false, isSmallWindow: Bool = false,
              walkthroughComplete: Bool = true, walkthroughOnPagesStep: Bool = false) {
    self.leftPanelShowing = leftPanelShowing; self.leftPanelFloating = leftPanelFloating; self.rightPanelShowing = rightPanelShowing
    self.sideView = sideView; self.topBarShowing = topBarShowing; self.focusMode = focusMode; self.isSmallWindow = isSmallWindow
    self.walkthroughComplete = walkthroughComplete; self.walkthroughOnPagesStep = walkthroughOnPagesStep
  }
}

/// Where a new tab goes.
public struct TabOpenOptions: Sendable, Hashable {
  public var inSide: Bool
  public var switchToTab: Bool
  /// A New Page's (⌘T, the New Page button): at the list's configured new-page edge (`CreateTabUseCase.Placement.sectionEdge`,
  /// top or bottom by `NewPagePosition`), instead of right after the current tab (the name is from when it always went last).
  public var createLast: Bool
  public var parentID: UUID?
  public var workspaceID: UUID?
  /// Non-nil only for tabs opened directly by Lazy Search submission: `true` permits adopting a preloaded `https://`
  /// spare for a bare typed host (`SearchNavigation` `http://`), `false` requires exact URL / verified redirect match.
  public var commandBarPreloadUpgrade: Bool?
  public init(inSide: Bool = false, switchToTab: Bool = true, createLast: Bool = false, parentID: UUID? = nil,
              workspaceID: UUID? = nil, commandBarPreloadUpgrade: Bool? = nil) {
    self.inSide = inSide; self.switchToTab = switchToTab; self.createLast = createLast; self.parentID = parentID
    self.workspaceID = workspaceID; self.commandBarPreloadUpgrade = commandBarPreloadUpgrade
  }
}

public enum WorkspaceEditAttribute: String, Sendable { case title, icon, settings }

/// Analytics-style origin of an action.
public enum ActionOrigin: String, Sendable { case keyboardShortcut, app, commandLine, accountPreferences, contextMenu }

public enum ToastImportance: Sendable { case normal, critical }
public enum ToastSentiment: Sendable { case `default`, positive, negative }

/// A notification toast request (rendered by the shell's toast stack).
public struct ToastRequest: Sendable, Hashable {
  /// Stable id: toasts with the same id replace each other; `decaying` ids are shown at most once.
  public var id: String?
  public var title: String
  public var subtitle: String?
  /// SF Symbol name.
  public var icon: String?
  public var importance: ToastImportance
  public var sentiment: ToastSentiment
  public var decaying: Bool
  /// Keycap hint shown next to `shortcutText` (e.g. "Hold [🌐 fn]").
  public var shortcut: Shortcut?
  public var shortcutText: String?
  public var showDismiss: Bool
  public var primary: Bool
  /// A file the toast is about: it gets "Show in Finder" (a saved member card).
  public var revealURL: URL?

  public init(id: String? = nil, title: String, subtitle: String? = nil, icon: String? = nil, importance: ToastImportance = .normal,
              sentiment: ToastSentiment = .default, decaying: Bool = false, shortcut: Shortcut? = nil, shortcutText: String? = nil,
              showDismiss: Bool = true, primary: Bool = true, revealURL: URL? = nil) {
    self.id = id; self.title = title; self.subtitle = subtitle; self.icon = icon; self.importance = importance; self.sentiment = sentiment
    self.decaying = decaying; self.shortcut = shortcut; self.shortcutText = shortcutText; self.showDismiss = showDismiss; self.primary = primary
    self.revealURL = revealURL
  }

  /// A Dew Agent feature asked for on a private page (nothing of private browsing goes to the backend). Passive
  /// features (Magic Previews, the translator offer) just don't run there.
  public static let dewAgentOffInIncognito = ToastRequest(id: "dewAgent.offInIncognito", title: "Dew Agent is off in incognito", icon: DewMark.symbol,
                                                       sentiment: .negative)

  /// A feature asked for while Settings › AI has it (or "AI") off: nothing is sent.
  @MainActor
  public static func aiOff(_ feature: AIFeature, in controls: AIControls) -> ToastRequest {
    ToastRequest(id: "ai.off", title: controls.offTitle(feature), subtitle: "Turn it on in Settings › AI.", icon: "sparkles", sentiment: .negative)
  }
}

/// App-owned boolean preferences surfaced by commands and the Preferences modal.
public enum AppPreference: String, Sendable, CaseIterable {
  case allowThirdPartyCookies, showLinksOnHover, automaticPageWidthFit, enableAutomaticPageSuspension
  /// Settings › Pages & Links "Automatic Picture in Picture" (`AutoPictureInPicture`).
  case automaticPictureInPicture
  /// Settings › Pages & Links "Remember Side Page per workspace" (`WorkspaceSidePageMemory`): on by default; off
  /// collapses loose Side Pages when switching workspaces.
  case rememberSidePagePerWorkspace
  /// Websites › "Sign-in prompts" (FedCM's own prompts, One Tap).
  case allowSignInPrompts
  /// Experimental "Classic sidebar": on, the sidebar stays as it was; off, the changes being tried out come in
  /// (`Preferences.enableWorkspaceRow`).
  case classicSidebar
  /// Stored inverted: the "Always show top bar" row shows `!enableAutoHideTopbar`.
  case enableAutoHideTopbar
  case enableAnimations, reduceHints, showUrlInTitleBar, enableNudges
  case orderedPinnedTabList
  /// Settings › General "Page previews": a page's card when the pointer rests on its row (`PageHoverCard`).
  case pagePreviews
  /// "Dew is here" in Mission Control (`MissionControlOverlays`): off by default. Per Mac.
  case missionControlOverlay
  /// "Only Color Loaded Page Icons", shown in Advanced.
  case onlyColorLoadedTabIcons
  /// Experimental: YouTube is told AV1 isn't supported on a Mac that decodes it in software (`YouTubeVideoCodec`).
  case preferHardwareVideoOnYouTube
  /// Settings › Advanced › Performance: preload top Lazy Search site matches in Dew's spare browser while typing.
  case preloadTopSites
  /// Settings › Advanced › Performance "Ask before using Keep loaded" (`BrowserActions.setKeepLoaded`). Per Mac.
  case askBeforeKeepingLoaded
  /// Experimental "Play protected video with WebKit" (`WebKitRouting`): pages on the DRM list open in a WebKit page.
  case playProtectedVideoWithWebKit
  /// Experimental "Per-page profiles" (`BrowserLibrary.ownProfileID(of:)`): a page can have a profile of its own.
  case perPageProfiles
  /// Preferences › External links: links favorites and pinned pages open as new pages show in Peek.
  case peekFavoriteLinks
  case peekPinnedPageLinks
  /// Settings › Pages and Links "Show the project behind local pages" (`LocalProjects`).
  case localProjects
  /// Settings › Pages and Links "Keep dev servers running when Dew quits" (`DevServers`).
  case localProjectsKeepServers
  /// Preferences › Settings › AI "Allow agents": the `dew` tool's socket (`DewControlServer`).
  case allowCommandLineControl
  /// Settings › AI "Continue agents after restarts": per Mac, never synced.
  case continueAgentsAfterRestarts
  /// Settings › AI › Dew Agent "Auto-collapse Ask Dew": closes the Ask Dew panel when switching pages, creating a new
  /// page or changing workspace. Off by default.
  case autoCollapseAskDew
  case addressBarInSidebar
  case stoplightIsland
  /// Settings › AI "Full access" (`OutsideAgentAccess`): never changed through `dew`.
  case agentsFullAccess
  /// Settings › General "Suggestions" (`Suggestions`): Dew offers a change when the person repeats something.
  case suggestions
  /// Settings › General "Share usage stats" (`AnalyticsClient`, docs/analytics.md): which features are used goes to PostHog.
  case shareUsageStats
  /// Settings › Advanced "Developer mode" (`DeveloperMode`): the Developer menu and command-bar section. Per Mac.
  case developerMode
  /// Settings › Passwords & AutoFill "Fill cards and addresses with Dew" (`AutofillController.isActive`): off, Dew offers
  /// no card or address and asks to save none; logins are the password manager's either way. On by default.
  case fillCardsAndAddresses
}

/// Web notification preference.
public enum WebNotificationSetting: String, Sendable, CaseIterable, Codable {
  case all, currentWorkspace, none

  public var icon: String {
    switch self {
    case .all: return "bell.fill"
    case .currentWorkspace: return "bell.badge.fill"
    case .none: return "bell.slash.fill"
    }
  }
  public var title: String {
    switch self {
    case .all: return "Show all (default)"
    case .currentWorkspace: return "Current workspace only"
    case .none: return "Never"
    }
  }
  public var text: String {
    switch self {
    case .all: return "Every site you allowed can notify you"
    case .currentWorkspace: return "Only from pages in this workspace"
    case .none: return "Block all web notifications on Dew"
    }
  }
}

/// A website with stored data (Website Data manager).
public struct WebsiteDataRecord: Identifiable, Hashable, Sendable {
  public var id: String { domain }
  public var domain: String
  /// e.g. ["Cookies", "Local Storage"].
  public var kinds: [String]
  public init(domain: String, kinds: [String]) { self.domain = domain; self.kinds = kinds }
}

/// The profile's list and whether Chromium's site-storage inventory answered.
public struct WebsiteDataInventory: Sendable {
  public var records: [WebsiteDataRecord]
  public var includesSiteStorage: Bool

  public init(records: [WebsiteDataRecord] = [], includesSiteStorage: Bool = false) {
    self.records = records
    self.includesSiteStorage = includesSiteStorage
  }
}

/// What command rows ask of a tab (`CommandContext.tabFlags(inWorkspace:)`), without its whole summary.
public struct TabFlags: Sendable, Equatable {
  public let id: UUID
  public let isFreshNewPage: Bool
  public let isInSideView: Bool
  public let isPinned: Bool

  public init(id: UUID, isFreshNewPage: Bool, isInSideView: Bool, isPinned: Bool) {
    self.id = id
    self.isFreshNewPage = isFreshNewPage
    self.isInSideView = isInSideView
    self.isPinned = isPinned
  }

  public init(_ summary: TabSummary) {
    self.init(id: summary.id, isFreshNewPage: summary.isFreshNewPage, isInSideView: summary.isInSideView,
              isPinned: summary.isPinned)
  }
}

/// A profile pages can be put on (Settings › Advanced › Experimental "Per-page profiles"): a row of Change page profile's
/// list.
public struct PageProfileChoice: Sendable, Equatable {
  public let id: UUID
  public let name: String
  /// The pages' workspace's own profile: picked, they follow their workspace again.
  public let isWorkspaces: Bool
  /// The profile every one of the pages loads in now.
  public let isCurrent: Bool

  public init(id: UUID, name: String, isWorkspaces: Bool, isCurrent: Bool) {
    self.id = id; self.name = name; self.isWorkspaces = isWorkspaces; self.isCurrent = isCurrent
  }
}
