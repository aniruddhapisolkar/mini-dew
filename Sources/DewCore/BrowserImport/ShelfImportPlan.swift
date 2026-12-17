import Foundation

/// Another browser's bookmarks as Shelves rows (`BrowserImportApplier.shelveBookmarks`), worked out before any is added so
/// 20,000 go in at once (`BrowserLibrary.addShelfItems`). Re-importing adds nothing twice, by the browser's own id first
/// (`ShelfItem.sourceID`): a page whose id is anywhere on Shelves is skipped (moved ones don't come
/// back), and a folder whose id is there takes its new pages wherever it is and whatever it's called now. Without one,
/// a shelf is matched by name, a folder by its path inside it (names ignoring case), and a page already in that folder
/// (`ShelfItem.addressKey`) is skipped. Pages taken off Shelves come back (no list of removed ids is kept). Folders deeper than `ShelfItem.maxFolderDepth` aren't made: their pages go in the deepest folder kept. A
/// folder with no page Dew can open (empty, or only bookmarklets) makes no shelf or folder.
@MainActor
struct ShelfImportPlan {
  /// The rows to add, folders before what's in them.
  private(set) var items: [ShelfItem] = []
  private(set) var pages = 0
  private(set) var shelves = 0

  private let library: BrowserLibrary
  private let source: String?
  private let now: Date
  private static let topLevel = ""
  /// For each folder seen (`topLevel` for the shelves): its folders by lowercased name, its pages' address keys, and its
  /// last sort key, from Shelves as they are plus what's planned.
  private var folders: [String: [String: String]] = [:]
  private var addresses: [String: Set<String>] = [:]
  private var lastKey: [String: Double] = [:]
  /// Rows by their browser id, on Shelves (read once, at the first id met) and planned; with a planned folder's depth.
  private var bySourceID: [String: (id: String, isFolder: Bool)]?
  private var plannedDepth: [String: Int] = [:]

  init(library: BrowserLibrary, source: String?, now: Date) {
    self.library = library
    self.source = source
    self.now = now
  }

  /// A shelf named `title` (the one there already, else a new one at the end) with `children` added in order; none when
  /// they hold no page Dew can open, unless `keepEmpty` (a tag the person made, `TagShelves`).
  mutating func shelf(named title: String, icon: String?, children: [ImportedBookmarkNode], sourceID: String? = nil, keepEmpty: Bool = false) {
    let children = Self.openable(children)
    guard !children.isEmpty || keepEmpty else { return }
    if let known = knownFolder(sourceID) {
      fill(known.id, with: children, depth: known.depth)
      return
    }
    let id = folder(named: title, in: nil, icon: icon ?? ShelfItem.defaultShelfIcon, sourceID: sourceID)
    fill(id, with: children, depth: 0)
  }

  /// `nodes` without the bookmarks Dew can't open (`BrowserImporter.isImportableURL`) and the folders left empty.
  static func openable(_ nodes: [ImportedBookmarkNode]) -> [ImportedBookmarkNode] {
    nodes.compactMap { node in
      switch node {
      case let .bookmark(_, url, _, _):
        return BrowserImporter.isImportableURL(url) && URL(string: url) != nil ? node : nil
      case let .folder(title, children, id):
        let kept = openable(children)
        return kept.isEmpty ? nil : .folder(title: title, children: kept, id: id)
      }
    }
  }

  /// Pages to the end of Unsorted, newest first, each keeping when it was added (so an old one shows faded).
  mutating func unsorted(_ bookmarks: [ImportedBookmarkNode.Bookmark]) {
    let sorted = bookmarks.enumerated().sorted { a, b in
      let (x, y) = (a.element.added ?? now, b.element.added ?? now)
      return x != y ? x > y : a.offset < b.offset
    }.map(\.element)
    guard !sorted.isEmpty else { return }
    if library.unsortedShelf == nil {
      items.append(ShelfItem(id: ShelfItem.unsortedID, parentID: nil, sortKey: 0, kind: .folder, title: ShelfItem.unsortedTitle,
                             icon: ShelfItem.unsortedIcon, addedAt: now))
    }
    for bookmark in sorted { page(bookmark.title, bookmark.url, added: bookmark.added, sourceID: bookmark.id, in: ShelfItem.unsortedID) }
  }

  private mutating func fill(_ folderID: String, with nodes: [ImportedBookmarkNode], depth: Int) {
    for node in nodes {
      switch node {
      case let .bookmark(title, url, added, id):
        page(title, url, added: added, sourceID: id, in: folderID)
      case let .folder(title, children, id):
        if let known = knownFolder(id) {
          fill(known.id, with: children, depth: known.depth)
        } else if depth + 1 > ShelfItem.maxFolderDepth {
          fill(folderID, with: children, depth: depth)
        } else {
          fill(folder(named: title, in: folderID, sourceID: id), with: children, depth: depth + 1)
        }
      }
    }
  }

  /// The row with browser id `sourceID`, on Shelves or planned (the index is read from Shelves at the first id).
  private mutating func known(_ sourceID: String?) -> (id: String, isFolder: Bool)? {
    guard let sourceID else { return nil }
    if bySourceID == nil {
      var index: [String: (id: String, isFolder: Bool)] = [:]
      for item in library.shelfItems.values { if let key = item.sourceID { index[key] = (item.id, item.kind == .folder) } }
      bySourceID = index
    }
    return bySourceID?[sourceID]
  }

  /// The folder with browser id `sourceID`, wherever it is now, and how deep.
  private mutating func knownFolder(_ sourceID: String?) -> (id: String, depth: Int)? {
    guard let row = known(sourceID), row.isFolder else { return nil }
    return (row.id, plannedDepth[row.id] ?? library.shelfDepth(of: row.id))
  }

  /// Reads a folder's rows on Shelves the first time it's met.
  private mutating func load(_ folderID: String?) {
    let key = folderID ?? Self.topLevel
    guard folders[key] == nil else { return }
    var names: [String: String] = [:]
    var keys = Set<String>()
    let children = library.shelfChildren(of: folderID)
    for child in children {
      if child.kind == .folder {
        guard !child.isUnsorted else { continue }
        let name = BrowserLibrary.folderName(child).lowercased()
        if names[name] == nil { names[name] = child.id }
      } else if let url = child.url {
        keys.insert(ShelfItem.addressKey(url))
      }
    }
    folders[key] = names
    addresses[key] = keys
    if let last = children.filter({ !$0.isUnsorted }).last?.sortKey { lastKey[key] = last }
  }

  private mutating func nextKey(in folderID: String?) -> Double {
    let key = folderID ?? Self.topLevel
    let next = SortKey.between(lastKey[key], nil) ?? 0
    lastKey[key] = next
    return next
  }

  /// The folder (a shelf, for a nil parent) named `title` in `parentID`: the one there, else a new one at its end.
  private mutating func folder(named title: String, in parentID: String?, icon: String? = nil, sourceID: String? = nil) -> String {
    load(parentID)
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let name = trimmed.isEmpty ? "Untitled" : trimmed
    let key = parentID ?? Self.topLevel
    if let id = folders[key]?[name.lowercased()] { return id }
    let folder = ShelfItem(parentID: parentID, sortKey: nextKey(in: parentID), kind: .folder, title: name,
                           icon: parentID == nil ? icon : nil, addedAt: now, source: source, sourceID: sourceID)
    items.append(folder)
    plannedDepth[folder.id] = parentID.map { (plannedDepth[$0] ?? library.shelfDepth(of: $0)) + 1 } ?? 0
    if let sourceID { _ = known(sourceID); bySourceID?[sourceID] = (folder.id, true) }
    folders[key]?[name.lowercased()] = folder.id
    // A new folder has nothing in it yet.
    folders[folder.id] = [:]
    addresses[folder.id] = []
    if parentID == nil { shelves += 1 }
    return folder.id
  }

  private mutating func page(_ title: String, _ address: String, added: Date?, sourceID: String?, in folderID: String) {
    guard BrowserImporter.isImportableURL(address), let url = URL(string: address) else { return }
    // On Shelves already by its id, wherever it was moved to.
    guard known(sourceID) == nil else { return }
    load(folderID)
    guard addresses[folderID]?.insert(ShelfItem.addressKey(url)).inserted == true else { return }
    let page = ShelfItem(parentID: folderID, sortKey: nextKey(in: folderID), kind: .page, title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                         url: url, addedAt: added ?? now, source: source, sourceID: sourceID)
    items.append(page)
    if let sourceID { bySourceID?[sourceID] = (page.id, false) }
    pages += 1
  }
}
