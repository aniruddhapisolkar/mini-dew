import AppKit
import DewCore

/// The way back to the workspace this window showed before (`AppState.recentWorkspace`), first in the sidebar's bottom
/// bar with the workspace row on. Always there while the bar is. With a workspace to go back to, it shows that
/// workspace's own tile (`WorkspaceRowTile` drawn as `WorkspaceRowIcon`, as Dew's own beside it: `SidebarBottomWorkspaceButton`);
/// a click goes back, a page dropped on it moves there (`SidebarDropFrames.recentWorkspace`), it has the workspace's
/// menu and "Back to <workspace>" in a tooltip above. With none (a new window, or the only one you've been in), it keeps
/// its place disabled: a generic workspace glyph (`placeholderSymbol`) at 50 % with the arrow cursor (design rule K2),
/// no hover, click, menu or drop frame, and "No recent workspaces" in its tooltip.
///
/// A cell the corner buttons' size (`SidebarCornerButton.cell`) with the row's 28 pt tile centered in it, so the bar
/// keeps one line.
@MainActor
final class SidebarRecentWorkspaceButton: NSView {
  /// The glyph it shows while there's no workspace to go back to.
  static let placeholderSymbol = "rectangle.stack"

  private let app: AppState
  /// The row's 28 pt cell inside the bar's cell (`sidebar.bottomWorkspace.tile.recent`): the workspace's tile, or the
  /// placeholder glyph.
  private let tileBox = NSView()
  /// The workspace's own tile while there's one (made again when it changes).
  private var tile: WorkspaceRowTile?
  private let placeholder = StillLayer()
  private var placeholderKey: PlaceholderKey?
  private struct PlaceholderKey: Equatable { var appearance: NSAppearance.Name; var scale: CGFloat }
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?
  private var observation: StateObservation?
  private var hovering = false
  /// The workspace a press began on: the click goes there only if it's still the target at release.
  private var pressed: Workspace?
  /// The frame last written to the drop frames (window, top-left) and for which workspace.
  private var registered: RecentWorkspaceFrame?
  private var registerQueued = false

  /// The workspace a click goes back to now; nil while there's none (disabled).
  private(set) var workspace: Workspace?
  var isEnabled: Bool { workspace != nil }

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    tileBox.wantsLayer = true
    placeholder.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull(), "hidden": NSNull()]
    tileBox.layer?.addSublayer(placeholder)
    addSubview(tileBox)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityIdentifier("sidebar.bottomWorkspace.recent")
    Pointer.button(self) { [weak self] in self?.isEnabled ?? false }
    tip = ToolTip(on: self, app: app, side: .above) { [weak self] in
      guard let self else { return [] }
      // The target read here, so an open tooltip follows it; with its ⌘-number as Dew's own beside it.
      let target = self.app.recentWorkspace
      let number = target.flatMap { WorkspaceRowSlots.numbers(self.app)[$0.id] }
      return [DewToolTip(Self.name(target), shortcut: number.map { self.app.keycaps(.goToWorkspace($0 - 1)) } ?? [])]
    }
    ViewAnchors.tag(self, "sidebar.bottomWorkspace.recent")
    ViewAnchors.tag(tileBox, "sidebar.bottomWorkspace.tile.recent")
    // The tour's way back.
    HintAnchors.tag(self, .recentWorkspaceButton)
    // Which workspace, and what its label says; its tile follows its own look itself.
    observation = StateObservation(value: { [weak self] in self?.watched() ?? Watched() }, changed: { [weak self] _ in
      self?.follow()
    })
    follow()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func stop() {
    observation?.cancel()
    observation = nil
    tile?.stop()
    tip?.dismiss()
    unregister()
  }

  /// No exit comes when the sidebar slides away from under a still pointer.
  func resetHover() {
    hovering = false
    tile?.bottomBarHovered = false
  }

  /// What it reads under observation (never in `layout`).
  private struct Watched: Equatable {
    var id: UUID?
    var title = ""
    var badge = false
    var needsYou = false
  }

  private func watched() -> Watched {
    guard let ws = app.recentWorkspace else { return Watched() }
    return Watched(id: ws.id, title: ws.displayTitle, badge: ws.showBadge, needsYou: ws.agentsNeedYou)
  }

  /// Shows the recent workspace's tile, or the placeholder while there's none.
  private func follow() {
    let next = app.recentWorkspace
    guard next !== workspace || (next != nil) != (tile != nil) else { return refreshAccessibility() }
    workspace = next
    tile?.stop()
    tile?.removeFromSuperview()
    tile = nil
    if let next {
      let made = WorkspaceRowTile(app: app, controller: app.workspaceRow, workspace: next, rowAnchors: false)
      made.inBottomBar = true
      made.bottomBarHovered = hovering
      tileBox.addSubview(made)
      tile = made
    }
    placeholder.isHidden = next != nil
    refreshAccessibility()
    Pointer.refresh(self)
    needsLayout = true
    queueRegister()
  }

  /// Its tooltip and label: "Back to <workspace>", or that there's none.
  private var name: String { Self.name(workspace) }
  private static func name(_ workspace: Workspace?) -> String {
    workspace.map { "Back to \($0.displayTitle)" } ?? "No recent workspaces"
  }

  private func refreshAccessibility() {
    guard let workspace else { return setAccessibilityLabel(name) }
    var parts = [name]
    if workspace.agentsNeedYou { parts.append("an agent needs you") }
    if workspace.showBadge, !workspace.agentsNeedYou { parts.append("unread") }
    setAccessibilityLabel(parts.joined(separator: ", "))
  }

  override func isAccessibilityEnabled() -> Bool { isEnabled }

  override func layout() {
    super.layout()
    let cell = WorkspaceRowSlots.cell
    // As the buttons beside it: 28 pt centered in the 35 pt cell, x on the window's pixel grid.
    let centered = CGRect(x: (bounds.width - cell) / 2, y: (bounds.height - cell) / 2, width: cell, height: cell)
    tileBox.frame = CGRect(x: PixelSnap.snap(centered, in: self).minX, y: centered.minY, width: cell, height: cell)
    tile?.frame = tileBox.bounds
    if tile == nil { layoutPlaceholder() }
    queueRegister()
  }

  /// The generic glyph, drawn as a tile's symbol icon is (`WorkspaceIconImage`, 15 pt), at 50 % (disabled).
  private func layoutPlaceholder() {
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let key = PlaceholderKey(appearance: appearance.name, scale: scale)
    let side = WorkspaceRowSlots.iconSize, k = side / 18, box = tileBox.bounds
    if placeholderKey != key,
       let drawn = WorkspaceIconImage.draw(.symbolOrEmoji(Self.placeholderSymbol), loaded: nil, color: nil, fontSize: 15 * k,
                                          weight: .medium, box: side, imageCornerRadius: 4 * k, maxGlyphWidth: 20 * k,
                                          appearance: appearance, scale: scale) {
      placeholderKey = key
      drawn.apply(to: placeholder)
      placeholder.frame = drawn.frame.offsetBy(dx: box.midX - side / 2, dy: box.midY - side / 2)
    }
    placeholder.opacity = 0.5
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  // MARK: Hover, click, menu

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) {
    hovering = true
    tile?.bottomBarHovered = true
  }

  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) {
    hovering = false
    tile?.bottomBarHovered = false
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// Every click inside is the button's: the tile inside only draws (it takes none in the bottom bar), so the box
  /// holding it would take the click, and AppKit would ask that box, not the button, whether a first click in a window
  /// that isn't key goes through. It doesn't, and with Dew behind another app the click only brought the window forward.
  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {
    guard let tile else { return }
    pressed = workspace
    tile.press.down()
  }

  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    tile?.press.up()
    let target = pressed
    pressed = nil
    guard let target, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    // Not to another workspace that took its place during the press.
    if app.recentWorkspace === target { app.pickWorkspace(target) }
  }

  /// VoiceOver's press: goes back while there's somewhere to go.
  private func activate() {
    guard let target = app.recentWorkspace else { return }
    app.pickWorkspace(target)
  }

  override func accessibilityPerformPress() -> Bool {
    guard isEnabled else { return false }
    activate()
    return true
  }

  // Pointer action: workspace-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    guard let workspace = app.recentWorkspace else { return nil }
    return Menus.menu(WorkspaceMenu.items(for: workspace, app: app))
  }

  // MARK: Its drop frame (`SidebarDropFrames.recentWorkspace`; window top-left), only while there's a workspace

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { unregister() } else { queueRegister() }
  }

  override func setFrameOrigin(_ newOrigin: NSPoint) {
    let moved = newOrigin != frame.origin
    super.setFrameOrigin(newOrigin)
    if moved { needsLayout = true }
    queueRegister()
  }

  override var isHidden: Bool {
    didSet { if isHidden != oldValue { if isHidden { unregister() } else { queueRegister() } } }
  }

  /// On the next turn, outside layout: the frame it's at then, written only when it or the workspace changed.
  private func queueRegister() {
    guard !registerQueued else { return }
    registerQueued = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.registerQueued = false
      self.register()
    }
  }

  private func register() {
    guard let window, let content = window.contentView, !isHidden, superview != nil, let workspace else { return unregister() }
    let w = convert(bounds, to: nil)
    let next = RecentWorkspaceFrame(id: workspace.id, frame: CGRect(x: w.minX, y: content.bounds.height - w.maxY, width: w.width,
                                                                    height: w.height))
    guard next != registered else { return }
    registered = next
    app.sidebar.dropFrames.recentWorkspace = next
  }

  private func unregister() {
    guard let registered else { return }
    self.registered = nil
    // Only its own.
    if app.sidebar.dropFrames.recentWorkspace == registered { app.sidebar.dropFrames.recentWorkspace = nil }
  }
}
