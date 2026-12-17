import AppKit
import Observation
import os
import DewCore

final class TabListNSTableView: NSTableView {
  override var acceptsFirstResponder: Bool { false }

  /// On, the table, its rows and its cells leave the accessibility tree, with nothing of theirs handed up. Off by
  /// default: the tree shows the list.
  var flattensAccessibility = false
  override func isAccessibilityElement() -> Bool { flattensAccessibility ? false : super.isAccessibilityElement() }
  /// Flattened: no children, not even AppKit's column elements, which an ignored table would hand up.
  override func accessibilityChildren() -> [Any]? {
    guard flattensAccessibility else { return super.accessibilityChildren() }
    return []
  }

  /// Right-click where there's no page, folder or divider (a section's label, the New Page row, a drop area): New Page,
  /// New Folder (`SidebarEmptySpaceMenu`).
  // Pointer action: list-right-click
  override func menu(for event: NSEvent) -> NSMenu? {
    let index = row(at: convert(event.locationInWindow, from: nil))
    if let controller = delegate as? TabListController, controller.isEmptySpace(row: index, in: self) {
      return controller.emptySpaceMenu()
    }
    return super.menu(for: event)
  }

  /// A click where there's no page, folder, divider or button (no row, a drop area, the lock line): empty chrome, which
  /// under Modern leaves the page's field (`EmptyChromeClick`) once the table's own tracking is done.
  // Pointer action: empty-chrome-click
  override func mouseDown(with event: NSEvent) {
    let index = row(at: convert(event.locationInWindow, from: nil))
    // Pointer action: empty-chrome-click
    let blank = event.clickCount == 1 && (delegate as? TabListController)?.isBlankSpace(row: index, in: self) == true
    super.mouseDown(with: event)
    if blank, let window { EmptyChromeClick.clicked(in: window) }
  }

  /// Row updates re-apply the table's size, often unchanged. AppKit then still tells every descendant that its
  /// geometry in the window changed, so an unchanged size stops here.
  override func setFrameSize(_ newSize: NSSize) {
    guard newSize != frame.size else { return }
    let widthChanged = newSize.width != frame.width
    super.setFrameSize(newSize)
    if widthChanged { (delegate as? TabListController)?.tableWidthChanged(self) }
  }
  /// The list starts at its clip view's top. Resized with the clip as a drag's Side section came and went, AppKit left it
  /// a fraction of a point off (-0.47 pt): a page revealed at the top then scrolled the list half a point past it, and
  /// the next tile (a drag's start) jumped it back.
  override func setFrameOrigin(_ newOrigin: NSPoint) { super.setFrameOrigin(.zero) }
  override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }

  // Launch tally (`DEW_LAUNCH_MARKS=1`): the table's tiling and its layout pass (where its rows and cells are made).
  override func tile() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabList.tile", launchTally) }
    super.tile()
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabList.tableLayout", launchTally) }
    SidebarCellCounters.tableLayouts += 1
    super.layout()
  }

  /// While set, nothing of the table is in view, so inserting, scrolling and resizing make no rows
  /// (`TabListController.setWorkspace`: the list swaps its rows and scrolls to the active page, then prepares the rows
  /// in view once). A pointer area on the table (`.inVisibleRect`) would go empty too: the list's is on its container
  /// (`TabListController.trackPointer`).
  var holdsContent = false
  /// A dragged page's edge scroll reads the rows' height, not the frame (`TabListController.scrollRoomHeight`): the
  /// sidebar sets it.
  var scrollsByRows = false
  /// Through a switch's own row changes and height notes only (`TabListController.giveRowsInPlace`, and the Side drop
  /// area's height while held, `placeSideSection`), the rows of the views it keeps are in view, so those updates leave
  /// the views in view; before and after them nothing is, as above.
  /// Views an update puts out of view AppKit takes off on a timer, into the reuse queue, and when that timer came before
  /// the list's layout pass (`finishSwitchScroll`), every kept view left the window and joined it again (2 to 4 switches
  /// in 6 in the sidebar E2E). `DEW_SIDEBAR_SWITCH_OFF=keptrect`: nothing in view through them either, as before.
  var keptRowsRect: NSRect?
  override var visibleRect: NSRect {
    holdsContent && !SidebarSwitchFixes.off.contains("hide") ? (keptRowsRect ?? .zero) : super.visibleRect
  }
  override func prepareContent(in rect: NSRect) {
    guard !holdsContent else { return }
    super.prepareContent(in: rect)
  }
}

/// The list in two parts, top to bottom: Shared and Main, then the Side section, which starts right under Main or sits
/// on the list's bottom edge as tall as its pages, growing up to 70 % of the window's height (`SideSectionPlacement`).
/// Each part is a scroll view and, under it, a copy of the part's New Page row while
/// that row is pinned to the part's bottom edge (`StickyCreatePageRow`). The scroll view then ends at
/// the copy's top, so the pages behind it can't be hovered or clicked. The pages fade to 10 % over a scroll view's last
/// 5 pt, so above the pinned row too, and the row itself only where it hangs past its part's
/// bottom edge.
/// It reaches `bleed` past the tab column on both sides (`TabColumnView`), with the rows inset back to the column's edges
/// (the scroll views' content insets): a selected page's emboss shadow shows beyond its pill's right edge, as a favorite
/// tile's does, instead of being cut off by the scroll view.
final class TabListContainerView: NSView {
  /// The room on each side, `EmbossedEdges.shadowReach`.
  static let bleed = EmbossMetrics.shadowReach

  struct StickyPlace: Equatable {
    var section: TabListSection
    /// From the top edge of the part it's pinned in (the list's for the Main part).
    var top: CGFloat
    var height: CGFloat
    /// Structural height without a hover- or drag-revealed lock drop area (`baseHeight == height` when collapsed).
    var baseHeight: CGFloat? = nil
    /// Height of the stuck section title ("Main") pinned above the drop clip and anchored unit (0 when no title).
    var titleHeight: CGFloat = 0
    /// Height of the solid "Drop here to lock" box when revealed inside the stuck header (0 when collapsed).
    var dropHeight: CGFloat = 0
    /// True when the stuck Main unit is morphed in-place into "Drop here to pin" + "Main here" during a drag (0 pt shift).
    var pinDrag: Bool = false
    /// True during any drag so the stuck unit hides "+ New Page" consistently even for pinned-page or Quick drags.
    var dragging: Bool = false
    /// Vertical push-down applied to `stickyLabel` and `scroll` (`height - baseHeight`, 0 when collapsed).
    var revealShift: CGFloat { baseHeight.map { max(0, height - $0) } ?? 0 }
  }

  /// One shared Core Animation glide for every lock-drop reveal and collapse across all four states (with/without
  /// "Main" × unscrolled/scrolled): solid box, constant full height, constant opacity 1.0, flipped view space (+y down).
  static func pinDropGlide(_ layer: CALayer, from dy: CGFloat, key: String = "dew.lockDrop.slide") {
    layer.removeAnimation(forKey: key)
    guard abs(dy) > 0.5 else { return }
    let slide = CABasicAnimation(keyPath: "position")
    slide.isAdditive = true
    slide.fromValue = NSValue(point: NSPoint(x: 0, y: dy))
    slide.toValue = NSValue(point: .zero)
    slide.duration = Motion.duration(0.22)
    slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
    layer.add(slide, forKey: key)
  }

  /// Flipped clip host for `stickyDrop` so the solid drop box emerges strictly below `stickyTitle` (works in both Dew and DewApp).
  fileprivate final class PinDropClipView: NSView {
    override var isFlipped: Bool { true }
  }

  /// One part of the list: its scroll view, the copy of its pinned New Page row, and the copy of the section label stuck
  /// on its top edge (`StickySectionHeader`).
  @MainActor final class Part {
    let scroll: NSScrollView
    fileprivate let stickyRow = RowHost()
    /// Clipped box right under `stickyTitle` (or at y = 0 without a title) hosting the solid `stickyDrop` view.
    fileprivate let stickyDropClip = PinDropClipView()
    fileprivate let stickyDrop = RowHost()
    fileprivate let stickyLabel = RowHost()
    /// Stationary "Main" title above `stickyDropClip` so the drop box glides cleanly out from underneath "Main".
    fileprivate let stickyTitle = RowHost()
    fileprivate let pagesFade = CAGradientLayer()
    fileprivate var topFade: CGFloat = 0
    fileprivate let stickyRowFade = CAGradientLayer()
    fileprivate var labelCollapseWork: DispatchWorkItem?
    /// Vertical push-down currently applied to `scroll` while `stickyDropClip` is expanded so scrolled pages glide down
    /// and up together with the hairline instead of being covered.
    fileprivate(set) var scrollShift: CGFloat = 0 {
      // The pages it pushes under the part's bottom edge can scroll back up into view: as much room under the list's
      // end (a page picked up low stays above the Side section, `DragStartShift`). Gone again, the list back within it.
      didSet {
        pushClamp = 0
        guard scroll.contentInsets.bottom != scrollShift else { return }
        // From where the list was before the inset changed: AppKit may put it back within its range itself.
        let clip = scroll.contentView, before = clip.bounds.minY
        scroll.contentInsets.bottom = scrollShift
        guard scrollShift < oldValue else { return }
        let within = clip.constrainBoundsRect(clip.bounds).origin
        guard abs(within.y - before) > 0.01 else { return }
        pushClamp = before - within.y
        clip.scroll(to: within)
        scroll.reflectScrolledClipView(clip)
      }
    }
    /// How far the last change of `scrollShift` put the list back within its range: its pages moved down that much.
    fileprivate var pushClamp: CGFloat = 0
    /// `scrollShift` as drawn now, with its glide (`setLabel`).
    var shownScrollShift: CGFloat { scrollShift + TabListContainerView.slideOffset(of: scroll.layer, key: "dew.lockDrop.scroll") }
    fileprivate(set) var sticky: StickyPlace?
    /// The section label stuck on the part's top edge (`top` negative while the next one pushes it out).
    fileprivate(set) var label: StickyPlace?
    /// The part's frame in the list.
    fileprivate(set) var frame: NSRect = .zero

    /// Read-only layers for E2E mid-flight verification of the stuck lock-drop glide.
    var pinDropLayers: (drop: CALayer?, clip: CALayer?, label: CALayer?, titleMinY: CGFloat?) {
      (stickyDrop.layer, stickyDropClip.layer, stickyLabel.layer, stickyTitle.isHidden ? nil : stickyTitle.frame.minY)
    }

    fileprivate init(scroll: NSScrollView) { self.scroll = scroll }
  }

  /// Shared and Main (everything when there's no Side section).
  let main: Part
  /// The Side section, under `main`.
  let side: Part
  /// The Main part's scroll view.
  var scroll: NSScrollView { main.scroll }
  /// The Main part's pinned row.
  var sticky: StickyPlace? { main.sticky }
  /// The Side part's top edge from the list's, nil while there's no Side section (`main` takes the whole list).
  private(set) var sideTop: CGFloat?
  /// Called when the list's size changes (the controller places the Side section and re-reads the pins).
  var onResize: (() -> Void)?

  init(scroll: NSScrollView, sideScroll: NSScrollView) {
    main = Part(scroll: scroll)
    side = Part(scroll: sideScroll)
    super.init(frame: .zero)
    clipsToBounds = true
    for part in [main, side] {
      part.scroll.wantsLayer = true
      addSubview(part.scroll)
      part.stickyRow.prepare()
      part.stickyRow.wantsLayer = true
      part.stickyRow.isHidden = true
      addSubview(part.stickyRow)
      part.stickyDropClip.wantsLayer = true
      part.stickyDropClip.clipsToBounds = true
      part.stickyDropClip.isHidden = true
      part.stickyDrop.prepare()
      part.stickyDrop.wantsLayer = true
      part.stickyDropClip.addSubview(part.stickyDrop)
      addSubview(part.stickyDropClip)
      for copy in [part.stickyLabel, part.stickyTitle] {
        copy.prepare()
        copy.wantsLayer = true
        copy.isHidden = true
        addSubview(copy)
      }
    }
    side.scroll.isHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// E2E only: every list held at this height whatever its window gives it, as a list still coming up at launch is.
  /// Nil as shipped.
  static var heldHeightForTests: CGFloat?
  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(Self.heldHeightForTests.map { NSSize(width: newSize.width, height: $0) } ?? newSize)
  }

  /// `content` makes the copy's view for a section; it's made again each time a row pins, so the copy never starts out
  /// hovered.
  func setSticky(_ new: StickyPlace?, in part: Part, content: (TabListSection) -> RowContent) {
    guard new != part.sticky else { return }
    // A new identity: a copy hidden while hovered would otherwise come back hovered.
    if let new, new.section != part.sticky?.section || new.height != part.sticky?.height {
      part.stickyRow.setFresh(content(new.section))
    }
    part.sticky = new
    // A slide still in flight went to the old place: the row is in its new one at once, unless a row change slides it
    // there from where it was drawn (`slideStickyRows`).
    part.stickyRow.layer?.removeAnimation(forKey: "dew.slide")
    place()
  }

  /// Sticks a copy of a section's label on `part`'s top edge, or takes it away. When only the lock-drop reveal changes
  /// on an already-stuck Main unit (same `section`, `baseHeight`, and `titleHeight`), runs one synchronous Core
  /// Animation glide (`pinDropGlide`) on `stickyDrop`, `stickyLabel`, and `scroll` in a single `CATransaction`,
  /// identical to the unscrolled table glide.
  func setLabel(_ new: StickyPlace?, in part: Part, animated: Bool = false,
                titleContent: (() -> RowContent)? = nil,
                dropContent: (() -> RowContent)? = nil,
                content: (TabListSection) -> RowContent) {
    guard new != part.label else { return }
    part.labelCollapseWork?.cancel()
    part.labelCollapseWork = nil
    let old = part.label
    let inPlaceResize = old != nil && new != nil && old?.section == new?.section
      && old?.baseHeight != nil && old?.baseHeight == new?.baseHeight
      && old?.titleHeight == new?.titleHeight && old?.pinDrag == new?.pinDrag && old?.dragging == new?.dragging
    let unitHeightChanged = old.map { ($0.height - $0.titleHeight - $0.dropHeight) != (new.map { $0.height - $0.titleHeight - $0.dropHeight } ?? 0) } ?? true
    let modeChanged = old?.pinDrag != new?.pinDrag || old?.dragging != new?.dragging
    if let new, !inPlaceResize || unitHeightChanged || modeChanged {
      let onlyModeChanged = old != nil && old?.section == new.section
        && old?.baseHeight != nil && old?.baseHeight == new.baseHeight
        && old?.titleHeight == new.titleHeight && !unitHeightChanged && modeChanged
      if onlyModeChanged {
        part.stickyLabel.update(content(new.section))
      } else if !inPlaceResize || new.section != old?.section || unitHeightChanged || modeChanged {
        part.stickyLabel.setFresh(content(new.section))
      }
    }
    if let new, new.titleHeight > 0, let titleContent {
      if !inPlaceResize || old?.titleHeight != new.titleHeight || old?.section != new.section {
        part.stickyTitle.setFresh(titleContent())
      }
    } else if new == nil || new?.titleHeight == 0 {
      part.stickyTitle.clear()
    }
    if let new, new.dropHeight > 0, let dropContent {
      if old?.dropHeight != new.dropHeight || !inPlaceResize {
        part.stickyDrop.setFresh(dropContent())
      }
    } else if !inPlaceResize {
      part.stickyDrop.clear()
    }
    part.label = new
    if inPlaceResize, animated, !part.scroll.isHidden, let old, let new {
      let frame = part.frame
      let w = max(0, frame.width - 2 * Self.bleed)
      let oldShift = part.scrollShift + Self.slideOffset(of: part.scroll.layer, key: "dew.lockDrop.scroll")
      let newShift = new.revealShift
      let scrollHeight = part.sticky.map { max(0, $0.top) } ?? frame.height
      let unitH = max(0, new.height - new.titleHeight - new.dropHeight)
      let titleH = new.titleHeight
      let duration = Motion.duration(0.22)

      CATransaction.begin()
      CATransaction.setDisableActions(true)
      // Stationary "Main" title on top.
      if titleH > 0 {
        part.stickyTitle.frame = NSRect(x: Self.bleed, y: frame.minY + new.top, width: w, height: titleH)
        part.stickyTitle.isHidden = false
      } else {
        part.stickyTitle.isHidden = true
      }
      // Solid drop box inside its clip right under "Main" / workspace title.
      if new.dropHeight > 0 {
        // Expanding: glide solid drop box DOWN from -dropHeight (or current mid-collapse y) -> 0.
        let startY: CGFloat = part.stickyDropClip.isHidden
          ? -new.dropHeight
          : part.stickyDrop.frame.minY + Self.slideOffset(of: part.stickyDrop.layer, key: "dew.lockDrop.slide")
        part.stickyDropClip.frame = NSRect(x: Self.bleed, y: frame.minY + new.top + titleH, width: w, height: new.dropHeight)
        part.stickyDropClip.isHidden = false
        part.stickyDrop.frame = NSRect(x: 0, y: 0, width: w, height: new.dropHeight)
        part.stickyDrop.layoutSubtreeIfNeeded()
        if let dropLayer = part.stickyDrop.layer {
          Self.pinDropGlide(dropLayer, from: startY)
        }
      } else if old.dropHeight > 0 {
        // Collapsing: keep clip visible and glide solid drop box UP from 0 -> -old.dropHeight, then hide.
        part.stickyDropClip.frame = NSRect(x: Self.bleed, y: frame.minY + new.top + titleH, width: w, height: old.dropHeight)
        part.stickyDropClip.isHidden = false
        let curDropOffset = Self.slideOffset(of: part.stickyDrop.layer, key: "dew.lockDrop.slide")
        part.stickyDrop.frame = NSRect(x: 0, y: -old.dropHeight, width: w, height: old.dropHeight)
        if let dropLayer = part.stickyDrop.layer {
          Self.pinDropGlide(dropLayer, from: old.dropHeight + curDropOffset)
        }
        let work = DispatchWorkItem { [weak part] in
          MainActor.assumeIsolated {
            guard let part, part.label == new else { return }
            part.labelCollapseWork = nil
            part.stickyDropClip.isHidden = true
            part.stickyDrop.clear()
          }
        }
        part.labelCollapseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02, execute: work)
      }
      // Anchored unit (hairline + New Page) glides in 100% lockstep with `scroll` via bottom-aligned travel `oldShift - newShift`.
      let labelY = frame.minY + new.top + titleH + new.dropHeight
      part.stickyLabel.frame = NSRect(x: Self.bleed, y: labelY, width: w, height: unitH)
      part.stickyLabel.isHidden = false
      if let labelLayer = part.stickyLabel.layer {
        Self.pinDropGlide(labelLayer, from: oldShift - newShift, key: "dew.lockDrop.label")
      }
      // Scrolled pages glide down/up in the exact same CATransaction.
      part.scrollShift = newShift
      part.scroll.frame = NSRect(x: 0, y: frame.minY + newShift, width: frame.width, height: scrollHeight)
      updatePagesFade(in: part)
      if let scrollLayer = part.scroll.layer {
        // Less what putting the list back within its range moved the pages already (scrolled into the room under its end).
        Self.pinDropGlide(scrollLayer, from: oldShift - newShift - part.pushClamp, key: "dew.lockDrop.scroll")
      }
      CATransaction.commit()
      return
    }
    place()
  }

  /// Takes the copies away: they're made again for the rows that stick or sticky next (`setSticky`, `setLabel`). A copy
  /// holds the workspace it was made for (its line's Tidy and Clear), and another workspace's list can sticky or stick
  /// its unit in the same place at the same height, which would keep the copy: Clear on it would close the pages of
  /// the workspace shown before.
  func dropCopies() {
    for part in [main, side] {
      part.labelCollapseWork?.cancel()
      part.labelCollapseWork = nil
      part.scrollShift = 0
      part.scroll.layer?.removeAnimation(forKey: "dew.lockDrop.scroll")
      part.stickyLabel.layer?.removeAnimation(forKey: "dew.lockDrop.label")
      part.stickyDrop.layer?.removeAnimation(forKey: "dew.lockDrop.slide")
      part.stickyDrop.clear()
      part.stickyTitle.clear()
      part.sticky = nil
      part.label = nil
      part.stickyRow.layer?.removeAnimation(forKey: "dew.slide")
    }
    place()
  }

  /// Where `part`'s stuck label ends, from its top edge (0 without one): the rows above it are hidden under it.
  func labelBottom(in part: Part) -> CGFloat { part.label.map { max(0, $0.top + $0.height) } ?? 0 }

  /// Where one of the list's scroll views shows its pages, in window coordinates: its frame without the strip under its
  /// stuck section label, where the pages going under the label are hidden (`place`). Nil: not one of this list's.
  func pagesArea(of scroll: NSScrollView) -> NSRect? {
    guard let part = [main, side].first(where: { $0.scroll === scroll }), !scroll.isHidden else { return nil }
    let hidden = min(labelBottom(in: part), part.frame.height)
    let visibleHeight = part.sticky.map { max(0, $0.top) } ?? part.frame.height
    let area = NSRect(x: part.frame.minX, y: part.frame.minY + (isFlipped ? hidden : 0), width: part.frame.width,
                      height: max(0, visibleHeight - hidden))
    return convert(area, to: nil)
  }

  /// Moves the Side part's top edge (nil: no Side section). `animated` slides it from where it's drawn, with the rows
  /// that moved above it (the tables' 0.1 s ease-in-out, or 0.22 s ease-out during a lock-drop reveal), instead of
  /// jumping there; otherwise it's there at once, a slide still in flight included.
  func setSideTop(_ top: CGFloat?, animated: Bool, smoothPinDrop: Bool = false) {
    guard top != sideTop else { return }
    let from = sideTop.map { $0 + Self.slideOffset(of: side.scroll.layer) }
    sideTop = top
    place()
    // The pinned row moves with the part (a row change slides it from where it was drawn, `slideStickyRows`).
    for layer in [side.scroll.layer, side.stickyRow.layer] { layer?.removeAnimation(forKey: "dew.slide") }
    guard animated, let from, let top, abs(from - top) > 0.5, let layer = side.scroll.layer else { return }
    Self.slide(layer, by: from - top, smoothPinDrop: smoothPinDrop)
  }

  /// Ends the slides still in flight (the Side part's and the pinned rows'): a row change without animation (another
  /// workspace, a drop) puts everything in its place at once, even where that place didn't change.
  func endSlides() {
    for layer in [side.scroll.layer, main.stickyRow.layer, side.stickyRow.layer] { layer?.removeAnimation(forKey: "dew.slide") }
  }

  /// Where the parts' pinned New Page rows are drawn, Main's then the Side section's (top edges in the list, with any
  /// slide still in flight; nil where nothing is pinned): read before a row change for `slideStickyRows(from:)`.
  var stickyRowTops: [CGFloat?] {
    [main, side].map { $0.stickyRow.isHidden ? nil : $0.stickyRow.frame.minY + Self.slideOffset(of: $0.stickyRow.layer) }
  }

  /// How far a slide still in flight draws `layer` from its place, 0 without one.
  private static func slideOffset(of layer: CALayer?, key: String = "dew.slide") -> CGFloat {
    guard let layer, layer.animation(forKey: key) != nil, let shown = layer.presentation() else { return 0 }
    return shown.position.y - layer.position.y
  }

  /// Slides each pinned row from where it was before a row change (`stickyRowTops`) to its place now, with the rows (the
  /// tables' 0.1 s ease-in-out, or 0.22 s ease-out during a lock-drop reveal). Each by its own move, not the Side part's:
  /// Main's sits on Main's bottom edge, right above the Side section, and the Side section's stays where its part's edge is
  /// as the part moves.
  func slideStickyRows(from oldTops: [CGFloat?], smoothPinDrop: Bool = false) {
    for (part, oldTop) in zip([main, side], oldTops) {
      guard let oldTop, let sticky = part.sticky, !part.stickyRow.isHidden, let layer = part.stickyRow.layer else { continue }
      let dy = oldTop - part.stickyRow.frame.minY
      guard abs(dy) > 0.5 else { continue }
      Self.slide(layer, by: dy, smoothPinDrop: smoothPinDrop)
      lastStickyRowSlides[sticky.section] = dy
    }
  }

  /// The last slide of each section's pinned row (its start offset in points; tests check them load-independently).
  private(set) var lastStickyRowSlides: [TabListSection: CGFloat] = [:]

  /// Draws `layer` `dy` points from its place (where it was), then slides it into its place.
  private static func slide(_ layer: CALayer, by dy: CGFloat, smoothPinDrop: Bool = false) {
    let slide = CABasicAnimation(keyPath: "position")
    slide.isAdditive = true
    slide.fromValue = NSValue(point: NSPoint(x: 0, y: dy))
    slide.toValue = NSValue(point: .zero)
    slide.duration = Motion.duration(smoothPinDrop ? 0.22 : 0.1)
    slide.timingFunction = smoothPinDrop ? CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                                          : CAMediaTimingFunction(name: .easeInEaseOut)
    layer.add(slide, forKey: "dew.slide")
  }

  /// The parts take the new size first: the controller reads the pins against their heights. Read against the old
  /// ones, a sticky that came out the same stayed where it was, and a list that grew in one step (at launch, or a workspace
  /// without favorites after one with them) stopped at its old bottom edge with the New Page row under it.
  override func resizeSubviews(withOldSize oldSize: NSSize) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabList.containerResize", launchTally) }
    let width = tableWidth
    if oldSize.height == bounds.height, width == main.frame.width, width != bounds.width { return }
    place()
    onResize?()
  }

  /// Called after each layout pass, once the list has its size for it (a workspace switch finishes there,
  /// `TabListController.finishSwitchScroll`).
  var onLayout: (() -> Void)?
  override func layout() {
    SidebarCellCounters.listLayouts += 1
    super.layout()
    onLayout?()
  }

  /// The Side section's mark is measured on the window: placed again once the list is in one.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    onResize?()
  }

  /// The pinned rows aren't inside the scroll views: wheel and trackpad scrolls over one (passed up from its view)
  /// scroll its part.
  // Pointer action: none — a scroll over the pinned rows goes to the list
  override func scrollWheel(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let part = sideTop.map { point.y >= $0 } == true ? side : main
    part.scroll.scrollWheel(with: event)
  }

  // The container clips the tables. Reflow their rows only when the drag outgrows them,
  // then use the exact width on release, even when the last drag event matched mouse-up.
  private var tableWidth: CGFloat {
    let width = bounds.width
    guard let mainWindow = window as? MainWindow, mainWindow.isResizingDivider, width != main.frame.width else { return width }
    mainWindow.onDividerRelease(self) { list in
      list.place()
      list.onResize?()
    }
    return width > main.frame.width ? max(width, Metrics.sidebarMaxWidth) : main.frame.width
  }

  private func place() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let split = sideTop.map { min(max(0, $0), bounds.height) }
    let width = tableWidth
    main.frame = NSRect(x: 0, y: 0, width: width, height: split ?? bounds.height)
    side.frame = NSRect(x: 0, y: split ?? bounds.height, width: width, height: split.map { bounds.height - $0 } ?? 0)
    side.scroll.isHidden = split == nil
    place(main)
    place(side)
  }

  private func place(_ part: Part) {
    let frame = part.frame
    let w = max(0, frame.width - 2 * Self.bleed)
    let shift: CGFloat = !part.scroll.isHidden ? (part.label?.revealShift ?? 0) : 0
    let shiftChanged = abs(shift - part.scrollShift) > 0.5 || part.label == nil
    part.scrollShift = shift
    if shiftChanged {
      part.scroll.layer?.removeAnimation(forKey: "dew.lockDrop.scroll")
      part.stickyLabel.layer?.removeAnimation(forKey: "dew.lockDrop.label")
      part.stickyDrop.layer?.removeAnimation(forKey: "dew.lockDrop.slide")
    }
    if let sticky = part.sticky, !part.scroll.isHidden {
      part.scroll.frame = NSRect(x: 0, y: frame.minY + shift, width: frame.width, height: max(0, sticky.top))
      part.stickyRow.frame = NSRect(x: Self.bleed, y: frame.minY + sticky.top, width: w, height: sticky.height)
      part.stickyRow.isHidden = false
      // Partly below the part's bottom edge (a part shorter than the row): it fades out there like a page.
      Self.fade(part.stickyRow, with: part.stickyRowFade,
                above: sticky.top + sticky.height > frame.height + 0.5 ? frame.height - sticky.top : nil)
    } else {
      part.scroll.frame = NSRect(x: 0, y: frame.minY + shift, width: frame.width, height: frame.height)
      part.stickyRow.isHidden = true
    }
    // The stuck label over the scroll view's top: stationary title ("Main"), clipped drop box, and anchored unit.
    if let label = part.label, !part.scroll.isHidden {
      let titleH = label.titleHeight
      let dropH = label.dropHeight
      let unitH = max(0, label.height - titleH - dropH)
      if titleH > 0 {
        part.stickyTitle.frame = NSRect(x: Self.bleed, y: frame.minY + label.top, width: w, height: titleH)
        part.stickyTitle.isHidden = false
      } else {
        part.stickyTitle.isHidden = true
      }
      if dropH > 0 {
        part.stickyDropClip.frame = NSRect(x: Self.bleed, y: frame.minY + label.top + titleH, width: w, height: dropH)
        part.stickyDrop.frame = NSRect(x: 0, y: 0, width: w, height: dropH)
        part.stickyDropClip.isHidden = false
      } else if part.labelCollapseWork == nil {
        part.stickyDropClip.isHidden = true
      }
      part.stickyLabel.frame = NSRect(x: Self.bleed, y: frame.minY + label.top + titleH + dropH, width: w, height: unitH)
      part.stickyLabel.isHidden = false
    } else {
      part.stickyTitle.isHidden = true
      part.stickyDropClip.isHidden = true
      part.stickyLabel.isHidden = true
    }
    updatePagesFade(in: part)
  }

  /// Pages scroll directly under the workspace title until a label sticks. Their fade grows over the first
  /// 5 pt of scroll, even when neither the label nor the pinned New Page row changes.
  fileprivate func updatePagesFade(in part: Part, scrolling: Bool = false) {
    let shift = part.scrollShift
    let top = max(0, labelBottom(in: part) - shift)
    let length = top > 0 ? 5 : min(5, max(0, part.scroll.contentView.bounds.minY))
    guard !scrolling || length != part.topFade else { return }
    part.topFade = length
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    Self.fade(part.scroll, with: part.pagesFade, below: top, topFade: length,
              above: max(0, part.scroll.bounds.height - shift), clearTail: shift > 0.5)
    CATransaction.commit()
  }

  /// Masks `view` so its content fades to 10 % over the 5 pt above `edge` (from the view's top), and is hidden above
  /// `top`, fading in from 10 % over `topFade` points under it; or removes the mask. The gradient runs from the
  /// top edge: y = 1 in the layer's unit space, unless the layer is drawn flipped (the scroll view's is). Which way it
  /// runs is read from the view tree (`Shadow.runsDown`), not `contentsAreFlipped()`, which is only right once AppKit has
  /// flipped the view's layer in its window: a mask made before that ran upside down until the stuck label changed, the
  /// pages showing under the stuck line and New Page and the list's last rows hidden.
  private static func fade(_ view: NSView, with gradient: CAGradientLayer, below top: CGFloat = 0,
                           topFade: CGFloat = 0, above edge: CGFloat?, clearTail: Bool = false) {
    guard let layer = view.layer else { return }
    guard let edge, view.bounds.height > 0 else {
      if layer.mask != nil { layer.mask = nil }
      return
    }
    let height = view.bounds.height
    let flipped = Shadow.runsDown(layer)
    gradient.frame = view.bounds
    gradient.startPoint = CGPoint(x: 0.5, y: flipped ? 0 : 1)
    gradient.endPoint = CGPoint(x: 0.5, y: flipped ? 1 : 0)
    let clear = NSColor.clear.cgColor, faded = NSColor.black.withAlphaComponent(0.1).cgColor, opaque = NSColor.black.cgColor
    // Stops from the top, in points.
    var stops: [(CGFloat, CGColor)] = []
    if topFade > 0 {
      if top > 0 { stops += [(0, clear), (top, clear)] }
      stops += [(top, faded), (min(top + topFade, max(top, edge - 5)), opaque)]
    } else {
      stops += [(0, opaque)]
    }
    if clearTail, edge < height - 0.5 {
      // Scroll view shifted down during stuck lock-drop reveal: keep anything past `part`'s bottom edge completely clear.
      stops += [(max(stops.last?.0 ?? 0, edge - 5), opaque), (max(stops.last?.0 ?? 0, edge), faded),
                (max(stops.last?.0 ?? 0, edge), clear), (height, clear)]
    } else {
      stops += [(max(stops.last?.0 ?? 0, edge - 5), opaque), (max(stops.last?.0 ?? 0, edge), faded), (height, faded)]
    }
    gradient.colors = stops.map { $0.1 }
    gradient.locations = stops.map { NSNumber(value: Double(min(1, max(0, $0.0 / height)))) }
    if layer.mask !== gradient { layer.mask = gradient }
  }
}

@MainActor
final class TabListController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
  unowned let app: AppState
  var palette: Palette
  /// Shared and Main (every row when there's no Side section).
  weak var table: NSTableView?
  /// The Side section, from its New Side Page button (`SideSectionPlacement`).
  weak var sideTable: NSTableView?
  weak var container: TabListContainerView? {
    didSet {
      for part in [oldValue?.main, oldValue?.side].compactMap({ $0 }) {
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: part.scroll.contentView)
        NotificationCenter.default.removeObserver(self, name: NSScrollView.willStartLiveScrollNotification, object: part.scroll)
      }
      guard let container else { return }
      container.onLayout = { [weak self] in
        self?.finishSwitchScroll()
        self?.keepFrontInView()
      }
      container.onResize = { [weak self] in
        self?.placeSideSection(animated: false)
        self?.updateStickyRow()
        self?.scheduleHoverReconcile()
        self?.keepFrontInView()
      }
      for part in [container.main, container.side] {
        let clip = part.scroll.contentView
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(listScrolled), name: NSView.boundsDidChangeNotification, object: clip)
        NotificationCenter.default.addObserver(self, selector: #selector(liveScrollStarted), name: NSScrollView.willStartLiveScrollNotification, object: part.scroll)
      }
      watchPressesOnList()
    }
  }

  // MARK: Following the page in front

  /// Whether the list keeps the page in front in view as its height or rows change (`keepFrontInView`): from a hand-over
  /// (`setWorkspace`) or the page in front changing (`scrollToActive`), until the person scrolls the list, presses on it
  /// (a click, a drag's start, the scroller), or something else is scrolled to (`scrollRowToVisible`, a drag's edge
  /// scroll). `DEW_SIDEBAR_SWITCH_OFF=front`: never, as before.
  private(set) var followsFront = false
  /// From a hand-over until the page in front changes: the list rests as near its top as the page in front allows, where a
  /// launch at the list's full height puts it, so a list scrolled to its page while short comes back up once it has its
  /// height. After a change of the page in front, the offset is only held within the offsets that show it.
  private var restsAtTop = false
  /// A scroll to the page in front sliding (`scrollRowToVisible(animated:)`): the list follows from where it ends.
  private var frontScrollSliding = false

  private func startFollowing(handOver: Bool) {
    guard !SidebarSwitchFixes.off.contains("front") else { return }
    if handOver { restsAtTop = true } else if !followsFront { restsAtTop = false }
    followsFront = true
  }

  /// The person took the list over, or another row was scrolled to: it stays where it is from now on.
  func stopFollowing() {
    followsFront = false
    restsAtTop = false
  }

  /// While following, the list's offset is held within the offsets that show the page in front, below its section's stuck
  /// line and above the pinned New Page row (`scrollTarget(forRow:fromTop:)`): from a hand-over, as near its top as they
  /// allow (`restsAtTop`); after a change of the page in front, where it is if within them, so a page in front that moves
  /// in view (↑ / ↓, a click) never scrolls the list. A list too short for the row between the two shows the row's top
  /// under the stuck line: for the first page under the Clear line, the list's top. So a list scrolled to its page while
  /// short at launch (a window still coming up, as after an update's relaunch, would leave the page rows under the
  /// Clear line and New Page until a scroll) is where a launch at full height puts it once it has its height, a
  /// shorter window keeps the page in view, and rows coming in above it don't push it out. Called on every resize, layout
  /// pass and row change: a scroll only when the offset is outside those offsets, nothing laid out.
  private func keepFrontInView() {
    guard let (table, y) = followTarget() else { return }
    SidebarCellCounters.frontFollows += 1
    table.scroll(NSPoint(x: 0, y: max(0, y)))
  }

  /// Where following takes the list now (`keepFrontInView`), nil when it stays.
  private func followTarget() -> (table: NSTableView, y: CGFloat)? {
    guard followsFront, !frontScrollSliding, !pendingSwitchScroll, pinDropReveal == .none, app.sidebar.tabDrag == nil,
          container?.window != nil, let active = workspace?.activeTab, let i = rowIndex(ofTab: active.id) else { return nil }
    return scrollTarget(forRow: i, fromTop: restsAtTop)
  }

  /// In a row pass whose rows slide, once `table` has its new rows and before their slides are set: following scrolls
  /// here, so the slides start where each row was drawn, the scroll in them (`animateRowLayers(scrolledBy:)`). A page
  /// opened above the page in front then holds the page in front still and lifts the rows above it; scrolled after the
  /// slides were set, the rows the pass slid jumped up and slid back down. How far the list moved, 0 when it stays.
  private func followInPass(_ table: NSTableView) -> CGFloat {
    guard let (target, y) = followTarget(), target === table,
          let clip = table.enclosingScrollView?.contentView else { return 0 }
    SidebarCellCounters.frontFollows += 1
    let before = clip.bounds.minY
    table.scroll(NSPoint(x: 0, y: max(0, y)))
    return clip.bounds.minY - before
  }

  /// A trackpad scroll or the scroller's knob taken: the person's scroll.
  @objc private func liveScrollStarted(_ note: Notification) { stopFollowing() }

  /// A press on the list (a click on a row or a folder, a drag's start, the scroller) or a wheel's or trackpad's scroll up
  /// or down over it ends following: a folder opened above the page in front doesn't scroll the list away from it. A
  /// sideways swipe (a workspace switch) doesn't.
  private func watchPressesOnList() {
    Self.watched = Self.watched.filter { $0.controller != nil && $0.controller !== self } + [Weak(self)]
    guard Self.pressMonitor == nil else { return }
    let kinds: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
    // Pointer action: none — a press or scroll on the list ends following the page in front
    Self.pressMonitor = NSEvent.addLocalMonitorForEvents(matching: kinds) { event in
      nonisolated(unsafe) let event = event
      MainActor.assumeIsolated {
        guard event.type != .scrollWheel || abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return }
        for case let list? in TabListController.watched.map(\.controller) where list.followsFront {
          guard let container = list.container, event.window === container.window,
                container.bounds.contains(container.convert(event.locationInWindow, from: nil)) else { continue }
          list.stopFollowing()
        }
      }
      return event
    }
  }

  /// The lists `watchPressesOnList`'s one monitor (for the app) looks at.
  private static var watched: [Weak] = []
  private static var pressMonitor: Any?

  private(set) var rows: [SidebarRow] = [] {
    didSet {
      tabRowIndex = nil
      stickyAnchors = nil
      headerRows = nil
      widthRows = nil
      rowsVersion &+= 1
      sideStart = splitIndex(for: rows)
    }
  }
  /// Where the Side section starts in `rows` (`rows.count` without one): `table` shows the rows before it, `sideTable`
  /// the rest.
  private(set) var sideStart = 0
  /// When Side started empty on a full Main list during a drag, keep Side's drop area appended to Main's scroll
  /// document (`sideStart == rows.count`) so it never covers Main's bottom rows on pickup (0 pt shift).
  private var sideInMainScroll = false
  /// Frozen `.actions` position context during a drag so dragging the last pinned page into Main never shrinks the
  /// Tidy/Clear row mid-drag (0 pt shift on untouched rows below); cleared on drop or cancel.
  private var frozenActionsLayout: (atTop: Bool, followsHeader: Bool)?

  private func splitIndex(for newRows: [SidebarRow]) -> Int {
    if sideInMainScroll { return newRows.count }
    return SidebarRowsBuilder.sideSectionStart(in: newRows) ?? newRows.count
  }
  private var tabRowIndex: [UUID: Int]?

  /// The row of what a drag moves: the folder's or divider's own row for one dragged by its row (its pages have none
  /// while it's closed), else the dragged page's.
  func rowIndex(ofDragged session: TabDragSession) -> Int? {
    if let id = session.draggedFolder?.id ?? session.draggedDivider?.id {
      return rows.firstIndex { row in
        switch row.kind {
        case .folder(let folder): return folder.id == id
        case .divider(let divider, _): return divider.id == id
        default: return false
        }
      }
    }
    return session.draggingTab.flatMap { rowIndex(ofTab: $0.id) }
  }

  /// Row index of a page in `rows` (O(1) after the first lookup per row change; tests and the drag hit-testing helpers).
  func rowIndex(ofTab id: UUID) -> Int? {
    if tabRowIndex == nil {
      var index: [UUID: Int] = [:]
      index.reserveCapacity(rows.count)
      for (i, row) in rows.enumerated() { if let tab = row.tab { index[tab.id] = i } }
      tabRowIndex = index
    }
    return tabRowIndex?[id]
  }

  /// The list's tables, top to bottom.
  var tables: [NSTableView] { [table, sideTable].compactMap { $0 } }

  /// The table showing row `i` of `rows`, and the row's index there.
  func place(ofRow i: Int) -> (table: NSTableView, row: Int)? {
    guard i >= 0, i < rows.count else { return nil }
    if i < sideStart { return table.map { ($0, i) } }
    return sideTable.map { ($0, i - sideStart) }
  }

  private final class Weak { weak var controller: TabListController?; init(_ c: TabListController) { controller = c } }
  private static var live: [Weak] = []

  /// `tabRow.row.<page>` (`UIAnchors.resolvers`): a page's row, from the window's own list, without a probe on every row.
  /// It answers with the table and the row's rect in it, so `UIAnchors` checks it as it does a probe (in the window,
  /// shown, not past the left edge with the sidebar hidden) and clips it to the list's scroll view.
  static func listen(_ controller: TabListController) {
    live = live.filter { $0.controller != nil } + [Weak(controller)]
    guard UIAnchors.resolvers["tabRow.row."] == nil else { return }
    UIAnchors.resolvers["tabRow.row."] = { id, window in
      guard let uuid = UUID(uuidString: id) else { return nil }
      for entry in live {
        guard let list = entry.controller, let i = list.rowIndex(ofTab: uuid), let (table, row) = list.place(ofRow: i),
              table.window === window, row < table.numberOfRows else { continue }
        return (table, table.rect(ofRow: row))
      }
      return nil
    }
  }

  /// Row `i` of `rows` in window coordinates (the table's rect, not clipped to what's in view).
  func rowRectInWindow(_ i: Int) -> NSRect? {
    guard let (table, row) = place(ofRow: i), row < table.numberOfRows else { return nil }
    return table.convert(table.rect(ofRow: row), to: nil)
  }

  private(set) var workspace: Workspace?
  private(set) var generation = 0
  private var rebuildScheduled = false
  private var builtDuringDrag = false
  /// A page drag's row passes, one per display frame at most (`DragFrameGate`).
  let dragFrames = DragFrameGate()
  /// The page rows' title, address, favicon and load, taken once per display frame at most (`SidebarRowFeed`); none with
  /// `DEW_ROW_UPDATES_EACH=1` (or an earlier one, `SidebarDragFixes`): the rows read their pages, as before.
  let rowFeed: SidebarRowFeed? = SidebarDragFixes.rowUpdatesEach ? nil : SidebarRowFeed()
  private let signposter = OSSignposter(subsystem: "com.dewbrowser.macos", category: "sidebar")
  /// Perf instrumentation: durations (ms) of row rebuild+apply passes.
  var recordTimings = false
  private(set) var rebuildDurations: [Double] = []
  func resetTimings() { rebuildDurations = [] }

  init(app: AppState, palette: Palette) {
    self.app = app
    self.palette = palette
    super.init()
    pointer.onEvent = { [weak self] moved in
      if moved, !SidebarDragFixes.hoverQueriesEachMove {
        self?.scheduleHoverReconcile(reusingCover: true)
      } else {
        self?.reconcileHover(pointerMoved: moved)
      }
    }
    // The pointer went onto or off a row's button, which the list's own samples don't see. The same pointer move as the
    // list's own sample: it reuses that sample's answer for the row (one window-server answer per move).
    app.sidebar.onPageButtonHoverChange = { [weak self] in self?.scheduleHoverReconcile(reusingCover: true) }
    for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.willCloseNotification,
                 NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(windowChanged), name: name, object: nil)
    }
    // `dew ui`'s pointer, with Dew in the background, started or stopped counting as the hover's (`AgentHoverPointer`).
    NotificationCenter.default.addObserver(self, selector: #selector(agentPointerChanged), name: AgentHoverPointer.didChange, object: nil)
    trackHoverInputs()
    rowFeed?.linkView = { [weak self] in self?.container }
    DewType.observe(self) { [weak self] in self?.textSizeChanged() }
    DewSidebarSpacing.observe(self) { [weak self] in self?.textSizeChanged() }
  }

  // MARK: Text size

  /// A new Text size (`DewType`, Settings › Appearance): every row of both parts takes its new height at once (offscreen
  /// ones too: `RowSize`), the stuck and sticky copies are made again at it, the Side section placed and the page in front
  /// kept in view, all without animation, in the change's frame. The row at the top of the list stays there (as far into
  /// it as it was); the cells, the selection and a rename in progress are the same views, laid out again.
  private func textSizeChanged() {
    guard let container else { return }
    let parts = [table, sideTable].compactMap { $0 }
    // The top row in view of each part, and how far into it the list was scrolled.
    let anchors: [(part: NSTableView, row: Int, into: CGFloat)] = parts.compactMap { part in
      guard let clip = part.enclosingScrollView?.contentView, clip.bounds.minY > 0 else { return nil }
      let row = part.row(at: NSPoint(x: 0, y: clip.bounds.minY))
      guard row >= 0 else { return nil }
      let rect = part.rect(ofRow: row)
      return (part, row, rect.height > 0 ? (clip.bounds.minY - rect.minY) / rect.height : 0)
    }
    for part in parts where part.numberOfRows > 0 {
      Self.withoutAnimation { part.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<part.numberOfRows)) }
      // Rows whose height didn't change (Smaller keeps today's) draw their words and icons again at the new size.
      part.enumerateAvailableRowViews { rowView, _ in Self.layOutAgain(rowView) }
    }
    widthRows = nil
    container.dropCopies()
    placeSideSection(animated: false)
    if !followsFront {
      for anchor in anchors where anchor.row < anchor.part.numberOfRows {
        let rect = anchor.part.rect(ofRow: anchor.row)
        anchor.part.scroll(NSPoint(x: 0, y: max(0, rect.minY + anchor.into * rect.height)))
      }
    }
    updateStickyRow()
    keepFrontInView()
  }

  /// `view` and everything in it lays out again (a row's few views).
  private static func layOutAgain(_ view: NSView) {
    view.needsLayout = true
    for sub in view.subviews { layOutAgain(sub) }
  }

  func setWorkspace(_ ws: Workspace) {
    guard ws !== workspace else { return }
    workspace = ws
    startFollowing(handOver: true)
    generation += 1
    base = nil
    pinDropDwellTask?.cancel()
    pinDropDwellTask = nil
    pinDropDwellTarget = .none
    uncoveredPinDrop = false
    pinDropReveal = .none
    clearPinDropTransitionLayers()
    if app.sidebar.hoveringPinDropArea || app.sidebar.hoveringPinDropTooltip {
      DispatchQueue.main.async { [app] in
        MainActor.assumeIsolated {
          app.sidebar.hoveringPinDropArea = false
          app.sidebar.hoveringPinDropTooltip = false
        }
      }
    }
    stopScrollAnimations()
    frontScrollSliding = false
    frontSlide += 1
    clearFadeOutGhosts()
    container?.dropCopies()
    // The rows in view are made once, where the list ends up: at the active page. Scrolled there a turn later, the
    // rows where the last workspace was scrolled to were made and laid out first (and, a shorter list clamping that
    // place, the rows at its end too), then the rows around the active page again. The tables hold their rows until
    // the list's next layout pass, when it has the new workspace's height (its favorites, its title's room), and it's
    // scrolled there then (`finishSwitchScroll`).
    let held = SidebarSwitchFixes.scrollsFirst ? tables.compactMap { $0 as? TabListNSTableView } : []
    for table in held { table.holdsContent = true }
    rebuild(animated: false)
    trackNewPageButtons()
    if !held.isEmpty {
      pendingSwitchScroll = true
      container?.needsLayout = true
    }
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        // The list wasn't laid out by now (not in a window yet, or no layout pass this turn): its rows aren't held any
        // longer, and it scrolls from where it is, as before the switch was made to wait for the layout pass.
        self?.finishSwitchScroll()
        self?.scrollToActive()
      }
    }
    trackActiveTab()
    trackQuickKeys()
  }

  /// Empty Quick's line names Go to Quick's keys (`EmptyAreaCopy`): a rebind, the mapping or the keyboard layout changing
  /// them changes no row, so its row takes the new text's height here (2 lines with Q can be 3 with ⌥⌘K in a narrow
  /// sidebar). Its cell reads the keys in its body and redraws by itself.
  private func trackQuickKeys() {
    guard workspace?.isQuick == true else { return }
    let gen = generation
    _ = withObservationTracking { app.glyphs(.goToQuick) } onChange: { [weak self] in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, self.generation == gen, let table = self.table else { return }
          self.trackQuickKeys()
          guard let i = (0..<self.numberOfRows(in: table)).first(where: {
            if case .emptyDropArea(.main)? = self.row($0, in: table)?.kind { return true } else { return false }
          }) else { return }
          Self.withoutAnimation { table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: i)) }
        }
      }
    }
  }

  /// A switch's rows wait for the list's layout pass (`setWorkspace`).
  private var pendingSwitchScroll = false

  /// The list has the new workspace's size: scrolled to the active page, then the rows in view are made, once.
  private func finishSwitchScroll() {
    guard pendingSwitchScroll else { return }
    pendingSwitchScroll = false
    let held = tables.compactMap { $0 as? TabListNSTableView }.filter(\.holdsContent)
    if held.contains(where: { keptRowViews.contains(ObjectIdentifier($0)) }) {
      // The kept views go to the rows in view where the list will be scrolled to, before it scrolls: a held table's
      // scroll would put every view it has out of view (its visible rect is empty while held) and into the reuse queue.
      let target = container?.window != nil && app.sidebar.tabDrag == nil
        ? workspace?.activeTab.flatMap { rowIndex(ofTab: $0.id) }.flatMap { scrollTarget(forRow: $0, fromTop: restsAtTop) } : nil
      for table in held {
        guard let clip = table.enclosingScrollView?.contentView else { continue }
        // Where the list will show: the active row's place, else where it is now, both within the new list's length
        // (a shorter list brings the scroll back up).
        let content = table.numberOfRows > 0 ? table.rect(ofRow: table.numberOfRows - 1).maxY : 0
        let y = target.flatMap { $0.table === table ? $0.y : nil } ?? clip.bounds.minY
        let visible = NSRect(x: clip.bounds.minX, y: max(0, min(y, content - clip.bounds.height)),
                             width: clip.bounds.width, height: clip.bounds.height)
        placeKeptRowViews(in: table, visible: visible)
      }
      for table in held { table.holdsContent = false }
    }
    if container?.window != nil {
      scrollToActive()
    }
    var released = false
    for table in held {
      table.holdsContent = false
      table.prepareContent(in: table.visibleRect)
      released = true
    }
    // A hover sample taken while the tables were held saw nothing in view (`visibleRect` is empty then): sampled again
    // now that the rows are in view, for a pointer resting on the list when no scroll follows.
    if released { scheduleHoverReconcile() }
  }

  /// Stops a scroll still sliding to the previous workspace's active page (`scrollRowToVisible(animated:)`, 0.2 s): it
  /// carried on in the next workspace's list and took it to the old target, its end when that was shorter.
  private func stopScrollAnimations() {
    guard let container else { return }
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0
      for part in [container.main, container.side] {
        let clip = part.scroll.contentView
        clip.animator().setBoundsOrigin(clip.bounds.origin)
      }
    }
  }

  /// Keeps the active page scrolled into view when it changes.
  private func trackActiveTab() {
    guard let workspace else { return }
    let gen = generation
    _ = withObservationTracking {
      (workspace.primaryTab, workspace.secondaryTab, workspace.liveState.focusedOn)
    } onChange: { [weak self] in
      // A hand-over's rest at the top ends as the page in front changes, before the row pass the change also makes
      // (`keepFrontInView` re-derives the offset there, ahead of the scroll below).
      if Thread.isMainThread {
        MainActor.assumeIsolated {
          guard let self, self.generation == gen else { return }
          self.restsAtTop = false
        }
      }
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, self.generation == gen else { return }
          // Animated only where it's seen: the list stays mounted while the sidebar is hidden (`SidebarContainer`).
          self.scrollToActive(animated: self.app.layout.sidebarVisible, pageChanged: true)
          self.trackActiveTab()
        }
      }
    }
  }

  func stop() {
    followsFront = false
    hoverCard.tearDown()
    clearFadeOutGhosts()
    generation += 1
    workspace = nil
    base = nil
    container = nil
    stopped = true
    pointer.onEvent = nil
    uncoveredTab = nil
    uncoveredFolderItem = nil
    NotificationCenter.default.removeObserver(self)
    pinDropDwellTask?.cancel()
    pinDropDwellTask = nil
    pinDropDwellTarget = .none
    uncoveredPinDrop = false
    pinDropReveal = .none
    clearPinDropTransitionLayers()
    dragFrames.stop()
    rowFeed?.stop()
    // Not during the update that takes the list down.
    DispatchQueue.main.async { [app] in
      MainActor.assumeIsolated {
        app.sidebar.hover.clear()
        app.sidebar.hoveringPinDropArea = false
        app.sidebar.hoveringPinDropTooltip = false
      }
    }
  }

  // MARK: Rows

  /// How a row change reaches the table.
  enum RowUpdate {
    /// Slides / fades like the old list (0.1 s ease-in-out).
    case animated
    /// Final positions at once, cells kept (drop: the projection already showed the final order).
    case snap
    /// Everything re-created (another workspace).
    case reload
    /// Classic sidebar flipped: the rows of both sidebars stay in their cells, and only the rows one sidebar has and the
    /// other hasn't (the hairline, the New Page buttons, the Side section's line, a label) come or go, at once; a reload
    /// when the pages' rows differ (`keepRowsAcrossSwitch`).
    case keep
  }

  /// The model side of the rows (section lists), kept until the model changes: during a drag only the projection
  /// changes, so a move re-projects the cached lists instead of re-reading (and re-observing) every tab.
  private var base: SidebarRowsBuilder.Base?

  /// Classic sidebar flipped (`AppServices.pinnedSectionSwitched`): the rows are read again from the model, at once. The
  /// tables keep the rows both sidebars have (`RowUpdate.keep`); `DEW_CLASSIC_SWITCH_RELOAD=1` (or an earlier
  /// one) makes every row again, as before.
  func rebuildForPinnedSectionSwitch() {
    base = nil
    container?.dropCopies()
    switchingSidebars = !SidebarDragFixes.classicSwitchReloads
    if SidebarDragFixes.classicSwitchReloads { SidebarCellCounters.classicSwitchReloads += 1 }
    defer { switchingSidebars = false }
    rebuild(animated: false)
  }

  /// The pass running is Classic sidebar's flip (`rebuildForPinnedSectionSwitch`).
  private var switchingSidebars = false

  private func rebuild(animated: Bool) {
    guard let workspace else { return }
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabList.rebuild", launchTally) }
    let t0 = CACurrentMediaTime()
    SidebarCellCounters.rowPasses += 1
    defer {
      if recordTimings { rebuildDurations.append((CACurrentMediaTime() - t0) * 1000) }
      SwitchCost.add("sidebar.rebuild", ms: (CACurrentMediaTime() - t0) * 1000)
      if ShellPerfCounters.enabled {
        ShellPerfCounters.tableRebuilds += 1
        ShellPerfCounters.tableRebuildMs += (CACurrentMediaTime() - t0) * 1000
        ShellPerfCounters.touch()
      }
    }
    let gen = generation
    // The shown page was closed: the next one shows before this pass makes the rows and starts the closed row's fade.
    showNextIfShownClosed()
    if shownClosed() != nil { SidebarCellCounters.rowPassesBeforeNextShown += 1 }
    let state = signposter.beginInterval("buildRows")
    // Model mutations happen on the main actor, so the change handlers fire synchronously there; mark dirty now and
    // coalesce the rebuild to the end of the current runloop turn.
    let changed: @Sendable (_ modelChanged: Bool) -> Void = { [weak self] modelChanged in
      if Thread.isMainThread {
        MainActor.assumeIsolated {
          guard let self, self.generation == gen else { return }
          if modelChanged {
            self.base = nil
            self.queueCloseShow()
          }
          self.scheduleRebuild()
        }
      } else {
        Task { @MainActor [weak self] in
          guard let self, self.generation == gen else { return }
          if modelChanged { self.base = nil }
          self.scheduleRebuild()
        }
      }
    }
    let base = self.base ?? withObservationTracking {
      var base = SidebarRowsBuilder.base(for: workspace)
      base.hidesCreatePage = app.preferences.buttonLayout.hides(.newPageRow)
      return base
    } onChange: {
      changed(true)
    }
    self.base = base
    let newRows = withObservationTracking {
      SidebarRowsBuilder.rows(from: base, drag: app.sidebar.tabDrag,
                              revealPinDropArea: !SidebarDragFixes.inPlaceIdlePinHover && pinDropReveal == .table)
    } onChange: {
      changed(false)
    }
    signposter.endInterval("buildRows", state)
    // Drop: the projection already showed the final order, so the drag-only rows (section headers, empty drop areas)
    // go away without a fade (a fading drop area overlapped the rows sliding up into its place).
    let dragging = app.sidebar.tabDrag != nil
    // Until the display's next frame, a drag's later passes wait (`scheduleRebuild`); once the drag is over, none does.
    // A held pass this one makes needless (a drag ended without `dragEnded`) isn't pending any more, or none ran again.
    if dragging { dragFrames.didPass(on: container) } else if dragFrames.stop() { rebuildScheduled = false }
    let dragJustEnded = builtDuringDrag && !dragging
    let dragStarted = dragging && !builtDuringDrag
    let previousFrozenActionsLayout = frozenActionsLayout
    if dragStarted {
      // Cancel any idle pin-drop hover immediately on pickup so it can never shift rows mid-grab.
      if pinDropReveal != .none { setPinDropReveal(.none, overPill: false) }
      let baseRows = rows.filter { if case .pinDropArea = $0.kind { return false }; return true }
      if let actionsIdx = baseRows.firstIndex(where: { Self.isActions($0) }) {
        let followsHeader: Bool
        if actionsIdx == 1, case .header(.main)? = baseRows.first?.kind { followsHeader = true } else { followsHeader = false }
        frozenActionsLayout = (atTop: actionsIdx == 0, followsHeader: followsHeader)
      } else {
        frozenActionsLayout = nil
      }
      if !base.hasSecondaryTabs, let container, let table {
        let mainH = Self.contentHeight(of: table)
        let sideNaturalH = TabListRowMetrics.dividerHeight(atTop: false)
          + TabListRowMetrics.emptyDropAreaHeight(for: .side, width: max(1, table.bounds.width))
        sideInMainScroll = mainH + sideNaturalH > container.bounds.height + 0.5
      } else {
        sideInMainScroll = false
      }
    } else if !dragging {
      sideInMainScroll = false
      frozenActionsLayout = nil
    }
    let dropTops = dragJustEnded && animated && app.preferences.enableAnimations ? mainRowTops() : nil
    let shownBefore = container?.main.shownScrollShift ?? 0
    builtDuringDrag = dragging
    if dragJustEnded { dropPassAfterRelease = CACurrentMediaTime() - app.dragController.releaseTime }
    // Both drag start (in-place target swap, 0 pt shift) and drop apply immediately without row ghosts or slides.
    let update: RowUpdate = !animated ? (switchingSidebars ? .keep : .reload) : (dragStarted || dragJustEnded) ? .snap : .animated
    let stickyRowTops = container?.stickyRowTops
    let pinDropOnly = apply(newRows, update: update, dragModeChanged: dragStarted || dragJustEnded,
                            previousFrozenActionsLayout: previousFrozenActionsLayout)
    let animate = update == .animated && app.preferences.enableAnimations
    if !animate { container?.endSlides() }
    placeSideSection(animated: animate, smoothPinDrop: pinDropOnly)
    updateStickyRow()
    if animate, let stickyRowTops { container?.slideStickyRows(from: stickyRowTops, smoothPinDrop: pinDropOnly) }
    if let dropTops { slideMainRows(from: dropTops, shiftMoved: (container?.main.scrollShift ?? 0) - shownBefore) }
    // Rows came, went or moved, maybe under a still pointer.
    scheduleHoverReconcile()
    // Re-track against the newly painted in-place targets without moving any row.
    if dragStarted { app.dragController.retrackAfterListMoved() }
    // Rows came in above the page in front, or went: it stays in view while the list follows it (an animated pass
    // scrolled there already, `followInPass`).
    keepFrontInView()
  }

  // MARK: Closing the shown page

  /// A `showNextIfShownClosed` waits for the end of the event that changed the rows (`queueCloseShow`).
  private var closeShowQueued = false

  /// The rows changed in the model (a page closed, among others): right after the event that did it, ahead of the run
  /// loop's dispatch queue (the row pass, the app's next-turn refresh), its timers and the window's commit.
  private func queueCloseShow() {
    guard !SidebarDragFixes.closeRowFirst, !closeShowQueued else { return }
    closeShowQueued = true
    RunLoop.main.perform(inModes: [.common]) { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.closeShowQueued = false
        self.showNextIfShownClosed()
      }
    }
  }

  /// The main pane still shows a page that was closed (D, ⌘W, a row's ✓) and the workspace already has its next page
  /// (`BrowserActions.goToSubsequentTabAfterRemoving`, the same choice as ever): that page is shown now, its engine
  /// visibility with it (`refreshDisplayedTabs(immediately:)`, the refresh the close asked for on the next turn), not
  /// after the row pass that fades the closed row out and redraws the folder cards. Nothing else changes: no next page
  /// (the workspace's last page closed), the side page closed (its panel's own close), a swipe chain's hold (the
  /// refresh keeps it), another workspace in the list. Only the next-turn refresh the app already has waiting
  /// (`AppState.nextTurnRefreshPending`) runs sooner: within 0.1 s of the last switch or close (a held D), the app waits
  /// for them to stop (`AppState.refreshDisplayedTabs`, its 0.1 s rule), and so does the list, so the pages closed past
  /// aren't each shown on the way. `DEW_CLOSE_ROW_FIRST=1` turns it off.
  private func showNextIfShownClosed() {
    guard !SidebarDragFixes.closeRowFirst, !stopped, app.nextTurnRefreshPending, let closed = shownClosed() else { return }
    app.refreshDisplayedTabs(immediately: true)
    if app.displayedPrimaryTab === closed.next { SidebarCellCounters.closeShowsFirst += 1 }
  }

  /// The main pane's page, closed, and the page the workspace has instead, when this list's workspace is the one shown.
  /// Not while a swipe chain holds the panes: its landing shows the pages (a closed page has no workspace any more, so a
  /// pass of the workspace landed on could otherwise end the hold early).
  private func shownClosed() -> (shown: BrowserTab, next: BrowserTab)? {
    guard let workspace, app.currentWorkspace === workspace, app.presentationHold == nil,
          let shown = app.displayedPrimaryTab, shown.liveState.pendingDeletion,
          let next = app.mainPaneTab, next !== shown, !next.liveState.pendingDeletion else { return nil }
    return (shown, next)
  }

  /// Runs a pending rebuild now (perf harness: measure a whole "frame" synchronously).
  func flushPendingRebuild() {
    guard rebuildScheduled else { return }
    rebuildScheduled = false
    rebuild(animated: true)
  }

  /// A row pass is waiting to run.
  var hasPendingRebuild: Bool { rebuildScheduled }
  /// Seconds from the last drag's release to the pass that made its rows (E2E: within the release's frame).
  private(set) var dropPassAfterRelease: CFTimeInterval?

  /// The drag is over (a drop, or a cancel): a row pass waiting for the display's next frame doesn't wait any longer.
  /// It runs right after the release's event is handled, ahead of the run loop's next timers, display ticks and commit,
  /// so no frame shows the drag's rows after the release. Not inside the event: the row
  /// the drag started on still gets its mouse-up as it was (the old pass ran after it too).
  func dragEnded() {
    guard !SidebarDragFixes.rebuildsEverySlot else { return }
    dragFrames.stop()
    guard rebuildScheduled else { return }
    RunLoop.main.perform(inModes: [.common]) { [weak self] in
      MainActor.assumeIsolated { self?.flushPendingRebuild() }
    }
  }

  private func scheduleRebuild() {
    guard !rebuildScheduled else { return }
    rebuildScheduled = true
    // During a page drag, one pass per display frame: a pointer faster than the display (and the edge scroll's ticks on
    // top) crossed several slots a frame, and every slot made the rows again though only the last was seen. The first
    // pass of a frame runs at the end of the turn as before; a later one runs on the next frame's tick.
    if app.sidebar.tabDrag != nil, dragFrames.holds({ [weak self] in self?.flushPendingRebuild() }) { return }
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        // `DEW_NEWPAGE_OLD=1`'s click: the row pass waits for the commit that shows the bar (`NewPageOldArm` flushes it).
        guard let self, self.rebuildScheduled, !NewPageOldArm.holding else { return }
        self.rebuildScheduled = false
        self.rebuild(animated: true)
      }
    }
  }

  @discardableResult
  private func apply(_ newRows: [SidebarRow], update: RowUpdate, dragModeChanged: Bool = false,
                     previousFrozenActionsLayout: (atTop: Bool, followsHeader: Bool)? = nil) -> Bool {
    clearPinDropTransitionLayers()
    guard let table, let sideTable else { rows = newRows; return false }
    let old = rows, oldStart = sideStart
    // A row kept on a folder's card whose ends changed (a page came or went next to it) draws its new part of the card.
    var keepsCells = update != .reload
    defer {
      if keepsCells {
        refreshCards(from: old)
        refreshDepths()
      }
    }
    // The same rows in both sidebars still have some drawn their own way in each (labels, buttons): `.keep` sees to them.
    guard old.map(\.id) != newRows.map(\.id) || update == .keep || dragModeChanged else {
      rows = newRows
      return false
    }
    let state = signposter.beginInterval("applyRows")
    defer { signposter.endInterval("applyRows", state) }
    clearFadeOutGhosts()
    if update == .keep {
      if keepRowsAcrossSwitch(from: old, oldStart: oldStart, to: newRows) {
        SidebarCellCounters.classicSwitchKeeps += 1
        return false
      }
      // The pages' rows differ between the two sidebars (the Pinned section's first update put pinned pages above the
      // line, a pinned folder moved up): every row is made again, as before.
      keepsCells = false
      SidebarCellCounters.classicSwitchReloads += 1
    }
    if update == .reload || update == .keep, !SidebarSwitchFixes.reusesCells {
      rows = newRows
      let launchTally = LaunchTally.begin()
      table.reloadData()
      sideTable.reloadData()
      LaunchTally.end("tabList.reload", launchTally)
      return false
    }
    if update == .reload, !SidebarDragFixes.switchRowsReattach {
      giveRowsInPlace(newRows)
      return false
    }
    if update == .reload || update == .keep {
      // Every row goes and the new ones come in, at once, without `reloadData`: that purged the tables' cells, and a
      // workspace switch tore down every row's hosting view and made new ones (on a 491-page workspace the teardown
      // alone was ~11 % of the main thread's switch time). Removed this way, the cells wait for reuse and the new
      // rows take them, as rows scrolled into view do.
      let newStart = splitIndex(for: newRows)
      rows = newRows
      // The launch's first fill comes this way with cells reused (the default): its tally as `reloadData`'s above.
      let launchTally = LaunchTally.begin()
      defer { LaunchTally.end("tabList.reload", launchTally) }
      for (part, after) in [(table, newStart), (sideTable, newRows.count - newStart)] {
        let before = part.numberOfRows
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = 0
          ctx.allowsImplicitAnimation = false
          part.beginUpdates()
          if before > 0 { part.removeRows(at: IndexSet(integersIn: 0..<before), withAnimation: []) }
          if after > 0 { part.insertRows(at: IndexSet(integersIn: 0..<after), withAnimation: []) }
          part.endUpdates()
        }
      }
      return false
    }
    let animate = update == .animated && app.preferences.enableAnimations
    // Each table takes its part of the rows (a page moved between Main and Side leaves one and comes into the other).
    let newStart = splitIndex(for: newRows)
    let oldMain = Array(old[..<oldStart]), newMain = Array(newRows[..<newStart])
    let pinDropOnly = Self.isPinDropOnlyChange(old: oldMain, new: newMain)
    let changes = [
      plan(table, from: oldMain, to: newMain, animate: animate, smoothPinDrop: pinDropOnly),
      plan(sideTable, from: Array(old[oldStart...]), to: Array(newRows[newStart...]), animate: animate),
    ]
    // When `.actions` changes height context (row 0 under title, row 1 under "Main", or under pinned rows),
    // re-configure its row and notify the table so its height and bar position update immediately (and when sliding for
    // lock-drop reveal, record its old bottom edge so the hairline slides smoothly with the rows below).
    enum ActionsLayoutKind: Equatable { case none, atTop, afterHeader, normal }
    func actionsKind(in list: [SidebarRow], frozen: (atTop: Bool, followsHeader: Bool)?) -> ActionsLayoutKind {
      guard let i = list.firstIndex(where: { Self.isActions($0) }) else { return .none }
      if let frozen { return frozen.atTop ? .atTop : frozen.followsHeader ? .afterHeader : .normal }
      if i == 0 { return .atTop }
      if i == 1, case .header(.main) = list[0].kind { return .afterHeader }
      return .normal
    }
    let oldKind = actionsKind(in: oldMain, frozen: previousFrozenActionsLayout)
    let newKind = actionsKind(in: newMain, frozen: frozenActionsLayout)
    let actionsHeightRow: Int? = oldKind != newKind ? newMain.firstIndex(where: { Self.isActions($0) }) : nil
    var actionsOldBottom: CGFloat?
    if actionsHeightRow != nil, let oldActionsIdx = oldMain.firstIndex(where: { Self.isActions($0) }),
       oldActionsIdx < table.numberOfRows {
      var bottom = table.rect(ofRow: oldActionsIdx).maxY
      if let layer = table.rowView(atRow: oldActionsIdx, makeIfNecessary: false)?.layer, let shown = layer.presentation() {
        bottom += shown.position.y - layer.position.y
      }
      actionsOldBottom = bottom
    }
    rows = newRows
    lastSlides = [:]
    let savedMainScrollY = dragModeChanged ? table.enclosingScrollView?.contentView.bounds.minY : nil
    for (idx, change) in changes.enumerated() {
      perform(change, animate: animate,
              actionsHeightRow: idx == 0 ? actionsHeightRow : nil,
              actionsOldBottom: idx == 0 ? actionsOldBottom : nil,
              smoothPinDrop: idx == 0 && pinDropOnly)
    }
    if let i = actionsHeightRow, i < table.numberOfRows, i < newMain.count {
      let handledInLayout: Bool
      if case .layout = changes[0] { handledInLayout = true } else { handledInLayout = false }
      if !handledInLayout {
        if let cell = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? HostingCellView {
          configure(cell, for: newMain[i], atTop: isActionsAtTop(i, in: table))
        }
        Self.withoutAnimation { table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: i)) }
      }
    }
    // On drag start/end, `.createPage` keeps its RowID while morphing between "+ New Page" and the quiet drop strip:
    // reconfigure kept cells in both tables and update heights immediately (0 pt shift).
    if dragModeChanged {
      for (partTable, partRows) in [(table, newMain), (sideTable, Array(newRows[newStart...]))] {
        var changedHeights = IndexSet()
        for (i, r) in partRows.enumerated() where i < partTable.numberOfRows {
          guard case .createPage = r.kind else { continue }
          if let cell = partTable.view(atColumn: 0, row: i, makeIfNecessary: false) as? HostingCellView {
            configure(cell, for: r, atTop: isListTop(i, in: partTable))
          }
          changedHeights.insert(i)
        }
        if !changedHeights.isEmpty {
          Self.withoutAnimation { partTable.noteHeightOfRows(withIndexesChanged: changedHeights) }
        }
      }
      // Replacing `lockDrop` (tall) with `actions` (short) before `createPage` grows back temporarily shrinks the
      // table by 32 pt, causing NSScrollView to clamp a bottom-scrolled list upward; restore the pre-swap offset.
      if let savedMainScrollY, let clip = table.enclosingScrollView?.contentView {
        let target = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: clip.bounds.minX, y: savedMainScrollY),
                                                     size: clip.bounds.size)).origin
        if abs(clip.bounds.minY - target.y) > 0.01 {
          clip.scroll(to: target)
          table.enclosingScrollView?.reflectScrolledClipView(clip)
        }
      }
    }
    return pinDropOnly
  }

  /// True when the only row difference in Main is inserting or removing `.pinDropArea(taken: false)`.
  private static func isPinDropOnlyChange(old: [SidebarRow], new: [SidebarRow]) -> Bool {
    func strip(_ list: [SidebarRow]) -> [SidebarRow.RowID] {
      list.compactMap { if case .pinDropArea(taken: false) = $0.kind { return nil } else { return $0.id } }
    }
    guard old.count != new.count else { return false }
    return strip(old) == strip(new)
  }

  /// Classic sidebar flipped (`RowUpdate.keep`): when each table's pages, folders and dividers are the same rows in the
  /// same order in both sidebars, they keep their cells, and only the other rows each sidebar has its own way (the
  /// hairline, the New Page buttons, the Side section's line, a label) come or go, at once. A row of those both have
  /// stays where it has the same pages before it. The rows that stayed and aren't pages are configured again and asked
  /// their height (a label or the hairline as the list's first row is shorter); the page rows follow the switch
  /// themselves (`TabRow.showsPin`), their cards through `refreshCards`. False, nothing changed: the pages' rows
  /// differ, or the rows both have come in another order.
  private func keepRowsAcrossSwitch(from old: [SidebarRow], oldStart: Int, to newRows: [SidebarRow]) -> Bool {
    guard let table, let sideTable else { return false }
    let newStart = splitIndex(for: newRows)
    let parts: [(NSTableView, [SidebarRow], [SidebarRow])] = [(table, Array(old[..<oldStart]), Array(newRows[..<newStart])),
                 (sideTable, Array(old[oldStart...]), Array(newRows[newStart...]))]
    var plans: [(table: NSTableView, plan: SidebarSwitchRows)] = []
    for (part, before, after) in parts {
      guard let plan = SidebarSwitchRows(from: before, to: after) else { return false }
      plans.append((part, plan))
    }
    rows = newRows
    lastSlides = [:]
    for (part, plan) in plans where !plan.removals.isEmpty || !plan.insertions.isEmpty {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0
        ctx.allowsImplicitAnimation = false
        part.beginUpdates()
        if !plan.removals.isEmpty { part.removeRows(at: plan.removals, withAnimation: []) }
        if !plan.insertions.isEmpty { part.insertRows(at: plan.insertions, withAnimation: []) }
        part.endUpdates()
      }
    }
    for (part, plan) in plans where !plan.keptOthers.isEmpty {
      let partRows = part === table ? Array(rows[..<sideStart]) : Array(rows[sideStart...])
      for i in plan.keptOthers {
        guard let cell = part.view(atColumn: 0, row: i, makeIfNecessary: false) as? HostingCellView else { continue }
        configure(cell, for: partRows[i], atTop: rowAtTop(partRows[i], index: i, in: part))
      }
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0
        ctx.allowsImplicitAnimation = false
        part.noteHeightOfRows(withIndexesChanged: plan.keptOthers)
      }
    }
    SidebarCellCounters.classicSwitchRowsChanged += plans.reduce(0) { $0 + $1.plan.removals.count + $1.plan.insertions.count }
    return true
  }

  /// Another workspace's rows (a switch): the row views the tables have stay in the window and show the new workspace's
  /// rows where the list ends up. Removing every row and inserting the new ones sent each cell through the reuse queue:
  /// out of the window and back in, and with an assistive app on (Raycast, a password manager, a window manager) those
  /// joins took 72 % of the rows' ~28 ms (3-14, a real profile).
  /// A table held for the list's layout pass (`setWorkspace`) keeps its views, first one at row 0, and only gets the
  /// new row count here; once the list has scrolled to where it ends up, the views move to the rows in view and are
  /// given them there (`placeKeptRowViews`), each once. A table not held gives them their rows at their places now.
  /// `DEW_SWITCH_ROWS_REATTACH=1` (or an earlier one): every row goes and comes, as before.
  private func giveRowsInPlace(_ newRows: [SidebarRow]) {
    guard let table, let sideTable else { rows = newRows; return }
    // A page's rename still open ends on the page it was for, as when its cell left the window (`resignRename` keeps
    // what was typed): the cell is about to show another page.
    if app.sidebar.renamingTabID != nil, let container, let window = container.window,
       let responder = window.firstResponder as? NSText, responder.isDescendant(of: container) {
      window.makeFirstResponder(nil)
    }
    let newStart = splitIndex(for: newRows)
    rows = newRows
    lastSlides = [:]
    for (part, after) in [(table, newStart), (sideTable, newRows.count - newStart)] {
      let before = part.numberOfRows
      let held = (part as? TabListNSTableView)?.holdsContent == true
      // (A row view just removed can still be listed, at -1.)
      var first = before, last = -1
      if held { part.enumerateAvailableRowViews { _, i in if i >= 0 { first = min(first, i); last = max(last, i) } } }
      let top = held && first < before ? first : 0
      // The kept views' rows are 0..<kept once the rows above them are gone, at their heights for now (the views a table
      // has are the rows it showed, one run).
      let keeper = held && SidebarSwitchFixes.keepsViewsInView && first < before ? part as? TabListNSTableView : nil
      let kept = keeper == nil ? 0 : min(last - first + 1, after)
      if let keeper {
        keeper.keptRowsRect = Self.topRect(of: part, height: part.rect(ofRow: last).maxY - part.rect(ofRow: first).minY)
      }
      Self.withoutAnimation {
        if top > 0 { part.removeRows(at: IndexSet(integersIn: 0..<top), withAnimation: []) }
        let now = before - top
        if now > after { part.removeRows(at: IndexSet(integersIn: after..<now), withAnimation: []) }
        if now < after { part.insertRows(at: IndexSet(integersIn: now..<after), withAnimation: []) }
      }
      if held {
        // The new rows' heights at once: the Side section and the pinned row are placed right after (`rebuild`). Nothing
        // is made while the table is held.
        if let keeper, let rect = keeper.keptRowsRect {
          // The kept rows' new heights may be smaller or larger: the shorter span, so no row without a view is in it.
          let newHeight = (0..<kept).reduce(CGFloat(0)) { $0 + tableView(part, heightOfRow: $1) + part.intercellSpacing.height }
          keeper.keptRowsRect = Self.topRect(of: part, height: min(rect.height + 0.5, newHeight))
        }
        Self.withoutAnimation { part.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<part.numberOfRows)) }
        // Only through these updates: the list's own readers (hover, row animations) see nothing in view while held.
        keeper?.keptRowsRect = nil
        keptRowViews.insert(ObjectIdentifier(part))
        continue
      }
      giveKeptRowViews(in: part, upTo: min(before, after))
    }
  }

  /// Tables whose views a switch kept, to be placed and given their rows in the list's layout pass.
  private var keptRowViews: Set<ObjectIdentifier> = []

  /// A held table's kept views before the layout pass places them (`keptRowViews`; they sit on rows 0..<n): the shorter
  /// of their rows' spans at the heights they have and at the ones they get, for a height note while held
  /// (`TabListNSTableView.keptRowsRect`). Nil when the table isn't held with kept views.
  private func keptViewsRect(of part: NSTableView) -> NSRect? {
    guard SidebarSwitchFixes.keepsViewsInView, (part as? TabListNSTableView)?.holdsContent == true,
          keptRowViews.contains(ObjectIdentifier(part)) else { return nil }
    var n = 0
    part.enumerateAvailableRowViews { _, i in if i >= 0 { n = max(n, i + 1) } }
    guard n > 0, n <= part.numberOfRows else { return nil }
    let next = (0..<n).reduce(CGFloat(0)) { $0 + tableView(part, heightOfRow: $1) + part.intercellSpacing.height }
    return Self.topRect(of: part, height: min(part.rect(ofRow: n - 1).maxY, next))
  }

  /// A held table's kept views (`giveRowsInPlace`) move to the rows in view where the list has scrolled to, and are
  /// given them there; the rest of the rows in view are made or reused as the table prepares them.
  private func placeKeptRowViews(in part: NSTableView, visible: NSRect) {
    guard keptRowViews.remove(ObjectIdentifier(part)) != nil else { return }
    let count = part.numberOfRows
    guard count > 0 else { return }
    let target = part.rows(in: visible)
    var first = Int.max
    part.enumerateAvailableRowViews { _, i in if i >= 0 { first = min(first, i) } }
    var shiftedAny = false
    if first != .max, target.length > 0, target.location != first {
      let shift = target.location - first
      shiftedAny = true
      Self.withoutAnimation {
        if shift > 0 {
          part.insertRows(at: IndexSet(integersIn: 0..<shift), withAnimation: [])
          part.removeRows(at: IndexSet(integersIn: count..<(count + shift)), withAnimation: [])
        } else {
          part.removeRows(at: IndexSet(integersIn: 0..<(-shift)), withAnimation: [])
          part.insertRows(at: IndexSet(integersIn: (count + shift)..<count), withAnimation: [])
        }
      }
    }
    giveKeptRowViews(in: part, upTo: count, notingHeights: shiftedAny)
  }

  /// The row views `part` has below `limit` are given the rows of their places (and their heights noted).
  private func giveKeptRowViews(in part: NSTableView, upTo limit: Int, notingHeights: Bool = true) {
    guard limit > 0 else { return }
    let partRows = part === table ? Array(rows[..<sideStart]) : Array(rows[sideStart...])
    var given = 0
    part.enumerateAvailableRowViews { rowView, i in
      guard i >= 0, i < limit, i < partRows.count, rowView.numberOfColumns > 0,
            let cell = rowView.view(atColumn: 0) as? HostingCellView else { return }
      // A slide or fade of the row it showed doesn't carry over (as a recycled row view, `didRemove`).
      if let layer = rowView.layer {
        for key in layer.animationKeys() ?? [] where key.hasPrefix("dew.") { layer.removeAnimation(forKey: key) }
      }
      configure(cell, for: partRows[i], atTop: rowAtTop(partRows[i], index: i, in: part))
      given += 1
    }
    SidebarCellCounters.switchRowsGivenInPlace += given
    // The places' heights are the new rows' (a title, a line, a folder's card); rows moved by a shift take theirs too.
    if notingHeights {
      Self.withoutAnimation { part.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<min(limit, part.numberOfRows))) }
    }
  }

  /// The table's top `height` points, a hair short so the row under them isn't in it.
  private static func topRect(of part: NSTableView, height: CGFloat) -> NSRect {
    NSRect(x: 0, y: 0, width: part.bounds.width, height: max(0, height - 0.5))
  }

  private static func withoutAnimation(_ body: () -> Void) {
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0
      ctx.allowsImplicitAnimation = false
      body()
    }
  }

  private static func isActions(_ row: SidebarRow?) -> Bool {
    if case .actions? = row?.kind { return true } else { return false }
  }

  /// Main's New Page button and a New Page's row, one in place of the other.
  private static func isButtonPageSwap(_ a: SidebarRow, _ b: SidebarRow) -> Bool {
    func isButton(_ row: SidebarRow) -> Bool { if case .createPage(.main) = row.kind { return true } else { return false } }
    func isNewPage(_ row: SidebarRow) -> Bool { if case .tab(let t, .main) = row.kind { return t.isNewPage } else { return false } }
    return (isButton(a) && isNewPage(b)) || (isNewPage(a) && isButton(b))
  }

  /// Rows of `rows` that were in `old` with other card ends (`SidebarRow.card`, not part of a row's identity) are given
  /// their row again.
  private func refreshCards(from old: [SidebarRow]) {
    guard old.contains(where: { $0.card != nil }) || rows.contains(where: { $0.card != nil }) else { return }
    let before = Dictionary(old.map { ($0.id, $0.card) }, uniquingKeysWith: { first, _ in first })
    for (i, row) in rows.enumerated() {
      guard let card = before[row.id], card != row.card, let (table, index) = place(ofRow: i) else { continue }
      // Now (or no longer) the card's first or last row: its height changes with the card's room.
      if card?.paddingTop != row.card?.paddingTop || card?.paddingBottom != row.card?.paddingBottom {
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = 0
          ctx.allowsImplicitAnimation = false
          table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: index))
        }
      }
      guard let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? HostingCellView else { continue }
      configure(cell, for: row, atTop: rowAtTop(row, index: index, in: table))
    }
  }

  /// A page's row kept by its id draws its page's depth as it is now. The depth comes with the row as its cell takes it
  /// (`TabRow.show`), and a row kept in its place isn't given it again: a page made a subpage, or a page of its own, where
  /// it is (⌥→ / ⌥←, the command bar, a drag sideways, or into the slot its row already showed) would keep drawing its
  /// old depth, as if the change hadn't happened. Only rows with a view: one made later takes its row then.
  private func refreshDepths() {
    for (table, offset) in [(table, 0), (sideTable, sideStart)] {
      guard let table else { continue }
      table.enumerateAvailableRowViews { rowView, index in
        let i = offset + index
        guard i < rows.count, rowView.numberOfColumns > 0, let cell = rowView.view(atColumn: 0) as? HostingCellView,
              cell.rowID == rows[i].id, cell.pageRow?.drawsStaleDepth(card: rows[i].card) == true else { return }
        configure(cell, for: rows[i], atTop: rowAtTop(rows[i], index: index, in: table))
      }
    }
  }

  /// What one table does for a row change, read before `rows` changes (the old rows' places on screen).
  private enum TableChange {
    case none
    /// Rows only moved (every drag move inside a part): the views stay where they are and the changed ones show their
    /// new rows.
    case moves(NSTableView, changed: IndexSet, origins: [SidebarRow.RowID: CGFloat], heightsChanged: Bool, rows: [SidebarRow])
    /// Insertions and removals: the final layout at once, with GPU fade-out ghosts for visible removed rows (`fadeOut`)
    /// and render-server slide / fade-in for surviving and inserted rows (`animateRowLayers`). `fadeIn`: kept rows that
    /// fade in where they now are instead of sliding there.
    case layout(NSTableView, removals: IndexSet, insertions: IndexSet, fadeIn: IndexSet, fadeOut: IndexSet,
                origins: [SidebarRow.RowID: CGFloat], rows: [SidebarRow])
  }

  /// Temporary render-server snapshot layers fading out removed visible rows (`makeFadeOutGhosts`).
  private var fadeOutGhosts: [CALayer] = []

  private func clearFadeOutGhosts() {
    guard !fadeOutGhosts.isEmpty else { return }
    for ghost in fadeOutGhosts { ghost.removeFromSuperlayer() }
    fadeOutGhosts.removeAll()
  }

  /// Captures visible removed rows as lightweight `CALayer` ghosts before `removeRows(withAnimation: [])`, so closing a
  /// tab fades out and slides surviving rows purely on Core Animation without NSTableView's main-thread row redraws.
  private func startFadeOutGhosts(at indexes: IndexSet, in table: NSTableView) {
    guard !indexes.isEmpty, indexes.count <= 6, let hostLayer = table.layer else { return }
    let duration = Motion.duration(0.1)
    let timing = CAMediaTimingFunction(name: .easeInEaseOut)
    let scale = table.window?.backingScaleFactor ?? 2
    var added: [CALayer] = []
    for i in indexes {
      guard let rowView = table.rowView(atRow: i, makeIfNecessary: false),
            rowView.bounds.width > 0, rowView.bounds.height > 0,
            let rep = rowView.bitmapImageRepForCachingDisplay(in: rowView.bounds) else { continue }
      rowView.cacheDisplay(in: rowView.bounds, to: rep)
      guard let cg = rep.cgImage else { continue }
      let ghost = CALayer()
      ghost.contents = cg
      ghost.contentsScale = scale
      ghost.frame = rowView.layer?.frame ?? rowView.frame
      ghost.zPosition = -1
      ghost.opacity = 0
      ghost.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull()]
      hostLayer.addSublayer(ghost)
      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = 1
      fade.toValue = 0
      fade.duration = Motion.duration(0.1)
      fade.timingFunction = timing
      ghost.add(fade, forKey: "dew.fadeOut")
      added.append(ghost)
    }
    guard !added.isEmpty else { return }
    fadeOutGhosts.append(contentsOf: added)
    Task { @MainActor [weak self, added] in
      try? await Task.sleep(for: .seconds(duration + 0.02))
      for ghost in added { ghost.removeFromSuperlayer() }
      self?.fadeOutGhosts.removeAll { layer in added.contains { $0 === layer } }
    }
  }

  private func plan(_ table: NSTableView, from old: [SidebarRow], to newRows: [SidebarRow], animate: Bool,
                    smoothPinDrop: Bool = false) -> TableChange {
    let oldIDs = old.map(\.id), newIDs = newRows.map(\.id)
    guard oldIDs != newIDs else { return .none }
    let newIDSet = Set(newIDs)
    // Every change keeps the table's size unless rows come or go: a table resize tells every prepared row that its
    // geometry in the window changed. `NSTableView.moveRow` resized the table three times per move (−1 row, +1 row at
    // the average row height, then the real height).
    if oldIDs.count == newIDs.count, newIDSet == Set(oldIDs) {
      var changed = IndexSet()
      for i in newIDs.indices where oldIDs[i] != newIDs[i] { changed.insert(i) }
      let origins = animate ? rowOrigins(of: old, at: changed, in: table) : [:]
      let heightsChanged = changed.contains { rowHeight(old[$0], in: table, at: $0) != rowHeight(newRows[$0], in: table, at: $0) }
      return .moves(table, changed: changed, origins: origins, heightsChanged: heightsChanged, rows: newRows)
    }
    let visible = table.rows(in: table.visibleRect)
    var removals = IndexSet()
    var insertions = IndexSet()
    var visibleRowGoesAway = false
    for change in newIDs.difference(from: oldIDs) {
      switch change {
      case .remove(let offset, let id, _):
        removals.insert(offset)
        if !newIDSet.contains(id), NSLocationInRange(offset, visible) { visibleRowGoesAway = true }
      case .insert(let offset, _, _):
        insertions.insert(offset)
      }
    }
    // With Classic sidebar off, a fresh New Page sits right under its button, which stays, and the page's row fades out
    // like any other. With it on, a fresh New Page left (Esc, a click out) takes its section's New Page row's place and
    // the button goes at once, so the page's row goes at once and the button fades in where it was. Not during a drag.
    var swapped = IndexSet()
    if !PinnedSection.isEnabled, app.sidebar.tabDrag == nil {
      for i in removals {
        guard case .tab(let tab, let section) = old[i].kind, tab.isFreshNewPage, !newIDSet.contains(old[i].id),
              i + 1 < old.count, case .createPage(let next) = old[i + 1].kind, next == section else { continue }
        swapped.insert(i)
      }
    }
    let swappedButtons = Set(swapped.map { old[$0 + 1].id })
    // Every other row going away in sight is the section's button giving way to the empty workspace's one.
    let swapsBack = !swapped.isEmpty && removals.allSatisfy { i in
      guard !newIDSet.contains(old[i].id), NSLocationInRange(i, visible), !swapped.contains(i) else { return true }
      if case .createPage = old[i].kind { return true }
      return false
    }
    let fadeIn = !swapsBack ? IndexSet() : IndexSet(newRows.indices.filter { i in
      guard case .createPage = newRows[i].kind else { return false }
      return swappedButtons.contains(newRows[i].id) || insertions.contains(i)
    })
    // An empty workspace's button turning into its New Page, or back (`SidebarRowsBuilder.loneFreshNewPage`): one row
    // for the other in the same place. The one going leaves at once and the other fades in there; nothing slides.
    if removals.count == 1, removals == insertions, let i = removals.first, Self.isButtonPageSwap(old[i], newRows[i]) {
      return .layout(table, removals: removals, insertions: insertions, fadeIn: [], fadeOut: [], origins: [:], rows: newRows)
    }
    var fadeOut = IndexSet()
    if animate, visibleRowGoesAway, !swapsBack, !smoothPinDrop {
      for i in removals where !newIDSet.contains(old[i].id) && NSLocationInRange(i, visible) {
        fadeOut.insert(i)
      }
    }
    // The table's own animation moved the row views frame by frame on the main thread, and every frame laid each moving
    // row out again and recomputed the window's drag margins and cursor.
    var around = IndexSet()
    let margin = insertions.count + removals.count + 1
    if visible.length > 0 {
      around.insert(integersIn: max(0, visible.location - margin)..<min(old.count, visible.location + visible.length + margin))
    }
    around.formUnion(removals)
    var origins = animate ? rowOrigins(of: old, at: around, in: table) : [:]
    // A swapped-back button fades in where it is, not sliding up from its old place.
    for i in fadeIn { origins[newRows[i].id] = nil }
    return .layout(table, removals: removals, insertions: insertions, fadeIn: fadeIn, fadeOut: fadeOut, origins: origins, rows: newRows)
  }

  private func perform(_ change: TableChange, animate: Bool, actionsHeightRow: Int? = nil,
                       actionsOldBottom: CGFloat? = nil, smoothPinDrop: Bool = false) {
    switch change {
    case .none:
      break
    case .moves(let table, let changed, let origins, let heightsChanged, let newRows):
      // The prepared cells take their new rows directly: `reloadData(forRowIndexes:)` also rebuilt the key-view loop of
      // each reloaded row, a synchronous focus traversal (~3 ms per row). Rows without a view get the right content
      // from the data source when they are created.
      for i in changed {
        if let cell = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? HostingCellView {
          configure(cell, for: newRows[i], atTop: rowAtTop(newRows[i], index: i, in: table))
        }
      }
      if heightsChanged {
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = 0
          ctx.allowsImplicitAnimation = false
          table.noteHeightOfRows(withIndexesChanged: changed)
        }
      }
      if animate {
        animateRowLayers(newRows, from: origins, only: changed, inserted: [], in: table, scrolledBy: followInPass(table))
      }
    case .layout(let table, let removals, let insertions, let fadeIn, let fadeOut, let origins, let newRows):
      if animate, !fadeOut.isEmpty { startFadeOutGhosts(at: fadeOut, in: table) }
      // On lock-drop collapse, snapshot the outgoing drop pill before AppKit removes its row so it smoothly glides
      // back up under the workspace title / "Main" label — identical to the scrolled `stickyDrop` collapse.
      var collapseSnapshot: (image: CGImage, frame: NSRect, opacity: Float, offset: CGFloat, scale: CGFloat)?
      if smoothPinDrop, animate, removals.count == 1, let removedIdx = removals.first,
         let rowView = table.rowView(atRow: removedIdx, makeIfNecessary: false),
         rowView.bounds.width > 0, rowView.bounds.height > 0,
         let rep = rowView.bitmapImageRepForCachingDisplay(in: rowView.bounds) {
        rowView.cacheDisplay(in: rowView.bounds, to: rep)
        if let cg = rep.cgImage {
          let opacity = rowView.layer?.presentation()?.opacity ?? rowView.layer?.opacity ?? 1
          let cellLayer = table.view(atColumn: 0, row: removedIdx, makeIfNecessary: false)?.layer
          let offset = cellLayer.flatMap { l in l.presentation().map { $0.position.y - l.position.y } } ?? 0
          collapseSnapshot = (cg, rowView.frame, opacity, offset, table.window?.backingScaleFactor ?? 2)
        }
      }
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0
        ctx.allowsImplicitAnimation = false
        table.beginUpdates()
        if !removals.isEmpty { table.removeRows(at: removals, withAnimation: []) }
        if !insertions.isEmpty { table.insertRows(at: insertions, withAnimation: []) }
        table.endUpdates()
        if let i = actionsHeightRow {
          if let cell = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? HostingCellView {
            configure(cell, for: newRows[i], atTop: isActionsAtTop(i, in: table))
          }
          table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: i))
        }
        if smoothPinDrop, !insertions.isEmpty {
          table.layoutSubtreeIfNeeded()
        }
      }
      if animate {
        if let snap = collapseSnapshot, let tableLayer = table.layer {
          animatePinDropCollapseSnapshot(snap.image, frame: snap.frame, fromOpacity: snap.opacity,
                                          fromOffset: snap.offset, scale: snap.scale, in: tableLayer)
        }
        animateRowLayers(newRows, from: origins, only: nil, inserted: insertions.union(fadeIn), in: table,
                         smoothPinDrop: smoothPinDrop, actionsHeightRow: actionsHeightRow,
                         actionsOldBottom: actionsOldBottom, scrolledBy: smoothPinDrop ? 0 : followInPass(table))
      }
    }
  }

  /// Row `index` of `table` is right under the workspace's title and hairline: the list's first row (the hairline's
  /// own, without a Pinned section).
  private func isListTop(_ index: Int, in table: NSTableView) -> Bool {
    guard table === self.table else { return false }
    return index == 0 || (index == 1 && Self.isActions(rows.first))
  }

  /// Effective `atTop` flag for `row` (uses `isActionsAtTop` for `.actions` so frozen drag layouts stay in sync).
  private func rowAtTop(_ row: SidebarRow, index: Int, in table: NSTableView) -> Bool {
    Self.isActions(row) ? isActionsAtTop(index, in: table) : isListTop(index, in: table)
  }

  /// `.actions` as row 0 directly under the workspace title (`Sidebar.titleToActions` sits above it).
  private func isActionsAtTop(_ index: Int, in table: NSTableView) -> Bool {
    guard table === self.table else { return false }
    if let frozen = frozenActionsLayout { return frozen.atTop }
    return index == 0
  }

  /// `.actions` at row 1 directly under Main's section label (no pinned pages): centers the hairline symmetrically between
  /// the "Main" label and "New Main Page".
  private func isActionsAfterHeader(_ index: Int, in table: NSTableView) -> Bool {
    guard table === self.table else { return false }
    if let frozen = frozenActionsLayout { return frozen.followsHeader }
    guard index == 1, case .header(.main)? = rows.first?.kind else { return false }
    return true
  }

  /// The tour's sidebar step is on: the drop areas say what their parts are for, and are as tall as that takes.
  private var explainsSections: Bool {
    app.sidebar.tabDrag == nil && workspace?.liveState.showsSections == true && !HintLook.sidebarOneAtATime
  }

  private func rowHeight(_ row: SidebarRow, in table: NSTableView, at index: Int) -> CGFloat {
    // The first and last rows of a folder's card: its room above and under them too.
    let card = (row.card?.paddingTop ?? 0) + (row.card?.paddingBottom ?? 0)
    return card + plainHeight(row, in: table, at: index)
  }

  private func plainHeight(_ row: SidebarRow, in table: NSTableView, at index: Int) -> CGFloat {
    switch row.kind {
    case .header:
      return TabListRowMetrics.dividerHeight(atTop: isListTop(index, in: table))
    case .actions:
      return TabListRowMetrics.actionsRowHeight(atTop: isActionsAtTop(index, in: table),
                                                followsHeader: isActionsAfterHeader(index, in: table))
    case .pinDropArea(let taken):
      if app.sidebar.tabDrag != nil {
        let hasCreate = !(base?.hidesCreatePage ?? app.preferences.buttonLayout.hides(.newPageRow))
        return TabListRowMetrics.inPlacePinDropHeight(atTop: isActionsAtTop(index, in: table),
                                                      followsHeader: isActionsAfterHeader(index, in: table),
                                                      hasCreatePage: hasCreate)
      }
      let height = TabListRowMetrics.pinDropAreaHeight(width: table.bounds.width, explains: explainsSections)
      return taken ? height - RowSize.pitch : height
    case .createPage(.main):
      if app.sidebar.tabDrag != nil, table === self.table, index > 0,
         case .pinDropArea? = self.row(index - 1, in: table)?.kind {
        return TabListRowMetrics.mainDragStripHeight(atTop: isActionsAtTop(index - 1, in: table))
      }
      return RowSize.pitch
    case .tab, .createPage, .folder, .folderDropArea: return RowSize.pitch
    case .divider: return FolderMetrics.dividerRowHeight
    case .newChat, .liveWall: return RowSize.pitch
    case .hubHeader: return TabListRowMetrics.dividerHeight(atTop: false)
    case .emptyDropArea(let section):
      let natural = TabListRowMetrics.emptyDropAreaHeight(for: section, width: table.bounds.width,
                                                          quick: workspace?.isQuick == true && workspace?.tabs.isEmpty == true,
                                                          quickKeys: app.glyphs(.goToQuick), explains: explainsSections)
      return section == .side && !explainsSections ? max(natural, sideDropAreaHeight ?? 0) : natural
    }
  }

  // MARK: Rows sized to the list's width

  /// An empty area's text wraps to the list's width (`EmptyTabsDropAreaView.height`), and the tables keep the heights
  /// they were given (no automatic row heights). When a table's width changes (the sidebar's edge dragged, its width
  /// set), its empty and lock drop areas whose height at the new width isn't the one the table has take it, at once,
  /// without animation. Only those rows, only when their height changed: their text takes another number of lines at a
  /// few widths across 180–350 pt, and every other frame of a drag notes nothing. Hiding the sidebar doesn't change its
  /// width (`ShellGeometry` moves it past the window's edge at its width).
  func tableWidthChanged(_ table: NSTableView) {
    // In the middle of a row change the table's rows aren't the controller's yet: the change measures its rows itself.
    guard table.numberOfRows == numberOfRows(in: table) else { return }
    let start = table === sideTable ? sideStart : 0
    let found = widthRows ?? rows.indices.filter {
      switch rows[$0].kind {
      case .emptyDropArea, .pinDropArea: return true
      default: return false
      }
    }
    widthRows = found
    var changed = IndexSet()
    for i in found where i >= start && i - start < table.numberOfRows {
      let index = i - start
      if abs(rowHeight(rows[i], in: table, at: index) - table.rect(ofRow: index).height) >= 0.5 { changed.insert(index) }
    }
    guard !changed.isEmpty else { return }
    // The Side section and the pinned New Page rows follow Main's new height in `onResize`, right after the container
    // has placed both parts (a table's width changes only there, inside `place()`, which reads the pins as it goes).
    Self.withoutAnimation { table.noteHeightOfRows(withIndexesChanged: changed) }
  }

  /// The rows (of `rows`) whose height follows the list's width: the empty and lock drop areas, found once per row
  /// change, so a width change looks at those alone.
  private var widthRows: [Int]?

  // MARK: The Side section's place

  /// The Side section's drop area's height during a drag (`placeSideSection`).
  private var sideDropAreaHeight: CGFloat?
  /// Whether that drop area grew to fit the split screen's icon (`SideSectionPlacement.dropAreaGrows`).
  private var sideDropAreaGrows = false

  /// Puts the Side section right under Main, or on the list's bottom edge as tall as its pages once Main reaches it, up
  /// to 70 % of the window's height, and sizes an empty Side section's drop area during a drag: as tall as its text
  /// needs, like Main's, or with the split screen's icon above its text on the list's bottom edge once Main fills the
  /// list (`SideSectionPlacement`). Runs after every row change and when the list's size changes.
  func placeSideSection(animated: Bool, smoothPinDrop: Bool = false) {
    guard let container, let table, let sideTable else { return }
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabList.placeSide", launchTally) }
    guard sideStart < rows.count else {
      container.setSideTop(nil, animated: false)
      sideDropAreaHeight = nil
      sideDropAreaGrows = false
      return
    }
    let windowHeight = container.window?.contentView?.bounds.height ?? container.bounds.height
    let listTop = container.window?.contentView.map { $0.bounds.height - container.convert(NSPoint.zero, to: nil).y } ?? 0
    let listHeight = container.bounds.height
    let mainHeight = Self.contentHeight(of: table)
    // While a page is dragged an empty Side section is its drop area, counted at the height its text needs.
    let drop = (0..<sideTable.numberOfRows).last.flatMap { i -> Int? in
      if case .emptyDropArea(.side)? = row(i, in: sideTable)?.kind { return i } else { return nil }
    }
    let others = drop.map { drop in
      (0..<drop).reduce(CGFloat(0)) { sum, i in sum + (row(i, in: sideTable).map { rowHeight($0, in: sideTable, at: i) } ?? 0) }
    }
    let natural = TabListRowMetrics.emptyDropAreaHeight(for: .side, width: sideTable.bounds.width)
    let sideHeight = others.map { $0 + natural } ?? Self.contentHeight(of: sideTable)
    // While its drop area is the target the Side section stays where it is, grown or not. The area is
    // there because the dragged side pages are shown elsewhere; as the target it takes their slot out of Main, and
    // following Main's rows would move it from under the pointer: up with a short Main, leaving the pointer under it,
    // or down from the mark when Main no longer fills the list without the slot, the next move making the slot again.
    // A list shrinking under it raises it, so it still fits on the bottom edge (`heldTop`).
    let held = drop != nil && (app.sidebar.tabDrag?.hoveredTarget == .emptyArea(.side) || app.sidebar.tabDrag?.keptEmpty == .side)
      ? container.sideTop.map {
        SideSectionPlacement.heldTop(current: $0, mainHeight: mainHeight, sideHeight: sideHeight, grows: sideDropAreaGrows,
                                     listTop: listTop, listHeight: listHeight, windowHeight: windowHeight)
      } : nil
    let top = held ?? SideSectionPlacement.top(mainHeight: mainHeight, sideHeight: sideHeight, dragging: drop != nil,
                                               listTop: listTop, listHeight: listHeight, windowHeight: windowHeight)
    container.setSideTop(top, animated: animated, smoothPinDrop: smoothPinDrop)
    guard let drop, let others else {
      sideDropAreaHeight = nil
      sideDropAreaGrows = false
      return
    }
    let grows = held != nil
      ? sideDropAreaGrows
      : SideSectionPlacement.dropAreaGrows(mainHeight: mainHeight, sideHeight: sideHeight, listHeight: listHeight)
    sideDropAreaGrows = grows
    let height = grows
      ? SideSectionPlacement.dropAreaHeight(natural: natural, sideHeight: listHeight - top, others: others)
      : natural
    guard height != sideDropAreaHeight else { return }
    sideDropAreaHeight = height
    // A switch during a drag holds the Side table with its kept views: they stay in view through this height note too.
    let kept = keptViewsRect(of: sideTable)
    let keeper = kept == nil ? nil : sideTable as? TabListNSTableView
    keeper?.keptRowsRect = kept
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0
      ctx.allowsImplicitAnimation = false
      sideTable.noteHeightOfRows(withIndexesChanged: [drop])
    }
    keeper?.keptRowsRect = nil
  }

  /// The height of `table`'s rows, laid out in full.
  private static func contentHeight(of table: NSTableView) -> CGFloat {
    table.numberOfRows > 0 ? table.rect(ofRow: table.numberOfRows - 1).maxY : 0
  }

  /// How far a dragged page can scroll a part (`dragScrollParts`, `scrollPart`): its table's frame, as main has it; the
  /// app's table, whose re-tile during its rows' fade keeps the fading rows' room (Main 38 pt taller than its
  /// rows, so the bottom zone took a page held still on the Side section's New Page button), reads its rows instead
  /// (`TabListNSTableView.scrollsByRows`, set only by the app).
  private static func scrollRoomHeight(of table: NSTableView) -> CGFloat {
    (table as? TabListNSTableView)?.scrollsByRows == true ? contentHeight(of: table) : table.frame.height
  }

  /// The Main list has more rows than its part of the sidebar shows: it scrolls. (Tips: "too many pages" is this,
  /// whatever their number.)
  var mainListOverflows: Bool {
    guard let table, let clip = container?.main.scroll.contentView else { return false }
    return Self.contentHeight(of: table) > clip.bounds.height + 1
  }

  // MARK: Scrolling under a dragged page

  /// Main's pages, pushed down or back up by the stuck "Drop here to lock" in a pass whose rows slide (a drag's start or
  /// drop): their slides go the whole way, without the push's own glide on top (it went the other way meanwhile, and the
  /// rows overshot and came back).
  private func takePushIntoSlides(_ shiftMoved: CGFloat, of scroll: NSScrollView) {
    guard abs(shiftMoved) > 0.5 else { return }
    scroll.layer?.removeAnimation(forKey: "dew.lockDrop.scroll")
  }

  /// Where Main's rows in view and around them are drawn, from the top of Main's part, with any slide in flight: read
  /// before a drop's row change (`slideMainRows`).
  private func mainRowTops() -> [SidebarRow.RowID: CGFloat] {
    guard let container, let table else { return [:] }
    let offset = container.main.scroll.contentView.bounds.minY
    let visible = table.rows(in: table.visibleRect)
    // As far as the list can move under them: its own height.
    let margin = Int((container.bounds.height / RowSize.pitch).rounded(.up)) + 1
    var tops: [SidebarRow.RowID: CGFloat] = [:]
    for i in max(0, visible.location - margin)..<min(sideStart, visible.location + visible.length + margin) {
      guard let row = row(i, in: table) else { continue }
      var y = table.rect(ofRow: i).minY - offset
      if let layer = table.rowView(atRow: i, makeIfNecessary: false)?.layer, let shown = layer.presentation() {
        y += shown.position.y - layer.position.y
      }
      tops[row.id] = y
    }
    return tops
  }

  /// A drop puts the projection's order in place at once, and Main's rows that move with it slide from where they were
  /// drawn (`tops`): the dragged page's row going from above them, and, at the list's end, the list coming down into the
  /// room the drag's Side section gives back (it was moved up by `shiftForDragStart`, or scrolled there under the page).
  /// `shiftMoved`: how far the stuck "Drop here to lock" moved Main's pages meanwhile (up as it went with the drag).
  private func slideMainRows(from tops: [SidebarRow.RowID: CGFloat], shiftMoved: CGFloat) {
    guard let container, let table else { return }
    let offset = container.main.scroll.contentView.bounds.minY
    takePushIntoSlides(shiftMoved, of: container.main.scroll)
    let visible = table.rows(in: table.visibleRect)
    lastSlides = [:]
    for i in visible.location..<visible.location + visible.length {
      guard let row = row(i, in: table), let layer = table.rowView(atRow: i, makeIfNecessary: true)?.layer else { continue }
      if let top = tops[row.id] {
        slide(row, layer, from: top - (table.rect(ofRow: i).minY - offset) - shiftMoved)
      } else if abs(shiftMoved) > 0.5 {
        slide(row, layer, from: -shiftMoved)  // with the push, as its glide had it
      }
    }
  }

  /// Draws `row`'s `layer` `dy` points from its place, then slides it there (the rows' 0.1 s ease-in-out).
  private func slide(_ row: SidebarRow, _ layer: CALayer, from dy: CGFloat) {
    // A Tidy glide still under way gives way entirely, its dim and raise and its scroll too (`animateRowLayers`).
    layer.removeAnimation(forKey: "dew.slide")
    layer.removeAnimation(forKey: "dew.scroll")
    layer.removeAnimation(forKey: "dew.dim")
    layer.zPosition = 0
    guard abs(dy) > 0.5 else { return }
    let slide = CABasicAnimation(keyPath: "position")
    slide.isAdditive = true
    slide.fromValue = NSValue(point: NSPoint(x: 0, y: dy))
    slide.toValue = NSValue(point: .zero)
    slide.duration = Motion.duration(0.1)
    slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    layer.add(slide, forKey: "dew.slide")
    lastSlides[row.id] = dy
  }

  /// The list's parts while a page is dragged, in window coordinates from the top-left (as the drag's): Main's, then the
  /// Side section's when it shows (`DragEdgeScroll`).
  func dragScrollParts() -> [DragEdgeScroll.Part]? {
    guard let container, let table, let sideTable, let content = container.window?.contentView else { return nil }
    return [(0, container.main, table), (1, container.side, sideTable)].compactMap { id, part, table in
      let visibleHeight = part.sticky.map { max(0, $0.top) } ?? part.frame.height
      guard !part.scroll.isHidden, visibleHeight > 0 else { return nil }
      // Use the stationary part bounds (not `part.scroll.frame`, which shifts down during stuck lock-drop reveal).
      let top = content.bounds.height - container.convert(NSPoint(x: 0, y: part.frame.minY), to: nil).y
      let offset = part.scroll.contentView.bounds.minY
      let end = Self.scrollRoomHeight(of: table) - visibleHeight + part.scroll.contentInsets.bottom
      // The part's top edge is its section's label: its title ("Main", "Side") stuck there or as its first row, else the
      // unit stuck there (the line and the New Page button). Rows that take a page (the Pinned
      // section's, the unit under a stuck title) aren't: the zone stays on the title, as it was before the titles stuck.
      let labelHeight: CGFloat
      if part.label != nil, let title = titleRow(in: table) {
        labelHeight = table.rect(ofRow: title).height
      } else if let label = part.label {
        labelHeight = label.height
      } else if let first = row(0, in: table), case .header = first.kind {
        labelHeight = rowHeight(first, in: table, at: 0)
      } else {
        labelHeight = 0
      }
      return DragEdgeScroll.Part(id: id, top: top, bottom: top + visibleHeight,
                                 labelHeight: labelHeight, canScrollUp: offset > 0.5,
                                 canScrollDown: offset < end - 0.5)
    }
  }

  /// Whether `point` (window, from the top-left) is over the rows' column.
  func isInRowsColumn(_ point: CGPoint) -> Bool {
    guard let table, let content = table.window?.contentView else { return false }
    let local = table.convert(NSPoint(x: point.x, y: content.bounds.height - point.y), from: nil)
    return local.x >= table.bounds.minX && local.x < table.bounds.maxX
  }

  /// `y` (window, from the top) where a dragged page is on the rows. In a scroll zone past the list's edge (the top one
  /// reaches into the room under the workspace title, the bottom one past the list's bottom edge): on the rows at that
  /// edge, the slot following them as they scroll by. On the Side section's first rows while they scroll Main down
  /// (`zone`): on Main's last rows in view, half a row up from its edge, the slot going down with them.
  func dragHitY(_ y: CGFloat, zone: (part: Int, edge: DragEdgeScroll.Edge)?) -> CGFloat {
    guard let parts = dragScrollParts(), let first = parts.first, let last = parts.last else { return y }
    if y < first.top || y > last.bottom {
      guard DragEdgeScroll.zones(parts).contains(where: { $0.contains(y) }) else { return y }
      return y < first.top ? first.top + 0.5 : last.bottom - 0.5
    }
    if sideInMainScroll, let header = emptySideHeaderInMain(),
       y >= header.frameTopY, y < header.frameTopY + header.height, y >= first.top, y <= first.bottom {
      return max(first.top + 0.5, header.frameTopY - RowSize.pitch / 2)
    }
    guard parts.count > 1, y > first.bottom else { return y }
    let scrollsMain = zone.map { $0 == (0, .bottom) } == true
    guard scrollsMain || isOnEmptySideLabel(y, parts: parts) else { return y }
    // Main's rows can end above its part's edge: the Side section held where it was over a slot taken out of Main
    // (`placeSideSection`). Then Main's last row is its New Page row: Main's end, no row moving.
    return min(first.bottom, mainRowsBottom() ?? first.bottom) - RowSize.pitch / 2
  }

  /// Whether `point` (window, from the top-left) is on the label of a Side section that shows only the split screen's
  /// drop area (empty, while a page is dragged): Main's end (`dragHitY`).
  func isOnEmptySideLabel(_ point: CGPoint) -> Bool {
    guard isInRowsColumn(point), let parts = dragScrollParts() else { return false }
    return isOnEmptySideLabel(point.y, parts: parts)
  }

  private func isOnEmptySideLabel(_ y: CGFloat, parts: [DragEdgeScroll.Part]) -> Bool {
    if parts.count > 1, y >= parts[1].top, y < parts[1].top + parts[1].labelHeight, let sideTable,
       case .emptyDropArea? = row(1, in: sideTable)?.kind {
      return true
    }
    if sideInMainScroll, let first = parts.first, let header = emptySideHeaderInMain(),
       y >= first.top, y <= first.bottom, y >= header.frameTopY, y < header.frameTopY + header.height {
      return true
    }
    return false
  }

  /// When `sideInMainScroll` appends the empty Side header + drop area to Main's table, returns the header's top-left
  /// window y and height so hovering the "Side" label routes to Main's end instead of dropping into Side.
  private func emptySideHeaderInMain() -> (frameTopY: CGFloat, height: CGFloat)? {
    guard sideInMainScroll, let table, let content = table.window?.contentView, table.numberOfRows >= 2 else { return nil }
    let headerIdx = table.numberOfRows - 2
    guard case .header(.side)? = row(headerIdx, in: table)?.kind,
          case .emptyDropArea(.side)? = row(headerIdx + 1, in: table)?.kind else { return nil }
    let rect = table.convert(table.rect(ofRow: headerIdx), to: nil)
    return (content.bounds.height - rect.maxY, rect.height)
  }

  /// Where Main's last row ends (window, from the top), nil without rows.
  private func mainRowsBottom() -> CGFloat? {
    guard let table, table.numberOfRows > 0, let content = table.window?.contentView else { return nil }
    let end = table.rect(ofRow: table.numberOfRows - 1).maxY
    return content.bounds.height - table.convert(NSPoint(x: 0, y: end), to: nil).y
  }

  /// Scrolls part `id` of `dragScrollParts` by `dy` points (down the list when positive), as far as its rows go. Returns
  /// whether it moved.
  func scrollDragPart(_ id: Int, by dy: CGFloat) -> Bool {
    guard let container, let table = id == 0 ? table : sideTable else { return false }
    let scroll = id == 0 ? container.main.scroll : container.side.scroll
    stopFollowing()
    return !scroll.isHidden && scrollPart(scroll, of: table, by: dy) != nil
  }

  /// Scrolls `scroll` by `dy`, within its rows; the distance it moved, or nil.
  private func scrollPart(_ scroll: NSScrollView, of table: NSTableView, by dy: CGFloat) -> CGFloat? {
    let clip = scroll.contentView
    let from = clip.bounds.minY
    let to = min(max(0, Self.scrollRoomHeight(of: table) - scroll.frame.height + scroll.contentInsets.bottom), max(0, from + dy))
    guard abs(to - from) > 0.01 else { return nil }
    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: to))
    scroll.reflectScrolledClipView(clip)
    return to - from
  }

  /// Where the old rows at `indexes` are on screen right now (table coordinates, top edge): the row's frame plus any
  /// slide still in flight, so a row that moves again continues from where it is drawn.
  private func rowOrigins(of old: [SidebarRow], at indexes: IndexSet, in table: NSTableView) -> [SidebarRow.RowID: CGFloat] {
    var origins: [SidebarRow.RowID: CGFloat] = [:]
    origins.reserveCapacity(indexes.count)
    for i in indexes where i < old.count {
      var y = table.rect(ofRow: i).minY
      if let layer = table.rowView(atRow: i, makeIfNecessary: false)?.layer, let shown = layer.presentation() {
        y += shown.position.y - layer.position.y
      }
      origins[old[i].id] = y
    }
    return origins
  }

  /// Render-server animations on the visible row views (0.1 s ease-in-out, like the table's own): slide from where
  /// the row was drawn, fade in inserted rows. Row-view layers are positioned in the table's flipped view space
  /// (position = frame origin), so a view-space offset is the layer-space offset (checked on screen captures by the
  /// ui test "sidebar: a reordered row slides from its old place to its new one").
  /// The slides started by the last row update (row → start offset in points; tests check them load-independently).
  private(set) var lastSlides: [SidebarRow.RowID: CGFloat] = [:]

  /// Temporary clip + snapshot layer used while collapsing the unscrolled `.pinDropArea` row so it glides back up
  /// cleanly under the workspace title / "Main" label.
  private var pinDropCollapseLayer: CALayer?
  private var pinDropCollapseWork: DispatchWorkItem?
  private weak var pinDropClippedRowView: NSTableRowView?
  private var pinDropMaskWork: DispatchWorkItem?

  private func clearPinDropTransitionLayers() {
    pinDropCollapseWork?.cancel()
    pinDropCollapseWork = nil
    pinDropCollapseLayer?.removeFromSuperlayer()
    pinDropCollapseLayer = nil
    pinDropMaskWork?.cancel()
    pinDropMaskWork = nil
    pinDropClippedRowView?.clipsToBounds = false
    pinDropClippedRowView?.layer?.masksToBounds = false
    pinDropClippedRowView = nil
  }

  private func animatePinDropCollapseSnapshot(_ image: CGImage, frame: NSRect, fromOpacity: Float,
                                               fromOffset: CGFloat, scale: CGFloat, in tableLayer: CALayer) {
    let duration = Motion.duration(0.22)
    // Stationary clip box at the removed row's frame: in flipped view space (+y down), placing the snapshot at -height
    // and gliding from height + fromOffset makes the solid box glide smoothly UP from its exact current drawn position.
    let startOffset = max(0, frame.height + fromOffset)
    guard startOffset > 0.5 else { return }
    let clipBox = CALayer()
    clipBox.frame = frame
    clipBox.masksToBounds = true
    clipBox.zPosition = -1
    let snap = CALayer()
    snap.contents = image
    snap.contentsScale = scale
    snap.frame = CGRect(x: 0, y: -frame.height, width: frame.width, height: frame.height)
    snap.opacity = fromOpacity
    clipBox.addSublayer(snap)
    tableLayer.addSublayer(clipBox)
    TabListContainerView.pinDropGlide(snap, from: startOffset)
    pinDropCollapseLayer = clipBox
    let work = DispatchWorkItem { [weak self, weak clipBox] in
      MainActor.assumeIsolated {
        guard let self, let clipBox, self.pinDropCollapseLayer === clipBox else { return }
        clipBox.removeFromSuperlayer()
        self.pinDropCollapseLayer = nil
        self.pinDropCollapseWork = nil
      }
    }
    pinDropCollapseWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02, execute: work)
  }

  private func animateRowLayers(_ newRows: [SidebarRow], from origins: [SidebarRow.RowID: CGFloat], only: IndexSet?,
                                inserted: IndexSet, in table: NSTableView, smoothPinDrop: Bool = false,
                                actionsHeightRow: Int? = nil, actionsOldBottom: CGFloat? = nil, scrolledBy: CGFloat = 0) {
    let visible = table.rows(in: table.visibleRect)
    guard visible.length > 0 else { return }
    let timing = smoothPinDrop ? CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                                : CAMediaTimingFunction(name: .easeInEaseOut)
    let baseDuration = Motion.duration(smoothPinDrop ? 0.22 : 0.1)
    // Tidy's reorder glides in: each moved page 0.07 s after the one above it, over 0.5 s and
    // softly, so you can follow where things went.
    let glide = table === self.table && workspace.map { AppExtras.sidebar?.takeTidyGlide(for: $0.id, app: app) ?? false } ?? false
    let glideTiming = CAMediaTimingFunction(controlPoints: 0.25, 0.85, 0.3, 1)
    var glideOrder = 0
    var raised: [CALayer] = []
    // `scrolledBy`: the list scrolled in this pass (`followInPass`), every row in view starting where it was drawn: a row
    // the pass didn't move slides that far too. In a plain pass the scroll is in each row's one slide; in Tidy's glide it
    // is a slide of its own on every row (`dew.scroll`, the glide's length and curve, at once), so the glide's stagger,
    // raise and dim go by each row's own move alone.
    let scrolled = abs(scrolledBy) > 0.5
    for i in visible.location..<min(visible.location + visible.length, newRows.count) {
      if let only, !only.contains(i), !scrolled { continue }
      let isNew = inserted.contains(i)
      guard let rowView = table.rowView(atRow: i, makeIfNecessary: isNew || scrolled) else { continue }
      if rowView.layer == nil { rowView.wantsLayer = true }
      guard let layer = rowView.layer else { continue }
      let origin = origins[newRows[i].id] ?? (scrolled && !isNew ? rowView.frame.minY : nil)
      if let oldY = origin {
        let moved: CGFloat = (smoothPinDrop && i == actionsHeightRow && actionsOldBottom != nil)
          ? (actionsOldBottom! - rowView.frame.maxY)
          : (oldY - rowView.frame.minY)
        let dy = glide ? moved : moved + scrolledBy
        // A glide still under way (an Undo right after Tidy) gives way entirely, its dim and raise and its scroll too.
        layer.removeAnimation(forKey: "dew.slide")
        layer.removeAnimation(forKey: "dew.dim")
        layer.removeAnimation(forKey: "dew.scroll")
        layer.zPosition = 0
        if glide, scrolled {
          let scroll = CABasicAnimation(keyPath: "position")
          scroll.isAdditive = true
          scroll.fromValue = NSValue(point: NSPoint(x: 0, y: scrolledBy))
          scroll.toValue = NSValue(point: .zero)
          scroll.duration = Motion.duration(Self.glideDuration)
          scroll.timingFunction = glideTiming
          layer.add(scroll, forKey: "dew.scroll")
        }
        guard abs(dy) > 0.5 else { continue }
        let slide = CABasicAnimation(keyPath: "position")
        slide.isAdditive = true
        slide.fromValue = NSValue(point: NSPoint(x: 0, y: dy))
        slide.toValue = NSValue(point: .zero)
        slide.duration = Motion.duration(smoothPinDrop ? 0.22 : 0.1)
        slide.timingFunction = timing
        if glide {
          slide.duration = Motion.duration(Self.glideDuration)
          slide.timingFunction = glideTiming
          slide.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + Motion.duration(Self.glideStagger) * Double(glideOrder)
          slide.fillMode = .backwards
          // Where rows cross, a page going up passes over the others, and one going down all but fades as it passes
          // under them, so their texts never read over each other.
          if dy * (table.isFlipped ? 1 : -1) > 0 {
            layer.zPosition = 1
            raised.append(layer)
          } else {
            let dim = CAKeyframeAnimation(keyPath: "opacity")
            dim.values = [1, 0.08, 0.08, 1]
            dim.keyTimes = [0, 0.2, 0.65, 1]
            dim.duration = slide.duration  // motion: follows the slide
            dim.beginTime = slide.beginTime  // motion: follows the slide
            dim.fillMode = .backwards
            layer.add(dim, forKey: "dew.dim")
          }
          glideOrder += 1
        }
        layer.add(slide, forKey: "dew.slide")
        lastSlides[newRows[i].id] = dy
      } else if isNew {
        layer.removeAnimation(forKey: "dew.slide")
        layer.removeAnimation(forKey: "dew.scroll")
        layer.removeAnimation(forKey: "dew.fade")
        if smoothPinDrop, case .pinDropArea = newRows[i].kind,
           let cell = table.view(atColumn: 0, row: i, makeIfNecessary: true) {
          // Glide the solid drop box down out from under the workspace title / "Main" label in flipped view space
          // (-height -> 0), identical to `TabListContainerView.setLabel` (no `isGeometryFlipped` check).
          cell.wantsLayer = true
          rowView.clipsToBounds = true
          layer.masksToBounds = true
          rowView.layoutSubtreeIfNeeded()
          let dropH = rowView.bounds.height > 0.5 ? rowView.bounds.height : table.rect(ofRow: i).height
          if let cellLayer = cell.layer {
            TabListContainerView.pinDropGlide(cellLayer, from: -dropH)
          }
          pinDropClippedRowView = rowView
          let work = DispatchWorkItem { [weak self, weak rowView] in
            MainActor.assumeIsolated {
              guard let self, let rowView, self.pinDropClippedRowView === rowView else { return }
              rowView.clipsToBounds = false
              rowView.layer?.masksToBounds = false
              self.pinDropClippedRowView = nil
              self.pinDropMaskWork = nil
            }
          }
          pinDropMaskWork = work
          DispatchQueue.main.asyncAfter(deadline: .now() + baseDuration + 0.02, execute: work)
        } else {
          let fade = CABasicAnimation(keyPath: "opacity")
          fade.fromValue = 0
          fade.toValue = 1
          fade.duration = Motion.duration(smoothPinDrop ? 0.22 : 0.1)
          fade.timingFunction = timing
          layer.add(fade, forKey: "dew.fade")
        }
      }
    }
    if !raised.isEmpty {
      let done = Motion.duration(Self.glideDuration + Self.glideStagger * Double(glideOrder))
      Task { @MainActor [raised] in
        try? await Task.sleep(for: .seconds(done))
        // A row still sliding is a later glide's: it lowers it when that ends.
        for layer in raised where layer.animation(forKey: "dew.slide") == nil { layer.zPosition = 0 }
      }
    }
  }

  /// Tidy's glide (`animateRowLayers`): each moved row's slide, and the wait before the next row's.
  /// As designed: they play at the app's length (`Motion`).
  private static let glideDuration: CFTimeInterval = 0.5, glideStagger: CFTimeInterval = 0.07

  /// Scrolls the folder's row into view (Lazy Search's "Folders" row).
  func scrollToFolder(_ id: UUID, animated: Bool = false) {
    guard let i = rows.firstIndex(where: { if case .folder(let f) = $0.kind { return f.id == id } else { return false } }) else { return }
    scrollRowToVisible(i, animated: animated)
  }

  /// `pageChanged`: the page in front changed (`trackActiveTab`), which ends a hand-over's rest at the top (`restsAtTop`).
  func scrollToActive(animated: Bool = false, pageChanged: Bool = false) {
    guard app.sidebar.tabDrag == nil, let active = workspace?.activeTab, let i = rowIndex(ofTab: active.id) else { return }
    startFollowing(handOver: false)
    if pageChanged { restsAtTop = false }
    scrollRowToVisible(i, animated: animated, front: true)
  }

  /// Scrolls row `i` of `rows` into view in its part, above the New Page row that pins under it
  /// (`NSTableView.scrollRowToVisible` put a row on the bottom edge, where that row then covered it). `front`: the page in
  /// front, which the list goes on following (`keepFrontInView`); any other row ends following.
  func scrollRowToVisible(_ i: Int, animated: Bool = false, front: Bool = false) {
    if !front { stopFollowing() }
    guard let (table, y) = scrollTarget(forRow: i, fromTop: front && restsAtTop), let clip = table.enclosingScrollView?.contentView else { return }
    guard animated, app.preferences.enableAnimations else { table.scroll(NSPoint(x: 0, y: max(0, y))); return }
    frontSlide += 1
    let slide = frontSlide
    frontScrollSliding = front
    NSAnimationContext.runAnimationGroup({ ctx in
      ctx.duration = Motion.duration(0.2)
      clip.animator().setBoundsOrigin(NSPoint(x: 0, y: max(0, y)))
    }, completionHandler: { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.frontSlide == slide else { return }
        self.frontScrollSliding = false
        // The list's height or rows may have changed while it slid.
        self.keepFrontInView()
      }
    })
  }

  /// The last slide `scrollRowToVisible(animated:)` started: only its end ends `frontScrollSliding`.
  private var frontSlide = 0

  /// Where `scrollRowToVisible(_:)` scrolls row `i`'s part to (its clip view's top), nil when the row is in view (when the
  /// list is there already). `fromTop`: the smallest offset that shows it, as if the list were at its top.
  private func scrollTarget(forRow i: Int, fromTop: Bool = false) -> (table: NSTableView, y: CGFloat)? {
    guard let container, let (table, row) = place(ofRow: i), row < table.numberOfRows,
          let clip = table.enclosingScrollView?.contentView else { return nil }
    let part = table === sideTable ? container.side : container.main
    let rect = table.rect(ofRow: row)
    var visible = clip.documentVisibleRect
    if fromTop { visible.origin.y = 0 }
    // The last `scrollShift` points lie under the part's bottom edge while "Drop here to lock" pushes the list down.
    visible.size.height = min(visible.height, max(0, clip.bounds.height - part.scrollShift))
    // Under its section's label stuck on the part's top edge, a row is out of view: it goes right under the label.
    let labelRoom = stuckRoom(over: row, in: table)
    // The offsets that show the row: its top right under the label, its bottom right above the pinned row.
    let top = rect.minY - labelRoom
    let bottom = rect.maxY - (part.frame.height - part.scrollShift - stickyRowHeight(under: i))
    var y: CGFloat
    if visible.contains(rect), rect.minY >= visible.minY + labelRoom - 0.5 {
      guard fromTop else { return nil }
      y = 0
    } else if rect.minY < visible.minY + labelRoom || (bottom > top && !SidebarSwitchFixes.off.contains("front")) {
      // Above, or the part too short for the row between the label and the pinned row (a list still coming up, 46 pt
      // tall): its top under the label. Its bottom there would leave the list scrolled down once it has its height.
      y = top
      // The first page under a section's anchored unit, with no pinned page above its line (only its label): the list
      // goes to its top, the label in view too.
      if let anchor = anchors(in: table).first, y <= table.rect(ofRow: anchor.row).minY + 0.5,
         (0..<anchor.row).allSatisfy({ i in if case .header? = self.row(i, in: table)?.kind { return true } else { return false } }) {
        y = 0
      }
    } else {
      y = bottom
    }
    // Where the list can go: nil when it's there already.
    let reachable = clip.constrainBoundsRect(NSRect(x: clip.bounds.minX, y: max(0, y), width: clip.bounds.width, height: clip.bounds.height)).minY
    guard abs(reachable - clip.bounds.minY) > 0.5 else { return nil }
    return (table, y)
  }

  // MARK: Row hover

  /// The list's tracking areas' owner (an area doesn't retain it).
  private let pointer = PointerTracker()
  private var stopped = false
  private var hoverReconcileScheduled = false
  /// Whether the scheduled sample may reuse a row's cover check (`scheduleHoverReconcile(reusingCover:)`).
  private var hoverReconcileReusesCover = false
  private var hoverSettle = 0
  /// The page whose row the last full sample found uncovered (`isFrontmost`): pointer moves inside it reuse that answer,
  /// asked again 0.1 s later (the window server can take milliseconds to answer, and the pointer moves at 120 Hz).
  private weak var uncoveredTab: BrowserTab?
  /// The same for a folder's or divider's row (`folderItemHover`): one answer for the row, not one per pointer move
  /// (`SidebarDragFixes.hoverQueriesEachMove` asks on every move, as before).
  private var uncoveredFolderItem: UUID?
  /// Whether the hovered folder's or divider's row was closed at the last sample (`reconcileHover`).
  private var hoveredFolderItemClosed = false
  private var coverRecheckScheduled = false
  /// Where the hover-revealed "Drop here to lock" row currently lives (real table row vs scrolled stuck label).
  private enum PinDropReveal: Equatable { case none, table, stuckLabel }
  private var pinDropReveal: PinDropReveal = .none
  private var pinDropDwellTask: DispatchWorkItem?
  private var pinDropDwellTarget: PinDropReveal = .none
  /// Reused cover-check answer while the pointer stays inside the lock-drop hover band (`scheduleCoverRecheck`).
  private var uncoveredPinDrop = false
  /// Brief hover dwell before revealing "Drop here to lock", so passing straight from the title to pages never bounces the list.
  private static let pinDropDwell: TimeInterval = 0.18

  /// Pointer moves over the list (in its visible part, whatever window is key) sample the hover. The area is the
  /// list's, not its tables': while a switch holds a table's rows its `visibleRect` is empty (`TabListNSTableView`), so
  /// AppKit works the table's area out as empty and sends "exited"; the hold ends without the table changing size, so
  /// the area could stay empty with the pointer back over the rows, the moves over the list went unseen and the hover
  /// stayed where it was. Don't move it back onto the tables, or give the container a like `visibleRect`.
  func trackPointer(in list: NSView) {
    // Pointer action: page-hover-card, folder-peek
    list.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                         owner: pointer))
  }

  /// Samples the real pointer and hands the hover to the page row whose pill is under it, in view and not covered (by
  /// another window, or a modal, popup or panel of this window's own), or to none (`SidebarHoverTracker`). Runs on
  /// every pointer move over the list and after anything that can move a row under a still pointer (rows changing,
  /// scrolling, resizing, another workspace's list, the sidebar sliding in or out, a modal, a drag); writes only when
  /// the hovered row or its zone changes. Deliberately not a hover kept by each row, set and cleared by hover
  /// callbacks of its own: one that moved, was handed another page or was hidden under a still pointer could miss its
  /// "exited" and
  /// stay hovered (a phantom ✓), and its ✓'s "mark as done" preview could stay on its sub-pages.
  func reconcileHover(pointerMoved: Bool = false) {
    guard !stopped else { return }
    let t0 = CACurrentMediaTime()
    defer {
      SidebarCellCounters.hoverSamples += 1
      if pointerMoved { SidebarCellCounters.hoverMoveSamples += 1 }
      SidebarCellCounters.hoverMs += (CACurrentMediaTime() - t0) * 1000
    }
    let window = table?.window
    let canReuseCover = pointerMoved && !SidebarDragFixes.hoverQueriesEachMove
    let pointerPoint = window.map { AgentHoverPointer.pointer(in: $0) }
    let reused = canReuseCover ? uncoveredTab : nil
    let target = window.flatMap { w in
      pointerPoint.flatMap { hoverTarget(at: $0, in: w, uncovered: reused) }
    }
    if let target, target.tab === reused { scheduleCoverRecheck() } else { uncoveredTab = target?.tab }
    app.sidebar.hover.set(target?.tab, zone: target?.zone ?? .none)
    // A pair's row (either half): the card is the pair's, both pages side by side (`PageHoverCardBody`).
    hoverCard.hoverChanged(target.map { ($0.tab, $0.pill) }, in: window, sidebar: target != nil ? sidebarColumnInWindow : nil)
    let reusedItem = canReuseCover ? uncoveredFolderItem : nil
    let folderItem = target == nil
      ? window.flatMap { w in
        pointerPoint.flatMap { folderItemHover(at: $0, in: w, uncovered: reusedItem) }
      } : nil
    if let folderItem, folderItem == reusedItem { scheduleCoverRecheck() } else { uncoveredFolderItem = folderItem }
    // The row closed or opened under a still pointer (a click on it) counts too: the peek starts or ends then, not only
    // when the pointer comes onto the row (otherwise a folder closed by a click would never peek).
    let closed = folderItem.map { FolderPeek.isClosed($0, in: app) } ?? false
    if app.sidebar.hoveredFolderItemID != folderItem || closed != hoveredFolderItemClosed {
      if app.sidebar.hoveredFolderItemID != folderItem {
        app.sidebar.hoveredFolderItemID = folderItem
      } else if let folderItem, app.sidebar.peekSuppressedID == folderItem {
        // Closed or opened under the pointer is a fresh ask: the peek its opening closed doesn't hold it back.
        app.sidebar.peekSuppressedID = nil
      }
      hoveredFolderItemClosed = closed
      FolderPeek.hoverChanged(app)
    }
    let reusedPinDrop = pointerMoved && !SidebarDragFixes.hoverQueriesEachMove ? uncoveredPinDrop : false
    let pinDropHit: (reveal: PinDropReveal, overPill: Bool) = target == nil && folderItem == nil
      ? (window.map { pinDropAreaHoverTarget(at: AgentHoverPointer.pointer(in: $0), in: $0, uncovered: reusedPinDrop) } ?? (.none, false))
      : (.none, false)
    if pinDropHit.reveal != .none {
      if reusedPinDrop { scheduleCoverRecheck() } else { uncoveredPinDrop = true }
    } else {
      uncoveredPinDrop = false
    }
    applyPinDropHover(pinDropHit.reveal, overPill: pinDropHit.overPill)
  }

  /// Whether Main currently has a hairline with nothing pinned above it (O(1) from `rows`, matching `SidebarRowsBuilder`).
  private var mainCanRevealPinDrop: Bool {
    guard !stopped, PinnedSection.isEnabled, let workspace, !workspace.isQuick, !workspace.isSpecial,
          !workspace.liveState.showsSections, !app.sidebar.isDragging else { return false }
    for i in 0..<sideStart {
      switch rows[i].kind {
      case .actions: return true
      case .header(.main), .pinDropArea(taken: false): continue
      default: return false
      }
    }
    return false
  }

  private func setPinDropReveal(_ new: PinDropReveal, overPill: Bool) {
    let old = pinDropReveal
    pinDropReveal = new
    let active = new != .none
    if app.sidebar.hoveringPinDropArea != active { app.sidebar.hoveringPinDropArea = active }
    let tip = active && overPill
    if app.sidebar.hoveringPinDropTooltip != tip { app.sidebar.hoveringPinDropTooltip = tip }
    guard new != old else { return }
    guard !SidebarDragFixes.inPlaceIdlePinHover else { return }
    if old == .table || new == .table { scheduleRebuild() }
    if old == .stuckLabel || new == .stuckLabel { updateStuckLabels() }
  }

  private func applyPinDropHover(_ desired: PinDropReveal, overPill: Bool) {
    if desired == .none {
      pinDropDwellTask?.cancel()
      pinDropDwellTask = nil
      pinDropDwellTarget = .none
      if pinDropReveal != .none || app.sidebar.hoveringPinDropArea || app.sidebar.hoveringPinDropTooltip {
        setPinDropReveal(.none, overPill: false)
      }
      return
    }
    if pinDropReveal != .none {
      pinDropDwellTask?.cancel()
      pinDropDwellTask = nil
      pinDropDwellTarget = .none
      setPinDropReveal(desired, overPill: overPill)
      return
    }
    guard pinDropDwellTarget != desired || pinDropDwellTask == nil else { return }
    pinDropDwellTask?.cancel()
    pinDropDwellTarget = desired
    let gen = generation
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self, !self.stopped, self.generation == gen, self.pinDropDwellTarget == desired else { return }
        self.pinDropDwellTask = nil
        self.pinDropDwellTarget = .none
        guard let window = self.table?.window else { return }
        let hit = self.pinDropAreaHoverTarget(at: AgentHoverPointer.pointer(in: window), in: window, uncovered: false)
        guard hit.reveal == desired else { return }
        self.uncoveredPinDrop = true
        self.setPinDropReveal(desired, overPill: hit.overPill)
      }
    }
    pinDropDwellTask = work
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.pinDropDwell, execute: work)
  }

  /// Whether the pointer at `point` (window coordinates) should reveal or keep open "Drop here to lock" above the
  /// hairline divider, when nothing is pinned yet — both when unscrolled (in `table`) and when scrolled (in the stuck
  /// `container.main.stickyLabel` copy).
  /// - Collapsed: hovering the hairline (left of Tidy and Clear, measured live) or the "Main" header right above it
  ///   arms the reveal; Tidy and Clear never shift away from the pointer.
  /// - Revealed: stays open over the revealed drop area, the whole hairline row (so moving to Tidy/Clear never yanks
  ///   them back up), and any "Main" header right above it; `overPill` tracks whether the pointer is on the drop pill
  ///   itself so its trailing tooltip never fights Tidy/Clear.
  private func pinDropAreaHoverTarget(at point: NSPoint, in window: NSWindow, uncovered: Bool) -> (reveal: PinDropReveal, overPill: Bool) {
    guard app.layout.sidebarVisible, !app.workspaceRow.coversActionsRow, mainCanRevealPinDrop,
          window.isVisible, !window.isMiniaturized,
          window.occlusionState.contains(.visible) || AgentHoverPointer.counts,
          let container, let table, table.window === window, !table.isHiddenOrHasHiddenAncestor else { return (.none, false) }
    let buttonsKeepOut: CGFloat = app.sidebar.actionsButtonsWidth > 0
      ? app.sidebar.actionsButtonsWidth + Metrics.tabContentInset + 4 : 90

    // Scrolled: the visible hairline is the stuck copy (`container.main.stickyLabel`), outside `table`.
    if let label = container.main.label, label.section == .main, !container.main.stickyLabel.isHidden, stuckTitleAlone.main == nil {
      let cPt = container.convert(point, from: nil)
      let lblFrame = NSRect(x: TabListContainerView.bleed, y: container.main.frame.minY + label.top,
                            width: max(0, container.main.frame.width - 2 * TabListContainerView.bleed), height: label.height)
      let xInLabel = cPt.x - lblFrame.minX
      let yInLabel = cPt.y - lblFrame.minY
      let aboveCreateY = lblFrame.height - RowSize.pitch
      guard aboveCreateY > 0, xInLabel >= 0, xInLabel <= lblFrame.width, yInLabel >= 0, yInLabel <= aboveCreateY else {
        return (.none, false)
      }
      let titleH: CGFloat = titleRow(in: table).map { table.rect(ofRow: $0).height } ?? 0
      let overPill: Bool
      if !SidebarDragFixes.inPlaceIdlePinHover, pinDropReveal == .stuckLabel {
        let dropH = TabListRowMetrics.pinDropAreaHeight(width: table.bounds.width, explains: false)
        overPill = yInLabel >= titleH && yInLabel <= titleH + dropH
      } else {
        let inHeader = titleH > 0 && yInLabel < titleH
        if !inHeader {
          let triggerMaxX = max(24, lblFrame.width - buttonsKeepOut)
          guard xInLabel < triggerMaxX else { return (.none, false) }
        }
        overPill = !inHeader
      }
      guard uncovered || isFrontmostViews([container.main.stickyLabel, container.main.stickyDropClip, container.main.stickyTitle],
                                          at: point, in: window) else { return (.none, false) }
      return (.stuckLabel, overPill)
    }

    // Unscrolled: the hairline is a real row in `table`.
    let local = table.convert(point, from: nil)
    guard table.visibleRect.contains(local) else { return (.none, false) }
    let count = numberOfRows(in: table)
    var headerIdx: Int?
    var dropIdx: Int?
    var actionsIdx: Int?
    for i in 0..<min(count, sideStart) {
      switch row(i, in: table)?.kind {
      case .header(.main)?: headerIdx = i
      case .pinDropArea(taken: false)?: dropIdx = i
      case .actions?: actionsIdx = i
      default: break
      }
      if actionsIdx != nil { break }
    }
    guard let actionsIdx else { return (.none, false) }
    let actionsRect = table.rect(ofRow: actionsIdx)
    let headerRect = headerIdx.map { table.rect(ofRow: $0) }
    let dropRect = dropIdx.map { table.rect(ofRow: $0) }
    if !SidebarDragFixes.inPlaceIdlePinHover, pinDropReveal == .table {
      let inDrop = dropRect?.contains(local) == true
      let inActions = actionsRect.contains(local)
      let inHeader = headerRect?.contains(local) == true
      guard inDrop || inActions || inHeader else { return (.none, false) }
      guard uncovered || isFrontmost(table, at: point, in: window) else { return (.none, false) }
      // If the animated row insertion hasn't committed yet (`dropRect == nil`), the pointer in `actionsRect` will land inside the inserted drop pill.
      return (.table, dropRect != nil ? inDrop : inActions)
    }
    let inHeader = headerRect?.contains(local) == true
    let inActions = actionsRect.contains(local)
    guard inHeader || inActions else { return (.none, false) }
    if !inHeader {
      let triggerMaxX = max(actionsRect.minX + 24, actionsRect.maxX - buttonsKeepOut)
      guard local.x < triggerMaxX else { return (.none, false) }
    }
    guard uncovered || isFrontmost(table, at: point, in: window) else { return (.none, false) }
    return (.table, !inHeader)
  }

  /// The sidebar's column in window coordinates, out to the sidebar's own edge: where the page starts beside a docked
  /// sidebar, the panel's edge for a floating one (`ShellGeometry`), not the rows' (the list less the room it leaves on
  /// its sides for their shadows).
  private var sidebarColumnInWindow: CGRect? {
    guard let container, let window = container.window else { return nil }
    let rows = container.convert(container.bounds, to: nil).insetBy(dx: TabListContainerView.bleed, dy: 0)
    return PageHoverCardController.sidebarColumn(rows: rows, in: window, app: app)
  }

  /// The card of the page whose row the pointer rests on (`PageHoverCardController`).
  private(set) lazy var hoverCard = PageHoverCardController(app: app)

  /// The folder or divider whose row is under the pointer at `point` (window coordinates), in view and not covered.
  /// `uncovered`: a folder or divider whose row is known to be uncovered (`isFrontmost` isn't asked again for it).
  func folderItemHover(at point: NSPoint, in window: NSWindow, uncovered: UUID? = nil) -> UUID? {
    guard !stopped, workspace != nil, !app.sidebar.isDragging, app.layout.sidebarVisible, window.isVisible,
          !window.isMiniaturized, window.occlusionState.contains(.visible) || AgentHoverPointer.counts else { return nil }
    for table in tables where table.window === window && !table.isHiddenOrHasHiddenAncestor {
      let local = table.convert(point, from: nil)
      guard table.visibleRect.contains(local) else { continue }
      let index = table.row(at: local)
      let id: UUID
      switch row(index, in: table)?.kind {
      case .folder(let folder)?: id = folder.id
      case .divider(let divider, _)?:
        guard local.x - table.rect(ofRow: index).minX >= FolderMetrics.indent else { return nil }
        id = divider.id
      default: return nil
      }
      return id == uncovered || isFrontmost(table, at: point, in: window) ? id : nil
    }
    return nil
  }

  /// The page row and zone the pointer at `point` (window coordinates) hovers (the perf harness samples it directly).
  /// `uncovered`: a page whose row is known to be uncovered (`isFrontmost` isn't asked again for it).
  /// `pill`: the row's pill, in window coordinates.
  func hoverTarget(at point: NSPoint, in window: NSWindow, uncovered: BrowserTab? = nil)
    -> (tab: BrowserTab, zone: SidebarRowHover, pill: CGRect)? {
    guard !stopped, workspace != nil, !app.sidebar.isDragging, app.layout.sidebarVisible, window.isVisible,
          !window.isMiniaturized, window.occlusionState.contains(.visible) || AgentHoverPointer.counts else { return nil }
    for table in tables where table.window === window && !table.isHiddenOrHasHiddenAncestor {
      let local = table.convert(point, from: nil)
      // Only the part in view: the pinned New Page row sits over the rows past the scroll view's bottom edge.
      guard table.visibleRect.contains(local) else { continue }
      let index = table.row(at: local)
      guard let listRow = row(index, in: table), case .tab(let tab, _) = listRow.kind else { return nil }
      // A folder card's first or last row: its pill sits off the row's middle by the card's room (`CardEdges.paddingTop`).
      var rowRect = table.rect(ofRow: index)
      rowRect.origin.y += listRow.card?.paddingTop ?? 0
      rowRect.size.height -= (listRow.card?.paddingTop ?? 0) + (listRow.card?.paddingBottom ?? 0)
      // A main page's row with a side page attached: its right half is the side page's (`TabRow.pairedSide`).
      let paired = tab.workspace.map { !$0.isAgents && $0.attachedSide(of: tab) != nil } ?? false
      // The row's drawn depth: a hub chat's card draws the chat's own sub-pages at its one depth
      // (`AgentHub.drawsAsSubTab`), the card's shift included.
      let isSub = AgentHub.drawsAsSubTab(tab, card: listRow.card)
      let folderIndent = listRow.isInFolder ? FolderMetrics.indent + (listRow.card?.shift ?? 0) : 0
      let zone = SidebarHoverGeometry.zone(at: local, inRow: rowRect, isSubTab: isSub,
                                           folderIndent: folderIndent,
                                           trailingInset: listRow.isInFolder ? FolderMetrics.cardInset : 0, paired: paired,
                                           pillHeight: RowSize.pill, subPageIndent: RowSize.subIndent)
      guard zone != .none, tab === uncovered || isFrontmost(table, at: point, in: window) else { return nil }
      let pill = SidebarHoverGeometry.pillRect(inRow: rowRect, isSubTab: isSub,
                                               folderIndent: folderIndent,
                                               trailingInset: listRow.isInFolder ? FolderMetrics.cardInset : 0,
                                               pillHeight: RowSize.pill, subPageIndent: RowSize.subIndent)
      return (tab, zone, table.convert(pill, to: nil))
    }
    return nil
  }

  /// Nothing over the list at `point` (window coordinates): no other window, and nothing of this window's own that
  /// takes the pointer there (a modal's backdrop, an extension popup). Tracking areas see the pointer through both.
  /// `dew ui`'s pointer (`AgentHoverPointer`) is in Dew's window wherever the person's app is: only Dew's own windows cover it
  /// (an occluded window's rows hover for it too, above).
  private func isFrontmost(_ table: NSTableView, at point: NSPoint, in window: NSWindow) -> Bool {
    isFrontmostView(table, at: point, in: window)
  }

  private func isFrontmostView(_ view: NSView, at point: NSPoint, in window: NSWindow) -> Bool {
    isFrontmostViews([view], at: point, in: window)
  }

  private func isFrontmostViews(_ views: [NSView], at point: NSPoint, in window: NSWindow) -> Bool {
    SidebarCellCounters.hoverWindowQueries += 1
    let front = AgentHoverPointer.counts
      ? AgentHoverPointer.isFrontmostOfOwnWindows(window, at: point)
      : NSWindow.windowNumber(at: window.convertPoint(toScreen: point), belowWindowWithWindowNumber: 0) == window.windowNumber
    guard front, let content = window.contentView else { return false }
    // Fast path when no in-root overlay can cover the list: test sibling frame-view layers above `content` (modals,
    // command layer, toasts) and the AppKit list container directly, avoiding a full hit test of the window's root on
    // every row crossing.
    if !app.showsWelcomeCard, !app.showsThemePicker, !app.buttonEditing.isEditing, !app.missionControlBlur,
       app.signInIntro == nil,
       !app.workspaceRow.isVisible, !app.workspaceRow.swipe.isActive, app.workspaceRow.swipe.view?.isCovered != true,
       app.extensions?.popup?.placement != .anchored,
       !(AppState.peekInRoot && app.cards.windowTop != nil),
       !(AppState.commandLayerInRoot && app.isCommandModalShowing),
       !(AppState.toastsInRoot && !app.toasts.toasts.isEmpty),
       let frameView = content.superview, let contentIndex = frameView.subviews.firstIndex(of: content),
       let container, let containerSuperview = container.superview {
      let inFrame = frameView.convert(point, from: nil)
      for sibling in frameView.subviews[(contentIndex + 1)...] where !sibling.isHidden {
        if sibling.hitTest(inFrame) != nil { return false }
      }
      // Modal layers are drawn inside the root (`RootView.shellModals`, its `ModalLayer` for Settings, Lazy Search and
      // ⌘K), not beside `content`: a modal over the list there covers it too.
      let inRoot = [app.cards.windowTop != nil ? app.shellModalLayer : nil, app.isCommandModalShowing ? app.commandLayerView : nil]
      for case let layer? in inRoot where layer.window === window && layer.isDescendant(of: content) && !layer.isHiddenOrHasHiddenAncestor {
        if let layerSuperview = layer.superview, layer.hitTest(layerSuperview.convert(point, from: nil)) != nil { return false }
      }
      guard let hit = container.hitTest(containerSuperview.convert(point, from: nil)) else { return false }
      return views.contains { hit.isDescendant(of: $0) }
    }
    guard let hit = (content.superview ?? content).hitTest(point) else { return false }
    // From the frame view, as a click goes: the toast layer sits beside the content view there (`ToastLayer`).
    return views.contains { hit.isDescendant(of: $0) }
  }

  /// A full sample once pointer moves have reused the cover check for 0.1 s: a window or a panel that came over the row
  /// since (or that the pointer moved onto) ends its hover then.
  private func scheduleCoverRecheck() {
    guard !coverRecheckScheduled else { return }
    coverRecheckScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.coverRecheckScheduled = false
        if !self.stopped { self.reconcileHover() }
      }
    }
  }

  /// Samples the hover once the current runloop turn is done (never inside an update flush: `setWorkspace` runs in
  /// one), however many changes asked for it. `reusingCover`: asked for by a pointer move (onto or off a row's button),
  /// so the sample reuses the cover check of a row found uncovered, as a move's own sample does; a full one if anything
  /// else asked too.
  func scheduleHoverReconcile(reusingCover: Bool = false) {
    guard !stopped else { return }
    guard !hoverReconcileScheduled else {
      hoverReconcileReusesCover = hoverReconcileReusesCover && reusingCover
      return
    }
    hoverReconcileScheduled = true
    hoverReconcileReusesCover = reusingCover && !SidebarDragFixes.hoverQueriesEachMove
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, !self.stopped else { return }
        self.hoverReconcileScheduled = false
        let reuse = self.hoverReconcileReusesCover
        self.hoverReconcileReusesCover = false
        self.reconcileHover(pointerMoved: reuse)
      }
    }
  }

  /// A drag starting or ending, the sidebar sliding in or out, a modal opening or closing, the workspace row covering or uncovering the hairline, page previews turned on or off.
  private func trackHoverInputs() {
    _ = withObservationTracking {
      (app.sidebar.isDragging, app.layout.sidebarVisible, app.isAnyModalShowing, app.preferences.pagePreviews,
       app.workspaceRow.coversActionsRow, app.workspaceRow.isVisible)
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, !self.stopped else { return }
          self.trackHoverInputs()
          self.reconcileHover()
          // Again once a slide (`.fastSnap`, `.slowSmooth` in focus mode) has settled under a still pointer.
          self.hoverSettle += 1
          let settle = self.hoverSettle
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            MainActor.assumeIsolated {
              guard let self, !self.stopped, self.hoverSettle == settle else { return }
              self.reconcileHover()
            }
          }
        }
      }
    }
  }

  /// The list's window was covered, minimized or closed (it gets no pointer moves then).
  @objc private func windowChanged(_ note: Notification) {
    guard let window = note.object as? NSWindow, window === table?.window else { return }
    scheduleHoverReconcile()
  }

  @objc private func agentPointerChanged() { scheduleHoverReconcile() }

  // MARK: New Page row kept in view

  /// Each part's New Page rows, in the part's own row indexes (made again when the rows change).
  private var stickyAnchors: (main: [StickyCreatePageRow.Anchor], side: [StickyCreatePageRow.Anchor])?
  private func anchors(in table: NSTableView) -> [StickyCreatePageRow.Anchor] {
    let anchors = stickyAnchors ?? (StickyCreatePageRow.anchors(in: Array(rows[..<sideStart])),
                                    StickyCreatePageRow.anchors(in: Array(rows[sideStart...])))
    stickyAnchors = anchors
    return table === sideTable ? anchors.side : anchors.main
  }
  private var updatingSticky = false

  @objc private func listScrolled(_ note: Notification) {
    // A scroll step that crosses no edge where the pinned row or a stuck label would change keeps them as they are.
    if SidebarDragFixes.stuckLabelsEveryStep || !stickyHolds() { updateStickyRow() } else { SidebarCellCounters.stickySkips += 1 }
    if let container, let clip = note.object as? NSClipView {
      container.updatePagesFade(in: clip === container.scroll.contentView ? container.main : container.side, scrolling: true)
    }
    scheduleHoverReconcile()
    app.dragController.listScrolledUnderDrag()
  }

  /// Bumped whenever `rows` changes (`StickyInputs`).
  private var rowsVersion = 0

  /// What a part's pinned row and stuck label are read from, besides its scroll offset: equal inputs and an offset in the
  /// same `StickyOffsetRange` give the same sticky and label.
  private struct StickyInputs: Equatable {
    var rowsVersion: Int
    var container: ObjectIdentifier
    var dragging: Bool
    var pinnedSection: Bool
    var newPageButtons: Set<TabListSection>
    var hidden: Bool
    var rowsShown: Bool
    var viewport: CGFloat
    var tableHeight: CGFloat
    var tableWidth: CGFloat
    var sideDropArea: CGFloat?
    var revealPinDropInStuckLabel: Bool
  }

  /// Whether Main's scrolled stuck header should show "Drop here to lock" during an active page drag.
  private var showsDragPinDropInStuckLabel: Bool {
    guard let drag = app.sidebar.tabDrag, PinnedSection.isEnabled,
          let workspace, !workspace.isQuick, !workspace.isSpecial,
          !SidebarRowsBuilder.startsAboveHairline(drag) else { return false }
    return true
  }

  /// Whether `windowPoint` lies inside the stationary visible scroll region of `table`'s part (`main` or `side`),
  /// excluding any pinned New Page row at the part's bottom edge.
  func containsPart(of table: NSTableView, at windowPoint: NSPoint) -> Bool {
    guard let container else { return false }
    let part = table === sideTable ? container.side : container.main
    guard !part.scroll.isHidden else { return false }
    let height = part.sticky.map { max(0, $0.top) } ?? part.frame.height
    let visible = NSRect(x: part.frame.minX, y: part.frame.minY, width: part.frame.width, height: height)
    return visible.contains(container.convert(windowPoint, from: nil))
  }

  /// When the pointer is over Main's stuck "Drop here to pin" box or hairline inside `container.main.stickyLabel`
  /// during a drag, returns `.pinDropArea` or `.actions` with its vertical fraction so both unpinned drags (Pin target)
  /// and pinned-page drags (upper half = end of Pinned, lower half = Top of Main) resolve accurately.
  func stuckLabelHit(at windowPoint: NSPoint, in table: NSTableView) -> (row: SidebarRow, fractionY: Double)? {
    guard table === self.table, let container, let label = container.main.label,
          label.section == .main, !container.main.stickyLabel.isHidden, stuckTitleAlone.main == nil,
          app.sidebar.tabDrag != nil else { return nil }
    let cPt = container.convert(windowPoint, from: nil)
    let lblFrame = NSRect(x: TabListContainerView.bleed, y: container.main.frame.minY + label.top,
                          width: max(0, container.main.frame.width - 2 * TabListContainerView.bleed), height: label.height)
    guard cPt.x >= lblFrame.minX, cPt.x <= lblFrame.maxX else { return nil }
    let yInLabel = cPt.y - lblFrame.minY
    let titleH: CGFloat = titleRow(in: table).map { table.rect(ofRow: $0).height } ?? 0
    guard yInLabel >= titleH else { return nil }
    let hasCreate = !(base?.hidesCreatePage ?? app.preferences.buttonLayout.hides(.newPageRow))
    let anchorRow = anchors(in: table).first?.row
    let atTop = titleH == 0 && anchorRow.map { isActionsAtTop($0, in: table) } == true
    let followsHeader = anchorRow.map { isActionsAfterHeader($0, in: table) } == true
    if label.pinDrag {
      let pinH = TabListRowMetrics.inPlacePinDropHeight(atTop: atTop, followsHeader: followsHeader, hasCreatePage: hasCreate)
      guard yInLabel < titleH + pinH else { return nil }
      let fraction = Double(max(0, min(1, (yInLabel - titleH) / max(1, pinH))))
      return (SidebarRow(kind: .pinDropArea(taken: false)), fraction)
    }
    guard PinnedSection.isEnabled else { return nil }
    let actionsH = TabListRowMetrics.actionsRowHeight(atTop: atTop, followsHeader: followsHeader)
    guard yInLabel < titleH + actionsH else { return nil }
    let fraction = Double(max(0, min(1, (yInLabel - titleH) / max(1, actionsH))))
    return (SidebarRow(kind: .actions), fraction)
  }

  private func stickyInputs(_ part: TabListContainerView.Part, _ table: NSTableView, in container: TabListContainerView) -> StickyInputs {
    StickyInputs(rowsVersion: rowsVersion, container: ObjectIdentifier(container), dragging: app.sidebar.tabDrag != nil,
                 pinnedSection: PinnedSection.isEnabled, newPageButtons: sectionsWithNewPageButton,
                 hidden: part.scroll.isHidden, rowsShown: numberOfRows(in: table) == table.numberOfRows,
                 viewport: part.frame.height, tableHeight: table.frame.height, tableWidth: table.frame.width,
                 sideDropArea: sideDropAreaHeight,
                 revealPinDropInStuckLabel: table === self.table && ((pinDropReveal == .stuckLabel && mainCanRevealPinDrop) || showsDragPinDropInStuckLabel))
  }

  /// Each part's last reading of its pinned row and of its stuck label: their inputs, and the offsets they hold for.
  private var stickyReadings: [ObjectIdentifier: (sticky: (StickyInputs, StickyOffsetRange)?, label: (StickyInputs, StickyOffsetRange)?)] = [:]

  /// Whether every part's pinned row and stuck label, read again now, would come out as they are: their inputs are the
  /// same and each part's offset is still where they were read for (`SidebarDragFixes.stuckLabelsEveryStep` reads them
  /// on every scroll step, as before).
  private func stickyHolds() -> Bool {
    guard !updatingSticky, let container else { return false }
    for (part, table) in [(container.main, table), (container.side, sideTable)] {
      guard let table else { continue }
      guard let reading = stickyReadings[ObjectIdentifier(table)], let sticky = reading.sticky, let label = reading.label else { return false }
      let now = stickyInputs(part, table, in: container)
      let offset = part.scroll.contentView.bounds.minY
      guard sticky.0 == now, label.0 == now, sticky.1.holds(offset), label.1.holds(offset) else { return false }
    }
    return true
  }

  /// Pins a copy of the New Page row on its part's bottom edge while the row is below it (a long Pinned section above
  /// it), or unpins it (no sticky while a page is dragged: the list keeps all of its rows as drop places, and the row is a
  /// drop target in its own place). Scrolled past the top edge, the row sticks there (`updateStuckLabels`).
  func updateStickyRow() {
    guard !updatingSticky, let container else { return }
    updatingSticky = true
    defer { updatingSticky = false }
    SidebarCellCounters.stickyUpdates += 1
    for (part, table) in [(container.main, table), (container.side, sideTable)] {
      guard let table else { continue }
      let clip = part.scroll.contentView
      // Resizing the scroll view can move its scroll offset (at the end of the list): read the sticky again.
      for _ in 0..<3 {
        let inputs = stickyInputs(part, table, in: container)
        var range = StickyOffsetRange(offset: clip.bounds.minY)
        let sticky = part.scroll.isHidden ? nil : stickyRow(in: table, viewport: part.frame.height, offset: clip.bounds.minY, range: &range)
        stickyReadings[ObjectIdentifier(table), default: (nil, nil)].sticky = (inputs, range)
        guard sticky != part.sticky else { break }
        container.setSticky(sticky, in: part) { section in anchoredCopy(of: section, in: table) }
      }
    }
    updateStuckLabels()
  }

  /// What's wrong with the rows against a fresh reading of the model (tests: Classic sidebar's flip kept the right rows,
  /// `keepRowsAcrossSwitch`): the rows themselves, each table's row count, and every cell made showing its own row.
  /// Empty when all is right.
  func rowsMismatchFreshReading() -> [String] {
    guard let workspace, let table, let sideTable else { return ["no list"] }
    let fresh = SidebarRowsBuilder.rows(for: workspace, drag: app.sidebar.tabDrag, revealPinDropArea: pinDropReveal == .table,
                                        hidesCreatePage: app.preferences.buttonLayout.hides(.newPageRow))
    var wrong: [String] = []
    if fresh.map(\.id) != rows.map(\.id) { wrong.append("rows: \(rows.count) listed, \(fresh.count) read afresh") }
    if table.numberOfRows != sideStart { wrong.append("Main's table: \(table.numberOfRows) rows, \(sideStart) listed") }
    if sideTable.numberOfRows != rows.count - sideStart {
      wrong.append("Side's table: \(sideTable.numberOfRows) rows, \(rows.count - sideStart) listed")
    }
    for i in rows.indices {
      guard let (part, row) = place(ofRow: i), row < part.numberOfRows,
            let cell = part.view(atColumn: 0, row: row, makeIfNecessary: false) as? HostingCellView else { continue }
      if cell.rowID != rows[i].id { wrong.append("row \(i): its cell shows \(cell.rowID?.kind.rawValue ?? 255), not \(rows[i].id.kind.rawValue)") }
      if abs(part.rect(ofRow: row).height - rowHeight(rows[i], in: part, at: row)) > 0.5 { wrong.append("row \(i): height") }
    }
    return wrong
  }

  /// The pinned row and stuck label each part would have now, read afresh, against what it has (tests: a scroll step
  /// that kept them, `stickyHolds`, kept the right ones).
  func stickyMatchesFreshReading() -> Bool {
    guard let container else { return true }
    for (part, table) in [(container.main, table), (container.side, sideTable)] {
      guard let table else { continue }
      let offset = part.scroll.contentView.bounds.minY
      var range = StickyOffsetRange(offset: offset)
      let sticky = part.scroll.isHidden ? nil : stickyRow(in: table, viewport: part.frame.height, offset: offset, range: &range)
      guard sticky == part.sticky, stuckLabel(in: part, table: table, range: &range).label == part.label else { return false }
    }
    return true
  }

  // MARK: Rows stuck on the top edge

  /// Each part's row that sticks to its top edge once scrolled past, in the part's own row indexes (made again when
  /// the rows change): the first row of its anchored unit (its line and its New Page button, `StickyCreatePageRow`).
  /// The Main and Side titles stick
  /// above it (`titleRow`, `updateStuckLabels`).
  private var headerRows: (main: [Int], side: [Int])?
  private func headers(in table: NSTableView) -> [Int] {
    func indexes(_ part: ArraySlice<SidebarRow>) -> [Int] { StickyCreatePageRow.anchors(in: Array(part)).map(\.row) }
    let headers = headerRows ?? (indexes(rows[..<sideStart]), indexes(rows[sideStart...]))
    headerRows = headers
    return table === sideTable ? headers.side : headers.main
  }

  /// The height of an anchored unit's rows as the list lays them out.
  private func unitHeight(of anchor: StickyCreatePageRow.Anchor, in table: NSTableView) -> CGFloat {
    (anchor.row..<anchor.row + anchor.count).reduce(0) { sum, i in
      sum + (row(i, in: table).map { rowHeight($0, in: table, at: i) } ?? 0)
    }
  }

  /// The part's section title ("Main", "Side"), in the part's own row indexes: it sticks
  /// on the part's top edge once scrolled past, the anchored unit under it once that's scrolled past too.
  /// The title row stuck alone on `table`'s part (scrolled into its pinned pages, the unit not yet under it), nil
  /// otherwise.
  private var stuckTitleAlone: (main: Int?, side: Int?) = (nil, nil)
  func stuckTitleAloneRow(in table: NSTableView) -> Int? { table === sideTable ? stuckTitleAlone.side : stuckTitleAlone.main }

  private func titleRow(in table: NSTableView) -> Int? {
    let want: TabListSection = table === sideTable ? .side : .main
    return (0..<numberOfRows(in: table)).first { i in
      if case .header(let section)? = row(i, in: table)?.kind { return section == want }
      return false
    }
  }

  /// How much of the part's top edge is covered over row `row` once that's scrolled to it: the title stuck there (for
  /// the rows under it), the anchored unit under the title (for the rows under the unit).
  private func stuckRoom(over row: Int, in table: NSTableView) -> CGFloat {
    let title = titleRow(in: table)
    let anchor = anchors(in: table).first
    guard title != nil || anchor != nil else {
      return headers(in: table).contains { $0 < row } ? stuckLabelHeight(in: table) : 0
    }
    var room: CGFloat = 0
    if let title, title < row { room += table.rect(ofRow: title).height }
    if let anchor, anchor.row + anchor.count <= row { room += unitHeight(of: anchor, in: table) }
    return room
  }

  /// The height of what sticks on `table`'s part: its anchored unit's (the line and the New Page button).
  private func stuckLabelHeight(in table: NSTableView) -> CGFloat {
    if let anchor = anchors(in: table).first { return unitHeight(of: anchor, in: table) }
    return RowSize.pitch
  }

  /// The copy of a section's anchored unit (stuck on its part's top edge, or pinned on its bottom edge): its line as
  /// the list has it, and its New Page button. The copy takes the clicks, and VoiceOver reads the rows themselves.
  /// `title`: the part's title row, stuck above (`titleRow`); `unit`: false for the title alone; `revealed`: when true
  /// on Main's stuck unit, `WorkspaceActionsRow` sits under the revealed drop box (`atTop: false`).
  private func anchoredCopy(of section: TabListSection, in table: NSTableView, title: Int? = nil, unit: Bool = true,
                            revealed: Bool = false, pinDrag: Bool = false, dragging: Bool = false) -> RowContent {
    let anchor = anchors(in: table).first { $0.section == section }
    return makeAnchoredCopy(section, titleAtTop: title.map { isListTop($0, in: table) }, unit: unit, line: (anchor?.count ?? 1) > 1,
                            lineAtTop: anchor.map { isActionsAtTop($0.row, in: table) } == true && !revealed,
                            lineFollowsHeader: anchor.map { isActionsAfterHeader($0.row, in: table) } == true && !revealed,
                            pinDrag: pinDrag, dragging: dragging)
  }

  /// Sticks a copy of the part's anchored unit on the part's top edge while its own rows are
  /// scrolled past (`StickySectionHeader`): its label, its New Page button and its divider. While a page
  /// is dragged too: held on it, the page is on the first row wholly under it (`DragController.tabListHit`).
  private func updateStuckLabels() {
    guard let container else { return }
    for (part, table) in [(container.main, table), (container.side, sideTable)] {
      guard let table else { continue }
      let inputs = stickyInputs(part, table, in: container)
      var range = StickyOffsetRange(offset: part.scroll.contentView.bounds.minY)
      let (label, stuckTitle) = stuckLabel(in: part, table: table, range: &range)
      stickyReadings[ObjectIdentifier(table), default: (nil, nil)].label = (inputs, range)
      let alone = stuckTitle.flatMap { $0.unit ? nil : $0.row }
      if table === sideTable { stuckTitleAlone.side = alone } else { stuckTitleAlone.main = alone }
      let animate = app.preferences.enableAnimations && table === self.table
      let revealed = (label?.dropHeight ?? 0) > 0
      let pinDrag = label?.pinDrag == true
      let dragging = label?.dragging == true
      let splitTitle = stuckTitle.flatMap { $0.unit && label?.titleHeight ?? 0 > 0 ? $0.row : nil }
      container.setLabel(
        label, in: part, animated: animate,
        titleContent: splitTitle.map { row in
          { self.makeSectionLabelRow(label?.section ?? .main, atTop: self.isListTop(row, in: table)) }
        },
        dropContent: revealed ? { self.makeStuckDropCopy() } : nil
      ) { section in
        if let stuckTitle, splitTitle == nil {
          return anchoredCopy(of: section, in: table, title: stuckTitle.row, unit: stuckTitle.unit, revealed: revealed, pinDrag: pinDrag, dragging: dragging)
        }
        return anchoredCopy(of: section, in: table, revealed: revealed, pinDrag: pinDrag, dragging: dragging)
      }
    }
  }

  /// Reveal metrics for Main's stuck header while legacy idle hover shows "Drop here to lock" (0 during drag: Pin morphs in-place).
  private func stuckPinDropMetrics(in table: NSTableView, anchor: StickyCreatePageRow.Anchor?) -> (dropHeight: CGFloat, extra: CGFloat) {
    guard !SidebarDragFixes.inPlaceIdlePinHover, table === self.table,
          pinDropReveal == .stuckLabel && mainCanRevealPinDrop,
          let anchor, anchor.section == .main, anchor.count > 1 else { return (0, 0) }
    let dropH = TabListRowMetrics.pinDropAreaHeight(width: table.bounds.width, explains: false)
    let topDelta: CGFloat
    if isActionsAtTop(anchor.row, in: table) {
      topDelta = TabListRowMetrics.actionsRowHeight(atTop: false) - TabListRowMetrics.actionsRowHeight(atTop: true)
    } else if isActionsAfterHeader(anchor.row, in: table) {
      topDelta = TabListRowMetrics.actionsRowHeight(atTop: false) - TabListRowMetrics.actionsRowHeight(atTop: false, followsHeader: true)
    } else {
      topDelta = 0
    }
    return (dropH, dropH + topDelta)
  }

  /// The label stuck on `part`'s top edge at its scroll offset now, and the title row stuck there with it (alone, or
  /// with its anchored unit under it). `range` is narrowed to the offsets where it stays the same.
  private func stuckLabel(in part: TabListContainerView.Part, table: NSTableView, range: inout StickyOffsetRange)
    -> (label: TabListContainerView.StickyPlace?, stuckTitle: (row: Int, unit: Bool)?) {
    var label: TabListContainerView.StickyPlace?
    // The title stuck, alone or with the unit under it.
    var stuckTitle: (row: Int, unit: Bool)?
    let inPlacePinDrag = table === self.table && showsDragPinDropInStuckLabel
    let isDragging = app.sidebar.tabDrag != nil
    if !part.scroll.isHidden, numberOfRows(in: table) == table.numberOfRows, let title = titleRow(in: table),
       case .header(let section)? = row(title, in: table)?.kind {
      let offset = part.scroll.contentView.bounds.minY
      let titleRect = table.rect(ofRow: title)
      range.edge(titleRect.minY + 0.5)
      if offset > titleRect.minY + 0.5 {
        let anchor = anchors(in: table).first { $0.section == section }
        if let anchor { range.edge(table.rect(ofRow: anchor.row).minY - titleRect.height - 0.5) }
        let unit = anchor.map { table.rect(ofRow: $0.row).minY - offset <= titleRect.height + 0.5 } ?? false
        let baseH = titleRect.height + (unit ? anchor.map { unitHeight(of: $0, in: table) } ?? 0 : 0)
        let metrics: (dropHeight: CGFloat, extra: CGFloat) = unit ? stuckPinDropMetrics(in: table, anchor: anchor) : (0, 0)
        stuckTitle = (title, unit)
        let splitMainTitle = unit && section == .main && (anchor?.count ?? 0) > 1
        label = .init(section: section, top: 0, height: baseH + metrics.extra,
                      baseHeight: unit ? baseH : nil,
                      titleHeight: splitMainTitle ? titleRect.height : 0,
                      dropHeight: metrics.dropHeight,
                      pinDrag: unit && section == .main && inPlacePinDrag,
                      dragging: unit && isDragging)
      }
    } else if !part.scroll.isHidden, numberOfRows(in: table) == table.numberOfRows {
      let headers = headers(in: table).map { (index: $0, top: table.rect(ofRow: $0).minY) }
      let height = stuckLabelHeight(in: table)
      // `StickySectionHeader.sticky` compares the offset with each label's top (+ 0.5), and pushes the stuck one out once
      // the next comes within its height.
      for header in headers { range.edge(header.top + 0.5); range.edge(header.top); range.edge(header.top - height) }
      if let sticky = StickySectionHeader.sticky(headers: headers, height: height, offset: part.scroll.contentView.bounds.minY) {
        if sticky.top != 0 { range.moving() }
        switch row(sticky.index, in: table)?.kind {
        case .header(let section)?, .createPage(let section?)?:
          label = .init(section: section, top: sticky.top, height: height, dragging: isDragging)
        case .actions?, .pinDropArea?:
          let metrics = stuckPinDropMetrics(in: table, anchor: anchors(in: table).first { $0.section == .main })
          label = .init(section: .main, top: sticky.top, height: height + metrics.extra,
                        baseHeight: height, titleHeight: 0, dropHeight: metrics.dropHeight,
                        pinDrag: inPlacePinDrag, dragging: isDragging)
        default: break
        }
      }
    }
    return (label, stuckTitle)
  }

  /// Whether Main's hover-revealed lock drop area is currently in the stuck scrolled header (for E2E verification).
  var isPinDropStuckLabel: Bool { pinDropReveal == .stuckLabel }

  /// Where the label stuck on `table`'s part ends, in the table's coordinates; nil without one. The rows above it are
  /// under the label: hidden, and no place to drop a page on (`DragController.tabListHit`).
  func stuckLabelBottom(in table: NSTableView) -> CGFloat? {
    guard let container else { return nil }
    let part = table === sideTable ? container.side : container.main
    guard part.label != nil, !part.scroll.isHidden else { return nil }
    return part.scroll.contentView.bounds.minY + max(0, container.labelBottom(in: part) - part.scrollShift)
  }

  /// `range` is narrowed to the offsets where the sticky stays the same (`StickyCreatePageRow.stickyTop` compares the
  /// offset with these edges; with Classic sidebar on, a sticky held under its section's first row moves with the list).
  private func stickyRow(in table: NSTableView, viewport: CGFloat, offset: CGFloat,
                         range: inout StickyOffsetRange) -> TabListContainerView.StickyPlace? {
    guard app.sidebar.tabDrag == nil, numberOfRows(in: table) == table.numberOfRows else { return nil }
    if !PinnedSection.isEnabled {
      // Classic sidebar, as before the Pinned section: not a hidden button's (its list holds a fresh New Page), and
      // never above its section's first row.
      let partRows = Array(table === sideTable ? rows[sideStart...] : rows[..<sideStart])
      for anchor in anchors(in: table) where sectionsWithNewPageButton.contains(anchor.section) {
        let rect = table.rect(ofRow: anchor.row)
        let content = StickyCreatePageRow.contentRow(of: anchor.row, section: anchor.section, in: partRows)
        let contentTop = table.rect(ofRow: content).minY
        let bottom = viewport - rect.height
        for edge in [rect.minY - bottom - 0.5, contentTop - bottom, contentTop - viewport + 0.5, rect.minY - viewport] { range.edge(edge) }
        if let top = StickyCreatePageRow.stickyTop(naturalTop: rect.minY - offset, contentTop: contentTop - offset,
                                                   height: rect.height, viewport: viewport) {
          if offset < contentTop - bottom { range.moving() }
          return .init(section: anchor.section, top: top, height: rect.height)
        }
      }
      return nil
    }
    for anchor in anchors(in: table) {
      let top = table.rect(ofRow: anchor.row).minY
      let height = unitHeight(of: anchor, in: table)
      range.edge(top - (viewport - height) - 0.5)
      if let pinned = StickyCreatePageRow.stickyTop(naturalTop: top - offset, height: height, viewport: viewport) {
        return .init(section: anchor.section, top: pinned, height: height)
      }
    }
    return nil
  }

  /// The height of the anchored unit that pins on the part's bottom edge while row `i` of `rows` sits there (0 for the
  /// rows under it, and while a page is dragged): the rows above the line, the Pinned section's.
  private func stickyRowHeight(under i: Int) -> CGFloat {
    guard app.sidebar.tabDrag == nil, let (table, row) = place(ofRow: i), numberOfRows(in: table) == table.numberOfRows else { return 0 }
    guard let anchor = anchors(in: table).first(where: { row < $0.row }) else { return 0 }
    if !PinnedSection.isEnabled {
      let partRows = Array(table === sideTable ? rows[sideStart...] : rows[..<sideStart])
      guard StickyCreatePageRow.contentRow(of: anchor.row, section: anchor.section, in: partRows) <= row,
            sectionsWithNewPageButton.contains(anchor.section) else { return 0 }
    }
    return unitHeight(of: anchor, in: table)
  }

  /// With Classic sidebar on: the sections whose New Page button shows (`CreatePageButtonView` hides it while its list
  /// holds a fresh New Page), as before the Pinned section. Any change to a page's address re-reads them.
  private var sectionsWithNewPageButton: Set<TabListSection> = [.main, .side]
  private func trackNewPageButtons() {
    guard let workspace else { return }
    let gen = generation
    sectionsWithNewPageButton = withObservationTracking {
      Self.sectionsWithNewPageButton(in: workspace)
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, self.generation == gen else { return }
          self.trackNewPageButtons()
          self.updateStickyRow()
        }
      }
    }
  }

  private static func sectionsWithNewPageButton(in workspace: Workspace) -> Set<TabListSection> {
    var sections: Set<TabListSection> = []
    if !workspace.holdsFreshNewPage(inSide: false) { sections.insert(.main) }
    if !workspace.holdsFreshNewPage(inSide: true) { sections.insert(.side) }
    return sections
  }

  /// A New Page that opens its bar (a click on New Page, ⌘T: `AppEffects.openCommandBarForNewPage`), its row already in
  /// the rows (`flushPendingRebuild`): its section's New Page button hides and the button's pinned copy lets go now, not on
  /// the next turn (`trackNewPageButtons`, which then finds nothing to change), and the list is laid out, so the new
  /// page's row is made and in sight in the frame that shows the bar. Before, the copy let go before that frame's commit
  /// or after it, as the turns fell: after it, the new row was in the list but not drawn until a frame later (1 in 3).
  func layOutForNewPage() {
    if let workspace { sectionsWithNewPageButton = Self.sectionsWithNewPageButton(in: workspace) }
    updateStickyRow()
    container?.layoutSubtreeIfNeeded()
  }

  /// Row `index` of `rows`.
  func row(at index: Int) -> SidebarRow? { rows[safe: index] }

  /// Row `index` of `tableView`.
  func row(_ index: Int, in tableView: NSTableView) -> SidebarRow? {
    guard index >= 0, index < numberOfRows(in: tableView) else { return nil }
    return rows[safe: (tableView === sideTable ? sideStart : 0) + index]
  }

  // MARK: NSTableViewDataSource / Delegate

  func numberOfRows(in tableView: NSTableView) -> Int { tableView === sideTable ? rows.count - sideStart : sideStart }

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabList.heightOfRow", launchTally) }
    guard let r = self.row(row, in: tableView) else { return RowSize.pitch }
    return rowHeight(r, in: tableView, at: row)
  }

  func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabList.rowView", launchTally) }
    let id = NSUserInterfaceItemIdentifier("rowView")
    let view = (tableView.makeView(withIdentifier: id, owner: nil) as? UnclippedRowView) ?? UnclippedRowView(identifier: id)
    if (tableView as? TabListNSTableView)?.flattensAccessibility == true { view.setAccessibilityElement(false) }
    return view
  }

  /// Recycled row views must not carry a slide / fade that belonged to their previous row.
  func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
    // Out of the table: its page's fields aren't read again until it's shown. Not when its cell is in the table again by
    // now (reused for another row before this call came): it shows that row, and stays read.
    if let rowFeed, rowView.numberOfColumns > 0, let cell = rowView.view(atColumn: 0) as? HostingCellView,
       tableView.row(for: cell) < 0 {
      rowFeed.cellLeft(cell)
    }
    if rowView.numberOfColumns > 0, let cell = rowView.view(atColumn: 0) as? HostingCellView {
      cell.layer?.removeAnimation(forKey: "dew.lockDrop.slide")
    }
    guard let layer = rowView.layer else { return }
    for key in layer.animationKeys() ?? [] where key.hasPrefix("dew.") { layer.removeAnimation(forKey: key) }
    if rowView === pinDropClippedRowView {
      rowView.clipsToBounds = false
      layer.masksToBounds = false
      pinDropClippedRowView = nil
    }
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabList.viewFor", launchTally) }
    guard let r = self.row(row, in: tableView) else { return nil }
    let id = NSUserInterfaceItemIdentifier("row")
    let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? HostingCellView) ?? HostingCellView(identifier: id)
    if (tableView as? TabListNSTableView)?.flattensAccessibility == true { cell.setAccessibilityElement(false) }
    configure(cell, for: r, atTop: rowAtTop(r, index: row, in: tableView))
    return cell
  }

  /// `sidebar.firstRow` is taken (`LaunchMarks.markOnce`): every later configure costs a Bool.
  private static var markedFirstRow = false

  private func configure(_ cell: HostingCellView, for row: SidebarRow, atTop: Bool) {
    LaunchMarks.markOnce("sidebar.firstRow", &Self.markedFirstRow)
    // A reused cell (scrolling, or a drag move handing the cell another row) must not animate from the previous
    // row's values (indent, progress pill, hover) or carry over a lock-drop slide.
    if cell.rowID != row.id {
      cell.layer?.removeAnimation(forKey: "dew.lockDrop.slide")
    }
    cell.rowID = row.id
    // A page's row reads its title, address, favicon and load as the feed last took them: now, as it's given the cell.
    let shown = rowFeed?.cell(cell, shows: Self.page(of: row))
    // Its page rows read the window's current workspace from the cell (`RowCellCurrentWorkspace`), as it is now: a
    // new one when it differs, so the row the cell showed until now isn't drawn again for it before it's replaced.
    let current = SidebarDragFixes.rowsAfterSwitchOld ? nil : cell.current(for: app.currentWorkspace)
    cell.set(makeRowContent(for: row, atTop: atTop, shown: shown, current: current))
  }

  /// The window's current workspace changed (`TabListTable.updateNSView`, after the list took its workspace): the cells
  /// in the tables take it, before the frame; a cell waiting for reuse, which shows nothing, gets a new one when it's
  /// given a row again and it differs (`HostingCellView.current(for:)`). A switch's new rows have it already, so on a switch this writes nothing (with
  /// `SidebarSwitchFixes.reusesCells`, the default).
  func rowsTakeCurrentWorkspace(_ current: Workspace?) {
    guard !SidebarDragFixes.rowsAfterSwitchOld else { return }
    for table in tables {
      table.enumerateAvailableRowViews { rowView, _ in
        guard rowView.numberOfColumns > 0, let cell = rowView.view(atColumn: 0) as? HostingCellView else { return }
        cell.current.take(current)
      }
    }
  }

  /// The rows in view whose cell holds another current workspace than the window's (tests: none).
  func rowsCurrentWorkspaceMismatch() -> [String] {
    guard !SidebarDragFixes.rowsAfterSwitchOld else { return [] }
    var out: [String] = []
    for table in tables {
      table.enumerateAvailableRowViews { rowView, i in
        guard rowView.numberOfColumns > 0, let cell = rowView.view(atColumn: 0) as? HostingCellView,
              cell.current.id != app.currentWorkspace?.id else { return }
        out.append("\(table === sideTable ? "side" : "main") row \(i)")
      }
    }
    return out
  }

  /// The page of a page's row.
  private static func page(of row: SidebarRow) -> BrowserTab? {
    if case .tab(let tab, _) = row.kind { return tab }
    return nil
  }

  /// The page rows in view whose title, address, favicon or load differ from their pages' now (tests: none once the
  /// pages are still for a frame). Empty with `DEW_ROW_UPDATES_EACH=1`: the rows read their pages.
  func rowFieldsMismatchFreshReading() -> [String] {
    guard let rowFeed else { return [] }
    var out: [String] = []
    for table in tables {
      let range = table.rows(in: table.visibleRect)
      guard range.length > 0 else { continue }
      for i in range.location..<(range.location + range.length) {
        guard let listRow = row(i, in: table), let tab = Self.page(of: listRow) else { continue }
        if let why = rowFeed.mismatch(of: tab) { out.append("\(table === sideTable ? "side" : "main") row \(i): \(why)") }
      }
    }
    return out
  }

  // MARK: Empty space

  /// Row `index` of `table` (or none, -1) takes no click of its own: no row, a drop area or the lock line. A click there
  /// is on empty chrome (`EmptyChromeClick`); a section's label, the actions row and the New Page row are controls.
  func isBlankSpace(row index: Int, in table: NSTableView) -> Bool {
    guard let listRow = row(index, in: table) else { return true }
    switch listRow.kind {
    case .pinDropArea, .emptyDropArea: return true
    default: return false
    }
  }

  /// Row `index` of `table` (or none, -1) is no page, folder or divider: right-clicking it is on the list's empty space.
  func isEmptySpace(row index: Int, in table: NSTableView) -> Bool {
    guard let listRow = row(index, in: table) else { return true }
    switch listRow.kind {
    case .header, .actions, .pinDropArea, .createPage, .emptyDropArea, .newChat, .liveWall, .hubHeader: return true
    case .tab, .folder, .divider, .folderDropArea: return false
    }
  }

  func emptySpaceMenu() -> NSMenu? { SidebarEmptySpaceMenu.make(app: app) }
}

enum EmptyAreaCopy {
  /// What each part of the sidebar is for, as the tour's sidebar step shows it in the part's own drop area.
  static let pinned = "Pinned pages are the ones you keep. Done and Clear leave them."
  static func explained(_ section: TabListSection) -> String {
    switch section {
    case .main: return "Pages are what you're on today. Mark them as done (✓) when you're done."
    case .side: return "Side is for a second page, right beside the first."
    }
  }

  /// `quick`: empty Quick's line (`ShortcutSentences.quickEmpty`), with Go to Quick's keys when it has some
  /// (`quickKeys`, `AppState.glyphs(.goToQuick)`). `explains`: the tour's sidebar step's line instead.
  static func text(for section: TabListSection, quick: Bool = false, quickKeys: String? = nil, explains: Bool = false) -> String {
    if explains { return explained(section) }
    if quick && section == .main { return ShortcutSentences.quickEmpty(keys: quickKeys) }
    switch section {
    case .main: return "Drop a page here to show it in the main area"
    case .side: return "Drop a page here to open it as a side page"
    }
  }
}

/// The workspace switch's list work, each part on unless turned off at launch to measure its share alone
/// (`--sidebar-switch-off=reuse,scroll`, or `DEW_SIDEBAR_SWITCH_OFF=reuse,scroll`): `reuse`, the rows swapped without
/// `reloadData` so their cells are reused; `scroll`, the list at the active page before its rows are made. For measuring
/// the scroll part's own cost: `hide`, the held tables keep what's in view (inserting may then make rows where the last
/// workspace was scrolled). `keptrect`: the held tables show nothing in view during the switch's row changes, as before
/// (their kept views could then go to the reuse queue before the list's layout pass, `TabListNSTableView.keptRowsRect`).
enum SidebarSwitchFixes {
  static let off: Set<String> = {
    let info = ProcessInfo.processInfo
    let flag = info.arguments.first { $0.hasPrefix("--sidebar-switch-off=") }.map { String($0.dropFirst("--sidebar-switch-off=".count)) }
    let words = (flag ?? info.environment["DEW_SIDEBAR_SWITCH_OFF"] ?? "").split(separator: ",")
    return Set(words.map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
  }()
  static var reusesCells: Bool { !off.contains("reuse") }
  static var scrollsFirst: Bool { !off.contains("scroll") }
  static var keepsViewsInView: Bool { !off.contains("keptrect") }
}

/// The list's speed changes (the drag's first), each with a kill switch read at launch (a ladder: a switch on turns
/// every later change in this list off too). `DEW_DRAG_REBUILD_EVERY_SLOT=1`: the list makes its rows again for
/// every slot a page drag crosses, as before (`DragFrameGate`), and the drop's rows come at the end of the turn as before.
/// `DEW_EDGE_SCROLL_TRACK_EVERY_FRAME=1` (or the first): the edge scroll tracks the pointer again every frame, as
/// before, not only when the list or the pointer moved (`DragController.edgeScrollTick`).
/// `DEW_HOVER_QUERY_EACH=1` (or an earlier one): a pointer move over a folder's or divider's row asks the window server
/// for the window under the pointer again, as before, instead of reusing the row's answer for 0.1 s as page rows do;
/// and the sample after the pointer went onto or off a page row's button asks again too (`reconcileHover`).
enum SidebarDragFixes {
  private static func on(_ name: String) -> Bool { ProcessInfo.processInfo.environment[name] == "1" }
  static let rebuildsEverySlot = on("DEW_DRAG_REBUILD_EVERY_SLOT")
  static let edgeScrollTracksEveryFrame = rebuildsEverySlot || on("DEW_EDGE_SCROLL_TRACK_EVERY_FRAME")
  static let hoverQueriesEachMove = edgeScrollTracksEveryFrame || on("DEW_HOVER_QUERY_EACH")
  /// `DEW_STUCK_LABELS_EVERY_STEP=1` (or an earlier one): the pinned row and the stuck labels are read again on every
  /// scroll step, as before, not only when the offset crosses an edge where they change (`listScrolled`).
  static let stuckLabelsEveryStep = hoverQueriesEachMove || on("DEW_STUCK_LABELS_EVERY_STEP")
  /// `DEW_GULP_SWIFTUI=1` (or the drop frames' switch, `AppState.dropFramesAlways`): a page dropped into a closed
  /// folder is swallowed by a main-thread loop that moves the panel and rescales the preview at each step, not by Core
  /// Animation (`DragPreviewPanel.gulp`).
  @MainActor static let gulpSwiftUI = stuckLabelsEveryStep || AppState.dropFramesAlways || on("DEW_GULP_SWIFTUI")
  /// `DEW_CLOSE_ROW_FIRST=1` (or an earlier one): closing the shown page leaves the next page to the app's next-turn
  /// refresh, which can come after the list's row pass (the closed row's fade, the folder cards), as before
  /// (`showNextIfShownClosed`).
  static let closeRowFirst = stuckLabelsEveryStep || on("DEW_CLOSE_ROW_FIRST")
  /// `DEW_CLASSIC_SWITCH_RELOAD=1` (or an earlier one): Classic sidebar's flip makes every row of the list again, as before,
  /// instead of keeping the rows both sidebars have (`TabListController.keepRowsAcrossSwitch`).
  static let classicSwitchReloads = closeRowFirst || on("DEW_CLASSIC_SWITCH_RELOAD")
  /// In-place idle hover hint above the hairline (0 pt shift; set `DEW_LEGACY_IDLE_PIN_HOVER=1` for the 50 pt reveal).
  @MainActor static var inPlaceIdlePinHover = !on("DEW_LEGACY_IDLE_PIN_HOVER")
  /// `DEW_ROW_UPDATES_EACH=1` (or an earlier one): a page row draws its page's title, address, favicon and load start or
  /// stop as each comes, as before, instead of once per display frame at most (`SidebarRowFeed`).
  static let rowUpdatesEach = classicSwitchReloads || on("DEW_ROW_UPDATES_EACH")
  /// `DEW_ROW_LAYOUT_OLD=1` (or an earlier one): a page row's pill counts as press-tracking
  /// (`TabRow.pillPressTracking`), as before, instead of a button that triggers on a tap (`TabRow.pillButton`).
  static let rowLayoutOld = rowUpdatesEach || on("DEW_ROW_LAYOUT_OLD")
  /// `DEW_CLOSE_UNLOAD_NOW=1` (or an earlier one): a closed page's browser closes in the close itself, as before, not
  /// after the window's commit that shows the next page (`TabRuntime.unload(_:afterCommit:)`).
  static let closeUnloadsNow = closeRowFirst || on("DEW_CLOSE_UNLOAD_NOW")
  /// `DEW_ROWS_AFTER_SWITCH_OLD=1` (or an earlier one): a page row reads the window's current workspace itself, as
  /// before, so every row the list holds draws again on a switch, the cells waiting for reuse too (after the switch's
  /// frame, as they're hidden), instead of reading it from its cell (`RowCellCurrentWorkspace`).
  static let rowsAfterSwitchOld = rowUpdatesEach || on("DEW_ROWS_AFTER_SWITCH_OLD")
  /// `DEW_SWITCH_ROWS_REATTACH=1` (or an earlier one): a workspace switch removes every row of the list and inserts the
  /// new ones, each cell going out of the window and back in through the reuse queue, as before; not given its new row
  /// in place (`TabListController.giveRowsInPlace`).
  static let switchRowsReattach = rowLayoutOld || on("DEW_SWITCH_ROWS_REATTACH")
}

/// The window's current workspace as a list cell's page rows read it (`TabRow`'s pill: its page's workspace current
/// or not). Read from the window, every page row the list holds drew again on each switch: the ones in view, which are
/// given the new workspace's rows anyway, and the cells waiting for reuse, which show nothing and still held the
/// workspaces shown before (measured: 11 to 13 such rows after each ⌘↓, drawn again after the switch's first
/// frame, 4.6 ms of the main thread in Debug before the next one). A cell given a row gets a new one when it differs
/// (`HostingCellView.current(for:)`) and, while in a table, takes it when it changes (`rowsTakeCurrentWorkspace`).
@MainActor @Observable
final class RowCellCurrentWorkspace {
  /// The current workspace's id (nil: none).
  private(set) var id: UUID?

  init(_ workspace: Workspace? = nil) { id = workspace?.id }

  /// Writes only a change: an equal write would draw the cell's rows again.
  func take(_ workspace: Workspace?) {
    if id != workspace?.id { id = workspace?.id }
  }
}

/// One table's rows across Classic sidebar's flip (`TabListController.keepRowsAcrossSwitch`): its pages, folders,
/// dividers and empty folders' drop areas (the pages' rows) are the same rows in the same order in both sidebars, and
/// keep their cells. Every other row stays where it has the same pages' rows before it in both, in the same order, and
/// the rest go (`removals`, old indexes) or come (`insertions`, new indexes), as `NSTableView` takes them in one update.
/// Nil when the pages' rows differ, or the rows that would stay come in another order: the list is made again.
struct SidebarSwitchRows: Equatable {
  var removals = IndexSet()
  var insertions = IndexSet()
  /// New indexes of the rows that stayed and aren't pages' rows (configured again, their height asked again).
  var keptOthers = IndexSet()

  static func isPageRow(_ row: SidebarRow) -> Bool {
    switch row.kind {
    case .tab, .folder, .divider, .folderDropArea: return true
    default: return false
    }
  }

  init?(from old: [SidebarRow], to new: [SidebarRow]) {
    guard old.filter(Self.isPageRow).map(\.id) == new.filter(Self.isPageRow).map(\.id) else { return nil }
    /// Each row's key: its id and how many pages' rows come before it.
    func keys(_ rows: [SidebarRow]) -> [(id: SidebarRow.RowID, pagesBefore: Int, isPage: Bool)] {
      var pages = 0
      return rows.map { row in
        let page = Self.isPageRow(row)
        defer { if page { pages += 1 } }
        return (row.id, pages, page)
      }
    }
    struct Slot: Hashable { let id: SidebarRow.RowID; let pagesBefore: Int }
    let before = keys(old), after = keys(new)
    let oldSlots = Set(before.filter { !$0.isPage }.map { Slot(id: $0.id, pagesBefore: $0.pagesBefore) })
    let newSlots = Set(after.filter { !$0.isPage }.map { Slot(id: $0.id, pagesBefore: $0.pagesBefore) })
    let both = oldSlots.intersection(newSlots)
    func stays(_ key: (id: SidebarRow.RowID, pagesBefore: Int, isPage: Bool)) -> Bool {
      key.isPage || both.contains(Slot(id: key.id, pagesBefore: key.pagesBefore))
    }
    // What stays must be the same rows in the same order in both, or the table's rows would be others than `new`.
    guard before.filter(stays).map(\.id) == after.filter(stays).map(\.id) else { return nil }
    for (i, key) in before.enumerated() where !stays(key) { removals.insert(i) }
    for (i, key) in after.enumerated() {
      if !stays(key) { insertions.insert(i) } else if !key.isPage { keptOthers.insert(i) }
    }
  }
}

/// The scroll offsets around a part's offset for which its pinned row or stuck label, read at that offset, comes out the
/// same: every comparison of the offset made reading it narrows the range to its own side of the compared edge (both
/// ends open: on an edge, it may go either way), and a reading that moves with the offset (a label pushed out by the
/// next, a sticky held under its section's first row) holds for no other offset, but still for its own: a part that hasn't
/// scrolled since (the Side part while Main scrolls) keeps what it read.
struct StickyOffsetRange: Equatable {
  let offset: CGFloat
  private(set) var lower = -CGFloat.infinity, upper = CGFloat.infinity
  init(offset: CGFloat) { self.offset = offset }

  /// A comparison of the offset with `edge`.
  mutating func edge(_ edge: CGFloat) {
    guard edge.isFinite else { return moving() }
    if edge > offset { upper = min(upper, edge) } else if edge < offset { lower = max(lower, edge) } else { moving() }
  }
  /// The reading changes with the offset itself.
  mutating func moving() { lower = offset; upper = offset }
  func holds(_ offset: CGFloat) -> Bool { offset == self.offset || (offset > lower && offset < upper) }
}

/// A page drag's row passes, one per display frame at most (`TabListController.scheduleRebuild`). After a pass, until
/// the display's next frame begins, a pass waits for that frame's tick and runs there; the first pass of a frame isn't
/// held. The link ticks only while passes come: after a quiet frame it rests, and the next pass, a frame having begun,
/// runs at once. Rows that only moved still take the `.moves` path, not `NSTableView.moveRow`: it keeps the table's size
/// and gives the changed row views their new rows, where `moveRow` resized the table three times per move (`plan`).
@MainActor
final class DragFrameGate: NSObject {
  private var link: CADisplayLink?
  /// A frame began since the last pass: the next one runs at once.
  private var frameBegan = true
  private var waiting: (@MainActor () -> Void)?
  /// Passes that waited for the next frame (perf, E2E).
  private(set) var heldPasses = 0

  /// Whether `pass` waits for the display's next frame; it then runs on that frame's tick.
  func holds(_ pass: @escaping @MainActor () -> Void) -> Bool {
    guard !SidebarDragFixes.rebuildsEverySlot, !frameBegan, let link else { return false }
    waiting = pass
    heldPasses += 1
    link.isPaused = false
    return true
  }

  /// A pass ran during a drag: until the display's next frame begins, a later one waits. No window, no link: none waits.
  func didPass(on view: NSView?) {
    guard !SidebarDragFixes.rebuildsEverySlot else { return }
    if link == nil {
      guard let view, view.window != nil else { return }
      // On the display's frames, in every run loop mode (the button is held: AppKit may be tracking the mouse).
      let link = view.displayLink(target: self, selector: #selector(tick(_:)))
      link.add(to: .main, forMode: .common)
      self.link = link
    }
    frameBegan = false
    link?.isPaused = false
  }

  /// The drag is over: nothing waits any longer (the caller runs what did), and the link goes. Whether a pass waited.
  @discardableResult func stop() -> Bool {
    defer { waiting = nil }
    frameBegan = true
    link?.invalidate()
    link = nil
    return waiting != nil
  }

  @objc private func tick(_ link: CADisplayLink) {
    frameBegan = true
    if let pass = waiting {
      waiting = nil
      pass()
    } else {
      link.isPaused = true
    }
  }
}

/// The page rows' title, address, favicon and load start or stop, once per display frame at most.
/// A page that loads sends them in several run loop turns, often several in one frame (its address, its title as
/// the page sets it, its favicon, its load starting and ending), and each one drew its row again; with many pages
/// loading at once (a launch, a switch to a workspace whose pages load), every row drew several times a frame. The feed
/// reads each shown row's page under observation (`RowShownFields.Values`) and, when one of those fields changes, reads
/// it again at the end of that run loop turn if no reading ran since the display's last frame began, else on the next
/// frame's tick (`RowFieldsFrameGate`): every change within one frame is taken in one reading, the last value of each,
/// never more than a frame late. A row is read at once when the list gives it its cell (`cell(_:shows:)`), so a row
/// coming into view never shows anything older; one out of the tables is read no more until it's shown again.
/// The load's progress isn't one of these fields: the pill's fill reads it itself.
@MainActor
final class SidebarRowFeed {
  private var fields: [UUID: RowShownFields] = [:]
  /// The page each cell shows, and the number of cells showing each page (one, but a cell handed another row can be
  /// given it before the one it left is reused).
  private var cellPage: [ObjectIdentifier: UUID] = [:]
  private var cells: [UUID: Int] = [:]
  /// The page each page's one live observation watches (`withObservationTracking` holds it on the page until a field
  /// changes): a page is observed again only once its observation's change came, so a row shown again and again adds
  /// none. One of a page that's gone, or of an earlier page object, is ignored.
  private var armed: [UUID: Armed] = [:]
  private struct Armed { weak var page: BrowserTab? }
  private var pending: Set<UUID> = []
  private let gate = RowFieldsFrameGate()
  /// The list is gone (`stop`): its rows read their pages.
  private var stopped = false
  /// A view in the list's window, for the display's frames.
  var linkView: () -> NSView? = { nil }

  /// `cell` shows `page`'s row now (nil: no page's): the page's fields, read now, and observed from now on.
  func cell(_ cell: HostingCellView, shows page: BrowserTab?) -> RowShownFields? {
    guard !stopped else { return nil }
    let key = ObjectIdentifier(cell)
    let previous = cellPage[key]
    if previous != page?.id {
      if let previous { left(previous) }
      cellPage[key] = page?.id
      if let page { cells[page.id, default: 0] += 1 }
    }
    guard let page else { return nil }
    let values = read(page)
    if let shown = fields[page.id], shown.tab === page {
      shown.take(values)
      return shown
    }
    let shown = RowShownFields(page, values)
    fields[page.id] = shown
    return shown
  }

  /// `cell` left its table (`tableView(_:didRemove:forRow:)`).
  func cellLeft(_ cell: NSView?) {
    guard let cell, let id = cellPage.removeValue(forKey: ObjectIdentifier(cell)) else { return }
    left(id)
  }

  /// Why `page`'s row doesn't show its page's fields as they are now, if it doesn't (tests).
  func mismatch(of page: BrowserTab) -> String? {
    guard cells[page.id] != nil, let shown = fields[page.id], shown.tab === page else { return "not fed" }
    let differences = shown.taken.differences(from: RowShownFields.Values(page))
    return differences.isEmpty ? nil : differences.joined(separator: ", ")
  }

  /// The list is gone: nothing is read any more.
  func stop() {
    stopped = true
    gate.stop()
    pending = []
    fields = [:]
    cells = [:]
    cellPage = [:]
    armed = [:]
  }

  private func left(_ id: UUID) {
    let n = (cells[id] ?? 1) - 1
    guard n <= 0 else { cells[id] = n; return }
    cells[id] = nil
    fields[id] = nil
    pending.remove(id)
  }

  /// The page's fields now, observed unless its live observation still waits for a change: the first change after this
  /// asks for a reading (if the page's row is still shown by then).
  private func read(_ page: BrowserTab) -> RowShownFields.Values {
    let id = page.id
    if let watched = armed[id]?.page, watched === page { return RowShownFields.Values(page) }
    armed[id] = Armed(page: page)
    return withObservationTracking {
      RowShownFields.Values(page)
    } onChange: { [weak self, weak page] in
      if Thread.isMainThread {
        MainActor.assumeIsolated { self?.changed(id, page) }
      } else {
        Task { @MainActor [weak self, weak page] in self?.changed(id, page) }
      }
    }
  }

  private func changed(_ id: UUID, _ page: BrowserTab?) {
    guard !stopped, let page, let watched = armed[id]?.page, watched === page else { return }
    armed[id] = nil
    guard cells[id] != nil else { return }
    SidebarCellCounters.rowFieldChanges += 1
    pending.insert(id)
    gate.request(on: linkView()) { [weak self] in self?.flush() }
  }

  private func flush() {
    guard !pending.isEmpty else { return }
    let ids = pending
    pending = []
    SidebarCellCounters.rowFieldFlushes += 1
    for id in ids {
      guard cells[id] != nil, let shown = fields[id], let page = shown.tab else { continue }
      if shown.take(read(page)) { SidebarCellCounters.rowFieldsTaken += 1 }
    }
  }
}

/// When the page rows' fields are read (`SidebarRowFeed`): at the end of the run loop turn that asked, when no reading
/// ran since the display's last frame began; else on the next frame's tick. The link ticks only while readings come: after
/// a quiet frame it rests, and the next ask, a frame having begun, is read in its own turn (as `DragFrameGate`). A tick
/// that doesn't come in 50 ms (the window off screen, no display) lets the reading run anyway.
@MainActor
final class RowFieldsFrameGate: NSObject {
  private var link: CADisplayLink?
  private weak var view: NSView?
  /// A frame began since the last reading: the next one runs in its own turn.
  private var frameBegan = true
  private var waiting: (@MainActor () -> Void)?
  /// The reading queued for the end of this turn.
  private var queued: (@MainActor () -> Void)?
  private var fallbackWork: DispatchWorkItem?
  private var idleLinkWork: DispatchWorkItem?
  private var readingsThisFrame = 0
  private var lastRunTime: CFTimeInterval = 0

  /// Asks for `read` to run: one asked for and not run yet takes this ask too.
  func request(on view: NSView?, _ read: @escaping @MainActor () -> Void) {
    guard waiting == nil, queued == nil else { return }
    idleLinkWork?.cancel()
    idleLinkWork = nil
    if let view { self.view = view }
    if !frameBegan, let link {
      waiting = read
      link.isPaused = false
      fallbackWork?.cancel()
      let work = DispatchWorkItem { [weak self] in
        MainActor.assumeIsolated {
          guard let self, let read = self.waiting else { return }
          self.fallbackWork = nil
          self.waiting = nil
          self.frameBegan = true
          self.readingsThisFrame = 0
          self.run(read)
        }
      }
      fallbackWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
      return
    }
    // Isolated update after >= 20 ms of quiet with no live display link: run at the end of this turn without spinning up
    // a 30 Hz CADisplayLink and its 1 s idle teardown timer; a follow-up update inside 20 ms upgrades to the link.
    if link == nil, CACurrentMediaTime() - lastRunTime < 0.020, makeLink() {
      frameBegan = false
      waiting = read
      link?.isPaused = false
      fallbackWork?.cancel()
      let work = DispatchWorkItem { [weak self] in
        MainActor.assumeIsolated {
          guard let self, let read = self.waiting else { return }
          self.fallbackWork = nil
          self.waiting = nil
          self.frameBegan = true
          self.readingsThisFrame = 0
          self.run(read)
        }
      }
      fallbackWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
      return
    }
    queued = read
    RunLoop.main.perform(inModes: [.common]) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, let read = self.queued else { return }
        self.queued = nil
        self.run(read)
      }
    }
    // Asked from a run loop observer (an update flush, a CA commit), the block alone doesn't wake the loop before it
    // sleeps.
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  /// Nothing waits any more, and the link goes.
  func stop() {
    fallbackWork?.cancel()
    fallbackWork = nil
    idleLinkWork?.cancel()
    idleLinkWork = nil
    link?.invalidate()
    link = nil
    waiting = nil
    queued = nil
    frameBegan = true
    lastRunTime = 0
  }

  private func run(_ read: @MainActor () -> Void) {
    idleLinkWork?.cancel()
    idleLinkWork = nil
    let now = CACurrentMediaTime()
    if link != nil, view?.window == nil {
      link?.invalidate()
      link = nil
      frameBegan = true
    }
    if link != nil {
      frameBegan = false
      link?.isPaused = false
    } else if now - lastRunTime < 0.020, makeLink() {
      frameBegan = false
      link?.isPaused = false
    } else {
      readingsThisFrame = 0
    }
    lastRunTime = now
    readingsThisFrame += 1
    SidebarCellCounters.rowFieldFlushesMostInOneFrame = max(SidebarCellCounters.rowFieldFlushesMostInOneFrame, readingsThisFrame)
    read()
  }

  /// Coalesced at up to 30 Hz in every run loop mode (AppKit may be tracking the mouse) so multi-tab load bursts
  /// update sidebar titles/favicons smoothly without waking the main thread at 120 Hz. No window: none.
  private func makeLink() -> Bool {
    if link != nil { return true }
    guard let view, view.window != nil else { return false }
    let link = view.displayLink(target: self, selector: #selector(tick(_:)))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    link.add(to: .main, forMode: .common)
    self.link = link
    return true
  }

  @objc private func tick(_ link: CADisplayLink) {
    frameBegan = true
    readingsThisFrame = 0
    if let read = waiting {
      waiting = nil
      fallbackWork?.cancel()
      fallbackWork = nil
      run(read)
    } else {
      link.isPaused = true
      idleLinkWork?.cancel()
      let work = DispatchWorkItem { [weak self] in
        MainActor.assumeIsolated {
          guard let self, self.waiting == nil, self.queued == nil else { return }
          self.idleLinkWork = nil
          self.link?.invalidate()
          self.link = nil
          self.frameBegan = true
        }
      }
      idleLinkWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }
  }
}

/// Perf counters (read by `UIPerf`): row layouts and row-view configurations.
@MainActor enum SidebarCellCounters {
  /// Row hover samples (`TabListController.reconcileHover`) and their main-thread time (ms).
  static var hoverSamples = 0
  static var hoverMs = 0.0
  /// Of those, the samples for a pointer move over the list (or onto or off a page row's button), and the window
  /// server's answers the samples asked for (the window under the pointer, `TabListController.isFrontmost`; a move
  /// inside a row found uncovered reuses its answer).
  static var hoverMoveSamples = 0
  static var hoverWindowQueries = 0
  /// Readings of the pinned row and the stuck labels (`TabListController.updateStickyRow`), and scroll steps that kept
  /// them without one (no edge crossed, `stickyHolds`).
  static var stickyUpdates = 0
  static var stickySkips = 0
  /// Closes of the shown page whose next page the list showed before its row pass (`showNextIfShownClosed`).
  static var closeShowsFirst = 0
  /// Row passes that started with the main pane still showing a closed page while the workspace had its next one (none
  /// with the change on, but within 0.1 s of the last switch or close).
  static var rowPassesBeforeNextShown = 0
  /// Classic sidebar's flips: list passes that kept the rows both sidebars have, those that made every row again (the
  /// pages' rows differed), and the rows that came or went in the kept ones (`keepRowsAcrossSwitch`).
  static var classicSwitchKeeps = 0
  static var classicSwitchReloads = 0
  static var classicSwitchRowsChanged = 0
  /// A workspace switch's rows given to the row views the tables had, in place (`giveRowsInPlace`).
  static var switchRowsGivenInPlace = 0
  /// Scrolls that kept the page in front in view as the list's height or rows changed (`TabListController.keepFrontInView`).
  static var frontFollows = 0
  /// The list's and its tables' layout passes (what following must not add to, `keepFrontInView`).
  static var listLayouts = 0
  static var tableLayouts = 0
  /// Row hosting views that joined a window (each one, with an assistive app on, renders its row for its accessibility
  /// focus there and then).
  static var rowHostsJoinedWindow = 0
  /// List row passes (`TabListController.rebuild`), in every build (`ShellPerfCounters.tableRebuilds` only in perf runs).
  static var rowPasses = 0
  /// The page rows' fields (`SidebarRowFeed`): changes of a shown row's page seen (one per row until it's read again),
  /// the passes that took them (at most one per display frame), the rows whose fields changed in them, and the most
  /// passes in one display frame.
  static var rowFieldChanges = 0
  static var rowFieldFlushes = 0
  static var rowFieldsTaken = 0
  static var rowFieldFlushesMostInOneFrame = 0
  static var layouts = 0
  static var configures = 0
  /// Row cells made (`HostingCellView`s).
  static var cellsMade = 0
  /// Main-thread time (ms) spent in row hosting-view layout passes (perf harness).
  static var layoutMs = 0.0
  /// The main window's root hosting view: layout passes and their time (perf harness).
  static var rootLayouts = 0
  static var rootLayoutMs = 0.0
  /// Distinct row views laid out since the last reset (perf harness only).
  static var distinct: Set<ObjectIdentifier>?
  /// The page rows' titles as last drawn, struck through or not, by page (E2E only: nil, as shipped, costs one check per
  /// title drawn). A row that missed a change it depends on keeps its old entry.
  static var titlesStruck: [UUID: Bool]?
  static func noteTitle(_ id: UUID, struck: Bool) {
    guard titlesStruck != nil else { return }
    titlesStruck?[id] = struck
  }
  /// What marked row views as needing layout, by the call stack that did, since the last reset (perf harness only;
  /// nil, as shipped, costs one check per invalidation).
  static var invalidations: [String: Int]?

  /// A call stack as frame names, from `skip` frames up.
  nonisolated static func stack(skipping skip: Int, depth: Int) -> String {
    Thread.callStackSymbols.dropFirst(skip).prefix(depth).map { line -> String in
      // "3   AppKit   0x0000000187654321 -[NSView foo] + 123": the module and the name.
      let parts = line.split(separator: " ", omittingEmptySubsequences: true)
      guard parts.count > 3 else { return line }
      var name = parts[3...].joined(separator: " ")
      if let plus = name.range(of: " + ", options: .backwards) { name = String(name[..<plus.lowerBound]) }
      return "\(parts[1]):\(name.prefix(90))"
    }.joined(separator: " < ")
  }
}

/// Forwards the list's pointer moves (`TabListController.trackPointer`); the controller samples the pointer itself, so
/// an event's own place doesn't matter, only that the list's moves reach it.
private final class PointerTracker: NSResponder {
  /// `true` for a move (inside the list), `false` for entering or leaving it.
  var onEvent: (@MainActor (_ moved: Bool) -> Void)?
  // Pointer action: page-hover-card, folder-peek
  override func mouseEntered(with event: NSEvent) { onEvent?(false) }
  // Pointer action: page-hover-card, folder-peek
  override func mouseMoved(with event: NSEvent) { onEvent?(true) }
  // Pointer action: page-hover-card, folder-peek
  override func mouseExited(with event: NSEvent) { onEvent?(false) }
}

/// The list's clip view. With the room beside the rows (`TabListContainerView.bleed`, the scroll view's left / right
/// content insets) its x rests at minus the left inset: `setBoundsOrigin` and `NSView.scroll(_:)` keep it there, but
/// `scroll(to:)` takes the x it's given, and x 0 would move the rows off the column's edges.
final class TabListClipView: NSClipView {
  override func scroll(to newOrigin: NSPoint) {
    super.scroll(to: NSPoint(x: -contentInsets.left, y: newOrigin.y))
  }

  /// Under the last row: the list's empty space (`SidebarEmptySpaceMenu`).
  // Pointer action: list-right-click
  override func menu(for event: NSEvent) -> NSMenu? {
    if let table = documentView as? TabListNSTableView, let controller = table.delegate as? TabListController {
      return controller.emptySpaceMenu()
    }
    return super.menu(for: event)
  }

  /// Under the last row: empty chrome (`EmptyChromeClick`).
  // Pointer action: empty-chrome-click
  override func mouseDown(with event: NSEvent) {
    // Pointer action: empty-chrome-click
    guard event.clickCount == 1, let window else { return super.mouseDown(with: event) }
    EmptyChromeClick.clicked(in: window)
  }
}

/// A row that draws past its bounds (`NSTableRowView` clips by default): a selected page's emboss shadow reaches past its
/// pill, into the row below and the room beside the list (`TabListContainerView.bleed`).
private final class UnclippedRowView: NSTableRowView {
  init(identifier: NSUserInterfaceItemIdentifier) {
    super.init(frame: .zero)
    self.identifier = identifier
    wantsLayer = true
    clipsToBounds = false
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  // Launch tally (`DEW_LAUNCH_MARKS=1`): the row view joining the window, and its layout.
  override func viewDidMoveToWindow() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabList.rowViewMoveToWindow", launchTally) }
    super.viewDidMoveToWindow()
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabList.rowViewLayout", launchTally) }
    super.layout()
  }
}

// MARK: - The workspace row's swipe

@MainActor
extension TabListController {
  /// Two fingers sideways switched workspace (`WorkspaceRowController`): the new pages come in 24 pt from the side the
  /// next workspace is on (+1 the right), crossfading from the old ones, 180 ms (the list's own layer
  /// gets a CA fade and a small translation, nothing is laid out again; the title, favorites and row stay still). Reduce
  /// Motion: the fade only. Animations off: nothing.
  func slideIn(from step: Int) {
    guard AnimationPolicy.app.enabled, let layer = container?.layer else { return }
    let fade = CATransition()
    fade.type = .fade
    fade.duration = Motion.duration(0.18)
    layer.add(fade, forKey: "workspaceRow.swipeFade")
    guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
    let slide = CABasicAnimation(keyPath: "transform.translation.x")
    slide.fromValue = CGFloat(step) * 24
    slide.toValue = 0
    slide.duration = Motion.duration(0.18)
    slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
    layer.add(slide, forKey: "workspaceRow.swipeSlide")
  }

  /// The workspace whose pages the list holds now (a swipe's hand-over waits for the new one).
  var listedWorkspaceID: UUID? { workspace?.id }

  /// The slide ends at once: a click or a drag goes where the rows really are.
  func finishSlide() {
    container?.layer?.removeAnimation(forKey: "workspaceRow.swipeFade")
    container?.layer?.removeAnimation(forKey: "workspaceRow.swipeSlide")
  }
}
