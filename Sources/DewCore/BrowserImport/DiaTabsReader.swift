import CryptoKit
import Foundation
import GRDB

/// Dia's tabs, from each profile's `tabs.db`: each Space becomes a named workspace with its pins and open tabs.
/// The main Space supplies Favorites. Tab groups become folders (nested groups become dividers), a split view's
/// second pane becomes the side page, and a tab's own name becomes its title.
/// New-tab pages, closed windows (rows marked deleted), live folders, meeting groups and Dia's assistant rows stay behind.
///
/// `tabs.db` is SQLCipher. Dia's key for each of a profile's databases comes from the "Dia Safe Storage" Keychain item
/// (the one cookies and passwords use): HKDF-SHA256 over Chromium's AES key from it (`ChromiumCookieDecryptor.key`),
/// salted with an HMAC of the database's label under a constant in Dia's app, the label "profile/<folder>/<name>" as the
/// info; SQLCipher takes the 32 bytes as its raw key. Read off Dia 1.58.1 (2026-11-23).
public enum DiaTabsReader {
  /// The HMAC key Dia's app salts every database key with (`DatabaseEncryptionKeyDerivationFunction`).
  static let saltKey = SymmetricKey(data: Data(base64Encoded: "iOe1Ue/XtonbieE/5m1nAgewvWQlePHRcKnoU10EyOM=")!)

  /// SQLCipher's raw key for the profile folder's `database` ("tabs"), from Chromium's AES key (`safeStorageKey`).
  public static func databaseKey(safeStorageKey: Data, profileDirectoryName: String, database: String) -> SymmetricKey {
    let label = Data("profile/\(profileDirectoryName)/\(database)".utf8)
    let salt = Data(HMAC<SHA256>.authenticationCode(for: label, using: saltKey))
    return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: safeStorageKey), salt: salt, info: label, outputByteCount: 32)
  }

  /// `PRAGMA key` with `key` itself (SQLCipher's `x'…'` form).
  public static func keyPragma(_ key: SymmetricKey) -> String {
    let hex = key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    return "PRAGMA key = \"x'\(hex)'\""
  }

  public static func tabsDatabase(profile: URL) -> URL { profile.appendingPathComponent("tabs.db") }

  /// The profile's sidebar, from a private copy of its `tabs.db`. A wrong key reads as unreadable (GRDB checks
  /// the file when it opens it).
  public static func sidebar(profile: URL, safeStorageKey: Data) throws -> ImportedSidebar {
    let key = databaseKey(safeStorageKey: safeStorageKey, profileDirectoryName: profile.lastPathComponent, database: "tabs")
    return try ImportFileAccess.withDatabaseCopy(of: tabsDatabase(profile: profile), prepare: { db in
      try db.execute(sql: keyPragma(key))
    }) { db -> ImportedSidebar in
      // A space's lasting id, its profile folder first: two profiles' ids never meet (`ImportedSessionWorkspace.sourceID`).
      var read = try sidebar(in: db, profileName: profileDisplayName(profile))
      for index in read.workspaces.indices {
        read.workspaces[index].sourceID = read.workspaces[index].sourceID.map { "\(profile.lastPathComponent)/\($0)" }
      }
      return read
    }
  }

  private static func profileDisplayName(_ profile: URL) -> String? {
    let localState = BrowserImportLocator.jsonObject(at: profile.deletingLastPathComponent().appendingPathComponent("Local State"))
    let info = (localState?["profile"] as? [String: Any])?["info_cache"] as? [String: Any]
    let name = ((info?[profile.lastPathComponent] as? [String: Any])?["name"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if let name, !name.isEmpty { return name }
    let preferences = BrowserImportLocator.jsonObject(at: profile.appendingPathComponent("Preferences"))
    let fallback = ((preferences?["profile"] as? [String: Any])?["name"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return fallback.flatMap { $0.isEmpty ? nil : $0 }
  }

  struct Node {
    var id: Int64
    var kind: String
    var entityID: String
    var parentID: Int64?
    var order: OrderKey
    var spaceID: String
  }

  /// A node's place among its siblings. Dia writes integers; a number of another kind or text (a fractional index)
  /// sorts too, numbers first, rather than failing the import.
  struct OrderKey: Comparable {
    var rank: Int
    var number: Double
    var text: String

    init(_ value: DatabaseValue) {
      switch value.storage {
      case .int64(let n): self.init(rank: 0, number: Double(n), text: "")
      case .double(let n): self.init(rank: 0, number: n, text: "")
      case .string(let s): self.init(rank: 1, number: 0, text: s)
      default: self.init(rank: 2, number: 0, text: "")
      }
    }

    init(rank: Int, number: Double, text: String) {
      self.rank = rank
      self.number = number
      self.text = text
    }

    static func < (lhs: Self, rhs: Self) -> Bool { (lhs.rank, lhs.number, lhs.text) < (rhs.rank, rhs.number, rhs.text) }
  }

  /// Every value is read as it is stored (`DatabaseValue`) and converted with a check: GRDB's typed row subscripts trap
  /// on a NULL or a value of another type, which a Dia that changed its tables would otherwise turn into a crash. A row
  /// that doesn't fit is left out; a missing table or column throws (the kind fails as unreadable).
  static func text(_ row: Row, _ column: String) -> String? {
    switch (row[column] as DatabaseValue).storage {
    case .string(let s): return s
    case .int64(let n): return String(n)
    case .double(let n): return String(n)
    default: return nil
    }
  }
  static func integer(_ row: Row, _ column: String) -> Int64? { Int64.fromDatabaseValue(row[column] as DatabaseValue) }

  static func sidebar(in db: Database, profileName: String?) throws -> ImportedSidebar {
    var spaces: [(id: String, title: String)] = []
    if try db.tableExists("spaces") {
      let order = try db.columns(in: "spaces").contains { $0.name == "creation_date" } ? "creation_date, rowid" : "rowid"
      for row in try Row.fetchAll(db, sql: "SELECT id, title FROM spaces ORDER BY \(order)") {
        guard let id = text(row, "id") else { continue }
        let title = text(row, "title")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        spaces.append((id, title))
      }
    }
    if spaces.isEmpty { spaces.append(("", "")) }
    let hasSpaceID = try db.columns(in: "nodes").contains { $0.name == "space_id" }
    let spaceColumn = hasSpaceID ? "space_id" : "'' AS space_id"
    var children: [Int64?: [Node]] = [:]
    for row in try Row.fetchAll(db, sql: #"SELECT id, kind, entity_id, parent_id, "order", \#(spaceColumn) FROM nodes WHERE deleted_at IS NULL"#) {
      guard let id = integer(row, "id"), let kind = text(row, "kind"), let entityID = text(row, "entity_id") else { continue }
      let node = Node(id: id, kind: kind, entityID: entityID, parentID: integer(row, "parent_id"),
                      order: OrderKey(row["order"] as DatabaseValue), spaceID: text(row, "space_id") ?? "")
      children[node.parentID, default: []].append(node)
    }
    for key in children.keys { children[key]?.sort { ($0.order, $0.id) < ($1.order, $1.id) } }

    // A pane's page: its one web page (a new-tab page has none) and the name the person gave it.
    var pages: [String: (url: String, title: String?)] = [:]
    for row in try Row.fetchAll(db, sql: "SELECT content_pane_id, url, title FROM web_contents ORDER BY id") {
      guard let pane = text(row, "content_pane_id"), let url = text(row, "url") else { continue }
      pages[pane] = (url, text(row, "title"))
    }
    var customTitles: [String: String] = [:]
    for row in try Row.fetchAll(db, sql: "SELECT id, custom_title FROM content_panes WHERE custom_title IS NOT NULL AND custom_title != ''") {
      guard let pane = text(row, "id"), let title = text(row, "custom_title") else { continue }
      customTitles[pane] = title
    }
    var groupTitles: [String: String] = [:]
    for row in try Row.fetchAll(db, sql: "SELECT id, title FROM tab_groups") {
      guard let group = text(row, "id") else { continue }
      groupTitles[group] = text(row, "title") ?? ""
    }
    // Folders whose pages Dia fills by itself (a live folder's feed, a meeting's links) stay behind with their pages; a
    // Dia without one of those tables has none of them.
    var generated = Set<String>()
    for table in ["live_folders", "meeting_tab_groups"] where try db.tableExists(table) {
      generated.formUnion(try DatabaseValue.fetchAll(db, sql: "SELECT group_id FROM \(table)").compactMap(String.fromDatabaseValue))
    }

    var unnamedGroups = 0
    var groupNames: [Int64: (name: String, unnamed: Bool)] = [:]
    func groupName(_ node: Node) -> (name: String, unnamed: Bool) {
      if let known = groupNames[node.id] { return known }
      let title = (groupTitles[node.entityID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let result: (name: String, unnamed: Bool)
      if title.isEmpty {
        unnamedGroups += 1
        result = ("Group \(unnamedGroups)", true)
      } else {
        result = (title, false)
      }
      groupNames[node.id] = result
      return result
    }

    /// A tab's pages: its first pane's, then a split view's second pane to the side. Panes without a web page Dew can
    /// open (a new-tab page) are left out.
    func tabs(_ tab: Node, pinned: Bool, folders: [String], unnamed: Bool) -> [ImportedSessionTab] {
      let panes = (children[tab.id] ?? []).filter { $0.kind == "content_pane" }
      var result: [ImportedSessionTab] = []
      for pane in panes {
        guard let page = pages[pane.entityID], BrowserImporter.isImportableURL(page.url), let url = URL(string: page.url) else { continue }
        let title = page.title.flatMap { $0.isEmpty ? nil : $0 }
        result.append(ImportedSessionTab(url: url, title: title, overriddenTitle: customTitles[pane.entityID], pinned: pinned,
                                         folders: folders, displayInSideView: !result.isEmpty, folderIsUnnamed: unnamed))
        if result.count == 2 { break }
      }
      return result
    }

    /// A group's pages are under its name, with the nested group's name after the outer one.
    func walk(_ node: Node, pinned: Bool, folders: [String] = [], unnamed: Bool = false) -> [ImportedSessionTab] {
      let descendants = children[node.id] ?? []
      switch node.kind {
      case "tab": return tabs(node, pinned: pinned, folders: folders, unnamed: unnamed)
      case "group":
        guard !generated.contains(node.entityID) else { return [] }
        let name = groupName(node)
        return descendants.flatMap { walk($0, pinned: pinned, folders: folders + [name.name], unnamed: folders.isEmpty ? name.unnamed : unnamed) }
      case "content_pane", "window", "favorites": return []
      // A container a later Dia adds can still hold tabs.
      default: return descendants.flatMap { walk($0, pinned: pinned, folders: folders, unnamed: unnamed) }
      }
    }

    func rootTabs(_ root: Node, pinned: Bool) -> [ImportedSessionTab] {
      switch root.kind {
      case "window", "favorites": return (children[root.id] ?? []).flatMap { walk($0, pinned: pinned) }
      default: return walk(root, pinned: pinned)
      }
    }

    let roots = children[nil] ?? []
    // A root without a Space is its descendants' Space when their tags agree.
    func descendantSpaceID(of root: Node) -> String? {
      var pending = children[root.id] ?? []
      var taggedSpace: String?
      while let node = pending.popLast() {
        if !node.spaceID.isEmpty {
          if let taggedSpace, taggedSpace != node.spaceID { return nil }
          taggedSpace = node.spaceID
        }
        pending.append(contentsOf: children[node.id] ?? [])
      }
      return taggedSpace
    }
    let rootSpaces: [Int64: String] = Dictionary(uniqueKeysWithValues: roots.compactMap { root in
      (root.spaceID.isEmpty ? descendantSpaceID(of: root) : root.spaceID).map { (root.id, $0) }
    })
    // Dia's original Space can use the empty ID (when a root is still without one); otherwise the oldest, then the
    // first made. Never by name: renaming Spaces in Dia doesn't move the Favorites to another one.
    let originalSpace = roots.contains { rootSpaces[$0.id] == nil } ? spaces.first { $0.id.isEmpty } : nil
    let mainSpace = originalSpace?.id ?? spaces[0].id
    let knownSpaceIDs = Set(spaces.map(\.id))
    let spaceRoots = Dictionary(grouping: roots) { root in
      let id = rootSpaces[root.id] ?? mainSpace
      return knownSpaceIDs.contains(id) ? id : mainSpace
    }
    // Favorites from the main Space keep one page per tile.
    let favorites = (spaceRoots[mainSpace] ?? []).filter { $0.kind == "favorites" }.flatMap { root in
      (children[root.id] ?? []).filter { $0.kind == "tab" }.compactMap { tabs($0, pinned: true, folders: [], unnamed: false).first }
    }

    var usedTitles = Set<String>()
    var workspaces: [ImportedSessionWorkspace] = []
    for space in spaces {
      let roots = spaceRoots[space.id] ?? []
      let otherFavorites = space.id == mainSpace ? [] : roots.filter { $0.kind == "favorites" }.flatMap { rootTabs($0, pinned: true) }
      let pinned = roots.filter { $0.kind == "pinned_container" }.flatMap { rootTabs($0, pinned: true) }
      let open = roots.filter { $0.kind != "favorites" && $0.kind != "pinned_container" }.flatMap { rootTabs($0, pinned: false) }
      let tabs = otherFavorites + pinned + open
      guard !tabs.isEmpty || (space.id == mainSpace && !favorites.isEmpty) else { continue }

      let baseTitle = space.title.isEmpty || space.title == "Default" ? profileName ?? "Dia" : space.title
      var title = baseTitle
      var suffix = 2
      while !usedTitles.insert(title.lowercased()).inserted {
        title = "\(baseTitle) \(suffix)"
        suffix += 1
      }
      workspaces.append(ImportedSessionWorkspace(title: title, icon: "\(min(workspaces.count + 1, 50)).circle.fill", tabs: tabs,
                                                 sourceID: space.id))
    }

    if workspaces.isEmpty {
      let nodes = Dictionary(uniqueKeysWithValues: children.values.joined().map { ($0.id, $0) })
      let deleted = Set(try Int64.fetchAll(db, sql: "SELECT id FROM nodes WHERE deleted_at IS NOT NULL"))
      // Pages in closed windows and generated groups are expected to stay behind.
      func isLive(_ tab: Node) -> Bool {
        var parent = tab.parentID
        var visited = Set<Int64>()
        while let id = parent, visited.insert(id).inserted {
          if deleted.contains(id) { return false }
          guard let node = nodes[id] else { break }
          if node.kind == "group" && generated.contains(node.entityID) { return false }
          parent = node.parentID
        }
        return true
      }
      if nodes.values.contains(where: { $0.kind == "tab" && isLive($0) && !tabs($0, pinned: false, folders: [], unnamed: false).isEmpty }) {
        throw BrowserImportError.unreadable("No live Dia tabs could be placed")
      }
    }
    return ImportedSidebar(workspaces: workspaces, favorites: favorites)
  }
}
