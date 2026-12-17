import AppKit
import DewCore
import Observation

// "Customize Buttons" over the window (the panel, shield and drag preview, over RootView): while
// customizing, the pages are dimmed and take no clicks, the panel hangs from the top bar centered on the main card, and
// a dragged button follows the pointer with the accent's line where it would land.

/// Over the whole window while customizing (and while a button is dragged): the shields over the pages, the panel and the
/// drag preview. Takes the pointer only where a shield or the panel is. Laid out from the shell's geometry
/// (`place`) and what the editor shows (its own observation).
@MainActor
final class ButtonEditorLayer: NSView {
  private unowned let app: AppState
  private let mainShield = Shield()
  private let sideShield = Shield()
  private var panel: ButtonEditorPanel?
  private let preview = DragPreview()
  private var observation: StateObservation?
  private var dragObservation: StateObservation?
  private var editing = false
  private var geometry: (mainHole: CGRect, sideHole: CGRect?, mainMidX: CGFloat, top: CGFloat)?
  /// The panel's and the shields' coming runs on this; their going is at once (the reference frames, Done 3
  /// times: the panel and the dimming are gone in the first frame that changes).
  private var panelMotion: Animation?

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    for view in [mainShield, sideShield, preview] as [NSView] { addSubview(view) }
    mainShield.isHidden = true
    sideShield.isHidden = true
    editing = app.buttonEditing.isEditing
    observation = StateObservation(value: { [weak app] in app?.buttonEditing.isEditing ?? false }, changed: { [weak self] animation in
      guard let self else { return }
      self.editing = self.app.buttonEditing.isEditing
      // The pages under the shield take no hover either (RootView's `.onChange(of: isEditing)`).
      self.app.updateMouseShield()
      // The change's curve already plays at the app's length; a change made outside one takes fastSnap at it, once.
      self.panelMotion = animation ?? AnimationPolicy.app(.fastSnap)
      self.needsLayout = true
    })
    dragObservation = StateObservation(value: { [weak app] in app?.buttonEditing.drag }, changed: { [weak self] _ in
      self?.updatePreview()
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self || hit === preview ? nil : hit
  }

  /// The pages' holes, the main card's middle and the top bar's bottom (RootView's `geo`). The side page's shield only
  /// once its card has landed (RootView's `SideLanded`: it slides in its own host, `SideCardHostView`).
  func place(_ geo: ShellGeometry, sideLanded: Bool = true) {
    let now = (mainHole: geo.mainHole, sideHole: sideLanded ? geo.sideHole : nil, mainMidX: geo.mainCard.midX, top: geo.topBar.maxY)
    if let geometry, geometry.mainHole == now.mainHole, geometry.sideHole == now.sideHole, geometry.mainMidX == now.mainMidX,
       geometry.top == now.top {
      return
    }
    geometry = now
    needsLayout = true
  }

  override func layout() {
    super.layout()
    preview.frame = bounds
    guard let geometry else { return }
    let motion = AnimationPolicy.app.enabled ? panelMotion : nil
    panelMotion = nil
    for (shield, shown) in [(mainShield, editing), (sideShield, editing && geometry.sideHole != nil)] {
      let arriving = shown && shield.isHidden
      shield.isHidden = !shown
      // `ButtonEditingShield()` in an `if`: the default `.opacity` insertion, on the change's curve (the page dims as the
      // panel comes: captured frames, 255 → 224 over the slide's own frames).
      if arriving, let layer = shield.layer {
        if motion != nil { LayerMotion.set(layer, "opacity", to: 0, animation: nil) }
        LayerMotion.set(layer, "opacity", to: 1, animation: motion)
      }
    }
    if editing {
      mainShield.frame = geometry.mainHole
      if let hole = geometry.sideHole { sideShield.frame = hole }
    }
    if editing {
      // A new panel arrives too (one is made each time customizing starts: the last went when it ended).
      let made = self.panel == nil
      let panel = self.panel ?? {
        let made = ButtonEditorPanel(app: app)
        addSubview(made, positioned: .below, relativeTo: preview)
        self.panel = made
        return made
      }()
      // Centered on the main card, kept inside the window (a narrow one with the sidebar shown has the card off center).
      let fullWidth = min(ButtonEditorPanel.width, bounds.width - 16)
      let mid = min(max(geometry.mainMidX, fullWidth / 2 + 8), bounds.width - fullWidth / 2 - 8)
      // Its edges on pixels (a card centered on a half point put the whole panel between pixels).
      let scale = window?.backingScaleFactor ?? 2
      let minX = ((mid - fullWidth / 2) * scale).rounded() / scale, maxX = ((mid + fullWidth / 2) * scale).rounded() / scale
      let width = maxX - minX
      let height = panel.height(width: width)
      let frame = CGRect(x: minX, y: geometry.top, width: width, height: height)
      let arriving = made || panel.isHidden || panel.leaving
      panel.isHidden = false
      panel.leaving = false
      if arriving, let layer = panel.layer {
        LayerMotion.set(panel, frame: frame, animation: nil)
        if let motion {
          // `.transition(.move(edge: .top).combined(with: .opacity))` on a view framed to the whole root
          // (`.frame(width: size.width, height: size.height, alignment: .top)`): the move is that frame's height, the
          // window's, not the panel's own (captured frames: the panel shows only once the slide is past about 60 %, as
          // the dimming says, and its bottom is where a move of the root's height on fastSnap puts it).
          let rise = bounds.height
          LayerMotion.set(layer, "opacity", to: 0, animation: nil)
          LayerMotion.set(layer, "sublayerTransform.translation.y", to: -rise, animation: nil)
          LayerMotion.set(layer, "opacity", to: 1, animation: motion)
          LayerMotion.set(layer, "sublayerTransform.translation.y", to: 0, animation: motion)
          panel.holdLazyCards(rise: rise, motion: motion)
        }
      } else {
        LayerMotion.set(panel, frame: frame, animation: nil)
      }
    } else if let panel, !panel.isHidden, !panel.leaving {
      // Gone at once, with no removal transition (the reference frames, Done 3 times: the panel is gone in
      // the first frame that changes, every pixel as at the end).
      panel.leaving = true
      panel.ended()
      panel.removeFromSuperview()
      self.panel = nil
    }
  }

  private func updatePreview() {
    preview.show(app.buttonEditing.drag, app: app)
  }

  /// `ButtonEditingShield`: over a page while customizing, dimmed a little (black at 12 %), taking its clicks.
  private final class Shield: NSView {
    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      wantsLayer = true
      layer?.backgroundColor = NSColor.black.withAlphaComponent(0.12).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Pointer action: none — the pages don't take clicks while customizing
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — the pages don't take clicks while customizing
    override func rightMouseDown(with event: NSEvent) {}
    // Pointer action: none — the pages don't take clicks while customizing
    override func scrollWheel(with event: NSEvent) {}
  }

  /// `ButtonDragPreview`: the button under the pointer (its glyph, 30 pt, on the regular material in an 8 pt corner with a
  /// soft shadow), and the accent's line where it would land. Takes no clicks.
  private final class DragPreview: NSView {
    private let mark = StillLayer()
    /// The chip (tagged `buttonEditor.dragging`): our regular material (never Apple's `NSVisualEffectView`) in an
    /// 8 pt continuous corner, the glyph over it. The material is made on the first drag (no blur in the window at
    /// rest).
    private let chip = NSView(frame: CGRect(x: 0, y: 0, width: 30, height: 30))
    private var material: MaxMaterialView?
    private let glyphHolder = NSView(frame: CGRect(x: 0, y: 0, width: 30, height: 30))
    private let glyph = StillLayer()
    private let shadowLayer = StillShapeLayer()
    private var shownItem: ButtonLayout.Item?

    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      wantsLayer = true
      layer?.addSublayer(mark)
      shadowLayer.fillColor = NSColor.black.cgColor
      shadowLayer.shadowColor = NSColor.black.cgColor
      shadowLayer.shadowOpacity = 0.2
      shadowLayer.shadowRadius = 6
      layer?.addSublayer(shadowLayer)
      chip.wantsLayer = true
      chip.layer?.cornerRadius = 8
      chip.layer?.cornerCurve = .continuous
      chip.layer?.masksToBounds = true
      glyphHolder.wantsLayer = true
      glyphHolder.autoresizingMask = [.width, .height]
      glyphHolder.layer?.addSublayer(glyph)
      chip.addSubview(glyphHolder)
      addSubview(chip)
      mark.isHidden = true
      chip.isHidden = true
      shadowLayer.isHidden = true
      isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    func show(_ drag: ButtonEditing.Drag?, app: AppState) {
      guard let drag else {
        mark.isHidden = true
        chip.isHidden = true
        shadowLayer.isHidden = true
        isHidden = true
        shownItem = nil
        ViewAnchors.untag(chip)
        return
      }
      isHidden = false
      let editing = app.buttonEditing
      let appearance = effectiveAppearance
      if let rect = editing.mark(for: editing.target(at: drag.location, for: drag)) {
        mark.isHidden = false
        // A capsule in the accent (Shapes.fill).
        Shapes.fill(mark, rect, radius: min(rect.width, rect.height) / 2)
        mark.backgroundColor = app.palette.accent.cgColor(in: appearance)
      } else {
        mark.isHidden = true
      }
      let frame = CGRect(x: drag.location.x - 15, y: drag.location.y - 15, width: 30, height: 30)
      if material == nil {
        let made = MaxMaterialView(frame: chip.bounds)
        made.material = .popover
        made.blendingMode = .withinWindow
        made.state = .active
        made.ownMaterial = .regular   // the regular material
        made.autoresizingMask = [.width, .height]
        chip.addSubview(made, positioned: .below, relativeTo: glyphHolder)
        material = made
      }
      chip.isHidden = false
      chip.frame = frame
      shadowLayer.isHidden = false
      shadowLayer.frame = frame
      shadowLayer.path = Shapes.continuous(CGRect(origin: .zero, size: frame.size), radius: 8)
      shadowLayer.shadowOffset = Shadow.offset(down: 2, for: shadowLayer)
      if shownItem != drag.item {
        shownItem = drag.item
        let info = BarButtons.describe(drag.item, env: app.commandSystem?.env, library: app.library)
        let scale = window?.backingScaleFactor ?? 2
        if let drawn = IconGlyph.draw(info.icon, .init(color: .secondaryLabelColor, fontSize: Metrics.topBarSymbolSize,
                                                           size: info.icon.isIconLike ? 20 : 16, height: info.icon.isIconLike ? 20 : 16,
                                                           imageCornerRadius: 3),
                                          cache: nil, offline: true, appearance: appearance, scale: scale) {
          drawn.apply(to: glyph)
          glyph.contentsScale = scale
          glyph.bounds = CGRect(origin: .zero, size: drawn.frame.size)
        }
        ViewAnchors.tag(chip, "buttonEditor.dragging")
      }
      glyph.position = CGPoint(x: 15, y: 15)
    }
  }
}

// MARK: - The panel

/// "Customize Buttons"'s panel (`ButtonEditorPanel`): what to drag in (Shown when needed, Hidden, a search for any
/// command with the command bar's list and filter, the Space), Reset to default and Done. Hanging from the top bar: square
/// at the top, 14 pt continuous corners below, on the palette's background with a hairline (the primary at 10 %) and a soft
/// shadow; 14 pt in, its parts 12 pt apart. 580 pt wide, or as wide as the window lets it be.
@MainActor
final class ButtonEditorPanel: NSView, NSTextFieldDelegate {
  static let width: CGFloat = 580
  /// Shown when needed's and Hidden's cards, two to a row in a wide panel (`GridItem(.adaptive(minimum: 250), spacing: 8)`).
  static let cardMinimum: CGFloat = 250

  private unowned let app: AppState
  /// Going away (its fade-out runs).
  var leaving = false
  private let surface = StillShapeLayer()
  private let border = StillShapeLayer()
  /// Reset's and Done's shadows (the panel's shadow under each part, `layout`), from their rounded rects: a shadow set on
  /// their own layers never drew (captures).
  private let buttonShadows = [StillShapeLayer(), StillShapeLayer()]
  private let heading = Label(labelWithString: "Drag buttons into the bars and the sidebar, along them, or off them.")
  private let reset: PromptCard.ActionButton
  private let done: PromptCard.ActionButton
  /// The words, the cards, the search, the Space and the results, in one view over the panel's surface that casts the
  /// panel's shadow from its whole picture (`layout`). A shadow set on each part's own layer never drew (an
  /// NSTextField's or a scroll view's layer has its shadow put back by AppKit; measured: a label's own layer
  /// shadow 0 px, this holder's within 1 level of the reference capture on 6 of 40k px).
  private let parts = FlippedView()
  private let whenNeededLabel = Label(labelWithString: "Shown when needed")
  private let whenNeededGroup = Group(label: "Shown when needed", identifier: nil)
  private var chips: [String: WhenNeededChip] = [:]
  private let hiddenSection: HiddenSection
  private let search = SearchField()
  private let space: SpaceChip
  private let results = NSScrollView()
  private let resultsList = FlippedView()
  private var rows: [CommandID: ButtonListRow] = [:]
  /// The result row under the pointer, by its command (`ScrollHover`): AppKit sends no entry or exit to a row the results
  /// scrolled under or out from under a still pointer (rows stayed lit, or the one under it stayed plain), so a scroll and
  /// a row's entry or exit read it from the pointer. A wheel or trackpad scroll lights the row it brings under the pointer
  /// at once; one arriving under a resting pointer otherwise waits for a move (`HoverAfterMove`).
  private lazy var resultsHover: ScrollHover<CommandID> = ScrollHover(results, pointer: .frontmost, scrolled: { [weak self] sync in
    self?.resultsScrolled = NSApp.currentEvent?.type == .scrollWheel
    sync()
    self?.resultsScrolled = false
  }, row: { [weak self] sample in
    guard let self, let row = sample.row(in: self.rows.values) else { return nil }
    return self.rows.first { $0.value === row }?.key
  }, changed: { [weak self] old, new in
    guard let self else { return }
    if let old { self.rows[old]?.setHover(false) }
    if let new { self.rows[new]?.setHover(true, scrolled: self.resultsScrolled) }
  })
  /// While a wheel or trackpad scroll asks `resultsHover`.
  private var resultsScrolled = false
  private var observation: StateObservation?
  private var shown = Shown()
  private var registeredPanel = false

  /// What it lays out from, read in its observation.
  private struct Shown: Equatable {
    var layout = ButtonLayout.standard
    var whenNeeded: [WhenNeededButton] = []
    var results: [PanelCommand] = []
    var draggedFromPanel: ButtonLayout.Item?
    var draggedWhenNeeded: ButtonLayout.Item?
    var overHidden = false
  }

  /// Draws the rows again when a drawn icon's outline is made (`CommandIcons.changed`).
  private var iconsWatch: CommandIconsWatch?

  /// Every row laid out (and so its icon drawn) again.
  private func relayoutRows() {
    func walk(_ view: NSView) { view.needsLayout = true; view.subviews.forEach(walk) }
    walk(self)
  }

  init(app: AppState) {
    self.app = app
    reset = PromptCard.ActionButton(app: app, raised: true, spec: .init(title: "Reset to default", role: .secondaryAction, testID: "buttonEditor.reset",
                                                              shortcutEnabled: false) { [weak app] in
      // The places only: the person's icons have no UI here, so Reset doesn't take them (`resettingPlaces`); Settings ›
      // General › Look's Reset icons does.
      guard let app, !app.preferences.buttonLayout.placesAreStandard else { return }
      app.preferences.buttonLayout = app.preferences.buttonLayout.resettingPlaces
    })
    done = PromptCard.ActionButton(app: app, raised: true, spec: .init(title: "Done", role: .mainAction, testID: "buttonEditor.done", shortcutEnabled: false) {
      [weak app] in app?.buttonEditing.done()
    })
    hiddenSection = HiddenSection(app: app)
    space = SpaceChip(app: app)
    super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: 200))
    // A drawn icon's outline made after the rows drew: laid out (and so drawn) again (`CommandIcons.changed`).
    iconsWatch = CommandIconsWatch { [weak self] in self?.relayoutRows() }
    wantsLayer = true
    layer?.addSublayer(surface)
    layer?.addSublayer(border)
    for shadow in buttonShadows {
      shadow.fillColor = nil
      shadow.shadowColor = NSColor.black.cgColor
      shadow.shadowRadius = 12
      layer?.addSublayer(shadow)
    }
    surface.shadowColor = NSColor.black.cgColor
    surface.shadowOpacity = 0.16
    surface.shadowRadius = 12
    border.fillColor = nil
    border.lineWidth = 0.5
    DewType.track(heading, 13, weight: .medium)
    heading.lineBreakMode = .byWordWrapping
    heading.maximumNumberOfLines = 0
    heading.cell?.wraps = true
    DewType.track(whenNeededLabel, 11)
    whenNeededLabel.textColor = .secondaryLabelColor
    for button in [reset, done] { button.showsKeys = false }
    parts.wantsLayer = true
    addSubview(parts)
    for view in [reset, done] as [NSView] { addSubview(view) }
    for view in [heading, whenNeededGroup, hiddenSection, search, space, results] as [NSView] { parts.addSubview(view) }
    whenNeededGroup.addSubview(whenNeededLabel)
    search.placeholderString = "Add a command"
    search.bezelStyle = .roundedBezel
    search.isBezeled = true
    DewType.track(search, 13)
    search.delegate = self
    search.focusChanged = { [weak app] focused in app?.buttonEditing.searchHasKeyboard = focused }
    AccessibilityFixes.setIdentifier("buttonEditor.search", on: search)
    ViewAnchors.tag(search, "buttonEditor.search")
    space.action = { [weak app] in
      guard let app else { return }
      app.buttonEditing.addSpace(app: app)
    }
    results.drawsBackground = false
    results.hasVerticalScroller = true
    results.autohidesScrollers = true
    results.borderType = .noBorder
    results.documentView = resultsList
    _ = resultsHover
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("buttonEditor.panel")
    ViewAnchors.tag(self, "buttonEditor.panel")
    shown = read()
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in self?.refresh() })
    apply()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// Its own part of the window: a click there doesn't go on to the bar or page under it.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !leaving else { return nil }
    return super.hitTest(point)
  }

  // Pointer action: none — the panel's empty part
  override func mouseDown(with event: NSEvent) {}

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    registerPanel(window != nil && !leaving)
  }

  /// The panel slides in from `rise` above: the cards of its two `LazyVGrid`s (Shown when needed's and Hidden's) don't
  /// move with it. A lazy grid makes its cells after the panel's first layout, so they come in where they land, fading
  /// with the panel, while the rest of it (the words, the section names, the field, the results) slides past them
  /// (captured frames, 3 rounds: the Downloads and Reload cards sit at their place from the first frame that changes,
  /// and the panel's heading moves down over them). Each card is placed `rise` lower at once and moved up on the
  /// panel's own curve, so the two cancel on screen.
  func holdLazyCards(rise: CGFloat, motion: Animation) {
    layoutSubtreeIfNeeded()
    for card in chips.values.map({ $0 as NSView }) + hiddenSection.cardViews {
      let frame = card.frame
      LayerMotion.set(card, frame: frame.offsetBy(dx: 0, dy: rise), animation: nil)
      LayerMotion.set(card, frame: frame, animation: motion)
    }
  }

  /// Customizing ended: it stops being where drops land, and the search no longer has the keyboard (`.onDisappear`).
  func ended() {
    registerPanel(false)
    app.buttonEditing.searchHasKeyboard = false
  }

  private func registerPanel(_ on: Bool) {
    guard on != registeredPanel else { return }
    registeredPanel = on
    app.buttonEditing.setPanelProbe(self, present: on)
  }

  private func read() -> Shown {
    var s = Shown()
    s.layout = app.preferences.buttonLayout
    s.whenNeeded = WhenNeededButton.all(app)
    s.results = commands
    if let drag = app.buttonEditing.drag {
      if drag.source == nil { s.draggedFromPanel = drag.item }
      if drag.fromPanel { s.draggedWhenNeeded = drag.item }
    }
    s.overHidden = app.buttonEditing.isOverHiddenSection
    return s
  }

  private func refresh() {
    let old = shown
    shown = read()
    observation?.resync()
    guard shown != old else { return }
    apply()
  }

  /// The parts for what it shows now, outside layout: the cards, the chips, the results.
  private func apply() {
    reset.isEnabled = !shown.layout.placesAreStandard
    reset.partsOpacity = shown.layout.placesAreStandard ? 0.5 : 1
    // Shown when needed.
    let wanted = Set(shown.whenNeeded.map(\.id))
    for (id, chip) in chips where !wanted.contains(id) {
      chip.removeFromSuperview()
      chips[id] = nil
    }
    for button in shown.whenNeeded {
      let chip = chips[button.id] ?? {
        let made = WhenNeededChip(app: app)
        whenNeededGroup.addSubview(made)
        chips[button.id] = made
        return made
      }()
      chip.show(button, dragged: shown.draggedWhenNeeded == button.item)
    }
    whenNeededGroup.isHidden = shown.whenNeeded.isEmpty
    hiddenSection.show(shown.layout.hiddenBuiltIns.filter { ButtonLayout.Place.bars.contains($0.defaultPlace) }, over: shown.overHidden, dragged: shown.draggedFromPanel)
    // The results.
    // A command on page rows can still go on a bar (`Place.sharesButtons`): only the bars' count as placed.
    let placedCommands = Set(ButtonLayout.Place.allCases.filter { $0.sharesButtons(with: .topBar) }.flatMap { shown.layout.items($0) })
    let ids = Set(shown.results.map(\.commandID))
    for (id, row) in rows where !ids.contains(id) {
      app.buttonEditing.setPanelItemProbe(row, present: false, for: .command(id))
      if resultsHover.current == id { resultsHover.forget() }
      row.removeFromSuperview()
      rows[id] = nil
    }
    for option in shown.results {
      let row = rows[option.commandID] ?? makeRow(option)
      row.icon = option.icon
      row.title = option.title
      row.shortcut = option.shortcut
      row.trailingSymbol = placedCommands.contains(.command(option.commandID)) ? "checkmark" : "plus"
    }
    needsLayout = true
    superview?.needsLayout = true
    // Rows come, go or move under a still pointer: the hover is read again once they're laid out.
    resultsHover.syncSoon()
  }

  /// A search result (`PanelRow`): drag it into a bar, or click to add it at the top bar's end.
  private func makeRow(_ option: PanelCommand) -> ButtonListRow {
    let id = option.commandID
    let row = ButtonListRow(icon: option.icon, title: option.title, shortcut: option.shortcut)
    row.hoverOpacity = 0.07
    row.pointerCrossed = { [weak self] in self?.resultsHover.sync() }
    row.followPalette { [weak app] in app?.palette }
    row.action = { [weak app] in
      guard let app else { return }
      app.buttonEditing.add(id, app: app)
    }
    row.contextMenu = { [weak app] in
      Menus.menu([
        .button("Add to the Top Bar") { if let app { app.buttonEditing.add(id, to: .topBar, app: app) } },
        .button("Add to the Title Bar") { if let app { app.buttonEditing.add(id, to: .titleBar, app: app) } },
        .button("Add to the Sidebar") { if let app { app.buttonEditing.add(id, to: .sidebar, app: app) } },
      ])
    }
    row.setAccessibilityCustomActions([
      YourButtons.action("Add to the title bar") { [weak app] in if let app { app.buttonEditing.add(id, to: .titleBar, app: app) } },
      YourButtons.action("Add to the sidebar") { [weak app] in if let app { app.buttonEditing.add(id, to: .sidebar, app: app) } },
    ])
    row.setAccessibilityIdentifier("buttonEditor.result.\(id.rawValue)")
    ViewAnchors.tag(row, "buttonEditor.result.\(id.rawValue)")
    resultsList.addSubview(row)
    rows[id] = row
    app.buttonEditing.setPanelItemProbe(row, present: true, for: .command(id))
    return row
  }

  // MARK: The commands to add

  /// A few of Dew's commands that make good buttons, offered with the person's own while nothing is typed.
  static let suggested: [CommandID] = [.newPage, .findText, .duplicateMainPage, .newFolder]
  /// A bar's built-in's own command: its button is the built-in, not offered again as a command. The sidebar rows' own
  /// (All workspaces, New, Tidy, Clear, Dew's workspaces) stay in their rows, so their commands are offered as anyone's
  /// (Show all workspaces, New workspace, Tidy, Clean up workspace), as on main and as `dew buttons` names them.
  static let builtInCommands = Set(ButtonLayout.BuiltIn.allCases.filter { ButtonLayout.Place.bars.contains($0.defaultPlace) }.map(\.command))

  /// The command bar's rows (how-tos aside), filtered as the command bar filters them (`ModalSearchList.filter`). With
  /// nothing typed: the person's own commands and a few of Dew's, those not on a bar yet.
  private var commands: [PanelCommand] {
    guard let env = app.commandSystem?.env else { return [] }
    let text = searchText
    if text.trimmingCharacters(in: .whitespaces).isEmpty {
      let layout = app.preferences.buttonLayout
      let placed = Set(ButtonLayout.Place.allCases.filter { $0.sharesButtons(with: .topBar) }.flatMap { layout.items($0) })
      let ids = env.userCommands().map(\.id) + Self.suggested
      return ids.filter { !placed.contains(.command($0)) && !Self.builtInCommands.contains($0) }.compactMap { id in
        guard let row = env.row(id), !row.disabled || UserCommands.tweakID(of: id) != nil else { return nil }
        return PanelCommand(commandID: id, title: row.title, icon: BarButtons.icon(id, row: row), shortcut: env.rowShortcutStrings(id, row: row))
      }
    }
    let rows = env.paletteCommands().filter { !$0.id.rawValue.hasPrefix("doc.") && $0.id != .editButtons && !Self.builtInCommands.contains($0.id) }
    let lower = text.lowercased()
    var byShortcut: [PaletteCommand] = [], byTitle: [PaletteCommand] = [], bySubtitle: [PaletteCommand] = []
    for command in rows {
      if !command.shortcutStrings.isEmpty, command.shortcutStrings.map({ $0.lowercased() }).contains(lower) { byShortcut.append(command); continue }
      if command.row.title.lowercased().contains(lower) { byTitle.append(command); continue }
      if command.row.subtitle?.lowercased().contains(lower) ?? false { bySubtitle.append(command) }
    }
    byShortcut.sort { $0.shortcutStrings.count < $1.shortcutStrings.count }
    return (byShortcut + byTitle + bySubtitle).prefix(30).map {
      PanelCommand(commandID: $0.id, title: $0.row.title, icon: BarButtons.icon($0.id, row: $0.row), shortcut: $0.shortcutStrings)
    }
  }

  /// The search's text, observed (`@State search`).
  private var searchText: String {
    _ = textVersion.value
    return search.stringValue
  }

  @MainActor @Observable final class Version { var value = 0 }
  private let textVersion = Version()

  func controlTextDidChange(_ obj: Notification) {
    textVersion.value += 1
  }

  /// ⏎ adds the top result to the top bar, only for something typed (with nothing typed the list is suggestions).
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
    if !search.stringValue.trimmingCharacters(in: .whitespaces).isEmpty, let first = shown.results.first {
      app.buttonEditing.add(first.commandID, app: app)
    }
    return true
  }

  // MARK: Layout

  /// Its height at `width`.
  func height(width: CGFloat) -> CGFloat { arrange(width: width, apply: false) }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    _ = arrange(width: bounds.width, apply: true)
    let appearance = effectiveAppearance
    let shape = Self.shape(bounds)
    surface.frame = bounds
    surface.path = shape
    surface.fillColor = app.palette.background.cgColor(in: appearance)
    surface.shadowPath = shape
    // 6 pt down the screen (`Shadow.offset` reads which way this layer's y runs; the hand-set -6 drew the shadow up
    // over the top bar).
    let down: CGFloat = 6
    surface.shadowOffset = Shadow.offset(down: down, for: surface)
    // The panel's shadow (`.shadow(color: .black.opacity(0.16), radius: 12, y: 6)`, with no compositing group) falls
    // under each thing in the panel too, not only under the panel: Reset and Done, the words, the cards, the search
    // field, the Space and the results each cast it (measured under Done in the reference capture: 10.6 % darker 1 pt
    // below it, fading to 3 % 17 pt down, a 12 pt blur). The parts cast it together from `parts`' picture; Reset and
    // Done from their shapes (below): a button's words cast none on it.
    parts.frame = bounds
    if let partsLayer = parts.layer {
      partsLayer.shadowColor = NSColor.black.cgColor
      partsLayer.shadowOpacity = 0.16
      partsLayer.shadowRadius = 12
      partsLayer.shadowOffset = Shadow.offset(down: down, for: partsLayer)
    }
    // Reset and Done: their 8 pt continuous corners; Reset's at its 50 % while it's off, as its picture is.
    for (shadow, button) in zip(buttonShadows, [reset, done]) {
      shadow.frame = button.frame
      shadow.shadowPath = Shapes.continuous(CGRect(origin: .zero, size: button.frame.size), radius: 8)
      shadow.shadowOpacity = Float(0.16 * button.alphaValue)
      shadow.shadowOffset = Shadow.offset(down: down, for: shadow)
    }
    border.frame = bounds
    border.path = Self.shape(bounds.insetBy(dx: 0.25, dy: 0.25), radius: 13.75)
    border.strokeColor = NSColor.labelColor.opacity(0.1).cgColor(in: appearance)
  }

  /// Square at the top, `radius` continuous corners below (`UnevenRoundedRectangle(bottomLeadingRadius: 14, …)`).
  private static func shape(_ rect: CGRect, radius: CGFloat = 14) -> CGPath {
    let path = CGMutablePath()
    path.addPath(Shapes.continuous(CGRect(x: rect.minX, y: rect.minY - radius, width: rect.width, height: rect.height + radius), radius: radius))
    let clip = CGPath(rect: rect, transform: nil)
    return path.intersection(clip)
  }

  /// Lays the parts out (or only measures, `apply` false) in `width`; returns the height.
  private func arrange(width: CGFloat, apply: Bool) -> CGFloat {
    let inner = width - 28
    var y: CGFloat = 14
    // The heading row: the words, then Reset to default and Done (8 pt apart).
    let buttonHeight = PromptCard.ActionButton.height
    let doneWidth = ceil(done.idealWidth), resetWidth = ceil(reset.idealWidth)
    // The words wrap in what the buttons leave them (`Spacer(minLength: 8)` before the buttons).
    // `HStack(spacing: 8)` of the words, `Spacer(minLength: 8)`, Reset and Done: the Spacer keeps the 8 pt spacing on both
    // its sides, so the words get the row less the buttons, 8 between them and 24 before Reset (framed
    // by their words, the 16 the app gave them let "them," onto the first line: a capture).
    let headingWidth = max(0, inner - doneWidth - 8 - resetWidth - 24)
    let headingHeight = ceil(heading.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: headingWidth + 4, height: 1000)).height
                             ?? heading.intrinsicContentSize.height)
    let rowHeight = max(buttonHeight, headingHeight)
    if apply {
      done.frame = CGRect(x: 14 + inner - doneWidth, y: y + (rowHeight - buttonHeight) / 2, width: doneWidth, height: buttonHeight)
      reset.frame = CGRect(x: done.frame.minX - 8 - resetWidth, y: done.frame.minY, width: resetWidth, height: buttonHeight)
      // Framed by where its words go (framed at 14 they drew 2 px right of where the layout puts them).
      heading.place(text: CGRect(x: 14, y: y + (rowHeight - headingHeight) / 2, width: headingWidth, height: headingHeight))
    }
    y += rowHeight
    let columns = max(1, Int((inner + 8) / (Self.cardMinimum + 8)))
    let cardWidth = (inner - CGFloat(columns - 1) * 8) / CGFloat(columns)
    // Shown when needed.
    if !shown.whenNeeded.isEmpty {
      y += 12
      let labelHeight = ceil(whenNeededLabel.intrinsicContentSize.height)
      var gy = labelHeight + 6
      var rowTop = gy, rowMax: CGFloat = 0
      for (i, button) in shown.whenNeeded.enumerated() {
        let column = i % columns
        if column == 0, i > 0 { rowTop += rowMax + 8; rowMax = 0 }
        let chip = chips[button.id]
        let h = chip?.height ?? 0
        if apply, let chip { chip.frame = CGRect(x: CGFloat(column) * (cardWidth + 8), y: rowTop, width: cardWidth, height: h) }
        rowMax = max(rowMax, h)
      }
      gy = rowTop + rowMax
      if apply {
        whenNeededLabel.place(text: CGRect(x: 0, y: 0, width: inner, height: labelHeight))
        whenNeededGroup.frame = CGRect(x: 14, y: y, width: inner, height: gy)
      }
      y += gy
    }
    // Hidden.
    y += 12
    let hiddenHeight = hiddenSection.arrange(width: inner, columns: columns, cardWidth: cardWidth, apply: apply)
    if apply { hiddenSection.frame = CGRect(x: 14, y: y, width: inner, height: hiddenHeight) }
    y += hiddenHeight
    // The search and the Space beside it, then the results (5 rows at most, then it scrolls).
    y += 12
    // `TextField(...).textFieldStyle(.roundedBorder)` is 24 pt tall on macOS 26 (the Space's 22 pt chip centered beside it).
    let fieldHeight: CGFloat = 24
    let spaceWidth = space.idealWidth
    if apply {
      // The chip's edges on pixels (its width rounds with them: 72, not 72.3 nor 73).
      let scale = window?.backingScaleFactor ?? 2
      let spaceX = ((14 + inner - spaceWidth) * scale).rounded() / scale
      search.frame = CGRect(x: 14, y: y, width: max(0, inner - 8 - spaceWidth), height: fieldHeight)
      space.frame = CGRect(x: spaceX, y: y + (fieldHeight - 22) / 2, width: 14 + inner - spaceX, height: 22)
    }
    y += fieldHeight
    let count = shown.results.count
    results.isHidden = count == 0
    if count > 0 {
      y += 4
      let listHeight = min(CGFloat(count), 5) * ButtonListRow.height
      if apply {
        results.frame = CGRect(x: 14, y: y, width: inner, height: listHeight)
        // A scroller that takes room (legacy, "Show scroll bars: Always" or no trackpad) narrows the rows, so the + or
        // ✓ isn't under it; an overlay scroller floats over them.
        let scrolls = count > 5 && NSScroller.preferredScrollerStyle == .legacy
        let rowWidth = inner - (scrolls ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0)
        resultsList.frame = CGRect(x: 0, y: 0, width: rowWidth, height: CGFloat(count) * ButtonListRow.height)
        for (i, option) in shown.results.enumerated() {
          rows[option.commandID]?.frame = CGRect(x: 0, y: CGFloat(i) * ButtonListRow.height, width: rowWidth, height: ButtonListRow.height)
        }
      }
      y += listHeight
    }
    return y + 14
  }

  // MARK: Parts

  final class FlippedView: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
  }

  /// A group of cards with its name for VoiceOver (`.accessibilityElement(children: .contain)`).
  final class Group: NSView {
    init(label: String, identifier: String?) {
      super.init(frame: .zero)
      setAccessibilityElement(true)
      setAccessibilityRole(.group)
      setAccessibilityLabel(label)
      if let identifier {
        setAccessibilityIdentifier(identifier)
        ViewAnchors.tag(self, identifier)
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
  }

  /// The search: a rounded field that says when it has the keyboard (`focusChanged`), with macOS's own focus ring.
  final class SearchField: NSTextField {
    var focusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
      let became = super.becomeFirstResponder()
      if became {
        focusChanged?(true)
        Self.turnRunLoop()
      }
      return became
    }

    override func textDidEndEditing(_ notification: Notification) {
      super.textDidEndEditing(notification)
      focusChanged?(false)
      Self.turnRunLoop()
    }

    /// On macOS 26 a rounded field's bezel, its focus ring (the wide light halo that settles into a ring round the
    /// field) and its insertion point are drawn by AppKit's hosting of system-drawn controls (`_NSCoreHostingView`),
    /// which queues their updates on the main run loop without waking it. With nothing else to do the loop slept until
    /// the next event or timer: the halo showed 450-530 ms after the focus, its end ring first and no cursor until
    /// then, against 120-180 ms with the loop turning (captured frames, 2 rounds each). So the loop turns each frame
    /// for the ring's coming or going.
    static func turnRunLoop() {
      for frame in 0..<30 {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(frame * 16)) { CFRunLoopWakeUp(CFRunLoopGetMain()) }
      }
    }
  }

  /// A card's look (Shown when needed's and Hidden's): its glyph (`CommandRowIcon`), its name at 12 pt medium and its
  /// lines at 10 pt under it, 1 pt apart, 10 pt in from the leading edge (8 trailing), 6 pt from the top and bottom, on
  /// the primary at 5 % (8 % hovered, Hidden's) in an 8 pt continuous corner.
  class Card: NSView {
    let fill = StillLayer()
    let iconLayer = StillLayer()
    let title = Label(labelWithString: "")
    var lines: [Label] = []
    var icon: IconSpec = .symbol("command")
    /// Hovered once the pointer moves onto it (`onHover`).
    private var hover = HoverAfterMove()
    var hovering: Bool { hover.hovering }
    var hoverable = false
    private var tracking: NSTrackingArea?

    init(lines count: Int) {
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(fill)
      layer?.addSublayer(iconLayer)
      DewType.track(title, 12, weight: .medium)
      title.lineBreakMode = .byTruncatingTail
      addSubview(title)
      for i in 0..<count {
        let line = Label(labelWithString: "")
        DewType.track(line, 10)
        line.textColor = i == 0 ? .secondaryLabelColor : .tertiaryLabelColor
        line.lineBreakMode = .byTruncatingTail
        addSubview(line)
        lines.append(line)
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// A click on its name or lines is the card's (a label would take it and track it itself); its − keeps its own.
    override func hitTest(_ point: NSPoint) -> NSView? {
      guard let hit = super.hitTest(point) else { return nil }
      return hit is Label ? self : hit
    }

    var height: CGFloat {
      let lineHeights = lines.map { ceil($0.intrinsicContentSize.height) }
      return 6 + ceil(title.intrinsicContentSize.height) + lineHeights.reduce(0) { $0 + 1 + $1 } + 6
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      Shapes.fill(fill, bounds, radius: 8)
      fill.backgroundColor = NSColor.labelColor.opacity(hoverable && hovering ? 0.08 : 0.05).cgColor(in: appearance)
      let boxHeight: CGFloat = icon.isIconLike ? 17 : 20
      if let drawn = IconGlyph.draw(icon, .init(color: NSColor.labelColor.opacity(0.8), fontSize: 16, size: 20, height: boxHeight,
                                                    imageCornerRadius: 3, templateRendering: true),
                                        cache: nil, offline: true, appearance: appearance, scale: scale) {
        drawn.apply(to: iconLayer)
        iconLayer.contentsScale = scale
        // Its bitmap 1:1 on whole pixels (`PixelSnap`).
        PixelSnap.place(iconLayer, drawn.frame.offsetBy(dx: 10, dy: 6 + (17 - boxHeight) / 2), in: self)
      }
      var y: CGFloat = 6
      let x: CGFloat = 10 + 20 + 8
      let width = max(0, bounds.width - x - 8)
      let th = ceil(title.intrinsicContentSize.height)
      // Framed by where their words go (framed at x, they drew 2 px right of where the layout puts
      // them).
      title.place(text: CGRect(x: x, y: y, width: min(width, title.intrinsicContentSize.width - 4), height: th))
      y += th
      for line in lines {
        let h = ceil(line.intrinsicContentSize.height)
        y += 1
        line.place(text: CGRect(x: x, y: y, width: min(width, line.intrinsicContentSize.width - 4), height: h))
        y += h
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: HoverAfterMove.trackingOptions, owner: self)
      addTrackingArea(area)
      tracking = area
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window != nil { hover.placed() }
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
      let moved = newOrigin != frame.origin
      super.setFrameOrigin(newOrigin)
      if moved, window != nil { hover.placed() }
      // Moved, its glyph snaps to the pixels again (`PixelSnap` depends on where it is).
      if moved { needsLayout = true }
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { if hover.entered() { needsLayout = true } }
    // Pointer action: none — the hover look
    override func mouseMoved(with event: NSEvent) {
      if hover.moved() { needsLayout = true }
      super.mouseMoved(with: event)
    }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { if hover.exited() { needsLayout = true } }
  }

  /// A Shown when needed chip (`WhenNeededChip`): its glyph, name, when it shows and where it is, with a − at its top-left
  /// (removed, with Undo). Dragged into a bar or the row, it moves there (`ButtonEditing.watchPanel`); let go elsewhere,
  /// nothing changes. VoiceOver: Move to the other places, and Remove.
  final class WhenNeededChip: Card {
    private unowned let app: AppState
    private var button: WhenNeededButton?
    private var badge: RemoveBadge?
    private var tip: ToolTip?
    private var registered: ButtonLayout.Item?

    init(app: AppState) {
      self.app = app
      super.init(lines: 2)
      setAccessibilityElement(true)
      setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityChildren() -> [Any]? { badge.map { [$0] } ?? [] }

    func show(_ button: WhenNeededButton, dragged: Bool) {
      let changed = self.button != button
      self.button = button
      alphaValue = dragged ? 0.3 : 1
      guard changed else { return }
      let info = BarButtons.describe(button.item, env: app.commandSystem?.env, library: app.library)
      icon = info.icon
      title.stringValue = info.title
      lines[0].stringValue = button.note.prefix(1).uppercased() + button.note.dropFirst()
      lines[1].stringValue = button.position
      let token = button.item.token
      setAccessibilityLabel("\(info.title), shown \(button.note). \(button.position)")
      setAccessibilityIdentifier("buttonEditor.whenNeeded.\(token)")
      ViewAnchors.untag(self)
      ViewAnchors.tag(self, "buttonEditor.whenNeeded.\(token)")
      badge?.removeFromSuperview()
      let badge = RemoveBadge(identifier: "buttonEditor.whenNeeded.remove.\(token)", label: "Remove \(info.title)")
      let item = button.item, place = button.place
      badge.action = { [weak app] in if let app { ButtonEditing.remove(item, from: place, app: app) } }
      addSubview(badge)
      self.badge = badge
      var actions: [NSAccessibilityCustomAction] = []
      if item != .builtIn(.backForward) {
        for other in ButtonLayout.Place.bars where other != place {
          actions.append(YourButtons.action("Move to the \(other.title.lowercased())") { [weak app] in
            if let app { YourButtons.move(item, from: place, to: other, app: app) }
          })
        }
      }
      actions.append(YourButtons.action("Remove") { [weak app] in if let app { ButtonEditing.remove(item, from: place, app: app) } })
      setAccessibilityCustomActions(actions)
      let tipText = "\(info.title) shows \(button.note). \(button.position)."
      tip = ToolTip(on: self, app: app) { [DewToolTip(tipText)] }
      if let registered, registered != item { app.buttonEditing.setWhenNeededProbe(self, present: false, for: registered, in: place) }
      registered = item
      if window != nil { app.buttonEditing.setWhenNeededProbe(self, present: true, for: item, in: place) }
      needsLayout = true
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard let button else { return }
      app.buttonEditing.setWhenNeededProbe(self, present: window != nil, for: button.item, in: button.place)
    }

    override func layout() {
      super.layout()
      // `.offset(x: -4, y: -4)` from the top-leading corner.
      badge?.frame = CGRect(x: -4, y: -4, width: 14, height: 14)
    }
  }

  /// A hidden built-in (`HiddenCard`): drag it into a bar or the row, or click to put it back in its default place.
  /// VoiceOver: Put back, or Add to each place (not Back and forward: it only ever goes back to the title bar's start).
  final class HiddenCard: Card {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private unowned let app: AppState
    let builtIn: ButtonLayout.BuiltIn
    private var tip: ToolTip?

    init(app: AppState, builtIn: ButtonLayout.BuiltIn) {
      self.app = app
      self.builtIn = builtIn
      super.init(lines: 1)
      hoverable = true
      icon = BarButtons.describe(.builtIn(builtIn), env: app.commandSystem?.env).icon
      title.stringValue = builtIn.title
      lines[0].stringValue = "Drag into a bar to show it"
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel("Put back \(builtIn.title)")
      setAccessibilityIdentifier("buttonEditor.hidden.\(builtIn.anchorName)")
      ViewAnchors.tag(self, "buttonEditor.hidden.\(builtIn.anchorName)")
      if builtIn.movable {
        setAccessibilityCustomActions(ButtonLayout.Place.bars.map { place in
          YourButtons.action("Add to the \(place.title.lowercased())") { [weak app] in
            guard let app else { return }
            if let refusal = app.preferences.buttonLayout.place(.builtIn(builtIn), in: place, from: nil, counting: BarButtons.counting(app)) {
              ButtonEditing.say(refusal, app: app)
            }
          }
        })
      }
      tip = ToolTip(on: self, app: app) { [DewToolTip("Click to put it back where it goes by default")] }
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityChildren() -> [Any]? { [] }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      app.buttonEditing.setPanelItemProbe(self, present: window != nil, for: .builtIn(builtIn))
    }

    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      app.preferences.buttonLayout.restore(builtIn)
    }

    override func accessibilityPerformPress() -> Bool {
      app.preferences.buttonLayout.restore(builtIn)
      return true
    }
  }

  /// The built-ins taken out of every place (`HiddenSection`), as cards; with none, a dashed drop area that says what it's
  /// for. It lights up (the accent) while a bar's built-in is held over it.
  final class HiddenSection: NSView {
    private unowned let app: AppState
    private let label = Label(labelWithString: "Hidden")
    private let empty = Label(labelWithString: "Drag a button here to hide it")
    private let emptyHost = FlippedView()
    private let dash = StillShapeLayer()
    private let lit = StillShapeLayer()
    private var cards: [ButtonLayout.BuiltIn: HiddenCard] = [:]
    /// Its cards (its `LazyVGrid`'s cells), for the panel's arrival (`holdLazyCards`).
    var cardViews: [NSView] { cards.values.map { $0 as NSView } }
    private var builtIns: [ButtonLayout.BuiltIn] = []
    private var over = false
    private var registered = false

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      DewType.track(label, 11)
      label.textColor = .secondaryLabelColor
      DewType.track(empty, 11)
      empty.textColor = .secondaryLabelColor
      empty.alignment = .center
      emptyHost.wantsLayer = true
      emptyHost.layer?.addSublayer(dash)
      emptyHost.addSubview(empty)
      emptyHost.setAccessibilityElement(true)
      emptyHost.setAccessibilityRole(.staticText)
      emptyHost.setAccessibilityLabel("Drag a button here to hide it")
      emptyHost.setAccessibilityIdentifier("buttonEditor.hidden.empty")
      ViewAnchors.tag(emptyHost, "buttonEditor.hidden.empty")
      empty.setAccessibilityElement(false)
      dash.fillColor = nil
      dash.lineWidth = 1
      dash.lineDashPattern = [4, 3]
      lit.fillColor = nil
      lit.lineWidth = 1
      layer?.addSublayer(lit)
      addSubview(label)
      addSubview(emptyHost)
      setAccessibilityElement(true)
      setAccessibilityRole(.group)
      setAccessibilityLabel("Hidden")
      setAccessibilityIdentifier("buttonEditor.hidden")
      ViewAnchors.tag(self, "buttonEditor.hidden")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      let on = window != nil
      guard on != registered else { return }
      registered = on
      app.buttonEditing.setHiddenSectionProbe(self, present: on)
    }

    func show(_ hidden: [ButtonLayout.BuiltIn], over: Bool, dragged: ButtonLayout.Item?) {
      builtIns = hidden
      self.over = over
      let wanted = Set(hidden)
      for (b, card) in cards where !wanted.contains(b) {
        card.removeFromSuperview()
        cards[b] = nil
      }
      for b in hidden where cards[b] == nil {
        let card = HiddenCard(app: app, builtIn: b)
        addSubview(card)
        cards[b] = card
      }
      for (b, card) in cards { card.alphaValue = dragged == .builtIn(b) ? 0.3 : 1 }
      emptyHost.isHidden = !hidden.isEmpty
      needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    /// Lays it out (or measures) in `width`; returns its height.
    func arrange(width: CGFloat, columns: Int, cardWidth: CGFloat, apply: Bool) -> CGFloat {
      let labelHeight = ceil(label.intrinsicContentSize.height)
      // By where its words go, as Shown when needed's.
      if apply { label.place(text: CGRect(x: 0, y: 0, width: width, height: labelHeight)) }
      var y = labelHeight + 6
      if builtIns.isEmpty {
        if apply {
          emptyHost.frame = CGRect(x: 0, y: y, width: width, height: 44)
          let h = ceil(empty.intrinsicContentSize.height)
          // A `Text` centered in the row: as wide as its words up to the next whole point, its origin on
          // a pixel (Label snaps it), not the words centered by the cell in the whole row (they fell between pixels).
          let words = min(width, ceil(empty.intrinsicContentSize.width - 4))
          empty.place(text: CGRect(x: (width - words) / 2, y: (44 - h) / 2, width: words, height: h))
        }
        return y + 44
      }
      let pad: CGFloat = over ? 3 : 0
      let inner = width - 2 * pad
      let cols = max(1, Int((inner + 8) / (ButtonEditorPanel.cardMinimum + 8)))
      let w = (inner - CGFloat(cols - 1) * 8) / CGFloat(cols)
      var rowTop = y + pad, rowMax: CGFloat = 0
      for (i, b) in builtIns.enumerated() {
        let column = i % cols
        if column == 0, i > 0 { rowTop += rowMax + 8; rowMax = 0 }
        guard let card = cards[b] else { continue }
        let h = card.height
        if apply { card.frame = CGRect(x: pad + CGFloat(column) * (w + 8), y: rowTop, width: w, height: h) }
        rowMax = max(rowMax, h)
      }
      let gridBottom = rowTop + rowMax + pad
      if apply {
        lit.isHidden = !over
        lit.frame = bounds
        lit.path = Shapes.continuous(CGRect(x: 0.5, y: y + 0.5, width: width - 1, height: gridBottom - y - 1), radius: 9.5)
      }
      _ = columns
      _ = cardWidth
      y = gridBottom
      return y
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let accent = app.palette.accent.cgColor(in: appearance)
      dash.frame = emptyHost.bounds
      dash.path = Shapes.continuous(emptyHost.bounds.insetBy(dx: 0.5, dy: 0.5), radius: 7.5)
      dash.strokeColor = over ? accent : NSColor.labelColor.opacity(0.18).cgColor(in: appearance)
      lit.strokeColor = accent
      if builtIns.isEmpty { lit.isHidden = true }
    }
  }

  /// The panel's Space (`SpaceChip`): drag it between two buttons, or click to put one in the top bar's last free gap.
  /// `square.dashed` and "Space" at 12 pt, 5 pt apart, the primary at 80 %, 9 pt in, 22 pt tall, on the primary at 5 % (9 %
  /// hovered) in a 6 pt corner.
  final class SpaceChip: NSView {
    private unowned let app: AppState
    var action: (() -> Void)?
    private let fill = StillLayer()
    private let glyph = StillLayer()
    private let label = Label(labelWithString: "Space")
    /// Hovered once the pointer moves onto it (`onHover`).
    private var hover = HoverAfterMove()
    private var tracking: NSTrackingArea?
    private var tip: ToolTip?

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(fill)
      layer?.addSublayer(glyph)
      DewType.track(label, 12)
      // `.foregroundStyle(.primary.opacity(0.8))`: the primary's own alpha times 0.8, in the chip's light or dark.
      label.textColor = NSColor.labelColor.opacity(0.8)
      label.setAccessibilityElement(false)
      addSubview(label)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel("Add a space")
      setAccessibilityIdentifier("buttonEditor.space")
      ViewAnchors.tag(self, "buttonEditor.space")
      tip = ToolTip(on: self, app: app) { [DewToolTip("Drag between two buttons to group them")] }
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The glyph and the words 5 pt apart, 9 pt in: the words' own width (a `Label` is 2 pt wider either side of its
    /// text). Unrounded; the panel puts its edges on pixels.
    var idealWidth: CGFloat { 9 + glyphSize.width + 5 + textWidth + 9 }

    /// The words' width: the label's less its 2 pt either side.
    private var textWidth: CGFloat { max(0, label.intrinsicContentSize.width - 4) }

    /// The whole chip is the button (its "Space" label doesn't take the click).
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    private var glyphSize: CGSize {
      SymbolImages.image("square.dashed", pointSize: 12, color: .labelColor, appearance: effectiveAppearance, scale: 2)?.size ?? CGSize(width: 14, height: 14)
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      app.buttonEditing.setPanelItemProbe(self, present: window != nil, for: .newSpace)
      if window != nil { hover.placed() }
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      Shapes.fill(fill, bounds, radius: 6)
      fill.backgroundColor = NSColor.labelColor.opacity(hover.hovering ? 0.09 : 0.05).cgColor(in: appearance)
      let scale = window?.backingScaleFactor ?? 2
      // Each part's origin on a pixel: the glyph centered, the words 5 pt after it (their label 2 pt before).
      func pixel(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }
      var x: CGFloat = 9
      if let image = SymbolImages.image("square.dashed", pointSize: 12, color: NSColor.labelColor.opacity(0.8), appearance: appearance,
                                       scale: scale) {
        image.apply(to: glyph)
        glyph.frame = CGRect(x: pixel(x), y: pixel((bounds.height - image.size.height) / 2), width: image.size.width, height: image.size.height)
        x += image.size.width + 5
      }
      let size = label.intrinsicContentSize
      label.frame = CGRect(x: pixel(x) - 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: HoverAfterMove.trackingOptions, owner: self)
      addTrackingArea(area)
      tracking = area
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
      let moved = newOrigin != frame.origin
      super.setFrameOrigin(newOrigin)
      if moved, window != nil { hover.placed() }
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { if hover.entered() { needsLayout = true } }
    // Pointer action: none — the hover look
    override func mouseMoved(with event: NSEvent) {
      if hover.moved() { needsLayout = true }
      super.mouseMoved(with: event)
    }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { if hover.exited() { needsLayout = true } }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      action?()
    }

    override func accessibilityPerformPress() -> Bool {
      action?()
      return true
    }
  }
}

/// A command offered in the panel's search.
struct PanelCommand: Identifiable, Equatable {
  var commandID: CommandID
  var title: String
  var icon: IconSpec
  var shortcut: [String]
  var id: String { commandID.rawValue }
}
