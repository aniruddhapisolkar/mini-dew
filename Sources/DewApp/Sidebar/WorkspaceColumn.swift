import AppKit
import DewCore

/// The workspace column (SidebarView.swift's `WorkspaceListView`, `WorkspaceTileButton`, Rows/WorkspaceViews.swift's
/// `WorkspaceTileView`, in AppKit): a 38 pt tile per workspace in a 44 pt pitch, the special ones pinned at the bottom
/// (7 pt above it). A tile: a 10 pt continuous corner filled with raspberry at 25 % (incognito's white) while it's the
/// current workspace, else the frame's highlight while hovered; the workspace's icon at 18 pt medium, centered. A click goes
/// to the workspace.
///
/// After the regular tiles, the "+" tile (a new workspace): ＋ at title size, small, secondary at 50 %, on the frame's
/// highlight while hovered.
///
/// ⌘ held, the first nine tiles show their number (`ShortcutNumberBadge`); a click bounces the tile
/// (`BouncyButtonStyle.workspace`).
///
/// A tile dragged 10 pt is picked up (its place an empty tile, the others making room over 0.1 s).
///
/// The corner badge (the hat and glasses), the unread glow and dot, a workspace open in another window sunk.
///
/// The regular tiles and the "+" scroll in the column above the special ones (no scroller), its frames clipped to the
/// visible part for drops; a tile's name (and its ⌘ number's keys) in a tooltip on its right.
///
/// The column's last tile, in the sidebar's bottom-left corner under the special ones: All workspaces
/// (`AllWorkspacesButton`).
///
/// Its drop targets (the tiles, the "+", the visible part) are handed to the drag controller as they appear, then follow
/// layout and scroll only during a drag, and once as one starts (`SidebarUIState.dropFramesLive`;
/// `DEW_DROP_FRAMES_ALWAYS=1`: every layout and scroll).
@MainActor
final class WorkspaceColumn: NSView {
  private let app: AppState
  private var tiles: [UUID: Tile] = [:]
  private let plus = NewWorkspaceTile()
  private var plusTip: ToolTip?
  /// Its own, as the "+" drop target's owner: hidden or gone, it clears only its own (`unregisterNewWorkspaceButton`).
  private let plusOwner = UUID()
  /// The column's last tile: every workspace with its pages (the Workspaces sheet).
  private let allWorkspaces: AllWorkspacesButton
  /// `ScrollView(.vertical, showsIndicators: false)` round the regular tiles and the "+".
  private let scroll = NSScrollView()
  private let column = Column()
  /// What scrolls with the column and lights under the pointer: a regular tile (by its workspace) or the "+".
  private enum Hovered: Hashable { case tile(UUID), plus }
  /// The regular tile or the "+" under the pointer, from one hit test for the column (`ScrollHover`, `.frontmost`): read
  /// again on each scroll and on their enter or exit. A special tile, pinned under the column, keeps its own. A scroll
  /// lays nothing out: during a drag the tiles' drop frames follow it here, or a tile scrolled into sight kept the frame it
  /// had below the column. Outside one a scroll writes nothing (`SidebarUIState.dropFramesLive`): the tests' helpers read
  /// the tagged tiles then (`AppState.e2eDropFrames`).
  private lazy var hover: ScrollHover<Hovered> = ScrollHover(scroll, pointer: .frontmost, scrolled: { [weak self] sync in
    if let self, self.app.sidebar.dropFramesLive { self.scheduleDropFrames() }
    sync()
  }, row: { [weak self] sample in
    guard let self else { return nil }
    if let tile = sample.row(in: self.tiles.values.filter { $0.superview === self.column }) { return .tile(tile.workspace.id) }
    return sample.row(in: [self.plus]) != nil ? .plus : nil
  }, changed: { [weak self] old, new in
    guard let self else { return }
    for (key, on) in [(old, false), (new, true)] {
      switch key {
      case .tile(let id)?: self.tiles[id]?.setHover(on)
      case .plus?: self.plus.setHover(on)
      case nil: break
      }
    }
  })
  private var observation: StateObservation?
  /// Under the tiles and their "+", scrolling with them (`WorkspaceListView(afterTiles:)`: the top strip's rail puts the
  /// applets there), 2 pt under the "+"'s frame, centered; as tall as its `intrinsicContentSize`.
  var afterTiles: NSView? {
    didSet {
      guard afterTiles !== oldValue else { return }
      oldValue?.removeFromSuperview()
      if let afterTiles { column.addSubview(afterTiles) }
      needsLayout = true
    }
  }

  /// What the column shows (WorkspaceListView's inputs), read in its observation: `layout()` reads only this and the
  /// tiles made from it.
  private struct Shown: Equatable {
    /// The regular tiles in their order (while a tile is dragged, as it would be with the tile at its place).
    var regular: [UUID] = []
    /// The regular tiles before the drag projects them.
    var unprojected: [UUID] = []
    var special: [UUID] = []
    var numbers = false
    var dragging: UUID?
    var sidebarVisible = false
    /// WorkspaceCreateButtonView's `isHighlighted`: a dragged page over the "+" (`hoveredTarget == .newWorkspaceButton`).
    var plusLit = false
    /// The person hid New (`ButtonLayout.BuiltIn.create`): the "+" goes too, unless there's no workspace of theirs yet.
    var hidesPlus = false
    var sidebarDragging = false
    /// `SidebarUIState.dropFramesLive`: a drag is on (or `DEW_DROP_FRAMES_ALWAYS=1`), so the drop frames follow.
    var framesLive = false
    var plusColors = NewWorkspaceTile.Colors()
    /// Selection tile color while a workspace tile is dragged, so an unselected tile becoming a placeholder paints
    /// cleanly on frame 1 without reading `app.palette` inside `layout()`.
    var placeholderTileColor: NSColor?

    init() {}

    @MainActor init(_ app: AppState, plusHovered: Bool = false) {
      // The workspaces this window's sidebar draws (`app.drawnWorkspaces`: the visible ones, the person's then Dew's own).
      let visible = app.drawnWorkspaces
      let unprojected = visible.filter { !$0.isSpecial }
      self.unprojected = unprojected.map(\.id)
      regular = (app.sidebar.workspaceDrag?.projected(unprojected) ?? unprojected).map(\.id)
      special = visible.filter(\.isSpecial).map(\.id)
      hidesPlus = !app.preferences.buttonLayout.contains(.create) && !unprojected.isEmpty
      numbers = app.sidebar.showWorkspaceNumbers
      dragging = app.sidebar.workspaceDrag?.draggingWorkspace.id
      sidebarVisible = app.layout.sidebarVisible
      plusLit = app.sidebar.tabDrag?.hoveredTarget == .newWorkspaceButton
      sidebarDragging = app.sidebar.isDragging
      framesLive = app.sidebar.dropFramesLive
      // Only subscribe to palette colors when the "+" chip or pulse glyph actually renders with them.
      if plusHovered || plusLit || self.unprojected.isEmpty {
        plusColors = NewWorkspaceTile.Colors(app.palette)
      }
      if dragging != nil {
        // A drag's place keeps the accent under Magic's plain glass, as a drop target does (the tile's `dropTile`).
        let palette = app.palette
        placeholderTileColor = (palette.plainGlassSelection ? nil : palette.neutralSelection?.tile) ?? palette.accentTileSelection
      }
    }
  }

  private var shown = Shown()

  init(app: AppState) {
    self.app = app
    allWorkspaces = AllWorkspacesButton(app: app, compact: false)
    super.init(frame: .zero)
    wantsLayer = true
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.hasHorizontalScroller = false
    scroll.horizontalScrollElasticity = .none
    scroll.documentView = column
    addSubview(scroll)
    addSubview(allWorkspaces)
    // A scroll: the hover read again, and during a drag the drop frames follow (`hover`).
    _ = hover
    // E2E: the column's visible part and its "+" as they are now, outside a drag too (read by
    // `AppState.e2eDropFrames`).
    ViewAnchors.tag(scroll, "sidebar.workspaceColumn")
    ViewAnchors.tag(plus, "sidebar.newWorkspaceButton")
    // Tips point at the workspaces: the tiles and the "+" under them (WorkspaceListView's `.hintAnchor(.workspaceRow)`).
    HintAnchors.tag(column, .workspaceRow)
    column.addSubview(plus)
    plus.action = { [weak app] in app?.actions.createWorkspace(title: "", icon: "", editTitle: true) }
    plus.onHoverChanged = { [weak self] _ in
      self?.restartObservation()
    }
    plus.pointerCrossed = { [weak self] in self?.hover.sync() }
    plusTip = ToolTip(on: plus, app: app, side: .trailing) { [weak self] in
      guard let self else { return [] }
      let has = self.app.drawnWorkspaces.contains { !$0.isSpecial }
      return [DewToolTip("\(has ? "New" : "Create your first") workspace", shortcut: self.app.keycaps(.createWorkspace))]
    }
    shown = Shown(app, plusHovered: plus.isHovering)
    sync()
    startObservation()
  }

  private func startObservation() {
    observation?.cancel()
    observation = StateObservation(value: { [weak self] in
      guard let self else { return Shown() }
      return Shown(self.app, plusHovered: self.plus.isHovering)
    }, onChange: { [weak self] next, _ in
      guard let self else { return }
      let wasLive = self.shown.framesLive
      self.shown = next
      // A drag starts: every frame is written once, moved or not, then they follow.
      if self.shown.framesLive, !wasLive {
        self.writeAllOnce = true
        self.scheduleDropFrames()
      }
      self.sync()
      self.needsLayout = true
    })
  }

  private func restartObservation() {
    let next = Shown(app, plusHovered: plus.isHovering)
    let wasLive = shown.framesLive
    if next != shown {
      shown = next
      if shown.framesLive, !wasLive {
        writeAllOnce = true
        scheduleDropFrames()
      }
      sync()
      needsLayout = true
    }
    startObservation()
  }

  /// Outside layout, after each change: a tile made for each new workspace (its observations start here, not inside
  /// AppKit's layout, whose own tracking would take their first reads), a gone one's tile and drop frame dropped.
  private func sync() {
    let wanted = Set(shown.regular + shown.special)
    let byID = Dictionary(app.drawnWorkspaces.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    for id in wanted where tiles[id] == nil {
      guard let ws = byID[id] else { continue }
      let tile = Tile(app: app, workspace: ws)
      tile.isNew = true
      // In the column its hover is the column's; pinned under it, its own.
      tile.pointerCrossed = { [weak self, weak tile] entered in
        guard let self, let tile else { return }
        if tile.superview === self.column { self.hover.sync() } else { tile.setHover(entered) }
      }
      tile.hoverDropped = { [weak self] in
        if self?.hover.current == Hovered.tile(id) { self?.hover.forget() }
      }
      // E2E: the tile as it is now, outside a drag too (no press bounce in it).
      ViewAnchors.tag(tile, "sidebar.workspaceTile.\(id.uuidString)")
      // The tour's Workspaces step rings the tile of the workspace to go back to (`.hintAnchor(.homeWorkspaceTile, of:)`).
      HintAnchors.tag(tile, .homeWorkspaceTile, of: id)
      tiles[id] = tile
    }
    for (id, tile) in tiles where !wanted.contains(id) {
      if hover.current == Hovered.tile(id) { hover.forget() }
      tile.removeFromSuperview()
      tiles[id] = nil
      reportedTiles[id] = nil
      app.sidebar.dropFrames.workspaces[id] = nil
      app.sidebar.dropFrames.scrollingWorkspaceIDs.remove(id)
    }
  }

  /// The tiles' order last laid out: a change (a dragged tile making room) moves them over 0.1 s.
  private var lastOrder: [UUID] = []

  /// A tile's left in the column: the ScrollView's −3 (the column is 3 pt wider each side) and the button's 3 padding.
  static let tileInset: CGFloat = 6

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Hidden (the workspace row on) its "+" lets go of the drop target; shown again, it takes it back.
  override var isHidden: Bool {
    didSet {
      guard isHidden != oldValue else { return }
      if isHidden {
        releasePlus()
        // Gone from sight: shown again, each target registers as it appears.
        forgetReported()
      } else {
        needsLayout = true
      }
    }
  }

  private func releasePlus() {
    guard app.sidebar.dropFrames.newWorkspaceButtonOwner == plusOwner else { return }
    app.sidebar.dropFrames.unregisterNewWorkspaceButton(owner: plusOwner)
  }

  override func layout() {
    super.layout()
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("workspaceColumn.layout", launchTally) }
    let shown = self.shown
    let order = shown.regular
    let motion = order != lastOrder && !lastOrder.isEmpty ? AnimationPolicy.app(.easeInOut(duration: 0.1)) : nil
    lastOrder = order
    func place(_ id: UUID, special: Bool, y: CGFloat, number: Int? = nil) {
      guard let tile = tiles[id] else { return }
      let isNew = tile.isNew
      tile.isNew = false
      // A regular tile scrolls with the column; a special one is pinned under it.
      let container: NSView = special ? self : column
      if tile.superview !== container {
        container.addSubview(tile)
        // Another place is another target: it registers as it appears there.
        reportedTiles[id] = nil
      }
      // A new tile comes in at its place, fading in (ForEach's insertion under the column's 0.1 s), not grown from its zero
      // frame.
      LayerMotion.set(tile, frame: CGRect(x: Self.tileInset, y: y, width: Metrics.workspaceTileSize, height: Metrics.workspaceTileSize),
                          animation: isNew ? nil : motion)
      if isNew, let motion, let layer = tile.layer {
        layer.opacity = 0
        LayerMotion.set(layer, "opacity", to: 1, animation: motion)
      }
      if tile.number != number { tile.number = number; tile.needsLayout = true }
      tile.isPlaceholder = shown.dragging == id
      tile.placeholderColor = tile.isPlaceholder ? shown.placeholderTileColor : nil
    }
    // Each tile has 3 pt of padding around its 38 pt (the 44 pt pitch); the scrolling VStack's −3 cancels the first one's,
    // so the first tile's top is the column's (the visible part's top: `workspaceListViewport`, which tests center on).
    var y: CGFloat = 0
    for (index, id) in order.enumerated() {
      place(id, special: false, y: y, number: shown.numbers && index < 9 ? index + 1 : nil)
      y += Metrics.workspaceTilePitch
    }
    // NewWorkspaceButton: 1 pt above and below its 3 pt padding; there unless the person hid New.
    plus.isHidden = shown.hidesPlus
    if !shown.hidesPlus {
      LayerMotion.set(plus, frame: CGRect(x: Self.tileInset, y: y + 1, width: Metrics.workspaceTileSize, height: Metrics.workspaceTileSize),
                          animation: motion)
      // `hasWorkspaces: !regular.isEmpty`, before the drag projects it; `.pulsing(pulse && sidebarShown)`: only while the
      // sidebar shows.
      plus.show(NewWorkspaceTile.Shown(colors: shown.plusColors, pulse: shown.unprojected.isEmpty,
                                       pulsing: shown.unprojected.isEmpty && shown.sidebarVisible,
                                       highlighted: shown.plusLit, sidebarDragging: shown.sidebarDragging))
    }
    // The scrolling part: from the top to the special tiles (7 pt over the bottom), as tall as its tiles or the room.
    // (The VStack's −3 top and bottom: its last tile's bottom padding is past its end.)
    var contentHeight = plus.isHidden ? max(0, y - 6) : y + 1 + Metrics.workspaceTileSize + 1
    if let afterTiles {
      let size = afterTiles.intrinsicContentSize
      let height = afterTiles.isHidden ? 0 : max(0, size.height)
      // Under the "+"'s whole frame (3 pt past what `contentHeight` counts) and 2 pt: `afterTiles.padding(.top, 2)`.
      afterTiles.frame = CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: contentHeight + 3 + 2, width: max(0, size.width),
                                height: height)
      if height > 0 { contentHeight += 3 + 2 + height }
    }
    // The pinned part: the special tiles, then All workspaces, each in the 44 pt pitch.
    let room = max(0, bounds.height - 7 - CGFloat(shown.special.count + 1) * Metrics.workspaceTilePitch)
    scroll.frame = CGRect(x: 0, y: 0, width: bounds.width, height: room)
    column.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(contentHeight, room))
    var bottom = bounds.height - 7 - Metrics.workspaceTilePitch
    allWorkspaces.frame = CGRect(x: Self.tileInset, y: bottom + 3, width: Metrics.workspaceTileSize, height: Metrics.workspaceTileSize)
    for id in shown.special.reversed() {
      bottom -= Metrics.workspaceTilePitch
      place(id, special: true, y: bottom + 3)
    }
    if needsDropFrameRegistration { scheduleDropFrames() }
  }

  private var dropFramesPending = false
  /// Regular workspace IDs last written to `dropFrames.scrollingWorkspaceIDs`.
  private var reportedScrollingIDs: Set<UUID>?

  /// Avoids posting a `DispatchQueue.main.async` wakeup on every steady-state layout (palette flips, page switches,
  /// sidebar resize) when no drag is live and every visible target is already registered.
  private var needsDropFrameRegistration: Bool {
    guard !isHidden, window != nil else { return false }
    if shown.framesLive || writeAllOnce { return true }
    if reportedViewport == nil { return true }
    if plus.isHidden {
      if reportedPlus != nil { return true }
    } else if reportedPlus == nil {
      return true
    }
    if reportedScrollingIDs != Set(shown.regular) { return true }
    for (id, tile) in tiles where tile.superview != nil && reportedTiles[id] == nil { return true }
    return false
  }

  /// The drop frames go to the drag controller just after this layout, not inside it (`dropFrames` is app state:
  /// reading it to write it would join AppKit's layout tracking).
  private func scheduleDropFrames() {
    guard !dropFramesPending else { return }
    dropFramesPending = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.dropFramesPending = false
      self.registerDropFrames()
    }
  }

  /// What was last handed to the drag controller, each target's frame (window top-left): a target without one hasn't
  /// appeared yet. During a drag a frame is written again only when it moved.
  private var reportedTiles: [UUID: CGRect] = [:]
  private var reportedViewport: CGRect?
  private var reportedPlus: CGRect?
  /// A drag that can use the frames has just started: every frame is written once, moved or not.
  private var writeAllOnce = false

  private func forgetReported() {
    reportedTiles = [:]
    reportedViewport = nil
    reportedPlus = nil
    reportedScrollingIDs = nil
  }

  /// Out of the window (the column's sidebar leaving it for the strip at the top, `RootView.updateSidebarKind`), its
  /// targets go with it: the tiles', the visible part's and the "+"'s it wrote, each only while it's still the one it
  /// wrote (another column or the workspace row may have written its own since), so a page dragged from the strip can't
  /// land on a tile that isn't on screen.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window == nil else { return }
    var frames = app.sidebar.dropFrames
    var changed = false
    for (id, frame) in reportedTiles where frames.workspaces[id] == frame {
      frames.workspaces[id] = nil
      frames.scrollingWorkspaceIDs.remove(id)
      changed = true
    }
    if let viewport = reportedViewport, frames.workspaceListViewport == viewport {
      frames.workspaceListViewport = nil
      changed = true
    }
    if frames.newWorkspaceButtonOwner == plusOwner {
      frames.unregisterNewWorkspaceButton(owner: plusOwner)
      changed = true
    }
    forgetReported()
    if changed { app.sidebar.dropFrames = frames }
  }

  /// The drag controller's targets: each tile's frame, the "+" tile's, the column's visible part, in the window's
  /// top-left coordinates. Each is written as it appears; after that only while `SidebarUIState.dropFramesLive` (a
  /// drag, or `DEW_DROP_FRAMES_ALWAYS=1`) when it moved, and once as the drag starts (counted in
  /// `SidebarDropFrameClosures.runs`). Outside a drag a scroll or layout writes nothing for a target already there.
  private func registerDropFrames() {
    // Hidden (the workspace row on), its tiles are no targets: the row's are (`WorkspaceRowView.registerDropFrames`).
    guard !isHidden, let window, let content = window.contentView else { forgetReported(); return }
    func global(_ view: NSView, _ rect: CGRect) -> CGRect {
      let r = view.convert(rect, to: nil)
      return CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
    }
    let live = app.sidebar.dropFramesLive
    let all = writeAllOnce && live
    writeAllOnce = false
    var frames = app.sidebar.dropFrames
    var changed = false
    var runs = 0
    for (id, tile) in tiles where tile.superview != nil {
      let last = reportedTiles[id]
      guard live || last == nil else { continue }
      let frame = global(tile, tile.bounds)
      guard last == nil || all || frame != last else { continue }
      if last != nil { runs += 1 }
      reportedTiles[id] = frame
      frames.workspaces[id] = frame
      changed = true
    }
    let scrolling = Set(shown.regular)
    reportedScrollingIDs = scrolling
    if frames.scrollingWorkspaceIDs != scrolling {
      frames.scrollingWorkspaceIDs = scrolling
      changed = true
    }
    if live || reportedViewport == nil {
      let viewport = global(scroll, scroll.bounds)
      if reportedViewport == nil || all || viewport != reportedViewport {
        if reportedViewport != nil { runs += 1 }
        reportedViewport = viewport
        frames.workspaceListViewport = viewport
        changed = true
      }
    }
    // The column's "+" scrolls with its tiles; hidden, it lets go of the target only while it's its own.
    if plus.isHidden {
      reportedPlus = nil
      if frames.newWorkspaceButtonOwner == plusOwner {
        frames.unregisterNewWorkspaceButton(owner: plusOwner)
        changed = true
      }
    } else if live || reportedPlus == nil {
      let plusFrame = global(plus, plus.bounds)
      if reportedPlus == nil || all || plusFrame != reportedPlus || frames.newWorkspaceButtonOwner != plusOwner {
        if reportedPlus != nil { runs += 1 }
        reportedPlus = plusFrame
        frames.registerNewWorkspaceButton(plusFrame, pinned: false, owner: plusOwner)
        changed = true
      }
    }
    if runs > 0 { SidebarDropFrameClosures.runs &+= runs }
    if changed { app.sidebar.dropFrames = frames }
  }

  /// The scrolled column of tiles and the "+": read top to bottom (the tiles, then "New workspace"; the "+", added
  /// first, was read first in an accessibility dump).
  final class Column: NSView {
    override var isFlipped: Bool { true }

    override func accessibilityChildren() -> [Any]? {
      AccessibilityFixes.ordered(super.accessibilityChildren() ?? []) { [self] child in
        guard let view = AccessibilityFixes.view(of: child) else { return Int.max }
        return Int(view.convert(view.bounds, to: self).minY.rounded())
      }
    }
  }

  /// One workspace's tile.
  final class Tile: NSView {
    /// Enabled to an assistive app (`NSView`'s own answer reads as dimmed); it's never disabled.
    override func isAccessibilityEnabled() -> Bool { true }
    private let app: AppState
    let workspace: Workspace
    private let fill = StillLayer()
    /// Open in another window, pressed into the glass (`PressedInGlass`, as on the row's tile).
    private let glass = PressedInGlass()
    private let icon = StillLayer()
    private var hovering = false
    private var tracking: NSTrackingArea?
    /// The pointer came onto (true) or off it: in the column, the column reads the hover again from where the pointer is
    /// and sets it here (`setHover`). With none (the switcher's tiles) the tile sets its own.
    var pointerCrossed: ((Bool) -> Void)?
    /// It let go of its hover itself (hidden, out of its window): the column's hover lets go of it too.
    var hoverDropped: (() -> Void)?
    private var observation: StateObservation?
    private let badge = NumberBadge()
    /// Junk drawer's and the Agents hub's tips point at their tiles (`.quickButton` on Junk drawer, `.agentsHubButton`):
    /// the tile itself carries the tour's tag, so a spot the tile's size carries this one.
    private let hintSpot = HintAnchorSpot()
    /// ⌘ held: the number ⌘ and it takes (1…9).
    var number: Int?
    /// This tile is being dragged: its place an empty tile in the selection's color at 40 %.
    var isPlaceholder = false {
      didSet {
        guard isPlaceholder != oldValue else { return }
        // `WorkspaceColumn.layout()` updates `isPlaceholder`; defer observation refresh outside layout (`layout()`
        // reads only stored values).
        localObserveLater.startSoon { [weak self] in
          guard let self else { return }
          self.refreshForLocalState()
          self.needsLayout = true
        }
        needsLayout = true
      }
    }
    var placeholderColor: NSColor?
    private let localObserveLater = ObserveLater()
    /// Made since the column last laid out (it fades in at its place).
    var isNew = false
    private var mouseDownPoint: CGPoint?
    /// The top-right corner's badge (an incognito workspace's hat and glasses), its glow, the
    /// unread dot, and the icon's box (scaled with the badge's hover).
    private let iconBox = StillLayer()
    private let corner = StillLayer()
    private let cornerGlow = StillLayer()
    private let cornerHalo = StillLayer()
    private let dot = StillLayer()
    /// The Agents tile's ✋ (`AgentsNeedYouBadge`), over its corner while an agent waits on the person.
    private let hand = StillLayer()
    /// Dew's own workspaces' glyph (`SpecialWorkspaceGlyph`), in the icon's layer in place of its picture (made on first use).
    private var springGlyph: SpringGlyph?
    /// Short hover-intent wait before opening the tile's spring glyph or morphing its incognito corner badge.
    private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
    private var wasLit: Bool?
    private var wasBadgeHovered: Bool?
    /// The icon as last drawn, and what it was drawn from: a layout for anything else (selection, hover, ⌘'s number, a
    /// drag) keeps it. Drawn on every layout it was most of the tiles' first layout (a launch read: 21 tiles,
    /// 11.3 ms, an emoji or symbol rendered each time).
    private var drawnIcon: (key: IconKey, drawn: WorkspaceIconImage.Drawn)?

    private struct IconKey: Equatable {
      var icon: WorkspaceIcon
      var grayed: Bool
      var accent: NSColor?
      var appearance: NSAppearance.Name
      var scale: CGFloat
      /// The loaded image or site icon, once it has loaded (its fallback glyph until then): held, so another image can't
      /// come back at its address.
      var image: NSImage?

      static func == (a: IconKey, b: IconKey) -> Bool {
        a.icon == b.icon && a.grayed == b.grayed && a.accent == b.accent && a.appearance == b.appearance
          && a.scale == b.scale && a.image === b.image
      }
    }

    private var tip: ToolTip?
    private var labelWatch: StateObservation?

    /// What the tile shows (WorkspaceTileButton's and WorkspaceTileView's inputs), read in its observation: `layout()`
    /// reads only this.
    struct Shown: Equatable {
      var selected = false
      var dropTarget = false
      var sidebarDragging = false
      var showBadge = false
      /// An agent waits on the person (`Workspace.agentsNeedYou`): the ✋ in place of the unread dot.
      var agentsNeedYou = false
      var isPrivate = false
      var incognitoIcon = false
      /// `Workspace.isGrayedOut` while no agent waits on the person: Quick while it's empty, Agents while idle (its icon
      /// without color, at 45 %, 70 % shown or hovered).
      var grayedOut = false
      var workspaceIcon: WorkspaceIcon?
      /// Dew's own workspaces' glyph (`SpecialWorkspaceGlyph.glyph(for:)`, read here so a switch of `DewQuickGlyph` or
      /// `DewAgentsGlyph` draws again), and its ink (`specialWorkspaceGlyphLook`).
      var glyph: SpecialWorkspaceGlyph?
      var glyphInk = NSColor.clear
      /// The loaded image or site icon, once it has loaded.
      var loaded: NSImage?
      var elsewhere = false
      /// The selected tile's color.
      var tile = NSColor.clear
      /// A page's drop target's and a drag's place: Magic's plain glass is the selected tile's only, these keep the accent
      /// (WorkspaceViews.swift's `backgroundColor`).
      var dropTile = NSColor.clear
      var frameHighlight = NSColor.clear
      var accent = NSColor.clear
      var background = NSColor.clear

      init() {}

      @MainActor init(_ tile: Tile) {
        let app = tile.app, workspace = tile.workspace
        selected = workspace === app.currentWorkspace
        dropTarget = workspace.liveState.isTabDropTarget
        sidebarDragging = app.sidebar.isDragging
        showBadge = workspace.showBadge
        agentsNeedYou = workspace.agentsNeedYou
        isPrivate = workspace.isPrivate
        incognitoIcon = Workspace.isIncognitoIcon(workspace.icon)
        // Agents waiting on the person is lit, not grayed.
        grayedOut = workspace.isGrayedOut && !workspace.agentsNeedYou
        glyph = SpecialWorkspaceGlyph.glyph(for: workspace)
        glyphInk = glyph != nil ? SpecialWorkspaceGlyph.ink(for: workspace, accent: app.palette.accent) : .clear
        let icon: WorkspaceIcon = workspace.workspaceIcon
        workspaceIcon = icon
        loaded = WorkspaceIconImage.loadedImage(icon)
        elsewhere = app.isShownInAnotherWindow(workspace)
        // Subscribe only to palette colors this tile actually draws, so Magic palette flips never wake idle tiles.
        let needsTile = selected || dropTarget || tile.isPlaceholder
        let needsHighlight = tile.hovering && !sidebarDragging && !needsTile
        let hasCornerBadge = isPrivate && !incognitoIcon
        let needsAccent = showBadge || agentsNeedYou || hasCornerBadge
        let needsBackground = agentsNeedYou || hasCornerBadge
        let palette = app.palette
        if needsTile {
          // Magic's plain glass is the selected tile's only: a page's drop target and a drag's place keep the accent.
          let neutral = palette.neutralSelection?.tile
          if selected {
            self.tile = neutral ?? palette.accentTileSelection
          } else {
            dropTile = (palette.plainGlassSelection ? nil : neutral) ?? palette.accentTileSelection
          }
        }
        if needsHighlight { frameHighlight = palette.frameHighlight }
        if needsAccent { accent = palette.accent }
        if needsBackground { background = palette.background }
      }
    }

    private var shown = Shown()

    private func startObservations() {
      labelWatch?.cancel()
      labelWatch = StateObservation(value: { [weak self] in self?.workspace.displayTitle ?? "" }, onChange: { [weak self] title, _ in
        self?.setAccessibilityLabel(title)
      })
      observation?.cancel()
      observation = StateObservation(value: { [weak self] in self.map { Shown($0) } ?? Shown() }, onChange: { [weak self] next, _ in
        guard let self else { return }
        self.shown = next
        self.needsLayout = true
      })
    }

    private func refreshForLocalState() {
      let next = Shown(self)
      if next != shown { shown = next }
      observation?.cancel()
      observation = StateObservation(value: { [weak self] in self.map { Shown($0) } ?? Shown() }, onChange: { [weak self] next, _ in
        guard let self else { return }
        self.shown = next
        self.needsLayout = true
      })
    }

    init(app: AppState, workspace: Workspace) {
      let launchTally = LaunchTally.begin()
      defer { LaunchTally.end("workspaceTile.init", launchTally) }
      self.app = app
      self.workspace = workspace
      super.init(frame: .zero)
      wantsLayer = true
      hoverIntent.onChange = { [weak self] _ in self?.needsLayout = true }
      // `.dewToolTip([tooltip], side: .trailing)`.
      tip = ToolTip(on: self, app: app, side: .trailing) { [weak self] in
        guard let self else { return [] }
        // Quick's is Q's (`WorkspaceTileButton.tooltip`).
        if self.workspace.isQuick { return [DewToolTip(self.workspace.displayTitle, shortcut: self.app.keycaps(.goToQuick))] }
        return [DewToolTip(self.workspace.displayTitle, shortcut: self.number.map { self.app.keycaps(.goToWorkspace($0 - 1)) } ?? [])]
      }
      fill.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "opacity": NSNull()]
      layer?.addSublayer(fill)
      layer?.insertSublayer(glass, above: fill)
      icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
      iconBox.actions = ["bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(iconBox)
      iconBox.addSublayer(icon)
      for l in [cornerHalo, cornerGlow, corner] {
        l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        iconBox.addSublayer(l)
      }
      dot.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "backgroundColor": NSNull(), "hidden": NSNull()]
      dot.cornerRadius = 4
      dot.shadowRadius = 2
      dot.shadowOpacity = 1
      layer?.addSublayer(dot)
      dot.shadowOffset = Shadow.offset(down: 1, dx: -1, for: dot)
      hand.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull()]
      hand.isHidden = true
      layer?.addSublayer(hand)
      addSubview(badge)
      if let id = HintAnchorID.specialButton(of: workspace) {
        addSubview(hintSpot, positioned: .below, relativeTo: nil)
        HintAnchors.tag(hintSpot, id)
      }
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityLabel(workspace.displayTitle)
      // On the tile, the clickable element a client outside the app finds and presses; the ⌘ switcher's copy has none
      // (`isSidebarTile`).
      setAccessibilityIdentifier("workspaceTile.\(workspace.id.uuidString)")
      shown = Shown(self)
      startObservations()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// Another display's scale: the pressed-in glass's picture (and the icon) drawn again for its pixels; layout's
    /// `glass.update` redraws only when the scale changed.
    override func viewDidChangeBackingProperties() {
      super.viewDidChangeBackingProperties()
      needsLayout = true
    }

    override func layout() {
      let launchTally = LaunchTally.begin()
      defer { LaunchTally.end("workspaceTile.layout", launchTally) }
      super.layout()
      if hintSpot.superview != nil { hintSpot.frame = bounds }
      let appearance = effectiveAppearance
      let shown = self.shown
      let selected = shown.selected
      let dropTarget = shown.dropTarget
      let hovered = hovering && !shown.sidebarDragging
      hoverIntent.setHovering(hovered && window != nil && !isHiddenOrHasHiddenAncestor)
      let hoverSettled = hoverIntent.isActive && hovered
      let color = isPlaceholder ? (placeholderColor ?? shown.dropTile) : (selected ? shown.tile : dropTarget ? shown.dropTile : shown.frameHighlight)
      Shapes.fill(fill, bounds, radius: 10)
      fill.backgroundColor = (isPlaceholder ? color.opacity(0.4) : color).cgColor(in: appearance)
      fill.opacity = selected || dropTarget || hovered || isPlaceholder ? 1 : 0
      // An unread workspace's tile glows in the accent (50 %, r4).
      fill.shadowColor = shown.accent.cgColor(in: appearance)
      fill.shadowOpacity = shown.showBadge ? 0.5 : 0
      fill.shadowRadius = 4
      fill.shadowOffset = .zero
      iconBox.opacity = isPlaceholder ? 0 : 1
      badge.alphaValue = isPlaceholder ? 0 : 1
      // The unread dot, 2 pt out of the top-right corner (8 pt, the accent, a soft shadow).
      dot.isHidden = !(shown.showBadge && !selected) || isPlaceholder || shown.agentsNeedYou
      dot.frame = CGRect(x: bounds.maxX - 8 + 2, y: -2, width: 8, height: 8)
      // An agent waits on the person: a ✋ badge, seen from any workspace, drawn apart from the gray: full strength on a
      // grayed tile too; the hand in the accent ringed in the bar's color, 4 pt out of the top-right corner
      // (`.padding([.top, .trailing], -4)`).
      hand.isHidden = true
      if shown.agentsNeedYou, !isPlaceholder,
         let badge = AgentsNeedYouBadge.image(accent: shown.accent, ring: shown.background, appearance: appearance,
                                                  scale: window?.backingScaleFactor ?? 2) {
        hand.isHidden = false
        hand.contents = badge.image
        hand.contentsScale = window?.backingScaleFactor ?? 2
        hand.frame = CGRect(x: bounds.maxX + 4 - (badge.size.width - 3) - 1.5, y: -4 - 1.5, width: badge.size.width, height: badge.size.height)
      }
      dot.backgroundColor = shown.accent.cgColor(in: appearance)
      dot.shadowColor = NSColor.secondaryLabelColor.opacity(0.5).cgColor(in: appearance)
      // The icon (SidebarIconView: 18 pt medium, in a 24 pt box, glyphs at their
      // own size, wider than 38 pt fitted, images r5), centered on the tile.
      let grayed = shown.grayedOut
      let iconShown: WorkspaceIcon = shown.workspaceIcon ?? .symbolOrEmoji("plus")
      let loaded = shown.loaded
      let scale = window?.backingScaleFactor ?? 2
      let key = IconKey(icon: iconShown, grayed: grayed, accent: nil, appearance: appearance.name, scale: scale,
                        image: loaded)
      let drawn: WorkspaceIconImage.Drawn?
      if let glyph = shown.glyph {
        // Dew's own workspaces draw their glyph like the All workspaces box (`SpringGlyph(size: 22)`):
        // quiet at rest, and on hover its parts spring out; in its ink (`specialWorkspaceGlyphLook`), grayed as the
        // picture is. In the icon's layer, so the icon's sink, shrink and gray move it too.
        drawn = nil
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
        // 22 pt, centered on the tile (bounds and position: the icon may be scaled by its sink or shrink).
        icon.bounds = CGRect(x: 0, y: 0, width: 22, height: 22)
        icon.position = CGPoint(x: bounds.midX, y: bounds.midY)
        spring.show(glyph, open: hoverSettled, frame: icon.bounds, color: shown.glyphInk, appearance: appearance, scale: scale, host: self)
      } else if let last = drawnIcon, last.key == key {
        drawn = last.drawn
      } else {
        // A failed draw isn't kept: the next layout tries again, as every layout did.
        // Always there and empty (Quick): grayed out (`.saturation(0)`, baked into the picture).
        drawn = WorkspaceIconImage.draw(iconShown, loaded: loaded, color: nil, fontSize: 18, weight: .medium,
                                       box: 24, imageCornerRadius: 5, maxGlyphWidth: 38, appearance: appearance, scale: scale)
          .map { grayed ? WorkspaceIconImage.grayed($0, light: !ColorMath.isDark(appearance)) : $0 }
        if let drawn {
          drawnIcon = (key, drawn)
          drawn.apply(to: icon)
          icon.contentsScale = scale
        }
      }
      if shown.glyph == nil, let springGlyph {
        springGlyph.stop()
        springGlyph.layer.isHidden = true
      }
      // On whole pixels (a glyph a pixel off and blurred, an emoji a pixel high).
      if let drawn { icon.frame = Pixel.origin(drawn.frame.offsetBy(dx: (bounds.width - 24) / 2, dy: (bounds.height - 24) / 2), scale: scale) }
      layoutCorner(selected: selected, hovered: hovered, settled: hoverSettled, appearance: appearance)
      badge.isHidden = number == nil
      if let number { badge.show(number, inCornerOf: bounds) }
    }

    private enum CornerBadge { case incognito }

    /// `WorkspaceTileView.cornerBadge`: the hat and glasses on an incognito workspace (none when its icon is them).
    /// Quick has none: it's one inbox, its icon the bolt.
    private var cornerBadge: CornerBadge? {
      shown.isPrivate && !shown.incognitoIcon ? .incognito : nil
    }

    /// The badge 2 pt in from the icon box's top-right corner (12 pt box; the bolt 8 pt, the hat 9), primary at 50 % (all
    /// of it picked; the accent hovered), on a ring of the background; hovered it grows to 1.25 from its corner as the
    /// icon shrinks to 0.8 from its bottom-left; the bolt glows in the accent picked (80 % r2, 30 % r5) or hovered (40 %
    /// r2). Open in another window, the icon sinks (0.92, half a point down). All on slowSmooth.
    private func layoutCorner(selected: Bool, hovered: Bool, settled: Bool, appearance: NSAppearance) {
      let scale = window?.backingScaleFactor ?? 2
      iconBox.bounds = bounds
      iconBox.position = CGPoint(x: bounds.midX, y: bounds.midY)
      let badge = cornerBadge
      let elsewhere = !selected && shown.elsewhere
      glass.isHidden = !elsewhere
      if elsewhere { glass.update(rect: bounds, cornerRadius: 10, dark: ColorMath.isDark(appearance)) }
      for l in [corner, cornerGlow, cornerHalo] { l.isHidden = badge == nil }
      let lit = hovered || selected
      let litMotion = wasLit == nil || wasLit == lit ? nil : AnimationPolicy.app(.slowSmooth)
      wasLit = lit
      let badgeHovered = badge != nil && settled
      let badgeMotion = wasBadgeHovered == nil || wasBadgeHovered == badgeHovered ? nil : AnimationPolicy.app(.slowSmooth)
      wasBadgeHovered = badgeHovered
      // Grayed out (Quick, empty): 45 %, a little less (70 %) while shown or hovered (60 / 80 % light), on the same slowSmooth.
      let grayedOpacity = WorkspaceIconImage.grayedOpacity(emphasized: lit, light: !ColorMath.isDark(appearance))
      LayerMotion.set(icon, "opacity", to: shown.grayedOut ? grayedOpacity : 1, animation: litMotion)
      // The icon: shrunk toward its bottom-left while the badge grows, sunk while another window shows the workspace.
      let iconScale: CGFloat = (badgeHovered ? 0.8 : 1) * (elsewhere ? 0.92 : 1)
      let pivot = CGPoint(x: badgeHovered ? 0 : bounds.midX, y: badgeHovered ? bounds.height : bounds.midY)
      var t = CATransform3DMakeTranslation(pivot.x - bounds.midX, pivot.y - bounds.midY + (elsewhere ? 0.5 : 0), 0)
      t = CATransform3DScale(t, iconScale, iconScale, 1)
      t = CATransform3DTranslate(t, -(pivot.x - bounds.midX), -(pivot.y - bounds.midY), 0)
      LayerMotion.replace(icon, "transform", to: NSValue(caTransform3D: t), animation: badgeMotion)
      guard let badge else { return }
      let ink: NSColor = badgeHovered && !selected ? shown.accent : NSColor.labelColor.opacity(selected ? 1 : 0.5)
      let drawn: SymbolImages.Rendered?
      switch badge {
      case .incognito:
        drawn = SymbolImages.image(DewSymbol.incognito.rawValue, imageHeight: 9, color: ink, appearance: appearance, scale: scale)
      }
      let box = CGRect(x: bounds.maxX - 2 - 12, y: 2, width: 12, height: 12)
      // Centered in the box on whole pixels (the transforms below turn about its position, so it's set as one).
      let size = drawn?.size ?? .zero
      let origin = drawn?.origin(centeredIn: box, scale: scale) ?? CGPoint(x: box.midX, y: box.midY)
      for l in [corner, cornerGlow, cornerHalo] {
        l.contents = drawn?.image
        l.contentsScale = scale
        l.bounds = CGRect(origin: .zero, size: size)
        l.position = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
      }
      corner.shadowColor = shown.background.cgColor(in: appearance)
      corner.shadowOpacity = 1
      corner.shadowRadius = 1
      corner.shadowOffset = .zero
      let glows = false   // only the bolt glowed
      let badgeLit = badgeHovered || selected
      for (l, radius, amount) in [(cornerGlow, CGFloat(2), glows ? (selected ? 0.8 : badgeHovered ? 0.4 : 0) : 0),
                                  (cornerHalo, CGFloat(5), glows && badgeLit ? 0.3 : 0)] {
        l.shadowColor = shown.accent.cgColor(in: appearance)
        l.shadowRadius = radius
        l.shadowOffset = .zero
        LayerMotion.set(l, "shadowOpacity", to: CGFloat(amount), animation: badgeMotion)
      }
      let s: CGFloat = badgeHovered ? 1.25 : 1
      let alpha: CGFloat = badgeLit ? 1 : 0.5
      for l in [corner, cornerGlow, cornerHalo] {
        // About the badge box's top-right corner.
        let dx = box.maxX - box.midX, dy = box.minY - box.midY
        var m = CATransform3DMakeTranslation(dx, dy, 0)
        m = CATransform3DScale(m, s, s, 1)
        m = CATransform3DTranslate(m, -dx, -dy, 0)
        LayerMotion.replace(l, "transform", to: NSValue(caTransform3D: m), animation: badgeMotion)
        LayerMotion.set(l, "opacity", to: alpha, animation: badgeMotion)
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look (in the column, the column's hover, read from the pointer)
    override func mouseEntered(with event: NSEvent) {
      if let pointerCrossed { pointerCrossed(true) } else { setHover(true) }
    }

    /// Hovered or not: its look, and the hover-intent wait for its glyph and corner badge (from its own enter and exit,
    /// or the column's hover).
    func setHover(_ on: Bool) {
      hovering = on
      hoverIntent.setHovering(on && !shown.sidebarDragging && window != nil && !isHiddenOrHasHiddenAncestor)
      refreshForLocalState()
      needsLayout = true
    }

    override func viewDidHide() {
      super.viewDidHide()
      hovering = false
      hoverIntent.reset()
      hoverDropped?()
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window == nil {
        hovering = false
        hoverIntent.reset()
        hoverDropped?()
      }
    }

    /// Not hovered any more (its column hid under the pointer: a hidden view's area gets no exit).
    func resetHover() {
      guard hovering else { return }
      hovering = false
      hoverIntent.setHovering(false)
      hoverDropped?()
      // May run inside `WorkspaceSwitcherHUD.layout()`, which reads only stored values: defer observation refresh
      // outside layout.
      localObserveLater.startSoon { [weak self] in
        self?.refreshForLocalState()
      }
      needsLayout = true
    }

    // Pointer action: none — the hover look (in the column, the column's hover, read from the pointer)
    override func mouseExited(with event: NSEvent) {
      if let pointerCrossed { pointerCrossed(false) } else { setHover(false) }
    }

    private let press = PressBounce.workspace
    /// The click that makes the window key also presses the tile, as a system button does since macOS 15
    /// (`allowsWindowActivationEvents`): with a workspace's settings open (their popover holds the keyboard), a click
    /// on another tile closes them and switches there (UISidebarCreateMenuTests' last step). Not taken, the press only
    /// made the window key and nothing switched. As the page rows': that press clicks but never starts a drag.
    private var activatingPress: Int?  // the activating press's event number
    private var dragBlocked = false
    /// This press picked the tile up: its release is the drop, not a click (a release over the tile went to the dragged
    /// workspace: a tile picked up and put back switched there).
    private var pickedUp = false
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
      activatingPress = ActivatingPress.isActivating(in: window) ? event?.eventNumber : nil
      return true
    }
    // Pointer action: workspace-drag
    override func mouseDown(with event: NSEvent) {
      mouseDownPoint = convert(event.locationInWindow, from: nil)
      pickedUp = false
      dragBlocked = activatingPress != nil && activatingPress == event.eventNumber  // only that press
      activatingPress = nil
      press.down(self)
    }
    /// 10 pt from where it went down, the tile is picked up (not a special workspace's).
    // Pointer action: workspace-drag
    override func mouseDragged(with event: NSEvent) {
      press.dragged(event, in: self)
      guard !dragBlocked, isSidebarTile, let start = mouseDownPoint, !workspace.isSpecial, !app.sidebar.isDragging else { return }
      let at = convert(event.locationInWindow, from: nil)
      if hypot(at.x - start.x, at.y - start.y) >= 10 {
        mouseDownPoint = nil
        pickedUp = true
        press.up(self)
        realignFramesForPickUp()
        app.dragController.beginWorkspaceDrag(workspace)
      }
    }
    /// Picked up with the frames not followed (no drag was on): they show the column as it was before any scroll since.
    /// The drag's first event is tracked at once (`DragController.beginWorkspaceDrag`), before the column writes them
    /// again, so this tile's real place moves the scrolling ones by that scroll first
    /// (`SidebarDropFrames.realignScrolling`). The place is the tile's own frame (the press's bounce is a layer
    /// transform, not in it).
    private func realignFramesForPickUp() {
      guard !app.sidebar.dropFramesLive, superview is Column, let window, let content = window.contentView else { return }
      let r = convert(bounds, to: nil)
      app.sidebar.dropFrames.realignScrolling(pickedUp: workspace.id, actualMinY: content.bounds.height - r.maxY)
    }
    // Pointer action: workspace-drag
    override func mouseUp(with event: NSEvent) {
      press.up(self)
      mouseDownPoint = nil
      let wasPickedUp = pickedUp
      pickedUp = false
      guard !wasPickedUp, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      // Quick's is Q (`AppState.pickWorkspace`).
      app.pickWorkspace(workspace)
    }
    /// VoiceOver's press, or a client's, goes to the workspace (the sidebar's tile and the switcher's).
    override func accessibilityPerformPress() -> Bool {
      app.pickWorkspace(workspace)
      return true
    }
    /// VoiceOver's "show menu": the sidebar tile's workspace menu; the switcher's has none.
    override func accessibilityPerformShowMenu() -> Bool { isSidebarTile && AccessibilityFixes.showContextMenu(of: self) }
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
      selector == #selector(accessibilityPerformShowMenu) ? isSidebarTile : super.isAccessibilitySelectorAllowed(selector)
    }

    override func resetCursorRects() {
      super.resetCursorRects()
      addCursorRect(bounds, cursor: .pointingHand)
    }

    // Pointer action: workspace-menu
    override func menu(for event: NSEvent) -> NSMenu? {
      isSidebarTile ? Menus.menu(WorkspaceMenu.items(for: workspace, app: app)) : nil
    }
    /// The sidebar's tile (dragged to reorder, with its workspace menu); false: the workspace switcher's, which only goes
    /// to its workspace (`WorkspaceSwitcherHUD`'s plain button).
    var isSidebarTile = true {
      didSet {
        guard isSidebarTile != oldValue else { return }
        setAccessibilityIdentifier(isSidebarTile ? "workspaceTile.\(workspace.id.uuidString)" : nil)
      }
    }
  }
}

/// The "+" tile (Rows/WorkspaceViews.swift's `WorkspaceCreateButtonView`).
@MainActor
final class NewWorkspaceTile: NSView {
  /// Enabled to an assistive app (`NSView`'s own answer reads as dimmed); it's never disabled.
  override func isAccessibilityEnabled() -> Bool { true }
  var action: (() -> Void)?
  /// Called as the pointer first comes onto it (a tooltip made on first hover), then dropped.
  var onFirstHover: ((NSEvent) -> Void)?
  /// Called when pointer hover toggles so `WorkspaceColumn` only subscribes to palette colors while needed.
  var onHoverChanged: ((Bool) -> Void)?
  var isHovering: Bool { hovering }
  /// The pointer came onto or off it: in the workspace column, the column reads the hover again from where the pointer
  /// is and sets it here (`setHover`). With none it sets its own.
  var pointerCrossed: (() -> Void)?

  /// The palette's colors it draws in.
  struct Colors: Equatable {
    var frameHighlight = NSColor.clear
    var accentComplement = NSColor.clear
    init() {}
    @MainActor init(_ palette: Palette) {
      frameHighlight = palette.frameHighlight
      accentComplement = palette.accentComplement
    }
  }

  /// What it shows, handed in by its column (which keeps it from its observation): `layout()` reads only this.
  struct Shown: Equatable {
    var colors = Colors()
    /// No workspace yet: "Create your first workspace", the chip at half and the accent "+".
    var pulse = false
    /// `.pulsing(pulse && sidebarShown)`.
    var pulsing = false
    /// `isHighlighted`: a dragged page over it.
    var highlighted = false
    /// `app.sidebar.isDragging`: hovering doesn't light it then.
    var sidebarDragging = false
  }

  private var shown = Shown()

  func show(_ shown: Shown) {
    guard shown != self.shown else { return }
    self.shown = shown
    pulsing = shown.pulsing
    needsLayout = true
  }

  /// WorkspaceCreateButtonView's `.pulsing(pulse && sidebarShown)` (regular): the chip and the "+" together swing
  /// between 1 and 1.1× once a second about their center.
  private var pulsing = false { didSet { if pulsing != oldValue { Pulse.set(pulsing, on: content) } } }
  /// The chip and the glyph, the layer the pulse scales.
  private let content = StillLayer()
  private let chip = StillLayer()
  private let glyph = StillLayer()
  private var hovering = false
  private var tracking: NSTrackingArea?

  override init(frame: NSRect) {
    super.init(frame: frame)
    ViewAnchors.anchor(self, "sidebar.newWorkspace")  // the new workspace button's anchor
    wantsLayer = true
    chip.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "opacity": NSNull()]
    layer?.addSublayer(content)
    content.addSublayer(chip)
    content.addSublayer(glyph)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityIdentifier("workspace.create")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var shownLabel: String?

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("workspaceTile.plusLayout", launchTally) }
    super.layout()
    let appearance = effectiveAppearance
    let shown = self.shown
    let label = shown.pulse ? "Create your first workspace" : "New workspace"
    if label != shownLabel { shownLabel = label; setAccessibilityLabel(label) }
    if content.frame != bounds {
      content.frame = bounds
      if pulsing { Pulse.set(true, on: content) }  // about the new center
    }
    // `showHover`: hovered while nothing is dragged, or a dragged page over it.
    let showHover = (hovering && !shown.sidebarDragging) || shown.highlighted
    Shapes.fill(chip, bounds, radius: 10)
    chip.backgroundColor = shown.colors.frameHighlight.cgColor(in: appearance)
    chip.opacity = showHover ? 1 : (shown.pulse ? 0.5 : 0)
    // The secondary label's ink at its own alpha, times 0.5. A palette color's alpha is applied twice in a symbol's
    // picture (the ＋ had half the ink it should), so the glyph is drawn opaque and the secondary label's
    // alpha goes on the layer's opacity.
    var inkAlpha: CGFloat = 1
    var color: NSColor = shown.colors.accentComplement
    if !shown.pulse {
      var resolved = NSColor.secondaryLabelColor
      appearance.performAsCurrentDrawingAppearance { resolved = NSColor.secondaryLabelColor.usingColorSpace(.extendedSRGB) ?? .secondaryLabelColor }
      inkAlpha = resolved.alphaComponent
      color = resolved.withAlphaComponent(1)
    }
    let scale = window?.backingScaleFactor ?? 2
    // `.title` small: 18 pt at medium scale (`SymbolImages`, drawn at the window's scale). AppKit's 22 pt small image
    // drawn through `layerContents` came out soft at 1x and 2x (before/after sweep, 2026-11-30).
    if let symbol = SymbolImages.image("plus", pointSize: 18, weight: shown.pulse ? .semibold : .medium, color: color,
                                      appearance: appearance, scale: scale) {
      symbol.apply(to: glyph)
      // On whole pixels (at a half pixel it was blurred over two), at the bitmap's own pixel size.
      let pixels = CGSize(width: (symbol.size.width * scale).rounded(.up) / scale, height: (symbol.size.height * scale).rounded(.up) / scale)
      glyph.frame = Pixel.centered(pixels, on: CGPoint(x: bounds.midX, y: bounds.midY), scale: scale)
      glyph.opacity = Float(inkAlpha) * (showHover || shown.pulse ? 1 : 0.5)
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look (in the workspace column, the column's hover, read from the pointer)
  override func mouseEntered(with event: NSEvent) {
    if let pointerCrossed { pointerCrossed() } else { setHover(true) }
    if let first = onFirstHover {
      onFirstHover = nil
      first(event)
    }
  }
  // Pointer action: none — the hover look (in the workspace column, the column's hover, read from the pointer)
  override func mouseExited(with event: NSEvent) {
    if let pointerCrossed { pointerCrossed() } else { setHover(false) }
  }

  /// Hovered or not (from its own enter and exit, or the workspace column's hover).
  func setHover(_ on: Bool) {
    hovering = on
    onHoverChanged?(on)
    needsLayout = true
  }
  /// VoiceOver's press runs it.
  override func accessibilityPerformPress() -> Bool {
    guard let action else { return false }
    action()
    return true
  }
  private let press = PressBounce.workspace
  /// It takes the click that makes its window key (`allowsWindowActivationEvents`), as the tiles do.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { press.down(self) }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) { press.dragged(event, in: self) }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    press.up(self)
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }

  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(bounds, cursor: .pointingHand)
  }
}

/// Runs of the workspace column's drop-frame writes on a layout or scroll since launch, one per target that moved (perf
/// harness: none while the column scrolls with no drag on, `SidebarUIState.dropFramesLive`). `UISidebarDropFramesTests`
/// reads it.
enum SidebarDropFrameClosures {
  @MainActor static var runs = 0
}
