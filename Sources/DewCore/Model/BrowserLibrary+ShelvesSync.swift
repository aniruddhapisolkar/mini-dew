import Foundation

/// Shelves and live sync: the rows another Mac changed, taken in at once, and the first
/// meeting of this Mac's Shelves with the account's.
extension BrowserLibrary {
  /// Rows from the account (`LiveSyncApplier`): set and taken out in one change, each logged, so a row live sync had to
  /// move (its folder deleted on another Mac) goes up where it is now, and the rest compare equal to what came.
  func takeSyncedShelfItems(removing removed: Set<String>, setting items: [ShelfItem]) {
    guard !removed.isEmpty || !items.isEmpty else { return }
    storeShelfItems(removing: removed, setting: items)
    for id in removed { changeLog.touchBookmark(id) }
    for item in items { changeLog.touchBookmark(item.id) }
  }

  /// What meeting the account's Shelves does (`shelvesMeeting`): this Mac's rows that give way to the account's like,
  /// and the ones moved into an account folder.
  public struct ShelvesMeeting: Equatable, Sendable {
    public var removed: Set<String> = []
    public var changed: [ShelfItem] = []
    public var dropped: Int { removed.count }
    public var moved: Int { changed.count }
    public var isEmpty: Bool { removed.isEmpty && changed.isEmpty }
  }

  /// Makes a meeting's changes in one, each logged.
  public func take(_ meeting: ShelvesMeeting) {
    guard !meeting.isEmpty else { return }
    storeShelfItems(removing: meeting.removed, setting: meeting.changed)
    for id in meeting.removed { changeLog.touchBookmark(id) }
    for item in meeting.changed { changeLog.touchBookmark(item.id) }
  }

  /// This Mac's Shelves meeting the account's for the first time (`LiveSyncService.meetShelves`), once the account's rows
  /// are here. `own` are the rows the account doesn't have. Re-import's rules (`ShelfImportPlan`), with the account's
  /// rows as what's there:
  /// - a page or folder whose browser id (`sourceID`) the account has goes: a page gives way to the account's, wherever
  ///   that was moved; a folder's rows go into the account's folder, whatever it's called now;
  /// - otherwise a shelf meets the account's shelf of the same name, and a folder the account's folder of that name in
  ///   the same place (ignoring case, one to one, Unsorted aside: it has one id everywhere), and their rows go in;
  /// - a page whose address the account already has in that folder goes;
  /// - a page that goes keeps a title the person gave it (`keepsTitle`) on the account's copy, unless that has its own;
  /// - the rest stays as it is (moved into the account's folder when its own met one, after the account's rows).
  /// So two Macs that imported the same bookmarks, or saved the same pages, end with one of each. Folders that would go
  /// deeper than `ShelfItem.maxFolderDepth` aren't kept: their rows go in the deepest folder kept (as import does).
  /// Works it out only (`take` makes it), so the service can back up what it drops first.
  public func shelvesMeeting(own: Set<String>) -> ShelvesMeeting {
    var meeting = ShelvesMeeting()
    guard !own.isEmpty else { return meeting }
    let tree = shelfTree
    func accountChildren(_ id: String?) -> [ShelfItem] { tree.childrenOf(id).filter { !own.contains($0.id) } }
    var bySource: [String: ShelfItem] = [:]
    for item in shelfItems.values where !own.contains(item.id) {
      if let id = item.sourceID, bySource[id] == nil { bySource[id] = item }
    }
    var addresses: [String: [String: ShelfItem]] = [:]
    /// The account's pages in a folder by address (the first of each).
    func accountPages(_ folderID: String) -> [String: ShelfItem] {
      if let known = addresses[folderID] { return known }
      var pages: [String: ShelfItem] = [:]
      for child in accountChildren(folderID) where child.isPage {
        if let url = child.url, pages[ShelfItem.addressKey(url)] == nil { pages[ShelfItem.addressKey(url)] = child }
      }
      addresses[folderID] = pages
      return pages
    }
    var lastKey: [String: Double] = [:]
    func appendKey(in parentID: String?) -> Double {
      let key = parentID ?? ShelfTree.topLevel
      let next = SortKey.between(lastKey[key] ?? accountChildren(parentID).last?.sortKey, nil) ?? 0
      lastKey[key] = next
      return next
    }
    var claimed = Set<String>()
    var removed = Set<String>()
    var changed: [String: ShelfItem] = [:]
    /// A page of this Mac's giving way to the account's: a title the person gave it (`keepsTitle`) stays, on the account's
    /// copy, unless that one has a kept title of its own (as a pick in the shelf picker keeps one).
    func giveWay(_ item: ShelfItem, to account: ShelfItem) {
      removed.insert(item.id)
      guard item.keepsTitle else { return }
      var kept = changed[account.id] ?? account
      guard !kept.keepsTitle else { return }
      kept.title = item.title
      kept.keepsTitle = true
      changed[account.id] = kept
    }

    // An account with no rows yet: nothing to meet, this Mac's all go up.
    guard own.count < shelfItems.count else { return meeting }
    var depthCache: [String: Int] = [:]
    func depth(of id: String) -> Int {
      if let d = depthCache[id] { return d }
      let d = shelfDepth(of: id)
      depthCache[id] = d
      return d
    }
    // Top down, without recursion: each of this Mac's rows with the place it goes (`into`) and that place's depth
    // (-1 for the top). It starts from this Mac's rows in a place both have: the top, Unsorted (one id everywhere), or
    // a folder of a Mac that began as a copy of another's.
    let roots = shelfItems.values.filter { item in own.contains(item.id) && !(item.parentID.map(own.contains) ?? false) }
      .map { item in (item: item, into: item.parentID, depth: item.parentID.map(depth(of:)) ?? -1) }
      .sorted { ($0.depth, $0.item.sortKey, $0.item.id) < ($1.depth, $1.item.sortKey, $1.item.id) }
    var queue: [(item: ShelfItem, into: String?, depth: Int)] = roots
    var next = 0
    while next < queue.count {
      var item = queue[next].item
      let into = queue[next].into, parentDepth = queue[next].depth
      next += 1
      let moved = item.parentID != into
      switch item.kind {
      case .page:
        if let id = item.sourceID, let account = bySource[id], account.kind == .page {
          giveWay(item, to: account)
          continue
        }
        if let into, !own.contains(into), let url = item.url, let account = accountPages(into)[ShelfItem.addressKey(url)] {
          giveWay(item, to: account)
          continue
        }
        if moved {
          item.parentID = into
          item.sortKey = appendKey(in: into)
          changed[item.id] = item
        }
      case .folder:
        var match: ShelfItem?
        if let id = item.sourceID, let known = bySource[id], known.kind == .folder, !claimed.contains(known.id) {
          match = known
        } else if into == nil || !own.contains(into!), !item.isUnsorted {
          let name = BrowserLibrary.folderName(item).lowercased()
          match = accountChildren(into).first {
            $0.kind == .folder && !$0.isUnsorted && !claimed.contains($0.id) && BrowserLibrary.folderName($0).lowercased() == name
          }
        }
        let children = tree.childrenOf(item.id).filter { own.contains($0.id) }
        if let match {
          claimed.insert(match.id)
          removed.insert(item.id)
          let d = depth(of: match.id)
          queue += children.map { ($0, match.id, d) }
          continue
        }
        if into != nil && parentDepth + 1 > ShelfItem.maxFolderDepth {
          // Too deep where it now goes: its rows go in the folder it would have been in.
          removed.insert(item.id)
          queue += children.map { ($0, into, parentDepth) }
          continue
        }
        if moved {
          item.parentID = into
          item.sortKey = appendKey(in: into)
          changed[item.id] = item
        }
        depthCache[item.id] = parentDepth + 1
        queue += children.map { ($0, item.id, parentDepth + 1) }
      }
    }
    meeting.removed = removed
    meeting.changed = Array(changed.values)
    return meeting
  }
}
