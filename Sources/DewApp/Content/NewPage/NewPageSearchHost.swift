import AppKit
import DewCore

/// A New Page's own Lazy Search: the same bar (`LazySearch`) and model (`LazySearchModel`) as the floating one, laid on
/// the New Page's picture (`NewPageSearchLook`) instead of over the window. One per New Page view
/// (`NewPage.showSearch`), main or Side, for the page it shows.
///
/// The session is the command system's: the New Page's bar request (`createLastTab`) is presented as always, and the
/// modal layer leaves it to this host (`CommandEnvironment.isEmbeddedNewPageSearch`). The keys, the
/// first commit, type-ahead, the indexes, the spare browser and preloads follow it as they follow the floating bar.
/// Another bar or a dialog over the page sets the field aside with its text and caret (`LazySearch.setAside`); once
/// nothing is up the page's search comes back (`CommandEnvironment.restoreEmbeddedNewPageSearch`), with the same model
/// when it's still in use (`keptModel`), else a fresh one (a finish that left the page shown). Leaving the page drops
/// what was typed: no draft store.
///
/// The glass (never solid): the picture stays sharp, and the field, rows and answer lie on `EmbossedCard`s in their
/// page-glass mode (`EmbossedCard.PageGlass`): the New Page's own blurred picture inside their shape, a tint of the
/// palette's background over it at the lowest level that passes design rule C10 (`NewPageSearchContrast.tint`), and the
/// emboss. The field is carved into its card as a well (`CardSlice`), the rows on a card of their own under it, 2.5 %
/// of the column wider each side (`NewPageSearchLook.Spec.cards`). The highlighted row is that glass one level up
/// (`LazySearchRaisedRow`). While the blur is still being worked out, the tint is the one that passes over the sharp
/// picture (`NewPageSearchContrast.tint(pending:)`).
///
/// The typing frost (`TypingFrost`): while this page's search has something in its field
/// (`LazySearchModel.frostsItsNewPage`: text, or a mode or site-search chip; the field's focus, the window going inactive
/// or another bar over the page don't touch it) the New Page lays the glass's own blur and the picture's color at 75 % over
/// its whole picture (`NewPage.setTypingFrost`), and each card melts into it (`EmbossedCard.setTyping`): the same wash over
/// its frost, its tint the picture's color lifted toward white (`NewPageSearchContrast.typingTint`; in dark solved over
/// the picture under this page's cards, with a brighter gray ink), its tight drop shadow down to a hint, and in light a
/// very light soft shadow all round so every edge reads (`TypingFrost.halo`). All fade in and out on slowSmooth (a 0.15 s
/// crossfade under Reduce Motion, design rule M7). Nothing typed: the picture is clear, the cards the raised glass with
/// their full emboss.
@MainActor
final class NewPageSearchHost: NSView {
  private let app: AppState
  let inSide: Bool
  /// The bar, once this page has had a session (nil: the field at rest, `restField`).
  private(set) var search: LazySearch?
  private let spec = NewPageSearchLook.spec
  /// The field card's and the rows' card's frames as laid out (E2E: the captures log them).
  var cardFrames: (field: CGRect?, rows: CGRect?) { (fieldCard?.frame, rowsCard?.frame) }
  /// The page it's for: another page in this view drops the bar and what was typed.
  private weak var tab: BrowserTab?
  private var tabID: UUID?
  /// The session shown (nil: none, or set aside under another bar or a dialog).
  private var sessionID: UUID?
  /// The glass: the field's card, the rows' own card, the answer strip's, and the carved well.
  private var fieldCard: EmbossedCard?
  private var rowsCard: EmbossedCard?
  private var answerCard: EmbossedCard?
  private var well: CardSlice?
  private var answer: LazySearchAnswerAboveBar?
  /// The tour's line over the field (`HintSystem.lazySearchLine`: "Type “page two” and pick it"), in the answer's place,
  /// as over the floating bar (`CommandModalLayer.placeTourLine`), while this page's session is shown; and what it says.
  private var tourLine: ModalSearchList.HintPill?
  private var tourLineText: String?
  /// Lazy Search's contextual tip (Site Search's, Ask Hindsight's) for this page's session, as the floating bar has it
  /// (`LazySearchSideTips`, the same code): beside its row where the pane has room right of the rows' card, else over
  /// the field's card where it fits whole. Where it was last placed (nil: no session shown).
  private lazy var sideTips = LazySearchSideTips(app: app, holder: self) { [weak self] in self?.placeSideTip() }
  private var sideTipPlace: LazySearchSideTips.Place?
  /// The field before any session (the Side Page not focused yet, the first frame of a click): the field with its
  /// placeholder, which a click turns into the search, and its two chips, ⇥ Every command and ⇧ Side Page, which bring
  /// the search in and act there as the bar's own (`restChip`). No model before a session: a New Page restored at launch
  /// reads no tabs or history for it.
  private let restField = Label(labelWithString: "")
  private let restIcon = StillLayer()
  private let restTab = LazySearch.FieldKeyChip(animatesHover: true)
  private let restSide = LazySearch.FieldKeyChip(animatesHover: true)
  private var observation: StateObservation?
  private var restoreQueued = false
  /// The search's typing state as last laid out (rows show while typing).
  private var typing = false
  private var laidOut = false
  /// The next layout moves nothing: a mode came or went with the bar's new height (`LazySearch.onEmbeddedHeightChange`).
  private var layOutAtOnce = false
  /// Asks the New Page to work out the blur for the glass, whether that blur is still pending, the blur and where it lies
  /// (the picture's box, in this view: it fills the New Page), and the picture shown.
  var glass: ((Bool) -> Void)?
  var frostPending: (() -> Bool)?
  var glassFrost: (() -> (image: CGImage, box: CGRect)?)?
  var backdropLook: (() -> NewPageBackdrop.Look?)?
  /// Turns the New Page's typing frost on or off, on the animation given (nil: at once).
  var typingFrost: ((Bool, Animation?) -> Void)?
  /// The typing frost as last asked for.
  private var frostShown = false
  /// The band's height over the page: the search's room starts under it.
  var topInset: CGFloat = 0 { didSet { if topInset != oldValue { needsLayout = true } } }

  /// The ink at `share` toward the appearance's text (black in light, white in dark), resolved where it's drawn: the
  /// contrast gate's secondary ink (`NewPageSearchContrast.secondaryInk`).
  static func ink(_ share: Double) -> NSColor {
    .dynamic { appearance in ColorMath.isDark(appearance) ? NSColor(white: 1, alpha: share) : NSColor(white: 0, alpha: share) }
  }

  /// The gray ink on the page's glass while something is typed (secondary text, the placeholder under a mode chip): the
  /// contrast gate's 64 %, brighter in dark (`NewPageSearchContrast.typingSecondaryInk`).
  static let typingSecondaryInk: NSColor = .dynamic { appearance in
    let dark = ColorMath.isDark(appearance)
    return NSColor(white: dark ? 1 : 0, alpha: NewPageSearchContrast.typingSecondaryInk(dark: dark))
  }

  /// Every host, for the command system (the opening key's layout, kept models).
  private static let hosts = NSHashTable<NewPageSearchHost>.weakObjects()

  init(app: AppState, inSide: Bool) {
    self.app = app
    self.inSide = inSide
    super.init(frame: .zero)
    wantsLayer = true
    restIcon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    restIcon.zPosition = 2
    layer?.addSublayer(restIcon)
    restField.lineBreakMode = .byTruncatingTail
    restField.isHidden = true
    addSubview(restField)
    restTab.action = restChip { _ = $0.handleTab() }
    restSide.action = restChip { $0.togglePin(.side) }
    restTab.setAccessibilityIdentifier("newPageSearch.rest.tabHint")
    restSide.setAccessibilityIdentifier("newPageSearch.rest.side")
    for chip in [restTab, restSide] {
      chip.isHidden = true
      addSubview(chip)
    }
    setAccessibilityIdentifier("newPageSearch")
    ViewAnchors.tag(self, "newPageSearch.host")
    Self.hosts.add(self)
    observation = StateObservation(value: { [weak self] () -> Reads in
      var r = Reads()
      guard let self, let env = self.app.commandSystem?.env else { return r }
      r.add(env.modals.modalID)
      r.add(env.modals.modal != nil)
      r.add(self.app.isActiveWindow)
      // The Side Page's search goes when the split screen closes under it (or another side view takes its place).
      if self.inSide { r.add(self.app.sidePageShown) }
      // The glass's tint follows the palette's background (Magic: the picture's color).
      r.add(self.app.palette.background)
      r.add(self.app.hints?.lazySearchLine)
      if let model = self.search?.model {
        r.add(model.searchText.isEmpty)
        r.add(model.filter == nil && model.siteSearch == nil && model.omniboxExtension == nil)
        r.add(model.answerAboveBar?.id)
      }
      return r
    }, changed: { [weak self] _ in self?.sync() })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  // MARK: The session

  /// Shows the search for `tab` (the page card's page): another page drops the bar and its text, and the session of the
  /// page that went with it (`pageLeft`).
  func show(tab: BrowserTab) {
    if tabID != tab.id {
      dropSearch()
      self.tab = tab
      tabID = tab.id
      pageLeft()
    }
    sync()
  }

  /// The page went (another page, the view taken out): nothing is kept, and its session goes.
  func tearDown() {
    dropSearch()
    setFrost(false, animation: nil)
    tab = nil
    tabID = nil
    observation?.cancel()
    observation = nil
    pageLeft()
  }

  /// This page's view left the window or was hidden (its card took another page, the split closed): nothing stays up for
  /// a page that isn't shown.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { pageLeft() }
  }

  override func viewDidHide() {
    super.viewDidHide()
    pageLeft()
  }

  /// The New Page's own search whose page left its pane goes (dismissed, nothing discarded), on the next turn: not in the
  /// middle of the card's own update (`CommandEnvironment.dropEmbeddedNewPageSearchIfNotItsPages`, which checks again).
  private func pageLeft() {
    DispatchQueue.main.async { [app] in
      MainActor.assumeIsolated { _ = app.commandSystem?.env.dropEmbeddedNewPageSearchIfNotItsPages() }
    }
  }

  private func dropSearch() {
    if let search {
      search.setAside()
      search.dismantle()
      search.removeFromSuperview()
    }
    search = nil
    sessionID = nil
    answer?.stop()
    answer?.removeFromSuperview()
    answer = nil
    tourLine?.removeFromSuperview()
    tourLine = nil
    tourLineText = nil
    sideTipPlace = nil
    sideTips.follow(nil)
    sideTips.place(nil)
    typing = false
    laidOut = false
  }

  /// The New Page's own session for this page, presented in this (the active) window.
  private func wantedSession() -> (id: UUID, request: LazySearchRequest)? {
    guard let env = app.commandSystem?.env, app.isActiveWindow, window != nil, let tabID else { return nil }
    let modals = env.modals
    guard env.isEmbeddedNewPageSearch(modals.modal), case .lazySearch(let request)? = modals.modal,
          (request.modifiers?.contains(.side) == true) == inSide, request.newPageID == tabID else { return nil }
    return (modals.modalID, request)
  }

  /// Follows the command system's session: shows it, sets the bar aside under another, or asks for it back once
  /// nothing is up.
  func sync() {
    guard let system = app.commandSystem else { return }
    if let session = wantedSession() {
      if session.id != sessionID { attach(session: session.id, request: session.request, system: system) }
    } else if sessionID != nil {
      // Another bar or a dialog took the session (or the window stopped being the active one): the field keeps its words.
      search?.setAside()
      sessionID = nil
      answer?.stop()
      answer?.removeFromSuperview()
      answer = nil
    }
    if system.env.modals.modal == nil { queueRestore() }
    // This Side Page's session while the split screen doesn't show it: nothing stays up for a page that isn't shown.
    if inSide, !app.sidePageShown, case .lazySearch(let request)? = system.env.modals.modal, request.newPageID != nil,
       request.newPageID == tabID {
      pageLeft()
    }
    typing = searchIsTyping
    needsLayout = true
    updateTypingFrost()
  }

  /// The typing frost follows what's in the field (`LazySearchModel.frostsItsNewPage`), set aside under another bar or
  /// not: on from the first key, off once the field is cleared or the page's search goes.
  private func updateTypingFrost() {
    let on = search?.model.frostsItsNewPage ?? false
    setFrost(on, animation: window == nil ? nil : Motion.reduceMotion ? Animation.easeInOut(duration: 0.15) : Motion.slowSmooth)
  }

  private func setFrost(_ on: Bool, animation: Animation?) {
    guard on != frostShown else { return }
    frostShown = on
    typingFrost?(on, animation)
    for card in [fieldCard, rowsCard, answerCard].compactMap({ $0 }) { card.setTyping(on, animation: animation) }
  }

  /// Something is typed, or a mode is on: read fresh at each layout, since the rows coming or going (the bar's
  /// `onEmbeddedHeightChange`) lays this view out without a `sync`.
  private var searchIsTyping: Bool { search?.model.hasSomethingInField ?? false }

  /// The session `id` is this page's: its bar shows it (the kept model's again under the same text, `keptModel`).
  private func attach(session id: UUID, request: LazySearchRequest, system: CommandSystem) {
    let model = system.lazySearchModel(modalID: id, request: request)
    sessionID = id
    if let search {
      if search.model === model { search.resume(sessionID: id) } else { search.reopen(model: model, sessionID: id) }
    } else {
      let bar = LazySearch(system: system, app: app, model: model, sessionID: id)
      bar.embed(spec)
      bar.onEmbeddedHeightChange = { [weak self] modeChanged in
        if modeChanged { self?.layOutAtOnce = true }
        self?.needsLayout = true
      }
      bar.onAlreadyHere = { [weak self] in self?.showAlreadyHere() }
      bar.setAccessibilityIdentifier("newPageSearch.bar")
      ViewAnchors.tag(bar, "newPageSearch.bar")
      addSubview(bar)
      search = bar
    }
    answer?.stop()
    answer?.removeFromSuperview()
    answer = nil
    // Its first commit is recorded as the floating bar's is (the first-commit and typing checks).
    CommandBarCommits.opened(session: id, layer: self)
    laidOut = false
    needsLayout = true
  }

  /// ⌘T on this New Page, already shown: the search presses down and springs back about its field's card, as a key does
  /// (design rule M2, the flat press: 0.98), its text selected meanwhile. With Reduce Motion a veil fades on the field's
  /// card and off instead (design rule M7); with animations off, nothing moves.
  private let alreadyHerePress = PressBounce(scale: 0.98)
  private(set) var alreadyHereCount = 0

  private func showAlreadyHere() {
    alreadyHereCount += 1
    guard AnimationPolicy.app.enabled, let card = fieldCard, !card.isHidden, let layer else { return }
    let frame = card.layer?.frame ?? card.frame
    guard Motion.reduceMotion else {
      // About the card's center, in the space the layer's transform works in (unflipped).
      let y = layer.isGeometryFlipped ? layer.bounds.height - frame.midY : frame.midY
      return alreadyHerePress.tap(self, about: CGPoint(x: frame.midX, y: y))
    }
    let veil = CALayer()
    veil.frame = frame
    veil.cornerRadius = 18
    veil.cornerCurve = .continuous
    veil.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor(in: effectiveAppearance)
    veil.opacity = 0
    veil.zPosition = 3
    let fade = CAKeyframeAnimation(keyPath: "opacity")
    fade.values = [0, 1, 0]
    fade.duration = Motion.duration(0.15)
    fade.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
    CATransaction.begin()
    CATransaction.setCompletionBlock { veil.removeFromSuperlayer() }
    layer.addSublayer(veil)
    veil.add(fade, forKey: "dew.alreadyHere")
    CATransaction.commit()
  }

  /// Nothing is up over the window: the focused pane's New Page gets its search back on the next turn (a finish's own
  /// cleanup, a ⇧ pick dropping the New Page, runs first).
  private func queueRestore() {
    guard !restoreQueued, app.isActiveWindow, window != nil else { return }
    restoreQueued = true
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.restoreQueued = false
        guard let env = self.app.commandSystem?.env, env.modals.modal == nil, self.app.isActiveWindow, self.window != nil,
              !self.isHiddenOrHasHiddenAncestor else { return }
        env.restoreEmbeddedNewPageSearch()
      }
    }
  }

  /// The model this pane's page search is still using (set aside under another bar), for the session coming back: what
  /// was typed and the caret stay. Not once it's done (a finish closed it: a fresh one) or for another page.
  static func keptModel(for request: LazySearchRequest, env: CommandEnvironment) -> LazySearchModel? {
    guard env.isEmbeddedNewPageSearch(.lazySearch(request)) else { return nil }
    let inSide = request.modifiers?.contains(.side) == true
    let paneTab = inSide ? env.context.secondaryTabID : env.context.primaryTabID
    for host in hosts.allObjects where host.inSide == inSide && host.window != nil && host.tabID == paneTab && host.tabID == request.newPageID {
      if let model = host.search?.model, !model.disabled, model.env === env { return model }
    }
    return nil
  }

  /// The key that opened the New Page's search lays it out now (`KeyboardMonitor.layOutCommandBar`): its field is in the
  /// window and takes the keyboard before the next key is read.
  static func layOutOpening(_ session: UUID) {
    for host in hosts.allObjects where host.window != nil {
      host.sync()
      guard host.sessionID == session else { continue }
      host.layoutSubtreeIfNeeded()
      host.search?.layoutSubtreeIfNeeded()
    }
  }

  // MARK: Clicks

  /// A click on the page. On its search (the field's card, the rows' card, the answer's, a parked field) it keeps the
  /// field and its text and never closes anything, or moves the search here from the other pane (`refocus`). Around it,
  /// under Modern, it's a click out: the search is left with what's typed and its mode, Dew has the keys
  /// (`CommandEnvironment.leaveNewPagesOwnSearchOnClickOut`), and once left only a click on its field brings it back.
  /// Classic: a click anywhere on the page is a click on its search, as before.
  // Pointer action: new-page-click-out
  override func mouseDown(with event: NSEvent) {
    guard let env = app.commandSystem?.env, env.shortcuts.mappingMode == .modern,
          !onSearch(convert(event.locationInWindow, from: nil)) else { return refocus() }
    env.leaveNewPagesOwnSearchOnClickOut()
  }

  /// `point` (in this view) is on the search's glass: the field's card, the rows' card, the answer's, or the bar itself.
  private func onSearch(_ point: NSPoint) -> Bool {
    let parts: [NSView?] = [search, fieldCard, rowsCard, answerCard, tourLine, sideTips.card]
    return parts.contains { view in view.map { $0.superview === self && !$0.isHidden && $0.frame.contains(point) } ?? false }
  }

  /// What a click on the picture does (`mouseDown`): the field takes the keyboard back, its caret where it was, or the
  /// other pane's search opens here, in this host's pane.
  func refocus() {
    guard let env = app.commandSystem?.env else { return }
    if let search, sessionID != nil {
      search.retakeKeyboard()
      return
    }
    // The other pane's New Page: its pane is focused and its search opens there.
    if let workspace = app.currentWorkspace { workspace.liveState.focusedOn = inSide ? .secondary : .primary }
    if env.isEmbeddedNewPageSearch(env.modals.modal) { env.modals.dismiss() }
    if env.modals.modal == nil { env.openEmbeddedNewPageSearch(inSide: inSide) }
  }

  /// A parked search (set aside: the other pane's New Page has the session, or a bar is over it) takes no click: a click
  /// on its field or rows is a click on this page (`refocus`), which brings its session here first. Only a press: the
  /// scroll wheel over its rows still scrolls them. Left under Modern (nothing up: a click out, Esc), a press on anything
  /// of its own that takes a press (a chip, a row, its ✕, a button, a link: `LazySearch.takesItsOwnPress`) brings it
  /// back first and then is that control's, as with the search in: a chip comes back flipped, a row opens. The field and
  /// the glass only bring it back. Parked for the other pane's New Page, or under another bar, as before.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, let hit = super.hitTest(point) else { return nil }
    if sessionID == nil, let search, hit !== self, hit.isDescendant(of: search), Self.isPress(NSApp.currentEvent) {
      return search.takesItsOwnPress(hit) && backForItsControl() ? hit : self
    }
    return hit
  }

  /// Left under Modern: the search comes back for a press on its control (`hitTest`); true once it's this page's again
  /// (also on a second hit test of the same press, its session still on its way here).
  private func backForItsControl() -> Bool {
    guard let env = app.commandSystem?.env, env.shortcuts.mappingMode == .modern, env.context.miniWindowTabID == nil,
          let tabID else { return false }
    if env.modals.modal == nil { refocus() }
    guard env.isEmbeddedNewPageSearch(env.modals.modal), case .lazySearch(let request)? = env.modals.modal else { return false }
    return request.newPageID == tabID
  }

  /// A chip at rest: the search comes in (`refocus`) and the chip acts on it, as the bar's own chip does.
  private func restChip(_ act: @escaping (LazySearchModel) -> Void) -> () -> Void {
    { [weak self] in
      guard let self else { return }
      self.refocus()
      guard let system = self.app.commandSystem, system.env.isEmbeddedNewPageSearch(system.env.modals.modal),
            let model = system.currentLazySearchModel else { return }
      act(model)
    }
  }

  private static func isPress(_ event: NSEvent?) -> Bool {
    guard let event else { return false }
    return [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
  }

  // MARK: Layout

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let scale = window?.backingScaleFactor ?? 2
    let area = CGRect(x: 0, y: topInset, width: bounds.width, height: max(0, bounds.height - topInset))
    guard area.width > 0, area.height > 0 else { return }
    typing = searchIsTyping
    glass?(true)
    // The blur not in yet: the glass lies on the sharp picture meanwhile, its tint raised.
    let pending = frostPending?() ?? false
    // Rows reveal and retract from the field on fastSnap; nothing moves on the first layout or under Reduce Motion
    // (design rule M7: the rows' own views come and go at once there).
    // A mode coming or going changes the rows at once, as the field (`LazySearch.bounceIntoMode`).
    let motion: Animation? = laidOut && !Motion.reduceMotion && !layOutAtOnce ? Motion.fastSnap : nil
    laidOut = true
    layOutAtOnce = false

    let column = spec.columnWidth(in: area.width)
    // The well in its card, and the rows' width: the column and the overhang each side, centered under the field (shrunk
    // first in a narrow pane).
    let wellWidth = spec.wellWidth(column: column)
    let listWidth = spec.listWidth(column: column, in: area.width)
    let fieldHeight = spec.fieldHeight
    // The tour's line over the field, else the answer strip.
    let line = sessionID == nil ? nil : app.hints?.lazySearchLine
    let answerHeight = line == nil ? placeAnswer(width: wellWidth) : hideAnswer()
    let lineRoom = line == nil ? 0 : Self.tourLineHeight + Self.tourLineGap + spec.fieldPad + 16
    let answerRoom = answerHeight > 0 ? answerHeight + 16 : lineRoom
    var top = spec.fieldTop(in: area)
    if answerRoom > 0 { top = max(top, area.minY + answerRoom) }
    top = min(top, area.maxY - fieldHeight - 12)
    let pad = NewPageSearchLook.Spec.pad
    search?.embeddedListGap = spec.listGap
    search?.embeddedListRoom = max(0, area.maxY - 24 - (top + fieldHeight + spec.listGap) - pad)
    search?.embeddedHeaderInset = (listWidth - wellWidth) / 2
    let frames = spec.frames(in: area, barHeight: search?.fittingHeight ?? fieldHeight, top: top)
    let barFrame = frames.bar
    let fieldRect = frames.well
    if let search {
      LayerMotion.set(search, frame: barFrame, animation: motion)
      search.isHidden = false
    }
    // The field at rest, before any session: the field with its placeholder, the magnifier and the two chips where the
    // bar draws them (`LazySearch.headerIconX`, `headerFieldX`, `placeChips`; the field by its alignment rect, as the
    // bar's), so the first click moves nothing.
    let atRest = search == nil
    restField.isHidden = !atRest
    restIcon.isHidden = !atRest
    let inset = (listWidth - wellWidth) / 2
    let headerWidth = barFrame.width - 2 * inset
    let showsTab = atRest && LazySearch.newPageShowsTab(headerWidth: headerWidth)
    let showsSide = atRest && LazySearch.newPageShowsModifiers(headerWidth: headerWidth)
    restTab.isHidden = !showsTab
    restSide.isHidden = !showsSide
    if atRest {
      restTab.show(token: "tab", word: LazySearchModel.tabHint(for: .filter(.command)), down: false, tint: nil, locked: false,
                   appearance: appearance, scale: scale)
      restSide.show(token: LazySearch.chipToken(.side), word: LazySearchModifiers.side.shortText, down: false, tint: nil,
                    locked: false, appearance: appearance, scale: scale)
      let chips = [restTab, restSide].filter { !$0.isHidden }
      let fieldEnd = chips.isEmpty ? fieldRect.maxX - 12
        : barFrame.minX + LazySearch.placeChips(chips, end: LazySearch.chipsEnd(clipWidth: barFrame.width, inset: inset),
                                                headerY: 0, headerHeight: fieldHeight, origin: barFrame.origin, scale: scale)
      DewType.track(restField, spec.fontSize)
      restField.textColor = Self.ink(NewPageSearchContrast.secondaryInk)
      // The model's own placeholder: an incognito page's says nothing of asking (Ask Dew is off there).
      let incognito = tab.map { app.runtime.isPrivate($0) } ?? false
      restField.stringValue = incognito ? LazySearchModel.privatePlaceholder : LazySearchModel.defaultPlaceholder
      let h = ceil(restField.intrinsicContentSize.height)
      let x = barFrame.minX + LazySearch.headerFieldX(inset: inset) - LazySearch.fieldPullback
      restField.frame = Pixel.origin(restField.frame(forAlignmentRect: CGRect(x: x, y: fieldRect.midY - h / 2,
                                                                               width: max(0, fieldEnd - x), height: h)),
                                     scale: scale)
      if let drawn = IconGlyph.draw(.symbol("magnifyingglass"), .init(color: .labelColor, fontSize: 20, weight: .medium, size: 20, height: 20),
                                    cache: nil, offline: false, appearance: appearance, scale: scale) {
        drawn.apply(to: restIcon)
        restIcon.frame = drawn.frame.offsetBy(dx: barFrame.minX + Pixel.round(LazySearch.headerIconX(inset: inset), scale: scale),
                                              dy: Pixel.round(fieldRect.midY - 10, scale: scale))
      }
    }
    let listShown = (search?.fittingHeight ?? fieldHeight) > fieldHeight + 1
    // The glass: the field card round the well and the rows' card under it, 8 round the rows, the overhang past it each side.
    let cards = spec.cards(field: fieldRect, bar: barFrame, rowsShown: listShown)
    fieldCard = place(card: fieldCard, at: cards.field, radius: 18, motion: motion)
    rowsCard = place(card: rowsCard, at: cards.rows, radius: 18, motion: motion)
    // The carved well: the concave recipe in the field's card.
    let slice = well ?? {
      let slice = CardSlice()
      well = slice
      return slice
    }()
    addSubview(slice, positioned: .above, relativeTo: fieldCard)
    slice.frame = fieldRect
    slice.show(SidebarRow.CardEdges(top: true, bottom: true, tinted: true, shift: -(FolderMetrics.indent - FolderMetrics.cardInset)),
               palette: app.palette)
    // The answer strip over the field's card, on glass of its own.
    if let answer, answerHeight > 0 {
      let frame = CGRect(x: fieldRect.minX, y: fieldRect.minY - spec.fieldPad - 8 - answerHeight, width: wellWidth, height: answerHeight)
      answer.frame = frame
      answer.isHidden = false
      answerCard = place(card: answerCard, at: frame.insetBy(dx: -spec.fieldPad, dy: -4), radius: 14, motion: nil)
    } else {
      answerCard = place(card: answerCard, at: nil, radius: 14, motion: nil)
    }
    placeTourLine(line, over: cards.field)
    // The side tip, for the session shown: beside its row, or over the field's card where the answer isn't.
    sideTips.follow(sessionID == nil ? nil : search)
    sideTipPlace = sessionID == nil || search == nil ? nil
      : .init(bar: barFrame, glassEdge: (cards.rows ?? cards.field).maxX, room: area, over: .clear(of: cards.field),
              overTaken: answerHeight > 0)
    sideTips.place(sideTipPlace)
    updateTypingFrost()
    applyGlass(pending: pending, appearance: appearance, dark: dark)
    // Order: the glass, the well, then the bar, the answer and the tour's line over them.
    if let search { addSubview(search, positioned: .above, relativeTo: nil) }
    if let answer { addSubview(answer, positioned: .above, relativeTo: search) }
    if let tourLine { addSubview(tourLine, positioned: .above, relativeTo: nil) }
    sideTips.bringToFront()
  }

  /// The side tip again where it was last placed (the tip wanted changed, or its row moved).
  private func placeSideTip() { sideTips.place(sideTipPlace) }

  /// The tour's line's height and its gap over the field's card (`ModalHintPill.lineHeight`, as over the floating bar).
  static let tourLineHeight: CGFloat = 40
  static let tourLineGap: CGFloat = 6

  /// The tour's line over the field's card, the card's width, taking no clicks; it comes up and fades in over 0.2 s as
  /// over the floating bar, so the ask moving from the tour's card to here reads as one move. Gone with the session.
  private func placeTourLine(_ line: String?, over card: CGRect) {
    if line != tourLineText {
      tourLine?.removeFromSuperview()
      tourLine = nil
      tourLineText = line
      if let line {
        let pill = ModalSearchList.HintPill(app: app, hint: .init(title: line, showAfter: 0, fadeInDuration: 0.2))
        pill.takesClicks = false
        ViewAnchors.tag(pill, "lazySearch.tourLine")
        addSubview(pill)
        tourLine = pill
      }
    }
    tourLine?.frame = CGRect(x: card.minX, y: card.minY - Self.tourLineGap - Self.tourLineHeight, width: card.width,
                             height: Self.tourLineHeight)
  }

  /// No answer strip while the tour's line has its place: 0.
  private func hideAnswer() -> CGFloat {
    answer?.isHidden = true
    return 0
  }

  /// The glass's tints for this picture and appearance: at rest over the clear picture's blur (`NewPageSearchContrast.tint`),
  /// and while typing over the frosted page (`typingTint`, the picture's color a step up), the page's blur and wash inside
  /// each card, and the highlighted row's face on the tint it's on.
  private func applyGlass(pending: Bool, appearance: NSAppearance, dark: Bool) {
    let background = app.palette.background.rgba(for: appearance)
    let opaque = RGBA(r: background.r, g: background.g, b: background.b)
    let picture = backdropLook?()
    let rest = picture.map { NewPageSearchContrast.tint(on: $0, background: opaque, dark: dark, pending: pending) }
      ?? NewPageSearchContrast.Tint(color: opaque, opacity: NewPageSearchContrast.start(dark: dark))
    // The typing frost's wash, the picture's own color, and the card's lifted tint over it, solved in dark over the
    // picture under the cards only (their real frames in this pane).
    let wash = picture.map { NewPageSearchContrast.pictureWash(on: $0, dark: dark) }
    let cards = [fieldCard, rowsCard, answerCard].compactMap { $0?.frame }.reduce(CGRect.null) { $0.union($1) }
    let typed = picture.flatMap { look in
      wash.map {
        NewPageSearchContrast.typingTint(on: look, wash: $0, dark: dark, pending: pending, size: bounds.size,
                                         cards: cards.isNull ? nil : cards)
      }
    } ?? rest
    func color(_ t: NewPageSearchContrast.Tint, alpha: Double) -> NSColor { NSColor(red: t.color.r, green: t.color.g, blue: t.color.b, alpha: alpha) }
    let washColor = wash.map { NSColor(red: $0.r, green: $0.g, blue: $0.b, alpha: TypingFrost.washOpacity) }
    // Every card frosts the picture under it.
    let blur = pending ? nil : glassFrost?()
    for card in [fieldCard, rowsCard, answerCard].compactMap({ $0 }) {
      let frame = card.frame
      card.pageGlass = EmbossedCard.PageGlass(frost: blur?.image, frostFrame: blur.map { $0.box.offsetBy(dx: -frame.minX, dy: -frame.minY) } ?? .zero,
                                              tint: color(rest, alpha: rest.opacity), wash: washColor,
                                              typingTint: color(typed, alpha: typed.opacity))
    }
    search?.embeddedRowBackground = color(frostShown ? typed : rest, alpha: 1)
  }

  /// Shows `card` at `frame` (made when first needed), or takes it away for nil.
  private func place(card: EmbossedCard?, at frame: CGRect?, radius: CGFloat, motion: Animation?) -> EmbossedCard? {
    guard let frame else {
      card?.removeFromSuperview()
      return nil
    }
    let shown = card ?? {
      let made = EmbossedCard(app: app)
      made.overPage = true
      made.setTyping(frostShown, animation: nil)
      addSubview(made, positioned: .below, relativeTo: nil)
      return made
    }()
    shown.cornerRadius = radius
    if shown.superview == nil { addSubview(shown, positioned: .below, relativeTo: nil) }
    if card == nil { shown.frame = frame } else { LayerMotion.set(shown, frame: frame, animation: motion) }
    return shown
  }

  /// The on-Mac answer's strip for this session (`LazySearchAnswerAboveBar`, plain): its height at `width`, 0 for none.
  private func placeAnswer(width: CGFloat) -> CGFloat {
    guard let search, let sessionID, let system = app.commandSystem, search.model.answerAboveBar != nil else {
      answer?.isHidden = true
      return 0
    }
    let strip = answer ?? {
      let made = LazySearchAnswerAboveBar(app: app, system: system, model: search.model, sessionID: sessionID)
      made.plain = true
      made.changed = { [weak self] in self?.needsLayout = true }
      addSubview(made)
      answer = made
      return made
    }()
    let height = strip.prepare(width: width)
    strip.isHidden = height <= 0
    return max(0, height)
  }
}

extension NewPageSearchHost: CommandBarCommitHost {
  /// For the first-commit record (`CommandBarCommits`): the bar shown in its window, and laid out.
  var commandBarCommitState: (bar: Bool, barLaidOut: Bool) {
    guard let search, search.window != nil, !search.isHiddenOrHasHiddenAncestor else { return (false, false) }
    return (true, !needsLayout && !search.needsLayout)
  }
}
