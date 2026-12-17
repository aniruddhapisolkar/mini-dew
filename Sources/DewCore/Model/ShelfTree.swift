import Foundation

/// Shelves' rows as one value, with each folder's children in order: the walks over the tree (a card's sections, every
/// page in the cards' order, the picker's places). `BrowserLibrary` reads them from its own rows and kept index; Lazy
/// Search makes them from a copy off the main actor (`LazySearchIndexCache.prewarmShelves`), so a change among 20,000
/// bookmarks doesn't walk them on the main thread.
struct ShelfTree: Sendable {
  static let topLevel = ""

  let items: [String: ShelfItem]
  /// Children by parent id (`topLevel` for the shelves), in order.
  let children: [String: [ShelfItem]]

  init(items: [String: ShelfItem], children: [String: [ShelfItem]]? = nil) {
    self.items = items
    self.children = children ?? Self.index(items)
  }

  static func index(_ items: [String: ShelfItem]) -> [String: [ShelfItem]] {
    var index: [String: [ShelfItem]] = [:]
    for item in items.values { index[item.parentID ?? topLevel, default: []].append(item) }
    for key in index.keys { index[key]?.sort(by: order) }
    return index
  }

  static func order(_ a: ShelfItem, _ b: ShelfItem) -> Bool { (a.sortKey, a.id) < (b.sortKey, b.id) }

  static func folderName(_ folder: ShelfItem) -> String {
    let name = folder.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? "Untitled" : name
  }

  func childrenOf(_ id: String?) -> [ShelfItem] { children[id ?? Self.topLevel] ?? [] }

  /// The shelves after Unsorted, in order.
  var shelves: [ShelfItem] { childrenOf(nil).filter { $0.isShelf && !$0.isUnsorted } }

  /// Unsorted's pages, newest first.
  var unsortedPages: [ShelfItem] { childrenOf(ShelfItem.unsortedID).filter(\.isPage) }

  /// A shelf card's rows: its loose pages, then each folder with pages of its own under a divider, in tree order.
  func sections(_ shelfID: String) -> [ShelfSection] {
    var sections: [ShelfSection] = []
    let loose = childrenOf(shelfID).filter(\.isPage)
    if !loose.isEmpty { sections.append(ShelfSection(id: shelfID, path: [], pages: loose)) }
    func walk(_ folder: ShelfItem, path: [String], depth: Int) {
      guard depth < ShelfItem.maxDepth else { return }
      let path = path + [Self.folderName(folder)]
      let children = childrenOf(folder.id)
      let pages = children.filter(\.isPage)
      if !pages.isEmpty { sections.append(ShelfSection(id: folder.id, path: path, pages: pages)) }
      for sub in children where sub.kind == .folder { walk(sub, path: path, depth: depth + 1) }
    }
    for folder in childrenOf(shelfID) where folder.kind == .folder { walk(folder, path: [], depth: 0) }
    return sections
  }

  /// Every page in the cards' order: Unsorted's (newest first), then each shelf's sections.
  var pagesInOrder: [ShelvedPage] {
    var pages: [ShelvedPage] = []
    let unsorted = [ShelfItem.unsortedTitle]
    for page in unsortedPages { pages.append(ShelvedPage(page: page, path: unsorted, placeIDs: [ShelfItem.unsortedID])) }
    for shelf in shelves {
      let shelfName = Self.folderName(shelf)
      for section in sections(shelf.id) {
        var ids: [String] = []
        var current = items[section.id]
        while let item = current, ids.count <= ShelfItem.maxDepth {
          ids.insert(item.id, at: 0)
          current = item.parentID.flatMap { items[$0] }
        }
        for page in section.pages { pages.append(ShelvedPage(page: page, path: [shelfName] + section.path, placeIDs: ids)) }
      }
    }
    return pages
  }

  /// Where the shelf picker can put a page: Unsorted, then each shelf followed by its folders, as paths.
  var places: [ShelfPlace] {
    var places = [ShelfPlace(id: ShelfItem.unsortedID, path: ShelfItem.unsortedTitle, icon: ShelfItem.unsortedIcon, isShelf: true)]
    for shelf in shelves {
      let icon = shelf.icon ?? ShelfItem.defaultShelfIcon
      places.append(ShelfPlace(id: shelf.id, path: Self.folderName(shelf), icon: icon, isShelf: true))
      func walk(_ folderID: String, path: [String], depth: Int) {
        guard depth < ShelfItem.maxDepth else { return }
        for folder in childrenOf(folderID) where folder.kind == .folder {
          let path = path + [Self.folderName(folder)]
          places.append(ShelfPlace(id: folder.id, path: path.joined(separator: ShelfSection.pathSeparator), icon: icon, isShelf: false,
                                   name: Self.folderName(folder), parentID: folderID))
          walk(folder.id, path: path, depth: depth + 1)
        }
      }
      walk(shelf.id, path: [Self.folderName(shelf)], depth: 0)
    }
    return places
  }
}
