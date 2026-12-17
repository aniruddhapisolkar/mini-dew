import AppKit
import DewCore

/// A row of the strip's pills (`SidebarStripRow`): the strip's
/// own (with Side pages the "Main" flag first, then the pinned pages as icons, a rule, Main's pages and folders, the "Side"
/// flag and Side's pages,
/// as wide as the room lets them be, `SidebarStripItems.pillWidths`, scrolling sideways past that under a fade at the
/// trailing end), or a drawer's.
///
/// A pill dragged (`StripDrag`) has the others part for the sidebar's dashed slot where it lands;
/// the dragged one follows the pointer over the rows (`StripRow.liftedPill`). Over a folder's middle it goes in, held
/// there its drawer opens; held over a page's middle it pairs. Pulled down past the strip, it's the sidebar's
/// page drag from there (`DragController.beginTabDrag`): drag-to-split as from the list's rows.
@MainActor
final class StripPills: NSView {
  static let height: CGFloat = 34
  /// How far its pills reach from its start, as last laid out (its whole width once they fill it): + follows them
  /// (`StripRow`).
  private(set) var usedWidth: CGFloat = 0
  /// Told (on the next turn, outside layout) when `usedWidth` changes.
  var onUsedWidthChange: (() -> Void)?
  static let slotID = UUID(uuidString: "5107A4B0-0000-4000-8000-000000000001")!

  private let app: AppState
  let kind: StripDrag.RowKind
  /// The drawer's item (`kind == .drawer`).
  var drawerItem: SidebarStripItem? { didSet { if drawerItem != oldValue { refresh(motion: nil) } } }
  /// The strip's drag (the row's), and the view its coordinates are in.
  private let drag: StripDrag
  weak var space: NSView?
  private let scroll = RowScroll()
  private let content = Content()
  private let fade = CAGradientLayer()
  private var pillViews: [UUID: StripPill] = [:]
  private let pinnedRule = StripRule()
  /// The line after the pinned pages, between them and Main: it must read clearly (2026-12-07; as a hairline, 1 pt at
  /// primary 12 %, it read as faint on the bar's glass). 2 × 18 with round ends, primary at 26 %, in the middle of its
  /// 9 pt place; the accent while the stuck "Drop here to pin" is lit.
  // Design exception G7: a section's line on the bar's glass, wider and stronger than a hairline divider (decided 2026-12-07)
  static let lineSize = CGSize(width: 2, height: 18)
  static let lineOpacity: CGFloat = 0.26
  /// While a page is dragged, the Pinned section is a drop area (design rule G8: the accent's dashed outline round its pills), as
  /// the column's "Drop here to lock" is: let go there, the page is pinned in its place. Only while the drag's place is
  /// elsewhere (`Shown.pinnedOutline`): with the place in the section, the slot's own outline (or the pill held lit) is
  /// the one that says where the page goes, and a second dashed ring round it said nothing more (2026-12-07).
  private let pinnedOutline = DropOutline()
  /// While what's dragged from the strip can be pinned and nothing is pinned yet, the Pinned section's place shows "Drop
  /// here to pin", as the column's empty Pinned section does (`PinDropArea`): a dashed cell with the pin and those words
  /// before the section's line. With pins there's none: the section takes the page itself. Let go on it, it's pinned at the section's end (it takes a drop only
  /// once armed: `StripDrag.CellArm`). With the slot standing in the section, the cell is taken: its room is the slot's
  /// and what's left of the cell's, so nothing after it moves (the column's `pinDropArea(taken:)`).
  private let pinCell = StripDropTile(symbol: "dew.pin.fill", title: "Drop here to pin", identifier: "strip.pin.cell")
  private var laidPinCell: CGRect?
  /// With Side empty mid-drag (nothing in it but what's dragged), Side's drop area after its label at the row's end, as
  /// the column's empty Side section shows its label and "Drop a page here …" (`EmptyDropArea`, in Side's accent): let
  /// go on it, the page goes to Side.
  private let sideCell = StripDropTile(symbol: "rectangle.righthalf.inset.fill.arrow.right", title: "Drop here for a side page",
                                       identifier: "strip.side.cell")
  private var laidSideCell: CGRect?
  /// With nothing of Main's under the hairline mid-drag (every Main page pinned, or only what's dragged), Main's drop
  /// area right after the Pinned section's line, as the column's empty Main section shows "Drop a page here …"
  /// (`EmptyDropArea`): let go on it, the page goes to Main, unpinned.
  private let mainCell = StripDropTile(symbol: "rectangle.lefthalf.inset.fill.arrow.left", title: "Drop here for a main page",
                                       identifier: "strip.main.cell")
  private var laidMainCell: CGRect?
  /// The sections' flags (`SectionFlag`): "Main" at the row's start, "Side" before Side's pages.
  private let mainFlag = SectionFlag(section: .main)
  private let sideLabel = SectionFlag(section: .side)
  private let stuckMainFlag = SectionFlag(section: .main)
  private let stuckSideFlag = SectionFlag(section: .side)
  private let stuckPin = StripDropTile(symbol: "dew.pin.fill", title: "Pin", identifier: "strip.pin.stuck")
  private let slot = StripDropSlot()
  private var observation: StateObservation?
  private var layoutMotion: Animation?
  /// The cells' frames as laid out (in the content), and the label's while it shows.
  private var laid: [UUID: CGRect] = [:]
  /// The pills laid out as lifted or carried (nothing wide) the last time.
  private var laidGone = Set<UUID>()
  /// The slot's last place in the row was in the Pinned section (`readShown`).
  private var slotStoodInPinned = false
  private var scrolledFirst = false
  /// The label's frame as laid out (in the content), for a report after a scroll.
  private var laidLabel: CGRect?
  private var laidMainFlag: CGRect?
  private var lastScrollX: CGFloat = 0
  /// The Pinned section's line as laid out (its x in the row's content), while the row has a Pinned section.
  private var laidRuleX: CGFloat?
  /// As Chrome's and Safari's tabs: a pill closed with the pointer on the row leaves the others as wide as they were
  /// (`SidebarStripItems.pillWidths`' `cap`), so the next one's ✕ comes under the pointer; they take the room once it
  /// leaves the row. Nil: no hold.
  private var heldWidth: CGFloat?
  private var pointerInside = false
  private var hoverArea: NSTrackingArea?
  /// The pills (not pinned) and the others' width, as last laid out.
  private var laidPillCount = 0
  private var laidEven: CGFloat = 0
  /// The pill under the pointer, by entry, from one hit test for the row (`ScrollHover`, `.frontmost`): read again on
  /// each scroll, on a pill's enter or exit and as the pills glide to new widths.
  private lazy var hover: ScrollHover<UUID> = ScrollHover(scroll, pointer: .frontmost, scrolled: { [weak self] sync in
    guard let self else { return }
    self.reportFrames(self.laid, label: self.laidLabel)
    self.updateFade()
    // Scrolled (momentum too) under a still pointer: lit only the pill under it, and a drag aims where the pills now are.
    sync()
    let x = self.scroll.contentView.bounds.minX
    let moved = x != self.lastScrollX
    self.lastScrollX = x
    self.drag.retrack(scrolled: moved)
  }, row: { [weak self] sample in
    sample.row(in: self?.pillViews.values.map { $0 } ?? [])?.entry.id
  }, changed: { [weak self] old, new in
    if let old { self?.pillViews[old]?.setHover(false) }
    if let new { self?.pillViews[new]?.setHover(true) }
  })
  var shownOnScreen = false {
    didSet {
      guard shownOnScreen != oldValue else { return }
      for pill in pillViews.values { pill.shownOnScreen = shownOnScreen }
      // As the strip first shows, a page far along the row starts in view.
      if shownOnScreen { scrollToSelected(animated: false) }
    }
  }

  /// What the row lays out from, read in the observation (`layout()` reads only this).
  private struct Shown: Equatable {
    var entries: [StripRowEntry] = []
    var sideStart: Int?
    var shownPages: [ObjectIdentifier] = []
    // The drag, as this row draws it.
    var lifted: UUID?
    var liftedWidth: CGFloat = 0
    var slotBefore: UUID?
    var slotAfter: UUID?
    var slotShown = false
    var dragging = false
    /// Lifted here, on the strip or carried over the page by the page drag (`StripDrag.showsDropAreas`): the drop areas
    /// and the flags stay.
    var dropAreas = false
    /// What's dragged can go in the Pinned section (a page, a folder or a divider, where the workspace has one): the
    /// section shows as a drop area, lit with the slot in it.
    var draggingPage = false
    /// The other pills the drag carries (`StripDrag.carriedPages`): out of the row while they're carried, one slot
    /// standing for them all, as the column leaves the other dragged rows out.
    var carried: Set<UUID> = []
    /// The slot stands in Side: drawn in Side's color, as the column's slot there.
    var slotInSide = false
    var slotIndented = false
    /// "Main" at the row's start: next to Side's pages, as the column's Main label shows. Not brought in by a drag (the
    /// column's is): at the row's start it would slide every pill along under the hand that just picked one up.
    var mainFlag = false
    var slotInPinned = false
    /// The Pinned section's own outline shows round its pills: what's dragged can go in (`draggingPage`), and its place
    /// now isn't in the section (one dashed outline for the place, never the section's round the slot's).
    var pinnedOutline = false
    /// The slot stands for the place a release drops at: not while the page drag carries the pill over the page, where it
    /// only keeps the pill's room (`StripDrag.handedOff`, 2026-12-06).
    var slotLit = true
    /// The slot keeps its room in the row but isn't drawn: + is the place, and where the page will be isn't a place the
    /// row can show (`readShown`).
    var slotUndrawn = false
    /// The drag started on the strip's own row (not a drawer's or ☰'s, whose drawer would move with a pill the cells
    /// pushed along): the cells take their room among the pills.
    var fromStrip = false
    /// The Pinned section's "Drop here to pin" shows (`pinCell`), and lit under the pointer.
    var pinCell = false
    var pinCellLit = false
    var stuckPinLit = false
    /// Side's drop area shows (Side empty but for what's dragged), and lit under the pointer.
    var sideCell = false
    var sideCellLit = false
    /// Main's drop area shows (nothing of Main's under the hairline but what's dragged), and lit under the pointer.
    var mainCell = false
    var mainCellLit = false
    var holdsRow = false
    var accent: NSColor = .accentMain
    var sideAccent: NSColor = .accentMain
    /// The open drawer's pill (it lays the drawer's anchor out).
    var openDrawer: UUID?
  }
  private var shown = Shown()

  init(app: AppState, drag: StripDrag, kind: StripDrag.RowKind = .strip) {
    self.app = app
    self.drag = drag
    self.kind = kind
    super.init(frame: .zero)
    wantsLayer = true
    scroll.drawsBackground = false
    // In the window's title-bar strip at the top: AppKit would inset the row by the title bar's height, scrolling the pills
    // out of sight under it.
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsetsZero
    scroll.hasHorizontalScroller = false
    scroll.hasVerticalScroller = false
    scroll.verticalScrollElasticity = .none
    scroll.horizontalScrollElasticity = .allowed
    scroll.documentView = content
    scroll.contentView.drawsBackground = false
    content.wantsLayer = true
    addSubview(scroll)
    content.addSubview(pinnedRule)
    pinnedRule.layer?.cornerRadius = Self.lineSize.width / 2
    pinnedOutline.layer.isHidden = true
    content.layer?.addSublayer(pinnedOutline.layer)
    content.addSubview(sideLabel)
    addSubview(stuckMainFlag)
    addSubview(stuckSideFlag)
    addSubview(stuckPin)
    stuckMainFlag.isHidden = true
    stuckSideFlag.isHidden = true
    stuckPin.isHidden = true
    content.addSubview(mainFlag)
    content.addSubview(slot)
    content.addSubview(pinCell)
    content.addSubview(sideCell)
    content.addSubview(mainCell)
    if kind == .strip { ViewAnchors.tag(slot, "strip.dropSlot") }
    // Scrolled sideways, the open drawer follows its pill, and the drag finds only the pills in view (`hover`).
    _ = hover
    sideLabel.isHidden = true
    mainFlag.isHidden = true
    slot.isHidden = true
    if kind == .strip {
      ViewAnchors.tag(sideLabel, "strip.sideLabel")
      ViewAnchors.tag(mainFlag, "strip.mainLabel")
      ViewAnchors.tag(stuckMainFlag, "strip.mainLabel.stuck")
      ViewAnchors.tag(stuckSideFlag, "strip.sideLabel.stuck")
      ViewAnchors.tag(pinnedRule, "strip.pinnedRule")
    }
    // The row fades out at an end only where more pills lie past it (`updateFade`): none at the end of the list.
    fade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.black.cgColor]
    fade.locations = [0, 0.04, 0.96, 1]
    fade.startPoint = CGPoint(x: 0, y: 0.5)
    fade.endPoint = CGPoint(x: 1, y: 0.5)
    fade.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
    shown = readShown()
    sync()
    observation = StateObservation(value: { [weak self] in self?.readShown() ?? Shown() }, changed: { [weak self] motion in
      guard let self else { return }
      let dragMoved = self.shown.dragging || self.readShown().dragging
      self.refresh(motion: dragMoved ? AnimationPolicy.app(.fastSnap) : motion)
    })
    // A new Text size: the flags and drop areas measured again.
    DewType.observe(self) { [weak self] in self?.needsLayout = true }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }

  private func refresh(motion: Animation?) {
    let wasSelected = selectedID
    let oldEntries = shown.entries
    let wasCount = shown.entries.count
    let wasDragging = shown.dragging
    let wereDropAreas = shown.dropAreas
    shown = readShown()
    noteDropAreas(were: wereDropAreas)
    // Taken over the page by the page drag: the pointer has left the stuck labels' place (`stuckWaits`).
    if stuckWaits, !shown.slotLit { stuckWaits = false }
    sync()
    // A page that comes or goes: the others glide to their new widths (as tabs do), not at once.
    layoutMotion = motion ?? (shown.entries.count != wasCount && laidPillCount > 0 ? AnimationPolicy.app(.fastSnap) : nil)
    needsLayout = true
    layoutSubtreeIfNeeded()
    layoutMotion = nil
    if oldEntries != shown.entries { drag.pickupRowsChanged(in: kind) }
    if selectedID != wasSelected { scrollToSelected(animated: true) }
    // The drag over (let go or canceled): the row is at rest again, as the column's list is at once (`DragController
    // .finish`): nothing scrolls on, and the pill now under the pointer is the lit one.
    if wasDragging, !shown.dragging {
      edgeScroller.stop()
      syncHover()
    }
  }

  private func readShown() -> Shown {
    guard let workspace = app.currentWorkspace else { return Shown() }
    var s = Shown()
    let row = kind == .drawer ? drawerItem.map { SidebarStripRow.drawer(for: $0) } ?? SidebarStripRow()
      : SidebarStripRow.strip(for: workspace)
    s.entries = row.entries
    s.sideStart = kind == .strip ? row.sideStart : nil
    s.shownPages = [workspace.primaryTab, workspace.secondaryTab].compactMap { $0 }.map(ObjectIdentifier.init)
    s.dragging = drag.isDragging
    s.dropAreas = drag.showsDropAreas
    // The Pinned section takes pages, folders and dividers alike (`TabDropResolver.dropOnPinnedSection`), where the
    // workspace has one: not Quick, not Agents, not with Classic sidebar.
    if kind == .strip, drag.showsDropAreas, drag.lifted != nil, PinnedSection.isEnabled, !workspace.isQuick, !workspace.isAgents {
      s.draggingPage = true
    }
    // Over a pill's middle the slot stays where it stood, on the side of the Pinned section's line it stood on: the
    // line (and every pill after it) jumped to the slot's other side as a pinned pill's middle was crossed, moving the
    // row under the pointer (2026-12-06).
    if case .gap? = drag.target { slotStoodInPinned = drag.slotInPinned } else if drag.slotRow != kind { slotStoodInPinned = false }
    s.slotInPinned = drag.slotInPinned || (drag.slotRow == kind && slotStoodInPinned)
    // The place is in the section while one of its pills offers a choice, holds a folder, or takes the slot on itself.
    let litPill = drag.pageDropOffer?.pageID
      ?? drag.heldPage.flatMap { page in row.entries.first { $0.pages.contains { $0 === page } }?.id }
      ?? drag.heldFolder?.id ?? drag.slotFolder?.id
    let placeOnPinned = row.entries.contains { entry in
      guard entry.id == litPill, case .item(let item) = entry.kind else { return false }
      return item.inPinnedSection
    }
    s.pinnedOutline = s.draggingPage && !s.slotInPinned && !placeOnPinned
    if kind == .strip, drag.showsDropAreas, let lifted = drag.lifted {
      s.fromStrip = lifted.from == .strip
      s.stuckPinLit = drag.overPin && !drag.overPinCell
      // Only for a drag from the strip itself: a drawer's (or ☰'s) row lifted would move the drawer it's in along with
      // its pill, from under the pointer; those have Pin at the strip's end.
      // Only while nothing is pinned (2026-12-06), as the column's: with pins the section takes the page itself, its slot
      // among them or a folder on one (its outline shows where), and no cell comes in to push the row along.
      if drag.pinnable, s.fromStrip, !row.entries.contains(where: { if case .item(let item) = $0.kind { return item.inPinnedSection }; return false }) {
        s.pinCell = true
        s.pinCellLit = drag.overPinCell
      }
      // Side with nothing in it but what's dragged: its drop area (a Side page dragged alone keeps a place to go back to).
      let dragRow = SidebarStripRow.strip(for: workspace, dragged: lifted.dragged, session: drag.carriedSession)
      s.sideCell = !dragRow.hasSideEntries && drag.offersSideCell(in: workspace)
      s.sideCellLit = drag.overSideCell
      s.mainCell = !dragRow.hasMainEntries && drag.offersMainCell(in: workspace,
                                                                showsCreate: !app.preferences.buttonLayout.hides(.newPageRow))
      s.mainCellLit = drag.overMainCell
    }
    if kind == .strip {
      let sideStart = row.sideStart ?? row.entries.count
      let hasSide = sideStart < row.entries.count
      s.mainFlag = hasSide && sideStart > 0
    }
    s.accent = app.palette.accent
    s.sideAccent = app.palette.accentAlt
    s.openDrawer = app.sidebar.stripDropDown
    // Kept while the page drag carries it over the page: its place held by the slot (`StripDrag.showsDropAreas`).
    if drag.showsDropAreas, let lifted = drag.lifted {
      // (Nor drawn in the row while it stands on a folder's pill: `StripDrag.slotFolder`.)
      s.holdsRow = drag.holdReady || drag.slotFolder != nil
      s.slotLit = !drag.handedOff
      // A pair's side half leaves its pill where it is.
      s.lifted = lifted.sideHalf ? nil : lifted.entry.id
      s.liftedWidth = lifted.width
      s.carried = Set(drag.carriedPages.map(\.id)).subtracting([lifted.entry.id])
      if kind == .strip, drag.freezesPillSlot {
        // The slot keeps its room during the dwell and hides for the whole time the choices are open (2026-12-08).
        s.slotShown = shown.slotShown
        s.slotUndrawn = shown.slotUndrawn || drag.pageDropOffer != nil
        s.slotIndented = shown.slotIndented
        s.slotBefore = shown.slotBefore
        s.slotAfter = shown.slotAfter
        s.slotInSide = shown.slotInSide
        s.slotInPinned = shown.slotInPinned
        // A pinned pill's chooser replaces its section outline for the whole offer (2026-12-08).
        s.pinnedOutline = shown.pinnedOutline && (drag.pageDropOffer == nil || !placeOnPinned)
        s.slotLit = shown.slotLit
        s.holdsRow = shown.holdsRow
      } else if drag.slotRow == kind {
        s.slotShown = true
        s.slotIndented = drag.slotIndented
        s.slotBefore = drag.slotBefore
        s.slotAfter = drag.slotAfter
        // By the pill it stands next to: Side's pills are Side's, and a drawer of a Side page's is all Side.
        let beside = row.entries.first { $0.id == (drag.slotBefore ?? drag.slotAfter) }
        if case .item(.side)? = beside?.kind { s.slotInSide = true }
        if kind == .drawer, case .side? = drawerItem { s.slotInSide = true }
      } else if kind == .strip, drag.isDragging, drag.createsAtMainStart, shown.slotShown {
        // The strip's + is the place (`StripSectionTarget.create`): a slot the row had stands where the page will be,
        // as the column's slot shows by its New Page row; a row that had none gets none (+ is lit either way). The row
        // keeps the length it had, so + stays under the pointer: a slot going, or coming, moved the row's end, and + with
        // it, from under the hand (2026-12-06). (Not read through the pointer, which would read the row again at every
        // move: `createTargetChanged` says when it changed.)
        //
        // Where the page will be is the place the session has prepared (`TabDragSession.enterCreatePage`: first under
        // the Pinned section past a folder without pages, or with Classic sidebar the list's end), never worked out again
        // here: drawn first of Main's pills, it said the wrong end with Classic sidebar (2026-12-07). The place names a
        // page and a side of it, so the slot stands on that side of the pill showing that page: found by its gap's
        // number, the same place is the gap before a folder without pages standing before that pill too, the slot stood
        // before the folder, and the page landed after it (2026-12-07). Its depth is the session's as well: with Classic
        // sidebar a page brought here one indent in is let go as a subpage of the last one, and the slot says so. A
        // place the row can't show keeps the slot's room, undrawn: + alone is lit.
        s.slotShown = true
        s.slotUndrawn = true
        let dragRow = SidebarStripRow.strip(for: workspace, dragged: lifted.dragged, session: drag.carriedSession)
        if let session = drag.carriedSession, let place = session.draggedPosition, let entry = dragRow.entry(beside: place) {
          if place.above { s.slotBefore = entry.id } else { s.slotAfter = entry.id }
          s.slotUndrawn = false
          s.slotIndented = session.draggedIsSubTab == true
          if case .item(.side) = entry.kind { s.slotInSide = true }
        }
      }
    }
    return s
  }

  /// + became the drag's place, or no longer is (`StripRow.showCreateTarget`; the drag's own place isn't observed).
  func createTargetChanged() { refresh(motion: AnimationPolicy.app(.fastSnap)) }

  /// A view for each entry, made here (outside layout); a gone entry's view goes.
  private func sync() {
    var pillIDs = Set<UUID>()
    for entry in shown.entries {
      pillIDs.insert(entry.id)
      if let pill = pillViews[entry.id] {
        if pill.entry != entry { pill.entry = entry }
      } else {
        let pill = StripPill(app: app, entry: entry, drag: drag, kind: kind)
        pill.owner = self
        if hover.current == entry.id { pill.setHover(true) }
        pill.shownOnScreen = shownOnScreen
        content.addSubview(pill)
        pillViews[entry.id] = pill
      }
    }
    for (id, pill) in pillViews where !pillIDs.contains(id) {
      if hover.current == id { hover.forget() }
      pill.removeFromSuperview()
      pillViews[id] = nil
      laid[id] = nil
    }
  }

  func pill(_ id: UUID) -> StripPill? { pillViews[id] }

  /// A pinned page's pill: its icon, or a pair's two favicons side by side (`StripPill.iconPairWidth`), as a pair shrunk
  /// to icons shows them.
  static func pinnedPillWidth(_ e: StripRowEntry) -> CGFloat {
    if case .item(.pinned(let page, _)) = e.kind, page.workspace?.attachedSide(of: page) != nil { return StripPill.iconPairWidth }
    return 36
  }

  func resetHover() {
    hover.clear()
    for pill in pillViews.values { pill.resetHover() }
  }

  // MARK: The row scrolls under a pill held at its end

  /// The row's scroll while a pill is held at one of its ends, as the column's list scrolls under a page held at its
  /// edge (`DragController.updateEdgeScroll`), with the column's own zones, wait and speeds (`StripEdgeScroller`): pills
  /// past the end, and Side's label, come within reach.
  private lazy var edgeScroller = StripEdgeScroller(sample: { [weak self] point in self?.edgePart(at: point) },
                                                    scroll: { [weak self] delta in self?.scrollRow(by: delta) ?? false },
                                                    changed: { [weak self] scrolling in
    guard let self else { return }
    self.drag.noteEdgeScroll(scrolling, in: self.kind)
  })

  /// The drag's pointer (in the drag's space) moved.
  func autoscroll(at point: CGPoint) {
    notePointerMoved(to: point)
    guard drag.isDragging else { return edgeScroller.stop() }
    edgeScroller.update(at: point)
  }

  /// Synchronously tracks pointer movement against `stuckFootprint`, clearing the pickup exclusion as soon as the
  /// pointer leaves it (2026-12-07).
  func notePointerMoved(to point: CGPoint) {
    guard kind == .strip, drag.lifted != nil else { return }
    if stuckWaits, let space, !stuckFootprint.contains(convert(point, from: space)) {
      clearStuckExclusion()
    }
  }

  /// Clears the pickup exclusion at an exit/ownership transition and lays out sticky section/Pin frames immediately
  /// so a back-to-back return mouse-up before observers repaint still sees the sticky label (N12, 2026-12-07).
  func clearStuckExclusion() {
    guard kind == .strip else { return }
    stuckPickupOriginX = nil
    guard stuckWaits else { return }
    stuckWaits = false
    needsLayout = true
    layoutSubtreeIfNeeded()
  }

  /// The stuck labels (Main's or Side's, and Pin beside it) come in over the row's start once a drag shows its drop
  /// areas on a scrolled row. Picked up right there, they would come in under the hand that just lifted the pill, and
  /// take the pointer for themselves: nothing comes in under the hand at pickup (2026-12-06), so they wait until the
  /// pointer has left their place, once (2026-12-07).
  private var stuckWaits = false
  /// The row's leading X in `space` when `dropAreas` opened, so a pickup-time row shift (e.g. an empty favorite well
  /// opening beside the pills) re-evaluates `stuckWaits` once against the shifted footprint (N12, 2026-12-07).
  private var stuckPickupOriginX: CGFloat?

  /// Where the stuck labels show, in the row, and a little round it.
  private var stuckFootprint: CGRect {
    let width = Self.flagMargin + max(stuckMainFlag.fittingWidth, stuckSideFlag.fittingWidth) + 4 + stuckPin.fittingWidth
    return CGRect(x: 0, y: 0, width: width, height: bounds.height).insetBy(dx: -6, dy: -6)
  }

  /// A drag began to show its drop areas, or stopped (`refresh`).
  private func noteDropAreas(were: Bool) {
    guard kind == .strip, shown.dropAreas != were else { return }
    if shown.dropAreas, drag.lifted?.external != true {
      stuckPickupOriginX = space.map { $0.convert(bounds, from: self).minX }
      stuckWaits = space.map { holdsStuckPickup(in: $0) } ?? false
    } else {
      stuckPickupOriginX = nil
      stuckWaits = false
    }
  }

  /// The row as the column's tracker reads a part of its list, along the strip: from its start to its end, scrolling
  /// either way while pills lie past that end. Only with the pointer on the pills' own band (where a release places
  /// something, `StripDrag.placesIn`), not over the open drawer.
  private func edgePart(at point: CGPoint) -> (position: CGFloat, part: DragEdgeScroll.Part)? {
    guard drag.isDragging, let space, kind == .strip else { return nil }
    guard drag.stripRect.insetBy(dx: 0, dy: -8).contains(CGPoint(x: drag.stripRect.midX, y: point.y)),
          !(drag.drawerRect?.contains(point) ?? false) else { return nil }
    // The chooser owns its buttons and the approach past the pill. On the pills themselves, the edge still scrolls (2026-12-07).
    if drag.pageDropOffer?.tracksChoices(point) == true { return nil }
    // In the drag's own space, where the pointer is: the row moves along the strip as a drag's drop areas open, and a
    // pointer it moves under hasn't moved.
    let row = space.convert(bounds, from: self)
    let visible = scroll.contentView.bounds
    let part = DragEdgeScroll.Part(id: 0, top: row.minX, bottom: row.maxX, canScrollUp: visible.minX > 0.5,
                                   canScrollDown: visible.maxX < content.frame.width - 0.5)
    return (point.x, part)
  }

  /// Scrolls the row by `delta` along it (the bounds' change tracks the drag again: `scrollObserver`).
  private func scrollRow(by delta: CGFloat) -> Bool {
    let clip = scroll.contentView
    let most = max(0, content.frame.width - clip.bounds.width)
    let x = min(most, max(0, clip.bounds.minX + delta))
    guard abs(x - clip.bounds.minX) > 0.01 else { return false }
    clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
    scroll.reflectScrolledClipView(clip)
    return true
  }

  /// The pill under the pointer lit, every other one not, from one hit test for the row: a scroll, or the pills gliding
  /// to new widths, moves them under a still pointer with no enter or exit, so each one it passed stayed lit, and the one
  /// under it wasn't. A pill's own enter and exit ask here too.
  func syncHover() { hover.sync() }

  private var selectedID: UUID? {
    shown.entries.first { entry in entry.pages.contains { shown.shownPages.contains(ObjectIdentifier($0)) } }?.id
  }

  /// The cells as drawn: the entries, and the slot among them while a pill is dragged in this row.
  private func cells() -> [UUID] {
    var cells = shown.entries.map(\.id)
    guard shown.slotShown else { return cells }
    if let before = shown.slotBefore, let i = cells.firstIndex(of: before) {
      cells.insert(Self.slotID, at: i)
    } else if let after = shown.slotAfter, let i = cells.firstIndex(of: after) {
      cells.insert(Self.slotID, at: i + 1)
    } else {
      cells.append(Self.slotID)
    }
    return cells
  }

  /// The row's ends fade (24 pt) only where more pills lie past them: the trailing end while the row runs on past it,
  /// the leading end once it's scrolled along. At the list's end, none.
  private func updateFade() {
    let visible = scroll.contentView.bounds
    let total = content.frame.width
    let moreAfter = visible.maxX < total - 1
    let moreBefore = visible.minX > 1
    let edge = min(0.2, 24 / max(1, fade.bounds.width))
    let black = NSColor.black.cgColor, clear = NSColor.clear.cgColor
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fade.colors = [moreBefore ? clear : black, black, black, moreAfter ? clear : black]
    fade.locations = [0, NSNumber(value: Double(edge)), NSNumber(value: Double(1 - edge)), 1]
    CATransaction.commit()
  }

  // MARK: Hover (holds the pills' width after a close under the pointer)

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let hoverArea { removeTrackingArea(hoverArea) }
    // Pointer action: none — notes the pointer is on the row, for the width hold after a close
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    hoverArea = area
  }

  // Pointer action: none — notes the pointer is on the row, for the width hold after a close
  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    pointerInside = true
  }

  // Pointer action: none — the pointer left the row: pills held after a close take the room, gliding
  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    pointerInside = false
    // None stays lit once the pointer is off the row (a pill that moved under it may have missed its own exit).
    resetHover()
    guard heldWidth != nil else { return }
    heldWidth = nil
    layoutMotion = AnimationPolicy.app(.fastSnap)
    needsLayout = true
    layoutSubtreeIfNeeded()
    layoutMotion = nil
  }

  override func layout() {
    super.layout()
    scroll.frame = bounds
    if scroll.layer?.mask !== fade { scroll.wantsLayer = true; scroll.layer?.mask = fade }
    fade.frame = scroll.bounds
    defer { updateFade() }
    let entries = shown.entries
    let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let order = cells()
    func isPinned(_ e: StripRowEntry) -> Bool { if case .item(.pinned) = e.kind { return true } else { return false } }
    // The Pinned section: its pages (icons) and its pinned folders (pills), before the line.
    func inPinned(_ e: StripRowEntry) -> Bool { if case .item(let item) = e.kind { return item.inPinnedSection } else { return false } }
    let pinnedSection = entries.contains(where: inPinned)
    let pillCount = entries.filter { !isPinned($0) && $0.id != shown.lifted && !shown.carried.contains($0.id) }.count
      + (shown.slotShown ? 1 : 0)
    let selected = entries.contains { e in e.pages.contains { shown.shownPages.contains(ObjectIdentifier($0)) } }
    let cellWidth = pinCell.fittingWidth
    let pinCellShown = kind == .strip && shown.pinCell
    // The Pinned section's line: after its pills, or after its cell with nothing pinned.
    let hasLine = pinnedSection || pinCellShown
    let pinnedWidth = entries.filter { isPinned($0) && !shown.carried.contains($0.id) }.reduce(CGFloat(0)) { $0 + Self.pinnedPillWidth($1) + 4 }
      + (hasLine ? 12 : 0)
      + (pinCellShown ? cellWidth + 4 : 0)
    let sideCellShown = kind == .strip && shown.sideCell
    let sideCellWidth = sideCell.fittingWidth
    let mainCellShown = kind == .strip && shown.mainCell
    let mainCellWidth = mainCell.fittingWidth
    let mainFlagShown = kind == .strip && shown.mainFlag
    // A flag's room: its width, its margin either side, and the row's spacing before it.
    func flagRoom(_ flag: SectionFlag) -> CGFloat { flag.fittingWidth + 2 * Self.flagMargin + 4 }
    var labelWidth: CGFloat = shown.sideStart != nil ? flagRoom(sideLabel) : 0
    // A drag from the strip: the label and Side's cell at the end take their room (a drawer's drag leaves the pills as
    // they are, its drawer hanging from one of them).
    if kind == .strip, shown.dropAreas, shown.fromStrip {
      labelWidth = flagRoom(sideLabel) + (sideCellShown ? sideCellWidth + 4 : 0)
    }
    if mainFlagShown { labelWidth += flagRoom(mainFlag) }
    if mainCellShown { labelWidth += mainCellWidth + 4 }
    let pad: CGFloat = kind == .drawer ? 4 : 0
    // A pill closed under the pointer: the others keep their width until it leaves the row; one more page lets go.
    if pillCount > laidPillCount || shown.dragging { heldWidth = nil }
    if kind == .strip, pointerInside, pillCount < laidPillCount, laidPillCount > 0, heldWidth == nil { heldWidth = laidEven }
    let widths = SidebarStripItems.pillWidths(count: max(1, pillCount), selected: selected ? 0 : nil,
                                              room: bounds.width - pinnedWidth - labelWidth - 2 * pad, cap: heldWidth)
    let even = widths.count > 1 ? widths[1] : widths.first ?? 112
    let selectedWidth = max(widths.first ?? even, even)
    laidPillCount = pillCount
    laidEven = even
    let spacing = Self.cellSpacing
    // Keep the gap before the first pin inside the viewport, including ahead of an empty folder (2026-12-06).
    var x: CGFloat = kind == .strip && shown.dragging && pinnedSection ? spacing : pad
    var first = true
    func advance(_ width: CGFloat) -> CGFloat {
      if !first { x += spacing }
      first = false
      let at = x
      x += width
      return at
    }
    /// A flag, with room either side of it (`flagMargin`): it sits apart from the pills it names.
    func advanceFlag(_ flag: SectionFlag) -> CGRect {
      if !first { x += spacing }
      first = false
      x += Self.flagMargin
      let w = flag.fittingWidth
      let frame = CGRect(x: x, y: 2, width: w, height: 30)
      x += w + Self.flagMargin
      return frame
    }
    var frames: [UUID: CGRect] = [:]
    var labelFrame: CGRect?
    let mainFlagFrame = mainFlagShown ? advanceFlag(mainFlag) : nil
    var pinnedRuleAt: CGFloat?
    var pinCellFrame: CGRect?
    var mainCellFrame: CGRect?
    /// Main's drop area, once: right after the Pinned section's line (or, with no line, before Side's flag or at the end).
    func placeMainCell() {
      guard mainCellShown, mainCellFrame == nil else { return }
      mainCellFrame = CGRect(x: advance(mainCellWidth), y: 2, width: mainCellWidth, height: 30)
    }
    /// The Pinned section's end: "Drop here to pin" (or, taken by the slot standing in the section, what's left of its
    /// room), then the line.
    func placeLine() {
      guard hasLine, pinnedRuleAt == nil else { return }
      if pinCellShown {
        if shown.slotInPinned {
          // The slot and the space after it, then what's left: the line where it was.
          let room = cellWidth - shown.liftedWidth - spacing
          if room > 0 { _ = advance(room) }
        } else {
          pinCellFrame = CGRect(x: advance(cellWidth), y: 2, width: cellWidth, height: 30)
        }
      }
      pinnedRuleAt = advance(1 + 8)
      placeMainCell()
    }
    var lastPinned = true
    for id in order {
      if id == Self.slotID {
        // Main's first place: the Pinned section's end first, so the slot shows on the side of the line it lands on.
        if !shown.slotInPinned, lastPinned { placeLine() }
        frames[id] = CGRect(x: advance(shown.liftedWidth), y: 2, width: shown.liftedWidth, height: 30)
        continue
      }
      guard let e = byID[id] else { continue }
      if !inPinned(e), lastPinned { placeLine() }
      lastPinned = inPinned(e)
      if let start = shown.sideStart, entries.indices.contains(start), entries[start].id == id {
        placeMainCell()
        labelFrame = advanceFlag(sideLabel)
      }
      if id == shown.lifted || shown.carried.contains(id) {
        // Stays in the row (its press with it), nothing wide: it follows the pointer over the row. The other pills it
        // carries too: one slot stands for them all.
        frames[id] = CGRect(x: x, y: 2, width: 0, height: 30)
        continue
      }
      switch e.kind {
      case .item(.pinned):
        let w = Self.pinnedPillWidth(e)
        frames[id] = CGRect(x: advance(w), y: 2, width: w, height: 30)
        pillViews[id]?.setWidth(w, iconOnly: true)
      default:
        let isShown = e.pages.contains { shown.shownPages.contains(ObjectIdentifier($0)) }
        var w = isShown ? selectedWidth : even
        // Shrunk to an icon, a pair keeps both favicons side by side (`StripPill.iconPairWidth`): it still says it's a pair.
        if w < 60, case .item(.page(let page, _)) = e.kind, !page.displayInSideView, page.workspace?.attachedSide(of: page) != nil {
          w = max(w, StripPill.iconPairWidth)
        }
        frames[id] = CGRect(x: advance(w), y: 2, width: w, height: 30)
        pillViews[id]?.setWidth(w, iconOnly: w < 60)
      }
    }
    // Nothing but pinned pills: the section's end after them.
    if lastPinned { placeLine() }
    placeMainCell()
    // With no Side pages, the label shows at the end while a pill is dragged, and Side's drop area after it, as the
    // column's Side section shows in a drag.
    if kind == .strip, shown.dropAreas, labelFrame == nil {
      labelFrame = advanceFlag(sideLabel)
    }
    var sideCellFrame: CGRect?
    if sideCellShown { sideCellFrame = CGRect(x: advance(sideCellWidth), y: 2, width: sideCellWidth, height: 30) }
    let sideArriving = sideCellFrame != nil && sideCell.isHidden
    sideCell.isHidden = sideCellFrame == nil
    if let sideCellFrame {
      if sideArriving { sideCell.frame = sideCellFrame } else { LayerMotion.set(sideCell, frame: sideCellFrame, animation: layoutMotion) }
      sideCell.show(lit: shown.sideCellLit, accent: shown.sideAccent, cornerRadius: Metrics.tabRowCornerRadius)
    }
    laidSideCell = sideCellFrame
    let mainArriving = mainCellFrame != nil && mainCell.isHidden
    mainCell.isHidden = mainCellFrame == nil
    if let mainCellFrame {
      if mainArriving { mainCell.frame = mainCellFrame } else { LayerMotion.set(mainCell, frame: mainCellFrame, animation: layoutMotion) }
      mainCell.show(lit: shown.mainCellLit, accent: shown.accent, cornerRadius: Metrics.tabRowCornerRadius)
    }
    laidMainCell = mainCellFrame
    pinnedRule.isHidden = pinnedRuleAt == nil
    let cellArriving = pinCellFrame != nil && pinCell.isHidden
    pinCell.isHidden = pinCellFrame == nil
    if let pinCellFrame {
      if cellArriving { pinCell.frame = pinCellFrame } else { LayerMotion.set(pinCell, frame: pinCellFrame, animation: layoutMotion) }
      pinCell.show(lit: shown.pinCellLit, accent: shown.accent, cornerRadius: Metrics.tabRowCornerRadius)
    }
    laidPinCell = pinCellFrame
    // The Pinned section's outline mid-drag, while the drag's place is elsewhere: round its pills, 3 pt out, kept inside
    // the row. Never round the slot: the slot's own outline is the place's one outline (2026-12-07).
    let pinnedCells = order.filter { id in id != Self.slotID && byID[id].map(inPinned) ?? false }
      .compactMap { frames[$0] }.filter { $0.width > 0 }
    if kind == .strip, shown.pinnedOutline, let first = pinnedCells.first {
      let union = pinnedCells.dropFirst().reduce(first) { $0.union($1) }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      pinnedOutline.layer.isHidden = false
      pinnedOutline.update(union.insetBy(dx: -3, dy: -2), in: content.bounds, color: shown.accent, lit: false,
                           cornerRadius: Metrics.tabRowCornerRadius + 2, appearance: effectiveAppearance)
      CATransaction.commit()
    } else {
      pinnedOutline.layer.isHidden = true
    }
    if let at = pinnedRuleAt {
      let line = Self.lineSize
      pinnedRule.frame = CGRect(x: at + 4.5 - line.width / 2, y: 2 + (30 - line.height) / 2, width: line.width, height: line.height)
      let color = shown.stuckPinLit ? shown.accent : NSColor.labelColor.opacity(Self.lineOpacity)
      pinnedRule.color = { color }
      pinnedRule.needsDisplay = true
    }
    for (flag, frame, color) in [(sideLabel, labelFrame, shown.sideAccent), (mainFlag, mainFlagFrame, shown.accent)] {
      let arriving = frame != nil && flag.isHidden
      flag.isHidden = frame == nil
      flag.color = color
      if let frame {
        if arriving { flag.frame = frame } else { LayerMotion.set(flag, frame: frame, animation: layoutMotion) }
      }
    }
    // Lit, as the column's slot is while it stands for a place (`TabDragSession.showsSlot`), in its section's color.
    slot.accent = shown.slotInSide ? shown.sideAccent : shown.accent
    slot.lit = shown.slotLit
    var gone = Set<UUID>()
    for (id, frame) in frames {
      if id == Self.slotID { continue }
      guard let view = pillViews[id] else { continue }
      let isNew = laid[id] == nil
      let lifted = id == shown.lifted || shown.carried.contains(id)
      if lifted { gone.insert(id) }
      view.alphaValue = lifted ? 0 : 1
      // Let go, it's in its place at once, as the column's dropped row is where its slot was: no glide from where it
      // was picked up.
      let landing = !lifted && laidGone.contains(id)
      LayerMotion.set(view, frame: frame, animation: isNew || lifted || landing ? nil : layoutMotion)
    }
    laidGone = gone
    // The slot: where the dragged pill lands (the sidebar's dashed slot, design rule G8).
    let slotArriving = shown.slotShown && slot.isHidden
    slot.isHidden = !shown.slotShown
    slot.alphaValue = shown.holdsRow || shown.slotUndrawn ? 0 : 1
    if let frame = frames[Self.slotID] {
      // The child slot recedes from the window edge. Hit testing keeps the full frame for stable depth bands (2026-12-06).
      var outline = frame
      if shown.slotIndented {
        outline.size.height -= RowSize.gap
        if !drag.atBottom { outline.origin.y += RowSize.gap }
      }
      if slotArriving { slot.frame = outline } else { LayerMotion.set(slot, frame: outline, animation: layoutMotion) }
    }
    laid = frames
    let total = x + 2 + pad
    content.frame = CGRect(x: 0, y: 0, width: max(total, bounds.width), height: bounds.height)
    let used = min(x + pad, bounds.width)
    if abs(used - usedWidth) > 0.5 {
      usedWidth = used
      if let onUsedWidthChange { DispatchQueue.main.async { onUsedWidthChange() } }
    }
    laidLabel = labelFrame
    laidMainFlag = mainFlagFrame
    laidRuleX = pinnedRuleAt.map { $0 + 4.5 }
    reportFrames(frames, label: labelFrame)
    if pointerInside { syncHover() }
    if !scrolledFirst, shownOnScreen, bounds.width > 0 {
      scrolledFirst = true
      DispatchQueue.main.async { [weak self] in self?.scrollToSelected(animated: false) }
    }
  }

  /// The pills' frames in the drag's space, for `StripDrag` (and the label's): only those in view (a pill scrolled
  /// out of the row isn't under the pointer, whatever is there: +, ☰, the chip).
  private func reportFrames(_ frames: [UUID: CGRect], label: CGRect?) {
    guard let space else { return }
    let visible = scroll.contentView.bounds
    var out: [UUID: CGRect] = [:]
    for (id, frame) in frames where id != Self.slotID && !shown.carried.contains(id) && (frame.width == 0 || visible.intersects(frame)) {
      out[id] = space.convert(frame, from: content)
    }
    let sideBoundary = label.map { space.convert($0, from: content).minX }
    let label = label.flatMap { visible.intersects($0) ? $0 : nil }
    let slotFrame = frames[Self.slotID].map { space.convert($0, from: content) }
    if kind == .strip {
      func cellHit(_ frame: CGRect?) -> CGRect? {
        guard let hit = frame?.intersection(visible), !hit.isEmpty, !hit.isNull else { return nil }
        return space.convert(hit, from: content)
      }
      drag.stripScrollEdges = (visible.minX > 0.5, visible.maxX < content.frame.maxX - 0.5)
      drag.sideCellTarget = cellHit(laidSideCell)
      drag.mainCellTarget = cellHit(laidMainCell)
      drag.pinnedRuleX = laidRuleX.map { space.convert(CGPoint(x: $0, y: 0), from: content).x }
      let rule = pinnedRule.frame.intersection(visible)
      drag.reportPillPinTargets(cell: cellHit(laidPinCell),
                               rule: laidRuleX == nil || rule.isEmpty ? nil : space.convert(rule, from: content))
      reportMainFlag(visible: visible, in: space)
    }
    if kind == .drawer {
      drag.drawerFrames = out
      drag.drawerSlot = slotFrame
    } else {
      drag.sideLabel = label.map { space.convert($0, from: content) }
      drag.sideBoundaryX = sideBoundary
      drag.reportStripFrames(out, slot: slotFrame, viewport: space.convert(bounds, from: self), scrollX: visible.minX)
      reportAnchor()
    }
  }

  /// The section flag stays at the viewport edge while its own place is scrolled away (2026-12-06).
  private func reportMainFlag(visible: CGRect, in space: NSView) {
    // If the pills' origin shifted at pickup (e.g. an empty favorite well opening), re-evaluate `stuckWaits` once
    // against the shifted footprint so no stuck label pops in under the hand (N12, 2026-12-07).
    if shown.dropAreas, let originX = stuckPickupOriginX {
      let currentX = space.convert(bounds, from: self).minX
      if abs(currentX - originX) > 1 {
        stuckPickupOriginX = nil
        stuckWaits = holdsStuckPickup(in: space)
      }
    }
    let full = laidMainFlag
    let isStuck = !stuckWaits && shown.dropAreas && visible.minX > 0 && (full.map { $0.minX < visible.minX } ?? true)
    let sideIsStuck = isStuck && shown.sideStart.map { $0 < shown.entries.count } == true
      && laidLabel.map { $0.minX < visible.minX } == true
    let showsPin = isStuck && !sideIsStuck && drag.pinnable && laidRuleX != nil && pinnedRule.frame.maxX <= visible.minX
    let header = sideIsStuck ? stuckSideFlag : stuckMainFlag
    let flag = CGRect(x: Self.flagMargin, y: 2, width: header.fittingWidth, height: 30)
    stuckMainFlag.isHidden = !isStuck || sideIsStuck
    stuckSideFlag.isHidden = !sideIsStuck
    header.color = sideIsStuck ? shown.sideAccent : shown.accent
    header.frame = flag
    header.layer?.backgroundColor = app.palette.titleBar.cgColor(in: effectiveAppearance)
    stuckPin.isHidden = !showsPin
    let pin = CGRect(x: flag.maxX + 4, y: 2, width: stuckPin.fittingWidth, height: 30)
    stuckPin.frame = pin
    if showsPin {
      stuckPin.layer?.backgroundColor = app.palette.titleBar.cgColor(in: effectiveAppearance)
      stuckPin.show(lit: shown.stuckPinLit, accent: shown.accent, cornerRadius: Metrics.tabRowCornerRadius)
    }
    drag.reportSectionFrames(main: full.flatMap { visible.intersects($0) && !isStuck ? space.convert($0, from: content) : nil },
                             stuckSection: isStuck ? space.convert(showsPin ? flag.union(pin) : flag, from: self) : nil,
                             pin: showsPin ? space.convert(pin, from: self) : nil)
  }

  /// The open drawer's pill (where it shows of the row), in the drag's space.
  private func reportAnchor() {
    guard kind == .strip, let space, window != nil else { return }
    if let id = shown.openDrawer, let frame = laid[id] {
      drag.anchorDrawer(space.convert(frame, from: content))
    } else if shown.openDrawer == nil {
      drag.anchorDrawer(nil)
    }
  }

  /// The shown pill brought into view, the least scroll that does it.
  private func scrollToSelected(animated: Bool) {
    guard let id = selectedID, let frame = laid[id] else { return }
    let clip = scroll.contentView
    let visible = clip.bounds
    var x = visible.minX
    if frame.minX < visible.minX { x = frame.minX } else if frame.maxX > visible.maxX { x = frame.maxX - visible.width }
    x = max(0, min(x, content.frame.width - visible.width))
    guard x != visible.minX else { return }
    // `withAppAnimation(.fastSnap) { scroller.scrollTo(…) }`: the clip view's bounds set at once (hit testing sees the
    // end), the row then moving there on the curve in Core Animation, an additive motion of the content's layer from where
    // it showed (`FavoritePickerView.scroll`).
    let old = visible.minX
    clip.setBoundsOrigin(NSPoint(x: x, y: 0))
    scroll.reflectScrolledClipView(clip)
    guard animated, let animation = AnimationPolicy.app(.fastSnap), let layer = content.layer,
          let motion = animation.caAnimation(keyPath: "position", in: layer) as? CABasicAnimation else { return }
    motion.fromValue = NSValue(point: CGPoint(x: x - old, y: 0))
    motion.toValue = NSValue(point: .zero)
    motion.isAdditive = true
    LayerMotion.startsShown(motion)
    layer.add(motion, forKey: "dew.scroll")
  }

  // MARK: The drag (`StripDrag`)

  /// The press, and the drag's cancels when it began (one canceled since doesn't start another drag: a new press does).
  /// `activating`: the press that made the window key (`StripActivatingPress`).
  private var press: (view: NSView, entry: StripRowEntry, start: CGPoint, cancels: Int, activating: Bool)?

  private func point(_ event: NSEvent) -> CGPoint {
    guard let space else { return .zero }
    return space.convert(event.locationInWindow, from: nil)
  }

  // Pointer action: strip-pill-drag, strip-pill-drag-split
  func pressDown(_ view: NSView, entry: StripRowEntry, _ event: NSEvent, activating: Bool = false) {
    press = (view, entry, point(event), drag.cancels, activating)
  }

  /// Returns whether the press is now a drag (not a click).
  // Pointer action: strip-pill-drag, strip-pill-drag-split
  @discardableResult
  func pressDragged(_ view: NSView, _ event: NSEvent) -> Bool {
    guard let press, press.view === view, let dragged = press.entry.dragged, press.entry.gapBefore >= 0, press.cancels == drag.cancels
    else { return false }
    let now = point(event)
    let frame = laid[press.entry.id].flatMap { f in space.map { $0.convert(f, from: content) } } ?? .zero
    if drag.lifted == nil {
      // The column's pickup (`TabRow.mouseDragged`, `FolderRowView`): 10 pt from where it went down, no drag already on,
      // nothing it never picks up.
      guard StripPickup.passed(from: press.start, to: now), !app.sidebar.isDragging, StripPickup.lifts(dragged) else { return false }
      // A pair's side half starts no drag from the press that made the window key, as the column's (`PairedSideHalf`).
      if press.activating, StripPickup.isSideHalf(press.entry, frame: frame, start: press.start) { return false }
    }
    drag.app = app
    drag.moved(press.entry, frame: frame, from: kind, start: press.start, to: now, app: app)
    return true
  }

  /// Returns whether the release ended a drag (not a click).
  // Pointer action: strip-pill-drag, strip-pill-drag-split
  func pressUp(_ view: NSView, _ event: NSEvent) -> Bool {
    defer { press = nil }
    guard let press, press.view === view, drag.lifted?.entry.id == press.entry.id else { return false }
    return drag.ended(app: app, at: point(event))
  }

  final class Content: NSView {
    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { false }
  }

  /// The row's scroll, one way only: a plain mouse wheel's turn (no trackpad: lines, not points) moves it sideways, as a
  /// tab bar's does, where it moved nothing; a trackpad's own swipes scroll it as they come.
  final class RowScroll: NSScrollView {
    // Pointer action: none — a plain wheel scrolls the strip's row sideways
    override func scrollWheel(with event: NSEvent) {
      guard !event.hasPreciseScrollingDeltas, event.scrollingDeltaX == 0, event.scrollingDeltaY != 0,
            let document = documentView else { return super.scrollWheel(with: event) }
      let clip = contentView
      let most = max(0, document.frame.width - clip.bounds.width)
      let x = min(most, max(0, clip.bounds.minX - event.scrollingDeltaY * 16))
      clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
      reflectScrolledClipView(clip)
    }
  }

  /// Room either side of a section's flag, past the row's spacing: it stands apart from the pills it names.
  static let flagMargin: CGFloat = 6
  static let cellSpacing: CGFloat = 4

  /// A section's flag in the row, as the column's section labels ("Main", "Side": `SectionLabel`): the word at 12 pt
  /// semibold, then 5 pt on the section's split-screen half (left for Main, right for Side) at 12 pt semibold, both in
  /// the section's color, Main's the accent and Side's the second accent, always, not only while the section has the
  /// focus: in one row they're what tells Main's pages from Side's (2026-12-06). Placed by the row (`flagMargin` either
  /// side). No drop area of its own, as the column's headers: mid-drag "Side" stands for Side's top (or, Side empty,
  /// Main's end), and "Main" is the row's start.
  final class SectionFlag: NSView {
    let section: TabListSection
    private let label: Label
    private let glyph = StillLayer()
    private static let gap: CGFloat = 5
    private static let symbolBox: CGFloat = 15
    var color: NSColor = .accentMain { didSet { if color != oldValue { needsLayout = true } } }

    init(section: TabListSection) {
      self.section = section
      label = Label(labelWithString: section == .main ? "Main" : "Side")
      super.init(frame: .zero)
      wantsLayer = true
      DewType.track(label, 12, weight: .semibold)
      label.lineBreakMode = .byClipping
      addSubview(label)
      glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(glyph)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var fittingWidth: CGFloat { ceil(label.intrinsicContentSize.width) + Self.gap + Self.symbolBox }

    private var symbol: String { section == .main ? "rectangle.lefthalf.inset.fill" : "rectangle.righthalf.inset.fill" }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      if label.textColor != color { label.textColor = color }
      let s = label.intrinsicContentSize
      let h = ceil(s.height)
      label.frame = CGRect(x: 0, y: ((bounds.height - h) / 2).rounded(), width: ceil(s.width), height: h)
      let scale = window?.backingScaleFactor ?? 2
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      if let rendered = SymbolImages.image(symbol, pointSize: 12, weight: .semibold, color: color, appearance: effectiveAppearance,
                                           scale: scale) {
        let box = CGRect(x: label.frame.maxX + Self.gap, y: 0, width: Self.symbolBox, height: bounds.height)
        glyph.frame = CGRect(origin: rendered.origin(centeredIn: box, scale: scale), size: rendered.size)
        rendered.apply(to: glyph)
        glyph.isHidden = false
      } else {
        glyph.isHidden = true
      }
      CATransaction.commit()
    }
  }
}

/// The sidebar's drop slot (design rule G8): 2 pt dashed, 4 on and 6 off, round caps; r9, 1 pt inside a pill's r10 (concentric).
/// Lit while it stands for the place a release drops at, as the column's slot is (`TabRow`'s drop outline: the accent
/// whole, on its 12 % fill); unlit, the accent at half and no fill.
@MainActor
final class StripDropSlot: NSView {
  /// The column's own outline (`DropOutline`: its dashes, its lit fill, its continuous corners), not a copy of it.
  private let outline = DropOutline()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.addSublayer(outline.layer)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }

  var accent: NSColor = .controlAccentColor { didSet { if accent != oldValue { needsLayout = true } } }
  var lit = false { didSet { if lit != oldValue { needsLayout = true } } }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    outline.update(bounds, in: bounds, color: accent, lit: lit, appearance: effectiveAppearance)
    CATransaction.commit()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    needsLayout = true
  }
}

extension SidebarStripItem {
  var rootPage: BrowserTab? {
    switch self {
    case .page(let tab, _), .side(let tab, _), .pinned(let tab, _): return tab
    case .folder: return nil
    }
  }
}

/// A drop area of the strip while a page is dragged (design rule G8): the favorites' tile at the well's end (a star), the Pinned
/// section's at the pills' start (the pin and "Pin"), as the column's (`Favorites.DropArea`, `PinDropArea`): the dashed
/// outline in the accent at 50 %, lit (the accent, its 12 % fill) while the page is over it; the glyph and word in the
/// accent. Drawn only: the drop is the strip's drag (`StripDrag.favoritesTarget`, `pinTarget`).
@MainActor
final class StripDropTile: NSView {
  private let symbol: String
  private let outline = DropOutline()
  private let glyph = StillLayer()
  private let label: Label?
  private var lit = false
  private var accent: NSColor = .controlAccentColor
  private var radius: CGFloat = 9

  init(symbol: String, title: String?, identifier: String) {
    self.symbol = symbol
    label = title.map { Label(labelWithString: $0) }
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(outline.layer)
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    if let label {
      DewType.track(label, 13, weight: .medium)
      label.lineBreakMode = .byClipping
      addSubview(label)
    }
    isHidden = true
    ViewAnchors.tag(self, identifier)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }

  /// Glyph 12 pt, then the word 5 pt after it, 10 pt in on each side.
  var fittingWidth: CGFloat {
    guard let label else { return 30 }
    return 10 + 12 + 5 + ceil(label.intrinsicContentSize.width) + 10
  }

  func show(lit: Bool, accent: NSColor, cornerRadius: CGFloat) {
    guard lit != self.lit || accent != self.accent || cornerRadius != radius else { return }
    self.lit = lit
    self.accent = accent
    radius = cornerRadius
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let ink = accent.opacity(lit ? 1 : 0.8)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    outline.update(bounds, in: bounds, color: accent, lit: lit, cornerRadius: radius, appearance: appearance)
    let size: CGFloat = label == nil ? 11 : 12
    if let rendered = SymbolImages.image(symbol, pointSize: size, weight: .semibold, color: ink, appearance: appearance, scale: scale) {
      let box = label == nil ? bounds : CGRect(x: 10, y: 0, width: 12, height: bounds.height)
      glyph.frame = CGRect(origin: rendered.origin(centeredIn: box, scale: scale), size: rendered.size)
      rendered.apply(to: glyph)
      glyph.isHidden = false
    } else {
      glyph.isHidden = true
    }
    CATransaction.commit()
    if let label {
      label.textColor = ink
      let h = ceil(label.intrinsicContentSize.height)
      label.frame = CGRect(x: 10 + 12 + 5, y: ((bounds.height - h) / 2).rounded(), width: max(0, bounds.width - 27 - 8), height: h)
    }
  }
}

private extension StripPills {
  /// The press can be in a drawer or list even when the first drag sample is already on sticky Pin (2026-12-07).
  func holdsStuckPickup(in space: NSView) -> Bool {
    let press = drag.lifted?.homeStart ?? drag.pointer
    return stuckFootprint.contains(convert(press, from: space)) && stuckFootprint.contains(convert(drag.pointer, from: space))
  }
}

/// What the pointer is over now, for hover looks whose views move under a still pointer (a scroll, a glide), which hears
/// no enter or exit: one hit test, from the window's own content.
@MainActor
enum StripPointer {
  /// The front-most view under the pointer in `window`: nil off it, or with another window over it there.
  static func hit(in window: NSWindow?) -> NSView? {
    guard let window, window.isVisible, let content = window.contentView else { return nil }
    let screen = NSEvent.mouseLocation
    guard NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0) == window.windowNumber else { return nil }
    let point = window.convertPoint(fromScreen: screen)
    return content.hitTest(content.superview.map { $0.convert(point, from: nil) } ?? point)
  }

  /// `hit` is `view` or inside it.
  static func isOver(_ view: NSView, hit: NSView?) -> Bool { hit.map { $0 === view || $0.isDescendant(of: view) } ?? false }
}
