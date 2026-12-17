import Foundation
import Observation

/// A page in the sidebar (persisted record + reference to its live state).
///
/// Order is NOT stored here: it is the position in `Workspace.tabs`
/// (persisted as a fractional `sortKey`, so a move rewrites one row + its children).
@MainActor
@Observable
public final class BrowserTab: Identifiable, Hashable, CustomStringConvertible {
  public nonisolated let id: UUID

  // MARK: Persisted fields (each change is recorded in the change log → write-behind store)
  /// A Chromium page Dew shows as its own (`chrome://extensions`, `EnginePages`) is kept as Dew's (`dew://`).
  public var url: URL? {
    didSet {
      if let url, Self.storedURL(url) != url { self.url = Self.storedURL(url) }
      if oldValue != url { touch() }
      // A New Page isn't pinned (`PinnedSection.canPin`): one in a pinned folder takes the folder's pin with its first
      // address, which is its pinned address. (One pinned while it was a New Page, on an earlier build, takes it too.)
      if pinnedURL == nil, let url, !isNewPage, let oldValue, Self.isNewPageAddress(oldValue.absoluteString),
         pinned || (PinnedSection.isEnabled && parent == nil && FolderLayout.folder(of: self)?.isPinned == true
                    && PinnedSection.canPin(self)) {
        pinned = true
        pinnedURL = url
      }
      dropVisitNameIfLeft()
      // A page's summary is about the address it was made at: it goes when the page moves to another, however it moves
      // (a link, a route, the address typed, a bookmark, `dew navigate`, back to a pinned address, another Mac), not
      // only when a commit reports it (`PageReport.isAbout`).
      if let url, oldValue != url, let report = liveState.pageReport, !report.isAbout(url) {
        report.cancelAll()
        liveState.pageReport = nil
      }
    }
  }
  public var title: String? { didSet { if oldValue != title { touch() } } }
  /// Any other name (the person's, a synced, set-up or imported one) is no visit's: `overriddenTitleFromVisit` goes.
  public var overriddenTitle: String? {
    didSet {
      guard oldValue != overriddenTitle else { return }
      overriddenTitleFromVisit = false
      touch()
    }
  }
  /// The page `overriddenTitle` was given for (`ShelfItem.addressKey`): set by a rename in the sidebar and by a visit that
  /// put a name kept on Shelves back. A rename stays on the tab as it browses on, but it's that page's name only.
  public var overriddenTitleAddress: String? { didSet { if oldValue != overriddenTitleAddress { touch() } } }
  /// `overriddenTitle` is the name a page kept on Shelves gave the tab on a visit (`ShelfItem.keepsTitle`): it shows only
  /// while the tab is on that page (`overriddenTitleAddress`) and goes when the tab leaves it; a visit back gives it again.
  public var overriddenTitleFromVisit = false { didSet { if oldValue != overriddenTitleFromVisit { touch() } } }

  /// A visit to a page kept on Shelves with a name puts the name on the tab, for that page only.
  public func takeVisitName(_ name: String, for url: URL) {
    overriddenTitle = name
    overriddenTitleAddress = ShelfItem.addressKey(url)
    overriddenTitleFromVisit = true
  }

  /// A visit's name goes once the tab is on another page (a link, back/forward, a restore on another address). Moving
  /// within the page (`#section`) keeps it.
  public func dropVisitNameIfLeft() {
    guard overriddenTitleFromVisit else { return }
    if let url, let address = overriddenTitleAddress, Self.samePage(address, addressKey(for: url)) { return }
    overriddenTitle = nil
    overriddenTitleAddress = nil
  }

  /// Cached normalized `ShelfItem.addressKey(url)` for the tab's current URL so `pageName` / `summary(of:)` never
  /// re-run `URLComponents` across 1,700+ tabs on every command bar opening.
  @ObservationIgnored private var cachedAddressKey: (url: URL, key: String)?

  private func addressKey(for url: URL) -> String {
    if let cached = cachedAddressKey, cached.url == url { return cached.key }
    let key = ShelfItem.addressKey(url)
    cachedAddressKey = (url, key)
    return key
  }

  /// Two `ShelfItem.addressKey`s for the same page, fragments aside.
  private static func samePage(_ a: String, _ b: String) -> Bool {
    func page(_ key: String) -> Substring { key.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "" }
    return page(a) == page(b) || page(a) + "/" == page(b) || page(a) == page(b) + "/"
  }
  /// The name given to the page showing now (`overriddenTitleAddress`), which Save page keeps on Shelves; nil for a name
  /// left over from a page before it.
  public var pageName: String? {
    guard let overriddenTitle, !overriddenTitle.isEmpty, let overriddenTitleAddress, let url,
          overriddenTitleAddress == addressKey(for: url) else { return nil }
    return overriddenTitle
  }
  public var faviconURL: URL? { didSet { if oldValue != faviconURL { touch() } } }
  public var displayInSideView: Bool = false {
    didSet {
      guard oldValue != displayInSideView else { return }
      // Out of Side, a page is no longer attached; into Side, a main page no longer has one attached
      // (`attachedToID`). A move's Undo puts both back (`PageMoveSnapshot`).
      if !displayInSideView {
        attachedToID = nil
      } else if let workspace {
        for side in workspace.tabs where side !== self && side.attachedToID == id { side.attachedToID = nil }
      }
      touch()
    }
  }
  public var pinned: Bool = false {
    didSet {
      guard oldValue != pinned else { return }
      pinChanges &+= 1
      touch()
    }
  }
  /// Counts the lock's changes (not saved): a lock is the same one while it hasn't changed.
  @ObservationIgnored public private(set) var pinChanges = 0
  public var pinnedURL: URL? {
    didSet {
      if oldValue != pinnedURL { touch() }
    }
  }
  public var collapseChildren: Bool = false { didSet { if oldValue != collapseChildren { touch() } } }
  /// "Keep loaded" (the page's menu, after a warning: `BrowserActions.setKeepLoaded`): Dew's automatic passes don't free
  /// it (`SuspensionPolicy.KeepReason.keepLoaded`), except when macOS says memory is critical. This Mac's only: saved
  /// (`v38-keep-page-loaded`), never synced; a private workspace's page keeps it for the session only, as its pin.
  public var keepLoaded: Bool = false { didSet { if oldValue != keepLoaded { touch() } } }
  /// A side page attached to a main page: that main
  /// page's id. Opening the main page brings this page beside it (`BrowserActions.followPair`). Only a side page carries
  /// it; a main page has at most one attached (`Workspace.attachedSide(of:)`). An id that names no main page of its
  /// workspace any more (closed, moved to Side, another workspace) is no pair: read through `Workspace`.
  public var attachedToID: UUID? {
    didSet {
      guard oldValue != attachedToID else { return }
      workspace?.refreshAttachedMainIDs()
      touch()
    }
  }
  public var lastAccessed: Date? { didSet { if oldValue != lastAccessed { touch() } } }
  public var createdAt: Date
  /// Settings › Advanced › Experimental "Per-page profiles": the profile (`BrowserProfile`) this page loads in instead of its
  /// workspace's; nil follows the workspace (Personal is its own id here, not nil). Kept, saved and synced with the switch
  /// off too; read through `BrowserLibrary.ownProfileID(of:)`, which gives it only while the switch is on, in a workspace
  /// that can have one and for a profile the library has. A change moves the loaded page to its new cookie jar
  /// (`BrowserLibrary.onPageProfilesChange`).
  public var profileID: UUID? {
    didSet {
      guard oldValue != profileID else { return }
      touch()
      workspace?.library?.pageProfilesChanged([self])
    }
  }

  /// One level of nesting (depth ≤ 1 is enforced by the use cases). Children are contiguous after
  /// their parent in `Workspace.tabs`. A subpage is in its parent's folder (`folderID`).
  public var parent: BrowserTab? {
    didSet {
      guard oldValue !== parent else { return }
      oldValue?.children.removeAll { $0 === self }
      parent?.children.append(self)
      if let parent, parent.membership != membership { setMembership(parent.membership) }
      touch()
    }
  }

  /// The folder the page is in (`PageFolder`) and the divider it's under there. A subpage always has its parent's.
  /// Only a Main page of the folder's workspace shows in it (`FolderLayout`): the page keeps both while it's elsewhere
  /// (the split screen, closed, pinned) and goes back into the folder when it comes back. Set them together
  /// with `setMembership`.
  public private(set) var folderID: UUID? {
    didSet {
      guard oldValue != folderID else { return }
      touch()
      // In Agents a folder is a thread's, and its sign-ins are the thread's: a loaded page
      // that changes folder (by any action, Undo included) is checked against its new profile once the turn is over.
      if let workspace, workspace.isAgents { workspace.library?.agentPageRefiled(self) }
    }
  }
  public private(set) var dividerID: UUID? { didSet { if oldValue != dividerID { touch() } } }

  public var membership: FolderMembership? { folderID.map { FolderMembership(folderID: $0, dividerID: dividerID) } }

  /// Puts the page, and its subpages, in a folder (under one of its dividers), or out of any (nil).
  public func setMembership(_ membership: FolderMembership?) {
    if folderID != membership?.folderID { folderID = membership?.folderID }
    if dividerID != membership?.dividerID { dividerID = membership?.dividerID }
    for child in children where child.membership != membership { child.setMembership(membership) }
  }

  /// Unordered set semantics (sibling order comes from `Workspace.tabs`).
  /// Includes pending-deletion children (callers filter).
  public private(set) var children: [BrowserTab] = []

  /// Owner workspace; nil while the tab is out of any list (pending deletion / popup / being moved, or a favorite).
  public internal(set) weak var workspace: Workspace?

  /// Set while the page is a favorite (`BrowserLibrary.favorites(in:)`): it then belongs to no workspace.
  public internal(set) weak var favoriteLibrary: BrowserLibrary?
  public var isFavorite: Bool { favoriteLibrary != nil }
  /// The set of favorites it is in (meaningful while `isFavorite`).
  public internal(set) var favoriteScope: FavoriteScope?
  /// Where the page was before it was pinned (unpinning puts it back); nil for a favorite that was never a page.
  public var favoriteOrigin: FavoriteOrigin? { didSet { if oldValue != favoriteOrigin { touch() } } }

  /// Fractional position inside `workspace.tabs` (persisted). Maintained by `Workspace`.
  @ObservationIgnored public internal(set) var sortKey: Double = 0

  /// Live, non-persisted state (engine state, pending deletion, …) — see `TabLiveState`.
  public let liveState: TabLiveState

  public init(id: UUID = UUID(), url: URL?, title: String? = nil, createdAt: Date = Date()) {
    self.id = id
    self.url = Self.storedURL(url)
    self.title = title
    self.createdAt = createdAt
    self.liveState = TabLiveState()
    self.liveState.onReportChange = { [weak self] in self?.touch() }
  }

  /// Session restore fast path: `storedURL` has already been normalized via `Self.storedURL(_:)` off the main actor.
  init(restoring id: UUID, storedURL: URL?, title: String?, createdAt: Date) {
    self.id = id
    self.url = storedURL
    self.title = title
    self.createdAt = createdAt
    self.liveState = TabLiveState()
    self.liveState.onReportChange = { [weak self] in self?.touch() }
  }

  // MARK: Identity
  public nonisolated static func == (lhs: BrowserTab, rhs: BrowserTab) -> Bool { lhs === rhs }
  public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
  public nonisolated var description: String { "Tab(\(id.uuidString.prefix(8)))" }

  // MARK: Change tracking
  private func touch() {
    if let workspace {
      workspace.library?.changeLog.touch(self)
    } else {
      favoriteLibrary?.changeLog.touchFavorite(self)
    }
  }

  // MARK: Derived
  public var childTabs: [BrowserTab] { children }
  public var isSubTab: Bool { parent != nil }
  public var urlString: String { url?.absoluteString ?? "" }
  public var isNewPage: Bool { urlString.hasPrefix(BrowserTab.newPageURLPrefix) }
  /// One of Dew's own pages other than New Page (`DewPage`), drawn natively.
  public var dewPage: DewPage? { DewPage.page(url) }
  /// Drawn by Dew, never loaded in the engine: a New Page or a `DewPage`.
  public var isNativePage: Bool { isNewPage || dewPage != nil }
  /// `dew://recovery-code` (`DewPage.recoveryCode`).
  public var isRecoveryCodePage: Bool { dewPage == .recoveryCode }
  /// A New Page with nothing on it: a Look it up report an earlier build
  /// saved, and its sources (children), make it a page to keep.
  public var isFreshNewPage: Bool { isNewPage && liveState.pageReport == nil && liveState.keptReportJSON == nil && !children.contains { !$0.liveState.pendingDeletion } }
  /// The page is its workspace's main-pane page. Read through `primaryOf` first: a view that asks of a page that isn't
  /// (every sidebar row but one) then depends on that page's own count, not on the workspace's `primaryTab`, so showing
  /// another page (⌘T's bar closing, a switch) redraws only the two rows whose answer changes, not every row the list
  /// holds. The same answer as reading `primaryTab` alone: a page whose count is 0 is no workspace's `primaryTab`.
  /// `DEW_COMMAND_CLOSE_OLD=1`: `primaryTab` is read every time, as before.
  public var isPrimary: Bool {
    if Self.readsPaneSlotsEachTime { return workspace?.primaryTab === self }
    return primaryOf > 0 && workspace?.primaryTab === self
  }
  /// As `isPrimary`, for the side pane (`secondaryOf`, `Workspace.secondaryTab`).
  public var isSecondary: Bool {
    if Self.readsPaneSlotsEachTime { return workspace?.secondaryTab === self }
    return secondaryOf > 0 && workspace?.secondaryTab === self
  }
  /// How many workspaces hold this page as their `primaryTab` / `secondaryTab` (kept by those properties' `didSet`; 0 or
  /// 1, a page being moved between workspaces may briefly count in two). Not saved.
  public internal(set) var primaryOf = 0
  public internal(set) var secondaryOf = 0
  /// `DEW_COMMAND_CLOSE_OLD=1` (read at launch; E2E flips it to compare both in one app): `isPrimary` / `isSecondary`
  /// read the workspace's pane pages every time.
  public static var readsPaneSlotsEachTime = ProcessInfo.processInfo.environment["DEW_COMMAND_CLOSE_OLD"] == "1"
  /// Not while a favorite is shown in its (current) workspace's main pane: the main page is then only pseudo-active.
  public var isActiveInTabList: Bool {
    let library = workspace?.library
    return isActiveInTabList(favoriteOpen: library?.activeFavorite != nil && library?.currentWorkspace === workspace)
  }

  /// `isActiveInTabList` in the window that shows the page's workspace (more windows: each has its own open favorite).
  /// Checks `primaryOf`/`secondaryOf` first so inactive rows don't observe `workspace.liveState.focusedOn` or `favoriteOpen`
  /// on split-screen focus or favorite changes.
  public func isActiveInTabList(favoriteOpen: @autoclosure () -> Bool) -> Bool {
    if !Self.readsPaneSlotsEachTime, primaryOf == 0, secondaryOf == 0 { return false }
    if workspace?.liveState.focusedOn == .secondary { return isSecondary }
    if favoriteOpen() { return false }
    return isPrimary
  }
  public var isPrivate: Bool { workspace?.isPrivate ?? true }
  /// In a private workspace: the page leaves nothing on disk (history, icons). Unlike `isPrivate`, a page without a
  /// workspace (a favorite, a popup) isn't.
  public var isInPrivateWorkspace: Bool { workspace?.isPrivate == true }
  /// The private workspace the page is in, or was in when it last left a list. A closed page (or one being moved) has no
  /// `workspace`, so `isInPrivateWorkspace` is false for it; this keeps it private (Recent Pages, reopening it).
  @ObservationIgnored public internal(set) var privateWorkspaceID: UUID?
  /// Private browsing (nothing of it is tracked): in a private workspace, or out of any list after being in one.
  /// Such a page is never saved, synced, added to history, given to Dew Agent or offered outside private workspaces.
  /// `TabRuntime.isPrivate(_:)` also counts a page whose browser is off the record.
  public var isPrivatePage: Bool { workspace.map(\.isPrivate) ?? (privateWorkspaceID != nil) }

  /// A pinned page, or a favorite (whose `pinnedURL` is its home address), that has left that address.
  public var canGoBackToPinnedURL: Bool {
    guard pinned || isFavorite, let pinnedURL, let url else { return false }
    return !Self.sameAddress(pinnedURL, url)
  }

  /// The same address, whatever place on the page (`#section`) either names.
  public nonisolated static func sameAddress(_ a: URL, _ b: URL) -> Bool {
    if a == b { return true }
    var first = URLComponents(url: a, resolvingAgainstBaseURL: false)
    first?.fragment = ""
    var second = URLComponents(url: b, resolvingAgainstBaseURL: false)
    second?.fragment = ""
    return first == second
  }

  /// `userFacingTitle`: New Page → override → search terms → page title, on one line (`oneLine`).
  public var userFacingTitle: String? {
    guard let title = unflattenedTitle else { return nil }
    let line = Self.oneLine(title)
    return line.isEmpty ? nil : line
  }
  /// A title on one line: each line break (`\n`, `\r`, a vertical tab, a form feed, a line or paragraph separator) and
  /// the spaces around it become one space, with none left at the ends. A page's title, a name given to it or a thread's
  /// can carry them; drawn as they are, they stack the words in lines above and below a one-line row. (The address,
  /// when it's shown instead, keeps them percent-encoded: `AddressHost.oneLine`.)
  public nonisolated static func oneLine(_ text: String) -> String {
    guard text.contains(where: \.isNewline) else { return text }
    return text.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }
  private var unflattenedTitle: String? {
    if isNewPage { return "New Page" }
    // An agent thread's tab is named after its thread (`AgentThread.title`), given as the tab's title.
    if dewPage == .agentThread {
      if let overriddenTitle, !overriddenTitle.isEmpty { return overriddenTitle }
      if let title, !title.isEmpty { return title }
    }
    if let dewPage { return NativePages.title(url) ?? dewPage.title }
    if let overriddenTitle, !overriddenTitle.isEmpty { return overriddenTitle }
    if let terms = SearchTerms.extract(from: url) { return terms }
    if let title, !title.isEmpty { return title }
    return nil
  }
  public var userFacingURLString: String? {
    guard let s = url?.host() ?? url?.absoluteString, !s.isEmpty else { return nil }
    return s
  }
  public var userFacingTitleOrURLString: String? { userFacingTitle ?? userFacingURLString }
  /// The title as drawn in the sidebar's row and the title bar: `userFacingTitle`, except that a local page still titled
  /// as its dev template ("Vite + React + TS", none) reads as its project's name (`TabLiveState.localProjectName`).
  /// Only for drawing: the project's name is the folder's, so it never goes into
  /// anything sent off the Mac (Tidy, Dew Agent, naming), which read `userFacingTitle` / `titleForTabRow`.
  public var drawnTitle: String? {
    if let project = liveState.localProjectName, dewPage == nil, overriddenTitle?.isEmpty ?? true,
       SearchTerms.extract(from: url) == nil, DevServerTitles.isGeneric(title) { return DevServerTitles.drawn(project: project, url: url) }
    return userFacingTitle
  }
  /// `titleForTabRow` as drawn (`drawnTitle`).
  public var drawnRowTitle: String { drawnTitle ?? userFacingURLString ?? "Unnamed page" }
  public var titleForTabRow: String { userFacingTitleOrURLString ?? "Unnamed page" }
  public var titleForWindow: String { userFacingTitleOrURLString ?? "Dew" }
  /// Placeholder of the rename field: the page's own title, else its URL, else "Page title". An empty title
  /// counts as none (a page whose title is "": loading, or a page without a <title>).
  public var renamePlaceholder: String {
    if let title, !title.isEmpty { return title }
    if let s = url?.absoluteString, !s.isEmpty { return s }
    return "Page title"
  }

  /// The page has a document: a browser that isn't freed in place (`TabLiveState.isDiscarded`).
  public var isLoaded: Bool { liveState.hasBrowser && !liveState.isDiscarded }

  /// Dew's own pages (a New Page), drawn natively: never loaded, never sent to the network.
  public nonisolated static let internalScheme = "dew"
  public nonisolated static let newPageURLPrefix = "dew://newpage"
  public nonisolated static let newPageURL = URL(string: "dew://newpage")!

  /// Whether `url` is one of Dew's own pages (`dew://`).
  public nonisolated static func isInternal(_ url: URL?) -> Bool {
    url?.scheme?.lowercased() == internalScheme
  }

  /// A page's address as Dew keeps it: `chrome://extensions…` as `dew://extensions…` (`EnginePages`).
  public nonisolated static func storedURL(_ url: URL?) -> URL? { EnginePages.appURL(url) }

  /// Whether an address is a New Page's (`dew://newpage…`).
  public nonisolated static func isNewPageAddress(_ string: String) -> Bool {
    string.lowercased().hasPrefix(newPageURLPrefix)
  }

  // MARK: Internal (used by Workspace)
  /// Observation notifies on every set; a reorder re-inserts tabs into their own workspace, which re-rendered every
  /// moved row (and everything else reading `workspace`) for nothing.
  func _setWorkspace(_ workspace: Workspace?) {
    if self.workspace !== workspace { self.workspace = workspace }
    // Leaving a list (nil) keeps the last workspace's privacy.
    if let workspace { privateWorkspaceID = workspace.isPrivate ? workspace.id : nil }
  }
}

/// Search-result URL → search terms (for row titles), matching `SearchEngine`'s prefix rule.
public enum SearchTerms {
  /// Prefixes of the supported search engines' result pages (query parameter `q`).
  public static let resultPrefixes: [String] = [
    "https://www.google.com/search?", "https://google.com/search?",
    "https://duckduckgo.com/?", "https://www.bing.com/search?", "https://search.brave.com/search?",
    "https://www.ecosia.org/search?", "https://kagi.com/search?", "https://you.com/search?",
    "https://search.yahoo.com/search?", "https://www.perplexity.ai/search?"
  ]

  public static func extract(from url: URL?) -> String? {
    guard let url else { return nil }
    let s = url.absoluteString
    guard resultPrefixes.contains(where: { s.hasPrefix($0) }) else { return nil }
    guard let encoded = URLComponents(string: s)?.percentEncodedQueryItems?.first(where: { $0.name == "q" })?.value else { return nil }
    return encoded.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
  }
}

public extension Array where Element == BrowserTab {
  /// These pages less those whose parent is among them: a sub-page goes with its parent, and only once. A sub-page whose
  /// parent isn't among them stays, so it's acted on alone. Acting on each in turn (moving one to the split screen sets its
  /// parent to nil) then leaves no sub-page detached, whatever order the selection lists them in.
  @MainActor var selectionRoots: [BrowserTab] { filter { t in t.parent.map { !contains($0) } ?? true } }
}
