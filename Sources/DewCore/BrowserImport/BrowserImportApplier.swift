import Foundation
import GRDB

/// Writes a `BrowserImportPayload` into Dew (the "import" half of the old migrators), without `try!` or main-thread
/// database work:
/// - history → history items + visits (score 100 per visit, like a real visit), de-duplicated on (URL, time) so a
///   re-import adds nothing;
/// - bookmarks → Shelves (`shelveBookmarks`: a shelf per folder, "Bar" and "Other" for loose pages, the Reading List to
///   Unsorted; no history items, no tags); a bookmarks bar with fewer than 30 pages also becomes a "Bookmarks bar" ⭐️
///   workspace;
/// - open tabs → one workspace per window / Arc or Zen space (pinned → pinned pages, folders → folders, the folders in
///   them → dividers, split views → side pages);
/// - Arc favorites / Zen essentials → favorites (the shared set; what doesn't fit goes in a "More favorites" folder of the
///   first new workspace, pinned);
/// - cookies → `cookieSink` (the engine's `setCookies`) with every attribute, in batches;
/// - passwords → `passwordSink` (Dew Keychain).
/// - each page's site icon, read from the browser's own icon store (`ImportedPageIcons`): its `faviconURL` (open
///   pages, favorites, the Favorites workspace, history items) and the icon's image in `iconStore`, so it shows before
///   the page is visited and offline. Shelf pages have no icon of their own: they show their site's.
/// Where one source profile's import lands (several profiles of a browser imported at once): Personal (the browser's
/// last-used profile, or the only one), or a Dew profile named after the source profile —
/// found by name on a re-import, else made — whose cookies, favorites and workspaces are its own. History, bookmarks and
/// passwords are shared (bookmarks on the same shelves).
public struct BrowserImportTarget: Sendable, Equatable {
  /// The source profile's name; nil: Personal.
  public var profileName: String?
  public init(profileName: String? = nil) {
    self.profileName = profileName
  }
  public static let personal = BrowserImportTarget()
}

@MainActor
public struct BrowserImportApplier {
  /// Old threshold for turning the bookmarks bar into a workspace.
  public static let favoritesWorkspaceLimit = 30
  static let cookieBatchSize = 500

  public let library: BrowserLibrary
  public let database: AppDatabase
  /// Dew's icon store (`FaviconLoader.diskCache`): the imported pages' icon images go in it (`storeIconImages`), so
  /// their rows show them before the network. Nil: only the pages' icon URLs come in.
  public let iconStore: FaviconStore?
  /// The source spaces earlier imports' workspaces came from, by workspace id ("dia:Default/<space id>";
  /// `ImportSpacesStore`): a space imported again joins the workspace made of it then (`earlierImport`), and only that one.
  public let earlierSpaces: [UUID: String]

  public init(library: BrowserLibrary, database: AppDatabase, iconStore: FaviconStore? = nil, earlierSpaces: [UUID: String] = [:]) {
    self.library = library
    self.database = database
    self.iconStore = iconStore
    self.earlierSpaces = earlierSpaces
  }

  /// Applies everything in `payload` into `target`. `cookieSink` receives `HTTPCookie`s for a Chromium profile (the
  /// target's) and returns how many were stored; `passwordSink` the logins, returning how many were saved.
  public func apply(_ payload: BrowserImportPayload, into target: BrowserImportTarget = .personal,
                    cookieSink: (([HTTPCookie], ProfileKind) async -> Int)? = nil,
                    passwordSink: (([ImportedPassword]) async -> Int)? = nil) async throws -> BrowserImportSummary {
    // A Dew profile is made only for a source profile that brings something of its own (windows or spaces, a bookmarks
    // bar, favorites, cookies): one with only history or bookmarks shares those and makes none.
    let ownsSomething = !payload.session.isEmpty || !payload.favorites.isEmpty || !payload.cookies.isEmpty
      || !(payload.bookmarks?.bar.isEmpty ?? true)
    let profile = target.profileName == nil || ownsSomething ? dewProfile(for: target, browser: payload.browser) : nil
    var summary = BrowserImportSummary(browser: payload.browser)
    summary.succeeded = payload.succeeded
    summary.failures = payload.failures
    // Each extension's own data goes to the profile its cookies go to (below).
    let dataProfile = (profile?.engineProfile).flatMap { if case .isolated(let id) = $0 { id } else { nil } }
    summary.extensions = payload.extensions.map { ext in
      var ext = ext
      for i in ext.data.indices { ext.data[i].isolatedProfileID = dataProfile }
      return ext
    }

    let history = payload.history
    let bookmarks = payload.bookmarks
    let icons = payload.pageIcons
    // The pages' icon images first, off the main thread, so the rows made below find them on disk.
    if let iconStore, !icons.images.isEmpty {
      _ = await Task.detached(priority: .utility) { Self.storeIconImages(icons, in: iconStore) }.value
    }
    if !history.isEmpty {
      let counts = try await database.writer.write { db in try Self.writeHistory(history, icons: icons, in: db) }
      summary.historyItems = counts.items
      summary.visits = counts.visits
    }
    // Bookmarks go on Shelves, not into history and tags: a several-profile import's
    // bookmarks share the shelves (a folder of the same name, a page already there, adds nothing).
    if let bookmarks {
      let counts = shelveBookmarks(bookmarks, source: payload.browser.displayName.lowercased())
      summary.bookmarks = counts.pages
      summary.shelves = counts.shelves
    }

    var created: [Workspace] = []
    let bar = bookmarks.flatMap { favoritesWorkspace($0, icons: icons) }
    if let bar { created.append(bar) }
    var unnamedFolders: [UUID] = []
    // Each space's lasting id from the source ("dia:Default/<space id>"; a browser's windows have none).
    var spaceKeys: [ObjectIdentifier: String] = [:]
    for source in payload.session {
      let workspace = makeWorkspace(source, icons: icons, unnamedFolders: &unnamedFolders)
      if let id = source.sourceID { spaceKeys[ObjectIdentifier(workspace)] = "\(payload.browser.rawValue):\(id)" }
      created.append(workspace)
    }
    // Imported workspaces go on that profile. Browser windows and the bookmarks bar get the profile name as a suffix.
    if let profile, !profile.isPersonal {
      for workspace in created {
        workspace.profileID = profile.id
        if workspace === bar || !payload.browser.importsSidebar {
          workspace.title = "\(workspace.title ?? "") (\(profile.name))"
        }
      }
    }
    // A space imported again (one with a lasting id: Dia's) gives the workspace an earlier import made of it only the
    // pages it lacks: one new tab no longer brings a second copy of the whole space, and a space renamed since still
    // finds it. Not a browser's numbered windows: "Chrome window 2" can be another window next time.
    var mergedUnnamedFolders: [UUID] = []
    if !spaceKeys.isEmpty {
      let unnamedSources = Set(unnamedFolders)
      created.removeAll { workspace in
        guard let key = spaceKeys[ObjectIdentifier(workspace)], let earlier = earlierImport(of: key, profileID: workspace.profileID)
        else { return false }
        let added = addMissingPages(of: workspace, to: earlier, unnamedSources: unnamedSources)
        summary.tabs += added.pages.count
        summary.sessionTabs += added.pages.count
        summary.pinnedPages += added.pages.filter(\.pinned).count
        summary.sidePages += added.pages.filter(\.displayInSideView).count
        summary.folders += added.folders
        mergedUnnamedFolders += added.unnamedFolders
        return true
      }
    }
    // A second import of the same windows or spaces (setup's import, then Import from Browser; or the same browser
    // twice) adds nothing for them: history and bookmarks already de-duplicate.
    // The bar's workspace was "Favorites" (and "Favorites (profile)") before Favorites named the tiles: an import from then
    // counts as this one.
    // A space with a lasting id is found by it alone (above): one of its name holding its pages (the person's own, the
    // bookmarks bar's) isn't it.
    created.removeAll { spaceKeys[ObjectIdentifier($0)] == nil && isAlreadyImported($0, alsoNamed: $0 === bar ? Self.earlierBarTitle($0.title) : nil) }
    // Favorites past the favorite places that an earlier import already made pinned pages (its "More favorites" folder)
    // don't come in again: with every space already imported, they'd make a new "More favorites" workspace each time.
    // Only the target profile's workspaces: another profile's favorites go in its own "More favorites" folder.
    let targetProfileID = profile.flatMap { $0.isPersonal ? nil : $0.id }
    let pinnedPages = Set(library.workspacesArray.filter { $0.profileID == targetProfileID }.flatMap(\.tabs).filter(\.pinned)
      .compactMap { ($0.pinnedURL ?? $0.url).map(Self.pageKey) })
    let favoriteScope: FavoriteScope = profile.map { $0.isPersonal ? .shared : .profile($0.id) } ?? .shared
    let overflow = addFavorites(payload.favorites, in: favoriteScope, icons: icons, summary: &summary).filter { !pinnedPages.contains(Self.pageKey($0.url)) }
    summary.sessionWorkspaces = created.filter { $0 !== bar }.count
    summary.sessionTabs += created.filter { $0 !== bar }.reduce(0) { $0 + $1.tabs.count }
    if !overflow.isEmpty {
      let favoritesTitle = profile.map { $0.isPersonal ? "More favorites" : "More favorites (\($0.name))" } ?? "More favorites"
      let folderTarget = created.first { !payload.session.isEmpty && $0 !== bar && $0.title != favoritesTitle } ?? {
        let workspace = Workspace(title: favoritesTitle, icon: "⭐️")
        if let profile, !profile.isPersonal { workspace.profileID = profile.id }
        created.append(workspace)
        return workspace
      }()
      addFavoritesFolder(overflow, to: folderTarget, icons: icons)
    }
    var index = CreateWorkspaceUseCase.insertionIndex(in: library)
    for workspace in created {
      library.insertIntoWorkspaces(workspace, at: index)
      index += 1
      summary.tabs += workspace.tabs.count
      summary.pinnedPages += workspace.tabs.filter(\.pinned).count
      summary.sidePages += workspace.tabs.filter(\.displayInSideView).count
      summary.folders += workspace.folders.count
      summary.sources[workspace.id] = ImportSourcesStore.label(for: workspace.title, browser: payload.browser.displayName)
      if let key = spaceKeys[ObjectIdentifier(workspace)] { summary.spaceSources[workspace.id] = key }
    }
    summary.workspaces = created.count
    // Only folders whose workspace came in (one already imported was left out, and its folder with it).
    let createdFolders = Set(created.flatMap(\.folders).map(\.id))
    summary.unnamedFolders = unnamedFolders.filter(createdFolders.contains) + mergedUnnamedFolders
    if library.currentWorkspace == nil, let first = created.first { library.currentWorkspace = first }

    if let cookieSink, !payload.cookies.isEmpty {
      let cookies = payload.cookies.compactMap(\.httpCookie)
      let engineProfile = profile?.engineProfile ?? .shared
      var stored = 0
      for start in stride(from: 0, to: cookies.count, by: Self.cookieBatchSize) {
        stored += await cookieSink(Array(cookies[start..<min(start + Self.cookieBatchSize, cookies.count)]), engineProfile)
      }
      summary.cookies = stored
    }
    if let passwordSink, !payload.passwords.isEmpty {
      summary.passwords = await passwordSink(payload.passwords)
    }
    return summary
  }

  // MARK: Favorites

  /// The name a source profile's Dew profile has: its own, or "<Name> (<Browser>)" when that's Personal's (or what
  /// Personal was renamed to; case aside), so a profile named "Personal" never becomes "Personal 2", "Personal 3"… on
  /// each import. The same name finds it again next time.
  public static func dewProfileName(source: String, browser: ImportBrowser, personalName: String) -> String {
    var name = source.trimmingCharacters(in: .whitespacesAndNewlines)
    func isPersonals(_ candidate: String) -> Bool { candidate.caseInsensitiveCompare(personalName) == .orderedSame }
    if isPersonals(name) { name = "\(name) (\(browser.displayName))" }
    // Personal renamed to that very name too: a fixed suffix, the same at every import.
    while isPersonals(name) { name += " 2" }
    return name
  }

  /// The existing Dew profile (not Personal) a source profile lands in, by `dewProfileName`; nil when there's none yet.
  public static func existingDewProfile(source: String, browser: ImportBrowser, in library: BrowserLibrary) -> BrowserProfile? {
    let name = dewProfileName(source: source, browser: browser, personalName: library.personalProfile.name)
    return library.profiles.first { !$0.isPersonal && $0.name.caseInsensitiveCompare(name) == .orderedSame }
  }

  /// The Dew profile `target` lands in: Personal, or the one of the source profile's name (`dewProfileName`), made if
  /// there's none (a renamed one isn't found: an import makes a new one with the source's name).
  func dewProfile(for target: BrowserImportTarget, browser: ImportBrowser) -> BrowserProfile? {
    guard let source = target.profileName?.trimmingCharacters(in: .whitespacesAndNewlines), !source.isEmpty else {
      return library.personalProfile
    }
    if let existing = Self.existingDewProfile(source: source, browser: browser, in: library) { return existing }
    let name = Self.dewProfileName(source: source, browser: browser, personalName: library.personalProfile.name)
    let profile = BrowserProfile(name: BrowserProfile.uniqueName(name, avoiding: library.profiles.map(\.name)),
                                 color: ProfileColor.next(after: library.profiles.map(\.color)))
    library.addProfile(profile)
    return profile
  }

  /// Arc favorites / Zen essentials into the favorites of `scope` (pages already there are skipped); returns the ones
  /// that didn't fit.
  func addFavorites(_ sources: [ImportedSessionTab], in scope: FavoriteScope = .shared, icons: ImportedPageIcons = ImportedPageIcons(),
                  summary: inout BrowserImportSummary) -> [ImportedSessionTab] {
    var overflow: [ImportedSessionTab] = []
    var known = Set(library.favorites(in: scope).compactMap { $0.url.map(Self.pageKey) })
    for source in sources where known.insert(Self.pageKey(source.url)).inserted {
      guard library.favoritePlacesLeft(in: scope) > 0 else {
        overflow.append(source)
        continue
      }
      let tab = BrowserTab(url: source.url, title: source.title ?? "")
      tab.overriddenTitle = source.overriddenTitle
      tab.faviconURL = icons.iconURL(for: source.url)
      library.insertFavorite(tab, in: scope)
      summary.favorites += 1
    }
    return overflow
  }

  /// Favorites past the favorite places: pinned pages in a "More favorites" folder (not "Favorites": that's the tiles) at the top of `workspace`.
  func addFavoritesFolder(_ sources: [ImportedSessionTab], to workspace: Workspace, icons: ImportedPageIcons = ImportedPageIcons()) {
    let folder = PageFolder(name: "More favorites", icon: "star.fill")
    workspace.insertFolder(folder)
    for (offset, source) in sources.enumerated() {
      let tab = BrowserTab(url: source.url, title: source.title ?? "")
      tab.overriddenTitle = source.overriddenTitle
      tab.faviconURL = icons.iconURL(for: source.url)
      tab.pinned = true
      tab.pinnedURL = source.url
      workspace.insertIntoTabs(tab, at: offset)
      tab.setMembership(FolderMembership(folderID: folder.id))
    }
    // Its pages are pinned: a pinned folder, in the Pinned section (`PinnedSection`).
    PinnedSection.repair(workspace, migrating: true)
    FolderLayout.normalize(workspace)
    workspace.primaryTab = workspace.primaryTabs.first
  }

  /// The library already has a workspace of this name holding every page of `workspace` (it came from an earlier
  /// import, maybe rearranged since; an empty space, any of that name). A window that gained pages, or a renamed
  /// workspace, still comes in.
  func isAlreadyImported(_ workspace: Workspace, alsoNamed earlier: String? = nil) -> Bool {
    let pages = Set(workspace.tabs.compactMap(Self.pageKey(of:)))
    guard let title = workspace.title else { return false }
    let titles = [title] + (earlier.map { [$0] } ?? [])
    return library.workspacesArray.contains { existing in
      existing !== workspace && existing.profileID == workspace.profileID
        && titles.contains { existing.title?.caseInsensitiveCompare($0) == .orderedSame }
        && pages.isSubset(of: Set(existing.tabs.compactMap(Self.pageKey(of:))))
    }
  }

  /// The workspace an earlier import made of the source space `key` ("dia:Default/<space id>"), on `profileID`, by the
  /// record of it (`earlierSpaces`): whatever either is called now. A workspace no import made of that space (the
  /// person's own "Work", the bookmarks bar's, another space's) is never one: the space comes in beside it.
  func earlierImport(of key: String, profileID: UUID?) -> Workspace? {
    library.workspacesArray.first { existing in
      !existing.isSpecial && existing.profileID == profileID && earlierSpaces[existing.id] == key
    }
  }

  /// Moves the pages of `incoming` that `existing` lacks into it, at the end, pinned ones to its Pinned section: each
  /// into the folder of `existing` holding its group's other pages, else one of the same name and kind (a named group's),
  /// else a new one carrying it; into a divider of the same name there. A page counts as there
  /// as many times as `existing` holds it (two of one page in two folders bring the second back), by its address with
  /// only the scheme and host's case set aside (`/Case` and `/case` are two pages); one in the same place (pinned or
  /// not, folder) matches first, so a new pinned copy of an open page comes in as the pinned one. Nothing of
  /// `existing`'s moves, closes or is renamed. Returns the pages moved, how many folders it made, and those made from
  /// `unnamedSources` (tab groups without a name: listed for Dew Agent to name).
  func addMissingPages(of incoming: Workspace, to existing: Workspace, unnamedSources: Set<UUID> = [])
    -> (pages: [BrowserTab], folders: Int, unnamedFolders: [UUID]) {
    struct Place: Hashable { let page: String, pinned: Bool, folder: String? }
    func place(_ tab: BrowserTab, in workspace: Workspace) -> Place? {
      Self.pageIdentity(of: tab).map { Place(page: $0, pinned: tab.pinned, folder: tab.folderID.flatMap { workspace.folder(withID: $0)?.name }) }
    }
    var samePlace: [Place: Int] = [:], samePage: [String: Int] = [:]
    for tab in existing.tabs {
      guard let place = place(tab, in: existing) else { continue }
      samePlace[place, default: 0] += 1
      samePage[place.page, default: 0] += 1
    }
    let pages = Array(incoming.tabs)
    var there = Set<ObjectIdentifier>()
    for tab in pages {
      guard let place = place(tab, in: incoming), let count = samePlace[place], count > 0 else { continue }
      samePlace[place] = count - 1
      samePage[place.page, default: 0] -= 1
      there.insert(ObjectIdentifier(tab))
    }
    for tab in pages where !there.contains(ObjectIdentifier(tab)) {
      guard let page = Self.pageIdentity(of: tab), let count = samePage[page], count > 0 else { continue }
      samePage[page] = count - 1
      there.insert(ObjectIdentifier(tab))
    }
    // The folder of `existing` already holding most of a group's pages: its new pages join it, whatever either is called
    // now (an unnamed group's "Group 1" Dew Agent named, a group renamed in Dia or a folder in Dew).
    func folderHolding(_ source: PageFolder) -> PageFolder? {
      let matched = pages.filter { $0.folderID == source.id && there.contains(ObjectIdentifier($0)) }.compactMap(Self.pageIdentity(of:))
      guard !matched.isEmpty else { return nil }
      let held = existing.folders.filter { $0.isPinned == source.isPinned }.map { folder -> (folder: PageFolder, count: Int) in
        let inFolder = Set(existing.tabs.filter { $0.folderID == folder.id }.compactMap(Self.pageIdentity(of:)))
        return (folder, matched.filter { inFolder.contains($0) }.count)
      }
      // Most of its pages, then its own name (one page in two groups' folders; an unnamed group's number is no name).
      let named = !unnamedSources.contains(source.id)
      func rank(_ entry: (folder: PageFolder, count: Int)) -> (Int, Int) { (entry.count, named && entry.folder.name == source.name ? 1 : 0) }
      return held.filter { $0.count > 0 }.max { rank($0) < rank($1) }?.folder
    }
    var folders: [UUID: PageFolder] = [:]
    var madeFolders = 0
    var unnamed: [UUID] = []
    var moved: [BrowserTab] = []
    for tab in pages where !there.contains(ObjectIdentifier(tab)) && Self.pageIdentity(of: tab) != nil {
      let source = tab.folderID.flatMap { incoming.folder(withID: $0) }
      let sourceDivider = tab.dividerID.flatMap { id in source?.divider(withID: id) }
      existing.addToTabs(tab)
      moved.append(tab)
      guard let source else {
        tab.setMembership(nil)
        continue
      }
      // Else one of its name (never for an unnamed group: its "Group 1" is a number, maybe another group's), else a new one.
      let folder = folders[source.id] ?? folderHolding(source)
        ?? (unnamedSources.contains(source.id) ? nil : existing.folders.first(where: { $0.name == source.name && $0.isPinned == source.isPinned }))
        ?? {
          let made = PageFolder(name: source.name, icon: source.icon, isPinned: source.isPinned)
          existing.insertFolder(made)
          madeFolders += 1
          if unnamedSources.contains(source.id) { unnamed.append(made.id) }
          return made
        }()
      folders[source.id] = folder
      let divider = sourceDivider.map { wanted in
        folder.dividers.first { $0.name == wanted.name } ?? {
          let made = PageDivider(name: wanted.name, icon: wanted.icon)
          folder.insertDivider(made, at: folder.dividers.count)
          return made
        }()
      }
      tab.setMembership(FolderMembership(folderID: folder.id, dividerID: divider?.id))
    }
    PinnedSection.repair(existing)
    FolderLayout.normalize(existing)
    return (moved, madeFolders, unnamed)
  }

  /// A page's address for telling pages apart: as it is, but for the scheme's and host's case (which name the same
  /// page) and a site's empty path, which is "/" ("https://a.com" is "https://a.com/"; "/path/" stays another page
  /// than "/path").
  static func pageIdentity(of tab: BrowserTab) -> String? {
    guard let url = tab.pinnedURL ?? tab.url else { return nil }
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
    let scheme = parts.scheme?.lowercased(), host = parts.host?.lowercased()
    parts.scheme = scheme
    parts.host = host
    if host != nil, parts.path.isEmpty { parts.path = "/" }
    return parts.string ?? url.absoluteString
  }

  static func pageKey(of tab: BrowserTab) -> String? { (tab.pinnedURL ?? tab.url).map(pageKey) }

  /// The bookmarks bar's workspace as earlier imports named it: "Favorites", "Favorites (Work)".
  static func earlierBarTitle(_ title: String?) -> String? {
    guard let title, title.hasPrefix(barTitle) else { return nil }
    return "Favorites" + title.dropFirst(barTitle.count)
  }

  static let barTitle = "Bookmarks bar"

  nonisolated static func pageKey(_ url: URL) -> String {
    var string = url.absoluteString.lowercased()
    if string.hasSuffix("/") { string.removeLast() }
    return string
  }

  // MARK: History

  /// A visit's url and its time as the database keeps it. GRDB stores a date as text ("yyyy-MM-dd HH:mm:ss.SSS", whole
  /// milliseconds), so the key is that text: a key from the time rounded to the millisecond missed about half the visits
  /// already there (Chrome, Firefox and Safari times have finer fractions, which the stored text cuts off) and a
  /// re-import added them again.
  nonisolated static func visitKey(_ url: String, _ date: Date) -> String {
    visitKey(url, stored: date.databaseValue)
  }

  /// A visit row's key from its stored `visitedAt` (text as GRDB writes it; any other storage through its date).
  nonisolated static func visitKey(_ url: String, stored value: DatabaseValue) -> String {
    if let text = String.fromDatabaseValue(value) { return "\(url)\u{1}\(text)" }
    if let date = Date.fromDatabaseValue(value), let text = String.fromDatabaseValue(date.databaseValue) { return "\(url)\u{1}\(text)" }
    return "\(url)\u{1}\(value)"
  }

  /// A time a visit can have: finite, from 1990 to a day from now. A corrupt file's (year 1, Safari's `1e300`, Orion's
  /// `Int64.max`) is left out, so history gets no visits from year 1 or the far future.
  nonisolated static func isPlausibleVisitDate(_ date: Date, now: Date = Date()) -> Bool {
    let t = date.timeIntervalSince1970
    return t.isFinite && t >= 631_152_000 && t <= now.timeIntervalSince1970 + 86_400
  }

  /// `icons`: a page's icon URL for its history item, when it has none yet.
  nonisolated static func writeHistory(_ visits: [ImportedVisit], icons: ImportedPageIcons = ImportedPageIcons(),
                                       in db: Database) throws -> (items: Int, visits: Int) {
    guard !visits.isEmpty else { return (0, 0) }
    let now = Date()
    let visits = visits.filter { isPlausibleVisitDate($0.date, now: now) }
    guard !visits.isEmpty else { return (0, 0) }
    var existing = Set<String>()
    let rows = try Row.fetchCursor(db, sql: "SELECT historyItem.url AS url, historyVisit.visitedAt AS date FROM historyVisit JOIN historyItem ON historyItem.id = historyVisit.itemId")
    while let row = try rows.next() {
      if let url: String = row["url"] { existing.insert(visitKey(url, stored: row["date"])) }
    }
    var items: [String: HistoryItemRecord] = [:]
    var insertedVisits = 0
    for visit in visits.sorted(by: { $0.date < $1.date }) {
      guard existing.insert(visitKey(visit.url, visit.date)).inserted else { continue }
      var item: HistoryItemRecord
      if let cached = items[visit.url] {
        item = cached
      } else if let stored = try HistoryItemRecord.filter(Column("url") == visit.url).fetchOne(db) {
        item = stored
      } else {
        item = HistoryItemRecord(id: nil, url: visit.url, title: nil, overriddenTitle: nil, faviconURL: nil, visitCountScore: 0, visitCount: 0, lastVisitAt: nil)
        try item.insert(db)
      }
      if item.faviconURL == nil { item.faviconURL = icons.iconURL(for: visit.url)?.absoluteString }
      if !visit.title.isEmpty, visit.date >= (item.lastVisitAt ?? .distantPast) { item.title = visit.title }
      item.visitCountScore += AddToHistoryUseCase.visitScore
      item.visitCount += 1
      item.lastVisitAt = max(item.lastVisitAt ?? .distantPast, visit.date)
      items[visit.url] = item
      var record = HistoryVisitRecord(id: nil, itemId: item.id!, visitedAt: visit.date, title: visit.title.isEmpty ? nil : visit.title,
                                      score: AddToHistoryUseCase.visitScore, workspaceId: nil, tabId: nil)
      try record.insert(db)
      insertedVisits += 1
    }
    for item in items.values { try item.update(db) }
    return (items.count, insertedVisits)
  }

  // MARK: Bookmarks

  /// Old rule: a bookmark title of fewer than three words names the page.
  nonisolated static func overriddenTitle(forBookmark title: String) -> String? {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.split(whereSeparator: \.isWhitespace).count < 3 else { return nil }
    return trimmed
  }

  /// Bookmarks onto Shelves (`ShelfItem`):
  /// - each folder in the bookmarks bar, and each other top-level folder, becomes a shelf with its whole tree in order;
  /// - the bar's loose pages make a "Bar" shelf (first), other loose pages an "Other" shelf (last);
  /// - Safari's Reading List goes to Unsorted (`ImportedBookmarks.readingList`), newest first, with its dates;
  /// - a page keeps when the browser says it was added (else now) and which browser it came from.
  /// A re-import adds nothing twice: a shelf is matched by name (case aside), a folder by name within its folder, and a
  /// page already in that folder (by `ShelfItem.addressKey`) is left out. Folders past `ShelfItem.maxFolderDepth` give
  /// their pages to the deepest one kept. Everything goes in at once (`BrowserLibrary.addShelfItems`). Returns the pages
  /// added and the shelves made.
  @discardableResult
  public func shelveBookmarks(_ bookmarks: ImportedBookmarks, source: String, now: Date = Date()) -> (pages: Int, shelves: Int) {
    var plan = ShelfImportPlan(library: library, source: source, now: now)
    /// A list's folders as shelves, and its loose pages as one more: first for the bar (they're what the person kept
    /// closest), last for the rest (what's left over).
    func topLevel(_ nodes: [ImportedBookmarkNode], looseName: String, icon: String, looseFirst: Bool) {
      let loose = nodes.filter {
        if case let .bookmark(_, url, _, _) = $0 { return BrowserImporter.isImportableURL(url) }
        return false
      }
      if looseFirst, !loose.isEmpty { plan.shelf(named: looseName, icon: icon, children: loose) }
      for case let .folder(title, children, id) in nodes { plan.shelf(named: title, icon: nil, children: children, sourceID: id) }
      if !looseFirst, !loose.isEmpty { plan.shelf(named: looseName, icon: icon, children: loose) }
    }
    topLevel(bookmarks.bar, looseName: ShelfItem.barShelfTitle, icon: "⭐️", looseFirst: true)
    topLevel(bookmarks.other, looseName: "Other", icon: "🗂️", looseFirst: false)
    plan.unsorted(bookmarks.readingList.flatMap { $0.flattened() }.map(\.bookmark))
    library.addShelfItems(plan.items)
    return (plan.pages, plan.shelves)
  }

  /// The bookmarks bar as a "Bookmarks bar" ⭐️ workspace when it holds 1–29 pages (old behavior).
  func favoritesWorkspace(_ bookmarks: ImportedBookmarks, icons: ImportedPageIcons = ImportedPageIcons()) -> Workspace? {
    let favorites = bookmarks.bar.flatMap { $0.flattened() }.filter { BrowserImporter.isImportableURL($0.bookmark.url) }
    guard !favorites.isEmpty, favorites.count < Self.favoritesWorkspaceLimit else { return nil }
    let workspace = Workspace(title: Self.barTitle, icon: "⭐️")
    for favorite in favorites {
      guard let url = URL(string: favorite.bookmark.url) else { continue }
      let tab = BrowserTab(url: url, title: favorite.bookmark.title)
      tab.overriddenTitle = Self.overriddenTitle(forBookmark: favorite.bookmark.title)
      tab.faviconURL = icons.iconURL(for: url)
      workspace.addToTabs(tab)
    }
    workspace.primaryTab = workspace.primaryTabs.first
    return workspace.tabs.isEmpty ? nil : workspace
  }

  // MARK: Open tabs

  /// An Arc / Zen space (or a browser window). Their folders become folders (`PageFolder`), and the folders inside them
  /// dividers there (one level of folders; deeper ones are named by their path below the folder).
  func makeWorkspace(_ source: ImportedSessionWorkspace) -> Workspace {
    var unnamed: [UUID] = []
    return makeWorkspace(source, unnamedFolders: &unnamed)
  }

  /// As above; `unnamedFolders` gets the folders made from tab groups without a name of their own, and each page the
  /// icon `icons` has for it.
  func makeWorkspace(_ source: ImportedSessionWorkspace, icons: ImportedPageIcons = ImportedPageIcons(),
                     unnamedFolders: inout [UUID]) -> Workspace {
    let workspace = Workspace(title: source.title, icon: source.icon)
    var folders: [String: PageFolder] = [:]
    for tabSource in source.tabs {
      let tab = BrowserTab(url: tabSource.url, title: tabSource.title ?? "")
      tab.overriddenTitle = tabSource.overriddenTitle
      tab.faviconURL = icons.iconURL(for: tabSource.url)
      tab.displayInSideView = tabSource.displayInSideView
      tab.pinned = tabSource.pinned
      if tabSource.pinned { tab.pinnedURL = tabSource.url }
      workspace.addToTabs(tab)
      let path = tabSource.folders
      guard let name = path.first, !tab.displayInSideView else { continue }
      let folder: PageFolder
      if let existing = folders[name] {
        folder = existing
      } else {
        folder = PageFolder(name: name)
        workspace.insertFolder(folder)
        folders[name] = folder
        if tabSource.folderIsUnnamed { unnamedFolders.append(folder.id) }
      }
      var divider: PageDivider?
      if path.count > 1 {
        let dividerName = path.dropFirst().joined(separator: "/")
        if let existing = folder.dividers.first(where: { $0.name == dividerName }) {
          divider = existing
        } else {
          let new = PageDivider(name: dividerName)
          folder.insertDivider(new, at: folder.dividers.count)
          divider = new
        }
      }
      tab.setMembership(FolderMembership(folderID: folder.id, dividerID: divider?.id))
    }
    // Arc's and Zen's folders hold pinned pages: pinned folders, in the Pinned section; one that came with unpinned
    // pages too is split (`PinnedSection.repair`). Pinned pages outside folders go above the hairline as they are.
    PinnedSection.repair(workspace, migrating: true)
    FolderLayout.normalize(workspace)
    workspace.primaryTab = workspace.primaryTabs.first
    workspace.secondaryTab = workspace.secondaryTabs.first
    return workspace
  }
}
