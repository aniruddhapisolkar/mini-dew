import AppKit
import DewCore

/// A button in the sidebar's bottom row that isn't one of Dew's own there (`ButtonLayout.Place.sidebarBottom`): one of
/// the person's commands, a bar's built-in moved there, or the row's "…". Drawn as the row's "+" is
/// (`SidebarCreateButton`): a cell the corners' size (`SidebarCornerButton.cell`), the frame's highlight under it while
/// hovered, its glyph in the secondary ink, at half while at rest; pressed as a workspace tile is. The glyph is a
/// toolbar's (15 pt regular): at the "+"'s 17.5 pt medium a solid shape (a padlock) stood taller and darker than the
/// row's "+" and workspace tiles.
@MainActor
final class SidebarRowButton: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  private let chip = StillLayer()
  private let glyph = StillLayer()
  private let press = PressBounce.workspace
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?
  private var drawnFor: (IconSpec, NSAppearance.Name, CGFloat)?
  /// Where the drawn glyph goes in its box (`IconGlyph.Drawn.frame`): its ink centered, on a pixel.
  private var glyphOffset = CGPoint.zero
  private var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
  var icon: IconSpec { didSet { if icon != oldValue { drawnFor = nil; needsLayout = true } } }
  var action: (() -> Void)?

  init(app: AppState, icon: IconSpec, identifier: String, title: @escaping () -> DewToolTip) {
    self.app = app
    self.icon = icon
    super.init(frame: .zero)
    wantsLayer = true
    chip.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(chip)
    layer?.addSublayer(glyph)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityIdentifier(identifier)
    ViewAnchors.tag(self, identifier)
    Pointer.button(self)
    tip = ToolTip(on: self, app: app, side: .above) { [title] in [title()] }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let side = SidebarCornerButton.cell
    let cell = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
    Shapes.fill(chip, cell, radius: SidebarCornerButton.radius)
    chip.backgroundColor = app.palette.frameHighlight.cgColor(in: appearance)
    chip.opacity = hovering ? 1 : 0
    let size: CGFloat = 15
    if drawnFor.map({ $0.0 != icon || $0.1 != appearance.name || $0.2 != scale }) ?? true {
      drawnFor = (icon, appearance.name, scale)
      let style = IconGlyph.Style(color: .secondaryLabelColor, fontSize: size, weight: .regular, size: side - 10, height: side - 10,
                                  imageCornerRadius: 3, templateRendering: true)
      if let drawn = IconGlyph.draw(icon, style, cache: nil, offline: true, appearance: appearance, scale: scale) {
        drawn.apply(to: glyph)
        glyph.contentsScale = scale
        glyph.bounds = CGRect(origin: .zero, size: drawn.frame.size)
        glyphOffset = drawn.frame.origin
      } else {
        glyph.contents = nil
      }
    }
    // The glyph's box on whole pixels, the picture where the glyph put it in the box (its ink centered, on a pixel).
    let box = Pixel.centered(CGSize(width: side - 10, height: side - 10), on: CGPoint(x: cell.midX, y: cell.midY), scale: scale)
    glyph.position = CGPoint(x: box.minX + glyphOffset.x + glyph.bounds.width / 2, y: box.minY + glyphOffset.y + glyph.bounds.height / 2)
    glyph.opacity = hovering ? 1 : 0.5
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    drawnFor = nil
    needsLayout = true
  }

  /// No exit comes when the sidebar slides away from under a still pointer.
  func resetHover() { hovering = false }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = !app.sidebar.isDragging }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { press.down(self) }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) { press.dragged(event, in: self) }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    press.up(self)
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    action?()
  }

  override func accessibilityPerformPress() -> Bool {
    guard let action else { return false }
    action()
    return true
  }
}

/// The bottom row's buttons that aren't Dew's own there: made, kept and dropped as the layout changes, as subviews of the
/// sidebar, which places them between the corners with Dew's own workspaces, in the layout's order (`SidebarView`), and
/// shows the row's "…" (`more`) for those that don't fit, listed as a bar's are (`ButtonOverflowList`).
@MainActor
final class SidebarBottomButtons {
  private unowned let app: AppState
  private weak var host: NSView?
  private var cells: [ButtonLayout.Item: SidebarRowButton] = [:]
  private var observation: StateObservation?
  private var popover: DewPopover?
  /// What doesn't fit, listed by the "…".
  private var folded: [ButtonLayout.Item] = []
  let more: SidebarRowButton
  /// The layout changed what the row holds: the host lays it out again.
  var changed: (() -> Void)?

  /// What the row holds, read under observation.
  struct Shown: Equatable {
    /// The place's buttons in order, spaces and Dew's own included, each that shows now (a command that runs here, a
    /// built-in its rule allows; Dew's own workspaces are the host's to match to their workspaces).
    var items: [ButtonLayout.Item] = []
    var icons: [ButtonLayout.Item: IconSpec] = [:]
  }
  private(set) var shown = Shown()

  init(app: AppState, host: NSView) {
    self.app = app
    self.host = host
    more = SidebarRowButton(app: app, icon: .symbol("ellipsis"), identifier: "sidebar.bottom.more") { DewToolTip("More buttons") }
    more.setAccessibilityLabel("More buttons")
    more.isHidden = true
    host.addSubview(more)
    more.action = { [weak self] in self?.toggleMore() }
    shown = read()
    sync()
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = self.read()
      self.sync()
      self.changed?()
    })
  }

  func stop() {
    observation?.cancel()
    observation = nil
    popover?.close()
    for cell in cells.values { cell.removeFromSuperview() }
    cells = [:]
    more.removeFromSuperview()
  }

  /// Dew's own buttons in this row: drawn by the views made for them (the corners, the workspaces' buttons).
  static func isRowOwn(_ item: ButtonLayout.Item) -> Bool {
    if case .builtIn(let b) = item { return b.defaultPlace == .sidebarBottom }
    return false
  }

  private func read() -> Shown {
    var shown = Shown()
    for item in app.preferences.buttonLayout.items(.sidebarBottom) {
      switch item {
      case .builtIn(let b) where b.defaultPlace == .sidebarBottom:
        shown.items.append(item)
      case .builtIn(let b):
        guard BarButtons.applies(b, app: app) else { continue }
        shown.items.append(item)
        shown.icons[item] = BarButtons.rowGlyph(item, app: app)
      case .command(let id):
        guard BarButtons.runs(id, app: app) else { continue }
        shown.items.append(item)
        shown.icons[item] = BarButtons.rowGlyph(item, app: app)
      case .space:
        shown.items.append(item)
      case .unknown:
        continue
      }
    }
    return shown
  }

  private func sync() {
    var old = cells
    for item in shown.items where !item.isSpace && !Self.isRowOwn(item) {
      let icon = shown.icons[item] ?? .symbol("command")
      if let cell = old.removeValue(forKey: item) {
        cell.icon = icon
        continue
      }
      let cell = SidebarRowButton(app: app, icon: icon, identifier: "sidebar.bottom.\(item.token)") { [weak app] in
        guard let app else { return DewToolTip("") }
        if case .builtIn(let b) = item { return BarButtons.toolTip(b, app: app) }
        let env = app.commandSystem?.env
        let shortcut = item.command.flatMap { id in env?.row(id).flatMap { env?.rowShortcutStrings(id, row: $0) } } ?? []
        return DewToolTip(BarButtons.title(item, app: app), shortcut: shortcut)
      }
      cell.setAccessibilityLabel(BarButtons.title(item, app: app))
      cell.action = { [weak app] in if let app { BarButtons.run(item, app: app) } }
      if case .builtIn(let b) = item, let anchor = b.anchorID { ViewAnchors.anchor(cell, anchor) }
      host?.addSubview(cell, positioned: .below, relativeTo: more)
      cells[item] = cell
    }
    for (item, gone) in old {
      gone.removeFromSuperview()
      cells[item] = nil
    }
  }

  /// The view for one of the row's buttons that isn't Dew's own there.
  func cell(_ item: ButtonLayout.Item) -> SidebarRowButton? { cells[item] }

  /// Any of the person's own (or a bar's built-in) in the row.
  var hasCells: Bool { !cells.isEmpty }

  /// Every cell hidden (the row doesn't show) or resting.
  func hideAll() {
    for cell in cells.values { cell.isHidden = true }
    more.isHidden = true
    folded = []
  }

  func resetHover() {
    for cell in cells.values { cell.resetHover() }
    more.resetHover()
  }

  /// What the "…" lists now (none: it hides).
  func setFolded(_ items: [ButtonLayout.Item]) {
    folded = items
    if items.isEmpty { popover?.close() }
  }

  private func toggleMore() {
    if let popover, popover.isShown {
      popover.close()
      return
    }
    let list = ButtonOverflowList(app: app, place: .sidebarBottom, items: folded)
    popover = list.present(from: more) { [weak self] in self?.popover = nil }
  }
}
