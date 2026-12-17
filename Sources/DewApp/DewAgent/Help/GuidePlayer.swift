import AppKit
import DewCore
import Observation

/// Plays a Help guide (`Guide`): for each step, a box on the
/// control it names (in `dew point`'s style, in Dew Agent's color) and a card beside it that says what to do, its notch
/// towards the box, and Dew moves on by itself once the step's condition holds. Dew Agent starts one (its Show me),
/// and so does a Dew team reply's Show me in a report (`ReportShowPlayer`).
///
/// - The box is drawn by a click-through window over the window the control is in: the guide's window or one of its own
///   (a popover, a panel), never another browser window. The person clicks the real control: pointing never clicks.
/// - The card is a panel that never takes the keyboard, so typing goes on in Lazy Search; it sits clear of the control,
///   and of Lazy Search's results while they show. Next moves on (running the next step's `open`), End or Esc ends; Esc
///   only in the guide's window with nothing else to take it (a Dew panel, a field, the page).
/// - A step whose condition already holds when it starts is passed. A control that isn't on screen is brought out:
///   a hidden top bar or sidebar shows (as hovering their edge does) until the step moves on; still not there, the card
///   says so and offers Next.
/// - Only changes in the guide's own window count, and nothing moves on while Dew isn't in front. The guide ends with its
///   window.
@MainActor
final class GuidePlayer {
  static let shared = GuidePlayer()

  private(set) var guide: Guide?
  private(set) var stepIndex = 0
  /// The state when the current step started: its conditions compare against it.
  private var start = GuideState()
  private weak var app: AppState?
  private weak var env: CommandEnvironment?
  private var timer: Timer?
  private var keyMonitor: Any?
  private var markWindow: GuideMarkWindow?
  private var cardPanel: GuideCardPanel?
  private let card = GuideCardModel()
  /// When the step's control was last missing; the card says it can't find it after a moment.
  private var missingSince: Date?
  /// The step is done: ✓, then the next one.
  private var doneAt: Date?
  /// Lazy Search was open at some point during this step (`page.opened` counts only a page opened from it).
  private var sawCommandBar = false
  /// When the conditions were last read.
  private var lastConditions: Date?
  private struct Drawn: Equatable { var screen: NSRect?; var panel: NSRect?; var done: Bool; var index: Int; var missing: Bool }
  private var appActivity: [NSObjectProtocol] = []
  /// What was last drawn, to skip laying out again when nothing changed.
  private var lastDrawn: Drawn?
  private var windowClosing: NSObjectProtocol?
  /// Where the player drew last (read by the E2E tests): the control's frame on screen, and the card's.
  private(set) var pointedAt: (id: String, screen: NSRect)?
  var cardFrame: NSRect? { cardPanel?.isVisible == true ? cardPanel?.frame : nil }
  /// The edge of the card its notch is on (towards the box), nil without one.
  var cardNotchEdge: GuideCardPlacement.Edge? { cardFrame == nil ? nil : card.notch?.edge }
  var isPlaying: Bool { guide != nil }
  /// What the guide draws now, in screen coordinates (its box and its card): agents' point cards keep clear of them.
  var drawn: [NSRect] {
    [markWindow?.screenBox, cardPanel.flatMap { $0.isVisible ? $0.frame : nil }].compactMap { $0 }
  }
  /// The step's ✓ shows (read by the E2E tests).
  var stepDone: Bool { isPlaying && card.done }
  /// The last card says Done.
  var isFinishing: Bool { isPlaying && card.finished }
  /// What the card says now (read by the E2E tests).
  var cardNote: String { card.note }
  /// The step is being passed because it was already so ("This page is already pinned"): if that stops being so before
  /// it moves on (a click on the lock unpinned the page), the step is back on.
  private var passingAsAlready = false
  /// The note the card shows, as written (with `{overrideKey}`): a step's, or its `already`.
  private var shownNote = ""

  /// The person's keys for a command, as notes show them ("⌥⌘S"); nil when it has none.
  static func keys(_ id: CommandID, env: CommandEnvironment?) -> String? { env?.shortcuts.glyphs(for: id) }

  /// A step's note as the card shows it: the person's keys, and the one override key set now (as the chat's card).
  private func noteText(_ note: String) -> String { Guide.shown(note, env: env) }

  // MARK: Playing

  /// Whose card it is and how it ends: Help's (Dew Agent's Show me), or the Dew team's from a report's reply
  /// (`ReportShowPlayer`), which says when a missing control shows and is done once the control is clicked.
  struct Look {
    var byline = "Help"
    /// What the card says while the control can't be found; nil for Help's line.
    var missingNote: String?
    /// A click on the control does the step (a control with no state to wait for).
    var doneOnClick = false
    static let help = Look()
  }

  private(set) var look = Look.help
  private var clickMonitor: Any?

  func play(_ guide: Guide, app: AppState, env: CommandEnvironment, look: Look = .help) {
    end()
    self.guide = guide
    self.app = app
    self.env = env
    self.look = look
    card.byline = look.byline
    card.missingNote = look.missingNote
    card.title = guide.title
    card.total = guide.steps.count
    card.next = { [weak self] in self?.next() }
    card.end = { [weak self] in self?.end() }
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, event.keyCode == 53, self.isPlaying, self.escapeEndsGuide(event) else { return event }
      self.end()
      return nil
    }
    if look.doneOnClick {
      // Pointer action: none — plumbing: the click goes on to the control; it only marks the step done.
      clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
        self?.clicked(at: event.window.map { $0.convertPoint(toScreen: event.locationInWindow) } ?? NSEvent.mouseLocation)
        return event
      }
    }
    windowClosing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: app.window, queue: .main) {
      [weak self] _ in MainActor.assumeIsolated { self?.end() }
    }
    // Nothing runs while Dew is in the back: the timer stops, and starts again when it's in front.
    appActivity = [
      NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.pause() }
      },
      NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.resume() }
      },
    ]
    begin(0)
    if NSApp.isActive { resume() } else { pause() }
  }

  /// 6 times a second: the conditions, finding the control, drawing. While a mouse button is down it runs 30 times a
  /// second, so the box follows a dragged control (it trailed a dragged row at 6), then slows down again.
  private func resume() {
    guard isPlaying, timer == nil else { return }
    schedule(fast: NSEvent.pressedMouseButtons != 0)
    tickNow()
  }

  /// Whether the timer runs 30 times a second (a mouse button was down at the last tick), and how many ticks ran: the
  /// cost test reads both.
  private(set) var fast = false
  private(set) var ticks = 0

  private func schedule(fast: Bool) {
    timer?.invalidate()
    self.fast = fast
    timer = Timer.scheduledTimer(withTimeInterval: fast ? 1.0 / 30 : 0.15, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
  }

  /// A tick that does the full work now (a step starting, Dew back in front), not waiting for its turn.
  private func tickNow() {
    lastConditions = nil
    tick()
  }

  private func pause() {
    timer?.invalidate()
    timer = nil
    markWindow?.orderOut(nil)
    cardPanel?.orderOut(nil)
    pointedAt = nil
    lastDrawn = nil
  }

  /// Next: the step is left as it is and the next one starts (its `open` runs); after the last, the guide is done.
  func next() {
    guard let guide else { return }
    if stepIndex + 1 < guide.steps.count { begin(stepIndex + 1) } else { finish() }
  }

  /// A click on the box's control (`Look.doneOnClick`): the step is done, its ✓, then the guide ends.
  private func clicked(at point: NSPoint) {
    guard let box = pointedAt?.screen, box.contains(point), doneAt == nil, !card.finished else { return }
    card.done = true
    doneAt = Date()
  }

  func end() {
    timer?.invalidate()
    timer = nil
    appActivity.forEach { NotificationCenter.default.removeObserver($0) }
    appActivity = []
    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    keyMonitor = nil
    if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
    clickMonitor = nil
    if let windowClosing { NotificationCenter.default.removeObserver(windowClosing) }
    windowClosing = nil
    release()
    markWindow?.orderOut(nil)
    cardPanel?.orderOut(nil)
    lastDrawn = nil
    guide = nil
    pointedAt = nil
    doneAt = nil
    missingSince = nil
  }

  /// Esc ends the guide only when nothing else would take it: in the guide's window while it's key, with no Dew panel
  /// open (Lazy Search, Settings, a sheet close first), no field with the keyboard (a rename, Find, a popover's name) and
  /// not the page (its own Esc, a video). Otherwise it goes on as if there were no guide.
  private func escapeEndsGuide(_ event: NSEvent) -> Bool {
    guard let app, let env, let window = app.window, event.window === window, window.isKeyWindow, env.modals.modal == nil else { return false }
    let responder = window.firstResponder
    if responder is NSText { return false }
    if let view = responder as? NSView {
      let pages = [app.mainPaneTab, app.currentWorkspace?.secondaryTab].compactMap { $0 }.compactMap { app.runtime.browser(for: $0)?.view }
      if pages.contains(where: { view === $0 || view.isDescendant(of: $0) }) { return false }
    }
    return true
  }

  private func begin(_ index: Int) {
    guard let guide, let env, index < guide.steps.count else { return }
    release()
    stepIndex = index
    doneAt = nil
    missingSince = nil
    sawCommandBar = false
    passingAsAlready = false
    let step = guide.steps[index]
    card.index = index
    card.finished = false
    card.missing = false
    shownNote = step.note
    card.note = noteText(step.note)
    card.done = false
    // Already true as it starts (Lazy Search is open, the side page shows a page): passed, with its ✓, and its `open`
    // isn't run (it would leave Lazy Search open for nothing).
    let condition = try? GuideCondition.parse(step.until).get()
    let before = state()
    // A page already pinned: Keep a page's lock step says so instead of asking for the click that would unlock it.
    let alreadyPinned = condition == .pagePinned && before.frontPagePinned
    if let condition, alreadyPinned || before.alreadyDone(condition, isShown: { self.locate($0) != nil }) {
      start = before
      passingAsAlready = alreadyPinned
      if let already = step.already { shownNote = already; card.note = noteText(already) }
      card.done = true
      // Long enough to read a note that says it's already so.
      doneAt = Date().addingTimeInterval(step.already == nil ? 0 : 2.2)
      tickNow()
      return
    }
    if let open = step.open { env.run(CommandID(open)) }
    start = state()
    tickNow()
  }

  private func finish() {
    guard let guide else { return }
    release()
    card.finished = true
    card.done = true
    card.note = noteText(guide.done ?? "")
    pointedAt = nil
    markWindow?.orderOut(nil)
    layoutCard(near: nil)
    let shownFor: TimeInterval = guide.done == nil ? 1.6 : 3.5
    DispatchQueue.main.asyncAfter(deadline: .now() + shownFor) { [weak self] in
      guard let self, self.card.finished, self.guide?.id == guide.id else { return }
      self.end()
    }
  }

  // MARK: Each moment

  private func tick() {
    ticks += 1
    guard let guide, let app, let window = app.window else {
      // The window (or its app) is gone: so is the guide.
      if isPlaying { end() }
      return
    }
    guard !card.finished, stepIndex < guide.steps.count else { return }
    // Paused while Dew isn't in front (or the window is minimized): nothing moves on, nothing is drawn.
    guard NSApp.isActive, window.isVisible, !window.isMiniaturized else {
      markWindow?.orderOut(nil)
      cardPanel?.orderOut(nil)
      pointedAt = nil
      lastDrawn = nil
      return
    }
    let step = guide.steps[stepIndex]
    // The page was unpinned while the card said it was already pinned: the lock step is back, waiting for a lock.
    if passingAsAlready, let env, !(app.mainPaneTab?.pinned ?? false) {
      passingAsAlready = false
      doneAt = nil
      card.done = false
      shownNote = step.note
      card.note = noteText(step.note)
      start = state()
    }
    // The override key switched while its note shows (the step's, or its `already`): the note names the one set now.
    if shownNote.contains(Guide.overrideKeyToken) {
      let note = noteText(shownNote)
      if card.note != note { card.note = note; lastDrawn = nil }
    }
    // Faster while a mouse button is down (a drag), back to 6 times a second after.
    let held = NSEvent.pressedMouseButtons != 0
    if held != fast, timer != nil { schedule(fast: held) }
    // The conditions 6 times a second whatever the rate.
    let now = Date()
    let readConditions = lastConditions.map { now.timeIntervalSince($0) >= 0.14 } ?? true
    if readConditions { lastConditions = now }
    if let doneAt {
      if Date().timeIntervalSince(doneAt) > 0.6 { next() }
      else { draw(step) }
      return
    }
    if readConditions, case .success(let condition) = GuideCondition.parse(step.until),
       state().holds(condition, since: start, isShown: { self.locate($0) != nil }) {
      card.done = true
      doneAt = Date()
    }
    draw(step)
  }

  private func draw(_ step: Guide.Step) {
    guard let app else { return }
    // (An anchor renamed since the guide was written: its new name, `UIAnchors.renamed`.)
    let id = Guide.anchor(UIAnchors.current(step.point).id, front: app.mainPaneTab?.id.uuidString)
    if let id {
      // A hidden top bar or sidebar shows as hovering its edge would show it, until the step moves on.
      let hidden = DewUIPointer.hiddenChrome(id, app: app)
      if hidden.topBar { app.layout.guideHoldsTopBar = true }
      if hidden.sidebar { app.layout.guideHoldsSidebar = true }
    }
    // A control in a closed sheet over Settings: the row whose button opens it (`UIAnchors.openedFrom`).
    let found = id.flatMap { locate($0) ?? UIAnchors.openedFrom[$0].flatMap(locate) }
    // Lazy Search's panel, while it's open, is part of where the card may go.
    let panel = app.commandSystem?.currentLazySearchModel != nil ? locate("commandBar.panel")?.screen : nil
    if let found {
      missingSince = nil
      // The card is observed: write only a change, or its view runs again on every timer tick.
      if card.missing { card.missing = false }
      // Nothing moved and the card says the same: nothing to lay out again.
      let drawn = Drawn(screen: found.screen, panel: panel, done: card.done, index: stepIndex, missing: false)
      if drawn == lastDrawn, cardPanel?.isVisible == true, markWindow?.isVisible == true {
        pointedAt = (found.id, found.screen)
        return
      }
      lastDrawn = drawn
      pointedAt = (found.id, found.screen)
      // The card first: the arrow starts from where it is now.
      layoutCard(near: found.screen)
      showMark(over: found.window, box: found.screen)
    } else {
      pointedAt = nil
      markWindow?.orderOut(nil)
      if missingSince == nil { missingSince = Date() }
      let missing = Date().timeIntervalSince(missingSince ?? Date()) > 1.2
      if card.missing != missing { card.missing = missing }
      // The card where it was and saying the same: not measured again.
      let drawn = Drawn(screen: nil, panel: panel, done: card.done, index: stepIndex, missing: card.missing)
      guard drawn != lastDrawn || cardPanel?.isVisible != true else { return }
      lastDrawn = drawn
      layoutCard(near: nil)
    }
  }

  /// Puts back what the step brought out.
  private func release() {
    app?.layout.guideHoldsTopBar = false
    app?.layout.guideHoldsSidebar = false
  }

  // MARK: Where things are

  /// The anchor (`{front}` filled in) on screen, in the guide's window or one of its own (`DewUIPointer.locate`).
  private func locate(_ anchor: String) -> (id: String, window: NSWindow, screen: NSRect)? {
    guard let app, let main = app.window, let id = Guide.anchor(UIAnchors.current(anchor).id, front: app.mainPaneTab?.id.uuidString),
          let found = DewUIPointer.locate(id, main: main) else { return nil }
    return (id, found.window, found.screen)
  }

  /// What the conditions read, in the guide's window (a setting only when the step's condition is about it).
  private func state() -> GuideState {
    var state = GuideState()
    guard let app, let env else { return state }
    state.commandBarOpen = app.commandSystem?.currentLazySearchModel != nil
    if state.commandBarOpen { sawCommandBar = true }
    state.commandBarSeenOpen = sawCommandBar
    state.commandBarChoices = env.lazySearchChoices
    let front = app.mainPaneTab
    state.frontPage = front?.id.uuidString
    state.frontPageAddress = front?.url?.absoluteString
    state.frontPagePinned = front?.pinned ?? false
    // The right panel shows a page (Dew Agent's chat, the cheat sheet and extensions use it too).
    state.sidePageOpen = app.rightPanel.showing && app.rightPanel.sideViewType == .sideWebView
    state.sidePageFilled = app.splitScreenShowsSideTab
    state.workspaceCount = app.library.workspaces.count
    state.workspaceIDs = Set(app.library.workspaces.map(\.id.uuidString))
    state.workspace = app.currentWorkspace?.id.uuidString
    state.workspaceName = app.currentWorkspace?.title
    state.workspaceProfile = app.currentWorkspace?.profileID?.uuidString ?? "default"
    if let guide, stepIndex < guide.steps.count, case .settingChanged(let key)? = try? GuideCondition.parse(guide.steps[stepIndex].until).get(),
       let setting = DewSettings.setting(key) {
      state.settings[key] = setting.get(env)
    }
    state.shortcutsRevision = env.shortcuts.revision
    return state
  }

  // MARK: Drawing

  private func showMark(over window: NSWindow, box: NSRect) {
    let mark = markWindow ?? GuideMarkWindow()
    markWindow = mark
    DewUIPointer.showMark(mark, over: window, box: box, done: card.done)
  }

  /// The card beside `target` (screen), clear of it and of Lazy Search's results; centered near the window's top when
  /// there's nothing to point at.
  private func layoutCard(near target: NSRect?) {
    guard let app, let window = app.window else { return }
    let panel = cardPanel ?? GuideCardPanel(model: card, palette: app.palette)
    cardPanel = panel
    var avoid: [NSRect] = []
    // Lazy Search's panel, its field and the results under it, as tall as they are now.
    if let panel = locate("commandBar.panel")?.screen { avoid.append(panel.insetBy(dx: -8, dy: -8)) }
    let (frame, notch) = DewUIPointer.card(size: panel.fittingSize, near: target, in: window, avoid: avoid)
    if card.notch?.edge != notch?.edge || card.notch?.offset != notch?.offset { card.notch = notch }
    panel.level = NSWindow.Level(rawValue: (markWindow?.level.rawValue ?? NSWindow.Level.normal.rawValue + 1) + 1)
    if panel.frame != frame { panel.setFrame(frame, display: true) }
    if !panel.isVisible { panel.orderFront(nil) }
  }
}

// MARK: - Windows

/// The box: a see-through window over the window the control is in, clicks going through.
final class GuideMarkWindow: NSPanel {
  /// How far the box sits out from the control.
  static let outset: CGFloat = 4
  private let model = GuideMarkModel()

  init() {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    ignoresMouseEvents = true
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    animationBehavior = .none
    collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .transient]
    // The box's view (`GuideMarkView`).
    contentView = Self.makeContent(model)
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  /// The box in screen coordinates while it shows.
  var screenBox: NSRect? {
    guard isVisible, model.box != .zero else { return nil }
    return NSRect(x: frame.minX + model.box.minX, y: frame.maxY - model.box.maxY, width: model.box.width, height: model.box.height)
  }

  /// `box` in screen coordinates, in `color` (Dew Agent's for guides, the agent's for its points).
  func show(box: NSRect, done: Bool, color: NSColor = GuideMarkModel.dewAgent) {
    let r = box.insetBy(dx: -GuideMarkWindow.outset, dy: -GuideMarkWindow.outset)
    let newBox = CGRect(x: r.minX - frame.minX, y: frame.maxY - r.maxY, width: r.width, height: r.height)
    if model.box != newBox { model.box = newBox }
    if model.done != done { model.done = done }
    if model.color != color { model.color = color }
  }
}

/// The card: a panel that never becomes key (typing stays in Lazy Search or the page), its buttons clickable at once.
final class GuideCardPanel: NSPanel {
  /// Room around the card's glass for its notch and shadow.
  static let inset: CGFloat = GuideCardShape.depth + 5

  init(model: GuideCardModel, palette: Palette) {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    animationBehavior = .none
    becomesKeyOnlyIfNeeded = true
    collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .transient]
    // Its buttons take the first click.
    contentView = Self.makeContent(model, palette: palette)
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  var fittingSize: NSSize { contentView?.fittingSize ?? NSSize(width: 300, height: 110) }
}

// MARK: - Views

@MainActor @Observable
final class GuideMarkModel {
  /// Dew Agent's color, the box's for guides: one instance, so a box shown again in it isn't a change.
  nonisolated static let dewAgent = BrandColor.fig.nsColor
  var box: CGRect = .zero
  var done = false
  /// The box's color.
  var color: NSColor = GuideMarkModel.dewAgent
}

@MainActor @Observable
final class GuideCardModel {
  /// Whose card: "Help", or "Dew team" (`GuidePlayer.Look`).
  var byline = "Help"
  /// What it says while the control can't be found, when not Help's line.
  var missingNote: String?
  var title = ""
  var note = ""
  var index = 0
  var total = 1
  /// The step's condition holds: ✓.
  var done = false
  /// The step's control can't be found.
  var missing = false
  /// The last step is done: the card says Done (and the guide's closing line).
  var finished = false
  /// The notch on the edge towards the control, and how far along it (`GuideCardPlacement.notch`); nil with nothing
  /// to point at.
  var notch: (edge: GuideCardPlacement.Edge, offset: CGFloat)?
  @ObservationIgnored var next: () -> Void = {}
  @ObservationIgnored var end: () -> Void = {}
}

/// The card's outline (`GuideCardPlacement.notch`'s room): a rounded rectangle with a notch on the edge towards the
/// control, its tip slightly rounded, one shape so the glass, outline and shadow follow it without a seam. Its path is
/// `GuideCardGlass.path`, a `CGPath`; the player places the card with these sizes.
struct GuideCardShape: Sendable {
  static let depth: CGFloat = 9
  static let halfBase: CGFloat = 10
  var radius: CGFloat = Metrics.tabRowCornerRadius
  var notch: (edge: GuideCardPlacement.Edge, offset: CGFloat)?
}

// The guide's box and card in AppKit and Core Animation (`GuideMarkView`, `GuideCardView`, `GuideCardGlass` and
// `GuideCardShape`'s path): the player's windows (GuidePlayer.swift) are given these views.

extension GuideMarkWindow {
  static func makeContent(_ model: GuideMarkModel) -> NSView { GuideMarkView(model: model) }
}

extension GuideCardPanel {
  static func makeContent(_ model: GuideCardModel, palette: Palette) -> NSView { GuideCardView(model: model, palette: palette) }
}

/// The box (`GuideMarkView`): the corner brackets (2.5 pt, round) in the model's color (Dew Agent's for guides, an agent's
/// for its points, `UIPointPlayer`) on a fill of it (6 %, 18 % once the
/// step is done), r = min(8, half the box's height), with a glow of the color at 35 % (4 pt) round both. The card points
/// at it with its notch (`GuideCardGlass`); there's no arrow. Laid out top-down from the window's top left.
@MainActor
final class GuideMarkView: NSView {
  private let model: GuideMarkModel
  private struct Shown: Equatable {
    var box: CGRect = .zero
    var done = false
    var color: NSColor = GuideMarkModel.dewAgent
  }
  private var shown = Shown()
  private var observation: StateObservation?
  /// What the paths (and their shadow paths) were last made for, so a layout that doesn't move the box keeps them.
  private var drawnBox: CGSize?
  /// The fill and brackets together, the glow round both: each part carries its own shadow with a `shadowPath` (the
  /// fill's at the fill's opacity, so the glow through its 6 % stays as faint), not the group's, so Core Animation
  /// doesn't read the shapes' pixels back for it. The bracket's glow lies over the fill, but both are Dew Agent's color,
  /// so it looks the same.
  private let mark = StillLayer()
  private let fill = StillShapeLayer()
  private let brackets = StillShapeLayer()

  init(model: GuideMarkModel) {
    self.model = model
    super.init(frame: .zero)
    wantsLayer = true
    for l in [fill, brackets] {
      l.shadowRadius = 4
      l.shadowOffset = .zero
    }
    brackets.shadowOpacity = 1
    mark.addSublayer(fill)
    mark.addSublayer(brackets)
    layer?.addSublayer(mark)
    brackets.fillColor = nil
    brackets.lineCap = .round
    brackets.lineJoin = .round
    brackets.lineWidth = 2.5
    shown = read()
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = self.read()
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  private func read() -> Shown { Shown(box: model.box, done: model.done, color: model.color) }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let color = shown.color.cgColor(in: effectiveAppearance)
    let box = shown.box
    let radius = min(8, box.height / 2)
    let local = CGRect(origin: .zero, size: box.size)
    let glow = shown.color.withAlphaComponent(0.35).cgColor(in: effectiveAppearance)
    let fillOpacity: CGFloat = shown.done ? 0.18 : 0.06
    mark.frame = box
    fill.frame = local
    brackets.frame = local
    if drawnBox != box.size {
      drawnBox = box.size
      let rounded = Shapes.continuous(local, radius: radius)
      fill.path = rounded
      fill.shadowPath = rounded
      let corners = AgentShapes.brackets(in: local, radius: radius)
      brackets.path = corners
      brackets.shadowPath = corners.copy(strokingWithWidth: brackets.lineWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)
        .normalized()
    }
    fill.fillColor = shown.color.withAlphaComponent(fillOpacity).cgColor(in: effectiveAppearance)
    fill.shadowColor = glow
    fill.shadowOpacity = Float(fillOpacity)
    brackets.shadowColor = glow
    brackets.strokeColor = color
  }
}

/// The card (`GuideCardView`): on the agent's glass in Dew Agent's color in the card's notched shape (`GuideCardGlass`,
/// its notch towards the control), 300 pt wide with 12 pt inside and `GuideCardPanel.inset` round it (room for the notch
/// and the shadow); a dot and "Help · <title>" (11 pt semibold, Dew Agent's color, one line), 8 pt under it the step's
/// words (13 pt semibold) or "Can't find that here. Next goes on without it.", and a row: ✓ once done, "Step n of m"
/// (11 pt, gray, even digits), then the small Next (Done on the last step) and "End  esc" buttons. Once the guide is
/// done: ✓ Done (13 pt semibold) and the guide's closing words (13 pt). Its buttons take the first click.
@MainActor
final class GuideCardView: NSView {
  private let model: GuideCardModel
  private struct Shown: Equatable {
    var byline = "Help"
    var missingNote: String?
    var title = ""
    var note = ""
    var index = 0
    var total = 1
    var done = false
    var missing = false
    var finished = false
    /// `GuideCardModel.notch`, apart (a tuple isn't Equatable): the edge, nil without one, and how far along it.
    var notchEdge: GuideCardPlacement.Edge?
    var notchOffset: CGFloat = 0
  }
  private var shown = Shown()
  private var observation: StateObservation?

  private let glass: GuideCardGlass
  private let dot = StillLayer()
  private let header = Label(labelWithString: "")
  private let note = WrapLabel(wrappingLabelWithString: "")
  private let doneLabel = Label(labelWithString: "Done")
  private let step = Label(labelWithString: "")
  private let check = StillLayer()
  private let nextButton: FirstClickButton
  private let endButton: FirstClickButton
  private var targets: [Target] = []

  private static let width: CGFloat = 300
  private static let inset: CGFloat = 12
  private static let outside: CGFloat = GuideCardPanel.inset
  private static let spacing: CGFloat = 8
  private static let rowSpacing: CGFloat = 6

  init(model: GuideCardModel, palette: Palette) {
    self.model = model
    glass = GuideCardGlass(palette: palette)
    nextButton = FirstClickButton(title: "Next", target: nil, action: nil)
    endButton = FirstClickButton(title: "End", target: nil, action: nil)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(glass)
    dot.cornerRadius = 3.5
    layer?.addSublayer(dot)
    dot.zPosition = 6
    header.font = DewType.font(11, weight: .semibold)  // its runs are set by `apply`, again at each Text size
    header.textColor = .dewAgent
    header.lineBreakMode = .byTruncatingTail
    header.maximumNumberOfLines = 1
    note.textColor = .labelColor
    DewType.track(doneLabel, 13, weight: .semibold)
    doneLabel.textColor = .labelColor
    step.font = DewType.font(11, design: .monospacedDigit)  // its runs are set by `apply`, again at each Text size
    step.textColor = .secondaryLabelColor
    check.zPosition = 6
    layer?.addSublayer(check)
    let actions: [(NSButton, @MainActor () -> Void)] = [(nextButton, { [weak model] in model?.next() }), (endButton, { [weak model] in model?.end() })]
    for (button, run) in actions {
      let target = Target(run)
      targets.append(target)
      button.target = target
      button.action = #selector(Target.fire)
      button.bezelStyle = .push
      button.controlSize = .small
    }
    DewType.track(nextButton, NSFont.systemFontSize(for: .small))
    // "End" and a gray "  esc" (its own runs: made again at each Text size, never tracked).
    let endTitle: @MainActor () -> NSAttributedString = {
      let small = DewType.font(NSFont.systemFontSize(for: .small))
      let end = NSMutableAttributedString(string: "End", attributes: [.font: small, .foregroundColor: NSColor.labelColor])
      end.append(NSAttributedString(string: "  esc", attributes: [.font: small, .foregroundColor: NSColor.secondaryLabelColor]))
      return end
    }
    endButton.attributedTitle = endTitle()
    endButton.setAccessibilityLabel("End  esc")
    for view in [header, note, doneLabel, step, nextButton, endButton] as [NSView] { addSubview(view) }
    ViewAnchors.tag(nextButton, "guide.next")
    ViewAnchors.tag(endButton, "guide.end")
    ViewAnchors.tag(self, "guide.card")
    shown = read()
    apply()
    // A Text size change: the card's words at the new size (its runs made again), measured and placed again.
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      self.endButton.attributedTitle = endTitle()
      self.apply()
      self.agentTextSizeRelayout()
    }
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = self.read()
      self.apply()
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  @MainActor
  private final class Target: NSObject {
    let run: @MainActor () -> Void
    init(_ run: @escaping @MainActor () -> Void) { self.run = run }
    @objc func fire() { run() }
  }

  private final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  }

  private func read() -> Shown {
    Shown(byline: model.byline, missingNote: model.missingNote, title: model.title, note: model.note, index: model.index, total: model.total, done: model.done,
          missing: model.missing, finished: model.finished, notchEdge: model.notch?.edge, notchOffset: model.notch?.offset ?? 0)
  }

  /// The words and which parts show, from `shown`.
  private func apply() {
    header.setIfChanged(NSAttributedString(string: "\(shown.byline) · \(shown.title)", attributes: [
      .font: DewType.font(11, weight: .semibold), .foregroundColor: NSColor.dewAgent]))
    let words = shown.finished ? shown.note : (shown.missing ? (shown.missingNote ?? "Can't find that here. Next goes on without it.") : shown.note)
    note.setIfChanged(NSAttributedString(string: words, attributes: [
      .font: DewType.font(13, weight: shown.finished ? .regular : .semibold), .foregroundColor: NSColor.labelColor]))
    note.isHidden = shown.finished && shown.note.isEmpty
    doneLabel.isHidden = !shown.finished
    for view in [step, nextButton, endButton] as [NSView] { view.isHidden = shown.finished }
    step.setIfChanged(NSAttributedString(string: shown.total > 1 ? "Step \(shown.index + 1) of \(shown.total)" : "", attributes: [
      .font: DewType.font(11, design: .monospacedDigit), .foregroundColor: NSColor.secondaryLabelColor]))
    let nextTitle = shown.index + 1 < shown.total ? "Next" : "Done"
    if nextButton.title != nextTitle { nextButton.title = nextTitle }
    glass.notch = shown.notchEdge.map { ($0, shown.notchOffset) }
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  private var contentWidth: CGFloat { Self.width - 2 * Self.inset }

  private func wrapHeight(_ label: NSTextField) -> CGFloat {
    ceil(label.sizeThatFits(NSSize(width: contentWidth + 4, height: .greatestFiniteMagnitude)).height)
  }

  /// The ✓ at 13 pt (the card's body size) in Dew Agent's color.
  private func checkImage() -> SymbolImages.Rendered? {
    SymbolImages.image("checkmark.circle.fill", pointSize: DewType.icon(13), color: .dewAgent, appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2)
  }

  /// Each part's place, top-down from the card's top left (outside margin included).
  private struct Places {
    var header: CGFloat = 0, headerHeight: CGFloat = 0
    var note: CGFloat = 0, noteHeight: CGFloat = 0
    var row: CGFloat = 0, rowHeight: CGFloat = 0
    var height: CGFloat = 0
  }

  /// What the card's places depend on: the words and parts shown, and the appearance and scale they're measured in (the
  /// width is fixed). The player asks for the card's size every 0.15 s while a guide plays; it's measured again (text
  /// layout, the buttons' sizes) only when one of these changes.
  private struct PlacesKey: Equatable {
    var shown: Shown
    var appearance: NSAppearance.Name
    var scale: CGFloat
  }
  private var measured: (key: PlacesKey, places: Places)?

  private func places() -> Places {
    // The notch moves the glass's outline only, not the words: a card that slides along its control isn't measured again.
    var words = shown
    words.notchEdge = nil
    words.notchOffset = 0
    let key = PlacesKey(shown: words, appearance: effectiveAppearance.name, scale: window?.backingScaleFactor ?? 2)
    if let measured, measured.key == key { return measured.places }
    let p = measure()
    measured = (key, p)
    return p
  }

  private func measure() -> Places {
    var p = Places()
    var y = Self.outside + Self.inset
    p.header = y
    p.headerHeight = max(7, ceil(header.intrinsicContentSize.height))
    y += p.headerHeight + Self.spacing
    if shown.finished {
      // ✓ Done, then the closing words.
      p.row = y
      p.rowHeight = max(ceil(doneLabel.intrinsicContentSize.height), checkImage()?.size.height ?? 0)
      y += p.rowHeight
      if !note.isHidden {
        y += Self.spacing
        p.note = y
        p.noteHeight = wrapHeight(note)
        y += p.noteHeight
      }
    } else {
      p.note = y
      p.noteHeight = wrapHeight(note)
      y += p.noteHeight + Self.spacing
      p.row = y
      p.rowHeight = max(nextButton.fittingSize.height, endButton.fittingSize.height, ceil(step.intrinsicContentSize.height),
                        shown.done ? checkImage()?.size.height ?? 0 : 0)
      y += p.rowHeight
    }
    p.height = y + Self.inset + Self.outside
    return p
  }

  /// What the player sizes its panel to (`GuideCardPanel.fittingSize`): the card as the model is now (read here, not in
  /// `layout()`).
  override var fittingSize: NSSize {
    let now = read()
    if now != shown {
      shown = now
      apply()
      observation?.resync()
    }
    return NSSize(width: Self.width + 2 * Self.outside, height: places().height)
  }

  override func layout() {
    super.layout()
    let p = places()
    let x = Self.outside + Self.inset
    // The glass's outline with `GuideCardShape.depth` of room round the card for its notch (`.padding(-depth)`).
    let depth = GuideCardShape.depth
    glass.frame = CGRect(x: Self.outside - depth, y: Self.outside - depth, width: Self.width + 2 * depth,
                         height: max(0, bounds.height - 2 * Self.outside) + 2 * depth)
    // The dot and the title, centered on each other.
    dot.frame = CGRect(x: x, y: p.header + (p.headerHeight - 7) / 2, width: 7, height: 7)
    dot.backgroundColor = NSColor.dewAgent.cgColor(in: effectiveAppearance)
    let headerSize = header.intrinsicContentSize
    header.frame = CGRect(x: x + 7 + 6 - 2, y: p.header + (p.headerHeight - headerSize.height) / 2,
                          width: min(headerSize.width, contentWidth - 7 - 6 + 4), height: headerSize.height)
    if !note.isHidden { note.frame = CGRect(x: x - 2, y: p.note, width: contentWidth + 4, height: p.noteHeight) }
    let showsCheck = shown.finished || shown.done
    var cx = x
    if showsCheck, let g = checkImage() {
      check.isHidden = false
      check.contents = g.image
      check.contentsScale = g.scale
      check.frame = CGRect(x: x, y: p.row + (p.rowHeight - g.size.height) / 2, width: g.size.width, height: g.size.height)
      cx = x + g.size.width + Self.rowSpacing
    } else {
      check.isHidden = true
    }
    if shown.finished {
      let s = doneLabel.intrinsicContentSize
      doneLabel.frame = CGRect(x: cx - 2, y: p.row + (p.rowHeight - s.height) / 2, width: s.width, height: s.height)
      return
    }
    let stepSize = step.intrinsicContentSize
    step.frame = CGRect(x: cx - 2, y: p.row + (p.rowHeight - stepSize.height) / 2, width: stepSize.width, height: stepSize.height)
    let endSize = endButton.fittingSize
    let nextSize = nextButton.fittingSize
    let right = x + contentWidth
    endButton.frame = CGRect(x: right - endSize.width, y: p.row + (p.rowHeight - endSize.height) / 2, width: endSize.width, height: endSize.height)
    nextButton.frame = CGRect(x: endButton.frame.minX - Self.rowSpacing - nextSize.width, y: p.row + (p.rowHeight - nextSize.height) / 2,
                              width: nextSize.width, height: nextSize.height)
  }
}

/// `GuideCardGlass`, the card's glass (`MarkerGlass` in the card's notched shape): Liquid Glass cut to the shape through
/// a mask over Apple's glass view, the frame's background over it at the glass fill, Dew Agent's color at 25 %, a 0.75 pt
/// hairline of Dew Agent's color (50 % dark, 35 % light) so the notch reads as the card's, and a soft shadow (black, 45 %
/// dark / 14 % light, blur 3, 1.5 pt down) outside the shape only, reaching 4 pt past its frame. No emboss. Its bounds
/// are the card with `GuideCardShape.depth` of room round it; the path is `GuideCardShape`'s (`Self.path`), made again
/// only when its size or notch changes. The palette's background is read in its observation (a value compared), never
/// in `layout()`.
@MainActor
final class GuideCardGlass: NSView {
  private let palette: Palette
  /// Where the notch is (`GuideCardModel.notch`), set by the card from its own observation.
  var notch: (edge: GuideCardPlacement.Edge, offset: CGFloat)? {
    didSet { if notch?.edge != oldValue?.edge || notch?.offset != oldValue?.offset { needsLayout = true } }
  }
  /// The tint's and hairline's color: Dew Agent's for guides, the agent's on its point's card (`UIPointCardView`).
  var color: NSColor = GuideMarkModel.dewAgent {
    didSet { if color != oldValue { needsLayout = true } }
  }
  private let outerShadow = StillLayer()
  private let shadowMask = StillShapeLayer()
  /// Flipped as the card is: its mask and fill take the card's top-down path. A plain (unflipped) host laid them out
  /// bottom-up, so the glass and fill had the notch on the far edge while the tint and edge had it on the near one.
  private let glassHost = FlippedView()
  private let glassMask = StillShapeLayer()
  private let glass = GlassView()
  private let fill = StillShapeLayer()
  private let tint = StillShapeLayer()
  private let edge = StillShapeLayer()
  private var background: NSColor
  private var observation: StateObservation?
  /// What the paths were last made for.
  private var drawn: (size: CGSize, edge: GuideCardPlacement.Edge?, offset: CGFloat)?

  /// How far the shadow reaches past the glass's frame (`maskedOutside(reach: 4)`).
  private static let reach: CGFloat = 4

  init(palette: Palette) {
    self.palette = palette
    background = palette.background
    super.init(frame: .zero)
    wantsLayer = true
    for l in [outerShadow, shadowMask, glassMask, fill, tint, edge] as [CALayer] {
      l.actions = ["path": NSNull(), "shadowPath": NSNull(), "bounds": NSNull(), "position": NSNull(), "fillColor": NSNull(),
                   "strokeColor": NSNull(), "shadowColor": NSNull(), "shadowOpacity": NSNull()]
    }
    // The shadow: its shape's shadow alone (no contents), cut out where the shape is, so it never shows through the glass.
    outerShadow.shadowColor = NSColor.black.cgColor
    outerShadow.shadowRadius = 3
    shadowMask.fillRule = .evenOdd
    outerShadow.mask = shadowMask
    layer?.addSublayer(outerShadow)
    outerShadow.shadowOffset = Shadow.offset(down: 1.5, for: outerShadow)
    glassHost.wantsLayer = true
    glassHost.layer?.mask = glassMask
    glassHost.addSubview(glass)
    glassHost.layer?.addSublayer(fill)
    fill.zPosition = 1
    addSubview(glassHost)
    tint.zPosition = 4
    layer?.addSublayer(tint)
    edge.fillColor = nil
    edge.lineWidth = 0.75
    edge.zPosition = 5
    layer?.addSublayer(edge)
    observation = StateObservation(value: { [weak self] in self?.palette.background }, changed: { [weak self] _ in
      guard let self else { return }
      self.background = self.palette.background
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// `GuideCardShape.path(in:)` as a `CGPath` (y down): the card, `depth` inside `rect`, a continuous rounded rectangle,
  /// and the notch's triangle on `edge`, `offset` along it from the card's left or top, its base a point inside the edge
  /// and its tip rounded 2.5 pt, as one outline.
  static func path(in rect: CGRect, notch: (edge: GuideCardPlacement.Edge, offset: CGFloat)?,
                   radius: CGFloat = GuideCardShape().radius) -> CGPath {
    let r = rect.insetBy(dx: GuideCardShape.depth, dy: GuideCardShape.depth)
    let body = Shapes.continuous(r, radius: radius)
    guard let notch, r.width > 0, r.height > 0 else { return body }
    let (d, w, o) = (GuideCardShape.depth, GuideCardShape.halfBase, notch.offset)
    let (a, tip, b): (CGPoint, CGPoint, CGPoint)
    switch notch.edge {
    case .top: (a, tip, b) = (CGPoint(x: r.minX + o - w, y: r.minY + 1), CGPoint(x: r.minX + o, y: r.minY - d), CGPoint(x: r.minX + o + w, y: r.minY + 1))
    case .bottom: (a, tip, b) = (CGPoint(x: r.minX + o + w, y: r.maxY - 1), CGPoint(x: r.minX + o, y: r.maxY + d), CGPoint(x: r.minX + o - w, y: r.maxY - 1))
    case .leading: (a, tip, b) = (CGPoint(x: r.minX + 1, y: r.minY + o + w), CGPoint(x: r.minX - d, y: r.minY + o), CGPoint(x: r.minX + 1, y: r.minY + o - w))
    case .trailing: (a, tip, b) = (CGPoint(x: r.maxX - 1, y: r.minY + o - w), CGPoint(x: r.maxX + d, y: r.minY + o), CGPoint(x: r.maxX - 1, y: r.minY + o + w))
    }
    let triangle = CGMutablePath()
    triangle.move(to: a)
    triangle.addArc(tangent1End: tip, tangent2End: b, radius: 2.5)
    triangle.addLine(to: b)
    triangle.closeSubpath()
    return body.union(triangle)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    for l in [outerShadow, shadowMask, glassMask, fill, tint, edge] as [CALayer] { l.frame = bounds }
    glassHost.frame = bounds
    if drawn?.size != bounds.size || drawn?.edge != notch?.edge || drawn?.offset != notch?.offset {
      drawn = (bounds.size, notch?.edge, notch?.offset ?? 0)
      let path = Self.path(in: bounds, notch: notch)
      glassMask.path = path
      fill.path = path
      tint.path = path
      edge.path = path
      outerShadow.shadowPath = path
      let cut = CGMutablePath()
      cut.addRect(bounds.insetBy(dx: -Self.reach, dy: -Self.reach))
      cut.addPath(path)
      shadowMask.path = cut
    }
    let background = background.cgColor(in: appearance)
    glass.frame = bounds
    glass.cornerRadius = Metrics.tabRowCornerRadius
    fill.fillColor = background.copy(alpha: background.alpha * Palette.glassFillOpacity(dark: dark))
    // `AgentPointGlass.tint` (a selected page row's tint).
    tint.fillColor = color.withAlphaComponent(0.25).cgColor(in: appearance)
    edge.strokeColor = color.withAlphaComponent(dark ? 0.5 : 0.35).cgColor(in: appearance)
    outerShadow.shadowOpacity = dark ? 0.45 : 0.14
  }
}
