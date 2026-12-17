import Foundation

/// Set up with Dew: after onboarding and an import, an agent lays everything out, and the person confirms once for
/// the full change. The part of the library setup may change, with the short ids a plan names things by
/// (`SetupPlan`), read once when a setup starts.
///
/// In: every open workspace but private (incognito) ones, Dew's own (Junk drawer, Agents, the Playground) and the "+"
/// placeholder; their Main pages (not in the split screen, not New Pages), each with its subpages; their
/// folders; the favorite sets they show; the link rules. The planner sees every page in, and the plan can place any of
/// them.
///
/// Ids: `w` a workspace, `f` a folder, `p` a page (a top-level one; its subpages go with it), `g` a site's loose pages in
/// one workspace (3 or more: a short way to name them all, `SetupScope.Group`), `a` a favorite, `s` a set of favorites. They
/// hold for one setup: `resolve` finds the same objects again when the plan comes back, and a page closed meanwhile is
/// simply gone.
///
/// Bookmarks too, read for the workspaces, folders and pinned pages they suggest: every page on Shelves with an
/// http(s) address and no sign-in in it, on every shelf but Unsorted
/// (the read-later list), whatever browser it came from, up to `maximumBookmarks` pages and `maximumBookmarkFolders`
/// shelves and folders, shelves in their order, depth first. `bf` a shelf or a folder on one, `b` a bookmark, in tree
/// order. A plan may copy a bookmark into a workspace as a page (never moving or changing the bookmark); Shelves stay as
/// they are. What leaves the Mac of a bookmark is its saved title and its site, never its path, query or fragment.
@MainActor
public struct SetupScope {
  public struct WorkspaceEntry {
    public let id: String
    public let workspace: Workspace
    /// Where it came from, when known ("Chrome window 2", "Arc space Design"; `ImportSources`).
    public let source: String?
  }

  public struct FolderEntry {
    public let id: String
    public let folder: PageFolder
    public let workspaceID: String
    /// Its top-level pages, as they show.
    public let pages: [String]
  }

  public struct PageEntry {
    public let id: String
    public let page: BrowserTab
    public let workspaceID: String
    /// The folder it's in (`f…`), if any.
    public let folderID: String?
    /// Its site, as `SetupScope.host(of:)` gives it ("" for a page with none).
    public let host: String
    /// Another page in setup has the same address.
    public let openTwice: Bool
    /// A page an earlier setup in this chat made from a bookmark (`SetupScope.copies`): shown as a bookmark is, its saved
    /// title and its site only.
    public let isCopy: Bool

    /// Its title as the digest shows it.
    @MainActor public var title: String { isCopy ? SetupScope.safeTitle(page.overriddenTitle ?? page.title, host: host) : page.titleForTabRow }
    /// Its address as the digest shows it: the site and path, or only the site for a copy.
    @MainActor public var address: String { isCopy ? host : SetupScope.address(of: page.url) }
  }

  /// A site's loose pages (not pinned, not in a folder) in one workspace: three or more.
  public struct Group {
    public let id: String
    public let workspaceID: String
    public let host: String
    public let pages: [String]
  }

  public struct FavoriteSet {
    public let id: String
    public let scope: FavoriteScope
    /// Its profile's name ("Personal" for the shared set).
    public let name: String
    public let favorites: [String]
  }

  public struct FavoriteEntry {
    public let id: String
    public let tab: BrowserTab
    public let setID: String
    public let host: String
    /// A favorite an earlier setup in this chat made from a bookmark: shown by its saved title and site only.
    public let isCopy: Bool

    @MainActor public var title: String { isCopy ? SetupScope.safeTitle(tab.overriddenTitle ?? tab.title, host: host) : tab.titleForTabRow }
  }

  /// A shelf, or a folder on one (`bf…`).
  public struct BookmarkFolder {
    public let id: String
    public let item: ShelfItem
    /// The folder it's in (`bf…`); nil for a shelf.
    public let parentID: String?
    /// Its name and those above it, from the shelf down, with any address in them cut to its site.
    public let path: [String]
    /// The browser it came from ("chrome"), its own or the nearest folder's above it; nil for one saved in Dew.
    public let source: String?
    /// Its own bookmarks (`b…`) and folders (`bf…`), in order.
    public internal(set) var pages: [String] = []
    public internal(set) var folders: [String] = []
    /// Bookmarks in it and the folders below it (those read).
    public internal(set) var total = 0

    public var isShelf: Bool { parentID == nil }
    public var name: String { path.last ?? "" }
    public var pathText: String { path.joined(separator: ShelfSection.pathSeparator) }
  }

  /// A page on Shelves (`b…`), as the run read it: `resolve` finds it again by its `ShelfItem.id`.
  public struct Bookmark {
    public let id: String
    public let item: ShelfItem
    public let folderID: String
    public let host: String
    /// Its saved title, any address in it cut to its site; its site when it has none (`SetupScope.safeTitle`).
    public let title: String
    /// The page or favorite already open at its address (`p…`, `a…`), if any.
    public let openAs: String?
  }

  public internal(set) var workspaces: [WorkspaceEntry] = []
  public internal(set) var folders: [FolderEntry] = []
  /// Every page in, workspace by workspace, as they show.
  public internal(set) var pages: [PageEntry] = []
  public internal(set) var groups: [Group] = []
  public internal(set) var favoriteSets: [FavoriteSet] = []
  /// How many favorites a set takes ("Favorite rows", `BrowserLibrary.favoriteLimit`), as the library said when read.
  public internal(set) var favoriteLimit = BrowserLibrary.defaultFavoriteLimit
  public internal(set) var favorites: [FavoriteEntry] = []
  /// The link rules there are (the plan's rules are new ones; a rule for the same text replaces it).
  public internal(set) var linkRules: [LinkRule] = []
  /// Sites the person has: their pages', favorites' and the `extraHosts` given (history, bookmarks). A favorite or a rule
  /// setup makes must be one of these, so no address comes from the plan alone (a page title asking for one included).
  public internal(set) var knownHosts: Set<String> = []
  /// Shelves and their folders, and their bookmarks, in tree order (empty when the run reads no bookmarks).
  public internal(set) var bookmarkFolders: [BookmarkFolder] = []
  public internal(set) var bookmarks: [Bookmark] = []
  /// Every bookmark setup could read (on a shelf, http(s), no sign-in), the ones past the caps included.
  public internal(set) var bookmarksOnShelves = 0
  /// Pages setup made from bookmarks earlier in this chat, by id: theirs to read as bookmarks.
  public let copies: Set<UUID>

  private var workspaceIndex: [String: Int] = [:]
  private var folderIndex: [String: Int] = [:]
  private var pageIndex: [String: Int] = [:]
  private var groupIndex: [String: Int] = [:]
  private var favoriteIndex: [String: Int] = [:]
  private var setIndex: [String: Int] = [:]
  private var bookmarkIndex: [String: Int] = [:]
  private var bookmarkFolderIndex: [String: Int] = [:]

  /// The workspaces setup can see and change.
  public static func isIn(_ workspace: Workspace) -> Bool {
    !workspace.isBuiltIn && !workspace.isPrivate && workspace.archivedTimestamp == nil
  }

  /// The pages of `workspace` setup can place: its Main pages, top-level, not New Pages or tour practice pages.
  public static func movablePages(in workspace: Workspace) -> [BrowserTab] {
    FolderLayout.shownOrder(of: workspace, hidden: false).filter {
      $0.parent == nil && !$0.isNewPage && !$0.isPlaygroundPractice && FolderLayout.isMain($0)
    }
  }

  /// `sources`: where workspaces came from, by id (`ImportSources`); `extraHosts`: sites from the person's history,
  /// already as `host(of:)` gives them (the bookmarks' join them here); `readsBookmarks`: off for a run that only has room
  /// for the pages; `copies`: pages and favorites earlier setups in this chat made from bookmarks.
  public init(library: BrowserLibrary, sources: [UUID: String] = [:], extraHosts: Set<String> = [], readsBookmarks: Bool = true,
              copies: Set<UUID> = []) {
    self.copies = copies
    let inWorkspaces = library.workspaces.filter(Self.isIn)
    var addresses: [String: Int] = [:]
    for ws in inWorkspaces {
      for page in Self.movablePages(in: ws) { addresses[Self.addressKey(page.url), default: 0] += 1 }
    }
    var n = (w: 0, f: 0, p: 0, g: 0)
    for ws in inWorkspaces {
      n.w += 1
      let wid = "w\(n.w)"
      workspaceIndex[wid] = workspaces.count
      workspaces.append(WorkspaceEntry(id: wid, workspace: ws, source: sources[ws.id]))
      let shown = Self.movablePages(in: ws)
      var folderIDs: [ObjectIdentifier: String] = [:]
      var folderPages: [String: [String]] = [:]
      for folder in FolderLayout.shownFolders(of: ws) {
        n.f += 1
        folderIDs[ObjectIdentifier(folder)] = "f\(n.f)"
      }
      var looseByHost: [String: [String]] = [:]
      var hostOrder: [String] = []
      for page in shown {
        n.p += 1
        let pid = "p\(n.p)"
        let folder = FolderLayout.folder(of: page).flatMap { folderIDs[ObjectIdentifier($0)] }
        let host = Self.host(of: page.url)
        let key = Self.addressKey(page.url)
        pageIndex[pid] = pages.count
        pages.append(PageEntry(id: pid, page: page, workspaceID: wid, folderID: folder, host: host,
                               openTwice: !key.isEmpty && (addresses[key] ?? 0) > 1, isCopy: copies.contains(page.id)))
        if let folder { folderPages[folder, default: []].append(pid) }
        if !host.isEmpty { knownHosts.insert(host) }
        if folder == nil, !page.pinned, !host.isEmpty {
          if looseByHost[host] == nil { hostOrder.append(host) }
          looseByHost[host, default: []].append(pid)
        }
      }
      for folder in FolderLayout.shownFolders(of: ws) {
        guard let fid = folderIDs[ObjectIdentifier(folder)] else { continue }
        folderIndex[fid] = folders.count
        folders.append(FolderEntry(id: fid, folder: folder, workspaceID: wid, pages: folderPages[fid] ?? []))
      }
      for host in hostOrder {
        guard let ids = looseByHost[host], ids.count >= Self.groupMinimum else { continue }
        n.g += 1
        groupIndex["g\(n.g)"] = groups.count
        groups.append(Group(id: "g\(n.g)", workspaceID: wid, host: host, pages: ids))
      }
    }
    // The sets of favorites these workspaces show, Personal's first.
    var scopes: [FavoriteScope] = []
    for ws in inWorkspaces {
      if let scope = ws.editableFavoriteScope, !scopes.contains(scope) { scopes.append(scope) }
    }
    scopes.sort { ($0 == .shared ? 0 : 1) < ($1 == .shared ? 0 : 1) }
    var a = 0
    favoriteLimit = library.favoriteLimit
    for (i, scope) in scopes.enumerated() {
      let sid = "s\(i + 1)"
      var ids: [String] = []
      for tab in library.favorites(in: scope) {
        a += 1
        let host = Self.host(of: tab.url)
        favoriteIndex["a\(a)"] = favorites.count
        favorites.append(FavoriteEntry(id: "a\(a)", tab: tab, setID: sid, host: host, isCopy: copies.contains(tab.id)))
        if !host.isEmpty { knownHosts.insert(host) }
        ids.append("a\(a)")
      }
      setIndex[sid] = favoriteSets.count
      let name = library.profile(withID: scope.profileID)?.name ?? BrowserProfile.personalName
      favoriteSets.append(FavoriteSet(id: sid, scope: scope, name: name, favorites: ids))
    }
    linkRules = library.linkRules
    knownHosts.formUnion(extraHosts.map(Self.normalizedHost).filter { !$0.isEmpty })
    if readsBookmarks { readBookmarks(library) }
  }

  // MARK: Bookmarks

  /// At most this many bookmarks a setup reads, and this many shelves and folders.
  public nonisolated static let maximumBookmarks = 5_000
  public nonisolated static let maximumBookmarkFolders = 400

  /// A bookmark's address setup may read and copy: http(s), with a site, and no sign-in written into it.
  public nonisolated static func isReadable(_ url: URL?) -> Bool {
    guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
    return url.user == nil && url.password == nil && !host(of: url).isEmpty
  }

  /// How many bookmarks setup can read on `library`'s Shelves (Unsorted aside), the ones past `maximumBookmarks`
  /// included: what the welcome card and the walkthrough count.
  public static func readableBookmarkCount(_ library: BrowserLibrary) -> Int {
    let tree = library.shelfTree
    var count = 0
    func walk(_ id: String, depth: Int) {
      guard depth < ShelfItem.maxDepth else { return }
      for child in tree.childrenOf(id) {
        if child.isPage { if isReadable(child.url) { count += 1 } } else { walk(child.id, depth: depth + 1) }
      }
    }
    for shelf in tree.shelves { walk(shelf.id, depth: 0) }
    return count
  }

  private mutating func readBookmarks(_ library: BrowserLibrary) {
    let tree = library.shelfTree
    // Pages and favorites open now, by Shelves' address: a bookmark open already says where.
    var open: [String: String] = [:]
    for entry in pages { if let url = entry.page.url, open[ShelfItem.addressKey(url)] == nil { open[ShelfItem.addressKey(url)] = entry.id } }
    for entry in favorites { if let url = entry.tab.url, open[ShelfItem.addressKey(url)] == nil { open[ShelfItem.addressKey(url)] = entry.id } }
    /// Bookmarks setup could read in a folder past the caps.
    func countReadable(_ id: String, depth: Int) -> Int {
      guard depth < ShelfItem.maxDepth else { return 0 }
      return tree.childrenOf(id).reduce(0) { sum, child in
        sum + (child.isPage ? (Self.isReadable(child.url) ? 1 : 0) : countReadable(child.id, depth: depth + 1))
      }
    }
    var n = (f: 0, b: 0)
    /// Returns the bookmarks read in it and below.
    func walk(_ item: ShelfItem, parent: String?, path: [String], source: String?, depth: Int) -> Int {
      guard depth < ShelfItem.maxDepth, n.f < Self.maximumBookmarkFolders else {
        bookmarksOnShelves += countReadable(item.id, depth: depth)
        return 0
      }
      n.f += 1
      let fid = "bf\(n.f)"
      let path = path + [Self.safeTitle(ShelfTree.folderName(item), host: "Untitled")]
      let source = item.source ?? source
      bookmarkFolderIndex[fid] = bookmarkFolders.count
      bookmarkFolders.append(BookmarkFolder(id: fid, item: item, parentID: parent, path: path, source: source))
      if let parent, let i = bookmarkFolderIndex[parent] { bookmarkFolders[i].folders.append(fid) }
      var total = 0
      for child in tree.childrenOf(item.id) {
        if child.isPage {
          guard Self.isReadable(child.url), let url = child.url else { continue }
          bookmarksOnShelves += 1
          guard n.b < Self.maximumBookmarks else { continue }
          n.b += 1
          let bid = "b\(n.b)"
          let host = Self.host(of: url)
          bookmarkIndex[bid] = bookmarks.count
          bookmarks.append(Bookmark(id: bid, item: child, folderID: fid, host: host, title: Self.safeTitle(child.title, host: host),
                                    openAs: open[ShelfItem.addressKey(url)]))
          bookmarkFolders[bookmarkFolderIndex[fid]!].pages.append(bid)
          knownHosts.insert(host)
          total += 1
        } else {
          total += walk(child, parent: fid, path: path, source: source, depth: depth + 1)
        }
      }
      bookmarkFolders[bookmarkFolderIndex[fid]!].total = total
      return total
    }
    for shelf in tree.shelves { _ = walk(shelf, parent: nil, path: [], source: nil, depth: 0) }
  }

  /// Bookmarks setup could read but didn't (past the caps).
  public var bookmarksLeftOut: Int { max(0, bookmarksOnShelves - bookmarks.count) }

  /// Text from a bookmark (a title, a folder's name) as the planner may read it: any address in it cut to its site, and the
  /// site (`host`) when nothing's left. Never a path, query or fragment, nor search terms read from one.
  public nonisolated static func safeTitle(_ text: String?, host: String) -> String {
    let reduced = reduceAddresses(text ?? "").replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return reduced.isEmpty ? host : reduced
  }

  /// "Notes from https://acme.com/q4/plan?x=1" → "Notes from acme.com"; "github.com/acme/api" → "github.com".
  nonisolated static func reduceAddresses(_ text: String) -> String {
    let pattern = #"(?i)(?:\b[a-z][a-z0-9+.\-]*://|\bwww\.)[^\s<>"']*|\b[a-z0-9\-]+(?:\.[a-z0-9\-]+)+(?::\d+)?[/?#][^\s<>"']*"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
    let ns = text as NSString
    var out = ""
    var last = 0
    for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
      let found = ns.substring(with: match.range)
      let candidate = found.contains("://") ? found : "http://" + found
      let host = URLComponents(string: candidate)?.host.map(normalizedHost) ?? ""
      out += host
      last = match.range.location + match.range.length
    }
    out += ns.substring(from: last)
    return out
  }

  /// A site's loose pages are one group from this many.
  public nonisolated static let groupMinimum = 3

  // MARK: Looking up

  /// What each of its ids stands for, by things' own ids (workspaces', folders', pages', favorites', bookmarks'; a group by
  /// its workspace, site and pages; a favorite set by its scope). Two scopes with the same table name everything the same
  /// way, so a plan made on one means the same on the other (as a plan kept across a quit needs).
  @MainActor public var names: [String: String] {
    var out: [String: String] = [:]
    for w in workspaces { out[w.id] = w.workspace.id.uuidString }
    for f in folders { out[f.id] = f.folder.id.uuidString }
    for p in pages { out[p.id] = p.page.id.uuidString }
    for g in groups { out[g.id] = "\(g.workspaceID)|\(g.host)|" + g.pages.joined(separator: ",") }
    for s in favoriteSets { out[s.id] = "\(s.scope)" }
    for a in favorites { out[a.id] = a.tab.id.uuidString }
    for f in bookmarkFolders { out[f.id] = f.item.id }
    for b in bookmarks { out[b.id] = b.item.id }
    return out
  }

  public func workspace(_ id: String) -> WorkspaceEntry? { workspaceIndex[id].map { workspaces[$0] } }
  public func folder(_ id: String) -> FolderEntry? { folderIndex[id].map { folders[$0] } }
  public func page(_ id: String) -> PageEntry? { pageIndex[id].map { pages[$0] } }
  public func group(_ id: String) -> Group? { groupIndex[id].map { groups[$0] } }
  public func favorite(_ id: String) -> FavoriteEntry? { favoriteIndex[id].map { favorites[$0] } }
  public func favoriteSet(_ id: String) -> FavoriteSet? { setIndex[id].map { favoriteSets[$0] } }
  public func bookmark(_ id: String) -> Bookmark? { bookmarkIndex[id].map { bookmarks[$0] } }
  public func bookmarkFolder(_ id: String) -> BookmarkFolder? { bookmarkFolderIndex[id].map { bookmarkFolders[$0] } }

  /// `b12`, `bf3`: a bookmark's id, a shelf's or folder's (whether or not this setup has it).
  public nonisolated static func isBookmarkID(_ id: String) -> Bool { id.range(of: #"^b\d+$"#, options: .regularExpression) != nil }
  public nonisolated static func isBookmarkFolderID(_ id: String) -> Bool { id.range(of: #"^bf\d+$"#, options: .regularExpression) != nil }

  public func pages(in workspaceID: String) -> [PageEntry] { pages.filter { $0.workspaceID == workspaceID } }
  public func folders(in workspaceID: String) -> [FolderEntry] { folders.filter { $0.workspaceID == workspaceID } }
  public func groups(in workspaceID: String) -> [Group] { groups.filter { $0.workspaceID == workspaceID } }

  // MARK: Sites

  /// A page's site for setup: the host, lowercased, without "www." ("" when it has none: `dew://`, `file:`).
  public nonisolated static func host(of url: URL?) -> String {
    guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", let host = url.host else { return "" }
    return normalizedHost(host)
  }

  /// `url` as setup shows it: "host/path" (no scheme, query, fragment or trailing slash), at most 80 characters. An address
  /// without a host (a file, `data:`, `blob:`) shows its scheme only ("file:"): its path is a local path or content.
  public nonisolated static func address(of url: URL?) -> String {
    guard let url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
    guard let host = components.host, !host.isEmpty else { return (components.scheme ?? "").lowercased() + ":" }
    var path = components.percentEncodedPath
    while path.hasSuffix("/") { path.removeLast() }
    return String((host + path).prefix(80))
  }

  public nonisolated static func normalizedHost(_ host: String) -> String {
    var host = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    if host.hasPrefix("www.") { host.removeFirst(4) }
    while host.hasSuffix(".") { host.removeLast() }
    return host
  }

  /// What makes two pages the same address: the link tidied (scheme, "www.", fragment and a trailing "/" aside).
  nonisolated static func addressKey(_ url: URL?) -> String {
    guard let url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = components.host else { return "" }
    components.fragment = nil
    var path = components.percentEncodedPath
    while path.hasSuffix("/") { path.removeLast() }
    return normalizedHost(host) + path + (components.percentEncodedQuery.map { "?" + $0 } ?? "")
  }
}

/// What a setup would sort, as the welcome card's tick and the walkthrough's card say it: the open pages it can
/// place and the bookmarks it reads ("your 214 pages and 1,300 bookmarks"), saying so when there are more bookmarks than
/// a setup reads ("5,000 of 7,200 bookmarks").
public struct SetupCounts: Equatable, Sendable {
  public var pages: Int
  /// Bookmarks setup could read (`SetupScope.readableBookmarkCount`), past the cap too.
  public var bookmarks: Int

  public init(pages: Int, bookmarks: Int) { self.pages = pages; self.bookmarks = bookmarks }

  @MainActor public init(library: BrowserLibrary) {
    pages = library.workspaces.filter(SetupScope.isIn).reduce(0) { $0 + SetupScope.movablePages(in: $1).count }
    bookmarks = SetupScope.readableBookmarkCount(library)
  }

  public var isCapped: Bool { bookmarks > SetupScope.maximumBookmarks }

  /// "your 214 pages and 1,300 bookmarks", "your 1 page", "your 5,000 of 7,200 bookmarks".
  public var text: String {
    let format = IntegerFormatStyle<Int>.number
    var parts: [String] = []
    if pages > 0 { parts.append("\(pages.formatted(format)) \(pages == 1 ? "page" : "pages")") }
    if bookmarks > 0 {
      parts.append(isCapped ? "\(SetupScope.maximumBookmarks.formatted(format)) of \(bookmarks.formatted(format)) bookmarks"
                            : "\(bookmarks.formatted(format)) \(bookmarks == 1 ? "bookmark" : "bookmarks")")
    }
    return parts.isEmpty ? "your pages and bookmarks" : "your " + parts.joined(separator: " and ")
  }
}
