import AppKit
import DewCore

/// The strip's "+N" tile: the well's last place when more favorites than fit ("Favorite rows", `FavoriteStripFit`),
/// as wide as a tile there (30 × 22, r6), its count in the label's quieter color; hovered, the tiles' highlight, and lit
/// while its drawer is open. A click opens the rest in `StripFavoritesDrawer`, or closes it.
@MainActor
final class StripMoreFavoritesTile: NSView {
  private let app: AppState
  private let fill = StillLayer()
  private let label = Label(labelWithString: "")
  private var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?
  /// The favorites it stands for.
  var count = 0 {
    didSet {
      guard count != oldValue else { return }
      label.stringValue = "+\(count)"
      needsLayout = true
    }
  }
  /// Its drawer is open.
  var open = false { didSet { if open != oldValue { needsLayout = true } } }
  var cornerRadius: CGFloat = 6 { didSet { fill.cornerRadius = cornerRadius } }
  var pressed: (() -> Void)?

  init(app: AppState) {
    self.app = app
    super.init(frame: CGRect(origin: .zero, size: StripFavoriteTile.wellSize))
    wantsLayer = true
    fill.cornerCurve = .continuous
    layer?.addSublayer(fill)
    DewType.track(label, 12, weight: .medium)
    label.textColor = .secondaryLabelColor
    label.alignment = .center
    addSubview(label)
    ViewAnchors.tag(self, "strip.moreFavorites")
    addGestureRecognizer(TitlebarClickClaim(target: nil, action: nil))
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    tip = ToolTip(on: self, app: app) { [weak self] in self.map { [DewToolTip("\($0.count) more favorites")] } ?? [] }
    Pointer.button(self) { true }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, let superview else { return nil }
    return bounds.contains(convert(point, from: superview)) ? self : nil
  }
  override func accessibilityLabel() -> String? { "\(count) more favorites" }
  override func accessibilityPerformPress() -> Bool { pressed?(); return true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  // Pointer action: none — a plain click opens or closes its drawer
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a plain click opens or closes its drawer
  override func mouseUp(with event: NSEvent) {
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    pressed?()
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
  override func mouseEntered(with event: NSEvent) { hovering = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fill.frame = bounds
    let color = open ? StripColors.selected(app) : hovering ? app.palette.frameHighlight : .clear
    fill.backgroundColor = color.cgColor(in: effectiveAppearance)
    CATransaction.commit()
    let h = ceil(label.intrinsicContentSize.height)
    label.frame = CGRect(x: 0, y: ((bounds.height - h) / 2).rounded(), width: bounds.width, height: h)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }
}

/// The favorites the strip's well has no room for (`StripMoreFavoritesTile`): the folder drawer's panel (its glass,
/// r14, 300 wide, the floating panel's shadow, design rule G9), hanging from the "+N" tile as a folder's drawer from its
/// pill (`SidebarStrip.placeFavoritesDrawer`), a row for each with the drawer's row look (favicon and title, the hover
/// tint raised). A click opens the favorite and closes the drawer; Esc, the tile again or a click elsewhere close it.
/// No drag in it: favorites reorder in the sidebar's grid and the well.
@MainActor
final class StripFavoritesDrawer: NSView {
  static let width = StripDrawer.width
  /// Its frame's room round the panel for the shadow, as the folder drawer's.
  static let room: CGFloat = 16
  private let app: AppState
  private let panelShadow = CardShadow(style: .floatingSidebar)
  private let background: FloatingPanel
  private let clip = StripDropPanel()
  /// The rows scroll past `maxHeight`, as a long folder's drawer does.
  private let scroll = NSScrollView()
  private let content = StripPagesList.Flipped()
  private var rows: [Row] = []
  /// As tall as it may grow before its rows scroll (the strip's: 60 % of the window, as the folder drawer).
  var maxHeight: CGFloat = 400
  private var monitor: Any?
  /// Closes it (the strip forgets it's open).
  var close: (() -> Void)?
  /// Where a click doesn't close it: the "+N" tile (its own click toggles it), in window coordinates.
  var keepsClicks: () -> CGRect? = { nil }

  /// The favorites it lists, in order.
  var favorites: [BrowserTab] = [] {
    didSet {
      guard favorites.map(\.id) != oldValue.map(\.id) else { return }
      sync()
    }
  }

  init(app: AppState) {
    self.app = app
    background = FloatingPanel(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(panelShadow)
    addSubview(clip)
    clip.wantsLayer = true
    clip.layer?.cornerRadius = 14
    clip.layer?.cornerCurve = .continuous
    clip.layer?.masksToBounds = true
    clip.addSubview(background)
    background.cornerRadius = 14
    scroll.drawsBackground = false
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsetsZero
    scroll.hasVerticalScroller = false
    scroll.hasHorizontalScroller = false
    scroll.horizontalScrollElasticity = .none
    scroll.contentView.drawsBackground = false
    scroll.documentView = content
    clip.addSubview(scroll)
    ViewAnchors.tag(clip, "strip.favoritesDrawer")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  /// Only the panel takes the pointer, not the shadow's room round it.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, let superview, clip.frame.contains(convert(point, from: superview)) else { return nil }
    return super.hitTest(point)
  }

  /// The rows' height: 6 pt round them, a row pitch each, as the folder drawer's list.
  private var listHeight: CGFloat { 12 + CGFloat(max(1, favorites.count)) * RowSize.pitch }
  /// The panel's height: its rows', up to `maxHeight` (then they scroll).
  var panelHeight: CGFloat { min(maxHeight, listHeight) }

  private func sync() {
    let byID = Dictionary(rows.map { ($0.tab.id, $0) }, uniquingKeysWith: { a, _ in a })
    var next: [Row] = []
    for tab in favorites {
      if let row = byID[tab.id], row.tab === tab { next.append(row); continue }
      let row = Row(app: app, tab: tab)
      row.picked = { [weak self] tab, goesHome in
        self?.close?()
        self?.app.clickFavorite(tab, goesHome: goesHome)
      }
      content.addSubview(row)
      next.append(row)
    }
    for row in rows where !next.contains(where: { $0 === row }) { row.removeFromSuperview() }
    rows = next
    needsLayout = true
  }

  /// Shown or hidden: while shown, Esc and a click elsewhere close it.
  func setShown(_ shown: Bool) {
    isHidden = !shown
    if shown, monitor == nil {
      // Pointer action: none — closes the drawer on Esc or a click away (plumbing)
      monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
        guard let self, !self.isHidden, event.window === self.window else { return event }
        if event.type == .keyDown {
          guard event.keyCode == 53 else { return event }
          self.close?()
          return nil
        }
        let point = event.locationInWindow
        let panel = self.clip.convert(self.clip.bounds, to: nil)
        if !panel.contains(point), !(self.keepsClicks()?.contains(point) ?? false) { self.close?() }
        return event
      }
    } else if !shown, let monitor {
      NSEvent.removeMonitor(monitor)
      self.monitor = nil
    }
  }

  override func layout() {
    super.layout()
    let panel = bounds.insetBy(dx: Self.room, dy: Self.room)
    clip.frame = panel
    background.frame = clip.bounds
    panelShadow.frame = bounds
    panelShadow.show([CardShadow.Card(rect: panel, cornerRadius: 14, coverRadius: 14)], animation: nil)
    scroll.frame = clip.bounds
    content.frame = CGRect(x: 0, y: 0, width: panel.width, height: listHeight)
    let inset = RowSize.gap / 2
    for (i, row) in rows.enumerated() {
      row.frame = CGRect(x: 6, y: 6 + CGFloat(i) * RowSize.pitch + inset, width: panel.width - 12, height: RowSize.pill)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// A favorite's row: the drawer row's look (`StripDrawerRow`): favicon in the column's icon slot, the title 13, the
  /// hover tint raised (the emboss and a key's bottom; pressed, flat); lit while it's the open favorite.
  final class Row: NSView {
    private let app: AppState
    let tab: BrowserTab
    private let fill = StillLayer()
    private let emboss = Emboss()
    private let keyEdge = KeyEdge()
    private let favicon: Favicon
    private let title = Label(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var observation: StateObservation?
    private var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
    private var pressed = false { didSet { if pressed != oldValue { needsLayout = true } } }
    private var active = false
    /// Its favorite picked, and whether the press goes home (`AppState.pressGoesHome`).
    var picked: ((BrowserTab, Bool) -> Void)?
    private var pressGoesHome = false

    init(app: AppState, tab: BrowserTab) {
      self.app = app
      self.tab = tab
      favicon = Favicon(app: app)
      super.init(frame: .zero)
      wantsLayer = true
      fill.cornerRadius = Metrics.tabRowCornerRadius
      fill.cornerCurve = .continuous
      layer?.addSublayer(emboss.shadow)
      layer?.addSublayer(fill)
      layer?.addSublayer(keyEdge.side)
      layer?.addSublayer(keyEdge.foot)
      layer?.addSublayer(emboss.light)
      favicon.tab = tab
      addSubview(favicon)
      DewType.track(title, 13)
      title.lineBreakMode = .byTruncatingTail
      addSubview(title)
      ViewAnchors.tag(self, "strip.favoritesDrawer.row.\(tab.id.uuidString)")
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      DewType.observe(self) { [weak self] in self?.needsLayout = true }
      observation = StateObservation(read: { [weak self] in
        guard let self else { return }
        _ = self.app.activeFavorite?.id
        _ = self.tab.titleForTabRow
        _ = self.app.palette.accent
      }, changed: { [weak self] _ in self?.sync() })
      sync()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func accessibilityLabel() -> String? { tab.titleForTabRow }
    override func accessibilityPerformPress() -> Bool { picked?(tab, app.actions.clickGoesHome(tab)); return true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func sync() {
      active = app.activeFavorite === tab
      title.stringValue = tab.titleForTabRow
      needsLayout = true
    }

    // Pointer action: favorite-click
    override func mouseDown(with event: NSEvent) {
      pressed = true
      pressGoesHome = app.pressGoesHome(event, on: tab)
    }
    // Pointer action: favorite-click
    override func mouseUp(with event: NSEvent) {
      pressed = false
      guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      picked?(tab, pressGoesHome)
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
    override func mouseEntered(with event: NSEvent) { hovering = true }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let dark = ColorMath.isDark(appearance)
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      fill.frame = bounds
      let color: NSColor = active ? StripColors.selected(app) : hovering ? StripColors.hover(app) : .clear
      fill.backgroundColor = color.cgColor(in: appearance)
      let raised = (active || hovering) && !pressed
      keyEdge.update(rect: bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: dark, isOn: raised, scale: scale, darkFoot: true)
      emboss.update(rect: bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: dark, isOn: raised, scale: scale)
      CATransaction.commit()
      let iconSlot = CGRect(x: Metrics.tabPadding, y: 0, width: RowSize.iconSlot, height: bounds.height)
      let side = RowSize.favicon
      favicon.size = side
      favicon.frame = CGRect(x: iconSlot.midX - side / 2, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
      let h = ceil(title.intrinsicContentSize.height)
      title.frame = CGRect(x: iconSlot.maxX, y: ((bounds.height - h) / 2).rounded(),
                           width: max(0, bounds.width - iconSlot.maxX - Metrics.tabPadding), height: h)
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }
  }
}
