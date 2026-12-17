import Foundation
import GRDB

// lint: spelling-ok Orion's own file name
/// Readers for an Orion profile folder (`~/Library/Application Support/Orion/Defaults`): `history` (SQLite),
/// `favourites.plist` (bookmarks) and `browser_state.plist` (open windows). Orion is WebKit: its cookies live in
/// WebKit's own store and aren't imported.
public enum OrionImportReader {
  // MARK: History

  /// `visits` ⨝ `history_items`, most recent first. Times are SQLite `CURRENT_TIMESTAMP` text (UTC).
  public static func history(profile: URL, limit: Int = BrowserImporter.historyVisitLimit) throws -> [ImportedVisit] {
    try ImportFileAccess.withDatabaseCopy(of: profile.appendingPathComponent("history")) { db in
      let rows = try Row.fetchCursor(db, sql: """
        SELECT history_items.URL AS url, history_items.TITLE AS title, visits.VISIT_TIME AS time
        FROM visits JOIN history_items ON history_items.ID = visits.HISTORY_ITEM_ID
        ORDER BY visits.VISIT_TIME DESC LIMIT ?
        """, arguments: [limit])
      var visits: [ImportedVisit] = []
      while let row = try rows.next() {
        guard let url: String = row["url"], BrowserImporter.isImportableURL(url), let date = date(row["time"]) else { continue }
        visits.append(ImportedVisit(url: url, title: row["title"] ?? "", date: date))
      }
      return visits
    }
  }

  public static func historyCount(profile: URL) throws -> Int {
    try ImportFileAccess.withDatabaseCopy(of: profile.appendingPathComponent("history")) { db in
      // Pages with visits (what `history` brings).
      try Int.fetchOne(db, sql: """
        SELECT COUNT(DISTINCT history_items.ID) FROM visits JOIN history_items ON history_items.ID = visits.HISTORY_ITEM_ID
        WHERE history_items.URL LIKE 'http%'
        """) ?? 0
    }
  }

  /// "2025-02-01 10:11:12" (UTC, optional fraction), or seconds since 2001 / 1970.
  static func date(_ value: DatabaseValue) -> Date? {
    switch value.storage {
    case .string(let text):
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = TimeZone(identifier: "UTC")
      for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss.SSSZ", "yyyy-MM-dd'T'HH:mm:ssZ"] {
        formatter.dateFormat = format
        if let date = formatter.date(from: text) { return date }
      }
      return nil
    case .int64(let seconds): return seconds > 1_000_000_000 ? Date(timeIntervalSince1970: Double(seconds)) : Date(timeIntervalSinceReferenceDate: Double(seconds))
    case .double(let seconds): return seconds > 1_000_000_000 ? Date(timeIntervalSince1970: seconds) : Date(timeIntervalSinceReferenceDate: seconds)
    default: return nil
    }
  }

  // MARK: Bookmarks

  /// An entry's id as a lasting one for re-imports (`ImportedBookmarkNode`) only when it's a UUID: short numbers may be
  /// handed out again.
  static func lastingID(_ id: String) -> String? { UUID(uuidString: id) != nil ? id : nil }

  // lint: spelling-ok Orion's own file name
  /// `favourites.plist`: `{id: {id, parentId, title, type: "folder" | "bookmark", url, index}}` under managed roots.
  /// The "Favorites" / "Bookmarks Bar" root → bar; the rest → other.
  public static func bookmarks(profile: URL) throws -> ImportedBookmarks {
    // lint: spelling-ok Orion's own file name
    let data = try ImportFileAccess.readData(profile.appendingPathComponent("favourites.plist"))
    guard let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
      // lint: spelling-ok Orion's own file name
      throw BrowserImportError.unreadable("favourites.plist is not a property list")
    }
    struct Entry { var id: String; var parent: String?; var title: String; var type: String; var url: String?; var index: Int }
    let entries = root.compactMap { key, value -> Entry? in
      guard let object = value as? [String: Any] else { return nil }
      return Entry(id: object["id"] as? String ?? key, parent: object["parentId"] as? String, title: object["title"] as? String ?? "",
                   type: object["type"] as? String ?? "", url: object["url"] as? String, index: object["index"] as? Int ?? 0)
    }
    let children = Dictionary(grouping: entries.filter { $0.parent != nil }, by: { $0.parent! })
      .mapValues { $0.sorted { ($0.index, $0.id) < ($1.index, $1.id) } }
    func node(_ entry: Entry, depth: Int) -> ImportedBookmarkNode? {
      if entry.type == "folder" {
        guard depth < 64 else { return nil }
        return .folder(title: entry.title, children: (children[entry.id] ?? []).compactMap { node($0, depth: depth + 1) }, id: lastingID(entry.id))
      }
      guard let url = entry.url else { return nil }
      return .bookmark(title: entry.title, url: url, id: lastingID(entry.id))
    }
    var bar: [ImportedBookmarkNode] = []
    var other: [ImportedBookmarkNode] = []
    let topLevel = entries.filter { $0.parent == nil }
    for top in topLevel {
      for container in children[top.id] ?? [] {
        let nodes = container.type == "folder" ? (children[container.id] ?? []).compactMap { node($0, depth: 1) } : [node(container, depth: 1)].compactMap { $0 }
        // lint: spelling-ok Orion's own folder name
        if ["Favorites", "Favourites", "Bookmarks Bar"].contains(container.title) { bar += nodes } else { other += nodes }
      }
    }
    return ImportedBookmarks(bar: bar, other: other)
  }

  // MARK: Session

  /// `browser_state.plist`: one list of tabs per (non-private) window, pinned flagged.
  public static func session(profile: URL) throws -> [[(url: String, title: String, pinned: Bool)]] {
    let data = try ImportFileAccess.readData(profile.appendingPathComponent("browser_state.plist"))
    guard let windows = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [[String: Any]] else {
      throw BrowserImportError.unreadable("browser_state.plist is not a list of windows")
    }
    return windows.filter { $0["isPrivate"] as? Bool != true }.map { window in
      (window["tabStates"] as? [[String: Any]] ?? []).compactMap { tab in
        guard let url = tab["url"] as? String else { return nil }
        return (url, tab["title"] as? String ?? "", tab["isPinned"] as? Bool ?? false)
      }
    }
  }
}
