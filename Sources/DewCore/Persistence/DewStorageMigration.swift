import Foundation
import GRDB

/// Migration "v5-dew-storage": every kind of item in its own table, one row per item.
///
/// Before it, the profiles, the deleted profiles' ids, the favorites, the "always open in" rules and the library's settings
/// were JSON in `appState`, a workspace's folders and dividers were JSON in its row, and the site settings were rewritten
/// whole on every change, as numbers (pop-outs inverted). It also drops what is no longer used: the pages'
/// shared flag, sender and receive time, the workspaces' `separateCookies` column (a workspace that had it is on a
/// profile with its own id, as loading made it), and the "quickSearch" open-in value. History visits get an id that is
/// the same on every Mac (`HistoryVisitRecord.uuid`). Workspace and page ids are kept.
///
/// Reads the old JSON with its own types (the app's have moved on), and skips what it can't read, as loading did.
enum DewStorageMigration {
  static func migrate(_ db: Database) throws {
    try createTables(db)
    try moveWorkspaces(db)
    try moveAppState(db)
    try moveSites(db)
    try numberVisits(db)
  }

  // MARK: Tables

  static func createTables(_ db: Database) throws {
    try db.create(table: "folder") { t in
      t.primaryKey("id", .text)
      t.column("workspaceId", .text).notNull().indexed().references("workspace", onDelete: .cascade)
      t.column("sortKey", .double).notNull()
      t.column("name", .text).notNull()
      t.column("icon", .text)
      t.column("collapsed", .boolean).notNull().defaults(to: false)
      t.column("anchorBefore", .text)
      t.column("anchorAfter", .text)
    }
    try db.create(table: "divider") { t in
      t.primaryKey("id", .text)
      t.column("folderId", .text).notNull().indexed().references("folder", onDelete: .cascade)
      t.column("sortKey", .double).notNull()
      t.column("name", .text).notNull()
      t.column("icon", .text)
      t.column("collapsed", .boolean).notNull().defaults(to: false)
      t.column("anchorBefore", .text)
      t.column("anchorAfter", .text)
    }
    try db.create(table: "profile") { t in
      t.primaryKey("id", .text)
      t.column("sortKey", .double).notNull()
      t.column("name", .text).notNull()
      t.column("color", .text).notNull()
      t.column("createdAt", .datetime).notNull()
      t.column("sites", .text)
    }
    try db.create(table: "deletedProfile") { t in
      t.primaryKey("id", .text)
    }
    try db.create(table: "applet") { t in
      t.primaryKey("id", .text)
      t.column("scope", .text)
      t.column("sortKey", .double).notNull()
      t.column("url", .text)
      t.column("title", .text)
      t.column("overriddenTitle", .text)
      t.column("faviconURL", .text)
      t.column("lastAccessed", .datetime)
      t.column("createdAt", .datetime).notNull()
      t.column("originWorkspaceId", .text)
      t.column("originPreviousTabId", .text)
      t.column("originParentTabId", .text)
      t.column("originPreviousSiblingId", .text)
      t.column("locked", .boolean).notNull().defaults(to: false)
      t.column("lockedURL", .text)
      t.column("dewAgentReport", .text)
    }
    try db.create(table: "linkRule") { t in
      t.primaryKey("id", .text)
      t.column("sortKey", .double).notNull()
      t.column("match", .text).notNull()
      t.column("text", .text).notNull()
      t.column("workspaceId", .text).notNull()
    }
    try db.create(table: "site") { t in
      t.primaryKey("host", .text)
      t.column("camera", .text)
      t.column("microphone", .text)
      t.column("location", .text)
      t.column("notifications", .text)
      t.column("autoPlay", .text)
      t.column("adBlock", .text)
      t.column("popOuts", .text)
      t.column("zoomFactor", .double)
      t.column("userAgent", .text)
      t.column("openIn", .text)
    }
    try db.create(table: "setting") { t in
      t.primaryKey("key", .text)
      t.column("value", .text)
    }
  }

  // MARK: Workspaces and pages

  private struct OldFolder: Decodable {
    var id: String
    var name: String
    var icon: String?
    var collapsed: Bool?
    var before: String?
    var after: String?
    var dividers: [OldDivider]?
  }

  private struct OldDivider: Decodable {
    var id: String
    var name: String
    var icon: String?
    var collapsed: Bool?
    var before: String?
    var after: String?
  }

  static func moveWorkspaces(_ db: Database) throws {
    // `separateCookies`: on the profile with the workspace's id (the Chromium profile it used), which loading adds; an
    // incognito workspace's is kept for when it isn't any more, as loading kept it.
    try db.execute(sql: "UPDATE workspace SET profileId = id WHERE separateCookies = 1 AND profileId IS NULL")
    var seen = Set<String>()
    for row in try Row.fetchAll(db, sql: "SELECT id, folders FROM workspace WHERE folders IS NOT NULL") {
      let workspaceID: String = row["id"]
      guard let json: String = row["folders"], let folders = decode([OldFolder].self, json) else { continue }
      // Ids as saving writes them (`UUID.uuidString`), whatever the JSON had.
      for (index, folder) in folders.enumerated() {
        guard let folderID = UUID(uuidString: folder.id)?.uuidString, seen.insert(folderID).inserted else { continue }
        try insert(db, into: "folder", ["id": folderID, "workspaceId": workspaceID, "sortKey": Double(index + 1), "name": folder.name,
                                        "icon": folder.icon, "collapsed": folder.collapsed ?? false, "anchorBefore": folder.before,
                                        "anchorAfter": folder.after])
        for (i, d) in (folder.dividers ?? []).enumerated() {
          guard let dividerID = UUID(uuidString: d.id)?.uuidString, seen.insert(dividerID).inserted else { continue }
          try insert(db, into: "divider", ["id": dividerID, "folderId": folderID, "sortKey": Double(i + 1), "name": d.name, "icon": d.icon,
                                           "collapsed": d.collapsed ?? false, "anchorBefore": d.before, "anchorAfter": d.after])
        }
      }
    }
    try db.alter(table: "workspace") { t in
      t.drop(column: "separateCookies")
      t.drop(column: "folders")
    }
    try db.alter(table: "tab") { t in
      t.drop(column: "isShared")
      t.drop(column: "senderId")
      t.drop(column: "receiveTime")
    }
  }

  // MARK: appState's JSON

  private struct OldProfile: Decodable {
    var id: UUID
    var name: String
    var color: String
    var createdAt: Date
    var sites: [String]?
  }

  private struct OldFavorite: Decodable {
    var id: String
    var scope: String?
    var url: String?
    var title: String?
    var overriddenTitle: String?
    var faviconURL: String?
    var lastAccessed: Date?
    var createdAt: Date
    var originWorkspaceId: String?
    var originPreviousTabId: String?
    var originParentTabId: String?
    var originPreviousSiblingId: String?
    var pinned: Bool?
    var pinnedURL: String?

    // The keys in the old applets JSON: a property renamed in code keeps its key. A favorite's Dew Agent report isn't
    // carried: `v11-dew-agent-reports-v1c` clears every report saved before it anyway.
    enum CodingKeys: String, CodingKey {
      case id, scope, url, title, overriddenTitle, faviconURL, lastAccessed, createdAt, originWorkspaceId, originPreviousTabId, originParentTabId, originPreviousSiblingId
      case pinned = "locked"
      case pinnedURL = "lockedURL"
    }
  }

  private struct OldLinkRule: Decodable {
    var id: UUID?
    var match: String?
    var text: String
    var workspaceID: UUID
  }

  static let oldKeys = ["profiles", "defaultProfileId", "deletedProfileIds", "applets", "linkRules", "linkPreviewMode",
                        "globalPinnedExtensionIds"]

  static func moveAppState(_ db: Database) throws {
    let state = Dictionary(try Row.fetchAll(db, sql: "SELECT key, value FROM appState").map { row -> (String, String?) in
      (row["key"], row["value"])
    }, uniquingKeysWith: { a, _ in a })
    func value(_ key: String) -> String? { state[key] ?? nil }

    var profileIDs = Set<String>()
    for (i, p) in (value("profiles").flatMap { decode([OldProfile].self, $0) } ?? []).enumerated() {
      guard profileIDs.insert(p.id.uuidString).inserted else { continue }
      let sites = p.sites.flatMap { $0.isEmpty ? nil : encode($0) }
      // Personal first, the others in their order.
      let sortKey = p.id == BrowserProfile.personalID ? 0 : Double(i + 1)
      try insert(db, into: "profile", ["id": p.id.uuidString, "sortKey": sortKey, "name": p.name, "color": p.color, "createdAt": p.createdAt,
                                       "sites": sites])
    }
    for id in Set((value("deletedProfileIds").flatMap { decode([String].self, $0) } ?? []).compactMap { UUID(uuidString: $0)?.uuidString }) {
      try insert(db, into: "deletedProfile", ["id": id])
    }

    var favoriteIDs = Set<String>()
    var places: [String: Double] = [:]
    for a in value("applets").flatMap({ decode([OldFavorite].self, $0) }) ?? [] {
      guard let favoriteID = UUID(uuidString: a.id)?.uuidString, favoriteIDs.insert(favoriteID).inserted else { continue }
      let place = (places[a.scope ?? ""] ?? 0) + 1
      places[a.scope ?? ""] = place
      try insert(db, into: "applet", ["id": favoriteID, "scope": a.scope, "sortKey": place, "url": a.url, "title": a.title,
                                      "overriddenTitle": a.overriddenTitle, "faviconURL": a.faviconURL, "lastAccessed": a.lastAccessed,
                                      "createdAt": a.createdAt, "originWorkspaceId": a.originWorkspaceId,
                                      "originPreviousTabId": a.originPreviousTabId, "originParentTabId": a.originParentTabId,
                                      "originPreviousSiblingId": a.originPreviousSiblingId, "locked": a.pinned ?? false,
                                      "lockedURL": a.pinnedURL])
    }

    var ruleIDs = Set<String>()
    for (i, r) in (value("linkRules").flatMap { decode([OldLinkRule].self, $0) } ?? []).enumerated() {
      let id = (r.id ?? UUID()).uuidString
      guard ruleIDs.insert(id).inserted else { continue }
      let match = LinkRule.Match(rawValue: r.match ?? "") ?? .contains
      try insert(db, into: "linkRule", ["id": id, "sortKey": Double(i + 1), "match": match.rawValue, "text": r.text,
                                        "workspaceId": r.workspaceID.uuidString])
    }

    if let id = value("defaultProfileId"), UUID(uuidString: id) != nil {
      try insert(db, into: "setting", ["key": SettingKey.defaultProfileId, "value": encode(id)])
    }
    if let mode = value("linkPreviewMode").flatMap(LinkPreviewMode.init(rawValue:)) {
      try insert(db, into: "setting", ["key": SettingKey.linkPreviewMode, "value": encode(mode.rawValue)])
    }
    if let pinned = value("globalPinnedExtensionIds").flatMap({ decode([String].self, $0) }), !pinned.isEmpty {
      try insert(db, into: "setting", ["key": SettingKey.globalPinnedExtensionIds, "value": encode(pinned)])
    }
    try db.execute(sql: "DELETE FROM appState WHERE key IN (\(oldKeys.map { _ in "?" }.joined(separator: ",")))",
                   arguments: StatementArguments(oldKeys))
  }

  // MARK: Site settings

  /// The stored numbers for a permission (`PagePreference.Permission`'s raw values) by name.
  static func permission(_ value: Int?) -> String? {
    value.flatMap(PagePreference.Permission.init(rawValue:))?.storageName
  }

  static func moveSites(_ db: Database) throws {
    var hosts = Set<String>()
    for row in try Row.fetchAll(db, sql: "SELECT * FROM pagePreference ORDER BY rowid") {
      // A host that is nothing without its "www." would take the default row's place: it isn't moved.
      guard let host = SiteRecord.key(for: row["host"]), hosts.insert(host).inserted else { continue }
      let adBlock: Int? = row["adBlock"]
      let popOuts: Int? = row["popOuts"]
      // The "quickSearch" open-in value is "Shared with me" (Junk drawer's stored word now).
      let openIn: String? = (row["openIn"] as String?).map { $0 == "quickSearch" ? PagePreference.OpenInWorkspace.junkDrawer.stringValue : $0 }
      let zoomFactor: Double? = row["zoomFactor"], userAgent: String? = row["userAgent"]
      try insert(db, into: "site", ["host": host, "camera": permission(row["camera"]), "microphone": permission(row["microphone"]),
                                    "location": permission(row["location"]), "notifications": permission(row["notifications"]),
                                    "autoPlay": permission(row["autoPlay"]),
                                    "adBlock": adBlock.map { $0 == 1 ? SiteRecord.on : SiteRecord.off },
                                    // Stored inverted: 0 was on.
                                    "popOuts": popOuts.map { $0 == 0 ? SiteRecord.on : SiteRecord.off },
                                    "zoomFactor": zoomFactor, "userAgent": userAgent, "openIn": openIn])
    }
    try db.drop(table: "pagePreference")
  }

  // MARK: History

  static func numberVisits(_ db: Database) throws {
    try db.alter(table: "historyVisit") { t in t.add(column: "uuid", .text) }
    // From each visit's url and time (`HistoryVisitRecord.syncID`): a history two Macs both imported numbers the same.
    let rows = try Row.fetchAll(db, sql: "SELECT v.id, i.url, v.visitedAt FROM historyVisit v JOIN historyItem i ON i.id = v.itemId ORDER BY v.id")
    let update = try db.makeStatement(sql: "UPDATE historyVisit SET uuid = ? WHERE id = ?")
    var used = Set<String>()
    for row in rows {
      let url: String = row["url"], visitedAt: Date = row["visitedAt"]
      var occurrence = 0, uuid: String
      repeat {
        uuid = HistoryVisitRecord.syncID(url: url, visitedAt: visitedAt, occurrence: occurrence)
        occurrence += 1
      } while !used.insert(uuid).inserted
      try update.execute(arguments: [uuid, row["id"] as Int64])
    }
    // A visit whose item is gone (none should be) still gets an id.
    for id in try Int64.fetchAll(db, sql: "SELECT id FROM historyVisit WHERE uuid IS NULL") {
      try update.execute(arguments: [UUID().uuidString, id])
    }
    try db.create(index: "historyVisit_on_uuid", on: "historyVisit", columns: ["uuid"], unique: true)
  }

  // MARK: Rows

  /// A row with this migration's columns, in SQL. The app's records (`FavoriteRecord`, `FolderRecord`, …) gain columns that
  /// their tables get in later migrations (`v10`'s `folder.pinned`, `v17`'s favorite names), and a record's `insert` would
  /// write them here, before they exist: the migration, and the launch, would fail on any database it moves.
  private static func insert(_ db: Database, into table: String, _ values: KeyValuePairs<String, (any DatabaseValueConvertible)?>) throws {
    let columns = values.map { $0.key.quotedDatabaseIdentifier }.joined(separator: ", ")
    let marks = values.map { _ in "?" }.joined(separator: ", ")
    try db.execute(sql: "INSERT INTO \(table.quotedDatabaseIdentifier) (\(columns)) VALUES (\(marks))",
                   arguments: StatementArguments(values.map(\.value)))
  }

  // MARK: JSON

  private static func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T? {
    try? JSONDecoder().decode(type, from: Data(json.utf8))
  }

  static func encode<T: Encodable>(_ value: T) -> String? {
    (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) }
  }
}
