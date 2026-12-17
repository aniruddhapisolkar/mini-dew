import Foundation

// Version history: the server keeps copies of the
// account's sidebar and Shelves (5-minute deltas for an hour, hourly copies for a day, one a day for a week) and restores
// one on the server, for every Mac. Here: its routes, the list Settings shows (`VersionHistory.entries`), and the Mac
// restoring's part (`LiveSyncService.restoreVersion`): adding the version's pages back to its own private workspaces.

/// A point the account can go back to (`GET /v1/sync/versions`): a full copy, or (`minutes` set) the point that many
/// minutes back. `kind`: "copy" (hourly), "delta" (a 5-minute point), "restore" (before a restore), "reset" (before
/// Reset account). Same `hash`, same sidebar and Shelves.
public struct LiveVersion: Decodable, Sendable, Equatable {
  public var id: String
  /// ms since 1970.
  public var at: Double
  public var kind: String
  public var workspaces: Int
  public var pages: Int
  public var hash: String
  public var minutes: Int?

  public init(id: String, at: Double, kind: String = "copy", workspaces: Int, pages: Int, hash: String, minutes: Int? = nil) {
    self.id = id
    self.at = at
    self.kind = kind
    self.workspaces = workspaces
    self.pages = pages
    self.hash = hash
    self.minutes = minutes
  }

  public var date: Date { Date(timeIntervalSince1970: at / 1000) }
}

public struct LiveVersionList: Decodable, Sendable, Equatable {
  public struct Current: Decodable, Sendable, Equatable {
    public var workspaces: Int
    public var pages: Int
    public var hash: String

    public init(workspaces: Int, pages: Int, hash: String) {
      self.workspaces = workspaces
      self.pages = pages
      self.hash = hash
    }
  }

  /// The server's clock (ms).
  public var now: Double
  public var current: Current
  public var recent: [LiveVersion]
  /// Every full copy, newest first.
  public var versions: [LiveVersion]

  public init(now: Double, current: Current, recent: [LiveVersion], versions: [LiveVersion]) {
    self.now = now
    self.current = current
    self.recent = recent
    self.versions = versions
  }
}

/// A restore's answer: what the account has now, and for this Mac, the version's pages, folders and dividers of
/// workspaces private now (`addBack`) and the workspaces the restore deleted (`removed`).
public struct LiveRestoreResult: Decodable, Sendable, Equatable {
  public struct Record: Decodable, Sendable, Equatable {
    public var collection: String
    public var id: String
    public var fields: LiveFields

    public init(collection: String, id: String, fields: LiveFields) {
      self.collection = collection
      self.id = id
      self.fields = fields
    }
  }

  public var seq: Int
  public var at: Double
  public var workspaces: Int
  public var pages: Int
  public var addBack: [Record]
  public var removed: [String]

  public init(seq: Int, at: Double, workspaces: Int, pages: Int, addBack: [Record] = [], removed: [String] = []) {
    self.seq = seq
    self.at = at
    self.workspaces = workspaces
    self.pages = pages
    self.addBack = addBack
    self.removed = removed
  }
}

extension DewAPIClient {
  /// `GET /v1/sync/versions`.
  public func liveVersions(token: String) async throws -> LiveVersionList {
    var r = request("GET", "/v1/sync/versions", token: token)
    // This build opens sealed values: a sealed account's versions come (an older Dew gets 426).
    r.setValue("1", forHTTPHeaderField: Self.sealingHeader)
    r.cachePolicy = .reloadIgnoringLocalCacheData
    r.timeoutInterval = 60
    return try Self.decode(LiveVersionList.self, try await send(r))
  }

  /// `POST /v1/sync/versions/restore {id}`: the sidebar and Shelves go back to version `id` on every Mac. A large
  /// account's takes long (about 48 s for 12,754 records): past 15 s the server answers 200 and sends a space every 15 s
  /// until the JSON (CloudFront cuts an origin silent for 60 s), or `{"error": …}` if it failed after all. Five minutes
  /// between bytes covers both.
  public func restoreLiveVersion(id: String, keyID: String? = nil, token: String) async throws -> LiveRestoreResult {
    /// `keyId`: the key this Mac holds; an encrypted account's versions aren't restored by a Mac naming another key.
    struct Body: Encodable { let id: String; let keyId: String? }
    struct Failure: Decodable {
      struct Detail: Decodable { let code: String; let message: String }
      let error: Detail
    }
    var r = try json("POST", "/v1/sync/versions/restore", token: token, body: Body(id: id, keyId: keyID))
    r.setValue("1", forHTTPHeaderField: Self.sealingHeader)
    r.timeoutInterval = 300
    let data = try await send(r)
    if let failure = try? JSONDecoder().decode(Failure.self, from: data) {
      throw DewAPIError.http(status: 500, message: failure.error.message)
    }
    return try Self.decode(LiveRestoreResult.self, data)
  }
}

// MARK: - The list

/// A row of Settings' list: a version, what it's called, and what it holds.
public struct VersionHistoryEntry: Identifiable, Equatable, Sendable {
  public enum Kind: Equatable, Sendable { case point, beforeRestore, beforeReset }

  public var id: String
  public var date: Date
  /// "5 minutes ago", "3 hours ago", "2 days ago".
  public var ago: String
  public var kind: Kind
  public var workspaces: Int
  public var pages: Int
}

public enum VersionHistory {
  /// The list Settings shows: 5, 15 and 30 minutes ago; every hour from 1 to 23 hours ago; every day from 1 to 7 days
  /// ago, each the newest copy at or before then (named by its own age: "6 minutes ago" for the 5-minute point's copy
  /// made 6 minutes ago), and each copy taken before a restore or Reset account. Entries holding
  /// the same sidebar and Shelves fold into the newest; one the same as the account now isn't listed (restoring it would
  /// change nothing). Newest first.
  public static func entries(_ list: LiveVersionList) -> [VersionHistoryEntry] {
    let now = list.now
    let fulls = list.versions.sorted { $0.at > $1.at }
    func newest(atOrBefore target: Double) -> LiveVersion? { fulls.first { $0.at <= target } }

    var candidates: [LiveVersion] = list.recent.sorted { ($0.minutes ?? 0) < ($1.minutes ?? 0) }
    for hours in 1...23 {
      if let v = newest(atOrBefore: now - Double(hours) * 3_600_000) { candidates.append(v) }
    }
    for days in 1...7 {
      if let v = newest(atOrBefore: now - Double(days) * 86_400_000) { candidates.append(v) }
    }
    candidates += fulls.filter { $0.kind == "restore" || $0.kind == "reset" }
    // Newest first, each named by its own age (as its time is shown), so a copy several buckets picked is one entry.
    let ordered = candidates.enumerated().sorted { a, b in
      a.element.at != b.element.at ? a.element.at > b.element.at : a.offset < b.offset
    }.map(\.element)

    var seenIDs = Set<String>()
    var seenHashes: Set<String> = [list.current.hash]
    var out: [VersionHistoryEntry] = []
    for v in ordered {
      guard seenIDs.insert(v.id).inserted, seenHashes.insert(v.hash).inserted else { continue }
      let kind: VersionHistoryEntry.Kind = v.kind == "restore" ? .beforeRestore : v.kind == "reset" ? .beforeReset : .point
      out.append(VersionHistoryEntry(id: v.id, date: v.date, ago: ago(since: now - v.at), kind: kind, workspaces: v.workspaces, pages: v.pages))
    }
    return out
  }

  private static func ago(minutes: Int) -> String { minutes == 1 ? "1 minute ago" : "\(minutes) minutes ago" }
  private static func ago(hours: Int) -> String { hours == 1 ? "1 hour ago" : "\(hours) hours ago" }
  private static func ago(days: Int) -> String { days == 1 ? "1 day ago" : "\(days) days ago" }
  static func ago(since ms: Double) -> String {
    let minutes = Int(ms / 60_000)
    if minutes < 1 { return "Just now" }
    if minutes < 60 { return ago(minutes: minutes) }
    if minutes < 24 * 60 { return ago(hours: minutes / 60) }
    return ago(days: minutes / (24 * 60))
  }

  /// "3:25 PM · 5 minutes ago": the copy's time (with its weekday when it isn't today), then how long ago.
  public static func title(_ entry: VersionHistoryEntry, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
    "\(clock(entry, now: now, calendar: calendar, locale: locale)) · \(entry.ago)"
  }

  /// "3:25 PM", or "Tue 3:25 PM" when it isn't today.
  public static func clock(_ entry: VersionHistoryEntry, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = calendar.timeZone
    formatter.setLocalizedDateFormatFromTemplate(calendar.isDate(entry.date, inSameDayAs: now) ? "jmm" : "EEEjmm")
    return formatter.string(from: entry.date)
  }

  /// "6 workspaces, 52 pages", led by "Before restore" or "Before Reset account" for those copies.
  public static func subtitle(_ entry: VersionHistoryEntry) -> String {
    let counts = "\(count(entry.workspaces, "workspace")), \(count(entry.pages, "page"))"
    switch entry.kind {
    case .point: return counts
    case .beforeRestore: return "Before restore · \(counts)"
    case .beforeReset: return "Before Reset account · \(counts)"
    }
  }

  static func count(_ n: Int, _ noun: String) -> String { n == 1 ? "1 \(noun)" : "\(n) \(noun)s" }
}

// MARK: - Restoring

/// Restore a previous version, on an encrypted account from a Mac without its key: refused.
public struct LiveRestoreNeedsKey: LocalizedError, Equatable {
  public init() {}
  public static let reason = "Let this Mac in to your encrypted sync first."
  public var errorDescription: String? { Self.reason }
}

extension LiveSyncService {
  /// Restore a previous version can't be used here: the account is encrypted (or its epoch waits for its key) and this
  /// Mac doesn't have its key. An account that isn't encrypted restores as before.
  public var restoreNeedsKey: Bool { !hasHistoryKey && (accountKeyID != nil || state.historyKeys.serverSealed) }

  /// Restores version `id` (`POST /v1/sync/versions/restore`): the server writes it back for every Mac. Then this Mac
  /// adds the version's pages, folders and dividers back to its own private copies of workspaces that were normal then
  /// (`addBack`), removes the "always open in" rules of workspaces the restore deleted (as when the person deletes one),
  /// and syncs, which brings the restore down as any other Mac's change.
  @discardableResult
  public func restoreVersion(_ id: String) async throws -> LiveRestoreResult {
    guard isActive, account.ownsOpenData, let token = account.token else { throw DewAPIError.notSignedIn }
    // On an encrypted account, only a Mac with its key restores: one nobody has let in can't rewind every Mac's sidebar
    // (it couldn't read what it put back). It names no key, so this check is what stops it; the server refuses a Mac
    // naming another key.
    guard !restoreNeedsKey else { throw LiveRestoreNeedsKey() }
    let result = try await api.restoreLiveVersion(id: id, keyID: heldKeyID, token: token)
    addBack(result.addBack)
    for workspace in result.removed.compactMap(UUID.init(uuidString:)) { _ = library.removeLinkRules(forWorkspace: workspace) }
    await syncNow()
    return result
  }

  /// Adds a version's pages, folders and dividers to this Mac's private copy of their workspace, where that copy doesn't
  /// have them, in their old places. Only to workspaces kept unsynced here as private (incognito, or turned incognito
  /// on another Mac): nothing there is removed or moved, and nothing of it goes up (private workspaces never sync).
  /// Returns how many it added.
  @discardableResult
  public func addBack(_ sent: [LiveRestoreResult.Record]) -> Int {
    let records = opened(sent)
    let library = self.library
    let detached = library.liveSyncDetachedWorkspaces()
    func privateHere(_ id: UUID?) -> Workspace? {
      guard let id, let ws = library.workspace(withID: id), ws.isPrivate || detached.contains(id.uuidString) else { return nil }
      return ws
    }
    let workspaces = library.workspaces + library.archivedWorkspaces
    func folder(_ id: UUID) -> PageFolder? { workspaces.lazy.compactMap { $0.folder(withID: id) }.first }
    func divider(_ id: UUID) -> PageDivider? {
      for ws in workspaces { for f in ws.folders { if let d = f.divider(withID: id) { return d } } }
      return nil
    }
    let pageIDs = Set((workspaces.flatMap(\.tabs) + library.allFavorites).map(\.id))
    var added = 0

    for r in records where r.collection == LiveSyncRecords.folder {
      guard let id = UUID(uuidString: r.id), folder(id) == nil, let ws = privateHere(r.fields["workspace"]?.uuid) else { continue }
      let f = PageFolder(id: id, name: r.fields["name"]?.string ?? PageFolder.defaultName, icon: r.fields["icon"]?.string,
                         isCollapsed: r.fields["collapsed"]?.bool ?? false)
      ws.insertFolder(f)
      f.setAnchor(FolderAnchor(before: r.fields["before"]?.uuid, after: r.fields["after"]?.uuid))
      added += 1
    }
    var reordered: [ObjectIdentifier: PageFolder] = [:]
    for r in records where r.collection == LiveSyncRecords.divider {
      guard let id = UUID(uuidString: r.id), divider(id) == nil, let fid = r.fields["folder"]?.uuid, let f = folder(fid),
            privateHere(f.workspace?.id) != nil else { continue }
      let d = PageDivider(id: id, name: r.fields["name"]?.string ?? "", icon: r.fields["icon"]?.string,
                          isCollapsed: r.fields["collapsed"]?.bool ?? false,
                          anchor: FolderAnchor(before: r.fields["before"]?.uuid, after: r.fields["after"]?.uuid))
      f.insertDivider(d, at: f.dividers.count)
      if let order = r.fields["order"]?.number { d.sortKey = order }
      reordered[ObjectIdentifier(f)] = f
      added += 1
    }
    for f in reordered.values {
      f.setDividerOrder(f.dividers.sorted { ($0.sortKey, $0.id.uuidString) < ($1.sortKey, $1.id.uuidString) })
    }

    var placed: [(BrowserTab, LiveFields)] = []
    var touched: [ObjectIdentifier: Workspace] = [:]
    for r in records where r.collection == LiveSyncRecords.page {
      guard let id = UUID(uuidString: r.id), !pageIDs.contains(id), let ws = privateHere(r.fields["workspace"]?.uuid) else { continue }
      let tab = BrowserTab(id: id, url: r.fields["url"]?.url ?? BrowserTab.newPageURL, title: r.fields["title"]?.string)
      ws.insertIntoTabs(tab, at: ws.tabs.count)
      if let order = r.fields["order"]?.number { tab.sortKey = order }
      if let v = r.fields["overriddenTitle"]?.string { tab.overriddenTitle = v }
      placed.append((tab, r.fields))
      touched[ObjectIdentifier(ws)] = ws
      added += 1
    }
    // Subpages and folders once the pages are in: a page's parent may be one added here or one the copy kept.
    for (tab, f) in placed {
      guard let ws = tab.workspace else { continue }
      if let parent = f["parent"]?.uuid.flatMap({ pid in ws.tabs.first { $0.id == pid && $0 !== tab } }), parent.parent == nil {
        tab.parent = parent
      }
      if let fid = f["folder"]?.uuid, let folder = ws.folder(withID: fid) {
        tab.setMembership(FolderMembership(folderID: fid, dividerID: f["divider"]?.uuid.flatMap { folder.divider(withID: $0)?.id }))
      }
    }
    for ws in touched.values { ws.syncTabOrder() }
    return added
  }

  /// The one place a version's values are read as text (`url`, `title`, `name`, `icon` below). Under encrypted sync
  /// they're sealed: opened here with the account's key, as a pull's are; one this Mac can't open is left out.
  func opened(_ records: [LiveRestoreResult.Record]) -> [LiveRestoreResult.Record] { records.compactMap(openedRestored) }
}
