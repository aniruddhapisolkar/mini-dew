import AppKit
import DewCore
import Foundation
import Observation

/// A pill dragged along the strip or its drawer (`SidebarStripRow`, docs/sidebar-placement.md): the other pills part to
/// show the sidebar's dashed slot where it lands; over a folder's middle (or a page with subpages) it goes in, and held
/// there that folder's drawer opens. A held page pill offers Folder and Subpage as allowed (2026-12-07).
/// Let go, it drops through the
/// list's own resolver, one Undo. Pulled down past the strip, the sidebar's page drag takes it (drag-to-split).
/// One per window's strip, shared by the strip's row and its drawer.
@MainActor
@Observable
final class StripDrag {
  enum RowKind { case strip, drawer }

  /// What's being dragged: its entry (drawn following the pointer), what moves, its width and where it was held.
  struct Lifted {
    var entry: StripRowEntry
    var dragged: StripDragged
    var width: CGFloat
    /// The pointer from the pill's leading edge and top when it was pressed.
    var grab: CGSize
    /// The row it came from.
    var from: RowKind
    /// A pair's side half, pulled out of its pill: the pill (its main page) stays where it is.
    var sideHalf = false
    /// A favorite's tile, from the well (`favoriteMoved`).
    var favorite = false
    /// Owned by `DragController` (a title drag or docked rail favorite drag entering the strip): `DragController` owns
    /// the preview panel, cursor, hover split and release lifecycle.
    var external = false
    /// The pickup gap and frame while the column's pickup band holds (2026-12-06).
    var home: Int?
    var homeDivider: (id: UUID, after: Bool)?
    var homeFrame: CGRect?
    /// Where the pointer was pressed, in strip space.
    var homeStart: CGPoint?
  }

  /// Source-row home descriptor for a live All Pages drag after the list fades: returning deliberately to this row
  /// reclaims and reveals the original home instead of dropping onto a pane card behind it (N8, 2026-12-07).
  struct AllPagesSourceHome {
    var rowRect: CGRect
    var pageID: UUID
    var armed = false
    var returned = false
  }

  /// Monotonic per-lift identity so deferred release-monitor callbacks from an earlier lost gesture never cancel or
  /// finish a replacement lift (N10, 2026-12-07). A press that lifted something moved it on: a click outside the drawer
  /// closes it only when it lifted nothing (`SidebarStrip.outsideClick`).
  @ObservationIgnored private(set) var liftGeneration: UInt64 = 0
  @ObservationIgnored private(set) var activeLiftID: UInt64?
  @ObservationIgnored var allPagesHome: AllPagesSourceHome?
  /// Reveals (`true`) or re-fades (`false`) the carried All Pages list panel on deliberate return to `allPagesHome` (N8).
  @ObservationIgnored var onAllPagesHomeRevealed: (@MainActor (Bool) -> Void)?
  /// Synchronous hooks into `StripPills` so sticky section/Pin exclusion clears at the actual exit/handoff transition
  /// before any back-to-back return release runs (N12, 2026-12-07).
  @ObservationIgnored var onClearStuckExclusion: (@MainActor () -> Void)?
  @ObservationIgnored var onPointerMoved: (@MainActor (CGPoint) -> Void)?

  private(set) var lifted: Lifted?
  /// A favorite dragged, as the column's tiles drag (`DragController.beginFavoriteDrag`): over the well it moves between
  /// the favorites' places (`FavoriteDragSession`), the well showing it at its place, faded; off the well, over the pills
  /// or a drawer, the slot shows where it lands, and let go there it leaves the favorites for that place
  /// (`SidebarStripRow.dropFavorite`). It pairs with nothing and never goes into the page.
  @ObservationIgnored private(set) var favoriteSession: FavoriteDragSession?
  /// The favorites in the well's order mid-drag (the dragged one at its place), by page id; nil without one.
  private(set) var favoriteOrder: [UUID]?
  /// Over the well: let go, the favorites take the shown order.
  private(set) var overFavoriteWell = false
  /// The well and its tiles (in the shown order), in the strip's space, as the row lays them out.
  @ObservationIgnored var favoritesWell: CGRect?
  @ObservationIgnored var favoriteTileFrames: [CGRect] = []
  /// The pointer, in the strip's space (`StripDrag.space`).
  private(set) var pointer: CGPoint = .zero
  /// The row under the pointer and where the dragged pill would land in it.
  private(set) var row: RowKind = .strip
  private(set) var target: StripTarget?
  /// The same section destination and prepared session light and commit the drop (2026-12-06).
  @ObservationIgnored private var sectionTarget: StripSectionTarget?
  /// A release now makes Main's first page of what's carried, by the strip's + (not by Main's cell): + lights for it.
  var createsAtMainStart: Bool { sectionTarget == .create(.main) && !overMainCell }
  @ObservationIgnored private(set) var carriedSession: TabDragSession?
  @ObservationIgnored private var placement: StripPlacement?
  private(set) var slotIndented = false
  private(set) var slotDivider: UUID?
  private(set) var slotAfterDivider = false
  private(set) var overDrawerDropArea = false
  /// A held row is ready, or a held pill is offering explicit destinations.
  private(set) var holdReady = false
  private(set) var pageDropOffer: StripPageDropOffer?
  private(set) var freezesPillSlot = false
  private struct PageHold {
    var id: UUID
    var point: CGPoint
    var since: TimeInterval
  }
  private struct PageHover {
    var pending: PageHold?
    var offer: StripPageDropOffer?
    var freezesSlot: Bool { pending != nil || offer != nil }
  }
  @ObservationIgnored private var pageHold: PageHold?
  /// Over the empty Side section's cell (`sideCellTarget`): let go, the page goes to Side, as on the column's empty Side
  /// section's drop area (`EmptyDropArea`). The "Side" label itself is no drop area, as the column's header isn't: over it
  /// a page lands at Side's top, or with Side empty at Main's end (`SidebarStripRow.sideLabelGap`).
  private(set) var overSideCell = false
  /// Over Main's cell with nothing of Main's under the hairline (`mainCellTarget`): let go, the page (or folder) goes to
  /// Main, unpinned, as on the column's empty Main drop area (with every Main page pinned there was no place
  /// to drop a page as a plain Main page).
  private(set) var overMainCell = false
  /// The slot stands in the strip's Pinned section (`SidebarStripRow.pinnedGaps`): let go, the page is pinned there. The
  /// section's outline lights.
  private(set) var slotInPinned = false
  /// The slot's place: before or after an entry (by id).
  private(set) var slotBefore: UUID?
  private(set) var slotAfter: UUID?
  /// The row the slot shows in (it stays there while the pointer is over a pill's middle).
  private(set) var slotRow: RowKind?
  /// The pill handed to the sidebar's page drag (pulled into the page): nothing here until it's let go.
  var handedOff = false
  /// The page drag didn't take it (`DragController.beginTabDrag` refused the page): not offered again this drag.
  @ObservationIgnored var refusedHandOff = false
  /// The existing `TabDragSession` passed from `DragController` for an external (title) drag, cleared on reset.
  @ObservationIgnored private(set) var externalSession: TabDragSession?
  @ObservationIgnored private var favoriteFits = true
  /// Canceled drags so far: a press that started before one doesn't start another (`StripPills.pressDragged`); a new
  /// press does.
  @ObservationIgnored private(set) var cancels = 0
  /// The Pinned section's "Drop here to pin" at its end (`StripPills`' pin cell, the column's `PinDropArea`), in the
  /// strip's space: let go on it, the page is pinned at the section's end. It takes the page only once armed (`CellArm`).
  @ObservationIgnored var pinCellTarget: CGRect?
  /// With no favorite yet, the favorites' "Drop here to add a favorite" at their place (the column's `Favorites.DropArea`).
  @ObservationIgnored var favoritesCellTarget: CGRect?
  /// With Side empty, its "Drop here" after the "Side" label at the row's end (the column's empty Side section's area).
  @ObservationIgnored var sideCellTarget: CGRect?
  /// Main's drop area after the Pinned section's line while nothing of Main's is under it (but what's dragged).
  @ObservationIgnored var mainCellTarget: CGRect?
  /// A move this far across a drop cell from where the pointer was when it showed arms it.
  nonisolated static let pinCellArmDistance: CGFloat = 16
  static var homeTravel: CGFloat { RowSize.pitch / 2 }
  /// A drop cell opens as the drag begins, maybe under the pointer that picked a pill up (the row's start for the
  /// favorites' and the Pinned section's, its end for Side's): it takes the page only once the pointer has been off it,
  /// or moved across it from where it was when it showed.
  struct CellArm {
    private var start: CGPoint?
    private(set) var armed = false
    mutating func note(_ cell: CGRect?, pointer: CGPoint, on: Bool, distance: CGFloat = StripDrag.pinCellArmDistance,
                       horizontalOnly: Bool = false) {
      guard cell != nil else { return }
      if start == nil { start = pointer }
      if !on || start.map({
        let dx = pointer.x - $0.x
        return (horizontalOnly ? abs(dx) : hypot(dx, pointer.y - $0.y)) > distance
      }) == true { armed = true }
    }
    mutating func arm() { armed = true }
  }
  /// The section boundary follows the row even when the visible rule is clipped (2026-12-06).
  @ObservationIgnored var pinnedRuleX: CGFloat?
  @ObservationIgnored var pinnedRuleHit: CGRect?
  @ObservationIgnored var favoritesArm = CellArm()
  @ObservationIgnored var mainArm = CellArm()
  @ObservationIgnored private var pinCellArm = CellArm()
  @ObservationIgnored private var stickyPinArm = CellArm()
  @ObservationIgnored var pickedUpAt: TimeInterval?
  /// Monotonic clock for drag age thresholds (`CACurrentMediaTime` in production; tests may inject a controlled clock).
  @ObservationIgnored var clock: @MainActor () -> TimeInterval = { CACurrentMediaTime() }
  @ObservationIgnored private var pinPickup: CGPoint?
  @ObservationIgnored private var timingRetrack: DispatchWorkItem?
  /// The pointer has left the lifted pill's own frame (`Lifted.homeFrame`), or the row moved under it.
  @ObservationIgnored private var leftHome = false
  private(set) var overPinCell = false
  /// The strip's row's view, the drag's space: a release the pill missed is placed in it (`watchRelease`).
  @ObservationIgnored weak var space: NSView?
  /// What's lifted can be pinned by the Pin drop area, as the column's "Drop here to lock" shows for it: a page, a Side
  /// page or a folder not above the hairline already (`SidebarRowsBuilder.startsAboveHairline`), not in Quick.
  private(set) var pinnable = false
  /// Over the favorites' well, or the pin target at the pills' start (`favoritesTarget`, `pinTarget`): let go, the page
  /// becomes a favorite, or is pinned, as the column's drop areas do (`Favorites.DropArea`, `PinDropArea`).
  private(set) var overFavorites = false
  private(set) var overPin = false
  /// The two drop areas while a page is dragged, in the strip's space, as the row lays them out (nil: not shown).
  @ObservationIgnored var favoritesTarget: CGRect?
  @ObservationIgnored var pinTarget: CGRect?
  /// The favorites' well, when it takes a dragged page too (its outline shows): let go on it, as on Favorite.
  @ObservationIgnored var favoritesWellTarget: CGRect?
  /// A mouse-up while a pill is lifted (`watchRelease`): one the pill it started on missed (its row made again under
  /// the drag) still ends the drag where it shows, so a lifted pill never stays stuck to the pointer.
  @ObservationIgnored private var releaseMonitor: Any?
  @ObservationIgnored private var resignObserver: NSObjectProtocol?

  /// The split screen's drop area this drag opened over the page (hover mode, as the column's page drag opens it,
  /// `DragController.beginTabDrag`): closed again when the drag ends here, handed over when the page drag takes it.
  @ObservationIgnored var openedHover = false

  /// The page being dragged here (not handed off), if it's a page.
  var draggedPage: BrowserTab? {
    guard let lifted, !handedOff, case .page(let page) = lifted.dragged else { return nil }
    return page
  }

  /// Something lifted here, still on the strip or handed to the page drag over the page: the strip's drop areas stay
  /// for the whole drag wherever the pointer is, as the column's do while a row is dragged over the page, and take it
  /// again once it's back on the strip.
  var showsDropAreas: Bool { lifted != nil }

  /// The page lifted here, on the strip or handed off (`showsDropAreas`).
  var liftedPage: BrowserTab? {
    guard let lifted, case .page(let page) = lifted.dragged else { return nil }
    return page
  }

  /// The rows the pointer is checked against, built without the dragged pill.
  @ObservationIgnored private var stripRow: SidebarStripRow?
  @ObservationIgnored private var drawerRow: SidebarStripRow?
  @ObservationIgnored private var springTimer: DispatchWorkItem?
  @ObservationIgnored private var springFolder: UUID?

  // Frames in the strip's space, by entry id, written as the pills lay out.
  @ObservationIgnored private(set) var stripFrames: [UUID: CGRect] = [:]
  @ObservationIgnored var drawerFrames: [UUID: CGRect] = [:]
  @ObservationIgnored var drawerHeaderFrames: [UUID: CGRect] = [:]
  @ObservationIgnored var drawerViewport: CGRect?
  @ObservationIgnored var drawerDropArea: CGRect?
  @ObservationIgnored var drawerScrollEdges = (before: false, after: false)
  @ObservationIgnored var stripScrollEdges = (before: false, after: false)
  @ObservationIgnored var mainLabel: CGRect?
  @ObservationIgnored var mainCreateTarget: CGRect?
  @ObservationIgnored var stuckSectionLabel: CGRect?
  @ObservationIgnored var pinLabel: CGRect?
  @ObservationIgnored var isEdgeScrolling = false
  @ObservationIgnored private var edgeScrollingRow: RowKind?
  @ObservationIgnored private(set) var stripSlot: CGRect?
  @ObservationIgnored var drawerSlot: CGRect?
  /// The drawer's row (its well), and the strip's own row.
  @ObservationIgnored var drawerRect: CGRect?
  @ObservationIgnored var stripRect: CGRect = .zero
  /// The strip is the bottom one: its drawer hangs above it and a pill goes into the page pulled up, not down.
  @ObservationIgnored var atBottom = false
  @ObservationIgnored var sideLabel: CGRect?
  @ObservationIgnored var sideBoundaryX: CGFloat?
  /// The open drawer's pill, in the strip's space (clipped to the pills' row): the drawer hangs from it and moves with it
  /// as the row scrolls, reorders or resizes.
  private(set) var drawerAnchor: CGRect?
  /// The pills' row (what the strip shows of it), in the strip's space.
  @ObservationIgnored private(set) var pillsRect: CGRect = .zero
  @ObservationIgnored private var stripScrollX: CGFloat = 0

  func reportStripFrames(_ frames: [UUID: CGRect], slot: CGRect?, viewport: CGRect, scrollX: CGFloat) {
    let heldID = pageDropOffer?.pageID ?? pageHold?.id
    let heldPillMoved = heldID.map { frames[$0] != stripFrames[$0] } == true
    let viewportMoved = viewport != pillsRect || scrollX != stripScrollX
    stripFrames = frames
    stripSlot = slot
    pillsRect = viewport
    stripScrollX = scrollX
    guard heldID != nil, viewportMoved || heldPillMoved else { return }
    // A scroll, resize or reorder ends the hold before a release can use the old geometry (2026-12-08).
    pageDropOffer = nil
    pageHold = nil
    placement = nil
    carriedSession?.leaveTargets()
    retrack(after: 0)
  }

  func pageOffer(at point: CGPoint) -> StripPageDropOffer? {
    guard !isEdgeScrolling, let offer = pageDropOffer, offer.contains(point) else { return nil }
    return offer
  }

  func offersMainCell(in workspace: Workspace, showsCreate: Bool) -> Bool {
    guard let session = carriedSession ?? lifted?.dragged.session(),
          let destination = StripSectionTarget.mainCell(for: session, showsCreate: showsCreate) else { return false }
    return destination.accepts(session, in: workspace)
  }

  func offersSideCell(in workspace: Workspace) -> Bool {
    guard let session = carriedSession ?? lifted?.dragged.session() else { return false }
    return StripSectionTarget.empty(.side).accepts(session, in: workspace)
  }

  /// The open drawer's pill laid out at `frame` (strip space).
  func anchorDrawer(_ frame: CGRect?) {
    guard frame != drawerAnchor else { return }
    drawerAnchor = frame
  }

  /// The coordinate space the strip's drag works in (the strip and its drawer).
  static let space = "strip.drag"
  /// How long a folder (or a page with subpages) is held under a dragged pill before its drawer opens.
  static let springDelay: TimeInterval = 0.6
  /// How far a pill is pulled below the strip before the sidebar's page drag takes it: a hand's drift along the strip
  /// (20-odd pt, a real pointer's) stays the strip's.
  static let intoPageDistance: CGFloat = 40
  /// Back within this of the strip (or onto its drawer), a pill the page drag took is the strip's again.
  static let backOnStripSlop: CGFloat = 8

  var isDragging: Bool { lifted != nil && !handedOff }
  /// Driven by `DragController` (title drag or docked rail favorite drag).
  var isExternal: Bool { lifted?.external == true }
  /// Currently tracking an external `DragController` drag over the strip or its drawer.
  var isExternalActive: Bool { isExternal && !handedOff }

  /// Matches the column's favorite eligibility (`Favorites.takesDraggedPage` + `DragController.acceptsDrop`):
  /// real non-favorite page of a matching editable scope, not in Agents, with room in the set; when the set is empty,
  /// only a single carried root can open and hit the drop area (2026-12-06).
  static func canDropFavorite(_ page: BrowserTab, in workspace: Workspace, emptySet: Bool, app: AppState,
                              rootsCount: Int? = nil) -> Bool {
    guard !page.isFavorite, page.workspace?.isAgents != true,
          let scope = workspace.editableFavoriteScope, page.workspace?.editableFavoriteScope == scope,
          app.actions.canMakeFavorite(page) else { return false }
    if emptySet {
      let sessionRoots: Int? = {
        if let active = app.sidebar.tabDrag, active.draggingTab === page { return active.roots.count }
        if let carried = app.dragController.strip?.row.drag.carriedSession, carried.draggingTab === page {
          return carried.roots.count
        }
        return nil
      }()
      let roots = rootsCount ?? sessionRoots ?? TabDragSession(draggingTab: page).roots.count
      guard roots <= 1 else { return false }
    }
    return true
  }

  func isLifted(_ id: UUID) -> Bool { lifted?.entry.id == id && !handedOff && lifted?.sideHalf == false }

  /// What's dragged is carried shrunk to its icon, and its slot in the row is as wide: the rows barely move, so where it
  /// lands shows, not what it is. A pair keeps its two favicons (`StripPill.iconPairWidth`); a side half pulled out of its
  /// pair is its own page's icon.
  static let carriedWidth: CGFloat = 36

  static func carriedWidth(_ dragged: StripDragged, sideHalf: Bool) -> CGFloat {
    if !sideHalf, case .page(let page) = dragged, !page.displayInSideView, page.workspace?.attachedSide(of: page) != nil {
      return StripPill.iconPairWidth
    }
    return carriedWidth
  }

  // MARK: The drag

  /// A drag of `entry` (its pill at `frame`) moved to `point`: starts it on the first move.
  func moved(_ entry: StripRowEntry, frame: CGRect, from: RowKind, start: CGPoint, to point: CGPoint, app: AppState) {
    if lifted == nil || lifted?.entry.id != entry.id {
      guard let dragged = entry.dragged else { return }
      // The column's pickup rules: a thread's chat stays first in its folder, in Agents (`DragController.beginTabDrag`).
      if app.currentWorkspace?.isAgents == true {
        guard case .page(let page) = dragged, page.dewPage != .agentThread else { return }
      }
      // A paired pill pulled by its side half drags the side page (out of the pair, `TabDropResolver.leavePair`): only
      // where its half shows (an icon-only pill has none to grab).
      var what = dragged
      var sideHalf = false
      // Its right half or right favicon (a pinned pair and a pair shrunk to icons show both, `StripPill.iconPairWidth`).
      let pairMain: BrowserTab? = {
        switch entry.kind {
        case .item(.page(let main, _)), .item(.pinned(let main, _)): return main
        default: return nil
        }
      }()
      if let main = pairMain, let side = main.workspace?.attachedSide(of: main), frame.width >= StripPill.iconPairWidth - 1,
         start.x > frame.midX {
        what = .page(side)
        sideHalf = true
      }
      // Shrunk to its icon (`carriedWidth`), centered under the pointer at the height it was pressed.
      let width = Self.carriedWidth(what, sideHalf: sideHalf)
      liftGeneration &+= 1
      activeLiftID = liftGeneration
      lifted = Lifted(entry: entry, dragged: what, width: width, grab: CGSize(width: width / 2, height: start.y - frame.minY),
                      from: from, sideHalf: sideHalf)
      lifted?.homeStart = start
      lifted?.homeFrame = frame
      if from == .strip, !sideHalf, let workspace = app.currentWorkspace {
        lifted?.home = SidebarStripRow.home(of: what, in: workspace)
      } else if from == .strip, sideHalf, let main = pairMain, let workspace = app.currentWorkspace {
        lifted?.home = SidebarStripRow.strip(for: workspace, dragged: what).entries.first { $0.id == main.id }?.gapAfter
      } else if from == .drawer, !sideHalf, let item = app.stripDrawerItem {
        if let home = SidebarStripRow.drawerHome(of: what, in: item) {
          lifted?.home = home.gap
          lifted?.homeDivider = home.divider.map { ($0, home.afterDivider) }
        }
      }
      leftHome = false
      handedOff = false
      // Freeze the carried session and pickup clock at lift so handoff/reclaim keep the original payload and timers (2026-12-06).
      carriedSession = what.session()
      pickedUpAt = clock()
      // A drawer or All Pages press starts off the strip, even when its first drag event arrives on Pin (2026-12-07).
      let startsOffStrip = from == .drawer && !stripRect.contains(start)
      pinPickup = startsOffStrip ? nil : start
      if startsOffStrip { armDropCells() }
      pinnable = Self.pinnable(what, app: app)
      openHoverSplit(app)
      // A drag holds a floating strip out, as the column's page drag holds the floating sidebar (`EdgeReveal`).
      app.layout.isDraggingSidebarItem = true
      watchRelease(app)
#if DEW_E2E
      StripPillDragProbe.changes = 0
#endif
    }
#if DEW_E2E
    StripPillDragProbe.changes += 1
    StripPillDragProbe.translation = CGSize(width: point.x - start.x, height: point.y - start.y)
#endif
    moveLifted(to: point, app: app)
  }

  func moveLifted(to point: CGPoint, app: AppState) {
    pointer = point
    onPointerMoved?(point)
    guard let lifted else { return }
    // A row of ☰'s list still at its own place there (`StripPagesList`'s pickup place): the strip's drag from its lift
    // (its pages, its clock, its preview), aimed at nothing and handed nowhere until it leaves that place.
    let held = StripListCarry.holdsPlace(self)
    if held != heldInList { heldInList = held }
    if held { return holdAtListPlace() }
    refreshAllPagesHome()
    if var home = allPagesHome, !home.armed, !home.rowRect.contains(point) {
      home.armed = true
      allPagesHome = home
    }
    let assessment = assessHandoff(at: point, lifted: lifted, app: app)
    // Taken by the page drag, then brought back onto the strip (or its drawer, or its All Pages source row): the
    // strip's again, its slot and targets with it, so a drag that strayed into the page and came back still lands here.
    if handedOff,
       backOnStrip(point, outsideWindow: assessment.outsideWindow, overWorkspaceDrop: assessment.overWorkspaceDrop,
                   overRail: assessment.overRail, overExternalPage: assessment.overExternalPage,
                   overAllPagesHome: assessment.overAllPagesHome),
       app.sidebar.isDragging {
      reclaimFromSharedDrag(app: app)
    }
    if var home = allPagesHome {
      let returning = assessment.overAllPagesHome && !handedOff
      if home.returned != returning {
        home.returned = returning
        allPagesHome = home
        onAllPagesHomeRevealed?(returning)
      }
    }
    guard !handedOff else { return }
    if transferToSharedDrag(assessment, lifted: lifted, app: app, trackCurrentEvent: true) {
      // Over the page the row keeps its shape: the pill's own place is held by its slot (a drop that misses leaves it
      // there), so the drop areas, which stay, don't slide from under a pointer coming back for them.
      if let home = lifted.home, let workspace = app.currentWorkspace {
        row = lifted.from
        let source = row == .strip
          ? SidebarStripRow.strip(for: workspace, dragged: lifted.dragged, session: carriedSession)
          : app.stripDrawerItem.map { SidebarStripRow.drawer(for: $0, dragged: lifted.dragged, session: carriedSession) }
        if let source, source.gaps.indices.contains(home) {
          setTarget(.gap(home), in: source, divider: lifted.homeDivider?.id, afterDivider: lifted.homeDivider?.after == true)
        }
      }
      if assessment.overRail { app.dragController.retrackAfterListMoved() }
#if DEW_E2E
      StripPillDragProbe.handOffs += 1
      StripPillDragProbe.afterHandOff = app.sidebar.tabDrag != nil
#endif
      return
    }
    track(app)
  }

  /// A favorite's tile in the well (at `frame`, strip space) dragged to `point`: starts the drag on the first move.
  func favoriteMoved(_ tab: BrowserTab, frame: CGRect, start: CGPoint, to point: CGPoint, app: AppState) {
    if lifted?.entry.id != tab.id {
      guard lifted == nil, let session = FavoriteDragSession(draggingFavorite: tab) else { return }
      favoriteSession = session
      liftGeneration &+= 1
      activeLiftID = liftGeneration
      lifted = Lifted(entry: StripRowEntry(kind: .item(.page(tab, subpages: [])), gapBefore: -1, gapAfter: -1), dragged: .page(tab),
                      // Held as on its tile, the 22 pt tile's grab moved into the 30 pt pill it's carried as (it rode 4 pt low).
                      width: frame.width, grab: CGSize(width: min(start.x - frame.minX, frame.width - 4),
                                                       height: start.y - frame.minY + (30 - frame.height) / 2),
                      from: .strip, favorite: true)
      handedOff = false
      favoriteFits = app.currentWorkspace.map { app.actions.canUnfavorite(tab, into: $0) } ?? false
      pinnable = favoriteFits && Self.pinsInPlace(app)
      favoriteOrder = favoriteIDs(app)
      // Holds a floating strip out, as any drag here does.
      app.layout.isDraggingSidebarItem = true
      watchRelease(app)
    }
    pointer = point
    track(app)
  }

  /// The well's order with the dragged favorite at its place.
  private func favoriteIDs(_ app: AppState) -> [UUID]? {
    guard let session = favoriteSession, let workspace = app.currentWorkspace else { return nil }
    return session.projected(app.library.favorites(for: workspace)).map(\.id)
  }

  /// A favorite over the well: only occupied tile places update the index (gaps keep the last valid index), firing
  /// alignment haptics on a change, as the column's grid does (`FavoriteGrid.place`). Returns whether it's over the well.
  private func trackFavoriteWell(_ app: AppState) -> Bool {
    guard let well = favoritesWell, well.contains(pointer), !favoriteTileFrames.isEmpty,
          let session = favoriteSession else { return false }
    if let place = favoriteTileFrames.firstIndex(where: { $0.contains(pointer) }), session.update(overPlace: place) {
      app.dragController.performHaptic()
      withAppAnimation(.fastSnap) { favoriteOrder = favoriteIDs(app) }
    }
    return true
  }

  /// An eligible visible pane card, workspace "+", or favorites target in `dropFrames` at `point` (window top-left):
  /// entering one hands off a strip page drag immediately even inside the near-strip band (2026-12-06).
  static func hitsExternalPageTarget(_ page: BrowserTab, atWindowTopLeft point: CGPoint, app: AppState) -> Bool {
    let frames = app.sidebar.dropFrames
    if let f = frames.splitScreen, f.contains(point), page.workspace === app.currentWorkspace { return true }
    if let f = frames.visibleNewWorkspaceButton, f.contains(point), page.workspace?.isAgents != true { return true }
    if let f = frames.favorites, f.contains(point), let ws = app.currentWorkspace,
       canDropFavorite(page, in: ws, emptySet: app.library.favorites(for: ws).isEmpty, app: app) { return true }
    if DragController.otherPaneTakes(page, app: app) {
      if page.displayInSideView, let f = frames.mainCard, f.contains(point) { return true }
      if !page.displayInSideView || page.attachedToID != nil, let f = frames.sideCard, f.contains(point) { return true }
    }
    if let f = frames.pairCard, f.contains(point), DragController.pairTakes(page, app: app) { return true }
    return false
  }

  // MARK: External drags entering the strip (title bar and docked rail favorites)

  /// Starts showing strip drop areas for a `DragController`-owned drag (address/title drag or docked rail favorite drag).
  /// Preserves the existing `TabDragSession` and original pickup timestamp across owners (2026-12-06).
  func beginExternal(tab: BrowserTab, favorite: Bool, session externalSession: TabDragSession? = nil,
                     startedAt: TimeInterval? = nil, app: AppState) {
    guard lifted == nil, let workspace = app.currentWorkspace else { return }
    if favorite {
      guard app.actions.canUnfavorite(tab, into: workspace) else { return }
    } else {
      guard tab.workspace === workspace else { return }
    }
    self.app = app
    self.externalSession = externalSession
    carriedSession = externalSession ?? TabDragSession(draggingTab: tab)
    pickedUpAt = startedAt ?? clock()
    let sideHalf = !favorite && tab.attachedToID != nil
    let entry: StripRowEntry
    if !favorite, !sideHalf, let existing = SidebarStripRow.strip(for: workspace).entries.first(where: { $0.id == tab.id }) {
      entry = existing
    } else {
      entry = StripRowEntry(kind: .item(.page(tab, subpages: [])), gapBefore: -1, gapAfter: -1)
    }
    liftGeneration &+= 1
    activeLiftID = liftGeneration
    lifted = Lifted(entry: entry, dragged: .page(tab), width: Self.carriedWidth(.page(tab), sideHalf: sideHalf),
                    grab: .zero, from: .strip, sideHalf: sideHalf, favorite: favorite, external: true)
    handedOff = true
    leftHome = true
    favoriteFits = favorite ? true : true
    pinnable = favorite ? Self.pinsInPlace(app) : Self.pinnable(.page(tab), app: app)
    // External drags start outside the strip, so drop cells (including inline and sticky Pin) are already armed on entry (2026-12-07).
    armDropCells()
  }

  /// Marks every strip drop cell armed once the pointer starts or travels outside the strip (2026-12-07).
  func armDropCells() {
    favoritesArm.arm()
    mainArm.arm()
    pinCellArm.arm()
    stickyPinArm.arm()
  }

  /// Tracks an active external drag over the strip or its drawer (`point` in window top-left coordinates).
  func trackExternal(atWindowTopLeft point: CGPoint, app: AppState) {
    guard isExternal, let space, let content = space.window?.contentView else { return }
    let local = space.convert(NSPoint(x: point.x, y: content.bounds.height - point.y), from: nil)
    handedOff = false
    pointer = local
    track(app)
  }

  /// Pointer moved off the strip/drawer during an external drag: clear local slot/highlights while keeping drop areas shown.
  func leaveExternal() {
    guard isExternal, !handedOff else { return }
    handedOff = true
    springTimer?.cancel()
    springTimer = nil
    clearTarget()
  }

  /// Commits an active external drag released over the strip or its drawer.
  func commitExternal(app: AppState) {
    guard isExternalActive else { return }
    _ = ended(app: app, at: nil)
    // The shared drag's own preview goes into the closed folder or divider that took the drop, as on the column's row.
    if let took = StripCommittedLanding.take(self) { app.dragController.landPreview(into: took) }
  }

  /// Ends an external drag when `DragController.finish()` runs (without counting as a local cancel).
  func endExternal() {
    guard isExternal else { return }
    reset()
  }

  /// Where the pointer is now: the row under it and its target there.
  private func track(_ app: AppState, stationaryRelease: Bool = false) {
    guard let lifted, let workspace = app.currentWorkspace else { return }
#if DEW_E2E
    StripPillDragProbe.waitingOnPage = false
#endif
    if carriedSession == nil {
      carriedSession = lifted.dragged.session()
      pickedUpAt = clock()
    }
    guard let session = carriedSession, let pickedUpAt else { return }
    // Leaving the visible strip toward the page makes even a shallow return a fresh hit (2026-12-07).
    let placementBand = Self.placesIn(stripRect, pills: pillsRect)
    let towardPage = atBottom ? pointer.y < stripRect.minY : pointer.y > stripRect.maxY
    let onPageOffer = pageOffer(at: pointer) != nil
    if lifted.from == .strip, towardPage, !onPageOffer { leaveStripPickup() }
    // Use the same source-row hit for the list's visibility and the release (2026-12-07).
    refreshAllPagesHome()
    if allPagesHome?.returned == true {
      clearTarget()
      return
    }
    sectionTarget = nil
    let age = clock() - pickedUpAt
    if let start = pinPickup {
      let alongStrip = start.x - pointer.x
      let towardStrip = atBottom ? pointer.y - start.y : start.y - pointer.y
      if alongStrip > DragController.pinRise || (lifted.from == .drawer && towardStrip > DragController.pinRise) || isEdgeScrolling {
        pinPickup = nil
      }
    }
    if lifted.favorite {
      let overWell = trackFavoriteWell(app)
      // Over the well it's a tile; off it, an icon as any dragged pill is (`carriedWidth`).
      let width = overWell ? (favoriteTileFrames.first?.width ?? StripFavoriteTile.wellSize.width) : Self.carriedWidth
      if overWell != overFavoriteWell || self.lifted?.width != width {
        withAppAnimation(.fastSnap) {
          overFavoriteWell = overWell
          self.lifted?.width = width
        }
      }
      if overWell {
        if overPin || overFavorites || overPinCell || overSideCell || overMainCell {
          withAppAnimation(.fastSnap) {
            overPin = false; overFavorites = false; overPinCell = false; overSideCell = false; overMainCell = false
          }
        }
        return clearPlacement(session)
      }
      // A favorite the workspace can't take as a page (a shared one in a private workspace): no place offered off the well.
      if !favoriteFits {
        if overPin || overFavorites || overPinCell || overSideCell || overMainCell {
          withAppAnimation(.fastSnap) {
            overPin = false; overFavorites = false; overPinCell = false; overSideCell = false; overMainCell = false
          }
        }
        return clearPlacement(session)
      }
    }
    // The pickup band along the row expires or breaks on leaving it, like the column's (2026-12-06).
    if !leftHome, let start = lifted.homeStart {
      let travel = lifted.from == .drawer ? abs(pointer.y - start.y) : abs(pointer.x - start.x)
      if travel > Self.homeTravel || age >= DragController.pickUpHold || isEdgeScrolling { leftHome = true }
    }
    let open = app.stripDrawerItem
    let inDrawer = !onPageOffer && open != nil && (drawerRect.map { (atBottom ? pointer.y <= $0.maxY + 2 : pointer.y >= $0.minY - 2)
      && $0.insetBy(dx: -8, dy: -8).contains(pointer) } ?? false)
    let inStrip = placementBand.contains(pointer)
    let inOriginalPill = lifted.homeFrame?.contains(pointer) == true
    let keepingPickup = !leftHome && !lifted.favorite
      && (inDrawer ? lifted.from == .drawer : (inStrip || inOriginalPill) && lifted.from == .strip)
    let onSticky = !inDrawer && !onPageOffer && stuckSectionLabel?.contains(pointer) == true
    let onStickyPin = onSticky && pinLabel?.contains(pointer) == true
    stickyPinArm.note(pinLabel, pointer: pointer, on: onStickyPin, distance: DragController.pinRise)
    // The favorites' well and the pin target first: over one, no slot in the row.
    let isPage: Bool = { if case .page = lifted.dragged { return true } else { return false } }()
    let acceptsFavorite: Bool = {
      guard !lifted.favorite, case .page(let page) = lifted.dragged else { return false }
      return Self.canDropFavorite(page, in: workspace, emptySet: app.library.favorites(for: workspace).isEmpty, app: app)
    }()
    // Off a cell only counts once it's laid out (on the lift's first move it isn't yet, and it opens under the pointer); a
    // move across it from where the pointer was when it showed counts too (the first page lifted, the cell opening
    // under the hand, then dragged on into it).
    let onFavoritesCell = acceptsFavorite && (favoritesCellTarget?.insetBy(dx: -2, dy: -7).contains(pointer) ?? false)
    favoritesArm.note(favoritesCellTarget, pointer: pointer, on: onFavoritesCell)
    let onFavorites = !keepingPickup && !onSticky && !onPageOffer && acceptsFavorite
      && ([favoritesTarget, favoritesWellTarget].contains { $0?.insetBy(dx: -4, dy: -7).contains(pointer) ?? false }
          || (onFavoritesCell && favoritesArm.armed))
    let inPillsWidth = (pillsRect.minX...pillsRect.maxX).contains(pointer.x)
    let pinCellHit = pinCellTarget?.insetBy(dx: -2, dy: -7)
    let inPinCell = !inDrawer && !onSticky && !onPageOffer && inPillsWidth && pinCellHit?.contains(pointer) == true
    // A first event from another pill can reach a new cell. A cell appearing within the pickup band still waits (2026-12-07).
    if inPinCell, let start = lifted.homeStart, pinCellHit?.contains(start) == false,
       abs(pointer.x - start.x) > Self.homeTravel { pinCellArm.arm() }
    pinCellArm.note(pinCellTarget, pointer: pointer, on: inPinCell, distance: DragController.pinRise, horizontalOnly: true)
    let mayPin = !keepingPickup && !inDrawer && !onPageOffer && pinnable && !onFavorites
    let onPinCell = mayPin && inPinCell && (lifted.favorite || pinCellArm.armed)
    let onRule = !inDrawer && !onSticky && !onPageOffer && pinnedRuleHit?.contains(pointer) == true
    let onArmedPin = pinPickup == nil && (onRule || pinTarget?.insetBy(dx: -4, dy: -7).contains(pointer) == true)
    let onPin = onSticky
      ? mayPin && onStickyPin && (lifted.favorite || stickyPinArm.armed)
      : mayPin && (onRule ? onArmedPin : onPinCell || onArmedPin)
    if onFavorites != overFavorites || onPin != overPin || onPinCell != overPinCell {
      withAppAnimation(.fastSnap) {
        overFavorites = onFavorites
        overPin = onPin
        overPinCell = onPinCell
      }
    }
#if DEW_E2E
    StripPillDragProbe.overFavorites = onFavorites
    StripPillDragProbe.overPin = onPin
#endif
    // The empty Side section's cell (where the pointer really is, a little above and below the strip too, never over the
    // drawer that may hang across its x): a page goes to Side by it (a folder stays in Main, as the column's area takes
    // no folder).
    let sideArea = StripSectionTarget.empty(.side)
    let onSide = !keepingPickup && !onSticky && !onPageOffer && inPillsWidth && !onRule
      && sideArea.accepts(session, in: workspace) && !onFavorites && !onPin && !inDrawer
      && (sideCellTarget?.insetBy(dx: -2, dy: -12).contains(pointer) ?? false)
    let sideWait = DragController.splitDropAreaDelay - age
    let onSideCell = onSide && sideWait <= 0
    if onSide, !onSideCell { retrack(after: sideWait) }
    if onSideCell != overSideCell { withAppAnimation(.fastSnap) { overSideCell = onSideCell } }
    // Main's cell, with nothing of Main's under the hairline: a page or a folder goes to Main by it, unpinned.
    let mainArea = StripSectionTarget.mainCell(for: session, showsCreate: !app.preferences.buttonLayout.hides(.newPageRow))
    let onMain = !onSticky && !onPageOffer && inPillsWidth && !onRule && mainArea?.accepts(session, in: workspace) == true
      && !onFavorites && !onPin && !onSide && !inDrawer
      && (mainCellTarget?.insetBy(dx: -2, dy: -12).contains(pointer) ?? false)
    mainArm.note(mainCellTarget, pointer: pointer, on: onMain)
    let onMainCell = !keepingPickup && onMain && mainArm.armed
    if onMainCell != overMainCell { withAppAnimation(.fastSnap) { overMainCell = onMainCell } }
#if DEW_E2E
    StripPillDragProbe.overMain = onMainCell
#endif
    if onPin { sectionTarget = .pin }
    if onSideCell { sectionTarget = sideArea }
    if onMainCell { sectionTarget = mainArea }
    if !keepingPickup, !inDrawer, !onSticky, !onPageOffer, !onFavorites, !onPin, !onSide, !onMain,
       !app.preferences.buttonLayout.hides(.newPageRow), mainCreateTarget?.contains(pointer) == true,
       StripSectionTarget.create(.main).accepts(session, in: workspace) { sectionTarget = .create(.main) }
    if let sectionTarget {
      sectionTarget.prepare(session, in: workspace)
      placement = nil
      scheduleHold(nil)
      return setTarget(nil, in: nil)
    }
    if onFavorites || onSide || (!keepingPickup && !inDrawer && !inStrip && !onPageOffer) {
      leftHome = true
      return clearPlacement(session)
    }
    if onStickyPin || onRule { return clearPlacement(session) }
    // A target is a gap number in one row: moving to the other row starts afresh, never reusing it there.
    let hitRow: RowKind = inDrawer ? .drawer : .strip
    let rowChanged = row != hitRow
    row = hitRow
    let strip = SidebarStripRow.strip(for: workspace, dragged: lifted.dragged, session: session)
    stripRow = strip
    drawerRow = open.map { SidebarStripRow.drawer(for: $0, dragged: lifted.dragged, session: session) }
    guard let current = inDrawer ? drawerRow : stripRow else { return clearPlacement(session) }
    if rowChanged {
      // The two surfaces use different gaps. A drawer slot cannot predict a landing alongside a pill (2026-12-06).
      if placement != nil { session.leaveTargets() } else { session.clearAttach() }
      placement = nil
      session.updateFolderExit(left: nil)
      if row == .drawer { leftHome = leftHome || lifted.from != .drawer }
    }
    if keepingPickup {
      if age < DragController.pickUpHold { retrack(after: DragController.pickUpHold - age) }
      let home = lifted.home ?? session.draggedPosition.flatMap { current.position(of: $0) }
      return projectHome(home, current: current, strip: strip, session: session, in: workspace,
                         drawer: inDrawer ? open : nil, library: app.library)
    }
    leftHome = true
    if onMain || inPinCell { return clearPlacement(session) }
    var hover = PageHover()
    let next = project(at: pointer, current: current, strip: strip, sameRow: !rowChanged,
                       stationaryRelease: stationaryRelease, hover: &hover,
                       session: session, in: workspace, app: app)
    guard next != nil || hover.offer != nil else { return clearPlacement(session, keepSpring: springFolder != nil) }
    placement = next
    let projectedRow = row == .drawer && session.leavesFolder ? RowKind.strip : row
    setTarget(next?.target, in: projectedRow == .strip ? strip : current, shownIn: projectedRow,
              divider: projectedRow == .drawer ? next?.divider : nil, afterDivider: next?.afterDivider == true, hover: hover)
  }

  private func clearPlacement(_ session: TabDragSession, keepSpring: Bool = false) {
    placement = nil
    session.leaveTargets()
    _ = session.updateFolderExit(left: nil)
    if !keepSpring { scheduleHold(nil) }
    setTarget(nil, in: nil)
  }

  private func projectHome(_ home: Int?, current: SidebarStripRow, strip: SidebarStripRow, session: TabDragSession,
                           in workspace: Workspace, drawer: SidebarStripItem?, library: BrowserLibrary) {
    placement = nil
    let page = !session.movesGroup && !session.leavesPair && lifted?.sideHalf == false ? session.draggingTab : nil
    // Keep the pickup's neighbor live, with the pages frozen at lift (2026-12-07).
    if let page, page.workspace === workspace, !session.leavesFolder { StripListCarry.rehome(session, page: page) }
    if row == .drawer, let frame = lifted?.homeFrame, !workspace.isAgents, !session.movesGroup {
      let folder = session.draggingTab.flatMap(FolderLayout.folder(of:))
      let localX = pointer.x - (drawerViewport?.minX ?? frame.minX)
      let left = DragController.pastFolderIndent(localX, inFolder: folder != nil, own: true, session)
      // (Across its line past the folder's indent, as the column's own row: `StripDrawer.ownInset`, 2026-12-07.)
      let fraction = drawerFraction(in: frame, inset: StripDrawer.ownInset(inFolder: folder != nil)), open = drawer?.id
      let wasOutside = session.leavesFolder
      session.updateHorizontal(fractionX: fraction, openFolderID: open)
      session.updateFolderExit(left: left)
      if session.leavesFolder {
        placement = strip.projectSession(session, in: workspace, library: library)
        return setTarget(placement?.target, in: strip, shownIn: .strip)
      }
      if wasOutside, let page, page.workspace === workspace {
        StripListCarry.rehome(session, page: page)
        session.updateHorizontal(fractionX: fraction, openFolderID: open)
      }
      if session.draggedIsSubTab != nil, session.draggedIsSubTab != session.draggingTab?.isSubTab {
        placement = current.projectSession(session, in: workspace, library: library, fallback: home)
      }
    }
    if placement == nil {
      // A valid ordinary pickup slot still gathers selected roots and reopens a family (2026-12-07).
      if let page, page.workspace === workspace, let slot = session.draggedPosition {
        placement = current.projectPickup(of: .page(page), slot: slot, in: workspace, drawer: drawer)
      }
      if placement == nil, let home, current.gaps.indices.contains(home) {
        var fallback = StripPlacement(target: .gap(home), returnsHome: true)
        fallback.divider = lifted?.homeDivider?.id
        fallback.afterDivider = lifted?.homeDivider?.after == true
        placement = fallback
      }
    }
    setTarget(placement?.target, in: current, divider: placement?.divider, afterDivider: placement?.afterDivider == true)
  }

  private func project(at rawPoint: CGPoint, current: SidebarStripRow, strip: SidebarStripRow, sameRow: Bool,
                       stationaryRelease: Bool, hover: inout PageHover,
                       session: TabDragSession, in workspace: Workspace, app: AppState) -> StripPlacement? {
    guard let lifted else { return nil }
    let drawer = row == .drawer
    let visibleDrawer = drawer ? drawerViewport : nil
    let activeOffer = drawer ? nil : pageOffer(at: rawPoint)
    // Measure the full row at the visible point so a scroll overhang cannot reach a hidden half (2026-12-07).
    var point = rawPoint
    if let viewport = visibleDrawer {
      guard let y = SidebarStripRow.visibleDropCoordinate(in: viewport.minY...viewport.maxY, at: rawPoint.y,
                                                          canScrollBefore: drawerScrollEdges.before,
                                                          canScrollAfter: drawerScrollEdges.after) else { return nil }
      point.y = y
    } else if !drawer, activeOffer == nil {
      let viewport = pillsRect.minX...pillsRect.maxX
      guard let x = SidebarStripRow.visibleDropCoordinate(in: viewport, at: rawPoint.x,
                                                          canScrollBefore: stripScrollEdges.before,
                                                          canScrollAfter: stripScrollEdges.after) else { return nil }
      point.x = x
    }
    let openFolderID = drawer ? app.sidebar.stripDropDown : nil
    let frames = drawer ? drawerFrames : stripFrames
    let slot = drawer ? drawerSlot : stripSlot
    let keepsDrawerDepth = drawer && sameRow && stationaryRelease
    let distance = Double(drawer ? point.y : point.x)
    let activePill = activeOffer.flatMap { offer in current.entries.first { $0.id == offer.pageID } }
    let leavingOffer = pageDropOffer != nil && activeOffer == nil
    let onSideLabel = !drawer && activeOffer == nil && sideLabel?.contains(point) == true
    let onMainLabel = !drawer && activeOffer == nil && mainLabel?.contains(point) == true
    let showsCreate = !app.preferences.buttonLayout.hides(.newPageRow)
    session.keptEmpty = nil
    let actions = app.actions

    func isExposed(_ frame: CGRect) -> Bool { visibleDrawer?.intersects(frame) != false }
    func hits(_ frame: CGRect?) -> Bool { frame.map { isExposed($0) && $0.contains(point) } == true }

    func resolved(fallback: Int? = nil) -> StripPlacement? {
      let visible = session.leavesFolder ? strip : current
      return visible.projectSession(session, in: workspace, library: actions.library, fallback: fallback)
    }

    func fractionAcross(in frame: CGRect, at gap: Int, inset: CGFloat = 0) -> Double? {
      guard drawer else { return nil }
      // Opening a drawer gap can move its strip anchor. Keep the chosen depth if mouse-up still hits that gap (2026-12-07).
      if keepsDrawerDepth, placement?.target == .gap(gap), let position = session.draggedPosition,
         position == current.gaps[gap].slot { return 0.5 }
      return drawerFraction(in: frame, inset: inset)
    }

    if !drawer, activeOffer == nil, let header = stuckSectionLabel, header.contains(point) {
      session.clearAttach()
      scheduleHold(nil)
      let ranges = frames.filter { !$0.value.isEmpty }.mapValues { $0.minX...$0.maxX }
      guard let gap = current.firstExposedGap(after: header.maxX, frames: ranges) else { return nil }
      return current.projectHeaderGap(gap, session: session, in: workspace, library: actions.library,
                                      openFolderID: app.sidebar.stripDropDown)
    }
    if onMainLabel || onSideLabel {
      session.clearAttach()
      scheduleHold(nil)
      let section: TabListSection = onMainLabel ? .main : .side
      if onSideLabel, !current.hasSideEntries {
        return current.projectEmptySideLabel(session: session, in: workspace, library: actions.library,
                                             showsCreate: showsCreate, openFolderID: app.sidebar.stripDropDown)
      }
      if PinnedSection.isEnabled, showsCreate {
        let destination = StripSectionTarget.create(section)
        guard destination.accepts(session, in: workspace) else { return nil }
        destination.prepare(session, in: workspace)
        let fallback = onSideLabel ? current.sideLabelGap : current.firstMainGap
        let visibleGap = session.draggedPosition.flatMap { position in
          current.entry(beside: position).map { position.above ? $0.gapBefore : $0.gapAfter }
        }
        let gap = visibleGap ?? session.draggedPosition.flatMap { current.position(of: $0, fallback: fallback) } ?? fallback
        if let index = gap {
          return StripPlacement(target: .gap(index), section: destination)
        }
      } else if let gap = current.sectionHeaderGap(section) {
        return current.projectHeaderGap(gap, session: session, in: workspace, library: actions.library,
                                        openFolderID: app.sidebar.stripDropDown)
      }
      return nil
    }
    let rehitStripSlot = !drawer && (pageHold != nil || leavingOffer || placement == nil)
    if sameRow, let slot, activeOffer == nil, !holdReady || rehitStripSlot, placement != nil || rehitStripSlot,
       hits(slot) || (!drawer && stripLeadingPinGap(under: point, slot: slot)) {
      session.clearAttach()
      scheduleHold(nil)
      if rehitStripSlot {
        // Re-hit the slot's visible boundary. The pill's positional fallback may have changed while it stayed put.
        return slotGap(in: current).flatMap { current.projectGap($0, session: session, in: workspace, library: actions.library) }
      }
      guard let placement else { return nil }
      if drawer, placement.section == nil, placement.folder == nil, !placement.returnsHome, !workspace.isAgents,
         let position = session.draggedPosition {
        let folder = FolderLayout.folder(of: position.tab)
        let left = DragController.pastFolderIndent(point.x - (drawerViewport?.minX ?? slot.minX),
                                                   inFolder: folder != nil, own: true, session)
        let fraction = keepsDrawerDepth ? 0.5 : drawerFraction(in: slot, inset: StripDrawer.ownInset(inFolder: folder != nil))
        let depthChanged = session.updateHorizontal(fractionX: fraction, openFolderID: openFolderID)
        session.updateFolderExit(left: left)
        if session.leavesFolder { return resolved() }
        if depthChanged, let gap = placement.depthGap {
          return current.projectGap(gap, session: session, in: workspace, library: actions.library,
                                    fractionAcross: fraction)
        }
      }
      return placement
    }

    if drawer, hits(drawerDropArea), let gap = current.emptyFolderDropGap {
      scheduleHold(nil)
      session.clearAttach()
      return current.projectGap(gap, session: session, in: workspace, library: actions.library)
    }

    if drawer, let group = current.dividerHeadings.first(where: { $0.value.contains { hits(drawerHeaderFrames[$0.id]) } }),
       let header = group.value.first(where: { hits(drawerHeaderFrames[$0.id]) }),
       let frame = drawerHeaderFrames[header.id], !workspace.isAgents {
      session.clearAttach()
      scheduleHold(nil)
      let left = DragController.pastFolderIndent(point.x - frame.minX, inFolder: true, own: false, session)
      let fraction = Double((point.y - frame.minY) / max(1, frame.height))
      if left != true || !session.keepsOutside(of: header.folder) {
        session.updateOverDivider(header, fractionY: fraction, openFolderID: openFolderID)
        session.draggedIsSubTab = false
      }
      session.updateFolderExit(left: left)
      let fallback = current.entries.indices.contains(group.key) ? current.entries[group.key].gapBefore : current.gaps.indices.last
      guard var next = resolved(fallback: fallback) else { return nil }
      if session.movesGroup, fraction >= 0.5, !session.leavesFolder {
        return current.afterDivider(header, fallback: next)
      }
      if fraction < 0.5 || header.isCollapsed || FolderLayout.pages(under: header).isEmpty {
        next.divider = header.id
        next.afterDivider = fraction >= 0.5
      }
      return next
    }

    if let entry = activePill ?? current.entries.first(where: { hits(frames[$0.id]) }),
       let frame = frames[entry.id], !frame.isEmpty {
      let fraction = drawer ? Double((point.y - frame.minY) / frame.height) : Double((point.x - frame.minX) / frame.width)
      let gap = fraction < 0.5 ? entry.gapBefore : entry.gapAfter
      if case .item(.folder(let folder, _)) = entry.kind {
        let middle = TabDragSession.isRowMiddle(fraction)
        let canNavigate = !workspace.isAgents || (!session.roots.isEmpty && session.roots.allSatisfy { FolderLayout.folder(of: $0) === folder })
        scheduleHold(middle && !isEdgeScrolling && canNavigate ? folder.id : nil)
        guard !workspace.isAgents else { return nil }
        if !(session.folderTarget === folder && middle) {
          _ = session.placeWhileHolding(folder) {
            session.updateOverFolderRow(folder, fractionY: fraction, isOpen: app.sidebar.stripDropDown == folder.id)
          }
          session.draggedIsSubTab = false
        }
        if !isEdgeScrolling {
          let held = session.updateFolderHold(over: folder, fractionY: fraction, y: distance)
          if held.holding, !held.attaching { retrack(after: held.waitLeft) }
        } else {
          session.clearAttach()
        }
        if session.draggedPosition?.membership?.folderID == folder.id {
          return StripPlacement(target: .folder(folder))
        }
        return resolved(fallback: gap)
      }
      if !drawer, StripListCarry.carries(self), !workspace.isAgents, !isEdgeScrolling,
         case .item(let item) = entry.kind, item.hasDropDown, TabDragSession.isRowMiddle(fraction) {
        scheduleHold(item.id)
      } else {
        scheduleHold(nil)
      }
      if let tab = entry.pages.first {
        let folder = FolderLayout.folder(of: tab)
        let inFolder = drawer && folder != nil
        let localX = point.x - (drawerViewport?.minX ?? frame.minX)
        let left = drawer ? DragController.pastFolderIndent(localX, inFolder: inFolder, own: false, session) : nil
        session.inFolderIndent = left == true
        if !drawer {
          session.clearAttach()
          // A held point anywhere on the pill can open the chooser (2026-12-07).
          let onPill = frame.contains(rawPoint) && (pillsRect.minX..<pillsRect.maxX).contains(rawPoint.x)
          if !isEdgeScrolling, !lifted.favorite, activeOffer != nil || onPill {
            let choices = SidebarStripRow.pageDropChoices(over: tab, session: session, actions: actions)
            if var offer = activeOffer, offer.choices == choices {
              offer.select(at: rawPoint)
              hover.offer = offer
              if let choice = offer.selected { return StripPlacement(target: choice.target(on: tab)) }
              // On the pill itself a release uses its ordinary before or after boundary.
              guard onPill else { return nil }
            } else if onPill, !choices.isEmpty {
              let wait = pageHoldWait(on: tab, at: point, hover: &hover)
              if wait > 0 {
#if DEW_E2E
                StripPillDragProbe.waitingOnPage = true
#endif
                retrack(after: wait)
                // As in the column, an unsettled middle pass keeps the existing positional gap (2026-12-08).
                if !leavingOffer, TabDragSession.isRowMiddle(fraction), session.draggedPosition != nil,
                   let previous = resolved(fallback: gap) { return previous }
              } else if let space, let content = space.window?.contentView,
                        let offer = StripPageDropOffer(pageID: tab.id, choices: choices, anchor: frame, viewport: pillsRect,
                                                      strip: stripRect, window: space.convert(content.bounds, from: content),
                                                      atBottom: atBottom, sticky: stuckSectionLabel, pointer: point) {
                hover.offer = offer
              }
            } else if activeOffer != nil {
              return nil
            }
          }
        } else if !isEdgeScrolling, !workspace.isAgents, !lifted.favorite {
          let held = session.updateAttach(over: tab, fractionY: fraction, y: distance) { _, target in
            target.workspace === workspace && FolderLayout.isMain(target) && target.parent == nil
              && actions.canGroup(session.roots + [target])
          }
          if held.holding, !held.attaching {
#if DEW_E2E
            StripPillDragProbe.waitingOnPage = true
#endif
            retrack(after: held.waitLeft)
          }
          if held.holding, held.attaching || session.draggedPosition != nil { return resolved(fallback: gap) }
        } else {
          session.clearAttach()
        }
        if !workspace.isAgents {
          if left == true, session.keepsOutside(of: folder) { return resolved() }
          if session.leavesFolder, left == false {
            session.updateFolderExit(left: false)
            if let restored = resolved(fallback: gap) { return restored }
          }
          if drawer, let divider = FolderLayout.divider(of: tab), divider.isCollapsed || session.movesGroup {
            session.updateVertical(over: tab, fractionY: fraction, openFolderID: openFolderID)
            session.draggedIsSubTab = false
            session.updateFolderExit(left: left)
            let projected = resolved(fallback: divider.isCollapsed ? entry.gapAfter : gap)
            if session.movesGroup, !session.leavesFolder, let projected {
              return current.afterDivider(divider, fallback: projected)
            }
            return projected
          }
        }
        // A drawer row is its whole line: a subpage's label starts past its own indent too (2026-12-07).
        let inset = drawer ? StripDrawer.labelInset(of: entry, inFolder: inFolder) : 0
        let result = current.projectGap(gap, session: session, in: workspace, library: actions.library,
                                        fractionAcross: fractionAcross(in: frame, at: gap, inset: inset))
        if result != nil, !workspace.isAgents, session.updateFolderExit(left: left) { return resolved(fallback: gap) }
        return result
      }
    }

    scheduleHold(nil)
    session.clearAttach()
    let along = frames.filter { !$0.value.isEmpty && isExposed($0.value) }.mapValues { drawer ? $0.minY...$0.maxY : $0.minX...$0.maxX }
    let viewport: ClosedRange<CGFloat>? = drawer ? drawerViewport.map { $0.minY...$0.maxY } : (pillsRect.minX...pillsRect.maxX)
    let edges = drawer ? drawerScrollEdges : stripScrollEdges
    let hit = current.target(x: CGFloat(distance), frames: along, slot: nil, current: nil,
                             dragged: lifted.dragged, ruleX: drawer ? nil : pinnedRuleX,
                             sideLabelX: drawer ? nil : (sideBoundaryX ?? sideLabel?.minX), viewport: viewport,
                             canScrollBefore: edges.before, canScrollAfter: edges.after)
    if case .gap(let gap) = hit {
      // Between a folder's rows its left gutter takes the page out of the folder, as on them (2026-12-07).
      let gutter = drawer && !workspace.isAgents && !session.movesGroup
        ? StripDrawer.folderGutter(at: point, viewport: drawerViewport, item: app.stripDrawerItem, session) : nil
      // (And the depth is measured across a row's line there too, past the folder's indent: `StripDrawer.ownInset`.)
      let fraction = (frames.values.first ?? drawerViewport).flatMap {
        fractionAcross(in: $0, at: gap, inset: StripDrawer.ownInset(inFolder: gutter != nil))
      }
      if let gutter, gutter.out == true, session.keepsOutside(of: gutter.folder) { return resolved() }
      let result = current.projectGap(gap, session: session, in: workspace, library: actions.library, fractionAcross: fraction)
      if let gutter, result != nil, session.updateFolderExit(left: gutter.out) { return resolved(fallback: gap) }
      return result
    }
    if lifted.favorite, !drawer, current.entries.isEmpty, let index = current.firstMainGap {
      return current.projectGap(index, session: session, in: workspace, library: actions.library)
    }
    return nil
  }

  /// The gap at a scroll origin still leads into the slot after the first pin shifts aside (2026-12-06).
  private func stripLeadingPinGap(under point: CGPoint, slot: CGRect) -> Bool {
    guard slotInPinned, !stripScrollEdges.before, pillsRect.contains(point),
          (0...RowSize.gap).contains(slot.minX - pillsRect.minX) else { return false }
    return point.x < slot.minX && (slot.minY...slot.maxY).contains(point.y)
  }

  private func drawerFraction(in frame: CGRect, inset: CGFloat = 0) -> Double {
    Double((pointer.x - frame.minX - inset) / max(1, frame.width - inset))
  }

  /// Only time spent over the same pill counts. Once shown, the pointer can move between its two destinations.
  private func pageHoldWait(on page: BrowserTab, at point: CGPoint, hover: inout PageHover) -> TimeInterval {
    let now = clock()
    var hold = PageHold(id: page.id, point: point, since: now)
    if let previous = pageHold, previous.id == page.id,
       hypot(point.x - previous.point.x, point.y - previous.point.y) <= TabDragSession.holdSettle {
      hold = previous
    }
    let wait = TabDragSession.attachDwell - (now - hold.since)
    if wait > 0 { hover.pending = hold }
    return wait
  }

  private func setTarget(_ next: StripTarget?, in row: SidebarStripRow?, shownIn: RowKind? = nil,
                         divider: UUID? = nil, afterDivider: Bool = false, hover: PageHover = PageHover()) {
    pageHold = hover.pending
#if DEW_E2E
    StripPillDragProbe.target = next.map { "\($0)" } ?? ""
    let near = stripFrames.values.filter { abs($0.midX - pointer.x) < 90 }.sorted { $0.minX < $1.minX }
      .map { "\(Int($0.minX))-\(Int($0.maxX))" }.joined(separator: ",")
    StripPillDragProbe.trace.append("x=\(Int(pointer.x)) next=\(next.map { "\($0)" } ?? "nil") home=\(!leftHome) pinCell=\(pinCellTarget.map { "\(Int($0.minX))-\(Int($0.maxX))" } ?? "-") mainCell=\(mainCellTarget.map { "\(Int($0.minX))-\(Int($0.maxX)),\(Int($0.minY))-\(Int($0.maxY))" } ?? "-") y=\(Int(pointer.y)) mainArmed=\(mainArm.armed) slot=\(stripSlot.map { "\(Int($0.minX))-\(Int($0.maxX))" } ?? "-") near=[\(near)]")
    if StripPillDragProbe.trace.count > 60 { StripPillDragProbe.trace.removeFirst() }
#endif
    // The slot's place in the row the pills are drawn from (with the dragged one). Over a pill's middle (a folder, a
    // pair) it stays where it was: the row doesn't close up and slide that pill from under the pointer.
    let destinationRow = shownIn ?? self.row
    let rowChanged = slotRow != destinationRow
    var before = rowChanged ? nil : slotBefore, after = rowChanged ? nil : slotAfter
    var shown = rowChanged ? nil : slotRow
    let offer = hover.offer
    // Keep the row's geometry during the dwell and crossing. A live gap can move the pills once the hold ends (2026-12-08).
    if !hover.freezesSlot, case .gap(let gap) = next, let row, row.gaps.indices.contains(gap) {
      before = nil
      after = nil
      shown = destinationRow
      if let e = row.entries.first(where: { $0.gapBefore == gap }) {
        before = e.id
      } else if let e = row.entries.last(where: { $0.gapAfter == gap }) {
        after = e.id
      } else if gap == row.pinnedGaps.upperBound, let e = row.entries.last(where: { row.pinnedGaps.contains($0.gapAfter) }) {
        // Main's place with Main empty: right after the Pinned section.
        after = e.id
      } else if row.pinnedGaps.contains(gap), let e = row.entries.first(where: { !row.pinnedGaps.contains($0.gapBefore) }) {
        // The Pinned section's place with nothing of it left (its only pin lifted): before Main's first, on the line's left.
        before = e.id
      }
    }
    let holding = offer != nil || (next != nil && carriedSession?.holdsRow == true)
    if next == nil, !hover.freezesSlot { before = nil; after = nil; shown = nil }
    var inPinned = hover.freezesSlot && !rowChanged && slotInPinned
    if !hover.freezesSlot, case .gap(let gap) = next, destinationRow == .strip, let row { inPinned = row.pinnedGaps.contains(gap) }
    let indented = shown != nil && carriedSession?.landsAsSubTab == true
    let drawerDropAreaLit = shown == .drawer && placement?.folder != nil
    guard next != target || offer != pageDropOffer || before != slotBefore || after != slotAfter || shown != slotRow || inPinned != slotInPinned
          || holding != holdReady || indented != slotIndented || divider != slotDivider || afterDivider != slotAfterDivider
          || drawerDropAreaLit != overDrawerDropArea || hover.freezesSlot != freezesPillSlot
    else { return }
#if DEW_E2E
    StripPillDragProbe.holdReady = holding
    StripPillDragProbe.slotInPinned = inPinned
#endif
    // The pills part for the slot on the app's curve.
    withAppAnimation(.fastSnap) {
      target = next
      pageDropOffer = offer
      freezesPillSlot = hover.freezesSlot
      holdReady = holding
      slotIndented = indented
      slotDivider = divider
      slotAfterDivider = afterDivider
      overDrawerDropArea = drawerDropAreaLit
      slotBefore = before
      slotAfter = after
      slotRow = shown
      slotInPinned = inPinned
    }
  }

  private func slotGap(in row: SidebarStripRow) -> Int? {
    let gap = row.entries.first { $0.id == slotBefore }?.gapBefore ?? row.entries.first { $0.id == slotAfter }?.gapAfter
    guard let gap, row.gaps.indices.contains(gap) else { return nil }
    guard row.pinnedGaps.contains(gap) != slotInPinned else { return gap }
    let boundary = row.pinnedGaps.upperBound
    return slotInPinned ? boundary - 1 : boundary
  }

  /// Spring navigation runs separately from the drop hold (2026-12-06).
  private func scheduleHold(_ folder: UUID?) {
    guard folder != springFolder else { return }
    springTimer?.cancel()
    springTimer = nil
    springFolder = folder
    guard let folder, let app, springsDrawer(folder, app: app) else { return }
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated { self?.held(folder) }
    }
    springTimer = work
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.springDelay, execute: work)
  }

  @ObservationIgnored weak var app: AppState?

  private func held(_ folder: UUID) {
    guard springFolder == folder, isDragging, row == .strip, !isEdgeScrolling,
          let frame = stripFrames[folder], !frame.isEmpty, frame.contains(pointer),
          TabDragSession.isRowMiddle(Double((pointer.x - frame.minX) / frame.width)),
          holdReady || stripSlot?.contains(pointer) != true,
          let app, springsDrawer(folder, app: app) else { return }
    app.sidebar.stripDropDown = folder
  }

  /// Whether a hold opens `id`'s drawer: a top-level item of the strip with a drawer, the drag not from a drawer row
  /// (a row out of ☰'s list springs it too: `StripListCarry`).
  private func springsDrawer(_ id: UUID, app: AppState) -> Bool {
    guard lifted?.from == .strip || StripListCarry.carries(self), let workspace = app.currentWorkspace else { return false }
    return SidebarStripItems.items(for: workspace).contains { $0.id == id && $0.hasDropDown }
  }

  /// The rows moved under a still pointer (a scroll, the row scrolling itself at its end): where the pointer is now, from
  /// the frames as they now are, so the slot and a release follow the row (it held the place from before the scroll).
  func retrack(scrolled: Bool = true) {
    // (A row still at its own place in ☰'s list is aimed at nothing: the strip scrolling under it changes nothing.)
    guard isDragging, let app, !heldInList else { return }
    if scrolled {
      leftHome = true
      pinPickup = nil
    }
    track(app)
  }

  /// A row rebuilt during the pickup hold moves its reservation before another pointer event (2026-12-07).
  func pickupRowsChanged(in source: RowKind) {
    guard !leftHome, lifted?.from == source else { return }
    retrack(scrolled: false)
  }

  /// Edge scrolling suspends row holds until the geometry under the pointer is stable.
  func noteEdgeScroll(_ scrolling: Bool, in source: RowKind) {
    let wasScrolling = isEdgeScrolling
    if scrolling { edgeScrollingRow = source }
    if !scrolling, edgeScrollingRow == source { edgeScrollingRow = nil }
    isEdgeScrolling = edgeScrollingRow != nil
    if wasScrolling, !isEdgeScrolling, isDragging, let app { track(app) }
  }

  private func retrack(after delay: TimeInterval) {
    timingRetrack?.cancel()
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.isDragging, let app = self.app else { return }
        self.track(app)
      }
    }
    timingRetrack = work
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
  }

  /// Lifted out of ☰'s list and still at its own place there: the list shows it, the strip's row doesn't.
  private(set) var heldInList = false

  /// The pages and the pickup clock are the gesture's from its lift, for whoever has it after the list.
  private func holdAtListPlace() {
    // The pointer is on the list, off every drop cell of the strip: they take the page the moment it comes onto them,
    // as for a drag that starts outside the strip (let go on Main's cell straight from the list, with no
    // move seen outside it, a pinned page stayed pinned).
    armDropCells()
    guard carriedSession == nil else { return }
    carriedSession = lifted?.dragged.session()
    pickedUpAt = CACurrentMediaTime()
  }

  /// Let go (at `point`, the release's own place, strip space): dropped where it showed, through the list's resolver (one
  /// Undo). Returns whether it was a drag (not a click).
  @discardableResult
  func ended(app: AppState, at point: CGPoint? = nil) -> Bool {
    defer { reset() }
    guard let lifted else { return false }
    let mainRootsBefore: Set<UUID> = carriedSession.map { Set($0.roots.filter { !$0.displayInSideView }.map(\.id)) } ?? []
    let wasPairedSide = liftedPage.map { $0.displayInSideView && $0.attachedToID != nil } == true
    defer {
      // A committed move into Side (any Main root moved to Side, or a paired Side page detached onto Side) keeps the
      // drag-opened split screen open showing the moved page instead of closing it in `reset` (2026-12-07).
      if !handedOff, let session = carriedSession, let workspace = app.currentWorkspace {
        let movedMainToSide = session.roots.contains {
          $0.workspace === workspace && $0.displayInSideView && mainRootsBefore.contains($0.id)
        }
        let detachedToSide = wasPairedSide
          && liftedPage.map { $0.workspace === workspace && $0.displayInSideView && $0.attachedToID == nil } == true
        if movedMainToSide || detachedToSide {
          openedHover = false
        }
      }
    }
    // The closed folder or divider this release puts the carried pages in, read round the commit itself: its landing.
    let beforeDrop = StripLandingSnapshot(carrying: carriedPages, in: app.currentWorkspace,
                                          plays: !handedOff && FolderDropIn.plays(app))
    defer { StripCommittedLanding.note(beforeDrop.landing(openDrawer: app.sidebar.stripDropDown), for: self) }
    if handedOff { return true }
    let stationaryRelease = point == nil || point == pointer
    if let point { pointer = point }
    // Let go at its own place in ☰'s list: the list commits what its place showed, once (elsewhere, on as any release).
    if heldInList {
      if StripListCarry.releasesAtPlace(self, app: app) { return true }
      heldInList = false
    }
    if !lifted.external, !lifted.favorite, commitExternalHandoffOnRelease(app: app) {
      return true
    }
    // Always re-hit at the actual release location so layout motion under a stationary pointer is honored (2026-12-06).
    if isDragging { track(app, stationaryRelease: stationaryRelease) }
#if DEW_E2E
    StripPillDragProbe.ends.append("end \(lifted.entry.id.uuidString.prefix(4)) at \(pointer.x), target \(target.map { "\($0)" } ?? "none"), side cell \(overSideCell) \(sideCellTarget.map { NSStringFromRect($0) } ?? "none"), handed off \(handedOff)")
#endif
    if lifted.favorite, case .page(let tab) = lifted.dragged {
      endFavorite(tab, app: app)
      return true
    }
    if overFavorites, case .page(let page) = lifted.dragged, let workspace = app.currentWorkspace,
       let session = carriedSession ?? lifted.dragged.session(),
       Self.canDropFavorite(page, in: workspace, emptySet: app.library.favorites(for: workspace).isEmpty, app: app,
                            rootsCount: session.roots.count) {
      withAppAnimation(.fastSnap) { _ = TabDropResolver.dropOnFavorites(session: session, actions: app.actions) }
      return true
    }
    if let sectionTarget, let session = carriedSession, let workspace = app.currentWorkspace {
      withAppAnimation(.fastSnap) { _ = sectionTarget.drop(session, in: workspace, actions: app.actions) }
      return true
    }
    guard let placement, let session = carriedSession, let workspace = app.currentWorkspace else { return true }
    var outcome = TabDropResolver.Outcome.cancelled
    withAppAnimation(.fastSnap) { outcome = placement.drop(session, in: workspace, actions: app.actions) }
    if case .madeFolder(let id) = outcome {
      app.sidebar.renamingFolderItemID = id
      app.actions.hints.signal(.folderMade)
    }
    return true
  }

  /// A favorite let go: over the well, the favorites take the shown order; on a place among the pages (a gap, a folder,
  /// the empty Side section's cell, Pin), it leaves the favorites for it, as over the column's list; anywhere else it
  /// stays where it was.
  private func endFavorite(_ tab: BrowserTab, app: AppState) {
    if overFavoriteWell {
      withAppAnimation(.fastSnap) { favoriteSession?.drop(in: app.library) }
      return
    }
    guard let workspace = app.currentWorkspace else { return }
    let actions = app.actions
    if let sectionTarget, let session = carriedSession {
      withAppAnimation(.fastSnap) { _ = sectionTarget.drop(session, in: workspace, actions: actions) }
      return
    }
    guard let placement, let session = carriedSession else { return }
    withAppAnimation(.fastSnap) { _ = placement.drop(session, in: workspace, actions: actions) }
  }

  func cancel(preservingHoverSplit: Bool = false, closingHoverOnly: Bool = false) {
    if lifted != nil { cancels += 1 }
    reset(preservingHoverSplit: preservingHoverSplit, closingHoverOnly: closingHoverOnly)
  }

  private static func pinnable(_ dragged: StripDragged, app: AppState) -> Bool {
    guard pinsInPlace(app), let session = dragged.session() else { return false }
    return !SidebarRowsBuilder.startsAboveHairline(session)
  }

  /// The workspace has a Pinned section a drop can go to: not Quick (nothing is pinned there), not Agents (a thread's
  /// pages are its folder's), and not with Classic sidebar (no section).
  private static func pinsInPlace(_ app: AppState) -> Bool {
    guard let workspace = app.currentWorkspace else { return false }
    return PinnedSection.isEnabled && !workspace.isQuick && !workspace.isAgents
      && (!workspace.tabs.isEmpty || !workspace.folders.isEmpty)
  }

  // MARK: Esc closes the drawer

  @ObservationIgnored private var escape: Any?

  /// Esc closes the open drawer (as its pill does; the drawer has no ✕ since 2026-12-07), in this window, while no
  /// field is taking the keys and its pill is in view. With the page taking the keys, the page gets Esc too (stop
  /// loading, leave its full screen, its dialogs): the drawer never takes it from the page.
  func watchEscape(app: AppState) {
    guard escape == nil else { return }
    escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak app, weak self] event in
      guard event.keyCode == 53 else { return event }
      let number = event.windowNumber
      let taken = MainActor.assumeIsolated { () -> Bool in
        guard let app, let self, app.stripDrawerItem != nil, self.drawerAnchor != nil, let window = app.window,
              window.windowNumber == number, !(window.firstResponder is NSText) else { return false }
        app.sidebar.stripDropDown = nil
        return !Self.pageHasKeys(app, window: window)
      }
      return taken ? nil : event
    }
  }

  /// A shown page's view (or one in it) has the keyboard.
  private static func pageHasKeys(_ app: AppState, window: NSWindow) -> Bool {
    guard let responder = window.firstResponder as? NSView else { return false }
    return [app.displayedPrimaryTab, app.displayedSecondaryTab].compactMap { $0 }.contains { tab in
      guard let view = app.runtime.browser(for: tab)?.view else { return false }
      return responder === view || responder.isDescendant(of: view)
    }
  }

  func stopWatchingEscape() {
    if let escape { NSEvent.removeMonitor(escape) }
    escape = nil
  }

  /// The pointer is on the strip, drawer, or live All Pages source row again (never while outside the window, over
  /// the workspace drop, or over the rail).
  func backOnStrip(_ point: CGPoint, outsideWindow: Bool, overWorkspaceDrop: Bool, overRail: Bool,
                   overExternalPage: Bool = false, overAllPagesHome: Bool = false) -> Bool {
    guard !outsideWindow, !overWorkspaceDrop, !overRail else { return false }
    if overAllPagesHome { return true }
    let slop: CGFloat = overExternalPage ? 0 : Self.backOnStripSlop
    if let drawer = drawerRect {
      let drawerArea = overExternalPage ? drawer : drawer.insetBy(dx: -slop, dy: -slop)
      if drawerArea.contains(point) { return true }
    }
    if atBottom {
      return point.y >= stripRect.minY - slop && point.y <= stripRect.maxY
        && point.x >= stripRect.minX && point.x <= stripRect.maxX
    }
    return point.y >= stripRect.minY && point.y <= stripRect.maxY + slop
      && point.x >= stripRect.minX && point.x <= stripRect.maxX
  }

  func leaveStripPickup() {
    leftHome = true
    pinPickup = nil
    armDropCells()
  }

  /// Hover mode's drop area over the page for a page lifted here (a main page, or a side page picked out of its pair), as
  /// the column's page drag opens it: the split screen's place shows where a drop opens it.
  func openHoverSplit(_ app: AppState) {
    guard !openedHover, let lifted, case .page(let page) = lifted.dragged, !app.rightPanel.showing,
          page.workspace === app.currentWorkspace, page.workspace?.isAgents != true,
          !page.displayInSideView || page.attachedToID != nil || lifted.sideHalf else { return }
    openedHover = true
    // Outside an animated transaction, as the page drag writes it (the root's width animation moves it).
    app.rightPanel.showHover = true
    app.rightPanel.showing = true
  }

  /// Applies the column's right-panel finish rule (`DragController.finish`) once on local completion: closes a
  /// drag-opened hover split, or selects `.sideWebView` when the finished page is in Side (2026-12-07).
  func finishRightPanel(_ app: AppState?, page: BrowserTab?, closingHoverOnly: Bool = false) {
    let hadHover = openedHover
    openedHover = false
    guard let app else { return }
    if hadHover, app.rightPanel.showHover {
      app.rightPanel.showHover = false
      app.rightPanel.showing = false
    } else if !closingHoverOnly, page?.displayInSideView == true {
      if app.rightPanel.sideViewType != .sideWebView { app.rightPanel.sideViewType = .sideWebView }
    }
  }

  func closeHoverSplit(_ app: AppState?) {
    guard openedHover else { return }
    openedHover = false
    guard let app, app.rightPanel.showHover else { return }
    app.rightPanel.showHover = false
    app.rightPanel.showing = false
  }

  private func watchRelease(_ app: AppState) {
    guard releaseMonitor == nil, let expectedLiftID = activeLiftID else { return }
    let window = app.window?.windowNumber
    // Pointer action: none — ends a strip drag whose mouse-up its pill missed (plumbing)
    releaseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .leftMouseDown]) { [weak self, weak app] event in
      // A release in another window, or a press (its release was lost: a hot corner, a system sheet): the drag ends with
      // no drop, as the page drag's does (`DragController.process`), never committed by a click somewhere else.
      let elsewhere = event.type == .leftMouseDown || event.windowNumber != window
      // Placed where the release is, not where the last move was.
      let location = event.locationInWindow
      // After the event's own handling (the pill's mouse-up ends the drag as usual): still lifted, it ends here.
      // Require the same per-lift identity so a queued callback from an earlier lost gesture never cancels or ends a
      // replacement lift (N10, 2026-12-07).
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, let app, self.lifted != nil, self.activeLiftID == expectedLiftID else { return }
          // Handed to the page drag, which dropped it: nothing of the strip's left.
          if self.handedOff { if !app.sidebar.isDragging { self.cancel() }; return }
          if elsewhere { return self.cancel() }
          _ = self.ended(app: app, at: self.space.map { $0.convert(location, from: nil) })
        }
      }
      return event
    }
    // Dew no longer the active app mid-drag: end both local and handed-off strip tracking cleanly (2026-12-06).
    resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                                            queue: .main) { [weak self, weak app] _ in
      MainActor.assumeIsolated {
        guard let self, self.lifted != nil, self.activeLiftID == expectedLiftID else { return }
        if self.handedOff, app?.sidebar.isDragging == true { app?.dragController.finish() }
        self.cancel()
      }
    }
  }

  private func reset(preservingHoverSplit: Bool = false, closingHoverOnly: Bool = false) {
    if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    resignObserver = nil
    if let releaseMonitor { NSEvent.removeMonitor(releaseMonitor) }
    releaseMonitor = nil
    springTimer?.cancel()
    springTimer = nil
    if !handedOff && !(lifted?.external ?? false) {
      if preservingHoverSplit {
        openedHover = false
      } else {
        finishRightPanel(app, page: liftedPage, closingHoverOnly: closingHoverOnly)
      }
      if lifted != nil, app?.layout.isDraggingSidebarItem == true { app?.layout.isDraggingSidebarItem = false }
    } else {
      openedHover = false
    }
    lifted = nil
    activeLiftID = nil
    allPagesHome = nil
    if heldInList { heldInList = false }
    externalSession = nil
    handedOff = false
    refusedHandOff = false
    pinnable = false
    favoritesArm = CellArm()
    mainArm = CellArm()
    pinCellArm = CellArm()
    stickyPinArm = CellArm()
    carriedSession = nil
    pickedUpAt = nil
    pinPickup = nil
    timingRetrack?.cancel()
    timingRetrack = nil
    leftHome = false
    springFolder = nil
    edgeScrollingRow = nil
    isEdgeScrolling = false
    favoriteFits = true
    clearTarget()
    stripRow = nil
    drawerRow = nil
    favoriteSession = nil
    if favoriteOrder != nil { favoriteOrder = nil }
    overFavoriteWell = false
  }

  func clearTarget() {
    sectionTarget = nil
    placement = nil
    // Off the rows (handed to the page drag over the page, or an incoming drag gone from the strip): the carried session
    // holds no place and no hold meanwhile, so time away never counts toward a hold when it's back (a brief
    // pass over a page's middle, a moment over the page, and a quick return made a folder of the two).
    carriedSession?.leaveTargets()
    scheduleHold(nil)
#if DEW_E2E
    StripPillDragProbe.overMain = false
    StripPillDragProbe.waitingOnPage = false
#endif
    target = nil
    pageDropOffer = nil
    pageHold = nil
    freezesPillSlot = false
    holdReady = false
    slotIndented = false
    slotDivider = nil
    slotAfterDivider = false
    overDrawerDropArea = false
    overSideCell = false
    overMainCell = false
    overFavorites = false
    overPin = false
    slotBefore = nil
    slotAfter = nil
    slotRow = nil
    slotInPinned = false
    overPinCell = false
  }

  /// Where a release places something in the strip's row: its pills' band, 8 pt above and below and 4 pt either side.
  static func placesIn(_ strip: CGRect, pills: CGRect) -> CGRect {
    guard pills.width > 0 else { return strip }
    return CGRect(x: pills.minX, y: strip.minY, width: pills.width, height: strip.height)
      .insetBy(dx: -DragEdgeScroll.bottomZoneOverhang, dy: -8)
  }
}

extension AppState {
  /// The item whose drawer is open under the strip (`SidebarUIState.stripDropDown`), if any.
  var stripDrawerItem: SidebarStripItem? {
    guard let id = sidebar.stripDropDown, id != SidebarUIState.stripAllPagesID,
          let workspace = currentWorkspace else { return nil }
    return SidebarStripItems.items(for: workspace).first { $0.id == id && $0.hasDropDown }
  }
}
