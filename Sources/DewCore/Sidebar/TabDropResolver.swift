import Foundation

/// Applies a finished drag, through `BrowserActions`, in one pass.
///
/// Multi-drops are applied as a batch that keeps selection order (never reversed at the end of a list); workspace-tile
/// and "+" drops move ROOTS only (children travel with their parent instead of being flattened) and clear the SOURCE
/// selection; the "> 3 mini-windows" alert counts roots and its "Open N pages" button works (selection captured before
/// reset).
@MainActor
public enum TabDropResolver {
  public enum Outcome: Equatable {
    case reordered
    case sectionChanged
    case movedToWorkspace
    case createdWorkspace
    case madeFavorite
    case unfavorited
    case splitScreenToggled
    case attached
    /// Held on a page's row: a folder of them was made there (its rename starts), or they went into its folder.
    case madeFolder(UUID)
    case miniWindows(count: Int)
    case miniWindowConfirmationRequested
    case cancelled
  }

  /// Drop on a tab row / "New Page" target (uses the session's projected slot and indent state).
  @discardableResult
  public static func dropOnList(_ session: TabDragSession, actions: BrowserActions) -> Outcome {
    // Held over the middle of a Main page's row until it lit (`TabDragSession.updateAttach`): a folder with it. Let go
    // before it lit, it lands in the slot shown (`attachDwell`).
    if let target = session.attachTarget { return dropOnPage(target, session: session, actions: actions) }
    // Held on a folder's row until it lit (`TabDragSession.updateFolderHold`): into it, at its end, one Undo.
    if let folder = session.folderTarget { return dropIntoFolder(folder, session: session, actions: actions) }
    // A page of another workspace released on this workspace's rows: they can't take it (it would get a parent in the
    // other workspace), so it stays where it was. The workspace's tile moves it.
    if let slotWorkspace = session.draggedPosition?.tab.workspace, slotWorkspace !== session.workspace {
      return .cancelled
    }
    // Agents: only a thread's own pages, among its pages, checked for the whole selection at the drop as at the hover
    // (`AgentHub.accepts`).
    if session.workspace?.isAgents == true {
      guard let slot = session.draggedPosition, AgentHub.accepts(session, over: slot.tab, above: slot.above, library: actions.library) else {
        return .cancelled
      }
    }
    if let folder = session.draggedFolder { return dropFolder(folder, session: session, actions: actions) }
    if let divider = session.draggedDivider { return dropDivider(divider, session: session, actions: actions) }
    return undoableDrop(session, actions) { dropPages(session, actions: actions) }
  }

  /// A drop is one Undo, with no toast (every page move is undoable; toasts only for what takes a page
  /// out of view): the pages' order, sections, parents, folders and locks, and which page each pane showed, as they were
  /// (`BrowserActions.undoableDrop`; a drop straight back takes the step off). What the drop runs through registers
  /// nothing of its own (⇧→ for a drop to Side, a lock across the hairline). Not around a divider's drop or a folder merged into another: those register their own
  /// (`BrowserActions.moveDivider`, `mergeFolder`), and a folder they make or remove is theirs to undo.
  private static func undoableDrop(_ session: TabDragSession, _ actions: BrowserActions, _ drop: () -> Outcome) -> Outcome {
    guard let workspace = session.workspace else { return drop() }
    return actions.undoableDrop(in: workspace) {
      let detachedPair = session.draggingTab?.attachedToID != nil
      leavePair(session)
      let outcome = drop()
      // A paired Side page dragged out of its pair onto Side stays in Side, shown with the split screen open (2026-12-07).
      // Keep an already-selected carried Side page (e.g. a fresh New Page companion) instead of replacing and pruning it.
      if detachedPair, let tab = session.draggingTab, tab.displayInSideView, tab.workspace === workspace {
        if workspace.secondaryTab.map({ session.isSelected($0) }) != true {
          actions.setSecondary(tab, in: workspace)
        }
        actions.fx.setSplitScreen(open: true)
      }
      unpinInSide(session, actions: actions)
      return outcome
    }
  }

  /// The dragged pages that end in the Side section, out of a pair too (`leavePair`), let go of their pins and their
  /// subpages' (`PinnedSection.canPin`). In the drop's Undo.
  private static func unpinInSide(_ session: TabDragSession, actions: BrowserActions) {
    for tab in session.roots where tab.workspace != nil && tab.displayInSideView && !PinnedSection.canPin(tab) {
      actions.unpinGoingToSide(tab, withSubpages: true)
    }
  }

  /// A side page dragged out of its pair (its row's right half, `PairedSideHalf`) lets go of it wherever it lands, in
  /// the drop's own Undo.
  private static func leavePair(_ session: TabDragSession) {
    if let tab = session.draggingTab, tab.attachedToID != nil { tab.attachedToID = nil }
  }

  /// The pages (the selection's roots) dropped on Main page `target`'s row make a folder with it: right after it and
  /// its subpages, then a folder of it and them where it was, named "New Folder". A page in a folder isn't held
  /// (`TabDragSession.updateAttach`: folders don't nest). From Side too (they come to Main), a side page leaving its
  /// pair. One Undo: the pages' places and the folder made.
  static func dropOnPage(_ target: BrowserTab, session: TabDragSession, actions: BrowserActions) -> Outcome {
    guard let workspace = target.workspace, FolderLayout.isMain(target), !session.isSelected(target) else { return .cancelled }
    let moves = PageMoveSnapshot(workspace, actions: actions)
    var made: PageFolder?
    actions.mutingUndo {
      leavePair(session)
      let slot = DropSlot(tab: workspace.runEnd(of: target), above: false)
      _ = dropPages(session, actions: actions, at: slot, sub: false)
      if FolderLayout.membership(of: target) == nil, case .folder(let folder)? = actions.group([target] + session.roots) { made = folder }
    }
    guard moves.changed || made != nil else { return .cancelled }
    moves.noteMoved(by: actions)
    // Its Undo: the pages back, and only the folder this drop made goes (one made since stays).
    actions.fx.registerUndo(title: made == nil ? "Page moved" : "Folder made", menuName: made == nil ? "Move Page" : "Make Folder",
                            stack: false, scope: .orderOf([workspace]), undo: { [weak actions, weak workspace, weak made] in
      guard let actions else { return }
      actions.mutingUndo {
        moves.restore(using: actions)
        if let made, let workspace, workspace.folders.contains(made) {
          for page in workspace.tabs where page.folderID == made.id { page.setMembership(nil) }
          workspace.removeFolder(made)
          FolderLayout.normalize(workspace)
        }
      }
    }, cleanup: nil)
    return made.map { .madeFolder($0.id) } ?? .reordered
  }

  /// The roots at `slot` (the drag's slot by default), as subpages or not (`sub`: the drag's indent by default).
  private static func dropPages(_ session: TabDragSession, actions: BrowserActions, at first: DropSlot? = nil,
                                sub forced: Bool? = nil) -> Outcome {
    let roots = session.roots
    let start = first ?? session.draggedPosition
    var slot = start
    for (i, tab) in roots.enumerated() {
      let sub = forced ?? session.draggedIsSubTab ?? tab.isSubTab
      drop(tab, slot: slot, sub: sub, actions: actions, excluded: { session.isSelected($0) })
      // Out of a subpage, in Main: the slot's folder section (a subpage is in its parent's). In the split screen it keeps
      // its folder, for when it comes back (as a drop on their section does).
      if let slot, tab.parent == nil, FolderLayout.isMain(tab) { tab.setMembership(slot.membership) }
      settlePin(of: tab, at: slot, actions: actions)
      tab.collapseChildren = false
      // Batch: each following root lands right after the previous one and its subpages (keeps selection order), in the
      // same section. After the page itself, the next one went between it and its subpages at the end of a list.
      if i < roots.count - 1, tab.workspace != nil {
        slot = DropSlot(tab: tab.workspace?.runEnd(of: tab) ?? tab, above: false, membership: slot?.membership, pinned: slot?.pinned)
      }
    }
    // A folder without pages that was next to them stays where the drag showed it (with a slot; without one they're
    // in their places).
    if let workspace = session.workspace {
      if let start {
        FolderLayout.normalize(workspace, away: .init(pages: Set(session.selectedTabs.map(\.id)), aboveSlot: start.above))
      } else {
        FolderLayout.normalize(workspace)
      }
    }
    return .reordered
  }

  /// A page dropped in Main takes the lock of the side of the hairline it landed on (`PinnedSection`: the pinned pages
  /// are their own section): pinned above it, with the address it has, and unpinned under it. A subpage keeps its own
  /// lock under a page above the hairline, and loses it under one that isn't. In the split screen nothing is pinned
  /// (`unpinInSide`).
  static func settlePin(of tab: BrowserTab, at slot: DropSlot?, actions: BrowserActions) {
    guard PinnedSection.isEnabled else {
      // Classic sidebar, as before the Pinned section: with "Keep pinned pages on top", a page dropped among the other
      // kind takes their lock.
      if actions.preferences.orderedPinnedTabList { actions.reorderForPinnedList(tab, activelyFix: true) }
      return
    }
    guard let slot, FolderLayout.isMain(tab) else { return }
    if let parent = tab.parent {
      if tab.pinned, !(FolderLayout.isMain(parent) && PinnedSection.contains(parent)) { actions.applyPin(false, to: tab) }
    } else if slot.membership != nil {
      actions.applyPin(slot.pinned, to: tab)   // into a folder: its lock, as a folder's lock names none of its pages
    } else {
      actions.applyDroppedPin(slot.pinned, to: tab)
    }
  }

  /// A folder dragged by its row, released on a slot: its pages go there in their order, still in it, so the folder
  /// moves with them; in another folder it becomes a divider right there (one level of folders), taking no page, its
  /// pages moved by `mergeFolder` (so its undo puts them back where they were). One without pages goes to the slot's
  /// place by its anchor (`FolderLayout.anchor(at:)`, where the drag showed it), with the lock of the slot's side.
  static func dropFolder(_ folder: PageFolder, session: TabDragSession, actions: BrowserActions) -> Outcome {
    guard let first = session.draggedPosition, let workspace = folder.workspace else { return .cancelled }
    if let m = first.membership, let target = workspace.folder(withID: m.folderID), target !== folder {
      actions.mergeFolder(folder, into: target, at: FolderLayout.gap(at: first, excluding: { session.isSelected($0) }))
      return .reordered
    }
    if session.draggingTab == nil {
      return undoableDrop(session, actions) {
        actions.applyPin(first.pinned, toFolder: folder)
        folder.setAnchor(FolderLayout.anchor(at: first))
        FolderLayout.normalize(workspace)
        return .reordered
      }
    }
    return undoableDrop(session, actions) {
      var slot = first
      for root in session.roots {
        let membership = root.membership
        drop(root, slot: slot, sub: false, actions: actions, excluded: { session.isSelected($0) })
        root.setMembership(membership)
        slot = DropSlot(tab: root.workspace?.runEnd(of: root) ?? root, above: false, membership: first.membership, pinned: first.pinned)
      }
      // Across the hairline: the folder is pinned, or unpinned, with its pages.
      actions.applyPin(first.pinned, toFolder: folder)
      FolderLayout.normalize(workspace)
      return .reordered
    }
  }

  /// A divider dragged by its row, released on a slot: in a folder it goes right there with its pages, taking none
  /// (`moveDivider`); outside folders it becomes a folder there (one level of folders).
  static func dropDivider(_ divider: PageDivider, session: TabDragSession, actions: BrowserActions) -> Outcome {
    guard let slot = session.draggedPosition, let workspace = divider.folder?.workspace else { return .cancelled }
    let gap = FolderLayout.gap(at: slot, excluding: { session.isSelected($0) })
    if let m = slot.membership, let target = workspace.folder(withID: m.folderID) {
      // Back in its place: nothing moves.
      if target === divider.folder, let gap,
         let own = FolderLayout.gap(in: target, divider: divider, atEnd: false, excluding: { session.isSelected($0) }),
         own.below === gap.below, own.last === gap.last {
        return .cancelled
      }
      actions.moveDivider(divider, into: target, at: gap)
    } else {
      actions.makeFolder(of: divider, at: gap, pinned: slot.pinned)
    }
    return .reordered
  }

  /// Drop on a folder without pages (`SidebarDropTarget.folder`), or on a folder's lit row (`TabDragSession.folderTarget`):
  /// the roots go in at its end, with their subpages, in selection order. Side pages come to Main. A dragged folder
  /// becomes a divider there, at the folder's end; a dragged divider goes there.
  @discardableResult
  public static func dropIntoFolder(_ folder: PageFolder, session: TabDragSession, actions: BrowserActions) -> Outcome {
    guard folder.workspace === session.workspace else { return .cancelled }
    if let dragged = session.draggedFolder {
      guard dragged !== folder else { return .cancelled }
      actions.mergeFolder(dragged, into: folder)
      return .reordered
    }
    if let divider = session.draggedDivider {
      actions.moveDivider(divider, into: folder)
      return .reordered
    }
    return undoableDrop(session, actions) {
      actions.move(session.roots, into: folder)
      session.workspace?.liveState.selection = []
      return .reordered
    }
  }

  /// Applies a drop for a single root.
  static func drop(_ tab: BrowserTab, slot: DropSlot?, sub: Bool, actions: BrowserActions, excluded: (BrowserTab) -> Bool = { _ in false }) {
    guard let slot, var overTab = Optional(slot.tab), let ws = overTab.workspace else {
      if sub && !tab.isSubTab { actions.makeSubtab(tab, canUndo: false) }
      if !sub && tab.isSubTab { actions.removeSubtab(tab, canUndo: false) }
      return
    }
    let list = ws.tabList(for: overTab)
    guard let overIndex = list.firstIndex(of: overTab) else { return }

    func moveForDrop(_ tab: BrowserTab, relativeTo target: BrowserTab, isAbove: Bool) {
      let toSide = !tab.displayInSideView && target.displayInSideView
      let wasShownInMain = toSide && (ws.primaryTab === tab || ws.primaryTab?.parent === tab)
      actions.moveTab(tab, relativeTo: target, isAbove: isAbove)
      // Decision 1 (2026-12-07): a background Main page dragged into populated Side opens Side showing it while
      // keeping `BrowserActions.moveTab` identical to e2bfe39bf (for non-drag callers and Side -> Main drops). When
      // Side already shows another carried page from this drag's batch (e.g. an active New Page lifted with a
      // background companion), keep that carried page selected instead of replacing it mid-batch and pruning it.
      if toSide, !wasShownInMain, tab.workspace === ws, tab.displayInSideView {
        if ws.secondaryTab.map(excluded) != true {
          actions.setSecondary(tab, in: ws)
        }
        actions.fx.setSplitScreen(open: true)
        actions.hints.sideOpened((ws.secondaryTab ?? tab).id)
      }
    }

    if sub {
      if slot.above {
        // The visual row above the gap (skipping the dragged tab and its selection).
        guard let above = list[..<overIndex].last(where: { $0 !== tab && !excluded($0) }) else {
          if list[safe: overIndex - 1] == nil { moveForDrop(tab, relativeTo: overTab, isAbove: true) }
          return
        }
        overTab = above
      }
      guard overTab !== tab else { return }
      let realParent = overTab.parent ?? overTab
      guard realParent !== tab else { return }
      leaveFamily(tab, toSectionOf: overTab, actions: actions)
      moveForDrop(tab, relativeTo: overTab, isAbove: false)
      tab.parent = realParent
      for child in tab.childTabs { child.parent = realParent }
    } else {
      var moveAbove = true
      // Unindented above a subpage (Side's too): after its family, never between a page and its subpages.
      if !slot.above || overTab.isSubTab {
        if let next = list.dropFirst(overIndex + 1).first(where: { !$0.isSubTab && $0 !== tab && !excluded($0) }) {
          overTab = next
        } else {
          moveAbove = false
          if let last = list.dropFirst(overIndex + 1).last(where: { $0 !== tab && !excluded($0) }) { overTab = last }
        }
      }
      leaveFamily(tab, toSectionOf: overTab, actions: actions)
      guard overTab !== tab else { return }
      moveForDrop(tab, relativeTo: overTab, isAbove: moveAbove)
    }
  }

  /// A subpage dropped as a page of its own, or under another page, comes out of its family first: in its section, as
  /// ⌥← does. Going to the other section, it leaves it in the move (`BrowserActions.moveTab(_:relativeTo:)`), so the
  /// pane it leaves picks the page to show from where it was: its sibling first, as ⌘W (⌥← had already put it after
  /// them).
  private static func leaveFamily(_ tab: BrowserTab, toSectionOf overTab: BrowserTab, actions: BrowserActions) {
    if tab.displayInSideView == overTab.displayInSideView { actions.removeSubtab(tab, canUndo: false) }
  }

  /// Drop on an empty section area: every root goes into that section with its children (position unchanged). Main's
  /// is under the hairline (no page there but the dragged ones): they're unpinned.
  @discardableResult
  public static func dropOnSection(_ section: TabListSection, session: TabDragSession, actions: BrowserActions) -> Outcome {
    undoableDrop(session, actions) { moveToSection(section, session: session, actions: actions) }
  }

  private static func moveToSection(_ section: TabListSection, session: TabDragSession, actions: BrowserActions) -> Outcome {
    for tab in session.roots {
      if tab.displayInSideView != (section == .side) { actions.toggleTabInSideView(tab) }
      // Main's drop area: outside any folder, a page of its own.
      if section == .main {
        if tab.parent != nil { actions.removeSubtab(tab, canUndo: false) }
        tab.setMembership(nil)
        actions.applyPin(false, to: tab)
      }
      tab.collapseChildren = false
    }
    if let workspace = session.workspace { FolderLayout.normalize(workspace) }
    return .sectionChanged
  }

  /// Drop on a New Page button: the top of its list (the session's slot, `TabDragSession.enterCreatePage`). With no
  /// other page there to place a slot by, the pages go into that section as on its empty area, unpinned: Main's button
  /// is under its hairline, and nothing is pinned in the split screen. A folder
  /// dragged onto Main's comes under the hairline, unpinned, and a divider becomes a folder there.
  @discardableResult
  public static func dropOnCreatePage(_ section: TabListSection, session: TabDragSession, actions: BrowserActions) -> Outcome {
    if session.draggedPosition != nil { return dropOnList(session, actions: actions) }
    guard let workspace = session.workspace else { return .cancelled }
    if let folder = session.draggedFolder {
      guard section == .main else { return .cancelled }
      return undoableDrop(session, actions) {
        // Without pages: first under the hairline, as Unlock Folder puts it.
        if session.draggingTab == nil { actions.moveAcrossHairline(folder, pinned: false, in: workspace) }
        actions.applyPin(false, toFolder: folder)
        FolderLayout.normalize(workspace)
        return .reordered
      }
    }
    if let divider = session.draggedDivider {
      guard section == .main else { return .cancelled }
      actions.makeFolder(of: divider, pinned: false)
      return .reordered
    }
    return undoableDrop(session, actions) { moveToSection(section, session: session, actions: actions) }
  }

  /// Drop on the hairline's row ("Drop to lock"): the Pinned section's end (the session's slot,
  /// `TabDragSession.enterPinnedSection`). With no other page above the hairline, the pages are pinned where they are and
  /// show there: side pages come to Main, subpages become pages, each outside folders; a folder is pinned with its pages,
  /// and a divider becomes a pinned folder.
  @discardableResult
  public static func dropOnPinnedSection(session: TabDragSession, actions: BrowserActions) -> Outcome {
    guard let workspace = session.workspace else { return .cancelled }
    // Resolve a fresh slot at the end of Pinned (outside any folder): `enterInPlacePin()` keeps the previous visual
    // slot during hover so rows never jump, which could otherwise still point inside a pinned folder.
    session.enterPinnedSection(in: workspace)
    if session.draggedPosition != nil {
      guard !session.movesGroup else { return dropOnList(session, actions: actions) }
      return undoableDrop(session, actions) {
        let outcome = dropOnList(session, actions: actions)
        // The Pinned section's end: after its folders without pages too.
        if let last = session.roots.last { actions.putLastAboveHairline(last) }
        return outcome
      }
    }
    if let divider = session.draggedDivider {
      actions.makeFolder(of: divider, pinned: true)
      return .reordered
    }
    return undoableDrop(session, actions) {
      if let folder = session.draggedFolder {
        // Without pages: at the Pinned section's end, as Lock Folder puts it.
        if session.draggingTab == nil { actions.moveAcrossHairline(folder, pinned: true, in: workspace) }
        actions.applyPin(true, toFolder: folder)
      } else {
        for tab in session.roots {
          if tab.displayInSideView { actions.toggleTabInSideView(tab, userInitiated: false) }
          if tab.parent != nil { actions.removeSubtab(tab, canUndo: false) }
          tab.setMembership(nil)
          actions.applyDroppedPin(true, to: tab)
          tab.collapseChildren = false
        }
      }
      FolderLayout.normalize(workspace)
      if session.draggedFolder == nil, let last = session.roots.last { actions.putLastAboveHairline(last) }
      return .reordered
    }
  }

  /// A workspace's tile takes a drop (and lights under one): not an archived workspace (the recent-workspace button's
  /// frame can outlive a workspace another Mac just archived), nor Agents (`Workspace.isMoveTarget`).
  public static func tileTakesDrops(_ target: Workspace) -> Bool {
    target.archivedTimestamp == nil && target.isMoveTarget
  }

  /// Drop on another workspace's tile: move the roots (children travel), stacked undo. A folder dragged by its row goes
  /// whole (`BrowserActions.moveFolder`); a divider goes nowhere. Nothing on a tile that takes no drop (`tileTakesDrops`).
  @discardableResult
  public static func dropOnWorkspace(_ target: Workspace, session: TabDragSession, actions: BrowserActions) -> Outcome {
    guard tileTakesDrops(target) else { return .cancelled }
    if let folder = session.draggedFolder {
      let source = folder.workspace
      guard actions.canMoveFolder(folder, to: target) else { return .cancelled }
      // Its pages that open again there (other cookies) with unsaved changes ask first.
      actions.askBeforeMoving(FolderLayout.rootPages(in: folder), to: target) { [weak actions] in
        guard let actions, actions.moveFolder(folder, to: target) else { return }
        source?.liveState.selection = []
      }
      return .movedToWorkspace
    }
    guard session.draggedDivider == nil else { return .cancelled }
    guard let tab = session.draggingTab, let source = tab.workspace, source !== target, actions.canMove(tab, to: target) else {
      return .cancelled
    }
    // The pages that open again there (other cookies) with unsaved changes ask first.
    let roots = session.roots
    actions.askBeforeMoving(roots, to: target) { [weak actions] in
      guard let actions else { return }
      leavePair(session)
      for (i, tab) in roots.enumerated() {
        tab.collapseChildren = false
        actions.moveTab(tab, to: target, stackUndo: i != 0)
      }
      source.liveState.selection = []
    }
    return .movedToWorkspace
  }

  /// Drop on the favorites: pins the dragged page (its subpages stay in the workspace).
  @discardableResult
  public static func dropOnFavorites(session: TabDragSession, actions: BrowserActions) -> Outcome {
    guard let tab = session.draggingTab else { return .cancelled }
    tab.workspace?.liveState.selection = []
    return actions.makeFavorite(tab) ? .madeFavorite : .cancelled
  }

  /// A favorite dragged off the tiles and released over `workspace`'s pages: it's unpinned where it was dropped — next to
  /// the slot's page, a subpage when indented, in that page's section; on an empty section, in that section — not where
  /// it was before it was pinned (Unpin in the tile's menu does that). A workspace that can't take it
  /// (`BrowserActions.canUnfavorite`), or no place in it, leaves it pinned.
  @discardableResult
  public static func dropFavoriteOnList(_ session: TabDragSession, in workspace: Workspace, actions: BrowserActions) -> Outcome {
    guard let tab = session.draggingTab, actions.canUnfavorite(tab, into: workspace) else { return .cancelled }
    var section: TabListSection?
    switch session.hoveredTarget {
    case .emptyArea(let s)?: section = s
    case .workspace?, .newWorkspaceButton?, .splitScreen?, .pairWithMain?, .favorites?: return .cancelled
    case .folder(let id)?:
      guard let folder = workspace.folder(withID: id) else { return .cancelled }
      actions.unfavorite(tab, into: workspace)
      guard !tab.isFavorite else { return .cancelled }
      actions.move([tab], into: folder, divider: nil)
      return .unfavorited
    case .createPage?, nil: break
    case .pinnedSection?:
      // Resolve a fresh slot at the end of Pinned (outside any folder), never committing a stale slot preserved by
      // `enterInPlacePin()`.
      session.enterPinnedSection(in: workspace)
    }
    let slot = session.draggedPosition.flatMap { $0.tab.workspace === workspace ? $0 : nil }
    // A New Page button or the hairline with no page to place a slot by: that section, and the hairline's side.
    var lock: Bool?
    if slot == nil {
      switch session.hoveredTarget {
      case .createPage(let s)?: section = s; lock = false
      case .pinnedSection?: section = .main; lock = true
      default: break
      }
    }
    guard section != nil || slot != nil else { return .cancelled }
    actions.unfavorite(tab, into: workspace)
    guard !tab.isFavorite else { return .cancelled }
    if let section {
      if section == .side && !tab.displayInSideView { actions.toggleTabInSideView(tab) }
      // Main's drop area is under the hairline.
      if session.hoveredTarget == .emptyArea(.main) { lock = false }
      if section == .main, let lock {
        tab.setMembership(nil)
        actions.applyDroppedPin(lock, to: tab)
        FolderLayout.normalize(workspace)
        if lock { actions.putLastAboveHairline(tab) }
      }
    } else if let slot {
      drop(tab, slot: slot, sub: session.draggedIsSubTab ?? false, actions: actions)
      if tab.parent == nil { tab.setMembership(slot.membership) }
      settlePin(of: tab, at: slot, actions: actions)
      FolderLayout.normalize(workspace)
      if session.hoveredTarget == .pinnedSection { actions.putLastAboveHairline(tab) }
    }
    return .unfavorited
  }

  /// Drop on the "+" workspace button: a new workspace holding the roots (and their children), named for them
  /// (`BrowserActions.createWorkspace(movingIn:)`).
  @discardableResult
  public static func dropOnNewWorkspaceButton(session: TabDragSession, actions: BrowserActions) -> Outcome {
    let roots = session.roots
    guard let dragged = session.draggingTab else { return .cancelled }
    let source = dragged.workspace
    // The tour's practice pages stay in the Playground: no workspace is made for one.
    guard !roots.contains(where: \.isPlaygroundPractice) else { return .cancelled }
    // Private pages go to a new private workspace (`BrowserActions.canMove`).
    if dragged.isPrivatePage || actions.library.agentThreadSourceIsPrivate(dragged) {
      let ws = actions.createPrivateWorkspace(goTo: false)
      for (i, tab) in roots.enumerated() { actions.moveTab(tab, to: ws, stackUndo: i != 0) }
      source?.liveState.selection = []
      actions.goToWorkspace(ws, opensNewPage: false)
    } else {
      actions.createWorkspace(movingIn: roots)
      source?.liveState.selection = []
    }
    if let first = roots.first { actions.goToTab(first, userInitiated: false) }
    return .createdWorkspace
  }

  /// Drop on the split-screen target: toggles the dragged tab only.
  @discardableResult
  /// `toSide`: the target's way (nil: across from the dragged page's section). Every root not there yet goes, the selection
  /// too (several pages to Side in one go); a side page out of its pair dropped on Side stays there,
  /// loose (it lets go of its pair in every drop, `leavePair`).
  public static func dropOnSplitScreen(session: TabDragSession, actions: BrowserActions, toSide: Bool? = nil) -> Outcome {
    undoableDrop(session, actions) {
      guard let tab = session.draggingTab else { return .cancelled }
      let toMain = !(toSide ?? !tab.displayInSideView)
      let moving = session.roots.filter { $0.workspace != nil && $0.displayInSideView == toMain }
      for page in moving { actions.toggleTabInSideView(page) }
      // Out of its pair onto Side, already there: shown there, loose.
      if moving.isEmpty, !toMain, tab.workspace != nil { actions.goToTab(tab, userInitiated: false) }
      // The side page let go on the main card: with nothing left in Side the split screen closes, so the next main page
      // dragged finds the side's drop area (it opens only over a closed split screen). In the drop, so
      // ⌘Z opens it again with the page.
      if toMain, let workspace = tab.workspace, workspace.secondaryTab == nil, actions.library.currentWorkspace === workspace,
         let shown = actions.fx.rightPanelShown, shown.showing, shown.view == .sideWebView || shown.view == .home {
        actions.fx.setSplitScreen(open: false)
      }
      return .splitScreenToggled
    }
  }

  /// Released outside the main window → mini-windows (alert when more than 3 roots). An agent thread's chat stays in the
  /// hub (`DewPage.canPopOut`): only the other pages go; with none, nothing happens.
  @discardableResult
  public static func dropOutsideWindow(session: TabDragSession, actions: BrowserActions, effects: (any ActionEffects)?) -> Outcome {
    let roots = session.roots.filter { DewPage.canPopOut($0.url) }
    guard !roots.isEmpty else { return .cancelled }
    let workspace = session.workspace
    guard roots.count > 3 else {
      effects?.openMiniWindows(for: roots)
      workspace?.liveState.selection = []
      return .miniWindows(count: roots.count)
    }
    let dragged = roots.first { $0 === session.draggingTab } ?? roots[0]
    effects?.present(confirmation: .init(
      title: "Open mini-windows",
      message: "\(roots.count) pages will open in their own mini-window",
      icon: "pip",
      buttons: [
        .init(title: "Open \(roots.count) pages", style: .main) { [weak effects] in
          effects?.openMiniWindows(for: roots)
          workspace?.liveState.selection = []
          effects?.dismissModal()
        },
        .init(title: "Open \(dragged.userFacingTitle ?? "dragged page") in mini-window", style: .secondary) { [weak effects] in
          effects?.openMiniWindows(for: [dragged])
          workspace?.liveState.selection = []
          effects?.dismissModal()
        }
      ]))
    return .miniWindowConfirmationRequested
  }
}

/// Favorite tile drag, to reorder the favorites: the dragged tile takes the place under the
/// pointer and the others shift along the grid (row by row); its set is reordered on drop. The tiles render
/// `projected(_:)`, so the place under the pointer stays the dragged tile's while it rests there.
@MainActor
@Observable
public final class FavoriteDragSession {
  public let draggingFavorite: BrowserTab
  /// The dragged tile's place in the projected set (0-based).
  public private(set) var targetIndex: Int

  public init?(draggingFavorite tab: BrowserTab) {
    guard let scope = tab.favoriteScope, let index = tab.favoriteLibrary?.favorites(in: scope).firstIndex(of: tab) else { return nil }
    draggingFavorite = tab
    targetIndex = index
  }

  /// The pointer is over the place `index` of the projected grid. Returns true when the tiles move (a haptic).
  @discardableResult
  public func update(overPlace index: Int) -> Bool {
    guard index != targetIndex, index >= 0 else { return false }
    targetIndex = index
    return true
  }

  /// `favorites` (the dragged tile's set) with the dragged tile at its target place.
  public func projected(_ favorites: [BrowserTab]) -> [BrowserTab] {
    guard favorites.contains(draggingFavorite) else { return favorites }
    var out = favorites.filter { $0 !== draggingFavorite }
    out.insert(draggingFavorite, at: min(targetIndex, out.count))
    return out
  }

  public func drop(in library: BrowserLibrary) {
    library.moveFavorite(draggingFavorite, to: targetIndex)
  }
}

/// Workspace tile drag: vertical midline rule, no indent; special workspaces excluded.
@MainActor
@Observable
public final class WorkspaceDragSession {
  public let draggingWorkspace: Workspace
  public var draggedPosition: (workspace: Workspace, above: Bool)?
  public var isOutsideWindow = false

  /// It starts at its own place among the tiles the sidebar draws (`drawn`, `SidebarWorkspaces`; every workspace when
  /// nil): a tile the window doesn't draw (another window's "+") can't be its neighbor, or it would leave its place.
  public init(draggingWorkspace ws: Workspace, in library: BrowserLibrary, drawn: [Workspace]? = nil) {
    self.draggingWorkspace = ws
    let list = drawn ?? library.workspaces
    if let i = list.firstIndex(of: ws) {
      if let below = list.dropFirst(i + 1).first(where: { !$0.isSpecial }) {
        draggedPosition = (below, true)
      } else if let above = list.prefix(i).last {
        draggedPosition = (above, false)
      }
    }
  }

  /// Returns true when a haptic should fire.
  @discardableResult
  public func updateVertical(over ws: Workspace, fractionY: Double) -> Bool {
    guard ws !== draggingWorkspace, !ws.isSpecial else { return false }
    let above = fractionY < 0.5
    if let pos = draggedPosition, pos.workspace === ws, pos.above == above { return false }
    let haptic = draggedPosition.map { $0.workspace === ws || $0.above == above } ?? true
    draggedPosition = (ws, above)
    return haptic
  }

  public func drop(actions: BrowserActions) {
    guard let (over, above) = draggedPosition else { return }
    let list = actions.library.workspaces
    guard let overIndex = list.firstIndex(of: over) else { return }
    var target = over
    var moveAbove = true
    if !above {
      if let next = list.dropFirst(overIndex + 1).first(where: { $0 !== draggingWorkspace }) {
        target = next
      } else {
        moveAbove = false
      }
    }
    actions.moveWorkspace(draggingWorkspace, relativeTo: target, isAbove: moveAbove)
  }

  /// Projection of the visible workspace list with the dragged tile at its slot.
  public func projected(_ visible: [Workspace]) -> [Workspace] {
    var out: [Workspace] = []
    for ws in visible where ws !== draggingWorkspace {
      if let pos = draggedPosition, pos.workspace === ws {
        out += pos.above ? [draggingWorkspace, ws] : [ws, draggingWorkspace]
      } else {
        out.append(ws)
      }
    }
    if !out.contains(draggingWorkspace) {
      let specialsStart = out.firstIndex(where: \.isSpecial) ?? out.count
      out.insert(draggingWorkspace, at: specialsStart)
    }
    return out
  }
}
