import Foundation

/// ⌘Z for the moves made where the pages stay in view: a drop in the sidebar (a reorder, into or out
/// of a folder or a subpage spot, Main ↔ Side), ⌥J / ⌥K and ⌥→ / ⌥←. One step each, with no toast (toasts stay for what
/// takes a page out of view: done, another workspace).
///
/// Keyboard moves on the same page or selection, each within `moveMergeWindow` of the one before and with nothing else
/// undoable in between:
/// - ⌥J / ⌥K presses, either direction, are one step: its Undo puts the pages back where the run started;
/// - a move that leaves everything as it was before the step it follows (⌥J ×10 then ⌥K ×10, ⌥→ then the ⌥← that
///   reverses it) takes that step off the stack: ⌘Z goes to what came before;
/// - otherwise (⌥← that doesn't reverse ⌥→, a pause past the window) each is a step of its own.
/// ⇧→ / ⇧← (`sendPagesAcross`) keep their own step (`toggleTabInSideView`'s, one for a selection), never joined; the exact
/// reverse within the window takes it off as above (the same rule as ⌥→ / ⌥←).
/// A drop is one step of its own, except that a drop putting everything back as it was before the drop step just before
/// it (within the window, nothing undoable in between) takes that step off the same way: drags cancel too. Drops never
/// join each other, and a drop never joins or takes off a keyboard move's step, nor the other way round.
extension BrowserActions {
  public static let pageMovedTitle = "Page moved"
  /// How long after a keyboard move the next one on the same pages still joins its step (counted from the last press),
  /// and after a drop the drop that reverses it still takes its step off.
  public static let moveMergeWindow: TimeInterval = 5

  /// The kinds of move whose steps join or come off (`keyboardMove`, `undoableDrop`).
  enum MoveKind { case reorder, indent, sideTrip, drop }

  /// The last keyboard move's or drop's step (`keyboardMove`, `sendPagesAcross`, `undoableDrop`).
  struct MoveStep {
    let kind: MoveKind
    let pages: Set<UUID>
    /// The undo stack's `changeCount` right after the step was registered: the same at the next move means nothing
    /// else was registered or undone since.
    let changeCount: Int
    /// The step's last move, which the window counts from.
    var time: Date
    let snapshot: PageMoveSnapshot
  }

  /// Runs `move` on `workspace`'s pages as one undo step: what it changed (order, section, parent, folder, lock, which
  /// page each pane shows) comes back with one ⌘Z, and nothing it calls registers a step of its own (the split screen's
  /// ⇧→ inside a drop to Side, a lock's). Nested in another one, it's part of that one's step. Registers nothing when
  /// nothing moved.
  @discardableResult
  public func undoableMove<T>(in workspace: Workspace, _ move: () -> T) -> T {
    guard undoMuted == 0 else { return move() }
    let snapshot = PageMoveSnapshot(workspace, actions: self)
    let result = mutingUndo(move)
    if snapshot.changed { registerMoveUndo(snapshot, title: Self.pageMovedTitle) }
    return result
  }

  /// A page drop in the sidebar: one step as `undoableMove`, or none when it puts everything back as it was before the
  /// drop step just before it (see above).
  @discardableResult
  public func undoableDrop<T>(in workspace: Workspace, reordering folder: PageFolder? = nil, _ drop: () -> T) -> T {
    guard undoMuted == 0 else { return drop() }
    let now = clock()
    let countBefore = fx.undoChangeCount
    let hoverPreviewBefore = fx.isRightPanelHoverPreview
    let snapshot = PageMoveSnapshot(workspace, actions: self, reordering: folder)
    let result = mutingUndo(drop)
    guard snapshot.changed else { return result }
    // Scope the provisional hover-preview panel adjustment to an actual delivery into Side so Main-only drops keep
    // e2bfe39bf's exact panel snapshot and inverse-reorder coalescing (2026-12-07).
    if hoverPreviewBefore, snapshot.deliveredToSide { snapshot.markPanelClosedBeforeDrop() }
    if let last = stepJustBefore(in: workspace, countBefore: countBefore, now: now), last.kind == .drop,
       last.snapshot.isAsBefore(using: self) {
      fx.removeLastUndo()
      moveStep = nil
      return result
    }
    registerMoveUndo(snapshot, title: Self.pageMovedTitle)
    moveStep = fx.undoChangeCount.map { MoveStep(kind: .drop, pages: [], changeCount: $0, time: now, snapshot: snapshot) }
    return result
  }

  /// ⌥J / ⌥K (Move page down / up, a side page's too) on `pages`, in the order given (the command sorts a selection so
  /// it doesn't reshuffle).
  public func movePages(_ pages: [BrowserTab], up: Bool) {
    keyboardMove(.reorder, pages: pages, title: Self.pageMovedTitle) {
      for page in pages { up ? moveTabUp(page) : moveTabDown(page) }
    }
  }

  /// One keyboard move on `pages`: a step of its own, joined to the step before or taking it off (see above).
  func keyboardMove(_ kind: MoveKind, pages: [BrowserTab], title: String, _ move: () -> Void) {
    guard undoMuted == 0, let workspace = pages.first?.workspace else { return move() }
    let key = Set(pages.map(\.id))
    let now = clock()
    let countBefore = fx.undoChangeCount
    let snapshot = PageMoveSnapshot(workspace, actions: self)
    mutingUndo(move)
    guard snapshot.changed else { return }
    if var last = stepJustBefore(in: workspace, countBefore: countBefore, now: now),
       last.kind == .reorder || last.kind == .indent, last.pages == key {
      if last.snapshot.isAsBefore(using: self) {
        // Back where the step started: no step at all.
        fx.removeLastUndo()
        moveStep = nil
        return
      }
      if kind == .reorder, last.kind == .reorder {
        // The step on top is this run's: it already puts the pages back where the run started.
        last.snapshot.noteMoved(by: self)
        last.time = now
        moveStep = last
        return
      }
    }
    registerMoveUndo(snapshot, title: title)
    moveStep = fx.undoChangeCount.map { MoveStep(kind: kind, pages: key, changeCount: $0, time: now, snapshot: snapshot) }
  }

  /// The last move's step when a move in `workspace` at `now`, with the undo stack at `countBefore` before it, follows
  /// it: nothing undoable registered or undone since, and within the window of its last move.
  private func stepJustBefore(in workspace: Workspace, countBefore: Int?, now: Date) -> MoveStep? {
    guard let last = moveStep, last.snapshot.workspace === workspace, let countBefore, last.changeCount == countBefore,
          now.timeIntervalSince(last.time) <= Self.moveMergeWindow else { return nil }
    return last
  }

  /// ⇧→ / ⇧← made by the person on `pages` (those not in that section already, in this order: a subpage that went with
  /// its page is skipped): `toggleTabInSideView`'s round trip and its own Undo, one step for all of them. When they put
  /// everything back as it was before the ⇧→ / ⇧← step just before (split screen included), within the window and with
  /// nothing undoable in between, both steps come off. Never joined to another step.
  public func sendPagesAcross(_ pages: [BrowserTab], toSide: Bool) {
    guard let workspace = pages.first?.workspace else { return }
    let now = clock()
    let countBefore = fx.undoChangeCount
    let snapshot = undoMuted == 0 ? PageMoveSnapshot(workspace, actions: self) : nil
    var sent = false
    for page in pages where page.workspace != nil && page.displayInSideView != toSide {
      toggleTabInSideView(page, roundTrip: true, stackUndo: sent)
      sent = true
    }
    guard sent, let snapshot, let countBefore, fx.undoChangeCount != countBefore else { return }
    if let last = stepJustBefore(in: workspace, countBefore: countBefore, now: now), last.kind == .sideTrip,
       last.snapshot.isAsBefore(using: self) {
      fx.removeLastUndo()
      fx.removeLastUndo()
      moveStep = nil
      return
    }
    let key = Set(pages.map(\.id))
    moveStep = fx.undoChangeCount.map { MoveStep(kind: .sideTrip, pages: key, changeCount: $0, time: now, snapshot: snapshot) }
  }

  /// The row menu's Indent / Remove indents on a selection: one step for all of them.
  public func indentPages(_ pages: [BrowserTab], indent: Bool) {
    guard let workspace = pages.first?.workspace else { return }
    undoableMove(in: workspace) {
      for page in pages where page.isSubTab != indent {
        indent ? makeSubtab(page, canUndo: false) : removeSubtab(page, canUndo: false)
      }
    }
  }

  /// `body` with every undo it registers dropped: its caller's one step covers it.
  /// Attaching or separating a pair (`attach`, `detach`): one step titled `title`, with the move to Side and the panes it
  /// changed.
  @discardableResult
  func undoablePairing<T>(in workspace: Workspace, title: String, _ body: () -> T) -> T {
    guard undoMuted == 0 else { return body() }
    let snapshot = PageMoveSnapshot(workspace, actions: self)
    let result = mutingUndo(body)
    if snapshot.changed { registerMoveUndo(snapshot, title: title) }
    return result
  }

  func mutingUndo<T>(_ body: () -> T) -> T {
    undoMuted += 1
    defer { undoMuted -= 1 }
    return body()
  }

  private func registerMoveUndo(_ snapshot: PageMoveSnapshot, title: String) {
    snapshot.noteMoved(by: self)
    let menuName = switch title {
    case "Made subpage": "Make Subpage"
    case "Removed subpage": "Remove Subpage"
    case "Paired": "Pair Pages"
    case "Separated": "Separate Pages"
    default: "Move Page"
    }
    // The workspace's whole page list (order, sections, parents, folders, panes) as it was.
    fx.registerUndo(title: title, menuName: menuName, stack: false, scope: .orderOf([snapshot.workspace]), undo: { [weak self] in
      guard let self else { return }
      self.mutingUndo { snapshot.restore(using: self) }
    }, cleanup: nil)
  }
}

/// Where a workspace's pages were before a move made in place, and which page each pane showed, for its Undo
/// (`BrowserActions.undoableMove`, `movePages`): one capture, one restore.
@MainActor
final class PageMoveSnapshot {
  private let pages: PinSnapshot
  /// Each page's subpages shown or folded (a drop unfolds the page it moves, and the page above a subpage it takes out).
  private let collapsed: [(tab: BrowserTab, collapsed: Bool)]
  /// The main page each side page was attached to (a page leaving Side lets go of it, `BrowserTab.displayInSideView`).
  private let attached: [(tab: BrowserTab, to: UUID?)]
  private var before: Panes
  /// The panes as the move left them: Undo puts a pane back only when it still shows what the move left there (a page
  /// picked since stays).
  private var after: Panes
  private let reorderedFolder: PageFolder?
  private var reorderedFolderAfter: (anchor: FolderAnchor, pinned: Bool, membershipRevision: UUID)?
  private var movedFolderOrder = false

  weak var workspace: Workspace? { pages.workspace }

  private struct Panes {
    weak var primary: BrowserTab?
    weak var secondary: BrowserTab?
    var focusedOn: FocusedPane
    /// The window's right panel, for the current workspace only (the split screen a drop to Side opened).
    var panel: RightPanelShown?

    @MainActor init(_ workspace: Workspace, actions: BrowserActions) {
      primary = workspace.primaryTab
      secondary = workspace.secondaryTab
      focusedOn = workspace.liveState.focusedOn
      panel = actions.library.currentWorkspace === workspace ? actions.fx.rightPanelShown : nil
    }
  }

  init(_ workspace: Workspace, actions: BrowserActions, reordering folder: PageFolder? = nil) {
    pages = PinSnapshot(workspace)
    reorderedFolder = folder
    collapsed = workspace.tabs.map { ($0, $0.collapseChildren) }
    attached = workspace.tabs.map { ($0, $0.attachedToID) }
    before = Panes(workspace, actions: actions)
    after = before
  }

  /// Whether any page's place, section, parent, folder, lock or pair isn't what it was, or a folder's place or lock.
  var changed: Bool {
    guard let workspace else { return false }
    let folders = pages.folders
    return !workspace.tabs.elementsEqual(folders.order, by: ===)
      || pages.pinsChanged
      || attached.contains { $0.tab.workspace === workspace && $0.tab.attachedToID != $0.to }
      || pages.pages.contains { $0.tab.parent !== $0.parent || $0.tab.displayInSideView != $0.side }
      || folders.memberships.contains { $0.tab.membership != $0.membership }
      || (reorderedFolder != nil && !workspace.folders.elementsEqual(folders.savedFolderOrder(in: workspace), by: ===))
      || folders.folders.contains { $0.folder.anchor != $0.anchor }
      || folders.dividerAnchors.contains { $0.divider.anchor != $0.anchor }
  }

  /// True when this drop actually delivered a page into Side (a Main page moved to Side, or a paired Side page detached
  /// onto Side).
  var deliveredToSide: Bool {
    guard let workspace else { return false }
    return pages.pages.contains { $0.tab.workspace === workspace && !$0.side && $0.tab.displayInSideView }
      || attached.contains { $0.tab.workspace === workspace && $0.to != nil && $0.tab.attachedToID == nil && $0.tab.displayInSideView }
  }

  /// Records that the right panel was closed before a drag that had only opened a provisional hover preview (`showHover`),
  /// so Undo of an actual Side delivery closes the split screen (2026-12-07).
  func markPanelClosedBeforeDrop() {
    if let panel = before.panel, panel.showing {
      before.panel = RightPanelShown(showing: false, view: panel.view)
    }
  }

  /// Everything as before the move: the pages (`changed`), the page each pane shows and the window's right panel (a
  /// drop to Side's drop area opens the split screen; the drop back by Main's only shows Side home).
  func isAsBefore(using actions: BrowserActions) -> Bool {
    guard let workspace else { return false }
    let now = Panes(workspace, actions: actions)
    return !changed && now.primary === before.primary && now.secondary === before.secondary && now.panel == before.panel
  }

  func noteMoved(by actions: BrowserActions) {
    guard let workspace else { return }
    after = Panes(workspace, actions: actions)
    if let reorderedFolder, reorderedFolder.workspace === workspace {
      reorderedFolderAfter = (reorderedFolder.anchor, reorderedFolder.isPinned, reorderedFolder.workspaceMembershipRevision)
      movedFolderOrder = !workspace.folders.elementsEqual(pages.folders.savedFolderOrder(in: workspace), by: ===)
    }
  }

  func restore(using actions: BrowserActions) {
    guard let workspace else { return }
    if let reorderedFolder {
      restoreEmptyFolder(reorderedFolder, in: workspace)
      return
    }
    let current = Panes(workspace, actions: actions)
    let primaryBack = current.primary === after.primary && before.primary !== after.primary
    let secondaryBack = current.secondary === after.secondary && before.secondary !== after.secondary
    let focusBack = current.focusedOn == after.focusedOn
    let panelBack = current.panel != nil && current.panel == after.panel && before.panel != after.panel
    // The right panel as the move left it: not closed or changed by hand since.
    let panelUntouched = current.panel == after.panel
    // Sections first, set straight (a page and its subpages), not through ⇧→, which would place them anew; then the
    // locks, parents, folders and order as they were.
    for page in pages.pages where page.tab.workspace === workspace && page.tab.displayInSideView != page.side {
      page.tab.displayInSideView = page.side
    }
    pages.restore(keepingAdditions: true)
    // The main pages whose pair the undo changes (each page's main now, and the one it goes back to).
    let mainsBack = Set(attached.filter { $0.tab.workspace === workspace && $0.tab.attachedToID != $0.to }
      .flatMap { [$0.tab.attachedToID, $0.to].compactMap { $0 } })
    for (tab, to) in attached where tab.workspace === workspace && tab.attachedToID != to { tab.attachedToID = to }
    for (tab, folded) in collapsed where tab.workspace === workspace && tab.collapseChildren != folded {
      tab.collapseChildren = folded
    }
    // Each pane on a page of its own section: what it showed before the move where the move changed it, else (a page
    // picked since went back to the other section) the first page there.
    // (Not a page gone since: an unused New Page the move pruned stays gone.)
    let here: (BrowserTab) -> Bool = { $0.workspace === workspace && !$0.liveState.pendingDeletion }
    let mainOK: (BrowserTab?) -> Bool = { $0.map { here($0) && !$0.displayInSideView } ?? true }
    let sideOK: (BrowserTab?) -> Bool = { $0.map { here($0) && $0.displayInSideView } ?? true }
    // A pane still on a page that went back to the other section lets go of it first, without `setPrimary` /
    // `setSecondary`'s clean-up: an unused New Page there is the page coming back, not one left behind (as
    // `sideLetsGo` does for the drop).
    let primaryLost = !mainOK(workspace.primaryTab), secondaryLost = !sideOK(workspace.secondaryTab)
    if primaryLost { workspace.primaryTab = nil }
    if secondaryLost { workspace.secondaryTab = nil }
    if primaryBack, mainOK(before.primary) {
      actions.setPrimary(before.primary, in: workspace, followsPair: false)
    } else if primaryLost {
      actions.setPrimary(mainOK(before.primary) ? before.primary : nil, in: workspace, followsPair: false)
    }
    if secondaryBack, sideOK(before.secondary) {
      actions.setSecondary(before.secondary, in: workspace)
    } else if secondaryLost {
      actions.setSecondary(sideOK(before.secondary) ? before.secondary : workspace.secondaryTabs.first, in: workspace)
    }
    // Let go of above with no Side page to take its place: Side home, as `setSecondary(nil)` shows (it does nothing
    // when the pane is already empty).
    if secondaryLost, workspace.secondaryTab == nil { actions.fx.showSideHome() }
    if focusBack { workspace.liveState.focusedOn = before.focusedOn }
    if panelBack, let panel = before.panel { actions.fx.restoreRightPanel(panel) }
    // The pairs as they were: the main page shown, its pair changed back, brings its side page (`followPair`), unless the
    // undo put the right panel back as it was or the panel changed since (a split screen closed stays closed); a side
    // page put back beside a main page it isn't paired with (another page picked since) lets go of it, as leaving a pair
    // does; and a main page shown with no pair keeps no panel to go back to (`beforePair`).
    if let main = workspace.primaryTab, mainsBack.contains(main.id) {
      if !panelBack, panelUntouched {
        actions.followPair(from: nil, to: main, in: workspace)
      } else if workspace.secondaryTab == nil, let side = workspace.attachedSide(of: main) {
        // Side empty: its pair's page goes back in, the panel left as it is.
        actions.setSecondary(side, in: workspace)
      }
    }
    actions.letGoOfAttached(in: workspace, panel: nil)
    if workspace.primaryTab.flatMap({ workspace.attachedSide(of: $0) }) == nil { workspace.liveState.beforePair = nil }
  }
}

extension PageMoveSnapshot {
  /// An empty-folder drop changes only that folder's placement. Later edits to the surrounding pages and folders stay (2026-12-07).
  private func restoreEmptyFolder(_ folder: PageFolder, in workspace: Workspace) {
    guard folder.workspace === workspace, let after = reorderedFolderAfter,
          folder.workspaceMembershipRevision == after.membershipRevision else { return }
    if movedFolderOrder { pages.folders.restoreOrder(of: folder, in: workspace) }
    if let before = pages.folders.folders.first(where: { $0.folder === folder })?.anchor, folder.anchor == after.anchor {
      folder.setAnchor(before)
    }
    if let before = pages.folderPins.first(where: { $0.folder === folder })?.pinned,
       folder.isPinned == after.pinned, before != after.pinned {
      let sidePages = Set(pages.pages.filter(\.side).map { $0.tab.id })
      let dormantMembers = Set(pages.folders.memberships.compactMap { saved in
        saved.membership?.folderID == folder.id && sidePages.contains(saved.tab.id) ? saved.tab.id : nil
      })
      // A Side member present at pickup never took the folder's new pin. Any other current member can depend on it.
      guard !workspace.tabs.contains(where: {
        $0.folderID == folder.id && (!$0.displayInSideView || !dormantMembers.contains($0.id))
      }) else { return }
      folder.isPinned = before
    }
  }
}
