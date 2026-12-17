import AppKit
import DewCore
import Observation

/// What agents point out in Dew's own UI (`dew point --ui`, Dew Agent's `point` with `ui`): the guide player's box on the
/// control, in the agent's color, with its name and a label or a note on the guide's notched card, and no buttons. It
/// changes nothing and takes no clicks.
///
/// - Up for its time (30 s by default), until the person clicks the control or presses Esc in its window, or the agent
///   points again, clears it, stops or ends its session. One per agent, three in a window (`UIPointBook`).
/// - Drawn only while Dew is in front, and never while the person is answering a question in that window: a page's
///   permission, an agent's, Dew Agent's card, Setup's preview. Held hidden then, back after.
/// - A hidden top bar or sidebar it points into shows while it's up, as for guides.
/// - Followed 6 times a second, 30 while a mouse button is down; nothing runs while none is up.
@MainActor
final class UIPointPlayer {
  static let shared = UIPointPlayer()

  typealias Book = UIPointBook<AgentCallerKey, ObjectIdentifier>

  private(set) var book = Book()
  private struct Look { var agent: String; var color: NSColor }
  private var looks: [AgentCallerKey: Look] = [:]
  private final class WeakApp { weak var app: AppState?; init(_ app: AppState) { self.app = app } }
  private var apps: [ObjectIdentifier: WeakApp] = [:]
  /// What each point's card was placed clear of: placed again when that changes.
  private var avoided: [AgentCallerKey: [NSRect]] = [:]
  private struct Drawing { let mark: GuideMarkWindow; let card: UIPointCardPanel; let model: UIPointCardModel }
  private var drawings: [AgentCallerKey: Drawing] = [:]
  /// The hidden chrome each point holds out, kept until it goes (once shown, it no longer reads as hidden).
  private var holds: [AgentCallerKey: (topBar: Bool, sidebar: Bool)] = [:]
  private var timer: Timer?
  private var fast = false
  private var monitors: [Any] = []
  private var activity: [NSObjectProtocol] = []

  /// Where each point's control is on screen now (the E2E tests read it), and the ones held hidden by a question.
  private(set) var shown: [AgentCallerKey: NSRect] = [:]
  private(set) var held: Set<AgentCallerKey> = []
  /// Timer ticks so far (the cost test reads it).
  private(set) var ticks = 0

  func cardFrame(of key: AgentCallerKey) -> NSRect? {
    drawings[key].flatMap { $0.card.isVisible ? $0.card.frame : nil }
  }

  // MARK: Up and down

  /// Puts `key`'s point up in `app`'s window, in place of its last.
  func put(_ key: AgentCallerKey, in app: AppState, anchor: String, text: String?, note: Bool, agent: String, color: NSColor,
           life: TimeInterval) -> Book.Put {
    let window = ObjectIdentifier(app)
    let result = book.put(Book.Entry(key: key, window: window, anchor: anchor, text: text, note: note, until: Date().addingTimeInterval(life)))
    guard case .placed = result else { return result }
    apps[window] = WeakApp(app)
    looks[key] = Look(agent: agent, color: color)
    holds[key] = nil
    drawings[key]?.model.update(agent: agent, text: text, note: note, color: color)
    // VoiceOver hears it: the box isn't read out.
    let name = UIAnchors.name(anchor) ?? anchor
    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                         userInfo: [.announcement: "\(agent) points at \(name)\(text.map { ": \($0)" } ?? "")", .priority: NSAccessibilityPriorityLevel.high.rawValue])
    start()
    tick()
    return result
  }

  /// Takes down what `keys` put up; answers how many.
  @discardableResult
  func clear(_ keys: Set<AgentCallerKey>) -> Int {
    let cleared = book.clear(keys)
    if cleared > 0 { settle() }
    return cleared
  }

  /// Dew Agent's, when the person asks it something else or its chat closes.
  func clearDewAgent() {
    let keys = Set(book.entries.map(\.key).filter(DewCaller.isDewAgent))
    if !keys.isEmpty { clear(keys) }
  }

  /// Whether the person is answering a question in `app`'s window that only they answer: no agent points there then.
  /// The name on `key`'s card, for E2E.
  func agentName(of key: AgentCallerKey) -> String? { looks[key]?.agent }

  static func isAsking(_ app: AppState) -> Bool {
    // Centered or in the corner.
    let personOnly = app.cards.shownInWindow.contains { modal in
      if modal.isAgentQuestion || modal.isPermissionPrompt { return true }
      if case .setupPreview = modal { return true }
      return false
    }
    // An agent's question on a page (`dew ask-human`; a notice has nothing to press) and a sheet on the window (a file
    // picker, an alert) are the person's to answer too.
    let pageAsks = AgentPresence.shared.questions.values.contains { !$0.isNotice }
    // A needs-you card shown in this window.
    let needsYou = !app.services.needsYou.cards(for: app.services.needsYou.host(of: app)).isEmpty
    return personOnly || pageAsks || needsYou || app.window?.attachedSheet != nil || AgentPresence.shared.dewAgentIsAsking?() == true
  }

  // MARK: Running

  private func start() {
    guard timer == nil else { return }
    schedule(fast: NSEvent.pressedMouseButtons != 0)
    // A click on the control: it's done what it was for. Passed on as it was.
    // Pointer action: none — plumbing: the click goes on to the control
    if let click = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown, handler: { [weak self] event in
      self?.clicked(at: event.window.map { $0.convertPoint(toScreen: event.locationInWindow) } ?? NSEvent.mouseLocation)
      return event
    }) { monitors.append(click) }
    // Esc in a point's window takes that window's down, and goes on to whatever else takes it.
    if let esc = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
      if event.keyCode == 53, let window = event.window { self?.escape(in: window) }
      return event
    }) { monitors.append(esc) }
    activity = [NSApplication.didResignActiveNotification, NSApplication.didBecomeActiveNotification].map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.tick() }
      }
    }
  }

  private func schedule(fast: Bool) {
    timer?.invalidate()
    self.fast = fast
    timer = Timer.scheduledTimer(withTimeInterval: fast ? 1.0 / 30 : 0.15, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
  }

  private func stop() {
    timer?.invalidate()
    timer = nil
    for monitor in monitors { NSEvent.removeMonitor(monitor) }
    monitors = []
    for observer in activity { NotificationCenter.default.removeObserver(observer) }
    activity = []
  }

  private func clicked(at point: NSPoint) {
    let hit = shown.filter { $0.value.insetBy(dx: -GuideMarkWindow.outset, dy: -GuideMarkWindow.outset).contains(point) }.keys
    if !hit.isEmpty { clear(Set(hit)) }
  }

  private func escape(in window: NSWindow) {
    let keys = book.entries.filter { apps[$0.window]?.app?.window === window }.map(\.key)
    if !keys.isEmpty { clear(Set(keys)) }
  }

  /// After points went: their windows hidden, the chrome they held let go, and nothing running once none is up.
  private func settle() {
    for key in drawings.keys where book.entry(of: key) == nil {
      drawings[key]?.mark.orderOut(nil)
      drawings[key]?.card.orderOut(nil)
      drawings[key] = nil
      shown[key] = nil
      avoided[key] = nil
      held.remove(key)
      holds[key] = nil
      looks[key] = nil
    }
    for key in holds.keys where book.entry(of: key) == nil { holds[key] = nil }
    for key in looks.keys where book.entry(of: key) == nil { looks[key] = nil }
    applyHolds()
    if book.entries.isEmpty { stop() }
  }

  /// Each window's top bar and sidebar shown while a point there holds them.
  private func applyHolds() {
    var wanted: [ObjectIdentifier: (topBar: Bool, sidebar: Bool)] = [:]
    for entry in book.entries {
      guard let hold = holds[entry.key] else { continue }
      let was = wanted[entry.window] ?? (false, false)
      wanted[entry.window] = (was.topBar || hold.topBar, was.sidebar || hold.sidebar)
    }
    for (id, weak) in apps {
      guard let app = weak.app else { apps[id] = nil; continue }
      let want = wanted[id] ?? (false, false)
      if app.layout.pointHoldsTopBar != want.topBar { app.layout.pointHoldsTopBar = want.topBar }
      if app.layout.pointHoldsSidebar != want.sidebar { app.layout.pointHoldsSidebar = want.sidebar }
      if wanted[id] == nil, !book.entries.contains(where: { $0.window == id }) { apps[id] = nil }
    }
  }

  private func hide(_ key: AgentCallerKey) {
    drawings[key]?.mark.orderOut(nil)
    drawings[key]?.card.orderOut(nil)
    shown[key] = nil
  }

  private func tick() {
    ticks += 1
    // Gone with their time, or with their window.
    book.expire()
    book.remove { entry in apps[entry.window]?.app.map { $0.isClosed || $0.window == nil } ?? true }
    settle()
    guard !book.entries.isEmpty else { return }
    let held = NSEvent.pressedMouseButtons != 0
    if held != fast { schedule(fast: held) }
    for entry in book.entries {
      guard let app = apps[entry.window]?.app, let window = app.window, NSApp.isActive, window.isVisible, !window.isMiniaturized else {
        hide(entry.key)
        continue
      }
      if Self.isAsking(app) {
        self.held.insert(entry.key)
        hide(entry.key)
        continue
      }
      self.held.remove(entry.key)
      let hidden = DewUIPointer.hiddenChrome(entry.anchor, app: app)
      if hidden.topBar || hidden.sidebar {
        let was = holds[entry.key] ?? (false, false)
        holds[entry.key] = (was.topBar || hidden.topBar, was.sidebar || hidden.sidebar)
        applyHolds()
      }
      guard let found = DewUIPointer.locate(entry.anchor, main: window) else {
        hide(entry.key)
        continue
      }
      draw(entry, at: found.screen, over: found.window, in: window)
    }
  }

  private func draw(_ entry: Book.Entry, at box: NSRect, over window: NSWindow, in main: NSWindow) {
    let look = looks[entry.key] ?? Look(agent: "An agent", color: UIPointing.color(nil).color)
    guard let app = apps[entry.window]?.app else { return }
    let drawing: Drawing
    if let existing = drawings[entry.key] {
      drawing = existing
    } else {
      let model = UIPointCardModel()
      model.update(agent: look.agent, text: entry.text, note: entry.note, color: look.color)
      drawing = Drawing(mark: GuideMarkWindow(), card: UIPointCardPanel(model: model, palette: app.palette), model: model)
      drawings[entry.key] = drawing
    }
    // Clear of the other points' boxes and cards in that window, a playing guide's box and card, and Lazy Search's
    // panel with its results.
    var avoid = book.entries.filter { $0.window == entry.window && $0.key != entry.key }.flatMap { other -> [NSRect] in
      [shown[other.key], cardFrame(of: other.key)].compactMap { $0 }
    }
    avoid += GuidePlayer.shared.drawn
    // Lazy Search's panel only while it's open, as the guide player does: looked for on every tick, it cost each one.
    if app.commandSystem?.currentLazySearchModel != nil, let panel = DewUIPointer.locate("commandBar.panel", main: main)?.screen {
      avoid.append(panel.insetBy(dx: -8, dy: -8))
    }
    let moved = shown[entry.key] != box || !drawing.card.isVisible || avoided[entry.key] != avoid
    shown[entry.key] = box
    avoided[entry.key] = avoid
    DewUIPointer.showMark(drawing.mark, over: window, box: box, done: false, color: look.color)
    guard moved else { return }
    let (frame, notch) = DewUIPointer.card(size: drawing.card.fittingSize, near: box, in: main, avoid: avoid)
    if drawing.model.notch?.edge != notch?.edge || drawing.model.notch?.offset != notch?.offset { drawing.model.notch = notch }
    drawing.card.level = NSWindow.Level(rawValue: drawing.mark.level.rawValue + 1)
    if drawing.card.frame != frame { drawing.card.setFrame(frame, display: true) }
    if !drawing.card.isVisible { drawing.card.orderFront(nil) }
  }
}

// MARK: - The card

/// The point's card: the guide card's notched glass, the agent's name and its label or note. It takes no clicks: the
/// person's click goes to what's under it.
final class UIPointCardPanel: NSPanel {
  init(model: UIPointCardModel, palette: Palette) {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    ignoresMouseEvents = true
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    animationBehavior = .none
    collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .transient]
    // The card's view (`UIPointCardView`, below).
    contentView = Self.makeContent(model, palette: palette)
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  var fittingSize: NSSize { contentView?.fittingSize ?? NSSize(width: 200, height: 40) }
}

@MainActor @Observable
final class UIPointCardModel {
  var agent = ""
  var text: String?
  var note = false
  /// The card's color (`UIPointing.color`).
  var color: NSColor = UIPointing.color(nil).color
  var notch: (edge: GuideCardPlacement.Edge, offset: CGFloat)?

  func update(agent: String, text: String?, note: Bool, color: NSColor) {
    if self.agent != agent { self.agent = agent }
    if self.text != text { self.text = text }
    if self.note != note { self.note = note }
    if self.color != color { self.color = color }
  }
}

// The point's card in AppKit and Core Animation (`UIPointCardView`): the player's panel (UIPointPlayer.swift) shows
// it, beside the player's box (`GuideMarkWindow`, drawn by `GuideMarkView` in the agent's color).

extension UIPointCardPanel {
  static func makeContent(_ model: UIPointCardModel, palette: Palette) -> NSView { UIPointCardView(model: model, palette: palette) }
}

/// The card (`UIPointCardView`): the guide card's notched glass (`GuideCardGlass`) in the agent's color, its notch
/// towards the box, with `GuideCardPanel.inset` round it (room for the notch and the shadow).
///
/// - A label: one line, a 7 pt dot and "<agent> · <label>" (or the agent's name alone) at 12 pt semibold in the agent's
///   color, 6 pt between them, 10 pt inside left and right and 6 pt above and below, as wide as its words.
/// - A note: 280 pt wide, 12 pt inside left and right and 10 pt above and below; the dot and the agent's name at 11 pt
///   semibold, then 4 pt under it the note (13 pt, wrapping).
///
/// It takes no clicks and VoiceOver doesn't read it (`.accessibilityHidden(true)`): the player announces the point.
@MainActor
final class UIPointCardView: NSView {
  private let model: UIPointCardModel
  private struct Shown: Equatable {
    var agent = ""
    var text: String?
    var note = false
    var color: NSColor = GuideMarkModel.dewAgent
    /// `UIPointCardModel.notch`, apart (a tuple isn't Equatable): the edge, nil without one, and how far along it.
    var notchEdge: GuideCardPlacement.Edge?
    var notchOffset: CGFloat = 0
  }
  private var shown = Shown()
  private var observation: StateObservation?

  private let glass: GuideCardGlass
  private let dot = StillLayer()
  private let header = Label(labelWithString: "")
  private let body = WrapLabel(wrappingLabelWithString: "")

  private static let outside: CGFloat = GuideCardPanel.inset
  private static let noteWidth: CGFloat = 280
  private static let dotSize: CGFloat = 7
  private static let dotGap: CGFloat = 6
  private static let spacing: CGFloat = 4

  init(model: UIPointCardModel, palette: Palette) {
    self.model = model
    glass = GuideCardGlass(palette: palette)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(glass)
    dot.cornerRadius = Self.dotSize / 2
    dot.zPosition = 6
    layer?.addSublayer(dot)
    header.lineBreakMode = .byTruncatingTail
    header.maximumNumberOfLines = 1
    body.textColor = .labelColor
    for view in [header, body] as [NSView] { addSubview(view) }
    for label in [header, body] as [NSTextField] { label.setAccessibilityElement(false) }
    setAccessibilityElement(false)
    ViewAnchors.tag(self, "uiPoint.card")
    shown = read()
    apply()
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = self.read()
      self.apply()
    })
    // A Text size change: the words made again at the new size.
    DewType.observe(self) { [weak self] in self?.apply() }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  // `.accessibilityHidden(true)`: nothing of it is read out.
  override func accessibilityChildren() -> [Any]? { [] }

  private func read() -> Shown {
    Shown(agent: model.agent, text: model.text, note: model.note, color: model.color, notchEdge: model.notch?.edge,
          notchOffset: model.notch?.offset ?? 0)
  }

  /// The words and their color, from `shown`.
  private func apply() {
    let tag = shown.note || shown.text == nil ? shown.agent : "\(shown.agent) · \(shown.text ?? "")"
    header.setIfChanged(NSAttributedString(string: tag, attributes: [
      .font: DewType.font(shown.note ? 11 : 12, weight: .semibold), .foregroundColor: shown.color]))
    let showsBody = shown.note && shown.text != nil
    body.isHidden = !showsBody
    if showsBody {
      body.setIfChanged(NSAttributedString(string: shown.text ?? "", attributes: [
        .font: DewType.font(13), .foregroundColor: NSColor.labelColor]))
    }
    glass.color = shown.color
    glass.notch = shown.notchEdge.map { ($0, shown.notchOffset) }
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// Each part's place, top-down from the card's top left (outside margin included).
  private struct Places {
    var cardWidth: CGFloat = 0
    var headerHeight: CGFloat = 0
    var body: CGFloat = 0, bodyHeight: CGFloat = 0
    var height: CGFloat = 0
  }

  /// What the places depend on: the words shown (not the notch, which moves only the glass's outline) and the
  /// appearance they're measured in. The player asks for the card's size each time its box moves; it's measured again
  /// only when one of these changes.
  private struct PlacesKey: Equatable {
    var agent: String
    var text: String?
    var note: Bool
    var appearance: NSAppearance.Name
    /// Text size's scale: the words measure again at a new size.
    var textScale: CGFloat
  }
  private var measured: (key: PlacesKey, places: Places)?

  private var hPad: CGFloat { shown.note ? 12 : 10 }
  private var vPad: CGFloat { shown.note ? 10 : 6 }

  private func places() -> Places {
    let key = PlacesKey(agent: shown.agent, text: shown.text, note: shown.note, appearance: effectiveAppearance.name,
                        textScale: DewType.scale)
    if let measured, measured.key == key { return measured.places }
    let p = measure()
    measured = (key, p)
    return p
  }

  private func measure() -> Places {
    var p = Places()
    // A label's natural width is its text and 2 pt either side (`Label`).
    let headerSize = header.intrinsicContentSize
    p.headerHeight = max(Self.dotSize, ceil(headerSize.height))
    // A note's card is 280 pt wide; a label's is as wide as its words (`.fixedSize(horizontal: true)`).
    p.cardWidth = shown.note ? Self.noteWidth : 2 * hPad + Self.dotSize + Self.dotGap + max(0, ceil(headerSize.width) - 4)
    var y = vPad + p.headerHeight
    if !body.isHidden {
      y += Self.spacing
      p.body = y
      let width = p.cardWidth - 2 * hPad
      p.bodyHeight = ceil(body.sizeThatFits(NSSize(width: width + 4, height: .greatestFiniteMagnitude)).height)
      y += p.bodyHeight
    }
    p.height = y + vPad
    return p
  }

  /// What the player sizes its panel to (`UIPointCardPanel.fittingSize`): the card as the model is now (read here, not
  /// in `layout()`).
  override var fittingSize: NSSize {
    let now = read()
    if now != shown {
      shown = now
      apply()
      observation?.resync()
    }
    let p = places()
    return NSSize(width: p.cardWidth + 2 * Self.outside, height: p.height + 2 * Self.outside)
  }

  override func layout() {
    super.layout()
    let p = places()
    let o = Self.outside
    // The glass's outline with `GuideCardShape.depth` of room round the card for its notch (`.padding(-depth)`).
    let depth = GuideCardShape.depth
    glass.frame = CGRect(x: o - depth, y: o - depth, width: p.cardWidth + 2 * depth, height: p.height + 2 * depth)
    let x = o + hPad
    let top = o + vPad
    // The dot and the name, centered on each other.
    dot.frame = CGRect(x: x, y: top + (p.headerHeight - Self.dotSize) / 2, width: Self.dotSize, height: Self.dotSize)
    dot.backgroundColor = shown.color.cgColor(in: effectiveAppearance)
    let headerSize = header.intrinsicContentSize
    let textX = x + Self.dotSize + Self.dotGap
    header.frame = CGRect(x: textX - 2, y: top + (p.headerHeight - headerSize.height) / 2,
                          width: min(headerSize.width, o + p.cardWidth - hPad - textX + 4), height: headerSize.height)
    if !body.isHidden {
      body.frame = CGRect(x: x - 2, y: o + p.body, width: p.cardWidth - 2 * hPad + 4, height: p.bodyHeight)
    }
  }
}
