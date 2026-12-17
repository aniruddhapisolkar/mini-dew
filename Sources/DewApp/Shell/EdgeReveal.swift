import AppKit
import DewCore

/// Hover-reveal of the floating sidebar and the floating top bar, driven by one local
/// `mouseMoved` monitor on the main window (positions come from the events; `NSEvent.mouseLocation` only for the
/// sidebar's `mouseExited`, see `livePointer`).
///
/// Sidebar: pointer within 1 pt of the left edge → reveal after it rests 50 ms (re-armed on every move) or 0.5 s at
/// most (the panel over the page, `SidebarContainer`); leaving the revealed panel hides it after 0.1 s; > 200 pt left of the window or outside top/right/bottom hides
/// immediately. Top bar: pointer at the top edge → reveal after 40 ms; leaving the bar hides after 0.2 s (0.3 s on notched
/// screens). Canceled delays never fire (a `try? Task.sleep` would wake on the cancel and run the action anyway).
///
/// With the workspace row on (Settings › Advanced › Experimental), other things reveal the hidden sidebar too, each with a
/// *lease* (`acquire` / `release`; holding ⌘ slides the real sidebar in, in
/// place of the workspace switcher HUD): ⌘ held, and a workspace switch to show. The sidebar stays out while any lease
/// holds it, wherever the pointer goes; the last one let go hides it, unless the pointer is on it or a popover of it is
/// open, and then it stays as if the edge had revealed it, going when the pointer leaves.
@MainActor
final class EdgeRevealController {
  unowned let app: AppState
  weak var window: NSWindow?
  private var monitor: Any?
  private var restWork: DispatchWorkItem?
  private var maxTask: Task<Void, Never>?
  private var hideTask: Task<Void, Never>?
  weak var stoplightIsland: StoplightIsland?
  private var topRevealTask: Task<Void, Never>?
  private var topHideTask: Task<Void, Never>?
  private(set) var revealedByHover = false

  /// What holds the hidden sidebar out besides the edge (workspace row only).
  enum Lease: Hashable {
    case commandHold, workspaceSwitch
    /// The workspace row is still out (pinned, hovered, closing) on a sidebar a lease slid in.
    case workspaceRow
  }
  private(set) var leases: Set<Lease> = []
  /// The leases slid it in (it was hidden): the last one let go hides it again.
  private var revealedByLease = false
  /// Sliding in for a lease: what waits for it to land (the workspace row drops once it has).
  private(set) var isSettling = false
  private var settledWaiters: [@MainActor () -> Void] = []
  private var settleGeneration = 0
  /// Where the pointer is now, in `window`'s coordinates, for a `mouseExited` while the sidebar reveal is pending or the
  /// hover owns the panel. A tracking area's exit can be handled after a later move and carry an older position (a
  /// trace of quick out-and-backs: about one exit in ten, up to 170 pt off). Taken as is, one away from the edge would
  /// cancel a pending reveal with the pointer already resting at the edge, or one over the panel the hide with the
  /// pointer already past it, and nothing moves afterwards to put it right (the sidebar stayed in: 69 of 200
  /// quick out-and-backs for a robot on the real cursor). Exits still count: going straight from the panel onto another
  /// app's window or the menu bar sends no move. E2E launches post moves without moving the hardware cursor
  /// (`E2EInput`), so they use the last move instead (nil).
  private func livePointer(in window: NSWindow) -> NSPoint? {
    Self.syntheticInput ? nil : window.convertPoint(fromScreen: NSEvent.mouseLocation)
  }
  private static let syntheticInput = TestLaunch.isE2E()
  /// The window macOS slides the title bar down in, in full screen (its class is AppKit's own, private; renamed, nothing
  /// matches and the edge only misses those moves again, as before).
  private static func isFullScreenTitleBar(_ window: NSWindow) -> Bool {
    NSStringFromClass(type(of: window)) == "NSToolbarFullScreenWindow"
  }
  /// The last `mouseMoved` in the window, in its coordinates.
  private var lastMove: NSPoint?

  init(app: AppState) {
    self.app = app
    lastSidePanel = (app.rightPanel.isShowingOrOpening, app.rightPanel.sideViewType)
  }

  /// The window closed: its monitor goes.
  func uninstall() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    stoplightIsland?.dismiss()
    window = nil
  }

  func install(on window: NSWindow) {
    self.window = window
    window.acceptsMouseMovedEvents = true
    // Pointer action: sidebar-edge, top-bar-edge, stoplight-corner
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseExited]) { [weak self] event in
      nonisolated(unsafe) let e = event
      MainActor.assumeIsolated { self?.handle(e) }
      return event
    }
  }

  private var layout: LayoutState { app.layout }

  private func handle(_ event: NSEvent) {
    pagesAtMove = pagesNow
    guard let window, window.isKeyWindow, !(app.sidebar.isDragging || layout.isDraggingSidebarItem) else { return }
    // Full screen: with the pointer held at the screen's edge, macOS hands the move to its title-bar window
    // (`NSToolbarFullScreenWindow`) instead of this one (seen on macOS 27: at x = 0 every move went there), and the
    // hidden sidebar never came in. Those moves count for the sidebar, in this window's coordinates.
    if event.window !== window {
      guard app.isFullScreen, event.type == .mouseMoved, let other = event.window, Self.isFullScreenTitleBar(other) else { return }
      // Only with the pointer on this window's own screen: a full-screen window on the display beside it has a title bar
      // too.
      let onScreen = other.convertPoint(toScreen: event.locationInWindow)
      guard window.screen?.frame.contains(onScreen) == true else { return }
      let p = window.convertPoint(fromScreen: onScreen)
      lastMove = p
      guard layout.leftPanelFloatingEnabled || revealedByHover || restWork != nil || maxTask != nil else { return }
      handleSidebar(x: p.x, yFromTop: window.frame.height - p.y, size: window.frame.size)
      return
    }
    let p = event.locationInWindow
    if event.type == .mouseMoved { lastMove = p }
    if let island = stoplightIsland {
      let point = event.type == .mouseMoved ? p : livePointer(in: window) ?? lastMove
      if let point {
        island.track(CGPoint(x: point.x, y: window.frame.height - point.y), canOpen: event.type == .mouseMoved)
      }
    }
    let needsSidebar = layout.leftPanelFloatingEnabled || revealedByHover || restWork != nil || maxTask != nil
    let needsTopBar = app.isFullScreen || layout.topBarFloating || layout.shiftTopBar
    // A strip at the top docked from its reveal (its toggle) took the bar with it: the bar didn't come with a reveal now.
    if !stripLeadsTopEdge { topBarCameWithStrip = false }
    guard needsSidebar || needsTopBar else { return }
    let size = window.frame.size
    if needsSidebar {
      if event.type == .mouseExited {
        if restWork != nil || maxTask != nil || revealedByHover, let now = livePointer(in: window) ?? lastMove {
          handleSidebar(x: now.x, yFromTop: size.height - now.y, size: size)
        }
      } else {
        handleSidebar(x: p.x, yFromTop: size.height - p.y, size: size)
      }
    }
    if needsTopBar { handleTopBar(yFromTop: size.height - p.y, size: size) }
  }

  // MARK: Sidebar

  // Pointer action: sidebar-edge
  private func handleSidebar(x windowX: CGFloat, yFromTop: CGFloat, size: CGSize) {
    guard layout.leftPanelFloatingEnabled else {
      revealedByHover = false
      cancelSidebarTimers()
      return
    }
    // In from the sidebar's own edge of the window: the left one's, the right one's mirrored, or the top's. A strip at
    // the top is the top edge's one reveal (never a second hover for the bar): it comes below a
    // full-screen menu bar's shift with the top bar under it (`ShellGeometry.floatingStrip`), and both reach that far.
    // A strip at the bottom mirrors it: in from the window's bottom edge, its panel's reach (the title row stays at the
    // top, on its own).
    let top = layout.sidebarPlacement == .top
    let bottom = layout.sidebarPlacement == .bottom
    let strip = top || bottom
    let shift = top ? layout.shiftTopBarAmount(hasNotch: hasNotch) : 0
    let x = top ? yFromTop - shift
      : bottom ? size.height - yFromTop
      : ShellGeometry.inFromSidebarEdge(windowX, windowWidth: size.width, sidebarOnRight: layout.sidebarOnRight)
    let inside = strip ? windowX >= 0 && windowX <= size.width : yFromTop >= 0 && yFromTop <= size.height
    let reach = top ? Self.topRevealReach
      : bottom ? ShellGeometry.floatingSidebarInset + ShellGeometry.stripHeight
      : ShellGeometry.floatingSidebarPanelMaxX(sidebarWidth: layout.savedLeftPanelWidth)
    let across = strip ? size.height : size.width
    if !layout.showLeftPanel {
      // A window a few points past the screen's edge: the pointer stops at the screen's edge, so that edge counts.
      let nearEdge = !strip && x > 1 && x <= 1 + Self.pastScreenEdgeReach
      let edgeX = nearEdge ? x - pastScreenEdge(windowX: windowX, yFromTop: yFromTop) : x
      if edgeX <= 1 && edgeX >= -200 && inside {
        restWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
          MainActor.assumeIsolated { self?.reveal() }
        }
        restWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: work)
        if maxTask == nil { maxTask = delayed(.milliseconds(500)) { [weak self] in self?.reveal() } }
      } else {
        cancelSidebarTimers()
      }
      return
    }
    // The panel, and the gap between it and the window's edge (`ShellGeometry.sidebarPanel`).
    let overPanel = x >= 0 && x <= reach && inside
    guard revealedByHover, leases.isEmpty else { return }
    if x < -200 || !inside || x > across {
      hide()
    } else if overPanel || x <= 1 {
      hideTask?.cancel()
      hideTask = nil
    } else if hideTask == nil, !layout.showingLeftPanelPopover {
      hideTask = delayed(.milliseconds(100)) { [weak self] in self?.hide() }
    }
  }

  /// How far a window may sit past its screen's edge, on the sidebar's side, and still reveal the sidebar from that edge.
  static let pastScreenEdgeReach: CGFloat = 10

  /// How far the window's sidebar edge sits past the edge of the screen under the pointer, when the pointer can go no
  /// further there (no display beyond it at the pointer's height): the pointer stops at the screen's edge, short of the
  /// window's. 0 when the window's edge is on the screen, more than `pastScreenEdgeReach` past it, or another display
  /// takes the pointer on. Beyond that reach the window is mostly put away, and its edge reveals nothing.
  private func pastScreenEdge(windowX: CGFloat, yFromTop: CGFloat) -> CGFloat {
    guard let window else { return 0 }
    let onRight = layout.sidebarOnRight
    let pointer = window.convertPoint(toScreen: NSPoint(x: windowX, y: window.frame.height - yFromTop))
    guard let screen = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) })?.frame else { return 0 }
    let past = Self.pastScreenEdge(window: window.frame, screen: screen, sidebarOnRight: onRight)
    guard past > 0 else { return 0 }
    let beyond = NSPoint(x: onRight ? screen.maxX + 0.5 : screen.minX - 0.5, y: pointer.y)
    return NSScreen.screens.contains { NSMouseInRect(beyond, $0.frame, false) } ? 0 : past
  }

  /// How far `window`'s sidebar edge sits past `screen`'s, counted only up to `pastScreenEdgeReach`; 0 otherwise.
  static func pastScreenEdge(window: NSRect, screen: NSRect, sidebarOnRight: Bool) -> CGFloat {
    let past = sidebarOnRight ? window.maxX - screen.maxX : screen.minX - window.minX
    return past > 0 && past <= pastScreenEdgeReach ? past : 0
  }

  private func reveal() {
    cancelSidebarTimers()
    guard layout.leftPanelFloatingEnabled, !layout.showLeftPanel else { return }
    revealedByHover = true
    withAppAnimation(.fastSnap) {
      layout.showLeftPanel = true
      // A strip at the top brings an auto-hidden top bar with it, under it.
      if stripLeadsTopEdge, layout.topBarFloating, !layout.showTopBar {
        layout.showTopBar = true
        topBarCameWithStrip = true
      }
    }
    app.updateMouseShield()
  }

  /// A floating strip at the top owns the top edge: the top bar comes and goes with it (`reveal`, `hide`).
  private var stripLeadsTopEdge: Bool { layout.sidebarPlacement == .top && layout.leftPanelFloatingEnabled }
  /// The top bar showed because the strip did: it hides with it.
  private var topBarCameWithStrip = false
  /// How far down a revealed strip at the top holds (below the menu bar's shift): its panel and the top bar under it.
  private static let topRevealReach = ShellGeometry.floatingSidebarInset + ShellGeometry.stripHeight + ShellGeometry.topBarHeight
  private var hasNotch: Bool { (window?.screen?.safeAreaInsets.top ?? 0) > 0 }

  private func hide() {
    hideTask?.cancel()
    hideTask = nil
    // A popover of the sidebar holds it out (one opened after this hide was set off: a row's Change Icon from its
    // menu). It stays the edge's: the next move once the popover has closed hides it.
    guard !layout.showingLeftPanelPopover else { return }
    // A lease holds it: the edge's reveal just ends (the lease's release decides).
    guard leases.isEmpty else { revealedByHover = false; return }
    guard revealedByHover, layout.leftPanelFloatingEnabled else { revealedByHover = false; return }
    revealedByHover = false
    let barToo = topBarCameWithStrip
    topBarCameWithStrip = false
    withAppAnimation(.fastSnap) {
      layout.showLeftPanel = false
      if barToo, layout.topBarFloating { layout.showTopBar = false }
    }
    app.updateMouseShield()
  }

  /// The floating sidebar is out only for now: by the pointer at the left edge, or a lease (⌘ held), and it goes
  /// again by itself. The tour counts it as closed (`HintSystem.sidebarOut`).
  var isPeeking: Bool { layout.leftPanelFloatingEnabled && layout.showLeftPanel && (revealedByHover || revealedByLease) }

  /// A sidebar out for now stays out, as if shown (the tour's Open sidebar): the pointer leaving it, or the last lease
  /// letting go, doesn't hide it.
  func keepOut() {
    cancelSidebarTimers()
    hideTask?.cancel()
    hideTask = nil
    revealedByHover = false
    revealedByLease = false
  }

  /// The side panel as last seen (`sidePanelChanged`): open, and what it shows.
  private var lastSidePanel: (open: Bool, view: SideViewType)?
  /// The workspace, main page and side page at the pointer's last move (the panel is out only while the pointer is on
  /// it). A side panel change with others is a switch's: a workspace, or a page in the panel's list, bringing its side
  /// page.
  private var pagesAtMove: [UUID?] = []
  private var pagesNow: [UUID?] {
    let workspace = app.actions.currentWorkspace
    return [workspace?.id, workspace?.primaryTab?.id, workspace?.secondaryTab?.id]
  }

  /// The side panel opened, or now shows something else (Side Page, Downloads, Ask Dew, any button of the sidebar's or a
  /// shortcut that opens or switches it). A floating sidebar on the right the edge brought out sits over it, so it goes
  /// with its usual hide and the side panel's opening shows. It comes back only from the edge: the pointer still where
  /// the panel was doesn't bring it in again. A switch to a workspace or a page that opens its side page keeps the panel
  /// out, as every other switch does. On the left, docked, or as a strip, the panel covers no side panel.
  func sidePanelChanged() {
    let panel = app.rightPanel
    let now = (open: panel.isShowingOrOpening, view: panel.sideViewType)
    defer { lastSidePanel = now }
    guard now.open, let last = lastSidePanel, !last.open || last.view != now.view else { return }
    guard layout.sidebarOnRight, layout.leftPanelFloatingEnabled, layout.showLeftPanel, revealedByHover,
          pagesNow == pagesAtMove else { return }
    cancelSidebarTimers()
    hide()
  }

  private func cancelSidebarTimers() {
    restWork?.cancel(); restWork = nil
    maxTask?.cancel(); maxTask = nil
  }

  // MARK: Leases (workspace row)

  /// Holds the sidebar out for `lease`, sliding a hidden one in as from the left edge; `onSettled` runs once it's on
  /// screen and done moving (at once when it already is). False when there's no sidebar to reveal (docked ones are
  /// always out; nothing while a drag owns the pointer).
  @discardableResult
  func acquire(_ lease: Lease, onSettled: (@MainActor () -> Void)? = nil) -> Bool {
    // A strip has no workspace row to open (⌘ held would bring a hidden strip out and leave it there).
    if layout.sidebarPlacement.isHorizontal { return false }
    if !layout.leftPanelFloatingEnabled {
      // Docked: on screen already.
      if layout.showLeftPanel { onSettled?() }
      return layout.showLeftPanel
    }
    leases.insert(lease)
    if layout.showLeftPanel && !isSettling {
      hideTask?.cancel(); hideTask = nil
      // Out by the edge: the lease takes it over (its last release looks at the pointer, and hands it back if it's on it).
      if revealedByHover {
        revealedByHover = false
        revealedByLease = true
      }
      onSettled?()
      return true
    }
    if let onSettled { settledWaiters.append(onSettled) }
    guard !layout.showLeftPanel else { return true }
    cancelSidebarTimers()
    hideTask?.cancel(); hideTask = nil
    revealedByLease = !revealedByHover
    isSettling = true
    settleGeneration += 1
    let generation = settleGeneration
    if AnimationPolicy.app.enabled {
      withAnimationCompletion(Motion.scaled(.fastSnap)) { layout.showLeftPanel = true } completion: { [weak self] in
        MainActor.assumeIsolated { self?.settled(generation) }
      }
    } else {
      layout.showLeftPanel = true
      DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.settled(generation) } }
    }
    app.updateMouseShield()
    return true
  }

  private func settled(_ generation: Int) {
    guard settleGeneration == generation else { return }
    isSettling = false
    let waiters = settledWaiters
    settledWaiters = []
    for waiter in waiters where layout.showLeftPanel { waiter() }
  }

  /// `lease` lets go. The last one hides a sidebar the leases slid in, unless the pointer is on it or a popover of it is
  /// open: then the edge's rules take over (it goes when the pointer leaves).
  func release(_ lease: Lease) {
    guard leases.remove(lease) != nil, leases.isEmpty else { return }
    settledWaiters = []
    let byLease = revealedByLease
    revealedByLease = false
    // Locked meanwhile (⌘S docks it), or hidden already: not the leases' to hide.
    guard byLease, layout.leftPanelFloatingEnabled, layout.showLeftPanel else { return }
    if pointerOnPanel || layout.showingLeftPanelPopover || (app.sidebar.isDragging || layout.isDraggingSidebarItem) {
      revealedByHover = true
      return
    }
    // On the next turn, as the edge's hide: hidden from inside the ⌘ key-up's handling, the panel sometimes stayed on
    // screen with the layout saying hidden (about half the E2E runs).
    Task { @MainActor [weak self] in
      guard let self, self.leases.isEmpty, !self.revealedByHover, self.layout.leftPanelFloatingEnabled else { return }
      // A popover of the sidebar opened meanwhile: the edge's rules take it over, as above.
      if self.layout.showingLeftPanelPopover {
        self.revealedByHover = true
        return
      }
      self.settleGeneration += 1
      self.isSettling = false
      withAppAnimation(.fastSnap) { self.layout.showLeftPanel = false }
      self.app.updateMouseShield()
    }
  }

  /// The pointer is on the revealed panel, or within the left edge's reach, from the last move.
  private var pointerOnPanel: Bool {
    guard let window, let p = livePointer(in: window) ?? lastMove else { return false }
    let size = window.frame.size
    let y = size.height - p.y
    if layout.sidebarPlacement == .top {
      return p.x >= 0 && p.x <= size.width && y >= -200 && y <= layout.shiftTopBarAmount(hasNotch: hasNotch) + Self.topRevealReach
    }
    if layout.sidebarPlacement == .bottom {
      let up = size.height - y
      return p.x >= 0 && p.x <= size.width && up >= -200 && up <= ShellGeometry.floatingSidebarInset + ShellGeometry.stripHeight
    }
    guard y >= 0, y <= size.height else { return false }
    let x = ShellGeometry.inFromSidebarEdge(p.x, windowWidth: size.width, sidebarOnRight: layout.sidebarOnRight)
    return x >= -200 && x <= ShellGeometry.floatingSidebarPanelMaxX(sidebarWidth: layout.savedLeftPanelWidth)
  }

  // MARK: Top bar

  private var shiftTask: Task<Void, Never>?

  /// Full screen: when the pointer reaches the menu-bar zone, push the bar down 30 pt (notch) / 52 pt; un-shift at ≥ 28 /
  /// ≥ 98 pt below the top (immediately at ≥ 180). A docked bar moves too (left alone, it would sit under the
  /// menu bar and the title bar macOS slides down with it), taking the sidebar and the pages with it (`ShellGeometry`).
  private func handleMenuBarShift(yFromTop: CGFloat, hasNotch: Bool) {
    guard app.isFullScreen else {
      if layout.shiftTopBar { layout.shiftTopBar = false }
      return
    }
    if !layout.shiftTopBar {
      if yFromTop <= 1 {
        if hasNotch {
          withAppAnimation(.linear(duration: 0.1)) { layout.shiftTopBar = true }
        } else if shiftTask == nil {
          shiftTask = delayed(.milliseconds(50)) { [weak self] in
            self?.shiftTask = nil
            // Out of full screen meanwhile (⌃⌘F at the top): a docked layout would stay shifted.
            guard self?.app.isFullScreen == true else { return }
            withAppAnimation(.linear(duration: 0.1)) { self?.layout.shiftTopBar = true }
          }
        }
      } else {
        shiftTask?.cancel(); shiftTask = nil
      }
    } else if yFromTop >= 180 || yFromTop >= (hasNotch ? 28 : 98) + ShellGeometry.topBarHeight {
      layout.shiftTopBar = false
    }
  }

  // Pointer action: top-bar-edge
  private func handleTopBar(yFromTop: CGFloat, size: CGSize) {
    guard app.isFullScreen || layout.topBarFloating || layout.shiftTopBar else { return }
    let hasNotch = self.hasNotch
    handleMenuBarShift(yFromTop: yFromTop, hasNotch: hasNotch)
    if !stripLeadsTopEdge { topBarCameWithStrip = false }
    guard layout.topBarFloating else { return }
    // A hidden floating strip at the top reveals the bar with it, and hides it again if it did (`reveal`, `hide`). A
    // strip out some other way (focus mode and the toggle, the override key) leaves the top edge to the bar, which comes
    // under it (or it couldn't come back); a bar shown some other way still hides past its bottom below.
    if stripLeadsTopEdge, topBarCameWithStrip || (!layout.showLeftPanel && !layout.showTopBar) {
      topRevealTask?.cancel(); topRevealTask = nil
      topHideTask?.cancel(); topHideTask = nil
      return
    }
    if !layout.showTopBar {
      if yFromTop <= 1 + layout.shiftTopBarAmount(hasNotch: hasNotch), app.sidebarPageBars != false {
        if topRevealTask == nil {
          topRevealTask = delayed(.milliseconds(40)) { [weak self] in
            self?.topRevealTask = nil
            guard let self, self.app.sidebarPageBars != false else { return }
            withAppAnimation(.fastSnap) { self.layout.showTopBar = true }
          }
        }
      } else {
        topRevealTask?.cancel(); topRevealTask = nil
      }
    } else {
      // Under a docked strip at the top the bar sits a strip lower: it hides only past its own bottom.
      // Under the floating strip's panel, out, a panel's reach lower.
      let strip: CGFloat = layout.sidebarPlacement != .top || !layout.sidebarVisible ? 0
        : layout.leftPanelFloatingEnabled ? ShellGeometry.floatingSidebarInset + ShellGeometry.stripHeight : ShellGeometry.stripHeight
      if yFromTop > ShellGeometry.topBarHeight + strip + layout.shiftTopBarAmount(hasNotch: hasNotch) {
        if topHideTask == nil {
          topHideTask = delayed(hasNotch ? .milliseconds(300) : .milliseconds(200)) { [weak self] in
            self?.topHideTask = nil
            withAppAnimation(.fastSnap) { self?.layout.showTopBar = false }
          }
        }
      } else {
        topHideTask?.cancel(); topHideTask = nil
      }
    }
  }

  private func delayed(_ d: Duration, _ action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
    Task { @MainActor in
      do { try await Task.sleep(for: d) } catch { return }
      // Canceled after the sleep ended but before this ran (a busy main thread: the pointer left the edge meanwhile):
      // a reveal now would leave the sidebar out with the pointer elsewhere until the pointer moves again.
      guard !Task.isCancelled else { return }
      action()
    }
  }
}

extension AppState {
  /// Pages under the revealed floating sidebar's panel, one of the window's modals or the pointer on a Tips card don't get
  /// hover events, nor a page under its own card (`PageCards`).
  func updateMouseShield() {
    let covered = (layout.leftPanelFloatingEnabled && layout.showLeftPanel) || isAnyModalShowing || buttonEditing.isEditing
      || pointerOnHintCard || pointerOnStripDrawer || edgeReveal?.stoplightIsland?.isOpen == true
    for tab in [displayedPrimaryTab, displayedSecondaryTab].compactMap({ $0 }) {
      // "Send to Agent" picking: Dew's overlay takes the pointer, and the page mustn't hover under it (`ShellExtras.isPicking`).
      runtime.browser(for: tab)?.setIgnoresMouseMoves(covered || PageCards.hasCard(tab.id) || AppExtras.shell?.isPicking(tab.id, app: self) == true)
    }
  }
}
