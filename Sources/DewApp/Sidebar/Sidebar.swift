import AppKit
import DewCore

/// The sidebar, in AppKit: docked on the frame, its column 8 pt in from the window's left edge; the workspace column
/// (44 pt + 8), then the page column: the workspace's title, its actions row, and the page list, 8 pt off the column's
/// right and bottom edges. The list is `TabListController` and `TabListContainerView`, made as `TabListTable` makes
/// them, with the app's rows. Hidden, it slides past the window's left edge on the shell's animation.
///
/// Floating (`sidebarPanel`), it's a panel over the page: the frame's glass in the window's corner style with a 1 pt
/// primary 5 % outline and its shadow outside it only, the column inside it below the panel's header. Hidden, it keeps
/// the placement it had on screen (a docked column slides out as the column), and sits past the window's left edge, its
/// shadow too; a placement change while hidden doesn't animate.
///
/// Built so far: the docked column and the floating panel, the workspace column's tiles, the favorites, the workspace's
/// title and actions row, the page list, the floating panel's header, the player card, the update card and the crash
/// note. The page column lists the current workspace.
@MainActor
final class Sidebar: NSView {
  weak var addressBar: TitlePill? { didSet { needsLayout = true } }

  /// Its controls are in the accessibility tree only while it shows (`place`).
  private var accessibilityShown = false
  override func isAccessibilityElement() -> Bool { false }
  /// The page list with them, as VoiceOver has it once built (a scroll area, its table, the rows
  /// and their cells, in them the page, folder and New Page buttons); the pinned New Page row's and stuck labels'
  /// copies stay out (`AnchoredCopy`).
  override func accessibilityChildren() -> [Any]? {
    guard accessibilityShown else { return [] }
    return super.accessibilityChildren()
  }
  private let app: AppState
  private let controller: TabListController
  private let list: TabListContainerView
  private let workspaceTitle: WorkspaceTitle
  private let workspaceColumn: WorkspaceColumn
  private let actionsRow: WorkspaceActions
  /// The page column's parts as one frame (`TabColumnView`'s `.hintAnchor(.sidebarParts)`): the tour's sidebar step
  /// rings them, top to bottom.
  private let hintParts = HintAnchorSpot()
  private var pinnedObservation: StateObservation?
  private let favorites: Favorites
  private let favoritesTab: FavoritesPill
  private var observation: StateObservation?
  private var cardObservation: StateObservation?
  private var heldObservation: StateObservation?
  private var workspaceID: UUID?
  /// The floating panel's glass and outline, and its shadow on the page.
  private let panelBackground: FloatingPanel
  private let panelShadow = CardShadow(style: .floatingSidebar)
  /// The panel's header: the stoplights, the toggle and Lazy Search.
  let panelHeader: PanelHeader
  private var headerShown: Bool?
  private enum Placement { case docked, floating }
  /// `SidebarContainer`'s placement when last on screen, and whether it was on screen at the last placing.
  private var shownPlacement: Placement?
  private var wasShown = true
  /// Docking in place (`startDocking`): the panel pinned while it shows glides to the docked column, toward these
  /// frames, until `generation`'s landing.
  private struct Docking {
    var panel: CGRect
    var column: CGRect
    var generation: Int

    /// The geometry still docks the shown sidebar where this glide is heading.
    func heads(to geometry: ShellGeometry) -> Bool {
      geometry.input.sidebarVisible && geometry.sidebarPanel == nil && geometry.floatingSidebarPanel == panel
        && geometry.dockedSidebarColumn == column
    }
  }
  private var docking: Docking?
  private var dockingGeneration = 0
  /// A dock in place landed (or a change cut it short): the top bar's own left segment takes over from the panel's
  /// header, in the same commit (`TopBar.releaseHeldSegment`).
  var onDockedInPlace: (() -> Void)?
  /// A dock in place is still gliding (it hasn't landed).
  var isDockingInPlace: Bool { docking != nil }
  /// Where the column is inside this view (below a floating panel's header).
  private var columnRect = CGRect.zero
  /// On the window's right (`ShellGeometry.Input.sidebarOnRight`): mirrored, the workspace tiles on the outer edge.
  private var onRight = false
  /// The player card under the column, and one on its way out.
  private var nowPlaying: NowPlayingCard?
  private var shownCardID: UUID?
  /// "Update ready" under the list while a downloaded update waits for the restart, or the note after a crash before it.
  private var updateCard: NSView?
  private var shownCard: String?
  /// The curve the next layout's moves run on (a card coming, going or growing), nil otherwise.
  private var layoutMotion: Animation?
  /// Dragged narrower than its narrowest (its divider, down to nothing): what doesn't fit is cut at the column's edge on
  /// the page's side (the mask; the left one with the sidebar on the right), kept through the slide away when let go
  /// there, until it's shown again. Only that edge: the favorites reach above the column, which stays as it is.
  private var clipsNarrow = false
  private let narrowMask: CALayer = {
    let mask = CALayer()
    mask.backgroundColor = NSColor.black.cgColor
    return mask
  }()
  /// Room the mask leaves past its other edges (the top, the bottom and the window's).
  private static let narrowMaskOutset: CGFloat = 40
  /// On screen (not hidden past the window's edge).
  var isShownOnScreen: Bool { wasShown }
  /// `.disabled(parked && !shown)`: 0.6 s after it slid away (`.fastSnap`, or `.slowSmooth` with focus mode) its controls
  /// leave the keyboard loop (`Sidebar.isParked(_:)`), and the keyboard focus leaves them.
  private(set) var isParked = false
  private var parkWork: DispatchWorkItem?

  /// Whether `view` is in a sidebar parked past the window's edge (no keyboard focus for it).
  static func isParked(_ view: NSView) -> Bool {
    var next = view.superview
    while let ancestor = next {
      if let sidebar = ancestor as? Sidebar { return sidebar.isParked }
      next = ancestor.superview
    }
    return false
  }

  /// Sliding out: past the edge it's going to, and the slide's turn (a later one, or showing again, makes its end a
  /// no-op).
  private var slidingOut: (to: CGRect, generation: Int)?
  /// Hidden where it shows (`holdInPlace`): its frame in the window, held past the edge as a slide-out holds it.
  private var heldHere = false
  private var slideOutGeneration = 0
  private static let slideKeyPath = "sublayerTransform.translation.x"
  /// With Reduce Motion, the crossfade where it shows in place of the slide (design rule M7).
  private let edgeFade = EdgeFade()

  /// Moves the sidebar to `target`. Sliding out, its frame stays where it shows and what's in it is translated past the
  /// edge on the render server (`sublayerTransform`); the frame goes there once the slide is over. Set past the edge at
  /// once, as the other motions here are, every label in it would draw blank for the whole slide (a view outside the
  /// window draws nothing: its `visibleRect` is empty) while the images kept theirs: closing would leave only icons.
  /// Shown again mid-slide, it comes back from where it shows on the new motion. With Reduce Motion (`fade`), it doesn't
  /// slide: it fades in or out where it shows (`EdgeFade`).
  private func move(to target: CGRect, shown: Bool, animation: Animation?, fade: Animation?) {
    guard let layer else { return LayerMotion.set(self, frame: target, animation: animation) }
    if let fade {
      // A slide still under way (Reduce Motion just turned on) stops where the fade takes over: in place to fade back in,
      // past the edge if it goes on going.
      if shown, slidingOut != nil {
        slidingOut = nil
        LayerMotion.set(layer, Self.slideKeyPath, to: 0, animation: nil)
      } else if slidingOut != nil {
        endSlideOut()
      }
      edgeFade.move(self, to: target, shown: shown, wasShown: wasShown, fade: fade) { [weak self] in self?.reportFrame() }
      return
    }
    // A fade out under way (Reduce Motion just turned off) ends past the edge: the slide in starts from there.
    edgeFade.end(self)
    if !shown, wasShown || slidingOut != nil {
      if let out = slidingOut, out.to == target { return }
      if let animation, AnimationPolicy.app.enabled, target.size == frame.size, target.minY == frame.minY {
        slideOutGeneration &+= 1
        let generation = slideOutGeneration
        slidingOut = (target, generation)
        // Ended when the slide's animation ends, on the layer's own clock (developer mode's Slow motion slows it).
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
          MainActor.assumeIsolated {
            guard let self, self.slidingOut?.generation == generation else { return }
            self.endSlideOut()
          }
        }
        LayerMotion.set(layer, Self.slideKeyPath, to: target.minX - frame.minX, animation: animation)
        CATransaction.commit()
        return
      }
    }
    if slidingOut != nil {
      slidingOut = nil
      LayerMotion.set(layer, Self.slideKeyPath, to: 0, animation: shown ? animation : nil)
    }
    LayerMotion.set(self, frame: target, animation: animation)
  }

  /// Hidden where it shows: the frame in the window and what's in it translated past the edge (`hidden`), as a slide-out
  /// holds it, in one transaction, so nothing of it shows. Past the edge AppKit makes no rows for its list and draws none
  /// of its labels (their visible rect is empty), so a first show made and drew them all in the slide's commit, after the
  /// slide had started: its first frame came a refresh late, half out. Held here for a turn before the tour slides it out
  /// (`SidebarUIState.heldInPlace`), they're made and drawn out of sight in that turn's commit. It takes no clicks
  /// (`hitTest`) or hover meanwhile, has no accessibility (`accessibilityShown`) and, parked, no keyboard.
  private func holdInPlace(_ frame: CGRect, hidden: CGRect) {
    guard let layer else { return }
    if heldHere, self.frame == frame, slidingOut?.to == hidden { return }
    heldHere = true
    slideOutGeneration &+= 1
    slidingOut = (hidden, slideOutGeneration)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    LayerMotion.set(layer, Self.slideKeyPath, to: hidden.minX - frame.minX, animation: nil)
    LayerMotion.set(self, frame: frame, animation: nil)
    CATransaction.commit()
    // Its tables make the rows in view, now that they have a view.
    for table in controller.tables { table.needsLayout = true }
    app.sidebar.heldLaidOut = true
  }

  /// The slide out is over (or cut short): the frame past the edge, no translation, in one transaction (nothing moves on
  /// screen).
  private func endSlideOut() {
    guard let out = slidingOut, let layer else { return }
    slidingOut = nil
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    LayerMotion.set(layer, Self.slideKeyPath, to: 0, animation: nil)
    LayerMotion.set(self, frame: out.to, animation: nil)
    CATransaction.commit()
    // Moved without a layout: its frame is reported here, as `place` does.
    reportFrame()
  }

  /// Sliding or fading out it takes no clicks: its frame still stands where it showed.
  override func hitTest(_ point: NSPoint) -> NSView? {
    slidingOut == nil && edgeFade.away == nil ? super.hitTest(point) : nil
  }

  private func setParked(_ parked: Bool) {
    parkWork?.cancel()
    parkWork = nil
    guard parked else {
      // Every glass in the sidebar turns its backdrop on now, before the slide in (`maxGlassParked`).
      if isParked { isParked = false; NotificationCenter.default.post(name: MaxGlassWindows.parkingDidChange, object: self) }
      isParked = false
      return
    }
    let work = DispatchWorkItem { [weak self] in
      guard let self, !self.wasShown else { return }
      self.isParked = true
      // Every glass in the parked sidebar turns its backdrop off (`MaxGlassSurfaceView`).
      NotificationCenter.default.post(name: MaxGlassWindows.parkingDidChange, object: self)
      if let window = self.window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: self) {
        window.makeFirstResponder(nil)
      }
    }
    parkWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
  }
  private var hoverArea: NSTrackingArea?
  /// How far a hidden panel goes past the window's edge (`FloatingSidebarShadow.reach`).
  static let shadowReach: CGFloat = 48
  /// The workspace row option: the swipe view that carries the column (its views move into its live column), the
  /// title that drops the row, and the row over the column at the controller's frame. Made while the option is on.
  private var swipeView: WorkspaceSwipeView?
  private var rowTitle: WorkspaceRowTitle?
  private var rowView: WorkspaceRowView?
  /// Where the column's views are laid out from: the swipe view's live column with the row on, else this view.
  private var columnHost: NSView { swipeView?.live ?? self }
  private var columnOrigin: CGPoint { swipeView?.frame.origin ?? .zero }
  /// With the workspace row on, its corners under the column (SidebarView's bottom `HStack`): All workspaces in the
  /// bottom-left one, the "+" with its create menu (not in the row) in the bottom-right one. Made while the option is
  /// on; shown while there's a workspace.
  private var cornerAllWorkspaces: AllWorkspacesButton?
  private var cornerCreate: SidebarCreateButton?
  /// Dew's own workspaces between the two corners (`SidebarBottomWorkspaceButton`), in one centered group after the recent
  /// workspace's button.
  private var bottomWorkspaces: [SidebarBottomWorkspaceButton] = []
  /// The way back to the last workspace (`SidebarRecentWorkspaceButton`): always there with the corners, disabled while
  /// there's none.
  private var recentButton: SidebarRecentWorkspaceButton?
  private var bottomObservation: StateObservation?
  /// The bottom row as the person set it (`ButtonLayout.Place.sidebarBottom`): which of Dew's own show, in what order,
  /// and the person's own buttons between the corners (`SidebarBottomButtons`); with the workspace column, the person's
  /// own alone, in a row of their own at the bottom.
  private var bottomButtons: SidebarBottomButtons!
  /// This window has a workspace to list (`updateWorkspace`): the corner buttons show only then.
  private var hasWorkspace = false
  /// The workspace row on with no workspace yet (SidebarView's `else if row`): the column's "+" was the way to make one, so
  /// a pinned "+" sits at the column's top-left. Made while it shows.
  private var pinnedPlus: PinnedNewWorkspaceButton?

  init(app: AppState) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("sidebar.init", launchTally) }
    self.app = app
    controller = TabListController(app: app, palette: app.palette)
    let (scroll, table) = Self.makeList(controller)
    let (sideScroll, sideTable) = Self.makeList(controller)
    list = TabListContainerView(scroll: scroll, sideScroll: sideScroll)
    workspaceTitle = WorkspaceTitle(app: app)
    workspaceColumn = WorkspaceColumn(app: app)
    actionsRow = WorkspaceActions(app: app)
    favorites = Favorites(app: app)
    favoritesTab = FavoritesPill(app: app)
    panelBackground = FloatingPanel(app: app)
    panelHeader = PanelHeader(app: app)
    controller.table = table
    controller.sideTable = sideTable
    controller.container = list
    // The list's pointer area is the container's, not its tables': while a switch holds a table's rows its
    // `visibleRect` is empty (`TabListNSTableView.holdsContent`), which emptied a table's area.
    controller.trackPointer(in: list)
    super.init(frame: .zero)
    wantsLayer = true
    // A new Text size or Sidebar spacing: the title's, actions row's and list's gaps, in the same frame.
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      self.needsLayout = true
      for view in [self.workspaceTitle, self.actionsRow] as [NSView] { view.needsLayout = true }
    }
    DewSidebarSpacing.observe(self) { [weak self] in
      guard let self else { return }
      self.shown = self.readShown()
      self.needsLayout = true
      for view in [self.workspaceTitle, self.actionsRow] as [NSView] { view.needsLayout = true }
      self.rowTitle?.needsLayout = true
    }
    addSubview(panelShadow)
    addSubview(panelBackground)
    addSubview(workspaceColumn)
    addSubview(favorites)
    addSubview(favoritesTab)
    favoritesTab.isHidden = true
    addSubview(hintParts)
    HintAnchors.tag(hintParts, .sidebarParts)
    addSubview(workspaceTitle)
    addSubview(actionsRow)
    addSubview(list)
    addSubview(panelHeader)
    bottomButtons = SidebarBottomButtons(app: app, host: self)
    bottomButtons.changed = { [weak self] in self?.needsLayout = true }
    // (The window's list is `app.dragController.tabList` once it's laid out: `layout()`.)
    TabListController.listen(controller)  // `tabRow.row.<page>` from this window's list (UIAnchors.resolvers)
    ViewAnchors.anchor(self, "sidebar")  // the sidebar's UI anchor (every build: Help's guides)
    observation = StateObservation(value: { [weak self] in self?.readListed() ?? Listed() }, changed: { [weak self] _ in
      self?.updateWorkspace()
    })
    // What the layout places (the row, the favorites' room, the fixed Tidy and Clear row and the room under the title, which
    // follow the Pinned section's setting and what's in the list), read here and kept: `layout()` reads only `shown`.
    shown = readShown()
    // Held in place for the tour's slide (`SidebarUIState.heldInPlace`): the row pass waiting (the step's new sections)
    // runs now, out of sight, not in the slide's commit; the root places the sidebar in this turn's layout.
    heldObservation = StateObservation(value: { [weak self] in self?.app.sidebar.heldInPlace ?? false }, changed: { [weak self] _ in
      guard let self else { return }
      if self.app.sidebar.heldInPlace { self.flushPendingRows() }
      self.superview?.needsLayout = true
    })
    pinnedObservation = StateObservation(value: { [weak self] in self?.readShown() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      let was = self.shown
      self.shown = self.readShown()
      // The new rows' room opens and settles back on the big reveal's spring (design rule M1); with Reduce Motion at once,
      // its places crossfading (design rule M7, `Favorites`).
      if was.favoriteRevealRows != self.shown.favoriteRevealRows, was.workspace == self.shown.workspace, self.window != nil {
        self.relayout(Motion.reduceMotion ? nil : AnimationPolicy.app(.slowSmooth))
        return
      }
      // The favorites coming in for a drag (none yet), or going after it: the title and list slide, the set fades in.
      // Not on a workspace or profile switch (one with favorites and one with none): that swaps in place.
      if was.showsFavorites != self.shown.showsFavorites, was.workspace == self.shown.workspace,
         was.favoriteScope == self.shown.favoriteScope, self.window != nil {
        if self.shown.showsFavorites, AnimationPolicy.app.enabled {
          self.favorites.alphaValue = 0
          NSAnimationContext.runAnimationGroup { $0.duration = Motion.duration(0.18); self.favorites.animator().alphaValue = 1 }
        } else {
          self.favorites.alphaValue = 1
        }
        self.relayout(AnimationPolicy.app(.fastSnap))
        // Bloom out from the centered Favorites pill into the full Favorites drop box.
        if self.shown.showsFavorites, self.shown.favoriteCount == 0, AnimationPolicy.app.enabled,
           let layer = self.favorites.layer, self.favorites.bounds.width > 0 {
          let midX = self.favorites.bounds.midX, midY = self.favorites.bounds.midY
          var fromT = CATransform3DIdentity
          fromT = CATransform3DTranslate(fromT, midX, midY, 0)
          fromT = CATransform3DScale(fromT, 0.48, 0.48, 1)
          fromT = CATransform3DTranslate(fromT, -midX, -midY, 0)
          let anim = CABasicAnimation(keyPath: "transform")
          anim.fromValue = NSValue(caTransform3D: fromT)
          anim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
          anim.duration = Motion.duration(0.20)
          anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
          layer.add(anim, forKey: "dew.favPillExpand")
        }
      } else {
        self.needsLayout = true
      }
    })
    cardObservation = StateObservation(read: { [weak self] in
      _ = self?.app.nowPlaying.cardID
      _ = self?.app.nowPlaying.tab?.id
      _ = self?.app.readyUpdateVersion
      _ = self?.app.updateCardState
      _ = self?.app.services.updateCardAnswering
      _ = self?.app.crashNote
      _ = self?.app.showsRecoveryNudge
      _ = self?.app.showsEncryptionNudge
      _ = self?.app.hints?.footerCard
    }, changed: { [weak self] _ in
      self?.updateNowPlaying()
      self?.updateUpdateCard()
    })
    // As the window opens: in place, no entrance.
    updateNowPlaying(animated: false)
    updateUpdateCard(animated: false)
    updateWorkspace()
    ViewAnchors.tag(self, "sidebar")
    // A link or a file dropped on the page list from another app (or a page) opens it as a page (`TabListTable`'s
    // `.onDrop(of: [.url, .fileURL])`).
    // Pointer action: sidebar-drop
    registerForDraggedTypes([.URL, .fileURL])
  }

  // MARK: Links and files dropped on the list

  /// Over the page list: a copy, with no target lit.
  private func externalDrop(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard accessibilityShown, !list.isHiddenOrHasHiddenAncestor else { return [] }
    let point = convert(sender.draggingLocation, from: nil)
    return list.convert(list.bounds, to: self).contains(point) ? .copy : []
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { externalDrop(sender) }
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { externalDrop(sender) }

  /// Each link or file a page in the listed workspace, shown.
  // Pointer action: sidebar-drop
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard externalDrop(sender) != [] else { return false }
    let workspace = Self.columnWorkspace(app)
    // Agents' pages are its threads': a link dropped there opens nothing.
    guard workspace?.isAgents != true else { return false }
    let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
    for url in urls { app.actions.createTab(in: workspace, url: url, switchToTab: true) }
    return true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The page list's row pass waiting for the next turn (`TabListController.scheduleRebuild`) runs now: a key opening the
  /// command bar with a new page (⌘T) puts the page's row in the same commit as the bar (`RootView.catchUpForCommandBar`).
  func flushPendingRows() { controller.flushPendingRebuild() }

  /// A row pass is waiting (the command bar's commit lines, `CommandBarCommits`).
  var hasPendingRows: Bool { controller.hasPendingRebuild }

  /// SidebarView's `titleToActions`: room from the title's pill bottom to the 22 pt Tidy/Clear bar.
  static var titleToActions: CGFloat { DewSidebarSpacing.current.titleToActions }
  /// SidebarView's `titleToFirstPage`: room from the title's pill bottom to a first pinned page's pill top (1.0× pitch center to center).
  static var titleToFirstPage: CGFloat { DewSidebarSpacing.current.titleToFirstPage }
  /// SidebarView's `favoritesToTitle` and `actionsToFirstPage`: the gaps Tips' line from the workspaces crosses the sidebar
  /// in (`HintPresenter.clearHeight`).
  static var favoritesToTitle: CGFloat { DewSidebarSpacing.current.favoritesToTitle }
  static var actionsToFirstPage: CGFloat { DewSidebarSpacing.current.actionsToFirstPage }
  /// SidebarView's `rowTopExtra`: with the workspace row on, the column 3 pt lower under the top bar (the buttons about
  /// half as far from the pinned pages as the title is).
  static let rowTopExtra: CGFloat = 3

  /// SidebarView's `titleToList(of:)`: the room under the title's pill to the list. From the model, so it
  /// doesn't change when a drag brings Main's label.
  static func titleToList(of workspace: Workspace) -> CGFloat {
    let toRow = titleToFirstPage - RowSize.pillInset
    // The hub's list starts with New chat, as far from the title as an empty workspace's New Page.
    if workspace.isAgents { return toRow }
    let hasMain = !workspace.primaryTabs.isEmpty || !workspace.folders.isEmpty
    let hasSide = !workspace.secondaryTabs.isEmpty
    // An empty workspace's unused New Page is in its button's place, as far from the title (`loneFreshNewPage`).
    if !hasMain && !hasSide || SidebarRowsBuilder.showsLoneFreshNewPage(workspace) { return toRow }
    if hasMain && hasSide { return DewSidebarSpacing.current.titleToMainHeader }
    return PinnedSection.isShown(in: workspace) ? toRow : titleToActions
  }

  /// The workspace the page column lists: the current one.
  static func columnWorkspace(_ app: AppState) -> Workspace? { app.currentWorkspace }

  /// Which workspaces the column lists and the row option (`updateWorkspace` hands them to the column's views).
  private struct Listed: Equatable {
    var current: UUID?
    var column: UUID?
    var rowOn = false
  }

  private func readListed() -> Listed {
    Listed(current: app.currentWorkspace?.id, column: Self.columnWorkspace(app)?.id, rowOn: app.workspaceRow.isOn)
  }

  /// What `layout()` reads, read in its observation (`pinnedObservation`) and kept.
  private struct Shown: Equatable {
    var rowOn = false
    var rowFrame = CGRect.zero
    /// The column's workspace and its favorite scope (a workspace or profile switch never slides the favorites in or out).
    var workspace: UUID?
    var favoriteScope: FavoriteScope?
    /// The favorites show, and how many there are (their grid's height).
    var showsFavorites = false
    /// Compact folder-tab above the workspace title when 0 favorites exist at rest during an eligible drag.
    var showsFavoritesTab = false
    var favoriteCount = 0
    /// How many favorites the set takes (`BrowserLibrary.favoriteLimit`): whether a "+" adds a place to the grid.
    var favoriteLimit = BrowserLibrary.defaultFavoriteLimit
    /// The rows the grid shows the room up to for a moment after "Favorite rows" went up here
    /// (`AppState.revealFavoriteRows`): their places past the favorites' rows empty. 0 the rest of the time.
    var favoriteRevealRows = 0
    /// The Pinned section (Classic sidebar off), and then the room under the title to the list.
    var pinnedSection = false
    var titleToList: CGFloat = 10  // `titleToActions`
    /// Full screen (the floating panel's header has no stoplights' room to slide from).
    var fullScreen = false
  }

  private var shown = Shown()

  private func readShown() -> Shown {
    let workspace = Self.columnWorkspace(app)
    // With Classic sidebar on, the line with Tidy and Clear is a row above the list, never over the Agents hub's
    // (`TabColumnView.showsActionsAboveList`): its rows are threads, which neither tidies nor clears.
    // The hub's title then keeps `titleToList` from its list, as with the Pinned section.
    let pinned = app.preferences.pinnedSectionEnabled || workspace?.isAgents == true
    var shown = Shown(rowOn: app.workspaceRow.isOn, rowFrame: app.workspaceRow.rowFrame, pinnedSection: pinned)
    shown.fullScreen = app.isFullScreen
    shown.workspace = workspace?.id
    shown.favoriteScope = workspace?.favoriteScope
    if let workspace, app.actions.showsFavorites(in: workspace) {
      shown.favoriteCount = app.library.favorites(for: workspace).count
      shown.favoriteLimit = app.library.favoriteLimit
      if shown.favoriteCount > 0 { shown.favoriteRevealRows = app.favoriteRowsRevealShown }
      if shown.favoriteCount > 0 {
        shown.showsFavorites = true
      } else if Favorites.showsEmptyDropTab(app, in: workspace) {
        let expanded = app.sidebar.tabDrag?.hoveredTarget == .favorites
        shown.showsFavorites = expanded
        shown.showsFavoritesTab = !expanded
      }
    }
    // (What `titleToList` reads matters only with the Pinned section, so it's read only then.)
    if pinned { shown.titleToList = workspace.map { Self.titleToList(of: $0) } ?? Self.titleToActions }
    return shown
  }

  private func updateWorkspace() {
    shown = readShown()
    hasWorkspace = app.currentWorkspace != nil
    if let workspace = Self.columnWorkspace(app) {
      SwitchCost.measure("sidebar.update") {
        controller.setWorkspace(workspace)
        // Here: the window's current workspace changed with the list's own staying (a page clicked in a workspace
        // listed on hover becomes current; a swipe's hand-over), and the rows in view take it from their cells
        // (`rowsTakeCurrentWorkspace`; `Listed.current` wakes this).
        controller.rowsTakeCurrentWorkspace(app.currentWorkspace)
      }
      favorites.show(workspace)
      // Its line: another workspace's while it's listed (nil is the current one's).
      actionsRow.workspace = workspace === app.currentWorkspace ? nil : workspace
    }
    syncRow()
    syncPinnedPlus()
    needsLayout = true
    finishListSwitch()
  }

  /// A workspace switch holds the list's rows until the list is laid out at the new workspace's size, where its kept
  /// row views are given the rows in view where it ends up (`TabListController.setWorkspace` → `finishSwitchScroll`).
  /// The switch comes in the update cycle's flush, and the window's own layout came only after the rest of the flush,
  /// its constraint pass and, after a run loop's exit, the next event: a held table tiled or scrolled in between (a
  /// long list scrolled far down taking a short one's rows, the pinned New Page row or the Side section's top moving)
  /// put every row view out of its empty visible rect and into the reuse queue, so none was given its new row in place
  /// and every row in view left the window and joined it again (UISidebarSwitchRowsTests, the long and short
  /// workspaces: 114 joined over 6 switches). So the column is laid out here, in the switch's own pass, from what
  /// `shown` now holds; nothing when no switch is waiting or the list has no window (the switch's own next-turn finish
  /// covers that).
  private func finishListSwitch() {
    guard window != nil, controller.tables.contains(where: { ($0 as? TabListNSTableView)?.holdsContent == true }) else { return }
    layoutSubtreeIfNeeded()
  }

  /// `else if row { NewWorkspaceButton(hasWorkspaces: false, pinned: true) }`: only with the row on and no workspace; gone,
  /// it lets go of the "+" drop target (its `viewDidMoveToWindow`).
  private func syncPinnedPlus() {
    let wanted = app.workspaceRow.isOn && app.currentWorkspace == nil
    guard wanted != (pinnedPlus != nil) else { return }
    if wanted {
      let plus = PinnedNewWorkspaceButton(app: app)
      addSubview(plus, positioned: .below, relativeTo: panelHeader)
      pinnedPlus = plus
    } else {
      pinnedPlus?.removeFromSuperview()
      pinnedPlus = nil
    }
  }

  /// `DEW_WS_COLUMN_KEPT=1`: with the workspace row on, the workspace column stays in the window hidden, as before.
  /// Off (the default): it leaves the window while the row is on and comes back when the row is turned off.
  static let workspaceColumnKept = ProcessInfo.processInfo.environment["DEW_WS_COLUMN_KEPT"] == "1"

  /// The workspace row option: on, the column's views (favorites to the list, and the update card) move into the swipe view's
  /// live column and the row's title takes the workspace title's place, the row lying over the column; off, back here.
  /// The workspace column leaves the window while the row is on (`workspaceColumnKept`).
  private func syncRow() {
    let on = app.workspaceRow.isOn
    guard on != (swipeView != nil) else { return }
    let row: WorkspaceRowController = app.workspaceRow
    let column: [NSView] = [favorites, favoritesTab, actionsRow, list] + (updateCard.map { [$0] } ?? [])
    if on {
      // The column's title leaves below: its settings popover closes first, quietly, or AppKit's close for the move would
      // cancel a new workspace still being named; the row's title shows them again (`anchorWillLeave`).
      workspaceTitle.settingsAnchorWillLeave()
      let swipe = WorkspaceSwipeView(app: app, swipe: row.swipe)
      let title = WorkspaceRowTitle(app: app)
      let view = WorkspaceRowView()
      addSubview(swipe, positioned: .above, relativeTo: workspaceColumn)
      for part in column { swipe.live.addSubview(part) }
      swipe.live.addSubview(title, positioned: .below, relativeTo: actionsRow)
      workspaceTitle.removeFromSuperview()
      addSubview(view, positioned: .below, relativeTo: panelHeader)
      swipeView = swipe
      rowTitle = title
      rowView = view
      row.sidebarAnchor = self
      row.swipe.view = swipe
      view.install(app: app, controller: row)
      row.view = view
      let all = AllWorkspacesButton(app: app, compact: true)
      let create = SidebarCreateButton(app: app)
      create.sidebarShown = wasShown
      addSubview(all, positioned: .below, relativeTo: panelHeader)
      addSubview(create, positioned: .below, relativeTo: panelHeader)
      cornerAllWorkspaces = all
      cornerCreate = create
      let recent = SidebarRecentWorkspaceButton(app: app)
      addSubview(recent, positioned: .below, relativeTo: panelHeader)
      recentButton = recent
      bottomObservation = StateObservation(value: { [weak self] in self?.readBottomWorkspaces() ?? [] }, changed: { [weak self] _ in
        self?.syncBottomWorkspaces()
      })
      syncBottomWorkspaces()
      if !Self.workspaceColumnKept {
        // Hidden first, as `layout()` hides it with the row on: its "+" lets go of the drop target and its tiles' reported
        // frames go (`WorkspaceColumn.isHidden`); then out of the window, with its tiles, layers and tracking areas.
        workspaceColumn.isHidden = true
        workspaceColumn.removeFromSuperview()
      }
    } else {
      // Back where it was made (just above the panel's background, under the rest), before the column's views come back;
      // `layout()` shows it.
      if workspaceColumn.superview !== self { addSubview(workspaceColumn, positioned: .above, relativeTo: panelBackground) }
      // Gone: the create menu closes and the "+" lets go of its drop target (its `viewDidMoveToWindow`).
      cornerAllWorkspaces?.removeFromSuperview()
      cornerCreate?.removeFromSuperview()
      cornerAllWorkspaces = nil
      cornerCreate = nil
      recentButton?.stop()
      recentButton?.removeFromSuperview()
      recentButton = nil
      bottomObservation?.cancel()
      bottomObservation = nil
      for button in bottomWorkspaces { button.stop(); button.removeFromSuperview() }
      bottomWorkspaces = []
      rowView?.uninstall()
      rowView?.removeFromSuperview()
      swipeView?.uninstall()
      if row.swipe.view === swipeView { row.swipe.view = nil }
      for part in column { addSubview(part, positioned: .below, relativeTo: panelHeader) }
      // The same for the row's title, before the column's comes back and shows them.
      rowTitle?.settingsAnchorWillLeave()
      addSubview(workspaceTitle, positioned: .below, relativeTo: actionsRow)
      rowTitle?.removeFromSuperview()
      swipeView?.removeFromSuperview()
      swipeView = nil
      rowTitle = nil
      rowView = nil
    }
  }

  /// Places the sidebar (SidebarContainer's body): docked, its column; floating, the panel; hidden, past the window's left
  /// edge with its shadow, keeping the placement it had on screen. With Reduce Motion the change comes with no `motion`
  /// and a `fade` (`Motion.sidebarChange`): the sidebar crossfades where it shows instead of sliding.
  func place(_ geometry: ShellGeometry, motion: Animation?, fade: Animation? = nil) {
    let shown = geometry.input.sidebarVisible
    // Its side from the geometry it's laid out with (SidebarContainer's `onRight`).
    let onRight = geometry.input.sidebarOnRight
    self.onRight = onRight
    let current: Placement = geometry.sidebarPanel == nil ? .docked : .floating
    if let docking {
      // Still gliding to where the geometry docks it: nothing to place again.
      if docking.heads(to: geometry) { return reportDropFrames() }
      // Anything else (hidden again, resized, floating) starts from the docked place, at once.
      landDocking()
    }
    if docksInPlace(geometry, motion: motion), let motion { return startDocking(geometry, motion: motion) }
    // Held in place for the tour's slide (`holdInPlace`): laid out docked, as the slide will show it. Hidden, a sidebar is
    // floating (`LayoutState.leftPanelWidth`), and the slide docks it.
    let holds = !shown && app.sidebar.heldInPlace && AnimationPolicy.app.enabled
    let placement = holds ? .docked : shown ? current : (shownPlacement ?? current)
    // `.transaction(value: placement)`: a placement swapped while off screen doesn't animate.
    let placementChanged = !holds && placement != (shownPlacement ?? placement)
    // The slide in from past the edge keeps its curve; only what the new placement changes (its frame, its panel) is
    // put there at once, off screen, first: dropping the whole motion popped the sidebar in where it should slide.
    let slide = motion
    let motion = placementChanged && !wasShown ? nil : motion
    let panel: CGRect? = placement == .floating ? geometry.floatingSidebarPanel : nil
    let column = placement == .floating ? geometry.floatingSidebarColumn : geometry.dockedSidebarColumn
    let frame = panel ?? column
    placeHeader(geometry, panel: panel, motion: motion)
    panelHeader.panelShown = shown && panel != nil
    // Hidden: past the window's edge (its own side's), its shadow too.
    let hiddenX = onRight ? geometry.input.windowSize.width + Self.shadowReach : -(frame.maxX + Self.shadowReach)
    let x = shown ? frame.minX : hiddenX
    let hidden = CGRect(x: hiddenX, y: frame.minY, width: frame.width, height: frame.height)
    // Held in place while hidden (`holdInPlace`). Let go of, shown or not: past the edge at once, from where a show slides
    // out on its own curve, as ⌘←'s does.
    if heldHere && !holds {
      heldHere = false
      app.sidebar.heldLaidOut = false
      endSlideOut()
    }
    if placementChanged && !wasShown {
      endSlideOut()
      LayerMotion.set(self, frame: hidden, animation: nil)
    }
    if holds {
      holdInPlace(frame, hidden: hidden)
    } else {
      move(to: CGRect(x: x, y: frame.minY, width: frame.width, height: frame.height), shown: shown, animation: slide, fade: fade)
    }
    // Below the narrowest width the parts at their fixed sizes don't fit: the workspace row's corners, the favorites and
    // the title would stick out of the narrow column over the page while dragging it shut.
    if shown { clipsNarrow = placement == .docked && frame.width < Metrics.sidebarMinWidth }
    if clipsNarrow {
      let outset = Self.narrowMaskOutset
      let cut = CGRect(x: onRight ? 0 : -outset, y: -outset, width: frame.width + outset, height: frame.height + 2 * outset)
      if layer?.mask !== narrowMask {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        narrowMask.frame = cut
        CATransaction.commit()
        layer?.mask = narrowMask
      }
      // On the sidebar's own curve: the release's spring widens it while it slides away.
      LayerMotion.set(narrowMask, frame: cut, animation: slide)
    } else if layer?.mask === narrowMask {
      layer?.mask = nil
    }
    columnRect = CGRect(x: column.minX - frame.minX, y: column.minY - frame.minY, width: column.width, height: column.height)
    // Moved without a new size (hidden past the window's edge, shown again, or docked to floating at one width): no
    // layout comes, so the sidebar's frame is reported here.
    reportFrame()
    let radius = geometry.sidebarPanelCornerRadius
    panelBackground.isHidden = panel == nil
    panelShadow.isHidden = panel == nil
    if panel != nil {
      let local = CGRect(origin: .zero, size: frame.size)
      panelBackground.cornerRadius = radius
      LayerMotion.set(panelBackground, frame: local, animation: motion)
      panelShadow.frame = local
      // `FloatingSidebarShadow`'s room: the inset to the window's left and bottom edges, round its rounded corner, where
      // the shadow fades to nothing (design rule G9).
      let inset = ShellGeometry.floatingSidebarInset
      panelShadow.show([CardShadow.Card(rect: local, cornerRadius: radius, coverRadius: radius)],
                       fade: ShadowFade(leading: inset, bottom: inset, cornerRadius: app.layout.windowCornerRadius), animation: motion)
    }
    isHidden = false
    // The sidebar is no element of its own: its controls sit straight in the window's tree (an accessibility dump,
    // 14 Nov); slid away, it shows none.
    accessibilityShown = shown
    // `onChange(of: shown)`.
    if wasShown != shown {
      setParked(!shown)
      if !shown {
        // `place` runs in the window's layout: what hiding changes runs just after it (`onChange(of: shown)`), so nothing
        // it reads joins that layout's tracking.
        let pointerOn = window.map { frameContainsPointer($0) } ?? false
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.wasShown else { return }
          if pointerOn { DewToolTipCenter.shared.dismissAll() }
          self.app.sidebar.renamingTabID = nil
          self.app.sidebar.hoveringCleanUp = false
          self.app.sidebar.hoveringPinDropArea = false
          self.app.sidebar.hoveringPinDropTooltip = false
          // No exit comes when the sidebar slides away from under a still pointer: it would come back grown.
          self.nowPlaying?.setHovering(false)
        }
      }
    }
    wasShown = shown
    // `sidebarShown`: the create menu waits for the sidebar and goes with it.
    cornerCreate?.sidebarShown = shown
    if !shown {
      cornerCreate?.resetHover()
      cornerAllWorkspaces?.resetHover()
      recentButton?.resetHover()
      for button in bottomWorkspaces { button.resetHover() }
      bottomButtons?.resetHover()
    }
    if shown { shownPlacement = current }
    // SidebarView's frame and the column in it move on the change's curve (locking or floating the panel on screen), with
    // the panel's own frame: not at their end while it morphs. Only when what's inside changes (its size, the column's
    // place in it, the placement): a slide only moves the sidebar, and laying its whole subtree out again on every shell
    // layout was most of the toggle's one commit (a symbolicated trace: place 9 of layoutShell's 15 ms).
    let inside = InsideKey(size: frame.size, column: columnRect, placement: placement, onRight: onRight)
    if inside != laidInside {
      laidInside = inside
      relayout(motion)
    }
    reportDropFrames()
  }

  /// A slide lays nothing out inside: the favorites' and the pinned "+"'s drop frames follow the sidebar here.
  private func reportDropFrames() {
    favorites.reportDropFrame()
    favoritesTab.syncDropFrame(visible: shown.showsFavoritesTab && hasWorkspace)
    pinnedPlus?.reportDropFrameSoon()
  }

  // MARK: Docking in place

  /// The panel, on screen, docks on this change's curve (a hover-shown sidebar pinned with the shortcut or its toggle).
  private func docksInPlace(_ geometry: ShellGeometry, motion: Animation?) -> Bool {
    guard motion != nil, AnimationPolicy.app.enabled, wasShown, slidingOut == nil, shownPlacement == .floating else { return false }
    return geometry.input.sidebarVisible && geometry.sidebarPanel == nil
  }

  /// The top bar's left segment stays under the panel (covered) while this change docks it in place, or while a dock
  /// in place still glides to what `geometry` has: the panel's own header is the one in sight until it lands.
  func holdsTopBarSegment(_ geometry: ShellGeometry, motion: Animation?) -> Bool {
    if let docking { return docking.heads(to: geometry) }
    return docksInPlace(geometry, motion: motion)
  }

  /// Docks the shown panel where it is. The sidebar doesn't change: the panel, its header and its column stay as they
  /// show and glide on the change's curve to the docked column's place (4 pt toward the edge; on the left the stoplights
  /// and the toggle from the card's 23 pt to where the top bar has them over a docked sidebar; on the right the toggle
  /// stays, 15 pt in from the window's edge as docked), while the page slides out from under it. Its shadow
  /// and outline fade on the same curve. When the glide is over (`landDocking`) the panel gives way to the docked column
  /// and the header to the top bar's left segment, which are exactly where they ended: nothing moves on screen.
  ///
  /// Not a morph of the sidebar's frame from the panel (4 pt down) to the column (48 pt down) with its insides laid out
  /// at their new places at once: the rows would jump up the header's height and slide back down, the header would ride
  /// down with the frame as it faded while the top bar's stoplights faded in above it (two sets), and the panel's glass
  /// would go at once, showing the page under the rows.
  private func startDocking(_ geometry: ShellGeometry, motion: Animation) {
    let panel = geometry.floatingSidebarPanel
    let column = geometry.dockedSidebarColumn
    let glided = panel.offsetBy(dx: column.minX - geometry.floatingSidebarColumn.minX, dy: 0)
    dockingGeneration &+= 1
    let generation = dockingGeneration
    docking = Docking(panel: panel, column: column, generation: generation)
    shownPlacement = .docked
    // Its frame keeps its size: no layout, the whole sidebar moves as one. It lands when that glide is over.
    Self.afterMotion(motion, keyPath: "position", on: layer!) {
      LayerMotion.set(self, frame: glided, animation: motion)
    } then: { [weak self] in
      guard let self, self.docking?.generation == generation else { return }
      self.landDocking()
    }
    // The header over the docked column: its stoplights and toggle where the top bar's left segment has them.
    let inset = panel.minY - geometry.topBar.minY
    panelHeader.place(rowTop: TopBar.rowTop(geometry) - inset, minX: glided.minX, mirrored: onRight,
                      outset: geometry.input.windowSize.width - glided.maxX, docking: true)
    panelHeader.panelShown = false
    panelHeader.layoutMotion = motion
    panelHeader.layoutSubtreeIfNeeded()
    panelHeader.layoutMotion = nil
    // The column at the docked one's place (its bottom 4 pt lower, past the panel's: the frame's from there on).
    columnRect = CGRect(x: column.minX - glided.minX, y: column.minY - glided.minY, width: column.width, height: column.height)
    let inside = InsideKey(size: glided.size, column: columnRect, placement: .docked, onRight: onRight)
    if inside != laidInside {
      laidInside = inside
      relayout(motion)
    }
    LayerMotion.set(panelShadow.layer!, "opacity", to: 0, animation: motion)
    panelBackground.setOutlineShown(false, animation: motion)
    reportFrame()
    reportDropFrames()
  }

  /// Runs `add` (the motion) and then `land` once it's over on the window's own clock: developer Slow motion slows the
  /// window's root layer, and a test's held clock holds it. A wall-clock wait for the motion's length ended a slowed glide
  /// early. The end is a sentinel's: a no-op animation of `zPosition` (additive, 0 to 0) on `layer`, on the
  /// same curve, whose stop lands it. A transaction's completion block didn't do: it doesn't wait for a motion its setter
  /// added in a transaction of its own (`LayerMotion.set` of a scalar), and fired at once. A wall-clock backstop at the
  /// motion's length on this layer's clock now covers a stop that never comes. `land` runs twice at most: it must check
  /// it's still due (its generation).
  private static func afterMotion(_ motion: Animation, keyPath: String, on layer: CALayer, _ add: () -> Void,
                                  then land: @escaping @MainActor @Sendable () -> Void) {
    let curve = motion.caAnimation(keyPath: keyPath, in: layer)
    let layerSeconds = curve.duration / Double(curve.speed == 0 ? 1 : curve.speed)
    // How fast this layer's clock runs against the wall's (its ancestors' speeds, Slow motion's root among them).
    let now = CACurrentMediaTime()
    let rate = layer.convertTime(now + 1, from: nil) - layer.convertTime(now, from: nil)
    add()
    if let sentinel = motion.caAnimation(keyPath: "zPosition", in: layer) as? CABasicAnimation {
      sentinel.fromValue = 0
      sentinel.toValue = 0
      sentinel.isAdditive = true
      sentinel.delegate = MotionEnd(land)
      sentinelSerial &+= 1
      layer.add(sentinel, forKey: "sidebar.motionEnd.\(sentinelSerial)")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + layerSeconds / max(rate, 0.05) + 0.25) { land() }
  }
  private static var sentinelSerial = 0

  /// The glide is over, or cut short: the docked column in the panel's place, the top bar's segment in its header's,
  /// in one commit.
  private func landDocking() {
    guard let docking else { return }
    self.docking = nil
    // In a transaction of its own (and the top bar's change in it): a frame with the header gone and the top bar's
    // segment still covered would show no stoplights.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    LayerMotion.set(self, frame: docking.column, animation: nil)
    columnRect = CGRect(origin: .zero, size: docking.column.size)
    laidInside = InsideKey(size: docking.column.size, column: columnRect, placement: .docked, onRight: onRight)
    relayout(nil)
    panelBackground.isHidden = true
    panelShadow.isHidden = true
    LayerMotion.set(panelShadow.layer!, "opacity", to: 1, animation: nil)
    panelBackground.setOutlineShown(true, animation: nil)
    showHeader(false, motion: nil)
    reportFrame()
    onDockedInPlace?()
    CATransaction.commit()
  }

  /// What the sidebar's insides are laid out for: a change lays them out again, a slide alone doesn't.
  private struct InsideKey: Equatable {
    var size: CGSize
    var column: CGRect
    var placement: Placement
    var onRight: Bool
  }
  private var laidInside: InsideKey?

  /// `TopBarLeftSegment(floating: true)` heads the panel. Locking the panel hands the header to the top bar's over the
  /// docked column, whose stoplights sit 8 pt further left: this one fades out on its way there (and in from there).
  private func placeHeader(_ geometry: ShellGeometry, panel: CGRect?, motion: Animation?) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("sidebar.header", launchTally) }
    let shows = panel != nil
    if let panel {
      let inset = panel.minY - geometry.topBar.minY
      let height = max(0, geometry.topBar.maxY - panel.minY)
      panelHeader.place(rowTop: TopBar.rowTop(geometry) - inset, minX: panel.minX, mirrored: onRight,
                        outset: geometry.input.windowSize.width - panel.maxX)
      panelHeader.frame = CGRect(x: 0, y: 0, width: panel.width, height: height)
    }
    showHeader(shows, motion: motion)
  }

  /// The panel's header comes or goes (on `motion`; at once the first time).
  private func showHeader(_ shows: Bool, motion: Animation?) {
    guard shows != headerShown else { return }
    let first = headerShown == nil
    headerShown = shows
    panelHeader.isHidden = false
    // On the right it only fades (`.transition(.opacity)`): no stoplights to hand over.
    let away = shown.fullScreen || onRight ? 0 : TopBar.stoplightsInset - TopBar.cardStoplightsInset
    let animation = first ? nil : motion
    LayerMotion.set(panelHeader.layer!, "opacity", to: shows ? 1 : 0, animation: animation)
    LayerMotion.replace(panelHeader.layer!, "transform.translation.x", to: shows ? 0 : away, animation: animation)
    // Gone from the keyboard and the pointer once it's out.
    panelHeader.isHiddenWhenOut = !shows
  }

  /// `NowPlayingSlot`: the window's page of the moment's card slides up from the bottom edge, fading in, and pushes the
  /// list up; another page's slides in as a new one; gone, it slides back down (fastSnap, with the column).
  private func updateNowPlaying(animated: Bool = true) {
    let controller = app.nowPlaying!
    let id = controller.card != nil && controller.tab != nil ? controller.cardID : nil
    guard id != shownCardID else { return }
    shownCardID = id
    let motion = animated ? AnimationPolicy.app(.fastSnap) : nil
    if let old = nowPlaying {
      nowPlaying = nil
      old.setHovering(false)
      old.onHeightChange = nil
      let drop = old.frame.offsetBy(dx: 0, dy: old.frame.height + 8 + Sidebar.cardBottomInset)
      LayerMotion.set(old, frame: drop, animation: motion)
      LayerMotion.set(old.layer!, "opacity", to: 0, animation: motion)
      DispatchQueue.main.asyncAfter(deadline: .now() + (motion == nil ? 0 : 0.6)) { [weak old] in
        guard let old, old.layer?.opacity == 0 else { return }
        old.removeFromSuperview()
      }
    }
    if let id, let tab = controller.tab {
      let card = NowPlayingCard(app: app, tab: tab, cardID: id)
      card.onHeightChange = { [weak self] motion in self?.relayout(motion) }
      addSubview(card)
      nowPlaying = card
      // From below its place, faded out.
      let place = cardFrame(card)
      card.frame = place.offsetBy(dx: 0, dy: place.height + 8 + Sidebar.cardBottomInset)
      card.layer?.opacity = 0
      card.layoutSubtreeIfNeeded()
      LayerMotion.set(card.layer!, "opacity", to: 1, animation: motion)
    }
    relayout(motion)
  }

  /// `TabColumnView`'s card: the note after a crash (not built yet), else a downloaded update's card until the restart,
  /// else the recovery code's nudge, else the tip strip a compact hint docks here (`SidebarTipCardView`, this window's
  /// only). One card at a time. It pushes the list up and takes the bottom place, sliding up from the bottom edge and
  /// fading in (fastSnap); the tip strip fades in and out in place (`.transition(.opacity)`).
  private func updateUpdateCard(animated: Bool = true) {
    // What the card shows for Restart or Check for updates (Restarting…, Downloading…, Couldn't download, and Check for
    // updates' answers for their time) takes the place over the crash note until the card is back to Update ready, and so
    // does Update ready while an answer is brought into sight (`UpdateCardReveal`).
    let answer = app.updateCardState != .ready || (app.services.updateCardAnswering && app.showsUpdateCard)
    let note = answer ? nil : app.crashNote
    let version = note == nil && app.showsUpdateCard ? (app.readyUpdateVersion ?? "") : nil
    // The recovery code's nudge (`RecoveryNudgeCard`): after the crash note and the update card, before a tip. The
    // encryption nudge in the same place: it shows only while the account isn't encrypted, and the recovery code's only
    // once it is.
    // Both are the account's: none without a server (`app.backend` nil).
    let nudge: RecoveryNudgeCard.Kind? = note != nil || version != nil || app.backend == nil ? nil
      : app.showsRecoveryNudge ? .recoveryCode : app.showsEncryptionNudge ? .encryption : nil
    let tip = note == nil && version == nil && nudge == nil ? app.hints?.footerCard.flatMap { card in
      card.windowNumber == app.window?.windowNumber ? card : nil
    } : nil
    let key: String?
    if let note {
      key = "note:\(note.kind):\(note.runLaunchedAt.timeIntervalSince1970)"
    } else if version != nil {
      // One card for every version: a newer build replacing the ready one changes it in place (`updateCardState`).
      key = "update"
    } else if let nudge {
      key = nudge == .recoveryCode ? "recoveryNudge" : "encryptionNudge"
    } else {
      key = tip.map { "tip:\($0.token)" }
    }
    // The same tip just learned: its ✓ fills in place.
    if let tip, let card = updateCard as? SidebarTipCard { card.setMastered(tip.mastered) }
    guard key != shownCard else { return }
    shownCard = key
    let motion = animated ? AnimationPolicy.app(.fastSnap) : nil
    if let old = updateCard {
      updateCard = nil
      // (The tip strip only fades.)
      if !(old is SidebarTipCard) {
        LayerMotion.set(old, frame: old.frame.offsetBy(dx: 0, dy: old.frame.height + 8), animation: motion)  // in its own host
      }
      LayerMotion.set(old.layer!, "opacity", to: 0, animation: motion)
      DispatchQueue.main.asyncAfter(deadline: .now() + (motion == nil ? 0 : 0.6)) { [weak old] in old?.removeFromSuperview() }
    }
    let tipCard: NSView? = tip.map { model in
      SidebarTipCard(app: app, model: model,
                         gotIt: { [weak app] in app?.hints?.footerCardDismissed(model.token) },
                         turnOffTips: { [weak app] in if let app { app.hints?.turnOffTips(in: app) } })
    }
    let made: NSView?
    if let note {
      made = CrashNoteCard(app: app, note: note)
    } else if version != nil {
      made = UpdateReadyCard(app: app)
    } else if let nudge {
      made = RecoveryNudgeCard(app: app, kind: nudge)
    } else {
      made = tipCard
    }
    if let card = made {
      columnHost.addSubview(card)
      updateCard = card
      let place = updateCardFrame(below: columnBottom)
      card.frame = place.offsetBy(dx: -columnOrigin.x, dy: (card is SidebarTipCard ? 0 : place.height + 8) - columnOrigin.y)
      card.layer?.opacity = 0
      card.layoutSubtreeIfNeeded()
      LayerMotion.set(card.layer!, "opacity", to: 1, animation: motion)
    }
    relayout(motion)
  }

  /// The page column's bottom: above the player card's slot (8 pt over the card), else the slot's bottom.
  private var columnBottom: CGFloat {
    if let card = nowPlaying { return cardFrame(card).minY - 8 }
    let c = columnRect.width > 0 ? columnRect : bounds
    return slotBottom(c)
  }

  /// The corner buttons show (the workspace row on, with a workspace).
  /// What the bottom bar's special workspaces show, read under observation: which, and each one's name, news and whether
  /// it's the current one (its accessibility).
  private struct BottomWorkspace: Equatable {
    var id: UUID
    var title: String
    var badge: Bool
    var current: Bool
    /// Agents: an agent waits on the person, or a chat works (its label says them).
    var needsYou = false
    var working = false
  }

  /// Dew's own workspaces in the group, left to right (the recent workspace's button is `recentButton`, always there).
  private func bottomGroup() -> [Workspace] { WorkspaceRowSlots.special(app) }

  private func readBottomWorkspaces() -> [BottomWorkspace] {
    bottomGroup().map { ws in
      BottomWorkspace(id: ws.id, title: ws.displayTitle, badge: ws.showBadge, current: ws === app.currentWorkspace,
                      needsYou: ws.agentsNeedYou, working: ws.isAgents && !ws.isGrayedOut)
    }
  }

  /// One button per workspace of the group, kept by id, in their order.
  private func syncBottomWorkspaces() {
    var old = Dictionary(bottomWorkspaces.map { ($0.workspace.id, $0) }, uniquingKeysWith: { first, _ in first })
    var next: [SidebarBottomWorkspaceButton] = []
    for workspace in bottomGroup() {
      let button = old.removeValue(forKey: workspace.id) ?? {
        let made = SidebarBottomWorkspaceButton(app: app, workspace: workspace)
        addSubview(made, positioned: .below, relativeTo: panelHeader)
        return made
      }()
      button.refreshAccessibility()
      next.append(button)
    }
    for gone in old.values { gone.stop(); gone.removeFromSuperview() }
    bottomWorkspaces = next
    needsLayout = true
  }

  private var showsCorners: Bool { cornerAllWorkspaces != nil && hasWorkspace }

  /// Where the column and the player card under it end: 6 pt above the workspace row's corner buttons (their 35 pt row,
  /// `SidebarCornerButton.cell`, on the column's 8 pt bottom margin), else the margin.
  /// The page column's left edge and width in `c` (SidebarView's HStack): 8 pt in, after the workspace column (44 pt + 8)
  /// on the left; mirrored with the sidebar on the right, the workspace column on the window's outer edge, 8 pt in
  /// from it.
  private func pageColumn(_ c: CGRect) -> (left: CGFloat, width: CGFloat) {
    let tiles: CGFloat = shown.rowOn ? 0 : Metrics.workspaceTilePitch + 8
    let left = c.minX + 8 + (onRight ? 0 : tiles)
    return (left, max(0, c.maxX - 8 - (onRight ? tiles : 0) - left))
  }

  /// The bottom row (`ButtonLayout.Place.sidebarBottom`): All workspaces at the column's left and New (the "+") at its
  /// right, on the bottom margin, each unless the person hid it; between them, as one group 4 pt apart centered in the room
  /// the two corners leave (whether they show or not, so nothing moves as one hides), the recent workspace, Dew's own
  /// workspaces and the person's buttons in the layout's order. When they don't all fit, the person's buttons fold into a
  /// "…" at the group's end, the last-placed first; the workspaces never fold. With the workspace column there are no corners or
  /// workspaces here: only the person's own, when there are some.
  private func layoutBottomRow(left: CGFloat, width: CGFloat, y: CGFloat) {
    let side = SidebarCornerButton.cell
    let items = bottomButtons.shown.items
    let corners = showsCorners
    if let all = cornerAllWorkspaces {
      all.isHidden = !(corners && items.contains(.builtIn(.allWorkspaces)))
      LayerMotion.set(all, frame: CGRect(x: left, y: y, width: side, height: side), animation: layoutMotion)
    }
    if let create = cornerCreate {
      create.isHidden = !(corners && items.contains(.builtIn(.create)))
      LayerMotion.set(create, frame: CGRect(x: left + width - side, y: y, width: side, height: side), animation: layoutMotion)
    }
    // The group: each entry a view, or nil for a space (a cell's room).
    var group: [(item: ButtonLayout.Item, view: NSView?)] = []
    var shownWorkspaces = Set<ObjectIdentifier>()
    for item in items {
      switch item {
      case .builtIn(.allWorkspaces), .builtIn(.create): continue
      case .builtIn(.recentWorkspace):
        // The way back to the last workspace (`AppState.recentWorkspace`): always in its place, disabled while there's none.
        guard corners, let button = recentButton else { continue }
        shownWorkspaces.insert(ObjectIdentifier(button))
        group.append((item, button))
      case .builtIn(let b) where b.specialRank != nil:
        guard corners, let button = bottomWorkspaces.first(where: { $0.workspace.specialRank == b.specialRank }) else { continue }
        shownWorkspaces.insert(ObjectIdentifier(button))
        group.append((item, button))
      case .space:
        group.append((item, nil))
      default:
        if let cell = bottomButtons.cell(item) { group.append((item, cell)) }
      }
    }
    for button in bottomWorkspaces where !shownWorkspaces.contains(ObjectIdentifier(button)) { button.isHidden = true }
    if let recentButton, !shownWorkspaces.contains(ObjectIdentifier(recentButton)) { recentButton.isHidden = true }
    guard showsBottomRow else {
      bottomButtons.hideAll()
      return
    }
    // What fits between the corners: the person's own fold (the last-placed first) until the rest and the "…" fit.
    let room = width - 2 * side
    let fits = max(0, Int((room + 4) / (side + 4)))
    var folded: [ButtonLayout.Item] = []
    func trimmed(_ list: [(item: ButtonLayout.Item, view: NSView?)]) -> [(item: ButtonLayout.Item, view: NSView?)] {
      var out: [(item: ButtonLayout.Item, view: NSView?)] = []
      for entry in list where !(entry.view == nil && (out.isEmpty || out.last?.view == nil)) { out.append(entry) }
      while out.last?.view == nil, !out.isEmpty { out.removeLast() }
      return out
    }
    group = trimmed(group)
    while group.count + (folded.isEmpty ? 0 : 1) > fits,
          let last = group.lastIndex(where: { $0.view is SidebarRowButton }) {
      folded.insert(group[last].item, at: 0)
      group[last].view?.isHidden = true
      group.remove(at: last)
      group = trimmed(group)
    }
    // Still more than fit (Dew's own never fold): the spaces give up their room first.
    if group.count + (folded.isEmpty ? 0 : 1) > fits { group.removeAll { $0.view == nil } }
    // Still too many for their 28 pt tiles to stay apart (a "…" beside Dew's own at the narrowest sidebar): the recent
    // workspace gives way.
    let tile = WorkspaceRowSlots.cell
    if group.count + (folded.isEmpty ? 0 : 1) > 2,
       (room - side) / CGFloat(group.count + (folded.isEmpty ? 0 : 1) - 1) < tile + 1,
       let recent = group.firstIndex(where: { $0.item == .builtIn(.recentWorkspace) }) {
      group[recent].view?.isHidden = true
      group.remove(at: recent)
      group = trimmed(group)
    }
    bottomButtons.setFolded(folded)
    let count = CGFloat(group.count + (folded.isEmpty ? 0 : 1))
    // Dew's own never fold: at the narrowest sidebar they and the "…" step closer (their 28 pt tiles still apart) so the
    // group stays between the corners.
    let step = count > 1 ? min(side + 4, (room - side) / (count - 1)) : side + 4
    let span = side + max(0, count - 1) * step
    var x = left + side + (room - span) / 2
    for entry in group {
      if let view = entry.view {
        view.isHidden = false
        LayerMotion.set(view, frame: CGRect(x: x, y: y, width: side, height: side), animation: layoutMotion)
      }
      x += step
    }
    bottomButtons.more.isHidden = folded.isEmpty
    if !folded.isEmpty {
      LayerMotion.set(bottomButtons.more, frame: CGRect(x: x, y: y, width: side, height: side), animation: layoutMotion)
    }
  }

  private func slotBottom(_ c: CGRect) -> CGFloat {
    showsBottomRow ? c.maxY - 8 - SidebarCornerButton.cell - 6 : c.maxY - 8
  }

  /// The bottom row takes its line: with the workspace row (its corners), or with the column when the person put buttons
  /// of their own there.
  private var showsBottomRow: Bool { showsCorners || (hasWorkspace && bottomButtons?.hasCells == true) }

  /// The update card, at the column's bottom (2 pt over it, level with the last workspace tile, with no player card and
  /// no workspace row).
  private func updateCardFrame(below bottom: CGFloat) -> CGRect {
    let c = columnRect.width > 0 ? columnRect : bounds
    let (left, width) = pageColumn(c)
    let inset = shown.rowOn || nowPlaying != nil ? 0 : Self.cardBottomInset
    let height = (updateCard as? CrashNoteCard)?.height(for: width) ?? (updateCard as? RecoveryNudgeCard)?.height(for: width)
      ?? (updateCard as? SidebarTipCard).map { SidebarTipCard.height($0.model, width: width) } ?? UpdateReadyCard.height
    return CGRect(x: left, y: bottom - inset - height, width: width, height: height)
  }

  /// Under the list, the slot's room above it: 8 pt, level with the last workspace tile (2 pt over the column's
  /// 8 pt bottom margin) without the workspace row.
  static let cardBottomInset: CGFloat = 10 - 8

  private func cardFrame(_ card: NowPlayingCard) -> CGRect {
    let c = columnRect.width > 0 ? columnRect : bounds
    let (left, width) = pageColumn(c)
    let inset = shown.rowOn ? 0 : Self.cardBottomInset
    let h = card.height
    return CGRect(x: left, y: slotBottom(c) - inset - h, width: width, height: h)
  }

  /// The column again, now, on `motion` (the card and the list above it together).
  private func relayout(_ motion: Animation?) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("sidebar.relayout", launchTally) }
    layoutMotion = motion
    needsLayout = true
    layoutSubtreeIfNeeded()
    layoutMotion = nil
  }

  private func frameContainsPointer(_ window: NSWindow) -> Bool {
    let pointer = convert(window.mouseLocationOutsideOfEventStream, from: nil)
    return bounds.contains(pointer)
  }

  // SidebarView's `onHover` and its frame (2 pt taller at the top: the favorites reach above it).
  // One area for the sidebar's life (`.inVisibleRect` follows its size by itself): an area made again on a resize was
  // never entered (the pointer was already on it), so the pointer leaving sent no exit and `hoveringLeftPanel` stayed
  // on (as the player card's did).
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    guard hoverArea == nil else { return }
    // Pointer action: none — notes the pointer is over the sidebar
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    hoverArea = area
  }

  // Pointer action: none — notes the pointer is over the sidebar
  override func mouseEntered(with event: NSEvent) {
    // Held in place, out of sight (`holdInPlace`): no hover.
    guard !heldHere else { return }
    app.layout.hoveringLeftPanel = true
  }
  // Pointer action: none — notes the pointer is over the sidebar
  override func mouseExited(with event: NSEvent) { app.layout.hoveringLeftPanel = false }

  /// A click on the sidebar's own space (its margins, between its parts; a control or the list takes its own): empty
  /// chrome, which under Modern leaves the page's field (`EmptyChromeClick`).
  // Pointer action: empty-chrome-click
  override func mouseDown(with event: NSEvent) {
    // Pointer action: empty-chrome-click
    guard event.clickCount == 1, let window else { return super.mouseDown(with: event) }
    EmptyChromeClick.clicked(in: window)
  }

  /// `onDisappear`: the window's sidebar gone, it has no frame.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window == nil else { return }
    app.sidebar.frameInWindow = nil
  }

  private func reportFrame() {
    guard window != nil else { return }
    var frame = convert(columnRect, to: nil)
    // In the window's coordinates from its top left.
    frame.origin.y = (window?.contentView?.bounds.height ?? 0) - frame.maxY
    frame.origin.y -= 2
    frame.size.height += 2
    if app.sidebar.frameInWindow != frame { app.sidebar.frameInWindow = frame }
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("sidebar.ownLayout", launchTally) }
    super.layout()
    let c = columnRect.width > 0 ? columnRect : bounds
    // SidebarView: 8 pt in, 1 pt down (and `rowTopExtra` more with the workspace row on); the workspace column 44 pt + 8 (no column with the workspace row on).
    let shown = self.shown
    let row = shown.rowOn
    let (left, columnWidth) = pageColumn(c)
    workspaceColumn.isHidden = row
    // The column: WorkspaceListView's ScrollView, 3 pt wider each side than its 44 pt (`.padding(.horizontal, -3)`), from
    // 1 pt below the top to the bottom; its tiles 6 pt in (the VStack's 3 and the button's 3), so 11 pt from the
    // sidebar's left, and the first tile's top at the column's (the VStack's −3 cancels the button's 3).
    // On the right, the same 8 pt in from the column's right edge.
    let tilesX = onRight ? c.maxX - 8 - Metrics.workspaceTilePitch - 3 : c.minX + 8 - 3
    LayerMotion.set(workspaceColumn, frame: CGRect(x: tilesX, y: c.minY + 1, width: Metrics.workspaceTilePitch + 6,
                                                       height: c.height - 1), animation: layoutMotion)
    // (1 pt down, and `rowTopExtra` more with the workspace row on.)
    var top = c.minY + 1 + (row ? Self.rowTopExtra : 0)
    if let addressBar {
      let nav = addressBar.sidebarNavigation
      if nav.superview === self {
        nav.frame = CGRect(x: left, y: top, width: columnWidth, height: Metrics.topBarRowHeight)
        top = nav.frame.maxY + Metrics.appMargin
      }
      addressBar.wantsLayer = true
      addressBar.layer?.cornerRadius = Metrics.appCornerRadius
      let fieldHeight = Metrics.topBarButtonHeight + 2 * Metrics.topBarPlateGap
      addressBar.frame = CGRect(x: left, y: top, width: columnWidth, height: fieldHeight)
      top += fieldHeight + Metrics.appMargin
    }
    var y: CGFloat = top
    // The workspace row on: the column's views are in the swipe view, which is the column above the player card
    // (`WorkspaceSwipeCarousel` around `TabColumnView`); their frames are from its corner. The row over it at its frame.
    var o = CGPoint.zero
    if let swipeView {
      let end = nowPlaying.map { cardFrame($0).minY - 8 } ?? slotBottom(c)
      // The row over the column ends where it does (a short window: its rows scroll inside), above the player card too:
      // the card, added later, draws over the row, so lines under it would be out of reach.
      app.workspaceRow.columnEnd = end
      let frame = CGRect(x: left, y: y, width: columnWidth, height: max(0, end - y))
      // Moved (docked ↔ floating): the title reports again, so the controller's row frame follows (it adds this origin).
      if swipeView.frame.origin != frame.origin { rowTitle?.needsLayout = true }
      swipeView.frame = frame
      o = swipeView.frame.origin
      // The row's frame as `columnEnd` just left it (`shown` was read before; its observation comes a turn later).
      rowView?.frame = app.workspaceRow.rowFrame
    }
    // Tips' frame for the column's parts: from its top to the player card (or the slot's end), the column's width.
    let partsEnd = nowPlaying.map { cardFrame($0).minY - 8 } ?? slotBottom(c)
    hintParts.frame = CGRect(x: left, y: top, width: columnWidth, height: max(0, partsEnd - top))
    hintParts.isHidden = !hasWorkspace
    // TabColumnView: the favorites (when shown) and 23 pt, the title (36), then with Classic sidebar on 10 pt, the actions row
    // (22) and 8 − 2 pt to the list (its rows' pills are 2 pt inside them); with the Pinned section, `titleToList` to the
    // list.
    if shown.showsFavorites {
      // Centered on the first workspace tile (42 pt to its 38: 2 pt above the tile's top), 23 pt above the title.
      favorites.isHidden = false
      favoritesTab.isHidden = true
      favoritesTab.syncDropFrame(visible: false)
      y += row ? 0 : (Metrics.workspaceTileSize - FavoriteGrid.tileHeight) / 2
      let grid = Favorites.height(width: columnWidth, count: shown.favoriteCount, limit: shown.favoriteLimit)
      // The reveal: the rows past the grid's up to the rows the raise reached, all their places empty; no more than the
      // column has room for, keeping the workspace's title and two page rows under it (the list never scrolls under it).
      let pitch = FavoriteGrid.tileHeight + FavoriteGrid.rowSpacing
      let gridRows = FavoriteGrid.rows(places: FavoriteGrid.places(favorites: shown.favoriteCount, limit: shown.favoriteLimit,
                                                                  width: columnWidth), width: columnWidth)
      let room = c.maxY - y - grid - Self.favoritesToTitle - RowSize.title - 2 * RowSize.pitch - SidebarCornerButton.cell - 16
      let revealRows = min(max(0, shown.favoriteRevealRows - gridRows), max(0, Int((room / pitch).rounded(.down))))
      favorites.revealRows = revealRows
      let h = grid + CGFloat(revealRows) * pitch
      LayerMotion.set(favorites, frame: CGRect(x: left - o.x, y: y - o.y, width: columnWidth, height: h), animation: layoutMotion)
      y += h + Self.favoritesToTitle
    } else {
      favorites.isHidden = true
      if !row { y += (Metrics.workspaceTileSize - RowSize.title) / 2 }
      let showTab = shown.showsFavoritesTab && hasWorkspace
      favoritesTab.isHidden = !showTab
      if showTab {
        // Centered cleanly in the breathing room between Ask Dew (y=38) and workspace title glyphs, 0 pt shift
        // (uses the base spacing title height so larger Text sizes don't push the pill downward).
        let tabH = FavoritesPill.height
        favoritesTab.frame = CGRect(x: left - o.x, y: y - o.y + DewSidebarSpacing.current.titleHeight / 2 - 29,
                                    width: columnWidth, height: tabH)
        favoritesTab.needsLayout = true
      }
      favoritesTab.syncDropFrame(visible: showTab)
    }
    LayerMotion.set(workspaceTitle, frame: CGRect(x: left - o.x, y: y - o.y, width: columnWidth, height: RowSize.title),
                        animation: layoutMotion)
    // On the title's own curve: the favorites coming in for a drag slide it with the list.
    if let rowTitle { LayerMotion.set(rowTitle, frame: workspaceTitle.frame, animation: layoutMotion) }
    y += RowSize.title
    // With the Pinned section (Classic sidebar off) the line is the list's row (`.actions`), and the title keeps
    // `titleToList` from the list; with it on, as before: 10 pt to the fixed row above the list.
    let pinnedSection = shown.pinnedSection
    // No workspace at all (SidebarView's `if let workspace … else`): no page column (title, line, list, card), only the
    // row's pinned "+" or nothing. (`hasWorkspace` is kept by `updateWorkspace`; the column's workspace is nil only then.)
    let lists = hasWorkspace
    workspaceTitle.isHidden = !lists
    rowTitle?.isHidden = !lists
    list.isHidden = !lists
    updateCard?.isHidden = !lists
    actionsRow.isHidden = pinnedSection || !lists
    if pinnedSection {
      y += shown.titleToList
    } else {
      y += Self.titleToActions
      let actionsHeight = TabListRowMetrics.actionsHeight
      LayerMotion.set(actionsRow, frame: CGRect(x: left - o.x, y: y - o.y, width: columnWidth, height: actionsHeight), animation: layoutMotion)
      // `actionsToFirstPage` (8 pt) under the 22 pt row, less the first row's 2 pt above its pill (it was 4: the list sat
      // 4 pt high).
      y += actionsHeight + Self.actionsToFirstPage - RowSize.gap / 2
    }
    let bleed = TabListContainerView.bleed
    layoutBottomRow(left: left, width: columnWidth, y: c.maxY - 8 - SidebarCornerButton.cell)
    // No workspace with the row on: the "+" with its 3 pt padding at the top-left, 8 pt in and at the column's top
    // (SidebarView's leading `VStack`).
    if let plus = pinnedPlus {
      let x = onRight ? c.maxX - 8 - Metrics.workspaceTilePitch : c.minX + 8
      plus.frame = CGRect(x: x, y: top, width: Metrics.workspaceTilePitch, height: Metrics.workspaceTilePitch)
    }
    // The player card under the list, 8 pt below it.
    var bottom = slotBottom(c)
    if let card = nowPlaying {
      let place = cardFrame(card)
      card.layoutMotion = layoutMotion
      LayerMotion.set(card, frame: place, animation: layoutMotion)
      card.layoutSubtreeIfNeeded()
      card.layoutMotion = nil
      bottom = place.minY - 8
    }
    if let card = updateCard {
      let place = updateCardFrame(below: bottom)
      LayerMotion.set(card, frame: place.offsetBy(dx: -o.x, dy: -o.y), animation: layoutMotion)
      bottom = place.minY - 8
    }
    // With the workspace column and no card or bottom row beneath the list, keep the pinned New Page row's pill
    // (`RowSize.pillInset` above `list.maxY`) level with the workspace column's last tile (`slotBottom(c) - cardBottomInset`).
    if nowPlaying == nil, updateCard == nil, !shown.rowOn, !showsBottomRow {
      bottom = slotBottom(c) - Self.cardBottomInset + RowSize.pillInset
    }
    LayerMotion.set(list, frame: CGRect(x: left - bleed - o.x, y: y - o.y, width: columnWidth + 2 * bleed, height: max(0, bottom - y)),
                        animation: layoutMotion)
    registerList()
    reportFrame()
  }

  /// The list becomes the window's (`app.dragController.tabList`) once it has its place, at the sidebar's first layout.
  /// Made with the window, before that, its clip is 0 pt tall: Tips, asking whether the list overflows as the new
  /// window's first page opens, heard yes and opened Clear's hint ("Clean slate") for a window that hasn't one page too
  /// many.
  private var listRegistered = false
  private func registerList() {
    guard !listRegistered, list.frame.height > 0 else { return }
    listRegistered = true
    list.layoutSubtreeIfNeeded()
    app.dragController.tabList = controller
  }

  /// `TabListTable.makeList`: a scroll view and its table, both driven by `controller`.
  private static func makeList(_ controller: TabListController) -> (NSScrollView, NSTableView) {
    let scroll = NSScrollView()
    scroll.contentView = TabListClipView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.hasHorizontalScroller = false
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsets(top: 0, left: TabListContainerView.bleed, bottom: 0, right: TabListContainerView.bleed)
    scroll.verticalScrollElasticity = .allowed
    let table = TabListNSTableView()
    // A dragged page's edge scroll reads the rows, not the frame a re-tile mid-fade leaves stale (TabListController's
    // `scrollRoomHeight`).
    table.scrollsByRows = true
    // The table, its rows and cells, and the scroll area round it in the accessibility tree (`TabListNSTableView`, not
    // flattened: ScrollArea > Table > Row > Cell > the row's buttons).
    table.wantsLayer = true
    table.headerView = nil
    table.backgroundColor = .clear
    table.intercellSpacing = .zero
    table.selectionHighlightStyle = .none
    table.gridStyleMask = []
    table.style = .plain
    table.usesAutomaticRowHeights = false
    table.focusRingType = .none
    table.allowsEmptySelection = true
    table.allowsColumnSelection = false
    let column = NSTableColumn(identifier: .init("rows"))
    column.resizingMask = .autoresizingMask
    table.addTableColumn(column)
    table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    table.dataSource = controller
    table.delegate = controller
    scroll.documentView = table
    return (scroll, table)
  }
}

/// SidebarView.swift's `NewWorkspaceButton(hasWorkspaces: false, pinned: true)`, in AppKit: with the workspace row on and no
/// workspace yet, the "+" tile (`NewWorkspaceTile`, "Create your first workspace", `workspace.create`) in its 3 pt padding.
/// A click (or VoiceOver's press) makes a workspace and edits its name; a page dragged over it lights it. It owns the "+"
/// drop target, pinned (it never scrolls), while it's on screen, and lets go of it only while it's still its own. Its
/// tooltip ("Create your first workspace" and ⌘'s keys, on its right) is made on first hover.
@MainActor
final class PinnedNewWorkspaceButton: NSView {
  private let app: AppState
  private let tile = NewWorkspaceTile()
  private var tip: ToolTip?
  /// Its own, as the "+" drop target's owner (`registerNewWorkspaceButton`).
  private let owner = UUID()
  private var registeredFrame: CGRect?
  private var dropFramePending = false
  private var observation: StateObservation?
  /// `SidebarUIState.dropFramesLive` as last seen, and a drag that can use the frame just started: it's written once,
  /// moved or not.
  private var framesLive = false
  private var writeOnce = false

  /// What the tile shows, read in the observation: the palette's colors, `isHighlighted` (a dragged page
  /// over the "+"), `app.sidebar.isDragging`, and the sidebar showing (`.pulsing(pulse && sidebarShown)`); and whether
  /// its drop frame follows (`dropFramesLive`).
  private struct Shown: Equatable {
    var colors = NewWorkspaceTile.Colors()
    var highlighted = false
    var sidebarDragging = false
    var sidebarVisible = false
    var framesLive = false
    init() {}
    @MainActor init(_ app: AppState) {
      colors = NewWorkspaceTile.Colors(app.palette)
      highlighted = app.sidebar.tabDrag?.hoveredTarget == .newWorkspaceButton
      sidebarDragging = app.sidebar.isDragging
      sidebarVisible = app.layout.sidebarVisible
      framesLive = app.sidebar.dropFramesLive
    }
  }

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(tile)
    tile.action = { [weak app] in app?.actions.createWorkspace(title: "", icon: "", editTitle: true) }
    tile.onFirstHover = { [weak self] event in self?.makeTip(event) }
    // E2E: the "+" as it is now, outside a drag too (`sidebar.newWorkspaceButton.pinned`, read by
    // `AppState.e2eDropFrames`).
    ViewAnchors.tag(tile, "sidebar.newWorkspaceButton.pinned")
    observation = StateObservation(value: { [weak self] in self.map { Shown($0.app) } ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      let shown = Shown(self.app)
      self.show(shown)
      if shown.framesLive, !self.framesLive { self.writeOnce = true }
      self.framesLive = shown.framesLive
      // The sidebar sliding in or away moves it: its frame again once it's been placed (during a drag).
      self.reportDropFrameSoon()
    })
    show(Shown(app))
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// `hasWorkspaces: false`: the pulse, its half chip and the accent "+".
  private func show(_ shown: Shown) {
    tile.show(NewWorkspaceTile.Shown(colors: shown.colors, pulse: true, pulsing: shown.sidebarVisible,
                                     highlighted: shown.highlighted, sidebarDragging: shown.sidebarDragging))
  }

  /// `.dewToolTip([…], side: .trailing)`, made as the pointer first comes onto it.
  private func makeTip(_ event: NSEvent) {
    guard tip == nil else { return }
    let made = ToolTip(on: tile, app: app, side: .trailing) { [weak self] in
      guard let self else { return [] }
      return [DewToolTip("Create your first workspace", shortcut: self.app.keycaps(.createWorkspace))]
    }
    tip = made
    made.mouseEntered(with: event)
  }

  override func layout() {
    super.layout()
    // `.padding(3)` round the 38 pt tile.
    tile.frame = bounds.insetBy(dx: 3, dy: 3)
    reportDropFrameSoon()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { unregisterDropFrame() } else { reportDropFrameSoon() }
  }

  /// The geometry reader's `onAppear` / `onChange`, on the next turn (never inside a layout: `dropFrames` is app state):
  /// the tile's frame (the padding's, inset by 3) in the window's top-left coordinates. Written as it appears; after
  /// that only while `SidebarUIState.dropFramesLive` (a drag, or `DEW_DROP_FRAMES_ALWAYS=1`) when it moved, and once as
  /// the drag starts (as the column's: `SidebarDropFrameClosures.runs`).
  func reportDropFrameSoon() {
    guard !dropFramePending else { return }
    dropFramePending = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.dropFramePending = false
      let live = self.app.sidebar.dropFramesLive
      let once = self.writeOnce && live
      self.writeOnce = false
      let appeared = self.registeredFrame != nil
      guard live || !appeared, let window = self.window, let content = window.contentView else { return }
      let r = self.tile.convert(self.tile.bounds, to: nil)
      let frame = CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
      guard !appeared || once || frame != self.registeredFrame
              || self.app.sidebar.dropFrames.newWorkspaceButtonOwner != self.owner else { return }
      if appeared { SidebarDropFrameClosures.runs &+= 1 }
      self.registeredFrame = frame
      self.app.sidebar.dropFrames.registerNewWorkspaceButton(frame, pinned: true, owner: self.owner)
    }
  }

  /// `onDisappear`: it clears the target only while it's still its own.
  private func unregisterDropFrame() {
    registeredFrame = nil
    guard app.sidebar.dropFrames.newWorkspaceButtonOwner == owner else { return }
    app.sidebar.dropFrames.unregisterNewWorkspaceButton(owner: owner)
  }
}

/// A sentinel animation's end (`Sidebar.afterMotion`): its stop, finished or removed, runs `land` on the main thread.
private final class MotionEnd: NSObject, CAAnimationDelegate {
  private let land: @MainActor @Sendable () -> Void
  init(_ land: @escaping @MainActor @Sendable () -> Void) { self.land = land }
  func animationDidStop(_ anim: CAAnimation, finished flag: Bool) {
    let land = self.land
    MainActor.assumeIsolated { land() }
  }
}
