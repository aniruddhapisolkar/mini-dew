import Foundation

/// What the preview sheet draws ("Your new setup"), written by Dew from the checked change, never by Dew Agent: the top
/// line, each workspace as it is now and as it will be (Now | After), and the extras the person can untick (favorites,
/// links from other apps, archiving). Dew Agent's own words are only each workspace's reason and a favorite swap's, marked as
/// Dew Agent's.
@MainActor
public struct SetupPreview {
  public struct Folder: Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var icon: String?
    public var pages: [String]
    /// Its pages' ids, in `pages`' order: the sheet draws each with its own icon, as the sidebar does.
    public var pageIDs: [UUID] = []
    /// A new folder made from a bookmark folder: "New".
    public var badge: Badge? = nil
  }

  public enum Badge: Equatable, Sendable {
    case new
    /// An existing workspace setup renames ("was Chrome window 1").
    case renamed(from: String)
    case changed
    case unchanged
  }

  public struct Card: Equatable, Identifiable, Sendable {
    /// The plan's id (`w…`, `n…`).
    public var id: String
    public var icon: String?
    public var title: String
    public var badge: Badge
    public var pinned: [String]
    public var folders: [Folder]
    /// Pages in no folder, top to bottom.
    public var loose: [String]
    /// The pages' ids, in `pinned`'s and `loose`'s order (their icons on the sheet).
    public var pinnedIDs: [UUID] = []
    public var looseIDs: [UUID] = []
    /// "40 from Chrome window 1 · 12 from Chrome window 2" (After, a workspace that takes pages from others).
    public var from: String?
    /// Dew Agent's reason (≤ 80 characters).
    public var why: String?
    /// Pages it gets from the person's bookmarks (new ones): "＋3 from your bookmarks".
    public var fromBookmarks = 0

    public var pageCount: Int { pinned.count + folders.reduce(0) { $0 + $1.pages.count } + loose.count }
  }

  /// One of the extras under the cards, with its tick.
  public struct Extra: Equatable, Sendable {
    public var title: String
    public var detail: String
    /// Dew Agent's reason (a favorite swap's).
    public var why: String?
  }

  public var now: [Card]
  public var after: [Card]
  public var favorites: Extra?
  public var rules: Extra?
  public var archive: Extra?
  /// The top line (`SetupChange.headline`).
  public var headline: String

  public static let maximumTitle = 48

  public init(_ change: SetupChange, scope: SetupScope) {
    headline = change.headline
    now = scope.workspaces.map { entry in Self.card(now: entry, scope: scope) }

    // After: each workspace setup can see, in the new order; those it makes; minus those it archives.
    let targets = Dictionary(change.workspaces.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    let placed = Set(change.workspaces.flatMap(\.pages).map(ObjectIdentifier.init))
      .union(change.favorites.flatMap(\.items).compactMap { if case .page(let tab) = $0 { ObjectIdentifier(tab) } else { nil } })
    let archived = Set(change.archive.map(ObjectIdentifier.init))
    let renamed = Dictionary(change.titles.map { (ObjectIdentifier($0.page), $0.title) }, uniquingKeysWith: { a, _ in a })
    let keys = change.order.isEmpty ? scope.workspaces.map(\.id) + change.workspaces.filter(\.isNew).map(\.key) : change.order
    var after: [Card] = []
    for key in keys {
      if let target = targets[key] {
        after.append(Self.card(after: target, scope: scope, placed: placed, renamed: renamed,
                               made: Set(change.made.map { ObjectIdentifier($0.tab) })))
      } else if let entry = scope.workspaces.first(where: { $0.id == key }), !archived.contains(ObjectIdentifier(entry.workspace)) {
        var card = Self.card(now: entry, scope: scope, leaving: placed)
        if card.pageCount != Self.card(now: entry, scope: scope).pageCount { card.badge = .changed }
        after.append(card)
      }
    }
    self.after = after

    let swaps = change.favorites.filter { !$0.removed.isEmpty }
    if !change.favorites.isEmpty {
      let names = change.favorites.flatMap(\.items).map { item -> String in
        switch item {
        case .keep(let tab), .page(let tab): return SetupDigest.clip(SetupScope.host(of: tab.url).isEmpty ? tab.titleForTabRow : Self.siteName(tab), 24)
        case .site(let host, _): return Self.siteName(host)
        case .bookmark(let tab): return Self.siteName(tab) + " (from your bookmarks)"
        }
      }
      var detail = names.joined(separator: ", ")
      let removed = swaps.flatMap(\.removed).map { Self.siteName($0) }
      if !removed.isEmpty { detail += " · moves " + removed.joined(separator: ", ") + " to pages" }
      favorites = Extra(title: "Favorites", detail: detail, why: swaps.compactMap(\.why).first)
    }
    if !change.rules.isEmpty {
      let names = Dictionary(change.workspaces.map { ($0.key, $0.title) }, uniquingKeysWith: { a, _ in a })
      let lines = change.rules.map { rule in
        let to = names[rule.workspaceKey] ?? scope.workspace(rule.workspaceKey)?.workspace.displayTitle ?? "a workspace"
        return "\(rule.rule.text) → \(to)"
      }
      rules = Extra(title: "Links from other apps", detail: lines.joined(separator: ", "))
    }
    if !change.archive.isEmpty {
      let count = change.archive.count
      archive = Extra(title: count == 1 ? "Archive empty workspace" : "Archive \(count) empty workspaces",
                      detail: change.archive.map(\.displayTitle).joined(separator: ", "))
    }
  }

  static func card(now entry: SetupScope.WorkspaceEntry, scope: SetupScope, leaving gone: Set<ObjectIdentifier> = []) -> Card {
    let ws = entry.workspace
    let pages = SetupScope.movablePages(in: ws).filter { !gone.contains(ObjectIdentifier($0)) }
    let pinned = pages.filter(\.pinned)
    var folders: [Folder] = []
    var loose: [String] = []
    var looseIDs: [UUID] = []
    for page in pages where !page.pinned {
      if let folder = FolderLayout.folder(of: page) {
        if let i = folders.firstIndex(where: { $0.id == folder.id.uuidString }) {
          folders[i].pages.append(Self.title(page))
          folders[i].pageIDs.append(page.id)
        } else {
          folders.append(Folder(id: folder.id.uuidString, name: folder.displayName, icon: folder.icon, pages: [Self.title(page)],
                                pageIDs: [page.id]))
        }
      } else {
        loose.append(Self.title(page))
        looseIDs.append(page.id)
      }
    }
    return Card(id: entry.id, icon: ws.icon, title: ws.displayTitle, badge: .unchanged, pinned: pinned.map(Self.title), folders: folders,
                loose: loose, pinnedIDs: pinned.map(\.id), looseIDs: looseIDs, from: nil, why: nil)
  }

  static func card(after target: SetupChange.WorkspaceTarget, scope: SetupScope, placed: Set<ObjectIdentifier>,
                   renamed: [ObjectIdentifier: String] = [:], made: Set<ObjectIdentifier> = []) -> Card {
    /// A page by the name it will have.
    func title(_ page: BrowserTab) -> String { renamed[ObjectIdentifier(page)].map { SetupDigest.clip($0, maximumTitle) } ?? Self.title(page) }
    var folders: [Folder] = []
    var loose: [String] = []
    var looseIDs: [UUID] = []
    for (i, entry) in target.entries.enumerated() {
      switch entry {
      case .page(let page):
        loose.append(title(page))
        looseIDs.append(page.id)
      case .folder(let folder):
        folders.append(Folder(id: folder.existing?.id.uuidString ?? "\(target.key).f\(i)", name: folder.name, icon: folder.icon,
                              pages: folder.allPages.map(title), pageIDs: folder.allPages.map(\.id), badge: folder.fromBookmarks ? .new : nil))
      }
    }
    // An existing workspace keeps the pages the plan doesn't place: pinned ones stay pinned, the rest after the plan's.
    var pinned = target.pinned.map(title)
    var pinnedIDs = target.pinned.map(\.id)
    if let ws = target.workspace {
      let kept = SetupScope.movablePages(in: ws).filter { !placed.contains(ObjectIdentifier($0)) }
      pinned += kept.filter(\.pinned).map(title)
      pinnedIDs += kept.filter(\.pinned).map(\.id)
      // Its folders the plan doesn't name stay, with the pages it doesn't place (Apply leaves them in their folders).
      for page in kept where !page.pinned {
        if let folder = FolderLayout.folder(of: page) {
          let id = folder.id.uuidString
          if let i = folders.firstIndex(where: { $0.id == id }) {
            folders[i].pages.append(title(page))
            folders[i].pageIDs.append(page.id)
          } else {
            folders.append(Folder(id: id, name: folder.displayName, icon: folder.icon, pages: [title(page)], pageIDs: [page.id]))
          }
        } else {
          loose.append(title(page))
          looseIDs.append(page.id)
        }
      }
    }
    // Where its pages come from, when some come from elsewhere.
    var sources: [(name: String, count: Int)] = []
    for page in target.pages {
      guard let ws = page.workspace, ws.id != target.id else { continue }
      let name = scope.workspaces.first { $0.workspace === ws }.map { $0.source ?? ws.displayTitle } ?? ws.displayTitle
      if let i = sources.firstIndex(where: { $0.name == name }) { sources[i].count += 1 } else { sources.append((name, 1)) }
    }
    let badge: Badge
    if let ws = target.workspace {
      badge = ws.displayTitle != target.title ? .renamed(from: ws.displayTitle) : .changed
    } else {
      badge = .new
    }
    return Card(id: target.key, icon: target.icon ?? target.workspace?.icon, title: target.title, badge: badge,
                pinned: pinned, folders: folders, loose: loose, pinnedIDs: pinnedIDs, looseIDs: looseIDs,
                from: sources.isEmpty ? nil : sources.map { "\($0.count) from \($0.name)" }.joined(separator: " · "), why: target.why,
                fromBookmarks: target.pages.filter { made.contains(ObjectIdentifier($0)) }.count)
  }

  static func title(_ page: BrowserTab) -> String { SetupDigest.clip(page.titleForTabRow, maximumTitle) }

  /// "github.com" → "GitHub" isn't Dew's to guess: the host, without its last part when that's a plain .com.
  static func siteName(_ tab: BrowserTab) -> String {
    let host = SetupScope.host(of: tab.url)
    return host.isEmpty ? SetupDigest.clip(tab.titleForTabRow, 24) : siteName(host)
  }

  static func siteName(_ host: String) -> String { host.hasSuffix(".com") ? String(host.dropLast(4)) : host }
}

extension SetupChange {
  /// The preview's top line and the chat card's, in Dew's words: "5 workspaces (2 new) · 132 pages moved · 4 folders ·
  /// 5 favorites · 2 link rules · closes nothing".
  public var headline: String {
    func count(_ n: Int, _ one: String, _ many: String) -> String? { n > 0 ? "\(n) \(n == 1 ? one : many)" : nil }
    let total = workspaces.count
    var parts: [String?] = [total > 0 ? "\(total) \(total == 1 ? "workspace" : "workspaces")" + (newWorkspaces > 0 ? " (\(newWorkspaces) new)" : "") : nil]
    parts += [count(movedPages, "page moved", "pages moved"), count(newPages, "page from your bookmarks", "pages from your bookmarks"),
              count(folders, "folder", "folders"),
              count(addedFavorites, "favorite", "favorites"), count(rules.count, "link rule", "link rules"),
              count(archive.count, "archived", "archived")]
    return (parts.compactMap { $0 } + ["closes nothing"]).joined(separator: " · ")
  }

  /// What the change does, by ids: a plan checked again before Apply that gives another fingerprint would make something
  /// other than what the person was shown (pages they moved or closed meanwhile), so they're shown it first.
  public var fingerprint: String {
    var parts: [String] = []
    // A page by its id; a copy of a bookmark (a new tab each check) by the bookmark: its id, exact address and title.
    func key(_ page: BrowserTab) -> String {
      guard let made = madePage(page) else { return page.id.uuidString }
      return "b:\(made.bookmark.id)>\(made.bookmark.url?.absoluteString ?? "")>\(made.bookmark.title)>\(made.bookmark.keepsTitle)"
    }
    for target in workspaces {
      let entries = target.entries.map { entry -> String in
        switch entry {
        case .page(let page): return key(page)
        case .folder(let folder): return "[\(folder.name):" + folder.allPages.map(key).joined(separator: ",") + "]"
        }
      }
      var profile = ""
      if case .new(_, let id) = target.target { profile = id?.uuidString ?? "personal" }
      parts.append("\(target.key)|\(target.title)|\(target.icon ?? "")|\(profile)|" + target.pinned.map(key).joined(separator: ",")
        + "|" + entries.joined(separator: ","))
    }
    parts.append("order:" + order.joined(separator: ","))
    parts.append("titles:" + titles.map { "\($0.page.id.uuidString):\($0.title)" }.joined(separator: ","))
    parts.append("applets:" + favorites.map { set in
      set.items.map { item -> String in
        switch item {
        case .keep(let tab), .page(let tab): return tab.id.uuidString
        case .site(let host, _): return host
        case .bookmark(let tab): return key(tab)
        }
      }.joined(separator: ",")
    }.joined(separator: ";"))
    parts.append("rules:" + rules.map { "\($0.rule.text)>\($0.workspaceKey)" }.joined(separator: ","))
    parts.append("archive:" + archive.map(\.id.uuidString).joined(separator: ","))
    return parts.joined(separator: "\n")
  }

  /// The toast after Apply: "Set up 5 workspaces · 132 pages moved".
  public var toast: String {
    let total = workspaces.count
    var text = "Set up \(total) \(total == 1 ? "workspace" : "workspaces")"
    if movedPages > 0 { text += " · \(movedPages) \(movedPages == 1 ? "page" : "pages") moved" }
    if newPages > 0 { text += " · \(newPages) from your bookmarks" }
    return text
  }

  /// The change with the extras the person unticked left out. Leaving favorites out keeps their pages where they are, so a
  /// workspace that would have been left empty isn't archived either.
  public func with(favorites keepFavorites: Bool, rules keepRules: Bool, archive keepArchive: Bool) -> SetupChange {
    var change = self
    if !keepFavorites {
      let staying = Set(favorites.flatMap(\.items).compactMap { if case .page(let tab) = $0 { tab.workspace.map(ObjectIdentifier.init) } else { nil } })
      change.favorites = []
      change.archive = change.archive.filter { !staying.contains(ObjectIdentifier($0)) }
    }
    if !keepRules { change.rules = [] }
    if !keepArchive { change.archive = [] }
    // Copies the favorites left out would have made aren't made.
    let kept = Set((change.workspaces.flatMap(\.pages) + change.favorites.flatMap(\.items).compactMap { if case .bookmark(let tab) = $0 { tab } else { nil } })
      .map(ObjectIdentifier.init))
    change.made = change.made.filter { kept.contains(ObjectIdentifier($0.tab)) }
    return change
  }

  /// A few lines after Apply, tied to what setup did (Dew's words, not another model step). `keys`: a command's keys as
  /// hints show them (`ShortcutStore.glyphs(for:)`), nil when it has none: a tip leaves out keys that do nothing.
  public func tips(keys: (CommandID) -> String? = { _ in nil }) -> [String] {
    var tips: [String] = []
    if let rule = rules.first, let target = workspaces.first(where: { $0.key == rule.workspaceKey }) {
      tips.append("Links to \(rule.rule.text) from Slack, Mail and other apps now open in \(target.title).")
    }
    if addedFavorites > 0 { tips.append("Favorites sit at the top of the sidebar in every workspace: one click opens them.") }
    if workspaces.count > 1, let steps = ShortcutSentences.workspaceSteps(above: keys(.previousWorkspace), below: keys(.nextWorkspace)) {
      tips.append(steps)
    }
    if folders > 0 { tips.append("Folders open and close with a click; drag a page onto one to file it.") }
    return Array(tips.prefix(3))
  }
}

// MARK: The chat's card

extension SetupChange {
  /// Setup's workspaces as Apply leaves them, top to bottom (`w…`, `n…`), and as they are now: the plan's order in the
  /// places its workspaces have now, new ones after the last (where Apply makes them), and any other one (a workspace an
  /// unticked archive keeps) in its own place, as `BrowserActions.reorderSetupWorkspaces` does.
  public func appliedOrder(scope: SetupScope, library: BrowserLibrary) -> (before: [String], after: [String]) {
    let before = scope.workspaces.filter { library.workspaces.contains($0.workspace) }.map(\.id)
    let archived = Set(archive.map(ObjectIdentifier.init))
    let slots = scope.workspaces.filter { library.workspaces.contains($0.workspace) && !archived.contains(ObjectIdentifier($0.workspace)) }.map(\.id)
      + workspaces.filter(\.isNew).map(\.key)
    guard !order.isEmpty else { return (before, slots) }
    let present = Set(slots)
    let wanted = order.filter(present.contains)
    let moving = Set(wanted)
    var next = wanted.makeIterator()
    return (before, slots.map { moving.contains($0) ? next.next() ?? $0 : $0 })
  }

  /// Apply would change nothing: nothing to place, name, add or archive, and the order Apply makes is the
  /// current one (an order-only plan still applies).
  public func makesNoChange(scope: SetupScope, library: BrowserLibrary) -> Bool {
    guard isEmpty else { return false }
    let order = appliedOrder(scope: scope, library: library)
    return order.after == order.before
  }
}

extension SetupPreview {
  /// A page on a chat tile: its id for its icon, its title for the letter when Dew can't find it.
  public struct ChatPage: Equatable, Sendable {
    public var id: UUID
    public var title: String
    public init(id: UUID, title: String) { self.id = id; self.title = title }
  }

  /// One workspace on the chat's card: its glyph, its whole name, how many pages Apply leaves in it, and a few of them.
  public struct ChatTile: Equatable, Identifiable, Sendable {
    public var id: String
    public var icon: String?
    public var title: String
    public var pageCount: Int
    /// At most `chatPageIcons`: pinned, then in folders, then loose.
    public var pages: [ChatPage]
    public init(id: String, icon: String?, title: String, pageCount: Int, pages: [ChatPage]) {
      self.id = id; self.icon = icon; self.title = title; self.pageCount = pageCount; self.pages = pages
    }
  }

  /// What the chat's card shows of the setup Apply would make with the extras' ticks as they are: a tile for each
  /// workspace it touches (at most `chatSlots`, past that one fewer and "+N more"), one quiet line of the extras kept,
  /// the top line for a card with no tiles (a setup that only renames pages or adds favorites), and whether there's
  /// anything to apply.
  public struct ChatSummary: Equatable, Sendable {
    public var tiles: [ChatTile]
    /// Workspaces past the tiles shown, for the "+N more" tile.
    public var more: Int
    /// "Links open in their workspace · 2 favorites · 1 archived"; nil with no extras kept.
    public var line: String?
    /// The top line of the change as it would apply (`SetupChange.headline`).
    public var headline: String
    public var canApply: Bool
    public init(tiles: [ChatTile], more: Int, line: String?, headline: String, canApply: Bool) {
      self.tiles = tiles; self.more = more; self.line = line; self.headline = headline; self.canApply = canApply
    }
  }

  public static let chatSlots = 6
  public static let chatPageIcons = 3

  /// The chat's card from the change Apply would make (`change.with(favorites:rules:archive:)`), never from Dew Agent's words.
  public static func chatSummary(change: SetupChange, scope: SetupScope, library: BrowserLibrary, keepFavorites: Bool = true,
                                 keepRules: Bool = true, keepArchive: Bool = true) -> ChatSummary {
    let effective = change.with(favorites: keepFavorites, rules: keepRules, archive: keepArchive)
    let targets = Dictionary(effective.workspaces.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    let placed = Set(effective.workspaces.flatMap(\.pages).map(ObjectIdentifier.init))
      .union(effective.favorites.flatMap(\.items).compactMap { if case .page(let tab) = $0 { ObjectIdentifier(tab) } else { nil } })
    let archived = Set(effective.archive.map(ObjectIdentifier.init))
    // Kept by an unticked archive: shown, even with its pages where they are.
    let rescued = Set(change.archive.map(ObjectIdentifier.init)).subtracting(archived)
    let renamed = Dictionary(effective.titles.map { (ObjectIdentifier($0.page), $0.title) }, uniquingKeysWith: { a, _ in a })
    // Favorites the plan leaves out go back to a workspace as pages, where Apply puts them.
    var returned: [String: [BrowserTab]] = [:]
    for set in effective.favorites {
      for tab in set.removed where tab.isFavorite {
        if let key = favoriteDestination(for: tab, set: set.scope, change: effective, scope: scope, library: library) {
          returned[key, default: []].append(tab)
        }
      }
    }
    var tiles: [ChatTile] = []
    for key in effective.appliedOrder(scope: scope, library: library).after {
      var card: Card
      var touched: Bool
      if let target = targets[key] {
        card = Self.card(after: target, scope: scope, placed: placed, renamed: renamed)
        touched = true
      } else if let entry = scope.workspace(key), !archived.contains(ObjectIdentifier(entry.workspace)) {
        card = Self.card(now: entry, scope: scope, leaving: placed)
        touched = card.pageCount != Self.card(now: entry, scope: scope).pageCount || rescued.contains(ObjectIdentifier(entry.workspace))
      } else {
        continue
      }
      if let back = returned[key] {
        card.loose += back.map(Self.title)
        card.looseIDs += back.map(\.id)
        touched = true
      }
      guard touched else { continue }
      var pages = zip(card.pinnedIDs, card.pinned).map { ChatPage(id: $0, title: $1) }
      for folder in card.folders { pages += zip(folder.pageIDs, folder.pages).map { ChatPage(id: $0, title: $1) } }
      pages += zip(card.looseIDs, card.loose).map { ChatPage(id: $0, title: $1) }
      tiles.append(ChatTile(id: card.id, icon: card.icon, title: card.title, pageCount: card.pageCount, pages: Array(pages.prefix(chatPageIcons))))
    }
    var more = 0
    if tiles.count > chatSlots {
      more = tiles.count - (chatSlots - 1)
      tiles = Array(tiles.prefix(chatSlots - 1))
    }
    var parts: [String] = []
    if !effective.rules.isEmpty { parts.append("Links open in their workspace") }
    let added = effective.addedFavorites
    if added > 0 {
      parts.append("\(added) \(added == 1 ? "favorite" : "favorites")")
    } else if !effective.favorites.isEmpty {
      parts.append("Favorites updated")
    }
    if !effective.archive.isEmpty { parts.append("\(effective.archive.count) archived") }
    return ChatSummary(tiles: tiles, more: more, line: parts.isEmpty ? nil : parts.joined(separator: " · "), headline: effective.headline,
                       canApply: !effective.makesNoChange(scope: scope, library: library))
  }

  /// Where Apply puts a favorite the plan leaves out (`BrowserActions.setupFavoriteDestination`), by the plan's id: back
  /// where it was pinned from, else the first workspace of the plan, then of the library, that shows its set.
  static func favoriteDestination(for tab: BrowserTab, set: FavoriteScope, change: SetupChange, scope: SetupScope,
                                library: BrowserLibrary) -> String? {
    func key(_ ws: Workspace) -> String? { scope.workspaces.first { $0.workspace === ws }?.id }
    func fits(_ ws: Workspace?) -> Workspace? {
      guard let ws, ws.editableFavoriteScope == set, SetupScope.isIn(ws), library.workspaces.contains(ws),
            !change.archive.contains(ws) else { return nil }
      return ws
    }
    if let origin = tab.favoriteOrigin, let ws = fits(library.workspace(withID: origin.workspaceID)), let key = key(ws) { return key }
    for target in change.workspaces {
      switch target.target {
      case .existing(let ws): if fits(ws) != nil { return target.key }
      case .new(_, let profileID): if FavoriteScope(profileID: profileID) == set { return target.key }
      }
    }
    return library.workspaces.lazy.compactMap(fits).compactMap(key).first
  }
}
