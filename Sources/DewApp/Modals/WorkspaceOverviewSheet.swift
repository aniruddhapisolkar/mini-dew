import AppKit
import DewCore

/// "Workspaces" (its state is `WorkspaceOverviewState`): a sheet the window's size less 24 pt all round (under the top
/// bar), at most 1180 × 760 (`WorkspaceOverviewLayout`), on the panel glass (r18, size less 24 pt all round (under the
/// top bar), at most 1180 × 760 (`WorkspaceOverviewLayout`), on the panel glass (r18, rim 1 pt in) with the panel
/// outline. One 38 pt line 18 pt from its top, 28 pt in: the grid glyph (15 pt bold, accent) 7 pt before "Workspaces"
/// (19 pt bold); the search in the middle (at most 380 wide, 178 clear of either side; 38 pt, r10, primary 3.5 % / 5 %
/// dark with a 0.5 pt edge at 6 %, the magnifier 14 pt medium 12 pt in, 9 pt before the 15 pt field); "Archived n" at
/// the right (13 pt medium, the tray, the count in secondary; primary 6 % / 8 % dark, hovered 10 % / 14 %, r10, 10 ×
/// 8 pt in) while any are archived. 8 pt under it, a horizontal strip of 280 pt cards, 14 apart, 28 pt in, 6 pt from
/// its top and 24 from its bottom; "No pages match “…”" in its middle when a search finds nothing.
///
/// A card (r = the cards' radius by the window's): its name (15 pt semibold, kerned 0.1, primary 90 %, 100 % while the
/// pointer is on the card; the hat first on an incognito one; its icon 5 pt after) over how many pages (caption medium,
/// secondary 80 %) and its chips (the profile, In another window: 16 pt capsules, 8 pt glyph, 10.5 pt medium), 15 pt
/// in, 12 above and 10 below; then its pages 8 pt in, 2 apart, 10 under the last: 32 pt page rows (the favicon 15 pt
/// r3.2, 8 pt, the title 13 pt at primary 82 %; a subpage 16 pt further in, a page in a folder 14; the mini-window's
/// mark and the pin at the end; no fill of their own, hovered or shown: no page shows as picked), folder rows (30 pt +
/// 4), dividers and the Side label (24 pt + 4, 12 pt semibold), or a placeholder. One card is raised (easeOut 0.15):
/// the one under the pointer, else the keys' card, else the window's own workspace's; its whole fill (a white 5.5 %
/// lift in the dark), the rows' emboss and a 7 pt shadow 3 pt down; the others at 60 % / 55 % dark with a 0.5 pt
/// secondary 14 % edge. A click on a card (its name, a page, the room under them) goes to its workspace as it was left,
/// with the pointing hand over it while no page is dragged; under a search a row matching it opens its page. The raise
/// stays on the last card pointed at while the pointer crosses the gap to the next (the state's `hover`).
///
/// Search: typing searches every workspace; ↑ / ↓ walk the matching pages (the keyed one in the accent at 25 % and
/// scrolled to its card's middle) and ↩ opens it; a search's change of cards shows them in their places at once, and
/// the strip brings the keys' card in at once too.
///
/// While a page is dragged: the cards that may take it show the dashed drop outline and "Drop pages here" (12 pt
/// medium, 36 pt, 10 pt in), lit (accent 12 %) under the page; the ones that can't step back to 45 %; all on easeOut
/// 0.15. The dragged row is at 35 %, and a 32 pt card of it (r10, the theme's background, a 0.5 pt edge, an 8 pt shadow
/// 3 pt down) follows the pointer 10 pt to its right. The strip scrolls to a highlighted card (easeOut 0.15), a card at
/// a time under a page held at its edge (easeInOut 0.22); it opens on this window's card, centered.
///
/// Every card has its frame (a page can be dropped on any). The strip opens on this window's card, centered (clamped at
/// its ends), in its first layout, and only that card's pages are drawn in the first frame; the other cards in view
/// show their name and page count there and draw their pages one a frame after it, nearest the middle first, then two
/// cards ahead of the way the strip moves and one behind (`WorkspaceOverviewState.drawFlag`, `beginDrawing`); cards
/// further off are bare frames until the strip comes near, and a card keeps its pages once drawn while the sheet is up
/// (`WorkspaceOverviewCardSlot`). While the strip moves under a still pointer the cards take no hover or click
/// (`pointerHeld`: the state's own hover guard does that here; the cards' hit test isn't held, as a click gives the
/// pointer back before it goes on and a scroll's events must keep reaching the view it began on). The other cards in
/// view slide out from under this window's card once the sheet's first frame is on screen, both ways from a card in the
/// middle, one way from the strip's first or last (`WorkspaceOverviewFan`, `CardView.applyFan`); each other card's
/// pages then glide in from the top down the first time it draws them (`CardView.glide`). Closing hides the modal layer
/// in the closing key's frame (`CommandSystem.hideModalLayerUntilCommitted`); it shows again once the frame without the
/// sheet is committed (`viewDidMoveToWindow`).
///
/// Keys (the field's, `NavigableField`): the arrows walk the cards (← / → only while nothing is typed; ⇥ / ⇧⇥ always),
/// ↩ goes to the card's workspace, ⎋ clears the search then closes, ⌘Z with nothing typed is the app's undo.
///
/// Placed by the modal layer from the window (`frame(in:topBarHeight:top:)`), not from its fitting size.
@MainActor
final class WorkspaceOverviewSheet: NSView {
  static let cornerRadius: CGFloat = 18
  static let horizontalInset: CGFloat = 28
  /// The strip's fade at a side with more cards past it (`WorkspaceOverviewModalView.stripFadeLength`): long enough
  /// that a card cut close to the sheet's edge reads as fading out, not as cut.
  static let stripFadeLength: CGFloat = 64
  /// A card's list's fades (`WorkspaceOverviewCardView.fadeTop` / `fadeBottom`): about two thirds of a row at the top,
  /// a row at the bottom.
  static let listFadeTop: CGFloat = 20
  static let listFadeBottom: CGFloat = 32
  /// 18 above the header's 38 pt line, 8 under it.
  static let headerHeight: CGFloat = 18 + 38 + 8

  /// Where the modal layer puts the sheet: `WorkspaceOverviewLayout`'s size in the layer's `bounds` (the window less the top
  /// bar), centered, its top at `top` (`ModalLayout.topOffset`'s margin plus the top bar).
  static func frame(in bounds: CGRect, topBarHeight: CGFloat, top: CGFloat) -> CGRect {
    let size = WorkspaceOverviewLayout.size(in: bounds.size, topBarHeight: topBarHeight)
    return CGRect(x: (bounds.width - size.width) / 2, y: top, width: size.width, height: size.height)
  }

  let state: WorkspaceOverviewState
  private let app: AppState
  private let env: CommandEnvironment
  private let glass: PanelGlass
  private let outline = StillShapeLayer()
  private let titleIcon = StillLayer()
  private let title = Label(labelWithString: "Workspaces")
  private let archivedButton = ArchivedButton()
  private var archivedTip: ToolTip?
  private let searchBox = Base()
  private let fieldBox = StillShapeLayer()
  private let glassGlyph = StillLayer()
  private var navigable: NavigableField!
  private var fieldKeys: FieldKeys?
  private let strip = StripScroll()
  private let stripContent = Base()
  private var stripScroller: Scroller!
  private var cardViews: [UUID: CardView] = [:]
  private var shownCards: [CardView] = []
  private let noMatch = Label(labelWithString: "")
  private let preview: DragPreview
  private var observation: StateObservation?
  private var dragObservation: StateObservation?
  private var scrollObservation: StateObservation?
  private var themeObservation: StateObservation?
  /// The page being dragged, whether a card would take it, and the pointer, as `dragObservation` last read them; and the
  /// sheet's frame in the modal layer as `updateFrames` last set it (layout reads these, never the state).
  private var drag = DragRead()
  private var sheetFrame = CGRect.zero

  private struct DragRead: Equatable {
    var dragging: WorkspaceOverviewState.Dragging?
    var targeted = false
    var location = CGPoint.zero

    init() {}

    @MainActor init(_ state: WorkspaceOverviewState) {
      dragging = state.dragging
      targeted = state.dropTarget != nil
      location = state.dragLocation
    }
  }
  /// The theme and the window's corners as `themeObservation` last read them, handed to the cards, their rows and the
  /// drag's preview (layout draws these, never the palette or the layout state).
  private var theme = Theme()
  /// What the sheet's observation read last (`readSheet`): `opening`, the cards the strip shows as it opens (by id).
  private var snapshot: (workspaces: [Workspace], found: [UUID: WorkspaceOverview.Card]?, archived: Int, opening: Set<UUID>)?
  /// The search's results as last read (`readSheet`), and as last handed to the state (`applySheet`).
  private var searchResults: [WorkspaceOverviewState.SearchResult]?
  private var lastSearchResults: [WorkspaceOverviewState.SearchResult]?
  private var lastHighlight: UUID?
  private var lastScrollStep: WorkspaceOverviewState.ScrollStep?
  /// The sheet's size as the modal layer places it (`WorkspaceOverviewModalView`'s `size`): the strip is as wide.
  private let sheetSize: CGSize
  /// Where the strip opens (`WorkspaceOverview.stripOpening`): its first layout puts it there, not a scroll after it.
  private var openingOffset: CGFloat = 0
  private var pendingOpening = true
  /// The cards the strip shows (a search hides some), in its order, and its width, as last handed to the state.
  private var stripOrder: [UUID] = []
  private var drawingWidth: CGFloat = 0
  /// From the sheet's first frame until it goes (`beginDrawing` … `endDrawing`).
  private var drawing = false

  init(app: AppState, env: CommandEnvironment) {
    self.app = app
    self.env = env
    // `WorkspaceOverviewModalView.init`: the opening's fan (`WorkspaceOverviewFan`) from the sheet's size
    // (`WorkspaceOverviewLayout.size` in the modal layer's room): the other cards in view, by card, each starting under
    // this window's card.
    let modalLayer = app.commandSystem?.modalHostingView as? ModalLayer
    sheetSize = modalLayer.map { WorkspaceOverviewLayout.size(in: $0.bounds.size, topBarHeight: $0.topBarHeight) } ?? .zero
    var slides: [UUID: WorkspaceOverview.FanSlide] = [:]
    if WorkspaceOverviewFan.isOn, sheetSize.width > 0, let current = app.currentWorkspace {
      let workspaces = WorkspaceOverview.workspaces(in: app.library)
      let index = workspaces.firstIndex { $0.id == current.id } ?? 0
      let opening = WorkspaceOverview.stripOpening(count: workspaces.count, current: index, stripWidth: sheetSize.width,
                                                   inset: Self.horizontalInset, cardWidth: WorkspaceOverviewLayout.cardWidth,
                                                   spacing: WorkspaceOverviewLayout.cardSpacing)
      for slide in WorkspaceOverview.fan(opening: opening, current: index, cardWidth: WorkspaceOverviewLayout.cardWidth,
                                         spacing: WorkspaceOverviewLayout.cardSpacing) {
        slides[workspaces[slide.index].id] = slide
      }
    }
    state = WorkspaceOverviewState(app: app, modals: env.modals, fan: slides)
    glass = PanelGlass(app: app)
    preview = DragPreview(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    glass.cornerRadius = Self.cornerRadius
    glass.rimInset = 1
    addSubview(glass)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    outline.actions = ["path": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(outline)
    titleIcon.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
    titleIcon.zPosition = 10
    layer?.addSublayer(titleIcon)
    DewType.track(title, 19, weight: .bold)
    title.textColor = .labelColor
    title.isSelectable = false
    addSubview(title)
    // The archived workspaces.
    archivedButton.app = app
    archivedButton.action = { [weak env] in env?.modals.present(.archivedWorkspaces) }
    archivedTip = ToolTip(on: archivedButton, app: app, text: { "Show archived workspaces" }, layer: .modal)
    addSubview(archivedButton)
    ViewAnchors.tag(archivedButton, "workspaceOverview.archived")
    // The search.
    searchBox.wantsLayer = true
    fieldBox.lineWidth = 0.5
    fieldBox.actions = ["path": NSNull(), "backgroundColor": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    fieldBox.fillColor = nil
    searchBox.layer?.addSublayer(fieldBox)
    glassGlyph.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
    searchBox.layer?.addSublayer(glassGlyph)
    navigable = NavigableField(config())
    // ← / → for the cards while nothing is typed, the rest the field's own.
    let keys = FieldKeys(inner: navigable) { [weak self] right in self?.state.moveCard(right: right) ?? false }
    navigable.field.delegate = keys
    fieldKeys = keys
    navigable.field.undoWhenEmpty = { [state] in state.undo() }
    searchBox.addSubview(navigable.field)
    addSubview(searchBox)
    ViewAnchors.tag(searchBox, "workspaceOverview.search")
    // The strip.
    // Layer-backed for its fade mask (`EdgeFade`).
    strip.wantsLayer = true
    strip.drawsBackground = false
    strip.hasHorizontalScroller = false
    strip.hasVerticalScroller = false
    strip.automaticallyAdjustsContentInsets = false
    strip.horizontalScrollElasticity = .automatic
    strip.verticalScrollElasticity = .none
    strip.documentView = stripContent
    // One reading of where the strip is: which cards are wanted follows it (`onScrollGeometryChange`).
    strip.onScroll = { [weak self] in
      guard let self, self.drawing else { return }
      self.state.stripScrolled(to: self.strip.contentView.bounds.minX)
    }
    addSubview(strip)
    stripScroller = Scroller(strip)
    ViewAnchors.tag(strip, "workspaceOverview.strip")
    DewType.track(noMatch, 13)
    noMatch.textColor = .secondaryLabelColor
    noMatch.isSelectable = false
    noMatch.isHidden = true
    addSubview(noMatch)
    ViewAnchors.tag(noMatch, "workspaceOverview.noMatch")
    preview.isHidden = true
    addSubview(preview)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Workspaces")
    observation = StateObservation(read: { [weak self] in self?.readSheet() }, changed: { [weak self] _ in self?.applySheet() })
    drag = DragRead(state)
    dragObservation = StateObservation(value: { [weak self] in self.map { DragRead($0.state) } }, changed: { [weak self] _ in
      guard let self else { return }
      self.drag = DragRead(self.state)
      self.layoutPreview()
    })
    scrollObservation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.state.highlight
      _ = self.state.scrollStep
    }, changed: { [weak self] _ in self?.followScroll() })
    theme = Theme(app)
    preview.colors = theme.colors
    themeObservation = StateObservation(value: { [weak app] in Theme(app) }, changed: { [weak self] _ in self?.takeTheme() })
    applySheet()
  }

  /// A new theme or window corners: the sheet, every card (and its rows) and the preview draw it.
  private func takeTheme() {
    theme = Theme(app)
    preview.colors = theme.colors
    for view in cardViews.values { view.theme = theme }
    needsLayout = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  /// The layer sizes the sheet from the window (`frame(in:topBarHeight:top:)`); this is only a stand-in, the window's
  /// room less no top bar.
  override var fittingSize: NSSize { WorkspaceOverviewLayout.size(in: superview?.bounds.size ?? .zero, topBarHeight: 0) }
  // Pointer action: none — the sheet takes its clicks
  override func mouseDown(with event: NSEvent) {}
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      // `.onAppear`: Esc clears the search before it closes the sheet; the UI scenarios find the sheet.
      env.modals.escapeOverride = { [state] in state.escape() }
      WorkspaceOverviewState.shown = state
      // The strip's `.onAppear`, in the sheet's first frame: it opens on this window's card, and after that frame the
      // cards in view draw their pages, a card a frame (`beginDrawing`).
      beginDrawing()
    } else {
      // `.onDisappear`: the strip's (nothing more drawn for it, the fan over) and the sheet's.
      if drawing {
        drawing = false
        state.endDrawing()
      }
      state.cancelDrag()
      stripScroller.stop()
      // Its views are down: the modal layer, hidden as it closed, shows again after this frame.
      app.commandSystem?.modalLayerShowsAfterCommit()
    }
  }

  /// The strip opens at `WorkspaceOverview.stripOpening`'s offset for this window's card in the strip's first layout,
  /// and the state takes it from the sheet's first frame (`WorkspaceOverviewModalView.strip`'s `.onAppear`).
  private func beginDrawing() {
    guard !drawing, let snapshot else { return }
    let width = sheetSize.width > 0 ? sheetSize.width : bounds.width
    guard width > 0 else { return }
    let order = Self.order(snapshot)
    let currentIndex = snapshot.workspaces.firstIndex { $0.id == state.current?.id } ?? 0
    openingOffset = WorkspaceOverview.stripOpening(count: snapshot.workspaces.count, current: currentIndex, stripWidth: width,
                                                   inset: Self.horizontalInset, cardWidth: WorkspaceOverviewLayout.cardWidth,
                                                   spacing: WorkspaceOverviewLayout.cardSpacing).offset
    drawing = true
    stripOrder = order
    drawingWidth = width
    state.beginDrawing(order: order, stripWidth: width, offset: openingOffset)
  }

  /// The cards the strip shows, in its order (a search hides the ones without a match).
  private static func order(_ snapshot: (workspaces: [Workspace], found: [UUID: WorkspaceOverview.Card]?, archived: Int, opening: Set<UUID>)) -> [UUID] {
    snapshot.found.map { found in snapshot.workspaces.filter { found[$0.id] != nil }.map(\.id) } ?? snapshot.workspaces.map(\.id)
  }

  /// `.onChange(of: order)` / `.onChange(of: size.width)`: the strip shows other cards or got another width.
  private func stripMayHaveChanged(width: CGFloat) {
    guard drawing, let snapshot else { return }
    let order = Self.order(snapshot)
    guard order != stripOrder || width != drawingWidth else { return }
    stripOrder = order
    drawingWidth = width
    state.stripChanged(order: order, stripWidth: width)
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    if newSize.width > 0 { stripMayHaveChanged(width: newSize.width) }
  }

  override func setFrameOrigin(_ newOrigin: NSPoint) {
    super.setFrameOrigin(newOrigin)
    updateFrames()
  }

  // MARK: The field

  private func config() -> NavigableField.Config {
    let state = self.state
    return NavigableField.Config(
      placeholder: "Search pages", text: { state.query }, setText: { value in if state.query != value { state.query = value } },
      fontSize: 15, insertionColor: app.palette.accent,
      // The pages aren't counted here (that would list every workspace at every update): the keys ask the state.
      numberOfOptions: Int.max / 2, wrapAround: false,
      highlightedIndex: { state.highlightIndex }, setHighlightedIndex: { state.fieldSetHighlight($0) }, allowComplete: false,
      choose: { _ in state.openHighlight() },
      verticalMove: { _, down in state.moveHighlight(down: down) },
      cancel: { [weak env] in if !state.escape() { env?.modals.dismiss() } })
  }

  // MARK: The cards

  /// What the sheet shows, read under observation: the workspaces, a search's cards (one pass over every workspace; without
  /// one each card lists its own workspace), how many are archived.
  private func readSheet() {
    let library = app.library
    let workspaces = WorkspaceOverview.workspaces(in: library)
    // Nil while browsing (`searchCards`): only a search builds every workspace's rows.
    let searchCards = state.searchCards
    let found = searchCards.map { Dictionary($0.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) }
    // What the search's keys walk: each card's matching pages, or the card itself (`searchResults(in:)`).
    searchResults = searchCards.map { state.searchResults(in: $0) }
    // The cards the strip shows as it opens, centered on this window's card (clamped at its ends): they show their name
    // and page count from the first frame (`inViewAtOpening`).
    let currentIndex = workspaces.firstIndex { $0.id == state.current?.id } ?? 0
    let opening = WorkspaceOverview.stripOpening(count: workspaces.count, current: currentIndex, stripWidth: sheetSize.width,
                                                 inset: Self.horizontalInset, cardWidth: WorkspaceOverviewLayout.cardWidth,
                                                 spacing: WorkspaceOverviewLayout.cardSpacing)
    let inView = Set(opening.inView.compactMap { workspaces.indices.contains($0) ? workspaces[$0].id : nil })
    snapshot = (workspaces, found, library.archivedWorkspaces.count, inView)
  }

  private func applySheet() {
    // The sheet evaluated again (`WorkspaceOverviewModalView.bodies`: the search spec counts them while the pointer picks
    // rows).
    WorkspaceOverviewModalView.bodies += 1
    guard let snapshot else { return }
    var next: [CardView] = []
    var live = Set<UUID>()
    for workspace in snapshot.workspaces {
      live.insert(workspace.id)
      let view: CardView
      if let existing = cardViews[workspace.id], existing.workspace === workspace {
        view = existing
      } else {
        cardViews[workspace.id]?.removeFromSuperview()
        view = CardView(app: app, state: state, workspace: workspace, inViewAtOpening: snapshot.opening.contains(workspace.id))
        view.beganDrag = { [weak self] in self?.updateFrames() }
        view.theme = theme
        cardViews[workspace.id] = view
        state.setCardView(view, for: workspace.id)
      }
      view.inViewAtOpening = snapshot.opening.contains(workspace.id)
      view.setSearch(searching: snapshot.found != nil, found: snapshot.found?[workspace.id])
      // A search that finds nothing in a workspace leaves no card (nor its frame for a drop) in the strip.
      if snapshot.found == nil || snapshot.found?[workspace.id] != nil { next.append(view) }
    }
    for (id, view) in cardViews where !live.contains(id) {
      view.removeFromSuperview()
      cardViews[id] = nil
    }
    for view in cardViews.values where !next.contains(where: { $0 === view }) { view.removeFromSuperview() }
    for view in next where view.superview !== stripContent { stripContent.addSubview(view) }
    shownCards = next
    if let found = snapshot.found, found.isEmpty {
      noMatch.stringValue = "No pages match “\(state.query.trimmingCharacters(in: .whitespacesAndNewlines))”"
      noMatch.isHidden = false
    } else {
      noMatch.isHidden = true
    }
    archivedButton.count = snapshot.archived
    archivedButton.isHidden = snapshot.archived == 0
    archivedButton.setAccessibilityLabel("Archived workspaces, \(snapshot.archived)")
    navigable.update(config())
    stripMayHaveChanged(width: drawingWidth)
    // `.onChange(of: results)`: the selection kept by identity as the rows change (the query's own change is the
    // state's: `query`'s didSet).
    if searchResults != lastSearchResults {
      lastSearchResults = searchResults
      if let searchResults { state.searchResultsChanged(searchResults) }
    }
    needsLayout = true
  }

  // MARK: Scrolling the strip

  /// `UnitPoint(x: fraction, y: 0.5)` too: the card's point at that fraction of its width at the same fraction of the
  /// strip's.
  private enum Anchor { case center, leading, trailing, fraction(CGFloat) }

  /// `ScrollViewReader.scrollTo`: the card to the anchor (nil: the least move that shows it whole), within the strip's
  /// ends; on `duration`'s curve, or at once.
  private func scrollStrip(to id: UUID, anchor: Anchor?, duration: Double?, curve: Scroller.Curve) {
    layoutSubtreeIfNeeded()
    guard let card = cardViews[id], card.superview === stripContent else { return }
    let frame = card.frame
    let visible = strip.contentView.bounds
    var x = visible.minX
    switch anchor {
    case .center: x = frame.midX - visible.width / 2
    case .leading: x = frame.minX
    case .trailing: x = frame.maxX - visible.width
    case .fraction(let f): x = frame.minX + f * (frame.width - visible.width)
    case nil:
      if frame.minX < visible.minX || frame.width > visible.width { x = frame.minX } else if frame.maxX > visible.maxX { x = frame.maxX - visible.width }
    }
    x = min(max(0, x), max(0, stripContent.frame.width - visible.width))
    guard abs(x - visible.minX) > 0.25 else { return }
    stripScroller.scroll(to: CGPoint(x: x, y: 0), duration: duration, curve: curve)
  }

  /// The highlight's card (easeOut 0.15), a held page's next card (easeInOut 0.22, to that side): not gated by Enable
  /// animations, at the app's length (`Motion`).
  private func followScroll() {
    if state.highlight != lastHighlight {
      lastHighlight = state.highlight
      // A card the pointer picked a row on is under the pointer: the strip stays put.
      if let card = lastHighlight, !state.highlightByPointer {
        if state.highlightMovedBySearch {
          // The search changed the cards in this update (they're in their new places at once): the strip brings the
          // card in at once too, the least move that shows it (`proxy.scrollTo(card)` with animations off).
          scrollStrip(to: card, anchor: nil, duration: nil, curve: Scroller.easeOut)
        } else {
          reveal(card)
        }
      }
    }
    if state.scrollStep != lastScrollStep {
      lastScrollStep = state.scrollStep
      if let step = lastScrollStep {
        let anchor = cardAnchor(toEnd: step.towardEnd).map(Anchor.fraction) ?? (step.towardEnd ? .trailing : .leading)
        scrollStrip(to: step.card, anchor: anchor, duration: Motion.duration(0.22), curve: Scroller.easeInOut)
      }
    }
  }

  /// The fraction that brings a card in just inside the strip's fade at that side (`cardAnchor(toEnd:)`).
  private func cardAnchor(toEnd: Bool) -> CGFloat? {
    EdgeFade.anchor(item: WorkspaceOverviewLayout.cardWidth, viewport: strip.contentView.bounds.width, inset: Self.stripFadeLength,
                    toEnd: toEnd)
  }

  /// The card the keys moved to, clear of the strip's fades (`reveal(_:proxy:)`): wholly in view between them, it stays
  /// put; otherwise it comes in at the side it was past, just inside that side's fade. Near the strip's own end the scroll
  /// stops at the end, where there's no fade.
  private func reveal(_ id: UUID) {
    layoutSubtreeIfNeeded()
    let visible = strip.contentView.bounds
    guard let card = cardViews[id], card.superview === stripContent, visible.width > 0 else {
      scrollStrip(to: id, anchor: nil, duration: Motion.duration(0.15), curve: Scroller.easeOut)
      return
    }
    let frame = card.frame
    let left = visible.minX + Self.stripFadeLength, right = visible.maxX - Self.stripFadeLength
    if frame.minX >= left - 0.5 && frame.maxX <= right + 0.5 { return }
    let anchor = cardAnchor(toEnd: frame.maxX > right).map(Anchor.fraction)
    scrollStrip(to: id, anchor: anchor, duration: Motion.duration(0.15), curve: Scroller.easeOut)
  }

  // MARK: Layout

  /// The sheet's and the strip's frames in the modal layer (top-left points), where the drag's pointer is read too.
  private func updateFrames() {
    guard let host = app.commandSystem?.modalHostingView, let window, host.window === window else { return }
    sheetFrame = convert(bounds, to: host)
    state.sheetFrame = sheetFrame
    state.stripFrame = strip.convert(strip.bounds, to: host)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let colors = theme.colors
    let dark = ColorMath.isDark(appearance)
    glass.frame = bounds
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: Self.cornerRadius - 0.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    // The header line: 18 pt down, 38 tall, 28 pt in.
    let inset = Self.horizontalInset
    let midY: CGFloat = 18 + 38 / 2
    let ts = title.intrinsicContentSize
    var titleX = inset
    // The box its button in the sidebar opens (`ClutterBoxGlyph`), standing still (`DewSymbol.clutterBox`).
    if let image = SymbolImages.image(DewSymbol.clutterBox.rawValue, pointSize: 15, weight: .bold, color: colors.accent, appearance: appearance, scale: scale) {
      image.apply(to: titleIcon)
      titleIcon.frame = CGRect(x: inset, y: midY - image.size.height / 2, width: image.size.width, height: image.size.height)
      titleX = inset + image.size.width + 7
    }
    title.frame = CGRect(x: titleX - 2, y: midY - ts.height / 2, width: ts.width, height: ts.height)
    let bs = archivedButton.fittingSize
    archivedButton.frame = CGRect(x: bounds.width - inset - bs.width, y: midY - bs.height / 2, width: bs.width, height: bs.height)
    // The search: at most 380 wide, 178 pt clear of the line's sides, centered.
    let fieldWidth = max(0, min(380, bounds.width - 2 * inset - 2 * 178))
    searchBox.frame = CGRect(x: (bounds.width - fieldWidth) / 2, y: 18, width: fieldWidth, height: 38)
    let box = searchBox.bounds
    // The fill is the layer's own background in Core Animation's continuous corner (Shapes.fill); the strokeBorder
    // stays on the path.
    Shapes.fill(fieldBox, box, radius: 10)
    fieldBox.path = Shapes.continuous(box.insetBy(dx: 0.25, dy: 0.25), radius: 10)
    fieldBox.backgroundColor = NSColor.labelColor.opacity(dark ? 0.05 : 0.035).cgColor(in: appearance)
    fieldBox.strokeColor = NSColor.labelColor.opacity(0.06).cgColor(in: appearance)
    var fx: CGFloat = 12
    if let image = SymbolImages.image("magnifyingglass", pointSize: 14, weight: .medium, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
      image.apply(to: glassGlyph)
      glassGlyph.frame = CGRect(x: 12, y: box.midY - image.size.height / 2, width: image.size.width, height: image.size.height)
      fx = glassGlyph.frame.maxX + 9
    }
    let field = navigable.field
    let fh = field.intrinsicContentSize.height
    // By its alignment rect, as the favorite picker's field is placed.
    field.frame = field.frame(forAlignmentRect: CGRect(x: fx, y: box.midY - fh / 2, width: max(0, box.maxX - 12 - fx), height: fh))
    // The strip: the rest, its cards 28 pt in, 14 apart, 6 pt from its top and 24 from its bottom.
    let stripRect = CGRect(x: 0, y: Self.headerHeight, width: bounds.width, height: max(0, bounds.height - Self.headerHeight))
    strip.frame = stripRect
    strip.tile()
    let n = CGFloat(shownCards.count)
    let cardWidth = WorkspaceOverviewLayout.cardWidth, spacing = WorkspaceOverviewLayout.cardSpacing
    let contentWidth = 2 * inset + n * cardWidth + max(0, n - 1) * spacing
    stripContent.frame = CGRect(x: 0, y: 0, width: max(contentWidth, stripRect.width), height: stripRect.height)
    for (i, card) in shownCards.enumerated() {
      card.frame = CGRect(x: inset + CGFloat(i) * (cardWidth + spacing), y: 6, width: cardWidth, height: max(0, stripRect.height - 6 - 24))
    }
    // A strip narrower than it was (a search) keeps within its ends.
    let maxX = max(0, stripContent.frame.width - strip.contentView.bounds.width)
    if strip.contentView.bounds.minX > maxX {
      strip.contentView.scroll(to: CGPoint(x: maxX, y: 0))
      strip.reflectScrolledClipView(strip.contentView)
    }
    strip.fade.update(strip)
    if !noMatch.isHidden {
      let ns = noMatch.intrinsicContentSize
      noMatch.frame = CGRect(x: stripRect.midX - ns.width / 2, y: stripRect.midY - ns.height / 2, width: ns.width, height: ns.height)
    }
    if pendingOpening, stripRect.width > 0, !shownCards.isEmpty {
      // `.defaultScrollAnchor(…, for: .initialOffset)`: the strip's first offset is on this window's card, centered, in its
      // first layout (no frame shows the strip's start first).
      pendingOpening = false
      let x = min(max(0, openingOffset), max(0, stripContent.frame.width - strip.contentView.bounds.width))
      if abs(strip.contentView.bounds.minX - x) > 0.25 {
        strip.contentView.scroll(to: CGPoint(x: x, y: 0))
        strip.reflectScrolledClipView(strip.contentView)
      }
    }
    updateFrames()
    layoutPreview()
  }

  /// The floating page, its leading edge 10 pt right of the pointer and its middle on the pointer's height.
  private func layoutPreview() {
    let dragging = drag.dragging
    preview.show(dragging, targeted: drag.targeted)
    preview.isHidden = dragging == nil
    guard dragging != nil else { return }
    let size = preview.size
    let location = drag.location
    preview.frame = CGRect(x: location.x - sheetFrame.minX + 10, y: location.y - sheetFrame.minY - 16, width: size.width,
                           height: size.height)
  }

  // MARK: Kit

  /// The theme's colors and the window's corner radius, compared by value.
  struct Theme: Equatable {
    var colors = PaletteColors()
    var windowCornerRadius: CGFloat = ShellGeometry.defaultWindowCornerRadius

    init() {}

    @MainActor init(_ app: AppState?) {
      colors = PaletteColors(app?.palette)
      if let app { windowCornerRadius = app.layout.windowCornerRadius }
    }
  }

  /// A top-down view that relays out on an appearance change.
  class Base: NSView {
    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }
  }

  /// A view that takes no clicks (its tooltips' tracking areas still work).
  class PassThrough: Base {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  /// `.onContinuousHover` on a card's page rows during a search (`WorkspaceOverviewRowsHover`): on as the pointer comes
  /// onto them or moves there, off as it leaves. It takes no clicks.
  final class RowsHover: PassThrough {
    var changed: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — tells the search whether the pointer is on this card's page rows
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — tells the search whether the pointer is on this card's page rows
    override func mouseEntered(with event: NSEvent) { changed?(true) }
    // Pointer action: none — tells the search whether the pointer is on this card's page rows
    override func mouseMoved(with event: NSEvent) { changed?(true) }
    // Pointer action: none — tells the search whether the pointer is on this card's page rows
    override func mouseExited(with event: NSEvent) { changed?(false) }
  }

  /// A card's room as a button (`WorkspaceOverviewCardButtonStyle`: drawn as it is, no dimming while held): a click that
  /// starts and ends on it (the one that brings the window forward too) runs `onClick`. Its scrolling goes on up.
  final class Surface: Base {
    var onClick: (() -> Void)?
    private var down = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) { down = bounds.contains(convert(event.locationInWindow, from: nil)) }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      defer { down = false }
      guard down, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      onClick?()
    }
  }

  /// SwiftUI's `.easeOut` / `.easeInOut` Bézier at `u` (0…1).
  static func ease(_ u: Double, _ c: Scroller.Curve) -> Double {
    guard u > 0 else { return 0 }
    guard u < 1 else { return 1 }
    func bezier(_ t: Double, _ a: Double, _ b: Double) -> Double { 3 * (1 - t) * (1 - t) * t * a + 3 * (1 - t) * t * t * b + t * t * t }
    var lo = 0.0, hi = 1.0
    for _ in 0..<40 {
      let t = (lo + hi) / 2
      if bezier(t, c.x1, c.x2) < u { lo = t } else { hi = t }
    }
    return bezier((lo + hi) / 2, c.y1, c.y2)
  }

  /// `image` drawn `size` big in `color` (a template's coverage), for a layer.
  static func tinted(_ image: NSImage, size: CGSize, color: NSColor, appearance: NSAppearance, scale: CGFloat) -> CGImage? {
    guard size.width > 0, size.height > 0,
          let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((size.width * scale).rounded(.up)), pixelsHigh: Int((size.height * scale).rounded(.up)),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    appearance.performAsCurrentDrawingAppearance {
      Tint.draw(image, in: NSRect(origin: .zero, size: size), color: color)
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage
  }

  /// Dew's own symbol (`DewImage.symbol`) `height` tall at its aspect, as the sidebar's title draws the hat.
  /// `SymbolImages`' bitmap at the point size whose image is that tall (its size whole pixels), not a bitmap of another
  /// size scaled to it. Every caller passes a symbol set (an image that isn't one would come out at its own size); the
  /// scaled draw below is for a name `SymbolImages` doesn't know.
  static func dewSymbol(_ symbol: DewSymbol, height: CGFloat, color: NSColor, appearance: NSAppearance, scale: CGFloat) -> (image: CGImage, size: CGSize)? {
    if let drawn = SymbolImages.image(symbol.rawValue, imageHeight: height, color: color, appearance: appearance, scale: scale) {
      return (drawn.image, drawn.size)
    }
    guard let image = DewImage.nsImage(named: symbol.rawValue) else { return nil }
    let aspect = image.size.width / max(1, image.size.height)
    let size = CGSize(width: height * aspect, height: height)
    return tinted(image, size: size, color: color, appearance: appearance, scale: scale).map { (image: $0, size: size) }
  }

  /// A label's frame for its text at `x` (the label's 2 pt inset either side), `width` at most for the text, its middle at
  /// `midY`.
  static func place(_ label: NSTextField, x: CGFloat, midY: CGFloat, maxWidth: CGFloat = .greatestFiniteMagnitude) {
    let s = label.intrinsicContentSize
    label.frame = CGRect(x: x - 2, y: midY - s.height / 2, width: max(0, min(s.width, maxWidth + 4)), height: s.height)
  }

  /// A symbol layer's contents and frame, its middle at (`x` + its width / 2, `midY`); its width (0 for none).
  @discardableResult
  static func place(_ layer: CALayer, symbol: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor, x: CGFloat, midY: CGFloat,
                    appearance: NSAppearance, scale: CGFloat) -> CGFloat {
    guard let image = SymbolImages.image(symbol, pointSize: pointSize, weight: weight, color: color, appearance: appearance, scale: scale) else {
      layer.contents = nil
      return 0
    }
    image.apply(to: layer)
    // On whole pixels: a symbol a fraction of a pixel off is resampled.
    layer.frame = Pixel.origin(CGRect(x: x, y: midY - image.size.height / 2, width: image.size.width, height: image.size.height), scale: scale)
    return image.size.width
  }

  /// A still layer with no implicit motion of its contents or frame.
  static func still() -> StillLayer {
    let layer = StillLayer()
    layer.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "opacity": NSNull()]
    return layer
  }

  /// A scroll view's own scroll toward a point over a curve, frame by frame on the display link (a clip view's origin
  /// can't run on the render server: AppKit lays the visible rows out from it); stops when something else scrolls it.
  @MainActor
  final class Scroller: NSObject {
    typealias Curve = (x1: Double, y1: Double, x2: Double, y2: Double)
    static let easeOut: Curve = (0, 0, 0.58, 1)
    static let easeInOut: Curve = (0.42, 0, 0.58, 1)

    private weak var scrollView: NSScrollView?
    private var run: (from: CGPoint, to: CGPoint, start: CFTimeInterval, duration: Double, curve: Curve)?
    private var link: CADisplayLink?
    private var lastSet = CGPoint.zero

    init(_ scroll: NSScrollView) {
      self.scrollView = scroll
      super.init()
    }

    func scroll(to point: CGPoint, duration: Double?, curve: Curve) {
      guard let scroll = scrollView else { return }
      let clip = scroll.contentView
      stop()
      guard let duration, duration > 0, scroll.window != nil, clip.bounds.origin != point else {
        set(point)
        return
      }
      run = (clip.bounds.origin, point, CACurrentMediaTime(), duration, curve)
      lastSet = clip.bounds.origin
      ShellPerfCounters.motion(duration)
      let link = scroll.displayLink(target: self, selector: #selector(tick(_:)))
      link.add(to: .main, forMode: .common)
      self.link = link
    }

    private func set(_ point: CGPoint) {
      guard let scroll = scrollView else { return }
      scroll.contentView.scroll(to: point)
      scroll.reflectScrolledClipView(scroll.contentView)
      lastSet = scroll.contentView.bounds.origin
    }

    @objc private func tick(_ link: CADisplayLink) {
      guard let run, let scroll = scrollView, scroll.window != nil else { return stop() }
      let at = scroll.contentView.bounds.origin
      guard abs(at.x - lastSet.x) < 1, abs(at.y - lastSet.y) < 1 else { return stop() }
      let u = min(1, max(0, (link.targetTimestamp - run.start) / run.duration))
      let k = CGFloat(WorkspaceOverviewSheet.ease(u, run.curve))
      set(CGPoint(x: run.from.x + (run.to.x - run.from.x) * k, y: run.from.y + (run.to.y - run.from.y) * k))
      if u >= 1 { stop() }
    }

    func stop() {
      link?.invalidate()
      link = nil
      run = nil
    }
  }

  /// The search field's delegate: ← / → to `horizontal` first (true: it took the key), everything else to the field's
  /// own (`NavigableField`).
  @MainActor
  final class FieldKeys: NSObject, NSTextFieldDelegate {
    private let inner: NavigableField
    private let horizontal: (Bool) -> Bool

    init(inner: NavigableField, horizontal: @escaping (Bool) -> Bool) {
      self.inner = inner
      self.horizontal = horizontal
      super.init()
    }

    func controlTextDidChange(_ obj: Notification) { inner.controlTextDidChange(obj) }
    func controlTextDidEndEditing(_ obj: Notification) { inner.controlTextDidEndEditing(obj) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
      if selector == #selector(NSResponder.moveLeft(_:)) || selector == #selector(NSResponder.moveRight(_:)),
         horizontal(selector == #selector(NSResponder.moveRight(_:))) {
        NSCursor.setHiddenUntilMouseMoves(true)
        return true
      }
      return inner.control(control, textView: textView, doCommandBy: selector)
    }
  }

  // MARK: Archived

  /// "Archived n" (`.standard(color: primary 6 % / 8 %, hoveredColor: 10 % / 14 %, radius: 10)`): the tray, "Archived",
  /// the count in secondary, 6 pt apart, 13 pt medium, 10 × 8 pt in.
  final class ArchivedButton: StandardButton {
    weak var app: AppState?
    var count = 0 { didSet { if count != oldValue { countLabel.stringValue = "\(count)"; needsLayout = true } } }
    private let glyph = WorkspaceOverviewSheet.still()
    private let label = Label(labelWithString: "Archived")
    private let countLabel = Label(labelWithString: "0")

    override init(frame: NSRect) {
      super.init(frame: frame)
      radius = 10
      content.layer?.addSublayer(glyph)
      DewType.track(label, 13, weight: .medium)
      label.textColor = .labelColor
      DewType.track(countLabel, 13, weight: .medium)
      countLabel.textColor = .secondaryLabelColor
      for l in [label, countLabel] { l.isSelectable = false; content.addSubview(l) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    private var glyphSize: CGSize {
      SymbolImages.image("tray.full", pointSize: 13, weight: .medium, color: .labelColor, appearance: effectiveAppearance,
                        scale: window?.backingScaleFactor ?? 2)?.size ?? CGSize(width: 16, height: 13)
    }

    override var fittingSize: NSSize {
      let a = label.intrinsicContentSize, c = countLabel.intrinsicContentSize
      let height = max(glyphSize.height, a.height, c.height)
      return NSSize(width: 10 + glyphSize.width + 6 + (a.width - 4) + 6 + (c.width - 4) + 10, height: 8 + ceil(height) + 8)
    }

    override func layout() {
      let dark = ColorMath.isDark(effectiveAppearance)
      color = NSColor.labelColor.opacity(dark ? 0.08 : 0.06)
      hoveredColor = NSColor.labelColor.opacity(dark ? 0.14 : 0.1)
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let midY = bounds.height / 2
      let w = WorkspaceOverviewSheet.place(glyph, symbol: "tray.full", pointSize: 13, weight: .medium, color: .labelColor, x: 10, midY: midY,
                                          appearance: appearance, scale: scale)
      let x = 10 + w + 6
      WorkspaceOverviewSheet.place(label, x: x, midY: midY)
      WorkspaceOverviewSheet.place(countLabel, x: x + label.intrinsicContentSize.width - 4 + 6, midY: midY)
    }
  }

  // MARK: The floating page

  /// The page being dragged (`WorkspaceOverviewDragPreview`): the move arrows (secondary; over a card that takes it, the
  /// accent's arrow in a circle), 12 pt semibold, 8 pt, its title (13 pt, one line), "+n" subpages (11 pt semibold on an
  /// accent capsule, 16 pt), 10 pt in, 32 pt, at most 220 wide; the theme's background r10, a 0.5 pt edge (primary 10 % /
  /// 16 % dark), a shadow (black 16 % / 40 %, 8 pt, 3 pt down). Takes no clicks.
  final class DragPreview: Base {
    private let app: AppState
    private let shape = StillShapeLayer()
    private let glyph = WorkspaceOverviewSheet.still()
    private let title = Label(labelWithString: "")
    private let badge = StillLayer()
    private let badgeLabel = Label(labelWithString: "")
    private var dragging: WorkspaceOverviewState.Dragging?
    private var targeted = false
    /// The theme as the sheet last read it.
    var colors = PaletteColors() {
      didSet { if colors != oldValue { needsLayout = true } }
    }

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      for l in [shape, badge] as [CALayer] {
        l.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
      }
      shape.lineWidth = 0.5
      layer?.addSublayer(shape)
      layer?.addSublayer(glyph)
      layer?.addSublayer(badge)
      DewType.track(title, 13)
      title.textColor = .labelColor
      title.lineBreakMode = .byTruncatingTail
      DewType.track(badgeLabel, 11, weight: .semibold)
      for l in [title, badgeLabel] { l.isSelectable = false; addSubview(l) }
      ViewAnchors.tag(self, "workspaceOverview.dragPreview")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ dragging: WorkspaceOverviewState.Dragging?, targeted: Bool) {
      guard dragging != self.dragging || targeted != self.targeted else { return }
      self.dragging = dragging
      self.targeted = targeted
      title.stringValue = dragging?.title ?? ""
      let subpages = dragging?.subpages ?? 0
      badgeLabel.stringValue = "+\(subpages)"
      badgeLabel.isHidden = subpages == 0
      badge.isHidden = subpages == 0
      badgeLabel.setAccessibilityLabel("and \(subpages) \("subpage".pluralize(count: subpages))")
      needsLayout = true
    }

    private var symbolName: String { targeted ? "arrow.right.circle.fill" : "arrow.up.and.down.and.arrow.left.and.right" }
    private var glyphWidth: CGFloat {
      SymbolImages.image(symbolName, pointSize: 12, weight: .semibold, color: .secondaryLabelColor, appearance: effectiveAppearance,
                        scale: window?.backingScaleFactor ?? 2)?.size.width ?? 12
    }
    private var badgeWidth: CGFloat { badge.isHidden ? 0 : 5 + (badgeLabel.intrinsicContentSize.width - 4) + 5 }

    /// `.frame(maxWidth: 220, alignment: .leading).fixedSize()`: its ideal width, at most 220.
    var size: CGSize {
      let ideal = 10 + glyphWidth + 8 + (title.intrinsicContentSize.width - 4) + (badge.isHidden ? 0 : 8 + badgeWidth) + 10
      return CGSize(width: min(220, ceil(ideal)), height: 32)
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let dark = ColorMath.isDark(appearance)
      let accent = colors.accent
      let path = Shapes.continuous(bounds, radius: Metrics.tabRowCornerRadius)
      // `shape.fill(theme.background)`: the layer's own background in Core Animation's continuous corner (Shapes.fill);
      // its `strokeBorder` (0.5 pt) stays on the path.
      Shapes.fill(shape, bounds, radius: Metrics.tabRowCornerRadius)
      shape.backgroundColor = colors.background.cgColor(in: appearance)
      shape.path = Shapes.continuous(bounds.insetBy(dx: 0.25, dy: 0.25), radius: Metrics.tabRowCornerRadius - 0.25)
      shape.fillColor = nil
      shape.strokeColor = NSColor.labelColor.opacity(dark ? 0.16 : 0.1).cgColor(in: appearance)
      layer?.shadowPath = path
      layer?.shadowColor = NSColor.black.cgColor
      layer?.shadowOpacity = dark ? 0.4 : 0.16
      layer?.shadowRadius = 8
      layer?.shadowOffset = Shadow.offset(down: 3, for: layer)
      let midY = bounds.height / 2
      let gw = WorkspaceOverviewSheet.place(glyph, symbol: symbolName, pointSize: 12, weight: .semibold,
                                           color: targeted ? accent : .secondaryLabelColor, x: 10, midY: midY, appearance: appearance, scale: scale)
      let x = 10 + gw + 8
      let right = bounds.width - 10 - (badge.isHidden ? 0 : 8 + badgeWidth)
      WorkspaceOverviewSheet.place(title, x: x, midY: midY, maxWidth: max(0, right - x))
      if !badge.isHidden {
        let bx = title.frame.maxX - 2 + 8
        let rect = CGRect(x: bx, y: midY - 8, width: badgeWidth, height: 16)
        Shapes.fill(badge, rect, radius: 8)  // `Capsule().fill(theme.accent)`
        badge.backgroundColor = accent.cgColor(in: appearance)
        badgeLabel.textColor = NSColor.white.readable(on: accent, minimum: Contrast.icon)
        WorkspaceOverviewSheet.place(badgeLabel, x: bx + 5, midY: midY)
      }
    }
  }
}

// MARK: - A card

extension WorkspaceOverviewSheet {
  /// A workspace's card: its header over its pages; raised under the pointer, else as the keys' card, else as this
  /// window's workspace's; the drop look while a page is dragged. The whole card is a button: a click anywhere on it
  /// (its name and its rows are buttons of their own, going to the same place) goes to its workspace as it was left,
  /// with the pointing hand while no page is dragged. Its pages are made as they scroll into its list.
  ///
  /// What it draws depends on where it is (`WorkspaceOverviewCardSlot`): far from the view, only its frame (a page can
  /// still be dropped on it, the keys and VoiceOver still find it), with no rows built; wanted (in view at the opening,
  /// or about to be: the state's `near`), its name and page count; once its turn comes (`on`), its pages too, kept
  /// until the sheet closes. Off its place while the opening's fan slides it out (`applyFan`), and its pages glide in
  /// the first time it draws them (`glide`).
  final class CardView: Base {
    let workspace: Workspace
    private let app: AppState
    private let state: WorkspaceOverviewState
    /// Called as a row starts a drag (the sheet's frames, read fresh).
    var beganDrag: (() -> Void)?
    /// The strip shows the card as it opens (`WorkspaceOverview.stripOpening`, from the sheet).
    var inViewAtOpening: Bool {
      didSet { if inViewAtOpening != oldValue { lookMayHaveChanged() } }
    }
    /// The card's flags in the state (`WorkspaceOverviewState.DrawFlag`): `near`, `on`, `raised`, `pointed`, and its
    /// place and depth in the opening's fan (`fanOffset`, `fanDepth`).
    private let flag: WorkspaceOverviewState.DrawFlag
    /// What the slot shows (`WorkspaceOverviewCardSlot.content`).
    enum Look: Equatable {
      /// Its frame alone, as tall as a card.
      case frame
      /// Its name and page count (`WorkspaceOverview.header`), or a search's card without its rows.
      case header
      /// Its card with its pages (`drawsRows`).
      case pages
    }
    private(set) var look: Look = .frame
    private var lookObservation: StateObservation?
    private var fanObservation: StateObservation?
    /// Its pages' glide (`WorkspaceOverviewCardView.glides` / `glided`): decided the first time its own card shows its
    /// list (rows first drawn without it stay shown later), and when it began, while rows made since may still join it.
    private var glided = false
    private var glideStart: CFTimeInterval?
    /// The rows that glide: the first `WorkspaceOverviewCardView.keptRows`, the ones a card keeps built at rest (the
    /// rest are lazy and come in as they are).
    private static let glidedRows = 20
    /// Its pages are drawn (`WorkspaceOverviewCardView.drawsRows`).
    private var drawsRows: Bool { look == .pages }
    // What a card shows past its frame, made the first time it shows more than its frame (`buildBody`), and its page list
    // the first time it draws its pages (`buildList`): a card the strip opens far from is its bare frame (`Color.clear`),
    // and making every card's header, list and drop look as the sheet opened was most of its first frame's work.
    private var built = false
    private var listBuilt = false
    /// The placeholder (an incognito card's, an empty one's) and the drop look (the outline and "Drop pages here"): made the
    /// first time they show.
    private var placeholderBuilt = false
    private var dropLookBuilt = false
    private lazy var clip = Surface()
    private lazy var lift = StillLayer()
    private lazy var emboss = Emboss()
    private lazy var header = Header(app: app, state: state, workspace: workspace)
    private lazy var list = ListScroll()
    private lazy var listContent = Surface()
    /// A card's page rows during a search, the gaps between them included (`WorkspaceOverviewRowsHover`): whether the
    /// pointer is on them decides whether a page the pointer highlighted holds (`state.hoverRows`). One hover for the
    /// card's rows, not one a row; a click in the gaps goes on to `listContent` (its workspace, as the room under the rows).
    private lazy var rowsHover = RowsHover()
    private lazy var placeholder = Placeholder()
    private lazy var overlay = PassThrough()
    private lazy var stroke = StillShapeLayer()
    private lazy var dropOutline = DropOutline()
    private lazy var footer = PassThrough()
    private lazy var footerPill = StillLayer()
    private lazy var footerLit = StillLayer()
    private lazy var footerLabel = Label(labelWithString: "Drop pages here")
    private var observation: StateObservation?
    private var raiseObservation: StateObservation?
    private var tracking: NSTrackingArea?
    /// The theme and the window's corners as the sheet last read them; its rows get the colors.
    var theme = Theme() {
      didSet {
        guard theme != oldValue else { return }
        for view in rowViews.values { view.colors = theme.colors }
        needsLayout = true
      }
    }
    /// It's the raised card (the one pointed at, else the keys', else this window's own: `DrawFlag.raised`), and the
    /// pointer is on it (`DrawFlag.pointed`), as `raiseObservation` last read them.
    private var raised = false
    private var pointed = false
    /// The next layout runs the raise's change on easeOut 0.15 (`.animationWrapper(_, value: raised)`).
    private var raiseMotion = false
    private var wasRaised: Bool?
    /// The emboss stays on while it fades out after the card stepped back.
    private var embossFading = false
    private var searching = false
    private var found: WorkspaceOverview.Card?
    /// What its observation read last.
    private var lastRead: (model: WorkspaceOverview.Card?, verdict: WorkspaceOverview.DropVerdict?, isTarget: Bool, elsewhere: Bool, profile: String?)?
    private(set) var model: WorkspaceOverview.Card?
    private var verdict: WorkspaceOverview.DropVerdict?
    private var isTarget = false
    /// The next layout runs the drop look's change on easeOut 0.15 (`.animationWrapper(_, value: verdict)`).
    private var verdictMotion = false
    private var rows: [WorkspaceOverview.Row] = []
    private var rowFrames: [CGRect] = []
    /// Under a search: the keys' page on this card, scrolled to the list's middle as it changes (`ScrollViewReader`'s
    /// `.onChange(of: state.highlightedPage, initial: true)` → `scrollTo(page, anchor: .center)`).
    private var keyedPage: StateObservation?
    private var rowViews: [String: RowBase] = [:]

    init(app: AppState, state: WorkspaceOverviewState, workspace: Workspace, inViewAtOpening: Bool) {
      self.app = app
      self.state = state
      self.workspace = workspace
      self.inViewAtOpening = inViewAtOpening
      flag = state.drawFlag(workspace.id)
      super.init(frame: .zero)
      wantsLayer = true
      // `.dewPointerStyle(state.dragging == nil ? .link : nil)`.
      Pointer.button(self) { [weak state] in state?.dragging == nil }
      setAccessibilityElement(true)
      setAccessibilityRole(.group)
      ViewAnchors.tag(self, "workspaceOverview.card.\(workspace.id.uuidString)")
      // The raised card and the one under the pointer: this card's own flags, set on the cards whose look changes only
      // (`WorkspaceOverviewState.syncRaised`), so the pointer crossing the strip re-reads two cards, not every card.
      raiseObservation = StateObservation(value: { [weak flag] () -> RaiseRead in
        RaiseRead(raised: flag?.raised ?? false, pointed: flag?.pointed ?? false)
      }, changed: { [weak self] _ in self?.applyRaise() })
      applyRaise()
      // Its place and depth in the opening's fan (`WorkspaceOverviewFanPlace`, `WorkspaceOverviewFanDepth`): only this
      // observation reads them, so the slide moves the card's layer and makes nothing of the card again.
      fanObservation = StateObservation(value: { [weak flag] in
        FanRead(offset: flag?.fanOffset ?? 0, depth: flag?.fanDepth ?? 0)
      }, changed: { [weak self] motion in self?.applyFan(motion) })
      applyFan(nil)
      look = currentLook()
      lookObservation = StateObservation(value: { [weak self] in self?.currentLook() ?? .frame }, changed: { [weak self] _ in
        self?.lookMayHaveChanged()
      })
      observe()
      // A Text size change: its rows placed again at their new heights and each drawn again (their words are set in
      // their layout).
      DewType.observe(self) { [weak self] in
        guard let self else { return }
        for view in self.rowViews.values { view.needsLayout = true }
        self.needsLayout = true
      }
    }

    private struct RaiseRead: Equatable {
      var raised: Bool
      var pointed: Bool
    }

    private struct FanRead: Equatable {
      var offset: CGFloat
      var depth: Double
    }

    /// The fan: the card's layer is moved along the strip by its fan offset, on the transaction it changed in (the
    /// fan's curve, `WorkspaceOverviewState.slideOut`; none as the fan is cut short, which stops it where it lands),
    /// and drawn over or under the other cards by its depth (this window's card over the rest, a nearer card over a
    /// farther one). Its frame stays on its place, so clicks and `cardFrames` are where the card lands.
    private func applyFan(_ motion: Animation?) {
      guard let layer else { return }
      // Not gated: the slide is at the app's length already, and the fan runs only with animations on (`isOn`).
      LayerMotion.set(layer, "transform.translation.x", to: flag.fanOffset, animation: motion, gated: false)
      layer.zPosition = CGFloat(flag.fanDepth)
    }

    /// Its fill, the emboss and lift, the header, the placeholder, the edge and the drop look: made as the card first shows
    /// more than its frame (its list waits for its pages, `buildList`).
    private func buildBody() {
      guard !built else { return }
      built = true
      emboss.shadow.zPosition = -1
      emboss.shadow.opacity = 0
      emboss.light.opacity = 0
      layer?.addSublayer(emboss.shadow)
      clip.wantsLayer = true
      clip.layer?.masksToBounds = true
      clip.layer?.cornerCurve = .continuous
      lift.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "backgroundColor": NSNull(), "opacity": NSNull()]
      lift.opacity = 0
      clip.layer?.addSublayer(lift)
      addSubview(clip)
      emboss.light.zPosition = 10
      layer?.addSublayer(emboss.light)
      header.pointed = pointed
      clip.addSubview(header)
      // A click on the card's room (under and between the rows, the placeholder, the edges): its workspace.
      clip.onClick = { [weak state, weak workspace] in if let workspace { state?.open(workspace) } }
      // Over the pages: the edge or the drop outline, and "Drop pages here" (`buildDropLook`).
      overlay.wantsLayer = true
      stroke.fillColor = nil
      stroke.lineWidth = 0.5
      stroke.actions = ["path": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
      overlay.layer?.addSublayer(stroke)
      clip.addSubview(overlay)
    }

    /// Its placeholder, under the edge: made as the card first has one to show.
    private func buildPlaceholder() {
      guard !placeholderBuilt else { return }
      buildBody()
      placeholderBuilt = true
      placeholder.isHidden = true
      clip.addSubview(placeholder, positioned: .below, relativeTo: overlay)
    }

    /// The drop outline and "Drop pages here", clear: made as a page dragged first may go to the card (each then eases in).
    private func buildDropLook() {
      guard !dropLookBuilt else { return }
      dropLookBuilt = true
      dropOutline.layer.opacity = 0
      overlay.layer?.addSublayer(dropOutline.layer)
      footer.wantsLayer = true
      footer.layer?.opacity = 0
      footer.alphaValue = 0
      for l in [footerPill, footerLit] {
        l.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "bounds": NSNull(), "position": NSNull()]
        footer.layer?.addSublayer(l)
      }
      DewType.track(footerLabel, 12, weight: .medium)
      footerLabel.isSelectable = false
      footer.addSubview(footerLabel)
      overlay.addSubview(footer)
    }

    /// Its page list (a scroll view), under the placeholder and the edge: made as the card first draws its pages.
    private func buildList() {
      guard !listBuilt else { return }
      buildBody()
      listBuilt = true
      list.wantsLayer = true
      list.drawsBackground = false
      list.hasVerticalScroller = false
      list.hasHorizontalScroller = false
      list.automaticallyAdjustsContentInsets = false
      list.verticalScrollElasticity = .automatic
      list.horizontalScrollElasticity = .none
      list.documentView = listContent
      list.onScroll = { [weak self] in self?.materialize() }
      listContent.onClick = { [weak state, weak workspace] in if let workspace { state?.open(workspace) } }
      rowsHover.changed = { [weak self] on in
        guard let self, self.searching else { return }
        self.state.hoverRows(self.workspace.id, on)
      }
      listContent.addSubview(rowsHover)
      list.isHidden = true
      clip.addSubview(list, positioned: .below, relativeTo: placeholderBuilt ? placeholder : overlay)
    }

    private func applyRaise() {
      raised = flag.raised
      pointed = flag.pointed
      if built { header.pointed = pointed }
      needsLayout = true
      Pointer.refresh(self)
    }

    /// `WorkspaceOverviewCardSlot.content`: a search's card, its rows once it's on; else its own card once it's on, its
    /// name and count while it's wanted or in view at the opening, else its frame.
    private func currentLook() -> Look {
      if searching { return flag.on ? .pages : .header }
      if flag.on { return .pages }
      return flag.near || inViewAtOpening ? .header : .frame
    }

    /// What it shows changed (the state turned it on or wanted it, a search, the opening): the card is read again.
    private func lookMayHaveChanged() {
      let next = currentLook()
      guard next != look else { return }
      look = next
      observe()
    }

    override func accessibilityPerformPress() -> Bool {
      state.open(workspace)
      return true
    }

    // `.onContinuousHover`: every move, not only its entry (a hover held back while the pointer rested counts once it
    // moves on the card).
    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — raises the card under the pointer
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — raises the card under the pointer (not a frame alone: `Color.clear` has no hover)
    override func mouseEntered(with event: NSEvent) { if look != .frame { state.hover(workspace.id, true) } }
    // Pointer action: none — raises the card under the pointer
    override func mouseMoved(with event: NSEvent) { if look != .frame { state.hover(workspace.id, true) } }
    // Pointer action: none — raises the card under the pointer
    override func mouseExited(with event: NSEvent) { state.hover(workspace.id, false) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// A search's card for it (nil: its own card), from the sheet.
    func setSearch(searching: Bool, found: WorkspaceOverview.Card?) {
      // No search before or now (each card as the sheet opens, and every card again at each update): nothing it reads
      // changed, and observed afresh it built its card a second time.
      guard searching || self.searching else { return }
      self.searching = searching
      self.found = found
      look = currentLook()
      // What's read changes with the search: observed afresh.
      observe()
      keyedPage?.cancel()
      keyedPage = nil
      if searching {
        let id = workspace.id
        keyedPage = StateObservation(value: { [weak state] in state?.highlight == id ? state?.highlightedPage : nil },
                                    changed: { [weak self] _ in self?.scrollToKeyedPage() })
        RunLoop.main.perform { [weak self] in MainActor.assumeIsolated { self?.scrollToKeyedPage() } }
      }
    }

    /// The keys' page in the middle of the list (within its ends), at once; not a row the pointer picked
    /// (`highlightByPointer`): it's under the pointer already.
    private func scrollToKeyedPage() {
      guard searching, state.highlight == workspace.id, let page = state.highlightedPage, !state.highlightByPointer else { return }
      layoutSubtreeIfNeeded()
      guard listBuilt, let i = rows.firstIndex(where: { $0.id == page.uuidString }), rowFrames.indices.contains(i) else { return }
      let clip = list.contentView.bounds.height
      let maxY = max(0, listContent.frame.height - clip)
      let y = min(max(0, rowFrames[i].midY - clip / 2), maxY)
      guard abs(list.contentView.bounds.minY - y) > 0.25 else { return }
      list.contentView.scroll(to: CGPoint(x: 0, y: y))
      list.reflectScrolledClipView(list.contentView)
      materialize()
    }

    private func observe() {
      observation?.cancel()
      observation = StateObservation(read: { [weak self] in self?.readCard() }, changed: { [weak self] _ in self?.apply() })
      apply()
    }

    /// The card (its own, or the search's; its header alone while it doesn't draw its pages; nothing for its frame alone),
    /// the drop verdict, and what the header shows, under observation. Only a card that draws its pages builds its rows.
    private func readCard() {
      let ws = workspace
      let model: WorkspaceOverview.Card?
      switch look {
      case .pages:
        model = searching ? found : WorkspaceOverview.card(for: ws, current: state.current)
      case .header:
        model = searching ? found : WorkspaceOverview.header(for: ws, current: state.current)
      case .frame:
        // `Color.clear` with its accessibility label: the name and how many pages.
        model = nil
        lastRead = (nil, state.verdict(for: ws), false, false, nil)
        _ = ws.displayTitle
        frameCount = ws.tabs.filter { WorkspaceOverview.lists($0) }.count
        return
      }
      let library = app.library
      let profile: String? = !ws.isPrivate && ws.profileID != nil && library.profiles.count > 1 ? library.profile(of: ws).name : nil
      lastRead = (model, state.verdict(for: ws), state.dropTarget == ws.id, app.isShownInAnotherWindow(ws), profile)
      _ = ws.primaryTab
      _ = ws.secondaryTab
      _ = ws.displayTitle
      _ = ws.workspaceIcon
      _ = WorkspaceIconImage.loadedImage(ws.workspaceIcon)
    }

    /// How many pages its frame alone says it has (`look == .frame`).
    private var frameCount = 0

    private func apply() {
      // A card evaluated again (`WorkspaceOverviewCardView.bodies`, for the speed test).
      WorkspaceOverviewCardView.bodies += 1
      guard let read = lastRead else { return }
      if read.verdict != verdict { verdictMotion = true }
      verdict = read.verdict
      isTarget = read.isTarget
      guard look != .frame else {
        model = nil
        rows = []
        showPages()
        setAccessibilityLabel("\(workspace.displayTitle), \(frameCount) \("page".pluralize(count: frameCount))")
        needsLayout = true
        return
      }
      guard let model = read.model else { return }
      self.model = model
      buildBody()
      header.show(model, elsewhere: read.elsewhere, profile: read.profile)
      rows = model.hidesPages ? [] : model.rows
      if model.hidesPages || model.rows.isEmpty { buildPlaceholder() }
      if model.hidesPages {
        placeholder.show(title: "\(model.pageCount) incognito \("page".pluralize(count: model.pageCount))", text: "Open this workspace to see its pages",
                         symbol: .incognito)
      } else if model.rows.isEmpty {
        placeholder.show(title: "No pages yet", text: nil, symbol: nil)
      }
      showPages()
      var parts = [workspace.displayTitle, "\(model.pageCount) \("page".pluralize(count: model.pageCount))"]
      if model.isCurrent { parts.append("current workspace") }
      if workspace.isPrivate { parts.append("incognito") }
      if read.elsewhere { parts.append("in another window") }
      setAccessibilityLabel(parts.joined(separator: ", "))
      needsLayout = true
    }

    /// Its list or the placeholder, from the card `apply` last took; neither while it doesn't draw its pages, only the
    /// room; nothing but its frame for the frame alone (`Color.clear`). Reads no state (`look` is set by its observation).
    private func showPages() {
      // Its frame alone: no fill, edge, name or pages (nothing made yet for a card that has only been its frame).
      guard built else {
        needsLayout = true
        return
      }
      clip.isHidden = look == .frame
      guard let model, look != .frame else {
        if placeholderBuilt { placeholder.isHidden = true }
        if listBuilt { list.isHidden = true }
        needsLayout = true
        return
      }
      let draws = drawsRows
      let showsPlaceholder = draws && (model.hidesPages || model.rows.isEmpty)
      if showsPlaceholder { buildPlaceholder() }
      if placeholderBuilt { placeholder.isHidden = !showsPlaceholder }
      let showsList = draws && !showsPlaceholder
      if showsList { buildList() }
      if listBuilt { list.isHidden = !showsList }
      // The rows' `.onAppear`: the first time its own card shows them, they glide in from the top down when
      // `glidesRows` says so (not this window's card, not while the strip moves under a still pointer, only with motion
      // on); else they're simply there, and stay so. A search's card never glides.
      if showsList, !searching, !glided {
        glided = true
        if state.glidesRows(workspace.id) {
          state.rowGlides += 1
          glideStart = CACurrentMediaTime()
        }
      }
      // `.onChange(of: drawsRows, initial: true)`: its pages (or its placeholder) are drawn this showing.
      if draws { state.rowsShown.insert(workspace.id) }
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let dark = ColorMath.isDark(appearance)
      let colors = theme.colors
      let radius = ShellGeometry.cardCornerRadius(windowCornerRadius: theme.windowCornerRadius)
      // One card is raised: the one under the pointer, else the keys' card, else the window's own (the last one pointed
      // at or keyed to wins). A card that's its frame alone draws nothing.
      let raised = self.raised && look != .frame
      if let wasRaised, wasRaised != raised {
        raiseMotion = true
        if !raised { fadeEmbossOut() }
      }
      wasRaised = raised
      let allowed = verdict == .allowed
      // A page is being dragged that this card can't take (and isn't from here): it steps back.
      let refuses = verdict != nil && verdict != .allowed && verdict != .sameWorkspace
      let motion: Animation? = verdictMotion || raiseMotion ? AnimationPolicy.app(.easeOut(duration: 0.15)) : nil
      verdictMotion = false
      raiseMotion = false
      // Its frame alone, never more yet: nothing drawn, only its opacity kept as a drawn card's.
      guard built else { return finishLayout(refuses: refuses, motion: motion) }
      // The fill: whole for the raised card (a shade up in the dark), the others a step back.
      clip.frame = bounds
      clip.layer?.cornerRadius = radius
      if let clipLayer = clip.layer {
        LayerMotion.replace(clipLayer, "backgroundColor", to: colors.background.opacity(raised ? 1 : (dark ? 0.55 : 0.6)).cgColor(in: appearance),
                                animation: motion)
      }
      lift.frame = clip.bounds
      lift.isHidden = !dark
      lift.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
      LayerMotion.set(lift, "opacity", to: raised ? 1 : 0, animation: motion)
      // The lift under it, and the rows' emboss around it.
      layer?.shadowPath = Shapes.continuous(bounds, radius: radius)
      layer?.shadowColor = NSColor.black.cgColor
      if let l = layer { LayerMotion.set(l, "shadowOpacity", to: raised ? (dark ? 0.35 : 0.1) : 0, animation: motion) }
      layer?.shadowRadius = 7
      layer?.shadowOffset = Shadow.offset(down: 3, for: layer)
      let embossOn = raised || embossFading
      emboss.update(rect: bounds, cornerRadius: radius, dark: dark, isOn: embossOn)
      if embossOn {
        LayerMotion.set(emboss.shadow, "opacity", to: raised && !allowed ? 1 : 0, animation: motion)
        LayerMotion.set(emboss.light, "opacity", to: raised && !allowed ? 1 : 0, animation: motion)
      }
      // The header over the pages (or the placeholder).
      let hh = header.height
      header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: hh)
      let rest = CGRect(x: 0, y: hh, width: bounds.width, height: max(0, bounds.height - hh))
      if listBuilt {
        list.frame = rest
        list.tile()
      }
      if placeholderBuilt { placeholder.frame = rest }
      layoutRows()
      // The edge (not on the raised card), or where a dragged page may go; "Drop pages here" at the bottom.
      overlay.frame = clip.bounds
      stroke.frame = overlay.bounds
      stroke.path = Shapes.continuous(overlay.bounds.insetBy(dx: 0.25, dy: 0.25), radius: max(0, radius - 0.25))
      stroke.strokeColor = NSColor.secondaryLabelColor.opacity(0.14).cgColor(in: appearance)
      LayerMotion.set(stroke, "opacity", to: !allowed && !raised ? 1 : 0, animation: motion)
      if allowed { buildDropLook() }
      guard dropLookBuilt else { return finishLayout(refuses: refuses, motion: motion) }
      dropOutline.update(overlay.bounds, in: overlay.bounds, color: colors.accent, lit: isTarget, cornerRadius: radius, appearance: appearance)
      LayerMotion.set(dropOutline.layer, "opacity", to: allowed ? 1 : 0, animation: motion)
      footer.frame = CGRect(x: 10, y: bounds.height - 10 - 36, width: max(0, bounds.width - 20), height: 36)
      Shapes.fill(footerPill, footer.bounds, radius: Metrics.tabRowCornerRadius)
      footerPill.backgroundColor = colors.background.cgColor(in: appearance)
      Shapes.fill(footerLit, footer.bounds, radius: Metrics.tabRowCornerRadius)
      footerLit.backgroundColor = colors.accent.opacity(isTarget ? 0.12 : 0).cgColor(in: appearance)
      footerLabel.textColor = colors.accent.highlighted(.mild)
      let fs = footerLabel.intrinsicContentSize
      footerLabel.frame = CGRect(x: (footer.bounds.width - fs.width) / 2, y: (36 - fs.height) / 2, width: fs.width, height: fs.height)
      if let l = footer.layer { LayerMotion.set(l, "opacity", to: allowed ? 1 : 0, animation: motion) }
      footer.alphaValue = allowed ? 1 : 0
      finishLayout(refuses: refuses, motion: motion)
    }

    /// A card that can't take the page dragged steps back (no fade in the fan: a card coming out half see-through would
    /// show the names of the cards under it).
    private func finishLayout(refuses: Bool, motion: Animation?) {
      let opacity: CGFloat = refuses ? 0.45 : 1
      if let l = layer { LayerMotion.set(l, "opacity", to: opacity, animation: motion) }
      alphaValue = opacity
    }

    /// The emboss fades with the rest as the card steps back, then goes (no blur layer left on a card at rest).
    private func fadeEmbossOut() {
      embossFading = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
        guard let self, self.embossFading else { return }
        self.embossFading = false
        self.needsLayout = true
      }
    }

    // MARK: Its pages

    private static func height(of row: WorkspaceOverview.Row) -> CGFloat {
      switch row.kind {
      // Grown with Text size as the body line does (`DewType.height`).
      case .page: return DewType.height(32)
      case .folder: return 4 + DewType.height(30)
      case .divider, .label: return 4 + DewType.height(24)
      }
    }

    /// The rows' places (8 pt in, 2 apart, 10 pt under the last), and the rows in sight made.
    private func layoutRows() {
      guard listBuilt else { return }
      let width = list.bounds.width
      var y: CGFloat = 0
      rowFrames = rows.map { (row) -> CGRect in
        let h = Self.height(of: row)
        defer { y += h + 2 }
        return CGRect(x: 8, y: y, width: max(0, width - 16), height: h)
      }
      let total = (rows.isEmpty ? 0 : y - 2) + 10
      let clipHeight = list.contentView.bounds.height
      listContent.frame = CGRect(x: 0, y: 0, width: width, height: max(total, clipHeight))
      // The rows' own block (the modifier sits inside the list's 8 pt sides and 10 pt foot).
      rowsHover.frame = rows.isEmpty ? .zero : CGRect(x: 8, y: 0, width: max(0, width - 16), height: y - 2)
      let maxY = max(0, listContent.frame.height - clipHeight)
      if list.contentView.bounds.minY > maxY {
        list.contentView.scroll(to: CGPoint(x: 0, y: maxY))
        list.reflectScrolledClipView(list.contentView)
      }
      list.fade.update(list)
      materialize()
    }

    /// Makes the rows in sight (and 64 pt around), lets the others go.
    private func materialize() {
      guard listBuilt, !list.isHidden else {
        for view in rowViews.values { view.removeFromSuperview() }
        rowViews = [:]
        return
      }
      let visible = list.contentView.bounds.insetBy(dx: 0, dy: -64)
      var keep = Set<String>()
      for (i, row) in rows.enumerated() where i < rowFrames.count {
        let frame = rowFrames[i]
        guard frame.maxY >= visible.minY, frame.minY <= visible.maxY else { continue }
        keep.insert(row.id)
        let view = rowViews[row.id] ?? makeRow(row)
        view.colors = theme.colors
        rowViews[row.id] = view
        let added = view.superview !== listContent
        if added { listContent.addSubview(view) }
        view.show(row, workspace: workspace)
        if view.frame != frame { view.frame = frame }
        if added { glide(view, index: i) }
      }
      for (id, view) in Array(rowViews) where !keep.contains(id) {
        view.removeFromSuperview()
        rowViews[id] = nil
      }
    }

    /// A row's part in its card's glide (`WorkspaceOverviewRowGlide`): hidden and `glideRise` up until its turn,
    /// `glideRowDelay` after the row above it, then in place over `glideRowDuration` on easeOut, all at the app's length
    /// (`Motion`). A row made after the glide began (scrolled into sight) joins it where it is; one made after its turn
    /// is simply there.
    private func glide(_ view: NSView, index: Int) {
      guard let start = glideStart, index < Self.glidedRows else { return }
      // Its own layer (it's in the card's layer-backed list already; this makes sure it has one now).
      view.wantsLayer = true
      guard let layer = view.layer else { return }
      let delay = Motion.duration(WorkspaceOverviewFan.glideRowDelay) * Double(index)
      let duration = Motion.duration(WorkspaceOverviewFan.glideRowDuration)
      guard CACurrentMediaTime() < start + delay + duration else { return }
      let curve = Animation.easeOut(duration: duration)
      // From `glideRise` up (top-down here; a layer that isn't flipped counts up the other way).
      var rise = -WorkspaceOverviewFan.glideRise
      if let superlayer = layer.superlayer, !superlayer.contentsAreFlipped() { rise = -rise }
      guard let fade = curve.caAnimation(keyPath: "opacity", in: layer) as? CABasicAnimation,
            let move = curve.caAnimation(keyPath: "position", in: layer) as? CABasicAnimation else { return }
      fade.fromValue = -layer.opacity
      fade.toValue = Float(0)
      move.fromValue = NSValue(point: CGPoint(x: 0, y: rise))
      move.toValue = NSValue(point: .zero)
      for motion in [fade, move] {
        motion.isAdditive = true
        // `start` is media time: on the layer's clock (Slow motion slows the window's, `DeveloperSpeed`).
        motion.beginTime = layer.convertTime(start, from: nil) + delay  // motion: delay is at Motion.duration (above)
        motion.fillMode = .backwards
      }
      layer.add(fade, forKey: "dew.glide.opacity")
      layer.add(move, forKey: "dew.glide.position")
    }

    private func makeRow(_ row: WorkspaceOverview.Row) -> RowBase {
      switch row.kind {
      case .page(let tab):
        let view = PageRow(app: app, state: state, tab: tab)
        view.beganDrag = { [weak self] in self?.beganDrag?() }
        return view
      case .folder: return FolderRow(app: app, state: state)
      case .divider, .label: return LabelRow(app: app)
      }
    }
  }

  /// The strip: tells the sheet when it scrolls (which cards are wanted follows it: `stripScrolled`). Faded left and right only
  /// while more cards lie that way (the raised card's shadow room above and below stays whole).
  /// (A `CardStripScroll`: AppKit's responsive scrolling off, so the sideways gestures its cards' lists hand it move it.)
  final class StripScroll: CardStripScroll {
    var onScroll: (() -> Void)?
    let fade = EdgeFade(horizontal: true, leading: WorkspaceOverviewSheet.stripFadeLength, trailing: WorkspaceOverviewSheet.stripFadeLength)

    override func reflectScrolledClipView(_ clipView: NSClipView) {
      super.reflectScrolledClipView(clipView)
      fade.update(self)
      onScroll?()
    }

    override func layout() {
      super.layout()
      fade.update(self)
    }
  }

  /// The sheet's scrolling parts fade out at an edge while more lies past it (`WorkspaceOverviewEdgeFade`), as the
  /// sidebar's workspace grid does (`WorkspaceRowView.updateEdgeFades`): a gradient mask on the scroll view's layer,
  /// opaque to clear, not a color band (the sheet and the cards are glass). An edge with nothing past it doesn't fade;
  /// one with anything past it (more than half a point) fades its whole length. The mask changes only when an edge
  /// starts or stops fading or the scroll view's size changes: nothing per frame at rest, and a scroll between the ends
  /// sets nothing.
  @MainActor
  final class EdgeFade {
    let horizontal: Bool
    let leading: CGFloat
    let trailing: CGFloat
    private let mask = CAGradientLayer()
    private struct Shown: Equatable {
      var before: Bool
      var after: Bool
      var size: CGSize
      var down: Bool
    }
    private var shown: Shown?

    init(horizontal: Bool, leading: CGFloat, trailing: CGFloat) {
      self.horizontal = horizontal
      self.leading = leading
      self.trailing = trailing
      mask.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "colors": NSNull(), "locations": NSNull(),
                      "startPoint": NSNull(), "endPoint": NSNull()]
    }

    /// The fades for where `scroll` is now (`WorkspaceOverviewEdgeFade.insets`).
    func update(_ scroll: NSScrollView) {
      guard let layer = scroll.layer, let document = scroll.documentView else { return }
      let visible = scroll.contentView.bounds, content = document.frame
      let before: Bool, after: Bool
      if horizontal {
        before = visible.minX - content.minX > 0.5
        after = visible.width > 0 && content.maxX - visible.maxX > 0.5
      } else {
        before = visible.minY - content.minY > 0.5
        after = visible.height > 0 && content.maxY - visible.maxY > 0.5
      }
      // The layer's own y runs down when AppKit flipped it.
      let next = Shown(before: before, after: after, size: scroll.bounds.size, down: layer.isGeometryFlipped)
      guard next != shown else { return }
      shown = next
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      if before || after {
        let length = Double(max(1, horizontal ? next.size.width : next.size.height))
        let lead = before ? min(0.5, Double(leading) / length) : 0, trail = after ? min(0.5, Double(trailing) / length) : 0
        let opaque = NSColor.black.cgColor, clear = NSColor.clear.cgColor
        mask.frame = CGRect(origin: .zero, size: next.size)
        if horizontal {
          mask.startPoint = CGPoint(x: 0, y: 0.5)
          mask.endPoint = CGPoint(x: 1, y: 0.5)
        } else {
          mask.startPoint = CGPoint(x: 0.5, y: next.down ? 0 : 1)
          mask.endPoint = CGPoint(x: 0.5, y: next.down ? 1 : 0)
        }
        mask.colors = [before ? clear : opaque, opaque, opaque, after ? clear : opaque]
        mask.locations = [0, NSNumber(value: lead), NSNumber(value: 1 - trail), 1]
        if layer.mask !== mask { layer.mask = mask }
      } else if layer.mask != nil {
        layer.mask = nil
      }
      CATransaction.commit()
    }

    /// `WorkspaceOverviewEdgeFade.anchor`: the fraction an item `item` long is brought to so it sits `inset` from the
    /// leading edge (`toEnd` false) or the trailing edge of a viewport `viewport` long, clear of that edge's fade. Nil
    /// when it doesn't fit.
    static func anchor(item: CGFloat, viewport: CGFloat, inset: CGFloat, toEnd: Bool) -> CGFloat? {
      let room = viewport - item
      guard room > 1 else { return nil }
      let fraction = toEnd ? (viewport - inset - item) / room : inset / room
      return min(1, max(0, fraction))
    }
  }

  /// A card's list: tells the card when it scrolls (its rows are made as they come in), and hands a sideways swipe to
  /// the strip around it (`StripListScroll`).
  final class ListScroll: StripListScroll {
    var onScroll: (() -> Void)?
    /// Fades out at its bottom while more rows lie below, at its top once scrolled.
    let fade = EdgeFade(horizontal: false, leading: WorkspaceOverviewSheet.listFadeTop, trailing: WorkspaceOverviewSheet.listFadeBottom)

    override func reflectScrolledClipView(_ clipView: NSClipView) {
      super.reflectScrolledClipView(clipView)
      fade.update(self)
      onScroll?()
    }

    override func layout() {
      super.layout()
      fade.update(self)
    }
  }

  // MARK: The header

  /// A card's name as a button (`WorkspaceOverviewLabelButtonStyle`: 75 % while held, the pointing hand): the sidebar's
  /// workspace title (the hat, the name, its icon 5 pt after) over how many pages and the chips, 3 pt apart, 15 pt in,
  /// 12 above and 10 below. Its name at 100 % while the pointer is on its card. A click goes to the workspace.
  final class Header: Base {
    private let app: AppState
    private let state: WorkspaceOverviewState
    private let workspace: Workspace
    private let hat = WorkspaceOverviewSheet.still()
    private let name = Label(labelWithString: "")
    private let icon = WorkspaceOverviewSheet.still()
    private let count = Label(labelWithString: "")
    private var chips: [Chip] = []
    private var chipKeys: [String] = []
    private var model: WorkspaceOverview.Card?
    /// The workspace as `show` last read it (layout draws these, never the workspace).
    private var isPrivate = false
    private var displayTitle = ""
    private var workspaceIcon: WorkspaceIcon?
    private var glyph: SpecialWorkspaceGlyph?
    /// The pointer is on its card (`state.pointedCard`, from the card's observation).
    var pointed = false {
      didSet { if pointed != oldValue { needsLayout = true } }
    }
    private var pressed = false
    private var pointer: Pointer?

    init(app: AppState, state: WorkspaceOverviewState, workspace: Workspace) {
      self.app = app
      self.state = state
      self.workspace = workspace
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(hat)
      layer?.addSublayer(icon)
      name.lineBreakMode = .byTruncatingTail
      name.maximumNumberOfLines = 1
      DewType.track(count, 10, weight: .medium)
      count.textColor = NSColor.secondaryLabelColor.opacity(0.8)
      for l in [name, count] { l.isSelectable = false; l.wantsLayer = true; addSubview(l) }
      pointer = Pointer(on: self)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      ViewAnchors.tag(self, "workspaceOverview.header.\(workspace.id.uuidString)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 12 + the name's line (19) + 3 + the count's line (16 with chips) + 10.
    var height: CGFloat {
      let countLine = chips.isEmpty ? ceil(count.intrinsicContentSize.height) : 16
      return 12 + Self.nameLine + 3 + countLine + 10
    }

    /// The name's line: a point taller than the icon's 18 pt box. Measured against the reference capture (macOS 27, 2x,
    /// light and dark): at the box's 18 pt the name and its icon sat half a point high, the count and the rows a whole
    /// point.
    static let nameLine: CGFloat = Metrics.workspaceTitleIconSize + 1

    func show(_ model: WorkspaceOverview.Card, elsewhere: Bool, profile: String?) {
      self.model = model
      isPrivate = workspace.isPrivate
      displayTitle = workspace.displayTitle
      workspaceIcon = workspace.isPrivate && Workspace.isIncognitoIcon(workspace.icon) ? nil : workspace.workspaceIcon
      glyph = SpecialWorkspaceGlyph.glyph(for: workspace)
      count.stringValue = "\(model.pageCount) \("page".pluralize(count: model.pageCount))"
      var specs: [(title: String, symbol: String, tip: String?)] = []
      if let profile { specs.append((profile, "person.crop.circle", nil)) }
      if elsewhere { specs.append(("In another window", "macwindow.on.rectangle", "Opens in its window")) }
      let keys = specs.map { "\($0.symbol)|\($0.title)" }
      if keys != chipKeys {
        chipKeys = keys
        for chip in chips { chip.removeFromSuperview() }
        chips = specs.map { Chip(app: app, title: $0.title, symbol: $0.symbol, tip: $0.tip) }
        for chip in chips { addSubview(chip) }
      }
      setAccessibilityLabel("Open \(workspace.displayTitle)")
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      // One line opacity for every workspace, no dimmed or italic Quick one.
      let lineAlpha: CGFloat = 1
      let box = Metrics.workspaceTitleIconSize
      let midY = 12 + Self.nameLine / 2
      var x: CGFloat = 15
      // The hat and glasses first on an incognito workspace (14 pt, primary at 80 %), 5 pt before the name.
      hat.isHidden = !isPrivate
      if isPrivate, let drawn = WorkspaceOverviewSheet.dewSymbol(.incognito, height: 14, color: NSColor.labelColor.opacity(0.8),
                                                                    appearance: appearance, scale: scale) {
        hat.contents = drawn.image
        hat.contentsScale = scale
        hat.frame = Pixel.origin(CGRect(x: x, y: midY - drawn.size.height / 2, width: drawn.size.width, height: drawn.size.height), scale: scale)
        hat.opacity = Float(lineAlpha)
        x += drawn.size.width + 5
      }
      // The name (15 pt semibold, kerned 0.1, primary 90 %, 100 % while its card is pointed at).
      name.attributedStringValue = NSAttributedString(string: displayTitle, attributes: [
        .font: DewType.font(15, weight: .semibold),
        .kern: 0.1,
        .foregroundColor: NSColor.labelColor.opacity(pointed ? 1 : 0.9),
      ])
      name.alphaValue = lineAlpha
      // Its icon right after it, nothing behind (`SidebarIconView`: 14 pt, 18 pt box, images r4, glyphs up to 24 wide).
      let drawn = workspaceIcon.flatMap {
        WorkspaceIconImage.draw($0, glyph: glyph, color: nil, fontSize: 14, weight: .regular, box: box, imageCornerRadius: 4, maxGlyphWidth: box + 6,
                               appearance: appearance, scale: scale)
      }
      icon.isHidden = drawn == nil
      icon.contents = drawn?.image
      icon.contentsScale = scale
      icon.opacity = Float(lineAlpha)
      let iconRoom: CGFloat = drawn == nil ? 0 : 5 + box
      // HStack(spacing: 5) up to its Spacer.
      let maxText = max(0, bounds.width - 15 - x - iconRoom - 5)
      WorkspaceOverviewSheet.place(name, x: x, midY: midY, maxWidth: maxText)
      if let drawn {
        icon.frame = drawn.frame.offsetBy(dx: name.frame.maxX - 2 + 5, dy: midY - box / 2)
      }
      // How many pages, and the chips after it (5 pt apart).
      let countTop = 12 + Self.nameLine + 3
      let countLine = chips.isEmpty ? ceil(count.intrinsicContentSize.height) : 16
      let countMid = countTop + countLine / 2
      WorkspaceOverviewSheet.place(count, x: 15, midY: countMid)
      var cx = 15 + count.intrinsicContentSize.width - 4 + 5
      for chip in chips {
        let w = chip.width
        chip.frame = CGRect(x: cx, y: countMid - 8, width: w, height: 16)
        cx += w + 5
      }
      layer?.opacity = pressed ? 0.75 : 1
    }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
    // Pointer action: none — a button
    override func mouseDragged(with event: NSEvent) {
      let inside = bounds.contains(convert(event.locationInWindow, from: nil))
      if inside != pressed { pressed = inside; needsLayout = true }
    }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      let inside = bounds.contains(convert(event.locationInWindow, from: nil))
      pressed = false
      needsLayout = true
      if inside { state.open(workspace) }
    }
  }

  /// A chip under a card's name: an 8 pt semibold glyph, 3 pt, 10.5 pt medium, secondary, 5 pt in, 16 pt, on a capsule of
  /// primary 6 % / 9 % dark. Takes no clicks (they're the header's).
  final class Chip: Base {
    private let app: AppState
    private let symbol: String
    private let capsule = StillLayer()
    private let glyph = WorkspaceOverviewSheet.still()
    private let label: Label
    private var tip: ToolTip?

    init(app: AppState, title: String, symbol: String, tip: String?) {
      self.app = app
      self.symbol = symbol
      label = Label(labelWithString: title)
      super.init(frame: .zero)
      wantsLayer = true
      capsule.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(capsule)
      layer?.addSublayer(glyph)
      DewType.track(label, 10.5, weight: .medium)
      label.textColor = .secondaryLabelColor
      label.isSelectable = false
      addSubview(label)
      if let tip { self.tip = ToolTip(on: self, app: app, text: { tip }, layer: .modal) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var glyphWidth: CGFloat {
      SymbolImages.image(symbol, pointSize: 8, weight: .semibold, color: .secondaryLabelColor, appearance: effectiveAppearance,
                        scale: window?.backingScaleFactor ?? 2)?.size.width ?? 8
    }

    var width: CGFloat { ceil(5 + glyphWidth + 3 + (label.intrinsicContentSize.width - 4) + 5) }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let dark = ColorMath.isDark(appearance)
      Shapes.fill(capsule, bounds, radius: bounds.height / 2)  // `Capsule().fill`
      capsule.backgroundColor = NSColor.labelColor.opacity(dark ? 0.09 : 0.06).cgColor(in: appearance)
      let midY = bounds.height / 2
      let w = WorkspaceOverviewSheet.place(glyph, symbol: symbol, pointSize: 8, weight: .semibold, color: .secondaryLabelColor, x: 5, midY: midY,
                                          appearance: appearance, scale: window?.backingScaleFactor ?? 2)
      WorkspaceOverviewSheet.place(label, x: 5 + w + 3, midY: midY, maxWidth: max(0, bounds.width - 5 - w - 3 - 5))
    }
  }

  /// A card with nothing to list (`placeholder`): Dew's symbol (22 pt, secondary, 2 pt over the rest), its title (13 pt
  /// medium, primary 70 %), a line (caption, secondary, centered), 5 pt apart, 16 pt in, in the middle of the list's room.
  final class Placeholder: PassThrough {
    private let glyph = WorkspaceOverviewSheet.still()
    private let title = Label(labelWithString: "")
    private let text = WrapLabel(wrappingLabelWithString: "")
    private var symbol: DewSymbol?

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      layer?.addSublayer(glyph)
      DewType.track(title, 13, weight: .medium)
      title.textColor = NSColor.labelColor.opacity(0.7)
      title.alignment = .center
      DewType.track(text, 10)
      text.textColor = .secondaryLabelColor
      text.alignment = .center
      for l in [title, text] as [NSTextField] { l.isSelectable = false; addSubview(l) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(title: String, text: String?, symbol: DewSymbol?) {
      self.title.stringValue = title
      self.text.stringValue = text ?? ""
      self.text.isHidden = text == nil
      self.symbol = symbol
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let width = max(0, bounds.width - 32)
      var parts: [CGFloat] = []
      let drawn = symbol.flatMap { WorkspaceOverviewSheet.dewSymbol($0, height: 22, color: .secondaryLabelColor, appearance: appearance, scale: scale) }
      glyph.isHidden = drawn == nil
      if let drawn { parts.append(drawn.size.height + 2) }
      let ts = title.intrinsicContentSize
      parts.append(ts.height)
      var textHeight: CGFloat = 0
      if !text.isHidden {
        textHeight = ceil(text.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width + 4, height: .greatestFiniteMagnitude)).height ?? 0)
        parts.append(textHeight)
      }
      let block = parts.reduce(0, +) + CGFloat(max(0, parts.count - 1)) * 5
      var y = (bounds.height - block) / 2
      if let drawn {
        glyph.contents = drawn.image
        glyph.contentsScale = scale
        glyph.frame = Pixel.origin(CGRect(x: (bounds.width - drawn.size.width) / 2, y: y, width: drawn.size.width, height: drawn.size.height),
                                   scale: scale)
        y += drawn.size.height + 2 + 5
      }
      let tw = min(ts.width, width + 4)
      title.frame = CGRect(x: (bounds.width - tw) / 2, y: y, width: tw, height: ts.height)
      y += ts.height + 5
      if !text.isHidden { text.frame = CGRect(x: 16 - 2, y: y, width: width + 4, height: textHeight) }
    }
  }
}

// MARK: - Rows

extension WorkspaceOverviewSheet {
  /// A line in a card's list.
  class RowBase: Base {
    /// The theme as its card last had it (layout draws this, never the palette).
    var colors = PaletteColors() {
      didSet { if colors != oldValue { needsLayout = true } }
    }

    func show(_ row: WorkspaceOverview.Row, workspace: Workspace) {}
  }

  /// A page's row (`WorkspaceOverviewPageRow`): its icon and title (16 pt further in for a subpage, 14 in a folder), the
  /// mini-window's mark (11 pt, "In a mini-window") and the pin (10 pt) at the end, 8 pt apart, 8 pt in, 32 pt; no fill
  /// of its own, hovered or shown (the card is what rises), nor a dimming while held, except the search's keyed match (the
  /// accent at 25 %, selected to accessibility). A click on a row matching the search opens its page; on any other row,
  /// its workspace as it was left (`state.open(_:matchesSearch:)`); a 4 pt move starts its drag (`WorkspaceOverviewState.beginDrag`, which follows the pointer from there); its menu's
  /// "Move to" moves it. Its whole title in a tooltip below while the row cuts it short or shows another name.
  final class PageRow: RowBase {
    private let app: AppState
    private let state: WorkspaceOverviewState
    let tab: BrowserTab
    var beganDrag: (() -> Void)?
    private var row: WorkspaceOverview.Row?
    private weak var workspace: Workspace?
    private let favicon = WorkspaceOverviewSheet.still()
    private let emoji = Label(labelWithString: "")
    private let title = Label(labelWithString: "")
    private let pip = WorkspaceOverviewSheet.still()
    private let pipHost = PassThrough()
    private let pin = WorkspaceOverviewSheet.still()
    /// The search's keys (or the pointer) are on this page (`state.highlightedPage`, a matching row): the accent at 25 %
    /// behind it, the row's own rounded rect (`Metrics.tabRowCornerRadius`), at once (`.animation(nil, value:)`: a fill
    /// fading in behind the pointer read as lag).
    private let highlight = StillLayer()
    private var titleTip: ToolTip?
    private var pipTip: ToolTip?
    private var observation: StateObservation?
    private var pointer: Pointer?
    /// What its layout draws, as its observation last read it (layout reads this, never the tab or the state);
    /// `dragged`: it's the page being dragged (`state.dragging`), at 35 %.
    private var looks = Looks()
    private var downAt: NSPoint?
    private var didDrag = false
    private var matchTracking: NSTrackingArea?

    init(app: AppState, state: WorkspaceOverviewState, tab: BrowserTab) {
      self.app = app
      self.state = state
      self.tab = tab
      super.init(frame: .zero)
      wantsLayer = true
      favicon.cornerCurve = .continuous
      highlight.cornerCurve = .continuous
      highlight.isHidden = true
      layer?.addSublayer(highlight)
      layer?.addSublayer(favicon)
      layer?.addSublayer(pip)
      layer?.addSublayer(pin)
      DewType.track(emoji, 13)
      title.lineBreakMode = .byTruncatingTail
      title.maximumNumberOfLines = 1
      for l in [emoji, title] { l.isSelectable = false; addSubview(l) }
      addSubview(pipHost)
      pointer = Pointer(on: self)
      titleTip = ToolTip(on: title, app: app, side: .below, kind: .reveal, layer: .modal) { [weak self] in
        guard let self else { return [] }
        let text = self.tab.title ?? self.tab.urlString
        let shown = WorkspaceOverview.title(of: self.tab)
        let cut = self.title.intrinsicContentSize.width > self.title.frame.width + 0.5
        return (cut || shown != text) && !text.isEmpty ? [DewToolTip(text)] : []
      }
      titleTip?.lines = 3
      pipTip = ToolTip(on: pipHost, app: app, text: { "In a mini-window" }, layer: .modal)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      // The speed test keeps each card's first row's probe only (`WorkspaceOverviewRowProbe`).
      if WorkspaceOverviewPageRow.probedPages?.contains(tab.id) != false {
        ViewAnchors.tag(self, "workspaceOverview.page.\(tab.id.uuidString)")
      }
      looks = PageRow.read(tab, state: state)
      observation = StateObservation(value: { [weak self] in self.map { PageRow.read($0.tab, state: $0.state) } }, changed: { [weak self] _ in
        guard let self else { return }
        // A row evaluated again (`WorkspaceOverviewPageRow.bodies`: the search spec counts them while the pointer picks).
        WorkspaceOverviewPageRow.bodies += 1
        self.looks = PageRow.read(self.tab, state: self.state)
        self.updateAccessibility()
        self.needsLayout = true
      })
    }

    /// The page as its row draws it.
    private struct Looks: Equatable {
      var dragged = false
      var title = ""
      var host: String?
      var emoji: String?
      var favicon: NSImage?
      /// The icon is still looked for: the quiet placeholder (`FaviconPlaceholder`), not the Dew mark.
      var faviconLoading = false
      /// No icon: the picked app icon's Dew mark (`DewMarkImage`).
      var markPick: String?
      var pinned = false
      var poppedOut = false
      /// The search's keys are on this page (shown only on a matching row).
      var keyed = false
    }

    private static func read(_ tab: BrowserTab, state: WorkspaceOverviewState) -> Looks {
      var looks = Looks(dragged: state.dragging?.tabID == tab.id, title: WorkspaceOverview.title(of: tab), host: tab.url?.host(),
                        emoji: tab.liveState.pageReport?.emoji, pinned: tab.pinned, poppedOut: tab.liveState.miniWindowID != nil,
                        // Its own flag (`pageFlag`), so the highlight moving re-reads the two rows it moved between, not
                        // every row.
                        keyed: state.pageFlag(tab.id).highlighted)
      // Only without an emoji is the icon looked up.
      guard looks.emoji == nil else { return looks }
      switch FaviconLoader.shared.rowIcon(engineImage: tab.liveState.faviconImage, faviconURL: tab.faviconURL, pageURL: tab.url,
                                          isPrivate: tab.isPrivatePage) {
      case .image(let image): looks.favicon = image
      case .loading: looks.faviconLoading = true
      case .none: looks.markPick = DewMarkImage.pick
      }
      return looks
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func show(_ row: WorkspaceOverview.Row, workspace: Workspace) {
      let changed = self.row?.isSubpage != row.isSubpage || self.row?.folderID != row.folderID
        || self.row?.isSearchMatch != row.isSearchMatch
      self.row = row
      self.workspace = workspace
      if changed { needsLayout = true }
      updateAccessibility()
    }

    private func updateAccessibility() {
      var parts = [looks.title]
      if let host = looks.host, !host.isEmpty { parts.append(host) }
      if looks.pinned { parts.append("pinned") }
      if row?.isSubpage == true { parts.append("subpage") }
      setAccessibilityLabel(parts.joined(separator: ", "))
      // `.accessibilityAddTraits(highlighted ? .isSelected : [])`.
      setAccessibilitySelected(isKeyed)
    }

    /// A matching row the search's keys are on.
    var isKeyed: Bool { looks.keyed && row?.isSearchMatch == true }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      layer?.opacity = looks.dragged ? 0.35 : 1
      highlight.isHidden = !isKeyed
      if isKeyed {
        highlight.frame = bounds
        highlight.cornerRadius = Metrics.tabRowCornerRadius
        highlight.backgroundColor = colors.accent.opacity(0.25).cgColor(in: appearance)
      }
      let midY = bounds.height / 2
      let size = DewType.icon(Metrics.faviconSize)  // text-size: the favicon grows half as much as the words
      let x0: CGFloat = 8 + (row?.isSubpage == true ? 16 : 0) + (row?.folderID != nil ? 14 : 0)
      layoutFavicon(CGRect(x: x0, y: midY - size / 2, width: size, height: size), appearance: appearance, scale: scale)
      // From the end: the pin, the mini-window's mark, 8 pt apart (and 8 before the Spacer).
      var right = bounds.width - 8
      pin.isHidden = !looks.pinned
      if looks.pinned {
        let w = WorkspaceOverviewSheet.place(pin, symbol: "dew.pin.fill", pointSize: 10, weight: .regular, color: .secondaryLabelColor, x: 0, midY: midY,
                                            appearance: appearance, scale: scale)
        pin.frame.origin.x = right - w
        right -= w + 8
      }
      let poppedOut = looks.poppedOut
      pip.isHidden = !poppedOut
      pipHost.isHidden = !poppedOut
      if poppedOut {
        let w = WorkspaceOverviewSheet.place(pip, symbol: "pip", pointSize: 11, weight: .regular, color: .secondaryLabelColor, x: 0, midY: midY,
                                            appearance: appearance, scale: scale)
        pip.frame.origin.x = right - w
        pipHost.frame = pip.frame
        right -= w + 8
      }
      // The title.
      title.attributedStringValue = NSAttributedString(string: looks.title, attributes: [
        .font: DewType.font(13),
        .foregroundColor: NSColor.labelColor.opacity(0.82),
      ])
      let tx = x0 + size + 8
      WorkspaceOverviewSheet.place(title, x: tx, midY: midY, maxWidth: max(0, right - 8 - tx))
    }

    /// `WorkspaceOverviewFavicon`: a Dew Agent report's emoji (13 pt), else the cached favicon (r3.2; an incognito page's from
    /// this Mac only), else while it's looked for `app.fill` at 10 % (`FaviconPlaceholder`), else the picked app icon's Dew
    /// mark (`DewMarkImage`, as the sidebar's rows).
    private func layoutFavicon(_ box: CGRect, appearance: NSAppearance, scale: CGFloat) {
      favicon.cornerRadius = 0
      favicon.opacity = 1
      favicon.masksToBounds = false
      if let mark = looks.emoji {
        emoji.isHidden = false
        favicon.isHidden = true
        emoji.stringValue = mark
        let s = emoji.intrinsicContentSize
        emoji.frame = CGRect(x: box.midX - s.width / 2, y: box.midY - s.height / 2, width: s.width, height: s.height)
        return
      }
      emoji.isHidden = true
      favicon.isHidden = false
      if let image = looks.favicon {
        favicon.contents = image.layerContents(forContentsScale: scale)
        favicon.contentsScale = scale
        favicon.contentsGravity = .resize
        favicon.minificationFilter = .trilinear
        favicon.frame = box
        favicon.cornerRadius = 3.2
        favicon.masksToBounds = true
      } else if looks.faviconLoading {
        if let symbol = SymbolImages.image("app.fill", pointSize: box.width, color: .labelColor, appearance: appearance, scale: scale) {
          symbol.apply(to: favicon)
          favicon.contentsGravity = .resize
          favicon.frame = box
          favicon.opacity = 0.1
          return
        }
        favicon.contents = nil
      } else if let mark = DewMarkImage.image(points: box.width, icon: looks.markPick ?? DewMarkImage.pick, appearance: appearance,
                                             scale: scale) {
        favicon.contents = mark
        favicon.contentsScale = scale
        favicon.contentsGravity = .resize
        favicon.frame = box
      } else {
        favicon.contents = nil
      }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // `WorkspaceOverviewMatchHover`: a matching page's row during a search takes the highlight as the pointer moves on it
    // (`state.hoverPage`), every move, not only its entry (a row that came under a resting pointer counts once the
    // pointer moves on it). Other rows, and every row while nothing is typed, have no hover of their own.
    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let matchTracking { removeTrackingArea(matchTracking) }
      // Pointer action: none — moves the search highlight to the matching page under the pointer
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      matchTracking = area
    }

    private func pointerOnMatch() {
      guard row?.isSearchMatch == true, let workspace = tab.workspace?.id else { return }
      state.hoverPage(tab.id, on: workspace)
    }

    // Pointer action: none — moves the search highlight to the matching page under the pointer
    override func mouseEntered(with event: NSEvent) { pointerOnMatch() }
    // Pointer action: none — moves the search highlight to the matching page under the pointer
    override func mouseMoved(with event: NSEvent) { pointerOnMatch() }
    // Pointer action: none — leaving the row keeps the highlight (the last row pointed at or keyed to wins)
    override func mouseExited(with event: NSEvent) {}

    // Pointer action: page-drag-to-workspace
    override func mouseDown(with event: NSEvent) {
      downAt = event.locationInWindow
      didDrag = false
    }

    // Pointer action: page-drag-to-workspace
    override func mouseDragged(with event: NSEvent) {
      guard let downAt, !didDrag else { return }
      let p = event.locationInWindow
      // `DragGesture(minimumDistance: 4, coordinateSpace: .global)`, only while the page can move: it only starts the drag.
      if hypot(p.x - downAt.x, p.y - downAt.y) >= 4, WorkspaceOverview.canMove(tab) {
        didDrag = true
        beganDrag?()
        if let host = app.commandSystem?.modalHostingView, host.window === window {
          state.beginDrag(tab, at: host.convert(p, from: nil))
        }
        return
      }
    }

    // Pointer action: page-drag-to-workspace
    override func mouseUp(with event: NSEvent) {
      let inside = bounds.contains(convert(event.locationInWindow, from: nil))
      let click = downAt != nil && !didDrag && inside
      downAt = nil
      didDrag = false
      // A row matching the search opens its page; any other row its workspace, as it was left.
      if click { state.open(tab, matchesSearch: row?.isSearchMatch == true) }
    }

    /// Only "Move to" (a page that can't move has no menu): the sheet opens no page.
    // Pointer action: page-drag-to-workspace
    override func menu(for event: NSEvent) -> NSMenu? {
      let state = self.state
      let tab = self.tab
      var items: [DewMenuItem] = []
      if WorkspaceOverview.canMove(tab) {
        // Its own kind's workspaces (a page moves among its kind), its own left out.
        let incognito = workspace?.isPrivate ?? tab.isPrivatePage
        // What the move allows for this page (`verdict`): a hub page whose chat's workspace is incognito now is
        // private.
        let targets = WorkspaceOverview.moveTargets(in: state.app.library, incognito: incognito).filter {
          $0 !== tab.workspace && WorkspaceOverview.verdict(moving: tab, to: $0, in: state.app.library) == .allowed
        }
        let moves: [DewMenuItem] = targets.map { target in
          DewMenuItem.button(target.titleWithIcon()) { state.move(tab.id, to: target.id) }
        }
        items.append(DewMenuItem.menu("Move to", enabled: !targets.isEmpty, moves))
      }
      return items.isEmpty ? nil : Menus.menu(items)
    }
  }

  /// A folder's name (30 pt, 4 pt over it): its icon (an emoji 12 pt, else its symbol 12 pt medium in the accent, in the
  /// 15 pt favicon box), 8 pt, its name (13 pt medium), 8 pt, how many pages (caption, secondary); primary at 80 %, 8 pt in.
  final class FolderRow: RowBase {
    private let app: AppState
    private let state: WorkspaceOverviewState
    private let glyph = WorkspaceOverviewSheet.still()
    private let emoji = Label(labelWithString: "")
    private let name = Label(labelWithString: "")
    private let count = Label(labelWithString: "")
    private var folder: PageFolder?

    init(app: AppState, state: WorkspaceOverviewState) {
      self.app = app
      self.state = state
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(glyph)
      DewType.track(emoji, 12)
      DewType.track(name, 13, weight: .medium)
      name.textColor = NSColor.labelColor.opacity(0.8)
      name.lineBreakMode = .byTruncatingTail
      DewType.track(count, 10)
      count.textColor = .secondaryLabelColor
      for l in [emoji, name, count] { l.isSelectable = false; addSubview(l) }
      setAccessibilityElement(true)
      setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Only a right-click (or a ⌃-click) is its own, for its menu: any other click goes to its card, which opens the
    /// workspace as it was left.
    override func hitTest(_ point: NSPoint) -> NSView? {
      guard frame.contains(point), let event = NSApp.currentEvent else { return nil }
      let menuClick = event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
      return menuClick ? self : nil
    }

    /// Only "Move to": the folder, with its pages, to another workspace, where the sheet is (`WorkspaceOverviewState.move`).
    // Pointer action: folder-menu
    override func menu(for event: NSEvent) -> NSMenu? {
      guard let folder, folder.workspace != nil, app.actions.canMoveFolderOut(folder) else { return nil }
      let state = self.state
      // The cards' workspaces of its kind, as a page row's "Move to" (`WorkspaceOverview.moveTargets`).
      let targets = WorkspaceOverview.moveTargets(in: app.library, incognito: folder.workspace?.isPrivate == true)
        .filter { app.actions.canMoveFolder(folder, to: $0) }
      let moves: [DewMenuItem] = targets.map { target in
        DewMenuItem.button(target.titleWithIcon()) { state.move(folder: folder, to: target.id) }
      }
      return Menus.menu([DewMenuItem.menu("Move to", enabled: !targets.isEmpty, moves)])
    }

    override func show(_ row: WorkspaceOverview.Row, workspace: Workspace) {
      guard case .folder(let folder, let pages) = row.kind else { return }
      self.folder = folder
      name.stringValue = folder.displayName
      count.stringValue = "\(pages)"
      setAccessibilityLabel("Folder \(folder.displayName), \(pages) \("page".pluralize(count: pages))")
      needsLayout = true
    }

    override func layout() {
      super.layout()
      guard let folder else { return }
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let midY: CGFloat = 4 + 30 / 2
      let size = DewType.icon(Metrics.faviconSize)  // text-size: the favicon grows half as much as the words
      let box = CGRect(x: 8, y: midY - size / 2, width: size, height: size)
      if let icon = folder.icon, icon.isSingleEmoji {
        glyph.isHidden = true
        emoji.isHidden = false
        emoji.stringValue = icon
        let s = emoji.intrinsicContentSize
        emoji.frame = CGRect(x: box.midX - s.width / 2, y: box.midY - s.height / 2, width: s.width, height: s.height)
      } else {
        emoji.isHidden = true
        glyph.isHidden = false
        let w = WorkspaceOverviewSheet.place(glyph, symbol: folder.icon ?? "folder.fill", pointSize: 12, weight: .medium, color: colors.accent,
                                            x: 0, midY: midY, appearance: appearance, scale: scale)
        glyph.frame.origin.x = Pixel.round(box.midX - w / 2, scale: scale)
      }
      let cw = count.intrinsicContentSize.width - 4
      let x = box.maxX + 8
      WorkspaceOverviewSheet.place(name, x: x, midY: midY, maxWidth: max(0, bounds.width - 8 - x - 8 - cw - 8))
      WorkspaceOverviewSheet.place(count, x: name.frame.maxX - 2 + 8, midY: midY)
    }
  }

  /// A divider's name ("Divider" for none; the accent at 90 %, 14 pt further in) or "Side" over its section (the split
  /// screen's symbol in the side accent): 12 pt semibold, its symbol 10 pt medium
  /// 5 pt after, 8 pt in, 24 pt, 4 pt over it.
  final class LabelRow: RowBase {
    private let app: AppState
    private let label = Label(labelWithString: "")
    private let glyph = WorkspaceOverviewSheet.still()
    private var symbol: String?
    private var leading: CGFloat = 8
    private var kind: Kind = .divider

    private enum Kind { case divider, side }

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(glyph)
      DewType.track(label, 12, weight: .semibold)
      label.lineBreakMode = .byTruncatingTail
      label.isSelectable = false
      addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func show(_ row: WorkspaceOverview.Row, workspace: Workspace) {
      switch row.kind {
      case .divider(let divider):
        kind = .divider
        label.stringValue = divider.name.isEmpty ? "Divider" : divider.name
        symbol = nil
        leading = 8 + 14
      case .label:
        kind = .side
        label.stringValue = "Side"
        symbol = "rectangle.righthalf.inset.fill"
        leading = 8
      default:
        return
      }
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let color: NSColor = switch kind {
      case .divider: colors.accent.opacity(0.9)
      case .side: colors.accentAlt
      }
      label.textColor = color
      let midY: CGFloat = 4 + 24 / 2
      let image = symbol.flatMap {
        SymbolImages.image($0, pointSize: 10, weight: .medium, color: color, appearance: appearance, scale: window?.backingScaleFactor ?? 2)
      }
      glyph.isHidden = image == nil
      let room = image.map { 5 + $0.size.width } ?? 0
      WorkspaceOverviewSheet.place(label, x: leading, midY: midY, maxWidth: max(0, bounds.width - 8 - leading - room - 5))
      if let image {
        glyph.contents = image.image
        glyph.contentsScale = image.scale
        // On the text's baseline (`HStack(alignment: .firstTextBaseline)`): its middle on the capitals' middle.
        let font = label.font ?? DewType.font(12, weight: .semibold)
        let baseline = midY - label.intrinsicContentSize.height / 2 + font.ascender
        glyph.frame = Pixel.origin(CGRect(x: label.frame.maxX - 2 + 5, y: baseline - font.capHeight / 2 - image.size.height / 2,
                                          width: image.size.width, height: image.size.height), scale: image.scale)
      }
    }
  }
}

/// The names the shared code reads from the sheet (`WorkspaceOverviewSheet`).
@MainActor enum WorkspaceOverviewModalView {
  /// The strip's cards 28 pt in (`WorkspaceOverviewState.updateDemand` reads it).
  static let horizontalInset = WorkspaceOverviewSheet.horizontalInset
  /// How many times the sheet has been evaluated (`WorkspaceOverviewSheet.applySheet`; the search spec counts them while
  /// the pointer picks rows).
  nonisolated(unsafe) static var bodies = 0
}

@MainActor enum WorkspaceOverviewCardView {
  /// How many times a card has been evaluated (`WorkspaceOverviewSheet.CardView.apply`; the speed test counts them while
  /// the strip moves).
  nonisolated(unsafe) static var bodies = 0
}

@MainActor enum WorkspaceOverviewPageRow {
  /// The pages whose rows carry an E2E probe (nil: every row's); the speed test keeps each card's first row's only.
  static var probedPages: Set<UUID>?
  /// How many times a row has been evaluated (`WorkspaceOverviewSheet.PageRow`'s observation; the search spec counts them
  /// while the pointer picks rows).
  nonisolated(unsafe) static var bodies = 0
}
