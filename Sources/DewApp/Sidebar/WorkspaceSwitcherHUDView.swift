import AppKit
import DewCore

/// The workspace switcher (`WorkspaceSwitcherHUD`). With the sidebar hidden and the workspace row off, while ⌘ shows
/// the workspaces' numbers or a switch flashes it, a column of the workspaces' tiles sits at the window's left center:
/// 8 pt in, tiles 5 pt apart in 8 pt of padding, at most 370 pt tall (it scrolls, with no indicator), on the frame's
/// background in the page cards' corner radius, under three shadows. It slides in from −50 pt as it fades in, and out
/// the same way, on the interactive spring (response 0.2; at once with animations off). A tile goes to its workspace
/// and bounces to 90 % while held (`BouncyButtonStyle.workspace`): no drag, no menu; its tooltip, on its trailing side,
/// names it with its ⌘ key; the pointer is a hand (the tile's own cursor rect).
///
/// It fills the root and lets the pointer through, except over its column while it shows (while ⌘ shows the numbers or
/// a switch flashes it).
@MainActor
final class WorkspaceSwitcherHUD: NSView {
  private let app: AppState
  private let panel = Panel()
  private var tiles: [UUID: Entry] = [:]
  private var observation: StateObservation?
  private var shown = false
  /// Each change of `shown`: a hide only ends (hides the column) if nothing came after it.
  private var generation = 0
  /// The root's sidebar shows: the switcher is left out (RootView's `if !geo.input.sidebarVisible`).
  var sidebarVisible = false {
    didSet {
      if sidebarVisible != oldValue {
        if visible || shown { isHidden = false }
        needsLayout = true
      }
    }
  }

  private struct Entry {
    let tile: WorkspaceColumn.Tile
    let tip: ToolTip
  }

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    isHidden = true
    addSubview(panel)
    panel.isHidden = true
    state = readState()
    workspaces = app.drawnWorkspaces
    if visible { isHidden = false }
    observation = StateObservation(value: { [weak self] in self?.readState() ?? State() }, changed: { [weak self] _ in
      guard let self else { return }
      self.state = self.readState()
      self.workspaces = self.app.drawnWorkspaces
      if self.visible || self.shown { self.isHidden = false }
      self.needsLayout = true
    })
  }

  /// Everything the switcher lays out from, read in its observation and compared as a whole; `layout()` reads only this
  /// (and `workspaces`, read with it).
  private struct State: Equatable {
    var rowOn = false
    var showLeftPanel = false
    var showNumbers = false
    var flash = false
    var workspaceIDs: [UUID] = []
    var currentID: UUID?
    var background: NSColor?
    var windowCornerRadius: CGFloat = 0
    /// The sidebar on the right: the column at the right center, sliding in from +50 pt (the side its tiles are on).
    var onRight = false
  }

  private var state = State()
  /// The workspaces this window draws (`app.drawnWorkspaces`), as last read with `state`.
  private var workspaces: [Workspace] = []

  private func readState() -> State {
    State(rowOn: app.workspaceRow.isOn, showLeftPanel: app.layout.showLeftPanel, showNumbers: app.sidebar.showWorkspaceNumbers,
          flash: app.sidebar.flashWorkspaceSwitcher, workspaceIDs: app.drawnWorkspaces.map(\.id), currentID: app.currentWorkspace?.id,
          background: app.palette.background, windowCornerRadius: app.layout.windowCornerRadius,
          onRight: app.layout.sidebarOnRight)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard shown, app.sidebar.showWorkspaceNumbers || app.sidebar.flashWorkspaceSwitcher else { return nil }
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  private var visible: Bool {
    !sidebarVisible && !state.rowOn && !state.showLeftPanel && (state.showNumbers || state.flash)
  }

  /// The sidebar shown or hidden as last laid out: that alone adds or removes the whole switcher on the sidebar's own
  /// change (RootView's `if !sidebarVisible`), fading, not sliding.
  private var laidSidebarVisible = false
  /// The root's change's curve for that (the shell's motion), set by the root in its layout (`place`): this view's own
  /// layout, right after the root's in the same pass, takes it and clears it.
  var shellMotion: Animation?

  /// From the root's layout: its frame, the sidebar shown or not and the change's curve. It lays itself out after the
  /// root's layout, in the same pass (not nested inside the root's, whose reads its own would join). With nothing for it
  /// to lay out, the curve isn't kept for a later change.
  func place(frame: CGRect, sidebarVisible: Bool, motion: Animation?) {
    self.frame = frame
    self.sidebarVisible = sidebarVisible
    if visible || shown { isHidden = false }
    shellMotion = needsLayout ? motion : nil
  }

  override func layout() {
    super.layout()
    let shellMotion = self.shellMotion
    self.shellMotion = nil
    let visible = visible
    if visible { layoutPanel() }
    let bySidebar = laidSidebarVisible != sidebarVisible
    laidSidebarVisible = sidebarVisible
    guard visible != shown else { return }
    shown = visible
    generation += 1
    let current = generation
    guard let layer = panel.layer else { return }
    if !visible {
      // A tooltip up and a hovered tile go with it: each showing starts fresh.
      for entry in tiles.values {
        entry.tip.dismiss()
        entry.tile.resetHover()
      }
    }
    // `.transition(.offset(x: -50).combined(with: .opacity))` under `.animationWrapper(.interactiveSpring(response: 0.2))`;
    // added or removed by the sidebar alone, the default opacity transition on its change's curve.
    // The shell's curve already plays at the app's length (design rule M1: the factor applies once).
    let motion = bySidebar ? (AnimationPolicy.app.enabled ? shellMotion : nil) : AnimationPolicy.app(.interactiveSpring(response: 0.2))
    let shift: CGFloat = bySidebar ? 0 : state.onRight ? 50 : -50
    if visible {
      let coming = panel.isHidden
      panel.isHidden = false
      if coming {
        // A new column starts at its top.
        panel.scrollToTop()
      }
      guard let motion else {
        LayerMotion.set(layer, "sublayerTransform.translation.x", to: 0, animation: nil)
        LayerMotion.set(layer, "opacity", to: 1, animation: nil)
        return
      }
      if coming {
        LayerMotion.set(layer, "sublayerTransform.translation.x", to: shift, animation: nil)
        LayerMotion.set(layer, "opacity", to: 0, animation: nil)
      }
      LayerMotion.set(layer, "sublayerTransform.translation.x", to: 0, animation: motion)
      LayerMotion.set(layer, "opacity", to: 1, animation: motion)
    } else {
      guard let motion else {
        panel.isHidden = true
        isHidden = true
        return
      }
      CATransaction.begin()
      CATransaction.setCompletionBlock { [weak self] in
        MainActor.assumeIsolated {
          guard let self, self.generation == current, !self.shown else { return }
          self.panel.isHidden = true
          self.isHidden = true
        }
      }
      LayerMotion.set(layer, "sublayerTransform.translation.x", to: shift, animation: motion)
      LayerMotion.set(layer, "opacity", to: 0, animation: motion)
      CATransaction.commit()
    }
  }

  /// The column at the left center, its tiles as this window draws them (`app.drawnWorkspaces`: not a "+" placeholder another window shows) (numbered 1…9 while ⌘ shows the numbers).
  private func layoutPanel() {
    let workspaces = workspaces
    let pad: CGFloat = 8
    let size = Metrics.workspaceTileSize
    let content = CGFloat(workspaces.count) * size + CGFloat(max(0, workspaces.count - 1)) * 5 + 2 * pad
    let height = min(370, content)
    let width = size + 2 * pad
    let pixel = window?.backingScaleFactor ?? 2
    let x = state.onRight ? bounds.width - 8 - width : 8
    panel.frame = CGRect(x: x, y: ((bounds.height - height) / 2 * pixel).rounded() / pixel, width: width, height: height)
    for entry in tiles.values { entry.tip.side = state.onRight ? .leading : .trailing }
    panel.cornerRadius = ShellGeometry.cardCornerRadius(windowCornerRadius: state.windowCornerRadius)
    panel.fill = state.background?.cgColor(in: effectiveAppearance)
    panel.documentHeight = content
    var seen = Set<UUID>()
    for (index, ws) in workspaces.enumerated() {
      seen.insert(ws.id)
      let entry = tiles[ws.id] ?? makeEntry(ws)
      tiles[ws.id] = entry
      entry.tile.frame = CGRect(x: pad, y: pad + CGFloat(index) * (size + 5), width: size, height: size)
      entry.tile.number = state.showNumbers && index < 9 ? index + 1 : nil
      entry.tile.needsLayout = true
    }
    for (id, entry) in tiles where !seen.contains(id) {
      entry.tip.dismiss()
      entry.tile.removeFromSuperview()
      tiles[id] = nil
    }
    panel.needsLayout = true
  }

  private func makeEntry(_ ws: Workspace) -> Entry {
    let tile = WorkspaceColumn.Tile(app: app, workspace: ws)
    tile.isSidebarTile = false
    panel.documentView.addSubview(tile)
    let tip = ToolTip(on: tile, app: app, text: { [weak ws] in ws?.displayTitle ?? "" }, shortcut: { [weak self, weak ws] in
      guard let self, let ws else { return [] }
      let index = self.app.drawnWorkspaces.firstIndex { $0 === ws }
      return index.map { $0 < 9 ? self.app.keycaps(.goToWorkspace($0)) : [] } ?? []
    }, side: .trailing)
    return Entry(tile: tile, tip: tip)
  }

  /// The column: its background (the page cards' radius) under three shadows, the tiles scrolling inside it.
  final class Panel: NSView {
    /// `.shadow(color: .black.opacity(0.05), radius: 48, y: 15)`, `(0.06, 15, 10)`, `(0.32, 3, 3)`, outermost first.
    private static let shadows: [(opacity: Float, radius: CGFloat, y: CGFloat)] = [(0.05, 48, 15), (0.06, 15, 10), (0.32, 3, 3)]
    private let shadowLayers = Panel.shadows.map { _ in StillLayer() }
    private let background = StillLayer()
    private let scroll = NSScrollView()
    let documentView = Flipped()
    var cornerRadius: CGFloat = 11 { didSet { if cornerRadius != oldValue { needsLayout = true } } }
    var fill: CGColor? { didSet { if fill != oldValue { needsLayout = true } } }
    var documentHeight: CGFloat = 0 { didSet { if documentHeight != oldValue { needsLayout = true } } }

    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      wantsLayer = true
      for l in shadowLayers { layer?.addSublayer(l) }
      layer?.addSublayer(background)
      background.cornerCurve = .continuous
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = false
      scroll.hasHorizontalScroller = false
      scroll.verticalScrollElasticity = .allowed
      scroll.documentView = documentView
      addSubview(scroll)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      background.frame = bounds
      background.cornerRadius = cornerRadius
      background.backgroundColor = fill
      let path = Shapes.continuous(bounds, radius: cornerRadius)
      for (l, shadow) in zip(shadowLayers, Self.shadows) {
        l.frame = bounds
        l.shadowPath = path
        l.shadowColor = NSColor.black.cgColor
        l.shadowOpacity = shadow.opacity
        l.shadowRadius = shadow.radius
        l.shadowOffset = Shadow.offset(down: shadow.y, for: l)
      }
      scroll.frame = bounds
      documentView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(documentHeight, bounds.height))
    }

    func scrollToTop() {
      scroll.contentView.scroll(to: .zero)
      scroll.reflectScrolledClipView(scroll.contentView)
    }
  }

  final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }
}
