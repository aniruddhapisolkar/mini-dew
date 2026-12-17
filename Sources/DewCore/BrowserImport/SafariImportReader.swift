import Foundation
import GRDB

/// Readers for Safari's data. All of it is privacy-protected (macOS asks the user to authorize the folder, or grant
/// Full Disk Access): failures surface as `BrowserImportError.permissionDenied`.
public enum SafariImportReader {
  // MARK: History

  /// `History.db`: `history_visits` ⨝ `history_items`, seconds since 2001-01-01; redirect hops skipped.
  public static func history(libraryDirectory: URL, limit: Int = BrowserImporter.historyVisitLimit) throws -> [ImportedVisit] {
    try ImportFileAccess.withDatabaseCopy(of: libraryDirectory.appendingPathComponent("History.db")) { db in
      let columns = Set(try db.columns(in: "history_visits").map(\.name))
      let redirectFilter = columns.contains("redirect_destination") ? "WHERE history_visits.redirect_destination IS NULL" : ""
      let rows = try Row.fetchCursor(db, sql: """
        SELECT history_items.url AS url, history_visits.title AS title, history_visits.visit_time AS time
        FROM history_visits JOIN history_items ON history_items.id = history_visits.history_item
        \(redirectFilter)
        ORDER BY history_visits.visit_time DESC LIMIT ?
        """, arguments: [limit])
      var visits: [ImportedVisit] = []
      while let row = try rows.next() {
        guard let url: String = row["url"], BrowserImporter.isImportableURL(url), let time: Double = row["time"] else { continue }
        visits.append(ImportedVisit(url: url, title: row["title"] ?? "", date: Date(timeIntervalSinceReferenceDate: time)))
      }
      return visits
    }
  }

  // MARK: Bookmarks

  /// `Bookmarks.plist`: `BookmarksBar` → bar; `BookmarksMenu` and other folders → other; the Reading List → the reading
  /// list (to Unsorted), each with when it was added. History / proxy entries are skipped.
  ///
  /// Safari's profiles share this one file; a profile other than the default can have its own Favorites, a folder in it
  /// (`SafariProfile.favoritesFolderID`). `favoritesFolder`: read only that folder, as the bar (a profile's own
  /// bookmarks; none when it isn't there). `excludingFolders`: leave those folders out (the default profile's read,
  /// without the other profiles' Favorites).
  public static func bookmarks(libraryDirectory: URL, favoritesFolder: String? = nil, excludingFolders: Set<String> = []) throws -> ImportedBookmarks {
    let data = try ImportFileAccess.readData(libraryDirectory.appendingPathComponent("Bookmarks.plist"))
    guard let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
      throw BrowserImportError.unreadable("Bookmarks.plist is not a property list")
    }
    if let favoritesFolder {
      guard let folder = findFolder(favoritesFolder, in: root) else { return ImportedBookmarks(bar: [], other: []) }
      return ImportedBookmarks(bar: (folder["Children"] as? [[String: Any]] ?? []).compactMap { node($0, excluding: excludingFolders) }, other: [])
    }
    var bar: [ImportedBookmarkNode] = []
    var other: [ImportedBookmarkNode] = []
    var readingList: [ImportedBookmarkNode] = []
    // The bar itself stays, even when another profile shows it as its Favorites too.
    for child in root["Children"] as? [[String: Any]] ?? [] where child["Title"] as? String == "BookmarksBar" || !isFolder(child, in: excludingFolders) {
      let title = child["Title"] as? String ?? ""
      switch (child["WebBookmarkType"] as? String, title) {
      case ("WebBookmarkTypeList", "BookmarksBar"):
        bar += (child["Children"] as? [[String: Any]] ?? []).compactMap { node($0, excluding: excludingFolders) }
      case ("WebBookmarkTypeList", "BookmarksMenu"):
        other += (child["Children"] as? [[String: Any]] ?? []).compactMap { node($0, excluding: excludingFolders) }
      case ("WebBookmarkTypeList", "com.apple.ReadingList"):
        // To Unsorted, each with when it was added.
        readingList += (child["Children"] as? [[String: Any]] ?? []).compactMap { node($0, excluding: excludingFolders) }
      default:
        if let node = node(child, excluding: excludingFolders) { other.append(node) }
      }
    }
    return ImportedBookmarks(bar: bar, other: other, readingList: readingList)
  }

  static func node(_ object: [String: Any]) -> ImportedBookmarkNode? { node(object, excluding: []) }

  static func node(_ object: [String: Any], excluding: Set<String>) -> ImportedBookmarkNode? {
    switch object["WebBookmarkType"] as? String {
    case "WebBookmarkTypeLeaf":
      guard let url = object["URLString"] as? String else { return nil }
      let title = (object["URIDictionary"] as? [String: Any])?["title"] as? String ?? ""
      // A Reading List item's: `ReadingList.DateAdded`.
      let added = ((object["ReadingList"] as? [String: Any])?["DateAdded"] as? Date).flatMap {
        BrowserImportApplier.isPlausibleVisitDate($0) ? $0 : nil
      }
      return .bookmark(title: title, url: url, added: added, id: object["WebBookmarkUUID"] as? String)
    case "WebBookmarkTypeList":
      guard !isFolder(object, in: excluding) else { return nil }
      let children = (object["Children"] as? [[String: Any]] ?? []).compactMap { node($0, excluding: excluding) }
      return .folder(title: object["Title"] as? String ?? "", children: children, id: object["WebBookmarkUUID"] as? String)
    default:
      return nil
    }
  }

  /// A folder is named by its sync id (`Sync.ServerID`, what a profile's `CustomFavoritesFolderServerID` holds) or its
  /// `WebBookmarkUUID`.
  static func isFolder(_ object: [String: Any], in ids: Set<String>) -> Bool {
    guard !ids.isEmpty, object["WebBookmarkType"] as? String == "WebBookmarkTypeList" else { return false }
    if let uuid = object["WebBookmarkUUID"] as? String, ids.contains(uuid) { return true }
    if let server = (object["Sync"] as? [String: Any])?["ServerID"] as? String, ids.contains(server) { return true }
    return false
  }

  static func findFolder(_ id: String, in object: [String: Any]) -> [String: Any]? {
    for child in object["Children"] as? [[String: Any]] ?? [] where child["WebBookmarkType"] as? String == "WebBookmarkTypeList" {
      if isFolder(child, in: [id]) { return child }
      if let found = findFolder(id, in: child) { return found }
    }
    return nil
  }

  // MARK: Cookies

  /// `Cookies.binarycookies` (sandboxed Safari's container first, then `~/Library/Cookies`), parsed with
  /// `BinaryCookiesReader`; expired cookies dropped; SameSite=None on non-Secure cookies downgraded (Chromium rejects it).
  public static func cookies(files: [URL], now: Date = Date()) throws -> [CookieRecord] {
    var lastError: BrowserImportError = .notFound(files.first?.path ?? "Cookies.binarycookies")
    for file in files {
      do {
        let data = try ImportFileAccess.readData(file)
        let parsed = try BinaryCookiesReader().parse(data)
        return parsed.compactMap { cookie in
          if let expires = cookie.expiresDate, expires <= now { return nil }
          var cookie = cookie
          if cookie.sameSite == .none, !cookie.isSecure { cookie.sameSite = .unspecified }
          return cookie
        }
      } catch let error as BrowserImportError {
        // Prefer reporting a permission problem over "not found" for the alternative path.
        if case .permissionDenied = error { lastError = error } else if case .permissionDenied = lastError {} else { lastError = error }
      } catch {
        lastError = .unreadable("Cookies.binarycookies: \(error)")
      }
    }
    throw lastError
  }

  // MARK: Profiles

  /// One of Safari's profiles (Safari 17+, Settings › Profiles): a folder row in `SafariTabs.db` (`subtype` 2 under the
  /// root). The default one's `external_uuid` is "DefaultProfile" and its data is Safari's usual files; another's is
  /// the profile's id, naming its folders: `Safari/Profiles/<id>` (history) and `WebKit/WebsiteDataStore/<id>`
  /// (cookies) in the container.
  public struct SafariProfile: Equatable, Sendable {
    public static let defaultID = "DefaultProfile"
    public var rowID: Int64
    public var id: String
    /// The default profile has no title in the file; Safari shows it as "Personal".
    public var name: String
    /// The bookmarks folder the profile shows as Favorites (`CustomFavoritesFolderServerID`), when it has its own.
    public var favoritesFolderID: String?
    public var isDefault: Bool { id == Self.defaultID }
  }

  /// Safari's profiles, the default first; empty for a Safari before profiles (no profile rows).
  public static func profiles(tabsDatabase: URL) throws -> [SafariProfile] {
    try ImportFileAccess.withDatabaseCopy(of: tabsDatabase) { db in try profiles(db) }
  }

  static func profiles(_ db: Database) throws -> [SafariProfile] {
    let columns = Set(try db.columns(in: "bookmarks").map(\.name))
    guard columns.isSuperset(of: ["subtype", "external_uuid"]) else { return [] }
    let live = columns.contains("deleted") ? "AND IFNULL(deleted, 0) = 0" : ""
    let extra = columns.contains("extra_attributes") ? "extra_attributes" : "NULL"
    let order = columns.contains("order_index") ? "order_index, id" : "id"
    let profiles = try Row.fetchAll(db, sql: """
      SELECT id, title, external_uuid, \(extra) AS extra FROM bookmarks
      WHERE type = 1 AND subtype = 2 AND parent = 0 AND external_uuid IS NOT NULL \(live) ORDER BY \(order)
      """).map { row -> SafariProfile in
        let id: String = row["external_uuid"]
        let attributes = (row["extra"] as Data?).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
        let title = (row["title"] as String?) ?? ""
        return SafariProfile(rowID: row["id"], id: id, name: title.isEmpty && id == SafariProfile.defaultID ? "Personal" : title,
                             favoritesFolderID: attributes?["CustomFavoritesFolderServerID"] as? String)
      }
    return profiles.filter(\.isDefault) + profiles.filter { !$0.isDefault }
  }

  // MARK: Session

  /// A window's tabs, or a named Tab Group's (`title`).
  public struct SessionWindow: Equatable, Sendable {
    public var title: String?
    public var tabs: [ChromeSessionParser.Tab]
  }

  /// Safari 15+ `SafariTabs.db`: each window of the last session (its own unnamed tab group, whichever group it
  /// shows), then the named Tab Groups (folders under the root or a profile's folder), with the pinned tabs (shared by
  /// every window, the hidden "pinned" folder) at the start of the first. Safari before named groups (no
  /// `local_tab_group_id`): each window's active tab group.
  ///
  /// `profile` (Safari 17+): only that profile's windows (`active_profile_id`), named groups (under its folder; the
  /// default's also under the root) and pinned tabs (the default's "pinned", another's "pinned-<id>" in its folder).
  /// A window's own tabs are the group its `UnnamedTabGroupUUIDs` names: for the default profile that's its "Local"
  /// group (`local_tab_group_id`), for another an "Unnamed" group under the profile's device folder.
  public static func session(tabsDatabase: URL, profile: SafariProfile? = nil) throws -> [SessionWindow] {
    try ImportFileAccess.withDatabaseCopy(of: tabsDatabase) { db in
      let bookmarkColumns = Set(try db.columns(in: "bookmarks").map(\.name))
      let windowColumns = Set(try db.columns(in: "windows").map(\.name))
      let order = bookmarkColumns.contains("order_index") ? "order_index" : "id"
      let live = bookmarkColumns.contains("deleted") ? "AND IFNULL(deleted, 0) = 0" : ""
      let pagesOnly = bookmarkColumns.contains("type") ? "AND IFNULL(type, 0) = 0" : ""
      func tabs(in group: Int64, pinned: Bool = false) throws -> [ChromeSessionParser.Tab] {
        try Row.fetchAll(db, sql: "SELECT url, title FROM bookmarks WHERE parent = ? \(pagesOnly) \(live) ORDER BY \(order)", arguments: [group])
          .compactMap { row in
            guard let url: String = row["url"] else { return nil }
            return ChromeSessionParser.Tab(url: url, title: row["title"] ?? "", pinned: pinned)
          }
      }
      guard windowColumns.contains("local_tab_group_id"), bookmarkColumns.isSuperset(of: ["type", "subtype", "hidden"]) else {
        return try Row.fetchAll(db, sql: "SELECT active_tab_group_id AS tabGroup FROM windows WHERE is_last_session = 1 ORDER BY id")
          .compactMap { row -> SessionWindow? in
            guard let group: Int64 = row["tabGroup"] else { return nil }
            let list = try tabs(in: group)
            return list.isEmpty ? nil : SessionWindow(title: nil, tabs: list)
          }
      }
      // The profile's windows: `active_profile_id` (none: the default's).
      var profileFilter = ""
      var profileArguments: StatementArguments = []
      if let profile, windowColumns.contains("active_profile_id") {
        let defaultRow = try profiles(db).first(where: \.isDefault)?.rowID ?? -1
        profileFilter = "AND IFNULL(active_profile_id, ?) = ?"
        profileArguments = [defaultRow, profile.rowID]
      } else if let profile, !profile.isDefault {
        profileFilter = "AND 0"
      }
      let unnamedByUUID = bookmarkColumns.contains("external_uuid") && windowColumns.contains("extra_attributes")
      let windowRows = try Row.fetchAll(db, sql: """
        SELECT local_tab_group_id AS tabGroup, \(unnamedByUUID ? "extra_attributes" : "NULL") AS extra FROM windows
        WHERE is_last_session = 1 \(profileFilter) ORDER BY id
        """, arguments: profileArguments)
      var result: [SessionWindow] = []
      for row in windowRows {
        // The window's own unnamed group, by the uuid its attributes name; else its "Local" group.
        var group: Int64? = row["tabGroup"]
        if let extra = row["extra"] as Data?,
           let attributes = (try? PropertyListSerialization.propertyList(from: extra, format: nil)) as? [String: Any],
           let uuid = (attributes["UnnamedTabGroupUUIDs"] as? [String])?.first,
           let named = try Int64.fetchOne(db, sql: "SELECT id FROM bookmarks WHERE external_uuid = ?", arguments: [uuid]) {
          group = named
        }
        guard let group else { continue }
        let list = try tabs(in: group)
        if !list.isEmpty { result.append(SessionWindow(title: nil, tabs: list)) }
      }
      // Named Tab Groups: visible folders under the root (0) or a profile's folder (subtype 2); with `profile`, under
      // its folder (and the root for the default).
      let groupParents: String
      let groupArguments: StatementArguments
      if let profile {
        groupParents = profile.isDefault ? "(parent = 0 OR parent = ?)" : "parent = ?"
        groupArguments = [profile.rowID]
      } else {
        groupParents = "(parent = 0 OR parent IN (SELECT id FROM bookmarks WHERE type = 1 AND subtype = 2))"
        groupArguments = []
      }
      let named = try Row.fetchAll(db, sql: """
        SELECT id, title FROM bookmarks
        WHERE type = 1 AND IFNULL(subtype, 0) = 0 AND IFNULL(hidden, 0) = 0 \(live) AND IFNULL(title, '') != ''
          AND \(groupParents)
        ORDER BY parent, \(order)
        """, arguments: groupArguments)
      for row in named {
        guard let id: Int64 = row["id"] else { continue }
        let list = try tabs(in: id)
        if !list.isEmpty { result.append(SessionWindow(title: row["title"], tabs: list)) }
      }
      // Pinned tabs: the default profile's in the root's "pinned", another's in "pinned-<id>" in its folder.
      let pinnedFolder: Int64?
      if let profile, !profile.isDefault {
        pinnedFolder = try Int64.fetchOne(db, sql: "SELECT id FROM bookmarks WHERE parent = ? AND type = 1 AND title = ?",
                                          arguments: [profile.rowID, "pinned-\(profile.id)"])
      } else {
        pinnedFolder = try Int64.fetchOne(db, sql: "SELECT id FROM bookmarks WHERE parent IS NULL AND type = 1 AND title = 'pinned'")
      }
      let pinned = try pinnedFolder.map { try tabs(in: $0, pinned: true) } ?? []
      if !pinned.isEmpty {
        if result.isEmpty { result.append(SessionWindow(title: nil, tabs: [])) }
        result[0].tabs.insert(contentsOf: pinned, at: 0)
      }
      return result
    }
  }
}
