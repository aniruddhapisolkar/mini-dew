import Foundation
import GRDB
import os

/// What live sync notes from a batch's changes (`LiveSyncService`): its state that changed, to write with the batch.
@MainActor
public protocol LiveSyncTap: AnyObject {
  func liveWrites(for drained: ModelChangeLog.Drained) -> LiveStateWrites?
  /// `writes` went with a batch that wasn't saved: they're written again with a later one.
  func liveWritesNotSaved(_ writes: LiveStateWrites)
}

/// Why a save didn't go through (`SessionStore.onSaveFailure`).
public enum SaveFailure: Equatable, Sendable {
  /// The disk is full (SQLite's `SQLITE_FULL`).
  case diskFull
  /// Anything else (an I/O error, a pinned or read-only file…).
  case other

  init(_ error: any Error) {
    self = (error as? DatabaseError)?.resultCode == .SQLITE_FULL ? .diskFull : .other
  }
}

/// Serial off-main writer. Batches arrive in order from the main actor and are applied one transaction each.
public actor PersistenceWriter {
  private let database: AppDatabase
  public private(set) var appliedBatches = 0
  public private(set) var lastError: String?
  /// Highest batch sequence already written by a synchronous flush (quit): older batches still queued here are
  /// skipped so they can never overwrite newer rows. Read/written only inside serialized database writes.
  nonisolated let fence = WriteFence()

  public init(database: AppDatabase) { self.database = database }

  /// Writes `batch` in one transaction. Returns why it failed, nil once written (or skipped: empty, or already written by
  /// a synchronous flush).
  @discardableResult
  public func apply(_ batch: ChangeBatch, sequence: Int = .max) -> SaveFailure? {
    guard !batch.isEmpty else { return nil }
    do {
      let fence = self.fence
      try database.writer.write { db in
        guard sequence > fence.flushedThrough else { return }
        try batch.apply(db)
      }
      appliedBatches += 1
      return nil
    } catch {
      lastError = String(describing: error)
      Logger(subsystem: "com.dewbrowser.macos", category: "persistence").error("write failed: \(String(describing: error), privacy: .public)")
      return SaveFailure(error)
    }
  }

  /// Returns once every previously enqueued batch has been applied.
  public func drain() {}
}

/// Sequence fence shared by the write-behind actor and the synchronous quit flush (both only touch it inside
/// GRDB's serialized write closures, the lock just makes that explicit to the compiler).
public final class WriteFence: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  public var flushedThrough: Int {
    get { lock.lock(); defer { lock.unlock() }; return value }
    set { lock.lock(); value = max(value, newValue); lock.unlock() }
  }
}

/// The library's rows as read and pre-parsed off the main actor (`SessionStore.readLibraryRows`), before any main-actor
/// model objects are made. Values only, read once and handed to the main thread once.
public struct LibraryRows: Sendable {
  fileprivate let prepared: SessionStore.PreparedRows

  /// Pre-fetched `appState` value for `key` (`SessionStore.readAppState`), avoiding synchronous launch SQLite reads.
  public func appStateValue(for key: String) -> String? {
    prepared.appState[key] ?? nil
  }

  /// Snapshot of all pre-fetched `appState` entries so callers can discard the full `PreparedRows` graph after load.
  public var appStateValues: [String: String?] {
    prepared.appState
  }
}

/// Loads the workspace/tab graph at launch and persists model changes write-behind.
///
/// The in-memory `BrowserLibrary` is the source of truth. Setters record into `ModelChangeLog`; the first
/// change schedules a flush `debounce` later which snapshots only the dirty rows into a `ChangeBatch` (on
/// main, O(dirty)) and hands it to `PersistenceWriter` (off main). `flushSynchronously()` is used at quit.
@MainActor
public final class SessionStore {
  public let database: AppDatabase
  public let writer: PersistenceWriter
  public let library: BrowserLibrary
  public var debounce: Duration = .milliseconds(150)
  /// Live sync: the state the drained changes make it note, written in the batch's transaction.
  public weak var liveTap: (any LiveSyncTap)?
  private var pendingFlush: Task<Void, Never>?
  private var lastWrite: Task<Void, Never>?
  public private(set) var flushCount = 0
  /// Batches handed to the writer and not yet confirmed written (the quit flush re-applies them first).
  private var inFlight: [(sequence: Int, batch: ChangeBatch)] = []
  /// What each of those batches drained from the change log, by sequence: kept here on the main actor (the items are
  /// model objects) for `saveEnded` to mark changed again if the write fails.
  private var drainedInFlight: [Int: ModelChangeLog.Drained] = [:]
  /// Saves that failed in a row since one last went through (0: saving normally).
  public private(set) var failedSaves = 0
  /// The first save that fails after saving normally (once per streak, not on every retry): the person is told.
  public var onSaveFailure: (@MainActor (SaveFailure) -> Void)?
  /// A save went through after failing: what was waiting is written.
  public var onSaveRecovered: (@MainActor () -> Void)?
  /// The wait before a save after one failed, doubling with each failure up to `maxRetryDelay`; changes made
  /// meanwhile wait with it (they would fail the same way).
  public var retryDelay: Duration = .seconds(2)
  public static let maxRetryDelay: Duration = .seconds(60)
  private var sequence = 0

  public init(database: AppDatabase, library: BrowserLibrary) {
    self.database = database
    self.writer = PersistenceWriter(database: database)
    self.library = library
  }

  /// Starts write-behind persistence (call after the library has been restored/seeded).
  public func startAutosave() {
    library.changeLog.onFirstChange = { [weak self] in self?.scheduleFlush() }
    if !library.changeLog.isEmpty { scheduleFlush() }
  }

  /// Stops write-behind persistence (the data is about to close: call `flushSynchronously()` first).
  public func stopAutosave() {
    library.changeLog.onFirstChange = nil
    pendingFlush?.cancel()
    pendingFlush = nil
  }

  /// Waits for the writes already handed to the writer, without starting another.
  public func waitForPendingWrites() async {
    await lastWrite?.value
  }

  private func scheduleFlush() {
    guard pendingFlush == nil else { return }
    let delay = failedSaves == 0 ? debounce : min(retryDelay * (1 << min(failedSaves - 1, 10)), Self.maxRetryDelay)
    pendingFlush = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: delay) } catch { return }
      guard let self else { return }
      self.pendingFlush = nil
      self.flush()
    }
  }

  /// Snapshots dirty rows and enqueues them on the writer.
  @discardableResult
  public func flush() -> Task<Void, Never>? {
    pendingFlush?.cancel()
    pendingFlush = nil
    let (batch, drained) = makeBatchKeepingDrained()
    guard !batch.isEmpty else { return lastWrite }
    flushCount += 1
    sequence += 1
    let seq = sequence
    inFlight.append((seq, batch))
    drainedInFlight[seq] = drained
    let writer = self.writer
    let previous = lastWrite
    let task = Task.detached(priority: .utility) { [weak self] in
      await previous?.value
      let failure = await writer.apply(batch, sequence: seq)
      await MainActor.run {
        guard let self else { return }
        self.inFlight.removeAll { $0.sequence <= seq }
        let drained = self.drainedInFlight.removeValue(forKey: seq) ?? ModelChangeLog.Drained()
        self.saveEnded(failure, batch: batch, drained: drained)
      }
    }
    lastWrite = task
    return task
  }

  /// Waits for all enqueued writes (tests).
  public func waitForWrites() async {
    flush()
    await lastWrite?.value
  }

  /// Whether every bookmark row `ids` names is in the database (read off the main actor): a save that went through
  /// (`TagShelves.settle`).
  public func hasBookmarkRows(_ ids: [String]) async -> Bool {
    guard !ids.isEmpty else { return true }
    let database = self.database
    let stored = try? await Task.detached {
      try database.writer.read { db in Set(try String.fetchAll(db, sql: "SELECT id FROM \(BookmarkRecord.databaseTableName)")) }
    }.value
    guard let stored else { return false }
    return ids.allSatisfy(stored.contains)
  }

  /// Saves what's changed and reads `event` back from the database (off the main actor): true when its row is there as
  /// it is now (its delivery), so that save went through, whatever other saves did meanwhile.
  public func saveAndCheck(_ event: AgentThreadEvent) async -> Bool {
    await waitForWrites()
    let database = self.database, id = event.id.uuidString, delivery = event.delivery?.rawValue
    let stored = try? await Task.detached {
      try database.writer.read { db in try AgentThreadEventRecord.fetchOne(db, key: id) }
    }.value
    guard let stored else { return false }
    return stored.delivery == delivery
  }

  /// Saves what's changed and reads `thread`'s row back (off the main actor): true when the launch would find it
  /// there as a cut run: not idle, with a chat, and with `run` as its run, or for a
  /// job's worker (`job`, under its lead) with that job in its chat. A Dew Agent run's first written step waits on it.
  public func hasSaved(thread: UUID, run: UUID?, job: UUID? = nil) async -> Bool {
    await waitForWrites()
    let database = self.database, id = thread.uuidString
    let stored = try? await Task.detached {
      try database.writer.read { db in try AgentThreadRecord.fetchOne(db, key: id) }
    }.value
    guard let stored, let transcript = stored.transcript, stored.state != AgentThread.State.idle.rawValue else { return false }
    if let run, stored.runId != run.uuidString { return false }
    if let job, !transcript.contains(job.uuidString) { return false }
    return true
  }

  /// Writes everything now on the calling thread (app termination).
  /// Batches still queued on the writer are re-applied first, in order (idempotent upserts/deletes; a write already
  /// running finishes before ours — GRDB serializes writes), and the fence makes the writer skip them afterwards.
  /// Returns whether it was written (nothing to write counts); when it wasn't, its changes wait for the next save.
  @discardableResult
  public func flushSynchronously() -> Bool {
    pendingFlush?.cancel()
    pendingFlush = nil
    let (batch, drained) = makeBatchKeepingDrained()
    let queued = inFlight
    guard !batch.isEmpty || !queued.isEmpty else { return true }
    sequence += 1
    let last = sequence
    let fence = writer.fence
    do {
      try database.writer.write { db in
        for item in queued where item.sequence > fence.flushedThrough { try item.batch.apply(db) }
        try batch.apply(db)
        fence.flushedThrough = last
      }
    } catch {
      // The error names the statement, never the values. The batches queued on the writer still run (the fence didn't
      // move) and answer for themselves; this one's changes wait for the next save (none at quit).
      Logger(subsystem: "com.dewbrowser.macos", category: "persistence")
        .error("final write failed (\(queued.count, privacy: .public) queued batch(es)): \(String(describing: error), privacy: .public)")
      inFlight = []
      saveEnded(SaveFailure(error), batch: batch, drained: drained)
      return false
    }
    inFlight = []
    if !batch.isEmpty { saveEnded(nil, batch: batch, drained: drained) }
    return true
  }

  /// A save went through (`failure` nil) or didn't. One that didn't marks its items changed again, so the next save
  /// writes them as they are then (never this batch's rows again, which may be older than a later batch's), and hands
  /// live sync's state back to be written again too; the first in a streak tells the person (`onSaveFailure`).
  private func saveEnded(_ failure: SaveFailure?, batch: ChangeBatch, drained: ModelChangeLog.Drained) {
    guard let failure else {
      guard failedSaves > 0 else { return }
      failedSaves = 0
      onSaveRecovered?()
      return
    }
    failedSaves += 1
    if let live = batch.live { liveTap?.liveWritesNotSaved(live) }
    // Its retry waits `retryDelay` (`scheduleFlush`), so the count goes up before the change log asks for one.
    library.changeLog.markChangedAgain(drained)
    if failedSaves == 1 { onSaveFailure?(failure) }
  }

  // MARK: Snapshot

  func makeBatch() -> ChangeBatch { makeBatchKeepingDrained().batch }

  private func makeBatchKeepingDrained() -> (batch: ChangeBatch, drained: ModelChangeLog.Drained) {
    let drained = library.changeLog.drain()
    var batch = Self.batch(for: drained, in: library)
    batch.live = liveTap?.liveWrites(for: drained)
    return (batch, drained)
  }

  /// The rows of the items in `drained`, and the ids of those that went (where an item is in the graph decides which).
  static func batch(for drained: ModelChangeLog.Drained, in library: BrowserLibrary) -> ChangeBatch {
    var batch = ChangeBatch()
    let live = Set((library.workspaces + library.archivedWorkspaces).map(ObjectIdentifier.init))
    // Incognito (private) workspaces are kept like quick ones (back after a relaunch, in place, with
    // their pages), their rows holding only what reopens them (`record(for:)`). A workspace turning private or normal
    // has its rows and its pages' rows written again (`Workspace.isPrivate`).
    for ws in drained.workspaces {
      if live.contains(ObjectIdentifier(ws)) {
        // (A workspace re-added by undo has its tabs and folders touched by `BrowserLibrary.attach`.)
        batch.upsertWorkspaces.append(record(for: ws))
      } else {
        batch.deleteWorkspaceIds.append(ws.id.uuidString)
      }
    }
    for tab in drained.tabs {
      // A page that's Dew's for a moment (`TabLiveState.isDewsOwn`: T3 Code's approval page) is never saved: it goes
      // when its moment ends, and doesn't come back after a quit.
      if let ws = tab.workspace, live.contains(ObjectIdentifier(ws)), !tab.liveState.pendingDeletion, !tab.liveState.isDewsOwn {
        batch.upsertTabs.append(record(for: tab, in: ws))
      } else {
        batch.deleteTabIds.append(tab.id.uuidString)
      }
    }
    for folder in drained.folders {
      if let ws = folder.workspace, live.contains(ObjectIdentifier(ws)), ws.folders.contains(folder) {
        batch.upsertFolders.append(record(for: folder, in: ws))
      } else {
        batch.deleteFolderIds.append(folder.id.uuidString)
      }
    }
    for divider in drained.dividers {
      if let folder = divider.folder, folder.dividers.contains(divider), let ws = folder.workspace,
         live.contains(ObjectIdentifier(ws)), ws.folders.contains(folder) {
        batch.upsertDividers.append(record(for: divider, in: folder))
      } else {
        batch.deleteDividerIds.append(divider.id.uuidString)
      }
    }
    if drained.currentWorkspace || drained.library {
      // An incognito workspace too: the app reopens in it, as it reopens in a quick one.
      batch.appState.append(AppStateRecord(key: AppStateKey.currentWorkspaceId, value: library.currentWorkspace?.id.uuidString))
      if let rekeyed = library.legacyExternalLinksPrivateID {
        batch.appState.append(AppStateRecord(key: AppStateKey.legacyExternalLinksPrivateId, value: rekeyed.uuidString))
      }
    }
    // Shelves aren't among the library rows a whole library rewrites (an import or cloud session swaps no shelves):
    // written item by item, before that.
    for id in drained.bookmarks.sorted() {
      if let item = library.shelfItem(id) {
        batch.upsertBookmarks.append(record(for: item))
      } else {
        batch.deleteBookmarkIds.append(id)
      }
    }
    // Agents' threads, item by item like Shelves (a whole library swapped in brings none), in the same batch as their
    // tabs in the hub.
    for id in drained.agentThreads.sorted(by: { $0.uuidString < $1.uuidString }) {
      if let thread = library.agentThread(id) {
        batch.upsertAgentThreads.append(record(for: thread))
      } else {
        batch.deleteAgentThreadIds.append(id.uuidString)
      }
    }
    // Their events, item by item (a deleted thread's go with its row).
    for id in drained.agentThreadEvents.sorted(by: { $0.uuidString < $1.uuidString }) {
      if let event = library.agentThreadEvent(id) {
        guard library.agentThread(event.threadID) != nil else { continue }
        batch.upsertAgentThreadEvents.append(record(for: event))
      } else {
        batch.deleteAgentThreadEventIds.append(id.uuidString)
      }
    }
    guard !drained.library else {
      batch.libraryRows = libraryRows(library)
      return batch
    }
    for tab in drained.favorites {
      if tab.isFavorite, let scope = tab.favoriteScope {
        batch.upsertFavorites.append(favoriteRecord(for: tab, in: scope))
      } else {
        batch.deleteFavoriteIds.append(tab.id.uuidString)
      }
    }
    for id in drained.profiles {
      if let profile = library.profiles.first(where: { $0.id == id }) {
        batch.upsertProfiles.append(record(for: profile))
      } else {
        batch.deleteProfileIds.append(id.uuidString)
        if library.deletedProfileIDs.contains(id) { batch.deletedProfiles.append(DeletedProfileRecord(id: id.uuidString)) }
      }
    }
    var written = Set<String>()
    for site in drained.sites {
      let isDefault = site === library.defaultPagePreference
      guard isDefault || library.pagePreferences.contains(where: { $0 === site }) else { continue }
      guard let row = record(for: site) else { continue }
      if written.insert(row.host).inserted { batch.upsertSites.append(row) }
    }
    batch.deleteSiteHosts = drained.removedSites.subtracting(written).sorted()
    for id in drained.linkRules {
      if let rule = library.linkRules.first(where: { $0.id == id }) {
        batch.upsertLinkRules.append(record(for: rule))
      } else {
        batch.deleteLinkRuleIds.append(id.uuidString)
      }
    }
    for id in drained.tweaks {
      if let tweak = library.tweak(withID: id) {
        batch.upsertTweaks.append(record(for: tweak))
      } else {
        batch.deleteTweakIds.append(id.uuidString)
      }
    }
    for id in drained.drawnSymbols {
      if let symbol = library.drawnSymbol(withID: id) {
        batch.upsertDrawnSymbols.append(record(for: symbol))
      } else {
        batch.deleteDrawnSymbolIds.append(id.uuidString)
      }
    }
    batch.settings = drained.settings.intersection(SettingKey.all).sorted().map { settingRecord($0, library) }
    return batch
  }

  /// Every row the library holds besides the workspaces' (a whole library written again, `ModelChangeLog.touchLibrary`).
  static func libraryRows(_ library: BrowserLibrary) -> ChangeBatch.LibraryRows {
    ChangeBatch.LibraryRows(
      favorites: library.favoriteSets.flatMap { scope, tabs in tabs.map { favoriteRecord(for: $0, in: scope) } },
      profiles: library.profiles.map(record(for:)),
      deletedProfiles: library.deletedProfileIDs.map { DeletedProfileRecord(id: $0.uuidString) },
      sites: siteRecords(library.pagePreferences, default: library.defaultPagePreference),
      linkRules: library.linkRules.map(record(for:)),
      tweaks: library.tweaks.map(record(for:)),
      drawnSymbols: library.drawnSymbols.map(record(for:)),
      settings: SettingKey.all.map { settingRecord($0, library) })
  }

  /// The rows of the site settings, one per host (the first row of a host wins), the default's last.
  static func siteRecords(_ rows: [PagePreference], default defaultRow: PagePreference) -> [SiteRecord] {
    var seen: Set<String> = [SiteRecord.defaultHost]
    return rows.compactMap(record(for:)).filter { seen.insert($0.host).inserted } + [record(for: defaultRow) ?? SiteRecord(host: SiteRecord.defaultHost)]
  }

  static func settingRecord(_ key: String, _ library: BrowserLibrary) -> SettingRecord {
    let value: String? = switch key {
    case SettingKey.defaultProfileId: DewStorageMigration.encode(library.defaultProfileID.uuidString)
    case SettingKey.linkPreviewMode: DewStorageMigration.encode(library.linkPreviewMode.rawValue)
    case SettingKey.tweaksOff: library.tweaksOff ? DewStorageMigration.encode(true) : nil
    case SettingKey.retiredAgentThreads:
      library.retiredAgentThreads.isEmpty ? nil
        : DewStorageMigration.encode(RetiredAgentThreadsSetting(
          at: Dictionary(uniqueKeysWithValues: library.retiredAgentThreads.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) }),
          sourcePrivate: library.privatelyRetiredAgentThreads.map(\.uuidString).sorted()))
    default: nil
    }
    return SettingRecord(key: key, value: value)
  }

  static func favoriteRecord(for tab: BrowserTab, in scope: FavoriteScope) -> FavoriteRecord {
    FavoriteRecord(id: tab.id.uuidString, scope: scope.storageKey, sortKey: tab.sortKey, url: tab.url?.absoluteString, title: tab.title,
                 overriddenTitle: tab.overriddenTitle, faviconURL: tab.faviconURL?.absoluteString, lastAccessed: tab.lastAccessed,
                 createdAt: tab.createdAt, originWorkspaceId: tab.favoriteOrigin?.workspaceID.uuidString,
                 originPreviousTabId: tab.favoriteOrigin?.previousTabID?.uuidString,
                 originParentTabId: tab.favoriteOrigin?.parentTabID?.uuidString,
                 originPreviousSiblingId: tab.favoriteOrigin?.previousSiblingID?.uuidString, pinned: tab.pinned,
                 pinnedURL: tab.pinnedURL?.absoluteString, dewAgentReport: tab.liveState.savedReportJSON,
                 overriddenTitleAddress: tab.overriddenTitleAddress, overriddenTitleFromVisit: tab.overriddenTitleFromVisit)
  }

  static func record(for profile: BrowserProfile) -> ProfileRecord {
    ProfileRecord(id: profile.id.uuidString, sortKey: profile.isPersonal ? 0 : profile.sortKey, name: profile.name,
                  color: profile.color.rawValue, createdAt: profile.createdAt,
                  sites: profile.sites.isEmpty ? nil : DewStorageMigration.encode(profile.sites))
  }

  static func record(for rule: LinkRule) -> LinkRuleRecord {
    LinkRuleRecord(id: rule.id.uuidString, sortKey: rule.sortKey, match: rule.match.rawValue, text: rule.text,
                   workspaceId: rule.workspaceID.uuidString)
  }

  static func record(for tweak: Tweak) -> TweakRecord {
    TweakRecord(id: tweak.id.uuidString, sortKey: tweak.sortKey, recipe: json(tweak.recipe.value), isOn: tweak.isOn, version: tweak.version,
                versions: json(.array(tweak.versions.map(\.value))), source: json(tweak.source.value),
                createdAt: tweak.createdAt.timeIntervalSince1970, updatedAt: tweak.updatedAt.timeIntervalSince1970)
  }

  nonisolated static func tweak(from r: TweakRecord) -> Tweak? {
    guard let id = UUID(uuidString: r.id), let recipe = value(r.recipe).flatMap(TweakRecipe.init(value:)) else { return nil }
    return Tweak(id: id, recipe: recipe, isOn: r.isOn, version: r.version,
                 versions: (value(r.versions)?.array ?? []).compactMap(TweakVersion.init(value:)), source: TweakSource(value: value(r.source)),
                 createdAt: Date(timeIntervalSince1970: r.createdAt), updatedAt: Date(timeIntervalSince1970: r.updatedAt), sortKey: r.sortKey)
  }

  static func record(for symbol: DrawnSymbol) -> DrawnSymbolRecord {
    DrawnSymbolRecord(id: symbol.id.uuidString, name: symbol.name, svg: symbol.svg, format: symbol.format, by: symbol.by,
                      createdAt: symbol.createdAt.timeIntervalSince1970)
  }

  nonisolated static func drawnSymbol(from r: DrawnSymbolRecord) -> DrawnSymbol? {
    guard let id = UUID(uuidString: r.id) else { return nil }
    return DrawnSymbol(id: id, name: r.name, svg: r.svg, format: r.format, by: r.by, createdAt: Date(timeIntervalSince1970: r.createdAt))
  }

  static func record(for item: ShelfItem) -> BookmarkRecord {
    BookmarkRecord(id: item.id, parentId: item.parentID, sortKey: item.sortKey, kind: item.kind.rawValue, title: item.title,
                   url: item.url?.absoluteString, icon: item.icon, addedAt: item.addedAt, source: item.source, sourceId: item.sourceID,
                   keepsTitle: item.keepsTitle)
  }

  nonisolated static func shelfItem(from r: BookmarkRecord) -> ShelfItem? {
    guard let kind = ShelfItem.Kind(rawValue: r.kind) else { return nil }
    let url = r.url.flatMap(URL.init(string:))
    if kind == .page, url == nil { return nil }
    return ShelfItem(id: r.id, parentID: r.parentId, sortKey: r.sortKey, kind: kind, title: r.title, url: kind == .page ? url : nil,
                     icon: r.icon, addedAt: r.addedAt, source: r.source, sourceID: r.sourceId, keepsTitle: r.keepsTitle)
  }

  static func record(for thread: AgentThread) -> AgentThreadRecord {
    AgentThreadRecord(id: thread.id.uuidString, agentKind: thread.kind.rawValue, agentName: thread.agentName, title: thread.title,
                      sourceWorkspaceId: thread.sourceWorkspaceID?.uuidString, sourceProfileId: thread.sourceProfileID?.uuidString,
                      surface: thread.surface.rawValue, tabId: thread.tabID?.uuidString, folderId: thread.folderID?.uuidString,
                      sessionId: thread.sessionID, externalConversationId: thread.externalConversationID, executionMacId: thread.executionMacID,
                      createdAt: thread.createdAt, lastMessageAt: thread.lastMessageAt, lastActivityAt: thread.lastActivityAt,
                      readAt: thread.readAt, archivedAt: thread.archivedAt, state: thread.state.rawValue, runId: thread.runID?.uuidString,
                      pendingRequest: thread.pendingRequest.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) },
                      transcript: thread.transcript, titleSource: thread.titleSource?.rawValue, usedAt: thread.usedAt,
                      executionMacName: thread.executionMacName, sourceIsPrivate: thread.sourceIsPrivate, remote: thread.isRemote ? true : nil,
                      leadId: thread.leadID?.uuidString)
  }

  static func record(for event: AgentThreadEvent) -> AgentThreadEventRecord {
    AgentThreadEventRecord(id: event.id.uuidString, threadId: event.threadID.uuidString, kind: event.kind.rawValue,
                           author: event.author.rawValue, text: event.text, requestId: event.requestID?.uuidString,
                           createdAt: event.createdAt, claimedAt: event.claimedAt, delivery: event.delivery?.rawValue,
                           deliveryNote: event.deliveryNote, fromMac: event.fromMac, dispatchedAt: event.dispatchedAt,
                           attachments: event.attachments.isEmpty ? nil
                             : (try? JSONEncoder().encode(event.attachments)).map { String(decoding: $0, as: UTF8.self) })
  }

  /// An event from its row (nil when its id, thread, kind or author can't be read: a newer Dew's kind is left out).
  nonisolated static func agentThreadEvent(from r: AgentThreadEventRecord) -> AgentThreadEvent? {
    guard let id = UUID(uuidString: r.id), let thread = UUID(uuidString: r.threadId), let kind = AgentThreadEvent.Kind(rawValue: r.kind),
          let author = AgentThreadEvent.Author(rawValue: r.author) else { return nil }
    return AgentThreadEvent(id: id, threadID: thread, kind: kind, author: author, text: r.text,
                            requestID: r.requestId.flatMap(UUID.init(uuidString:)), createdAt: r.createdAt, claimedAt: r.claimedAt,
                            delivery: r.delivery.flatMap(AgentThreadEvent.Delivery.init(rawValue:)), deliveryNote: r.deliveryNote,
                            fromMac: r.fromMac, dispatchedAt: r.dispatchedAt,
                            // Attachments that can't be read (a newer Dew's) leave the reply its words.
                            attachments: r.attachments.flatMap { try? JSONDecoder().decode([AgentAttachment].self, from: Data($0.utf8)) } ?? [])
  }

  /// A thread from its row (nil without a readable id). A kind or surface a newer Dew wrote reads as an outside agent's.
  nonisolated static func agentThread(from r: AgentThreadRecord) -> AgentThread? {
    guard let id = UUID(uuidString: r.id) else { return nil }
    var thread = AgentThread(id: id, kind: AgentThread.Kind(rawValue: r.agentKind) ?? .outside, agentName: r.agentName, title: r.title,
                       sourceWorkspaceID: r.sourceWorkspaceId.flatMap(UUID.init(uuidString:)),
                       sourceProfileID: r.sourceProfileId.flatMap(UUID.init(uuidString:)),
                       surface: AgentThread.Surface(rawValue: r.surface) ?? .outside, tabID: r.tabId.flatMap(UUID.init(uuidString:)),
                       folderID: r.folderId.flatMap(UUID.init(uuidString:)), sessionID: r.sessionId,
                       externalConversationID: r.externalConversationId, executionMacID: r.executionMacId, createdAt: r.createdAt,
                       lastMessageAt: r.lastMessageAt, lastActivityAt: r.lastActivityAt, readAt: r.readAt, archivedAt: r.archivedAt,
                       state: AgentThread.State(rawValue: r.state) ?? .idle, runID: r.runId.flatMap(UUID.init(uuidString:)),
                       pendingRequest: r.pendingRequest.flatMap { try? JSONDecoder().decode(AgentThread.PendingRequest.self, from: Data($0.utf8)) },
                       transcript: r.transcript)
    thread.titleSource = r.titleSource.flatMap(AgentThread.TitleSource.init(rawValue:))
    thread.usedAt = r.usedAt
    thread.executionMacName = r.executionMacName
    thread.sourceIsPrivate = r.sourceIsPrivate
    thread.isRemote = r.remote == true
    thread.leadID = r.leadId.flatMap(UUID.init(uuidString:))
    return thread
  }

  private static func json(_ value: LiveValue) -> String {
    (try? JSONEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
  }

  private nonisolated static func value(_ json: String) -> LiveValue? {
    try? JSONDecoder().decode(LiveValue.self, from: Data(json.utf8))
  }

  static func record(for folder: PageFolder, in ws: Workspace) -> FolderRecord {
    FolderRecord(id: folder.id.uuidString, workspaceId: ws.id.uuidString, sortKey: folder.sortKey, name: folder.name, icon: folder.icon,
                 collapsed: folder.isCollapsed, anchorBefore: folder.anchor.before?.uuidString, anchorAfter: folder.anchor.after?.uuidString,
                 pinned: folder.isPinned)
  }

  static func record(for divider: PageDivider, in folder: PageFolder) -> DividerRecord {
    DividerRecord(id: divider.id.uuidString, folderId: folder.id.uuidString, sortKey: divider.sortKey, name: divider.name,
                  icon: divider.icon, collapsed: divider.isCollapsed, anchorBefore: divider.anchor.before?.uuidString,
                  anchorAfter: divider.anchor.after?.uuidString)
  }

  /// The creation date written for an incognito workspace and its pages: none of their times are kept.
  static let undated = Date(timeIntervalSince1970: 0)

  /// An incognito workspace's row keeps its title, icon, place and settings, not its unread dot or
  /// creation time. Archived, it stays archived without the time it was archived (Archived Workspaces shows none for it).
  static func record(for ws: Workspace) -> WorkspaceRecord {
    let incognito = ws.isPrivate
    return WorkspaceRecord(id: ws.id.uuidString, sortKey: ws.sortKey, title: ws.title, icon: ws.icon, iconURL: ws.iconURL?.absoluteString,
                           isPrivate: incognito, autoClosing: ws.closesWhenEmpty,
                           archivedAt: incognito ? ws.archivedTimestamp.map { _ in undated } : ws.archivedTimestamp,
                           showBadge: incognito ? false : ws.showBadge,
                           primaryTabId: ws.primaryTab?.id.uuidString, secondaryTabId: ws.secondaryTab?.id.uuidString,
                           createdAt: incognito ? undated : ws.createdAt, profileId: ws.profileID?.uuidString,
                           theme: ws.theme?.json)
  }

  /// An incognito workspace's page keeps only what reopens it in place: its address, its title (and
  /// the name it was given), its position (order, parent, side, collapsed) and its own profile, kept for when it isn't
  /// incognito any more as its workspace's is. No icon, lock, "Keep loaded", sender, times or
  /// Dew Agent report; its back/forward list, cookies and site data are never on disk.
  static func record(for tab: BrowserTab, in ws: Workspace) -> TabRecord {
    guard !ws.isPrivate else {
      return TabRecord(id: tab.id.uuidString, workspaceId: ws.id.uuidString, sortKey: tab.sortKey, parentId: tab.parent?.id.uuidString,
                       url: tab.url?.absoluteString, title: tab.title, overriddenTitle: tab.overriddenTitle, faviconURL: nil,
                       displayInSideView: tab.displayInSideView, pinned: false, pinnedURL: nil,
                       collapseChildren: tab.collapseChildren, lastAccessed: nil,
                       createdAt: undated, dewAgentReport: nil, folderId: tab.folderID?.uuidString, dividerId: tab.dividerID?.uuidString,
                       overriddenTitleAddress: tab.overriddenTitleAddress, overriddenTitleFromVisit: tab.overriddenTitleFromVisit,
                       attachedTo: tab.attachedToID?.uuidString, profileId: tab.profileID?.uuidString)
    }
    return TabRecord(id: tab.id.uuidString, workspaceId: ws.id.uuidString, sortKey: tab.sortKey, parentId: tab.parent?.id.uuidString,
                     url: tab.url?.absoluteString, title: tab.title, overriddenTitle: tab.overriddenTitle,
                     faviconURL: tab.faviconURL?.absoluteString, displayInSideView: tab.displayInSideView,
                     pinned: tab.pinned, pinnedURL: tab.pinnedURL?.absoluteString, collapseChildren: tab.collapseChildren,
                     lastAccessed: tab.lastAccessed, createdAt: tab.createdAt, dewAgentReport: tab.liveState.savedReportJSON,
                     folderId: tab.folderID?.uuidString, dividerId: tab.dividerID?.uuidString,
                     overriddenTitleAddress: tab.overriddenTitleAddress, overriddenTitleFromVisit: tab.overriddenTitleFromVisit,
                     attachedTo: tab.attachedToID?.uuidString, profileId: tab.profileID?.uuidString, keepLoaded: tab.keepLoaded)
  }

  /// A site's row (nil for one with no usable host, `SiteRecord.key(for:)`).
  static func record(for p: PagePreference) -> SiteRecord? {
    guard let key = SiteRecord.key(for: p.host) else { return nil }
    return SiteRecord(host: key, camera: p.camera?.storageName, microphone: p.microphone?.storageName,
               location: p.location?.storageName, notifications: p.notifications?.storageName, autoPlay: p.autoPlay?.storageName,
               adBlock: p.adBlockSetting.map { $0 == .on ? SiteRecord.on : SiteRecord.off },
               popOuts: p.popOutSetting.map { $0 == .on ? SiteRecord.on : SiteRecord.off },
               zoomFactor: p.zoomFactor, userAgent: p.userAgent, openIn: p.openInWorkspace?.stringValue, engine: p.engine?.rawValue)
  }

  /// A site's settings from its row (the default row's host is nil).
  static func pagePreference(from r: SiteRecord) -> PagePreference {
    let p = PagePreference(host: r.host == SiteRecord.defaultHost ? nil : r.host)
    p.camera = PagePreference.Permission(storageName: r.camera)
    p.microphone = PagePreference.Permission(storageName: r.microphone)
    p.location = PagePreference.Permission(storageName: r.location)
    p.notifications = PagePreference.Permission(storageName: r.notifications)
    p.autoPlay = PagePreference.Permission(storageName: r.autoPlay)
    p.adBlockSetting = r.adBlock.map { $0 == SiteRecord.on ? .on : .off }
    p.popOutSetting = r.popOuts.map { $0 == SiteRecord.on ? .on : .off }
    p.zoomFactor = r.zoomFactor
    p.userAgent = r.userAgent
    p.openInWorkspace = PagePreference.OpenInWorkspace(stringValue: r.openIn)
    p.engine = r.engine.flatMap(PageEngine.init(rawValue:))
    return p
  }

  nonisolated static func decode(_ s: String?) -> [String] {
    guard let s, let data = s.data(using: .utf8) else { return [] }
    return (try? JSONDecoder().decode([String].self, from: data)) ?? []
  }

  // MARK: Load

  /// Every row the library is loaded from.
  struct StoredRows: Sendable {
    var workspaces: [WorkspaceRecord]
    var tabs: [TabRecord]
    var folders: [FolderRecord]
    var dividers: [DividerRecord]
    var favorites: [FavoriteRecord]
    var profiles: [ProfileRecord]
    var deletedProfiles: [DeletedProfileRecord]
    var sites: [SiteRecord]
    var linkRules: [LinkRuleRecord]
    var tweaks: [TweakRecord]
    var drawnSymbols: [DrawnSymbolRecord]
    var bookmarks: [BookmarkRecord]
    /// Every bookmark row's id, read or not: the ones `bookmarks` couldn't take are held (`restoreShelves`).
    var bookmarkIDs: [String]
    var agentThreads: [AgentThreadRecord]
    var agentThreadEvents: [AgentThreadEventRecord]
    var settings: [SettingRecord]
    var appState: [AppStateRecord]
    var skipped: Int

    static func fetch(_ db: Database) throws -> StoredRows {
      var skipped = 0
      let rows = StoredRows(workspaces: try readable(WorkspaceRecord.order(Column("sortKey")), db, skipped: &skipped),
                            tabs: try readable(TabRecord.order(Column("workspaceId"), Column("sortKey")), db, skipped: &skipped),
                            folders: try readable(FolderRecord.order(Column("workspaceId"), Column("sortKey")), db, skipped: &skipped),
                            dividers: try readable(DividerRecord.order(Column("folderId"), Column("sortKey")), db, skipped: &skipped),
                            favorites: try readable(FavoriteRecord.order(Column("scope"), Column("sortKey")), db, skipped: &skipped),
                            profiles: try readable(ProfileRecord.order(Column("sortKey")), db, skipped: &skipped),
                            deletedProfiles: try readable(DeletedProfileRecord.all(), db, skipped: &skipped),
                            sites: try readable(SiteRecord.all(), db, skipped: &skipped),
                            linkRules: try readable(LinkRuleRecord.order(Column("sortKey")), db, skipped: &skipped),
                            tweaks: try readable(TweakRecord.order(Column("sortKey")), db, skipped: &skipped),
                            drawnSymbols: try readable(DrawnSymbolRecord.order(Column("createdAt")), db, skipped: &skipped),
                            bookmarks: try readable(BookmarkRecord.all(), db, skipped: &skipped),
                            bookmarkIDs: try String.fetchAll(db, sql: "SELECT id FROM \(BookmarkRecord.databaseTableName)"),
                            agentThreads: try readable(AgentThreadRecord.order(Column("createdAt")), db, skipped: &skipped),
                            agentThreadEvents: try readable(AgentThreadEventRecord.order(Column("threadId"), Column("createdAt")), db, skipped: &skipped),
                            settings: try readable(SettingRecord.all(), db, skipped: &skipped),
                            appState: try readable(AppStateRecord.all(), db, skipped: &skipped),
                            skipped: skipped)
      if skipped > 0 {
        Logger(subsystem: "com.dewbrowser.macos", category: "persistence").error("load: \(skipped, privacy: .public) unreadable row(s) skipped")
      }
      return rows
    }

    /// A table's rows. One that can't be read (a value of the wrong kind) is skipped rather than failing the whole load:
    /// a single bad row would otherwise keep Dew from opening at all.
    static func readable<R: FetchableRecord & TableRecord>(_ request: QueryInterfaceRequest<R>, _ db: Database,
                                                          skipped: inout Int) throws -> [R] {
      do {
        return try request.fetchAll(db)
      } catch {
        // Read row by row: a database error (not a bad row) fails here too, and is thrown.
        var kept: [R] = []
        let cursor = try Row.fetchCursor(db, request)
        while let row = try cursor.next() {
          if let record = try? R(row: row) { kept.append(record) } else { skipped += 1 }
        }
        return kept
      }
    }
  }

  /// Value-parsed rows ready for `loadLibrary` on the main actor. Built off the main thread in `readLibraryRows` while
  /// the engine starts (`LaunchPrefetch`), moving thousands of `UUID`/`URL`/JSON parses and dictionary groupings off
  /// launch's main-thread critical path.
  struct PreparedRows: Sendable {
    struct PreparedTab: Sendable {
      var id: UUID
      var rawID: String
      var parentRawID: String?
      var storedURL: URL?
      var title: String?
      var overriddenTitle: String?
      var overriddenTitleAddress: String?
      var overriddenTitleFromVisit: Bool
      var faviconURL: URL?
      var displayInSideView: Bool
      var pinned: Bool
      var pinnedURL: URL?
      var collapseChildren: Bool
      /// `BrowserTab.attachedToID` (`v26-attached-side-page`).
      var attachedTo: UUID?
      /// `BrowserTab.profileID` (`v34-page-profile`).
      var profileID: UUID?
      /// `BrowserTab.keepLoaded` (`v38-keep-page-loaded`).
      var keepLoaded: Bool
      var lastAccessed: Date?
      var createdAt: Date
      var dewAgentReport: String?
      var membership: FolderMembership?
      var sortKey: Double
    }

    struct PreparedDivider: Sendable {
      var id: UUID
      var sortKey: Double
      var name: String
      var icon: String?
      var collapsed: Bool
      var anchor: FolderAnchor
    }

    struct PreparedFolder: Sendable {
      var id: UUID
      var sortKey: Double
      var name: String
      var icon: String?
      var collapsed: Bool
      var pinned: Bool
      var anchor: FolderAnchor
      var dividers: [PreparedDivider]
    }

    struct PreparedWorkspace: Sendable {
      var id: UUID
      var title: String?
      var icon: String?
      var iconURL: URL?
      var isPrivate: Bool
      var profileID: UUID?
      var theme: CustomTheme?
      var autoClosing: Bool
      var archivedAt: Date?
      var showBadge: Bool
      var sortKey: Double
      var primaryTabRawID: String?
      var secondaryTabRawID: String?
      var createdAt: Date
      var tabs: [PreparedTab]
      var hasParentLinks: Bool
      var folders: [PreparedFolder]
    }

    struct PreparedFavorite: Sendable {
      var scope: FavoriteScope
      var id: UUID
      var storedURL: URL?
      var title: String?
      var overriddenTitle: String?
      var overriddenTitleAddress: String?
      var overriddenTitleFromVisit: Bool
      var faviconURL: URL?
      var lastAccessed: Date?
      var createdAt: Date
      var pinned: Bool
      var pinnedURL: URL?
      var dewAgentReport: String?
      var sortKey: Double
      var origin: FavoriteOrigin?
    }

    var workspaces: [PreparedWorkspace]
    var sites: [SiteRecord]
    var profiles: [BrowserProfile]
    var deletedProfileIDs: Set<UUID>
    var defaultProfileID: UUID?
    var currentWorkspaceID: UUID?
    var legacyExternalLinksPrivateID: UUID?
    var linkPreviewMode: LinkPreviewMode?
    var tweaksOff: Bool
    var savedFolderKeys: [UUID: Double]
    var favorites: [PreparedFavorite]
    var linkRules: [LinkRule]
    var tweaks: [Tweak]
    var drawnSymbols: [DrawnSymbol]
    var agentThreads: [AgentThread]
    var agentThreadEvents: [AgentThreadEvent]
    /// The threads this Mac retired for the account (part 4): their ids and when, and those taken back as private.
    var retiredAgentThreads: RetiredAgentThreadsSetting?
    var shelfItems: [ShelfItem]
    var heldBookmarkIDs: Set<String>
    var appState: [String: String?]
    var skipped: Int
    var linkRuleIDs: [String]
    var favoriteIDs: [String]
    var profileIDs: [String]
    var tweakIDs: [String]
    var drawnSymbolIDs: [String]

    init(rows: StoredRows) {
      let decoder = JSONDecoder()
      func decodeJSON<T: Decodable>(_ type: T.Type, from string: String?) -> T? {
        guard let string, let data = string.data(using: .utf8) else { return nil }
        return try? decoder.decode(type, from: data)
      }

      var tabsByWorkspace: [String: [TabRecord]] = [:]
      tabsByWorkspace.reserveCapacity(rows.workspaces.count)
      for t in rows.tabs { tabsByWorkspace[t.workspaceId, default: []].append(t) }
      var foldersByWorkspace: [String: [FolderRecord]] = [:]
      for f in rows.folders { foldersByWorkspace[f.workspaceId, default: []].append(f) }
      var dividersByFolder: [String: [DividerRecord]] = [:]
      for d in rows.dividers { dividersByFolder[d.folderId, default: []].append(d) }

      var preparedWorkspaces: [PreparedWorkspace] = []
      preparedWorkspaces.reserveCapacity(rows.workspaces.count)
      var pageIDs = Set<UUID>()
      let needsPageIDs = !rows.favorites.isEmpty
      if needsPageIDs { pageIDs.reserveCapacity(rows.tabs.count) }

      for r in rows.workspaces {
        guard let id = UUID(uuidString: r.id) else { continue }
        let rawTabs = tabsByWorkspace[r.id] ?? []
        var preparedTabs: [PreparedTab] = []
        preparedTabs.reserveCapacity(rawTabs.count)
        var hasParentLinks = false
        for tr in rawTabs {
          guard let tid = UUID(uuidString: tr.id) else { continue }
          if needsPageIDs { pageIDs.insert(tid) }
          if tr.parentId != nil { hasParentLinks = true }
          let membership = tr.folderId.flatMap(UUID.init(uuidString:)).map {
            FolderMembership(folderID: $0, dividerID: tr.dividerId.flatMap(UUID.init(uuidString:)))
          }
          let report: String? = r.isPrivate ? nil : tr.dewAgentReport
          preparedTabs.append(PreparedTab(
            id: tid, rawID: tr.id, parentRawID: tr.parentId,
            storedURL: BrowserTab.storedURL(tr.url.flatMap(URL.init(string:))),
            title: tr.title, overriddenTitle: tr.overriddenTitle,
            overriddenTitleAddress: tr.overriddenTitleAddress, overriddenTitleFromVisit: tr.overriddenTitleFromVisit,
            faviconURL: tr.faviconURL.flatMap(URL.init(string:)), displayInSideView: tr.displayInSideView,
            pinned: tr.pinned, pinnedURL: tr.pinnedURL.flatMap(URL.init(string:)),
            collapseChildren: tr.collapseChildren, attachedTo: tr.attachedTo.flatMap(UUID.init(uuidString:)),
            profileID: tr.profileId.flatMap(UUID.init(uuidString:)), keepLoaded: tr.keepLoaded,
            lastAccessed: tr.lastAccessed,
            createdAt: tr.createdAt, dewAgentReport: report, membership: membership, sortKey: tr.sortKey))
        }

        var seenFolderOrDivider = Set<UUID>()
        let preparedFolders: [PreparedFolder] = (foldersByWorkspace[r.id] ?? []).compactMap { f in
          guard let fid = UUID(uuidString: f.id), seenFolderOrDivider.insert(fid).inserted else { return nil }
          let divs: [PreparedDivider] = (dividersByFolder[f.id] ?? []).compactMap { d in
            guard let did = UUID(uuidString: d.id), seenFolderOrDivider.insert(did).inserted else { return nil }
            return PreparedDivider(id: did, sortKey: d.sortKey, name: d.name, icon: d.icon, collapsed: d.collapsed,
                                   anchor: FolderAnchor(before: d.anchorBefore.flatMap(UUID.init(uuidString:)),
                                                        after: d.anchorAfter.flatMap(UUID.init(uuidString:))))
          }
          return PreparedFolder(id: fid, sortKey: f.sortKey, name: f.name, icon: f.icon, collapsed: f.collapsed,
                                pinned: f.pinned,
                                anchor: FolderAnchor(before: f.anchorBefore.flatMap(UUID.init(uuidString:)),
                                                     after: f.anchorAfter.flatMap(UUID.init(uuidString:))),
                                dividers: divs)
        }

        preparedWorkspaces.append(PreparedWorkspace(
          id: id, title: r.title, icon: r.icon, iconURL: r.iconURL.flatMap(URL.init(string:)),
          isPrivate: r.isPrivate, profileID: r.profileId.flatMap(UUID.init(uuidString:)),
          theme: r.theme.flatMap { decodeJSON(CustomTheme.self, from: $0) },
          autoClosing: r.autoClosing, archivedAt: r.archivedAt, showBadge: r.showBadge,
          sortKey: r.sortKey, primaryTabRawID: r.primaryTabId, secondaryTabRawID: r.secondaryTabId,
          createdAt: r.createdAt, tabs: preparedTabs, hasParentLinks: hasParentLinks, folders: preparedFolders))
      }

      let state = Dictionary(rows.appState.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      let settings = Dictionary(rows.settings.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      func setting<T: Decodable>(_ key: String, as type: T.Type) -> T? {
        settings[key].flatMap { $0 }.flatMap { decodeJSON(type, from: $0) }
      }

      var savedKeys: [UUID: Double] = [:]
      savedKeys.reserveCapacity(rows.folders.count + rows.dividers.count)
      for f in rows.folders {
        if let id = UUID(uuidString: f.id), savedKeys[id] == nil { savedKeys[id] = f.sortKey }
      }
      for d in rows.dividers {
        if let id = UUID(uuidString: d.id), savedKeys[id] == nil { savedKeys[id] = d.sortKey }
      }

      var seenFavorites = pageIDs
      var preparedFavorites: [PreparedFavorite] = []
      if !rows.favorites.isEmpty {
        preparedFavorites.reserveCapacity(rows.favorites.count)
        for r in rows.favorites {
          guard let scope = FavoriteScope(storageKey: r.scope), let id = UUID(uuidString: r.id),
                seenFavorites.insert(id).inserted else { continue }
          let origin = r.originWorkspaceId.flatMap(UUID.init(uuidString:)).map {
            FavoriteOrigin(workspaceID: $0, previousTabID: r.originPreviousTabId.flatMap(UUID.init(uuidString:)),
                         parentTabID: r.originParentTabId.flatMap(UUID.init(uuidString:)),
                         previousSiblingID: r.originPreviousSiblingId.flatMap(UUID.init(uuidString:)))
          }
          preparedFavorites.append(PreparedFavorite(
            scope: scope, id: id, storedURL: BrowserTab.storedURL(r.url.flatMap(URL.init(string:))),
            title: r.title, overriddenTitle: r.overriddenTitle,
            overriddenTitleAddress: r.overriddenTitleAddress, overriddenTitleFromVisit: r.overriddenTitleFromVisit,
            faviconURL: r.faviconURL.flatMap(URL.init(string:)), lastAccessed: r.lastAccessed,
            createdAt: r.createdAt, pinned: r.pinned, pinnedURL: r.pinnedURL.flatMap(URL.init(string:)),
            dewAgentReport: r.dewAgentReport,
            sortKey: r.sortKey, origin: origin))
        }
      }

      let shelfItems = rows.bookmarks.compactMap(SessionStore.shelfItem(from:))
      let heldBookmarkIDs = Set(rows.bookmarkIDs).subtracting(shelfItems.map(\.id))

      self.workspaces = preparedWorkspaces
      self.sites = rows.sites
      self.profiles = rows.profiles.compactMap(SessionStore.profile(from:))
      self.deletedProfileIDs = Set(rows.deletedProfiles.compactMap { UUID(uuidString: $0.id) })
      self.defaultProfileID = setting(SettingKey.defaultProfileId, as: String.self).flatMap(UUID.init(uuidString:))
      self.currentWorkspaceID = state[AppStateKey.currentWorkspaceId].flatMap { $0 }.flatMap(UUID.init(uuidString:))
      self.legacyExternalLinksPrivateID = state[AppStateKey.legacyExternalLinksPrivateId].flatMap { $0 }.flatMap(UUID.init(uuidString:))
      self.linkPreviewMode = setting(SettingKey.linkPreviewMode, as: String.self).flatMap(LinkPreviewMode.init(rawValue:))
      self.tweaksOff = setting(SettingKey.tweaksOff, as: Bool.self) ?? false
      self.savedFolderKeys = savedKeys
      self.favorites = preparedFavorites
      self.linkRules = rows.linkRules.compactMap(SessionStore.linkRule(from:))
      self.tweaks = rows.tweaks.compactMap(SessionStore.tweak(from:))
      self.drawnSymbols = rows.drawnSymbols.compactMap(SessionStore.drawnSymbol(from:))
      self.agentThreads = rows.agentThreads.compactMap(SessionStore.agentThread(from:))
      self.agentThreadEvents = rows.agentThreadEvents.compactMap(SessionStore.agentThreadEvent(from:))
      self.retiredAgentThreads = setting(SettingKey.retiredAgentThreads, as: RetiredAgentThreadsSetting.self)
      self.shelfItems = shelfItems
      self.heldBookmarkIDs = heldBookmarkIDs
      self.appState = state
      self.skipped = rows.skipped
      self.linkRuleIDs = rows.linkRules.map(\.id)
      self.favoriteIDs = rows.favorites.map(\.id)
      self.profileIDs = rows.profiles.map(\.id)
      self.tweakIDs = rows.tweaks.map(\.id)
      self.drawnSymbolIDs = rows.drawnSymbols.map(\.id)
    }
  }

  /// The rows `loadLibrary(from:rows:)` makes the library from, pre-parsed into value types. A read of the database
  /// and pure value parsing, so any thread: at a launch it runs while the engine starts (the app's `LaunchPrefetch`).
  nonisolated public static func readLibraryRows(from database: AppDatabase) throws -> LibraryRows {
    LibraryRows(prepared: PreparedRows(rows: try database.writer.read(StoredRows.fetch)))
  }

  /// A page's saved report: shown when this build has Dew Agent (`restorePageReport`), else kept as it was saved
  /// (`TabLiveState.keptReportJSON`) and written back, never dropped. A build without it keeps the report while its page
  /// moves on, so a summary of another address goes here, as it would have on the move (`PageReport.isAbout`).
  static func restoreReport(_ json: String, on tab: BrowserTab) {
    guard let report = DewExtras.core?.restorePageReport(json) else { tab.liveState.keptReportJSON = json; return }
    if tab.url.map(report.isAbout) ?? true { tab.liveState.pageReport = report }
  }

  /// Rebuilds the graph from the database (session restore), from `rows` when they were read already (`readLibraryRows`,
  /// from the same database with nothing written to it since). Repairs tree invariants (depth ≤ 1, children contiguous
  /// after their parent, same area as the parent).
  public static func loadLibrary(from database: AppDatabase, rows early: LibraryRows? = nil) throws -> BrowserLibrary {
    let prepared = try early?.prepared ?? PreparedRows(rows: database.writer.read(StoredRows.fetch))
    let library = BrowserLibrary()

    var active: [Workspace] = []
    var archived: [Workspace] = []
    active.reserveCapacity(prepared.workspaces.count)
    // Every workspace's folders: a page's folder moved to another workspace by another Mac, before the page's own move
    // came, stays its folder (`FolderLayout.repair(_:elsewhere:)`).
    let folderIDs = Set(prepared.workspaces.lazy.flatMap { $0.folders.lazy.map(\.id) })
    library.changeLog.withoutRecording {
      for r in prepared.workspaces {
        let ws = Workspace(id: r.id, title: r.title, icon: r.icon, createdAt: r.createdAt)
        if let iconURL = r.iconURL { ws.iconURL = iconURL }
        if r.isPrivate { ws.isPrivate = true }
        if let profileID = r.profileID { ws.profileID = profileID }
        if let theme = r.theme { ws.theme = theme }
        // Only an incognito workspace closes when emptied.
        if r.autoClosing && r.isPrivate { ws.closesWhenEmpty = true }
        if let archivedAt = r.archivedAt { ws.archivedTimestamp = archivedAt }
        if r.showBadge { ws.showBadge = true }
        ws.sortKey = r.sortKey

        let needsByID = r.hasParentLinks || r.primaryTabRawID != nil || r.secondaryTabRawID != nil
        var byID: [String: BrowserTab] = [:]
        if needsByID { byID.reserveCapacity(r.tabs.count) }
        var parentByTabID: [UUID: String] = [:]
        var tabs: [BrowserTab] = []
        tabs.reserveCapacity(r.tabs.count)
        for tr in r.tabs {
          let tab = BrowserTab(restoring: tr.id, storedURL: tr.storedURL, title: tr.title, createdAt: tr.createdAt)
          if let overriddenTitle = tr.overriddenTitle { tab.overriddenTitle = overriddenTitle }
          if let overriddenTitleAddress = tr.overriddenTitleAddress { tab.overriddenTitleAddress = overriddenTitleAddress }
          if tr.overriddenTitleFromVisit {
            tab.overriddenTitleFromVisit = true
            tab.dropVisitNameIfLeft()  // a visit's name kept for a page the tab is no longer on (`v17-tab-title-from-visit`)
          }
          if let faviconURL = tr.faviconURL { tab.faviconURL = faviconURL }
          if tr.displayInSideView { tab.displayInSideView = true }
          if tr.pinned { tab.pinned = true }
          if let pinnedURL = tr.pinnedURL { tab.pinnedURL = pinnedURL }
          if tr.collapseChildren { tab.collapseChildren = true }
          if let attachedTo = tr.attachedTo { tab.attachedToID = attachedTo }
          if let profileID = tr.profileID { tab.profileID = profileID }
          if tr.keepLoaded { tab.keepLoaded = true }
          if let lastAccessed = tr.lastAccessed { tab.lastAccessed = lastAccessed }
          if let report = tr.dewAgentReport { Self.restoreReport(report, on: tab) }
          if let membership = tr.membership { tab.setMembership(membership) }
          tab.sortKey = tr.sortKey
          if needsByID { byID[tr.rawID] = tab }
          if let parentRawID = tr.parentRawID { parentByTabID[tr.id] = parentRawID }
          tabs.append(tab)
        }
        if r.hasParentLinks {
          TabTreeRepair.link(tabs, parentID: { parentByTabID[$0.id].flatMap { byID[$0] } })
        }
        ws.restoreTabs(tabs)
        if !r.folders.isEmpty {
          ws.restoreFolders(r.folders.map { f in
            let folder = PageFolder(id: f.id, name: f.name, icon: f.icon, isCollapsed: f.collapsed, isPinned: f.pinned)
            folder.sortKey = f.sortKey
            folder.anchor = f.anchor
            if !f.dividers.isEmpty {
              folder.restoreDividers(f.dividers.map { d in
                let divider = PageDivider(id: d.id, name: d.name, icon: d.icon, isCollapsed: d.collapsed, anchor: d.anchor)
                divider.sortKey = d.sortKey
                return divider
              })
            }
            return folder
          })
        }
        FolderLayout.repair(ws, elsewhere: folderIDs)
        ws.primaryTab = r.primaryTabRawID.flatMap { byID[$0] }
        ws.secondaryTab = r.secondaryTabRawID.flatMap { byID[$0] }
        // A page attached to a main page shows only beside it (`Workspace.secondaryTabs`): not beside another one.
        if let side = ws.secondaryTab, let main = ws.attachedMain(of: side), main !== ws.primaryTab { ws.secondaryTab = nil }
        if r.archivedAt != nil { archived.append(ws) } else { active.append(ws) }
      }
    }
    // Regular workspaces before Dew's own, which keep their fixed order (Junk drawer, then Agent hub: `specialRank`).
    active = active.filter { !$0.isSpecial } + active.filter(\.isSpecial).sorted { $0.specialRank < $1.specialRank }
    let current = active.first { $0.id == prepared.currentWorkspaceID } ?? active.first { !$0.isSpecial } ?? active.first

    var prefs: [PagePreference] = []
    prefs.reserveCapacity(prepared.sites.count)
    var defaultPref: PagePreference?
    for r in prepared.sites {
      let p = pagePreference(from: r)
      if p.isDefault { defaultPref = p } else { prefs.append(p) }
    }
    library.restoreProfiles(prepared.profiles, defaultID: prepared.defaultProfileID, deleted: prepared.deletedProfileIDs)
    // Adopts the profiles of workspaces whose profile isn't in the list (recorded: written with the next flush).
    library.restore(workspaces: active, archived: archived, current: current, pagePreferences: prefs)
    // Folders and dividers given new places on the way in (tied ones): recorded, so the order shown is the one saved.
    if !prepared.savedFolderKeys.isEmpty {
      for ws in active + archived where !ws.folders.isEmpty {
        for folder in ws.folders {
          if prepared.savedFolderKeys[folder.id] != folder.sortKey { folder.touch() }
          for divider in folder.dividers where prepared.savedFolderKeys[divider.id] != divider.sortKey { divider.touch() }
        }
      }
    }
    library.changeLog.withoutRecording {
      if let defaultPref { library.defaultPagePreference = defaultPref }
      if !prepared.favorites.isEmpty {
        let owners = Set(library.profiles.map(\.id))
        var sets: [FavoriteScope: [BrowserTab]] = [:]
        for a in prepared.favorites {
          if case .profile(let owner) = a.scope, !owners.contains(owner) { continue }
          // It opens at its home address (one saved before favorites had one: where it was): where its page had gone
          // isn't kept, nor that page's name and icon (`BrowserActions.sendFavoriteHome`).
          let home = a.pinnedURL ?? a.storedURL
          let away = home.flatMap { h in a.storedURL.map { !BrowserTab.sameAddress(h, $0) } } ?? false
          let tab = BrowserTab(restoring: a.id, storedURL: home, title: away ? nil : a.title, createdAt: a.createdAt)
          if let overriddenTitle = a.overriddenTitle { tab.overriddenTitle = overriddenTitle }
          if let overriddenTitleAddress = a.overriddenTitleAddress { tab.overriddenTitleAddress = overriddenTitleAddress }
          if a.overriddenTitleFromVisit {
            tab.overriddenTitleFromVisit = true
            tab.dropVisitNameIfLeft()
          }
          if let faviconURL = a.faviconURL, !away { tab.faviconURL = faviconURL }
          if let lastAccessed = a.lastAccessed { tab.lastAccessed = lastAccessed }
          if a.pinned { tab.pinned = true }
          if let home { tab.pinnedURL = home }
          if let report = a.dewAgentReport { Self.restoreReport(report, on: tab) }
          tab.sortKey = a.sortKey
          if let origin = a.origin { tab.favoriteOrigin = origin }
          sets[a.scope, default: []].append(tab)
        }
        library.restoreFavorites(sets)
      }
      library.restoreLinkRules(prepared.linkRules, previewMode: prepared.linkPreviewMode)
      library.restoreTweaks(prepared.tweaks, off: prepared.tweaksOff)
      library.restoreDrawnSymbols(prepared.drawnSymbols)
      library.restoreAgentThreads(prepared.agentThreads)
      let retired = prepared.retiredAgentThreads
      library.retiredAgentThreads = Dictionary((retired?.at ?? [:])
        .compactMap { id, at in UUID(uuidString: id).map { ($0, Date(timeIntervalSince1970: at)) } }, uniquingKeysWith: { a, _ in a })
      library.privatelyRetiredAgentThreads = Set((retired?.sourcePrivate ?? []).compactMap(UUID.init(uuidString:)))
        .intersection(library.retiredAgentThreads.keys)
      library.restoreAgentThreadEvents(prepared.agentThreadEvents)
    }
    // No run outlives its process: threads saved working or waiting are idle again (recorded, so their rows say so).
    library.settleInterruptedAgentThreads()
    // Outside `withoutRecording`: what it moves is logged, so the move is saved.
    library.restoreShelves(prepared.shelfItems, held: prepared.heldBookmarkIDs)
    // Sites' "Add to workspace" and profiles' sites from before rules become rules (recorded: written with the next flush).
    library.adoptLegacyLinkRules()
    library.legacyExternalLinksPrivateID = mergeLegacyExternalLinks(in: library) ?? prepared.legacyExternalLinksPrivateID
    return library
  }

  /// External links, saved by a build from before it went into Junk drawer (one inbox, since two were confusing): its
  /// pages go to the top of Junk drawer, in their order, the same pages (ids, subpages, Side pairs), locks let
  /// go as Junk drawer's do; a New Page with nothing on it and no subpage goes. Shown when the window was on External
  /// links: Junk drawer is shown then, with those pages in its panes; otherwise Junk drawer keeps its own. The old
  /// workspace's row goes in the same save, so a second load finds nothing to do. An incognito one (only a SigmaOS
  /// import could make one; its pages can't go to Junk drawer) becomes an ordinary incognito workspace under an id of
  /// its own, with its pages, panes and archive state: returns that id, which windows saved on External links reopen
  /// on. Recorded, so the moved pages sync with Junk drawer.
  @discardableResult
  static func mergeLegacyExternalLinks(in library: BrowserLibrary) -> UUID? {
    let all = (library.workspaces + library.archivedWorkspaces).filter(\.isExternalLinks)
    let rekeyed = all.first(where: \.isPrivate).map { rekeyLegacyExternalLinks($0, in: library) }
    let legacy = all.filter { !$0.isPrivate }
    guard !legacy.isEmpty else { return rekeyed }
    let quick = library.ensureQuick()
    for old in legacy {
      let wasCurrent = library.currentWorkspace === old
      let shown = (old.primaryTab, old.secondaryTab)
      old.primaryTab = nil
      old.secondaryTab = nil
      let moving = old.tabs.filter { !$0.isFreshNewPage }
      for tab in moving where tab.membership != nil && !quick.folders.contains(where: { $0.id == tab.membership?.folderID }) {
        tab.setMembership(nil)
      }
      quick.insertIntoTabs(moving, at: 0)
      if wasCurrent {
        // External links' panes, empty ones too: Junk drawer's own (a split tied to another page) doesn't show instead.
        let main = shown.0.flatMap { $0.workspace === quick ? $0 : nil }
        quick.primaryTab = main
        // A page attached to a main page shows only beside it (as at load).
        quick.secondaryTab = shown.1.flatMap { side in
          side.workspace === quick && (quick.attachedMain(of: side).map { $0 === main } ?? true) ? side : nil
        }
        library.currentWorkspace = quick
      }
      for tab in old.tabs { old.removeFromTabs(tab) }
      if library.workspaces.contains(old) { library.removeFromWorkspaces(old) } else { library.removeFromArchivedWorkspaces(old) }
    }
    FolderLayout.normalize(quick)
    return rekeyed
  }

  /// An incognito External links workspace as an ordinary incognito one with a new id: its name, icon, profile, settings,
  /// archive state, place, pages (same ids, in order) and panes; current if it was.
  private static func rekeyLegacyExternalLinks(_ old: Workspace, in library: BrowserLibrary) -> UUID {
    let ws = Workspace(id: UUID(), title: old.title, icon: old.icon)
    ws.iconURL = old.iconURL
    ws.profileID = old.profileID
    ws.theme = old.theme
    ws.closesWhenEmpty = old.closesWhenEmpty
    ws.showBadge = old.showBadge
    ws.createdAt = old.createdAt
    let shown = (old.primaryTab, old.secondaryTab)
    old.primaryTab = nil
    old.secondaryTab = nil
    let archived = old.archivedTimestamp
    if let index = library.workspaces.firstIndex(of: old) {
      library.insertIntoWorkspaces(ws, at: index)
    } else {
      library.addToArchivedWorkspaces(ws)
      ws.archivedTimestamp = archived
    }
    // Its folders and dividers first, the same ones (ids, anchors), so its pages keep their places in them.
    for folder in old.folders {
      old.removeFolder(folder)
      ws.insertFolder(folder)
    }
    ws.insertIntoTabs(old.tabs, at: 0)
    // After its pages are in: each of them is marked as this workspace's private page (`isPrivate`).
    ws.isPrivate = true
    ws.primaryTab = shown.0
    if let side = shown.1, ws.attachedMain(of: side).map({ $0 === shown.0 }) ?? true { ws.secondaryTab = side }
    if library.currentWorkspace === old { library.currentWorkspace = ws }
    if library.workspaces.contains(old) { library.removeFromWorkspaces(old) } else { library.removeFromArchivedWorkspaces(old) }
    // The app state rows go with the next save (`AppStateKey.legacyExternalLinksPrivateId` among them), current or not.
    library.changeLog.touchCurrentWorkspace()
    return ws.id
  }

  /// True when every raw row id in `rawIDs` is already canonical, unique, and present in `kept`, so `tidy` would perform
  /// zero SQLite deletes and zero updates.
  private static func tableIsAlreadyTidy(_ rawIDs: [String], keeping kept: Set<UUID>) -> Bool {
    guard rawIDs.count <= kept.count else { return false }
    var seen = Set<UUID>()
    seen.reserveCapacity(rawIDs.count)
    for id in rawIDs {
      guard let uuid = UUID(uuidString: id), uuid.uuidString == id,
            kept.contains(uuid), seen.insert(uuid).inserted else {
        return false
      }
    }
    return true
  }

  /// After loading (`loadLibrary` only reads): the rule, favorite and profile rows it left out (a repeated or empty rule,
  /// a favorite past the ceiling (`BrowserLibrary.favoriteCeiling`, thirty), of a profile that's gone or also a page, a deleted or repeated profile, an unreadable id) are
  /// deleted, since rows are written item by item and nothing else would ever delete them. A kept row whose id isn't
  /// written the way saving writes it (lowercase) gets that id, so saving it updates that row rather than adding one.
  /// When `rows` came from `readLibraryRows` right before `loadLibrary` and already prove every row in all four tables
  /// is canonical, unique, and kept (with zero skipped rows), skips opening a SQLite write transaction at launch.
  public static func deleteRowsLeftOut(by library: BrowserLibrary, in database: AppDatabase, rows early: LibraryRows? = nil) throws {
    let kept = (rules: Set(library.linkRules.map(\.id)), favorites: Set(library.allFavorites.map(\.id)), profiles: Set(library.profiles.map(\.id)),
                tweaks: Set(library.tweaks.map(\.id)), drawnSymbols: Set(library.drawnSymbols.map(\.id)))
    if let early, early.prepared.skipped == 0,
       tableIsAlreadyTidy(early.prepared.linkRuleIDs, keeping: kept.rules),
       tableIsAlreadyTidy(early.prepared.favoriteIDs, keeping: kept.favorites),
       tableIsAlreadyTidy(early.prepared.profileIDs, keeping: kept.profiles),
       tableIsAlreadyTidy(early.prepared.tweakIDs, keeping: kept.tweaks),
       tableIsAlreadyTidy(early.prepared.drawnSymbolIDs, keeping: kept.drawnSymbols) {
      return
    }
    try database.writer.write { db in
      func tidy(_ table: String, keeping ids: Set<UUID>) throws {
        var written = Set<UUID>()
        let rows = try String.fetchAll(db, sql: "SELECT id FROM \(table)")
        // Rows already written the way saving writes them first: they're the ones saving updates.
        let canonical = { (id: String) in UUID(uuidString: id)?.uuidString == id }
        for id in rows.filter(canonical) + rows.filter({ !canonical($0) }) {
          guard let uuid = UUID(uuidString: id), ids.contains(uuid), written.insert(uuid).inserted else {
            try db.execute(sql: "DELETE FROM \(table) WHERE id = ?", arguments: [id])
            continue
          }
          if uuid.uuidString != id { try db.execute(sql: "UPDATE \(table) SET id = ? WHERE id = ?", arguments: [uuid.uuidString, id]) }
        }
      }
      try tidy(LinkRuleRecord.databaseTableName, keeping: kept.rules)
      try tidy(FavoriteRecord.databaseTableName, keeping: kept.favorites)
      try tidy(ProfileRecord.databaseTableName, keeping: kept.profiles)
      try tidy(TweakRecord.databaseTableName, keeping: kept.tweaks)
      try tidy(DrawnSymbolRecord.databaseTableName, keeping: kept.drawnSymbols)
      // Shelves' rows are never deleted here: the ones that couldn't sit where they were were moved (and saved there),
      // and the ones this build can't read are held as they are (`restoreShelves`).
    }
  }

  /// A workspace's folders from their rows, each with its dividers in order (unreadable ids and repeated ones skipped).
  static func folders(_ records: [FolderRecord], dividers: [String: [DividerRecord]]) -> [PageFolder] {
    var seen = Set<UUID>()
    return records.compactMap { r in
      guard let id = UUID(uuidString: r.id), seen.insert(id).inserted else { return nil }
      let folder = PageFolder(id: id, name: r.name, icon: r.icon, isCollapsed: r.collapsed, isPinned: r.pinned)
      folder.sortKey = r.sortKey
      folder.anchor = FolderAnchor(before: r.anchorBefore.flatMap(UUID.init(uuidString:)), after: r.anchorAfter.flatMap(UUID.init(uuidString:)))
      folder.restoreDividers((dividers[r.id] ?? []).compactMap { d in
        guard let id = UUID(uuidString: d.id), seen.insert(id).inserted else { return nil }
        let divider = PageDivider(id: id, name: d.name, icon: d.icon, isCollapsed: d.collapsed,
                                  anchor: FolderAnchor(before: d.anchorBefore.flatMap(UUID.init(uuidString:)),
                                                       after: d.anchorAfter.flatMap(UUID.init(uuidString:))))
        divider.sortKey = d.sortKey
        return divider
      })
      return folder
    }
  }

  nonisolated static func profile(from r: ProfileRecord) -> BrowserProfile? {
    guard let id = UUID(uuidString: r.id) else { return nil }
    var profile = BrowserProfile(id: id, name: r.name, color: ProfileColor(rawValue: r.color) ?? .blue, createdAt: r.createdAt,
                                 sites: r.sites.map(decode) ?? [])
    profile.sortKey = r.sortKey
    return profile
  }

  nonisolated static func linkRule(from r: LinkRuleRecord) -> LinkRule? {
    guard let id = UUID(uuidString: r.id), let workspace = UUID(uuidString: r.workspaceId) else { return nil }
    return LinkRule(id: id, match: LinkRule.Match(rawValue: r.match) ?? .contains, text: r.text, workspaceID: workspace, sortKey: r.sortKey)
  }

  public func readAppState(_ key: String) -> String? {
    (try? database.writer.read { db in try AppStateRecord.fetchOne(db, key: key)?.value }) ?? nil
  }

  public func writeAppState(_ key: String, _ value: String?) {
    try? database.writer.write { db in try AppStateRecord(key: key, value: value).upsert(db) }
  }
}

/// Invariant repair for the tab tree: depth ≤ 1, children contiguous right after their
/// parent's family, same area (side/main) as the parent. Violations are detached to top level.
@MainActor
public enum TabTreeRepair {
  public static func link(_ tabs: [BrowserTab], parentID: (BrowserTab) -> BrowserTab?) {
    var currentRoot: BrowserTab?
    for tab in tabs {
      if var parent = parentID(tab) {
        // Flatten grandchildren.
        var guardCount = 0
        while let p = parentID(parent), guardCount < 4 { parent = p; guardCount += 1 }
        if parent === currentRoot, parent !== tab,
           parent.displayInSideView == tab.displayInSideView {
          tab.parent = parent
          continue
        }
      }
      tab.parent = nil
      currentRoot = tab
    }
  }
}
