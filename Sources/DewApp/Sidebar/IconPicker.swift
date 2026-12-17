import AppKit
import DewCore
import UniformTypeIdentifiers

/// The emoji and icon picker (`FolderIconPicker` and `WorkspaceIconEditor`): tabs (Emojis, Icons; headline medium, the
/// accent on the accent at 10 % for the one shown), Default for a folder, a search field (on the background a step
/// lighter, r5), and the grid: 33 pt columns, seven across, each cell 35 pt (the emoji at title size, the symbol at
/// title 2), the accent at 20 % hovered and 50 % for the picked one (r8). The workspace's picker heads its emoji groups
/// with their names.
///
/// The workspace's Custom tab: a big drop area (the accent at 10 %, r8: photo.badge.plus.fill at 55 pt over "Drop an
/// image here or click to upload from files", callout, the accent) that takes a dropped image or opens one from files,
/// and 10 pt under it a rounded field for a link to a website (its icon) or an image.
///
/// The workspace editor's tab highlight slides to the picked tab on an interactive spring; the folder's moves at once.
@MainActor
final class IconPicker: NSView, NSTextFieldDelegate {
  private let app: AppState
  private let selected: () -> String?
  private let onPick: (String?) -> Void
  private let sections: Bool
  private let hasDefault: Bool
  private var tab = 0
  private var query = ""
  private var tabButtons: [TabButton] = []
  /// The shown tab's fill (the accent at 10 %, r5), one layer under the tabs so it can slide between them.
  private let tabHighlight = StillLayer()
  /// The tab the highlight was last laid out on (its slide runs when it changes).
  private var laidOutTab: Int?
  private let defaultButton = NSButton()
  private let searchBox = StillLayer()
  private let glass = StillLayer()
  private let field = NSTextField()
  private let scroll = NSScrollView()
  /// The workspace editor's grid tabs fade out under the search from macOS 26 (`SoftTopScrollEdge`); the folders'
  /// picker (`FolderIconPicker`, no sections) has none.
  private var topEdge: SoftTopScrollEdge?
  /// The `workspaceSettings.iconPicker` frame runs from the tabs' top, 12 pt in at each side, down to the editor's
  /// bottom (no padding under its scroll view). Tagging the whole view put the frame 12 pt higher, and the suite's
  /// click for the search field (52 pt under the frame's top) landed above the field.
  private let e2eArea = E2EArea()
  private let grid: Grid
  let width: CGFloat
  /// The popover picker's height (`FolderIconPicker`, no sections): its 12 pt padding, the 28 pt tabs, 8, the search
  /// row (the field's own line, 6 pt over and under it), 8, the 260 pt scroll view, 12. The search row was taken as
  /// 30 pt and the popover came out 2 pt too tall, its grid 262 pt (measured 20 Nov: the shelf icon popover
  /// 270×369 against the reference's 270×367; the search box is 28 pt in both, y 48-76).
  var popoverHeight: CGFloat { 12 + 28 + 8 + (field.intrinsicContentSize.height + 12) + 8 + 260 + 12 }
  /// The Custom tab's (`storeIcon(from:)`, and a pasted link: an image, or the site's icon).
  var customImage: ((URL) -> Void)?
  var customLink: ((URL) -> Void)?
  private lazy var drop = IconCustomDrop(app: app) { [weak self] url in self?.customImage?(url) }
  private let link = NSTextField()
  /// The workspace picker's ⓧ after what's typed (it clears the search); made the first time there's something typed.
  private var clear: ClearButton?
  private var observation: StateObservation?

  /// The accent, the background and the picked value, kept from their observation: `layout()` and the grid's `draw`
  /// read only these.
  private struct Shown: Equatable {
    var accent = NSColor.clear
    var background = NSColor.clear
    var selected: String?
  }
  private var shown = Shown()

  private func readShown() -> Shown {
    Shown(accent: app.palette.accent, background: app.palette.background, selected: selected())
  }

  init(app: AppState, sections: Bool, hasDefault: Bool, width: CGFloat, selected: @escaping () -> String?, onPick: @escaping (String?) -> Void) {
    self.app = app
    self.selected = selected
    self.onPick = onPick
    self.sections = sections
    self.hasDefault = hasDefault
    self.width = width
    grid = Grid(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    tabHighlight.cornerRadius = 5
    tabHighlight.cornerCurve = .continuous
    tabHighlight.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.insertSublayer(tabHighlight, at: 0)
    for (i, title) in (sections ? ["Emojis", "Icons", "Custom"] : ["Emojis", "Icons"]).enumerated() {
      let button = TabButton(title: title)
      button.action = { [weak self] in self?.select(tab: i) }
      addSubview(button)
      ViewAnchors.tag(button, "iconPicker.tab.\(title)")
      tabButtons.append(button)
    }
    defaultButton.isBordered = false
    defaultButton.attributedTitle = NSAttributedString(string: "Default", attributes: [.font: DewType.font(13), .foregroundColor: NSColor.secondaryLabelColor])
    defaultButton.target = self
    defaultButton.action = #selector(pickDefault)
    defaultButton.isHidden = !hasDefault
    addSubview(defaultButton)
    // `.dewPlain`: the pointing hand.
    Pointer.button(defaultButton) { [weak self] in self?.defaultButton.isEnabled ?? false }
    searchBox.cornerRadius = 5
    searchBox.cornerCurve = .continuous
    layer?.addSublayer(searchBox)
    layer?.addSublayer(glass)
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    DewType.track(field, 13)
    field.delegate = self
    addSubview(field)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.documentView = grid
    addSubview(scroll)
    if sections { topEdge = SoftTopScrollEdge(scroll) }
    grid.pick = { [weak self] value in self?.onPick(value) }
    // `.e2eFrame("workspaceSettings.iconPicker")` on the workspace's editor.
    if sections {
      addSubview(e2eArea, positioned: .below, relativeTo: nil)
      ViewAnchors.tag(e2eArea, "workspaceSettings.iconPicker")
    }
    apply(readShown())
    observation = StateObservation(value: { [weak self] in self?.readShown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.apply(self.readShown())
    })
    reload()
  }

  private func apply(_ new: Shown) {
    shown = new
    grid.show(accent: new.accent, selected: new.selected)
    needsLayout = true
  }

  /// ⓧ: the search empties (`query = ""`).
  private func clearSearch() {
    field.stringValue = ""
    query = ""
    reload()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Fading out after its overlay went (`WorkspaceSettings`'s swap): it takes no clicks and is gone to accessibility
  /// while it fades.
  var leaving = false

  override func hitTest(_ point: NSPoint) -> NSView? { leaving ? nil : super.hitTest(point) }
  override func accessibilityChildren() -> [Any]? { leaving ? [] : super.accessibilityChildren() }

  @objc private func pickDefault() { onPick(nil) }

  /// Return in the link field: an http(s) link to an image is the icon; any other page's site gives its icon.
  @objc private func submitLink() {
    guard let url = URL(string: link.stringValue), url.scheme?.hasPrefix("http") == true else { return }
    customLink?(url)
  }

  private func select(tab: Int) {
    self.tab = tab
    reload()
  }

  func controlTextDidChange(_ notification: Notification) {
    query = field.stringValue
    reload()
  }

  private func reload() {
    if sections, !query.isEmpty, clear == nil {
      let button = ClearButton()
      button.action = { [weak self] in self?.clearSearch() }
      addSubview(button)
      clear = button
    }
    clear?.isHidden = query.isEmpty
    field.placeholderString = tab == 0 ? "Search emojis by keyword" : "Search icons"
    if tab == 0 {
      grid.sections = sections ? EmojiCatalog.sections(matching: query).map { ($0.title, $0.items) } : [(nil, EmojiCatalog.uniqueItems(matching: query))]
      grid.isEmoji = true
    } else {
      grid.sections = [(sections ? "Icons" : nil, SymbolCatalog.symbols(matching: query))]
      grid.isEmoji = false
    }
    grid.needsLayout = true
    grid.needsDisplay = true
    needsLayout = true
  }

  /// The room the editor gives a scroll bar beside its content: the legacy scroller's width when the Mac shows scroll
  /// bars always (no trackpad, or the setting), else nothing (the overlay scroller lies over the content).
  static var legacyScrollerWidth: CGFloat {
    NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
  }

  /// The grid's rows fit under the search without scrolling (no legacy scroll bar then): a grid tab with legacy scrollers.
  private func fitsWithoutScroller(tabHeight: CGFloat) -> Bool {
    guard tab < 2, Self.legacyScrollerWidth > 0 else { return false }
    let fieldBox = field.intrinsicContentSize.height + 12
    let room = bounds.height - (12 + tabHeight + 8 + fieldBox + 8)
    return grid.contentHeight <= room
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let accent = shown.accent
    var y: CGFloat = 12
    let tabHeight: CGFloat = sections ? 30 : 28
    // The workspace editor: its column is as wide as its widest piece, the scroll view, which is the 280 pt grid plus a
    // legacy scroll bar only while the grid overflows it. Short results (a search) leave no bar, and the column, 280
    // wide, is centered in the editor: tabs, search and grid 8 pt in from each side (measured 20 Nov: with the
    // bar's room kept, "cat"'s tabs, field and results sat 8 px left).
    // The Custom tab has no scroll view, so there the column is the overlay's 280 pt, centered, whatever the scroll
    // bars.
    let side = 12 + (sections && (tab == 2 || fitsWithoutScroller(tabHeight: tabHeight)) ? Self.legacyScrollerWidth / 2 : 0)
    e2eArea.frame = CGRect(x: side, y: y, width: max(0, bounds.width - 2 * side), height: max(0, bounds.height - y))
    // "Default" is its words' own width and 8 pt either side. The borderless button's intrinsic width has its bezel's
    // room on top, 4 pt here, so the tabs came out 2 pt narrower each and "Icons" and "Default" sat 2-3 pt left.
    let defaultWidth = hasDefault ? defaultButton.attributedTitle.size().width : 0
    let tabsWidth = bounds.width - 2 * side - (hasDefault ? defaultWidth + 16 : 0)
    let tabWidth = tabsWidth / CGFloat(tabButtons.count)
    for (i, button) in tabButtons.enumerated() {
      button.frame = CGRect(x: side + CGFloat(i) * tabWidth, y: y, width: tabWidth, height: tabHeight)
      button.show(selected: i == tab, accent: accent, appearance: appearance)
    }
    tabHighlight.backgroundColor = accent.opacity(0.1).cgColor(in: appearance)
    if tabButtons.indices.contains(tab) {
      let slides = sections && laidOutTab != nil && laidOutTab != tab
      LayerMotion.set(tabHighlight, frame: tabButtons[tab].frame, animation: slides ? AnimationPolicy.app(.interactiveSpring()) : nil)
    }
    laidOutTab = tab
    if hasDefault {
      // The button centers its words: its frame reaches past them by half its bezel's room on each side.
      let ds = defaultButton.intrinsicContentSize
      let wordsEnd = bounds.width - side - 8
      defaultButton.frame = CGRect(x: wordsEnd - defaultWidth - (ds.width - defaultWidth) / 2, y: y + (tabHeight - ds.height) / 2,
                                   width: ds.width, height: ds.height)
    }
    y += tabHeight + 8
    let showsGrid = tab < 2
    for view in [field, scroll] as [NSView] { view.isHidden = !showsGrid }
    clear?.isHidden = !showsGrid || query.isEmpty
    searchBox.isHidden = !showsGrid
    glass.isHidden = !showsGrid
    if !showsGrid {
      // `customTab`: the drop area over the link field, 10 pt apart.
      if drop.superview == nil {
        addSubview(drop)
        link.bezelStyle = .roundedBezel
        link.isBezeled = true
        DewType.track(link, 13)
        link.placeholderString = "Paste link to a website or image"
        link.target = self
        link.action = #selector(submitLink)
        addSubview(link)
      }
      drop.isHidden = false
      drop.accent = shown.accent
      link.isHidden = false
      // The field ends at the editor's bottom, as the grid tabs' scroll view does (the drop area takes the rest). Held
      // 12 pt up, the drop area came out 12 pt short with a double gap under the field.
      let lh = link.intrinsicContentSize.height
      link.frame = CGRect(x: side, y: bounds.height - lh, width: bounds.width - 2 * side, height: lh)
      drop.frame = CGRect(x: side, y: y, width: bounds.width - 2 * side, height: max(0, link.frame.minY - 10 - y))
      return
    }
    drop.isHidden = true
    link.isHidden = true
    let fh = field.intrinsicContentSize.height
    let box = CGRect(x: side, y: y, width: bounds.width - 2 * side, height: fh + 12)
    searchBox.frame = box
    searchBox.backgroundColor = shown.background.highlighted(.low).cgColor(in: appearance)
    if let image = SymbolImages.image("magnifyingglass", pointSize: 12, color: .secondaryLabelColor, appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      image.apply(to: glass)
      glass.frame = CGRect(x: box.minX + 6, y: box.midY - image.size.height / 2, width: image.size.width, height: image.size.height)
    }
    // The ⓧ at the box's end (5 pt after the field), while there's something typed.
    var fieldEnd = box.maxX - 6
    if let clear, !clear.isHidden {
      let side = clear.side
      clear.frame = CGRect(x: box.maxX - 6 - side, y: box.midY - side / 2, width: side, height: side)
      fieldEnd = clear.frame.minX - 5
    }
    field.frame = CGRect(x: glass.frame.maxX + 5 - 2, y: box.minY + 6, width: max(0, fieldEnd - glass.frame.maxX - 5 + 2), height: fh)
    y = box.maxY + 8
    if sections {
      // The workspace editor: the grid's scroll view across the editor, the grid 280 pt wide, legacy scroll bars beside
      // the grid (the editor is that much wider: `IconPicker.legacyScrollerWidth`), the columns centered in the 280 pt
      // and the sections' headers at its leading edge (measured 19 Nov: the grid and headers sat 8 and 30 px right
      // on a Mac without a trackpad).
      let width = bounds.width - 2 * side
      // Down to the editor's bottom, no room under the scroll view (stopped 12 pt short, it cut the next section's
      // header).
      scroll.frame = CGRect(x: side, y: y, width: width, height: max(0, bounds.height - y))
      // The grid stays 280 (`.frame(width: 280)`), whether or not the bar is there.
      grid.contentWidth = bounds.width - 24 - Self.legacyScrollerWidth
      // Where the columns sit against this layout (the reference's cell frames read on screen): 0.75 pt left of
      // the grid's center, and with a legacy scroll bar 7 pt left of the section's center, not half the bar (8.5). The
      // reference's first cell: 45.75 pt into the popover on a test Mac (macOS 27, overlay scrollers, 2x), unshifted
      // 46.5; 38.75 on a second test Mac (macOS 26, legacy scrollers, 1x), unshifted 38.0. The picture isn't snapped
      // there either (`glyphLayers`).
      grid.columnShift = -0.75 + (side == 12 && Self.legacyScrollerWidth > 0 ? 1.5 : 0)
      grid.frame = CGRect(x: 0, y: 0, width: grid.contentWidth, height: max(grid.contentHeight, scroll.bounds.height))
    } else {
      scroll.frame = CGRect(x: (bounds.width - grid.columnsWidth) / 2, y: y, width: grid.columnsWidth + 15, height: max(0, bounds.height - y - 12))
      grid.frame = CGRect(x: 0, y: 0, width: grid.columnsWidth, height: max(grid.contentHeight, scroll.bounds.height))
    }
    topEdge?.update()
  }

  /// An empty rect that carries a tag and never takes the pointer.
  private final class E2EArea: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  /// The search's ⓧ (`xmark.circle.fill`, secondary, at the field's size; `.dewPlain`: the pointing hand).
  final class ClearButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    private let glyph = StillLayer()
    /// The glyph's box (13 pt text's line).
    let side: CGFloat = 16
    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      glyph.actions = ["contents": NSNull(), "frame": NSNull()]
      layer?.addSublayer(glyph)
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityLabel("Clear")
      Pointer.button(self)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func layout() {
      super.layout()
      if let image = SymbolImages.image("xmark.circle.fill", pointSize: 13, color: .secondaryLabelColor, appearance: effectiveAppearance,
                                       scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: glyph)
        glyph.frame = CGRect(x: (bounds.width - image.size.width) / 2, y: (bounds.height - image.size.height) / 2,
                             width: image.size.width, height: image.size.height)
      }
    }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() } }
    override func accessibilityPerformPress() -> Bool { action?(); return true }
  }

  /// A tab: its title, the accent on the accent at 10 % (r5) while shown.
  final class TabButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    private let label = Label(labelWithString: "")
    init(title: String) {
      super.init(frame: .zero)
      wantsLayer = true
      label.stringValue = title
      DewType.track(label, 13, weight: .medium)
      addSubview(label)
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityLabel(title)
      Pointer.button(self)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    /// Its fill is the picker's `tabHighlight`, under it.
    func show(selected: Bool, accent: NSColor, appearance: NSAppearance) {
      label.textColor = selected ? accent : .secondaryLabelColor
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
    }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() } }
  }

  /// The cells, drawn where they show (the emoji catalog runs to thousands).
  final class Grid: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private let app: AppState
    var sections: [(title: String?, items: [String])] = [] { didSet { recompute() } }
    var isEmoji = true { didSet { if isEmoji != oldValue { syncGlyphs() } } }
    var pick: ((String) -> Void)?
    /// The accent and the picked value, handed in by the picker (from its observation): `draw` reads only these.
    private var accent = NSColor.clear
    private var current: String?
    /// Under `--e2e`, each cell's probe (`workspaceSettings.iconCell.<value>`).
    private var probes: [CellProbe] = []
    private var cells: [(rect: CGRect, value: String)] = []
    private var headers: [(rect: CGRect, title: String)] = []
    private var hovered: Int? { didSet { if hovered != oldValue { syncHoverProbe() } } }
    /// Under `--e2e`, the hovered cell's probe (`.e2eFrame("iconCell.hovered.<value>")`, there while it's hovered).
    private var hoverProbe: CellProbe?
    private var tracking: NSTrackingArea?
    private(set) var contentHeight: CGFloat = 0
    static let column: CGFloat = 33
    static let spacing: CGFloat = 1
    static let cell: CGFloat = 35
    var columnsWidth: CGFloat { 7 * Self.column + 6 * Self.spacing + 2 }
    /// The grid's own width when it's wider than its columns (280 pt in the workspace editor): the columns centered in
    /// it, a section's header across it from its leading edge. 0: just the columns.
    var contentWidth: CGFloat = 0 { didSet { if contentWidth != oldValue { recompute(); needsDisplay = true } } }
    /// The columns moved sideways by this much, a fraction of a pixel (the workspace editor's: `IconPicker.layout`).
    var columnShift: CGFloat = 0 { didSet { if columnShift != oldValue { recompute(); needsDisplay = true } } }

    /// The icons' glyphs, one layer each. The cells sit a fraction of a pixel off the grid (x 45.75 pt at 2x on
    /// macOS 27, 106.71 at 1x on 26), and a symbol picture inside one isn't snapped to a pixel: Core Animation draws it
    /// between pixels, a little soft. Drawn into this view on whole pixels, they sat up to 1.5 px off the reference
    /// with crisper edges (125-134 levels apart). As layers there, Core Animation draws them as the
    /// reference shows them. The emojis stay drawn, snapped to pixels.
    private var glyphLayers: [CALayer] = []

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      // A new Text size: the headers' rows again, drawn at it.
      DewType.observe(self) { [weak self] in
        self?.recompute()
        self?.needsDisplay = true
      }
      // Over the cells only (they're drawn, not views).
      Pointer.region(self) { [weak self] point in self?.cells.contains { $0.rect.contains(point) } ?? false }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func show(accent: NSColor, selected: String?) {
      guard accent != self.accent || selected != current else { return }
      let old = current, recolored = accent != self.accent
      self.accent = accent
      self.current = selected
      // Another accent: every cell; another pick: the two cells it moved between.
      if recolored { needsDisplay = true; return }
      for cell in cells where cell.value == old || cell.value == selected { setNeedsDisplay(cell.rect) }
    }

    private func recompute() {
      cells = []
      headers = []
      var y: CGFloat = 0
      let wide = contentWidth > columnsWidth
      let inset = wide ? (contentWidth - columnsWidth) / 2 + columnShift : 0
      // Each row as tall as its 35 pt cells, 1 pt apart (36 pt), not the 33 pt column's 34 (measured 19 Nov: the
      // rows drifted 2 px up each). The folders', dividers' and shelves' picker (`FolderIconPicker`) is the same grid:
      // at 34 it showed an eighth row instead of seven, the last one into the card's bottom edge.
      let pitch = Self.cell + Self.spacing
      for section in sections {
        if let title = section.title {
          let headerHeight = DewType.height(16)
          headers.append((CGRect(x: wide ? 0 : 1, y: y + 3, width: wide ? contentWidth : columnsWidth, height: headerHeight), title))
          // The header (3 pt over and under its 11 pt line) and the grid's 1 pt before the first row: 21 pt. At 22
          // every row under a header sat 1 pt low, on macOS 26 and 27 alike (the picked cell's edge: 157 pt in
          // the reference, 158 here).
          y += 21 + headerHeight - 16
        }
        for (i, value) in section.items.enumerated() {
          let col = i % 7, row = i / 7
          let x = inset + 1 + CGFloat(col) * (Self.column + Self.spacing) + (Self.column - Self.cell) / 2
          cells.append((CGRect(x: x, y: y + CGFloat(row) * pitch, width: Self.cell, height: Self.cell), value))
        }
        let rows = (section.items.count + 6) / 7
        y += CGFloat(rows) * pitch
      }
      contentHeight = y + 2
      hovered = nil
      Pointer.refresh(self)
      syncProbes()
      syncGlyphs()
    }

    /// The icons tab's glyph layers on its cells (`glyphLayers`): `title2`'s size in the primary, centered in each cell,
    /// its offset in the cell rounded to a pixel but not the cell's own place.
    private func syncGlyphs() {
      let symbols = isEmoji ? [] : cells
      while glyphLayers.count > symbols.count { glyphLayers.removeLast().removeFromSuperlayer() }
      guard !symbols.isEmpty, let host = layer else { return }
      while glyphLayers.count < symbols.count {
        let glyph = CALayer()
        glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "sublayers": NSNull()]
        host.addSublayer(glyph)
        glyphLayers.append(glyph)
      }
      let scale = window?.backingScaleFactor ?? 2
      // text-size: the grid's glyphs fill its fixed 35 pt cells (title2, 17 pt); only the headers' words follow the size
      let pointSize: CGFloat = 17
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      for (glyph, cell) in zip(glyphLayers, symbols) {
        guard let drawn = SymbolImages.image(cell.value, pointSize: pointSize, color: .labelColor, appearance: effectiveAppearance, scale: scale) else {
          glyph.isHidden = true
          continue
        }
        glyph.isHidden = false
        drawn.apply(to: glyph)
        glyph.contentsScale = scale
        // Centered in the cell, on a pixel (`Rendered.origin`).
        glyph.frame = CGRect(origin: drawn.origin(centeredIn: cell.rect, scale: scale), size: drawn.size)
      }
      CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      syncGlyphs()
    }

    /// Only the cells in sight carry a probe: an emoji in two groups (🚀 in Favorites and in Travel & Places) is then
    /// found where it shows, not at the newest probe, off-screen far below.
    private func syncProbes() {
      guard UIAnchors.underE2E else { return }
      let seen = visibleRect
      let shown = seen.isEmpty ? [] : cells.filter { $0.rect.intersects(seen) }
      while probes.count > shown.count { probes.removeLast().removeFromSuperview() }
      while probes.count < shown.count {
        let probe = CellProbe()
        addSubview(probe)
        probes.append(probe)
      }
      for (probe, cell) in zip(probes, shown) {
        probe.frame = cell.rect
        probe.id = "workspaceSettings.iconCell.\(cell.value)"
      }
    }

    private func syncHoverProbe() {
      guard UIAnchors.underE2E else { return }
      guard let index = hovered, cells.indices.contains(index) else {
        hoverProbe?.removeFromSuperview()
        hoverProbe = nil
        return
      }
      let probe = hoverProbe ?? CellProbe()
      probe.id = "iconCell.hovered.\(cells[index].value)"
      probe.frame = cells[index].rect
      if probe.superview !== self { addSubview(probe) }
      hoverProbe = probe
    }

    /// The probes follow the scroll and the grid's size (under `--e2e` only).
    override func viewDidMoveToSuperview() {
      super.viewDidMoveToSuperview()
      NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
      guard UIAnchors.underE2E, let clip = superview as? NSClipView else { return }
      clip.postsBoundsChangedNotifications = true
      NotificationCenter.default.addObserver(self, selector: #selector(clipScrolled), name: NSView.boundsDidChangeNotification, object: clip)
    }

    @objc private func clipScrolled() { syncProbes() }

    override func setFrameSize(_ newSize: NSSize) {
      super.setFrameSize(newSize)
      syncProbes()
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      syncProbes()
      syncGlyphs()
    }

    /// Before a first draw too: the clip view may have taken its size after the grid's frame was set.
    override func viewWillDraw() {
      super.viewWillDraw()
      syncProbes()
    }

    /// A drawn cell's E2E frame: takes no clicks, registered under its id while in a window.
    final class CellProbe: NSView {
      var id = "" {
        didSet {
          guard id != oldValue, window != nil else { return }
          E2EViewFrames.unregister(self, id: oldValue)
          E2EViewFrames.register(self, id: id)
        }
      }
      override func hitTest(_ point: NSPoint) -> NSView? { nil }
      override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { E2EViewFrames.register(self, id: id) } else { E2EViewFrames.unregister(self, id: id) }
      }
    }

    override func draw(_ dirtyRect: NSRect) {
      let accent = self.accent
      let current = self.current
      // text-size: the grid's emoji fill its fixed 35 pt cells (title1, 22 pt)
      let emojiFont = NSFont.systemFont(ofSize: 22)
      for (rect, title) in headers where rect.intersects(dirtyRect) {
        (title as NSString).draw(in: rect, withAttributes: [.font: DewType.font(11, weight: .medium),  // subheadline
                                                            .foregroundColor: NSColor.secondaryLabelColor])
      }
      for (k, cell) in cells.enumerated() where cell.rect.intersects(dirtyRect) {
        let isSelected = current == cell.value
        if isSelected || hovered == k {
          accent.withAlphaComponent(isSelected ? 0.5 : 0.2).setFill()
          NSBezierPath(roundedRect: cell.rect, xRadius: 8, yRadius: 8).fill()
        }
        if isEmoji {
          let text = cell.value as NSString
          let size = text.size(withAttributes: [.font: emojiFont])
          // On a whole pixel: an emoji drawn between pixels was blurred and 0.65 px left.
          let scale = window?.backingScaleFactor ?? 2
          let at = CGPoint(x: Pixel.round(cell.rect.midX - size.width / 2, scale: scale), y: Pixel.round(cell.rect.midY - size.height / 2, scale: scale))
          text.draw(at: at, withAttributes: [.font: emojiFont])
        }
        // A symbol: its own layer over the cell (`glyphLayers`).
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the icon
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    private func cellIndex(_ event: NSEvent) -> Int? {
      let point = convert(event.locationInWindow, from: nil)
      return cells.firstIndex { $0.rect.contains(point) }
    }

    private func setHovered(_ index: Int?) {
      guard index != hovered else { return }
      if let old = hovered, cells.indices.contains(old) { setNeedsDisplay(cells[old].rect) }
      hovered = index
      if let index, cells.indices.contains(index) { setNeedsDisplay(cells[index].rect) }
    }

    // Pointer action: none — highlights the icon
    override func mouseMoved(with event: NSEvent) { setHovered(cellIndex(event)) }
    // Pointer action: none — highlights the icon
    override func mouseExited(with event: NSEvent) { setHovered(nil) }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      guard let index = cellIndex(event) else { return }
      pick?(cells[index].value)
      needsDisplay = true
    }
  }
}

/// A folder's or divider's icon picker in a popover beside its row (`FolderIconPicker`, 270 pt; its arrow at the row),
/// shown while the app asks for it (`iconPickerItemID`). While it's open it holds a floating sidebar out
/// (`LayoutState.sidebarIconPickerHold`), as the workspace's settings and the "+" menu do.
@MainActor
final class IconPickerPresenter: NSObject, NSPopoverDelegate {
  private var popover: DewPopover?
  private var shownID: UUID?
  /// This showing's own token (`LayoutState.sidebarIconPickerHold`): a late close of an older showing (the same folder's
  /// row replaced while its picker faded out) never lets go of a newer one's hold or ask.
  private var presentation: UUID?
  private weak var app: AppState?
  /// Itself while its picker is open: the row going away (its folder deleted, the list rebuilt) closes the picker as its
  /// anchor leaves the window, and that close still reaches here to let go of the sidebar's hold.
  private var keptWhileShown: IconPickerPresenter?
  /// Watches its hold while it shows: taken back (the sidebar hidden on purpose, `LayoutState.showLeftPanel`), the
  /// picker goes with the sidebar.
  private var holdWatch: StateObservation?

  func update(anchor: NSView, id: UUID, app: AppState, selected: @escaping () -> String?, pick: @escaping (String?) -> Void) {
    self.app = app
    // Its row left the window and is back while the old picker fades out: that one gives way to a new one here (its
    // close would otherwise drop the ask once the fade ends). Only for that close: one the person asked for (Esc, a click
    // outside) fades out as it is.
    if let fading = popover, fading.isClosing, fading.closedForAnchorLoss {
      let fadedID = shownID
      fading.delegate = nil
      popover = nil
      shownID = nil
      letGo()
      dropAskLater(fadedID)
    }
    let shows = app.sidebar.iconPickerItemID == id && anchor.window != nil
    // No longer asked for, or the row now shows another folder or divider: the open picker goes.
    if let shownID, !shows || shownID != id { close() }
    guard shows, popover == nil else { return }
    let picker = IconPicker(app: app, sections: false, hasDefault: true, width: 270, selected: selected, onPick: pick)
    picker.frame = CGRect(x: 0, y: 0, width: 270, height: picker.popoverHeight)
    // On the frame's frost, which the popover gives content with no fill of its own (`DewPopoverFallbackFill`).
    let controller = DewPopoverFallbackFill.controller(picker, app: app)
    let popover = DewPopover()
    // a folder or divider row: a click on it closes the picker and goes on.
    popover.anchorClickOnlyCloses = false
    popover.contentViewController = controller
    popover.contentSize = picker.frame.size
    popover.behavior = .transient
    popover.animates = app.preferences.enableAnimations
    popover.delegate = self
    popover.appearance = NSAppearance(named: app.palette.resolvedColorScheme == .dark ? .darkAqua : .aqua)
    self.popover = popover
    shownID = id
    let token = UUID()
    presentation = token
    keptWhileShown = self
    // Without the hold, EdgeReveal could hide the floating sidebar while the picker was open.
    app.layout.sidebarIconPickerHold = token
    holdWatch = StateObservation(value: { [weak app] in app?.layout.sidebarIconPickerHold }, changed: { [weak self] _ in
      guard let self, let app = self.app, self.popover != nil, app.layout.sidebarIconPickerHold == nil else { return }
      let id = self.shownID
      self.close()
      if let id, app.sidebar.iconPickerItemID == id { app.sidebar.iconPickerItemID = nil }
    })
    // Beside the row, on the page's side: leading with the sidebar on the right. Refused (`PanelKeyboard`), its close
    // comes on the next turn and lets go then.
    popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: app.layout.sidebarOnRight ? .minX : .maxX)
  }

  /// Closed from here: no longer asked for, or its row left the window or shows another item.
  private func close() {
    guard let popover else { return }
    let id = shownID
    self.popover = nil
    shownID = nil
    popover.delegate = nil
    popover.performClose(nil)
    letGo()
    dropAskLater(id)
  }

  /// The person closing it (Esc, a click outside): the ask goes as the close starts, not after its fade, or a row put in
  /// place for the same item meanwhile (the list rebuilt) would open it again.
  func popoverWillClose(_ notification: Notification) {
    guard let popover, (notification.object as? DewPopover) === popover, !popover.closedForAnchorLoss, let app,
          app.layout.sidebarIconPickerHold == presentation, app.sidebar.iconPickerItemID == shownID else { return }
    app.sidebar.iconPickerItemID = nil
  }

  /// Closed by the person (Esc, a click outside) or refused: the ask goes, unless a newer showing has taken over. Closed
  /// because its row left the window (the list replacing the row, with animations off the close is at once): as `close`.
  func popoverDidClose(_ notification: Notification) {
    guard popover != nil else { return }
    let id = shownID
    popover = nil
    shownID = nil
    if (notification.object as? DewPopover)?.closedForAnchorLoss == true {
      letGo()
      dropAskLater(id)
      return
    }
    if let app, app.layout.sidebarIconPickerHold == presentation, app.sidebar.iconPickerItemID == id {
      app.sidebar.iconPickerItemID = nil
    }
    letGo()
  }

  /// A row put in its place for the same item shows it again in the same turn; if none has by the next turn, the ask
  /// goes, or the same item's Change Icon could never ask again (and no folder's peek would open).
  private func dropAskLater(_ id: UUID?) {
    guard let id else { return }
    DispatchQueue.main.async { [weak app] in
      MainActor.assumeIsolated {
        guard let app, app.layout.sidebarIconPickerHold == nil, app.sidebar.iconPickerItemID == id else { return }
        app.sidebar.iconPickerItemID = nil
      }
    }
  }

  /// Its hold on a floating sidebar goes, unless a newer showing has taken it since; then it lets itself go.
  private func letGo() {
    holdWatch?.cancel()
    holdWatch = nil
    if let app, let presentation, app.layout.sidebarIconPickerHold == presentation { app.layout.sidebarIconPickerHold = nil }
    presentation = nil
    keptWhileShown = nil
  }
}

/// The Custom tab's drop area (`customTab`'s button with `.onDrop(of: [.image, .fileURL])`): a click opens an image from
/// files, a dropped image or image file becomes the icon.
@MainActor
final class IconCustomDrop: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  private let take: (URL) -> Void
  private let glyph = StillLayer()
  private let label = WrapLabel(wrappingLabelWithString: "Drop an image here or click to upload from files")
  /// The accent, handed in by its picker (from the picker's observation): `layout()` reads only this.
  var accent = NSColor.clear { didSet { if accent != oldValue { needsLayout = true } } }

  init(app: AppState, take: @escaping (URL) -> Void) {
    self.app = app
    self.take = take
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.cornerCurve = .continuous
    layer?.addSublayer(glyph)
    DewType.track(label, 12)  // callout
    label.alignment = .center
    addSubview(label)
    // Pointer action: workspace-icon-drop
    registerForDraggedTypes([.fileURL, .png, .tiff])
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel("Drop an image here or click to upload from files")
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let accent = self.accent
    layer?.backgroundColor = accent.opacity(0.1).cgColor(in: appearance)
    label.textColor = accent
    let image = SymbolImages.image("photo.badge.plus.fill", pointSize: 55, color: accent, appearance: appearance, scale: window?.backingScaleFactor ?? 2)
    let gs = image?.size ?? .zero
    let lh = ceil(label.sizeThatFits(NSSize(width: bounds.width + 4, height: .greatestFiniteMagnitude)).height)
    let total = gs.height + 8 + lh
    var y = (bounds.height - total) / 2
    if let image {
      image.apply(to: glyph)
      glyph.frame = CGRect(x: (bounds.width - gs.width) / 2, y: y, width: gs.width, height: gs.height)
    }
    y += gs.height + 8
    label.frame = CGRect(x: -2, y: y, width: bounds.width + 4, height: lh)
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.image]
    // Run as its popover's own dialog: clicks in it don't close the editor behind it (`DewPopover.runModal`).
    let run = { panel.runModal() }
    let answer = DewPopover.owning(self).map { $0.runModal(run) } ?? run()
    if answer == .OK, let url = panel.url { take(url) }
  }

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }

  // Pointer action: workspace-icon-drop
  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
    for url in urls { take(url) }
    return true
  }
}
