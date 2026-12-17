import Foundation
import GRDB

/// Tags become shelves. Each tag is a shelf of its name with its pages, a
/// page with several tags on each of their shelves; nothing goes to Unsorted, so nothing fades. The tag's color becomes
/// the shelf's icon, a dot of that color.
///
/// What's on Shelves already counts. A shelf of the tag's name, made by hand or by an import into Shelves, takes the
/// pages it doesn't have anywhere inside it yet (names ignoring case, as an import matches). An
/// older import gave a page one tag per folder it was in (Bar › Work › Projects: "Work" and "Projects"), and a re-import
/// since made Work a shelf with a Projects folder: a page already in a folder of the tag's name, anywhere on Shelves,
/// isn't added again, and a tag whose pages all are makes no shelf.
///
/// An older import also gave every bookmark a tag of the browser's name ("chrome", any case). That tag makes no shelf of
/// every bookmark: only its pages no other tag files go to a shelf named after the browser ("Chrome"), one such shelf
/// per page (a page in Chrome's and Safari's bookmarks, tagged with both, goes to the first in the tags' order), and not
/// a page already on Shelves (a re-import into Shelves put it on Bar or Other). Folder and profile tags can't be told
/// apart from the person's own (imports merged them by name), so they become shelves like any tag.
///
/// A page given its own title (SigmaOS's custom title, an older import's short bookmark name) keeps it on its shelf row,
/// marked `ShelfItem.keepsTitle`, so a visit puts it back on the tab as a tag did.
///
/// Run once per Mac at the first launch with it (`settle`, `AppStateKey.didShelveTags`), and by the SigmaOS import for the
/// tags it brings. Running it again adds nothing: a shelf is found by its tag's id (`ShelfItem.sourceID`, "tag:<id>") or
/// name, a page by its address in it.
public enum TagShelves {
  public struct Tag: Sendable, Equatable {
    public var id: String
    public var name: String
    /// Old tag color name: red, orange, yellow, green, teal, blue, purple, pink, quick.
    public var color: String
    public var sortKey: Double
    public init(id: String, name: String, color: String, sortKey: Double) {
      self.id = id; self.name = name; self.color = color; self.sortKey = sortKey
    }
  }

  /// A tagged page: its address, the title it's known by (its custom one first) and when it was last open.
  public struct Page: Sendable, Equatable {
    public var url: String
    public var title: String
    /// `title` is one the person gave it (`HistoryItemRecord.overriddenTitle`).
    public var keepsTitle: Bool
    public var lastVisit: Date?
    /// Its tags' ids, in its order.
    public var tagIDs: [String]
    public init(url: String, title: String, keepsTitle: Bool = false, lastVisit: Date? = nil, tagIDs: [String]) {
      self.url = url; self.title = title; self.keepsTitle = keepsTitle; self.lastVisit = lastVisit; self.tagIDs = tagIDs
    }
  }

  public struct Source: Sendable, Equatable {
    public var tags: [Tag]
    public var pages: [Page]
    public init(tags: [Tag] = [], pages: [Page] = []) { self.tags = tags; self.pages = pages }
    public var isEmpty: Bool { tags.isEmpty }
  }

  /// The tags in the history database (`tag`, `historyItemTag`): every tag in its order, and every tagged page.
  public static func read(in db: Database) throws -> Source {
    let tags = try TagRecord.order(Column("sortKey")).fetchAll(db)
      .map { Tag(id: $0.id, name: $0.name, color: $0.color, sortKey: $0.sortKey) }
    guard !tags.isEmpty else { return Source() }
    var tagIDsByItem: [Int64: [String]] = [:]
    for link in try HistoryItemTagRecord.fetchAll(db) { tagIDsByItem[link.itemId, default: []].append(link.tagId) }
    let items = try HistoryItemRecord.fetchAll(db, sql: "SELECT * FROM historyItem WHERE id IN (SELECT itemId FROM historyItemTag)")
    let pages = items.compactMap { item -> Page? in
      guard let id = item.id, let tagIDs = tagIDsByItem[id] else { return nil }
      return Page(url: item.url, title: item.overriddenTitle ?? item.title ?? "", keepsTitle: item.overriddenTitle != nil,
                  lastVisit: item.lastVisitAt, tagIDs: tagIDs)
    }
    return Source(tags: tags, pages: pages.sorted { $0.url < $1.url })
  }

  /// The shelf icon for an old tag color: a dot of it.
  public static func icon(forColor color: String) -> String {
    switch color {
    case "red": return "🔴"
    case "orange": return "🟠"
    case "yellow": return "🟡"
    case "green": return "🟢"
    case "teal": return "🩵"
    case "purple": return "🟣"
    case "pink": return "🩷"
    case "quick": return "⚪️"
    default: return "🔵"
    }
  }

  /// The browser an older import named its bookmarks' tag after ("chrome" for Chrome, in any case: the importer reused a
  /// tag of that name ignoring case), if `name` is one. Never SigmaOS: no import tagged bookmarks with its name, so a
  /// "SigmaOS" tag is a person's own. Nor a channel or fork (`ImportBrowser.base`): they came after tagging stopped, so
  /// a "Chromium" or "Waterfox" tag is a person's own too.
  public static func importBrowser(taggedAs name: String) -> ImportBrowser? {
    let name = name.trimmingCharacters(in: .whitespaces)
    return ImportBrowser.allCases.first {
      $0.family != .sigmaOS && $0.base == $0 && $0.displayName.caseInsensitiveCompare(name) == .orderedSame
    }
  }

  /// The tag's shelf id on a re-run (`ShelfItem.sourceID`).
  static func sourceID(tag id: String) -> String { "tag:\(id.uppercased())" }

  /// Once per Mac (`AppStateKey.didShelveTags`): this Mac's tags onto Shelves, saved, then marked done. The mark is
  /// written only once the save went through: a failed write leaves it unmarked, to run again at the
  /// next launch, which adds nothing twice. Until it's marked, history keeps tagged pages through a clear
  /// (`HistoryStore.clear`), so their tags are still there to move. Returns whether it's marked done.
  ///
  /// The move goes in slices of about 1,000 pages, letting the main actor go between them, and its rows are written by
  /// the session's writer off the main actor; it's marked done once every row it made reads back from the database
  /// (20,000 tagged bookmarks in one go held the main actor for about 0.7 s in Debug).
  ///
  /// The read-back checks only the rows still on Shelves: one the person took off meanwhile (a
  /// migrated shelf deleted, a copy a pick removed) isn't saved, and requiring it would leave the move unmarked, to put
  /// it back at the next launch. `afterMoving` runs between the move and the check (tests).
  @MainActor
  @discardableResult
  public static func settle(history: HistoryStore, library: BrowserLibrary, session: SessionStore,
                            afterMoving: @MainActor () -> Void = {}) async -> Bool {
    guard session.readAppState(AppStateKey.didShelveTags) == nil else { return true }
    guard let source = try? await history.tagShelfSource() else { return false }
    if !source.isEmpty {
      let moved = await library.shelveTagsInSlices(source)
      afterMoving()
      await session.waitForWrites()
      guard await session.hasBookmarkRows(moved.ids.filter { library.shelfItems[$0] != nil }) else { return false }
    }
    session.writeAppState(AppStateKey.didShelveTags, "1")
    return session.readAppState(AppStateKey.didShelveTags) != nil
  }

  /// One step of the move (`BrowserLibrary.shelveTagSlice`): up to `sliceSize` pages of one tag, onto its shelf.
  struct Slice {
    var name: String
    var icon: String
    var sourceID: String
    /// The tag's first slice, not a browser's tag: its shelf is still made when it has no page Dew can open (a tag that never
    /// had pages, or only bookmarklets). A browser's tag with nothing left makes none.
    var keepEmpty: Bool
    var pages: [Page]
    var tagID: String
  }

  static let sliceSize = 1_000
}

extension HistoryStore {
  /// This Mac's tags, for `BrowserLibrary.shelveTags`.
  public func tagShelfSource() throws -> TagShelves.Source {
    try database.writer.read { db in try TagShelves.read(in: db) }
  }
}

extension BrowserLibrary {
  /// Puts `source`'s tags on Shelves (`TagShelves`), slice by slice without a break (tests, the SigmaOS import). Returns
  /// how many pages were added, and on how many shelves (new or already there).
  @discardableResult
  public func shelveTags(_ source: TagShelves.Source, now: Date = Date()) -> (pages: Int, shelves: Int) {
    var pages = 0
    var tags = Set<String>()
    for slice in tagShelfSlices(source) {
      let added = shelveTagSlice(slice, now: now)
      pages += added.filter(\.isPage).count
      if !added.isEmpty { tags.insert(slice.tagID) }
    }
    return (pages, tags.count)
  }

  /// The same, letting the main actor go between slices (`TagShelves.settle`). Returns the rows it made, and how long the
  /// longest slice held the main actor.
  public func shelveTagsInSlices(_ source: TagShelves.Source, now: Date = Date()) async -> (ids: [String], longestSlice: TimeInterval) {
    var ids: [String] = []
    var longest: TimeInterval = 0
    let start = Date()
    let slices = tagShelfSlices(source)
    longest = Date().timeIntervalSince(start)
    for slice in slices {
      let begin = Date()
      ids += shelveTagSlice(slice, now: now).map(\.id)
      longest = max(longest, Date().timeIntervalSince(begin))
      await Task.yield()
    }
    return (ids, longest)
  }

  /// The move's steps, in the tags' order (`TagShelves`): which pages each tag's shelf takes, in slices.
  func tagShelfSlices(_ source: TagShelves.Source) -> [TagShelves.Slice] {
    guard !source.isEmpty else { return [] }
    let tags = source.tags.sorted { $0.sortKey < $1.sortKey }
    let browserTags = Set(tags.filter { TagShelves.importBrowser(taggedAs: $0.name) != nil }.map { $0.id.uppercased() })
    let order = Dictionary(tags.enumerated().map { ($1.id.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
    var pagesByTag: [String: [TagShelves.Page]] = [:]
    for page in source.pages {
      let ids = Set(page.tagIDs.map { $0.uppercased() })
      if ids.isSubset(of: browserTags) {
        // Loose (only browser tags): on one browser shelf, the first in the tags' order.
        if let first = ids.min(by: { (order[$0] ?? .max) < (order[$1] ?? .max) }) { pagesByTag[first, default: []].append(page) }
      } else {
        for id in ids where !browserTags.contains(id) { pagesByTag[id, default: []].append(page) }
      }
    }
    // Pages under each folder name (lowercased) on Shelves now, at any depth: a tag's page already in a folder of its name
    // isn't added again.
    let underName = shelfPagesUnderFolderNames()
    var slices: [TagShelves.Slice] = []
    for tag in tags {
      let id = tag.id.uppercased()
      let tagged = pagesByTag[id] ?? []
      var name = tag.name
      var pages: [TagShelves.Page]
      let isBrowserTag = browserTags.contains(id)
      if isBrowserTag, let browser = TagShelves.importBrowser(taggedAs: tag.name) {
        name = browser.displayName
        pages = tagged.filter { page in !(URL(string: page.url).map(isShelved) ?? false) }
        guard !pages.isEmpty else { continue }
      } else {
        let there = underName[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? []
        pages = tagged.filter { page in !(URL(string: page.url).map { there.contains(ShelfItem.addressKey($0)) } ?? false) }
        // Every page in a folder of its name already: nothing to make. A tag that never had pages still names a shelf the
        // person meant to have.
        if pages.isEmpty, !tagged.isEmpty { continue }
      }
      let icon = TagShelves.icon(forColor: tag.color), sourceID = TagShelves.sourceID(tag: tag.id)
      var start = 0
      repeat {
        let chunk = Array(pages[start..<min(start + TagShelves.sliceSize, pages.count)])
        slices.append(TagShelves.Slice(name: name, icon: icon, sourceID: sourceID, keepEmpty: start == 0 && !isBrowserTag, pages: chunk,
                                       tagID: id))
        start += TagShelves.sliceSize
      } while start < pages.count
    }
    return slices
  }

  /// One slice onto its shelf, in one change: a shelf of its tag's id or name (made when there's none), the pages it
  /// doesn't have in it. Returns the rows added.
  @discardableResult
  func shelveTagSlice(_ slice: TagShelves.Slice, now: Date) -> [ShelfItem] {
    var plan = ShelfImportPlan(library: self, source: nil, now: now)
    let children = slice.pages.map { page in
      ImportedBookmarkNode.bookmark(title: page.title, url: page.url, added: page.lastVisit ?? now, id: nil)
    }
    plan.shelf(named: slice.name, icon: slice.icon, children: children, sourceID: slice.sourceID, keepEmpty: slice.keepEmpty)
    var items = plan.items
    let kept = Set(slice.pages.filter(\.keepsTitle).compactMap { URL(string: $0.url).map(ShelfItem.addressKey) })
    if !kept.isEmpty {
      for i in items.indices where items[i].isPage {
        if let url = items[i].url, kept.contains(ShelfItem.addressKey(url)) { items[i].keepsTitle = true }
      }
    }
    addShelfItems(items)
    return items
  }

  /// For each folder name on Shelves (a shelf's or a folder's, lowercased; Unsorted left out), the address keys of the
  /// pages anywhere under it.
  func shelfPagesUnderFolderNames() -> [String: Set<String>] {
    var result: [String: Set<String>] = [:]
    for page in shelfItems.values where page.isPage {
      guard let url = page.url else { continue }
      let key = ShelfItem.addressKey(url)
      var parent = page.parentID.flatMap { shelfItems[$0] }
      var depth = 0
      while let folder = parent, depth <= ShelfItem.maxDepth {
        if folder.kind == .folder, !folder.isUnsorted {
          result[Self.folderName(folder).trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), default: []].insert(key)
        }
        parent = folder.parentID.flatMap { shelfItems[$0] }
        depth += 1
      }
    }
    return result
  }
}
