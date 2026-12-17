import AppKit
import DewCore

/// The folder peek's bubble measurements and placement: its metrics, its layout beside the row and its shape.
enum PeekBubble {
  static let tipLength: CGFloat = 7
  static let tipHalfWidth: CGFloat = 9
  static let tailLength: CGFloat = 22
  static let outline: CGFloat = 1
  static let screenMargin: CGFloat = 4
  /// Between the row's edge and the tip's point.
  static let gap: CGFloat = 2
  /// Room around the bubble for its shadow (`GlassPanelShadow.reach`).
  static let margin: CGFloat = 40

  enum Side { case leading, trailing }
  enum Tip: Equatable { case centered(CGFloat), corner(atEnd: Bool) }

  struct Layout: Equatable {
    var frame: CGRect
    var side: Side
    var tip: Tip
  }

  /// On the row's trailing side, level with it and slid along to stay on the screen; on its leading side with no room
  /// there (screen points, y up).
  /// `leadingFirst`: the sidebar is on the window's right, so the page side is the leading one, tried first.
  static func place(body: CGSize, anchor a: CGRect, screen s: CGRect, cornerRadius: CGFloat, leadingFirst: Bool = false) -> Layout {
    let margin = screenMargin, length = tipLength
    let cornerFlat = cornerRadius * 0.8
    let fitsTrailing = a.maxX + length + body.width <= s.maxX - margin
    let fitsLeading = a.minX - length - body.width >= s.minX + margin
    let trailing = leadingFirst ? !fitsLeading && fitsTrailing : fitsTrailing || !fitsLeading
    let y = max(min(a.midY - body.height / 2, s.maxY - margin - body.height), s.minY + margin)
    let offset = y + body.height - a.midY
    let fits = offset >= cornerFlat + tipHalfWidth && offset <= body.height - cornerFlat - tipHalfWidth
    let tip: Tip = fits ? .centered(offset) : .corner(atEnd: offset > body.height / 2)
    let bubble = CGRect(x: trailing ? a.maxX : a.minX - body.width - length, y: y, width: body.width + length, height: body.height)
    return Layout(frame: bubble.insetBy(dx: -outline, dy: -outline), side: trailing ? .leading : .trailing, tip: tip)
  }

  /// The bubble's outline in `rect` (y down): the continuous rounded body with the tip merged into the edge facing the row.
  static func path(in rect: CGRect, side: Side, tip: Tip, cornerRadius: CGFloat) -> CGPath {
    let t = tipLength
    let along = rect.height
    func p(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
      side == .leading ? CGPoint(x: rect.minX + v, y: rect.minY + u) : CGPoint(x: rect.maxX - v, y: rect.minY + u)
    }
    let body = side == .leading ? CGRect(x: rect.minX + t, y: rect.minY, width: rect.width - t, height: rect.height)
      : CGRect(x: rect.minX, y: rect.minY, width: rect.width - t, height: rect.height)
    let path = Shapes.continuous(body, radius: cornerRadius)
    let extra = CGMutablePath()
    switch tip {
    case .centered(let c):
      let hw = tipHalfWidth
      extra.move(to: p(c - hw, t + 2))
      extra.addLine(to: p(c - hw, t))
      extra.addCurve(to: p(c, 0), control1: p(c - hw * 0.5, t), control2: p(c - hw * 0.35, 0))
      extra.addCurve(to: p(c + hw, t), control1: p(c + hw * 0.35, 0), control2: p(c + hw * 0.5, t))
      extra.addLine(to: p(c + hw, t + 2))
    case .corner(let atEnd):
      let u = { (x: CGFloat) in atEnd ? along - x : x }
      let tail = max(tailLength, cornerRadius * 2.2), square = cornerRadius * 2
      extra.move(to: p(u(tail), t))
      extra.addCurve(to: p(u(0), 0), control1: p(u(tail * 0.45), t), control2: p(u(1.5), t * 0.4))
      extra.addLine(to: p(u(0), t + square))
      extra.addLine(to: p(u(tail), t + square))
    }
    extra.closeSubpath()
    return path.union(extra)
  }
}

/// A row's folder peek, in AppKit: its own window beside the row (`FolderPeekWindow`) with the bubble
/// (`FolderPeekBubble`), its tip at the row's middle; it fades in over 0.12 s and takes the keyboard, and goes (0.1 s)
/// when the app closes it or another window takes the keyboard.
@MainActor
final class FolderPeekPresenter {
  private var window: FolderPeekWindow?
  private var bubble: FolderPeekBubble?
  private weak var anchor: NSView?
  private var observers: [NSObjectProtocol] = []
  private var shown: (id: UUID, app: AppState)?
  /// The bubble's frame on screen (its window is that with the shadow's room around it).
  private var bubbleFrame = CGRect.zero
  private var pointerMonitor: Any?
  /// The pointer's moves outside Dew's windows while the peek is up (where the bubble hangs past the main window's
  /// edge, its moves go to the app or desktop below while the peek lets the pointer through).
  private var globalPointerMonitor: Any?

  func update(anchor: NSView, id: UUID, isPresented: Bool, app: AppState) {
    guard isPresented, let item = FolderPeek.item(id, in: app), let parent = anchor.window else {
      close(animated: app.preferences.enableAnimations)
      forget()
      return
    }
    self.anchor = anchor
    if window != nil, shown?.id == id {
      place()
      return
    }
    close(animated: false)
    if shown?.id != id { forget() }
    shown = (id, app)
    let bubble = FolderPeekBubble(app: app, item: item) { [weak self] in self?.place() }
    // The pointer crossing the bubble's or the window's edge: whether the window takes the pointer is checked again.
    bubble.pointerCrossed = { [weak self] in self?.checkPointer() }
    let window = FolderPeekWindow()
    // The bubble in a holder the size of the window: the window stops at the row's edge (`place`), the bubble keeps its
    // whole shadow's room and is moved within the holder to stay where it was.
    let holder = NSView()
    holder.wantsLayer = true
    holder.addSubview(bubble)
    window.contentView = holder
    window.appearance = NSAppearance(named: app.palette.resolvedColorScheme == .dark ? .darkAqua : .aqua)
    window.level = parent.level
    // Only the bubble takes the pointer: its shadow's room (40 pt around it, reaching over the row's ✓ beside it) lets
    // the pointer through to the main window. Taken there, the ✓ under a still pointer lost its hover as the peek
    // opened, and the peek closed as if the pointer had left the row (`watchPointer`).
    window.ignoresMouseEvents = true
    // Once the pointer was on the bubble the window takes the pointer, margin included: its own moves reach the
    // monitor, so leaving the bubble for the margin (onto the row's ✓) lets the pointer through again.
    window.acceptsMouseMovedEvents = true
    self.window = window
    self.bubble = bubble
    let row = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
    window.setFrame(CGRect(x: row.maxX, y: row.midY - 300, width: FolderPeekList.width + 2 * PeekBubble.margin + 20, height: 600), display: false)
    place()
    watchPointer()
    let animates = app.preferences.enableAnimations
    parent.addChildPanel(window, ordered: .above)
    // Key: as `PanelKeyboard.decide` says. An agent's never opens one (it opens on the pointer resting, with Dew in
    // front).
    if PanelKeyboard.decide(opener: parent, personAsked: false) == .take { window.makeKey() }
    bubble.focus()
    // Fades in over 0.12 s: the bubble's layer (the window's whole content), in Core Animation.
    if animates { Self.fade(bubble, to: 1, duration: Motion.duration(0.12)) }
    observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak app] _ in
      MainActor.assumeIsolated {
        guard let app, app.sidebar.peekItemID == id else { return }
        FolderPeek.close(app)
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: parent, queue: nil) { [weak self] _ in
      MainActor.assumeIsolated { self?.close(animated: false) }
    })
  }

  /// The row was laid out (moved or resized): the open peek follows it.
  func follow() { if window != nil { place() } }

  /// Beside the row, its tip at the row's middle.
  private func place() {
    guard let window, let bubble, let anchor, let parent = anchor.window, let screen = parent.screen ?? NSScreen.main else { return }
    let size = bubble.bodySize
    let row = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil)).insetBy(dx: -PeekBubble.gap, dy: 0)
    let layout = PeekBubble.place(body: size, anchor: row, screen: screen.visibleFrame, cornerRadius: FolderPeekList.cornerRadius,
                                      leadingFirst: shown?.app.layout.sidebarOnRight ?? false)
    bubble.layoutBubble = layout
    bubbleFrame = layout.frame
    let room = layout.frame.insetBy(dx: -PeekBubble.margin, dy: -PeekBubble.margin)
    // The window stops at the row's edge: its shadow's room reached back over the row's ✓, and the window server's
    // "which window is here" (`NSWindow.windowNumber(at:)`, which the list's hover cover check and the tooltips'
    // pointer check ask) answered the peek there, its pointer pass-through (`ignoresMouseEvents`) notwithstanding. The
    // list's cover re-check 0.1 s after the pointer came onto the ✓ took the row's hover away under the open peek, the
    // ✓ went with it, and its tooltip never came once the peek stepped aside. The shadow on the row's side is cut
    // at the row's edge (2 pt from the tip).
    let edge = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
    var frame = room
    switch layout.side {
    case .leading:  // Beside the row's trailing edge.
      let cut = min(max(0, edge.maxX - room.minX), max(0, layout.frame.minX - room.minX))
      frame.origin.x += cut
      frame.size.width -= cut
    case .trailing:  // Beside its leading edge.
      frame.size.width -= min(max(0, room.maxX - edge.minX), max(0, room.maxX - layout.frame.maxX))
    }
    if window.frame != frame { window.setFrame(frame, display: true) }
    // In the holder (y up, the window's size): the bubble's own frame is its whole room, where it was.
    let inHolder = CGRect(x: room.minX - frame.minX, y: room.minY - frame.minY, width: room.width, height: room.height)
    if bubble.frame != inHolder { bubble.frame = inHolder }
    if !window.isVisible, window.parent != nil { window.orderFront(nil) }
    // The bubble moved or resized under a still pointer.
    checkPointer()
  }

  func forget() {
    guard let (id, app) = shown else { return }
    shown = nil
    DispatchQueue.main.async { [weak app] in
      if let app, app.sidebar.peekItemID == id { FolderPeek.close(app) }
    }
  }

  /// The pointer's moves while the peek is up (in Dew's windows, the peek's own included, and outside them): on the
  /// bubble its window takes the pointer, anywhere else (its shadow's room) the pointer goes through to what's under
  /// it. Also checked when the pointer crosses the bubble's or the window's edge and when the bubble is placed. Nothing
  /// watches while the peek is closed.
  private func watchPointer() {
    let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    if pointerMonitor == nil {
      // Pointer action: folder-peek
      pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: moves) { [weak self] event in
        nonisolated(unsafe) let e = event
        MainActor.assumeIsolated { self?.pointerMoved(e) }
        return event
      }
    }
    if globalPointerMonitor == nil {
      // Pointer action: folder-peek
      globalPointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: moves) { [weak self] _ in
        MainActor.assumeIsolated { self?.checkPointer() }
      }
    }
    checkPointer()
  }

  private func pointerMoved(_ event: NSEvent) {
    let point = event.window.map { $0.convertPoint(toScreen: event.locationInWindow) } ?? event.locationInWindow
    setTakesPointer(bubbleFrame.contains(point))
  }

  /// From where the pointer is now (no event to read it from).
  private func checkPointer() {
    setTakesPointer(bubbleFrame.contains(NSEvent.mouseLocation))
  }

  private func setTakesPointer(_ onBubble: Bool) {
    guard let window else { return }
    if window.ignoresMouseEvents == onBubble { window.ignoresMouseEvents = !onBubble }
  }

  private func stopWatchingPointer() {
    if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
    pointerMonitor = nil
    if let globalPointerMonitor { NSEvent.removeMonitor(globalPointerMonitor) }
    globalPointerMonitor = nil
  }

  func close(animated: Bool) {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
    stopWatchingPointer()
    bubble?.pointerCrossed = nil
    bubble = nil
    guard let window else { return }
    self.window = nil
    let parent = window.parent
    parent?.removeChildWindow(window)
    // Key: it had the keyboard, so its parent keeps it in Dew.
    if window.isKeyWindow { parent?.makeKey() }
    guard animated, let content = window.contentView else {
      window.orderOut(nil)
      return
    }
    // At the app's length (`Motion.duration(0.1)`, then out 20 ms after).
    Self.fade(content, to: 0, duration: Motion.duration(0.1))
    DispatchQueue.main.asyncAfter(deadline: .now() + Motion.duration(0.1) + 0.02) { window.orderOut(nil) }
  }

  /// The peek's window fading (it was the window's `alphaValue` through its animator): its content view's layer, from
  /// what it shows now to `opacity`, on the curve AppKit's animator gave it.
  private static func fade(_ content: NSView, to opacity: Float, duration: TimeInterval) {
    content.wantsLayer = true
    guard let layer = content.layer else { return }
    // In: a new window, from nothing. Out: from what it shows.
    let from: Float = opacity == 1 ? 0 : (layer.presentation()?.opacity ?? layer.opacity)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.opacity = opacity
    CATransaction.commit()
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = from
    fade.toValue = opacity
    fade.duration = duration  // motion: the callers pass Motion.duration
    fade.timingFunction = CAMediaTimingFunction(name: .default)
    layer.add(fade, forKey: "dew.peekFade")
  }
}

/// The bubble: the list at its own size, the tip on the side facing the row, on the frame's glass (the incognito
/// frame's fill in a private window) with the glass panels' faint shadow and the emboss on its body; without the glass
/// frame, the frame color with a 1 pt primary 12 % outline.
@MainActor
final class FolderPeekBubble: NSView {
  private let app: AppState
  private let list: FolderPeekList
  private let shadowView = CardShadow(style: .glassPanel)
  private let fill = GlassFillView()
  private var glass: NSView?
  private let glassMask = StillShapeLayer()
  /// Apple's thin edge line over the glass's fill (`maxGlassRim`); our glass only.
  private var rim: MaxGlassRimView?
  private let solid = StillShapeLayer()
  private let emboss = Emboss()
  private let resized: () -> Void
  var layoutBubble: PeekBubble.Layout? { didSet { if layoutBubble != oldValue { needsLayout = true } } }
  /// The pointer entered or left the bubble or the window (its shadow's room included): the presenter checks again
  /// whether the window takes the pointer.
  var pointerCrossed: (() -> Void)?
  private var crossings: [NSTrackingArea] = []
  /// The frame's color and whether the window is private, kept from their observation: `layout()` reads only these.
  private struct Shown: Equatable {
    var background = NSColor.clear
    var incognito = false
    init() {}
    @MainActor init(_ palette: Palette) {
      background = palette.background
      incognito = palette.incognito
    }
  }
  private var shown = Shown()
  private var observation: StateObservation?

  init(app: AppState, item: FolderPeek.Item, resized: @escaping () -> Void) {
    self.app = app
    self.resized = resized
    list = FolderPeekList(app: app, item: item)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(shadowView)
    fill.wantsLayer = true
    if app.palette.glassFrame {
      let view = GlassView()
      view.contentView = fill
      view.wantsLayer = true
      view.layer?.mask = glassMask
      addSubview(view)
      glass = view
      let rimView = MaxGlassRimView()
      addSubview(rimView, positioned: .above, relativeTo: view)
      rim = rimView
    }
    solid.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull()]
    layer?.addSublayer(solid)
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(emboss.light)
    addSubview(list)
    list.resized = { [weak self] in
      self?.needsLayout = true
      self?.resized()
    }
    shown = Shown(app.palette)
    observation = StateObservation(value: { [weak self] in self.map { Shown($0.app.palette) } ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = Shown(self.app.palette)
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The list's size: what the bubble is placed from.
  var bodySize: CGSize { list.fittingSize }

  func focus() { list.focus() }

  /// One area on the whole window and one on the bubble (the window less the shadow's room around it).
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in crossings { removeTrackingArea(area) }
    let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways]
    crossings = [bounds, bounds.insetBy(dx: PeekBubble.margin, dy: PeekBubble.margin)]
      .filter { !$0.isEmpty }
      // Pointer action: folder-peek
      .map { NSTrackingArea(rect: $0, options: options, owner: self) }
    for area in crossings { addTrackingArea(area) }
  }

  // Pointer action: folder-peek
  override func mouseEntered(with event: NSEvent) { pointerCrossed?() }
  // Pointer action: folder-peek
  override func mouseExited(with event: NSEvent) { pointerCrossed?() }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let layout = layoutBubble
    alphaValue = layout == nil ? 0 : 1
    let side = layout?.side ?? .leading
    let tip = layout?.tip ?? .centered(20)
    let size = list.fittingSize
    let t = PeekBubble.tipLength
    let origin = CGPoint(x: PeekBubble.margin + PeekBubble.outline, y: PeekBubble.margin + PeekBubble.outline)
    let rect = CGRect(x: origin.x, y: origin.y, width: size.width + t, height: size.height)
    // The list, with the tip's room on the row's side. The tip's offset is from the bubble's bottom in screen points;
    // here it's from the top.
    list.frame = CGRect(x: side == .leading ? rect.minX + t : rect.minX, y: rect.minY, width: size.width, height: size.height)
    let tipTop: PeekBubble.Tip = {
      if case .centered(let c) = tip { return .centered(size.height - c) }
      if case .corner(let atEnd) = tip { return .corner(atEnd: !atEnd) }
      return tip
    }()
    let path = PeekBubble.path(in: rect, side: side, tip: tipTop, cornerRadius: FolderPeekList.cornerRadius)
    shadowView.frame = bounds
    shadowView.show([CardShadow.Card(rect: list.frame, cornerRadius: FolderPeekList.cornerRadius, coverRadius: FolderPeekList.cornerRadius)],
                    animation: nil)
    let dark = ColorMath.isDark(appearance)
    if let glass {
      // The glass in the bubble's own frame, the bubble's background inside the shadow's margin: across the whole
      // window (masked to the bubble) the window took the pointer in the margin too, so the folder row's ✓ under it
      // lost its hover as the peek opened and the peek closed as if the pointer had left.
      glass.frame = rect
      fill.frame = glass.bounds
      // The opacity in the color.
      let fillOpacity = shown.incognito ? InkGlass.glassFillOpacity : Palette.glassFillOpacity(dark: dark)
      fill.layer?.backgroundColor = shown.background.opacity(fillOpacity).cgColor(in: appearance)
      fill.alphaValue = 1
      glassMask.frame = glass.bounds
      var toGlass = CGAffineTransform(translationX: -rect.minX, y: -rect.minY)
      let glassPath = path.copy(using: &toGlass)
      glassMask.path = glassPath
      // The bubble's own outline, tip and all (`FolderPeekShape`), as the glass is cut.
      rim?.frame = rect
      rim?.shape = { _ in glassPath ?? CGMutablePath() }
      solid.isHidden = true
      emboss.update(rect: list.frame, cornerRadius: FolderPeekList.cornerRadius, dark: dark, isOn: true)
    } else {
      solid.isHidden = false
      solid.frame = bounds
      solid.path = path
      solid.fillColor = shown.background.cgColor(in: appearance)
      solid.strokeColor = NSColor.labelColor.opacity(0.12).cgColor(in: appearance)
      solid.lineWidth = 1
      emboss.update(rect: list.frame, cornerRadius: FolderPeekList.cornerRadius, dark: dark, isOn: false)
    }
  }
}

/// The peek's list (`FolderPeekView`): 290 pt; a search field (38 pt: the glass glyph, 12 pt medium secondary, 7 pt
/// before "Search <folder>…", 13 pt), a hairline, then the pages (a folder's under its dividers' names), 36 pt pills 4 pt
/// apart, 6 pt in, at most eight: the favicon (16 pt; a sub-page 14 pt in), the title (13 pt) and "site · when" (11 pt).
/// Hovered or picked with the keys, the sidebar's hover tint; the page shown under the closed folder, its selected tint
/// with a hairline of light along its top. Typing filters and picks the first; ↑/↓ move; ⏎ or a click opens it; Esc
/// closes the peek.
@MainActor
final class FolderPeekList: NSView, NSTextFieldDelegate {
  static let width: CGFloat = 290
  /// A page pill holding its title and the site and time under it: both lines grow with the Text size.
  static var rowHeight: CGFloat { DewType.height(36, lines: 2) }
  static let rowGap: CGFloat = 4
  static let pillRadius: CGFloat = Metrics.tabRowCornerRadius
  static let cornerRadius: CGFloat = pillRadius + 6
  static var maxListHeight: CGFloat { 8 * (rowHeight + rowGap) + 12 }

  private let app: AppState
  private let item: FolderPeek.Item
  private var query = ""
  private var selected: Int?
  private let glassGlyph = StillLayer()
  private let field = NSTextField()
  private let divider = StillLayer()
  private let scroll = NSScrollView()
  private let content = Flipped()
  private let empty = Label(labelWithString: "No pages match")
  private var rowViews: [NSView] = []
  /// The page row under the pointer, by its page: read again on each scroll (the keys' too), on a row's enter or exit
  /// and once rows are made again (`ScrollHover`). The keys' pick (`isPicked`) is apart from it.
  private lazy var hover: ScrollHover<UUID> = ScrollHover(scroll, row: { [weak self] sample in
    sample.row(in: self?.rowViews.compactMap { $0 as? PageRow } ?? [])?.page.id
  }, changed: { [weak self] old, new in
    for case let r as PageRow in self?.rowViews ?? [] where r.page.id == old || r.page.id == new { r.isHovered = r.page.id == new }
  })
  private var tracking: NSTrackingArea?
  var resized: (() -> Void)?
  /// The rows it shows (the item's, filtered by what's typed), kept: `layout()` and the bubble's size read only these.
  private var shownRows: [FolderPeek.Row] = []
  /// FolderPeekView's list reads the item live: pages added, moved or gone, renamed past the filter, change it while it's
  /// open (each row follows its own page's title, icon and selection).
  private var observation: StateObservation?

  init(app: AppState, item: FolderPeek.Item) {
    self.app = app
    self.item = item
    super.init(frame: .zero)
    wantsLayer = true
    glassGlyph.actions = ["contents": NSNull(), "frame": NSNull()]
    layer?.addSublayer(glassGlyph)
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    DewType.track(field, 13)
    field.placeholderString = "Search \(item.name)"
    field.delegate = self
    AccessibilityFixes.setIdentifier("folderPeek.search", on: field)
    addSubview(field)
    divider.actions = ["frame": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(divider)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.documentView = content
    addSubview(scroll)
    DewType.track(empty, 12)
    empty.textColor = .secondaryLabelColor
    addSubview(empty)
    setAccessibilityIdentifier("folderPeek")
    _ = hover
    rebuild()
    observation = StateObservation(value: { [weak self] in self?.filteredRows().map(\.id) ?? [] }, changed: { [weak self] _ in
      guard let self else { return }
      self.rebuild()
      self.resized?()
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func focus() { DispatchQueue.main.async { [weak self] in self?.window?.makeFirstResponder(self?.field) } }

  private var rows: [FolderPeek.Row] { shownRows }

  /// The item's rows now, filtered by what's typed.
  private func filteredRows() -> [FolderPeek.Row] {
    let all = item.rows
    let terms = query.lowercased().split(separator: " ", omittingEmptySubsequences: true)
    guard !terms.isEmpty else { return all }
    return all.filter { row in
      guard let page = row.page else { return false }
      let text = "\(Self.title(of: page)) \(page.url?.host() ?? "")".lowercased()
      return terms.allSatisfy { text.contains($0) }
    }
  }

  private var pages: [BrowserTab] { rows.compactMap(\.page) }

  static func title(of page: BrowserTab) -> String {
    if let custom = page.overriddenTitle, !custom.isEmpty { return custom }
    if let title = page.title, !title.isEmpty { return title }
    return page.url?.host() ?? "New Page"
  }

  private var listHeight: CGFloat {
    let rows = self.rows
    if rows.isEmpty { return 56 }
    return min(Self.maxListHeight, rows.reduce(12) { $0 + ($1.page == nil ? 26 : Self.rowHeight) + Self.rowGap })
  }

  override var fittingSize: NSSize { NSSize(width: Self.width, height: 38 + 1 + listHeight) }

  func controlTextDidChange(_ notification: Notification) {
    query = field.stringValue
    // Typing selects the first item in the list.
    app.sidebar.peekEngaged = true
    shownRows = filteredRows()
    selected = query.isEmpty ? nil : (pages.isEmpty ? nil : 0)
    rebuild()
    // What's typed is part of what it watches: the list as filtered now is the one to compare with.
    observation?.resync()
    resized?()
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      if let i = selected, pages.indices.contains(i) { FolderPeek.open(pages[i], app: app) }
      return true
    case #selector(NSResponder.moveDown(_:)):
      move(1)
      return true
    case #selector(NSResponder.moveUp(_:)):
      move(-1)
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      FolderPeek.close(app)
      return true
    default:
      return false
    }
  }

  private func move(_ step: Int) {
    guard !pages.isEmpty else { return }
    app.sidebar.peekEngaged = true
    let current = selected ?? (step > 0 ? -1 : pages.count)
    selected = min(max(current + step, 0), pages.count - 1)
    rebuild()
    if let i = selected, let row = rowViews.first(where: { ($0 as? PageRow)?.page === pages[i] }) {
      content.scrollToVisible(row.frame)
    }
  }

  /// The rows again (from the item now and what's typed): a row still there keeps its view, a new one gets its own, a
  /// gone one's goes. Outside layout (typing, the keys, the item's change).
  private func rebuild() {
    shownRows = filteredRows()
    let pages = self.pages
    if let i = selected, i >= pages.count { selected = pages.isEmpty ? nil : pages.count - 1 }
    var old: [ObjectIdentifier: NSView] = [:]
    for view in rowViews {
      if let r = view as? PageRow { old[ObjectIdentifier(r.page)] = view }
      if let h = view as? HeaderRow { old[ObjectIdentifier(h.divider)] = view }
    }
    var views: [NSView] = []
    for row in shownRows {
      if let divider = row.divider {
        let view = old.removeValue(forKey: ObjectIdentifier(divider)) ?? HeaderRow(app: app, divider: divider)
        if view.superview !== content { content.addSubview(view) }
        views.append(view)
      } else if let page = row.page {
        let index = pages.firstIndex { $0 === page }
        let view = (old.removeValue(forKey: ObjectIdentifier(page)) as? PageRow) ?? makeRow(page)
        if view.superview !== content { content.addSubview(view) }
        view.isPicked = index != nil && index == selected
        view.isHovered = hover.current == page.id
        views.append(view)
      }
    }
    for view in old.values { view.removeFromSuperview() }
    rowViews = views
    empty.isHidden = !shownRows.isEmpty
    needsLayout = true
    // Rows filtered or moved under a still pointer: the hover is read again once they're laid out.
    hover.syncSoon()
  }

  private func makeRow(_ page: BrowserTab) -> PageRow {
    let view = PageRow(app: app, page: page)
    view.pointerCrossed = { [weak self] in self?.hover.sync() }
    view.onClick = { [weak self, weak page] in
      guard let self, let page else { return }
      FolderPeek.open(page, app: self.app)
    }
    return view
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    if let image = SymbolImages.image("magnifyingglass", pointSize: 12, weight: .medium, color: .secondaryLabelColor, appearance: appearance,
                                     scale: window?.backingScaleFactor ?? 2) {
      image.apply(to: glassGlyph)
      glassGlyph.frame = CGRect(x: 12, y: (38 - image.size.height) / 2, width: image.size.width, height: image.size.height)
    }
    let fh = field.intrinsicContentSize.height
    field.frame = CGRect(x: glassGlyph.frame.maxX + 7, y: (38 - fh) / 2, width: bounds.width - 12 - glassGlyph.frame.maxX - 7, height: fh)
    divider.frame = CGRect(x: 0, y: 38, width: bounds.width, height: 1 / max(1, window?.backingScaleFactor ?? 2))
    divider.backgroundColor = NSColor.separatorColor.opacity(0.6).cgColor(in: appearance)
    let top: CGFloat = 39
    scroll.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    var y: CGFloat = 6
    for view in rowViews {
      let h: CGFloat = view is HeaderRow ? 26 : Self.rowHeight
      view.frame = CGRect(x: 6, y: y, width: bounds.width - 12, height: h)
      y += h + Self.rowGap
    }
    content.frame = CGRect(x: 0, y: 0, width: bounds.width, height: y - Self.rowGap + 6)
    let es = empty.intrinsicContentSize
    empty.frame = CGRect(x: (bounds.width - es.width) / 2, y: top + (56 - es.height) / 2, width: es.width, height: es.height)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: folder-peek
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: folder-peek
  override func mouseEntered(with event: NSEvent) { FolderPeek.pointerInPeek(true, app: app) }
  // Pointer action: folder-peek
  override func mouseExited(with event: NSEvent) { FolderPeek.pointerInPeek(false, app: app) }

  final class Flipped: NSView { override var isFlipped: Bool { true } }

  /// A divider's name: its icon (12 pt), its name (11 pt semibold, secondary), its dashes (the accent at 70 %, 1.5 pt, 3
  /// on 5 off); 8 pt in.
  final class HeaderRow: NSView {
    private let app: AppState
    let divider: PageDivider
    private let icon = FolderIcon()
    private let name = Label(labelWithString: "")
    private let dashes = StillShapeLayer()

    init(app: AppState, divider: PageDivider) {
      self.app = app
      self.divider = divider
      super.init(frame: .zero)
      wantsLayer = true
      addSubview(icon)
      DewType.track(name, 11, weight: .semibold)
      name.textColor = .secondaryLabelColor
      name.stringValue = divider.name.isEmpty ? "Divider" : divider.name
      addSubview(name)
      dashes.fillColor = nil
      dashes.lineWidth = 1.5
      dashes.lineCap = .round
      dashes.lineDashPattern = [3, 5]
      layer?.addSublayer(dashes)
      shown = Shown(self)
      observation = StateObservation(value: { [weak self] in self.map { Shown($0) } ?? Shown() }, changed: { [weak self] _ in
        guard let self else { return }
        self.shown = Shown(self)
        self.name.stringValue = self.shown.name
        self.needsLayout = true
      })
    }

    /// The divider's name, icon and the accent, kept from its observation: `layout()` reads only these.
    private struct Shown: Equatable {
      var name = ""
      var icon: String?
      var accent = NSColor.clear
      init() {}
      @MainActor init(_ row: HeaderRow) {
        name = row.divider.name.isEmpty ? "Divider" : row.divider.name
        icon = row.divider.icon
        accent = row.app.palette.accent
      }
    }
    private var shown = Shown()
    private var observation: StateObservation?

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      icon.frame = CGRect(x: 8, y: (bounds.height - 12) / 2, width: 12, height: 12)
      icon.show(icon: shown.icon, fallback: PageDivider.defaultSymbol, tint: nil, open: false)
      let ns = name.intrinsicContentSize
      name.frame = CGRect(x: 8 + 12 + 6 - 2, y: (bounds.height - ns.height) / 2, width: ns.width, height: ns.height)
      let from = name.frame.maxX - 2 + 6
      let line = CGMutablePath()
      line.move(to: CGPoint(x: from + 1, y: bounds.midY))
      line.addLine(to: CGPoint(x: bounds.width - 8 - 1, y: bounds.midY))
      dashes.frame = bounds
      dashes.path = line
      dashes.strokeColor = shown.accent.opacity(0.7).cgColor(in: effectiveAppearance)
    }
  }

  /// A page's pill.
  final class PageRow: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    let page: BrowserTab
    private let app: AppState
    private let fill = StillLayer()
    private let shine = StillGradientLayer()
    private let shineMask = StillShapeLayer()
    private let favicon: Favicon
    private let title = Label(labelWithString: "")
    private let subtitle = Label(labelWithString: "")
    var isPicked = false { didSet { if isPicked != oldValue { needsLayout = true } } }
    var isHovered = false { didSet { if isHovered != oldValue { needsLayout = true } } }
    /// The pointer came onto or off the row: the list reads the hover again from where it is (`FolderPeekList.hover`).
    var pointerCrossed: (() -> Void)?
    var onClick: (() -> Void)?
    private var tracking: NSTrackingArea?

    init(app: AppState, page: BrowserTab) {
      self.app = app
      self.page = page
      favicon = Favicon(app: app)
      super.init(frame: .zero)
      wantsLayer = true
      fill.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull()]
      layer?.addSublayer(fill)
      shine.mask = shineMask
      shineMask.fillColor = nil
      shineMask.strokeColor = NSColor.black.cgColor
      shineMask.lineWidth = 0.5
      shine.startPoint = CGPoint(x: 0.5, y: 0)
      shine.endPoint = CGPoint(x: 0.5, y: 0.5)
      layer?.addSublayer(shine)
      favicon.tab = page
      favicon.size = DewType.icon(16)
      addSubview(favicon)
      for label in [title, subtitle] {
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
      }
      DewType.track(title, 13)
      title.textColor = .labelColor
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityIdentifier("folderPeek.page.\(page.id.uuidString)")
      Pointer.button(self)
      show(Shown(self))
      observation = StateObservation(value: { [weak self] in self.map { Shown($0) } ?? Shown() }, changed: { [weak self] _ in
        guard let self else { return }
        self.show(Shown(self))
      })
    }

    /// What the pill shows (FolderPeekRow's inputs), kept from its observation: `layout()` reads only this.
    private struct Shown: Equatable {
      /// The page shown under the closed folder: the selected tint.
      var isShown = false
      var isSubPage = false
      var title = ""
      var subtitle = NSAttributedString()
      var selectedTint = NSColor.clear
      var hoverTint = NSColor.clear
      init() {}
      @MainActor init(_ row: PageRow) {
        let app = row.app, page = row.page, palette = app.palette
        isShown = app.currentWorkspace?.activeTab === page
        isSubPage = page.parent != nil
        title = FolderPeekList.title(of: page)
        // `SidebarTint`: the accent in Magic, else Main's color (the accent); a neutral selection stays neutral.
        let base = palette.accent
        selectedTint = palette.neutralSelection?.page ?? base.opacity(0.25)
        hoverTint = palette.neutralSelection == nil ? base.opacity(0.25 * 2 / 3) : palette.frameHighlight
        let site = page.url?.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
        let when = page.lastAccessed.map { RelativeTime.full($0) }
        let text = NSMutableAttributedString()
        let font = DewType.font(11)
        if let site { text.append(NSAttributedString(string: site, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])) }
        if site != nil, when != nil {
          text.append(NSAttributedString(string: " · ", attributes: [.font: font, .foregroundColor: NSColor.labelColor.opacity(0.35)]))
        }
        if let when { text.append(NSAttributedString(string: when, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])) }
        subtitle = text
      }
    }
    private var shown = Shown()
    private var observation: StateObservation?

    private func show(_ new: Shown) {
      guard new != shown else { return }
      shown = new
      title.stringValue = new.title
      subtitle.attributedStringValue = new.subtitle
      subtitle.isHidden = new.subtitle.length == 0
      needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let shown = self.shown
      let isShown = shown.isShown
      let selectedTint = shown.selectedTint
      let hoverTint = shown.hoverTint
      Shapes.fill(fill, bounds, radius: FolderPeekList.pillRadius)
      fill.backgroundColor = (isShown ? selectedTint : (isPicked || isHovered ? hoverTint : .clear)).cgColor(in: appearance)
      shine.isHidden = !isShown
      shine.frame = bounds
      shine.colors = [NSColor.white.withAlphaComponent(0.08).cgColor, NSColor.white.withAlphaComponent(0).cgColor]
      shineMask.frame = bounds
      shineMask.path = Shapes.continuous(bounds.insetBy(dx: 0.25, dy: 0.25), radius: FolderPeekList.pillRadius - 0.25)
      let lead: CGFloat = 8 + (shown.isSubPage ? 14 : 0)
      let side = favicon.size
      favicon.frame = CGRect(x: lead, y: (bounds.height - side) / 2, width: side, height: side)
      let x = favicon.frame.maxX + 9
      let ts = title.intrinsicContentSize, ss = subtitle.intrinsicContentSize
      let h = ts.height + (subtitle.isHidden ? 0 : 1 + ss.height)
      let top = (bounds.height - h) / 2
      title.frame = CGRect(x: x - 2, y: top, width: max(0, min(ts.width, bounds.width - 8 - x + 4)), height: ts.height)
      subtitle.frame = CGRect(x: x - 2, y: top + ts.height + 1, width: max(0, min(ss.width, bounds.width - 8 - x + 4)), height: ss.height)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the row
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — highlights the row (the list's hover, read from the pointer)
    override func mouseEntered(with event: NSEvent) { pointerCrossed?() }
    // Pointer action: none — highlights the row (the list's hover, read from the pointer)
    override func mouseExited(with event: NSEvent) { pointerCrossed?() }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
  }
}
