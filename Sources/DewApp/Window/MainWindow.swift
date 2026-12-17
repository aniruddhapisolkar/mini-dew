import AppKit
import DewCore
import ObjectiveC

/// Main window subclass: Esc must not leave full screen.
final class MainWindow: StaysClosedWindow {
  override func cancelOperation(_ sender: Any?) {}

  /// The person bringing it forward from another desktop (`DesktopFollow.follows`) is taken there: with the page's own
  /// window attached to it, ordering it front alone left it key on its desktop, unseen.
  // Key: a regular window (`MainWindow`), never a panel that takes the Mac's keyboard while Dew is behind.
  override func makeKeyAndOrderFront(_ sender: Any?) {
    // Not while it goes into or out of full screen: AppKit orders it front itself then, from the full-screen Space.
    if !isClosed, DesktopFollow.follows(self), let app = (windowController as? MainWindowController)?.app, !app.fullScreenTransitionUnderWay {
      DesktopFollow.trace("window \(windowNumber): its bring-forward caught (active \(NSApp.isActive)) from \(InputLog.callers(depth: 6))")
      return DesktopFollow.go(to: self, engine: app.engine)
    }
    if isVisible, !isOnActiveSpace {
      DesktopFollow.trace("window \(windowNumber): its bring-forward off this desktop, not followed (active \(NSApp.isActive)) from \(InputLog.callers(depth: 6))")
    }
    // Key: a regular window, as above.
    super.makeKeyAndOrderFront(sender)
  }

  /// Never under `Metrics.windowMinSize`. The root, an NSHostingView with no sizing options of its own (`sizingOptions =
  /// []`), sets the window's content minimum from them on its first constraints pass, and none comes out as 0 × 0: the
  /// minimum set at init was gone at launch, the window could be dragged down to its title bar, and a page card laid out
  /// under its 1 pt outline ended the app.
  override var contentMinSize: NSSize {
    get { super.contentMinSize }
    set { super.contentMinSize = Self.floored(newValue, at: Metrics.windowMinSize) }
  }

  static func floored(_ size: NSSize, at minimum: CGSize) -> NSSize {
    NSSize(width: max(size.width, minimum.width), height: max(size.height, minimum.height))
  }

  /// While the window grows to its frame on the card's 0.5 s (`MainWindowController.place(_:animated:)`), the content size
  /// it ends at: a page takes its size there at once and only its clip moves (`BrowserContainerView`).
  var growthContentSize: CGSize?
  /// The content size the growth starts from: until the window has taken its first step the page keeps its size, so its
  /// one resize comes inside a step, where the window waits for it to draw (before one, it showed blank for a frame).
  var growthStartSize: CGSize?

  // MARK: Live resizing inside the window

  /// AppKit only reports live resizing of the window itself. Both dividers need the same page sizing
  /// policy and a definite end, even when the final pointer sample doesn't change the layout.
  var isResizingDivider: Bool { cursorRectsHolds.contains(.divider) }
  private var dividerSettlers: [ObjectIdentifier: () -> Void] = [:]

  func setDividerResize(_ active: Bool) {
    guard active != isResizingDivider else { return }
    setCursorRectsHold(.divider, active)
    guard !active else { return }
    let settlers = dividerSettlers
    dividerSettlers.removeAll()
    for settle in settlers.values { settle() }
    if dragRegionsStale { scheduleDragRegionFlush() }
  }

  /// Only views that deferred work need a final pass. Keep at most one per view through the drag.
  func onDividerRelease<View: NSView>(_ view: View, perform: @escaping (View) -> Void) {
    let id = ObjectIdentifier(view)
    guard dividerSettlers[id] == nil else { return }
    dividerSettlers[id] = { [weak self, weak view] in
      guard let self, let view, view.window === self else { return }
      perform(view)
    }
  }

  /// While the window moves to its frame (`growthContentSize`), the size for this step of a page that fills its card
  /// (`exact`, its size there now; `held`, the size it has): on a side that grows, the size it has once the window is
  /// there (the card grows with the window, by what it has still to grow); on a side that shrinks (a window narrower or
  /// shorter than the card), its size now, clipped, until the window is there. One resize either way, never one a step.
  /// Before the window's first step (the growth set, the window still at its start), the page keeps its size where its
  /// card shrank (a side panel opened with the hand-off), clipped, and follows it where it grew: its one resize, to the
  /// size it ends at, comes inside a step, where the window waits for it to draw (before one, it showed blank for a
  /// frame), and it's never laid out at the narrower size on the way. A page that draws in the same pass (`drawsAtOnce`:
  /// Dew's own, in AppKit) has no blank frame to avoid, and takes the size it ends at from the start: one made at the
  /// hand-off has no size of its own to keep. Nil when the window isn't growing.
  /// A web page (`BrowserContainerView`) and Dew's own pages (`PageCard`) both take it.
  func growthPageSize(_ exact: CGSize, held: CGSize, drawsAtOnce: Bool = false) -> CGSize? {
    guard let end = growthContentSize, let now = contentView?.bounds.size else { return nil }
    if !drawsAtOnce, now == growthStartSize {
      return CGSize(width: max(exact.width, held.width), height: max(exact.height, held.height))
    }
    func side(_ exact: CGFloat, _ held: CGFloat, _ end: CGFloat, _ now: CGFloat) -> CGFloat {
      end >= now ? exact + (end - now) : max(exact, held)
    }
    return CGSize(width: side(exact.width, held.width, end.width, now.width),
                  height: side(exact.height, held.height, end.height, now.height))
  }

  // MARK: Cursor rects through a shell motion

  /// What holds the window's cursor rects (AppKit's switch is one bit: one owner keeps it, so a motion's hold ending can't
  /// turn them back on in the middle of a page drag).
  enum CursorRectsHold: Hashable { case motion, drag, strip, stripDrag, divider }

  /// Turns `reason`'s hold on or off: cursor rects go off with the first hold (if they were on) and come back, rebuilt once,
  /// with the last.
  func setCursorRectsHold(_ reason: CursorRectsHold, _ on: Bool) {
    if on { cursorRectsHolds.insert(reason) } else { cursorRectsHolds.remove(reason) }
    if !cursorRectsHolds.isEmpty, !cursorRectsOffByHold, areCursorRectsEnabled {
      disableCursorRects()
      cursorRectsOffByHold = true
    } else if cursorRectsHolds.isEmpty, cursorRectsOffByHold {
      cursorRectsOffByHold = false
      enableCursorRects()
      resetCursorRects()
      if ShellPerfCounters.enabled { ShellPerfCounters.touch() }
    }
  }

  private var cursorRectsHolds: Set<CursorRectsHold> = []
  private var cursorRectsOffByHold = false

  /// While the shell moves (sidebar, focus mode, split screen, side panel), cursor rects stay as they were and are
  /// rebuilt once it has settled. Every frame of a motion rebuilt the window's cursor rects (the views' pointer shapes,
  /// `TopBarTrackingNSView`'s pointing hand, the page's own) under a still pointer, and AppKit posted itself a cursor
  /// update each time, whose routing asks WindowServer which window is under the pointer: a quarter to a third of the
  /// main thread's time in split screen, side panel and sidebar toggles (a profile, 2026-11-09).
  /// Only the pointer's shape waits, and only while the pointer stays still: a real move or click ends the hold at once
  /// (`DewApplication.sendEvent`).
  /// `tail`: how long after a root layout the motion still counts as moving (`noteShellLayout`); with several motions
  /// at once, the longest one's. `holdsMoves`: the window isn't movable by the window server until the shell settles
  /// (`holdMovesThroughMotion`); not for the top bar alone coming or going.
  func holdCursorRects(for seconds: TimeInterval, tail: TimeInterval = MainWindow.motionHoldTail, holdsMoves: Bool = true) {
    let now = CACurrentMediaTime()
    let until = now + seconds
    shellMotionTail = now >= shellMotionUntil ? tail : max(shellMotionTail, tail)
    // The shell's motion (`isShellMoving`): pointer input doesn't end it, only its settling does.
    if until > shellMotionUntil {
      let starting = now >= shellMotionUntil
      shellMotionStarted = now
      shellMotionUntil = until
      scheduleShellMotionCheck(in: seconds)
      // A new motion holds the drag regions again, also one that extends a motion a click released them in.
      dragRegionHoldReleased = false
      if starting { shellMotionChanged?(true) }
    }
    if holdsMoves { holdMovesThroughMotion() }
    guard until > motionHoldUntil else { return }
    motionHoldStarted = now   // each new motion starts its own cap (else back-to-back toggles keep the first start)
    motionHoldUntil = until
    setCursorRectsHold(.motion, true)
    ShellPerfCounters.motion(seconds)   // perf runs wait for the rebuild too
    scheduleMotionHoldCheck(in: seconds)
  }

  /// The shell is moving while it lays out: on a busy Mac slow frames can push a motion past the first guess, so each
  /// root layout during a motion keeps it, and its cursor-rect hold, a little longer (at most `motionHoldCap` from the
  /// motion's start).
  func noteShellLayout() {
    let now = CACurrentMediaTime()
    let tail = shellMotionTail
    if now < shellMotionUntil {
      shellMotionUntil = min(max(shellMotionUntil, now + tail), shellMotionStarted + Self.motionHoldCap)
      ShellPerfCounters.motion(tail)
    }
    guard motionHoldTimer != nil else { return }
    motionHoldUntil = min(max(motionHoldUntil, now + tail), motionHoldStarted + Self.motionHoldCap)
  }

  /// A focus-mode toggle's hold: slowSmooth's own end (0.6 s, as `RootView` says), then as long as the shell lays out,
  /// with a short tail after each layout. The motion's last frame ends it, not a guess: the old first guess, 1.4 s,
  /// came before the hold followed the layouts and kept the shell "moving" ~0.8 s after the screen had
  /// stopped (nothing changes on screen then; the pointer's shape, the title bar's drag regions, the pages' hidden
  /// engine windows and their top-color capture all waited for it). A 0.1 s tail lets a frame up to 0.1 s late through
  /// on a busy Mac; a later one only rebuilds the cursor rects early (a cost, never a look). `DEW_FOCUS_SETTLE_OLD=1`:
  /// the old 1.4 s guess and 0.25 s tail.
  static let focusSettlesOld = ProcessInfo.processInfo.environment["DEW_FOCUS_SETTLE_OLD"] == "1"
  static let focusMotionHold: TimeInterval = focusSettlesOld ? 1.4 : 0.6
  static let focusMotionTail: TimeInterval = focusSettlesOld ? motionHoldTail : 0.1

  /// The shell is in a motion (from `holdCursorRects` until its layouts stop): `RootHostingView` answers AppKit's
  /// questions from what it last knew. A pointer move or click ends the cursor-rect hold, not this (a pointer move
  /// can't change who takes the keyboard; a click bumps `focusEpoch`).
  var isShellMoving: Bool { CACurrentMediaTime() < shellMotionUntil }
  private var shellMotionUntil: CFTimeInterval = 0
  private var shellMotionStarted: CFTimeInterval = 0
  private var shellMotionTail: TimeInterval = MainWindow.motionHoldTail
  private var shellMotionTimer: Timer?

  /// The shell started (true) or stopped (false) moving: the controller holds the pages' engine windows still for it
  /// (`BrowserEngine.setPageWindowMovesHeld`).
  var shellMotionChanged: ((Bool) -> Void)?

  private func scheduleShellMotionCheck(in seconds: TimeInterval) {
    shellMotionTimer?.invalidate()
    let timer = Timer(timeInterval: max(0.01, seconds), repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        let left = self.shellMotionUntil - CACurrentMediaTime()
        if left > 0.01 { self.scheduleShellMotionCheck(in: left) } else { self.endShellMotion() }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    shellMotionTimer = timer
  }

  private func endShellMotion() {
    guard shellMotionTimer != nil else { return }
    shellMotionTimer?.invalidate()
    shellMotionTimer = nil
    // The bars hold the window again where a button settled under a still pointer, then the motion's own hold lets go:
    // before the drag regions' rebuild below, so a movability change makes no rebuild of its own after it.
    if movesHeldThroughMotion {
      movesHeldThroughMotion = false
      WindowMoveHold.recheck(self)
      WindowMoveHold.release(self, by: self)
    }
    shellMotionUntil = 0
    flushDragRegions()
    shellMotionChanged?(false)
  }

  /// While the shell moves the window isn't movable by the window server: a button arriving under a still pointer (the
  /// docked sidebar's toggle where the floating panel's was) isn't held by its bar until the pointer moves, so a click on
  /// it with a click's small wobble dragged the window a few points instead. The bars' chrome still drags it
  /// (`TopBarChromeNSView`); once the shell settles the bars look again under the pointer (`WindowMoveHold.recheck`), and
  /// it's movable again where none holds it. While the sign-in or setup card shows, the strip stays the window server's
  /// (`movesByBackground`). Not for the top bar alone coming or going (its top-edge reveal): there a drag from the
  /// window's top edge as it comes in still moves it.
  private func holdMovesThroughMotion() {
    guard !movesHeldThroughMotion, isShellMoving, !movesByBackground, !styleMask.contains(.fullScreen) else { return }
    movesHeldThroughMotion = true
    WindowMoveHold.hold(self, by: self)
  }
  private var movesHeldThroughMotion = false

  // MARK: Drag regions held through a motion, and coalesced at rest

  /// AppKit rebuilds the window's drag regions (`-[NSWindow _resetDragMargins]`: which parts of the title-bar strip move
  /// the window) whenever the views there change, so on every frame of a shell motion, and each rebuild left the frame's
  /// commit waiting on WindowServer: 116 / 107 ms a side-panel toggle, 46 / 37 a split one.
  /// While the shell moves they're rebuilt once, when it settles, as the cursor rects are. At rest a rebuild asked for in a
  /// turn runs once, after that turn's Core Animation commit (`scheduleDragRegionFlush`): a workspace switch asked ~1.8
  /// times inside its turn, ~15 ms before its first frame (perf-sidebar-switch `drag.regions`). Either way a mouse-down
  /// rebuilds them at once first (`DewApplication.sendEvent`),
  /// so a click or a window drag meets the current shape. Installed for `MainWindow` only, and only if AppKit's method is
  /// there and takes nothing; else nothing changes. `--drag-regions-sync` rebuilds at rest at once.
  static func installDragRegionHold() {
    _ = dragRegionHook
  }

  private static let dragRegionHook: Void = {
    let selector = NSSelectorFromString("_resetDragMargins")
    guard let method = class_getInstanceMethod(NSWindow.self, selector), method_getNumberOfArguments(method) == 2,
          let types = method_getTypeEncoding(method), types.pointee == CChar(UInt8(ascii: "v")) else { return }
    typealias Reset = @convention(c) (NSWindow, Selector) -> Void
    let original = unsafeBitCast(method_getImplementation(method), to: Reset.self)
    let block: @convention(block) (NSWindow) -> Void = { window in
      let held = MainActor.assumeIsolated { () -> Bool in
        guard let main = window as? MainWindow else { return false }
        if main.holdsDragRegions {
          main.dragRegionsStale = true
          return true
        }
        guard !MainWindow.dragRegionsSyncAtRest else { return false }
        main.dragRegionsStale = true
        main.scheduleDragRegionFlush()
        return true
      }
      if !held { MainActor.assumeIsolated { MainWindow.timedDragRegionReset(window, atOnce: true) } }
    }
    class_addMethod(MainWindow.self, selector, imp_implementationWithBlock(block), types)
    resetDragRegions = { original($0, selector) }
  }()

  private static var resetDragRegions: ((NSWindow) -> Void)?
  /// At rest, rebuild the drag regions at once when AppKit asks, as before (`--drag-regions-sync` or
  /// `DEW_DRAG_REGIONS_SYNC=1`; measuring arms and the E2E A/B).
  static var dragRegionsSyncAtRest: Bool = {
    let info = ProcessInfo.processInfo
    if info.arguments.contains("--drag-regions-sync") { return true }
    let env = info.environment["DEW_DRAG_REGIONS_SYNC"]?.lowercased()
    return env == "1" || env == "true" || env == "yes"
  }()
  private var dragRegionsStale = false
  /// Asked for and not rebuilt yet (E2E).
  var dragRegionsAreStale: Bool { dragRegionsStale }
  /// AppKit's own rebuilds of the drag regions so far, and those done at once when AppKit asked (E2E).
  private(set) static var dragRegionRebuilds = 0
  private(set) static var dragRegionRebuildsAtOnce = 0
  private var dragRegionHoldReleased = false
  private var holdsDragRegions: Bool { (isShellMoving && !dragRegionHoldReleased) || sheetHoldsDragRegions || isResizingDivider }

  /// The Workspaces sheet is up over the window: its drag regions are rebuilt when it goes, not on each frame its strip
  /// scrolls. Each rebuild asks the root view whether it takes the keyboard; rebuilt each frame, they took about a
  /// quarter of the main thread while the strip scrolled on 21 workspaces and 1,714 pages (wso-speed profile,
  /// 2026-11-16). A mouse-down still rebuilds them first, so a click or a window drag meets the current shape. When it
  /// goes they're rebuilt after that turn's commit, not in its frame.
  var sheetHoldsDragRegions = false {
    didSet { if oldValue, !sheetHoldsDragRegions, dragRegionsStale { scheduleDragRegionFlush() } }
  }
  private var dragRegionFlush: CFRunLoopObserver?

  /// One AppKit rebuild, timed as a switch part (`drag.regions`).
  private static func timedDragRegionReset(_ window: NSWindow, atOnce: Bool = false) {
    guard let reset = resetDragRegions else { return }
    let t0 = CACurrentMediaTime()
    reset(window)
    dragRegionRebuilds += 1
    if atOnce { dragRegionRebuildsAtOnce += 1 }
    // Before the frame (`drag.regions`), or after it, at a motion's end or on a click (`drag.regions.after`).
    SwitchCost.add(atOnce ? "drag.regions" : "drag.regions.after", ms: (CACurrentMediaTime() - t0) * 1000)
  }

  /// At rest: the stale regions are rebuilt once, when the main run loop is about to wait after this turn's Core Animation
  /// commit (2,000,000), the after-commit engine sync (2,000,001) and a switch's timing (`SwitchCost`, 3,000,000), so not
  /// before the turn's frame. Asked for inside that pass (AppKit's layout in the commit), the observer misses it: the run
  /// loop is woken so the next pass rebuilds them, rather than whenever something else wakes it (an arm made before the
  /// loop waits costs one empty pass more, accepted). A motion starting meanwhile keeps them held until it settles.
  private func scheduleDragRegionFlush() {
    guard dragRegionFlush == nil else { return }
    let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 4_000_000) {
      [weak self] _, _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.dragRegionFlush = nil
        if !self.holdsDragRegions { self.flushDragRegions() }
      }
    }
    guard let observer else {
      flushDragRegions()
      return
    }
    dragRegionFlush = observer
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  /// A mouse-down: the drag regions are rebuilt now if they're stale (held by a motion, or waiting for the turn's end at
  /// rest), and a motion's hold doesn't take them again until the next motion.
  func releaseDragRegionHold() {
    if isShellMoving { dragRegionHoldReleased = true }
    flushDragRegions()
  }

  private func flushDragRegions() {
    guard dragRegionsStale else { return }
    dragRegionsStale = false
    Self.timedDragRegionReset(self)
  }

  static let motionHoldTail: TimeInterval = 0.25
  private static let motionHoldCap: TimeInterval = 3
  private var motionHoldStarted: CFTimeInterval = 0

  private func scheduleMotionHoldCheck(in seconds: TimeInterval) {
    motionHoldTimer?.invalidate()
    let timer = Timer(timeInterval: max(0.01, seconds), repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        let left = self.motionHoldUntil - CACurrentMediaTime()
        if left > 0.01 { self.scheduleMotionHoldCheck(in: left) } else { self.endMotionCursorHold() }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    motionHoldTimer = timer
  }

  /// The motion's hold ends now (its time is up, or the person moved the pointer or clicked).
  func endMotionCursorHold() {
    guard motionHoldTimer != nil else { return }
    motionHoldTimer?.invalidate()
    motionHoldTimer = nil
    motionHoldUntil = 0
    setCursorRectsHold(.motion, false)
    Pointer.motionHoldEnded()
  }

  /// The cursor waits for the motion (`holdCursorRects`): its rects, and the cursor set again after another window's
  /// exit (`Pointer`).
  var holdsCursorForMotion: Bool { motionHoldTimer != nil }

  private var motionHoldUntil: CFTimeInterval = 0
  private var motionHoldTimer: Timer?

  override func close() {
    endMotionCursorHold()
    endShellMotion()
    super.close()
  }

  /// In a switch's turn, the window's layout and display passes are its parts `window.layout` and `window.display`
  /// (`SwitchCost`), beside what the turn's observers spend.
  override func layoutIfNeeded() {
    guard SwitchCost.isTurnOpen else { return super.layoutIfNeeded() }
    let timing = SwitchCost.start("window.layout")
    super.layoutIfNeeded()
    timing.finish()
  }

  override func displayIfNeeded() {
    guard SwitchCost.isTurnOpen else { return super.displayIfNeeded() }
    let timing = SwitchCost.start("window.display")
    super.displayIfNeeded()
    timing.finish()
  }

  override func invalidateCursorRects(for view: NSView) {
    if ShellPerfCounters.enabled { ShellPerfCounters.cursorRectInvalidations += 1 }
    super.invalidateCursorRects(for: view)
  }

  var acceptsResponder: ((NSResponder?) -> Bool)?
  /// Told after the first responder changed (`AppState.focusPane(ofCardResponder:)`: a click into a page's card focuses
  /// its pane).
  var responderDidChange: ((NSResponder?) -> Void)?

  override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
    guard acceptsResponder?(responder) != false else { return false }
    noteFocusInput()
    let made = super.makeFirstResponder(responder)
    if made { responderDidChange?(responder) }
    return made
  }

  // MARK: Tab between a layer's fields

  /// Before a Tab reaches a text field in a layer beside the root in the frame view (the modal layer's cards, the command
  /// layer's), links that layer's editable fields in reading order, wrapping, as AppKit links the content view's. AppKit
  /// builds the window's key-view loop from the content view only, so a field there had no next one, and a text field
  /// with none selects its own text again: Tab left the keys in it (the sign-in card's username took the password).
  /// AppKit's own Tab and ⇧Tab then move along the links. Called for a Tab key press (`sendEvent`) and for an agent's
  /// `dew ui key tab`, which sends the field editor its Tab command without an event.
  func linkLayerFields(around editor: NSTextView) {
    guard editor.isFieldEditor, let field = editor.delegate as? NSTextField, let content = contentView,
          let frameView = content.superview else { return }
    var layer: NSView = field
    // A page's card layer (`PageCards`) is inside the root, but its cards are a hosting view of their own, outside the
    // loop AppKit builds: its fields are linked as a frame-view layer's.
    if let cards = PageCardsLayerView.containing(field) {
      layer = cards
    } else {
      while let parent = layer.superview, parent !== frameView { layer = parent }
      guard layer.superview === frameView, layer !== content else { return }
    }
    Self.linkFields(in: layer)
  }

  /// Links `layer`'s editable fields in reading order, wrapping (`linkLayerFields`).
  static func linkFields(in layer: NSView) {
    var fields: [(field: NSTextField, frame: NSRect)] = []
    func collect(_ v: NSView) {
      guard !v.isHidden else { return }
      if let f = v as? NSTextField, f.isEditable, f.isEnabled { fields.append((f, f.convert(f.bounds, to: nil))) }
      v.subviews.forEach(collect)
    }
    collect(layer)
    guard fields.count > 1 else { return }
    // Reading order: top to bottom (window y is up), then left to right.
    fields.sort { abs($0.frame.maxY - $1.frame.maxY) > 1 ? $0.frame.maxY > $1.frame.maxY : $0.frame.minX < $1.frame.minX }
    for (i, f) in fields.enumerated() { f.field.nextKeyView = fields[(i + 1) % fields.count].field }
  }

  /// Bumped by each key press, click and first-responder change: what can take the keyboard may differ after one, so an
  /// answer kept from before it is asked again.
  private(set) var focusEpoch = 0
  func noteFocusInput() { focusEpoch &+= 1 }

  /// Key events the local monitors missed go through the keyboard pipeline here (`KeyboardMonitor.handleWindowKeyEvent`);
  /// returns the event to deliver, nil = consumed.
  var keyEventFallback: (@MainActor (NSEvent) -> NSEvent?)?

  /// The window moves by its empty space (while the sign-in or setup card shows, `MainWindowController`): a press there
  /// that nothing under the pointer takes (`BackgroundPress`) drags it, below the title-bar strip, which stays the window
  /// server's as in any window. A control's press, a color picker's drag too, never moves it.
  var movesByBackground = false

  /// `event` is a press on the window's empty space that moves it (`movesByBackground`).
  private func movesFromBackground(_ event: NSEvent) -> Bool {
    guard movesByBackground, event.type == .leftMouseDown, !event.modifierFlags.contains(.control),
          event.locationInWindow.y < contentLayoutRect.maxY, let frame = contentView?.superview,
          let hit = frame.hitTest(frame.convert(event.locationInWindow, from: nil)) else { return false }
    return BackgroundPress.movesWindow(from: hit)
  }

  /// The frame's single-click gesture in the title-bar strip takes no press on a page marker's button there (a Peek's card
  /// comes up into the strip, its marker on the card's edge): the button gets it. Every other press there, the strip's
  /// drag and the window's resize stay as they were.
  private(set) lazy var titleBarMarkerPress = TitleBarDoubleClickFilter(window: self, matches: TitleBarDoubleClickFilter.isSingleClick) {
    !($0 is MarkerWordButton)
  }

  // Pointer action: none — a right-click makes its window key first, for its menu; its mouse moves skip another window's view; a press on the sign-in or setup card's empty space moves the window
  override func sendEvent(_ event: NSEvent) {
    switch PageCardsLayerView.filter(event, in: self) {
    case .drop: return
    case .resend(let first): return sendEvent(first)
    case .pass: break
    }
    if event.type == .leftMouseDown { titleBarMarkerPress.prepare() }
    ExitKeyKeeper.noteInput(event, in: self)
    if movesFromBackground(event) {
      // AppKit's own handling of the press first: with Dew behind another app or the window not key, it brings Dew
      // forward and makes the window key, as any click does. Nothing under the pointer takes the press, so it does
      // nothing more. Then the move.
      super.sendEvent(event)
      performDrag(with: event)
      return
    }
    if event.type == .keyDown, event.keyCode == 48, let editor = firstResponder as? NSTextView { linkLayerFields(around: editor) }
    // An AppKit popover's focused view (a text field's editor) is this window's first responder too, and with mouse
    // moves on (`EdgeReveal.install`) this window sends its own moves there, in its coordinates. The popover's content
    // reads them as its own window's: in the sidebar's "+" menu, then such a popover, hover landed 43 pt above the
    // pointer (the popover's window 43 pt above this one's bottom; 2026-11-17). DewPopover's panels don't lend
    // their first responder; this keeps any view that does safe. For such a move, mouse moves are off while it's
    // handled: this window's tracking areas still get it (its own hover, the "+"'s held hand), the first responder in
    // the other window doesn't. Dropping the move instead took the hand away (real cursor, 2026-11-17).
    if event.type == .mouseMoved, acceptsMouseMovedEvents, let responder = firstResponder,
       let elsewhere = (responder as? NSView)?.window ?? responder as? NSWindow, elsewhere !== self {
      acceptsMouseMovedEvents = false
      defer { acceptsMouseMovedEvents = true }
      return super.sendEvent(event)
    }
    // More windows: a right-click here (a page's or a row's menu) while another browser window is key (or a mini-window,
    // and this one isn't the active one) makes this one key and active first (a right-click alone doesn't), so what the
    // menu does acts on this window.
    if !isKeyWindow, NSApp.keyWindow is MainWindow || (windowController as? MainWindowController)?.isActiveWindow == false,
       event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
      // Key: a regular window, which can't take the Mac's keyboard from another app.
      makeKeyAndOrderFront(nil)
    }
    guard event.type == .keyDown || event.type == .keyUp, let fallback = keyEventFallback else { return super.sendEvent(event) }
    if let event = fallback(event) { super.sendEvent(event) }
  }

  override var canBecomeKey: Bool { !isClosed && !MiniWindowRegistry.handingKeyboardBack }

  /// The root's layout passes up to the window's first frame, with the size each ran at and its time (E2E: one pass, at
  /// the frame it opens at; `MainWindowController.init`). The frame comes first and the content after, so nothing lays
  /// the root out before the window is ordered in: its first pass is in the display of the turn it is ordered in. Passes
  /// are counted until that turn's Core Animation commit (2,000,000) is done. Ordered in inside a pass's waiting callouts
  /// (no caller does: the first window shows in `didFinishLaunching`, others from events or tasks), the next pass's commit
  /// would end the count, taking in that frame too.
  private(set) var rootLayoutsToFirstFrame: [(size: CGSize, ms: Double)] = []
  /// True while this window was pre-ordered before `CefInitialize()` as an early native launch frame (`main.swift`):
  /// ordering it in then must not arm `firstFrameObserver` before `MainWindowController` attaches `RootHostingView`.
  var isEarlySplash = false
  /// Frame at which the early splash window appeared on screen (`markEarlyShown` after `orderFront`), plus whether any
  /// move or resize happened before adoption (catching round-trip moves back to the initial frame).
  private var earlyShownFrame: NSRect?
  private var earlyFrameAdjusted = false

  /// Captures the frame the early window showed on screen at (after `orderFront`) and watches for any move or resize
  /// until `MainWindowController.restoreFrame` adopts it.
  func markEarlyShown() {
    earlyShownFrame = frame
    earlyFrameAdjusted = false
    let center = NotificationCenter.default
    center.removeObserver(self, name: NSWindow.didMoveNotification, object: self)
    center.removeObserver(self, name: NSWindow.didResizeNotification, object: self)
    center.addObserver(self, selector: #selector(earlyWindowFrameDidChange), name: NSWindow.didMoveNotification, object: self)
    center.addObserver(self, selector: #selector(earlyWindowFrameDidChange), name: NSWindow.didResizeNotification, object: self)
  }

  @objc private func earlyWindowFrameDidChange() {
    if let shown = earlyShownFrame, frame != shown {
      earlyFrameAdjusted = true
    }
  }

  /// Returns and clears the early-splash frame tracking state when `MainWindowController.restoreFrame` adopts this window.
  func takeEarlyFrameState() -> (shown: NSRect, adjusted: Bool)? {
    guard let shown = earlyShownFrame else { return nil }
    let adjusted = earlyFrameAdjusted || frame != shown
    earlyShownFrame = nil
    earlyFrameAdjusted = false
    let center = NotificationCenter.default
    center.removeObserver(self, name: NSWindow.didMoveNotification, object: self)
    center.removeObserver(self, name: NSWindow.didResizeNotification, object: self)
    return (shown, adjusted)
  }
  /// The turn the window was first ordered in has committed its frame (E2E waits for it).
  private(set) var firstFrameCommitted = false
  private var firstFrameObserver: CFRunLoopObserver?

  func noteRootLayoutToFirstFrame(size: CGSize, ms: Double) {
    guard !firstFrameCommitted else { return }
    rootLayoutsToFirstFrame.append((size, ms))
    if isVisible, !isEarlySplash { armFirstFrameEnd() }
  }

  override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
    super.order(place, relativeTo: otherWin)
    if place != .out, isVisible, !isEarlySplash { armFirstFrameEnd() }
  }

  private func armFirstFrameEnd() {
    guard !firstFrameCommitted, firstFrameObserver == nil else { return }
    let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_100) {
      [weak self] _, _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.firstFrameCommitted = true
        self.firstFrameObserver = nil
      }
    }
    guard let observer else { return }
    firstFrameObserver = observer
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
  }

  /// Held back while a mini-window from another app or ⌥⌘N's bar comes forward (`ActivationStandIn`).
  var heldForMiniWindow = false
  override var canBecomeMain: Bool { !isClosed && !heldForMiniWindow && !MiniWindowRegistry.handingKeyboardBack }
}

extension NSWindow {
  /// The title bar's zoom button. While a fig light's button is in the window (`NativeZoomButtonNSView`),
  /// `standardWindowButton(.zoomButton)` answers with that one instead.
  var titleBarZoomButton: NSButton? {
    guard let zoom = standardWindowButton(.zoomButton) else { return nil }
    return standardWindowButton(.closeButton)?.superview?.subviews.first { type(of: $0) == type(of: zoom) } as? NSButton ?? zoom
  }

  func setStandardButtonsHidden(_ hidden: Bool) {
    for button in [standardWindowButton(.closeButton), standardWindowButton(.miniaturizeButton), titleBarZoomButton] {
      button?.isHidden = hidden
    }
  }
}
