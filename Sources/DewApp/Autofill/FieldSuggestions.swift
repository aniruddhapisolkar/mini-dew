import AppKit
import DewCore

/// Over a page view (its frame, top left): the saved logins under the focused login field
/// (`CredentialsSuggestionsOverlay`), or the saved addresses and cards under an address or card field
/// (`AutofillSuggestionsOverlay`). The list hangs 2 pt under the field, its left at the field's (kept inside the page),
/// the script's CSS pixels turned into points (× devicePixelRatio / backing scale, so page zoom counts). It fades in
/// and out on the change's animation: at once when there's none, as with the controllers' changes. Clicks reach it
/// only while it shows.
@MainActor
final class SuggestionsOverlay: NSView {
  enum Source {
    case passwords(PasswordsSystem)
    case autofill(AutofillSystem)
  }

  private let source: Source
  private let tabID: UUID
  private let app: AppState
  private let cardShadow = CardShadow(style: .glassPanel)
  private var list: SuggestionList?
  private var observation: StateObservation?
  /// What the list shows, as `sync` read it (`layout()` reads only this).
  private var shown: Model?

  init(app: AppState, source: Source, tabID: UUID) {
    self.app = app
    self.source = source
    self.tabID = tabID
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(cardShadow)
    observation = StateObservation(value: { [weak self] in self?.model() }, changed: { [weak self] motion in self?.sync(motion: motion) })
    sync()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// What the list shows now: its rows, the highlighted one, where the field is (points, in the page), and its actions.
  struct Model: Equatable {
    var rows: [SuggestionList.Row]
    var trailing: SuggestionList.Row?
    var selected: Int
    var field: CGRect
  }

  private func model() -> Model? {
    switch source {
    case .passwords(let system):
      guard let s = system.controller.suggestions[tabID], s.visible, system.controller.isActive, let rect = s.pageRect else { return nil }
      let scale = CGFloat(s.devicePixelRatio) / max(system.backingScale(), 1)
      // Passkeys first (the page's passkey autofill request, patch 0067), then a phone or security key, then logins.
      // On a one-time-code field, only the site's logins that have a code, and nothing else; a pick fills the code.
      var rows = s.passkeys.map { p in
        SuggestionList.Row(icon: "person.badge.key.fill", title: p.accountName.isEmpty ? "Passkey" : p.accountName,
                               subtitle: "Passkey for \(p.rpID)")
      }
      if s.offersOtherDevice {
        rows.append(SuggestionList.Row(icon: "iphone", title: "Use a phone or security key", subtitle: "Passkey on another device"))
      }
      rows += s.credentials.map { c in
        SuggestionList.Row(icon: s.isCode ? "lock.rotation" : "key.fill", title: c.username.isEmpty ? "(no username)" : c.username,
                               subtitle: s.isCode ? "One-time code from \(c.prettyHostWithLabel)" : "from \(c.prettyHostWithLabel)")
      }
      if !s.isCode {
        rows.append(SuggestionList.Row(icon: "ellipsis.circle.fill", title: "More Passwords", subtitle: "from other websites"))
      }
      let trailing = s.showsImportRow
        ? SuggestionList.Row(icon: "square.and.arrow.down", title: "From Safari, Chrome…", subtitle: "Import passwords from other browsers") : nil
      return Model(rows: rows, trailing: trailing, selected: s.selectedIndex,
                   field: CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale))
    case .autofill(let system):
      guard let s = system.controller.suggestions[tabID], s.visible, system.controller.isActive, let rect = s.pageRect else { return nil }
      let scale = CGFloat(s.devicePixelRatio) / max(system.passwords?.backingScale() ?? 2, 1)
      var rows = s.addresses.map { address -> SuggestionList.Row in
        let value = AutofillController.value(of: address, for: s.field)
        let rest = [address.label, address.summary].filter { !$0.isEmpty && $0 != value }.joined(separator: " · ")
        return SuggestionList.Row(icon: "house.fill", title: value, subtitle: rest.isEmpty ? address.title : rest)
      }
      // Brand and last four only; the number is read after Touch ID, to fill.
      rows += s.cards.map { card in
        SuggestionList.Row(icon: "creditcard.fill", title: card.displayName, subtitle: card.summary.isEmpty ? "Fill with Touch ID" : card.summary)
      }
      let trailing = SuggestionList.Row(icon: "ellipsis.circle.fill", title: s.kind == .card ? "Manage cards" : "Manage addresses",
                                            subtitle: "In Settings")
      return Model(rows: rows, trailing: trailing, selected: s.selectedIndex,
                   field: CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale))
    }
  }

  static let passwordsProbeID = "passwords.suggestions"

  private func sync(motion: Animation? = nil) {
    shown = model()
    guard let model = shown else {
      if let list {
        // Gone with the list: a touch while it fades picks nothing.
        list.touch?.stop()
        if case .passwords = source { UIAnchors.unregister(list, id: Self.passwordsProbeID) }
        Self.fadeOut(list, motion: motion)
      }
      list = nil
      cardShadow.isHidden = true
      return
    }
    if list == nil {
      let view = SuggestionList(app: app)
      defer { Self.fadeIn(view, motion: motion) }
      let tabID = tabID
      switch source {
      case .passwords(let system):
        // Under `--e2e`, the logins' list is anchored as `passwords.suggestions`.
        if UIAnchors.underE2E { UIAnchors.register(view, id: Self.passwordsProbeID) }
        view.choose = { [weak system] index in system?.controller.selectRow(tabID: tabID, index: index) }
        view.hover = { [weak system] index in system?.controller.highlight(tabID: tabID, index: index) }
        view.keepAlive = { [weak system] in system?.controller.cancelHide(tabID) }
        // Only a list the person opened waits for a touch (`PasswordsController.Suggestion.byPerson`, per field).
        view.touch = ListTouchID(host: view, picker: system.controller, tabID: tabID,
                                 authenticator: { [weak system] in system?.authenticator })
      case .autofill(let system):
        view.choose = { [weak system] index in
          // The person's click: not `dew ui click` (an agent mustn't fill what it can then read).
          guard AutofillSystem.isPersonEvent(NSApp.currentEvent) else { return }
          system?.controller.selectRow(tabID: tabID, index: index)
        }
        view.hover = { [weak system] index in system?.controller.highlight(tabID: tabID, index: index) }
        view.keepAlive = { [weak system] in system?.controller.cancelHide(tabID) }
        // The cards' list opens only for the person's own click or Tab (`AutofillController`).
        if let passwords = system.passwords {
          view.touch = ListTouchID(host: view, picker: system.controller, tabID: tabID,
                                   authenticator: { [weak passwords] in passwords?.authenticator })
        }
      }
      view.touch?.onChange = { [weak self] in self?.sync() }
      addSubview(view)
      list = view
    }
    list?.touch?.update()
    list?.show(model.rows, trailing: model.trailing, selected: model.selected, glyph: list?.touch?.glyph)
    needsLayout = true
  }

  /// Fades in on `motion`: from clear to full; at once without one.
  private static func fadeIn(_ view: NSView, motion: Animation?) {
    guard let motion, let layer = view.layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.opacity = 0
    CATransaction.commit()
    LayerMotion.set(layer, "opacity", to: 1, animation: motion)
  }

  /// `.opacity` removal on `motion`: it stays where it was, taking no clicks (it's no longer `list`), until it has faded.
  private static func fadeOut(_ view: NSView, motion: Animation?) {
    guard let motion, let layer = view.layer, view.window != nil else {
      view.removeFromSuperview()
      return
    }
    LayerMotion.set(layer, "opacity", to: 0, animation: motion)
    DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration) { [weak view] in view?.removeFromSuperview() }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let list, !list.isHidden else { return nil }
    let local = convert(point, from: superview)
    return list.frame.contains(local) ? super.hitTest(point) : nil
  }

  override func layout() {
    super.layout()
    cardShadow.frame = bounds
    guard let list, let model = shown else { cardShadow.isHidden = true; return }
    let size = list.fittingSize
    // `.position(x: left + 150, y: bottom + min(height, 300) / 2 + 2)` for a 300 pt list.
    let left = min(max(model.field.minX, 0), max(bounds.width - 300, 0))
    let bottom = min(model.field.maxY, bounds.height - 40)
    let midY = bottom + min(size.height, 300) / 2 + 2
    let frame = CGRect(x: left + 150 - size.width / 2, y: midY - size.height / 2, width: size.width, height: size.height)
    list.frame = frame
    cardShadow.isHidden = false
    cardShadow.show([CardShadow.Card(rect: frame, cornerRadius: SuggestionList.cornerRadius, coverRadius: SuggestionList.cornerRadius)],
                animation: nil)
  }
}

/// `CredentialsListView` / `AutofillListView`: 300 pt, 8 pt in, on the panel glass filled with the accent (dark), r14;
/// the rows scroll (at most 200 pt), then a divider and the last row 6 pt apart. A row: its icon (13 pt in a 16 pt box,
/// primary at 80 %), 7 pt, its title (medium) over its subtitle (subheadline, secondary) 2 pt apart, ⏎ on the highlighted
/// one (or, where a touch picks it, the Touch ID glyph in ⏎'s place: `ListTouchID`), which sits on the ultra-dark surface
/// (r6); 10 × 12 pt in. The ink is light on a dark accent and dark on a light
/// one (the glass is nearly opaque). Hovering highlights; a click chooses.
@MainActor
final class SuggestionList: NSView {
  struct Row: Equatable {
    var icon: String
    var title: String
    var subtitle: String
  }

  static let cornerRadius: CGFloat = 14
  static let rowCornerRadius: CGFloat = cornerRadius - 8
  static let width: CGFloat = 300

  private let app: AppState
  var choose: ((Int) -> Void)?
  var hover: ((Int) -> Void)?
  var keepAlive: (() -> Void)?
  /// Touch ID on the highlighted row (`ListTouchID`); nil where the list has none.
  var touch: ListTouchID?
  private let glass: PanelGlass
  /// Flipped, as the list: its frames (the rows' scroll at the top, the divider and the last row under them) are laid out
  /// top-down. A plain view would put the import row at the top and the logins under it, so a click on the first row
  /// would choose Import.
  private let clip = FlippedView()
  private let scroll = NSScrollView()
  private let document = FlippedView()
  private var rowViews: [RowView] = []
  private let divider = StillLayer()
  private var trailingView: RowView?
  private var selected = -1
  /// Where the pointer was when the keys (or the page) last moved the selection: neither a row's enter nor a scroll
  /// under it takes the selection until it has moved from there (`RestingPointer`, as the list modals' rows).
  private var pointer = RestingPointer()
  /// The scrolling row under the pointer, by index, read again as the rows scroll under a still pointer (momentum too)
  /// and on a row's enter (`ScrollHover`): it takes the selection (`hover`), once the pointer has moved since the keys
  /// last moved it. From then on the selection follows the rows under the pointer as they scroll.
  private lazy var rowHover: ScrollHover<Int> = ScrollHover(scroll, scrolled: { [weak self] sync in
    guard let self, self.pointer.pointerMoved() else { return }
    sync()
  }, row: { [weak self] sample in
    guard let self, let row = sample.row(in: self.rowViews) else { return nil }
    return self.rowViews.firstIndex { $0 === row }
  }, changed: { [weak self] _, index in
    guard let self, let index, self.pointer.pointerMoved() else { return }
    self.hover?(index)
  })
  private var tracking: NSTrackingArea?
  private var observation: StateObservation?
  /// The accent the panel is filled with, read by `observation` (not in `layout()`).
  private var accent: NSColor

  init(app: AppState) {
    self.app = app
    accent = app.palette.accent
    glass = PanelGlass(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    glass.cornerRadius = Self.cornerRadius
    // `.environment(\.colorScheme, .dark)` around the glass.
    glass.appearance = NSAppearance(named: .darkAqua)
    addSubview(glass)
    clip.wantsLayer = true
    clip.layer?.cornerRadius = Self.cornerRadius
    clip.layer?.cornerCurve = .continuous
    clip.layer?.masksToBounds = true
    addSubview(clip)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.documentView = document
    // A scroll reads the row under the pointer (`rowHover`).
    _ = rowHover
    clip.addSubview(scroll)
    clip.layer?.addSublayer(divider)
    observation = StateObservation(value: { [weak app] in app.map { PaletteColors($0.palette) } }, changed: { [weak self] _ in
      guard let self else { return }
      self.accent = self.app.palette.accent
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// `inkScheme`.
  private var ink: NSAppearance {
    guard let dark = NSAppearance(named: .darkAqua) else { return NSAppearance(named: .darkAqua)! }
    return accent.preferredColorScheme(for: dark) == .dark ? dark : NSAppearance(named: .aqua)!
  }

  /// `glyph`: the Touch ID glyph the highlighted row shows in ⏎'s place (a touch picks it); nil: ⏎.
  func show(_ rows: [Row], trailing: Row?, selected: Int, glyph: TouchIDGlyph? = nil) {
    let scrollTo = selected != self.selected
    // The keys (or the page) moved the selection: the pointer takes it again once it moves, at its next row.
    if scrollTo, selected != rowHover.current {
      pointer.rest()
      rowHover.forget()
    }
    self.selected = selected
    while rowViews.count < rows.count {
      let index = rowViews.count
      let view = RowView(app: app)
      view.tap = { [weak self] in self?.choose?(index) }
      // Read from the pointer: an enter can come late or out of order as the rows scroll.
      view.enter = { [weak self] in self?.rowHover.sync() }
      view.press = { [weak self] in self?.keepAlive?() }
      document.addSubview(view)
      rowViews.append(view)
    }
    while rowViews.count > rows.count { rowViews.removeLast().removeFromSuperview() }
    for (index, row) in rows.enumerated() { rowViews[index].show(row, selected: index == selected, glyph: index == selected ? glyph : nil) }
    if let trailing {
      if trailingView == nil {
        let view = RowView(app: app)
        view.press = { [weak self] in self?.keepAlive?() }
        clip.addSubview(view)
        trailingView = view
      }
      // Its index follows the rows above it.
      let index = rows.count
      trailingView?.tap = { [weak self] in self?.choose?(index) }
      trailingView?.enter = { [weak self] in self?.hover?(index) }
      trailingView?.show(trailing, selected: selected == rows.count)
    } else {
      trailingView?.removeFromSuperview()
      trailingView = nil
    }
    needsLayout = true
    layoutSubtreeIfNeeded()
    // `.onChange(of: selectedIndex) { scroller.scrollTo(index) }`: the highlighted row into view.
    if scrollTo, selected >= 0, selected < rowViews.count {
      document.scrollToVisible(rowViews[selected].frame)
    }
  }

  private var rowsHeight: CGFloat { CGFloat(rowViews.count) * RowView.height }

  override var fittingSize: NSSize {
    var h = 8 + min(rowsHeight, 200) + 8
    if trailingView != nil { h += 6 + 1 + 6 + RowView.height }
    return NSSize(width: Self.width, height: h)
  }

  override func layout() {
    super.layout()
    let appearance = ink
    glass.frame = bounds
    // `PanelGlass(fill: theme.accent)`.
    glass.fillColor = accent
    clip.frame = bounds
    let shown = min(rowsHeight, 200)
    scroll.frame = CGRect(x: 8, y: 8, width: bounds.width - 16, height: shown)
    document.frame = CGRect(x: 0, y: 0, width: bounds.width - 16, height: rowsHeight)
    for (index, view) in rowViews.enumerated() {
      view.appearance = appearance
      view.frame = CGRect(x: 0, y: CGFloat(index) * RowView.height, width: bounds.width - 16, height: RowView.height)
    }
    var y = 8 + shown
    if let trailingView {
      y += 6
      let pixel = 1 / max(1, window?.backingScaleFactor ?? 2)
      divider.isHidden = false
      divider.backgroundColor = NSColor.separatorColor.cgColor(in: appearance)
      divider.frame = CGRect(x: 8, y: y, width: bounds.width - 16, height: max(pixel, 1))
      y += 1 + 6
      trailingView.appearance = appearance
      trailingView.frame = CGRect(x: 8, y: y, width: bounds.width - 16, height: RowView.height)
    } else {
      divider.isHidden = true
    }
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    touch?.hostWillMove(toWindow: newWindow)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    touch?.hostDidMoveToWindow()
  }

  override func viewDidHide() {
    super.viewDidHide()
    touch?.hostDidHide()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    touch?.hostDidUnhide()
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — keeps the suggestions up
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — keeps the suggestions up
  override func mouseEntered(with event: NSEvent) { keepAlive?() }

  final class FlippedView: NSView {
    override var isFlipped: Bool { true }
  }

  final class RowView: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private let app: AppState
    static var height: CGFloat { DewType.height(10 + 16 + 2 + 14 + 10, lines: 2) }
    var tap: (() -> Void)?
    var enter: (() -> Void)?
    var press: (() -> Void)?
    private let surface = StillLayer()
    private let luminosity = StillLayer()
    private let burn = StillLayer()
    private let icon = StillLayer()
    private let title = wrappingLabel("", size: 13, weight: .medium, lines: 1)
    private let subtitle = wrappingLabel("", size: 11, color: .secondaryLabelColor, lines: 1)
    private var caps: [CALayer] = []
    /// ⏎ is drawn on the row (the specs check the slot is never empty).
    var showsReturnKey: Bool { !caps.isEmpty }
    private var row: Row?
    private var picked = false
    /// The Touch ID glyph, in ⏎'s place on the highlighted row.
    private var glyph: TouchIDGlyph?
    private var tracking: NSTrackingArea?

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      // `UltraDarkSurface`: black 10 % in luminosity, then #DADADA 92 % color burn.
      surface.cornerRadius = SuggestionList.rowCornerRadius
      surface.cornerCurve = .continuous
      surface.masksToBounds = true
      luminosity.backgroundColor = NSColor.black.withAlphaComponent(0.1).cgColor
      luminosity.compositingFilter = CommandSurfaces.ciName("luminosityBlendMode")  // the luminosity blend
      burn.backgroundColor = NSColor(srgbRed: 0xDA / 255, green: 0xDA / 255, blue: 0xDA / 255, alpha: 0.92).cgColor
      burn.compositingFilter = "colorBurnBlendMode"
      surface.addSublayer(luminosity)
      surface.addSublayer(burn)
      for layer in [surface, luminosity, burn, icon] { layer.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull(), "contents": NSNull()] }
      layer?.addSublayer(surface)
      layer?.addSublayer(icon)
      addSubview(title)
      addSubview(subtitle)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ row: Row, selected: Bool, glyph: TouchIDGlyph? = nil) {
      guard row != self.row || selected != picked || glyph !== self.glyph else { return }
      if glyph !== self.glyph {
        // Moved to another row (or replaced): only this row's own copy goes.
        if self.glyph?.superview === self { self.glyph?.removeFromSuperview() }
        self.glyph = glyph
        if let glyph, glyph.superview !== self { addSubview(glyph) }
      }
      self.row = row
      picked = selected
      title.stringValue = row.title
      subtitle.stringValue = row.subtitle
      setAccessibilityLabel(row.title)
      setAccessibilitySelected(selected)
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      surface.frame = bounds
      luminosity.frame = bounds
      burn.frame = bounds
      surface.opacity = picked ? 1 : 0
      title.textColor = .labelColor
      if let row, let drawn = IconGlyph.draw(.symbol(row.icon), .init(color: NSColor.labelColor.opacity(0.8), fontSize: 13, size: 16, height: 16),
                                                 cache: nil, offline: true, appearance: appearance, scale: scale) {
        drawn.apply(to: icon)
        icon.contentsScale = scale
        icon.frame = drawn.frame.offsetBy(dx: 12, dy: (bounds.height - 16) / 2)
      }
      for cap in caps { cap.removeFromSuperlayer() }
      caps = []
      var right = bounds.width - 12
      if picked, let glyph {
        // A touch picks this row: the glyph in ⏎'s place (⏎ still picks it), 10 pt above and below it as in the cards'
        // strip, and clear of the words. Before macOS has drawn it once, nothing of it shows: ⏎ is drawn there meanwhile.
        let frame = CGRect(x: right - ListTouchID.glyphSize, y: ((bounds.height - ListTouchID.glyphSize) / 2).rounded(),
                           width: ListTouchID.glyphSize, height: ListTouchID.glyphSize)
        if glyph.frame != frame { glyph.frame = frame }
      }
      if picked, let glyph, !glyph.showsNothing {
        right -= ListTouchID.glyphSize + ListTouchID.glyphGap
      } else if picked, let host = layer, let drawn = Keycap.image("return", highlighted: true, size: 20, style: .text,
                                                                // `.text` caps take no theme color (no palette read here).
                                                                colors: PaletteColors(), appearance: appearance, scale: scale) {
        right -= drawn.layout.width
        _ = Keycap.place([drawn], in: &caps, parent: host, x: right, midY: bounds.midY, scale: scale)
      }
      let x: CGFloat = 12 + 16 + 7
      let t = title.intrinsicContentSize, s = subtitle.intrinsicContentSize
      let top = (bounds.height - (16 + 2 + 14)) / 2
      title.frame = CGRect(x: x - 2, y: top + (16 - t.height) / 2, width: max(0, min(t.width, right - x + 4)), height: t.height)
      subtitle.frame = CGRect(x: x - 2, y: top + 16 + 2 + (14 - s.height) / 2, width: max(0, min(s.width, right - x + 4)), height: s.height)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the suggestion
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — highlights the suggestion
    override func mouseEntered(with event: NSEvent) { enter?() }
    /// A press keeps the list alive through the field's blur (clicks can arrive without a prior hover).
    // Pointer action: none — keeps the suggestions up while pressed
    override func mouseDown(with event: NSEvent) { press?() }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { tap?() }
    }
    override func accessibilityPerformPress() -> Bool { tap?(); return true }
  }
}
