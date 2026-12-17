import Foundation

/// Everything Lazy Search reads from the app, captured once per presentation (old: per-keystroke Core Data fetches on a
/// private context). History is pre-sorted and pre-tokenized, so a keystroke only scans prepared candidates.
public struct LazySearchSnapshot: Sendable {
  public struct CommandRowSnapshot: Sendable {
    public var id: CommandID
    public var row: CommandRow
    public var keycaps: [String]
    /// `"{title lowercased} {keywords}"` tokens (palette matching).
    public var tokens: SearchTokens
    /// Lowercased title tokens ("New Features" matching).
    public var titleTokens: SearchTokens

    public init(id: CommandID, row: CommandRow, keycaps: [String]) {
      self.id = id; self.row = row; self.keycaps = keycaps
      tokens = SearchTokens(row.searchText)
      titleTokens = SearchTokens(row.title.lowercased())
    }

    /// Reuses `previous`'s tokens when the row's title and keywords are unchanged.
    init(id: CommandID, row: CommandRow, keycaps: [String], previous: CommandRowSnapshot?) {
      if let previous, previous.row.title == row.title, previous.row.keywords == row.keywords {
        self.init(id: id, row: row, keycaps: keycaps, tokens: previous.tokens, titleTokens: previous.titleTokens)
      } else {
        self.init(id: id, row: row, keycaps: keycaps)
      }
    }

    private init(id: CommandID, row: CommandRow, keycaps: [String], tokens: SearchTokens, titleTokens: SearchTokens) {
      self.id = id; self.row = row; self.keycaps = keycaps; self.tokens = tokens; self.titleTokens = titleTokens
    }
  }

  /// A top-hit candidate mapped back to its page (and open tab).
  public struct TopHit: Sendable, Equatable {
    public var entry: HistoryEntry?
    public var tab: TabSummary?
    public var title: String
    public var url: URL
  }

  /// Every workspace (hidden ones included, for "already open in …").
  public var workspaces: [WorkspaceSummary]
  public var currentWorkspaceID: UUID?
  /// The sidebar folders of the shown workspaces.
  public var folders: [FolderSummary] = []
  /// Open tabs of every workspace (pending-deletion ones included).
  public var tabs: [TabSummary]
  /// Recently closed ("limbo") tabs.
  public var recentlyClosedTabs: [TabSummary]
  public var primaryTabID: UUID?
  public var secondaryTabID: UUID?
  /// History items sorted by `visitScore` descending.
  public var history: [HistoryEntry]
  /// `history` is the one last indexed, older than the app's (`capture(indexedHistoryOnly:)`).
  public var historyBehind = false
  /// Sites' names and searches from `history`, when the cache had them built (else the model reads history for them).
  public var siteIndex: SiteSearch.SiteIndex? {
    didSet { siteIndexFromCache = false }
  }
  /// True only when `siteIndex` was populated from `env.lazySearchCache` (cleared on any external override).
  private(set) var siteIndexFromCache = false

  private mutating func setCachedSiteIndex(_ index: SiteSearch.SiteIndex?) {
    siteIndex = index
    siteIndexFromCache = index != nil
  }
  public var currentWorkspaceTopHits: [HistoryEntry]
  public var commands: [CommandRowSnapshot]
  public var extensions: [ExtensionSummary]
  public var searchEngine: SearchEngine
  /// The day's currency rates kept on the Mac (`CurrencyRatesStore`), for conversions among the answers.
  public var currencyRates: CurrencyRates?
  /// Settings › AI has Ask Dew on (and "AI"): Lazy Search may list its Ask Dew row.
  public var askDewOn = true
  /// The person's reports (Help › Your reports), from `ReportsStore`'s copy on the Mac: the bar finds them by title or
  /// code, with their status.
  public var reports: [ReportSummary] = []

  public struct ReportSummary: Sendable, Equatable {
    /// DEW-7K2M, or DEW-12 for a report from before codes (`DewReport.code`).
    public var code: String
    public var title: String
    public var status: String
    public var isIdea: Bool
    /// Milliseconds since 1970: newest first.
    public var createdAt: Double
    /// The code without "DEW-", uppercased ("7K2M"): what a typed code is matched against.
    public var codeName: String
    /// The title, lowercased, tokenized once (the code is matched apart: `LazySearchOptionsBuilder.matchingReports`).
    public var tokens: SearchTokens
    /// The bar's copy of the person's reports, each title tokenized once, when the bar opens.
    static func of(_ reports: [DewReport]) -> [ReportSummary] {
      reports.map {
        ReportSummary(code: $0.code, title: $0.title, status: $0.statusTitle(currentBuild: nil), isIdea: $0.kind == .idea,
                      createdAt: $0.createdAt)
      }
    }

    public init(code: String, title: String, status: String, isIdea: Bool, createdAt: Double) {
      self.code = code; self.title = title; self.status = status; self.isIdea = isIdea; self.createdAt = createdAt
      let upper = code.uppercased()
      codeName = upper.hasPrefix("DEW-") ? String(upper.dropFirst(4)) : upper
      tokens = SearchTokens(title.lowercased())
    }
  }
  /// The current workspace's favorites, in the tiles' order: ⌥⌘N's bar offers them (`LazySearchAction.favorite`).
  public var favorites: [TabSummary] = []
  /// Agents driving Dew lately (`CommandEnvironment.lazySearchAgents`): asking first, then at work.
  public var agents: [LazySearchAgent] = []
  /// Something was copied in the last 5 minutes (text or a link) and not pasted with the bar yet: Paste and Go's row.
  public var freshCopy = false
  /// The suggestion Dew offers now (`Suggestions.offer`): the empty list's quiet row. Nil in incognito.
  public var suggestion: LazySearchSuggestion?
  public var walkthroughOnPagesStep: Bool

  // Shelves (★), set by `setShelves`.
  /// What ★ needs that depends on Shelves alone, built once per change to them (`ShelfIndex`, kept in
  /// `LazySearchIndexCache`).
  public private(set) var shelf = ShelfIndex()
  /// The open (not pending deletion) tab of each address (`ShelfItem.addressKey`): this presentation's own part.
  public var openTabByKey: [String: UUID] { openTabKeys.value }
  private var openTabKeys = Later<[String: UUID]>(value: [:])
  /// Every page on Shelves in the cards' order (Unsorted first).
  public var shelvedPages: [ShelvedPage] { shelf.pages }
  /// Each one's tokenized title / host, by index.
  public var shelvedPageTokens: [LazySearchRanking.CandidateTokens] { shelf.tokens }
  /// Where a ★ scope can be: Unsorted, the shelves and their folders, as the shelf picker lists them.
  public var shelfPlaces: [ShelfPlace] { shelf.places }
  /// Pages under each place (its folders' included), by place id.
  public var shelfPageCounts: [String: Int] { shelf.counts }

  /// Shelves for Lazy Search, built from `BrowserLibrary.shelvedPagesInOrder` once per `shelvesVersion` (walking,
  /// parsing and tokenizing 20k pages at every Space press cost ~100 ms). Only the open tabs are per presentation.
  public struct ShelfIndex: Sendable {
    /// The library and change it was built for.
    var libraryID: ObjectIdentifier?
    var version = -1
    public private(set) var pages: [ShelvedPage] = []
    public private(set) var tokens: [LazySearchRanking.CandidateTokens] = []
    public private(set) var places: [ShelfPlace] = []
    public private(set) var counts: [String: Int] = [:]
    /// A shelved page's place by address ("Recipes › Baking"): the ★ chip on its rows.
    public private(set) var pathByKey: [String: String] = [:]
    /// One ranking candidate per address, the first place it's on (`s<i>` = `pages[i]`), open ones included: Top Hits
    /// leaves those out per presentation (`candidateKeys`). Newest saved first: the typed list stops at 40 matches and
    /// matches inside words only in the first 3,000, so with 20k imported the ones kept lately are the ones looked at.
    public private(set) var candidates: [LazySearchRanking.SearchCandidate] = []
    public private(set) var candidateKeys: [String] = []
    /// Tokens and address key by page id, for the next build (a ⌘S doesn't tokenize or parse 20k addresses again).
    var tokensByID: [String: PageTokens] = [:]

    struct PageTokens: Sendable {
      let title: String
      let url: URL
      let key: String
      let tokens: LazySearchRanking.CandidateTokens
    }

    init() {}

    init(pages all: [ShelvedPage], places: [ShelfPlace], libraryID: ObjectIdentifier?, version: Int, previous: ShelfIndex?) {
      self.libraryID = libraryID
      self.version = version
      self.places = places
      pages = all.filter { $0.page.url != nil }
      let known = previous?.libraryID == libraryID ? previous?.tokensByID ?? [:] : [:]
      tokens.reserveCapacity(pages.count)
      tokensByID.reserveCapacity(pages.count)
      var firsts: [(index: Int, key: String, candidate: LazySearchRanking.SearchCandidate)] = []
      for (index, shelved) in pages.enumerated() {
        let url = shelved.page.url!
        let title = shelved.page.displayTitle
        let cached: PageTokens
        if let known = known[shelved.page.id], known.title == title, known.url == url {
          cached = known
        } else {
          cached = PageTokens(title: title, url: url, key: ShelfItem.addressKey(url), tokens: LazySearchRanking.CandidateTokens(title: title, url: url))
        }
        tokensByID[shelved.page.id] = cached
        tokens.append(cached.tokens)
        for id in shelved.placeIDs { counts[id, default: 0] += 1 }
        guard pathByKey[cached.key] == nil else { continue }
        pathByKey[cached.key] = shelved.pathText
        // Kept on purpose: a small lift in the typed scoring (`LazySearchScoring.pageScore`), as a tagged page had.
        firsts.append((index, cached.key, LazySearchRanking.SearchCandidate(
          url: url, title: title, visitCountScore: 0, isSaved: true, hasOverriddenTitle: false, isInCurrentWorkspace: false, isOpenTab: false,
          key: "s\(index)", tokens: cached.tokens)))
      }
      // Newest saved first; the cards' order among pages saved at the same moment.
      firsts.sort { (pages[$0.index].page.addedAt, $1.index) > (pages[$1.index].page.addedAt, $0.index) }
      candidates = firsts.map(\.candidate)
      candidateKeys = firsts.map(\.key)
    }
  }

  // Derived indexes.
  public var tabByID: [UUID: TabSummary] { tabIndexes.value.tabByID }
  public private(set) var workspaceByID: [UUID: WorkspaceSummary] = [:]
  /// Tabs that are recently closed or pending deletion.
  public private(set) var pendingTabIDs: Set<UUID> = []
  public var tabCandidates: [LazySearchRanking.SearchCandidate] { tabIndexes.value.candidates }
  public private(set) var historyCandidates: [LazySearchRanking.SearchCandidate] = []
  /// Index into `history` of each tab's history item.
  public var tabEntryIndex: [Int?] { tabIndexes.value.entryIndex }
  /// The pages in front (`primaryTabID`, `secondaryTabID`), found as the snapshot is made: what every command row reads
  /// (`frontTab`), without the whole `tabByID`.
  private var frontTabs: [UUID: TabSummary?] = [:]

  /// What `tabByID`, `tabCandidates`, `tabEntryIndex` and the tabs' tokens are, worked out from the snapshot's own values
  /// as it was made (`buildIndexes`): on first use, or by `makeTabIndexes()`. A command bar's first frame doesn't read
  /// them (its empty list: recent pages, commands), so an opening shows its card before working them out (`capture`).
  private var tabIndexes = Later<TabIndexes>(value: TabIndexes())

  struct TabIndexes: Sendable {
    var tabByID: [UUID: TabSummary] = [:]
    var entryIndex: [Int?] = []
    var candidates: [LazySearchRanking.SearchCandidate] = []
    var candidateAddressKeys: [String] = []
    var tokens: [UUID: TabTokens] = [:]
  }

  /// Works out what's left to work out (`tabIndexes`, `openTabByKey`) now. The same values as on first use: the order
  /// doesn't change what they are.
  public func makeTabIndexes() {
    _ = tabIndexes.value
    _ = openTabKeys.value
  }

  /// Whether `makeTabIndexes()` (or a read) worked them out yet.
  public var tabIndexesMade: Bool { tabIndexes.isMade && openTabKeys.isMade }

  /// The page `id`, when it's one in front: without working out `tabByID`. Any other page: `tabByID[id]`.
  public func frontTab(_ id: UUID?) -> TabSummary? {
    guard let id else { return nil }
    if let found = frontTabs[id] { return found }
    return tabByID[id]
  }
  /// Ranked domains for inline autocompletion.
  public private(set) var domains: [String] = []
  public private(set) var domainSet: Set<String> = []
  /// Catalog app IDs matched by `domains` (precomputed off-main with `domains` so typing skips rescanning every domain).
  public private(set) var domainAppIDs: Set<String>?

  public init(workspaces: [WorkspaceSummary] = [], currentWorkspaceID: UUID? = nil, tabs: [TabSummary] = [], recentlyClosedTabs: [TabSummary] = [],
              primaryTabID: UUID? = nil, secondaryTabID: UUID? = nil, history: [HistoryEntry] = [],
              currentWorkspaceTopHits: [HistoryEntry] = [], commands: [CommandRowSnapshot] = [], extensions: [ExtensionSummary] = [],
              searchEngine: SearchEngine = .google, walkthroughOnPagesStep: Bool = false,
              now: Date = Date(), historyTokens: [UUID: LazySearchIndexCache.Cached] = [:], domains: [String]? = nil) {
    self.init(workspaces: workspaces, currentWorkspaceID: currentWorkspaceID, tabs: tabs, recentlyClosedTabs: recentlyClosedTabs,
              primaryTabID: primaryTabID, secondaryTabID: secondaryTabID, history: history,
              currentWorkspaceTopHits: currentWorkspaceTopHits, commands: commands, extensions: extensions, searchEngine: searchEngine,
              walkthroughOnPagesStep: walkthroughOnPagesStep, now: now, historyTokens: historyTokens,
              domains: domains, precomputed: nil)
  }

  /// History-derived lists taken from the cross-presentation cache (`LazySearchIndexCache`); they must have been built
  /// for this exact (sorted) history array and `pendingTabIDs(tabs:recentlyClosedTabs:)`.
  struct Precomputed {
    var positions: HistoryPositions
    var candidates: HistoryCandidates
    /// Tokens of tab candidates from the previous presentation (retitled / new tabs are tokenized).
    var tabTokens: [UUID: TabTokens] = [:]
    var pendingTabIDs: Set<UUID>? = nil
    var domainSet: Set<String>? = nil
  }

  /// A tab candidate's tokenized title / URL and normalized shelf address key (reused across presentations).
  struct TabTokens: Sendable {
    var title: String
    var url: URL
    var tokens: LazySearchRanking.CandidateTokens
    var addressKey: String
  }

  /// The tab candidates' tokens by tab id (the cache keeps them for the next presentation).
  var tabTokens: [UUID: TabTokens] { tabIndexes.value.tokens }
  private var knownTabTokens: [UUID: TabTokens] = [:]

  /// Where the next presentation finds the tab tokens to start from (`LazySearchIndexCache`): this one's once worked
  /// out (by then: the source keeps following it), else the ones this one started from.
  struct TabTokenSource: Sendable {
    fileprivate let indexes: Later<TabIndexes>
    fileprivate let known: [UUID: TabTokens]
    var tokens: [UUID: TabTokens] { indexes.ifMade?.tokens ?? known }
  }

  var tabTokenSource: TabTokenSource { TabTokenSource(indexes: tabIndexes, known: knownTabTokens) }

  init(workspaces: [WorkspaceSummary], currentWorkspaceID: UUID?, tabs: [TabSummary], recentlyClosedTabs: [TabSummary],
       primaryTabID: UUID?, secondaryTabID: UUID?, history: [HistoryEntry], currentWorkspaceTopHits: [HistoryEntry],
       commands: [CommandRowSnapshot], extensions: [ExtensionSummary], searchEngine: SearchEngine,
       walkthroughOnPagesStep: Bool, now: Date, historyTokens: [UUID: LazySearchIndexCache.Cached], domains: [String]?,
       precomputed: Precomputed?, tabIndexesLater: Bool = false, alreadyExcludedPrivate: Bool = false, historyAlreadySorted: Bool = false) {
    let shown = alreadyExcludedPrivate
      ? (workspaces: workspaces, tabs: tabs, recentlyClosedTabs: recentlyClosedTabs)
      : Self.excludingPrivate(workspaces: workspaces, currentWorkspaceID: currentWorkspaceID, tabs: tabs, recentlyClosedTabs: recentlyClosedTabs)
    self.workspaces = shown.workspaces; self.currentWorkspaceID = currentWorkspaceID; self.tabs = shown.tabs
    self.recentlyClosedTabs = shown.recentlyClosedTabs
    self.primaryTabID = primaryTabID; self.secondaryTabID = secondaryTabID
    self.history = historyAlreadySorted ? history : Self.sortedByScore(history)
    self.currentWorkspaceTopHits = currentWorkspaceTopHits; self.commands = commands; self.extensions = extensions
    self.searchEngine = searchEngine; self.walkthroughOnPagesStep = walkthroughOnPagesStep
    buildIndexes(now: now, historyTokens: historyTokens, domains: domains, precomputed: precomputed, tabIndexesLater: tabIndexesLater)
  }

  /// Private browsing stays in private workspaces (nothing of it is tracked, "including history or suggestions in
  /// the lazy search"): with a normal workspace current, private pages (open, pending deletion or closed) and private
  /// workspaces are left out, so no section can list them. With a private workspace current nothing is left out (the
  /// summaries keep `isPrivate` for whatever that view decides to show).
  /// Either way, pages of a workspace not among `workspaces` (an archived one) are left out of `tabs`.
  static func excludingPrivate(workspaces: [WorkspaceSummary], currentWorkspaceID: UUID?, tabs: [TabSummary], recentlyClosedTabs: [TabSummary])
    -> (workspaces: [WorkspaceSummary], tabs: [TabSummary], recentlyClosedTabs: [TabSummary]) {
    // An archived workspace's pages aren't open anywhere (`tabs` has them for the Archived Workspaces modal): they come
    // up as history, like any closed page.
    let openIDs = Set(workspaces.lazy.filter { $0.archivedAt == nil }.map(\.id))
    let isOpen: (TabSummary) -> Bool = { $0.workspaceID.map(openIDs.contains) ?? true }
    let tabs = tabs.allSatisfy(isOpen) ? tabs : tabs.filter(isOpen)
    let hasPrivateWorkspace = workspaces.contains(where: \.isPrivate)
    guard hasPrivateWorkspace || tabs.contains(where: \.isPrivate) || recentlyClosedTabs.contains(where: \.isPrivate) else {
      return (workspaces, tabs, recentlyClosedTabs)
    }
    let privateIDs = hasPrivateWorkspace ? Set(workspaces.filter(\.isPrivate).map(\.id)) : []
    if let currentWorkspaceID, privateIDs.contains(currentWorkspaceID) { return (workspaces, tabs, recentlyClosedTabs) }
    let isNormal: (TabSummary) -> Bool = { !$0.isPrivate && !($0.workspaceID.map(privateIDs.contains) ?? false) }
    return (hasPrivateWorkspace ? workspaces.filter { !$0.isPrivate } : workspaces, tabs.filter(isNormal), recentlyClosedTabs.filter(isNormal))
  }

  /// Tabs that are recently closed or pending deletion.
  static func pendingTabIDs(tabs: [TabSummary], recentlyClosedTabs: [TabSummary]) -> Set<UUID> {
    Set(tabs.filter(\.isPendingDeletion).map(\.id)).union(recentlyClosedTabs.map(\.id))
  }

  /// `historyEntries()` is expected sorted by score already; only sort when it isn't (the same array is returned then).
  static func sortedByScore(_ history: [HistoryEntry]) -> [HistoryEntry] {
    LazySearchRanking.isSortedByScore(history) ? history : LazySearchRanking.stableSorted(history) { $0.visitScore > $1.visitScore }
  }

  /// Fills the caches `capture` reads from history (tokens, ranked domains, positions, candidates), computing them off
  /// the main actor. Call once history is loaded, after large imports, and after E2E history seeding.
  @MainActor
  public static func prewarm(_ env: CommandEnvironment) async {
    let ctx = env.context
    // A reload while the history read here is merged and tokenized makes it stale: the re-index then publishes nothing.
    let reloads = env.lazySearchCache.reloads
    let history = sortedByScore(await env.lazySearchCache.prewarmHistory(ctx.historyEntries(), merging: env.syntheticHistory))
    await env.lazySearchCache.prewarmIndexes(history: history, pendingTabIDs: [], now: env.now(), reloadsAtStart: reloads)
  }

  /// Builds ★'s index (`ShelfIndex`) for Shelves as they are now, off the main actor, so the next presentation finds it
  /// built. Call after Shelves load and after each change to them (`BrowserLibrary.onShelvesChange`).
  @MainActor
  public static func prewarmShelves(_ env: CommandEnvironment) async {
    guard let library = env.context.shelfLibrary else { return }
    await env.lazySearchCache.prewarmShelves(library)
  }

  /// An opening captures the app's pages and works out their search indexes (`tabByID`, `tabCandidates`,
  /// `tabEntryIndex`, Shelves' open pages: 10-15 ms with 1700 pages, half the snapshot) after its card's first frame
  /// (`CommandSystem`), or on first read: its first frame doesn't read them. Off with `DEW_COMMAND_OPEN_OLD=1`: worked
  /// out in the capture, before the card, as before.
  @MainActor public static var buildsTabIndexesLater = ProcessInfo.processInfo.environment["DEW_COMMAND_OPEN_OLD"] != "1"

  /// An opening reads the history as last indexed off the main actor when a newer one waits to be indexed
  /// (`capture(indexedHistoryOnly:)`). Set by the app, which keeps history indexed (`CommandSystem.install`); off
  /// elsewhere and with `DEW_COMMAND_OPEN_OLD=1`: the new one is indexed in the capture.
  @MainActor public static var opensOnIndexedHistory = false

  /// Captures the app state for a new Lazy Search presentation. What only depends on history (tokens, ranked domains,
  /// positions, candidates) and the tokens of unchanged tabs / command rows come from `env.lazySearchCache`.
  /// `tabIndexesLater`: the pages' search indexes are worked out on first read or `makeTabIndexes()` (same values).
  /// `indexedHistoryOnly`: when history changed since it was last indexed off the main actor (a visit recorded a moment
  /// ago), the snapshot reads the history as last indexed (`LazySearchIndexCache.indexedHistory`) instead of indexing
  /// the new one in the opening's key handler; `historyBehind` says so, and the caller has it indexed
  /// (`LazySearchModel`).
  @MainActor
  public static func capture(_ env: CommandEnvironment, tabIndexesLater: Bool = false, indexedHistoryOnly: Bool = false) -> LazySearchSnapshot {
    let ctx = env.context
    let cache = env.lazySearchCache
    let previousCommands = cache.commandRows
    var nextCommandRows: [CommandID: CommandRowSnapshot] = [:]
    let paletteCommands = env.commandBarCommands()
    nextCommandRows.reserveCapacity(paletteCommands.count)
    var commands: [CommandRowSnapshot] = []
    commands.reserveCapacity(paletteCommands.count)
    for cmd in paletteCommands {
      let snap = CommandRowSnapshot(id: cmd.id, row: cmd.row, keycaps: cmd.shortcutStrings, previous: previousCommands[cmd.id])
      commands.append(snap)
      if nextCommandRows[cmd.id] == nil { nextCommandRows[cmd.id] = snap }
    }
    cache.commandRows = nextCommandRows
    let rawHistory = cache.history(ctx.historyEntries(), merging: env.syntheticHistory)
    var history: [HistoryEntry]
    var historyBehind = false
    if indexedHistoryOnly, !cache.isIndexed(rawHistory), let indexed = cache.indexedHistory, cache.isIndexed(indexed) {
      history = indexed
      historyBehind = true
    } else {
      history = cache.sortedByScore(rawHistory)
    }
    cache.update(history)
    // (Filtered here too, so the cached history candidates are built for the tabs the snapshot keeps.)
    let shown = excludingPrivate(workspaces: ctx.workspaces, currentWorkspaceID: ctx.currentWorkspaceID, tabs: ctx.tabs,
                                 recentlyClosedTabs: ctx.recentlyClosedTabs)
    let tabs = shown.tabs
    let closed = shown.recentlyClosedTabs
    let pending = pendingTabIDs(tabs: tabs, recentlyClosedTabs: closed)
    let now = env.now()
    let rankedDomains = cache.rankedDomainsWithSet(history, now: now)
    let precomputed = Precomputed(positions: cache.historyPositions(history),
                                  candidates: cache.historyCandidates(history, pendingTabIDs: pending),
                                  tabTokens: cache.tabTokens,
                                  pendingTabIDs: pending,
                                  domainSet: rankedDomains.domainSet)
    // Indexed here, in full: the next opening can read it while a newer one waits.
    if !historyBehind { cache.noteIndexed(history) }
    var snapshot = LazySearchSnapshot(
      workspaces: shown.workspaces, currentWorkspaceID: ctx.currentWorkspaceID, tabs: tabs, recentlyClosedTabs: closed,
      primaryTabID: ctx.primaryTabID, secondaryTabID: ctx.secondaryTabID, history: history,
      currentWorkspaceTopHits: ctx.currentWorkspaceID.map { ctx.workspaceTopHits($0) } ?? [], commands: commands,
      extensions: env.activeExtensions, searchEngine: env.settings.settings.preferredSearchEngine,
      walkthroughOnPagesStep: ctx.chrome.walkthroughOnPagesStep,
      now: now, historyTokens: cache.table, domains: rankedDomains.domains, precomputed: precomputed,
      tabIndexesLater: tabIndexesLater, alreadyExcludedPrivate: true,
      historyAlreadySorted: !historyBehind || cache.isSorted(history))
    cache.tabTokenSource = snapshot.tabTokenSource
    snapshot.historyBehind = historyBehind
    snapshot.domainAppIDs = rankedDomains.domainAppIDs
    snapshot.setCachedSiteIndex(cache.siteIndex(for: history))
    snapshot.folders = ctx.folders.filter { snapshot.workspaceByID[$0.workspaceID] != nil }
    snapshot.currencyRates = env.backend?.currencyRates.rates
    snapshot.askDewOn = env.backend?.ai.isOn(.chat) ?? true
    snapshot.reports = cache.reportSummaries(env.backend?.reports.reports ?? [])
    snapshot.favorites = ctx.favoriteIDs.compactMap { ctx.tab($0) }
    // An agent on a page this bar doesn't list (a private page, from a normal workspace) says neither the page nor its
    // question: either could tell what's on it.
    // (Found in the lists, not `tabByID`: that would work the page indexes out before the card.)
    snapshot.agents = (env.lazySearchAgents?() ?? []).map { agent in
      guard let tabID = agent.tabID, !snapshot.tabs.contains(where: { $0.id == tabID }),
            !snapshot.recentlyClosedTabs.contains(where: { $0.id == tabID }) else { return agent }
      var hidden = agent
      hidden.tabID = nil
      hidden.status = agent.isAsking ? "asks you something on a private page" : "working on a private page"
      return hidden
    }
    if let count = ctx.pasteboardTextChangeCount() {
      if env.copySeen?.count != count { env.copySeen = (count, now, false) }
      snapshot.freshCopy = env.copySeen.map { !$0.done && now.timeIntervalSince($0.at) < 300 } ?? false
    }
    if let library = ctx.shelfLibrary {
      let id = ObjectIdentifier(library)
      // Usually built already, off the main actor, right after the change (`prewarmShelves`).
      if cache.shelfIndex?.libraryID != id || cache.shelfIndex?.version != library.shelvesVersion {
        cache.shelfIndex = ShelfIndex(pages: library.shelvedPagesInOrder, places: library.shelfPlaces, libraryID: id,
                                      version: library.shelvesVersion, previous: cache.shelfIndex)
      }
      snapshot.setShelves(cache.shelfIndex ?? ShelfIndex(), later: tabIndexesLater)
    }
    // A suggestion of Dew's own (a site's is a toast and its site menu). Not in incognito, nor while an agent is at work.
    if let suggestions = env.suggestions, !snapshot.isPrivateWorkspace, !snapshot.agents.contains(where: \.isWorking) {
      if let s = suggestions.offer(at: .commandBar) {
        snapshot.suggestion = LazySearchSuggestion(id: s.id, title: s.title, detail: s.detail, actionTitle: s.actionTitle, icon: s.icon)
        suggestions.shown(s)
      }
    }
    return snapshot
  }

  /// Takes Shelves in, and finds which of their pages are open now. An open page on Shelves keeps the small lift a
  /// tagged one had (`SearchCandidate.isSaved`).
  mutating func setShelves(_ index: ShelfIndex, later: Bool = false) {
    shelf = index
    let (tabs, pending, indexes, known) = (tabs, pendingTabIDs, tabIndexes, knownTabTokens)
    openTabKeys = Later(now: !later) {
      let cachedTokens = indexes.ifMade?.tokens ?? known
      var openTabs: [String: UUID] = [:]
      openTabs.reserveCapacity(tabs.count)
      for tab in tabs where !tab.isPendingDeletion && !pending.contains(tab.id) {
        guard let url = tab.url else { continue }
        let key: String
        if let cached = cachedTokens[tab.id], cached.url == url {
          key = cached.addressKey
        } else {
          key = ShelfItem.addressKey(url)
        }
        if openTabs[key] == nil { openTabs[key] = tab.id }
      }
      return openTabs
    }
    guard !index.pathByKey.isEmpty else { return }
    // On the tab candidates as they're worked out (`tabIndexes`: maybe later, `tabIndexesLater`).
    let paths = index.pathByKey
    tabIndexes = Later(now: !later) {
      var out = indexes.value
      for i in out.candidates.indices {
        let key = out.candidateAddressKeys[i]
        out.candidates[i].isSaved = !key.isEmpty && paths[key] != nil
      }
      return out
    }
  }

  /// The places under `scopeID` (every one for nil), in the picker's order: a shelf, then its folders.
  public func shelfPlaces(under scopeID: String?) -> [ShelfPlace] {
    guard let scopeID else { return shelf.places }
    let byID = Dictionary(shelf.places.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return shelf.places.filter { place in
      var parent = place.parentID
      var steps = 0
      while let id = parent, steps <= ShelfItem.maxDepth {
        if id == scopeID { return true }
        parent = byID[id]?.parentID
        steps += 1
      }
      return false
    }
  }

  /// The place `id` is in (nil for a shelf, or when it's gone): ⌫ in ★ steps back out to it.
  public func shelfPlaceParent(of id: String) -> ShelfPlace? {
    guard let parentID = shelf.places.first(where: { $0.id == id })?.parentID else { return nil }
    return shelf.places.first { $0.id == parentID }
  }

  /// The ★ chip of a page at `url` ("Recipes › Baking"), when it's on Shelves.
  public func shelfPath(for url: URL?) -> String? { url.flatMap { shelf.pathByKey[ShelfItem.addressKey($0)] } }

  public var currentWorkspace: WorkspaceSummary? { currentWorkspaceID.flatMap { workspaceByID[$0] } }
  public var visibleWorkspaces: [WorkspaceSummary] { workspaces }
  public var isPrivateWorkspace: Bool { currentWorkspace?.isPrivate ?? false }

  /// A history row's title: tab custom title › tab title › history custom title › last non-empty visit title.
  public static func title(tab: TabSummary?, entry: HistoryEntry?) -> String {
    if let tab {
      if let overridden = tab.overriddenTitle { return overridden }
      if !tab.title.isEmpty || entry == nil { return tab.title }
    }
    return entry?.displayTitle ?? ""
  }

  /// A history item is "open" while one of its visits belongs to a tab that isn't pending deletion.
  public func isOpen(_ entry: HistoryEntry) -> Bool {
    entry.linkedTabIDs.contains { !pendingTabIDs.contains($0) }
  }

  /// The most recent tab (open or recently closed) showing a history item.
  public func linkedTab(of entry: HistoryEntry) -> TabSummary? {
    entry.linkedTabIDs.reversed().lazy.compactMap { tabByID[$0] }.first
  }

  /// The page a ranked candidate stands for (`t<i>` = `tabs[i]`, `h<i>` = `history[i]`).
  public func topHit(forKey key: String) -> TopHit? {
    guard let index = Int(key.dropFirst()) else { return nil }
    switch key.first {
    case "t":
      guard tabs.indices.contains(index) else { return nil }
      let tab = tabs[index]
      let entry = tabEntryIndex[index].map { history[$0] }
      guard let url = entry?.url ?? tab.url else { return nil }
      return TopHit(entry: entry, tab: tab, title: Self.title(tab: tab, entry: entry), url: url)
    case "h":
      guard history.indices.contains(index) else { return nil }
      let entry = history[index]
      return TopHit(entry: entry, tab: nil, title: entry.displayTitle, url: entry.url)
    case "s":
      guard shelvedPages.indices.contains(index), let url = shelvedPages[index].page.url else { return nil }
      return TopHit(entry: nil, tab: nil, title: shelvedPages[index].page.displayTitle, url: url)
    default:
      return nil
    }
  }

  /// History items that aren't open, as ranking candidates (`h<i>` keys).
  public struct HistoryCandidates: Sendable {
    public var pages: [LazySearchRanking.SearchCandidate] = []
    /// The entries here that are linked to tabs: their places in `pages` and the tabs.
    private var linked: [(index: Int, tabs: [UUID])] = []
    /// All tab ids linked to at least one entry in `linked`: pending deletions outside this set cannot affect
    /// `excludingOpenTabs(pendingTabIDs:)` (for example Esc closing a fresh New Page after ⌘T).
    public private(set) var linkedTabIDs: Set<UUID> = []

    /// History entries that aren't an open tab's (one linked to a tab that isn't pending deletion is left out).
    public init(history: [HistoryEntry], pendingTabIDs: Set<UUID>, historyTokens: [UUID: LazySearchIndexCache.Cached]) {
      self = HistoryCandidates(allOf: history, historyTokens: historyTokens).excludingOpenTabs(pendingTabIDs: pendingTabIDs)
    }

    /// Every history entry, open tabs' too: what's cached across presentations (`LazySearchIndexCache`), since the
    /// pending-deletion tabs change at every ⌘T (Esc closes its fresh New Page) and the build is the costly part.
    public init(allOf history: [HistoryEntry], historyTokens: [UUID: LazySearchIndexCache.Cached]) {
      pages.reserveCapacity(history.count)
      for (index, entry) in history.enumerated() {
        let title = entry.displayTitle
        let cached = historyTokens[entry.id].flatMap { $0.title == title ? $0.tokens : nil }
        let candidate = LazySearchRanking.SearchCandidate(
          url: entry.url, title: title, visitCountScore: entry.visitScore,
          hasOverriddenTitle: entry.overriddenTitle != nil, isInCurrentWorkspace: false, isOpenTab: false, key: "h\(index)", tokens: cached)
        if !entry.linkedTabIDs.isEmpty {
          linked.append((pages.count, entry.linkedTabIDs))
          linkedTabIDs.formUnion(entry.linkedTabIDs)
        }
        pages.append(candidate)
      }
    }

    /// Subset of `pendingTabIDs` that are actually linked to history entries.
    public func effectivePendingTabIDs(from pendingTabIDs: Set<UUID>) -> Set<UUID> {
      guard !pendingTabIDs.isEmpty, !linkedTabIDs.isEmpty else { return [] }
      var out: Set<UUID> = []
      for id in pendingTabIDs where linkedTabIDs.contains(id) { out.insert(id) }
      return out
    }

    /// Without the entries linked to a tab that isn't pending deletion (an open tab is offered as itself).
    public func excludingOpenTabs(pendingTabIDs: Set<UUID>) -> HistoryCandidates {
      let drop = Set(linked.lazy.filter { $0.tabs.contains { !pendingTabIDs.contains($0) } }.map(\.index))
      var result = HistoryCandidates()
      result.pages = drop.isEmpty ? pages : pages.enumerated().compactMap { drop.contains($0.offset) ? nil : $0.element }
      return result
    }

    private init() {}
  }

  /// Normalizes relative `URL(string:relativeTo:)` values so `URL` dictionary/set lookups match `absoluteString` equivalence.
  static func urlKey(_ url: URL) -> URL { url.baseURL == nil ? url : url.absoluteURL }

  /// Positions in the history list: of each id (last occurrence) and of each URL (first occurrence).
  public struct HistoryPositions: Sendable {
    public var byID: [UUID: Int] = [:]
    public var byURL: [URL: Int] = [:]

    public init(history: [HistoryEntry]) {
      byID.reserveCapacity(history.count)
      byURL.reserveCapacity(history.count)
      for (index, entry) in history.enumerated() {
        byID[entry.id] = index
        let key = LazySearchSnapshot.urlKey(entry.url)
        if byURL[key] == nil { byURL[key] = index }
      }
    }
  }

  private mutating func buildIndexes(now: Date, historyTokens: [UUID: LazySearchIndexCache.Cached], domains precomputedDomains: [String]?,
                                     precomputed: Precomputed?, tabIndexesLater: Bool = false) {
    workspaceByID = Dictionary(workspaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    pendingTabIDs = precomputed?.pendingTabIDs ?? Self.pendingTabIDs(tabs: tabs, recentlyClosedTabs: recentlyClosedTabs)
    // The pages in front, as `tabByID` has them (its first of `tabs + recentlyClosedTabs` with the id).
    for id in [primaryTabID, secondaryTabID].compactMap({ $0 }) where frontTabs[id] == nil {
      frontTabs[id] = .some(tabs.first(where: { $0.id == id }) ?? recentlyClosedTabs.first(where: { $0.id == id }))
    }

    // Everything they're worked out from, as it is now (a later change to the snapshot's own values doesn't count, as
    // when they were worked out here).
    let (tabs, recentlyClosedTabs, history, currentWorkspaceID) = (tabs, recentlyClosedTabs, history, currentWorkspaceID)
    let positions = precomputed?.positions
    let knownTokens = precomputed?.tabTokens ?? [:]
    // Kept only while they're to be worked out: what the next snapshot starts from meanwhile (`TabTokenSource`).
    knownTabTokens = tabIndexesLater ? knownTokens : [:]
    tabIndexes = Later(now: !tabIndexesLater) {
      Self.tabIndexes(tabs: tabs, recentlyClosedTabs: recentlyClosedTabs, history: history,
                      positions: positions ?? HistoryPositions(history: history), knownTokens: knownTokens,
                      currentWorkspaceID: currentWorkspaceID)
    }

    let candidates = precomputed?.candidates ?? HistoryCandidates(history: history, pendingTabIDs: pendingTabIDs, historyTokens: historyTokens)
    historyCandidates = candidates.pages

    domains = precomputedDomains
      ?? LazySearchRanking.rankDomains(history: LazySearchRanking.domainInputs(from: history), defaults: LazySearchRanking.defaultDomains, now: now)
    domainSet = precomputed?.domainSet ?? Set(domains)
  }

  /// `tabByID`, `tabEntryIndex`, `tabCandidates` and their tokens, from the snapshot's values (`buildIndexes`).
  private static func tabIndexes(tabs: [TabSummary], recentlyClosedTabs: [TabSummary], history: [HistoryEntry], positions: HistoryPositions,
                                 knownTokens: [UUID: TabTokens], currentWorkspaceID: UUID?) -> TabIndexes {
    var out = TabIndexes()
    var tabByID: [UUID: TabSummary] = [:]
    tabByID.reserveCapacity(tabs.count + recentlyClosedTabs.count)
    for tab in tabs where tabByID[tab.id] == nil { tabByID[tab.id] = tab }
    for tab in recentlyClosedTabs where tabByID[tab.id] == nil { tabByID[tab.id] = tab }
    out.tabByID = tabByID

    // History item of each tab: its linked entry, else (tabs the app didn't link) the first entry with its URL. A linked
    // tab whose entry is missing falls back to the URL only when an unlinked tab has that URL (rare: built on demand).
    var unlinkedURLs: Set<URL>?
    let entryIndex: [Int?] = tabs.map { tab in
      guard let url = tab.url else { return tab.historyEntryID.flatMap { positions.byID[$0] } }
      let key = Self.urlKey(url)
      guard let entryID = tab.historyEntryID else { return positions.byURL[key] }
      if let index = positions.byID[entryID] { return index }
      if unlinkedURLs == nil { unlinkedURLs = Set(tabs.filter { $0.historyEntryID == nil }.compactMap { $0.url.map(Self.urlKey) }) }
      return unlinkedURLs!.contains(key) ? positions.byURL[key] : nil
    }
    out.entryIndex = entryIndex

    // New pages never match.
    var usedTokens: [UUID: TabTokens] = [:]
    usedTokens.reserveCapacity(tabs.count)
    var candidates: [LazySearchRanking.SearchCandidate] = []
    candidates.reserveCapacity(tabs.count)
    var addressKeys: [String] = []
    addressKeys.reserveCapacity(tabs.count)
    for index in tabs.indices {
      let tab = tabs[index]
      guard !tab.isNewPage else { continue }
      let entry = entryIndex[index].map { history[$0] }
      guard let url = entry?.url ?? tab.url else { continue }
      let title = Self.title(tab: tab, entry: entry)
      let tokens: LazySearchRanking.CandidateTokens
      let addressKey: String
      if let known = knownTokens[tab.id], known.url == url {
        addressKey = known.addressKey
        tokens = known.title == title ? known.tokens : LazySearchRanking.CandidateTokens(title: title, url: url)
      } else {
        addressKey = ShelfItem.addressKey(url)
        tokens = LazySearchRanking.CandidateTokens(title: title, url: url)
      }
      usedTokens[tab.id] = TabTokens(title: title, url: url, tokens: tokens, addressKey: addressKey)
      addressKeys.append(addressKey)
      candidates.append(LazySearchRanking.SearchCandidate(
        url: url, title: title, visitCountScore: entry?.visitScore ?? 0,
        hasOverriddenTitle: tab.overriddenTitle != nil, isInCurrentWorkspace: tab.workspaceID == currentWorkspaceID, isOpenTab: true,
        key: "t\(index)", tokens: tokens))
    }
    out.candidates = candidates
    out.candidateAddressKeys = addressKeys
    out.tokens = usedTokens
    return out
  }
}

/// A value worked out on first read (or at once), then kept: copies of the snapshot share it, and it's worked out once
/// whichever copy reads it first. Its work reads only what it was given, so when it runs doesn't change what it is.
final class Later<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var make: (@Sendable () -> Value)?
  private var made: Value?

  init(value: Value) { made = value }

  /// `now`: worked out here, as before (`DEW_COMMAND_OPEN_OLD=1`, or a snapshot made outside an opening).
  init(now: Bool, _ make: @escaping @Sendable () -> Value) {
    if now { made = make() } else { self.make = make }
  }

  var value: Value {
    lock.lock()
    defer { lock.unlock() }
    if let made { return made }
    let value = make!()
    made = value
    make = nil
    return value
  }

  var ifMade: Value? { lock.lock(); defer { lock.unlock() }; return made }
  var isMade: Bool { ifMade != nil }
}
