import Foundation

/// Checks a setup plan against the scope it was made from and the library as it is now, and turns it into a
/// `SetupChange`. What setup may never do is refused here, whatever the plan says (a page title asking for it
/// included): close or unlock a page, rename one the person renamed, move a page to another profile (its sign-ins), touch
/// a workspace outside the scope (private ones, Dew's own: Junk drawer, Agents), archive one that still has pages, or bring in an
/// address that isn't one of the person's sites. A broken plan goes back to the planner with the reasons (`Failure`), so the
/// person never sees it; small things Dew mends itself, and says so (`SetupChange.notes`).
///
/// Run again right before applying: pages closed or moved meanwhile are left out, pages opened meanwhile stay where they
/// are.
///
/// Bookmarks (`b…`, `bf…`): each is copied once, as a new page made on Apply. One named on its own wins over its
/// folder's; one already open (any page or favorite outside a private workspace) or at the address of another copy is
/// left out with a note, as is one removed from Shelves since; a bookmark id the run never read is refused. At most
/// `maximumBookmarkPages` copies (pages and favorites) a setup. A copy takes its workspace's profile: a new
/// workspace's is its first open page's, else the structure's `profile`, else the default one.
@MainActor
public enum SetupPlanCheck {
  /// The most bookmarks one setup adds as pages and favorites.
  public static let maximumBookmarkPages = 200
  public struct Failure: Error, Equatable, CustomStringConvertible {
    public let problems: [String]
    public var description: String { problems.joined(separator: "\n") }
  }

  /// The plan with its commonest slips mended before it's read (found by the setup eval): an existing folder's id given
  /// as a plain item is that folder; a favorite given as a bare site ("linear.app") or an address is `host:<site>` when
  /// it's one of the person's.
  static func mended(_ plan: SetupPlan, scope: SetupScope) -> SetupPlan {
    var plan = plan
    for i in plan.workspaces.indices {
      plan.workspaces[i].items = plan.workspaces[i].items?.map { item in
        if case .ref(let id) = item, scope.folder(id) != nil { return .folder(SetupPlan.FolderPlan(folder: id)) }
        return item
      }
    }
    if var sets = plan.favorites {
      for i in sets.indices {
        sets[i].items = sets[i].items.map { id in
          if scope.favorite(id) != nil || scope.page(id) != nil || id.lowercased().hasPrefix("host:") { return id }
          let bare = id.replacingOccurrences(of: #"^[a-z]+://"#, with: "", options: .regularExpression).split(separator: "/").first.map(String.init) ?? id
          let host = SetupScope.normalizedHost(bare)
          return scope.knownHosts.contains(host) ? "host:\(host)" : id
        }
      }
      plan.favorites = sets
    }
    return plan
  }

  // Limits.
  public static let maximumNewWorkspaces = 6
  /// Workspaces setup can see after the plan, at most (or as many as there are, when there are more already).
  public static let maximumWorkspaces = 12
  public static let maximumWorkspaceTitle = 30
  public nonisolated static let maximumFolderName = 24
  public static let maximumPageTitle = 40
  public static let maximumRules = 5
  public static let maximumWhy = 80
  /// A new folder needs this many pages, a divider this many.
  public nonisolated static let minimumFolderPages = 4
  public nonisolated static let minimumDividerPages = 3
  /// A favorite opened within this long is one the person uses: setup keeps it.
  public static let favoriteInUse: TimeInterval = 7 * 24 * 3600

  public static func check(_ plan: SetupPlan, scope: SetupScope, library: BrowserLibrary,
                           now: Date = Date()) -> Result<SetupChange, Failure> {
    var problems: [String] = []
    var change = SetupChange()
    let plan = mended(plan, scope: scope)

    // Pages still in setup's reach (the library may have changed since the scope was read).
    func usable(_ entry: SetupScope.PageEntry) -> Bool {
      guard let ws = entry.page.workspace, SetupScope.isIn(ws), library.workspaces.contains(ws) else { return false }
      // Moved by the person since setup read the library (checked again before Apply): theirs, left where it is.
      guard ws === scope.workspace(entry.workspaceID)?.workspace else { return false }
      return entry.page.parent == nil && FolderLayout.isMain(entry.page) && !entry.page.isFavorite
    }
    func profile(of ws: Workspace) -> UUID { ws.profileID ?? BrowserProfile.personalID }

    // Bookmarks the plan copies, checked against Shelves and what's open as they are now.
    let openAddresses = Self.openAddresses(library)
    var copiedAddresses: Set<String> = []
    var bookmarkPlaced: [String: String] = [:]
    var made: [SetupChange.MadePage] = []
    /// Bookmarks named on their own (they win over a folder that also holds them).
    var directBookmarks: Set<String> = []
    /// A copy of bookmark `id` for `key`, or nil when it's left out (with a note or a problem). `explicit`: named on its
    /// own (else as one of a folder's).
    func copy(_ id: String, in key: String, explicit: Bool) -> BrowserTab? {
      guard let entry = scope.bookmark(id) else {
        problems.append("\(id) isn't a bookmark of this setup.")
        return nil
      }
      if let earlier = bookmarkPlaced[id] {
        if explicit { problems.append("\(id) is placed twice (in \(earlier) and \(key)): place each bookmark once.") }
        return nil
      }
      bookmarkPlaced[id] = key
      guard let live = library.shelfItem(entry.item.id), live.isPage, SetupScope.isReadable(live.url), let url = live.url,
            live.parentID != ShelfItem.unsortedID else {
        note(&change, "\(id) is no longer on Shelves: left out.")
        return nil
      }
      let address = ShelfItem.addressKey(url)
      guard !openAddresses.contains(address) else {
        note(&change, "\(id) is open already: left out.")
        return nil
      }
      guard copiedAddresses.insert(address).inserted else {
        note(&change, "\(id) has the address of another bookmark in the plan: added once.")
        return nil
      }
      let title = live.title.trimmingCharacters(in: .whitespacesAndNewlines)
      let tab = BrowserTab(url: url, title: title.isEmpty ? nil : title)
      if live.keepsTitle, !title.isEmpty { tab.overriddenTitle = title }
      made.append(SetupChange.MadePage(tab: tab, bookmark: live, ref: id))
      return tab
    }
    /// A shelf's or folder's own bookmarks, those not named on their own.
    func copies(of folder: SetupScope.BookmarkFolder, in key: String) -> [BrowserTab] {
      folder.pages.filter { !directBookmarks.contains($0) }.compactMap { copy($0, in: key, explicit: false) }
    }

    // 1. Which ids name pages directly (they win over a group or folder that also holds them).
    var direct: Set<String> = []
    for ws in plan.workspaces {
      for id in ws.pinned ?? [] where id.hasPrefix("p") { direct.insert(id) }
      for item in ws.items ?? [] {
        switch item {
        case .ref(let id) where id.hasPrefix("p"): direct.insert(id)
        case .folder(let folder):
          for id in (folder.pages ?? []) + (folder.dividers ?? []).flatMap(\.pages) where id.hasPrefix("p") { direct.insert(id) }
        default: break
        }
      }
    }
    for set in plan.favorites ?? [] { for id in set.items where id.hasPrefix("p") { direct.insert(id) } }
    for ws in plan.workspaces {
      var ids = ws.pinned ?? []
      for item in ws.items ?? [] {
        switch item {
        case .ref(let id): ids.append(id)
        case .folder(let folder): ids += (folder.pages ?? []) + (folder.dividers ?? []).flatMap(\.pages)
        }
      }
      directBookmarks.formUnion(ids.filter(SetupScope.isBookmarkID))
    }
    for set in plan.favorites ?? [] { directBookmarks.formUnion(set.items.filter(SetupScope.isBookmarkID)) }

    var placedAt: [ObjectIdentifier: String] = [:]
    func place(_ entry: SetupScope.PageEntry, as id: String, in key: String) -> BrowserTab? {
      guard usable(entry) else { return nil }
      if let earlier = placedAt[ObjectIdentifier(entry.page)] {
        problems.append("\(id) is placed twice (in \(earlier) and \(key)): place each page once.")
        return nil
      }
      placedAt[ObjectIdentifier(entry.page)] = key
      return entry.page
    }
    /// The workspace being read's pinned pages: listed again in its items (the setup eval's commonest slip), they're
    /// left where `pinned` puts them rather than refused as placed twice.
    var pinnedHere: Set<String> = []
    /// The pages an id in a list names: a page, or a group's pages not named on their own.
    func pages(_ id: String, in key: String, by: String) -> [BrowserTab] {
      if by != "locked", pinnedHere.contains(id) { return [] }
      if SetupScope.isBookmarkID(id) { return copy(id, in: key, explicit: true).map { [$0] } ?? [] }
      if SetupScope.isBookmarkFolderID(id) {
        guard let folder = scope.bookmarkFolder(id) else {
          problems.append("\(id) in \(by) isn't a shelf or bookmark folder of this setup.")
          return []
        }
        return copies(of: folder, in: key)
      }
      if let entry = scope.page(id) {
        return place(entry, as: id, in: key).map { [$0] } ?? []
      }
      if let group = scope.group(id) {
        return group.pages.filter { !direct.contains($0) }.compactMap { pid in scope.page(pid).flatMap { place($0, as: pid, in: key) } }
      }
      if id.hasPrefix("f") {
        problems.append("\(id) is a folder: put it in items as {\"folder\": \"\(id)\"}, not in \(by).")
      } else {
        problems.append("\(id) in \(by) isn't a page or group of this setup.")
      }
      return []
    }
    /// An existing folder as an entry: its pages and dividers as they are (those placed on their own elsewhere aside), the
    /// pages the plan adds loose in it, the plan's new dividers, and its name and icon.
    func existingFolder(_ folder: PageFolder, pages folderPages: [String], adding added: [BrowserTab], dividers planned: [SetupPlan.DividerPlan],
                        newDividers given: [SetupChange.DividerTarget] = [], in key: String, name: String, icon: String?) -> SetupChange.Entry {
      var underDividers: [ObjectIdentifier: [BrowserTab]] = [:]
      var loose: [BrowserTab] = []
      for pid in folderPages where !direct.contains(pid) {
        guard let pageEntry = scope.page(pid), let page = place(pageEntry, as: pid, in: key) else { continue }
        if let divider = FolderLayout.divider(of: page) {
          underDividers[ObjectIdentifier(divider), default: []].append(page)
        } else {
          loose.append(page)
        }
      }
      loose += added
      var dividers = folder.dividers.map { divider in
        SetupChange.DividerTarget(existing: divider, name: divider.name, pages: underDividers[ObjectIdentifier(divider)] ?? [])
      }
      for divider in planned {
        let dividerPages = divider.pages.flatMap { pages($0, in: key, by: "a divider") }
        dividers += self.dividers(named: divider.name, pages: dividerPages, in: name, loose: &loose, change: &change)
      }
      dividers += given
      let folderIcon = icon.flatMap { isIcon($0) ? $0 : nil } ?? folder.icon
      return .folder(.init(existing: folder, name: name, icon: folderIcon, pages: loose, dividers: dividers))
    }

    // 2. Workspaces.
    var keys: Set<String> = []
    var newKeys: [String: (id: UUID, profile: UUID?)] = [:]
    var usedFolders: Set<String> = []
    for wsPlan in plan.workspaces {
      let key: String
      var target: SetupChange.Target
      var existing: Workspace?
      if let ws = wsPlan.ws, wsPlan.new == nil {
        guard let entry = scope.workspace(ws) else {
          problems.append("\(ws) isn't a workspace of this setup (private, quick and shared workspaces aren't).")
          continue
        }
        guard library.workspaces.contains(entry.workspace), SetupScope.isIn(entry.workspace) else {
          note(&change, "\(ws) was closed or archived meanwhile: left out.")
          continue
        }
        key = ws
        existing = entry.workspace
        target = .existing(entry.workspace)
      } else if let new = wsPlan.new, wsPlan.ws == nil {
        guard new.hasPrefix("n"), scope.workspace(new) == nil else {
          problems.append("A new workspace's id starts with n (\"n1\"); \(new) doesn't.")
          continue
        }
        key = new
        target = .new(id: UUID(), profileID: nil)
      } else {
        problems.append("Each workspace has either \"ws\" (one there is) or \"new\" (\"n1\"), not both or neither.")
        continue
      }
      guard keys.insert(key).inserted else {
        problems.append("\(key) is listed twice in workspaces.")
        continue
      }

      // Title and icon.
      let fallbackTitle = existing?.title ?? ""
      var title = clean(wsPlan.title) ?? fallbackTitle
      if title.isEmpty {
        problems.append("\(key) needs a title.")
        continue
      }
      if title.count > maximumWorkspaceTitle {
        title = String(title.prefix(maximumWorkspaceTitle)).trimmingCharacters(in: .whitespaces)
        note(&change, "\(key)'s title was cut to \(maximumWorkspaceTitle) characters.")
      }
      var icon = existing?.icon
      if let wanted = clean(wsPlan.icon) {
        if isIcon(wanted) { icon = wanted } else { note(&change, "\(key)'s icon \"\(wanted)\" isn't one emoji or symbol: kept \(icon ?? "none").") }
      }

      // Pages, in order.
      var pinned: [BrowserTab] = []
      pinnedHere = []
      for id in wsPlan.pinned ?? [] { pinned += pages(id, in: key, by: "locked") }
      pinnedHere = Set(wsPlan.pinned ?? [])
      var entries: [SetupChange.Entry] = []
      for item in wsPlan.items ?? [] {
        switch item {
        case .ref(let id):
          entries += pages(id, in: key, by: "items").map(SetupChange.Entry.page)
        case .folder(let folderPlan):
          if let entry = scope.folder(folderPlan.folder) {
            guard usedFolders.insert(entry.id).inserted else {
              problems.append("\(entry.id) is placed twice.")
              continue
            }
            guard entry.folder.workspace != nil else { continue }
            var added: [BrowserTab] = []
            for id in folderPlan.pages ?? [] { added += pages(id, in: key, by: "\(entry.id)'s pages") }
            let name = clean(folderPlan.title).map { String($0.prefix(maximumFolderName)) } ?? entry.folder.name
            entries.append(existingFolder(entry.folder, pages: entry.pages, adding: added, dividers: folderPlan.dividers ?? [], in: key,
                                          name: name, icon: clean(folderPlan.icon)))
          } else if folderPlan.folder.range(of: #"^f\d+$"#, options: .regularExpression) != nil {
            problems.append("\(folderPlan.folder) isn't a folder of this setup.")
          } else {
            // A new folder (or the one of that name in this workspace); from a bookmark folder (bf…), named as it is
            // unless the plan names it, with its bookmarks.
            var fromBookmarks: SetupScope.BookmarkFolder?
            if SetupScope.isBookmarkFolderID(folderPlan.folder) {
              guard let folder = scope.bookmarkFolder(folderPlan.folder) else {
                problems.append("\(folderPlan.folder) isn't a shelf or bookmark folder of this setup.")
                continue
              }
              fromBookmarks = folder
            }
            guard var name = fromBookmarks.map({ clean(folderPlan.title) ?? $0.name }) ?? clean(folderPlan.folder), !name.isEmpty else {
              problems.append("A folder in \(key) needs a name.")
              continue
            }
            if name.count > maximumFolderName { name = String(name.prefix(maximumFolderName)).trimmingCharacters(in: .whitespaces) }
            var loose: [BrowserTab] = fromBookmarks.map { copies(of: $0, in: key) } ?? []
            for id in folderPlan.pages ?? [] { loose += pages(id, in: key, by: "folder \(name)") }
            var dividers: [SetupChange.DividerTarget] = []
            for divider in folderPlan.dividers ?? [] {
              let dividerPagesList = divider.pages.flatMap { pages($0, in: key, by: "a divider") }
              dividers += self.dividers(named: divider.name, pages: dividerPagesList, in: name, loose: &loose, change: &change)
            }
            // Named as a folder the workspace has: that one, with its pages (any folder of that name, in setup's scope or
            // not: a second folder of the same name is never made).
            if let same = existing?.folders.first(where: { Self.key($0.displayName) == Self.key(name) }) {
              let sameEntry = scope.folders.first { $0.folder === same }
              if let sameEntry, !usedFolders.insert(sameEntry.id).inserted {
                problems.append("Folder \(name) is placed twice in \(key).")
                continue
              }
              entries.append(existingFolder(same, pages: sameEntry?.pages ?? [], adding: loose, dividers: [], newDividers: dividers, in: key,
                                            name: same.name, icon: clean(folderPlan.icon)))
              continue
            }
            let all = loose + dividers.flatMap(\.pages)
            if all.count < minimumFolderPages {
              note(&change, "Folder \(name) had \(all.count) pages (a folder needs \(minimumFolderPages)): kept them loose.")
              entries += all.map(SetupChange.Entry.page)
              continue
            }
            let folderIcon = clean(folderPlan.icon).flatMap { isIcon($0) ? $0 : nil }
            entries.append(.folder(.init(existing: nil, name: name, icon: folderIcon, pages: loose, dividers: dividers,
                                         fromBookmarks: fromBookmarks != nil)))
          }
        }
      }

      // One profile per workspace: a page moved to another one would be signed out of its site. Copies of bookmarks have
      // none yet: they take the workspace's.
      let placed = pinned + entries.flatMap(\.pages)
      let copiesSoFar = Set(made.map { ObjectIdentifier($0.tab) })
      let placedOpen = placed.filter { !copiesSoFar.contains(ObjectIdentifier($0)) }
      let wsProfile: UUID
      if let existing {
        wsProfile = profile(of: existing)
      } else if let first = placedOpen.first?.workspace {
        wsProfile = profile(of: first)
      } else if let name = wsPlan.profile, let named = Self.profile(named: name, in: library) {
        wsProfile = named
      } else {
        wsProfile = library.defaultProfile.id
      }
      let strangers = placedOpen.filter { $0.workspace.map(profile(of:)) != wsProfile }
      if !strangers.isEmpty {
        let ids = strangers.prefix(5).compactMap { page in scope.pages.first { $0.page === page }?.id }.joined(separator: ", ")
        problems.append("\(ids) are on another profile than \(key): pages can't move between profiles (they'd be signed out of their sites).")
      }
      if case .new(let id, _) = target {
        target = .new(id: id, profileID: wsProfile == BrowserProfile.personalID ? nil : wsProfile)
        newKeys[key] = (id, wsProfile)
        if placed.isEmpty { problems.append("\(key) is new but gets no pages.") }
      }
      let why = clean(wsPlan.why).map { String($0.prefix(maximumWhy)) }
      change.workspaces.append(.init(key: key, target: target, title: title, icon: icon, why: why, pinned: pinned, entries: entries))
    }
    if newKeys.count > maximumNewWorkspaces {
      problems.append("At most \(maximumNewWorkspaces) new workspaces; the plan makes \(newKeys.count).")
    }

    // 3. Favorites.
    var setsSeen: Set<String> = []
    for setPlan in plan.favorites ?? [] {
      guard let set = scope.favoriteSet(setPlan.set) else {
        problems.append("\(setPlan.set) isn't a set of favorites of this setup.")
        continue
      }
      guard setsSeen.insert(set.id).inserted else { problems.append("\(set.id) is listed twice in applets."); continue }
      var items: [SetupChange.FavoriteItem] = []
      var kept: Set<ObjectIdentifier> = []
      var hosts: Set<String> = []
      for id in setPlan.items {
        if let favorite = scope.favorite(id) {
          guard favorite.setID == set.id else { problems.append("\(id) is in \(favorite.setID), not \(set.id)."); continue }
          guard favorite.tab.isFavorite, kept.insert(ObjectIdentifier(favorite.tab)).inserted else { continue }
          items.append(.keep(favorite.tab))
          if !favorite.host.isEmpty { hosts.insert(favorite.host) }
        } else if let entry = scope.page(id) {
          guard let page = place(entry, as: id, in: set.id) else { continue }
          guard page.workspace?.editableFavoriteScope == set.scope else {
            problems.append("\(id) is on another profile than \(set.id)'s favorites.")
            continue
          }
          items.append(.page(page))
          if !entry.host.isEmpty { hosts.insert(entry.host) }
        } else if SetupScope.isBookmarkID(id) {
          guard let entry = scope.bookmark(id) else { problems.append("\(id) in \(set.id) isn't a bookmark of this setup."); continue }
          guard !hosts.contains(entry.host), let tab = copy(id, in: set.id, explicit: true) else { continue }
          hosts.insert(entry.host)
          items.append(.bookmark(tab))
        } else if id.lowercased().hasPrefix("host:") {
          let host = SetupScope.normalizedHost(String(id.dropFirst(5)))
          guard !host.isEmpty, scope.knownHosts.contains(host), let url = URL(string: "https://\(host)/") else {
            problems.append("\(id) isn't one of the person's sites: a favorite's site must be one they have open or visited.")
            continue
          }
          guard hosts.insert(host).inserted else { continue }
          items.append(.site(host: host, url: url))
        } else {
          problems.append("\(id) in \(set.id) isn't a favorite, a page, a bookmark or host:<site>.")
        }
      }
      // "Favorite rows" here, as applying adds only while the set is under them (after the ones leaving have gone); a set
      // that already has more (its rows went down, or another Mac's) keeps the ones the plan keeps, with nothing new.
      let keeps = items.filter { if case .keep = $0 { return true } else { return false } }.count
      let holds = min(BrowserLibrary.favoriteCeiling, max(library.favoriteLimit, keeps))
      if items.count > holds {
        problems.append("\(set.id) can hold \(holds) favorites; the plan gives it \(items.count).")
      }
      let removed = set.favorites.compactMap { scope.favorite($0)?.tab }.filter { $0.isFavorite && !kept.contains(ObjectIdentifier($0)) }
      // Favorites in use stay: setup doesn't replace a favorite the person is using.
      let inUse = removed.filter { tab in tab.lastAccessed.map { now.timeIntervalSince($0) < favoriteInUse } ?? false }
      if !inUse.isEmpty {
        let ids = inUse.compactMap { tab in scope.favorites.first { $0.tab === tab }?.id }.joined(separator: ", ")
        problems.append("\(ids) were opened this week: keep the favorites the person uses.")
      }
      let why = clean(setPlan.why).map { String($0.prefix(maximumWhy * 2)) }
      if !removed.isEmpty && why == nil {
        problems.append("\(set.id) replaces favorites: say why in its \"why\".")
      }
      let changes = !removed.isEmpty || items.contains { if case .keep = $0 { false } else { true } }
        || items.compactMap { if case .keep(let tab) = $0 { tab } else { nil } } != set.favorites.compactMap({ scope.favorite($0)?.tab })
      if changes {
        change.favorites.append(.init(scope: set.scope, name: set.name, items: items, removed: removed, why: why))
      }
    }

    // Copies, counted once a folder's are known and those left out are dropped.
    if made.count > maximumBookmarkPages {
      problems.append("The plan adds \(made.count) bookmarks as pages and favorites; a setup adds at most \(maximumBookmarkPages): add only the few the person would open from each workspace.")
    }
    let madeSet = Set(made.map { ObjectIdentifier($0.tab) })

    // 4. Archive: only workspaces the plan leaves without pages.
    for key in plan.archive ?? [] {
      guard let entry = scope.workspace(key), library.workspaces.contains(entry.workspace) else {
        problems.append("\(key) isn't a workspace of this setup to archive.")
        continue
      }
      let staying = entry.workspace.tabs.filter { page in
        !page.isFreshNewPage && (page.parent == nil ? placedAt[ObjectIdentifier(page)].map { $0 == key } ?? true
                                                     : placedAt[ObjectIdentifier(page.parent!)].map { $0 == key } ?? true)
      }
      // Copies the plan puts there keep it too.
      let copiesThere = change.workspaces.first { $0.key == key }?.pages.filter { madeSet.contains(ObjectIdentifier($0)) }.count ?? 0
      if !staying.isEmpty || copiesThere > 0 {
        note(&change, "\(key) still has \(staying.count + copiesThere) pages after the plan: not archived (only a workspace left empty is).")
        continue
      }
      if !change.archive.contains(entry.workspace) { change.archive.append(entry.workspace) }
    }

    // 5. Link rules (links from other apps), only for the person's sites.
    let archivedKeys = Set(change.archive.compactMap { ws in scope.workspaces.first { $0.workspace === ws }?.id })
    if (plan.rules ?? []).count > maximumRules { note(&change, "Only the first \(maximumRules) link rules were kept.") }
    for rulePlan in (plan.rules ?? []).prefix(maximumRules) {
      let match: LinkRule.Match
      let text: String
      if let contains = clean(rulePlan.contains), rulePlan.exactly == nil {
        match = .contains
        text = contains
      } else if let exactly = clean(rulePlan.exactly), rulePlan.contains == nil {
        match = .exactly
        text = exactly
      } else {
        problems.append("A rule has either \"contains\" or \"exactly\".")
        continue
      }
      guard isKnownSite(text, in: scope.knownHosts) else {
        problems.append("The rule for \(text) isn't for one of the person's sites.")
        continue
      }
      let workspaceID: UUID
      if let entry = scope.workspace(rulePlan.to) {
        guard !archivedKeys.contains(entry.id) else { problems.append("A rule sends links to \(entry.id), which the plan archives."); continue }
        workspaceID = entry.workspace.id
      } else if let new = newKeys[rulePlan.to] {
        workspaceID = new.id
      } else {
        problems.append("A rule sends links to \(rulePlan.to), which isn't a workspace of the plan.")
        continue
      }
      let rule = LinkRule(match: match, text: text, workspaceID: workspaceID)
      let replacing = library.linkRules.first { $0.key == rule.key }
      if let replacing, replacing.workspaceID == workspaceID { continue }
      change.rules.append(.init(rule: rule, workspaceKey: rulePlan.to, replacing: replacing))
    }

    // 6. Page names.
    for (id, wanted) in (plan.titles ?? [:]).sorted(by: { $0.key < $1.key }) {
      guard let entry = scope.page(id) else { problems.append("\(id) in titles isn't a page of this setup."); continue }
      guard usable(entry) else { continue }
      if entry.page.overriddenTitle != nil {
        note(&change, "\(id) has a name the person gave it: kept.")
        continue
      }
      guard let title = clean(wanted), !title.isEmpty else { continue }
      change.titles.append((entry.page, String(title.prefix(maximumPageTitle))))
    }

    // 7. Order: the plan's, then the others as they are.
    var order: [String] = []
    // No order in the plan: the workspaces keep theirs, new ones after (listing a workspace never moves it up).
    if (plan.order ?? []).isEmpty {
      for entry in scope.workspaces where !archivedKeys.contains(entry.id) && library.workspaces.contains(entry.workspace) { order.append(entry.id) }
    }
    for key in plan.order ?? [] {
      guard scope.workspace(key) != nil || newKeys[key] != nil else {
        problems.append("\(key) in order isn't a workspace of the plan.")
        continue
      }
      if !order.contains(key) && !archivedKeys.contains(key) { order.append(key) }
    }
    for target in change.workspaces where !order.contains(target.key) && !archivedKeys.contains(target.key) { order.append(target.key) }
    for entry in scope.workspaces where !order.contains(entry.id) && !archivedKeys.contains(entry.id)
      && library.workspaces.contains(entry.workspace) { order.append(entry.id) }
    let before = scope.workspaces.filter { library.workspaces.contains($0.workspace) }.map(\.id)
    if order.count > max(maximumWorkspaces, before.count) {
      problems.append("At most \(max(maximumWorkspaces, before.count)) workspaces; the plan has \(order.count).")
    }
    if order != before || !newKeys.isEmpty { change.order = order }

    if !problems.isEmpty { return .failure(Failure(problems: problems)) }
    change.made = made
    // Drop workspaces the plan lists but doesn't change.
    change.workspaces.removeAll { target in
      guard let ws = target.workspace else { return false }
      return !changes(target, ws)
    }
    if change.isEmpty && change.order.isEmpty { return .failure(Failure(problems: ["The plan changes nothing."])) }
    return .success(change)
  }

  // MARK: Pieces

  private static func dividers(named name: String, pages: [BrowserTab], in folder: String, loose: inout [BrowserTab],
                               change: inout SetupChange) -> [SetupChange.DividerTarget] {
    guard let clean = clean(name), !clean.isEmpty, pages.count >= minimumDividerPages else {
      if !pages.isEmpty {
        note(&change, "A divider in \(folder) had \(pages.count) pages (a divider needs \(minimumDividerPages)): kept them in the folder.")
      }
      loose += pages
      return []
    }
    return [.init(existing: nil, name: String(clean.prefix(maximumFolderName)), pages: pages)]
  }

  /// Whether the target differs from the workspace as it is: a name or icon, its pages, their order, locks, folders.
  private static func changes(_ target: SetupChange.WorkspaceTarget, _ ws: Workspace) -> Bool {
    if target.title != (ws.title ?? "") || target.icon != ws.icon { return true }
    if target.pinned.contains(where: { !$0.pinned }) { return true }
    let now = SetupScope.movablePages(in: ws)
    let placed = target.pages
    if placed.contains(where: { $0.workspace !== ws }) { return true }
    // The same pages in the same order at the top, in the same folders.
    if Array(now.prefix(placed.count)) != placed { return true }
    for entry in target.entries {
      switch entry {
      case .page(let page): if page.folderID != nil { return true }
      case .folder(let folder):
        guard let existing = folder.existing, existing.workspace === ws, folder.name == existing.name, folder.icon == existing.icon else { return true }
        if folder.dividers.contains(where: { $0.existing == nil }) { return true }
        for page in folder.pages where page.folderID != existing.id || page.dividerID != nil { return true }
        for divider in folder.dividers { for page in divider.pages where page.dividerID != divider.existing?.id { return true } }
      }
    }
    return false
  }

  static func note(_ change: inout SetupChange, _ note: String) { change.notes.append(note) }

  /// Every address open outside private workspaces, pages and favorites, as Shelves compares them: a bookmark at one of
  /// these is open already.
  static func openAddresses(_ library: BrowserLibrary) -> Set<String> {
    var out: Set<String> = []
    for ws in library.workspaces where !ws.isPrivate { for tab in ws.tabs { if let url = tab.url { out.insert(ShelfItem.addressKey(url)) } } }
    for tab in library.allFavorites { if let url = tab.url { out.insert(ShelfItem.addressKey(url)) } }
    return out
  }

  /// A profile by its name, as a structure gives it ("Personal" for the first).
  static func profile(named name: String, in library: BrowserLibrary) -> UUID? {
    if let profile = library.profiles.first(where: { Self.key($0.name) == Self.key(name) }) { return profile.id }
    return Self.key(name) == Self.key(BrowserProfile.personalName) ? BrowserProfile.personalID : nil
  }

  static func clean(_ text: String?) -> String? {
    guard let text else { return nil }
    let cleaned = text.replacingOccurrences(of: #"[\n\r\t]+"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? nil : cleaned
  }

  /// One emoji, or an SF Symbol's name ("folder.fill").
  static func isIcon(_ text: String) -> Bool {
    text.isSingleEmoji || (text.count <= 40 && text.range(of: #"^[a-z0-9]+(\.[a-z0-9]+)*$"#, options: .regularExpression) != nil)
  }

  /// A rule's text names one of the person's sites: its host (before any "/") is one of them, or a domain above one
  /// ("google.com" for docs.google.com).
  /// A link rule's text names one of the person's sites: a host they have, or that host's registrable domain
  /// ("linear.app" for "acme.linear.app"). Never a public suffix ("co.uk") or a domain many unrelated sites share
  /// (`sharedSites`: "github.io", "google.com"), which would send far more than that site's links.
  static func isKnownSite(_ text: String, in hosts: Set<String>) -> Bool {
    var rest = text.lowercased()
    if let scheme = rest.range(of: "://") { rest = String(rest[scheme.upperBound...]) }
    let host = SetupScope.normalizedHost(String(rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }))
    guard host.contains("."), host.count >= 4, !sharedSites.contains(host), let ascii = PublicSuffixList.asciiHost(host) else { return false }
    let list = PublicSuffixList.bundled
    // A public suffix ("co.uk", "github.io") has no registrable domain of its own.
    guard let site = list.registrableDomain(of: ascii) else { return false }
    if hosts.contains(host) { return true }
    // Only a whole registrable domain stands for the hosts under it.
    guard site == ascii else { return false }
    return hosts.contains { known in PublicSuffixList.asciiHost(known).flatMap(list.registrableDomain(of:)) == ascii }
  }

  /// Domains whose sites belong to many different people or products: a rule for one would catch them all.
  static let sharedSites: Set<String> = [
    "google.com", "github.io", "githubusercontent.com", "microsoft.com", "office.com", "live.com", "apple.com",
    "icloud.com", "amazon.com", "amazonaws.com", "cloudfront.net", "azurewebsites.net", "sharepoint.com", "atlassian.net",
    "vercel.app", "netlify.app", "pages.dev", "web.app", "firebaseapp.com", "herokuapp.com", "blogspot.com", "wordpress.com",
    "substack.com", "medium.com", "tumblr.com", "notion.site", "myshopify.com", "wixsite.com", "squarespace.com",
  ]

  /// A folder's, divider's or profile's name as names are compared: case doesn't count.
  nonisolated static func key(_ name: String) -> String { name.lowercased() }
}
