import AppKit
import DewCore
import os

/// Every open / close decision, for hand tests (`log stream --level debug --predicate 'category == "workspaceRow"'`).
let workspaceRowLog = Logger(subsystem: "com.dewbrowser.macos", category: "workspaceRow")

/// The workspace row (Settings › Advanced › Experimental › "Classic sidebar" off): the sidebar's workspace column gives
/// way to a row of workspaces that drops under the workspace's title, over the first pages, like a drop of water
/// falling from the
/// title's icon and spreading into the row (`WorkspaceRowView`, Core Animation). One per window.
///
/// When it opens (`WorkspaceRowState` keeps the reasons; any one keeps it open):
/// - **The workspaces button clicked** (its chevron, icon or name): pinned open until a click elsewhere, Esc, a
///   workspace picked, or the button again. Hovering the title only shows a downward chevron to the left of the icon
///   without auto-opening the row. Pinned, ← → move a ring over the tiles and Return goes there (the page keeps its
///   keys otherwise).
/// - **⌘ held alone** (`CommandHoldMonitor`'s 0.8 s): a hidden sidebar slides in first (`EdgeRevealController` lease), the
///   row drops once it has landed, and the numbers show once the row is open (never in mid-air). ⌘1… switch with it out;
///   any other ⌘ key or a ⌘-click ends the hold.
/// - **A page dragged** onto the title for 250 ms (to drop it on another workspace), and a workspace tile dragged in it.
/// - **Two fingers sideways on the sidebar** switch to the next / previous workspace (`WorkspaceSwipeRecognizer`), the
///   pages sliding in from that side, and show the row for 600 ms; so does a switch with the sidebar hidden.
/// Editing the workspace (its settings popover), renaming a page, a modal, or another window becoming active closes it
/// and keeps it closed; what was holding it then doesn't bring it back.
///
/// A sidebar slid in for the row (⌘ held, a switch shown) stays out while the row is out, its closing included, and goes
/// once the row has gone (never a row left on a sidebar that hid, nor a sidebar left out by a closed row).
@MainActor
@Observable
final class WorkspaceRowController {
  @ObservationIgnored unowned let app: AppState
  @ObservationIgnored private(set) var state = WorkspaceRowState()

  // MARK: What the views read

  /// The title's icon is raised (hovered, or the row is out).
  private(set) var bubbleRaised = false
  /// The row's live phase (`hidden`, `opening`, `open`, `closing`), mirrored for observers such as Tips.
  private(set) var phase: WorkspaceRowState.Phase = .hidden
  /// The row is on screen (opening, open or closing): it takes the clicks over its frame meanwhile (a shield while it
  /// moves).
  private(set) var isVisible = false
  /// Fully open: its tiles take clicks and drops.
  private(set) var isInteractive = false
  /// Open and nothing else going on (no drag, no menu): tooltips and ⌘ numbers may show.
  private(set) var isSettledIdle = false
  /// Pinned by the icon.
  private(set) var isPinned = false
  /// The tile ← → have moved the ring to (pinned only).
  private(set) var keyboardFocus: UUID?
  /// The row's frame, in the sidebar's coordinates (`WorkspaceRowSpace`): under the title's pill.
  private(set) var rowFrame: CGRect = .zero
  /// The scrolling part's tiles wholly in view, by their place in its order (`WorkspaceRowView`): only they show ⌘
  /// numbers.
  var fullyVisibleSlots: Range<Int> = 0..<0
  /// The tile under the pointer, worked out from where the pointer really is and where the tiles are on screen now: it
  /// lights the tile and shows its tooltip. Deliberately not each tile's own hover tracking: a tile that scrolled away
  /// under a still pointer, or was hidden as the row closed, would never hear the pointer leave, so its tooltip would
  /// stay up, or come back with the row.
  private(set) var hoveredTile: UUID?
  /// A tile can light while scrolling, but its tooltip waits for the tiles to settle.
  private(set) var tooltipTile: UUID?
  /// A tooltip closes on a scroll or a new plan and starts its wait again at the tile's new place.
  @ObservationIgnored private var tilesMovedAt: CFTimeInterval = 0
  private static let hoverSettle: CFTimeInterval = 0.1

  /// The setting is on.
  var isOn: Bool { app.preferences.enableWorkspaceRow }
  /// The floating strip can show its workspace chip even with the column setting on.
  var handlesWorkspaceTiles: Bool { stripDrop?.isAvailable ?? isOn }
  /// The row is out over the title's Tidy and Clear: they take no hover or tooltip from a pointer on its tiles
  /// (otherwise hovering a tile would light Clear under it). Their hover asks this, as it doesn't know the row lies
  /// over them; the page list's own hover asks the window what's on top (`isFrontmost`).
  var coversActionsRow: Bool { isOn && isVisible }

  /// The column's place while two fingers move it between workspaces (`WorkspaceSwipe`).
  @ObservationIgnored let swipe = WorkspaceSwipeState()
  @ObservationIgnored private var swipeSession: UUID?
  /// The fluid swipe's place and spring (`WorkspaceSwipeTracker`) while one is on screen and not yet landed.
  @ObservationIgnored private var tracker: WorkspaceSwipeTracker?
  /// Steps the settling spring once per display frame.
  @ObservationIgnored private var swipeLink: CADisplayLink?
  /// The spring's last frame time (the display link's target): a catch stops it where that frame drew it.
  @ObservationIgnored private var lastSpringFrame: CFTimeInterval?
  @ObservationIgnored private var swipeIDs: (previous: UUID?, next: UUID?)
  /// The window's workspace switches when the swipe began (`BrowserLibrary.workspaceSwitchCount`): a ⌘↑ / ⌘↓, a click
  /// or anything else that switches before the swipe lands wins, even a round trip back to where it began.
  @ObservationIgnored private var swipeOrigin: Int?
  @ObservationIgnored weak var glyphAnchor: NSView?
  @ObservationIgnored weak var sidebarAnchor: NSView?
  @ObservationIgnored private var deferredTitle: (CGRect, CGRect, CGRect, CGRect)?
  /// Where the sidebar's column ends (its coordinates): above the bottom row or the player card (`Sidebar`'s layout).
  /// The row reaches no further down.
  @ObservationIgnored var columnEnd: CGFloat = .greatestFiniteMagnitude {
    didSet { if columnEnd != oldValue { refreshRowFrame() } }
  }

  /// E2E posts its own events (the hardware's modifier state knows nothing of them).
  static let postedInput = TestLaunch.isE2E()
  static let gap: CGFloat = 4

  // MARK: Geometry (sidebar coordinates, from the title)

  @ObservationIgnored private var columnTitleFrame: CGRect = .zero
  @ObservationIgnored private var columnIdentityFrame: CGRect = .zero
  @ObservationIgnored private var columnNameFrame: CGRect = .zero
  @ObservationIgnored private var columnIconFrame: CGRect = .zero
  private var titleFrame: CGRect { stripDrop?.chipFrame ?? columnTitleFrame }
  private var identityFrame: CGRect { stripDrop?.chipFrame ?? columnIdentityFrame }
  private var nameFrame: CGRect { stripDrop?.chipFrame ?? columnNameFrame }
  var iconFrame: CGRect { stripDrop?.iconFrame ?? columnIconFrame }

  /// Read the actual native anchor after the final workspace has laid out. Geometry callbacks are not guaranteed
  /// to repeat when the same title stays in the same place (cancel), or when only its glyph width changes.
  func currentGlyphFrame() -> CGRect {
    if stripDrop == nil, let anchor = glyphAnchor, let view, anchor.window === view.window {
      let local = anchor.convert(anchor.bounds, to: view)
      return local.offsetBy(dx: rowFrame.minX, dy: rowFrame.minY)
    }
    return iconFrame
  }

  /// The row's view (it converts window points into the sidebar's coordinates and runs the animations).
  @ObservationIgnored private weak var columnView: WorkspaceRowView?
  @ObservationIgnored private weak var stripDrop: StripWorkspaceDrop?
  var fitsNarrowWidth: Bool { stripDrop != nil }
  var view: WorkspaceRowView? {
    get { stripDrop?.row ?? columnView }
    set {
      columnView = newValue
      if newValue != nil { startPendingOpen() }
    }
  }

  func attachStripDrop(_ drop: StripWorkspaceDrop) {
    resetAll()
    stripDrop = drop
    stripLaidOut()
  }

  func detachStripDrop(_ drop: StripWorkspaceDrop) {
    guard stripDrop === drop else { return }
    resetAll()
    stripDrop = nil
    refreshRowFrame()
  }

  func stripLaidOut() {
    guard let stripDrop else { return }
    if !stripDrop.isAvailable, state.isVisible { resetAll() }
    refreshRowFrame()
    startPendingOpen()
  }

  // MARK: Timers

  @ObservationIgnored private var dragDwell: Task<Void, Never>?
  @ObservationIgnored private var dragExit: Task<Void, Never>?
  @ObservationIgnored private var feedbackExpiry: Task<Void, Never>?
  @ObservationIgnored private var feedbackGeneration = 0
  /// A page drag's last place (sidebar coordinates), for its timers.
  @ObservationIgnored private var lastDragPoint: CGPoint?
  /// UI scenarios: forces the icon's embossed circle up without opening the row (`debugRaiseBubble`).
  @ObservationIgnored private var debugBubble = false
  /// An open waiting for the sidebar to land, the row's view, or its first layout.
  @ObservationIgnored private var pendingOpen: UInt64?
  var pendingOpenWaiting: Bool { pendingOpen != nil }

  // MARK: Sidebar leases

  /// The leases this row holds on `EdgeRevealController`.
  @ObservationIgnored private var heldLeases: Set<EdgeRevealController.Lease> = []
  /// This open slid a hidden sidebar in: it stays out until the row has gone.
  @ObservationIgnored private var revealOwned = false

  // MARK: Events

  @ObservationIgnored private var monitor: Any?
  @ObservationIgnored private(set) var pointerPressed = false
  @ObservationIgnored private var menuObservers: [Any] = []
  @ObservationIgnored private var recognizer = WorkspaceSwipeRecognizer()
  /// Who a scroll gesture is for, from where it began to the end of its momentum.
  private enum ScrollRoute { case idle, row, sidebar, other }
  @ObservationIgnored private var scrollRoute = ScrollRoute.idle
  /// The menus tracking now (a tile's context menu; they nest).
  @ObservationIgnored private var openMenus = 0
  @ObservationIgnored private var observing = false
  @ObservationIgnored private var lastCurrentID: UUID?
  @ObservationIgnored private var lastRegularWorkspaceCount = -1

  init(app: AppState) { self.app = app }

  func install() {
    // Pointer action: workspace-swipe
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseExited, .leftMouseDown, .rightMouseDown, .leftMouseUp, .rightMouseUp, .scrollWheel,
                                                          .otherMouseDown, .otherMouseUp,
                                                          .keyDown]) { [weak self] event in
      nonisolated(unsafe) let e = event
      let consumed = MainActor.assumeIsolated { self?.handle(e) ?? false }
      return consumed ? nil : event
    }
    let center = NotificationCenter.default
    menuObservers = [
      // Dew in the background, or another of its windows in front: a swipe left on screen (its tracker may never call
      // back) is over, and the panes show their pages.
      center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.lostFocus() }
      },
      center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
        let resigned = (note.object as AnyObject?).map(ObjectIdentifier.init)
        MainActor.assumeIsolated {
          guard let self, let resigned, let window = self.view?.window, ObjectIdentifier(window) == resigned else { return }
          self.lostFocus()
        }
      },
      center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.menuBegan() }
      },
      center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.menuEnded() }
      },
    ]
    // Any window covered or uncovered, minimized, closing or made key (the windows' order changed): the window under the
    // pointer is asked for again on the next sample (`uncovered`).
    for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.willCloseNotification,
                 NSWindow.didBecomeKeyNotification] {
      menuObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.forgetCover() }
      })
    }
    observing = true
    observeLiveState()
    if ProcessInfo.processInfo.arguments.contains("--wsrow-stalls") { startStallLog() }
  }

  /// Hand tests (`--wsrow-stalls`) and the E2E specs that read `maxStall` or `stalls` (they start it): every main-thread
  /// stall over 50 ms is logged (notice level, kept by the system log), so a hitch someone feels can be found afterwards
  /// (`log show --predicate 'category == "workspaceRow"'`). Its 20 ms timer wakes the main thread 50 times a second, so it
  /// runs only when asked for: never on its own under E2E, where idle and power measurements would count it.
  @ObservationIgnored private var stallTimer: Timer?
  @ObservationIgnored private var stallLast: CFTimeInterval = 0

  /// Starts the stall log; false when it was already running.
  @discardableResult func startStallLog() -> Bool {
    guard stallTimer == nil else { return false }
    stallLast = CACurrentMediaTime()
    let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        let now = CACurrentMediaTime()
        let gap = now - self.stallLast
        self.stallLast = now
        if gap > 0.05, self.isOn {
          workspaceRowLog.notice("main thread stall ms=\(Int(gap * 1000), privacy: .public) phase=\(String(describing: self.state.phase), privacy: .public) swipe=\(self.swipe.isActive, privacy: .public)")
          self.maxStall = max(self.maxStall, gap)
          self.stalls.append(gap)
        }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    stallTimer = timer
    return true
  }

  func stopStallLog() {
    stallTimer?.invalidate()
    stallTimer = nil
  }

  /// The longest stall logged (E2E reads it).
  @ObservationIgnored var maxStall: CFTimeInterval = 0
  /// Every stall logged, in order (the perf E2E counts them per case).
  @ObservationIgnored var stalls: [CFTimeInterval] = []

  func uninstall() {
    chainSettle?.cancel()
    chainSettle = nil
    app.releasePresentation(fade: false)
    stallTimer?.invalidate()
    stallTimer = nil
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    for o in menuObservers { NotificationCenter.default.removeObserver(o) }
    menuObservers = []
    observing = false
    resetAll()
  }

  /// Everything goes at once: the window stopped being the active one, the setting went off, the window closed. The
  /// editor, modal and rename states are read again from the app, so the row starts from what's really on screen.
  func resetAll() {
    for t in [dragDwell, dragExit, feedbackExpiry] { t?.cancel() }
    dragDwell = nil; dragExit = nil; feedbackExpiry = nil
    debugBubble = false
    pointerPressed = false
    openMenus = 0
    recognizer.reset()
    stopSwipeLink()
    tracker = nil
    swipeSession = nil
    handoffToken = nil
    deferredTitle = nil
    if swipe.isActive { swipe.end() }
    scrollRoute = .idle
    pointerPoll?.invalidate()
    pointerPoll = nil
    pendingOpen = nil
    keyboardFocus = nil
    if hoveredTile != nil { hoveredTile = nil }
    if tooltipTile != nil { tooltipTile = nil }
    uncovered = nil
    let wasVisible = state.isVisible
    lastRegularWorkspaceCount = -1
    clearDropFrames()
    state.reset()
    sampleSuppressions()
    if wasVisible { view?.snapHidden() }
    revealOwned = false
    reconcileLeases()
    publish()
  }

  // MARK: Live state (suppressions)

  /// Editing, renaming, modals, the sidebar on screen and the current workspace, watched from here (not from a title view
  /// that comes and goes): a change closes or unblocks the row at once, whatever made it (a key, a menu, a command).
  private func observeLiveState() {
    guard observing else { return }
    withObservationTracking {
      _ = app.isSidebarUnderModal
      _ = app.currentWorkspace?.liveState.editingAttribute
      _ = app.sidebar.renamingTabID
      _ = app.sidebar.renamingFolderItemID
      _ = app.layout.sidebarVisible
      _ = app.currentWorkspace?.id
      _ = app.preferences.enableWorkspaceRow
      _ = WorkspaceRowSlots.regular(app).count
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.liveStateChanged()
        self.observeLiveState()
      }
    }
  }

  private func liveStateChanged() {
    guard handlesWorkspaceTiles else { return }
    let before = state.suppressions
    sampleSuppressions()
    if state.suppressions != before {
      if !state.suppressions.subtracting([.unavailable]).isSubset(of: before) {
        // Suppressed now: a pending page-drag dwell or ⌘ hold doesn't fire afterwards; a swipe ends.
        app.commandHold.blockCommandUntilRelease()
        cancelSwipe()
        app.releasePresentation(fade: false)
        dragDwell?.cancel(); dragDwell = nil
      }
      apply()
    }
    if app.currentWorkspace?.id != lastCurrentID {
      lastCurrentID = app.currentWorkspace?.id
      keyboardFocus = nil
      // A switch with the row out (⌘2, a swipe): the new workspace's tile comes into view.
      if state.isVisible { view?.revealCurrent() }
    }
    let regularCount = WorkspaceRowSlots.regular(app).count
    if regularCount != lastRegularWorkspaceCount {
      lastRegularWorkspaceCount = regularCount
      if !titleFrame.isEmpty { refreshRowFrame() }
    }
  }

  private func sampleSuppressions() {
    func set(_ s: WorkspaceRowState.Suppression, _ on: Bool) { if on { state.suppress(s) } else { state.unsuppress(s) } }
    set(.editor, app.currentWorkspace?.liveState.editingAttribute != nil)
    set(.rename, app.sidebar.renamingTabID != nil || app.sidebar.renamingFolderItemID != nil)
    set(.modal, app.isSidebarUnderModal)
    // Hidden with nothing holding it out (a drag keeps a hidden floating sidebar laid out).
    set(.unavailable, (!app.layout.sidebarVisible && heldLeases.isEmpty) || stripDrop?.isAvailable == false)
  }

  // MARK: Geometry from the title

  /// The title's pill, its name + icon (the hover's area), its name and its icon, in the sidebar's coordinates.
  func titleLaidOut(title: CGRect, identity: CGRect, name: CGRect, icon: CGRect) {
    let origin = swipe.view.flatMap { column in sidebarAnchor.map { column.convert(CGPoint.zero, to: $0) } } ?? .zero
    acceptTitle(title: title.offsetBy(dx: origin.x, dy: origin.y),
                identity: identity.offsetBy(dx: origin.x, dy: origin.y),
                name: name.offsetBy(dx: origin.x, dy: origin.y), icon: icon.offsetBy(dx: origin.x, dy: origin.y))
  }

  private func acceptTitle(title: CGRect, identity: CGRect, name: CGRect, icon: CGRect) {
    // The column moving under the fingers: the title's places come back once it's still.
    guard !swipe.isActive else {
      deferredTitle = (title, identity, name, icon)
      return
    }
    let changed = title != columnTitleFrame
    columnTitleFrame = title
    columnIdentityFrame = identity
    columnNameFrame = name
    columnIconFrame = icon
    guard stripDrop == nil else { return }
    if changed { refreshRowFrame() }
    // The icon may come after the title: an open waiting for it goes now.
    startPendingOpen()
  }

  /// Under the title's pill, as tall as its tiles' rows (`WorkspaceGridPlan`). In a short window it ends at the column's
  /// end (a cell's height at least), and its rows scroll inside (`WorkspaceRowView` scrolls the plan's content in the
  /// height it gets): the list's six lines are taller than the grid's three rows (at the smallest window the
  /// last lines hung past the window's bottom, out of reach; a row and a peek as the least reached into the player card).
  private func refreshRowFrame() {
    let frame: CGRect
    if let stripDrop {
      frame = stripDrop.dropFrame
      if stripDrop.row.frame != frame { stripDrop.row.frame = frame }
    } else {
      let title = titleFrame
      let plan = WorkspaceRowSlots.plan(app, width: title.width)
      let top = title.maxY + Self.gap
      let height = min(plan.height, max(plan.cellHeight, columnEnd - top))
      frame = CGRect(x: title.minX, y: top, width: title.width, height: height)
    }
    if frame != rowFrame {
      rowFrame = frame
      // Moved under a row that's out (a switch changed the favorites' height), or taller or shorter: at once.
      if state.isVisible { view?.layoutMovedWhileOpen() }
    }
  }

  /// The tiles' places changed (a workspace added or gone, a dragged tile's projected place): the row's height and the
  /// view's slots follow.
  func planChanged() {
    tilesMoved()
    refreshRowFrame()
    view?.planChanged()
  }

  /// The tiles are somewhere else on screen (`WorkspaceRowView`: a scroll, a new layout): whichever was hovered isn't
  /// until they're still again.
  func tilesMoved(followScroll: Bool = false) {
    tilesMovedAt = CACurrentMediaTime()
    if tooltipTile != nil { tooltipTile = nil }
    if followScroll, stripDrop != nil {
      updateHoveredTile(at: livePointer())
    } else if hoveredTile != nil {
      hoveredTile = nil
    }
  }

  /// `hoveredTile` for a pointer at `p` (the sidebar's coordinates; nil: none). Only in Dew while it's the active app
  /// (no tooltips over another app's work), with this window the one under the pointer (not one lying over the row),
  /// key or not.
  private func updateHoveredTile(at p: CGPoint?) {
    Self.tileSamples += 1
    var tile: UUID?
    let settled = CACurrentMediaTime() - tilesMovedAt >= Self.hoverSettle
    if let p, isSettledIdle, !app.sidebar.isDragging, !swipe.isActive, swipeSession == nil, settled || stripDrop != nil,
       NSApp.isActive, let view, let window = view.window,
       let under = view.tile(at: CGPoint(x: p.x - rowFrame.minX, y: p.y - rowFrame.minY)),
       isUnderPointer(window, over: under) {
      tile = under
    }
    if hoveredTile != tile { hoveredTile = tile }
    let tip = settled ? tile : nil
    if tooltipTile != tip { tooltipTile = tip }
  }

  // MARK: The window under the pointer, once per 0.1 s

  /// The tile the window server last found this window uncovered over (the one under the pointer), and when it asked.
  /// Samples over the same tile within 0.1 s reuse that answer instead of asking again on every move and every tick of
  /// the row's poll (the window server can take milliseconds to answer, and the pointer moves at 120 Hz), as the page
  /// list's rows do (`TabListController.uncoveredTab`). A window coming over the row ends the tile's hover by the next
  /// ask, about 0.1 s later plus one tick of the row's poll (a hovered tile means the row is out, so the poll runs and
  /// asks again once the answer is 0.1 s old); a window covered, minimized, closed or made key forgets the answer at once
  /// (`forgetCover`).
  @ObservationIgnored private var uncovered: (tile: UUID, at: CFTimeInterval)?
  private static let coverReuse: CFTimeInterval = 0.1
  /// `DEW_ROW_POINTER_QUERY_EACH=1`: every sample asks the window server again, as before (a kill switch).
  static let queriesEachSample = ProcessInfo.processInfo.environment["DEW_ROW_POINTER_QUERY_EACH"] == "1"
  /// Samples of the tile under the pointer (moves and the row's poll), and the window server's answers they asked for
  /// (perf harness; a provisional diagnostic, never a score).
  static var tileSamples = 0
  static var windowQueries = 0

  /// This window is the one under the pointer over `tile`: the window server's answer, or the last one for this tile if
  /// it's under 0.1 s old.
  private func isUnderPointer(_ window: NSWindow, over tile: UUID) -> Bool {
    let now = CACurrentMediaTime()
    if !Self.queriesEachSample, let last = uncovered, last.tile == tile, now - last.at < Self.coverReuse { return true }
    Self.windowQueries += 1
    let front = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber
    uncovered = front ? (tile, now) : nil
    return front
  }

  /// The windows' order or cover changed: the next sample asks the window server again.
  private func forgetCover() {
    uncovered = nil
  }

  /// The title, and the gap under it and the row while it's out: where the pointer keeps the hover.
  private var union: CGRect {
    (state.isVisible ? titleFrame.union(rowFrame) : titleFrame).insetBy(dx: 0, dy: -1)
  }

  /// A window event's point in the sidebar's coordinates (nil without the row's view, or for another window's event).
  private func sidebarPoint(_ event: NSEvent) -> CGPoint? {
    guard let view, let window = view.window, event.window === window else { return nil }
    return sidebarPoint(windowPoint: event.locationInWindow, view: view)
  }

  private func sidebarPoint(windowPoint: NSPoint, view: WorkspaceRowView) -> CGPoint {
    let local = view.convert(windowPoint, from: nil)
    return CGPoint(x: local.x + rowFrame.minX, y: local.y + rowFrame.minY)
  }

  /// A window point (top-left, like `SidebarDropFrames`) in the sidebar's coordinates.
  func sidebarPoint(windowTopLeft p: CGPoint) -> CGPoint? {
    guard let view, let window = view.window, let content = window.contentView else { return nil }
    return sidebarPoint(windowPoint: NSPoint(x: p.x, y: content.bounds.height - p.y), view: view)
  }

  /// Where the pointer really is now (a menu or the sidebar moving ate the moves), in the sidebar's coordinates.
  private func livePointer() -> CGPoint? {
    guard let view, let window = view.window else { return nil }
    return sidebarPoint(windowPoint: window.mouseLocationOutsideOfEventStream, view: view)
  }

  /// The row's frame in window coordinates (top-left), while it's on screen.
  var rowFrameInWindow: CGRect? {
    guard state.isVisible, let view, let window = view.window, let content = window.contentView else { return nil }
    let r = view.convert(view.bounds, to: nil)
    return CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
  }

  /// A page dragged at `point` (window, top-left) is over the row on screen: the list under it isn't its target (the
  /// row's tiles are, once it's open; while it moves it's a shield).
  func occludes(_ point: CGPoint) -> Bool {
    rowFrameInWindow?.contains(point) == true
  }

  /// The strip's page drag hands off on the chip, the open row, or the narrow gap between their facing horizontal edges,
  /// without covering visible pills beside a narrower chip (2026-12-06).
  func isStripWorkspaceDropTarget(atWindowTopLeft point: CGPoint) -> Bool {
    guard let stripDrop, stripDrop.isAvailable, !app.isSidebarUnderModal,
          let local = sidebarPoint(windowTopLeft: point) else { return false }
    let chip = stripDrop.chipFrame
    if chip.contains(local) { return true }
    guard state.isVisible else { return false }
    if rowFrame.contains(local) { return true }
    let gapMinY = min(chip.maxY, rowFrame.maxY)
    let gapMaxY = max(chip.minY, rowFrame.minY)
    guard gapMaxY > gapMinY else { return false }
    let minX = min(chip.minX, rowFrame.minX)
    let maxX = max(chip.maxX, rowFrame.maxX)
    return CGRect(x: minX, y: gapMinY, width: maxX - minX, height: gapMaxY - gapMinY).contains(local)
  }

  // MARK: Pointer

  /// The keys the row acts on while no presentation is held (`keyPressed`): Esc, ← →, Return, keypad Enter, Space.
  private static let rowKeyCodes: Set<UInt16> = [53, 123, 124, 36, 76, 49]

  private func handle(_ event: NSEvent) -> Bool {
    // Any other key, with no presentation held, is never the row's: it returns before the window checks.
    // `DEW_KEY_PATH_FULL=1`: every check, as before.
    if !KeyPathSwitch.full, event.type == .keyDown, app.presentationHold == nil, !Self.rowKeyCodes.contains(event.keyCode) { return false }
    guard handlesWorkspaceTiles, let window = view?.window, window.isKeyWindow else { return false }
    switch event.type {
    case .mouseMoved:
      if !app.sidebar.isDragging, let p = sidebarPoint(event) { pointerMoved(to: p) }
      return false
    case .mouseExited:
      // Off to another app's window or the menu bar: no more moves come.
      if let p = livePointer() { pointerMoved(to: p) }
      return false
    case .otherMouseDown where stripDrop == nil, .otherMouseUp where stripDrop == nil:
      return false
    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
      pointerPressed = true
      // A page sliding in after a swipe lands before the click is handled; a swipe still "in progress" is over.
      view?.finishListSlide()
      if swipeSession != nil || swipe.isActive {
        recognizer.reset()
        supersedeSwipe()
      }
      // A click needs the real page under it now (a swipe chain held the panes); one on the cover itself only shows it.
      if app.presentationHold != nil {
        // From the frame view, as the click goes: the command and toast layers sit beside the content view there.
        let onCover = view?.window?.contentView.flatMap { content in
          (content.superview ?? content).hitTest(event.locationInWindow) is PresentationCoverView
        } ?? false
        app.releasePresentation(fade: false)
        if onCover { return true }
      }
      if let p = sidebarPoint(event) { pressed(at: p) } else if state.isVisible, !(event.window is HintPanel) { dismiss() }
      return false
    case .leftMouseUp, .rightMouseUp, .otherMouseUp:
      pointerPressed = false
      return false
    case .scrollWheel:
      return scrolled(event)
    case .keyDown:
      // A key needs the real page (and its focus) now. Typed at the page while the chain held it, it shows the page
      // and goes no further: the old page under the cover still has the keyboard.
      if app.presentationHold != nil {
        app.releasePresentation(fade: false)
        if !event.modifierFlags.contains(.command), !(view?.window?.firstResponder is NSText) { return true }
      }
      return keyPressed(event)
    default:
      return false
    }
  }

  private func pointerMoved(to p: CGPoint) {
    if state.isVisible || hoveredTile != nil { updateHoveredTile(at: p) }
  }

  private func pressed(at p: CGPoint) {
    if let stripDrop, stripDrop.createMenuIsOpen {
      if stripDrop.createMenuContains(p) { return }
      if !stripDrop.createButtonContains(p) { stripDrop.closeCreateMenu() }
    }
    if nameFrame.contains(p) { return }
    // The icon/title button toggles the row, the row's own tiles act: a press elsewhere closes it.
    guard state.isVisible, !iconFrame.contains(p), !rowFrame.contains(p) else { return }
    dismiss()
  }

  /// Esc, a click elsewhere: the row closes, and the hover or hold already there don't reopen it.
  func dismiss() {
    state.dismiss()
    endFeedback()
    keyboardFocus = nil
    apply()
  }

  // MARK: Keys

  private func keyPressed(_ event: NSEvent) -> Bool {
    guard state.isVisible else { return false }
    if let stripDrop, stripDrop.createMenuIsOpen {
      guard event.keyCode == 53 else { return false }
      stripDrop.closeCreateMenu()
      return true
    }
    let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .function, .numericPad])
    // Esc (a menu or the popover take theirs first: they track before this).
    if event.keyCode == 53, !state.has(.workspaceDrag), !state.has(.pageDrag) {
      dismiss()
      return true
    }
    // The ring only after the icon was pressed from the keyboard: a row pinned with the mouse leaves the page its keys.
    guard keyboardMode, state.has(.pinned), state.isInteractive, mods.isEmpty else { return false }
    switch event.keyCode {
    case 123, 124:
      moveKeyboardFocus(event.keyCode == 123 ? -1 : 1)
      return true
    case 36, 76, 49:
      guard let id = keyboardFocus else { return false }
      if let workspace = app.library.workspace(withID: id) { picked(workspace) }
      return true
    default:
      return false
    }
  }

  /// The icon was pressed from the keyboard (Full Keyboard Access, VoiceOver): ← → Return work on the row.
  @ObservationIgnored private var keyboardMode = false

  /// The ring's order, as the tiles read.
  private var keyboardOrder: [UUID] { WorkspaceRowSlots.plan(app, width: rowFrame.width, fitsNarrowWidth: fitsNarrowWidth).order }

  private func moveKeyboardFocus(_ step: Int) {
    let order = keyboardOrder
    guard !order.isEmpty else { return }
    let from = keyboardFocus.flatMap { order.firstIndex(of: $0) }
      ?? app.currentWorkspace.flatMap { order.firstIndex(of: $0.id) } ?? 0
    let to = min(max(0, from + step), order.count - 1)
    keyboardFocus = order[to]
    if let ws = app.library.workspace(withID: order[to]) { view?.reveal(ws) }
  }

  // MARK: Clicks

  /// The title's chevron / icon / name: opens and pins the row, or, pinned, closes it.
  // Pointer action: workspace-row-open
  func iconClicked() {
    if state.has(.pinned) {
      state.dismiss(keepCommand: true)
      keyboardFocus = nil
      keyboardMode = false
    } else {
      state.add(.pinned)
      // Pressed from the keyboard (Space on the focused icon): the ring starts on the current workspace.
      keyboardMode = NSApp.currentEvent?.type == .keyDown
      keyboardFocus = keyboardMode ? app.currentWorkspace?.id : nil
    }
    apply()
  }

  /// Opens the row and pins it, as a click on the workspace's name does; a row already pinned stays (used by the
  /// walkthrough's Workspaces Beat 1 "Show me" and away-hop cards).
  func pinOpen() {
    guard isOn, !state.has(.pinned) else { return }
    state.add(.pinned)
    apply()
  }

  /// A workspace picked in the row. With ⌘ held the row stays out, for ⌘2, ⌘3… or another click.
  func picked(_ workspace: Workspace) {
    if stripDrop != nil {
      dismiss()
      app.pickWorkspace(workspace)
      return
    }
    app.pickWorkspace(workspace)
    state.dismiss(keepCommand: true)
    endFeedback()
    keyboardFocus = nil
    apply()
  }

  // MARK: ⌘ held

  func commandHoldBegan() {
    guard isOn else { return }
    sampleSuppressions()
    // Held under a modal or the editor: not this hold (it would open the row once they close).
    guard state.suppressions.subtracting([.unavailable]).isEmpty else {
      app.commandHold.blockCommandUntilRelease()
      return
    }
    guard state.add(.command) else { return }
    apply()
  }

  /// ⌘ let go (`released`), or the hold ended otherwise.
  func commandHoldEnded(released: Bool = true) {
    guard state.has(.command) || state.commandBlockedUntilRelease else { return }
    state.commandReleased()
    apply()
  }

  // MARK: Workspace switches to show

  /// A workspace switch to show (a swipe, or a switch with the sidebar hidden): the row (and a hidden sidebar) comes out,
  /// and stays 600 ms once it's open; another switch starts the 600 ms again.
  func requestSwitchFeedback() {
    guard isOn, !state.has(.command), stripDrop == nil else { return }
    feedbackGeneration += 1
    feedbackExpiry?.cancel(); feedbackExpiry = nil
    state.add(.switchFeedback)
    apply()
    if state.isInteractive { armFeedbackExpiry() }
  }

  private func armFeedbackExpiry() {
    guard state.has(.switchFeedback) else { return }
    let generation = feedbackGeneration
    feedbackExpiry?.cancel()
    feedbackExpiry = after(.milliseconds(600)) { [weak self] in
      guard let self, self.feedbackGeneration == generation else { return }
      self.feedbackExpiry = nil
      self.state.remove(.switchFeedback)
      self.apply()
    }
  }

  private func endFeedback() {
    feedbackGeneration += 1
    feedbackExpiry?.cancel(); feedbackExpiry = nil
    state.remove(.switchFeedback)
  }

  // MARK: Drags

  /// A drag at `point` (window, top-left): a page (or a folder, by its row) over the title opens the row after 250 ms (to
  /// drop it on another workspace), and the row stays while it is on the title, the gap or the row. Not a divider: it
  /// only moves in its list.
  func dragMoved(to point: CGPoint) {
    guard handlesWorkspaceTiles else { return }
    if app.sidebar.workspaceDrag != nil {
      if state.isVisible, !state.has(.workspaceDrag) { state.add(.workspaceDrag); apply() }
      return
    }
    guard let session = app.sidebar.tabDrag, session.draggedDivider == nil, app.sidebar.favoriteDrag == nil,
          state.suppressions.isEmpty, let p = sidebarPoint(windowTopLeft: point) else {
      // No longer a page that opens the row: a pending open is dropped.
      dragDwell?.cancel(); dragDwell = nil
      return
    }
    lastDragPoint = p
    let onTitle = identityFrame.contains(p) || iconFrame.contains(p)
    let inUnion = union.contains(p)
    if onTitle, !state.has(.pageDrag), dragDwell == nil {
      dragDwell = after(.milliseconds(250)) { [weak self] in
        guard let self else { return }
        self.dragDwell = nil
        // Still a page or folder that can go to another workspace, still on the title (its last place in the drag).
        guard let session = self.app.sidebar.tabDrag, session.draggedDivider == nil, self.app.sidebar.favoriteDrag == nil,
              let last = self.lastDragPoint, self.identityFrame.contains(last) || self.iconFrame.contains(last) else { return }
        self.sampleSuppressions()
        guard self.state.suppressions.isEmpty else { return }
        self.state.add(.pageDrag)
        self.apply()
      }
    } else if !onTitle, !state.has(.pageDrag) {
      dragDwell?.cancel(); dragDwell = nil
    }
    if state.has(.pageDrag) {
      if inUnion {
        dragExit?.cancel(); dragExit = nil
      } else if dragExit == nil {
        dragExit = after(.milliseconds(250)) { [weak self] in
          guard let self else { return }
          self.dragExit = nil
          if let last = self.lastDragPoint, self.union.contains(last) { return }
          self.state.remove(.pageDrag)
          self.apply()
        }
      }
    }
  }

  func dragEnded() {
    dragDwell?.cancel(); dragDwell = nil
    dragExit?.cancel(); dragExit = nil
    lastDragPoint = nil
    guard state.has(.pageDrag) || state.has(.workspaceDrag) else { publish(); return }
    state.remove(.pageDrag)
    state.remove(.workspaceDrag)
    apply()
  }

  // MARK: Menus

  private func menuBegan() {
    guard handlesWorkspaceTiles, view?.window?.isKeyWindow == true else { return }
    openMenus += 1
    state.add(.menu)
    apply()
  }

  private func menuEnded() {
    guard openMenus > 0 else { return }
    openMenus -= 1
    guard openMenus == 0 else { return }
    state.remove(.menu)
    apply()
  }

  // MARK: Scrolling and swipes

  /// A scroll gesture goes to whoever it began over, to the end of its momentum: the row's tiles (scrolled sideways,
  /// nothing reaching the pages under it), the sidebar (two fingers sideways switch workspace), or the rest (left alone).
  private func scrolled(_ event: NSEvent) -> Bool {
    guard let window = view?.window, event.window === window else { return false }
    let began = event.phase.contains(.began)
      || event.phase.contains(.mayBegin) && scrollRoute == .idle
      || stripDrop != nil && event.phase.contains(.changed) && scrollRoute == .idle
      || event.phase == [] && event.momentumPhase == []
    if began {
      // Fingers that never reported lifting (the window lost the gesture's end): let go where they left it.
      if tracker?.phase == .following {
        tracker?.release(at: CACurrentMediaTime())
        startSwipeLink()
      }
      let height = window.contentView?.bounds.height ?? 0
      let p = CGPoint(x: event.locationInWindow.x, y: height - event.locationInWindow.y)
      recognizer.reset()
      if openMenus > 0 || app.layout.showingExtensionPopover || app.isAnyModalShowing {
        scrollRoute = .other
      } else if occludes(p), stripDrop != nil || !app.layout.showingLeftPanelPopover {
        scrollRoute = .row
      } else if app.sidebar.frameInWindow?.contains(p) == true, app.layout.showLeftPanel, !app.sidebar.isDragging,
                !app.isAnyModalShowing, !app.layout.showingLeftPanelPopover, openMenus == 0, state.suppressions.isEmpty {
        scrollRoute = .sidebar
      } else {
        scrollRoute = .other
      }
      // A swipe still on screen is touched only by a sidebar gesture that turns out sideways (`.lock` below): it catches
      // a settling one where it is. A touch, a vertical scroll, a wheel's tick, or a gesture over the page, the row or
      // a menu leaves it to land on its own (otherwise a page swipe right after a sidebar flick would switch workspace
      // from the page, and a wheel tick would freeze it mid-way).
      workspaceRowLog.debug("scroll began route=\(String(describing: self.scrollRoute), privacy: .public) at=\(Int(p.x), privacy: .public),\(Int(p.y), privacy: .public)")
    }
    let ended = event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled)
      || event.phase == [] && event.momentumPhase == []
    defer {
      // A late momentum end must not strand a newer sidebar swipe without its moves or lift.
      if ended, scrollRoute != .sidebar || !recognizer.isTrackingFingers { scrollRoute = .idle }
    }
    switch scrollRoute {
    case .idle, .other:
      return false
    case .row:
      // Wherever the pointer has gone since: still the row's (its pinned part and edges included).
      view?.scrollRow(with: event, fromStrip: stripDrop != nil)
      return true
    case .sidebar:
      if began { recognizer.nativeTracking = Self.nativeSwipes }
      let output = recognizer.feed(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, phase: Self.phase(event.phase),
                                   momentum: Self.momentum(event.momentumPhase), precise: event.hasPreciseScrollingDeltas,
                                   at: Self.time(of: event))
      switch output {
      case .passThrough:
        return false
      case .consume:
        followFingers(event)
        return true
      case .commit(let step):
        swipeSwitch(step)
        return true
      case .lock:
        // Sideways on the sidebar: a settling swipe is caught where it is; a hand-over still running (or a spring that
        // came to rest as it was caught) finishes now, so it can't end the new swipe under the fingers.
        let time = Self.time(of: event)
        if tracker?.phase == .settling { catchSwipe(fingersAt: time) }
        if var caught = tracker, caught.phase == .following {
          caught.moveAtCatch(recognizer, delta: event.scrollingDeltaX, pitch: swipe.pitch, at: time)
          tracker = caught
          swipe.offset = caught.position * swipe.pitch
        } else {
          if swipe.isActive { supersedeSwipe() }
          beginSwipe(at: time, delta: event.scrollingDeltaX)
        }
        return true
      }
    }
  }

  /// The fluid swipe is on: the system's swipe tracking (System Settings › Trackpad › "Swipe between pages") and motion
  /// allowed. Off: the threshold switch, one step, no motion.
  private static var nativeSwipes: Bool {
    !thresholdSwipesForTests && NSEvent.isSwipeTrackingFromScrollEventsEnabled && AnimationPolicy.app.enabled
      && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  }

  /// E2E: the threshold switch, as with "Swipe between pages" off (posted scrolls drive the fluid swipe otherwise).
  static var thresholdSwipesForTests = false
  /// The fluid swipe is on here (E2E specs of it skip on a Mac with "Swipe between pages" off or Reduce Motion on).
  static var fluidSwipes: Bool { nativeSwipes }

  /// The fluid swipe (`WorkspaceSwipeTracker`): Dew follows the gesture's own scroll deltas, one
  /// column per workspace, and settles it on a spring when the fingers lift. Deliberately not AppKit's
  /// `trackSwipeEvent`, which starts every gesture at 0 and can't be resumed, so a swipe still sliding couldn't be
  /// caught where it is.
  /// Only a finished swipe switches, once (or a caught one, on its way somewhere: `catchSwipe`).
  @discardableResult
  private func beginSwipe(at time: TimeInterval, delta: CGFloat = 0) -> Bool {
    let list = app.library.visibleWorkspacesInThisWindow
    guard let current = app.currentWorkspace, let index = list.firstIndex(of: current) else { return false }
    let previous = index > 0 ? list[index - 1] : nil
    let next = index + 1 < list.count ? list[index + 1] : nil
    guard previous != nil || next != nil else { return false }
    view?.finishListSlide()
    swipe.begin(previous: previous, next: next)
    swipeSession = UUID()
    debugLastCatch = nil
    resetSwipeMotion(previous: previous?.id, next: next?.id)
    var t = WorkspaceSwipeTracker(hasPrevious: previous != nil, hasNext: next != nil,
                                  response: Motion.response(WorkspaceSwipeTracker.settleResponse))
    t.follow(at: time)
    tracker = t
    workspaceRowLog.debug("swipe began")
    // Pointer action: workspace-swipe
    if delta != 0 { moveSwipe(by: delta, at: time) }
    return true
  }

  /// A packet of the gesture that holds the swipe: the column follows the fingers; their lift starts the spring.
  /// Momentum after the lift moves nothing (the recognizer eats it).
  private func followFingers(_ event: NSEvent) {
    guard tracker?.phase == .following else { return }
    let time = Self.time(of: event)
    if event.momentumPhase.isEmpty, event.hasPreciseScrollingDeltas, event.scrollingDeltaX != 0 {
      moveSwipe(by: event.scrollingDeltaX, at: time)
    }
    if !recognizer.isTrackingFingers {
      tracker?.lift(at: time)
      startSwipeLink()
    }
  }

  /// When a packet happened, on the display's clock (`CACurrentMediaTime`, the same seconds since startup as event
  /// timestamps); now for an event that carries none.
  private static func time(of event: NSEvent) -> TimeInterval {
    event.timestamp > 0 ? event.timestamp : CACurrentMediaTime()
  }

  private func moveSwipe(by delta: CGFloat, at time: TimeInterval) {
    guard var t = tracker else { return }
    // + (fingers right with natural scrolling): toward the previous workspace, as a page's back swipe.
    t.move(by: delta / swipe.pitch, at: time)
    tracker = t
    swipe.offset = t.position * swipe.pitch
  }

  /// A sideways gesture on the sidebar while a swipe settles: caught where the last frame drew it, and if it was on its
  /// way to a neighbor it switches there now, with the column staying put on screen, so a swipe back returns and a
  /// flick on goes one further (quick swipes keep going, one workspace each). `fingersAt`: the gesture's packet time,
  /// which the fingers' speed is measured from (the display's clock can be ahead of packets queued behind a switch).
  private func catchSwipe(fingersAt: TimeInterval) {
    guard var t = tracker, t.phase == .settling else { return }
    let heading = t.catchIt(at: lastSpringFrame ?? CACurrentMediaTime(), fingersAt: fingersAt)
    tracker = t
    stopSwipeLink()
    guard t.phase == .following else { return finishTracker() }
    swipeSession = UUID()
    swipe.offset = t.position * swipe.pitch
    let before = swipe.offset
    workspaceRowLog.debug("swipe caught at \(t.position, privacy: .public) heading=\(heading, privacy: .public)")
    if heading != 0, let target = landable(heading < 0 ? swipeIDs.next : swipeIDs.previous) {
      switchCaught(to: target, step: heading, at: fingersAt)
    }
    debugLastCatch = (before, swipe.offset, heading)
  }

  /// The last catch (tests): the column's offset as caught, after it (one pitch the other way when it switched, so the
  /// same place on screen), and where it was going.
  @ObservationIgnored private(set) var debugLastCatch: (before: CGFloat, after: CGFloat, heading: Int)?

  /// A caught swipe that was going to `target` switches to it now: the workspace and the sidebar switch (the panes
  /// wait for the chain's end), the landed column's preview stands in until its list shows it, and the swipe goes on
  /// from there with the column where it is on screen.
  private func switchCaught(to target: Workspace, step: Int, at time: TimeInterval) {
    holdPanesForChain()
    app.swipeLanding()
    let left = app.currentWorkspace
    SwitchCost.measure("switch.goTo") { app.actions.goToWorkspace(target) }
    app.swipeLanded()
    swipe.view?.prepareLive()
    let listed = app.dragController.tabList?.listedWorkspaceID == target.id
    if !listed { swipe.view?.coverLive(with: target) }
    lastSupersedeListed = listed
    lastSupersedeCovered = swipe.view?.isCovered
    let list = app.library.visibleWorkspacesInThisWindow
    let index = list.firstIndex(of: target)
    let previous = index.flatMap { $0 > 0 ? list[$0 - 1] : nil }
    let next = index.flatMap { $0 + 1 < list.count ? list[$0 + 1] : nil }
    swipe.end()
    swipe.begin(previous: previous, next: next)
    // The column just left slides away on screen: it keeps what it showed (the switch took its unused New Page).
    if let left, left !== target { swipe.view?.holdLeftColumn(left) }
    resetSwipeMotion(previous: previous?.id, next: next?.id)
    tracker?.rebase(onto: step, hasPrevious: previous != nil, hasNext: next != nil, at: time)
    swipe.offset = (tracker?.position ?? 0) * swipe.pitch
    if !listed { uncoverWhenListed(target.id) }
  }

  // Design exception M1: the settle runs here, a spring stepped once per
  // display frame on the main thread (`WorkspaceSwipeTracker.step`), not a render-server `CASpringAnimation`, so a new
  // gesture can catch it where it is.
  private func startSwipeLink() {
    guard tracker?.phase == .settling, swipeLink == nil, let host = (swipe.view as NSView?) ?? (view as NSView?) else { return }
    let link = host.displayLink(target: SwipeSpringTick(self), selector: #selector(SwipeSpringTick.tick(_:)))
    link.add(to: .main, forMode: .common)
    swipeLink = link
  }

  private func stopSwipeLink() {
    swipeLink?.invalidate()
    swipeLink = nil
    lastSpringFrame = nil
  }

  /// One display frame of the settling spring, at the time that frame shows.
  fileprivate func springTick(at frame: CFTimeInterval) {
    guard var t = tracker, t.phase == .settling else { return stopSwipeLink() }
    lastSpringFrame = frame
    let rested = t.step(to: frame, pending: scrollRoute == .sidebar ? recognizer : nil)
    tracker = t
    swipe.offset = t.position * swipe.pitch
    if rested { finishTracker() }
  }

  /// The spring has come to rest (or a test said where): the swipe lands on the workspace it rests on, or goes back.
  private func finishTracker() {
    stopSwipeLink()
    let place = Int((tracker?.position ?? 0).rounded())
    tracker = nil
    swipeSession = nil
    swipe.offset = CGFloat(place) * swipe.pitch
    if place < 0, let next = landable(swipeIDs.next) {
      land(on: next)
    } else if place > 0, let previous = landable(swipeIDs.previous) {
      land(on: previous)
    } else {
      swipe.end()
      titleSettled()
    }
  }

  /// A swipe the tests drive: begins as a sideways gesture on the sidebar does (catching a settling one), fingers at 0.
  func debugBeginSwipe() -> UUID? {
    let now = CACurrentMediaTime()
    if tracker?.phase == .settling { catchSwipe(fingersAt: now) }
    if tracker?.phase == .following { return swipeSession }
    if swipe.isActive { supersedeSwipe() }
    return beginSwipe(at: now) ? swipeSession : nil
  }

  /// The fingers at `amount` workspaces (+ previous, − next); `ended` lifts them (the spring decides from their speed);
  /// `complete` lands at once on `amount` rounded. A stale token changes nothing.
  func debugSwipe(_ token: UUID, amount: CGFloat, complete: Bool = false, ended: Bool = false) {
    guard swipeSession == token, var t = tracker else { return }
    if complete {
      t.finish(at: Int(amount.rounded()))
      tracker = t
      return finishTracker()
    }
    guard t.phase == .following else { return }
    let now = CACurrentMediaTime()
    t.place(at: amount, at: now)
    tracker = t
    swipe.offset = t.position * swipe.pitch
    if ended {
      tracker?.lift(at: now)
      startSwipeLink()
    }
  }

  @ObservationIgnored private var chainSettle: Task<Void, Never>?

  private func lostFocus() {
    if stripDrop != nil, state.isVisible { dismiss() }
    cancelSwipe()
    app.releasePresentation(fade: false)
  }

  /// Holds the panes (`AppState.holdPresentation`) and lets them go once the chain has settled: no swipe on screen, no
  /// tracker, for 0.1 s. A finger resting mid-swipe never times out (a swipe is on screen meanwhile); a click or a key
  /// lets them go at once (`handle`).
  private func holdPanesForChain() {
    app.holdPresentation()
    guard app.presentationHold != nil, chainSettle == nil else { return }
    chainSettle = Task { @MainActor [weak self] in
      var quietSince: CFTimeInterval?
      while let self, !Task.isCancelled, self.app.presentationHold != nil {
        let now = CACurrentMediaTime()
        if self.swipe.isActive || self.swipeSession != nil || self.handoffToken != nil {
          quietSince = nil
        } else if let since = quietSince {
          if now - since >= 0.1 { break }
        } else {
          quietSince = now
        }
        try? await Task.sleep(for: .milliseconds(25))
      }
      self?.chainSettle = nil
      self?.app.releasePresentation(fade: true)
    }
  }

  /// Whether the real column already listed the landed workspace when a superseded swipe uncovered it (tests).
  @ObservationIgnored private(set) var lastSupersedeListed: Bool?
  @ObservationIgnored private(set) var lastSupersedeCovered: Bool?

  private func resetSwipeMotion(previous: UUID?, next: UUID?) {
    swipeIDs = (previous, next)
    swipeOrigin = app.library.workspaceSwitchCount
  }

  /// A neighbor the swipe may still land on: no workspace switch since it began (a key or a click that switched
  /// meanwhile wins), and the neighbor still has a tile here (it may have been closed or archived meanwhile).
  private func landable(_ id: UUID?) -> Workspace? {
    guard let id, swipeOrigin == app.library.workspaceSwitchCount else { return nil }
    return app.library.visibleWorkspacesInThisWindow.first { $0.id == id }
  }

  /// Where a settling swipe is going: a neighbor, or nowhere (settling back, or fingers still down).
  private var settlingTarget: Workspace? {
    guard swipeSession != nil, let landing = tracker?.landing, landing != 0 else { return nil }
    return landable(landing < 0 ? swipeIDs.next : swipeIDs.previous)
  }

  /// A suppression or loss of focus interrupts the fingers too. Finishing or discarding a preview alone
  /// must leave the recognizer intact: the next gesture can already have locked sideways.
  private func cancelSwipe() {
    guard swipeSession != nil || swipe.isActive else { return }
    recognizer.reset()
    abandonSwipe()
  }

  /// A click while a swipe is still on screen, or a gesture on the sidebar during a hand-over: a settling swipe lands
  /// now and a hand-over in progress finishes now (the switch happens once, and the real column takes over at once, or
  /// the landed preview stands in for it until its list shows the new workspace); anything else is abandoned.
  private func supersedeSwipe() {
    let target: Workspace
    if let settling = settlingTarget {
      workspaceRowLog.debug("swipe superseded while settling: landing at once")
      target = settling
      stopSwipeLink()
      tracker = nil
      swipeSession = nil
      handoffToken = nil
      swipe.land(on: target)
      // A chain: the panes wait for its end, so the workspaces passed through never show, load or focus a page.
      holdPanesForChain()
      app.swipeLanding()
      SwitchCost.measure("switch.goTo") { app.actions.goToWorkspace(target) }
      app.swipeLanded()
    } else if handoffToken != nil, let landing = swipe.handoff, app.currentWorkspace?.id == landing.id {
      target = landing
      handoffToken = nil
    } else {
      return abandonSwipe()
    }
    swipe.view?.prepareLive()
    let listed = app.dragController.tabList?.listedWorkspaceID == target.id
    if !listed { swipe.view?.coverLive(with: target) }
    lastSupersedeListed = listed
    lastSupersedeCovered = swipe.view?.isCovered
    workspaceRowLog.debug("swipe superseded: live list ready=\(listed)")
    swipe.end()
    titleSettled()
    if !listed { uncoverWhenListed(target.id) }
  }

  /// The real column shows once its list has the landed workspace (or another workspace was picked meanwhile).
  private func uncoverWhenListed(_ id: UUID) {
    Task { @MainActor [weak self] in
      while let self, self.swipe.view?.isCovered == true, self.app.currentWorkspace?.id == id,
            self.app.dragController.tabList?.listedWorkspaceID != id {
        self.swipe.view?.prepareLive()
        try? await Task.sleep(for: .milliseconds(16))
      }
      // The final draw reaches the render server before the stand-in goes (as the hand-over).
      try? await Task.sleep(for: .milliseconds(32))
      self?.swipe.view?.uncover(id)
    }
  }

  private func abandonSwipe() {
    stopSwipeLink()
    tracker = nil
    swipeSession = nil
    handoffToken = nil
    swipe.end()
    titleSettled()
  }

  /// The hand-over after a finished swipe (an older one, landing on the same workspace, never ends a newer one).
  @ObservationIgnored private var handoffToken: UUID?

  /// The swipe finished on `target`: its preview stays in place, the switch happens once, and the real column takes over
  /// when its list shows that workspace, in one native transaction. A timeout must never reveal the old list.
  private func land(on target: Workspace) {
    swipe.land(on: target)
    app.swipeLanding()
    SwitchCost.measure("switch.goTo") { app.actions.goToWorkspace(target) }
    app.swipeLanded()
    let token = UUID()
    handoffToken = token
    Task { @MainActor [weak self] in
      while let self, self.handoffToken == token {
        guard self.app.currentWorkspace?.id == target.id else { self.abandonSwipe(); return }
        self.swipe.view?.prepareLive()
        if self.app.dragController.tabList?.listedWorkspaceID == target.id { break }
        try? await Task.sleep(for: .milliseconds(16))
      }
      // Allow the final draw to reach the render server before retiring the covering image.
      try? await Task.sleep(for: .milliseconds(32))
      guard let self, self.handoffToken == token else { return }
      self.handoffToken = nil
      self.swipe.end()
      self.titleSettled()
    }
  }

  /// After a swipe: the title's places are read again (its geometry reports were ignored meanwhile).
  private func titleSettled() {
    if let (title, identity, name, icon) = deferredTitle {
      deferredTitle = nil
      acceptTitle(title: title, identity: identity, name: name, icon: icon)
    }
    view?.needsLayout = true
    startPendingOpen()
    if let p = livePointer() { pointerMoved(to: p) }
    publish()
  }

  private func swipeSwitch(_ step: Int) {
    let list = app.library.visibleWorkspacesInThisWindow
    guard let current = app.currentWorkspace, let index = list.firstIndex(of: current) else { return }
    // No wrapping round: the row has two ends.
    let target = index + step
    guard list.indices.contains(target) else {
      view?.nudgeEnd(step)
      return
    }
    // The pages slide in from the side the fingers came from (the list's own view, `TabListContainerView`).
    app.dragController.tabList?.slideIn(from: step)
    app.actions.goToWorkspace(list[target])
    requestSwitchFeedback()
  }

  private static func phase(_ p: NSEvent.Phase) -> WorkspaceSwipeRecognizer.GesturePhase {
    if p.contains(.ended) { return .ended }
    if p.contains(.cancelled) { return .cancelled }
    if p.contains(.began) { return .began }
    if p.contains(.changed) || p.contains(.stationary) { return .changed }
    if p.contains(.mayBegin) { return .mayBegin }
    return .none
  }

  private static func momentum(_ p: NSEvent.Phase) -> WorkspaceSwipeRecognizer.MomentumPhase {
    if p.contains(.began) { return .began }
    if p.contains(.changed) || p.contains(.stationary) { return .changed }
    if p.contains(.ended) || p.contains(.cancelled) { return .ended }
    return .none
  }

  // MARK: Applying

  /// The phase change the state asks for, the sidebar leases that go with it, then the animation.
  private func apply() {
    sampleSuppressions()
    // ⌘ held with the sidebar hidden: the lease slides it in first, so the row isn't "unavailable".
    reconcileLeases()
    sampleSuppressions()
    let transition = state.reconcile()
    if let transition {
      workspaceRowLog.debug("\(String(describing: transition), privacy: .public) reasons=\(String(describing: self.state.reasons), privacy: .public) suppressions=\(String(describing: self.state.suppressions), privacy: .public)")
    }
    switch transition {
    case .open(let generation)?:
      pendingOpen = generation
    case .close(let generation)?:
      pendingOpen = nil
      clearDropFrames()
      view?.animateClose(generation: generation)
    case nil:
      break
    }
    reconcileLeases()
    startPendingOpen()
    publish()
  }

  /// The leases on the sidebar that the row's reasons call for: ⌘ held and a switch to show slide a hidden
  /// sidebar in; once one has, it stays while the row is out, closing included.
  private func reconcileLeases() {
    let clear = state.suppressions.subtracting([.unavailable]).isEmpty
    let hiddenNow = !app.layout.showLeftPanel || app.edgeReveal.isSettling
    // Revealed by the edge: the row holds it too, or the edge's 100 ms hide would win over a pinned or held row.
    let edgeOwned = app.edgeReveal.revealedByHover
    let temporary = hiddenNow || edgeOwned
    var want: Set<EdgeRevealController.Lease> = []
    if state.has(.command) && clear && (temporary || heldLeases.contains(.commandHold)) { want.insert(.commandHold) }
    if state.has(.switchFeedback) && clear && (temporary || heldLeases.contains(.workspaceSwitch)) { want.insert(.workspaceSwitch) }
    if !want.isEmpty && !app.layout.showLeftPanel { revealOwned = true }
    if edgeOwned && state.wantsOpen { revealOwned = true }
    if revealOwned && (state.wantsOpen || state.phase != .hidden) { want.insert(.workspaceRow) }
    if state.phase == .hidden && !state.wantsOpen && want.subtracting([.workspaceRow]).isEmpty { revealOwned = false; want = [] }
    for lease in want.subtracting(heldLeases) {
      heldLeases.insert(lease)
      app.edgeReveal.acquire(lease) { [weak self] in self?.startPendingOpen() }
    }
    for lease in heldLeases.subtracting(want) {
      heldLeases.remove(lease)
      app.edgeReveal.release(lease)
    }
    // The leases changed what's on screen.
    if heldLeases.isEmpty { state.unsuppress(.unavailable) }
  }

  /// Starts the open that waits, once everything it needs is there: the sidebar on screen and done moving, the row's view,
  /// and the title laid out (so the drop knows where to fall from).
  func startPendingOpen() {
    guard let generation = pendingOpen, generation == state.generation, state.phase == .opening else { return }
    refreshRowFrame()
    let expectedWidth = max(1, rowFrame.width)
    // As tall as its plan (`rowFrame`): the list's single line (42 pt) is shorter than the grid's (52).
    let expectedHeight = rowFrame.height
    guard let view, view.window != nil, !view.bounds.isEmpty,
          abs(view.bounds.width - expectedWidth) < 1, abs(view.bounds.height - expectedHeight) < 1,
          app.layout.sidebarVisible, !app.edgeReveal.isSettling,
          !rowFrame.isEmpty, !iconFrame.isEmpty else { return }
    pendingOpen = nil
    guard !swipe.isActive else { pendingOpen = generation; return }
    if !isVisible { isVisible = true }
    view.animateOpen(generation: generation)
  }

  /// The view's animation of `generation` ended.
  func animationFinished(generation: UInt64) {
    guard generation == state.generation else { return }
    state.animationFinished(generation: generation)
    reconcileLeases()
    // Published first: the drop frames' registration reads `isInteractive`.
    publish()
    if state.isInteractive {
      view?.registerDropFrames()
      armFeedbackExpiry()
    }
  }

  /// While the row is out, the pointer is read every 100 ms as well as from its moves: over a page the moves can go to
  /// the page's own views and windows, and a row opened by a hover would stay out after the mouse moved away.
  @ObservationIgnored private var pointerPoll: Timer?
  static let pointerPollInterval: TimeInterval = 0.1

  private func updatePointerPoll() {
    let want = handlesWorkspaceTiles && state.isVisible
    if want, pointerPoll == nil {
      let timer = Timer(timeInterval: Self.pointerPollInterval, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          guard !self.app.sidebar.isDragging, self.view?.window?.isKeyWindow == true else {
            // The tile under the pointer in a window that isn't the key one (the moves only come to the key one).
            self.updateHoveredTile(at: self.app.sidebar.isDragging ? nil : self.livePointer())
            return
          }
          // A workspace-modifier hold whose key-up never arrived (another app took it): it ends now. (Not for E2E's
          // posted keys: the keyboard's real state never has their modifier.)
          let holdDown = self.app.commandHold.workspaceHoldModifier.map { NSEvent.modifierFlags.contains($0) } ?? false
          if !Self.postedInput, self.state.has(.command), !holdDown { self.app.commandHold.endHolds() }
          if let p = self.livePointer() { self.pointerMoved(to: p) }
          self.updatePointerPoll()
        }
      }
      timer.tolerance = 0.01
      RunLoop.main.add(timer, forMode: .common)
      pointerPoll = timer
    } else if !want, let timer = pointerPoll {
      timer.invalidate()
      pointerPoll = nil
    }
  }

  private func publish(bubble: Bool? = nil) {
    updatePointerPoll()
    let visible = state.isVisible
    stripDrop?.setHolding(visible)
    let raised = (bubble ?? debugBubble) || visible
    if bubbleRaised != raised { bubbleRaised = raised }
    if phase != state.phase { phase = state.phase }
    if isVisible != visible { isVisible = visible }
    if isInteractive != state.isInteractive { isInteractive = state.isInteractive }
    let idle = state.isInteractive && !app.sidebar.isDragging && openMenus == 0
    if isSettledIdle != idle { isSettledIdle = idle }
    if !idle, hoveredTile != nil { hoveredTile = nil }
    if !idle, tooltipTile != nil { tooltipTile = nil }
    let pinned = state.has(.pinned)
    if isPinned != pinned { isPinned = pinned }
    if !pinned {
      if keyboardFocus != nil { keyboardFocus = nil }
      keyboardMode = false
    }
  }

  // MARK: Drop frames

  /// The row's tiles stop being drop targets (it closes). Not with the setting off: the frames are the column's then
  /// (the row's view going away after the switch would clear them). The "+" is never the row's
  /// (the sidebar's bottom-right corner, `SidebarCreateButton`, or the column's): its frame is left to its owner.
  func clearDropFrames() {
    guard isOn || (stripDrop != nil && state.isVisible) else { return }
    var frames = app.sidebar.dropFrames
    frames.workspaces = [:]
    frames.scrollingWorkspaceIDs = []
    frames.workspaceListViewport = nil
    app.sidebar.dropFrames = frames
  }

  // MARK: Helpers

  /// UI scenarios: the icon lifted as if opening.
  func debugRaiseBubble() {
    debugBubble = true
    publish(bubble: true)
  }

  private func after(_ delay: Duration, _ action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
    Task { @MainActor in
      do { try await Task.sleep(for: delay) } catch { return }
      guard !Task.isCancelled else { return }
      action()
    }
  }
}

/// The settling spring's display link target (weak: the controller isn't kept alive by it).
@MainActor
private final class SwipeSpringTick: NSObject {
  weak var controller: WorkspaceRowController?
  init(_ controller: WorkspaceRowController) { self.controller = controller }
  @objc func tick(_ link: CADisplayLink) {
    guard let controller else { return link.invalidate() }
    controller.springTick(at: link.targetTimestamp)
  }
}
