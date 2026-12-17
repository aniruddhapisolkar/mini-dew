import Foundation
import Observation

/// A workspace ("space") in the sidebar: one ordered tab list (the single source of order for the
/// Shared / Main / Side sections, which are filters over it), active tab pointers and settings.
@MainActor
@Observable
public final class Workspace: Identifiable, Hashable, CustomStringConvertible {
  /// The External links workspace's id, from older builds (where it was also called "Shared with me"). External
  /// links went into Junk drawer, so there is one inbox, not two: no workspace has this id any more. Saved data and
  /// older builds
  /// still name it, so a page there moves to Junk drawer at load (`SessionStore.mergeLegacyExternalLinks`) and a rule or
  /// a site row naming it opens in Junk drawer (`BrowserLibrary.resolvedLinkTarget`).
  public nonisolated static let externalLinksID = UUID(uuidString: "7CE2513D-2C5F-4A49-977C-5FB1382DCEA4")!
  /// Junk drawer (Quick in the code; Q opens it): one inbox for the pages that don't have a home yet, the same id on
  /// every Mac. A new id, not `EA18D4ED…`, which SigmaOS left on an ordinary workspace when it took Quick out
  /// (a SigmaOS import keeps that workspace's id). Links from other apps that match no waypoint land here too.
  public nonisolated static let quickWorkspaceId = UUID(uuidString: "B26731CF-5384-4C99-8ECB-2DCA3EB04A01")!
  /// Junk drawer's name and icon, the same on every Mac.
  public nonisolated static let quickTitle = "Junk drawer"
  public nonisolated static let quickIcon = "⚡️"
  /// The Agent hub workspace: Dew's own,
  /// always there, where agents' threads live, after Junk drawer. The same id on every Mac, though
  /// it stays on this one for now (not synced yet, `LiveSyncRecords.isSynced`).
  public nonisolated static let agentsWorkspaceId = UUID(uuidString: "5D0A4E7B-91C3-4F26-B8E1-3A6C2F9D7B14")!
  /// Its name, and Dew Agent's icon for its icon (the Dew mark, `DewMark.symbol`), until the drawn special icons come. A
  /// launch puts it back when the stored one is any other (`BrowserLibrary.ensureAgents`).
  public nonisolated static let agentsTitle = "Agent hub"
  public nonisolated static let agentsIcon = DewMark.symbol
  /// The tour's Playground 🛝 (`PlaygroundPages`, the app's `HintSystem`): a fixed id like Junk drawer's, so it is known
  /// everywhere without asking the tour. It is this Mac's only: never synced, never in a session's copy, never a place
  /// links go, and Dew puts it away itself when the tour is over.
  public nonisolated static let playgroundWorkspaceID = UUID(uuidString: "CB676635-46D3-4379-8C73-45B80BDE751F")!

  public nonisolated let id: UUID

  // MARK: Persisted
  public var title: String? { didSet { if oldValue != title { touch() } } }
  /// Emoji or SF Symbol name.
  public var icon: String? { didSet { if oldValue != icon { touch() } } }
  /// Local file URL (or remote URL) of a custom icon image.
  public var iconURL: URL? { didSet { if oldValue != iconURL { touch() } } }
  public var isPrivate: Bool = false {
    didSet {
      guard oldValue != isPrivate else { return }
      // Its rows and its pages' rows are written again: a private workspace's keep only what reopens it
      // (`SessionStore.record(for:)`).
      touch()
      for tab in tabs {
        tab.privateWorkspaceID = isPrivate ? id : nil
        library?.changeLog.touch(tab)
      }
      // Agents' threads started from it stay on this Mac for good, sync on or off.
      if isPrivate { library?.agentSourceTurnedPrivate(id) }
    }
  }
  /// The profile (`BrowserProfile`) its pages and favorites use: nil for Personal, the shared one. Kept while the workspace
  /// is incognito, for when it isn't any more. A profile the library doesn't know yet is added to it, named after the
  /// workspace (`BrowserLibrary.adoptProfiles`).
  public var profileID: UUID? = nil {
    didSet {
      if profileID == BrowserProfile.personalID { profileID = nil }
      guard oldValue != profileID else { return }
      touch()
      library?.adoptProfiles()
    }
  }
  /// Its own Personal colors (`CustomTheme`), shown in a window showing it in place of the app's theme, whatever that
  /// is (`WorkspaceTheme.effective`); nil: the app's theme. Kept while the workspace is incognito, where Ink glass wins,
  /// for when it isn't any more. Junk drawer, Agent hub and the tour's Playground never have one (`WorkspaceTheme.allows`).
  public var theme: CustomTheme? = nil { didSet { if oldValue != theme { touch() } } }
  /// An incognito workspace that closes once its last page goes (made by ⇧W and the like; a user edit keeps it). Stored and
  /// synced as `autoClosing`, the name it had when quick workspaces closed too; only an incognito one has it (Quick
  /// is one inbox that stays).
  public var closesWhenEmpty: Bool = false { didSet { if oldValue != closesWhenEmpty { touch() } } }
  public var archivedTimestamp: Date? { didSet { if oldValue != archivedTimestamp { touch() } } }
  public var showBadge: Bool = false { didSet { if oldValue != showBadge { touch() } } }
  public var createdAt: Date

  /// Current main-pane page.
  public var primaryTab: BrowserTab? {
    didSet {
      guard oldValue !== primaryTab else { return }
      oldValue?.primaryOf -= 1
      primaryTab?.primaryOf += 1
      touch()
    }
  }
  /// Current side-pane (split screen) page.
  public var secondaryTab: BrowserTab? {
    didSet {
      guard oldValue !== secondaryTab else { return }
      oldValue?.secondaryOf -= 1
      secondaryTab?.secondaryOf += 1
      touch()
    }
  }

  /// The ordered pages. Mutate only through `insertIntoTabs` / `removeFromTabs` / `addToTabs`.
  public private(set) var tabs: [BrowserTab] = [] { didSet { refreshAttachedMainIDs(listGrew: tabs.count > oldValue.count) } }

  /// The ids its pages' `attachedToID`s name: every main page with a side page attached is among them (more may be, an id
  /// whose side page is closing or back in Main). Kept by `tabs`' and `BrowserTab.attachedToID`'s `didSet`.
  @ObservationIgnored private var attachedMainIDs: Set<UUID> = []
  /// Whether a page's id is among `attachedMainIDs`, one observable flag per main page asked about (`isNamedAsMain`), so
  /// a sidebar row depends on its own page's flag alone: ⌘T's New Page coming and going redraws no row whose page
  /// didn't change, and a pair made or ended redraws only its main page's row, not every row the list holds.
  @ObservationIgnored private var namedFlags: [UUID: NamedAsMainFlag] = [:]

  /// A side page here names `id` as its main page (`attachedMainIDs`), observed through that page's own flag.
  public func isNamedAsMain(_ id: UUID) -> Bool {
    if let flag = namedFlags[id] { return flag.named }
    let flag = NamedAsMainFlag(named: attachedMainIDs.contains(id))
    namedFlags[id] = flag
    return flag.named
  }

  /// How many pages' flags `isNamedAsMain` keeps (tests).
  var namedFlagCount: Int { namedFlags.count }

  func refreshAttachedMainIDs(listGrew: Bool = false) {
    // Flags of pages no longer here go once there are twice as many flags as pages (⌘T's New Pages come and go, the
    // named ids staying the same). Here, as the list changes, not in `isNamedAsMain`: a row's read of the list there
    // would have it observe the list again. Only as the list grows: a page moved in it is taken out and put back
    // (`insertIntoTabs`), and its row, kept, still watches its flag.
    if listGrew, namedFlags.count >= 2 * max(tabs.count, 32) {
      let here = Set(tabs.map(\.id))
      namedFlags = namedFlags.filter { here.contains($0.key) }
    }
    let named = Set(tabs.compactMap(\.attachedToID))
    guard named != attachedMainIDs else { return }
    for id in named.symmetricDifference(attachedMainIDs) { namedFlags[id]?.named = named.contains(id) }
    attachedMainIDs = named
  }

  /// The Main section's folders (`PageFolder`), in no particular order: a folder shows where its pages are
  /// (`FolderLayout`). Mutate through `insertFolder` / `removeFolder`.
  public private(set) var folders: [PageFolder] = [] { didSet { folderPositions = nil } }
  /// Where each folder is in `folders` by id, made on the first `folder(withID:)` after a change.
  @ObservationIgnored private var folderPositions: [UUID: Int]?

  @ObservationIgnored public internal(set) weak var library: BrowserLibrary?
  @ObservationIgnored public internal(set) var sortKey: Double = 0

  public let liveState = WorkspaceLiveState()

  public init(id: UUID = UUID(), title: String? = nil, icon: String? = nil, createdAt: Date = Date()) {
    self.id = id
    self.title = title
    self.icon = icon
    self.createdAt = createdAt
  }

  public nonisolated static func == (lhs: Workspace, rhs: Workspace) -> Bool { lhs === rhs }
  public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
  public nonisolated var description: String { "Workspace(\(id.uuidString.prefix(8)))" }

  func touch() { library?.changeLog.touch(self) }

  // MARK: Ordered tabs

  public var tabsArray: [BrowserTab] { tabs }

  /// The main (or side) list holds a fresh New Page: its "New Page" button is hidden then (with
  /// Classic sidebar on, as before the Pinned section).
  public func holdsFreshNewPage(inSide: Bool) -> Bool {
    (inSide ? secondaryTabs : primaryTabs).contains(where: \.isFreshNewPage)
  }

  public func addToTabs(_ tab: BrowserTab) {
    insertIntoTabs(tab, at: tabs.count)
  }

  public func removeFromTabs(_ tab: BrowserTab) {
    guard let index = tabs.firstIndex(of: tab) else { return }
    tabs.remove(at: index)
    library?.changeLog.touch(tab)
    if tab.workspace === self { tab._setWorkspace(nil) }
    scheduleFolderNormalize()
  }

  /// Inserts (or moves, if already present) `tab` at `index` (clamped to `0...count`). A favorite stops being one (e.g. the
  /// undo of a move or of Mark as done after the page was pinned).
  public func insertIntoTabs(_ tab: BrowserTab, at index: Int) {
    if tab.isFavorite {
      tab.favoriteLibrary?.removeFavorite(tab)
      // Its home address was the favorite's (`BrowserActions.unfavorite`): a page that isn't pinned has none.
      if !tab.pinned { tab.pinnedURL = nil }
    }
    if isQuick { Self.settleIntoQuick(tab) }
    if let existing = tabs.firstIndex(of: tab) { tabs.remove(at: existing) }
    if let other = tab.workspace, other !== self { other.removeFromTabs(tab) }
    let i = min(max(0, index), tabs.count)
    tabs.insert(tab, at: i)
    tab._setWorkspace(self)
    assignSortKey(at: i)
    library?.changeLog.touch(tab)
    scheduleFolderNormalize()
  }

  public func insertIntoTabs(_ newTabs: [BrowserTab], at index: Int) {
    for (offset, tab) in newTabs.enumerated() { insertIntoTabs(tab, at: index + offset) }
  }

  /// Inserts an ephemeral tour practice page at `index` using `SortKey.between` without re-spacing or marking any
  /// existing real page dirty in `changeLog` (so synced workspaces emit zero page-order mutations).
  public func insertPracticeTab(_ tab: BrowserTab, at index: Int) {
    if let existing = tabs.firstIndex(of: tab) { tabs.remove(at: existing) }
    if let other = tab.workspace, other !== self { other.removePracticeTab(tab) }
    let i = min(max(0, index), tabs.count)
    let lower = i > 0 ? tabs[i - 1].sortKey : nil
    let upper = i < tabs.count ? tabs[i].sortKey : nil
    tab.sortKey = SortKey.between(lower, upper) ?? (lower.map { $0 + 0.0001 } ?? upper.map { $0 - 1.0 } ?? 1.0)
    tabs.insert(tab, at: i)
    tab._setWorkspace(self)
  }

  /// Removes an ephemeral tour practice page without touching `changeLog` or re-spacing real pages.
  public func removePracticeTab(_ tab: BrowserTab) {
    guard let index = tabs.firstIndex(of: tab) else { return }
    tabs.remove(at: index)
    if tab.workspace === self { tab._setWorkspace(nil) }
  }

  /// Replaces the whole list without recording changes (session restore / import). Keys are taken as-is.
  public func restoreTabs(_ restored: [BrowserTab]) {
    tabs = restored
    for tab in restored { tab._setWorkspace(self) }
  }

  /// Live sync: puts the pages in sort-key order (ties: id), each subpage right after its page, keeping the keys it was
  /// given (`LiveSyncApplier` sets the other Mac's keys first) and giving a new one only to a page that would otherwise
  /// be out of order. Recorded, so the keys are saved. A subpage stays one only with its page here, a page of its own in
  /// its section (two Macs can part them: one sends the page to Side while the other opens a subpage under it in Main,
  /// or moves it to another workspace), and takes its page's folder; else it's a page of its own, as on load
  /// (`TabTreeRepair.link`, `FolderLayout.repair`).
  func syncTabOrder() {
    let sorted = tabs.sorted { ($0.sortKey, $0.id.uuidString) < ($1.sortKey, $1.id.uuidString) }
    let members = Set(sorted.map(ObjectIdentifier.init))
    var children: [ObjectIdentifier: [BrowserTab]] = [:]
    var roots: [BrowserTab] = []
    for tab in sorted {
      if let parent = tab.parent, parent !== tab, parent.parent == nil, members.contains(ObjectIdentifier(parent)),
         parent.displayInSideView == tab.displayInSideView {
        if tab.membership != parent.membership { tab.setMembership(parent.membership) }
        children[ObjectIdentifier(parent), default: []].append(tab)
      } else {
        if tab.parent != nil { tab.parent = nil }
        roots.append(tab)
      }
    }
    let ordered = roots.flatMap { [$0] + (children[ObjectIdentifier($0)] ?? []) }
    var changed = ordered != tabs
    tabs = ordered
    for (i, tab) in ordered.enumerated() {
      let lower = i > 0 ? ordered[i - 1].sortKey : nil
      guard let lower, tab.sortKey <= lower else { continue }
      let upper = ordered[(i + 1)...].first { $0.sortKey > lower }?.sortKey
      if let key = SortKey.between(lower, upper) {
        tab.sortKey = key
      } else {
        for (t, key) in zip(ordered, SortKey.spaced(count: ordered.count)) { t.sortKey = key; library?.changeLog.touch(t) }
      }
      library?.changeLog.touch(tab)
      changed = true
    }
    if changed {
      for tab in ordered { library?.changeLog.touch(tab) }
      scheduleFolderNormalize()
    }
  }

  /// Reorders the list to `ordered` (the same pages), moving only the pages out of place.
  public func reorderTabs(_ ordered: [BrowserTab]) {
    guard ordered.count == tabs.count, ordered != tabs else { return }
    for (index, tab) in ordered.enumerated() where tabs[safe: index] !== tab {
      insertIntoTabs(tab, at: index)
    }
  }

  // MARK: Folders

  /// Found through an index rather than by reading every folder (the hub keeps one per thread that took an action,
  /// archived ones included, and asks for a page's folder for each of its pages). Reads `folders` as a scan would, so
  /// what observes it still follows every change; on an id two folders share, the first one's.
  public func folder(withID id: UUID) -> PageFolder? {
    let folders = folders
    let positions = folderPositions ?? folders.indices.reduce(into: [UUID: Int](minimumCapacity: folders.count)) { positions, i in
      if positions[folders[i].id] == nil { positions[folders[i].id] = i }
    }
    folderPositions = positions
    guard let i = positions[id] else { return nil }
    // Every change to the list drops the index (its didSet) and an id never changes, so a hit always matches.
    guard folders.indices.contains(i), folders[i].id == id else {
      assertionFailure("folder index out of date")
      folderPositions = nil
      return folders.first { $0.id == id }
    }
    return folders[i]
  }

  public func insertFolder(_ folder: PageFolder) {
    guard !folders.contains(folder) else { return }
    if isQuick, folder.isPinned { folder.isPinned = false }
    folder.sortKey = (folders.last?.sortKey ?? 0) + 1
    folders.append(folder)
    folder.workspace = self
    folder.touchAll()
  }

  public func removeFolder(_ folder: PageFolder) {
    guard let index = folders.firstIndex(of: folder) else { return }
    folder.touch()
    folders.remove(at: index)
    if folder.workspace === self { folder.workspace = nil }
  }

  @ObservationIgnored private var folderNormalizeScheduled = false

  /// After pages moved or left (by any means: an undo, an unpinned favorite, a page back from the split screen, a page
  /// closed), each folder's pages are put together again and its anchor follows, and the Pinned section's pages come
  /// first (`PinnedSection`), once the current turn is over (`FolderLayout.normalize`). The rows group them anyway.
  func scheduleFolderNormalize() {
    // (With Classic sidebar on, as before the Pinned section: only a workspace with folders.)
    guard !folderNormalizeScheduled, PinnedSection.isEnabled || !folders.isEmpty else { return }
    folderNormalizeScheduled = true
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.folderNormalizeScheduled = false
        FolderLayout.normalize(self)
      }
    }
  }

  /// Replaces the folders without recording a change (session restore, a cloud session). Places that don't follow the
  /// order (tied, or folders made without one) get new ones, the fewest that will do; loading saves them.
  public func restoreFolders(_ restored: [PageFolder]) {
    folders = restored
    for folder in restored { folder.workspace = self }
    if let keys = SortKey.rekeyed(restored.map(\.sortKey)) {
      for (i, key) in keys { restored[i].sortKey = key }
    } else {
      for (i, folder) in restored.enumerated() { folder.sortKey = Double(i + 1) }
    }
  }

  /// Changes the tie order of existing folders at the same page anchor (2026-12-06).
  func reorderFolders(_ ordered: [PageFolder]) {
    guard !folders.elementsEqual(ordered, by: ===) else { return }
    let keys = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.sortKey) })
    restoreFolders(ordered)
    for folder in ordered where keys[folder.id] != folder.sortKey { folder.touch() }
  }

  private func assignSortKey(at i: Int) {
    let lower = i > 0 ? tabs[i - 1].sortKey : nil
    let upper = i + 1 < tabs.count ? tabs[i + 1].sortKey : nil
    if let key = SortKey.between(lower, upper) {
      tabs[i].sortKey = key
    } else {
      for (tab, key) in zip(tabs, SortKey.spaced(count: tabs.count)) {
        tab.sortKey = key
        library?.changeLog.touch(tab)
      }
    }
  }

  // MARK: Sections (filters over `tabs`, keeping its order)

  public var primaryTabs: [BrowserTab] { tabs.filter { !$0.displayInSideView } }
  /// The side pages as the Side section and every pick of a side page see them: loose ones. A page attached to a main
  /// page (`attachedMain`) is that page's alone, shown in its row and beside it, never on its own or beside other
  /// pages.
  public var secondaryTabs: [BrowserTab] {
    let side = tabs.filter { $0.displayInSideView }
    guard side.contains(where: { $0.attachedToID != nil }) else { return side }
    let mains = Set(tabs.lazy.filter { !$0.displayInSideView && !$0.liveState.pendingDeletion }.map(\.id))
    // One per main page: with two naming it (two Macs attached at once), the first (`attachedSide`); the other is loose.
    var paired = Set<UUID>()
    return side.filter { tab in
      guard let main = tab.attachedToID, mains.contains(main) else { return true }
      return !tab.liveState.pendingDeletion && !paired.insert(main).inserted
    }
  }
  /// Every side page, attached ones too.
  public var allSideTabs: [BrowserTab] { tabs.filter { $0.displayInSideView } }

  public func tabList(for tab: BrowserTab) -> [BrowserTab] {
    tab.displayInSideView ? allSideTabs : primaryTabs
  }

  public func section(of tab: BrowserTab) -> TabListSection {
    tab.displayInSideView ? .side : .main
  }

  // MARK: Attached side pages

  /// The side page attached to main page `main` (`BrowserTab.attachedToID`), if it's still a side page here. With more
  /// than one naming it (two Macs attached at once), the first in the list.
  public func attachedSide(of main: BrowserTab) -> BrowserTab? {
    guard main.workspace === self, !main.displayInSideView, isNamedAsMain(main.id) else { return nil }
    return tabs.first { $0.displayInSideView && $0.attachedToID == main.id && !$0.liveState.pendingDeletion }
  }

  /// The main page side page `side` is attached to, if it's still a main page here and `side` its pair
  /// (`attachedSide`).
  public func attachedMain(of side: BrowserTab) -> BrowserTab? {
    guard side.workspace === self, side.displayInSideView, let id = side.attachedToID,
          let main = tabs.first(where: { $0.id == id && !$0.displayInSideView && !$0.liveState.pendingDeletion }),
          attachedSide(of: main) === side else { return nil }
    return main
  }

  // MARK: Derived

  public var isQuick: Bool { id == Workspace.quickWorkspaceId }
  /// The Agents workspace (the hub).
  public var isAgents: Bool { id == Workspace.agentsWorkspaceId }
  /// Where a person can move pages to: picked from a list (a page's Move to and Move to Folder, the Workspaces sheet's
  /// Move to, Move page), dropped on its tile or card, or named to `dew tab move`. Not Agents, whose pages come with its
  /// threads. `BrowserActions.canMove` still lets pages back in (Undo, a thread's pages).
  public var isMoveTarget: Bool { !isAgents }
  /// The External links workspace an earlier build saved (`externalLinksID`): its pages go to Junk drawer at load.
  public var isExternalLinks: Bool { id == Workspace.externalLinksID }
  /// One of Dew's own workspaces, not the person's to rename, archive or reorder: Junk drawer and Agent hub.
  public var isSpecial: Bool { isQuick || isAgents }
  /// Where it goes among the workspaces: the person's (0), then Dew's own left to right in the sidebar's bottom bar,
  /// after the last workspace's button: Junk drawer (1), Agent hub (2).
  public var specialRank: Int { isQuick ? 1 : isAgents ? 2 : 0 }
  public var isPlayground: Bool { id == Workspace.playgroundWorkspaceID }
  /// One of Dew's own (Junk drawer, Agent hub, the tour's Playground): not the person's to archive, delete or sort. The
  /// Playground sits among the person's workspaces, so it isn't `isSpecial` (those are pinned after them).
  public var isBuiltIn: Bool { isSpecial || isPlayground }
  public var isSelectMode: Bool { !liveState.selection.isEmpty }
  public var onlyContainsFreshNewPage: Bool { tabs.isEmpty || (tabs.count == 1 && tabs[0].isFreshNewPage) }
  /// Not private, on a profile other than Personal.
  public var hasOwnDataStore: Bool { !isPrivate && profileID != nil }

  /// Dew's own workspace that's always there, while it holds nothing: its icon is grayed out. Agents
  /// is grayed while no thread works, whatever pages it holds, and lit while one does.
  public var isGrayedOut: Bool {
    if isAgents { return (library?.workingAgentThreadCount ?? 0) == 0 }
    return isQuick && tabs.isEmpty
  }
  /// Agents, while one of its threads waits on the person: its tile shows ✋, seen from any workspace
  /// drawn apart from the gray (`WorkspaceTileView`, `WorkspaceRowIcon`).
  public var agentsNeedYou: Bool { isAgents && (library?.needsYouAgentThreadCount ?? 0) > 0 }

  /// Chromium profile for a page of this workspace: private → an off-the-record context of the page's own, a child
  /// of the workspace's profile (its extensions); otherwise its profile's (Personal: the shared one). In Agents, a page
  /// of a thread's folder takes the profile of the workspace the thread was started from
  /// (`BrowserLibrary.agentThreadProfile(forPage:)`): the one resolver every page's browser is made with
  /// (`TabRuntime.expectedProfile`, Magic Previews). A page that may load nothing now: one of an Agents thread whose
  /// sign-ins are gone (`BrowserLibrary.agentThreadBrowsingBlocked(forPage:)`). Asked before any browser is made for
  /// it.
  public func browsingBlocked(forPage tabID: UUID) -> Bool {
    isAgents && library?.agentThreadBrowsingBlocked(forPage: tabID) == true
  }

  /// `profileKind(forPage:)` for a page of this workspace, with its own profile when it has one
  /// (`BrowserLibrary.ownProfileID(of:)`, Settings › Advanced › Experimental "Per-page profiles").
  public func profileKind(for tab: BrowserTab) -> ProfileKind {
    if let own = library?.ownProfileID(of: tab) { return BrowserProfile.engineProfile(for: own) }
    return profileKind(forPage: tab.id)
  }

  public func profileKind(forPage tabID: UUID) -> ProfileKind {
    if isAgents, let kind = library?.agentThreadProfile(forPage: tabID) { return kind }
    return persistentProfile ?? .incognito(id: tabID.uuidString, parent: privateParentID)
  }

  /// The profile a private page is an off-the-record child of: the workspace's profile's isolated id, nil for the shared
  /// one (Personal). Only private pages use it.
  public var privateParentID: String? {
    guard case .isolated(let id) = BrowserProfile.engineProfile(for: profileID) else { return nil }
    return id
  }

  /// The workspace's persistent Chromium profile, its profile's; nil when private (nothing is kept on disk, every page
  /// has its own context).
  public var persistentProfile: ProfileKind? {
    if isPrivate { return nil }
    return BrowserProfile.engineProfile(for: profileID)
  }

  /// The tab shown in the focused pane.
  public var activeTab: BrowserTab? {
    liveState.focusedOn == .secondary ? (secondaryTab ?? primaryTab) : (primaryTab ?? secondaryTab)
  }

  public var displayTitle: String {
    if let title, !title.isEmpty { return title }
    return "Unnamed workspace"
  }

  /// The hat and glasses as a workspace's icon: the design-system catalog's symbol (`DewSymbol.incognito`), which the
  /// icon views draw like an SF Symbol. Incognito workspaces made by early builds, before they got random names and
  /// emoji
  /// (`BrowserActions.createPrivateWorkspace`), have it; their tile and title then show it once, without the badge.
  public nonisolated static let incognitoIcon = DewSymbol.incognito.rawValue

  /// `icon` is the hat: the symbol's name now, or the older name earlier workspaces store (synced ones too).
  public nonisolated static func isIncognitoIcon(_ icon: String?) -> Bool {
    icon == incognitoIcon || icon.map { EarlierNames.matches($0, EarlierNames.incognitoIcon) } == true
  }

  /// Icon resolution order: image, YC rule, icon, "<first letter>.circle.fill".
  public var workspaceIcon: WorkspaceIcon {
    let letterFallback = title?.lowercased().first.map { "\($0).circle.fill" } ?? ""
    if let iconURL { return .image(iconURL, fallback: letterFallback) }
    if let t = title?.lowercased(), ["yc", "ycombinator", "y combinator", "bookface"].contains(t) {
      return .favicon(URL(string: "https://ycombinator.com")!, fallback: "y.square.fill")
    }
    return .symbolOrEmoji(icon ?? letterFallback)
  }

  public func titleWithIcon() -> String {
    var parts: [String] = []
    if let icon, icon.isSingleEmoji { parts.append(icon) }
    parts.append(displayTitle)
    return parts.joined(separator: " ")
  }
}

public enum WorkspaceIcon: Hashable, Sendable {
  case image(URL, fallback: String)
  case favicon(URL, fallback: String)
  case symbolOrEmoji(String)
}

public enum TabListSection: String, Hashable, Sendable, CaseIterable {
  case main, side
}

public enum FocusedPane: Sendable, Hashable { case app, primary, secondary }

/// Transient per-workspace state.
@MainActor
@Observable
public final class WorkspaceLiveState {
  public enum EditingAttribute: String, Sendable { case title, icon, settings }
  public var focusedOn: FocusedPane = .primary
  /// The right panel before an attached pair took it (`BrowserActions.followPair`), put back when a main page without
  /// one is shown. Not kept.
  @ObservationIgnored public var beforePair: BeforePair?
  public struct BeforePair {
    public var panel: RightPanelShown?
    public init(panel: RightPanelShown?) { self.panel = panel }
  }
  /// The loose side page Side showed last (`BrowserActions.setSecondary`): what it goes back to from another page's
  /// attached one (`letGoOfAttached`). Not kept.
  @ObservationIgnored public weak var lastLooseSide: BrowserTab?
  /// The main and side page last unloaded by hand from their pane (`BrowserActions.unloadByHand`), while it shows no
  /// page since: ↓ / ↑ step from their place in the list, not from its ends. Not kept.
  @ObservationIgnored public weak var unloadedMain: BrowserTab?
  @ObservationIgnored public weak var unloadedSide: BrowserTab?
  /// Agents only: its Archived section is open (it's folded at the bottom of the hub's sidebar until clicked). Not
  /// kept.
  public var archivedThreadsOpen = false
  /// The sidebar shows this workspace's parts alone, empty, each as its drop area with a line saying what it's for
  /// (the tour's sidebar step, `TourStep.sidebar`): favorites, Pinned, the pages, Side.
  public var showsSections = false
  /// Multi-select (ordered). Non-empty = select mode.
  public var selection: [BrowserTab] = []
  public var editingAttribute: EditingAttribute? {
    // Its settings closed: a click outside them later never cancels it.
    // A first name it didn't get by then (an icon only, Esc on one with folders) no longer opens Lazy Search later.
    didSet { if editingAttribute == nil { untouchedSinceCreated = nil; awaitsFirstName = false } }
  }
  /// What a workspace created to be named (`BrowserActions.createWorkspace(editTitle:)`) started with, kept while the
  /// settings that opened for it stay open: a click outside them cancels it as Esc does unless one of these changed
  /// (`WorkspaceSettingsPopover.closedByClickOutside`). Nil for any other workspace, and once those settings close.
  @ObservationIgnored public var untouchedSinceCreated: CreatedLook?
  /// Created to be named and not named yet (`BrowserActions.createWorkspace(editTitle:)`): its first name, however its
  /// settings close (Return, a click outside, Esc), finishes making it (`BrowserActions.onNamedAfterCreating`).
  @ObservationIgnored public var awaitsFirstName = false
  /// The name being typed in its settings popover, not saved yet: a click outside them reads it
  /// (`WorkspaceSettingsPopover.closedByClickOutside`).
  public var typedTitle = ""
  /// Its settings, closed while it was being named for the first time so its colors' picker could open (Workspace
  /// settings' More colors, `handOffNaming`): what they come back with when the picker is put away (`resumeNaming`).
  @ObservationIgnored public private(set) var namingHandoff: NamingHandoff?
  /// The name typed before the picker took over, for the settings opening again (`takeResumedTitle`).
  @ObservationIgnored private var resumedTitle: String?
  public struct NamingHandoff: Equatable, Sendable {
    public let typedTitle: String
    public let editing: EditingAttribute
    public let untouchedSinceCreated: CreatedLook?
  }

  /// Closes its settings for its colors' picker while it's being named for the first time (`awaitsFirstName`),
  /// keeping that naming: the typed name isn't saved, and it stays as new as it was (`untouchedSinceCreated`), so
  /// nothing reads the close as a name given or a click outside. False: not being named for the first time; nothing
  /// changed.
  @discardableResult
  public func handOffNaming() -> Bool {
    guard let editing = editingAttribute, awaitsFirstName else { return false }
    namingHandoff = NamingHandoff(typedTitle: typedTitle, editing: editing, untouchedSinceCreated: untouchedSinceCreated)
    editingAttribute = nil
    return true
  }

  /// The picker put away: its settings open again as they were handed off, the typed name in the field
  /// (`takeResumedTitle`), its first name still to come (`awaitsFirstName`) and a click outside still canceling it if
  /// nothing was put in it. False: nothing handed off.
  @discardableResult
  public func resumeNaming() -> Bool {
    guard let handoff = namingHandoff else { return false }
    namingHandoff = nil
    resumedTitle = handoff.typedTitle
    typedTitle = handoff.typedTitle
    editingAttribute = handoff.editing
    untouchedSinceCreated = handoff.untouchedSinceCreated
    awaitsFirstName = true
    return true
  }

  /// The hand-off ended without its settings coming back (the workspace no longer the window's): it's returned for the
  /// typed name to be kept, as closing the settings keeps it.
  public func dropNamingHandoff() -> NamingHandoff? {
    defer { namingHandoff = nil }
    return namingHandoff
  }

  /// The name the settings start with after `resumeNaming`, once; nil otherwise (they start with its title).
  public func takeResumedTitle() -> String? {
    defer { resumedTitle = nil }
    return resumedTitle
  }
  /// The settings a new workspace's popover can change besides its name.
  public struct CreatedLook: Equatable, Sendable {
    public let icon: String?
    public let iconURL: URL?
    public let isPrivate: Bool
    public let profileID: UUID?
    public let theme: CustomTheme?

    @MainActor public init(_ workspace: Workspace) {
      icon = workspace.icon
      iconURL = workspace.iconURL
      isPrivate = workspace.isPrivate
      profileID = workspace.profileID
      theme = workspace.theme
    }
  }
  public var hoveringTab: BrowserTab?
  public var lastAccessed: Date?
  /// The Agents hub only: when a window last stopped showing it (`BrowserActions.windowDidLeave`). Not saved: after a
  /// launch, the first time into the hub counts as back after a while (`AgentHub.wantsNewChat`).
  @ObservationIgnored public var hubLeftAt: Date?
  /// Quick only: the workspace this window showed before it went to Quick, and the favorite open over it. Closing Quick's
  /// last page goes back there, as if Quick had closed (`BrowserActions.leaveEmptiedQuick`).
  @ObservationIgnored public var cameFrom: TabLiveState.QuickSource?
  /// A dragged page hovers this workspace's tile (drop target highlight). Per workspace, so a drag start / drop
  /// doesn't re-render every tile.
  public var isTabDropTarget = false
  public init() {}
}

extension Workspace {
  /// Nothing in Quick is pinned (it has no Pinned section): a page
  /// coming in, by any way (a move, a drop, an unpinned favorite, an Undo, another Mac), lets go of its lock. A move into
  /// Quick keeps what it had for its Undo (`BrowserActions.moveTab`). Whatever `PinnedSection.isEnabled` is.
  static func settleIntoQuick(_ tab: BrowserTab) {
    if tab.pinned { tab.pinned = false }
    if tab.pinnedURL != nil { tab.pinnedURL = nil }
  }

  /// Quick's own repair, at load and after another Mac's changes: anything pinned there lets go (a Mac on a build from
  /// before Quick may send one). Recorded, so the other Macs get it too. True when something changed.
  @discardableResult
  public func settleQuick() -> Bool {
    guard isQuick else { return false }
    var changed = false
    for tab in tabs where tab.pinned || tab.pinnedURL != nil {
      Self.settleIntoQuick(tab)
      changed = true
    }
    for folder in folders where folder.isPinned {
      folder.isPinned = false
      changed = true
    }
    return changed
  }
}

extension String {
  /// True when the string is exactly one emoji grapheme: one shown as emoji by default (🥔, ⛩, 🇪🇸, 👩‍💻), or a text-style
  /// emoji asked for as emoji, its base followed by U+FE0F (⌨️, ©️, ‼️, ↔️) or a keycap (1️⃣, #️⃣). Not such a base at
  /// or below U+238C alone (⌨, ©, a digit; one above it, like ☺ or ✈, passes as before), a digit, # or * with U+FE0F but
  /// no keycap (shown as text), text, two emoji, or mojibake.
  public var isSingleEmoji: Bool {
    guard count == 1 else { return false }
    let scalars = Array(unicodeScalars)
    if scalars.contains(where: { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x238C) }) { return true }
    guard scalars.count >= 2, scalars[0].properties.isEmoji, scalars[1].value == 0xFE0F else { return false }
    return scalars[0].value > 0x7F || scalars.last?.value == 0x20E3
  }
}

/// `Workspace.isNamedAsMain`'s flag for one main page: observed by that page's sidebar row alone.
@MainActor
@Observable
final class NamedAsMainFlag {
  var named: Bool
  init(named: Bool) { self.named = named }
}
