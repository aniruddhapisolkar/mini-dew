import AppKit
import DewCore

/// The All workspaces tile (Sidebar/SidebarView.swift's `AllWorkspacesButton`, in AppKit): the workspace column's last
/// tile, or (`compact`, a quarter bigger than the workspace row's 28 pt cells: `SidebarCornerButton`) the sidebar's
/// bottom-left corner with the workspace row on. A click opens the Workspaces sheet (`showAllWorkspaces`). Quiet at rest as "+" is (the box at 50 %); on the
/// frame's hover chip under the pointer (not during a drag) and while the sheet is up in this window (the key one), the
/// box at full ink with its lid up (`ClutterBoxGlyph`, 25 pt compact, else 22). The press bounce of a workspace tile,
/// the pointing hand, "All workspaces" with its keys in a tooltip on its right.
@MainActor
final class AllWorkspacesButton: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  /// Enabled to an assistive app (`NSView`'s own answer reads as dimmed); it's never disabled.
  override func isAccessibilityEnabled() -> Bool { true }
  private let app: AppState
  let compact: Bool
  private let chip = StillLayer()
  private let glyph = ClutterBoxGlyph()
  /// Short hover-intent wait before popping the box lid open and hopping its items on hover.
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var hovering = false {
    didSet {
      guard hovering != oldValue else { return }
      hoverIntent.setHovering(hovering && !shown.dragging && window != nil && !isHiddenOrHasHiddenAncestor)
      needsLayout = true
    }
  }
  private var tracking: NSTrackingArea?
  private let press = PressBounce.workspace
  private var tip: ToolTip?
  private var observation: StateObservation?

  /// What it shows, read under observation (never in `layout`).
  private struct Shown: Equatable {
    /// The Workspaces sheet is up in this window.
    var isOpen = false
    var dragging = false
    var frameHighlight: NSColor = .clear
  }
  private var shown = Shown()

  /// Its square: the corner's 35 pt (`compact`, `SidebarCornerButton.cell`), else a workspace tile's 38 pt.
  var side: CGFloat { compact ? SidebarCornerButton.cell : Metrics.workspaceTileSize }

  init(app: AppState, compact: Bool) {
    self.app = app
    self.compact = compact
    super.init(frame: .zero)
    wantsLayer = true
    hoverIntent.onChange = { [weak self] _ in self?.needsLayout = true }
    chip.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "opacity": NSNull()]
    layer?.addSublayer(chip)
    layer?.addSublayer(glyph.layer)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel("All workspaces")
    Pointer.button(self)
    tip = ToolTip(on: self, app: app, side: .trailing) { [weak self] in
      guard let self else { return [] }
      return [DewToolTip("All workspaces", shortcut: self.app.keycaps(.showAllWorkspaces))]
    }
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = self.read()
      self.needsLayout = true
    })
    shown = read()
    ViewAnchors.tag(self, "sidebar.allWorkspaces")
    // Tips' "The bird's-eye view" points at it.
    HintAnchors.tag(self, .allWorkspacesButton)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func read() -> Shown {
    // Lit in the window the sheet is up in (the key one), not in every window's sidebar.
    Shown(isOpen: app.isKeyWindow && app.commandSystem?.env.modals.modal == .workspaceOverview,
          dragging: app.sidebar.isDragging,
          frameHighlight: app.palette.frameHighlight)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let lit = (hovering && !shown.dragging) || shown.isOpen
    Shapes.fill(chip, bounds, radius: compact ? SidebarCornerButton.radius : 10)
    chip.backgroundColor = shown.frameHighlight.cgColor(in: appearance)
    chip.opacity = lit ? 1 : 0
    // A box stuffed with pages, its lid up on the pile: lit, the lid lifts and the pages hop.
    let size: CGFloat = compact ? 20 * SidebarCornerButton.scale : 22
    glyph.place(CGRect(x: (bounds.width - size) / 2, y: (bounds.height - size) / 2, width: size, height: size),
                color: .secondaryLabelColor, appearance: appearance)
    glyph.layer.opacity = lit ? 1 : 0.5
    hoverIntent.setHovering(hovering && !shown.dragging && window != nil && !isHiddenOrHasHiddenAncestor)
    glyph.set(open: (hoverIntent.isActive && hovering && !shown.dragging) || shown.isOpen)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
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
  override func mouseEntered(with event: NSEvent) { hovering = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false }

  /// Not hovered any more (its sidebar hid under the pointer: a hidden view's area gets no exit).
  func resetHover() { hovering = false }

  override func viewDidHide() {
    super.viewDidHide()
    hovering = false
    hoverIntent.reset()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      hovering = false
      hoverIntent.reset()
    }
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { press.down(self) }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) { press.dragged(event, in: self) }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    press.up(self)
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    app.commandSystem?.env.run(.showAllWorkspaces)
  }

  override func accessibilityPerformPress() -> Bool {
    app.commandSystem?.env.run(.showAllWorkspaces)
    return true
  }
}
