import AppKit
import DewCore

// A pair's row (`PairTile`, `PairSideHalf`): a main page with a side page attached (`BrowserActions.attach`) shares
// its row with it, side by side. The row (`TabRow`) draws the pill, the two tiles, the faint outer
// pill on a plain row and the main page's half; the side page's half is `PairSideHalf`, a view of the row's from the
// pill's middle to its end.
//
// Geometry: the pill's content 5 pt in on both sides splits in two equal halves at the pill's middle. Each half has a
// tile 3 pt in from the pill's edge, 2 pt short of the middle (4 pt between the two), its corners the pill's less 3,
// primary 6 %, or on a lit row the half in front's accent (its section's, a bit more than the tint under it: 22 %;
// Incognito's tile selection). The main page's buttons (⋯, then ✓ or a pinned page's pin, the speaker, the way back
// from a mini-window: 25 pt each) end 4 pt before the middle, and only show while the pointer is over its half, at
// once; its title ends 7 pt before them. The side page's half: its icon 10 pt in, its title 5 pt after (13 pt,
// primary, 70 % unless the pair is shown), then its own buttons at the pill's content end, 4 pt after the title's
// room. Its title strikes through while its ✓ is hovered, at once.

/// A pair's tiles (`PairTile`).
enum PairTile {
  /// From the pill's edge to a tile's.
  static let inset: CGFloat = 3
  /// Between the two tiles.
  static let gap: CGFloat = 4
  /// The accent's strength on the half in front over a tinted row (`TabRow.pairRowTinted`).
  static let accentOpacity: CGFloat = 0.22

  /// The main page's tile and the side page's in a row's pill: each `inset` in from the pill, `gap` apart at its middle,
  /// a sub-page's half a point less tall. The side page's is where a page held over the row would pair
  /// (`TabRow.layoutAttachOutline`).
  static func frames(in pillRect: CGRect, subTab: Bool) -> (main: CGRect, side: CGRect) {
    let vertical = inset - (subTab ? 0.5 : 0)
    let y = pillRect.minY + vertical, height = pillRect.height - 2 * vertical
    return (CGRect(x: pillRect.minX + inset, y: y, width: max(0, pillRect.midX - gap / 2 - pillRect.minX - inset), height: height),
            CGRect(x: pillRect.midX + gap / 2, y: y, width: max(0, pillRect.maxX - inset - pillRect.midX - gap / 2), height: height))
  }

  /// A tile's corner: the pill's, less the inset (concentric).
  static var cornerRadius: CGFloat { Metrics.tabRowCornerRadius - inset }
}

/// What a pair's row shows of its side page (`TabRow.Shown.pair`), read with the row's other inputs.
struct PairShown: Equatable {
  enum Half: Equatable { case main, side }
  var sideID: UUID
  /// The side page (compared by identity: another page in the pair is another value).
  var side: PageRef
  struct PageRef: Equatable {
    let page: BrowserTab
    static func == (a: PageRef, b: PageRef) -> Bool { a.page === b.page }
  }
  var title: String
  /// The pair is in the window's panes, the split screen open (the side page's title at full color).
  var shownInPanes = false
  /// …and the side pane has the keyboard (its rename nudge).
  var inFront = false
  var pinned = false
  var audible = false
  var muted = false
  /// The side page runs a screen share or is shown in one: its mark, which stops it (`ScreenShareRowButtons`).
  var sharing = false
  /// Under the pointer, another page shares a page that can switch (read here, observed).
  var shareInstead = false
  var inMiniWindow = false
  /// The side page is kept loaded (`BrowserTab.keepLoaded`): its mug, which lets it unload.
  var keepLoaded = false
  /// The side page has a name of its own (no rename nudge).
  var named = false
  /// The side page is being renamed in the right half.
  var renaming = false
  /// The pointer is over the right half (`SidebarRowHover.pairSide`): its buttons show, the main page's don't.
  var hoveringSide = false
  /// The half whose page is in front on a lit row (`TabRow.litPairHalf`): its tile takes the accent.
  var litHalf: Half?
  /// Incognito's tile selection (`Palette.neutralSelection.tile`), read for a lit pair only.
  var neutralTile: NSColor?
  /// Select mode in the workspace (no rename).
  var selectMode = false
  /// The page row's buttons as the person set them (`PageRowLayout`, the row's own reading): the side half's ⋯, pin and
  /// ✓ in that order or hidden, its rename hint hidden; the person's own in its menu.
  var pageRow = PageRowLayout()

  /// Nil without a pair (`TabRow.pairedSide`): a side page's row, Agents, no side page attached, or that side page
  /// dragged out of it. The pairs come from the workspace's facts (`RowSpace.side(of:)`), else the workspace itself.
  @MainActor
  init?(tab: BrowserTab, app: AppState, drawOnly: Bool, pill: TabRowPill, hovered: Bool, space: RowSpace?,
        renamingTabID: UUID??, pageRow: PageRowLayout = PageRowLayout(), splitShowsSide: () -> Bool,
        previewLook: PreviewLook? = nil) {
    guard !tab.displayInSideView, let workspace = tab.workspace, !workspace.isAgents else { return nil }
    let attached = space.map { $0.side(of: tab) } ?? workspace.attachedSide(of: tab)
    guard let side = attached, !side.liveState.isDraggedInSidebar else { return nil }
    sideID = side.id
    self.side = PageRef(page: side)
    title = side.titleForTabRow
    let mainShown = workspace.primaryTab === tab
    let sideShown = previewLook.map { $0.secondaryTabID == side.id } ?? (workspace.secondaryTab === side)
    let focusSecondary = TabRow.focusSecondary(workspace, space: space, previewLook: previewLook)
    let sideVisible = previewLook?.splitShowsSide ?? app.effects.isSplitScreenOpen
    shownInPanes = mainShown && sideShown && sideVisible
    inFront = shownInPanes && focusSecondary
    pinned = side.pinned
    audible = side.liveState.isAudible
    muted = side.liveState.isMuted
    sharing = side.liveState.screenShare != nil || side.liveState.sharedBy != nil
    shareInstead = hovered && !sharing && app.runtime.shareInsteadOwner(for: side) != nil
    inMiniWindow = side.liveState.miniWindowID != nil
    keepLoaded = side.keepLoaded
    named = side.overriddenTitle != nil
    let renaming: UUID? = renamingTabID ?? app.sidebar.renamingTabID
    self.renaming = !drawOnly && renaming == side.id
    hoveringSide = hovered && tab.liveState.sidebarHover == .pairSide
    if pill.fill == .tint {
      litHalf = splitShowsSide() && sideShown && focusSecondary ? .side : .main
      neutralTile = app.palette.neutralSelection?.tile
    }
    selectMode = space.map { !$0.selection.isEmpty } ?? workspace.isSelectMode
    self.pageRow = pageRow
  }
}

extension TabRow {
  /// The tile color of `half` (`PairTile` / `TabRow.pairTileAccent`): the faint neutral tile, or the half in front's
  /// accent on a lit row.
  static func pairTileColor(_ half: PairShown.Half, pair: PairShown, accent: NSColor, accentAlt: NSColor,
                            magic: Bool, neutralPage: NSColor?) -> NSColor {
    guard pair.litHalf == half else { return NSColor.labelColor.opacity(0.06) }
    let base = magic ? accent : (half == .side ? accentAlt : accent)
    if TabRow.pairRowTinted { return pair.neutralTile ?? base.opacity(PairTile.accentOpacity) }
    return neutralPage ?? base.opacity(0.25)
  }
}

extension TabRow {
  /// A pair's button's width (`PairHalfActions`: `.fixedSize(horizontal: true)` over `tabActionStyle(.icon)`, whose
  /// `.frame(maxWidth: 25)` caps it, so each button is its glyph's own width: 13 pt bold, unrotated).
  static func pairButtonWidth(_ symbol: String) -> CGFloat {
    let key = "\(symbol) \(DewType.scale)"
    if let known = pairButtonWidths[key] { return known }
    let width = SymbolImages.image(symbol, pointSize: RowSize.symbol(13), weight: .bold, color: .labelColor,
                                   appearance: NSAppearance(named: .aqua)!, scale: 2)?.size.width ?? RowSize.iconSlot
    let capped = min(RowSize.iconSlot, width + (pairButtonMeasured[symbol] ?? 0))
    pairButtonWidths[key] = capped
    return capped
  }
  /// By symbol and Text size.
  private static var pairButtonWidths: [String: CGFloat] = [:]
  /// The buttons' boxes against the symbol's own width, measured against the reference captures of one pair run (the
  /// attach-side E2E's `pair-hover-main` / `pair-hover-side`, 2x, both halves alike): ⋯'s box is wider than its glyph,
  /// ✓'s narrower than the symbol's image (laid out by its alignment rect). With the glyph's width alone the ⋯ dots sat
  /// 1.3 pt right and the ✓ 1 pt left.
  private static let pairButtonMeasured: [String: CGFloat] = ["ellipsis": 6.5, "checkmark": -2]
}

/// The right half of a main page's row with a side page attached (TabRow.swift's `PairedSideHalf`): the side page's
/// icon and title, and its own buttons while the pointer is over it (`PairHalfActions`). A click shows the pair with the
/// side page in front, a double-click renames the side page ("double-click to rename" under its title, as on the main
/// page's half), a drag of 10 pt takes it out of the pair. A press on it presses the whole row (one pill).
@MainActor
final class PairSideHalf: NSView, NSTextFieldDelegate {
  private weak var row: TabRow?
  private let app: AppState
  let drawOnly: Bool
  private(set) var main: BrowserTab
  private(set) var side: BrowserTab
  private let favicon: Favicon
  private let title = Label(labelWithString: "")
  private var nudge: Label?
  private var nudgeShown = false
  private var moreButton: TabActionButton?
  private var pinButton: PinToggle?
  private var doneButton: TabActionButton?
  private var audioButton: TabActionButton?
  private var shareButton: TabActionButton?
  private var shareHovered = false
  private var miniButton: TabActionButton?
  private var keepButton: TabActionButton?
  private var tips: [ToolTip] = []
  private var halfTip: ToolTip?
  private var renameField: SidebarNSTextField?
  private var renameSession = 0  // `RenameSession.opened` when this half's field opened
  private var renameText = ""
  /// The pointer is on its ✓: the side page's title strikes through.
  private var hoveringDone = false
  /// Hover-intent state driven by the parent `TabRow`'s single row-wide clocks so sliding left ↔ right never restarts
  /// a timer or leaves a half stuck. Mark as done (`✓`), `shareInstead`, and a pinned page's pin stay immediate.
  private var hoverSettled: Bool { look.hovering && look.hoverSettled }
  private var longHover: Bool { look.hovering && look.longHovered }
  private var mouseDownPoint: CGPoint?
  /// This press went 10 pt: the side page's drag out of the pair, no click.
  private var wentFar = false
  private var shown: PairShown
  /// What the row last gave it to draw with.
  private var look = Look()
  /// The buttons' order as the pointer came onto the half (`TabRow.orderPinned`).
  private var orderPinned: (page: UUID, pinned: Bool)?

  /// The row's colors and hover as it lays the half out.
  struct Look: Equatable {
    var accentAlt = NSColor.clear
    var hovering = false
    var hoverSettled = false
    var longHovered = false
  }

  /// `observes`: its favicon observes the side page (a list row's; a swipe preview's draw-only row's only while its
  /// preview is on screen, `setPreviewLive`, as the row's own favicon).
  init(app: AppState, row: TabRow, main: BrowserTab, side: BrowserTab, shown: PairShown, drawOnly: Bool, observes: Bool) {
    self.app = app
    self.row = row
    self.main = main
    self.side = side
    self.shown = shown
    self.drawOnly = drawOnly
    favicon = Favicon(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    favicon.observes = observes
    favicon.wantsLayer = true
    favicon.show(side, feed: nil)
    addSubview(favicon)
    title.lineBreakMode = .byTruncatingTail
    title.maximumNumberOfLines = 1
    // Its words are an attributed string at the person's Text size, made again when it changes (`TitleLook.scale`).
    title.font = DewType.font(13)
    addSubview(title)
    setAccessibilityElement(!drawOnly)
    setAccessibilityRole(.button)
    setAccessibilityIdentifier("tabRow.pairedSide")
    tagHalf()
    if shown.renaming { syncRename() }
    guard !drawOnly else { return }
    // `.dewToolTip([DewToolTip(side.titleForTabRow)], side: .trailing)`.
    halfTip = ToolTip(on: self, app: app, side: .trailing) { [weak self] in
      self.map { [DewToolTip($0.side.titleForTabRow)] } ?? []
    }
    halfTip?.rowHovered = { [weak self] in self?.look.hovering }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// A swipe preview's draw-only row's preview came on screen or left it (`TabRow.setPreviewLive`): the side page's
  /// favicon reads it again and observes it while on screen, as the row's own favicon.
  func setPreviewLive(_ live: Bool) {
    guard drawOnly else { return }
    favicon.observes = live
  }

  /// Another pair in the row (a reused cell, or the main page paired anew).
  func show(main: BrowserTab, side: BrowserTab, shown: PairShown) {
    if side !== self.side {
      // The side page renamed here went (sync took it out or put another in its place): its edit ends first.
      releaseRename()
      keepButton?.resetHover()
      shareHovered = false
      hoveringDone = false
      favicon.show(side, feed: nil)
      // The mug's frame named the side page before (`layout` tags it again for this one while it shows).
      if let keepButton { ViewAnchors.untag(keepButton) }
    }
    let retag = main !== self.main
    self.main = main
    self.side = side
    let wasRenaming = self.shown.renaming
    self.shown = shown
    if retag { tagHalf() }
    if shown.renaming != wasRenaming || shown.renaming != (renameField != nil) { syncRename() }
    needsLayout = true
  }

  /// Hover and colors from the row's layout.
  func take(_ look: Look) {
    let hoverChanged = look.hovering != self.look.hovering
    guard look != self.look else { return }
    self.look = look
    if hoverChanged {
      halfTip?.rowHoveredChanged()
      for tip in tips { tip.rowHoveredChanged() }
      // The buttons' order for this hover (`orderPinned`), from the side page as the pointer comes.
      if look.hovering { orderPinned = (side.id, shown.pinned) }
      if !look.hovering {
        hoveringDone = false
        shareHovered = false
      }
    }
    needsLayout = true
  }

  /// `e2eFrame("tabRow.pairedSide.<main page>")`.
  private func tagHalf() {
    ViewAnchors.untag(self)
    ViewAnchors.tag(self, "tabRow.pairedSide.\(main.id.uuidString)")
  }

  // MARK: Layout

  override func layout() {
    super.layout()
    let h = bounds.height
    let hovering = look.hovering
    let renaming = shown.renaming
    // The buttons (`PairHalfActions`): ⋯ and ✓ (and a pinned page's pin) while hovered, the speaker and the way back from
    // a mini-window as on its own row; 25 pt each, at the half's end. None while it's renamed.
    // ⋯, the pin and ✓ as the person set them (`PageRowLayout`): in their order, or hidden.
    // A pinned page's pin just after its ✓ (`PageRowLayout.items(pinned:)`), in the order the half had as the pointer
    // came (`TabRow.orderPinned`).
    if orderPinned?.page != side.id || !hovering { orderPinned = (side.id, shown.pinned) }
    var wanted: [(Kind, Bool)] = shown.pageRow.items(pinned: orderPinned?.pinned ?? shown.pinned).compactMap { item in
      switch item {
      case .builtIn(.pageMenu): return (.more, hoverSettled && !renaming)
      case .builtIn(.pagePin): return (.pin, hovering && !renaming && (shown.pinned || orderPinned?.pinned == true))
      case .builtIn(.pageDone): return (.done, hovering && !renaming)
      default: return nil
      }
    }
    for kind in [Kind.more, .pin, .done] where !wanted.contains(where: { $0.0 == kind }) { wanted.append((kind, false)) }
    wanted += [
      (.audio, !renaming && (shown.audible || shown.muted)),
      (.share, !renaming && (shown.sharing || hovering && shown.shareInstead)),
      (.mini, !renaming && shown.inMiniWindow),
      (.keep, !renaming && shown.keepLoaded),
    ]
    func width(_ kind: Kind) -> CGFloat {
      switch kind {
      case .more: return TabRow.pairButtonWidth("ellipsis")
      case .pin: return TabRow.pairButtonWidth("dew.pin.fill")
      case .done: return TabRow.pairButtonWidth("checkmark")
      case .audio: return TabRow.pairButtonWidth(shown.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
      case .share: return TabRow.pairButtonWidth(shown.sharing ? ScreenSharePicker.sharingIcon : ScreenSharePicker.shareInsteadIcon)
      case .mini: return TabRow.pairButtonWidth("pip")
      case .keep: return RowSize.symbol(KeepMarkGlyph.rowSide)
      }
    }
    var x = bounds.width - wanted.filter(\.1).reduce(0) { $0 + width($1.0) }
    let actionsMinX = x
    for (kind, shows) in wanted {
      let button = shows ? make(kind) : existing(kind)
      guard let button else { continue }
      button.isHidden = !shows
      button.isEnabled = shows
      if shows {
        button.frame = CGRect(x: x, y: 0, width: width(kind), height: h)
        x += width(kind)
      }
      // The mug's frame names the side page shown now: one tagged for a page this half showed before goes.
      if kind == .keep { ViewAnchors.untag(button) }
      let id: String? = kind == .more ? "tabRow.pairOptions.\(side.id.uuidString)" : kind == .done ? "tabRow.pairDone.\(side.id.uuidString)"
        : kind == .keep ? "tabRow.keepLoaded.\(side.id.uuidString)" : nil
      if let id { if shows { ViewAnchors.tag(button, id) } else { ViewAnchors.untag(button, id: id) } }
    }
    pinButton?.isOn = shown.pinned
    pinButton?.setAccessibilityLabel(shown.pinned ? "Unpin page" : "Pin page")
    audioButton?.shownSymbol = shown.muted ? "speaker.slash.fill" : "speaker.wave.2.fill"
    audioButton?.setAccessibilityLabel(shown.muted ? "Unmute page" : "Mute page")
    let stopShows = shareHovered || ScreenSharePicker.scenarioStopHover == side.id
    shareButton?.shownSymbol = shown.sharing ? (stopShows ? ScreenSharePicker.stopIcon : ScreenSharePicker.sharingIcon)
      : ScreenSharePicker.shareInsteadIcon
    if let shareButton {
      // `e2eFrame("tabRow.screenShare.stop.<page>")` / `("…instead.<page>")` (`ScreenShareRowButtons`).
      let id = side.id.uuidString
      ViewAnchors.untag(shareButton, id: "tabRow.screenShare.\(shown.sharing ? "instead" : "stop").\(id)")
      ViewAnchors.tag(shareButton, "tabRow.screenShare.\(shown.sharing ? "stop" : "instead").\(id)")
    }
    shareButton?.setAccessibilityLabel(shown.sharing ? ScreenSharePicker.stopTitle : ScreenSharePicker.shareInsteadTitle)
    if !(doneButton.map { !$0.isHidden } ?? false) { hoveringDone = false }
    // The icon 10 pt in (`.padding(.leading, PairTile.gap / 2 + 8)`), centered on whole pixels.
    let scale = window?.backingScaleFactor ?? 2
    let iconX: CGFloat = PairTile.gap / 2 + 8
    let faviconSide = RowSize.favicon
    if favicon.size != faviconSide { favicon.size = faviconSide }
    favicon.frame = Pixel.centered(CGSize(width: faviconSide, height: faviconSide), on: CGPoint(x: iconX + faviconSide / 2, y: h / 2),
                                  scale: scale)
    let textX = iconX + faviconSide + Metrics.tabPadding
    // The title up to the buttons' row (`HStack(spacing: 4)`) less the spacer's 5 pt.
    let roomEnd = (renaming ? bounds.width : actionsMinX - 4) - Metrics.tabPadding
    title.isHidden = renaming
    if let renameField {
      let fieldHeight = DewType.height(16)
      renameField.frame = renameField.frame(forAlignmentRect: CGRect(x: textX, y: h / 2 - fieldHeight / 2, width: max(0, roomEnd - textX),
                                                                     height: fieldHeight))
    }
    let struck = hoveringDone && hovering
    let color = NSColor.labelColor.opacity(shown.shownInPanes ? 1 : 0.7)
    let titleLook = TitleLook(text: shown.title, struck: struck, full: shown.shownInPanes)
    if titleLook != shownTitleLook {
      shownTitleLook = titleLook
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineBreakMode = .byTruncatingTail
      var attributes: [NSAttributedString.Key: Any] = [.font: DewType.font(13), .foregroundColor: color,
                                                       .paragraphStyle: paragraph]
      if struck {
        attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        attributes[.strikethroughColor] = color
      }
      title.attributedStringValue = NSAttributedString(string: shown.title, attributes: attributes)
    }
    let th = ceil(title.intrinsicContentSize.height)
    let tw = min(title.intrinsicContentSize.width, max(0, roomEnd - textX + 4))
    // The nudge: hovered a moment on a side page in front, unpinned, not renaming, without its own name, its title not
    // struck through (its ✓ hovered: the title stays in the middle).
    let nudgeShows = hovering && longHover && shown.inFront && !shown.pinned && !renaming && !shown.named && !struck
      && !shown.pageRow.hidesRenameHint
    var titleY = h / 2 - th / 2
    if nudgeShows || nudge != nil {
      let nudge = self.nudge ?? makeNudge()
      let nudgeColor = TabRow.nudgeColor(accent: look.accentAlt)
      if nudge.textColor != nudgeColor { nudge.textColor = nudgeColor }
      let ns = nudge.intrinsicContentSize
      let block = th + ns.height
      titleY = nudgeShows ? h / 2 - block / 2 : h / 2 - th / 2
      let motion = AnimationPolicy.app(.spring(response: 0.2, dampingFraction: 1))
      if nudgeShows != nudgeShown {
        LayerMotion.set(title, frame: CGRect(x: textX - 2, y: titleY, width: tw, height: th), animation: motion)
        if nudgeShows {
          nudge.isHidden = false
          nudge.layer?.opacity = 0
        }
        LayerMotion.set(nudge.layer!, "opacity", to: nudgeShows ? 1 : 0, animation: AnimationPolicy.app(.easeInOut(duration: 0.2)))
        nudgeShown = nudgeShows
      } else {
        title.frame = CGRect(x: textX - 2, y: titleY, width: tw, height: th)
      }
      nudge.frame = CGRect(x: textX - 2, y: titleY + th, width: min(ns.width, max(0, roomEnd - textX + 4)), height: ns.height)
      if !nudgeShows, nudge.layer?.opacity == 0 { nudge.isHidden = true }
    } else {
      title.frame = CGRect(x: textX - 2, y: titleY, width: tw, height: th)
    }
  }

  /// The title as last set (set again only when it changes: setting a field's words lays the window out again).
  private struct TitleLook: Equatable {
    var text: String
    var struck: Bool
    var full: Bool
    var scale = DewType.scale
  }
  private var shownTitleLook: TitleLook?

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    shownTitleLook = nil
    needsLayout = true
  }

  private func makeNudge() -> Label {
    let label = Label(labelWithString: "double-click to rename")
    DewType.track(label, 10)  // caption1
    label.lineBreakMode = .byTruncatingTail
    label.wantsLayer = true
    label.isHidden = true
    addSubview(label, positioned: .above, relativeTo: title)
    nudge = label
    return label
  }

  // MARK: Buttons (`PairHalfActions`)

  private enum Kind { case more, pin, done, audio, share, mini, keep }

  private func existing(_ kind: Kind) -> TabActionButton? {
    switch kind {
    case .more: return moreButton
    case .pin: return pinButton
    case .done: return doneButton
    case .audio: return audioButton
    case .share: return shareButton
    case .mini: return miniButton
    case .keep: return keepButton
    }
  }

  /// `kind`'s button, made the first time it shows (as the row's controls are), with its tooltip and the row's button
  /// hover.
  private func make(_ kind: Kind) -> TabActionButton {
    if let made = existing(kind) { return made }
    let button: TabActionButton
    var tip: (() -> [DewToolTip])?
    switch kind {
    case .more:
      button = TabActionButton(symbol: "ellipsis", rotation: -.pi / 2, drawOnly: drawOnly)
      moreButton = button
      button.setAccessibilityLabel("Page options")
      button.opensMenuOnMouseDown = true
      button.action = { [weak self] in
        guard let self, let more = self.moreButton else { return }
        Menus.menu(TabRowMenu.items(for: self.side, app: self.app, own: PageRowButtons.menuOwn(app: self.app)))
          .popUp(positioning: nil, at: CGPoint(x: 0, y: more.bounds.maxY + 2), in: more)
      }
      button.opensMenu { [weak self] in self.map { TabRowMenu.items(for: $0.side, app: $0.app, own: PageRowButtons.menuOwn(app: $0.app)) } ?? [] }
    case .pin:
      let pin = PinToggle(drawOnly: drawOnly)
      button = pin
      pinButton = pin
      pin.action = { [weak self] in
        guard let self else { return }
        self.pinButton?.resetHover()
        self.app.actions.togglePin(self.side)
      }
      tip = { [weak self] in
        guard let self else { return [] }
        return [DewToolTip(self.side.pinned ? "Unpin page" : "Pin page", shortcut: self.app.keycaps(.togglePinPage))]
      }
    case .done:
      button = TabActionButton(symbol: "checkmark", drawOnly: drawOnly)
      doneButton = button
      button.setAccessibilityLabel("Mark as done")
      button.action = { [weak self] in
        guard let self else { return }
        self.hoveringDone = false
        self.app.markDoneByPointer([self.side])
      }
      button.onHover = { [weak self] on in
        self?.hoveringDone = on
        self?.needsLayout = true
      }
      tip = { [weak self] in
        guard let self else { return [] }
        return [DewToolTip("Mark as done", shortcut: self.side.displayInSideView ? self.app.keycaps(.doneSidePage) : self.app.keycaps(.doneMainPage))]
      }
    case .audio:
      button = TabActionButton(symbol: "speaker.wave.2.fill", drawOnly: drawOnly)
      audioButton = button
      button.action = { [weak self] in
        guard let self else { return }
        self.app.runtime.browser(for: self.side)?.setAudioMuted(!self.side.liveState.isMuted)
      }
    case .share:
      button = TabActionButton(symbol: ScreenSharePicker.sharingIcon, drawOnly: drawOnly)
      shareButton = button
      button.action = { [weak self] in
        guard let self else { return }
        if self.shown.sharing { self.app.runtime.stopScreenShare(involving: self.side) } else { self.app.runtime.shareInstead(self.side) }
      }
      button.onHover = { [weak self] on in self?.shareHovered = on; self?.needsLayout = true }
      tip = { [weak self] in [DewToolTip(self?.shown.sharing == false ? ScreenSharePicker.shareInsteadTitle : ScreenSharePicker.stopTitle)] }
    case .mini:
      button = TabActionButton(symbol: "pip", drawOnly: drawOnly)
      miniButton = button
      button.mirrored = true
      button.setAccessibilityLabel("Back to the main window")
      button.action = { [weak self] in if let self { self.app.effects.returnFromMiniWindow(self.side) } }
      button.onHover = { [weak button] on in button?.shownSymbol = on ? "pip.exit" : "pip" }
      tip = { [weak self] in
        guard let self else { return [] }
        return [DewToolTip("Back to the main window",
                           shortcut: self.side.displayInSideView ? self.app.keycaps(.toggleSidePagePopOut) : self.app.keycaps(.toggleMainPagePopOut))]
      }
    case .keep:
      // Kept loaded: a click lets it unload (with Undo), as on its own row (`TabRow`'s mug).
      button = TabActionButton(symbol: BrowserActions.KeepLoadedCopy.icon, drawOnly: drawOnly)
      keepButton = button
      button.movingGlyph = KeepMarkGlyph()
      button.setAccessibilityLabel(BrowserActions.KeepLoadedCopy.rowMark)
      button.action = { [weak self] in if let self { self.app.actions.setKeepLoaded(false, for: self.side) } }
      tip = { [DewToolTip(BrowserActions.KeepLoadedCopy.rowMark)] }
    }
    button.isHidden = true
    addSubview(button)
    // `pageRowButtonHover(row)`: a button under the pointer keeps the pair's card away (its tooltip has that place).
    let own = button.onHover
    button.onHover = { [weak self] on in
      own?(on)
      self?.row?.pairButtonHovered(on)
    }
    if let tip, !drawOnly {
      let toolTip = ToolTip(on: button, app: app, side: .trailing, rows: tip)
      toolTip.rowHovered = { [weak self] in self?.look.hovering }
      tips.append(toolTip)
    }
    return button
  }

  // MARK: Click, double-click, drag out

  /// The side page in front, as a click on its own row does: showing beside its main page, the keys go to its pane;
  /// else it comes beside it (`PairedSideHalf.bringForward`).
  private func bringForward() {
    let main = self.main, side = self.side, app = self.app
    if let workspace = main.workspace, workspace.primaryTab === main, workspace.secondaryTab === side,
       app.rightPanel.sideViewType == .sideWebView, app.rightPanel.showing {
      if workspace.liveState.focusedOn != .secondary {
        workspace.liveState.focusedOn = .secondary
        app.syncEngineVisibility()
        // A side page given the keys for the first time: the engine hands them straight back to the main page's in this
        // same turn. Once more on the next turn keeps them.
        if workspace.liveState.focusedOn != .secondary {
          DispatchQueue.main.async {
            guard workspace.primaryTab === main, workspace.secondaryTab === side,
                  workspace.liveState.focusedOn != .secondary else { return }
            workspace.liveState.focusedOn = .secondary
            app.syncEngineVisibility()
          }
        }
      }
      return
    }
    app.rightPanel.sideViewType = .sideWebView
    app.actions.goToTab(side)
  }

  /// The press that makes the window key brings nothing forward (`ActivatingPress`): the half takes no click from it.
  /// Its drag out still starts from that press, with another of Dew's windows key and with Dew behind another app (the
  /// sidebar's logged press-and-drag spec).
  private var activatingPress: Int?  // the activating press's event number
  private var activating = false
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    activatingPress = ActivatingPress.isActivating(in: window) ? event?.eventNumber : nil
    return true
  }

  // Pointer action: page-pair-side-click, page-drag-pair-out
  override func mouseDown(with event: NSEvent) {
    mouseDownPoint = convert(event.locationInWindow, from: nil)
    wentFar = false
    activating = activatingPress != nil && activatingPress == event.eventNumber
    activatingPress = nil
    row?.pairPress(true)
  }

  // Pointer action: page-drag-pair-out
  override func mouseDragged(with event: NSEvent) {
    guard !activating, let start = mouseDownPoint, !wentFar, !shown.renaming, !app.sidebar.isDragging else { return }
    let point = convert(event.locationInWindow, from: nil)
    guard hypot(point.x - start.x, point.y - start.y) >= 10 else { return }
    wentFar = true
    row?.pairPress(false)
    TabRow.pairClickForgotten()
    app.dragController.beginTabDrag(side)
  }

  // Pointer action: page-pair-side-click, page-double-click
  override func mouseUp(with event: NSEvent) {
    row?.pairPress(false)
    defer {
      mouseDownPoint = nil
      wentFar = false
    }
    guard mouseDownPoint != nil, !wentFar, !shown.renaming else { return }
    // AppKit counts two quick clicks as a double-click wherever they land: it's this half's only when both were on it,
    // never a click on the main page's half and then one here.
    // The window's activating press isn't a click here: it starts no sequence.
    guard !activating else { TabRow.pairClickForgotten(); return }
    let bothHere = row?.pairClickEnded(on: .side, page: side.id, clicks: event.clickCount) ?? true
    bringForward()
    // A double-click renames the side page, not in select mode.
    // Pointer action: page-double-click
    if event.clickCount >= 2, bothHere, !shown.selectMode {
      renameText = side.overriddenTitle ?? ""
      app.sidebar.renamingTabID = side.id
    }
  }

  /// The side page's menu, as its ⋯ here opens it (the main half's is the main page's).
  // Pointer action: page-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    Menus.menu(TabRowMenu.items(for: side, app: app, own: PageRowButtons.menuOwn(app: app)))
  }

  // MARK: Rename (the side page's, in this half)

  private func syncRename() {
    guard shown.renaming else {
      releaseRename()
      return
    }
    guard renameField == nil else { return }
    let focusesNow = RenameFocus.focusesNow(self)
    let field = SidebarNSTextField(fieldSize: 13, autoFocus: !focusesNow, accent: app.palette.accentAlt)
    field.endsOnClickAway = true
    field.drawsBackground = false
    field.backgroundColor = .clear
    field.isBezeled = false
    field.isBordered = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.lineBreakMode = .byTruncatingTail
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    field.placeholderString = side.renamePlaceholder
    renameText = side.overriddenTitle ?? ""
    field.stringValue = renameText
    field.delegate = self
    addSubview(field)
    renameField = field
    RenameSession.opened &+= 1
    renameSession = RenameSession.opened
    if focusesNow { RenameFocus.focusNow(field) }
  }

  private var isRenaming: Bool { app.sidebar.renamingTabID == side.id }

  /// The field takes its own pointer (the text cursor), and so do the half's buttons: the row's pointing hand stops at
  /// them (`TabRow.movedPointer`).
  func ownsPointer(_ view: NSView) -> Bool {
    view === renameField || view === moreButton || view === pinButton || view === doneButton || view === audioButton || view === miniButton
      || view === keepButton
  }

  /// Fast local hit check in the half's own coordinates (avoids full-window `hitTest` on every pointer move).
  func ownsPointer(at point: NSPoint) -> Bool {
    func hits(_ view: NSView?) -> Bool {
      guard let view, !view.isHidden, view.alphaValue > 0 else { return false }
      return view.frame.contains(point)
    }
    return hits(renameField) || hits(moreButton) || hits(pinButton) || hits(doneButton) || hits(audioButton) || hits(miniButton)
      || hits(keepButton)
  }

  /// Takes the rename field away, ending its edit and letting go of the keyboard first: a field hidden or handed another
  /// page while its editor has the keys would still take them. An edit cut short this way (the half went, or sync took the
  /// side page out or put another in its place while it was renamed) ends as a click away does, keeping what was typed
  /// (`controlTextDidEndEditing`), on the next turn, if that page is still the one being renamed.
  func releaseRename() {
    guard let field = renameField else { return }
    renameField = nil
    let editing = field.currentEditor() != nil
    field.delegate = nil
    if editing {
      field.abortEditing()
      if let window, window.firstResponder === field { window.makeFirstResponder(nil) }
    }
    field.removeFromSuperview()
    needsLayout = true
    guard editing else { return }
    let page = side, typed = renameText.trimmingCharacters(in: .whitespaces), app = self.app
    let session = renameSession
    DispatchQueue.main.async {
      // Only this edit's own session: a rename field opened meanwhile (sync moved the page into another row, which opened
      // its field for the same page) keeps its rename.
      guard app.sidebar.renamingTabID == page.id, RenameSession.opened == session else { return }
      app.actions.endRename(page, typed: typed)
      app.sidebar.renamingTabID = nil
    }
  }

  func controlTextDidBeginEditing(_ notification: Notification) {
    (notification.object as? SidebarNSTextField)?.configureEditor()
  }

  func controlTextDidChange(_ notification: Notification) {
    renameText = (notification.object as? NSTextField)?.stringValue ?? renameText
  }

  /// Clicking away keeps what was typed, as Return does (`PairedSideHalf.resignRename`).
  func controlTextDidEndEditing(_ notification: Notification) {
    guard isRenaming else { return }
    app.actions.endRename(side, typed: renameText.trimmingCharacters(in: .whitespaces))
    app.sidebar.renamingTabID = nil
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
    switch commandSelector {
    case #selector(NSResponder.insertNewline(_:)):
      textView.selectedRange = NSRange(location: 0, length: (textView.string as NSString).length)
      app.actions.renameTab(side, as: renameText.trimmingCharacters(in: .whitespaces))
      let app = self.app
      DispatchQueue.main.async { app.sidebar.renamingTabID = nil }
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      renameText = side.overriddenTitle ?? ""
      app.sidebar.renamingTabID = nil
      return true
    default:
      return false
    }
  }

  // MARK: Accessibility (`accessibilityLabel("Side page: …")`, its press the click)

  override func accessibilityLabel() -> String? { "Side page: \(side.titleForTabRow)" }
  override func accessibilityChildren() -> [Any]? {
    (super.accessibilityChildren() ?? []).filter { child in
      !([title, nudge, favicon] as [NSView?]).compactMap { $0 }.contains { AccessibilityFixes.stands(child, for: $0) }
    }
  }
  override func accessibilityPerformPress() -> Bool {
    bringForward()
    return true
  }
}
