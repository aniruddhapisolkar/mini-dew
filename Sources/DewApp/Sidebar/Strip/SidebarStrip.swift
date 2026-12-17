import AppKit
import DewCore

/// The sidebar as a strip across the window's top or bottom (`SidebarPlacement.top`, `.bottom`): one row of even pills,
/// one per page with its subpages and one per folder (`SidebarStripItems`), a folder's pages in its drawer.
/// With the workspace column on (Classic sidebar), the workspaces and the favorites stay on the left in a rail
/// (`SidebarRail`); with the workspace row, the workspace's chip and the favorites (in a carved-in well) start the strip.
/// It ends with the sidebar's own buttons (Ask Dew and Lazy Search by default) and ☰; + follows the last pill.
///
/// At the top, docked, it takes the window's top (the stoplights at its start) and the title row and the pages start
/// under it; floating, it comes as a panel, 4 pt in, with the title row under it, from the top edge's one reveal
/// (`EdgeRevealController`). Hidden, it waits above the window, the rail past its left edge: never removed, so it moves in
/// and out as one. The bottom mirrors it: the window's bottom, a panel 4 pt in from the bottom edge, below the window
/// when hidden, its drawers opening upward; the title row (with the stoplights) stays at the top on its own. The root
/// holds it in the column's place while the sidebar is a strip (`RootView.updateSidebarKind`).
@MainActor
final class SidebarStrip: NSView {
  private let app: AppState
  /// The panel: its shadow and glass while floating, the row in it.
  private let panel = Panel()
  private let panelShadow = CardShadow(style: .floatingSidebar)
  private let panelBackground: FloatingPanel
  let row: StripRow
  private let rail: SidebarRail
  /// Docked (not floating) when it was last on screen. Hidden, it keeps that: a docked strip slides out as itself, not
  /// turning into the floating panel on the way (hiding it makes it floating in the same change), and the rail with it.
  private var shownDocked: Bool?
  private var laidDocked: Bool?
  private var observations: [StateObservation] = []
  /// The open drop-down (☰'s list; `SidebarUIState.stripDropDown`).
  private let dropDown: StripDropDown
  /// The open drawer (Drawer), hanging from its pill over the page, clipped where the pills' row starts.
  private let drawerClip = StripPagesList.Flipped()
  private let drawer: StripDrawer
  /// The favorites the well has no room for, open from its "+N" tile (`StripFavoritesDrawer`), and where it hangs from.
  private let favoritesDrawer: StripFavoritesDrawer
  private var favoritesDrawerOpen = false
  private var moreFavoritesAnchor: CGRect?
  private var moreFavorites: [BrowserTab] = []
  private var windowSize: CGSize = .zero
  /// The bottom strip: its drawer hangs above its pill.
  private var atBottom = false
  /// On screen (not waiting above the window).
  private(set) var isShownOnScreen = false
  /// A click outside the open drawer closes it (`watchOutsideClick`).
  private var outsideClickMonitor: Any?
  /// A press on a pill, a favorite or the rail while a drawer was open: its release decides, unless something was
  /// dragged meanwhile (`outsideClick`).
  private var outsidePress: (open: UUID, lift: UInt64, dragged: Bool)?

  init(app: AppState) {
    self.app = app
    panelBackground = FloatingPanel(app: app)
    // Revealed from the top edge it reads as the docked strip: the frame's own picture under its glass, not the page.
    panelBackground.showsFramePicture = true
    row = StripRow(app: app)
    rail = SidebarRail(app: app)
    rail.isHidden = true
    dropDown = StripDropDown(app: app)
    drawer = StripDrawer(app: app, drag: row.drag)
    favoritesDrawer = StripFavoritesDrawer(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(rail)
    addSubview(panel)
    drawerClip.wantsLayer = true
    drawerClip.clipsToBounds = true
    drawerClip.layer?.masksToBounds = true
    drawerClip.isHidden = true
    drawerClip.addSubview(drawer)
    // Under the strip's panel: a pill dragged over the drawer stays on top of it.
    addSubview(drawerClip, positioned: .below, relativeTo: panel)
    drawer.space = row
    drawer.heightChanged = { [weak self] in self?.placeDrawer() }
    // Under the strip's panel, as a folder's drawer.
    favoritesDrawer.isHidden = true
    addSubview(favoritesDrawer, positioned: .below, relativeTo: panel)
    favoritesDrawer.close = { [weak self] in self?.setFavoritesDrawer(open: false) }
    favoritesDrawer.keepsClicks = { [weak self] in
      guard let self, let anchor = self.moreFavoritesAnchor else { return nil }
      return self.row.convert(anchor, to: nil)
    }
    panel.wantsLayer = true
    panel.addSubview(panelShadow)
    panel.addSubview(panelBackground)
    panel.addSubview(row)
    row.owner = self
    rail.drag = row.drag
    dropDown.anchor = { [weak self] id in self?.row.dropDownAnchor(id) }
    dropDown.host = self
    dropDown.drag = row.drag
    dropDown.space = row
    // Today's `.uiAnchor("sidebar")` on the strip (its frame where it is: docked, the panel, or above the window).
    ViewAnchors.anchor(panel, "sidebar")
    // A drop-down open holds a hover-revealed strip out, as a popover holds the floating sidebar (`showingStripDropDown`).
    // Another workspace has other pills, and a strip that goes (a placement switch) holds nothing.
    // The hold follows what's really open: ☰'s list, or a drawer whose folder or page is still a pill (one deleted, emptied
    // or moved away takes its drawer and its hold with it).
    app.layout.showingStripDropDown = app.stripHoldsOut
    observations.append(StateObservation(value: { [weak app] in app.map { DropDownKey(open: $0.sidebar.stripDropDown, drawer: $0.stripDrawerItem?.id) } },
                                         changed: { [weak self] _ in
      guard let self else { return }
      let app = self.app
      if let open = app.sidebar.stripDropDown, open != SidebarUIState.stripAllPagesID, app.stripDrawerItem == nil {
        app.sidebar.stripDropDown = nil
      }
      app.layout.showingStripDropDown = app.stripHoldsOut
      // Only ☰'s list is a drop-down: a pill's opens its drawer.
      let open = self.app.sidebar.stripDropDown
      self.dropDown.update(open: open == SidebarUIState.stripAllPagesID ? open : nil)
    }))
    // The drawer follows its pill (the row scrolling, reordering, the window resizing) and comes and goes with it.
    observations.append(StateObservation(value: { [weak self] in self?.drawerKey() ?? DrawerKey() }, changed: { [weak self] _ in
      self?.placeDrawer()
    }))
    observations.append(StateObservation(value: { [weak app] in app?.currentWorkspace?.id }, changed: { [weak self] _ in
      self?.cancelDragForWorkspaceSwitch()
    }))
    // A link or a file dropped on the visible page list (pills row, open drawer or All Pages list) opens it as a page, as
    // the column's list does (`Sidebar`). Those views register for the drag and hand it here (`dropTarget`), not the
    // strip: AppKit gives a drag to the frontmost registered view under the pointer whatever its `hitTest` says, so the
    // strip, as big as the window, would take every file dragged over the page and the page would never get it. The
    // drawers and the All Pages list register their panels (`StripDropPanel`), not their frames with the shadow's room.
    // Pointer action: sidebar-drop
    panel.registerForDraggedTypes(Self.dropTypes)
  }

  /// What the pills row, a drawer and the All Pages list take from another app or a page.
  static let dropTypes: [NSPasteboard.PasteboardType] = [.URL, .fileURL]

  /// The strip that `view`'s drops go to: the pills row's panel and the drawers' and All Pages list's panels hand theirs
  /// to it.
  static func dropTarget(of view: NSView) -> SidebarStrip? {
    var v = view.superview
    while let next = v, !(next is SidebarStrip) { v = next.superview }
    return v as? SidebarStrip
  }

  // MARK: Workspace switch drag cancellation

  /// Ends any active strip-origin drag on workspace switch (locally or while handed off). When invoked synchronously
  /// before `followPair` (`beforeFollowPair: true`), closes only the drag's own provisional hover split so the
  /// destination workspace applies its real pair and keeps any pre-existing `beforePair` snapshot untouched (2026-12-07).
  func cancelDragForWorkspaceSwitch(to workspace: Workspace? = nil, beforeFollowPair: Bool = false) {
    app.sidebar.stripDropDown = nil
    app.layout.showingStripDropDown = false
    guard row.drag.lifted != nil, !row.drag.isExternal else { return }
    let hadHover = row.drag.openedHover || (row.drag.handedOff && app.sidebar.tabDrag?.openedSplitScreenForDrag == true)
    if beforeFollowPair {
      if row.drag.handedOff, app.sidebar.isDragging, !app.dragController.isCommitting {
        app.dragController.finish(preservingPanel: !hadHover)
      }
      row.drag.cancel(closingHoverOnly: true)
      return
    }
    let target = workspace ?? app.currentWorkspace
    let destinationPaired = target.map { ws in
      !ws.isAgents && ws.primaryTab.flatMap { ws.attachedSide(of: $0) }.map { $0 === ws.secondaryTab } == true
    } ?? false
    if destinationPaired {
      if app.rightPanel.showHover { app.rightPanel.showHover = false }
      if row.drag.handedOff, app.sidebar.isDragging, !app.dragController.isCommitting {
        app.dragController.finish(preservingPanel: true)
      }
      row.drag.cancel(preservingHoverSplit: true, closingHoverOnly: true)
    } else {
      if row.drag.handedOff, app.sidebar.isDragging, !app.dragController.isCommitting {
        app.dragController.finish(preservingPanel: !hadHover)
      }
      row.drag.cancel(closingHoverOnly: true)
    }
  }

  // MARK: Links and files dropped on the visible page list

  /// Visible (unclipped) drawer panel rectangle in `self` coordinates (flipped, top-left), nil when hidden or clipped away.
  private var visibleDrawerPanelRect: CGRect? {
    guard !drawerClip.isHidden, !drawer.isHiddenOrHasHiddenAncestor else { return nil }
    let panelRect = drawer.convert(drawer.bounds.insetBy(dx: 16, dy: 16), to: self)
    let visible = panelRect.intersection(drawerClip.frame).intersection(bounds)
    return visible.isNull || visible.isEmpty ? nil : visible
  }

  /// Over the visible pills row, unclipped drawer panel or open All Pages list with URL/file data: a copy cursor
  /// (even in Agents, matching `Sidebar`).
  private func externalDrop(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard isShownOnScreen,
          sender.draggingPasteboard.types?.contains(where: { $0 == .URL || $0 == .fileURL }) == true else { return [] }
    let point = convert(sender.draggingLocation, from: nil)
    if !row.pills.isHiddenOrHasHiddenAncestor {
      let pillsRect = row.pills.convert(row.pills.bounds, to: self).intersection(bounds)
      if !pillsRect.isNull, pillsRect.contains(point) { return .copy }
    }
    if let drawerRect = visibleDrawerPanelRect, drawerRect.contains(point) { return .copy }
    if let listRect = dropDown.visiblePanelRectInHost, listRect.contains(point) { return .copy }
    return []
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { externalDrop(sender) }
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { externalDrop(sender) }

  /// Each dropped link or file becomes a shown Main page in pasteboard order; Agents refuses at perform time.
  // Pointer action: sidebar-drop
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard externalDrop(sender) != [] else { return false }
    let workspace = app.currentWorkspace
    // Agents' pages are its threads': a link dropped there opens nothing.
    guard workspace?.isAgents != true else { return false }
    let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
    for url in urls { app.actions.createTab(in: workspace, url: url, switchToTab: true) }
    return true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }

  /// Only its rail and its panel take the pointer; the rest of the window's area it spans is the shell's.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let hit = super.hitTest(point), hit !== self, hit !== drawerClip else { return nil }
    // Fading out with Reduce Motion (`EdgeFade`), where it still shows: no clicks, as a slide out takes none.
    if panelFade.away != nil, hit.isDescendant(of: panel) { return nil }
    // Sliding out with its frame still in the window (`slidingOut`): no clicks, as when its frame went at once.
    if slidingOut != nil, hit.isDescendant(of: panel) { return nil }
    if railFade.away != nil, hit.isDescendant(of: rail) { return nil }
    return hit
  }

  /// Gone from the window (the sidebar back to a column): it holds nothing (`.onDisappear`).
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow != nil {
      app.dragController.strip = self
      watchOutsideClick()
    } else {
      if app.dragController.strip === self { app.dragController.strip = nil }
      dropDown.update(open: nil)
      app.layout.showingStripDropDown = false
      row.drag.stopWatchingEscape()
      if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
      outsideClickMonitor = nil
      outsidePress = nil
      // Gone mid-drag (the sidebar back to a column): its drag goes with it, never dropped later by a stray release, and
      // its monitors with it — including a strip-origin drag currently handed off to `DragController` (2026-12-06).
      if row.drag.lifted != nil {
        if !row.drag.isExternal, row.drag.handedOff, app.sidebar.isDragging, !app.dragController.isCommitting {
          app.dragController.finish()
        }
        row.drag.cancel()
      }
      // No exit comes for the pointer it had over it: it no longer counts as over the sidebar, nor over its drawer (whose
      // shield would keep the window's pages from every move: `AppState.updateMouseShield`).
      if app.layout.hoveringLeftPanel { app.layout.hoveringLeftPanel = false }
      drawer.forget()
    }
  }

  /// Fixed vertical tile frames of the docked rail's favorites in window top-left coordinates.
  var railFavoriteTileFrames: [CGRect] { rail.favoriteTileFrames }

  /// Whether `point` (window top-left) lies inside the visible docked workspace/favorites rail.
  func railContains(windowTopLeft point: CGPoint) -> Bool {
    guard !rail.isHidden, rail.isShownOnScreen, let window, let content = window.contentView else { return false }
    let r = rail.convert(rail.bounds, to: nil)
    let rect = CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
    return rect.contains(point)
  }

  /// The visible strip, drawer or current chooser (window top-left), for incoming title and rail favorite drags.
  /// Uncovered eligible pane/attach cards win in the slop outside those surfaces (2026-12-07).
  func containsStripOrDrawer(windowTopLeft point: CGPoint, externalPage: BrowserTab? = nil) -> Bool {
    guard isShownOnScreen, let window, let content = window.contentView else { return false }
    let size = content.bounds.size
    guard point.x >= 0, point.y >= 0, point.x <= size.width, point.y <= size.height else { return false }
    if row.drag.isExternalActive,
       row.drag.pageOffer(at: row.convert(CGPoint(x: point.x, y: size.height - point.y), from: nil)) != nil { return true }
    let p = panel.convert(panel.bounds, to: nil)
    let panelRect = CGRect(x: p.minX, y: size.height - p.maxY, width: p.width, height: p.height)
    if panelRect.contains(point) { return true }
    if let drawerRect = visibleDrawerPanelRect {
      let d = convert(drawerRect, to: nil)
      let visibleInWindow = CGRect(x: d.minX, y: size.height - d.maxY, width: d.width, height: d.height)
      if visibleInWindow.contains(point) { return true }
    }
    let overExternalCard = externalPage.map { StripDrag.hitsExternalPageTarget($0, atWindowTopLeft: point, app: app) } == true
    guard !overExternalCard else { return false }
    let slop = StripDrag.backOnStripSlop
    return atBottom
      ? point.x >= panelRect.minX && point.x <= panelRect.maxX && point.y >= panelRect.minY - slop && point.y <= panelRect.maxY
      : point.x >= panelRect.minX && point.x <= panelRect.maxX && point.y >= panelRect.minY && point.y <= panelRect.maxY + slop
  }

  /// With Reduce Motion, the strip's and the rail's crossfades where they show in place of their slides (design rule M7).
  private let panelFade = EdgeFade()
  private let railFade = EdgeFade()

  /// The panel sliding out past the window's edge as it hides (`slideOut`): its frame stays where it showed while its
  /// layer slides (`LayerMotion.slide`, `keys`), and goes to `to` when the slide ends. Moved there at once, AppKit drew
  /// none of its words on the way (out of the window, their visible rect was empty): only its pills, icons and band slid
  /// out, the workspace's name, the pages' titles and Ask Dew's blank.
  private var slidingOut: (to: CGRect, keys: [String])?
  /// Counts slides, so a slide's end that comes after it was handed back or followed by another does nothing.
  private var slides = 0

  /// The panel slides out toward `target` with its frame left in the window, and takes `target` once the slide ends (on
  /// the layer's clock, which developer mode's Slow motion slows: `LayerMotion.after`).
  private func slideOut(to target: CGRect, motion: Animation?) {
    guard let layer = panel.layer, let keys = LayerMotion.slide(panel, toward: target, animation: motion) else {
      return LayerMotion.set(panel, frame: target, animation: nil)
    }
    slides &+= 1
    let slide = slides
    slidingOut = (target, keys)
    LayerMotion.after(motion, on: layer) { [weak self] in self?.endSlide(slide) }
  }

  /// The slide out done: the panel's frame goes where its layer slid to.
  private func endSlide(_ slide: Int) {
    guard slide == slides, let sliding = slidingOut else { return }
    slidingOut = nil
    LayerMotion.set(panel, frame: sliding.to, animation: nil)
    if let layer = panel.layer {
      LayerMotion.stop(layer, "position")
      LayerMotion.stop(layer, "bounds.size")
    }
  }

  /// A slide out under way handed back as the frame motion it was: the frame at its end, the rest of the way still to
  /// run from where it's drawn, for a motion added after (the strip coming back) to add on top of.
  private func handBackSlide() {
    guard let sliding = slidingOut else { return }
    slidingOut = nil
    slides &+= 1
    LayerMotion.handBack(panel, slide: sliding.keys, to: sliding.to)
  }

  /// Laid out from the shell's geometry, on its change's curve (called inside the root's layout: stored state only). With
  /// Reduce Motion the change comes with no `motion` and a `fade` (`Motion.sidebarChange`): the strip and its rail
  /// crossfade where they show instead of sliding.
  func place(_ geometry: ShellGeometry, motion: Animation?, fade: Animation? = nil) {
    frame = CGRect(origin: .zero, size: geometry.input.windowSize)
    windowSize = geometry.input.windowSize
    defer { placeDrawer(); dropDown.reposition() }
    let shown = geometry.stripShown
    let docked = shown ? geometry.input.sidebarDocked : (shownDocked ?? geometry.input.sidebarDocked)
    if shown { shownDocked = geometry.input.sidebarDocked }
    let strip = docked ? geometry.dockedStrip : geometry.floatingStrip
    let radius = ShellGeometry.floatingSidebarCornerRadius(windowCornerRadius: geometry.input.windowCornerRadius)
    let reach = Sidebar.shadowReach
    // A placement swapped while off screen is at once.
    let swapped = laidDocked != nil && laidDocked != docked
    laidDocked = docked
    let insideMotion = swapped && !shown ? nil : motion
    let atBottom = geometry.stripAtBottom
    self.atBottom = atBottom
    row.drag.atBottom = atBottom
    dropDown.opensUp = atBottom
    let y = shown ? strip.minY : atBottom ? windowSize.height + reach : -(strip.maxY + reach)
    let target = CGRect(x: strip.minX, y: y, width: strip.width, height: strip.height)
    // A slide out under way goes on while it still goes there; anything else hands it back first as the frame motion it
    // was (`LayerMotion.handBack`), so the strip turns from where it's drawn.
    let slidesOn = fade == nil && !shown && !swapped && slidingOut?.to == target
    if !slidesOn { handBackSlide() }
    if let fade {
      panelFade.move(panel, to: target, shown: shown, wasShown: isShownOnScreen, fade: fade)
    } else if !slidesOn {
      panelFade.end(panel)
      if swapped && !shown {
        LayerMotion.set(panel, frame: CGRect(x: target.minX, y: panel.frame.minY, width: target.width, height: target.height), animation: nil)
      }
      if !shown && isShownOnScreen && !swapped {
        slideOut(to: target, motion: motion)
      } else {
        LayerMotion.set(panel, frame: target, animation: motion)
      }
    }
    let local = CGRect(origin: .zero, size: strip.size)
    let floating = !docked
    panelBackground.isHidden = !floating
    panelShadow.isHidden = !floating
    if floating {
      panelBackground.cornerRadius = radius
      LayerMotion.set(panelBackground, frame: local, animation: insideMotion)
      panelShadow.frame = local
      panelShadow.show([CardShadow.Card(rect: local, cornerRadius: radius, coverRadius: radius)], animation: insideMotion)
    }
    row.place(floating: floating, showsWorkspaces: floating || geometry.rail == nil, shown: shown, atBottom: atBottom,
              holdsBarButtons: geometry.stripHoldsTopBarButtons, size: strip.size, motion: insideMotion)
    // The rail is a docked strip's: laid out whenever the workspace column is on, out of the window otherwise.
    if let railRect = geometry.rail {
      let railShown = shown && geometry.input.sidebarDocked
      rail.isHidden = false
      let x = railShown ? railRect.minX : -(railRect.maxX + reach)
      let nextRailFrame = CGRect(x: x, y: railRect.minY, width: railRect.width, height: railRect.height)
      let railMoved = rail.frame != nextRailFrame
      if let fade {
        railFade.move(rail, to: nextRailFrame, shown: railShown, wasShown: rail.isShownOnScreen, fade: fade) { [weak rail] in rail?.frameMoved() }
      } else {
        railFade.end(rail)
        LayerMotion.set(rail, frame: nextRailFrame, animation: motion)
      }
      rail.isShownOnScreen = railShown
      if railMoved { rail.frameMoved() }
    } else {
      rail.isHidden = true
      rail.isShownOnScreen = false
    }
    panel.shown = shown
    if shown != isShownOnScreen {
      isShownOnScreen = shown
      if !shown { DispatchQueue.main.async { [weak self] in self?.row.resetHover() } }
    }
  }

  /// ☰'s list closed a moment ago (`StripDropDown.justClosed`).
  func dropDownJustClosed(_ id: UUID) -> Bool { dropDown.justClosed(id) }

  private struct DropDownKey: Equatable {
    var open: UUID?
    var drawer: UUID?
  }

  private struct DrawerKey: Equatable {
    var item: UUID?
    var anchor: CGRect?
  }

  /// A row held at the open drawer's top or bottom scrolls it (`StripDrawer.autoscroll`); the drag's pointer, strip space.
  func autoscrollDrawer(at point: CGPoint) { drawer.autoscroll(at: point) }

  private func drawerKey() -> DrawerKey { DrawerKey(item: app.stripDrawerItem?.id, anchor: row.drag.drawerAnchor) }

  /// The well's "+N" tile pressed: its drawer opens (a folder's drawer or ☰'s list closes), or closes.
  func toggleFavoritesDrawer() {
    setFavoritesDrawer(open: !favoritesDrawerOpen)
  }

  private func setFavoritesDrawer(open: Bool) {
    guard open != favoritesDrawerOpen else { return }
    favoritesDrawerOpen = open
    if open, app.sidebar.stripDropDown != nil { app.sidebar.stripDropDown = nil }
    placeFavoritesDrawer()
  }

  /// The row's well, laid out: where its "+N" tile is (row space) and the favorites it left off; nil and none when they
  /// all fit (an open drawer closes then).
  func favoritesOverflow(anchor: CGRect?, tabs: [BrowserTab]) {
    moreFavoritesAnchor = anchor
    moreFavorites = tabs
    if anchor == nil, favoritesDrawerOpen { favoritesDrawerOpen = false }
    placeFavoritesDrawer()
  }

  /// The favorites' drawer under its "+N" tile (above it at the bottom), as a folder's under its pill (`placeDrawer`),
  /// kept inside the window.
  private func placeFavoritesDrawer() {
    let open = favoritesDrawerOpen && isShownOnScreen && moreFavoritesAnchor != nil && app.sidebar.stripDropDown == nil
    if !open, favoritesDrawerOpen, app.sidebar.stripDropDown != nil { favoritesDrawerOpen = false }
    row.setMoreFavoritesOpen(open)
    favoritesDrawer.setShown(open)
    guard open, let anchor = moreFavoritesAnchor else { return }
    favoritesDrawer.favorites = moreFavorites
    let tile = convert(anchor, from: row)
    let room = StripFavoritesDrawer.room
    let width = StripFavoritesDrawer.width + 2 * room
    favoritesDrawer.maxHeight = (windowSize.height * 0.6).rounded()
    let height = favoritesDrawer.panelHeight + 2 * room
    let x = max(8, min(tile.minX, windowSize.width - StripFavoritesDrawer.width - 8)) - room
    let y = atBottom ? tile.minY - 6 + room - height : tile.maxY + 6 - room
    favoritesDrawer.frame = CGRect(x: x, y: y, width: width, height: height)
    favoritesDrawer.needsLayout = true
  }

  /// The open drawer under its pill: as far along as its pill (kept inside the window), clipped where the pills' row
  /// starts, so it follows its pill off that end as the row scrolls; gone with a pill scrolled past the row's end.
  private func placeDrawer() {
    placeFavoritesDrawer()
    let drag = row.drag
    guard isShownOnScreen, app.stripDrawerItem != nil, let anchor = drag.drawerAnchor, anchor.minX < drag.pillsRect.maxX - 4 else {
      if !drawerClip.isHidden { drawer.forget() }
      drawerClip.isHidden = true
      return
    }
    drawerClip.isHidden = false
    let pill = convert(anchor, from: row)
    let pills = convert(drag.pillsRect, from: row)
    let room: CGFloat = 16
    drawer.maxHeight = (windowSize.height * 0.6).rounded()
    let width = StripDrawer.width + 2 * room
    let height = drawer.panelHeight + 2 * room
    let x = min(pill.minX, windowSize.width - StripDrawer.width - 8)
    // Cut where the row starts only as its pill scrolls off there; kept inside a narrow window, it may start left of it.
    let clipStart = (pill.minX >= pills.minX ? min(pills.minX, x) : pills.minX) - room
    // Its shadow reaches further down than the drawer's own margin: the clip leaves it room (it was cut off in a band).
    // At the bottom it hangs above its pill, 6 pt up, its shadow falling over the strip.
    let clipTop = atBottom ? pill.minY - 6 + room - height : pill.maxY + 6 - room
    drawerClip.frame = CGRect(x: clipStart, y: clipTop, width: max(0, windowSize.width - clipStart),
                              height: height + Self.drawerShadowRoom)
    drawer.frame = CGRect(x: x - room - clipStart, y: 0, width: width, height: height)
    drawer.needsLayout = true
    drawer.layoutSubtreeIfNeeded()
  }

  /// How far past the drawer's own margin its shadow (`CardShadow.floatingSidebar`) reaches.
  private static let drawerShadowRoom: CGFloat = 24

  /// The panel: no accessibility elements while it waits above the window (`.accessibilityHidden(!shown)`).
  final class Panel: NSView {
    var shown = false
    override var isFlipped: Bool { true }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { SidebarStrip.dropTarget(of: self)?.draggingEntered(sender) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { SidebarStrip.dropTarget(of: self)?.draggingUpdated(sender) ?? [] }
    // Pointer action: sidebar-drop
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { SidebarStrip.dropTarget(of: self)?.performDragOperation(sender) ?? false }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { shown ? super.accessibilityChildren() : [] }
  }
}

/// The strip's row: [stoplights] [workspace chip] [favorites, in their well] [pinned pages] [pills…] [Side pills] [+] …
/// [the sidebar's buttons] [☰]. The sidebar's own buttons (Ask Dew and Lazy Search by default, the person's own with
/// them) are the strip's, as the column has them in its header: the title row under it keeps only the page's. At the
/// bottom there are no stoplights (they stay in the title row at the top).
@MainActor
final class StripRow: NSView, WindowMoveHolding {
  private let app: AppState
  weak var owner: SidebarStrip?
  private let chrome = TopBarChromeNSView()
  private let lights: TrafficLights
  private let chip: StripWorkspaceChip
  private var favoriteTiles: [StripFavoriteTile] = []
  private var placedFavoriteTiles: Set<UUID> = []
  /// More favorites than the well has room for (more "Favorite rows"): its last place, "+N", opens the rest in a drawer
  /// (`StripFavoritesDrawer`, `FavoriteStripFit`). Hidden with six or fewer.
  private lazy var moreFavorites: StripMoreFavoritesTile = {
    let tile = StripMoreFavoritesTile(app: app)
    tile.isHidden = true
    tile.pressed = { [weak self] in self?.owner?.toggleFavoritesDrawer() }
    addSubview(tile)
    return tile
  }()
  /// The favorites' well: the folder card's carved-in glass (`CardSlice`, recipe 4), 4 pt round their tiles,
  /// concentric with them (r14 round r10).
  private let favoritesWell = CardSlice()
  /// While a page it can take is dragged, the well is a drop area too, as the column's favorites are (one outline round
  /// the set, r13, 3 pt out, lit while the page is over it): let go there, as on "Favorite".
  private let favoritesOutline = DropOutline()
  /// The sidebar's own buttons ("Your buttons": Ask Dew by default; `ButtonCluster(place: .sidebar)`).
  private let dewAgent: TopBarButton
  private let buttons: ButtonCluster
  private let buttonsProbe = AnchorHost()
  /// The title row's right-hand buttons while the strip is docked and on screen (`ShellGeometry.stripHoldsTopBarButtons`):
  /// focus mode, downloads, the side page's and the person's own (`ButtonCluster(place: .topBar)`), after the sidebar's
  /// buttons (Ask Dew) and before ☰, so the slim row under the strip keeps the page's title pill alone.
  private let focusMode = TopBarButton(symbol: "circle.circle", identifier: "topbar.focusMode")
  private let splitScreen = TopBarButton(symbol: BarButtons.sidePageSymbol, identifier: "topbar.splitScreen")
  private let downloads = TopBarButton(symbol: "arrow.down.circle", identifier: "topbar.downloads")
  /// Ask Dew moved into the top bar's place ("Your buttons").
  private let barDewAgent: TopBarButton
  private let barButtons: ButtonCluster
  private(set) var holdsBarButtons = false
  /// The row draws the title row's buttons: while it holds them, and while it slides out past the edge after it held
  /// them (they leave with it; the title row's set fades in meanwhile, `TopBar`). Laid out as it was, not given away.
  private var drawsBarButtons = false
  /// The bottom strip: no stoplights, its dragged pill kept over it and its drawer.
  private var atBottom = false
  let pills: StripPills
  /// The strip's drag (`StripDrag`): its pills', its drawer's, the dragged pill over them.
  let drag = StripDrag()
  /// The dragged pill, following the pointer over the rows (a divider's heading carried: its icon's card), and what it
  /// stands for.
  private var liftedPill: NSView?
  private var dropChoices: StripPillDropChoices?
  private var liftedID: UUID?
  /// The card behind it and the count on its corner, while it carries more than one page (`StripCarriedCount`).
  private var carriedCount: StripCarriedCount?
  /// The carried pill stepped aside from a held pill or row (`TabDragPreview`'s step).
  private var steppedAside = false
  /// The closed hand is pushed for this strip's drag (`setCarrying`).
  private var carrying = false
  /// The carried pill on its way into an icon (`landCarried`).
  private var landing: StripLandingFlight?
  /// The strip's + lit while what's carried is over it and it takes it (`StripDrag.overMainCreate`).
  private let createOutline = DropOutline()
  /// What the drag showed as its place the last time (`Destination`): a new one ticks.
  private var shownDestination: (lifted: UUID?, at: Destination) = (nil, Destination())
  private var dragObservation: StateObservation?
  private var feedbackObservation: StateObservation?
  /// With no favorite yet, while a page they can take is dragged from the strip, the favorites' place (after the chip)
  /// is their drop area, as the column's empty favorites show theirs (`Favorites.DropArea`): the star and "Favorite", short
  /// so the pills after it move along by little as the drag starts. With favorites, their well is the drop area (its
  /// outline).
  private let favoritesCell = StripDropTile(symbol: "star.fill", title: "Favorite", identifier: "strip.favorites.cell")
  /// A drawer's (or ☰'s) row dragged: "Favorite" and "Pin" at the strip's end, over its buttons (no use mid-drag), as the
  /// cells in the row would move the drawer's pill, and the drawer with it, from under the pointer. (With the workspace
  /// column on, the rail's favorites are the drop area: `RailFavorites`.)
  private let favoritesDrop = StripDropTile(symbol: "star.fill", title: "Favorite", identifier: "strip.favorites.drop")
  private let pinDrop = StripDropTile(symbol: "dew.pin.fill", title: "Pin", identifier: "strip.pin.drop")
  private let newPage = TopBarButton(symbol: "plus", identifier: "strip.newPage")
  private let allPages = TopBarButton(symbol: "list.bullet", identifier: "strip.allPages")
  /// Tidy and Clear (`StripTidyClear`): in the workspace chip's grown capsule while the pointer is on the chip and while
  /// Tidy works, gone while a pill is dragged.
  private let tidyClear: StripTidyClear
  /// The pointer is on the chip.
  private var tidyHovered = false
  private var toolTips: [ToolTip] = []
  private var observation: StateObservation?
  private var hoverArea: NSTrackingArea?
  private var floating = false
  private var showsWorkspaces = false
  private(set) var shown = false
  private var layoutMotion: Animation?

  /// What the row lays out from, read in its observation (`layout()` reads only this).
  private struct Shown: Equatable {
    var fullScreen = false
    var workspace: UUID?
    var favorites: [UUID] = []
    var placement: SidebarPlacement = .top
    var wellColors = CardSlice.CardColors()
    var panelOpen = false
    var dewAgentActive = false
    var rewording = false
    var dewAgentInRow = true
    var focusMode = false
    /// A page dragged here that the favorites or the Pinned section takes, and whether it's over that drop area.
    var dropsFavorite = false
    var dropsPin = false
    var overFavorites = false
    var overPin = false
    /// The drag started on the strip's own row (`StripDrag.Lifted.from`): its drop areas are in the row, in their places.
    var fromStrip = false
    var accent: NSColor = .accentMain
    var hasWorkspace = false
    var hasDownloads = false
    var downloadsProgress: Double?
    var downloadsGlobe = false
    /// A favorite dragged (`StripDrag.favoriteOrder`): the well's order with it at its place, and its id (its tile faded).
    var favoriteOrder: [UUID]?
    var liftedFavorite: UUID?
    var dragging = false
    /// The chip's workspace drop is open (not for a page dragged onto it): Tidy and Clear stay, so the group, and the drop
    /// as wide as it (`StripWorkspaceDrop`), keep their width while the pointer goes down into the drop.
    var workspaceDropOpen = false
  }
  private var state = Shown()

  init(app: AppState) {
    self.app = app
    lights = TrafficLights(app: app)
    chip = StripWorkspaceChip(app: app)
    pills = StripPills(app: app, drag: drag)
    tidyClear = StripTidyClear(app: app)
    dewAgent = DewAgentButton.make(app: app, raised: true)
    buttons = ButtonCluster(place: .sidebar, app: app, home: [.dewAgent: dewAgent])
    buttons.editable = false
    barDewAgent = DewAgentButton.make(app: app, raised: true)
    barButtons = ButtonCluster(place: .topBar, app: app, home: [.focusMode: focusMode, .dewAgent: barDewAgent, .downloads: downloads,
                                                                  .splitScreen: splitScreen])
    barButtons.editable = false
    barButtons.isHidden = true
    for button in [focusMode, splitScreen, downloads, newPage, allPages] { button.usesPlateStyle = true }
    super.init(frame: .zero)
    WindowMoveHold.watch(self)
    wantsLayer = true
    // The well under the favorites' tiles (added after it, in `syncFavorites`).
    for view in [chrome, lights, chip, favoritesWell, pills, newPage, allPages, buttonsProbe, buttons, barButtons, favoritesDrop, pinDrop,
                 favoritesCell, tidyClear] as [NSView] {
      addSubview(view)
    }
    favoritesOutline.layer.isHidden = true
    favoritesOutline.layer.zPosition = 5
    layer?.addSublayer(favoritesOutline.layer)
    createOutline.layer.isHidden = true
    createOutline.layer.zPosition = 5
    layer?.addSublayer(createOutline.layer)
    // The broom came or went, or Tidy started or finished: the row makes room or gives it back.
    tidyClear.onChange = { [weak self] in self?.tidyChanged() }
    buttons.barProbe = buttonsProbe
    buttons.tipsShowWhen = { [weak self] in self?.shown ?? false }
    barButtons.tipsShowWhen = { [weak self] in self?.holdsBarButtons ?? false }
    // A drop changes the row outside `withAnimation` (`ButtonEditing.dragEnded`): its buttons glide.
    for cluster in [buttons, barButtons] {
      cluster.onChange = { [weak self] motion in
        guard let self else { return }
        self.layoutMotion = motion
        self.needsLayout = true
        self.layoutSubtreeIfNeeded()
        self.layoutMotion = nil
      }
    }
    focusMode.action = { [weak app] in app.map { TopBar.toggleFocusMode($0) } }
    splitScreen.action = { [weak app] in app?.toggleSidePage() }
    downloads.action = { [weak app] in app?.toggleSideView(.downloadManager) }
    downloads.progressFrameID = "topbar.downloads.progress"
    // Found (E2E frames, Tips) only while the strip shows, or holds the title row's buttons: the title row's own are out
    // then (`place`).
    for view in [dewAgent, focusMode, splitScreen, downloads, barDewAgent] as [NSView] { ViewAnchors.untag(view) }
    // + follows the last pill: the pills' used width moved.
    pills.onUsedWidthChange = { [weak self] in self?.needsLayout = true }
    drag.app = app
    // The drag's space is the row's (the strip and its drawer).
    pills.space = self
    drag.space = self
    drag.onClearStuckExclusion = { [weak pills] in pills?.clearStuckExclusion() }
    drag.onPointerMoved = { [weak pills] point in pills?.notePointerMoved(to: point) }
    // Esc closes an open drawer (as its pill does).
    drag.watchEscape(app: app)
    dragObservation = StateObservation(value: { [weak self] in self?.liftedKey() ?? LiftedKey() }, changed: { [weak self] _ in
      self?.placeLifted()
    })
    // Each new place the drag shows ticks, as the column's drags do (`DragController.performHaptic`).
    feedbackObservation = StateObservation(value: { [weak self] in self?.destinationKey() ?? DestinationKey() }, changed: { [weak self] _ in
      self?.destinationChanged()
    })
    // The docked strip's own drag surface (`TopBarWindowChrome(identifier: "sidebar.strip")`): it drags and zooms the window,
    // with no menu of its own.
    chrome.setAccessibilityIdentifier("sidebar.strip")
    chrome.customizeButtons = { [weak app] in app?.customizeButtons() }
    // Pointer action: strip-empty-menu
    chrome.emptySpaceMenu = { [weak app] in app.flatMap { SidebarEmptySpaceMenu.make(app: $0) } }
    newPage.setAccessibilityLabel("New Page")
    newPage.action = { [weak app] in app?.actions.newPage(inSide: false) }
    allPages.setAccessibilityLabel("All Pages")
    allPages.action = { [weak app, weak self] in
      guard let app else { return }
      // The click that closed its list (as it went) doesn't open it again.
      if self?.owner?.dropDownJustClosed(SidebarUIState.stripAllPagesID) == true { return }
      let open = app.sidebar.stripDropDown == SidebarUIState.stripAllPagesID
      app.sidebar.stripDropDown = open ? nil : SidebarUIState.stripAllPagesID
    }
    toolTips = [
      ToolTip(on: newPage, app: app) { [DewToolTip("New Page")] },
      ToolTip(on: allPages, app: app) { [DewToolTip("All Pages")] },
      DewAgentButton.toolTip(on: dewAgent, app: app),
    ]
    for tip in toolTips { tip.showWhen = { [weak self] in self?.shown ?? false } }
    let barTips = [
      ToolTip(on: focusMode, app: app) { [weak app] in app.map { [BarButtons.toolTip(.focusMode, app: $0)] } ?? [] },
      ToolTip(on: downloads, app: app) { [weak app] in app.map { [BarButtons.toolTip(.downloads, app: $0)] } ?? [] },
      ToolTip(on: splitScreen, app: app) { [weak app] in app.map { [BarButtons.toolTip(.splitScreen, app: $0)] } ?? [] },
      DewAgentButton.toolTip(on: barDewAgent, app: app),
    ]
    for tip in barTips { tip.showWhen = { [weak self] in self?.holdsBarButtons ?? false } }
    toolTips += barTips
    state = readShown()
    syncFavorites()
    observation = StateObservation(value: { [weak self] in self?.readShown() ?? Shown() }, changed: { [weak self] motion in
      guard let self else { return }
      let old = self.state
      self.state = self.readShown()
      if old.favorites != self.state.favorites || old.workspace != self.state.workspace { self.syncFavorites() }
      if old.dewAgentInRow != self.state.dewAgentInRow { self.tagDewAgent() }
      self.layoutMotion = old.fullScreen != self.state.fullScreen ? AnimationPolicy.app(.fastSnap) : motion
      self.needsLayout = true
      self.layoutSubtreeIfNeeded()
      self.layoutMotion = nil
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }

  /// What the dragged pill's place reads.
  private struct LiftedKey: Equatable {
    var id: UUID?
    var pointer: CGPoint = .zero
    /// A pill or row is held lit: the carried pill steps aside.
    var holding = false
    /// Still at its own place in ☰'s list, which shows it (`StripDrag.heldInList`).
    var inList = false
    var pageOffer: StripPageDropOffer?
  }

  private func liftedKey() -> LiftedKey {
    guard drag.isDragging, let lifted = drag.lifted else { return LiftedKey() }
    return LiftedKey(id: lifted.entry.id, pointer: drag.pointer, holding: drag.carriedPillStepsAside,
                     inList: drag.heldInList, pageOffer: drag.pageDropOffer)
  }

  /// Where the carried pill steps to while a pill or row is held lit under it, so that one stays readable, as the
  /// column's carried row steps off a held row (`TabDragPreview.asideOffset`).
  private static let asideOffset = CGSize(width: 28, height: 22)

  /// The dragged pill over the rows, where the pointer holds it (kept within the strip and its drawer).
  private func placeLifted() {
    showPageDropChoices()
    guard drag.isDragging, let lifted = drag.lifted else {
      endCarry()
      pills.autoscroll(at: drag.pointer)
      owner?.autoscrollDrawer(at: drag.pointer)
      return
    }
    pills.autoscroll(at: drag.pointer)
    owner?.autoscrollDrawer(at: drag.pointer)
    // An external DragController drag (title bar or rail favorite) already carries DragPreviewPanel, and holds the
    // closed hand itself.
    if lifted.external {
      endCarry()
      return
    }
    setCarrying(true)
    // A side half pulled out of its pair is carried as its own page (the pair's pill stays in the row).
    var carried = lifted.entry
    if lifted.sideHalf, case .page(let side) = lifted.dragged {
      carried = StripRowEntry(kind: .item(.page(side, subpages: [])), gapBefore: -1, gapAfter: -1)
    }
    if liftedID != carried.id || liftedPill == nil {
      liftedPill?.removeFromSuperview()
      let view: NSView
      if case .divider(let divider) = lifted.dragged {
        // A divider by its heading: its icon's card, an icon's size, as a folder's pill is carried.
        view = StripCarriedDivider(app: app, divider: divider)
      } else {
        let pill = StripPill(app: app, entry: carried, drag: drag, kind: lifted.from)
        pill.lifted = true
        view = pill
      }
      view.wantsLayer = true
      view.layer?.zPosition = 10
      ViewAnchors.tag(view, "strip.draggedPill")
      addSubview(view)
      liftedPill = view
      liftedID = carried.id
      steppedAside = false
      // (A landing an earlier drag committed and nothing showed isn't this drag's.)
      StripCommittedLanding.note(nil, for: drag)
    }
    guard let pill = liftedPill else { return }
    (pill as? StripPill)?.setWidth(lifted.width, iconOnly: lifted.width < 60)
    // Kept within the strip and its drawer: under it at the top, over it at the bottom.
    let low = atBottom ? min(2, drag.drawerRect?.minY ?? 2) : 2
    let high = atBottom ? max(2, ShellGeometry.stripHeight - 32) : max(2, max(ShellGeometry.stripHeight, drag.drawerRect?.maxY ?? 0) - 30)
    // Held on a pill or row for a folder, it steps off it on both axes, right and away from the window's edge (down under a
    // strip at the top, up over one at the bottom), from where it's kept: the whole step, never cut short by the strip's
    // own height (2026-12-06); back on a spring.
    // (Off the strip's + too while it's the lit place: the carried pill is as big as its face, and hid it.)
    let aside = drag.carriedPillStepsAside
    let step = aside ? CGSize(width: Self.asideOffset.width, height: atBottom ? -Self.asideOffset.height : Self.asideOffset.height) : .zero
    let carryHeight: CGFloat = 30
    var y = min(max(low, drag.pointer.y - lifted.grab.height), high) + step.height
    if let offer = drag.pageDropOffer, offer.compact {
      // Compact faces use the whole height, including the label nearest the page (2026-12-07).
      y = atBottom ? min(y, offer.bounds.minY - carryHeight - 2) : max(y, offer.bounds.maxY + 2)
    }
    let frame = CGRect(x: drag.pointer.x - lifted.grab.width + step.width, y: y, width: lifted.width, height: carryHeight)
    let stepping = aside != steppedAside
    steppedAside = aside
    LayerMotion.set(pill, frame: frame, animation: stepping && !Motion.reduceMotion
                      ? AnimationPolicy.app(.spring(response: 0.3, dampingFraction: 0.9)) : nil)
    // More than one page carried (its subpages, the selection, a folder's or a divider's pages): the card behind it and
    // their count, as the column's carried row shows them.
    // (Not while it's still at its own place in ☰'s list: the list shows it there, over its rows.)
    pill.isHidden = drag.heldInList
    let count = drag.heldInList ? 0 : drag.carriedPages.count
    if count > 1 {
      let shown = carriedCount ?? StripCarriedCount(app: app)
      carriedCount = shown
      shown.show(count, round: frame, in: self)
    } else {
      carriedCount?.remove()
      carriedCount = nil
    }
  }

  private func showPageDropChoices() {
    guard drag.isDragging, let offer = drag.pageDropOffer else {
      dropChoices?.show(nil, background: .clear, accent: .clear)
      return
    }
    let choices = dropChoices ?? StripPillDropChoices()
    if dropChoices == nil {
      choices.layer?.zPosition = 6
      addSubview(choices)
      dropChoices = choices
    }
    choices.show(offer, background: app.palette.background, accent: app.palette.accent)
  }

  /// The drag left the strip's hands (let go, canceled, or taken over the page by the page drag): the carried pill
  /// goes, into a folder's pill when the drop went into one (`landCarried`); the pointer is its own again.
  private func endCarry() {
    setCarrying(false)
    carriedCount?.remove()
    carriedCount = nil
    guard let pill = liftedPill else { return }
    liftedPill = nil
    liftedID = nil
    // Still lifted: the page drag carries it now, its own preview with it. Let go: the landing its drop committed, if
    // it went into a closed folder or divider (a canceled drag and a release over nothing committed none).
    if drag.lifted == nil, let took = StripCommittedLanding.take(drag), landCarried(pill, into: took) { return }
    pill.removeFromSuperview()
  }

  /// The carried pages went into a closed folder's pill, or under a closed divider's heading in the open drawer
  /// (`StripLandingSnapshot.landing`: the one the drop put them in, never one that grew for another reason): the carried pill is
  /// swallowed by its icon, which bounces as the pill glows and its count goes up, as the column's closed folder and
  /// divider rows take a drop (`DragController.beginDropIn`, `FolderDropIn`). Nothing moves with animations off or Reduce
  /// Motion. Returns whether it plays (the pill then goes at its end).
  private func landCarried(_ pill: NSView, into took: StripLanding) -> Bool {
    guard FolderDropIn.plays(app), let window,
          let icon = FolderIconAnchors.screenCenter(of: took.id, in: window) else { return false }
    let id = took.id
    // No longer the carried pill: it's on its way in.
    ViewAnchors.untag(pill)
    // A landing still on its way is over now, landed (its bounce and count its own), as the column's preview ends the
    // gulp before: let go of mid-way, its pill stayed on screen (2026-12-07).
#if DEW_E2E
    if landing?.isFlying == true { StripFeedbackProbe.overlapped += 1 }
#endif
    landing?.finish()
    // The column's own preview still flying in this window (a drop made before the window showed the strip) is in now
    // too, and gone: its count is landed by this one beginning, and it flew on beside this one (2026-12-07).
    app.dragController.endLandingFlight()
    // Its pill shows the count from before until the page is in (`StripLandings`: the shared drag's preview may be on
    // its way in too, and is landed by this one beginning).
    let number = StripLandings.begin(took, in: app.sidebar)
    let duration = Motion.duration(FolderDropIn.gulpDuration)
    // The column's way in (`FolderGulpPath`), aimed at where the icon is at each frame, as the column's preview is
    // (`DragPreviewPanel.gulp`): the rows close up as the drop takes its pill out of them, and the pill or the drawer
    // with the icon moves along (aimed once, it flew to where the icon had been).
    _ = icon
    let app = self.app
    let flight = StripLandingFlight(pill, duration: duration, landsAt: FolderDropIn.landsAt, target: { [weak self, weak window] in
      guard let self, let window, let icon = FolderIconAnchors.screenCenter(of: id, in: window) else { return nil }
      return self.convert(window.convertPoint(fromScreen: icon), from: nil)
    }, landed: {
      // The page is in most of the way through: the bounce, the glow and the count start then, this landing's own.
      StripLandings.land(number, in: app.sidebar)
    })
    landing = flight
    flight.start()
    return true
  }

  /// The closed hand over everything for the whole of a strip drag, as the column's drags hold it
  /// (`DragController.installMonitor`): pushed as the pill lifts, popped as the drag leaves the strip's hands (the page
  /// drag pushes its own once it has taken the pill). The window's cursor rects are off meanwhile, so no view under the
  /// pointer sets its own.
  private func setCarrying(_ on: Bool) {
    guard on != carrying else { return }
    carrying = on
    if on { NSCursor.closedHand.push() } else { NSCursor.pop() }
    (window as? MainWindow)?.setCursorRectsHold(.stripDrag, on)
#if DEW_E2E
    StripFeedbackProbe.closedHand = on
#endif
  }

  // MARK: Ticks (a new place the drag shows)

  /// Where a release would drop what's carried, as the strip shows it: the slot's place, the pill or row held lit, a
  /// drop area. Two sides of one gap are one place (the slot stands in one gap). (A favorite's place in the well ticks in
  /// the drag itself: `StripDrag.trackFavoriteWell`.)
  private struct Destination: Equatable {
    var row: StripDrag.RowKind?
    var slotBefore: UUID?
    var slotAfter: UUID?
    var slotIndented = false
    var slotDivider: UUID?
    var slotAfterDivider = false
    var heldPage: UUID?
    var pageChoice: StripPageDropChoice?
    var heldFolder: UUID?
    var slotFolder: UUID?
    var pin = false
    var favorites = false
    var sideCell = false
    var mainCell = false
    var mainCreate = false
  }

  private struct DestinationKey: Equatable {
    var lifted: UUID?
    var at = Destination()
  }

  private func destinationKey() -> DestinationKey {
    guard drag.isDragging, let lifted = drag.lifted else { return DestinationKey() }
    var at = Destination()
    at.row = drag.slotRow
    at.slotBefore = drag.slotBefore
    at.slotAfter = drag.slotAfter
    at.slotIndented = drag.slotIndented
    at.slotDivider = drag.slotDivider
    at.slotAfterDivider = drag.slotAfterDivider
    at.heldPage = drag.pageDropOffer?.pageID ?? drag.heldPage?.id
    at.pageChoice = drag.pageDropOffer?.selected
    at.heldFolder = drag.heldFolder?.id
    at.slotFolder = drag.slotFolder?.id
    at.pin = drag.overPin
    at.favorites = drag.overFavorites
    at.sideCell = drag.overSideCell
    at.mainCell = drag.overMainCell
    at.mainCreate = drag.overMainCreate
    return DestinationKey(lifted: lifted.entry.id, at: at)
  }

  /// A tick for each new place, as the column's drags tick (`TabDragSession.move(to:)`'s new slot, a row lit or let go
  /// of, a drop area come over): not for the place a pill is picked up at, and not for leaving
  /// every place (nothing shows then).
  private func destinationChanged() {
    let now = destinationKey()
    let was = shownDestination
    shownDestination = (now.lifted, now.at)
    showCreateTarget(now.at.mainCreate)
    guard now.lifted != nil, now.lifted == was.lifted, now.at != was.at, now.at != Destination() else { return }
#if DEW_E2E
    StripFeedbackProbe.haptics += 1
#endif
    Haptics.perform(.alignment)
  }

  /// The + lit as the place a release drops at (Main's start, `StripSectionTarget.create`): the drop outline on its face,
  /// lit, as the column's New Page row lights when it's the drag's target (2026-12-06).
  private func showCreateTarget(_ on: Bool) {
    // (The slot stands at Main's start meanwhile: `StripPills.readShown`.)
    if on == createOutline.layer.isHidden { pills.createTargetChanged() }
#if DEW_E2E
    StripFeedbackProbe.createLit = on
#endif
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    createOutline.layer.isHidden = !on
    if on {
      let face = CGRect(x: newPage.frame.midX - 15, y: newPage.frame.midY - 15, width: 30, height: 30)
      createOutline.update(face, in: bounds, color: app.palette.accent, lit: true, appearance: effectiveAppearance)
    }
    CATransaction.commit()
  }

  private func readShown() -> Shown {
    var s = Shown()
    s.fullScreen = app.isFullScreen
    s.workspace = app.currentWorkspace?.id
    s.favorites = app.currentWorkspace.map { app.library.favorites(for: $0).map(\.id) } ?? []
    s.placement = app.layout.sidebarPlacement
    s.wellColors = CardSlice.CardColors(app.palette)
    s.panelOpen = BarButtons.sidePageOpen(app)
    s.dewAgentActive = app.rightPanel.isShowingOrOpening && app.rightPanel.sideViewType == .assistant
    s.rewording = app.mainPaneTab?.liveState.isDewAgentRewording == true
    s.dewAgentInRow = app.preferences.buttonLayout.place(of: .dewAgent) == .sidebar
    s.focusMode = app.focus.focusMode
    // The drop areas stay while the page drag carries it over the page (`StripDrag.showsDropAreas`).
    if let page = drag.liftedPage, let workspace = app.currentWorkspace {
      s.dropsFavorite = StripDrag.canDropFavorite(page, in: workspace, emptySet: s.favorites.isEmpty, app: app)
    }
    if drag.showsDropAreas {
      // Pin for whatever the column's "Drop here to lock" takes (a Side page, a folder too: `StripDrag.pinnable`), while
      // nothing is pinned, as there (2026-12-06).
      s.dropsPin = drag.pinnable && !(app.currentWorkspace.map { SidebarStripItems.items(for: $0).contains(where: \.inPinnedSection) } ?? false)
      s.overFavorites = drag.overFavorites
      // Lit when the pointer is on it, not on the row's own "Drop here to pin" (`StripPills`).
      s.overPin = drag.overPin && !drag.overPinCell
      s.fromStrip = drag.lifted?.from == .strip
    }
    s.hasWorkspace = app.currentWorkspace != nil
    s.hasDownloads = app.downloads.hasDownloads
    if s.hasDownloads {
      // As the title row reads them (`TopBar.readShown`): at most 4 times a second, not each download's bytes.
      s.downloadsProgress = DownloadsModel.glyphEveryTick ? app.downloads.aggregateProgress : app.downloads.glyphProgress
      s.downloadsGlobe = app.rightPanel.showing && app.rightPanel.sideViewType == .downloadManager
        && app.currentWorkspace?.secondaryTabs.isEmpty == false
    }
    s.accent = app.palette.accent
    s.favoriteOrder = drag.favoriteOrder
    s.liftedFavorite = drag.lifted?.favorite == true ? drag.lifted?.entry.id : nil
    s.dragging = drag.showsDropAreas || app.sidebar.isDragging
    s.workspaceDropOpen = app.layout.showingStripWorkspaceRow && !app.sidebar.isDragging
    return s
  }

  /// A favorite's tile pressed and moved (`StripDrag.favoriteMoved`): `start` and the event in the drag's space, the row's.
  func favoriteDragged(_ tile: StripFavoriteTile, start: CGPoint, _ event: NSEvent) {
    drag.app = app
    drag.favoriteMoved(tile.tab, frame: tile.frame, start: start, to: convert(event.locationInWindow, from: nil), app: app)
  }

  // MARK: Tidy and Clear, in the chip

  /// The pair comes or goes, or changed its width: the row glides to make room or give it back (`.fastSnap`).
  private func tidyChanged() {
    layoutMotion = AnimationPolicy.app(.fastSnap)
    needsLayout = true
    layoutSubtreeIfNeeded()
    layoutMotion = nil
  }

  /// Hovered: the pointer on the chip (grown round the pair while it shows); `event` nil, off the row.
  private func noteTidyPointer(_ event: NSEvent?) {
    let pointer = event.map { convert($0.locationInWindow, from: nil) }
    // Sliding out (its frame still in the window until the slide ends: `SidebarStrip.slidingOut`), the pointer isn't on
    // the chip: a move then held its hover past the slide, with no exit to end it, and the next show grew the chip.
    let over = shown && (pointer.map { !chip.isHidden && chip.frame.contains($0) } ?? false)
    guard over != tidyHovered else { return }
    #if DEW_E2E
    StripTidyProbe.note("hovered \(over) pointer \(pointer.map { "\(Int($0.x)),\(Int($0.y))" } ?? "nil")")
    #endif
    setTidyHovered(over)
  }

  private func setTidyHovered(_ on: Bool) {
    guard on != tidyHovered else { return }
    tidyHovered = on
    tidyChanged()
  }

  /// The chip's capsule past its content: the rule, 4 pt, the pair, 4 pt.
  private static func chipGrowth(_ pair: CGSize) -> CGFloat {
    StripWorkspaceChip.dividerSize.width + 4 + pair.width + 4
  }

  /// Tips point at its Ask Dew while the strip shows and the row has it, or the title row's buttons it holds do.
  private func tagDewAgent() {
    HintAnchors.tag(dewAgent.hintTarget, .dewAgentButton, when: shown && state.dewAgentInRow)
    HintAnchors.tag(barDewAgent.hintTarget, .dewAgentButton, when: holdsBarButtons && !state.dewAgentInRow)
    if holdsBarButtons && !state.dewAgentInRow { ViewAnchors.tag(barDewAgent, "topbar.dewAgent") } else { ViewAnchors.untag(barDewAgent) }
  }

  /// The "+N" tile lit while its drawer is open (`SidebarStrip.placeFavoritesDrawer`).
  func setMoreFavoritesOpen(_ open: Bool) {
    if moreFavorites.open != open { moreFavorites.open = open }
  }

  /// The favorites' tiles for the workspace's favorites (made here, outside layout).
  private func syncFavorites() {
    let tabs = app.currentWorkspace.map { app.library.favorites(for: $0) } ?? []
    let byID = Dictionary(favoriteTiles.map { ($0.tab.id, $0) }, uniquingKeysWith: { a, _ in a })
    var next: [StripFavoriteTile] = []
    for tab in tabs {
      if let tile = byID[tab.id], tile.tab === tab {
        next.append(tile)
      } else {
        let tile = StripFavoriteTile(app: app, tab: tab)
        tile.shownOnScreen = { [weak self] in self?.shown ?? false }
        tile.row = self
        addSubview(tile)
        next.append(tile)
      }
    }
    for tile in favoriteTiles where !next.contains(where: { $0 === tile }) { tile.removeFromSuperview() }
    favoriteTiles = next
    chip.workspace = app.currentWorkspace
  }

  /// Laid out for the strip's place (inside the root's layout).
  func place(floating: Bool, showsWorkspaces: Bool, shown: Bool, atBottom: Bool, holdsBarButtons: Bool, size: CGSize,
             motion: Animation?) {
    var changed = floating != self.floating || showsWorkspaces != self.showsWorkspaces || frame.size != size || atBottom != self.atBottom
    self.floating = floating
    self.showsWorkspaces = showsWorkspaces
    self.atBottom = atBottom
    if shown != self.shown {
      self.shown = shown
      // Hidden under a still pointer (by its shortcut), no exit comes: the window it held unmovable is let go.
      if !shown { releaseWindow() }
      // Only while the strip is on screen (hidden, it waits past the window's edge); at the bottom the title row has them.
      lights.zoomActive = shown && !atBottom
      // Its buttons are the ones found and customized while it shows (the title row has none then).
      if shown { ViewAnchors.tag(dewAgent, "topbar.dewAgent") } else { ViewAnchors.untag(dewAgent) }
      tagDewAgent()
      buttons.editable = shown
      for tip in toolTips { tip.showWhenChanged() }
    }
    // Leaving, the row keeps drawing them as it was; back on screen it draws what it holds.
    let draws = holdsBarButtons || (!shown && drawsBarButtons)
    if draws != drawsBarButtons {
      drawsBarButtons = draws
      changed = true
    }
    if holdsBarButtons != self.holdsBarButtons {
      self.holdsBarButtons = holdsBarButtons
      // The title row's right-hand buttons: found and customized here while the strip has them.
      for (button, id) in [(focusMode, "topbar.focusMode"), (splitScreen, "topbar.splitScreen"), (downloads, "topbar.downloads")] {
        if holdsBarButtons { ViewAnchors.tag(button, id) } else { ViewAnchors.untag(button) }
      }
      if holdsBarButtons { ViewAnchors.tag(barButtons, "topbar.buttons") } else { ViewAnchors.untag(barButtons) }
      HintAnchors.tag(focusMode, .focusModeButton, when: holdsBarButtons)
      tagDewAgent()
      barButtons.editable = holdsBarButtons
      for tip in toolTips { tip.showWhenChanged() }
    }
    pills.shownOnScreen = shown
    LayerMotion.set(self, frame: CGRect(origin: .zero, size: size), animation: motion)
    if changed {
      layoutMotion = motion
      needsLayout = true
      layoutSubtreeIfNeeded()
      layoutMotion = nil
    }
  }

  /// Where a drop-down hangs from: the pill whose item is `id`, or ☰.
  func dropDownAnchor(_ id: UUID) -> NSView? {
    if id == SidebarUIState.stripAllPagesID { return allPages }
    return pills.pill(id)
  }

  func resetHover() {
    pills.resetHover()
    releaseWindow()
    if app.layout.hoveringLeftPanel { app.layout.hoveringLeftPanel = false }
    setTidyHovered(false)
  }

  private func put(_ view: NSView, _ frame: CGRect) {
    LayerMotion.set(view, frame: frame, animation: layoutMotion)
  }

  override func layout() {
    super.layout()
    let s = state
    let height = bounds.height
    drag.stripRect = CGRect(x: 0, y: 0, width: bounds.width, height: height)
    let spacing: CGFloat = 6
    chrome.isHidden = floating
    chrome.frame = bounds
    func centered(_ size: CGSize) -> CGFloat { ((height - size.height) / 2).rounded() }
    // At the top, where the band has them: 15 pt in on the docked strip; on the floating panel, where the card's band has
    // them (23 pt in), so they don't jump as it comes. None at the bottom (the title row has them).
    lights.isHidden = s.fullScreen || atBottom
    lights.zoomActive = shown && !atBottom
    var x: CGFloat
    if lights.isHidden {
      // On the cards' edge (the margin; the floating panel is 4 in already).
      x = floating ? ShellGeometry.margin - ShellGeometry.floatingSidebarInset : ShellGeometry.margin
    } else {
      x = floating ? TopBar.cardStoplightsInset - ShellGeometry.floatingSidebarInset : TopBar.stoplightsInset
      let size = lights.intrinsicContentSize
      put(lights, CGRect(x: x, y: centered(size), width: size.width, height: size.height))
      x += size.width + 4 + spacing
    }
    let workspaces = showsWorkspaces && s.workspace != nil
    // Tidy and Clear: with the pointer on the chip, while Tidy works, and while the chip's drop is open; never mid-drag.
    let tidyOn = shown && workspaces && !s.dragging && (tidyHovered || tidyClear.state.tidying || s.workspaceDropOpen)
    let pair = tidyClear.intrinsicContentSize
    var tidyFrame: CGRect?
    chip.isHidden = !workspaces
    let favorites = workspaces && !favoriteTiles.isEmpty
    favoritesWell.isHidden = !favorites
    for tile in favoriteTiles { tile.isHidden = !workspaces }
    if !favorites {
      if !moreFavorites.isHidden { moreFavorites.isHidden = true }
      owner?.favoritesOverflow(anchor: nil, tabs: [])
      placedFavoriteTiles.removeAll()
      drag.favoritesWell = nil
      drag.favoriteTileFrames = []
      drag.favoritesWellTarget = nil
      favoritesOutline.layer.isHidden = true
    }
    if workspaces {
      // The chip's capsule grows to hold Tidy and Clear, the rest of the row gliding right.
      chip.grow(by: tidyOn ? Self.chipGrowth(pair) : 0, motion: layoutMotion)
      var size = chip.intrinsicContentSize
      let content = size.width
      size.width += chip.grownBy
      put(chip, CGRect(x: x, y: centered(size), width: size.width, height: size.height))
      if chip.grownBy > 0 {
        tidyFrame = CGRect(x: x + content + StripWorkspaceChip.dividerSize.width + 4, y: centered(pair),
                           width: pair.width, height: pair.height)
      }
      x += size.width + (favorites ? 12 : 8)
    }
    // No favorite yet: their place says "Drop here to add a favorite" while a page they take is dragged from the strip.
    let favoritesCellShown = workspaces && !favorites && s.dropsFavorite && s.fromStrip
    let favoritesCellArriving = favoritesCellShown && favoritesCell.isHidden
    favoritesCell.isHidden = !favoritesCellShown
    if favoritesCellShown {
      x += 4
      let size = CGSize(width: favoritesCell.fittingWidth, height: 30)
      let rect = CGRect(x: x, y: centered(size), width: size.width, height: size.height)
      if favoritesCellArriving { favoritesCell.frame = rect } else { put(favoritesCell, rect) }
      favoritesCell.show(lit: s.overFavorites, accent: s.accent, cornerRadius: Metrics.tabRowCornerRadius)
      drag.favoritesCellTarget = rect
      x = rect.maxX + 12
    } else {
      drag.favoritesCellTarget = nil
    }
    if favorites {
      // Icon-only tiles in the well, 4 pt round them and 6 apart, the well 12 pt from what's beside it: as tall as the
      // pills and on their band (30, r10), so the row keeps one center line.
      let pad: CGFloat = 4, gap: CGFloat = 6
      let tile = StripFavoriteTile.wellSize
      // Past six, as many as fit while the pages keep their room, the last place "+N" when some don't
      // (`FavoriteStripFit`): the row less what's before the well, six tiles' well, ☰ and + after the pills, and the
      // strip's own buttons unfolded, so they never fold for favorites past six (those go behind "+N" first).
      let sixWell = FavoriteStripFit.wellWidth(places: min(favoriteTiles.count, FavoriteStripFit.alwaysShown), tile: tile.width,
                                               gap: gap, pad: pad)
      let groups = [(drawsBarButtons && (!barButtons.state.items.isEmpty || barButtons.state.editing), barButtons),
                    (!buttons.state.items.isEmpty || buttons.state.editing, buttons)]
      let buttonsWidth = groups.reduce(CGFloat(0)) { sum, group in
        group.0 ? sum + Metrics.topBarPlateGap + group.1.unfoldedWidth : sum
      }
      let trailing = (floating ? ShellGeometry.margin - ShellGeometry.floatingSidebarInset : ShellGeometry.margin)
        + 2 * Metrics.topBarButtonMaxWidth + 2 * spacing + buttonsWidth
      let fit = FavoriteStripFit.shown(favorites: favoriteTiles.count, room: bounds.width - trailing - x - sixWell - 12,
                                       tile: tile.width, gap: gap)
      let count = CGFloat(fit.places)
      let well = CGSize(width: 2 * pad + count * tile.width + (count - 1) * gap, height: tile.height + 2 * pad)
      let wellRect = CGRect(x: x, y: centered(well), width: well.width, height: well.height)
      favoritesWell.cornerRadius = Metrics.tabRowCornerRadius
      for view in favoriteTiles where view.cornerRadius != Metrics.tabRowCornerRadius - pad { view.cornerRadius = Metrics.tabRowCornerRadius - pad }
      put(favoritesWell, wellRect)
      favoritesWell.show(SidebarRow.CardEdges(top: true, bottom: true, shift: FolderMetrics.cardInset - FolderMetrics.indent),
                         colors: s.wellColors)
      // The tiles' places, in order; mid-drag a favorite stands at its place (`StripDrag.favoriteOrder`), faded to 35 %
      // as the column's set shows it, the others making room on fastSnap.
      let allPlaces = (0..<fit.places).map { i in
        CGRect(x: wellRect.minX + pad + CGFloat(i) * (tile.width + gap), y: wellRect.minY + pad, width: tile.width, height: tile.height)
      }
      // The favorites' places; "+N" takes the last one when some are left off.
      let places = Array(allPlaces.prefix(fit.tiles))
      let order = s.favoriteOrder.map { ids in ids.compactMap { id in favoriteTiles.first { $0.tab.id == id } } } ?? favoriteTiles
      let shownTiles = order.count == favoriteTiles.count ? order : favoriteTiles
      for view in shownTiles.dropFirst(fit.tiles) where !view.isHidden { view.isHidden = true }
      moreFavorites.isHidden = fit.more == 0
      if fit.more > 0, let last = allPlaces.last {
        moreFavorites.count = fit.more
        moreFavorites.cornerRadius = Metrics.tabRowCornerRadius - pad
        LayerMotion.set(moreFavorites, frame: last, animation: layoutMotion)
        owner?.favoritesOverflow(anchor: last, tabs: favoriteTiles.dropFirst(fit.tiles).map(\.tab))
      } else {
        owner?.favoritesOverflow(anchor: nil, tabs: [])
      }
      let moving = s.favoriteOrder != nil ? AnimationPolicy.app(.fastSnap) : layoutMotion
      var seenFavorites: Set<UUID> = []
      for (view, place) in zip(shownTiles, places) {
        let isNew = !placedFavoriteTiles.contains(view.tab.id)
        seenFavorites.insert(view.tab.id)
        LayerMotion.set(view, frame: place, animation: isNew ? nil : moving)
        view.alphaValue = view.tab.id == s.liftedFavorite ? 0.35 : 1
      }
      placedFavoriteTiles = seenFavorites
      drag.favoritesWell = wellRect
      drag.favoriteTileFrames = places
      let takesPage = s.dropsFavorite && s.workspace != nil
      drag.favoritesWellTarget = takesPage ? wellRect : nil
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      favoritesOutline.layer.isHidden = !takesPage
      if takesPage {
        favoritesOutline.update(wellRect.insetBy(dx: -3, dy: -3), in: bounds, color: s.accent, lit: s.overFavorites,
                                cornerRadius: Metrics.tabRowCornerRadius + 3, appearance: effectiveAppearance)
      }
      CATransaction.commit()
      x = wellRect.maxX + 12
    }
    // From the end: ☰, the title row's right-hand buttons while the strip has them, then the sidebar's own buttons (each
    // as wide as they are, folding into their "…" when short of room): Ask Dew, then focus mode and the side page's, then
    // ☰. Each button is its style's `.frame(maxWidth: 35)`.
    let full = Metrics.topBarButtonMaxWidth
    var end = bounds.width - (floating ? ShellGeometry.margin - ShellGeometry.floatingSidebarInset : ShellGeometry.margin)
    var allSize = allPages.intrinsicContentSize
    allSize.width = full
    end -= allSize.width
    put(allPages, CGRect(x: end, y: centered(allSize), width: allSize.width, height: allSize.height))
    // A cluster before `end`: the pills keep at least two even pills' room before it gives it up.
    // Use the shared 4 pt plate gap (`Metrics.topBarPlateGap`) so every trailing button (Ask Dew, Focus, Downloads,
    // Side Page, All Pages) shares one uniform 32 pt pitch in both fitting and placement.
    let buttonGap = Metrics.topBarPlateGap
    func placeCluster(_ cluster: ButtonCluster, overflow: Bool = true) -> CGRect {
      cluster.layoutMotion = layoutMotion
      cluster.showsOverflow = overflow
      let rowHeight = Metrics.topBarRowHeight
      let width = cluster.fit(room: max(0, end - buttonGap - x - 2 * 112))
      // Nothing to show (all its buttons in the next row's "…"): no gap kept for it either.
      if width > 0 { end -= buttonGap + width }
      let frame = CGRect(x: end, y: ((height - rowHeight) / 2).rounded(), width: width, height: rowHeight)
      let resized = abs(cluster.frame.width - frame.width) > 0.5 || abs(cluster.frame.height - frame.height) > 0.5
      put(cluster, frame)
      if resized || cluster.needsLayout || cluster.layoutMotion != nil {
        cluster.needsLayout = true
        cluster.layoutSubtreeIfNeeded()
      }
      return frame
    }
    let showsBar = drawsBarButtons && (!barButtons.state.items.isEmpty || barButtons.state.editing)
    barButtons.isHidden = !showsBar
    if showsBar {
      // As the title row draws them (`TopBar`'s right-hand buttons): focus mode's target while on, the side page's only
      // with a workspace, downloads' progress in the accent.
      focusMode.symbol = s.focusMode ? "target" : "circle.circle"
      focusMode.setAccessibilityLabel(s.focusMode ? "Leave focus mode" : "Enter focus mode")
      splitScreen.symbol = BarButtons.panelSymbol(s.panelOpen)
      splitScreen.setAccessibilityLabel(BarButtons.panelTitle(app))
      splitScreen.isEnabled = s.hasWorkspace
      if s.hasDownloads {
        downloads.symbol = s.downloadsGlobe ? "globe" : "arrow.down.circle"
        downloads.progress = s.downloadsProgress
        downloads.progressTint = Ink.accent(s.accent, on: nil, appearance: effectiveAppearance)
      }
      DewAgentButton.show(barDewAgent, active: s.dewAgentActive, rewording: s.rewording, ink: nil, appearance: effectiveAppearance)
      _ = placeCluster(barButtons)
    }
    // With every one of the title row's buttons folded, its "…" would sit right after the sidebar's: one "…" then, the
    // title row's, listing the sidebar's folded buttons first (as the rows read) and its own after; the sidebar's row
    // draws none, and its buttons get that room. While customizing each row keeps its own "…": each is its own drop area,
    // in its own outline, and its list holds that row's buttons to edit.
    let joins = showsBar && barButtons.showsOnlyOverflow && !barButtons.state.editing && !buttons.state.editing
    let showsButtons = !buttons.state.items.isEmpty || buttons.state.editing
    buttons.isHidden = !showsButtons
    if showsButtons {
      DewAgentButton.show(dewAgent, active: s.dewAgentActive, rewording: s.rewording, ink: nil, appearance: effectiveAppearance)
      buttonsProbe.frame = placeCluster(buttons, overflow: !joins)
    }
    barButtons.joined = joins && showsButtons && !buttons.folded.isEmpty ? .init(place: buttons.place, items: buttons.folded) : nil
    // The pills take what's between, leaving + its room; + follows the last pill (2 pt on: its own 35 pt box centers its
    // glyph), at the row's end once the pills fill it.
    var plusSize = newPage.intrinsicContentSize
    plusSize.width = full
    let pillsWidth = max(0, end - 2 * spacing - plusSize.width - x)
    pills.isHidden = s.workspace == nil
    put(pills, CGRect(x: x, y: ((height - StripPills.height) / 2).rounded(), width: pillsWidth, height: StripPills.height))
    pills.needsLayout = true
    pills.layoutSubtreeIfNeeded()
    let used = pills.isHidden ? 0 : min(pills.usedWidth, pillsWidth)
    put(newPage, CGRect(x: x + used + (used > 0 ? 2 : 0), y: centered(plusSize), width: plusSize.width, height: plusSize.height))
    drag.mainCreateTarget = s.workspace == nil ? nil : newPage.frame
    if !createOutline.layer.isHidden { showCreateTarget(true) }
    // In the chip's capsule: where it comes in, at once; moving with the row while it shows; left where it was as it
    // fades out.
    if let tidyFrame {
      if tidyClear.revealed { put(tidyClear, tidyFrame) } else { tidyClear.frame = tidyFrame }
    }
    #if DEW_E2E
    if tidyOn != tidyClear.revealed {
      StripTidyProbe.note("reveal \(tidyOn): shown \(shown) ws \(s.workspace != nil) dragging \(s.dragging) hovered \(tidyHovered)")
    }
    #endif
    tidyClear.reveal(tidyOn)
    placeDropTargets(s, centered: centered)
  }

  /// While a page is dragged: "Favorite" and "Pin" at the strip's end (from its end inward), over its buttons, which give
  /// way under them; the drag hears where they are (`StripDrag.favoritesTarget`, `pinTarget`).
  private func placeDropTargets(_ s: Shown, centered: (CGSize) -> CGFloat) {
    // From the strip's own row the favorites' and the Pinned section's own places take it (`favoritesCell`, the well,
    // `StripPills`' pin cell); these only where those can't.
    // (Favorite only with no well to take it: a well with tiles in it is the place itself, lit, and one place is offered,
    // not two, 2026-12-06.)
    let dropsFavorite = showsWorkspaces && s.dropsFavorite && s.workspace != nil && !s.fromStrip && favoriteTiles.isEmpty
    let dropsPin = s.dropsPin && s.workspace != nil && !s.fromStrip
    let dropping = dropsFavorite || dropsPin
    // The buttons give way: none is any use mid-drag, and the words mustn't read through.
    if dropping {
      for view in [buttons, barButtons, allPages] as [NSView] { view.isHidden = true }
    } else {
      allPages.isHidden = false
    }
    var end = bounds.width - (floating ? ShellGeometry.margin - ShellGeometry.floatingSidebarInset : ShellGeometry.margin)
    func place(_ tile: StripDropTile, shown: Bool, lit: Bool) -> CGRect? {
      tile.isHidden = !shown
      guard shown else { return nil }
      let size = CGSize(width: tile.fittingWidth, height: 30)
      let frame = CGRect(x: end - size.width, y: centered(size), width: size.width, height: size.height)
      tile.frame = frame
      tile.show(lit: lit, accent: s.accent, cornerRadius: Metrics.tabRowCornerRadius)
      end = frame.minX - 6
      return frame
    }
    let pin = place(pinDrop, shown: dropsPin, lit: s.overPin)
    drag.favoritesTarget = place(favoritesDrop, shown: dropsFavorite, lit: s.overFavorites)
    drag.reportTrailingPin(pin)
  }

  // MARK: Hover (notes the pointer is over the sidebar)

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let hoverArea { removeTrackingArea(hoverArea) }
    // Pointer action: none — notes the pointer is over the sidebar
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    hoverArea = area
  }

  // Pointer action: none — notes the pointer is over the sidebar
  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    // Sliding out (its frame still in the window until the slide ends: `SidebarStrip.slidingOut`), a pointer coming
    // onto it isn't over the sidebar.
    if shown { app.layout.hoveringLeftPanel = true }
    holdWindow(at: event.locationInWindow)
    noteTidyPointer(event)
  }

  // Pointer action: none — whether a press here may move the window, and where Tidy and Clear's hover is
  override func mouseMoved(with event: NSEvent) {
    super.mouseMoved(with: event)
    holdWindow(at: event.locationInWindow)
    noteTidyPointer(event)
  }

  // Pointer action: none — notes the pointer is over the sidebar
  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    app.layout.hoveringLeftPanel = false
    releaseWindow()
    // Only the row's own area: a control's exit passed up the responder chain (its `super.mouseExited`) isn't the
    // pointer leaving the strip.
    if event.trackingArea == nil || event.trackingArea === hoverArea { noteTidyPointer(nil) }
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow !== window {
      releaseWindow()
      // Gone mid-drag: the closed hand and the cursor rects' hold go with it.
      setCarrying(false)
    }
    super.viewWillMove(toWindow: newWindow)
  }

  // The strip lies in the window's title-bar strip, as the top bar does: while the pointer is over one of its controls the
  // window isn't movable, so the window server moves it from none of them (`TopBar.holdWindow`); its chrome drags it.
  private weak var heldWindow: NSWindow?

  private func holdWindow(at point: NSPoint) {
    guard shown, let window, !window.isMovableByWindowBackground, let superview else {
      releaseWindow()
      return
    }
    // Over the stoplights' system zoom button the window stays movable (`TopBar.holdWindow`: macOS's window menu needs it).
    if let hit = hitTest(superview.convert(point, from: nil)), !hit.isInNativeZoomButton {
      WindowMoveHold.hold(window, by: self)
      heldWindow = window
    } else {
      releaseWindow()
    }
  }

  private func releaseWindow() {
    guard let held = heldWindow else { return }
    heldWindow = nil
    WindowMoveHold.release(held, by: self)
  }

  func recheckWindowHold(at point: NSPoint) { holdWindow(at: point) }
}

/// A thin upright rule between the strip's groups (`StripRule`): primary at 12 %, 1 × 18.
@MainActor
final class StripRule: NSView {
  static let size = CGSize(width: 1, height: 18)
  private var observation: StateObservation?
  var color: () -> NSColor = { NSColor.labelColor.opacity(0.12) }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }
  override var wantsUpdateLayer: Bool { true }
  override func updateLayer() { layer?.backgroundColor = color().cgColor(in: effectiveAppearance) }
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}

/// A favorite in the strip's well or the rail: its icon only (16 pt, 3.2 corner) on a 34 × 30 tile, r10: clear at rest
/// (the well carries them), raised glass as the sidebar's favorite tiles are (design rule K19: the emboss) on the frame's highlight
/// hovered, or lit while it's open. A click opens it; it bounces (0.95); its title in a tooltip.
@MainActor
final class StripFavoriteTile: NSView {
  static let size = CGSize(width: 34, height: 30)
  /// In the strip's well: 30 × 22, r6 (concentric inside the well's r10, 4 pt in).
  static let wellSize = CGSize(width: 30, height: 22)
  /// Its corner radius: a page row's on the rail, 6 in the strip's well.
  var cornerRadius = Metrics.tabRowCornerRadius { didSet { fill.cornerRadius = cornerRadius; needsLayout = true } }
  private let app: AppState
  let tab: BrowserTab
  private let fill = StillLayer()
  private let emboss = Emboss()
  private let favicon: Favicon
  private let press = PressBounce(scale: 0.95)
  private var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
  private var tracking: NSTrackingArea?
  private var observation: StateObservation?
  private var tip: ToolTip?
  private var active = false
  private var colors = (selected: NSColor.clear, highlight: NSColor.clear)
  var shownOnScreen: () -> Bool = { true }

  init(app: AppState, tab: BrowserTab) {
    self.app = app
    self.tab = tab
    favicon = Favicon(app: app)
    super.init(frame: CGRect(origin: .zero, size: Self.size))
    wantsLayer = true
    fill.cornerRadius = Metrics.tabRowCornerRadius
    fill.cornerCurve = .continuous
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(fill)
    layer?.addSublayer(emboss.light)
    favicon.tab = tab
    favicon.size = 16
    favicon.cornerRadius = Metrics.faviconCornerRadius
    addSubview(favicon)
    ViewAnchors.tag(self, "strip.favorite.\(tab.id.uuidString)")
    addGestureRecognizer(TitlebarClickClaim(target: nil, action: nil))
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    tip = ToolTip(on: self, app: app) { [weak self] in self.map { [DewToolTip($0.tab.titleForTabRow)] } ?? [] }
    tip?.showWhen = { [weak self] in self?.shownOnScreen() ?? false }
    Pointer.button(self) { true }
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.app.activeFavorite?.id
      _ = self.app.palette.accent
      _ = self.app.palette.frameHighlight
      _ = self.tab.titleForTabRow
    }, changed: { [weak self] _ in self?.sync() })
    sync()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  /// Its press is its own, not its label's or icon's.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, let superview else { return nil }
    return bounds.contains(convert(point, from: superview)) ? self : nil
  }
  override func accessibilityLabel() -> String? { tab.titleForTabRow }
  override func accessibilityPerformPress() -> Bool { app.clickFavorite(tab, goesHome: app.actions.clickGoesHome(tab)); return true }

  private func sync() {
    active = app.activeFavorite === tab
    colors = (StripColors.selected(app), app.palette.frameHighlight)
    needsLayout = true
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fill.frame = bounds
    let color = active ? colors.selected : hovering ? colors.highlight : .clear
    fill.backgroundColor = color.cgColor(in: effectiveAppearance)
    emboss.update(rect: bounds, cornerRadius: cornerRadius, dark: ColorMath.isDark(effectiveAppearance),
                  isOn: active || hovering, scale: window?.backingScaleFactor ?? 2)
    CATransaction.commit()
    favicon.frame = CGRect(x: (bounds.width - 16) / 2, y: (bounds.height - 16) / 2, width: 16, height: 16)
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

  /// The strip's row it's in (the well's): its drag goes through the row's (`StripRow.favoriteDragged`). Nil on the rail.
  weak var row: StripRow?
  /// Where the press started, in the row's space, until it's a drag or let go.
  private var pressStart: CGPoint?
  private var dragging = false
  /// The drag's cancels when the press began: one canceled since (a workspace switch, the strip moving) doesn't start
  /// another from the same press.
  private var pressCancels = 0
  /// The click that makes the window key also presses the tile, as a system button does since macOS 15; that press never
  /// starts a drag, as the column's tiles (`Favorites.Tile`).
  private var activatingPress: Int?
  private var dragBlocked = false
  /// This press began as a single plain click on the open favorite: let go on the tile, it goes home.
  private var pressGoesHome = false

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    activatingPress = ActivatingPress.isActivating(in: window) ? event?.eventNumber : nil
    return true
  }
  // Pointer action: favorite-drag
  override func mouseDown(with event: NSEvent) {
    pressStart = row.map { $0.convert(event.locationInWindow, from: nil) } ?? convert(event.locationInWindow, from: nil)
    pressGoesHome = app.pressGoesHome(event, on: tab)
    pressCancels = row?.drag.cancels ?? 0
    dragging = false
    dragBlocked = activatingPress != nil && activatingPress == event.eventNumber
    activatingPress = nil
    press.down(self)
  }
  // Pointer action: favorite-drag
  override func mouseDragged(with event: NSEvent) {
    if let row {
      guard !dragging else {
        // Still this press's drag (not canceled under it): carried on.
        if let start = pressStart, row.drag.cancels == pressCancels, row.drag.lifted?.favorite == true {
          row.favoriteDragged(self, start: start, event)
        }
        return
      }
      press.dragged(event, in: self)
      // Picked up 10 pt along, as the column's tiles.
      guard !dragBlocked, let start = pressStart, !app.sidebar.isDragging, !row.drag.isDragging,
            row.drag.cancels == pressCancels else { return }
      let at = row.convert(event.locationInWindow, from: nil)
      guard hypot(at.x - start.x, at.y - start.y) >= 10 else { return }
      dragging = true
      press.up(self)
      row.favoriteDragged(self, start: start, event)
    } else {
      // Docked rail tile: hands off to the shared favorite drag controller at 10 pt, as the column's tiles (2026-12-06).
      guard !dragging else { return }
      press.dragged(event, in: self)
      guard !dragBlocked, let start = pressStart, !app.sidebar.isDragging else { return }
      let at = convert(event.locationInWindow, from: nil)
      guard hypot(at.x - start.x, at.y - start.y) >= 10 else { return }
      dragging = true
      press.up(self)
      app.dragController.beginFavoriteDrag(tab)
    }
  }
  // Pointer action: favorite-drag, favorite-click
  override func mouseUp(with event: NSEvent) {
    defer { pressStart = nil; dragging = false }
    if dragging {
      if let row, row.drag.lifted?.favorite == true { row.drag.ended(app: app, at: row.convert(event.locationInWindow, from: nil)) }
      return
    }
    let inside = press.isPressed
    press.up(self)
    if inside { app.clickFavorite(tab, goesHome: pressGoesHome) }
  }
}

/// The strip's tints (`SidebarTint`): the accent in Magic, else Main's color (the accent); a neutral selection stays
/// neutral.
@MainActor
enum StripColors {
  static func selected(_ app: AppState) -> NSColor {
    app.palette.neutralSelection?.page ?? app.palette.accent.opacity(0.25)
  }

  static func hover(_ app: AppState) -> NSColor {
    app.palette.neutralSelection == nil ? app.palette.accent.opacity(0.25 * 2 / 3) : app.palette.frameHighlight
  }
}

/// The workspace's chip at the strip's start (the workspace row's layout, or the floating strip): its
/// icon and name and a ▾ on the frame's highlight at 70 %, r10, 30 tall; a click lists the workspaces.
@MainActor
final class StripWorkspaceChip: NSView {
  private let app: AppState
  private var drop: StripWorkspaceDrop?
  var workspace: Workspace? {
    didSet {
      guard workspace !== oldValue else { return }
      observe()
      drop?.reposition()
      drop?.updateSettings()
    }
  }
  private let fill = StillLayer()
  /// The workspace's tile at 22 pt (`WorkspaceTileView` framed 22 × 22, its 38 pt tile unlit and centered on it): its icon
  /// as the column draws it (18 pt medium in a 24 pt box, images r5), or Dew's own workspace's glyph at 22 pt.
  private let icon = StillLayer()
  private var springGlyph: SpringGlyph?
  /// An incognito workspace's hat and glasses in the tile's top-right corner (`WorkspaceTileView.cornerBadge`), unlit.
  private let corner = StillLayer()
  private let name = Label(labelWithString: "")
  private let chevron = StillLayer()
  private var observation: StateObservation?
  /// How far the capsule reaches past its own content, holding Tidy and Clear after a short rule
  /// (laid by the row over this part); the chip's own press stops where its content does.
  private(set) var grownBy: CGFloat = 0
  private var growMotion: Animation?
  private let divider = StillLayer()
  /// The rule before Tidy and Clear: 1 pt, 14 tall, primary at 12 %.
  static let dividerSize = CGSize(width: 1, height: 14)

  /// What the chip shows, read in its observation.
  private struct Shown: Equatable {
    var title = ""
    var icon: WorkspaceIcon?
    var loaded: NSImage?
    var glyph: SpecialWorkspaceGlyph?
    var glyphInk = NSColor.clear
    var grayed = false
    var highlight = NSColor.clear
    /// The hat and glasses: an incognito workspace whose icon isn't them already.
    var incognitoBadge = false
    var background = NSColor.clear
  }
  private var shown = Shown()

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    fill.cornerRadius = Metrics.tabRowCornerRadius
    fill.cornerCurve = .continuous
    layer?.addSublayer(fill)
    layer?.addSublayer(icon)
    layer?.addSublayer(corner)
    layer?.addSublayer(chevron)
    divider.isHidden = true
    layer?.addSublayer(divider)
    DewType.track(name, 13, weight: .semibold)
    name.textColor = .labelColor
    name.lineBreakMode = .byTruncatingTail
    name.maximumNumberOfLines = 1
    addSubview(name)
    addGestureRecognizer(TitlebarClickClaim(target: nil, action: nil))
    setAccessibilityElement(true)
    setAccessibilityRole(.popUpButton)
    ViewAnchors.anchor(self, "strip.workspace")
    Pointer.button(self) { true }
    // A new Text size: the name measured again.
    DewType.observe(self) { [weak self] in self?.needsLayout = true }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  /// Its press is its own, not its label's or icon's.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, let superview else { return nil }
    let local = convert(point, from: superview)
    return bounds.contains(local) && local.x < bounds.width - grownBy ? self : nil
  }
  override func accessibilityLabel() -> String? { "Workspace \(shown.title)" }

  /// Grows the capsule `by` past its content (room for Tidy and Clear), on `motion`.
  func grow(by: CGFloat, motion: Animation?) {
    guard by != grownBy else { return }
    grownBy = by
    growMotion = motion
    needsLayout = true
  }
  override func accessibilityPerformPress() -> Bool { toggleDrop(); return true }

  private func observe() {
    observation?.cancel()
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in self?.sync() })
    sync()
  }

  private func read() -> Shown {
    guard let ws = workspace else { return Shown() }
    var s = Shown()
    s.title = ws.displayTitle
    s.icon = ws.workspaceIcon
    s.loaded = WorkspaceIconImage.loadedImage(ws.workspaceIcon)
    s.glyph = SpecialWorkspaceGlyph.glyph(for: ws)
    s.glyphInk = SpecialWorkspaceGlyph.ink(for: ws, accent: app.palette.accent)
    s.grayed = ws.isGrayedOut && !ws.agentsNeedYou
    s.highlight = app.palette.frameHighlight
    s.incognitoBadge = ws.isPrivate && ws.icon != Workspace.incognitoIcon
    s.background = app.palette.background
    return s
  }

  private func sync() {
    shown = read()
    name.stringValue = shown.title
    invalidateIntrinsicContentSize()
    superview?.needsLayout = true
    needsLayout = true
  }

  private var chevronWidth: CGFloat {
    StripPill.symbolWidth("chevron.down", size: 9, weight: .bold, appearance: effectiveAppearance,
                              scale: window?.backingScaleFactor ?? 2)
  }

  /// The tile's 22 pt box from the chip's leading edge, and ▾'s ink from its trailing edge: a workspace's icon fills its
  /// 24 pt drawing with a little air of its own (a site's or a picture's), the chevron's ink none, so ▾ sits a little
  /// further in for the two ends to read alike.
  static let tileInset: CGFloat = 7
  static let chevronInset: CGFloat = 9

  /// Tile 22, name, ▾, 6 apart, as wide as it needs.
  override var intrinsicContentSize: NSSize {
    let text = ceil(name.intrinsicContentSize.width) - 4
    return NSSize(width: Self.tileInset + 22 + 6 + text + 6 + chevronWidth + Self.chevronInset, height: 30)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    invalidateIntrinsicContentSize()
    needsLayout = true
  }

  var workspaceButtonBounds: CGRect {
    CGRect(x: 0, y: 0, width: bounds.width - grownBy, height: bounds.height)
  }

  var workspaceIconBounds: CGRect {
    CGRect(x: Self.tileInset, y: ((bounds.height - 22) / 2).rounded(), width: 22, height: 22)
  }

  override var isHidden: Bool {
    didSet {
      guard isHidden != oldValue else { return }
      drop?.reposition()
      drop?.updateSettings()
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      DispatchQueue.main.async { [weak self] in self?.attachDrop() }
    }
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil {
      drop?.detach()
      drop = nil
    }
    super.viewWillMove(toWindow: newWindow)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    // The capsule takes the frame's change on the row's motion (growing round Tidy and Clear): the content stays where it is.
    LayerMotion.set(fill, frame: bounds, animation: growMotion)
    growMotion = nil
    let content = bounds.width - grownBy
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fill.backgroundColor = shown.highlight.opacity(0.7).cgColor(in: appearance)
    divider.isHidden = grownBy <= 0
    if grownBy > 0 {
      divider.frame = CGRect(x: content, y: ((bounds.height - Self.dividerSize.height) / 2).rounded(),
                             width: Self.dividerSize.width, height: Self.dividerSize.height)
      divider.backgroundColor = NSColor.labelColor.opacity(0.12).cgColor(in: appearance)
    }
    let box = workspaceIconBounds
    if let glyph = shown.glyph {
      icon.contents = nil
      let spring: SpringGlyph
      if let springGlyph {
        spring = springGlyph
      } else {
        spring = SpringGlyph()
        icon.addSublayer(spring.layer)
        springGlyph = spring
      }
      spring.layer.isHidden = false
      icon.isHidden = false
      icon.frame = box
      spring.show(glyph, open: false, frame: icon.bounds, color: shown.glyphInk, appearance: appearance, scale: scale, host: self)
    } else {
      springGlyph?.stop()
      springGlyph?.layer.isHidden = true
      if let wsIcon = shown.icon,
         let drawn = WorkspaceIconImage.draw(wsIcon, loaded: shown.loaded, color: nil, fontSize: 18, weight: .medium, box: 24,
                                            imageCornerRadius: 5, maxGlyphWidth: 38, appearance: appearance, scale: scale)
          .map({ shown.grayed ? WorkspaceIconImage.grayed($0, light: !ColorMath.isDark(appearance)) : $0 }) {
        icon.isHidden = false
        // The 24 pt box centered on the 22 pt tile, on whole pixels.
        icon.frame = Pixel.origin(drawn.frame.offsetBy(dx: box.minX - 1, dy: box.minY - 1), scale: scale)
        drawn.apply(to: icon)
      } else {
        icon.isHidden = true
      }
    }
    icon.opacity = shown.grayed ? Float(WorkspaceIconImage.grayedOpacity(emphasized: false, light: !ColorMath.isDark(appearance))) : 1
    // The tile's corner badge, as an unlit tile has it: 9 pt in a 12 pt box 2 pt in from the 38 pt tile's top-right corner
    // (the tile centered on the 22 pt frame), primary at 50 % and the badge at 50 %, on a 1 pt ring of the background.
    corner.isHidden = !shown.incognitoBadge
    if shown.incognitoBadge,
       let drawn = DewImage.nsImage(named: DewSymbol.incognito.rawValue).flatMap({
         WorkspaceRowTile.tint($0, NSColor.labelColor.opacity(0.5), pointSize: 9, appearance: appearance, scale: scale)
       }) {
      let tile = CGRect(x: box.midX - 19, y: box.midY - 19, width: 38, height: 38)
      let badgeBox = CGRect(x: tile.maxX - 2 - 12, y: tile.minY + 2, width: 12, height: 12)
      corner.contents = drawn.0
      corner.contentsScale = scale
      corner.bounds = CGRect(origin: .zero, size: drawn.1)
      corner.position = CGPoint(x: badgeBox.midX, y: badgeBox.midY)
      corner.opacity = 0.5
      corner.shadowColor = shown.background.cgColor(in: appearance)
      corner.shadowOpacity = 1
      corner.shadowRadius = 1
      corner.shadowOffset = .zero
    }
    let chevronW = chevronWidth
    let chevronX = content - Self.chevronInset - chevronW
    if let symbol = SymbolImages.image("chevron.down", pointSize: 9, weight: .bold, color: .secondaryLabelColor, appearance: appearance,
                                      scale: scale) {
      chevron.frame = CGRect(origin: symbol.origin(centeredIn: CGRect(x: chevronX, y: 0, width: chevronW, height: bounds.height), scale: scale),
                             size: symbol.size)
      symbol.apply(to: chevron)
    }
    CATransaction.commit()
    let textWidth = max(0, chevronX - 6 - (box.maxX + 6))
    let labelHeight = ceil(name.intrinsicContentSize.height)
    name.frame = CGRect(x: box.maxX + 6 - 2, y: ((bounds.height - labelHeight) / 2).rounded(), width: textWidth + 4, height: labelHeight)
    drop?.reposition()
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: workspace-row-open
  override func mouseDown(with event: NSEvent) { toggleDrop() }

  /// The workspace's menu, as its tile's in the column (`WorkspaceMenu`).
  // Pointer action: strip-workspace-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    guard let workspace else { return nil }
    return Menus.menu(WorkspaceMenu.items(for: workspace, app: app))
  }

  private func attachDrop() {
    guard drop == nil, window != nil else { return }
    var ancestor = superview
    while let view = ancestor {
      if let strip = view as? SidebarStrip {
        drop = StripWorkspaceDrop(chip: self, strip: strip, app: app)
        return
      }
      ancestor = view.superview
    }
  }

  private func toggleDrop() {
    attachDrop()
    drop?.toggle()
  }
}

/// The rail down the left beside a docked strip (`SidebarRail`; the workspace column on): the workspace tiles, then the
/// favorites, the special workspaces at the foot, as in the
/// sidebar's column.
@MainActor
final class SidebarRail: NSView {
  private let app: AppState
  private let column: WorkspaceColumn
  private let favorites: RailFavorites
  var isShownOnScreen = false {
    didSet {
      guard isShownOnScreen != oldValue else { return }
      favorites.shownOnScreen = isShownOnScreen
    }
  }

  /// Propagate hiding to `WorkspaceColumn` so it releases its `+` and tile drop frames when the rail is hidden (2026-12-06).
  override var isHidden: Bool {
    didSet {
      guard isHidden != oldValue else { return }
      column.isHidden = isHidden
    }
  }

  /// The strip's drag: while it carries a page the favorites take, they show as a drop area.
  weak var drag: StripDrag? { didSet { favorites.drag = drag } }
  var favoriteTileFrames: [CGRect] { favorites.tileFramesInWindow }

  /// Called when the rail's frame moves in the window (e.g. top/bottom switch) so drop targets stay current.
  func frameMoved() {
    column.needsLayout = true
    favorites.needsLayout = true
  }

  init(app: AppState) {
    self.app = app
    column = WorkspaceColumn(app: app)
    favorites = RailFavorites(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(column)
    column.afterTiles = favorites
    favorites.onSizeChange = { [weak column] in column?.needsLayout = true }
    ViewAnchors.anchor(self, "sidebar.rail")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { isShownOnScreen ? super.accessibilityChildren() : [] }
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  override func layout() {
    super.layout()
    // `WorkspaceListView(afterTiles:)` 44 pt wide, centered, 4 pt from the top and 8 from the bottom (the column's tiles
    // 3 pt in from its frame on each side, as in the sidebar).
    let width = Metrics.workspaceTilePitch + 6
    column.frame = CGRect(x: ((bounds.width - Metrics.workspaceTilePitch) / 2).rounded() - 3, y: 4, width: width,
                          height: max(0, bounds.height - 12))
  }
}

/// The rail's favorites, under the workspace tiles: a 24 pt rule (primary 10 %, 4 pt above and below), then their tiles, 6
/// apart.
@MainActor
final class RailFavorites: NSView {
  private let app: AppState
  private let rule = StripRule()
  private var tiles: [StripFavoriteTile] = []
  private var observation: StateObservation?
  var onSizeChange: (() -> Void)?
  var shownOnScreen = false {
    didSet {
      guard shownOnScreen != oldValue else { return }
      needsLayout = true
      if !shownOnScreen {
        tileFramesInWindow = []
        report(nil)
      }
    }
  }
  /// Fixed vertical tile places in window top-left coordinates, for `DragController.trackFavoriteDrag`.
  private(set) var tileFramesInWindow: [CGRect] = []
  /// The strip's drag (`StripDrag`). While it carries a page the favorites take (or the sidebar's page drag does, a pill
  /// pulled off the strip toward the rail), they're a drop area, as the column's favorites are in a drag: with none yet,
  /// "Drop here to add a favorite" in a tile's room (a star on the dashed outline, the column's `Favorites.DropArea`);
  /// with some, one outline round them, lit while the page is over them. The drop is the page drag's
  /// (`dropFrames.favorites`): a pill carried down off the strip is handed to it (`StripDrag.intoPageDistance`).
  weak var drag: StripDrag? { didSet { if drag !== oldValue { observation?.resync() } } }
  private let dropCell = StripDropTile(symbol: "star.fill", title: nil, identifier: "rail.favorites.drop")
  private let outline = DropOutline()
  /// The frame last written to `dropFrames.favorites` (window, top-left), nil when none.
  private var reported: CGRect?
  /// Last laid-out tile order and scope, so only mid-drag order changes within the same profile animate with `.fastSnap`.
  private var lastScope: FavoriteScope?
  private var lastOrder: [UUID] = []
  private var placedTiles: Set<UUID> = []

  /// What the rail's favorites show, read in their observation.
  private struct Shown: Equatable {
    var favoriteScope: FavoriteScope?
    var ids: [UUID] = []
    var order: [UUID] = []
    var placeholder: UUID?
    var dropping = false
    var lit = false
    var accent: NSColor = .accentMain
  }
  private var shown = Shown()

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    rule.color = { NSColor.labelColor.opacity(0.1) }
    addSubview(rule)
    addSubview(dropCell)
    outline.layer.isHidden = true
    outline.layer.zPosition = 5
    layer?.addSublayer(outline.layer)
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in self?.sync() })
    sync()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }

  private func read() -> Shown {
    var s = Shown()
    guard let ws = app.currentWorkspace else { return s }
    s.favoriteScope = ws.favoriteScope
    let set = app.library.favorites(for: ws)
    s.ids = set.map(\.id)
    s.order = (app.sidebar.favoriteDrag.map { $0.projected(set) } ?? set).map(\.id)
    s.placeholder = app.sidebar.favoriteDrag?.draggingFavorite.id
    s.accent = app.palette.accent
    // The page carried: the shared drag's, or the strip's local drag before handoff.
    let session = app.sidebar.tabDrag
    let page: BrowserTab? = session != nil ? (session?.movesGroup == true ? nil : session?.draggingTab) : drag?.draggedPage
    if let page, StripDrag.canDropFavorite(page, in: ws, emptySet: s.ids.isEmpty, app: app,
                                           rootsCount: session?.roots.count) {
      s.dropping = true
    }
    s.lit = s.dropping && app.sidebar.tabDrag?.hoveredTarget == .favorites
    return s
  }

  private func sync() {
    let old = shown
    shown = read()
    let tabs = app.currentWorkspace.map { app.library.favorites(for: $0) } ?? []
    let byID = Dictionary(tiles.map { ($0.tab.id, $0) }, uniquingKeysWith: { a, _ in a })
    var next: [StripFavoriteTile] = []
    for tab in tabs {
      if let tile = byID[tab.id], tile.tab === tab {
        next.append(tile)
      } else {
        let tile = StripFavoriteTile(app: app, tab: tab)
        tile.shownOnScreen = { [weak self] in self?.shownOnScreen ?? false }
        addSubview(tile)
        next.append(tile)
      }
    }
    for tile in tiles where !next.contains(where: { $0 === tile }) { tile.removeFromSuperview() }
    tiles = next
    isHidden = tiles.isEmpty && !shown.dropping
    if old.favoriteScope != shown.favoriteScope || isHidden {
      lastScope = nil
      lastOrder = []
      placedTiles.removeAll()
    }
    needsLayout = true
    if old.ids != shown.ids || (old.dropping && tiles.isEmpty) != (shown.dropping && tiles.isEmpty) {
      invalidateIntrinsicContentSize()
      onSizeChange?()
    }
    if isHidden {
      tileFramesInWindow = []
      report(nil)
    }
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil {
      tileFramesInWindow = []
      report(nil)
    }
    super.viewWillMove(toWindow: newWindow)
  }

  override func viewDidHide() {
    super.viewDidHide()
    tileFramesInWindow = []
    report(nil)
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    needsLayout = true
  }

  /// Nothing without favorites (but the drop area mid-drag); else the rule's 9 pt and each tile's 30, 6 apart.
  override var intrinsicContentSize: NSSize {
    let count = tiles.isEmpty ? (shown.dropping ? 1 : 0) : tiles.count
    guard count > 0 else { return NSSize(width: Metrics.workspaceTilePitch, height: 0) }
    return NSSize(width: Metrics.workspaceTilePitch, height: 9 + CGFloat(count) * (StripFavoriteTile.size.height + 6))
  }

  override func layout() {
    super.layout()
    rule.frame = CGRect(x: ((bounds.width - 24) / 2).rounded(), y: 4, width: 24, height: 1)
    let x = ((bounds.width - StripFavoriteTile.size.width) / 2).rounded()
    let places = tiles.indices.map { i in
      CGRect(x: x, y: 9 + 6 + CGFloat(i) * (StripFavoriteTile.size.height + 6),
             width: StripFavoriteTile.size.width, height: StripFavoriteTile.size.height)
    }
    let ordered = shown.order.compactMap { id in tiles.first { $0.tab.id == id } }
    let shownTiles = ordered.count == tiles.count ? ordered : tiles
    let sameScope = shown.favoriteScope == lastScope
    let reorder = sameScope && shown.order != lastOrder && !lastOrder.isEmpty ? AnimationPolicy.app(.fastSnap) : nil
    lastScope = shown.favoriteScope
    lastOrder = shown.order
    var seen: Set<UUID> = []
    for (tile, place) in zip(shownTiles, places) {
      let isNew = !placedTiles.contains(tile.tab.id)
      seen.insert(tile.tab.id)
      LayerMotion.set(tile, frame: place, animation: isNew ? nil : reorder)
      tile.alphaValue = tile.tab.id == shown.placeholder ? 0.35 : 1
    }
    placedTiles = seen
    let cell = tiles.isEmpty && shown.dropping
    dropCell.isHidden = !cell
    if cell {
      dropCell.frame = CGRect(x: x, y: 9 + 6, width: StripFavoriteTile.size.width, height: StripFavoriteTile.size.height)
      dropCell.show(lit: shown.lit, accent: shown.accent, cornerRadius: Metrics.tabRowCornerRadius)
    }
    let area = cell ? dropCell.frame : places.first.map { first in places.dropFirst().reduce(first) { $0.union($1) } }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    outline.layer.isHidden = cell || !shown.dropping || area == nil
    if !outline.layer.isHidden, let area {
      outline.update(area.insetBy(dx: -3, dy: -3), in: bounds, color: shown.accent, lit: shown.lit,
                     cornerRadius: Metrics.tabRowCornerRadius + 3, appearance: effectiveAppearance)
    }
    CATransaction.commit()
    // Fixed vertical tile places for docked rail favorite reordering (window top-left).
    if shownOnScreen, !isHiddenOrHasHiddenAncestor, let window, let content = window.contentView {
      tileFramesInWindow = places.map { place in
        let r = convert(place, to: nil)
        return CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
      }
    } else {
      tileFramesInWindow = []
    }
    // Report the drop area while favorites exist (for reordering and page drops) or while empty and taking a page.
    let reportArea = (shownOnScreen && (!tiles.isEmpty || shown.dropping)) ? area.map { $0.insetBy(dx: -6, dy: -6) } : nil
    report(reportArea)
  }

  /// Writes `dropFrames.favorites` (the window's top-left coordinates) on the next turn, after the layout pass; nil only
  /// over what this wrote (the column's favorites write theirs while the sidebar shows).
  private func report(_ local: CGRect?) {
    var frame: CGRect?
    if let local, let window, let content = window.contentView, !isHiddenOrHasHiddenAncestor {
      let r = convert(local, to: nil)
      frame = CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
    }
    guard frame != reported || (frame != nil && app.sidebar.dropFrames.favorites != frame) else { return }
    let previous = reported
    reported = frame
    let app = self.app
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        if let self, self.reported != frame { return }
        if let frame {
          if app.sidebar.dropFrames.favorites != frame { app.sidebar.dropFrames.favorites = frame }
        } else if app.sidebar.dropFrames.favorites == previous {
          app.sidebar.dropFrames.favorites = nil
        }
      }
    }
  }
}

// MARK: A click outside the drawer closes it

extension SidebarStrip {
  /// A click outside the open drawer closes it (2026-12-12), as a click outside ☰'s list closes that: on the page, the
  /// title row, the strip's empty span (its window-drag surface), anywhere else in this window. One on a pill, a
  /// favorite or the rail waits for its release, after the click's own action (its pill closes it, another folder's
  /// opens that one), and closes it only if nothing was dragged meanwhile: a pill carried into the open drawer, or a
  /// tile reordered in the rail, keeps it. Clicks in the drawer are its own (a page picked there opens and the drawer
  /// stays); a drag under way, here or the page drag, is left alone.
  fileprivate func watchOutsideClick() {
    guard outsideClickMonitor == nil else { return }
    // Pointer action: none — a click outside the open drawer closes it, as a popover's would (plumbing)
    outsideClickMonitor = NSEvent.addLocalMonitorForEvents(
      matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .otherMouseDown]
    ) { [weak self] event in
      MainActor.assumeIsolated { self?.outsideClick(event) }
      return event
    }
  }

  private func outsideClick(_ event: NSEvent) {
    let drag = row.drag
    // A drag of any kind under way (a pill or favorite lifted, a rail tile carried by the sidebar's drag): its release
    // isn't a click. Read before the release reaches the drag, which ends it.
    let dragging = drag.lifted != nil || app.sidebar.isDragging
    if event.type == .leftMouseDragged {
      if dragging, outsidePress?.dragged == false { outsidePress?.dragged = true }
      return
    }
    if event.type == .leftMouseUp {
      guard let press = outsidePress else { return }
      outsidePress = nil
      guard !press.dragged, !dragging else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.app.sidebar.stripDropDown == press.open, self.row.drag.lifted == nil,
              self.row.drag.liftGeneration == press.lift, !self.app.sidebar.isDragging else { return }
        self.app.sidebar.stripDropDown = nil
      }
      return
    }
    outsidePress = nil
    guard let window, event.windowNumber == window.windowNumber, let open = app.sidebar.stripDropDown,
          open != SidebarUIState.stripAllPagesID, app.stripDrawerItem != nil, !drawerClip.isHidden, !dragging else { return }
    // What the click lands on (the window's own hit test: the drawer's shadow and the strip's own empty span aren't
    // theirs).
    let hit = window.contentView?.superview?.hitTest(event.locationInWindow)
    if let hit, hit.isDescendant(of: drawer) { return }
    // Only these wait for their release: the strip's drag surface moves the window in the window server's loop, so its
    // release never comes back here, and the strip's other controls don't need to act first.
    if event.type == .leftMouseDown, let hit, waitsForRelease(hit) {
      outsidePress = (open, drag.liftGeneration, false)
      return
    }
    app.sidebar.stripDropDown = nil
  }

  /// A press here can be a click or the start of a drag: a pill, a favorite's tile, the rail.
  private func waitsForRelease(_ hit: NSView) -> Bool {
    hit.isDescendant(of: row.pills) || hit.isDescendant(of: rail)
      || sequence(first: hit, next: \.superview).contains { $0 is StripFavoriteTile }
  }
}

extension AppState {
  /// The strip's drop-down `id` closed or went with its pill: it no longer holds the strip out (`showingStripDropDown`).
  func stripDropDownGone(_ id: UUID) {
    if sidebar.stripDropDown == id { sidebar.stripDropDown = nil }
    layout.showingStripDropDown = stripHoldsOut
  }

  /// What's open holds a hover-revealed strip out: ☰'s list, or a drawer with its folder or page there.
  var stripHoldsOut: Bool { sidebar.stripDropDown == SidebarUIState.stripAllPagesID || stripDrawerItem != nil }
}

/// A drawer's or the All Pages list's panel, its frame what shows of it (not the shadow's room round it). A link or a
/// file dragged over it goes to its strip (`SidebarStrip.dropTarget`), which opens it as a page over a folder's drawer
/// or the All Pages list and refuses it over the favorites' drawer, so it never reaches the page behind the panel.
final class StripDropPanel: NSView {
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    // Pointer action: sidebar-drop
    registerForDraggedTypes(SidebarStrip.dropTypes)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { SidebarStrip.dropTarget(of: self)?.draggingEntered(sender) ?? [] }
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { SidebarStrip.dropTarget(of: self)?.draggingUpdated(sender) ?? [] }
  // Pointer action: sidebar-drop
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { SidebarStrip.dropTarget(of: self)?.performDragOperation(sender) ?? false }
}
