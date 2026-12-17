import AppKit
import DewCore

/// The strip's open drop-down (`SidebarUIState.stripDropDown`, one at a time): ☰'s, every page of the workspace as the
/// vertical sidebar lists them, in the floating panel's look with no tip (design rule G9, as a folder's drawer: r14, its shadow),
/// hanging 6 pt under ☰ (over it at the bottom), its right edge on ☰'s, kept inside the window. A click outside, Esc or
/// Dew going to the background closes it, and it lets go of the state and of the hold on a hover-revealed strip
/// (`AppState.stripDropDownGone`). A tip at the window's edge turned the panel's own corner into the tip: no tip here.
@MainActor
final class StripDropDown: NSObject {
  private let app: AppState
  /// The view a drop-down hangs from (☰), if it's there.
  var anchor: ((UUID) -> NSView?)?
  /// The view the panel is laid in (the strip's, as wide as the window).
  weak var host: NSView?
  /// The strip's drag and its space (the strip's row): a page row pulled out of the list is that drag's, as a drawer's
  /// row is (onto the strip, into a folder or its drawer, the Side label, Pin, Favorite, the page's split screen).
  weak var drag: StripDrag?
  weak var space: NSView?
  /// The strip is at the bottom: it opens upward.
  var opensUp = false { didSet { if opensUp != oldValue { reposition() } } }
  private var shown: StripListPanel?
  private var openID: UUID?
  private var retries = 0
  private var monitor: Any?
  private var resignObserver: NSObjectProtocol?
  /// The list a row was lifted out of, closed since under that drag (a folder's drawer sprang open, which takes the
  /// drop-down's place): kept in the strip, unseen, for the press its row still holds, until the drag ends
  /// (`StripListCarry`, 2026-12-06).
  private var carried: StripListPanel?
  /// The shown list that gave way to a row lifted out of it (faded: it closes when that drag ends).
  private weak var gaveWay: StripListPanel?
  private var carryWatch: StateObservation?

  init(app: AppState) {
    self.app = app
  }

  /// A row or heading of `panel`'s list was lifted: the list gives way, and the drag is the list's (`StripListCarry`).
  private func beginListCarry(_ panel: StripListPanel) {
    guard let drag else { return }
    StripListCarry.began(drag)
    gaveWay = panel
    guard carryWatch == nil else { return }
    // The drag over, however it ended (a release the row never heard too: `StripDrag.watchRelease`).
    carryWatch = StateObservation(value: { [weak drag] in drag?.lifted != nil }, changed: { [weak self] _ in
      guard let self, self.drag?.lifted == nil else { return }
      self.endListCarry()
    })
  }

  /// That drag ended: the kept list goes, and a list still open but faded closes (nothing could close it, unseen).
  private func endListCarry() {
    StripListCarry.ended()
    drag?.onAllPagesHomeRevealed = nil
    carried?.removeFromSuperview()
    carried = nil
    let faded = gaveWay
    gaveWay = nil
    if let faded, faded === shown, let id = openID, app.sidebar.stripDropDown == id { app.sidebar.stripDropDown = nil }
  }

  /// Reveals or re-fades the faded All Pages panel when a live All Pages drag deliberately returns to its source row (N8, 2026-12-07).
  private func setCarriedListRevealed(_ show: Bool) {
    guard let panel = gaveWay, panel === shown else { return }
    panel.content.setReturnedHomeLook(show)
    NSAnimationContext.runAnimationGroup { context in
      context.duration = AnimationPolicy.app.enabled ? Motion.duration(0.12) : 0
      panel.animator().alphaValue = show ? 1 : 0
    }
  }

  /// Shows the drop-down `id` asks for (nil: none).
  func update(open id: UUID?) {
    if id == openID, shown != nil { return }
    closeShown()
    guard let id else { retries = 0; return }
    guard let view = anchor?(id), Self.inWindow(view), host != nil else {
      // Its anchor made in this turn, or the strip still coming in: tried again on the next turns, a few times.
      // Given up (it never came): the drop-down is closed, and its hold with it.
      guard retries < 10 else {
        retries = 0
        app.stripDropDownGone(id)
        return
      }
      retries += 1
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
        guard let self, self.app.sidebar.stripDropDown == id, self.shown == nil else { return }
        self.update(open: id)
      }
      return
    }
    retries = 0
    let list = StripPagesList(app: app, id: id) { [weak self] in
      guard let self else { return }
      self.endListCarry()
      guard self.app.sidebar.stripDropDown == id else { return }
      self.app.sidebar.stripDropDown = nil
    }
    let panel = StripListPanel(app: app, content: list)
    list.sizeChanged = { [weak self] in self?.reposition() }
    list.drag = drag
    list.space = space
    list.wireHeadings()
    // A row lifted out of it: the list gives way (it closes when the drag ends), so the strip and the page under it show.
    list.lifted = { [weak self, weak panel] in
      guard let panel else { return }
      self?.beginListCarry(panel)
      self?.drag?.onAllPagesHomeRevealed = { [weak self] show in self?.setCarriedListRevealed(show) }
      NSAnimationContext.runAnimationGroup { context in
        context.duration = AnimationPolicy.app.enabled ? Motion.duration(0.15) : 0
        panel.animator().alphaValue = 0
      }
    }
    host?.addSubview(panel)
    _ = view
    shown = panel
    openID = id
    reposition()
    watch()
  }

  /// Visible All Pages panel rectangle in `host` coordinates, nil when closed or faded out during a drag (2026-12-06).
  var visiblePanelRectInHost: CGRect? {
    guard let panel = shown, let host, !panel.isHidden, panel.alphaValue > 0.01 else { return nil }
    let rect = panel.convert(panel.panelRect, to: host).intersection(host.bounds)
    return rect.isNull || rect.isEmpty ? nil : rect
  }

  /// Laid under (or over) its anchor again: the window resized, the strip moved, the list's height changed.
  func reposition() {
    guard let panel = shown, let id = openID, let host, let view = anchor?(id), view.window != nil else { return }
    // Hung from the pills' 30 pt band at ☰'s middle, 6 pt off it, as a folder's drawer hangs from its pill.
    let button = host.convert(view.bounds, from: view)
    let a = CGRect(x: button.minX, y: button.midY - 15, width: button.width, height: 30)
    let size = panel.listSize
    let room = StripListPanel.shadowRoom
    let right = min(a.maxX, host.bounds.width - ShellGeometry.margin)
    let x = max(ShellGeometry.margin, right - size.width)
    // Under the strip at the top, over it at the bottom; never past the window's edge (it scrolls inside past that).
    let maxHeight = max(120, (opensUp ? a.minY - 6 - ShellGeometry.margin : host.bounds.height - a.maxY - 6 - ShellGeometry.margin))
    let height = min(size.height, maxHeight)
    let y = opensUp ? a.minY - 6 - height : a.maxY + 6
    panel.frame = CGRect(x: x - room, y: y - room, width: size.width + 2 * room, height: height + 2 * room)
    panel.needsLayout = true
    panel.layoutSubtreeIfNeeded()
  }

  /// A click outside it (but on its anchor, whose own action closes it), Esc, or Dew going to the background closes it.
  private func watch() {
    // Pointer action: none — a click outside the open list closes it, as a popover's would (plumbing)
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
      guard let self, let panel = self.shown, let id = self.openID else { return event }
      if event.type == .keyDown {
        guard event.keyCode == 53 else { return event }
        self.closeByPerson(id)
        return nil
      }
      guard event.window === panel.window else { self.closeByPerson(id); return event }
      let point = panel.convert(event.locationInWindow, from: nil)
      if panel.panelRect.contains(point) { return event }
      if let anchor = self.anchor?(id), anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil)) { return event }
      self.closeByPerson(id)
      return event
    }
    resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                                            queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, let id = self.openID else { return }
        self.closeByPerson(id)
      }
    }
  }

  private func unwatch() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    resignObserver = nil
  }

  /// Closed by a click outside, Esc or Dew leaving the front: its hold goes with it.
  private func closeByPerson(_ id: UUID) {
    closeShown()
    closed = (id, Date())
    app.stripDropDownGone(id)
  }

  /// The shown one closed (by the state, or by `closeByPerson`).
  private func closeShown() {
    unwatch()
    openID = nil
    guard let panel = shown else { return }
    shown = nil
    // Closed (Esc, a click elsewhere) with a row of it still held at its own place: that drag goes on, so the list gives
    // way first, as when the row leaves its place, and is kept as below (taken out of the window with the row
    // held, the list heard no more of the pointer, and nothing showed where the row would go until it was let go).
    if let drag, panel.content.holdsPlace(drag) { panel.content.giveWay() }
    // A row of it is being dragged: the press is that row's, so the list stays in the strip (unseen) until the drag ends.
    if let drag, StripListCarry.carries(drag), panel === gaveWay {
      carried?.removeFromSuperview()
      carried = panel
      // Closed: it can't come back for its row, so the row's old place there claims nothing (`StripListCarry.liveHome`).
      panel.content.dismissed = true
      return
    }
    panel.removeFromSuperview()
  }

  /// The last one closed, and when: a click on its button that closed it doesn't open it again.
  private var closed: (id: UUID, at: Date)?

  /// `id`'s list closed a moment ago (`closed`).
  func justClosed(_ id: UUID) -> Bool {
    guard let closed, closed.id == id else { return false }
    return Date().timeIntervalSince(closed.at) < 0.4
  }

  /// The anchor's frame in its window reaches into the window's content (not waiting above it).
  private static func inWindow(_ view: NSView) -> Bool {
    guard let content = view.window?.contentView, !view.isHiddenOrHasHiddenAncestor else { return false }
    let rect = view.convert(view.bounds, to: nil)
    return rect.width > 0 && rect.intersects(content.convert(content.bounds, to: nil))
  }
}

/// ☰'s list in the floating panel's look (design rule G9): the drawer's glass and shadow, r14, no tip, `shadowRoom` round it for
/// the shadow. The list scrolls inside when the window leaves it less room than it wants.
@MainActor
final class StripListPanel: NSView {
  static let shadowRoom: CGFloat = 16
  static let cornerRadius: CGFloat = 14
  private let panelShadow = CardShadow(style: .floatingSidebar)
  private let clip = StripDropPanel()
  private let background: FloatingPanel
  let content: StripPagesList

  init(app: AppState, content: StripPagesList) {
    self.content = content
    background = FloatingPanel(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(panelShadow)
    addSubview(clip)
    clip.wantsLayer = true
    clip.layer?.cornerRadius = Self.cornerRadius
    clip.layer?.cornerCurve = .continuous
    clip.layer?.masksToBounds = true
    clip.addSubview(background)
    background.cornerRadius = Self.cornerRadius
    clip.addSubview(content)
    ViewAnchors.tag(clip, "strip.allPages.list")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }

  /// The list's own size (300 wide, as tall as its rows, at most 480).
  var listSize: CGSize { content.fittingSize }
  /// The panel inside the shadow's room.
  var panelRect: CGRect { bounds.insetBy(dx: Self.shadowRoom, dy: Self.shadowRoom) }

  /// The panel takes the pointer; its shadow's room doesn't.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let superview else { return nil }
    let local = convert(point, from: superview)
    guard panelRect.contains(local) else { return nil }
    return super.hitTest(point)
  }

  override func layout() {
    super.layout()
    let panel = panelRect
    clip.frame = panel
    background.frame = clip.bounds
    content.frame = clip.bounds
    panelShadow.frame = bounds
    panelShadow.show([CardShadow.Card(rect: panel, cornerRadius: Self.cornerRadius, coverRadius: Self.cornerRadius)], animation: nil)
  }
}

/// A list of pages, as the vertical sidebar shows them: a pill's drop-down (its item) or ☰ (every item,
/// with "Pinned" and "Side" headings). Subpages one indent in; a folder's name, then its pages and dividers on its card. A
/// click goes to the page and closes it. 300 wide, at most 480 tall (it scrolls past that).
@MainActor
final class StripPagesList: NSView {
  private let app: AppState
  private let id: UUID
  private let done: () -> Void
  private let scroll = NSScrollView()
  private let content = Flipped()
  private var observation: StateObservation?
  private var contentHeight: CGFloat = 0
  var sizeChanged: (() -> Void)?
  /// Its page rows, as last made.
  private var pageRows: [PageRow] = []
  /// The row under the pointer, by its page, from one hit test for the list (`ScrollHover`, `.frontmost`): read again on
  /// each scroll and on a row's (or its dots') enter or exit. Scrolled, a row carried and still at its place goes where the
  /// rows are now.
  private lazy var hover: ScrollHover<UUID> = ScrollHover(scroll, pointer: .frontmost, scrolled: { [weak self] sync in
    sync()
    // (A row carried and still at its place: where the row is now.)
    if let self, let gesture = self.gesture, gesture.atPlace { self.moved(to: gesture.last) }
    else if let self, self.gesture != nil { self.drag?.refreshAllPagesHome() }
  }, row: { [weak self] sample in
    sample.row(in: self?.pageRows ?? [])?.mainPage.id
  }, changed: { [weak self] old, new in
    for row in self?.pageRows ?? [] where row.mainPage.id == old || row.mainPage.id == new { row.setHover(row.mainPage.id == new) }
  })
  /// The strip's drag and its space (`StripDropDown.drag`), and what the list does as a row is lifted out of it.
  weak var drag: StripDrag?
  weak var space: NSView?
  var lifted: (() -> Void)?
  /// The press on a row, and the drag's cancels when it began (one canceled since doesn't start another). `activating`:
  /// the press that made the window key.
  private var press: (row: PageRow, page: BrowserTab, start: CGPoint, cancels: Int, activating: Bool)?
  /// A folder's or a divider's heading picked up (`StripGroupPress`): the folder with its pages, the divider with its
  /// pages, as the column's folder and divider rows are picked up; the list gives way and closes as a row's drag does.
  private lazy var headingPress = StripGroupPress(app: app)

  /// Its headings' drags go to the strip's drag, in its space (once `drag`, `space` and `lifted` are set).
  func wireHeadings() {
    headingPress.drag = drag
    headingPress.space = space
    headingPress.lifted = { [weak self] in self?.lifted?() }
    headingPress.ended = { [weak self] in self?.done() }
  }

  private struct Section: Equatable {
    var title: String?
    var item: SidebarStripItem
  }

  init(app: AppState, id: UUID, done: @escaping () -> Void) {
    self.app = app
    self.id = id
    self.done = done
    super.init(frame: .zero)
    scroll.drawsBackground = false
    scroll.automaticallyAdjustsContentInsets = false
    scroll.hasVerticalScroller = false
    scroll.hasHorizontalScroller = false
    scroll.contentView.drawsBackground = false
    scroll.documentView = content
    addSubview(scroll)
    // Scrolled under a still pointer, no row hears an enter or exit: lit only the row under it (`hover`).
    _ = hover
    observation = StateObservation(value: { [weak self] in self?.sections() ?? [] }, changed: { [weak self] _ in self?.rebuild() })
    // A new Text size: the rows made and measured again.
    DewType.observe(self) { [weak self] in self?.rebuild() }
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  // MARK: A row dragged out (as the drawer's rows: `StripDrawer.pressDown`)

  private func point(_ event: NSEvent) -> CGPoint {
    guard let space else { return .zero }
    return space.convert(event.locationInWindow, from: nil)
  }

  fileprivate func pressDown(_ row: PageRow, page: BrowserTab, _ event: NSEvent, activating: Bool) {
    guard let drag else { return }
    // A press while a row is still carried from the one before (its release never came): that drag is over, with no
    // drop, and its place, its timer and its session go with it.
    if let gesture {
      if drag.lifted?.entry.id == gesture.page.id { drag.cancel() }
      endGesture()
    }
    press = (row, page, point(event), drag.cancels, activating)
  }

  /// Returns whether the press is now a drag (not a click).
  // Pointer action: strip-list-row-drag
  fileprivate func pressDragged(_ row: PageRow, _ event: NSEvent) -> Bool {
    // (Once lifted, the gesture is the list's own, whatever becomes of the row: `Gesture`.)
    if gesture != nil { return true }
    guard let press, press.row === row, let drag, press.cancels == drag.cancels, drag.lifted == nil else { return false }
    let now = point(event)
    // The column's pickup (`TabRow.mouseDragged`): 10 pt from where it went down, no drag already on, nothing it never
    // picks up (a name being typed, a thread's chat). A pair's side half (the row's right half) starts none from the
    // press that made the window key (`PairedSideHalf`).
    guard StripPickup.passed(from: press.start, to: now), !app.sidebar.isDragging,
          StripPickup.lifts(.page(press.page), app: app) else { return false }
    if press.activating, press.page !== row.mainPage { return false }
    return lift(press.page, start: press.start, at: now)
  }

  /// Returns whether the release ended a drag (not a click). The list closes with it, unless the row was let go at its
  /// own place (`releaseAtPlace`).
  // Pointer action: strip-list-row-drag
  fileprivate func pressUp(_ row: PageRow, _ event: NSEvent) -> Bool {
    defer { press = nil }
    guard let gesture, let drag, drag.lifted?.entry.id == gesture.page.id else { return false }
    gesture.last = point(event)
    let ended = drag.ended(app: app, at: gesture.last)
    let atPlace = gesture.releasedAtPlace
    endGesture()
    if !atPlace { done() }
    return ended
  }

  // MARK: One gesture, from the lift to the release

  /// A row lifted out of the list. It's the strip's drag from the lift (`StripDrag.moved`: its pages, its pickup clock,
  /// its closed hand, the split it opens), one gesture to its end, whoever has it; the list feeds it the pointer and
  /// shows the row's own place while it's still there.
  ///
  /// Its own place is the column's pickup band (`DragController.pickUpBand`, `pickUpHold`): for 0.3 s, within half a row
  /// of the row, over the list. There the row holds its place and the list stays as it is; moving sideways sets its
  /// depth and takes it out of its folder by the left gutter, as over the column's own row, and let go there it's that,
  /// in place. Out of the band, or held past it, the list gives way and the drag goes on as any other.
  ///
  /// The gesture is the list's, not a row's: the list is made again under it (a page's title arriving, a synced page,
  /// the text size) and scrolls under it, so the row is found again by its page each time, and the pointer comes by the
  /// list's own watch of the drag, not by the row that was pressed (kept by the row, a list made again
  /// dropped the press, and a place read once stayed where the row no longer was).
  @MainActor
  private final class Gesture {
    let page: BrowserTab
    let entry: StripRowEntry
    let start: CGPoint
    let began = CACurrentMediaTime()
    var last: CGPoint
    /// Where in its row it was lifted: the pointer's height from the row's middle (the column's band is round the
    /// pickup, `DragController.notePickUp`; the row is found again by its page, so the band goes with it).
    var liftOffset: CGFloat = 0
    /// The rows after it on its folder's card, closed up over its place while it shows at the folder's end
    /// (`showExit`), each with the frame the list laid it at.
    var reflowed: [(view: NSView, frame: CGRect)] = []
    /// The rows of the other pages it carries off that card, out of sight meanwhile, and whether that's showing.
    var vanished: [NSView] = []
    var exiting = false
    /// The other pages it carries (`StripDrag.carriedPages`), dimmed in the list with it while it's at its place.
    var companions: [BrowserTab] = []
    /// Still at its own place in the list.
    var atPlace = true
    var releasedAtPlace = false
    var expiry: DispatchWorkItem?
    var monitor: Any?
    var watch: StateObservation?
    /// The carried row over the list while it's at its place (the strip's row shows it once it has left).
    var carried: StripPill?
    var count: StripCarriedCount?

    init(page: BrowserTab, start: CGPoint, at point: CGPoint) {
      self.page = page
      entry = StripRowEntry(kind: .member(page, subpages: [], group: page.id, sub: false), gapBefore: -1, gapAfter: -1)
      self.start = start
      last = point
    }
  }
  private var gesture: Gesture?

  /// The row showing `page` now.
  private func row(of page: BrowserTab) -> PageRow? {
    func find(_ view: NSView) -> PageRow? {
      for sub in view.subviews {
        if let row = sub as? PageRow, row.mainPage === page || row.sidePage === page { return row }
        if let found = find(sub) { return found }
      }
      return nil
    }
    return find(content)
  }

  private func lift(_ page: BrowserTab, start: CGPoint, at now: CGPoint) -> Bool {
    guard let drag, let space, let row = row(of: page) else { return false }
    let gesture = Gesture(page: page, start: start, at: now)
    let half = row.bounds.height / 2
    gesture.liftOffset = max(-half, min(half, now.y - space.convert(row.bounds, from: row).midY))
    StripListCarry.source = self
    self.gesture = gesture
    StripListCarry.holds(self)
    drag.app = app
    drag.moved(gesture.entry, frame: space.convert(row.bounds, from: row), from: .drawer, start: start, to: now, app: app)
    // Only a drag that really began takes the press from the row's click (2026-12-06).
    guard drag.lifted?.entry.id == page.id else {
      endGesture()
      return false
    }
    if id == SidebarUIState.stripAllPagesID, let home = placeFrame(of: gesture) {
      drag.allPagesHome = StripDrag.AllPagesSourceHome(rowRect: home, pageID: page.id)
    }
#if DEW_E2E
    StripFeedbackProbe.listHolds += 1
#endif
    // The pointer from here on, whatever becomes of the row that was pressed.
    // Pointer action: strip-list-row-drag
    gesture.monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] event in
      MainActor.assumeIsolated {
        guard let self, self.gesture != nil, event.window === self.window else { return }
        self.moved(to: self.point(event))
      }
      return event
    }
    // Over, however it ended (let go on a row, by the drag's own watch of a release no row heard, canceled).
    gesture.watch = StateObservation(value: { [weak drag] in drag?.lifted != nil }, changed: { [weak self] _ in
      guard let self, self.drag?.lifted == nil else { return }
      self.endGesture()
    })
    // Held at its place past the column's moment without moving: carried from where the pointer is.
    let expiry = DispatchWorkItem { [weak self, weak gesture] in
      MainActor.assumeIsolated {
        guard let self, let gesture, self.gesture === gesture, gesture.atPlace else { return }
        self.leavePlace()
        self.moved(to: gesture.last)
      }
    }
    gesture.expiry = expiry
    DispatchQueue.main.asyncAfter(deadline: .now() + DragController.pickUpHold, execute: expiry)
    moved(to: now)
    return true
  }

  /// The pointer moved (or the list did, under it): the row's place while it's still there, then the drag's own way.
  private func moved(to now: CGPoint) {
    guard let gesture, let drag, let space, drag.lifted?.entry.id == gesture.page.id else { return }
    gesture.last = now
    if gesture.atPlace {
      if isAtPlace(now) { showPlace(at: now) } else { leavePlace() }
    }
    let frame = row(of: gesture.page).map { space.convert($0.bounds, from: $0) } ?? .zero
    drag.moved(gesture.entry, frame: frame, from: .drawer, start: gesture.start, to: now, app: app)
  }

  /// The row as it lies in the list now, across the list's whole width (its depth and its folder's gutter are read
  /// across that, as across the column's row), in the drag's space; nil once it's out of sight.
  private func placeFrame(of gesture: Gesture) -> CGRect? {
    guard let space, let frame = rowFrame(of: gesture) else { return nil }
    let list = space.convert(scroll.bounds, from: scroll)
    guard list.intersects(frame) else { return nil }
    let visible = CGRect(x: list.minX + 6, y: frame.minY, width: list.width - 12, height: frame.height).intersection(list)
    return visible.isNull || visible.isEmpty ? nil : visible
  }

  /// `point` is still the row's own place: within the column's moment, within half a row of where in the row it was
  /// lifted, over the list as it shows. (measured from the row's middle, a row lifted by its lower edge left
  /// its place 9 pt on; and a row the list's edge cuts kept its place past that edge, over what shows beside the list.)
  private func isAtPlace(_ point: CGPoint) -> Bool {
    guard let gesture, gesture.atPlace, CACurrentMediaTime() - gesture.began < DragController.pickUpHold,
          let space, placeFrame(of: gesture) != nil, let whole = rowFrame(of: gesture) else { return false }
    guard space.convert(scroll.bounds, from: scroll).contains(point) else { return false }
    // Round where in the whole row it was lifted (the lift was measured so): round the middle of what the list's edge
    // leaves of a cut row, the band reached a row further in (2026-12-07).
    return abs(point.y - (whole.midY + gesture.liftOffset)) <= RowSize.pitch / 2
  }

  /// The row's whole frame where the list laid it (cut by the list's edge or not, whatever its place shows now), in the
  /// drag's space.
  private func rowFrame(of gesture: Gesture) -> CGRect? {
    guard let space, let row = row(of: gesture.page), row.window != nil, let host = row.superview else { return nil }
    return space.convert(row.homeFrame, from: host)
  }

  /// The row a drag was lifted from, as it shows in the list now (`StripListCarry.liveHome`): found by its page, so a
  /// list scrolled or made again since is followed; nil once the list is closed or the row is out of sight.
  func liveHomeRect(of page: UUID) -> CGRect? {
    guard carriesHome(of: page), let gesture else { return nil }
    return placeFrame(of: gesture)
  }
  /// `page`'s row is still this list's to show (not closed, its drag still on), in sight or scrolled out of it for now.
  func carriesHome(of page: UUID) -> Bool { !dismissed && gesture?.page.id == page }
  /// Closed while its row is carried (`StripDropDown.closeShown`): kept for the press only.
  var dismissed = false

  /// Leaving its folder by the gutter, the held row shows where it will land: at the folder's end, the rows after it on
  /// the card closed up over its place (shifted sideways where it was, the row below still showed below it,
  /// and the page jumped past that row when let go). The band stays round where it was lifted (`rowFrame`).
  ///
  /// The other pages it carries off the same card leave with it (only the held row moved, and a selected
  /// page further down stayed between the pages it was leaving): their rows go, the rows that stay close up over all of
  /// them, and the one held row stands for the lot at the folder's end, as the one stack stands for them under the hand.
  private func showExit(_ leaving: Bool, row: PageRow, gesture: Gesture) {
    guard leaving, let card = row.superview as? Card else { return endExit(row, gesture) }
    guard !gesture.exiting else { return }
    gesture.exiting = true
    let others = carriedRows(gesture).filter { $0 !== row && $0.superview === card }
    let leavers: [PageRow] = [row] + others
    let step = row.homeFrame.height + 2
    // The rows and headings that stay, each up by a row for every leaver that lay above it.
    var end: CGFloat = 2
    // (A subpage's dots follow their own row: `PageRow.layDots`.)
    for view in card.subviews where !leavers.contains(where: { $0 === view }) && !(view is StripSubpageDots) {
      let above = leavers.filter { $0.homeFrame.minY < view.frame.minY }.count
      let frame = view.frame.offsetBy(dx: 0, dy: -CGFloat(above) * step)
      end = max(end, frame.maxY)
      guard above > 0 else { continue }
      gesture.reflowed.append((view, view.frame))
      LayerMotion.set(view, frame: frame, animation: AnimationPolicy.app(.fastSnap))
    }
    for other in others {
      gesture.vanished.append(other)
      other.alphaValue = 0
    }
    row.placeDrop = end + 2 - row.homeFrame.minY
  }

  /// The rows of the other pages it carries, each once, and only a row whose own page is carried: a pair's row stands
  /// for two pages, and with only its side page carried its main page stays where it is, in sight (found by
  /// either page, that row went dim and left with the held one, and came back when the drop took the side page alone;
  /// with both its pages carried it counted twice for the rows closing up).
  private func carriedRows(_ gesture: Gesture) -> [PageRow] {
    var rows: [PageRow] = []
    for page in gesture.companions {
      guard let other = row(of: page), other.mainPage === page, !rows.contains(where: { $0 === other }) else { continue }
      rows.append(other)
    }
    return rows
  }

  private func endExit(_ row: PageRow?, _ gesture: Gesture) {
    for (view, frame) in gesture.reflowed { LayerMotion.set(view, frame: frame, animation: AnimationPolicy.app(.fastSnap)) }
    gesture.reflowed = []
    // (Dimmed again, as the pages it carries are at their place: `showPlace`.)
    for view in gesture.vanished { view.alphaValue = 0.5 }
    gesture.vanished = []
    gesture.exiting = false
    row?.placeDrop = 0
  }

  /// The row at its place: dimmed, the carried row under the pointer, and its depth and folder as the pointer says,
  /// drawn on the row itself (one indent in as a subpage, out as a page of its own).
  private func showPlace(at now: CGPoint) {
    guard let gesture, let drag, let space, let session = drag.carriedSession, let frame = placeFrame(of: gesture),
          let row = row(of: gesture.page) else { return }
    // All Pages shows the folder and divider's members regardless of the column's saved collapse (2026-12-07).
    let folder = FolderLayout.folder(of: gesture.page)
    let divider = FolderLayout.divider(of: gesture.page)
    // Agents: a page stays among its own thread's pages, flat under its chat (`AgentHub.accepts`, the strip's own rule
    // there): its place takes no depth and has no way out by the gutter (let go in the gutter, the page left
    // its thread, and the thread's profile with it).
    if StripListCarry.placeTakesDepth(gesture.page) {
      let indent = folder == nil ? 0 : FolderMetrics.indent
      let fraction = max(0, Double((now.x - frame.minX - indent) / max(1, frame.width - indent)))
      var changed = session.updateHorizontal(fractionX: fraction, openFolderID: folder?.id, openDividerID: divider?.id)
      changed = session.updateFolderExit(left: DragController.pastFolderIndent(now.x - frame.minX, inFolder: folder != nil, own: true,
                                                                                session)) || changed
      if changed { Haptics.perform(.alignment) }
    }
    // Dimmed with the other pages it carries (the stack counts them: they're not left looking like rows that stay).
    gesture.companions = drag.carriedPages.filter { $0 !== gesture.page }
    row.carriedLook = carriedLook(of: row, gesture)
    // (But for those gone with it to the folder's end: `showExit`.)
    for other in carriedRows(gesture) where !gesture.vanished.contains(where: { $0 === other }) { other.alphaValue = 0.5 }
    let sub = session.draggedIsSubTab ?? gesture.page.isSubTab
    // (Out of the folder it's a page of its own: a subpage on the card loses its own indent with the card's.)
    if session.leavesFolder, let host = row.superview {
      // Out of the folder it's a page of its own: edge to edge where a loose row lies in the list (moved out
      // by the folder's indents, it began 10 pt left of a loose row and ended 4 pt short of one).
      let home = row.homeFrame
      let loose = host.convert(CGRect(x: 6, y: 0, width: content.bounds.width - 12, height: home.height), from: content)
      row.placeGrow = loose.maxX - home.maxX
      row.placeShift = loose.minX - home.minX
    } else {
      row.placeGrow = 0
      row.placeShift = (CGFloat(sub ? 1 : 0) - CGFloat(gesture.page.isSubTab ? 1 : 0)) * RowSize.subIndent
    }
    showExit(session.leavesFolder, row: row, gesture: gesture)
    // The carried row, under the pointer, over the list.
    guard let lifted = drag.lifted else { return }
    let carried = gesture.carried ?? {
      let pill = StripPill(app: app, entry: gesture.entry, drag: drag, kind: .drawer)
      pill.lifted = true
      pill.wantsLayer = true
      pill.layer?.zPosition = 10
      ViewAnchors.tag(pill, "strip.allPages.carried")
      addSubview(pill)
      gesture.carried = pill
      return pill
    }()
    carried.setWidth(lifted.width, iconOnly: lifted.width < 60)
    let at = convert(now, from: space)
    // Under the pointer at the height it was pressed, as the strip's row carries it (`StripRow.placeLifted`): centered on
    // the pointer here, it jumped as the strip took it over (2026-12-07).
    let pillFrame = CGRect(x: at.x - lifted.grab.width, y: at.y - min(max(lifted.grab.height, 0), 30), width: lifted.width, height: 30)
    carried.frame = pillFrame
    let pages = drag.carriedPages.count
    if pages > 1 {
      let count = gesture.count ?? StripCarriedCount(app: app)
      gesture.count = count
      count.show(pages, round: pillFrame, in: self)
    } else {
      gesture.count?.remove()
      gesture.count = nil
    }
  }

  /// Out of its place, or held past the moment: the list gives way, and the drag goes on as any other.
  private func leavePlace() {
    guard let gesture, gesture.atPlace else { return }
    gesture.atPlace = false
    gesture.expiry?.cancel()
    clearPlaceLook(gesture)
    StripListCarry.holds(nil)
    lifted?()
  }

  private func clearPlaceLook(_ gesture: Gesture) {
    gesture.carried?.removeFromSuperview()
    gesture.carried = nil
    gesture.count?.remove()
    gesture.count = nil
    endExit(row(of: gesture.page), gesture)
    if let row = row(of: gesture.page) {
      row.carriedLook = .none
      row.placeGrow = 0
      row.placeShift = 0
    }
    for page in gesture.companions { row(of: page)?.alphaValue = 1 }
    gesture.companions = []
  }

  /// The list is closing with its row still held (`StripDropDown.closeShown`): it gives way, the drag goes on.
  func giveWay() { leavePlace() }

  /// The list was made again under a row held at its place (a synced page came in, a page went): its place is between
  /// the pages round it as they are now, not the ones it was lifted between (a page that came in between it
  /// and the one below took it as its subpage). What it carries and its clock stay the gesture's; the pointer then says
  /// its depth and its way out again (`showPlace`).
  private func rehome(_ gesture: Gesture) {
    guard let session = drag?.carriedSession else { return }
    // Out of its folder by the gutter already: out still, from its place as it is now. (put back in here and
    // left to the pointer to take out again, a release in the 30 to 38 pt band, which keeps what's shown, kept it in:
    // the row showed out of the folder and the page stayed.)
    let out = session.leavesFolder
    if out { _ = session.updateFolderExit(left: false) }
    StripListCarry.rehome(session, page: gesture.page)
    if out, StripListCarry.placeTakesDepth(gesture.page) { _ = session.updateFolderExit(left: true) }
  }

  /// How the row a page is carried from shows it: the whole row dimmed, or, a pair's side page carried without the
  /// pair's main page, that half only (the main page stays where it is, at full strength).
  private func carriedLook(of row: PageRow, _ gesture: Gesture) -> PageRow.CarriedLook {
    let page = row.mainPage
    return page === gesture.page || drag?.carriedPages.contains { $0 === page } == true ? .row : .sideHalf
  }

  /// Dims the original row while the carried All Pages list is revealed on deliberate return (N8, 2026-12-07).
  func setReturnedHomeLook(_ show: Bool) {
    guard let gesture, let row = row(of: gesture.page) else { return }
    row.carriedLook = show ? carriedLook(of: row, gesture) : .none
    row.placeGrow = 0
    row.placeShift = 0
  }

  /// `drag`'s row is still at its own place here (`StripListCarry.holdsPlace`).
  func holdsPlace(_ drag: StripDrag) -> Bool { drag === self.drag && gesture?.atPlace == true }

  /// The drag is let go where its pointer is (`StripDrag.ended`). Still at the row's own place (read again there, for a
  /// release that came with no move before it): what the place shows is committed, once, the list stays, and it's
  /// over. Anywhere else the place is left, and the release is the drag's as any other.
  func releaseAtPlace(_ drag: StripDrag) -> Bool {
    guard let gesture, drag === self.drag, gesture.atPlace else { return false }
    let now = drag.pointer
    gesture.last = now
    guard isAtPlace(now) else {
      leavePlace()
      return false
    }
    rehome(gesture)
    showPlace(at: now)
    gesture.releasedAtPlace = true
    // A valid pickup slot can gather selected roots or reopen a family even at the same depth (2026-12-07).
    if let session = drag.carriedSession, session.draggedPosition != nil {
      withAppAnimation(.fastSnap) { _ = TabDropResolver.dropOnList(session, actions: app.actions) }
    }
    return true
  }

  /// The gesture is over: nothing of it left on the list.
  private func endGesture() {
    guard let gesture else { return }
    self.gesture = nil
    gesture.expiry?.cancel()
    if let monitor = gesture.monitor { NSEvent.removeMonitor(monitor) }
    gesture.monitor = nil
    gesture.watch = nil
    clearPlaceLook(gesture)
    if StripListCarry.holder === self { StripListCarry.holds(nil) }
    if StripListCarry.source === self { StripListCarry.source = nil }
  }

  /// The row under the pointer lit, every other one not (`hover`): a row's own enter or exit, or its dots', asks here.
  fileprivate func syncHover() { hover.sync() }

  private func sections() -> [Section] {
    guard let workspace = app.currentWorkspace else { return [] }
    let items = SidebarStripItems.items(for: workspace)
    if id == SidebarUIState.stripAllPagesID {
      return items.enumerated().map { index, item in
        var title: String?
        if item.inPinnedSection, index == 0 { title = "Pinned" }
        if case .side = item {
          let previousIsSide: Bool
          if index > 0, case .side = items[index - 1] { previousIsSide = true } else { previousIsSide = false }
          if !previousIsSide { title = "Side" }
        }
        return Section(title: title, item: item)
      }
    }
    return items.first { $0.id == id }.map { [Section(title: nil, item: $0)] } ?? []
  }

  /// Its rows for what the workspace has now (made here, outside layout).
  private func rebuild() {
    // (A row carried from here is found again by its page among the new rows: `Gesture`.)
    defer {
      if let gesture, gesture.atPlace {
        rehome(gesture)
        moved(to: gesture.last)
      } else if gesture != nil {
        // Shown again for a row the pointer came back to: is the pointer still on that row, as the list is now?
        // (`StripDrag.refreshAllPagesHome`: not, the list fades again, and what's behind it shows and takes the release.)
        drag?.refreshAllPagesHome()
        if drag?.allPagesHome?.returned == true { setReturnedHomeLook(true) }
      }
    }
    // (The rows closed up over a held row's place go with the old rows: `showExit` lays the new ones again.)
    gesture?.reflowed = []
    gesture?.vanished = []
    gesture?.exiting = false
    for view in content.subviews { view.removeFromSuperview() }
    pageRows = []
    let width: CGFloat = 300
    let inner = width - 12
    var y: CGFloat = 6
    var first = true
    func gap() { if !first { y += 2 }; first = false }
    for section in sections() {
      if let title = section.title {
        gap()
        let label = Self.label(title, size: 11, weight: .semibold, color: .secondaryLabelColor)
        let h = ceil(label.intrinsicContentSize.height)
        y += 6
        label.frame = CGRect(x: 6 + 10 - 2, y: y, width: inner - 20 + 4, height: h)
        content.addSubview(label)
        y += h
      }
      switch section.item {
      case .pinned(let tab, let subs), .page(let tab, let subs), .side(let tab, let subs):
        var pinned = false
        if case .pinned = section.item { pinned = true }
        gap()
        y = addRow(tab, indent: 0, pinned: pinned, x: 6, width: inner, y: y)
        for sub in subs {
          gap()
          y = addRow(sub, indent: 1, pinned: false, x: 6, width: inner, y: y)
        }
      case .folder(let folder, let members):
        gap()
        let header = FolderHeader(app: app, icon: folder.icon, name: folder.displayName)
        header.folder = folder
        header.press = headingPress
        header.frame = CGRect(x: 6, y: y, width: inner, height: 30)
        content.addSubview(header)
        y += 30
        gap()
        let card = Card(app: app)
        let cardX: CGFloat = 6 + 16
        let cardWidth = inner - 16
        content.addSubview(card)
        let top = y
        var cy: CGFloat = 4
        var cardFirst = true
        func cardGap() { if !cardFirst { cy += 2 }; cardFirst = false }
        // (A page's subpages one indent in on the card too, as outside it: drawn flush, a page let go as a subpage
        // showed level with its parent, 2026-12-07.)
        // Keep loose runs in their folder order around divider headings (2026-12-07).
        for member in members {
          if let divider = member.divider {
            cardGap()
            let heading = DividerHeader(app: app, divider: divider)
            heading.press = headingPress
            heading.frame = CGRect(x: 4, y: cy, width: cardWidth - 8, height: 24)
            card.addSubview(heading)
            cy += 24
          }
          for page in member.families.flatMap(\.tabs) {
            cardGap()
            cy = addRow(page, indent: page.isSubTab ? 1 : 0, pinned: false, x: 4, width: cardWidth - 8, y: cy, in: card)
          }
        }
        if members.allSatisfy({ $0.families.isEmpty }) {
          cardGap()
          let empty = Self.label("No pages yet", size: 12, weight: .regular, color: .secondaryLabelColor)
          let h = ceil(empty.intrinsicContentSize.height)
          empty.frame = CGRect(x: 4 + 10 - 2, y: cy + 10, width: cardWidth - 28, height: h)
          card.addSubview(empty)
          cy += 10 + h + 10
        }
        cy += 4
        card.frame = CGRect(x: cardX, y: top, width: cardWidth, height: cy)
        y = top + cy
      }
    }
    y += 6
    contentHeight = y
    content.frame = CGRect(x: 0, y: 0, width: width, height: y)
    invalidateIntrinsicContentSize()
    needsLayout = true
    sizeChanged?()
    // Rows made again under a still pointer: the hover is read again once they're in place.
    hover.syncSoon()
  }

  private func addRow(_ tab: BrowserTab, indent: Int, pinned: Bool, x: CGFloat, width: CGFloat, y: CGFloat, in host: NSView? = nil) -> CGFloat {
    let row = PageRow(app: app, tab: tab, pinned: pinned) { [weak self] in self?.done() }
    row.owner = self
    // Made again for the hovered page: it keeps the hover.
    if hover.current == tab.id { row.setHover(true) }
    pageRows.append(row)
    ViewAnchors.tag(row, "strip.allPages.row.\(tab.id.uuidString)")
    // The column's indent at this Text size (`RowSize.subIndent`: 30 at Default, 32 at Largest), so a subpage's favicon
    // is as far in from its parent's as in the column and its dots stand under the parent's favicon (a
    // fixed 30 beside a fixed 15 pt favicon).
    let inset = CGFloat(indent) * RowSize.subIndent
    row.frame = CGRect(x: x + inset, y: y, width: width - inset, height: 32)
    (host ?? content).addSubview(row)
    // A subpage's dots in the slot before its row, as the column's (2026-12-07): the row's too, picked up and opened
    // by them and lit under the pointer on them.
    row.subpage = indent > 0
    (host ?? content).addSubview(row.subDots)
    row.subDots.row = row
    row.subDots.pointer = { [weak row] in row?.readHover() }
    row.layDots()
    return y + 32
  }

  static func label(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> Label {
    let label = Label(labelWithString: text)
    DewType.track(label, size, weight: weight)
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    return label
  }

  override var intrinsicContentSize: NSSize { NSSize(width: 300, height: min(480, contentHeight)) }
  override var fittingSize: NSSize { intrinsicContentSize }

  override func layout() {
    super.layout()
    scroll.frame = bounds
  }

  final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }

  /// A folder's pages' card: primary at 4 %, r14.
  final class Card: NSView {
    private let app: AppState
    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 14
      layer?.cornerCurve = .continuous
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = NSColor.labelColor.opacity(0.04).cgColor(in: effectiveAppearance) }
  }

  /// A folder's or divider's icon (`StripSymbol`): its emoji, or its SF Symbol (13 pt medium, in `tint` or secondary), or
  /// `fallback`, in a 16 pt box.
  final class Symbol: NSView {
    private let icon: String?
    private let fallback: String
    private let tint: NSColor?
    private let glyph = StillLayer()
    private let emoji = Label(labelWithString: "")
    init(icon: String?, fallback: String, tint: NSColor?) {
      self.icon = icon
      self.fallback = fallback
      self.tint = tint
      super.init(frame: CGRect(x: 0, y: 0, width: 16, height: 16))
      wantsLayer = true
      layer?.addSublayer(glyph)
      DewType.track(emoji, 13)
      emoji.alignment = .center
      addSubview(emoji)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }
    override func layout() {
      super.layout()
      if let icon, StripPill.isEmoji(icon) {
        glyph.isHidden = true
        emoji.isHidden = false
        emoji.stringValue = icon
        let h = ceil(emoji.intrinsicContentSize.height)
        emoji.frame = CGRect(x: -2, y: ((bounds.height - h) / 2).rounded(), width: bounds.width + 4, height: h)
        return
      }
      emoji.isHidden = true
      let name = icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil ? nil : $0 } ?? fallback
      let scale = window?.backingScaleFactor ?? 2
      guard let rendered = SymbolImages.image(name, pointSize: 13, weight: .medium, color: tint ?? .secondaryLabelColor,
                                             appearance: effectiveAppearance, scale: scale) else { glyph.isHidden = true; return }
      glyph.isHidden = false
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      glyph.frame = CGRect(origin: rendered.origin(centeredIn: bounds, scale: scale), size: rendered.size)
      rendered.apply(to: glyph)
      CATransaction.commit()
    }
  }

  /// A folder's name over its card: its icon in the accent (as its pill and the sidebar's row show it), then its name
  /// (13 pt, regular as a page's), 10 pt in, 30 tall.
  /// Dragged 10 pt, it's the folder picked up with its pages, as its pill and the column's folder row are.
  final class FolderHeader: NSView {
    private let symbol: Symbol
    private let name: Label
    /// The folder it names, and the drag its press starts (`StripGroupPress`).
    weak var folder: PageFolder?
    weak var press: StripGroupPress?
    init(app: AppState, icon: String?, name: String) {
      symbol = Symbol(icon: icon, fallback: PageFolder.defaultSymbol, tint: app.palette.accent)
      self.name = StripPagesList.label(name, size: 13, weight: .regular, color: .labelColor)
      super.init(frame: .zero)
      addSubview(symbol)
      addSubview(self.name)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func layout() {
      super.layout()
      symbol.frame = CGRect(x: 10, y: ((bounds.height - 16) / 2).rounded(), width: 16, height: 16)
      let h = ceil(name.intrinsicContentSize.height)
      name.frame = CGRect(x: symbol.frame.maxX + 8 - 2, y: ((bounds.height - h) / 2).rounded(), width: max(0, bounds.width - 44) + 4, height: h)
    }

    /// Its press is its own, not its label's or icon's.
    override func hitTest(_ point: NSPoint) -> NSView? {
      guard !isHidden, folder != nil, let superview else { return nil }
      return bounds.contains(convert(point, from: superview)) ? self : nil
    }
    override var mouseDownCanMoveWindow: Bool { false }
    /// The press that makes the window key drags it too, as the column's folder row (`FolderRowView`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
      press?.accepted(event, in: window)
      return true
    }
    // Pointer action: strip-list-row-drag
    override func mouseDown(with event: NSEvent) { press?.down(event) }
    // Pointer action: strip-list-row-drag
    override func mouseDragged(with event: NSEvent) {
      guard let folder else { return }
      _ = press?.dragged(event, from: self, carrying: .folder(folder))
    }
    // Pointer action: strip-list-row-drag
    override func mouseUp(with event: NSEvent) {
      guard let folder else { return }
      _ = press?.up(event, carrying: .folder(folder))
    }
  }

  /// A divider's heading in a folder's drop-down (`StripDividerHeader`): its icon and name, then the list's dashes (2 pt
  /// round, 4 on, 6 off), in the accent, 24 tall.
  /// Dragged 10 pt, it's the divider picked up with its pages, as the column's divider row is (`DividerRow`): never
  /// from the press that made the window key, and not one without pages.
  final class DividerHeader: NSView {
    private let app: AppState
    private let symbol: Symbol
    private let name: Label?
    private let dashes = StillShapeLayer()
    /// The divider it names, and the drag its press starts (`StripGroupPress`).
    private(set) weak var divider: PageDivider?
    weak var press: StripGroupPress?
    /// In a folder's drawer: where a drop under it, closed, lands (`FolderDropIn`, as the column's closed divider row
    /// takes one): its icon is where the carried pill goes, and bounces as the heading glows once (2026-12-06).
    private var dropIn: DropIn?
    private var landings: StateObservation?

    func takesLandings() {
      guard dropIn == nil, let divider, let layer else { return }
      let dropIn = DropIn()
      // (The dashes under the icon and the name, the glow under the dashes.)
      layer.insertSublayer(dashes, at: 0)
      dropIn.install(icon: symbol, glowBelow: dashes, in: layer)
      dropIn.show(divider.id)
      self.dropIn = dropIn
      let id = divider.id
      landings = StateObservation(value: { [weak self] in self.map { FolderDropIn.landings(of: id, $0.app) } ?? 0 },
                                  changed: { [weak self] _ in
        self?.needsLayout = true
        self?.layoutSubtreeIfNeeded()
      })
    }
    init(app: AppState, divider: PageDivider) {
      self.app = app
      self.divider = divider
      symbol = Symbol(icon: divider.icon, fallback: PageDivider.defaultSymbol, tint: app.palette.accent)
      name = divider.name.isEmpty ? nil : StripPagesList.label(divider.name, size: 11, weight: .semibold, color: app.palette.accent)
      super.init(frame: .zero)
      wantsLayer = true
      addSubview(symbol)
      if let name { addSubview(name) }
      dashes.fillColor = nil
      dashes.lineWidth = 2
      dashes.lineCap = .round
      dashes.lineDashPattern = [4, 6]
      layer?.addSublayer(dashes)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }
    override func layout() {
      super.layout()
      symbol.frame = CGRect(x: 10, y: ((bounds.height - 16) / 2).rounded(), width: 16, height: 16)
      var x = symbol.frame.maxX + 6
      if let name {
        let size = name.intrinsicContentSize
        let w = min(ceil(size.width), max(0, bounds.width - x - 40))
        name.frame = CGRect(x: x - 2, y: ((bounds.height - ceil(size.height)) / 2).rounded(), width: w, height: ceil(size.height))
        x += w - 4 + 6
      }
      let end = bounds.width - 10
      let path = CGMutablePath()
      path.move(to: CGPoint(x: x, y: bounds.midY))
      path.addLine(to: CGPoint(x: max(x, end), y: bounds.midY))
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      dashes.frame = bounds
      dashes.path = path
      dashes.strokeColor = app.palette.accent.opacity(0.5).cgColor(in: effectiveAppearance)
      CATransaction.commit()
      if let dropIn, let divider, let bounce = symbol.layer {
        dropIn.update(landings: FolderDropIn.landings(of: divider.id, app), bounce: bounce,
                      pill: Shapes.continuous(bounds, radius: Metrics.tabRowCornerRadius), in: bounds, color: app.palette.accent,
                      appearance: effectiveAppearance)
      }
    }

    /// Its press is its own, not its label's or icon's.
    override func hitTest(_ point: NSPoint) -> NSView? {
      guard !isHidden, press != nil, let superview else { return nil }
      return bounds.contains(convert(point, from: superview)) ? self : nil
    }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
      press?.accepted(event, in: window)
      return true
    }
    // Pointer action: strip-pill-drag
    override func mouseDown(with event: NSEvent) { press?.down(event) }
    // Pointer action: strip-pill-drag
    override func mouseDragged(with event: NSEvent) {
      guard let divider else { return }
      _ = press?.dragged(event, from: self, carrying: .divider(divider))
    }
    // Pointer action: strip-pill-drag
    override func mouseUp(with event: NSEvent) {
      guard let divider else { return }
      _ = press?.up(event, carrying: .divider(divider))
    }
  }

  /// One page in a list (`StripPageRow`): its icon (the column's favicon at this Text size, 15 pt at Default) and title
  /// (13 pt), a pin for a pinned page, 32 tall, r8: lit while it's shown, the hover tint hovered. A click goes to it.
  final class PageRow: NSView {
    private let app: AppState
    private let tab: BrowserTab
    private let pinned: Bool
    private let done: () -> Void
    private let fill = StillLayer()
    /// As the list's row and the drawer's (`TabRow`, `StripDrawerRow`): the shown or hovered row raised (the emboss and a
    /// key's bottom; pressed, flat).
    private let emboss = Emboss()
    private let keyEdge = KeyEdge()
    private let favicon: Favicon
    private let title: Label
    private let pin = StillLayer()
    /// A pair: the side page in the same row, as the strip's pill and the column's row show it (two tiles, `PairTile`):
    /// each half its own page, the half in front in its accent at 25 %.
    private var side: BrowserTab?
    private let sideFavicon: Favicon
    private let sideTitle: Label
    private let mainTile = StillLayer()
    private let sideTile = StillLayer()
    private var sideLit = false
    private var pressedSide = false
    private var activating = StripActivatingPress()
    /// The row's own page (a pair's main page): its right half is the side page's.
    var mainPage: BrowserTab { tab }
    /// A pair's side page.
    var sidePage: BrowserTab? { side }
    /// Carried and still at its place: the whole row at half strength, or, a pair's side page lifted alone, that half
    /// only (the whole row dimmed, its main page with it, though that page stays where it is).
    enum CarriedLook { case none, row, sideHalf }
    var carriedLook: CarriedLook = .none {
      didSet {
        guard carriedLook != oldValue else { return }
        alphaValue = carriedLook == .row ? 0.5 : 1
        let half: CGFloat = carriedLook == .sideHalf ? 0.5 : 1
        sideFavicon.alphaValue = half
        sideTitle.alphaValue = half
        sideTile.opacity = Float(half)
      }
    }
    /// Carried and still at its own place (`StripPagesList.showPlace`): moved along the row by its depth there, one indent
    /// in as a subpage, out as a page of its own or out of its folder. 0: where the list laid it.
    var placeShift: CGFloat = 0 { didSet { if placeShift != oldValue { applyPlace() } } }
    /// And down its folder's card to the folder's end as it leaves the folder by the gutter (`StripPagesList.showExit`).
    var placeDrop: CGFloat = 0 { didSet { if placeDrop != oldValue { applyPlace() } } }
    /// And as far past its own far end as a loose row reaches (the card's padding), out of the folder.
    var placeGrow: CGFloat = 0 { didSet { if placeGrow != oldValue { applyPlace() } } }
    private func applyPlace() {
      let laid = laidFrame ?? frame
      laidFrame = placeShift == 0 && placeDrop == 0 && placeGrow == 0 ? nil : laid
      LayerMotion.set(self, frame: CGRect(x: laid.minX + placeShift, y: laid.minY + placeDrop, width: laid.width - placeShift + placeGrow, height: laid.height),
                      animation: AnimationPolicy.app(.fastSnap))
    }
    private var laidFrame: CGRect?
    /// Where the list laid it (in its superview), whatever its place shows.
    var homeFrame: CGRect { laidFrame ?? frame }
    /// The row is a subpage's: the column's dots stand in the slot before it (`StripSubpageDots`; the list adds them
    /// beside the row, `StripPagesList.addRow`).
    var subpage = false
    let subDots = StripSubpageDots()
    override var frame: NSRect { didSet { if frame != oldValue { layDots() } } }
    override var alphaValue: CGFloat { didSet { subDots.alphaValue = alphaValue } }
    /// The dots where the row is now. Carried at its own place the row shows the depth the pointer says (`placeShift`):
    /// dots as a subpage, none as a page of its own or out of its folder (`placeGrow`).
    func layDots() {
      let sub = placeGrow == 0 && (subpage ? placeShift >= 0 : placeShift > 0)
      subDots.isHidden = !sub
      if sub { subDots.frame = StripSubpageDots.slot(before: frame) }
    }
    /// The press that makes the window key presses the row too, and drags it, as the column's page row; a pair's side
    /// half starts no drag from it (`StripPagesList.pressDragged`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
      activating.accepted(event, in: window)
      return true
    }
    private var tracking: NSTrackingArea?
    private var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
    private var pressed = false
    private var observation: StateObservation?
    private var isShown = false
    /// The active row of the list, as the column tells it (`BrowserTab.isActiveInTabList`): its dots' look.
    private var isActive = false

    init(app: AppState, tab: BrowserTab, pinned: Bool, done: @escaping () -> Void) {
      self.app = app
      self.tab = tab
      self.pinned = pinned
      self.done = done
      favicon = Favicon(app: app)
      sideFavicon = Favicon(app: app)
      title = StripPagesList.label(tab.titleForTabRow, size: 13, weight: .regular, color: .labelColor)
      sideTitle = StripPagesList.label("", size: 13, weight: .regular, color: .labelColor)
      super.init(frame: .zero)
      wantsLayer = true
      fill.cornerRadius = Metrics.tabRowCornerRadius
      fill.cornerCurve = .continuous
      layer?.addSublayer(emboss.shadow)
      layer?.addSublayer(keyEdge.side)
      layer?.addSublayer(fill)
      layer?.addSublayer(keyEdge.foot)
      layer?.addSublayer(emboss.light)
      for tile in [mainTile, sideTile] {
        tile.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "frame": NSNull()]
        tile.cornerCurve = .continuous
        tile.cornerRadius = Metrics.tabRowCornerRadius - 3
        tile.isHidden = true
        layer?.addSublayer(tile)
      }
      favicon.tab = tab
      favicon.size = 15
      sideFavicon.size = 15
      addSubview(favicon)
      addSubview(title)
      addSubview(sideFavicon)
      addSubview(sideTitle)
      layer?.addSublayer(pin)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel(tab.titleForTabRow)
      Pointer.button(self) { true }
      observation = StateObservation(read: { [weak self] in
        guard let self else { return }
        _ = self.tab.titleForTabRow
        _ = self.tab.workspace?.primaryTab?.id
        _ = self.tab.workspace?.secondaryTab?.id
        _ = self.app.palette.accent
        _ = self.tab.workspace.flatMap { ws in self.tab.displayInSideView ? nil : ws.attachedSide(of: self.tab) }?.titleForTabRow
        _ = self.tab.workspace?.liveState.focusedOn
        _ = self.app.splitScreenShowsSideTab
        _ = self.app.activeFavorite?.id
      }, changed: { [weak self] _ in self?.sync() })
      sync()
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    /// Its press is its own, not its label's or icon's.
    override func hitTest(_ point: NSPoint) -> NSView? {
      guard !isHidden, let superview else { return nil }
      return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    private func sync() {
      let ws = tab.workspace
      side = tab.displayInSideView ? nil : ws?.attachedSide(of: tab)
      isShown = ws?.primaryTab === tab || ws?.secondaryTab === tab || (side.map { ws?.secondaryTab === $0 } ?? false)
      // The dots are the active row's only in the pane that has the keyboard, as the column's (2026-12-07).
      isActive = tab.isActiveInTabList(favoriteOpen: app.activeFavorite != nil)
      sideLit = side.map { ws?.secondaryTab === $0 && app.splitScreenShowsSideTab && ws?.liveState.focusedOn == .secondary } ?? false
      title.stringValue = tab.titleForTabRow
      sideTitle.stringValue = side?.titleForTabRow ?? ""
      sideFavicon.tab = side
      setAccessibilityLabel(side.map { "\(tab.titleForTabRow) and \($0.titleForTabRow)" } ?? tab.titleForTabRow)
      needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      fill.frame = bounds
      let color: NSColor = isShown ? StripColors.selected(app) : hovering ? StripColors.hover(app) : .clear
      fill.backgroundColor = color.cgColor(in: appearance)
      let raised = (isShown || hovering) && !pressed
      let dark = ColorMath.isDark(appearance)
      let scale = window?.backingScaleFactor ?? 2
      keyEdge.update(rect: bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: dark, isOn: raised, scale: scale, darkFoot: true)
      emboss.update(rect: bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: dark, isOn: raised, scale: scale)
      let paired = side != nil
      mainTile.isHidden = !paired
      sideTile.isHidden = !paired
      let mid = (bounds.width / 2).rounded()
      if paired {
        let inset: CGFloat = 3, gap: CGFloat = 4
        mainTile.frame = CGRect(x: inset, y: inset, width: max(0, mid - gap / 2 - inset), height: bounds.height - 2 * inset)
        sideTile.frame = CGRect(x: mid + gap / 2, y: inset, width: max(0, bounds.width - inset - mid - gap / 2), height: bounds.height - 2 * inset)
        let faint = NSColor.labelColor.opacity(0.06)
        mainTile.backgroundColor = (isShown && !sideLit ? app.palette.accent.opacity(0.25) : faint).cgColor(in: appearance)
        sideTile.backgroundColor = (isShown && sideLit ? app.palette.accentAlt.opacity(0.25) : faint).cgColor(in: appearance)
      }
      var trailing = (paired ? mid - 2 : bounds.width) - 10
      pin.isHidden = !pinned
      if pinned {
        let scale = window?.backingScaleFactor ?? 2
        if let rendered = SymbolImages.image("dew.pin.fill", pointSize: 10, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
          let box = CGRect(x: trailing - rendered.size.width, y: 0, width: rendered.size.width, height: bounds.height)
          pin.frame = CGRect(origin: rendered.origin(centeredIn: box, scale: scale), size: rendered.size)
          rendered.apply(to: pin)
          trailing = box.minX - 9
        }
      }
      // Icon, title, then the pin at the end, 9 apart.
      trailing -= 9
      CATransaction.commit()
      subDots.show(active: isActive, hovered: hovering, accent: tab.displayInSideView ? app.palette.accentAlt : app.palette.accent)
      let iconSide = RowSize.favicon
      favicon.size = iconSide
      sideFavicon.size = iconSide
      favicon.frame = CGRect(x: 10, y: ((bounds.height - iconSide) / 2).rounded(), width: iconSide, height: iconSide)
      let x = favicon.frame.maxX + 9
      let h = ceil(title.intrinsicContentSize.height)
      title.frame = CGRect(x: x - 2, y: ((bounds.height - h) / 2).rounded(), width: max(0, trailing - x) + 4, height: h)
      sideFavicon.isHidden = !paired
      sideTitle.isHidden = !paired
      if paired {
        sideFavicon.frame = CGRect(x: mid + 2 + 8, y: ((bounds.height - iconSide) / 2).rounded(), width: iconSide, height: iconSide)
        let sx = sideFavicon.frame.maxX + 9
        sideTitle.frame = CGRect(x: sx - 2, y: ((bounds.height - h) / 2).rounded(), width: max(0, bounds.width - 10 - sx) + 4, height: h)
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    /// Lit from the list's hit test (`StripPagesList.hover`).
    func setHover(_ on: Bool) { hovering = on }
    /// The pointer came onto the row, its dots (`StripSubpageDots.pointer`: on them it's on the row), or off them: in its
    /// list, the list reads the hover for every row from the pointer; else the row reads its own.
    func readHover() {
      if let owner { owner.syncHover() } else { hovering = StripPointer.isOver(self, hit: StripPointer.hit(in: window)) }
    }

    // Pointer action: none — the hover look (only if the pointer really is on it: an enter can come late, after a scroll)
    override func mouseEntered(with event: NSEvent) { readHover() }
    // Pointer action: none — the hover look (off the row it may still be on its dots, whose hit test is the row's)
    override func mouseExited(with event: NSEvent) {
      if let owner { owner.syncHover() } else { hovering = subpage && StripPointer.isOver(self, hit: StripPointer.hit(in: window)) }
    }
    /// The list it's in: a press moved far enough drags its page (`StripPagesList.pressDragged`).
    weak var owner: StripPagesList?

    // Pointer action: strip-list-row-drag
    override func mouseDown(with event: NSEvent) {
      pressed = true
      activating.down(event)
      // A pair's right half is its side page's.
      pressedSide = side != nil && convert(event.locationInWindow, from: nil).x > bounds.midX
      owner?.pressDown(self, page: pressedSide ? side ?? tab : tab, event, activating: activating.isActivating)
      needsLayout = true
    }
    // Pointer action: strip-list-row-drag
    override func mouseDragged(with event: NSEvent) {
      if owner?.pressDragged(self, event) == true, pressed {
        pressed = false
        needsLayout = true
      }
    }
    // Pointer action: strip-pill-open, strip-list-row-drag
    override func mouseUp(with event: NSEvent) {
      if owner?.pressUp(self, event) == true { return }
      guard pressed else { return }
      pressed = false
      needsLayout = true
      // (Let go on its dots it's still on the row, as on the column's.)
      let at = convert(event.locationInWindow, from: nil)
      guard bounds.contains(at) || (!subDots.isHidden && superview.map { subDots.frame.contains(convert(at, to: $0)) } == true) else { return }
      go(pressedSide ? side ?? tab : tab)
    }
    override func accessibilityPerformPress() -> Bool { go(tab); return true }

    private func go(_ page: BrowserTab) {
      app.actions.goToTab(page)
      done()
    }
  }
}
