import Foundation

/// Tokenized history titles/hosts and history-derived indexes kept across Lazy Search presentations.
/// Opening the bar then only redoes work for what changed: entries whose
/// title changed are re-tokenized, and the O(history) derived lists are rebuilt only when the history array itself
/// changed (see `ArrayIdentity`).
@MainActor
public final class LazySearchIndexCache {
  public struct Cached: Sendable {
    public let title: String
    public let tokens: LazySearchRanking.CandidateTokens
  }

  public private(set) var table: [UUID: Cached] = [:]

  public init() {}

  private var domainCache: (history: ArrayIdentity<HistoryEntry>, hour: Int, fingerprint: Int, domains: [String], domainSet: Set<String>, domainAppIDs: Set<String>)?

  /// Ranked autocomplete domains, recomputed when the history's size/scores change or at most hourly (time decay).
  public func rankedDomains(_ entries: [HistoryEntry], now: Date) -> [String] {
    rankedDomainsWithSet(entries, now: now).domains
  }

  private nonisolated static func domainHour(_ now: Date) -> Int {
    Int(floor(now.timeIntervalSince1970 / 3600))
  }

  private nonisolated static func appIDs(forDomains domains: [String]) -> Set<String> {
    var ids = Set<String>()
    for domain in domains {
      if let app = AppScopes.app(forHost: domain) { ids.insert(app.id) }
    }
    return ids
  }

  /// Ranked autocomplete domains, their set, and their matching catalog app IDs, hitting in O(1) when the history array
  /// identity and hour are unchanged.
  func rankedDomainsWithSet(_ entries: [HistoryEntry], now: Date) -> (domains: [String], domainSet: Set<String>, domainAppIDs: Set<String>) {
    let hour = Self.domainHour(now)
    if let domainCache, domainCache.hour == hour, domainCache.history.matches(entries) {
      return (domainCache.domains, domainCache.domainSet, domainCache.domainAppIDs)
    }
    let fingerprint = Self.domainFingerprint(entries, hour: hour)
    if let domainCache, domainCache.hour == hour, domainCache.fingerprint == fingerprint {
      self.domainCache = (ArrayIdentity(entries), hour, fingerprint, domainCache.domains, domainCache.domainSet, domainCache.domainAppIDs)
      return (domainCache.domains, domainCache.domainSet, domainCache.domainAppIDs)
    }
    let domains = Self.rankDomains(entries, now: now)
    let domainSet = Set(domains)
    let domainAppIDs = Self.appIDs(forDomains: domains)
    domainCache = (ArrayIdentity(entries), hour, fingerprint, domains, domainSet, domainAppIDs)
    return (domains, domainSet, domainAppIDs)
  }

  private nonisolated static func domainFingerprint(_ entries: [HistoryEntry], now: Date) -> Int {
    domainFingerprint(entries, hour: domainHour(now))
  }

  private nonisolated static func domainFingerprint(_ entries: [HistoryEntry], hour: Int) -> Int {
    var fingerprint = entries.count &* 31 &+ hour
    for entry in entries { fingerprint = fingerprint &* 31 &+ Int(entry.visitScore) }
    return fingerprint
  }

  private nonisolated static func rankDomains(_ entries: [HistoryEntry], now: Date) -> [String] {
    LazySearchRanking.rankDomains(history: LazySearchRanking.domainInputs(from: entries), defaults: LazySearchRanking.defaultDomains, now: now)
  }

  /// History array whose entries all have current tokens in `table` (skips the O(n) title check when unchanged).
  private var tokenizedHistory = ArrayIdentity<HistoryEntry>()

  /// Tokenizes missing / retitled entries synchronously.
  public func update(_ entries: [HistoryEntry]) {
    guard !tokenizedHistory.matches(entries) else { return }
    for entry in entries {
      let title = entry.displayTitle
      if table[entry.id]?.title != title {
        table[entry.id] = Cached(title: title, tokens: LazySearchRanking.CandidateTokens(title: title, url: entry.url))
      }
    }
    tokenizedHistory = ArrayIdentity(entries)
  }

  /// Tokenizes missing / retitled entries off the main actor (finding them too), then merges.
  public func prewarm(_ entries: [HistoryEntry]) async {
    guard !tokenizedHistory.matches(entries) else { return }
    let known = table
    let computed = await Task.detached(priority: .utility) {
      entries.compactMap { entry -> (UUID, Cached)? in
        let title = entry.displayTitle
        guard known[entry.id]?.title != title else { return nil }
        return (entry.id, Cached(title: title, tokens: LazySearchRanking.CandidateTokens(title: title, url: entry.url)))
      }
    }.value
    for (id, cached) in computed where table[id]?.title != cached.title { table[id] = cached }
    // Every entry now has the tokens of its current title (candidates still compare titles before using a token).
    tokenizedHistory = ArrayIdentity(entries)
  }

  /// Builds everything a presentation derives from `history` (tokens, ranked domains, positions, candidates) off the main
  /// actor, so the next Lazy Search finds it cached. Call after history loads / large imports / E2E seeding; `history`
  /// is the list `LazySearchSnapshot.capture` will read (`history(_:merging:)`, sorted).
  /// Everything is published together at the end, so an opening meanwhile still finds the last indexed history whole
  /// (its tokens too); and nothing is, when history was reloaded meanwhile (`forgetIndexedHistory`): built from the
  /// list before, it may hold removed pages.
  /// `reloadsAtStart`: `reloads` when `history` was read, if that was before an await (`LazySearchSnapshot.prewarm`).
  public func prewarmIndexes(history: [HistoryEntry], pendingTabIDs: Set<UUID>, now: Date, reloadsAtStart: Int? = nil) async {
    let generation = reloadsAtStart ?? reloads
    guard generation == reloads else { return }
    let hour = Self.domainHour(now)
    if isIndexed(history), siteIndexHistory.matches(history),
       let domainCache, domainCache.hour == hour,
       domainCache.history.matches(history) || domainCache.fingerprint == Self.domainFingerprint(history, hour: hour) {
      indexedHistory = history
      return   // already built for this history
    }
    let known = table
    let built = await Task.detached(priority: .utility) {
      var tokens = known
      let retitled = history.compactMap { entry -> (UUID, Cached)? in
        let title = entry.displayTitle
        guard known[entry.id]?.title != title else { return nil }
        return (entry.id, Cached(title: title, tokens: LazySearchRanking.CandidateTokens(title: title, url: entry.url)))
      }
      for (id, cached) in retitled { tokens[id] = cached }
      let domains = Self.rankDomains(history, now: now)
      return (retitled: retitled, isSorted: LazySearchRanking.isSortedByScore(history),
              fingerprint: Self.domainFingerprint(history, hour: hour), domains: domains, domainSet: Set(domains),
              domainAppIDs: Self.appIDs(forDomains: domains),
              positions: LazySearchSnapshot.HistoryPositions(history: history),
              candidates: LazySearchSnapshot.HistoryCandidates(allOf: history, historyTokens: tokens),
              sites: SiteSearch.SiteIndex(history: history))
    }.value
    builtForTests?()
    guard generation == reloads else { return }
    for (id, cached) in built.retitled where table[id]?.title != cached.title { table[id] = cached }
    tokenizedHistory = ArrayIdentity(history)
    if built.isSorted { sortedHistory = ArrayIdentity(history) }
    domainCache = (ArrayIdentity(history), hour, built.fingerprint, built.domains, built.domainSet, built.domainAppIDs)
    positions = built.positions
    positionsHistory = ArrayIdentity(history)
    allCandidates = built.candidates
    allCandidatesHistory = ArrayIdentity(history)
    candidates = nil
    siteIndexValue = built.sites
    siteIndexHistory = ArrayIdentity(history)
    learnedSitesCache = nil
    modeSitesCache = nil
    indexedHistory = history
  }

  // MARK: - The history last indexed off the main actor

  /// The history every history-derived list was last built for off the main actor (`prewarmIndexes`): tokens,
  /// positions, candidates and sites. An opening can read it while a newer history waits to be indexed
  /// (`LazySearchSnapshot.capture(indexedHistoryOnly:)`): visits recorded in the last moments are missing from its rows
  /// until the next one, and rebuilding everything for them in the opening's key handler held the keys typed behind it
  /// (measured 2026-11-19: about a second with a full history, every time right after naming a new workspace).
  public private(set) var indexedHistory: [HistoryEntry]?

  /// History was reloaded (pages removed, cleared, a sync): the last indexed history may hold pages that are gone, so
  /// no opening reads it until it's indexed again.
  public func forgetIndexedHistory() {
    indexedHistory = nil
    reloads += 1
  }

  /// Reloads so far (`forgetIndexedHistory`): a re-index a reload overtook publishes nothing.
  public private(set) var reloads = 0
  /// Tests: runs when a re-index's lists are built, before they're published (a reload landing then).
  var builtForTests: (@MainActor () -> Void)?

  /// `history` was indexed in full on the main actor (a capture): it's the one to read while a newer one waits.
  func noteIndexed(_ history: [HistoryEntry]) {
    if isIndexed(history) { indexedHistory = history }
  }

  /// Every list a capture derives from `history` is built for it already.
  public func isIndexed(_ history: [HistoryEntry]) -> Bool {
    tokenizedHistory.matches(history) && positions != nil && positionsHistory.matches(history)
      && allCandidates != nil && allCandidatesHistory.matches(history)
  }

  private var siteIndexHistory = ArrayIdentity<HistoryEntry>()
  private var siteIndexValue: SiteSearch.SiteIndex?
  private var learnedSitesCache: (history: ArrayIdentity<HistoryEntry>, customKeys: Set<String>, off: Set<String>, sites: [SiteSearch])?
  private var modeSitesCache: (history: ArrayIdentity<HistoryEntry>, custom: [String: String], off: Set<String>, entries: [(site: SiteSearch, lowerName: String)])?

  /// Sites' names and searches (`SiteSearch.SiteIndex`) for `history`, when built for it already (`prewarmIndexes`).
  public func siteIndex(for history: [HistoryEntry]) -> SiteSearch.SiteIndex? {
    siteIndexHistory.matches(history) ? siteIndexValue : nil
  }

  /// Sites learned from `history`, cached across presentations while `history` and custom shortcut keys stay unchanged.
  func learnedSiteSearches(for history: [HistoryEntry], siteIndex: @autoclosure () -> SiteSearch.SiteIndex,
                           customShortcuts: [String: String], off: Set<String> = [], useCache: Bool = true) -> [SiteSearch] {
    let customKeys = Set(customShortcuts.keys)
    let matchesPrewarmed = useCache && siteIndexValue != nil && siteIndexHistory.matches(history)
    if matchesPrewarmed, let cached = learnedSitesCache,
       cached.history.matches(history), cached.customKeys == customKeys, cached.off == off {
      return cached.sites
    }
    // Every built-in keyword stays taken, a turned-off one too: it does nothing, never another site's search.
    let taken = Set(SiteSearch.builtIn.map(\.keyword)).union(customKeys)
    let resolvedIndex = (matchesPrewarmed ? siteIndexValue : nil) ?? siteIndex()
    let sites = resolvedIndex.learned(taken: taken, off: off)
    if matchesPrewarmed { learnedSitesCache = (ArrayIdentity(history), customKeys, off, sites) }
    return sites
  }

  /// Merged built-in, custom, and learned Site Searches with pre-lowercased names, cached across presentations while
  /// `history` and custom shortcuts stay unchanged.
  func modeSiteSearches(for history: [HistoryEntry], siteIndex: @autoclosure () -> SiteSearch.SiteIndex,
                        customShortcuts: [String: String], off: Set<String> = [], useCache: Bool = true) -> [(site: SiteSearch, lowerName: String)] {
    let matchesPrewarmed = useCache && siteIndexValue != nil && siteIndexHistory.matches(history)
    if matchesPrewarmed, let cached = modeSitesCache,
       cached.history.matches(history), cached.custom == customShortcuts, cached.off == off {
      return cached.entries
    }
    var sites = SiteSearch.builtIn.filter { customShortcuts[$0.keyword] == nil && !off.contains($0.keyword) }
    sites += customShortcuts.keys.sorted().compactMap { SiteSearch.match($0, custom: customShortcuts) }
    var keywords = Set(sites.map(\.keyword))
    var names = Set(sites.map { $0.name.lowercased() })
    for learned in learnedSiteSearches(for: history, siteIndex: siteIndex(), customShortcuts: customShortcuts, off: off, useCache: useCache) {
      if !keywords.contains(learned.keyword) && names.insert(learned.name.lowercased()).inserted {
        keywords.insert(learned.keyword)
        sites.append(learned)
      }
    }
    let entries = sites.map { ($0, $0.name.lowercased()) }
    if matchesPrewarmed { modeSitesCache = (ArrayIdentity(history), customShortcuts, off, entries) }
    return entries
  }

  // MARK: - Merged history (app history + E2E synthetic rows)

  private var mergeInputs = (real: ArrayIdentity<HistoryEntry>(), extra: ArrayIdentity<HistoryEntry>())
  private var merged: [HistoryEntry] = []

  /// `real + extra` ordered by `visitScore` descending exactly like a stable sort of the concatenation (ties keep
  /// `real` first, then input order); cached while both inputs are unchanged.
  public func history(_ real: [HistoryEntry], merging extra: [HistoryEntry]) -> [HistoryEntry] {
    guard !extra.isEmpty else { return real }
    if mergeInputs.real.matches(real), mergeInputs.extra.matches(extra) { return merged }
    merged = LazySearchRanking.stableMergedByScore(real, extra)
    mergeInputs = (ArrayIdentity(real), ArrayIdentity(extra))
    return merged
  }

  /// `history(_:merging:)`, merging off the main actor when the inputs changed.
  public func prewarmHistory(_ real: [HistoryEntry], merging extra: [HistoryEntry]) async -> [HistoryEntry] {
    guard !extra.isEmpty else { return real }
    if mergeInputs.real.matches(real), mergeInputs.extra.matches(extra) { return merged }
    let result = await Task.detached(priority: .utility) { LazySearchRanking.stableMergedByScore(real, extra) }.value
    merged = result
    mergeInputs = (ArrayIdentity(real), ArrayIdentity(extra))
    return result
  }

  // MARK: - History-derived lists

  private var allCandidatesHistory = ArrayIdentity<HistoryEntry>()
  private var allCandidates: LazySearchSnapshot.HistoryCandidates?
  private var candidatesPending: Set<UUID> = []
  private var candidates: LazySearchSnapshot.HistoryCandidates?

  /// The snapshot's history candidates (pages that aren't open). Every entry's candidate is cached while the history
  /// array is unchanged; filtering out open tabs only depends on pending-deletion tabs that are actually linked to a
  /// history entry, so closing an unused fresh New Page (⌘T + Esc) hits the cache in O(1) without copying all history
  /// candidates. Uses the tokens in `table` (run `update(_:)` for `history` first).
  public func historyCandidates(_ history: [HistoryEntry], pendingTabIDs: Set<UUID>) -> LazySearchSnapshot.HistoryCandidates {
    let all: LazySearchSnapshot.HistoryCandidates
    if let allCandidates, allCandidatesHistory.matches(history) {
      all = allCandidates
    } else {
      all = LazySearchSnapshot.HistoryCandidates(allOf: history, historyTokens: table)
      allCandidates = all
      allCandidatesHistory = ArrayIdentity(history)
      candidates = nil
    }
    let effectivePending = all.effectivePendingTabIDs(from: pendingTabIDs)
    if let candidates, candidatesPending == effectivePending { return candidates }
    let built = all.excludingOpenTabs(pendingTabIDs: effectivePending)
    candidates = built
    candidatesPending = effectivePending
    return built
  }

  /// Tokens of the last presentation's tab candidates and command rows (only those are kept).
  var tabTokens: [UUID: LazySearchSnapshot.TabTokens] { tabTokenSource?.tokens ?? [:] }
  var tabTokenSource: LazySearchSnapshot.TabTokenSource?
  /// Shelves for ★ (`LazySearchSnapshot.ShelfIndex`), as of their last change.
  var shelfIndex: LazySearchSnapshot.ShelfIndex?

  /// `shelfIndex` for `library` as it is now, all off the main actor: the walk over a copy of its rows (with its folder
  /// index when it has one), the tokens and the address keys. One built meanwhile for a later change (a capture,
  /// another prewarm) is kept.
  public func prewarmShelves(_ library: BrowserLibrary) async {
    await prewarmShelves(library, whileBuilding: nil)
  }

  /// `whileBuilding` (tests): runs once the build has its copy and is off the main actor, before its index can be kept.
  func prewarmShelves(_ library: BrowserLibrary, whileBuilding: (@MainActor () -> Void)?) async {
    let id = ObjectIdentifier(library)
    let version = library.shelvesVersion
    if shelfIndex?.libraryID == id, shelfIndex?.version == version { return }
    let items = library.shelfItems
    let children = library.shelfIndexCache
    let previous = shelfIndex
    let build = Task.detached(priority: .utility) {
      let tree = ShelfTree(items: items, children: children)
      return LazySearchSnapshot.ShelfIndex(pages: tree.pagesInOrder, places: tree.places, libraryID: id, version: version, previous: previous)
    }
    whileBuilding?()
    let built = await build.value
    guard shelfIndex?.libraryID != id || (shelfIndex?.version ?? -1) < version else { return }
    shelfIndex = built
  }
  /// History array already known to be sorted by `visitScore` descending (avoids an O(n) check on every opening).
  private var sortedHistory = ArrayIdentity<HistoryEntry>()

  /// Whether `entries` is already known to be sorted by descending `visitScore` (O(1) identity check).
  func isSorted(_ entries: [HistoryEntry]) -> Bool {
    sortedHistory.matches(entries)
  }

  func sortedByScore(_ entries: [HistoryEntry]) -> [HistoryEntry] {
    if sortedHistory.matches(entries) { return entries }
    let sorted = LazySearchSnapshot.sortedByScore(entries)
    sortedHistory = ArrayIdentity(sorted)
    return sorted
  }

  private var reportsIdentity = ArrayIdentity<DewReport>()
  private var cachedReports: [LazySearchSnapshot.ReportSummary] = []

  func reportSummaries(_ reports: [DewReport]) -> [LazySearchSnapshot.ReportSummary] {
    if reportsIdentity.matches(reports) { return cachedReports }
    let built = LazySearchSnapshot.ReportSummary.of(reports)
    reportsIdentity = ArrayIdentity(reports)
    cachedReports = built
    return built
  }

  var commandRows: [CommandID: LazySearchSnapshot.CommandRowSnapshot] = [:]

  private var positionsHistory = ArrayIdentity<HistoryEntry>()
  private var positions: LazySearchSnapshot.HistoryPositions?

  /// Position of every history id (last occurrence) and URL (first occurrence), cached per history array.
  public func historyPositions(_ history: [HistoryEntry]) -> LazySearchSnapshot.HistoryPositions {
    if let positions, positionsHistory.matches(history) { return positions }
    let built = LazySearchSnapshot.HistoryPositions(history: history)
    positions = built
    positionsHistory = ArrayIdentity(history)
    return built
  }
}

/// Identity of an array's storage, for "is this still the same array?" checks in O(1).
///
/// It keeps the array it was made from, so that storage can neither be freed and reused nor mutated in place (a
/// mutation by another owner copies it first): while this value lives, sharing storage means equal contents.
struct ArrayIdentity<Element> {
  private var array: [Element]?

  init() { array = nil }
  init(_ array: [Element]) { self.array = array }

  func matches(_ other: [Element]) -> Bool {
    guard let array, array.count == other.count else { return false }
    return array.withUnsafeBufferPointer { a in other.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress } }
  }
}
