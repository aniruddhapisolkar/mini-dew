import Foundation

/// What a plan changed, for the app's follow-up (refresh windows, site settings, deleted profiles' data).
public struct LiveSyncApplySummary: Sendable, Equatable {
  public var created = 0
  public var changed = 0
  public var deleted = 0
  /// Profiles another Mac deleted: their data goes here too.
  public var deletedProfiles: [BrowserProfile] = []
  /// Existing workspaces whose Chromium profile changed.
  public var changedWorkspaceProfiles: Set<UUID> = []
  public var sitesChanged = false
  /// Switches another Mac changed (`LiveSyncRecords.syncedSwitches`): their side effects run here too (an engine
  /// setting goes to Chromium, `AppState.syncedPreferenceDidChange`).
  public var changedSwitches: Set<AppPreference> = []
  /// "Notifications from webpages" changed: Chromium's notifications default follows ("None" blocks).
  public var notificationSettingChanged = false
  /// History visits came in or went (the history index reloads).
  public var historyChanged = false
  /// Workspaces whose record this Mac sends again as it has it (`BrowserLibrary.republish`): Quick, when another Mac
  /// changed or deleted it (its name, icon, profile and being there are Dew's), and a workspace a Mac on an earlier build
  /// sent as a quick one (it's an ordinary workspace).
  public var republish: Set<UUID> = []

  public init() {}
  public var isEmpty: Bool { created == 0 && changed == 0 && deleted == 0 && republish.isEmpty }
}

/// Applies the server's records to the live model, through the model's
/// own API, so every change is recorded and saved like an edit. Collections go in the order records point at each other:
/// profiles, workspaces, folders, dividers, favorites that went, pages, favorites, sites, rules, settings. (History and
/// cookies aren't the model's: `LiveSyncService` takes them.)
@MainActor
public struct LiveSyncApplier {
  public let sources: LiveSyncSources
  public var library: BrowserLibrary { sources.library }
  /// Before pages or favorites leave the model (the app unloads them).
  public var willRemoveTabs: ([BrowserTab]) -> Void = { _ in }
  /// Before workspaces leave the model (the app moves its windows off them).
  public var willRemoveWorkspaces: ([Workspace]) -> Void = { _ in }
  /// A page with a document here keeps its own URL, title and icon.
  public var isLoaded: (BrowserTab) -> Bool = { $0.isLoaded }
  /// The server has this record deleted (a tombstone this Mac took in): a bookmark row whose folder is gone for good
  /// moves instead of waiting for it.
  public var isDeletedOnServer: (LiveRecordKey) -> Bool = { _ in false }
  /// This plan is a join's (the account's records coming to this Mac whole): an extension installed here that the account
  /// uninstalled stays, and goes up again (a new Mac's extensions join the account's: `LiveExtensions.swift`).
  public var extensionsUnion = false
  /// This Mac's Site Search keywords and built-ins turned off haven't met the account's yet
  /// (`LiveSyncRecords.isSiteSearchFirstSync`): this Mac's own stay over the account's, and go up again.
  public var siteSearchUnion = false
  /// Another Mac's agent thread comes here: kept, with its chat's tab in the hub (the app's `BrowserActions`).
  public var openAgentThread: (AgentThread) -> Void
  /// An agent thread taken away on another Mac: it goes, with its tab, folder and pages (the app's `BrowserActions`),
  /// without being retired here (a retirement comes as its own record).
  public var deleteAgentThread: (UUID) -> Void
  /// One of this Mac's threads archived (a date) or brought back (nil) on another Mac: as it would be here, its run
  /// stopped and pages unloaded, keeping the synced time (the app's `BrowserActions`).
  public var archiveAgentThread: (UUID, Date?) -> Void

  public init(sources: LiveSyncSources) {
    self.sources = sources
    let library = sources.library
    openAgentThread = { library.addAgentThread($0) }
    deleteAgentThread = { library.removeAgentThread($0, retire: false) }
    archiveAgentThread = { id, at in library.updateAgentThread(id) { $0.archivedAt = at } }
  }

  public func apply(_ plan: LiveApplyPlan) -> (result: LiveApplyResult, summary: LiveSyncApplySummary) {
    var run = Run(applier: self, plan: plan)
    run.profiles()
    run.workspaces()
    run.folders()
    run.dividers()
    run.removeFavorites()
    run.pages()
    run.favorites()
    run.sites()
    run.rules()
    run.tweaks()
    run.drawnSymbols()
    run.bookmarks()
    run.settings()
    run.extensions()
    run.tips()
    // Retirements first: a thread taken back is never made, nor are its events.
    run.agentRetired()
    run.agentThreads()
    run.agentEvents()
    return (run.result, run.summary)
  }

  @MainActor
  private struct Run {
    let applier: LiveSyncApplier
    let plan: LiveApplyPlan
    var result = LiveApplyResult()
    var summary = LiveSyncApplySummary()
    /// The workspaces' pages by id (a join applies thousands: one lookup each, not a walk of every workspace).
    var pageIndex: [UUID: BrowserTab] = [:]
    /// The workspaces kept unsynced, as this plan leaves them (`LiveApplyResult.detached`).
    var detached: Set<String>

    init(applier: LiveSyncApplier, plan: LiveApplyPlan) {
      self.applier = applier
      self.plan = plan
      let library = applier.library
      detached = library.liveSyncDetachedWorkspaces()
      for ws in library.workspaces + library.archivedWorkspaces { for tab in ws.tabs { pageIndex[tab.id] = tab } }
    }

    var library: BrowserLibrary { applier.library }

    /// A workspace this Mac keeps unsynced (incognito here, or turned incognito on another Mac, Agents, or the tour's
    /// Playground): nothing applies to it, its pages and folders included.
    func isKept(_ ws: Workspace?) -> Bool {
      guard let ws else { return false }
      return ws.isPrivate || ws.isAgents || ws.isPlayground || detached.contains(ws.id.uuidString)
    }

    func upserts(_ collection: String) -> [(key: LiveRecordKey, fields: LiveFields)] {
      plan.upserts.filter { $0.key.collection == collection }.map { ($0.key, $0.value) }.sorted { $0.key < $1.key }
    }

    func deletes(_ collection: String) -> [LiveRecordKey] {
      plan.deletes.filter { $0.collection == collection }.sorted()
    }

    mutating func fail(_ key: LiveRecordKey) { result.failed.insert(key) }
    mutating func decline(_ key: LiveRecordKey, _ field: String) { result.declined[key, default: []].insert(field) }

    var allWorkspaces: [Workspace] { library.workspaces + library.archivedWorkspaces.filter { !library.workspaces.contains($0) } }

    /// A page of a workspace (not a favorite) with this id.
    func page(_ id: UUID) -> BrowserTab? {
      guard let tab = pageIndex[id], let ws = tab.workspace, library.contains(ws) else { return nil }
      return tab
    }

    // MARK: Profiles

    mutating func setProfile(_ id: UUID?, for workspace: Workspace) {
      let previous = workspace.profileID
      workspace.profileID = id
      if previous != workspace.profileID, library.contains(workspace) {
        summary.changedWorkspaceProfiles.insert(workspace.id)
      }
    }

    mutating func profiles() {
      for key in deletes(LiveSyncRecords.profile) {
        guard let id = UUID(uuidString: key.id), id != BrowserProfile.personalID, let profile = library.profile(withID: id) else { continue }
        let fallback = library.defaultProfileID == id ? BrowserProfile.personalID : library.defaultProfileID
        for ws in allWorkspaces where ws.profileID == id { setProfile(fallback, for: ws) }
        library.removeProfile(id)
        summary.deletedProfiles.append(profile)
        summary.deleted += 1
      }
      for (key, f) in upserts(LiveSyncRecords.profile) {
        guard let id = UUID(uuidString: key.id), !library.deletedProfileIDs.contains(id) else { fail(key); continue }
        let color = f["color"]?.string.flatMap(ProfileColor.init(rawValue:))
        if var profile = library.profile(withID: id), library.profiles.contains(where: { $0.id == id }) {
          if let name = f["name"]?.string { profile.name = name }
          if let color { profile.color = color }
          library.updateProfile(profile)
          summary.changed += 1
        } else {
          let name = f["name"]?.string ?? "Profile"
          library.addProfile(BrowserProfile(id: id, name: name, color: color ?? ProfileColor.next(after: library.profiles.map(\.color))))
          summary.created += 1
        }
        if let order = f["order"]?.number { library.setProfileOrder(id, sortKey: order) }
      }
    }

    // MARK: Workspaces

    mutating func workspaces() {
      var gone: [Workspace] = []
      for key in deletes(LiveSyncRecords.workspace) {
        guard let id = UUID(uuidString: key.id), let ws = library.workspace(withID: id), !isKept(ws) else { continue }
        // Quick is never deleted: this Mac's record goes back, so a Mac where it was deleted gets it again.
        if ws.isQuick { fail(key); summary.republish.insert(id); continue }
        if !ws.isBuiltIn { gone.append(ws) }
      }
      if !gone.isEmpty {
        applier.willRemoveWorkspaces(gone)
        applier.willRemoveTabs(gone.flatMap(\.tabs))
        for ws in gone {
          library.removeFromWorkspaces(ws)
          library.removeFromArchivedWorkspaces(ws)
          if library.currentWorkspace === ws { library.currentWorkspace = library.regularVisibleWorkspaces.first }
          library.onWorkspaceLeft?(ws.id)
          summary.deleted += 1
        }
      }
      var reorder = false
      for (key, f) in upserts(LiveSyncRecords.workspace) {
        // Agents is this Mac's, the tour's Playground each Mac's, and External links is merged into Junk drawer: a
        // record under one of their ids (another build's mistake) makes and changes nothing.
        guard let id = UUID(uuidString: key.id), id != Workspace.externalLinksID, id != Workspace.agentsWorkspaceId,
              id != Workspace.playgroundWorkspaceID else {
          fail(key); continue
        }
        // Quick's name, icon, profile, place and being open are Dew's: it's made here as it always is, and a record saying
        // otherwise (an incognito one too) gets this Mac's back. `title` is left out of the mismatch check so Macs on
        // different builds with a renamed built-in title don't ping-pong records. Its order (its place is
        // `specialRank`'s) is taken as it comes, so two Macs agree and don't send it back and forth.
        if id == Workspace.quickWorkspaceId {
          let quick = library.ensureQuick()
          let before = quick.sortKey
          defer { if before != quick.sortKey { summary.changed += 1 } }
          if let order = f["order"]?.number { quick.sortKey = order }
          let canonical = LiveSyncRecords.workspaceRecord(quick, in: library) ?? [:]
          if canonical.contains(where: { key, value in
            key != "title" && (f[key].map { $0 != value } ?? false)
          }) { summary.republish.insert(id) }
          continue
        }
        var ws = library.workspace(withID: id)
        // Turned incognito on another Mac: this Mac keeps its copy as it is, unsynced; a new Mac has
        // nothing to make. Turned back: synced again.
        if LiveSyncRecords.isIncognitoStub(f) {
          if let ws, !ws.isPrivate, detached.insert(key.id).inserted { result.detached = detached }
          continue
        }
        if f["incognito"] != nil, detached.remove(key.id) != nil { result.detached = detached }
        if isKept(ws) { fail(key); continue }
        if ws == nil {
          ws = Workspace(id: id)
          summary.created += 1
        } else {
          summary.changed += 1
        }
        let workspace = ws!
        if let v = f["title"] { workspace.title = v.string }
        if let v = f["icon"] { workspace.icon = v.string }
        if let v = f["iconUrl"] {
          // A local icon file means nothing on the other Mac, so it never sends one: an icon of this Mac's own stays.
          if let url = v.url { workspace.iconURL = url } else if LiveSyncRecords.isRemoteImageURL(workspace.iconURL) { workspace.iconURL = nil }
        }
        // Its own colors: JSON replaces them, null puts it back on the app's theme, and anything else (an unknown
        // shape from a later build) leaves them as they are. Absent (an earlier build's record) changes nothing.
        if let v = f["theme"] {
          if v == .null {
            workspace.theme = nil
          } else if let json = v.string, let theme = try? JSONDecoder().decode(CustomTheme.self, from: Data(json.utf8)) {
            workspace.theme = theme
          }
        }
        if let v = f["profile"] {
          let profile = v.uuid
          setProfile(profile.flatMap { library.deletedProfileIDs.contains($0) ? nil : $0 }, for: workspace)
        }
        // `autoClosing` is read no more: only incognito workspaces close when emptied, and they never sync. An earlier
        // build's quick workspace stays an ordinary one here, and its record goes back saying so.
        if f["autoClosing"]?.bool == true { summary.republish.insert(id) }
        if let order = f["order"]?.number { workspace.sortKey = order; reorder = true }
        let archived = f["archived"].map { $0.number != nil } ?? library.archivedWorkspaces.contains(workspace)
        if archived {
          if let at = f["archived"]?.date { workspace.archivedTimestamp = at }
          if library.workspaces.contains(workspace) { library.removeFromWorkspaces(workspace) }
          if !library.archivedWorkspaces.contains(workspace) {
            library.addToArchivedWorkspaces(workspace)
            if library.currentWorkspace === workspace { library.currentWorkspace = library.regularVisibleWorkspaces.first }
            // Archived on another Mac: its panel's last chat goes, as here.
            library.onWorkspaceLeft?(workspace.id)
          }
        } else {
          library.removeFromArchivedWorkspaces(workspace)
          if !library.workspaces.contains(workspace) {
            let key = workspace.sortKey
            let index = library.workspaces.firstIndex { $0.isSpecial || $0.sortKey > key } ?? library.workspaces.count
            // (Before Dew's own: Junk drawer, then Agent hub, keep their order, `Workspace.specialRank`.)
            library.insertIntoWorkspaces(workspace, at: index)
            workspace.sortKey = key
          }
          reorder = true
        }
      }
      if reorder { library.syncWorkspaceOrder() }
    }

    // MARK: Folders

    mutating func folders() {
      for key in deletes(LiveSyncRecords.folder) {
        guard let id = UUID(uuidString: key.id) else { continue }
        for ws in allWorkspaces where !isKept(ws) {
          if let folder = ws.folder(withID: id) { ws.removeFolder(folder); summary.deleted += 1 }
        }
      }
      for (key, f) in upserts(LiveSyncRecords.folder) {
        guard let id = UUID(uuidString: key.id) else { fail(key); continue }
        let existing = allWorkspaces.lazy.compactMap { $0.folder(withID: id) }.first
        // A folder of a workspace kept here (Agents' too) stays where it is, whatever workspace the record names.
        if isKept(existing?.workspace) { fail(key); continue }
        // One naming External links (merged into Junk drawer) changes nothing, not even where it is now.
        if f["workspace"]?.uuid == Workspace.externalLinksID { fail(key); continue }
        guard let ws = (f["workspace"]?.uuid).flatMap(library.workspace(withID:)) ?? existing?.workspace, !isKept(ws) else { fail(key); continue }
        let folder = existing ?? PageFolder(id: id)
        if let from = folder.workspace, from !== ws { from.removeFolder(folder) }
        if folder.workspace !== ws { ws.insertFolder(folder) }
        if existing == nil { summary.created += 1 } else { summary.changed += 1 }
        if let v = f["name"]?.string { folder.name = v }
        if let v = f["icon"] { folder.icon = v.string }
        if let v = f["collapsed"]?.bool { folder.isCollapsed = v }
        // A Mac on an earlier build sends none: the folder stays where it is here.
        if let v = f["pinned"]?.bool { folder.isPinned = v }
        if f["before"] != nil || f["after"] != nil {
          folder.setAnchor(FolderAnchor(before: f["before"]?.uuid ?? (f["before"] == nil ? folder.anchor.before : nil),
                                        after: f["after"]?.uuid ?? (f["after"] == nil ? folder.anchor.after : nil)))
        }
      }
    }

    /// A folder's dividers, each its own record: in its folder, at its place (`order`).
    mutating func dividers() {
      func divider(_ id: UUID) -> PageDivider? {
        for ws in allWorkspaces { for folder in ws.folders { if let d = folder.divider(withID: id) { return d } } }
        return nil
      }
      for key in deletes(LiveSyncRecords.divider) {
        guard let id = UUID(uuidString: key.id), let d = divider(id), let folder = d.folder, folder.workspace != nil, !isKept(folder.workspace) else { continue }
        folder.removeDivider(d)
        summary.deleted += 1
      }
      var placed: [ObjectIdentifier: PageFolder] = [:]
      for (key, f) in upserts(LiveSyncRecords.divider) {
        guard let id = UUID(uuidString: key.id) else { fail(key); continue }
        let existing = divider(id)
        // A divider of a folder kept here (Agents' too) stays where it is, whatever folder the record names.
        if isKept(existing?.folder?.workspace) { fail(key); continue }
        let target = (f["folder"]?.uuid).flatMap { fid in allWorkspaces.lazy.compactMap { $0.folder(withID: fid) }.first } ?? existing?.folder
        guard let folder = target, folder.workspace != nil, !isKept(folder.workspace) else { fail(key); continue }
        let d = existing ?? PageDivider(id: id)
        if existing == nil { summary.created += 1 } else { summary.changed += 1 }
        if let from = d.folder, from !== folder { from.removeDivider(d) }
        if d.folder !== folder { folder.insertDivider(d, at: folder.dividers.count) }
        if let v = f["name"]?.string { d.name = v }
        if let v = f["icon"] { d.icon = v.string }
        if let v = f["collapsed"]?.bool { d.isCollapsed = v }
        if f["before"] != nil || f["after"] != nil {
          d.setAnchor(FolderAnchor(before: f["before"]?.uuid ?? (f["before"] == nil ? d.anchor.before : nil),
                                   after: f["after"]?.uuid ?? (f["after"] == nil ? d.anchor.after : nil)))
        }
        if let order = f["order"]?.number, order != d.sortKey {
          d.sortKey = order
          d.touch()
          placed[ObjectIdentifier(folder)] = folder
        }
      }
      // Each folder's dividers by their places (two Macs' at the same place: by id, and the second gets a place of its own).
      for folder in placed.values {
        folder.setDividerOrder(folder.dividers.sorted { ($0.sortKey, $0.id.uuidString) < ($1.sortKey, $1.id.uuidString) })
      }
    }

    // MARK: Pages

    mutating func removeFavorites() {
      let gone = deletes(LiveSyncRecords.favorite).compactMap { key in UUID(uuidString: key.id).flatMap { id in library.allFavorites.first { $0.id == id } } }
      guard !gone.isEmpty else { return }
      applier.willRemoveTabs(gone)
      for tab in gone { library.removeFavorite(tab); summary.deleted += 1 }
    }

    mutating func pages() {
      let gone = deletes(LiveSyncRecords.page).compactMap { key -> BrowserTab? in
        guard let id = UUID(uuidString: key.id), let tab = page(id), tab.workspace != nil, !isKept(tab.workspace) else { return nil }
        return tab
      }
      if !gone.isEmpty {
        applier.willRemoveTabs(gone)
        let goneSet = Set(gone.map(ObjectIdentifier.init))
        for tab in gone {
          guard let ws = tab.workspace else { continue }
          for child in tab.children where !goneSet.contains(ObjectIdentifier(child)) { child.parent = nil }
          if ws.primaryTab === tab { ws.primaryTab = nil }
          if ws.secondaryTab === tab { ws.secondaryTab = nil }
          ws.removeFromTabs(tab)
          summary.deleted += 1
        }
      }

      var touched: [ObjectIdentifier: Workspace] = [:]
      var placed: [(key: LiveRecordKey, tab: BrowserTab, fields: LiveFields)] = []
      for (key, f) in upserts(LiveSyncRecords.page) {
        guard let id = UUID(uuidString: key.id) else { fail(key); continue }
        var tab = page(id)
        if isKept(tab?.workspace) { fail(key); continue }
        // A page record naming External links (a workspace each Mac kept for itself, merged into Junk drawer) changes
        // nothing, not even a page of that id here: a moved page's record says Junk drawer.
        if f["workspace"]?.uuid == Workspace.externalLinksID { fail(key); continue }
        guard let ws = (f["workspace"]?.uuid).flatMap(library.workspace(withID:)) ?? tab?.workspace,
              !isKept(ws) else { fail(key); continue }
        if tab == nil {
          // The same id as a favorite here: that favorite's own record says where it goes.
          guard !library.allFavorites.contains(where: { $0.id == id }) else { fail(key); continue }
          tab = BrowserTab(id: id, url: f["url"]?.url ?? BrowserTab.newPageURL)
          summary.created += 1
        } else {
          summary.changed += 1
        }
        let page = tab!
        setAmbient(key, page, f)
        if let v = f["overriddenTitle"] { page.overriddenTitle = v.string }
        if let v = f["side"]?.bool { page.displayInSideView = v }
        if let v = f["pinned"]?.bool { page.pinned = v }
        if let v = f["pinnedUrl"], !Self.isOwnAddress(v, page.pinnedURL) { page.pinnedURL = v.url }
        if let v = f["collapsed"]?.bool { page.collapseChildren = v }
        if let v = f["attachedTo"] { page.attachedToID = v.uuid }
        if let v = f["profile"] { page.profileID = v.uuid }
        // (`snooze`, from a Mac on an earlier build, is left: the page is an ordinary one here.)
        if page.workspace !== ws {
          if let from = page.workspace { touched[ObjectIdentifier(from)] = from }
          if page.parent?.workspace !== ws { page.parent = nil }
          ws.insertIntoTabs(page, at: ws.tabs.count)
          pageIndex[page.id] = page
        }
        if let order = f["order"]?.number { page.sortKey = order }
        touched[ObjectIdentifier(ws)] = ws
        placed.append((key, page, f))
      }
      // Parents and folders once every page is in place. Subpages are one level deep: a page whose parent is itself a
      // subpage is a root. Whether it is goes by the parents this plan gives, not by the order the pages come in: going
      // by order, a page moved out from under another and a page moved under it, in one plan, would lose the second
      // nesting when its page came first (and the cleared parent would go up as this Mac's change).
      var parents: [ObjectIdentifier: BrowserTab?] = [:]
      for (_, page, f) in placed {
        guard let ws = page.workspace, let v = f["parent"] else { continue }
        // `updateValue`: a subscript set of nil would drop the key, and a page moved to the top level would be skipped.
        parents.updateValue(v.uuid.flatMap { id in ws.tabs.first { $0.id == id && $0 !== page } }, forKey: ObjectIdentifier(page))
      }
      for (_, page, f) in placed {
        guard let ws = page.workspace else { continue }
        if let parent = parents[ObjectIdentifier(page)] {
          let parentsParent = parent.flatMap { p in parents[ObjectIdentifier(p)] ?? p.parent }
          let target = parentsParent == nil ? parent : nil
          if page.parent !== target { page.parent = target }
        }
        if f["folder"] != nil || f["divider"] != nil {
          let folderID = f["folder"].map(\.uuid) ?? page.folderID
          let dividerID = f["divider"].map(\.uuid) ?? page.dividerID
          let membership = folderID.flatMap { id in
            ws.folder(withID: id).map { folder in FolderMembership(folderID: id, dividerID: dividerID.flatMap { folder.divider(withID: $0)?.id }) }
          }
          if page.membership != membership { page.setMembership(membership) }
        }
      }
      for ws in touched.values { ws.syncTabOrder() }
    }

    /// The URL, title and icon, unless the page has a document here: then it keeps its own, and they're held. An address
    /// that is what this Mac sends for its own (a long one shortened: `LiveSyncRecords.syncedURLString`) is the one it has.
    /// One here that can't sync even shortened (an inline page) is kept, as a loaded page's is.
    mutating func setAmbient(_ key: LiveRecordKey, _ tab: BrowserTab, _ f: LiveFields) {
      let loaded = applier.isLoaded(tab)
      if let v = f["url"] {
        let url = v.url
        if url != tab.url && !(url?.absoluteString == BrowserTab.newPageURLPrefix && tab.url == nil),
           v.string == nil || v.string != LiveSyncRecords.syncedURLString(tab.url) {
          if loaded || Self.keepsOwnAddress(tab.url) { decline(key, "url") } else { tab.url = url }
        }
      }
      if let v = f["title"], v.string != tab.title { if loaded { decline(key, "title") } else { tab.title = v.string } }
      if let v = f["favicon"], v.url != tab.faviconURL { if loaded { decline(key, "favicon") } else { tab.faviconURL = v.url } }
    }

    /// An address here that can't sync even shortened (an inline page): the record has an older one, or none.
    static func keepsOwnAddress(_ url: URL?) -> Bool { url != nil && LiveSyncRecords.syncedURLString(url) == nil }

    /// `value` is what this Mac sends for `url` (a long one shortened, or none for one that can't sync): `url` stays.
    static func isOwnAddress(_ value: LiveValue, _ url: URL?) -> Bool {
      guard let url, LiveSyncRecords.urlString(url) == nil else { return false }
      return value.string == LiveSyncRecords.syncedURLString(url)
    }

    // MARK: Favorites

    mutating func favorites() {
      for (key, f) in upserts(LiveSyncRecords.favorite) {
        guard let id = UUID(uuidString: key.id) else { fail(key); continue }
        let scope: FavoriteScope
        if let v = f["scope"], v != .null {
          guard let pid = v.uuid, library.profiles.contains(where: { $0.id == pid }) else { fail(key); continue }
          scope = FavoriteScope(profileID: pid)
        } else {
          scope = library.allFavorites.first { $0.id == id }?.favoriteScope ?? .shared
        }
        var tab = library.allFavorites.first { $0.id == id }
        if tab == nil {
          // Up to the ceiling, never "Favorite rows": a set another Mac filled with more rows stays whole here.
          guard page(id) == nil, library.favorites(in: scope).count < BrowserLibrary.favoriteCeiling else { fail(key); continue }
          let made = BrowserTab(id: id, url: f["url"]?.url)
          library.insertFavorite(made, in: scope)
          tab = made
          summary.created += 1
        } else {
          summary.changed += 1
          if tab!.favoriteScope != scope {
            guard library.favorites(in: scope).count < BrowserLibrary.favoriteCeiling else { fail(key); continue }
            library.removeFavorite(tab!)
            library.insertFavorite(tab!, in: scope)
          }
        }
        let favorite = tab!
        setAmbient(key, favorite, f)
        if let v = f["overriddenTitle"] { favorite.overriddenTitle = v.string }
        if let v = f["pinned"]?.bool { favorite.pinned = v }
        // A favorite always has a home address: a Mac from before favorites had one sends none, which leaves this one's.
        if let v = f["pinnedUrl"], !Self.isOwnAddress(v, favorite.pinnedURL), let url = v.url { favorite.pinnedURL = url }
        if ["originWorkspace", "originPreviousTab", "originParentTab", "originPreviousSibling"].contains(where: { f[$0] != nil }) {
          let origin = favorite.favoriteOrigin
          let workspace = f["originWorkspace"].map(\.uuid) ?? origin?.workspaceID
          favorite.favoriteOrigin = workspace.map {
            FavoriteOrigin(workspaceID: $0, previousTabID: f["originPreviousTab"].map(\.uuid) ?? origin?.previousTabID,
                         parentTabID: f["originParentTab"].map(\.uuid) ?? origin?.parentTabID,
                         previousSiblingID: f["originPreviousSibling"].map(\.uuid) ?? origin?.previousSiblingID)
          }
        }
        if let order = f["order"]?.number { library.setFavoriteOrder(favorite, sortKey: order) }
      }
    }

    // MARK: Sites, rules, settings

    mutating func sites() {
      for key in deletes(LiveSyncRecords.site) where key.id != LiveSyncRecords.defaultSiteID {
        for row in library.pagePreferences where LiveSyncRecords.siteID(row.host) == key.id {
          library.removePagePreference(row)
          summary.deleted += 1
          summary.sitesChanged = true
        }
      }
      for (key, f) in upserts(LiveSyncRecords.site) {
        let row: PagePreference
        if key.id == LiveSyncRecords.defaultSiteID {
          row = library.defaultPagePreference
        } else if let found = library.pagePreferences.first(where: { LiveSyncRecords.siteID($0.host) == key.id }) {
          row = found
        } else {
          row = PagePreference(host: key.id)
          library.addPagePreference(row)
          summary.created += 1
        }
        func permission(_ name: String) -> PagePreference.Permission?? {
          f[name].map { PagePreference.Permission(storageName: $0.string) }
        }
        func onOff(_ name: String) -> Bool?? { f[name].map { $0.string.map { $0 == SiteRecord.on } } }
        if let v = onOff("adBlock") { row.adBlockSetting = v.map { $0 ? .on : .off } }
        if let v = f["zoom"] { row.zoomFactor = v.number }
        if let v = permission("autoPlay") { row.autoPlay = v }
        if let v = permission("camera") { row.camera = v }
        if let v = permission("location") { row.location = v }
        if let v = permission("microphone") { row.microphone = v }
        if let v = permission("notifications") { row.notifications = v }
        if let v = f["userAgent"] { row.userAgent = v.string }
        if let v = onOff("popOuts") { row.popOutSetting = v.map { $0 ? .on : .off } }
        if let v = f["openIn"] { row.openInWorkspace = PagePreference.OpenInWorkspace(stringValue: v.string) }
        summary.changed += 1
        summary.sitesChanged = true
      }
    }

    mutating func rules() {
      for key in deletes(LiveSyncRecords.rule) {
        guard let id = UUID(uuidString: key.id), library.linkRules.contains(where: { $0.id == id }) else { continue }
        library.removeLinkRule(id: id)
        summary.deleted += 1
      }
      for (key, f) in upserts(LiveSyncRecords.rule) {
        guard let id = UUID(uuidString: key.id) else { fail(key); continue }
        let existing = library.linkRules.first { $0.id == id }
        let match = f["match"]?.string.flatMap(LinkRule.Match.init(rawValue:)) ?? existing?.match ?? .contains
        guard let text = f["text"]?.string ?? existing?.text, let workspace = f["workspace"]?.uuid ?? existing?.workspaceID else { fail(key); continue }
        if let existing {
          library.updateLinkRule(LinkRule(id: existing.id, match: match, text: text, workspaceID: workspace))
          summary.changed += 1
        } else {
          library.saveLinkRule(LinkRule(id: id, match: match, text: text, workspaceID: workspace))
          summary.created += 1
        }
        if let order = f["order"]?.number { library.setLinkRuleOrder(id, sortKey: order) }
      }
    }

    mutating func tweaks() {
      for key in deletes(LiveSyncRecords.tweak) {
        guard let id = UUID(uuidString: key.id), library.tweak(withID: id) != nil else { continue }
        library.removeTweak(id: id)
        summary.deleted += 1
      }
      for (key, f) in upserts(LiveSyncRecords.tweak) {
        guard let id = UUID(uuidString: key.id) else { fail(key); continue }
        let existing = library.tweak(withID: id)
        guard let recipe = f["recipe"].flatMap(TweakRecipe.init(value:)) ?? existing?.recipe else { fail(key); continue }
        var t = existing ?? Tweak(id: id, recipe: recipe)
        t.recipe = recipe
        if let v = f["on"]?.bool { t.isOn = v }
        // A number from the server, which checks names, not types: 1e300 or NaN would trap `Int(_:)`.
        if let v = f["version"]?.number, v.isFinite { t.version = Int(min(max(v, 1), 1_000_000)) }
        if let v = f["versions"]?.array { t.versions = Array(v.compactMap(TweakVersion.init(value:)).prefix(TweakVersion.kept - 1)) }
        if let v = f["source"] { t.source = TweakSource(value: v) }
        if let v = f["created"]?.date { t.createdAt = Tweak.instant(v) }
        if let v = f["updated"]?.date { t.updatedAt = Tweak.instant(v) }
        if let v = f["order"]?.number { t.sortKey = v }
        library.takeSyncedTweak(t)
        if existing == nil { summary.created += 1 } else { summary.changed += 1 }
      }
      // "Turn off all tweaks". A delete of it (no Mac makes one: it's always there) is let go: this Mac's value stays, and
      // goes up again.
      if deletes(LiveSyncRecords.tweakSettings).contains(LiveRecordKey(LiveSyncRecords.tweakSettings, LiveSyncRecords.tweakSettingsID)) {
        library.changeLog.touchSetting(SettingKey.tweaksOff)
      }
      if let f = plan.upserts[LiveRecordKey(LiveSyncRecords.tweakSettings, LiveSyncRecords.tweakSettingsID)], let off = f["off"]?.bool {
        library.tweaksOff = off
        summary.changed += 1
      }
    }

    /// Drawn symbols: taken whole, as written. Not checked here: a Mac checks what it draws (`DrawnSymbolCatalog`), and a
    /// format a newer Dew added must come back unchanged.
    /// Taken in at once (`takeSyncedDrawnSymbols`): one change to the library, so the catalog checks each source once.
    mutating func drawnSymbols() {
      let had = Dictionary(library.drawnSymbols.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      var deleting = Set<UUID>()
      for key in deletes(LiveSyncRecords.symbol) {
        guard let id = UUID(uuidString: key.id), had[id] != nil else { continue }
        deleting.insert(id)
        summary.deleted += 1
      }
      var incoming: [DrawnSymbol] = []
      var taken: [UUID: Int] = [:]
      for (key, f) in upserts(LiveSyncRecords.symbol) {
        guard let id = UUID(uuidString: key.id) else { fail(key); continue }
        // Still sealed (a build that didn't know drawn symbols kept them as they came, and this Mac can't open them
        // yet): it waits, never taken as its sealed text (`LiveSyncService.openLearned`).
        if ["name", "svg"].contains(where: { f[$0].map(SyncKey.isSealed) == true }) { fail(key); continue }
        let existing = taken[id].map { incoming[$0] } ?? (deleting.contains(id) ? nil : had[id])
        guard let svg = f["svg"]?.string ?? existing?.svg, svg.utf8.count <= DrawnSymbolSVG.maxBytes * 2 else { fail(key); continue }
        var s = existing ?? DrawnSymbol(id: id, name: "Icon", svg: svg)
        s.svg = svg
        if let v = f["name"]?.string { s.name = DrawnSymbol.cleanName(v) }
        if let v = f["format"]?.number, v.isFinite { s.format = Int(min(max(v, 1), 1_000)) }
        if let v = f["by"]?.string { s.by = DrawnSymbol.maker(v) }
        if let v = f["created"]?.date { s.createdAt = Date(timeIntervalSince1970: (v.timeIntervalSince1970 * 1000).rounded() / 1000) }
        if let i = taken[id] { incoming[i] = s } else {
          taken[id] = incoming.count
          incoming.append(s)
        }
        if existing == nil { summary.created += 1 } else { summary.changed += 1 }
      }
      library.takeSyncedDrawnSymbols(incoming, deleting: deleting)
    }

    // MARK: Shelves

    /// Shelves' rows (`LiveSyncRecords.bookmarkRecord`), taken in at once (`BrowserLibrary.takeSyncedShelfItems`). Each
    /// lands where its record says when it can sit there. Otherwise:
    /// - its folder isn't here yet: it waits (unapplied, tried again after each sync), as a page of a workspace this Mac
    ///   doesn't have does; a push sends folders before what's in them, so this is rare;
    /// - its folder was deleted (here, in this plan, or on the server), is legacy Unsorted, or it's a page with no folder,
    ///   under a page, past `ShelfItem.maxDepth` or in a loop: a page moves to the default `"Bookmarks"` shelf (or the
    ///   first shelf), and a folder moves to the top as a shelf, keeping its place in the order.
    /// A row of this Mac's left in a folder this plan deletes moves the same way. Legacy Unsorted itself is never recreated.
    /// A row of a kind this build doesn't know waits.
    mutating func bookmarks() {
      let gone = deletes(LiveSyncRecords.bookmark)
      let incoming = upserts(LiveSyncRecords.bookmark)
      guard !gone.isEmpty || !incoming.isEmpty else { return }
      var items = library.shelfItems
      var removed = Set<String>()
      for key in gone {
        if items.removeValue(forKey: key.id) != nil { removed.insert(key.id); summary.deleted += 1 }
      }
      var touched = Set<String>()
      var made = Set<String>()
      for (key, f) in incoming {
        let id = key.id
        if id == ShelfItem.unsortedID {
          if items.removeValue(forKey: id) != nil { removed.insert(id); summary.deleted += 1 }
          continue
        }
        var item: ShelfItem
        if let existing = items[id] {
          item = existing
        } else {
          guard let kind = f["kind"]?.string.flatMap(ShelfItem.Kind.init(rawValue:)) else { fail(key); continue }
          item = ShelfItem(id: id, parentID: nil, sortKey: 0, kind: kind, title: "", addedAt: Date())
          made.insert(id)
        }
        if let v = f["parent"] { item.parentID = v.string }
        if let v = f["order"]?.number { item.sortKey = v }
        if let v = f["title"] { item.title = v.string ?? "" }
        if let v = f["url"], item.isPage { item.url = v.url }
        if let v = f["icon"] { item.icon = v.string }
        if let v = f["added"]?.date { item.addedAt = v }
        if let v = f["source"] { item.source = v.string }
        if let v = f["sourceId"] { item.sourceID = v.string }
        if let v = f["keepsTitle"]?.bool { item.keepsTitle = v }
        if item.isPage && item.url == nil { fail(key); made.remove(id); continue }
        items[id] = item
        touched.insert(id)
      }
      if items.removeValue(forKey: ShelfItem.unsortedID) != nil {
        removed.insert(ShelfItem.unsortedID)
        summary.deleted += 1
      }
      // Where each row can sit: the rows that came, and this Mac's left in a folder that went.
      var check = touched
      if !removed.isEmpty { for item in items.values where item.parentID.map(removed.contains) == true { check.insert(item.id) } }
      func folderGone(_ id: String) -> Bool {
        id == ShelfItem.unsortedID || removed.contains(id) || applier.isDeletedOnServer(LiveRecordKey(LiveSyncRecords.bookmark, id))
      }
      enum Place { case fine, waits, misplaced }
      func place(_ item: ShelfItem) -> Place {
        var depth = 0
        var seen: Set<String> = [item.id]
        var current = item
        while let parentID = current.parentID {
          if parentID == ShelfItem.unsortedID { return .misplaced }
          guard let parent = items[parentID] else { return folderGone(parentID) ? .misplaced : .waits }
          depth += 1
          if parent.kind != .folder || !seen.insert(parentID).inserted || depth > ShelfItem.maxDepth { return .misplaced }
          current = parent
        }
        if item.isPage { return item.parentID == nil ? .misplaced : .fine }
        return depth > ShelfItem.maxFolderDepth ? .misplaced : .fine
      }
      // First what waits for a folder that hasn't come (and what's in it, until nothing more does): it keeps what it was
      // here, or isn't made yet.
      var waiting = true
      while waiting {
        waiting = false
        for id in check.sorted() where touched.contains(id) {
          guard let item = items[id], place(item) == .waits else { continue }
          fail(LiveRecordKey(LiveSyncRecords.bookmark, id))
          items[id] = library.shelfItem(id)
          touched.remove(id)
          made.remove(id)
          waiting = true
        }
      }
      func defaultShelfID(addedAt: Date) -> String {
        let shelves = items.values.filter { $0.isShelf && !$0.isUnsorted }.sorted(by: BrowserLibrary.shelfOrder)
        if let bookmarks = shelves.first(where: { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("Bookmarks") == .orderedSame }) {
          return bookmarks.id
        }
        if let first = shelves.first { return first.id }
        let sortKey = SortKey.between(shelves.last?.sortKey, nil) ?? ((shelves.last?.sortKey ?? 0) + 1)
        let shelf = ShelfItem(id: UUID().uuidString, parentID: nil, sortKey: sortKey, kind: .folder,
                              title: "Bookmarks", icon: ShelfItem.defaultShelfIcon, addedAt: addedAt)
        items[shelf.id] = shelf
        touched.insert(shelf.id)
        made.insert(shelf.id)
        return shelf.id
      }
      for id in check.sorted() {
        guard var item = items[id], place(item) == .misplaced else { continue }
        if item.isPage {
          item.parentID = defaultShelfID(addedAt: item.addedAt)
        } else {
          item.parentID = nil
        }
        items[id] = item
        touched.insert(id)
      }
      summary.created += made.count
      summary.changed += touched.subtracting(made).count
      library.takeSyncedShelfItems(removing: removed, setting: touched.compactMap { items[$0] })
    }

    /// The account's extensions and defaults (`LiveExtensions.swift`), after the workspaces (a place in one names it).
    mutating func extensions() {
      let extensions = applier.applyExtensions(plan)
      summary.changed += extensions.changed
      for (key, fields) in extensions.declined { for field in fields { decline(key, field) } }
      for key in extensions.failed { fail(key) }
    }

    /// The tips seen (`Tips.applySynced`: every time takes the larger). A delete of the record (Reset account) is let go:
    /// this Mac's stays, and goes up again.
    mutating func tips() {
      let key = LiveRecordKey(LiveSyncRecords.tips, LiveSyncRecords.tipsID)
      if deletes(LiveSyncRecords.tips).contains(key) { library.changeLog.touchSetting(LiveSyncRecords.tipsSetting) }
      guard let f = plan.upserts[key], let tips = applier.sources.tips else { return }
      var seen: [String: Double] = [:]
      for tip in Tip.allCases { if let t = f[tip.rawValue]?.number { seen[tip.rawValue] = t } }
      tips.applySynced(seen: seen, resetAll: f["resetAll"]?.number, active: f["active"]?.number)
      summary.changed += 1
    }

    mutating func settings() {
      if let f = plan.upserts[LiveRecordKey(LiveSyncRecords.settings, LiveSyncRecords.libraryID)] {
        if let id = f["defaultProfile"]?.uuid, library.profiles.contains(where: { $0.id == id }) { library.defaultProfileID = id }
        if let mode = f["linkPreviewMode"]?.string.flatMap(LinkPreviewMode.init(rawValue:)) { library.linkPreviewMode = mode }
        summary.changed += 1
      }
      if let f = plan.upserts[LiveRecordKey(LiveSyncRecords.settings, LiveSyncRecords.preferencesID)], let p = applier.sources.preferences {
        if let json = f["customTheme"]?.string, let v = try? JSONDecoder().decode(CustomTheme.self, from: Data(json.utf8)), v != p.customTheme {
          p.customTheme = v
        }
        if let v = f["colorScheme"]?.string.flatMap(ColorSchemeSetting.init(rawValue:)), v != p.colorScheme { p.colorScheme = v }
        if let v = f["notifications"]?.string.flatMap(WebNotificationSetting.init(rawValue:)), v != p.notificationSetting {
          p.notificationSetting = v
          summary.notificationSettingChanged = true
        }
        if let v = f["newPagePosition"]?.string.flatMap(NewPagePosition.init(rawValue:)),
           v != p.newPagePosition || !p.newPagePositionIsSet {
          p.newPagePosition = v
        }
        if let v = LiveSyncRecords.favoriteRows(f["favoriteRows"]), v != p.favoriteRows || !p.favoriteRowsIsSet { p.favoriteRows = v }
        if let v = f["workspaceSwitchLanding"]?.string.flatMap(WorkspaceSwitchLanding.init(rawValue:)),
           v != p.workspaceSwitchLanding || !p.workspaceSwitchLandingIsSet {
          p.workspaceSwitchLanding = v
        }
        if let v = f["translationLanguage"]?.string, v != p.preferredLanguage { p.preferredLanguage = v }
        if let v = f["notTranslated"]?.array?.compactMap(\.string), v != p.languagesWithTranslationDisabled { p.languagesWithTranslationDisabled = v }
        if let v = LiveSyncRecords.buttonLayout(f["buttons"]), v != p.buttonLayout { p.buttonLayout = v }
        let preferencesKey = LiveRecordKey(LiveSyncRecords.settings, LiveSyncRecords.preferencesID)
        for key in LiveSyncRecords.syncedSwitches {
          guard let v = f[key.rawValue]?.bool, v != p.syncedBool(key) else { continue }
          // Another Mac's "on" for a switch only the person turns on here: held at this Mac's own value, so this Mac's
          // next diff doesn't read the difference as its own change and send "off" back.
          guard LiveSyncRecords.appliesFromSync(key, v) else { decline(preferencesKey, key.rawValue); continue }
          p.setSyncedBool(key, v)
          summary.changedSwitches.insert(key)
        }
        summary.changed += 1
      }
      let commands = applier.applyCommands(plan)
      summary.changed += commands.changed
      for (key, fields) in commands.declined { for field in fields { decline(key, field) } }
      for key in commands.failed { fail(key) }
      if let f = plan.upserts[LiveRecordKey(LiveSyncRecords.settings, LiveSyncRecords.dewAgentID)], let a = applier.sources.dewAgent {
        // Kept as it came, even an id this build doesn't know: never rewritten to `default` here.
        if let v = f["model"]?.string, v != a.modelID { a.modelID = v }
        // The effort per model: a record from a build before it lacks the field and leaves this Mac's as it is.
        if let v = f["efforts"]?.object?.compactMapValues(\.string), v != a.efforts { a.efforts = v }
        // Settings › AI: a field an older build's record lacks leaves the switch as it is.
        if let v = f[AIControls.enabledKey]?.bool, v != a.ai.enabled { a.ai.enabled = v }
        for feature in AIFeature.synced {
          if let v = f[feature.key]?.bool { a.ai.set(feature, on: v) }
        }
        if let v = f["tidyInstructions"]?.string, v != a.tidyInstructions { a.tidyInstructions = v }
        summary.changed += 1
      }
    }

    // MARK: Agents' threads

    /// This Mac's own thread whose source turned private: it stays here, local for good, whatever comes back of what it
    /// took back from the server (its own retirement and tombstones).
    func keptPrivate(_ id: UUID) -> Bool {
      guard let thread = library.agentThread(id) else { return false }
      return !thread.isRemote && thread.sourceIsPrivate == true
    }

    /// Threads taken back on another Mac (deleted, or turned private there): kept as such here, and the thread goes with
    /// its tab, folder and pages; this Mac's own one whose source turned private there stays here, private. A delete of
    /// the record is let go (they're never deleted; a reset empties the account, and this Mac's go up again).
    mutating func agentRetired() {
      var retired: [UUID: Date] = [:]
      var sourcePrivate = Set<UUID>()
      for (key, f) in upserts(LiveSyncRecords.agentRetired) {
        guard let id = UUID(uuidString: key.id) else { continue }
        retired[id] = Date(timeIntervalSince1970: f["at"]?.number ?? 0)
        if f["private"]?.bool == true { sourcePrivate.insert(id) }
      }
      guard !retired.isEmpty else { return }
      library.takeRetiredAgentThreads(retired, sourcePrivate: sourcePrivate)
      for id in retired.keys.sorted(by: { $0.uuidString < $1.uuidString }) where library.agentThread(id) != nil && !keptPrivate(id) {
        applier.deleteAgentThread(id)
        summary.deleted += 1
      }
    }

    /// Threads: another Mac's made here as a chat with no folder ("On <Mac name>", drawn from its events), changed
    /// field by field. What a thread's run is doing (`execution`) is taken only for another Mac's thread: this Mac's own is
    /// only ever written here. A thread taken back is never made again.
    mutating func agentThreads() {
      let device = applier.sources.deviceID
      // Only another Mac's thread goes with its record: this Mac's own goes only by its retirement (`agentRetired`),
      // never with its pages on a tombstone (its source turned unverified there, a reset).
      for key in deletes(LiveSyncRecords.agentThread) {
        guard let id = UUID(uuidString: key.id), library.agentThread(id)?.isRemote == true else { continue }
        applier.deleteAgentThread(id)
        summary.deleted += 1
      }
      for (key, f) in upserts(LiveSyncRecords.agentThread) {
        guard let id = UUID(uuidString: key.id) else { fail(key); continue }
        if library.retiredAgentThreads[id] != nil { continue }
        if let kept = library.agentThread(id) {
          // This Mac's own thread archived or brought back on another Mac: through its archive here.
          if !kept.isRemote, let v = f["archived"] {
            let at = v.number.map(Date.init(timeIntervalSince1970:))
            if (at == nil) != (kept.archivedAt == nil) { applier.archiveAgentThread(id, at) }
          }
          library.updateAgentThread(id) { Self.applyThreadFields(f, to: &$0) }
          if let thread = library.agentThread(id), let tab = thread.tabID.flatMap(library.tab(withID:)), tab.title != thread.displayTitle {
            tab.title = thread.displayTitle
          }
          summary.changed += 1
          continue
        }
        guard let kind = f["kind"]?.string.map({ AgentThread.Kind(rawValue: $0) ?? .outside }), let created = f["created"]?.number else {
          fail(key)
          continue
        }
        // A thread's record names the Mac that runs it; one that doesn't (written by a Mac that only shows it) is no one's
        // to make here.
        guard let mac = f["executionMac"]?.string else { continue }
        var thread = AgentThread(id: id, kind: kind, agentName: f["agentName"]?.string ?? "Agent", title: f["title"]?.string,
                                 sourceWorkspaceID: f["sourceWorkspace"]?.uuid, sourceProfileID: f["sourceProfile"]?.uuid,
                                 surface: f["surface"]?.string.flatMap(AgentThread.Surface.init(rawValue:)) ?? .outside,
                                 createdAt: Date(timeIntervalSince1970: created), executionMacID: mac, sourceIsPrivate: false)
        thread.isRemote = mac != device
        Self.applyThreadFields(f, to: &thread)
        applier.openAgentThread(thread)
        if library.agentThread(id) == nil { fail(key); continue }
        summary.created += 1
      }
    }

    static func applyThreadFields(_ f: LiveFields, to thread: inout AgentThread) {
      func date(_ field: String) -> Date?? { f[field].map { $0.number.map(Date.init(timeIntervalSince1970:)) } }
      // A title cut for its record (`maxTitleBytes`) isn't this Mac's longer one changed.
      if let v = f["title"], v.string != thread.title.map({ LiveSyncRecords.clipped($0, to: LiveSyncRecords.maxTitleBytes) }) { thread.title = v.string }
      // An earlier build sends Dew Agent's older name: kept as Dew Agent's (`AgentThread.agentName`).
      if let v = f["agentName"]?.string.map({ AgentThread.agentName($0, kind: thread.kind) }),
         v != LiveSyncRecords.clipped(thread.agentName, to: LiveSyncRecords.maxNameBytes) { thread.agentName = v }
      if let v = f["titleSource"] { thread.titleSource = v.string.flatMap(AgentThread.TitleSource.init(rawValue:)) }
      if let v = date("archived") { thread.archivedAt = v }
      if let v = date("readAt") { thread.readAt = v }
      if let v = date("usedAt") { thread.usedAt = v }
      if let v = date("lastMessage") { thread.lastMessageAt = v }
      if let v = date("lastActivity") { thread.lastActivityAt = v }
      guard thread.isRemote else { return }
      if let v = f["executionMacName"] { thread.executionMacName = v.string }
      if let e = f["execution"]?.object {
        thread.state = e["state"]?.string.flatMap(AgentThread.State.init(rawValue:)) ?? .idle
        thread.runID = e["runId"]?.uuid
        thread.pendingRequest = e["pendingId"]?.uuid.map {
          AgentThread.PendingRequest(id: $0, runID: thread.runID, title: e["pendingTitle"]?.string ?? "")
        }
      }
    }

    /// Events: what happened in a thread, made here once its thread is here (else tried again after the next sync), and
    /// changed field by field (a reply's delivery, as the Mac that delivers it says). A taken-back thread's are let go.
    /// A tombstone takes only another Mac's thread's event: this Mac's own events go only with their thread (its delete or
    /// retirement), never with tombstones that come back.
    mutating func agentEvents() {
      for key in deletes(LiveSyncRecords.agentEvent) {
        guard let id = UUID(uuidString: key.id), let event = library.agentThreadEvent(id),
              library.agentThread(event.threadID)?.isRemote == true else { continue }
        library.removeAgentThreadEvent(id)
        summary.deleted += 1
      }
      for (key, f) in upserts(LiveSyncRecords.agentEvent) {
        guard let id = UUID(uuidString: key.id) else { fail(key); continue }
        let thread = f["thread"]?.uuid ?? library.agentThreadEvent(id)?.threadID
        if let thread, library.retiredAgentThreads[thread] != nil { continue }
        if library.agentThreadEvent(id) != nil {
          library.updateAgentThreadEvent(id) { Self.applyEventFields(f, to: &$0) }
          summary.changed += 1
          continue
        }
        guard let thread, library.agentThread(thread) != nil, let kind = f["kind"]?.string.flatMap(AgentThreadEvent.Kind.init(rawValue:)),
              let author = f["author"]?.string.flatMap(AgentThreadEvent.Author.init(rawValue:)), let created = f["created"]?.number else {
          fail(key)
          continue
        }
        var event = AgentThreadEvent(id: id, threadID: thread, kind: kind, author: author, text: f["text"]?.string ?? "",
                                     requestID: f["requestId"]?.uuid, createdAt: Date(timeIntervalSince1970: created))
        Self.applyEventFields(f, to: &event)
        library.insertAgentThreadEvent(event)
        summary.created += 1
      }
    }

    static func applyEventFields(_ f: LiveFields, to event: inout AgentThreadEvent) {
      if let v = f["claimed"] { event.claimedAt = v.number.map(Date.init(timeIntervalSince1970:)) }
      if let v = f["delivery"] { event.delivery = v.string.flatMap(AgentThreadEvent.Delivery.init(rawValue:)) }
      if let v = f["deliveryNote"] { event.deliveryNote = v.string }
      if let v = f["fromMac"] { event.fromMac = v.string }
    }
  }
}
