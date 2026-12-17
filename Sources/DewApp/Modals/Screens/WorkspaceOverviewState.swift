import AppKit
import DewCore
import Observation
import QuartzCore

/// The Workspaces sheet's own state (`WorkspaceOverviewModalView`): its search, where the keys are, and the page
/// being dragged. None of it is the sidebar's, and nothing in the model changes
/// before a page is dropped.
@MainActor
@Observable
final class WorkspaceOverviewState {
  let app: AppState
  let modals: ModalCenter

  var query = "" { didSet { if query != oldValue { queryChanged() } } }
  /// The card the keys are on: its workspace's id.
  private(set) var highlight: UUID? { didSet { if highlight != oldValue { syncRaised() } } }
  /// The page selected during a search: by the keys, or by the pointer moving onto a matching row (`hoverPage`).
  private(set) var highlightedPage: UUID? {
    didSet {
      guard highlightedPage != oldValue else { return }
      if let oldValue { pageFlags[oldValue]?.highlighted = false }
      if let highlightedPage { pageFlags[highlightedPage]?.highlighted = true }
    }
  }
  /// The pointer put the highlight where it is (`hoverPage`): the row is already under it, so neither the strip nor the
  /// card scrolls to it (a scroll would slide another row under the pointer). A key clears it.
  @ObservationIgnored private(set) var highlightByPointer = false
  /// A matching row's highlight, one object a page, so the highlight moving re-evaluates the two rows it moved between,
  /// not every matching row (the pointer moves it as it crosses the rows).
  @Observable final class PageFlag {
    var highlighted = false
  }
  @ObservationIgnored private var pageFlags: [UUID: PageFlag] = [:]
  /// The highlight's last move came from the search's results changing (typing, a clear), not from a key: the strip
  /// brings its card in at once, as the cards themselves change at once (`WorkspaceOverviewModalView.strip`).
  @ObservationIgnored private(set) var highlightMovedBySearch = false
  /// The last card the pointer moved on, until a key moves the highlight (the pointer may stay on it), the strip slides
  /// cards under a still pointer, or the card leaves the strip. The pointer leaving it keeps it: crossing the gap to
  /// the next card, or going off the strip, doesn't drop the raise back to this window's own card, and a click or ↩
  /// goes where it shows.
  private var hoveredCard: UUID? { didSet { if hoveredCard != oldValue { syncRaised() } } }
  /// The card pointed at, while no page is dragged. It takes precedence when Return is opening a workspace.
  var pointedCard: UUID? { dragging == nil ? hoveredCard : nil }
  /// Where the pointer was when the cards last changed under it (the sheet opening, a key, typing): a hover only counts
  /// once it has moved from there, so cards sliding under a resting pointer don't take ↩ from the keys or the search
  /// (`RestingPointer`, as the command bar's and the list modals' rows).
  @ObservationIgnored private var restingPointer = RestingPointer()

  struct Dragging: Equatable {
    let tabID: UUID
    let sourceID: UUID?
    let title: String
    /// Subpages going with it.
    let subpages: Int
  }

  /// The page being dragged (from its first move to its release).
  private(set) var dragging: Dragging? { didSet { if (dragging == nil) != (oldValue == nil) { syncRaised() } } }
  /// The card it would land on, when it may.
  private(set) var dropTarget: UUID?
  /// Where it is (the floating page follows it; only that reads it).
  private(set) var dragLocation: CGPoint = .zero
  /// The strip's next card to bring in under a page held on its edge (`token` makes each step a new value).
  struct ScrollStep: Equatable {
    let card: UUID
    let towardEnd: Bool
    let token: Int
  }
  private(set) var scrollStep: ScrollStep?

  /// The strip's frame and the sheet's, in the modal layer's hosting view (top-left origin), where the drag's pointer
  /// is read too.
  @ObservationIgnored var stripFrame: CGRect = .zero
  @ObservationIgnored var sheetFrame: CGRect = .zero
  /// A card's two flags, one object a card, so a card changing re-evaluates that card alone (a set read by every card
  /// would re-evaluate them all): `near`, it is wanted (in view, or one card behind or two ahead): it shows its name
  /// and page count; `on`, it draws its pages (kept until the sheet closes).
  @Observable final class DrawFlag {
    var near = false
    var on = false
    /// The raised card (`raisedCard`), and the one under the pointer: set on the cards whose look changes only, so the
    /// pointer crossing the strip re-evaluates two cards, not every card (each read the pointer's card before).
    var raised = false
    var pointed = false
    /// The opening's fan (`WorkspaceOverviewFan`): how far the card is from its place along the strip, and its depth
    /// among the cards (a nearer card over a farther one, all under this window's); 0 outside it. No fade: a card coming
    /// out half see-through would show the names of the cards under it.
    var fanOffset: CGFloat = 0
    var fanDepth: Double = 0
  }
  @ObservationIgnored private var drawFlags: [UUID: DrawFlag] = [:]
  /// This window's workspace as the sheet opened.
  @ObservationIgnored private var openedOn: UUID?

  /// `id`'s card's flags (made on first ask). Their first values are read without observing (the macro's storage, the
  /// window's card as the sheet opened): the first ask is in a card's body, or the sheet's as it makes this state, and
  /// reading `fanning` or the pointer's card there had every card made again when the fan ended or the pointer first
  /// moved.
  func drawFlag(_ id: UUID) -> DrawFlag {
    if let flag = drawFlags[id] { return flag }
    let flag = DrawFlag()
    let pointed = _dragging == nil ? _hoveredCard : nil
    flag.raised = id == ((pointed ?? _highlight) ?? openedOn)
    flag.pointed = id == pointed
    if fanning, let slide = fanSlides[id] {
      flag.fanOffset = slide.dx
      flag.fanDepth = -Double(slide.ring)
    }
    drawFlags[id] = flag
    return flag
  }

  /// `id`'s row's highlight flag (made on first ask; its first value read without observing, as `drawFlag`'s).
  func pageFlag(_ id: UUID) -> PageFlag {
    if let flag = pageFlags[id] { return flag }
    let flag = PageFlag()
    flag.highlighted = id == _highlightedPage
    pageFlags[id] = flag
    return flag
  }

  /// The one card raised: the last one pointed at, else the keys' card, else this window's own.
  var raisedCard: UUID? { (pointedCard ?? highlight) ?? current?.id }

  private func syncRaised() {
    let raised = raisedCard, pointed = pointedCard
    for (id, flag) in drawFlags {
      if flag.raised != (id == raised) { flag.raised = id == raised }
      if flag.pointed != (id == pointed) { flag.pointed = id == pointed }
    }
  }

  /// The opening's fan (`WorkspaceOverviewFan`): the sheet's first frame shows the other cards
  /// in view right under this window's card; once that frame is on screen they slide out to their places. They're the
  /// real cards (their names and page counts, built in that first frame anyway), so nothing is swapped when it ends.
  /// No card draws its pages meanwhile, so the main thread has only the slide to do.
  @ObservationIgnored private(set) var fanning = false
  @ObservationIgnored private var fanSlides: [UUID: WorkspaceOverview.FanSlide] = [:]
  /// The slide has started (`startFan`).
  @ObservationIgnored private var fanStarted = false
  @ObservationIgnored private var fanMonitor: Any?
  @ObservationIgnored private var fanObserver: CFRunLoopObserver?
  /// When the slide started and when the fan ended, for the speed test.
  @ObservationIgnored private(set) var fanStartedAt: TimeInterval?
  @ObservationIgnored private(set) var fanEnded: TimeInterval?
  /// How many cards' pages glided in this showing (`WorkspaceOverviewCardView`), for the speed test.
  @ObservationIgnored var rowGlides = 0

  /// Whether `id`'s card's pages glide in as it draws them (`WorkspaceOverviewFan`): not this window's card (its pages
  /// are in the sheet's first frame), not while the strip moves under a still pointer (a card filled mid-scroll shows its
  /// rows at once: a glide per card passing by would share the scroll's frames), and only with motion on. Read without
  /// observing (the macro's storage), so the hold turning on and off makes no card again.
  func glidesRows(_ id: UUID) -> Bool {
    id != openedOn && !_pointerHeld && WorkspaceOverviewFan.isOn
  }

  /// The sheet opens with the fan for these cards: in its first frame they're under this window's card. Only this
  /// state's own fields: what runs or listens starts with the sheet's first frame (`armFan`). Started here, each state
  /// made and dropped mid-scroll listened for 350 ms and laid the sheet out again for every scroll event: two thirds of
  /// the main thread while the strip scrolled (wso-speed profile, 2026-11-16).
  private func prepareFan(_ slides: [UUID: WorkspaceOverview.FanSlide]) {
    guard !slides.isEmpty else { return }
    fanSlides = slides
    fanning = true
  }

  /// The sheet's first frame is being laid out: the slide starts at the display's first frame after it is committed,
  /// not in this pass, so the first frame on screen shows the slide's start (it timed from the layout, and the frame
  /// reached the screen with the slide mostly over). A key, click or scroll while it runs puts the cards in their places
  /// at once, and is then handled as usual: where a moving card takes a click isn't sure, and a search, the keys'
  /// card or a scroll would move the strip under the slide.
  private func armFan() {
    guard fanning, fanMonitor == nil else { return }
    // Pointer action: none — puts the sliding cards in their places; the click, key or scroll then goes on
    fanMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) {
      [weak self] event in
      MainActor.assumeIsolated {
        guard let self, self.fanning else { return }
        self.endFan()
        // Laid out in their places before a click goes on, so it lands on them (a key needs no layout first: Esc
        // closes at once).
        if event.type != .keyDown { self.app.commandSystem?.modalHostingView?.layoutSubtreeIfNeeded() }
      }
      return event
    }
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    guard let observer = CFRunLoopObserverCreateWithHandler(nil, activities, false, 2_000_002, { [weak self] _, _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.fanObserver = nil
        guard let view = self.app.commandSystem?.modalHostingView, view.window != nil else {
          // Not from inside this callout either (`NextFrame`).
          return NextFrame.afterCallout { [weak self] in self?.startFan() }
        }
        let pacer = NextFrame()
        self.fanPacer = pacer
        pacer.run(on: view) { [weak self] in self?.startFan() }
      }
    }) else { return startFan() }
    fanObserver = observer
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  @ObservationIgnored private var fanPacer: NextFrame?
  /// Where a card cut short mid-slide is set (`endFan`): its place, give or take a thousandth of a point.
  private static let fanCutShort: CGFloat = 0.001

  /// Each card slides out from under this window's card to its place, a ring of cards after the one inside it, the
  /// further ones over longer (`WorkspaceOverview.fan`); the sheet's cards move on Core Animation
  /// (`CardView.applyFan`), on a main thread with nothing else to do.
  private func startFan() {
    guard fanning, !fanStarted else { return }
    fanStarted = true
    fanStartedAt = ProcessInfo.processInfo.systemUptime
    // At the app's length (`Motion`), as every animation of the sheet.
    let length = Motion.duration(WorkspaceOverview.fanLength(Array(fanSlides.values)))
    WorkspaceOverviewFan.lastScheduled = []
    for (id, slide) in fanSlides {
      guard let flag = drawFlags[id] else { continue }
      let duration = Motion.duration(slide.duration), delay = Motion.duration(slide.delay)
      WorkspaceOverviewFan.lastScheduled.append((duration, delay))
      // To its place on the slide's curve (`slideOut`): the last to land ends the fan.
      slideOut(flag, duration: duration, delay: delay, endsFan: delay + duration >= length - 1e-9)
    }
    // However the slide goes (a window not drawn: off screen, a hidden desktop), it ends by then.
    DispatchQueue.main.asyncAfter(deadline: .now() + length + 0.1) { [weak self] in self?.endFan(finished: true) }
  }

  /// The fan is over, or cut short: every card is in its place, drawn at its usual depth, and the cards wanted draw
  /// their pages again. Cut short mid-slide, each card is set a hair off its place without animation: setting 0 again
  /// changes nothing (it's already the slide's end), so the slide would go on; a change without animation stops it
  /// where the card lands.
  func endFan(finished: Bool = false) {
    if let fanMonitor { NSEvent.removeMonitor(fanMonitor) }
    fanMonitor = nil
    if let fanObserver { CFRunLoopObserverInvalidate(fanObserver) }
    fanObserver = nil
    fanPacer?.cancel()
    guard fanning else { return }
    fanning = false
    fanEnded = ProcessInfo.processInfo.systemUptime
    withoutFanAnimation {
      for id in fanSlides.keys {
        guard let flag = drawFlags[id] else { continue }
        if !fanStarted {
          flag.fanOffset = 0
        } else if !finished {
          flag.fanOffset = Self.fanCutShort
        }
        flag.fanDepth = 0
      }
    }
    if drawing, nextCard() != nil { armDrawObserver() }
  }

  /// The cards the strip shows, in its order (a search hides some), and how it's laid out.
  @ObservationIgnored private var stripOrder: [UUID] = []
  @ObservationIgnored private var stripWidth: CGFloat = 0
  @ObservationIgnored private var stripOffset: CGFloat = 0
  @ObservationIgnored private var towardEnd = true
  /// The cards wanted now: in view, one behind, two ahead in the strip's direction of travel.
  @ObservationIgnored private var demand = WorkspaceOverview.StripDemand(inView: [], ahead: [], behind: [])
  /// The one-shot run-loop observer that draws the next card after the frame's Core Animation commit.
  @ObservationIgnored private var drawObserver: CFRunLoopObserver?
  /// Each card's own view (`WorkspaceOverviewCardProbe`): where a card is, is read from it when asked.
  @ObservationIgnored private var cardViews: [UUID: WeakView] = [:]

  private final class WeakView {
    weak var view: NSView?
    init(_ view: NSView) { self.view = view }
  }

  func setCardView(_ view: NSView, for id: UUID) {
    // A probe out of the window (one a card's earlier look left behind) never replaces one in it.
    if view.window == nil, let current = cardViews[id]?.view, current !== view, current.window != nil { return }
    cardViews[id] = WeakView(view)
  }

  /// The cards' frames now, in the hosting view: read from the cards' views, so they are right wherever the strip has
  /// scrolled to under a held page (frames reported as the layout changes came late, or not at all, for a card the
  /// strip brought in).
  var cardFrames: [UUID: CGRect] {
    guard let host = app.commandSystem?.modalHostingView else { return [:] }
    var frames: [UUID: CGRect] = [:]
    for (id, box) in cardViews {
      guard let view = box.view, view.window != nil else { continue }
      frames[id] = view.convert(view.bounds, to: host)
    }
    return frames
  }
  /// The highlighted result's place among the choices, for the search field's keys: the field writes one more for ⇥ and
  /// anything else for ⇧⇥ (`fieldHighlight`), so only its changes count. A pointer pick leaves it as it was.
  @ObservationIgnored private(set) var highlightIndex = 0
  /// The field's ↑ / ↓ just moved the highlight (its ⇥ / ⇧⇥ come through the same binding).
  @ObservationIgnored private var movedByArrow = false
  @ObservationIgnored private var edgeScroll: Task<Void, Never>?
  @ObservationIgnored private var dragMonitor: Any?

  /// The sheet showing now, for the UI scenarios (`wsoverviewdrag` holds a page over a card).
  static weak var shown: WorkspaceOverviewState?

  /// The cards that have drawn their pages (or their placeholder) this showing, for the speed test (`wso-speed`): a
  /// card the strip shows that isn't in it is seen empty.
  @ObservationIgnored var rowsShown: Set<UUID> = []

  /// How often the card under the pointer changed (the speed test counts them while the strip moves).
  @ObservationIgnored var hoverChanges = 0

  /// The cards the strip shows now (any part of them).
  func cardsInView() -> [UUID] {
    let strip = stripFrame
    guard strip.width > 0 else { return [] }
    return cardFrames.filter { $0.value.maxX > strip.minX + 1 && $0.value.minX < strip.maxX - 1 }.map(\.key)
  }

  init(app: AppState, modals: ModalCenter, fan: [UUID: WorkspaceOverview.FanSlide] = [:]) {
    self.app = app
    self.modals = modals
    restingPointer.rest()
    openedOn = app.currentWorkspace?.id
    prepareFan(fan)
    // This window's card draws its pages in the sheet's first frame.
    if let openedOn { drawFlag(openedOn).on = true }
  }

  // MARK: Drawing the cards' pages

  /// The sheet is up (its first frame is being laid out), the strip at `offset` showing `order`: after that frame the
  /// cards in view draw their pages, a card a frame, nearest this window's card first; then the ones ahead and behind.
  func beginDrawing(order: [UUID], stripWidth: CGFloat, offset: CGFloat) {
    drawing = true
    stripOrder = order
    self.stripWidth = stripWidth
    stripOffset = offset
    armFan()
    updateDemand()
    mainWindow = app.commandSystem?.modalHostingView?.window as? MainWindow
    mainWindow?.sheetHoldsDragRegions = true
  }

  /// From the sheet's first frame until it goes.
  @ObservationIgnored private var drawing = false
  /// The window under the sheet, while it's up.
  @ObservationIgnored private weak var mainWindow: MainWindow?

  /// The strip shows other cards (a search, a move) or got another width.
  func stripChanged(order: [UUID], stripWidth: CGFloat) {
    guard order != stripOrder || stripWidth != self.stripWidth else { return }
    // The card last pointed at left the strip (no match any more, closed elsewhere): the raise falls back to the keys'
    // card or this window's own, and ↩ to the keys' card.
    if let hovered = hoveredCard, !order.contains(hovered) { hoveredCard = nil }
    stripOrder = order
    self.stripWidth = stripWidth
    updateDemand()
  }

  /// The strip scrolled (a trackpad, the keys, a held page): only which cards are wanted changes here; no card's pages
  /// are built on a scroll event.
  func stripScrolled(to offset: CGFloat) {
    // Not before the sheet's first frame or after it went (a late geometry change): nothing would take the holds off.
    guard offset != stripOffset, drawing else { return }
    // Cards sliding under a resting pointer don't rise as they pass (each rise re-drew a card mid-scroll): a hover
    // counts again once the pointer moves.
    if restingPointer.restingAt == nil {
      restingPointer.rest()
      hoveredCard = nil
    }
    towardEnd = offset > stripOffset
    stripOffset = offset
    updateDemand()
    holdCursorRectsWhileScrolling()
    holdPointer()
  }

  /// While the strip scrolls the window's cursor rects stay as they were (the cards' pointing hand under a still
  /// pointer), rebuilt once it has stopped for `scrollRest`, as through the shell's motions
  /// (`MainWindow.holdCursorRects`): each frame AppKit rebuilt them and posted itself a cursor update.
  private func holdCursorRectsWhileScrolling() {
    guard let window = mainWindow else { return }
    window.setCursorRectsHold(.strip, true)
    scrollRestTimer?.invalidate()
    let timer = Timer(timeInterval: Self.scrollRest, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.releaseScrollCursorHold() }
    }
    RunLoop.main.add(timer, forMode: .common)
    scrollRestTimer = timer
  }

  private func releaseScrollCursorHold() {
    scrollRestTimer?.invalidate()
    scrollRestTimer = nil
    mainWindow?.setCursorRectsHold(.strip, false)
    releasePointer()
  }

  /// The strip moves under a pointer that hasn't moved: its cards take no hover or click until it rests (`scrollRest`)
  /// or the pointer acts. Each frame the strip moved, every card's and row's hover was
  /// checked under the still pointer: about a third of the main thread while it scrolled (wso-speed profile,
  /// 2026-11-16). A move, a click or a new scroll gesture gives the cards the pointer back first, laid out before the
  /// event goes on, so it lands on them. Not while a page is dragged (its drop is read from the cards' frames, and its
  /// gesture keeps its row).
  private(set) var pointerHeld = false
  @ObservationIgnored private var pointerHoldMonitor: Any?

  private func holdPointer() {
    guard !pointerHeld, dragging == nil else { return }
    Self.trace?.append(("hold", CACurrentMediaTime()))
    pointerHeld = true
    // Pointer action: none — gives the cards the pointer back before a move, click or new scroll goes on as usual
    pointerHoldMonitor = NSEvent.addLocalMonitorForEvents(
      matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] event in
      MainActor.assumeIsolated {
        guard let self, self.pointerHeld else { return }
        // The same gesture's scrolls (and a wheel's, which have no phase) keep it held.
        if event.type == .scrollWheel, event.phase != .began, event.phase != .mayBegin { return }
        self.releasePointer()
        self.app.commandSystem?.modalHostingView?.layoutSubtreeIfNeeded()
      }
      return event
    }
  }

  private func releasePointer() {
    if let pointerHoldMonitor { NSEvent.removeMonitor(pointerHoldMonitor) }
    pointerHoldMonitor = nil
    if pointerHeld {
      Self.trace?.append(("release", CACurrentMediaTime()))
      pointerHeld = false
    }
  }

  /// The speed test's trace of the drawing and the pointer hold: what happened when (`CACurrentMediaTime`); nil, and
  /// nothing kept, outside the test (which work the strip's longest frame held).
  @ObservationIgnored static var trace: [(event: String, at: CFTimeInterval)]?

  private static let scrollRest: TimeInterval = 0.25
  @ObservationIgnored private var scrollRestTimer: Timer?

  /// The sheet went: nothing more is drawn for it.
  func endDrawing() {
    drawing = false
    endFan()
    if let drawObserver { CFRunLoopObserverInvalidate(drawObserver) }
    drawObserver = nil
    framePacer?.cancel()
    stripOrder = []
    if scrollRestTimer != nil { releaseScrollCursorHold() }
    releasePointer()
    mainWindow?.sheetHoldsDragRegions = false
    mainWindow = nil
  }

  private func updateDemand() {
    demand = WorkspaceOverview.stripDemand(count: stripOrder.count, offset: stripOffset, stripWidth: stripWidth,
                                           inset: WorkspaceOverviewModalView.horizontalInset, cardWidth: WorkspaceOverviewLayout.cardWidth,
                                           spacing: WorkspaceOverviewLayout.cardSpacing, towardEnd: towardEnd)
    for index in demand.inView + demand.ahead + demand.behind where stripOrder.indices.contains(index) {
      let flag = drawFlag(stripOrder[index])
      if !flag.near { flag.near = true }
    }
    if nextCard() != nil { armDrawObserver() }
  }

  /// The next card to draw its pages: the highlighted one, then the ones in view nearest the strip's middle, then the
  /// ones ahead, then the one behind; nil when every wanted card has its pages.
  private func nextCard() -> UUID? {
    // None while the fan slides: the frames are its (`startFan`).
    guard !fanning else { return nil }
    func undrawn(_ index: Int) -> UUID? {
      guard stripOrder.indices.contains(index) else { return nil }
      let id = stripOrder[index]
      return drawFlag(id).on ? nil : id
    }
    let wanted = demand.inView + demand.ahead + demand.behind
    if let highlight, let index = stripOrder.firstIndex(of: highlight), wanted.contains(index), let id = undrawn(index) { return id }
    let mid = demand.inView.isEmpty ? 0 : Double(demand.inView[0] + demand.inView[demand.inView.count - 1]) / 2
    for index in demand.inView.sorted(by: { abs(Double($0) - mid) < abs(Double($1) - mid) }) {
      if let id = undrawn(index) { return id }
    }
    for index in demand.ahead + demand.behind {
      if let id = undrawn(index) { return id }
    }
    return nil
  }

  /// Draws the next card once this pass's frame is committed (Core Animation's observer is at order 2,000,000), not from
  /// a queue hop or a task here, which can run before the commit and put the work in the frame it was kept out of (the
  /// turn `NextFrame` takes comes after the next frame's tick, so its work is that frame's); and
  /// then at the display's next frame, not in the next pass: drawn in the next pass, a card was laid out right after the
  /// one before it, and two or three of them (35-50 ms each on the fixture) made one frame of 100-150 ms while the strip
  /// scrolled. The run loop is woken so the next pass reaches the commit rather than
  /// whenever something else wakes it.
  private func armDrawObserver() {
    guard drawObserver == nil else { return }
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    guard let observer = CFRunLoopObserverCreateWithHandler(nil, activities, false, 2_000_002, { [weak self] _, _ in
      MainActor.assumeIsolated { self?.drawAtNextFrame() }
    }) else { return }
    drawObserver = observer
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  private func drawAtNextFrame() {
    drawObserver = nil
    guard let view = app.commandSystem?.modalHostingView, view.window != nil else {
      // Not from inside this callout either (`NextFrame`).
      return NextFrame.afterCallout { [weak self] in self?.drawNext() }
    }
    if framePacer == nil { framePacer = NextFrame() }
    framePacer?.run(on: view) { [weak self] in self?.drawNext() }
  }

  @ObservationIgnored private var framePacer: NextFrame?

  private func drawNext() {
    guard !stripOrder.isEmpty, let id = nextCard() else { return }
    Self.trace?.append(("fill", CACurrentMediaTime()))
    drawFlag(id).on = true
    if nextCard() != nil { armDrawObserver() }
  }

  private var library: BrowserLibrary { app.library }
  /// The workspace this window shows.
  var current: Workspace? { app.currentWorkspace }

  // MARK: Opening

  /// A card, its heading, or a row shown only for context opens the workspace as it was left.
  /// One another window shows comes forward there, as from the sidebar.
  func open(_ workspace: Workspace) {
    guard library.workspaces.contains(workspace) else { return }
    modals.dismiss()
    // Quick as Q, with Lazy Search over a New Page there (`AppState.pickWorkspace`), once the sheet is down.
    app.pickWorkspace(workspace)
  }

  /// An actual search match goes directly to the page, using the usual window and pane navigation.
  func open(_ tab: BrowserTab, matchesSearch: Bool) {
    guard let workspace = tab.workspace else { return }
    guard matchesSearch else { open(workspace); return }
    guard library.workspaces.contains(workspace),
          WorkspaceOverview.lists(tab), !WorkspaceOverview.hidesPages(of: workspace, current: current) else { return }
    modals.dismiss()
    app.actions.goToTab(tab)
  }

  // MARK: Moving

  /// Moves a page (and its subpages) to another workspace, where the sheet is: nothing is gone to, and its undo puts it
  /// back the same way (`BrowserActions.moveTab(…inPlace:)`).
  func move(_ id: UUID, to targetID: UUID) {
    guard let tab = library.tab(withID: id), let target = library.workspaces.first(where: { $0.id == targetID }),
          WorkspaceOverview.verdict(moving: tab, to: target, in: library) == .allowed else { return }
    // It opens again there (other cookies): with unsaved changes it asks first.
    app.actions.askBeforeMoving([tab], to: target) { [weak self] in
      guard let self else { return }
      self.app.actions.moveTab(tab, to: target, inPlace: true)
      self.cardsChanged()
    }
  }

  /// After a move: the search's results again, or the hover and highlight let go of a card that's gone.
  private func cardsChanged() {
    if let found = searchCards {
      searchResultsChanged(searchResults(in: found))
    } else {
      let cards = WorkspaceOverview.workspaces(in: library).map(\.id)
      if let hovered = hoveredCard, !cards.contains(hovered) { hoveredCard = nil }
      if let highlight, !cards.contains(highlight) { setHighlight() }
    }
  }

  /// Moves a folder, with its pages, to another workspace, where the sheet is: nothing is gone to, and its undo puts it
  /// back the same way (`BrowserActions.moveFolder(…inPlace:)`).
  func move(folder: PageFolder, to targetID: UUID) {
    guard let target = library.workspaces.first(where: { $0.id == targetID }), app.actions.canMoveFolder(folder, to: target) else { return }
    // Its pages that open again there (other cookies) with unsaved changes ask first.
    app.actions.askBeforeMoving(FolderLayout.rootPages(in: folder), to: target) { [weak self] in
      guard let self, self.app.actions.moveFolder(folder, to: target, inPlace: true) else { return }
      self.cardsChanged()
    }
  }

  /// ⌘Z with nothing typed in the search field: the app's undo (the move just made).
  func undo() { app.undo() }

  // MARK: Dragging

  func verdict(for workspace: Workspace) -> WorkspaceOverview.DropVerdict? {
    guard let dragging, let tab = library.tab(withID: dragging.tabID) else { return nil }
    return WorkspaceOverview.verdict(moving: tab, to: workspace, in: library)
  }

  /// A row's drag gesture began (its first move). From here the pointer is followed by an event monitor, as the
  /// sidebar's drags are (`DragController`): the row can go away under the drag (its card scrolled out of the strip by
  /// a page held on the strip's edge) and the drag goes on.
  func beginDrag(_ tab: BrowserTab, at location: CGPoint) {
    guard dragging == nil, WorkspaceOverview.canMove(tab) else { return }
    dragging = Dragging(tabID: tab.id, sourceID: tab.workspace?.id, title: WorkspaceOverview.title(of: tab),
                        subpages: WorkspaceOverview.movingPages(tab).count - 1)
    dragLocation = location
    updateDropTarget()
    startEdgeScroll()
    // A mouse-down too: with the button held none comes, so one means the mouse-up went elsewhere; the drag ends there
    // with no drop.
    // Pointer action: page-drag-to-workspace
    dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .leftMouseDown]) { [weak self] event in
      nonisolated(unsafe) let event = event
      MainActor.assumeIsolated { self?.process(event) }
      return event
    }
  }

  private func process(_ event: NSEvent) {
    guard dragging != nil else { return }
    switch event.type {
    case .leftMouseDragged:
      guard let location = location(of: event) else { return }
      dragLocation = location
      updateDropTarget()
    case .leftMouseUp:
      if let location = location(of: event) { dragLocation = location }
      drop()
    default:
      cancelDrag()
    }
  }

  /// Where a mouse event is in the modal layer's hosting view (top-left origin).
  private func location(of event: NSEvent) -> CGPoint? {
    guard let view = app.commandSystem?.modalHostingView, let window = view.window else { return nil }
    var point = event.locationInWindow
    if let other = event.window, other !== window { point = window.convertPoint(fromScreen: other.convertPoint(toScreen: point)) }
    return view.convert(point, from: nil)
  }

  /// The page is let go: it moves to the card it's over, if it may.
  private func drop() {
    guard let dragging else { return }
    updateDropTarget()
    let target = dropTarget
    cancelDrag()
    if let target { move(dragging.tabID, to: target) }
  }

  func cancelDrag() {
    if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
    dragMonitor = nil
    edgeScroll?.cancel()
    edgeScroll = nil
    // The card pointed at once the drag ends is the one under where it ended, not the one the page came from (a card's
    // hover may not end while the button is held, and leaving one keeps it).
    if dragging != nil {
      hoveredCard = stripFrame.contains(dragLocation) ? WorkspaceOverview.card(at: dragLocation, frames: cardFrames) : nil
    }
    dragging = nil
    dropTarget = nil
  }

  /// The card under the dragged page, when the page may go there: only inside the strip (a card scrolled under the
  /// sheet's edge takes nothing).
  private func updateDropTarget() {
    var target: UUID?
    if let dragging, stripFrame.contains(dragLocation), let id = WorkspaceOverview.card(at: dragLocation, frames: cardFrames),
       let tab = library.tab(withID: dragging.tabID), let workspace = library.workspaces.first(where: { $0.id == id }),
       WorkspaceOverview.verdict(moving: tab, to: workspace, in: library) == .allowed {
      target = id
    }
    if dropTarget != target { dropTarget = target }
  }

  /// A page held near the strip's left or right edge brings in the next card that way, one at a time.
  private func startEdgeScroll() {
    edgeScroll?.cancel()
    edgeScroll = Task { @MainActor [weak self] in
      var next: Date?
      var token = 0
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(50))
        guard let self, let dragging = self.dragging else { return }
        // The page left its workspace meanwhile (done or moved on another Mac): nothing to drop.
        guard let tab = self.library.tab(withID: dragging.tabID), tab.workspace?.id == dragging.sourceID,
              !tab.liveState.pendingDeletion else { self.cancelDrag(); return }
        // The cards move under a page held still.
        self.updateDropTarget()
        let strip = self.stripFrame
        let inStrip = self.dragLocation.y >= strip.minY && self.dragLocation.y <= strip.maxY
        let direction = inStrip ? WorkspaceOverview.edgeScrollDirection(at: self.dragLocation.x, minX: strip.minX, maxX: strip.maxX) : 0
        guard direction != 0 else { next = nil; continue }
        let now = Date()
        guard let due = next else { next = now.addingTimeInterval(WorkspaceOverview.edgeScrollDelay); continue }
        guard now >= due else { continue }
        next = now.addingTimeInterval(WorkspaceOverview.edgeScrollInterval)
        let frames = self.cardFrames
        let order = WorkspaceOverview.workspaces(in: self.library).map(\.id).filter { frames[$0] != nil }
        guard let card = WorkspaceOverview.edgeScrollTarget(direction: direction, order: order, frames: frames,
                                                             minX: strip.minX, maxX: strip.maxX) else { continue }
        token += 1
        self.scrollStep = ScrollStep(card: card, towardEnd: direction > 0, token: token)
      }
    }
  }

  // MARK: Keys

  /// Nil while browsing so opening and walking the strip need not build each workspace's rows.
  var searchCards: [WorkspaceOverview.Card]? {
    guard !WorkspaceOverview.Query(query).isEmpty else { return nil }
    return WorkspaceOverview.cards(in: library, current: current, query: query)
  }

  struct SearchResult: Equatable {
    let workspace: UUID
    let page: UUID?
  }

  private var searchResults: [SearchResult]? {
    searchCards.map { searchResults(in: $0) }
  }

  func searchResults(in cards: [WorkspaceOverview.Card]) -> [SearchResult] {
    cards.flatMap { card in
      let pages = card.matchingPages
      return pages.isEmpty ? [SearchResult(workspace: card.id, page: nil)] :
        pages.map { SearchResult(workspace: card.id, page: $0.id) }
    }
  }

  private func searchIndex(in results: [SearchResult]) -> Int? {
    results.firstIndex { $0.workspace == highlight && $0.page == highlightedPage }
  }

  /// Keep the selection by identity as the visible rows change, a dropped page highlight included. A replacement from the
  /// raised card comes first.
  func searchResultsChanged(_ results: [SearchResult]) {
    if let hovered = hoveredCard, !results.contains(where: { $0.workspace == hovered }) { hoveredCard = nil }
    if let index = searchIndex(in: results) {
      highlightIndex = index
    } else if highlightedPage == nil, let raised = pointedCard ?? highlight, results.contains(where: { $0.workspace == raised }) {
      // The pointer left a page's rows (`checkPointerOnPageRows`): still no page, and ↩ still goes to the raised card.
    } else {
      selectSearchResult(firstSearchIndex(in: results, near: pointedCard ?? highlight), in: results, bySearch: true)
    }
  }

  /// The pointer moved on a card, or left it: leaving keeps the card pointed at (`hoveredCard`).
  func hover(_ id: UUID, _ isOn: Bool) {
    guard isOn, restingPointer.pointerMoved() else { return }
    if hoveredCard != id {
      hoveredCard = id
      hoverChanges += 1
    }
    checkPointerOnPageRows()
  }

  /// The card whose page rows the pointer is in during a search (the gaps between them count), whether or not it has
  /// moved: where it is, for `checkPointerOnPageRows`.
  @ObservationIgnored private var pointerInRows: UUID?
  @ObservationIgnored private var rowCheckPending = false

  /// The pointer came onto a card's page rows during a search, or left them.
  func hoverRows(_ id: UUID, _ isOn: Bool) {
    if isOn {
      pointerInRows = id
    } else if pointerInRows == id {
      pointerInRows = nil
      if restingPointer.pointerMoved() { checkPointerOnPageRows() }
    }
  }

  /// A page the pointer picked holds only while the pointer is on its card's rows: once it is off them (another card, a
  /// card's name, the room under the rows, the strip's gaps), the highlight goes and ↩ goes to the raised card's
  /// workspace, so the raise and ↩ agree. A page the keys or the search chose stays until a key, typing or a pick moves
  /// it, wherever the pointer goes. Decided once the event's hovers have all
  /// run (the card's and the rows' come in either order).
  private func checkPointerOnPageRows() {
    guard highlightedPage != nil, highlightByPointer, !rowCheckPending else { return }
    rowCheckPending = true
    NextFrame.afterCallout { [weak self] in
      guard let self else { return }
      self.rowCheckPending = false
      if self.highlightedPage != nil, self.highlightByPointer, self.pointerInRows != self.highlight { self.highlightedPage = nil }
    }
  }

  /// The pointer moved on a matching page's row during a search: the highlight goes there, as a key would put it, so ↩
  /// opens that page and ↑ / ↓ go on from it. Not under a pointer that
  /// hasn't moved since the cards last changed (typing, a key), and leaving the row keeps it: the last row pointed at or
  /// keyed to wins, as for the cards.
  func hoverPage(_ page: UUID, on workspace: UUID) {
    // No search here (`searchResults` is a pass over every workspace, ~26 ms on 1,714 pages): the row has this hover
    // only while it is a match on a card the search shows, and `highlightIndex` keeps its value (only its changes
    // count, `fieldHighlight`).
    guard highlightedPage != page || highlight != workspace, dragging == nil, !WorkspaceOverview.Query(query).isEmpty,
          restingPointer.pointerMoved() else { return }
    highlightByPointer = true
    highlight = workspace
    highlightedPage = page
    // The raise goes with it: the pointer is on this card, and a card it left keeps its raise (`hoveredCard`), so the
    // raised card and the page ↩ opens agree.
    if hoveredCard != workspace {
      hoveredCard = workspace
      hoverChanges += 1
    }
  }

  private func setHighlight(_ index: Int = 0, card: UUID? = nil, page: UUID? = nil, bySearch: Bool = false) {
    highlightByPointer = false
    // A key moves the raised card off the one the pointer was on (which may not get its hover's end: the arrows hide
    // the pointer and scroll the strip under it).
    hoveredCard = nil
    restingPointer.rest()
    highlightIndex = index
    // Before the highlight changes: the strip reads it as it sees the change.
    if card != highlight { highlightMovedBySearch = bySearch }
    highlight = card
    highlightedPage = page
  }

  /// Prefer the old card when replacing a selection. For a new search, start on the first page match if one exists.
  private func firstSearchIndex(in results: [SearchResult], near workspace: UUID? = nil) -> Int? {
    results.firstIndex { $0.workspace == workspace } ?? results.firstIndex { $0.page != nil } ?? results.indices.first
  }

  private func selectSearchResult(_ index: Int?, in results: [SearchResult], bySearch: Bool = false) {
    guard let index else { setHighlight(bySearch: bySearch); return }
    let result = results[index]
    setHighlight(index, card: result.workspace, page: result.page, bySearch: bySearch)
  }

  private func queryChanged() {
    if let searchResults { selectSearchResult(firstSearchIndex(in: searchResults), in: searchResults, bySearch: true) }
    else { setHighlight(bySearch: true) }
  }

  /// The card before or after the one pointed at or highlighted, or with neither this window's workspace's card
  /// (`WorkspaceOverview.cardKey`).
  private func step(forward: Bool) {
    if let searchResults {
      if let index = searchIndex(in: searchResults) {
        let next = min(max(index + (forward ? 1 : -1), 0), searchResults.count - 1)
        selectSearchResult(next, in: searchResults)
      } else {
        // No highlighted page (the pointer left its rows): the raised card's first result.
        selectSearchResult(firstSearchIndex(in: searchResults, near: pointedCard ?? highlight), in: searchResults)
      }
      return
    }
    let cards = WorkspaceOverview.workspaces(in: library).map(\.id)
    let at = (pointedCard ?? highlight).flatMap { id in cards.firstIndex(of: id) }
    let index = WorkspaceOverview.cardKey(from: at, cards: cards, current: current?.id, forward: forward)
    setHighlight(index ?? 0, card: index.map { cards[$0] })
  }

  /// ↑ / ↓: the previous or next search result, or the previous or next card while browsing.
  func moveHighlight(down: Bool) -> Int {
    movedByArrow = true
    step(forward: down)
    return highlightIndex
  }

  /// ← / →: the card beside, while nothing is typed (with a search typed they move the field's caret, and ⇥ / ⇧⇥
  /// change card).
  func moveCard(right: Bool) -> Bool {
    guard query.isEmpty else { return false }
    step(forward: right)
    return true
  }

  /// The search field writes its highlighted option (`fieldHighlight`): ↑ / ↓ set it through `moveHighlight`; anything
  /// else it writes is ⇥ (one more) or ⇧⇥ (one less, or its wrap to the end).
  func fieldSetHighlight(_ index: Int) {
    if movedByArrow {
      movedByArrow = false
    } else {
      step(forward: index == highlightIndex + 1)
    }
  }

  /// ↩ opens a highlighted page when there is one. Otherwise (a search found workspace names, or the pointer left the
  /// page's rows) it goes to the raised card's workspace.
  func openHighlight() {
    if let searchResults {
      if highlightedPage != nil, let index = searchIndex(in: searchResults) ?? firstSearchIndex(in: searchResults, near: highlight),
         let page = searchResults[index].page {
        if let tab = library.tab(withID: page) { open(tab, matchesSearch: true) }
        return
      }
      let found = Set(searchResults.map(\.workspace))
      guard let id = [pointedCard, highlight, searchResults.first?.workspace].compactMap({ $0 }).first(where: found.contains),
            let workspace = library.workspaces.first(where: { $0.id == id }) else { return }
      open(workspace)
      return
    }
    guard let id = pointedCard ?? highlight,
          let workspace = WorkspaceOverview.workspaces(in: library).first(where: { $0.id == id }) else { return }
    open(workspace)
  }

  /// Esc: a search clears before the sheet closes.
  func escape() -> Bool {
    guard !query.isEmpty else { return false }
    query = ""
    return true
  }
}

/// Runs an action once, at a view's display's next frame (`WorkspaceOverviewState.drawAtNextFrame`, the fan's start),
/// right after the frame's tick returns rather than in it (`afterCallout`). AppKit's update cycle can deliver the tick
/// from inside its transaction flush (a run-loop observer: `stepTransactionFlush` dispatching deferred display links),
/// where a change is acted on synchronously, inside it: a card's `on`, set in the tick, re-ran the card's slot before
/// the new value was stored; the slot read `on` false, and with the change already reported, nothing drew it again,
/// the card blank for good (E2E `a card far out of sight…` after the strip's edge test: 11 runs in 24 without the
/// turn, a test Mac, 2026-11-21).
@MainActor
private final class NextFrame: NSObject {
  private var link: CADisplayLink?
  private var action: (@MainActor () -> Void)?
  /// Bumped by `cancel`: an action already handed to the run loop doesn't run.
  private var generation = 0

  /// The action replaces one still waiting.
  func run(on view: NSView, _ action: @escaping @MainActor () -> Void) {
    self.action = action
    guard link == nil else { return }
    let link = view.displayLink(target: self, selector: #selector(tick(_:)))
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  func cancel() {
    link?.invalidate()
    link = nil
    action = nil
    generation += 1
  }

  @objc private func tick(_ link: CADisplayLink) {
    let action = self.action
    cancel()
    let generation = self.generation
    Self.afterCallout { [weak self] in
      guard let self, self.generation == generation else { return }
      action?()
    }
  }

  /// `action` once the run-loop callout this is called from returns: a block on the main run loop, which runs in this
  /// iteration right after a source's callout (the usual tick: before the commit, so the same frame), or at the start
  /// of the next one after an observer's. Not `DispatchQueue.main.async`: that waits behind whatever the main queue
  /// holds (the sheet's opening queues hundreds of ms of it: the fan started 500 ms late, wso-speed 2026-11-21).
  static func afterCallout(_ action: @escaping @MainActor () -> Void) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
      MainActor.assumeIsolated { action() }
    }
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }
}

// The opening fan's slide and stop as the app's transactions (`AnimationTransaction`), which WorkspaceOverviewSheet's
// cards play on Core Animation (`CardView.applyFan`).

extension WorkspaceOverviewState {
  /// One card of the opening's fan slides to its place (`startFan`): `duration` and `delay` are at the app's length
  /// already. `Animation.timingCurve(0.2, 0.8, 0.2, 1)` after `delay`; the last card to land ends the fan, when its
  /// curve has run (`withAnimationCompletion`).
  func slideOut(_ flag: DrawFlag, duration: Double, delay: Double, endsFan: Bool) {
    let slideOut = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: duration).delay(delay)
    if endsFan {
      withAnimationCompletion(slideOut) { flag.fanOffset = 0 } completion: { [weak self] in
        MainActor.assumeIsolated { self?.endFan(finished: true) }
      }
    } else {
      AnimationTransaction.with(slideOut) { flag.fanOffset = 0 }
    }
  }

  /// The fan's end sets the cards with no animation (`endFan`): one under way stops where the card lands.
  func withoutFanAnimation(_ body: () -> Void) {
    AnimationTransaction.withoutAnimations(body)
  }
}
