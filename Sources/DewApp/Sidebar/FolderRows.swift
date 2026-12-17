import AppKit
import CoreImage
import DewCore

/// The carve's blur context (`CardSlice.bakeCarve`). Its first use makes Core Image's Metal context and its blur: about
/// 30 ms on the main thread in a Release build, which fell in the first sidebar layout after setup, in the window's
/// growth to the browser.
/// `warm()` makes them once off the main thread while setup shows.
enum CarveBlurContext {
  nonisolated(unsafe) static let shared: CIContext = {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    return CIContext(options: [.workingColorSpace: srgb, .outputColorSpace: srgb])
  }()

  /// A small blur drawn once with it.
  private static let warmed: Bool = {
    let extent = CGRect(x: 0, y: 0, width: 8, height: 8)
    let image = CIImage(color: .black).cropped(to: extent).applyingGaussianBlur(sigma: 3).cropped(to: extent)
    return shared.createCGImage(image, from: extent) != nil
  }()

  static func warm() {
    DispatchQueue.global(qos: .utility).async { _ = warmed }
  }
}

/// A folder's row (Rows/FolderRowViews.swift's `FolderRowView`, in AppKit): in a 40 pt row, a 36 pt pill that takes half
/// a page's hover tint while hovered (embossed); the folder's icon (open or closed outline in the accent, or its emoji or
/// symbol) in the pages' icon column, turning into the caret (▸ squashed to half width, turned down while open, primary
/// 60 % bold at 85 %) while hovered, as a page's favicon does (`PivotY`); then its name, 13 pt semibold at 85 %, and
/// closed, "· N pages". A click opens or closes it.
///
/// A click bounces it (`BouncyButtonStyle.tab`); a drag of 10 pt picks it up with its pages, its place then a dashed outline,
/// lit where it lands.
///
/// Resting on a closed one shows its peek.
///
/// The ✓ hovered strikes the name through.
///
/// The caret takes its own hover (`tabActionStyle(.icon, hovering:)`: primary 8 % behind it, the glyph at full), the
/// clicks staying the row's. Closed, a page dropped on it goes into its icon (`DropIn`): the icon bounces, the row
/// glows once and "· N pages" rolls up a step once the page is in (`CountRoll`).
///
/// Not built yet: a folder on another folder's card (`Stub`).
@MainActor
final class FolderRow: NSView {
  /// The pointing hand (`Pointer`).
  private var pointer: Pointer?
  private let app: AppState
  private(set) var folder: PageFolder
  private let fill = StillLayer()
  private let emboss = Emboss()
  private let caret: TabActionButton
  private let icon = FolderIcon()
  /// The closed folder's drop-in: its icon's anchor, bounce and the row's glow; and its count's roll.
  private let dropIn = DropIn()
  private let countRoll = CountRoll()
  private let title = Label(labelWithString: "")
  private let count = Label(labelWithString: "")
  private var observation: StateObservation?
  /// The row's peek, beside it while the app shows it (`FolderPeekAnchor`).
  private let peek = FolderPeekPresenter()
  /// Change Icon…'s picker, beside the row.
  private let iconPicker = IconPickerPresenter()
  private var wasCollapsed: Bool?
  /// The icon's column shows the caret (hovered) rather than the icon, as last laid out; nil before the first layout.
  private var caretFace: Bool?
  /// The face turning away (`PivotY.goOut`), drawn until it's edge-on.
  private var leavingFace: NSView?
  private var leavingWork: DispatchWorkItem?
  /// The landings last laid out, and until when the icon's bounce for the last one plays (the icon stays till then, under
  /// the pointer that just let the page go).
  private var laidOutLandings: Int?
  private var bounceUntil: CFTimeInterval = 0
  /// On hover: ⋯ (the folder's menu) and ✓ (mark its pages done); renaming: the field and Save / Cancel.
  private let more: TabActionButton
  private let doneButton: TabActionButton
  private var renameField: SidebarNSTextField?
  /// Its field going while the rename goes on (the row hidden): that end of editing renames nothing.
  private var droppingField = false
  private var renameText = ""
  /// What was typed when the field went mid-rename (the row hidden), and for which folder: the field made when it shows
  /// again starts from it, so the text lives as long as the row.
  private weak var keptRenameOf: PageFolder?
  private var keptRenameText: String?
  private let save = RenameButton()
  private var doneTip: ToolTip?
  private var nameTip: ToolTip?
  private var doneShown: Bool?
  private var moreShown: Bool?
  /// The folder whose ⋯ and ✓ carry their E2E frames now (`.e2eFrame`, while hovered): only while shown.
  private var doneTaggedFor: UUID?
  private var moreTaggedFor: UUID?
  /// Short hover-intent wait before flipping the folder icon to its caret and revealing `⋯` (✓ stays immediate).
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var hoverSettled: Bool { hoverIntent.isActive && hovered }
  private var fastClickMore = false
  private let press = PressBounce.tab
  private var mouseDownPoint: CGPoint?
  private let dropOutline = DropOutline()
  /// Held on by a dragged page (`TabDragSession.folderTarget`): the lit folder card a held page's row shows
  /// (`TabRow.layoutAttachOutline`), made the first time, and its E2E frame.
  private var holdOutline: StillShapeLayer?
  private var holdProbe: ClickThroughView?
  /// The ✓ hovered: the name struck through.
  private var hoveringDone = false
  private let strike = Strikethrough()
  private var shownName: String?
  /// The Text size the name was set at (`DewType.scale`): a new one sets it again.
  private var shownNameScale: CGFloat?
  /// A swipe preview's copy (`WorkspaceColumnPreview`, as `TabRow.drawOnly`): drawn only. It shows the folder as the list
  /// does at rest and takes no part in what the list's own row does for it: no rename field, peek or icon picker (each
  /// would take the keyboard or the key window from the real row's), no hover, pointer, tooltips, menu or UI anchors.
  let drawOnly: Bool

  init(app: AppState, folder: PageFolder, drawOnly: Bool = false) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("folderRow.init", launchTally) }
    self.app = app
    self.folder = folder
    self.drawOnly = drawOnly
    // A draw-only row's buttons take no pointer and have no hover area (`TabActionButton.drawOnly`).
    caret = TabActionButton(symbol: "arrowtriangle.right.fill", managesTransform: false, drawOnly: drawOnly)
    more = TabActionButton(symbol: "ellipsis", rotation: -.pi / 2, drawOnly: drawOnly)
    doneButton = TabActionButton(symbol: "checkmark", drawOnly: drawOnly)
    super.init(frame: .zero)
    if !drawOnly {
      ToolTipLane.mark(self)  // `FolderRowView`'s `.dewToolTipLane()`: its controls' tooltips keep clear of the whole row.
      pointer = Pointer(on: self)
      hoverIntent.onChange = { [weak self] _ in self?.needsLayout = true }
    }
    wantsLayer = true
    fill.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(fill)
    layer?.addSublayer(emboss.light)
    layer?.addSublayer(dropOutline.layer)
    // The caret's box shows its hover; a click on it is the row's (it opens or closes the folder), as is a drag.
    caret.passesClicks = true
    addSubview(caret)
    addSubview(icon)
    dropIn.install(icon: icon, glowBelow: emboss.shadow, in: layer!)
    countRoll.finished = { [weak self] in self?.needsLayout = true }
    for label in [title, count] {
      label.lineBreakMode = .byTruncatingTail
      label.maximumNumberOfLines = 1
      addSubview(label)
    }
    for view in [more, doneButton, save] as [NSView] { addSubview(view) }
    more.setAccessibilityLabel("Folder options")
    more.setAccessibilityIdentifier("folderRow.options")
    doneButton.setAccessibilityLabel("Mark as done")
    doneButton.setAccessibilityIdentifier("folderRow.done")
    more.action = { [weak self] in
      guard let self else { return }
      Menus.menu(FolderMenu.items(for: self.folder, app: self.app)).popUp(positioning: nil, at: CGPoint(x: 0, y: self.more.bounds.maxY + 2),
                                                                                   in: self.more)
    }
    more.opensMenu { [weak self] in self.map { FolderMenu.items(for: $0.folder, app: $0.app) } ?? [] }
    doneButton.action = { [weak self] in
      guard let self else { return }
      self.app.actions.requestMarkFolderAsDone(self.folder)
      // `hoveringDone` back to false after the click.
      self.setHoveringDone(false)
    }
    save.action = { [weak self] in self?.commitRename() }
    defer { observe() }
    guard !drawOnly else { return }
    doneButton.onHover = { [weak self] on in self?.setHoveringDone(on) }
    doneTip = ToolTip(on: doneButton, app: app, text: { "Mark as done" }, side: .trailing)
    // `dewToolTipRowHovered(hovered)`: only while the list has the row under the pointer.
    doneTip?.rowHovered = { [weak self] in self?.hovered }
    // `dewToolTipReveal(folder.displayName, font: .body.weight(.semibold), side: .trailing)`, hidden while it's closed with
    // pages (`dewToolTipsHidden`: the peek names the folder).
    nameTip = ToolTip.reveal(on: title, app: app, text: { [weak self] in self?.folder.displayName ?? "" },
                                 font: { DewType.font(13, weight: .semibold) }, side: .trailing)
    nameTip?.rowHovered = { [weak self] in self?.hovered }
    nameTip?.hiddenWhen = { [weak self] in self.map { $0.folder.isCollapsed && !FolderLayout.pages(in: $0.folder).isEmpty } ?? false }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// To accessibility the row is a button (`folderRow.<id>`) named by the folder's name and its count while it shows,
  /// whose press opens or closes it. Its texts aren't elements of their own; the drawn ⋯ and ✓ and the rename field are
  /// its children.
  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .button }
  override func accessibilityLabel() -> String? {
    [title.stringValue, count.isHidden ? "" : count.attributedStringValue.string].filter { !$0.isEmpty }.joined(separator: ", ")
  }
  override func accessibilityChildren() -> [Any]? {
    let label: [NSView] = [title, count]
    return (super.accessibilityChildren() ?? []).filter { child in !label.contains { AccessibilityFixes.stands(child, for: $0) } }
  }
  override func accessibilityPerformPress() -> Bool {
    click()
    return true
  }

  /// The row's click: it opens or closes.
  private func click() { app.actions.toggleCollapse(folder) }
  /// VoiceOver's "show menu": its context menu.
  override func accessibilityPerformShowMenu() -> Bool { AccessibilityFixes.showContextMenu(of: self) }
  /// A click opens or closes it: VoiceOver says which it is, as the create menu's "+" does.
  override func accessibilityValue() -> Any? { shown.collapsed ? "Collapsed" : "Expanded" }
  /// The value last told to accessibility (`sync`): a change is posted.
  private var toldCollapsed: Bool?

  override func viewDidMoveToWindow() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("folderRow.moveToWindow", launchTally) }
    super.viewDidMoveToWindow()
    if window == nil {
      fastClickMore = false
      hoverIntent.reset()
      peek.close(animated: false)
      peek.forget()
      // `onDisappear`. (A preview's copy never had the ✓ hovered: the list's row may have it.)
      if !drawOnly, app.sidebar.folderButtonHoverID == folder.id { app.sidebar.folderButtonHoverID = nil }
    } else {
      sync()
      needsLayout = true
    }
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


  /// The ✓ hovered: its tooltip, not the peek (`FolderPeek.restedRow`), and the name struck through.
  private func setHoveringDone(_ on: Bool) {
    let was = hoveringDone
    hoveringDone = on
    needsLayout = true
    guard on != was else { return }
    if on {
      app.sidebar.folderButtonHoverID = folder.id
    } else if app.sidebar.folderButtonHoverID == folder.id {
      app.sidebar.folderButtonHoverID = nil
    } else {
      return
    }
    FolderPeek.hoverChanged(app)
  }

  func show(_ folder: PageFolder) {
    guard folder !== self.folder else { return }
    // A reused cell handed another folder with the pointer on the ✓ (`onChange(of: folder.id)`).
    if !drawOnly, app.sidebar.folderButtonHoverID == self.folder.id { app.sidebar.folderButtonHoverID = nil }
    hoveringDone = false
    fastClickMore = false
    hoverIntent.reset()
    doneShown = nil
    moreShown = nil
    self.folder = folder
    wasCollapsed = nil
    caretFace = nil
    laidOutLandings = nil
    bounceUntil = 0
    endLeavingFace()
    // The last folder's incoming face mid-turn: drawn as it is at once.
    for view in [icon, caret] as [NSView] { if let layer = view.layer { PivotY.stop(layer) } }
    observe()
  }

  private func observe() {
    setAccessibilityIdentifier("folderRow.\(folder.id.uuidString)")
    if !drawOnly {
      ViewAnchors.tag(self, "folderRow.\(folder.id.uuidString)")
      for (view, name) in [(caret, "caret"), (icon, "icon")] as [(NSView, String)] {
        ViewAnchors.untag(view)
        ViewAnchors.tag(view, "folderRow.\(name).\(folder.id.uuidString)")
      }
    }
    dropIn.show(folder.id)
    observation?.cancel()
    observation = nil
    shown = Shown(self)
    sync()
    // What the row shows, read here and kept: `layout()` reads only `shown`. The observation on the next
    // turn: a reused cell gets its folder inside the table's layout (`ObserveLater`).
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

  private var hovered: Bool { shown.hovered }

  /// What the row shows (FolderRowView's inputs), read in its observation.
  private struct Shown: Equatable {
    var hovered = false
    /// The dragged folder's row: an outline in its place, lit where it lands.
    var dragged = false
    var dragLit = false
    /// A dragged page held on its row's middle goes into it (`TabDragSession.folderTarget`).
    var holdTarget = false
    var collapsed = false
    var name = ""
    /// Its own name (rename starts from it; Save is Cancel while it's unchanged).
    var rawName = ""
    var icon: String?
    var accent = NSColor.clear
    var frameHighlight = NSColor.clear
    var neutral = false
    /// Pages landed in it (`FolderDropIn.landings`), and the count it shows (`shownCount`: the one from before a page
    /// dropped in, until it's in).
    var landings = 0
    /// A dragged page on its way into its icon (`FolderDropIn`): the icon stays, never the caret.
    var droppingIn = false
    var pages = 0
    var renaming = false
    var peekShown = false
    var pickerShown = false

    init() {}

    @MainActor init(_ row: FolderRow) {
      let app = row.app, folder = row.folder
      hovered = app.sidebar.hoveredFolderItemID == folder.id && !app.sidebar.isDragging
      dragged = app.sidebar.tabDrag.map { $0.draggedFolder === folder } ?? false
      dragLit = dragged && app.sidebar.tabDrag?.draggedPosition != nil
      holdTarget = app.sidebar.tabDrag?.folderTarget === folder
      collapsed = folder.isCollapsed
      name = folder.displayName
      rawName = folder.name
      icon = folder.icon
      accent = app.palette.accent
      frameHighlight = app.palette.frameHighlight
      neutral = app.palette.neutralSelection != nil
      landings = FolderDropIn.landings(of: folder.id, app)
      droppingIn = app.sidebar.dropIn?.itemID == folder.id
      pages = FolderDropIn.shownCount(FolderLayout.pages(in: folder).count, of: folder.id, app)
      renaming = app.sidebar.renamingFolderItemID == folder.id
      peekShown = FolderPeek.isShown(folder.id, app: app)
      pickerShown = app.sidebar.iconPickerItemID == folder.id
      // A preview's copy: the folder at rest (`drawOnly`).
      if row.drawOnly {
        (hovered, dragged, dragLit, holdTarget, renaming, peekShown, pickerShown) = (false, false, false, false, false, false, false)
      }
    }
  }

  private var shown = Shown() {
    // Its tooltips' `rowHovered` reads `shown.hovered`: told as it changes, as TabRow's.
    didSet { if shown.hovered != oldValue.hovered { for tip in [doneTip, nameTip].compactMap({ $0 }) { tip.rowHoveredChanged() } } }
  }

  /// Outside layout, after each change: the peek and Change Icon…'s picker beside the row open or close; the rename's
  /// field comes or goes.
  private func sync() {
    if toldCollapsed != shown.collapsed {
      if toldCollapsed != nil { NSAccessibility.post(element: self, notification: .valueChanged) }
      toldCollapsed = shown.collapsed
    }
    guard !drawOnly else { return }
    hoverIntent.setHovering(shown.hovered && window != nil && !isHiddenOrHasHiddenAncestor)
    peek.update(anchor: self, id: folder.id, isPresented: shown.peekShown, app: app)
    let item = folder
    iconPicker.update(anchor: self, id: item.id, app: app, selected: { [weak item] in item?.icon }, pick: { [weak self, weak item] icon in
      guard let self, let item else { return }
      self.app.actions.setIcon(icon, for: item)
    })
    syncRename()
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("folderRow.layout", launchTally) }
    super.layout()
    peek.follow()
    let shown = self.shown
    let appearance = effectiveAppearance
    let pill = CGRect(x: 0, y: RowSize.pillInset, width: bounds.width, height: RowSize.pill)
    Shapes.fill(fill, pill, radius: Metrics.tabRowCornerRadius)
    // `SidebarTint.headerHover` (Main's color is the accent in every scheme).
    let base = shown.accent
    let hoverTint = shown.neutral ? shown.frameHighlight : base.opacity(0.25 / 3)
    fill.backgroundColor = (hovered ? hoverTint : .clear).cgColor(in: appearance)
    emboss.update(rect: pill, cornerRadius: Metrics.tabRowCornerRadius, dark: ColorMath.isDark(appearance), isOn: hovered)
    // Dragged: the row hidden, a dashed outline in its place, lit where it lands.
    let dragged = shown.dragged
    fill.isHidden = dragged
    if dragged { emboss.shadow.isHidden = true; emboss.light.isHidden = true }
    for view in [icon, caret, title, count] as [NSView] { view.alphaValue = dragged ? 0 : 1 }
    dropOutline.layer.isHidden = !dragged
    if dragged {
      dropOutline.update(pill, in: bounds, color: shown.accent, lit: shown.dragLit, appearance: appearance)
    }
    layoutHoldOutline(pill: pill, appearance: appearance)
    // The icon's column (a page's favicon's): 25 pt after 5 pt of padding, the inner box 5 pt in from the pill's top and
    // bottom. The icon there, the caret instead while hovered (not dragged, renaming or held on by a page).
    let column = CGRect(x: Metrics.tabPadding, y: pill.minY + RowSize.pillPadding, width: RowSize.iconSlot,
                        height: pill.height - 2 * RowSize.pillPadding)
    // Its box (a page caret's 25 × 26 pt) takes the hover: primary 8 % behind it, the glyph from 85 % to full.
    caret.frame = column
    do {
      let collapsed = shown.collapsed
      let animation = wasCollapsed == nil || wasCollapsed == collapsed ? nil : AnimationPolicy.app(.interactiveSpring())
      wasCollapsed = collapsed
      // Squashed to half its width, then turned (the scale inside the rotation).
      let transform = CATransform3DConcat(CATransform3DMakeScale(0.5, 1, 1), CATransform3DMakeRotation(collapsed ? 0 : .pi / 2, 0, 0, 1))
      LayerMotion.replace(caret.glyphLayer, "transform", to: NSValue(caTransform3D: transform), animation: animation)
    }
    // The icon at the favicons' size + 2, centered on whole pixels (it was a pixel high).
    let side = RowSize.favicon + 2
    icon.frame = Pixel.centered(CGSize(width: side, height: side), on: CGPoint(x: column.midX, y: column.midY),
                                   scale: window?.backingScaleFactor ?? 2)
    if let laidOutLandings, shown.landings > laidOutLandings, FolderDropIn.plays(app) {
      let hold = Motion.duration(0.32)
      bounceUntil = CACurrentMediaTime() + hold
      DispatchQueue.main.asyncAfter(deadline: .now() + hold + 0.01) { [weak self] in self?.needsLayout = true }
    }
    laidOutLandings = shown.landings
    let bouncing = CACurrentMediaTime() < bounceUntil
    flipFace(toCaret: hoverSettled && !dragged && !shown.renaming && !shown.holdTarget && !shown.droppingIn && !bouncing)
    caret.isHidden = !(caretFace ?? false) && leavingFace !== caret
    icon.isHidden = (caretFace ?? false) && leavingFace !== icon
    icon.show(icon: shown.icon, fallback: PageFolder.defaultSymbol, tint: shown.accent, open: !shown.collapsed)
    // A page in: the icon's bounce, the row's glow behind its fill.
    dropIn.update(landings: shown.landings, bounce: icon.content, pill: Shapes.continuous(pill, radius: Metrics.tabRowCornerRadius),
                  in: bounds, color: shown.accent, appearance: appearance)
    // ✓ comes at once on hover; ⋯ waits for hover-intent so quick passes stay calm.
    let renaming = shown.renaming
    let showsDone = hovered && !renaming
    let showsMore = hoverSettled && !renaming
    let doneX = pill.maxX - Metrics.tabPadding - RowSize.iconSlot
    doneButton.frame = CGRect(x: doneX, y: column.minY, width: RowSize.iconSlot, height: column.height)
    more.frame = CGRect(x: doneX - RowSize.iconSlot, y: column.minY, width: RowSize.iconSlot, height: column.height)
    doneButton.needsLayout = true
    more.needsLayout = true
    if showsDone != doneShown {
      doneShown = showsDone
      doneButton.isHidden = false
      LayerMotion.set(doneButton.layer!, "opacity", to: showsDone ? 1 : 0, animation: nil)
      LayerMotion.replace(doneButton.layer!, "transform.translation.x", to: showsDone ? 0 : 10, animation: nil)
    }
    if showsMore != moreShown {
      moreShown = showsMore
      more.isHidden = false
      LayerMotion.set(more.layer!, "opacity", to: showsMore ? 1 : 0, animation: nil)
      LayerMotion.replace(more.layer!, "transform.translation.x", to: showsMore ? 0 : 10, animation: nil)
    }
    more.isEnabled = showsMore
    doneButton.isEnabled = showsDone
    if (showsMore ? folder.id : nil) != moreTaggedFor {
      moreTaggedFor = showsMore ? folder.id : nil
      ViewAnchors.untag(more)
      if showsMore { ViewAnchors.tag(more, "folderRow.options.\(folder.id.uuidString)") }
    }
    if (showsDone ? folder.id : nil) != doneTaggedFor {
      doneTaggedFor = showsDone ? folder.id : nil
      ViewAnchors.untag(doneButton)
      if showsDone { ViewAnchors.tag(doneButton, "folderRow.done.\(folder.id.uuidString)") }
    }
    // The name and, closed, its count (or, renaming, the field and Save / Cancel).
    let actionsWidth: CGFloat = showsDone ? RowSize.iconSlot * 2 : 0
    let textX = column.maxX + Metrics.tabPadding
    let available = max(0, pill.maxX - Metrics.tabPadding - textX - actionsWidth)
    updateRename(renaming, x: textX, width: pill.maxX - Metrics.tabPadding - textX, midY: pill.midY)
    if shown.name != shownName || DewType.scale != shownNameScale {
      shownName = shown.name
      shownNameScale = DewType.scale
      title.attributedStringValue = NSAttributedString(string: shown.name, attributes: [.font: DewType.font(13, weight: .semibold),
                                                                                         .foregroundColor: NSColor.labelColor])
    }
    var countWidth: CGFloat = 0
    if shown.collapsed {
      count.isHidden = false
      // The count from before a page dropped in, until it's in (`FolderDropIn.shownCount`); then it rolls up.
      let pages = shown.pages
      countRoll.begin(pages, item: folder.id)
      count.attributedStringValue = countRoll.text(pages, words: true, size: 12, dark: ColorMath.isDark(appearance))
      countWidth = count.intrinsicContentSize.width
    } else {
      count.isHidden = true
    }
    let ts = title.intrinsicContentSize
    let titleWidth = min(ts.width, max(0, available - (countWidth > 0 ? countWidth - 4 + 5 : 0) + 4))
    title.frame = CGRect(x: textX - 2, y: pill.midY - ts.height / 2, width: titleWidth, height: ts.height)
    if strike.bar.superlayer == nil { layer?.addSublayer(strike.bar) }
    title.wantsLayer = true
    // (Dragged: the title stays hidden; the strike's text opacity would show it again, its name in the drop outline.)
    strike.update(hoveringDone && hovered && !renaming, over: title, color: .secondaryLabelColor, baseOpacity: shown.dragged ? 0 : 0.85,
                  appearance: appearance)
    if countWidth > 0 {
      let cs = count.intrinsicContentSize
      count.frame = CGRect(x: title.frame.maxX - 4 + 5, y: pill.midY - cs.height / 2, width: min(cs.width, max(0, pill.maxX - title.frame.maxX)),
                           height: cs.height)
      countRoll.place(on: count, size: 12)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// The click that makes the window key also presses the row, as a system button does since macOS 15
  /// (`allowsWindowActivationEvents`). That press drags too: the folder row drags from it with another of Dew's windows
  /// key and with Dew behind another app (`ui-sidebar-activation`), as its page row does (`TabRow`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: folder-drag
  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if hovered, !shown.renaming, !hoverSettled, more.frame.contains(point) {
      hoverIntent.activateNow()
      layoutSubtreeIfNeeded()
      fastClickMore = true
      mouseDownPoint = nil
      return
    }
    fastClickMore = false
    mouseDownPoint = point
    press.down(self)
  }

  /// 10 pt from where it went down, the folder is picked up with its pages, unless it's being renamed.
  // Pointer action: folder-drag
  override func mouseDragged(with event: NSEvent) {
    press.dragged(event, in: self)
    guard let start = mouseDownPoint, !app.sidebar.isDragging, app.sidebar.renamingFolderItemID != folder.id else { return }
    let at = convert(event.locationInWindow, from: nil)
    if hypot(at.x - start.x, at.y - start.y) >= 10 {
      mouseDownPoint = nil
      press.up(self)
      app.dragController.beginFolderDrag(folder)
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
    press.up(self)
    defer { mouseDownPoint = nil }
    // Each click of a double-click toggles it: a double-click leaves it open or closed as it was (and renames it).
    // Toggled once, a folder renamed open was left closed over its pages.
    guard mouseDownPoint != nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    click()
    // The rename starts as the second click is let go, after its toggle Started on the second press, the name hid and
    // the field came in under the pointer before that press's release, which then missed the row: the double-click
    // toggled it once.
    // Pointer action: folder-double-click
    if event.clickCount >= 2 { app.sidebar.renamingFolderItemID = folder.id }
  }



  /// The icon's column turns between the icon and the caret as a page's slot does (`TabRow.flipSlot`, `PivotY`): the
  /// face before turns away, then the next turns in. None on the row's first layout, a preview's copy, or with
  /// animations off.
  private func flipFace(toCaret: Bool) {
    guard toCaret != caretFace else { return }
    let old = caretFace
    caretFace = toCaret
    endLeavingFace()
    guard old != nil, !drawOnly, AnimationPolicy.app.enabled else { return }
    let out: NSView = toCaret ? icon : caret, into: NSView = toCaret ? caret : icon
    if let layer = out.layer {
      leavingFace = out
      PivotY.goOut(layer, reversed: false)
      let work = DispatchWorkItem { [weak self] in
        self?.endLeavingFace()
        self?.needsLayout = true
      }
      leavingWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + Motion.duration(PivotY.time), execute: work)
    }
    if let layer = into.layer { PivotY.comeIn(layer, reversed: false) }
  }

  private func endLeavingFace() {
    leavingWork?.cancel()
    leavingWork = nil
    if let layer = leavingFace?.layer { PivotY.stop(layer) }
    leavingFace = nil
  }

  /// A dragged page held on this row's middle goes into the folder, shown as a held page's row is: the folder card a
  /// held page's row turns into (`TabRow.layoutAttachOutline`), solid, the accent at 16 % with a 1.5 pt line of it,
  /// over the fill and under the icon and name.
  private func layoutHoldOutline(pill: CGRect, appearance: NSAppearance) {
    let shows = shown.holdTarget
    guard shows || holdOutline != nil else { return }
    let outline = holdOutline ?? {
      let outline = StillShapeLayer()
      outline.lineWidth = 1.5
      outline.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "hidden": NSNull()]
      layer?.insertSublayer(outline, above: emboss.light)
      holdOutline = outline
      return outline
    }()
    outline.isHidden = !shows
    let probe = holdProbe ?? {
      let probe = ClickThroughView()
      addSubview(probe)
      holdProbe = probe
      return probe
    }()
    probe.isHidden = !shows
    if shows {
      probe.frame = pill
      ViewAnchors.tag(probe, "folderRow.holdTarget.\(folder.id.uuidString)")
      outline.frame = bounds
      outline.path = Shapes.continuous(pill.insetBy(dx: 0.75, dy: 0.75), radius: Metrics.tabRowCornerRadius - 0.75)
      outline.fillColor = shown.accent.opacity(0.16).cgColor(in: appearance)
      outline.strokeColor = shown.accent.cgColor(in: appearance)
    } else {
      ViewAnchors.untag(probe)
    }
  }

  /// FolderRowView's rename: the name's field (13 pt semibold, the accent's caret), then Save, or Cancel while it's the
  /// name it had; Return or a click away renames, Esc cancels. The field is made in `syncRename`; layout places it.
  private func updateRename(_ renaming: Bool, x: CGFloat, width: CGFloat, midY: CGFloat) {
    title.isHidden = renaming
    if renaming { count.isHidden = true }
    save.isHidden = !renaming
    guard renaming, let field = renameField else { return }
    save.show(cancel: renameText.trimmingCharacters(in: .whitespaces) == shown.rawName, accent: shown.accent, appearance: effectiveAppearance)
    let saveSize = save.fittingSize
    save.frame = CGRect(x: x + width - saveSize.width, y: midY - saveSize.height / 2, width: saveSize.width, height: saveSize.height)
    let fieldHeight = DewType.height(16)
    field.frame = CGRect(x: x - 2, y: midY - fieldHeight / 2, width: max(0, width - saveSize.width - Metrics.tabPadding + 2),
                         height: fieldHeight)
  }

  /// The rename started or ended (`shown.renaming`): its field comes, from the folder's own name (or what was typed when it
  /// went mid-rename), or goes. Only on a row on screen: a row the table keeps hidden for reuse, still showing this
  /// folder, made a second field, which could take the keys (and was the first one a search of the window found);
  /// hidden, its field goes without ending the rename.
  private func syncRename() {
    guard shown.renaming, window != nil, !isHiddenOrHasHiddenAncestor else {
      if let field = renameField {
        droppingField = shown.renaming
        if shown.renaming {
          keptRenameOf = folder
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
    // The keys at once, not a turn later: a key typed in that turn would run a Dew shortcut (`RenameFocus.focusNow`).
    let focusesNow = RenameFocus.focusesNow(self)
    let field = SidebarNSTextField(fieldSize: 13, weight: .semibold, autoFocus: !focusesNow, accent: app.palette.accent)
    field.endsOnClickAway = true
    field.drawsBackground = false
    field.isBezeled = false
    field.isBordered = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.placeholderString = PageFolder.defaultName
    if keptRenameOf === folder, let kept = keptRenameText {
      renameText = kept
    } else {
      renameText = folder.name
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
    app.actions.renameFolder(folder, as: renameText)
    let app = self.app
    DispatchQueue.main.async { app.sidebar.renamingFolderItemID = nil }
  }

  // Pointer action: folder-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    guard !drawOnly else { return nil }
    return Menus.menu(FolderMenu.items(for: folder, app: app))
  }
}

/// A folder's or divider's icon (`FolderItemIcon`): an emoji a point under the box, the default folder drawn open or
/// closed (`FolderOutline`, stroked 1.3 pt, round) in the tint, else its SF Symbol two points under the box, medium.
@MainActor
final class FolderIcon: NSView {
  private let outline = StillShapeLayer()
  private let glyph = StillLayer()
  /// The drawing, scaled about the icon's middle by a drop-in's bounce (`DropIn`).
  let content = StillLayer()

  override init(frame: NSRect) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("folderIcon.init", launchTally) }
    super.init(frame: frame)
    wantsLayer = true
    outline.fillColor = nil
    outline.lineWidth = 1.3
    outline.lineCap = .round
    outline.lineJoin = .round
    layer?.addSublayer(content)
    for l in [outline, glyph] as [CALayer] { l.actions = ["path": NSNull(), "contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "strokeColor": NSNull()]; content.addSublayer(l) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func show(icon: String?, fallback: String, tint: NSColor?, open: Bool) {
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let size = bounds.width
    let ink = tint ?? .secondaryLabelColor
    content.frame = bounds
    if let icon, IconTextKind.isSingleEmoji(icon) {
      outline.isHidden = true
      if let drawn = IconGlyph.draw(.symbol(icon), .init(color: nil, fontSize: size - 1, size: size, height: size),
                                        cache: nil, offline: true, appearance: appearance, scale: scale) {
        glyph.isHidden = false
        drawn.apply(to: glyph)
        glyph.contentsScale = scale
        glyph.frame = drawn.frame
      }
    } else if icon == nil && fallback == PageFolder.defaultSymbol {
      glyph.isHidden = true
      outline.isHidden = false
      outline.frame = bounds
      outline.path = Self.folderPath(open: open, in: bounds)
      outline.strokeColor = ink.cgColor(in: appearance)
    } else {
      outline.isHidden = true
      if let image = SymbolImages.image(icon ?? fallback, pointSize: size - 2, weight: .medium, color: ink, appearance: appearance, scale: scale) {
        glyph.isHidden = false
        image.apply(to: glyph)
        glyph.bounds = CGRect(origin: .zero, size: image.size)
        glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
      }
    }
  }

  /// `FolderOutline`: in a 17.3 × 13.7 box scaled to fit, y down.
  static func folderPath(open: Bool, in rect: CGRect) -> CGPath {
    let box = CGSize(width: 17.3, height: 13.7)
    let s = min(rect.width / box.width, rect.height / box.height)
    let ox = rect.midX - box.width * s / 2, oy = rect.midY - box.height * s / 2
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
    let path = CGMutablePath()
    if open {
      path.move(to: p(0.7, 11.8))
      path.addLine(to: p(0.7, 2.6))
      path.addQuadCurve(to: p(2.2, 1.1), control: p(0.7, 1.1))
      path.addLine(to: p(5.6, 1.1))
      path.addLine(to: p(7.3, 2.9))
      path.addLine(to: p(13.6, 2.9))
      path.addQuadCurve(to: p(15.1, 4.4), control: p(15.1, 2.9))
      path.addLine(to: p(15.1, 6.6))
      path.move(to: p(1.3, 12.6))
      path.addLine(to: p(3.6, 7.4))
      path.addQuadCurve(to: p(4.6, 6.6), control: p(3.9, 6.6))
      path.addLine(to: p(16.0, 6.6))
      path.addQuadCurve(to: p(16.5, 7.4), control: p(16.8, 6.6))
      path.addLine(to: p(14.4, 12.0))
      path.addQuadCurve(to: p(13.5, 12.6), control: p(14.1, 12.6))
      path.closeSubpath()
    } else {
      path.move(to: p(0.7, 2.6))
      path.addQuadCurve(to: p(2.2, 1.1), control: p(0.7, 1.1))
      path.addLine(to: p(5.6, 1.1))
      path.addLine(to: p(7.3, 2.9))
      path.addLine(to: p(14.6, 2.9))
      path.addQuadCurve(to: p(16.1, 4.4), control: p(16.1, 2.9))
      path.addLine(to: p(16.1, 11.1))
      path.addQuadCurve(to: p(14.6, 12.6), control: p(16.1, 12.6))
      path.addLine(to: p(2.2, 12.6))
      path.addQuadCurve(to: p(0.7, 11.1), control: p(0.7, 12.6))
      path.closeSubpath()
      path.move(to: p(0.7, 4.7))
      path.addLine(to: p(16.1, 4.7))
    }
    return path
  }
}

/// The tinted card behind a folder's pages (`FolderCardSlice`): each row draws its part, from just before the indented
/// pills to the row's right edge, rounded (the pills' corners + 4) at the card's top and bottom; the frame's highlight at
/// 60 %, very slightly carved in: a soft dark line just inside its top and left (black 13 % light / 55 % dark, 3 pt,
/// blurred 1.6, 0.6 right and 1.1 down) and a thin light inside its bottom edge (white to 60 % light / 9 % dark).
///
/// A divider's rows draw their part of its box over it.
@MainActor
final class CardSlice: NSView {
  private let shape = StillShapeLayer()
  /// The carve, baked: the outline's blur drawn once into a picture (no Core Image filter on a card at
  /// rest), drawn again only when the slice's size, its edges, light or dark, or the screen's scale change.
  private let carve = StillLayer()
  private var carveKey: CarveKey?
  private let light = StillGradientLayer()
  private let lightMask = StillShapeLayer()
  private let box = StillShapeLayer()
  /// The card's corner radius; nil: the folder card's (`FolderMetrics.cardCornerRadius`). A well around one row of
  /// tiles takes the pills' (the strip's favorites).
  var cornerRadius: CGFloat?

  /// Whether this slice belongs to a sidebar folder card row and applies `FolderMetrics.cardOuterTop` / `cardOuterBottom`
  /// inside its row bounds. Standalone carved wells (strip favorites, search input, setup preview) keep `false`.
  private let outerMargins: Bool

  init(frame: NSRect = .zero, outerMargins: Bool = false) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cardSlice.init", launchTally) }
    self.outerMargins = outerMargins
    super.init(frame: frame)
    wantsLayer = true
    for l in [shape, carve, light, lightMask, box] as [CALayer] {
      l.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(),
                   "colors": NSNull(), "hidden": NSNull(), "contents": NSNull()]
    }
    layer?.addSublayer(shape)
    layer?.addSublayer(carve)
    light.mask = lightMask
    lightMask.fillColor = nil
    lightMask.lineWidth = 0.75
    lightMask.strokeColor = NSColor.black.cgColor
    layer?.addSublayer(light)
    layer?.addSublayer(box)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  func show(_ edges: SidebarRow.CardEdges, palette: Palette) {
    show(edges, colors: CardColors(palette))
  }

  /// The palette's two colors a card draws with, read where the card's observation reads them.
  struct CardColors: Equatable {
    var accent = NSColor.clear
    var frameHighlight = NSColor.clear
    init() {}
    @MainActor init(_ palette: Palette) {
      accent = palette.accent
      frameHighlight = palette.frameHighlight
    }
  }

  func show(_ edges: SidebarRow.CardEdges, colors: CardColors) {
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let r = cornerRadius ?? FolderMetrics.cardCornerRadius
    let lead = FolderMetrics.indent - FolderMetrics.cardInset + edges.shift
    let outerTop = outerMargins ? edges.outerTop : 0
    let outerBottom = outerMargins ? edges.outerBottom : 0
    let rect = CGRect(x: lead, y: outerTop, width: max(0, bounds.width - lead),
                      height: max(0, bounds.height - outerTop - outerBottom))
    let path = Self.path(rect, top: edges.top ? r : 0, bottom: edges.bottom ? r : 0)
    shape.frame = bounds
    shape.path = path
    shape.fillColor = colors.frameHighlight.opacity(edges.tinted ? 0.6 : 0).cgColor(in: appearance)
    carve.isHidden = !edges.tinted
    light.isHidden = !(edges.tinted && edges.bottom)
    // A divider's box (`DividerBoxMark`): the accent at 5 % (4 % dark), aligned cleanly to the inner pills with equal
    // `FolderMetrics.cardInset` (4 pt) padding on all four sides inside the carved folder card.
    box.isHidden = !(edges.inDivider && edges.tinted)
    if !box.isHidden {
      let br = Metrics.tabRowCornerRadius
      let topInset = (edges.dividerStart ? RowSize.pillInset : 0) + edges.paddingTop
      let bottomInset = (edges.dividerEnd ? RowSize.pillInset : 0) + edges.paddingBottom
      let boxRect = CGRect(x: FolderMetrics.indent, y: topInset, width: max(0, bounds.width - FolderMetrics.indent - FolderMetrics.cardInset),
                           height: max(0, bounds.height - topInset - bottomInset))
      box.frame = bounds
      box.path = Self.path(boxRect, top: edges.dividerStart ? br : 0, bottom: edges.dividerEnd ? br : 0)
      box.fillColor = colors.accent.opacity(dark ? 0.04 : 0.05).cgColor(in: appearance)
    }
    guard edges.tinted else { return }
    // The carve: the shape's outline, 3 pt, its open ends run 8 pt past the row, blurred, nudged, inside the shape only.
    let open: CGFloat = -8
    let outlineRect = CGRect(x: rect.minX, y: rect.minY + (edges.top ? 0 : open), width: rect.width,
                             height: rect.height - (edges.top ? 0 : open) - (edges.bottom ? 0 : open))
    carve.frame = bounds
    let scale = window?.backingScaleFactor ?? 2
    let key = CarveKey(size: bounds.size, top: edges.top, bottom: edges.bottom, outerTop: outerTop, outerBottom: outerBottom,
                       dark: dark, scale: scale)
    if key != carveKey {
      carveKey = key
      carve.contents = Self.bakeCarve(size: bounds.size, scale: scale,
                                      outline: Self.path(outlineRect, top: edges.top ? r : 0, bottom: edges.bottom ? r : 0),
                                      clip: path, ink: NSColor.black.withAlphaComponent(dark ? 0.55 : 0.13).cgColor)
      carve.contentsScale = scale
    }
    // The bottom light: a 0.75 pt line inside the card's bottom edge, from clear at the card's middle to white at its bottom.
    light.frame = rect
    light.colors = [NSColor.white.withAlphaComponent(0).cgColor, NSColor.white.withAlphaComponent(dark ? 0.09 : 0.6).cgColor]
    light.startPoint = CGPoint(x: 0.5, y: 0.5)
    light.endPoint = CGPoint(x: 0.5, y: 1)
    lightMask.frame = light.bounds
    let maskTop: CGFloat = edges.top ? 0.375 : open
    lightMask.path = Self.path(CGRect(x: 0.375, y: maskTop, width: max(0, rect.width - 0.75),
                                      height: max(0, rect.height - 0.375 - maskTop)),
                               top: edges.top ? r - 0.375 : 0, bottom: r - 0.375)
  }

  private struct CarveKey: Equatable {
    var size: CGSize
    var top: Bool
    var bottom: Bool
    var outerTop: CGFloat
    var outerBottom: CGFloat
    var dark: Bool
    var scale: CGFloat
  }

  /// The carve as one picture, in the slice's own top-down points: the outline stroked 3 pt, blurred (`.blur(radius:
  /// 1.6)`: Core Image's Gaussian with the radius as its sigma, see CardShadow), moved (`.offset(x: 0.6, y: 1.1)`, on
  /// whole pixels: 1 right and 1 down at 1x), then cut to the card's shape (`.mask(shape)`, not moved). Pixel sweep, 20
  /// Nov 2026: a Core Graphics shadow blur of twice the radius at the exact offset drew the carve wider and a level
  /// light along the card's top and left edges.
  static func bakeCarve(size: CGSize, scale: CGFloat, outline: CGPath, clip: CGPath, ink: CGColor) -> CGImage? {
    let w = Int((size.width * scale).rounded(.up)), h = Int((size.height * scale).rounded(.up))
    guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    func context() -> CGContext? {
      guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
      // Points, y down (the slice's own coordinates), the picture's first row at its top.
      c.scaleBy(x: scale, y: scale)
      c.translateBy(x: 0, y: size.height)
      c.scaleBy(x: 1, y: -1)
      return c
    }
    // The stroke, moved by the whole-pixel offset (a blur doesn't care whether it moves before or after).
    guard let sharp = context() else { return nil }
    sharp.translateBy(x: (0.6 * scale).rounded() / scale, y: (1.1 * scale).rounded() / scale)
    sharp.addPath(outline)
    sharp.setLineWidth(3)
    sharp.setStrokeColor(ink)
    sharp.strokePath()
    guard let stroke = sharp.makeImage() else { return nil }
    let extent = CGRect(x: 0, y: 0, width: w, height: h)
    let blurred = CIImage(cgImage: stroke).applyingGaussianBlur(sigma: Double(1.6 * scale))
    guard let soft = carveBlurContext.createCGImage(blurred.cropped(to: extent), from: extent), let out = context() else { return nil }
    out.addPath(clip)
    out.clip()
    // Back to the picture's own pixels (rows top-down, as `makeImage` gave them) to draw the blur unscaled.
    out.translateBy(x: 0, y: size.height)
    out.scaleBy(x: 1 / scale, y: -1 / scale)
    out.draw(soft, in: extent)
    return out.makeImage()
  }

  private static var carveBlurContext: CIContext { CarveBlurContext.shared }

  /// A rect with continuous corners only at the top or the bottom, as `UnevenRoundedRectangle(style: .continuous)`: each
  /// corner as `Shapes.continuous` draws it (it reaches 1.52866 × its radius along each edge), a radius too big for
  /// the rect reduced so the corners fit. Pixel sweep, 20 Nov 2026: circular arcs made the card's corners rounder.
  static func path(_ rect: CGRect, top: CGFloat, bottom: CGFloat) -> CGPath {
    let path = CGMutablePath()
    guard rect.width > 0, rect.height > 0 else { return path }
    let k: CGFloat = 1.52866483
    let both = top > 0 && bottom > 0
    let limit = min(rect.width / 2, both ? rect.height / 2 : rect.height) / k
    let t = max(0, min(top, limit)), b = max(0, min(bottom, limit))
    let (minX, minY, maxX, maxY) = (rect.minX, rect.minY, rect.maxX, rect.maxY)
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
    // One corner at `c`, from along `u` (the edge we arrive on, unit vector away from the corner) to along `v`.
    func corner(_ c: CGPoint, _ u: CGVector, _ v: CGVector, _ r: CGFloat) {
      func q(_ a: CGFloat, _ bb: CGFloat) -> CGPoint { p(c.x + (u.dx * a + v.dx * bb) * r, c.y + (u.dy * a + v.dy * bb) * r) }
      guard r > 0 else { path.addLine(to: c); return }
      path.addLine(to: q(k, 0))
      path.addCurve(to: q(0.63149606, 0.07491100), control1: q(1.08849323, 0), control2: q(0.86840689, 0))
      path.addCurve(to: q(0.07491100, 0.63149606), control1: q(0.37282392, 0.16906933), control2: q(0.16906933, 0.37282392))
      path.addCurve(to: q(0, k), control1: q(0, 0.86840689), control2: q(0, 1.08849323))
    }
    path.move(to: p(maxX, (minY + maxY) / 2))
    corner(p(maxX, maxY), CGVector(dx: 0, dy: -1), CGVector(dx: -1, dy: 0), b)
    corner(p(minX, maxY), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: -1), b)
    corner(p(minX, minY), CGVector(dx: 0, dy: 1), CGVector(dx: 1, dy: 0), t)
    corner(p(maxX, minY), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: 1), t)
    path.closeSubpath()
    return path
  }
}

/// A folder on another folder's card, where a dragged folder would land as a divider (`FolderRowView`'s `card`): the
/// card's part behind it, the row indented as the card's pages, with the card's room above its first row and under its
/// last.
@MainActor
final class CardedFolderRow: NSView {
  let row: FolderRow
  private let slice = CardSlice(outerMargins: true)
  private let app: AppState
  private var edges: SidebarRow.CardEdges

  init(app: AppState, row: FolderRow, edges: SidebarRow.CardEdges) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cardedFolder.init", launchTally) }
    self.app = app
    self.row = row
    self.edges = edges
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(slice)
    addSubview(row)
    // The card's colors, read here and kept: `layout()` reads only them.
    colors = CardSlice.CardColors(app.palette)
    colorWatch = StateObservation(value: { [weak self] in self.map { CardSlice.CardColors($0.app.palette) } }, changed: { [weak self] _ in
      guard let self else { return }
      self.colors = CardSlice.CardColors(self.app.palette)
      self.needsLayout = true
    })
  }

  private var colors = CardSlice.CardColors()
  private var colorWatch: StateObservation?

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func show(_ edges: SidebarRow.CardEdges) {
    self.edges = edges
    needsLayout = true
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cardedFolder.layout", launchTally) }
    super.layout()
    slice.frame = bounds
    slice.show(edges, colors: colors)
    row.frame = CGRect(x: FolderMetrics.indent + edges.shift, y: edges.paddingTop,
                       width: max(0, bounds.width - FolderMetrics.indent - edges.shift - FolderMetrics.cardInset),
                       height: max(0, bounds.height - edges.paddingTop - edges.paddingBottom))
  }
}

/// A page on a folder's card (`TabRowCell`'s card padding): the card's part behind it, the row indented a sub-page's
/// indent, 4 pt from the right, with the card's room above its first row and under its last.
@MainActor
final class CardedTabRow: NSView {
  let row: TabRow
  private let slice = CardSlice(outerMargins: true)
  private let app: AppState
  private var edges: SidebarRow.CardEdges

  init(app: AppState, row: TabRow, edges: SidebarRow.CardEdges) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cardedTab.init", launchTally) }
    self.app = app
    self.row = row
    self.edges = edges
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(slice)
    addSubview(row)
    // The card's colors, read here and kept: `layout()` reads only them.
    colors = CardSlice.CardColors(app.palette)
    colorWatch = StateObservation(value: { [weak self] in self.map { CardSlice.CardColors($0.app.palette) } }, changed: { [weak self] _ in
      guard let self else { return }
      self.colors = CardSlice.CardColors(self.app.palette)
      self.needsLayout = true
    })
  }

  private var colors = CardSlice.CardColors()
  private var colorWatch: StateObservation?

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func show(_ edges: SidebarRow.CardEdges) {
    self.edges = edges
    needsLayout = true
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cardedTab.layout", launchTally) }
    super.layout()
    slice.frame = bounds
    slice.show(edges, colors: colors)
    row.frame = CGRect(x: FolderMetrics.indent + edges.shift, y: edges.paddingTop,
                       width: max(0, bounds.width - FolderMetrics.indent - edges.shift - FolderMetrics.cardInset),
                       height: max(0, bounds.height - edges.paddingTop - edges.paddingBottom))
  }
}

extension FolderRow: NSTextFieldDelegate {
  func controlTextDidBeginEditing(_ notification: Notification) {
    RenameFocus.session &+= 1
    (notification.object as? SidebarNSTextField)?.configureEditor()
  }

  func controlTextDidChange(_ notification: Notification) {
    renameText = (notification.object as? NSTextField)?.stringValue ?? renameText
    needsLayout = true
  }

  /// A click away keeps what was typed, as Return does: once the keys have really gone (`RenameFocus.endUnlessRefocused`).
  func controlTextDidEndEditing(_ notification: Notification) {
    guard app.sidebar.renamingFolderItemID == folder.id, !droppingField,
          let field = notification.object as? NSTextField, field === renameField else { return }
    // This session's folder and words, taken now: by the next turn the row may show another folder (reused), and only a
    // session still open for this folder saves (Esc, Return or a newer rename have ended it).
    let app = app, item = folder, text = renameText, session = RenameFocus.session
    RenameFocus.endUnlessRefocused(field) {
      guard RenameFocus.session == session, app.sidebar.renamingFolderItemID == item.id else { return }
      app.actions.renameFolder(item, as: text)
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
      renameText = folder.name
      app.sidebar.renamingFolderItemID = nil
      return true
    default:
      return false
    }
  }
}

/// A row's icon button (DesignSystem/ButtonStyles.swift's `tabActionStyle(.icon)`): 13 pt bold, primary at 60 %, at 85 %
/// until hovered; hovered, on primary 8 % (r6), easing over 0.1 s.
@MainActor
class TabActionButton: NSView {
  var action: (() -> Void)?
  var onHover: ((Bool) -> Void)?
  /// Off: the arrow instead of the pointing hand (`Pointer.button`).
  var isEnabled = true {
    didSet {
      if isEnabled != oldValue {
        syncMovingGlyph()
        Pointer.refresh(self)
      }
    }
  }

  /// Out of the accessibility tree while it isn't drawn (at opacity 0).
  override func isAccessibilityElement() -> Bool { !passesClicks && super.isAccessibilityElement() && AccessibilityFixes.isDrawn(self) }
  /// Only its look (`tabActionStyle` on a row's own image, as a folder's caret): it shows the hover, the row under it
  /// takes the clicks, the drags and the pointer.
  var passesClicks = false
  /// Shown hovered whatever the pointer does (a list it opened is up).
  var forcedHover = false { didSet { if forcedHover != oldValue { setHover(hovering) } } }
  /// A mini-window header button's press (`MiniWindowActionButtonStyle`): the glyph shrinks to this while held and
  /// springs back; nil, no press.
  var pressScale: CGFloat?
  private var pressed = false
  private let symbol: String
  private let rotation: CGFloat
  private let managesTransform: Bool
  let glyph = StillLayer()
  /// The glyph, for a row that turns it itself (a caret).
  var glyphLayer: StillLayer { glyph }
  private(set) var hovering = false
  /// Lit (hovered or forced) as last laid out: only a change of it eases.
  private var shownLit: Bool?
  private var tracking: NSTrackingArea?
  /// A swipe preview's copy (`TabRow.drawOnly`): drawn only, with no pointer and no hover area (the preview never
  /// takes the pointer).
  let drawOnly: Bool

  /// The glyph's size (`.font(.system(size:, weight: .bold))` on the label; 13 pt by the style).
  /// Drawn at the person's Text size (`RowSize.symbol`: half the text's growth).
  var pointSize: CGFloat = 13 { didSet { if pointSize != oldValue { needsLayout = true } } }
  /// The glyph's weight: the style's bold, or the label's own (`.font(.system(size: 13, weight: .semibold))` on the title
  /// pill's extensions puzzle).
  var weight: NSFont.Weight = .bold { didSet { if weight != oldValue { needsLayout = true } } }
  /// The symbol shown (a play button's play / pause).
  var shownSymbol: String { didSet { if shownSymbol != oldValue { needsLayout = true } } }
  /// An icon in place of `shownSymbol` (one of the person's commands on a page row: its row's icon, the one they chose,
  /// an emoji or a drawn one), drawn by `IconGlyph` at the same size, weight and ink, centered on whole pixels. Nil (every
  /// other use): the symbol, as before.
  var iconSpec: IconSpec? { didSet { if iconSpec != oldValue { needsLayout = true } } }
  /// A glyph of Dew's own that moves, in place of `shownSymbol` (Keep loaded's mug: its steam rises while the button is
  /// lit), centered on whole pixels at the same ink; nil: the symbol.
  var movingGlyph: KeepMarkGlyph? {
    didSet {
      guard movingGlyph !== oldValue else { return }
      oldValue?.layer.removeFromSuperlayer()
      if let movingGlyph { glyph.addSublayer(movingGlyph.layer) }
      needsLayout = true
    }
  }

  init(symbol: String, rotation: CGFloat = 0, managesTransform: Bool = true, drawOnly: Bool = false) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("actionButton.init", launchTally) }
    shownSymbol = symbol
    self.symbol = symbol
    self.rotation = rotation
    self.managesTransform = managesTransform
    self.drawOnly = drawOnly
    super.init(frame: .zero)
    if !drawOnly { Pointer.button(self) { [weak self] in self?.isEnabled ?? false } }
    wantsLayer = true
    layer?.cornerRadius = Metrics.tabActionCornerRadius
    layer?.cornerCurve = .continuous
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "transform": NSNull()]
    pressLayer.actions = ["bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(pressLayer)
    pressLayer.addSublayer(glyph)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
  }

  /// Holds the glyph: its press scale, apart from the glyph's own turn or mirror.
  let pressLayer = StillLayer()
  /// The glyph mirrored left to right (`scaleEffect(x: -1)`: the pop-in icon).
  var mirrored = false { didSet { if mirrored != oldValue { needsLayout = true } } }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { isEnabled && !passesClicks ? super.hitTest(point) : nil }

  /// Its glyph and hover fill are resolved for the appearance: drawn again when it changes, so a row doesn't lay all its
  /// buttons out on every layout of its own for this (five buttons a row, many times a second while a page runs).
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidHide() {
    super.viewDidHide()
    setHover(false)
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    syncMovingGlyph()
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { setHover(false) }
    syncMovingGlyph()
  }

  private func syncMovingGlyph() {
    movingGlyph?.set(open: (hovering || forcedHover) && isEnabled && !drawOnly && window != nil && !isHiddenOrHasHiddenAncestor)
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("actionButton.layout", launchTally) }
    super.layout()
    // Unclipped: AppKit's clip (on again once the view is in a window) has Core Animation draw the rounded fill through
    // a mask round the press layer, its continuous corners up to a level off the layer's own rounded background (pixel
    // sweep, test harness: 0 px unclipped, 32-88 px clipped). The glyph sits well inside the box, so the clip cut
    // nothing else.
    if clipsToBounds { clipsToBounds = false }
    let appearance = effectiveAppearance
    let lit = hovering || forcedHover
    // The fill and the glyph's 85 % → 100 % ease over 0.1 s (they were set at once). Only when the
    // hover changed: a theme switch gives the fill its new appearance's color at once (the ease is tied to the hover
    // alone), as does the first layout.
    let litChanged = shownLit.map { $0 != lit } ?? false
    shownLit = lit
    let hoverMotion = litChanged ? AnimationPolicy.app(.easeInOut(duration: 0.1)) : nil
    if let layer {
      LayerMotion.replace(layer, "backgroundColor", to: NSColor.labelColor.opacity(lit ? 0.08 : 0).cgColor(in: appearance), animation: hoverMotion)
    }
    // Not drawn while it has no size or is hidden (a row's actions wait at a zero frame until shown, and select mode's
    // box, the caret and the way back are hidden): their glyphs were most of the 231 symbol renders in the window's first
    // layout (the launch tally, 21 ms). A size, or being shown, lays it out again.
    guard bounds.width > 0, bounds.height > 0, !isHiddenOrHasHiddenAncestor else { return }
    pressLayer.bounds = bounds
    pressLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
    drawGlyph(lit: lit, appearance: appearance, hoverMotion: hoverMotion)
  }

  /// The glyph, at 85 % until hovered (a button with a face of its own draws it itself: the lock).
  func drawGlyph(lit: Bool, appearance: NSAppearance, hoverMotion: Animation?) {
    let scale = window?.backingScaleFactor ?? 2
    if let movingGlyph {
      let side = RowSize.symbol(KeepMarkGlyph.rowSide)
      glyph.contents = nil
      glyph.bounds = CGRect(x: 0, y: 0, width: side, height: side)
      // Centered, then lowered to put its handle's middle on the title's (`KeepMarkGlyph.rowDrop`).
      let placed = Pixel.centered(glyph.bounds.size, on: CGPoint(x: bounds.midX, y: bounds.midY), scale: scale)
      glyph.position = CGPoint(x: placed.midX, y: placed.midY + Pixel.round(KeepMarkGlyph.rowDrop, scale: scale))
      if managesTransform { glyph.setAffineTransform(.identity) }
      movingGlyph.place(glyph.bounds, ink: NSColor.labelColor.opacity(0.6), appearance: appearance, scale: scale)
      syncMovingGlyph()
      LayerMotion.set(glyph, "opacity", to: lit ? 1 : 0.85, animation: hoverMotion)
      return
    }
    if let iconSpec {
      let points = RowSize.symbol(pointSize)
      let style = IconGlyph.Style(color: NSColor.labelColor.opacity(0.6), fontSize: points, weight: weight, size: points + 3,
                                  height: points + 3)
      if let drawn = IconGlyph.draw(iconSpec, style, cache: nil, offline: true, appearance: appearance, scale: scale) {
        drawn.apply(to: glyph)
        glyph.bounds = CGRect(origin: .zero, size: drawn.frame.size)
        let placed = Pixel.centered(drawn.frame.size, on: CGPoint(x: bounds.midX, y: bounds.midY), scale: scale)
        glyph.position = CGPoint(x: placed.midX, y: placed.midY)
      } else {
        glyph.contents = nil
      }
      LayerMotion.set(glyph, "opacity", to: lit ? 1 : 0.85, animation: hoverMotion)
      return
    }
    if let image = SymbolImages.image(shownSymbol, pointSize: RowSize.symbol(pointSize), weight: weight, color: NSColor.labelColor.opacity(0.6), appearance: appearance,
                                     scale: window?.backingScaleFactor ?? 2) {
      image.apply(to: glyph)
      glyph.bounds = CGRect(origin: .zero, size: image.size)
      // Centered on whole pixels: its frame (before any turn or squash, applied about the frame's center afterwards) at
      // a rounded origin; at a half pixel it drew a pixel off and blurred (the row's ⋯ and ✓, a folder's caret).
      let placed = Pixel.centered(image.size, on: CGPoint(x: bounds.midX, y: bounds.midY), scale: window?.backingScaleFactor ?? 2)
      glyph.position = CGPoint(x: placed.midX, y: placed.midY)
      if managesTransform { glyph.setAffineTransform(CGAffineTransform(rotationAngle: rotation).scaledBy(x: mirrored ? -1 : 1, y: 1)) }
      LayerMotion.set(glyph, "opacity", to: lit ? 1 : 0.85, animation: hoverMotion)
    }
  }

  /// Shown unhovered with the pointer still on it (`hovered = false` in a button's action), until it leaves and comes back.
  func resetHover() { setHover(false) }

  override func updateTrackingAreas() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("actionButton.trackingAreas", launchTally) }
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    tracking = nil
    guard !drawOnly else { return }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  private func setHover(_ on: Bool) {
    let changed = on != hovering
    hovering = on
    syncMovingGlyph()
    if changed { onHover?(on) }
    let fade = CATransition()
    fade.duration = AnimationPolicy.app.enabled ? Motion.duration(0.1) : 0
    fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    layer?.add(fade, forKey: "dew.hover")
    needsLayout = true
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { setHover(true) }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { setHover(false) }
  private func setPressed(_ on: Bool) {
    guard let pressScale, on != pressed else { return }
    pressed = on
    let animation = AnimationPolicy.app(on ? .interactiveSpring() : .spring(response: 0.2, dampingFraction: 0.3))
    LayerMotion.set(pressLayer, "transform.scale", to: on ? pressScale : 0.9999, animation: animation)
  }

  /// A menu's button (`RowMenuArea` over a pop-up button): its whole box opens the menu on the press itself, and on a
  /// right-click, as AppKit's pop-up button does.
  var opensMenuOnMouseDown = false {
    didSet { if opensMenuOnMouseDown != oldValue { setAccessibilityRole(opensMenuOnMouseDown ? .popUpButton : .button) } }
  }

  /// The click that makes the window key also presses it (a ⋯ menu too), as a system button does since macOS 15
  /// (`allowsWindowActivationEvents`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  // Pointer action: page-menu, folder-menu
  override func mouseDown(with event: NSEvent) {
    if opensMenuOnMouseDown {
      if isEnabled { action?() }
      return
    }
    setPressed(true)
  }
  // Pointer action: page-menu, folder-menu
  override func rightMouseDown(with event: NSEvent) {
    guard opensMenuOnMouseDown else { return super.rightMouseDown(with: event) }
    if isEnabled { action?() }
  }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) {
    guard !opensMenuOnMouseDown else { return }
    setPressed(bounds.contains(convert(event.locationInWindow, from: nil)))
  }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard !opensMenuOnMouseDown else { return }
    setPressed(false)
    if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }

  /// VoiceOver's press: what a click does.
  override func accessibilityPerformPress() -> Bool {
    guard isEnabled, !passesClicks, let action else { return false }
    action()
    return true
  }

  // MARK: Keyboard (opt in: a card's controls, Full Keyboard Access stops)

  /// A Full Keyboard Access stop (Tab reaches it, Space presses it, a focus ring on it).
  var keyboardFocusable = false
  /// It took or lost keyboard focus.
  var onKeyboardFocus: ((Bool) -> Void)?

  override var acceptsFirstResponder: Bool {
    keyboardFocusable && isEnabled && NSApp.isFullKeyboardAccessEnabled && !Sidebar.isParked(self)
  }
  override var canBecomeKeyView: Bool { acceptsFirstResponder && AccessibilityFixes.isDrawn(self) }
  /// Taken off the focus ring's bottom (the player card's ✕, whose ring must end above the row under it).
  var focusRingBottomInset: CGFloat = 0
  private var focusRingRect: NSRect {
    var rect = bounds
    rect.size.height -= focusRingBottomInset
    if !isFlipped { rect.origin.y += focusRingBottomInset }
    return rect
  }
  override var focusRingMaskBounds: NSRect { focusRingRect }
  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: focusRingRect, xRadius: Metrics.tabActionCornerRadius, yRadius: Metrics.tabActionCornerRadius).fill()
  }

  override func becomeFirstResponder() -> Bool {
    let took = super.becomeFirstResponder()
    if took { onKeyboardFocus?(true) }
    return took
  }

  override func resignFirstResponder() -> Bool {
    let gave = super.resignFirstResponder()
    if gave { onKeyboardFocus?(false) }
    return gave
  }

  override func keyDown(with event: NSEvent) {
    guard keyboardFocusable, event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
          event.isSpaceKey else { return super.keyDown(with: event) }
    if isEnabled { action?() }
  }


}

/// Save / Cancel beside a rename field (Rows/SidebarRowSupport.swift's `SaveFromTextFieldButton` on `.tabRename`): the
/// title on its color at 30 % (50 % hovered), r5, 5 pt above and below; Save in the accent, Cancel in secondary at 50 %.
/// Held, it presses in to 97 % (`setPressed`).
@MainActor
final class RenameButton: NSView {
  var action: (() -> Void)?
  private let label = Label(labelWithString: "Save")
  private var color: NSColor = .labelColor
  private var hovering = false
  /// Held (`StandardButtonStyle`'s `animatableIsPressed`): 97 % and the pressed fill.
  private var pressed = false
  private var tracking: NSTrackingArea?

  override init(frame: NSRect) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("renameButton.init", launchTally) }
    super.init(frame: frame)
    wantsLayer = true
    layer?.cornerRadius = 5
    layer?.cornerCurve = .continuous
    DewType.track(label, 13, weight: .semibold)
    addSubview(label)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  /// Its words' width rounded up to the next whole point (the label's own intrinsic width made "Cancel" a point
  /// wider, measured 20 Nov).
  private var wordsWidth: CGFloat {
    ceil((label.stringValue as NSString).size(withAttributes: [.font: label.font ?? DewType.font(13, weight: .semibold)]).width)
  }

  override var fittingSize: NSSize {
    let s = label.intrinsicContentSize
    // `StandardButtonStyle`'s 10 pt each side, 5 above and below.
    return NSSize(width: wordsWidth + 20, height: s.height + 10)
  }

  func show(cancel: Bool, palette: Palette, appearance: NSAppearance) {
    show(surprise: false, delete: false, cancel: cancel, accent: palette.accent, appearance: appearance)
  }

  /// With the accent already read (a row's layout reads only what its observation kept).
  func show(cancel: Bool, accent: NSColor, appearance: NSAppearance) {
    show(surprise: false, delete: false, cancel: cancel, accent: accent, appearance: appearance)
  }

  func show(surprise: Bool, delete: Bool, cancel: Bool, palette: Palette, appearance: NSAppearance) {
    show(surprise: surprise, delete: delete, cancel: cancel, accent: palette.accent, appearance: appearance)
  }

  /// `SaveFromTextFieldButton.info`: Surprise me (Dew Agent's color), Delete (alert red), Cancel, or Save (the accent).
  func show(surprise: Bool, delete: Bool, cancel: Bool, accent: NSColor, appearance: NSAppearance) {
    let words = surprise ? "Surprise me" : cancel ? (delete ? "Delete" : "Cancel") : "Save"
    if label.stringValue != words { label.stringValue = words }
    color = surprise ? .dewAgent : cancel ? (delete ? .alertRed : NSColor.secondaryLabelColor.opacity(0.5)) : accent
    if let layer { LayerMotion.replace(layer, "backgroundColor", to: fill.cgColor(in: appearance), animation: nil) }
    label.textColor = .labelColor
    setAccessibilityLabel(label.stringValue)
    needsLayout = true
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("renameButton.layout", launchTally) }
    super.layout()
    let s = label.intrinsicContentSize
    let words = wordsWidth
    label.place(text: CGRect(x: (bounds.width - words) / 2, y: (bounds.height - s.height) / 2, width: words, height: s.height))
  }

  override func updateTrackingAreas() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("renameButton.trackingAreas", launchTally) }
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// `.tabRename(color)`: the color at 30 %, 50 % hovered, and held that a step lighter (`hoveredColor.highlighted(.low)`).
  private var fill: NSColor {
    if pressed { return color.opacity(0.5).highlighted(.low) }
    return color.opacity(hovering ? 0.5 : 0.3)
  }

  /// The hover's fill on an interactive spring (`animateHover`).
  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = true; refill(AnimationPolicy.app(.interactiveSpring())) }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; refill(AnimationPolicy.app(.interactiveSpring())) }

  private func refill(_ animation: Animation?) {
    guard let layer else { return }
    LayerMotion.replace(layer, "backgroundColor", to: fill.cgColor(in: effectiveAppearance), animation: animation)
  }

  /// `StandardButtonStyle`'s press (`scaleStyle: .button`, `scaleAmount: 0.97`): held, the whole button shrinks to 97 %
  /// about its middle on an interactive spring and its fill turns the pressed one; let go, both spring back (response
  /// 0.2, damping 0.3).
  private func setPressed(_ on: Bool) {
    guard on != pressed, let layer else { return }
    pressed = on
    let animation = AnimationPolicy.app(on ? .interactiveSpring() : .spring(response: 0.2, dampingFraction: 0.3))
    let s: CGFloat = on ? 0.97 : 1
    let c = CGPoint(x: bounds.width * (0.5 - layer.anchorPoint.x), y: bounds.height * (0.5 - layer.anchorPoint.y))
    var t = CATransform3DMakeTranslation(c.x, c.y, 0)
    t = CATransform3DScale(t, s, s, 1)
    t = CATransform3DTranslate(t, -c.x, -c.y, 0)
    LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: on ? t : CATransform3DIdentity), animation: animation)
    refill(animation)
  }

  /// The click that makes the window key also presses the button, as a system button does since macOS 15
  /// (`allowsWindowActivationEvents`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { setPressed(true) }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) { setPressed(bounds.contains(convert(event.locationInWindow, from: nil))) }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    setPressed(false)
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }
}
