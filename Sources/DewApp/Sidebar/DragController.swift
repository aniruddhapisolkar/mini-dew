import AppKit
import os
import DewCore

/// The sidebar's custom drag engine: the row's own 10 pt drag only STARTS the drag;
/// tracking then comes from a local `NSEvent` monitor (`leftMouseDragged` / `leftMouseUp`) so it
/// survives row re-creation and continues outside the window. The model is not mutated until mouse-up; the list
/// renders the projection. Hit-testing: `NSTableView.row(at:)` for rows (O(log n)) + a small frame registry
/// (workspace tiles, "+", split-screen target). The preview is a borderless non-activating `NSPanel` centered on the
/// cursor horizontally and hanging down from it: its top edge sits `cursorOffsetFromTop` above the cursor (the tab
/// row's vertical midpoint, `TabDragPreviewLayout`; 18 pt for a workspace tile).
///
/// Everything is derived from the events themselves (never `NSEvent.mouseLocation`/`pressedMouseButtons`) so
/// synthetic events posted by E2E drive exactly the same path; `simulateDrag` feeds such events.
@MainActor
final class DragController {
  unowned let app: AppState
  weak var window: NSWindow?
  weak var tabList: TabListController?
  weak var strip: SidebarStrip? {
    didSet {
      let mounted = strip != nil
      if app.sidebar.stripMounted != mounted { app.sidebar.stripMounted = mounted }
    }
  }
  /// Monotonic clock for drag age thresholds (`CACurrentMediaTime` in production; tests may inject a controlled clock).
  var clock: @MainActor () -> CFTimeInterval = { CACurrentMediaTime() }
  private var monitor: Any?
  var reusablePanel: DragPreviewPanel?
  var panel: DragPreviewPanel?
  private var lastMouseUpNumber: Int?
  /// The closed folder or divider this drop goes into: the preview goes into its icon (`beginDropIn`).
  private var gulpTarget: UUID?
  /// The preview on its way into a closed folder's icon (`finish`), for `endLandingFlight`.
  private weak var flying: DragPreviewPanel?
  private var cursorPushed = false
  /// True while `handleMouseUp` or `commitAt` is committing a drop (prevents workspace/layout observers from finishing re-entrantly).
  private(set) var isCommitting = false
  /// True while this shared drag was handed off from a strip-origin gesture (2026-12-07).
  private var isStripOriginDrag = false
  private let signposter = OSSignposter(subsystem: "com.dewbrowser.macos", category: "drag")
  /// Per-event processing durations (ms) for perf reports.
  private(set) var eventDurations: [Double] = []
  var recordTimings = false

  init(app: AppState) { self.app = app }

  var isDragging: Bool { app.sidebar.isDragging }

  // MARK: Start

  func beginTabDrag(_ tab: BrowserTab, adoptingHoverSplit: Bool = false, existingSession: TabDragSession? = nil,
                    startedAt: CFTimeInterval? = nil, trackCurrentEvent: Bool = true, fromStrip: Bool = false) {
    guard !app.sidebar.isDragging, let window, tab.workspace != nil else { return }
    // A thread's chat stays first in its folder, in Agents: it isn't picked up.
    if tab.dewPage == .agentThread, tab.workspace?.isAgents == true { return }
    isStripOriginDrag = fromStrip
    let session = attachTabDrag(tab, existingSession: existingSession, startedAt: startedAt)
    app.layout.isDraggingSidebarItem = true
    // Open the split-screen drop target in hover mode for main tabs (restored at the end), and for a side page picked out
    // of its pair (dropped on Side it stays a side page, loose). Not for a page of another
    // workspace (dragged out of a hovered one's list): the split screen on screen is the current workspace's.
    // (Not in Agents: its split screen is the page beside a thread's chat, which a click opens.)
    if adoptingHoverSplit {
      session.openedSplitScreenForDrag = true
    } else if (!tab.displayInSideView || tab.attachedToID != nil) && !app.rightPanel.showing && tab.workspace === app.currentWorkspace
      && tab.workspace?.isAgents != true {
      app.rightPanel.showHover = true
      app.rightPanel.showing = true
      session.openedSplitScreenForDrag = true
    }
    if app.sidebar.addressDragTabID == tab.id {
      strip?.row.drag.beginExternal(tab: tab, favorite: false, session: session, startedAt: tabDragStart, app: app)
    }
    showPanel(for: .tab(session), in: window)
    installMonitor()
    if trackCurrentEvent, let event = NSApp.currentEvent, event.type == .leftMouseDragged { handleDragged(event) }
  }

  /// A page picked up by its title in the top bar (`PageAddressHandleNSView`): the same drag as from
  /// its row. The other pane takes it (`registryHit`): the side page goes to Main on the main card, the main page to the
  /// split screen on the side card, or on the drop area that comes in on the right while the split screen is closed
  /// (`beginTabDrag`). Nothing in the list was picked up: no pick-up band or lock wait there. Returns whether the drag
  /// started. `from`: where the title is (window, top-left): the page's row comes off it (`liftOff`), and the title leaves
  /// the bar meanwhile (`TitlePill`), so the bar's title turns into the row the pointer carries.
  @discardableResult
  func beginAddressDrag(_ tab: BrowserTab, from title: CGRect? = nil) -> Bool {
    guard Self.addressCarries(tab, app: app) else { return false }
    if app.sidebar.tabDrag?.draggingTab === tab { return true }
    // Before the drag tracks its first event.
    app.sidebar.addressDragTabID = tab.id
    beginTabDrag(tab)
    guard app.sidebar.tabDrag?.draggingTab === tab else {
      app.sidebar.addressDragTabID = nil
      return false
    }
    if let title, let window, let content = window.contentView {
      let inWindow = NSRect(x: title.minX, y: content.bounds.height - title.maxY, width: title.width, height: title.height)
      panel?.liftOff(from: window.convertToScreen(inWindow))
    }
    return true
  }

  /// A folder picked up by its row: its pages (if any) move together, the folder with them, in this list only
  /// (no workspace tile, split screen, favorites or mini-windows).
  func beginFolderDrag(_ folder: PageFolder, existingSession: TabDragSession? = nil,
                       startedAt: CFTimeInterval? = nil, trackCurrentEvent: Bool = true, fromStrip: Bool = false) {
    // A thread's folder in Agents isn't moved by hand: the sections follow the threads.
    guard !app.sidebar.isDragging, folder.workspace === app.currentWorkspace, folder.workspace?.isAgents != true else { return }
    isStripOriginDrag = fromStrip
    // One without pages too: the drag carries the folder itself (`TabDragSession.draggingTab` nil).
    let session = existingSession ?? TabDragSession(draggingFolder: folder)
    if existingSession != nil { session.leaveTargets() }
    beginGroupDrag(session, preview: .folder(session, title: folder.displayName, icon: folder.icon, fallback: PageFolder.defaultSymbol,
                                             open: !folder.isCollapsed),
                   startedAt: startedAt, trackCurrentEvent: trackCurrentEvent)
  }

  /// A divider picked up by its row (one with pages): the same, its pages moving with it.
  func beginDividerDrag(_ divider: PageDivider, existingSession: TabDragSession? = nil,
                        startedAt: CFTimeInterval? = nil, trackCurrentEvent: Bool = true, fromStrip: Bool = false) {
    guard !app.sidebar.isDragging, divider.folder?.workspace === app.currentWorkspace,
          let session = existingSession ?? TabDragSession(draggingDivider: divider) else { return }
    isStripOriginDrag = fromStrip
    if existingSession != nil { session.leaveTargets() }
    let title = divider.name.isEmpty ? "Divider" : divider.name
    beginGroupDrag(session, preview: .folder(session, title: title, icon: divider.icon, fallback: PageDivider.defaultSymbol, open: false),
                   startedAt: startedAt, trackCurrentEvent: trackCurrentEvent)
  }

  private func beginGroupDrag(_ session: TabDragSession, preview: PreviewSubject,
                              startedAt: CFTimeInterval? = nil, trackCurrentEvent: Bool = true) {
    guard let window else { return }
    tabDragStart = startedAt ?? clock()
    session.draggingTab?.liveState.isDraggedInSidebar = true
    app.sidebar.tabDrag = session
    app.layout.isDraggingSidebarItem = true
    showPanel(for: preview, in: window)
    installMonitor()
    if trackCurrentEvent, let event = NSApp.currentEvent, event.type == .leftMouseDragged { handleDragged(event) }
  }

  func beginWorkspaceDrag(_ workspace: Workspace) {
    guard !app.sidebar.isDragging, let window, !workspace.isSpecial else { return }
    let session = WorkspaceDragSession(draggingWorkspace: workspace, in: app.library, drawn: app.drawnWorkspaces)
    app.sidebar.workspaceDrag = session
    app.layout.isDraggingSidebarItem = true
    showPanel(for: .workspace(workspace), in: window)
    installMonitor()
    if let event = NSApp.currentEvent, event.type == .leftMouseDragged { handleDragged(event) }
  }

  /// A favorite tile to another place of its set.
  func beginFavoriteDrag(_ tab: BrowserTab) {
    guard !app.sidebar.isDragging, let window, let session = FavoriteDragSession(draggingFavorite: tab) else { return }
    app.sidebar.favoriteDrag = session
    app.layout.isDraggingSidebarItem = true
    strip?.row.drag.beginExternal(tab: tab, favorite: true, startedAt: clock(), app: app)
    showPanel(for: .favorite(tab), in: window)
    installMonitor()
    if let event = NSApp.currentEvent, event.type == .leftMouseDragged { handleDragged(event) }
  }

  private func installMonitor() {
    if !cursorPushed {
      NSCursor.closedHand.push()
      cursorPushed = true
      // The closed hand stays for the whole drag; without this AppKit re-resolved the cursor on every display cycle
      // by hit-testing the whole window (~0.7 ms per frame while rows move).
      if let main = window as? MainWindow { main.setCursorRectsHold(.drag, true) } else { window?.disableCursorRects() }
    }
    guard monitor == nil else { return }
    // No Esc-cancel: while the button is held AppKit's mouse tracking loop only dequeues mouse
    // events, so a key press can't reach any monitor until mouse-up anyway.
    // A mouse-down too: with the button held none comes, so one means the mouse-up went elsewhere (a hot corner's Mission
    // Control, a system sheet). The drag ends there with no drop; it stayed on, and the next click anywhere was its drop.
    // Pointer action: none — ends a drag whose mouse-up was lost
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .leftMouseDown]) { [weak self] event in
      nonisolated(unsafe) let event = event
      let consumed = MainActor.assumeIsolated { self?.process(event) ?? false }
      return consumed ? nil : event
    }
  }

  /// Returns true when the event was consumed by the drag.
  private func process(_ event: NSEvent) -> Bool {
    guard isDragging else { return false }
    switch event.type {
    case .leftMouseDragged:
      // The view that started the drag still gets its events. On a strip return the controller has already tracked
      // this move in the strip, so skip delivering it a second time (2026-12-07).
      return handleDragged(event)
    case .leftMouseUp:
      guard lastMouseUpNumber != event.eventNumber else { return true }
      lastMouseUpNumber = event.eventNumber
      handleMouseUp(event)
      return false
    case .leftMouseDown:
      // The mouse-up was lost: nothing is dropped, and the click goes on to what it's on.
      finish()
      return false
    default:
      return false
    }
  }

  // MARK: Tracking

  /// Window point in top-left coordinates (the content view's, y down).
  private func topLeftPoint(_ event: NSEvent) -> CGPoint? {
    guard let window, let content = window.contentView else { return nil }
    let p = event.window === window ? event.locationInWindow : window.convertPoint(fromScreen: event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow)
    return CGPoint(x: p.x, y: content.bounds.height - p.y)
  }

  private func screenPoint(_ event: NSEvent) -> CGPoint {
    guard let w = event.window ?? window else { return event.locationInWindow }
    return w.convertPoint(toScreen: event.locationInWindow)
  }

  @discardableResult
  func handleDragged(_ event: NSEvent) -> Bool {
    let start = recordTimings ? CACurrentMediaTime() : 0
    let state = signposter.beginInterval("dragEvent")
    defer {
      signposter.endInterval("dragEvent", state)
      if recordTimings { eventDurations.append((CACurrentMediaTime() - start) * 1000) }
    }
    guard let window, let point = topLeftPoint(event) else { return false }
    panel?.follow(screenPoint(event))
    let size = window.contentView?.bounds.size ?? .zero
    let outside = point.x < 0 || point.y < 0 || point.x > size.width || point.y > size.height
    lastDragPoint = (point, outside)
    let reclaimed = event.type == .leftMouseDragged && isStripOriginDrag
      && strip?.row.drag.reclaimAndTrack(atWindowTopLeft: point, outside: outside, app: app) == true
    if !reclaimed { track(at: point, outside: outside) }
    onDragEventTracked?(point)
    onDragEventProcessed?(event.timestamp, point, app.sidebar.tabDrag)
    return reclaimed
  }

  /// E2E: told as each drag event has been tracked, with its point (window, top-left), so a test reads what that event
  /// found before anything tracks again (`UISidebarDropFramesTests`).
  var onDragEventTracked: (@MainActor (CGPoint) -> Void)?
  /// E2E: told right after each drag event is tracked, with the event's timestamp, window top-left point, and active
  /// session, so posted-event assertions capture the exact target decision for that event before any timer or mouse-up
  /// runs (2026-12-07).
  var onDragEventProcessed: (@MainActor (_ timestamp: TimeInterval, _ point: CGPoint, _ session: TabDragSession?) -> Void)?

  /// The pointer at `point` (window, top-left), from a move or with the list scrolled under it (`edgeScrollTick`).
  private func track(at point: CGPoint, outside: Bool) {
    // The workspace row: a page held on the title opens it; a page or tile near its ends scrolls it.
    // Don't trigger the workspace-row title dwell while hovering the Favorites folder-tab / expanded drop box.
    let row = app.workspaceRow.handlesWorkspaceTiles ? app.workspaceRow! : nil
    if let row {
      let overFavorites = app.sidebar.tabDrag != nil && !row.occludes(point) && app.sidebar.dropFrames.favorites?.contains(point) == true
      row.dragMoved(to: overFavorites ? CGPoint(x: -1, y: -1) : point)
      if row.isInteractive { row.view?.autoscroll(atWindowTopLeft: point) }
    }
    if let session = app.sidebar.favoriteDrag {
      trackFavoriteDrag(session, at: point, outside: outside)
    } else if let session = app.sidebar.tabDrag {
      // A folder also goes to another workspace's tile (`acceptsDrop`); a divider only moves in its list.
      trackTabDrag(session, at: point, outside: outside, otherTargets: session.draggedDivider == nil)
    } else if let session = app.sidebar.workspaceDrag {
      if session.isOutsideWindow != outside { session.isOutsideWindow = outside }
      // Outside a drag the frames aren't followed: a tile that appeared after a scroll has a fresh frame among stale
      // ones, and they can overlap. The tile picked up wins where it's under the pointer, so the drag's first event
      // (tracked before the frames are written again) never moves it under another tile's stale frame
      // (`realignScrolling`).
      let frames = app.sidebar.dropFrames, own = session.draggingWorkspace.id
      let ownHit = frames.visibleWorkspaceFrame(own).flatMap { $0.contains(point) ? frames.workspaces[own] : nil }
      if let (id, frame) = ownHit.map({ (id: own, frame: $0) }) ?? frames.workspace(at: point),
         let ws = app.library.workspace(withID: id) {
        // In the row's grid the tiles are side by side: before / after is left / right of the middle. The list's lines,
        // as the column's rows, are stacked: above / below it.
        let sideBySide = row != nil && !WorkspaceRowLayout.shared.isList
        let fraction = sideBySide ? (point.x - frame.minX) / max(1, frame.width) : (point.y - frame.minY) / max(1, frame.height)
        if session.updateVertical(over: ws, fractionY: fraction) { performHaptic() }
      }
    }
  }

  /// A page over the list (slot and indent, "New Page", empty sections, headers) or, with `otherTargets`, over a
  /// workspace tile, the "+", the split screen or the favorites. One target at a time, and what it shows is what a release
  /// does: a slot in the list, or one lit target with no slot; over no target, neither (the page back
  /// in its place) and a release does nothing.
  private func trackTabDrag(_ session: TabDragSession, at point: CGPoint, outside: Bool, otherTargets: Bool) {
    // A page carried by its title never goes out to a mini-window: the bar runs along the window's top, and a short drag
    // up from it, as a window's title is dragged, leaves the window. Out there it's over no target, and a release does
    // nothing (a floating sidebar parked past the window's edge stays out of reach too).
    let outsideWindow = outside && app.sidebar.addressDragTabID == nil
    if session.isOutsideWindow != outsideWindow { session.isOutsideWindow = outsideWindow }
    guard !outside else {
      strip?.row.drag.leaveExternal()
      session.leaveTargets()
      if session.keptEmpty != nil { session.keptEmpty = nil }
      highlightTile(nil)
      updateEdgeScroll(at: point, overList: false)
      return
    }
    var haptic = false
    // A page of another workspace can't land in this list (`TabDropResolver.dropOnList` cancels it): the list is no
    // target for it. The current workspace's tile is.
    // Over the workspace row (laid over the list's first rows): the row's tiles are the targets, never the pages under it,
    // and the list doesn't scroll. While the row moves it's no target at all.
    let overRow = app.workspaceRow.handlesWorkspaceTiles && app.workspaceRow.occludes(point)
    if overRow { strip?.row.drag.leaveExternal() }
    if overRow, !app.workspaceRow.isInteractive {
      session.leaveTargets()
      updateEdgeScroll(at: point, overList: false)
      highlightTile(nil)
      return
    }
    // A title-bar drag (external to the strip) carried onto the visible strip or its drawer uses the strip's own targets
    // (pills, inline favorites well/cell, pin/main/side cells, drawer), except over the workspace chip/row (2026-12-06).
    if !overRow, let strip, strip.isShownOnScreen, strip.row.drag.isExternal {
      let overChip = app.workspaceRow.isStripWorkspaceDropTarget(atWindowTopLeft: point)
      if !overChip, session.workspace === app.currentWorkspace,
         strip.containsStripOrDrawer(windowTopLeft: point, externalPage: session.draggingTab) {
        if !strip.row.drag.isExternalActive { session.leaveTargets() }
        highlightTile(nil)
        updateEdgeScroll(at: point, overList: false)
        strip.row.drag.trackExternal(atWindowTopLeft: point, app: app)
        return
      }
      strip.row.drag.leaveExternal()
    }
    let listTakesIt = !overRow && (app.sidebar.favoriteDrag != nil || session.workspace === app.currentWorkspace)
    updateEdgeScroll(at: point, overList: listTakesIt)
    // On the empty Side section's label (Main's end): the Side section keeps looking empty and stays where it is.
    let keptEmpty: TabListSection? = listTakesIt && tabList?.isOnEmptySideLabel(point) == true ? .side : nil
    if session.keptEmpty != keptEmpty { session.keptEmpty = keptEmpty }
    // A folder or divider only moves in Main.
    let groupDrag = session.movesGroup
    if listTakesIt, app.currentWorkspace?.isAgents == true, let hit = tabListHit(point) {
      // Agents: a page lands only among its own thread's pages, under its chat; no drop merges
      // threads, moves a chat, or reorders the sections (`AgentHub.accepts`). Not as a subpage there.
      if !groupDrag, case .tab(let tab, _) = hit.row.kind,
         AgentHub.accepts(session, over: tab, above: hit.fractionY < 0.5, library: app.library) {
        if session.hoveredTarget != nil { session.hoveredTarget = nil }
        haptic = session.updateVertical(over: tab, fractionY: hit.fractionY)
        if session.draggedIsSubTab != false { session.draggedIsSubTab = false }
      } else {
        session.leaveTargets()
      }
    } else if listTakesIt, session.keptEmpty == .side, let ws = app.currentWorkspace {
      // On the empty Side section's label (Main's end): place directly at Main's end outside any trailing folder.
      haptic = session.placeAtMainEnd(in: ws)
    } else if listTakesIt, let hit = tabListHit(point) {
      // Held only over a page's row (`attachHolds`) or a folder's (`folderHolds`).
      switch hit.row.kind {
      case .tab, .folder: break
      default: session.clearAttach()
      }
      switch hit.row.kind {
      case .emptyDropArea where groupDrag:
        session.leaveTargets()
      case .createPage(nil) where groupDrag:
        session.leaveTargets()
      case .createPage(let section?) where groupDrag && section != .main:
        session.leaveTargets()
      case .tab(_, let section) where groupDrag && section != .main:
        session.leaveTargets()
      case .tab(let tab, _) where !PinnedSection.canPin(session) && tab !== session.draggingTab
                                  && FolderLayout.folder(of: tab) == nil && PinnedSection.contains(tab):
        // A New Page over the Pinned section's pages: it can't be pinned, so its slot is the top of Main, as the
        // hairline's lower half gives it.
        if let ws = app.currentWorkspace, session.hoveredTarget != .createPage(.main) {
          session.enterCreatePage(section: .main, in: ws)
          haptic = true
        }
      case .tab(let tab, _) where attachHolds(session, over: tab, fractionY: hit.fractionY, y: point.y, haptic: &haptic,
                                               inIndent: Self.pastFolderIndent(hit.localX, inFolder: hit.row.isInFolder,
                                                                               own: tab === session.draggingTab, session) == true):
        // A side page over the middle of a main page's row: that row lit, the list as it was.
        break
      case .tab(let tab, _):
        // The page's own row, shown in its target's slot (under a New Page button): still that target, lit.
        // Leaving `.pinDropArea` onto any row (including the dragged row itself) always clears `.pinnedSection`.
        let inTargetsSlot = tab === session.draggingTab && session.draggedPosition != nil && session.hoveredTarget != .pinnedSection
        if session.hoveredTarget != nil, !inTargetsSlot { session.hoveredTarget = nil }
        let left = Self.pastFolderIndent(hit.localX, inFolder: hit.row.isInFolder, own: tab === session.draggingTab, session)
        // Held in the left indent of the folder it came out of: it stays out (`TabDragSession.keepsOutside`).
        if left != true || !session.keepsOutside(of: FolderLayout.folder(of: tab)) {
          haptic = session.updateVertical(over: tab, fractionY: hit.fractionY)
          // The label's left edge: past a subpage's indicator, and a folder's indent.
          let indent = (tab.isSubTab && tab !== session.draggingTab ? Metrics.subTabIndent : 0)
            + (hit.row.isInFolder ? FolderMetrics.indent : 0)
          let labelFraction = max(0, (hit.localX - indent) / max(1, hit.width - indent))
          haptic = session.updateHorizontal(fractionX: labelFraction) || haptic
        }
        haptic = session.updateFolderExit(left: left) || haptic
      case .folder(let folder):
        // Held left past the indent over a folder's row too (a closed folder's page is under it, and the rows a drag brings
        // move the folder's row under the pointer): out of the folder.
        let left = Self.pastFolderIndent(hit.localX, inFolder: true, own: false, session)
        // In its left indent no hold starts (`TabDragSession.inFolderIndent`): leaving the folder wins.
        session.inFolderIndent = left == true
        // Lit and still on its middle: only the folder's row shows (the slot stays where it was, `showsSlot`).
        if !(session.folderTarget === folder && TabDragSession.isRowMiddle(hit.fractionY) && left != true) {
          haptic = session.placeWhileHolding(folder) {
            var moved = false
            if left != true || !session.keepsOutside(of: folder) {
              // Right above the folder or at its top (never indented there), or into a closed one.
              moved = session.updateOverFolderRow(folder, fractionY: hit.fractionY)
              if session.draggedIsSubTab != false { session.draggedIsSubTab = false }
            }
            if session.hoveredTarget == .pinnedSection { session.hoveredTarget = nil }
            return session.updateFolderExit(left: left) || moved
          } || haptic
        }
        folderHolds(session, over: folder, fractionY: hit.fractionY, y: point.y, haptic: &haptic)
      case .divider(let divider, _):
        let left = Self.pastFolderIndent(hit.localX, inFolder: true, own: false, session)
        if left != true || !session.keepsOutside(of: divider.folder) {
          haptic = session.updateOverDivider(divider, fractionY: hit.fractionY)
          if session.draggedIsSubTab != false { session.draggedIsSubTab = false }
        }
        if session.hoveredTarget == .pinnedSection { session.hoveredTarget = nil }
        haptic = session.updateFolderExit(left: left) || haptic
      case .folderDropArea(let folder):
        haptic = session.enter(.folder(folder.id))
      case .createPage(nil):
        // No row makes this case (the empty workspace has no New Page row of its own); it stands for Main.
        haptic = session.enter(.emptyArea(.main))
      case .createPage(let section?):
        // The top of its list, right under the button.
        if session.hoveredTarget != .createPage(section), let ws = app.currentWorkspace {
          session.enterCreatePage(section: section, in: ws)
          haptic = true
        }
      case .actions, .pinDropArea:
        let canPinHere = (app.currentWorkspace.map { !$0.isQuick && !$0.isSpecial } ?? false) && PinnedSection.canPin(session)
        if !canPinHere {
          // Junk drawer / special workspaces have no Pinned section, and a New Page can't be pinned: brushing the
          // hairline keeps the page at Top of Main instead of snapping its placeholder back to its home index.
          if let ws = app.currentWorkspace, session.hoveredTarget != .createPage(.main) {
            session.enterCreatePage(section: .main, in: ws)
            haptic = true
          }
        } else if SidebarRowsBuilder.startsAboveHairline(session) {
          // A pinned page crossing the hairline between Pinned and Main: never clear `draggedPosition` (which would
          // teleport the placeholder back up above other pinned pages). Upper half keeps it at the end of Pinned;
          // lower half smoothly hands off to Top of Main.
          if let ws = app.currentWorkspace {
            if hit.fractionY < 0.5 {
              haptic = session.placeAtPinnedEnd(in: ws)
            } else if session.hoveredTarget != .createPage(.main) {
              session.enterCreatePage(section: .main, in: ws)
              haptic = true
            }
          }
        } else {
          // In-place Pin box: keep the dragged row in its current slot (never snapping back below the first page)
          // while hiding its duplicate outline and lighting the Pin box.
          haptic = session.enterInPlacePin()
        }
      case .emptyDropArea(let section):
        haptic = session.enter(.emptyArea(section))
      case .header:
        // Only a header with no row under it (`tabListHit` takes the row under a header).
        session.leaveTargets()
      case .newChat, .liveWall, .hubHeader:
        // Agents' own rows (handled above): no target.
        session.leaveTargets()
      }
    } else if otherTargets, let target = registryHit(point), acceptsDrop(session, on: target) {
      haptic = session.enter(target)
    } else {
      session.leaveTargets()
    }
    if haptic { performHaptic() }
    highlightTile(session.hoveredTarget)
  }

  /// A page held over the middle of a main page's row would attach to it (`TabDragSession.updateAttach`); anywhere else
  /// it's no longer attaching. True while it's over such a middle (the slot stays as it was). Held but not yet attaching,
  /// the pointer is tracked again once the hold is up, so a still pointer pairs too.
  private func attachHolds(_ session: TabDragSession, over tab: BrowserTab, fractionY: Double, y: CGFloat, haptic: inout Bool,
                           inIndent: Bool) -> Bool {
    // In a folder's left indent no hold starts (`TabDragSession.inFolderIndent`): leaving the folder wins.
    session.inFolderIndent = inIndent
    // The list scrolling under the page (held on its edge): rows pass under it, none to pair with. Nor on the empty Side
    // section's label, which stands for Main's end (`keptEmpty`): no row is under the pointer there.
    if edgeScroll.isScrolling || session.keptEmpty != nil {
      if session.holdsRow { haptic = true }
      session.clearAttach()
      return false
    }
    // Capture before `updateAttach`, whose `dwell` clears `hoveredTarget` from `.pinnedSection` to `nil`.
    let wasPin = session.hoveredTarget == .pinnedSection
    let actions = app.actions
    // A folder with that page: a Main page of a workspace that has folders, and pages that can go in.
    let held = session.updateAttach(over: tab, fractionY: fractionY, y: Double(y)) { _, target in
      guard target.workspace != nil, FolderLayout.isMain(target), target.parent == nil else { return false }
      return actions.canGroup(session.roots + [target])
    }
    if held.changed { haptic = true }
    if held.holding, !held.attaching { retrack(session, after: held.waitLeft) }
    // No slot yet (or leaving the in-place Pin box): the row's halves give it one first, then it's held there.
    if held.holding, !held.attaching, (session.draggedPosition == nil || wasPin) { return false }
    return held.holding
  }

  /// A page held over the middle of a folder's row goes into it, at its end, once the row lights
  /// (`TabDragSession.updateFolderHold`), as on a page's row (`attachHolds`). Until then the row places it as before.
  private func folderHolds(_ session: TabDragSession, over folder: PageFolder, fractionY: Double, y: CGFloat, haptic: inout Bool) {
    guard !edgeScroll.isScrolling, session.keptEmpty == nil else {
      if session.holdsRow { haptic = true }
      session.clearAttach()
      return
    }
    let held = session.updateFolderHold(over: folder, fractionY: fractionY, y: Double(y))
    if held.changed { haptic = true }
    if held.holding, !held.attaching { retrack(session, after: held.waitLeft) }
  }

  /// Tracks the pointer again when the hold over a row's middle is up (`TabDragSession.attachDwell`): the last one asked
  /// for runs, the ones before it do nothing.
  private func retrack(_ session: TabDragSession, after wait: TimeInterval) {
    attachRetrack += 1
    let ask = attachRetrack
    DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.01) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.attachRetrack == ask, self.app.sidebar.tabDrag === session, let last = self.lastDragPoint else { return }
        self.track(at: last.point, outside: last.outside)
      }
    }
  }

  /// A favorite tile: over the favorites it moves between places; off them it's being unpinned
  /// by drag, and the list shows where it would land, as for a page (`unpinPreview`, a page drag of the favorite); back
  /// over the favorites, or outside the window, it's a move between places again.
  private func trackFavoriteDrag(_ session: FavoriteDragSession, at point: CGPoint, outside: Bool) {
    let tab = session.draggingFavorite
    let section = app.sidebar.dropFrames.favorites
    let overFavorites = section?.contains(point) == true
    // Docked rail favorite drag: over the visible strip or its drawer, unfavorite into the strip's targets (2026-12-06).
    if let strip, strip.isShownOnScreen {
      if !overFavorites, !outside, let ws = app.currentWorkspace, app.actions.canUnfavorite(tab, into: ws),
         strip.containsStripOrDrawer(windowTopLeft: point) {
        strip.row.drag.trackExternal(atWindowTopLeft: point, app: app)
        updateEdgeScroll(at: point, overList: false)
        return
      }
      strip.row.drag.leaveExternal()
      if !overFavorites || outside {
        updateEdgeScroll(at: point, overList: false)
        return
      }
      updateEdgeScroll(at: point, overList: false)
      let count = tab.favoriteScope.map { app.library.favorites(in: $0).count } ?? 0
      let railPlaces = strip.railFavoriteTileFrames
      if !railPlaces.isEmpty {
        if let place = railPlaces.firstIndex(where: { $0.contains(point) }), place < count, session.update(overPlace: place) {
          performHaptic()
        }
        return
      }
    }
    // Over the pages (once there, until it's back over the tiles or out of the window): the list shows where it would
    // land, only in the current workspace's list when that can take it (shows its set, editable).
    if !overFavorites, !outside, app.sidebar.tabDrag != nil || tabListHit(point) != nil,
       let ws = app.currentWorkspace, app.actions.canUnfavorite(tab, into: ws) {
      trackTabDrag(app.sidebar.tabDrag ?? attachTabDrag(tab), at: point, outside: false, otherTargets: false)
      return
    }
    if overFavorites || outside { endUnfavoritePreview() }
    updateEdgeScroll(at: point, overList: false)
    // The place under the pointer from the grid's geometry (the places don't move while the tiles change order; the
    // gaps between tiles leave it where it is; so does the "+"'s place, kept empty meanwhile).
    let count = tab.favoriteScope.map { app.library.favorites(in: $0).count } ?? 0
    if let section, let place = FavoriteGrid.place(at: CGPoint(x: point.x - section.minX, y: point.y - section.minY),
                                                 places: FavoriteGrid.places(favorites: count, limit: app.library.favoriteLimit,
                                                                             width: section.width),
                                                 width: section.width),
       place < count, session.update(overPlace: place) {
      performHaptic()
    }
  }

  /// A page over a folder's left indent, where its pages start (`localX`, from the row's left edge): out of the folder
  /// (`TabDragSession.updateFolderExit`), back in 8 pt right of it. Its own row, out of the card once it's out, keeps it
  /// out until then. Nil over a row in no folder (not its own): no say.
  static func pastFolderIndent(_ localX: CGFloat, inFolder: Bool, own: Bool, _ session: TabDragSession) -> Bool? {
    guard inFolder || (own && session.leavesFolder) else { return nil }
    if localX < FolderMetrics.indent { return true }
    if localX > FolderMetrics.indent + 8 { return false }
    return session.leavesFolder
  }

  /// A page drag of `tab` (the list shows its projection): a page picked up, or a favorite off the tiles, which is
  /// unpinned where it's dropped.
  private func attachTabDrag(_ tab: BrowserTab, existingSession: TabDragSession? = nil,
                             startedAt: CFTimeInterval? = nil) -> TabDragSession {
    let session = existingSession ?? TabDragSession(draggingTab: tab)
    if existingSession != nil { session.leaveTargets() }
    tabDragStart = startedAt ?? clock()
    tab.liveState.isDraggedInSidebar = true
    app.sidebar.tabDrag = session
    return session
  }

  // MARK: Shared drag timing thresholds (used by StripDrag / StripDropDown; column drags shift 0 pt on pickup)

  static let pickUpHold: CFTimeInterval = 0.3
  static let pinRise: CGFloat = 8
  static let splitDropAreaDelay: CFTimeInterval = 0.25
  private var tabDragStart: CFTimeInterval = 0
  private func detachTabDrag() {
    app.sidebar.tabDrag?.draggingTab?.liveState.isDraggedInSidebar = false
    if app.sidebar.tabDrag != nil { app.sidebar.tabDrag = nil }
  }

  /// Back over the tiles (or out of the window): the favorite's page drag ends, the list closes the gap.
  private func endUnfavoritePreview() {
    guard app.sidebar.favoriteDrag != nil, app.sidebar.tabDrag != nil else { return }
    detachTabDrag()
    highlightTile(nil)
  }


  // MARK: The list moving under a still pointer

  private var listMovedRetrackScheduled = false

  /// The list moved under the pointer (the drag's rows came in as it started): tracked again once that's laid out, so a
  /// pointer held still from the pick-up has the target that's under it now, and a release does what's shown (else
  /// the lift puts the split screen's drop area under a still pointer, unlit, and a release after its wait sends the
  /// page to the split screen).
  func retrackAfterListMoved() {
    guard isDragging, !listMovedRetrackScheduled else { return }
    listMovedRetrackScheduled = true
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.listMovedRetrackScheduled = false
        guard self.isDragging, let last = self.lastDragPoint else { return }
        self.track(at: last.point, outside: last.outside)
      }
    }
  }

  // MARK: Scrolling the list under the page

  /// The pointer's last place in the drag (window, top-left) and whether it was outside the window.
  private var lastDragPoint: (point: CGPoint, outside: Bool)?
  /// The latest track asked for when a hold over a row's middle is up (`retrack(_:after:)`).
  private var attachRetrack = 0
  private var edgeScroll = DragEdgeScroll.Tracker()
  /// The part of the list scrolling under the page held on its edge, and how fast (`DragEdgeScroll`).
  private var edgeScrollVelocity: (part: Int, velocity: CGFloat)?
  private var edgeScrollLink: CADisplayLink?
  private var edgeScrollTicker: EdgeScrollTicker?
  private var lastEdgeScrollTick: CFTimeInterval = 0
  /// What the last tracking saw of the list's edge (`edgeScrollTick`): the pointer, and the list's parts there (nil
  /// off the list's rows).
  private var lastEdgeTrack: (point: CGPoint, parts: [DragEdgeScroll.Part]?)?

  /// The list scrolled (a wheel or trackpad scroll under a still pointer, as well as the edge scroll's own): the next
  /// edge-scroll frame tracks the pointer again, as the parts it compares don't carry the scroll offset.
  func listScrolledUnderDrag() {
    lastEdgeTrack = nil
  }

  /// The page at `point` over the list (`overList`, when the list takes it) or elsewhere: the list scrolls while it's
  /// held in a zone on its edge, and stops when it leaves the zone.
  private func updateEdgeScroll(at point: CGPoint, overList: Bool) {
    let parts = overList && tabList?.isInRowsColumn(point) == true ? tabList?.dragScrollParts() : nil
    lastEdgeTrack = (point, parts)
    updateEdgeScroll(pointerY: point.y, parts: parts)
  }

  private func updateEdgeScroll(pointerY y: CGFloat, parts: [DragEdgeScroll.Part]?) {
    edgeScrollVelocity = edgeScroll.update(pointerY: y, parts: parts, now: CACurrentMediaTime())
    // Ticking while the pointer is in a zone: its wait runs out under a still pointer too.
    if !edgeScroll.isInZone {
      stopEdgeScroll()
    } else if edgeScrollLink == nil, let view = window?.contentView {
      // On the display's frames, in every run loop mode (the button is held: AppKit may be tracking the mouse).
      let ticker = edgeScrollTicker ?? EdgeScrollTicker { [weak self] in self?.edgeScrollTick() }
      edgeScrollTicker = ticker
      let link = view.displayLink(target: ticker, selector: #selector(EdgeScrollTicker.tick(_:)))
      link.add(to: .main, forMode: .common)
      edgeScrollLink = link
      lastEdgeScrollTick = CACurrentMediaTime()
    }
  }

  private func stopEdgeScroll() {
    edgeScrollLink?.invalidate()
    edgeScrollLink = nil
  }

  /// One frame with the page in a zone: the list scrolls under it once the zone's wait is over, and the pointer is
  /// tracked again when the list scrolled or its parts moved under it (or the pointer moved), so the slot follows the
  /// rows going by. Otherwise only the zone's wait goes on, on the same clock, so a still pointer's wait runs out when it
  /// did. Rows remade in place under a still pointer are tracked at the next move or the release, as outside a zone
  /// (the release tracks again, `handleMouseUp`; a pointer move is tracked by its own event).
  private func edgeScrollTick() {
    let now = CACurrentMediaTime()
    let dt = min(1.0 / 30, max(0, now - lastEdgeScrollTick))
    lastEdgeScrollTick = now
    guard isDragging, let last = lastDragPoint, let tabList else {
      stopEdgeScroll()
      return
    }
    var scrolled = false
    if let scroll = edgeScrollVelocity, tabList.scrollDragPart(scroll.part, by: scroll.velocity * dt) {
      edgeScrolledDistance += abs(scroll.velocity * dt)
      scrolled = true
    }
    if !SidebarDragFixes.edgeScrollTracksEveryFrame, !scrolled, let seen = lastEdgeTrack, seen.point == last.point,
       let parts = seen.parts, tabList.isInRowsColumn(last.point), tabList.dragScrollParts() == parts {
      edgeScrollUntrackedTicks += 1
      updateEdgeScroll(pointerY: last.point.y, parts: parts)
      return
    }
    track(at: last.point, outside: last.outside)
  }

  /// Edge-scroll frames with nothing moved, so not tracked again (perf, E2E).
  private(set) var edgeScrollUntrackedTicks = 0

  /// Points the list has scrolled under dragged pages so far (E2E).
  private(set) var edgeScrolledDistance: CGFloat = 0

  /// Haptics fired by drags so far (E2E: a trackpad tick can't be observed from outside).
  private(set) var hapticCount = 0
  func performHaptic() {
    hapticCount += 1
    Haptics.perform(.alignment)
  }

  /// A workspace tile across the private browsing boundary is no target for the page (`BrowserActions.canMove`).
  private func acceptsDrop(_ session: TabDragSession, on target: SidebarDropTarget) -> Bool {
    // A folder dragged by its row: only onto a workspace's tile it can move to whole (`BrowserActions.canMoveFolder`).
    if let folder = session.draggedFolder {
      guard case .workspace(let id) = target, let workspace = app.library.workspace(withID: id) else { return false }
      return app.actions.canMoveFolder(folder, to: workspace)
    }
    guard let tab = session.draggingTab else { return false }
    return acceptsDrop(of: tab, on: target)
  }

  private func acceptsDrop(of tab: BrowserTab, on target: SidebarDropTarget) -> Bool {
    guard case .workspace(let id) = target, let workspace = app.library.workspace(withID: id) else {
      // From Agents, only out to another workspace: its split screen and favorites take no page by drag.
      return tab.workspace?.isAgents != true
    }
    // Agents holds threads' pages: another workspace's page isn't dropped into it.
    if workspace.isAgents { return false }
    return app.actions.canMove(tab, to: workspace)
  }

  /// The workspace tile under a dragged page (per-workspace flag: only the tiles that change re-render).
  private weak var highlightedTile: Workspace?
  private func highlightTile(_ target: SidebarDropTarget?) {
    var workspace: Workspace?
    if case .workspace(let id)? = target { workspace = app.library.workspace(withID: id) }
    guard workspace !== highlightedTile else { return }
    highlightedTile?.liveState.isTabDropTarget = false
    workspace?.liveState.isTabDropTarget = true
    highlightedTile = workspace
  }

  private struct ListHit {
    var row: SidebarRow
    var fractionY: Double
    var localX: CGFloat
    var width: CGFloat
  }

  /// The row under `point` in the Main part of the list or the Side section's (`TabListContainerView`). A section's
  /// header is the top of its section: it hits the top edge of the row under it, so a page dragged up past Main's
  /// first row still lands in Main rather than on the header. So does its copy stuck on the part's top edge
  /// (`StickySectionHeader`).
  private func tabListHit(_ point: CGPoint) -> ListHit? {
    guard let window, let tabList, let content = window.contentView else { return nil }
    // Only a list shown in the drag's window: with the sidebar at the top or bottom the column's list isn't on screen,
    // and a page pulled down from the strip's pill was hit on its rows (its stuck labels too).
    func shown(_ table: NSTableView) -> Bool {
      guard let scroll = table.enclosingScrollView else { return false }
      return !scroll.isHidden && scroll.window === window
    }
    // Check Main's stuck "Drop here to lock" / hairline BEFORE edge-scroll clamping and shifted scroll-view bounds,
    // because `container.main.scroll` shifts down while the stuck drop box is expanded.
    let rawWindowPoint = NSPoint(x: point.x, y: content.bounds.height - point.y)
    if let mainTable = tabList.table, shown(mainTable), let stuck = tabList.stuckLabelHit(at: rawWindowPoint, in: mainTable) {
      let localX = mainTable.convert(rawWindowPoint, from: nil).x - mainTable.bounds.minX
      return ListHit(row: stuck.row, fractionY: stuck.fractionY, localX: localX, width: mainTable.bounds.width)
    }
    // Past the list's edge in a scroll zone, or on the Side section's label: on the rows there (`dragHitY`).
    let windowPoint = NSPoint(x: point.x, y: content.bounds.height - tabList.dragHitY(point.y, zone: edgeScroll.currentZone))
    for table in tabList.tables where shown(table) {
      var local = table.convert(windowPoint, from: nil)
      // Route against the stationary part frame (not the shifted scroll frame) so Main's lock-drop shift never steals Side.
      guard tabList.containsPart(of: table, at: windowPoint), local.x >= table.bounds.minX, local.x < table.bounds.maxX else { continue }
      // A section's label stuck on the part's top edge is the top of its section too: the top edge of the first row
      // wholly under it (the rows under the label are hidden, and the one it cuts would put the slot half under it).
      var underHeader = false
      // (The title stuck alone over pinned pages too: the slot shows right above the pinned page under it, and a release
      // there locks the page. Taken as the title in its place, New Page far down the list, the list jumped to it.)
      if let labelBottom = tabList.stuckLabelBottom(in: table), local.y < labelBottom {
        if let stuck = tabList.stuckLabelHit(at: windowPoint, in: table) {
          return ListHit(row: stuck.row, fractionY: stuck.fractionY, localX: local.x - table.bounds.minX, width: table.bounds.width)
        }
        let cut = table.row(at: NSPoint(x: local.x, y: labelBottom + 0.5))
        let whole = cut >= 0 && table.rect(ofRow: cut).minY < labelBottom - 0.5 && cut + 1 < table.numberOfRows ? cut + 1 : cut
        local.y = whole >= 0 ? table.rect(ofRow: whole).minY + 0.5 : labelBottom + 0.5
        underHeader = true
      }
      if table.numberOfRows > 0 {
        local.y = DragEdgeScroll.rowY(local.y, rowsEnd: table.rect(ofRow: table.numberOfRows - 1).maxY)
      }
      var index = table.row(at: local)
      guard index >= 0, var row = tabList.row(index, in: table) else { return nil }
      // A section's label is the top of its pages: Main's and the Side section's stand for their New Page button (the
      // first place under their line, never the pinned pages right under the label) or, without pages, their drop
      // area.
      // (With Classic sidebar on, as before the Pinned section: the row under the label.)
      if PinnedSection.isEnabled, case .header(let section) = row.kind {
        let target = ((index + 1)..<tabList.numberOfRows(in: table)).first { i in
          switch tabList.row(i, in: table)?.kind {
          case .createPage(let s?)?: return s == section
          case .emptyDropArea(let s)?: return s == section
          default: return false
          }
        }
        if let target, let next = tabList.row(target, in: table) {
          index = target
          row = next
          underHeader = true
        }
      }
      while case .header = row.kind, let next = tabList.row(index + 1, in: table) {
        index += 1
        row = next
        underHeader = true
      }
      let rect = table.rect(ofRow: index)
      let padTop = row.card?.paddingTop ?? 0
      let padBottom = row.card?.paddingBottom ?? 0
      let innerHeight = max(1, rect.height - padTop - padBottom)
      let fractionY = underHeader ? 0 : min(1, max(0, Double((local.y - (rect.minY + padTop)) / innerHeight)))
      return ListHit(row: row, fractionY: fractionY, localX: local.x - rect.minX, width: rect.width)
    }
    return nil
  }

  private func registryHit(_ point: CGPoint) -> SidebarDropTarget? {
    let frames = app.sidebar.dropFrames
    // The current workspace's split screen: a page of another workspace (out of a hovered one's list) would go to its own
    // workspace's side.
    if let f = frames.splitScreen, f.contains(point), app.sidebar.tabDrag?.draggingTab?.workspace === app.currentWorkspace {
      return .splitScreen(toSide: true)
    }
    if let f = frames.visibleNewWorkspaceButton, f.contains(point) { return .newWorkspaceButton }
    // Only into the set the tiles show (the current workspace's): a page of a workspace with another set would be pinned
    // where it can't be seen. Never from a private workspace, which shows the shared set only to open.
    if let f = frames.favorites, f.contains(point), !app.workspaceRow.occludes(point),
       let tab = app.sidebar.tabDrag?.draggingTab, app.actions.canMakeFavorite(tab),
       let scope = app.currentWorkspace?.editableFavoriteScope, tab.workspace?.editableFavoriteScope == scope {
      return .favorites
    }
    // Any tile but the dragged page's own workspace.
    let source = app.sidebar.tabDrag?.workspace ?? app.currentWorkspace
    // Only a tile that takes the drop (`TabDropResolver.tileTakesDrops`): not an archived one, nor Agents.
    if let (id, _) = frames.pageDropWorkspace(at: point), id != source?.id,
       app.library.workspace(withID: id).map(TabDropResolver.tileTakesDrops) == true {
      return .workspace(id)
    }
    // The other pane's card, with the split screen open (picked up by its title or its row): the main card sends a side
    // page to Main (⇧←), the side card a main page to the split screen (⇧→). Last, so the floating sidebar's tiles, "+"
    // and favorites over a card stay theirs.
    if let tab = app.sidebar.tabDrag?.draggingTab, Self.otherPaneTakes(tab, app: app) {
      if tab.displayInSideView, let f = frames.mainCard, f.contains(point) { return .splitScreen(toSide: false) }
      // A side page picked out of its pair: the side card keeps it there, unpaired.
      if !tab.displayInSideView || tab.attachedToID != nil, let f = frames.sideCard, f.contains(point) {
        return .splitScreen(toSide: true)
      }
    }
    // "Attach to" over the main card: last too, and never over the sidebar's column (a floating sidebar over the card).
    if let f = frames.pairCard, f.contains(point), tabList?.isInRowsColumn(point) != true,
       let session = app.sidebar.tabDrag, let tab = session.draggingTab,
       Self.pairTakes(tab, rootsCount: session.roots.count, app: app) {
      return .pairWithMain
    }
    return nil
  }

  /// Whether the other pane's card takes `tab` dragged over it (`PaneDropTarget`): a page of the current workspace
  /// (not Agents'; not a folder or divider, which only moves in the list), with the split screen open on a page or its
  /// home (not Dew Agent, Downloads or an extension's panel, which a drop would replace; not the drop area of a closed one,
  /// `showHover`).
  static func otherPaneTakes(_ tab: BrowserTab, app: AppState) -> Bool {
    tab.workspace === app.currentWorkspace && tab.workspace?.isAgents != true && app.sidebar.tabDrag?.movesGroup != true
      && app.rightPanel.showing && !app.rightPanel.showHover && [.sideWebView, .home].contains(app.rightPanel.sideViewType)
  }

  /// The non-group, non-favorite page currently being dragged by either the shared controller or the strip locally
  /// (`SplitDropTarget` and `pairTakes` read this so pane and "Attach to" cards appear immediately on strip lift, 2026-12-06).
  static func activePageDrag(app: AppState) -> (tab: BrowserTab, rootsCount: Int)? {
    if let session = app.sidebar.tabDrag {
      guard !session.movesGroup, app.sidebar.favoriteDrag == nil, let tab = session.draggingTab else { return nil }
      return (tab, session.roots.count)
    }
    if let stripDrag = app.dragController.strip?.row.drag, let lifted = stripDrag.lifted, !lifted.favorite,
       case .page(let page) = lifted.dragged {
      let rootsCount = stripDrag.carriedSession?.roots.count ?? TabDragSession(draggingTab: page).roots.count
      return (page, rootsCount)
    }
    return nil
  }

  /// Whether the main card's "Attach to" area takes `tab`: one page of the current workspace (not
  /// several: only one page attaches; not Agents'; not a folder or divider), that can attach to the main page shown
  /// and isn't attached to it already, over hover mode's drop area or with the split screen open on a page or its home.
  static func pairTakes(_ tab: BrowserTab, rootsCount: Int? = nil, app: AppState) -> Bool {
    let count: Int
    if let rootsCount {
      count = rootsCount
    } else {
      guard let active = activePageDrag(app: app), active.tab === tab else { return false }
      count = active.rootsCount
    }
    guard count == 1,
          let workspace = tab.workspace, workspace === app.currentWorkspace, !workspace.isAgents,
          let main = app.mainPaneTab, main.workspace === workspace, main !== tab, workspace.attachedMain(of: tab) !== main
    else { return false }
    // With the split screen open the main card takes a side page to Main (`otherPaneTakes`): only a main page attaches there.
    let open = app.rightPanel.showing && !app.rightPanel.showHover && [.sideWebView, .home].contains(app.rightPanel.sideViewType)
      && !tab.displayInSideView
    return (app.rightPanel.showHover || open) && app.actions.canAttach(tab, to: main)
  }

  /// Whether a page's title in the top bar carries it (`beginAddressDrag`): the page a pane of the current workspace
  /// shows, not in Agents (its split screen is the page beside a thread's chat). The main page with the split screen
  /// closed too: the drop area comes in on the right.
  static func addressCarries(_ tab: BrowserTab, app: AppState) -> Bool {
    guard let workspace = app.currentWorkspace, tab.workspace === workspace, !workspace.isAgents else { return false }
    return tab.displayInSideView ? app.splitScreenShowsSideTab && workspace.secondaryTab === tab : workspace.primaryTab === tab
  }

  // MARK: Drop

  /// When the last drag was released (E2E: the drop's rows come in the release's turn, `TabListController.dragEnded`).
  private(set) var releaseTime: CFTimeInterval = 0

  func handleMouseUp(_ event: NSEvent) {
    FolderDropIn.mark("mouse up")
    releaseTime = CACurrentMediaTime()
    // Strip-origin drag released in another Dew window (not the drag's own window or its preview panel): cancel cleanly
    // instead of converting that window's coordinates into an exterior tear-out; column drags keep their own behavior (2026-12-06).
    if isStripOriginDrag, let eventWindow = event.window, eventWindow !== window, eventWindow !== panel {
      finish()
      strip?.row.drag.cancel()
      return
    }
    if isStripOriginDrag, let stripDrag = strip?.row.drag,
       let point = topLeftPoint(event), let size = window?.contentView?.bounds.size {
      let outside = point.x < 0 || point.y < 0 || point.x > size.width || point.y > size.height
      if stripDrag.reclaimAndCommitOnRelease(atWindowTopLeft: point, outside: outside, app: app) {
        FolderDropIn.mark("drop done")
        return
      }
    }
    if event.window != nil { handleDragged(event) }
    let state = signposter.beginInterval("dropCommit")
    isCommitting = true
    defer {
      isCommitting = false
      signposter.endInterval("dropCommit", state)
    }
    if let session = app.sidebar.favoriteDrag {
      if let strip, strip.row.drag.isExternalActive {
        strip.row.drag.commitExternal(app: app)
      } else if let list = app.sidebar.tabDrag {
        // Released on a place in the list: unpinned there (anywhere else it stays pinned, in its place).
        if let ws = app.currentWorkspace, list.hoveredTarget != nil || list.draggedPosition != nil {
          TabDropResolver.dropFavoriteOnList(list, in: ws, actions: app.actions)
        }
      } else if let point = topLeftPoint(event), app.sidebar.dropFrames.favorites?.contains(point) == true {
        // Released over the favorites: the set takes the shown order; anywhere else the tile goes back.
        session.drop(in: app.library)
      }
    } else if let session = app.sidebar.tabDrag {
      commitTabDrag(session)
    } else if let session = app.sidebar.workspaceDrag {
      if let point = topLeftPoint(event), let (id, _) = app.sidebar.dropFrames.workspace(at: point) {
        if app.workspaceRow.handlesWorkspaceTiles {
          // The row: only on a regular tile (Dew's own and the "+" in the bottom bar, and the row's padding leave the order
          // as it was). The dragged tile's own placeholder counts: the row draws it at its projected place,
          // so it is what's under the pointer once the tile has moved, and the session's place is what the drop commits
          // (its own place until it has moved: no change).
          if app.workspaceRow.isInteractive, let target = app.library.workspace(withID: id), !target.isSpecial {
            session.drop(actions: app.actions)
          }
        } else {
          session.drop(actions: app.actions)
        }
      }
    }
    finish()
    FolderDropIn.mark("drop done")
  }

  /// Tracks at a release point handed over directly from `StripDrag.ended` and commits once through the shared path (2026-12-06).
  func commitAt(windowPoint point: CGPoint, outside: Bool) {
    releaseTime = CACurrentMediaTime()
    lastDragPoint = (point, outside)
    track(at: point, outside: outside)
    isCommitting = true
    if let session = app.sidebar.tabDrag { commitTabDrag(session) }
    isCommitting = false
    finish()
  }

  private func commitTabDrag(_ session: TabDragSession) {
    let actions = app.actions
    let mainRootsBefore = Set(session.roots.filter { !$0.displayInSideView }.map(\.id))
    let wasPairedSide = session.draggingTab.map { $0.displayInSideView && $0.attachedToID != nil } == true
    defer {
      // A committed move into Side (any Main root moved to Side, or a paired Side page detached onto Side) keeps the
      // split screen open showing the moved page instead of closing a drag-opened hover preview (2026-12-07).
      let movedMainToSide = session.roots.contains {
        $0.workspace === app.currentWorkspace && $0.displayInSideView && mainRootsBefore.contains($0.id)
      }
      let detachedToSide = wasPairedSide
        && session.draggingTab.map { $0.workspace === app.currentWorkspace && $0.displayInSideView && $0.attachedToID == nil } == true
      if movedMainToSide || detachedToSide {
        session.openedSplitScreenForDrag = false
      }
    }
    if session.isOutsideWindow {
      // A folder or divider doesn't become mini-windows.
      if !session.movesGroup { TabDropResolver.dropOutsideWindow(session: session, actions: actions, effects: app.effects) }
      return
    }
    if let strip, strip.row.drag.isExternalActive {
      strip.row.drag.commitExternal(app: app)
      return
    }
    // A slot in a closed folder or divider: its row takes the pages in (the drop-in, once they've gone in).
    let closedRow = session.hoveredTarget == nil ? session.closedRowID.flatMap { closedRowCount($0, in: session) } : nil
    defer { if let closedRow { beginDropIn(closedRow, session: session) } }
    // What the drag shows is what happens (`trackTabDrag`): the lit target, else the slot in the list, else nothing.
    switch session.hoveredTarget {
    case .emptyArea(let section): TabDropResolver.dropOnSection(section, session: session, actions: actions)
    case .workspace(let id):
      if let ws = app.library.workspace(withID: id) {
        TabDropResolver.dropOnWorkspace(ws, session: session, actions: actions)
      }
    case .newWorkspaceButton: TabDropResolver.dropOnNewWorkspaceButton(session: session, actions: actions)
    case .favorites: TabDropResolver.dropOnFavorites(session: session, actions: actions)
    case .splitScreen(let toSide):
      session.openedSplitScreenForDrag = false
      TabDropResolver.dropOnSplitScreen(session: session, actions: actions, toSide: toSide)
    case .pairWithMain:
      // Paired with the page on the main card. Hover mode this drag opened closes first, so the pair's Undo finds the
      // split screen as it was before the drag; the pair opens it again to show itself.
      if let main = app.mainPaneTab {
        if session.openedSplitScreenForDrag {
          app.rightPanel.showHover = false
          app.rightPanel.showing = false
          session.openedSplitScreenForDrag = false
        }
        if let tab = session.draggingTab { actions.attach(tab, to: main) }
      }
    case .createPage(let section):
      TabDropResolver.dropOnCreatePage(section, session: session, actions: actions)
    case .pinnedSection:
      TabDropResolver.dropOnPinnedSection(session: session, actions: actions)
    case .folder(let id):
      if let folder = session.workspace?.folder(withID: id) {
        TabDropResolver.dropIntoFolder(folder, session: session, actions: actions)
      }
    case nil:
      // (A lit page's or folder's row takes the pages even with no slot in the list: `TabDragSession.holdsRow`.)
      if session.draggedPosition != nil || session.holdsRow,
         case .madeFolder(let id) = TabDropResolver.dropOnList(session, actions: actions) {
        // A folder made on a page's row: its name ready to type, as New Folder's.
        app.sidebar.renamingFolderItemID = id
        actions.hints.signal(.folderMade)
      }
    }
  }

  /// A closed folder's or divider's row and how many pages it has (`TabDragSession.closedRowID`).
  private func closedRowCount(_ id: UUID, in session: TabDragSession) -> (id: UUID, count: Int)? {
    guard let ws = session.workspace else { return nil }
    if let folder = ws.folder(withID: id) { return (id, FolderLayout.pages(in: folder).count) }
    for folder in ws.folders { if let d = folder.divider(withID: id) { return (id, FolderLayout.pages(under: d).count) } }
    return nil
  }

  /// Pages went into a closed folder or divider (its count grew): the preview is swallowed by its icon, which bounces
  /// as the row glows and its count ticks up (`FolderDropIn`). Nothing moves with animations off or Reduce Motion.
  private func beginDropIn(_ row: (id: UUID, count: Int), session: TabDragSession) {
    guard FolderDropIn.plays(app), let window, let now = closedRowCount(row.id, in: session), now.count > row.count,
          FolderIconAnchors.screenCenter(of: row.id, in: window) != nil else { return }
    gulpTarget = row.id
    app.sidebar.dropIn = FolderDropIn(itemID: row.id, countBefore: row.count)
  }

  /// The page is in: the row's bounce and glow, and its count up (`FolderDropIn`).
  private func landDropIn(_ id: UUID) {
    // (A landing the strip committed for this preview is the strip's to land, by its own number: `landPreview`.)
    if StripLandings.landShared(into: id, in: app.sidebar) { return }
    guard app.sidebar.dropIn?.itemID == id else { return }
    FolderDropIn.mark("landed")
    app.sidebar.dropIn = nil
    app.sidebar.dropInLandings[id, default: 0] += 1
  }

  /// Ends the drag (drop or cancel): restores the split panel, cursor, hover.
  func finish(preservingPanel: Bool = false) {
    isStripOriginDrag = false
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    stopEdgeScroll()
    edgeScroll = DragEdgeScroll.Tracker()
    edgeScrollVelocity = nil
    lastDragPoint = nil
    if cursorPushed {
      NSCursor.pop()
      cursorPushed = false
      if let main = window as? MainWindow {
        main.setCursorRectsHold(.drag, false)
      } else {
        window?.enableCursorRects()
        window?.resetCursorRects()
      }
    }
    if let id = gulpTarget, let panel, let window {
      // Into the closed folder's icon (`beginDropIn`), then hidden. Read again at each frame: the row moves up as the
      // drag's section labels go.
      FolderDropIn.mark("gulp")
      flying = panel
      panel.gulp(into: { [weak window] in window.flatMap { FolderIconAnchors.screenCenter(of: id, in: $0) } },
                 duration: Motion.duration(FolderDropIn.gulpDuration), landsAt: FolderDropIn.landsAt) { [weak self] in self?.landDropIn(id) }
    } else {
      panel?.orderOut(nil)
      panel?.clear()
    }
    gulpTarget = nil
    panel = nil
    // Observation notifies on every set, even of an unchanged value: only write what changes (a `workspaceDrag = nil`
    // after a page drag re-rendered every workspace tile and the root view).
    app.workspaceRow.dragEnded()
    app.workspaceRow.view?.stopAutoscroll()
    if !preservingPanel, let session = app.sidebar.tabDrag {
      let wasHover = app.rightPanel.showHover
      if wasHover { app.rightPanel.showHover = false }
      // Hover mode this drag opened closes unless a drop kept it (a drop on Side or "Attach to" clears the mark,
      // or opening a real Side page cleared `showHover`): a side page picked out of its pair and let go elsewhere too.
      if session.openedSplitScreenForDrag, wasHover {
        app.rightPanel.showing = false
      } else if session.draggingTab?.displayInSideView == true {
        if app.rightPanel.sideViewType != .sideWebView { app.rightPanel.sideViewType = .sideWebView }
      }
    }
    highlightTile(nil)
    if app.sidebar.addressDragTabID != nil { app.sidebar.addressDragTabID = nil }
    detachTabDrag()
    if app.sidebar.workspaceDrag != nil { app.sidebar.workspaceDrag = nil }
    if app.sidebar.favoriteDrag != nil { app.sidebar.favoriteDrag = nil }
    if app.layout.isDraggingSidebarItem { app.layout.isDraggingSidebarItem = false }
    strip?.row.drag.endExternal()
    app.refreshDisplayedTabs()
    // The list's rows for the drop (or the cancel) don't wait for a frame: they come before the run loop goes on.
    tabList?.dragEnded()
  }

  // MARK: Preview panel

  enum PreviewSubject {
    case tab(TabDragSession)
    /// A folder or divider: its row's icon (a folder's open or closed, as it is) and name.
    case folder(TabDragSession, title: String, icon: String?, fallback: String, open: Bool)
    case workspace(Workspace)
    case favorite(BrowserTab)
  }

  // MARK: Test / E2E hooks

  /// Window (top-left) frame of the row showing `tabID`, scrolling it into view first.
  func rowFrame(tabID: UUID) -> CGRect? {
    guard let window, let content = window.contentView, let tabList, let i = tabList.rowIndex(ofTab: tabID) else { return nil }
    tabList.scrollRowToVisible(i)
    guard let r = tabList.rowRectInWindow(i) else { return nil }
    return CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
  }

  /// Posts REAL mouse events through `NSApp.postEvent` (mouse-down on `start`, drags along `path` in ≥ 4 steps per
  /// segment, mouse-up at the end), so the row's drag, the local monitor and the drop run exactly as for a user.
  func postDrag(from start: CGPoint, path: [CGPoint], stepDelay: Duration = .milliseconds(8)) async {
    guard let window, let content = window.contentView else { return }
    func post(_ type: NSEvent.EventType, _ p: CGPoint, _ n: Int) {
      let location = NSPoint(x: p.x, y: content.bounds.height - p.y)
      if let e = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                    windowNumber: window.windowNumber, context: nil, eventNumber: n, clickCount: 1,
                                    pressure: type == .leftMouseUp ? 0 : 1) {
#if DEW_E2E
        Harness.hooks?.trackPointer(e)
#endif
        NSApp.postEvent(e, atStart: false)
      }
    }
    var n = Int.random(in: 1000...1_000_000)
    post(.leftMouseDown, start, n)
    try? await Task.sleep(for: stepDelay)
    var last = start
    for target in path {
      for k in 1...4 {
        let t = CGFloat(k) / 4
        n += 1
        post(.leftMouseDragged, CGPoint(x: last.x + (target.x - last.x) * t, y: last.y + (target.y - last.y) * t), n)
        try? await Task.sleep(for: stepDelay)
      }
      last = target
    }
    n += 1
    post(.leftMouseUp, last, n)
    try? await Task.sleep(for: .milliseconds(50))
  }

  /// Drives a drag through the real engine path with synthetic events: mouse-down on `from` (window top-left
  /// coordinates), drags through `path`, releases at the last point. Returns after mouse-up.
  func simulateDrag(tab: BrowserTab, path: [CGPoint]) {
    guard let window, let content = window.contentView, let first = path.first else { return }
    func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent? {
      NSEvent.mouseEvent(with: type, location: NSPoint(x: p.x, y: content.bounds.height - p.y), modifierFlags: [],
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                         eventNumber: Int.random(in: 1...Int(Int32.max)), clickCount: 1, pressure: 1)
    }
    beginTabDrag(tab)
    for p in path { if let e = event(.leftMouseDragged, p) { handleDragged(e) } }
    if let up = event(.leftMouseUp, path.last ?? first) { handleMouseUp(up) }
  }
}

/// The display link's target for the list scrolling under a dragged page (`DragController.updateEdgeScroll`), and for a
/// gulp following its folder's icon (`DragPreviewPanelBase.followIcon`).
@MainActor
private final class EdgeScrollTicker: NSObject {
  private let onTick: @MainActor () -> Void
  init(_ onTick: @escaping @MainActor () -> Void) { self.onTick = onTick }
  @objc func tick(_ link: CADisplayLink) { onTick() }
}

/// Borderless, non-activating floating panel that follows the cursor: the drag preview's panel,
/// with the gulp into a closed folder. Its subclass (`DragPreviewPanel`, DragPreview.swift: the preview in AppKit) puts
/// its preview's view in (`install`), shows it (`prepareShow` first) and drops it (`clear`).
///
/// Only `clear` and `stepScaleChanged` are for a subclass; the rest is `final`. A subclass in another file otherwise
/// lists them in its class metadata, and Debug's file-by-file build didn't link: the methods taking
/// `@MainActor @Sendable` closures (`gulp`, `startGulp`, `stepGulp`) came out undefined for `DragPreviewPanel`.
class DragPreviewPanelBase: NSPanel {
  /// The preview sits in two plain views a gulp animates (`gulp`): `mover` carries its way into the icon and its fade,
  /// `scaler` its shrink. Out of a gulp both fill the panel.
  private let mover = NSView()
  private let scaler = NSView()
  /// The preview's size while it's swallowed by a closed folder, in the stepped arm (`stepGulp`; 1 = whole): the
  /// subclass draws it (`stepScaleChanged`).
  private(set) var stepScale: CGFloat = 1 {
    didSet { if stepScale != oldValue { stepScaleChanged() } }
  }
  /// Bumped by each `show` and `gulp`: a gulp's end hides only the preview it was for.
  private var generation = 0
  private var gulpTask: Task<Void, Never>?
  /// The gulp Core Animation runs, while it's on (`startGulp`).
  private var running: RunningGulp?

  private struct RunningGulp {
    let generation: Int
    /// The cursor point at the drop and the preview's rect then, on screen.
    let cursor: CGPoint
    let content: CGRect
    /// The icon's place the move first headed for, its latest, and the one before (E2E: a frame may not show the
    /// latest move yet).
    let firstEnd: CGPoint
    var end: CGPoint
    var previousEnd: CGPoint
    let target: @MainActor @Sendable () -> CGPoint?
    let landed: @MainActor @Sendable () -> Void
    var hasLanded = false
    /// When it began (`CACurrentMediaTime`) and how long it runs.
    let begin: CFTimeInterval
    let duration: TimeInterval
    let link: CADisplayLink
    let timers: [Timer]
  }

  /// The keys of the gulp's animations: on `mover`, its move, the icon's moves since (additive) and its fade; on
  /// `scaler`, its shrink.
  private static let moverKeys = ["gulp.move", "gulp.retarget", "gulp.fade"]
  private static let scalerKey = "gulp.shrink"
  /// Room the panel leaves around where the gulp ends, so the icon can move a little without the panel growing again.
  private static let slack = CGSize(width: 24, height: 96)

  init() {
    super.init(contentRect: NSRect(origin: .zero, size: NSSize(width: 190, height: 175)),
               styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView], backing: .buffered, defer: false)
    isFloatingPanel = true
    level = .floating
    collectionBehavior.insert(.fullScreenAuxiliary)
    hidesOnDeactivate = true
    backgroundColor = .clear
    isOpaque = false
    hasShadow = false
    ignoresMouseEvents = true
    // No window fade: a reused panel's orderOut otherwise ran a ~0.5 s synchronous fade at every drop.
    animationBehavior = .none
    let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
    root.wantsLayer = true
    mover.frame = root.bounds
    mover.autoresizingMask = [.width, .height]
    mover.wantsLayer = true
    // Placed by `show`; a gulp that grows the panel keeps it where it is on screen (`stage`).
    scaler.frame = mover.bounds
    scaler.wantsLayer = true
    mover.addSubview(scaler)
    root.addSubview(mover)
    contentView = root
  }

  /// The preview's view (the subclass's, once): it fills `scaler`, which a gulp shrinks.
  final func install(_ content: NSView) {
    content.frame = scaler.bounds
    content.autoresizingMask = [.width, .height]
    scaler.addSubview(content)
  }

  /// Distance from the panel's top edge down to the cursor (see `follow`).
  private(set) var cursorOffsetFromTop: CGFloat = 18

  /// A new preview (the subclass's `show`, before it puts the preview in): any gulp stopped, whole, `size`.
  final func prepareShow(size: NSSize, cursorOffsetFromTop: CGFloat) {
    generation += 1
    gulpTask?.cancel()
    gulpTask = nil
    // A new drag while a gulp runs: that page goes in now, as the step loop's did when canceled (a turn later).
    stopGulp(landing: .nextTurn)
    stepScale = 1
    alphaValue = 1
    self.cursorOffsetFromTop = cursorOffsetFromTop
    if frame.size != size { setContentSize(size) }
    scaler.frame = mover.bounds
    mover.layer?.removeAnimation(forKey: Self.liftOffKey)
  }

  private static let liftOffKey = "liftOff"

  /// The preview comes off `rect` (on screen): it starts there, its card's middle on `rect`'s, half see-through, and
  /// glides to the pointer in a moment (the side page's address turning into its row as it's pulled off the top bar,
  /// `DragController.beginAddressDrag`). The panel grows evenly round the pointer to hold the way (the preview stays
  /// centered in it), for the rest of this drag. Not with Reduce Motion or animations off: the preview is at the pointer.
  final func liftOff(from rect: CGRect) {
    guard !Motion.reduceMotion, Motion.animationsAllowed, isVisible, let layer = mover.layer else { return }
    let cursor = CGPoint(x: frame.midX, y: frame.maxY - cursorOffsetFromTop)
    let dx = rect.midX - cursor.x, dy = rect.midY - cursor.y
    guard abs(dx) > 0.5 || abs(dy) > 0.5 else { return }
    let margin = ceil(max(abs(dx), abs(dy))) + 2
    cursorOffsetFromTop += margin
    setContentSize(NSSize(width: frame.width + 2 * margin, height: frame.height + 2 * margin))
    scaler.frame = mover.bounds
    follow(cursor)
    let duration = Motion.duration(0.24)
    let ease = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.25, 1)
    let move = CABasicAnimation(keyPath: "transform")
    move.fromValue = CATransform3DMakeTranslation(dx, dy, 0)
    move.toValue = CATransform3DIdentity
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0.4
    fade.toValue = 1
    let group = CAAnimationGroup()
    group.animations = [move, fade]
    group.duration = duration  // motion: Motion.duration above
    group.timingFunction = ease
    layer.add(group, forKey: Self.liftOffKey)
  }

  /// Swallowed by a closed folder (the drop-in, `FolderDropIn`): the preview shrinks into the folder's icon (`target`,
  /// on screen, read again at each frame: it can move), faster as it goes; whole until the last stretch, where it fades
  /// (`FolderGulpPath`). Then hidden. `landed` runs `landsAt` of the way through, or at once when a new drag or gulp
  /// cuts it short.
  ///
  /// Core Animation runs it (the panel grown to hold the whole way, the preview's views animated), so no step of it
  /// waits for the main thread and the preview isn't redrawn each frame; the main thread only checks, once a frame,
  /// whether the icon moved. `DEW_GULP_SWIFTUI=1` (`SidebarDragFixes.gulpSwiftUI`) moves the panel and rescales the
  /// preview from the main thread at each step, as before.
  final func gulp(into target: @escaping @MainActor @Sendable () -> CGPoint?, duration: TimeInterval, landsAt: Double,
                  landed: @escaping @MainActor @Sendable () -> Void) {
    FolderGulpCounters.gulps += 1
    if SidebarDragFixes.gulpSwiftUI { return stepGulp(into: target, duration: duration, landsAt: landsAt, landed: landed) }
    generation += 1
    let current = generation
    let cursor = CGPoint(x: frame.midX, y: frame.maxY - cursorOffsetFromTop)
    gulpTask?.cancel()
    stopGulp(landing: .nextTurn)
    // On the next turn, as the step loop's first step: the drop's own work (the list rebuilt) is committed first, and the
    // gulp starts after it rather than jumping ahead.
    gulpTask = Task { @MainActor [weak self] in
      guard let panel = self, panel.generation == current, !Task.isCancelled else { return landed() }
      panel.gulpTask = nil
      panel.startGulp(current, cursor: cursor, target: target, duration: duration, landsAt: landsAt, landed: landed)
    }
  }

  private final func startGulp(_ current: Int, cursor: CGPoint, target: @escaping @MainActor @Sendable () -> CGPoint?,
                               duration: TimeInterval, landsAt: Double, landed: @escaping @MainActor @Sendable () -> Void) {
    let content = CGRect(origin: CGPoint(x: frame.minX + scaler.frame.minX, y: frame.minY + scaler.frame.minY), size: scaler.frame.size)
    let end = target() ?? cursor
    stage(FolderGulpPath.coverage(of: content, cursor: cursor, end: end).insetBy(dx: -Self.slack.width, dy: -Self.slack.height))
    guard let moverLayer = mover.layer, let scalerLayer = scaler.layer, let root = contentView else {
      orderOut(nil)
      clear()
      return landed()
    }
    let begin = CACurrentMediaTime()
    // The move: the cursor point straight to the icon.
    moverLayer.add(transformAnimation(CATransform3DMakeTranslation(end.x - cursor.x, end.y - cursor.y, 0), begin: begin,
                                      duration: duration, on: moverLayer), forKey: "gulp.move")
    // The shrink, about the cursor point (in the mover's space, which is the panel's).
    let pivot = CGPoint(x: cursor.x - frame.minX, y: cursor.y - frame.minY)
    // The layer's anchor, from the view's frame (just placed by `stage`).
    let anchor = CGPoint(x: scaler.frame.minX + scalerLayer.anchorPoint.x * scaler.frame.width,
                         y: scaler.frame.minY + scalerLayer.anchorPoint.y * scaler.frame.height)
    let shift = FolderGulpPath.pivotTranslation(scale: FolderGulpPath.endScale, pivot: pivot, position: anchor)
    var shrink = CATransform3DMakeScale(FolderGulpPath.endScale, FolderGulpPath.endScale, 1)
    shrink.m41 = shift.dx
    shrink.m42 = shift.dy
    scalerLayer.add(transformAnimation(shrink, begin: begin, duration: duration, on: scalerLayer), forKey: Self.scalerKey)
    // The fade, of the preview as a whole (as the window's alpha did).
    let fade = CAKeyframeAnimation(keyPath: "opacity")
    fade.values = [1, 1, 0]
    fade.keyTimes = [0, NSNumber(value: FolderGulpPath.fadeFrom), 1]
    fade.calculationMode = .linear
    fade.beginTime = moverLayer.convertTime(begin, from: nil)  // motion: the gulp's length, scaled where it's called
    fade.duration = duration  // motion: the gulp's length, scaled where it's called
    fade.fillMode = .both
    fade.isRemovedOnCompletion = false
    moverLayer.allowsGroupOpacity = true
    moverLayer.add(fade, forKey: "gulp.fade")

    let ticker = EdgeScrollTicker { [weak self] in self?.followIcon(current) }
    let link = root.displayLink(target: ticker, selector: #selector(EdgeScrollTicker.tick(_:)))
    link.add(to: .main, forMode: .common)
    func timer(_ after: TimeInterval, _ body: @escaping @MainActor @Sendable (DragPreviewPanelBase) -> Void) -> Timer {
      let timer = Timer(timeInterval: after, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated { if let self { body(self) } }
      }
      timer.tolerance = 0
      RunLoop.main.add(timer, forMode: .common)
      return timer
    }
    let timers = [timer(duration * landsAt) { $0.land(current) }, timer(duration) { $0.endGulp(current) }]
    running = RunningGulp(generation: current, cursor: cursor, content: content, firstEnd: end, end: end, previousEnd: end, target: target,
                          landed: landed, begin: begin, duration: duration, link: link, timers: timers)
    FolderGulpCounters.began = begin
    FolderDropIn.mark("gulp began")
    ShellPerfCounters.motion(duration)
  }

  /// A transform from none to `to` over the gulp, on its curve (exactly `FolderGulpPath.eased`), held at its end until
  /// the gulp takes it off.
  private final func transformAnimation(_ to: CATransform3D, additive: Bool = false, begin: CFTimeInterval, duration: TimeInterval,
                                        on layer: CALayer) -> CABasicAnimation {
    let (x1, y1, x2, y2) = FolderGulpPath.caTimingControlPoints
    let animation = CABasicAnimation(keyPath: "transform")
    animation.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
    animation.toValue = NSValue(caTransform3D: to)
    animation.isAdditive = additive
    animation.beginTime = layer.convertTime(begin, from: nil)  // motion: the gulp's length, scaled where it's called
    animation.duration = duration  // motion: the gulp's length, scaled where it's called
    animation.timingFunction = CAMediaTimingFunction(controlPoints: x1, y1, x2, y2)
    animation.fillMode = .both
    animation.isRemovedOnCompletion = false
    return animation
  }

  /// Once a frame: the icon moved (the row moves up as the drag's section labels go), so the move heads for its new
  /// place: an additive move by how far it went, on the same clock and curve, puts the cursor point where the step loop
  /// did (`FolderGulpPath.pivot` to the latest place).
  private final func followIcon(_ current: Int) {
    guard var gulp = running, gulp.generation == current else { return }
    FolderGulpCounters.ticks += 1
    guard let point = gulp.target(), point != gulp.end, let moverLayer = mover.layer else { return }
    gulp.previousEnd = gulp.end
    gulp.end = point
    running = gulp
    FolderGulpCounters.retargets += 1
    stage(FolderGulpPath.endRect(of: gulp.content, cursor: gulp.cursor, end: point).insetBy(dx: -2, dy: -2), slack: Self.slack)
    let moved = CATransform3DMakeTranslation(point.x - gulp.firstEnd.x, point.y - gulp.firstEnd.y, 0)
    moverLayer.add(transformAnimation(moved, additive: true, begin: gulp.begin, duration: gulp.duration, on: moverLayer),
                   forKey: "gulp.retarget")
  }

  /// Grows the panel to hold `rect` (on screen; with `slack` around it when it has to grow), the preview staying where
  /// it is on screen: the window's new frame and the preview's new place are set in the same turn.
  private final func stage(_ rect: CGRect, slack: CGSize = .zero) {
    guard !frame.contains(rect) else { return }
    let wanted = frame.union(rect.insetBy(dx: -slack.width, dy: -slack.height)).integral
    let place = CGPoint(x: frame.minX + scaler.frame.minX, y: frame.minY + scaler.frame.minY)
    FolderGulpCounters.resizes += 1
    setFrame(wanted, display: false)
    scaler.setFrameOrigin(NSPoint(x: place.x - wanted.minX, y: place.y - wanted.minY))
  }

  /// `landsAt` of the way through: the page is in.
  private final func land(_ current: Int) {
    guard var gulp = running, gulp.generation == current, !gulp.hasLanded else { return }
    gulp.hasLanded = true
    running = gulp
    FolderGulpCounters.landed = CACurrentMediaTime()
    gulp.landed()
  }

  /// The end: the preview is in the icon and gone.
  private final func endGulp(_ current: Int) {
    guard running?.generation == current else { return }
    land(current)
    orderOut(nil)
    clear()
    stopGulp(landing: .now)
    FolderGulpCounters.ended = CACurrentMediaTime()
    FolderDropIn.mark("gulp ended")
  }

  private enum Landing { case now, nextTurn }

  /// Takes the running gulp's animations, timers and display link off; a page not in yet goes in (`landing`).
  private final func stopGulp(landing: Landing) {
    guard let gulp = running else { return }
    running = nil
    gulp.link.invalidate()
    gulp.timers.forEach { $0.invalidate() }
    for key in Self.moverKeys { mover.layer?.removeAnimation(forKey: key) }
    scaler.layer?.removeAnimation(forKey: Self.scalerKey)
    guard !gulp.hasLanded else { return }
    FolderGulpCounters.cancels += 1
    FolderGulpCounters.landed = CACurrentMediaTime()
    let landed = gulp.landed
    switch landing {
    case .now: landed()
    case .nextTurn: Task { @MainActor in landed() }
    }
  }

  /// The stepped arm (`DEW_GULP_SWIFTUI=1`), as before: a main-thread loop moves the panel, rescales the preview and
  /// sets the window's alpha at each step (about every 8 ms), on its own clock: the drop's own work (the list rebuilt)
  /// can hold the main thread for a few frames, and the gulp waits instead of jumping ahead.
  private final func stepGulp(into target: @escaping @MainActor @Sendable () -> CGPoint?, duration: TimeInterval, landsAt: Double,
                              landed: @escaping @MainActor @Sendable () -> Void) {
    generation += 1
    let current = generation
    let origin = frame.origin
    let cursor = CGPoint(x: frame.midX, y: frame.maxY - cursorOffsetFromTop)
    gulpTask?.cancel()
    gulpTask = Task { @MainActor [weak self] in
      var end = target() ?? cursor
      // Its own clock, a frame at most per step.
      var elapsed = 0.0
      var last: Double?
      var hasLanded = false
      defer {
        if !hasLanded {
          FolderGulpCounters.cancels += 1
          FolderGulpCounters.landed = CACurrentMediaTime()
          landed()
        }
      }
      while !Task.isCancelled {
        guard let panel = self, panel.generation == current else { return }
        let now = CACurrentMediaTime()
        if last == nil {
          FolderGulpCounters.began = now
          FolderDropIn.mark("gulp began")
        }
        elapsed += min(now - (last ?? now), 1.0 / 60)
        last = now
        FolderGulpCounters.steps += 1
        let t = min(1, elapsed / duration)
        if let point = target() {
          if point != end { FolderGulpCounters.retargets += 1 }
          end = point
        }
        let pivot = FolderGulpPath.pivot(from: cursor, to: end, at: t)
        panel.setFrameOrigin(NSPoint(x: origin.x + pivot.x - cursor.x, y: origin.y + pivot.y - cursor.y))
        panel.stepScale = FolderGulpPath.scale(at: t)
        panel.alphaValue = FolderGulpPath.opacity(at: t)
        if t >= landsAt && !hasLanded {
          hasLanded = true
          FolderGulpCounters.landed = CACurrentMediaTime()
          landed()
        }
        if t >= 1 {
          panel.orderOut(nil)
          panel.clear()
          panel.alphaValue = 1
          panel.stepScale = 1
          FolderGulpCounters.ended = CACurrentMediaTime()
          FolderDropIn.mark("gulp ended")
          return
        }
        try? await Task.sleep(for: .milliseconds(8))
      }
    }
  }

  /// E2E: where the running gulp shows the preview now (its cursor point on screen, carried through the shrink's and
  /// the move's presentation layers, its scale and opacity), how far through it is, where its cursor point started and
  /// the icon's latest place and the one before; nil when none runs. In the stepped arm, from the panel and its
  /// preview (no time, start or icon there: `t` is nan).
  struct E2EGulpSample {
    var pivot: CGPoint
    var scale: CGFloat
    var opacity: Double
    var t: Double
    var cursor: CGPoint
    var end: CGPoint
    var previousEnd: CGPoint
  }

  final func e2eGulpSample() -> E2EGulpSample? {
#if DEW_E2E
    if let gulp = running {
      guard let rootLayer = contentView?.layer?.presentation(), let move = mover.layer?.presentation(),
            let shrink = scaler.layer?.presentation() else { return nil }
      // The panel just grew and Core Animation hasn't shown it yet: the window's frame and what's shown don't match.
      guard shrink.position == scaler.layer?.position, rootLayer.bounds == contentView?.layer?.bounds else { return nil }
      // The cursor point in the preview's own space (unflipped, as at the drop), then out through both layers.
      let local = CGPoint(x: gulp.cursor.x - gulp.content.minX, y: gulp.cursor.y - gulp.content.minY)
      let inRoot = rootLayer.convert(move.convert(local, from: shrink), from: move)
      let t = min(1, max(0, (CACurrentMediaTime() - gulp.begin) / gulp.duration))
      return E2EGulpSample(pivot: CGPoint(x: frame.minX + inRoot.x, y: frame.minY + inRoot.y), scale: shrink.transform.m11,
                           opacity: Double(move.opacity), t: t, cursor: gulp.cursor, end: gulp.end, previousEnd: gulp.previousEnd)
    }
    guard gulpTask != nil, isVisible, SidebarDragFixes.gulpSwiftUI else { return nil }
    return E2EGulpSample(pivot: CGPoint(x: frame.midX, y: frame.maxY - cursorOffsetFromTop), scale: stepScale,
                         opacity: Double(alphaValue), t: .nan, cursor: .zero, end: .zero, previousEnd: .zero)
#else
    nil  // A build without the harness (`TestLaunch`): no test reads it.
#endif
  }

  /// E2E: the preview has no gulp left on it (none of its animations, its views filling the panel).
  var e2eGulpCleared: Bool {
    running == nil && mover.layer?.animationKeys()?.isEmpty != false && scaler.layer?.animationKeys()?.isEmpty != false
      && scaler.frame == mover.bounds && mover.frame == contentView?.bounds
  }

  /// Drops the preview (and the drag session it references) once hidden: the subclass's.
  func clear() {}

  /// Draws `stepScale` (the stepped arm's steps): the subclass's, which scales `gulpScaler`'s layer
  /// (DragPreview.swift).
  func stepScaleChanged() {}

  /// For a subclass that draws `stepScale` on the preview's layer (the app's): `scaler`'s layer, the point a step
  /// scales it about (the cursor point) and the layer's anchor (from the view's frame), both in the mover's space (the
  /// panel's, unflipped), as the Core Animation arm's shrink takes them (`FolderGulpPath.pivotTranslation`).
  var gulpScaler: (layer: CALayer, pivot: CGPoint, anchor: CGPoint)? {
    guard let layer = scaler.layer else { return nil }
    let pivot = CGPoint(x: frame.width / 2, y: frame.height - cursorOffsetFromTop)
    let anchor = CGPoint(x: scaler.frame.minX + layer.anchorPoint.x * scaler.frame.width,
                         y: scaler.frame.minY + layer.anchorPoint.y * scaler.frame.height)
    return (layer, pivot, anchor)
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  /// Preview centered horizontally on the cursor, hanging down from it: the panel's top edge is `cursorOffsetFromTop`
  /// above the cursor (a tab row's vertical midpoint on the cursor).
  final func follow(_ screenPoint: CGPoint) {
    setFrameOrigin(NSPoint(x: screenPoint.x - frame.width / 2, y: screenPoint.y - frame.height + cursorOffsetFromTop))
  }
}

/// What the drop-in's gulps did (perf harness and E2E; never a score): gulps started, the stepped arm's steps, the Core
/// Animation arm's frame checks of the icon, moves of the icon followed, panel growths and gulps cut short; and when
/// the last one began, landed and ended (`CACurrentMediaTime`).
@MainActor enum FolderGulpCounters {
  static var gulps = 0
  static var steps = 0
  static var ticks = 0
  static var retargets = 0
  static var resizes = 0
  static var cancels = 0
  static var began: CFTimeInterval = 0
  static var landed: CFTimeInterval = 0
  static var ended: CFTimeInterval = 0

  static func reset() {
    (gulps, steps, ticks, retargets, resizes, cancels) = (0, 0, 0, 0, 0, 0)
    (began, landed, ended) = (0, 0, 0)
  }
}

extension DragController {
  /// The strip committed this drag's drop into a closed folder's pill or under a closed divider's heading in its drawer
  /// (`StripDrag.commitExternal`: a page's title or a favorite released over the strip): the preview goes into that
  /// icon and the icon lands it, as for a drop on the column's closed row (`beginDropIn`). Before `finish()`, which
  /// plays it (the preview only went away there, with no landing).
  ///
  /// The landing is one of the strip's, with its own number (`StripLandings`): `landDropIn` hands it there, since by the
  /// folder alone a pill dropped right after into the same folder had its count let go by this landing, and one dropped
  /// into another folder took this one's bounce (2026-12-07). The column's own landings are as they were.
  func landPreview(into took: StripLanding) {
    guard FolderDropIn.plays(app), let window, FolderIconAnchors.screenCenter(of: took.id, in: window) != nil else { return }
    gulpTarget = took.id
    StripLandings.beginShared(took, in: app.sidebar)
  }
}

extension DragController {
  /// A landing of the strip's begins in this window (`StripRow.landCarried`): this controller's preview still on its
  /// way into a folder's icon is in now, and gone, as the strip's own landing before is (`StripLandingFlight.finish`).
  /// Its count is the strip's to land already (`StripLandings.begin`); only the preview flew on (2026-12-07).
  func endLandingFlight() {
    flying?.finishGulp()
    flying = nil
  }
}

extension DragPreviewPanelBase {
  /// In at once: the page lands (once) and the preview is gone, wherever it was on its way.
  final func finishGulp() {
    if let gulp = running {
      endGulp(gulp.generation)
    } else if gulpTask != nil {
      // Not begun yet (it starts on the next turn): it won't, and its landing is told then.
      gulpTask?.cancel()
      orderOut(nil)
      clear()
    }
  }
}
