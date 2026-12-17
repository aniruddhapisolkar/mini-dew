import AppKit
import DewCore

/// One of Dew's own workspaces in the sidebar's bottom bar with the workspace row on, between All workspaces and the "+"
/// (Junk drawer, Agent hub; not in the row), after the way back to the last workspace (`SidebarRecentWorkspaceButton`).
/// (Sidebar/SidebarView.swift's `SidebarBottomWorkspaceButton`, in AppKit.) The
/// row's tile at the row's size (`WorkspaceRowTile` drawn as `WorkspaceRowIcon`, 28 pt), centered in a cell the corner
/// buttons' size (`SidebarCornerButton.cell`) so the bar keeps one line. A click goes to it, a page dropped on it moves
/// there (its frame is `SidebarDropFrames.bottomBarWorkspaces`), it has the tiles' menu, its name and ⌘ number in a
/// tooltip above; it isn't dragged (the special workspaces keep their place). Pressed as a tile in the row is.
@MainActor
final class SidebarBottomWorkspaceButton: NSView {
  let workspace: Workspace
  private let app: AppState
  /// The tile's own box (`sidebar.bottomWorkspace.tile.<id>`): the row's 28 pt cell.
  private let tileBox = NSView()
  private let tile: WorkspaceRowTile
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?
  private var mouseDownInside = false
  /// The frame last written to the drop frames (window, top-left), so a write happens only when it moved.
  private var registered: CGRect?
  private var registerQueued = false

  init(app: AppState, workspace: Workspace) {
    self.app = app
    self.workspace = workspace
    tile = WorkspaceRowTile(app: app, controller: app.workspaceRow, workspace: workspace)
    super.init(frame: .zero)
    wantsLayer = true
    tile.inBottomBar = true
    tileBox.wantsLayer = true
    tileBox.addSubview(tile)
    addSubview(tileBox)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    Pointer.button(self)
    tip = ToolTip(on: self, app: app, side: .above) { [weak self] in
      guard let self else { return [] }
      let number = WorkspaceRowSlots.numbers(self.app)[self.workspace.id]
      return [DewToolTip(self.name, shortcut: number.map { self.app.keycaps(.goToWorkspace($0 - 1)) } ?? [])]
    }
    ViewAnchors.tag(self, "sidebar.bottomWorkspace.\(workspace.id.uuidString)")
    ViewAnchors.tag(tileBox, "sidebar.bottomWorkspace.tile.\(workspace.id.uuidString)")
    // Junk drawer's and the Agents hub's tips point at their buttons (`.hintAnchor(.quickButton, when: workspace.isQuick)`,
    // `.agentsHubButton` alike); the tile inside keeps its own tag (the tour's).
    if let id = HintAnchorID.specialButton(of: workspace) {
      HintAnchors.tag(self, id)
    }
    refreshAccessibility()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func stop() {
    tile.stop()
    tip?.dismiss()
    unregister()
  }

  /// No exit comes when the sidebar slides away from under a still pointer.
  func resetHover() { tile.bottomBarHovered = false }

  /// Its name and what its tile's mark says (`SidebarBottomWorkspaceButton.accessibilityLabel`): Agents' ✋ (an agent
  /// waits on the person) or its working state, else unread; and whether it's the current workspace.
  /// Its tooltip and label: the workspace's name.
  private var name: String { workspace.displayTitle }

  func refreshAccessibility() {
    var parts = [name]
    if workspace.agentsNeedYou { parts.append("an agent needs you") }
    if workspace.isAgents, !workspace.isGrayedOut { parts.append("working") }
    if workspace.showBadge, !workspace.agentsNeedYou { parts.append("unread") }
    setAccessibilityLabel(parts.joined(separator: ", "))
    let selected = workspace === app.currentWorkspace
    if isAccessibilitySelected() != selected { setAccessibilitySelected(selected) }
  }

  override func layout() {
    super.layout()
    let cell = WorkspaceRowSlots.cell
    // 28 pt centered in the 35 pt cell is 3.5 pt in. Across, the tile goes on the window's pixel grid (a half going
    // right): unsnapped, Quick's ⚡️ sat 0.35 px left of the reference capture. Down, it belongs where the unsnapped
    // frame is (measured: snapped, it went 0.6 px low), so only x is snapped.
    let centered = CGRect(x: (bounds.width - cell) / 2, y: (bounds.height - cell) / 2, width: cell, height: cell)
    tileBox.frame = CGRect(x: PixelSnap.snap(centered, in: self).minX, y: centered.minY, width: cell, height: cell)
    tile.frame = tileBox.bounds
    queueRegister()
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
  override func mouseEntered(with event: NSEvent) { tile.bottomBarHovered = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { tile.bottomBarHovered = false }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// Every click inside is the button's: the tile inside only draws (it takes none in the bottom bar), so the box
  /// holding it would take the click, and AppKit would ask that box, not the button, whether a first click in a window
  /// that isn't key goes through. It doesn't, and with Dew behind another app the click only brought the window forward.
  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {
    mouseDownInside = true
    tile.press.down()
  }

  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    tile.press.up()
    let inside = mouseDownInside && bounds.contains(convert(event.locationInWindow, from: nil))
    mouseDownInside = false
    if inside { activate() }
  }

  // Quick's is Q (`AppState.pickWorkspace`).
  private func activate() { app.pickWorkspace(workspace) }

  override func accessibilityPerformPress() -> Bool {
    activate()
    return true
  }

  // Pointer action: workspace-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    Menus.menu(WorkspaceMenu.items(for: workspace, app: app))
  }

  // MARK: Its drop frame (`SidebarDropFrames.bottomBarWorkspaces`; window top-left)

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { unregister() } else { queueRegister() }
  }

  override func setFrameOrigin(_ newOrigin: NSPoint) {
    let moved = newOrigin != frame.origin
    super.setFrameOrigin(newOrigin)
    // Moved without a new size, the tile snaps to the pixels again (`PixelSnap` depends on where it is).
    if moved { needsLayout = true }
    queueRegister()
  }

  /// On the next turn, outside layout: the frame it's at then, written only when it moved (the sidebar's own frame moves
  /// it too).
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
    guard let window, let content = window.contentView, !isHidden, superview != nil else { return unregister() }
    let w = convert(bounds, to: nil)
    let frame = CGRect(x: w.minX, y: content.bounds.height - w.maxY, width: w.width, height: w.height)
    guard frame != registered else { return }
    registered = frame
    app.sidebar.dropFrames.bottomBarWorkspaces[workspace.id] = frame
  }

  private func unregister() {
    guard registered != nil else { return }
    registered = nil
    app.sidebar.dropFrames.bottomBarWorkspaces[workspace.id] = nil
  }

  override var isHidden: Bool {
    didSet { if isHidden != oldValue { if isHidden { unregister() } else { queueRegister() } } }
  }
}

extension HintAnchorID {
  /// The tip anchor a special workspace's button or tile carries (Junk drawer, the Agents hub), nil for others.
  @MainActor
  static func specialButton(of workspace: Workspace) -> HintAnchorID? {
    workspace.isQuick ? .quickButton : workspace.isAgents ? .agentsHubButton : nil
  }
}
