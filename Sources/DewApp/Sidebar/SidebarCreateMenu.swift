import AppKit
import DewCore

// The sidebar's corner "+" and its create menu (`SidebarCreateButton`, `SidebarCreateMenuModel` and
// `SidebarCreateMenu`): the E2E suite (UISidebarCreateMenuTests.swift) drives them by these names.

/// The sidebar's "+" in its bottom-right corner, with the workspace row on (Classic sidebar off):
/// a click opens the create menu above it (new workspaces, a folder, a page, a favorite) and the "+" tilts
/// into a "×" while it's open; a click on the "×", Esc or a click elsewhere closes it. A page dragged onto it starts a
/// new workspace with that page, as the row's "+" did (`TabDropResolver.dropOnNewWorkspaceButton`). The column (Classic
/// sidebar on) keeps its own "+" and has no corner button.
///
/// Shown in every row-mode window with a workspace, a window on a fresh quick workspace too. A quarter bigger than the
/// row's cells (`SidebarCornerButton`); the pointing hand stays over it while its menu is open (the
/// popover's window taking the keyboard put the arrow back under a pointer still on the "×").
@MainActor
final class SidebarCreateButton: NSView, NSPopoverDelegate {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  private let chip = StillLayer()
  private let plus = StillLayer()
  private let press = PressBounce.workspace
  private var tracking: NSTrackingArea?
  private var observation: StateObservation?
  private var popover: DewPopover?
  weak var stripDrop: StripWorkspaceDrop?
  var plusRotation: CGFloat { CGFloat((plus.value(forKeyPath: "transform.rotation.z") as? NSNumber)?.doubleValue ?? 0) }
  private var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
  /// The menu is out (`SidebarCreateMenuModel.isOpen`). Opening or closing under the pointer puts the hand back
  /// (`HeldPointingHand`'s `trigger`).
  private(set) var isOpen = false {
    didSet {
      guard isOpen != oldValue else { return }
      reassertHand()
      holdArrow()
    }
  }
  /// The window whose other pointers show the arrow while the menu is open (`Pointer.holdArrow`).
  private weak var arrowWindow: NSWindow?
  /// Any window taking the keyboard (the popover's as it shows, this one's back as it goes) resets the pointer: the hand
  /// goes back on. Added while the view is in a window, removed as it leaves it.
  private var keyObserver: NSObjectProtocol?
  /// When AppKit last closed it from outside (a click maybe on this "×"): that click doesn't open it again.
  private var closedAt: Date?
  /// What was picked and waits for the popover to go.
  private var picks = DeferredPicks<SidebarCreateMenu.Item>()
  /// This button's own, as the "+" drop target's owner (`registerNewWorkspaceButton`).
  private let owner = UUID()
  /// The drop target's frame as last registered (compared here, so layout never reads the app's state).
  private var registeredFrame: CGRect?
  /// The look last laid out, to animate only its changes.
  private var shownLit: Bool?
  private var shownOpen: Bool?

  /// What it shows, read under observation (never in `layout`).
  private struct Shown: Equatable {
    /// A page dragged over it.
    var targeted = false
    var dragging = false
    var isActiveWindow = false
    var frameHighlight: NSColor = .clear
    var accentComplement: NSColor = .clear
  }
  private var shown = Shown()

  /// The sidebar it's in is on screen (`sidebarShown`): the menu waits for it. Only stored when set (the sidebar sets it as
  /// it's placed, inside the root's layout); the menu going with it and the "+" registering its new place come from the
  /// button's own observation of what it mirrors (`sidebarObservation`), outside layout.
  var sidebarShown = true
  /// `onChange(of: sidebarShown)`: the layout's `sidebarVisible`, what the root's geometry reads for the sidebar's place.
  private var sidebarObservation: StateObservation?
  /// A drop target registration waits for the next turn (`registerDropFrameSoon`).
  private var dropFramePending = false

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    chip.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(chip)
    plus.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(plus)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityHelp("New workspace, folder, page or favorite")
    setAccessibilityIdentifier("sidebar.create")
    Pointer.button(self)
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      let wasActive = self.shown.isActiveWindow
      self.shown = self.read()
      self.needsLayout = true
      // Another browser window brought forward: the menu is this window's, it goes (the popover's own window taking the
      // keyboard doesn't count: it's no browser window).
      if wasActive, !self.shown.isActiveWindow { self.close() }
    })
    shown = read()
    sidebarShown = app.layout.sidebarVisible
    sidebarObservation = StateObservation(value: { [weak app] in app?.layout.sidebarVisible ?? true }, changed: { [weak self] _ in
      self?.sidebarChanged()
    })
    updateAccessibility()
    ViewAnchors.tag(self, "sidebar.create")
    // New workspace for the guides, in the sidebar with the workspace row (this button is only there): its menu's first
    // item. With the workspace column it's the column's "+" (`WorkspaceColumn`).
    ViewAnchors.anchor(self, "sidebar.newWorkspace")
    // The Create menu's tip points at the "+" (`.hintAnchor(.sidebarCreateButton)`).
    HintAnchors.tag(self, .sidebarCreateButton)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func read() -> Shown {
    Shown(targeted: app.sidebar.tabDrag?.hoveredTarget == .newWorkspaceButton,
          dragging: app.sidebar.isDragging,
          isActiveWindow: app.isActiveWindow,
          frameHighlight: app.palette.frameHighlight,
          accentComplement: app.palette.accentComplement)
  }

  private func updateAccessibility() {
    setAccessibilityLabel(isOpen ? "Close create menu" : "Create")
    setAccessibilityValue(isOpen ? "Expanded" : "Collapsed")
  }

  // MARK: Look

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let open = isOpen
    let targeted = shown.targeted
    let lit = open || targeted || (hovering && !shown.dragging)
    let fade = shownLit == nil || shownLit == lit ? nil : AnimationPolicy.app(.easeOut(duration: 0.12))
    // "+" to "×" with a small overshoot.
    let turn = shownOpen == nil || shownOpen == open ? nil : AnimationPolicy.app(.spring(response: 0.42, dampingFraction: 0.62))
    shownLit = lit
    shownOpen = open
    let side = SidebarCornerButton.cell
    let cell = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
    Shapes.fill(chip, cell, radius: SidebarCornerButton.radius)
    chip.backgroundColor = shown.frameHighlight.cgColor(in: appearance)
    LayerMotion.set(chip, "opacity", to: lit ? 1 : 0, animation: fade)
    // "+" at 14 pt a quarter up (17.5): semibold while open or a page is over it, else medium; the accent's complement
    // under a page, primary open, else secondary; half ink at rest.
    let ink: NSColor = targeted ? shown.accentComplement : open ? .labelColor : .secondaryLabelColor
    if let image = SymbolImages.image("plus", pointSize: 14 * SidebarCornerButton.scale,
                                     weight: open || targeted ? .semibold : .medium, color: ink,
                                     appearance: appearance, scale: scale) {
      image.apply(to: plus)
      plus.bounds = CGRect(origin: .zero, size: image.size)
      plus.position = CGPoint(x: cell.midX, y: cell.midY)
    }
    LayerMotion.set(plus, "opacity", to: lit ? 1 : 0.5, animation: fade)
    // A quarter of a quarter turn, clockwise as on screen: "+" to "×".
    let clockwise: CGFloat = layer?.contentsAreFlipped() == false ? -1 : 1
    LayerMotion.set(plus, "transform.rotation.z", to: open ? clockwise * .pi / 4 : 0, animation: turn)
    // Moved or resized: registered after the layout pass, not in it (it writes the sidebar's drop frames).
    if dropFrameInWindow() != registeredFrame { registerDropFrameSoon() }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override var isHidden: Bool {
    didSet {
      guard isHidden != oldValue else { return }
      // `onDisappear`: out of the sidebar (no workspace), the menu goes and the drop target is let go.
      if isHidden {
        close()
        unregisterDropFrame()
      } else {
        needsLayout = true
      }
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    keyObserver.map(NotificationCenter.default.removeObserver)
    keyObserver = nil
    if window == nil {
      close()
      unregisterDropFrame()
    } else {
      needsLayout = true
      keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil,
                                                           queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.reassertHand() }
      }
    }
  }

  // MARK: Pointer

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the pointer's look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                              owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // The hand in any window, the popover's key or not (`HeldPointingHand`): set as the pointer comes onto or moves over
  // the button; with the menu open, the arrow as it goes (the hand set here would stay over the sidebar; closed, the
  // button's own pointer, `Pointer.button`, has it).
  // Pointer action: none — the pointer's look
  override func mouseEntered(with event: NSEvent) {
    hovering = true
    setHand()
  }

  // Pointer action: none — the pointer's look
  override func mouseMoved(with event: NSEvent) { setHand() }

  // Pointer action: none — the pointer's look
  override func mouseExited(with event: NSEvent) {
    hovering = false
    if isOpen, !TestLaunch.isBackground { NSCursor.arrow.set() }
  }

  /// Now and a few beats later: the popover's window taking the keyboard (or the browser window taking it back) sets
  /// the arrow after this view hears the change, and its fade-in can take a moment.
  private func reassertHand() {
    for delay in [0.0, 0.05, 0.2, 0.4] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.setHand() }
    }
  }

  /// Only while the pointer is on the button and nothing (another window, Dew's or not) covers it there. Never in
  /// hidden-desktop test runs, which don't own the pointer.
  private func setHand() {
    guard !TestLaunch.isBackground, let window, window.isVisible, !isHiddenOrHasHiddenAncestor,
          bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)),
          NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber
    else { return }
    NSCursor.pointingHand.set()
  }

  /// Open, the window's other buttons show the arrow under the pointer; closed (or gone from the window), they have
  /// their hands back.
  private func holdArrow() {
    if let held = arrowWindow {
      Pointer.releaseArrow(by: self, in: held)
      arrowWindow = nil
    }
    guard isOpen, let window else { return }
    Pointer.holdArrow(by: self, in: window)
    arrowWindow = window
  }

  /// Not hovered any more (its sidebar hid under the pointer: a hidden view's area gets no exit).
  func resetHover() { hovering = false }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { press.down(self) }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) { press.dragged(event, in: self) }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    press.up(self)
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    toggle()
  }

  override func accessibilityPerformPress() -> Bool {
    toggle()
    return true
  }

  // MARK: Open, close, pick

  private func toggle() {
    if isOpen {
      close()
      return
    }
    // The click that just closed it from outside (on this "×"): its own close comes first.
    if let closedAt, Date().timeIntervalSince(closedAt) < 0.3 { return }
    guard sidebarShown, window != nil, !isHiddenOrHasHiddenAncestor else { return }
    // The column shows one thing at a time. The strip gives the row and its menu separate places.
    if stripDrop == nil, app.workspaceRow.isVisible { app.workspaceRow.dismiss() }
    DewToolTipCenter.shared.dismissAll()
    app.layout.showingSidebarCreateMenu = true
    isOpen = true
    // Tips learn the Create menu was opened (`.signal(.sidebarCreateOpened)`).
    app.actions.hints.signal(.sidebarCreateOpened)
    updateAccessibility()
    needsLayout = true
    present()
  }

  /// The menu in a popover above the "+" (`arrowEdge: .top`), on the theme's background at the frame's glass fill.
  private func present() {
    let menu = SidebarCreateMenu(app: app, pick: { [weak self] in self?.pick($0) }, dismiss: { [weak self] in self?.close() })
    if let stripDrop {
      stripDrop.showCreateMenu(menu)
      return
    }
    let controller = NSViewController()
    controller.view = menu
    menu.frame = CGRect(origin: .zero, size: menu.fittingSize)
    let popover = DewPopover()
    popover.contentViewController = controller
    popover.contentSize = menu.fittingSize
    popover.behavior = .transient
    popover.animates = app.preferences.enableAnimations
    popover.delegate = self
    // The theme's light or dark, and its fill, kept as the theme changes while it's open.
    popover.followTheme(app) { [weak popover, weak controller, app] in
      guard let content = controller?.view else { return }
      DewPopoverFill.paint(.frost, DewPopoverFill.Colors(app.palette), under: content,
                           appearance: popover?.appearance)
    }
    self.popover = popover
    popover.show(relativeTo: bounds, of: self, preferredEdge: isFlipped ? .minY : .maxY)
    // `popoverFill(palette.background)`: the theme's background at the frame's glass fill, the popover's own color over
    // its arrow too, read again as the theme changes while it's open (`followTheme` above).
    DewPopoverFill.paint(.frost, DewPopoverFill.Colors(app.palette), under: menu,
                         appearance: popover.appearance)
    // The keyboard: the popover's window takes it as it shows (on the next turn, as Folder Peek's does).
    DispatchQueue.main.async { [weak menu, weak popover] in
      guard let menu, let window = menu.window else { return }
      // Key: only when the popover took the keyboard as it showed (`PanelKeyboard`).
      if popover?.tookKeyboard == true, !window.isKeyWindow { window.makeKey() }
      window.makeFirstResponder(menu)
    }
  }

  func close() {
    let wasOpen = isOpen
    isOpen = false
    if wasOpen {
      app.layout.showingSidebarCreateMenu = false
      updateAccessibility()
      needsLayout = true
    }
    stripDrop?.removeCreateMenu()
    // Gone: its `popoverDidClose` runs whatever was picked from it.
    popover?.performClose(nil)
  }

  func popoverDidClose(_ notification: Notification) {
    guard let closing = notification.object as? DewPopover, closing === popover else { return }
    popover = nil
    closing.delegate = nil
    if isOpen {
      // Closed by AppKit (a click outside, maybe on this "×"; the sidebar going): that click doesn't open it again.
      closedAt = Date()
      close()
    }
    // Gone: whatever was picked from it runs now, with the popover's window out of the way.
    runPicked(nil)
  }

  /// Closes the menu, then runs the item once the popover has gone (`popoverDidClose`), so a new workspace's title, a
  /// folder's name or Lazy Search take the keyboard in the window, not in the closing popover; a moment later its own
  /// fallback runs it, should the popover go without saying so (`DeferredPicks`).
  private func pick(_ item: SidebarCreateMenu.Item) {
    // One pick per opening: a second click or Return while the popover fades out is ignored.
    guard isOpen else { return }
    let (number, earlier) = picks.pick(item)
    if let earlier { Self.run(earlier, in: app) }
    close()
    if stripDrop != nil {
      if item == .workspace || item == .incognitoWorkspace { app.workspaceRow.dismiss() }
      runPicked(number)
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.runPicked(number) }
  }

  /// Runs what waits (only pick `number`, when given), on the next turn, with the popover's window gone.
  private func runPicked(_ number: Int?) {
    guard let item = picks.take(number) else { return }
    let app = self.app
    DispatchQueue.main.async { Self.run(item, in: app) }
  }

  /// Runs `item` in the window the menu was opened in (`app`): only while it's still the active one (the command system
  /// acts on the active window; another window brought forward meanwhile never gets it), and only if it can run there.
  static func run(_ item: SidebarCreateMenu.Item, in app: AppState) {
    guard !app.isClosed, app.isActiveWindow, item.isEnabled(in: app) else { return }
    // In Agents a new page is a new chat: the hub's list has New chat, never New Page (its pages are threads').
    if item.isNewChat(in: app) {
      AppExtras.sidebar?.newHubChat(in: app)
      return
    }
    app.commandSystem?.env.run(item.command)
  }

  // MARK: Drop target

  /// The "+" drop target is the one "+" on screen: pinned (it never scrolls away), in the window's top-left coordinates.
  private func registerDropFrame() {
    guard let frame = dropFrameInWindow() else { return }
    // As it appears and whenever it moves.
    guard frame != registeredFrame else { return }
    registeredFrame = frame
    app.sidebar.dropFrames.registerNewWorkspaceButton(frame, pinned: true, owner: owner)
  }

  /// The drop target's frame now, in the window's content, top-left origin (nil: not in a window, or hidden). Reads only
  /// the view tree.
  private func dropFrameInWindow() -> CGRect? {
    guard let window, let content = window.contentView, !isHiddenOrHasHiddenAncestor else { return nil }
    let r = convert(bounds, to: nil)
    return CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
  }

  /// `registerDropFrame` on the next turn, once: after the layout pass that moved the button, never inside it.
  private func registerDropFrameSoon() {
    guard !dropFramePending else { return }
    dropFramePending = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.dropFramePending = false
      self.registerDropFrame()
    }
  }

  /// `onChange(of: sidebarShown)`, in the app's update (ahead of the root's layout), never in it: hidden, the menu goes
  /// at once; the "+" registers its new place once the sidebar has been placed there (its slide puts the frame at its end
  /// in that layout, the layer animating).
  private func sidebarChanged() {
    let shown = app.layout.sidebarVisible
    sidebarShown = shown
    if !shown { close() }
    registerDropFrameSoon()
  }

  /// Gone, it clears the frame only while it's still its own.
  private func unregisterDropFrame() {
    registeredFrame = nil
    guard app.sidebar.dropFrames.newWorkspaceButtonOwner == owner else { return }
    app.sidebar.dropFrames.unregisterNewWorkspaceButton(owner: owner)
  }
}

/// The create menu: rows of an icon, the name and the shortcut at the end, in groups split by hairlines, on the
/// popover's fill, 300 pt wide, its rows 6 pt in. The pointer or ↑ ↓ pick a row (on primary at 8 %, easing over 0.1 s),
/// a click or Return / Space run it, Esc closes. Disabled rows (no folder in Agents, no favorite place left) are at
/// 40 %, skipped and never run.
@MainActor
final class SidebarCreateMenu: NSView {
  enum Item: CaseIterable, Hashable, Sendable {
    // No "New Quick Workspace": Quick is one inbox, Q or its tile.
    case workspace, incognitoWorkspace, folder, page, favorite

    var command: CommandID {
      switch self {
      case .workspace: .createWorkspace
      case .incognitoWorkspace: .createPrivateWorkspace
      case .folder: .newFolder
      case .page: .newPage
      case .favorite: .addFavorite
      }
    }

    /// Where a hairline goes before it: workspaces, then the sidebar's own things, then pages.
    var startsGroup: Bool { self == .folder || self == .page }

    @MainActor func title(in app: AppState) -> String {
      switch self {
      case .workspace: "New Workspace"
      case .incognitoWorkspace: "New Incognito Workspace"
      // With pages selected, a new folder takes them (`AppState.newFolder`): it says so.
      case .folder: app.currentWorkspace?.isSelectMode == true ? "New Folder with Selected Pages" : "New Folder"
      case .page: isNewChat(in: app) ? "New Chat" : "New Page"
      case .favorite: "Add Favorite"
      }
    }

    /// The quiet line under a row's name, where the name alone doesn't say it.
    var subtitle: String? {
      switch self {
      case .incognitoWorkspace: "No history, its own cookies"
      default: nil
      }
    }

    /// The page row in Agents: it starts a chat there.
    @MainActor func isNewChat(in app: AppState) -> Bool { self == .page && app.currentWorkspace?.isAgents == true }

    /// Mirrors the commands' own checks (`CommandEnvironment.run` doesn't look at a row's disabled flag). Agents' folders
    /// are its threads' (`BrowserActions.newFolder` refuses one there).
    @MainActor func isEnabled(in app: AppState) -> Bool {
      switch self {
      case .folder: app.canMakeNewFolder
      case .favorite: app.editsFavorites && app.favoritePlacesLeft > 0
      default: true
      }
    }

    /// The row's icon: an SF Symbol, or Dew's own (the incognito hat and glasses).
    var symbol: String {
      switch self {
      case .incognitoWorkspace: DewSymbol.incognito.rawValue
      case .workspace: "plus.square.on.square"
      case .folder: "folder.badge.plus"
      case .page: "plus.square"
      case .favorite: "square.grid.3x2"
      }
    }

    /// The row's icon in `app`: Dew Agent's mark for the page row in Agents (a new chat).
    @MainActor func symbol(in app: AppState) -> String { isNewChat(in: app) ? DewMark.symbol : symbol }

    /// The person's icon for its command (`CommandIcons`), drawn instead of `symbol`; nil: Dew's (and a new chat's).
    @MainActor func chosenIcon(in app: AppState) -> IconSpec? {
      isNewChat(in: app) ? nil : CommandIcons.icon(for: command, in: app.preferences.buttonLayout)
    }
  }

  /// Wide enough for "New Incognito Workspace" with its shortcut.
  /// Wider as its words grow with the person's Text size (`DewType`): its words take about 200 of the 300 pt.
  static var width: CGFloat { max(300, (300 + 200 * (DewType.scale - 1)).rounded()) }
  static var rowHeight: CGFloat { DewType.height(32) }
  /// The sidebar's pill corners, less the 6 pt the rows sit in from the popover's edge.
  static let rowRadius: CGFloat = Metrics.tabRowCornerRadius - 2
  /// The rows' 6 pt inset, the 2 pt between children, a hairline's 4 pt above and below it.
  private static let padding: CGFloat = 6, spacing: CGFloat = 2, hairlineGap: CGFloat = 4

  private let app: AppState
  private let pick: (Item) -> Void
  private let dismiss: () -> Void
  /// The rows that can run (read as it opens).
  private let enabled: [Item]
  private var rows: [Item: Row] = [:]
  private var inWindowEmboss: Emboss?
  private var surfaceColor = NSColor.clear
  private var surfaceObservation: StateObservation?
  private var hairlines: [StillLayer] = []
  private(set) var selected: Item? { didSet { if selected != oldValue { for row in rows.values { row.isSelected = row.item == selected } } } }

  init(app: AppState, pick: @escaping (Item) -> Void, dismiss: @escaping () -> Void) {
    self.app = app
    self.pick = pick
    self.dismiss = dismiss
    enabled = Item.allCases.filter { $0.isEnabled(in: app) }
    super.init(frame: .zero)
    wantsLayer = true
    let keys = app.commandSystem?.env.shortcuts
    for item in Item.allCases {
      if item.startsGroup {
        let line = StillLayer()
        layer?.addSublayer(line)
        hairlines.append(line)
      }
      let isEnabled = enabled.contains(item)
      // A new chat has no keys of its own (⌘T is New Page's).
      let row = Row(item: item, title: item.title(in: app), keys: item.isNewChat(in: app) ? nil : keys?.glyphs(for: item.command),
                    enabled: isEnabled, symbol: item.symbol(in: app), chosen: item.chosenIcon(in: app))
      row.onHover = { [weak self] inside in
        guard let self, isEnabled else { return }
        if inside { self.selected = item } else if self.selected == item { self.selected = nil }
      }
      row.onClick = { [weak self] in
        guard let self, isEnabled else { return }
        self.pick(item)
      }
      addSubview(row)
      rows[item] = row
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Create")
    setAccessibilityIdentifier("sidebar.createMenu")
    ViewAnchors.tag(self, "sidebar.createMenu")
    // A drawn icon's outline made after the rows drew: laid out (and so drawn) again (`CommandIcons.changed`).
    iconsWatch = CommandIconsWatch { [weak self] in self?.rows.values.forEach { $0.needsLayout = true } }
  }

  /// Draws the rows again when a drawn icon's outline is made.
  private var iconsWatch: CommandIconsWatch?

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The strip hosts the same menu in its own window, so the menu supplies its surface there.
  func useInWindowSurface() {
    let emboss = Emboss()
    inWindowEmboss = emboss
    layer?.masksToBounds = false
    clipsToBounds = false
    layer?.insertSublayer(emboss.shadow, at: 0)
    layer?.addSublayer(emboss.light)
    surfaceColor = app.palette.background
    surfaceObservation = StateObservation(value: { [weak self] in self?.app.palette.background ?? .clear }, changed: { [weak self] _ in
      guard let self else { return }
      self.surfaceColor = self.app.palette.background
      self.needsLayout = true
    })
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  private static func height(_ item: Item) -> CGFloat { item.subtitle == nil ? rowHeight : rowHeight + 8 }

  override var fittingSize: NSSize {
    var h = Self.padding * 2
    var children = 0
    for item in Item.allCases {
      if item.startsGroup {
        h += 1 + Self.hairlineGap * 2
        children += 1
      }
      h += Self.height(item)
      children += 1
    }
    h += CGFloat(children - 1) * Self.spacing
    return NSSize(width: Self.width, height: h)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    if let emboss = inWindowEmboss {
      let radius = DewPopover.cornerRadius
      let dark = ColorMath.isDark(appearance)
      let fill = surfaceColor.cgColor(in: appearance)
      layer?.backgroundColor = fill.copy(alpha: 1) ?? fill
      layer?.cornerCurve = .continuous
      layer?.cornerRadius = radius
      emboss.update(rect: bounds, cornerRadius: radius, dark: dark, isOn: true)
    }
    var y = Self.padding
    var line = 0
    for item in Item.allCases {
      if item.startsGroup {
        // `Divider().opacity(0.6).padding(.horizontal, 8).padding(.vertical, 4)`.
        y += Self.hairlineGap
        let hairline = hairlines[line]
        line += 1
        hairline.frame = CGRect(x: Self.padding + 8, y: y, width: bounds.width - 2 * (Self.padding + 8), height: 1)
        hairline.backgroundColor = NSColor.separatorColor.cgColor(in: appearance)
        hairline.opacity = 0.6
        y += 1 + Self.hairlineGap + Self.spacing
      }
      let h = Self.height(item)
      rows[item]?.frame = CGRect(x: Self.padding, y: y, width: bounds.width - 2 * Self.padding, height: h)
      y += h + Self.spacing
    }
  }

  // MARK: Keys

  override var acceptsFirstResponder: Bool { true }

  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 125: move(1)  // ↓
    case 126: move(-1)  // ↑
    case 36, 76, 49: runSelected()  // Return, the keypad's Enter, Space
    case 53: dismiss()  // Esc
    default: super.keyDown(with: event)
    }
  }

  override func cancelOperation(_ sender: Any?) { dismiss() }

  /// ↑ ↓: the next enabled row, from the selected one (from the ends when none is).
  private func move(_ step: Int) {
    guard !enabled.isEmpty else { return }
    guard let current = selected.flatMap({ enabled.firstIndex(of: $0) }) else {
      selected = step > 0 ? enabled.first : enabled.last
      return
    }
    selected = enabled[min(max(0, current + step), enabled.count - 1)]
  }

  private func runSelected() {
    guard let selected, enabled.contains(selected) else { return }
    pick(selected)
  }

  /// One row: the icon in a 20 pt frame, the name (13 pt medium) over its quiet line (11 pt, secondary), the shortcut
  /// (12 pt medium, secondary) at the end, 8 pt in, 10 pt apart; one button to VoiceOver, its name.
  final class Row: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    let item: Item
    let enabled: Bool
    var onHover: ((Bool) -> Void)?
    var onClick: (() -> Void)?
    var isSelected = false {
      didSet {
        guard isSelected != oldValue else { return }
        needsLayout = true
        syncLitProbe()
      }
    }
    /// Under `--e2e`, the lit row's probe (`.e2eFrame("sidebar.createMenu.lit")`, there while the row is lit).
    private var litProbe: LitProbe?
    private let fill = StillLayer()
    private let icon = StillLayer()
    private let title: NSTextField
    private let subtitle: NSTextField?
    private let keys: NSTextField?
    private let symbol: String
    private let chosen: IconSpec?
    private var tracking: NSTrackingArea?
    private var shownSelected: Bool?

    init(item: Item, title: String, keys: String?, enabled: Bool, symbol: String, chosen: IconSpec? = nil) {
      self.chosen = chosen
      self.item = item
      self.enabled = enabled
      self.symbol = symbol
      self.title = Self.label(title, font: DewType.font(13, weight: .medium), color: .labelColor)
      subtitle = item.subtitle.map { Self.label($0, font: DewType.font(11), color: .secondaryLabelColor) }
      self.keys = keys.map { Self.label($0, font: DewType.font(12, weight: .medium), color: .secondaryLabelColor) }
      super.init(frame: .zero)
      wantsLayer = true
      fill.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(fill)
      icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(icon)
      for label in [self.title, subtitle, self.keys].compactMap({ $0 }) { addSubview(label) }
      alphaValue = enabled ? 1 : 0.4
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel(title)
      setAccessibilityHelp(item.subtitle ?? "")
      setAccessibilityEnabled(enabled)
      setAccessibilityIdentifier("sidebar.createMenu.\(item)")
      ViewAnchors.tag(self, "sidebar.createMenu.\(item)")
      if enabled { Pointer.button(self) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// A `Label`: its natural width keeps the cell's 2 pt inset either side, which the row's layout counts on. A plain
    /// field measures the bare text from macOS 27, so every name and shortcut lost its last letters to "…".
    private static func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
      let label = Label(labelWithString: text)
      label.font = font
      label.textColor = color
      label.lineBreakMode = .byTruncatingTail
      label.maximumNumberOfLines = 1
      label.setAccessibilityElement(false)
      // VoiceOver reads a text field through its cell (`LabelCell`): out of the tree there too.
      label.cell?.setAccessibilityElement(false)
      return label
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let fade = shownSelected == nil || shownSelected == isSelected ? nil : AnimationPolicy.app(.easeOut(duration: 0.1))
      shownSelected = isSelected
      Shapes.fill(fill, bounds, radius: SidebarCreateMenu.rowRadius)
      fill.backgroundColor = NSColor.labelColor.opacity(0.08).cgColor(in: appearance)
      LayerMotion.set(fill, "opacity", to: isSelected ? 1 : 0, animation: fade)
      // The icon at 15 pt regular, primary, centered in its 20 pt frame, 8 pt in.
      let iconSide = DewType.icon(20)
      let iconBox = CGRect(x: 8, y: (bounds.height - iconSide) / 2, width: iconSide, height: iconSide)
      // Design exception I1: the person's own icon, an emoji among them: theirs, as a workspace's icon is.
      if let chosen, let drawn = IconGlyph.draw(chosen, .init(color: .labelColor, fontSize: DewType.icon(15), size: 0, height: 0), cache: nil, offline: true,
                                                appearance: appearance, scale: scale) {
        drawn.apply(to: icon)
        icon.bounds = CGRect(origin: .zero, size: drawn.frame.size)
        icon.position = CGPoint(x: iconBox.midX, y: iconBox.midY)
      } else if let image = SymbolImages.image(symbol, pointSize: DewType.icon(15), weight: .regular, color: .labelColor, appearance: appearance,
                                                scale: scale) {
        image.apply(to: icon)
        icon.bounds = CGRect(origin: .zero, size: image.size)
        icon.position = CGPoint(x: iconBox.midX, y: iconBox.midY)
      }
      // The shortcut at the end, then the names in what's left (a spacer of at least 8 pt between).
      var right = bounds.width - 8
      if let keys {
        let s = keys.intrinsicContentSize
        keys.frame = CGRect(x: right - s.width + 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
        right -= s.width - 4 + 8
      }
      let x = iconBox.maxX + 10
      let width = max(0, right - x)
      let ts = title.intrinsicContentSize
      let ss = subtitle?.intrinsicContentSize ?? .zero
      var y = (bounds.height - ts.height - ss.height) / 2
      title.frame = CGRect(x: x - 2, y: y, width: min(ts.width, width + 4), height: ts.height)
      y += ts.height
      subtitle?.frame = CGRect(x: x - 2, y: y, width: min(ss.width, width + 4), height: ss.height)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the item
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — highlights the item
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    // Pointer action: none — highlights the item
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      onClick?()
    }

    override func accessibilityPerformPress() -> Bool {
      onClick?()
      return enabled
    }

    private func syncLitProbe() {
      guard UIAnchors.underE2E else { return }
      guard isSelected else {
        litProbe?.removeFromSuperview()
        litProbe = nil
        return
      }
      let probe = litProbe ?? LitProbe()
      probe.frame = bounds
      probe.autoresizingMask = [.width, .height]
      if probe.superview !== self { addSubview(probe) }
      litProbe = probe
    }

    /// Which row is lit, for tests: registered while it's in a window; clicks go through it to the row.
    final class LitProbe: NSView {
      static let id = "sidebar.createMenu.lit"
      override func hitTest(_ point: NSPoint) -> NSView? { nil }
      override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { E2EViewFrames.register(self, id: Self.id) } else { E2EViewFrames.unregister(self, id: Self.id) }
      }
    }
  }
}

extension SidebarDropFrames {
  /// The "+" on screen (the column's, or the sidebar's bottom-right corner's) owns the "+" drop target: `pinned` when it
  /// never scrolls (the corner's), not when it scrolls with the column's tiles.
  mutating func registerNewWorkspaceButton(_ frame: CGRect, pinned: Bool, owner: UUID) {
    newWorkspaceButton = frame
    newWorkspaceButtonPinned = pinned
    newWorkspaceButtonOwner = owner
  }

  /// A "+" going away clears the drop target only while it's still its own: the old sidebar's "+" going away late, after a
  /// switch of the setting, never erases the new one's.
  mutating func unregisterNewWorkspaceButton(owner: UUID) {
    guard newWorkspaceButtonOwner == owner else { return }
    newWorkspaceButton = nil
    newWorkspaceButtonPinned = false
    newWorkspaceButtonOwner = nil
  }
}
