import AppKit
import DewCore

/// A section, tile or row of the Extensions panel's list that lights under the pointer: its key in the list's hover
/// (`ExtensionsManager`'s `ScrollHover`), its look, and its entry and exit handed to the list.
@MainActor
protocol ExtensionsListHoverable: NSView {
  /// Unique among the list's sections, or among its tiles and rows.
  var hoverKey: String { get }
  /// The pointer came onto or left it: the list reads the hover again from where it is. Unset, it sets its own.
  var pointerCrossed: (() -> Void)? { get set }
  func setHover(_ on: Bool)
}

/// The right panel's "Extensions" (Extensions/Views/ExtensionsManager.swift's `ExtensionsManager`, ⌥E): the header
/// (‹ · Extensions ⓘ · +), the info nudge, Passwords and the ad blocker on the grids' first two columns, then the drop
/// zones "Active everywhere" / "Active in <workspace>" / "Disabled" with draggable tiles about three a row, their pins
/// and menus. "+" opens a menu: the Chrome Web Store, or Load unpacked…. With nothing installed (once the engine has
/// listed), a line and the Web Store take the sections' place. 15 pt in, 10 pt apart; the nudge comes and goes on an
/// interactive spring.
@MainActor
final class ExtensionsManager: NSView {
  enum DropTarget: Hashable { case global, workspace, disabled }

  /// Three tiles a row in the panel's usual width (400 pt), four at most in a wider one.
  static let tileMinWidth: CGFloat = 108
  static let tileMaxWidth: CGFloat = 140
  static let tileSpacing: CGFloat = 8
  static let maxColumns = 4
  /// The body's room from the panel's edges (Downloads' `listInset`), under the header (its `listTop` and 4 pt more, so
  /// the first title sits as far under the header as each section under the one before), between sections, and from a
  /// section's title to its tiles.
  static let inset: CGFloat = 15
  static let bodyTop: CGFloat = 14
  static let sectionGap: CGFloat = 24
  static let titleGap: CGFloat = 8
  /// The section titles' and empty zones' gray on the panel's glass: primary 70 % (4.5:1 on light glass,
  /// design rules C10 and C11).
  static var quietInk: NSColor { NSColor.labelColor.opacity(0.7) }

  /// The tiles' columns in `width`: as many as fit `tileMinWidth` wide with `tileSpacing` between (at most
  /// `maxColumns`), sharing the width up to `tileMaxWidth` each. The grids and the two default tiles all take their width
  /// from here, so every tile matches.
  static func tileColumns(width: CGFloat) -> (count: Int, width: CGFloat) {
    guard width > 0 else { return (1, tileMinWidth) }
    let count = min(maxColumns, max(1, Int((width + tileSpacing) / (tileMinWidth + tileSpacing))))
    let shared = (width - tileSpacing * CGFloat(count - 1)) / CGFloat(count)
    return (count, min(tileMaxWidth, shared).rounded(.down))
  }

  /// What the scroll view shows: the sections, the empty panel, or nothing until the engine's first listing (about two
  /// seconds after launch), so "No extensions left" never flashes.
  private enum BodyKind: Equatable { case none, empty(unpacked: Int, toAdd: Int), sections }

  private let app: AppState
  private let system: ExtensionsSystem
  /// The info card: closed until its header button opens it.
  private var showInfo = false
  private let header: Header
  private let nudge: InfoNudge
  private let scroll = NSScrollView()
  private let document = ExtensionSuggestionsFlipped()
  private var sectionsView: Sections?
  private var emptyView: EmptyState?
  private var shownKind: BodyKind?
  private var observation: StateObservation?
  private var bodyObservation: StateObservation?
  private var springing = false
  private var nudgeFade = 0

  /// The list's hover: the section under the pointer (its title's keycaps) and the tile or row under it, each by its
  /// view's `hoverKey`.
  struct ListHover: Hashable {
    var section: String?
    var item: String?
  }

  /// What's under the pointer in the list (`ScrollHover`): AppKit sends no entry or exit to a tile or section the list
  /// scrolled under or out from under a still pointer (tiles stayed lit and titles kept their keycaps, or the one under
  /// it stayed dark), so a scroll and their entries and exits read it from the pointer. A section and the tile in it
  /// light together.
  private lazy var hover: ScrollHover<ListHover> = ScrollHover(scroll, pointer: .frontmost, row: { [weak self] sample in
    self?.listHover(sample)
  }, changed: { [weak self] old, new in self?.showHover(old, new) })
  private var hoverSections: [NSView] { sectionsView?.hoverSections ?? [] }
  private var hoverItems: [NSView] { sectionsView?.hoverItems ?? emptyView?.hoverItems ?? [] }

  init(app: AppState, system: ExtensionsSystem) {
    self.app = app
    self.system = system
    header = Header(app: app)
    nudge = InfoNudge(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.documentView = document
    _ = hover
    // The sections fill the room beside any scroll bar (`.frame(maxWidth: .infinity)` inside the ScrollView, `bodyWidth`):
    // the scroll bars' style changing lays them out again.
    NotificationCenter.default.addObserver(self, selector: #selector(scrollerStyleChanged),
                                           name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
    for view in [header, nudge, scroll] as [NSView] { addSubview(view) }
    header.close = { [weak app] in app?.closeSideViewToHome() }
    header.webStore = { [weak system] in system?.openWebStore() }
    header.loadUnpacked = { [weak system] in system?.loadUnpacked() }
    header.info = { [weak self] in
      guard let self else { return }
      self.setInfo(!self.showInfo)
    }
    nudge.gotIt = { [weak self] in
      guard let self else { return }
      self.setInfo(false)
    }
    observation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] _ in self?.needsLayout = true }
    bodyObservation = StateObservation(value: { [weak self] in self?.bodyKind() }, changed: { [weak self] _ in self?.rebuildBody() })
    rebuildBody()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  @objc private func scrollerStyleChanged() { needsLayout = true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { hover.clear() }
  }

  /// The section and the tile or row under the pointer, nil for neither.
  private func listHover(_ sample: ScrollHover<ListHover>.Sample) -> ListHover? {
    let section = (sample.row(in: hoverSections) as? ExtensionsListHoverable)?.hoverKey
    let item = (sample.row(in: hoverItems) as? ExtensionsListHoverable)?.hoverKey
    return section == nil && item == nil ? nil : ListHover(section: section, item: item)
  }

  /// The hover moved from `old` to `new`: only the sections and tiles that changed are told.
  private func showHover(_ old: ListHover?, _ new: ListHover?) {
    if old?.section != new?.section {
      for case let view as ExtensionsListHoverable in hoverSections where view.hoverKey == old?.section || view.hoverKey == new?.section {
        view.setHover(view.hoverKey == new?.section)
      }
    }
    if old?.item != new?.item {
      for case let view as ExtensionsListHoverable in hoverItems where view.hoverKey == old?.item || view.hoverKey == new?.item {
        view.setHover(view.hoverKey == new?.item)
      }
    }
  }

  /// The list's views made again, none of them lit: the hover is read again once they're laid out.
  private func hoverRebuilt() {
    hover.forget()
    hover.syncSoon()
  }

  /// The width the sections fill in a `full`-wide, `viewport`-tall scroll view: all of it, or, when they scroll with
  /// legacy scroll bars (a Mac with no trackpad), the room beside the bar (about three tiles of 109 pt a row at 400 pt,
  /// not 114).
  private func bodyWidth(full: CGFloat, viewport: CGFloat) -> CGFloat {
    guard NSScroller.preferredScrollerStyle == .legacy else { return full }
    let inner = full - 2 * Self.inset
    let height = Self.bodyTop + (sectionsView?.height(width: inner) ?? emptyView?.height(width: inner) ?? 0) + Self.inset
    guard height > viewport else { return full }
    return max(0, full - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy))
  }

  private func bodyKind() -> BodyKind {
    let model = system.model
    if !model.installed.isEmpty { return .sections }
    guard model.isInstalledListCurrent else { return .none }
    return .empty(unpacked: system.unpackedRecord.entries.count, toAdd: system.unpackedToAdd)
  }

  /// `.animationWrapper(.interactiveSpring(), value: showInfo)`: the nudge fades and the rest moves.
  private func setInfo(_ on: Bool) {
    // A second click on a nudge already going changes nothing.
    guard on != showInfo else { return }
    showInfo = on
    nudge.acceptsClicks = on
    // The ⓘ crossfades to its new look on the same spring.
    header.infoAnimation = AnimationPolicy.app(.interactiveSpring())
    withAppAnimation(.interactiveSpring()) {
      self.springing = true
      self.layoutBody(animation: AnimationPolicy.app(.interactiveSpring()))
      self.springing = false
    }
  }

  private func rebuildBody() {
    let kind = bodyKind()
    guard kind != shownKind else { return }
    shownKind = kind
    sectionsView?.removeFromSuperview()
    emptyView?.removeFromSuperview()
    sectionsView = nil
    emptyView = nil
    switch kind {
    case .sections:
      let view = Sections(app: app, system: system)
      view.sizeChanged = { [weak self] in self?.needsLayout = true }
      view.pointerCrossed = { [weak self] in self?.hover.sync() }
      view.rebuilt = { [weak self] in self?.hoverRebuilt() }
      document.addSubview(view)
      sectionsView = view
    case .empty:
      let view = EmptyState(app: app, system: system)
      view.pointerCrossed = { [weak self] in self?.hover.sync() }
      document.addSubview(view)
      emptyView = view
    case .none:
      break
    }
    header.showInfo = showInfo
    needsLayout = true
    hoverRebuilt()
  }

  override func layout() {
    super.layout()
    layoutBody(animation: nil)
  }

  private func layoutBody(animation: Animation?) {
    // Downloads' and Ask Dew's header across the panel, then the body 15 pt in (`DownloadsSide.layout`).
    let inset = Self.inset
    let innerWidth = max(0, bounds.width - 2 * inset)
    header.showInfo = showInfo
    let hh = header.height(width: bounds.width)
    let nh = nudge.height(width: innerWidth)
    // Taller than the panel (a narrow one with the nudge open): the scroll view gets nothing and the rest, centered,
    // runs over at the top and the bottom alike.
    let overflow = max(0, hh + Self.bodyTop + (showInfo ? nh : 0) - bounds.height)
    let top = -(overflow / 2).rounded()
    header.frame = CGRect(x: 0, y: top, width: bounds.width, height: hh)
    var y = top + hh
    LayerMotion.set(nudge, frame: CGRect(x: inset, y: y + Self.bodyTop, width: innerWidth, height: nh), animation: animation)
    // A plain layout pass leaves a running fade alone; the nudge hides once it has faded out.
    let opacity: CGFloat = showInfo ? 1 : 0
    if let layer = nudge.layer, CGFloat(layer.opacity) != opacity { LayerMotion.set(layer, "opacity", to: opacity, animation: animation) }
    if showInfo {
      nudgeFade += 1
      nudge.isHidden = false
      y += Self.bodyTop + nh
    } else if !nudge.isHidden {
      if let animation {
        nudgeFade += 1
        let generation = nudgeFade
        DispatchQueue.main.asyncAfter(deadline: .now() + animation.duration) { [weak self] in
          guard let self, self.nudgeFade == generation, !self.showInfo else { return }
          self.nudge.isHidden = true
        }
      } else if nudge.layer?.animationKeys()?.isEmpty ?? true {
        nudge.isHidden = true
      }
    }
    // The list runs edge to edge under the header (its scroll bar at the panel's edge, a hovered tile's emboss clear of
    // its clip); the sections sit 15 pt in, `bodyTop` under the header, with `inset` under the last.
    let viewport = max(0, bounds.maxY - y)
    LayerMotion.set(scroll, frame: CGRect(x: 0, y: y, width: bounds.width, height: viewport), animation: animation)
    // The room beside any scroll bar, whatever the content's own width.
    // The document as wide as that room too: as wide as the panel, a legacy scroll bar's clip would let it slide sideways.
    let full = bodyWidth(full: bounds.width, viewport: viewport)
    let width = max(0, full - 2 * inset)
    let ch = sectionsView?.height(width: width) ?? emptyView?.height(width: width) ?? 0
    document.frame = CGRect(x: 0, y: 0, width: full, height: Self.bodyTop + ch + inset)
    let body = CGRect(x: inset, y: Self.bodyTop, width: width, height: ch)
    (sectionsView as NSView?)?.frame = body
    (emptyView as NSView?)?.frame = body
  }

  // MARK: Header

  /// Downloads' and Ask Dew's header (`SidePanelHeader.headerRows`): their ✕ (`DewCloseButton` at
  /// `SidePanelHeader.chatCloseFrame`; this one closes the panel to open next on the side home); on the right Ask Dew's "+" (15 pt medium, "Add
  /// extensions"), a menu of the Chrome Web Store and, under a divider, Load unpacked; the title (the panel title's font, one line) centered on the panel, 15 pt down, and 6 pt after it
  /// Ask Dew's ⓘ toggle (15 pt; the information blue filled while open or hovered, else secondary at 70 %).
  final class Header: NSView {
    var close: (() -> Void)?
    var webStore: (() -> Void)?
    var info: (() -> Void)?
    var loadUnpacked: (() -> Void)?
    var showInfo = false { didSet { if showInfo != oldValue { needsLayout = true } } }
    /// The animation the next ⓘ change happens under (a click on it springs; a hover doesn't).
    var infoAnimation: Animation?
    private let app: AppState
    private let closeButton = DewCloseButton(identifier: "extensions.close")
    private let plus = ModalGlyphButton(symbol: "plus", pointSize: 15, weight: .medium, color: .labelColor)
    // Design exception T1: the right panel's title, 17 pt bold, shared with Ask Dew and Downloads; one line, as theirs.
    private let title = Label(labelWithString: "Extensions")
    private let infoButton = ModalGlyphButton(symbol: "questionmark.circle", pointSize: 15)
    private var infoHovered = false
    private var tracking: NSTrackingArea?

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      SidePanelHeader.trackTitle(title)
      title.textColor = .labelColor
      title.lineBreakMode = .byTruncatingTail
      closeButton.action = { [weak self] in self?.close?() }
      plus.setTip(app, "Add extensions")
      plus.action = { [weak self] in self?.openAdd() }
      plus.opensMenu { [weak self] in self?.addItems ?? [] }
      ViewAnchors.tag(plus, "extensions.add")
      infoButton.style = .plain
      infoButton.setTip(app, "About extensions")
      infoButton.action = { [weak self] in self?.info?() }
      ViewAnchors.tag(infoButton, "extensions.info.toggle")
      for view in [closeButton, plus, title, infoButton] as [NSView] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// "+": the two ways to add an extension; Load unpacked…, a developer's option, under the divider.
    private var addItems: [DewMenuItem] {
      [
        .button("Chrome Web Store", systemImage: "bag.fill") { [weak self] in self?.webStore?() },
        .divider,
        .button("Install from ZIP or folder", systemImage: "folder.fill") { [weak self] in self?.loadUnpacked?() },
      ]
    }

    private func openAdd() {
      Menus.menu(addItems).popUp(positioning: nil, at: CGPoint(x: 0, y: plus.bounds.maxY + 2), in: plus)
    }

    /// The title's room: the panel less the ✕'s and "+"'s sides (the wider, mirrored) and their 8 pt gaps, and the ⓘ and
    /// its 6 pt on both sides: the title is centered on the panel with the ⓘ after it, so the ⓘ keeps its 8 pt from "+".
    private func titleRoom(_ width: CGFloat) -> CGFloat {
      let side = max(DewCloseButton.side, plus.glyphSize.width)
      return max(0, width - 2 - 2 * (15 + side + 8) - 2 * (6 + infoButton.glyphSize.width))
    }

    private func rows(_ width: CGFloat) -> (height: CGFloat, buttonsTop: CGFloat, titleTop: CGFloat, titleLine: CGFloat) {
      let scale = window?.backingScaleFactor ?? 2
      let font = SidePanelHeader.titleFont
      let line = ceil((font.ascender - font.descender + font.leading) * scale) / scale
      let titleLine = max(ceil(title.intrinsicContentSize.height), line)
      let head = SidePanelHeader.headerRows(titleTop: 15, titleLine: titleLine, back: DewCloseButton.side,
                                             icons: SidePanelHeader.listIconsHeight)
      return (head.height, head.buttonsTop, head.titleTop, titleLine)
    }

    /// Its height with the panel's 1 pt over it (Downloads' `inner`).
    func height(width: CGFloat) -> CGFloat { 1 + rows(width).height }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseMoved(with event: NSEvent) {
      let over = infoButton.frame.contains(convert(event.locationInWindow, from: nil))
      if over != infoHovered { infoHovered = over; needsLayout = true }
    }

    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) {
      if infoHovered { infoHovered = false; needsLayout = true }
    }

    // Its icons' colors are set for the appearance in `layout()`: a light/dark switch lays it out again.
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let scale = window?.backingScaleFactor ?? 2
      // Downloads' header (`DownloadsSide.layout`): 1 pt in, the ✕ where Ask Dew's is (`SidePanelHeader.chatCloseFrame`),
      // "+" 15 pt in at the end, both on the middle of the title's capitals (`SidePanelHeader.centerLine`).
      // Design exception K25: the ✕ on the left, as Ask Dew's (`chatCloseFrame`); "+" keeps the right. Esc doesn't close
      // the panel from here yet (it didn't go back before either).
      let inner = bounds.insetBy(dx: 1, dy: 1)
      let head = rows(bounds.width)
      let centerLine = SidePanelHeader.centerLine(of: title, titleTop: inner.minY + head.titleTop)
      closeButton.frame = SidePanelHeader.chatCloseFrame(in: inner, on: centerLine, scale: scale)
      let p = plus.glyphSize
      plus.frame = CGRect(x: inner.maxX - 15 - p.width, y: SidePanelHeader.top(middle: plus.inkMiddle, on: centerLine, scale: scale), width: p.width,
                          height: p.height)
      let lit = showInfo || infoHovered
      infoButton.show(symbol: "questionmark.circle\(lit ? ".fill" : "")", color: lit ? .information : NSColor.secondaryLabelColor.opacity(0.7),
                      animation: infoAnimation)
      infoAnimation = nil
      // The title centered on the panel (`DownloadsSide.layout`: its words' width, the cell's 2 pt each side outside it);
      // the ⓘ hangs 6 pt after it, centered on its line.
      let t = title.intrinsicContentSize
      let i = infoButton.glyphSize
      let tw = min(ceil(t.width) - 4, titleRoom(bounds.width))
      let tx = (inner.minX + (inner.width - tw) / 2).rounded(.down)
      let ty = inner.minY + head.titleTop
      title.frame = CGRect(x: tx - 2, y: ty, width: tw + 4, height: head.titleLine)
      let firstLine = min(head.titleLine, ceil(SidePanelHeader.titleFont.ascender - SidePanelHeader.titleFont.descender))
      infoButton.frame = CGRect(x: tx + tw + 6, y: Pixel.round(ty + (firstLine - i.height) / 2, scale: scale), width: i.width, height: i.height)
    }
  }

  // MARK: Info nudge

  /// "Extensions in Dew": the bulb (title, rounded, bold, the information blue) and the title (title 2, rounded, bold, 15
  /// pt above the rows), centered; the three rows (emoji and title in title 3 rounded; the text in body, secondary), 20 pt
  /// apart; "Got it!" on the right (rounded semibold, 7 pt in, 120 pt at most, on the blue, r5). 25 × 20 pt in, the blue at
  /// 10 %, r8.
  final class InfoNudge: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var gotIt: (() -> Void)?
    /// Off while it fades out: a leaving view takes no clicks.
    var acceptsClicks = true { didSet { if acceptsClicks != oldValue { Pointer.refresh(buttonPlate) } } }
    private let app: AppState
    private let bulb = StillLayer()
    private let heading = wrappingLabel("Extensions in Dew", size: 17, weight: .bold, design: .rounded, alignment: .center, lines: 1)
    private var rows: [(NSTextField, NSTextField)] = []
    private let button = Label(labelWithString: "Got it!")
    private let buttonPlate = NSView()
    /// The theme's background (read by `paletteObservation`, not in `layout()`).
    private var background: NSColor
    private var paletteObservation: StateObservation?

    init(app: AppState) {
      self.app = app
      background = app.palette.background
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 8
      layer?.cornerCurve = .continuous
      layer?.masksToBounds = true
      bulb.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(bulb)
      addSubview(heading)
      for (emoji, title, text) in [
        ("🧩", "Download any extension",
         "You can download extensions directly from the Chrome Extension Store, except ad-blockers (because it's already built-in!)."),
        ("👌", "Workspace-specific",
         "Choose which workspaces to activate your extensions in. They're installed in every workspace; each profile keeps their sign-in separate."),
        ("📌", "Pinned", "Pin any extension to easily access it from your top bar."),
      ] {
        let head = wrappingLabel("")
        let headText = "\(emoji) **\(title)**"
        let fill: @MainActor () -> Void = { [weak head] in
          head?.attributedStringValue = markdownLabel(headText, font: RoundedFonts.rounded(15, .regular), color: .labelColor)
        }
        fill()
        DewType.observe(head, fill)
        let body = wrappingLabel(text, size: 13, design: .rounded, color: .secondaryLabelColor)
        addSubview(head)
        addSubview(body)
        rows.append((head, body))
      }
      buttonPlate.wantsLayer = true
      buttonPlate.layer?.cornerRadius = 5
      buttonPlate.layer?.cornerCurve = .continuous
      DewType.track(button, 13, weight: .semibold, design: .rounded)
      button.alignment = .center
      buttonPlate.addSubview(button)
      addSubview(buttonPlate)
      Pointer.button(buttonPlate) { [weak self] in self?.acceptsClicks ?? false }
      ViewAnchors.tag(buttonPlate, "extensions.info.gotIt")
      ViewAnchors.tag(self, "extensions.info")
      paletteObservation = StateObservation(value: { [weak app] in app?.palette.background }, changed: { [weak self] _ in
        guard let self else { return }
        self.background = self.app.palette.background
        self.needsLayout = true
      })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func measure(_ width: CGFloat) -> (bulb: CGSize, heading: CGFloat, rows: [(CGFloat, CGFloat)]) {
      let inner = width - 50
      let b = SymbolImages.image("lightbulb.fill", pointSize: 22, weight: .bold, color: .information, appearance: effectiveAppearance, scale: 2)?.size ?? .zero
      let rowHeights = rows.map { head, body -> (CGFloat, CGFloat) in
        head.preferredMaxLayoutWidth = inner
        body.preferredMaxLayoutWidth = inner
        return (ceil(head.intrinsicContentSize.height), ceil(body.intrinsicContentSize.height))
      }
      return (b, ceil(heading.intrinsicContentSize.height), rowHeights)
    }

    func height(width: CGFloat) -> CGFloat {
      let m = measure(width)
      let rowsHeight = m.rows.reduce(0) { $0 + $1.0 + 5 + $1.1 } + CGFloat(max(0, m.rows.count - 1)) * 20
      return 20 + m.bulb.height + 10 + m.heading + 15 + 25 + rowsHeight + 25 + 15 + 20
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      layer?.backgroundColor = NSColor.information.opacity(0.1).cgColor(in: appearance)
      let m = measure(bounds.width)
      var y: CGFloat = 20
      if let g = SymbolImages.image("lightbulb.fill", pointSize: 22, weight: .bold, color: .information, appearance: appearance,
                                   scale: window?.backingScaleFactor ?? 2) {
        g.apply(to: bulb)
        bulb.frame = CGRect(x: (bounds.width - g.size.width) / 2, y: y, width: g.size.width, height: g.size.height)
      }
      y += m.bulb.height + 10
      heading.frame = CGRect(x: 23, y: y, width: bounds.width - 46, height: m.heading)
      y += m.heading + 15 + 25
      for (index, (head, body)) in rows.enumerated() {
        let h = m.rows[index]
        head.frame = CGRect(x: 25 - 2, y: y, width: bounds.width - 50 + 4, height: h.0)
        y += h.0 + 5
        body.frame = CGRect(x: 25 - 2, y: y, width: bounds.width - 50 + 4, height: h.1)
        y += h.1 + (index == rows.count - 1 ? 0 : 20)
      }
      y += 25
      // `.frame(maxHeight: 15)` around the button: it overflows that row, centered on it; 10 pt past the right padding.
      let b = button.intrinsicContentSize
      let w = min(120, b.width - 4 + 14)
      let bh = ceil(b.height) + 14
      buttonPlate.layer?.backgroundColor = NSColor.information.cgColor(in: appearance)
      buttonPlate.frame = CGRect(x: bounds.width - 25 + 10 - w, y: y + (15 - bh) / 2, width: w, height: bh)
      button.textColor = background
      button.frame = CGRect(x: 0, y: (bh - ceil(b.height)) / 2, width: w, height: ceil(b.height))
    }

    override func hitTest(_ point: NSPoint) -> NSView? { acceptsClicks ? super.hitTest(point) : nil }

    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if buttonPlate.frame.contains(convert(event.locationInWindow, from: nil)) { gotIt?() }
    }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
  }
  // MARK: Empty

  /// Nothing installed (`emptyState`): the puzzle piece (30 pt semibold, secondary at 60 %), "No extensions left" (body,
  /// secondary, centered) and the Chrome Web Store (the information blue, bloated, 240 pt at most), 12 pt apart, 30 pt
  /// down and 10 pt in; "From folders on your Mac" 8 pt further under them once an import found any. Load unpacked…
  /// stays in "+".
  final class EmptyState: NSView {
    private let app: AppState
    private let piece = StillLayer()
    private let line = wrappingLabel("No extensions left", size: 13, color: .secondaryLabelColor, alignment: .center)
    private let webStore: ExtensionNavButton
    private let unpacked: UnpackedRow?
    /// Its row's entry and exit, handed to the list's hover.
    var pointerCrossed: (() -> Void)?
    /// The row that lights under the pointer, if any.
    var hoverItems: [NSView] { unpacked.map { [$0] } ?? [] }

    init(app: AppState, system: ExtensionsSystem) {
      self.app = app
      webStore = ExtensionNavButton(app: app, title: "Install extension", icon: "folder.fill", style: .plainFilled(.information), bloated: true)
      unpacked = system.unpackedRecord.entries.isEmpty ? nil : UnpackedRow(app: app, system: system)
      super.init(frame: .zero)
      unpacked?.pointerCrossed = { [weak self] in self?.pointerCrossed?() }
      wantsLayer = true
      piece.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(piece)
      webStore.action = { [weak system] in system?.loadUnpacked() }
      ViewAnchors.tag(webStore, "extensions.empty.webStore")
      let views: [NSView?] = [line, webStore, unpacked]
      for view in views.compactMap({ $0 }) { addSubview(view) }
      ViewAnchors.tag(self, "extensions.empty")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func pieceImage(scale: CGFloat) -> SymbolImages.Rendered? {
      SymbolImages.image("puzzlepiece.extension.fill", pointSize: 30, weight: .semibold, color: NSColor.secondaryLabelColor.opacity(0.6),
                        appearance: effectiveAppearance, scale: scale)
    }

    private func lineHeight(_ width: CGFloat) -> CGFloat {
      line.preferredMaxLayoutWidth = max(0, width - 20)
      return ceil(line.intrinsicContentSize.height)
    }

    func height(width: CGFloat) -> CGFloat {
      let p = pieceImage(scale: 2)?.size.height ?? 0
      var h = 30 + p + 12 + lineHeight(width) + 12 + webStore.fittingSize.height
      if unpacked != nil { h += 12 + 8 + UnpackedRow.height }
      return h
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let inner = max(0, bounds.width - 20)
      var y: CGFloat = 30
      if let g = pieceImage(scale: window?.backingScaleFactor ?? 2) {
        piece.contents = g.image
        piece.contentsScale = g.scale
        piece.frame = CGRect(x: ((bounds.width - g.size.width) / 2).rounded(), y: y, width: g.size.width, height: g.size.height)
        y += g.size.height + 12
      }
      let lh = lineHeight(bounds.width)
      line.frame = CGRect(x: 10 - 2, y: y, width: inner + 4, height: lh)
      y += lh + 12
      let bw = min(240, inner)
      let bh = webStore.fittingSize.height
      webStore.frame = CGRect(x: ((bounds.width - bw) / 2).rounded(), y: y, width: bw, height: bh)
      y += bh + 12 + 8
      unpacked?.frame = CGRect(x: 10, y: y, width: inner, height: UnpackedRow.height)
    }
  }

  // MARK: Sections

  /// The sections (`sections`): Passwords and the ad blocker on the grids' first two columns (`DefaultsRow`), "Active
  /// everywhere", "Active in <workspace>" (and, for a workspace with its own profile, a line on it), "Disabled" (or, empty,
  /// a 60 pt drop area). The tiles' columns come from the sections' width (`tileColumns`). Drag a tile to another zone to
  /// move it; ⌘-hovering a section shows its shortcut.
  final class Sections: NSView {
    private let app: AppState
    private let system: ExtensionsSystem
    var sizeChanged: (() -> Void)?
    private var parts: [NSView] = []
    private var observation: StateObservation?
    private var dragOver: DropTarget?
    private var dragging = false
    private var hoveredSection: DropTarget?
    private var hoveredDefault: String?
    /// The sections, and the tiles and rows in them, that light under the pointer (`ExtensionsListHoverable`): the
    /// manager's hover reads and sets them.
    private(set) var hoverSections: [NSView] = []
    private(set) var hoverItems: [NSView] = []
    /// Their entries and exits, handed to the manager's hover.
    var pointerCrossed: (() -> Void)?
    /// Made again (every section and tile new, none lit).
    var rebuilt: (() -> Void)?

    init(app: AppState, system: ExtensionsSystem) {
      self.app = app
      self.system = system
      super.init(frame: .zero)
      // Rebuilt only when what it shows is different (a write of the same record, as Add on the folders page saves, isn't).
      observation = StateObservation(value: { [weak self] in self?.snapshot() }, changed: { [weak self] _ in self?.rebuild() })
      rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private struct Snapshot: Equatable {
      var passwords: String?
      var blocker: String?
      var global: [String]
      var inWorkspace: [String]
      var disabled: [String]
      var workspaceID: UUID?
      var workspaceTitle: String?
      var workspaceIcon: String?
      var ownProfile: Bool
      var pinned: [String]
      var names: [String]
      var unpacked: [String]
      var unpackedToAdd: Int
      /// What the extensions that can control pages are doing (`ExtensionDebuggers.status(of:)`), for their tiles.
      var controlling: [String]
      /// The workspace zone's tint, taken when it's made.
      var accent: NSColor
    }

    /// The default password manager's and ad blocker's tiles (the ad blocker only when it isn't also the password manager),
    /// and the rest active everywhere.
    private func defaults() -> (passwords: ExtensionInfo?, blocker: ExtensionInfo?, global: [ExtensionInfo]) {
      let model = system.model
      let pmID = model.settings.defaultPasswordManager
      let blockerID = model.settings.defaultAdBlocker
      let active = model.globallyActive()
      return (active.first { $0.id == pmID }, active.first { $0.id == blockerID && $0.id != pmID },
              active.filter { $0.id != pmID && $0.id != blockerID })
    }

    private func snapshot() -> Snapshot {
      let model = system.model
      let workspaceID = system.currentWorkspaceID
      let workspace = system.workspace(workspaceID)
      let d = defaults()
      return Snapshot(passwords: d.passwords?.id, blocker: d.blocker?.id, global: d.global.map(\.id),
                      inWorkspace: workspaceID.map { model.workspaceOnlyActive(in: $0).map(\.id) } ?? [],
                      disabled: model.disabled(in: workspaceID).map(\.id), workspaceID: workspaceID, workspaceTitle: workspace?.title,
                      workspaceIcon: workspace?.icon, ownProfile: workspace?.hasOwnProfile == true,
                      pinned: model.pinnedExtensions(in: workspaceID).map(\.id),
                      names: model.installed.map {
                        "\($0.id)|\($0.name)|\($0.needsPermissionApproval)|\($0.version)|\($0.optionsURL?.absoluteString ?? "")"
                      },
                      unpacked: system.unpackedRecord.entries.map(\.id), unpackedToAdd: system.unpackedToAdd,
                      controlling: model.installed.filter(ExtensionDebuggers.canDebug).compactMap { info in
                        ExtensionDebuggers.shared.status(of: info.id).map { "\(info.id)|\($0)" }
                      },
                      accent: app.palette.accent)
    }

    private var keycaps: (CommandID) -> [String] { { [weak self] in self?.system.env.shortcuts.keycaps(for: $0) ?? [] } }

    func rebuild() {
      parts.forEach { $0.removeFromSuperview() }
      parts = []
      let model = system.model
      let workspaceID = system.currentWorkspaceID
      let (passwords, blocker, global) = defaults()
      let inWorkspace = workspaceID.map { model.workspaceOnlyActive(in: $0) } ?? []
      let disabled = model.disabled(in: workspaceID)

      if passwords != nil || blocker != nil {
        add(DefaultsRow(passwords: passwords.map { defaultSection($0, isPasswords: true, workspaceID: workspaceID) },
                        blocker: blocker.map { defaultSection($0, isPasswords: false, workspaceID: workspaceID) }))
      }

      let globalTitle = SectionTitle(app: app, title: "Active everywhere")
      let globalZone = DropZone(app: app, target: .global, color: app.palette.accent, isEmpty: global.isEmpty, idleText: "Drag an extension here",
                                dropText: "Use in every workspace", content: grid(global, scope: .global, workspaceID: workspaceID))
      let globalGroup = SectionGroup([globalTitle, globalZone], spacing: ExtensionsManager.titleGap)
      globalGroup.hoverKey = "section.global"
      globalGroup.hover = { [weak self, weak globalTitle] on in
        self?.hoveredSection = on ? .global : nil
        globalTitle?.keys = on ? self?.keycaps(.favoriteExtensionsLauncher) ?? [] : []
      }
      add(globalGroup)

      if let workspaceID {
        let workspace = system.workspace(workspaceID)
        let title = SectionTitle(app: app, title: "Active in \(workspace?.title ?? "this workspace")")
        let zone = DropZone(app: app, target: .workspace, color: app.palette.accent, isEmpty: inWorkspace.isEmpty,
                            idleText: "Drag an extension here", dropText: "Use only in \(workspace?.title ?? "this workspace")",
                            content: grid(inWorkspace, scope: .workspace(workspaceID), workspaceID: workspaceID))
        var views: [NSView] = [title, zone]
        if workspace?.hasOwnProfile == true {
          let note = wrappingLabel(WorkspaceProfileTexts.extensionsInSeparateProfile, size: 11, color: .secondaryLabelColor)
          views.append(InsetView(note, horizontal: 0))
        }
        let group = SectionGroup(views, spacing: ExtensionsManager.titleGap)
        group.hoverKey = "section.workspace"
        group.hover = { [weak self, weak title] on in
          self?.hoveredSection = on ? .workspace : nil
          title?.keys = on ? self?.keycaps(.favoriteExtensionsLauncher) ?? [] : []
        }
        add(group)
      }

      // Empty: a clear 60 pt drop area, which becomes the "Disabled" title and zone while a tile is over it (the same views,
      // so a drag over it never rebuilds the manager under the dragged tile).
      let title = SectionTitle(app: app, title: "Disabled")
      let content = grid(disabled, scope: .disabled, workspaceID: workspaceID)
      content.desaturated = true
      let zone = DropZone(app: app, target: .disabled, color: .secondaryLabelColor, isEmpty: disabled.isEmpty, idleText: "",
                          dropText: "Disable", tintWhenIdle: false, content: content)
      zone.bareWhenIdle = disabled.isEmpty
      disabledTitle = disabled.isEmpty ? title : nil
      title.isHidden = disabled.isEmpty && dragOver != .disabled
      let group = SectionGroup([title, zone], spacing: ExtensionsManager.titleGap)
      group.hoverKey = "section.disabled"
      // No keys on Disabled's title: no command acts on it (⌥E there was the panel's own).
      group.hover = { [weak self] on in self?.hoveredSection = on ? .disabled : nil }
      add(group)
      // "From folders on your Mac · n", once an import found any (`unpackedRow`).
      if !system.unpackedRecord.entries.isEmpty { add(SectionGroup([UnpackedRow(app: app, system: system)], spacing: 0)) }
      for case let group as SectionGroup in parts {
        for case let zone as DropZone in group.items {
          zone.over = dragOver == zone.target
          zone.dragging = dragging
          zone.entered = { [weak self] target in self?.setOver(target) }
          zone.exited = { [weak self] target in if self?.dragOver == target { self?.setOver(nil) } }
          zone.dropped = { [weak self] target, id in self?.drop(id, on: target) }
        }
      }
      collectHoverables()
      needsLayout = true
      sizeChanged?()
      rebuilt?()
    }

    /// `hoverSections` and `hoverItems` from the parts: Passwords' and the ad blocker's sections and tiles, the zones'
    /// sections (with a hover) and tiles, and the folders row.
    private func collectHoverables() {
      var sections: [NSView] = []
      var items: [NSView] = []
      for part in parts {
        if let row = part as? DefaultsRow {
          for section in row.sections {
            sections.append(section)
            items.append(section.tile)
          }
        } else if let group = part as? SectionGroup {
          if group.hover != nil { sections.append(group) }
          for item in group.items {
            if let zone = item as? DropZone { items.append(contentsOf: zone.tiles as [NSView]) }
            if let row = item as? UnpackedRow { items.append(row) }
          }
        }
      }
      hoverSections = sections
      hoverItems = items
      for case let view as ExtensionsListHoverable in sections + items {
        view.pointerCrossed = { [weak self] in self?.pointerCrossed?() }
      }
    }

    private func add(_ view: NSView) {
      addSubview(view)
      parts.append(view)
    }

    /// Passwords or the ad blocker: its title and its tile (`defaultSection`).
    private func defaultSection(_ info: ExtensionInfo, isPasswords: Bool, workspaceID: UUID?) -> DefaultSection {
      let title = SectionTitle(app: app, title: isPasswords ? "Passwords" : "Ad blocker")
      let tile = ExtensionManagerTile(app: app, system: system, info: info, scope: .global, workspaceID: workspaceID, draggable: false)
      let view = DefaultSection(title: title, tile: tile)
      view.hoverKey = "default.\(info.id)"
      view.hover = { [weak self, weak title] on in
        guard let self else { return }
        self.hoveredDefault = on ? info.id : nil
        // ⌘P's keycaps widen Passwords' title by about 48 pt, past the ad blocker's at two columns: they're shown all
        // the same.
        title?.keys = isPasswords && on ? self.keycaps(.openPasswordManager) : []
      }
      return view
    }

    private func grid(_ items: [ExtensionInfo], scope: ExtensionScope, workspaceID: UUID?) -> TileGrid {
      let grid = TileGrid(items.map { info in
        ExtensionManagerTile(app: app, system: system, info: info, scope: scope, workspaceID: workspaceID, draggable: true)
      })
      for tile in grid.tiles { tile.dragBegan = { [weak self] in self?.dragging = true; self?.refreshZones() } }
      return grid
    }

    /// The empty Disabled area's title, shown while a tile is over it.
    private weak var disabledTitle: SectionTitle?

    private func setOver(_ target: DropTarget?) {
      dragOver = target
      refreshZones()
    }

    private func refreshZones() {
      disabledTitle?.isHidden = dragOver != .disabled
      for case let group as SectionGroup in parts {
        for case let zone as DropZone in group.items {
          zone.over = dragOver == zone.target
          zone.dragging = dragging
        }
      }
      needsLayout = true
      sizeChanged?()
    }

    /// `dropDelegate(_:)`'s move.
    private func drop(_ id: String, on target: DropTarget) {
      dragOver = nil
      dragging = false
      let model = system.model
      guard let workspace = system.currentWorkspaceID else {
        if target == .global { model.move(id, to: .global, from: nil) }
        rebuild()
        return
      }
      switch target {
      case .global: model.move(id, to: .global, from: workspace)
      case .workspace: model.move(id, to: .workspace(workspace), from: workspace)
      case .disabled:
        system.disable(id)
        rebuild()
        return
      }
      Task { await model.syncChromeEnabledState(for: workspace) }
      rebuild()
    }

    private static func height(of part: NSView, width: CGFloat) -> CGFloat {
      if let group = part as? SectionGroup { return group.height(width: width) }
      if let row = part as? DefaultsRow { return row.height(width: width) }
      return 0
    }

    func height(width: CGFloat) -> CGFloat {
      parts.reduce(0) { $0 + Self.height(of: $1, width: width) } + CGFloat(max(0, parts.count - 1)) * ExtensionsManager.sectionGap
    }

    override func layout() {
      super.layout()
      var y: CGFloat = 0
      for part in parts {
        let h = Self.height(of: part, width: bounds.width)
        part.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
        y += h + ExtensionsManager.sectionGap
      }
    }
  }

  /// Passwords and the ad blocker (`defaultsRow`) side by side on the grids' first columns, 8 pt apart and 1 pt in as the
  /// grids are, each tile a grid tile's size: Passwords on column 1 and the ad blocker on column 2, or whichever is set
  /// alone on column 1 (a lone ad blocker on column 2 looks broken). One above the other, 10 pt apart, only when the
  /// grid has one column.
  final class DefaultsRow: NSView {
    /// Passwords then the ad blocker, each only when set: their columns, left to right.
    let sections: [DefaultSection]

    init(passwords: DefaultSection?, blocker: DefaultSection?) {
      sections = [passwords, blocker].compactMap { $0 }
      super.init(frame: .zero)
      for view in sections { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// A grid's columns in the sections' width.
    private func columns(_ width: CGFloat) -> (count: Int, width: CGFloat) { ExtensionsManager.tileColumns(width: width) }

    /// Side by side, the taller tile's height, which both take; stacked, nil (each its own).
    private func rowTile(_ c: (count: Int, width: CGFloat)) -> CGFloat? {
      c.count >= 2 ? sections.map { $0.tile.height(width: c.width) }.max() : nil
    }

    func height(width: CGFloat) -> CGFloat {
      let c = columns(width)
      let heights = sections.map { $0.height(tileWidth: c.width, rowTile: rowTile(c)) }
      if c.count >= 2 { return heights.max() ?? 0 }
      return heights.reduce(0, +) + CGFloat(max(0, heights.count - 1)) * ExtensionsManager.sectionGap
    }

    override func layout() {
      super.layout()
      let c = columns(bounds.width)
      // Side by side, one row: the two tiles' icons at one top (`rowTextHeight`); stacked, each its own.
      // Both tiles one height too, so their content centers alike.
      let tallest = c.count >= 2 ? sections.map { $0.tile.drawnTextHeight(width: c.width) }.max() : nil
      let row = rowTile(c)
      for section in sections {
        section.tile.rowTextHeight = tallest
        section.rowTileHeight = row
      }
      var y: CGFloat = 0
      for (column, section) in sections.enumerated() {
        let h = section.height(tileWidth: c.width, rowTile: row)
        // Column 2's title runs over to the left so it never meets column 1's, which runs right into the gap.
        section.titleRunsLeft = c.count >= 2 && column > 0
        if c.count >= 2 {
          // `HStack(alignment: .firstTextBaseline)`: both titles are the same row, so their tops line up.
          section.frame = CGRect(x: CGFloat(column) * (c.width + ExtensionsManager.tileSpacing), y: 0, width: c.width, height: h)
        } else {
          section.frame = CGRect(x: 0, y: y, width: c.width, height: h)
          y += h + ExtensionsManager.sectionGap
        }
      }
    }
  }

  /// Passwords or the ad blocker (`defaultSection`): its title, whole over its tile's width (when wider, it runs over to
  /// the right, or to the left on the row's second column: `titleRunsLeft`), and 7 pt under it its tile, the grids'
  /// tiles' size; ⌘-hovering it shows ⌘P's keycaps on Passwords.
  final class DefaultSection: NSView, ExtensionsListHoverable {
    let title: SectionTitle
    let tile: ExtensionManagerTile
    /// Set by `DefaultsRow` from the section's column.
    var titleRunsLeft = false { didSet { if titleRunsLeft != oldValue { needsLayout = true } } }
    /// Set by `DefaultsRow` side by side: the row's taller tile's height, which this tile takes too; nil, its own.
    var rowTileHeight: CGFloat? { didSet { if rowTileHeight != oldValue { needsLayout = true } } }
    var hover: ((Bool) -> Void)?
    var hoverKey = ""
    var pointerCrossed: (() -> Void)?
    private var tracking: NSTrackingArea?

    func setHover(_ on: Bool) { hover?(on) }

    init(title: SectionTitle, tile: ExtensionManagerTile) {
      self.title = title
      self.tile = tile
      super.init(frame: .zero)
      addSubview(title)
      addSubview(tile)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func height(tileWidth: CGFloat, rowTile: CGFloat? = nil) -> CGFloat {
      title.height + ExtensionsManager.titleGap + max(tile.height(width: tileWidth), rowTile ?? 0)
    }

    override func layout() {
      super.layout()
      let w = bounds.width
      let natural = title.naturalWidth
      let tw = max(w, natural)
      title.frame = CGRect(x: titleRunsLeft && natural > w ? w - natural : 0, y: 0, width: tw, height: title.height)
      tile.frame = CGRect(x: 0, y: title.height + ExtensionsManager.titleGap, width: w,
                          height: max(tile.height(width: w), rowTileHeight ?? 0))
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { hover?(true) } }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { hover?(false) } }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window == nil { hover?(false) }
    }
  }

  /// "From folders on your Mac · 2" (`unpackedRow`): a `.dewPlain` button (no pressed look, the pointing hand), 34 pt tall, on the
  /// background highlighted (low) with 8 pt smooth corners, 12 pt in: the folder (body, secondary), 8 pt, the words
  /// (medium, taking the rest, on two lines in a narrow panel), how many aren't in Dew yet (semibold, secondary, while
  /// any), 8 pt, the chevron (caption bold, secondary). It opens the page.
  final class UnpackedRow: NSView, ExtensionsListHoverable {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    static var height: CGFloat { DewType.height(34) }
    private let app: AppState
    private let system: ExtensionsSystem
    private let folder = StillLayer()
    private let chevron = StillLayer()
    private let title = wrappingLabel("From folders on your Mac", size: 13, weight: .medium, lines: 2)
    private let count = wrappingLabel("", size: 13, weight: .semibold, color: .secondaryLabelColor, lines: 1)
    private let toAdd: Int
    private var observation: StateObservation?
    /// The theme's background, read by `observation` (not in `layout()`).
    private var background: NSColor

    init(app: AppState, system: ExtensionsSystem) {
      self.app = app
      self.system = system
      toAdd = system.unpackedToAdd
      background = app.palette.background
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 8
      layer?.cornerCurve = .continuous
      for sub in [folder, chevron] { layer?.addSublayer(sub) }
      count.stringValue = "\(toAdd)"
      count.isHidden = toAdd == 0
      // The row's 34 pt fit two lines; a third is cut.
      title.lineBreakMode = .byWordWrapping
      title.cell?.truncatesLastVisibleLine = true
      // Its fill follows the theme (a palette change doesn't lay the row out again by itself).
      observation = StateObservation(value: { [weak self] in self?.app.palette.background }, changed: { [weak self] _ in
        guard let self else { return }
        self.background = self.app.palette.background
        self.needsLayout = true
      })
      for view in [title, count] { addSubview(view) }
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel(toAdd > 0 ? "From folders on your Mac, \(toAdd) to add" : "From folders on your Mac")
      ViewAnchors.tag(self, "extensions.unpacked")
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityPerformPress() -> Bool { system.openUnpackedExtensionsPage(); return true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    private var hovering = false
    private var held = false
    private var tracking: NSTrackingArea?
    let hoverKey = "unpacked"
    var pointerCrossed: (() -> Void)?

    func setHover(_ on: Bool) {
      guard on != hovering else { return }
      hovering = on
      needsLayout = true
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHover(true) } }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) {
      held = false
      needsLayout = true
      if let pointerCrossed { pointerCrossed() } else { setHover(false) }
    }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) { held = true; needsLayout = true }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      held = false
      needsLayout = true
      if bounds.contains(convert(event.locationInWindow, from: nil)) { system.openUnpackedExtensionsPage() }
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      // The panel's neutral fill (primary 5 %, 8 % hovered, 14 % held), not a solid face on the glass (design rule G3).
      layer?.backgroundColor = NSColor.labelColor.opacity(held ? 0.14 : hovering ? 0.08 : 0.05).cgColor(in: appearance)
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      var x: CGFloat = 12
      if let g = SymbolImages.image("folder.fill", pointSize: 13, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
        g.apply(to: folder)
        folder.frame = CGRect(x: x, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
        x += g.size.width + 8
      }
      var right = bounds.width - 12
      if let g = SymbolImages.image("chevron.right", pointSize: 11, weight: .semibold, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
        g.apply(to: chevron)
        chevron.frame = CGRect(x: right - g.size.width, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
        right -= g.size.width + 8
      }
      CATransaction.commit()
      // The labels' cells draw 2 pt in from each side: their frames reach 2 pt past the text's edges.
      if !count.isHidden {
        let size = count.intrinsicContentSize
        count.frame = CGRect(x: right - size.width + 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
        right -= size.width - 4 + 8
      }
      let width = max(0, right - x)
      title.preferredMaxLayoutWidth = width
      let h = min(bounds.height, ceil(title.intrinsicContentSize.height))
      title.frame = CGRect(x: x - 2, y: (bounds.height - h) / 2, width: width + 4, height: h)
    }
  }

  /// A section's views stacked `spacing` apart, its ⌘-hover reported (`.cmdHover`).
  final class SectionGroup: NSView, ExtensionsListHoverable {
    let items: [NSView]
    let spacing: CGFloat
    var hover: ((Bool) -> Void)?
    var hoverKey = ""
    var pointerCrossed: (() -> Void)?
    private var tracking: NSTrackingArea?

    func setHover(_ on: Bool) { hover?(on) }

    init(_ items: [NSView], spacing: CGFloat) {
      self.items = items
      self.spacing = spacing
      super.init(frame: .zero)
      for item in items { addSubview(item) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    static func height(of item: NSView, width: CGFloat) -> CGFloat {
      if let zone = item as? DropZone { return zone.height(width: width) }
      if let title = item as? SectionTitle { return title.height }
      if let tile = item as? ExtensionManagerTile { return tile.height(width: width) }
      if let inset = item as? InsetView { return inset.height(width: width) }
      if item is UnpackedRow { return UnpackedRow.height }
      return item.fittingSize.height
    }

    private var shown: [NSView] { items.filter { !$0.isHidden } }

    func height(width: CGFloat) -> CGFloat {
      shown.reduce(0) { $0 + Self.height(of: $1, width: width) } + CGFloat(max(0, shown.count - 1)) * spacing
    }

    override func layout() {
      super.layout()
      var y: CGFloat = 0
      for item in shown {
        let h = Self.height(of: item, width: bounds.width)
        item.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
        y += h + spacing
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

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { hover?(true) } }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { hover?(false) } }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window == nil { hover?(false) }
    }
  }

  /// A section's heading: its title (12 semibold, secondary, one line) on the tiles' edge, and while hovered its keys as
  /// the neutral glass keys (`HintGlassKey`, 18 pt, at least 20 wide, 4 pt apart) 8 pt after it, left out whole when
  /// they would cut the title (design rule W10). No icon.
  final class SectionTitle: NSView {
    private let app: AppState
    private let label: NSTextField
    var keys: [String] = [] { didSet { if keys != oldValue { needsLayout = true } } }
    private var caps: [CALayer] = []
    static let keyHeight: CGFloat = 18

    init(app: AppState, title: String) {
      self.app = app
      // Settings' group label: 12 semibold in a gray tuned on the panel's glass (design rule C11): primary 70 %,
      // measured 4.5:1 or more on the light glass in light and Magic, where `.secondaryLabelColor` read 3.9:1 and
      // Settings' 62 % 4.3:1.
      label = wrappingLabel(title, size: 12, weight: .semibold, color: ExtensionsManager.quietInk, lines: 1)
      super.init(frame: .zero)
      wantsLayer = true
      label.lineBreakMode = .byTruncatingTail
      addSubview(label)
      ViewAnchors.tag(label, "extension.sectionTitle.\(title)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// One row as tall as a glass key with its side, so showing the keys moves nothing.
    var height: CGFloat { max(ceil(label.intrinsicContentSize.height), Self.keyHeight + HintGlassKey.travel) }

    /// The words' own width (`.fixedSize()`), from x 0.
    var naturalWidth: CGFloat { ceil(label.intrinsicContentSize.width - 4) }

    // Its glass keys are drawn for the appearance in `layout()`: a light/dark switch lays it out again.
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let mid = (bounds.height - HintGlassKey.travel) / 2
      let l = label.intrinsicContentSize
      // The cell keeps 2 pt each side of its words: the label starts 2 pt early; words that don't fit are cut.
      let fits = l.width - 4 <= bounds.width
      label.frame = CGRect(x: -2, y: Pixel.round(SplitHome.textTop(label, midY: mid), scale: scale), width: fits ? l.width : bounds.width + 2,
                           height: l.height)
      for cap in caps { cap.removeFromSuperlayer() }
      caps = []
      guard !keys.isEmpty, let host = layer else { return }
      let more = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
      let drawn = ShortcutModifiers.menuOrdered(keys).compactMap {
        HintGlassKey.drawn($0, height: Self.keyHeight, minWidth: 20, more: more, appearance: appearance, scale: scale)
      }
      let x = l.width - 4 + 8
      let width = drawn.reduce(0) { $0 + $1.layout.width } + CGFloat(max(0, drawn.count - 1)) * 4
      // The words first: no room for the keys whole, no keys.
      guard fits, x + width <= bounds.width else { return }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      // The keys' face on the title's capitals' middle (design rule S6), `capitalsRise` above its lowercase middle.
      _ = Keycap.place(drawn, in: &caps, parent: host, x: x, midY: mid - SplitHome.capitalsRise(label), scale: scale, spacing: 4)
      CATransaction.commit()
    }
  }

  /// A drop zone: its tiles, and under them (or alone, when empty) the zone's line. Empty (and not bare) it's an add
  /// slot: the dashed `DropOutline` (design rule G8) in the label ink at 50 %, r10, at least 60 pt, the line 13 regular
  /// secondary; a dragged tile over it lights the outline in the zone's color (12 % fill) and the line in 13 medium
  /// primary. A filled zone at rest draws nothing round its tiles. It never clips: a hovered tile's emboss shows.
  final class DropZone: NSView {
    let target: DropTarget
    private let app: AppState
    private let color: NSColor
    private let isEmpty: Bool
    private let idleText: String
    private let dropText: String
    private let tintWhenIdle: Bool
    private let content: TileGrid?
    /// Its tiles, in its grid.
    var tiles: [ExtensionManagerTile] { content?.tiles ?? [] }
    private let line = wrappingLabel("", size: 13, alignment: .center)
    private let outline = DropOutline()
    /// The disabled zone while empty: a clear 60 pt drop area only, until a tile is over it.
    var bareWhenIdle = false { didSet { needsLayout = true } }
    private var bare: Bool { bareWhenIdle && !over }
    var over = false { didSet { if over != oldValue { needsLayout = true } } }
    var dragging = false { didSet { if dragging != oldValue { needsLayout = true } } }
    var entered: ((DropTarget) -> Void)?
    var exited: ((DropTarget) -> Void)?
    var dropped: ((DropTarget, String) -> Void)?

    static let cornerRadius: CGFloat = 10
    static let lineInset: CGFloat = 16

    init(app: AppState, target: DropTarget, color: NSColor, isEmpty: Bool, idleText: String, dropText: String, tintWhenIdle: Bool = true,
         content: TileGrid?) {
      self.app = app
      self.target = target
      self.color = color
      self.isEmpty = isEmpty
      self.idleText = idleText
      self.dropText = dropText
      self.tintWhenIdle = tintWhenIdle
      self.content = content
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(outline.layer)
      if let content, !isEmpty { addSubview(content) }
      addSubview(line)
      // Pointer action: extension-drag
      registerForDraggedTypes([.string])
      ViewAnchors.tag(self, "extension.section.\(target)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var lit: Bool { dragging && over }
    private var showsLine: Bool { !bare && (over || (isEmpty && tintWhenIdle)) }
    private var showsOutline: Bool { !bare && (over || (isEmpty && tintWhenIdle)) }

    private func lineHeight(_ width: CGFloat) -> CGFloat {
      // Measured in the font it's drawn in (medium lit), so a long workspace name wraps the same in both.
      line.font = DewType.font(13, weight: lit ? .medium : .regular)
      line.stringValue = lit ? dropText : idleText
      line.preferredMaxLayoutWidth = max(0, width - 2 * Self.lineInset)
      return ceil(line.intrinsicContentSize.height)
    }

    func height(width: CGFloat) -> CGFloat {
      guard !bare else { return 60 }
      var h: CGFloat = 0
      if !isEmpty, let content { h += content.height(width: width) }
      if showsLine { h += lineHeight(width) + (isEmpty ? 0 : 10) }
      return max(60, h)
    }

    // Its outline is resolved for the appearance in `layout()`: a light/dark switch lays it out again.
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      outline.layer.isHidden = !showsOutline
      // Lit, the zone's color (the accent picks the target; Disabled's stays secondary).
      // At rest in the label ink at the outline's 50 % (the secondary ink measured 1.8:1 on light glass,
      // design rule C10). Lit, the zone's color fills it and the dashes take the label ink (the accent's measured
      // 2.7:1 on light glass; the accent is never recoloured to pass, design rule C3).
      outline.update(bounds, in: bounds, color: lit ? color : .labelColor, lit: lit, cornerRadius: Self.cornerRadius,
                     stroke: .labelColor, appearance: appearance)
      CATransaction.commit()
      let ch = !isEmpty ? content?.height(width: bounds.width) ?? 0 : 0
      let lh = showsLine ? lineHeight(bounds.width) + (isEmpty ? 0 : 10) : 0
      var y = ((bounds.height - ch - lh) / 2).rounded()
      if !isEmpty, let content {
        content.frame = CGRect(x: 0, y: y, width: bounds.width, height: ch)
        y += ch + (showsLine ? 10 : 0)
      }
      line.isHidden = !showsLine
      if showsLine {
        line.textColor = lit ? .labelColor : ExtensionsManager.quietInk
        line.frame = CGRect(x: Self.lineInset - 2, y: y, width: bounds.width - 2 * Self.lineInset + 4, height: lineHeight(bounds.width))
      }
    }

    // `.onDrop(of: [.plainText, .utf8PlainText])`.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
      entered?(target)
      return .move
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .move }

    override func draggingExited(_ sender: NSDraggingInfo?) { exited?(target) }

    // Pointer action: extension-drag
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
      guard let id = sender.draggingPasteboard.string(forType: .string) else { return false }
      let target = target
      let dropped = dropped
      DispatchQueue.main.async { dropped?(target, id) }
      return true
    }
  }

  /// `LazyVGrid(columns: count × .fixed(width), spacing: 8, alignment: .leading)` with 1 pt around it: `tileColumns` of
  /// the room inside the padding, 8 pt apart both ways, each row as tall as its tallest tile. Desaturated (20 %) for the
  /// disabled zone: `.grayscale(0.8)` baked into each tile's colors (no Core Image filter on a layer at rest).
  final class TileGrid: NSView {
    let tiles: [ExtensionManagerTile]
    var desaturated = false {
      didSet { for tile in tiles { tile.grayscale = desaturated ? 0.8 : 0 } }
    }

    init(_ tiles: [ExtensionManagerTile]) {
      self.tiles = tiles
      super.init(frame: .zero)
      for tile in tiles { addSubview(tile) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func columns(_ width: CGFloat) -> (count: Int, width: CGFloat) { ExtensionsManager.tileColumns(width: width) }

    private func rowHeights(_ width: CGFloat) -> [CGFloat] {
      let c = columns(width)
      return stride(from: 0, to: tiles.count, by: c.count).map { start in
        tiles[start..<min(start + c.count, tiles.count)].map { $0.height(width: c.width) }.max() ?? 0
      }
    }

    func height(width: CGFloat) -> CGFloat {
      let rows = rowHeights(width)
      return rows.reduce(0, +) + CGFloat(max(0, rows.count - 1)) * ExtensionsManager.tileSpacing
    }

    override func layout() {
      super.layout()
      let c = columns(bounds.width)
      let rows = rowHeights(bounds.width)
      let gap = ExtensionsManager.tileSpacing
      var y: CGFloat = 0
      for (row, h) in rows.enumerated() {
        let rowTiles = tiles[(row * c.count)..<min(tiles.count, (row + 1) * c.count)]
        let tallest = rowTiles.map { $0.drawnTextHeight(width: c.width) }.max()
        for column in 0..<c.count {
          let index = row * c.count + column
          guard index < tiles.count else { break }
          tiles[index].rowTextHeight = tallest
          tiles[index].frame = CGRect(x: CGFloat(column) * (c.width + gap), y: y, width: c.width, height: h)
        }
        y += h + gap
      }
    }
  }
}

/// A view `horizontal` points in from each side (a wrapping label).
@MainActor
final class InsetView: NSView {
  private let inner: NSView
  private let horizontal: CGFloat

  init(_ inner: NSView, horizontal: CGFloat) {
    self.inner = inner
    self.horizontal = horizontal
    super.init(frame: .zero)
    addSubview(inner)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    if let label = inner as? NSTextField {
      label.preferredMaxLayoutWidth = max(0, width - horizontal * 2)
      return ceil(label.intrinsicContentSize.height)
    }
    return inner.fittingSize.height
  }

  override func layout() {
    super.layout()
    inner.frame = CGRect(x: horizontal - 2, y: 0, width: max(0, bounds.width - horizontal * 2 + 4), height: bounds.height)
  }
}

/// SF Pro Rounded (`.system(_, design: .rounded)`).
enum RoundedFonts {
  /// At `size(size)`: made at use, so it follows Text size.
  static func rounded(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    DewType.font(size, weight: weight, design: .rounded)
  }
}

/// A manager tile (`ExtensionManagerTile`): the icon (30 pt), the name (13 medium, centered, two lines' room in every tile
/// so all tiles are one height) and, for one Chrome turned off until its new permissions are accepted, "Needs your OK"
/// (11 medium, orange), or for one that can control pages (`ExtensionDebuggers.canDebug`) while it controls one or is
/// stopped, "Controls a page" / "Controls 2 pages" / "Stopped" (11 medium, the panel's quiet gray), 8 and 6 pt apart,
/// centered with 12 pt round them; primary 5 %, 8 % and the page rows' emboss while hovered (r10). A click opens its popup
/// (a disabled tile is turned on in this workspace; one needing approval opens Dew's prompt); the pin in the tile's top
/// right corner (12 pt semibold in a 22 pt square, 4 pt in; an unpinned one only while the tile is hovered) pins it to
/// the title row; a right click: its menu. Drag it to another zone.
@MainActor
final class ExtensionManagerTile: NSView, NSDraggingSource, ExtensionsListHoverable {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  private let system: ExtensionsSystem
  private let info: ExtensionInfo
  private let scope: ExtensionScope
  private let workspaceID: UUID?
  private let draggable: Bool
  var dragBegan: (() -> Void)?
  private let icon: ExtensionIcon
  private let name: NSTextField
  private let needs = wrappingLabel("Needs your OK", size: 11, weight: .medium, color: .systemOrange, alignment: .center, lines: 1)
  /// What it's doing to pages, for one that can control them (`ExtensionDebuggers.status(of:)`), read as the tile is made:
  /// the panel is made again when it changes. It takes "Needs your OK"'s place, which an extension Chrome turned off
  /// never shows at the same time. 11 medium as "Needs your OK", in the panel's quiet gray (design rule C10).
  private let controlling = wrappingLabel("", size: 11, weight: .medium, color: ExtensionsManager.quietInk, alignment: .center, lines: 1)
  private let pin = ModalGlyphButton(symbol: "pin", pointSize: 12, weight: .semibold)
  /// The page rows' emboss while hovered (design rule K19), its shadow under the face and its light over it.
  private let emboss = Emboss()
  /// Held or being dragged: flat.
  private var held = false
  private var hovered = false
  private var pinHovered = false
  /// Its extension: its key in the list's hover.
  var hoverKey: String { info.id }
  /// Its entry and exit, handed to the list's hover; unset, it sets its own.
  var pointerCrossed: (() -> Void)?
  private var tracking: NSTrackingArea?
  private var mouseDownAt: NSPoint?
  private var observation: StateObservation?
  /// Whether it's pinned and the theme's colors, read by `observation` (not in `layout()`).
  private var look = Look()
  /// The Disabled zone's `.grayscale(0.8)`: its icon, its hover fill and "Needs your OK" drawn grayed.
  var grayscale: CGFloat = 0 {
    didSet {
      guard grayscale != oldValue else { return }
      icon.grayscale = grayscale
      needsLayout = true
    }
  }

  /// The tile's fill, which Downloads' rows share: primary 5 % at rest, 8 % hovered (the panel's one neutral fill and
  /// hover). Downloads' rows keep their r8 (`cornerRadius`); the tiles are r10 (`tileCornerRadius`, a small card).
  static let cornerRadius: CGFloat = 8
  static let tileCornerRadius: CGFloat = 10
  static func fill(on background: NSColor, hovered: Bool) -> NSColor { NSColor.labelColor.opacity(hovered ? 0.08 : 0.05) }
  /// The room round the icon, the name and "Needs your OK": the same on every side (design rule S2).
  static let padding: CGFloat = 12

  private struct Look: Equatable {
    var pinned = false
    var background: NSColor = .staticBackground
    var accent: NSColor = .accentMain
  }

  init(app: AppState, system: ExtensionsSystem, info: ExtensionInfo, scope: ExtensionScope, workspaceID: UUID?, draggable: Bool) {
    self.app = app
    self.system = system
    self.info = info
    self.scope = scope
    self.workspaceID = workspaceID
    self.draggable = draggable
    icon = ExtensionIcon(system: system, id: info.id, size: 30)
    name = wrappingLabel(info.name, size: 12, weight: .medium, alignment: .center, lines: 2)
    super.init(frame: .zero)
    wantsLayer = true
    name.cell?.truncatesLastVisibleLine = true
    layer?.cornerRadius = Self.tileCornerRadius
    layer?.cornerCurve = .continuous
    emboss.shadow.zPosition = -1
    emboss.light.zPosition = 1
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(emboss.light)
    for view in [icon, name, needs] as [NSView] { addSubview(view) }
    needs.isHidden = !info.needsPermissionApproval
    if info.needsPermissionApproval { ViewAnchors.tag(needs, "extension.tile.needsPermissions.\(info.id)") }
    if !info.needsPermissionApproval, let text = Self.controllingText(info) {
      controlling.stringValue = text
      addSubview(controlling)
      ViewAnchors.tag(controlling, "extension.tile.controlling.\(info.id)")
    }
    if scope != .disabled {
      pin.action = { [weak self] in
        guard let self else { return }
        self.system.model.setPinned(info.id, in: workspaceID, pinned: !self.isPinned)
      }
      // A 22 pt squircle plate while the pin itself is hovered (r6, the row actions'), 14 % held.
      pin.style = .standard(hovered: NSColor.labelColor.opacity(0.08), pressed: NSColor.labelColor.opacity(0.14))
      addSubview(pin)
      ViewAnchors.tag(pin, "extension.tile.pin.\(info.id)")
    }
    ViewAnchors.tag(self, "extension.tile.\(info.id)")
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(info.name)
    observation = StateObservation(value: { [weak self] in self?.readLook() }, changed: { [weak self] _ in
      guard let self else { return }
      self.look = self.readLook()
      self.needsLayout = true
    })
    look = readLook()
  }

  private func readLook() -> Look {
    Look(pinned: system.model.isPinned(info.id, in: workspaceID), background: app.palette.background, accent: app.palette.accent)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var isPinned: Bool { system.model.isPinned(info.id, in: workspaceID) }

  /// The status line of an extension that can control pages: nil for one that can't, or that neither controls a page
  /// nor is stopped.
  static func controllingText(_ info: ExtensionInfo) -> String? {
    guard ExtensionDebuggers.canDebug(info), let status = ExtensionDebuggers.shared.status(of: info.id) else { return nil }
    switch status {
    case .stopped: return "Stopped"
    case .controls(let pages): return pages == 1 ? "Controls a page" : "Controls \(pages) pages"
    }
  }

  /// The status line under the name: "Needs your OK" or what it's doing to pages.
  private var statusLine: NSTextField? { !needs.isHidden ? needs : controlling.superview != nil ? controlling : nil }

  /// 13 medium (design rule T1's body).
  private static var nameFont: NSFont { DewType.font(13, weight: .medium) }

  /// `.lineLimit(2, reservesSpace: true)`: two lines' room, whatever the name.
  private static var nameRoom: CGFloat {
    if let kept = nameRoomKept, kept.scale == DewType.scale { return kept.room }
    let probe = wrappingLabel("X\nX", font: nameFont, alignment: .center, lines: 2)
    let room = ceil(probe.intrinsicContentSize.height)
    nameRoomKept = (DewType.scale, room)
    return room
  }
  private static var nameRoomKept: (scale: CGFloat, room: CGFloat)?

  /// Whether the name fits on one line in the tile less its padding each side, by its bare width (a line may run half
  /// a point past). AppKit's wrapping field decides it with its own insets, and they differ between measuring and
  /// drawing: measured at the tile less 16, "Grammar Helper" (about 95.5 pt) broke onto two lines in a 115 pt tile, and
  /// in a field 4 pt wider it measured one line but drew "Grammar Help…", where it fits whole on one line.
  private func fitsOneLine(_ width: CGFloat) -> Bool { nameWidth <= width - 2 * Self.padding + 0.5 }

  /// The name's width on one line, rounded up to the pixel (2x).
  private var nameWidth: CGFloat { ceil(NSAttributedString(string: info.name, attributes: [.font: Self.nameFont]).size().width * 2) / 2 }

  /// One line: the field held to one line and given the tile less 2 pt a side (centered, so the words sit in the middle,
  /// with the wrapping field's own insets well clear). Two: the field wraps at the tile less its padding (with the
  /// cell's 2 pt either side), where "uBlock Origin Lite" breaks onto its second line.
  private func nameHeight(_ width: CGFloat) -> CGFloat {
    let one = fitsOneLine(width)
    name.maximumNumberOfLines = one ? 1 : 2
    name.preferredMaxLayoutWidth = one ? max(0, width - 4) : max(0, width - 2 * Self.padding)
    return max(Self.nameRoom, ceil(name.intrinsicContentSize.height))
  }

  /// The words' height as drawn at `width`: the name's one line or two, and its status line 6 pt under it.
  func drawnTextHeight(width: CGFloat) -> CGFloat {
    let room = nameHeight(width)
    return min(room, ceil(name.intrinsicContentSize.height)) + statusHeight
  }

  /// The status line's room under the name: 6 pt and its line, or none.
  private var statusHeight: CGFloat { statusLine.map { 6 + ceil($0.intrinsicContentSize.height) } ?? 0 }

  /// The tallest drawn words in its row (set by its grid): every tile in a row puts its icon at the same top, so a row
  /// where one name wraps, or one tile has a status line, keeps its icons in one line; nil, its own.
  var rowTextHeight: CGFloat? { didSet { if rowTextHeight != oldValue { needsLayout = true } } }

  /// The padding, the 30 pt icon, 8 pt, the name's two lines, its status line ("Needs your OK" or what it does to
  /// pages) 6 pt under it, the padding.
  func height(width: CGFloat) -> CGFloat {
    Self.padding + 30 + 8 + nameHeight(width) + statusHeight + Self.padding
  }

  private var pinTip: ToolTip?

  // Its fill, emboss and pin are resolved for the appearance in `layout()`: a light/dark switch lays it out again.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let fill = Self.fill(on: look.background, hovered: hovered && !held)
    layer?.backgroundColor = Grayscale.color(fill, amount: grayscale, appearance: appearance).cgColor(in: appearance)
    emboss.update(rect: bounds, cornerRadius: Self.tileCornerRadius, dark: ColorMath.isDark(appearance), isOn: hovered && !held,
                  scale: window?.backingScaleFactor ?? 2)
    needs.textColor = Grayscale.color(.systemOrange, amount: grayscale, appearance: appearance)
    controlling.textColor = Grayscale.color(ExtensionsManager.quietInk, amount: grayscale, appearance: appearance)
    // The icon, the name as tall as its lines and the status line, centered in the tile on the row's tallest words (a
    // one-line name leaves its second line's room shared above and below, so every tile reads the same), the padding at
    // least.
    let room = nameHeight(bounds.width)
    let n = min(room, ceil(name.intrinsicContentSize.height))
    let text = n + statusHeight
    let rowText = max(text, rowTextHeight ?? text)
    var y = max(Self.padding, ((bounds.height - (30 + 8 + rowText)) / 2).rounded())
    icon.frame = CGRect(x: (bounds.width - 30) / 2, y: y, width: 30, height: 30)
    y += 30 + 8
    let inner = bounds.width - 2 * Self.padding
    name.frame = fitsOneLine(bounds.width) ? CGRect(x: 2, y: y, width: max(0, bounds.width - 4), height: n)
      : CGRect(x: Self.padding - 2, y: y, width: inner + 4, height: n)
    y += n
    if let line = statusLine {
      line.frame = CGRect(x: Self.padding - 2, y: y + 6, width: inner + 4, height: ceil(line.intrinsicContentSize.height))
    }
    if pin.superview != nil {
      // Pinned: filled in the panel's quiet gray, shown at rest (the accent measured 2.7-3.0:1 on the tile in light and
      // Magic, and it's never recoloured to pass, design rules C3 and C10: filled vs outline is the state's cue,
      // design rule C6); the label ink while the pin itself is hovered. Unpinned: an outline shown only while the tile
      // is hovered (design rule S3); there for VoiceOver, its tooltip and a click all the same.
      let pinned = look.pinned
      pin.show(symbol: pinned ? "pin.fill" : "pin", color: pinHovered ? .labelColor : ExtensionsManager.quietInk)
      pin.showsGlyph = pinned || hovered
      if pinTip == nil { pinTip = ToolTip(on: pin, app: app, text: { [weak self] in self?.isPinned == true ? "Unpin" : "Pin to top bar" }) }
      pin.setAccessibilityLabel(pinned ? "Unpin \(info.name)" : "Pin \(info.name)")
      pin.frame = CGRect(x: bounds.width - 4 - 22, y: 4, width: 22, height: 22)
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// Hovered or not: the hover fill and emboss, and an unpinned one's pin. Unhovered, the pin isn't either.
  func setHover(_ on: Bool) {
    guard on != hovered || (!on && pinHovered) else { return }
    hovered = on
    if !on { pinHovered = false }
    needsLayout = true
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHover(true) } }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) {
    if pinHovered {
      pinHovered = false
      needsLayout = true
    }
    if let pointerCrossed { pointerCrossed() } else { setHover(false) }
  }
  // Pointer action: none — the hover look
  override func mouseMoved(with event: NSEvent) {
    let over = pin.superview != nil && pin.frame.contains(convert(event.locationInWindow, from: nil))
    if over != pinHovered { pinHovered = over; needsLayout = true }
  }

  // Pointer action: extension-drag
  override func mouseDown(with event: NSEvent) {
    mouseDownAt = event.locationInWindow
    held = true
    needsLayout = true
  }

  // Pointer action: extension-drag
  override func mouseDragged(with event: NSEvent) {
    guard draggable, let start = mouseDownAt else { return }
    let p = event.locationInWindow
    guard hypot(p.x - start.x, p.y - start.y) > 3 else { return }
    mouseDownAt = nil
    // `.onDrag { NSItemProvider(object: info.id as NSString) }`.
    let item = NSDraggingItem(pasteboardWriter: info.id as NSString)
    let image = NSImage(size: bounds.size)
    // The dragged picture is the tile in its colors, without the zone's gray.
    let gray = grayscale
    grayscale = 0
    layoutSubtreeIfNeeded()
    if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
      cacheDisplay(in: bounds, to: rep)
      image.addRepresentation(rep)
    }
    grayscale = gray
    item.setDraggingFrame(bounds, contents: image)
    dragBegan?()
    // Pointer action: extension-drag
    beginDraggingSession(with: [item], event: event, source: self)
  }

  // Pointer action: extension-drag
  override func mouseUp(with event: NSEvent) {
    held = false
    needsLayout = true
    defer { mouseDownAt = nil }
    guard mouseDownAt != nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    click()
  }

  override func accessibilityPerformPress() -> Bool { click(); return true }

  private func click() {
    let model = system.model
    if info.needsPermissionApproval {
      system.reviewNewPermissions(info.id, activate: scope == .disabled)
    } else if scope == .disabled, let workspaceID {
      model.enableInWorkspace(info.id, workspace: workspaceID)
      Task { await model.syncChromeEnabledState(for: workspaceID) }
    } else {
      system.togglePopup(info.id)
    }
  }

  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .move }

  func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
    held = false
    needsLayout = true
  }

  /// `ExtensionTileMenu`.
  // Pointer action: extension-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    let model = system.model
    let system = system
    let info = info
    let workspaceID = workspaceID
    let enabled = scope != .disabled
    let global = scope == .global
    var items: [DewMenuItem] = []
    if info.needsPermissionApproval {
      items.append(.button("Allow new permissions") { [scope] in system.reviewNewPermissions(info.id, activate: scope == .disabled) })
      items.append(.divider)
    }
    if enabled {
      items.append(.button("Options", enabled: info.optionsURL != nil) { system.openOptions(info.id) })
      items.append(.divider)
      let pinned = model.isPinned(info.id, in: workspaceID)
      items.append(.button("Pin to top bar", checked: pinned) { model.setPinned(info.id, in: workspaceID, pinned: !pinned) })
    }
    if !global || !enabled {
      items.append(.button("Activate in all workspaces") {
        model.move(info.id, to: .global, from: workspaceID)
        Task { await model.syncChromeEnabledState(for: workspaceID) }
      })
    }
    if global || !enabled, let workspaceID {
      items.append(.button(system.workspaceLabel(workspaceID).map { "Activate only in \($0)" } ?? "Activate only in this workspace") {
        model.move(info.id, to: .workspace(workspaceID), from: workspaceID)
        Task { await model.syncChromeEnabledState(for: workspaceID) }
      })
    }
    // An extension the person loaded from a folder, not a password manager: agents may debug it while this is on
    // (`AgentDebugExtensions`). The person's alone: a click from `dew` is refused.
    if model.canLetAgentsDebug(info.id) {
      let on = model.letsAgentsDebug(info.id)
      items.append(.divider)
      items.append(.button("Let agents debug", checked: on) {
        if AgentInput.refuse(AgentDebugExtensions.personOnly) { return }
        model.setLetsAgentsDebug(info.id, !on)
      })
    }
    // One that can control pages, while it controls one or is stopped (`ExtensionDebuggers`): every other extension's
    // menu stays as it is.
    if ExtensionDebuggers.canDebug(info), let status = ExtensionDebuggers.shared.status(of: info.id) {
      let debuggers = ExtensionDebuggers.shared
      items.append(.divider)
      switch status {
      case .stopped: items.append(.button("Resume controlling pages") { debuggers.resume(info.id) })
      case .controls: items.append(.button("Stop controlling pages") { debuggers.stop(info.id) })
      }
    }
    // Its kept camera or microphone answer (its card's Always allow or Never allow): Website settings with it chosen,
    // where it can be changed or reset.
    if let sites = app.commandSystem?.sitePreferences,
       !ExtensionMediaEditor.listed([info], store: sites.store, engine: sites.engine).isEmpty {
      let app = app
      items.append(.divider)
      items.append(.button("Camera and microphone") {
        app.commandSystem?.env.modals.present(.preferencesList(host: ExtensionMediaEditor.listKey(info.id)))
      })
    }
    items.append(.divider)
    if enabled { items.append(.button("Disable") { system.disable(info.id) }) }
    items.append(.button("Uninstall") { system.uninstall(info.id) })
    items.append(.divider)
    items.append(.button("Check for updates") {
      Task {
        await model.controller.refresh()
        system.context.showToast(ToastRequest(title: "Already up to date!", subtitle: "\(info.name) \(info.version)", icon: "checkmark.circle.fill",
                                              importance: .critical, sentiment: .positive))
      }
    })
    // `Text("Version: …")` in a menu: shown, not chosen.
    items.append(.button("Version: \(info.version)", enabled: false) {})
    return Menus.menu(items)
  }
}
