import CryptoKit
import Foundation
import GRDB

/// Errors that stop a SigmaOS import entirely. Anything less (a missing table or column, an
/// undecodable blob) is reported through `SigmaOSSnapshot.warnings` instead.
public enum SigmaOSStoreReaderError: Error, Equatable, Sendable {
  /// No file at the given URL.
  case storeNotFound
  /// SQLite could not open or read the file (message from SQLite, no user data).
  case cannotOpen(String)
  /// A readable SQLite file without any of the SigmaOS Core Data tables.
  case notASigmaOSStore
}

/// Reads SigmaOS's Core Data store with raw SQLite and maps it into a `SigmaOSSnapshot`.
///
/// - Important: Only ever point this at a **copy** of the store (see
///   `SigmaOSStoreLocator.copyToTemporaryDirectory`), with its `-wal`/`-shm` next to it. The
///   database is opened read-only; SigmaOS may still be running on the original.
///
/// Physical layout it relies on: one `Z<ENTITY>` table per entity, `Z_PK` primary
/// keys, to-one relationships as `Z<REL>` integer columns holding the destination `Z_PK`, ordered
/// to-many relationships as a `Z_FOK_<inverse>` column on the destination table, many-to-many as
/// `Z_<ent><REL>` join tables, entity numbers in `Z_PRIMARYKEY`, the store UUID in `Z_METADATA`.
/// Encodings: dates are seconds since 2001-01-01, UUIDs 16-byte blobs, URLs strings, `Binary`
/// attributes inline blobs (JSON for extension-ID lists). Every optional column is discovered with
/// `PRAGMA table_info` first, so stores from older SigmaOS versions (without e.g. `ZREPORTDATA`,
/// `ZAUTOCLOSING`, `ZCOLLAPSECHILDREN`) read fine.
public struct SigmaOSStoreReader: Sendable {
  public let storeURL: URL

  public init(storeURL: URL) {
    self.storeURL = storeURL
  }

  /// Reads the store. Synchronous and takes a second or two on a large store (≈2 s for 30k history
  /// items / 480k visits): call it off the main actor.
  /// - Parameters:
  ///   - maxHistoryItems: Import at most this many history items (the most recently visited ones)
  ///     to bound import time. Items tagged by the user are always imported on top of the cap.
  ///   - maxVisitsPerItem: Keep at most this many (most recent) visits per history item. The
  ///     score and `visitCount` still reflect all visits.
  ///   - preferredUserID: When the store holds several `UserData` rows, import the one with this
  ///     `userId` (the account id SigmaOS saved) if present.
  public func read(
    maxHistoryItems: Int = 20_000,
    maxVisitsPerItem: Int = 100,
    preferredUserID: UUID? = nil
  ) throws -> SigmaOSSnapshot {
    guard FileManager.default.fileExists(atPath: storeURL.path) else { throw SigmaOSStoreReaderError.storeNotFound }
    var configuration = Configuration()
    configuration.readonly = true
    configuration.label = "SigmaOSStoreReader"
    let queue: DatabaseQueue
    do {
      queue = try DatabaseQueue(path: storeURL.path, configuration: configuration)
    } catch {
      throw SigmaOSStoreReaderError.cannotOpen(Self.describe(error))
    }
    defer { try? queue.close() }
    let options = SigmaOSExtraction.Options(
      maxHistoryItems: max(0, maxHistoryItems),
      maxVisitsPerItem: max(0, maxVisitsPerItem),
      preferredUserID: preferredUserID
    )
    do {
      return try queue.read { db in
        var extraction = try SigmaOSExtraction(db: db, options: options)
        return extraction.run()
      }
    } catch let error as SigmaOSStoreReaderError {
      throw error
    } catch {
      throw SigmaOSStoreReaderError.cannotOpen(Self.describe(error))
    }
  }

  private static func describe(_ error: any Error) -> String {
    if let error = error as? DatabaseError {
      return "SQLite error \(error.resultCode.rawValue): \(error.message ?? "unknown")"
    }
    return String(describing: type(of: error))
  }
}

// MARK: - Extraction

/// One read pass over an open SigmaOS database. Every part (workspaces, tabs, history, tags,
/// preferences) is read independently; a failure in one part becomes a warning and the others still
/// run.
struct SigmaOSExtraction {
  struct Options: Sendable {
    var maxHistoryItems: Int
    var maxVisitsPerItem: Int
    var preferredUserID: UUID?
  }

  private struct UserRow {
    var pk: Int64
    var userID: UUID?
    var currentWorkspacePK: Int64?
    var defaultPagePreferencePK: Int64?
    var pinnedExtensions: DatabaseValue
    var activeExtensions: DatabaseValue
  }

  private struct WorkspaceRow {
    var pk: Int64
    var id: UUID?
    var title: String?
    var icon: String?
    var iconURL: String?
    var isPrivate: Bool
    var separateCookies: Bool
    var autoClosing: Bool
    var archivedTimestamp: Date?
    var showBadge: Bool
    var pinnedExtensions: DatabaseValue
    var activeExtensions: DatabaseValue
    var primaryTabPK: Int64?
    var secondaryTabPK: Int64?
    var userDataPK: Int64?
    var archivedUserDataPK: Int64?
    var order: Int64?
    var currentInPK: Int64?
  }

  private struct HistoryCandidate {
    var pk: Int64
    var lastVisit: Date?
    var visitCount: Int
  }

  let db: Database
  let options: Options
  /// Upper-cased table name → upper-cased column names.
  private let schema: [String: Set<String>]
  private var warnings: [String] = []
  private var stats = SigmaOSImportStats()
  private var storeUUID: String?
  private var entityNumbers: [String: Int] = [:]
  private var usedIDs: Set<UUID> = []

  init(db: Database, options: Options) throws {
    self.db = db
    self.options = options
    var schema: [String: Set<String>] = [:]
    let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
    for table in tables {
      let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(\(Self.quote(table)))")
        .compactMap { $0.dbValue("name").string?.uppercased() }
      schema[table.uppercased()] = Set(columns)
    }
    guard ["ZWORKSPACE", "ZTAB", "ZHISTORYITEM", "ZUSERDATA"].contains(where: { schema[$0] != nil }) else {
      throw SigmaOSStoreReaderError.notASigmaOSStore
    }
    self.schema = schema
  }

  mutating func run() -> SigmaOSSnapshot {
    readMetadata()
    let workspaceRows = attempt("workspaces") { try $0.fetchWorkspaceRows() } ?? []
    let user = attempt("user data") { try $0.selectUser(workspaceRows: workspaceRows) } ?? nil
    var snapshot = SigmaOSSnapshot(sourceStoreUUID: storeUUID, userID: user?.userID)
    if let user {
      snapshot.globalPinnedExtensionIDs = decodeExtensionIDs(user.pinnedExtensions, what: "ZUSERDATA.ZPINNEDEXTENSIONSDATA")
      snapshot.globalActiveExtensionIDs = decodeExtensionIDs(user.activeExtensions, what: "ZUSERDATA.ZACTIVEEXTENSIONSDATA")
    }

    let (workspaces, currentWorkspaceID) = buildWorkspaces(rows: workspaceRows, user: user)
    snapshot.workspaces = workspaces
    snapshot.currentWorkspaceID = currentWorkspaceID

    let (tags, tagIDsByPK) = attempt("tags") { try $0.readTags(userPK: user?.pk) } ?? ([], [:])
    snapshot.tags = tags
    snapshot.history = attempt("history") { try $0.readHistory(userPK: user?.pk, tagIDsByPK: tagIDsByPK) } ?? []
    snapshot.pagePreferences = attempt("page preferences") { try $0.readPagePreferences(user: user) } ?? []

    stats.tags = snapshot.tags.count
    stats.pagePreferences = snapshot.pagePreferences.count
    snapshot.stats = stats
    var seen = Set<String>()
    snapshot.warnings = warnings.filter { seen.insert($0).inserted }
    return snapshot
  }

  // MARK: Metadata

  /// `NSStoreUUID`: from the `Z_METADATA.Z_PLIST` metadata dictionary when present, otherwise the
  /// `Z_UUID` column (where Core Data keeps it on disk). Entity numbers from `Z_PRIMARYKEY`.
  private mutating func readMetadata() {
    if has("Z_METADATA") {
      _ = attempt("store metadata") { extraction in
        guard let row = try Row.fetchOne(extraction.db, sql: "SELECT \(extraction.columns("Z_METADATA", ["Z_UUID", "Z_PLIST"])) FROM Z_METADATA LIMIT 1") else { return }
        if let data = row.dbValue("Z_PLIST").data,
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let uuid = plist["NSStoreUUID"] as? String, !uuid.isEmpty {
          extraction.storeUUID = uuid
        } else if let uuid = row.dbValue("Z_UUID").string, !uuid.isEmpty {
          extraction.storeUUID = uuid
        }
      }
    } else {
      warn("Table Z_METADATA missing; no source store UUID")
    }
    if has("Z_PRIMARYKEY", "Z_ENT") && has("Z_PRIMARYKEY", "Z_NAME") {
      _ = attempt("entity numbers") { extraction in
        for row in try Row.fetchAll(extraction.db, sql: "SELECT Z_ENT, Z_NAME FROM Z_PRIMARYKEY") {
          if let name = row.dbValue("Z_NAME").string, let number = row.dbValue("Z_ENT").int64 {
            extraction.entityNumbers[name] = Int(number)
          }
        }
      }
    } else {
      warn("Table Z_PRIMARYKEY missing; join tables are discovered by name")
    }
  }

  // MARK: User data

  /// Picks the `UserData` row: the one whose `userId` matches
  /// `preferredUserID`; otherwise one whose current workspace it owns, then the one owning most
  /// workspaces, then the newest row.
  private mutating func selectUser(workspaceRows: [WorkspaceRow]) throws -> UserRow? {
    guard has("ZUSERDATA") else {
      warn("Table ZUSERDATA missing; importing workspaces of every account")
      return nil
    }
    let sql = "SELECT \(columns("ZUSERDATA", ["Z_PK", "ZUSERID", "ZCURRENTWORKSPACE", "ZDEFAULTPAGEPREFERENCE", "ZPINNEDEXTENSIONSDATA", "ZACTIVEEXTENSIONSDATA"])) FROM ZUSERDATA ORDER BY Z_PK"
    let users: [UserRow] = try Row.fetchAll(db, sql: sql).compactMap { row in
      guard let pk = row.dbValue("Z_PK").int64 else { return nil }
      return UserRow(
        pk: pk,
        userID: row.dbValue("ZUSERID").uuid,
        currentWorkspacePK: row.dbValue("ZCURRENTWORKSPACE").int64,
        defaultPagePreferencePK: row.dbValue("ZDEFAULTPAGEPREFERENCE").int64,
        pinnedExtensions: row.dbValue("ZPINNEDEXTENSIONSDATA"),
        activeExtensions: row.dbValue("ZACTIVEEXTENSIONSDATA")
      )
    }
    stats.userDataRows = users.count
    guard !users.isEmpty else {
      warn("ZUSERDATA is empty; importing workspaces of every account")
      return nil
    }
    if users.count == 1 { return users[0] }

    if let preferred = options.preferredUserID, let match = users.first(where: { $0.userID == preferred }) {
      warn("Found \(users.count) UserData rows; imported the preferred account")
      return match
    }
    var owner: [Int64: Int64] = [:]
    var workspaceCount: [Int64: Int] = [:]
    for row in workspaceRows {
      if let userPK = row.userDataPK ?? row.archivedUserDataPK {
        owner[row.pk] = userPK
        workspaceCount[userPK, default: 0] += 1
      }
    }
    func ownsCurrent(_ user: UserRow) -> Bool {
      guard let current = user.currentWorkspacePK else { return false }
      return owner[current] == user.pk
    }
    let best = users.max { lhs, rhs in
      (ownsCurrent(lhs) ? 1 : 0, workspaceCount[lhs.pk] ?? 0, lhs.pk) < (ownsCurrent(rhs) ? 1 : 0, workspaceCount[rhs.pk] ?? 0, rhs.pk)
    }
    warn("Found \(users.count) UserData rows; imported the one owning the most workspaces")
    return best
  }

  // MARK: Workspaces and tabs

  private func fetchWorkspaceRows() throws -> [WorkspaceRow] {
    guard has("ZWORKSPACE") else { return [] }
    let names = [
      "Z_PK", "ZID", "ZTITLE", "ZICON", "ZICONURL", "ZISPRIVATE", "ZSEPARATECOOKIES", "ZAUTOCLOSING", "ZARCHIVEDTIMESTAMP",
      "ZSHOWBADGE", "ZPINNEDEXTENSIONSDATA", "ZACTIVEEXTENSIONSDATA", "ZPRIMARYTAB", "ZSECONDARYTAB", "ZUSERDATA",
      "ZARCHIVEDUSERDATA", "Z_FOK_USERDATA", "ZCURRENTIN",
    ]
    return try Row.fetchAll(db, sql: "SELECT \(columns("ZWORKSPACE", names)) FROM ZWORKSPACE ORDER BY Z_PK").compactMap { row in
      guard let pk = row.dbValue("Z_PK").int64 else { return nil }
      return WorkspaceRow(
        pk: pk,
        id: row.dbValue("ZID").uuid,
        title: row.dbValue("ZTITLE").string,
        icon: row.dbValue("ZICON").string,
        iconURL: row.dbValue("ZICONURL").string,
        isPrivate: row.dbValue("ZISPRIVATE").bool,
        separateCookies: row.dbValue("ZSEPARATECOOKIES").bool,
        autoClosing: row.dbValue("ZAUTOCLOSING").bool,
        archivedTimestamp: row.dbValue("ZARCHIVEDTIMESTAMP").referenceDate,
        showBadge: row.dbValue("ZSHOWBADGE").bool,
        pinnedExtensions: row.dbValue("ZPINNEDEXTENSIONSDATA"),
        activeExtensions: row.dbValue("ZACTIVEEXTENSIONSDATA"),
        primaryTabPK: row.dbValue("ZPRIMARYTAB").int64,
        secondaryTabPK: row.dbValue("ZSECONDARYTAB").int64,
        userDataPK: row.dbValue("ZUSERDATA").int64,
        archivedUserDataPK: row.dbValue("ZARCHIVEDUSERDATA").int64,
        order: row.dbValue("Z_FOK_USERDATA").int64,
        currentInPK: row.dbValue("ZCURRENTIN").int64
      )
    }
  }

  /// Workspaces: the ordered `UserData.workspaces` (`Z_FOK_USERDATA`), then
  /// `UserData.archivedWorkspaces` (unordered in the model; sorted most recently archived first).
  /// Workspaces in neither relationship are dropped: SigmaOS didn't show them.
  private mutating func buildWorkspaces(rows: [WorkspaceRow], user: UserRow?) -> ([SigmaOSWorkspace], UUID?) {
    guard has("ZWORKSPACE") else {
      warn("Table ZWORKSPACE missing; no workspaces imported")
      return ([], nil)
    }
    if !has("ZWORKSPACE", "Z_FOK_USERDATA") { warn("Column ZWORKSPACE.Z_FOK_USERDATA missing; workspaces in creation order") }
    for column in ["ZAUTOCLOSING", "ZARCHIVEDTIMESTAMP", "ZICONURL"] where !has("ZWORKSPACE", column) {
      warn("Column ZWORKSPACE.\(column) missing (older store); using defaults")
    }
    let hasOwnerColumns = has("ZWORKSPACE", "ZUSERDATA") || has("ZWORKSPACE", "ZARCHIVEDUSERDATA")
    func isRegular(_ row: WorkspaceRow) -> Bool {
      guard hasOwnerColumns else { return true }
      if let user { return row.userDataPK == user.pk }
      return row.userDataPK != nil
    }
    func isArchived(_ row: WorkspaceRow) -> Bool {
      guard hasOwnerColumns, !isRegular(row) else { return false }
      if let user { return row.archivedUserDataPK == user.pk }
      return row.archivedUserDataPK != nil
    }
    let regular = rows.filter(isRegular).sorted { ($0.order ?? .max, $0.pk) < ($1.order ?? .max, $1.pk) }
    let archived = rows.filter(isArchived).sorted { lhs, rhs in
      switch (lhs.archivedTimestamp, rhs.archivedTimestamp) {
      case let (l?, r?) where l != r: return l > r
      case (_?, nil): return true
      case (nil, _?): return false
      default: return lhs.pk < rhs.pk
      }
    }
    let included = regular.map { ($0, false) } + archived.map { ($0, true) }

    let rawTabsByWorkspace = attempt("tabs") { try $0.fetchRawTabs(workspacePKs: Set(included.map(\.0.pk))) } ?? [:]

    var workspaces: [SigmaOSWorkspace] = []
    var idByPK: [Int64: UUID] = [:]
    for (row, archivedFlag) in included {
      let id = resolveID(row.id, entity: "Workspace", pk: row.pk)
      idByPK[row.pk] = id
      let mapping = SigmaOSTabMapping.map(rawTabsByWorkspace[row.pk]?.tabs ?? [])
      stats.tabs += mapping.tabs.count
      stats.skippedFreshNewPages += mapping.skippedFreshNewPages
      stats.skippedUnresolvableTabs += mapping.skippedUnresolvable
      stats.unwrappedHistoryRestoreURLs += mapping.unwrappedHistoryRestoreURLs
      stats.detachedChildren += mapping.detachedChildren
      stats.flattenedChildren += mapping.flattenedChildren
      stats.reorderedChildren += mapping.reorderedChildren

      // Active tab per pane: `Workspace.primaryTab`/`secondaryTab`, falling back to the inverse
      // `BrowserTab.primaryIn`/`secondaryIn`. Dropped when the tab was skipped.
      func activeTab(_ pk: Int64?, fallback: Int64?) -> UUID? {
        ((pk.flatMap { mapping.tabsByPK[$0] }) ?? (fallback.flatMap { mapping.tabsByPK[$0] }))?.id
      }
      let tabs = rawTabsByWorkspace[row.pk]
      workspaces.append(SigmaOSWorkspace(
        id: id,
        title: row.title,
        icon: row.icon,
        iconURL: row.iconURL,
        isPrivate: row.isPrivate,
        separateCookies: row.separateCookies,
        autoClosing: row.autoClosing,
        isArchived: archivedFlag,
        archivedTimestamp: row.archivedTimestamp,
        showBadge: row.showBadge,
        pinnedExtensionIDs: decodeExtensionIDs(row.pinnedExtensions, what: "ZWORKSPACE.ZPINNEDEXTENSIONSDATA"),
        activeExtensionIDs: decodeExtensionIDs(row.activeExtensions, what: "ZWORKSPACE.ZACTIVEEXTENSIONSDATA"),
        primaryTabID: activeTab(row.primaryTabPK, fallback: tabs?.primaryInPK),
        secondaryTabID: activeTab(row.secondaryTabPK, fallback: tabs?.secondaryInPK),
        tabs: mapping.tabs
      ))
    }
    stats.workspaces = regular.count
    stats.archivedWorkspaces = archived.count

    var currentID = user?.currentWorkspacePK.flatMap { idByPK[$0] }
    if currentID == nil, let user, let row = included.first(where: { $0.0.currentInPK == user.pk }) {
      currentID = idByPK[row.0.pk]
    }
    return (workspaces, currentID)
  }

  private struct WorkspaceTabs {
    var tabs: [SigmaOSRawTab] = []
    var primaryInPK: Int64?
    var secondaryInPK: Int64?
  }

  private mutating func fetchRawTabs(workspacePKs: Set<Int64>) throws -> [Int64: WorkspaceTabs] {
    guard has("ZTAB") else {
      warn("Table ZTAB missing; no tabs imported")
      return [:]
    }
    guard has("ZTAB", "ZWORKSPACE") else {
      warn("Column ZTAB.ZWORKSPACE missing; no tabs imported")
      return [:]
    }
    let hasOrder = has("ZTAB", "Z_FOK_WORKSPACE")
    if !hasOrder { warn("Column ZTAB.Z_FOK_WORKSPACE missing; tabs in creation order") }
    for column in ["ZREPORTDATA", "ZCOLLAPSECHILDREN", "ZLOCKEDURL"] where !has("ZTAB", column) {
      warn("Column ZTAB.\(column) missing (older store); using defaults")
    }
    let names = [
      "Z_PK", "ZWORKSPACE", "ZID", "ZURL", "ZTITLE", "ZOVERRIDDENTITLE", "ZFAVICON", "ZDISPLAYINSIDEVIEW", "ZISSHARED",
      "ZLOCKED", "ZLOCKEDURL", "ZCOLLAPSECHILDREN", "ZPARENT", "ZPRIMARYIN", "ZSECONDARYIN",
    ]
    let report = has("ZTAB", "ZREPORTDATA") ? "(ZREPORTDATA IS NOT NULL) AS HASREPORT" : "0 AS HASREPORT"
    let order = hasOrder ? "ZWORKSPACE, Z_FOK_WORKSPACE, Z_PK" : "ZWORKSPACE, Z_PK"
    let sql = "SELECT \(columns("ZTAB", names)), \(report) FROM ZTAB WHERE ZWORKSPACE IS NOT NULL ORDER BY \(order)"
    var result: [Int64: WorkspaceTabs] = [:]
    let cursor = try Row.fetchCursor(db, sql: sql)
    while let row = try cursor.next() {
      guard let pk = row.dbValue("Z_PK").int64, let workspacePK = row.dbValue("ZWORKSPACE").int64,
            workspacePKs.contains(workspacePK) else { continue }
      let raw = SigmaOSRawTab(
        pk: pk,
        id: resolveID(row.dbValue("ZID").uuid, entity: "Tab", pk: pk),
        url: row.dbValue("ZURL").string,
        title: row.dbValue("ZTITLE").string,
        overriddenTitle: row.dbValue("ZOVERRIDDENTITLE").string,
        faviconURL: row.dbValue("ZFAVICON").string,
        displayInSideView: row.dbValue("ZDISPLAYINSIDEVIEW").bool,
        isShared: row.dbValue("ZISSHARED").bool,
        pinned: row.dbValue("ZLOCKED").bool,
        pinnedURL: row.dbValue("ZLOCKEDURL").string,
        collapseChildren: row.dbValue("ZCOLLAPSECHILDREN").bool,
        parentPK: row.dbValue("ZPARENT").int64,
        hasReportData: row.dbValue("HASREPORT").bool
      )
      result[workspacePK, default: WorkspaceTabs()].tabs.append(raw)
      if row.dbValue("ZPRIMARYIN").int64 == workspacePK { result[workspacePK]?.primaryInPK = pk }
      if row.dbValue("ZSECONDARYIN").int64 == workspacePK { result[workspacePK]?.secondaryInPK = pk }
    }
    return result
  }

  // MARK: Tags

  private mutating func readTags(userPK: Int64?) throws -> ([SigmaOSTag], [Int64: UUID]) {
    guard has("ZTAG") else {
      warn("Table ZTAG missing; no tags imported")
      return ([], [:])
    }
    let filter = ownerFilter(table: "ZTAG", column: "ZUSERDATA", userPK: userPK)
    let order = has("ZTAG", "Z_FOK_USERDATA") ? "Z_FOK_USERDATA, Z_PK" : "Z_PK"
    let sql = "SELECT \(columns("ZTAG", ["Z_PK", "ZID", "ZNAME", "ZCOLOR"])) FROM ZTAG WHERE \(filter.sql) ORDER BY \(order)"
    var tags: [SigmaOSTag] = []
    var idsByPK: [Int64: UUID] = [:]
    for row in try Row.fetchAll(db, sql: sql, arguments: filter.arguments) {
      guard let pk = row.dbValue("Z_PK").int64 else { continue }
      let id = resolveID(row.dbValue("ZID").uuid, entity: "Tag", pk: pk)
      idsByPK[pk] = id
      tags.append(SigmaOSTag(id: id, name: row.dbValue("ZNAME").string, color: row.dbValue("ZCOLOR").string))
    }
    return (tags, idsByPK)
  }

  /// `HistoryItem.tags` join table (`Z_3TAGS` with `Z_3HISTORYITEMS`, `Z_9TAGS`, `Z_FOK_9TAGS` in
  /// current stores). Resolved from `Z_PRIMARYKEY` entity numbers, else discovered by name.
  private func tagJoinTable() -> (table: String, itemColumn: String, tagColumn: String, orderColumn: String?)? {
    var candidates: [String] = []
    if let itemEntity = entityNumbers["HistoryItem"] { candidates.append("Z_\(itemEntity)TAGS") }
    candidates += schema.keys.filter { $0.range(of: #"^Z_[0-9]+TAGS$"#, options: .regularExpression) != nil }.sorted()
    for table in candidates {
      guard let columns = schema[table] else { continue }
      guard let itemColumn = columns.first(where: { $0.range(of: #"^Z_[0-9]+HISTORYITEMS$"#, options: .regularExpression) != nil }),
            let tagColumn = columns.first(where: { $0.range(of: #"^Z_[0-9]+TAGS$"#, options: .regularExpression) != nil })
      else { continue }
      let orderColumn = columns.first(where: { $0.hasPrefix("Z_FOK_") })
      return (table, itemColumn, tagColumn, orderColumn)
    }
    return nil
  }

  // MARK: History

  /// History: items owned by the user with a URL (URL-less items are skipped), the `maxHistoryItems` most recently
  /// visited plus every tagged item, visits in chronological order (`HistoryItem.historyVisits` is ordered
  /// chronologically), `visitCountScore` recomputed as 100 × visits when there are visits. Items sharing a URL (no
  /// uniqueness constraint in the model) are merged.
  private mutating func readHistory(userPK: Int64?, tagIDsByPK: [Int64: UUID]) throws -> [SigmaOSHistoryItem] {
    guard has("ZHISTORYITEM") else {
      warn("Table ZHISTORYITEM missing; no history imported")
      return []
    }
    guard has("ZHISTORYITEM", "ZURL") else {
      warn("Column ZHISTORYITEM.ZURL missing; no history imported")
      return []
    }
    let filter = ownerFilter(table: "ZHISTORYITEM", column: "ZUSERDATA", userPK: userPK)
    let itemPKs = try Int64.fetchAll(db, sql: "SELECT Z_PK FROM ZHISTORYITEM WHERE ZURL IS NOT NULL AND \(filter.sql)", arguments: filter.arguments)
    stats.historyItemsInStore = itemPKs.count

    // Tag assignments.
    var tagIDsByItem: [Int64: [UUID]] = [:]
    if let join = tagJoinTable() {
      let order = join.orderColumn.map { "\(join.itemColumn), \($0)" } ?? join.itemColumn
      let sql = "SELECT \(join.itemColumn) AS ITEM, \(join.tagColumn) AS TAG FROM \(join.table) ORDER BY \(order)"
      _ = attempt("tag assignments") { extraction in
        for row in try Row.fetchAll(extraction.db, sql: sql) {
          guard let item = row.dbValue("ITEM").int64, let tag = row.dbValue("TAG").int64.flatMap({ tagIDsByPK[$0] }) else { continue }
          tagIDsByItem[item, default: []].append(tag)
        }
      }
    } else if has("ZTAG") {
      warn("HistoryItem-Tag join table missing; tag assignments skipped")
    }

    // Recency and visit counts.
    let visitsUsable = has("ZHISTORYVISIT") && has("ZHISTORYVISIT", "ZHISTORYITEM")
    if !visitsUsable { warn("Table ZHISTORYVISIT missing; history imported without visits") }
    var candidates: [Int64: HistoryCandidate] = Dictionary(uniqueKeysWithValues: itemPKs.map { ($0, HistoryCandidate(pk: $0, lastVisit: nil, visitCount: 0)) })
    if visitsUsable {
      let time = has("ZHISTORYVISIT", "ZVISITTIME") ? "MAX(ZVISITTIME)" : "NULL"
      let cursor = try Row.fetchCursor(db, sql: "SELECT ZHISTORYITEM AS ITEM, \(time) AS LAST, COUNT(*) AS N FROM ZHISTORYVISIT WHERE ZHISTORYITEM IS NOT NULL GROUP BY ZHISTORYITEM")
      while let row = try cursor.next() {
        guard let item = row.dbValue("ITEM").int64, candidates[item] != nil else { continue }
        candidates[item]?.lastVisit = row.dbValue("LAST").referenceDate
        candidates[item]?.visitCount = Int(row.dbValue("N").int64 ?? 0)
      }
    }
    let byRecency = candidates.values.sorted { lhs, rhs in
      switch (lhs.lastVisit, rhs.lastVisit) {
      case let (l?, r?) where l != r: return l > r
      case (_?, nil): return true
      case (nil, _?): return false
      default: return lhs.pk > rhs.pk
      }
    }
    var selected = Array(byRecency.prefix(options.maxHistoryItems))
    let selectedPKs = Set(selected.map(\.pk))
    selected += byRecency.dropFirst(options.maxHistoryItems).filter { tagIDsByItem[$0.pk] != nil && !selectedPKs.contains($0.pk) }
    if byRecency.count > selected.count {
      warn("History capped: imported \(selected.count) of \(byRecency.count) items")
    }

    // Item details.
    var details: [Int64: Row] = [:]
    let itemColumns = columns("ZHISTORYITEM", ["Z_PK", "ZID", "ZURL", "ZOVERRIDDENTITLE", "ZFAVICON", "ZVISITCOUNTSCORE"])
    for chunk in selected.map(\.pk).chunked(into: 500) {
      let sql = "SELECT \(itemColumns) FROM ZHISTORYITEM WHERE Z_PK IN (\(chunk.map { _ in "?" }.joined(separator: ",")))"
      for row in try Row.fetchAll(db, sql: sql, arguments: StatementArguments(chunk)) {
        if let pk = row.dbValue("Z_PK").int64 { details[pk] = row.copy() }
      }
    }

    // Visits: newest `maxVisitsPerItem` per item, returned oldest first.
    var visitsByItem: [Int64: [SigmaOSVisit]] = [:]
    if visitsUsable, options.maxVisitsPerItem > 0 {
      let visitColumns = columns("ZHISTORYVISIT", ["ZHISTORYITEM", "ZVISITTIME", "ZTITLE", "ZSCORE"])
      let order = ["ZHISTORYITEM"] + (has("ZHISTORYVISIT", "ZVISITTIME") ? ["ZVISITTIME DESC"] : [])
        + (has("ZHISTORYVISIT", "Z_FOK_HISTORYITEM") ? ["Z_FOK_HISTORYITEM DESC"] : []) + ["Z_PK DESC"]
      for chunk in selected.filter({ $0.visitCount > 0 }).map(\.pk).chunked(into: 500) {
        let sql = "SELECT \(visitColumns) FROM ZHISTORYVISIT WHERE ZHISTORYITEM IN (\(chunk.map { _ in "?" }.joined(separator: ","))) ORDER BY \(order.joined(separator: ", "))"
        let cursor = try Row.fetchCursor(db, sql: sql, arguments: StatementArguments(chunk))
        while let row = try cursor.next() {
          guard let item = row.dbValue("ZHISTORYITEM").int64, visitsByItem[item, default: []].count < options.maxVisitsPerItem else { continue }
          visitsByItem[item, default: []].append(SigmaOSVisit(
            time: row.dbValue("ZVISITTIME").referenceDate,
            title: row.dbValue("ZTITLE").string,
            score: row.dbValue("ZSCORE").double ?? 0
          ))
        }
      }
    }

    var items: [SigmaOSHistoryItem] = []
    var indexByURL: [String: Int] = [:]
    for candidate in selected {
      guard let row = details[candidate.pk], let url = row.dbValue("ZURL").string, !url.isEmpty else { continue }
      let visits = Array((visitsByItem[candidate.pk] ?? []).reversed())
      let tagIDs = tagIDsByItem[candidate.pk] ?? []
      if let index = indexByURL[url] {
        stats.mergedDuplicateHistoryItems += 1
        var merged = items[index]
        merged.visitCount += candidate.visitCount
        if merged.visitCount > 0 { merged.visitCountScore = Double(merged.visitCount) * 100 }
        merged.visits = Array((merged.visits + visits).sorted { ($0.time ?? .distantPast) < ($1.time ?? .distantPast) }.suffix(options.maxVisitsPerItem))
        merged.tagIDs += tagIDs.filter { !merged.tagIDs.contains($0) }
        merged.overriddenTitle = merged.overriddenTitle ?? row.dbValue("ZOVERRIDDENTITLE").string
        merged.faviconURL = merged.faviconURL ?? row.dbValue("ZFAVICON").string
        items[index] = merged
        continue
      }
      let storedScore = row.dbValue("ZVISITCOUNTSCORE").double ?? 0
      indexByURL[url] = items.count
      items.append(SigmaOSHistoryItem(
        id: row.dbValue("ZID").uuid,
        url: url,
        overriddenTitle: row.dbValue("ZOVERRIDDENTITLE").string,
        faviconURL: row.dbValue("ZFAVICON").string,
        visitCountScore: candidate.visitCount > 0 ? Double(candidate.visitCount) * 100 : storedScore,
        visitCount: candidate.visitCount,
        lastVisitTime: candidate.lastVisit,
        visits: visits,
        tagIDs: tagIDs
      ))
    }
    stats.historyItems = items.count
    stats.visits = items.reduce(0) { $0 + $1.visits.count }
    return items
  }

  // MARK: Page preferences

  /// Page preferences: the user's default preference (`host == nil`) plus
  /// per-host ones; `-1` → nil ("inherit"), `enablePopOuts` un-inverted, `quickSearch` → `sharedWithMe`.
  /// Rows sharing a host (case-insensitive) keep the newest.
  private mutating func readPagePreferences(user: UserRow?) throws -> [SigmaOSPagePreference] {
    guard has("ZPAGEPREFERENCE") else {
      warn("Table ZPAGEPREFERENCE missing; no site settings imported")
      return []
    }
    let names = [
      "Z_PK", "ZID", "ZHOST", "ZENABLECAMERA", "ZENABLEMICROPHONE", "ZENABLELOCATION", "ZENABLENOTIFICATIONS", "ZENABLEAUTOPLAY",
      "ZENABLEADBLOCKER", "ZENABLEPOPOUTS", "ZZOOMLEVEL", "ZUSERAGENT", "ZOPENIN", "ZUSERDATA", "ZUSERDATAFORDEFAULT",
    ]
    let rows = try Row.fetchAll(db, sql: "SELECT \(columns("ZPAGEPREFERENCE", names)) FROM ZPAGEPREFERENCE ORDER BY Z_PK")
    var defaultPreference: SigmaOSPagePreference?
    var byHost: [String: SigmaOSPagePreference] = [:]
    for row in rows {
      guard let pk = row.dbValue("Z_PK").int64 else { continue }
      let owner = row.dbValue("ZUSERDATA").int64
      let defaultOwner = row.dbValue("ZUSERDATAFORDEFAULT").int64
      let isDefault: Bool
      let belongs: Bool
      if let user {
        isDefault = user.defaultPagePreferencePK == pk || defaultOwner == user.pk
        belongs = isDefault || owner == user.pk
      } else {
        isDefault = defaultOwner != nil
        belongs = isDefault || owner != nil
      }
      guard belongs else { continue }
      var preference = SigmaOSPagePreference(
        id: row.dbValue("ZID").uuid,
        host: nil,
        camera: Self.permission(row.dbValue("ZENABLECAMERA")),
        microphone: Self.permission(row.dbValue("ZENABLEMICROPHONE")),
        location: Self.permission(row.dbValue("ZENABLELOCATION")),
        notifications: Self.permission(row.dbValue("ZENABLENOTIFICATIONS")),
        autoplay: Self.permission(row.dbValue("ZENABLEAUTOPLAY")),
        adBlocker: row.dbValue("ZENABLEADBLOCKER").int64.flatMap { $0 == 0 || $0 == 1 ? Int($0) : nil },
        popOutsEnabled: row.dbValue("ZENABLEPOPOUTS").int64.flatMap { $0 == 0 ? true : $0 == 1 ? false : nil },
        zoomFactor: row.dbValue("ZZOOMLEVEL").double.flatMap { $0 > 0 && $0.isFinite ? ($0 * 100).rounded() / 100 : nil },
        userAgent: row.dbValue("ZUSERAGENT").string.flatMap { $0.isEmpty ? nil : $0 },
        openIn: row.dbValue("ZOPENIN").string.flatMap { $0.isEmpty ? nil : $0 == "quickSearch" ? "sharedWithMe" : $0 }
      )
      if isDefault {
        // Prefer the row `UserData.defaultPagePreference` points at.
        if defaultPreference == nil || user?.defaultPagePreferencePK == pk { defaultPreference = preference }
        continue
      }
      guard let host = row.dbValue("ZHOST").string, !host.isEmpty else { continue }
      preference.host = host
      byHost[host.lowercased()] = preference
    }
    let hosts = byHost.values.sorted { ($0.host ?? "") < ($1.host ?? "") }
    return (defaultPreference.map { [$0] } ?? []) + hosts
  }

  private static func permission(_ value: DatabaseValue) -> Int? {
    guard let raw = value.int64, (0...3).contains(raw) else { return nil }
    return Int(raw)
  }

  // MARK: Helpers

  private func has(_ table: String) -> Bool { schema[table] != nil }

  private func has(_ table: String, _ column: String) -> Bool { schema[table]?.contains(column) == true }

  /// `C1, NULL AS C2, …`: existing columns as themselves, missing ones as NULL, so every alias is
  /// always present in the result row.
  private func columns(_ table: String, _ names: [String]) -> String {
    names.map { has(table, $0) ? $0 : "NULL AS \($0)" }.joined(separator: ", ")
  }

  private func ownerFilter(table: String, column: String, userPK: Int64?) -> (sql: String, arguments: StatementArguments) {
    guard has(table, column) else { return ("1", []) }
    if let userPK { return ("\(column) = ?", [userPK]) }
    return ("1", [])
  }

  private static func quote(_ identifier: String) -> String {
    "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
  }

  private mutating func warn(_ message: String) {
    warnings.append(message)
  }

  /// Runs one part of the import; an SQLite error becomes a warning instead of aborting everything.
  private mutating func attempt<T>(_ part: String, _ body: (inout SigmaOSExtraction) throws -> T) -> T? {
    do {
      return try body(&self)
    } catch let error as DatabaseError {
      warn("Skipped \(part): SQLite error \(error.resultCode.rawValue)")
    } catch {
      warn("Skipped \(part): \(type(of: error))")
    }
    return nil
  }

  /// The stored UUID when present and not already used, otherwise a deterministic one derived from
  /// the store UUID, entity and `Z_PK` (so re-imports stay idempotent). Changing the derivation changes these ids: a
  /// later import of the same store would add such rows again.
  private mutating func resolveID(_ stored: UUID?, entity: String, pk: Int64) -> UUID {
    if let stored, usedIDs.insert(stored).inserted { return stored }
    stats.synthesizedIDs += 1
    let digest = SHA256.hash(data: Data("sigmaos|\(storeUUID ?? "")|\(entity)|\(pk)".utf8))
    var bytes = Array(digest.prefix(16))
    bytes[6] = (bytes[6] & 0x0F) | 0x50
    bytes[8] = (bytes[8] & 0x3F) | 0x80
    let id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                         bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    usedIDs.insert(id)
    return id
  }

  /// JSON `[String]` of Chrome extension IDs (`activeExtensionsData` / `pinnedExtensionsData`).
  private mutating func decodeExtensionIDs(_ value: DatabaseValue, what: String) -> [String] {
    guard let data = value.data, !data.isEmpty else { return [] }
    guard let ids = try? JSONDecoder().decode([String].self, from: data) else {
      warn("Undecodable extension list in \(what)")
      return []
    }
    return ids
  }
}

// MARK: - Decoding

extension Row {
  /// The raw value of a column, `.null` when absent. Never traps, unlike GRDB's typed subscripts.
  fileprivate func dbValue(_ column: String) -> DatabaseValue {
    (try? decode(DatabaseValue.self, forColumn: column)) ?? .null
  }
}

extension DatabaseValue {
  fileprivate var int64: Int64? {
    switch storage {
    case .int64(let value): return value
    case .double(let value): return value.isFinite ? Int64(exactly: value.rounded()) : nil
    case .string(let value): return Int64(value)
    case .null, .blob: return nil
    }
  }

  fileprivate var double: Double? {
    switch storage {
    case .int64(let value): return Double(value)
    case .double(let value): return value.isFinite ? value : nil
    case .string(let value): return Double(value)
    case .null, .blob: return nil
    }
  }

  fileprivate var bool: Bool { (int64 ?? 0) != 0 }

  fileprivate var string: String? {
    switch storage {
    case .string(let value): return value
    case .blob(let data): return String(data: data, encoding: .utf8)
    case .null, .int64, .double: return nil
    }
  }

  fileprivate var data: Data? {
    switch storage {
    case .blob(let data): return data
    case .string(let value): return Data(value.utf8)
    case .null, .int64, .double: return nil
    }
  }

  /// Core Data `UUID` attributes: a 16-byte blob (a string form is tolerated).
  fileprivate var uuid: UUID? {
    switch storage {
    case .blob(let data) where data.count == 16:
      let b = Array(data)
      return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    case .string(let value):
      return UUID(uuidString: value)
    default:
      return nil
    }
  }

  /// Core Data `Date` attributes: seconds since 2001-01-01 (`timeIntervalSinceReferenceDate`).
  fileprivate var referenceDate: Date? {
    double.map { Date(timeIntervalSinceReferenceDate: $0) }
  }
}

extension Array {
  fileprivate func chunked(into size: Int) -> [ArraySlice<Element>] {
    stride(from: 0, to: count, by: size).map { self[$0..<Swift.min($0 + size, count)] }
  }
}
