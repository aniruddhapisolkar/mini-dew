import Foundation
import Observation

/// The command bar's model: text, filter, pinned modifiers, sections and execution.
///
/// Options are rebuilt synchronously on every change from a `LazySearchSnapshot` captured when the bar opens.
/// Choosing re-runs the builder first, so typing
/// ahead of a render still resolves to the right row.
@MainActor
@Observable
public final class LazySearchModel {
  public static let defaultPlaceholder = "Search or ask a question"
  /// In private browsing, where Dew Agent is off.
  public static let privatePlaceholder = "Search or type an address"
  public static let historyPageSize = 100
  /// Maximum number of live search-engine suggestion rows listed under the top rows.
  public static let searchSuggestionLimit = 2

  @ObservationIgnored public let env: CommandEnvironment
  @ObservationIgnored private let suggestionsClient: any SearchSuggestionsFetching
  /// Delay before asking for search suggestions (a newer keystroke cancels the request).
  @ObservationIgnored public var suggestionsDebounce: TimeInterval = 0.08
  @ObservationIgnored public private(set) var snapshot: LazySearchSnapshot
  @ObservationIgnored private var visits: [HistoryVisitEntry]?
  /// `undoChangeCount` right after the last page closed from the list (`closePage`): unchanged at the next close, nothing
  /// else was registered or undone in between, and the two are one Undo.
  @ObservationIgnored private var undoCountAfterLastClose: Int?
  @ObservationIgnored private var visitInputs: [LazySearchRanking.HistoryVisitInput] = []
  @ObservationIgnored private var suggestionsTask: Task<Void, Never>?
  @ObservationIgnored private var omniboxTask: Task<Void, Never>?
  /// History's search of what Hindsight kept (`requestKeptPages`).
  @ObservationIgnored private var keptTask: Task<Void, Never>?
  /// Pages Hindsight kept whose words match the search, for History's "In page text". The
  /// last answer stays until the next one comes, so the section doesn't flicker while typing.
  public private(set) var keptHits: [HindsightHit] = []
  /// History's section of pages found by their words (Hindsight).
  public static let keptSectionTitle = "In page text"
  /// The default mode's section of them, under Top Hits.
  public static let readSectionTitle = "From pages you read"
  /// How many the default mode shows.
  public static let readLimit = 3
  /// Its rows' ids start so: they show the passage around the words, highlighted or not.
  public static let keptRowIDPrefix = "kept|"
  /// Wait after a keystroke before searching what Hindsight kept.
  @ObservationIgnored public var keptDebounce: TimeInterval = 0.12
  /// Builder runs (tests / perf).
  @ObservationIgnored public private(set) var computeCount = 0
  /// Where the pointer rested when the rows last changed (`recompute`, and the bar scrolling for the keyboard): a row's
  /// hover takes the highlight only once the pointer has moved from there.
  @ObservationIgnored public var restingPointer = RestingPointer()
  @ObservationIgnored private var lastRecomputedSettings: CommandSettings?
  @ObservationIgnored private var lastRecomputedMinute: Int = -1
  @ObservationIgnored private var lastRecomputedOpenInSide = false
  @ObservationIgnored private var lastRecomputedKeepsPageText = false
  /// How long the last rebuild of the rows took (ms): the bar's own work per key, apart from drawing (climb E2E).
  @ObservationIgnored public private(set) var lastRecomputeMs: Double = 0

  public let createLastTab: Bool
  /// The request came from a private page (`LazySearchRequest.isPrivate`).
  @ObservationIgnored private let requestIsPrivate: Bool
  /// The page whose URL the bar edits and its workspace (`LazySearchRequest.tabID` / `workspaceID`): Replace navigates
  /// that page and the pages the bar opens go into that workspace, even while the main window shows another one.
  @ObservationIgnored let targetTabID: UUID?
  @ObservationIgnored private let targetWorkspaceID: UUID?
  /// ⌥⌘N's bar: the addresses it opens go into a mini-window (`LazySearchRequest.opensInMiniWindow`).
  @ObservationIgnored public let opensInMiniWindow: Bool
  /// What it was opened with: the New Page's own search is told by it (`isNewPagesOwnSearch`).
  @ObservationIgnored private let openedAs: LazySearchRequest
  public private(set) var text: String
  /// The text isn't what the person typed: input another agent delivered (`dew ui type`, `AgentInput`), or what the bar
  /// opened with (⌘L's address, a search's terms: the page's). Asking Dew with it is not the person's question (no auto
  /// mode, not the person's words for Dew Agent's checks). The person's own edit makes it theirs.
  @ObservationIgnored public private(set) var textNotTypedByPerson = false
  /// Another agent typed it (`dew ui type`): asked, it's that agent's question, while the person only adds to its end or
  /// trims it (`AgentInput.keepsMark`).
  @ObservationIgnored private var textByAgent = false
  /// What the bar opened with, unedited: asked as it is, it isn't the person's question at all. Edited by the person, it's
  /// theirs but not typed (`notTyped`: a job it plans waits for Start).
  @ObservationIgnored public private(set) var textAsOpened = false
  public private(set) var filterValue: LazySearchFilter?
  public private(set) var omniboxExtension: ExtensionSummary?
  public var lockedModifiers: LazySearchModifiers {
    didSet {
      if lockedModifiers != oldValue { onHighlightOrOptionsChanged?() }
    }
  }
  public var highlightedIndex = 0 {
    didSet {
      if highlightedIndex != oldValue { onHighlightOrOptionsChanged?() }
    }
  }
  /// Invoked when the highlighted option or built results change (used by `CommandSystem` for debounced
  /// spare-browser preloading). Never observed by views.
  @ObservationIgnored public var onHighlightOrOptionsChanged: (@MainActor () -> Void)?
  /// Site Search: "yt" then Tab (or "yt ") searches YouTube directly.
  public private(set) var siteSearch: SiteSearch?
  /// Counts each entry into a mode by Tab or its row (a site's search, an app's places, an agent's reply, every
  /// command…): the bar bounces on each.
  public private(set) var modeEntryCount = 0
  /// Bumped whenever the bar empties or rewrites the field itself (a mode entered, "/ ", an extension's keyword): the
  /// field shows `searchText` then, even when no render saw the typed text in between (keys typed faster than a frame
  /// could leave "cla" in the field after Tab opened Agents).
  public private(set) var textRevision = 0
  /// An app's places (`AppScopes.places`), read once a presentation: its history doesn't change while the bar is open.
  @ObservationIgnored private var appPlacesCache: [String: [AppPlace]] = [:]
  @ObservationIgnored private var visitedAppsCache: Set<String>?
  @ObservationIgnored private var actuallyVisitedAppCache: [String: Bool] = [:]
  /// Set when live history changes while the bar is open (e.g. a delayed SPA title just wrote to `HistoryIndex`).
  @ObservationIgnored private var usesLiveAppHistory = false
  @ObservationIgnored private var learnedSiteSearchesCache: (customKeys: Set<String>, off: Set<String>, sites: [SiteSearch])?
  @ObservationIgnored private var siteIndexCache: SiteSearch.SiteIndex?
  @ObservationIgnored private var siteSearchByHost: [String: SiteSearch?] = [:]
  @ObservationIgnored private var modeSiteSearchesCache: (custom: [String: String], off: Set<String>, entries: [(site: SiteSearch, lowerName: String)])?

  /// The web apps of the catalog you've been to (their hosts or a team's subdomain, as acme.slack.com), once a
  /// presentation: their rows are offered by name.
  public var visitedAppIDs: Set<String> {
    if let cached = visitedAppsCache { return cached }
    var ids: Set<String>
    if let domainAppIDs = snapshot.domainAppIDs {
      ids = domainAppIDs
    } else {
      ids = Set<String>()
      for domain in snapshot.domains {
        if let app = AppScopes.app(forHost: domain) { ids.insert(app.id) }
      }
    }
    var seenHosts = Set<String>()
    for tab in snapshot.tabs {
      guard let url = tab.url, let host = FavoriteCatalog.normalizedHost(url.host()) else { continue }
      if !AppScopes.usesPath(forNormalizedHost: host) {
        guard seenHosts.insert(host).inserted else { continue }
        if let app = AppScopes.app(forNormalizedHost: host) { ids.insert(app.id) }
      } else if let app = AppScopes.app(for: url) {
        ids.insert(app.id)
      }
    }
    for tab in snapshot.favorites { if let app = AppScopes.app(for: tab.url) { ids.insert(app.id) } }
    visitedAppsCache = ids
    return ids
  }

  /// Current history for App Scopes: when the bar opened on an older indexed snapshot (`historyBehind`) or live
  /// history updated while the bar is open, read the in-memory `HistoryIndex` directly (O(1)) so a channel just visited
  /// or titled appears immediately.
  private var appHistory: [HistoryEntry] {
    guard snapshot.historyBehind || usesLiveAppHistory else { return snapshot.history }
    let live = env.context.historyEntries()
    return env.syntheticHistory.isEmpty ? live : live + env.syntheticHistory
  }

  /// Current open tabs and favorites for App Scopes: when live history refreshed (or the bar opened with
  /// `historyBehind`), read live tabs/favorites too so a tab whose title was captured stale mid-`pushState` reflects
  /// its updated title instead of hiding the newly titled channel under the previous channel's name.
  private var appTabsAndFavorites: (tabs: [TabSummary], favorites: [TabSummary]) {
    guard snapshot.historyBehind || usesLiveAppHistory else { return (snapshot.tabs, snapshot.favorites) }
    let liveTabs = LazySearchSnapshot.excludingPrivate(
      workspaces: env.context.workspaces, currentWorkspaceID: env.context.currentWorkspaceID,
      tabs: env.context.tabs, recentlyClosedTabs: []
    ).tabs
    let liveFavorites = env.context.favoriteIDs.compactMap { env.context.tab($0) }
    return (liveTabs, liveFavorites)
  }

  /// Live history changed while the bar is open (e.g. a delayed SPA title reached `HistoryIndex`): refresh any active
  /// App Scope without rebuilding the full bar snapshot, preserving the highlighted row by ID so Enter never jumps.
  public func refreshAppScopesFromLiveHistory() {
    usesLiveAppHistory = true
    appPlacesCache = [:]
    actuallyVisitedAppCache = [:]
    if case .app = filterValue { recompute(keepingHighlight: true) }
  }

  /// Whether cross-presentation site-search caches on `env.lazySearchCache` apply to this snapshot (false when a caller
  /// supplied a custom `snapshot.siteIndex` override).
  private var canUseCachedSiteSearch: Bool { snapshot.siteIndex == nil || snapshot.siteIndexFromCache }

  /// Merged built-in, custom, and learned Site Searches with pre-lowercased names, cached across presentations while
  /// history and custom shortcuts stay unchanged.
  var modeSiteSearches: [(site: SiteSearch, lowerName: String)] {
    let custom = env.settings.settings.siteSearchShortcuts, off = env.settings.settings.siteSearchOff
    if let cached = modeSiteSearchesCache, cached.custom == custom, cached.off == off { return cached.entries }
    let entries = env.lazySearchCache.modeSiteSearches(for: snapshot.history, siteIndex: self.siteIndex,
                                                       customShortcuts: custom, off: off, useCache: canUseCachedSiteSearch)
    modeSiteSearchesCache = (custom, off, entries)
    return entries
  }
  /// The places in a web app you've been, most used first (its scope's rows).
  public func appPlaces(_ appID: String) -> [AppPlace] {
    if let cached = appPlacesCache[appID] { return cached }
    let (tabs, favorites) = appTabsAndFavorites
    // Open ("· open"): in the favorite or a live page of this workspace, where a row can go (`appTarget`); pages elsewhere
    // still name places, as history does.
    let places = AppScopes.places(appID: appID, history: appHistory, tabs: tabs + favorites) { tab in
      self.reusesFavorite && self.isLive(tab) && (favorites.contains { $0.id == tab.id }
        || (self.reusesPages && tab.workspaceID == self.snapshot.currentWorkspaceID))
    }
    appPlacesCache[appID] = places
    return places
  }
  /// Pages removed from the results with ⌘⌫ while the bar is open (History removed them too; Undo brings them back).
  public private(set) var removedPageURLs: Set<URL> = []
  /// Saved pages taken off Shelves from ★ while the bar is open: they leave the list at once (the snapshot is older).
  public private(set) var removedShelfItemIDs: Set<String> = []
  public private(set) var sections: [LazySearchSection] = []
  public private(set) var flatOptions: [LazySearchOption] = []
  @ObservationIgnored private var flatSectionTitles: [String] = []
  public private(set) var expandedCategories: [CommandCategory] = []
  public private(set) var maxHistoryOptions = LazySearchModel.historyPageSize
  public private(set) var allMatchingHistoryFound = true
  /// Inline completion currently offered by the text field (typed prefix + remainder), reported by the field.
  public private(set) var currentAutocompleteSuggestion: String?
  public private(set) var searchSuggestions: [String] = []
  public private(set) var omniboxResult = OmniboxResult()
  public private(set) var showAllOmniboxResults = false
  /// The secondary-action pill is hovered.
  public var manualUseSecondaryAction = false
  /// Set once an option ran; the field stops accepting edits.
  public private(set) var disabled = false
  /// Bumped by `requestFieldFocus`: the field takes the keyboard and selects its text (⌘T on the New Page's own search).
  public private(set) var fieldFocusRequests = 0
  /// Asks the field to take the keyboard back with its caret where it was (`requestFieldCaret`).
  public private(set) var fieldCaretRequests = 0
  /// Bumped by `showAlreadyHere`: ⌘T on the New Page already shown. Its search presses down and springs back.
  public private(set) var alreadyHereRequests = 0
  /// Pages picked in History to remove together, by address (Remove takes the whole page). While any is, every row's
  /// icon is a box, as the sidebar's picks are, and the header says how many.
  public private(set) var historyPicks: Set<URL> = []
  /// Bumped when History's rows leave (Remove) or come back (Undo): the list animates those changes only.
  public private(set) var historyEdits = 0
  /// Removed rows still in the list while they go: first they slide out to the right (`slidOutHistoryURLs`), then the
  /// rows under them close the gap (`gapClosedHistoryURLs`), then they leave the list. History itself changes at once.
  public private(set) var leavingHistoryURLs: Set<URL> = []
  /// Rows drawn slid out past the right edge: removed ones going, and ones Undo brings back before they slide in.
  public private(set) var slidOutHistoryURLs: Set<URL> = []
  /// Rows taking no height (the rows under them sit up): removed ones once slid out, and ones Undo brings back until
  /// their gap opens.
  public private(set) var gapClosedHistoryURLs: Set<URL> = []
  /// Bumped when gone rows leave the list (`finishLeaving`).
  public private(set) var historyLeavesFinished = 0
  /// How long the last History list edit took on the main thread (removing's drop, Undo's put-back), for the E2E's
  /// frame-pacing check.
  @ObservationIgnored public private(set) var lastHistoryEditMs: Double = 0
  /// Length of each step, sliding and closing the gap (0.3 s; 0: at once, as tests use).
  @ObservationIgnored public var historyLeaveDelay: TimeInterval = 0.3
  /// Runs those steps (tests set a `ManualScheduler`).
  @ObservationIgnored var historyScheduler: any ShellScheduler = ClockScheduler()
  /// The last row picked: ⇧-click picks from it.
  @ObservationIgnored private var historyPickAnchor: URL?
  /// The look-alike addresses each picked row stood for when picked: a search can hide the row before Remove.
  @ObservationIgnored private var pickedFoldedURLs: [URL: [URL]] = [:]
  /// The latest removal or Undo of each row: an older one's pending steps leave the row alone.
  @ObservationIgnored private var historyRowOps: [URL: Int] = [:]
  @ObservationIgnored private var lastHistoryOp = 0
  /// The other addresses of a History row that stands for look-alike pages (same title and site that day), by the row's
  /// address: removing the row removes them too.
  @ObservationIgnored private var foldedHistoryURLs: [URL: [URL]] = [:]

  public init(env: CommandEnvironment, request: LazySearchRequest = LazySearchRequest(),
              suggestionsClient: any SearchSuggestionsFetching = NoSuggestionsClient(), snapshot: LazySearchSnapshot? = nil) {
    self.env = env
    self.suggestionsClient = suggestionsClient
    // An opening: the pages' search indexes after the card's first frame (`makeSnapshotIndexes`), or at the first read.
    let captureStarted = DispatchTime.now().uptimeNanoseconds
    self.snapshot = snapshot ?? LazySearchSnapshot.capture(env, tabIndexesLater: LazySearchSnapshot.buildsTabIndexesLater,
                                                           indexedHistoryOnly: LazySearchSnapshot.opensOnIndexedHistory)
    snapshotMs = Double(DispatchTime.now().uptimeNanoseconds - captureStarted) / 1e6
    self.text = request.text ?? ""
    self.textNotTypedByPerson = !(request.text ?? "").isEmpty
    self.textAsOpened = !(request.text ?? "").isEmpty
    self.filterValue = request.filter
    self.lockedModifiers = request.modifiers ?? []
    self.modifierPressesAtOpen = env.keyboard.modifierPresses
    self.createLastTab = request.createLastTab
    self.requestIsPrivate = request.isPrivate
    self.targetTabID = request.tabID
    self.targetWorkspaceID = request.workspaceID
    self.opensInMiniWindow = request.opensInMiniWindow
    self.openedAs = request
    if filterValue == .history { loadVisits() }
    // The history it read is the one last indexed: the newer one is indexed now, off the main actor, for the next
    // opening (this one keeps its rows).
    if self.snapshot.historyBehind { Task { @MainActor [env] in await LazySearchSnapshot.prewarm(env) } }
    recompute()
    scheduleSuggestions()
    requestKeptPages()
  }

  // MARK: - Inputs

  public var searchText: String {
    get { text }
    set { setSearchText(newValue) }
  }

  public var filter: LazySearchFilter? {
    get { filterValue }
    set {
      guard newValue != filterValue else { return }
      filterValue = newValue
      // Another list: its first row, as entering a mode does (⌫ out of Commands kept the row the highlight was on, and
      // Enter ran what was there on the empty bar).
      highlightedIndex = 0
      if newValue != nil { clearSearchSuggestions() }
      if newValue == .history { loadVisits() } else if isPickingHistory { cancelHistoryPicks() }
      recompute()
      requestKeptPages()
    }
  }

  /// The row whose credit its ⓘ has opened (an answer's rates, cited), by id; closed again when the text changes.
  public private(set) var openCredit: String?

  /// The ⓘ on a row with a credit: opens it under the row, or closes it. The bar stays open, and nothing is chosen.
  public func toggleCredit(_ option: LazySearchOption) {
    guard option.credit != nil else { return }
    openCredit = openCredit == option.id ? nil : option.id
  }

  private func setSearchText(_ newValue: String) {
    guard newValue != text else { return }
    let before = text
    text = newValue
    if openCredit != nil { openCredit = nil }
    // Text the person didn't type stays theirs-not while the person only adds to its end or takes from it, so one
    // keystroke doesn't make a prefilled question the person's; clearing it or typing over it makes it theirs.
    let byAgent = AgentInput.isActive
    textNotTypedByPerson = byAgent || AgentInput.keepsMark(textNotTypedByPerson, from: before, to: newValue)
    textByAgent = byAgent || AgentInput.keepsMark(textByAgent, from: before, to: newValue)
    textAsOpened = false
    if maxHistoryOptions != Self.historyPageSize { maxHistoryOptions = Self.historyPageSize }
    highlightedIndex = 0
    tabHeldDestination = nil
    showAllOmniboxResults = false
    // "/ " lists only commands; what follows filters them.
    if filterValue == nil, omniboxExtension == nil, siteSearch == nil, newValue.hasPrefix("/ ") {
      clearSearchSuggestions()
      filterValue = .command
      text = String(newValue.dropFirst(2))
      textRevision += 1
      recompute()
      return
    }
    // "{keyword} " switches into that extension's omnibox (not in private browsing: the extension would get the text).
    if omniboxExtension == nil, !isPrivate,
       let ext = snapshot.extensions.first(where: { $0.omniboxKeyword.map { newValue == "\($0) " } ?? false }) {
      setOmniboxExtension(ext)
      text = ""
      textRevision += 1
    }
    pruneSearchSuggestions()
    recompute()
    scheduleSuggestions()
    requestOmniboxSuggestions()
    requestKeptPages()
  }

  private func clearSearchSuggestions() {
    suggestionsTask?.cancel()
    suggestionsTask = nil
    searchSuggestions = []
    if flatOptions[safe: highlightedIndex]?.isSearchSuggestion == true { highlightedIndex = 0 }
  }

  /// Drops stale engine suggestions when the query changes, keeping only suggestions that still extend what's typed so
  /// matching rows don't flicker away while fresh suggestions load.
  private func pruneSearchSuggestions() {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, filterValue == nil, siteSearch == nil, omniboxExtension == nil, !isPrivate else {
      searchSuggestions = []
      return
    }
    let lowered = trimmed.lowercased()
    searchSuggestions = searchSuggestions.filter { raw in
      let item = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return item != lowered && item.hasPrefix(lowered)
    }
  }

  public func setAutocompleteSuggestion(_ suggestion: String?) {
    guard suggestion != currentAutocompleteSuggestion else { return }
    currentAutocompleteSuggestion = suggestion
    recompute()
  }

  public func setOmniboxExtension(_ ext: ExtensionSummary?) {
    guard ext?.id != omniboxExtension?.id else { return }
    omniboxExtension = ext
    omniboxResult = OmniboxResult()
    if ext != nil { clearSearchSuggestions() }
    recompute()
  }

  /// Chip click or double-tap / long-press of a modifier.
  public func togglePin(_ modifier: LazySearchModifiers) {
    lockedModifiers = lockedModifiers.toggling(modifier, on: !lockedModifiers.contains(modifier))
  }

  /// Double-tap / long-press gesture (from `KeyboardModeState.modifierLockGestureCount`): toggles the lock of every
  /// pressed modifier. Not one held down since the bar opened (⌘⇧K's ⇧ kept down past the long-press).
  public func applyLockGesture(_ flags: ShortcutModifiers) {
    let pressed = LazySearchModifiers.pressed(env.keyboard.modifiers(flags, pressedAfter: modifierPressesAtOpen))
    for modifier in LazySearchModifiers.allCases where pressed.contains(modifier) {
      togglePin(modifier)
    }
  }

  /// History filter "View more".
  public func incrementHistoryOptions() {
    maxHistoryOptions += Self.historyPageSize
    recompute()
  }

  /// Works out the snapshot's page indexes now, if no read did yet (`LazySearchSnapshot.makeTabIndexes`): right after the
  /// card's first frame, so a key typed then doesn't wait for them.
  public func makeSnapshotIndexes() {
    guard !snapshot.tabIndexesMade else { return }
    let started = DispatchTime.now().uptimeNanoseconds
    snapshot.makeTabIndexes()
    snapshotIndexesMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
  }

  /// Main-thread time of the snapshot in `init` (an opening's own turn), and of `makeSnapshotIndexes` when it had them to
  /// work out (E2E, perf).
  @ObservationIgnored public private(set) var snapshotMs: Double = 0
  @ObservationIgnored public private(set) var snapshotIndexesMs: Double?

  /// Re-reads the app state (e.g. after a tab finished loading while the bar is open).
  public func refreshSnapshot() {
    let previousEngine = snapshot.searchEngine
    let wasPrivate = isPrivate
    snapshot = LazySearchSnapshot.capture(env)
    if snapshot.searchEngine != previousEngine || isPrivate != wasPrivate { clearSearchSuggestions() }
    appPlacesCache = [:]
    visitedAppsCache = nil
    actuallyVisitedAppCache = [:]
    usesLiveAppHistory = false
    learnedSiteSearchesCache = nil
    siteIndexCache = nil
    siteSearchByHost = [:]
    modeSiteSearchesCache = nil
    visits = nil
    if filterValue == .history { loadVisits() }
    recompute()
  }

  // MARK: - Derived state

  /// Private browsing: a private workspace is current, or the bar edits a private page's URL. Nothing typed leaves the
  /// app then: no search suggestions, no extension omnibox, no Dew Agent, no icon requests (rows show only icons already on
  /// this Mac: `LazySearchView` asks `CommandImageCache` offline). Nothing typed is kept either: the bar records no
  /// typed text, searches or picks, and the pages it opens add no history (`TabRuntime.recordHistory`). The bar says so
  /// in its banner.
  /// ⌥⌘N's bar opens into a link's normal workspace, whatever the main window shows: never private.
  public var isPrivate: Bool { !opensInMiniWindow && (requestIsPrivate || snapshot.isPrivateWorkspace) }

  /// Where what the bar opens goes is private: the edited page (`targetTabID`) is, else the current workspace is. A
  /// private page's address never goes into a normal page (it would be saved, synced and added to history there).
  var opensIntoPrivate: Bool { !opensInMiniWindow && (targetTabID != nil ? requestIsPrivate : snapshot.isPrivateWorkspace) }

  /// Where what the bar opens goes: the edited page's workspace (a mini-window's, whatever the main window shows), else
  /// the current one. Every row's action follows it and its privacy (`opensIntoPrivate`), not the main window's.
  var destinationWorkspaceID: UUID? { targetWorkspaceID ?? snapshot.currentWorkspaceID }

  /// Explicit workspace pinned by the Lazy Search request (e.g. a mini-window's edited tab), or `nil` when new pages
  /// open into the live `currentWorkspace`.
  public var pinnedWorkspaceID: UUID? { targetWorkspaceID }

  /// True when the currently highlighted option opens in the replaced tab rather than creating a new tab when `.here`
  /// is active (`.historyVisit` always creates a new tab).
  public var highlightedOptionReplacesCurrentTab: Bool {
    guard openHere else { return false }
    if case .historyVisit = selectedOption?.action { return false }
    return true
  }

  /// The page Replace navigates: the edited one, else the current main or split-screen page.
  private func replacedTabID(side: Bool) -> UUID? {
    targetTabID ?? (side ? env.context.secondaryTabID : env.context.primaryTabID)
  }

  /// Target page ID when Replace (`⌘L` / `⌥`) is active, for preload checks.
  public var replaceTargetTabID: UUID? { replacedTabID(side: openInSide) }

  /// The pages an address opened here could replace: what `dew` asks about before a `javascript:` one runs.
  public var replaceablePageIDs: [UUID] {
    opensInMiniWindow ? [] : [replacedTabID(side: false), replacedTabID(side: true)].compactMap { $0 }
  }

  public var selectedOption: LazySearchOption? { flatOptions[safe: highlightedIndex] }
  public func sectionTitle(ofOptionAt index: Int) -> String { flatSectionTitles[safe: index] ?? "" }

  /// The modifiers held, less any held down since the bar opened: ⇧ still down from ⌘⇧K (or ⌥ from a shortcut with ⌥)
  /// doesn't turn on Side Page (or Here). Let go and pressed again, it does. A bar that asks for Side Page opens with it
  /// locked (`LazySearchRequest.modifiers`), not held.
  public var pressedModifiers: LazySearchModifiers {
    .pressed(env.keyboard.modifiers(pressedAfter: modifierPressesAtOpen))
  }
  /// `KeyboardModeState.modifierPresses` as the bar opened, or took a key again (`ignoreHeldModifiers`).
  @ObservationIgnored private var modifierPressesAtOpen: Int

  /// The bar opened again with this model (the New Page's own search coming back) or its keys pressed while it's up
  /// (Lazy Search's keys on the New Page's own search, in either style): the modifiers held for them don't count either.
  public func ignoreHeldModifiers() { modifierPressesAtOpen = env.keyboard.modifierPresses }

  public func allowedModifiers(for option: LazySearchOption) -> LazySearchModifiers {
    let side = pressedModifiers.union(lockedModifiers).contains(.side)
    return option.allowedModifiers(hasTargetTab: targetTabID != nil || (side ? snapshot.secondaryTabID : snapshot.primaryTabID) != nil)
  }

  /// (held ∪ pinned) ∩ allowed-for-the-highlighted-row.
  public var activeModifiers: LazySearchModifiers {
    let allowed = selectedOption.map(allowedModifiers(for:)) ?? .all
    return pressedModifiers.union(lockedModifiers).intersection(allowed)
  }

  /// The highlighted row's action text (the bar's right side): the row's verb, or what the modifiers held do ("Replace
  /// current page in a Side Page"). The New Page's own search never says Replace (a New Page has nothing to replace):
  /// there ⇧ opens the pick in a Side Page beside the New Page (`createTab(inSide:)`, or the Side Page's own page taken
  /// over with ⌥ too), so it reads "Open in a Side Page", and ⌥ alone shows the row's verb.
  public var highlightedActionText: String {
    let option = selectedOption
    guard isNewPagesOwnSearch else { return activeModifiers.actionDescription(actionVerb: verb(for: option)) }
    if activeModifiers.contains(.side) { return Self.openInSidePageText }
    return verb(for: option) ?? option?.action.verb ?? "Go"
  }
  public static let openInSidePageText = "Open in a Side Page"

  public var openInSide: Bool { activeModifiers.contains(.side) }
  public var openHere: Bool { activeModifiers.contains(.here) }

  /// ⌘ held or the pill hovered.
  public var useSecondaryAction: Bool { env.keyboard.currentModifiers.contains(.command) || manualUseSecondaryAction }

  /// Inline-completion candidates: ranked domains only (disabled under filters and Site Search).
  /// Search engine suggestions are shown as separate rows below the top rows instead of overwriting the typed query.
  public var autoCompleteSuggestions: [String] {
    if filterValue?.hasSeparateStructure == true || siteSearch != nil { return [] }
    return snapshot.domains
  }

  public var placeholder: String {
    if let siteSearch { return "Search \(siteSearch.name)" }
    guard let placeholder = filterValue?.placeholder, !placeholder.isEmpty else {
      return isPrivate ? Self.privatePlaceholder : Self.defaultPlaceholder
    }
    return placeholder
  }

  /// The New Page's own search (`NewPageSearchLook`, built into the page), not a bar over the window: opened as its page's
  /// (`LazySearchRequest.newPageID`), whichever window is in front now (behind another window it keeps its look).
  public var isNewPagesOwnSearch: Bool { env.isNewPageSearchSession(.lazySearch(openedAs)) }

  /// Something is in the field: text, or a mode or site-search chip (the New Page's own search shows its rows then).
  public var hasSomethingInField: Bool { !text.isEmpty || filterValue != nil || siteSearch != nil }

  /// The New Page's own search frosts its page (`TypingFrost`): it has something in the field. Clearing the field
  /// ends it; the field's focus, the window going inactive or another bar over the page don't touch it.
  public var frostsItsNewPage: Bool { isNewPagesOwnSearch && hasSomethingInField }

  /// Modifier chips shown right of the field. The New Page's own search has no ⌥ Replace: there's nothing on a New Page
  /// to replace.
  public var modifierChips: [LazySearchModifiers] {
    let chips = offeredModifierChips
    return isNewPagesOwnSearch ? chips.filter { $0 != .here } : chips
  }

  private var offeredModifierChips: [LazySearchModifiers] {
    // ⌥⌘N's bar: what's picked always opens in a mini-window (no page to replace, no split screen).
    if opensInMiniWindow { return [] }
    switch filterValue {
    // History opens fresh pages: no Replace. Picking rows swaps Split Screen for "N selected · Remove · Cancel".
    case .history: return isPickingHistory ? [] : [.side]
    case .command, .commandCategory, .newDocs: return [.side]
    case .ai, .agents, .askDew, .agent: return []
    case .app: return LazySearchModifiers.allCases
    default: return LazySearchModifiers.allCases
    }
  }

  /// Inline completion allowed only while a "Go to" row is highlighted.
  public var isGoToHighlighted: Bool {
    if case .goTo = selectedOption?.action { return true }
    return false
  }

  /// A suggestion's ✕: not now, and it doesn't come back. The bar stays open, without it.
  public func dismissSuggestion(_ option: LazySearchOption) {
    guard case .suggestion(let id) = option.action else { return }
    env.suggestions?.dismiss(id: id)
    refreshSnapshot()
  }

  public func secondaryText(_ action: LazySearchSecondaryAction) -> String {
    switch action {
    case .duplicate: return "Duplicate"
    case .stopAgent: return "Stop"
    case .resumeAgent: return "Resume"
    case .neverSuggest: return "Never suggest this"
    }
  }

  public func secondaryShortDescription(_ action: LazySearchSecondaryAction) -> String {
    switch action {
    case .duplicate: return "duplicate"
    case .stopAgent: return "stop the agent"
    case .resumeAgent: return "let it go on"
    case .neverSuggest: return "never suggest this"
    }
  }

  public func secondaryIcon(_ action: LazySearchSecondaryAction) -> IconSpec {
    switch action {
    case .duplicate: return .symbol("doc.on.doc")
    case .stopAgent: return .symbol("stop.circle")
    case .resumeAgent: return .symbol("play.circle")
    case .neverSuggest: return .symbol("nosign")
    }
  }

  /// Header icon: the highlighted row's icon while typing (not for workspace rows; the ⌘ action's icon while ⌘ is
  /// held), else the filter's icon.
  public var headerIcon: IconSpec? {
    if let icon = filterValue?.icon { return icon }
    guard let option = selectedOption, !text.isEmpty else { return nil }
    switch option.action {
    case .workspace: return nil
    default:
      if useSecondaryAction, let secondary = option.secondaryAction { return secondaryIcon(secondary) }
      return option.icon
    }
  }

  /// Ghost text: typed text (or the inline suggestion) and the remainder completed from the
  /// highlighted row's URL (minus scheme/www) or title (cut at " – ", " - ", " | ").
  public var ghostText: (typed: String, completion: String) {
    // The inline completion is in the field only while Go to is highlighted; with another row first (an open page to
    // switch to), the ghost follows what's typed, or a lone "/" floated after it.
    let typed = isGoToHighlighted ? (currentAutocompleteSuggestion ?? text) : text
    // History filters its list: a completed address would only crowd the header (and its picks).
    guard filterValue != .history, let option = selectedOption, !typed.isEmpty else { return (typed, "") }
    let stripped = Self.stripScheme(typed)
    // What was typed matches ignoring case; the rest is the address's own (a path's or a query's capitals are part of
    // the address: "Guide/Intro.html" lowercased is another page).
    if let url = option.url?.absoluteString, let rest = Self.remainder(of: Self.stripScheme(url), after: stripped) {
      return (typed, rest)
    }
    if option.isSearchSuggestion {
      if let rest = Self.remainder(of: option.title, after: typed) { return (typed, rest) }
      return (typed, "")
    }
    var title = option.title
    for divider in [" – ", " - ", " | "] { title = title.components(separatedBy: divider)[0] }
    // The title follows what was typed past "https://" / "www.", which it doesn't have.
    if let rest = Self.remainder(of: title, after: stripped) { return (typed, rest) }
    return (typed, "")
  }

  /// What follows `prefix` at the start of `string`, matched ignoring case, in `string`'s own case; nil if it doesn't
  /// start with it.
  private static func remainder(of string: String, after prefix: String) -> String? {
    guard let range = string.range(of: prefix, options: [.anchored, .caseInsensitive]) else { return nil }
    return String(string[range.upperBound...])
  }

  /// Host hint after the ghost text.
  public func ghostHint(fullText: String) -> String? {
    guard !text.isEmpty, filterValue != .history, let option = selectedOption else { return nil }
    if option.category != nil, option.title.lowercased() != fullText.lowercased() { return " – \(option.title)" }
    if URL.isWebsite(fullText) { return nil }
    if URL.isWebsite(text), let host = option.url?.host, host.contains(".") { return " - \(host)" }
    if let secondary = option.secondaryAction, useSecondaryAction { return " - \(secondaryText(secondary))" }
    // No "– Google Search" after what's typed: the Search row already says "on Google".
    if case .search = option.action { return nil }
    if let host = option.url?.host, host.contains(".") { return " - \(host)" }
    return nil
  }

  /// Text after accepting the ghost completion (⇥ / →). URLs complete up to and with the next "/" when more of the
  /// address follows; a host gets its "/" ("news.y" → "news.ycombinator.com/"); the last piece of a path, a query or a
  /// fragment completes as it is, with no "/" after a file name or inside a query.
  /// A page row's completion keeps that row highlighted for the text it filled in (when it's still listed), so its next
  /// gray piece shows at once and Tab, Tab goes folder by folder; the next text change puts the highlight back on the
  /// first row.
  public func acceptGhostCompletion() {
    let (typed, completion) = ghostText
    guard !completion.isEmpty else { return }
    let page = selectedOption.flatMap { $0.url != nil ? Self.destination(of: $0.id) : nil }
    let full = typed + completion
    if selectedOption?.isSearchSuggestion == true || !URL.isWebsite(full) {
      searchText = full
    } else if let slash = completion.firstIndex(of: "/") {
      searchText = typed + completion[...slash]
    } else if Self.stripScheme(full).contains(where: { "/?#".contains($0) }) {
      // Past the host already, or an address with a query or fragment and no path ("example.com?x=1").
      searchText = full
    } else {
      searchText = full + "/"
    }
    if let page, let index = flatOptions.firstIndex(where: { Self.destination(of: $0.id) == page }) {
      highlightedIndex = index
      tabHeldDestination = page
    }
  }

  /// Where the page row a completion left highlighted goes (`acceptGhostCompletion`): rows arriving later for the same
  /// text (suggestions) don't move the highlight off it while it's still there.
  private var tabHeldDestination: String?

  /// A row's id without the group it's listed under: the page to jump to in the top rows at "site/" ("Jump|tab:…") is
  /// the same row once the path moves it into Pages ("Pages|tab:…"). Pages are one row per destination.
  private static func destination(of id: String) -> String {
    id.firstIndex(of: "|").map { String(id[id.index(after: $0)...]) } ?? id
  }

  /// The address without "http://" / "https://" and "www.", in any case.
  private static func stripScheme(_ string: String) -> String {
    var rest = Substring(string)
    for prefix in ["http://", "https://", "www."] {
      if let range = rest.range(of: prefix, options: [.anchored, .caseInsensitive]) { rest = rest[range.upperBound...] }
    }
    return String(rest)
  }

  // MARK: - Ask Dew

  /// Typed text can go to Dew Agent as a question (the Ask Dew row):
  /// something typed, in the default mode (not History, Commands, an extension's omnibox and the like), Ask Dew on, not
  /// private browsing (Dew Agent is off there), not about a private page, and not ⌥⌘N's bar (it floats over another app;
  /// Dew Agent answers in the main window's panel).
  public var canAskDew: Bool {
    guard !disabled, filterValue == nil, omniboxExtension == nil, !opensInMiniWindow, !isPrivate, snapshot.askDewOn,
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
    // A private page in a normal workspace (a mini-window's, a split page): Dew Agent is off for it. Read from the app: the
    // snapshot leaves private pages out of normal workspaces.
    return askDewTabID.flatMap { env.context.tab($0) }.map { !$0.isPrivate } ?? true
  }

  /// The page Dew Agent is asked about: the one Replace would navigate, the split page with ⇧.
  private var askDewTabID: UUID? { replacedTabID(side: openInSide) }

  /// Settings whose words the text has (`LazySearchSettings`), in the default mode. Computed once per text; the values
  /// are read when the bar opens and as it's typed in.
  public var settingRows: [LazySearchSettings.Row] {
    let text = self.text
    if let cached = settingsCache, cached.text == text { return cached.value }
    let value = filterValue == nil && omniboxExtension == nil ? LazySearchSettings.rows(for: text, env: env) : []
    settingsCache = (text, value)
    return value
  }
  @ObservationIgnored private var settingsCache: (text: String, value: [LazySearchSettings.Row])?

  /// The Ask Dew row's "– about …": the page Dew Agent would be asked about (the one Replace would navigate, the split
  /// page with ⇧), when it's a web page with a title.
  var askDewSubtitle: String? {
    guard let tab = askDewTabID.flatMap({ snapshot.tabByID[$0] }), let scheme = tab.url?.scheme, scheme == "http" || scheme == "https" else {
      return nil
    }
    let title = tab.rowTitle
    return title.isEmpty ? nil : "– about \(title)"
  }

  /// The Ask Dew row's ⏎ (or the Help row's, `help`): the typed text goes to Dew Agent about the page Replace would navigate
  /// (the split page with ⇧), or to Dew Agent's Help, as the person's question, or another agent's when one typed it or chose
  /// the row (`AgentInput`). The bar closes once the app took it; when it's refused there (Ask Dew off, signed out, a
  /// private page, Dew Agent still working: it says why), the bar and the text stay. False only when it can't be asked here.
  @discardableResult
  public func askDew(help: Bool = false) -> Bool {
    guard canAskDew else { return false }
    let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let byAgent = AgentInput.isActive || textByAgent || textAsOpened
    // How to do something in Dew: Dew Agent's Help mode (it knows Dew's commands and settings, and changes them on a card).
    let taken = help ? env.context.askHelpFromSearch(question, byAgent: byAgent, notTyped: textNotTypedByPerson)
      : env.context.askDewFromSearch(question, tabID: askDewTabID, byAgent: byAgent, notTyped: textNotTypedByPerson)
    guard taken else { return true }
    disabled = true
    if env.modals.modal?.isLazySearch == true { env.modals.dismiss() }
    return true
  }

  // MARK: - Answers on the Mac

  /// A sum, a percentage, a unit conversion, a city's time or days until a date, worked out on the Mac
  /// (`LazySearchLocalAnswer`), in the default mode. Shown in
  /// private browsing too: nothing leaves the Mac. Computed once per text and minute; a city's time is redrawn as the
  /// minute turns while the bar stays open.
  public var localAnswer: LazySearchLocalAnswer? {
    // (Before the cache: a mode keeps the text, so a cached answer would follow it in, or a cached none out.)
    guard filterValue == nil, omniboxExtension == nil else { return nil }
    let text = self.text
    let now = env.now()
    let minute = Int(now.timeIntervalSince1970 / 60)
    if let cached = localAnswerCache, cached.text == text, cached.minute == minute { return cached.value }
    let value = LazySearchLocalAnswer.answer(for: text, now: now, rates: snapshot.currencyRates)
    localAnswerCache = (text, minute, value)
    if value?.kind == .time { scheduleAnswerRefresh(after: 60 - now.timeIntervalSince1970.truncatingRemainder(dividingBy: 60)) }
    return value
  }
  @ObservationIgnored private var localAnswerCache: (text: String, minute: Int, value: LazySearchLocalAnswer?)?

  /// The answer as a row: its kind's glyph, what it answers, the answer, and its credit (a click or ⌘C copies it).
  private var answerOption: LazySearchOption? {
    guard let answer = localAnswer else { return nil }
    var row = LazySearchOption(
      id: "Answer|answer", action: .copyAnswer(answer.copyText), title: answer.value, subtitle: answer.question,
      icon: .symbol(answer.symbol), style: .answer, spoken: answer.spoken, credit: answer.credit)
    row.creditLinks = answer.creditLinks
    return row
  }

  /// The answer shown over the bar, like the tips, not in its list: never a row ⏎ or the arrows reach, so the top rows
  /// stay the same. Set with the rows (`recompute`):
  /// only for text typed in the default mode (not History, ⌘K's commands, a site's search or a mode), and not in ⌥⌘N's
  /// bar, which only opens pages (and has no room over it, at the screen's corner).
  public private(set) var answerAboveBar: LazySearchOption?

  /// The answer over the bar, copied (a click on it, or ⌘C with nothing selected in the field), as ⏎ on its row: the
  /// bar closes and a toast says what was copied. False when there's none.
  @discardableResult public func copyAnswerAboveBar() -> Bool {
    // The answer as it is now: a city's time copied as the minute turns, before the rows are made again, is the new one.
    guard !disabled, answerAboveBar != nil, let row = answerOption else { return false }
    env.lazySearchChoices += 1
    perform(row, sectionTitle: "Answer")
    return true
  }
  @ObservationIgnored private var answerRefresh: Task<Void, Never>?

  /// Rebuilds the rows when the minute turns, for a city's time (once; the next build schedules the next).
  private func scheduleAnswerRefresh(after seconds: TimeInterval) {
    answerRefresh?.cancel()
    answerRefresh = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64((seconds + 0.05) * 1_000_000_000))
      // The build asks for the answer again (a new minute), and schedules the next turn while it's still a time. The
      // highlight stays where the person put it, as when Hindsight's rows come in.
      guard !Task.isCancelled, let self, !self.disabled else { return }
      self.recompute(keepingHighlight: true)
    }
  }

  // MARK: - Execution

  /// ⏎ / click: re-runs the builder only when an unmonitored input changed since the last rebuild, then performs the
  /// row at `min(index, count − 1)`.
  public func choose(at index: Int) {
    // The row picked, by its id: the rebuild can move rows (one gone, one come). Moved, it's followed. Gone (a variant
    // under ⇧ has its own id), the row at its place, but never Ask Dew taking the place of another row: ⏎ would send
    // the text to Dew Agent.
    let picked = flatOptions[safe: index]?.id
    let nowMinute = Int(env.now().timeIntervalSince1970 / 60)
    let needsRebuild = flatOptions.isEmpty
      || lastRecomputedSettings != env.settings.settings
      || lastRecomputedMinute != nowMinute
      || lastRecomputedOpenInSide != openInSide
      || lastRecomputedKeepsPageText != keepsPageText
    if needsRebuild { recompute() }
    guard !flatOptions.isEmpty else { return }
    var index = min(index, flatOptions.count - 1)
    if let picked, flatOptions[index].id != picked {
      if let moved = flatOptions.firstIndex(where: { $0.id == picked }) {
        index = moved
      } else if [.askDew, .askHelp].contains(flatOptions[index].action) {
        return
      }
    }
    let option = flatOptions[index]
    // A removed History row still on its way out opens nothing.
    guard !option.disabled, !isHistoryLeaving(option) else { return }
    let secondary = useSecondaryAction ? option.secondaryAction : nil
    env.lazySearchChoices += 1
    perform(option, sectionTitle: flatSectionTitles[index], secondaryAction: secondary)
  }

  /// A row's secondary action by a click on its "Duplicate ⌘⏎" (a mouse's ⌘⏎).
  public func chooseSecondary(_ option: LazySearchOption) {
    guard let index = flatOptions.firstIndex(where: { $0.id == option.id }), let secondary = option.secondaryAction, !option.disabled else { return }
    perform(option, sectionTitle: flatSectionTitles[index], secondaryAction: secondary)
  }

  /// Something was picked in this presentation.
  public private(set) var performedAny = false

  /// Closed like this, the person looked for a page and didn't take anything: a few words typed (not a single name's
  /// first letters, and not an obvious "how to …" help question), nothing picked.
  public var wasLeftEmpty: Bool {
    guard !performedAny else { return false }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let words = trimmed.split(whereSeparator: { $0 == " " || $0.isNewline })
    guard words.count >= 3 else { return false }
    for prefix in ["how to ", "how do ", "where is ", "what is "] where trimmed.hasPrefix(prefix) { return false }
    return true
  }

  public func perform(_ option: LazySearchOption, sectionTitle: String = "", secondaryAction: LazySearchSecondaryAction? = nil) {
    performedAny = true
    if option.fromHindsight { env.hints.signal(.hindsightUsed) }
    let ctx = env.context
    let side = openInSide
    let here = openHere
    let duplicate = secondaryAction == .duplicate
    // Into Side from the main window's bar over a New Page in Main (Q's, ⌘T's): once the pick is done and the bar closed,
    // that New Page goes if Side took the keyboard on another page (`BrowserActions.dropNewPageAfterSidePick`).
    let newPageUnder = side && !opensInMiniWindow && targetTabID == nil
      ? ctx.primaryTab.flatMap { $0.isFreshNewPage ? $0.id : nil } : nil
    // What the split screen showed as the bar opened (nil while it was closed: ⇧⏎ reopening it on its page is a pick too).
    let sideBefore = ctx.chrome.splitScreenShowing ? ctx.secondaryTabID : nil
    defer { if disabled, let newPageUnder { ctx.dropNewPageAfterSidePick(newPageUnder, sideBefore: sideBefore) } }
    // The kind of row picked, never the text (docs/analytics.md).
    Analytics.capture(.lazySearchUsed(result: option.action.analyticsKind))

    func finish() {
      disabled = true
      if env.modals.modal?.isLazySearch == true { env.modals.dismiss() }
    }

    if case .suggestion(let id) = option.action {
      // Taken (⏎) or never again (⌘⏎): the bar closes; taking it makes the change with its own toast and Undo.
      if secondaryAction == .neverSuggest { env.suggestions?.never(id: id) } else { env.suggestions?.take(id: id) }
      finish()
      return
    }

    if secondaryAction == .stopAgent || secondaryAction == .resumeAgent {
      // Stays open: the row turns to "stopped" (or back) where it is.
      if let agentID = option.agentID { env.lazySearchStopAgent?(agentID, secondaryAction == .stopAgent) }
      refreshSnapshot()
      return
    }

    switch option.action {
    case .suggestion:
      // Taken above.
      finish()

    case .askDew:
      askDew()

    case let .setting(key, value, _):
      finish()
      if let value {
        // A row another agent chose (`dew ui`, `dew press`) changes nothing: settings are the person's.
        guard !AgentInput.isActive else { return ctx.showToast(ToastRequest(title: "Only you can change settings", icon: "slider.horizontal.3")) }
        ctx.changeSettingFromSearch(key: key, to: value)
      } else if let setting = DewSettings.setting(key) {
        env.modals.present(.accountPreferences(LazySearchSettings.category(setting.section)))
      }

    case .askHelp:
      // The Help row: Dew Agent's Help, whatever the text reads as.
      askDew(help: true)

    case .report(let code):
      finish()
      env.modals.present(.reports(code: code))

    case .copyAnswer(let text):
      finish()
      ctx.copyToPasteboard(text)
      ctx.showToast(ToastRequest(title: "Copied \(text)", icon: "doc.on.doc", decaying: true))

    case .enterMode(let mode):
      enterMode(mode)

    case .settings(let category):
      finish()
      env.modals.present(.accountPreferences(category))

    case let .answerAgent(id, done, reply):
      finish()
      env.lazySearchAnswerAgent?(id, done, reply)

    case let .openInApp(url, appID):
      // In the app's favorite here (Slack's DM in the Slack favorite), or a place already open in a page here as it is,
      // else a new page (`appTarget`). An ordinary page of the app is never loaded over: "twitter" ⇥ and a name never
      // takes the X page you're reading. ⌘, ⌥ and ⇧ open it as any address would. Checked
      // again on the live page: one closed or moved since the bar opened gets a new page instead.
      if !duplicate, !here, !side, let target = appTarget(option), let page = ctx.tab(target.tab.id), isLive(page),
         target.isFavorite ? ctx.favoriteIDs.contains(page.id) && AppScopes.app(for: page.url)?.id == appID
           : page.workspaceID == snapshot.currentWorkspaceID && appPage(page, isAt: url, appID: appID) {
        ctx.goToTab(page.id)
        if target.isFavorite, loads(option, in: page) { ctx.navigate(tabID: page.id, to: url) }
      } else {
        open(url.absoluteString, engine: snapshot.searchEngine, forceSearch: false, here: here && !duplicate, side: side, duplicate: duplicate)
      }
      finish()

    case let .stopAgent(id, stop):
      env.lazySearchStopAgent?(id, stop)
      refreshSnapshot()

    case .pasteAndGo:
      // Read only now, when it's asked for: a link opens, other text is searched.
      let copied = ctx.pasteboardString()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if let seen = env.copySeen { env.copySeen = (seen.count, seen.at, true) }
      guard !copied.isEmpty else {
        finish()
        return ctx.showToast(ToastRequest(title: "Nothing copied", icon: "doc.on.clipboard", importance: .critical, sentiment: .negative))
      }
      let link = !copied.contains(where: \.isWhitespace) && (URL.isWebsite(copied) || URL.isLocalPath(copied))
      open(String(copied.prefix(2000)), engine: snapshot.searchEngine, forceSearch: !link, here: here && !duplicate, side: side, duplicate: duplicate)
      finish()

    case .setUpHindsight:
      finish()
      env.modals.present(.accountPreferences(.hindsightHost))

    case .historyVisit(let url):
      if opensInMiniWindow {
        ctx.openInMiniWindow(url)
      } else if let newPage = shownNewPage(side: side, duplicate: duplicate) {
        ctx.navigate(tabID: newPage, to: url, commandBarPreloadUpgrade: false)
      } else {
        ctx.createTab(url: url, options: TabOpenOptions(inSide: side, switchToTab: true, workspaceID: targetWorkspaceID,
                                                        commandBarPreloadUpgrade: false))
      }
      finish()

    case let .historyItem(url, openTabID, _):
      if let tabID = openTabID, snapshot.tabByID[tabID] != nil {
        performTab(tabID, side: side, here: here, duplicate: duplicate)
      } else if let entry = snapshot.history.first(where: { $0.url == url }), let tab = snapshot.linkedTab(of: entry) {
        performTab(tab.id, side: side, here: here, duplicate: duplicate)
      } else if opensInMiniWindow {
        ctx.openInMiniWindow(url)
      } else if here && !duplicate, let tabID = replacedTabID(side: side) {
        ctx.navigate(tabID: tabID, to: url, commandBarPreloadUpgrade: false)
      } else if let newPage = shownNewPage(side: side, duplicate: duplicate) {
        ctx.navigate(tabID: newPage, to: url, commandBarPreloadUpgrade: false)
      } else {
        ctx.createTab(url: url, options: TabOpenOptions(inSide: side, switchToTab: true, workspaceID: targetWorkspaceID,
                                                        commandBarPreloadUpgrade: false))
      }
      finish()

    case .tab(let id, _):
      performTab(id, side: side, here: here, duplicate: duplicate)
      finish()

    case .workspace(let id) where id == Workspace.quickWorkspaceId:
      // Quick as Q: this search goes first, then Q's New Page and its own Lazy Search. Going there
      // first, this one's dismissal would close the new one.
      finish()
      env.run(.goToQuick, source: .lazySearch)

    case .workspace(let id):
      // Dismiss first: with "When switching workspaces" set to New page, switching opens the destination's New Page
      // search, which a dismissal after it would close.
      finish()
      ctx.goToWorkspace(id)

    case .favorite(let id):
      // Popped out, as any open page picked there: ⌥O brings it back to the main window.
      ctx.openInMiniWindow(tabID: id)
      finish()

    case .folder(let id):
      ctx.openFolder(id)
      finish()

    case .goTo(let string):
      open(string, engine: snapshot.searchEngine, forceSearch: false, here: here && !duplicate, side: side, duplicate: duplicate)
      finish()

    case .search(let query):
      open(query, engine: siteSearch?.engine ?? snapshot.searchEngine, forceSearch: true, here: here && !duplicate, side: side, duplicate: duplicate)
      finish()

    case .command(let id):
      // Dismiss first: commands often present their own modal.
      finish()
      env.run(id, source: .lazySearch)

    case .ask(let query):
      if isPrivate { finish(); return ctx.showToast(.dewAgentOffInIncognito) }
      // Main's hand-off to Dew Agent: whose question it is, refused while a chat works (the bar stays, with the text).
      guard ctx.askDewFromSearch(query, tabID: replacedTabID(side: side), byAgent: AgentInput.isActive || textByAgent || textAsOpened,
                                   notTyped: textNotTypedByPerson) else { return }
      finish()

    case let .reword(prompt, inSide):
      finish()
      if isPrivate { return ctx.showToast(.dewAgentOffInIncognito) }
      ctx.rewordPage(replacedTabID(side: inSide), prompt: prompt)

    case .optionFilter(let filter):
      switch filter {
      case .omnibox(let extensionID, _):
        guard !isPrivate else { return }
        if omniboxExtension?.id == extensionID {
          showAllOmniboxResults = true
          recompute()
          return
        }
        setOmniboxExtension(snapshot.extensions.first { $0.id == extensionID })
        highlightedIndex = 0
        requestOmniboxSuggestions()
      case .commandCategory(let category):
        expandedCategories.append(category)
        if filterValue == .command { recompute() } else { self.filter = .command }
      case .command:
        highlightedIndex = 0
        self.filter = .command
      default:
        self.filter = filter
        searchText = ""
      }

    case let .omnibox(extensionID, _, string):
      guard !isPrivate else { return }
      ctx.omniboxInputEntered(extensionID: extensionID, text: string, currentTab: here, inSide: side)
      finish()
    }
  }

  /// True when submitting `option` jumps to an existing favorite or live page instead of creating a new tab.
  public func reusesExistingAppTarget(_ option: LazySearchOption) -> Bool {
    appTarget(option) != nil
  }

  /// Where a row of an app's scope opens with no modifier, for Enter and its action text (`verb(for:)`): the app's favorite
  /// in the window's workspace; with none, a place already open in a live page of it, the most recently used. Nil: a new
  /// page in the bar's workspace. A search or an action never jumps to a page, and nothing switches workspace to reuse
  /// one: a bar opening into another workspace (⌘L in a mini-window) uses the window's favorite, never a page
  /// (`docs/lazy-search-rules.md`).
  private func appTarget(_ option: LazySearchOption) -> (tab: TabSummary, isFavorite: Bool)? {
    guard case let .openInApp(url, appID) = option.action, reusesFavorite else { return nil }
    let (tabs, favorites) = appTabsAndFavorites
    if let favorite = favorites.first(where: { isLive($0) && AppScopes.app(for: $0.url)?.id == appID }) {
      return (favorite, true)
    }
    guard option.isAppPlace, reusesPages else { return nil }
    let page = tabs.filter { isLive($0) && $0.workspaceID == snapshot.currentWorkspaceID && appPage($0, isAt: url, appID: appID) }
      .max { ($0.lastAccessed ?? .distantPast) < ($1.lastAccessed ?? .distantPast) }
    return page.map { ($0, false) }
  }

  /// Whether a row loads its address in the app's favorite: a search or an action always does; a place not when the
  /// favorite already shows it.
  private func loads(_ option: LazySearchOption, in favorite: TabSummary) -> Bool {
    guard case let .openInApp(url, appID) = option.action, option.isAppPlace else { return true }
    return !appPage(favorite, isAt: url, appID: appID)
  }

  /// A page shows the place at `url`: that very address (the whole of it: a Gmail thread or a Telegram chat differs only
  /// after "#"; and a page still loading has no title to read), or the app's reading of its address (a Slack thread is in
  /// its channel).
  private func appPage(_ tab: TabSummary, isAt url: URL, appID: String) -> Bool {
    tab.url?.absoluteString == url.absoluteString
      || AppScopes.places(appID: appID, history: [], tabs: [tab]).contains { $0.url.absoluteString == url.absoluteString }
  }

  /// The bar may reuse the app's favorite (`snapshot.favorites`: the window's workspace's): not privately or into a
  /// mini-window (those open a row as any address).
  private var reusesFavorite: Bool { !opensInMiniWindow && !isPrivate }
  /// …and a page of it: only when it opens into the workspace in front (going to one elsewhere would switch the window).
  private var reusesPages: Bool { reusesFavorite && destinationWorkspaceID == snapshot.currentWorkspaceID }

  /// Not a page being closed.
  private func isLive(_ tab: TabSummary) -> Bool { !tab.isPendingDeletion && !snapshot.pendingTabIDs.contains(tab.id) }

  /// Tab rows: reopen closed tabs, ⌘ duplicate (into the current workspace), ⇧ bring into split screen, else jump
  /// (switching workspace). Where the bar's pages go is private (an incognito workspace, or a private page's URL edited in
  /// a mini-window): a page of another workspace opens there instead (`opensHere`). A private page's address never goes
  /// into a normal workspace or page (it would be saved, synced and added to history there).
  private func performTab(_ id: UUID, side: Bool, here: Bool, duplicate: Bool) {
    let ctx = env.context
    guard let tab = snapshot.tabByID[id] else { return }
    // ⌥⌘N's bar: an open page shows in a mini-window (a closed one opens there by its address).
    if opensInMiniWindow {
      if tab.isPendingDeletion || tab.workspaceID == nil || snapshot.pendingTabIDs.contains(id) {
        if let url = tab.url, !tab.isPrivate { ctx.openInMiniWindow(url) }
      } else {
        ctx.openInMiniWindow(tabID: id)
      }
      return
    }
    let mayOpenAddress = !tab.isPrivate || opensIntoPrivate
    // A closed page (Recent Pages) comes back where it was, as Undo and Reopen closed page bring it, whatever pane, folder or
    // workspace it was closed in, not as a new page here. With a modifier (here, in Side, a copy), or when it can't
    // come back that way, its address opens as any address would. In an incognito workspace only a page closed in that
    // workspace comes back: any other opens here (`opensHere`: nothing jumps out of it).
    let staysIn = !opensIntoPrivate || tab.privateWorkspaceID == destinationWorkspaceID
    if tab.isPendingDeletion, !side, !here, !duplicate, mayOpenAddress, staysIn, ctx.reopenClosedTab(id) { return }
    if tab.isPendingDeletion || tab.workspaceID == nil || snapshot.pendingTabIDs.contains(id) || opensHere(tab) {
      guard let url = tab.url, mayOpenAddress else { return }
      open(url.absoluteString, engine: snapshot.searchEngine, forceSearch: false, here: here && !duplicate, side: side, duplicate: duplicate)
    } else if duplicate {
      if destinationWorkspaceID == snapshot.currentWorkspaceID {
        ctx.duplicateTabHere(id, inSide: side)
      } else if let url = tab.url, mayOpenAddress {
        // The edited page is in another workspace (a mini-window's): a copy of the address there.
        ctx.createTab(url: url, options: TabOpenOptions(inSide: side, switchToTab: true, createLast: createLastTab,
                                                        workspaceID: destinationWorkspaceID))
      }
    } else if side {
      if tab.workspaceID == destinationWorkspaceID {
        if tab.isInSideView { ctx.goToTab(id) } else { ctx.sendPagesAcross([id], toSide: true) }
      } else if let url = tab.url, mayOpenAddress {
        ctx.createTab(url: url, options: TabOpenOptions(inSide: true, switchToTab: true, createLast: createLastTab,
                                                        workspaceID: targetWorkspaceID))
      }
    } else {
      ctx.goToTab(id)
      // Tips: an open page found by typing, and now in front (`HintSignal.foundPageInLazySearch`; the tour's first step).
      if ctx.primaryTabID == id || ctx.secondaryTabID == id { env.hints.lazySearchPicked(id) }
    }
  }

  /// Lazy Search in an incognito workspace lists your history and the pages of other workspaces too, read only: one
  /// chosen opens here, as a page of this workspace (in place with Replace), never by jumping out of it, and its visits
  /// add no history. Workspace rows still switch workspaces. The same for a private page's URL edited in a mini-window,
  /// whatever the main window shows: "here" is that page's workspace.
  func opensHere(_ tab: TabSummary) -> Bool {
    opensIntoPrivate && tab.workspaceID != destinationWorkspaceID
  }

  /// The highlighted row's action text (`LazySearchAction.verb`), "Open here" for a page that opens in this incognito
  /// workspace (the mockup's).
  public func verb(for option: LazySearchOption?) -> String? {
    guard let option else { return nil }
    if opensIntoPrivate {
      switch option.action {
      case .tab(let id, _):
        if let tab = snapshot.tabByID[id], opensHere(tab) { return "Open here" }
      case let .historyItem(url, tabID, _):
        let tab = tabID.flatMap { snapshot.tabByID[$0] } ?? snapshot.history.first { $0.url == url }.flatMap { snapshot.linkedTab(of: $0) }
        if tab.map(opensHere) ?? true { return "Open here" }
      default:
        break
      }
    }
    if case .openInApp = option.action {
      // "Jump" only when Enter shows a place as it is; under ⌥ the modifiers say it ("Replace current page").
      let modifiers = pressedModifiers.union(lockedModifiers).intersection(allowedModifiers(for: option))
      if modifiers.contains(.here) { return nil }
      if modifiers == .side { return Self.openInSidePageText }
      guard modifiers.isEmpty, let target = appTarget(option) else { return "Open" }
      return target.isFavorite && loads(option, in: target.tab) ? "Open" : "Jump"
    }
    return option.verb ?? option.action.verb
  }

  /// The fresh New Page what the bar opens loads in, instead of a new page: the one shown in the bar's own pane (the
  /// Side Page's for a Side bar, else Main's), wherever it is in its list (under the button, dragged down, in a folder,
  /// pinned: its first address is its pinned one). Not for a copy (⌘⏎), a pick sent into the other pane (⇧), the bar
  /// of a page being edited or of a mini-window, nor a page of another workspace than the one the bar opens into.
  /// Before, the bar made a new page first under the button and the New Page went, so a New Page anywhere else (in a
  /// folder, dragged down) lost its place.
  private func shownNewPage(side: Bool, duplicate: Bool) -> UUID? {
    guard !opensInMiniWindow, targetTabID == nil, !duplicate, side == (openedAs.modifiers?.contains(.side) == true) else { return nil }
    let ctx = env.context
    guard !side || ctx.sidePageShown, let id = side ? ctx.secondaryTabID : ctx.primaryTabID, let page = ctx.tab(id),
          page.isFreshNewPage, !page.isPoppedOut, targetWorkspaceID.map({ page.workspaceID == $0 }) ?? true else { return nil }
    return id
  }

  /// Replace navigates the current main/split tab (the edited page when the bar edits one), else the New Page shown
  /// there (`shownNewPage`), else a new tab (in the edited page's workspace).
  private func open(_ string: String, engine: SearchEngine, forceSearch: Bool, here: Bool, side: Bool, duplicate: Bool = false) {
    guard let url = SearchNavigation.url(for: string, engine: engine, forceSearch: forceSearch) else { return }
    let ctx = env.context
    if opensInMiniWindow { return ctx.openInMiniWindow(url) }
    if here, let tabID = replacedTabID(side: side) {
      // ⌘L then Enter on the address as it is: a reload, not a second visit of the same address.
      if let current = snapshot.tabByID[tabID]?.url, current.absoluteString == url.absoluteString {
        ctx.reload(tabID, ignoringCache: false)
      } else {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowHTTPSUpgrade = !forceSearch && url.scheme?.lowercased() == "http" && !trimmed.hasPrefix("http://")
        ctx.navigate(tabID: tabID, to: url, commandBarPreloadUpgrade: allowHTTPSUpgrade)
      }
    } else if let newPage = shownNewPage(side: side, duplicate: duplicate) {
      let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let allowHTTPSUpgrade = !forceSearch && url.scheme?.lowercased() == "http" && !trimmed.hasPrefix("http://")
      ctx.navigate(tabID: newPage, to: url, commandBarPreloadUpgrade: allowHTTPSUpgrade)
    } else {
      let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let allowHTTPSUpgrade = !forceSearch && url.scheme?.lowercased() == "http" && !trimmed.hasPrefix("http://")
      ctx.createTab(url: url, options: TabOpenOptions(inSide: side, switchToTab: true, createLast: createLastTab,
                                                      workspaceID: targetWorkspaceID,
                                                      commandBarPreloadUpgrade: allowHTTPSUpgrade))
    }
  }

  // MARK: - History: picking and removing

  public var isPickingHistory: Bool { !historyPicks.isEmpty }

  public func isHistoryLeaving(_ option: LazySearchOption) -> Bool {
    guard case .historyVisit(let url) = option.action else { return false }
    return leavingHistoryURLs.contains(url)
  }

  public func isHistoryGapClosed(_ option: LazySearchOption) -> Bool {
    guard case .historyVisit(let url) = option.action else { return false }
    return gapClosedHistoryURLs.contains(url)
  }

  /// The box in a History row's icon place, or ⌘-click.
  public func toggleHistoryPick(_ url: URL) {
    if historyPicks.remove(url) == nil { historyPicks.insert(url) }
    pickedFoldedURLs[url] = historyPicks.contains(url) ? foldedHistoryURLs[url] : nil
    historyPickAnchor = url
    // Esc lets the picks go before it closes the bar (the field's own ⎋ and the key pipeline both end in `clickOut`).
    env.modals.escapeOverride = isPickingHistory ? { [weak self] in
      guard let self, self.isPickingHistory else { return false }
      self.cancelHistoryPicks()
      return true
    } : nil
  }

  /// ⇧-click once something is picked: every row from the last one picked to this one.
  public func extendHistoryPick(to url: URL) {
    let urls = flatOptions.compactMap { option -> URL? in
      if case .historyVisit(let url) = option.action { return url }
      return nil
    }
    guard let anchor = historyPickAnchor, let from = urls.firstIndex(of: anchor), let to = urls.firstIndex(of: url) else {
      return toggleHistoryPick(url)
    }
    for url in urls[min(from, to)...max(from, to)] where historyPicks.insert(url).inserted {
      pickedFoldedURLs[url] = foldedHistoryURLs[url]
    }
  }

  public func cancelHistoryPicks() {
    historyPicks = []
    pickedFoldedURLs = [:]
    historyPickAnchor = nil
    env.modals.escapeOverride = nil
  }

  /// A click on a History row: ⌘ picks it; once something is picked, ⇧ picks the range and a plain click picks too.
  /// Returns false when the click should open the row instead (⇧ before anything is picked opens it in Split Screen).
  public func pickOnClick(_ option: LazySearchOption) -> Bool {
    guard filterValue == .history, case .historyVisit(let url) = option.action else { return false }
    let flags = env.keyboard.currentModifiers
    if flags.contains(.command) {
      toggleHistoryPick(url)
    } else if isPickingHistory {
      if flags.contains(.shift) { extendHistoryPick(to: url) } else { toggleHistoryPick(url) }
    } else {
      return false
    }
    return true
  }

  /// ⌥⌘⌫, or ⌘⌫ with nothing typed before the caret (`LazySearchDeleteKey`): in History the picked pages, else the
  /// highlighted one; elsewhere the highlighted page from history, or a saved page off Shelves. False when there's none.
  @discardableResult
  public func removeHighlightedHistory() -> Bool {
    if filterValue == nil { return removeHighlightedPage() }
    // ★ Bookmarks: off Shelves (a place's row isn't removed: the field deletes the line).
    if case .bookmarks = filterValue { return removeHighlightedPage() }
    guard filterValue == .history else { return false }
    if isPickingHistory {
      removeHistory(Array(historyPicks))
    } else if let option = selectedOption, case .historyVisit(let url) = option.action {
      // A row on its way out (a quick second ⌘⌫ on the last one): nothing more, and the typed text stays.
      if !isHistoryLeaving(option) { removeHistory([url]) }
    } else {
      return false
    }
    return true
  }

  public func removeHistoryPicks() { removeHistory(Array(historyPicks)) }

  /// Every page the search finds, past the rows shown: "Remove all N results". Empty
  /// before anything is typed (that would be "Clear history").
  public var historyResultURLs: [URL] {
    guard filterValue == .history, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
    return LazySearchRanking.historyMatchURLs(visitInputs, matching: text)
  }

  /// How many rows "Remove all N results" takes: what the list shows once fully loaded (look-alikes share a row).
  /// Counted in `recompute()`, not on every redraw.
  public private(set) var historyResultCount = 0

  private func countHistoryResults() -> Int {
    guard filterValue == .history, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return 0 }
    return LazySearchRanking.groupHistoryVisits(visitInputs, matching: text, max: .max).groups.reduce(0) { $0 + $1.1.count }
  }

  public func removeAllHistoryResults() { removeHistory(historyResultURLs, pages: historyResultCount) }

  /// The pages leave history at once (and the list); the context's toast offers Undo, which brings them back here too
  /// while the bar is open.
  private func removeHistory(_ rows: [URL], pages: Int? = nil) {
    guard !rows.isEmpty else { return }
    var seen = Set<URL>()
    let folds = rows.flatMap { (foldedHistoryURLs[$0] ?? []) + (pickedFoldedURLs[$0] ?? []) }
    let urls = (rows + folds).filter { seen.insert($0).inserted }
    let removed = Set(urls)
    let going = Set(rows)
    let title = rows.count == 1 ? visits?.first { $0.url == rows[0] }?.title : nil
    let dropped = (visits ?? []).filter { removed.contains($0.url) }
    env.context.removeHistory(urls: urls, pages: pages ?? rows.count, title: title) { [weak self] in
      self?.bringBack(dropped, rows: going)
    }
    cancelHistoryPicks()
    // History changed already. The rows slide out, then their gap closes (the view animates each `historyEdits`), then
    // they leave the list.
    leavingHistoryURLs.formUnion(going)
    slidOutHistoryURLs.formUnion(going)
    // The keyboard acts on the row taking the gone one's place from now (a quick second ⌘⌫ removes the next page).
    highlightedIndex = highlightPastClosingRows
    historyEdits += 1
    let op = claimHistoryRows(going)
    guard historyLeaveDelay > 0 else { return finishLeaving(removed, rows: going) }
    let delay = Duration.seconds(historyLeaveDelay)
    historyScheduler.schedule(after: delay) { [weak self] in
      guard let self else { return }
      self.gapClosedHistoryURLs.formUnion(self.historyRows(going, ownedBy: op))
      self.historyEdits += 1
      self.historyScheduler.schedule(after: delay) { [weak self] in
        guard let self else { return }
        self.finishLeaving(removed, rows: self.historyRows(going, ownedBy: op))
      }
    }
  }

  /// Marks these rows as the latest removal's or Undo's: an older one's pending steps then leave them alone.
  private func claimHistoryRows(_ rows: Set<URL>) -> Int {
    lastHistoryOp += 1
    for row in rows { historyRowOps[row] = lastHistoryOp }
    return lastHistoryOp
  }

  private func historyRows(_ rows: Set<URL>, ownedBy op: Int) -> Set<URL> {
    rows.filter { historyRowOps[$0] == op }
  }

  /// While the highlighted row closes up, the row that takes its place has the highlight already (it slides up with it):
  /// the next open row, else the one before. The same row stays highlighted once the closed rows leave.
  public var highlightPastClosingRows: Int {
    let options = flatOptions
    let index = highlightedIndex
    guard options.indices.contains(index), isHistoryLeaving(options[index]) else { return index }
    if let next = options.indices.dropFirst(index + 1).first(where: { !isHistoryLeaving(options[$0]) }) { return next }
    return options.indices.prefix(index).last { !isHistoryLeaving(options[$0]) } ?? index
  }

  private func finishLeaving(_ removed: Set<URL>, rows: Set<URL>) {
    // Undone before they left: they stay.
    guard !rows.isDisjoint(with: leavingHistoryURLs) else { return }
    let started = Date()
    defer { lastHistoryEditMs = Date().timeIntervalSince(started) * 1000 }
    let keep = flatOptions[safe: highlightPastClosingRows]?.id
    dropVisits(removed)
    // Out of what Hindsight kept too: its "In page text" rows are built from what it found, not from the visits, so a
    // removed row slid out and came back (and a visit's page showed up there once its visit left).
    removedPageURLs.formUnion(removed)
    leavingHistoryURLs.subtract(removed)
    slidOutHistoryURLs.subtract(removed)
    gapClosedHistoryURLs.subtract(removed)
    historyLeavesFinished += 1
    recompute()
    if let keep, let index = flatOptions.firstIndex(where: { $0.id == keep }) { highlightedIndex = index }
  }

  /// Undo: the pages come back as they went, reversed: listed with no gap and slid out, then their gap opens as the
  /// rows under them slide down, then they slide in from the right. Put back from what the removal took out, not read
  /// again (re-reading every visit on the main thread dropped frames mid-animation). Rows undone before they left the
  /// list turn back from where they are.
  private func bringBack(_ dropped: [HistoryVisitEntry], rows: Set<URL>) {
    let started = Date()
    defer { lastHistoryEditMs = Date().timeIntervalSince(started) * 1000 }
    leavingHistoryURLs.subtract(rows)
    removedPageURLs.subtract(rows.union(dropped.map(\.url)))
    let listed = Set((visits ?? []).map(\.url))
    let back = Set(dropped.map(\.url)).subtracting(listed)
    addVisits(dropped.filter { back.contains($0.url) })
    let returning = rows
    let op = claimHistoryRows(returning)
    guard historyLeaveDelay > 0 else {
      slidOutHistoryURLs.subtract(returning)
      gapClosedHistoryURLs.subtract(returning)
      historyEdits += 1
      return recompute()
    }
    // Rows that had left start slid out with no gap (not animated); the others carry on from where they are.
    slidOutHistoryURLs.formUnion(returning.intersection(back))
    gapClosedHistoryURLs.formUnion(returning.intersection(back))
    recompute()
    let delay = Duration.seconds(historyLeaveDelay)
    let hadGap = !returning.isDisjoint(with: gapClosedHistoryURLs)
    let slideIn: @MainActor () -> Void = { [weak self] in
      guard let self else { return }
      self.slidOutHistoryURLs.subtract(self.historyRows(returning, ownedBy: op))
      self.historyEdits += 1
    }
    // One frame first, so the rows are drawn where they start.
    historyScheduler.schedule(after: .milliseconds(20)) { [weak self] in
      guard let self else { return }
      guard hadGap else { return slideIn() }
      self.gapClosedHistoryURLs.subtract(self.historyRows(returning, ownedBy: op))
      self.historyEdits += 1
      self.historyScheduler.schedule(after: delay, slideIn)
    }
  }

  // MARK: - Async sources

  private func scheduleSuggestions() {
    suggestionsTask?.cancel()
    suggestionsTask = nil
    let query = text
    // Not in Site Search or an extension's omnibox either: what's typed there isn't for the engine's suggestions.
    guard filterValue == nil, siteSearch == nil, omniboxExtension == nil,
          !query.trimmingCharacters(in: .whitespaces).isEmpty, !isPrivate else { return }
    let client = suggestionsClient
    let delay = suggestionsDebounce
    // The engine searches go to: what's typed goes to its own suggestion service only (none for most).
    let engine = snapshot.searchEngine
    suggestionsTask = Task { [weak self] in
      do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
      let asked = if let client = client as? any EngineSuggestionsFetching {
        try? await client.suggestions(for: query, engine: engine)
      } else {
        try? await client.suggestions(for: query)
      }
      guard let suggestions = asked, !Task.isCancelled else { return }
      guard let self, self.text == query, self.filterValue == nil, self.siteSearch == nil, self.omniboxExtension == nil,
            self.snapshot.searchEngine == engine, !self.isPrivate else { return }
      guard suggestions != self.searchSuggestions else { return }
      self.searchSuggestions = suggestions
      self.recompute(keepingHighlight: true)
    }
  }

  /// Tests: the engine's suggestions for the current text have arrived (or none were asked for).
  func suggestionsArrived() async { await suggestionsTask?.value }

  /// Whether Hindsight keeps page text (History searches it, or offers it when a search finds nothing).
  public var keepsPageText: Bool { env.context.hindsight?.preferences.settings.isOn == true }
  /// Whether this Dew has Hindsight at all (not previews).
  public var hasHindsight: Bool { env.context.hindsight != nil }

  /// How many pages Hindsight should find for the text: History's 20; the default mode's 3, from two characters, not in
  /// ⌥⌘N's bar nor an extension's omnibox; nil when it shouldn't search. In private browsing too: what it kept never
  /// leaves the Mac, and the pages open read only, as history does there. Never for an address
  /// (the page's own the bar opens with, one typed or pasted), as the bar tells one for Go to, with no spaces in it
  /// (`URL(string:)` takes "Dune: Part Two" for a `dune:` address): its pieces (`https`, `com`, the site's name) are no
  /// one's words, and found the addresses of images and links in other pages' text.
  var keptSearchLimit: Int? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    if !trimmed.contains(where: \.isWhitespace), URL.isWebsite(trimmed) || URL.isLocalPath(trimmed) { return nil }
    switch filterValue {
    case .history: return trimmed.isEmpty ? nil : 20
    case nil: return trimmed.count < 2 || opensInMiniWindow || omniboxExtension != nil ? nil : Self.readLimit
    default: return nil
    }
  }

  /// History and the default mode: what Hindsight kept that matches the search, a moment after the last keystroke.
  private func requestKeptPages() {
    keptTask?.cancel()
    keptTask = nil
    let query = text
    let filter = filterValue
    guard let limit = keptSearchLimit, let hindsight = env.context.hindsight, hindsight.preferences.settings.isOn else {
      if !keptHits.isEmpty {
        keptHits = []
        recompute(keepingHighlight: true)
      }
      return
    }
    let delay = keptDebounce
    keptTask = Task { [weak self] in
      if delay > 0 { do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return } }
      let hits = await hindsight.search(query, limit: limit)
      guard !Task.isCancelled, let self, self.text == query, self.filterValue == filter, hits != self.keptHits else { return }
      self.keptHits = hits
      self.recompute(keepingHighlight: true)
    }
  }

  private func requestOmniboxSuggestions() {
    omniboxTask?.cancel()
    guard let ext = omniboxExtension, !isPrivate else { return }
    let query = text
    let ctx = env.context
    omniboxTask = Task { [weak self] in
      let result = await ctx.omniboxSuggestions(extensionID: ext.id, text: query)
      guard !Task.isCancelled, let self, self.omniboxExtension?.id == ext.id, self.text == query else { return }
      self.omniboxResult = result
      self.recompute(keepingHighlight: true)
    }
  }

  private func loadVisits() {
    guard visits == nil else { return }
    setVisits(env.context.historyVisits().sorted { $0.visitDate > $1.visitDate })
  }

  private func setVisits(_ list: [HistoryVisitEntry]) {
    visits = list
    visitInputs = list.enumerated().map { index, visit in
      LazySearchRanking.HistoryVisitInput(url: visit.url, title: visit.title, visitDate: visit.visitDate, payload: index)
    }
  }

  /// Takes these pages' visits out, keeping the others' prepared text (preparing all of them again stalled the end of
  /// the slide).
  private func dropVisits(_ removed: Set<URL>) {
    var kept: [HistoryVisitEntry] = []
    var keptInputs: [LazySearchRanking.HistoryVisitInput] = []
    kept.reserveCapacity(visitInputs.count)
    keptInputs.reserveCapacity(visitInputs.count)
    for (visit, input) in zip(visits ?? [], visitInputs) where !removed.contains(visit.url) {
      keptInputs.append(input.moved(to: kept.count))
      kept.append(visit)
    }
    visits = kept
    visitInputs = keptInputs
  }

  /// Puts visits back in date order (newest first), preparing only theirs.
  private func addVisits(_ entries: [HistoryVisitEntry]) {
    guard !entries.isEmpty else { return }
    let new = entries.sorted { $0.visitDate > $1.visitDate }
    let old = visits ?? []
    var merged: [HistoryVisitEntry] = []
    var mergedInputs: [LazySearchRanking.HistoryVisitInput] = []
    merged.reserveCapacity(old.count + new.count)
    mergedInputs.reserveCapacity(old.count + new.count)
    var i = 0, j = 0
    while i < old.count || j < new.count {
      if j < new.count, i >= old.count || new[j].visitDate > old[i].visitDate {
        let visit = new[j]
        mergedInputs.append(LazySearchRanking.HistoryVisitInput(url: visit.url, title: visit.title, visitDate: visit.visitDate,
                                                                payload: merged.count))
        merged.append(visit)
        j += 1
      } else {
        mergedInputs.append(visitInputs[i].moved(to: merged.count))
        merged.append(old[i])
        i += 1
      }
    }
    visits = merged
    visitInputs = mergedInputs
  }

  // MARK: - Options

  /// Rebuilds the sections for the current inputs. `keepingHighlight`: for rows that arrive on their own for the same text
  /// (Hindsight's, an extension's omnibox): the highlight stays on the row it was on, so a row arriving above it doesn't
  /// move it under the person's ⏎.
  public func recompute(keepingHighlight: Bool = false) {
    computeCount += 1
    // Here, before the view draws the new rows: a new row's hover can come in the same update as they do.
    restingPointer.rest()
    let current = flatOptions[safe: highlightedIndex]?.id
    let keep = keepingHighlight ? current : nil
    let keptSuggestion = keepingHighlight && flatOptions[safe: highlightedIndex]?.isSearchSuggestion == true
    let held = tabHeldDestination.flatMap { held in current.map(Self.destination(of:)) == held ? held : nil }
    let started = DispatchTime.now().uptimeNanoseconds
    defer { lastRecomputeMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6 }
    var built = LazySearchOptionsBuilder(model: self).build()
    // ⌥⌘N's bar floats over another app: only rows that open a page (in a mini-window). Workspaces, commands and the
    // like would act on the main window, out of sight behind that app.
    if opensInMiniWindow {
      built = built.map { section in
        var section = section
        section.options = section.options.filter { $0.action.opensPage }
        return section
      }
    }
    built = built.filter { !$0.options.isEmpty }
    let answer = filterValue == nil && omniboxExtension == nil && siteSearch == nil && !opensInMiniWindow ? answerOption : nil
    if answer != answerAboveBar { answerAboveBar = answer }
    if let keep {
      let nextFlat = built.flatMap(\.options)
      if let index = nextFlat.firstIndex(where: { $0.id == keep }) {
        highlightedIndex = index
      } else if keptSuggestion {
        // A carried-over suggestion row disappeared in a fresh reply: snap back to exact Search so Return never runs
        // whichever row shifted into that slot.
        highlightedIndex = nextFlat.firstIndex(where: { $0.id == "Search|query" }) ?? 0
      }
    } else if let held, let index = built.flatMap(\.options).firstIndex(where: { Self.destination(of: $0.id) == held }) {
      highlightedIndex = index
    }
    let count = built.reduce(0) { $0 + $1.options.count }
    if highlightedIndex >= count { highlightedIndex = max(0, count - 1) }
    // Ask Dew never takes the highlight because the row that had it went (a page closed from its row, the page to jump
    // to gone): ⏎ would send the text to Dew Agent. The first row (Go to or Search) takes it.
    if let current, let now = built.flatMap(\.options)[safe: highlightedIndex], now.id != current,
       [.askDew, .askHelp].contains(now.action) {
      highlightedIndex = 0
    }
    sections = built
    let resultCount = countHistoryResults()
    if historyResultCount != resultCount { historyResultCount = resultCount }
    var flat: [LazySearchOption] = []
    var titles: [String] = []
    for section in built {
      flat += section.options
      titles += Array(repeating: section.title, count: section.options.count)
    }
    flatOptions = flat
    flatSectionTitles = titles
    lastRecomputedSettings = env.settings.settings
    lastRecomputedMinute = Int(env.now().timeIntervalSince1970 / 60)
    lastRecomputedOpenInSide = openInSide
    lastRecomputedKeepsPageText = keepsPageText
    onHighlightOrOptionsChanged?()
  }

  // Builder accessors.
  var visitInputList: [LazySearchRanking.HistoryVisitInput] { visitInputs }
  var visitList: [HistoryVisitEntry] { visits ?? [] }
  func setHistoryAllFound(_ value: Bool) { if allMatchingHistoryFound != value { allMatchingHistoryFound = value } }
  func setFoldedHistoryURLs(_ value: [URL: [URL]]) { foldedHistoryURLs = value }
}

private extension LazySearchAction {
  /// Opens or shows a page: what ⌥⌘N's bar lists (`LazySearchModel.opensInMiniWindow`).
  var opensPage: Bool {
    switch self {
    case .historyVisit, .historyItem, .tab, .favorite, .goTo, .search, .openInApp, .pasteAndGo: return true
    default: return false
    }
  }
}

// MARK: - Lazy Search: Tab, Site Search, removing a page anywhere

extension LazySearchModel {
  /// Tab before the field moves the highlight. Returns true when Tab did something here instead:
  /// - what's typed is a mode's keyword ("yt", "agents", "ask") → that mode;
  /// - the highlighted row goes somewhere (`tabMode(for:)`) → there;
  /// - an empty bar → every command (⌘K's list).
  /// Otherwise (false) the field completes what's typed: the gray completion (a website's address, a search suggestion),
  /// else the next row. Tab only ever acts on the highlighted row: another row's Site Search further down never takes
  /// it, so Tab still completes a typed address.
  /// Where Tab goes from a row, nil when nowhere: a mode row opens its mode; an agent's row, its reply scope ("Claude
  /// Code ›"); a page of a web app (a favorite, an open page, one from history, Go to), that app's places and own search
  /// ("Slack ›", "YouTube ›"); a page of a site with a search of its own (a built-in or your keyword, or one learned
  /// from your history), Site Search there. Any other website has no search of its own: Tab completes its address,
  /// since Site Search is for sites that have one, not the engine on every site. On the empty bar only a mode row: Tab
  /// there lists every command.
  public func tabMode(for option: LazySearchOption) -> LazySearchMode? {
    if case .enterMode(let mode) = option.action { return mode }
    let typed = text.trimmingCharacters(in: .whitespaces)
    if let id = option.agentID, filterValue != .agent(id: id, name: option.title) { return .filter(.agent(id: id, name: option.title)) }
    guard !typed.isEmpty else { return nil }
    guard filterValue == nil, siteSearch == nil, omniboxExtension == nil else { return nil }
    // (An app's scope not in private browsing: it lists your places in the app. A site's search sends nothing until
    // Enter, which opens it in the private page as a search would.)
    if !isPrivate, let app = option.appScope { return .filter(.app(id: app.id, name: app.name)) }
    if let site = siteSearch(forPage: option) { return .site(site) }
    return nil
  }

  /// The one row Tab acts on, which alone shows the tab key, so ⇥ never shows on two rows at once (as "air" would on
  /// Ask Dew and on Airtable). Never a row further down: a typed keyword's own mode row, the highlighted row when it
  /// goes somewhere, or Commands on the empty bar; else none, and Tab completes.
  public var tabTargetIndex: Int? { tabTarget?.index }

  /// What Tab opens and the row whose tab key says so, one answer for both (`handleTab` follows it): a keyword's mode
  /// shows on its own row, else on the highlighted one (a second site of a name has no row of its own), else on the first
  /// row that draws a tab key (a passage or History row doesn't).
  public var tabTarget: (index: Int, mode: LazySearchMode)? {
    // One letter with a gray completion: Tab takes the completion ("w" → wikipedia.org), as it always has.
    // A highlighted prefix suggestion also owns Tab so pressing ⇥ fills the gray suffix instead of entering a keyword mode.
    if completesOneLetter || completesHighlightedSuggestion { return nil }
    func keywordTarget(_ mode: LazySearchMode) -> (index: Int, mode: LazySearchMode)? {
      func drawsTabKey(_ option: LazySearchOption) -> Bool { option.style != .passage && option.style != .history }
      let index = flatOptions.firstIndex { $0.action == .enterMode(mode) }
        ?? (selectedOption.map(drawsTabKey) == true ? highlightedIndex : flatOptions.firstIndex(where: drawsTabKey))
      return index.map { ($0, mode) }
    }
    let keyword = keywordMode
    if let mode = keyword, !Self.isListedSite(mode), !Self.isAppMode(mode) { return keywordTarget(mode) }
    if let option = selectedOption, let mode = tabMode(for: option) { return (highlightedIndex, mode) }
    // The empty bar: Commands, not an agent listed above it (an agent's row takes Tab only when highlighted).
    if text.trimmingCharacters(in: .whitespaces).isEmpty, filterValue == nil, siteSearch == nil, omniboxExtension == nil,
       let index = flatOptions.firstIndex(where: { if case .enterMode = $0.action { return true }; return false }),
       case .enterMode(let mode) = flatOptions[index].action {
      return (index, mode)
    }
    // A keyword of the shipped list ("ebay", "nyt"): only when Tab has nothing to complete, so a word that's also a
    // site's keyword never takes completing an address away.
    // A visited web app's name ("slack"): yields to a non-app website's gray completion ("slackware.org"), never to a
    // search suggestion ("slack download") when Search is highlighted (e.g. while already on Slack or with a Slack favorite).
    if let mode = keyword {
      if Self.isAppMode(mode), case .filter(.app(let id, _)) = mode {
        let completesOtherSite = selectedOption?.url.map { AppScopes.app(for: $0)?.id != id } ?? false
        if !(completesOtherSite && completesAddress) { return keywordTarget(mode) }
      } else if !completesAddress {
        return keywordTarget(mode)
      }
    }
    return nil
  }

  /// Contextual Site Search tip when the user types a site name or keyword (e.g. "youtube", "yt", "github") and
  /// pressing Tab right now will enter Site Search for that site (never app-filter targets).
  public var siteSearchTip: SiteSearch? {
    guard siteSearch == nil, filterValue == nil, omniboxExtension == nil else { return nil }
    let typed = text.trimmingCharacters(in: .whitespaces).lowercased()
    guard typed.count >= 2, !typed.contains(" "), case .site(let site) = tabTarget?.mode else { return nil }
    return site
  }

  /// A Site Search of the shipped list (`SiteSearch+Bundled`) or learned from history, not one of the first few or yours:
  /// its keyword (often a word: "docs", "nature") gives way to the highlighted row and to the gray completion.
  static func isListedSite(_ mode: LazySearchMode) -> Bool {
    if case .site(let site) = mode { return site.category != nil }
    return false
  }

  /// A visited web app's scope opened by its name ("slack" ⇥): gives way to the highlighted row's own Tab target or to
  /// a non-app website's gray completion, never to a plain Search row.
  static func isAppMode(_ mode: LazySearchMode) -> Bool {
    if case .filter(.app) = mode { return true }
    return false
  }

  /// One letter with a completion: Tab takes the completion, even when the letter is a keyword of yours.
  private var completesOneLetter: Bool { text.count == 1 && completesAddress }

  /// A highlighted prefix search suggestion shows a gray suffix: Tab fills that suggestion into the field rather than
  /// opening a keyword mode ("agents" + ↓ onto "agents near me" + ⇥).
  private var completesHighlightedSuggestion: Bool {
    selectedOption?.isSearchSuggestion == true && !ghostText.completion.isEmpty
  }

  /// Tab has an address to complete: gray text after what's typed, or the field's inline completion while Go to is
  /// highlighted. That completion is written into the field and Go to's address is the completion itself, so nothing
  /// is gray after it: a keyword typed under it ("slack" completing to slackware.org) took Tab from the field.
  private var completesAddress: Bool {
    if !ghostText.completion.isEmpty { return true }
    guard isGoToHighlighted, let suggestion = currentAutocompleteSuggestion else { return false }
    return suggestion.count > text.count
  }

  /// The mode what's typed names outright ("yt", "agents", "/"), outside any mode: Tab opens it whatever is highlighted
  /// (except when a highlighted prefix suggestion owns Tab to fill its gray suffix).
  private var keywordMode: LazySearchMode? {
    let typed = text.trimmingCharacters(in: .whitespaces)
    guard !completesOneLetter, !completesHighlightedSuggestion, filterValue == nil, omniboxExtension == nil, siteSearch == nil, !typed.isEmpty else { return nil }
    let mode = mode(forKeyword: typed)
    // Ask Dew's keyword over a web page ("ask" completing to a visited ask.com): no Ask Dew there, and Tab completes
    // the site.
    if mode == .filter(.askDew), let first = flatOptions.first, case .goTo = first.action { return nil }
    return mode
  }

  /// What Tab does from a row, for its key's tooltip and the field's Tab chip (a New Page's at rest too, no model yet).
  public static func tabHint(for mode: LazySearchMode) -> String {
    switch mode {
    case .site(let site): return "Search \(site.name)"
    case .filter(.app(_, let name)): return "Places in \(name)"
    case .filter(.agent(_, let name)): return "Reply to \(name)"
    case .filter(.command): return "Every command"
    case .filter(.agents): return "Your agents"
    case .filter(.askDew): return "Ask Dew"
    case .filter(.history): return "History"
    case .filter(.bookmarks(_, let path)): return path.map { "Open \($0)" } ?? "Bookmarks"
    case .filter: return "Open"
    }
  }

  /// A website's page row's Site Search: a built-in or your keyword for that site, else the site's own search learned
  /// from history; nil for a site with no search of its own (Tab completes its address there). Your
  /// engine limited to the site (`SiteSearch.onEngine`) isn't the site's search, so it's never offered on Tab.
  public func siteSearch(forPage option: LazySearchOption) -> SiteSearch? {
    switch option.action {
    case .historyItem, .historyVisit, .tab, .goTo: break
    default: return nil
    }
    guard let url = option.url, ["http", "https"].contains(url.scheme ?? ""), let host = url.host()?.lowercased(), host.contains(".") else { return nil }
    if let cached = siteSearchByHost[host] { return cached }
    let custom = env.settings.settings.siteSearchShortcuts, off = env.settings.settings.siteSearchOff
    // Yours first, then a built-in one for this very host, then one learned on it, then a built-in one for the site
    // the host is part of (en.wikipedia.org). Yours takes a built-in's place only when it searches that same site:
    // your "wiki" for wiki.acme.com never shows on Wikipedia's pages.
    func yoursInstead(_ builtIn: SiteSearch) -> SiteSearch {
      guard custom[builtIn.keyword] != nil, let yours = SiteSearch.match(builtIn.keyword, custom: custom),
            SiteSearch.builtIn(forHost: SiteSearch.host(yours.engine.searchURLTemplate) ?? "") == builtIn else { return builtIn }
      return yours
    }
    // A built-in one turned off is no search for its site, unless yours takes its place.
    func usable(_ builtIn: SiteSearch) -> SiteSearch? {
      let site = yoursInstead(builtIn)
      return site == builtIn && off.contains(builtIn.keyword) ? nil : site
    }
    let site = custom.keys.sorted().compactMap { SiteSearch.match($0, custom: custom) }.first { SiteSearch.host($0.engine.searchURLTemplate) == SiteSearch.host(host) }
      ?? SiteSearch.builtIn(forHost: host, exactly: true).flatMap(usable)
      ?? learnedSiteSearches.first { URL(string: $0.engine.searchURLTemplate)?.host()?.lowercased() == host }
      ?? SiteSearch.builtIn(forHost: host).flatMap(usable)
    siteSearchByHost[host] = .some(site)
    return site
  }

  /// Sites you've searched on (`SiteSearch.learned`), once a presentation; none whose keyword is yours, none on a site
  /// whose built-in keyword is turned off.
  public var learnedSiteSearches: [SiteSearch] {
    let custom = env.settings.settings.siteSearchShortcuts
    let customKeys = Set(custom.keys), off = env.settings.settings.siteSearchOff
    if let cached = learnedSiteSearchesCache, cached.customKeys == customKeys, cached.off == off { return cached.sites }
    let learned = env.lazySearchCache.learnedSiteSearches(for: snapshot.history, siteIndex: self.siteIndex,
                                                          customShortcuts: custom, off: off, useCache: canUseCachedSiteSearch)
    learnedSiteSearchesCache = (customKeys, off, learned)
    return learned
  }

  /// History read once a presentation for sites' names and searches (`SiteSearch.SiteIndex`).
  private var siteIndex: SiteSearch.SiteIndex {
    if let cached = siteIndexCache { return cached }
    // Built off the main actor with the history's other indexes, when the snapshot (or cache) found it; else read here,
    // at the first letter typed (a few hundred ms with a real profile's history).
    let index = snapshot.siteIndex ?? env.lazySearchCache.siteIndex(for: snapshot.history) ?? SiteSearch.SiteIndex(history: snapshot.history)
    siteIndexCache = index
    return index
  }

  public func handleTab(backward: Bool = false) -> Bool {
    guard !backward else { return false }
    if let mode = tabTarget?.mode ?? keywordMode.flatMap({ Self.isListedSite($0) || Self.isAppMode($0) ? nil : $0 }) {
      enterMode(mode)
      return true
    }
    let typed = text.trimmingCharacters(in: .whitespaces)
    guard typed.isEmpty, omniboxExtension == nil, siteSearch == nil, filterValue == nil else { return false }
    filter = .command
    highlightedIndex = 0
    modeEntryCount += 1
    return true
  }

  /// The actually-visited catalog app whose name (or "twitter" for X) is typed in full: `"slack"` + ⇥ enters Slack's
  /// scope even when Slack is the front page or pinned as a favorite (so no Slack page row leads the list). Checks real
  /// history and open tabs/favorites (not `LazySearchRanking.defaultDomains`) so an unvisited app never claims Tab.
  private func visitedApp(forKeyword keyword: String) -> FavoriteCatalog.App? {
    guard keyword.count >= 2,
          let app = FavoriteCatalog.all.first(where: { $0.id == keyword || ($0.id == "x" && keyword == "twitter") }) else {
      return nil
    }
    return isAppActuallyVisited(app.id) ? app : nil
  }

  private func isAppActuallyVisited(_ appID: String) -> Bool {
    if let cached = actuallyVisitedAppCache[appID] { return cached }
    let (tabs, favorites) = appTabsAndFavorites
    let visited = (tabs + favorites).contains { AppScopes.app(for: $0.url)?.id == appID }
      || appHistory.contains { AppScopes.app(for: $0.url)?.id == appID }
    actuallyVisitedAppCache[appID] = visited
    return visited
  }

  static let askModeKeywords = ["ask"]
  static let askModeNames = ["ask dew", "dew agent"]

  /// The mode a keyword opens: a Site Search keyword (yours first), a visited web app's name ("slack"), "agents",
  /// or an Ask Dew alias. In private browsing only Commands, Bookmarks and Site Search: nothing typed in a site's search
  /// leaves the Mac until Enter opens it in the private page, as a search would; Dew Agent would get what's typed, and
  /// an app's scope lists your places in it.
  public func mode(forKeyword typed: String) -> LazySearchMode? {
    let keyword = typed.lowercased()
    if keyword == "/" { return .filter(.command) }
    // ★ Bookmarks: on this Mac only, so in private browsing too (as Commands).
    if ["*", "#", "bookmarks", "shelves"].contains(keyword), env.context.shelfLibrary != nil { return .filter(.bookmarks(scopeID: nil, path: nil)) }
    if let site = SiteSearch.match(keyword, custom: env.settings.settings.siteSearchShortcuts, off: env.settings.settings.siteSearchOff) {
      return .site(site)
    }
    if !isPrivate, let app = visitedApp(forKeyword: keyword) { return .filter(.app(id: app.id, name: app.name)) }
    if let site = learnedSiteSearches.first(where: { $0.keyword == keyword }) { return .site(site) }
    guard !isPrivate else { return nil }
    if ["agents", "agent"].contains(keyword) { return .filter(.agents) }
    if snapshot.askDewOn, Self.askModeKeywords.contains(keyword) || Self.askModeNames.contains(keyword) {
      return .filter(.askDew)
    }
    return nil
  }

  /// Switches into a mode, the field emptied for what's searched there.
  public func enterMode(_ mode: LazySearchMode) {
    highlightedIndex = 0
    modeEntryCount += 1
    switch mode {
    case .site(let site):
      siteSearch = site
      env.hints.signal(.siteSearchUsed)
      clearSearchSuggestions()
      // (The previous text's gray completion would be searched on the site otherwise.)
      currentAutocompleteSuggestion = nil
      text = ""
      textRevision += 1
      recompute()
    case .filter(let filter):
      text = ""
      textRevision += 1
      if self.filter == filter { recompute() } else { self.filter = filter }
    }
  }

  /// ⌫ on an empty field steps back out: Site Search, an extension's keyword, then a filter.
  public func stepBack() {
    if siteSearch != nil { return clearSiteSearch() }
    if omniboxExtension != nil {
      highlightedIndex = 0
      return setOmniboxExtension(nil)
    }
    // ★ inside a shelf or folder: up one level ("Recipes › Baking" → "Recipes" → Bookmarks), then out.
    if case .bookmarks(let scopeID?, _) = filterValue {
      let parent = snapshot.shelfPlaceParent(of: scopeID)
      filter = .bookmarks(scopeID: parent?.id, path: parent?.path)
      highlightedIndex = 0
      return
    }
    if filterValue != nil, filterValue != .history || !isPickingHistory { filter = nil }
  }

  /// Esc in the New Page's own search (`NewPageSearchLook`): picks let go, then out of a mode (Tab's, a site's search,
  /// an extension's keyword, a filter), then the text cleared. False when there was nothing to step out of: the next
  /// Esc is the page's (`CommandEnvironment.modalCenterKeepsLazySearch`).
  public func stepOutOnEscape() -> Bool {
    guard !disabled else { return false }
    if isPickingHistory {
      cancelHistoryPicks()
      return true
    }
    if siteSearch != nil || omniboxExtension != nil || filterValue != nil {
      if siteSearch != nil { clearSiteSearch() }
      if omniboxExtension != nil { setOmniboxExtension(nil) }
      if filterValue != nil { filter = nil }
      highlightedIndex = 0
      return true
    }
    guard !text.isEmpty else { return false }
    searchText = ""
    textRevision += 1
    highlightedIndex = 0
    return true
  }

  /// The modifiers it opened with: a Side Page's New Page's own search opens with ⇧ (Side Page) locked, so what's picked
  /// fills that Side New Page (`shownNewPage`). Going back to the plain search keeps them.
  public var openingModifiers: LazySearchModifiers { openedAs.modifiers ?? [] }

  /// Modern leaving the New Page's own search (Esc, or Lazy Search's keys): everything in the field goes at once, picks,
  /// a mode or a site's search, a ⇧ chip turned on in it and the text, so it comes back as an empty field (the Side
  /// Page's still a Side Page's: `openingModifiers`).
  public func clearForLeaving() {
    if isPickingHistory { cancelHistoryPicks() }
    if siteSearch != nil { clearSiteSearch() }
    if omniboxExtension != nil { setOmniboxExtension(nil) }
    if filterValue != nil { filter = nil }
    lockedModifiers = openingModifiers
    if !text.isEmpty {
      searchText = ""
      textRevision += 1
    }
    highlightedIndex = 0
  }

  /// Asks the field to take the keyboard back with its text selected (⌘T on the New Page's own search with text).
  public func requestFieldFocus() { fieldFocusRequests += 1 }

  /// ⌘T on the New Page already shown: the field takes the keyboard with its text selected, and the search says "you're
  /// already here" (`alreadyHereRequests`).
  public func showAlreadyHere() {
    fieldFocusRequests += 1
    alreadyHereRequests += 1
  }

  /// Asks the field to take the keyboard back with its caret where it was, nothing selected (Classic's Lazy Search keys
  /// on the New Page's own search): already in it, nothing changes.
  public func requestFieldCaret() { fieldCaretRequests += 1 }

  /// Classic's ⌘J on the New Page's own search: back to the plain search with what's typed kept: picks let go, out of
  /// any mode (a filter, a site's search, an extension's keyword), a ⇧ chip turned on in it off (the Side Page's own
  /// search keeps the ⇧ it opened with: `openingModifiers`).
  public func returnToPlainSearch() {
    if isPickingHistory { cancelHistoryPicks() }
    if siteSearch != nil { clearSiteSearch() }
    if omniboxExtension != nil { setOmniboxExtension(nil) }
    if filterValue != nil { filter = nil }
    lockedModifiers = openingModifiers
    highlightedIndex = 0
  }

  /// Leaves Site Search (the chip's ×, or ⌫ on an empty field).
  public func clearSiteSearch() {
    guard siteSearch != nil else { return }
    siteSearch = nil
    highlightedIndex = 0
    recompute()
  }

  /// ⌘⌫ outside History: removes the highlighted page from history. It leaves the results at once; History's toast
  /// offers Undo. Only a row that then leaves takes the key: an open page's row (the one with ⌘ Duplicate) stays listed,
  /// so ⌘⌫ there would do nothing you could see and keep the typed line from being deleted in one go. The field deletes
  /// the line instead.
  func removeHighlightedPage() -> Bool {
    guard let option = selectedOption else { return false }
    return removePage(option)
  }

  /// A page row's ✕ (and ⌘⌫): removes the page from history, out of the results at once, Undo in the toast.
  /// Closes an open page from its row's ✕ (Undo: ⌘Z, as any closed page); the list then shows the pages left.
  @discardableResult public func closePage(_ option: LazySearchOption) -> Bool {
    guard let id = option.closableTabID else { return false }
    // A page with unsaved changes asks first ("Leave site?").
    env.context.askBeforeClosing([id]) { [weak self] in
      guard let self else { return }
      // Pages closed one after the other from the list come back with one Undo. The first of them starts that batch: with
      // `stackUndo` always on, it stacked onto whatever was undoable before it (a move), and Undo took that back
      // too.
      let count = self.env.context.undoChangeCount
      self.env.context.closeTab(id, source: .app, stackUndo: count == self.undoCountAfterLastClose, userInitiated: true, canUndo: true)
      // Only a close that registered its Undo can be stacked onto (a favorite is left, not closed).
      let after = self.env.context.undoChangeCount
      self.undoCountAfterLastClose = after > count ? after : nil
      self.refreshSnapshot()
    }
    return true
  }

  @discardableResult public func removePage(_ option: LazySearchOption) -> Bool {
    if option.shelfItemID != nil { return removeBookmark(option) }
    guard option.isRemovablePage else { return false }
    let url: URL
    switch option.action {
    case .historyItem(let address, _, _): url = address
    case .historyVisit(let address): url = address
    default: return false
    }
    removedPageURLs.insert(url)
    env.context.removeHistory(urls: [url], pages: 1, title: option.title) { [weak self] in
      self?.removedPageURLs.remove(url)
      self?.recompute()
    }
    recompute()
    return true
  }
}

extension LazySearchModel {
  /// ★ Bookmarks: a saved page's ✕ (and ⌘⌫) takes it off Shelves. It leaves the list at once; the toast's Undo (or ⌘Z)
  /// puts it back where it was.
  @discardableResult public func removeBookmark(_ option: LazySearchOption) -> Bool {
    guard let id = option.shelfItemID else { return false }
    removedShelfItemIDs.insert(id)
    // Undo while the bar is open (the toast's Undo leaves it open, ⌘Z too): the row comes back at once.
    env.context.removeFromShelves([id], toastTitle: "Removed from Bookmarks", menuName: "Remove from Bookmarks", subtitle: option.title) { [weak self] in
      guard let self, self.removedShelfItemIDs.remove(id) != nil else { return }
      self.refreshSnapshot()
    }
    recompute()
    return true
  }
}

/// A Site Search target: a keyword, the site's name and its search address.
public struct SiteSearch: Equatable, Hashable, Sendable {
  public var keyword: String
  public var name: String
  public var engine: SearchEngine
  /// Settings' group for a built-in one ("engine", "shopping"…, `SiteSearch+Bundled`); nil for the first few and yours.
  public var category: String? = nil
  /// The hosts whose pages it searches (a page row's Tab, `LazySearchModel.siteSearch(forPage:)`), besides its search
  /// address's own host. "www."-less.
  public var hosts: [String] = []

  /// Built-in keywords: the first few (common sites, and the engines Dew already knows), then the search
  /// engines and the popular sites with a search of their own, hand-picked (`SiteSearch+Bundled`).
  /// Two letters or more, so a one-letter Tab still accepts the gray completion ("w" → wikipedia.org). Settings'
  /// `siteSearchShortcuts` (keyword → address with `[searchTerms]` or `%s`) adds to and overrides them. Only Tab enters
  /// Site Search: a space after "yt" stays typing ("yt music" is a search).
  public static let builtIn: [SiteSearch] = first + bundled(taken: Set(first.map(\.keyword)))

  /// The first built-in keywords, listed first in Settings.
  static let first: [SiteSearch] = [
    SiteSearch(keyword: "yt", name: "YouTube", engine: .youtube),
    SiteSearch(keyword: "wiki", name: "Wikipedia", engine: .wikipedia),
    SiteSearch(keyword: "maps", name: "Google Maps", engine: .googleMaps),
    SiteSearch(keyword: "img", name: "Google Images", engine: .googleImages),
    SiteSearch(keyword: "amz", name: "Amazon", engine: .amazon),
    SiteSearch(keyword: "gh", name: "GitHub", engine: .custom("https://github.com/search?q=[searchTerms]")),
    SiteSearch(keyword: "rd", name: "Reddit", engine: .custom("https://www.reddit.com/search/?q=[searchTerms]")),
    SiteSearch(keyword: "gpt", name: "ChatGPT", engine: .chatGPT),
    SiteSearch(keyword: "pp", name: "Perplexity", engine: .perplexity),
    SiteSearch(keyword: "ddg", name: "DuckDuckGo", engine: .duckDuckGo),
    SiteSearch(keyword: "mail", name: "Gmail", engine: .gmail),
  ]

  /// The Site Search a keyword names: yours first, then Dew's own unless it's turned off (`off`,
  /// `CommandSettings.siteSearchOff`).
  public static func match(_ typed: String, custom: [String: String], off: Set<String> = []) -> SiteSearch? {
    let keyword = typed.lowercased().trimmingCharacters(in: .whitespaces)
    guard !keyword.isEmpty, !keyword.contains(" ") else { return nil }
    if let template = custom[keyword] {
      let normalized = template.replacingOccurrences(of: "%s", with: "[searchTerms]")
      let engine = SearchEngine.custom(normalized)
      return SiteSearch(keyword: keyword, name: engine.name, engine: engine)
    }
    guard !off.contains(keyword) else { return nil }
    return builtIn.first { $0.keyword == keyword }
  }
}

