import Foundation

/// BrowserTab and workspace mutations with their side effects, around the use cases.
///
/// Every change of an active pointer goes through `setPrimary`/`setSecondary`/`switchWorkspace`, which
/// stamp `lastAccessed`, prune fresh New Pages and close emptied incognito workspaces.
@MainActor
@Observable
public final class BrowserActions {
  @ObservationIgnored public let library: BrowserLibrary
  @ObservationIgnored public let preferences: Preferences
  @ObservationIgnored public let sidePageMemory: WorkspaceSidePageMemory
  /// Re-entrant counter suppressing window-level right-panel callbacks from mutating loose side-page memory during
  /// workspace switches and page-pairing transitions.
  @ObservationIgnored private var suppressSidePageMemorySyncDepth = 0
  /// True while a workspace switch or pairing transition is in flight so right-panel callbacks don't overwrite loose
  /// side-page memory mid-transition.
  public var suppressesSidePageMemorySync: Bool { suppressSidePageMemorySyncDepth > 0 }
  func suppressingSidePageMemorySync<T>(_ body: () -> T) -> T {
    suppressSidePageMemorySyncDepth += 1
    defer { suppressSidePageMemorySyncDepth -= 1 }
    return body()
  }
  @ObservationIgnored public weak var effects: (any ActionEffects)?
  @ObservationIgnored private let fallbackEffects = NoEffects()
  var fx: any ActionEffects {
    let base = effects ?? fallbackEffects
    return undoMuted > 0 ? UndoMutedEffects(base) : base
  }
  /// Inside a move that is one undo step (`undoableMove`, `movePages`, their Undo): the steps it would register go.
  @ObservationIgnored var undoMuted = 0
  /// The last keyboard move's step, which the next one on the same pages may join (`keyboardMove`).
  @ObservationIgnored var moveStep: MoveStep?
  /// Now, for the window keyboard moves join in (`moveMergeWindow`); tests set their own.
  @ObservationIgnored public var clock: () -> Date = Date.init
  /// Where hints get a command's keys (`ShortcutStore.keycaps(for:)`); set by the app's command system.
  @ObservationIgnored public weak var shortcuts: ShortcutStore? {
    didSet { shortcuts?.favoritePlaces = library.favoriteLimit }
  }
  /// Tips: what the person did, said where it succeeded (`HintReporter`; the app's `HintSystem` listens). Shared with the
  /// command environment.
  @ObservationIgnored public var hints = HintReporter()
  /// Externally opened pages already counted toward the Waypoints move tip (moving the same page twice counts once).
  @ObservationIgnored private var countedExternalMoves: Set<UUID> = []
  /// Whether a page of the current run of moves (`movePage`: the first not stacked, the rest stacked on it) opened again.
  @ObservationIgnored var reopenedInMoveRun = false

  /// Recently closed ("limbo") pages that can still be undone, most recent first (command bar "Recent Pages").
  @ObservationIgnored public private(set) var recentlyClosed: [BrowserTab] = [] {
    didSet {
      // A page that left the list (reopened, pushed out past the limit, its private workspace gone) leaves this too.
      guard !closedPageRestores.isEmpty else { return }
      let kept = Set(recentlyClosed.map(\.id))
      closedPageRestores = closedPageRestores.filter { kept.contains($0.key) }
    }
  }
  /// What brings each recently closed page back where it was: its close's own Undo (the page, the subpages that went
  /// with it, its workspace if that is gone since), for a closed page picked from Recent Pages (`restoreClosedPage`).
  @ObservationIgnored private var closedPageRestores: [UUID: ClosedPageRestore] = [:]
  /// (One per close, shared by the page and the subpages that went with it.)
  @MainActor
  private final class ClosedPageRestore {
    /// Not back yet, and still on its side of the private boundary (`canRestore`).
    let allowed: @MainActor () -> Bool
    /// What its close's Undo batch puts back before it (a folder marked as done: `closedPages(_:comeBackAfter:)`).
    var prepare: (@MainActor () -> Void)?
    let undo: @MainActor () -> Void
    init(allowed: @escaping @MainActor () -> Bool, undo: @escaping @MainActor () -> Void) { self.allowed = allowed; self.undo = undo }
  }
  /// One close's Undo runs once: from the Undo stack, or for its page picked from Recent Pages.
  @MainActor
  private final class ClosedPageStep { var done = false }
  /// Incremented each time `sweepPracticePages` / `putAwayPlayground` runs so practice-only close Undos from an ended
  /// tour run never resurrect practice pages into a surviving regular workspace.
  @ObservationIgnored internal var practiceSweepGeneration = 0
  /// How many Undo steps found nothing to show and did nothing: a close's whose page is back already (picked from Recent
  /// Pages since), a closed window's whose workspace is in front already or gone (`registerWindowClosed`), a move's whose
  /// page Dew marked done since or whose tour Playground was put away (`moveTab`). Undo (`undoPassingOver`) and Reopen
  /// closed page pass over them to the step before. `closeUndosRun`: how many closes', moves' and folder moves' Undos did
  /// their work or refused it (Undo and Reopen closed page stop there, whatever else in their batch was passed over).
  @ObservationIgnored public private(set) var undosPassedOver = 0
  @ObservationIgnored public private(set) var closeUndosRun = 0
  /// An Undo step that did its work outside this file (a moved folder put back, `moveFolder`): the press ends with it.
  func noteUndoRan() { closeUndosRun += 1 }
  public static let recentlyClosedLimit = 50
  /// The undo steps Reopen closed page looks for: a page (or a folder with its pages) marked as done, and a
  /// Peek closed (`TabRuntime`), which is a page the person just closed too.
  public static let markedAsDoneTitle = "Marked as done"
  public static let peekClosedTitle = "Peek closed"
  /// Edit ▸ Undo's name for a page marked as done: "Undo Mark as Done".
  public static let markAsDoneMenuName = "Mark as Done"
  public static let closedPageTitles: Set<String> = [markedAsDoneTitle, peekClosedTitle]
  /// The previous change was voluntary (user navigated) → successor after removal is next/previous;
  /// otherwise last-accessed. (Was the static `Workspace.voluntaryChange`.)
  @ObservationIgnored public var voluntaryChange = true
  /// Set while Organize closes pages in Quick: its sheet is over Quick and nothing it does changes what the window shows,
  /// so Quick emptied by it stays shown (`leaveEmptiedQuick`).
  @ObservationIgnored public var keepsQuickShown = false
  /// ⌥[ / ⌥] is switching pages: nothing is stamped meanwhile.
  @ObservationIgnored private var steppingLastAccessed = false
  /// A loose side page `goToTab` asked for in another workspace: the switch leaves Side on it, as in its own workspace,
  /// even beside a main page with a pair (`switchWorkspace`).
  @ObservationIgnored private var sideAskedFor: BrowserTab?
  /// The page ⌥[ / ⌥] last went to, and its stamp, until another page is used.
  @ObservationIgnored private var lastAccessedCursor: (tab: UUID, stamp: Date)?
  @ObservationIgnored private var lastCreated: (tab: BrowserTab, by: BrowserTab)?
  /// Incognito workspaces that held a real page (so emptying one that never did closes it silently, without undo).
  @ObservationIgnored private var everNavigated: Set<UUID> = []
  /// Dew Agent magic rename hooks (set by the app): a page was pinned; a workspace was
  /// edited (an emoji is picked for a titled workspace without an icon).
  @ObservationIgnored public var onTabPinned: (@MainActor (BrowserTab) -> Void)?
  /// A workspace made for pages that had nowhere else (a drop on "+", Move › Create new workspace): Dew Agent names it from
  /// them when Names is on (`createWorkspace(movingIn:)`).
  @ObservationIgnored public var onWorkspaceMadeForPages: (@MainActor (Workspace) -> Void)?
  @ObservationIgnored public var onWorkspaceEdited: (@MainActor (Workspace) -> Void)?
  /// A workspace created to be named got its first name (`WorkspaceLiveState.awaitsFirstName`): the app opens Lazy
  /// Search in it.
  @ObservationIgnored public var onNamedAfterCreating: (@MainActor (Workspace) -> Void)?
  /// The pages of a workspace that just turned incognito (`pagesTurnedPrivate`): the Dew Agent chat drops their reads.
  @ObservationIgnored public var onPagesTurnedPrivate: (@MainActor ([BrowserTab]) -> Void)?
  /// A workspace that just turned incognito: its Dew Agent chat's run stops, pages or none (nothing more of it goes out).
  @ObservationIgnored public var onWorkspaceTurnedPrivate: (@MainActor (Workspace) -> Void)?
  /// Agents' threads about to be archived or deleted (`archiveAgentThreads`, `deleteAgentThread`): their runs stop and
  /// their cards are answered as refused first. Set by the Dew Agent chat, which runs them.
  @ObservationIgnored public var onAgentThreadsStopping: (@MainActor ([UUID]) -> Void)?
  /// A thread whose saved record looks empty but whose chat is live in memory (a first question still on its way, a setup
  /// running in it, words not saved yet): archived, never thrown away as empty (`archiveAgentThreads`). Set by the Dew Agent
  /// chat, which holds them.
  @ObservationIgnored public var agentThreadIsLive: (@MainActor (UUID) -> Bool)?
  /// The clock Agents' archive reads: the 7-day sweep, and the times
  /// archiving, bringing back and using a thread stamp. E2E sets it days ahead.
  @ObservationIgnored public var agentClock: @MainActor () -> Date = { Date() }

  public init(library: BrowserLibrary, preferences: Preferences, effects: (any ActionEffects)? = nil,
              sidePageMemory: WorkspaceSidePageMemory = WorkspaceSidePageMemory()) {
    self.library = library
    self.preferences = preferences
    self.effects = effects
    self.sidePageMemory = sidePageMemory
    // A page refiled in Agents opens again in its new thread's sign-ins.
    library.onAgentPagesRefiled = { [weak self] pages in _ = self?.fx.reopenInWorkspaceProfile(pages) }
    // "Favorite rows" is a preference; how many favorites a set takes is the library's (`favoriteLimit`).
    library.favoriteRowsSetting = { [weak preferences] in preferences?.favoriteRows ?? BrowserLibrary.defaultFavoriteRows }
    // Go to favorite past the rows binds no key (`ShortcutStore.favoritePlaces`).
    preferences.onFavoriteRowsChange = { [weak self] in
      guard let self else { return }
      self.shortcuts?.favoritePlaces = self.library.favoriteLimit
    }
  }

  /// Whether `workspace`'s current main page is showing its attached side page (`attachedSide(of:)`).
  public func isShowingAttachedPair(_ workspace: Workspace) -> Bool {
    guard !workspace.isAgents, let primary = workspace.primaryTab,
          let attached = workspace.attachedSide(of: primary) else { return false }
    return workspace.secondaryTab === attached
  }

  /// Whether the right panel stays on a non-split view when entering `workspace`: the Agents hub has no Ask Dew
  /// quick-access panel, so an open Ask Dew panel closes on entry rather than blocking the hub's side page.
  private func rightPanelStaysNonSplit(entering workspace: Workspace) -> Bool {
    if fx.isRightPanelModal { return true }
    guard let shown = fx.rightPanelShown, shown.showing else { return false }
    if workspace.isAgents, shown.view == .assistant { return false }
    return shown.view != .sideWebView && shown.view != .home
  }

  /// The right panel is open (or opening) on a side page, not a drag-to-split hover preview.
  private var isSplitScreenShowingSidePage: Bool {
    if fx.isRightPanelHoverPreview { return false }
    if let shown = fx.rightPanelShown { return shown.showing && shown.view == .sideWebView }
    return fx.isSplitScreenOpen
  }

  /// The right panel is open (or opening) on a side page or the empty split-screen home.
  private var isSplitOrHomeOpen: Bool {
    if fx.isRightPanelHoverPreview { return false }
    if let shown = fx.rightPanelShown { return shown.showing && (shown.view == .sideWebView || shown.view == .home) }
    return fx.isSplitScreenOpen
  }

  public var currentWorkspace: Workspace? { library.currentWorkspace }

  // MARK: - Active pointers

  /// Sets the workspace's main-pane page. Its attached side page comes with it (`followPair`), unless `followsPair` is
  /// false (an Undo putting the panes back as they were).
  public func setPrimary(_ tab: BrowserTab?, in workspace: Workspace, followsPair: Bool = true) {
    let previous = workspace.primaryTab
    guard previous !== tab else { return }
    workspace.primaryTab = tab
    // (A New Page keeps it: given up unused, the pane shows no page again, and ↓ / ↑ still go on from there.)
    if let tab, !tab.isFreshNewPage { workspace.liveState.unloadedMain = nil }
    if followsPair { followPair(from: previous, to: tab, in: workspace) }
    voluntaryChange = true
    // A blank New Page isn't a page used yet: showing it leaves a ⌥[ walk as it is (Esc, and ⌥] goes forward again).
    // Its first address settles the walk (`TabRuntime.navigate`).
    if let tab { noteAccessed(tab, settlesWalk: !tab.isFreshNewPage) }
    if let previous, previous.isFreshNewPage, previous.workspace === workspace { pruneFreshNewPage(previous) }
    if let tab, workspace === library.currentWorkspace { fx.didActivate(tab) }
  }

  /// Sets the workspace's side-pane page.
  public func setSecondary(_ tab: BrowserTab?, in workspace: Workspace) {
    let previous = workspace.secondaryTab
    guard previous !== tab else { return }
    workspace.secondaryTab = tab
    if let tab, !tab.isFreshNewPage { workspace.liveState.unloadedSide = nil }
    voluntaryChange = true
    if let tab, tab.displayInSideView, workspace.attachedMain(of: tab) == nil { workspace.liveState.lastLooseSide = tab }
    if let tab { noteAccessed(tab, settlesWalk: !tab.isFreshNewPage) }
    if tab == nil, workspace === library.currentWorkspace { fx.showSideHome() }
    if let previous, previous.isFreshNewPage, previous.workspace === workspace { pruneFreshNewPage(previous) }
    if let tab, workspace === library.currentWorkspace { fx.didActivate(tab) }
  }

  /// A fresh New Page left behind goes, without a word and without an Undo, one in a pinned folder too: a New Page
  /// isn't pinned (`PinnedSection.canPin`), and it never had an address to keep.
  private func pruneFreshNewPage(_ tab: BrowserTab) {
    removingTab(tab, userInitiated: false, canUndo: false)
  }

  /// Esc on a New Page's command bar: the unused page goes as one left behind does, shown or not, and its pane goes back
  /// to what it showed before (`goToSubsequentTabAfterRemoving`). Not through `removeTab`, which keeps one made in a
  /// pinned folder and puts up "It's pinned!". In Quick: with pages left, the window stays in
  /// Quick on the page it showed before the New Page (`pageBefore`); emptied, Quick closes back where the window came
  /// from (`leaveEmptiedQuick`, run by the prune, the one way back), and when Q (or the tile) was pressed in another
  /// window still showing that workspace, that window comes forward again (`returnFromQuick`). A window closed or moved
  /// on since: nothing more.
  public func discardNewPage(_ tab: BrowserTab) {
    guard tab.isFreshNewPage else { return }
    let quick = tab.workspace?.isQuick == true ? tab.workspace : nil
    let quickSource = quick != nil ? tab.liveState.quickSource : nil
    pruneFreshNewPage(tab)
    // Only an unused New Page left (the Side one, its Esc next in the same cancel): it carries the way back.
    if let quick, let quickSource, !quick.tabs.isEmpty, quick.tabs.allSatisfy(\.isFreshNewPage),
       let left = quick.tabs.first(where: { $0.liveState.quickSource == nil }) {
      left.liveState.quickSource = quickSource
    }
    guard let quick, quick.tabs.isEmpty, let quickSource, let back = quickSource.workspace, back !== quick,
          back.archivedTimestamp == nil, library.workspaces.contains(back), library.isShownInOtherWindow(back)
    else { return }
    returnFromQuick(to: quickSource)
  }

  /// A page picked into Side from the command bar of a New Page in Main (Q's, ⌘T's; ⇧⏎, a copy by ⌘⇧⏎): that New Page
  /// goes, unused, as Esc's would, and Main goes back to the page it showed before, in Quick or not: a duplicate into
  /// Side mustn't leave an unused New Page in Main. The keyboard stays on the Side page. Only when the pick put another
  /// page in Side
  /// (`sideBefore` is what the split screen showed as the bar opened, nil while it was closed): a ⇧ command row with
  /// Side already in front changes nothing.
  /// With no other Main page of that workspace to show (as Esc's successor), the New Page stays: an empty pane is no
  /// better.
  public func dropNewPageAfterSidePick(_ tab: BrowserTab, sideBefore: UUID?) {
    guard tab.isFreshNewPage, !tab.displayInSideView, let workspace = tab.workspace, workspace.primaryTab === tab,
          workspace.liveState.focusedOn == .secondary, let side = workspace.secondaryTab, side.id != sideBefore,
          !side.isFreshNewPage else { return }
    let mainLeft = navigationList(workspace, primary: true)
      .contains { $0 !== tab && !$0.isFreshNewPage && !$0.liveState.pendingDeletion }
    guard mainLeft || pageBefore(tab, in: workspace) != nil else { return }
    pruneFreshNewPage(tab)
    if workspace.secondaryTab === side { workspace.liveState.focusedOn = .secondary }
  }

  private func switchWorkspace(to workspace: Workspace) {
    let previous = library.currentWorkspace
    guard previous !== workspace else { return }
    suppressingSidePageMemorySync {
      // Shown in another window: that window comes forward with it (`BrowserLibrary.windowStateDidChange`), and the one
      // the switch came from keeps its workspace and favorite as they are.
      let leavesPrevious = !library.isShownInOtherWindow(workspace)
      // Capture the departing workspace's right-panel state before `library.currentWorkspace` changes.
      let leftPair = previous.map { isShowingAttachedPair($0) } ?? false
      let previousPanelWasSplit = leavesPrevious && isSplitScreenShowingSidePage
      let previousPanelWasNonSplit = leavesPrevious && (previous.map { rightPanelStaysNonSplit(entering: $0) } ?? false)
      // To Quick from what this window showed: closing Quick's last page comes back here (`leaveEmptiedQuick`).
      if leavesPrevious, workspace.isQuick, let previous {
        workspace.liveState.cameFrom = .init(workspace: previous, favorite: library.activeFavorite)
      }
      if leavesPrevious { library.activeFavorite = nil }
      library.currentWorkspace = workspace
      voluntaryChange = true
      if !steppingLastAccessed { workspace.liveState.lastAccessed = Date() }
      if let primary = workspace.primaryTab { noteAccessed(primary, settlesWalk: !primary.isFreshNewPage) }
      if leavesPrevious, let previous {
        windowDidLeave(previous)
        // Remember whether the departing workspace had its loose side page open; pairs and non-split panels leave its
        // loose side-page memory untouched. When "Remember Side Page per workspace" is off, switching away collapses
        // the loose side page so the departing workspace does not stay remembered as open if the setting is later turned on.
        if !leftPair, !previousPanelWasNonSplit {
          sidePageMemory.setOpen(
            preferences.rememberSidePagePerWorkspace && previousPanelWasSplit && previous.secondaryTab != nil,
            for: previous
          )
        }
      }
      if leavesPrevious { fx.willSwitchWorkspace(from: previous, to: workspace) }
      // The page shown there brings its pair, or Side lets go of another page's (`followPair`), as within a workspace: a
      // page opened there from another workspace was set while the window didn't show it. Before the window shows the
      // workspace's panes (`didSwitchWorkspace`), so an attached page never shows beside another page, even for a moment.
      if leavesPrevious, sideAskedFor != nil && workspace.secondaryTab === sideAskedFor {
        if workspace.primaryTab.flatMap({ workspace.attachedSide(of: $0) }) == nil {
          // Side kept on the page asked for: a main page with no pair keeps no panel to give back (`beforePair`).
          workspace.liveState.beforePair = nil
        }
        sidePageMemory.setOpen(true, for: workspace)
        fx.setSplitScreen(open: true)
      } else if leavesPrevious {
        followPair(from: nil, to: workspace.primaryTab, in: workspace)
        let paired = !workspace.isAgents && workspace.primaryTab.flatMap { workspace.attachedSide(of: $0) } != nil
        if !paired {
          let wantsSideOpen = preferences.rememberSidePagePerWorkspace
            && workspace.secondaryTab != nil
            && sidePageMemory.isOpen(workspace)
          if rightPanelStaysNonSplit(entering: workspace) {
            fx.updateExtensionSidePanelReturn(wantsSideOpen: wantsSideOpen)
          } else if wantsSideOpen {
            if !isSplitScreenShowingSidePage { fx.setSplitScreen(open: true) }
          } else {
            if workspace.secondaryTab == nil || !preferences.rememberSidePagePerWorkspace {
              sidePageMemory.setOpen(false, for: workspace)
            }
            let closingAssistantInAgents = workspace.isAgents && fx.rightPanelShown.map { $0.showing && $0.view == .assistant } == true
            if isSplitOrHomeOpen || closingAssistantInAgents || (workspace.secondaryTab == nil && fx.rightPanelShown == nil) {
              fx.setSplitScreen(open: false)
            }
          }
        }
      }
      fx.didSwitchWorkspace(from: previous, to: workspace)
      if let active = workspace.activeTab { fx.didActivate(active) }
    }
  }

  /// A window stopped showing `workspace` (switched away, or closed): its fresh New Pages go, and an emptied incognito
  /// workspace closes.
  public func windowDidLeave(_ workspace: Workspace) {
    if workspace.isAgents { workspace.liveState.hubLeftAt = clock() }
    let freshPages = workspace.tabs.filter(\.isFreshNewPage)
    for page in freshPages { pruneFreshNewPage(page) }
    checkToClosePrivateWorkspace(workspace)
  }

  /// Closes an emptied incognito workspace that closes when empty (closing its last page ends it),
  /// silently if it never held a real page.
  func checkToClosePrivateWorkspace(_ workspace: Workspace) {
    guard workspace.closesWhenEmpty, workspace.isPrivate, workspace.tabs.isEmpty, library.workspaces.contains(workspace) else { return }
    deleteWorkspace(workspace, undoable: everNavigated.contains(workspace.id), userInitiated: false)
  }

  /// A browser window showing `workspace` closed while another stays open (⌘W, ⇧⌘W, its close light: the app's
  /// `BrowserWindows.shouldClose`): Undo shows the workspace in a window again, at `frame` (`ActionEffects.showWindow`),
  /// unless it's been deleted or archived since. A step of its own; no toast: the window going is what shows it. With the
  /// workspace in the window Undo is pressed in, or gone, it has nothing to show: passed over.
  public func registerWindowClosed(on workspace: Workspace, frame: CGRect?) {
    let id = workspace.id
    let undo: @MainActor () -> Void = { [weak self] in
      guard let self else { return }
      guard let workspace = self.library.workspaces.first(where: { $0.id == id }),
            self.library.currentWorkspace !== workspace else { self.undosPassedOver += 1; return }
      self.effects?.showWindow(on: workspace, frame: frame)
    }
    // Edit ▸ Undo says plain "Undo": passed over, the same Undo takes back the step before (a page's close).
    effects?.registerUndo(title: "Window closed", menuName: nil, stack: false, scope: UndoScope(workspaces: [id]),
                          undo: undo, cleanup: nil)
  }

  /// Undo (⌘Z / z): `undoOnce` undoes the top step (and those stacked under it); while what it undid was passed over
  /// (`undosPassedOver`), the step before goes too. A turn that brought a page back ends it, whatever else in its batch
  /// was passed over (as Reopen closed page's). Each turn takes at least one step off, so it ends with the stack. The titles undone,
  /// for their toasts.
  public func undoPassingOver(_ undoOnce: () -> String?) -> [String] {
    var titles: [String] = []
    while true {
      let passedOver = undosPassedOver, run = closeUndosRun
      guard let title = undoOnce() else { return titles }
      titles.append(title)
      if undosPassedOver == passedOver || closeUndosRun != run { return titles }
    }
  }

  /// Quick's last page closed while this window shows it: Quick "closes", it stays in the bottom bar,
  /// grayed, and the window goes back to where it was before Quick, that workspace with its page and the favorite open over
  /// it. Gone, archived or shown in another window since: the workspace used last in this window. Undo of the close
  /// brings the page back in Quick and goes there again. Organize's closes leave Quick shown (`keepsQuickShown`).
  public func leaveEmptiedQuick(_ quick: Workspace) {
    guard quick.isQuick, quick.tabs.isEmpty, !keepsQuickShown, library.currentWorkspace === quick else { return }
    let source = quick.liveState.cameFrom
    quick.liveState.cameFrom = nil
    if let source, let back = source.workspace, back !== quick, back.archivedTimestamp == nil,
       library.workspaces.contains(back), !library.isShownInOtherWindow(back) {
      returnFromQuick(to: source)
    } else {
      goToLastAccessedWorkspace()
    }
  }

  /// Call when a tab in `workspace` navigated to a real page: an incognito workspace emptied after that closes with Undo.
  public func noteNavigation(in workspace: Workspace) {
    everNavigated.insert(workspace.id)
  }

  // MARK: - Navigation between tabs

  /// - Parameter inItsWindow: the page's own ask (`TabRuntime.pageAskedToBeShown`): with its workspace in another window,
  ///   it's that window's page, the window left where it is, not made the active one (the host shows it there).
  public func goToTab(_ tab: BrowserTab, userInitiated: Bool = true, inItsWindow: Bool = false) {
    if tab.isFavorite { goToFavorite(tab); return }
    guard let workspace = tab.workspace else { return }
    let elsewhere = inItsWindow && library.isShownInOtherWindow(workspace)
    // Shown in another window: it comes forward first, so the page (and a split screen it opens) shows there.
    if library.isShownInOtherWindow(workspace), !elsewhere { goToWorkspace(workspace, userInitiated: false) }
    // A fresh New Page brought forward (⌘T finding one that isn't shown): it goes back here if it leaves unused.
    if tab.isFreshNewPage { rememberShownBefore(tab, in: workspace, inSide: tab.displayInSideView) }
    if !tab.displayInSideView, library.activeFavorite != nil, workspace === library.currentWorkspace {
      endFavoriteForMainPage(in: workspace)
      if tab.isPrimary {
        workspace.liveState.focusedOn = .primary
        fx.didActivate(tab)
        return
      }
    }
    guard workspace !== library.currentWorkspace || !tab.isActiveInTabList else {
      if tab.displayInSideView {
        if workspace.attachedMain(of: tab) == nil { sidePageMemory.setOpen(true, for: workspace) }
        fx.setSplitScreen(open: true)
      }
      return
    }
    let sameWorkspace = workspace === library.currentWorkspace
    let wasTarget = tab.displayInSideView ? workspace.secondaryTab === tab : workspace.primaryTab === tab
    if !tab.displayInSideView {
      if tab.parent?.collapseChildren == true { tab.parent?.collapseChildren = false }
      workspace.liveState.focusedOn = .primary
      setPrimary(tab, in: workspace)
    } else {
      // An attached side page brings its main page (which brings it beside).
      if let main = workspace.attachedMain(of: tab), workspace.primaryTab !== main {
        setPrimary(main, in: workspace)
      }
      workspace.liveState.focusedOn = .secondary
      setSecondary(tab, in: workspace)
      if sameWorkspace {
        if workspace.attachedMain(of: tab) == nil { sidePageMemory.setOpen(true, for: workspace) }
        fx.setSplitScreen(open: true)
      }
    }
    if elsewhere { return }
    if !sameWorkspace {
      sideAskedFor = tab.displayInSideView && workspace.attachedMain(of: tab) == nil ? tab : nil
      goToWorkspace(workspace, userInitiated: false)
      sideAskedFor = nil
    } else if wasTarget {
      // setPrimary / setSecondary already called fx.didActivate(tab) when the pane pointer changed; avoid firing twice.
      fx.didActivate(tab)
    }
  }

  /// The pages ↑ / ↓ walk, as the list shows them: a closed folder's (or divider's) pages are skipped, but the page shown.
  private func navigationList(_ workspace: Workspace, primary: Bool) -> [BrowserTab] {
    guard primary else { return workspace.secondaryTabs }
    let main = workspace.folders.isEmpty ? workspace.primaryTabs : FolderLayout.shownOrder(of: workspace, keeping: workspace.primaryTab)
    return main
  }

  /// Where ↓ / ↑ step from: the pane's page, or with none, the page last unloaded from it by hand (`unloadByHand`), so
  /// they go on from its place. Neither: the list's ends.
  private func steppingSource(in workspace: Workspace, primary: Bool) -> BrowserTab? {
    primary ? workspace.primaryTab ?? workspace.liveState.unloadedMain : workspace.secondaryTab ?? workspace.liveState.unloadedSide
  }

  /// ↓ / j. Wraps; skips collapsed children.
  public func goToNextTab(in workspace: Workspace? = nil, primary: Bool = true, userInitiated: Bool = true) {
    guard let workspace = workspace ?? library.currentWorkspace else { return }
    // The hub's keys go through its rows, chats and pages.
    if workspace.isAgents, userInitiated { return stepThroughHub(workspace, forward: true) }
    let tabList = navigationList(workspace, primary: primary)
    guard !tabList.isEmpty else { return }
    let sourceTab = steppingSource(in: workspace, primary: primary)
    var newIndex: Int
    if let tab = sourceTab, let oldIndex = tabList.firstIndex(of: tab) {
      newIndex = (oldIndex + 1) % tabList.count
      let children = tab.childTabs.filter { tabList.contains($0) }
      if !children.isEmpty && tab.collapseChildren {
        newIndex = (oldIndex + children.count + 1) % tabList.count
      }
    } else {
      newIndex = 0
    }
    let destination = tabList[newIndex]
    if primary && userInitiated { endFavoriteForMainPage(in: workspace) }
    if primary { setPrimary(destination, in: workspace) } else { setSecondary(destination, in: workspace) }
  }

  /// ↑ / k.
  public func goToPreviousTab(in workspace: Workspace? = nil, primary: Bool = true, userInitiated: Bool = true) {
    guard let workspace = workspace ?? library.currentWorkspace else { return }
    if workspace.isAgents, userInitiated { return stepThroughHub(workspace, forward: false) }
    let tabList = navigationList(workspace, primary: primary)
    guard !tabList.isEmpty else { return }
    let sourceTab = steppingSource(in: workspace, primary: primary)
    var newIndex: Int
    if let tab = sourceTab, let oldIndex = tabList.firstIndex(of: tab) {
      newIndex = (oldIndex - 1 + tabList.count) % tabList.count
      if let parent = tabList[newIndex].parent, parent.collapseChildren, let parentIndex = tabList.firstIndex(of: parent) {
        newIndex = parentIndex
      }
    } else {
      newIndex = tabList.count - 1
    }
    let destination = tabList[newIndex]
    if primary && userInitiated { endFavoriteForMainPage(in: workspace) }
    if primary { setPrimary(destination, in: workspace) } else { setSecondary(destination, in: workspace) }
  }

  public func goToLastAccessedTab(from sourceTab: BrowserTab) {
    let last = library.allTabs.filter { $0 != sourceTab && $0.lastAccessed != nil && !$0.liveState.pendingDeletion }
      .max { $0.lastAccessed! < $1.lastAccessed! }
    if let last {
      goToTab(last, userInitiated: false)
    } else {
      goToPreviousTab(primary: sourceTab.isPrimary, userInitiated: false)
    }
  }

  /// ⌥[ : previous in the last-accessed history (across workspaces unless `inWorkspace`).
  public func goToPreviousLastAccessedTab(from sourceTab: BrowserTab, inWorkspace: Bool = false) {
    // A blank New Page shown during a walk has no stamp (it didn't settle the walk, `setPrimary`): it stands just after
    // the page the walk had reached, so ⌥[ goes back to that page, and ⌥] on from it.
    if sourceTab.lastAccessed == nil, let cursor = lastAccessedCursor,
       let reached = library.allTabs.first(where: { $0.id == cursor.tab }), reached != sourceTab,
       !inWorkspace || reached.workspace === sourceTab.workspace {
      return stepLastAccessed(to: reached)
    }
    let candidate = library.allTabs
      .filter { !inWorkspace || $0.workspace === sourceTab.workspace }
      .filter { $0 != sourceTab && $0.lastAccessed != nil && $0.lastAccessed! < (sourceTab.lastAccessed ?? .distantFuture) }
      .max { $0.lastAccessed! < $1.lastAccessed! }
    if let candidate { stepLastAccessed(to: candidate) }
  }

  /// ⌥] : next in the last-accessed history.
  public func goToNextLastAccessedTab(from sourceTab: BrowserTab, inWorkspace: Bool = false) {
    let candidate = library.allTabs
      .filter { !inWorkspace || $0.workspace === sourceTab.workspace }
      .filter { $0 != sourceTab && $0.lastAccessed != nil
        && $0.lastAccessed! > (sourceTab.lastAccessed ?? lastAccessedCursor?.stamp ?? .distantFuture) }
      .min { $0.lastAccessed! < $1.lastAccessed! }
    if let candidate { stepLastAccessed(to: candidate) }
  }

  /// Walking the history doesn't re-order it: the page keeps its stamp, so the next ⌥[ goes further back and ⌥] comes
  /// forward again. The walk settles once another page is used (`noteAccessed`).
  private func stepLastAccessed(to tab: BrowserTab) {
    guard let stamp = tab.lastAccessed else { return }
    steppingLastAccessed = true
    defer { steppingLastAccessed = false }
    lastAccessedCursor = (tab.id, stamp)
    goToTab(tab, userInitiated: false)
    // Back on the newest page (⌥] all the way): nothing newer to drop, so the walk is over.
    if !library.allTabs.contains(where: { $0.lastAccessed.map { $0 > stamp } ?? false }) { lastAccessedCursor = nil }
  }

  /// `tab` was shown or used: it becomes the newest page of the last-accessed history (⌥[ / ⌥], Recent Pages). While
  /// ⌥[ / ⌥] walk the history nothing is stamped, and the page they reached stays where it is however often it's shown
  /// again. Switching to another page settles the walk: the pages walked
  /// back over leave the history, like a browser's forward pages, and that page is stamped after the one the walk
  /// stopped on. Only showing one (`settlesWalk` false: the active page's activation) leaves the walk as it is, as
  /// focus alone never stamps: another window's refresh while the walk brings its window forward, the other pane's
  /// focus.
  public func noteAccessed(_ tab: BrowserTab, settlesWalk: Bool = true) {
    guard !steppingLastAccessed else { return }
    if let cursor = lastAccessedCursor {
      guard cursor.tab != tab.id, settlesWalk else { return }
      lastAccessedCursor = nil
      for other in library.allTabs where other.lastAccessed.map({ $0 > cursor.stamp }) ?? false { other.lastAccessed = nil }
    }
    tab.lastAccessed = Date()
  }

  /// A blank New Page shown during a ⌥[ walk got its first address: that's when it's used, so the walk settles and the
  /// page is the newest, as for any page gone to. With no walk going on it was stamped as it was shown, and nothing
  /// changes; nor for a page of a workspace the window doesn't show (`dew navigate`, a script).
  public func newPageGotItsAddress(_ tab: BrowserTab) {
    // Used: Esc no longer leaves Quick for where Q was pressed.
    tab.liveState.quickSource = nil
    guard lastAccessedCursor != nil, tab.workspace === library.currentWorkspace else { return }
    noteAccessed(tab)
  }

  /// Why a page leaves its pane: marked as done, or moved. A move `follows` the page to its new workspace after a change
  /// the person didn't make; one that doesn't (a page leaving with the page moved or its folder) always gives the pane
  /// to the nearest page, an unused New Page shown left behind as it does (it doesn't go with a folder). In place
  /// (`moveInPlace`, the Workspaces sheet) the pane always goes to the nearest page too, and the page shown goes with
  /// the move.
  public enum RemoveAction: Equatable { case remove, move(follows: Bool), moveInPlace }

  /// The page marking the shown `tab` as done would show in its pane, read without changing anything: what
  /// `goToSubsequentTabAfterRemoving` picks once the subpages going with it have left (`nearestPage`; or the page used
  /// last, after a change the person didn't make).
  /// `TabRuntime` loads it ahead, so it isn't a blank page while it loads from nothing.
  /// Nil for a page not shown, an unused New Page (it goes back to the page shown before it, which was just on screen),
  /// a pinned page and the Agents hub's pages (closing one archives its thread).
  public func pageAfterClosing(_ tab: BrowserTab) -> BrowserTab? {
    // A pinned page isn't marked as done without asking (`removeTab`): nothing follows it.
    guard let workspace = tab.workspace, !workspace.isAgents, !tab.liveState.pendingDeletion, !tab.isFreshNewPage, !tab.pinned else { return nil }
    let primary = !tab.displayInSideView
    guard tab === (primary ? workspace.primaryTab : workspace.secondaryTab) else { return nil }
    // The side page of a pair leaves Side to nothing (`goToSubsequentTabAfterRemoving`'s `leavesShownPair`).
    if !primary, workspace.attachedMain(of: tab) != nil { return nil }
    // Its unpinned subpages in its own section go with it (`removingTab`); the others only leave its family.
    let leaving = Set(tab.childTabs.filter { $0.displayInSideView == tab.displayInSideView && !$0.pinned }.map(\.id))
    guard voluntaryChange || workspace.isQuick else {
      return library.allTabs.filter { $0 != tab && !leaving.contains($0.id) && $0.lastAccessed != nil && !$0.liveState.pendingDeletion }
        .max { $0.lastAccessed! < $1.lastAccessed! }
    }
    return nearestPage(to: tab, leaving: { leaving.contains($0.id) }, in: workspace, primary: primary)
  }

  /// Case 3 of one rule for the pane a page leaves (`nearestPage`): with no other page in sight, a page a closed folder or
  /// divider hides takes the pane (true), or the pane is left empty (false).
  static let hiddenPageTakesPane = false

  /// The page a pane showing `shown` goes to as `shown` leaves it, with the pages `leaving` says go too: the one rule for
  /// marking a page as done, moving it (to another workspace, in place, with its folder) and sending it to the other
  /// section (⇧→ / ⇧←). A subpage whose page stays keeps to its family: the next subpage, else the one before or its
  /// page. Any other page: the next page in the order the list shows, else the one before. Not one a closed folder or
  /// divider hides while one in sight is left (`hiddenPageTakesPane`), nor a subpage a collapsed page hides (but the
  /// shown subpage's siblings), a page leaving or one already marked as done; nil when none is left. Read before the
  /// pages leave.
  func nearestPage(to shown: BrowserTab, leaving: (BrowserTab) -> Bool, in workspace: Workspace, primary: Bool) -> BrowserTab? {
    var lists = [navigationList(workspace, primary: primary)]
    if primary, Self.hiddenPageTakesPane, !workspace.folders.isEmpty { lists.append(FolderLayout.shownOrder(of: workspace, hidden: false)) }
    for list in lists {
      // (The shown subpage's own family counts as open: its page opens as it goes, `removingTab`, `toggleTabInSideView`.)
      let list = list.filter {
        $0 === shown || (!leaving($0) && !$0.liveState.pendingDeletion
                         && ($0.parent?.collapseChildren != true || ($0.parent === shown.parent && shown.parent != nil)))
      }
      guard let at = list.firstIndex(of: shown) else { continue }
      let after = list.dropFirst(at + 1).first, before = list.prefix(at).last
      if let parent = shown.parent, !leaving(parent) {
        if let after, after.parent === parent { return after }
        if let before, before === parent || before.parent === parent { return before }
      }
      if let next = after ?? before { return next }
    }
    return nil
  }

  /// Picks the successor before `tab` leaves its pane, `leaving` with it (`nearestPage`). Returns a continuation for moves.
  @discardableResult
  public func goToSubsequentTabAfterRemoving(_ tab: BrowserTab, action: RemoveAction,
                                             leaving: [BrowserTab] = []) -> (@MainActor () -> Void)? {
    guard let workspace = tab.workspace else { return nil }
    var continuation: (@MainActor () -> Void)?
    let primary = !tab.displayInSideView
    // An unused New Page goes back to what its pane showed before it; what it kept is read before the pane changes
    // (the page taking the pane prunes the New Page left behind).
    let unusedNewPage = action == .remove && tab.isFreshNewPage
    let favoriteBefore = unusedNewPage ? tab.liveState.favoriteBeforeNewPage : nil
    let focusBefore = unusedNewPage ? tab.liveState.focusBeforeNewPage : nil
    // Given up during a ⌥[ walk: going back to what was shown isn't a use of it either. Nothing is stamped, so the
    // walk goes on from where it was (⌥] forward again), whichever pane the New Page was in.
    let keepsWalk = unusedNewPage && lastAccessedCursor != nil && !steppingLastAccessed
    if keepsWalk { steppingLastAccessed = true }
    defer { if keepsWalk { steppingLastAccessed = false } }
    // The right panel goes back as it was only while the Side New Page still has it: the window shows its workspace and
    // the panel is still out on the split screen. On something else since (the person's choice, Dew Agent's), it's left as
    // it is: not put back, and not closed with the pane's last page either.
    let splitScreen = RightPanelShown(showing: true, view: .sideWebView)
    let panelNow = unusedNewPage && !primary && workspace === library.currentWorkspace ? fx.rightPanelShown : nil
    var panelBefore = panelNow == splitScreen ? tab.liveState.panelBeforeNewPage : nil
    let panelTakenSince = panelNow != nil && panelNow != splitScreen
    // The side page of the pair shown leaving it: no loose side page takes its place beside the main page, and the split
    // screen closes, as when leaving a pair (`letGoOfAttached`), or a panel the pair took goes back.
    let leavesShownPair = !primary && tab === workspace.secondaryTab && workspace.attachedMain(of: tab) != nil
    if leavesShownPair, action != .move(follows: true) || voluntaryChange {
      if let before = workspace.liveState.beforePair?.panel, before.showing, before.view != .sideWebView,
         before.view != .home, workspace === library.currentWorkspace { panelBefore = before }
      workspace.liveState.beforePair = nil
      if workspace.liveState.focusedOn == .secondary { workspace.liveState.focusedOn = .primary }
    } else if unusedNewPage, tab.liveState.paneShowedNothingBefore {
      // Its pane showed no page before it: it shows none again (below), and nothing loads in its place.
    } else if unusedNewPage, let before = pageBefore(tab, in: workspace) {
      if primary { setPrimary(before, in: workspace) } else { setSecondary(before, in: workspace) }
    } else if voluntaryChange || unusedNewPage || (workspace.isQuick && action == .remove) || action == .move(follows: false)
                || action == .moveInPlace {
      // (An unused New Page with nothing to go back to stays in its list: never the page used last anywhere, which
      // can be another workspace's.) A page closed in Quick: its pane goes to Quick's next page however the window came to
      // Quick (a ⌥[ walk), never to a page used last elsewhere; with none left, Quick closes back where the window came
      // from (`leaveEmptiedQuick`). A page moved out of it is still followed.
      if let next = nearestPage(to: tab, leaving: { page in leaving.contains { $0 === page } }, in: workspace, primary: primary) {
        if action == .moveInPlace {
          if primary { workspace.primaryTab = nil } else { workspace.secondaryTab = nil }
        }
        if primary { setPrimary(next, in: workspace) } else { setSecondary(next, in: workspace) }
      }
    } else if action == .remove {
      goToLastAccessedTab(from: tab)
    } else {
      continuation = { [weak self] in self?.goToTab(tab, userInitiated: false) }
    }
    voluntaryChange = true
    if tab === (primary ? workspace.primaryTab : workspace.secondaryTab) {
      if primary {
        workspace.primaryTab = nil
      } else {
        workspace.secondaryTab = nil
        // The split screen it was taken from has no Side page left to show: it closes, as for any last Side page.
        if panelBefore == splitScreen { panelBefore = nil }
        // The window's split screen is the current workspace's: a workspace left behind (its unused Side New Page
        // pruned as the window leaves it) or closed into from outside doesn't shut the one now shown. And a panel about
        // to go back to what it showed isn't closed first (it would shut and open again), nor one showing something else
        // (Dew Agent, Downloads).
        if panelBefore == nil, !panelTakenSince, workspace === library.currentWorkspace, fx.isSplitScreenOpen {
          fx.setSplitScreen(open: false)
        }
      }
    }
    if unusedNewPage { restoreView(favorite: favoriteBefore, focus: focusBefore, after: tab, in: workspace) }
    // A Side New Page took the right panel from Dew Agent, Downloads or nothing (the panel hidden): given up, the panel is
    // as it was, not left on the split screen (or closed, when no Side page was there to show).
    if let panelBefore { fx.restoreRightPanel(panelBefore) }
    return continuation
  }

  // MARK: - Back from a New Page

  /// A New Page is about to take its pane (⌘T, the New Page button, a folder's New Page, a fresh one brought forward):
  /// it keeps what the window shows now, the pane's page, the favorite open over it and the pane with the keyboard, for
  /// when it leaves unused. One that is the shown page already (⌘T again on it) keeps what it has.
  func rememberShownBefore(_ newPage: BrowserTab, in workspace: Workspace, inSide: Bool) {
    let shown = inSide ? workspace.secondaryTab : workspace.primaryTab
    let favorite = !inSide && workspace === library.currentWorkspace ? library.activeFavorite : nil
    // Still the Side page but out of view (the split closed, Dew Agent, Downloads or an extension's own view in its place),
    // brought back: it takes the panel from what shows now (nil for an extension's view, as on the first time), and
    // gives that back.
    if inSide, shown === newPage, workspace === library.currentWorkspace,
       fx.rightPanelShown != RightPanelShown(showing: true, view: .sideWebView) {
      newPage.liveState.panelBeforeNewPage = fx.rightPanelShown
    }
    guard shown !== newPage || favorite != nil else { return }
    if shown !== newPage {
      newPage.liveState.shownBeforeNewPage = shown
      newPage.liveState.paneShowedNothingBefore = shown == nil
      newPage.liveState.focusBeforeNewPage = workspace.liveState.focusedOn
      // The right panel is the window's: only the workspace it shows can say what the Side New Page takes it from.
      newPage.liveState.panelBeforeNewPage = inSide && workspace === library.currentWorkspace ? fx.rightPanelShown : nil
    }
    newPage.liveState.favoriteBeforeNewPage = favorite
  }

  /// The page a shown, unused New Page goes back to as it leaves (Esc on its command bar, Mark as done, its window
  /// leaving the workspace): the one its pane showed before it, not the next page of the list (it's first under the New
  /// Page button, so the next page of the list is whichever is at the top). That page is shown as it was (a subpage of
  /// a closed parent stays closed
  /// in the list; `goToTab` would open it). Gone from this pane's list meanwhile, or none kept: the page of that list
  /// shown last. None of those either: the list's order decides, as for any page.
  private func pageBefore(_ newPage: BrowserTab, in workspace: Workspace) -> BrowserTab? {
    let inSide = newPage.displayInSideView
    func isThere(_ page: BrowserTab) -> Bool {
      page !== newPage && page.workspace === workspace && page.displayInSideView == inSide && !page.liveState.pendingDeletion
        && !page.isFreshNewPage
    }
    if let before = newPage.liveState.shownBeforeNewPage, isThere(before) { return before }
    return workspace.tabsArray.filter { isThere($0) && $0.lastAccessed != nil }
      .max { $0.lastAccessed! < $1.lastAccessed! }
  }

  /// The rest of what an unused New Page left: the favorite that was open over the Main pane, if it's still one of this
  /// workspace's and the window still shows the workspace (with or without a page under it), and the pane that had the
  /// keyboard, while it still shows a page. Never switches workspace.
  private func restoreView(favorite: BrowserTab?, focus: FocusedPane?, after newPage: BrowserTab, in workspace: Workspace) {
    if let favorite, favorite.isFavorite, !newPage.displayInSideView, workspace === library.currentWorkspace,
       workspace.favoriteScope == favorite.favoriteScope {
      goToFavorite(favorite)
    }
    switch focus {
    case .primary?: workspace.liveState.focusedOn = .primary
    case .secondary?: if workspace.secondaryTab != nil, workspace.secondaryTab !== newPage { workspace.liveState.focusedOn = .secondary }
    case .app?, nil: break
    }
  }

  // MARK: - Create

  @discardableResult
  public func createTab(in workspace: Workspace?, url: URL, switchToTab: Bool = false, displayInSideView: Bool = false,
                        parent: BrowserTab? = nil, overriddenTitle: String? = nil, belowTab: BrowserTab? = nil,
                        placement: CreateTabUseCase.Placement = .nextToOpener, title: String = "") -> BrowserTab? {
    guard let workspace = workspace ?? library.currentWorkspace else { return nil }
    // Only a page of this workspace can be the parent (a favorite opening a page, a popup it opened popped out: none).
    let parent = parent?.workspace === workspace ? parent : nil
    let newPagePosition = preferences.newPagePosition
    var request = CreateTabUseCase.Request(
      workspace: workspace, url: url, title: title, overriddenTitle: overriddenTitle, displayInSideView: displayInSideView,
      parent: parent, placement: placement, newPagePosition: newPagePosition,
      orderedPinnedTabList: preferences.orderedPinnedTabList,
      lastCreated: lastCreated?.tab, lastCreatedBy: lastCreated?.by)
    // A page first under the hairline (a Dew Agent chat): one walk of the pages finds the hairline's place and serves
    // for the order after it goes in (`FolderLayout.normalize(_:puttingFirstUnderHairline:before:)`), so a hub of
    // thousands of pages isn't walked three times for it.
    if PinnedSection.isEnabled, placement == .sectionTop, parent == nil, belowTab == nil, !displayInSideView {
      request.layout = FolderLayout.entries(of: workspace)
    }
    let newTab = CreateTabUseCase().execute(request)
    if !workspace.isPrivate {
      Analytics.capture(.pageCreated(kind: url.absoluteString.hasPrefix(BrowserTab.newPageURLPrefix) ? "new_page" : parent != nil ? "subpage" : "page", inSide: displayInSideView))
    }
    if belowTab != nil && parent == nil {
      // `belowTab` positioning for top-level tabs (duplicate): insert after its subtree. The index is taken with the new
      // tab out of the list (it went in after the shown page, maybe above `belowTab`).
      workspace.removeFromTabs(newTab)
      let index = CreateTabUseCase.insertionIndex(for: newTab, in: workspace, belowTab: belowTab,
                                                  placement: placement, newPagePosition: newPagePosition,
                                                  orderedPinnedTabList: preferences.orderedPinnedTabList)
      workspace.insertIntoTabs(newTab, at: index)
    }
    lastCreated = parent.map { (newTab, $0) }
    // Only a page opened from a page in a folder goes in it: a subpage takes its parent's section, a
    // page put under `belowTab` (a link's "Open as Page", Duplicate) that page's, unless that's a pinned folder (a new
    // page isn't pinned: it goes at the configured edge of unpinned pages, `CreateTabUseCase.Placement`). Every other
    // Main page (Lazy Search, a shortcut, an extension's tab or popup window) is outside folders: one that went in
    // after a shown page in a folder goes right below that folder (`normalize`); a New Page (⌘T) goes to the top or
    // bottom of Main. One put last (for a folder, `newPage(in:)`) is placed by its caller.
    if !PinnedSection.isEnabled {
      // Classic sidebar: as before the Pinned section (a New Page last, outside folders).
      if newTab.parent == nil, !displayInSideView, placement == .nextToOpener, !workspace.folders.isEmpty {
        if let under = belowTab, under.workspace === workspace { newTab.setMembership(FolderLayout.membership(of: under)) }
        FolderLayout.normalize(workspace)
      }
    } else if newTab.parent == nil, !displayInSideView, placement != .end {
      let effective = CreateTabUseCase.effectivePlacement(for: newTab, in: workspace, belowTab: belowTab, placement: placement)
      if effective == .nextToOpener, let under = belowTab, under.workspace === workspace, FolderLayout.folder(of: under)?.isPinned == false {
        newTab.setMembership(FolderLayout.membership(of: under))
      }
      if effective == .sectionTop, let layout = request.layout,
         FolderLayout.normalize(workspace, puttingFirstUnderHairline: newTab, before: layout) {
        // In order already, with no folder without pages to keep below it.
      } else {
        if effective == .sectionTop {
          putFirstUnderHairline(newTab)
        } else if effective == .sectionEdge {
          putAtMainEdge(newTab, position: newPagePosition)
        }
        FolderLayout.normalize(workspace)
      }
    }
    if !url.absoluteString.hasPrefix(BrowserTab.newPageURLPrefix) { noteNavigation(in: workspace) }
    hints.signal(.pageOpened)
    if url.absoluteString.hasPrefix(BrowserTab.newPageURLPrefix), !displayInSideView, !workspace.isPrivate, !workspace.isBuiltIn {
      hints.signal(.newPageOpened)
    }
    if displayInSideView, switchToTab { hints.sideOpened(newTab.id) }

    if switchToTab {
      if displayInSideView {
        goToTab(newTab, userInitiated: false)
      } else {
        if library.isShownInOtherWindow(workspace) { goToWorkspace(workspace, userInitiated: false) }
        endFavoriteForMainPage(in: workspace)
        setPrimary(newTab, in: workspace)
        workspace.liveState.focusedOn = .primary
        if workspace !== library.currentWorkspace { goToWorkspace(workspace, userInitiated: false) }
      }
    }
    return newTab
  }

  /// ⌘T: a fresh New Page (main or side) + the command bar (`openCommandBar: false` when the caller presents it).
  @discardableResult
  public func newPage(inSide: Bool = false, in workspace: Workspace? = nil, openCommandBar: Bool = true) -> BrowserTab? {
    guard let workspace = workspace ?? library.currentWorkspace else { return nil }
    if library.isShownInOtherWindow(workspace) { goToWorkspace(workspace, userInitiated: false) }
    // The fresh New Page already there is reused: a loose one moves to the configured edge; one inside a folder stays
    // where it was made (`newPage(in:)`). (With Classic sidebar on: any fresh New Page of the list, where it is.)
    let sectionTabs = inSide ? workspace.secondaryTabs : workspace.primaryTabs
    let existing = PinnedSection.isEnabled
      ? sectionTabs.first { $0.isFreshNewPage && $0.parent == nil && !$0.pinned && (inSide || FolderLayout.folder(of: $0) == nil) }
        ?? sectionTabs.first(where: \.isFreshNewPage)
      : sectionTabs.first(where: \.isFreshNewPage)
    if let existing, PinnedSection.isEnabled,
       existing.parent == nil, !existing.pinned, inSide || FolderLayout.folder(of: existing) == nil {
      placeAtNewPageEdge(existing)
    }
    let tab = existing ?? createTab(in: workspace, url: BrowserTab.newPageURL, switchToTab: false, displayInSideView: inSide, placement: .sectionEdge)
    // A New Page taken again by ⌘T or the button has no way back from Quick: only Q's has (`openQuick` sets it after).
    existing?.liveState.quickSource = nil
    if let tab {
      rememberShownBefore(tab, in: workspace, inSide: inSide)
      if inSide {
        setSecondary(tab, in: workspace); fx.setSplitScreen(open: true)
      } else {
        endFavoriteForMainPage(in: workspace)
        setPrimary(tab, in: workspace)
      }
      workspace.liveState.focusedOn = inSide ? .secondary : .primary
    }
    if openCommandBar { fx.openCommandBarForNewPage(inSide: inSide) }
    return tab
  }

  /// Moves an existing top-level unpinned page to its section's configured new-page edge (`preferences.newPagePosition`),
  /// keeping empty unpinned folders' positions relative to the remaining pages and placing empty folders on the far side.
  public func placeAtNewPageEdge(_ tab: BrowserTab) {
    guard PinnedSection.isEnabled, let workspace = tab.workspace, tab.parent == nil, !tab.pinned else { return }
    let inSide = tab.displayInSideView
    let position = preferences.newPagePosition
    if inSide {
      let side = workspace.secondaryTabs.filter { $0.parent == nil }
      if (position == .top ? side.first : side.last) === tab { return }
    } else {
      let unpinned = FolderLayout.entries(of: workspace).filter { !PinnedSection.holds($0) }
      if case .page(let family) = (position == .top ? unpinned.first : unpinned.last), family.root === tab { return }
      detachEmptyFolderAnchors(from: tab)
    }
    let block: (BrowserTab) -> Bool = { $0 === tab || $0.parent === tab }
    let at = CreateTabUseCase.sectionEdgeIndex(inSide: inSide, position: position, in: workspace, excluding: block)
    workspace.place(tab, after: workspace.tabs[min(at, workspace.tabs.count)...].first { !block($0) }, above: true)
    if !inSide {
      putAtMainEdge(tab, position: position)
      FolderLayout.normalize(workspace)
    }
  }

  /// A copy of `tab` in `workspace` (else the page's own), below `belowTab` (else after
  /// the shown page), in the main or side list by `openInSide` (else the page's); a renamed page's copy is "… copy".
  @discardableResult
  public func duplicateTab(_ tab: BrowserTab, in workspace: Workspace? = nil, belowTab: BrowserTab? = nil, switchToTab: Bool = false,
                           openInSide: Bool? = nil) -> BrowserTab? {
    guard let url = tab.url, let workspace = workspace ?? tab.workspace, canMove(tab, to: workspace) else { return nil }
    var title: String?
    // A visit's name isn't copied: the copy's own visit to the page gives it (`BrowserTab.overriddenTitleFromVisit`).
    if let overridden = tab.overriddenTitle, !tab.overriddenTitleFromVisit {
      let count = library.allTabs.filter { $0.overriddenTitle?.hasPrefix(overridden) == true }.count
      title = count == 1 ? "\(overridden) copy" : "\(overridden) copy \(count)"
    }
    let copy = createTab(in: workspace, url: url, switchToTab: switchToTab, displayInSideView: openInSide ?? tab.displayInSideView,
                         overriddenTitle: title, belowTab: belowTab, title: tab.title ?? "")
    // Its own profile too (Settings › Advanced › Experimental "Per-page profiles"), kept with the switch off as the page's.
    if let copy, let own = tab.profileID { setPageProfile(own, for: [copy]) }
    return copy
  }

  /// Before the person moves `pages` (with their subpages) to `target`: those that open again there, in other cookies
  /// (`movesToOtherCookies`), and have unsaved changes ask first (`askBeforeLeaving`). `go` runs at once when none would
  /// ask, after Move otherwise, never after Stay.
  public func askBeforeMoving(_ pages: [BrowserTab], to target: Workspace, go: @escaping @MainActor () -> Void) {
    let reopening = pages.flatMap { [$0] + $0.childTabs }.filter { movesToOtherCookies($0, to: target) }
    let cookies = target.isPrivate ? (target.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Incognito") : library.profile(of: target).name
    askBeforeLeaving(reopening, .move(toProfile: cookies), go: go)
  }

  /// Moving `tab` to `target` opens it again there (`ActionEffects.reopenInWorkspaceProfile`): it lands in another cookie
  /// jar, by the rule the runtime reopens pages with (`Workspace.profileKind(for:)`, `ProfileKind.isSameJar`). Its own
  /// profile goes with it only where `target` takes page profiles (not an incognito workspace).
  func movesToOtherCookies(_ tab: BrowserTab, to target: Workspace) -> Bool {
    guard let source = tab.workspace, source !== target, !tab.isFavorite else { return false }
    let own = BrowserLibrary.takesPageProfiles(target) ? library.ownProfileID(of: tab) : nil
    let after = own.map(BrowserProfile.engineProfile(for:)) ?? target.profileKind(forPage: tab.id)
    return !source.profileKind(for: tab).isSameJar(as: after)
  }

  // MARK: - Remove ("Mark as done") + undo

  /// Before the person's action leaves `pages`: a page with unsaved changes asks first, all in one question
  /// (`ActionEffects.askBeforeLeaving`). `go` runs at once when none would ask, after Leave otherwise, never after Stay.
  public func askBeforeLeaving(_ pages: [BrowserTab], _ action: LeaveAction, go: @escaping @MainActor () -> Void) {
    fx.askBeforeLeaving(pages, action, go: go)
  }

  /// The pages Done on `tab` closes (`removingTab`): the page and its unpinned subpages in its list. A favorite or a
  /// pinned page isn't closed by Done: none.
  public func pagesClosing(with tab: BrowserTab) -> [BrowserTab] {
    guard let workspace = tab.workspace, !tab.isFavorite, !tab.pinned else { return [] }
    let children = TabRemovalUseCase.orderedChildren(of: tab, in: workspace).filter {
      $0.displayInSideView == tab.displayInSideView && !$0.pinned
    }
    return [tab] + children
  }

  /// True when it registered an Undo step (a batch stacks onto the one before only once it has one of its own).
  /// `donePinned`: a pinned page goes as any page does, without "It's pinned" (a ✓ or a menu's Mark as done); its
  /// Undo brings it back pinned, where it was. Not a favorite, which isn't marked as done.
  @discardableResult
  public func removeTab(_ tab: BrowserTab, userInitiated: Bool = true, canUndo: Bool = true, stackUndo: Bool = false,
                        showPinWarning: Bool = true, donePinned: Bool = false) -> Bool {
    if tab.pinned, !(donePinned && !tab.isFavorite) {
      guard showPinWarning else { return false }
      let children = tab.childTabs.filter { !$0.liveState.pendingDeletion && !$0.pinned }
      var buttons: [ConfirmationRequest.Button] = [
        .init(title: "Unpin", style: .main) { [weak self] in
          self?.togglePin(tab)
          self?.fx.dismissModal()
        }
      ]
      if !children.isEmpty {
        let keys = shortcuts?.keycaps(for: tab.displayInSideView ? .doneSideSubPages : .doneMainSubPages) ?? []
        buttons.append(.init(title: "Mark \(children.count) \(children.count == 1 ? "subpage" : "subpages") as done", style: .secondary,
                             keyboardShortcut: keys) { [weak self] in
          // One Undo for them all.
          var batch = false
          for child in children {
            if self?.removingTab(child, userInitiated: true, stackUndo: batch) == true { batch = true }
          }
          self?.fx.dismissModal()
        })
      }
      fx.present(confirmation: .init(title: "It's pinned", message: "Unpin it to mark it done.",
                                     icon: "dew.pin.fill", buttons: buttons))
      return false
    }
    // A thread's chat in Agents isn't closed: it's archived. No page went, so no Undo stacked.
    if markAgentThreadDone(chat: tab) { return false }
    return removingTab(tab, userInitiated: userInitiated, canUndo: canUndo, stackUndo: stackUndo)
  }

  /// Removes `tab` (and its same-area unpinned children); picks a successor; registers undo. True when it registered one:
  /// a page that went meanwhile (a New Page left unused goes as its pane changes, with no Undo) registers none.
  /// `sparingOpen` (Clear): a subpage open in a pane stays, let go of as a pinned one is.
  @discardableResult
  public func removingTab(_ tab: BrowserTab, userInitiated: Bool = true, canUndo: Bool = true, stackUndo: Bool = false,
                          sparingOpen: Bool = false) -> Bool {
    guard let workspace = tab.workspace else { return false }
    if userInitiated, !workspace.isPrivate { Analytics.capture(.pageClosed) }
    let primary = !tab.displayInSideView
    let wasActive = tab === workspace.primaryTab || tab === workspace.secondaryTab
    let children = TabRemovalUseCase.orderedChildren(of: tab, in: workspace)
    // Where it was, by its neighbors, for its Undo (`PageSpot`).
    let spot = PageSpot(of: tab, in: workspace)

    var removedChildren: [BrowserTab] = []
    for child in children {
      guard tab.displayInSideView == child.displayInSideView && !child.pinned
              && !(sparingOpen && (child.isPrimary || child.isSecondary)) else {
        child.parent = nil
        continue
      }
      if child === (primary ? workspace.primaryTab : workspace.secondaryTab) {
        goToSubsequentTabAfterRemoving(child, action: .remove)
      }
      child.liveState.pendingDeletion = true
      workspace.removeFromTabs(child)
      removedChildren.append(child)
    }
    if let parent = tab.parent, parent.collapseChildren { parent.collapseChildren = false }
    if tab === (primary ? workspace.primaryTab : workspace.secondaryTab) {
      goToSubsequentTabAfterRemoving(tab, action: .remove)
    }
    guard workspace.tabs.contains(where: { $0 === tab }) else { return false }

    tab.liveState.pendingDeletion = true
    workspace.selectionRemove(tab)
    workspace.removeFromTabs(tab)
    for child in removedChildren { fx.unload(child) }
    fx.unload(tab)
    noteClosed([tab] + removedChildren)
    // Tips: the pages that went (the tour's Done step credits any page marked done in the stage workspace).
    if userInitiated {
      for page in [tab] + removedChildren { hints.pageDone(page.id, workspaceID: workspace.id) }
      // Quick tip: closing an active short-lived web page in a regular workspace (`wasActive` skips sweeping away
      // background rows via ✓, `!stackUndo` skips subsequent tabs in a multi-select bulk Done, and Clear passes
      // `userInitiated: false`).
      if wasActive, !stackUndo, !tab.isPlaygroundPractice, !tab.isNewPage, !tab.isFavorite, !tab.pinned,
         !workspace.isPrivate, !workspace.isBuiltIn,
         let scheme = tab.url?.scheme?.lowercased(), scheme == "http" || scheme == "https",
         clock().timeIntervalSince(tab.createdAt) <= 180 {
        hints.signal(.quickLookupDone)
      }
    }

    checkToClosePrivateWorkspace(workspace)
    leaveEmptiedQuick(workspace)

    guard canUndo else { return false }
    let removed = removedChildren
    let step = ClosedPageStep()
    let sweepGen = practiceSweepGeneration
    let undo: @MainActor () -> Void = { [weak self, weak workspace] in
      guard let self, let workspace else { return }
      // Back already (picked from Recent Pages, `restoreClosedPage`): this step has nothing left to undo, also when
      // its page was closed again since (that close has its own step).
      guard !step.done else { self.undosPassedOver += 1; return }
      self.closeUndosRun += 1
      // The tour's Playground was put away since: its pages don't come back, and neither does it.
      if workspace.isPlayground, !self.library.contains(workspace) { return }
      // Ephemeral practice pages staged in a regular workspace never resurrect after a sweep; a mixed close still
      // restores every genuine page (detaching from any swept practice parent).
      let swept = self.practiceSweepGeneration != sweepGen
      if swept, tab.isPlaygroundPractice {
        let genuine = removed.filter { !$0.isPlaygroundPractice }
        guard !genuine.isEmpty else { step.done = true; return }
        guard self.canRestore(genuine, into: workspace) else {
          return self.refuseUndoAcrossBoundary(into: workspace)
        }
        step.done = true
        if !self.library.contains(workspace) {
          self.restoreDeletedWorkspace(workspace, at: self.library.regularVisibleWorkspaces.count)
        } else if workspace.archivedTimestamp != nil {
          self.unarchiveWorkspace(workspace)
        }
        var previous: BrowserTab?
        for child in genuine {
          child.parent = nil
          child.liveState.pendingDeletion = false
          if let previous {
            workspace.place(child, after: previous)
          } else {
            workspace.put(child, at: spot)
          }
          previous = child
        }
        self.noteReopened(genuine)
        if let first = genuine.first { self.goToTab(first) }
        return
      }
      let restoreChildren = swept ? children.filter { !$0.isPlaygroundPractice } : children
      let restoreRemoved = swept ? removed.filter { !$0.isPlaygroundPractice } : removed
      // Not back across the private browsing boundary: its workspace, or a subpage's, turned private or normal since.
      guard self.canRestore([tab] + restoreChildren, into: workspace) else {
        return self.refuseUndoAcrossBoundary(into: workspace)
      }
      step.done = true
      if !self.library.contains(workspace) {
        self.restoreDeletedWorkspace(workspace, at: self.library.regularVisibleWorkspaces.count)
      } else if workspace.archivedTimestamp != nil {
        // Archived since (its own Undo is newer; this one ran out of order): the page comes back with its workspace, not
        // into the archive, where nothing shows it and `goToTab` won't go.
        self.unarchiveWorkspace(workspace)
      }
      // Its parent gone from this list since (marked as done, moved to another workspace), in the other section (a
      // subpage sits in its parent's section) or a subpage itself now: it comes back as a page of its own, right after
      // that page's subpages (or where that page was), not as a subpage across two workspaces or sections, or two levels
      // deep.
      if let parent = tab.parent, parent.liveState.pendingDeletion || parent.workspace !== workspace || parent.parent != nil
          || parent.displayInSideView != tab.displayInSideView || (swept && parent.isPlaygroundPractice) {
        tab.parent = nil
      }
      // Back by its neighbors, not its old index: pages opened, moved or closed since without an Undo step of their
      // own (⌘T, a link, Reopen closed page out of order) moved what that index points at.
      TabRemovalUseCase.restoreSubtree(restoreChildren, removed: restoreRemoved, and: tab, in: workspace, at: spot)
      // (A detached subpage marked as done since stays done, and in Recent Pages.)
      self.noteReopened([tab] + restoreChildren.filter { !$0.liveState.pendingDeletion })
      self.goToTab(tab)
    }
    // The pages it brings back (its subpages included), put back by their neighbors; the workspace it may restore.
    fx.registerUndo(title: Self.markedAsDoneTitle, menuName: Self.markAsDoneMenuName, stack: stackUndo,
                    scope: .pages([tab] + children, in: [workspace]), undo: undo, cleanup: nil)
    let restore = ClosedPageRestore(allowed: { [weak self, weak workspace] in
      guard let self, let workspace else { return false }
      let swept = self.practiceSweepGeneration != sweepGen
      if swept, tab.isPlaygroundPractice {
        let genuine = removed.filter { !$0.isPlaygroundPractice }
        return !step.done && !genuine.isEmpty && self.canRestore(genuine, into: workspace)
      }
      let restoreChildren = swept ? children.filter { !$0.isPlaygroundPractice } : children
      return !step.done && self.canRestore([tab] + restoreChildren, into: workspace)
    }, undo: undo)
    for page in [tab] + removed { closedPageRestores[page.id] = restore }
    if userInitiated {
      fx.present(toast: .init(title: "Marked as done", icon: "checkmark", sentiment: .positive, primary: primary, showsUndo: true))
    }
    return true
  }

  /// A closed page picked from Recent Pages comes back where it was, and is shown: its close is undone, whatever was
  /// done since, as Reopen closed page does for the last one, not opened as a new page in the workspace in front.
  /// A subpage that went with its page comes back with it. False, with nothing done or said, when it can't come back
  /// this way: closed without an Undo, or kept on its side of the private boundary (its address opens as a new page).
  /// `show: false` leaves the window as it is (Dew Agent's Undo for a close it made: Dew Agent never switches the person's window).
  @discardableResult
  public func restoreClosedPage(_ tab: BrowserTab, show: Bool = true) -> Bool {
    guard tab.liveState.pendingDeletion, let restore = closedPageRestores[tab.id], restore.allowed() else { return false }
    restore.prepare?()
    restore.undo()
    guard !tab.liveState.pendingDeletion, tab.workspace != nil else { return false }
    if show { goToTab(tab) }
    return true
  }

  /// A recently closed page, by id, back where it was without showing it (`restoreClosedPage`): Dew Agent's Undo for one
  /// close brings back that page and its subpages, not the person's last close.
  public func restoreClosedPage(_ id: UUID) -> Bool {
    guard let tab = recentlyClosed.first(where: { $0.id == id }) else { return false }
    return restoreClosedPage(tab, show: false)
  }

  /// What a close's Undo batch puts back before these pages comes back before one of them picked from Recent Pages
  /// too (a folder marked as done: the page would come back outside any folder).
  func closedPages(_ pages: [BrowserTab], comeBackAfter prepare: @escaping @MainActor () -> Void) {
    for page in pages { closedPageRestores[page.id]?.prepare = prepare }
  }

  /// A closed page of a private workspace keeps that workspace in `BrowserTab.privateWorkspaceID`: Lazy Search offers it
  /// again only in private workspaces, and it is forgotten with its workspace (`forgetClosedPages(of:)`).
  private func noteClosed(_ tabs: [BrowserTab]) {
    for tab in tabs {
      tab.liveState.troublePicture = nil
      tab.liveState.comeback = nil
      tab.liveState.toolbarAppearance = nil
    }
    let ids = Set(tabs.map(\.id))
    recentlyClosed.removeAll { ids.contains($0.id) }
    recentlyClosed.insert(contentsOf: tabs, at: 0)
    if recentlyClosed.count > Self.recentlyClosedLimit { recentlyClosed.removeLast(recentlyClosed.count - Self.recentlyClosedLimit) }
  }

  /// Keeps the Recent Pages list and its restore information when discarding system-created tabs.
  public func keepingRecentlyClosed(_ body: () -> Void) {
    let list = recentlyClosed, restores = closedPageRestores
    body()
    closedPageRestores = restores
    recentlyClosed = list
  }

  /// Closed pages that leave Recent Pages for good (`putAwayPlayground`).
  func forgetClosed(where gone: (BrowserTab) -> Bool) {
    recentlyClosed.removeAll(where: gone)
  }

  private func noteReopened(_ tabs: [BrowserTab]) {
    let ids = Set(tabs.map(\.id))
    recentlyClosed.removeAll { ids.contains($0.id) }
  }

  /// Clear history: the pages closed lately leave Lazy Search's Recent Pages and its search, as browsers' closed-tabs
  /// lists go with their history. Their closes' Undo stays: ⌘Z and Reopen closed page still
  /// bring them back (each Undo keeps its page).
  public func historyCleared() {
    recentlyClosed = []
  }

  /// A private workspace closed: its closed pages leave Recent Pages with it (nothing of it is kept).
  private func forgetClosedPages(of workspace: Workspace) {
    guard workspace.isPrivate else { return }
    recentlyClosed.removeAll { $0.privateWorkspaceID == workspace.id }
  }

  /// A thread's chat goes only in its own thread's folder (Move to Folder, a drop).
  func mayFile(_ root: BrowserTab, into folder: PageFolder) -> Bool {
    guard root.dewPage == .agentThread, let thread = library.agentThread(tab: root.id) else { return true }
    return thread.folderID == folder.id
  }

  // MARK: - Private browsing boundary

  /// Pages don't cross between private and normal workspaces (nothing of private browsing is tracked). A private
  /// page moved or copied into a normal workspace would be saved, synced and added to history; a normal one moved into a
  /// private workspace keeps its shared-profile browser (cookies, storage) there. Moves and copies between workspaces of
  /// the same kind are unchanged.
  ///
  /// Ephemeral tour practice pages never move to another workspace (a move, drag, or copy).
  public func canMove(_ tab: BrowserTab, to workspace: Workspace) -> Bool {
    // A thread's chat stays in Agents (its pages may leave).
    // A page of a thread whose source workspace is incognito now browses off the record: private when it leaves
    // Agents too. Within Agents (a refile, an Undo) it stays as it is.
    (tab.isPrivatePage || (!workspace.isAgents && library.agentThreadSourceIsPrivate(tab))) == workspace.isPrivate
      && (tab.dewPage != .agentThread || workspace.isAgents)
      && !tab.isPlaygroundPractice
  }

  /// Pages that just turned private (their workspace incognito): Dew Agent is off there. A report still
  /// being written on one stops and goes (it reads the page and its sources); a finished one stays on screen, no longer
  /// saved (`SessionStore.record(for:in:)`). The Dew Agent chat drops their reads (`onPagesTurnedPrivate`).
  private func pagesTurnedPrivate(_ tabs: [BrowserTab]) {
    for tab in tabs {
      guard let report = tab.liveState.pageReport else { continue }
      let writing = report.isGenerating
      report.cancelAll()
      if writing { tab.liveState.pageReport = nil }
    }
    onPagesTurnedPrivate?(tabs)
  }

  /// Every page an undo would put back into `workspace` (a page and the subpages it took along, wherever they are now)
  /// stays on its side of the boundary (`canMove`). If one wouldn't, the whole undo is refused: nothing moves.
  private func canRestore(_ pages: [BrowserTab], into workspace: Workspace) -> Bool {
    pages.allSatisfy { canMove($0, to: workspace) }
  }

  /// Undoing a move or a close would put a page back across the boundary (`canRestore`: a workspace turned private or
  /// normal in between): the pages stay where they are (closed ones stay closed) and one toast says why.
  private func refuseUndoAcrossBoundary(into workspace: Workspace) {
    // (The workspace itself may not have changed: a subpage's did.)
    let why = workspace.isPrivate ? "\(workspace.titleWithIcon()) is incognito" : "Incognito pages stay out of \(workspace.titleWithIcon())"
    fx.present(toast: .init(title: "Can't undo", subtitle: why, icon: "arrow.uturn.backward", sentiment: .negative))
  }

  // MARK: - Lock / rename / collapse

  public func resetToPinnedURL(_ tab: BrowserTab) -> URL? {
    guard tab.canGoBackToPinnedURL, let url = tab.pinnedURL else { return nil }
    tab.url = url
    return url
  }

  public func replacePinnedURLWithCurrent(_ tab: BrowserTab) {
    guard tab.pinned else { return }
    tab.pinnedURL = tab.url
  }

  public func renameTab(_ tab: BrowserTab, as newTitle: String) {
    let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    tab.overriddenTitle = trimmed.isEmpty ? nil : trimmed
    tab.overriddenTitleAddress = trimmed.isEmpty ? nil : tab.url.map(ShelfItem.addressKey)
    tab.overriddenTitleFromVisit = false  // the person's now, a visit's name kept as it was included
    // A thread's chat renamed: the thread's name is the person's now, its folder's with it.
    if !trimmed.isEmpty, tab.dewPage == .agentThread, let thread = library.agentThread(tab: tab.id) {
      agentThreadRenamedByPerson(thread.id, as: trimmed)
    }
  }

  /// The rename field left by a click elsewhere: what was typed is kept, as Return keeps it, but a name
  /// left as it was isn't a rename. A visit's name stays a visit's, going with its page, and a name
  /// stays the one given on its own page (`overriddenTitleAddress`, what `b` saves); a double-click and a click away
  /// made either the person's name for the page shown now.
  public func endRename(_ tab: BrowserTab, typed text: String) {
    guard text.trimmingCharacters(in: .whitespacesAndNewlines) != (tab.overriddenTitle ?? "") else { return }
    renameTab(tab, as: text)
  }

  public func toggleCollapse(_ tab: BrowserTab) {
    guard let workspace = tab.workspace else { return }
    let collapsing = !tab.collapseChildren
    tab.collapseChildren = collapsing
    // Collapsing a parent whose child is active makes the parent active.
    if collapsing, let active = tab.displayInSideView ? workspace.secondaryTab : workspace.primaryTab, active.parent === tab {
      if tab.displayInSideView { setSecondary(tab, in: workspace) } else { setPrimary(tab, in: workspace) }
    }
  }

  // MARK: - Reorder / nest

  public func moveTab(_ tab: BrowserTab, to index: Int) {
    guard let workspace = tab.workspace else { return }
    let i = min(max(0, index), workspace.tabsArray.count - 1)
    // `insertIntoTabs` moves a tab that is already in the list (same index semantics as remove + insert) without
    // taking it out of its workspace in between, which notified everything observing `tab.workspace` twice.
    workspace.insertIntoTabs(tab, at: i)
  }

  public func moveTabUp(_ tab: BrowserTab) {
    if applyFolderMove(of: tab, up: true) { return }
    guard let plan = MoveTabUseCase.planMoveUp(tab) else { return }
    tab.workspace?.place(plan.tab, after: plan.anchor, above: plan.above)
    reorderForPinnedList(tab, activelyFix: true)
  }

  public func moveTabDown(_ tab: BrowserTab) {
    if applyFolderMove(of: tab, up: false) { return }
    guard let plan = MoveTabUseCase.planMoveDown(tab) else { return }
    tab.workspace?.place(plan.tab, after: plan.anchor, above: plan.above)
    reorderForPinnedList(tab, activelyFix: true)
  }

  // MARK: Classic sidebar's ordering

  /// Re-orders every workspace pinned pages first (turning on "Keep pinned pages on top", with Classic sidebar on).
  public func orderPinnedTabsFirst() {
    guard !PinnedSection.isEnabled else { return }
    for workspace in library.workspacesArray {
      let current = workspace.tabsArray
      let ordered = PinnedTabOrdering.pinnedFirstOrder(current)
      guard ordered != current else { continue }
      for (index, tab) in ordered.enumerated() where workspace.tabsArray[safe: index] !== tab {
        workspace.insertIntoTabs(tab, at: index)
      }
    }
  }

  /// With Classic sidebar on and "Keep pinned pages on top": the page goes to its lock's side of its sibling group, or
  /// (`activelyFix`, a page moved there by hand) takes the lock of where it was put. Nothing with the Pinned section on.
  public func reorderForPinnedList(_ tab: BrowserTab, activelyFix: Bool = false) {
    guard !PinnedSection.isEnabled,
          let target = PinnedTabOrdering.reorderTarget(for: tab, orderedPinnedTabList: preferences.orderedPinnedTabList) else { return }
    if activelyFix {
      togglePin(tab, notify: true)
    } else {
      moveTab(tab, relativeTo: target.tab, isAbove: target.isAbove, updateSection: false)
    }
  }

  /// A Main page moved up or down at a folder's edge (`FolderLayout.move`): into or out of the folder or divider next to
  /// it, or over a closed folder. Returns false for an ordinary move.
  private func applyFolderMove(of tab: BrowserTab, up: Bool) -> Bool {
    guard let workspace = tab.workspace, !workspace.folders.isEmpty else { return false }
    // In Agents a thread's chat stays first in its folder, and a page moves only within its own thread's folder: the
    // move is taken, and nothing changes.
    if workspace.isAgents, tab.dewPage == .agentThread { return true }
    FolderLayout.normalize(workspace)
    guard let move = FolderLayout.move(tab, up: up) else { return false }
    if workspace.isAgents {
      guard case .join(let membership, _) = move, membership?.folderID == tab.folderID else { return true }
    }
    switch move {
    case .join(let membership, let leaving):
      let folderBefore = FolderLayout.folder(of: tab)
      tab.setMembership(membership)
      // Out of the divider it was alone in: the divider stays on the side it came from.
      if let leaving, FolderLayout.pages(under: leaving).isEmpty {
        leaving.setAnchor(up ? FolderAnchor(after: tab.id) : FolderAnchor(before: tab.id))
      }
      // Out of the folder it was alone in: the folder too (it showed at its old anchor, the page under it, so a page
      // leaving downward went above it).
      if let folderBefore, folderBefore !== FolderLayout.folder(of: tab), FolderLayout.pages(in: folderBefore).isEmpty {
        folderBefore.setAnchor(up ? FolderAnchor(after: tab.id) : FolderAnchor(before: tab.id))
      }
    case .jump(let folder, let up):
      let own: (BrowserTab) -> Bool = { $0 === tab || $0.parent === tab }
      let gap = up ? FolderLayout.gap(above: folder, excluding: own)
        : FolderLayout.gap(in: folder, divider: nil, atEnd: true, excluding: own)
      if let below = gap?.below {
        moveTab(tab, relativeTo: below, isAbove: true)
      } else if let last = gap?.last {
        moveTab(tab, relativeTo: last, isAbove: false)
      }
    }
    FolderLayout.normalize(workspace)
    return true
  }

  /// The workhorse relative move (drag drop). Handles the main ↔ side switch; with `updateSection: false` the page only
  /// moves and keeps its section, whatever `other`'s is.
  public func moveTab(_ tab: BrowserTab, relativeTo other: BrowserTab, isAbove: Bool = true, updateSection: Bool = true) {
    guard tab !== other, let workspace = tab.workspace else { return }
    guard let plan = MoveTabUseCase.plan(moving: tab, relativeTo: other, isAbove: isAbove, in: workspace) else { return }
    // Into the Side section with its subpages, as ⇧→: Main gives up whichever of them it shows, picked from where they
    // were, before they move.
    let toSide = updateSection && !tab.displayInSideView && other.displayInSideView
    let shownInMain = toSide && mainShows(tab, withSubpages: true, in: workspace)
    if shownInMain { mainLetsGo(of: tab, withSubpages: true, in: workspace) }
    // Into the Main section, as ⇧←: Side gives up whichever of them it shows the same way.
    let toMain = updateSection && tab.displayInSideView && !other.displayInSideView
    let shownInSide = toMain && sideShows(tab, withSubpages: true, in: workspace)
    var sideEmptied = false
    if shownInSide { sideEmptied = sideLetsGo(of: tab, withSubpages: true, in: workspace) }
    // Dragged to the other section: a ⇧→ / ⇧← before it has nothing left to put back.
    if toSide || toMain { tab.liveState.sideTrip = nil }
    workspace.place(plan.tab, after: plan.anchor, above: plan.above)

    if updateSection {
      if shownInMain {
        setSecondary(tab, in: workspace)
        fx.setSplitScreen(open: true)
        hints.sideOpened(tab.id)
      }
      if shownInSide {
        if sideEmptied { fx.setSplitScreen(open: false) }
        setPrimary(tab, in: workspace)
      }
      if tab.displayInSideView != other.displayInSideView {
        // A subpage going on its own leaves its page in the section it was in, as ⇧→ / ⇧←.
        if tab.parent?.displayInSideView == tab.displayInSideView { tab.parent = nil }
        // Into the Side section: no pins there (the move's Undo gives them back, `PageMoveSnapshot`).
        if toSide { unpinGoingToSide(tab, withSubpages: true) }
        tab.displayInSideView = other.displayInSideView
        // Its subpages go with it: a trip of their own has nothing left to put back either.
        for child in tab.childTabs { child.displayInSideView = other.displayInSideView; child.liveState.sideTrip = nil }
      }
    }
  }

  /// ⌥→ Indent. Undoable, with no toast: the page stays in view (`BrowserActions+MoveUndo`); ⌥← right after that
  /// reverses it leaves no step.
  public func makeSubtab(_ tab: BrowserTab, canUndo: Bool = true) {
    guard canUndo else { return indent(tab) }
    keyboardMove(.indent, pages: [tab], title: "Made subpage") { indent(tab) }
  }

  private func indent(_ tab: BrowserTab) {
    guard let parent = SubtabUseCase.attachmentParent(for: tab), let workspace = tab.workspace else { return }
    // At the end of its run, where it already shows (`Workspace.attach`).
    workspace.attach(tab, to: parent)
    reorderForPinnedList(tab)
    for child in tab.childTabs where !child.liveState.pendingDeletion {
      child.parent = parent
      reorderForPinnedList(child)
    }
  }

  /// ⌥← Remove indent. Undoable, with no toast; ⌥→ right after that reverses it leaves no step.
  public func removeSubtab(_ tab: BrowserTab, canUndo: Bool = true) {
    guard canUndo else { return outdent(tab) }
    keyboardMove(.indent, pages: [tab], title: "Removed subpage") { outdent(tab) }
  }

  private func outdent(_ tab: BrowserTab) {
    guard tab.parent != nil, let workspace = tab.workspace else { return }
    // Right after its parent's other subpages (`Workspace.detach`).
    workspace.detach(tab)
    // An unpinned subpage of a pinned page, now a page of its own: under the hairline, out of a pinned folder
    // (`PinnedSection`).
    leaveFolderAcrossHairline(tab)
    tab.workspace.map(FolderLayout.normalize)
    reorderForPinnedList(tab)
  }

  /// ⇧→ / ⇧← : send the page to the split screen or back to main.
  ///
  /// `roundTrip` (⇧→ / ⇧←, Move to Side or Main; not a drag, which puts the page where it's dropped): the move notes what
  /// it changes (`SideTrip`), and the next one on the page puts that back, as far as it still makes sense: the page
  /// under its parent again, between the same neighbors there or in its folder; the page the other pane showed; the
  /// split screen closed again when nothing is left in it; the subpages it opened collapsed again. Any other move
  /// forgets it. ⌘Z undoes a round-trip move the person made, with no toast: the undo of ⇧→ is the ⇧← that
  /// puts it back, and the other way; `stackUndo` joins it to the step before (a selection sent together, one step).
  /// The undo's own move registers none (`undoing`), so ⌘Z again doesn't redo it. ⌘Z of a ⇧→ that opened the split
  /// screen closes it again whatever Side holds, with Side back on the page it showed: ⌘Z puts the
  /// layout back too, while a plain ⇧← closes it only with Side empty, since the trip has no timer and ⇧← never
  /// changes the layout otherwise.
  public func toggleTabInSideView(_ tab: BrowserTab, ignoreChildren: Bool = false, userInitiated: Bool = true,
                                  roundTrip: Bool = false, stackUndo: Bool = false, undoing: Bool = false) {
    guard let workspace = tab.workspace else { return }
    defer {
      if roundTrip, userInitiated, !undoing { registerSideTripUndo(of: tab, ignoreChildren: ignoreChildren, stack: stackUndo) }
    }
    let back = tab.liveState.sideTrip.flatMap { roundTrip && $0.toSide == tab.displayInSideView ? $0 : nil }
    tab.liveState.sideTrip = roundTrip ? sideTrip(of: tab, in: workspace) : nil
    // The Side section has nothing pinned: the page and the subpages going with it let go of their pins, which a
    // round trip back gives back (`SideTrip.pins`).
    if !tab.displayInSideView {
      let pins = unpinGoingToSide(tab, withSubpages: !ignoreChildren)
      tab.liveState.sideTrip?.pins = pins
    }
    if tab.displayInSideView {
      sideLetsGo(of: tab, withSubpages: !ignoreChildren, in: workspace, preferring: back?.shown)
      tab.displayInSideView = false
      if userInitiated { setPrimary(tab, in: workspace); workspace.liveState.focusedOn = .primary }
    } else {
      mainLetsGo(of: tab, withSubpages: !ignoreChildren, in: workspace, preferring: back?.shown)
      tab.displayInSideView = true
      setSecondary(tab, in: workspace)
      workspace.liveState.focusedOn = .secondary
      if userInitiated, !workspace.isPrivate { Analytics.capture(.splitViewOpened) }
    }
    if let parent = tab.parent {
      if parent.collapseChildren { parent.collapseChildren = false }
      // Out of its parent's run as it leaves it, or it would part the subpages after it (`Workspace.detach`).
      workspace.detach(tab)
    }
    // Its subpages go with it, which forgets a trip of their own (`SideTrip`).
    if !ignoreChildren {
      for child in tab.childTabs { child.displayInSideView = tab.displayInSideView; child.liveState.sideTrip = nil }
    }
    tab.collapseChildren = false
    // (Only the pages coming back in this move: a subpage that went back to Main on its own since keeps its own state.)
    if !tab.displayInSideView, let back {
      repin(back.pins.filter { $0.tab === tab || (!ignoreChildren && $0.tab?.parent === tab) }, in: workspace)
    }
    reorderForPinnedList(tab)
    // Back in Main: in its folder, where the trip found it or at its section's end; outside folders, on its lock's side
    // of the hairline.
    if !tab.displayInSideView { leaveFolderAcrossHairline(tab) }
    let placed = back.map { retrace(tab, from: $0, in: workspace) } ?? false
    if !tab.displayInSideView && !placed { placeBackInFolder(tab) }
    FolderLayout.normalize(workspace)
    if tab.displayInSideView {
      fx.setSplitScreen(open: true)
      hints.sideOpened(tab.id)
    } else if let panel = back?.panel, panel != RightPanelShown(showing: true, view: .sideWebView),
              library.currentWorkspace === workspace,
              undoing || !workspace.secondaryTabs.contains(where: { !$0.liveState.pendingDeletion }) {
      // The split screen ⇧→ opened closes again (or shows what it showed): with nothing left in it, or on ⌘Z.
      fx.restoreRightPanel(panel)
    } else if workspace.secondaryTab == nil, library.currentWorkspace === workspace {
      fx.showSideHome()
    }
  }

  /// ⌘Z for the ⇧→ / ⇧← that just moved `tab`: the move back, with the trip it noted, while the page is still where that
  /// move left it.
  private func registerSideTripUndo(of tab: BrowserTab, ignoreChildren: Bool, stack: Bool) {
    let toSide = tab.displayInSideView
    // It retraces the page's place among its siblings and folder: the workspace's list, and the page.
    fx.registerUndo(title: toSide ? "Sent page to side" : "Sent side page to main", menuName: toSide ? "Send to Side" : "Send to Main", stack: stack,
                    scope: .pages([tab]).union(.orderOf([tab.workspace])), undo: { [weak self, weak tab] in
      guard let self, let tab, tab.workspace != nil, !tab.liveState.pendingDeletion, tab.displayInSideView == toSide else { return }
      self.toggleTabInSideView(tab, ignoreChildren: ignoreChildren, roundTrip: true, undoing: true)
    }, cleanup: nil)
  }

  /// What ⇧→ / ⇧← is about to change on `tab`, for the way back (`SideTrip`); read before anything moves.
  private func sideTrip(of tab: BrowserTab, in workspace: Workspace) -> SideTrip {
    let parent = tab.parent
    var siblings: [BrowserTab] = []
    if let parent {
      siblings = workspace.tabs.filter {
        $0.parent === parent && $0.displayInSideView == tab.displayInSideView && !$0.liveState.pendingDeletion
      }
    } else if let folder = FolderLayout.folder(of: tab) {
      let divider = FolderLayout.divider(of: tab)
      siblings = FolderLayout.rootPages(in: folder).filter { FolderLayout.divider(of: $0) === divider }
    }
    let at = siblings.firstIndex { $0 === tab }
    let toSide = !tab.displayInSideView
    return SideTrip(toSide: toSide, subpage: parent != nil, parent: parent,
                    above: at.flatMap { siblings[safe: $0 - 1] }, below: at.flatMap { siblings[safe: $0 + 1] }, first: at == 0,
                    shown: toSide ? workspace.secondaryTab : workspace.primaryTab, panel: fx.rightPanelShown,
                    collapsed: tab.collapseChildren)
  }

  /// `tab`, back in the section `trip` took it from, where it was (`SideTrip`): a subpage under its parent again, right
  /// after the subpage that was above it, else right before the one below, else first if it was, else at the end; a
  /// folder's page the same way among its section's pages (wherever that neighbor is now in the folder). Its own
  /// subpages collapse again if they were; a parent collapsed meanwhile opens while the pane shows the page. False when
  /// it was a subpage and its parent is gone or in the other section, or it has subpages of its own now: the caller
  /// places it as without a trip.
  private func retrace(_ tab: BrowserTab, from trip: SideTrip, in workspace: Workspace) -> Bool {
    let shown = tab.displayInSideView ? workspace.secondaryTab : workspace.primaryTab
    if trip.collapsed, tab.childTabs.contains(where: { !$0.liveState.pendingDeletion }) {
      tab.collapseChildren = true
    }
    // Still in the workspace, in the section the page comes back to.
    func here(_ page: BrowserTab?) -> BrowserTab? {
      guard let page, page !== tab, page.workspace === workspace, !page.liveState.pendingDeletion,
            page.displayInSideView == tab.displayInSideView else { return nil }
      return page
    }
    if trip.subpage {
      // Pages nest one level: not under it with subpages of its own, made while it was away.
      guard let parent = here(trip.parent), parent.parent == nil,
            !tab.childTabs.contains(where: { !$0.liveState.pendingDeletion }) else { return false }
      tab.parent = parent
      tab.setMembership(parent.membership)
      // Collapsed meanwhile: it opens when its pane shows the page, as going to a hidden subpage does.
      if parent.collapseChildren, shown === tab { parent.collapseChildren = false }
      let sibling = { (page: BrowserTab) in page.parent === parent }
      if let above = here(trip.above), sibling(above) {
        moveTab(tab, relativeTo: above, isAbove: false, updateSection: false)
      } else if let below = here(trip.below), sibling(below) {
        moveTab(tab, relativeTo: below, isAbove: true, updateSection: false)
      } else {
        let last = trip.first ? nil : workspace.tabs.last { $0 !== tab && sibling($0) && here($0) != nil }
        moveTab(tab, relativeTo: last ?? parent, isAbove: false, updateSection: false)
      }
      return true
    }
    guard !tab.displayInSideView, let folder = FolderLayout.folder(of: tab) else { return false }
    let inFolder = { (page: BrowserTab) in page.parent == nil && FolderLayout.folder(of: page) === folder }
    if let above = here(trip.above), inFolder(above) {
      // After its subpages too.
      let last = workspace.tabs.last { $0 === above || ($0.parent === above && here($0) != nil) } ?? above
      moveTab(tab, relativeTo: last, isAbove: false, updateSection: false)
      tab.setMembership(FolderLayout.membership(of: above))
    } else if let below = here(trip.below), inFolder(below) {
      moveTab(tab, relativeTo: below, isAbove: true, updateSection: false)
      tab.setMembership(FolderLayout.membership(of: below))
    } else {
      placeBackInFolder(tab, atEnd: !trip.first)
    }
    return true
  }

  /// Main shows `tab`, or one of its subpages (`withSubpages`).
  private func mainShows(_ tab: BrowserTab, withSubpages: Bool, in workspace: Workspace) -> Bool {
    guard let shown = workspace.primaryTab else { return false }
    return shown === tab || (withSubpages && shown.parent === tab)
  }

  /// `tab` is going to the split screen, its subpages with it (`withSubpages`; ⇧→, a drag into the Side section): Main
  /// gives up whichever of them it shows for the nearest Main page outside them (`successor`), and is left empty only
  /// when none is left. Not through `goToSubsequentTabAfterRemoving`: the page isn't followed or swapped for the page
  /// used last. The page shown goes to Side, not left behind: an unused New Page among them isn't pruned.
  /// `preferring`: the page Main showed before ⇧← brought `tab` from the split screen, taken when it's one to pick.
  private func mainLetsGo(of tab: BrowserTab, withSubpages: Bool, in workspace: Workspace, preferring: BrowserTab? = nil) {
    guard mainShows(tab, withSubpages: withSubpages, in: workspace), let shown = workspace.primaryTab else { return }
    let next = successor(of: shown, leaving: tab, withSubpages: withSubpages, in: workspace, primary: true, preferring: preferring)
    workspace.primaryTab = nil
    voluntaryChange = true
    if let next { setPrimary(next, in: workspace) }
  }

  /// The page a pane goes to when it shows `shown` and `tab` leaves it, its subpages with it (`withSubpages`):
  /// `preferring` when it's in the pane's list and not leaving, else the nearest page staying (`nearestPage`).
  private func successor(of shown: BrowserTab, leaving tab: BrowserTab, withSubpages: Bool, in workspace: Workspace,
                         primary: Bool, preferring: BrowserTab? = nil) -> BrowserTab? {
    let leaving = { (page: BrowserTab) in page === tab || (withSubpages && page.parent === tab) }
    if let preferring, !leaving(preferring), navigationList(workspace, primary: primary).contains(where: { $0 === preferring }) {
      return preferring
    }
    return nearestPage(to: shown, leaving: leaving, in: workspace, primary: primary)
  }

  /// Side shows `tab`, or one of its subpages (`withSubpages`).
  private func sideShows(_ tab: BrowserTab, withSubpages: Bool, in workspace: Workspace) -> Bool {
    guard let shown = workspace.secondaryTab else { return false }
    return shown === tab || (withSubpages && shown.parent === tab)
  }

  /// `tab` is going back to Main, its subpages with it (`withSubpages`; ⇧←, a drag into the Main section): Side gives up
  /// whichever of them it shows for the next Side page outside them (`successor`), and goes to its home when none is
  /// left; true then. A subpage shown in Side stayed there, now a Main page, and so could the page Side went to (the
  /// drag took the one before, ⇧← the first: one of the subpages for a page at the top). The page shown goes to Main,
  /// not left behind: an unused New Page among them isn't pruned.
  /// `preferring`: the page Side showed before ⇧→ sent `tab` there, taken when it's one to pick.
  @discardableResult
  private func sideLetsGo(of tab: BrowserTab, withSubpages: Bool, in workspace: Workspace, preferring: BrowserTab? = nil) -> Bool {
    guard sideShows(tab, withSubpages: withSubpages, in: workspace), let shown = workspace.secondaryTab else { return false }
    let next = successor(of: shown, leaving: tab, withSubpages: withSubpages, in: workspace, primary: false,
                         preferring: preferring)
    workspace.secondaryTab = nil
    voluntaryChange = true
    if let next { setSecondary(next, in: workspace) } else { fx.showSideHome() }
    return next == nil
  }

  /// A page back in Main from the split screen, in a folder: at the end of its section (its top, `atEnd` false),
  /// wherever the folder is now. A folder shows where its first page is, so the page's old place would pull the folder
  /// back there if it moved.
  private func placeBackInFolder(_ tab: BrowserTab, atEnd: Bool = true) {
    guard let folder = FolderLayout.folder(of: tab), let workspace = tab.workspace else { return }
    let gap = FolderLayout.gap(in: folder, divider: FolderLayout.divider(of: tab), atEnd: atEnd,
                               excluding: { $0 === tab || $0.parent === tab })
    if let below = gap?.below {
      moveTab(tab, relativeTo: below, isAbove: true)
    } else if let last = gap?.last {
      moveTab(tab, relativeTo: last, isAbove: false)
    }
    FolderLayout.normalize(workspace)
  }

  /// Moves a page (and its non-side children) to another workspace; undoable.
  ///
  /// The pages that had a browser open again in their new workspace's profile when it has other cookies, at once, and so
  /// do they when the move is undone (left as they were, they'd stay signed in to the old profile's accounts until their
  /// next reload). Returns whether one did (the toast's "Opened again in").
  ///
  /// `inPlace`: a move made where the page isn't looked at (the Workspaces sheet, `WorkspaceOverview`): a pinned page
  /// takes its place among the workspace's pinned pages, and the undo puts the page back without going to it (the sheet
  /// stays up over the workspace it was opened on).
  /// Told of each page the person moves to another workspace (`moveTab(_:to:)`, an undoable move): suggestions' signal.
  public var didMoveTab: (@MainActor (BrowserTab, Workspace) -> Void)?

  @discardableResult
  public func moveTab(_ tab: BrowserTab, to target: Workspace, stackUndo: Bool = false, canUndo: Bool = true,
                      inPlace: Bool = false) -> Bool {
    movePage(tab, to: target, stackUndo: stackUndo, canUndo: canUndo, inPlace: inPlace)
  }

  /// `moveTab`. `withFolder`: a page moving with its folder (`moveFolder`), which shows one toast for them all, and
  /// whose Undo goes to no page and leaves the target's panes as they are (the folder's own step does both, so the
  /// folder's other pages aren't woken on the way).
  /// True when its browser opened again in the new workspace's profile (the toast's "Opened again in").
  @discardableResult
  func movePage(_ tab: BrowserTab, to target: Workspace, stackUndo: Bool = false, canUndo: Bool = true, inPlace: Bool = false,
                withFolder: Bool = false) -> Bool {
    guard let source = tab.workspace, source !== target, canMove(tab, to: target) else { return false }
    // The person's own move (an undoable one, as `didMoveTab`): not a link rule's or Organize's.
    if canUndo, !source.isPrivate, !target.isPrivate { Analytics.capture(.pageMovedToWorkspace) }
    let primary = !tab.displayInSideView
    let children = tab.childTabs.filter { !$0.liveState.pendingDeletion }
      .compactMap { c in source.tabsArray.firstIndex(of: c).map { ($0, c) } }
      .sorted { $0.0 < $1.0 }.map(\.1)
    let moved = [tab] + children.filter { !$0.displayInSideView && canMove($0, to: target) }
    // What the target shows, for the Undo (`restoreShown`).
    let targetShown = (main: target.primaryTab, side: target.secondaryTab)
    // A pane showing the page or a subpage going with it goes to the nearest page staying first, as when it's marked
    // as done (`goToSubsequentTabAfterRemoving`), so no other page leaving is shown on the way. The page itself, shown
    // by a change the person didn't make, is followed to its new workspace instead; never in place.
    let shownMain = moved.first { $0 === source.primaryTab }
    let shownSide = tab === source.secondaryTab ? tab : nil
    let splitWasOpen = library.currentWorkspace === source && fx.isSplitScreenOpen
    var continuation: (@MainActor () -> Void)?
    if let shownMain {
      continuation = goToSubsequentTabAfterRemoving(shownMain, action: inPlace ? .moveInPlace : .move(follows: shownMain === tab),
                                                    leaving: moved)
    }
    if let shownSide {
      continuation = goToSubsequentTabAfterRemoving(shownSide, action: inPlace ? .moveInPlace : .move(follows: true), leaving: moved)
    }
    // For the Undo in place: the pages that took the panes, and whether the window's split screen closed.
    let mainTaken = source.primaryTab, sideTaken = source.secondaryTab
    let closedSplit = splitWasOpen && !fx.isSplitScreenOpen
    guard source.tabsArray.contains(tab) else { return false }
    let parent = tab.parent
    // Where it was, by its neighbors, for its Undo (`PageSpot`).
    let spot = PageSpot(of: tab, in: source)
    // Into Quick the pages let go of their locks (`Workspace.settleIntoQuick`), and a side page pinned in Agents out of it
    // (nothing is pinned in a Side section, `PinnedSection.canPin`); Undo gives them back.
    let unpinsSide = !target.isAgents && moved.contains { $0.displayInSideView && $0.pinned }
    let held = target.isQuick || unpinsSide ? moved.map { ($0, $0.pinned, $0.pinnedURL) } : []
    // Its folder is its old workspace's: it leaves it (kept, it came back into it when moved back before a relaunch, and
    // loose after one). Undo puts it back in.
    let membership = tab.membership
    source.removeFromTabs(tab)
    target.addToTabs(tab)
    if parent != nil { tab.parent = nil }
    for child in children {
      if !moved.contains(child) { child.parent = nil; continue }
      if !inPlace, source.primaryTab === child { source.primaryTab = nil }
      source.removeFromTabs(child)
      target.addToTabs(child)
    }
    if membership != nil { tab.setMembership(nil) }
    if unpinsSide { for page in moved where page.displayInSideView { unpinGoingToSide(page, withSubpages: false) } }
    if primary && target.primaryTab == nil { target.primaryTab = tab } else if !primary && target.secondaryTab == nil { target.secondaryTab = tab }
    tab.collapseChildren = false
    checkToClosePrivateWorkspace(source)
    continuation?()
    if inPlace {
      // A pinned page shows among the workspace's pinned pages, above its line (`PinnedSection`), at once.
      FolderLayout.normalize(target)
      reorderForPinnedList(tab)
    }
    // Its new workspace's sign-ins at once, not at its next reload (out of a thread's folder in Agents too, so a page
    // never stays in a thread's account where it was moved).
    let reopened = fx.reopenInWorkspaceProfile(moved)
    guard canUndo else { return reopened }
    // A move the person made (a rule's isn't undoable): suggestions count a link from another app moved (c2). Not one
    // that went with its folder: that says where the folder goes, not where such links belong.
    if !withFolder { didMoveTab?(tab, target) }
    // By hand (a rule's move and the Playground's put-away can't be undone and end above); once for several pages.
    if !stackUndo {
      hints.signal(.pageMovedToWorkspace)
      if tab.liveState.cameFromOtherApp, !source.isPrivate, !target.isPrivate, !target.isBuiltIn,
         countedExternalMoves.insert(tab.id).inserted {
        hints.signal(.externalPageMovedToWorkspace)
      }
    }
    // Nothing left to put back: the page marked done since with no Undo step of its own (closed by Dew, not the person),
    // which stays gone rather than coming back flagged for deletion with no browser; or moved out of the tour's
    // Playground, put away since, which doesn't come back (the page stays where it is).
    let moveUndoIsDead: @MainActor () -> Bool = { [weak self] in
      tab.liveState.pendingDeletion || (source.isPlayground && self?.library.contains(source) == false)
    }
    // The page and its subpages, back by their neighbors in the source; both workspaces (it may restore the source).
    let undoMove: @MainActor () -> Void = { [weak self] in
      guard let self else { return }
      // Gone so while its question waited (the step itself passes over these, `moveUndoIsDead`).
      if moveUndoIsDead() { return }
      // Not back across the private browsing boundary: a workspace it or a subpage is in turned private or normal since.
      // Subpages that went with it come back too, but not one marked done since: like the page, it stays gone.
      let movedChildren = children.filter { moved.contains($0) && !$0.liveState.pendingDeletion }
      guard self.canRestore([tab] + movedChildren, into: source) else {
        return self.refuseUndoAcrossBoundary(into: source)
      }
      if !self.library.contains(source) { self.restoreDeletedWorkspace(source, at: self.library.regularVisibleWorkspaces.count) }
      // Back by its neighbors, not its old index (the source may have changed meanwhile without an Undo step of its
      // own), under its parent again only while that's still a page of its own there, in its section, and the page has
      // no subpages with it (subpages nest one level).
      if let parent, parent.workspace === source, !parent.liveState.pendingDeletion, parent.parent == nil,
         parent.displayInSideView == tab.displayInSideView, movedChildren.isEmpty {
        tab.parent = parent
      }
      target.removeFromTabs(tab)
      source.put(tab, at: spot)
      // Its subpages right after it again, in their old order: the ones that moved with it, and one that couldn't go and
      // stayed behind on its own (a practice page), if it's still there so (setting only its parent could leave it
      // above its page).
      var last = tab
      for child in children {
        if moved.contains(child) {
          if child.liveState.pendingDeletion { continue }
          target.removeFromTabs(child)
        } else if child.displayInSideView || child.workspace !== source || child.parent != nil
                    || child.liveState.pendingDeletion || !child.childTabs.isEmpty {
          // (Closed since, or a page with subpages of its own now: it stays where it is, as subpages
          // nest one level.)
          continue
        }
        child.parent = tab
        source.place(child, after: last)
        last = child
      }
      if let membership { tab.setMembership(membership) }
      for (page, pinned, pinnedURL) in held where page.workspace === source {
        page.pinned = pinned
        page.pinnedURL = pinnedURL
      }
      if !held.isEmpty { FolderLayout.normalize(source) }
      // The workspace the pages left doesn't show one of them any more: it shows what it showed before the move. With
      // its folder, the folder's last step does that once all its pages are back (none shown on the way).
      if !withFolder { self.restoreShown(targetShown, in: target) }
      // Back in the profile it came from, at once, as the move took it out of it.
      _ = self.fx.reopenInWorkspaceProfile(moved)
      guard inPlace else {
        if !withFolder { self.goToTab(tab, userInitiated: false) }
        return
      }
      // Nothing is gone to: the panes are put back as the move changed them, where they are. Their own workspace shows
      // the page it showed again while its pane is as the move left it (empty, or on the page that took it); a page
      // gone to since stays. The split screen the move closed (the workspace's last Side page left) opens again with
      // that page.
      if let shownMain, source.primaryTab == nil || source.primaryTab === mainTaken {
        self.setPrimary(shownMain, in: source)
      }
      if let shownSide, source.secondaryTab == nil || source.secondaryTab === sideTaken {
        self.setSecondary(shownSide, in: source)
        if closedSplit, self.library.currentWorkspace === source { self.fx.setSplitScreen(open: true) }
      }
    }
    fx.registerUndo(title: "Page moved", menuName: "Move Page", stack: stackUndo, scope: .pages([tab] + children, in: [source, target]),
                    undo: { [weak self] in
      guard let self else { return }
      // With nothing to put back, the step is passed over: the same Undo takes back the step before (`undoPassingOver`).
      // (Edit ▸ Undo names the move, as it did when the step was made.)
      if moveUndoIsDead() { self.undosPassedOver += 1; return }
      self.closeUndosRun += 1
      // Back in its old workspace's cookies, a page with unsaved changes asks first: the Undo's pages in one question.
      self.askBeforeMoving(moved.filter { $0.workspace === target }, to: source, go: undoMove)
    }, cleanup: nil)
    if !withFolder {
      // Several pages moved at once each show this toast, the next one taking the last one's place: it says "Opened
      // again" when any page of the run did.
      reopenedInMoveRun = (stackUndo && reopenedInMoveRun) || reopened
      fx.present(toast: .init(title: "Page moved to \(target.titleWithIcon())",
                              subtitle: reopenedInMoveRun ? "Opened again in \(library.profile(of: target).name)" : nil,
                              icon: "arrow.left.arrow.right", primary: primary, showsUndo: true))
    }
    return reopened
  }

  /// Undo of a move to `target` (`movePage`, `moveFolder`), once its pages are back: a pane of the target left on one of
  /// them (gone to there since, or the page the move put in an empty pane) shows what it showed before the move again,
  /// while that's still there, else nothing. A Side pane emptied in a workspace the window doesn't show leaves the
  /// window's split screen alone.
  func restoreShown(_ before: (main: BrowserTab?, side: BrowserTab?), in target: Workspace) {
    if let main = target.primaryTab, main.workspace !== target {
      setPrimary(before.main.flatMap { $0.workspace === target ? $0 : nil }, in: target, followsPair: false)
    }
    if let side = target.secondaryTab, side.workspace !== target {
      let back = before.side.flatMap { $0.workspace === target ? $0 : nil }
      if back != nil || target === library.currentWorkspace { setSecondary(back, in: target) } else { target.secondaryTab = nil }
    }
  }

  // MARK: - Selection (multi-select)

  /// ⌘-click: toggles `tab` in the selection; the first ⌘-click also adds the active tab.
  public func toggleSelection(_ tab: BrowserTab) {
    guard let workspace = tab.workspace else { return }
    var selection = workspace.liveState.selection
    if selection.isEmpty, let active = workspace.activeTab, active !== tab { selection.append(active) }
    if let i = selection.firstIndex(of: tab) {
      if let parent = tab.parent, selection.contains(parent) { return } // can't deselect a child of a selected parent
      selection.remove(at: i)
      selection.removeAll { $0.parent === tab }
    } else {
      selection.append(tab)
      for child in tab.childTabs where !child.liveState.pendingDeletion && !selection.contains(child) { selection.append(child) }
    }
    workspace.liveState.selection = selection
  }

  /// ⇧-click: the pages from the last one picked (else the page shown) to `tab`, as the list shows them, join the
  /// selection (with their subpages).
  public func extendSelection(to tab: BrowserTab) {
    guard let workspace = tab.workspace else { return }
    let list: [BrowserTab]
    switch workspace.section(of: tab) {
    case .main: list = FolderLayout.shownOrder(of: workspace).filter { $0.parent?.collapseChildren != true }
    case .side: list = workspace.secondaryTabs.filter { $0.parent?.collapseChildren != true }
    }
    // The last one picked that the list shows: ⌘-click takes a page's subpages along, hidden under it when closed.
    guard let anchor = workspace.liveState.selection.last(where: list.contains) ?? workspace.activeTab,
          let from = list.firstIndex(of: anchor), let to = list.firstIndex(of: tab) else {
      toggleSelection(tab)
      return
    }
    var selection = workspace.liveState.selection
    func add(_ page: BrowserTab) { if !selection.contains(page) { selection.append(page) } }
    for page in from <= to ? Array(list[from...to]) : Array(list[to...from].reversed()) {
      add(page)
      for child in page.childTabs where !child.liveState.pendingDeletion { add(child) }
    }
    workspace.liveState.selection = selection
  }

  public func selectAll(in workspace: Workspace) {
    workspace.liveState.selection = workspace.tabs
  }

  public func clearSelection(in workspace: Workspace) {
    workspace.liveState.selection = []
  }

  // MARK: - Workspaces

  public func goToWorkspace(_ workspace: Workspace, userInitiated: Bool = true, opensNewPage: Bool = true) {
    guard workspace.archivedTimestamp == nil, library.workspaces.contains(workspace) else { return }
    // Shown in another window: that window comes forward as it is, its right panel too.
    let inOtherWindow = library.isShownInOtherWindow(workspace)
    let switched = library.currentWorkspace !== workspace
    // The person into the hub after a while away: New chat, ready to type; back sooner, it shows
    // what it showed. Put in its middle before the switch, so the switch shows it at once (a second step after it left
    // the sidebar on the workspace before). Never for a switch that follows a chat or page opened from elsewhere.
    if switched, userInitiated, !inOtherWindow, AgentHub.wantsNewChat(workspace, now: clock()) { fx.hubEnteredAfterAway(workspace) }
    // "When switching workspaces" = New page: put a fresh New Page in the destination workspace before switching so the
    // last visited page never activates, loads, or flashes its attached side page; Esc stays in this workspace and
    // restores that last visited page (`rememberShownBefore` / `discardNewPage`).
    let landsOnNewPage = switched && userInitiated && opensNewPage && !inOtherWindow
      && preferences.workspaceSwitchLanding == .newPage
      && !workspace.isBuiltIn
    // A workspace with no page selected (its pages unloaded by hand, or none yet) keeps none: its New Page's Esc goes back
    // to no page, and nothing loads by itself.
    if landsOnNewPage { _ = newPage(inSide: false, in: workspace, openCommandBar: false) }
    switchWorkspace(to: workspace)
    voluntaryChange = userInitiated
    // The person's own switch (a tile, a key, a swipe), not one that follows a page or a closed workspace.
    if switched, userInitiated {
      if workspace.isQuick { hints.signal(.quickOpened) }
      if workspace.isAgents { hints.signal(.agentsHubOpened) }
      hints.signal(.workspaceSwitched)
    }
    workspace.showBadge = false
    // Ask Dew and other non-split panels stay open across workspace switches; when staying on an empty-Side workspace,
    // close an open split screen.
    if !switched, workspace.secondaryTab == nil, !inOtherWindow, !rightPanelStaysNonSplit(entering: workspace) {
      sidePageMemory.setOpen(false, for: workspace)
      if isSplitOrHomeOpen || fx.rightPanelShown == nil { fx.setSplitScreen(open: false) }
    }
    if landsOnNewPage { fx.openCommandBarForNewPage(inSide: false) }
  }

  /// Next / previous and last accessed stay in this window: workspaces other windows show are skipped. ⌘↑ / ⌘↓ and the
  /// sidebar's swipes step through the same list, every workspace with a tile, Dew's own too: Junk drawer empty or not,
  /// Agents idle or working, so the swipes and ⌘↑ / ⌘↓ always agree.
  public func goToNextWorkspace(opensNewPage: Bool = true) {
    stepWorkspace(through: library.visibleWorkspacesInThisWindow, opensNewPage: opensNewPage)
  }

  public func goToPreviousWorkspace(opensNewPage: Bool = true) {
    guard let source = library.currentWorkspace else { return }
    let visible = library.visibleWorkspacesInThisWindow
    guard !visible.isEmpty, let oldIndex = visible.firstIndex(of: source) else { return }
    goToWorkspace(visible[(oldIndex - 1 + visible.count) % visible.count], opensNewPage: opensNewPage)
  }

  private func stepWorkspace(through visible: [Workspace], userInitiated: Bool = true, opensNewPage: Bool = true) {
    guard let source = library.currentWorkspace, !visible.isEmpty else { return }
    let newIndex = visible.firstIndex(of: source).map { ($0 + 1) % visible.count } ?? 0
    goToWorkspace(visible[newIndex], userInitiated: userInitiated, opensNewPage: opensNewPage)
  }

  /// ⌘1…⌘9 (first nine workspaces the active window's sidebar draws).
  public func goToWorkspace(number: Int) {
    let visible = SidebarWorkspaces.shown(in: library, window: library.currentWorkspace)
    guard number >= 1, number <= min(9, visible.count) else { return }
    goToWorkspace(visible[number - 1])
  }

  public func goToLastAccessedWorkspace() {
    guard let current = library.currentWorkspace else { return }
    if let last = library.visibleWorkspacesInThisWindow.filter({ $0 !== current && $0.liveState.lastAccessed != nil })
      .max(by: { $0.liveState.lastAccessed! < $1.liveState.lastAccessed! }) {
      goToWorkspace(last, userInitiated: false)
    } else {
      // Where the window goes when its workspace goes away.
      stepWorkspace(through: library.visibleWorkspacesInThisWindow, userInitiated: false)
    }
  }

  @discardableResult
  public func createWorkspace(title: String, icon: String, iconURL: URL? = nil, tabs: [BrowserTab] = [], ownProfile: Bool = false,
                              profileID: UUID? = nil, isPrivate: Bool = false, closesWhenEmpty: Bool = false, goTo: Bool = true,
                              editTitle: Bool = false) -> Workspace {
    let ws = CreateWorkspaceUseCase().execute(.init(library: library, title: title, tabs: tabs, icon: icon, iconURL: iconURL,
                                                    ownProfile: ownProfile, profileID: profileID, isPrivate: isPrivate,
                                                    closesWhenEmpty: closesWhenEmpty))
    if !tabs.isEmpty { everNavigated.insert(ws.id) }
    // On a profile whose sites from before rules waited for a workspace: they're its rules now.
    library.adoptLegacyLinkRules()
    Analytics.capture(.workspaceCreated(isPrivate: isPrivate))
    if !ws.isPrivate, !ws.isBuiltIn { hints.signal(.workspaceCreated) }
    if goTo { goToWorkspace(ws, opensNewPage: false) }
    if editTitle {
      ws.liveState.editingAttribute = .title
      ws.liveState.untouchedSinceCreated = .init(ws)
      ws.liveState.awaitsFirstName = true
    }
    return ws
  }

  /// Q: goes to Quick, the one shared workspace for pages that don't have a home yet (the window showing it comes
  /// forward), and opens a New Page there, the one already waiting if there is one; the caller opens the command bar.
  /// Picking Quick by hand (its tile, ⌘ number, the sheet) is the same. Esc on that page (`discardNewPage`) stays in
  /// Quick on its last page while it holds others, else
  /// Quick closes back where the window was; the page remembers where Q was pressed for when that was another window.
  @discardableResult
  public func openQuick() -> BrowserTab? {
    let quick = ensureQuick()
    let source = library.currentWorkspace
    if source === quick { hints.signal(.quickOpened) }
    let favorite = library.activeFavorite
    // Q again in Quick on Q's New Page, still unused: Esc still goes back to where the first Q was pressed.
    let waiting = quick.tabs.first { $0.isFreshNewPage && $0.liveState.quickSource != nil }
    let waitingSource = waiting?.liveState.quickSource
    if source !== quick { goToWorkspace(quick, opensNewPage: false) }
    guard let page = newPage(inSide: false, in: quick, openCommandBar: false) else { return nil }
    page.liveState.quickSource = source === quick ? (page === waiting ? waitingSource : nil)
      : source.map { TabLiveState.QuickSource(workspace: $0, favorite: favorite) }
    return page
  }

  /// Esc on Q's New Page: back to the workspace Q was pressed in (its window comes forward when another one shows it),
  /// and the favorite that was open over it (as Esc on ⌘T's New Page).
  private func returnFromQuick(to source: TabLiveState.QuickSource) {
    guard let workspace = source.workspace, workspace.archivedTimestamp == nil, library.workspaces.contains(workspace) else { return }
    goToWorkspace(workspace, userInitiated: false)
    if let favorite = source.favorite, favorite.isFavorite, library.currentWorkspace === workspace, workspace.favoriteScope == favorite.favoriteScope {
      goToFavorite(favorite)
    }
  }

  /// A drop on "+", Move › Create new workspace: a new workspace with these pages (their families with them), named for
  /// them (their first page's site, then Dew Agent's name when Names is on), gone to. Each move is its own Undo, stacked.
  @discardableResult
  public func createWorkspace(movingIn pages: [BrowserTab], goTo: Bool = true) -> Workspace {
    // On the pages' profile, so they keep their sign-ins (as `CreateWorkspaceUseCase` does for pages it's made with).
    let profile = pages.first?.workspace.flatMap { $0.isPrivate ? nil : ($0.profileID ?? BrowserProfile.personalID) }
    // Named for the pages that can go in: an off-the-record page's site never names a normal workspace.
    let named = pages.filter { !$0.isPrivatePage && !library.agentThreadSourceIsPrivate($0) }
    let ws = createWorkspace(title: Self.provisionalTitle(for: named), icon: "", profileID: profile, goTo: false)
    for (i, page) in pages.enumerated() { moveTab(page, to: ws, stackUndo: i != 0) }
    if goTo {
      goToWorkspace(ws, opensNewPage: false)
      if let first = pages.first, first.workspace === ws { goToTab(first, userInitiated: false) }
      // Its name field open, as W's (a name typed there wins over Dew Agent's, which comes only while it's the site's).
      ws.liveState.editingAttribute = .title
    }
    onWorkspaceMadeForPages?(ws)
    return ws
  }

  /// A name for a workspace made for `pages` until Dew Agent names it: the first web page's site ("github.com"), else "New
  /// workspace" (a New Page's `dew://newpage` is no site).
  static func provisionalTitle(for pages: [BrowserTab]) -> String {
    let host = pages.lazy.compactMap { page -> String? in
      guard let url = page.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
      return url.host()
    }.first { !$0.isEmpty }
    guard var host else { return "New workspace" }
    if host.hasPrefix("www.") { host.removeFirst(4) }
    return host
  }

  /// A new workspace in the person's own style, holding nothing yet: a drop on "+", Move › Create new workspace and a new
  /// window with every workspace shown make it as W does, never a throwaway quick workspace. Named
  /// by the caller, or left for the person to name.
  @discardableResult
  public func createUntitledWorkspace(tabs: [BrowserTab] = [], goTo: Bool = true, editTitle: Bool = true) -> Workspace {
    createWorkspace(title: "", icon: "", tabs: tabs, goTo: goTo, editTitle: editTitle && goTo)
  }

  /// ⇧W / ⌃W / ⇧⌘N, "New incognito workspace", the move modal: an incognito workspace (private + auto-closing) with a
  /// random title and emoji, preferably a pair no workspace has (the tile and title show the incognito hat and glasses
  /// beside the name).
  @discardableResult
  public func createPrivateWorkspace(goTo: Bool = true) -> Workspace {
    let existing = library.workspaces + library.archivedWorkspaces
    let pick = RandomWorkspaceNames.pick(titles: library.workspaces.compactMap(\.title),
                                         avoiding: (existing.compactMap(\.title), existing.compactMap(\.icon)))
    return createWorkspace(title: pick.title, icon: pick.icon, isPrivate: true, closesWhenEmpty: true, goTo: goTo)
  }

  /// Rename / icon / settings; a user edit keeps an incognito workspace that closed when emptied. Not Quick or Agents:
  /// their name, icon, profile and privacy are Dew's. A profile change (Incognito, or `ownProfile`: a
  /// profile of its own, keyed by the workspace's id, or back on Personal) applies at once: the workspace's open pages
  /// move to the new profile. An incognito workspace keeps its profile for when it
  /// isn't any more (`ownProfile` is ignored meanwhile).
  public func editWorkspace(_ ws: Workspace, title: String? = nil, icon: String? = nil, iconURL: URL?? = nil,
                            ownProfile: Bool? = nil, isPrivate: Bool? = nil, userInitiated: Bool = true) {
    guard !ws.isQuick, !ws.isAgents else { return }
    let profileBefore = ws.persistentProfile, parentBefore = ws.privateParentID
    let wasPrivate = ws.isPrivate
    if let title { ws.title = title }
    if let icon { ws.icon = icon }
    let firstNamed = ws.liveState.awaitsFirstName && ws.title?.trimmingCharacters(in: .whitespaces).isEmpty == false
    if firstNamed { ws.liveState.awaitsFirstName = false }
    if let iconURL { ws.iconURL = iconURL }
    // The tour's Playground is never incognito and stays on Personal: its pages (what the person opened there too) go
    // back to an ordinary workspace when it's put away, which a page can't do across the private browsing boundary.
    if let isPrivate, !ws.isPlayground { ws.isPrivate = isPrivate }
    if ws.isPrivate && !wasPrivate {
      sidePageMemory.workspaceTurnedPrivate(ws.id)
      pagesTurnedPrivate(ws.tabs)
      onWorkspaceTurnedPrivate?(ws)
    } else if !ws.isPrivate && wasPrivate && sidePageMemory.isOpen(ws) {
      sidePageMemory.setOpen(true, for: ws)
    }
    if let ownProfile, !ws.isPrivate, !ws.isPlayground { ws.profileID = ownProfile ? (ws.profileID ?? ws.id) : nil }
    if userInitiated { ws.closesWhenEmpty = false }
    workspaceProfileChanged(ws, from: profileBefore, parent: parentBefore)
    onWorkspaceEdited?(ws)
    if firstNamed { onNamedAfterCreating?(ws) }
  }

  /// Esc on a workspace's name field: it closes, and a new workspace (never named, nothing in it but a fresh New Page) is
  /// canceled: deleted, with no Undo, as nothing was put in it (an icon or colors picked go with it). An unnamed
  /// workspace that holds pages (a new window's whose name field a click closed, the one Dew makes for a window left
  /// without one) keeps them: Esc only closes the field. It took the workspace and every page in it, with no Undo.
  public func cancelNaming(_ ws: Workspace) {
    ws.liveState.editingAttribute = nil
    guard ws.title?.isEmpty != false, ws.onlyContainsFreshNewPage, ws.folders.isEmpty else { return }
    deleteWorkspace(ws, undoable: false)
  }

  /// Puts a workspace on a profile (nil or `BrowserProfile.personalID`: Personal). Its open pages move to it at once; an
  /// incognito workspace goes there when Incognito is turned off.
  public func setProfile(_ profileID: UUID?, for ws: Workspace) {
    guard !ws.isQuick, !ws.isAgents, !ws.isPlayground else { return }
    let profileBefore = ws.persistentProfile, parentBefore = ws.privateParentID
    ws.profileID = profileID
    workspaceProfileChanged(ws, from: profileBefore, parent: parentBefore)
    onWorkspaceEdited?(ws)
  }

  /// `parentBefore`: its private pages' parent before (`Workspace.privateParentID`); a private workspace moved to
  /// another profile moves its pages too.
  private func workspaceProfileChanged(_ ws: Workspace, from profileBefore: ProfileKind?, parent parentBefore: String?) {
    guard ws.persistentProfile != profileBefore || (ws.isPrivate && ws.privateParentID != parentBefore) else { return }
    // The workspace shows another set of favorites: an open one gives the main pane back to its page.
    if ws === library.currentWorkspace, library.activeFavorite != nil, library.activeFavorite?.favoriteScope != ws.favoriteScope { leaveFavorite() }
    fx.workspaceProfileDidChange(ws)
    // Its threads' pages in Agents follow it into incognito (private handling wins); their profile otherwise stays
    // the one they were started on.
    if !ws.isAgents, library.agentThreads.contains(where: { $0.sourceWorkspaceID == ws.id }),
       let hub = library.workspaces.first(where: \.isAgents) {
      fx.workspaceProfileDidChange(hub)
    }
    unloadUnshownFavorites()
    // A profile's sites from before rules waited for a workspace: they're its rules now (as when one is made on it).
    library.adoptLegacyLinkRules()
    offerLinkRuleMoveIfAny(to: ws)
  }

  public func moveWorkspace(_ ws: Workspace, to index: Int) {
    // Dew's own keep their places, after the person's (`Workspace.specialRank`).
    guard !ws.isSpecial else { return }
    library.removeFromWorkspaces(ws)
    library.insertIntoWorkspaces(ws, at: index)
  }

  public func moveWorkspaceUp(_ ws: Workspace) {
    guard let i = MoveWorkspaceUseCase.targetIndexMovingUp(ws, in: library) else { return }
    moveWorkspace(ws, to: i)
  }

  public func moveWorkspaceDown(_ ws: Workspace) {
    guard let i = MoveWorkspaceUseCase.targetIndexMovingDown(ws, in: library) else { return }
    moveWorkspace(ws, to: i)
  }

  public func moveWorkspace(_ ws: Workspace, relativeTo other: Workspace, isAbove: Bool) {
    guard let (oldIndex, newIndex) = MoveWorkspaceUseCase.adjustedIndex(moving: ws, relativeTo: other, isAbove: isAbove, in: library) else { return }
    if newIndex != oldIndex { moveWorkspace(ws, to: newIndex) }
  }

  /// An incognito workspace is archived like any other now that they're kept: it stays incognito in Archived Workspaces
  /// (saved with only what reopens it, `SessionStore.record(for:)`; never synced or offered to normal workspaces' Lazy
  /// Search) and comes back incognito.
  public func archiveWorkspace(_ ws: Workspace) {
    guard !ws.isBuiltIn, let originalIndex = library.workspaces.firstIndex(of: ws) else { return }
    if !ws.isPrivate {
      Analytics.capture(.workspaceArchived)
      hints.signal(.workspaceArchived)
    }
    let tabs = ws.tabs
    for tab in tabs { fx.unload(tab) }
    let detached = WorkspaceArchivalUseCase.detachPagePreferences(for: ws, in: library)
    if library.currentWorkspace === ws { goToLastAccessedWorkspace() }
    if library.currentWorkspace === ws, let fallback = WorkspaceArchivalUseCase.fallbackCurrentWorkspace(in: library),
       !library.isShownInOtherWindow(fallback) { switchWorkspace(to: fallback) }
    WorkspaceArchivalUseCase.archive(ws, in: library)
    let hadSideOpen = sidePageMemory.isOpen(ws)
    sidePageMemory.forget(ws.id)
    unloadUnshownFavorites()
    // The whole workspace, its pages as they were.
    fx.registerUndo(title: "Workspace archived", menuName: "Archive Workspace", stack: false, scope: .orderOf([ws]), undo: { [weak self] in
      guard let self, ws.archivedTimestamp != nil else { return }
      WorkspaceArchivalUseCase.restoreArchived(ws, in: self.library, originalIndex: originalIndex)
      WorkspaceArchivalUseCase.reattach(detached, to: ws)
      if hadSideOpen { self.sidePageMemory.setOpen(true, for: ws) }
      self.goToWorkspace(ws, opensNewPage: false)
    }, cleanup: nil)
    fx.present(toast: .init(title: "Workspace archived", subtitle: ws.titleWithIcon(), icon: "archivebox.fill", showsUndo: true))
  }

  public func unarchiveWorkspace(_ ws: Workspace) {
    guard library.archivedWorkspaces.contains(ws) else { return }
    for tab in ws.tabs { tab.liveState.pendingDeletion = false }
    WorkspaceArchivalUseCase.unarchive(ws, in: library)
    goToWorkspace(ws, opensNewPage: false)
  }

  public func deleteWorkspace(_ ws: Workspace, undoable: Bool = true, userInitiated: Bool = true) {
    guard !ws.isBuiltIn else { return }
    if userInitiated, !ws.isPrivate { Analytics.capture(.workspaceDeleted) }
    let originalIndex = library.workspaces.firstIndex(of: ws)
    let wasArchived = ws.archivedTimestamp != nil
    for tab in ws.tabs { fx.unload(tab) }
    let detached = WorkspaceArchivalUseCase.detachPagePreferences(for: ws, in: library)
    // Its "always open in" rules go with it (nothing is kept); Undo brings them back, and the
    // Preferred workspace for links from other apps when it was this one.
    let rules = library.removeLinkRules(forWorkspace: ws.id)
    if library.currentWorkspace === ws { goToLastAccessedWorkspace() }
    if library.currentWorkspace === ws, let fallback = WorkspaceArchivalUseCase.fallbackCurrentWorkspace(in: library),
       !library.isShownInOtherWindow(fallback) { switchWorkspace(to: fallback) }
    WorkspaceArchivalUseCase.remove(ws, from: library)
    let hadSideOpen = sidePageMemory.isOpen(ws)
    sidePageMemory.forget(ws.id)
    if library.currentWorkspace === ws {
      library.currentWorkspace = library.workspaces.first { !library.isShownInOtherWindow($0) } ?? library.workspaces.first
    }
    forgetClosedPages(of: ws)
    unloadUnshownFavorites()
    guard undoable, let originalIndex else { return }
    // The whole workspace, its pages as they were.
    fx.registerUndo(title: "Workspace deleted", menuName: "Delete Workspace", stack: false, scope: .orderOf([ws]), undo: { [weak self] in
      guard let self else { return }
      if wasArchived { self.library.addToArchivedWorkspaces(ws) } else { self.restoreDeletedWorkspace(ws, at: originalIndex) }
      self.library.insertLinkRules(rules)
      WorkspaceArchivalUseCase.reattach(detached, to: ws)
      if hadSideOpen { self.sidePageMemory.setOpen(true, for: ws) }
      self.goToWorkspace(ws, opensNewPage: false)
    }, cleanup: nil)
    if userInitiated {
      fx.present(toast: .init(title: "Workspace deleted", subtitle: ws.titleWithIcon(), icon: "trash.fill", sentiment: .negative, showsUndo: true))
    }
  }

  private func restoreDeletedWorkspace(_ ws: Workspace, at index: Int) {
    library.insertIntoWorkspaces(ws, at: WorkspaceArchivalUseCase.restoreIndex(forOriginalIndex: index, in: library))
    for tab in ws.tabs { tab.liveState.pendingDeletion = false }
  }

  /// "Clean up" (tornado): marks every unpinned page as done; one ⌘Z restores all.
  /// Clear: marks as done the pages under the hairline that aren't pinned, the split screen's too
  /// (`PinnedSection.clearTargets`). The Pinned section stays as it is, unpinned subpages of its pages included, and so
  /// do the pages open in the panes (`PinnedSection.closedByClear`): an open subpage of a page that goes is let go of, as
  /// a pinned one is, and its page's Undo takes it back.
  public func clearWorkspace(_ ws: Workspace, userInitiated: Bool = true) {
    let targets = PinnedSection.clearTargets(in: ws)
    // One Undo, started by the first page that registers a step (the shown unused New Page goes with none): never
    // stacked onto an older, unrelated one.
    var batch = false
    for tab in targets where tab.workspace === ws {
      if removingTab(tab, userInitiated: false, stackUndo: batch, sparingOpen: true) { batch = true }
    }
    if userInitiated, !targets.isEmpty, !ws.isPrivate { Analytics.capture(.workspaceCleanedUp(pages: targets.count)) }
    if userInitiated && !targets.isEmpty {
      hints.signal(.workspaceCleared)
      fx.present(toast: .init(title: "Cleaned up \(targets.count) \(targets.count == 1 ? "page" : "pages")", icon: "tornado", sentiment: .positive, showsUndo: true))
    }
  }

  public func confirmClearWorkspace(_ ws: Workspace) {
    let count = PinnedSection.clearTargets(in: ws).count
    fx.present(confirmation: .init(
      title: "sweep sweep",
      message: "**\(count) \(count == 1 ? "page" : "pages")** in **\(ws.titleWithIcon())** will be marked as done. \nDon't worry, open pages\(PinnedSection.isEnabled ? ", pinned pages and everything above the line" : " and pinned pages") will be spared.",
      icon: "🧹",
      buttons: [
        .init(title: "Clean up", style: .main) { [weak self] in self?.clearWorkspace(ws); self?.fx.dismissModal() },
        .init(title: "Cancel", style: .cancel) { [weak self] in self?.fx.dismissModal() }
      ]))
  }

  /// Junk drawer (fixed id, ⚡️, the first of Dew's own; never hidden): where Q goes, and the pages that don't have a
  /// home yet, links from other apps that match no waypoint and pages Dew opens for the account among
  /// them. Personal always, never incognito, never archived or deleted.
  @discardableResult
  public func ensureQuick() -> Workspace { library.ensureQuick() }

  /// Agent hub (fixed id, the Dew mark for its icon, the middle of Dew's own; never hidden): where agents' threads are.
  /// Personal always, never incognito, never archived or deleted.
  @discardableResult
  public func ensureAgents(renamingFormerTitles: Bool = false) -> Workspace {
    library.ensureAgents(renamingFormerTitles: renamingFormerTitles)
  }

  /// "Move this page out of Junk drawer first.": Lock in Junk drawer.
  public static let moveOutOfQuickFirst = "Move this page out of \(Workspace.quickTitle) first."

  /// Ensures there is at least one workspace (first launch / everything deleted).
  @discardableResult
  public func ensureWorkspaceExists() -> Workspace {
    if let current = library.currentWorkspace, library.workspaces.contains(current) { return current }
    let inThisWindow = library.workspaces.filter { !library.isShownInOtherWindow($0) }
    // The person's last workspace gone: Quick; only a first launch makes Home.
    if let first = inThisWindow.first(where: { !$0.isSpecial }) ?? inThisWindow.first(where: \.isQuick) {
      switchWorkspace(to: first)
      return first
    }
    let ws = CreateWorkspaceUseCase().execute(.init(library: library, title: "Home", icon: "🏠"))
    switchWorkspace(to: ws)
    return ws
  }
}

extension Workspace {
  func selectionRemove(_ tab: BrowserTab) {
    if liveState.selection.contains(tab) { liveState.selection.removeAll { $0 === tab } }
  }
}
