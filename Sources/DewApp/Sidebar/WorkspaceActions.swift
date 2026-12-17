import AppKit
import DewCore

/// The workspace's actions row under its title (Rows/WorkspaceActionsRow.swift, in AppKit): 22 pt, a hairline (0.5 pt,
/// primary at 14 %) from 7 pt in to 8 pt before the buttons, then Tidy's broom (a 15 pt glyph in a 26 pt box, primary at
/// 65 %, 90 % hovered over a primary 8 % chip) and Clear (12 pt medium, primary at 65 %, raspberry hovered over a
/// raspberry 12 % chip), 4 pt apart, 7 pt corners; disabled at 45 %. Hovers ease over 0.15 s. Hovering Clear previews
/// what it closes (`hoveringCleanUp`).
///
/// While Tidy works the hairline is an oscilloscope's trace and the broom sweeps (`TidyWave`, `TidyBroom`).
///
/// Its buttons are a place of the person's buttons (`ButtonLayout.Place.sidebarActions`, Dew Agent and `dew buttons` only):
/// Tidy and Clear unless hidden, and the person's own (or a bar's built-in moved here) drawn as the broom is, in the
/// layout's order, ending at the line's trailing edge. Those that don't leave the line 24 pt aren't drawn, the leftmost
/// first.
@MainActor
final class WorkspaceActions: NSView {
  private let app: AppState
  private let hairline = StillLayer()
  /// Tidy at work: the hairline's trace and the broom's sweep.
  private let wave = TidyWave()
  private var waveWorkspaceID: UUID?
  private let broom = ChipButton(kind: .broom)
  private let clear = ChipButton(kind: .clear)
  /// Short hover-intent wait before striking through all unpinned pages on Clear hover.
  private let cleanUpHoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var ownsCleanUpHover = false
  private var observation: StateObservation?
  private var toolTips: [ToolTip] = []
  /// The person's own buttons on the line (and a bar's built-ins moved here), by item.
  private var ownChips: [ButtonLayout.Item: ChipButton] = [:]
  private var ownTips: [ButtonLayout.Item: ToolTip] = [:]
  /// The workspace whose line it is (a list's own, a swipe's neighbor); nil: the current one.
  var workspace: Workspace? {
    didSet {
      guard workspace !== oldValue else { return }
      observe()
      needsLayout = true
    }
  }
  /// The lock the line starts with while pages are above it (`PinLineMark`), and the drag's hint in its place
  /// (`PinDropHint`).
  private let pinMark: PinLineMark
  private let dropHint = PinDropHint()
  /// In-place idle hover hint on the left of the hairline when nothing is pinned yet (0 pt shift).
  private let idlePinGlyph = StillLayer()
  private let idlePinLabel = Label(labelWithString: "Drop above to pin")
  private let idlePinOutline = DropOutline()
  private var idlePinTip: ToolTip?

  init(app: AppState) {
    self.app = app
    pinMark = PinLineMark(app: app)
    super.init(frame: .zero)
    ToolTipLane.mark(self)  // `WorkspaceActionsRow`'s `.dewToolTipLane()`: its controls' tooltips keep clear of the whole row.
    wantsLayer = true
    hairline.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(hairline)
    layer?.addSublayer(wave.layer)
    addSubview(broom)
    addSubview(clear)
    addSubview(pinMark)
    addSubview(dropHint)
    layer?.addSublayer(idlePinOutline.layer)
    idlePinOutline.layer.isHidden = true
    idlePinGlyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    idlePinGlyph.isHidden = true
    layer?.addSublayer(idlePinGlyph)
    DewType.track(idlePinLabel, 11.5, weight: .medium)
    idlePinLabel.lineBreakMode = .byTruncatingTail
    idlePinLabel.isHidden = true
    idlePinLabel.setAccessibilityElement(false)
    addSubview(idlePinLabel)
    let pinTip = ToolTip(on: self, app: app, side: .trailing) { [weak self] in
      guard let self, self.showsIdlePinTooltip else { return [] }
      return [DewToolTip(PinDropArea.tip)]
    }
    pinTip.showOnAppear = true
    pinTip.externalHover = { [weak self] in self?.showsIdlePinTooltip }
    idlePinTip = pinTip
    cleanUpHoverIntent.onChange = { [weak self] on in
      guard let self else { return }
      if on {
        guard self.window != nil, !self.isHiddenOrHasHiddenAncestor, !self.app.sidebar.isDragging,
              !self.app.workspaceRow.coversActionsRow, self.app.layout.sidebarVisible, self.clear.isEnabled else {
          self.cleanUpHoverIntent.reset()
          return
        }
        self.ownsCleanUpHover = true
        if !self.app.sidebar.hoveringCleanUp { self.app.sidebar.hoveringCleanUp = true }
      } else if self.ownsCleanUpHover {
        self.ownsCleanUpHover = false
        if self.app.sidebar.hoveringCleanUp { self.app.sidebar.hoveringCleanUp = false }
      }
    }
    toolTips = Self.wire(broom: broom, clear: clear, app: app, side: .trailing,
                         workspace: { [weak self] in self.flatMap { $0.workspace ?? $0.app.currentWorkspace } },
                         tipsShow: { [weak app] in app.map { !$0.workspaceRow.coversActionsRow } ?? false },
                         onClearHover: { [weak self] on in self?.cleanUpHoverIntent.setHovering(on) })
    ViewAnchors.tag(clear, "sidebar.cleanUp")
    clear.setAccessibilityIdentifier("sidebar.cleanUp")
    // The broom's own frame and id (`.e2eFrame("sidebar.tidy")`, `.accessibilityIdentifier("sidebar.tidy")`).
    ViewAnchors.tag(broom, "sidebar.tidy")
    broom.setAccessibilityIdentifier("sidebar.tidy")
    // Tips point at the broom and at Clear (`.hintAnchor(.tidyBroom)`, `.hintAnchor(.clearButton)`).
    HintAnchors.tag(broom, .tidyBroom)
    HintAnchors.tag(clear, .clearButton)
    ViewAnchors.tag(self, "sidebar.workspaceActions")
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    // `.onHover { … && !app.sidebar.isDragging && !underRow }`: no hover while a page is dragged or under the panel.
    for button in [broom, clear] {
      button.canHover = { [weak app] in app.map { !$0.sidebar.isDragging && !$0.workspaceRow.coversActionsRow } ?? false }
    }
    observe()
  }

  // MARK: Tidy and Clear, shared with the strip's pair (`StripTidyClear`)

  /// What Tidy and Clear show for a workspace: the line's and the strip's pair read it alike.
  struct TidyClearState: Equatable {
    /// Clear closes the unpinned pages under the line, the split screen's too, except the open ones
    /// (`PinnedSection.clearTargets`).
    var clearEnabled = false
    /// No broom in a private workspace, or with Tidy off.
    var showsBroom = false
    var tidying = false
    var canTidy = false
    /// Junk drawer's broom is Organize.
    var organizes = false
  }

  static func tidyClearState(_ app: AppState, _ ws: Workspace) -> TidyClearState {
    var s = TidyClearState()
    s.clearEnabled = ws.tabs.contains(where: PinnedSection.closedByClear)
    if let tidy = AppExtras.sidebar?.tidy(ws, app: app) {
      s.showsBroom = true
      s.tidying = tidy.tidying
      s.organizes = ws.isQuick
      s.canTidy = tidy.canTidy
    }
    return s
  }

  /// A broom and a Clear wired as the line's: Tidy (Organize in Junk drawer) and Clear's question for `workspace`,
  /// Clear's hover previewing what it closes (`hoveringCleanUp`), and their tooltips (shown while `tipsShow`).
  static func wire(broom: ChipButton, clear: ChipButton, app: AppState, side: DewToolTipSide,
                   workspace: @escaping () -> Workspace?, tipsShow: @escaping () -> Bool,
                   onClearHover: ((Bool) -> Void)? = nil) -> [ToolTip] {
    broom.action = { [weak app] in
      guard let app, let ws = workspace() else { return }
      app.tidyWorkspace(ws.id)
    }
    clear.action = { [weak app] in
      guard let app, let ws = workspace() else { return }
      app.actions.confirmClearWorkspace(ws)
    }
    clear.onHover = onClearHover ?? { [weak app] on in
      guard let app, app.sidebar.hoveringCleanUp != on else { return }
      app.sidebar.hoveringCleanUp = on
    }
    return [
      ToolTip(on: broom, app: app, side: side) { [weak app] in
        guard let app, tipsShow() else { return [] }
        let ws = workspace()
        let busy = ws.map { AppExtras.sidebar?.isTidying($0, app: app) == true } ?? false
        // Quick's broom is Organize.
        if ws?.isQuick == true { return [DewToolTip(busy ? "Organizing…" : "Organize: find these pages a home")] }
        return [DewToolTip(busy ? "Tidying…" : "Tidy: put related pages together")]
      },
      ToolTip(on: clear, app: app, side: side) {
        guard tipsShow() else { return [] }
        return [DewToolTip("Close the unpinned pages under this line, except the open ones")]
      },
    ]
  }

  /// The broom's and Clear's words to accessibility.
  static func label(broom: ChipButton, clear: ChipButton, _ state: TidyClearState, pinnedSectionSetting: Bool) {
    clear.setAccessibilityHelp(pinnedSectionSetting ? "Closes this workspace's unpinned pages except the open ones. Pinned pages, above the line, stay."
                                                    : "Closes this workspace's unpinned pages except the open ones.")
    broom.setAccessibilityLabel(state.organizes ? (state.tidying ? "Organizing" : "Organize") : (state.tidying ? "Tidying" : "Tidy"))
    broom.setAccessibilityHelp(state.organizes
      ? "Proposes which pages are done, which go in a folder or another workspace, and which start a new one. You pick, and can undo it."
      : "Puts this workspace's related pages together, and a big group in a folder. You can undo it.")
  }

  /// Applies `state` to a broom and a Clear: Clear enabled with something to clear, the broom sweeping while Tidy works
  /// (still under Reduce Motion or with animations off), enabled while it works or could.
  static func apply(_ state: TidyClearState, broom: ChipButton, clear: ChipButton) {
    clear.isEnabled = state.clearEnabled
    broom.sweeping = state.tidying && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && AnimationPolicy.app.enabled
    broom.isEnabled = state.tidying || state.canTidy
  }

  /// The chips for the person's own buttons, made and dropped as the layout changes (`syncLabels`, from `observe`).
  private func syncOwnChips() {
    var old = ownChips
    for item in shown.order where !item.isSpace && !Self.isLineOwn(item) {
      let icon = shown.icons[item] ?? .symbol("command")
      if let chip = old.removeValue(forKey: item) {
        chip.icon = icon
        continue
      }
      let chip = ChipButton(kind: .icon)
      chip.icon = icon
      chip.setAccessibilityLabel(BarButtons.title(item, app: app))
      chip.setAccessibilityIdentifier("sidebar.actions.\(item.token)")
      ViewAnchors.tag(chip, "sidebar.actions.\(item.token)")
      if case .builtIn(let b) = item, let anchor = b.anchorID { ViewAnchors.anchor(chip, anchor) }
      chip.action = { [weak app] in if let app { BarButtons.run(item, app: app) } }
      chip.canHover = { [weak app] in app.map { !$0.sidebar.isDragging && !$0.workspaceRow.coversActionsRow } ?? false }
      addSubview(chip)
      ownChips[item] = chip
      ownTips[item] = ToolTip(on: chip, app: app, side: .trailing) { [weak app] in
        guard let app, !app.workspaceRow.coversActionsRow else { return [] }
        if case .builtIn(let b) = item { return [BarButtons.toolTip(b, app: app)] }
        let env = app.commandSystem?.env
        let shortcut = item.command.flatMap { id in env?.row(id).flatMap { env?.rowShortcutStrings(id, row: $0) } } ?? []
        return [DewToolTip(BarButtons.title(item, app: app), shortcut: shortcut)]
      }
    }
    for (item, gone) in old {
      gone.removeFromSuperview()
      ownChips[item] = nil
      ownTips[item]?.dismiss()
      ownTips[item] = nil
    }
  }

  /// Tidy and Clear: the line's own, drawn by their own chips.
  private static func isLineOwn(_ item: ButtonLayout.Item) -> Bool { item == .builtIn(.tidy) || item == .builtIn(.clear) }

  /// Watches what the line shows, for its workspace now, and keeps it: `layout()` reads only `shown`.
  private func observe() {
    observation?.cancel()
    observation = nil
    shown = readShown()
    syncLabels()
    // The observation on the next turn: the list's line gets its workspace inside the table's layout (`ObserveLater`).
    observeLater.start { [weak self] in
      guard let self else { return }
      self.observation = StateObservation(value: { [weak self] in self?.readShown() ?? Shown() }, changed: { [weak self] _ in
        guard let self else { return }
        self.shown = self.readShown()
        self.syncLabels()
        self.needsLayout = true
      })
      let now = self.readShown()
      if now != self.shown {
        self.shown = now
        self.syncLabels()
        self.needsLayout = true
      }
    }
  }

  private let observeLater = ObserveLater()

  /// What the line shows (WorkspaceActionsRow's inputs), worked out as it uses them.
  private struct Shown: Equatable {
    var workspace: UUID?
    /// The Pinned section setting (Classic sidebar off), and with it.
    var pinnedSectionSetting = false
    var pinnedSection = false
    /// No hover: a drag, the row's panel over the line, or the sidebar away.
    var endsHover = false
    /// A page dragged from under the line: "Drop above to lock" in its place, lit while it's the target.
    var dropHint = false
    var dropHintTargeted = false
    /// In-place idle hover over the hairline when nothing is pinned yet (0 pt layout shift).
    var idlePinHint = false
    /// During any drag, hide Tidy/Clear/custom action buttons so only the clean hairline stays.
    var hidesButtonsForDrag = false
    var clearEnabled = false
    var showsBroom = false
    var tidying = false
    var canTidy = false
    /// Quick: the broom is Organize (its words to accessibility).
    var organizes = false
    /// Pages above the line: it starts with the lock.
    var pagesAbove = false
    var accent = NSColor.clear
    /// The frame under the line: Clear's hover words are read against it.
    var frame = NSColor.clear
    /// The line's buttons that show now, in order (`ButtonLayout.Place.sidebarActions`), and the person's own glyphs.
    var order: [ButtonLayout.Item] = [.builtIn(.tidy), .builtIn(.clear)]
    var icons: [ButtonLayout.Item: IconSpec] = [:]
  }

  private var shown = Shown()

  private func readShown() -> Shown {
    var shown = Shown()
    shown.accent = app.palette.accent
    shown.frame = app.palette.background
    shown.pinnedSectionSetting = app.preferences.pinnedSectionEnabled
    shown.pinnedSection = shown.pinnedSectionSetting
    shown.endsHover = app.sidebar.isDragging || app.workspaceRow.coversActionsRow || !app.layout.sidebarVisible
    shown.order = ButtonLayout.spacedOut(app.preferences.buttonLayout.items(.sidebarActions).filter { item in
      switch item {
      case .builtIn(.tidy), .builtIn(.clear), .space: return true
      case .builtIn(let b):
        guard BarButtons.applies(b, app: app) else { return false }
        shown.icons[item] = BarButtons.rowGlyph(item, app: app)
        return true
      case .command(let id):
        guard BarButtons.runs(id, app: app) else { return false }
        shown.icons[item] = BarButtons.rowGlyph(item, app: app)
        return true
      case .unknown: return false
      }
    })
    guard let ws = workspace ?? app.currentWorkspace else { return shown }
    shown.workspace = ws.id
    // (Not in Quick: nothing is pinned there.)
    if let drag = app.sidebar.tabDrag, shown.pinnedSection, !ws.isQuick, !SidebarRowsBuilder.startsAboveHairline(drag) {
      shown.dropHint = true
      shown.dropHintTargeted = drag.hoveredTarget == .pinnedSection
    }
    let tidy = Self.tidyClearState(app, ws)
    shown.clearEnabled = tidy.clearEnabled
    shown.showsBroom = tidy.showsBroom
    shown.tidying = tidy.tidying
    shown.organizes = tidy.organizes
    shown.canTidy = tidy.canTidy
    shown.pagesAbove = shown.pinnedSection && PinnedSection.isShown(in: ws)
    shown.hidesButtonsForDrag = app.sidebar.tabDrag != nil
    let hoveringPinDrop = app.sidebar.hoveringPinDropArea
    shown.idlePinHint = SidebarDragFixes.inPlaceIdlePinHover && shown.pinnedSection && !ws.isQuick && !ws.isSpecial
      && !shown.pagesAbove && app.sidebar.tabDrag == nil && hoveringPinDrop
    return shown
  }

  private var showsIdlePinTooltip: Bool {
    let hoveringTip = app.sidebar.hoveringPinDropTooltip
    let dragging = app.sidebar.tabDrag != nil
    let covered = app.workspaceRow.coversActionsRow
    return SidebarDragFixes.inPlaceIdlePinHover && !dragging && hoveringTip && !covered
  }

  /// The row's and its buttons' words to accessibility (unnamed with Classic sidebar on, as before the Pinned section).
  private func syncLabels() {
    syncOwnChips()
    setAccessibilityLabel(shown.pinnedSectionSetting ? "Pinned pages are above this line" : "")
    Self.label(broom: broom, clear: clear, TidyClearState(tidying: shown.tidying, organizes: shown.organizes),
               pinnedSectionSetting: shown.pinnedSectionSetting)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidHide() {
    super.viewDidHide()
    resetCleanUpHover()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { resetCleanUpHover() }
  }

  private func resetCleanUpHover() {
    cleanUpHoverIntent.reset()
    if ownsCleanUpHover {
      ownsCleanUpHover = false
      if app.sidebar.hoveringCleanUp { app.sidebar.hoveringCleanUp = false }
    }
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("workspaceActions.layout", launchTally) }
    super.layout()
    let shown = self.shown
    guard let wsID = shown.workspace else { return }
    let height = bounds.height
    let leading = Metrics.tabContentInset - 7
    let trailing = bounds.width - (Metrics.tabContentInset - 10)
    // A drag starting, the panel covering the line, or the sidebar sliding away (`onChange(of: sidebarShown)`; it stays
    // unhidden past the window's edge): no exit comes for a still pointer.
    if shown.endsHover {
      clear.endHover()
      broom.endHover()
      resetCleanUpHover()
    }
    // A page dragged from under the line: "Drop above to lock" in the line's place (not for one above it already).
    if shown.dropHint {
      // Each drag makes the hint anew: it starts from its resting look.
      if dropHint.isHidden { dropHint.reset() }
      dropHint.isHidden = false
      dropHint.frame = bounds
      dropHint.show(targeted: shown.dropHintTargeted, accent: shown.accent)
      for view in [broom, clear, pinMark] as [NSView] + Array(ownChips.values) { view.isHidden = true }
      // The hint takes the wave's and the broom's place: they're made again after the drag (the wave draws in again if
      // Tidy still works; a plain line if it finished meanwhile, with no ring-down).
      wave.layer.isHidden = true
      wave.stop()
      waveWorkspaceID = nil
      broom.sweeping = false
      hairline.isHidden = true
      idlePinOutline.layer.isHidden = true
      idlePinGlyph.isHidden = true
      idlePinLabel.isHidden = true
      return
    }
    dropHint.isHidden = true
    Self.apply(TidyClearState(clearEnabled: shown.clearEnabled, tidying: shown.tidying, canTidy: shown.canTidy), broom: broom, clear: clear)
    clear.ground = shown.frame
    // From the trailing edge, in the layout's order read backwards: each button 4 pt from the next, a space a broom's
    // room. Main's line (Tidy, Clear) is Clear at the edge and the broom 4 pt before it. One that would leave the line
    // under 24 pt isn't drawn, nor any left of it.
    let lineLeast = leading + 7 + (shown.pagesAbove ? RowSize.favicon + 6 : 0) + 24 + 8
    var x = trailing
    var placed = Set<ObjectIdentifier>()
    var full = shown.hidesButtonsForDrag
    for item in shown.order.reversed() {
      let view: ChipButton?
      switch item {
      case .builtIn(.clear): view = clear
      case .builtIn(.tidy): view = shown.showsBroom ? broom : nil
      case .space: view = nil
      default: view = ownChips[item]
      }
      let width = view.map { $0 === clear ? $0.intrinsicContentSize.width : 26 } ?? 26
      let start = x - width - (x < trailing ? 4 : 0)
      if full || start < lineLeast {
        full = true
        continue
      }
      if let view {
        view.frame = CGRect(x: start, y: 0, width: width, height: height)
        placed.insert(ObjectIdentifier(view))
      }
      x = start
    }
    for view in [clear, broom] + Array(ownChips.values) { view.isHidden = !placed.contains(ObjectIdentifier(view)) }
    let buttonsStart = x
    // Tidy and Clear's width (`onGeometryChange` on their `HStack`): the list keeps them out of the hover that reveals
    // "Drop here to lock" (`TabListController.pinDropAreaHoverTarget`). Not observed (`@ObservationIgnored`).
    let buttonsWidth = trailing - buttonsStart
    if !shown.hidesButtonsForDrag, abs(app.sidebar.actionsButtonsWidth - buttonsWidth) > 0.5 { app.sidebar.actionsButtonsWidth = buttonsWidth }
    // With pages above it the line starts with the lock, in a favicon's box, 7 pt in; the line 6 pt after it.
    let above = shown.pagesAbove
    pinMark.isHidden = !above
    var lineStart = leading + 7
    if above {
      pinMark.frame = CGRect(x: leading + 7, y: 0, width: RowSize.favicon, height: height)
      lineStart = pinMark.frame.maxX + 6
    }
    let lineEnd = shown.hidesButtonsForDrag ? (bounds.width - Metrics.tabContentInset) : (buttonsStart - 8)
    let lineFrame = CGRect(x: lineStart, y: 0, width: max(0, lineEnd - lineStart), height: height)
    let tooNarrow = lineEnd - lineStart < 24
    // In-place idle hover hint when nothing is pinned yet (0 pt shift; Tidy & Clear stay put).
    if shown.idlePinHint, !tooNarrow {
      let appearance = effectiveAppearance
      let ink = shown.accent.highlighted(.mild)
      let pill = CGRect(x: lineStart, y: 1, width: max(0, lineEnd - lineStart), height: max(0, height - 2))
      idlePinOutline.layer.isHidden = false
      idlePinOutline.update(pill, in: bounds, color: shown.accent, lit: false, cornerRadius: 6, appearance: appearance)
      let copy = pill.width < 118 ? "Pin here" : "Drop above to pin"
      if idlePinLabel.stringValue != copy { idlePinLabel.stringValue = copy }
      idlePinLabel.textColor = ink
      let ts = idlePinLabel.intrinsicContentSize
      var gw: CGFloat = 0
      let img = SymbolImages.image("dew.pin.fill", pointSize: 10.5, weight: .semibold, color: ink, appearance: appearance,
                                   scale: window?.backingScaleFactor ?? 2)
      if let img { gw = img.size.width + 4 }
      let tw = min(ceil(ts.width) - 4, max(0, pill.width - gw - 12))
      let gx = (pill.midX - (gw + tw) / 2).rounded()
      if let img {
        img.apply(to: idlePinGlyph)
        idlePinGlyph.bounds = CGRect(origin: .zero, size: img.size)
        idlePinGlyph.position = CGPoint(x: gx + img.size.width / 2, y: pill.midY)
        idlePinGlyph.isHidden = false
      } else {
        idlePinGlyph.isHidden = true
      }
      idlePinLabel.frame = CGRect(x: gx + gw - 2, y: pill.minY + ((pill.height - ts.height) / 2).rounded(),
                                  width: tw + 4, height: ts.height)
      idlePinLabel.isHidden = false
      hairline.isHidden = true
      wave.layer.isHidden = true
      return
    }
    idlePinOutline.layer.isHidden = true
    idlePinGlyph.isHidden = true
    idlePinLabel.isHidden = true
    // The hairline, or Tidy's trace in its place.
    let busy = shown.tidying
    hairline.isHidden = true
    wave.layer.isHidden = tooNarrow
    wave.place(frame: lineFrame, accent: shown.accent, appearance: effectiveAppearance, in: self)
    if waveWorkspaceID != wsID {
      waveWorkspaceID = wsID
      wave.stop()
      if busy { wave.start() }
    } else if busy, !wave.isRunning {
      wave.start()
    } else if !busy, wave.isRunning {
      wave.settle()
    }
  }

  /// The broom or Clear: a chip that fills while hovered.
  final class ChipButton: NSView, HoversUnderModal {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// `icon`: one of the person's own buttons (or a bar's built-in moved here), drawn as the broom is.
    enum Kind { case broom, clear, icon }
    /// `icon`'s glyph.
    var icon: IconSpec? { didSet { if icon != oldValue { iconDrawnFor = nil; needsLayout = true } } }
    private var iconDrawnFor: (IconSpec, NSAppearance.Name, CGFloat)?
    /// Where the drawn glyph goes in its 15 pt box (`IconGlyph.Drawn.frame`): its ink centered, on a pixel.
    private var glyphOffset = CGPoint.zero
    let kind: Kind
    var action: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    /// Whether the pointer may light it now.
    var canHover: (() -> Bool)?
    var isEnabled = true {
      didSet {
        // The broom's 45 % goes on its chip and its picture's own layer (`layout`), on each leaf layer: on the view
        // it'd dim them as one group, a second rounding (seen in a capture).
        alphaValue = isEnabled || kind == .broom ? 1 : 0.45
        if !isEnabled { setHover(false) }
        if isEnabled != oldValue { Pointer.refresh(self); needsLayout = true }
      }
    }
    private let chip = StillLayer()
    private let glyph = StillLayer()
    private let label = Label(labelWithString: "Clear")
    private var hovering = false
    /// Clear's: the frame under it, so its hover words stay readable on the boldest dark themes.
    var ground = NSColor.clear { didSet { if ground != oldValue { needsLayout = true } } }
    private var tracking: NSTrackingArea?
    /// The broom at work: its sweep, not the still glyph, and no hover.
    var sweeping = false { didSet { if sweeping != oldValue { if sweeping { setHover(false) }; needsLayout = true; Pointer.refresh(self) } } }
    private let sweep = TidyBroom()

    init(kind: Kind) {
      self.kind = kind
      super.init(frame: .zero)
      wantsLayer = true
      chip.cornerRadius = 7
      chip.cornerCurve = .continuous
      layer?.addSublayer(chip)
      if kind == .clear {
        // AppKit's static text backing layer extends past the chip's trailing edge and would otherwise overlap the page card.
        layer?.masksToBounds = true
        DewType.track(label, 12, weight: .medium)
        // The button's name ("Clear"), no text of its own.
        label.setAccessibilityElement(false)
        addSubview(label)
      } else {
        glyph.actions = ["contents": NSNull()]
        layer?.addSublayer(glyph)
        if kind == .broom { layer?.addSublayer(sweep.layer) }
      }
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      if kind != .icon { setAccessibilityLabel(kind == .clear ? "Clear" : "Tidy") }
      Pointer.button(self) { [weak self] in self.map { $0.isEnabled && !$0.sweeping } ?? false }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// Dimmed, it says so to accessibility too (an assistive app read Tidy as enabled with nothing to tidy).
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    /// Pressed, it takes no more pointer events while Tidy runs.
    override func hitTest(_ point: NSPoint) -> NSView? { sweeping ? nil : super.hitTest(point) }
    override var intrinsicContentSize: NSSize {
      // The text 7 pt in either side (`.padding(.horizontal, 7)`); a label's natural width carries 2 pt either side.
      kind == .clear ? NSSize(width: ceil(label.intrinsicContentSize.width) - 4 + 14, height: 22) : NSSize(width: 26, height: 22)
    }

    /// Dark ↔ light while hovered: the chip and Clear's words take that appearance's rule again.
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      chip.frame = bounds
      if kind == .clear {
        let size = label.intrinsicContentSize
        label.frame = CGRect(x: 7 - 2, y: (bounds.height - size.height) / 2, width: ceil(size.width), height: size.height)
        // Hovered, raspberry; in dark, lightened only where it wouldn't read on its chip over the frame (a bold dark theme).
        let danger = ColorMath.isDark(appearance)
          ? NSColor.mildDanger.readable(on: NSColor.mildDanger.opacity(0.12).flattened(over: ground)) : .mildDanger
        label.textColor = hovering ? danger : NSColor.labelColor.opacity(0.65)
        chip.backgroundColor = NSColor.mildDanger.opacity(hovering ? 0.12 : 0).cgColor(in: appearance)
      } else if kind == .icon {
        // The broom's look: a 15 pt glyph in its 26 pt box, primary at 65 %, 90 % hovered over a primary 8 % chip.
        chip.backgroundColor = NSColor.labelColor.opacity(hovering ? 0.08 : 0).cgColor(in: appearance)
        chip.opacity = isEnabled ? 1 : 0.45
        let scale = window?.backingScaleFactor ?? 2
        if let icon, iconDrawnFor.map({ $0.0 != icon || $0.1 != appearance.name || $0.2 != scale }) ?? true {
          iconDrawnFor = (icon, appearance.name, scale)
          let style = IconGlyph.Style(color: .labelColor, fontSize: 13, size: 15, height: 15, imageCornerRadius: 3, templateRendering: true)
          if let drawn = IconGlyph.draw(icon, style, cache: nil, offline: true, appearance: appearance, scale: scale) {
            drawn.apply(to: glyph)
            glyph.contentsScale = scale
            glyph.bounds = CGRect(origin: .zero, size: drawn.frame.size)
            glyphOffset = drawn.frame.origin
          } else {
            glyph.contents = nil
          }
        }
        // The 15 pt box on whole pixels, the picture where the glyph put it in the box (its ink centered, on a pixel).
        let box = Pixel.centered(CGSize(width: 15, height: 15), on: CGPoint(x: bounds.midX, y: bounds.midY), scale: scale)
        glyph.position = CGPoint(x: box.minX + glyphOffset.x + glyph.bounds.width / 2, y: box.minY + glyphOffset.y + glyph.bounds.height / 2)
        glyph.opacity = hovering ? 0.9 : 0.65
      } else {
        chip.backgroundColor = NSColor.labelColor.opacity(hovering ? 0.08 : 0).cgColor(in: appearance)
        // On whole pixels (at 5.5, 3.5 pt the broom was blurred).
        let box = Pixel.centered(CGSize(width: 15, height: 15), on: CGPoint(x: bounds.midX, y: bounds.midY), scale: window?.backingScaleFactor ?? 2)
        glyph.isHidden = sweeping
        if sweeping {
          sweep.show(frame: box) { [weak self] image in self?.tinted(image, NSColor.labelColor.opacity(0.9), size: 15) }
          sweep.start()
        } else {
          sweep.stop()
          chip.opacity = isEnabled ? 1 : 0.45
          let ink = NSColor.labelColor.opacity(hovering ? 0.9 : 0.65)
          glyph.frame = box
          // Disabled, the broom draws at half its ink on top of the button's 45 % (measured, 1x: the
          // reference capture's broom had 1,337 levels of ink, 2,654 at full); Clear's words don't. Both on the
          // picture's own layer (0.225, measured).
          let opacity: Float = isEnabled ? 1 : 0.5 * 0.45
          // AppKit's raster of the SVG, tinted.
          if let image = DewImage.nsImage(named: DewSymbol.tidyBroom.rawValue) {
            glyph.contents = tinted(image, ink, size: 15)
            glyph.opacity = opacity
          }
        }
      }
    }

    private func tinted(_ image: NSImage, _ color: NSColor, size: CGFloat) -> CGImage? {
      let scale = window?.backingScaleFactor ?? 2
      guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size * scale), pixelsHigh: Int(size * scale),
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
      rep.size = NSSize(width: size, height: size)
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
      effectiveAppearance.performAsCurrentDrawingAppearance {
        Tint.draw(image, in: NSRect(x: 0, y: 0, width: size, height: size), color: color)
      }
      NSGraphicsContext.restoreGraphicsState()
      return rep.cgImage
    }

    /// The hover ends without an exit (the button hidden under a still pointer).
    func endHover() { setHover(false) }

    private func setHover(_ on: Bool) {
      guard on != hovering else { return }
      hovering = on
      onHover?(on)
      // The 0.15 s ease: the chip's and the ink's change fade over.
      let fade = CATransition()
      fade.duration = AnimationPolicy.app.enabled ? Motion.duration(0.15) : 0
      fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      layer?.add(fade, forKey: "dew.hover")
      needsLayout = true
    }

    override func updateTrackingAreas() {
      let launchTally = LaunchTally.begin()
      defer { LaunchTally.end("workspaceActions.trackingAreas", launchTally) }
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: clear-hover
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: clear-hover
    override func mouseEntered(with event: NSEvent) { if isEnabled, !sweeping, canHover?() ?? true { setHover(true) } }
    // Pointer action: clear-hover
    override func mouseExited(with event: NSEvent) { setHover(false) }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window == nil { setHover(false) }
    }
    /// Hidden (itself, the line, or the sidebar): no exit comes.
    override func viewDidHide() {
      super.viewDidHide()
      setHover(false)
    }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      action?()
    }
    /// VoiceOver's press: the click's action (without it, an axdump shows Tidy and Clear with no action for VoiceOver).
    override func accessibilityPerformPress() -> Bool {
      guard isEnabled, let action else { return false }
      action()
      return true
    }
  }
}
