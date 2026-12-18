import AppKit
import DewCore

/// The command bar card (CommandBar/LazySearchView.swift's `LazySearchView` and LazySearchRowViews.swift's rows, in
/// AppKit): a 60 pt header with the icon, the 18 pt field with its ghost completion and the field's key chips (what Tab
/// does, ⌥ Replace, ⇧ Side Page), then the list as tall as its rows up to 450 pt, ending on a whole row, on the panel glass
/// (r14, rim 1 pt in; light mode over a near-opaque fill), clipped 1 pt in, with its faint outline. The same model
/// (`LazySearchModel`) drives it: typing, ↑ ↓ ⇥ ⏎ ⎋, hover and click.
///
/// Each entry into a mode (Tab, or its row) presses the bar in to 98.5 % and springs it back; into a site's search a halo
/// of the site's color also ripples out round it (`SiteSearchHalo`), outside the bar only.
///
/// Incognito's banner on top; ⌥⌘N's bar has an × at its end.
///
/// A mode's chip (`ModeChip`: a filter, Site Search, an omnibox extension) and the picked tags lead the field. Group
/// names show only in History and the command lists; elsewhere each row says its kind on its right.
///
/// Not built yet: tags in History rows (and room made for a row's tags by shortening its title), the history slides
/// (`Stub`).
@MainActor
final class LazySearch: NSView {
  static let maxContentHeight: CGFloat = 450
  static let headerHeight: CGFloat = 60
  /// A row: 45 pt, grown with Text size as the body line does (`DewType.height`).
  static var rowHeight: CGFloat { DewType.height(45) }
  /// "From pages you read": two lines, 56 pt at Default.
  static var passageHeight: CGFloat { DewType.height(56, lines: 2) }
  /// A group name's height: 12 pt medium's line, 10 above and 4 below (`LazySearchSectionHeader`).
  static var sectionHeaderHeight: CGFloat { 14 + sectionLineHeight }
  private static var sectionLineHeight: CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: DewType.font(12, weight: .medium))) }

  private let system: CommandSystem
  private let app: AppState
  /// This opening's model and presentation: a kept card (`ModalLayer`) gets new ones at each opening (`reopen`).
  private(set) var model: LazySearchModel
  private var sessionID: UUID?
  /// False while the kept card waits, hidden, for the next opening: hidden (no clicks, VoiceOver or E2E frames), its
  /// field without the keyboard, and it follows nothing (`close`).
  private(set) var isShown = true
  /// The warm-up layout's bar (`LazySearchView(isWarmUp:)`): its field isn't the command bar's (nor focused), no mode
  /// bounce.
  private let isWarmUp: Bool
  private let clip = SettingsPage.Flipped()  // top-down: its children are framed from the top
  private let glass: PanelGlass
  private let outline = StillShapeLayer()
  private let headerIcon = StillLayer()
  private let field: NavigableField
  private let ghost = Label(labelWithString: "")
  /// The field's key chips: what Tab does ("⇥ Search YouTube", `FieldTabHint`), first, when Tab opens something; then
  /// ⌥ Replace and ⇧ Side Page, in their places whether they apply or not.
  private let tabChip = FieldKeyChip(animatesHover: true)
  private let modifierChips: [(modifier: LazySearchModifiers, chip: FieldKeyChip)]
  /// History: the pick bar in place of the chips, and the footer under the list.
  private let pickCount = Label(labelWithString: "")
  private let removePicked = TextButton(title: "Remove", suffix: "⌥⌘⌫", style: .pick)
  private let cancelPicks = TextButton(title: "Cancel", style: .pick)
  private let viewMore = TextButton(title: "View more", style: .link)
  private let removeResults = TextButton(title: "", style: .removeResults)
  private var footerHeight: CGFloat = 0
  private let scroll = NSScrollView()
  private let list = ListView()
  private var rows: [String: Row] = [:]
  private var historyRows: [String: HistoryRow] = [:]
  private var passageRows: [String: PassageRow] = [:]
  private var answerRows: [String: AnswerRow] = [:]
  /// The answer row's height as laid out, its credit open or not, for `snappedMaxHeight`.
  private var answerHeights: [String: CGFloat] = [:]
  private var lastHistoryEdits = 0
  private var lastLeavesFinished = 0
  private var headers: [String: NSTextField] = [:]
  private var observation: StateObservation?
  private var listHeight: CGFloat = 0
  /// The list ends on a whole row short of its content: it keeps 8 pt under it, as a short list's spacer gives.
  private var listCapped = false
  private var contentHeight: CGFloat = 0
  private var lastHighlight = 0
  private var lastLockGestures: Int
  private var lastOpenInSide: Bool
  private var lastOpenHere: Bool
  private var lastWorkspaceID: UUID?
  /// HighlightState: the highlight moved by the pointer (don't scroll to it). A row's hover takes the highlight only once
  /// the pointer has moved since the rows last changed under it (`model.restingPointer`, `RestingPointer`): the model
  /// rests it as it builds the rows (`LazySearchModel.recompute`: opening, typing, late results), and the keyboard's
  /// scroll does (`keyboardMoved`).
  private var highlightByMouse = false
  /// A mode chip's hover grew or shrank it: the header's next layout moves on this.
  private var pendingHeaderMotion: Animation?
  /// `onChange(of: model.modeEntryCount)` and `onChange(of: model.siteSearch == nil)`.
  private var lastModeEntries: Int
  private var lastInSiteSearch: Bool
  /// The press into a mode and its halo (`bounceIntoMode`), and the halo showing, with its number.
  private var modeBounce: Task<Void, Never>?
  /// The card's own glass shadow (`placeOwnShadow`), and whether it's wanted; the press's scale it follows.
  fileprivate var ownShadow: CardShadow?
  fileprivate var ownShadowWanted = false
  fileprivate var ownShadowScale: CGFloat = 1
  /// The room its own shadow fades within at the window's sides (`placeOwnShadow`'s `fade`).
  fileprivate var ownShadowFade = ShadowFade.none
  private var halo: CALayer?
  private var haloID = 0
  /// Shown in a New Page's own search (`NewPageSearchHost`): no panel glass, outline or shadow of its own (the host
  /// lays the glass under it), its field height and type size, and its rows; nil in the modal layer.
  private(set) var embedded: NewPageSearchLook.Spec?
  /// The rows' height the host leaves under (or over) the field: past it they scroll.
  var embeddedListRoom: CGFloat = 450 { didSet { if embeddedListRoom != oldValue { layOutList(historyMotion: nil); needsLayout = true } } }
  /// Room the host keeps between the field and the rows (`NewPageSearchLook.Spec.listGap`: down to the rows' card).
  var embeddedListGap: CGFloat = 0 { didSet { if embeddedListGap != oldValue { needsLayout = true } } }
  /// How far in from each side the field's row sits on a New Page whose rows are wider than its field (the rows'
  /// overhang, `NewPageSearchLook.Spec.overhang`, and the field card's thinner glass): the icon, chips and field keep to the
  /// well, the rows take the bar's whole width. Beside the well a click falls through to the page (`hitTest`).
  var embeddedHeaderInset: CGFloat = 0 { didSet { if embeddedHeaderInset != oldValue { needsLayout = true } } }
  /// The glass under the list on a New Page (`NewPageSearchLook.Spec.list`): the 8 pt foot, less what the list takes of it.
  private var embeddedFoot: CGFloat = NewPageSearchLook.Spec.pad
  /// The glass's tint (`NewPageSearchContrast.tint`, opaque): the highlighted row's face takes it for the palette's
  /// background on a New Page (`LazySearchRaisedRow.face`), so it holds design rule C10 where the background alone
  /// wouldn't.
  var embeddedRowBackground: NSColor? {
    didSet {
      guard embeddedRowBackground != oldValue else { return }
      for raised in Self.raisedRows(in: self) { raised.backgroundOverride = embeddedRowBackground }
    }
  }
  private static func raisedRows(in view: NSView) -> [LazySearchRaisedRow] {
    view.subviews.flatMap { ($0 as? LazySearchRaisedRow).map { [$0] } ?? raisedRows(in: $0) }
  }
  /// Told when its height for the width changes (the host lays the search out again); `modeChanged`: a mode came or went
  /// with it (its prefix chips changed), so the rows come and go at once (see `bounceIntoMode`).
  var onEmbeddedHeightChange: ((_ modeChanged: Bool) -> Void)?
  /// Told when ⌘T lands on the New Page this search is already showing (`LazySearchModel.showAlreadyHere`): the host
  /// plays its press.
  var onAlreadyHere: (() -> Void)?
  /// The field's caret or selection as the bar was set aside (another bar or a dialog over the New Page): put back as it
  /// comes back.
  private var setAsideSelection: NSRange?
  private var lastFocusRequests = 0
  private var lastCaretRequests = 0
  private var lastAlreadyHere = 0

  /// Draws the rows again when a drawn icon's outline is made (`CommandIcons.changed`).
  private var iconsWatch: CommandIconsWatch?

  init(system: CommandSystem, app: AppState, model: LazySearchModel, sessionID: UUID?, isWarmUp: Bool = false) {
    self.system = system
    self.app = app
    self.model = model
    self.sessionID = sessionID
    self.isWarmUp = isWarmUp
    glass = PanelGlass(app: app)
    lastAlreadyHere = model.alreadyHereRequests
    lastLockGestures = model.env.keyboard.modifierLockGestureCount
    lastOpenInSide = model.openInSide
    lastOpenHere = model.openHere
    lastWorkspaceID = model.env.context.currentWorkspaceID
    lastModeEntries = model.modeEntryCount
    lastInSiteSearch = model.siteSearch != nil
    modifierChips = LazySearchModifiers.allCases.map { (modifier: $0, chip: FieldKeyChip(animatesHover: true)) }
    field = NavigableField(Self.fieldConfig(model, app: app, sessionID: sessionID, insertion: nil, count: model.flatOptions.count, isWarmUp: isWarmUp))
    super.init(frame: .zero)
    // A drawn icon's outline made after the rows drew (off the main thread): drawn again then (`CommandIcons.changed`).
    iconsWatch = CommandIconsWatch { [weak self] in self?.update() }
    wantsLayer = true
    clip.wantsLayer = true
    clip.layer?.masksToBounds = true
    clip.layer?.cornerCurve = .continuous
    addSubview(clip)
    // Our glass in light mode too, no near-opaque fill under it.
    glass.cornerRadius = 14
    glass.rimInset = 1
    clip.addSubview(glass)
    headerIcon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "transform": NSNull()]
    // Over the glass: AppKit keeps the clip's subviews' layers in their order and a sublayer of its own can end up under
    // them, where the card's glass hid the magnifier (and a mode's or site's icon) in every capture.
    headerIcon.zPosition = 1
    clip.layer?.addSublayer(headerIcon)
    DewType.track(ghost, 18)
    ghost.lineBreakMode = .byClipping
    clip.addSubview(ghost)
    clip.addSubview(field.field)
    // A click does what Tab does.
    tabChip.action = { [weak self] in _ = self?.model.handleTab() }
    tabChip.setAccessibilityIdentifier("lazySearch.tabHint")
    clip.addSubview(tabChip)
    for (modifier, chip) in modifierChips {
      chip.action = { [weak self] in self?.model.togglePin(modifier) }
      chip.setAccessibilityIdentifier("lazySearch.modifier.\(modifier.rawValue)")
      clip.addSubview(chip)
    }
    DewType.track(pickCount, 13, weight: .medium, design: .monospacedDigit)
    for view in [pickCount, removePicked, cancelPicks, viewMore, removeResults] as [NSView] { clip.addSubview(view) }
    removePicked.action = { [weak self] in self?.model.removeHistoryPicks() }
    cancelPicks.action = { [weak self] in self?.model.cancelHistoryPicks() }
    viewMore.action = { [weak self] in self?.model.incrementHistoryOptions() }
    removeResults.action = { [weak self] in self?.model.removeAllHistoryResults() }
    // Their tooltips (and VoiceOver hints), made on first hover; Remove's hover eases on fastSnap.
    removePicked.tip(app: app, "Remove the picked pages from history", shortcut: Shortcut(.delete, [.command, .option]).strings, side: .above)
    removePicked.hoverMotion = .fastSnap
    cancelPicks.tip(app: app, "Unpick all", shortcut: ["esc"], side: .above)
    removeResults.tip(app: app, "Remove every page this search finds from history")
    AccessibilityFixes.setIdentifier("lazySearch.historyPickCount", on: pickCount)
    removePicked.setAccessibilityIdentifier("lazySearch.historyRemovePicked")
    cancelPicks.setAccessibilityIdentifier("lazySearch.historyCancelPicks")
    removeResults.setAccessibilityIdentifier("lazySearch.historyRemoveResults")
    ViewAnchors.tag(removePicked, "lazySearch.historyRemovePicked")
    ViewAnchors.tag(removeResults, "lazySearch.historyRemoveResults")
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.hasHorizontalScroller = false
    scroll.verticalScrollElasticity = .allowed
    scroll.documentView = list
    // Its rows have views only in view (`realizeRows`): a scroll makes the ones coming into view, and reads the row
    // under the pointer again (`hover`).
    _ = hover
    clip.addSubview(scroll)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.actions = ["path": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(outline)
    // The overlay's faint resting shadow (white 0.1 at 3 %, r3, 1 down).
    layer?.shadowColor = NSColor(white: 0.1, alpha: 1).cgColor
    layer?.shadowOpacity = 0.03
    layer?.shadowRadius = 3
    layer?.shadowOffset = Shadow.offset(down: 1, for: layer)
    syncModelParts()
    setAccessibilityIdentifier("lazySearch")
    // The E2E frame `lazySearch.card`: the card's frame as laid out, not its press.
    ViewAnchors.tag(self, "lazySearch.card")
    ViewAnchors.anchor(self, "commandBar.panel")  // field and results, as tall as they are
    ViewAnchors.anchor(field.field, "commandBar.field")  // the bar's text field
    observation = StateObservation(value: { [weak self] in self?.readState() ?? Reads() }, changed: { [weak self] _ in self?.update() })
    // A Text size change while it's open: the rows, the ghost and the header drawn again at the new size, the card's
    // height with them (a closed kept card draws afresh at its next opening).
    DewType.observe(self) { [weak self] in
      guard let self, self.isShown else { return }
      self.update()
      self.needsLayout = true
    }
    // The rows under a resting pointer don't take the highlight: the model rested it as it built them
    // (`LazySearchModel.restingPointer`).
    update()
  }

  /// Incognito's banner and ⌥⌘N's ×, as the model asks (made for each model: a kept card's next one may differ). No
  /// banner in an incognito New Page's own search: the page under it is the incognito page.
  private func syncModelParts() {
    let wantsBanner = model.isPrivate && embedded == nil
    if wantsBanner, banner == nil {
      let view = IncognitoBanner()
      clip.addSubview(view)
      banner = view
    } else if !wantsBanner, let view = banner {
      view.removeFromSuperview()
      banner = nil
    }
    if model.opensInMiniWindow, closeButton == nil {
      let button = CloseButton()
      button.action = { [weak self] in self?.model.env.modals.clickOut(keyboardShortcut: true) }
      clip.addSubview(button)
      closeButton = button
    } else if !model.opensInMiniWindow, let button = closeButton {
      button.removeFromSuperview()
      closeButton = nil
    }
  }

  // MARK: Kept between openings

  /// The kept card closes (`ModalLayer`): hidden (out of clicks, VoiceOver and the E2E frames), its field lets go of
  /// the keyboard and belongs to no presentation, and it follows nothing (its observation goes: a closed card reads
  /// nothing, a held ⌘ elsewhere in the window doesn't reach it). Its bounce and halo stop. Its leftover parts are
  /// hidden one by one too (`hideLeftovers`).
  func close() {
    guard isShown else { return }
    isShown = false
    observation?.cancel()
    observation = nil
    modeBounce?.cancel()
    modeBounce = nil
    removeHalo()
    setModePressed(false, animation: nil)
    field.leave()
    followMoves(false)
    hideLeftovers()
    isHidden = true
    removeOwnShadow()
    // Its rows go now, hidden, not in the next opening's key (taking down an opening's hundred rows there cost the next
    // ⌘K's layout about 12 ms).
    clearList()
  }

  /// The list's rows and group names, an opening's own, taken out.
  private func clearList() {
    for row in rows.values { row.removeFromSuperview() }
    for row in historyRows.values { row.removeFromSuperview() }
    for row in passageRows.values { row.removeFromSuperview() }
    for row in answerRows.values { row.removeFromSuperview() }
    for header in headers.values { header.removeFromSuperview() }
    rows = [:]
    historyRows = [:]
    passageRows = [:]
    answerRows = [:]
    headers = [:]
    places = []
    placeByID = [:]
    listIsLazy = false
    // Its rows are gone: none is hovered (no row is left to draw).
    hover.forget()
  }

  /// The kept card opened again, for a new presentation with its new model (`ModalLayer`): it opens as a new card
  /// would. The model holds the query, the highlighted row, the mode, filters and tags, the ghost completion and the
  /// modifier locks. What one opening leaves in the card itself goes here: the list's rows and their state (hover, a
  /// shake) and its scroll position, the header's chips (made again; the key chips' hover and lock start over), the Tab
  /// bounce and halo, the highlight's mouse state (the new model rested the pointer as it built its rows, so rows that
  /// come in under a resting pointer don't take the highlight: `RestingPointer`), the onChange trackers (from the new
  /// model: its values differ from the last one's without anything having changed), and the field (its text and
  /// completion state from the new model; it takes the keyboard once, as a new field does).
  func reopen(model: LazySearchModel, sessionID: UUID?) {
    observation?.cancel()
    observation = nil
    modeBounce?.cancel()
    modeBounce = nil
    removeHalo()
    setModePressed(false, animation: nil)
    self.model = model
    self.sessionID = sessionID
    lastLockGestures = model.env.keyboard.modifierLockGestureCount
    lastOpenInSide = model.openInSide
    lastOpenHere = model.openHere
    lastWorkspaceID = model.env.context.currentWorkspaceID
    lastModeEntries = model.modeEntryCount
    lastInSiteSearch = model.siteSearch != nil
    lastHighlight = 0
    lastHistoryEdits = 0
    lastLeavesFinished = 0
    lastAlreadyHere = model.alreadyHereRequests
    highlightByMouse = false
    pendingHeaderMotion = nil
    heightMotion = nil
    // The list, made again: no rows or group names from the last opening (gone as it closed), at its top.
    clearList()
    scroll.contentView.scroll(to: .zero)
    scroll.reflectScrolledClipView(scroll.contentView)
    // The header's chips: the prefix chips made again, the key chips as new.
    for chip in prefixChips { chip.removeFromSuperview() }
    prefixChips = []
    prefixKey = ""
    tabChip.startOver()
    for (_, chip) in modifierChips { chip.startOver() }
    syncModelParts()
    hideLeftovers()
    isShown = true
    isHidden = false
    field.startOver(Self.fieldConfig(model, app: app, sessionID: sessionID, insertion: nil, count: model.flatOptions.count, isWarmUp: isWarmUp,
                                       embedded: embedded))
    observation = StateObservation(value: { [weak self] in self?.readState() ?? Reads() }, changed: { [weak self] _ in self?.update() })
    followMoves(window != nil)
    update()
  }

  /// What one opening showed in the header and the footer goes hidden: the key chips (⌘T's Replace chip, which ⌘K's
  /// list doesn't offer), History's pick bar and footer, the ghost completion. `layout()` shows again only what this
  /// opening asks for (`shown`), so the card shown again never gives VoiceOver a part the last opening left. Unhiding
  /// the card (`isHidden`) never unhides a part hidden on its own.
  private func hideLeftovers() {
    tabChip.isHidden = true
    for (_, chip) in modifierChips { chip.isHidden = true }
    for view in [pickCount, removePicked, cancelPicks, viewMore, removeResults] as [NSView] { view.isHidden = true }
    ghost.isHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The rows wider than the field: beside the field's row (outside the well, `embeddedHeaderInset`) the picture shows, so a click there
  /// is the page's (`NewPageSearchHost.mouseDown`), as anywhere else round the field card.
  override func hitTest(_ point: NSPoint) -> NSView? {
    if embedded != nil, embeddedHeaderInset > 0, let superview {
      let p = convert(point, from: superview)
      if p.y >= 0, p.y < headerHeight, p.x < embeddedHeaderInset || p.x > bounds.width - embeddedHeaderInset { return nil }
    }
    return super.hitTest(point)
  }

  func dismantle() {
    modeBounce?.cancel()
    field.dismantle()
  }

  /// The header's leading parts, in the bar's points for a header inset (`embeddedHeaderInset`, 0 in the panel): the
  /// icon's 20 pt box, and where the prefix chips start, the field `fieldPullback` before what follows. A New Page's field
  /// at rest draws from these (`NewPageSearchHost.layout`), so its first click moves nothing.
  static func headerIconX(inset: CGFloat) -> CGFloat { 20.5 + 4 - 1 + inset }
  static func headerFieldX(inset: CGFloat) -> CGFloat { 20.5 + 29 + 12 - 1 + inset }
  static let fieldPullback: CGFloat = 5
  /// A page's icon in the header (Lazy Search's for a site, Rename page's): its favicon, or an 18 pt symbol, in the 20 pt
  /// box with 3 pt corners on an image; `color` nil keeps the symbol's own.
  static func headerPageIconStyle(color: NSColor? = nil) -> IconGlyph.Style {
    .init(color: color, fontSize: 18, weight: .medium, size: 20, height: 20, imageCornerRadius: 3)
  }

  /// The header's trailing chips, for a bar `clipWidth` wide (its clip's) and a header inset: where they end, whether a
  /// New Page's header has room for the Tab hint and the modifier chips, each chip's key, and where each lies, right to
  /// left from the end, 8 apart, centered on the header (in the bar's points, moved by `origin`). Returns where the field
  /// ends, 10 before them. A New Page's field at rest draws its chips from these too (`NewPageSearchHost.layout`).
  static func chipsEnd(clipWidth: CGFloat, inset: CGFloat) -> CGFloat { clipWidth + 1 - 20 - inset }
  static func newPageShowsTab(headerWidth: CGFloat) -> Bool { headerWidth >= 520 }
  static func newPageShowsModifiers(headerWidth: CGFloat) -> Bool { headerWidth >= 560 }
  static func chipToken(_ modifier: LazySearchModifiers) -> String {
    modifier == .side ? "shift" : modifier == .here ? "option" : "command"
  }
  static func placeChips(_ chips: [FieldKeyChip], end: CGFloat, headerY: CGFloat, headerHeight: CGFloat,
                         origin: CGPoint = .zero, scale: CGFloat) -> CGFloat {
    var trailing = end
    for chip in chips.reversed() {
      let s = chip.fittingSize
      trailing -= s.width
      chip.frame = Pixel.origin(CGRect(x: trailing, y: headerY + (headerHeight - s.height) / 2, width: s.width, height: s.height), scale: scale)
        .offsetBy(dx: origin.x, dy: origin.y)
      trailing -= 8
    }
    return trailing + 8 - 10
  }

  /// A press on `view` (in this bar) is taken by something of its own: whatever handles a press (a chip, a row, its ✕ or
  /// ⓘ, History's picks and buttons, View more, an answer's links, the scroller). Not the field (its ghost completion
  /// included) and not the bar's glass: its containers and labels, whose press goes on to the page under them. A New
  /// Page's search left under Modern lets these take it, coming back first (`NewPageSearchHost.hitTest`).
  func takesItsOwnPress(_ view: NSView) -> Bool {
    var next: NSView? = view
    while let current = next, current !== self {
      if current === field.field || current === ghost { return false }
      if Self.handlesPress(current) { return true }
      next = current.superview
    }
    return false
  }

  private static func handlesPress(_ view: NSView) -> Bool {
    if let label = view as? NSTextField { return label.isEditable || label.isSelectable }
    if view is NSScrollView || view is NSClipView { return false }
    let viewClass = type(of: view)
    return [#selector(NSView.mouseDown(with:)), #selector(NSView.mouseUp(with:))].contains { selector in
      viewClass.instanceMethod(for: selector) != NSView.instanceMethod(for: selector)
    }
  }

  // MARK: In a New Page

  /// Shows the bar as a New Page's own search laid out by `spec` (`NewPageSearchHost`): the panel's glass, outline and
  /// shadows go (the host lays the backing), the field takes its height and type size. Nil: the panel again.
  func embed(_ spec: NewPageSearchLook.Spec?) {
    guard spec != embedded else { return }
    embedded = spec
    let inPanel = spec == nil
    glass.isHidden = !inPanel
    outline.isHidden = !inPanel
    layer?.shadowOpacity = inPanel ? 0.03 : 0
    if !inPanel { drawsOwnShadow = false }
    DewType.track(field.field, fieldFontSize)
    if spec == nil { embeddedRowBackground = nil }
    syncModelParts()
    update()
    needsLayout = true
  }

  /// Another bar or a dialog came over the New Page: the field lets go of the keyboard and of the command bar's
  /// place, keeping its text and caret on screen, which come back with the page's search (`resume`).
  func setAside() {
    guard embedded != nil else { return }
    if let editor = field.field.currentEditor(), window?.firstResponder === editor { setAsideSelection = editor.selectedRange }
    field.field.commandBarSession = nil
    if CommandBarFieldRegistry.field === field.field { CommandBarFieldRegistry.field = nil }
    field.field.leave()
    sessionID = nil
  }

  /// The New Page's search is back for `sessionID` with the same model: the field takes the command bar's place and
  /// the keyboard again, its caret or selection as it was set aside (selected all when there was none).
  func resume(sessionID: UUID) {
    self.sessionID = sessionID
    field.field.selectionOnFocus = setAsideSelection
    setAsideSelection = nil
    field.update(Self.fieldConfig(model, app: app, sessionID: sessionID, insertion: highlightColor(for: model.selectedOption),
                                  count: model.flatOptions.count, isWarmUp: isWarmUp, embedded: embedded))
    field.field.commandBarSession = sessionID
    CommandBarFieldRegistry.field = field.field
    field.field.startOver(autoFocus: true)
  }

  /// The field's own: the keyboard, its text selected (⌘T on the New Page's search with text).
  func takeKeyboardSelectingAll() {
    guard let window else { return }
    if let editor = field.field.currentEditor(), window.firstResponder === editor {
      editor.selectAll(nil)
    } else {
      field.field.startOver(autoFocus: true)
    }
  }

  /// The field takes the keyboard now (the key that opened the New Page lays it out: `NewPageSearchHost.layOutOpening`).
  @discardableResult
  func focusFieldNow() -> Bool { field.field.takeKeyboardFocus() }

  /// The field takes the keyboard back after it went elsewhere (the New Page's picture clicked), its caret as it was.
  @discardableResult
  func retakeKeyboard() -> Bool { field.field.retakeKeyboard() }

  /// The field's frame in this view (the host's E2E anchor and its click-to-focus area).
  var fieldFrame: CGRect { convert(field.field.frame, from: field.field.superview) }

  private static func fieldConfig(_ model: LazySearchModel, app: AppState, sessionID: UUID?, insertion: NSColor?, count: Int, isWarmUp: Bool,
                                  embedded: NewPageSearchLook.Spec? = nil) -> NavigableField.Config {
    let ghost = model.ghostText
    var config = NavigableField.Config(
      isCommandBar: !isWarmUp, commandBarSession: sessionID, placeholder: model.placeholder,
      text: { model.searchText }, setText: { model.searchText = $0 }, fontSize: 18, fontWeight: .regular, insertionColor: insertion,
      numberOfOptions: count, highlightedIndex: { model.highlightedIndex }, setHighlightedIndex: { model.highlightedIndex = $0 },
      allowComplete: model.isGoToHighlighted, autoCompleteSuggestions: model.autoCompleteSuggestions,
      choose: { model.choose(at: $0) },
      replaceSearchText: ghost.completion.isEmpty ? nil : { model.acceptGhostCompletion() },
      onEmptyDelete: { model.stepBack() },
      onSuggestionChange: { model.setAutocompleteSuggestion($0) },
      cancel: { model.env.modals.clickOut(keyboardShortcut: true) },
      onCommandDelete: { model.removeHighlightedHistory() },
      // ⌘C with nothing selected copies the answer over the bar (only the answer shown: none while the tour's line has
      // its place, `lazySearchAboveBarTaken`; read as the key comes, as the place follows the tour).
      onCopyWhenNothingSelected: { [weak app] in app?.hints?.lazySearchLine == nil && model.copyAnswerAboveBar() },
      onTab: { model.handleTab(backward: $0) },
      textRevision: model.textRevision,
      disabled: model.disabled, selectTextOnSubmit: true, autoFocus: !isWarmUp)
    if let embedded {
      config.fontSize = embedded.fontSize
      // The placeholder in the secondary ink (4.5:1), not AppKit's placeholder gray; while the page frosts (a mode
      // chip, no text) the typing one (brighter in dark).
      config.placeholderColor = model.frostsItsNewPage ? NewPageSearchHost.typingSecondaryInk : NewPageSearchHost.ink(NewPageSearchContrast.secondaryInk)
    }
    return config
  }

  // MARK: State

  private var palette: Palette? { app.palette }

  /// The rows' secondary ink: AppKit's in the panel; on a New Page the primary at 64 % (design rule C9's secondary ink,
  /// tuned), which holds 4.5:1 on the search's glass over every picture (`NewPageSearchContrastTests`). Rows show only
  /// while something is typed, so it's the typing ink (brighter in dark).
  var secondaryInk: NSColor {
    embedded == nil ? .secondaryLabelColor : NewPageSearchHost.typingSecondaryInk
  }

  /// The quieter secondary (group names, a row's kind) at `share` in the panel; on a New Page the secondary ink itself,
  /// which is already as quiet as design rule C10 lets text be.
  func quietInk(_ share: CGFloat) -> NSColor { embedded == nil ? NSColor.secondaryLabelColor.opacity(share) : secondaryInk }

  /// Everything the bar shows, compared as a whole (`StateObservation(value:)`): a write of the same value (the model
  /// re-deriving the same rows as a key goes by) lays nothing out.
  private func readState() -> Reads {
    var r = Reads()
    r.add(model.flatOptions)
    r.add(model.sections)
    r.add(model.highlightedIndex)
    r.add(model.searchText)
    r.add(model.textRevision)
    // The field's inline completions and whether it completes (LazySearchView's field reads both, so a change re-renders
    // it): the engine's suggestions arrive after the text, often with no row changing. Unread here, the field kept the
    // last ones and took the next text's for new arrivals, and reset the model to what it still showed (the bar's text
    // went back to the earlier text: dew-agent's Lazy Search "while Dew Agent works").
    r.add(model.autoCompleteSuggestions)
    r.add(model.isGoToHighlighted)
    r.add(model.activeModifiers)
    r.add(model.lockedModifiers)
    r.add(model.pressedModifiers)
    r.add(model.modifierChips)
    let ghost = model.ghostText
    r.add(ghost.typed)
    r.add(ghost.completion)
    r.add(model.ghostHint(fullText: ghost.typed + ghost.completion))
    r.add(model.placeholder)
    r.add(model.headerIcon)
    r.add(model.filter)
    r.add(model.siteSearch)
    r.add(model.omniboxExtension)
    r.add(model.selectedOption)
    r.add(model.openCredit)
    let tab = model.tabTarget
    r.add(tab?.index)
    r.add(tab?.mode)
    r.add(model.verb(for: model.selectedOption))
    r.add(model.modeEntryCount)
    r.add(model.fieldFocusRequests)
    r.add(model.fieldCaretRequests)
    r.add(model.alreadyHereRequests)
    r.add(model.disabled)
    r.add(model.useSecondaryAction)
    r.add(model.historyEdits)
    r.add(model.historyLeavesFinished)
    r.add(model.historyPicks)
    r.add(model.historyResultCount)
    r.add(model.allMatchingHistoryFound)
    r.add(model.slidOutHistoryURLs)
    r.add(model.gapClosedHistoryURLs)
    r.add(model.leavingHistoryURLs)
    r.add(model.env.keyboard.modifierLockGestureCount)
    r.add(model.env.context.currentWorkspaceID)
    r.add(model.openInSide)
    r.add(model.openHere)
    r.add(PaletteColors(palette))
    r.add(palette?.accentHereModifier)
    r.add(palette?.setting == .magic)
    // The rows' icons, as they load (`CommandImageCache` entries are observable), or as a look ends with none (a page's
    // row then shows the Dew mark, not the square for "still looking": `IconGlyph.remote`), and in dark mode their
    // accents (`DarkFaviconPlate`).
    let dark = ColorMath.isDark(effectiveAppearance)
    for option in model.flatOptions {
      guard let url = option.icon.imageURL else { continue }
      r.add(system.imageCache.image(for: url, offline: model.isPrivate))
      r.add(system.imageCache.foundNothing(for: url))
      if dark { r.add(system.imageCache.accentColor(for: url, offline: true)) }
    }
    // The mode chips' icons and colors (`iconTint`).
    for chip in modeChipSpecs() { if let url = chip.icon?.imageURL { r.add(system.imageCache.accentColor(for: url, offline: model.isPrivate)) } }
    return r
  }

  /// What the header, the footer and the rows show, as plain values: taken from the model and the palette in `update()`;
  /// `layout()` and the rows' `show` read only this.
  private struct Shown {
    var colors = PaletteColors()
    var hereTint: NSColor = Swatch.raspberry
    var headerIcon: Drawn?
    /// What the header's icon is, for VoiceOver (an image before the field: `magnifyingglass`, "Search").
    var headerIconSpec: IconSpec?
    var picking = false
    var pickCount = 0
    var tabHint: String?
    var modifierChips: [LazySearchModifiers] = []
    var locked: LazySearchModifiers = []
    var pressed: LazySearchModifiers = []
    var ghost = NSAttributedString()
    var showsMore = false
    var showsRemove = false
    var historyResultCount = 0
    var sections: [LazySearchSection] = []
    var showsHeaders = false
    var actionText = ""
    var highlighted = 0
    /// `highlightColor(for:)` of the highlighted row ("From pages you read" rows draw their highlight in it).
    var highlightTint: NSColor = .labelColor
    var slides: [CGFloat] = []
    var row = RowContext()
    /// The answer row whose credit its ⓘ opened (`LazySearchModel.openCredit`).
    var openCredit: String?
    /// Something is typed or a mode is on: a New Page's own search shows its live rows then.
    var typing = false

    struct Drawn {
      var glyph: IconGlyph.Drawn
      var safari: Bool
      var frame: CGRect { glyph.frame }
    }
  }

  /// The model's state a row draws from, as plain values (its actions still go to the model, through the bar).
  struct RowContext {
    /// Bumped by every `takeShown()`: a row's glyphs drawn from the image cache are kept for the same revision
    /// (`DrawMemo`), so the rows' relayout for a new width (from `layout()`) reads nothing from the cache.
    var revision = 0
    var isPrivate = false
    var useSecondaryAction = false
    var picking = false
    var picked: Set<URL> = []
    var slidOut: Set<URL> = []
    var searchText = ""
    var accent: NSColor = .accentMain
    var background: NSColor = .staticBackground
    var isMagic = false
    /// The secondary actions' glyph, Enter's text and the subtitle's words (`secondaryIcon`, `secondaryText`,
    /// `secondaryShortDescription`), for those the rows offer.
    var secondary: [LazySearchSecondaryAction: (icon: IconSpec, text: String, short: String)] = [:]

    func isPicked(_ option: LazySearchOption) -> Bool {
      guard case .historyVisit(let url) = option.action else { return false }
      return picked.contains(url)
    }

    func isSlidOut(_ option: LazySearchOption) -> Bool {
      guard case .historyVisit(let url) = option.action else { return false }
      return slidOut.contains(url)
    }
  }

  private var shown = Shown()
  /// The header's icon (a layer) to VoiceOver, made once per icon.
  private var headerIconElement: (spec: IconSpec, element: NSAccessibilityElement)?

  /// The header's icon before the field, an image to VoiceOver (`magnifyingglass`, "Search", or a mode's icon).
  override func accessibilityChildren() -> [Any]? {
    let views = super.accessibilityChildren() ?? []
    guard let spec = shown.headerIconSpec, shown.headerIcon != nil else { return views }
    let reuse = headerIconElement?.spec == spec ? headerIconElement?.element : nil
    guard let element = AccessibilityFixes.iconElement(spec, parent: self, frame: clip.convert(headerIcon.frame, to: self), reuse: reuse)
    else { return views }
    headerIconElement = (spec, element)
    let fieldView: NSView = field.field
    var children = views
    let at = children.firstIndex { ($0 as? NSView).map { $0 === fieldView || fieldView.isDescendant(of: $0) } ?? false } ?? 0
    children.insert(element, at: at)
    return children
  }

  /// One thing a row drew from the image cache, kept while its key (the context's revision and what it drew) holds.
  struct DrawMemo<Value> {
    private var key: [AnyHashable]?
    private var value: [Value] = []

    mutating func get(_ key: [AnyHashable], _ make: () -> Value) -> Value {
      // Drawn again at another Text size (a glyph's size follows it, `DewType.icon`).
      let key = key + [DewType.scale]
      if key == self.key, let kept = value.first { return kept }
      let made = make()
      self.key = key
      value = [made]
      return made
    }
  }

  /// Reads what `Shown` holds (in `update()`, never in `layout()`), the header's icon drawn.
  private func takeShown() {
    var s = Shown()
    s.colors = PaletteColors(palette)
    s.hereTint = palette?.accentHereModifier ?? Swatch.raspberry
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    // A mode's chip carries its icon: the field keeps the plain magnifier then.
    let headerSpec = showsModeChip ? nil : model.headerIcon
    let headerDrawn = headerSpec.flatMap { icon in
      IconGlyph.draw(icon, Self.headerPageIconStyle(),
                         cache: system.imageCache, offline: model.isPrivate, appearance: appearance, scale: scale)
    }
    if let drawn = headerDrawn ?? IconGlyph.draw(.symbol("magnifyingglass"), .init(color: .labelColor, fontSize: 20, weight: .medium, size: 20, height: 20),
                                                     cache: nil, offline: false, appearance: appearance, scale: scale) {
      s.headerIcon = Shown.Drawn(glyph: drawn, safari: headerSpec == .symbol("safari"))
      s.headerIconSpec = headerDrawn != nil ? headerSpec : .symbol("magnifyingglass")
    }
    s.picking = model.isPickingHistory
    s.pickCount = model.historyPicks.count
    s.tabHint = model.tabTarget.map { LazySearchModel.tabHint(for: $0.mode) }
    s.modifierChips = model.modifierChips
    s.locked = model.lockedModifiers
    s.pressed = model.pressedModifiers
    // The ghost completion behind the field: what was typed in clear, then the rest and the hint at secondary 50 %.
    let g = model.ghostText
    let hint = model.ghostHint(fullText: g.typed + g.completion)
    let ghostText = NSMutableAttributedString(string: g.typed, attributes: [.font: DewType.font(fieldFontSize), .foregroundColor: NSColor.clear])
    if !(g.completion.isEmpty && hint == nil) {
      ghostText.append(NSAttributedString(string: g.completion + (hint ?? ""),
                                          attributes: [.font: DewType.font(fieldFontSize), .foregroundColor: quietInk(0.5)]))
      s.ghost = ghostText
    }
    s.historyResultCount = model.historyResultCount
    s.showsMore = model.filter == .history && !model.allMatchingHistoryFound
    s.showsRemove = model.filter == .history && s.historyResultCount > 0
    s.sections = model.sections
    s.showsHeaders = Self.showsHeaders(model.filter)
    s.actionText = model.highlightedActionText
    s.highlighted = model.leavingHistoryURLs.isEmpty ? model.highlightedIndex : model.highlightPastClosingRows
    s.highlightTint = highlightColor(for: model.flatOptions[safe: s.highlighted])
    s.slides = historySlides()
    s.openCredit = model.openCredit
    s.typing = !model.searchText.isEmpty || model.filter != nil || model.siteSearch != nil || model.omniboxExtension != nil
    var row = RowContext()
    row.revision = shown.row.revision &+ 1
    row.isPrivate = model.isPrivate
    row.useSecondaryAction = model.useSecondaryAction
    row.picking = s.picking
    row.picked = model.historyPicks
    row.slidOut = model.slidOutHistoryURLs
    row.searchText = model.searchText
    row.accent = s.colors.accent
    row.background = s.colors.background
    row.isMagic = palette?.setting == .magic
    for option in model.flatOptions {
      guard let action = option.secondaryAction, row.secondary[action] == nil else { continue }
      row.secondary[action] = (model.secondaryIcon(action), model.secondaryText(action), model.secondaryShortDescription(action))
    }
    s.row = row
    shown = s
  }

  /// The changes LazySearchView reacts to with `onChange`.
  private func reactToChanges() {
    let gestures = model.env.keyboard.modifierLockGestureCount
    if gestures != lastLockGestures {
      lastLockGestures = gestures
      model.applyLockGesture(model.env.keyboard.lastLockGestureModifiers)
    }
    if model.openInSide != lastOpenInSide {
      lastOpenInSide = model.openInSide
      model.recompute()
    }
    // Rows follow the app while the bar is open: switching workspace re-reads what's open.
    let workspace = model.env.context.currentWorkspaceID
    if workspace != lastWorkspaceID {
      lastWorkspaceID = workspace
      model.refreshSnapshot()
    }
    if model.openHere != lastOpenHere {
      lastOpenHere = model.openHere
      model.env.modals.blurBackground = !model.openHere && model.env.context.primaryTab?.isNewPage == false
    }
    // Every entry into a mode bounces the bar; a site's search also gets its color's halo (not in ⌥⌘N's floating bar:
    // its panel has only a little room round the bar, and would cut the halo off).
    if model.modeEntryCount != lastModeEntries {
      lastModeEntries = model.modeEntryCount
      bounceIntoMode(haloTint: model.opensInMiniWindow ? nil : model.siteSearch.map { iconTint(siteIcon($0)) })
    }
    // Out of a site's search (⌫, its chip's ✕): its halo goes with it.
    let inSiteSearch = model.siteSearch != nil
    if inSiteSearch != lastInSiteSearch {
      lastInSiteSearch = inSiteSearch
      if !inSiteSearch { removeHalo() }
    }
  }

  /// LazySearchView's `highlightColor(for:)`: the caret's color, and "From pages you read" rows' highlight.
  private func highlightColor(for option: LazySearchOption?) -> NSColor {
    let theme = (accent: palette?.accent ?? .accentMain, accentAlt: palette?.accentAlt ?? .accentSide,
                 here: palette?.accentHereModifier ?? Swatch.raspberry, isMagic: palette?.setting == .magic)
    let active = model.activeModifiers
    if active.contains(.side) { return theme.accentAlt }
    if active.contains(.here) { return theme.here }
    guard let option else { return .labelColor }
    guard option.colorOnHighlight else { return NSColor.secondaryLabelColor.opacity(0.5) }
    if option.shiftOption { return .accentSide }
    if theme.isMagic {
      return option.icon.imageURL.flatMap { system.imageCache.accentColor(for: $0, offline: model.isPrivate) }?.monoChromeSafe ?? .labelColor
    }
    return theme.accent
  }

  private func update() {
    reactToChanges()
    let options = model.flatOptions
    if model.highlightedIndex != lastHighlight {
      let previous = lastHighlight
      lastHighlight = model.highlightedIndex
      keyboardMoved(from: previous, to: model.highlightedIndex, options: options)
    }
    field.update(Self.fieldConfig(model, app: app, sessionID: sessionID, insertion: highlightColor(for: model.selectedOption), count: options.count,
                                  isWarmUp: isWarmUp, embedded: embedded))
    // ⌘T on the New Page's own search with text: the caret back in the field, its text selected.
    if model.fieldFocusRequests != lastFocusRequests {
      lastFocusRequests = model.fieldFocusRequests
      takeKeyboardSelectingAll()
    }
    if model.alreadyHereRequests != lastAlreadyHere {
      lastAlreadyHere = model.alreadyHereRequests
      onAlreadyHere?()
    }
    // Classic's Lazy Search keys on the New Page's own search: the caret back in the field where it was.
    if model.fieldCaretRequests != lastCaretRequests {
      lastCaretRequests = model.fieldCaretRequests
      retakeKeyboard()
    }
    takeShown()
    let modeBefore = prefixKey
    updatePrefixChips()
    // Only History's edits animate (`.smooth(duration: 0.3)` on `historyEdits`), and the gone rows leaving after them in a
    // plain stack (20 rows or fewer: a lazy stack doesn't animate layout, so there the swap is instant); never typing. Off
    // with Reduce Motion. The card's height follows on the same motion (the plain stack's card shrinks smoothly).
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let edited = model.historyEdits != lastHistoryEdits
    let left = model.historyLeavesFinished != lastLeavesFinished && options.count <= 20
    lastHistoryEdits = model.historyEdits
    lastLeavesFinished = model.historyLeavesFinished
    let motion = (edited || left) && !reduceMotion ? AnimationPolicy.app(.smooth(duration: 0.3)) : nil
    let before = fittingHeight
    layOutList(historyMotion: motion)
    if motion != nil, fittingHeight != before { heightMotion = motion }
    needsLayout = true
    // The list's height is worked out from its rows' fixed heights (`layOutList`, `LazySearchView.rowsHeight`):
    // the modal layer places the card again only when that height changes. `DEW_LAZY_SEARCH_LAYOUT_EVERY_KEY=1`
    // (`LazySearchView.layoutEveryKey`): on every update.
    if LazySearchView.layoutEveryKey || fittingHeight != before {
      superview?.needsLayout = true
      if embedded != nil { onEmbeddedHeightChange?(prefixKey != modeBefore) }
    }
  }

  // (A closed kept card follows nothing: its next opening draws afresh.)
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    if isShown { update() }
  }

  /// Leaving its layer, its own shadow goes too (`removeOwnShadow`).
  override func viewWillMove(toSuperview newSuperview: NSView?) {
    if newSuperview !== superview { removeOwnShadow() }
    super.viewWillMove(toSuperview: newSuperview)
  }

  /// The app's moves are followed while the card is shown in a window (`followMoves`).
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    followMoves(isShown && window != nil)
  }

  /// The rows' hover (the highlight, the row's ✕) goes by the app's own mouse events: each move's place in the window,
  /// not the hardware pointer. A row that comes up under a resting pointer isn't hovered until a move comes, and then
  /// the row under that move is entered, wherever the hardware pointer is. Going by their tracking areas only, the rows
  /// got AppKit's enter for the row under the resting pointer as the row was put there, inside the 0.2 s hold-off of
  /// the card's opening, so the highlight stayed, and the next move in place gave nothing. pixel/shell's page-card
  /// blank (macOS 27, 2x) parks the pointer on the third row after New Page opens its bar: the highlight (its ✕
  /// and actions) belongs on that row, and it stayed on the first. So the card follows the app's moves too: each move
  /// reads the row under it (`hover`), as a row's own enter and exit do. Moving on a row leaves the highlight where the
  /// keys put it, as before, except the first move while a hover is held back (`RestingPointer`), which highlights the
  /// row it's on.
  private var moveMonitor: Any?

  private func followMoves(_ on: Bool) {
    if on, moveMonitor == nil {
      // Pointer action: none — highlights the row under the app's own moves
      moveMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
        self?.moved(event)
        return event
      }
    } else if !on, let monitor = moveMonitor {
      NSEvent.removeMonitor(monitor)
      moveMonitor = nil
    }
  }

  private func moved(_ event: NSEvent) {
    guard isShown, let window, event.window === window else { return }
    // While a hover is held back (`RestingPointer`), the first move counts in the row the pointer rested on too, which
    // sends no new enter (LazySearchView's one `.onContinuousHover` on the list, which does nothing otherwise): so the
    // first move of a pointer resting on a row highlights that row without its leaving it, as in a macOS menu.
    if model.restingPointer.restingAt != nil, let id = rowID(at: event.locationInWindow), let index = flatIndex(id) {
      hovered(index)
    }
    hover.sync(at: event.locationInWindow)
  }

  /// The row under the pointer, by its option's id: read again as the list scrolls under a still pointer (momentum
  /// too), on a row's enter or exit (`pointerCrossed`), on the app's moves (`moved`) and once the list is laid out
  /// again (`layOutList`). A page row shows its ✕ under it, and it takes the highlight as a row's enter did (`hovered`).
  /// A scroll under a pointer resting since the keys (or the rows) last moved under it reads nothing: the keys'
  /// highlight and the ✕ stay where they are until the pointer really moves (`RestingPointer`, the rule a row's enter
  /// follows too). From then on the hover, and the highlight with it, follow the rows as they scroll.
  private lazy var hover: ScrollHover<String> = ScrollHover(scroll, scrolled: { [weak self] sync in
    guard let self else { return }
    self.listScrolled()
    // Placing the list moves its rows: the pointer's row is read once they're laid out (`layOutList`).
    guard !self.layingOutList, self.model.restingPointer.pointerMoved() else { return }
    sync()
  }, row: { [weak self] sample in
    self?.rowID(at: sample.windowPoint)
  }, changed: { [weak self] _, id in
    self?.hoverMoved(to: id)
  })

  /// The id of the list's row at `windowPoint` (in the window): nil off the list's visible part or its rows, or while
  /// the card is closed.
  private func rowID(at windowPoint: NSPoint) -> String? {
    let clipView = scroll.contentView
    guard isShown, clipView.bounds.contains(clipView.convert(windowPoint, from: nil)) else { return nil }
    let point = list.convert(windowPoint, from: nil)
    func over(_ row: NSView) -> Bool { row.superview === list && !row.isHidden && row.frame.contains(point) }
    return rows.first { over($0.value) }?.key ?? historyRows.first { over($0.value) }?.key
      ?? passageRows.first { over($0.value) }?.key ?? answerRows.first { over($0.value) }?.key
  }

  /// The flat index of the row of `id`, nil while it isn't in the list.
  private func flatIndex(_ id: String) -> Int? {
    guard let i = placeByID[id], places.indices.contains(i) else { return nil }
    return places[i].index
  }

  /// The pointer came onto the row of `id` (nil: off the rows): a page row's ✕ shows under it alone, and the row takes
  /// the highlight once the pointer has moved since the rows last changed under it (`hovered`).
  private func hoverMoved(to id: String?) {
    var relayout = false
    for (key, row) in rows {
      if row.setRowHovered(key == id) { relayout = true }
    }
    if relayout { rowHoverChanged() }
    if let id, let index = flatIndex(id) { hovered(index) }
  }

  /// A row's enter or exit at `windowPoint`: the hover is read from there (`hover`); an exit lights no row.
  fileprivate func pointerCrossed(at windowPoint: NSPoint, entered: Bool) {
    if entered { hover.sync(at: windowPoint) } else { hover.left(at: windowPoint) }
  }

  /// The header's icon is drawn at the window's scale.
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    if isShown { update() }
  }

  /// `onChange(of: highlightedIndex)`: a key moved it, so the row past it scrolls into view, and the rows it scrolls
  /// under the pointer don't take the highlight until the pointer moves (`RestingPointer`).
  private func keyboardMoved(from previous: Int, to index: Int, options: [LazySearchOption]) {
    guard !highlightByMouse else { highlightByMouse = false; return }
    guard !options.isEmpty else { return }
    let target = index > previous ? min(index + 1, options.count - 1) : max(index - 1, 0)
    // The keyboard scrolls the rows under the pointer.
    model.restingPointer.rest()
    // By its place: the row may have no view yet (out of view, `realizeRows`); the scroll makes it.
    if let i = placeByID[options[target].id], places.indices.contains(i) {
      var frame = places[i].frame
      // The New Page's last row comes into view with its drop shadow under it: the list's end has room for it.
      if embedded != nil, target == options.count - 1 { frame.size.height += NewPageSearchLook.Spec.rowShadowReach }
      list.scrollToVisible(frame)
    }
  }

  /// LazySearchView's `historySlides`: how far each row (by flat index, plus one past the end) sits up, 45 pt per row
  /// above it whose gap is closed.
  private func historySlides() -> [CGFloat] {
    guard !model.gapClosedHistoryURLs.isEmpty else { return [] }
    var slides: [CGFloat] = []
    var above: CGFloat = 0
    for option in model.flatOptions {
      slides.append(above)
      if model.isHistoryGapClosed(option) { above += Self.rowHeight }
    }
    slides.append(above)
    return slides
  }

  /// A row's hover: it takes the highlight once the pointer has moved since the rows last changed under it
  /// (`RestingPointer`), as LazySearchView's row `.onHover` does.
  fileprivate func hovered(_ index: Int) {
    guard model.restingPointer.pointerMoved(), model.highlightedIndex != index else { return }
    highlightByMouse = true
    model.highlightedIndex = index
  }

  fileprivate func clicked(_ index: Int, option: LazySearchOption) {
    if !option.disabled && !model.pickOnClick(option) { model.choose(at: index) }
  }

  /// A click on an answer's line (`LazySearchAnswerRow.choose`): chooses it by id, as the index can move.
  fileprivate func choseAnswer(_ option: LazySearchOption) {
    if !option.disabled, let i = model.flatOptions.firstIndex(where: { $0.id == option.id }) { model.choose(at: i) }
  }

  /// The ⓘ on an answer's row (`LazySearchModel.toggleCredit`): the bar stays open and nothing is chosen.
  fileprivate func toggledCredit(_ option: LazySearchOption) { model.toggleCredit(option) }

  /// A link in the bar (a rates credit's license) opens as a Dew page, as Dew Agent's links do, and the bar closes
  /// (`CommandModalContent`'s `.dewAgentLinks`; not the default browser).
  fileprivate func openCreditLink(_ url: URL) {
    guard let web = DewAgentLinkPolicy.webURL(url) else { return }
    model.env.modals.dismiss()
    _ = app.actions.createTab(in: app.currentWorkspace, url: web, switchToTab: true, displayInSideView: false)
  }

  /// A row's pointer came or went: its ✕ shows only under the pointer.
  fileprivate func rowHoverChanged() { layOutList(historyMotion: nil) }

  // MARK: Rows' look

  /// Group names above the rows only in History and the command lists (`LazySearchView.showsHeaders`).
  static func showsHeaders(_ filter: LazySearchFilter?) -> Bool {
    switch filter {
    case .history, .command, .commandCategory, .newDocs: return true
    default: return false
    }
  }

  /// A group's name as one row's kind: "Pages" → "Page" (`LazySearchView.rowLabel`).
  static func rowLabel(_ section: String) -> String? {
    switch section {
    case "": return nil
    case "Recent pages": return "Recent"
    case "Pages": return "Page"
    case "Commands": return "Command"
    case "Workspaces": return "Workspace"
    case "Agents": return "Agent"
    case "Tags": return "Tag"
    case "Folders": return "Folder"
    case "Favorites": return "Favorite"
    case "With this page": return "Dew Agent"
    case "Settings": return "Setting"
    case "Your reports": return "Report"
    case "From pages you read": return "Read"
    case "Answer": return nil
    default: return section
    }
  }

  /// A row's key caps, in the order they show (`LazySearchRow`: the option's keycaps without "tab", which the field's tab
  /// chip says instead, in macOS's menu order). The one place the row's caps are ordered.
  static func rowKeycaps(_ option: LazySearchOption) -> [String] {
    guard let keycaps = option.keycaps?.filter({ $0 != "tab" }), !keycaps.isEmpty else { return [] }
    return ShortcutModifiers.menuOrdered(keycaps)
  }

  /// `LazySearchView.snappedMaxHeight`: the list's tallest height that ends on a whole row, at most `maxContentHeight`
  /// (45 pt a row, an answer at its measured height, `heights` by option id, else 52; a group name's height above each
  /// named group when they show). With its credit open an answer is taller: counting it short cut the last row.
  static func snappedMaxHeight(_ sections: [LazySearchSection], headers: Bool,
                               heights: [String: CGFloat] = [:]) -> (height: CGFloat, capped: Bool) {
    var height: CGFloat = 0
    var fits: CGFloat = 0
    for section in sections {
      if headers, !section.title.isEmpty { height += sectionHeaderHeight }
      for option in section.options {
        height += heights[option.id] ?? (option.style == .answer ? AnswerRow.height : rowHeight)
        guard height <= maxContentHeight - 8 else { return (max(fits, rowHeight), true) }
        fits = height
      }
    }
    return (maxContentHeight, false)
  }

  // MARK: Size and layout

  /// How the card's next change of height moves (History's edits; nil: at once): the modal layer places the card on it,
  /// and the next `layout()` moves the card's own parts with it, then clears it.
  private(set) var heightMotion: Animation?

  /// The card's height for its width: the header and the list (its rows up to 450 pt, ending on a whole row).
  var fittingHeight: CGFloat {
    if embedded != nil { return headerHeight + (listHeight > 0 ? embeddedListGap + listHeight + embeddedFoot : 0) + footerHeight }
    return bannerHeight + Self.headerHeight + listHeight + (listCapped ? 8 : 0) + footerHeight
  }
  /// The field's band: 60 pt in the panel, the search's field height on a New Page.
  private var headerHeight: CGFloat { embedded?.fieldHeight ?? Self.headerHeight }
  /// The type size of the field and its ghost completion.
  private var fieldFontSize: CGFloat { embedded?.fontSize ?? 18 }
  /// Incognito's banner over the header (`IncognitoSearchBanner`), and ⌥⌘N's ×.
  private var banner: IncognitoBanner?
  /// The prefix chips before the field: the mode chips (a filter, an omnibox extension, Site Search), the picked tags.
  private var prefixChips: [NSView] = []
  private var prefixKey = ""

  /// A mode chip's look (`LazySearchView.modeChip` / `iconTint`) and what its click leaves.
  private struct ModeChipSpec {
    var name: String
    var icon: IconSpec?
    var tint: NSColor
    var remove: @MainActor (LazySearchModel) -> Void
  }

  /// A site's or an extension's color, from its icon (the accent until it's read).
  private func iconTint(_ icon: IconSpec?) -> NSColor {
    icon?.imageURL.flatMap { system.imageCache.accentColor(for: $0, offline: model.isPrivate) }?.monoChromeSafe ?? (palette?.accent ?? .accentMain)
  }

  /// The mode chips, in their order: the filter's (not Reword's), an extension's, Site Search's.
  private func modeChipSpecs() -> [ModeChipSpec] {
    let accent = palette?.accent ?? .accentMain
    var specs: [ModeChipSpec] = []
    if let filter = model.filter, filter != .ai {
      let remove: @MainActor (LazySearchModel) -> Void = { $0.filter = nil }
      switch filter {
      case .agent(let id, let name):
        let asset = model.snapshot.agents.first { $0.id == id }?.logo
        specs.append(ModeChipSpec(name: name, icon: asset.map { .asset($0) } ?? .symbol("cursorarrow.rays"),
                                  tint: Self.agentBrandColor(asset: asset) ?? accent, remove: remove))
      case .askDew:
        specs.append(ModeChipSpec(name: filter.chipName, icon: filter.icon, tint: .accentSide, remove: remove))
      case .app(let id, let name):
        let icon: IconSpec? = AppScopes.app(id: id).map { .favicon(page: $0.url, fallback: "app") }
        specs.append(ModeChipSpec(name: name, icon: icon, tint: iconTint(icon), remove: remove))
      default:
        specs.append(ModeChipSpec(name: filter.chipName, icon: filter.icon, tint: accent, remove: remove))
      }
    }
    if let ext = model.omniboxExtension {
      let icon: IconSpec? = ext.iconURL.map { .image($0, fallback: "puzzlepiece.extension") }
      specs.append(ModeChipSpec(name: ext.name, icon: icon, tint: iconTint(icon), remove: { $0.setOmniboxExtension(nil) }))
    }
    if let site = model.siteSearch {
      let icon = siteIcon(site)
      specs.append(ModeChipSpec(name: site.name, icon: icon, tint: iconTint(icon), remove: { $0.clearSiteSearch() }))
    }
    return specs
  }

  /// A site's icon for its chip and its halo's color: its favicon (a magnifying glass in private browsing).
  private func siteIcon(_ site: SiteSearch) -> IconSpec? {
    let page = URL(string: site.engine.searchURLTemplate.replacingOccurrences(of: "[searchTerms]", with: ""))
    return model.isPrivate ? .symbol("magnifyingglass") : page.map { .favicon(page: $0, fallback: "magnifyingglass") }
  }

  /// An agent's own color, for its chip (from its logo, `LazySearchAgent.logo`).
  static func agentBrandColor(asset: String?) -> NSColor? {
    switch asset {
    case "agent-claude": return NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)
    case "agent-codex": return NSColor(srgbRed: 0.06, green: 0.64, blue: 0.5, alpha: 1)
    case "agent-openclaw": return NSColor(srgbRed: 0.9, green: 0.28, blue: 0.3, alpha: 1)
    case "agent-muse": return NSColor(srgbRed: 0.18, green: 0.42, blue: 1, alpha: 1)
    case "agent-hermes", "agent-grokbot", "agent-cursor", "agent-opencode", "agent-t3code": return .systemGray
    default: return nil
    }
  }

  /// A mode shows as a chip: the field keeps the plain magnifier then (`showsModeChip`).
  private var showsModeChip: Bool {
    (model.filter != nil && model.filter != .ai) || model.omniboxExtension != nil || model.siteSearch != nil
  }

  private func updatePrefixChips() {
    let specs = modeChipSpecs()
    let key = "\(specs.map(\.name))|\(model.filter.map { String(describing: $0) } ?? "")|\(model.siteSearch?.keyword ?? "")"
    if key != prefixKey {
      prefixKey = key
      for chip in prefixChips { chip.removeFromSuperview() }
      prefixChips = []
      for spec in specs {
        let chip = ModeChipView(app: app) { [weak self] in
          guard let self else { return }
          spec.remove(self.model)
        }
        chip.resized = { [weak self] motion in
          self?.pendingHeaderMotion = motion
          self?.needsLayout = true
        }
        clip.addSubview(chip)
        prefixChips.append(chip)
      }
    }
    // Their look on every update: an icon's color arrives once it's read.
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    for (chip, spec) in zip(prefixChips.compactMap { $0 as? ModeChipView }, specs) {
      chip.show(name: spec.name, icon: spec.icon, tint: spec.tint, cache: system.imageCache, offline: model.isPrivate, appearance: appearance, scale: scale)
    }
  }
  private var closeButton: CloseButton?
  private var bannerHeight: CGFloat { banner?.fittingSize.height ?? 0 }

  /// One place in the list, worked out for every row and group name at each `layOutList`: what it is and where it sits.
  /// Past 20 rows only the places in view (`realizedRange`) have views (`realizeRows`); 20 or fewer, every row is made.
  /// ⌘K's list (every command, ~90 rows with their key caps) made and drew every row in the key's handler and its first
  /// commit (measured: the card's layout 116 ms and its commit point 233 ms after ⌘K, the reference build's
  /// 35 and 86). `DEW_COMMAND_ROWS_ALL=1`: every row has its view, as before.
  private struct ListPlace {
    enum Kind { case header, standard, history, passage, answer }
    var kind: Kind
    /// The option's id, or a group name's section id.
    var id: String
    var option: LazySearchOption?
    var title = ""
    /// Its flat index (a row), and the label its kind gives it (rows without group names).
    var index = 0
    var label: String?
    /// Where it sits in the list (a group name: its line's top; its own height comes from its text), and how far it sits
    /// up for the History rows above it whose gap closed.
    var frame: CGRect
    var slide: CGFloat = 0
  }

  static let realizesAllRows = ProcessInfo.processInfo.environment["DEW_COMMAND_ROWS_ALL"] == "1"
  /// The list's places as last laid out, and the place of each row by option id (the keyboard's scroll target).
  private var places: [ListPlace] = []
  private var placeByID: [String: Int] = [:]
  /// More than 20 rows: only the ones in view have views.
  private var listIsLazy = false
  /// `layOutList` is placing the list (its frame's change can scroll it): the scroll's realizing waits for it.
  private var layingOutList = false

  /// The rows from `shown` (never the model: it also runs from `layout()` when the bar's width changes); History's edits
  /// move on `historyMotion`. Every place is worked out; only those in view get views (`realizeRows`).
  private func layOutList(historyMotion: Animation?) {
    let width = max(0, bounds.width > 0 ? bounds.width : 822)
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let sections = shown.sections
    let showsHeaders = shown.showsHeaders
    let highlighted = shown.highlighted
    let context = shown.row
    var y: CGFloat = 0
    var answers: [String: CGFloat] = [:]
    var offset = 0
    let slides = shown.slides
    var placed: [ListPlace] = []
    var seenAnswers = Set<String>()
    for section in sections {
      if showsHeaders, !section.title.isEmpty {
        // Up with the rows above it whose gap closed (`.offset(y: -slides[offset])`), on History's motion.
        placed.append(ListPlace(kind: .header, id: section.id, title: section.title,
                                frame: CGRect(x: 0, y: y, width: width, height: Self.sectionHeaderHeight),
                                slide: slides.isEmpty ? 0 : slides[offset]))
        y += Self.sectionHeaderHeight
      }
      for (rowIndex, option) in section.options.enumerated() {
        let index = offset + rowIndex
        switch option.style {
        case .answer:
          // An answer worked out on the Mac (`LazySearchAnswerRow`): 52 pt, and its credit under it while its ⓘ has it
          // open. One at a time, always made (its height is its credit's).
          let row = answerRows[option.id] ?? {
            let row = AnswerRow(owner: self)
            list.addSubview(row)
            answerRows[option.id] = row
            return row
          }()
          seenAnswers.insert(option.id)
          let answerHeight = row.prepareCredit(option, open: shown.openCredit == option.id, accent: context.accent, width: width)
          // One answer's height at a time.
          answers = [option.id: answerHeight]
          placed.append(ListPlace(kind: .answer, id: option.id, option: option, index: index,
                                  frame: CGRect(x: 0, y: y, width: width, height: answerHeight)))
          y += answerHeight
        case .passage:
          placed.append(ListPlace(kind: .passage, id: option.id, option: option, index: index,
                                  frame: CGRect(x: 0, y: y, width: width, height: Self.passageHeight)))
          y += Self.passageHeight
        case .history:
          // A gone row's gap closes: the rows under it sit 45 pt up per closed row above them (`historySlides`).
          placed.append(ListPlace(kind: .history, id: option.id, option: option, index: index,
                                  frame: CGRect(x: 0, y: y - (slides.isEmpty ? 0 : slides[index]), width: width, height: Self.rowHeight)))
          y += Self.rowHeight
        case .standard, .command:
          placed.append(ListPlace(kind: .standard, id: option.id, option: option, index: index,
                                  label: showsHeaders ? nil : (Self.rowLabel(section.title) ?? (option.isSearchSuggestion ? "Suggestion" : nil)),
                                  frame: CGRect(x: 0, y: y, width: width, height: Self.rowHeight)))
          y += Self.rowHeight
        }
      }
      offset += section.options.count
    }
    y += sections.isEmpty ? 0 : 8
    for (id, row) in answerRows where !seenAnswers.contains(id) { row.removeFromSuperview(); answerRows[id] = nil }
    // A New Page's own search: only its rows (none at rest), in the room the host leaves.
    var embeddedCap: CGFloat?
    var everyRowShown = false
    if let embedded {
      let rowCount = placed.reduce(0) { $0 + ($1.kind == .header ? 0 : 1) }
      let wanted = embedded.shownRows(rowCount, typing: shown.typing)
      everyRowShown = wanted == rowCount
      var cap: CGFloat = 0, counted = 0
      for place in placed {
        if place.kind != .header {
          if counted == wanted { break }
          counted += 1
        }
        cap = place.frame.maxY
      }
      embeddedCap = wanted == 0 ? 0 : cap
    }
    places = placed
    var byID: [String: Int] = [:]
    for (i, place) in placed.enumerated() where place.kind != .header { byID[place.id] = i }
    placeByID = byID
    defer { onListMoved?() }
    listIsLazy = !Self.realizesAllRows && shown.sections.reduce(0, { $0 + $1.options.count }) > 20
    contentHeight = y
    // As tall as the rows, up to the tallest height that ends on a whole row; a capped list keeps 8 pt under it.
    answerHeights = answers
    if let embedded, let embeddedCap {
      // Into the bar's foot when every row shows, so the highlighted last row's shadow is never cut.
      let list = embedded.list(rowsBottom: embeddedCap, contentHeight: y, everyRowShown: everyRowShown)
      listHeight = min(list.height, max(0, embeddedListRoom))
      let whole = listHeight >= list.height
      embeddedFoot = whole ? list.foot : NewPageSearchLook.Spec.pad
      // More rows than shown: the band under the last visible row is the scroll's inset, so the rows still scroll on whole
      // rows above it and that row's shadow shows in it.
      setListBottomInset(whole ? list.inset : 0)
      listCapped = false
    } else {
      let snapped = Self.snappedMaxHeight(sections, headers: showsHeaders, heights: answerHeights)
      listHeight = min(y, snapped.height)
      listCapped = snapped.capped
      setListBottomInset(0)
    }
    // `.padding(.bottom, 12)` under the footer's line (its tallest button).
    removeResults.title = shown.historyResultCount == 1 ? "Remove this result" : "Remove all \(shown.historyResultCount) results"
    footerHeight = shown.showsMore || shown.showsRemove
      ? max(shown.showsMore ? viewMore.fittingSize.height : 0, shown.showsRemove ? removeResults.fittingSize.height : 0) + 12 : 0
    // The list's height first: a shorter list can scroll it back, and the rows in view are the ones at that offset.
    layingOutList = true
    list.frame = CGRect(x: 0, y: 0, width: width, height: y)
    layingOutList = false
    realizeRows(showing: true, motion: historyMotion, highlighted: highlighted, appearance: appearance, scale: scale)
    // The rows may have moved under a still pointer: its row is read again once this pass is done.
    hover.syncSoon()
  }

  /// The list's scroll keeps `inset` under its rows (a New Page's capped list, `NewPageSearchLook.Spec.list`).
  private func setListBottomInset(_ inset: CGFloat) {
    guard scroll.contentInsets.bottom != inset else { return }
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: inset, right: 0)
  }

  /// The part of the list with views: all of a plain list (20 rows or fewer); in a lazy one, what the list shows at its scroll offset (`listHeight` tall: the scroll's own frame
  /// is placed only at the next `layout()`), two rows more each side, as a lazy stack keeps a little past its edges.
  private var realizedRange: ClosedRange<CGFloat> {
    guard listIsLazy else { return -CGFloat.greatestFiniteMagnitude...CGFloat.greatestFiniteMagnitude }
    let top = scroll.contentView.bounds.minY
    let margin = Self.rowHeight * 2
    return (top - margin)...(top + max(listHeight, scroll.contentView.bounds.height) + margin)
  }

  /// Views for the places in view (`realizedRange`); the rest have none (their views go). `showing`: every view in view
  /// shows its place again (a new state: `layOutList`); else only the ones made now (a scroll).
  private func realizeRows(showing: Bool, motion: Animation?, highlighted: Int, appearance: NSAppearance, scale: CGFloat) {
    let range = realizedRange
    func inView(_ frame: CGRect) -> Bool { frame.maxY >= range.lowerBound && frame.minY <= range.upperBound }
    let actionText = shown.actionText
    let context = shown.row
    var seenRows = Set<String>(), seenHeaders = Set<String>()
    for place in places {
      switch place.kind {
      case .header:
        let target = CGRect(x: 0, y: place.frame.minY - place.slide, width: place.frame.width, height: place.frame.height)
        let existing = headers[place.id]
        // On History's motion, a group name still in view where it was goes on with it.
        guard inView(target) || (motion != nil && existing.map { inView($0.frame) } == true) else { continue }
        seenHeaders.insert(place.id)
        guard showing || existing == nil else { continue }
        let header = existing ?? {
          let label = Label(labelWithString: place.title)
          DewType.track(label, 12, weight: .medium)
          list.addSubview(label)
          headers[place.id] = label
          return label
        }()
        header.stringValue = place.title
        header.textColor = quietInk(0.7)
        let h = header.intrinsicContentSize.height
        // 12 pt medium at 70 %, 24 pt in (the label's own 2 pt inset taken off), 10 above and 4 below its line.
        LayerMotion.set(header, frame: CGRect(x: 24 - 2, y: target.minY + 10 + (Self.sectionLineHeight - h) / 2,
                                                  width: max(0, place.frame.width - 48 + 4), height: h),
                            animation: existing == nil ? nil : motion)
      case .answer:
        guard let option = place.option, let row = answerRows[place.id] else { continue }
        seenRows.insert(place.id)
        guard showing else { continue }
        let isHighlighted = place.index == highlighted
        row.frame = place.frame
        row.show(option, index: place.index, highlighted: isHighlighted, actionText: isHighlighted ? actionText : "", context: context,
                 cache: system.imageCache, appearance: appearance, scale: scale)
      case .passage:
        guard let option = place.option, inView(place.frame) else { continue }
        seenRows.insert(place.id)
        let existing = passageRows[place.id]
        guard showing || existing == nil else { continue }
        let row = existing ?? {
          let row = PassageRow(owner: self)
          list.addSubview(row)
          passageRows[place.id] = row
          return row
        }()
        let isHighlighted = place.index == highlighted
        row.frame = place.frame
        row.show(option, index: place.index, highlighted: isHighlighted, highlightColor: isHighlighted ? shown.highlightTint : .clear,
                 actionText: isHighlighted ? actionText : "", context: context, cache: system.imageCache, appearance: appearance,
                 scale: scale)
      case .history:
        guard let option = place.option else { continue }
        let existing = historyRows[place.id]
        guard inView(place.frame) || (motion != nil && existing.map { inView($0.frame) } == true) else { continue }
        seenRows.insert(place.id)
        guard showing || existing == nil else { continue }
        let row = existing ?? {
          let row = HistoryRow(owner: self)
          list.addSubview(row)
          historyRows[place.id] = row
          return row
        }()
        let isHighlighted = place.index == highlighted
        LayerMotion.set(row, frame: place.frame, animation: existing == nil ? nil : motion)
        row.show(option, index: place.index, highlighted: isHighlighted, actionText: isHighlighted ? actionText : "", context: context,
                 cache: system.imageCache, appearance: appearance, scale: scale, slideMotion: existing == nil ? nil : motion)
      case .standard:
        guard let option = place.option, inView(place.frame) else { continue }
        seenRows.insert(place.id)
        let existing = rows[place.id]
        guard showing || existing == nil else { continue }
        let row = existing ?? {
          let row = Row(owner: self)
          // Made again under the pointer: it keeps the hover (`hover`), drawn as it's shown here.
          row.setRowHovered(hover.current == place.id)
          list.addSubview(row)
          rows[place.id] = row
          return row
        }()
        let isHighlighted = place.index == highlighted
        row.frame = place.frame
        row.show(option, index: place.index, highlighted: isHighlighted, actionText: isHighlighted ? actionText : "",
                 label: place.label, context: context, cache: system.imageCache, appearance: appearance, scale: scale)
      }
    }
    for (id, row) in rows where !seenRows.contains(id) { row.removeFromSuperview(); rows[id] = nil }
    for (id, row) in historyRows where !seenRows.contains(id) { row.removeFromSuperview(); historyRows[id] = nil }
    for (id, row) in passageRows where !seenRows.contains(id) { row.removeFromSuperview(); passageRows[id] = nil }
    for (id, header) in headers where !seenHeaders.contains(id) { header.removeFromSuperview(); headers[id] = nil }
  }

  /// The list scrolled (the pointer, or a key's `scrollToVisible`): the rows coming into view get their views.
  private func listScrolled() {
    guard isShown, !layingOutList, !places.isEmpty else { return }
    realizeRows(showing: false, motion: nil, highlighted: shown.highlighted, appearance: effectiveAppearance,
                scale: window?.backingScaleFactor ?? 2)
    onListMoved?()
  }

  /// The side tip's measurements (LazySearchView's `LazySearchTipTargetRowFrameKey` and `LazySearchViewportFrameKey`):
  /// where the row of `optionID` is and the list's visible part, both in the bar from its top left; nil while that row
  /// isn't in the list.
  func tipTarget(optionID: String) -> (row: CGRect, viewport: CGRect)? {
    guard let i = placeByID[optionID], places.indices.contains(i) else { return nil }
    let clip = scroll.contentView
    return (convert(places[i].frame, from: list), convert(clip.bounds, from: clip))
  }

  /// Told when the list scrolls or is laid out again: the side tip follows its row.
  var onListMoved: (() -> Void)?

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let size = bounds.size
    let motion = pendingHeaderMotion
    pendingHeaderMotion = nil
    // History's edits changed the card's height: its parts move with the card (the modal layer moves the card on it).
    let cardMotion = heightMotion
    heightMotion = nil
    // `panelOverlay`: clipped 1 pt in (r13), the 1 pt outline on its edge 0.5 pt in.
    // A New Page's own search: no panel, the clip is the bar's own box (the host lays the glass under it).
    let inPanel = embedded == nil
    LayerMotion.set(clip, frame: inPanel ? bounds.insetBy(dx: 1, dy: 1) : bounds, animation: cardMotion)
    clip.layer?.cornerRadius = inPanel ? 13 : 0
    LayerMotion.set(glass, frame: CGRect(x: -1, y: -1, width: size.width, height: size.height), animation: cardMotion)
    LayerMotion.set(outline, frame: bounds, animation: cardMotion)
    LayerMotion.set(outline, path: Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 13.5), animation: cardMotion)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    let shadowPath = Shapes.continuous(bounds.insetBy(dx: 1, dy: 1), radius: 13)
    if let layer, layer.shadowPath != shadowPath {
      let from = layer.presentation()?.shadowPath ?? layer.shadowPath
      layer.shadowPath = shadowPath
      if let from, let cardMotion = cardMotion.flatMap({ AnimationPolicy.app.enabled ? $0 : nil }),
         let move = cardMotion.caAnimation(keyPath: "shadowPath", in: layer) as? CABasicAnimation {
        move.fromValue = from
        move.toValue = shadowPath
        LayerMotion.startsShown(move)
        layer.add(move, forKey: "dew.shadowPath")
      }
    }
    // Incognito's banner on the card's top, then the header, in the clip's coordinates (1 pt in).
    if let banner {
      banner.frame = CGRect(x: -1, y: -1, width: size.width, height: bannerHeight)
    }
    let headerY: CGFloat = inPanel ? -1 + bannerHeight : 0
    // The field's row keeps to the well, inside the wider rows.
    let headerInset = inPanel ? 0 : embeddedHeaderInset
    let headerWidth = bounds.width - 2 * headerInset
    let iconX = Self.headerIconX(inset: headerInset)
    if let drawn = shown.headerIcon {
      drawn.glyph.apply(to: headerIcon)
      // Leading in its 25 pt frame, centered on the 60 pt header.
      let box = CGRect(x: iconX, y: headerY + (headerHeight - 20) / 2, width: 20, height: 20)
      headerIcon.setAffineTransform(.identity)
      // On a pixel: the 25 pt icon frame (20.5 + 4: a half, rounded right).
      headerIcon.frame = drawn.frame.offsetBy(dx: Pixel.round(box.minX, scale: scale), dy: Pixel.round(box.minY, scale: scale))
      if drawn.safari { headerIcon.setAffineTransform(CGAffineTransform(rotationAngle: -.pi / 2)) }
    }
    // The key chips at the trailing end, 20 pt in, 8 apart: what Tab does ("⇥ Search YouTube") first, when Tab opens
    // something, so a longer or shorter hint never moves the others; then ⌥ Replace and ⇧ Side Page, each in its place
    // (hidden where it doesn't apply), none at all where none applies (⌥⌘N's bar, Dew's own lists).
    let picking = shown.picking
    let tabHint = shown.tabHint
    // On a New Page narrower than the panel the hints go first, so the typed text keeps its room: the modifier chips
    // under 560 pt (⇧ Side Page alone: the New Page's own search has no Replace), the Tab hint under 520.
    let showsTab = !picking && tabHint != nil && (inPanel || Self.newPageShowsTab(headerWidth: headerWidth))
    let showsModifiers = !picking && !shown.modifierChips.isEmpty && (inPanel || Self.newPageShowsModifiers(headerWidth: headerWidth))
    let showsChips = showsTab || showsModifiers
    tabChip.isHidden = !showsTab
    for (_, chip) in modifierChips { chip.isHidden = !showsModifiers }
    // 20 pt in from the card's edge (`clip.bounds.width + 1` in the clip's coordinates): the header's trailing 20 pt
    // counts from the card's edge, not the clip's 1 pt in (from the clip, the chips sat 1 px left).
    var trailing = Self.chipsEnd(clipWidth: clip.bounds.width, inset: headerInset)
    // ⌥⌘N's bar floats alone over another app: an × at its end, 16 pt in, 10 after the field or the chips' 20 pt.
    if let closeButton {
      let end = clip.bounds.width + 1 - 16
      closeButton.frame = CGRect(x: end - 24, y: headerY + (headerHeight - 24) / 2, width: 24, height: 24)
      trailing = closeButton.frame.minX - 10 - (showsChips || picking ? 20 : 0)
    }
    if showsChips {
      var laidOut: [FieldKeyChip] = []
      if let tabHint {
        tabChip.show(token: "tab", word: tabHint, down: false, tint: nil, locked: false, appearance: appearance, scale: scale)
        laidOut.append(tabChip)
      }
      if showsModifiers {
        for (modifier, chip) in modifierChips {
          let token = Self.chipToken(modifier)
          // The New Page's own search keeps no room for a chip it never offers (Replace): ⇧ Side Page sits right after
          // the Tab hint.
          if !inPanel, !shown.modifierChips.contains(modifier) {
            chip.isHidden = true
            continue
          }
          if !shown.modifierChips.contains(modifier), CommandBarKeys.drawn {
            // Its room only (`ModifierChipRoom`), with the keys drawn in one pass.
            chip.showRoom(token: token, word: modifier.shortText, appearance: appearance, scale: scale)
            chip.setAccessibilityValue("")
            chip.isHidden = true
            laidOut.append(chip)
            continue
          }
          let locked = shown.locked.contains(modifier)
          let pressed = shown.pressed.contains(modifier)
          let down = locked || pressed
          let tint = modifier == .side ? shown.colors.accentAlt : shown.hereTint
          chip.show(token: token, word: modifier.shortText, down: down,
                    tint: down ? tint : nil, locked: locked, appearance: appearance, scale: scale)
          chip.setAccessibilityValue(locked ? "locked" : pressed ? "held" : "")
          chip.isHidden = !shown.modifierChips.contains(modifier)
          laidOut.append(chip)
        }
      }
      trailing = Self.placeChips(laidOut, end: trailing, headerY: headerY, headerHeight: headerHeight, scale: scale)
    }
    // History's pick bar: "3 selected", Remove (⌥⌘⌫) on the accent's tint, Cancel; 20 pt from the end (or the ×), 8 apart.
    for view in [pickCount, removePicked, cancelPicks] as [NSView] { view.isHidden = !picking }
    if picking {
      cancelPicks.restyle(tint: nil, appearance: appearance)
      removePicked.restyle(tint: shown.colors.accent, appearance: appearance)
      var x = trailing
      for button in [cancelPicks, removePicked] {
        let size = button.fittingSize
        x -= size.width
        button.frame = CGRect(x: x, y: headerY + (headerHeight - size.height) / 2, width: size.width, height: size.height)
        x -= 8
      }
      pickCount.stringValue = "\(shown.pickCount) selected"
      let ps = pickCount.intrinsicContentSize
      x -= ps.width - 4
      pickCount.frame = CGRect(x: x - 2, y: headerY + (headerHeight - ps.height) / 2, width: ps.width, height: ps.height)
      trailing = x - 10
    }
    // The prefix chips 12 pt after the icon's 29 pt (10 apart), then the field
    // 12 pt on, 5 pt back (`.padding(.leading, -5)`). A mode chip's hover moves them on its spring.
    var fieldX = Self.headerFieldX(inset: headerInset)
    if !prefixChips.isEmpty {
      var x = fieldX
      for (k, chip) in prefixChips.enumerated() {
        let s = chip.fittingSize
        LayerMotion.set(chip, frame: CGRect(x: x, y: headerY + (headerHeight - s.height) / 2, width: s.width, height: s.height),
                            animation: motion, gated: false)
        chip.needsLayout = true
        x += s.width
        if k + 1 < prefixChips.count { x += 10 }
      }
      fieldX = x + 12
    }
    fieldX -= Self.fieldPullback
    let fieldHeight = ceil(field.field.intrinsicContentSize.height)
    let fieldRect = CGRect(x: fieldX, y: headerY + (headerHeight - fieldHeight) / 2, width: max(0, trailing - fieldX), height: fieldHeight)
    // By its alignment rect (as the list modals' field is): its cell's own inset falls outside it. Framed directly, the
    // typed text sat 2 px right. On the pixel grid (a half down and right: the reference logged
    // 244.0/207.0, here 243.5/206.5 before); the clip sits on whole pixels in the card, the card on the window's.
    LayerMotion.set(field.field, frame: Pixel.origin(field.field.frame(forAlignmentRect: fieldRect), scale: scale), animation: motion,
                        gated: false)
    // The ghost completion behind the field (`shown.ghost`: empty when there's nothing to complete) starts at the
    // field's alignment rect; the label's own 2 pt inset comes off.
    ghost.setIfChanged(shown.ghost)
    ghost.isHidden = shown.ghost.length == 0
    LayerMotion.set(ghost, frame: Pixel.origin(fieldRect, scale: scale).offsetBy(dx: -2, dy: 0), animation: motion, gated: false)
    // The list under the header; a capped list keeps 8 pt under it.
    let listY: CGFloat = embedded == nil ? headerY + headerHeight : headerHeight + embeddedListGap
    LayerMotion.set(scroll, frame: CGRect(x: inPanel ? -1 : 0, y: listY, width: size.width, height: listHeight), animation: cardMotion)
    let listBottom = scroll.frame.maxY + (listCapped ? 8 : 0)
    // History's footer: View more… and Remove all N results, 12 apart, at the titles' inset (24 pt), 12 pt above the
    // card's bottom.
    let showsMore = shown.showsMore
    let showsRemove = shown.showsRemove
    viewMore.isHidden = !showsMore
    removeResults.isHidden = !showsRemove
    if showsMore || showsRemove {
      viewMore.restyle(tint: nil, appearance: appearance)
      removeResults.restyle(tint: nil, appearance: appearance)
      let shown = [viewMore, removeResults].filter { !$0.isHidden }
      let lineHeight = shown.map { $0.fittingSize.height }.max() ?? 0
      var x: CGFloat = 24 - 1
      for button in shown {
        let s = button.fittingSize
        LayerMotion.set(button, frame: CGRect(x: x, y: listBottom + (lineHeight - s.height) / 2, width: s.width, height: s.height),
                            animation: cardMotion)
        x += s.width + 12
      }
    }
    if list.frame.width != size.width { layOutList(historyMotion: nil) }
    onListMoved?()
  }

  // MARK: Views

  final class ListView: NSView {
    override var isFlipped: Bool { true }
  }

  /// A command bar row (`LazySearchRow`): 45 pt, the glyph in its 20 × 17 box (a near-black favicon on a light plate in
  /// dark mode, an agent's logo with a hairline rim), the 13 pt title and subtitle, its tags and its place on Shelves (★
  /// Recipes › Baking); on its right, 16 apart: its kind (12 pt, secondary 60 %, not highlighted), the right text, the key
  /// caps; and on the highlighted row "Duplicate ⌘⏎" for an open page, Enter's verb and chevron (secondary), and under the
  /// pointer the ✕. The highlight is the raised glass key (`LazySearchRaisedRow`), 8 pt in.
  final class Row: NSView {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }

    private weak var owner: LazySearch?
    private var option: LazySearchOption?
    private var index = 0
    /// The highlight (`LazySearchHighlight`), made the first time the row is highlighted.
    private var raised: LazySearchRaisedRow?
    private let plate = StillLayer()
    private let icon = StillLayer()
    private let rim = StillShapeLayer()
    private let title = Label(labelWithString: "")
    private let subtitle = Label(labelWithString: "")
    private let kind = Label(labelWithString: "")
    private let right = Label(labelWithString: "")
    private let action = Label(labelWithString: "")
    private let chevron = StillLayer()
    private let subtitleIcon = StillLayer()
    private let keycaps = BarKeys()
    private var duplicateHint: RowDuplicateHint?
    private var removeButton: PageRemoveButton?
    private let shelfChip = RowShelfChip()
    /// The glyph, the dark favicon plate and the subtitle's icon, drawn once per revision.
    private var iconMemo = DrawMemo<IconGlyph.Drawn?>()
    private var plateMemo = DrawMemo<Bool>()
    private var subtitleIconMemo = DrawMemo<IconGlyph.Drawn?>()
    /// The chips VoiceOver reads (they're layers): the shelf chip, one element "On <path>" (`ShelfPathChip`'s `.accessibilityElement(children: .ignore)`), with their frames as
    /// last shown. The elements are made when VoiceOver asks (`accessibilityChildren`), never while typing.
    private var chipItems: [ChipItem] = [] { didSet { if chipItems != oldValue { chipElements = nil } } }
    private var chipElements: [NSAccessibilityElement]?
    /// The glyph and Enter's chevron (layers) as last shown, and their elements for VoiceOver, made once per icon:
    /// images (`doc.on.clipboard` "Paste", `chevron.right` "Forward"; an emoji a text, as "🏠").
    private var axIcon: (spec: IconSpec, frame: CGRect)?
    private var axChevron: CGRect?
    private var iconElement: (spec: IconSpec, element: NSAccessibilityElement)?
    private var chevronElement: NSAccessibilityElement?
    private struct ChipItem: Equatable {
      var label: String
      var button: Bool
      var frame: CGRect
    }
    private var tracking: NSTrackingArea?
    private var rowHovered = false

    init(owner: LazySearch) {
      self.owner = owner
      super.init(frame: .zero)
      wantsLayer = true
      LazySearchRow.stylePlate(plate)
      layer?.addSublayer(plate)
      for l in [icon, chevron, subtitleIcon] {
        l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "transform": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(l)
      }
      rim.fillColor = nil
      rim.lineWidth = 0.5
      layer?.addSublayer(rim)
      layer?.addSublayer(keycaps.layer)
      shelfChip.layer.isHidden = true
      layer?.addSublayer(shelfChip.layer)
      for label in [title, subtitle, kind, right, action] {
        DewType.track(label, 13)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
      }
      DewType.track(kind, 12)
      DewType.track(action, 13, weight: .medium)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// A search suggestion's title: when it starts with what was typed, the typed prefix stays regular secondary ink
    /// and the completed suffix is semibold primary ink; a spelling fix or non-prefix suggestion is semibold primary
    /// throughout.
    private static func suggestionTitle(_ suggestion: String, typed: String, secondaryInk: NSColor) -> NSAttributedString {
      let style = NSMutableParagraphStyle()
      style.lineBreakMode = .byTruncatingTail
      let regular = DewType.font(13)
      let semibold = DewType.font(13, weight: .semibold)
      let prefix = typed.trimmingCharacters(in: .whitespacesAndNewlines)
      if !prefix.isEmpty,
         let match = suggestion.range(of: prefix, options: [.anchored, .caseInsensitive]),
         match.upperBound < suggestion.endIndex {
        let out = NSMutableAttributedString(string: suggestion, attributes: [
          .font: semibold, .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
        ])
        out.addAttributes([.font: regular, .foregroundColor: secondaryInk], range: NSRange(match, in: suggestion))
        return out
      }
      return NSAttributedString(string: suggestion, attributes: [
        .font: semibold, .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
      ])
    }

    func show(_ option: LazySearchOption, index: Int, highlighted: Bool, actionText: String, label: String?,
              context: RowContext, cache: CommandImageCache, appearance: NSAppearance, scale: CGFloat) {
      self.option = option
      self.index = index
      let width = bounds.width, height = bounds.height
      let secondarySelected = highlighted && option.secondaryAction != nil && context.useSecondaryAction
      // The highlight: the raised glass key (`LazySearchHighlight`, no modifier tint).
      LazySearchRaisedRow.place(&raised, in: self, app: owner?.app, frame: LazySearchRow.keyFrame(width: width, height: height),
                                    on: highlighted)
      // The glyph: the secondary action's while it's chosen.
      let glyph = secondarySelected ? option.secondaryAction.flatMap { context.secondary[$0]?.icon } ?? option.icon : option.icon
      let tint: NSColor? = switch option.iconTint {
      case .dewAgent: .accentSide
      case nil: nil
      }
      var x = LazySearchRow.iconX
      // The glyph's 20 pt box (17 tall for an icon-like one), grown with Text size as icons are (`DewType.icon`).
      let box = LazySearchRow.iconBox, boxHeight = LazySearchRow.iconBoxHeight(iconLike: glyph.isIconLike)
      let iconBox = CGRect(x: x, y: (height - boxHeight) / 2, width: box, height: boxHeight)
      if let drawn = iconMemo.get([context.revision, glyph, option.iconTint, appearance.name, scale], {
        IconGlyph.draw(glyph, LazySearchRow.iconStyle(iconLike: glyph.isIconLike, color: tint, wantsAccent: context.isMagic),
                           cache: cache, offline: context.isPrivate, appearance: appearance, scale: scale)
      }) {
        icon.isHidden = false
        drawn.apply(to: icon)
        icon.contentsScale = scale
        icon.setAffineTransform(.identity)
        icon.frame = drawn.frame.offsetBy(dx: iconBox.minX, dy: iconBox.minY)
        if glyph == .symbol("safari") { icon.setAffineTransform(CGAffineTransform(rotationAngle: -.pi / 2)) }
        axIcon = (glyph, icon.frame)
      } else {
        icon.isHidden = true
        axIcon = nil
      }
      // A near-black favicon (luminance under 0.08) on a light 20 pt plate in dark mode (`DarkFaviconPlate`), and an
      // agent's logo tile with a hairline round it (`AgentLogoRim`), both centered on the icon.
      let tile = CGRect(x: iconBox.midX - box / 2, y: iconBox.midY - box / 2, width: box, height: box)
      plate.frame = tile
      plate.isHidden = !plateMemo.get([context.revision, glyph, appearance.name], {
        LazySearchRow.wantsPlate(glyph, cache: cache, appearance: appearance)
      })
      if case .asset(let name) = glyph, name.hasPrefix("agent-") {
        rim.isHidden = false
        rim.frame = tile
        rim.path = Shapes.continuous(CGRect(origin: .zero, size: tile.size).insetBy(dx: 0.25, dy: 0.25), radius: 4.75)
        rim.strokeColor = NSColor.labelColor.opacity(0.14).cgColor(in: appearance)
      } else {
        rim.isHidden = true
      }
      x += box + LazySearchRow.textGap
      // The hints on the right, 16 apart, laid out from the end (the HStack's order backwards).
      var end = width - LazySearchRow.trailingInset
      var placed = false
      func slot(_ w: CGFloat) -> CGFloat {
        if placed { end -= LazySearchRow.hintSpacing }
        placed = true
        end -= w
        return end
      }
      let showsHints = option.style == .standard && !option.disabled && highlighted
      // The ✕ under the pointer only (⌥⌘⌫ from the keyboard, ⌘⌫ with nothing typed before the caret).
      let pointerOver = rowHovered || LazySearchRow.forceHover
      if showsHints, pointerOver, option.shelfItemID != nil || option.isRemovablePage || option.isSuggestion || option.isClosablePage {
        let button = removeButton ?? {
          let button = PageRemoveButton(app: owner?.app)
          addSubview(button)
          removeButton = button
          return button
        }()
        button.isHidden = false
        if option.shelfItemID != nil {
          // ★ Bookmarks: a saved page's ✕ takes it off Shelves (⌥⌘⌫ too), Undo in the toast.
          button.show(help: "Remove from Bookmarks", shortcut: Shortcut(.delete, [.command, .option]).strings)
          button.action = { [weak owner = self.owner] in _ = owner?.model.removeBookmark(option) }
        } else if option.isRemovablePage {
          // Removes the page from history (⌥⌘⌫ does the same), Undo in the toast.
          button.show(help: "Remove from history", shortcut: Shortcut(.delete, [.command, .option]).strings)
          button.action = { [weak owner = self.owner] in _ = owner?.model.removePage(option) }
        } else if option.isSuggestion {
          // A suggestion: not now (it doesn't come back).
          button.show(help: "Not now", shortcut: [])
          button.action = { [weak owner = self.owner] in owner?.model.dismissSuggestion(option) }
        } else {
          // An open page: closes it, Undo with ⌘Z.
          button.show(help: "Close page", shortcut: [])
          button.action = { [weak owner = self.owner] in _ = owner?.model.closePage(option) }
        }
        let bx = slot(22)
        button.frame = CGRect(x: bx, y: (height - 22) / 2, width: 22, height: 22)
      } else {
        removeButton?.isHidden = true
      }
      // An open page that ⌘⏎ duplicates says so on its row ("Duplicate ⌘⏎", before Enter's verb); ⌘ held, its ⌘ is down.
      let duplicable = option.secondaryAction == .duplicate && !option.disabled && option.closableTabID != nil
      // Enter's verb and its chevron, secondary ("Jump ›"); ⌘ held, the secondary action's (not an open page's: its
      // Duplicate hint says that).
      if showsHints {
        let verb = secondarySelected && !duplicable ? option.secondaryAction.flatMap { context.secondary[$0]?.text } ?? actionText : actionText
        action.isHidden = false
        action.stringValue = verb
        action.textColor = barSecondaryInk
        let s = action.intrinsicContentSize
        let ax = slot(s.width - 4 + 4 + 16)
        action.frame = CGRect(x: ax - 2, y: (height - s.height) / 2, width: s.width, height: s.height)
        if let symbol = SymbolImages.image("chevron.right", pointSize: 13, weight: .semibold, color: barSecondaryInk, appearance: appearance, scale: scale) {
          chevron.isHidden = false
          symbol.apply(to: chevron)
          let box = ax + s.width - 4 + 4
          chevron.frame = CGRect(x: box + (16 - symbol.size.width) / 2, y: (height - symbol.size.height) / 2,
                                 width: symbol.size.width, height: symbol.size.height)
          axChevron = chevron.frame
        }
      } else {
        action.isHidden = true
        chevron.isHidden = true
        axChevron = nil
      }
      if showsHints, duplicable {
        let hint = duplicateHint ?? {
          let hint = RowDuplicateHint()
          addSubview(hint)
          duplicateHint = hint
          return hint
        }()
        hint.isHidden = false
        hint.action = { [weak owner = self.owner] in owner?.model.chooseSecondary(option) }
        hint.show(active: context.useSecondaryAction, accent: context.accent, appearance: appearance, scale: scale)
        // Its fill hangs 6 pt past the word and keys each side; they line up with the other hints.
        let hx = slot(hint.contentWidth)
        let hs = hint.fittingSize
        hint.frame = CGRect(x: hx - 6, y: (height - hs.height) / 2, width: hs.width, height: hs.height)
      } else {
        duplicateHint?.isHidden = true
      }
      // The option's key caps (quieter unless highlighted).
      let tokens = LazySearch.rowKeycaps(option)
      if !tokens.isEmpty {
        keycaps.layer.isHidden = false
        keycaps.update(tokens, emphasized: highlighted, appearance: appearance, scale: scale)
        keycaps.place(at: CGPoint(x: slot(keycaps.size.width), y: (height - keycaps.size.height) / 2))
      } else {
        keycaps.layer.isHidden = true
      }
      if let rightText = option.rightText {
        right.isHidden = false
        right.stringValue = rightText
        right.textColor = option.disabled ? barSecondaryInk.opacity(0.8) : .labelColor
        let s = right.intrinsicContentSize
        right.frame = CGRect(x: slot(s.width - 4) - 2, y: (height - s.height) / 2, width: s.width, height: s.height)
      } else {
        right.isHidden = true
      }
      // What kind of row it is ("Page", "Command"), not on the highlighted row.
      if let label, !highlighted {
        kind.isHidden = false
        kind.stringValue = label
        kind.textColor = barQuietInk(0.6)
        let s = kind.intrinsicContentSize
        kind.frame = CGRect(x: slot(s.width - 4) - 2, y: (height - s.height) / 2, width: s.width, height: s.height)
      } else {
        kind.isHidden = true
      }
      end -= LazySearchRow.textGap
      // The title and the subtitle in what's left (labels carry 2 pt of their own each side).
      if option.isSearchSuggestion, !option.disabled {
        title.attributedStringValue = Self.suggestionTitle(option.title, typed: context.searchText, secondaryInk: barSecondaryInk)
      } else {
        DewType.track(title, 13)
        title.stringValue = option.title
        title.textColor = option.disabled ? NSColor.secondaryLabelColor.opacity(0.4) : .labelColor
      }
      let ts = title.intrinsicContentSize
      let available = max(0, end - x)
      let titleWidth = min(ts.width, available + 4)
      title.frame = CGRect(x: x - 2, y: (height - ts.height) / 2, width: titleWidth, height: ts.height)
      let sub: String? = {
        if secondarySelected, let secondary = option.secondaryAction, let words = context.secondary[secondary]?.short { return "– \(words)" }
        guard let subtitle = option.subtitle else { return nil }
        return option.style == .command ? "– \(subtitle)" : subtitle
      }()
      if let sub, !sub.isEmpty {
        subtitle.isHidden = false
        subtitle.stringValue = sub
        subtitle.textColor = option.disabled ? NSColor.secondaryLabelColor.opacity(0.4) : barSecondaryInk
        let ss = subtitle.intrinsicContentSize
        let sx = title.frame.maxX - 2 + LazySearchRow.subtitleGap - 2
        // Its icon 3 pt after it (`IconGlyph`, 12 pt in a 16 pt box, secondary): a workspace's, after its name.
        var iconRoom: CGFloat = 0
        subtitleIcon.isHidden = true
        if let spec = option.subtitleIcon,
           let drawn = subtitleIconMemo.get([context.revision, spec, appearance.name, scale], {
             IconGlyph.draw(spec, .init(color: barSecondaryInk, fontSize: DewType.icon(12), size: DewType.icon(16), height: DewType.icon(16)),
                                cache: cache, offline: context.isPrivate, appearance: appearance, scale: scale)
           }) {
          let box = DewType.icon(16)
          iconRoom = 3 + box
          subtitleIcon.isHidden = false
          drawn.apply(to: subtitleIcon)
          let textWidth = max(0, min(ss.width - 4, end - sx - 2 - iconRoom))
          subtitleIcon.frame = drawn.frame.offsetBy(dx: sx + 2 + textWidth + 3, dy: (height - box) / 2)
        }
        subtitle.frame = CGRect(x: sx, y: (height - ss.height) / 2, width: max(0, min(ss.width, end - sx + 2 - iconRoom)), height: ss.height)
      } else {
        subtitle.isHidden = true
        subtitleIcon.isHidden = true
      }
      let afterText = subtitle.isHidden
        ? title.frame.maxX - 2 : max(title.frame.maxX - 2, subtitleIcon.isHidden ? subtitle.frame.maxX - 2 : subtitleIcon.frame.maxX)
      // Its place on Shelves after the text, 5 pt on ("★ Recipes › Baking", cut at its head when short of room), at 70 %
      // unless the row is highlighted.
      if let shelfPath = option.shelfPath,
         shelfChip.update(path: shelfPath, selected: highlighted, accent: context.accent, maxWidth: end - (afterText + 5),
                          appearance: appearance, scale: scale) != nil {
        shelfChip.layer.isHidden = false
        shelfChip.place(at: CGPoint(x: afterText + 5, y: (height - shelfChip.size.height) / 2))
        shelfChip.layer.opacity = highlighted ? 1 : 0.7
      } else {
        shelfChip.layer.isHidden = true
      }
      var items: [ChipItem] = []
      if let shelfPath = option.shelfPath, !shelfChip.layer.isHidden {
        items.append(ChipItem(label: "On \(shelfPath)", button: false, frame: shelfChip.layer.frame))
      }
      chipItems = items
    }

    /// The glyph first, then the labels and buttons (views) with the shelf chip after the text, Enter's
    /// chevron after its verb: the row's order.
    override func accessibilityChildren() -> [Any]? {
      var children = super.accessibilityChildren() ?? []
      if !chipItems.isEmpty {
        let elements = chipElements ?? chipItems.map { item in
          let element = NSAccessibilityElement()
          element.setAccessibilityRole(item.button ? .button : .group)
          element.setAccessibilityLabel(item.label)
          element.setAccessibilityEnabled(true)  // not "dimmed" (ViewRectElement's)
          element.setAccessibilityParent(self)
          element.setAccessibilityFrameInParentSpace(item.frame)
          return element
        }
        chipElements = elements
        // After the title and the subtitle, before the hints on the right (the row's reading order).
        let after = children.lastIndex { ($0 as AnyObject) === subtitle || ($0 as AnyObject) === title }.map { $0 + 1 } ?? 0
        children.insert(contentsOf: elements as [Any], at: after)
      }
      if let frame = axChevron,
         let element = AccessibilityFixes.iconElement(.symbol("chevron.right"), parent: self, frame: frame, reuse: chevronElement) {
        chevronElement = element
        let after = children.firstIndex { ($0 as AnyObject) === action }.map { $0 + 1 } ?? children.count
        children.insert(element, at: after)
      }
      if let shown = axIcon,
         let element = AccessibilityFixes.iconElement(shown.spec, parent: self, frame: shown.frame,
                                                     reuse: iconElement?.spec == shown.spec ? iconElement?.element : nil) {
        iconElement = (shown.spec, element)
        children.insert(element, at: 0)
      }
      return children
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the row
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    /// The pointer is on the row or not (the card's `hover` alone sets it). True when the list needs laying out again:
    /// only a page row shows anything for it (its ✕).
    @discardableResult
    fileprivate func setRowHovered(_ on: Bool) -> Bool {
      guard on != rowHovered else { return false }
      rowHovered = on
      guard let option else { return false }
      return option.shelfItemID != nil || option.isRemovablePage || option.isSuggestion || option.isClosablePage
    }

    // The highlight follows the pointer as it comes onto a row (`onHover`'s enter), once the pointer has moved since the
    // rows last changed under it (`hovered`, `RestingPointer`). The first move on the row it rested on counts too (the
    // card's `moved`); after that, moving on a row leaves the highlight where it is. The card reads the row under the
    // pointer (`pointerCrossed`): an enter or exit can come late or out of order as the list scrolls.
    // Pointer action: none — highlights the row
    override func mouseEntered(with event: NSEvent) { owner?.pointerCrossed(at: event.locationInWindow, entered: true) }
    // Pointer action: none — highlights the row
    override func mouseExited(with event: NSEvent) { owner?.pointerCrossed(at: event.locationInWindow, entered: false) }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window == nil { rowHovered = false }
    }
    // Pointer action: lazy-search-click
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: lazy-search-click
    override func mouseUp(with event: NSEvent) {
      guard let option, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      owner?.clicked(index, option: option)
    }
  }

  /// Incognito's banner (`IncognitoSearchBanner`): the hat and glasses (13 pt), "Incognito" (12 pt bold) and "Nothing you
  /// type or open here is saved." (12 pt, secondary), 8 pt apart, 16 pt in and 8 above and below, on the incognito
  /// frame's lavender at 14 % in the card's top corners.
  final class IncognitoBanner: NSView {
    private let fill = StillLayer()
    private let hat = StillLayer()
    private let name = Label(labelWithString: "Incognito")
    private let note = Label(labelWithString: "Nothing you type or open here is saved.")

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      fill.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
      fill.cornerRadius = 14
      fill.cornerCurve = .continuous
      layer?.addSublayer(fill)
      layer?.addSublayer(hat)
      DewType.track(name, 12, weight: .bold)
      DewType.track(note, 12)
      note.textColor = .secondaryLabelColor
      note.lineBreakMode = .byTruncatingTail
      addSubview(name)
      addSubview(note)
      // One text to VoiceOver: its words joined, its labels not elements of their own (checked 27 Nov: an
      // unknown element and two loose texts here before).
      name.setAccessibilityElement(false)
      note.setAccessibilityElement(false)
      setAccessibilityElement(true)
      setAccessibilityRole(.staticText)
      setAccessibilityValue("Incognito, Nothing you type or open here is saved.")
      setAccessibilityIdentifier("lazySearch.incognitoBanner")
      ViewAnchors.tag(self, "lazySearch.incognitoBanner")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// The hat and glasses as `DewImage.symbol(.incognito).font(.system(size: 13))` draws them: the custom symbol at its own
    /// size for a 13 pt font (not squeezed to 13 pt tall), which makes the HStack, and so the banner, 4 pt taller than
    /// its text (the card was 4 pt short in private browsing).
    private var hatImage: NSImage? {
      guard let image = DewImage.nsImage(named: DewSymbol.incognito.rawValue) else { return nil }
      return image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)) ?? image
    }

    override var fittingSize: NSSize {
      NSSize(width: 0, height: ceil(max(name.intrinsicContentSize.height, hatImage?.size.height ?? 13)) + 16)
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      fill.frame = bounds
      fill.backgroundColor = InkGlass.searchBanner.cgColor(in: appearance)
      var x: CGFloat = 16
      if let image = hatImage {
        let scale = window?.backingScaleFactor ?? 2
        // `SymbolImages`' bitmap at its own size on whole pixels; the text after it spaced by the symbol's own width.
        if let drawn = SymbolImages.image(DewSymbol.incognito.rawValue, pointSize: 13, color: NSColor.labelColor, appearance: appearance, scale: scale) {
          drawn.apply(to: hat)
          hat.frame = Pixel.origin(CGRect(x: x, y: (bounds.height - drawn.size.height) / 2, width: drawn.size.width, height: drawn.size.height),
                                   scale: scale)
          x += image.size.width + 8
        }
      }
      let ns = name.intrinsicContentSize
      name.frame = CGRect(x: x - 2, y: (bounds.height - ns.height) / 2, width: ns.width, height: ns.height)
      x += ns.width - 4 + 8
      let ts = note.intrinsicContentSize
      note.frame = CGRect(x: x - 2, y: (bounds.height - ts.height) / 2, width: max(0, min(ts.width, bounds.width - 16 - x + 4)), height: ts.height)
    }
  }

  /// ⌥⌘N's ×: 11 pt bold, primary at 45 % (70 % hovered) on primary 7 % (12 %), 24 pt, r6; closes the bar as Esc does.
  final class CloseButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    private let glyph = StillLayer()
    private var hovering = false
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      layer?.cornerRadius = Metrics.tabActionCornerRadius
      layer?.cornerCurve = .continuous
      layer?.addSublayer(glyph)
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityLabel("Close")
      setAccessibilityIdentifier("lazySearch.close")
      ViewAnchors.tag(self, "lazySearch.close")
      Pointer.button(self)
    }

    /// The pointing hand (`.dewPlain`).

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      layer?.backgroundColor = NSColor.labelColor.opacity(hovering ? 0.12 : 0.07).cgColor(in: appearance)
      if let image = SymbolImages.image("xmark", pointSize: 11, weight: .bold, color: NSColor.labelColor.opacity(hovering ? 0.7 : 0.45),
                                       appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: glyph)
        glyph.frame = CGRect(x: (bounds.width - image.size.width) / 2, y: (bounds.height - image.size.height) / 2, width: image.size.width,
                             height: image.size.height)
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
  }

  /// "From pages you read" (`LazySearchPassageRow`): 56 pt, two lines. The title (13 pt) and "– site" (secondary), then
  /// the passage around the words (12 pt, secondary) with each typed word marked where it starts a word (primary on
  /// yellow at 28 %), and when it was read at the end (12 pt, secondary; the action and its chevron while highlighted).
  final class PassageRow: NSView {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    private weak var owner: LazySearch?
    private var option: LazySearchOption?
    private var index = 0
    /// The highlight (`LazySearchHighlight()`: Lazy Search's raised key, as every other row of it; the action keeps its
    /// accent), made the first time the row is highlighted.
    private var raised: LazySearchRaisedRow?
    private let icon = StillLayer()
    /// The glyph, drawn from the image cache once per revision (`DrawMemo`).
    private var iconMemo = DrawMemo<IconGlyph.Drawn?>()
    private let title = Label(labelWithString: "")
    private let site = Label(labelWithString: "")
    private let passage = Label(labelWithString: "")
    private let right = Label(labelWithString: "")
    private let action = Label(labelWithString: "")
    private let chevron = StillLayer()
    private var tracking: NSTrackingArea?

    init(owner: LazySearch) {
      self.owner = owner
      super.init(frame: .zero)
      wantsLayer = true
      for l in [icon, chevron] {
        l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(l)
      }
      for label in [title, site, passage, right, action] {
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
      }
      DewType.track(title, 13)
      DewType.track(site, 13)
      site.textColor = barSecondaryInk
      DewType.track(right, 12)
      right.textColor = barSecondaryInk
      DewType.track(action, 13, weight: .medium)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The passage with each typed word marked where it starts a word (case and accents ignored, as Hindsight matches).
    private static func marked(_ text: String, query: String) -> NSAttributedString {
      let out = NSMutableAttributedString(string: text, attributes: [.font: DewType.font(12), .foregroundColor: NSColor.secondaryLabelColor])
      let words = HindsightWords.query(query).allWords.filter { $0.count >= 2 }
      for word in words {
        var from = text.startIndex
        while let found = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
          let startsWord = found.lowerBound == text.startIndex || !text[text.index(before: found.lowerBound)].isLetter
          if startsWord {
            let range = NSRange(found, in: text)
            out.addAttributes([.foregroundColor: NSColor.labelColor, .backgroundColor: NSColor.systemYellow.withAlphaComponent(0.28)], range: range)
          }
          from = found.upperBound
        }
      }
      return out
    }

    func show(_ option: LazySearchOption, index: Int, highlighted: Bool, highlightColor: NSColor, actionText: String,
              context: RowContext, cache: CommandImageCache, appearance: NSAppearance, scale: CGFloat) {
      self.option = option
      self.index = index
      let width = bounds.width, height = bounds.height
      LazySearchRaisedRow.place(&raised, in: self, app: owner?.app, frame: CGRect(x: 8, y: 0, width: width - 16, height: height),
                                    on: highlighted)
      var x: CGFloat = 8 + 16
      let glyph = option.icon
      let boxHeight: CGFloat = glyph.isIconLike ? 17 : 20
      if let drawn = iconMemo.get([context.revision, glyph, appearance.name, scale], {
        IconGlyph.draw(glyph, .init(color: nil, fontSize: 16, size: 20, height: boxHeight, imageCornerRadius: 3, templateRendering: true,
                                        wantsAccent: context.isMagic),
                           cache: cache, offline: context.isPrivate, appearance: appearance, scale: scale)
      }) {
        icon.isHidden = false
        drawn.apply(to: icon)
        icon.contentsScale = scale
        // A glyph on whole pixels (a 17 pt box in a 52 pt row starts on a half point).
        let placed = drawn.frame.offsetBy(dx: x, dy: (height - boxHeight) / 2)
        icon.frame = glyph.isIconLike ? Pixel.origin(placed, scale: scale) : placed
      } else {
        icon.isHidden = true
      }
      x += 20 + 12
      var end = width - 8 - 16
      chevron.isHidden = !highlighted
      action.isHidden = !highlighted
      right.isHidden = highlighted || option.rightText == nil
      if highlighted {
        if let symbol = SymbolImages.image("chevron.right", pointSize: 13, weight: .semibold, color: highlightColor, appearance: appearance, scale: scale) {
          symbol.apply(to: chevron)
          end -= 16
          chevron.frame = CGRect(x: end + (16 - symbol.size.width) / 2, y: (height - symbol.size.height) / 2, width: symbol.size.width,
                                 height: symbol.size.height)
        }
        action.stringValue = actionText
        action.textColor = highlightColor
        let s = action.intrinsicContentSize
        end -= 4 + s.width
        action.frame = CGRect(x: end, y: (height - s.height) / 2, width: s.width, height: s.height)
        end -= 15
      } else if let time = option.rightText {
        right.stringValue = time
        let s = right.intrinsicContentSize
        end -= s.width
        right.frame = CGRect(x: end, y: (height - s.height) / 2, width: s.width, height: s.height)
        end -= 12
      } else {
        end -= 12
      }
      // Two lines, 2 pt apart, centered.
      title.stringValue = option.title
      title.textColor = .labelColor
      let ts = title.intrinsicContentSize
      passage.attributedStringValue = Self.marked(option.passage ?? "", query: context.searchText)
      let ps = passage.intrinsicContentSize
      let block = ts.height + 2 + ps.height
      let top = (height - block) / 2
      let room = max(0, end - x)
      let titleWidth = min(ts.width, room + 4)
      title.frame = CGRect(x: x - 2, y: top, width: titleWidth, height: ts.height)
      if let s = option.subtitle, !s.isEmpty {
        site.isHidden = false
        site.stringValue = "– \(s)"
        let ss = site.intrinsicContentSize
        let sx = title.frame.maxX - 2 + 5 - 2
        site.frame = CGRect(x: sx, y: top, width: max(0, min(ss.width, end - sx + 2)), height: ss.height)
      } else {
        site.isHidden = true
      }
      passage.frame = CGRect(x: x - 2, y: top + ts.height + 2, width: min(ps.width, room + 4), height: ps.height)
      setAccessibilityElement(true)
      setAccessibilityLabel("\(option.title), \(option.passage ?? "")")
      ViewAnchors.tag(self, "lazySearch.passage.\(option.url?.absoluteString ?? option.id)")
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the row
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — highlights the row
    override func mouseEntered(with event: NSEvent) { owner?.pointerCrossed(at: event.locationInWindow, entered: true) }
    // Pointer action: none — highlights the row
    override func mouseExited(with event: NSEvent) { owner?.pointerCrossed(at: event.locationInWindow, entered: false) }
    // Pointer action: lazy-search-click
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: lazy-search-click
    override func mouseUp(with event: NSEvent) {
      guard let option, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      owner?.clicked(index, option: option)
    }
  }
}

extension LazySearch {
  /// An answer worked out on the Mac, as Spotlight and Raycast show a sum: a 52 pt line, its kind's glyph in the
  /// 20 × 17 box, what it answers (13 pt, secondary, cut at its tail) 12 pt on, then the answer at the end, large and
  /// bold (22 pt semibold, monospaced digits, primary), shrinking to half its size rather than being cut (a cut number
  /// reads as another value); on the highlighted row "Copy ›" (13 pt medium, secondary, a 13 pt semibold chevron in
  /// 16 pt) 27 pt after it. 12 apart, 24 pt in each side, on the rows' raised glass key (`LazySearchRaisedRow`, 8 pt
  /// in) when highlighted, round the line and its open credit. VoiceOver hears the line as one button, `spoken` (else
  /// "answer, question"), with what Enter does as its hint; pressing it chooses the row, as a click on the line does.
  ///
  /// A row with a credit (an answer's rates, cited) has the ⓘ 6 pt after what it answers (12 pt, `info.circle`,
  /// secondary at 0.8; open, `info.circle.fill` at 1.0, in 18 × 18): its click opens or closes the credit under the
  /// line, the bar stays and nothing is chosen. The credit: 12 pt secondary plain words, the app's own links on their
  /// words in Dew's accent (`LazySearchLocalAnswer.creditText`), 48 pt in, 16 before the end, 10 under. Only the line
  /// takes the row's click (Copy); a click on the credit's link opens it as a Dew page and the bar closes.
  ///
  /// Over the bar (`aboveBar`, in `LazySearchAnswerAboveBar`): a list row's height (45 pt), "⌘ C" (`copyKeys`, the
  /// bar's keys, emphasized under the pointer) then "Copy" 8 pt after them, always on the right, as no ⏎ reaches it;
  /// the credit opens above the line (10 over it; the line stays by the bar, its ⓘ under the pointer), at most
  /// `creditRoom` tall, then scrolled. Its click, ⓘ and link go to `aboveBar`'s actions, not to a list.
  final class AnswerRow: NSView {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    static var height: CGFloat { DewType.height(52) }

    /// Over the bar: what a click on the line, the ⓘ and the credit's link do (`LazySearchAnswerAboveBar`'s row).
    struct AboveBar {
      var choose: () -> Void
      var toggleCredit: () -> Void
      var openLink: (URL) -> Void
    }

    private weak var owner: LazySearch?
    private let aboveBar: AboveBar?
    /// Where the line is in the row: under the open credit over the bar, else at the top.
    private var lineY: CGFloat = 0
    private var lineHeight: CGFloat { aboveBar == nil ? Self.height : LazySearch.rowHeight }
    /// The credit's text height and what shows of it (less when it scrolls in `creditRoom`).
    private var creditTextHeight: CGFloat = 0
    private var creditShownHeight: CGFloat = 0
    /// Over the bar: the open credit in a scroll view when it's taller than the room over the bar.
    private var creditScroll: NSScrollView?
    /// Over the bar: "⌘ C" before "Copy" (`BarKeys(tokens: ["command", "c"], emphasized: highlighted)`).
    private var copyKeys: BarKeys?
    private var option: LazySearchOption?
    private var index = 0
    /// What the raised key reads its palette from (the list's, or the bar's over it).
    private let app: AppState?
    /// The highlight (`LazySearchHighlight(tint: nil)`), made the first time the row is highlighted.
    private var raised: LazySearchRaisedRow?
    private let icon = StillLayer()
    /// The glyph, drawn from the image cache once per revision (`DrawMemo`).
    private var iconMemo = DrawMemo<IconGlyph.Drawn?>()
    private let question = Label(labelWithString: "")
    private let answer = Label(labelWithString: "")
    private let action = Label(labelWithString: "")
    private let chevron = StillLayer()
    private let info = CreditButton()
    private let credit = CreditText()
    private var creditOpen = false
    private var tracking: NSTrackingArea?

    init(owner: LazySearch?, app: AppState? = nil, aboveBar: AboveBar? = nil) {
      self.owner = owner
      self.app = app ?? owner?.app
      self.aboveBar = aboveBar
      super.init(frame: .zero)
      wantsLayer = true
      for l in [icon, chevron] {
        l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "transform": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(l)
      }
      for label in [question, answer, action] {
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        // One element for VoiceOver (`.accessibilityElement(children: .ignore)`).
        label.setAccessibilityElement(false)
        addSubview(label)
      }
      DewType.track(question, 13)
      DewType.track(action, 13, weight: .medium)
      info.isHidden = true
      addSubview(info)
      credit.isHidden = true
      credit.open = { [weak self] url in self?.openLink(url) }
      addSubview(credit)
      if aboveBar != nil {
        let keys = BarKeys()
        keys.layer.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(keys.layer)
        copyKeys = keys
      }
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      ViewAnchors.tag(self, "lazySearch.answer")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private static func answerFont(_ size: CGFloat) -> NSFont { DewType.font(size, weight: .semibold, design: .monospacedDigit) }

    /// The credit's words for `option` (open or not) and the row's height at `width`: 52, and with the credit open its
    /// text and 10 under. Before `show`, so the list frames the row at its height. Over the bar: 45, and with the credit
    /// open 10 and its text above the line, the text at most `creditRoom` less those 10 (then it scrolls).
    func prepareCredit(_ option: LazySearchOption, open: Bool, accent: NSColor, width: CGFloat, creditRoom: CGFloat? = nil) -> CGFloat {
      creditOpen = open && option.credit != nil
      lineY = 0
      guard creditOpen, let words = option.credit else {
        credit.isHidden = true
        creditScroll?.isHidden = true
        creditTextHeight = 0
        creditShownHeight = 0
        return lineHeight
      }
      credit.set(words, links: option.creditLinks, accent: accent)
      credit.isHidden = false
      // The VStack's 8 pt each side, then 48 before the text and 16 after it.
      creditTextHeight = credit.textHeight(width: max(1, width - 16 - 64))
      creditShownHeight = creditTextHeight
      guard aboveBar != nil else { return Self.height + creditTextHeight + 10 }
      // `ScrollView { words }.frame(height: max(0, creditRoom - 10))` once its 10 and its text pass the room.
      if let creditRoom, creditTextHeight + 10 > creditRoom { creditShownHeight = max(0, creditRoom - 10) }
      lineY = 10 + creditShownHeight
      return lineHeight + creditShownHeight + 10
    }

    /// The open credit over the bar, in a scroll view of `creditShownHeight` when its text is taller, else as it is.
    private func placeCreditAbove(width: CGFloat) {
      let frame = CGRect(x: 8, y: 10, width: max(0, width - 16), height: creditShownHeight)
      if creditShownHeight < creditTextHeight {
        let scroll = creditScroll ?? {
          let scroll = NSScrollView()
          scroll.drawsBackground = false
          scroll.hasVerticalScroller = true
          scroll.autohidesScrollers = true
          scroll.scrollerStyle = .overlay
          scroll.hasHorizontalScroller = false
          addSubview(scroll)
          creditScroll = scroll
          return scroll
        }()
        if scroll.documentView !== credit { scroll.documentView = credit }
        scroll.isHidden = false
        scroll.frame = frame
        credit.frame = CGRect(x: 0, y: 0, width: frame.width, height: creditTextHeight)
      } else {
        if credit.superview !== self {
          creditScroll?.documentView = nil
          addSubview(credit)
        }
        creditScroll?.isHidden = true
        credit.frame = frame
      }
    }

    /// The credit as it shows in the row (its scroll view's frame while it scrolls).
    private var creditShownFrame: CGRect {
      if let creditScroll, !creditScroll.isHidden { return creditScroll.frame }
      return credit.frame
    }

    private func choose(_ option: LazySearchOption) {
      if let aboveBar { aboveBar.choose() } else { owner?.choseAnswer(option) }
    }

    private func openLink(_ url: URL) {
      if let aboveBar { aboveBar.openLink(url) } else { owner?.openCreditLink(url) }
    }

    func show(_ option: LazySearchOption, index: Int, highlighted: Bool, actionText: String, context: RowContext,
              cache: CommandImageCache, appearance: NSAppearance, scale: CGFloat) {
      self.option = option
      self.index = index
      let width = bounds.width, height = lineHeight, top = lineY
      LazySearchRaisedRow.place(&raised, in: self, app: app, frame: CGRect(x: 8, y: 0, width: width - 16, height: bounds.height),
                                    on: highlighted)
      // The glyph (`CommandRowIcon`, no tint).
      let x: CGFloat = 8 + 16
      let glyph = option.icon
      let boxHeight: CGFloat = glyph.isIconLike ? 17 : 20
      if let drawn = iconMemo.get([context.revision, glyph, appearance.name, scale], {
        IconGlyph.draw(glyph, .init(color: nil, fontSize: 16, size: 20, height: boxHeight, imageCornerRadius: 3, templateRendering: true,
                                        wantsAccent: context.isMagic),
                           cache: cache, offline: context.isPrivate, appearance: appearance, scale: scale)
      }) {
        icon.isHidden = false
        drawn.apply(to: icon)
        icon.contentsScale = scale
        // A glyph on whole pixels (a 17 pt box in a 52 pt row starts on a half point).
        let placed = drawn.frame.offsetBy(dx: x, dy: top + (height - boxHeight) / 2)
        icon.frame = glyph.isIconLike ? Pixel.origin(placed, scale: scale) : placed
      } else {
        icon.isHidden = true
      }
      let textX = x + 20 + 12
      var end = width - 8 - 16
      // Over the bar: "⌘ C" then "Copy", always (the key first, as the bar's own chips say "⌥ Replace"), 15 pt in from the
      // answer's 12; its keys emphasized under the pointer.
      if let copyKeys {
        chevron.isHidden = true
        action.isHidden = false
        action.stringValue = actionText
        action.textColor = barSecondaryInk
        let s = action.intrinsicContentSize
        end -= s.width - 4
        action.frame = CGRect(x: end - 2, y: top + (height - s.height) / 2, width: s.width, height: s.height)
        end -= 8
        copyKeys.update(["command", "c"], emphasized: highlighted, appearance: appearance, scale: scale)
        end -= copyKeys.size.width
        copyKeys.place(at: CGPoint(x: end, y: Pixel.round(top + (height - copyKeys.size.height) / 2, scale: scale)))
        end -= 15 + 12
      }
      // "Copy ›" on the highlighted row, 15 pt in from the answer's 12.
      if copyKeys == nil {
        chevron.isHidden = !highlighted
        action.isHidden = !highlighted
      }
      if copyKeys == nil, highlighted {
        if let symbol = SymbolImages.image("chevron.right", pointSize: 13, weight: .semibold, color: barSecondaryInk, appearance: appearance,
                                          scale: scale) {
          symbol.apply(to: chevron)
          chevron.frame = CGRect(x: end - 16 + (16 - symbol.size.width) / 2, y: top + (height - symbol.size.height) / 2, width: symbol.size.width,
                                 height: symbol.size.height)
        }
        end -= 16 + 4
        action.stringValue = actionText
        action.textColor = barSecondaryInk
        let s = action.intrinsicContentSize
        end -= s.width - 4
        action.frame = CGRect(x: end - 2, y: top + (height - s.height) / 2, width: s.width, height: s.height)
        end -= 15 + 12
      }
      // The ⓘ after what it answers (`HStack(spacing: 6)`): 18 pt, always whole.
      let hasCredit = option.credit != nil
      let infoRoom: CGFloat = hasCredit ? 6 + 18 : 0
      // The answer first (`.layoutPriority(1)`): its whole width, shrunk (down to half its size) only past what the
      // question and its ⓘ leave it at the least (its "…" and the ⓘ).
      let questionText = option.subtitle ?? ""
      let leastQuestion = (questionText.isEmpty ? 0 : ceil(NSAttributedString(string: "…", attributes: [.font: DewType.font(13)]).size().width))
        + (hasCredit ? (questionText.isEmpty ? 18 : infoRoom) : 0)
      let room = max(0, end - textX - 12 - leastQuestion)
      let natural = NSAttributedString(string: option.title, attributes: [.font: Self.answerFont(22)]).size().width
      let size: CGFloat = natural > room && natural > 0 ? max(11, 22 * room / natural) : 22
      answer.font = Self.answerFont(size)
      answer.stringValue = option.title
      answer.textColor = .labelColor
      let a = answer.intrinsicContentSize
      let answerWidth = min(a.width - 4, room)
      let answerX = end - answerWidth
      answer.frame = CGRect(x: answerX - 2, y: top + (height - a.height) / 2, width: answerWidth + 4, height: a.height)
      // What it answers, from the glyph to 12 pt before the answer (less the ⓘ's room), leading.
      question.stringValue = questionText
      question.textColor = barSecondaryInk
      let q = question.intrinsicContentSize
      let questionWidth = questionText.isEmpty ? 0 : max(0, min(q.width - 4, answerX - 12 - textX - infoRoom))
      question.frame = CGRect(x: textX - 2, y: top + (height - q.height) / 2, width: questionWidth + 4, height: q.height)
      question.isHidden = questionText.isEmpty
      info.isHidden = !hasCredit
      if hasCredit {
        let infoX = questionText.isEmpty ? textX : textX + questionWidth + 6
        info.frame = CGRect(x: infoX, y: top + (height - 18) / 2, width: 18, height: 18)
        info.show(open: creditOpen, appearance: appearance, scale: scale)
      }
      // The credit under the line (over the bar: above it, 10 over its top): the VStack's 8 pt in, its text 48 in from there.
      if creditOpen {
        if aboveBar != nil {
          placeCreditAbove(width: width)
        } else {
          credit.frame = CGRect(x: 8, y: height, width: max(0, width - 16), height: max(0, bounds.height - height))
        }
        credit.needsDisplay = true
      }
      setAccessibilityLabel(option.spoken ?? "\(option.title), \(questionText)")
      setAccessibilityHelp(option.action.verb)
    }

    /// VoiceOver's button is the line; the open credit beside it (an element only for a link to reach).
    override func accessibilityFrame() -> NSRect {
      NSAccessibility.screenRect(fromView: self, rect: CGRect(x: 8, y: lineY, width: max(0, bounds.width - 16), height: lineHeight))
    }

    override func accessibilityChildren() -> [Any]? { creditOpen && credit.isAccessibilityElement() ? [credit] : [] }

    /// VoiceOver's pointer on the open credit lands on it, and on its link's words on the link, the credit being an
    /// element beside the row's button (the credit's view takes no clicks, so the view hit test alone would give the
    /// row).
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
      if creditOpen, !credit.isHidden, credit.isAccessibilityElement(), let window {
        let p = credit.convert(window.convertPoint(fromScreen: point), from: nil)
        // Only its part in view: a credit scrolled in its box keeps its clipped words off the answer's line.
        if credit.visibleRect.contains(p) {
          // The index crosses (an Int), the element is read from the credit's own list (Swift 6: an element isn't Sendable).
          if let index = credit.linkIndex(at: p), index < credit.linkElements.count { return credit.linkElements[index] }
          return credit
        }
      }
      return super.accessibilityHitTest(point)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      tracking = nil
      // Over the bar its glass takes the hover (`LazySearchAnswerAboveBar`): no list to tell.
      guard aboveBar == nil else { return }
      // Pointer action: none — highlights the row
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — highlights the row
    override func mouseEntered(with event: NSEvent) { if aboveBar == nil { owner?.pointerCrossed(at: event.locationInWindow, entered: true) } }
    // Pointer action: none — highlights the row
    override func mouseExited(with event: NSEvent) { if aboveBar == nil { owner?.pointerCrossed(at: event.locationInWindow, entered: false) } }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    /// The ⓘ toggles the credit; the line (8 pt in each side) chooses the row; the credit takes clicks only on its link.
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      let p = convert(event.locationInWindow, from: nil)
      guard let option, bounds.contains(p) else { return }
      if !info.isHidden, info.frame.contains(p) {
        if let aboveBar { aboveBar.toggleCredit() } else { owner?.toggledCredit(option) }
      } else if p.y >= lineY, p.y < lineY + lineHeight {
        if p.x >= 8, p.x <= bounds.width - 8 { choose(option) }
      } else if creditOpen, creditShownFrame.contains(p), let url = credit.link(at: credit.convert(p, from: self)) {
        openLink(url)
      }
    }
    /// VoiceOver's press: what a click on the line does (over the bar: it copies, as a click does).
    override func accessibilityPerformPress() -> Bool {
      guard let option else { return false }
      choose(option)
      return true
    }
  }

  /// The ⓘ on an answer's row: its symbol on a layer, for the eye only (VoiceOver reads the credit with the row).
  final class CreditButton: NSView {
    private let glyph = StillLayer()
    private var drawnKey: [AnyHashable]?

    init() {
      super.init(frame: .zero)
      wantsLayer = true
      glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(glyph)
      setAccessibilityElement(false)
      ViewAnchors.tag(self, "lazySearch.answer.creditButton")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// The row takes the click (`AnswerRow.mouseUp`).
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(open: Bool, appearance: NSAppearance, scale: CGFloat) {
      let key: [AnyHashable] = [open, appearance.name, scale]
      if key != drawnKey, let symbol = SymbolImages.image(open ? "info.circle.fill" : "info.circle", pointSize: 12,
                                                         // 0.8 closed: at 0.6 it fell under 3:1 in dark and in Magic.
                                                         color: NSColor.secondaryLabelColor.opacity(open ? 1 : 0.8),
                                                         appearance: appearance, scale: scale) {
        drawnKey = key
        symbol.apply(to: glyph)
        glyph.bounds = CGRect(origin: .zero, size: symbol.size)
      }
      glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }
  }

  /// An answer's credit as the ⓘ shows it (`LazySearchLocalAnswer.creditText(...)`): plain words, 12 pt secondary, the
  /// app's own links on their words in Dew's accent, wrapped with the standard line breaking, 48 pt in from its frame
  /// and 16 before its end. Laid out, drawn and hit-tested by one layout manager, so a click lands on the link's words
  /// as drawn. VoiceOver: hidden unless it has a link to reach (the row says the credit already).
  final class CreditText: NSView {
    static let inset: CGFloat = 48
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
    private var links: [(range: NSRange, url: URL, words: String)] = []
    /// The links' elements, one per link in `links`' order: made in `set` when the links change, kept until they do.
    /// Read by AnswerRow's accessibility hit test, whose result goes back to a caller off the main actor, so an element
    /// can't be returned from a main-actor method (Swift 6); read and written only on the main thread.
    nonisolated(unsafe) fileprivate var linkElements: [LinkElement] = []
    private var key: [AnyHashable]?
    var open: (URL) -> Void = { _ in }

    init() {
      super.init(frame: .zero)
      container.lineFragmentPadding = 0
      layoutManager.addTextContainer(container)
      storage.addLayoutManager(layoutManager)
      setAccessibilityRole(.staticText)
      ViewAnchors.tag(self, "lazySearch.answer.credit")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// The row takes the click (`AnswerRow.mouseUp`), and asks `link(at:)`.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func set(_ credit: String, links creditLinks: [LazySearchLocalAnswer.CreditLink], accent: NSColor) {
      let key: [AnyHashable] = [credit, creditLinks.map { "\($0.words)|\($0.url.absoluteString)" }, accent]
      guard key != self.key else { return }
      self.key = key
      let text = NSMutableAttributedString(LazySearchLocalAnswer.creditText(credit, links: creditLinks))
      let all = NSRange(location: 0, length: text.length)
      var found: [(NSRange, URL, String)] = []
      text.enumerateAttribute(.link, in: all) { value, range, _ in
        if let url = value as? URL { found.append((range, url, text.attributedSubstring(from: range).string)) }
      }
      text.removeAttribute(.link, range: all)
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineBreakMode = .byWordWrapping
      paragraph.lineBreakStrategy = .standard
      text.addAttributes([.font: DewType.font(12), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph],
                         range: all)
      for (range, _, _) in found { text.addAttribute(.foregroundColor, value: accent, range: range) }
      storage.setAttributedString(text)
      let next = found.map { (range: $0.0, url: $0.1, words: $0.2) }
      let same = next.count == links.count && zip(next, links).allSatisfy { $0.range == $1.range && $0.url == $1.url && $0.words == $1.words }
      links = next
      if !same || linkElements.count != links.count {
        linkElements = links.map { link in
          let element = LinkElement(url: link.url, open: open)
          element.setAccessibilityRole(.link)
          element.setAccessibilityLabel(link.words)
          element.setAccessibilityParent(self)
          return element
        }
      }
      // Framed now at the width it has; a new width frames them again (`setFrameSize`).
      if bounds.width > 0 { placeLinkElements() }
      setAccessibilityElement(!links.isEmpty)
      setAccessibilityValue(credit)
      needsDisplay = true
      window?.invalidateCursorRects(for: self)
    }

    func textHeight(width: CGFloat) -> CGFloat {
      container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
      layoutManager.ensureLayout(for: container)
      return ceil(layoutManager.usedRect(for: container).height)
    }

    private var textWidth: CGFloat { max(1, bounds.width - Self.inset - 16) }

    /// The words wrap with the width: the links' frames follow it.
    override func setFrameSize(_ newSize: NSSize) {
      let widthChanged = newSize.width != frame.width
      super.setFrameSize(newSize)
      if widthChanged { placeLinkElements() }
    }

    /// Each link's element round its words as drawn (in this view, top-down).
    private func placeLinkElements() {
      for (link, element) in zip(links, linkElements) {
        let box = rects(link.range).reduce(CGRect.null) { $0.union($1) }
        element.rectInParent = box.isNull ? .zero : box
      }
    }

    override func draw(_ dirtyRect: NSRect) {
      if container.size.width != textWidth { _ = textHeight(width: textWidth) }
      layoutManager.drawGlyphs(forGlyphRange: layoutManager.glyphRange(for: container), at: NSPoint(x: Self.inset, y: 0))
    }

    private func rects(_ range: NSRange) -> [CGRect] {
      if container.size.width != textWidth { _ = textHeight(width: textWidth) }
      var rects: [CGRect] = []
      let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
      layoutManager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                            in: container) { rect, _ in rects.append(rect.offsetBy(dx: Self.inset, dy: 0)) }
      return rects
    }

    /// The link drawn at `point` (in this view), if any.
    func link(at point: NSPoint) -> URL? {
      linkIndex(at: point).map { links[$0].url }
    }

    /// The element of the link drawn at `point` (in this view), if any (VoiceOver's pointer, `AnswerRow.accessibilityHitTest`).
    func linkIndex(at point: NSPoint) -> Int? {
      links.firstIndex { link in rects(link.range).contains { $0.contains(point) } }
    }

    override func resetCursorRects() {
      for link in links { for rect in rects(link.range) { addCursorRect(rect, cursor: .pointingHand) } }
    }

    /// The credit's links to VoiceOver, each pressed as a click on it: the same elements until the links change.
    override func accessibilityChildren() -> [Any]? { linkElements }

    /// A link of the credit, framed on its words in the credit's own coordinates and converted through the credit and its
    /// window each time it's asked (as `ViewRectElement`), so it follows the row and the window.
    fileprivate final class LinkElement: NSAccessibilityElement {
      let url: URL
      let open: (URL) -> Void
      /// The link's words in the credit's coordinates (top-down).
      var rectInParent: CGRect = .zero
      init(url: URL, open: @escaping (URL) -> Void) {
        self.url = url
        self.open = open
        super.init()
      }
      override func accessibilityFrame() -> NSRect {
        // Only the parent view and the rect go into the main-actor part (a view is Sendable; the element isn't).
        let rect = rectInParent
        guard let parent = accessibilityParent() as? NSView else { return super.accessibilityFrame() }
        let frame: NSRect? = MainActor.assumeIsolated {
          guard let window = parent.window else { return nil }
          return window.convertToScreen(parent.convert(rect, to: nil))
        }
        return frame ?? super.accessibilityFrame()
      }
      override func accessibilityPerformPress() -> Bool {
        open(url)
        return true
      }
      /// Not "dimmed" (ViewRectElement's).
      override func isAccessibilityEnabled() -> Bool { true }
    }
  }
}

/// A row's inks follow the bar it's in (`LazySearch.secondaryInk`): AppKit's secondary in the panel, the contrast
/// gate's 62 % on a New Page.
@MainActor
extension NSView {
  fileprivate var barSecondaryInk: NSColor { enclosingLazySearch?.secondaryInk ?? .secondaryLabelColor }
  fileprivate func barQuietInk(_ share: CGFloat) -> NSColor { enclosingLazySearch?.quietInk(share) ?? NSColor.secondaryLabelColor.opacity(share) }
  private var enclosingLazySearch: LazySearch? {
    var next = superview
    while let view = next {
      if let bar = view as? LazySearch { return bar }
      next = view.superview
    }
    return nil
  }
}

extension LazySearch {
  /// Whether the card draws its own glass shadow, set by the modal layer showing it (`lazySearchDrawsOwnShadow`:
  /// on unless `DEW_LAZY_SEARCH_LAYOUT_EVERY_KEY=1`, from macOS 26). Off, the modal layer's `glassPanelShadow` draws it.
  var drawsOwnShadow: Bool {
    get { ownShadowWanted }
    set {
      ownShadowWanted = newValue
      if !newValue { removeOwnShadow() }
    }
  }

  /// The card's glass shadow round its own frame (`GlassPanelShadow(shape: PressedCardShadowShape)` in the card's
  /// background): a view beside the card, under it and outside its press, framed on the glass (the card less its 1 pt
  /// rim inset; `lazySearch.shadow`); r 13, its edge shrunk round its center as the press shrinks the card, its blur, corner
  /// and inset unchanged. Placed by the modal layer where it placed its own shadow, on the same motion. `fade`: the room
  /// the window leaves at its sides (`panelShadowRoom`), on the unpressed frame, as `PressedGlassPanelShadow`'s.
  func placeOwnShadow(animation: Animation?, fade: ShadowFade = .none) {
    guard ownShadowWanted, isShown, let superview, frame.width > 0, frame.height > 0 else {
      removeOwnShadow()
      return
    }
    let shadow = ownShadow ?? {
      let shadow = CardShadow(style: .glassPanel)
      ViewAnchors.tag(shadow, "lazySearch.shadow")
      ownShadow = shadow
      return shadow
    }()
    if shadow.superview !== superview { superview.addSubview(shadow, positioned: .below, relativeTo: self) }
    let glass = frame.insetBy(dx: 1, dy: 1)
    // The shadow's frame at once (only its shape moves on `animation`: History's edits change the height, not the top).
    if shadow.frame != glass { shadow.frame = glass }
    ownShadowFade = fade
    showOwnShadow(animation: animation)
  }

  /// `PressedCardShadowShape(scale:)` in the shadow's frame: the card is 1 pt wider each side, and shrinks by (1 - scale)
  /// of its own size.
  fileprivate func showOwnShadow(animation: Animation?, gated: Bool = true) {
    guard let shadow = ownShadow else { return }
    let rect = shadow.bounds
    let dx = (rect.width + 2) * (1 - ownShadowScale) / 2, dy = (rect.height + 2) * (1 - ownShadowScale) / 2
    shadow.show([CardShadow.Card(rect: rect.insetBy(dx: dx, dy: dy), cornerRadius: 13, coverRadius: 13)], fade: ownShadowFade,
                fadeFrame: rect, animation: animation, gated: gated)
  }

  /// The card's own shadow goes (the card closed, left the layer, or the modal layer draws it).
  fileprivate func removeOwnShadow() {
    ownShadow?.removeFromSuperview()
    ownShadow = nil
  }
}

extension LazySearch {
  /// Tab into a mode (`LazySearchView.bounceIntoMode`): once the list has its new length on screen (a yield, then 50 ms),
  /// the bar presses in to 98.5 % about its center over 0.1 s (ease out) and 100 ms later springs back (response 0.2,
  /// damping 0.3), as a button does; into a site's search (still in it then) its halo starts with the press and goes
  /// 1.1 s after the release. A newer entry takes over: it presses and lets go itself, and its halo (or none) replaces
  /// this one's. Not with Reduce Motion; raw `withAnimation`s, so not gated by Allow Animations. Not in a New Page
  /// (`embedded`): its glass is the host's and stays still, so only the field's contents would press in and spring
  /// back inside a container that doesn't move, which looks wrong; a mode changes there at once.
  fileprivate func bounceIntoMode(haloTint: NSColor?) {
    guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, !isWarmUp, isShown, embedded == nil else { return }
    modeBounce?.cancel()
    modeBounce = Task { @MainActor [weak self] in
      await Task.yield()
      try? await Task.sleep(for: .milliseconds(50))
      guard let self, !Task.isCancelled else { return }
      var shownHalo: Int?
      if let haloTint, self.model.siteSearch != nil { shownHalo = self.showHalo(tint: haloTint) }
      self.setModePressed(true, animation: Motion.scaled(.easeOut(duration: 0.1)))
      try? await Task.sleep(for: .seconds(Motion.duration(0.1)))
      guard !Task.isCancelled else { return }
      self.setModePressed(false, animation: Motion.scaled(.spring(response: 0.2, dampingFraction: 0.3)))
      // The ripple's 1.1 s, at the app's length.
      try? await Task.sleep(for: .seconds(Motion.duration(1.1)))
      guard !Task.isCancelled else { return }
      if let shownHalo, self.haloID == shownHalo { self.removeHalo() }
    }
  }

  /// `.scaleEffect(modePressed ? 0.985 : 1)`: about the card's center, whatever its layer's anchor; the halo behind it
  /// with it.
  private func setModePressed(_ pressed: Bool, animation: Animation?) {
    guard let layer else { return }
    var transform = CATransform3DIdentity
    if pressed {
      let dx = bounds.width * (0.5 - layer.anchorPoint.x), dy = bounds.height * (0.5 - layer.anchorPoint.y)
      transform = CATransform3DMakeTranslation(dx, dy, 0)
      transform = CATransform3DScale(transform, 0.985, 0.985, 1)
      transform = CATransform3DTranslate(transform, -dx, -dy, 0)
    }
    LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: transform), animation: animation, gated: false)
    // The card's own shadow sits outside the press: its edge follows the pressed card, on the press's curve.
    let scale: CGFloat = pressed ? 0.985 : 1
    if scale != ownShadowScale {
      ownShadowScale = scale
      // Ungated with the press (a raw `withAnimation`).
      showOwnShadow(animation: animation, gated: false)
    }
  }

  /// A halo of a site's color round the bar (`SiteSearchHalo`), like its shadow taking the color and rippling out:
  /// the bar's top (half its height, at most 120 pt: the field and the row under it; a long list glows round the field,
  /// fading down its sides), r14, leaves the bar's edge and spreads out (2 + 38 p pt), softening (blur 6 + 18 p) and
  /// fading in fast then out (peak · min(1, 5 p) · (1 − p), the peak 32 % of the color, 45 % dark), p running 0 → 1
  /// over 1.1 s on timingCurve(0.2, 0.55, 0.35, 1), sampled per frame. Drawn only outside the bar (cut out by its r14
  /// shape, up to 120 pt past it), behind it. Returns its number.
  private func showHalo(tint: NSColor) -> Int {
    removeHalo()
    haloID += 1
    guard let host = layer, bounds.width > 0, bounds.height > 0 else { return haloID }
    let appearance = effectiveAppearance
    let pad: CGFloat = 120
    let container = StillLayer()
    container.frame = bounds.insetBy(dx: -pad, dy: -pad)
    let card = CGRect(x: pad, y: pad, width: bounds.width, height: bounds.height)
    // Cut out the bar's own shape: the halo only shows past its edge.
    let cut = StillShapeLayer()
    cut.frame = container.bounds
    let outside = CGMutablePath()
    outside.addRect(container.bounds)
    outside.addPath(Shapes.continuous(card, radius: 14))
    cut.path = outside
    cut.fillRule = .evenOdd
    container.mask = cut
    // The colored shape, blurred: a layer's shadow of it (no fill of its own), as `Emboss` blurs its shadow.
    let glow = StillLayer()
    glow.frame = container.bounds
    glow.shadowColor = tint.cgColor(in: appearance)
    glow.shadowOffset = .zero
    glow.shadowOpacity = 1
    container.addSublayer(glow)
    // `VStack { shape.frame(maxHeight: 120); Spacer(minLength: 0) }`: the shape and the spacer share the bar's height,
    // the shape taking half of it up to 120 pt.
    let reach = CGRect(x: card.minX, y: card.minY, width: card.width, height: min(card.height / 2, 120))
    let peak: CGFloat = ColorMath.isDark(appearance) ? 0.45 : 0.32
    let steps = 66  // 60 a second over 1.1 s
    var paths: [CGPath] = [], radii: [CGFloat] = [], opacities: [CGFloat] = [], times: [NSNumber] = []
    for step in 0...steps {
      let u = CGFloat(step) / CGFloat(steps)
      let p = Self.bezierProgress(u, x1: 0.2, y1: 0.55, x2: 0.35, y2: 1)
      let spread = 2 + 38 * p
      paths.append(Shapes.continuous(reach.insetBy(dx: -spread, dy: -spread), radius: 14))
      radii.append(6 + 18 * p)
      opacities.append(peak * min(1, p * 5) * (1 - p))
      times.append(NSNumber(value: Double(u)))
    }
    // The end as the model (spread, soft, gone), the run on top.
    glow.shadowPath = paths.last
    glow.shadowRadius = radii.last ?? 24
    container.opacity = 0
    func run(_ keyPath: String, _ values: [Any]) -> CAKeyframeAnimation {
      let animation = CAKeyframeAnimation(keyPath: keyPath)
      animation.values = values
      animation.keyTimes = times
      animation.calculationMode = .linear
      animation.duration = Motion.duration(1.1)  // the timing curve over 1.1 s, at the app's length
      return animation
    }
    glow.add(run("shadowPath", paths), forKey: "dew.halo.spread")
    glow.add(run("shadowRadius", radii), forKey: "dew.halo.blur")
    container.add(run("opacity", opacities), forKey: "dew.halo.fade")
    host.insertSublayer(container, at: 0)
    halo = container
    return haloID
  }

  /// The halo goes (its run ended, the site's search was left, or a newer one replaces it).
  private func removeHalo() {
    halo?.removeFromSuperlayer()
    halo = nil
  }

  /// A cubic Bézier timing curve's progress at time fraction `u` (x solved by bisection; x1 and x2 in 0…1).
  static func bezierProgress(_ u: CGFloat, x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat) -> CGFloat {
    func coordinate(_ s: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
      3 * (1 - s) * (1 - s) * s * a + 3 * (1 - s) * s * s * b + s * s * s
    }
    var low: CGFloat = 0, high: CGFloat = 1
    for _ in 0..<32 {
      let mid = (low + high) / 2
      if coordinate(mid, x1, x2) < u { low = mid } else { high = mid }
    }
    return coordinate((low + high) / 2, y1, y2)
  }
}

extension LazySearch {
  fileprivate func clickedHistory(_ index: Int, option: LazySearchOption) { clicked(index, option: option) }

  /// A History (⌘Y) row (CommandBar/LazySearchHistoryViews.swift's `LazySearchHistoryRow`): 45 pt, the title, then the
  /// site (the full address, middle-cut, on the highlighted row, 24 pt after the title; 6 otherwise), the time at the end
  /// in monospaced digits, or "Open ›" (secondary) when highlighted. The highlighted row's icon is a box that picks the
  /// page; once one is picked every icon is (☐ / ☒). Highlighted on the raised glass key (`LazySearchHighlight`,
  /// `LazySearchRaisedRow`), picked on the accent at 14 %. Removed, it slides out to the right its own width, fading to
  /// 30 % (Undo brings it back).
  final class HistoryRow: NSView {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    private weak var owner: LazySearch?
    private var option: LazySearchOption?
    private var index = 0
    /// The highlight, made the first time the row is highlighted; in `content`, so it slides out with the row.
    private var raised: LazySearchRaisedRow?
    private let picked = StillLayer()
    private let content = NSView()
    private let icon = StillLayer()
    /// The glyph, drawn from the image cache once per revision (`DrawMemo`).
    private var iconMemo = DrawMemo<IconGlyph.Drawn?>()
    /// The pick box (a button of its own), and its glyph.
    private let pickBox = PickBox()
    private var box: CALayer { pickBox.glyph }
    /// The 8 pt-inset pill the row's tooltips keep clear of (`.dewToolTipLane()` inside the row's 8 pt padding).
    let lane = LaneView()
    private let title = Label(labelWithString: "")
    private let site = Label(labelWithString: "")
    private let time = Label(labelWithString: "")
    /// The page's tag chips.
    private let action = Label(labelWithString: "")
    private let chevron = StillLayer()
    private var slidOut = false
    private var tracking: NSTrackingArea?
    /// The pick box is up and not slid out with the row.
    private var boxShows: Bool { !box.isHidden && !slidOut }

    init(owner: LazySearch) {
      self.owner = owner
      super.init(frame: .zero)
      wantsLayer = true
      layerUsesCoreImageFilters = true
      content.wantsLayer = true
      addSubview(content)
      picked.cornerRadius = 8
      picked.cornerCurve = .continuous
      picked.masksToBounds = true
      content.layer?.addSublayer(picked)
      for l in [icon, chevron] { l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]; content.layer?.addSublayer(l) }
      content.addSubview(lane)
      ToolTipLane.mark(lane)  // the 8 pt-inset pill is its tooltips' lane
      for label in [title, site, time, action] {
        DewType.track(label, 13)
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        content.addSubview(label)
      }
      DewType.track(time, 13, design: .monospacedDigit)
      DewType.track(action, 13, weight: .medium)
      pickBox.isHidden = true
      pickBox.app = owner.app
      pickBox.lane = lane
      pickBox.toggle = { [weak self] in
        guard let self, let option = self.option, case .historyVisit(let url) = option.action else { return }
        self.owner?.model.toggleHistoryPick(url)
      }
      content.addSubview(pickBox)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ option: LazySearchOption, index: Int, highlighted: Bool, actionText: String, context: RowContext,
              cache: CommandImageCache, appearance: NSAppearance, scale: CGFloat, slideMotion: Animation?) {
      self.option = option
      self.index = index
      let boxShowed = boxShows
      let width = bounds.width, height = bounds.height
      content.frame = bounds
      let isPicked = context.isPicked(option)
      let picking = context.picking
      let showsBox = picking || highlighted
      let pill = CGRect(x: 8, y: 0, width: width - 16, height: height)
      LazySearchRaisedRow.place(&raised, in: content, app: owner?.app, frame: pill, on: highlighted)
      picked.frame = pill
      lane.frame = pill
      picked.isHidden = highlighted || !isPicked
      picked.backgroundColor = context.accent.opacity(0.14).cgColor(in: appearance)
      // The icon, or the box in the favicon's 20 pt slot (the 25 pt box hangs over it).
      let slot = CGRect(x: 8 + 16, y: 0, width: 20, height: height)
      if showsBox, case .historyVisit = option.action,
         let image = SymbolImages.image(isPicked ? "xmark.square.fill" : "square", pointSize: 13, weight: .bold,
                                       color: NSColor.labelColor.opacity(0.6), appearance: appearance, scale: scale) {
        icon.isHidden = true
        pickBox.isHidden = false
        image.apply(to: box)
        box.bounds = CGRect(origin: .zero, size: image.size)
        let side = Metrics.leftIconWidth
        pickBox.frame = CGRect(x: slot.midX - side / 2, y: slot.midY - side / 2, width: side, height: side)
        box.position = CGPoint(x: side / 2, y: side / 2)
        pickBox.picked = isPicked
      } else {
        pickBox.isHidden = true
        let isIconLike = option.icon.isIconLike
        if let drawn = iconMemo.get([context.revision, option.icon, appearance.name, scale], {
          IconGlyph.draw(option.icon, .init(color: nil, fontSize: 16, size: 20, height: isIconLike ? 17 : 20, imageCornerRadius: 3,
                                                templateRendering: true, wantsAccent: context.isMagic),
                             cache: cache, offline: context.isPrivate, appearance: appearance, scale: scale)
        }) {
          icon.isHidden = false
          drawn.apply(to: icon)
          icon.contentsScale = scale
          // A glyph on whole pixels.
          let placed = drawn.frame.offsetBy(dx: slot.minX, dy: (height - (isIconLike ? 17 : 20)) / 2)
          icon.frame = isIconLike ? Pixel.origin(placed, scale: scale) : placed
        } else {
          icon.isHidden = true
        }
      }
      var end = width - 8 - 16
      if highlighted && !picking {
        time.isHidden = true
        if let symbol = SymbolImages.image("chevron.right", pointSize: 13, weight: .semibold, color: barSecondaryInk, appearance: appearance,
                                          scale: scale) {
          chevron.isHidden = false
          symbol.apply(to: chevron)
          end -= 16
          chevron.frame = CGRect(x: end + (16 - symbol.size.width) / 2, y: (height - symbol.size.height) / 2, width: symbol.size.width, height: symbol.size.height)
        }
        action.isHidden = false
        action.stringValue = actionText
        action.textColor = barSecondaryInk
        let s = action.intrinsicContentSize
        end -= 4 + s.width
        action.frame = CGRect(x: end, y: (height - s.height) / 2, width: s.width, height: s.height)
      } else {
        chevron.isHidden = true
        action.isHidden = true
        if let rightText = option.rightText {
          time.isHidden = false
          time.stringValue = rightText
          time.textColor = barSecondaryInk
          let s = time.intrinsicContentSize
          end -= s.width - 4
          time.frame = CGRect(x: end - 2, y: (height - s.height) / 2, width: s.width, height: s.height)
        } else {
          time.isHidden = true
        }
      }
      end -= 12
      // The title, then the site 24 pt after it highlighted, 6 otherwise (at least 140 pt highlighted, 70 otherwise).
      let gap: CGFloat = highlighted ? 24 : 6
      let x = slot.maxX + 12
      title.stringValue = option.title
      title.textColor = .labelColor
      let passage = option.id.hasPrefix(LazySearchModel.keptRowIDPrefix)
      let address: String = {
        guard let url = option.url else { return option.subtitle ?? "" }
        return url.absoluteString.strip(prefix: "http://").strip(prefix: "https://").strip(prefix: "www.")
      }()
      site.stringValue = highlighted && !passage ? address : option.subtitle ?? ""
      site.lineBreakMode = highlighted && !passage ? .byTruncatingMiddle : .byTruncatingTail
      site.textColor = barSecondaryInk
      let available = max(0, end - x)
      let siteMin: CGFloat = highlighted ? 140 : 70
      let ts = title.intrinsicContentSize, ss = site.intrinsicContentSize
      let titleWidth = min(ts.width - 4, max(0, available - siteMin - gap))
      title.frame = CGRect(x: x - 2, y: (height - ts.height) / 2, width: titleWidth + 4, height: ts.height)
      let siteX = x + titleWidth + gap
      let siteRoom = max(0, end - siteX)
      let siteWidth = max(min(siteMin, siteRoom), min(ss.width - 4, siteRoom))
      site.frame = CGRect(x: siteX - 2, y: (height - ss.height) / 2, width: siteWidth + 4, height: ss.height)
      // Slid out past the right edge (removed and going, or about to slide back in with Undo).
      let out = context.isSlidOut(option)
      if out != slidOut {
        slidOut = out
        let shift: CGFloat = out ? width : 0
        LayerMotion.replace(content.layer!, "transform.translation.x", to: shift, animation: slideMotion)
        LayerMotion.replace(content.layer!, "opacity", to: out ? 0.3 : 1, animation: slideMotion)
      }
      if boxShows != boxShowed { Pointer.refresh(pickBox) }
      setAccessibilityElement(true)
      setAccessibilityRole(.row)
      setAccessibilitySelected(isPicked)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the row
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — highlights the row
    override func mouseEntered(with event: NSEvent) { owner?.pointerCrossed(at: event.locationInWindow, entered: true) }
    // Pointer action: none — highlights the row
    override func mouseExited(with event: NSEvent) { owner?.pointerCrossed(at: event.locationInWindow, entered: false) }
    // Pointer action: lazy-search-click
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: lazy-search-click
    override func mouseUp(with event: NSEvent) {
      guard let option, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      // The box picks (its own button); anywhere else the row opens (or, once something is picked, picks: `pickOnClick`).
      owner?.clickedHistory(index, option: option)
    }
  }
}

extension LazySearch {
  /// A plain view the size of a row's pill, for its tooltip lane; clicks go through it.
  final class LaneView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  /// History's pick box (LazySearchHistoryViews.swift's `Button { toggleHistoryPick } label: { Image(systemName:) }` in
  /// `.tabActionStyle(.icon)`): 25 pt, the ☐ / ☒ (13 pt bold, primary at 60 %) at 85 % until hovered, on primary at 8 %
  /// hovered (r6, easeInOut 0.1), with the pointing hand; "Pick to remove" / "Unpick" as its tooltip on the leading side
  /// (made on first hover) and its VoiceOver hint; `lazySearch.historyBox`. A click picks or unpicks the page.
  final class PickBox: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    let glyph = StillLayer()
    var toggle: (() -> Void)?
    weak var app: AppState?
    /// The row's pill (`.dewToolTipLane()`): the bubble keeps clear of it, and always waits, so moving down the boxes each
    /// tooltip waits its turn.
    weak var lane: NSView?
    var picked = false { didSet { setAccessibilityHelp(tipText) } }
    private var hovering = false
    private var tip: ToolTip?
    private var tracking: NSTrackingArea?
    private var tipText: String { picked ? "Unpick" : "Pick to remove" }

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      layer?.cornerRadius = Metrics.tabActionCornerRadius
      layer?.cornerCurve = .continuous
      glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      glyph.opacity = 0.85
      layer?.addSublayer(glyph)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityIdentifier("lazySearch.historyBox")
      setAccessibilityHelp(tipText)
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    private func setHovering(_ on: Bool) {
      guard on != hovering else { return }
      hovering = on
      let motion = AnimationPolicy.app(.easeInOut(duration: 0.1))
      LayerMotion.replace(layer!, "backgroundColor", to: NSColor.labelColor.opacity(on ? 0.08 : 0).cgColor(in: effectiveAppearance), animation: motion)
      LayerMotion.replace(glyph, "opacity", to: on ? 1 : 0.85, animation: motion)
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) {
      setHovering(true)
      // The tooltip is made as the pointer first comes, and told of this entry.
      if tip == nil {
        let made = ToolTip(on: self, app: app, side: .leading) { [weak self] in
          guard let self else { return [] }
          return [DewToolTip(self.tipText)]
        }
        made.lane = lane
        tip = made
        made.mouseEntered(with: event)
      }
    }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { setHovering(false) }
    override var isHidden: Bool { didSet { if isHidden { setHovering(false) } } }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { toggle?() }
    }
    override func accessibilityPerformPress() -> Bool { toggle?(); return true }
  }
}

extension LazySearch {
  /// A text button with the pointing hand (`.dewPlain`). `.pick`, History's pick bar: medium, secondary, primary hovered,
  /// on a primary 8 % chip hovered (on `tint` at 12 %, 30 % hovered, when it has one), 5 pt corners. `.link`, "View
  /// more…": plain secondary text. `.removeResults` (`HistoryRemoveResultsButton`): body, secondary at 80 % (100 %
  /// hovered), 8 pt each side and 4 above and below, on primary at 8 % hovered (r6).
  final class TextButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    enum Style { case pick, link, removeResults }
    var action: (() -> Void)?
    var title: String { didSet { if title != oldValue { restyle(tint: tint, appearance: effectiveAppearance) } } }
    /// Words after the title at 70 %, 4 pt on (Remove's "⌥⌘⌫").
    private let suffix: String?
    private let style: Style
    private let label = Label(labelWithString: "")
    private var tint: NSColor?
    private var hovering = false
    private var tracking: NSTrackingArea?
    /// How its hover changes (nil: at once).
    var hoverMotion: Animation?
    /// The hover as last styled: only a change of it eases, never a theme switch.
    private var shownHover: Bool?
    /// Its tooltip (`dewToolTip(text, shortcut:, side:)`), made as the pointer first comes.
    private var tipRows: [DewToolTip] = []
    private var tipSide: DewToolTipSide = .below
    private weak var tipApp: AppState?
    private var tooltip: ToolTip?

    init(title: String, suffix: String? = nil, style: Style) {
      self.title = title
      self.suffix = suffix
      self.style = style
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = style == .removeResults ? Metrics.tabActionCornerRadius : 5
      layer?.cornerCurve = .continuous
      DewType.track(label, 13, weight: style == .pick ? .medium : .regular)
      label.attributedStringValue = text(color: .secondaryLabelColor)
      addSubview(label)
      setAccessibilityRole(.button)
      Pointer.button(self)
    }

    /// Its tooltip and VoiceOver hint (`dewToolTip(_:shortcut:side:)`).
    func tip(app: AppState?, _ text: String, shortcut: [String] = [], side: DewToolTipSide = .below) {
      tipApp = app
      tipRows = [DewToolTip(text, shortcut: shortcut)]
      tipSide = side
      setAccessibilityHelp(text)
    }

    /// The title, then the suffix at 70 % 4 pt on, in `color`.
    private func text(color: NSColor) -> NSAttributedString {
      let font = DewType.font(13, weight: style == .pick ? .medium : .regular)
      guard let suffix else { return NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color]) }
      // The 4 pt after the title's last letter only: on every letter it spaced "Remove" out.
      let out = NSMutableAttributedString(string: title, attributes: [.font: font, .foregroundColor: color])
      if let last = title.indices.last { out.addAttribute(.kern, value: 4, range: NSRange(last..., in: title)) }
      out.append(NSAttributedString(string: suffix, attributes: [.font: font, .foregroundColor: color.opacity(0.7)]))
      return out
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var fittingSize: NSSize {
      let s = label.intrinsicContentSize
      switch style {
      case .pick: return NSSize(width: s.width - 4 + (tint != nil ? 20 : 12), height: s.height + (tint != nil ? 12 : 8))
      case .link: return NSSize(width: s.width - 4, height: s.height)
      case .removeResults: return NSSize(width: s.width - 4 + 16, height: s.height + 8)
      }
    }

    func restyle(tint: NSColor?, appearance: NSAppearance) {
      self.tint = tint
      let fill: NSColor?, ink: NSColor
      switch style {
      case .pick:
        fill = tint.map { $0.opacity(hovering ? 0.3 : 0.12) } ?? NSColor.labelColor.opacity(hovering ? 0.08 : 0)
        ink = hovering ? .labelColor : .secondaryLabelColor
      case .link:
        fill = nil
        ink = .secondaryLabelColor
      case .removeResults:
        fill = NSColor.labelColor.opacity(hovering ? 0.08 : 0)
        ink = NSColor.secondaryLabelColor.opacity(hovering ? 1 : 0.8)
      }
      let hoverChanged = shownHover.map { $0 != hovering } ?? false
      shownHover = hovering
      LayerMotion.replace(layer!, "backgroundColor", to: fill?.cgColor(in: appearance) ?? NSColor.clear.cgColor,
                              animation: hoverChanged ? AnimationPolicy.app(hoverMotion) : nil)
      label.setIfChanged(text(color: ink))
      setAccessibilityLabel(title)
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) {
      hovering = true
      restyle(tint: tint, appearance: effectiveAppearance)
      if tooltip == nil, !tipRows.isEmpty {
        let rows = tipRows
        let made = ToolTip(on: self, app: tipApp, side: tipSide) { rows }
        tooltip = made
        made.mouseEntered(with: event)
      }
    }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { hovering = false; restyle(tint: tint, appearance: effectiveAppearance) }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
    override func accessibilityPerformPress() -> Bool { action?(); return true }
  }
}

/// The climb suite's captures of a row under the pointer (LazySearchRowViews.swift's `LazySearchRow.forceHover`, by that
/// name, for CommandBar/E2E/LazySearchClimbSuites.swift): every row draws as hovered while it's set (read when a row is
/// next shown).
enum LazySearchRow {
  @MainActor static var forceHover = false

  /// The row's recipe (design rule K24), by name, for the rows that follow it (the list modals, `ModalSearchList`): the
  /// raised key 8 pt in from each side, the glyph's box 16 pt in from the key (16 pt glyph in a 20 pt box, 17 tall for an
  /// icon-like one, grown with Text size), the text 12 pt after the box, a subtitle 5 pt after the title, the hints on
  /// the right 16 apart and 16 pt in from the key, and 12 pt between the text and the hints.
  static let keyInset: CGFloat = 8
  static let iconX: CGFloat = keyInset + 16
  static let textGap: CGFloat = 12
  static let subtitleGap: CGFloat = 5
  static let hintSpacing: CGFloat = 16
  static let trailingInset: CGFloat = keyInset + 16
  @MainActor static var iconBox: CGFloat { DewType.icon(20) }
  @MainActor static func iconBoxHeight(iconLike: Bool) -> CGFloat { DewType.icon(iconLike ? 17 : 20) }

  /// The raised key's frame in a row `width` × `height`.
  static func keyFrame(width: CGFloat, height: CGFloat) -> CGRect {
    CGRect(x: keyInset, y: 0, width: width - 2 * keyInset, height: height)
  }

  /// How a row's glyph is drawn: 16 pt in its box, an image's corners at 3 pt, a symbol in the template's ink.
  @MainActor static func iconStyle(iconLike: Bool, color: NSColor?, wantsAccent: Bool = false) -> IconGlyph.Style {
    .init(color: color, fontSize: DewType.icon(16), size: iconBox, height: iconBoxHeight(iconLike: iconLike), imageCornerRadius: 3,
          templateRendering: true, wantsAccent: wantsAccent)
  }

  /// `DarkFaviconPlate`: the light plate behind a near-black favicon in dark mode, 20 pt at radius 5.
  static func stylePlate(_ plate: CALayer) {
    plate.cornerRadius = 5
    plate.cornerCurve = .continuous
    plate.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
  }

  /// A near-black favicon (its accent's luminance under 0.08) in dark mode: it sits on the plate (`stylePlate`).
  @MainActor static func wantsPlate(_ glyph: IconSpec, cache: CommandImageCache?, appearance: NSAppearance) -> Bool {
    ColorMath.isDark(appearance)
      && glyph.imageURL.flatMap { cache?.accentColor(for: $0, offline: true) }.map { luminance($0, in: appearance) < 0.08 } == true
  }

  /// sRGB relative luminance (0 black – 1 white), as `DarkFaviconPlate` reads it.
  private static func luminance(_ color: NSColor, in appearance: NSAppearance) -> Double {
    var rgb: NSColor?
    appearance.performAsCurrentDrawingAppearance { rgb = color.usingColorSpace(.sRGB) }
    guard let rgb else { return 1 }
    func linear(_ c: CGFloat) -> Double { let c = Double(c); return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
  }
}

/// `LazySearchView`'s switch (CommandBar/LazySearchView.swift), read from the same environment, and its height
/// helpers by the same names (CommandTrackSuites' `lazySearchLayoutTests` reads them). `DEW_LAZY_SEARCH_LAYOUT_EVERY_KEY=1`:
/// the modal layer places the card on every update and draws its shadow itself, as before; the app's list has no measuring
/// pass to bring back (its height was always worked out from its rows, `LazySearch.layOutList`).
// Main actor, as the app's list it reads.
@MainActor
enum LazySearchView {
  static let layoutEveryKey = ProcessInfo.processInfo.environment["DEW_LAZY_SEARCH_LAYOUT_EVERY_KEY"] == "1"
  static var rowHeight: CGFloat { LazySearch.rowHeight }
  static var answerRowHeight: CGFloat { LazySearch.AnswerRow.height }

  static func showsHeaders(_ filter: LazySearchFilter?) -> Bool { LazySearch.showsHeaders(filter) }

  static func snappedMaxHeight(_ sections: [LazySearchSection], headers: Bool,
                               heights: [String: CGFloat] = [:]) -> (height: CGFloat, capped: Bool) {
    LazySearch.snappedMaxHeight(sections, headers: headers, heights: heights)
  }

  /// The list's content height without measuring it: each row's fixed height (a standard, command or history row 45, a
  /// passage 56, an answer 52 or as measured, its credit open or not (`heights`, by option id)) and the 8 pt spacer
  /// under the last. Nil where a group's name shows (its text sets its height; there the list is measured).
  static func rowsHeight(_ sections: [LazySearchSection], headers: Bool,
                         heights: [String: CGFloat] = [:]) -> CGFloat? {
    if headers, sections.contains(where: { !$0.title.isEmpty }) { return nil }
    var height: CGFloat = 0
    for section in sections {
      for option in section.options {
        switch option.style {
        case .passage: height += LazySearch.passageHeight
        case .answer: height += heights[option.id] ?? answerRowHeight
        case .standard, .command, .history: height += rowHeight
        }
      }
    }
    return sections.isEmpty ? 0 : height + 8
  }
}

private extension LazySearchOption {
  /// Dew's suggestion row (`Suggestions`): its ✕ is Not now (`LazySearchRow.removeButton`).
  var isSuggestion: Bool {
    if case .suggestion = action { return true }
    return false
  }
}

#if DEW_E2E
extension LazySearch {
  var e2eScrollView: NSScrollView { scroll }
  /// Each row's frame in the window, by its flat index (its place, whether it has a view or not).
  var e2eRowFrames: [Int: NSRect] {
    Dictionary(placeByID.values.compactMap { i in places.indices.contains(i) ? (places[i].index, list.convert(places[i].frame, to: nil)) : nil },
               uniquingKeysWith: { first, _ in first })
  }
}
#endif
