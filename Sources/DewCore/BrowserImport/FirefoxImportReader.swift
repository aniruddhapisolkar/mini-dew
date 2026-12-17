import Compression
import Foundation
import GRDB

/// Readers for a Firefox profile directory (`places.sqlite`, `cookies.sqlite`, `sessionstore*.jsonlz4`).
public enum FirefoxImportReader {
  // MARK: History

  /// `moz_historyvisits` ⨝ `moz_places` (µs since 1970), most recent first; embedded / framed / download visits skipped.
  public static func history(profile: URL, limit: Int = BrowserImporter.historyVisitLimit) throws -> [ImportedVisit] {
    try ImportFileAccess.withDatabaseCopy(of: profile.appendingPathComponent("places.sqlite")) { db in
      let rows = try Row.fetchCursor(db, sql: """
        SELECT moz_places.url AS url, moz_places.title AS title, moz_historyvisits.visit_date AS time
        FROM moz_historyvisits JOIN moz_places ON moz_places.id = moz_historyvisits.place_id
        WHERE moz_historyvisits.visit_type NOT IN (4, 7, 8)
        ORDER BY moz_historyvisits.visit_date DESC LIMIT ?
        """, arguments: [limit])
      var visits: [ImportedVisit] = []
      while let row = try rows.next() {
        guard let url: String = row["url"], BrowserImporter.isImportableURL(url), let time: Int64 = row["time"], time > 0 else { continue }
        visits.append(ImportedVisit(url: url, title: row["title"] ?? "", date: Date(timeIntervalSince1970: Double(time) / 1_000_000)))
      }
      return visits
    }
  }

  // MARK: Bookmarks

  /// `moz_bookmarks` tree: the toolbar → bar; menu, other ("unfiled") and mobile → other. Firefox's tags (folders
  /// under the tags root) are left out: they list bookmarks the tree already has, and would make shelves twice over.
  public static func bookmarks(profile: URL) throws -> ImportedBookmarks {
    try ImportFileAccess.withDatabaseCopy(of: profile.appendingPathComponent("places.sqlite")) { db in
      struct Entry { var id: Int64; var type: Int; var parent: Int64; var title: String; var url: String?; var guid: String; var added: Int64? }
      let rows = try Row.fetchAll(db, sql: """
        SELECT b.id AS id, b.type AS type, b.parent AS parent, IFNULL(b.title, IFNULL(p.title, '')) AS title, p.url AS url,
               IFNULL(b.guid, '') AS guid, b.dateAdded AS added
        FROM moz_bookmarks b LEFT JOIN moz_places p ON b.fk = p.id
        ORDER BY b.parent, b.position
        """)
      // `type` and `parent` may be NULL in a damaged file (the schema allows it): such a row is left out (a
      // non-optional read of NULL is a fatal error).
      let entries = rows.compactMap { row -> Entry? in
        guard let id: Int64 = row["id"], let type: Int = row["type"], let parent: Int64 = row["parent"] else { return nil }
        return Entry(id: id, type: type, parent: parent, title: row["title"] ?? "", url: row["url"], guid: row["guid"] ?? "", added: row["added"])
      }
      let children = Dictionary(grouping: entries, by: \.parent)
      func node(_ entry: Entry, depth: Int) -> ImportedBookmarkNode? {
        switch entry.type {
        case 1:
          guard let url = entry.url else { return nil }
          // PRTime: microseconds since 1970.
          let added = entry.added.map { Date(timeIntervalSince1970: Double($0) / 1_000_000) }.flatMap {
            BrowserImportApplier.isPlausibleVisitDate($0) ? $0 : nil
          }
          return .bookmark(title: entry.title, url: url, added: added, id: entry.guid.isEmpty ? nil : entry.guid)
        case 2:
          guard depth < 64 else { return nil }
          return .folder(title: entry.title, children: (children[entry.id] ?? []).compactMap { node($0, depth: depth + 1) },
                         id: entry.guid.isEmpty ? nil : entry.guid)
        default:
          return nil
        }
      }
      func contents(_ guid: String) -> [ImportedBookmarkNode] {
        guard let root = entries.first(where: { $0.guid == guid }) else { return [] }
        return (children[root.id] ?? []).compactMap { node($0, depth: 1) }
      }
      return ImportedBookmarks(bar: contents("toolbar_____"),
                               other: contents("menu________") + contents("unfiled_____") + contents("mobile______"))
    }
  }

  // MARK: Cookies

  /// `moz_cookies` of the default container. Expiry is seconds (milliseconds since Firefox 136).
  public static func cookies(profile: URL, now: Date = Date()) throws -> [CookieRecord] {
    try ImportFileAccess.withDatabaseCopy(of: profile.appendingPathComponent("cookies.sqlite")) { db in
      let columns = Set(try db.columns(in: "moz_cookies").map(\.name))
      let httpOnly = columns.contains("isHttpOnly") ? "isHttpOnly" : "0"
      let sameSite = columns.contains("sameSite") ? "sameSite" : "256"
      let origin = columns.contains("originAttributes") ? "WHERE originAttributes = ''" : ""
      let rows = try Row.fetchCursor(db, sql: """
        SELECT host, name, value, path, expiry, isSecure, \(httpOnly) AS httponly, \(sameSite) AS samesite, creationTime
        FROM moz_cookies \(origin)
        """)
      var cookies: [CookieRecord] = []
      while let row = try rows.next() {
        guard let host: String = row["host"], !host.isEmpty, let name: String = row["name"] else { continue }
        let rawExpiry: Double = row["expiry"] ?? 0
        let expires: Date? = rawExpiry > 0 ? Date(timeIntervalSince1970: rawExpiry > 100_000_000_000 ? rawExpiry / 1000 : rawExpiry) : nil
        if let expires, expires <= now { continue }
        let isSecure = (row["isSecure"] as Int64? ?? 0) != 0
        let policy: CookieRecord.SameSite
        switch row["samesite"] as Int64? ?? 256 {
        case 0: policy = isSecure ? .none : .unspecified
        case 1: policy = .lax
        case 2: policy = .strict
        default: policy = .unspecified
        }
        let created: Int64 = row["creationTime"] ?? 0
        cookies.append(CookieRecord(domain: host, name: name, path: row["path"] ?? "/", value: row["value"] ?? "", isSecure: isSecure,
                                    isHTTPOnly: (row["httponly"] as Int64? ?? 0) != 0, sameSite: policy, expiresDate: expires,
                                    creationDate: created > 0 ? Date(timeIntervalSince1970: Double(created) / 1_000_000) : nil))
      }
      return cookies
    }
  }

  // MARK: Session

  /// The most recent of `sessionstore-backups/recovery.jsonlz4` (written while Firefox runs), `sessionstore.jsonlz4`
  /// (at quit) and the backups.
  public static func sessionFile(profile: URL) -> URL? {
    let candidates = ["sessionstore-backups/recovery.jsonlz4", "sessionstore.jsonlz4", "sessionstore-backups/recovery.baklz4",
                      "sessionstore-backups/previous.jsonlz4"].map { profile.appendingPathComponent($0) }
    return candidates
      .filter { FileManager.default.fileExists(atPath: $0.path) }
      .max { lhs, rhs in
        let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return l < r
      }
  }

  /// Windows → tabs (current history entry of each tab; pinned tabs flagged; hidden tabs skipped). Firefox 138+'s tab
  /// groups (`window.groups`: `id`, `name`; `tab.groupId`) and split views (`tab.splitViewId`) come along as for Chrome:
  /// a group's name ("Group N" in its window when it has none), a split's id.
  public static func session(data: Data) throws -> [[ChromeSessionParser.Tab]] {
    guard let json = MozLz4.decode(data), let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else {
      throw BrowserImportError.unreadable("Firefox session file is not a mozLz4 JSON file")
    }
    return (root["windows"] as? [[String: Any]] ?? []).map { window in
      var names: [String: (name: String, own: Bool)] = [:]
      var unnamed = 0
      for group in window["groups"] as? [[String: Any]] ?? [] {
        guard let id = group["id"] as? String else { continue }
        let name = (group["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { unnamed += 1 }
        names[id] = (name.isEmpty ? "Group \(unnamed)" : name, !name.isEmpty)
      }
      return (window["tabs"] as? [[String: Any]] ?? []).compactMap { tab -> ChromeSessionParser.Tab? in
        if tab["hidden"] as? Bool == true { return nil }
        let entries = tab["entries"] as? [[String: Any]] ?? []
        guard !entries.isEmpty else { return nil }
        let index = min(max((tab["index"] as? Int ?? entries.count) - 1, 0), entries.count - 1)
        guard let url = entries[index]["url"] as? String else { return nil }
        let split = (tab["splitViewId"] as? Int).map { "\($0)" } ?? tab["splitViewId"] as? String
        let group = (tab["groupId"] as? String).flatMap { names[$0] }
        return ChromeSessionParser.Tab(url: url, title: entries[index]["title"] as? String ?? "", pinned: tab["pinned"] as? Bool ?? false,
                                       group: group?.name, split: split, groupIsNamed: group?.own ?? true)
      }
    }
  }
}

/// Mozilla's LZ4 container: `"mozLz40\0"`, little-endian decompressed size, raw LZ4 block.
public enum MozLz4 {
  static let magic = Array("mozLz40\0".utf8)

  public static func decode(_ data: Data) -> Data? {
    let bytes = [UInt8](data)
    guard bytes.count > 12, Array(bytes[0..<8]) == magic else { return nil }
    let size = Int(bytes[8..<12].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
    guard size > 0, size < 512 * 1024 * 1024 else { return nil }
    var output = [UInt8](repeating: 0, count: size)
    let written = bytes[12...].withUnsafeBufferPointer { input in
      compression_decode_buffer(&output, size, input.baseAddress!, input.count, nil, COMPRESSION_LZ4_RAW)
    }
    guard written > 0 else { return nil }
    return Data(output.prefix(written))
  }

  /// For fixtures.
  public static func encode(_ data: Data) -> Data {
    let input = [UInt8](data)
    var output = [UInt8](repeating: 0, count: input.count + input.count / 255 + 64)
    let capacity = output.count
    let written = input.withUnsafeBufferPointer { buffer in
      compression_encode_buffer(&output, capacity, buffer.baseAddress!, input.count, nil, COMPRESSION_LZ4_RAW)
    }
    var size = UInt32(input.count).littleEndian
    return Data(magic) + Data(bytes: &size, count: 4) + Data(output.prefix(written))
  }
}
