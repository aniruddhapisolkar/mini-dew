import Foundation

/// Shelves in the library (`ShelfItem`). Every change goes through these, so each is logged
/// (`ModelChangeLog.touchBookmark`) and written with the next flush.
extension BrowserLibrary {
  private static let topLevel = ShelfTree.topLevel

  /// Children by parent id (`topLevel` for the shelves), in order. Built when first asked for; changes keep it up to date
  /// (`storeShelfItem`), so a save among 20k bookmarks doesn't sort them all again.
  private var shelfIndex: [String: [ShelfItem]] {
    // Read through `shelfItems` every time: a view showing the index then follows its changes (the cache isn't observed).
    _ = shelfItems.isEmpty
    if let shelfIndexCache { return shelfIndexCache }
    let index = ShelfTree.index(shelfItems)
    shelfIndexCache = index
    return index
  }

  nonisolated static func shelfOrder(_ a: ShelfItem, _ b: ShelfItem) -> Bool { ShelfTree.order(a, b) }

  // MARK: Reading

  public func shelfItem(_ id: String) -> ShelfItem? { shelfItems[id] }

  /// A folder's (or, for nil, the top level's) items, in order.
  public func shelfChildren(of id: String?) -> [ShelfItem] { shelfIndex[id ?? Self.topLevel] ?? [] }

  /// Unsorted, once something was saved there.
  public var unsortedShelf: ShelfItem? { shelfItems[ShelfItem.unsortedID] }

  /// The shelves after Unsorted, in order.
  public var shelves: [ShelfItem] { shelfTree.shelves }

  /// Unsorted's pages, newest first.
  public var unsortedPages: [ShelfItem] { shelfTree.unsortedPages }

  /// Shelves as one value, for the walks over the tree (`ShelfTree`).
  var shelfTree: ShelfTree { ShelfTree(items: shelfItems, children: shelfIndex) }

  /// The shelf `id` is on (itself for a shelf).
  public func shelf(containing id: String) -> ShelfItem? {
    var current = shelfItems[id]
    var steps = 0
    while let item = current, let parent = item.parentID, steps <= ShelfItem.maxDepth {
      current = shelfItems[parent]
      steps += 1
    }
    return current?.isShelf == true ? current : nil
  }

  /// Page ids by address. Like `shelfIndex`, read through `shelfItems` so views follow it.
  private var shelfAddressIndex: [String: [String]] {
    _ = shelfItems.isEmpty
    if let shelfAddressCache { return shelfAddressCache }
    var index: [String: [String]] = [:]
    for item in shelfItems.values where item.isPage { if let url = item.url { index[ShelfItem.addressKey(url), default: []].append(item.id) } }
    shelfAddressCache = index
    return index
  }

  /// The pages anywhere on Shelves with `url`'s address (`ShelfItem.addressKey`), Unsorted's first.
  public func shelvedPages(for url: URL) -> [ShelfItem] {
    (shelfAddressIndex[ShelfItem.addressKey(url)] ?? []).compactMap { shelfItems[$0] }
      .sorted { ($0.parentID == ShelfItem.unsortedID ? 0 : 1, $0.sortKey, $0.id) < ($1.parentID == ShelfItem.unsortedID ? 0 : 1, $1.sortKey, $1.id) }
  }

  public func isShelved(_ url: URL) -> Bool { !shelvedPages(for: url).isEmpty }

  /// Every page on a shelf, its folders' included.
  public func shelfPageCount(_ shelfID: String) -> Int {
    shelfChildren(of: shelfID).reduce(0) { $0 + ($1.isPage ? 1 : shelfPageCount($1.id)) }
  }

  /// A shelf card's rows: its loose pages, then each folder with pages of its own under a divider, in tree order
  /// (`ShelfSection`).
  public func shelfSections(_ shelfID: String) -> [ShelfSection] { shelfTree.sections(shelfID) }

  nonisolated static func folderName(_ folder: ShelfItem) -> String { ShelfTree.folderName(folder) }

  /// Every page on Shelves in the cards' order: Unsorted's (newest first), then each shelf's sections. A walk over the
  /// tree each time: Lazy Search keeps what it builds from it by `shelvesVersion`, and walks a copy off the main actor
  /// (`LazySearchIndexCache.prewarmShelves`).
  public var shelvedPagesInOrder: [ShelvedPage] { shelfTree.pagesInOrder }

  /// Where the shelf picker can put a page: Unsorted, then each shelf followed by its folders, as paths.
  public var shelfPlaces: [ShelfPlace] { shelfTree.places }

  /// A shelf's pages for "Open" (`BrowserActions.openShelf`): its name and icon, and each page with the folders it's in
  /// below the shelf (its loose pages none).
  public func shelfOpenSource(_ shelfID: String) -> ImportedSessionWorkspace? {
    guard let shelf = shelfItems[shelfID], shelf.isShelf else { return nil }
    let tabs = shelfSections(shelfID).flatMap { section in
      section.pages.compactMap { page in page.url.map { ImportedSessionTab(url: $0, title: page.displayTitle, folders: section.path) } }
    }
    let title = shelf.isUnsorted ? ShelfItem.unsortedTitle : Self.folderName(shelf)
    return ImportedSessionWorkspace(title: title, icon: shelf.icon ?? ShelfItem.defaultShelfIcon, tabs: tabs)
  }

  /// Above this many pages, "Open" asks first.
  public nonisolated static let shelfOpenConfirmLimit = 50

  // MARK: Changes

  private func put(_ item: ShelfItem) {
    storeShelfItem(item, id: item.id)
    changeLog.touchBookmark(item.id)
  }

  /// Sets (or, for nil, takes out) one item, and moves it in the indexes there are.
  private func storeShelfItem(_ item: ShelfItem?, id: String) {
    let old = shelfItems[id]
    shelfItems[id] = item
    shelvesChanged()
    if var addresses = shelfAddressCache {
      shelfAddressCache = nil  // the one copy, mutated in place
      if let url = old?.url, old?.isPage == true { addresses[ShelfItem.addressKey(url)]?.removeAll { $0 == id } }
      if let item, item.isPage, let url = item.url { addresses[ShelfItem.addressKey(url), default: []].append(id) }
      shelfAddressCache = addresses
    }
    guard var index = shelfIndexCache else { return }
    shelfIndexCache = nil  // the one copy, mutated in place
    if let old { index[old.parentID ?? Self.topLevel]?.removeAll { $0.id == id } }
    if let item {
      let key = item.parentID ?? Self.topLevel
      var siblings = index.removeValue(forKey: key) ?? []
      siblings.insert(item, at: siblings.firstIndex { Self.shelfOrder(item, $0) } ?? siblings.count)
      index[key] = siblings
    }
    shelfIndexCache = index
  }

  /// One more change to Shelves: a new version, and `onShelvesChange` once this run loop turn is done.
  private func shelvesChanged() {
    shelvesVersion &+= 1
    guard onShelvesChange != nil, !shelvesChangePending else { return }
    shelvesChangePending = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.shelvesChangePending = false
      self.onShelvesChange?()
    }
  }

  /// Many rows at once (an import, `ShelfImportPlan`; Undo of a delete): set where they say, each logged to be saved.
  public func addShelfItems(_ items: [ShelfItem]) {
    guard !items.isEmpty else { return }
    storeShelfItems(removing: [], setting: items)
    for item in items { changeLog.touchBookmark(item.id) }
  }

  /// Many changes in one: the rows change in one assignment (one observation, one version), and the indexes, when
  /// built, are updated once per folder and address touched rather than row by row (deleting a 5,000-page shelf one
  /// row at a time would cost O(n²)). Logs nothing: callers do.
  func storeShelfItems(removing removed: Set<String>, setting added: [ShelfItem]) {
    var all = shelfItems
    var olds: [ShelfItem] = []
    for id in removed { if let old = all.removeValue(forKey: id) { olds.append(old) } }
    for item in added { if let old = all.updateValue(item, forKey: item.id) { olds.append(old) } }
    shelfItems = all
    shelvesChanged()
    let moved = Set(olds.map(\.id))
    if var index = shelfIndexCache {
      shelfIndexCache = nil  // the one copy, mutated in place
      for parent in Set(olds.map { $0.parentID ?? Self.topLevel }) { index[parent]?.removeAll { moved.contains($0.id) } }
      for (parent, items) in Dictionary(grouping: added, by: { $0.parentID ?? Self.topLevel }) {
        var siblings = index.removeValue(forKey: parent) ?? []
        if items.count == 1, let item = items.first {
          siblings.insert(item, at: siblings.firstIndex { Self.shelfOrder(item, $0) } ?? siblings.count)
        } else {
          siblings += items
          siblings.sort(by: Self.shelfOrder)
        }
        index[parent] = siblings
      }
      shelfIndexCache = index
    }
    if var addresses = shelfAddressCache {
      shelfAddressCache = nil
      for old in olds where old.isPage { if let url = old.url { addresses[ShelfItem.addressKey(url)]?.removeAll { $0 == old.id } } }
      for item in added where item.isPage { if let url = item.url { addresses[ShelfItem.addressKey(url), default: []].append(item.id) } }
      shelfAddressCache = addresses
    }
  }

  @discardableResult
  private func ensureUnsorted(at date: Date) -> ShelfItem {
    if let unsorted = unsortedShelf { return unsorted }
    let unsorted = ShelfItem(id: ShelfItem.unsortedID, parentID: nil, sortKey: 0, kind: .folder, title: ShelfItem.unsortedTitle,
                             icon: ShelfItem.unsortedIcon, addedAt: date)
    put(unsorted)
    return unsorted
  }

  /// ⌘S: the page to the top of Unsorted. One already there moves to the top and starts aging again.
  @discardableResult
  public func saveToUnsorted(url: URL, title: String, at date: Date = Date()) -> ShelfItem {
    ensureUnsorted(at: date)
    let key = ShelfItem.addressKey(url)
    let top = SortKey.between(nil, unsortedPages.first?.sortKey) ?? 0
    if var existing = unsortedPages.first(where: { $0.url.map(ShelfItem.addressKey) == key }) {
      if unsortedPages.first?.id != existing.id { existing.sortKey = top }
      existing.addedAt = date
      if !title.isEmpty { existing.title = title }
      put(existing)
      return existing
    }
    let page = ShelfItem(parentID: ShelfItem.unsortedID, sortKey: top, kind: .page, title: title, url: url, addedAt: date)
    put(page)
    return page
  }

  /// A new shelf at the end.
  @discardableResult
  public func addShelf(title: String, icon: String? = nil, at date: Date = Date()) -> ShelfItem {
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let last = shelfChildren(of: nil).filter { !$0.isUnsorted }.last?.sortKey
    let shelf = ShelfItem(parentID: nil, sortKey: SortKey.between(last, nil) ?? 0, kind: .folder, title: name.isEmpty ? "Untitled" : name,
                          icon: icon ?? ShelfItem.defaultShelfIcon, addedAt: date)
    put(shelf)
    return shelf
  }

  /// A new folder at the end of `parentID` (a shelf or a folder); nil when that isn't one, is Unsorted (it keeps no
  /// folders), or the new one would be deeper than `ShelfItem.maxFolderDepth`.
  @discardableResult
  public func addShelfFolder(title: String, in parentID: String, at date: Date = Date()) -> ShelfItem? {
    guard let parent = shelfItems[parentID], parent.kind == .folder, !parent.isUnsorted, shelfDepth(of: parentID) < ShelfItem.maxFolderDepth
    else { return nil }
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let folder = ShelfItem(parentID: parentID, sortKey: SortKey.between(shelfChildren(of: parentID).last?.sortKey, nil) ?? 0, kind: .folder,
                           title: name.isEmpty ? "Untitled" : name, addedAt: date)
    put(folder)
    return folder
  }

  public func renameShelfItem(_ id: String, to title: String) {
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard var item = shelfItems[id], !item.isUnsorted, !name.isEmpty, item.title != name else { return }
    item.title = name
    put(item)
  }

  /// A page's name on Shelves (the pencil on a Shelves row, and Save page on a page renamed in the sidebar): every copy of
  /// the page takes it, so ⌥ copies never disagree, and a visit gives it back (`keepsTitle`). An empty name, or the page's
  /// own title (`ownTitle`, when known), gives the page its own title back: the copies show it and visits leave the page's
  /// title alone.
  public func renameShelfPage(url: URL, to title: String, ownTitle: String?) {
    let copies = shelvedPages(for: url)
    guard !copies.isEmpty else { return }
    let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let own = ownTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
    let known = own?.isEmpty == false ? own : nil
    let keeps = !name.isEmpty && name != known
    for var copy in copies {
      let newTitle = keeps ? name : (known ?? copy.title)
      guard copy.title != newTitle || copy.keepsTitle != keeps else { continue }
      copy.title = newTitle
      copy.keepsTitle = keeps
      put(copy)
    }
  }

  public func setShelfIcon(_ id: String, to icon: String) {
    guard var item = shelfItems[id], item.isShelf, !item.isUnsorted, item.icon != icon, !icon.isEmpty else { return }
    item.icon = icon
    put(item)
  }

  /// Puts the page with `url`'s address in folder `folderID` (Unsorted, a shelf or a folder): the copy already there
  /// stays, else the copy already on Shelves moves there (Unsorted's first), else a new one is made. To the top of
  /// Unsorted, to the end anywhere else. Nil when `folderID` isn't a folder.
  @discardableResult
  public func placePage(url: URL, title: String, in folderID: String, at date: Date = Date()) -> ShelfItem? {
    if folderID == ShelfItem.unsortedID { ensureUnsorted(at: date) }
    guard let folder = shelfItems[folderID], folder.kind == .folder else { return nil }
    let siblings = shelfChildren(of: folderID)
    let copies = shelvedPages(for: url)
    var page = copies.first { $0.parentID == folderID } ?? copies.first
      ?? ShelfItem(parentID: folderID, sortKey: 0, kind: .page, title: title, url: url, addedAt: date)
    if page.parentID == folderID, shelfItems[page.id] != nil { return page }
    page.parentID = folderID
    page.sortKey = (folderID == ShelfItem.unsortedID ? SortKey.between(nil, siblings.first?.sortKey) : SortKey.between(siblings.last?.sortKey, nil)) ?? 0
    // Into Unsorted it starts aging now; out of it, it stops (shelves don't fade) and keeps when it was first kept.
    if folderID == ShelfItem.unsortedID { page.addedAt = date }
    if page.title.isEmpty { page.title = title }
    put(page)
    return page
  }

  /// The shelf picker's pick (`ShelfPickerModalView`): the page goes to `folderID` and only there, its other copies taken
  /// off (a page tags had put on several shelves, one ⌥ added). Nil when `folderID` isn't a folder.
  @discardableResult
  public func movePage(url: URL, title: String, to folderID: String, at date: Date = Date()) -> ShelfItem? {
    guard var kept = placePage(url: url, title: title, in: folderID, at: date) else { return nil }
    let others = shelvedPages(for: url).filter { $0.id != kept.id }
    // A title the person gave the page (`keepsTitle`) stays with the copy kept, whichever copy that is (an ⌥ copy's
    // place can keep the unflagged one).
    if !kept.keepsTitle, let flagged = others.first(where: \.keepsTitle) {
      kept.keepsTitle = true
      kept.title = flagged.title
      put(kept)
    }
    if !others.isEmpty { removeShelfItems(others.map(\.id)) }
    return kept
  }

  /// What a pick changed, for its Undo (`movePages`): every copy of the pages as it was, and the rows the pick made.
  public struct ShelfMove: Sendable, Equatable {
    public var before: [ShelfItem] = []
    public var made: [String] = []
    /// Copies a pick took off Shelves (a page that was on several places): the picker says so, with Undo.
    public var removedCopies = 0
    /// The shelf the pick was made for ("New shelf: X"), which Undo takes away again when it's left empty.
    public var madeShelf: String?
  }

  /// The picker's pick for several pages at once (`movePage` each), with what Undo needs.
  @discardableResult
  public func movePages(_ pages: [(url: URL, title: String)], to folderID: String, madeShelf: Bool = false,
                        at date: Date = Date()) -> ShelfMove {
    var move = ShelfMove(madeShelf: madeShelf ? folderID : nil)
    var seen = Set<String>()
    for page in pages {
      for copy in shelvedPages(for: page.url) where seen.insert(copy.id).inserted { move.before.append(copy) }
    }
    let known = Set(move.before.map(\.id))
    for page in pages {
      if let kept = movePage(url: page.url, title: page.title, to: folderID, at: date), !known.contains(kept.id) { move.made.append(kept.id) }
    }
    move.removedCopies = move.before.filter { shelfItems[$0.id] == nil }.count
    return move
  }

  /// Undo of `movePages`: the rows it made go, every copy comes back as it was.
  public func undoMove(_ move: ShelfMove) {
    if !move.made.isEmpty { removeShelfItems(move.made) }
    addShelfItems(move.before)
    if let shelf = move.madeShelf, shelfItems[shelf] != nil, shelfChildren(of: shelf).isEmpty { removeShelfItems([shelf]) }
  }

  /// The picker's ⌥ pick ("Also here"): a copy of the page in `folderID` too, where it is staying as it is. Nothing new when
  /// one is there already. To the top of Unsorted (aging from now), to the end anywhere else, keeping the title it has
  /// on Shelves. Nil when `folderID` isn't a folder.
  @discardableResult
  public func alsoPlacePage(url: URL, title: String, in folderID: String, at date: Date = Date()) -> ShelfItem? {
    if folderID == ShelfItem.unsortedID { ensureUnsorted(at: date) }
    guard let folder = shelfItems[folderID], folder.kind == .folder else { return nil }
    let copies = shelvedPages(for: url)
    if let there = copies.first(where: { $0.parentID == folderID }) { return there }
    let siblings = shelfChildren(of: folderID)
    let isUnsorted = folderID == ShelfItem.unsortedID
    let sortKey = (isUnsorted ? SortKey.between(nil, siblings.first?.sortKey) : SortKey.between(siblings.last?.sortKey, nil)) ?? 0
    // Its title on Shelves, a kept one first (`keepsTitle`, which the copy keeps too).
    let source = copies.first(where: \.keepsTitle) ?? copies.first
    let known = source.map(\.title).flatMap { $0.isEmpty ? nil : $0 }
    let page = ShelfItem(parentID: folderID, sortKey: sortKey, kind: .page, title: known ?? title, url: url,
                         addedAt: isUnsorted ? date : (copies.first?.addedAt ?? date), keepsTitle: source?.keepsTitle ?? false)
    put(page)
    return page
  }

  /// Takes items off Shelves, the folders with everything in them, in one change (`storeShelfItems`). Unsorted itself
  /// stays (its pages go). Returns what went, for Undo (`restoreRemovedShelfItems`).
  @discardableResult
  public func removeShelfItems(_ ids: [String]) -> [ShelfItem] {
    var removed: [ShelfItem] = []
    var seen = Set<String>()
    // Every row under them, however deep (the tree has no loops: `restoreShelves`), children before their folder.
    func collect(_ id: String) {
      guard seen.insert(id).inserted, let item = shelfItems[id] else { return }
      for child in shelfChildren(of: id) { collect(child.id) }
      if !item.isUnsorted { removed.append(item) }
    }
    for id in ids { collect(id) }
    guard !removed.isEmpty else { return [] }
    storeShelfItems(removing: Set(removed.map(\.id)), setting: [])
    for item in removed { changeLog.touchBookmark(item.id) }
    return removed
  }

  /// The page off every shelf it's on.
  @discardableResult
  public func removeFromShelves(url: URL) -> [ShelfItem] { removeShelfItems(shelvedPages(for: url).map(\.id)) }

  /// Every Unsorted page off Shelves.
  @discardableResult
  public func clearUnsorted() -> [ShelfItem] { removeShelfItems(unsortedPages.map(\.id)) }

  /// Undo: what `removeShelfItems` took, back where it was, in one change.
  public func restoreRemovedShelfItems(_ items: [ShelfItem]) { addShelfItems(items) }

  /// How deep `id` sits: 0 for a shelf.
  func shelfDepth(of id: String) -> Int {
    var depth = 0
    var current = shelfItems[id]
    while let parent = current?.parentID, depth <= ShelfItem.maxDepth {
      depth += 1
      current = shelfItems[parent]
    }
    return depth
  }

  // MARK: Restore

  /// Shelves as saved (session restore). Nothing is deleted: a row is either loaded where it is,
  /// moved where it can sit, or held.
  /// - **Moved** (and logged, so the move is saved): a page with no folder, under a page, or whose folder is gone goes
  ///   to Unsorted (keeping when it was added), as does one deeper than `ShelfItem.maxDepth`; such a folder, one under
  ///   Unsorted, one in a loop or deeper than `ShelfItem.maxFolderDepth` becomes a shelf, with what's in it.
  /// - **Held** (`held`: rows on disk this build can't read, such as a kind a newer Dew added): they stay on disk as they
  ///   are, and so does everything inside them, for a build that reads them.
  public func restoreShelves(_ restored: [ShelfItem], held: Set<String> = []) {
    var byID: [String: ShelfItem] = [:]
    for item in restored where byID[item.id] == nil { byID[item.id] = item }
    var moved: [String] = []
    if var unsorted = byID[ShelfItem.unsortedID], unsorted.parentID != nil || unsorted.kind != .folder {
      unsorted.parentID = nil
      unsorted.kind = .folder
      unsorted.url = nil
      byID[unsorted.id] = unsorted
      moved.append(unsorted.id)
    }
    var children: [String: [String]] = [:]
    for item in byID.values { if let parent = item.parentID { children[parent, default: []].append(item.id) } }
    for key in children.keys { children[key]?.sort() }

    // Placed rows by depth, found from the top down without recursion (corrupt chains can be any length).
    var depth: [String: Int] = [:]
    func rehome(_ id: String) {
      guard var item = byID[id] else { return }
      item.parentID = item.kind == .page ? ShelfItem.unsortedID : nil
      byID[id] = item
      moved.append(id)
    }
    /// Places `start` at `startDepth`, then everything under it that isn't placed yet; past `maxDepth` a page goes to
    /// Unsorted, past `maxFolderDepth` a folder becomes a shelf (and its rows go on from there).
    func place(_ start: String, at startDepth: Int) {
      var queue = [(start, startDepth)]
      var next = 0
      while next < queue.count {
        let (id, d) = queue[next]
        next += 1
        guard depth[id] == nil, let item = byID[id] else { continue }
        depth[id] = d
        guard item.kind == .folder else { continue }
        for child in children[id] ?? [] where depth[child] == nil {
          guard let row = byID[child] else { continue }
          if row.kind == .folder && item.isUnsorted {
            rehome(child)
            queue.append((child, 0))
          } else if d + 1 > (row.kind == .page ? ShelfItem.maxDepth : ShelfItem.maxFolderDepth) {
            rehome(child)
            queue.append((child, row.kind == .page ? 1 : 0))
          } else {
            queue.append((child, d + 1))
          }
        }
      }
    }
    func placeable(_ item: ShelfItem) -> Bool { item.parentID == nil && item.kind == .folder }
    for id in byID.keys.sorted() where placeable(byID[id]!) { place(id, at: 0) }
    // Unsorted's pages when Unsorted itself wasn't saved (it's made below).
    if byID[ShelfItem.unsortedID] == nil {
      for id in children[ShelfItem.unsortedID] ?? [] where byID[id]?.kind == .page { place(id, at: 1) }
    }
    // What's left hangs from no shelf: walk up from each to find why. Under a held row, it's held too; otherwise the
    // topmost row it reaches (its folder gone, a page, at the top, or where a loop closes) moves, and it and what's under
    // it are placed from there.
    var isHeld = Set<String>()
    for id in byID.keys.sorted() where depth[id] == nil && !isHeld.contains(id) {
      var path: [String] = []
      var seen = Set<String>()
      var current = id
      var heldAbove = false
      while true {
        path.append(current)
        seen.insert(current)
        guard let parent = byID[current]?.parentID else { break }
        if depth[parent] != nil, byID[parent]?.kind == .folder { break }  // only reached when placing it moved it first
        if isHeld.contains(parent) || (byID[parent] == nil && held.contains(parent)) { heldAbove = true; break }
        guard let parentRow = byID[parent], parentRow.kind == .folder, !seen.contains(parent) else { break }
        current = parent
      }
      if heldAbove {
        isHeld.formUnion(path)
        continue
      }
      let top = path.last!
      rehome(top)
      place(top, at: byID[top]!.kind == .page ? 1 : 0)
    }
    func isPlaced(_ id: String) -> Bool { depth[id] != nil }
    var items = byID.filter { isPlaced($0.key) }
    if items[ShelfItem.unsortedID] == nil, items.values.contains(where: { $0.parentID == ShelfItem.unsortedID }) {
      let date = items.values.filter { $0.parentID == ShelfItem.unsortedID }.map(\.addedAt).min() ?? Date()
      items[ShelfItem.unsortedID] = ShelfItem(id: ShelfItem.unsortedID, parentID: nil, sortKey: 0, kind: .folder, title: ShelfItem.unsortedTitle,
                                              icon: ShelfItem.unsortedIcon, addedAt: date)
      moved.append(ShelfItem.unsortedID)
    }
    changeLog.withoutRecording {
      shelfItems = items
      shelfIndexCache = nil
      shelfAddressCache = nil
      shelvesChanged()
    }
    // A moved row is saved where it now is (it keeps its sort key and when it was added).
    for id in moved where items[id] != nil { changeLog.touchBookmark(id) }
  }
}
