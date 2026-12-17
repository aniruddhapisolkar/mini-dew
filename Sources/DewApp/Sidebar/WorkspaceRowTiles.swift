import AppKit
import DewCore

// The workspace row's tiles (Sidebar/WorkspaceRow/WorkspaceRowContent.swift's `WorkspaceRowStrip`, `WorkspaceRowTile`,
// `WorkspaceRowIcon` and `WorkspaceRowPressStyle`, in AppKit): placed at the plan's slots (`WorkspaceRowSlots`), hovered
// by the row (`WorkspaceRowController.hoveredTile`, not their own tracking), numbered while ⌘ is held on a still, open
// row. Only the regular workspaces: Dew's own are in the sidebar's bottom bar (`SidebarBottomWorkspaceButton`),
// the "+" in its bottom-right corner (`SidebarCreateButton`).

/// The tiles by id, kept across updates, at the plan's slots.
@MainActor
class WorkspaceRowTileContainer: NSView {
  let app: AppState
  let controller: WorkspaceRowController
  /// The row's width (its bounds', set by `WorkspaceRowView`): the plan's slots are worked out from it.
  var rowWidth: CGFloat = 0 { didSet { if rowWidth != oldValue { needsLayout = true } } }
  private(set) var tiles: [UUID: WorkspaceRowTile] = [:]
  private var observation: StateObservation?
  private var lastPlan: WorkspaceGridPlan?
  /// The plan and the row's width it was worked out for, kept by `sync` (from the observation): `layout()` places the
  /// tiles from these only.
  private var shownPlan: (plan: WorkspaceGridPlan, width: CGFloat)?

  init(app: AppState, controller: WorkspaceRowController) {
    self.app = app
    self.controller = controller
    super.init(frame: .zero)
    wantsLayer = true
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = WorkspaceRowSlots.plan(self.app, width: self.controller.rowFrame.width, fitsNarrowWidth: self.controller.fitsNarrowWidth)
      _ = WorkspaceRowSlots.numbers(self.app)
      _ = self.controller.rowFrame.width
      _ = self.controller.isInteractive
    }, changed: { [weak self] _ in self?.sync() })
    sync()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func stop() {
    observation?.cancel()
    for tile in tiles.values { tile.stop() }
  }

  /// The cells this container draws.
  func cells(_ plan: WorkspaceGridPlan, width: CGFloat) -> [(id: UUID, slot: CGRect, place: Int?)] { [] }

  /// Whether this container reports plan changes to the controller (the strip does).
  var reportsPlan: Bool { false }

  private func sync() {
    let width = controller.rowFrame.width
    let plan = WorkspaceRowSlots.plan(app, width: width, fitsNarrowWidth: controller.fitsNarrowWidth)
    shownPlan = (plan, width)
    let byID = WorkspaceRowSlots.byID(app)
    let numbers = WorkspaceRowSlots.numbers(app)
    var keep = Set<UUID>()
    for cell in cells(plan, width: width) {
      let id = cell.id
      guard let workspace = byID[id] else { continue }
      keep.insert(id)
      let tile = tiles[id] ?? {
        let tile = WorkspaceRowTile(app: app, controller: controller, workspace: workspace)
        addSubview(tile)
        tiles[id] = tile
        return tile
      }()
      tile.place = cell.place
      tile.number = numbers[id]
    }
    for (id, tile) in tiles where !keep.contains(id) {
      tile.stop()
      tile.removeFromSuperview()
      tiles[id] = nil
    }
    // `.accessibilityHidden(!controller.isInteractive)`.
    setAccessibilityElement(false)
    let interactive = controller.isInteractive
    for view in subviews { view.setAccessibilityElement(interactive) }
    needsLayout = true
    if reportsPlan, plan != lastPlan {
      lastPlan = plan
      controller.planChanged()
    }
  }

  override func layout() {
    super.layout()
    guard let shownPlan else { return }
    let plan = shownPlan.plan, width = shownPlan.width
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for cell in cells(plan, width: width) {
      // The tile is its slot (its cell centered in it takes the click, as `tile(at:)` finds it).
      tiles[cell.id]?.frame = cell.slot
    }
    CATransaction.commit()
  }
}

/// The workspaces, in the plan's slots (they scroll past three rows).
@MainActor
final class WorkspaceRowStrip: WorkspaceRowTileContainer {
  override func cells(_ plan: WorkspaceGridPlan, width: CGFloat) -> [(id: UUID, slot: CGRect, place: Int?)] {
    plan.cells.enumerated().map { index, cell in (cell.id, plan.slot(cell, width: width), index) }
  }

  override var reportsPlan: Bool { true }
}

/// A row tile's press (`WorkspaceRowPressStyle`): like a page row's key, the chip goes flat and sinks half a point, held at
/// least 90 ms so a trackpad tap shows it too, and springs back (0.22 s, 0.82).
@MainActor
final class WorkspaceRowPress {
  private(set) var pressed = false
  private var since = Date.distantPast
  private var release: DispatchWorkItem?
  var changed: (Bool) -> Void = { _ in }

  func down() {
    release?.cancel()
    since = Date()
    set(true)
  }

  func up() {
    let wait = max(0, 0.09 - Date().timeIntervalSince(since))
    let work = DispatchWorkItem { [weak self] in self?.set(false) }
    release = work
    DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
  }

  private func set(_ on: Bool) {
    guard on != pressed else { return }
    pressed = on
    changed(on)
  }

  static var motion: Animation? { AnimationPolicy.app(.spring(response: 0.22, dampingFraction: 0.82)) }
}

/// The cell all row tiles draw in: the chip (the selection's tile color, the frame's hover chip), the icon, the keyboard
/// focus ring, the number. Subclassed by the workspace tile.
@MainActor
class WorkspaceRowTileBase: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  let app: AppState
  let controller: WorkspaceRowController
  let chip = StillLayer()
  let ring = StillShapeLayer()
  let press = WorkspaceRowPress()
  var tooltip: ToolTip?
  private var mouseDownPoint: CGPoint?
  var observation: StateObservation?
  /// The chip's shown state, to animate only its changes (easeOut 0.12).
  var shownOn: Bool?
  /// Keyboard focus on this tile (← → on a pinned row), kept from the tile's observation: `layoutRing` reads it.
  var isFocused = false

  init(app: AppState, controller: WorkspaceRowController) {
    self.app = app
    self.controller = controller
    super.init(frame: .zero)
    wantsLayer = true
    chip.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(chip)
    ring.actions = ["path": NSNull(), "strokeColor": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull()]
    ring.fillColor = nil
    ring.lineWidth = 2
    ring.zPosition = 20
    layer?.addSublayer(ring)
    press.changed = { [weak self] pressed in self?.pressChanged(pressed) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func stop() {
    observation?.cancel()
    tooltip?.dismiss()
  }

  /// A rect of `layer` (filling the tile) moved, keeping its size, so its corner sits on the nearest pixel of the
  /// window (of the tile when it has none). The layer's y runs the other way from the view's when its geometry isn't
  /// flipped like it.
  func onWindowPixels(_ rect: CGRect, in layer: CALayer) -> CGRect {
    guard let window else {
      let scale: CGFloat = 2
      return CGRect(origin: CGPoint(x: (rect.minX * scale).rounded() / scale, y: (rect.minY * scale).rounded() / scale), size: rect.size)
    }
    let mirrored = layer.contentsAreFlipped() != isFlipped
    let corner = CGPoint(x: rect.minX, y: mirrored ? bounds.height - rect.maxY : rect.minY)
    let p = window.convertPointToBacking(convert(corner, to: nil))
    // A half pixel goes right and down the screen (the backing's y runs up: down is the lower pixel; measured 19
    // Nov: `.rounded()` took it up, every tile's glyph a pixel above the reference at 1x).
    let snapped = convert(window.convertPointFromBacking(CGPoint(x: (p.x + 0.5).rounded(.down), y: (p.y - 0.5).rounded(.up))), from: nil)
    return CGRect(origin: CGPoint(x: snapped.x, y: mirrored ? bounds.height - snapped.y - rect.height : snapped.y), size: rect.size)
  }

  /// The tile's glyph back onto the window's pixels, from where layout put it, without drawing it again: after the tile
  /// moves, or the row moves or scrolls under it.
  func resnap() {}

  override var frame: NSRect {
    didSet { if frame.origin != oldValue.origin { resnap() } }
  }

  override func setFrameOrigin(_ newOrigin: NSPoint) {
    let moved = newOrigin != frame.origin
    super.setFrameOrigin(newOrigin)
    if moved { resnap() }
  }

  // Another display's scale: its glyphs drawn and placed again for its pixels.
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  /// Drawn as a line of the list look (`WorkspaceRowLayout`): the chip the slot's width, the icon at its left.
  var isListLine: Bool { false }

  /// The 28 pt cell, centered in the slot (the list's: as wide as the slot).
  var cell: CGRect {
    if isListLine {
      let h = WorkspaceGridPlan.listCell
      return CGRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }
    return CGRect(x: (bounds.width - WorkspaceRowSlots.cell) / 2, y: (bounds.height - WorkspaceRowSlots.cell) / 2,
                  width: WorkspaceRowSlots.cell, height: WorkspaceRowSlots.cell)
  }

  /// The icon's 28 pt box: the cell (the list's: at its left).
  var iconBox: CGRect {
    let cell = self.cell
    let side = isListLine ? WorkspaceGridPlan.listCell : WorkspaceRowSlots.cell
    return CGRect(x: cell.minX, y: cell.minY, width: side, height: side)
  }

  /// The id `WorkspaceRowController` hovers and focuses this tile by (nil: none).
  var tileID: UUID? { nil }

  var isHovered: Bool { tileID != nil && controller.hoveredTile == tileID }

  /// ← → on a pinned row: a ring on the tile Return goes to (accent at 80 %, 2 pt, its cell's corners + 2, 2 pt out).
  func layoutRing(appearance: NSAppearance) {
    let focused = isFocused
    ring.isHidden = !focused
    guard focused else { return }
    ring.frame = bounds
    ring.path = Shapes.continuous(cell.insetBy(dx: -1, dy: -1), radius: WorkspaceRowSlots.cellRadius + 1)
    ring.strokeColor = NSColor.controlAccentColor.opacity(0.8).cgColor(in: appearance)
  }

  func pressChanged(_ pressed: Bool) {}

  /// What a click does (when the row takes clicks).
  func activate() {}

  /// VoiceOver's press: what a click does.
  override func accessibilityPerformPress() -> Bool {
    guard controller.isInteractive else { return false }
    activate()
    return true
  }
  /// Whether a drag of 10 pt picks the tile up.
  var draggable: Bool { false }
  func beginDrag() {}

  // Pointer action: workspace-drag
  override func mouseDown(with event: NSEvent) {
    mouseDownPoint = convert(event.locationInWindow, from: nil)
    press.down()
  }

  // Pointer action: workspace-drag
  override func mouseDragged(with event: NSEvent) {
    // `DragGesture(minimumDistance: 10)`: the press ends as the drag starts.
    guard let start = mouseDownPoint else { return }
    let at = convert(event.locationInWindow, from: nil)
    if hypot(at.x - start.x, at.y - start.y) >= 10 {
      mouseDownPoint = nil
      press.up()
      if controller.isInteractive, draggable { beginDrag() }
    }
  }

  // Pointer action: workspace-drag
  override func mouseUp(with event: NSEvent) {
    let wasDown = mouseDownPoint != nil
    mouseDownPoint = nil
    press.up()
    guard wasDown, bounds.contains(convert(event.locationInWindow, from: nil)), controller.isInteractive else { return }
    activate()
  }

  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(bounds, cursor: .pointingHand)
  }
}

/// A workspace in the row: the column's tile at the row's size, a click goes to it, a drag moves it (regular ones), its
/// menu, its name as a tooltip below it, and its ⌘ number once the row is open.
@MainActor
final class WorkspaceRowTile: WorkspaceRowTileBase {
  let workspace: Workspace
  /// Its place in the row's order (nil: not in the row, the sidebar's bottom bar's).
  var place: Int? { didSet { if place != oldValue { needsLayout = true } } }
  var number: Int? { didSet { if number != oldValue { needsLayout = true } } }
  /// Drawn in the sidebar's bottom bar (`SidebarBottomWorkspaceButton`: `WorkspaceRowIcon` at the row's size), not
  /// the row: its button takes the pointer, so the tile takes none, and it's hovered by the button, not the row.
  var inBottomBar = false {
    didSet {
      guard inBottomBar != oldValue else { return }
      setAccessibilityElement(!inBottomBar)
      observeLater.startSoon { [weak self] in self?.restartObservation() }
      needsLayout = true
    }
  }
  /// Its button's hover (in the bottom bar).
  var bottomBarHovered = false {
    didSet {
      guard bottomBarHovered != oldValue else { return }
      // `Sidebar.place` can clear hover during shell layout, which only reads state: restart observation after it.
      observeLater.startSoon { [weak self] in self?.restartObservation() }
      needsLayout = true
    }
  }
  private let observeLater = ObserveLater()
  /// Captured outside observation tracking when a tile transitions from lit/hovered (`on`) to off so the 0.12 s
  /// fade-out uses the exact `frameHighlight` color without subscribing idle tiles to Magic palette flips.
  private var fadeOutHighlight: NSColor?
  private let icon = StillLayer()
  /// The list look's name, after the icon.
  private let name = CATextLayer()
  /// Dew's own workspaces' glyph (`SpecialWorkspaceGlyph`), in place of the icon's picture (made on first use).
  private var springGlyph: SpringGlyph?
  /// Short hover-intent wait before springing the tile's special glyph open on hover.
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private let corner = StillLayer()
  private let dot = StillLayer()
  private let badge = NumberBadge()
  private let content = StillLayer()
  /// Open in another window: the tile pressed into the glass, over the chip and under the icon.
  private let glass = PressedInGlass()

  /// - Parameter rowAnchors: false for the bottom bar's recent-workspace button (`SidebarRecentWorkspaceButton`), whose
  ///   workspace also has a tile in the row: it takes neither that tile's anchor and accessibility id nor the tour's.
  init(app: AppState, controller: WorkspaceRowController, workspace: Workspace, rowAnchors: Bool = true) {
    self.workspace = workspace
    super.init(app: app, controller: controller)
    hoverIntent.onChange = { [weak self] _ in self?.needsLayout = true }
    content.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(content)
    content.addSublayer(chip)
    content.addSublayer(glass)
    for l in [icon, corner, dot] {
      l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull(), "opacity": NSNull(),
                   "backgroundColor": NSNull()]
      content.addSublayer(l)
    }
    icon.anchorPoint = CGPoint(x: 0.5, y: 0.5)
    name.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull(),
                    "foregroundColor": NSNull(), "string": NSNull()]
    name.truncationMode = .end
    name.isWrapped = false
    name.isHidden = true
    content.addSublayer(name)
    dot.cornerRadius = 3
    addSubview(badge)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    if rowAnchors {
      setAccessibilityIdentifier("workspaceRow.tile.\(workspace.id.uuidString)")
      ViewAnchors.tag(self, "workspaceRow.tile.\(workspace.id.uuidString)")
      // The tour's Workspaces step rings the tile of the workspace to go back to (WorkspaceRowTile's `.hintAnchor`).
      HintAnchors.tag(self, .homeWorkspaceTile, of: workspace.id)
    }
    let tip = ToolTip(on: self, app: app, side: .below) { [weak self] in
      // The list shows the name already.
      guard let self, !self.inBottomBar, !self.shown.list, self.controller.isSettledIdle else { return [] }
      return [self.tip]
    }
    tip.showWhen = { [weak self] in
      guard let self else { return false }
      return self.controller.tooltipTile == self.workspace.id
    }
    tooltip = tip
    show(Shown(self))
    startObservation()
  }

  private func startObservation() {
    observation?.cancel()
    observation = StateObservation(value: { [weak self] in self.map { Shown($0) } ?? Shown() }, onChange: { [weak self] next, _ in
      self?.show(next)
    })
  }

  private func restartObservation() {
    show(Shown(self))
    startObservation()
  }

  override var tileID: UUID? { workspace.id }
  override var isListLine: Bool { shown.list }

  // In the bottom bar, its button takes every click.
  override func hitTest(_ point: NSPoint) -> NSView? { inBottomBar ? nil : super.hitTest(point) }

  /// What the tile shows (WorkspaceRowTile's and WorkspaceRowIcon's inputs), read in its observation: `layout()` reads
  /// only this.
  private struct Shown: Equatable {
    var selected = false
    var dropTarget = false
    var dragPlaceholder = false
    var sidebarDragging = false
    var hovered = false
    var focused = false
    /// Open in another window (and not the current one): pressed into the glass, the icon at 0.92.
    var elsewhere = false
    var icon: WorkspaceIcon?
    var loaded: NSImage?
    /// `Workspace.isGrayedOut` while no agent waits on the person: Quick while it's empty, Agents while idle.
    var grayedOut = false
    /// Dew's own workspaces' glyph (`SpecialWorkspaceGlyph.glyph(for:)`, read here so a switch of `DewQuickGlyph` or
    /// `DewAgentsGlyph` draws again), and its ink (`specialWorkspaceGlyphLook`).
    var glyph: SpecialWorkspaceGlyph?
    var glyphInk = NSColor.clear
    var isPrivate = false
    var incognitoIcon = false
    var showBadge = false
    /// An agent waits on the person (`Workspace.agentsNeedYou`): the ✋ in the tile's corner.
    var agentsNeedYou = false
    /// Agents while a chat works (not grayed out): its glyph in the accent.
    var agentsWorking = false
    /// The bar's color, the ✋'s ring.
    var background = NSColor.clear
    var title = ""
    var settledIdle = false
    var showNumbers = false
    var fullyVisible: Range<Int> = 0..<0
    var tileColor = NSColor.clear
    /// A page's drop target's and a drag's place: Magic's plain glass is the selected tile's only, these keep the accent
    /// (WorkspaceRowContent.swift's `WorkspaceRowIcon`).
    var dropTileColor = NSColor.clear
    var frameHighlight = NSColor.clear
    var accent = NSColor.clear
    /// A line of the list look (`WorkspaceRowLayout`; never the bottom bar's).
    var list = false

    init() {}

    @MainActor init(_ tile: WorkspaceRowTile) {
      let app = tile.app, ws = tile.workspace, controller = tile.controller
      selected = ws === app.currentWorkspace
      dropTarget = ws.liveState.isTabDropTarget
      dragPlaceholder = app.sidebar.workspaceDrag?.draggingWorkspace === ws
      sidebarDragging = app.sidebar.isDragging
      hovered = tile.inBottomBar ? tile.bottomBarHovered : controller.hoveredTile == ws.id
      focused = !tile.inBottomBar && controller.keyboardFocus == ws.id
      elsewhere = !selected && app.isShownInAnotherWindow(ws)
      let shown: WorkspaceIcon = ws.workspaceIcon
      icon = shown
      loaded = WorkspaceIconImage.loadedImage(shown)
      // Agents waiting on the person is lit, not grayed.
      grayedOut = ws.isGrayedOut && !ws.agentsNeedYou
      glyph = SpecialWorkspaceGlyph.glyph(for: ws)
      glyphInk = glyph != nil ? SpecialWorkspaceGlyph.ink(for: ws, accent: app.palette.accent) : .clear
      isPrivate = ws.isPrivate
      incognitoIcon = Workspace.isIncognitoIcon(ws.icon)
      showBadge = ws.showBadge
      agentsNeedYou = ws.agentsNeedYou
      agentsWorking = ws.isAgents && !ws.isGrayedOut
      title = ws.displayTitle
      list = WorkspaceRowLayout.shared.isList && !tile.inBottomBar
      settledIdle = controller.isSettledIdle
      showNumbers = app.sidebar.showWorkspaceNumbers
      fullyVisible = controller.fullyVisibleSlots
      // Subscribe only to palette colors this tile actually renders with, and use cached `accentTileSelection`.
      let lit = selected || dropTarget || dragPlaceholder
      let palette = app.palette
      if lit {
        // Magic's plain glass is the selected tile's only: a page's drop target and a drag's place keep the accent.
        let neutral = palette.neutralSelection?.tile
        if selected {
          tileColor = neutral ?? palette.accentTileSelection
        } else {
          dropTileColor = (palette.plainGlassSelection ? nil : neutral) ?? palette.accentTileSelection
        }
      } else if hovered && !sidebarDragging {
        frameHighlight = palette.frameHighlight
      }
      if showBadge || agentsNeedYou || agentsWorking { accent = palette.accent }
      if agentsNeedYou { background = palette.background }
    }
  }

  private var shown = Shown()
  /// The icon as last drawn and what from: drawn again only when one of them changed.
  private var drawnIcon: (key: IconKey, drawn: WorkspaceIconImage.Drawn, overflow: CGFloat)?
  private struct IconKey: Equatable {
    var icon: WorkspaceIcon
    var loaded: NSImage?
    var grayed: Bool
    /// Agents while a chat works: the accent (`SidebarIconView(color:)`).
    var color: NSColor?
    var appearance: NSAppearance.Name
    var scale: CGFloat
    /// The icon's size (the list's is bigger).
    var size: CGFloat
  }
  private var shownLabel: String?

  private func show(_ new: Shown) {
    let wasOn = shown.selected || shown.dropTarget || shown.dragPlaceholder || (shown.hovered && !shown.sidebarDragging)
    let isOn = new.selected || new.dropTarget || new.dragPlaceholder || (new.hovered && !new.sidebarDragging)
    if wasOn, !isOn {
      // Capture `frameHighlight` outside observation tracking so the 0.12 s fade-out matches `main` bit-for-bit
      // without subscribing idle tiles to Magic palette flips.
      fadeOutHighlight = app.palette.frameHighlight
    } else if isOn {
      fadeOutHighlight = nil
    }
    shown = new
    hoverIntent.setHovering(new.hovered && !new.sidebarDragging && window != nil && !isHiddenOrHasHiddenAncestor)
    isFocused = new.focused
    // Accessibility: its name, what's new about it, and whether it's the current one.
    var parts = [new.title]
    if new.agentsNeedYou { parts.append("an agent needs you") }
    if new.showBadge, !new.agentsNeedYou { parts.append("unread") }
    if new.isPrivate { parts.append("incognito") }
    if new.elsewhere { parts.append("in another window") }
    let label = parts.joined(separator: ", ")
    if label != shownLabel {
      shownLabel = label
      setAccessibilityLabel(label)
    }
    if isAccessibilitySelected() != new.selected { setAccessibilitySelected(new.selected) }
    needsLayout = true
  }

  private var tip: DewToolTip {
    return DewToolTip(workspace.displayTitle, shortcut: number.map { app.keycaps(.goToWorkspace($0 - 1)) } ?? [])
  }

  private var isSelected: Bool { shown.selected }
  private var isDragPlaceholder: Bool { shown.dragPlaceholder }
  private var shownElsewhere: Bool { shown.elsewhere }

  override var draggable: Bool { !workspace.isSpecial }
  override func beginDrag() { app.dragController.beginWorkspaceDrag(workspace) }
  override func activate() { controller.picked(workspace) }

  override func pressChanged(_ pressed: Bool) {
    // A press sinks the chip half a point (no emboss on the selected one).
    let t = pressed ? CATransform3DMakeTranslation(0.5, 1, 0) : CATransform3DIdentity
    LayerMotion.replace(chip, "transform", to: NSValue(caTransform3D: t), animation: WorkspaceRowPress.motion)
  }

  /// The icon at 15 pt: the glyph, its corners and its frame with it (`WorkspaceRowIcon`'s `k`).
  static let iconScale: CGFloat = WorkspaceRowSlots.iconSize / 18

  /// The icon's size here: the list's is bigger.
  private var iconSize: CGFloat { shown.list ? WorkspaceRowSlots.listIconSize : WorkspaceRowSlots.iconSize }
  /// The icon's `k` at that size.
  private var iconK: CGFloat { iconSize / 18 }

  /// How far right of center the row draws an emoji: as bare text in the icon's 20 pt frame (no fixed size), a 21 pt
  /// emoji is laid out 20 pt wide and drawn from that frame's left edge, half a point right of center.
  private static func emojiOverflow(_ icon: WorkspaceIcon, loaded: NSImage?, k: CGFloat) -> CGFloat {
    let glyph: String
    switch icon {
    case .symbolOrEmoji(let s): glyph = s
    case .image(_, let fallback), .favicon(_, let fallback):
      guard loaded == nil else { return 0 }
      glyph = fallback
    }
    guard case .emoji(let emoji) = SidebarGlyph.resolve(glyph) else { return 0 }
    let width = NSAttributedString(string: emoji, attributes: [.font: DewType.font(15 * k, weight: .medium)]).size().width
    return max(0, width - 20 * k) / 2
  }

  /// Where the icon sits before it's moved onto the window's pixels (layout draws it; a move only places it again).
  private var iconFrame: CGRect?

  override func resnap() {
    guard let iconFrame else { return }
    let frame = onWindowPixels(iconFrame, in: content)
    icon.bounds = CGRect(origin: .zero, size: frame.size)
    icon.position = CGPoint(x: frame.midX, y: frame.midY)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let shown = self.shown
    let cell = self.cell, box = iconBox
    content.frame = bounds
    // The chip: the workspace tiles' selected color when lit (current, a page's drop target, the dragged tile's place),
    // the frame's hover chip while hovered (not during a drag).
    let lit = isSelected || shown.dropTarget || isDragPlaceholder
    let on = lit || shown.hovered && !shown.sidebarDragging
    Shapes.fill(chip, cell, radius: WorkspaceRowSlots.cellRadius)
    if on {
      chip.backgroundColor = (isSelected ? shown.tileColor : lit ? shown.dropTileColor : shown.frameHighlight).cgColor(in: appearance)
    } else if shownOn == true, let fadeOutHighlight {
      chip.backgroundColor = fadeOutHighlight.cgColor(in: appearance)
    }
    // `.animationWrapper(.easeOut(duration: 0.12), value: isHovered)`.
    let motion = shownOn == nil || shownOn == on ? nil : AnimationPolicy.app(.easeOut(duration: 0.12))
    shownOn = on
    LayerMotion.set(chip, "opacity", to: on ? 1 : 0, animation: motion)
    glass.isHidden = !shownElsewhere
    if shownElsewhere {
      glass.update(rect: cell, cornerRadius: WorkspaceRowSlots.cellRadius, dark: ColorMath.isDark(appearance))
    }
    // Every icon in the same box (an emoji, a symbol and a picture take the same room): 15 pt (it was 18), in a frame
    // 20 pt at that scale.
    let iconShown: WorkspaceIcon = shown.icon ?? .symbolOrEmoji("plus")
    let key = IconKey(icon: iconShown, loaded: shown.loaded, grayed: shown.grayedOut, color: shown.agentsWorking ? shown.accent : nil,
                      appearance: appearance.name, scale: scale, size: iconSize)
    let k = iconK
    if let glyph = shown.glyph {
      // Dew's own workspaces draw their glyph like the All workspaces box beside them (`SpringGlyph(size: 24 * k)` in the
      // icon's 20 * k frame): quiet at rest, its parts springing out on hover (not during a drag);
      // Agents' in the accent while a chat works (`specialWorkspaceGlyphLook`).
      layoutGlyph(glyph, cell: box, appearance: appearance, scale: scale)
    } else if let springGlyph {
      springGlyph.stop()
      springGlyph.layer.isHidden = true
    }
    // Always there and empty (Quick): grayed out (`.saturation(0)`, baked into the picture).
    if shown.glyph == nil, drawnIcon?.key != key,
       let drawn = WorkspaceIconImage.draw(iconShown, loaded: key.loaded, color: key.color, fontSize: 15 * k, weight: .medium,
                                          box: key.size, imageCornerRadius: 4 * k,
                                          maxGlyphWidth: 20 * k, appearance: appearance, scale: scale)
        .map({ key.grayed ? WorkspaceIconImage.grayed($0, light: !ColorMath.isDark(appearance)) : $0 }) {
      drawnIcon = (key, drawn, Self.emojiOverflow(iconShown, loaded: shown.loaded, k: k))
      drawn.apply(to: icon)
      icon.contentsScale = scale
    }
    if shown.glyph == nil, let drawnIcon {
      let drawn = drawnIcon.drawn, overflow = drawnIcon.overflow
      // On the window's pixel grid: a glyph drawn between pixels sat about half a point off the reference. The tile
      // itself sits at a fraction of a point (a slot is the row's width over its columns), so the icon is rounded in
      // the window's pixels, not the tile's.
      let half = drawnIcon.key.size / 2
      iconFrame = drawn.frame.offsetBy(dx: box.midX - half + overflow, dy: box.midY - half)
      resnap()
    }
    // Grayed out (Quick, empty): 45 %, a little less (70 %) while it's the one shown or under the pointer (60 / 80 % light).
    icon.opacity = shown.grayedOut
      ? Float(WorkspaceIconImage.grayedOpacity(emphasized: isSelected || shown.hovered, light: !ColorMath.isDark(appearance))) : 1
    // `.scaleEffect(0.92)` about its center: off the pixel grid again.
    let s: CGFloat = shownElsewhere ? 0.92 : 1
    icon.setAffineTransform(CGAffineTransform(scaleX: s, y: s))
    // Its corner: a dot when it has something new, else the hat and glasses (incognito with an icon of its own).
    layoutCorner(cell: box, appearance: appearance, scale: scale)
    layoutName(after: box, in: cell, appearance: appearance, scale: scale)
    content.opacity = isDragPlaceholder ? 0.4 : 1
    layoutRing(appearance: appearance)
    // Its number, not the tile's own: only once the row is open and still, only on a tile wholly in view; at 80 %, 6 pt
    // right and 5 down from its cell's corner. The list's at the icon's bottom-left instead, as far out,
    // clear of the name after the icon.
    let showsNumber = shown.settledIdle && shown.showNumbers && (place.map { shown.fullyVisible.contains($0) } ?? true)
    badge.isHidden = !(showsNumber && number != nil)
    if showsNumber, let number {
      badge.show(number, inCornerOf: box)
      let size = badge.frame.size
      var t = CATransform3DMakeTranslation(size.width / 2, size.height / 2, 0)
      t = CATransform3DScale(t, 0.8, 0.8, 1)
      t = CATransform3DTranslate(t, -size.width / 2, -size.height / 2, 0)
      badge.layer?.sublayerTransform = t
      if shown.list { badge.frame.origin.x = box.minX - 5 } else { badge.frame.origin.x += 6 }
      badge.frame.origin.y += 5
      // On the window's pixels (the tile sits at a fraction of a point; measured 19 Nov: the numbers were half a
      // pixel left and up of the reference).
      if let layer { badge.frame = onWindowPixels(badge.frame, in: layer) }
    }
  }

  /// The list look's name: 14.5 pt medium, from 4 pt after the icon's box to 8 pt before the cell's end, centered on it;
  /// secondary while the workspace is grayed out.
  private func layoutName(after box: CGRect, in cell: CGRect, appearance: NSAppearance, scale: CGFloat) {
    name.isHidden = !shown.list
    guard shown.list else { return }
    let font = DewType.font(WorkspaceRowSlots.listNameSize, weight: .medium)
    let ink = shown.grayedOut ? NSColor.secondaryLabelColor : NSColor.labelColor
    name.string = NSAttributedString(string: shown.title, attributes: [.font: font, .foregroundColor: ink.cgColor(in: appearance)])
    name.contentsScale = scale
    let lineHeight = ceil(font.ascender - font.descender + font.leading)
    let x = box.maxX + 4
    name.frame = onWindowPixels(CGRect(x: x, y: cell.midY - lineHeight / 2, width: max(0, cell.maxX - 8 - x), height: lineHeight), in: content)
  }

  /// The glyph, 24 * k square, centered on the cell: in the icon's layer (its picture cleared), so the icon's sink and gray
  /// move it too.
  private func layoutGlyph(_ glyph: SpecialWorkspaceGlyph, cell: CGRect, appearance: NSAppearance, scale: CGFloat) {
    if drawnIcon != nil || icon.contents != nil {
      icon.contents = nil
      drawnIcon = nil
    }
    let spring: SpringGlyph
    if let springGlyph {
      spring = springGlyph
    } else {
      spring = SpringGlyph()
      icon.addSublayer(spring.layer)
      springGlyph = spring
    }
    spring.layer.isHidden = false
    let side = 24 * iconK
    // On the window's pixels, as the picture is (`resnap` places it again after a move).
    iconFrame = CGRect(x: cell.midX - side / 2, y: cell.midY - side / 2, width: side, height: side)
    resnap()
    spring.show(glyph, open: hoverIntent.isActive && shown.hovered && !shown.sidebarDragging, frame: icon.bounds, color: shown.glyphInk,
                appearance: appearance, scale: scale, host: self)
  }

  private func layoutCorner(cell: CGRect, appearance: NSAppearance, scale: CGFloat) {
    dot.isHidden = true
    corner.isHidden = true
    if shown.agentsNeedYou {
      // An agent waits on the person: ✋, at full strength over the gray, the hand in the accent ringed
      // in the bar's color, over the tile's corner, not past it (`.offset(x: 1.5, y: -1.5)` from
      // the top trailing corner; the ring reaches 1.5 pt round the glyph's frame).
      guard let badge = AgentsNeedYouBadge.image(accent: shown.accent, ring: shown.background, appearance: appearance, scale: scale) else { return }
      corner.isHidden = false
      corner.contents = badge.image
      corner.contentsScale = scale
      corner.frame = CGRect(x: cell.maxX - (badge.size.width - 3) + 1.5 - 1.5, y: cell.minY - 1.5 - 1.5,
                            width: badge.size.width, height: badge.size.height)
      return
    }
    if shown.showBadge && !isSelected {
      dot.isHidden = false
      dot.backgroundColor = shown.accent.cgColor(in: appearance)
      dot.frame = CGRect(x: cell.maxX - 6 + 1, y: cell.minY - 1, width: 6, height: 6)
      return
    }
    let image: SymbolImages.Rendered?
    let offset: CGSize
    if shown.isPrivate && !shown.incognitoIcon {
      image = SymbolImages.image(DewSymbol.incognito.rawValue, imageHeight: 7, color: NSColor.labelColor.opacity(0.6), appearance: appearance,
                                 scale: scale)
      offset = CGSize(width: 2, height: -2)
    } else {
      return
    }
    guard let image else { return }
    corner.isHidden = false
    image.apply(to: corner)
    corner.frame = Pixel.origin(CGRect(x: cell.maxX - image.size.width + offset.width, y: cell.minY + offset.height, width: image.size.width,
                                       height: image.size.height), scale: scale)
  }

  /// A template image (not a symbol: the Tidy broom's vector art) drawn in `ink`, `pointSize` tall: as an icon beside
  /// text, it grows with Text size (`DewType.icon`), except `fixed` (the first-launch intro's preview, at Default).
  static func tint(_ image: NSImage, _ ink: NSColor, pointSize: CGFloat, appearance: NSAppearance, scale: CGFloat,
                   fixed: Bool = false) -> (image: CGImage, size: CGSize)? {
    let aspect = image.size.width / max(1, image.size.height)
    let points = fixed ? pointSize : DewType.icon(pointSize)
    let size = CGSize(width: points * aspect, height: points)
    let drawn = Raster.draw(size: size, scale: scale, appearance: appearance, fill: true) {
      Tint.draw(image, in: NSRect(origin: .zero, size: size), color: ink)
    }
    return drawn.map { ($0, size) }
  }

  // Pointer action: workspace-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    Menus.menu(WorkspaceMenu.items(for: workspace, app: app))
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      hoverIntent.reset()
    } else {
      hoverIntent.setHovering(shown.hovered && !shown.sidebarDragging && !isHiddenOrHasHiddenAncestor)
    }
  }

  override func viewDidHide() {
    super.viewDidHide()
    hoverIntent.reset()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    hoverIntent.setHovering(shown.hovered && !shown.sidebarDragging && window != nil)
  }
}
