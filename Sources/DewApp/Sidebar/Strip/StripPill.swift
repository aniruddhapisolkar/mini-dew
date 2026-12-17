import AppKit
import DewCore

/// One pill: a page (its subpages' count: its drawer), a folder's (its count and drawer), a pinned page (its icon), a
/// page inside a drawer; a main page with its side page is one pill in two halves. It shows the page you're on inside
/// it, as a closed folder does in the list. 30 tall, r10 (a page row's): lit while it holds a shown page, the hover
/// tint hovered, both raised as the selected page row is (the emboss and a key's bottom, design rule G14; pressed, flat);
/// at rest a page's and a folder's alike, a 1 pt primary 6 % hairline. Dragged, it's carried as the sidebar's row card
/// is: the frame's color under it and a soft shadow (`lifted`). While it takes what's dragged (a folder its pages go
/// into, a page held for a folder of the two) it's lit as the column's held row is: the folder card, solid, the accent
/// at 16 % with a 1.5 pt line of it (`StripHeldOutline`). A page that lands in a folder's pill goes into its icon, which
/// bounces as the pill glows once and its count goes up (`FolderDropIn`).
@MainActor
final class StripPill: NSView, NSTextFieldDelegate {
  private let app: AppState
  private let drag: StripDrag
  let kind: StripDrag.RowKind
  weak var owner: StripPills?
  var entry: StripRowEntry { didSet { observe() } }
  private(set) var iconOnly = false
  var shownOnScreen = false
  private let fill = StillLayer()
  /// Raised while lit or hovered, as the selected page row (`TabRow`): the emboss and a key's bottom under it.
  private let emboss = Emboss()
  private let keyEdge = KeyEdge()
  private let edge = StillShapeLayer()
  /// Held lit by what's dragged (`Look.dropIn`, `foldTarget`).
  private let heldEdge = StripHeldOutline()
  /// The drag's slot standing in this folder with no hold on it (`Look.slotIn`): the slot's own dashed outline, lit, on
  /// the pill.
  private let slotEdge = StripDropSlot()
  /// A folder's pill: where a page dropped on it goes in, its icon's bounce and the pill's glow as it lands (the
  /// column's closed folder row's, `DropIn`).
  private let dropIn = DropIn()
  private let favicon: Favicon
  private let symbol = StillLayer()
  private let emoji = Label(labelWithString: "")
  private let title = Label(labelWithString: "")
  private let pin = StillLayer()
  private let capsule = StillLayer()
  private let chevron = StillLayer()
  private let count = Label(labelWithString: "")
  private let closeGlyph = StillLayer()
  /// Clear hovered: the title struck through, as a page row Clear would close (`TabRow`'s `cleanUpStrikes`).
  private let strike = Strikethrough()
  // A pair's second half: its rule, the side page's icon and title.
  /// A pair's tiles, as the column's paired row draws them (`PairTile`): the main page's and the side page's, each 3 pt in
  /// from the pill and 4 pt apart at its middle, faint (primary 6 %) at rest, the half in front in its accent at 25 %
  /// (the side's accentAlt) while the pair shows; on a plain pill a faint outer pill (5 %) holds them.
  private let pairRule = StillLayer()
  private let mainTile = StillLayer()
  private let sideTile = StillLayer()
  private let sideFavicon: Favicon
  private let sideTitle = Label(labelWithString: "")
  /// VoiceOver's buttons in it: the pill's own, its ▾ count, its close, a pair's side half.
  private let mainButton = AXButton()
  private let countButton = AXButton()
  private let closeButton = AXButton()
  private let sideButton = AXButton()
  private var observation: StateObservation?
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?
  private var closeTip: ToolTip?
  private let iconPicker = IconPickerPresenter()
  private var renameField: SidebarNSTextField?
  private var renameText = ""
  private(set) var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
  /// Held down with the pointer on it: flat, as a page row pressed (the click on release inside).
  private var pressed = false { didSet { if pressed != oldValue { needsLayout = true } } }
  /// The copy carried under the pointer while it's dragged (`StripRow.liftedPill`): on the frame's color with the
  /// sidebar's row card shadow (`TabDragPreview`), so the pills it passes over don't show through it.
  var lifted = false {
    didSet {
      guard lifted != oldValue else { return }
      // The carried copy is no place for a dropped page to go into: only the row's own pill is.
      if lifted, let id = dropIn.anchor.id {
        FolderIconAnchors.unregister(dropIn.anchor, id: id)
        dropIn.anchor.id = nil
      }
      needsLayout = true
    }
  }

  /// What the pill shows (read in its observation; `layout()` reads only this).
  private struct Look: Equatable {
    var title = ""
    /// A folder showing one of its pages: the folder's own name, the start of `title` (the page's title follows "·").
    /// The count's chevron gives way to this alone (`layout`).
    var ownName: String?
    var accessibleTitle = ""
    /// The pair's side page is in front (the split screen shows it and has the keys): its tile is the lit one.
    var sideLit = false
    var accentAlt: NSColor = .accentSide
    var shownPage: ObjectIdentifier?
    var iconPage: BrowserTab?
    var isFolder = false
    var folderIcon: String?
    var pinnedPage = false
    /// A Pinned section's icon pill: a small pin in its top-right corner (2026-12-04), so it reads as pinned.
    var pinnedIcon = false
    var hasCount = false
    var count = 0
    var chevron = "chevron.down"
    /// A folder's pill taking what's dragged in (`StripDrag.heldFolder`): lit as the column's held folder row.
    var dropIn = false
    /// The drag's slot stands in this folder, unheld (`StripDrag.slotFolder`).
    var slotIn = false
    /// Pages landed in this folder's pill so far (`FolderDropIn.landings`): one more plays its bounce and glow.
    var landings = 0
    /// The side half: a paired side page.
    var side: BrowserTab?
    var sideTitle = ""
    /// A page held over it long enough: a folder of the two on letting go, so its icon is a folder's already (the
    /// column's held row's icon flips the same way).
    var foldTarget = false
    var renaming = false
    var pickerShown = false
    var selectedTint = NSColor.clear
    var hoverTint = NSColor.clear
    var accent = NSColor.clear
    /// Clear is hovered and would close what it stands for.
    var struck = false

    static func == (a: Look, b: Look) -> Bool {
      a.title == b.title && a.ownName == b.ownName && a.accessibleTitle == b.accessibleTitle && a.shownPage == b.shownPage && a.iconPage === b.iconPage
        && a.isFolder == b.isFolder && a.folderIcon == b.folderIcon && a.pinnedPage == b.pinnedPage && a.pinnedIcon == b.pinnedIcon && a.hasCount == b.hasCount
        && a.count == b.count && a.chevron == b.chevron && a.dropIn == b.dropIn && a.side === b.side && a.sideTitle == b.sideTitle
        && a.foldTarget == b.foldTarget && a.renaming == b.renaming && a.pickerShown == b.pickerShown
        && a.selectedTint == b.selectedTint && a.hoverTint == b.hoverTint && a.accent == b.accent
        && a.sideLit == b.sideLit && a.accentAlt == b.accentAlt && a.struck == b.struck && a.landings == b.landings
        && a.slotIn == b.slotIn
    }
  }
  private var look = Look()

  init(app: AppState, entry: StripRowEntry, drag: StripDrag, kind: StripDrag.RowKind) {
    self.app = app
    self.entry = entry
    self.drag = drag
    self.kind = kind
    favicon = Favicon(app: app)
    sideFavicon = Favicon(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    fill.cornerRadius = Metrics.tabRowCornerRadius
    fill.cornerCurve = .continuous
    // `.keyEdge` inside `.embossed`, as `TabRow`: the emboss's shadow, the key's side, the fill, the foot, the light.
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(keyEdge.side)
    layer?.addSublayer(fill)
    layer?.addSublayer(keyEdge.foot)
    layer?.addSublayer(emboss.light)
    edge.fillColor = nil
    edge.lineWidth = 1
    layer?.addSublayer(edge)
    layer?.addSublayer(heldEdge.layer)
    dropIn.install(icon: self, glowBelow: emboss.shadow, in: layer!)
    favicon.size = 15
    addSubview(favicon)
    sideFavicon.size = 15
    addSubview(sideFavicon)
    layer?.addSublayer(symbol)
    DewType.track(emoji, 13)
    addSubview(emoji)
    for label in [title, sideTitle] {
      label.lineBreakMode = .byTruncatingTail
      label.maximumNumberOfLines = 1
      label.textColor = .labelColor
      DewType.track(label, 13)
      addSubview(label)
    }
    layer?.addSublayer(strike.bar)
    layer?.addSublayer(pin)
    layer?.addSublayer(pairRule)
    for tile in [mainTile, sideTile] {
      tile.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "frame": NSNull()]
      tile.cornerCurve = .continuous
      tile.isHidden = true
      layer?.insertSublayer(tile, above: pairRule)
    }
    capsule.cornerCurve = .continuous
    layer?.addSublayer(capsule)
    layer?.addSublayer(chevron)
    DewType.track(count, 11, weight: .medium, design: .monospacedDigit)
    count.textColor = .labelColor
    addSubview(count)
    layer?.addSublayer(closeGlyph)
    slotEdge.isHidden = true
    addSubview(slotEdge)
    for button in [mainButton, countButton, closeButton, sideButton] { addSubview(button) }
    mainButton.press = { [weak self] in self?.open() }
    // VoiceOver's "show menu" on the pill's own button: the pill's menu, there.
    mainButton.showMenu = { [weak self] in
      guard let self else { return false }
      return AccessibilityFixes.showContextMenu(of: self, at: self.mainButton)
    }
    countButton.press = { [weak self] in self?.toggleOpen() }
    closeButton.press = { [weak self] in self?.close() }
    closeButton.label = "Close page"
    sideButton.press = { [weak self] in self?.openSide() }
    addGestureRecognizer(TitlebarClickClaim(target: nil, action: nil))
    tip = ToolTip(on: self, app: app) { [weak self] in
      guard let self, self.iconOnly else { return [] }
      return [DewToolTip(self.look.title)]
    }
    tip?.showWhen = { [weak self] in self?.shownOnScreen ?? false }
    closeTip = ToolTip(on: closeButton, app: app) { [DewToolTip("Close page")] }
    closeTip?.showWhen = { [weak self] in (self?.shownOnScreen ?? false) && !(self?.closeButton.isHidden ?? true) }
    Pointer.button(self) { true }
    // A new Text size: the title, count and emoji measured again.
    DewType.observe(self) { [weak self] in self?.needsLayout = true }
    observe()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// A pair shrunk to icons: each favicon's tile (21 pt, the favicon 3 pt in), the two 1 pt apart, and the pill's width
  /// round them (`StripPills` gives a pair no less).
  static let iconPairTile: CGFloat = 21
  static let iconPairWidth: CGFloat = 2 * iconPairTile + 1 + 12
  override var isFlipped: Bool { true }
  override var clipsToBounds: Bool { get { false } set {} }
  override var mouseDownCanMoveWindow: Bool { false }
  override func isAccessibilityElement() -> Bool { false }
  /// Its press is its own, not its label's or icon's (a rename field takes its own clicks).
  override func hitTest(_ point: NSPoint) -> NSView? {
    // The carried copy over the rows takes no pointer: the press stays the pill it started on.
    guard !isHidden, !lifted, let superview else { return nil }
    let local = convert(point, from: superview)
    if let field = renameField, field.frame.contains(local) { return field }
    return bounds.contains(local) ? self : nil
  }

  private func observe() {
    observation?.cancel()
    ViewAnchors.anchor(self, "strip.pill.\(entry.id.uuidString)")
    // A folder's own pill is where a page dropped on it goes in (`FolderIconAnchors`); the carried copy isn't.
    if let folder, !lifted, kind == .strip { dropIn.show(folder.id) }
    observation = StateObservation(value: { [weak self] in self?.readLook() ?? Look() }, changed: { [weak self] _ in
      guard let self else { return }
      self.apply(self.readLook())
    })
    apply(readLook())
  }

  // MARK: What it stands for

  private var folder: PageFolder? { if case .item(.folder(let f, _)) = entry.kind { return f } else { return nil } }
  /// The page it stands for (with its subpages); nil for a folder.
  private var page: BrowserTab? {
    switch entry.kind {
    case .item(let item): return item.rootPage
    case .member(let tab, _, _, _): return tab
    }
  }
  private var subpages: [BrowserTab] {
    switch entry.kind {
    case .item(.page(_, let subs)), .item(.side(_, let subs)), .item(.pinned(_, let subs)), .member(_, let subs, _, _): return subs
    default: return []
    }
  }
  private var drawerOpen: Bool { app.sidebar.stripDropDown == entry.id }

  /// The pages shown (Main's, the split screen's) inside it.
  private func shownPage() -> BrowserTab? {
    let ws = app.currentWorkspace
    let shown = [ws?.primaryTab, ws?.secondaryTab].compactMap { $0 }
    return entry.pages.first { page in shown.contains { $0 === page } }
  }

  private func readLook() -> Look {
    var l = Look()
    let shown = shownPage()
    l.shownPage = shown.map(ObjectIdentifier.init)
    if let folder {
      l.isFolder = true
      l.title = shown.map { "\(folder.displayName) · \($0.titleForTabRow)" } ?? folder.displayName
      if shown != nil { l.ownName = folder.displayName }
      l.accessibleTitle = "Folder \(l.title), \(entry.pages.count) pages"
      l.folderIcon = folder.icon
      l.iconPage = shown
      // The count from before a drop while its page is on its way into the icon (`FolderDropIn.shownCount`).
      l.count = FolderDropIn.shownCount(entry.pages.count, of: folder.id, app)
      l.landings = FolderDropIn.landings(of: folder.id, app)
      // An empty folder says so by having no count (a "⌄ 0" badge is an empty part).
      l.hasCount = l.count > 0
      l.renaming = app.sidebar.renamingFolderItemID == folder.id
      l.pickerShown = app.sidebar.iconPickerItemID == folder.id
    } else if let page {
      l.title = (shown ?? page).titleForTabRow
      if case .item(.pinned) = entry.kind {
        l.pinnedIcon = true
        l.accessibleTitle = "Pinned page \(l.title)"
      } else {
        l.pinnedPage = page.pinned
        l.accessibleTitle = page.pinned ? "Pinned page \(l.title)" : l.title
      }
      l.iconPage = shown ?? page
      l.count = subpages.count
      let isSub: Bool = { if case .member(_, _, _, true) = entry.kind { return true } else { return false } }()
      l.hasCount = !subpages.isEmpty && !isSub && kind != .drawer
      l.renaming = app.sidebar.renamingTabID == page.id
      if !page.displayInSideView, let side = page.workspace?.attachedSide(of: page) {
        l.side = side
        l.sideTitle = side.titleForTabRow
        if let ws = page.workspace {
          l.sideLit = app.splitScreenShowsSideTab && ws.secondaryTab === side && ws.liveState.focusedOn == .secondary
        }
      }
    }
    l.chevron = drawerOpen ? "chevron.up" : "chevron.down"
    // Held lit by what's dragged, as the column's held rows (`TabDragSession.folderTarget`, `attachTarget`).
    if let held = drag.heldFolder { l.dropIn = folder === held }
    if let taking = drag.slotFolder, let folder { l.slotIn = folder === taking }
    if let held = drag.heldPage, held === page, drag.pageDropOffer == nil { l.foldTarget = true }
    // Clear hovered: a pill whose pages it would close strikes through, as the column's rows do. Only such a pill reads
    // the hover (`TabRow.cleanUpStrikes`): its pages' pins and places first.
    let closes = folder != nil ? entry.pages : page.map { [$0] } ?? []
    l.struck = !closes.isEmpty && closes.allSatisfy(PinnedSection.closedByClear) && app.sidebar.hoveringCleanUp
    l.selectedTint = StripColors.selected(app)
    l.hoverTint = StripColors.hover(app)
    l.accent = app.palette.accent
    l.accentAlt = app.palette.accentAlt
    return l
  }

  private func apply(_ new: Look) {
    guard new != look else { return }
    let renamingChanged = new.renaming != look.renaming
    look = new
    title.stringValue = new.title
    sideTitle.stringValue = new.sideTitle
    // The pages it has: what a drop adds shows once it has landed (a selection adds several, a page of its own none).
    count.stringValue = "\(new.count)"
    mainButton.label = new.accessibleTitle
    mainButton.selected = new.shownPage != nil
    countButton.label = new.isFolder ? "Show the folder's pages" : "Show its subpages"
    sideButton.label = "Side page \(new.sideTitle)"
    let emojiIcon = new.isFolder && new.folderIcon.map(Self.isEmoji) == true
    emoji.stringValue = emojiIcon ? (new.folderIcon ?? "") : ""
    if renamingChanged { syncRename() }
    if let folder {
      iconPicker.update(anchor: self, id: folder.id, app: app, selected: { [weak folder] in folder?.icon }) { [weak self] icon in
        guard let self, let folder = self.folder else { return }
        self.app.actions.setIcon(icon, for: folder)
      }
    }
    needsLayout = true
  }

  static func isEmoji(_ icon: String) -> Bool {
    !icon.isEmpty && (icon.unicodeScalars.first?.properties.isEmojiPresentation == true || icon.count == 1)
  }

  /// Its count as it reads (the strip's E2E).
  var countText: String { count.stringValue }

  func setWidth(_ width: CGFloat, iconOnly: Bool) {
    guard iconOnly != self.iconOnly else { return }
    self.iconOnly = iconOnly
    needsLayout = true
  }

  /// A page's own pill (not a folder's) closes it.
  private var closablePage: BrowserTab? { folder != nil ? nil : (shownPage() ?? page) }

  /// Opens or closes its drawer.
  private func toggleOpen() {
    app.sidebar.stripDropDown = drawerOpen ? nil : entry.id
  }

  /// A page's pill goes to the page shown in it (its own, or the subpage you were on); a folder's opens its drawer, or
  /// goes to its page you were on.
  private func open() {
    if folder != nil {
      if let page = shownPage(), !drawerOpen { app.actions.goToTab(page) } else { toggleOpen() }
    } else if let tab = shownPage() ?? page {
      app.actions.goToTab(tab)
    }
  }

  private func openSide() {
    if let side = look.side { app.actions.goToTab(side) }
  }

  private func close() {
    if let page = closablePage { app.markDoneByPointer([page]) }
  }

  func resetHover() {
    hovering = false
  }

  // MARK: Rename (Return or a click away renames, Esc cancels)

  private func syncRename() {
    guard look.renaming, window != nil else {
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
    let field = SidebarNSTextField(fieldSize: 13,
                                   autoFocus: !focusesNow, accent: app.palette.accent)
    field.endsOnClickAway = true
    field.drawsBackground = false
    field.isBezeled = false
    field.isBordered = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.placeholderString = look.isFolder ? PageFolder.defaultName : nil
    renameText = folder?.name ?? page?.overriddenTitle ?? page?.titleForTabRow ?? ""
    field.stringValue = renameText
    field.delegate = self
    addSubview(field)
    renameField = field
    needsLayout = true
    if focusesNow { RenameFocus.focusNow(field) }
  }

  private func commitRename(_ text: String) {
    RenameFocus.session &+= 1
    if let folder {
      app.actions.renameFolder(folder, as: text)
    } else if let page {
      app.actions.renameTab(page, as: text.trimmingCharacters(in: .whitespaces))
    }
    endRename()
  }

  private func endRename() {
    let app = self.app
    DispatchQueue.main.async {
      app.sidebar.renamingTabID = nil
      app.sidebar.renamingFolderItemID = nil
    }
  }

  func controlTextDidChange(_ notification: Notification) {
    renameText = (notification.object as? NSTextField)?.stringValue ?? renameText
  }

  /// A click away keeps what was typed, as Return does.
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
      endRename()
      return true
    default:
      return false
    }
  }

  // MARK: Layout

  private static func showSymbol(_ name: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, in box: CGRect,
                                 layer: CALayer, appearance: NSAppearance, scale: CGFloat) {
    guard let rendered = SymbolImages.image(name, pointSize: size, weight: weight, color: color, appearance: appearance, scale: scale) else {
      layer.isHidden = true
      return
    }
    layer.isHidden = false
    layer.frame = CGRect(origin: rendered.origin(centeredIn: box, scale: scale), size: rendered.size)
    rendered.apply(to: layer)
  }

  /// A symbol's own width at that size and weight.
  static func symbolWidth(_ name: String, size: CGFloat, weight: NSFont.Weight, appearance: NSAppearance, scale: CGFloat) -> CGFloat {
    SymbolImages.image(name, pointSize: size, weight: weight, color: .labelColor, appearance: appearance, scale: scale)?.size.width ?? size
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    syncRename()
  }

  override func layout() {
    super.layout()
    let l = look
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let selected = l.shownPage != nil
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.masksToBounds = false
    fill.frame = bounds
    // At rest a page's and a folder's pill alike: no fill, a 1 pt hairline (design rule G7, primary 6 %), so the even slots read as
    // pills; a folder says what it is by its icon and count, never by more weight.
    // A pair: two tiles, titled when there's room; shrunk to icons, its two favicons side by side, attached (`iconPair`).
    let pairedLook = l.side != nil
    // A pair at rest: the faint outer pill holding its two tiles (the column's), not the even slot's hairline.
    let color: NSColor = selected ? l.selectedTint : hovering ? l.hoverTint : pairedLook ? NSColor.labelColor.opacity(0.05) : .clear
    fill.backgroundColor = color.cgColor(in: appearance)
    let raised = (selected || hovering) && !pressed && !l.dropIn && !l.foldTarget && !l.slotIn
    let dark = ColorMath.isDark(appearance)
    keyEdge.update(rect: bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: dark, isOn: raised, scale: scale, darkFoot: true)
    emboss.update(rect: bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: dark, isOn: raised, scale: scale)
    edge.isHidden = l.dropIn || l.foldTarget || l.slotIn || raised || iconOnly && l.pinnedPage || pairedLook
    if !edge.isHidden {
      edge.frame = bounds
      let r = Metrics.tabRowCornerRadius - 0.5
      edge.path = CGPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), cornerWidth: r, cornerHeight: r, transform: nil)
      edge.strokeColor = NSColor.labelColor.opacity(0.06).cgColor(in: appearance)
    }
    // Carried: on the frame's color, the row card's shadow (labelColor 20 %, blur 3, no offset).
    layer?.backgroundColor = lifted ? app.palette.background.cgColor(in: appearance) : nil
    layer?.cornerRadius = lifted ? Metrics.tabRowCornerRadius : 0
    layer?.cornerCurve = .continuous
    layer?.shadowColor = lifted ? NSColor.labelColor.cgColor(in: appearance) : nil
    layer?.shadowOpacity = lifted ? 0.2 : 0
    layer?.shadowRadius = 3
    layer?.shadowOffset = .zero
    CATransaction.commit()
    let paired = l.side != nil && !iconOnly
    // Shrunk to icons, a pair still shows it has one (2026-12-04): both favicons, attached (`StripPills` gives it
    // `iconPairWidth`).
    let iconPair = l.side != nil && iconOnly
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    heldEdge.update(l.dropIn || l.foldTarget, in: bounds, accent: l.accent, appearance: appearance)
    CATransaction.commit()
    slotEdge.isHidden = !l.slotIn
    slotEdge.frame = bounds
    slotEdge.accent = l.accent
    slotEdge.lit = true
    // The icon: the favicon (15 pt) of the page it stands for, or a folder's symbol (16 pt box), or its page shown while
    // it's an icon.
    let padding: CGFloat = iconOnly ? 0 : 9
    let iconBox: CGFloat = l.foldTarget || l.isFolder && !(iconOnly && l.iconPage != nil) ? 16 : 15
    let pairStart = ((bounds.width - (2 * Self.iconPairTile + 1)) / 2).rounded()
    let iconX = iconPair ? pairStart + 3 : iconOnly ? ((bounds.width - iconBox) / 2).rounded() : padding
    let iconRect = CGRect(x: iconX, y: ((bounds.height - iconBox) / 2).rounded(), width: iconBox, height: iconBox)
    // Held for a folder (`foldTarget`), a page's icon is the new folder's already.
    let folderSymbol = l.foldTarget || l.isFolder && !(iconOnly && l.iconPage != nil)
    favicon.isHidden = folderSymbol
    if !folderSymbol {
      favicon.tab = l.iconPage
      favicon.frame = iconRect
    }
    let emojiIcon = folderSymbol && l.folderIcon.map(Self.isEmoji) == true
    dropIn.anchor.frame = iconRect
    emoji.isHidden = !emojiIcon
    symbol.isHidden = !folderSymbol || emojiIcon
    if folderSymbol && !emojiIcon {
      let name = l.folderIcon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil ? nil : $0 } ?? PageFolder.defaultSymbol
      Self.showSymbol(name, size: 13, weight: .medium, color: l.accent, in: iconRect, layer: symbol, appearance: appearance, scale: scale)
    }
    // The trailing part: the ▾ count, or (hovered, no count, not a pair) the close.
    var trailing = bounds.width - padding
    let showsCount = !iconOnly && l.hasCount
    let showsClose = !iconOnly && !l.hasCount && !paired && hovering && closablePage != nil
    capsule.isHidden = !showsCount
    chevron.isHidden = !showsCount
    count.isHidden = !showsCount || l.renaming
    countButton.isHidden = !showsCount
    closeGlyph.isHidden = !showsClose
    closeButton.isHidden = !showsClose
    if showsCount {
      // Chevron, then count, 2 apart, 5 pt in on each side. Short of room for the title (design rule W10: the hint gives way
      // first), the count alone: a narrow pill's title was cut to "YouT…" beside a roomy "⌄ 5".
      let textWidth = ceil(count.intrinsicContentSize.width) - 4
      let fullChevron = Self.symbolWidth(l.chevron, size: 8, weight: .bold, appearance: appearance, scale: scale)
      let titleStart = iconRect.maxX + 6
      // A folder showing a page: its own name is what the chevron gives way to, and the page's title after "·" is cut
      // short first. The chevron says the pill opens, as the column's folder row's caret does (measured
      // against the whole title, which hardly ever fits, a folder's pill showed its count and never a chevron).
      let titleNeeds = l.renaming ? 0 : l.ownName.map { ceil(($0 as NSString).size(withAttributes: [.font: title.font ?? DewType.font(13)]).width) }
        ?? ceil(title.intrinsicContentSize.width) - 4
      let roomWithChevron = trailing - (5 + fullChevron + 2 + textWidth + 5) - 2 - 6 - titleStart
      let compact = titleNeeds > roomWithChevron
      let chevronWidth = compact ? 0 : fullChevron
      let width = compact ? 5 + textWidth + 5 : 5 + chevronWidth + 2 + textWidth + 5
      let rect = CGRect(x: trailing - width, y: ((bounds.height - 18) / 2).rounded(), width: width, height: 18)
      capsule.frame = rect
      capsule.cornerRadius = Metrics.tabActionCornerRadius
      capsule.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
      chevron.isHidden = compact
      if !compact {
        Self.showSymbol(l.chevron, size: 8, weight: .bold, color: .labelColor,
                        in: CGRect(x: rect.minX + 5, y: rect.minY, width: chevronWidth, height: rect.height), layer: chevron,
                        appearance: appearance, scale: scale)
      }
      countButton.frame = rect
      trailing = rect.minX - 2
      let h = ceil(count.intrinsicContentSize.height)
      let w = ceil(count.intrinsicContentSize.width)
      count.frame = CGRect(x: rect.maxX - 5 - w + 2, y: ((bounds.height - h) / 2).rounded(), width: w, height: h)
    }
    if showsClose {
      let w = Self.symbolWidth("xmark", size: 9, weight: .bold, appearance: appearance, scale: scale)
      let rect = CGRect(x: trailing - w, y: 0, width: w, height: bounds.height)
      Self.showSymbol("xmark", size: 9, weight: .bold, color: .secondaryLabelColor, in: rect, layer: closeGlyph,
                      appearance: appearance, scale: scale)
      closeButton.frame = rect
      trailing = rect.minX - 4
    }
    pin.isHidden = !(l.pinnedPage || l.pinnedIcon && iconOnly)
    if !pin.isHidden, iconOnly {
      // The pinned icon pill's mark: a 7 pt pin tucked into its top-right corner, clear of the 15 pt favicon's middle.
      Self.showSymbol("dew.pin.fill", size: 7, weight: .semibold, color: .secondaryLabelColor,
                      in: CGRect(x: bounds.width - 12, y: 2, width: 10, height: 10), layer: pin, appearance: appearance, scale: scale)
    } else if !pin.isHidden {
      let w = Self.symbolWidth("dew.pin.fill", size: 9, weight: .regular, appearance: appearance, scale: scale)
      let rect = CGRect(x: trailing - w, y: 0, width: w, height: bounds.height)
      Self.showSymbol("dew.pin.fill", size: 9, weight: .regular, color: .secondaryLabelColor, in: rect, layer: pin,
                      appearance: appearance, scale: scale)
      trailing = rect.minX - 6
    }
    trailing -= 6
    if emojiIcon {
      let h = ceil(emoji.intrinsicContentSize.height)
      emoji.frame = CGRect(x: iconRect.midX - 10, y: ((bounds.height - h) / 2).rounded(), width: 20, height: h)
      emoji.alignment = .center
    }
    // A pair: the main page's half, a rule, the side page's half.
    pairRule.isHidden = !paired
    sideFavicon.isHidden = !(paired || iconPair)
    sideTitle.isHidden = !paired
    sideButton.isHidden = !(paired || iconPair)
    var titleEnd = trailing
    mainTile.isHidden = !(paired || iconPair)
    sideTile.isHidden = !(paired || iconPair)
    pairRule.isHidden = true
    if iconPair {
      // Two 21 pt tiles 1 pt apart, each round its favicon, centered: the pair at a glance.
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      let side = Self.iconPairTile
      let y = ((bounds.height - side) / 2).rounded()
      mainTile.frame = CGRect(x: pairStart, y: y, width: side, height: side)
      sideTile.frame = CGRect(x: pairStart + side + 1, y: y, width: side, height: side)
      let faint = NSColor.labelColor.opacity(0.06)
      for (tile, lit, tint) in [(mainTile, selected && !l.sideLit, l.accent), (sideTile, selected && l.sideLit, l.accentAlt)] {
        tile.cornerRadius = 6
        tile.backgroundColor = (lit ? tint.opacity(0.25) : faint).cgColor(in: appearance)
      }
      CATransaction.commit()
      sideFavicon.tab = l.side
      sideFavicon.frame = CGRect(x: sideTile.frame.minX + 3, y: iconRect.minY, width: 15, height: 15)
      sideButton.frame = CGRect(x: sideTile.frame.minX, y: 0, width: bounds.width - sideTile.frame.minX, height: bounds.height)
    } else if paired {
      let mid = (bounds.width / 2).rounded()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      let inset: CGFloat = 3, gap: CGFloat = 4
      let tileHeight = bounds.height - 2 * inset
      mainTile.frame = CGRect(x: inset, y: inset, width: max(0, mid - gap / 2 - inset), height: tileHeight)
      sideTile.frame = CGRect(x: mid + gap / 2, y: inset, width: max(0, bounds.width - inset - mid - gap / 2), height: tileHeight)
      let tileRadius = Metrics.tabRowCornerRadius - inset
      let faint = NSColor.labelColor.opacity(0.06)
      let mainLit = selected && !l.sideLit
      let sideLit = selected && l.sideLit
      for (tile, lit, tint) in [(mainTile, mainLit, l.accent), (sideTile, sideLit, l.accentAlt)] {
        tile.cornerRadius = tileRadius
        tile.backgroundColor = (lit ? tint.opacity(0.25) : faint).cgColor(in: appearance)
      }
      CATransaction.commit()
      let sideIcon = CGRect(x: mid + gap / 2 + 6, y: iconRect.minY, width: 15, height: 15)
      sideFavicon.tab = l.side
      sideFavicon.frame = sideIcon
      let h = ceil(sideTitle.intrinsicContentSize.height)
      sideTitle.frame = CGRect(x: sideIcon.maxX + 4, y: ((bounds.height - h) / 2).rounded(), width: max(0, trailing - sideIcon.maxX - 4), height: h)
      sideButton.frame = CGRect(x: mid, y: 0, width: bounds.width - mid, height: bounds.height)
      titleEnd = mid - 6
    }
    title.isHidden = iconOnly || l.renaming
    if !iconOnly {
      let x = iconRect.maxX + 6
      let h = ceil(title.intrinsicContentSize.height)
      title.frame = CGRect(x: x - 2, y: ((bounds.height - h) / 2).rounded(), width: max(0, titleEnd - x) + 4, height: h)
      renameField?.frame = CGRect(x: x - 2, y: ((bounds.height - 16) / 2).rounded(), width: max(0, titleEnd - x) + 4, height: 16)
    }
    // As the page row draws it: across the title's own text (not past it), secondary, the title at half.
    strike.update(l.struck && !iconOnly && !lifted && !l.renaming, over: title, color: .secondaryLabelColor, appearance: appearance,
                  textWidth: min(title.frame.width, ceil(title.intrinsicContentSize.width)))
    mainButton.frame = CGRect(x: 0, y: 0, width: paired ? (bounds.width / 2).rounded() : iconPair ? sideTile.frame.minX
                                : showsCount ? countButton.frame.minX : bounds.width, height: bounds.height)
    // A page landed in this folder's pill: its icon's one bounce and the pill's one glow, as the column's closed folder
    // row plays them.
    if l.isFolder, !lifted {
      let bounce: CALayer = emojiIcon ? emoji.layer ?? symbol : folderSymbol ? symbol : favicon.layer ?? symbol
      dropIn.update(landings: l.landings, bounce: bounce, pill: Shapes.continuous(bounds, radius: Metrics.tabRowCornerRadius),
                    in: bounds, color: l.accent, appearance: appearance)
    }
  }

  // MARK: Pointer

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// Lit from the row's hit test (`StripPills.syncHover`): a scroll or a glide moved it under or off a still pointer.
  func setHover(_ on: Bool) { hovering = on }

  // Pointer action: none — the hover look (only if the pointer really is on it: an enter can come late, after a scroll).
  // In a row, the row reads it from the pointer for every pill (`StripPills.syncHover`); a lone pill (lifted, carried)
  // reads its own.
  override func mouseEntered(with event: NSEvent) {
    if let owner { owner.syncHover() } else { hovering = StripPointer.isOver(self, hit: StripPointer.hit(in: window)) }
  }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) {
    if let owner { owner.syncHover() } else { hovering = false }
  }

  /// The click that makes the window key also presses the pill, and that press drags too, as the list's page row does
  /// (`TabRow.acceptsFirstMouse`: since macOS 15 a system button takes the activating click; a press that wouldn't
  /// drag read as drag and drop not working).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    activating.accepted(event, in: window)
    return true
  }
  /// That press: a pair's side half starts no drag from it (`StripPills.pressDragged`).
  private var activating = StripActivatingPress()

  // Pointer action: strip-pill-open, strip-pill-drag, strip-pill-drag-split
  override func mouseDown(with event: NSEvent) {
    pressed = true
    activating.down(event)
    owner?.pressDown(self, entry: entry, event, activating: activating.isActivating)
  }

  // Pointer action: strip-pill-drag, strip-pill-drag-split
  override func mouseDragged(with event: NSEvent) {
    if pressed, !bounds.contains(convert(event.locationInWindow, from: nil)) { pressed = false }
    guard look.renaming == false else { return }
    if owner?.pressDragged(self, event) == true { pressed = false }
  }

  // Pointer action: strip-pill-open, strip-pill-drag
  override func mouseUp(with event: NSEvent) {
    let wasPressed = pressed
    pressed = false
    if owner?.pressUp(self, event) == true { return }
    guard wasPressed else { return }
    let point = convert(event.locationInWindow, from: nil)
    if !countButton.isHidden, countButton.frame.contains(point) {
      toggleOpen()
    } else if !closeButton.isHidden, closeButton.frame.contains(point) {
      close()
    } else if !sideButton.isHidden, sideButton.frame.contains(point) {
      openSide()
    } else {
      open()
    }
  }

  /// The list's own menus: a page's row menu (`TabRowMenu`), a folder's (`FolderMenu`).
  // Pointer action: strip-pill-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    if let folder { return Menus.menu(FolderMenu.items(for: folder, app: app)) }
    if let page { return Menus.menu(TabRowMenu.items(for: page, app: app)) }
    return nil
  }

  override func accessibilityPerformShowMenu() -> Bool { AccessibilityFixes.showContextMenu(of: self) }

  /// One of the pill's buttons as VoiceOver has it: takes no clicks (the pill does).
  final class AXButton: NSView {
    var label = ""
    var selected = false
    var press: (() -> Void)?
    var showMenu: (() -> Bool)?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func accessibilityPerformShowMenu() -> Bool { showMenu?() ?? false }
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
      selector == #selector(accessibilityPerformShowMenu) ? showMenu != nil : super.isAccessibilitySelectorAllowed(selector)
    }
    override func isAccessibilityElement() -> Bool { !isHidden }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { label }
    override func isAccessibilitySelected() -> Bool { selected }
    override func accessibilityPerformPress() -> Bool { press?(); return true }
  }
}

extension StripPill {
  /// The chevron drawn beside the count (its symbol, and where it is in the window), for the strip's E2E; nil while
  /// none is drawn.
  var chevronForTesting: (symbol: String, frame: NSRect)? {
    guard !chevron.isHidden, !capsule.isHidden, !isHiddenOrHasHiddenAncestor else { return nil }
    return (look.chevron, convert(chevron.frame, to: nil))
  }

  /// The count's capsule in the window, for the strip's E2E; nil with no count.
  var countFrameForTesting: NSRect? { capsule.isHidden || isHiddenOrHasHiddenAncestor ? nil : convert(capsule.frame, to: nil) }
}

/// The strip's symbol drawing, for the views beside the pill.
@MainActor
enum StripPillSymbols {
  static func show(_ name: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, in box: CGRect, layer: CALayer,
                   appearance: NSAppearance, scale: CGFloat) {
    guard let rendered = SymbolImages.image(name, pointSize: size, weight: weight, color: color, appearance: appearance, scale: scale) else {
      layer.isHidden = true
      return
    }
    layer.isHidden = false
    layer.frame = CGRect(origin: rendered.origin(centeredIn: box, scale: scale), size: rendered.size)
    rendered.apply(to: layer)
  }
}
