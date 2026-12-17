import AppKit
import DewCore

// An extension controlling a page (`chrome.debugger`, `ExtensionDebuggers`), shown on it: "[icon] Claude | Stop" on the
// card's top edge in the title row's empty part, after an agent's marker if one is there, or at the page's top left where
// the edge has no room for it; on the top edge of a mini-window's page, a Peek's and a pop-up's too (`ExtensionPageMarkers`'
// edge mode). An extension isn't an agent: these read nothing of the
// agents' state but where an agent's marker ends (`PageMarkerSpace`), and say nothing of agents. No glow: the engine
// reports attached and detached, not working.

/// "[icon] Claude | Stop": the extension's icon, its name and Stop, on its color's glass (`MarkerGlass`). Stopped (the
/// person's Stop, or a try on this page since): "[icon at half] Claude Stopped | Resume", Resume in its color. Only Stop
/// and Resume take clicks. To VoiceOver: "<name> extension controls this page" (or "is stopped on this page"), then the
/// button.
@MainActor
final class ExtensionMarkerLabel: NSView {
  /// Its page in anchors: a tab's id, or `popup-<browser>` for a pop-up's or Peek's page (`ExtensionPageMarkers.Page`).
  let anchor: String
  private(set) var mark: ExtensionDebuggers.Mark
  private var look: MarkerLook
  let dense: Bool
  var showsName = true { didSet { if showsName != oldValue { needsLayout = true } } }
  private let glass: MarkerGlass
  private let icon: NSView
  private let name = Label(labelWithString: "")
  private let divider = StillLayer()
  private let stop: MarkerWordButton
  private let stoppedText = Label(labelWithString: "Stopped")
  private let resume: MarkerWordButton

  static let iconSize: CGFloat = 12
  /// The longest name shown; past it the name is clipped.
  static let nameWidth: CGFloat = 180

  init(app: AppState, anchor: String, mark: ExtensionDebuggers.Mark, look: MarkerLook, dense: Bool) {
    self.anchor = anchor
    self.mark = mark
    self.look = look
    self.dense = dense
    glass = MarkerGlass(app: app)
    if let system = app.extensions {
      icon = ExtensionIcon(system: system, id: mark.extensionID, size: Self.iconSize)
    } else {
      let view = NSImageView(image: NSImage(systemSymbolName: "puzzlepiece.extension.fill", accessibilityDescription: nil) ?? NSImage())
      view.symbolConfiguration = .init(pointSize: Self.iconSize * 0.85, weight: .semibold)
      icon = view
    }
    let size = Self.fontSize(dense: dense)
    stop = MarkerWordButton(app: app, title: "Stop", size: size, color: .alertRed,
                            tip: { "Stop \(mark.name): it lets go of your pages until you resume it" })
    resume = MarkerWordButton(app: app, title: "Resume", size: size, color: AgentColor.steady(for: mark.extensionID).color,
                              tip: { "Let \(mark.name) control pages again" })
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(glass)
    addSubview(icon)
    DewType.track(name, size, weight: .semibold)
    name.lineBreakMode = .byClipping
    name.stringValue = mark.name
    name.setAccessibilityElement(false)
    addSubview(name)
    DewType.track(stoppedText, size, weight: .semibold)
    stoppedText.setAccessibilityElement(false)
    addSubview(stoppedText)
    divider.actions = ["bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(divider)
    divider.zPosition = 10
    let extensionID = mark.extensionID
    stop.action = { ExtensionDebuggers.shared.stop(extensionID) }
    stop.setAccessibilityIdentifier("extension.marker.stop")
    ViewAnchors.tag(stop, "extension.marker.stop.\(anchor).\(extensionID)")
    addSubview(stop)
    resume.action = { ExtensionDebuggers.shared.resume(extensionID) }
    resume.setAccessibilityIdentifier("extension.marker.resume")
    ViewAnchors.tag(resume, "extension.marker.resume.\(anchor).\(extensionID)")
    addSubview(resume)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel(Self.spoken(mark))
    setAccessibilityIdentifier("extension.marker")
    ViewAnchors.tag(self, "extension.marker.\(anchor).\(extensionID)")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  static func spoken(_ name: String) -> String { "\(name) extension controls this page" }
  static func spoken(_ mark: ExtensionDebuggers.Mark) -> String {
    mark.stopped ? "\(mark.name) extension is stopped on this page" : spoken(mark.name)
  }

  /// The button shown: Stop, or Resume once stopped.
  private var button: MarkerWordButton { mark.stopped ? resume : stop }

  /// Only the button takes clicks.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === button || hit?.isDescendant(of: button) == true ? hit : nil
  }

  override func accessibilityChildren() -> [Any]? { [button] }

  func update(mark: ExtensionDebuggers.Mark, look: MarkerLook) {
    guard mark != self.mark || look != self.look else { return }
    self.mark = mark
    self.look = look
    if name.stringValue != mark.name { name.stringValue = mark.name }
    setAccessibilityLabel(Self.spoken(mark))
    needsLayout = true
  }

  static func fontSize(dense: Bool) -> CGFloat { dense ? 11 : 11.5 }
  private static func spacing(dense: Bool) -> CGFloat { dense ? 6 : 7 }
  private static func padding(dense: Bool) -> CGFloat { dense ? 9 : 10 }

  /// The width of a word laid out as the label lays it out (`Label`: its glyphs, the cell's insets taken off).
  private static func textWidth(_ text: String, size: CGFloat) -> CGFloat {
    let font = DewType.font(size, weight: .semibold)
    return ceil((text as NSString).size(withAttributes: [.font: font]).width)
  }

  /// The label's width for `mark`, with or without the name (a stopped one's "Stopped" goes with it): the same from the
  /// edge's host and the page's, so both agree on where it goes (`ExtensionMarkerRoom`).
  static func width(_ mark: ExtensionDebuggers.Mark, showsName: Bool, dense: Bool) -> CGFloat {
    let size = fontSize(dense: dense)
    var pieces: [CGFloat] = [iconSize]
    if showsName { pieces.append(min(nameWidth, textWidth(mark.name, size: size))) }
    if showsName, mark.stopped { pieces.append(textWidth("Stopped", size: size)) }
    pieces.append(1)
    pieces.append(textWidth(mark.stopped ? "Resume" : "Stop", size: size))
    return ceil(2 * padding(dense: dense) + pieces.reduce(0, +) + spacing(dense: dense) * CGFloat(pieces.count - 1))
  }

  override var fittingSize: NSSize {
    let lineHeight = ceil(name.intrinsicContentSize.height)
    return NSSize(width: Self.width(mark, showsName: showsName, dense: dense),
                  height: dense ? PageMarkerEdge.height : lineHeight + 10)
  }

  override func layout() {
    super.layout()
    appearance = look.appearance
    let appearance = effectiveAppearance
    let size = Self.fontSize(dense: dense)
    let spacing = Self.spacing(dense: dense)
    let color = AgentColor.steady(for: mark.extensionID).color
    glass.color = color
    glass.frame = bounds
    name.isHidden = !showsName
    name.textColor = .labelColor
    stoppedText.isHidden = !(showsName && mark.stopped)
    stoppedText.textColor = .secondaryLabelColor
    stop.isHidden = mark.stopped
    resume.isHidden = !mark.stopped
    // In its color, as light or dark as text on this glass needs (design rule C10): a pale one (lime, amber) darker in
    // light mode.
    resume.label.textColor = glass.readableInk(color)
    stop.label.textColor = glass.readableInk(.alertRed)
    icon.alphaValue = mark.stopped ? 0.5 : 1
    let mid = bounds.height / 2
    var x = Self.padding(dense: dense)
    icon.frame = CGRect(x: x, y: mid - Self.iconSize / 2, width: Self.iconSize, height: Self.iconSize)
    x += Self.iconSize + spacing
    if showsName {
      let width = min(Self.nameWidth, Self.textWidth(mark.name, size: size))
      let h = ceil(name.intrinsicContentSize.height)
      name.frame = CGRect(x: x - 2, y: mid - h / 2, width: width + 4, height: h)
      x += width + spacing
      if mark.stopped {
        let w = Self.textWidth("Stopped", size: size)
        stoppedText.frame = CGRect(x: x - 2, y: mid - h / 2, width: w + 4, height: h)
        x += w + spacing
      }
    }
    let h: CGFloat = dense ? 10 : 12
    divider.backgroundColor = NSColor.labelColor.opacity(0.15).cgColor(in: appearance)
    divider.frame = CGRect(x: x, y: mid - h / 2, width: 1, height: h)
    x += 1 + spacing
    let shown = button
    let buttonHeight = ceil(shown.fittingSize.height)
    shown.frame = CGRect(x: x, y: mid - buttonHeight / 2, width: Self.textWidth(mark.stopped ? "Resume" : "Stop", size: size),
                         height: buttonHeight)
  }
}

/// Where a page's extension markers go on its card's top edge, from what both the edge's host and the page's overlay
/// read, so they agree: the title row's empty part after an agent's marker, else the edge's left end up to the title.
/// `titleGap` is the free stretch of the row over the card (a pop-up's: left of its action bar); `band`, the height of
/// what's over the card (nothing over it: no edge).
/// Each marker shows its name when they all fit with names, else the icon and Stop; nil (the page's top left) when not
/// even that fits.
enum ExtensionMarkerRoom {
  struct Placed: Equatable {
    var mark: ExtensionDebuggers.Mark
    var showsName: Bool
    var x: CGFloat
    var width: CGFloat
  }

  static let gap: CGFloat = 6
  /// How much of the edge's left end the markers may take when the title row has no room and its title isn't measured.
  static let leftEndWidth: CGFloat = 220

  @MainActor static func place(_ marks: [ExtensionDebuggers.Mark], card: CGRect, band: CGFloat,
                               titleGap: ClosedRange<CGFloat>?, agentEnd: CGFloat?) -> [Placed]? {
    guard !marks.isEmpty, band > 0, card.minY >= PageMarkerEdge.leastMargin else { return nil }
    let after = agentEnd.map { $0 + gap } ?? -.infinity
    var rooms: [ClosedRange<CGFloat>] = []
    if let titleGap {
      let lower = max(max(titleGap.lowerBound, card.minX + 8) + 4, after)
      let upper = min(titleGap.upperBound, card.maxX) - 10
      if upper > lower { rooms.append(lower...upper) }
    }
    let lower = max(card.minX + 12, after)
    let upper = (titleGap?.upperBound).map { min(card.maxX - 12, $0 - 6) } ?? min(card.maxX - 12, card.minX + 12 + leftEndWidth)
    if upper > lower { rooms.append(lower...upper) }
    for room in rooms {
      for showsName in [true, false] {
        let widths = marks.map { ExtensionMarkerLabel.width($0, showsName: showsName, dense: true) }
        guard widths.reduce(0, +) + gap * CGFloat(widths.count - 1) <= room.upperBound - room.lowerBound else { continue }
        var x = room.lowerBound
        return zip(marks, widths).map { mark, width in
          defer { x += width + gap }
          return Placed(mark: mark, showsName: showsName, x: x, width: width)
        }
      }
    }
    return nil
  }
}

/// The extension markers on each page card's top edge (main and Side Page), over the top bar; none behind a Peek. Placed
/// by the root after the agents' labels (`AgentEdgeLabels`), whose end it reads.
@MainActor
final class ExtensionEdgeMarkers: NSView {
  private let app: AppState
  private var labels: [String: ExtensionMarkerLabel] = [:]
  private var observation: StateObservation?
  private var cards: (main: CGRect, side: CGRect?, band: CGFloat) = (.zero, nil, 0)

  struct Page: Equatable {
    var tab: UUID
    var marks: [ExtensionDebuggers.Mark]
    var titleGap: ClosedRange<CGFloat>?
    var agentEnd: CGFloat?
  }

  struct Shown: Equatable {
    var main: Page?
    var side: Page?
    var peek = false
    var look = MarkerLook()
  }

  private var shown = Shown()

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    isHidden = true
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] motion in
      guard let self else { return }
      self.shown = self.read()
      self.refresh(motion: motion)
    })
    shown = read()
    // A Text size change: the labels' room measured again and placed again.
    DewType.observe(self) { [weak self] in self?.refresh(motion: nil) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  private func read() -> Shown {
    var s = Shown()
    s.main = app.displayedPrimaryTab.flatMap(page)
    s.side = app.displayedSecondaryTab.flatMap(page)
    s.peek = ModalLayerPeek.peekShown(app)
    s.look = MarkerLook(app.palette)
    return s
  }

  private func page(_ tab: BrowserTab) -> Page? {
    let marks = ExtensionDebuggers.shared.marks(on: tab.id)
    guard !marks.isEmpty else { return nil }
    let space = PageMarkerSpace.shared
    return Page(tab: tab.id, marks: marks, titleGap: space.titleGaps[tab.id], agentEnd: space.agentEdgeEnd(tab.id, in: window))
  }

  /// The cards (window coordinates) and the toolbar band, under the shell's motion. In the root's layout pass, after the
  /// agents' labels: reads what's stored, and where those ended just now.
  func place(main: CGRect, side: CGRect?, band: CGFloat, motion: Animation? = nil) {
    let space = PageMarkerSpace.shared
    var fresh = shown
    for keyPath in [\Shown.main, \Shown.side] {
      if let tab = fresh[keyPath: keyPath]?.tab { fresh[keyPath: keyPath]?.agentEnd = space.agentEdgeEnd(tab, in: window) }
    }
    isHidden = subviews.isEmpty
    guard cards.main != main || cards.side != side || cards.band != band || fresh != shown else { return }
    cards = (main, side, band)
    shown = fresh
    refresh(motion: motion)
  }

  private func refresh(motion: Animation?) {
    appearance = shown.look.appearance
    var kept: [String: ExtensionMarkerLabel] = [:]
    if !shown.peek {
      add(shown.main, card: cards.main, into: &kept, motion: motion)
      if let side = cards.side { add(shown.side, card: side, into: &kept, motion: motion) }
    }
    for (key, view) in labels where kept[key] == nil { MarkerFade.out(view, motion: motion) }
    labels = kept
    isHidden = subviews.isEmpty
  }

  private func add(_ page: Page?, card: CGRect, into kept: inout [String: ExtensionMarkerLabel], motion: Animation?) {
    guard let page, let placed = ExtensionMarkerRoom.place(page.marks, card: card, band: cards.band, titleGap: page.titleGap,
                                                           agentEnd: page.agentEnd) else { return }
    let y = PageMarkerEdge.top(of: card)
    for p in placed {
      let key = "\(page.tab.uuidString).\(p.mark.extensionID)"
      let view = labels[key] ?? {
        let view = ExtensionMarkerLabel(app: app, anchor: page.tab.uuidString, mark: p.mark, look: shown.look, dense: true)
        ViewAnchors.tag(view, "extension.marker.edge.\(page.tab.uuidString).\(p.mark.extensionID)")
        addSubview(view)
        MarkerFade.in(view, motion: motion)
        return view
      }()
      view.update(mark: p.mark, look: shown.look)
      view.showsName = p.showsName
      view.frame = CGRect(x: p.x, y: y, width: p.width, height: PageMarkerEdge.height)
      kept[key] = view
    }
  }
}

/// A page's extension markers over it, in one of two places:
/// - `card`: a page card's. At the page's top left, after an agent's marker there, only where the card's edge has no room
///   for them (`ExtensionMarkerRoom`); with room, the root's `ExtensionEdgeMarkers` draws them on the edge.
/// - `edge`: a mini-window's page, a Peek's or a pop-up's. On the top edge of `pageRect` (this view's coordinates), its
///   vertical center on the edge, from the edge's left end (up to `freeAbove`'s end, the free stretch over the page), as
///   on a page card; at the page's top left when what's around the page leaves no room above it. A Peek's card comes up
///   into the window's title-bar strip: there the marker's buttons take their presses (`MainWindow.titleBarMarkerPress`)
///   and the rest of the strip still moves the window.
@MainActor
final class ExtensionPageMarkers: NSView {
  /// Whose markers: a tab's page, or a page no tab has (a pop-up's, a Peek's), by its browser.
  enum Page {
    case tab(BrowserTab)
    case browser(any BrowserHandle)

    @MainActor var tab: BrowserTab? {
      switch self {
      case .tab(let tab): return tab
      case .browser: return nil
      }
    }
    /// In the markers' anchors (`extension.marker.page.<anchor>.<id>`, `.edge.`, `.stop.`, `.resume.`).
    @MainActor var anchor: String {
      switch self {
      case .tab(let tab): return tab.id.uuidString
      case .browser(let handle): return "popup-\(handle.id)"
      }
    }
    /// Read in an observation (the handle's id only changes as Chromium makes its browser, before a session can be on it).
    @MainActor var marks: [ExtensionDebuggers.Mark] {
      switch self {
      case .tab(let tab): return ExtensionDebuggers.shared.marks(on: tab.id)
      case .browser(let handle): return ExtensionDebuggers.shared.marks(onBrowser: handle.id)
      }
    }
  }

  enum Place { case card, edge }

  private let app: AppState
  let page: Page
  var tab: BrowserTab? { page.tab }
  private let placement: Place
  private var labels: [String: ExtensionMarkerLabel] = [:]
  private var observation: StateObservation?
  private var card: CGRect = .zero
  private var band: CGFloat = 0
  /// `card`: the band over the page (the markers start under it).
  var topInset: CGFloat = 0 { didSet { if topInset != oldValue { needsLayout = true } } }
  /// `edge`: the page's frame in this view, and the free stretch over it (x), when it ends before the page does.
  var pageRect: CGRect = .zero { didSet { if pageRect != oldValue { refresh(motion: nil) } } }
  var freeAbove: ClosedRange<CGFloat>? { didSet { if freeAbove != oldValue { refresh(motion: nil) } } }
  /// `edge`: where they go on the edge, nil at the page's top left (`refresh` sets it, `layout` reads it).
  private var edge: [ExtensionMarkerRoom.Placed]?

  struct Shown: Equatable {
    var marks: [ExtensionDebuggers.Mark] = []
    var titleGap: ClosedRange<CGFloat>?
    var agentEdgeEnd: CGFloat?
    var agentPageEnd: CGFloat?
    /// A pop-up's or Peek's agent marker (`AgentPopupMarker`): where it ends, on the edge or at the top left.
    var popupAgent: PageMarkerSpace.PopupAgentEnd?
    var look = MarkerLook()
  }

  private var shown = Shown()

  /// The page has a marker to show (its card mounts this only then).
  @MainActor static func shows(_ tabID: UUID) -> Bool { !ExtensionDebuggers.shared.marks(on: tabID).isEmpty }

  init(app: AppState, page: Page, placement: Place = .card) {
    self.app = app
    self.page = page
    self.placement = placement
    super.init(frame: .zero)
    wantsLayer = true
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] motion in
      guard let self else { return }
      self.shown = self.read()
      self.refresh(motion: motion ?? AnimationPolicy.app(.easeOut(duration: 0.2)))
    })
    shown = read()
    refresh(motion: nil)
    // A Text size change: the labels' room measured again and placed again.
    DewType.observe(self) { [weak self] in self?.refresh(motion: nil) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Only its markers' Stop takes clicks; the page under it gets the rest.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  override func removeFromSuperview() {
    observation?.cancel()
    super.removeFromSuperview()
  }

  private func read() -> Shown {
    var s = Shown()
    s.marks = page.marks
    if let tab = page.tab {
      let space = PageMarkerSpace.shared
      if placement == .card {
        s.titleGap = space.titleGaps[tab.id]
        s.agentEdgeEnd = space.agentEdgeEnd(tab.id, in: window)
      }
      s.agentPageEnd = space.agentPageEnd(tab.id, in: window)
    }
    if case .browser(let handle) = page { s.popupAgent = PageMarkerSpace.shared.popupAgentEnds[handle.id] }
    s.look = MarkerLook(app.palette)
    return s
  }

  /// `card`: the card's place in the root and its band (the markers are on the card's edge when that has room). In the
  /// root's layout pass: reads only what's stored.
  func place(card: CGRect, band: CGFloat) {
    guard card != self.card || band != self.band else { return }
    self.card = card
    self.band = band
    refresh(motion: nil)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // The agent's end it goes after is its window's (`PageMarkerSpace.Drawn`): read again in the window it's in now.
    shown = read()
    refresh(motion: nil)
  }

  private func refresh(motion: Animation?) {
    appearance = shown.look.appearance
    var shownHere = shown.marks
    var dense = false
    switch placement {
    case .card:
      // On the edge, the root's host draws them.
      if ExtensionMarkerRoom.place(shown.marks, card: card, band: band, titleGap: shown.titleGap, agentEnd: shown.agentEdgeEnd) != nil {
        shownHere = []
      }
      edge = nil
    case .edge:
      edge = ExtensionMarkerRoom.place(shown.marks, card: pageRect, band: pageRect.minY,
                                       titleGap: freeAbove ?? (pageRect.minX...pageRect.maxX),
                                       agentEnd: shown.popupAgent.flatMap { $0.onEdge ? $0.x : nil })
      dense = edge != nil
    }
    var kept: [String: ExtensionMarkerLabel] = [:]
    for mark in shownHere {
      // Dense on the edge, roomier over the page: a label is made again as it moves between them.
      let key = "\(dense ? "edge" : "page").\(mark.extensionID)"
      let view = labels[key] ?? {
        let view = ExtensionMarkerLabel(app: app, anchor: page.anchor, mark: mark, look: shown.look, dense: dense)
        ViewAnchors.tag(view, "extension.marker.\(dense ? "edge" : "page").\(page.anchor).\(mark.extensionID)")
        addSubview(view)
        MarkerFade.in(view, motion: motion, dy: dense ? 0 : -4)
        return view
      }()
      view.update(mark: mark, look: shown.look)
      kept[key] = view
    }
    for (key, view) in labels where kept[key] == nil { MarkerFade.out(view, motion: motion, dy: key.hasPrefix("edge") ? 0 : -4) }
    labels = kept
    needsLayout = true
  }

  override func layout() {
    super.layout()
    if let edge {
      // Centered on the page's top edge, as on a page card's.
      let y = PageMarkerEdge.top(of: pageRect)
      for p in edge {
        guard let view = labels["edge.\(p.mark.extensionID)"] else { continue }
        view.showsName = p.showsName
        view.frame = CGRect(x: p.x, y: y, width: p.width, height: PageMarkerEdge.height)
      }
      return
    }
    // 10 pt in from the page's left (after an agent's marker there), 10 below its top, 8 apart; a name that doesn't fit
    // goes.
    let area = placement == .edge ? pageRect : CGRect(x: 0, y: topInset, width: bounds.width, height: max(0, bounds.height - topInset))
    var x = shown.popupAgent.flatMap { $0.onEdge ? nil : $0.x + 8 } ?? area.minX + (shown.agentPageEnd.map { $0 + 8 } ?? 10)
    let y = area.minY + 10
    for mark in shown.marks {
      guard let view = labels["page.\(mark.extensionID)"] else { continue }
      view.showsName = true
      if x + view.fittingSize.width > area.maxX - 10 { view.showsName = false }
      let size = view.fittingSize
      view.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
      x += size.width + 8
    }
  }
}

/// A marker coming or going: `.transition(.opacity)` under `motion` (and `dy` of travel); with none, at once.
@MainActor
enum MarkerFade {
  static func `in`(_ view: NSView, motion: Animation?, dy: CGFloat = 0) {
    view.wantsLayer = true
    guard let layer = view.layer, motion != nil else { return }
    layer.opacity = 0
    LayerMotion.set(layer, "opacity", to: 1, animation: motion)
    if dy != 0 {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.transform = CATransform3DMakeTranslation(0, dy, 0)
      CATransaction.commit()
      LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: CATransform3DIdentity), animation: motion)
    }
  }

  static func out(_ view: NSView, motion: Animation?, dy: CGFloat = 0) {
    guard let layer = view.layer, motion != nil else { view.removeFromSuperview(); return }
    CATransaction.begin()
    CATransaction.setCompletionBlock { view.removeFromSuperview() }
    LayerMotion.set(layer, "opacity", to: 0, animation: motion)
    if dy != 0 {
      LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: CATransform3DMakeTranslation(0, dy, 0)), animation: motion)
    }
    CATransaction.commit()
  }
}
