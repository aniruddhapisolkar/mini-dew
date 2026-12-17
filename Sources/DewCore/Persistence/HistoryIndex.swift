import Foundation
import GRDB

/// Everything the command bar needs from history, captured off the main actor (`HistoryStore.indexSnapshot()`).
public struct HistoryIndexSnapshot: Sendable {
  /// Items sorted by `visitScore` descending.
  public var entries: [HistoryEntry]
  public var itemIDs: [Int64]
  /// Summed visit score per workspace and item (+ latest visit).
  public var workspaceScores: [UUID: [Int64: WorkspaceScore]]
  /// The newest visit it counts (nil: none): visits recorded before the index loaded and already in it aren't counted again.
  public var lastVisitID: Int64? = nil
  /// The latest visit `(visitedAt, id)` for each history item (matches `HistoryStore.updateTitle`'s ordering so a late
  /// older visit never makes the index drop a newer visit's delayed title).
  public var latestVisitByItem: [Int64: VisitOrder] = [:]

  public struct VisitOrder: Sendable, Equatable {
    public var visitedAt: Date
    public var id: Int64
    public init(visitedAt: Date, id: Int64) { self.visitedAt = visitedAt; self.id = id }
    public func isNewerOrSame(as other: VisitOrder) -> Bool {
      visitedAt != other.visitedAt ? visitedAt > other.visitedAt : id >= other.id
    }
  }
  /// Prebuilt lookup tables populated off-main in `HistoryStore.indexSnapshot()` so `HistoryIndex.apply` swaps in O(1).
  public var idByURL: [URL: UUID]? = nil
  public var entryByItemID: [Int64: HistoryEntry]? = nil

  public struct WorkspaceScore: Sendable, Equatable {
    public var score: Double
    public var lastVisit: Date
  }
}

/// In-memory mirror of the history the command bar reads on every presentation: items pre-sorted by visit score,
/// per-workspace scores (empty-state Top Hits). Loaded off-main at launch, then updated incrementally for every
/// recorded visit — `entries` is an O(1) read.
@MainActor
public final class HistoryIndex {
  public private(set) var entries: [HistoryEntry] = []
  public private(set) var isLoaded = false
  private var itemIDs: [Int64] = []
  private var itemIDByURL: [String: Int64] = [:]
  private var latestVisitByItem: [Int64: HistoryIndexSnapshot.VisitOrder] = [:]
  private var entryByItemID: [Int64: HistoryEntry] = [:]
  private var idByURL: [URL: UUID] = [:]
  private var workspaceScores: [UUID: [Int64: HistoryIndexSnapshot.WorkspaceScore]] = [:]
  private var cachedWorkspaceTopHits: [UUID: (limit: Int, entries: [HistoryEntry])] = [:]
  /// Visits recorded before the initial load finished or while a reload snapshot was being read.
  private var pending: [(AddToHistoryUseCase.Result, UUID?)] = []
  /// Delayed title updates that arrived before load finished or while a reload snapshot was being read.
  private var pendingTitles: [(visitID: Int64, url: URL, title: String)] = []
  /// Number of `store.indexSnapshot()` reads currently in flight.
  private var activeSnapshotReads = 0
  /// Called after `entries` changed (load / reload: `reloaded`; a recorded visit); the command bar re-indexes history off
  /// the main actor.
  public var didChange: ((_ reloaded: Bool) -> Void)?

  public init() {}

  /// Stable UUID for an INTEGER history item id.
  public nonisolated static func uuid(forItemID id: Int64) -> UUID {
    var bytes = [UInt8](repeating: 0, count: 16)
    bytes[0] = 0x51; bytes[1] = 0x6D // "Qm" marker
    withUnsafeBytes(of: id.bigEndian) { raw in for (i, b) in raw.enumerated() { bytes[8 + i] = b } }
    return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                       bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
  }

  public func load(from store: HistoryStore) async {
    activeSnapshotReads += 1
    let snapshot = try? await store.indexSnapshot()
    activeSnapshotReads -= 1
    guard let snapshot else {
      isLoaded = true
      if activeSnapshotReads == 0 { pendingTitles = [] }
      return
    }
    apply(snapshot)
  }

  public func apply(_ snapshot: HistoryIndexSnapshot) {
    entries = snapshot.entries
    itemIDs = snapshot.itemIDs
    workspaceScores = snapshot.workspaceScores
    latestVisitByItem = snapshot.latestVisitByItem
    cachedWorkspaceTopHits.removeAll(keepingCapacity: true)
    itemIDByURL = Dictionary(zip(entries.map { $0.url.absoluteString }, itemIDs), uniquingKeysWith: { first, _ in first })
    if let prebuiltURL = snapshot.idByURL, let prebuiltItems = snapshot.entryByItemID {
      idByURL = prebuiltURL
      entryByItemID = prebuiltItems
    } else {
      var byURL: [URL: UUID] = [:]
      var byItemID: [Int64: HistoryEntry] = [:]
      byURL.reserveCapacity(entries.count)
      byItemID.reserveCapacity(entries.count)
      for (i, entry) in entries.enumerated() {
        let key = entry.url.baseURL == nil ? entry.url : entry.url.absoluteURL
        if byURL[key] == nil { byURL[key] = entry.id }
        if i < itemIDs.count, byItemID[itemIDs[i]] == nil { byItemID[itemIDs[i]] = entry }
      }
      idByURL = byURL
      entryByItemID = byItemID
    }
    isLoaded = true
    let queued = pending
    let queuedTitles = pendingTitles
    if activeSnapshotReads == 0 {
      pending = []
      pendingTitles = []
    }
    // Only those the snapshot doesn't have: the others are in its scores already.
    for (result, tabID) in queued where !Self.isCounted(result.visit.id, through: snapshot.lastVisitID) {
      applyNoteVisit(result, tabID: tabID, notify: false)
    }
    for update in queuedTitles {
      _ = applyTitleUpdate(update.title, forVisitID: update.visitID, url: update.url)
    }
    didChange?(true)
  }

  /// History entry id for a page URL (joins open tabs with their history item).
  public func entryID(for url: URL?) -> UUID? {
    guard let url else { return nil }
    return idByURL[url.baseURL == nil ? url : url.absoluteURL]
  }

  /// A visit was recorded: update the item's score/title/favicon/linked tabs and keep `entries` sorted.
  public func noteVisit(_ result: AddToHistoryUseCase.Result, tabID: UUID?) {
    guard isLoaded else { pending.append((result, tabID)); return }
    if activeSnapshotReads > 0 { pending.append((result, tabID)) }
    applyNoteVisit(result, tabID: tabID, notify: true)
  }

  private func applyNoteVisit(_ result: AddToHistoryUseCase.Result, tabID: UUID?, notify: Bool) {
    guard let itemID = result.item.id, let url = URL(string: result.item.url) else { return }
    var entry: HistoryEntry
    if entryByItemID[itemID] != nil, let index = itemIDs.firstIndex(of: itemID) {
      entry = entries.remove(at: index)
      itemIDs.remove(at: index)
    } else {
      entry = HistoryEntry(id: Self.uuid(forItemID: itemID), url: url)
      idByURL[url.baseURL == nil ? url : url.absoluteURL] = entry.id
    }
    itemIDByURL[url.absoluteString] = itemID
    if let visitID = result.visit.id {
      let order = HistoryIndexSnapshot.VisitOrder(visitedAt: result.visit.visitedAt, id: visitID)
      if latestVisitByItem[itemID].map({ order.isNewerOrSame(as: $0) }) ?? true {
        latestVisitByItem[itemID] = order
      }
    }
    entry.overriddenTitle = result.item.overriddenTitle
    entry.lastVisitTitle = result.item.title ?? entry.lastVisitTitle
    entry.visitScore = result.item.visitCountScore
    entry.lastVisit = result.item.lastVisitAt
    entry.faviconURL = result.item.faviconURL.flatMap(URL.init(string:))
    if let tabID {
      entry.linkedTabIDs.removeAll { $0 == tabID }
      entry.linkedTabIDs.append(tabID)
    }
    // Stable: after every item with a score >= ours (matches a stable sort of the whole list).
    let insertAt = Self.insertionIndex(in: entries, score: entry.visitScore)
    entries.insert(entry, at: insertAt)
    itemIDs.insert(itemID, at: insertAt)
    entryByItemID[itemID] = entry
    cachedWorkspaceTopHits.removeAll(keepingCapacity: true)
    if let ws = result.visit.workspaceId.flatMap(UUID.init(uuidString:)) {
      var scores = workspaceScores[ws] ?? [:]
      var current = scores[itemID] ?? .init(score: 0, lastVisit: result.visit.visitedAt)
      current.score += result.visit.score
      current.lastVisit = max(current.lastVisit, result.visit.visitedAt)
      scores[itemID] = current
      workspaceScores[ws] = scores
    }
    if notify { didChange?(false) }
  }

  /// A page's title arrived after its visit was recorded (single-page apps update `document.title` after `pushState` or
  /// `load`): keep the in-memory index aligned so App Scopes and search see the real title immediately.
  public func updateTitle(_ title: String, forVisitID visitID: Int64, url: URL) {
    guard !title.isEmpty else { return }
    if !isLoaded {
      pendingTitles.append((visitID, url, title))
      return
    }
    if activeSnapshotReads > 0 {
      pendingTitles.append((visitID, url, title))
    }
    if applyTitleUpdate(title, forVisitID: visitID, url: url) {
      didChange?(false)
    }
  }

  private func applyTitleUpdate(_ title: String, forVisitID visitID: Int64, url: URL) -> Bool {
    let urlKey = url.baseURL == nil ? url : url.absoluteURL
    let key = url.absoluteString
    guard !title.isEmpty, let id = idByURL[urlKey],
          let index = entries.firstIndex(where: { $0.id == id }) else { return false }
    if let itemID = itemIDByURL[key], let latest = latestVisitByItem[itemID], latest.id != visitID {
      return false
    }
    guard entries[index].lastVisitTitle != title else { return false }
    entries[index].lastVisitTitle = title
    if let itemID = itemIDByURL[key] {
      entryByItemID[itemID] = entries[index]
      cachedWorkspaceTopHits.removeAll(keepingCapacity: true)
    }
    return true
  }

  static func isCounted(_ visitID: Int64?, through lastVisitID: Int64?) -> Bool {
    guard let visitID, let lastVisitID else { return false }
    return visitID <= lastVisitID
  }

  static func insertionIndex(in entries: [HistoryEntry], score: Double) -> Int {
    var lo = 0, hi = entries.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if entries[mid].visitScore >= score { lo = mid + 1 } else { hi = mid }
    }
    return lo
  }

  /// Items visited in a workspace, summed score descending (`visitScore` = the workspace sum).
  public func workspaceTopHits(_ workspaceID: UUID, limit: Int = 50) -> [HistoryEntry] {
    if let cached = cachedWorkspaceTopHits[workspaceID], cached.limit == limit { return cached.entries }
    guard let scores = workspaceScores[workspaceID], !scores.isEmpty, limit > 0 else { return [] }
    let top = scores.sorted { $0.value.score != $1.value.score ? $0.value.score > $1.value.score : $0.key < $1.key }.prefix(limit)
    let result: [HistoryEntry] = top.compactMap { itemID, score in
      guard var entry = entryByItemID[itemID] else { return nil }
      entry.visitScore = score.score
      return entry
    }
    cachedWorkspaceTopHits[workspaceID] = (limit, result)
    return result
  }

  private var reloadGeneration = 0

  /// History changed in the store: re-read it (only the latest of overlapping reloads is applied).
  public func reload(from store: HistoryStore) async {
    reloadGeneration += 1
    let generation = reloadGeneration
    activeSnapshotReads += 1
    let snapshot = try? await store.indexSnapshot()
    activeSnapshotReads -= 1
    guard let snapshot, generation == reloadGeneration else {
      if activeSnapshotReads == 0 {
        pending = []
        pendingTitles = []
      }
      return
    }
    apply(snapshot)
  }
}

extension HistoryStore {
  /// Reads the command bar's history index in one pass (items, visit → workspace/tab links).
  public func indexSnapshot() throws -> HistoryIndexSnapshot {
    try database.writer.read { db in
      var linked: [Int64: [UUID]] = [:]
      var latestVisitByItem: [Int64: HistoryIndexSnapshot.VisitOrder] = [:]
      var workspaceScores: [UUID: [Int64: HistoryIndexSnapshot.WorkspaceScore]] = [:]
      let visits = try Row.fetchCursor(db, sql: "SELECT id, itemId, visitedAt, score, workspaceId, tabId FROM historyVisit ORDER BY visitedAt, id")
      while let row = try visits.next() {
        let itemID: Int64 = row["itemId"]
        if let visitID: Int64 = row["id"], let visitedAt: Date = row["visitedAt"] {
          let order = HistoryIndexSnapshot.VisitOrder(visitedAt: visitedAt, id: visitID)
          if latestVisitByItem[itemID].map({ order.isNewerOrSame(as: $0) }) ?? true {
            latestVisitByItem[itemID] = order
          }
        }
        if let tab: String = row["tabId"], let tabID = UUID(uuidString: tab) {
          var list = linked[itemID] ?? []
          if list.last != tabID {
            list.removeAll { $0 == tabID }
            list.append(tabID)
          }
          linked[itemID] = list
        }
        if let ws: String = row["workspaceId"], let wsID = UUID(uuidString: ws) {
          let date: Date = row["visitedAt"]
          let score: Double = row["score"]
          var current = workspaceScores[wsID]?[itemID] ?? .init(score: 0, lastVisit: date)
          current.score += score
          current.lastVisit = max(current.lastVisit, date)
          workspaceScores[wsID, default: [:]][itemID] = current
        }
      }

      var entries: [HistoryEntry] = []
      var itemIDs: [Int64] = []
      let itemCount = try HistoryItemRecord.fetchCount(db)
      entries.reserveCapacity(itemCount)
      itemIDs.reserveCapacity(itemCount)
      var idByURL: [URL: UUID] = [:]
      var entryByItemID: [Int64: HistoryEntry] = [:]
      idByURL.reserveCapacity(itemCount)
      entryByItemID.reserveCapacity(itemCount)
      // One URL per distinct favicon: a site's pages share it (a URL is a reference, so copies share its storage).
      var favicons: [String: URL] = [:]
      func favicon(_ string: String?) -> URL? {
        guard let string else { return nil }
        if let url = favicons[string] { return url }
        let url = URL(string: string)
        favicons[string] = url
        return url
      }
      let items = try HistoryItemRecord.order(Column("visitCountScore").desc, Column("id")).fetchCursor(db)
      while let item = try items.next() {
        guard let id = item.id, let url = URL(string: item.url) else { continue }
        let entry = HistoryEntry(id: HistoryIndex.uuid(forItemID: id), url: url, overriddenTitle: item.overriddenTitle,
                                 lastVisitTitle: item.title ?? "", visitScore: item.visitCountScore, lastVisit: item.lastVisitAt,
                                 faviconURL: favicon(item.faviconURL),
                                 linkedTabIDs: linked[id] ?? [])
        entries.append(entry)
        itemIDs.append(id)
        let key = url.baseURL == nil ? url : url.absoluteURL
        if idByURL[key] == nil { idByURL[key] = entry.id }
        if entryByItemID[id] == nil { entryByItemID[id] = entry }
      }
      let lastVisitID = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM historyVisit")
      return HistoryIndexSnapshot(entries: entries, itemIDs: itemIDs, workspaceScores: workspaceScores,
                                  lastVisitID: lastVisitID, latestVisitByItem: latestVisitByItem,
                                  idByURL: idByURL, entryByItemID: entryByItemID)
    }
  }

  /// Visits newest first (command bar History filter), bounded. Synchronous read (WAL: never blocks on the writer).
  public nonisolated static func recentVisits(in database: AppDatabase, limit: Int = 5_000) throws -> [HistoryVisitEntry] {
    try database.writer.read { db in
      let rows = try Row.fetchAll(db, sql: """
        SELECT historyItem.url AS url, historyVisit.title AS title, historyItem.title AS itemTitle,
               historyVisit.visitedAt AS visitedAt, historyItem.faviconURL AS faviconURL
        FROM historyVisit JOIN historyItem ON historyItem.id = historyVisit.itemId
        ORDER BY historyVisit.visitedAt DESC LIMIT ?
        """, arguments: [limit])
      return rows.compactMap { row in
        guard let s: String = row["url"], let url = URL(string: s), let date: Date = row["visitedAt"] else { return nil }
        let title: String? = row["title"]
        let itemTitle: String? = row["itemTitle"]
        let favicon: String? = row["faviconURL"]
        return HistoryVisitEntry(url: url, title: (title?.isEmpty == false ? title : itemTitle) ?? "", visitDate: date,
                                 faviconURL: favicon.flatMap(URL.init(string:)))
      }
    }
  }
}
