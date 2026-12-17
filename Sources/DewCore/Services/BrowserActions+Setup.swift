import Foundation

/// Applying a setup (`SetupChange`, checked by `SetupPlanCheck`) in one go, and its one Undo (`SetupRecord`). Quiet:
/// the library's own calls, as the import uses, so no step shows a toast or pushes an undo of its own; the caller shows
/// one toast and registers one Undo (`registerSetupUndo`). Everything happens in one pass on the main actor, so it's
/// saved, and synced, as one batch of changes.
extension BrowserActions {
  /// Makes the whole change. The order keeps a half-done state sensible for another Mac that syncs in the middle: new
  /// workspaces, favorites, pages and folders, names, rules, then archive and order.
  @discardableResult
  public func applySetup(_ change: SetupChange, scope: SetupScope, now: Date = Date()) -> SetupRecord {
    var record = SetupRecord(date: now)
    record.order = library.workspaces.filter(SetupScope.isIn).map(\.id)
    // Pages made from bookmarks: put in unloaded, and never the page shown.
    let made = Set(change.made.map { ObjectIdentifier($0.tab) })
    let shownBefore = library.activeFavorite == nil ? library.currentWorkspace?.activeTab : nil
    var touched: [Workspace] = []
    func touch(_ ws: Workspace?) { if let ws, !touched.contains(ws) { touched.append(ws) } }
    var noted = Set<UUID>()
    func noteBefore(_ page: BrowserTab) {
      guard let ws = page.workspace, noted.insert(page.id).inserted else { return }
      let roots = ws.tabs.filter { $0.parent == nil }
      let above = roots.firstIndex(of: page).flatMap { $0 > 0 ? roots[$0 - 1].id : nil }
      record.pages.append(.init(page: page.id, workspace: ws.id, above: above, folder: page.folderID, divider: page.dividerID,
                                pinned: page.pinned, pinnedURL: page.pinnedURL))
    }

    // Workspaces, by the plan's ids.
    var resolved: [String: Workspace] = [:]
    for entry in scope.workspaces { resolved[entry.id] = entry.workspace }
    for target in change.workspaces {
      guard case .new(let id, let profileID) = target.target else { continue }
      let ws = Workspace(id: id, title: target.title, icon: target.icon)
      ws.profileID = profileID
      library.insertIntoWorkspaces(ws, at: CreateWorkspaceUseCase.insertionIndex(in: library))
      resolved[target.key] = ws
      record.made.append(id)
    }

    // Favorites: those leaving go back to a workspace as pages first (never closed), then the new ones.
    for set in change.favorites {
      var setRecord = SetupRecord.FavoriteSetChange(scope: set.scope.storageKey, before: library.favorites(in: set.scope).map(\.id),
                                                  fromPages: [], made: [], removed: [])
      for tab in set.removed where tab.isFavorite {
        guard let destination = setupFavoriteDestination(for: tab, scope: set.scope, change: change, resolved: resolved) else { continue }
        if library.activeFavorite === tab { library.activeFavorite = nil }
        library.removeFavorite(tab)
        tab.favoriteOrigin = nil
        if !tab.pinned { tab.pinnedURL = nil }  // the favorite's home address (`unfavorite`)
        destination.insertIntoTabs(tab, at: destination.tabs.count)
        if destination.primaryTab == nil { destination.primaryTab = tab }
        setRecord.removed.append(tab.id)
        setRecord.removedTo[tab.id] = destination.id
        touch(destination)
      }
      var wanted: [BrowserTab] = []
      for item in set.items {
        switch item {
        case .keep(let tab):
          wanted.append(tab)
        case .page(let page):
          let source = page.workspace
          noteBefore(page)
          if makeFavorite(page) {
            setRecord.fromPages.append(page.id)
            wanted.append(page)
            touch(source)
          }
        case .site(let host, let url):
          guard library.favoritePlacesLeft(in: set.scope) > 0 else { continue }
          let tab = BrowserTab(url: url, title: host)
          library.insertFavorite(tab, in: set.scope)
          setRecord.made.append(tab.id)
          wanted.append(tab)
        case .bookmark(let tab):
          guard library.favoritePlacesLeft(in: set.scope) > 0, tab.workspace == nil, !tab.isFavorite else { continue }
          library.insertFavorite(tab, in: set.scope)
          setRecord.made.append(tab.id)
          wanted.append(tab)
        }
      }
      for (i, tab) in wanted.enumerated() where tab.favoriteScope == set.scope { library.moveFavorite(tab, to: i) }
      record.favorites.append(setRecord)
    }

    // Names and icons.
    for target in change.workspaces {
      guard let ws = target.workspace, ws.title != target.title || ws.icon != target.icon else { continue }
      record.names.append(.init(workspace: ws.id, title: ws.title, icon: ws.icon, newTitle: target.title, newIcon: target.icon))
      ws.title = target.title
      ws.icon = target.icon
    }

    // Pages and folders.
    for target in change.workspaces { for page in target.pages { noteBefore(page) } }
    for target in change.workspaces {
      guard let ws = resolved[target.key] else { continue }
      touch(ws)
      // Pages from other workspaces come over first, with their subpages; copies of bookmarks go in, unloaded.
      for page in target.pages where page.workspace !== ws {
        if page.workspace == nil, made.contains(ObjectIdentifier(page)) {
          ws.addToTabs(page)
          continue
        }
        touch(page.workspace)
        moveQuietly(page, to: ws)
      }
      for page in target.pinned {
        page.setMembership(nil)
        // (Not a New Page: it can't be pinned, `PinnedSection.canPin`.)
        if !page.pinned, !page.isNewPage {
          page.pinned = true
          page.pinnedURL = page.url
        }
      }
      for entry in target.entries {
        switch entry {
        case .page(let page):
          page.setMembership(nil)
        case .folder(let plan):
          let folder: PageFolder
          if let existing = plan.existing {
            folder = existing
            let from = existing.workspace
            if from !== ws {
              touch(from)
              from?.removeFolder(existing)
              ws.insertFolder(existing)
            }
            record.folders.append(.init(folder: existing.id, from: from?.id ?? ws.id, to: ws.id, name: existing.name,
                                        icon: existing.icon, newName: plan.name, newIcon: plan.icon))
            if existing.name != plan.name { existing.name = plan.name }
            if existing.icon != plan.icon { existing.icon = plan.icon }
          } else {
            folder = PageFolder(name: plan.name, icon: plan.icon)
            ws.insertFolder(folder)
            record.madeFolders.append(folder.id)
          }
          for page in plan.pages { page.setMembership(FolderMembership(folderID: folder.id)) }
          for dividerPlan in plan.dividers {
            let divider: PageDivider
            if let existing = dividerPlan.existing, folder.dividers.contains(existing) {
              divider = existing
            } else {
              divider = PageDivider(name: dividerPlan.name)
              folder.insertDivider(divider, at: folder.dividers.count)
              record.madeDividers.append(divider.id)
            }
            for page in dividerPlan.pages { page.setMembership(FolderMembership(folderID: folder.id, dividerID: divider.id)) }
          }
        }
      }
      // The plan's pages first, in its order; the workspace's others after them, as they were.
      let placed = target.pages
      let isPlaced = Set(placed.map(ObjectIdentifier.init))
      let roots = placed + ws.tabs.filter { $0.parent == nil && !isPlaced.contains(ObjectIdentifier($0)) }
      PageOrder.reorder(ws, roots: roots)
    }

    // Page names.
    for (page, title) in change.titles where page.overriddenTitle == nil {
      record.titles.append(.init(page: page.id, title: page.overriddenTitle, newTitle: title))
      page.overriddenTitle = title
    }

    // Rules.
    for target in change.rules {
      if let replacing = target.replacing { record.rulesReplaced.append(replacing) }
      let saved = library.saveLinkRule(target.rule)
      record.rulesAdded.append(saved.id)
      record.rulesMade.append(saved)
    }

    // What setup placed, where it is now (copies of bookmarks apart: Put it back takes them away, untouched).
    var madePages: [SetupRecord.MadePage] = []
    for target in change.workspaces {
      guard let ws = resolved[target.key] else { continue }
      for page in target.pages where page.workspace === ws {
        if made.contains(ObjectIdentifier(page)) {
          madePages.append(.init(page: page.id, workspace: ws.id, folder: page.folderID, divider: page.dividerID, pinned: page.pinned,
                                 url: page.url, title: page.title, ownTitle: page.overriddenTitle))
          continue
        }
        record.after.append(.init(page: page.id, workspace: ws.id, folder: page.folderID, divider: page.dividerID, pinned: page.pinned))
      }
    }
    if !madePages.isEmpty { record.madePages = madePages }
    record.movedPages = record.after.filter { after in record.pages.first { $0.page == after.page }?.workspace != after.workspace }.count
      + record.favorites.reduce(0) { $0 + $1.fromPages.count }

    // Archive the workspaces left empty. The one shown goes to another, never to a copy of a bookmark there.
    for ws in change.archive where library.workspaces.contains(ws) {
      guard ws.tabs.allSatisfy(\.isFreshNewPage) else { continue }
      if library.currentWorkspace === ws {
        for other in library.workspaces where other !== ws && other.tabs.contains(where: { made.contains(ObjectIdentifier($0)) }) {
          showsNoCopy(other, avoiding: made)
        }
        if let next = resolved.values.first(where: { $0 !== ws && library.workspaces.contains($0) && !change.archive.contains($0) }) {
          goToWorkspace(next, userInitiated: false)
        } else {
          goToLastAccessedWorkspace()
        }
      }
      for tab in ws.tabs { fx.unload(tab) }
      WorkspaceArchivalUseCase.detachPagePreferences(for: ws, in: library)
      WorkspaceArchivalUseCase.archive(ws, in: library, timestamp: now)
      record.archived.append(ws.id)
    }

    // The order: the plan's, in the places setup's workspaces had (others, like private ones, keep theirs).
    if !change.order.isEmpty {
      let wanted = change.order.compactMap { resolved[$0] }.filter { library.workspaces.contains($0) }
      reorderSetupWorkspaces(wanted)
    }

    record.orderAfter = library.workspaces.filter(SetupScope.isIn).map(\.id)

    // Tidy up every workspace touched: folders together, no page naming a folder that left, a page on screen.
    for ws in touched { settleAfterSetup(ws, avoiding: made) }
    record.workspacesTouched = touched.filter { library.workspaces.contains($0) }.count
    unloadUnshownFavorites()
    // The page that was on screen, wherever it went (a new workspace, say): still on screen.
    if let shownBefore, let ws = shownBefore.workspace, ws !== library.currentWorkspace {
      goToTab(shownBefore, userInitiated: false)
    }
    // When setup's favorites were last shown as it finished: opening one later is the person's.
    for set in record.favorites {
      for id in set.made + set.fromPages {
        if let seen = library.tab(withID: id)?.lastAccessed { record.favoritesSeen[id] = seen }
      }
    }
    return record
  }

  /// Registers the one Undo for `record` (⌘Z right after, the toast's Undo). `didUndo`: the record's done (forget it).
  /// `isDue`: the setup hasn't been put back another way since (the chat's Put it back), so ⌘Z doesn't undo it twice.
  public func registerSetupUndo(_ record: SetupRecord, isDue: @escaping @MainActor () -> Bool = { true },
                                didUndo: @escaping @MainActor () -> Void = {}) {
    // Unknown: setup's undo reaches workspaces, favorites and pages it made or moved.
    fx.registerUndo(title: "Setup", menuName: "Setup", stack: false, scope: .unknown, undo: { [weak self] in
      guard isDue() else { return }
      self?.undoSetup(record)
      didUndo()
    }, cleanup: nil)
  }

  /// Takes back what `record` did and nothing else (see `SetupRecord`).
  public func undoSetup(_ record: SetupRecord) {
    var touched: [Workspace] = []
    func touch(_ ws: Workspace?) { if let ws, !touched.contains(ws) { touched.append(ws) } }
    let shownBefore = library.activeFavorite == nil ? library.currentWorkspace?.activeTab : nil

    // Rules: setup's go; ones they replaced come back.
    for id in record.rulesAdded {
      guard let rule = library.linkRules.first(where: { $0.id == id }) else { continue }
      // Changed since (its text, its match, its workspace): the person's now.
      if let made = record.rulesMade.first(where: { $0.id == id }),
         made.text != rule.text || made.match != rule.match || made.workspaceID != rule.workspaceID { continue }
      if var old = record.rulesReplaced.first(where: { $0.key == rule.key }) {
        old.id = id
        library.updateLinkRule(old)
      } else {
        library.removeLinkRule(id: id)
      }
    }

    // Archived workspaces come back where they were.
    for id in record.archived {
      guard let ws = library.archivedWorkspaces.first(where: { $0.id == id }) else { continue }
      // After the workspace that was above it, when that's there; else first among setup's.
      let above = record.order.prefix { $0 != id }.reversed().lazy.compactMap { pid in self.library.workspaces.firstIndex { $0.id == pid } }.first
      let index = above.map { $0 + 1 } ?? library.workspaces.firstIndex(where: SetupScope.isIn) ?? library.workspaces.count
      WorkspaceArchivalUseCase.restoreArchived(ws, in: library, originalIndex: index)
      touch(ws)
    }

    // Page names still setup's.
    for title in record.titles {
      guard let page = library.tab(withID: title.page), page.overriddenTitle == title.newTitle else { continue }
      page.overriddenTitle = title.title
    }

    // Favorites: setup's go, the pages they were go back, the ones they replaced come back. One the person opened since is
    // theirs, and stays; so is a replaced one they pinned or filed since.
    let beforeByPage = Dictionary(record.pages.map { ($0.page, $0) }, uniquingKeysWith: { a, _ in a })
    func usedSince(_ tab: BrowserTab) -> Bool {
      guard let last = tab.lastAccessed else { return false }
      return last > max(record.date, record.favoritesSeen[tab.id] ?? record.date).addingTimeInterval(5)
    }
    var returning: [BrowserTab] = []
    var destinations: [UUID: Workspace] = [:]
    for set in record.favorites {
      guard let scope = FavoriteScope(storageKey: set.scope) else { continue }
      for id in set.made {
        guard let tab = library.tab(withID: id), tab.isFavorite, !usedSince(tab) else { continue }
        if library.activeFavorite === tab { library.activeFavorite = nil }
        library.removeFavorite(tab)
        fx.unload(tab)
      }
      for id in set.fromPages {
        guard let tab = library.tab(withID: id), tab.isFavorite, tab.favoriteScope == scope, !usedSince(tab) else { continue }
        // Where it goes back to, found before it leaves its set: its workspace, else another that shows this set; with
        // none, it stays a favorite rather than be lost.
        func fits(_ ws: Workspace?) -> Workspace? {
          guard let ws, library.workspaces.contains(ws), SetupScope.isIn(ws), ws.editableFavoriteScope == scope else { return nil }
          return ws
        }
        guard let destination = fits(beforeByPage[id].flatMap { library.workspace(withID: $0.workspace) })
                ?? library.workspaces.lazy.compactMap(fits).first else { continue }
        if library.activeFavorite === tab { library.activeFavorite = nil }
        library.removeFavorite(tab)
        tab.favoriteOrigin = nil
        if !tab.pinned { tab.pinnedURL = nil }  // the favorite's home address (`unfavorite`)
        returning.append(tab)
        destinations[tab.id] = destination
      }
      for id in set.removed {
        guard let tab = library.tab(withID: id), !tab.isFavorite, !tab.pinned, tab.folderID == nil, let ws = tab.workspace,
              set.removedTo[id].map({ $0 == ws.id }) ?? true,
              ws.editableFavoriteScope == scope, library.favorites(in: scope).count < BrowserLibrary.favoriteCeiling else { continue }
        touch(ws)
        if ws.primaryTab === tab { ws.primaryTab = nil }
        for child in tab.childTabs where child.parent === tab { child.parent = nil }
        tab.setMembership(nil)
        ws.removeFromTabs(tab)
        library.insertFavorite(tab, in: scope)
      }
      // Their order as before, for those there.
      let before = set.before.compactMap { id in library.favorites(in: scope).first { $0.id == id } }
      for (i, tab) in before.enumerated() { library.moveFavorite(tab, to: i) }
    }

    // Pages setup made from bookmarks go, while untouched: where it put them, as it left them, never opened (no
    // grace, unlike favorites), with no subpages. One the person opened, moved, renamed or pinned since is theirs.
    for made in record.madePages ?? [] {
      guard let tab = library.tab(withID: made.page), let ws = tab.workspace, ws.id == made.workspace, tab.parent == nil,
            tab.folderID == made.folder, tab.dividerID == made.divider, tab.pinned == made.pinned, tab.url == made.url,
            tab.title == made.title, tab.overriddenTitle == made.ownTitle, tab.lastAccessed == nil,
            !ws.tabs.contains(where: { $0.parent === tab }) else { continue }
      if ws.primaryTab === tab { ws.primaryTab = nil }
      if ws.secondaryTab === tab { ws.secondaryTab = nil }
      ws.selectionRemove(tab)
      ws.removeFromTabs(tab)
      fx.unload(tab)
      touch(ws)
    }

    // Pages still where setup put them go back.
    let afterByPage = Dictionary(record.after.map { ($0.page, $0) }, uniquingKeysWith: { a, _ in a })
    for after in record.after {
      guard let page = library.tab(withID: after.page), let ws = page.workspace, ws.id == after.workspace,
            page.folderID == after.folder, page.dividerID == after.divider, page.parent == nil else { continue }
      returning.append(page)
    }
    var byWorkspace: [UUID: [BrowserTab]] = [:]
    for page in returning {
      let before = beforeByPage[page.id]
      guard let ws = destinations[page.id] ?? before.flatMap({ b in library.workspaces.first { $0.id == b.workspace } }) else { continue }
      guard page.workspace == nil || canMove(page, to: ws) else { continue }
      touch(page.workspace)
      touch(ws)
      if page.workspace !== ws {
        if let from = page.workspace { moveQuietly(page, to: ws, from: from) } else { ws.addToTabs(page) }
      }
      guard let before, before.workspace == ws.id else {
        byWorkspace[ws.id, default: []].append(page)
        continue
      }
      page.setMembership(before.folder.map { FolderMembership(folderID: $0, dividerID: before.divider) })
      if page.pinned != before.pinned, afterByPage[page.id]?.pinned == page.pinned {
        page.pinned = before.pinned
        page.pinnedURL = before.pinnedURL
      }
      byWorkspace[ws.id, default: []].append(page)
    }
    // Each one after the page that was above it, when that's there (in turn, so pages that came back together keep their
    // order); else first, or last when the page above is gone.
    for (id, pages) in byWorkspace {
      guard let ws = library.workspaces.first(where: { $0.id == id }) else { continue }
      let moving = Set(pages.map(ObjectIdentifier.init))
      var roots = ws.tabs.filter { $0.parent == nil && !moving.contains(ObjectIdentifier($0)) }
      var pending = pages
      var progress = true
      while !pending.isEmpty && progress {
        progress = false
        for page in pending {
          let above = beforeByPage[page.id]?.above
          if above == nil {
            roots.insert(page, at: 0)
          } else if let at = roots.firstIndex(where: { $0.id == above }) {
            roots.insert(page, at: at + 1)
          } else if !pending.contains(where: { $0.id == above }) {
            roots.append(page)
          } else {
            continue
          }
          pending.removeAll { $0 === page }
          progress = true
        }
      }
      roots += pending
      PageOrder.reorder(ws, roots: roots)
    }

    // Folders: moved ones go back, names back while still setup's; setup's own go once empty.
    for change in record.folders {
      guard let folder = library.workspaces.lazy.flatMap(\.folders).first(where: { $0.id == change.folder }) else { continue }
      if change.from != change.to, folder.workspace?.id == change.to,
         let from = library.workspaces.first(where: { $0.id == change.from }) {
        touch(folder.workspace)
        folder.workspace?.removeFolder(folder)
        from.insertFolder(folder)
        touch(from)
      }
      if folder.name == change.newName { folder.name = change.name }
      if folder.icon == change.newIcon { folder.icon = change.icon }
    }
    let madeFolders = Set(record.madeFolders), madeDividers = Set(record.madeDividers)
    for ws in library.workspaces {
      for folder in ws.folders {
        for divider in folder.dividers where madeDividers.contains(divider.id) && FolderLayout.pages(under: divider).isEmpty {
          folder.removeDivider(divider)
          touch(ws)
        }
        if madeFolders.contains(folder.id) && FolderLayout.pages(in: folder).isEmpty && folder.dividers.isEmpty {
          ws.removeFolder(folder)
          touch(ws)
        }
      }
    }

    // Workspace names while still setup's.
    for name in record.names {
      guard let ws = library.workspace(withID: name.workspace) else { continue }
      if ws.title == name.newTitle { ws.title = name.title }
      if ws.icon == name.newIcon { ws.icon = name.icon }
    }

    // Setup's workspaces go once empty (the person's pages in one keep it).
    for id in record.made {
      guard let ws = library.workspaces.first(where: { $0.id == id }), ws.tabs.allSatisfy(\.isFreshNewPage),
            !library.linkRules.contains(where: { $0.workspaceID == id }) else { continue }
      if library.currentWorkspace === ws { goToLastAccessedWorkspace() }
      if library.currentWorkspace === ws { continue }
      for tab in ws.tabs { fx.unload(tab) }
      library.removeFromWorkspaces(ws)
      touched.removeAll { $0 === ws }
    }

    // The order as it was, among setup's workspaces still there, unless the person reordered them since.
    let present = Set(library.workspaces.map(\.id))
    let now = library.workspaces.filter { record.orderAfter.contains($0.id) }.map(\.id)
    if now == record.orderAfter.filter(present.contains) {
      reorderSetupWorkspaces(record.order.compactMap { id in library.workspaces.first { $0.id == id } })
    }

    for ws in touched where library.workspaces.contains(ws) { settleAfterSetup(ws) }
    unloadUnshownFavorites()
    if let shownBefore, let ws = shownBefore.workspace, ws !== library.currentWorkspace {
      goToTab(shownBefore, userInitiated: false)
    }
  }

  // MARK: Pieces

  /// Moves a page and its subpages (not those in the split screen, which stay, outdented) to another workspace, with no
  /// toast or undo of its own.
  func moveQuietly(_ page: BrowserTab, to target: Workspace, from: Workspace? = nil) {
    guard let source = from ?? page.workspace, source !== target else { return }
    let children = source.tabs.filter { $0.parent === page }
    if source.primaryTab === page { source.primaryTab = nil }
    if source.secondaryTab === page { source.secondaryTab = nil }
    source.selectionRemove(page)
    source.removeFromTabs(page)
    target.addToTabs(page)
    for child in children {
      if child.displayInSideView { child.parent = nil; continue }
      if source.primaryTab === child { source.primaryTab = nil }
      source.removeFromTabs(child)
      target.addToTabs(child)
    }
    page.collapseChildren = false
  }

  /// Puts `wanted` in its order, in the places its workspaces have now (new ones included); the others keep theirs.
  func reorderSetupWorkspaces(_ wanted: [Workspace]) {
    let set = Set(wanted.map(ObjectIdentifier.init))
    var next = wanted.makeIterator()
    let desired = library.workspaces.map { set.contains(ObjectIdentifier($0)) ? next.next()! : $0 }
    for (i, ws) in desired.enumerated() where library.workspaces[safe: i] !== ws {
      library.insertIntoWorkspaces(ws, at: i)
    }
  }

  /// After setup changed `ws`: pages naming a folder or divider that isn't there forget it, folders are put together,
  /// and the workspace has a page to show, never one of `avoiding` (copies of bookmarks: they stay unloaded).
  func settleAfterSetup(_ ws: Workspace, avoiding made: Set<ObjectIdentifier> = []) {
    let folders = Set(ws.folders.map(\.id))
    let dividers = Set(ws.folders.flatMap(\.dividers).map(\.id))
    for page in ws.tabs where page.parent == nil {
      if let folder = page.folderID, !folders.contains(folder) {
        page.setMembership(nil)
      } else if let folder = page.folderID, let divider = page.dividerID, !dividers.contains(divider) {
        page.setMembership(FolderMembership(folderID: folder))
      }
    }
    FolderLayout.normalize(ws)
    if let primary = ws.primaryTab, primary.workspace !== ws || primary.displayInSideView { ws.primaryTab = nil }
    if let secondary = ws.secondaryTab, secondary.workspace !== ws { ws.secondaryTab = nil }
    if made.isEmpty {
      if ws.primaryTab == nil { ws.primaryTab = ws.primaryTabs.first { !$0.liveState.pendingDeletion } }
    } else if ws === library.currentWorkspace {
      showsNoCopy(ws, avoiding: made)
    } else if ws.primaryTab == nil {
      ws.primaryTab = ws.primaryTabs.first { !$0.liveState.pendingDeletion && !made.contains(ObjectIdentifier($0)) }
    }
    if ws === library.currentWorkspace, library.activeFavorite == nil, let active = ws.activeTab { fx.didActivate(active) }
  }

  /// `ws`'s page to show isn't a copy of a bookmark (`made`): the one it shows, else another page, else, when it has only
  /// copies, a fresh New Page.
  func showsNoCopy(_ ws: Workspace, avoiding made: Set<ObjectIdentifier>) {
    let isCopy = { (tab: BrowserTab) in made.contains(ObjectIdentifier(tab)) }
    if let primary = ws.primaryTab, !isCopy(primary) { return }
    if let other = ws.primaryTabs.first(where: { !$0.liveState.pendingDeletion && !isCopy($0) }) {
      ws.primaryTab = other
      return
    }
    ws.primaryTab = nil
    guard ws.primaryTabs.contains(where: isCopy) else { return }
    let page = BrowserTab(url: BrowserTab.newPageURL)
    ws.addToTabs(page)
    ws.primaryTab = page
  }

  /// Where a favorite setup replaces goes as a page: back where it was pinned from, while that workspace is setup's and
  /// shows its set; else the first workspace of the plan, then of the library, that does.
  private func setupFavoriteDestination(for tab: BrowserTab, scope: FavoriteScope, change: SetupChange,
                                      resolved: [String: Workspace]) -> Workspace? {
    func fits(_ ws: Workspace?) -> Workspace? {
      guard let ws, ws.editableFavoriteScope == scope, SetupScope.isIn(ws), library.workspaces.contains(ws),
            !change.archive.contains(ws) else { return nil }
      return ws
    }
    if let origin = tab.favoriteOrigin, let ws = fits(library.workspace(withID: origin.workspaceID)) { return ws }
    for target in change.workspaces { if let ws = fits(resolved[target.key]) { return ws } }
    return library.workspaces.lazy.compactMap(fits).first
  }
}
