import Foundation

/// What live sync's records are made from: the library, and the settings kept outside it.
@MainActor
public struct LiveSyncSources {
  public var library: BrowserLibrary
  public var preferences: Preferences?
  public var dewAgent: DewAgentSettings?
  /// The keyboard and search settings (`commandsettings`, `remap`, `sitesearch`), and the shortcuts built from them.
  public var shortcuts: ShortcutStore?
  /// The tips seen (`Tips`).
  public var tips: Tips?
  /// The account's extensions and default password manager / ad blocker (`webext`, `extdefaults`: `LiveExtensions.swift`).
  /// Attached once the app has them (`LiveSyncService.attachExtensions`).
  public var extensions: ExtensionsModel?
  /// This Mac, as live sync names it (`DewBackendConfig`): the Mac an agent's thread made here runs on (set by
  /// `LiveSyncService`).
  public var deviceID: String?
  public var deviceName: String?

  public init(library: BrowserLibrary, preferences: Preferences? = nil, dewAgent: DewAgentSettings? = nil, shortcuts: ShortcutStore? = nil,
              tips: Tips? = nil, extensions: ExtensionsModel? = nil) {
    self.library = library
    self.preferences = preferences
    self.dewAgent = dewAgent
    self.shortcuts = shortcuts
    self.tips = tips
    self.extensions = extensions
  }
}

/// The session as live sync's records, one item at a time: what this Mac
/// would have on the server for it now, or nil when it has none (gone, or never synced). Every record of a collection has
/// every field (`.null` for none), so a field missing on one side is never a difference.
@MainActor
public enum LiveSyncRecords {
  public nonisolated static let workspace = "workspace"
  public nonisolated static let page = "page"
  public nonisolated static let folder = "folder"
  public nonisolated static let divider = "divider"
  public nonisolated static let profile = "profile"
  public nonisolated static let favorite = "favorite"
  public nonisolated static let site = "site"
  public nonisolated static let rule = "rule"
  /// A tweak (`Tweak`).
  public nonisolated static let tweak = "tweak"
  /// "Turn off all tweaks" (`BrowserLibrary.tweaksOff`), one record (`tweakSettingsID`). A collection of its own, not a
  /// record of `settings`: a build from before tweaks diffs `settings` as a whole, so it would delete a record there it
  /// doesn't make (`LiveSyncEngine.diffAll`), at every start. A collection it doesn't know it leaves alone.
  public nonisolated static let tweakSettings = "tweaksettings"
  /// A drawn symbol (`DrawnSymbol`): its source, which every Mac checks again.
  public nonisolated static let symbol = "symbol"
  public nonisolated static let settings = "settings"
  /// The tips seen, one record (`tipsID`; `Tips`). A collection of its own, as `tweakSettings`: a build from before it
  /// would delete a `settings` record it doesn't make. Never deleted: a delete of it (Reset account) is let go, and this
  /// Mac's goes up again. Not in `structure` either, so nothing here takes its absence for a delete.
  public nonisolated static let tips = "tips"
  public nonisolated static let visit = "visit"
  /// A range of history cleared on a Mac (`LiveHistory`).
  public nonisolated static let historyClear = "historyclear"
  public nonisolated static let cookies = "cookies"
  /// A row of Shelves (`ShelfItem`): a shelf, a folder or a page, by its id.
  public nonisolated static let bookmark = "bookmark"
  /// A Mac's "my Shelves are all up" (`LiveSyncService.meetShelves`): one record per device (its id), written once that
  /// Mac met the account's Shelves and none of its bookmark changes are pending. A Mac about to meet waits while a
  /// bookmark row on the server was last written by a device without one (its first upload isn't finished). Never
  /// deleted; not in `structure`, so nothing takes its absence for a delete. Its field: `at` (seconds).
  public nonisolated static let shelvesMet = "shelvesmet"
  /// Each Mac's sync switches as they are on it (`LiveSyncService.noteMacSync`): one record per device (its id), field
  /// `cookies` (it syncs cookies) and `seen` (seconds, written again once a day while it syncs). A new Mac starts with
  /// Cookies on when another Mac that wrote here in the last 30 days has it on (`LiveSyncService.carryCookiesIfDue`).
  /// A collection of its own, as `shelvesMet`: a build from before it would delete a `settings` record it doesn't make.
  /// Readable on a sealed account too (a joining Mac reads it before it has the key); never deleted; not in `structure`.
  public nonisolated static let macSync = "macsync"
  /// End-to-end encrypted history's key records: `account` (which key seals the
  /// account's history, by `keyId`) and `recovery` (the key wrapped with the recovery code). Taken by `LiveSyncService`
  /// itself, never applied to the model.
  public nonisolated static let syncKey = "synckey"

  // MARK: Sealing

  /// Per collection, the fields sealed once the account is (as the server's `SEALED`): what names a site, a page, or the
  /// person's words or content. Everything else is structure and stays readable.
  public nonisolated static let sealedFields: [String: Set<String>] = [
    profile: ["name"],
    // Shelves: a page's address, every row's title (shelves' and folders' names too) and whether it's the person's own,
    // its icon, and what it was imported from.
    bookmark: ["title", "url", "icon", "keepsTitle", "source", "sourceId"],
    // `pinnedExtensions` (here and in `settings`): pins as earlier builds sent them, still sealed while they do;
    // no build reads them (an extension's pins go in its `webext` record).
    // `theme`: the workspace's own colors (`Workspace.theme`), as the person's theme is in `settings` (`customTheme`).
    workspace: ["title", "icon", "iconUrl", "pinnedExtensions", "theme"],
    folder: ["name", "icon"],
    divider: ["name", "icon"],
    // A page's and a favorite's pinned address, under its name before format 1 too (`lockedUrl`, a favorite under
    // `applet`): a Mac writes those until the server knows format 1, and rows of an account not moved yet have them.
    page: ["url", "title", "overriddenTitle", "favicon", "pinnedUrl", "lockedUrl"],
    favorite: ["url", "title", "overriddenTitle", "favicon", "pinnedUrl"],
    EarlierNames.favoriteCollection: ["url", "title", "overriddenTitle", "favicon", "lockedUrl"],
    site: ["camera", "microphone", "location", "notifications", "autoPlay", "adBlock", "popOuts", "zoom", "userAgent", "openIn"],
    rule: ["match", "text"],
    tweak: ["recipe", "versions", "source"],
    // `buttons`: the person's button layout, whose `command:<id>` tokens can name their own commands and extensions.
    // `tone`, `role` and `instructions`: Dew Agent's, no longer written, but older builds still write them.
    // `savedPrompts`: Dew Agent's saved prompts, no longer written, but older builds still write them.
    settings: ["pinnedExtensions", "customTheme", "translationLanguage", "notTranslated", "tone", "role", "savedPrompts", "instructions",
               "tidyInstructions", "buttons"],
    visit: ["url", "title"],
    cookies: ["cookies"],
    // The search engines (a custom one is an address template), an extension's name, the default
    // password manager and ad blocker (an extension's id), a thread's title, what its run waits on and the Mac it runs on
    // (Mac names often hold the person's), and an event's words.
    commandSettings: ["searchEngine", "researchEngine"],
    // A Site Search keyword's address (its keyword is the record's id: opaque).
    siteSearch: ["address"],
    // A built-in keyword turned off: its one field carries the keyword (its id is opaque).
    siteSearchOff: ["off"],
    webext: ["name"],
    extDefaults: ["passwordManager", "adBlocker"],
    agentThread: ["title", "execution", "executionMacName"],
    agentEvent: ["text", "deliveryNote"],
    // A drawn symbol's name and its SVG source: the person's own drawing.
    symbol: ["name", "svg"],
  ]
  /// Per collection, the fields whose null means what a record without them means (a workspace's `theme`: the app's
  /// theme). A Mac doesn't send null over a row that never had one (`LiveSyncEngine`): an earlier build's rows have no
  /// `theme`, and a Mac just updated would otherwise clear colors another Mac set before this one pulled them.
  public nonisolated static let absentIsNull: [String: Set<String>] = [workspace: ["theme"]]
  /// Collections whose ids would say something (a site's host, a visit's url-derived uuid, a cookie set's site, an
  /// extension's Web Store id): opaque on the server (`SyncKey.opaqueID`, keyed per account, so dedupe holds).
  public nonisolated static let opaqueIDs: Set<String> = [site, visit, cookies, webext, siteSearch, siteSearchOff]
  /// The fields known to stay readable, per collection (structure: ids, order, membership, switches, times); with
  /// `sealedFields`, every field a record builder writes is classed (a test checks). `settings` and `commandsettings`
  /// keep their switches and enums readable by name.
  public nonisolated static let readableFields: [String: Set<String>] = [
    profile: ["color", "order"],
    // Where a row is on Shelves, what it is, when it was added.
    bookmark: ["parent", "order", "kind", "added"],
    workspace: ["incognito", "profile", "autoClosing", "archived", "order"],
    folder: ["workspace", "collapsed", "before", "after", "pinned", "locked"],
    divider: ["folder", "order", "collapsed", "before", "after"],
    page: ["workspace", "parent", "order", "side", "pinned", "locked", "collapsed", "snooze", "attachedTo", "folder", "divider", "profile"],
    favorite: ["scope", "order", "pinned", "originWorkspace", "originPreviousTab", "originParentTab", "originPreviousSibling"],
    EarlierNames.favoriteCollection: ["scope", "order", "locked", "originWorkspace", "originPreviousTab", "originParentTab", "originPreviousSibling"],
    site: [],
    rule: ["workspace", "order"],
    tweak: ["on", "version", "created", "updated", "order"],
    visit: ["time"],
    // `empty`: on a sealed account, whether the sealed set is empty, for the server's wipe check (sent, never applied).
    cookies: ["empty"],
    commandSettings: ["style", "singleKeys", "focusToggle", "clash", "searchFromAnyApp", "blur", "quitProtection", "expertMode"],
    siteSearch: [],
    siteSearchOff: [],
    // Where it's on: also a `w<workspace id>` field per workspace (`readable(_:field:)`).
    webext: ["on", "pinned"],
    extDefaults: [],
    // The agent's name is the tool's ("Claude Code", "Codex"); `lastMessage` and `lastActivity` are times.
    agentThread: ["kind", "agentName", "titleSource", "sourceWorkspace", "sourceProfile", "surface", "executionMac", "archived", "readAt",
                  "usedAt", "created", "lastMessage", "lastActivity"],
    agentEvent: ["thread", "kind", "author", "requestId", "created", "claimed", "delivery", "fromMac"],
    // A drawn symbol's format, who drew it (`dewAgent`, `you`, `agent`) and when.
    symbol: ["format", "by", "created"],
  ]
  /// The collections that are structure whole (switches, enums, key combinations, times; `synckey`'s wrap is sealed by
  /// itself): nothing in them is sealed. With `sealedFields`, every collection is classed (a test checks).
  public nonisolated static let wholeReadable: Set<String> = [tweakSettings, remap, tips, historyClear, syncKey, shelvesMet, macSync, agentRetired]
  /// `settings`' readable fields: the library's default profile and link previews, Preferences' scheme, notifications
  /// and switches, Dew Agent's model, its effort for each model (levels by model id) and switches. Its words and choices of
  /// content are in `sealedFields`.
  public static var readableSettingsFields: Set<String> {
    Set(["defaultProfile", "linkPreviewMode", "colorScheme", "notifications", "newPagePosition", "favoriteRows",
         "workspaceSwitchLanding", "model", "efforts", AIControls.enabledKey])
      .union(syncedSwitches.map(\.rawValue)).union(AIFeature.synced.map(\.key))
      // The switches' names before format 1 (`LiveSyncNames.wire`).
      .union(EarlierNames.settingFields.keys)
  }
  /// The fields known to stay readable in `collection` (`readableFields`, and `settings`' by name).
  public static func readable(_ collection: String) -> Set<String>? {
    collection == settings ? readableSettingsFields : readableFields[collection]
  }

  /// Whether `field` of `collection` is known to stay readable: the listed fields, and an extension's per-workspace
  /// places (`w<workspace id>`, `LiveExtensions.workspaceField`).
  public static func isReadable(_ collection: String, field: String) -> Bool {
    if readable(collection)?.contains(field) == true { return true }
    return collection == webext && workspaceID(field: field) != nil
  }

  /// In the order they're pushed (and their pending changes sorted): what a record points at comes first. Shelves go
  /// before the workspaces: after "Reset account", the other Macs wait for the account's workspaces before they join, so
  /// by then every bookmark row is there to meet theirs (`LiveSyncService.meetShelves`).
  /// Agents' threads go after everything else of the library, a thread's retirement before it, and its events after it.
  public nonisolated static let collections = [profile, bookmark, shelvesMet, macSync, workspace, folder, divider, page, favorite, site, rule, tweak, tweakSettings,
                                               symbol, settings, commandSettings, remap, siteSearch, siteSearchOff, tips, webext, extDefaults, agentRetired, agentThread, agentEvent,
                                               visit, historyClear, cookies]
  /// The collections made from the library and the settings (a whole library's records cover these).
  /// Agents' threads are (a thread here no more is one that went), not their events nor retirements (a join or a trim
  /// never takes those for deleted).
  /// With favorites' collection from before format 1 (`EarlierNames.favoriteCollection`): this Mac no longer makes a
  /// record there, so its full diff deletes what the account still has there, as it sends each under `favorite`
  /// (`LiveSyncNames`).
  public nonisolated static let structure: Set<String> = [profile, bookmark, workspace, folder, divider, page, favorite, site, rule, tweak, tweakSettings,
                                                          symbol, settings, commandSettings, remap, siteSearch, siteSearchOff, agentThread,
                                                          EarlierNames.favoriteCollection]

  /// The default site row's id, and the settings records'.
  public nonisolated static let defaultSiteID = "default"
  public nonisolated static let libraryID = "library"
  public nonisolated static let preferencesID = "preferences"
  /// Dew Agent's settings record (since sync format 2; before, `EarlierNames.agentID`, read as it: `LiveSyncNames`).
  public nonisolated static let dewAgentID = "dewAgent"
  /// The one `tweakSettings` record's id.
  public nonisolated static let tweakSettingsID = "all"
  /// The one `tips` record's id.
  public nonisolated static let tipsID = "all"
  /// The change log's setting keys for the settings kept outside the library (`ModelChangeLog.touchSetting`).
  public nonisolated static let preferencesSetting = "live.preferences"
  public nonisolated static let dewAgentSetting = "live.dewAgent"
  public nonisolated static let tipsSetting = "live.tips"

  /// Fields that change as pages load (navigations, titles, icons): sent lazily, and never applied to a page that's
  /// loaded here.
  public nonisolated static let ambientFields: Set<String> = ["url", "title", "favicon"]

  public nonisolated static func isAmbient(_ key: LiveRecordKey, field: String) -> Bool {
    switch key.collection {
    case page, favorite: ambientFields.contains(field)
    // Where an empty folder or divider shows: tidying keeps it up to date on each Mac (`FolderLayout.normalize`), so it
    // rides along with the next push.
    case folder, divider: field == "before" || field == "after"
    case cookies, visit: true
    // The account's last active day: once a day per Mac, with the next push.
    case tips: field == "active"
    default: false
    }
  }

  // MARK: Changed items

  /// The records of the items the change log names (each item's, or nil for one that has none any more). A page's
  /// workspace comes along (whether it's a new workspace's placeholder depends on its pages).
  public static func records(for drained: ModelChangeLog.Drained, in sources: LiveSyncSources) -> [LiveRecordKey: LiveFields?] {
    let library = sources.library
    var out: [LiveRecordKey: LiveFields?] = [:]
    var workspaces = Set(drained.workspaces.map(ObjectIdentifier.init))
    var touched = drained.workspaces
    for tab in drained.tabs {
      // At an address that can't sync: nothing is written, so its record stays as it was (`holdsPage`).
      if !holdsPage(tab, in: library) { out[LiveRecordKey(page, tab.id.uuidString)] = .some(pageRecord(tab, in: library)) }
      if let ws = tab.workspace, workspaces.insert(ObjectIdentifier(ws)).inserted { touched.append(ws) }
    }
    for ws in touched { out[LiveRecordKey(workspace, ws.id.uuidString)] = .some(workspaceRecord(ws, in: library)) }
    for f in drained.folders { out[LiveRecordKey(folder, f.id.uuidString)] = .some(folderRecord(f, in: library)) }
    for d in drained.dividers { out[LiveRecordKey(divider, d.id.uuidString)] = .some(dividerRecord(d, in: library)) }
    // (A page unpinned into a workspace has its page record above: its favorite record goes.)
    for tab in drained.favorites where !holdsFavorite(tab) { out[LiveRecordKey(favorite, tab.id.uuidString)] = .some(favoriteRecord(tab)) }
    for id in drained.profiles { out[LiveRecordKey(profile, id.uuidString)] = .some(library.profiles.first { $0.id == id }.map(profileRecord)) }
    for row in drained.sites {
      if row === library.defaultPagePreference {
        out[LiveRecordKey(site, defaultSiteID)] = .some(siteFields(row))
      } else if let id = siteID(row.host), library.pagePreferences.contains(where: { $0 === row }) {
        out[LiveRecordKey(site, id)] = .some(siteFields(row))
      }
    }
    for key in drained.removedSites {
      guard let id = siteID(key), out[LiveRecordKey(site, id)] == nil else { continue }
      out[LiveRecordKey(site, id)] = .some(library.pagePreferences.first { siteID($0.host) == id }.map(siteFields))
    }
    for id in drained.linkRules {
      out[LiveRecordKey(rule, id.uuidString)] = .some(library.linkRules.first { $0.id == id }.flatMap { ruleRecord($0, in: library) })
    }
    if !drained.settings.isDisjoint(with: librarySettings) { out[LiveRecordKey(settings, libraryID)] = .some(libraryRecord(library)) }
    if drained.settings.contains(SettingKey.tweaksOff) { out[LiveRecordKey(tweakSettings, tweakSettingsID)] = .some(tweaksRecord(library)) }
    for id in drained.tweaks { out[LiveRecordKey(tweak, id.uuidString)] = .some(library.tweak(withID: id).flatMap { tweakRecord($0, in: library) }) }
    for id in drained.drawnSymbols { out[LiveRecordKey(symbol, id.uuidString)] = .some(library.drawnSymbol(withID: id).map(symbolRecord)) }
    if drained.settings.contains(preferencesSetting), let p = sources.preferences {
      out[LiveRecordKey(settings, preferencesID)] = .some(preferencesRecord(p))
    }
    if drained.settings.contains(dewAgentSetting), let a = sources.dewAgent { out[LiveRecordKey(settings, dewAgentID)] = .some(dewAgentRecord(a)) }
    if drained.settings.contains(tipsSetting), let t = sources.tips { out[LiveRecordKey(tips, tipsID)] = .some(tipsRecord(t)) }
    for id in drained.bookmarks { out[LiveRecordKey(bookmark, id)] = .some(library.shelfItem(id).flatMap(bookmarkRecord)) }
    out.merge(agentRecords(for: drained, in: sources)) { $1 }
    return out
  }

  /// Every record of the library and the settings (a join, a library swapped in, live sync turned on). Not the
  /// extensions': they're compared on their own (`LiveSyncService.outgoingExtensions`).
  public static func all(_ sources: LiveSyncSources) -> [LiveRecordKey: LiveFields] {
    let library = sources.library
    var out: [LiveRecordKey: LiveFields] = [:]
    for ws in syncedWorkspaces(library) {
      out[LiveRecordKey(workspace, ws.id.uuidString)] = workspaceRecord(ws, in: library)
      for tab in ws.tabs { if let r = pageRecord(tab, in: library) { out[LiveRecordKey(page, tab.id.uuidString)] = r } }
      for f in ws.folders {
        if let r = folderRecord(f, in: library) { out[LiveRecordKey(folder, f.id.uuidString)] = r }
        for d in f.dividers { if let r = dividerRecord(d, in: library) { out[LiveRecordKey(divider, d.id.uuidString)] = r } }
      }
    }
    for p in library.profiles { out[LiveRecordKey(profile, p.id.uuidString)] = profileRecord(p) }
    for tab in library.allFavorites { if let r = favoriteRecord(tab) { out[LiveRecordKey(favorite, tab.id.uuidString)] = r } }
    for row in library.pagePreferences { if let id = siteID(row.host) { out[LiveRecordKey(site, id)] = siteFields(row) } }
    out[LiveRecordKey(site, defaultSiteID)] = siteFields(library.defaultPagePreference)
    for r in library.linkRules { if let fields = ruleRecord(r, in: library) { out[LiveRecordKey(rule, r.id.uuidString)] = fields } }
    for t in library.tweaks { if let fields = tweakRecord(t, in: library) { out[LiveRecordKey(tweak, t.id.uuidString)] = fields } }
    for s in library.drawnSymbols { out[LiveRecordKey(symbol, s.id.uuidString)] = symbolRecord(s) }
    out[LiveRecordKey(settings, libraryID)] = libraryRecord(library)
    out[LiveRecordKey(tweakSettings, tweakSettingsID)] = tweaksRecord(library)
    if let p = sources.preferences { out[LiveRecordKey(settings, preferencesID)] = preferencesRecord(p) }
    if let a = sources.dewAgent { out[LiveRecordKey(settings, dewAgentID)] = dewAgentRecord(a) }
    out.merge(commandRecords(sources)) { $1 }
    if let t = sources.tips { out[LiveRecordKey(tips, tipsID)] = tipsRecord(t) }
    out.merge(bookmarkRecords(library)) { $1 }
    out.merge(allAgentRecords(sources)) { $1 }
    return out
  }

  /// Every row of Shelves as a record.
  public static func bookmarkRecords(_ library: BrowserLibrary) -> [LiveRecordKey: LiveFields] {
    var out: [LiveRecordKey: LiveFields] = [:]
    out.reserveCapacity(library.shelfItems.count)
    for item in library.shelfItems.values { if let fields = bookmarkRecord(item) { out[LiveRecordKey(bookmark, item.id)] = fields } }
    return out
  }

  /// One record by its key, as this Mac has it now (nil: none here).
  public static func record(for key: LiveRecordKey, in sources: LiveSyncSources) -> LiveFields? {
    let library = sources.library
    let id = UUID(uuidString: key.id)
    let all = library.workspaces + library.archivedWorkspaces
    switch key.collection {
    case workspace: return id.flatMap(library.workspace(withID:)).flatMap { workspaceRecord($0, in: library) }
    case page:
      return id.flatMap { id in all.lazy.compactMap { $0.tabs.first { $0.id == id } }.first }.flatMap { pageRecord($0, in: library) }
    case folder: return id.flatMap { id in all.lazy.compactMap { $0.folder(withID: id) }.first }.flatMap { folderRecord($0, in: library) }
    case divider:
      return id.flatMap { id in all.lazy.flatMap(\.folders).compactMap { $0.divider(withID: id) }.first }.flatMap { dividerRecord($0, in: library) }
    case profile: return library.profiles.first { $0.id == id }.map(profileRecord)
    case favorite: return library.allFavorites.first { $0.id == id }.flatMap(favoriteRecord)
    case site:
      if key.id == defaultSiteID { return siteFields(library.defaultPagePreference) }
      return library.pagePreferences.first { siteID($0.host) == key.id }.map(siteFields)
    case rule: return library.linkRules.first { $0.id == id }.flatMap { ruleRecord($0, in: library) }
    case tweak: return id.flatMap(library.tweak(withID:)).flatMap { tweakRecord($0, in: library) }
    case tweakSettings: return key.id == tweakSettingsID ? tweaksRecord(library) : nil
    case symbol: return id.flatMap(library.drawnSymbol(withID:)).map(symbolRecord)
    case tips: return key.id == tipsID ? sources.tips.map(tipsRecord) : nil
    case settings:
      switch key.id {
      case libraryID: return libraryRecord(library)
      case preferencesID: return sources.preferences.map(preferencesRecord)
      case dewAgentID: return sources.dewAgent.map(dewAgentRecord)
      default: return nil
      }
    case commandSettings, remap, siteSearch, siteSearchOff: return commandRecord(for: key, in: sources)
    case webext, extDefaults: return extensionRecord(for: key, in: sources)
    case bookmark: return library.shelfItem(key.id).flatMap(bookmarkRecord)
    case agentThread, agentEvent, agentRetired: return agentRecord(for: key, in: sources)
    default: return nil
    }
  }

  // MARK: Items

  /// The workspaces live sync carries: open, then archived; never private ones, External links (gone), Agents or the tour's
  /// Playground. Quick is carried: its pages are the person's on every Mac, under its one id. Agents stays on this Mac,
  /// with its pages and folders: its threads sync as their own records (`agentThread`).
  public static func syncedWorkspaces(_ library: BrowserLibrary) -> [Workspace] {
    let archived = library.archivedWorkspaces.filter { !library.workspaces.contains($0) }
    return (library.workspaces + archived).filter(isSynced)
  }

  static func isSynced(_ ws: Workspace) -> Bool { !ws.isPrivate && !ws.isExternalLinks && !ws.isAgents && !ws.isPlayground }

  static func isSynced(_ ws: Workspace, in library: BrowserLibrary) -> Bool {
    library.contains(ws) && isSynced(ws) && !library.liveSyncDetachedWorkspaces().contains(ws.id.uuidString)
  }

  /// A synced workspace turned incognito (here, or on another Mac: `liveSyncDetachedWorkspaces`): its record keeps only
  /// that, so the other Macs keep their copy unsynced instead of deleting it, and its pages' records go. Nil for one that
  /// isn't (the service sends it only over a record the server has).
  static func incognitoStub(_ key: LiveRecordKey, in library: BrowserLibrary) -> LiveFields? {
    guard key.collection == workspace, let id = UUID(uuidString: key.id), let ws = library.workspace(withID: id), library.contains(ws),
          !ws.isBuiltIn, ws.isPrivate || library.liveSyncDetachedWorkspaces().contains(key.id) else { return nil }
    var stub = workspaceFields(ws, in: library).mapValues { _ in LiveValue.null }
    stub["incognito"] = .bool(true)
    return stub
  }

  public nonisolated static func isIncognitoStub(_ fields: LiveFields?) -> Bool { fields?["incognito"]?.bool == true }

  static func workspaceRecord(_ ws: Workspace, in library: BrowserLibrary) -> LiveFields? {
    guard isSynced(ws, in: library) else { return nil }
    return workspaceFields(ws, in: library)
  }

  private static func workspaceFields(_ ws: Workspace, in library: BrowserLibrary) -> LiveFields {
    let archived = !library.workspaces.contains(ws)
    return [
      "incognito": .bool(false),
      // Quick keeps its legacy wire title ("Quick") so Macs on older builds don't ping-pong it against the local name
      // ("Junk drawer", `Workspace.quickTitle`).
      "title": LiveValue(ws.isQuick ? "Quick" : ws.title),
      "icon": LiveValue(ws.icon),
      "iconUrl": LiveValue(isRemoteImageURL(ws.iconURL) ? ws.iconURL?.absoluteString : nil),
      "profile": LiveValue(ws.profileID),
      // Its own colors as JSON (`CustomTheme.json`, sorted keys); null: the app's theme. Dew's own never have any.
      "theme": LiveValue(ws.isBuiltIn ? nil : ws.theme?.json),
      // Kept under its old name for Macs on earlier builds: false for every synced workspace now (only incognito ones close
      // when emptied, and they never sync), so theirs stop closing too.
      "autoClosing": .bool(false),
      "archived": archived ? .number(seconds(ws.archivedTimestamp) ?? 1) : .null,
      "order": .number(ws.sortKey),
    ]
  }

  /// A page of a synced workspace, not in the undo window, not a fresh New Page, tour practice page or Dew's own moment's
  /// page (`TabLiveState.isDewsOwn`), with an address another Mac can open.
  static func pageRecord(_ tab: BrowserTab, in library: BrowserLibrary) -> LiveFields? {
    guard let ws = tab.workspace, isSynced(ws, in: library), ws.tabs.contains(tab), !tab.liveState.pendingDeletion,
          !tab.isFreshNewPage, !tab.isPlaygroundPractice, !tab.liveState.isDewsOwn,
          let url = pageURLString(tab) else { return nil }
    let parent = tab.parent.flatMap { $0.parent == nil && ws.tabs.contains($0) && pageRecordable($0) ? $0 : nil }
    return [
      "workspace": .string(ws.id.uuidString),
      "parent": LiveValue(parent?.id),
      "order": .number(tab.sortKey),
      "url": .string(url),
      "title": LiveValue(tab.title),
      "favicon": LiveValue(faviconString(tab.faviconURL)),
      "overriddenTitle": LiveValue(tab.overriddenTitle),
      "side": .bool(tab.displayInSideView),
      "pinned": .bool(tab.pinned),
      "pinnedUrl": LiveValue(syncedURLString(tab.pinnedURL)),
      "collapsed": .bool(tab.collapseChildren),
      // The main page this side page is attached to (`BrowserTab.attachedToID`). A Mac on an earlier build leaves it as
      // it is and sends the page back without it, which keeps it (fields merge one by one).
      "attachedTo": LiveValue(tab.attachedToID),
      // Snooze is gone: kept under its name for Macs on earlier builds, always empty, so a page this Mac
      // sends is awake there too, and the server's copy loses an old date as its page changes.
      "snooze": .null,
      "folder": LiveValue(tab.folderID),
      "divider": LiveValue(tab.dividerID),
      // Its own profile (`BrowserTab.profileID`), whether per-page profiles are on or not. A Mac on an earlier build leaves
      // it as it is.
      "profile": LiveValue(tab.profileID),
    ]
  }

  /// A page of a synced workspace at an address that can't sync, even shortened (an inline `data:` page, another scheme,
  /// a path too long by itself): its record, if it has one, is left as it was, neither changed nor taken for a page
  /// that went, until the page is at an address that can sync. One that never had a record stays unsynced.
  static func holdsPage(_ tab: BrowserTab, in library: BrowserLibrary) -> Bool {
    guard let ws = tab.workspace, isSynced(ws, in: library), ws.tabs.contains(tab), !tab.liveState.pendingDeletion,
          !tab.isFreshNewPage, !tab.isPlaygroundPractice, !tab.liveState.isDewsOwn else { return false }
    return pageURLString(tab) == nil
  }

  /// A favorite at an address that can't sync, even shortened: held as a page is (`holdsPage`).
  static func holdsFavorite(_ tab: BrowserTab) -> Bool {
    tab.isFavorite && tab.favoriteScope != nil && tab.url != nil && syncedURLString(tab.url) == nil
  }

  /// The records of the pages and favorites `holdsPage` and `holdsFavorite` hold, for a full comparison
  /// (`LiveSyncEngine.diffAll`) to leave alone.
  static func heldPageRecords(_ sources: LiveSyncSources) -> Set<String> {
    let library = sources.library
    let pages = (library.workspaces + library.archivedWorkspaces).flatMap(\.tabs).filter { holdsPage($0, in: library) }
      .map { LiveRecordKey(page, $0.id.uuidString).string }
    let favorites = library.allFavorites.filter(holdsFavorite).map { LiveRecordKey(favorite, $0.id.uuidString).string }
    return Set(pages + favorites)
  }

  private static func pageRecordable(_ tab: BrowserTab) -> Bool {
    !tab.liveState.pendingDeletion && !tab.isFreshNewPage && !tab.isPlaygroundPractice && !tab.liveState.isDewsOwn && pageURLString(tab) != nil
  }

  static func folderRecord(_ f: PageFolder, in library: BrowserLibrary) -> LiveFields? {
    guard let ws = f.workspace, isSynced(ws, in: library), ws.folders.contains(f) else { return nil }
    return [
      "workspace": .string(ws.id.uuidString),
      "name": .string(f.name),
      "icon": LiveValue(f.icon),
      "collapsed": .bool(f.isCollapsed),
      "before": LiveValue(f.anchor.before),
      "after": LiveValue(f.anchor.after),
      "pinned": .bool(f.isPinned),
    ]
  }

  /// A divider is its own record: two Macs changing different dividers of a folder don't overwrite each other.
  static func dividerRecord(_ d: PageDivider, in library: BrowserLibrary) -> LiveFields? {
    guard let f = d.folder, f.dividers.contains(d), folderRecord(f, in: library) != nil else { return nil }
    return [
      "folder": .string(f.id.uuidString),
      "order": .number(d.sortKey),
      "name": .string(d.name),
      "icon": LiveValue(d.icon),
      "collapsed": .bool(d.isCollapsed),
      "before": LiveValue(d.anchor.before),
      "after": LiveValue(d.anchor.after),
    ]
  }

  static func profileRecord(_ p: BrowserProfile) -> LiveFields {
    ["name": .string(p.name), "color": .string(p.color.rawValue), "order": .number(p.isPersonal ? 0 : p.sortKey)]
  }

  static func favoriteRecord(_ tab: BrowserTab) -> LiveFields? {
    guard tab.isFavorite, let scope = tab.favoriteScope, let url = syncedURLString(tab.url) else { return nil }
    let origin = tab.favoriteOrigin
    return [
      "scope": LiveValue(scope.storageKey),
      "order": .number(tab.sortKey),
      "url": .string(url),
      "title": LiveValue(tab.title),
      "overriddenTitle": LiveValue(tab.overriddenTitle),
      "favicon": LiveValue(faviconString(tab.faviconURL)),
      "pinned": .bool(tab.pinned),
      "pinnedUrl": LiveValue(syncedURLString(tab.pinnedURL)),
      "originWorkspace": LiveValue(origin?.workspaceID),
      "originPreviousTab": LiveValue(origin?.previousTabID),
      "originParentTab": LiveValue(origin?.parentTabID),
      "originPreviousSibling": LiveValue(origin?.previousSiblingID),
    ]
  }

  /// A site row's record id: its host without "www.", lowercased; nil for none.
  public nonisolated static func siteID(_ host: String?) -> String? {
    guard let key = SiteRecord.key(for: host), key != SiteRecord.defaultHost, key != defaultSiteID else { return nil }
    return key
  }

  /// A site's settings by name, as they're stored (`SiteRecord`).
  static func siteFields(_ p: PagePreference) -> LiveFields {
    let r = SessionStore.record(for: p) ?? SiteRecord(host: SiteRecord.defaultHost)
    return [
      "camera": LiveValue(r.camera), "microphone": LiveValue(r.microphone), "location": LiveValue(r.location),
      "notifications": LiveValue(r.notifications), "autoPlay": LiveValue(r.autoPlay), "adBlock": LiveValue(r.adBlock),
      "popOuts": LiveValue(r.popOuts), "zoom": LiveValue(r.zoomFactor.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }),
      "userAgent": LiveValue(r.userAgent), "openIn": LiveValue(r.openIn),
    ]
  }

  /// A rule, unless it's for an incognito workspace.
  static func ruleRecord(_ r: LinkRule, in library: BrowserLibrary) -> LiveFields? {
    guard library.workspace(withID: r.workspaceID)?.isPrivate != true else { return nil }
    return ["match": .string(r.match.rawValue), "text": .string(r.text), "workspace": .string(r.workspaceID.uuidString),
            "order": .number(r.sortKey)]
  }

  /// A tweak, unless it's only for an incognito workspace. The recipe whole (`TweakRecipe.value`), so a rename and a new
  /// step from two Macs give one recipe, not a mix; its switch is a field of its own, so turning it off on one Mac and
  /// changing it on another both hold.
  static func tweakRecord(_ t: Tweak, in library: BrowserLibrary) -> LiveFields? {
    if let ws = t.recipe.scope.workspaceID, library.workspace(withID: ws)?.isPrivate == true { return nil }
    return ["recipe": t.recipe.value, "on": .bool(t.isOn), "version": .number(Double(t.version)),
            "versions": .array(t.versions.map(\.value)), "source": t.source.value, "created": .number(t.createdAt.timeIntervalSince1970),
            "updated": .number(t.updatedAt.timeIntervalSince1970), "order": .number(t.sortKey)]
  }

  static func tweaksRecord(_ library: BrowserLibrary) -> LiveFields { ["off": .bool(library.tweaksOff)] }

  /// A drawn symbol: its source as written, never its outline (each Mac makes that, after its own checks).
  static func symbolRecord(_ s: DrawnSymbol) -> LiveFields {
    ["name": .string(s.name), "svg": .string(s.svg), "format": .number(Double(s.format)), "by": .string(s.by),
     "created": .number(s.createdAt.timeIntervalSince1970)]
  }

  /// A row of Shelves: where it is (`parent`, nil for a shelf; `order`, its sort key), what it is, and when it was
  /// added. `source` and `sourceId` (the browser it was imported from, and its id there) go too: a re-import on any Mac
  /// then finds a page another Mac imported and moved, or a shelf it renamed, and adds nothing twice (Chrome and Firefox
  /// keep a bookmark's id across the devices their own sync reaches). `keepsTitle` too: a title the person gave the page
  /// comes back on a visit on every Mac. A page whose address another Mac can't open, or that's too long for a record,
  /// has none (it stays on this Mac).
  static func bookmarkRecord(_ item: ShelfItem) -> LiveFields? {
    var url = LiveValue.null
    if item.kind == .page {
      guard let string = urlString(item.url) else { return nil }
      url = .string(string)
    }
    return [
      "parent": LiveValue(item.parentID),
      "order": .number(item.sortKey),
      "kind": .string(item.kind.rawValue),
      "title": .string(item.title),
      "url": url,
      "icon": LiveValue(item.icon),
      "added": LiveValue(seconds(item.addedAt)),
      "source": LiveValue(item.source),
      "sourceId": LiveValue(item.sourceID),
      "keepsTitle": .bool(item.keepsTitle),
    ]
  }

  /// The library settings `library`'s record holds (`tweaksOff` has a collection of its own, `tweakSettings`; the retired
  /// agents' threads theirs, `agentRetired`).
  nonisolated static let librarySettings = Set(SettingKey.all).subtracting([SettingKey.tweaksOff, SettingKey.retiredAgentThreads])

  static func libraryRecord(_ library: BrowserLibrary) -> LiveFields {
    ["defaultProfile": .string(library.defaultProfileID.uuidString), "linkPreviewMode": .string(library.linkPreviewMode.rawValue)]
  }

  /// Preferences, except this Mac's own (`perMacSwitches`, where downloads go, and the apps pages open without asking:
  /// another Mac has other apps).
  static func preferencesRecord(_ p: Preferences) -> LiveFields {
    var out: LiveFields = [
      "colorScheme": .string(p.colorScheme.rawValue),
      // The Custom theme's colors (JSON), so another Mac picking Custom shows the same ones.
      "customTheme": .string(p.customTheme.json),
      "notifications": .string(p.notificationSetting.rawValue),
      "translationLanguage": .string(p.preferredLanguage),
      "notTranslated": .array(p.languagesWithTranslationDisabled.map(LiveValue.string)),
      "buttons": buttonsValue(p.buttonLayout),
    ]
    // Read `p.newPagePosition` unconditionally so `observeSettings` tracks its first change, while omitting the field
    // until set (or pulled from sync) so an upgrading Mac with a stale snapshot doesn't push its implicit Top.
    let newPagePosition = p.newPagePosition
    if p.newPagePositionIsSet { out["newPagePosition"] = .string(newPagePosition.rawValue) }
    // "Favorite rows" the same way: a Mac that never set it doesn't send its default over the account's choice.
    let favoriteRows = p.favoriteRows
    if p.favoriteRowsIsSet { out["favoriteRows"] = .number(Double(favoriteRows)) }
    // Read `p.workspaceSwitchLanding` unconditionally so `observeSettings` tracks its first change, while omitting it
    // until set (or pulled from sync) so an upgrading Mac with a stale snapshot doesn't push its implicit default.
    let workspaceSwitchLanding = p.workspaceSwitchLanding
    if p.workspaceSwitchLandingIsSet { out["workspaceSwitchLanding"] = .string(workspaceSwitchLanding.rawValue) }
    for key in syncedSwitches { out[key.rawValue] = .bool(p.syncedBool(key)) }
    return out
  }

  /// "Your buttons" as the record has them: `ButtonLayout.storage`, tokens and all.
  static func buttonsValue(_ layout: ButtonLayout) -> LiveValue {
    .object(layout.storage.mapValues { .array($0.map(LiveValue.string)) })
  }

  /// A record's buttons; nil for none or not a layout (left as they are).
  static func buttonLayout(_ value: LiveValue?) -> ButtonLayout? {
    guard case .object(let fields)? = value else { return nil }
    return ButtonLayout(storage: fields.compactMapValues { $0.array?.compactMap(\.string) })
  }

  /// The first time live sync runs in a build that knows "Your buttons": a build before it took the `preferences` row in
  /// and kept it as its copy of the server's, `buttons` and all, without applying `buttons`. Compared now, this Mac's
  /// default layout would look like its own change, newer than the other Mac's, and wipe it. So the copy's layout is
  /// taken first, unless this Mac has buttons of its own or a change of them waiting to go up. Once per account's
  /// settings: after that, a layout reset here while live sync was off is this Mac's change, as for any setting.
  static func takeButtonsAnOlderBuildKept(_ state: LiveSyncState, into p: Preferences) {
    guard !p.liveSyncKnowsButtons else { return }
    p.liveSyncKnowsButtons = true
    let k = LiveRecordKey(settings, preferencesID).string
    guard p.buttonLayout.isStandard, !state.unapplied.contains(k), state.pending[k]?.fields["buttons"] == nil,
          let base = state.base[k], !base.isDeleted, let layout = buttonLayout(base.fields["buttons"]) else { return }
    p.buttonLayout = layout
  }

  /// "Share usage stats" the same way: a build from before the switch kept another Mac's off in its copy of the
  /// `preferences` row without applying it. Compared now, this Mac's never-set switch (it reads on) would look like its
  /// own change and turn the account's sharing back on. So the copy's choice is taken first, while the switch was never
  /// set here and no change of it waits to go up.
  static func takeUsageStatsAnOlderBuildKept(_ state: LiveSyncState, into p: Preferences) {
    let k = LiveRecordKey(settings, preferencesID).string, field = AppPreference.shareUsageStats.rawValue
    guard !p.shareUsageStatsIsSet, !state.unapplied.contains(k), state.pending[k]?.fields[field] == nil,
          let base = state.base[k], !base.isDeleted, let on = base.fields[field]?.bool else { return }
    p.shareUsageStats = on
  }

  /// "Open new pages at" the same way: a build from before the choice kept another Mac's setting in its copy of the
  /// `preferences` row without applying it. Take that choice first while this Mac never set it and has no pending edit.
  static func takeNewPagePositionAnOlderBuildKept(_ state: LiveSyncState, into p: Preferences) {
    let k = LiveRecordKey(settings, preferencesID).string, field = "newPagePosition"
    guard !p.newPagePositionIsSet, !state.unapplied.contains(k), state.pending[k]?.fields[field] == nil,
          let base = state.base[k], !base.isDeleted,
          let position = base.fields[field]?.string.flatMap(NewPagePosition.init(rawValue:)) else { return }
    p.newPagePosition = position
  }

  /// "Favorite rows" the same way: a build from before the choice kept another Mac's rows in its copy of the
  /// `preferences` row without applying it. Take them first while this Mac never set it and has no pending edit, so its
  /// default doesn't go up as a change and take the account's rows back down.
  static func takeFavoriteRowsAnOlderBuildKept(_ state: LiveSyncState, into p: Preferences) {
    let k = LiveRecordKey(settings, preferencesID).string, field = "favoriteRows"
    guard !p.favoriteRowsIsSet, !state.unapplied.contains(k), state.pending[k]?.fields[field] == nil,
          let base = state.base[k], !base.isDeleted, let rows = favoriteRows(base.fields[field]) else { return }
    p.favoriteRows = rows
  }

  /// A record's "Favorite rows": one of the choices, else nil (left as it is).
  static func favoriteRows(_ value: LiveValue?) -> Int? {
    guard let number = value?.number, number == number.rounded(), abs(number) <= 100 else { return nil }
    return BrowserLibrary.favoriteRows(Int(number))
  }

  /// "When switching workspaces" the same way: a build from before the choice kept another Mac's setting in its copy of
  /// the `preferences` row without applying it. Take that choice first while this Mac never set it and has no pending edit.
  static func takeWorkspaceSwitchLandingAnOlderBuildKept(_ state: LiveSyncState, into p: Preferences) {
    let k = LiveRecordKey(settings, preferencesID).string, field = "workspaceSwitchLanding"
    guard !p.workspaceSwitchLandingIsSet, !state.unapplied.contains(k), state.pending[k]?.fields[field] == nil,
          let base = state.base[k], !base.isDeleted,
          let landing = base.fields[field]?.string.flatMap(WorkspaceSwitchLanding.init(rawValue:)) else { return }
    p.workspaceSwitchLanding = landing
  }

  /// Switches that depend on the Mac (its display, memory, video hardware, its Keychain, its Mission Control setting):
  /// never synced.
  nonisolated static let perMacSwitches: Set<AppPreference> = [.enableAutomaticPageSuspension,
                                                                .enableAutoHideTopbar, .addressBarInSidebar, .stoplightIsland,
                                                                .preferHardwareVideoOnYouTube,
                                                                .preloadTopSites, .askBeforeKeepingLoaded,
                                                                .enableAnimations, .playProtectedVideoWithWebKit,
                                                                .developerMode, .missionControlOverlay, .continueAgentsAfterRestarts,
                                                                .agentsFullAccess]
  /// Switches another Mac can only turn off here: "Let agents control Dew" is turned on on each Mac by the person, in Dew
  /// (`Preferences.installAgentSwitchSeals`), never by a record, which the sync ledger in the data folder could replay
  /// forged. Its "on" still goes to the account.
  nonisolated static let offOnlySwitches: Set<AppPreference> = [.allowCommandLineControl]

  /// Whether a synced `value` for `key` is applied on this Mac (`offOnlySwitches`).
  nonisolated static func appliesFromSync(_ key: AppPreference, _ value: Bool) -> Bool { !value || !offOnlySwitches.contains(key) }

  /// The switches that go with the account (`AppPreference` raw values are their fields).
  nonisolated static let syncedSwitches: [AppPreference] = AppPreference.allCases.filter { !perMacSwitches.contains($0) }

  /// A field per tip (when it was seen, seconds), `resetAll` (the last "Reset tips") and `active` (the account's last
  /// active day). This Mac's own part (`Tips.Stored.arrived`, `resetAway`) never goes.
  static func tipsRecord(_ t: Tips) -> LiveFields {
    var out: LiveFields = ["resetAll": t.stored.resetAll.map(LiveValue.number) ?? .null, "active": t.stored.active.map(LiveValue.number) ?? .null]
    for tip in Tip.allCases { out[tip.rawValue] = t.stored.seen[tip.rawValue].map(LiveValue.number) ?? .null }
    return out
  }

  static func dewAgentRecord(_ a: DewAgentSettings) -> LiveFields {
    var out: LiveFields = ["model": .string(a.modelID), AIControls.enabledKey: .bool(a.ai.enabled),
                           "tidyInstructions": .string(a.tidyInstructions),
                           "efforts": .object(a.efforts.mapValues(LiveValue.string))]
    // Settings › AI, each feature under its key ("magicRename" and "magicPreviews" as before).
    for feature in AIFeature.synced { out[feature.key] = .bool(a.ai.isSwitchedOn(feature)) }
    return out
  }

  // MARK: Values

  /// A page's address as a record has it (a New Page's is `dew://newpage`); nil for one another Mac can't open.
  static func urlString(_ tab: BrowserTab) -> String? {
    guard let url = tab.url else { return BrowserTab.newPageURLPrefix }
    return urlString(url)
  }

  /// An address another Mac can open, short enough for a record (the server takes 16 KB a record; a long inline
  /// `data:` page isn't synced).
  static func urlString(_ url: URL?) -> String? {
    guard let string = url?.absoluteString, !string.isEmpty, string.count <= maxURLLength,
          string.trimmingCharacters(in: .whitespacesAndNewlines) == string,
          let parsed = URL(string: string), parsed.scheme?.isEmpty == false else { return nil }
    return string
  }

  nonisolated static let maxURLLength = 4096

  /// A page's address for its record: `urlString`, or one too long for a record (a sign-in page carrying its whole
  /// request in `next=`) without its query and fragment, so the page still syncs, to its site and path. With no record,
  /// the page would go up as one that went, and that close would come back and close it here.
  static func pageURLString(_ tab: BrowserTab) -> String? {
    urlString(tab) ?? syncedURLString(tab.url)
  }

  /// What a record says for `url` (a page's or favorite's, a pinned address): `urlString`, or a web address too long for
  /// a record without its query and fragment; nil when even that can't sync. The applier takes an incoming address equal
  /// to what this Mac sends for its own as the one it has (`LiveSyncApplier.setAmbient`).
  static func syncedURLString(_ url: URL?) -> String? {
    if let string = urlString(url) { return string }
    guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
          var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    parts.query = nil
    parts.fragment = nil
    return urlString(parts.url)
  }

  /// An icon's address, never inline data (`data:`): the other Mac fetches the icon itself.
  static func faviconString(_ url: URL?) -> String? {
    guard url?.scheme?.lowercased() != "data" else { return nil }
    return urlString(url)
  }

  static func isRemoteImageURL(_ url: URL?) -> Bool {
    guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host() != nil else { return false }
    return urlString(url) != nil
  }

  nonisolated static func seconds(_ date: Date?) -> Double? {
    guard let t = date?.timeIntervalSince1970, t.isFinite else { return nil }
    return t
  }
}
