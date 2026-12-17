import AppKit
import DewCore

/// The drawer (Drawer): the open folder's pages, or a page and its subpages, as the sidebar lists them
/// (its rows, icons and indents, a divider's heading before its pages, a page's caret folding its subpages in place, in
/// its favicon's place while its row is hovered as the column's, the rows' own menus), in a panel hanging from its pill over the page: the floating panel's look and shadow (design rule G9), r14, 300
/// wide, growing to 60 % of the window before it scrolls. It stays open as pages are picked in it; a click outside it
/// (2026-12-12), Esc, its pill again or another folder's close it; its ✓, carets, menus and drags don't.
/// Rows drag in and out with the sidebar's dashed slot (`StripDrag`), a divider by its heading
/// with its pages; a folder without pages shows "Drop pages here" while something is dragged. The strip lays it under
/// its pill as the row scrolls, reorders or resizes (`SidebarStrip.placeDrawer`). Its frame has 16 pt of room round
/// the panel for its shadow.
///
/// A folder's drawer has a title row: the folder's name. A page's has none (2026-12-07): the page's own row is the
/// drawer's top, its name said once. Its rows read and act as the column's (2026-12-07): each has the column row's ✓ on
/// hover (Mark as done; the page's own row's takes its subpages with it, as in the column), a folder's title row the
/// column folder row's ✓ (its pages), in place of a ✕ that closed only the drawer; a subpage's favicon sits one column
/// indent in from its parent's, the column's dots under the parent's favicon before its row (`subIndent`,
/// `StripSubpageDots`), in a folder's drawer too. Indented, a subpage's row is still its whole line, as the column's row
/// is the list's whole width (2026-12-07): the room before its pill picks it up, opens it and lights it (`lineRow`), and
/// a dragged page finds the row and the slot by their lines (`reportFrames`), so a folder's left gutter beside a subpage
/// takes a page out of the folder as it does beside any other row.
@MainActor
final class StripDrawer: NSView {
  static let width: CGFloat = 300
  /// A subpage's row's indent in the drawer (2026-12-07; it was one favicon's width, with no mark saying the row was a
  /// subpage): the column's own (`RowSize.subIndent`, 30 at Default, growing with Text size). As in the column, the row
  /// starts where its parent's icon slot ends, the subpage's dots in the slot before it, under the parent's favicon, and
  /// its own favicon that indent in from its parent's. (Until 2026-12-08 a row had a caret's room before its icon slot,
  /// and a subpage's row stood that much further in; the caret is in the icon slot now, `StripRowCaret`.)
  static var subIndent: CGFloat { RowSize.subIndent }
  /// The title row's height (a folder's drawer); a page's drawer has none.
  static let titleRow: CGFloat = 30
  private let app: AppState
  private let drag: StripDrag
  /// The view the drag's coordinates are in (the strip's row).
  weak var space: NSView? { didSet { headingPress.space = space } }
  private let panelShadow = CardShadow(style: .floatingSidebar)
  private let background: FloatingPanel
  private let clip = StripDropPanel()
  private let name = Label(labelWithString: "")
  /// A folder's title row: the column folder row's ✓ (`StripRowDone.folder`), while the pointer is on the title row;
  /// hovered, the name struck through, as the column's.
  private var folderDone: (button: TabActionButton, tip: ToolTip)?
  private let nameStrike = Strikethrough()
  private var titleHovered = false { didSet { if titleHovered != oldValue { needsLayout = true } } }
  private var hoveringFolderDone = false { didSet { if hoveringFolderDone != oldValue { needsLayout = true } } }
  /// The slot's dots while it stands for a subpage's place (`Shown.slotIndented`), as the column's slot has them.
  private let slotDots = StripSubpageDots()
  private let scroll = NSScrollView()
  private let content = StripPagesList.Flipped()
  private let slot = StripDropSlot()
  private let empty = Label(labelWithString: "No pages yet")
  /// A folder without pages, mid-drag: its drop area (`StripFolderDropArea`), in the slot's place.
  private let dropArea = StripFolderDropArea()
  /// A divider's heading picked up (`StripGroupPress`).
  private lazy var headingPress: StripGroupPress = {
    let press = StripGroupPress(app: app)
    press.drag = drag
    return press
  }()
  private var rows: [UUID: StripDrawerRow] = [:]
  /// The row under the pointer, by its entry, from one hit test for the drawer (`ScrollHover`, `.frontmost`): read again
  /// on each scroll, on a row's (its dots', its line's) enter or exit and as rows come or go. Scrolled, the drag finds the
  /// rows where they now show (and only those in view), and aims where they now are.
  private lazy var hover: ScrollHover<UUID> = ScrollHover(scroll, pointer: .frontmost, scrolled: { [weak self] sync in
    guard let self else { return }
    self.reportFrames()
    // Scrolled under a still pointer: lit only the row under it, and a drag aims where the rows now are.
    sync()
    let y = self.scroll.contentView.bounds.minY
    let moved = y != self.lastScrollY
    self.lastScrollY = y
    self.drag.retrack(scrolled: moved)
  }, row: { [weak self] sample in
    sample.row(in: self?.rows.values.map { $0 } ?? [])?.entry.id
  }, changed: { [weak self] old, new in
    if let old { self?.rows[old]?.setHover(false) }
    if let new { self?.rows[new]?.setHover(true) }
  })
  private var headers: [UUID: StripPagesList.DividerHeader] = [:]
  /// The looks the headings were made with (`Shown.headerLooks`).
  private var madeLooks: [UUID: String] = [:]
  private var lastScrollY: CGFloat = 0
  private var observation: StateObservation?
  /// As tall as it may grow before it scrolls.
  var maxHeight: CGFloat = 400
  private var layoutMotion: Animation?
  /// Called when its height for its rows changes (the strip lays it out again).
  var heightChanged: (() -> Void)?

  /// What the list lays out from (read in its observation).
  private struct Shown: Equatable {
    var item: UUID?
    /// A folder's name, on its title row. Nil for a page's drawer: no title row (the page's own row leads the list).
    var title: String?
    /// The folder is being renamed (from its pill's menu): its title row shows no ✓, as the column's folder row.
    var renaming = false
    var entries: [StripRowEntry] = []
    var headers: [Int: [UUID]] = [:]
    /// Each heading's name and icon: a rename or a new icon makes it again.
    var headerLooks: [UUID: String] = [:]
    var lifted: UUID?
    var slotBefore: UUID?
    var slotAfter: UUID?
    var slotShown = false
    var slotLit = false
    var slotIndented = false
    var slotDivider: UUID?
    var slotAfterDivider = false
    var holdsRow = false
    /// The other rows the drag carries (`StripDrag.carriedPages`), and a divider carried by its heading: out of the list
    /// while they're carried, one slot standing for them all.
    var carried: Set<UUID> = []
    var liftedDivider: UUID?
    /// A Side page's drawer: its slot in Side's color.
    var side = false
    /// The drawer is a folder's without pages and something is dragged: "Drop pages here" shows.
    var dropArea = false
    var dropAreaLit = false
    var accent: NSColor = .accentMain
    var sideAccent: NSColor = .accentMain
  }
  private var shown = Shown()
  /// The rows laid out as lifted or carried (nothing tall) the last time.
  private var laidGone = Set<UUID>()

  init(app: AppState, drag: StripDrag) {
    self.app = app
    self.drag = drag
    background = FloatingPanel(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(panelShadow)
    addSubview(clip)
    clip.wantsLayer = true
    clip.layer?.cornerRadius = 14
    clip.layer?.cornerCurve = .continuous
    clip.layer?.masksToBounds = true
    clip.addSubview(background)
    background.cornerRadius = 14
    DewType.track(name, 12, weight: .semibold)
    name.textColor = .secondaryLabelColor
    name.lineBreakMode = .byTruncatingTail
    clip.addSubview(name)
    clip.layer?.addSublayer(nameStrike.bar)
    scroll.drawsBackground = false
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsetsZero
    scroll.hasVerticalScroller = false
    scroll.hasHorizontalScroller = false
    scroll.horizontalScrollElasticity = .none
    scroll.contentView.drawsBackground = false
    scroll.documentView = content
    // Scrolled, the drag finds the rows where they now show (and only those in view): `hover`.
    _ = hover
    clip.addSubview(scroll)
    content.addSubview(slot)
    ViewAnchors.tag(slot, "strip.drawerSlot")
    slot.isHidden = true
    content.addSubview(slotDots)
    DewType.track(empty, 12)
    empty.textColor = .secondaryLabelColor
    content.addSubview(empty)
    content.addSubview(dropArea)
    ViewAnchors.anchor(clip, "strip.drawer")
    observation = StateObservation(value: { [weak self] in self?.readShown() ?? Shown() }, changed: { [weak self] motion in
      guard let self else { return }
      let wasDragging = self.shown.lifted != nil
      let dragging = self.shown.slotShown || self.drag.isDragging
      let oldHeight = self.panelHeight
      let oldEntries = self.shown.entries
      self.shown = self.readShown()
      self.sync()
      self.layoutMotion = dragging ? AnimationPolicy.app(.fastSnap) : motion
      if self.panelHeight != oldHeight { self.heightChanged?() }
      self.needsLayout = true
      self.layoutSubtreeIfNeeded()
      self.layoutMotion = nil
      if oldEntries != self.shown.entries {
        self.drag.pickupRowsChanged(in: .drawer)
        // A row marked done (or brought back) moves the others under a still pointer: lit, and with its ✓, only the
        // one under it now.
        self.syncHover()
      }
      // The drag over: the list at rest again at once, as the column's (`DragController.finish`).
      if wasDragging, self.shown.lifted == nil {
        self.edgeScroller.stop()
        self.syncHover()
      }
    })
    shown = readShown()
    sync()
    // A new Text size or Sidebar spacing: rows as tall as the column's (`RowSize`), the header measured again.
    DewType.observe(self) { [weak self] in self?.needsLayout = true }
    DewSidebarSpacing.observe(self) { [weak self] in
      guard let self else { return }
      self.heightChanged?()
      self.needsLayout = true
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }
  /// The panel takes the pointer; its shadow's room doesn't. A subpage's row takes it on its whole line (`lineRow`).
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    if hit === self || hit === panelShadow { return nil }
    if hit === content || hit === scroll.contentView || hit === scroll, let superview,
       let row = lineRow(at: content.convert(point, from: superview)) { return row }
    return hit
  }

  /// The subpage's row whose line `point` (in the list) is on, before its pill: the room its indent leaves, with its
  /// dots. The column's row is the list's whole width, so a press there picks the subpage up and a click opens it;
  /// here the row's view is its pill, and its line is found for it (2026-12-07). Only what shows of the list.
  private func lineRow(at point: CGPoint) -> StripDrawerRow? {
    guard scroll.contentView.bounds.contains(point) else { return nil }
    return rows.values.first { row in
      !row.isHidden && row.alphaValue > 0 && row.lead > 0 && row.frame.height > 0
        && CGRect(x: row.frame.minX - row.lead, y: row.frame.minY, width: row.lead, height: row.frame.height).contains(point)
    }
  }

  private func readShown() -> Shown {
    var s = Shown()
    guard let item = app.stripDrawerItem else { return s }
    s.item = item.id
    if case .folder(let folder, _) = item {
      s.title = folder.displayName
      s.renaming = app.sidebar.renamingFolderItemID == folder.id
    }
    let row = SidebarStripRow.drawer(for: item)
    s.entries = row.entries
    s.headers = row.dividerHeadings.mapValues { $0.map(\.id) }
    s.headerLooks = Dictionary(row.dividerHeadings.values.flatMap { $0 }.map { ($0.id, "\($0.name)\u{1}\($0.icon ?? "")") },
                               uniquingKeysWith: { a, _ in a })
    s.accent = app.palette.accent
    s.sideAccent = app.palette.accentAlt
    if case .side = item { s.side = true }
    if drag.isDragging || (drag.handedOff && drag.slotRow == .drawer), let lifted = drag.lifted {
      s.lifted = lifted.entry.id
      s.holdsRow = drag.holdReady || drag.slotFolder != nil
      s.slotIndented = drag.slotIndented
      s.slotDivider = drag.slotDivider
      s.slotAfterDivider = drag.slotAfterDivider
      s.carried = Set(drag.carriedPages.map(\.id)).subtracting([lifted.entry.id])
      if case .divider(let divider) = lifted.dragged { s.liftedDivider = divider.id }
      if case .folder = item, !drag.handedOff {
        let projected = SidebarStripRow.drawer(for: item, dragged: lifted.dragged, session: drag.carriedSession)
        s.dropArea = projected.emptyFolderDropGap != nil
        s.dropAreaLit = drag.overDrawerDropArea
      }
      if drag.slotRow == .drawer {
        s.slotShown = true
        s.slotLit = !drag.handedOff
        s.slotBefore = drag.slotBefore
        s.slotAfter = drag.slotAfter
      }
    }
    return s
  }

  /// A row for each page, a heading for each divider (made here, outside layout).
  private func sync() {
    name.stringValue = shown.title ?? ""
    name.isHidden = shown.title == nil
    if shown.title == nil {
      titleHovered = false
      hoveringFolderDone = false
    }
    var ids = Set<UUID>()
    for entry in shown.entries {
      ids.insert(entry.id)
      if let view = rows[entry.id] {
        view.entry = entry
      } else {
        let view = StripDrawerRow(app: app, drag: drag, entry: entry)
        view.owner = self
        if hover.current == entry.id { view.setHover(true) }
        content.addSubview(view)
        content.addSubview(view.subDots)
        view.subDots.row = view
        view.subDots.pointer = { [weak self] in self?.syncHover() }
        rows[entry.id] = view
      }
    }
    for (id, view) in rows where !ids.contains(id) {
      if hover.current == id { hover.forget() }
      view.gone()
      view.subDots.removeFromSuperview()
      view.removeFromSuperview()
      rows[id] = nil
    }
    let dividers: [UUID: PageDivider] = {
      guard let item = app.stripDrawerItem else { return [:] }
      return Dictionary(SidebarStripRow.drawer(for: item).dividerHeadings.values.flatMap { $0 }.map { ($0.id, $0) },
                        uniquingKeysWith: { a, _ in a })
    }()
    let headerIDs = Set(shown.headers.values.flatMap { $0 })
    // Renamed or given another icon: made again with its new look.
    for (id, view) in headers where madeLooks[id] != shown.headerLooks[id] {
      view.removeFromSuperview()
      headers[id] = nil
    }
    madeLooks = shown.headerLooks
    for id in headerIDs where headers[id] == nil {
      guard let divider = dividers[id] else { continue }
      let view = StripPagesList.DividerHeader(app: app, divider: divider)
      view.press = headingPress
      view.takesLandings()
      content.addSubview(view)
      headers[id] = view
    }
    for (id, view) in headers where !headerIDs.contains(id) {
      view.removeFromSuperview()
      headers[id] = nil
    }
  }

  /// The title row's height: a folder's drawer only.
  private var titleHeight: CGFloat { shown.title == nil ? 0 : Self.titleRow }

  /// The panel's height for its rows (its title row, the list), up to `maxHeight`.
  var panelHeight: CGFloat {
    let rowsShown = shown.entries.filter { $0.id != shown.lifted && !shown.carried.contains($0.id) }.count + (shown.slotShown ? 1 : 0)
    let headings = shown.headerLooks.keys.filter { $0 != shown.liftedDivider }.count
    let list = 12 + CGFloat(max(1, rowsShown)) * RowSize.pitch + CGFloat(headings) * 24
    return min(maxHeight, titleHeight + list)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let panel = bounds.insetBy(dx: 16, dy: 16)
    clip.frame = panel
    // The pointer's area follows the panel: AppKit can ask for it before this pass gives the panel its new size (rows
    // come or go), and a smaller panel's old area reaches past it (where the pointer would still count as on the drawer).
    if let panelArea, panelArea.rect != panel { updateTrackingAreas() }
    background.frame = clip.bounds
    panelShadow.frame = bounds
    panelShadow.show([CardShadow.Card(rect: panel, cornerRadius: 14, coverRadius: 14)], animation: nil)
    let titled = shown.title != nil
    let pitch = RowSize.pitch
    let inset = RowSize.gap / 2
    let top: CGFloat = 6
    // A folder's ✓ on its title's line, its box ending where the rows' own ✓ boxes end (a row 6 in, its pill's 5 pt
    // padding), while the pointer is on the title row.
    let doneBox = CGRect(x: panel.width - 6 - Metrics.tabPadding - RowSize.iconSlot, y: 6, width: RowSize.iconSlot, height: 24)
    // (Not while the folder is renamed: the column's folder row hides its actions then, 2026-12-07.)
    let showsFolderDone = titled && titleHovered && shown.lifted == nil && !shown.renaming
    layoutFolderDone(showsFolderDone, box: doneBox)
    let h = ceil(name.intrinsicContentSize.height)
    // On the rows' favicons' edge (a row 6 in, its 5 pt padding, the icon slot's middle less half the favicon).
    let nameX: CGFloat = 6 + Metrics.tabPadding + (RowSize.iconSlot - RowSize.favicon) / 2
    name.frame = CGRect(x: nameX, y: (18 - h / 2).rounded(), width: max(0, (showsFolderDone ? doneBox.minX : panel.width - 6) - 8 - nameX), height: h)
    name.wantsLayer = true
    nameStrike.update(titled && hoveringFolderDone && showsFolderDone, over: name, color: .secondaryLabelColor, appearance: effectiveAppearance,
                      textWidth: min(name.frame.width, ceil(name.intrinsicContentSize.width)))
    scroll.frame = CGRect(x: 0, y: titleHeight, width: panel.width, height: max(0, panel.height - titleHeight))
    // The list: rows 40 apart, a heading 24, the slot where a dragged page lands.
    var y = top
    /// A row's or the slot's far end: the panel's, 6 in.
    func rowEnd() -> CGFloat { panel.width - 6 }
    var slotFrame: CGRect?
    func placeSlot() {
      let x = 6 + (shown.slotIndented ? Self.subIndent : 0)
      slotFrame = CGRect(x: x, y: y + inset, width: rowEnd() - x, height: RowSize.pill)
      y += pitch
    }
    var frames: [UUID: CGRect] = [:]
    var gone = Set<UUID>()
    // The explicit empty area sits ahead of even a drawer's first divider (2026-12-06).
    let showsArea = shown.dropArea
    dropArea.isHidden = !showsArea
    if showsArea {
      dropArea.frame = CGRect(x: 6, y: y + inset, width: panel.width - 12, height: RowSize.pill)
      dropArea.show(lit: shown.dropAreaLit, accent: shown.accent)
      y += pitch
    }
    func placeHeaders(at index: Int) {
      for id in shown.headers[index] ?? [] {
        guard let header = headers[id] else { continue }
        if shown.slotShown, shown.slotDivider == id, !shown.slotAfterDivider { placeSlot() }
        // A divider carried by its heading: the heading out of the list with its pages (its press stays with it).
        let carried = id == shown.liftedDivider
        header.alphaValue = carried ? 0 : 1
        header.frame = CGRect(x: 6, y: y, width: panel.width - 12, height: carried ? 0 : 24)
        if !carried { y += 24 }
        if shown.slotShown, shown.slotDivider == id, shown.slotAfterDivider { placeSlot() }
      }
    }
    for (i, entry) in shown.entries.enumerated() {
      placeHeaders(at: i)
      if !showsArea, shown.slotShown, shown.slotDivider == nil, shown.slotBefore == entry.id { placeSlot() }
      guard let view = rows[entry.id] else { continue }
      let lifted = entry.id == shown.lifted || shown.carried.contains(entry.id)
      if lifted { gone.insert(entry.id) }
      let isSub: Bool = { if case .member(_, _, _, true) = entry.kind { return true } else { return false } }()
      let x: CGFloat = 6 + (isSub ? Self.subIndent : 0)
      let frame = CGRect(x: x, y: y + inset, width: (lifted ? panel.width - 6 : rowEnd()) - x, height: lifted ? 0 : RowSize.pill)
      view.alphaValue = lifted ? 0 : 1
      view.lead = x - 6
      // Let go, it's in its place at once, as the column's dropped row is where its slot was.
      let landing = !lifted && laidGone.contains(entry.id)
      LayerMotion.set(view, frame: frame, animation: lifted || landing ? nil : layoutMotion)
      // A subpage's dots in the slot before its row, moving with it; gone with a lifted row.
      view.subDots.isHidden = !isSub || lifted
      if isSub { LayerMotion.set(view.subDots, frame: StripSubpageDots.slot(before: frame), animation: lifted || landing ? nil : layoutMotion) }
      // The drag's: the row's whole line, from the list's edge (`reportFrames`).
      frames[entry.id] = CGRect(x: 6, y: frame.minY, width: frame.maxX - 6, height: frame.height)
      if !lifted { y += pitch }
      if !showsArea, shown.slotShown, shown.slotDivider == nil, shown.slotAfter == entry.id { placeSlot() }
    }
    laidGone = gone
    placeHeaders(at: shown.entries.count)
    if shown.slotShown, slotFrame == nil, !showsArea { placeSlot() }
    empty.isHidden = !shown.entries.isEmpty || showsArea
    if shown.entries.isEmpty, !showsArea {
      let eh = ceil(empty.intrinsicContentSize.height)
      empty.frame = CGRect(x: 16, y: 10, width: panel.width - 32, height: eh)
      y = max(y, 10 + eh + 10)
    }
    let slotArriving = slotFrame != nil && slot.isHidden
    slot.isHidden = slotFrame == nil
    slot.alphaValue = shown.holdsRow ? 0 : 1
    if let slotFrame {
      // Lit, as the column's slot is while it stands for a place, in its section's color.
      slot.accent = shown.side ? shown.sideAccent : shown.accent
      slot.lit = shown.slotLit
      if slotArriving { slot.frame = slotFrame } else { LayerMotion.set(slot, frame: slotFrame, animation: layoutMotion) }
    }
    // The slot at a subpage's depth says so with the column's dots, as the column's slot does; hidden with a held slot.
    let slotDotsShown = slotFrame != nil && shown.slotIndented && !shown.holdsRow
    slotDots.isHidden = !slotDotsShown
    if let slotFrame, slotDotsShown {
      slotDots.show(active: false, hovered: false, accent: shown.side ? shown.sideAccent : shown.accent)
      slotDots.frame = StripSubpageDots.slot(before: slotFrame)
    }
    content.frame = CGRect(x: 0, y: 0, width: panel.width, height: max(y + 6, scroll.frame.height))
    laidFrames = frames
    // (The slot's line too, whatever depth it shows: one measure across the row for both depths, as the column's own
    // row in its slot.)
    laidSlot = slotFrame.map { CGRect(x: 6, y: $0.minY, width: $0.maxX - 6, height: $0.height) }
    reportFrames()
  }

  /// A folder's ✓ in its box on the title row, made the first time it shows (`StripRowDone.folder`).
  private func layoutFolderDone(_ shows: Bool, box: CGRect) {
    guard shows || folderDone != nil else { return }
    let done = folderDone ?? {
      let made = StripRowDone.folder(app: app, folder: { [weak self] in
        guard let self, case .folder(let folder, _)? = self.app.stripDrawerItem else { return nil }
        return folder
      }, onHover: { [weak self] on in self?.hoveringFolderDone = on })
      made.button.isHidden = true
      clip.addSubview(made.button)
      // (A tag for tests only, out of the catalog: a guide never points at a control that closes pages, as the
      // column's `tabRow.done.`.)
      ViewAnchors.tag(made.button, "strip.drawer.done")
      folderDone = made
      return made
    }()
    done.button.frame = box
    StripRowDone.set(done.button, shown: shows)
    if !shows { hoveringFolderDone = false }
  }

  /// The rows' lines as laid out (in the content), for a report after a scroll: a subpage's from the list's edge, not
  /// from its indented pill (the drag missed a subpage's row in the room before its pill, 47 pt wide since
  /// its indent became the column's, and a page let go there in a folder's left gutter went into the folder).
  private var laidFrames: [UUID: CGRect] = [:]
  private var laidSlot: CGRect?

  /// The row under the pointer lit, every other one not (one hit test: rows scrolled under a still pointer hear no enter
  /// or exit). A row's own enter and exit ask here too.
  fileprivate func syncHover() { hover.sync() }

  /// Where the drag finds the rows (in its space): those in view of its scroll.
  private func reportFrames() {
    guard let space, window != nil else { return }
    let visible = scroll.contentView.bounds
    // (What the drag carries besides the lifted row is no place to drop by.)
    drag.drawerFrames = laidFrames.filter { !shown.carried.contains($0.key) && ($0.value.height == 0 || visible.intersects($0.value)) }
      .mapValues { space.convert($0, from: content) }
    // (A divider carried by its heading has no heading in the list to drop by.)
    drag.drawerHeaderFrames = headers.filter { $0.key != shown.liftedDivider }
      .compactMapValues { visible.intersects($0.frame) ? space.convert($0.frame, from: content) : nil }
    drag.drawerViewport = space.convert(scroll.contentView.visibleRect, from: scroll.contentView)
    drag.drawerScrollEdges = (visible.minY > 0.5, visible.maxY < content.frame.maxY - 0.5)
    let area = dropArea.frame.intersection(visible)
    drag.drawerDropArea = dropArea.isHidden || area.isEmpty ? nil : space.convert(area, from: content)
    drag.drawerSlot = laidSlot.map { space.convert($0, from: content) }
    // Only what shows of it (its clip cuts it where the pills' row starts): no drop on a hidden part.
    drag.drawerRect = space.convert(clip.visibleRect, from: clip)
  }

  // MARK: The pointer on it (the page under it gets no moves: `AppState.updateMouseShield`)

  private var panelArea: NSTrackingArea?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let panelArea { removeTrackingArea(panelArea) }
    // Pointer action: none — the page under the drawer gets no hover while the pointer is on it; the title row's hover
    let area = NSTrackingArea(rect: clip.frame, options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways], owner: self)
    addTrackingArea(area)
    panelArea = area
  }

  // Pointer action: none — the page under the drawer gets no hover while the pointer is on it; the title row's hover
  override func mouseEntered(with event: NSEvent) {
    pointerOn(true)
    hoverTitle(at: event)
    hover.sync(at: event.locationInWindow)
  }
  // Pointer action: none — the title row's hover (a folder's ✓ shows on it, as on the column's hovered folder row), and
  // the row under the pointer lit
  override func mouseMoved(with event: NSEvent) {
    hoverTitle(at: event)
    // Each move reads the row under it (`ScrollHover`), the room before a subpage's pill included (`hitTest`, `lineRow`):
    // a row's own enter can't be relied on once its place has changed under the pointer (folding a page's subpages moves
    // the rows after it, and at the bottom edge the drawer's top and every row with it). A move straight onto the row
    // the pointer was last inside, at its old place, brings it no enter, and it stayed unlit, its chevron hidden.
    hover.sync(at: event.locationInWindow)
  }
  // Pointer action: none — the page under the drawer gets no hover while the pointer is on it; the title row's hover
  override func mouseExited(with event: NSEvent) {
    pointerOn(false)
    titleHovered = false
    hover.sync(at: event.locationInWindow)
  }

  /// The pointer is on a folder's title row (its name's line, above the list).
  private func hoverTitle(at event: NSEvent) {
    let point = clip.convert(event.locationInWindow, from: nil)
    titleHovered = shown.title != nil && clip.bounds.contains(point) && point.y < titleHeight
  }
  // Pointer action: none — the arrow over the drawer, not the page's pointer
  override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }

  private func pointerOn(_ on: Bool) {
    guard app.pointerOnStripDrawer != on else { return }
    app.pointerOnStripDrawer = on
    app.updateMouseShield()
  }

  // MARK: The rows scroll under a row held at the list's top or bottom

  /// The list's scroll while a dragged row is held at its top or bottom, as the column's list scrolls under a page held
  /// at its edge, with the column's own zones, wait and speeds (`StripEdgeScroller`): rows past the edge come within
  /// reach.
  private lazy var edgeScroller = StripEdgeScroller(sample: { [weak self] point in self?.edgePart(at: point) },
                                                    scroll: { [weak self] delta in self?.scrollList(by: delta) ?? false },
                                                    changed: { [weak self] scrolling in self?.drag.noteEdgeScroll(scrolling, in: .drawer) })

  /// The drag's pointer (in the drag's space) moved.
  func autoscroll(at point: CGPoint) {
    guard drag.isDragging, window != nil, drag.drawerRect != nil else { return edgeScroller.stop() }
    edgeScroller.update(at: point)
  }

  /// The panel as the column's tracker reads a part of its list, top to bottom: its title row (a folder's name) is the
  /// part's label, the zone that scrolls the rows up, as a section's label is in the column (a page's drawer has no
  /// title row: its top edge is that zone, as a part without a label); its bottom edge scrolls them down. Only with the
  /// pointer over the panel's width.
  private func edgePart(at point: CGPoint) -> (position: CGFloat, part: DragEdgeScroll.Part)? {
    // A visible chooser owns its button and the approach, including where they cover the drawer (2026-12-07).
    guard drag.isDragging, window != nil, let space, drag.pageOffer(at: point) == nil else { return nil }
    // In the drag's own space, where the pointer is (the drawer follows its pill along the strip).
    let panel = space.convert(clip.bounds, from: clip)
    guard point.x > panel.minX, point.x < panel.maxX else { return nil }
    let visible = scroll.contentView.bounds
    let part = DragEdgeScroll.Part(id: 1, top: panel.minY, bottom: panel.maxY, labelHeight: scroll.frame.minY,
                                   canScrollUp: visible.minY > 0.5, canScrollDown: visible.maxY < content.frame.height - 0.5)
    return (point.y, part)
  }

  /// Scrolls the rows by `delta` down the list (the bounds' change tracks the drag again: `hover`).
  private func scrollList(by delta: CGFloat) -> Bool {
    let clipView = scroll.contentView
    let most = max(0, content.frame.height - clipView.bounds.height)
    let y = min(most, max(0, clipView.bounds.minY + delta))
    guard abs(y - clipView.bounds.minY) > 0.01 else { return false }
    clipView.scroll(to: NSPoint(x: clipView.bounds.minX, y: y))
    scroll.reflectScrolledClipView(clipView)
    return true
  }

  /// Off screen (closed): the drag no longer finds it.
  func forget() {
    edgeScroller.stop()
    pointerOn(false)
    titleHovered = false
    for row in rows.values { row.gone() }
    drag.drawerFrames = [:]
    drag.drawerSlot = nil
    drag.drawerRect = nil
  }

  // MARK: The drag (`StripDrag`), from its rows

  /// The press, and the drag's cancels when it began (one canceled since doesn't start another drag: a new press does).
  /// `entry`: what it picks up (the row's page, or a pair's side page by its right half); `activating`: the press that
  /// made the window key.
  private var press: (row: StripDrawerRow, entry: StripRowEntry, start: CGPoint, cancels: Int, activating: Bool)?

  private func point(_ event: NSEvent) -> CGPoint {
    guard let space else { return .zero }
    return space.convert(event.locationInWindow, from: nil)
  }

  /// `side`: the press is on a pair's side half, the half that drags the side page out of its pair.
  func pressDown(_ row: StripDrawerRow, side: BrowserTab? = nil, _ event: NSEvent, activating: Bool = false) {
    let entry = side.map { StripRowEntry(kind: .member($0, subpages: [], group: row.entry.id, sub: false), gapBefore: -1, gapAfter: -1) }
    press = (row, entry ?? row.entry, point(event), drag.cancels, activating)
  }

  /// Returns whether the press is now a drag.
  @discardableResult
  func pressDragged(_ row: StripDrawerRow, _ event: NSEvent) -> Bool {
    guard let press, press.row === row, press.cancels == drag.cancels, let space else { return false }
    let now = point(event)
    if drag.lifted == nil {
      // The column's pickup (`TabRow.mouseDragged`): 10 pt from where it went down, no drag already on. A pair's side
      // half starts none from the press that made the window key (`PairedSideHalf`).
      guard StripPickup.passed(from: press.start, to: now), !app.sidebar.isDragging else { return false }
      if press.activating, press.entry.id != row.entry.id { return false }
    }
    // (Its whole line: its own place takes its depth across the row's width, as the column's own row.)
    let frame = space.convert(CGRect(x: row.frame.minX - row.lead, y: row.frame.minY, width: row.frame.width + row.lead,
                                     height: row.frame.height), from: content)
    drag.app = app
    drag.moved(press.entry, frame: frame, from: .drawer, start: press.start, to: now, app: app)
    return true
  }

  func pressUp(_ row: StripDrawerRow, _ event: NSEvent) -> Bool {
    defer { press = nil }
    guard let press, press.row === row, drag.lifted?.entry.id == press.entry.id else { return false }
    return drag.ended(app: app, at: point(event))
  }
}

/// A page's row in the drawer (the sidebar's, design rule K13): 36 on 40, r10, its favicon (the column's, in the column's icon
/// slot at the pill's padding: 15 in 25 at Default, growing with Text size as the column's, `RowSize`), which a page
/// with subpages turns into the column's caret while the row is hovered (it folds them in place: `StripRowCaret`,
/// 2026-12-08), its title 13, a pin for a pinned page; lit while it's shown,
/// the hover tint hovered, both raised as the list's row is (the emboss and a key's bottom; pressed, flat); a subpage
/// indented one column indent behind the column's dots (`subDots`). A main page with its side page is one row in two
/// halves, as the strip's pill and the column's row show a pair: each half its own page, the side half dragged out of
/// the pair. Hovered, the column row's ✓ at its end (Mark as done, `StripRowDone`; a pair's on the half under the
/// pointer), its hover striking the title through and its subpages' with it; a pinned page's stands just before its
/// pin, which keeps its place at the row's end, as the column's (`PageRowLayout.items(pinned:)`). A click goes to the
/// page (the drawer stays, so several can be opened from it); right-click, its row's menu.
@MainActor
final class StripDrawerRow: NSView, NSTextFieldDelegate {
  private let app: AppState
  private let drag: StripDrag
  weak var owner: StripDrawer?
  var entry: StripRowEntry { didSet { if entry != oldValue { sync() } } }
  private let fill = StillLayer()
  private let emboss = Emboss()
  private let keyEdge = KeyEdge()
  /// A page with subpages' caret in the icon slot, made the first time it shows (`StripRowCaret`).
  private var caret: StripRowCaret?
  /// The icon slot has been laid out before: with no caret made yet, it drew the row's icon, the face a caret made now
  /// turns in from.
  private var slotLaidOut = false
  private let favicon: Favicon
  private let title = Label(labelWithString: "")
  private let pin = StillLayer()
  /// Held lit by a dragged page (`Look.foldTarget`), as the column's held row.
  private let heldEdge = StripHeldOutline()
  /// Held on for a folder (`StripDrag.holdReady`): the new folder's glyph in the favicon's place, as the pill's.
  private let folderGlyph = StillLayer()
  /// A pair: the side page in the same row (two tiles, as `StripPagesList.PageRow` and the column's paired row), the
  /// half in front in its accent at 25 %.
  private var side: BrowserTab?
  private let sideFavicon: Favicon
  private let sideTitle = Label(labelWithString: "")
  private let mainTile = StillLayer()
  private let sideTile = StillLayer()
  private var pressedSide = false
  private var activating = StripActivatingPress()
  private var tracking: NSTrackingArea?
  private var observation: StateObservation?
  /// Short hover-intent wait before flipping the favicon into the fold caret, matching the column (`TabRow`).
  private let caretHoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var lastIconSlot = CGRect.zero
  private var fastClickCaret = false
  private var hovering = false {
    didSet {
      guard hovering != oldValue else { return }
      caretHoverIntent.setHovering(hovering && window != nil && !isHiddenOrHasHiddenAncestor)
      needsLayout = true
    }
  }
  private var pressed = false { didSet { if pressed != oldValue { needsLayout = true } } }
  private var renameField: SidebarNSTextField?
  private var renameText = ""
  /// A subpage's dots, in the slot before the row (the drawer lays them: `StripDrawer.layout`).
  let subDots = StripSubpageDots()
  /// The room before the pill that is the row's too (a subpage's indent, with its dots; 0 for a row at the list's
  /// edge): the row's line runs from there to its pill's end (`StripDrawer.lineRow`).
  var lead: CGFloat = 0
  /// The row's line in its own coordinates: its pill and the room before it.
  private var line: CGRect { CGRect(x: -lead, y: 0, width: bounds.width + lead, height: bounds.height) }
  /// Mark as done: the row's page's ✓ and, a pair's, its side page's, each made the first time it shows.
  private var done: (button: TabActionButton, tip: ToolTip)?
  private var sideDone: (button: TabActionButton, tip: ToolTip)?
  private var hoveringDone = false
  private var hoveringSideDone = false
  /// The pointer is on a pair's side half: that half's ✓ shows, not the main page's (`PairHalfActions`).
  private var hoveringSide = false { didSet { if hoveringSide != oldValue { needsLayout = true } } }
  /// The title struck through: its ✓ hovered, or its parent's (the page would go with it).
  private let strike = Strikethrough()
  private let sideStrike = Strikethrough()
  /// This row set its page's done preview (`TabLiveState.sidebarDonePreview`: its subpages' rows read it).
  private var previewsDone = false

  private struct Look: Equatable {
    var title = ""
    var shown = false
    /// Its pin is drawn: pinned, and Pin not hidden from page rows (`ButtonLayout.BuiltIn.pagePin`). Hidden, a pinned
    /// row draws none and its ✓ keeps the row's end, as the column's row draws none at rest or hovered
    /// (`TabRow.showsPin`; 2026-12-07: the pin stayed, and ✓ stood a box in from the end before it).
    var pinned = false
    var hasSubs = false
    var open = true
    var dropIn = false
    var foldTarget = false
    var renaming = false
    var side: UUID?
    var sideTitle = ""
    var sideLit = false
    /// ✓ may show: not hidden from page rows (`ButtonLayout.BuiltIn.pageDone`), nothing dragged.
    var doneAllowed = true
    /// Its parent's ✓ is hovered (a pinned subpage isn't closed with its page: not struck through).
    var parentDone = false
    var isSub = false
    /// A blank page: it has no favicon of its own, so its caret holds the slot at rest too, as the column's
    /// (`TabRow.layoutSlot`).
    var blank = false
    /// Something is dragged: no caret comes with the pointer then, as no ✓ does.
    var dragging = false
    /// The dots' accent while the row is the shown one: its section's.
    var accent = NSColor.clear
    /// The active row of the list, as the column tells it (`BrowserTab.isActiveInTabList`): the page in the pane that
    /// has the keyboard. The dots are the active row's only then (a Main subpage's stayed in the accent,
    /// with the third dot, while the keyboard was in the Side page).
    var active = false
    /// A pinned page's pin stands after its ✓ (the column's order for a pinned page's row).
    var pinAfterDone = true
  }
  private var look = Look()

  var tab: BrowserTab? { if case .member(let tab, _, _, _) = entry.kind { return tab } else { return nil } }

  /// ✓ shows on the hovered row, as the column's (`TabRow.showsDone`): not while it's renamed; a pair's main page's
  /// only with the pointer on that half.
  private var showsDone: Bool { hovering && look.doneAllowed && !look.renaming && !(side != nil && hoveringSide) }
  private var showsSideDone: Bool { hovering && look.doneAllowed && !look.renaming && side != nil && hoveringSide }

  init(app: AppState, drag: StripDrag, entry: StripRowEntry) {
    self.app = app
    self.drag = drag
    self.entry = entry
    favicon = Favicon(app: app)
    sideFavicon = Favicon(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    fill.cornerRadius = Metrics.tabRowCornerRadius
    fill.cornerCurve = .continuous
    // As the list's row (`TabRow`): the emboss's shadow, the key's side, the fill, the foot, the emboss's light.
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(keyEdge.side)
    layer?.addSublayer(fill)
    layer?.addSublayer(keyEdge.foot)
    layer?.addSublayer(emboss.light)
    layer?.addSublayer(heldEdge.layer)
    for tile in [mainTile, sideTile] {
      tile.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "frame": NSNull()]
      tile.cornerCurve = .continuous
      tile.cornerRadius = Metrics.tabRowCornerRadius - 3
      tile.isHidden = true
      layer?.addSublayer(tile)
    }
    favicon.size = 15
    addSubview(favicon)
    sideFavicon.size = 15
    addSubview(sideFavicon)
    for label in [title, sideTitle] {
      DewType.track(label, 13)
      label.textColor = .labelColor
      label.lineBreakMode = .byTruncatingTail
      addSubview(label)
    }
    layer?.addSublayer(pin)
    layer?.addSublayer(folderGlyph)
    layer?.addSublayer(strike.bar)
    layer?.addSublayer(sideStrike.bar)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    Pointer.button(self) { true }
    DewType.observe(self) { [weak self] in self?.needsLayout = true }
    DewSidebarSpacing.observe(self) { [weak self] in self?.needsLayout = true }
    caretHoverIntent.onChange = { [weak self] _ in self?.needsLayout = true }
    sync()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  /// The press that makes the window key presses the row too, and drags it, as the column's page row; a pair's side
  /// half starts no drag from it (`StripDrawer.pressDragged`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    activating.accepted(event, in: window)
    return true
  }
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, let superview else { return nil }
    let local = convert(point, from: superview)
    if let field = renameField, field.frame.contains(local) { return field }
    // Its ✓ is its own button; the rest of the row is the row's.
    for button in [done?.button, sideDone?.button] {
      if let button, !button.isHidden, button.frame.contains(local) { return button }
    }
    // So is its caret, while it holds the icon slot (not while it's turning away).
    if let button = caret?.button, !button.isHidden, button.isEnabled, button.frame.contains(local) { return button }
    return line.contains(local) ? self : nil
  }

  private func sync() {
    observation?.cancel()
    ViewAnchors.anchor(self, "strip.pill.\(entry.id.uuidString)")
    observation = StateObservation(value: { [weak self] in self?.readLook() ?? Look() }, changed: { [weak self] _ in
      guard let self else { return }
      self.apply(self.readLook())
    })
    apply(readLook())
  }

  private func readLook() -> Look {
    var l = Look()
    guard let tab else { return l }
    let ws = tab.workspace
    l.title = tab.titleForTabRow
    l.shown = ws?.primaryTab === tab || ws?.secondaryTab === tab
    if case .member(_, let subs, _, _) = entry.kind { l.hasSubs = !subs.isEmpty }
    l.open = !tab.collapseChildren
    if let held = drag.heldPage, held === tab { l.foldTarget = true }
    l.renaming = app.sidebar.renamingTabID == tab.id
    // Its side page, as the column's paired row has it in the same row.
    if !tab.displayInSideView, let side = ws?.attachedSide(of: tab) {
      l.side = side.id
      l.sideTitle = side.titleForTabRow
      l.shown = l.shown || ws?.secondaryTab === side
      l.sideLit = ws?.secondaryTab === side && app.splitScreenShowsSideTab && ws?.liveState.focusedOn == .secondary
    }
    let layout = PageRowLayout(app.preferences.buttonLayout)
    l.pinned = tab.pinned && layout.shows(.pagePin)
    l.dragging = drag.isDragging || app.sidebar.isDragging
    l.doneAllowed = layout.shows(.pageDone) && !l.dragging
    l.blank = tab.urlString == "about:blank"
    // The buttons' order as the person set it, a pinned page's pin after its ✓ (`PageRowLayout.items(pinned:)`).
    let order = layout.items(pinned: true)
    if let pin = order.firstIndex(of: .builtIn(.pagePin)), let done = order.firstIndex(of: .builtIn(.pageDone)) { l.pinAfterDone = pin > done }
    l.active = tab.isActiveInTabList(favoriteOpen: app.activeFavorite != nil)
    l.parentDone = tab.parent?.liveState.sidebarDonePreview == true && !tab.pinned
    if case .member(_, _, _, true) = entry.kind { l.isSub = true }
    l.accent = tab.displayInSideView ? app.palette.accentAlt : app.palette.accent
    return l
  }

  private func apply(_ new: Look) {
    guard new != look else { return }
    let renamingChanged = new.renaming != look.renaming
    look = new
    side = new.side == nil ? nil : tab.flatMap { $0.workspace?.attachedSide(of: $0) }
    title.stringValue = new.title
    sideTitle.stringValue = new.sideTitle
    sideFavicon.tab = side
    setAccessibilityLabel(side == nil ? new.title : "\(new.title) and \(new.sideTitle)")
    setAccessibilitySelected(new.shown)
    if renamingChanged { syncRename() }
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  private func toggleCollapse() {
    guard let tab else { return }
    withAppAnimation(.fastSnap) { app.actions.toggleCollapse(tab) }
  }

  /// The caret, made the first time it shows: a click folds the page's subpages into it or shows them again, by the
  /// column's own action (`BrowserActions.toggleCollapse`: folded over the page shown, its parent is shown), the rows
  /// moving as the drawer's do.
  private func makeCaret() -> StripRowCaret {
    if let caret { return caret }
    let made = StripRowCaret(iconDrawn: slotLaidOut) { [weak self] in
      self?.toggleCollapse()
    }
    // Under the ✓ and the rename's field, over the favicon.
    addSubview(made.button, positioned: .above, relativeTo: favicon)
    ViewAnchors.tag(made.button, "strip.row.caret.\(entry.id.uuidString)")
    caret = made
    return made
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fill.frame = bounds
    let color: NSColor = look.shown ? StripColors.selected(app) : hovering ? StripColors.hover(app) : .clear
    fill.backgroundColor = color.cgColor(in: appearance)
    let raised = (look.shown || hovering) && !pressed && !look.dropIn && !look.foldTarget
    let dark = ColorMath.isDark(appearance)
    keyEdge.update(rect: bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: dark, isOn: raised, scale: scale, darkFoot: true)
    emboss.update(rect: bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: dark, isOn: raised, scale: scale)
    heldEdge.update(look.dropIn || look.foldTarget, in: bounds, accent: app.palette.accent, appearance: appearance)
    // A pair's two tiles: the main page's from the row's start to its middle, the side page's from there to its end.
    let paired = side != nil
    let mid = (bounds.width / 2).rounded()
    mainTile.isHidden = !paired
    sideTile.isHidden = !paired
    if paired {
      let inset: CGFloat = 3, gap: CGFloat = 4
      mainTile.frame = CGRect(x: inset, y: inset, width: max(0, mid - gap / 2 - inset), height: bounds.height - 2 * inset)
      sideTile.frame = CGRect(x: mid + gap / 2, y: inset, width: max(0, bounds.width - inset - mid - gap / 2), height: bounds.height - 2 * inset)
      let faint = NSColor.labelColor.opacity(0.06)
      mainTile.backgroundColor = (look.shown && !look.sideLit ? app.palette.accent.opacity(0.25) : faint).cgColor(in: appearance)
      sideTile.backgroundColor = (look.shown && look.sideLit ? app.palette.accentAlt.opacity(0.25) : faint).cgColor(in: appearance)
    }
    CATransaction.commit()
    // The icon slot starts at the pill's padding on every row, as the column's row's (a row that wasn't a
    // subpage's began a caret's room further in, its chevron standing there beside the favicon at all times).
    // The column's icon slot and favicon at this Text size (`RowSize`), so the favicon stays centered over a subpage's
    // dots, a column icon slot wide, and a subpage's a column indent in, at every size (fixed at 25 and 15,
    // the dots stood 1 pt off the favicon at Largest).
    let iconSlot = CGRect(x: Metrics.tabPadding, y: 0, width: RowSize.iconSlot, height: bounds.height)
    let caretBox = CGRect(x: iconSlot.minX, y: RowSize.pillPadding, width: iconSlot.width, height: bounds.height - 2 * RowSize.pillPadding)
    lastIconSlot = caretBox
    let iconSide = RowSize.favicon
    favicon.tab = tab
    favicon.size = iconSide
    sideFavicon.size = iconSide
    favicon.frame = CGRect(x: iconSlot.midX - iconSide / 2, y: ((bounds.height - iconSide) / 2).rounded(), width: iconSide, height: iconSide)
    // A page with subpages: the column's caret in the favicon's place only after the row's hover dwell settles (or on
    // a blank page, which has no favicon of its own), in the slot's box inside the pill's padding (`TabRow.layoutSlot`).
    // Not while the row is renamed, held on for a folder (the folder's glyph has the slot) or anything is dragged.
    let caretHovered = hovering && caretHoverIntent.isActive
    let showsCaret = look.hasSubs && (caretHovered || look.blank) && !look.renaming && !look.foldTarget && !look.dragging
    var caretHolds = false
    if showsCaret || caret != nil {
      caretHolds = makeCaret().show(showsCaret, open: look.open, in: caretBox, over: favicon) { [weak self] in self?.needsLayout = true }
    }
    slotLaidOut = true
    favicon.isHidden = look.foldTarget || caretHolds
    folderGlyph.isHidden = !look.foldTarget
    if look.foldTarget {
      StripPillSymbols.show(PageFolder.defaultSymbol, size: 13, weight: .medium, color: app.palette.accent,
                            in: CGRect(x: iconSlot.midX - 8, y: ((bounds.height - 16) / 2).rounded(), width: 16, height: 16),
                            layer: folderGlyph, appearance: appearance, scale: scale)
    }
    // ✓ at the row's end while it's hovered, in the pill's padding as the column's (`StripRowDone.box`); a pair's two,
    // each at its half's end.
    let doneWidth = paired ? TabRow.pairButtonWidth("checkmark") : RowSize.iconSlot
    // A pinned page's pin keeps its place at the end as ✓ shows, ✓ in its box just before it, as the column's pinned
    // row (`PageRowLayout.items(pinned:)`; 2026-12-07: ✓ took the end and moved the pin in). The pin's own box is a
    // ✓'s, round where the pin is drawn.
    let pinEnd = (paired ? mid - 2 : bounds.width) - 8
    let pinWidth = look.pinned ? StripPill.symbolWidth("dew.pin.fill", size: 10, weight: .regular, appearance: appearance, scale: scale) : 0
    let pinLast = look.pinned && look.pinAfterDone
    let doneEnd = pinLast ? pinEnd - pinWidth / 2 - doneWidth / 2 : paired ? mid - PairTile.gap : bounds.width - Metrics.tabPadding
    let doneBox = StripRowDone.box(in: bounds, end: doneEnd, width: doneWidth)
    let sideDoneBox = StripRowDone.box(in: bounds, end: bounds.width - Metrics.tabPadding, width: doneWidth)
    let (showsDone, showsSideDone) = (self.showsDone, self.showsSideDone)
    layoutDone(showsDone, box: doneBox, side: false)
    layoutDone(showsSideDone, box: sideDoneBox, side: true)
    var trailing = showsDone && !pinLast ? doneBox.minX - 2 : pinEnd
    pin.isHidden = !look.pinned
    if look.pinned {
      StripPillSymbols.show("dew.pin.fill", size: 10, weight: .regular, color: .secondaryLabelColor,
                            in: CGRect(x: trailing - pinWidth, y: 0, width: pinWidth, height: bounds.height), layer: pin,
                            appearance: appearance, scale: scale)
      trailing -= pinWidth + 6
    }
    if showsDone, pinLast { trailing = doneBox.minX - 2 }
    let x = iconSlot.maxX + 6
    let h = ceil(title.intrinsicContentSize.height)
    title.isHidden = look.renaming
    title.frame = CGRect(x: x - 2, y: ((bounds.height - h) / 2).rounded(), width: max(0, trailing - x) + 4, height: h)
    renameField?.frame = CGRect(x: x - 2, y: ((bounds.height - 16) / 2).rounded(), width: max(0, trailing - x) + 4, height: 16)
    sideFavicon.isHidden = !paired
    sideTitle.isHidden = !paired
    if paired {
      sideFavicon.frame = CGRect(x: mid + 2 + 8, y: ((bounds.height - iconSide) / 2).rounded(), width: iconSide, height: iconSide)
      let sx = sideFavicon.frame.maxX + 6
      sideTitle.frame = CGRect(x: sx - 2, y: ((bounds.height - h) / 2).rounded(),
                               width: max(0, (showsSideDone ? sideDoneBox.minX - 2 : bounds.width - 8) - sx) + 4, height: h)
    }
    // Struck through: its ✓ hovered, or its parent's (`TabRow.titleStruck`); never while it's renamed.
    title.wantsLayer = true
    strike.update(((hoveringDone && showsDone) || look.parentDone) && !look.renaming, over: title, color: .secondaryLabelColor,
                  appearance: appearance, textWidth: min(title.frame.width, ceil(title.intrinsicContentSize.width)))
    if paired {
      sideTitle.wantsLayer = true
      sideStrike.update(hoveringSideDone && showsSideDone, over: sideTitle, color: .secondaryLabelColor, appearance: appearance,
                        textWidth: min(sideTitle.frame.width, ceil(sideTitle.intrinsicContentSize.width)))
    } else {
      sideStrike.bar.bounds.size.width = 0
    }
    subDots.show(active: look.active, hovered: hovering, accent: look.accent)
  }

  /// Where the pin is drawn, in the window (the strip's E2E); nil with none.
  var pinFrameForTesting: NSRect? { pin.isHidden ? nil : convert(pin.frame, to: nil) }
  /// The fold chevron as it's drawn, in the window (the strip's E2E): its glyph, where it stands, and whether it's turned
  /// down (its subpages show); nil while none is drawn.
  var chevronForTesting: (symbol: String, frame: NSRect, open: Bool)? {
    guard let caret, caret.holdsSlot else { return nil }
    return (caret.button.shownSymbol, caret.button.convert(caret.button.bounds, to: nil), caret.open ?? look.open)
  }
  /// Where the favicon is drawn, in the window (the strip's E2E); nil while it isn't.
  var faviconFrameForTesting: NSRect? { favicon.isHidden ? nil : convert(favicon.frame, to: nil) }
  /// The caret has been made (the strip's E2E: it's made the first time it shows).
  var caretMadeForTesting: Bool { caret != nil }
  /// The icon slot's two faces as they're drawn this frame, in the window (the strip's E2E: a face mid-turn is drawn
  /// narrower than its box, about the same middle; read its x and width); nil for a face that isn't drawn (hidden, or
  /// made in a layout that hasn't reached the screen yet).
  var slotFacesForTesting: (favicon: NSRect?, caret: NSRect?) {
    func drawn(_ view: NSView?) -> NSRect? {
      guard let view, !view.isHidden, let layer = view.layer?.presentation() else { return nil }
      return convert(layer.frame, to: nil)
    }
    return (drawn(favicon), drawn(caret?.button))
  }

  // MARK: Mark as done (the column row's ✓: `StripRowDone`)

  /// A ✓ in its box, made the first time it shows.
  private func layoutDone(_ shows: Bool, box: CGRect, side sidePage: Bool) {
    guard shows || (sidePage ? sideDone : done) != nil else { return }
    let made = (sidePage ? sideDone : done) ?? {
      let made = StripRowDone.page(app: app, page: { [weak self] in sidePage ? self?.side : self?.tab },
                                   onHover: { [weak self] on in self?.setHoveringDone(on, side: sidePage) })
      made.button.isHidden = true
      addSubview(made.button)
      let name = sidePage ? "sideDone" : "done"
      ViewAnchors.tag(made.button, "strip.row.\(name).\(entry.id.uuidString)")
      if sidePage { sideDone = made } else { done = made }
      return made
    }()
    made.button.frame = box
    StripRowDone.set(made.button, shown: shows)
  }

  /// A ✓ hovered, or no longer: the title strikes through, and, the row's own page's, its subpages' with it (their rows
  /// read the page's preview, as the column's do: `TabRow.setHoveringDone`).
  private func setHoveringDone(_ on: Bool, side sidePage: Bool) {
    if sidePage { hoveringSideDone = on } else { hoveringDone = on }
    if !sidePage { previewDone(on && showsDone) }
    needsLayout = true
  }

  private func previewDone(_ on: Bool) {
    guard on != previewsDone, let tab else { return }
    previewsDone = on
    if tab.liveState.sidebarDonePreview != on { tab.liveState.sidebarDonePreview = on }
  }

  /// Out of the drawer (its page went, or the drawer closed): no preview or tooltip of its ✓ is left behind.
  func gone() {
    previewDone(false)
    hoveringDone = false
    hoveringSideDone = false
    fastClickCaret = false
    caretHoverIntent.reset()
    done?.tip.dismiss()
    sideDone?.tip.dismiss()
    caret?.stop()
  }

  /// Which half of a pair the pointer is on now.
  private func readHalf() {
    guard side != nil, let window else { hoveringSide = false; return }
    hoveringSide = convert(window.mouseLocationOutsideOfEventStream, from: nil).x > bounds.midX
  }

  // MARK: Rename (Return or a click away renames, Esc cancels)

  private func syncRename() {
    guard look.renaming, window != nil, let tab else {
      if let field = renameField {
        RenameFocus.release(field)
        field.removeFromSuperview()
      }
      renameField = nil
      return
    }
    guard renameField == nil else { return }
    RenameFocus.dropLeftoverEditor(in: window)
    RenameFocus.session &+= 1
    let focusesNow = RenameFocus.focusesNow(self)
    let field = SidebarNSTextField(fieldSize: 13, autoFocus: !focusesNow, accent: app.palette.accent)
    field.endsOnClickAway = true
    field.drawsBackground = false
    field.isBezeled = false
    field.isBordered = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.cell?.isScrollable = true
    renameText = tab.overriddenTitle ?? tab.titleForTabRow
    field.stringValue = renameText
    field.delegate = self
    addSubview(field)
    renameField = field
    needsLayout = true
    if focusesNow { RenameFocus.focusNow(field) }
  }

  private func commitRename(_ text: String) {
    RenameFocus.session &+= 1
    if let tab { app.actions.renameTab(tab, as: text.trimmingCharacters(in: .whitespaces)) }
    let app = self.app
    DispatchQueue.main.async { app.sidebar.renamingTabID = nil }
  }

  func controlTextDidChange(_ notification: Notification) {
    renameText = (notification.object as? NSTextField)?.stringValue ?? renameText
  }

  func controlTextDidEndEditing(_ notification: Notification) {
    guard look.renaming, let field = notification.object as? NSTextField, field === renameField else { return }
    let text = renameText, session = RenameFocus.session
    RenameFocus.endUnlessRefocused(field) { [weak self] in
      guard let self, RenameFocus.session == session, self.look.renaming else { return }
      self.commitRename(text)
    }
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      commitRename(renameText)
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      RenameFocus.session &+= 1
      let app = self.app
      DispatchQueue.main.async { app.sidebar.renamingTabID = nil }
      return true
    default:
      return false
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      caretHoverIntent.reset()
      fastClickCaret = false
    } else {
      caretHoverIntent.setHovering(hovering && !isHiddenOrHasHiddenAncestor)
    }
    syncRename()
  }

  override func viewDidHide() {
    super.viewDidHide()
    caretHoverIntent.reset()
    fastClickCaret = false
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    caretHoverIntent.setHovering(hovering && window != nil && !isHiddenOrHasHiddenAncestor)
  }

  // MARK: Pointer

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look, and which half of a pair the pointer is on (each half's own ✓)
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// Lit from the drawer's hit test (`StripDrawer.hover`).
  func setHover(_ on: Bool) {
    hovering = on
    readHalf()
  }

  // Pointer action: none — the hover look (only if the pointer really is on it: an enter can come late, after a scroll).
  // In the drawer, the drawer reads it from the pointer for every row (`StripDrawer.syncHover`); else the row its own.
  override func mouseEntered(with event: NSEvent) {
    if let owner { owner.syncHover() } else { hovering = StripPointer.isOver(self, hit: StripPointer.hit(in: window)) }
    readHalf()
  }
  // Pointer action: none — which half of a pair the pointer is on (each half shows its own ✓)
  override func mouseMoved(with event: NSEvent) { readHalf() }
  // Pointer action: none — the hover look (off its pill it may still be on its line, before the pill: `lead`, whose hit
  // test is the row's)
  override func mouseExited(with event: NSEvent) {
    if let owner { owner.syncHover() } else { hovering = lead > 0 && StripPointer.isOver(self, hit: StripPointer.hit(in: window)) }
  }

  // Pointer action: strip-drawer-row, strip-pill-drag
  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if hovering, look.hasSubs, !look.renaming, !look.foldTarget, !look.dragging, lastIconSlot.contains(point) {
      caretHoverIntent.activateNow()
      layoutSubtreeIfNeeded()
      fastClickCaret = true
      pressed = false
      return
    }
    fastClickCaret = false
    pressed = true
    activating.down(event)
    // A pair's right half is its side page's: a click goes to it, a drag takes it out of the pair.
    pressedSide = side != nil && point.x > bounds.midX
    owner?.pressDown(self, side: pressedSide ? side : nil, event, activating: activating.isActivating)
  }

  // Pointer action: strip-pill-drag
  override func mouseDragged(with event: NSEvent) {
    guard !fastClickCaret, !look.renaming else { return }
    if owner?.pressDragged(self, event) == true { pressed = false }
  }

  // Pointer action: strip-drawer-row
  override func mouseUp(with event: NSEvent) {
    if fastClickCaret {
      fastClickCaret = false
      let point = convert(event.locationInWindow, from: nil)
      if lastIconSlot.contains(point) { toggleCollapse() }
      return
    }
    let wasPressed = pressed
    pressed = false
    if owner?.pressUp(self, event) == true { return }
    let point = convert(event.locationInWindow, from: nil)
    guard wasPressed, line.contains(point), let tab else { return }
    app.actions.goToTab(pressedSide ? side ?? tab : tab)
  }

  override func accessibilityPerformPress() -> Bool {
    if let tab { app.actions.goToTab(tab) }
    return true
  }

  // Pointer action: strip-pill-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    tab.map { Menus.menu(TabRowMenu.items(for: $0, app: app)) }
  }
}
