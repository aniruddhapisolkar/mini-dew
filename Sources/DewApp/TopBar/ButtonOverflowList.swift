import AppKit
import DewCore

/// The hover look on "Your buttons"' rows, cards and Space comes when the pointer moves onto the view, never when the
/// view arrives or moves under a pointer at rest. AppKit sends a tracking area's `mouseEntered` as the area is
/// installed under a resting pointer (the panel's first result filled as the panel opened over a pointer left there).
/// Such an enter waits for the first move inside, as `FavoritePickerView`'s resting pointer does.
@MainActor
struct HoverAfterMove {
  /// Where the pointer was on screen when the view last arrived in its window or moved in it.
  private var restingAt: NSPoint?
  /// Entered with the pointer at rest: hovering starts with its first move inside.
  private var waiting = false
  private(set) var hovering = false

  /// The view arrived in its window, or moved in it.
  mutating func placed() { restingAt = NSEvent.mouseLocation }

  /// The pointer came onto the view (`mouseEntered`): true when `hovering` changed.
  mutating func entered() -> Bool {
    guard !atRest else {
      waiting = true
      return false
    }
    return start()
  }

  /// The pointer moved on the view (`mouseMoved`): true when `hovering` changed.
  mutating func moved() -> Bool {
    guard waiting, !atRest else { return false }
    return start()
  }

  /// A scroll brought the view under the pointer: the pointer's own act, so hovering starts at once. True when
  /// `hovering` changed.
  mutating func scrolledUnder() -> Bool { start() }

  /// The pointer left the view (`mouseExited`): true when `hovering` changed.
  mutating func exited() -> Bool {
    waiting = false
    defer { hovering = false }
    return hovering
  }

  private var atRest: Bool {
    guard let resting = restingAt else { return false }
    let pointer = NSEvent.mouseLocation
    return abs(pointer.x - resting.x) < 1 && abs(pointer.y - resting.y) < 1
  }

  private mutating func start() -> Bool {
    restingAt = nil
    waiting = false
    defer { hovering = true }
    return !hovering
  }

  /// The tracking area's options: enters and exits, and moves for an enter that waits for one.
  static let trackingOptions: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect]
}

/// A row of a "Your buttons" list (`OverflowRow`, the editor panel's `PanelRow`, `EditableOverflowRow`): its glyph
/// (`CommandRowIcon`: 16 pt in a 20 pt box, the primary at 80 %), its name on one line, and at its end the command's keys
/// (`KeycapRow`, 18 pt) and a trailing glyph (the panel's + or ✓, the editable row's ≡). 30 pt tall, 8 pt in; hovered, the
/// primary at `hoverOpacity` behind it in a 6 pt continuous corner. A click runs `action`.
@MainActor
final class ButtonListRow: NSView {
  /// Taller at a bigger Text size (`DewType.height`), as its name grows.
  static var height: CGFloat { DewType.height(30) }
  var icon: IconSpec { didSet { if icon != oldValue { iconDrawnFor = nil; needsLayout = true } } }
  var title: String { didSet { if title != oldValue { label.stringValue = title; setAccessibilityLabel(title); needsLayout = true } } }
  var shortcut: [String] { didSet { if shortcut != oldValue { needsLayout = true } } }
  /// After the keys, in the secondary (or `trailingTertiary`) ink.
  var trailingSymbol: String? { didSet { if trailingSymbol != oldValue { needsLayout = true } } }
  var trailingTertiary = false
  /// Dimmed to 45 %, no hover, no click.
  var disabled = false { didSet { if disabled != oldValue { alphaValue = disabled ? 0.45 : 1; Pointer.refresh(self) } } }
  /// Where the glyph starts (8; 26 for an editable row, its − before it).
  var leading: CGFloat = 8 { didSet { needsLayout = true } }
  var hoverOpacity: CGFloat = 0.08
  /// The keys' colors: the window's palette's once `followPalette` is called (`KeycapView` reads `Palette` from its
  /// environment), else the static ones.
  private var keyColors = PaletteColors() { didSet { if keyColors != oldValue { needsLayout = true } } }
  private var paletteObservation: StateObservation?
  /// The row's hover look on or off (an editable row has none).
  var hovers = true
  var action: (() -> Void)?
  var contextMenu: (() -> NSMenu?)?
  /// Hovered once the pointer moves onto it (`onHover`).
  private var hover = HoverAfterMove()
  var hovering: Bool { hover.hovering }
  /// The pointer came onto or left the row: the list it scrolls in reads the hover again from where the pointer is and
  /// sets it here (`setHover`). Unset, the row's own entry and exit set it.
  var pointerCrossed: (() -> Void)?

  /// Its list's hover came onto the row or left it. Coming, it waits for a move inside while the pointer rests where the
  /// row arrived (`HoverAfterMove`), unless a scroll brought it under the pointer (`scrolled`).
  func setHover(_ on: Bool, scrolled: Bool = false) {
    let changed = on ? (scrolled ? hover.scrolledUnder() : hover.entered()) : hover.exited()
    if changed { needsLayout = true }
  }

  private let fill = StillLayer()
  private let iconLayer = StillLayer()
  private let trailing = StillLayer()
  private let label = Label(labelWithString: "")
  private var caps: [CALayer] = []
  private var tracking: NSTrackingArea?
  private var iconDrawnFor: (IconSpec, NSAppearance.Name, CGFloat)?
  /// The drawn glyph's frame in its 20 pt box.
  private var iconFrame: CGRect?

  init(icon: IconSpec, title: String, shortcut: [String] = []) {
    self.icon = icon
    self.title = title
    self.shortcut = shortcut
    super.init(frame: CGRect(x: 0, y: 0, width: 200, height: Self.height))
    wantsLayer = true
    layer?.addSublayer(fill)
    layer?.addSublayer(iconLayer)
    layer?.addSublayer(trailing)
    DewType.track(label, 13)
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    label.stringValue = title
    addSubview(label)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(title)
    Pointer.button(self) { [weak self] in !(self?.disabled ?? true) && self?.action != nil }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: button-right-click
  override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }
  /// The whole row is the button: a click on its name is the row's (a label would take it and track it itself).
  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

  // As a button: with Full Keyboard Access a row that runs something takes the keyboard (the "…" list's first one has
  // it as the list opens) and wears AppKit's focus ring round its 6 pt corners; Space presses it.
  override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled && hovers && !disabled && action != nil }
  override var canBecomeKeyView: Bool { acceptsFirstResponder }
  override var focusRingMaskBounds: NSRect { bounds }
  override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill() }
  override func keyDown(with event: NSEvent) {
    guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty, event.isSpaceKey else {
      return super.keyDown(with: event)
    }
    if !disabled { action?() }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    iconDrawnFor = nil
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let h = bounds.height
    Shapes.fill(fill, bounds, radius: 6)
    fill.backgroundColor = NSColor.labelColor.opacity(hovers && hovering && !disabled ? hoverOpacity : 0).cgColor(in: appearance)
    var x = leading
    // `CommandRowIcon`: a glyph 17 pt high, an image 20, in a 20 pt box.
    let boxHeight: CGFloat = icon.isIconLike ? 17 : 20
    if iconDrawnFor.map({ $0.0 != icon || $0.1 != appearance.name || $0.2 != scale }) ?? true {
      iconDrawnFor = (icon, appearance.name, scale)
      iconFrame = nil
      if let drawn = IconGlyph.draw(icon, .init(color: NSColor.labelColor.opacity(0.8), fontSize: 16, size: 20, height: boxHeight,
                                                    imageCornerRadius: 3, templateRendering: true),
                                        cache: nil, offline: true, appearance: appearance, scale: scale) {
        drawn.apply(to: iconLayer)
        iconLayer.contentsScale = scale
        iconFrame = drawn.frame
      } else {
        iconLayer.contents = nil
      }
    }
    if let frame = iconFrame {
      iconLayer.setAffineTransform(.identity)
      // On whole pixels: a 17 pt box centered in the row sat half a pixel down and drew the pencil and
      // the Z's over two pixels, lighter.
      iconLayer.frame = Pixel.origin(frame.offsetBy(dx: x, dy: (h - boxHeight) / 2), scale: scale)
      if icon == .symbol("safari") { iconLayer.setAffineTransform(CGAffineTransform(rotationAngle: -.pi / 2)) }
    }
    x += 20 + 8
    // From the end: the trailing glyph, then the keys 8 pt before it.
    var end = bounds.width - 8
    if let symbol = trailingSymbol,
       let image = SymbolImages.image(symbol, pointSize: DewType.icon(13), color: trailingTertiary ? .tertiaryLabelColor : .secondaryLabelColor,
                                     appearance: appearance, scale: scale) {
      trailing.isHidden = false
      image.apply(to: trailing)
      // Its symbol on whole pixels (`PixelSnap`): centered in the row, a + or ✓ of a fractional height sat between two
      // pixels, softer.
      PixelSnap.place(trailing, CGRect(x: end - image.size.width, y: (h - image.size.height) / 2, width: image.size.width,
                                           height: image.size.height), in: self)
      end -= image.size.width + 8
    } else {
      trailing.isHidden = true
    }
    caps.forEach { $0.removeFromSuperlayer() }
    caps.removeAll()
    if !shortcut.isEmpty, let root = layer {
      let drawn = Keycap.row(shortcut, size: 18, style: Keycap.style(for: shortcut), colors: keyColors, appearance: appearance, scale: scale)
      let width = drawn.reduce(0) { $0 + $1.layout.width }
      Keycap.place(drawn, in: &caps, parent: root, x: end - width, midY: h / 2, scale: scale)
      end -= width + 8
    }
    let size = label.intrinsicContentSize
    // The words at x (the label's frame 2 pt left of them, its natural width holding the 2 pt either
    // side); framed at x they sat 2 px right of where the layout puts them.
    label.frame = CGRect(x: x - 2, y: (h - size.height) / 2, width: max(0, min(size.width, end - x + 4)), height: size.height)
    if window?.firstResponder === self { noteFocusRingMaskChanged() }
  }

  /// The keys in `palette()`'s colors, followed as they change (a stored copy, never the palette in layout).
  func followPalette(_ palette: @escaping @MainActor () -> Palette?) {
    keyColors = PaletteColors(palette())
    paletteObservation = PaletteColors.observe(palette) { [weak self] in self?.keyColors = $0 }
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
    // Moved, its + or ✓ snaps to the pixels again (`PixelSnap` depends on where it is).
    if moved { needsLayout = true }
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHover(true) } }
  // Pointer action: none — the hover look
  override func mouseMoved(with event: NSEvent) {
    if hover.moved() { needsLayout = true }
    super.mouseMoved(with: event)
  }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHover(false) } }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard !disabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    action?()
  }

  override func accessibilityPerformPress() -> Bool {
    guard !disabled, let action else { return false }
    action()
    return true
  }
}

/// The "…" of a place whose buttons don't all fit (`ButtonOverflowList`): the folded buttons one per row, each its icon,
/// name and shortcut, dimmed while its command can't run; a click runs it and closes the list. "Customize Buttons" at
/// the bottom, after a divider. In Dew's own popover (`DewPopover`), on Dew's own surface (the palette's background), in
/// the window's light or dark. 260 pt wide, 6 pt in, rows 2 pt apart.
///
/// While customizing, its rows are that place's buttons to edit: each wears a − (at its start), drags out into a bar (or
/// off them, removed; let go over the list, nothing changes), and offers VoiceOver's Move to and Remove; a click runs
/// nothing.
@MainActor
final class ButtonOverflowList: NSView, NSPopoverDelegate {
  private unowned let app: AppState
  let place: ButtonLayout.Place
  /// Presentation-only folded actions (e.g. Back, Forward, Reload/Stop in extreme-narrow panes), preserving saved
  /// `ButtonLayout` tokens and drag targets.
  struct ExtraRow: Equatable {
    var id: String
    var icon: IconSpec
    var title: String
    var disabled: Bool
    var action: () -> Void
    static func == (lhs: ExtraRow, rhs: ExtraRow) -> Bool {
      lhs.id == rhs.id && lhs.icon == rhs.icon && lhs.title == rhs.title && lhs.disabled == rhs.disabled
    }
  }
  var extraRows: [ExtraRow] = [] { didSet { if extraRows != oldValue { rebuild() } } }
  var items: [ButtonLayout.Item] { didSet { if items != oldValue { rebuild() } } }
  /// Another row's folded buttons, listed before this place's (`ButtonCluster.joined`): its "…" isn't drawn, as it would
  /// sit right beside this one. Each keeps its own place, to edit. With none joined the list is as it always was (design
  /// rule K1: the same list, extended).
  struct Joined: Equatable {
    var place: ButtonLayout.Place
    var items: [ButtonLayout.Item]
  }
  var joined: Joined? { didSet { if joined != oldValue { rebuild() } } }
  /// The next row's folded buttons, listed after this place's: a side page's row with the top bar's right-hand buttons
  /// after it (`TitlePill.barFolded`), whose "…" isn't drawn. Each runs as its own row runs it, not on the side page.
  var joinedAfter: Joined? { didSet { if joinedAfter != oldValue { rebuild() } } }
  /// What it lists, in order, each with its place: the joined row's, this place's, then the next row's.
  private var listed: [(item: ButtonLayout.Item, place: ButtonLayout.Place)] {
    (joined.map { j in j.items.map { ($0, j.place) } } ?? []) + items.map { ($0, place) }
      + (joinedAfter.map { j in j.items.map { ($0, j.place) } } ?? [])
  }
  /// A local page whose project button folded into this "…" (`ProjectFold.folded`): its row first, opening its card
  /// (`openProject`) from the "…" (`ButtonOverflowList.project`).
  var project: BrowserTab? { didSet { if project !== oldValue { rebuild() } } }
  var openProject: (() -> Void)?
  private var rows: [NSView] = []
  private let divider = StillLayer()
  private weak var popover: DewPopover?
  private var onClose: (() -> Void)?
  private var observation: StateObservation?
  private var editing = false
  private var colorTag: String?

  static let width: CGFloat = 260
  private static let horizontalInset: CGFloat = 10
  private static let verticalInset: CGFloat = 8
  private static let rowGap: CGFloat = 4
  private static let dividerHeight: CGFloat = 9
  /// A side page's pill's list: its commands run on that page (`TitlePill.showsPageCommands`), not the one in front. Set
  /// after the list is made (and again as another page comes into the pane): its rows read it again.
  var page: UUID? { didSet { if page != oldValue { rebuild() } } }

  init(app: AppState, place: ButtonLayout.Place, items: [ButtonLayout.Item]) {
    self.app = app
    self.place = place
    self.items = items
    super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: 40))
    wantsLayer = true
    layer?.addSublayer(divider)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("buttonOverflow")
    ViewAnchors.tag(self, "buttonOverflow")
    editing = app.buttonEditing.isEditing
    observation = StateObservation(value: { [weak self] in
      guard let self else { return [Bool]() }
      return [self.app.buttonEditing.isEditing, self.app.palette.resolvedColorScheme == .dark]
    }, changed: { [weak self] _ in
      guard let self else { return }
      self.editing = self.app.buttonEditing.isEditing
      self.rebuild()
      self.applyAppearance()
    })
    DewType.observe(self) { [weak self] in self?.resizeToFitRows() }
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var showsDivider: Bool { !editing && rows.count > 1 }

  /// Its height for the rows actually rendered.
  var fittingHeight: CGFloat {
    let gaps = CGFloat(max(0, rows.count - 1)) * Self.rowGap
    return 2 * Self.verticalInset + CGFloat(rows.count) * ButtonListRow.height + gaps
      + (showsDivider ? Self.dividerHeight : 0)
  }

  /// Shows it under `anchor` (`.dewPopover(isPresented:arrowEdge: .bottom)`), in the window's light or dark
  /// (`inWindowAppearance`); `closed` runs once it has closed.
  func present(from anchor: NSView, closed: @escaping () -> Void) -> DewPopover {
    let controller = NSViewController()
    controller.view = self
    let popover = DewPopover()
    popover.behavior = .transient
    popover.contentViewController = controller
    popover.delegate = self
    self.popover = popover
    onClose = closed
    applyAppearance()
    frame.size = CGSize(width: Self.width, height: fittingHeight)
    popover.contentSize = frame.size
    popover.show(relativeTo: anchor.bounds, of: anchor, side: .bottom)
    // The list's window takes the keyboard as it opens; with Full Keyboard Access its first button has it, ringed: the
    // first row, or while customizing the first row's −.
    if let first = rows.lazy.map({ ($0 as? EditableRow)?.keyView ?? $0 }).first(where: \.acceptsFirstResponder) {
      window?.makeFirstResponder(first)
    }
    return popover
  }

  func close() { popover?.close() }

  /// The project's row shows (not while customizing).
  private var projectRow: Bool { project != nil && !editing }

  nonisolated func popoverDidClose(_ notification: Notification) {
    MainActor.assumeIsolated {
      onClose?()
      onClose = nil
    }
  }

  /// The window's light or dark, high contrast with Increase Contrast (`PopoverWindowAppearance`).
  private func applyAppearance() {
    let dark = app.palette.resolvedColorScheme == .dark
    let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    let name: NSAppearance.Name = contrast ? (dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua) : (dark ? .darkAqua : .aqua)
    popover?.appearance = NSAppearance(named: name)
    appearance = NSAppearance(named: name)
    let tag = "buttonOverflow.\(dark ? "dark" : "light")"
    if tag != colorTag {
      colorTag = tag
      for probe in subviews where probe is AnchorHost { probe.removeFromSuperview() }
      let host = AnchorHost(frame: bounds)
      host.autoresizingMask = [.width, .height]
      addSubview(host)
      ViewAnchors.tag(host, tag)
    }
    needsLayout = true
  }

  /// The same browser actions follow folded buttons when the title pill hosts the top bar's menu.
  static func browserMenu(_ folded: [ButtonLayout.Item], app: AppState) -> [ButtonLayout.Item] {
    let commands: [CommandID] = [.showShelves, .accountPreferences, .toggleDownloadsManager, .migrateBrowser]
    return folded + commands.compactMap { id in
      guard BarButtons.runs(id, app: app), !folded.contains(where: { $0.command == id }) else { return nil }
      return .command(id)
    }
  }

  private func rebuild() {
    rows.forEach { $0.removeFromSuperview() }
    rows.removeAll()
    let env = app.commandSystem?.env
    if !editing {
      for extra in extraRows {
        let row = ButtonListRow(icon: extra.icon, title: extra.title)
        row.followPalette { [weak app] in app?.palette }
        row.disabled = extra.disabled
        row.setAccessibilityIdentifier("buttonOverflow.\(extra.id)")
        ViewAnchors.tag(row, "buttonOverflow.\(extra.id)")
        row.action = { [weak self] in
          guard let self else { return }
          let app = self.app
          self.close()
          BarButtons.giveKeyBack(app)
          extra.action()
        }
        rows.append(row)
      }
    }
    if projectRow, let project, let label = TitlePill.projectLabel(tab: project, app: app) {
      let row = ButtonListRow(icon: .symbol(label.mark.rawValue),
                                  title: LocalProjectButtonMetrics.accessibility(label, errors: app.localProjects.errors.count(for: project)))
      row.followPalette { [weak app] in app?.palette }
      row.setAccessibilityIdentifier("buttonOverflow.localProject")
      ViewAnchors.tag(row, "buttonOverflow.localProject")
      row.action = { [weak self] in
        guard let self else { return }
        let open = self.openProject
        self.close()
        // Once the list has gone: one popover from the "…" at a time.
        DispatchQueue.main.async { open?() }
      }
      rows.append(row)
    }
    var buttons = listed
    if place == .topBar && !editing {
      buttons = Self.browserMenu(items, app: app).map { ($0, place) }
        + buttons.filter { $0.place != .topBar }
    }
    for (item, place) in buttons {
      let info = BarButtons.describe(item, env: env, library: app.library)
      if editing {
        rows.append(EditableRow(app: app, item: item, place: place, title: info.title, icon: info.icon) { [weak self] in self?.close() })
      } else {
        // A side page's list: each of its own read as run on that page (`BarButtons.onSidePage`); the top bar's as the bar
        // runs them.
        let pageOf = place == self.place ? page : nil
        let onSide = pageOf != nil ? item.command.map { BarButtons.onSidePage($0, env: env) } : nil
        let panel = item == .builtIn(.splitScreen) ? BarButtons.toolTip(.splitScreen, app: app) : nil
        let row = ButtonListRow(icon: panel == nil ? info.icon : BarButtons.liveIcon(.splitScreen, app: app),
                                title: panel?.title ?? info.title, shortcut: panel?.shortcut ?? onSide?.shortcut ?? info.shortcut)
        row.followPalette { [weak app] in app?.palette }
        row.disabled = onSide?.disabled ?? BarButtons.isDisabled(item, env: env)
        row.setAccessibilityIdentifier("buttonOverflow.\(item.token)")
        ViewAnchors.tag(row, "buttonOverflow.\(item.token)")
        row.action = { [weak self] in
          guard let self else { return }
          let app = self.app
          self.close()
          BarButtons.giveKeyBack(app)
          // The page as it is now: the list may have been made before it was told.
          if place == self.place, let page = self.page, case .command(let id) = item {
            app.commandSystem?.env.run(id, target: .page(page), source: .button)
          } else {
            BarButtons.run(item, app: app)
          }
        }
        rows.append(row)
      }
    }
    if !editing {
      let row = ButtonListRow(icon: .symbol("slider.horizontal.below.rectangle"), title: "Customize Buttons")
      row.setAccessibilityIdentifier("buttonOverflow.editButtons")
      ViewAnchors.tag(row, "buttonOverflow.editButtons")
      row.action = { [weak self] in
        guard let self else { return }
        let app = self.app
        self.close()
        BarButtons.giveKeyBack(app)
        app.customizeButtons()
      }
      rows.append(row)
    }
    rows.forEach { addSubview($0) }
    resizeToFitRows()
  }

  private func resizeToFitRows() {
    let size = CGSize(width: Self.width, height: fittingHeight)
    if frame.size != size {
      frame.size = size
      if popover?.isShown == true { popover?.contentSize = size }
    }
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// In the popover now: its color goes to the popover's frame view (`DewPopoverFill`).
  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    // Dew's own surface, as its modals and the command bar have, not the popover's see-through one; under it and in the
    // tip, the frame's frost (`DewPopoverFill.Rule.frost`: without it the tip showed nothing).
    layer?.backgroundColor = app.palette.background.cgColor(in: appearance)
    DewPopoverFill.paint(.frost, DewPopoverFill.Colors(app.palette), under: self)
    let inset = Self.horizontalInset
    let width = max(0, bounds.width - 2 * inset)
    var y = Self.verticalInset
    divider.isHidden = !showsDivider
    for (i, row) in rows.enumerated() {
      if i > 0 { y += Self.rowGap }
      if showsDivider, i == rows.count - 1 {
        divider.frame = CGRect(x: inset, y: y + (Self.dividerHeight - 1) / 2, width: width, height: 1)
        divider.backgroundColor = NSColor.separatorColor.cgColor(in: appearance)
        y += Self.dividerHeight
      }
      row.frame = CGRect(x: inset, y: y, width: width, height: ButtonListRow.height)
      y += ButtonListRow.height
    }
  }

  /// A folded button while customizing (`EditableOverflowRow`): its −, its glyph and name, ≡ at its end; dragged out of
  /// the list it's the bars' drag (`ButtonEditing`), the list staying open under it until it's let go.
  private final class EditableRow: NSView {
    private let row: ButtonListRow
    private let minus: RemoveBadgeRow
    private let surface: OverflowDragSurface
    private var observation: StateObservation?

    init(app: AppState, item: ButtonLayout.Item, place: ButtonLayout.Place, title: String, icon: IconSpec, close: @escaping () -> Void) {
      row = ButtonListRow(icon: icon, title: title)
      row.leading = 26
      row.hovers = false
      row.trailingSymbol = "line.3.horizontal"
      row.trailingTertiary = true
      row.setAccessibilityElement(false)
      minus = RemoveBadgeRow(identifier: "buttonOverflow.remove.\(item.token)")
      surface = OverflowDragSurface(owner: app.window)
      super.init(frame: .zero)
      for view in [row, surface, minus] as [NSView] { addSubview(view) }
      setAccessibilityElement(true)
      setAccessibilityRole(.group)
      setAccessibilityLabel(title)
      setAccessibilityIdentifier("buttonOverflow.\(item.token)")
      ViewAnchors.tag(self, "buttonOverflow.\(item.token)")
      minus.action = { [weak app] in if let app { ButtonEditing.remove(item, from: place, app: app) } }
      surface.onDrag = { [weak app] p in app?.buttonEditing.dragChanged(item, from: place, at: p) }
      surface.onEnd = { [weak app] p, overList in
        guard let app else { return }
        if overList {
          app.buttonEditing.cancelDrag()
        } else {
          close()
          app.buttonEditing.dragEnded(at: p, app: app)
        }
      }
      surface.onCancel = { [weak app] in app?.buttonEditing.cancelDrag() }
      var actions: [NSAccessibilityCustomAction] = []
      if !item.isSpace {
        for other in ButtonLayout.Place.bars where other != place {
          actions.append(YourButtons.action("Move to the \(other.title.lowercased())") { [weak app] in
            guard let app else { return }
            YourButtons.move(item, from: place, to: other, app: app)
          })
        }
      }
      actions.append(YourButtons.action("Remove") { [weak app] in
        guard let app else { return }
        ButtonEditing.remove(item, from: place, app: app)
      })
      setAccessibilityCustomActions(actions)
      wantsLayer = true
      // At 30 % while it's the one dragged.
      observation = StateObservation(value: { [weak app] in
        app?.buttonEditing.drag.map { $0.item == item && $0.source == place } ?? false
      }, changed: { [weak self, weak app] _ in
        let dragged = app?.buttonEditing.drag.map { $0.item == item && $0.source == place } ?? false
        self?.alphaValue = dragged ? 0.3 : 1
      })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// Its control that takes the keyboard: the −.
    var keyView: NSView { minus }

    override func layout() {
      super.layout()
      row.frame = bounds
      surface.frame = bounds
      minus.frame = CGRect(x: 2, y: 0, width: 22, height: bounds.height)
    }
  }

  /// Over a folded button's row while customizing (`OverflowDragSurface`): a drag past 3 pt moves it as the bars' buttons
  /// move, its points in the owner window's content, from the top left. `onEnd`'s flag: let go over the list itself. Its
  /// first 26 pt are the −'s.
  private final class OverflowDragSurface: NSView {
    weak var owner: NSWindow?
    var onDrag: ((CGPoint) -> Void)?
    var onEnd: ((CGPoint, Bool) -> Void)?
    var onCancel: (() -> Void)?
    private var start: NSPoint?
    private var dragging = false

    init(owner: NSWindow?) {
      self.owner = owner
      super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard window == nil, dragging else { return }
      start = nil
      dragging = false
      onCancel?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
      let local = convert(point, from: superview)
      guard bounds.contains(local), local.x >= 26 else { return nil }
      return self
    }

    // Pointer action: button-overflow-drag
    override func mouseDown(with event: NSEvent) {
      start = event.locationInWindow
      dragging = false
    }

    // Pointer action: button-overflow-drag
    override func mouseDragged(with event: NSEvent) {
      guard let start, let p = ownerPoint(event) else { return }
      if !dragging, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) < 3 { return }
      dragging = true
      onDrag?(p)
    }

    // Pointer action: button-overflow-drag
    override func mouseUp(with event: NSEvent) {
      defer { start = nil; dragging = false }
      guard dragging, let p = ownerPoint(event), let window else { return }
      let overList = window.frame.contains(window.convertPoint(toScreen: event.locationInWindow))
      onEnd?(p, overList)
    }

    private func ownerPoint(_ event: NSEvent) -> CGPoint? {
      guard let window, let owner, let content = owner.contentView else { return nil }
      let p = owner.convertPoint(fromScreen: window.convertPoint(toScreen: event.locationInWindow))
      return CGPoint(x: p.x, y: content.bounds.height - p.y)
    }
  }
}

/// An editable "…" row's − (`EditableOverflowRow`'s): `minus.circle.fill` at 13 pt semibold in the secondary ink, in a
/// 22 × 30 pt frame that takes the click. "Remove" to VoiceOver.
@MainActor
final class RemoveBadgeRow: NSView {
  var action: (() -> Void)?
  private let glyph = StillLayer()

  init(identifier: String) {
    super.init(frame: CGRect(x: 0, y: 0, width: 22, height: 30))
    wantsLayer = true
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("Remove")
    setAccessibilityIdentifier(identifier)
    ViewAnchors.tag(self, identifier)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  // As a button: with Full Keyboard Access it takes the keyboard (the list's first one has it as the list opens,
  // `ButtonOverflowList.present`) and wears AppKit's focus ring round its 22 × 30 frame; Space presses it.
  override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled }
  override var canBecomeKeyView: Bool { acceptsFirstResponder }
  override var focusRingMaskBounds: NSRect { bounds }
  override func drawFocusRingMask() { NSBezierPath(rect: bounds).fill() }
  override func keyDown(with event: NSEvent) {
    guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty, event.isSpaceKey else {
      return super.keyDown(with: event)
    }
    action?()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    guard let image = SymbolImages.image("minus.circle.fill", pointSize: 13, weight: .semibold, color: .secondaryLabelColor,
                                        appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) else { return }
    image.apply(to: glyph)
    glyph.bounds = CGRect(origin: .zero, size: image.size)
    glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
    // Its ring follows its frame (it can take the keyboard before the list is first laid out).
    if window?.firstResponder === self { noteFocusRingMaskChanged() }
  }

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
