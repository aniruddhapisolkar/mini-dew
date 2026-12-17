import AppKit
import DewCore

/// A divider on a folder's card (Rows/FolderRowViews.swift's `DividerRowView`, in AppKit): in a 36 pt row (plus the
/// card's room at its ends), its icon in the favicons' column (faded to 35 % in select mode), its name 11 pt semibold
/// secondary and, closed, "· N pages" (11 pt; "· N" short of room), then its dashes (2 pt, round, 4 on 6 off, the accent
/// at 50 %, at least 24 pt, 16 while the ⋯ is in) to the row's end; hovered, the caret fades in at the end and the ⋯
/// before it (10 pt from the right, fading) as the dashes draw back, easing out over 0.15 s, on half a page's hover tint
/// (r6, embossed). At rest there's no caret, as a page's and a folder's show only while hovered.
/// A click opens or closes it, a double-click renames it (12 pt semibold, 120 pt), a drag of 10 pt picks it up; its
/// place is then a dashed outline, lit where it lands.
///
/// Resting on a closed one shows its peek.
///
/// A name cut short shows whole in a tooltip on its right (`dewToolTipReveal`), not while it's closed over pages.
///
/// Closed, a page dropped on it goes into its icon (`DropIn`): the icon bounces, the row glows once and its count
/// rolls up a step once the page is in (`CountRoll`). The caret's box takes its own hover.
@MainActor
final class DividerRow: NSView {
  /// The pointing hand (`Pointer`).
  private var pointer: Pointer?
  private let app: AppState
  private(set) var divider: PageDivider
  private(set) var folder: PageFolder
  private var card: SidebarRow.CardEdges?
  private let slice = CardSlice(outerMargins: true)
  private let fill = StillLayer()
  private let emboss = Emboss()
  private let dropOutline = StillShapeLayer()
  private let dashes = StillShapeLayer()
  private let icon = FolderIcon()
  /// The closed divider's drop-in: its icon's anchor, bounce and the row's glow; and its count's roll.
  private let dropIn = DropIn()
  private let countRoll = CountRoll()
  private let title = Label(labelWithString: "")
  private var nameTip: ToolTip?
  private let count = Label(labelWithString: "")
  private let more: TabActionButton
  private let caret: TabActionButton
  private var renameField: SidebarNSTextField?
  /// Its field going while the rename goes on (the row hidden): that end of editing renames nothing.
  private var droppingField = false
  private var renameText = ""
  /// What was typed when the field went mid-rename (the row hidden), and for which divider: the field made when it
  /// shows again starts from it, so the text lives as long as the row.
  private weak var keptRenameOf: PageDivider?
  private var keptRenameText: String?
  private var observation: StateObservation?
  /// The card's colors (a divider on a folder's card), kept from its own observation.
  private var cardColors = CardSlice.CardColors()
  private var cardWatch: StateObservation?
  private var shownName: String?
  /// The Text size the name was set at (`DewType.scale`).
  private var shownNameScale: CGFloat?
  /// The row's peek, beside it while the app shows it (`FolderPeekAnchor`).
  private let peek = FolderPeekPresenter()
  /// Change Icon…'s picker, beside the row.
  private let iconPicker = IconPickerPresenter()
  private var wasCollapsed: Bool?
  private var wasHovered: Bool?
  /// Short hover-intent wait before revealing the caret, ⋯, and retracting the dashed line.
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var hoverSettled: Bool { hoverIntent.isActive && hovered }
  private var fastClickMore = false
  /// Whether the ⋯ and the caret show, and their hiding once faded out.
  private var moreShown: Bool?
  private var moreHide: DispatchWorkItem?
  private var caretShown: Bool?
  private var caretHide: DispatchWorkItem?
  private var mouseDownPoint: CGPoint?
  /// A swipe preview's copy, drawn only (as `FolderRow.drawOnly`): no rename field, peek, icon picker, hover, pointer,
  /// tooltips, menu or UI anchors.
  let drawOnly: Bool

  init(app: AppState, divider: PageDivider, folder: PageFolder, card: SidebarRow.CardEdges?, drawOnly: Bool = false) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("divider.init", launchTally) }
    self.app = app
    self.divider = divider
    self.folder = folder
    self.card = card
    self.drawOnly = drawOnly
    // A draw-only row's buttons take no pointer and have no hover area (`TabActionButton.drawOnly`).
    more = TabActionButton(symbol: "ellipsis", rotation: -.pi / 2, drawOnly: drawOnly)
    caret = TabActionButton(symbol: "arrowtriangle.right.fill", managesTransform: false, drawOnly: drawOnly)
    super.init(frame: .zero)
    if !drawOnly {
      ToolTipLane.mark(self)  // `DividerRowView`'s `.dewToolTipLane()`: its controls' tooltips keep clear of the whole row.
      pointer = Pointer(on: self)
      hoverIntent.onChange = { [weak self] _ in self?.needsLayout = true }
    }
    wantsLayer = true
    if !drawOnly { nameTip = ToolTip(on: title, app: app, side: .trailing, kind: .reveal) { [weak self] in
      guard let self, !self.divider.name.isEmpty, !self.title.isHidden else { return [] }
      return self.title.intrinsicContentSize.width > self.title.frame.width + 0.5 ? [DewToolTip(self.divider.name)] : []
    } }
    // `dewToolTipRowHovered(hovered)`: only while the list has the row under the pointer.
    nameTip?.rowHovered = { [weak self] in self?.hovered }
    // `.dewToolTipsHidden(divider.isCollapsed && !FolderLayout.pages(under: divider).isEmpty)`.
    nameTip?.hiddenWhen = { [weak self] in
      guard let self else { return false }
      return self.divider.isCollapsed && !FolderLayout.pages(under: self.divider).isEmpty
    }
    addSubview(slice)
    for l in [fill, dropOutline, dashes] {
      l.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "hidden": NSNull(), "bounds": NSNull(),
                   "position": NSNull()]
    }
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(fill)
    layer?.addSublayer(emboss.light)
    dropOutline.lineWidth = 2
    dropOutline.lineCap = .round
    dropOutline.lineDashPattern = [4, 6]
    layer?.addSublayer(dropOutline)
    dashes.fillColor = nil
    dashes.lineWidth = 2
    dashes.lineCap = .round
    dashes.lineDashPattern = [4, 6]
    layer?.addSublayer(dashes)
    addSubview(icon)
    dropIn.install(icon: icon, glowBelow: emboss.shadow, in: layer!)
    countRoll.finished = { [weak self] in self?.needsLayout = true }
    for label in [title, count] {
      label.lineBreakMode = .byTruncatingTail
      label.maximumNumberOfLines = 1
      addSubview(label)
    }
    addSubview(more)
    addSubview(caret)
    more.setAccessibilityLabel("Divider options")
    more.setAccessibilityIdentifier("dividerRow.options")
    more.action = { [weak self] in
      guard let self else { return }
      Menus.menu(DividerMenu.items(for: self.divider, folder: self.folder, app: self.app))
        .popUp(positioning: nil, at: CGPoint(x: 0, y: self.more.bounds.maxY + 2), in: self.more)
    }
    more.opensMenu { [weak self] in self.map { DividerMenu.items(for: $0.divider, folder: $0.folder, app: $0.app) } ?? [] }
    caret.action = { [weak self] in
      guard let self else { return }
      self.app.actions.toggleCollapse(self.divider)
    }
    cardColors = CardSlice.CardColors(app.palette)
    cardWatch = StateObservation(value: { [weak self] in self.map { CardSlice.CardColors($0.app.palette) } }, changed: { [weak self] _ in
      guard let self else { return }
      self.cardColors = CardSlice.CardColors(self.app.palette)
      if self.card != nil { self.needsLayout = true }
    })
    observe()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// To accessibility the row is a button (`dividerRow.<id>`) named by the divider's name and its count while it shows,
  /// whose press opens or closes it, and whose value says which it is ("Collapsed" / "Expanded"). Its texts aren't
  /// elements of their own; the drawn ⋯ and caret and the rename field are its children (as `FolderRow`).
  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .button }
  override func accessibilityLabel() -> String? {
    [title.isHidden ? "" : title.stringValue, count.isHidden ? "" : count.attributedStringValue.string]
      .filter { !$0.isEmpty }.joined(separator: ", ")
  }
  override func accessibilityChildren() -> [Any]? {
    let label: [NSView] = [title, count]
    return (super.accessibilityChildren() ?? []).filter { child in !label.contains { AccessibilityFixes.stands(child, for: $0) } }
  }
  override func accessibilityPerformPress() -> Bool {
    app.actions.toggleCollapse(divider)
    return true
  }
  /// VoiceOver's "show menu": its context menu.
  override func accessibilityPerformShowMenu() -> Bool { AccessibilityFixes.showContextMenu(of: self) }
  override func accessibilityValue() -> Any? { shown.collapsed ? "Collapsed" : "Expanded" }
  /// The value last told to accessibility (`sync`): a change is posted.
  private var toldCollapsed: Bool?

  override func viewDidMoveToWindow() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("divider.moveToWindow", launchTally) }
    super.viewDidMoveToWindow()
    if window == nil {
      fastClickMore = false
      hoverIntent.reset()
      peek.close(animated: false)
      peek.forget()
    } else {
      sync()
      needsLayout = true
    }
  }

  func show(_ divider: PageDivider, folder: PageFolder, card: SidebarRow.CardEdges?) {
    self.card = card
    let otherFolder = folder !== self.folder
    self.folder = folder
    if divider !== self.divider {
      self.divider = divider
      fastClickMore = false
      hoverIntent.reset()
      wasCollapsed = nil
      wasHovered = nil
      moreShown = nil
      caretShown = nil
      observe()
    } else if otherFolder {
      observe()
    }
    needsLayout = true
  }

  private var hovered: Bool { shown.hovered }
  /// Renaming now (for clicks and drags; layout reads `shown`).
  private var isRenaming: Bool { app.sidebar.renamingFolderItemID == divider.id }

  /// What the row shows (DividerRowView's inputs), read in its observation: `layout()` reads only this.
  private struct Shown: Equatable {
    var hovered = false
    var renaming = false
    var dragged = false
    var dragLit = false
    var collapsed = false
    var name = ""
    var icon: String?
    var selectMode = false
    var accent = NSColor.clear
    var frameHighlight = NSColor.clear
    var neutral = false
    var landings = 0
    /// The count it shows (`shownCount`: the one from before a page dropped in, until it's in).
    var pages = 0
    var peekShown = false
    /// Change Icon's picker asked for it: in what's compared, or the ask changed nothing here and the picker never opened
    /// (or closed) until something else about the row changed.
    var pickerShown = false

    init() {}

    @MainActor init(_ row: DividerRow) {
      let app = row.app, divider = row.divider
      hovered = app.sidebar.hoveredFolderItemID == divider.id && !app.sidebar.isDragging
      renaming = app.sidebar.renamingFolderItemID == divider.id
      dragged = app.sidebar.tabDrag.map { $0.draggedDivider === divider } ?? false
      dragLit = dragged && app.sidebar.tabDrag?.draggedPosition != nil
      collapsed = divider.isCollapsed
      name = divider.name
      icon = divider.icon
      selectMode = row.folder.workspace?.isSelectMode == true
      accent = app.palette.accent
      frameHighlight = app.palette.frameHighlight
      neutral = app.palette.neutralSelection != nil
      landings = FolderDropIn.landings(of: divider.id, app)
      pages = FolderDropIn.shownCount(FolderLayout.pages(under: divider).count, of: divider.id, app)
      peekShown = FolderPeek.isShown(divider.id, app: app)
      pickerShown = app.sidebar.iconPickerItemID == divider.id
      // A preview's copy: the divider at rest (`drawOnly`).
      if row.drawOnly { (hovered, renaming, dragged, dragLit, peekShown, pickerShown) = (false, false, false, false, false, false) }
    }
  }

  private var shown = Shown() {
    // Its tooltips' `rowHovered` reads `shown.hovered`: told as it changes, as TabRow's.
    didSet { if shown.hovered != oldValue.hovered { for tip in [nameTip].compactMap({ $0 }) { tip.rowHoveredChanged() } } }
  }

  /// Outside layout, after each change: the peek and Change Icon…'s picker open or close; the rename's field comes or goes.
  private func sync() {
    if toldCollapsed != shown.collapsed {
      if toldCollapsed != nil { NSAccessibility.post(element: self, notification: .valueChanged) }
      toldCollapsed = shown.collapsed
    }
    guard !drawOnly else { return }
    hoverIntent.setHovering(shown.hovered && window != nil && !isHiddenOrHasHiddenAncestor)
    peek.update(anchor: self, id: divider.id, isPresented: shown.peekShown, app: app)
    let item = divider
    iconPicker.update(anchor: self, id: item.id, app: app, selected: { [weak item] in item?.icon }, pick: { [weak self, weak item] icon in
      guard let self, let item else { return }
      self.app.actions.setIcon(icon, for: item)
    })
    syncRename()
  }

  private func observe() {
    setAccessibilityIdentifier("dividerRow.\(divider.id.uuidString)")
    if !drawOnly {
      ViewAnchors.tag(self, "dividerRow.\(divider.id.uuidString)")
      ViewAnchors.tag(more, "dividerRow.options.\(divider.id.uuidString)")
      ViewAnchors.tag(caret, "dividerRow.caret.\(divider.id.uuidString)")
    }
    dropIn.show(divider.id)
    observation?.cancel()
    observation = nil
    shown = Shown(self)
    sync()
    // The observation on the next turn: a reused cell gets its divider inside the table's layout (`ObserveLater`).
    observeLater.start { [weak self] in
      guard let self else { return }
      self.observation = StateObservation(value: { [weak self] in self.map { Shown($0) } }, changed: { [weak self] _ in
        guard let self else { return }
        self.shown = Shown(self)
        self.sync()
        self.needsLayout = true
      })
      let now = Shown(self)
      if now != self.shown {
        self.shown = now
        self.sync()
        self.needsLayout = true
      }
    }
    needsLayout = true
  }

  private let observeLater = ObserveLater()

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("divider.layout", launchTally) }
    super.layout()
    peek.follow()
    let shown = self.shown
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    slice.isHidden = card == nil
    if let card {
      slice.frame = bounds
      slice.show(card, colors: cardColors)
    }
    let lead = card != nil ? FolderMetrics.indent : 0
    let trail = card != nil ? FolderMetrics.cardInset : 0
    let top = card?.paddingTop ?? 0
    let row = CGRect(x: lead, y: top, width: max(0, bounds.width - lead - trail),
                     height: max(0, bounds.height - top - (card?.paddingBottom ?? 0)))
    let hovered = self.hovered
    let settled = hoverSettled
    let renaming = shown.renaming
    let showsMore = settled && !renaming
    // The caret only once hover settles (a page's and a folder's too), fading in with the ⋯.
    let showsCaret = settled
    let motion = wasHovered == nil || wasHovered == settled ? nil : AnimationPolicy.app(.easeOut(duration: 0.15))
    wasHovered = settled
    // The hover: half a page's hover tint, r6, matching page rows' pill inset inside the row.
    let pill = row.insetBy(dx: 0, dy: RowSize.pillInset)
    Shapes.fill(fill, pill, radius: Metrics.tabActionCornerRadius)
    let hoverTint = shown.neutral ? shown.frameHighlight : shown.accent.opacity(0.25 / 3)
    fill.backgroundColor = (hovered ? hoverTint : .clear).cgColor(in: appearance)
    emboss.update(rect: pill, cornerRadius: Metrics.tabActionCornerRadius, dark: dark, isOn: hovered)
    // Dragged: hidden, its place a dashed outline (`PageDropOutline`), lit where it lands.
    let dragged = shown.dragged
    let lit = shown.dragLit
    for view in [icon, title, count, more, caret] as [NSView] { view.alphaValue = dragged ? 0 : 1 }
    fill.opacity = dragged ? 0 : 1
    dashes.opacity = dragged ? 0 : 1
    dropOutline.isHidden = !dragged
    if dragged {
      dropOutline.frame = bounds
      dropOutline.path = Shapes.continuous(pill.insetBy(dx: 1, dy: 1), radius: Metrics.tabRowCornerRadius - 1)
      dropOutline.fillColor = shown.accent.opacity(lit ? 0.12 : 0).cgColor(in: appearance)
      dropOutline.strokeColor = shown.accent.opacity(lit ? 1 : 0.5).cgColor(in: appearance)
    }
    // The content: 5 pt in at the sides, matching a page row's vertical button inset.
    let boxHeight = RowSize.pill - 2 * RowSize.pillPadding
    let content = CGRect(x: row.minX + Metrics.tabPadding, y: row.midY - boxHeight / 2, width: max(0, row.width - 2 * Metrics.tabPadding),
                         height: boxHeight)
    // The icon in its 25 pt column.
    let side = RowSize.favicon
    icon.frame = CGRect(x: content.minX + (RowSize.iconSlot - side) / 2, y: content.midY - side / 2, width: side, height: side)
    icon.show(icon: shown.icon, fallback: PageDivider.defaultSymbol, tint: nil, open: false)
    icon.alphaValue = dragged ? 0 : (shown.selectMode ? 0.35 : 1)
    // A page in: the icon's bounce, the row's glow (r6, the hover's place).
    dropIn.update(landings: shown.landings, bounce: icon.content, pill: Shapes.continuous(pill, radius: Metrics.tabActionCornerRadius),
                  in: bounds, color: shown.accent, appearance: appearance)
    // The caret's box at the end, the ⋯ before it while hovered.
    let caretBox = CGRect(x: content.maxX - RowSize.iconSlot, y: content.minY, width: RowSize.iconSlot, height: content.height)
    LayerMotion.set(caret, frame: caretBox, animation: motion)
    let collapsed = shown.collapsed
    let turn = wasCollapsed == nil || wasCollapsed == collapsed ? nil : AnimationPolicy.app(.interactiveSpring())
    wasCollapsed = collapsed
    let transform = CATransform3DConcat(CATransform3DMakeScale(0.5, 1, 1), CATransform3DMakeRotation(collapsed ? 0 : .pi / 2, 0, 0, 1))
    LayerMotion.replace(caret.glyphLayer, "transform", to: NSValue(caTransform3D: transform), animation: turn)
    let moreBox = caretBox.offsetBy(dx: -RowSize.iconSlot, dy: 0)
    more.frame = moreBox
    fade(more, in: showsMore, was: &moreShown, hide: &moreHide, motion: motion, slide: true)
    fade(caret, in: showsCaret, was: &caretShown, hide: &caretHide, motion: motion, slide: false)
    more.isEnabled = showsMore
    caret.isEnabled = showsCaret
    let trailingStart = showsMore ? moreBox.minX : showsCaret ? caretBox.minX : content.maxX
    // The name and its count, or the rename field.
    let textX = content.minX + RowSize.iconSlot + Metrics.tabPadding
    let dashesMin: CGFloat = showsMore ? 16 : 24
    let textRoom = max(0, trailingStart - Metrics.tabPadding - (dashesMin - Metrics.tabPadding) - Metrics.tabPadding - textX)
    var textEnd = textX - Metrics.tabPadding
    let fieldHeight = DewType.height(16)
    updateRename(renaming, at: CGRect(x: textX, y: content.midY - fieldHeight / 2, width: 120, height: fieldHeight))
    if renaming {
      title.isHidden = true
      count.isHidden = true
      textEnd = textX + 120
    } else if !shown.name.isEmpty || collapsed {
      let font = DewType.font(11, weight: .semibold)
      title.isHidden = shown.name.isEmpty
      if shown.name != shownName || DewType.scale != shownNameScale {
        shownName = shown.name
        shownNameScale = DewType.scale
        title.attributedStringValue = NSAttributedString(string: shown.name, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
      }
      let ts = title.intrinsicContentSize
      let nameWidth = shown.name.isEmpty ? 0 : ts.width - 4
      var countWidth: CGFloat = 0
      count.isHidden = !collapsed
      if collapsed {
        let pages = shown.pages
        countRoll.begin(pages, item: divider.id)
        let words = countText(pages, words: true, dark: dark)
        let gap: CGFloat = shown.name.isEmpty ? 0 : 4
        // `ViewThatFits`: "· N pages" when it fits beside the whole name, else "· N".
        count.attributedStringValue = words
        if nameWidth + gap + count.intrinsicContentSize.width - 4 > textRoom { count.attributedStringValue = countText(pages, words: false, dark: dark) }
        countWidth = gap + count.intrinsicContentSize.width - 4
      }
      let nameShown = min(nameWidth, max(0, textRoom - countWidth))
      title.frame = CGRect(x: textX - 2, y: content.midY - ts.height / 2, width: nameShown + 4, height: ts.height)
      if collapsed {
        let cs = count.intrinsicContentSize
        let x = textX + nameShown + (shown.name.isEmpty ? 0 : 4)
        count.frame = CGRect(x: x - 2, y: content.midY - cs.height / 2, width: min(cs.width, max(0, textX + textRoom - x + 4)), height: cs.height)
        countRoll.place(on: count, size: 11)
      }
      textEnd = textX + nameShown + countWidth
    } else {
      title.isHidden = true
      count.isHidden = true
    }
    // The dashes: from after the name to the caret's box (or the ⋯), 1 pt in at each end.
    let dashesFrom = textEnd + Metrics.tabPadding
    let dashesTo = max(dashesFrom + dashesMin, trailingStart)
    dashes.frame = bounds
    dashes.strokeColor = shown.accent.opacity(0.5).cgColor(in: appearance)
    let line = CGMutablePath()
    line.move(to: CGPoint(x: dashesFrom + 1, y: content.midY))
    line.addLine(to: CGPoint(x: dashesTo - 1, y: content.midY))
    LayerMotion.set(dashes, path: line, animation: motion)
  }

  /// The ⋯ or the caret comes or goes: its fade (the ⋯ also sliding 10 pt in from the right), and hidden once faded, so
  /// it's out of E2E's frames and the accessibility tree. The first layout puts it in place at once.
  private func fade(_ button: TabActionButton, in shows: Bool, was: inout Bool?, hide: inout DispatchWorkItem?,
                    motion: Animation?, slide: Bool) {
    if shows != was {
      let first = was == nil
      was = shows
      hide?.cancel()
      hide = nil
      button.isHidden = false
      if !shows {
        let work = DispatchWorkItem { [weak self, weak button] in
          guard let self, let button else { return }
          if button === self.more ? self.moreShown == false : self.caretShown == false { button.isHidden = true }
        }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (first ? 0 : motion?.duration ?? 0), execute: work)
      }
    }
    LayerMotion.set(button.layer!, "opacity", to: shows ? 1 : 0, animation: motion)
    if slide { LayerMotion.replace(button.layer!, "transform.translation.x", to: shows ? 0 : 10, animation: motion) }
  }

  private func countText(_ pages: Int, words: Bool, dark: Bool) -> NSAttributedString {
    countRoll.text(pages, words: words, size: 11, dark: dark)
  }

  private func updateRename(_ renaming: Bool, at frame: CGRect) {
    renameField?.frame = frame.offsetBy(dx: -2, dy: 0).insetBy(dx: -2, dy: 0)
  }

  /// The rename started or ended (`shown.renaming`): its field comes, from the divider's name (or what was typed when it
  /// went mid-rename), or goes. Only on a row on screen (`FolderRow.syncRename`): hidden, its field goes without
  /// ending the rename.
  private func syncRename() {
    guard shown.renaming, window != nil, !isHiddenOrHasHiddenAncestor else {
      if let field = renameField {
        droppingField = shown.renaming
        if shown.renaming {
          keptRenameOf = divider
          keptRenameText = renameText
        }
        RenameFocus.release(field)
        field.removeFromSuperview()
        droppingField = false
      }
      if !shown.renaming {
        keptRenameOf = nil
        keptRenameText = nil
      }
      renameField = nil
      return
    }
    guard renameField == nil else { return }
    RenameFocus.dropLeftoverEditor(in: window)
    RenameFocus.session &+= 1  // a new rename session as its field is made
    // The keys at once, not a turn later (`RenameFocus.focusNow`).
    let focusesNow = RenameFocus.focusesNow(self)
    let field = SidebarNSTextField(fieldSize: 12, weight: .semibold, autoFocus: !focusesNow, accent: app.palette.accent)
    field.endsOnClickAway = true
    field.drawsBackground = false
    field.isBezeled = false
    field.isBordered = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.placeholderString = "Divider name"
    if keptRenameOf === divider, let kept = keptRenameText {
      renameText = kept
    } else {
      renameText = divider.name
    }
    keptRenameOf = nil
    keptRenameText = nil
    field.stringValue = renameText
    field.delegate = self
    addSubview(field)
    renameField = field
    if focusesNow { RenameFocus.focusNow(field) }
  }

  private func commitRename() {
    RenameFocus.session &+= 1
    app.actions.renameDivider(divider, as: renameText)
    let app = self.app
    DispatchQueue.main.async { app.sidebar.renamingFolderItemID = nil }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// Hidden (kept for reuse) or shown again: the rename's field goes or comes (`syncRename`).
  override func viewDidHide() {
    super.viewDidHide()
    fastClickMore = false
    hoverIntent.reset()
    syncRename()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    sync()
    needsLayout = true
  }

  /// The click that makes the window key also presses the row, as a system button does since macOS 15
  /// (`allowsWindowActivationEvents`). That press never starts a drag.
  private var activatingPress: Int?  // the activating press's event number
  private var dragBlocked = false
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    activatingPress = ActivatingPress.isActivating(in: window) ? event?.eventNumber : nil
    return true
  }
  // Pointer action: folder-drag
  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if hovered, !isRenaming, !shown.renaming, !hoverSettled, more.frame.contains(point) {
      hoverIntent.activateNow()
      layoutSubtreeIfNeeded()
      fastClickMore = true
      mouseDownPoint = nil
      activatingPress = nil
      return
    }
    fastClickMore = false
    mouseDownPoint = point
    dragBlocked = activatingPress != nil && activatingPress == event.eventNumber  // only that press
    activatingPress = nil
  }

  // Pointer action: folder-drag
  override func mouseDragged(with event: NSEvent) {
    guard !dragBlocked, let start = mouseDownPoint, !app.sidebar.isDragging, !isRenaming else { return }
    let at = convert(event.locationInWindow, from: nil)
    if hypot(at.x - start.x, at.y - start.y) >= 10 {
      mouseDownPoint = nil
      app.dragController.beginDividerDrag(divider)
    }
  }

  // Pointer action: folder-drag, folder-double-click
  override func mouseUp(with event: NSEvent) {
    if fastClickMore {
      fastClickMore = false
      let point = convert(event.locationInWindow, from: nil)
      if more.frame.contains(point) { more.action?() }
      return
    }
    defer { mouseDownPoint = nil }
    // Each click of a double-click toggles it: a double-click leaves it open or closed as it was (and renames it).
    // Toggled once, a divider renamed open was left closed over its pages.
    guard mouseDownPoint != nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    app.actions.toggleCollapse(divider)
    // The rename starts as the second click is let go, after its toggle, not on the second press: the field came in
    // under the pointer before that press's release, which then missed the row.
    // Pointer action: folder-double-click
    if event.clickCount >= 2 { app.sidebar.renamingFolderItemID = divider.id }
  }



  // Pointer action: folder-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    guard !drawOnly else { return nil }
    return Menus.menu(DividerMenu.items(for: divider, folder: folder, app: app))
  }
}

extension DividerRow: NSTextFieldDelegate {
  func controlTextDidBeginEditing(_ notification: Notification) {
    RenameFocus.session &+= 1
    (notification.object as? SidebarNSTextField)?.configureEditor()
  }

  func controlTextDidChange(_ notification: Notification) {
    renameText = (notification.object as? NSTextField)?.stringValue ?? renameText
  }

  /// A click away keeps what was typed, as Return does: once the keys have really gone (`RenameFocus.endUnlessRefocused`).
  func controlTextDidEndEditing(_ notification: Notification) {
    guard isRenaming, !droppingField, let field = notification.object as? NSTextField, field === renameField else { return }
    // This session's divider and words, taken now (the row may show another item by the next turn); only a session still
    // open for this divider saves.
    let app = app, item = divider, text = renameText, session = RenameFocus.session
    RenameFocus.endUnlessRefocused(field) {
      guard RenameFocus.session == session, app.sidebar.renamingFolderItemID == item.id else { return }
      app.actions.renameDivider(item, as: text)
      app.sidebar.renamingFolderItemID = nil
    }
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      commitRename()
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      RenameFocus.session &+= 1
      renameText = divider.name
      app.sidebar.renamingFolderItemID = nil
      return true
    default:
      return false
    }
  }
}

/// The keys around a folder's or divider's rename field. A field taken out of the window while its editor has the keys
/// leaves that editor first responder (as with the modals, `ModalLayer.releaseKeyboard`): typed keys then
/// go nowhere, and a check for "an editor has the keys" passes on the old one.
@MainActor
enum RenameFocus {
  /// The rename session: a new one on each field's editing start, Return and Esc, so a click-away
  /// save from an older session of the same item finds it moved on and does nothing.
  @MainActor static var session = 0
  /// `field` (or its editor) has the keys: the window's first responder goes before the field does.
  static func release(_ field: NSTextField) {
    guard let window = field.window else { return }
    if window.firstResponder === field || (field.currentEditor().map { window.firstResponder === $0 } ?? false) {
      window.makeFirstResponder(nil)
    }
  }

  /// A rename's field ended its editing: `end` (keep what was typed, end the rename) runs on the next turn unless the
  /// field has the keys again by then. A field focused again while it's being edited ends its editing and starts it
  /// again at once: a divider's second rename after a click away to a page ended there, ~20 ms in (`renaming` gone with
  /// the field's own editor still first responder), and its field went before a key came. That's no click away.
  static func endUnlessRefocused(_ field: NSTextField, _ end: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async { [weak field] in
      MainActor.assumeIsolated {
        if let field, let window = field.window, let editor = field.currentEditor(), window.firstResponder === editor { return }
        end()
      }
    }
  }

  /// Whether a rename's new field, about to be made in `row`, takes the keys at once (`focusNow`): the row is in a window
  /// and shown. Otherwise the field is made with `SidebarNSTextField`'s autoFocus, which takes them a turn after the field
  /// joins a window.
  static func focusesNow(_ row: NSView) -> Bool { row.window != nil && !row.isHiddenOrHasHiddenAncestor }

  /// A rename's new field (made without autoFocus, `focusesNow`) takes the keys now, its words selected, as autoFocus
  /// does a turn later. In that turn a typed key went to the window, where a letter is a Dew shortcut: after
  /// repro-tabload's 120 live pages the hop ran 46 ms after the key-down of "Reading"'s R, which opened "Remind me to:"
  /// (Todo, `r`); the field got "eading" and the modal took the Return. The
  /// pipeline's rule stands (a field or its editor first responder: no shortcut); the field just had to have the keys.
  /// The window saying no now: the hop, once.
  static func focusNow(_ field: NSTextField) {
    guard let window = field.window else { return }
    if take(field, in: window) { return }
    DispatchQueue.main.async { [weak field] in
      MainActor.assumeIsolated {
        guard let field, let window = field.window else { return }
        _ = take(field, in: window)
      }
    }
  }

  /// `field` has the keys (already, or now), with its words selected when it takes them now.
  private static func take(_ field: NSTextField, in window: NSWindow) -> Bool {
    if let editor = field.currentEditor(), window.firstResponder === editor { return true }
    guard window.makeFirstResponder(field) else { return false }
    field.currentEditor()?.selectedRange = NSRange(location: 0, length: (field.stringValue as NSString).length)
    return true
  }

  /// A field editor left with the keys by a field no longer in the window, or hidden, lets go of them, so the new field
  /// takes them.
  static func dropLeftoverEditor(in window: NSWindow?) {
    guard let window, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return }
    guard let delegate = editor.delegate else { window.makeFirstResponder(nil); return }
    guard let owner = delegate as? NSView else { return }
    if owner.window !== window || owner.isHiddenOrHasHiddenAncestor { window.makeFirstResponder(nil) }
  }
}
