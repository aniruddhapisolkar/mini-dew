import Foundation
import GRDB

/// The app's SQLite database (GRDB). WAL mode (DatabasePool), explicit migrations.
///
/// Since v5 (`DewStorageMigration`) every kind of item has its own table, one row per item: workspaces and their pages
/// (fractional `sortKey` ordering, one-level `parentId`), folders and their dividers, profiles (and the deleted ones'
/// ids), favorites, site settings by host, "always open in" rules and the library's settings. Plus this Mac's own state
/// (`appState`), history items/visits with an FTS5 index on (title, url), tags on history items, Shelves (`bookmark`) and
/// agents' threads (`agentThread`).
public struct AppDatabase: Sendable {
  public let writer: any DatabaseWriter

  public init(_ writer: any DatabaseWriter) throws {
    try self.init(writer, earlier: EarlierSchema())
  }

  /// `earlier`: the names an earlier build's database may have (tests pass stand-ins).
  init(_ writer: any DatabaseWriter, earlier: EarlierSchema) throws {
    self.writer = writer
    try Self.adoptEarlierMigrationIDs(writer, earlier.migrationIDs)
    try Self.makeMigrator(earlier).migrate(writer)
    // An older copy may have synced since migration. Capture what it left on screen before an offline edit can
    // change it. The ledger advances its stamp when sync starts, leaving already waiting rows alone.
    try writer.writeWithoutTransaction { db in
      guard let stamp = try LiveMetaRecord.fetchOne(db, key: LiveMetaRecord.learned)?.value,
            let index = Self.learnedRecordSets.firstIndex(of: Self.workspaceThemeRecordKeys) else { return }
      let cursor = Int(try LiveMetaRecord.fetchOne(db, key: LiveMetaRecord.cursor)?.value ?? "") ?? 0
      if let from = LiveSyncLedger.learnedSince(stamp, cursor: cursor), from <= index {
        try Self.applyLearnedRecords(db, keys: Self.workspaceThemeRecordKeys)
      }
    }
    try? writer.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA shrink_memory") }
  }

  /// What a database an earlier build made may hold under names from before Dew Agent's rename, known by their digests
  /// (`EarlierNames`).
  struct EarlierSchema: Sendable {
    /// Migrations it applied under their ids then: digest to id now.
    var migrationIDs = EarlierNames.migrationIDs
    /// Dew Agent's report column on pages and favorites (`dewAgentReport` now).
    var reportColumn = EarlierNames.agentReportColumn
    /// Dew Agent's run journals' table (`AgentTables.runJournal` now).
    var runJournalTable = EarlierNames.agentRunJournalTable
  }

  /// Before the migrator: a migration an earlier build applied under the id it had then (`EarlierNames.migrationIDs`)
  /// is applied under its id now too, so it doesn't run again. The row under its id then stays, for the builds that know
  /// only that one. Nothing to do on a database that has both, or neither.
  static func adoptEarlierMigrationIDs(_ writer: any DatabaseWriter, _ ids: [String: String] = EarlierNames.migrationIDs) throws {
    let missing = try writer.read { db -> [String] in
      guard try db.tableExists("grdb_migrations") else { return [] }
      let applied = try String.fetchSet(db, sql: "SELECT identifier FROM grdb_migrations")
      return applied.compactMap { EarlierNames.now($0, in: ids) }.filter { !applied.contains($0) }
    }
    guard !missing.isEmpty else { return }
    try writer.write { db in
      for id in missing { try db.execute(sql: "INSERT OR IGNORE INTO grdb_migrations (identifier) VALUES (?)", arguments: [id]) }
    }
  }

  /// `v32-dew-agent-names`: the report column and the run journals' table under an earlier name take their names now.
  static func renameEarlierAgentNames(_ db: Database, _ earlier: EarlierSchema) throws {
    for table in ["tab", "applet"] {
      let names = try db.columns(in: table).map(\.name)
      guard !names.contains("dewAgentReport"), let old = names.first(where: { EarlierNames.matches($0, earlier.reportColumn) }) else { continue }
      try db.execute(sql: "ALTER TABLE \(table) RENAME COLUMN \(old) TO dewAgentReport")
    }
    guard try !db.tableExists(AgentTables.runJournal) else { return }
    let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
    if let old = tables.first(where: { EarlierNames.matches($0, earlier.runJournalTable) }) {
      try db.execute(sql: "ALTER TABLE \(old) RENAME TO \(AgentTables.runJournal)")
    }
  }

  /// The column of `table` that is Dew Agent's report: `dewAgentReport`, or the one an earlier build named
  /// (`EarlierSchema.reportColumn`); nil when the table has neither.
  static func reportColumn(in table: String, _ db: Database, earlier: String) throws -> String? {
    let names = try db.columns(in: table).map(\.name)
    return names.first { $0 == "dewAgentReport" } ?? names.first { EarlierNames.matches($0, earlier) }
  }

  /// Opens (creating if needed) the on-disk database in WAL mode.
  public static func open(at url: URL) throws -> AppDatabase {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var config = Configuration()
    config.label = "Dew"
    config.maximumReaderCount = 2
    config.prepareDatabase { db in
      try db.execute(sql: "PRAGMA synchronous = NORMAL")
      // 512 KiB page cache per connection keeps WAL readers lean in RAM.
      try db.execute(sql: "PRAGMA cache_size = -512")
      // Deleted rows (history cleared, pages closed, incognito workspaces and pages closed) are overwritten, not just
      // unlinked: their text can't be read back from free pages of the file.
      try db.execute(sql: "PRAGMA secure_delete = ON")
    }
    let pool = try DatabasePool(path: url.path, configuration: config)
    return try AppDatabase(pool)
  }

  /// Closes the database (another account's data opens in this process): any later read or write of this one fails
  /// instead of reaching the file.
  public func close() {
    do {
      if let pool = writer as? DatabasePool { try pool.close() } else if let queue = writer as? DatabaseQueue { try queue.close() }
    } catch {
      NSLog("Dew: database not closed: %@", String(describing: error))
    }
  }

  /// In-memory database for tests and previews.
  public static func inMemory() throws -> AppDatabase {
    try AppDatabase(DatabaseQueue(configuration: Configuration()))
  }

  /// Older Dews open this database after a newer one migrated it (GRDB skips migrations it doesn't know), so every
  /// migration follows `DataFormat`'s rule: add, never rename or drop in place (keep the stored name and map it in
  /// `CodingKeys`; add the new column first, drop the old one later). Each one is listed in `DataFormat`, as safe for
  /// older builds or as a breaking change that raises the data format (`DataFormatTests` checks).
  ///
  /// A migration that adds columns or changes values, and rebuilds no table, is registered with
  /// `foreignKeyChecks: .immediate`: the default (`.deferred`) checks every foreign key in the database
  /// (`PRAGMA foreign_key_check`) when it ends: a pass over all of history, before the first window of the launch after
  /// an update. Each migration still runs in a transaction of its own, and FOREIGN KEY constraints stay on during it.
  static var migrator: DatabaseMigrator { makeMigrator() }

  /// The migrator, for a database whose earlier names are `earlier`'s.
  static func makeMigrator(_ earlier: EarlierSchema = EarlierSchema()) -> DatabaseMigrator {
    var m = DatabaseMigrator()
    m.registerMigration("v1") { db in
      try db.create(table: "workspace") { t in
        t.primaryKey("id", .text)
        t.column("sortKey", .double).notNull().defaults(to: 0)
        t.column("title", .text)
        t.column("icon", .text)
        t.column("iconURL", .text)
        t.column("isPrivate", .boolean).notNull().defaults(to: false)
        t.column("separateCookies", .boolean).notNull().defaults(to: false)
        t.column("autoClosing", .boolean).notNull().defaults(to: false)
        t.column("archivedAt", .datetime)
        t.column("showBadge", .boolean).notNull().defaults(to: false)
        t.column("pinnedExtensionIds", .text)
        t.column("activeExtensionIds", .text)
        t.column("primaryTabId", .text)
        t.column("secondaryTabId", .text)
        t.column("createdAt", .datetime).notNull()
      }
      try db.create(table: "tab") { t in
        t.primaryKey("id", .text)
        t.column("workspaceId", .text).notNull().indexed().references("workspace", onDelete: .cascade)
        t.column("sortKey", .double).notNull()
        t.column("parentId", .text)
        t.column("url", .text)
        t.column("title", .text)
        t.column("overriddenTitle", .text)
        t.column("faviconURL", .text)
        t.column("displayInSideView", .boolean).notNull().defaults(to: false)
        t.column("isShared", .boolean).notNull().defaults(to: false)
        t.column("locked", .boolean).notNull().defaults(to: false)
        t.column("lockedURL", .text)
        t.column("collapseChildren", .boolean).notNull().defaults(to: false)
        t.column("snoozeDate", .datetime)
        t.column("senderId", .text)
        t.column("receiveTime", .datetime)
        t.column("lastAccessed", .datetime)
        t.column("createdAt", .datetime).notNull()
      }
      try db.create(index: "tab_on_workspace_sortKey", on: "tab", columns: ["workspaceId", "sortKey"])
      try db.create(table: "appState") { t in
        t.primaryKey("key", .text)
        t.column("value", .text)
      }
      try db.create(table: "pagePreference") { t in
        t.primaryKey("id", .text)
        t.column("host", .text).unique()
        t.column("camera", .integer)
        t.column("microphone", .integer)
        t.column("location", .integer)
        t.column("notifications", .integer)
        t.column("autoPlay", .integer)
        t.column("adBlock", .integer)
        t.column("popOuts", .integer)
        t.column("zoomFactor", .double)
        t.column("userAgent", .text)
        t.column("openIn", .text)
      }
      try db.create(table: "historyItem") { t in
        t.autoIncrementedPrimaryKey("id")
        t.column("url", .text).notNull().unique()
        t.column("title", .text)
        t.column("overriddenTitle", .text)
        t.column("faviconURL", .text)
        t.column("visitCountScore", .double).notNull().defaults(to: 0)
        t.column("visitCount", .integer).notNull().defaults(to: 0)
        t.column("lastVisitAt", .datetime)
      }
      try db.create(index: "historyItem_on_lastVisitAt", on: "historyItem", columns: ["lastVisitAt"])
      try db.create(table: "historyVisit") { t in
        t.autoIncrementedPrimaryKey("id")
        t.column("itemId", .integer).notNull().indexed().references("historyItem", onDelete: .cascade)
        t.column("visitedAt", .datetime).notNull().indexed()
        t.column("title", .text)
        t.column("score", .double).notNull().defaults(to: 100)
        t.column("workspaceId", .text)
        t.column("tabId", .text)
      }
      try db.create(virtualTable: "historyItemFTS", using: FTS5()) { t in
        t.synchronize(withTable: "historyItem")
        t.tokenizer = .unicode61()
        t.column("title")
        t.column("url")
        t.column("overriddenTitle")
      }
      try db.create(table: "tag") { t in
        t.primaryKey("id", .text)
        t.column("name", .text).notNull()
        t.column("color", .text).notNull()
        t.column("sortKey", .double).notNull().defaults(to: 0)
      }
      try db.create(table: "historyItemTag") { t in
        t.column("itemId", .integer).notNull().references("historyItem", onDelete: .cascade)
        t.column("tagId", .text).notNull().references("tag", onDelete: .cascade)
        t.primaryKey(["itemId", "tagId"])
      }
    }
    // Dew Agent's reports on pages. Its id and column had Dew Agent's earlier name until `v32-dew-agent-names`: a
    // database an earlier build made has it applied under its id then (`adoptEarlierMigrationIDs`), and its column under
    // that name until v32 renames it; a new one gets the names now from here.
    m.registerMigration("v2-dew-agent-reports") { db in
      try db.alter(table: "tab") { t in t.add(column: "dewAgentReport", .text) }
    }
    // Profiles (`BrowserProfile`): the workspace's, nil for Personal.
    m.registerMigration("v3-profiles") { db in
      try db.alter(table: "workspace") { t in t.add(column: "profileId", .text) }
    }
    // Folders (`PageFolder`): a workspace's as JSON (rows since v5), and the folder and divider each page is in.
    m.registerMigration("v4-page-folders") { db in
      try db.alter(table: "workspace") { t in t.add(column: "folders", .text) }
      try db.alter(table: "tab") { t in
        t.add(column: "folderId", .text)
        t.add(column: "dividerId", .text)
      }
    }
    m.registerMigration("v5-dew-storage", migrate: DewStorageMigration.migrate)
    // Live sync's state (`LiveSyncLedger`), saved with each change batch; history visits it has sent or received.
    m.registerMigration("v6-live-sync") { db in
      try db.create(table: "liveMeta") { t in
        t.primaryKey("key", .text)
        t.column("value", .text)
      }
      try db.create(table: "liveRecord") { t in
        t.primaryKey("key", .text)
        t.column("base", .text)
        t.column("pending", .text)
        t.column("held", .text)
        t.column("unapplied", .boolean).notNull().defaults(to: false)
        t.column("shown", .text)
      }
      try db.alter(table: "historyVisit") { t in t.add(column: "synced", .boolean).notNull().defaults(to: false) }
      try db.create(index: "historyVisit_on_synced", on: "historyVisit", columns: ["synced", "visitedAt"])
    }
    // Tweaks (`Tweak`).
    m.registerMigration("v8-tweaks") { db in
      try db.create(table: "tweak") { t in
        t.primaryKey("id", .text)
        t.column("sortKey", .double).notNull()
        t.column("recipe", .text).notNull()
        t.column("isOn", .boolean).notNull().defaults(to: true)
        t.column("version", .integer).notNull().defaults(to: 1)
        t.column("versions", .text).notNull().defaults(to: "[]")
        t.column("source", .text).notNull().defaults(to: "{}")
        t.column("createdAt", .double).notNull()
        t.column("updatedAt", .double).notNull()
      }
      try applyLearnedRecords(db, keys: tweakRecordKeys)
    }
    // The keyboard and search settings sync (`LiveCommandSettings.swift`): rows an earlier build took in are the
    // account's, applied with the next sync (the first Mac to update keeps its keyboard).
    m.registerMigration("v9-command-settings") { db in
      try applyLearnedRecords(db, keys: commandRecordKeys)
    }
    // The tips seen (`Tips`): synced since this build; an earlier one took the record in and left it.
    m.registerMigration("v9-tips") { db in
      try applyLearnedRecords(db, keys: tipsRecordKeys)
    }
    // The Pinned section (`PinnedSection`): a folder above the workspace's hairline (`PageFolder.isPinned`). Existing
    // folders start under it; loading puts the ones holding pinned pages right (`PinnedSection.repair`).
    m.registerMigration("v10-locked-section", foreignKeyChecks: .immediate) { db in
      try db.alter(table: "folder") { t in t.add(column: "locked", .boolean).notNull().defaults(to: false) }
      // A folder pinned on another Mac while this one ran an earlier build: its record's `pinned` was taken in and
      // left. The folder takes it here, so it isn't sent back as unpinned with the folder's next change. Only that
      // field (not the records applied again, `applyLearnedRecords`): what the first launch puts right in the folders
      // (`PinnedSection.repair`) stays this Mac's change, and goes to the others.
      for row in try Row.fetchAll(db, sql: pinnedSectionRecordsSQL) {
        let key: String = row["key"]
        guard let base: String = row["base"], let json = try? JSONSerialization.jsonObject(with: Data(base.utf8)) as? [String: Any],
              json["deletedAt"] == nil || json["deletedAt"] is NSNull,
              let fields = json["fields"] as? [String: Any], fields["locked"] as? Bool == true else { continue }
        try db.execute(sql: "UPDATE folder SET locked = 1 WHERE id = ?", arguments: [String(key.dropFirst("folder/".count))])
      }
    }
    // Dew Agent's reports (version 2): the ones saved before, by the earlier agents, are
    // cleared, quietly. Their pages stay.
    // Its id, as v2's, had Dew Agent's earlier name (`adoptEarlierMigrationIDs`), and its column is under either name:
    // one made before `v32-dew-agent-names` has the earlier one.
    m.registerMigration("v11-dew-agent-reports-v1c", foreignKeyChecks: .immediate) { db in
      for table in ["tab", "applet"] {
        guard let column = try reportColumn(in: table, db, earlier: earlier.reportColumn) else { continue }
        try db.execute(sql: "UPDATE \(table) SET \(column) = NULL WHERE \(column) IS NOT NULL")
      }
    }
    // Shelves (`ShelfItem`): bookmarks and their folders, one tree (synced since `v16-bookmark-sync`).
    m.registerMigration("v12-shelves", foreignKeyChecks: .immediate) { db in
      // (`ifNotExists`: a dev copy that ran this branch before it was renumbered has the table already.)
      try db.create(table: "bookmark", options: [.ifNotExists]) { t in
        t.primaryKey("id", .text)
        t.column("parentId", .text)
        t.column("sortKey", .double).notNull().defaults(to: 0)
        t.column("kind", .text).notNull()
        t.column("title", .text).notNull().defaults(to: "")
        t.column("url", .text)
        t.column("icon", .text)
        t.column("addedAt", .datetime).notNull()
        t.column("source", .text)
      }
      try db.create(index: "bookmark_on_parentId_sortKey", on: "bookmark", columns: ["parentId", "sortKey"], options: [.ifNotExists])
    }
    // An imported bookmark's or folder's id in its browser (`ShelfItem.sourceID`): re-imports match on it first.
    m.registerMigration("v13-bookmark-source-id", foreignKeyChecks: .immediate) { db in
      try db.alter(table: "bookmark") { t in t.add(column: "sourceId", .text) }
    }
    // A page's title is one the person gave it (`ShelfItem.keepsTitle`, tags moved to Shelves): a visit puts it back.
    m.registerMigration("v14-bookmark-keeps-title", foreignKeyChecks: .immediate) { db in
      try db.alter(table: "bookmark") { t in t.add(column: "keepsTitle", .boolean).notNull().defaults(to: false) }
    }
    // The page a tab's given name belongs to (`BrowserTab.overriddenTitleAddress`): Save page keeps the name for it only.
    m.registerMigration("v15-tab-title-address", foreignKeyChecks: .immediate) { db in
      try db.alter(table: "tab") { t in t.add(column: "overriddenTitleAddress", .text) }
    }
    // Shelves sync (`LiveSyncRecords.bookmark`): rows an earlier build took in from a Mac
    // that synced them are applied with the next sync, not taken for rows deleted here (and deleted everywhere).
    m.registerMigration("v16-bookmark-sync", foreignKeyChecks: .immediate) { db in
      try applyLearnedRecords(db, keys: bookmarkRecordKeys)
    }
    // Where a page's or favorite's given name came from (`BrowserTab.overriddenTitleFromVisit`): a visit's shows only on its
    // page. Favorites keep the page their name was given for too. Names visits left for a recorded page are marked as such.
    m.registerMigration("v17-tab-title-from-visit", foreignKeyChecks: .immediate) { db in
      try db.alter(table: "tab") { t in t.add(column: "overriddenTitleFromVisit", .boolean).notNull().defaults(to: false) }
      try db.alter(table: "applet") { t in
        t.add(column: "overriddenTitleAddress", .text)
        t.add(column: "overriddenTitleFromVisit", .boolean).notNull().defaults(to: false)
      }
      try markVisitNames(db)
    }
    // A site's engine the person chose ("Open in WebKit" / "Open in Chromium", `PagePreference.engine`): this Mac's only,
    // never synced.
    m.registerMigration("v18-site-engine", foreignKeyChecks: .immediate) { db in
      try db.alter(table: "site") { t in t.add(column: "engine", .text) }
    }
    // Agents' threads (`AgentThread`, the Agents workspace).
    m.registerMigration("v18-agent-threads", foreignKeyChecks: .immediate) { db in
      try db.create(table: "agentThread", options: [.ifNotExists]) { t in
        t.primaryKey("id", .text)
        t.column("agentKind", .text).notNull()
        t.column("agentName", .text).notNull()
        t.column("title", .text)
        t.column("sourceWorkspaceId", .text)
        t.column("sourceProfileId", .text)
        t.column("surface", .text).notNull()
        t.column("tabId", .text)
        t.column("folderId", .text)
        t.column("sessionId", .text)
        t.column("externalConversationId", .text)
        t.column("executionMacId", .text)
        t.column("createdAt", .datetime).notNull()
        t.column("lastMessageAt", .datetime)
        t.column("lastActivityAt", .datetime)
        t.column("readAt", .datetime)
        t.column("archivedAt", .datetime)
        t.column("state", .text).notNull().defaults(to: "idle")
        t.column("runId", .text)
        t.column("pendingRequest", .text)
        t.column("transcript", .text)
      }
    }
    // Whose a thread's name is (`AgentThread.titleSource`): a name the person gave it is never replaced by Dew Agent's after a
    // relaunch.
    m.registerMigration("v19-agent-thread-title-source", foreignKeyChecks: .immediate) { db in
      // A database that ran this branch's earlier numbering (v16) already has it.
      guard try !db.columns(in: "agentThread").contains(where: { $0.name == "titleSource" }) else { return }
      try db.alter(table: "agentThread") { t in t.add(column: "titleSource", .text) }
    }
    // When the person last used a thread (`AgentThread.usedAt`): the 7-day sweep counts it, so a thread brought back
    // from Archived isn't archived again after a relaunch.
    m.registerMigration("v20-agent-thread-used-at", foreignKeyChecks: .immediate) { db in
      guard try !db.columns(in: "agentThread").contains(where: { $0.name == "usedAt" }) else { return }
      try db.alter(table: "agentThread") { t in t.add(column: "usedAt", .datetime) }
    }
    // Snooze is retired: every snoozed page wakes, quietly, where a wake put it. A snoozed page kept its
    // place in the workspace's order (a snoozed subpage was moved out after its family first), so it's back in Main or
    // Side by its side, its snoozed subpages under it; one an earlier build left between another page's subpages goes
    // right after that family instead, never splitting it (`moveSnoozedPagesOutOfFamilies`). As a wake did: a page leaves
    // a folder whose lock changed while it slept, so it doesn't sit on the other side of the Pinned section's hairline.
    // Unlike a wake, that holds with Classic sidebar on too, on purpose: a migration can't read the preference.
    // The `snoozeDate` column stayed, NULL, for the builds before it; `v36-snooze-column-gone` drops it.
    m.registerMigration("v21-snooze-retired", foreignKeyChecks: .immediate) { db in
      try moveSnoozedPagesOutOfFamilies(db)
      try db.execute(sql: wakeSnoozedPagesSQL)
    }
    // The account's extensions and defaults sync (`LiveExtensions.swift`): rows an earlier build took in are the
    // account's, applied with the next sync (an extension uninstalled on another Mac goes here too), rather than taken
    // for ones uninstalled here.
    m.registerMigration("v22-extension-sync", foreignKeyChecks: .immediate) { db in
      try applyLearnedRecords(db, keys: extensionRecordKeys)
    }
    // What happens in outside agents' threads (`AgentThreadEvent`: `dew say`, asks and answers, replies and their
    // delivery). An event goes with its thread.
    m.registerMigration("v23-agent-thread-events", foreignKeyChecks: .immediate) { db in
      try db.create(table: "agentThreadEvent", options: [.ifNotExists]) { t in
        t.primaryKey("id", .text)
        t.column("threadId", .text).notNull().indexed().references("agentThread", onDelete: .cascade)
        t.column("kind", .text).notNull()
        t.column("author", .text).notNull()
        t.column("text", .text).notNull()
        t.column("requestId", .text)
        t.column("createdAt", .datetime).notNull()
        t.column("claimedAt", .datetime)
        t.column("delivery", .text)
        t.column("deliveryNote", .text)
        t.column("fromMac", .text)
      }
    }
    // Agents' threads on every Mac of the account: the name of the Mac a thread runs
    // on, whether its source was private (nil: not known, a thread kept before this: it stays here until its source is
    // checked), another Mac's thread shown here; and another Mac's reply this Mac took to deliver.
    m.registerMigration("v24-agent-thread-sync", foreignKeyChecks: .immediate) { db in
      let threadColumns = Set(try db.columns(in: "agentThread").map(\.name))
      try db.alter(table: "agentThread") { t in
        if !threadColumns.contains("executionMacName") { t.add(column: "executionMacName", .text) }
        if !threadColumns.contains("sourceIsPrivate") { t.add(column: "sourceIsPrivate", .boolean) }
        if !threadColumns.contains("remote") { t.add(column: "remote", .boolean) }
      }
      guard try !db.columns(in: "agentThreadEvent").contains(where: { $0.name == "dispatchedAt" }) else { return }
      try db.alter(table: "agentThreadEvent") { t in t.add(column: "dispatchedAt", .datetime) }
    }
    // Dew Agent's run journals: a run's steps as it goes, for a crash or force quit to come back from.
    // This Mac's only, never synced. Its id, as v2's, had Dew Agent's earlier name (`adoptEarlierMigrationIDs`).
    m.registerMigration("v25-dew-agent-run-journal", foreignKeyChecks: .immediate) { db in
      try AgentTables.createRunJournal(db)
    }
    // A side page attached to a main page (`BrowserTab.attachedToID`): opening that main page brings it beside.
    m.registerMigration("v26-attached-side-page", foreignKeyChecks: .immediate) { db in
      try db.alter(table: "tab") { t in t.add(column: "attachedTo", .text) }
    }
    // A Dew Agent job's worker is a thread in Agents: the thread that leads its job.
    m.registerMigration("v27-agent-thread-lead", foreignKeyChecks: .immediate) { db in
      guard try !db.columns(in: "agentThread").contains(where: { $0.name == "leadId" }) else { return }
      try db.alter(table: "agentThread") { t in t.add(column: "leadId", .text) }
    }
    // Drawn symbols (`DrawnSymbol`): rows an earlier build took in are the
    // account's, applied with the next sync.
    m.registerMigration("v28-drawn-symbols", foreignKeyChecks: .immediate) { db in
      try db.create(table: "drawnSymbol") { t in
        t.primaryKey("id", .text)
        t.column("name", .text).notNull()
        t.column("svg", .text).notNull()
        t.column("format", .integer).notNull().defaults(to: 1)
        t.column("by", .text).notNull().defaults(to: "dewAgent")
        t.column("createdAt", .double).notNull()
      }
      try applyLearnedRecords(db, keys: drawnSymbolRecordKeys)
    }
    // The pictures and files the person sent with a reply to an outside agent (`AgentThreadEvent.attachments`), as JSON.
    // This Mac's only, never synced.
    m.registerMigration("v29-agent-thread-attachments", foreignKeyChecks: .immediate) { db in
      guard try !db.columns(in: "agentThreadEvent").contains(where: { $0.name == "attachments" }) else { return }
      try db.alter(table: "agentThreadEvent") { t in t.add(column: "attachments", .text) }
    }
    // Remap records' `saved` copy (`LiveSyncRecords.remapRecord`): an earlier build took it in and left it, so a Mac that
    // updates after another sent it reads those keys as saved too, and one whose own mark never went up sends it.
    m.registerMigration("v30-remap-saved", foreignKeyChecks: .immediate) { db in
      try applyLearnedRecords(db, keys: remapRecordKeys)
    }
    // Site Search keywords and built-ins turned off sync (`LiveCommandSettings.swift`): rows an earlier build took in are
    // the account's, applied with the next sync (one removed on another Mac goes here too), rather than taken for ones
    // removed here.
    m.registerMigration("v31-site-search-sync", foreignKeyChecks: .immediate) { db in
      try applyLearnedRecords(db, keys: siteSearchRecordKeys)
    }
    // Dew Agent's report column on pages and favorites, and its run journals' table, under their names now: a database
    // made by an earlier build has them under earlier names, known by their digests (`EarlierSchema`); one made since has
    // the names now, and nothing happens.
    m.registerMigration("v32-dew-agent-names", foreignKeyChecks: .immediate) { db in
      try renameEarlierAgentNames(db, earlier)
    }
    // Agents that carry on after a restart: each cut run's record, and the steps written before
    // they ran. This Mac's only, never synced.
    m.registerMigration("v33-dew-agent-continuation", foreignKeyChecks: .immediate) { db in
      try AgentTables.createContinuations(db)
    }
    // A page's own profile (`BrowserTab.profileID`, Settings › Advanced › Experimental "Per-page profiles"). A page record
    // an earlier build took in with a profile is applied again with the next sync: that build kept the server's copy
    // and left its page without one, which would otherwise go up as the profile cleared.
    m.registerMigration("v34-page-profile", foreignKeyChecks: .immediate) { db in
      if try !db.columns(in: "tab").contains(where: { $0.name == "profileId" }) {
        try db.alter(table: "tab") { t in t.add(column: "profileId", .text) }
      }
      try applyLearnedRecords(db, keys: pageProfileRecordKeys)
    }
    // Favorites and pinned pages under their own names: the favorites' table was `applet`, a pin's columns `locked`
    // and `lockedURL` (`EarlierNames.favoriteTable`, `.pinColumns`). Renamed in place, rows and indexes as they are.
    m.registerMigration("v35-favorite-and-pinned-names", foreignKeyChecks: .immediate) { db in
      try db.rename(table: EarlierNames.favoriteTable, to: FavoriteRecord.databaseTableName)
      for (table, columns) in [("tab", ["locked", "lockedURL"]), ("folder", ["locked"]), (FavoriteRecord.databaseTableName, ["locked", "lockedURL"])] {
        try db.alter(table: table) { t in
          for old in columns { t.rename(column: old, to: EarlierNames.pinColumns[old]!) }
        }
      }
    }
    // Snooze's column, NULL since `v21-snooze-retired`: only builds from before `v35-favorite-and-pinned-names` wrote it,
    // and none of them opens this data any more.
    m.registerMigration("v36-snooze-column-gone", foreignKeyChecks: .immediate) { db in
      if try db.columns(in: "tab").contains(where: { $0.name == "snoozeDate" }) {
        try db.alter(table: "tab") { t in t.drop(column: "snoozeDate") }
      }
    }
    // Dew Agent's id as its threads' kind and title source and its drawn symbols' maker, under its value now (sync
    // format 2): rows saved before have its earlier id, known only by its digest (`EarlierNames.agentID`). An older
    // build would read these threads as an outside agent's: data format 2 keeps a build with the data-format guard
    // off this data; a build from before the guard (the oldest supported one included) still opens it and misreads them.
    m.registerMigration("v37-dew-agent-values", foreignKeyChecks: .immediate) { db in
      let now = [("agentThread", "agentKind", AgentThread.Kind.dewAgent.rawValue),
                 ("agentThread", "titleSource", AgentThread.TitleSource.dewAgent.rawValue), ("drawnSymbol", "by", DrawnSymbol.agentMaker)]
      for (table, column, value) in now {
        let stored = try String.fetchAll(db, sql: "SELECT DISTINCT \"\(column)\" FROM \(table) WHERE \"\(column)\" IS NOT NULL")
        for earlier in stored where EarlierNames.matches(earlier, EarlierNames.agentID) {
          try db.execute(sql: "UPDATE \(table) SET \"\(column)\" = ? WHERE \"\(column)\" = ?", arguments: [value, earlier])
        }
      }
    }
    // "Keep loaded" (`BrowserTab.keepLoaded`): this Mac's only, never synced. Every page comes in not kept.
    m.registerMigration("v38-keep-page-loaded", foreignKeyChecks: .immediate) { db in
      guard try !db.columns(in: "tab").contains(where: { $0.name == "keepLoaded" }) else { return }
      try db.alter(table: "tab") { t in t.add(column: "keepLoaded", .boolean).notNull().defaults(to: false) }
    }
    // A workspace's own colors (`Workspace.theme`, JSON). Every workspace comes in on the app's theme.
    m.registerMigration("v39-workspace-theme", foreignKeyChecks: .immediate) { db in
      if try !db.columns(in: "workspace").contains(where: { $0.name == "theme" }) {
        try db.alter(table: "workspace") { t in t.add(column: "theme", .text) }
      }
      try applyLearnedRecords(db, keys: workspaceThemeRecordKeys)
    }
    return m
  }

  /// `v21-snooze-retired`, first: a snoozed page of its own between another page and that page's last subpage goes,
  /// with its own subpages, right after that family. A database can hold one there: snoozing a subpage once only
  /// cleared its parent and left it where it stood. Woken there it would cut the family at load, the subpages after it
  /// pages of their own. "Of its
  /// own" as load reads it (`TabTreeRepair.link`): every page but one right under its parent, the last page of its own
  /// above it. Several in one family keep their order (the last one moves first). Only snoozed pages move; the fewest
  /// rows take new sort keys (`SortKey.rekeyed`), else the workspace's are spaced again.
  static func moveSnoozedPagesOutOfFamilies(_ db: Database) throws {
    struct Page { let id: String; var key: Double; let parent: String?; let side: Bool; let snoozed: Bool }
    let sql = """
      SELECT id, workspaceId, sortKey, parentId, displayInSideView, snoozeDate IS NOT NULL AS snoozed FROM tab
        WHERE workspaceId IN (SELECT workspaceId FROM tab WHERE snoozeDate IS NOT NULL) ORDER BY workspaceId, sortKey
      """
    var workspaces: [(String, [Page])] = []
    for row in try Row.fetchAll(db, sql: sql) {
      let page = Page(id: row["id"], key: row["sortKey"], parent: row["parentId"], side: row["displayInSideView"], snoozed: row["snoozed"])
      let workspace: String = row["workspaceId"]
      if workspaces.last?.0 == workspace { workspaces[workspaces.count - 1].1.append(page) } else { workspaces.append((workspace, [page])) }
    }
    for (_, original) in workspaces {
      var pages = original
      var moved = false
      for _ in 0...pages.count {
        let side = Dictionary(pages.map { ($0.id, $0.side) }, uniquingKeysWith: { a, _ in a })
        var lastSubpage: [String: Int] = [:]
        for (i, page) in pages.enumerated() where page.parent.flatMap({ side[$0] }) == page.side { lastSubpage[page.parent!] = i }
        // Each page's own place as load reads it, and the furthest a family started above it reaches.
        var current: Page?
        var reach = -1
        var inside: (index: Int, end: Int)?
        for (i, page) in pages.enumerated() {
          if let parent = page.parent, parent == current?.id, page.side == current?.side { continue }
          if page.snoozed, reach > i { inside = (i, reach) }
          current = page
          reach = max(reach, lastSubpage[page.id] ?? -1)
        }
        guard let (i, end) = inside else { break }
        let id = pages[i].id, after = pages[end].id
        let block = pages.filter { $0.id == id || $0.parent == id }
        pages.removeAll { $0.id == id || $0.parent == id }
        pages.insert(contentsOf: block, at: (pages.firstIndex { $0.id == after } ?? pages.count - 1) + 1)
        moved = true
      }
      guard moved else { continue }
      if let rekeyed = SortKey.rekeyed(pages.map(\.key)) {
        for (i, key) in rekeyed { pages[i].key = key }
      } else {
        for (i, key) in SortKey.spaced(count: pages.count).enumerated() { pages[i].key = key }
      }
      let before = Dictionary(original.map { ($0.id, $0.key) }, uniquingKeysWith: { a, _ in a })
      for page in pages where before[page.id] != page.key {
        try db.execute(sql: "UPDATE tab SET sortKey = ? WHERE id = ?", arguments: [page.key, page.id])
      }
    }
  }

  /// `v21-snooze-retired`, then.
  static let wakeSnoozedPagesSQL = """
    UPDATE tab SET folderId = NULL, dividerId = NULL
      WHERE snoozeDate IS NOT NULL AND parentId IS NULL AND folderId IS NOT NULL
        AND EXISTS (SELECT 1 FROM folder WHERE folder.id = tab.folderId AND folder.locked != tab.locked);
    UPDATE tab SET snoozeDate = NULL WHERE snoozeDate IS NOT NULL;
    """

  /// `v17-tab-title-from-visit`: a name given for a page (`overriddenTitleAddress`, recorded since `v15`) that is that
  /// page's kept Shelves title (`ShelfItem.keepsTitle`) is taken for the one a visit gave; a restore then drops it on any
  /// other page (`BrowserTab.dropVisitNameIfLeft`). A name with no page recorded stays a plain name:
  /// one a visit left before is indistinguishable from the person's own (a SigmaOS rename, imported), and it becomes
  /// a visit's at the tab's next visit to the page.
  static func markVisitNames(_ db: Database) throws {
    var kept: [String: Set<String>] = [:]
    for row in try Row.fetchAll(db, sql: "SELECT title, url FROM bookmark WHERE keepsTitle = 1 AND url IS NOT NULL AND title != ''") {
      guard let title: String = row["title"], let url = (row["url"] as String?).flatMap(URL.init(string:)) else { continue }
      kept[title, default: []].insert(ShelfItem.addressKey(url))
    }
    guard !kept.isEmpty else { return }
    // Pages only: favorites had no address recorded before this migration.
    let sql = "SELECT id, overriddenTitle, overriddenTitleAddress FROM tab WHERE overriddenTitle IS NOT NULL AND overriddenTitleAddress IS NOT NULL"
    for row in try Row.fetchAll(db, sql: sql) {
      guard let id: String = row["id"], let name: String = row["overriddenTitle"], let page: String = row["overriddenTitleAddress"],
            kept[name]?.contains(page) == true else { continue }
      try db.execute(sql: "UPDATE tab SET overriddenTitleFromVisit = 1 WHERE id = ?", arguments: [id])
    }
  }

  /// `v10-locked-section`'s folder records: a range of the key's index (`folder/` up to `folder0`, the character after
  /// "/"), so it reads those rows only, not every live record as `LIKE 'folder/%'` did (thousands on a large profile,
  /// most of `v10`'s time). Keys are `LiveRecordKey.string`, always lowercase `folder/<id>`.
  static let pinnedSectionRecordsSQL = "SELECT key, base FROM liveRecord WHERE key >= 'folder/' AND key < 'folder0' AND base IS NOT NULL"

  /// Live sync records of a kind an earlier build didn't know (it took them in and left them, with nothing to apply them
  /// to) are applied with the next sync, now that they mean something here, rather than taken for ones deleted on this
  /// Mac and deleted everywhere. `keys` is the SQL condition on `liveRecord.key`.
  /// The live-sync records `v8-tweaks` learned (`applyLearnedRecords`): the tweaks, and "Turn off all tweaks".
  static let tweakRecordKeys = "key LIKE 'tweak/%' OR key = 'tweaksettings/all'"
  /// The live-sync records `v28-drawn-symbols` learned.
  static let drawnSymbolRecordKeys = "key >= 'symbol/' AND key < 'symbol0'"
  /// The live-sync records `v30-remap-saved` applies again: the remapped commands (a range of the key's index, as
  /// `lockedSectionRecordsSQL`).
  static let remapRecordKeys = "key >= 'remap/' AND key < 'remap0'"
  /// The live-sync record `v9-tips` learned: the tips seen.
  static let tipsRecordKeys = "key = 'tips/all'"
  /// The live-sync records `v9-command-settings` learned: the command settings, and the remapped commands.
  static let commandRecordKeys = "key = 'commandsettings/all' OR key LIKE 'remap/%'"
  /// The live-sync records `v22-extension-sync` learned: the account's extensions, and its defaults.
  static let extensionRecordKeys = "(key >= 'webext/' AND key < 'webext0') OR key = 'extdefaults/all'"
  /// The live-sync records `v31-site-search-sync` learned: the person's Site Search keywords, and Dew's own turned off.
  static let siteSearchRecordKeys = "(key >= 'sitesearch/' AND key < 'sitesearch0') OR (key >= 'sitesearchoff/' AND key < 'sitesearchoff0')"
  /// The live-sync records `v16-bookmark-sync` learned: Shelves' rows (a range of the key's index, as
  /// `pinnedSectionRecordsSQL`).
  static let bookmarkRecordKeys = "key >= 'bookmark/' AND key < 'bookmark0'"

  /// The live-sync records `v34-page-profile` applies again: pages whose server copy names a profile (the stored copy
  /// is compact JSON, `LiveSyncEngine.Base`; a page without one has `"profile":null`).
  static let pageProfileRecordKeys = #"key >= 'page/' AND key < 'page0' AND base LIKE '%"profile":"%'"#

  /// Colors an earlier build received but never applied, including an explicit reset.
  static let workspaceThemeRecordKeys = #"key >= 'workspace/' AND key < 'workspace0' AND base LIKE '%"theme":%'"#

  /// Every set of records a migration applies again (`applyLearnedRecords`), in the order builds learned them: a build
  /// knows the first `count`. The migration runs once, when a build first meets the data; when an older build runs on
  /// the data after it (someone opened an older copy for a while), it takes the same records in and leaves them again,
  /// and live sync applies again the sets that build didn't know when this one comes back
  /// (`LiveSyncLedger.applyLearnedAgain`, `LiveMetaRecord.learned`).
  /// Rule: a migration that calls `applyLearnedRecords` adds its keys at the end here, in the same change (`make lint`,
  /// rule 21). Never reorder or remove one: a stored count names the sets before it.
  public static let learnedRecordSets: [String] = [
    tweakRecordKeys,          // v8-tweaks
    commandRecordKeys,        // v9-command-settings
    tipsRecordKeys,           // v9-tips
    bookmarkRecordKeys,       // v16-bookmark-sync
    extensionRecordKeys,      // v22-extension-sync
    drawnSymbolRecordKeys,    // v28-drawn-symbols
    remapRecordKeys,          // v30-remap-saved
    siteSearchRecordKeys,     // v31-site-search-sync
    pageProfileRecordKeys,    // v34-page-profile
    workspaceThemeRecordKeys, // v39-workspace-theme
  ]

  static func applyLearnedRecords(_ db: Database, keys: String) throws {
    if keys == workspaceThemeRecordKeys {
      // Only the colors went unseen. Compare the other fields against the server so an offline rename still goes up.
      // Keep what was on screen for rows already waiting, and leave pending edits to the normal merge.
      try db.execute(sql: """
        UPDATE liveRecord SET unapplied = 1,
          shown = json_set(json_extract(base, '$.fields'), '$.theme', (SELECT theme FROM workspace WHERE id = substr(key, length('workspace/') + 1)))
        WHERE (\(keys)) AND unapplied = 0 AND json_valid(base)
          AND json_type(base, '$.fields.theme') IS NOT NULL AND (pending IS NULL OR (json_valid(pending) AND json_type(pending, '$.fields.theme') IS NULL))
        """)
      return
    }
    try db.execute(sql: "UPDATE liveRecord SET unapplied = 1, shown = NULL WHERE (\(keys)) AND base IS NOT NULL")
  }
}
