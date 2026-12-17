import AppKit
import DewCore

/// Places the sidebar's workspace row in the strip's full-window view, clear of the strip panel's clipping.
@MainActor
final class StripWorkspaceDrop: NSObject {
  let row = WorkspaceRowView()
  private unowned let app: AppState
  private weak var chip: StripWorkspaceChip?
  private weak var strip: SidebarStrip?
  private let settings: WorkspaceSettingsPresenter
  private let footer: StripWorkspaceRowFooter
  private var observation: StateObservation?
  private var createMenu: SidebarCreateMenu?
  private weak var previousResponder: NSResponder?
  private var holdingStrip = false
  private var opensUp: Bool

  init(chip: StripWorkspaceChip, strip: SidebarStrip, app: AppState) {
    self.chip = chip
    self.strip = strip
    self.app = app
    settings = WorkspaceSettingsPresenter(app: app)
    footer = StripWorkspaceRowFooter(app: app)
    opensUp = app.layout.sidebarPlacement == .bottom
    super.init()
    footer.create.stripDrop = self
    strip.addSubview(row)
    row.opensUp = opensUp
    row.installFooter(footer, height: StripWorkspaceRowFooter.height)
    app.workspaceRow.attachStripDrop(self)
    row.install(app: app, controller: app.workspaceRow)
    row.postsFrameChangedNotifications = true
    NotificationCenter.default.addObserver(self, selector: #selector(placeCreateMenu), name: NSView.frameDidChangeNotification, object: row)

    // The chip can stay in place in its own row while the strip's panel moves around it.
    var ancestor: NSView? = chip
    while let view = ancestor {
      view.postsFrameChangedNotifications = true
      NotificationCenter.default.addObserver(self, selector: #selector(reposition), name: NSView.frameDidChangeNotification, object: view)
      if view === strip { break }
      ancestor = view.superview
    }
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.app.layout.sidebarPlacement
      _ = self.app.layout.sidebarVisible
      _ = self.app.workspaceRow.isInteractive
      _ = self.app.currentWorkspace?.liveState.editingAttribute
    }, changed: { [weak self] _ in
      self?.reposition()
      self?.updateSettings()
      self?.updateFooter()
    })
    updateSettings()
  }

  var isAvailable: Bool {
    guard let chip else { return false }
    return chip.workspace != nil && !chip.isHiddenOrHasHiddenAncestor
  }

  var chipFrame: CGRect { frame { $0.workspaceButtonBounds } }
  /// The entire capsule grows and shrinks with Tidy and Clear. Its name button remains a separate hit target.
  private var groupFrame: CGRect { frame { $0.bounds } }
  var iconFrame: CGRect { frame { $0.workspaceIconBounds } }

  private func frame(_ rect: (StripWorkspaceChip) -> CGRect) -> CGRect {
    guard let chip, let strip else { return .zero }
    return chip.convert(rect(chip), to: strip)
  }

  var dropFrame: CGRect {
    guard isAvailable, let strip else { return .zero }
    let inset: CGFloat = 8
    let margins = strip.bounds.insetBy(dx: inset, dy: inset)
    let anchor = groupFrame
    let width = min(max(anchor.width, StripWorkspaceRowFooter.minimumWidth), margins.width)
    guard width >= StripWorkspaceRowFooter.minimumWidth else { return .zero }
    let plan = WorkspaceRowSlots.plan(app, width: width, fitsNarrowWidth: true)
    let edge = opensUp ? anchor.minY - WorkspaceRowController.gap : anchor.maxY + WorkspaceRowController.gap
    let room = opensUp ? edge - margins.minY : margins.maxY - edge
    let footerHeight = StripWorkspaceRowFooter.height
    let height = min(plan.height + footerHeight, room)
    guard height >= plan.cellHeight + footerHeight else { return .zero }
    let x = min(max(anchor.minX, margins.minX), margins.maxX - width)
    return CGRect(x: x, y: opensUp ? edge - height : edge, width: width, height: height)
  }

  @objc func reposition() {
    let up = app.layout.sidebarPlacement == .bottom
    if up != opensUp {
      app.workspaceRow.resetAll()
      opensUp = up
      row.opensUp = up
    }
    app.workspaceRow.stripLaidOut()
    placeCreateMenu()
  }

  func toggle() {
    guard isAvailable, app.layout.sidebarVisible, !dropFrame.isEmpty else { return }
    DewToolTipCenter.shared.dismissAll()
    app.workspaceRow.iconClicked()
  }

  func setHolding(_ holding: Bool) {
    guard holding != holdingStrip else { return }
    holdingStrip = holding
    app.layout.showingStripWorkspaceRow = holding
    if !holding { closeCreateMenu() }
  }

  var createMenuIsOpen: Bool { createMenu != nil }

  func createMenuContains(_ point: CGPoint) -> Bool { createMenu?.frame.contains(point) == true }

  func createButtonContains(_ point: CGPoint) -> Bool {
    guard let strip else { return false }
    return footer.create.convert(footer.create.bounds, to: strip).contains(point)
  }

  func showCreateMenu(_ menu: SidebarCreateMenu) {
    guard let strip, let window = strip.window else { return }
    createMenu = menu
    previousResponder = window.firstResponder
    menu.useInWindowSurface()
    strip.addSubview(menu, positioned: .above, relativeTo: row)
    placeCreateMenu()
    window.makeFirstResponder(menu)
  }

  func removeCreateMenu() {
    guard let menu = createMenu else { return }
    if let window = menu.window, window.firstResponder === menu {
      window.makeFirstResponder(previousResponder)
    }
    previousResponder = nil
    menu.removeFromSuperview()
    createMenu = nil
  }

  func closeCreateMenu() { footer.create.close() }

  @objc private func placeCreateMenu() {
    // Keep the footer's "+" drop target registered at its current window frame whenever the row moves (2026-12-06).
    if !footer.create.isHidden { footer.create.needsLayout = true }
    guard let menu = createMenu, let strip else { return }
    let margins = strip.bounds.insetBy(dx: 8, dy: 8)
    let drop = row.frame
    let size = menu.fittingSize
    let gap = WorkspaceRowController.gap
    let width = min(size.width, margins.width)
    let right = drop.maxX + gap
    let left = drop.minX - gap - width
    // Beside its "+", bottom edges aligned: the menu's last row by the button, the menu running up beside the list
    // (2026-12-06). At the top strip, never up over the strip: a list shorter than the menu has it run on down instead.
    var y = drop.maxY - size.height
    if !opensUp { y = max(y, drop.minY) }
    let x: CGFloat
    if right + width <= margins.maxX {
      x = right
    } else if left >= margins.minX {
      x = left
    } else {
      // A long name can leave no room on either side. Move toward the page so the menu leaves the cross reachable.
      x = margins.maxX - width
      y = opensUp ? drop.minY - gap - size.height : drop.maxY + gap
    }
    menu.frame = CGRect(x: x, y: min(max(y, margins.minY), margins.maxY - size.height), width: width, height: size.height)
  }

  func updateSettings() {
    guard let chip else { return }
    settings.update(anchor: chip, workspace: app.currentWorkspace, sidebarShown: isAvailable && app.layout.sidebarVisible)
  }

  private func updateFooter() {
    let interactive = app.workspaceRow.isInteractive
    footer.all.isHidden = !interactive
    footer.create.isHidden = !interactive
  }

  func detach() {
    closeCreateMenu()
    observation?.cancel()
    NotificationCenter.default.removeObserver(self)
    settings.anchorWillLeave()
    app.workspaceRow.detachStripDrop(self)
    row.uninstall()
    row.removeFromSuperview()
  }
}

/// The sidebar's All Workspaces and Create buttons, outside the tile viewport.
@MainActor
private final class StripWorkspaceRowFooter: NSView {
  let all: AllWorkspacesButton
  let create: SidebarCreateButton
  static let height = SidebarCornerButton.cell + 4
  private static let inset: CGFloat = 6
  // 86 pt: the two 35 pt buttons, a gap, and their trailing and leading insets. One grid tile needs only 52 pt.
  static let minimumWidth = 2 * SidebarCornerButton.cell + 2 * inset + 4

  init(app: AppState) {
    all = AllWorkspacesButton(app: app, compact: true)
    create = SidebarCreateButton(app: app)
    super.init(frame: .zero)
    all.isHidden = true
    create.isHidden = true
    addSubview(all)
    addSubview(create)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let side = SidebarCornerButton.cell
    all.frame = CGRect(x: Self.inset, y: 0, width: side, height: side)
    create.frame = CGRect(x: bounds.width - side - Self.inset, y: 0, width: side, height: side)
  }
}
