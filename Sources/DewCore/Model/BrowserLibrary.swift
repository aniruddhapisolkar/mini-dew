import Foundation
import Observation

/// The root of the object graph: ordered workspaces, archived
/// workspaces, the current workspace and site preferences. Local-first: there is exactly one library
/// per profile directory.
@MainActor
@Observable
public final class BrowserLibrary {
  /// Ordered; invariant: regular workspaces come before special ones.
  /// A workspace added or removed changes which tweaks are active (one for a workspace is while it's here).
  public private(set) var workspaces: [Workspace] = [] {
    didSet { if oldValue.count != workspaces.count || !zip(oldValue, workspaces).allSatisfy({ $0 === $1 }) { tweaksChanged() } }
  }
  public private(set) var archivedWorkspaces: [Workspace] = []
  /// The workspace of the active browser window (more windows: `otherWindowsWorkspaces` are the others').
  public var currentWorkspace: Workspace? {
    didSet {
      guard oldValue !== currentWorkspace else { return }
      workspaceSwitchCount &+= 1
      changeLog.touchCurrentWorkspace()
      windowStateDidChange?()
    }
  }
  /// Counts the changes of `currentWorkspace` (UI state that lasts until the next workspace switch).
  public private(set) var workspaceSwitchCount = 0
  public private(set) var pagePreferences: [PagePreference] = []
  public var defaultPagePreference: PagePreference = .makeBaseDefault() {
    didSet {
      guard oldValue !== defaultPagePreference else { return }
      if oldValue.library === self { oldValue.library = nil }
      defaultPagePreference.library = self
      changeLog.touch(defaultPagePreference)
    }
  }

  /// The profiles (`BrowserProfile`): Personal first, then the others in the order they were made. Workspaces refer to
  /// them by id (`Workspace.profileID`), in `sortKey` order.
  public private(set) var profiles: [BrowserProfile] = [.personal()] {
    // A profile added (another Mac's, before or after a page that names it) or gone: pages on their own profile may load
    // in another one now.
    didSet { if oldValue.map(\.id) != profiles.map(\.id) { pageProfilesChanged(nil) } }
  }
  /// Profiles deleted here or on another Mac: none comes back (a cloud session never adds one, a workspace on one moves to
  /// the default profile), and a cloud session carries them so the other Macs delete them too.
  public private(set) var deletedProfileIDs: Set<UUID> = []
  /// Settings › Advanced › Experimental "Per-page profiles" (`Preferences.perPageProfiles`), set by the app: while it's
  /// off, every page loads in its workspace's profile, whatever its own (`BrowserTab.profileID`, kept for when it's on).
  public var perPageProfiles = false {
    didSet { if oldValue != perPageProfiles { pageProfilesChanged(nil) } }
  }
  /// Pages that may load in another profile now (`BrowserTab.profileID` changed, the switch, the profiles list): the app
  /// moves each loaded one whose browser is in another cookie jar (`TabRuntime.pageProfilesDidChange`).
  @ObservationIgnored public var onPageProfilesChange: (([BrowserTab]) -> Void)?
  /// The profile new workspaces get (Preferences › Profiles' default): Personal unless the user picked another.
  public var defaultProfileID: UUID = BrowserProfile.personalID {
    didSet { if oldValue != defaultProfileID { changeLog.touchSetting(SettingKey.defaultProfileId) } }
  }

  /// The "always open in" rules (`LinkRule`), in the order they were made (`sortKey`).
  public private(set) var linkRules: [LinkRule] = []
  /// Whether links from other apps preview in the mini-window first. The default row's `popOutSetting` follows it (off
  /// for `.never`), so the saved and synced site settings agree with it.
  public var linkPreviewMode: LinkPreviewMode = .always {
    didSet {
      guard oldValue != linkPreviewMode else { return }
      defaultPagePreference.popOutSetting = linkPreviewMode == .never ? .off : .on
      changeLog.touchSetting(SettingKey.linkPreviewMode)
    }
  }

  /// Tweaks (`Tweak`), in Settings › Tweaks' order (`sortKey`). Changed through `BrowserLibrary+Tweaks.swift`.
  public internal(set) var tweaks: [Tweak] = [] { didSet { tweaksChanged() } }
  /// Symbols drawn for the person (`DrawnSymbol`), oldest first. Changed through `BrowserLibrary+DrawnSymbols.swift`; what
  /// draws them reads `DrawnSymbolCatalog`, which follows this list.
  public internal(set) var drawnSymbols: [DrawnSymbol] = [] { didSet { if feedsDrawnSymbolCatalog { DrawnSymbolCatalog.take(drawnSymbols) } } }
  /// Whether what draws icons reads this library's drawn symbols (`DrawnSymbolCatalog`, one for the app): the app's own
  /// library (`AppServices`), never a copy loaded for a check, a test or an import, which would replace them.
  @ObservationIgnored public var feedsDrawnSymbolCatalog = false {
    didSet { if feedsDrawnSymbolCatalog, !oldValue { DrawnSymbolCatalog.take(drawnSymbols) } }
  }
  /// Whether a drawn symbol is in use (a command's icon names it): such a one is never trimmed (`trimDrawnSymbols`). Set
  /// by what keeps the icons.
  @ObservationIgnored public var drawnSymbolInUse: (@MainActor (UUID) -> Bool)?
  /// Agents' threads (`AgentThread`, the Agents workspace), oldest first. Changed through
  /// `BrowserLibrary+AgentThreads.swift`. Any change drops the lookup index (`agentThreadKeys`).
  public internal(set) var agentThreads: [AgentThread] = [] { didSet { agentThreadKeys = nil } }
  /// Where each thread is in `agentThreads` by id, chat tab and folder, made on the first lookup after a change
  /// (`agentThread(_:)`, `agentThread(tab:)`, `agentThread(folder:)`).
  @ObservationIgnored var agentThreadKeys: AgentThreadKeys?
  /// What happened in outside agents' threads (`AgentThreadEvent`), by thread, oldest first (`seq`). Changed through
  /// `BrowserLibrary+AgentThreadEvents.swift`.
  public internal(set) var agentThreadEvents: [UUID: [AgentThreadEvent]] = [:]
  /// Agents' threads deleted, or whose source turned private, since they may have gone up: by id, with when.
  /// Never shown again here, from any Mac's late writes; synced (`agentretired`), kept across "Reset account" and the
  /// server's tombstone expiry. Changed through `retireAgentThread`.
  public internal(set) var retiredAgentThreads: [UUID: Date] = [:]
  /// Of those, the ones taken back because their source turned private (on any Mac): the Mac that runs one keeps it,
  /// private, rather than deleting it. Saved and synced with them (`agentretired`'s `private`).
  public internal(set) var privatelyRetiredAgentThreads: Set<UUID> = []
  /// Agents' pages whose folder (so whose thread, and whose sign-ins) changed this turn (`agentPageRefiled`).
  @ObservationIgnored var refiledAgentPages: [BrowserTab] = []
  /// Given those pages once the turn is over (`settleRefiledAgentPages`): the actions open each loaded one again in its
  /// new profile when its browser is in another cookie jar (`ActionEffects.reopenInWorkspaceProfile`).
  @ObservationIgnored public var onAgentPagesRefiled: (@MainActor ([BrowserTab]) -> Void)?
  /// Threads archived or deleted here (`removeAgentThread`, `archivedAt` set): every panel showing one goes back to its
  /// list and no workspace resumes it: by hand,
  /// by the 7-day sweep or deleted (`BrowserActions.archiveAgentThreads`, `deleteAgentThread`).
  @ObservationIgnored public var onAgentThreadsLeft: (@MainActor ([UUID]) -> Void)?
  /// Something lives in a thread's chat in memory that its saved thread doesn't show yet: words, a run, or a setup in it
  /// (a first send still waiting isn't). The hub's New chat keeps its row while it is
  /// (`AgentHub.isNewChat`). Nil without Dew Agent.
  @ObservationIgnored public var agentThreadIsLive: (@MainActor (UUID) -> Bool)?
  /// Others told about the same threads leaving, by owner (`DewCommands`: an outside agent's session ends with its thread).
  @ObservationIgnored public var agentThreadsLeftObservers: [String: @MainActor ([UUID]) -> Void] = [:]
  /// Told about threads brought back from Archived (Undo, Unarchive), by owner.
  @ObservationIgnored public var agentThreadsBackObservers: [String: @MainActor ([UUID]) -> Void] = [:]
  /// A workspace archived or deleted (by the person, Set Up, or another Mac's records: `WorkspaceArchivalUseCase.archive`
  /// and `remove`, `LiveSyncApplier`): its quick-access panel's last chat is forgotten, while the hub's threads and
  /// their profile stay. Not for moves and reorders, which also take a workspace out of the list for a moment.
  @ObservationIgnored public var onWorkspaceLeft: (@MainActor (UUID) -> Void)?
  /// Shelves (`ShelfItem`): every bookmark and folder, by id. Changed through
  /// `BrowserLibrary+Shelves.swift`.
  public internal(set) var shelfItems: [String: ShelfItem] = [:]
  /// `shelfItems` by folder, in order (`BrowserLibrary+Shelves.swift`): built when first asked for, then kept up to date
  /// item by item (`storeShelfItem`).
  @ObservationIgnored var shelfIndexCache: [String: [ShelfItem]]?
  /// Shelves' page ids by address (`ShelfItem.addressKey`), built when first asked for and then kept up to date like
  /// `shelfIndexCache`, so placing a page doesn't read all 20k.
  @ObservationIgnored var shelfAddressCache: [String: [String]]?
  /// Bumped by every change to Shelves: what's derived from them (Lazy Search's ★ index) is rebuilt only when it moved.
  @ObservationIgnored public internal(set) var shelvesVersion = 0
  /// Called after Shelves change (an edit, an import, a restore), at most once a run loop turn: the app rebuilds Lazy
  /// Search's ★ index off the main thread then (`LazySearchSnapshot.prewarmShelves`).
  @ObservationIgnored public var onShelvesChange: (() -> Void)?
  @ObservationIgnored var shelvesChangePending = false
  /// "Turn off all tweaks": none runs, whatever its own switch. Kept with the library's settings, so it reaches every Mac
  /// (a tweak that breaks a page there breaks it on the others too).
  public var tweaksOff = false {
    didSet { if oldValue != tweaksOff { changeLog.touchSetting(SettingKey.tweaksOff); tweaksChanged() } }
  }
  /// ⌥ was held while Dew opened: no tweak runs until the person turns them back on. This launch only, never saved.
  public var tweaksHeldThisLaunch = false { didSet { if oldValue != tweaksHeldThisLaunch { tweaksChanged() } } }
  /// Whether each tweak's recipe passes `TweakCheck`, as last checked (`BrowserLibrary.passesCheck`): a recipe that came
  /// by sync, from the database or from a newer Dew wasn't checked here when kept.
  @ObservationIgnored var tweakChecks: [UUID: (recipe: TweakRecipe, ok: Bool)] = [:]
  /// Page tweaks that stopped finding what they act on in a page here (this Mac's, never saved), shown once in the site
  /// menu: `PageTweakRuntime` sets and clears it.
  public var tweakTrouble: [UUID: TweakTrouble] = [:]
  /// Page tweaks paused on this Mac after a page crashed with them on (`PageTweakRuntime`): they don't run here until
  /// turned back on; their synced switch is untouched, so other Macs keep them. This launch only, never saved.
  public var tweaksPausedHere: Set<UUID> = [] { didSet { if oldValue != tweaksPausedHere { tweaksChanged() } } }
  /// Called, at once, after the tweaks, a switch, "Turn off all tweaks", the ⌥ start or a pause changed: what follows
  /// which tweaks run outside the views (`UserCommands.follow`, the shortcut store) without depending on observation.
  @ObservationIgnored public var tweaksDidChange: [@MainActor () -> Void] = []
  /// Bumped with every `tweaksDidChange` call: what is worked out from which tweaks run (the person's commands' ids,
  /// `CommandEnvironment.followUserCommands`, read on every key) is kept until it moves.
  @ObservationIgnored public private(set) var tweaksRevision = 0
  private func tweaksChanged() {
    tweaksRevision &+= 1
    for call in tweaksDidChange { call() }
  }
  /// Called with a tweak's id as it's deleted, here or by sync (`removeTweak`): its command's buttons go with it
  /// ("Your buttons", `ButtonLayout.removeCommand`).
  @ObservationIgnored public var tweakRemoved: [@MainActor (UUID) -> Void] = []

  /// Favorites: pages pinned above a workspace's pages, one set per `FavoriteScope` (Personal's, the shared set, and each
  /// other profile's). Ordered; each favorite belongs to no workspace (`BrowserTab.favoriteLibrary`). What the person
  /// adds stops at `favoriteLimit`; what a set keeps (restored, synced) stops at `favoriteCeiling`.
  public private(set) var favoriteSets: [FavoriteScope: [BrowserTab]] = [:]
  /// The favorites' grid is rows of this many (`FavoriteGrid`).
  public nonisolated static let favoritesPerRow = 3
  /// "Favorite rows": the choices Dew Agent offers, and the default (two rows of three, as before the choice).
  public nonisolated static let favoriteRowChoices = 2...10
  public nonisolated static let defaultFavoriteRows = 2
  /// The favorites a set takes with the default rows: also what the first-launch intro shows, which stays as it is.
  public nonisolated static let defaultFavoriteLimit = defaultFavoriteRows * favoritesPerRow
  /// The most favorites a set keeps whatever "Favorite rows" says here: the most rows Dew Agent offers. Restored and
  /// synced sets stop here, never at `favoriteLimit`, so fewer rows here or on another Mac never drop a favorite.
  public nonisolated static let favoriteCeiling = favoriteRowChoices.upperBound * favoritesPerRow
  /// The rows `value` stands for, nil when it isn't one of `favoriteRowChoices`.
  public nonisolated static func favoriteRows(_ value: Int) -> Int? { favoriteRowChoices.contains(value) ? value : nil }
  /// "Favorite rows" (`Preferences.favoriteRows`), read through `BrowserActions`; the default without one (tests, previews).
  @ObservationIgnored public var favoriteRowsSetting: @MainActor () -> Int = { BrowserLibrary.defaultFavoriteRows }
  /// How many favorites the person can have in a set: adding one (a drop, Add to favorites, the picker, setup, an import)
  /// stops here. A set can hold more (up to `favoriteCeiling`) after the rows went down, or from another Mac: those stay.
  public var favoriteLimit: Int { Self.favoriteLimit(rows: favoriteRowsSetting()) }
  /// The favorites `rows` rows hold, never past `favoriteCeiling`.
  public nonisolated static func favoriteLimit(rows: Int) -> Int { min(favoriteCeiling, max(1, rows) * favoritesPerRow) }
  /// The places left to add to `scope`'s set (none when it's at or past `favoriteLimit`).
  public func favoritePlacesLeft(in scope: FavoriteScope) -> Int { max(0, favoriteLimit - favorites(in: scope).count) }
  /// The favorite shown in the main pane instead of the current workspace's main page (not persisted; a workspace
  /// switch or going to a page ends it). The active browser window's.
  public var activeFavorite: BrowserTab? {
    didSet { if oldValue !== activeFavorite { windowStateDidChange?() } }
  }

  /// More browser windows: the workspaces the windows other than the active one show. A workspace
  /// shows in one window only: switching to one of these brings its window forward instead (`windowStateDidChange`),
  /// and the active window keeps what it shows. Set by the app; empty with one window.
  public var otherWindowsWorkspaces: [Workspace] = []

  /// `currentWorkspace` or `activeFavorite` changed: the app keeps the active window's own copy of them, or brings forward
  /// the window that shows the new current workspace.
  @ObservationIgnored public var windowStateDidChange: (@MainActor () -> Void)?

  /// Live sync: the workspaces another Mac turned incognito, kept here as they were and not synced, by id. Read from live
  /// sync's saved state (`LiveSyncState.detached`, which live sync sets this to read); none without live sync.
  @ObservationIgnored public var liveSyncDetachedWorkspaces: @MainActor () -> Set<String> = { [] }

  @ObservationIgnored public let changeLog: ModelChangeLog

  public init(changeLog: ModelChangeLog = ModelChangeLog()) {
    self.changeLog = changeLog
    defaultPagePreference.library = self
  }

  // MARK: Workspace list access

  public var workspacesArray: [Workspace] { workspaces }
  public var archivedWorkspacesArray: [Workspace] { archivedWorkspaces }
  public var pagePreferencesArray: [PagePreference] { pagePreferences }

  public func insertIntoWorkspaces(_ workspace: Workspace, at index: Int) {
    let wasAttached = contains(workspace)
    if let existing = workspaces.firstIndex(of: workspace) { workspaces.remove(at: existing) }
    archivedWorkspaces.removeAll { $0 === workspace }
    let i = min(max(0, index), workspaces.count)
    workspaces.insert(workspace, at: i)
    if !wasAttached { attach(workspace) }
    let lower = i > 0 ? workspaces[i - 1].sortKey : nil
    let upper = i + 1 < workspaces.count ? workspaces[i + 1].sortKey : nil
    if let key = SortKey.between(lower, upper) {
      workspace.sortKey = key
    } else {
      for (ws, key) in zip(workspaces, SortKey.spaced(count: workspaces.count)) { ws.sortKey = key; changeLog.touch(ws) }
    }
    changeLog.touch(workspace)
  }

  public func addToWorkspaces(_ workspace: Workspace) { insertIntoWorkspaces(workspace, at: workspaces.count) }

  public func removeFromWorkspaces(_ workspace: Workspace) {
    guard let i = workspaces.firstIndex(of: workspace) else { return }
    workspaces.remove(at: i)
    changeLog.touch(workspace)
    if !archivedWorkspaces.contains(workspace) { detach(workspace) }
  }

  public func addToArchivedWorkspaces(_ workspace: Workspace) {
    guard !archivedWorkspaces.contains(workspace) else { return }
    let wasAttached = contains(workspace)
    archivedWorkspaces.append(workspace)
    if !wasAttached { attach(workspace) }
    changeLog.touch(workspace)
  }

  public func removeFromArchivedWorkspaces(_ workspace: Workspace) {
    guard let i = archivedWorkspaces.firstIndex(of: workspace) else { return }
    archivedWorkspaces.remove(at: i)
    changeLog.touch(workspace)
    if !workspaces.contains(workspace) { detach(workspace) }
  }

  /// The id an incognito External links workspace got when External links went into Junk drawer
  /// (`SessionStore.mergeLegacyExternalLinks`, saved): a window saved on External links reopens on it, else on Junk drawer.
  public var legacyExternalLinksPrivateID: UUID?

  /// The workspace a window saved on `id` reopens on: External links' old id is the incognito workspace it became, or
  /// Junk drawer, where its pages went.
  public func savedWindowWorkspaceID(_ id: UUID) -> UUID {
    id == Workspace.externalLinksID ? legacyExternalLinksPrivateID ?? Workspace.quickWorkspaceId : id
  }
  /// Threads that were working or waiting on the person when Dew last quit, as saved (their transcripts say whether Dew
  /// saved them on its way out): told to usage stats once the app has started, then emptied.
  public var interruptedAtLoad: [AgentThread] = []
  /// Threads whose cut run the launch couldn't recover (`unsettleInterruptedAgentThreads`): they keep its run id for the
  /// next launch, and a new run in one takes a fresh id.
  public var unrecoveredAgentThreads: Set<UUID> = []

  /// Quick, made when it's missing (first launch, an import, another Mac's record) and put back as Dew has it when it isn't
  /// (its name, icon, profile and place are Dew's, the same on every Mac). Recorded.
  @discardableResult
  public func ensureQuick() -> Workspace {
    let ws = workspaces.first(where: \.isQuick) ?? archivedWorkspaces.first(where: \.isQuick) ?? Workspace(id: Workspace.quickWorkspaceId)
    if ws.title != Workspace.quickTitle { ws.title = Workspace.quickTitle }
    if ws.icon != Workspace.quickIcon { ws.icon = Workspace.quickIcon }
    if ws.iconURL != nil { ws.iconURL = nil }
    if ws.isPrivate { ws.isPrivate = false }
    if ws.profileID != nil { ws.profileID = nil }
    if ws.closesWhenEmpty { ws.closesWhenEmpty = false }
    if ws.archivedTimestamp != nil { ws.archivedTimestamp = nil }
    removeFromArchivedWorkspaces(ws)
    if !workspaces.contains(ws) { addToWorkspaces(ws) }
    syncWorkspaceOrder()
    return ws
  }

  /// The Agents workspace (the hub), made when it's missing (first launch, an import) and put back as Dew has it when it
  /// isn't, as Quick is (Dew's own, always there, never hidden, its name and icon Dew's).
  /// Recorded.
  ///
  /// `renamingFormerTitles`: Dew Agent's chats and folders still under its earlier name take the name now
  /// (`renameFormerOwnAgentTitles`), which reads every Dew Agent thread. Only what an earlier build saved has that name
  /// (the hub isn't synced, and a synced thread's chat takes its title as this build writes it), so a launch
  /// (`AppServices.start`) and each sync's apply (`finishLiveSync`) ask for it; opening a chat or a page in the hub
  /// doesn't, so that costs nothing that grows with its chats.
  @discardableResult
  public func ensureAgents(renamingFormerTitles: Bool = false) -> Workspace {
    let ws = workspaces.first(where: \.isAgents) ?? archivedWorkspaces.first(where: \.isAgents) ?? Workspace(id: Workspace.agentsWorkspaceId)
    if ws.title != Workspace.agentsTitle { ws.title = Workspace.agentsTitle }
    if ws.icon != Workspace.agentsIcon { ws.icon = Workspace.agentsIcon }
    if ws.iconURL != nil { ws.iconURL = nil }
    if ws.isPrivate { ws.isPrivate = false }
    // Personal: its folders' pages take the sign-ins of the workspace each thread was started from.
    if ws.profileID != nil { ws.profileID = nil }
    if ws.closesWhenEmpty { ws.closesWhenEmpty = false }
    if ws.archivedTimestamp != nil { ws.archivedTimestamp = nil }
    removeFromArchivedWorkspaces(ws)
    if !workspaces.contains(ws) { addToWorkspaces(ws) }
    if renamingFormerTitles { renameFormerOwnAgentTitles(in: ws) }
    syncWorkspaceOrder()
    return ws
  }

  /// Dew Agent's threads named under its earlier name (`AgentThread.isEarlierOwnAgentName`): their chat's title and their
  /// folder's name still say "<earlier name> · <words>" (or the earlier name alone for a chat not asked anything yet), the
  /// words maybe older than the thread's (a rename synced from a Mac on an earlier build); each takes the name now in
  /// front of the same words. A name the person typed without the earlier prefix stays.
  private func renameFormerOwnAgentTitles(in hub: Workspace) {
    let new = AgentThread.ownAgentName
    func renamed(_ name: String) -> String? {
      if AgentThread.isEarlierOwnAgentName(name) { return new }
      guard let dot = name.range(of: " · "), AgentThread.isEarlierOwnAgentName(String(name[..<dot.lowerBound])) else { return nil }
      return new + name[dot.lowerBound...]
    }
    for thread in agentThreads where thread.kind == .dewAgent {
      if let tab = thread.tabID.flatMap(tab(withID:)), let title = tab.title, let name = renamed(title) { tab.title = name }
      if let folder = thread.folderID.flatMap(hub.folder(withID:)), let name = renamed(folder.name) { folder.name = name }
    }
  }

  /// Sends these workspaces' records again as this Mac has them, with the next changes (live sync, after another Mac's
  /// were applied: `LiveSyncApplySummary.republish`).
  public func republish(_ ids: Set<UUID>) {
    for id in ids { if let ws = workspace(withID: id) { changeLog.touch(ws) } }
  }

  /// Live sync: the open workspaces in sort-key order (ties: id), Dew's own last in their fixed order: Junk drawer, then
  /// Agents (`Workspace.specialRank`). Recorded.
  func syncWorkspaceOrder() {
    let sorted = workspaces.sorted {
      ($0.specialRank, $0.isSpecial ? 0 : $0.sortKey, $0.id.uuidString) < ($1.specialRank, $1.isSpecial ? 0 : $1.sortKey, $1.id.uuidString)
    }
    guard sorted != workspaces else { return }
    workspaces = sorted
    for ws in sorted { changeLog.touch(ws) }
  }

  /// Another Mac's place for a profile (live sync): it takes `sortKey`, and its place by it (Personal stays first).
  func setProfileOrder(_ id: UUID, sortKey: Double) {
    guard id != BrowserProfile.personalID, let i = profiles.firstIndex(where: { $0.id == id }), profiles[i].sortKey != sortKey else { return }
    profiles[i].sortKey = sortKey
    let others = profiles.filter { !$0.isPersonal }.sorted { ($0.sortKey, $0.id.uuidString) < ($1.sortKey, $1.id.uuidString) }
    profiles = profiles.filter(\.isPersonal) + others
    changeLog.touchProfile(id)
  }

  /// Another Mac's place for a rule (live sync).
  func setLinkRuleOrder(_ id: UUID, sortKey: Double) {
    guard let i = linkRules.firstIndex(where: { $0.id == id }), linkRules[i].sortKey != sortKey else { return }
    linkRules[i].sortKey = sortKey
    linkRules.sort { ($0.sortKey, $0.id.uuidString) < ($1.sortKey, $1.id.uuidString) }
    changeLog.touchLinkRule(id)
  }

  /// Another Mac's place for a favorite in its set (live sync).
  func setFavoriteOrder(_ tab: BrowserTab, sortKey: Double) {
    guard let scope = tab.favoriteScope, var set = favoriteSets[scope], tab.sortKey != sortKey else { return }
    tab.sortKey = sortKey
    set.sort { ($0.sortKey, $0.id.uuidString) < ($1.sortKey, $1.id.uuidString) }
    favoriteSets[scope] = set
    changeLog.touchFavorite(tab)
  }

  // MARK: Favorites

  public func favorites(in scope: FavoriteScope) -> [BrowserTab] { favoriteSets[scope] ?? [] }

  /// The favorites `workspace` shows (the shared set's for a private one).
  public func favorites(for workspace: Workspace?) -> [BrowserTab] {
    workspace.map { favorites(in: $0.favoriteScope) } ?? []
  }

  /// Every favorite of every set.
  public var allFavorites: [BrowserTab] { favoriteSets.values.flatMap { $0 } }

  /// Inserts `tab` (out of any workspace) into `scope`'s set at `index` (clamped). No-op at `favoriteCeiling` or when
  /// already a favorite. The person's adds check `favoritePlacesLeft` first; sync and moves between sets only the ceiling.
  public func insertFavorite(_ tab: BrowserTab, in scope: FavoriteScope, at index: Int? = nil) {
    var set = favorites(in: scope)
    guard set.count < Self.favoriteCeiling, !tab.isFavorite, tab.workspace == nil else { return }
    let i = min(max(0, index ?? set.count), set.count)
    set.insert(tab, at: i)
    favoriteSets[scope] = set
    tab.favoriteScope = scope
    tab.favoriteLibrary = self
    // Its home address, where it goes back to (`BrowserTab.canGoBackToPinnedURL`): the page it was made a favorite at,
    // unless it has one already (a pinned page's own, another Mac's).
    if tab.pinnedURL == nil, let url = tab.url, !tab.isNewPage { tab.pinnedURL = url }
    placeFavorite(at: i, in: scope)
    changeLog.touchFavorite(tab)
  }

  /// Moves a favorite to `index` (clamped) of its own set; the others shift along.
  public func moveFavorite(_ tab: BrowserTab, to index: Int) {
    guard let scope = tab.favoriteScope, var set = favoriteSets[scope], let from = set.firstIndex(of: tab) else { return }
    let to = min(max(0, index), set.count - 1)
    guard to != from else { return }
    set.remove(at: from)
    set.insert(tab, at: to)
    favoriteSets[scope] = set
    placeFavorite(at: to, in: scope)
    changeLog.touchFavorite(tab)
  }

  public func removeFavorite(_ tab: BrowserTab) {
    guard let scope = tab.favoriteScope, var set = favoriteSets[scope], let i = set.firstIndex(of: tab) else { return }
    changeLog.touchFavorite(tab)
    set.remove(at: i)
    favoriteSets[scope] = set.isEmpty ? nil : set
    tab.favoriteLibrary = nil
    tab.favoriteScope = nil
    if activeFavorite === tab { activeFavorite = nil }
  }

  /// The favorite at `index` of `scope`'s set gets a place between its neighbors (all of them new places when there's no
  /// room left between them).
  private func placeFavorite(at index: Int, in scope: FavoriteScope) {
    let set = favorites(in: scope)
    let lower = index > 0 ? set[index - 1].sortKey : nil
    let upper = index + 1 < set.count ? set[index + 1].sortKey : nil
    if let key = SortKey.between(lower, upper) {
      set[index].sortKey = key
    } else {
      for (tab, key) in zip(set, SortKey.spaced(count: set.count)) {
        tab.sortKey = key
        changeLog.touchFavorite(tab)
      }
    }
  }

  /// Restores the favorites without recording changes (session restore): up to `favoriteCeiling` a set, never cut to
  /// `favoriteLimit`, so a set kept with more rows (here before they went down, or from another Mac) comes back whole.
  public func restoreFavorites(_ sets: [FavoriteScope: [BrowserTab]]) {
    for tab in allFavorites { tab.favoriteLibrary = nil; tab.favoriteScope = nil }
    favoriteSets = [:]
    for (scope, tabs) in sets where !tabs.isEmpty {
      let kept = Array(tabs.prefix(Self.favoriteCeiling))
      favoriteSets[scope] = kept
      for tab in kept { tab.favoriteScope = scope; tab.favoriteLibrary = self }
    }
    if let active = activeFavorite, !active.isFavorite { activeFavorite = nil }
  }

  // MARK: Profiles

  public var personalProfile: BrowserProfile { profiles.first(where: \.isPersonal) ?? .personal() }

  /// The profile with this id (nil: Personal).
  public func profile(withID id: UUID?) -> BrowserProfile? {
    let id = id ?? BrowserProfile.personalID
    return profiles.first { $0.id == id }
  }

  /// The profile a workspace is on (Personal for one whose profile isn't known yet).
  public func profile(of workspace: Workspace) -> BrowserProfile {
    profile(withID: workspace.profileID) ?? personalProfile
  }

  /// A page's own profile, where it loads instead of its workspace's (`BrowserTab.profileID`): while per-page profiles
  /// are on, in a workspace that can have one (`takesPageProfiles`), and only a profile the list has (one another Mac
  /// named before its profile came, or a deleted one, isn't); nil otherwise.
  public func ownProfileID(of tab: BrowserTab) -> UUID? {
    guard perPageProfiles, let id = tab.profileID, !tab.isFavorite, let ws = tab.workspace, Self.takesPageProfiles(ws),
          !deletedProfileIDs.contains(id), profiles.contains(where: { $0.id == id }) else { return nil }
    return id
  }

  /// A page here can have a profile of its own: not in an incognito workspace (each private page has its own
  /// off-the-record context), the Agent hub (threads keep the sign-ins they started with) or the tour's Playground.
  public static func takesPageProfiles(_ ws: Workspace) -> Bool { !ws.isPrivate && !ws.isAgents && !ws.isPlayground }

  /// The profile a page loads in: its own (`ownProfileID(of:)`), else its workspace's.
  public func profileID(of tab: BrowserTab) -> UUID {
    ownProfileID(of: tab) ?? tab.workspace?.profileID ?? BrowserProfile.personalID
  }

  /// A page on a profile other than its workspace's (`shownOwnProfile(of:)`).
  public func pageProfileDiffers(_ tab: BrowserTab) -> Bool {
    guard let own = ownProfileID(of: tab) else { return false }
    return own != (tab.workspace?.profileID ?? BrowserProfile.personalID)
  }

  /// The profile a page shows as its own (the top bar's tag, its hover card's "In <profile>", its row's VoiceOver name):
  /// the switch on and a profile other than its workspace's; nil otherwise. The switch and the page's choice are read
  /// first, so with the switch off (or a page that follows its workspace) nothing else is.
  public func shownOwnProfile(of tab: BrowserTab) -> BrowserProfile? {
    guard perPageProfiles, tab.profileID != nil, pageProfileDiffers(tab) else { return nil }
    return profile(withID: profileID(of: tab))
  }

  /// `tabs` (nil: every page with a profile of its own) may load in another profile now (`onPageProfilesChange`).
  func pageProfilesChanged(_ tabs: [BrowserTab]?) {
    guard let onPageProfilesChange else { return }
    let tabs = tabs ?? allTabsIncludingArchived.filter { $0.profileID != nil }
    if !tabs.isEmpty { onPageProfilesChange(tabs) }
  }

  /// The default profile, Personal if it's gone.
  public var defaultProfile: BrowserProfile { profile(withID: defaultProfileID) ?? personalProfile }

  /// The open, then the archived, workspaces on a profile, in order.
  public func workspaces(onProfile id: UUID) -> [Workspace] {
    let target: UUID? = id == BrowserProfile.personalID ? nil : id
    return (workspaces + archivedWorkspaces.filter { !workspaces.contains($0) }).filter { $0.profileID == target }
  }

  /// `workspaces(onProfile:)` and, after them, the workspaces holding a page on that profile of its own
  /// (`ownProfileID(of:)`): the workspaces whose extensions run in the profile (`ExtensionsSystem.workspacesOnProfile`).
  public func workspacesUsing(profile id: UUID) -> [Workspace] {
    let on = workspaces(onProfile: id)
    let holding = (workspaces + archivedWorkspaces).filter { ws in
      !on.contains(ws) && ws.tabs.contains { ownProfileID(of: $0) == id }
    }
    return on + holding
  }

  /// The workspaces Settings › Profiles lists, and a profile can be picked for: open ones, not incognito (it never uses
  /// a profile), Junk drawer or Agents (Dew's own, on Personal for good), nor the tour's Playground.
  public var profileListedWorkspaces: [Workspace] {
    workspaces.filter { !$0.isPrivate && !$0.isBuiltIn }
  }

  /// `profileListedWorkspaces` on a profile: what its card counts, leaving out archived ones and Dew's own so the
  /// count matches the list.
  public func profileListedWorkspaces(onProfile id: UUID) -> [Workspace] {
    let target: UUID? = id == BrowserProfile.personalID ? nil : id
    return profileListedWorkspaces.filter { $0.profileID == target }
  }

  /// Where a page for a profile opens: the current workspace when it's on the profile, else the one on it used last
  /// (open, not incognito, not Dew's own); nil when it has none.
  public func workspaceToOpen(on profile: BrowserProfile) -> Workspace? {
    Self.workspaceToOpen(on: profile, among: workspaces, current: currentWorkspace)
  }

  /// `workspaceToOpen(on:)` for the engine's profile a page was made in (an extension's tab, `TabRuntime.unparented`).
  public func workspaceToOpen(onEngineProfile profile: ProfileKind) -> Workspace? {
    Self.workspaceToOpen(onEngineProfile: profile, among: workspaces, current: currentWorkspace)
  }

  static func workspaceToOpen(on profile: BrowserProfile, among workspaces: [Workspace], current: Workspace?) -> Workspace? {
    workspaceToOpen(onEngineProfile: profile.engineProfile, among: workspaces, current: current)
  }

  static func workspaceToOpen(onEngineProfile profile: ProfileKind, among workspaces: [Workspace], current: Workspace?) -> Workspace? {
    let candidates = workspaces.filter {
      !$0.isPrivate && !$0.isBuiltIn && $0.persistentProfile == profile
    }
    if let current, candidates.contains(current) { return current }
    return candidates.max { ($0.liveState.lastAccessed ?? .distantPast) < ($1.liveState.lastAccessed ?? .distantPast) }
  }

  public func addProfile(_ profile: BrowserProfile) {
    guard !profiles.contains(where: { $0.id == profile.id }) else { return }
    var profile = profile
    profile.sortKey = (profiles.map(\.sortKey).max() ?? 0) + 1
    profiles.append(profile)
    changeLog.touchProfile(profile.id)
  }

  /// Saves a renamed or recoloured profile.
  public func updateProfile(_ profile: BrowserProfile) {
    guard let i = profiles.firstIndex(where: { $0.id == profile.id }), profiles[i] != profile else { return }
    var profile = profile
    profile.sortKey = profiles[i].sortKey
    profiles[i] = profile
    changeLog.touchProfile(profile.id)
  }

  /// Takes a profile out of the list (never Personal); the default goes back to Personal if it was the default. Its
  /// workspaces are moved first (`BrowserActions.deleteProfile`), or it would be adopted again.
  public func removeProfile(_ id: UUID) {
    guard id != BrowserProfile.personalID, let i = profiles.firstIndex(where: { $0.id == id }) else { return }
    deletedProfileIDs.insert(id)
    // Pages on it follow their workspace again (here, and on the other Macs through their records).
    for tab in allTabsIncludingArchived where tab.profileID == id { tab.profileID = nil }
    profiles.remove(at: i)
    if defaultProfileID == id { defaultProfileID = BrowserProfile.personalID }
    changeLog.touchProfile(id)
  }

  /// Every workspace's profile is in the list: one the list doesn't have (a workspace that had cookies of its own, one
  /// from the SigmaOS import or a cloud session, one whose profile was deleted while it waited in an undo) is added,
  /// named after the workspace, so the Chromium profile keyed by that id — and the logins in it — stay the workspace's.
  public func adoptProfiles() {
    // One on a deleted profile (back from an undo) goes to the default profile: a deleted one never comes back.
    for ws in workspaces + archivedWorkspaces {
      if let id = ws.profileID, deletedProfileIDs.contains(id) { ws.profileID = defaultProfileID }
    }
    let adopted = Self.profiles(profiles, adopting: workspaces + archivedWorkspaces)
    guard adopted.count != profiles.count else { return }
    let known = Set(profiles.map(\.id))
    profiles = adopted
    for profile in adopted where !known.contains(profile.id) { changeLog.touchProfile(profile.id) }
  }

  /// `profiles` and, after them, one for each workspace whose profile they don't have (`adoptProfiles`).
  public static func profiles(_ profiles: [BrowserProfile], adopting workspaces: [Workspace]) -> [BrowserProfile] {
    var result = profiles
    var known = Set(profiles.map(\.id))
    for ws in workspaces {
      guard let id = ws.profileID, known.insert(id).inserted else { continue }
      let title = ws.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let name = BrowserProfile.uniqueName(title.isEmpty ? "Profile" : title, avoiding: result.map(\.name))
      var profile = BrowserProfile(id: id, name: name, color: ProfileColor.next(after: result.map(\.color)), createdAt: ws.createdAt)
      profile.sortKey = (result.map(\.sortKey).max() ?? 0) + 1
      result.append(profile)
    }
    return result
  }

  /// Restores the profiles without recording changes (session restore). Personal is always there, first; a default that
  /// isn't in the list is Personal.
  public func restoreProfiles(_ restored: [BrowserProfile], defaultID: UUID?, deleted: Set<UUID> = []) {
    var seen = Set<UUID>()
    deletedProfileIDs = deleted.subtracting([BrowserProfile.personalID])
    let others = restored.filter { !$0.isPersonal && !deletedProfileIDs.contains($0.id) && seen.insert($0.id).inserted }
    profiles = [restored.first(where: \.isPersonal) ?? .personal()] + others.sorted { $0.sortKey < $1.sortKey }
    let fallback = BrowserProfile.personalID
    changeLog.withoutRecording {
      defaultProfileID = defaultID.flatMap { id in profiles.contains { $0.id == id } ? id : nil } ?? fallback
    }
  }

  // MARK: Link rules (Air Traffic)

  /// The rule a link from another app follows, with its workspace: the best match (`LinkRule.best`) among the rules whose
  /// workspace is open. An archived workspace's rules are paused: its links act as if they had none.
  public func linkRule(for url: URL?) -> (rule: LinkRule, workspace: Workspace)? {
    guard let url, let rule = LinkRule.best(for: url, in: linkRules, isActive: isLinkRuleActive),
          let ws = workspaces.first(where: { $0.id == rule.workspaceID }) else { return nil }
    return (rule, ws)
  }

  /// A rule counts while its workspace is open (not archived, not gone).
  public func isLinkRuleActive(_ rule: LinkRule) -> Bool {
    workspaces.contains { $0.id == rule.workspaceID }
  }

  /// Adds a rule, or puts it in the place of the one with the same match and text (a site has one rule; a new one
  /// replaces a paused one too). Returns the rule as saved.
  @discardableResult
  public func saveLinkRule(_ rule: LinkRule) -> LinkRule {
    guard !rule.isEmpty else { return rule }
    guard let i = linkRules.firstIndex(where: { $0.key == rule.key }) else {
      var rule = rule
      rule.sortKey = SortKey.between(linkRules.last?.sortKey, nil) ?? 0
      linkRules.append(rule)
      changeLog.touchLinkRule(rule.id)
      return rule
    }
    var replacing = rule
    replacing.id = linkRules[i].id
    replacing.sortKey = linkRules[i].sortKey
    if linkRules[i] != replacing {
      linkRules[i] = replacing
      changeLog.touchLinkRule(replacing.id)
    }
    return replacing
  }

  /// Saves an edited rule in its place. Another rule with the same match and text goes: the edited one replaces it.
  public func updateLinkRule(_ rule: LinkRule) {
    var rule = rule
    guard let i = linkRules.firstIndex(where: { $0.id == rule.id }) else { return }
    rule.sortKey = linkRules[i].sortKey
    guard linkRules[i] != rule else { return }
    linkRules[i] = rule
    changeLog.touchLinkRule(rule.id)
    if !rule.isEmpty {
      for other in linkRules where other.id != rule.id && other.key == rule.key { changeLog.touchLinkRule(other.id) }
      linkRules.removeAll { $0.id != rule.id && $0.key == rule.key }
    }
  }

  public func removeLinkRule(id: UUID) {
    guard let i = linkRules.firstIndex(where: { $0.id == id }) else { return }
    linkRules.remove(at: i)
    changeLog.touchLinkRule(id)
  }

  /// Takes out a workspace's rules (it's being deleted; nothing is kept) and returns them with their
  /// places, for an undo (`insertLinkRules`).
  @discardableResult
  public func removeLinkRules(forWorkspace id: UUID) -> [(index: Int, rule: LinkRule)] {
    let removed = linkRules.enumerated().filter { $0.element.workspaceID == id }.map { (index: $0.offset, rule: $0.element) }
    guard !removed.isEmpty else { return [] }
    linkRules.removeAll { $0.workspaceID == id }
    for (_, rule) in removed { changeLog.touchLinkRule(rule.id) }
    return removed
  }

  /// Puts back rules taken out by `removeLinkRules(forWorkspace:)` (undo), at their places, except one whose text has a
  /// rule again meanwhile.
  public func insertLinkRules(_ removed: [(index: Int, rule: LinkRule)]) {
    for (index, rule) in removed.sorted(by: { $0.index < $1.index }) where !linkRules.contains(where: { $0.key == rule.key }) {
      let i = min(index, linkRules.count)
      linkRules.insert(rule, at: i)
      placeLinkRule(at: i)
      changeLog.touchLinkRule(rule.id)
    }
  }

  /// Points rules at another workspace (the group move). Returns each moved rule's workspace before, for an undo
  /// (`restoreLinkRuleWorkspaces`).
  @discardableResult
  public func moveLinkRules(ids: Set<UUID>, to workspaceID: UUID) -> [UUID: UUID] {
    var before: [UUID: UUID] = [:]
    for i in linkRules.indices where ids.contains(linkRules[i].id) && linkRules[i].workspaceID != workspaceID {
      before[linkRules[i].id] = linkRules[i].workspaceID
      linkRules[i].workspaceID = workspaceID
      changeLog.touchLinkRule(linkRules[i].id)
    }
    return before
  }

  public func restoreLinkRuleWorkspaces(_ before: [UUID: UUID]) {
    for i in linkRules.indices {
      guard let old = before[linkRules[i].id] else { continue }
      linkRules[i].workspaceID = old
      changeLog.touchLinkRule(linkRules[i].id)
    }
  }

  /// The rule at `index` gets a place between its neighbors (all of them new places when there's no room between them).
  private func placeLinkRule(at index: Int) {
    let lower = index > 0 ? linkRules[index - 1].sortKey : nil
    let upper = index + 1 < linkRules.count ? linkRules[index + 1].sortKey : nil
    if let key = SortKey.between(lower, upper) {
      linkRules[index].sortKey = key
    } else {
      for (i, key) in zip(linkRules.indices, SortKey.spaced(count: linkRules.count)) {
        linkRules[i].sortKey = key
        changeLog.touchLinkRule(linkRules[i].id)
      }
    }
  }

  /// Restores the rules and the preview mode without recording changes (session restore).
  public func restoreLinkRules(_ rules: [LinkRule], previewMode: LinkPreviewMode? = nil) {
    var seen = Set<String>()
    linkRules = rules.filter { !$0.isEmpty && seen.insert($0.key).inserted }
    changeLog.withoutRecording {
      linkPreviewMode = previewMode ?? (defaultPagePreference.popOutSetting == .off ? .never : .always)
    }
  }

  /// The two older kinds of "always open in" become rules in the one list: a site's "Add to
  /// workspace" (its row's `openInWorkspace`) and a profile's sites (`BrowserProfile.sites`, then the profile's
  /// workspace used last) each become "contains <site>"; a site in both keeps its row's workspace, which won before.
  /// Their old settings are cleared (a profile with no workspace keeps its sites until it has one), and rules whose
  /// workspace is gone are dropped. Recorded, so it's written with the next flush; records nothing when there's nothing
  /// to move (`adoptingLegacyLinkRules`).
  public func adoptLegacyLinkRules() {
    var adoptedProfiles = profiles
    guard let adopted = Self.adoptingLegacyLinkRules(linkRules, rows: pagePreferences, profiles: &adoptedProfiles, open: workspaces,
                                                     archived: archivedWorkspaces, current: currentWorkspace) else { return }
    linkRules = adopted
    profiles = adoptedProfiles
    changeLog.touchLibrary()
  }

  /// `adoptLegacyLinkRules` on a graph being built (a cloud session's, `SyncSessionReplacer`): clears the rows' "Add to
  /// workspace" and the profiles' sites, and returns `rules` with theirs added; nil when nothing changed.
  public static func adoptingLegacyLinkRules(_ rules: [LinkRule], rows: [PagePreference], profiles: inout [BrowserProfile],
                                             open: [Workspace], archived: [Workspace], current: Workspace?) -> [LinkRule]? {
    var adopted: [LinkRule] = []
    var changed = false
    // Junk drawer is known even before it's made (a site that opened in External links, or in Quick Search, opens there).
    let known = Set((open + archived).map(\.id)).union([Workspace.quickWorkspaceId])
    for row in rows {
      guard let openIn = row.openInWorkspace else { continue }
      row.openInWorkspace = nil
      changed = true
      guard let site = PagePreference.normalizedHost(row.host)?.lowercased(), !site.isEmpty else { continue }
      if let id = openIn.workspaceID, known.contains(id) { adopted.append(LinkRule(text: site, workspaceID: id)) }
    }
    for i in profiles.indices where !profiles[i].sites.isEmpty {
      let profile = profiles[i]
      let onProfile = (open + archived.filter { !open.contains($0) }).filter {
        !$0.isPrivate && !$0.isSpecial && $0.persistentProfile == profile.engineProfile
      }
      // A profile without a workspace keeps its sites until one is put on it (`BrowserActions.setProfile`).
      guard let ws = workspaceToOpen(on: profile, among: open, current: current) ?? onProfile.first else { continue }
      profiles[i].sites = []
      changed = true
      adopted += profile.sites.map { LinkRule(text: $0, workspaceID: ws.id) }
    }
    var result = rules
    for var rule in adopted where !result.contains(where: { $0.key == rule.key }) {
      rule.sortKey = SortKey.between(result.last?.sortKey, nil) ?? 0
      result.append(rule)
    }
    let before = result.count
    result.removeAll { !known.contains($0.workspaceID) }
    return changed || result.count != before ? result : nil
  }

  public func addPagePreference(_ preference: PagePreference) {
    pagePreferences.append(preference)
    preference.library = self
    changeLog.touch(preference)
  }

  public func removePagePreference(_ preference: PagePreference) {
    guard pagePreferences.contains(where: { $0 === preference }) else { return }
    pagePreferences.removeAll { $0 === preference }
    if preference.library === self { preference.library = nil }
    // Its saved row, unless another row of the same site (a repeat, or a new one) is the one saved.
    if let key = SiteRecord.key(for: preference.host), !pagePreferences.contains(where: { SiteRecord.key(for: $0.host) == key }) {
      changeLog.removeSite(key: key)
    }
  }

  /// Rebuilds the graph without recording changes (session restore / import).
  public func restore(workspaces: [Workspace], archived: [Workspace], current: Workspace?, pagePreferences: [PagePreference]) {
    self.workspaces = workspaces
    self.archivedWorkspaces = archived
    for ws in workspaces + archived { ws.library = self }
    for p in self.pagePreferences where p.library === self { p.library = nil }
    // One row per site, as they're saved (`SiteRecord.key`): the first of a site wins, one with no usable host goes. A
    // repeat kept in memory would have its removal or edit land on the saved one.
    var seen = Set<String>()
    self.pagePreferences = pagePreferences.filter { p in
      guard let key = SiteRecord.key(for: p.host), key != SiteRecord.defaultHost else { return false }
      return seen.insert(key).inserted
    }
    for p in self.pagePreferences { p.library = self }
    changeLog.withoutRecording { self.currentWorkspace = current }
    adoptProfiles()
  }

  private func attach(_ workspace: Workspace) {
    workspace.library = self
    for tab in workspace.tabs { changeLog.touch(tab) }
    for folder in workspace.folders { folder.touchAll() }
    adoptProfiles()
  }

  private func detach(_ workspace: Workspace) {
    // Keep `library` so undo can re-insert; the change log decides deletion from list membership.
    changeLog.touch(workspace)
  }

  public func contains(_ workspace: Workspace) -> Bool {
    workspaces.contains(workspace) || archivedWorkspaces.contains(workspace)
  }

  // MARK: Derived lists

  /// The sidebar's workspaces: every open one (none hides).
  public var visibleWorkspaces: [Workspace] { workspaces }

  /// Shown in another browser window than the active one.
  public func isShownInOtherWindow(_ workspace: Workspace) -> Bool {
    otherWindowsWorkspaces.contains { $0 === workspace }
  }

  /// The visible workspaces the active window can switch to without another window coming forward (all of them with
  /// one window): where it goes by itself (next / previous, last accessed, after its workspace goes away).
  public var visibleWorkspacesInThisWindow: [Workspace] {
    otherWindowsWorkspaces.isEmpty ? visibleWorkspaces : visibleWorkspaces.filter { !isShownInOtherWindow($0) }
  }

  /// The first regular workspace no window shows (a new window opens on it), else nil.
  public var firstWorkspaceInNoWindow: Workspace? {
    regularVisibleWorkspaces.first { $0 !== currentWorkspace && !isShownInOtherWindow($0) && !$0.isPlayground }
  }
  public var regularVisibleWorkspaces: [Workspace] { workspaces.filter { !$0.isSpecial } }
  public var specialWorkspaces: [Workspace] { workspaces.filter { $0.isSpecial } }

  /// All tabs in workspace-then-tab order.
  public var allTabs: [BrowserTab] { workspaces.flatMap(\.tabs) }
  /// The pages of open and archived workspaces (an archived incognito workspace's are private too).
  public var allTabsIncludingArchived: [BrowserTab] { allTabs + archivedWorkspaces.flatMap(\.tabs) }

  public func workspace(withID id: UUID) -> Workspace? {
    workspaces.first { $0.id == id } ?? archivedWorkspaces.first { $0.id == id }
  }

  /// A page of a workspace, or a favorite. The last page found for an id is remembered and checked before it is given
  /// again (still in an open workspace, or still a favorite), so a lookup doesn't walk every page of every workspace: on
  /// a large profile (thousands of pages) command rows, ⌘T and the panes call this many times a frame.
  public func tab(withID id: UUID) -> BrowserTab? {
    if let t = tabLookup[id]?.tab, t.id == id {
      if let ws = t.workspace {
        if workspaces.contains(where: { $0 === ws }) { return t }
      } else if let scope = t.favoriteScope, favoriteSets[scope]?.contains(where: { $0 === t }) == true {
        return t
      }
    }
    for ws in workspaces { if let t = ws.tabs.first(where: { $0.id == id }) { return remember(t) } }
    for set in favoriteSets.values { if let t = set.first(where: { $0.id == id }) { return remember(t) } }
    return nil
  }

  private final class WeakTab { weak var tab: BrowserTab?; init(_ tab: BrowserTab) { self.tab = tab } }
  @ObservationIgnored private var tabLookup: [UUID: WeakTab] = [:]

  private func remember(_ tab: BrowserTab) -> BrowserTab {
    if tabLookup.count > 20_000 { tabLookup = tabLookup.filter { $0.value.tab != nil } }
    tabLookup[tab.id] = WeakTab(tab)
    return tab
  }

  /// The preference that applies to `url`'s host (www-insensitive), or nil (→ default).
  public func pagePreference(for url: URL?) -> PagePreference? {
    guard let host = PagePreference.normalizedHost(url?.host()) else { return nil }
    return pagePreferences.first { PagePreference.normalizedHost($0.host) == host }
  }

  /// Site settings changed on private pages (`PrivateSitePreferenceStore`): kept until quit, never saved or synced
  /// (they aren't in `pagePreferences`), and read by private pages only, before the saved ones.
  @ObservationIgnored public private(set) var privatePagePreferences: [PagePreference] = []

  public func addPrivatePagePreference(_ preference: PagePreference) { privatePagePreferences.append(preference) }
  public func removePrivatePagePreference(_ preference: PagePreference) { privatePagePreferences.removeAll { $0 === preference } }

  /// `pagePreference(for:)` for a page, private or not: a private page's own settings first.
  public func pagePreference(for url: URL?, isPrivate: Bool) -> PagePreference? {
    if isPrivate, let host = PagePreference.normalizedHost(url?.host()),
       let own = privatePagePreferences.first(where: { PagePreference.normalizedHost($0.host) == host }) {
      return own
    }
    return pagePreference(for: url)
  }
}
