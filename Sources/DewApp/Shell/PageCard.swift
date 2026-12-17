import AppKit
import DewCore

/// A page card (PaneCards.swift's `PaneCard` + `PaneContent` + `BrowserHostView`, in AppKit): the card's clip, 1 pt inside
/// its outline and concentric with it, and in it the engine's page view, framed at the pane's content frame by the shared
/// `BrowserContainerView`. Ownership of the page view is BrowserHostView's: a page in its fullscreen window or a
/// mini-window belongs to that window's host; otherwise to its pane. A page in the engine's own fullscreen window
/// (WebKit's, `inEngineFullscreenWindow`) stays in its pane, its view holding the engine's placeholder, under the
/// "Playing in full screen" card.
///
/// The page, the card's faint fill under it and its outline over it, the typing ring (PaneCard's `PeekCardEdges`, the same
/// Core Animation view), the toolbar band (`ToolbarBandFillView`, shared), a new page's backdrop (`NewPage`) or the
/// incognito one, the error and popped-out cards, and what's drawn over the page (the comeback picture, slow and stuck
/// pages' cards, the find bar, Dew Agent's overlays, the agents' pointer and marks).
@MainActor
final class PageCard: NSView {
  enum Pane { case main, side }

  private let app: AppState
  private let pane: Pane
  /// The side card fading out on its close (`RootView.hideSideCard`): still drawn, but the pointer goes through it and
  /// VoiceOver doesn't find it. It shows the page it had: a change of its page or band waits for the fade's end
  /// (`held`; else a closed side page turned into New Page's backdrop mid-fade). A closed page's browser has left the
  /// card by then (`TabRuntime.unload` removes its view), so the card fades without it. Set and cleared in the root's
  /// layout pass (a reopen mid-fade) and at the fade's end: both only apply what's stored.
  var leaving = false {
    didSet {
      guard leaving != oldValue, !leaving else { return }
      settle()
    }
  }
  /// What the card's observations read while it holds (`holdsChange`: it's fading out, or about to), shown as the hold
  /// ends (`settle`). Read in the observation flush, before AppKit's layout; applied from stored values only.
  private var held = Held()
  private struct Held {
    var page: PageInputs?
    var band: (tint: PaneToolbarTint, pageID: UUID?)?
    /// Held because the side card no longer shows a page (read in the flush): the root's layout pass fades it next.
    var forLeave = false
    var any: Bool { page != nil || band != nil || forLeave }
  }
  override func viewDidHide() {
    super.viewDidHide()
    // Hidden (at once, or at the fade's end): a hold not ended by a fade ends now (stored values only: the root hides it
    // in its layout pass).
    if !leaving, held.any { settle() }
    if pane == .side {
      visualObserveLater.cancel()
      pauseVisualObservations()
    }
  }
  override func viewDidUnhide() {
    super.viewDidUnhide()
    if pane == .side {
      // Start outside AppKit's layout pass (`viewDidUnhide` can run inside `RootView.layoutShell`).
      visualObserveLater.startSoon { [weak self] in
        guard let self, !self.isHiddenOrHasHiddenAncestor else { return }
        self.resumeVisualObservations()
      }
    }
    // Shown again: the root's next pass places the card, which makes the page it held back while hidden (`attach`).
    superview?.needsLayout = true
  }
  override func hitTest(_ point: NSPoint) -> NSView? { leaving ? nil : super.hitTest(point) }
  /// The log drawer stays over everything drawn for the page (the error page and the page's overlays, which go in under
  /// the cover) and under the cover only, at the page's bottom.
  override func didAddSubview(_ subview: NSView) {
    super.didAddSubview(subview)
    guard subview !== drawerLayer, let coverIndex = subviews.firstIndex(of: cover),
          let drawerIndex = subviews.firstIndex(of: drawerLayer), drawerIndex != coverIndex - 1 else { return }
    addSubview(drawerLayer, positioned: .below, relativeTo: cover)
  }
  override func accessibilityChildren() -> [Any]? { leaving ? [] : super.accessibilityChildren() }
  override func accessibilityHitTest(_ point: NSPoint) -> Any? { leaving ? nil : super.accessibilityHitTest(point) }
  private let container = BrowserContainerView()
  /// BrowserHostView's update and its queued creation, as the window hosts have it (`PageAttach`): a creation queued
  /// for a page goes only while the pane still shows that page.
  private lazy var attach: PageAttach = {
    let attach = PageAttach(container: self.container, role: .pane)
    // Not while the card is hidden (under the sign-in or setup card): no page is made there, and a page loaded under
    // the setup took its live title into the setup's preview ("Login | Figma" for "Figma – Launch site"). Made
    // once the card shows again (`viewDidUnhide`).
    attach.stillShows = { [weak self] tab in self?.liveTab === tab && self?.isHiddenOrHasHiddenAncestor == false }
    return attach
  }()
  /// A new page's backdrop, up under the band (made when first needed).
  private var newPage: NewPage?
  /// The page `applyPage` last showed (nil: none yet, or an empty workspace's New Page).
  private weak var appliedTab: BrowserTab?
  /// `updatePage` wrote the palette for a New Page that joins at the root's layout, and turned `showsWallpaper` on for it
  /// (`NewPage.writePalette`): `showNewPage` takes it back if no New Page came after all.
  private var paletteAhead = false
  /// A page in a mini-window or its fullscreen window: what stands in its place here.
  private var poppedOut: PoppedOutPlaceholder?
  /// A page in the engine's own fullscreen window (WebKit's): "Playing in full screen" over the page's view, which stays
  /// here holding the engine's placeholder, and over what's drawn on it (PaneContent's last layer over `pageOverlays`).
  private var engineFullscreenCard: PoppedOutPlaceholder?
  /// The error page in the page's place (PaneContent's `ErrorPageView`), for the page and its error's code.
  private var errorPage: (tab: ObjectIdentifier, code: Int, view: ErrorPage)?
  /// A new page in incognito (PaneContent's `IncognitoNewPageView`).
  private var incognitoPage: IncognitoNewPage?
  /// Dew's own page (`DewPageView`: dew://unpacked-extensions, dew://acknowledgements), over New Page's backdrop, and
  /// which one it is.
  private var dewPageView: (any DewPageView)?
  /// Its clip, the card's size (`placeDewPage`), there while it is.
  private var dewPageClip: DewPageClip?
  /// Fits it to the card once the window's growth is over (`placeDewPage`).
  private var dewPageSettle: Timer?
  private var dewPageShown: DewPage?
  /// The shown agent page's identity (`ShellExtras.agentPage`): another one is made in its place.
  private var dewPageAgentID: String?
  /// ⌘F's bar over the page's top, under the band, in its clip (`findClip`).
  private var findBar: FindBar?
  /// PaneContent's find bar's `ZStack(alignment: .top)…clipped().padding(.top, topInset)`: the page
  /// below the band, so the bar never shows over the band while it slides. There only while the bar is (or slides out).
  private var findClip: FindBarClip?
  /// A closed bar's clip while its bar slides up under the band; gone at once when another bar comes or the page changes.
  private var leavingFindClip: FindBarClip?
  /// The animation the change being shown came with (the card's observation), for the find bar's slide.
  private var changeMotion: Animation?
  /// "Still waiting for <host>…" over a page that hasn't committed for 20 s (not while it's stuck or crashed).
  private var slowPage: SlowPageOverlay?
  /// PaneContent's `ProtectedVideoBarOverlay` (`.id(tab.id)`): WebKit routing's bar as the shown page's toast.
  private var protectedVideo: ProtectedVideoBarHost?
  /// A stuck or crashed page's cover, over the slow page and under the find bar.
  private var trouble: PageTroubleOverlay?
  /// A freed page's last picture while it comes back, under the slow page and the trouble cover.
  private var comeback: PageComebackOverlay?
  /// Dew Agent's report of the page over the whole card (PaneContent's `page.overlay`), over the trouble cover, under the find
  /// bar; it follows the card's page itself (`ShellExtras.reportLayer`). Without one, an empty view in its place that
  /// never shows, which the overlays above and below it are placed by.
  private let reportLayer: NSView
  /// The log drawer of a server Dew runs for the page's project (PaneContent's `.overlay(alignment: .bottom)`), over
  /// Dew Agent's report.
  private let drawerLayer: DevServerDrawerLayer
  /// "Dew Agent Explains" over the selection, under the report.
  private var explain: (any PageOverlay)?
  /// Magic Previews (⌘-hovered links), over the report.
  private var magicPreview: (any PageOverlay)?
  /// The hovered link's address (`PageLinkPreview`), under the report and Magic Previews.
  private var linkPreview: PageLinkPreview?
  /// The title bar's color over a page until its first load starts (`pageOverlays`' `!startedFirstLoad` fill), over the
  /// page view and under the comeback picture.
  private var prePaint: PrePaintCover?
  private var prePaintObservation: StateObservation?
  /// The lowest of Dew Agent's overlays: the slow page and the trouble cover go under it.
  private var dewAgentFloor: NSView { explain.map { $0 as NSView } ?? reportLayer }
  /// The agent's pointer and target box over the page view, over everything else on the page.
  private var agentCursor: (any PageOverlay)?
  /// What agents point out (`AgentPointOverlay`), under the pointer.
  private var agentPoint: (any PageOverlay)?
  /// "Send to Agent"'s picking over the page view: under the slow and stuck pages' cards and the find
  /// bar, so their buttons still take clicks.
  private var agentPick: (any PageOverlay)?
  /// The page's suggestion lists (PaneCards' `pageOverlays`): logins, then addresses and cards, over the page view.
  private var suggestions: PageSuggestions?
  private var suggestionsTab: UUID?
  /// The agent's marker where the card's edge has no room, Dew Agent's notice and a question's banner, over the pointer.
  private var agentPage: (any PageOverlay)?
  /// An extension controlling the page, where its card's edge has no room for its marker (`ExtensionPageMarkers`).
  private var extensionMarkers: ExtensionPageMarkers?
  /// The page's own cards (its pop-up, its questions, its alerts: `PageCards`) over everything drawn on the page, as the
  /// window's modal layer was, under the band (PaneContent's last overlay, `PageCardsLayer`). Not for a page shown
  /// elsewhere (a mini-window, full screen: its cards are there) or Dew's own pages.
  private let cardsLayer = PageCardsLayerView()
  /// What stands in the page's place while the page is shown elsewhere (`PoppedOutPlaceholder`: the page in a
  /// mini-window, or in the engine's own fullscreen window), in the page's rounded corners as its container clips the
  /// page, and cut back with it behind a Peek. Right under the cover, over the page's view and what's drawn on it;
  /// hidden while it holds nothing.
  private let standIns = StandInClip()
  /// The card in the root's coordinates (`place`), for where the agent's label goes.
  private(set) var cardInRoot: CGRect = .zero
  /// The card's faint fill (white 0.1 at 3 %) under the page, and its outline (primary at 5 %, 1 pt; the typing ring:
  /// the accent, 2 pt, with a 12 % glow) over it.
  private let fill = CardEdges()
  private let outline = CardEdges()
  private var focusCorners: SplitFocusCorners?
  /// The typing halo (PaneCard's `PaneTypingHalo`, the shared `TypingHaloView`): one soft accent glow out from under the
  /// card as typing starts, below everything in the card; nil with another look (`TypingLook`, `DEW_TYPING_LOOK`).
  private let halo: TypingHaloView? = TypingLook.current == .halo ? TypingHaloView() : nil
  private var haloObservation: StateObservation?
  /// What the halo shows, read by its observation (outside layout).
  private var haloInputs = HaloInputs()
  /// The other card in split screen, in this card's space, while the cards sit side by side (PaneCard's `neighbor`): the
  /// halo is cut out over it.
  private var haloAvoid: CGRect?
  /// The toolbar band: the page's top color over the page's top, with its faint divider (PaneCard's `ToolbarBandFill`).
  private let band = ToolbarBandFillView()
  private var bandHeight: CGFloat = 0
  private var bandObservation: StateObservation?
  private var observation: StateObservation?
  private var edgesObservation: StateObservation?
  private var cornerRadius: CGFloat = 0
  private var contentInClip = CGRect.zero
  /// Shell geometry input last applied by `RootView` (`place(...)`): verified by `attachPrimaryImmediately`
  /// before mounting a browser so a layout-changing workspace switch defers to `place()` with zero stale-frame writes.
  private var lastPlacedGeometryInput: ShellGeometry.Input?
  /// While the card shrinks on a motion: the page's frame and container size from before it, which the page keeps
  /// (BrowserContainerView's hold: the page stays at its larger size, clipped as the card closes in, and fits once at
  /// the end). With the container's frame set to its end at once, the page took its smaller size on the first frame
  /// and a strip of card fill showed along its trailing and bottom edges for the slide (seen in an audit).
  private var shrinkHold: (frame: CGRect, size: CGSize, generation: Int)?
  private var shrinkHoldGeneration = 0
  /// The page's frame as last shown without a hold (where a shrink starts from).
  private var lastShownFrame = CGRect.zero
  /// While the band opens or closes: each frame, the page's top at the band's shown edge.
  private var bandLink: CADisplayLink?
  private var bandFollow: (endTop: CGFloat, endBand: CGFloat, until: CFTimeInterval)?

  private func followBand(endTop: CGFloat, endBand: CGFloat, for duration: Double) {
    bandFollow = (endTop, endBand, CACurrentMediaTime() + duration)
    if bandLink == nil {
      let link = displayLink(target: self, selector: #selector(bandTick))
      link.add(to: .main, forMode: .common)
      bandLink = link
    }
  }

  @objc private func bandTick() {
    guard let follow = bandFollow else { bandLink?.invalidate(); bandLink = nil; return }
    if CACurrentMediaTime() >= follow.until {
      bandFollow = nil
      bandLink?.invalidate()
      bandLink = nil
      container.slidePageTop(to: follow.endTop)
      return
    }
    let shown = band.layer?.presentation()?.bounds.height ?? follow.endBand
    container.slidePageTop(to: follow.endTop + (shown - follow.endBand))
  }
  private var contentRadius: CGFloat = 0
  /// How far the card is cut back behind a Peek.
  private var peekInset: CGFloat = 0
  /// A swipe chain under way: the page waits under the landed page's color (`PresentationCoverView`), over the page
  /// and what's drawn on it (each comes in under the cover, which never moves), under the band. Its corners are the
  /// card's (`placeCoverCorners`); on a New Page it shows New Page's backdrop (`coverBackdrop`).
  private let cover = PresentationCoverView()
  private let swipeFrost = NewPage.SwipeFrost()
  private var coverObservation: StateObservation?
  /// What `place` (the root's layout pass) draws from, read outside layout by the card's observations (a read in a
  /// layout pass laid the whole shell out again on every write of it, a page's load progress too, through the
  /// band's tint): the page and its state, the band's tint, the cover's inputs, the typing ring.
  private var page = PageInputs()
  private var tint = PaneToolbarTint(color: .clear, colorScheme: nil) {
    didSet { if oldValue.ink != tint.ink || oldValue.colorScheme != tint.colorScheme { updateFocusCorners() } }
  }
  private var coverInputs = CoverInputs(hold: nil, fades: true, background: nil)
  private var edgeInputs = EdgeInputs(typing: false, accent: nil)
  /// A Peek is open (the root's say, from its own stored state).
  private var peek = false

  /// The page and what the card shows of it (`readPageInputs`).
  private struct PageInputs {
    weak var tab: BrowserTab?
    var isNativePage = true
    var dewPage: DewPage?
    var backdrop: NewPage.Backdrop?
    /// Catch the Raccoon's page: which game it is (`RaccoonGamePage.Identity`: its page, and whether it's private).
    var raccoon: RaccoonGamePage.Identity?
    var incognito = false
    var isFinding = false
    var miniWindow = false
    /// In the shell's fullscreen window (not the engine's own: the page stays here then).
    var fullscreenWindow = false
    /// In the engine's own fullscreen window (WebKit's): the page stays, under the "Playing in full screen" card.
    var engineFullscreenWindow = false
    var pendingDeletion = false
    var error: LoadError?
    var startedFirstLoad = true
    var hasTrouble = false
    var hasComeback = false
    var wantsSlowPage = false
    var hasHoveredLink = false
    var hasProtectedVideo = false
    var hasSuggestions = false
    /// The private side's overlays the page wants now (`ShellExtras.pageOverlays`).
    var overlays: PageOverlayKinds = []
    var hasExplain: Bool { overlays.contains(.explain) }
    var hasAgentPick: Bool { overlays.contains(.agentPick) }
    var hasAgentCursor: Bool { overlays.contains(.agentCursor) }
    var hasAgentPoint: Bool { overlays.contains(.agentPoint) }
    var hasAgentPage: Bool { overlays.contains(.agentPage) }
    var hasExtensionMarker = false
    var titleBar: NSColor?
    weak var extensions: ExtensionsSystem?
    /// The hub's middle: a setup started there over a chat with words draws its own chat here for now
    /// (`ShellExtras.hubLiveChat`), that chat's page kept as it was.
    var hubLiveChat: UUID?
    var away: Bool { miniWindow || fullscreenWindow }
  }

  private struct CoverInputs: Equatable {
    var hold: AppState.PresentationHold?
    var fades: Bool
    var background: NSColor?
  }

  /// What the band's observation compares: its tint and its page.
  private struct BandWatch: Equatable {
    var tint: PaneToolbarTint?
    var pageID: UUID?
  }

  private struct EdgeInputs: Equatable {
    var typing: Bool
    var accent: NSColor?
    var focusAccent: NSColor?
  }

  private struct HaloInputs: Equatable {
    var tabID: UUID?
    var shows = false
    var fieldFocused = false
    var accent: NSColor = .controlAccentColor
    var look = TypingHaloLook.soft
  }

  init(app: AppState, pane: Pane) {
    self.app = app
    self.pane = pane
    reportLayer = AppExtras.shell?.reportLayer(app: app) ?? {
      let none = NSView()
      none.isHidden = true
      return none
    }()
    drawerLayer = DevServerDrawerLayer(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    if let halo {
      // Under the fill and everything else (PaneTypingHalo is the card's ZStack's first child).
      addSubview(halo)
      halo.layer?.zPosition = -10
    }
    layer?.addSublayer(fill.layer)
    addSubview(container)
    if pane == .main {
      app.mainBrowserContainer = container
      app.attachPrimaryBrowserImmediately = { [weak self] tab in
        self?.attachPrimaryImmediately(tab)
      }
    } else {
      app.sideBrowserContainer = container
    }
    container.onHidePreFirstLoadCover = { [weak self] tabID in
      self?.hidePrePaintImmediately(for: tabID)
    }
    addSubview(reportLayer)
    addSubview(drawerLayer, positioned: .above, relativeTo: reportLayer)
    addSubview(band)
    addSubview(cover, positioned: .below, relativeTo: band)
    cover.onHidden = { [weak self] in self?.dropCoverBackdrop() }
    addSubview(cardsLayer, positioned: .above, relativeTo: cover)
    addSubview(standIns, positioned: .below, relativeTo: cover)
    // Over the page and the band: its own layer on top, above the subviews' layers.
    outline.layer.zPosition = 10
    layer?.addSublayer(outline.layer)
    observation = StateObservation(value: { [weak self] in self?.readPage() ?? Reads() }, changed: { [weak self] motion in
      guard let self else { return }
      self.changeMotion = motion
      defer { self.changeMotion = nil }
      self.updatePage(animated: motion != nil)
    })
    page = readPageInputs()
    startVisualObservations()
  }

  private var visualObservationsPaused = false
  private let visualObserveLater = ObserveLater()

  private func startVisualObservations() {
    visualObservationsPaused = false
    coverObservation?.cancel()
    coverObservation = StateObservation(value: { [weak self] in
      self?.readCoverInputs() ?? CoverInputs(hold: nil, fades: true, background: nil)
    }, onChange: { [weak self] next, _ in
      guard let self else { return }
      self.coverInputs = next
      self.updateCover()
    })
    // The band's tint, re-measured from the page while it runs, and the page it's for: laid out again only when it's
    // another tint or another page (a page after another of the same tint is the band's page, so its first re-tint
    // fades, as within a page).
    bandObservation?.cancel()
    bandObservation = StateObservation(value: { [weak self] () -> BandWatch in
      guard let self else { return BandWatch() }
      let tint = self.pane == .main ? PaneToolbarTint.main(self.app, palette: self.app.palette) : PaneToolbarTint.side(self.app, palette: self.app.palette)
      return BandWatch(tint: tint, pageID: self.liveTab?.id)
    }, onChange: { [weak self] next, _ in
      guard let self else { return }
      let nextTint = next.tint ?? self.readTint()
      guard !self.holdsChange() else {
        self.held.band = (nextTint, next.pageID)
        return
      }
      self.tint = nextTint
      self.updateBand(pageID: next.pageID)
    })
    tint = readTint()
    if prePaint != nil || (page.tab != nil && !page.startedFirstLoad) {
      page.titleBar = app.palette.titleBar
      startPrePaintObservation()
    }
    edgesObservation?.cancel()
    edgesObservation = StateObservation(value: { [weak self] in
      self?.readEdgeInputs() ?? EdgeInputs(typing: false, accent: nil)
    }, first: { initial in
      // Launch can restore both pages before their cards are built.
      self.edgeInputs = initial
      self.updateFocusCorners()
    }, onChange: { [weak self] next, _ in
      guard let self else { return }
      self.edgeInputs = next
      self.updateEdges()
    })
    coverInputs = readCoverInputs()
    if halo != nil {
      // A page field changing focus updates the halo independently of the split selection.
      haloObservation?.cancel()
      haloObservation = StateObservation(value: { [weak self] in
        self?.readHaloInputs() ?? HaloInputs()
      }, onChange: { [weak self] next, _ in
        guard let self else { return }
        self.haloInputs = next
        self.updateHalo()
      })
      haloInputs = readHaloInputs()
    }
  }

  private func pauseVisualObservations() {
    guard !visualObservationsPaused else { return }
    visualObservationsPaused = true
    // Keep `coverObservation`, `bandObservation` and `edgesObservation` live so reopening a side card never draws a
    // stale tint, light/dark fade or typing ring; pause only the pre-paint and halo observers while hidden.
    prePaintObservation?.cancel(); prePaintObservation = nil
    haloObservation?.cancel(); haloObservation = nil
  }

  private func resumeVisualObservations() {
    guard visualObservationsPaused else { return }
    visualObservationsPaused = false
    if prePaint != nil || (page.tab != nil && !page.startedFirstLoad) {
      let titleBar = app.palette.titleBar
      page.titleBar = titleBar
      prePaint?.color = titleBar
      startPrePaintObservation()
    }
    if halo != nil {
      haloObservation?.cancel()
      haloObservation = StateObservation(value: { [weak self] in
        self?.readHaloInputs() ?? HaloInputs()
      }, onChange: { [weak self] next, _ in
        guard let self else { return }
        self.haloInputs = next
        self.updateHalo()
      })
      haloInputs = readHaloInputs()
    }
    updateHalo()
  }

  private func startPrePaintObservation() {
    guard prePaintObservation == nil, !visualObservationsPaused else { return }
    prePaintObservation = StateObservation(value: { [weak self] in self?.app.palette.titleBar }, onChange: { [weak self] next, _ in
      guard let self else { return }
      self.page.titleBar = next
      self.prePaint?.color = next ?? .clear
    })
  }

  private func stopPrePaintObservation() {
    prePaintObservation?.cancel()
    prePaintObservation = nil
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Whether a change the observations read now waits (`held`): the card is fading out, or it's about to (the side card
  /// shows no page any more: the root fades it in its layout pass, after this flush, and the change applied now would
  /// fade New Page's backdrop or another page's card in its place). In the observation flush: reads the app.
  private func holdsChange() -> Bool {
    if leaving { return true }
    guard pane == .side, !isHidden, window != nil else { return false }
    let rightPanel = app.rightPanel
    let showsPage = rightPanel.showing && rightPanel.width > 0 && !rightPanel.showHover && PaneToolbarTint.sideShowsPage(app)
    guard !showsPage else { return false }
    held.forLeave = true
    // The root lays out (its shell state changed with this), and fades the card or, shown after all, ends the hold
    // (`place`).
    superview?.needsLayout = true
    return true
  }

  /// Ends a hold: what the observations read meanwhile is what the card shows now. Stored values only (also from the
  /// root's layout pass: a reopen mid-fade).
  private func settle() {
    let held = self.held
    self.held = Held()
    if let page = held.page {
      self.page = page
      applyPage(animated: false)
    }
    if let band = held.band {
      tint = band.tint
      updateBand(pageID: band.pageID)
    }
  }

  override var isFlipped: Bool { true }

  /// The pane's page as the app has it now: read only outside layout (`page.tab` is what's shown).
  private var liveTab: BrowserTab? { pane == .main ? app.displayedPrimaryTab : app.displayedSecondaryTab }

  private func readTint() -> PaneToolbarTint {
    pane == .main ? PaneToolbarTint.main(app, palette: app.palette) : PaneToolbarTint.side(app, palette: app.palette)
  }

  private func readCoverInputs() -> CoverInputs {
    let hold = app.presentationHold
    let fades = app.presentationRevealFades
    // Only subscribe to `palette.background` while a presentation hold without its own cover color is active.
    let background: NSColor? = (hold != nil && hold?.cover == nil) ? app.palette.background : nil
    return CoverInputs(hold: hold, fades: fades, background: background)
  }

  /// Follow the selected pane independently of typing. A side panel or a drag target
  /// can occupy the same space as a Side Page. Main can be empty after unloading.
  private func readEdgeInputs() -> EdgeInputs {
    let typing = TypingLook.current == .ring && isTyping
    var inputs = EdgeInputs(typing: typing, accent: typing ? app.palette.accent : nil)
    guard app.splitScreenShowsSideTab, app.displayedSecondaryTab != nil, pane == .side || app.displayedPrimaryTab != nil,
          app.signInIntro == nil, app.currentWorkspace?.liveState.focusedOn == (pane == .side ? .secondary : .primary)
    else { return inputs }
    inputs.focusAccent = pane == .side && app.palette.setting != .magic ? app.palette.accentAlt : app.palette.accent
    return inputs
  }

  /// PaneTypingHalo's reads, in its order: the look's setting and pane first, then the field's focus.
  /// Always keep `fieldFocused` tracked so disabling/re-enabling the indicator or switching split-pane focus never
  /// resets `TypingHaloView.wasFocused` and triggers a false pulse; skip `palette.accent` / `resolvedColorScheme` when
  /// not showing (preserving the last look/accent while a pulse fades out) so non-focused panes never wake on Magic
  /// palette flips.
  private func readHaloInputs() -> HaloInputs {
    let tab = liveTab
    var i = HaloInputs()
    i.tabID = tab?.id
    let showsIndicator = app.showsTypingIndicator
    let shows = showsIndicator && Self.isFocusedPane(tab)
    i.shows = shows
    // A video holding the plain keys shows as a field being typed in does.
    i.fieldFocused = tab.map { $0.liveState.displaysEditableFocused || $0.liveState.videoHasKeys } == true
    if shows {
      i.accent = app.palette.accent
      i.look = TypingHaloLook.look(for: app.palette.resolvedColorScheme)
    } else {
      i.accent = haloInputs.accent
      i.look = haloInputs.look
    }
    return i
  }

  /// PaneCard's `isFocusedPane`: the page's pane is the workspace's focused one.
  private static func isFocusedPane(_ tab: BrowserTab?) -> Bool {
    guard let tab, let ws = tab.workspace else { return false }
    return (ws.liveState.focusedOn == .secondary) == tab.displayInSideView
  }

  /// The halo from stored values (also from `place`, in the root's layout pass: no app reads).
  private func updateHalo() {
    guard let halo else { return }
    let i = haloInputs
    halo.update(tabID: i.tabID, shows: i.shows, fieldFocused: i.fieldFocused, color: i.accent.cgColor(in: effectiveAppearance),
                look: i.look, cornerRadius: cornerRadius, inset: peekInset, avoid: haloAvoid)
  }

  /// What `applyPage` shows, read from the app (outside layout).
  private func readPageInputs() -> PageInputs {
    var p = PageInputs()
    p.tab = liveTab
    p.incognito = app.palette.incognito
    p.titleBar = app.palette.titleBar
    p.extensions = app.commandSystem?.extensions
    if pane == .main { p.hubLiveChat = AppExtras.shell?.hubLiveChat(app, over: p.tab?.id) }
    p.backdrop = NewPage.backdrop(for: p.tab, incognito: p.incognito, liveChat: p.hubLiveChat != nil)
    guard let tab = liveTab else { return p }
    p.isNativePage = tab.isNativePage
    p.dewPage = tab.dewPage
    if p.dewPage == .catchTheRaccoon { p.raccoon = .init(tab: tab.id, isPrivate: app.runtime.isPrivate(tab)) }
    let live = tab.liveState
    p.isFinding = live.isFinding
    p.miniWindow = live.miniWindowID != nil
    p.fullscreenWindow = live.inFullscreenWindow && !live.inEngineFullscreenWindow
    p.engineFullscreenWindow = live.inEngineFullscreenWindow
    p.pendingDeletion = live.pendingDeletion
    p.error = live.loadError
    p.startedFirstLoad = live.startedFirstLoad
    p.hasTrouble = live.trouble != nil
    p.hasComeback = live.comeback != nil
    p.wantsSlowPage = live.currentSlowPage != nil
    p.hasHoveredLink = live.hoveredLinkURL != nil
    p.hasProtectedVideo = live.protectedVideoBar != nil
    let passwords = app.passwords
    p.hasSuggestions = passwords?.controller.suggestions[tab.id] != nil
      || passwords?.autofill?.controller.suggestions[tab.id] != nil
    p.overlays = AgentOverlays.kinds(tab).union(AppExtras.shell?.pageOverlays(app: app, tab: tab) ?? [])
    // A page in a mini-window: its mini-window draws these (`MiniWindowRoot`), not the pane it left.
    if p.miniWindow { p.overlays.subtract([.agentPoint, .agentPage]) }
    p.hasExtensionMarker = ExtensionPageMarkers.shows(tab.id)
    return p
  }

  override func removeFromSuperview() {
    if pane == .main, app.mainBrowserContainer === container {
      app.attachPrimaryBrowserImmediately = nil
    }
    super.removeFromSuperview()
  }

  /// Synchronously attaches `tab`'s browser view inside `AppState.refreshDisplayedTabs` right before
  /// `syncEngineVisibility()`, mirroring `PaneCards.swift`'s `attachPrimaryBrowserImmediately` so Chromium receives
  /// `WasShown` with `_hostView.window != nil` in the exact same turn and commits in Frame N.
  private func attachPrimaryImmediately(_ tab: BrowserTab) {
    guard pane == .main, !holdsChange(), let root = superview, window != nil,
          !isHiddenOrHasHiddenAncestor, AppExtras.shell?.hubLiveChat(app, over: app.displayedPrimaryTab?.id) == nil,
          shrinkHold == nil, !contentInClip.isEmpty, peekInset == 0,
          let placed = lastPlacedGeometryInput,
          placed == ShellGeometry.Input(app: app, size: root.bounds.size),
          !tab.liveState.pendingDeletion, !tab.isNewPage, tab.dewPage == nil,
          !tab.liveState.isDiscarded, !tab.liveState.isCrashed,
          tab.liveState.trouble == nil, tab.liveState.comeback == nil,
          tab.liveState.miniWindowID == nil, !tab.liveState.inFullscreenWindow,
          tab.liveState.loadError == nil,
          app.runtime.browser(for: tab) != nil else { return }
    if container.isHidden { container.isHidden = false }
    if !tab.liveState.startedFirstLoad {
      page.tab = tab
      page.startedFirstLoad = false
      page.titleBar = app.palette.titleBar
      startPrePaintObservation()
      showPrePaint(tab)
    }
    attach.update(tab, runtime: app.runtime, owned: true, frame: contentInClip, containerSize: bounds.size, animated: false) { b in
      self.lastShownFrame = self.contentInClip
      let shown = self.app.runtime.shownView(for: tab) ?? b.view
      SwitchCost.measure("pane.show") {
        self.container.show(shown, frame: self.contentInClip, containerSize: self.bounds.size, animated: false)
      }
    }
  }

  /// Lays the card out (PaneCard's frame maths): `card` and `content` in the root's coordinates; `peek`, a Peek is open.
  /// Called in the root's layout pass: reads only what the card stored.
  /// `neighbor`: the other card in the root's coordinates while the two sit side by side (the halo is cut out over it).
  func place(card: CGRect, content: CGRect, cornerRadius: CGFloat, band: CGFloat, peek: Bool, motion: Animation?,
             neighbor: CGRect? = nil, geometryInput: ShellGeometry.Input? = nil) {
    if let geometryInput { lastPlacedGeometryInput = geometryInput }
    let peekChanged = self.peek != peek
    self.peek = peek
    let inset: CGFloat = cornerRadius > 0 ? ShellGeometry.cardOutlineInset : 0
    // `ShellGeometry.cardClip`, as PaneCard: finite for any card, even one narrower than its outline (a window dragged to
    // its smallest; `CGRect.null` put the page at x = −∞).
    let (clip, inClip) = ShellGeometry.cardClip(card: card, content: content, inset: inset)
    let oldTop = contentInClip.minY, oldBand = bandHeight
    contentInClip = inClip
    contentRadius = max(0, cornerRadius - inset)
    bandHeight = band
    cardInRoot = card
    self.cornerRadius = cornerRadius
    LayerMotion.set(self, frame: CGRect(x: clip.minX, y: clip.minY, width: max(0, clip.width), height: max(0, clip.height)),
                        animation: motion)
    // Its insides move with it, on the same curve, every frame inside the card together.
    let inside = CGRect(origin: .zero, size: CGSize(width: max(0, clip.width), height: max(0, clip.height)))
    let before = (frame: shrinkHold?.frame ?? lastShownFrame, size: shrinkHold?.size ?? container.frame.size)
    if let motion = AnimationPolicy.app(motion), before.size.width > 0, before.size.height > 0,
       inside.width < before.size.width - 0.5 || inside.height < before.size.height - 0.5 {
      shrinkHoldGeneration &+= 1
      let generation = shrinkHoldGeneration
      shrinkHold = (before.frame, before.size, generation)
      DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration) { [weak self] in
        guard let self, self.shrinkHold?.generation == generation else { return }
        self.shrinkHold = nil
        self.applyPage(animated: false)
      }
    } else if (motion == nil && !LayerMotion.leavesMotionsRunning) || inside.width > before.size.width + 0.5
                || inside.height > before.size.height + 0.5 {
      // A direct change, or the card growing again (a growing card fits at once): no hold. A plain change under a motion
      // still running (`LayerMotion.leavesMotionsRunning`: a divider drag just after it crossed the panel's minimum) keeps
      // the hold till that motion ends (the timer above), so the page doesn't show short of a card still moving to it.
      shrinkHold = nil
    }
    // Behind a Peek the page's cut-back mask (`PeekCutBackMask`) takes the container's new bounds at once as its frame
    // changes, while the container's own slide plays out on the layer: on a ⌘→ open it cut the held page to its narrow
    // end on the first frame, and the card's ground showed in a strip under the Peek's blur. So it moves with the
    // container, from its old frame on the same motion (the additive Peek spring goes on under it).
    let cutBackBefore = container.layer?.mask?.frame
    LayerMotion.set(container, frame: inside, animation: motion)
    if let mask = container.layer?.mask, let cutBackBefore, mask.frame != cutBackBefore {
      let end = mask.frame
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      mask.frame = cutBackBefore
      CATransaction.commit()
      LayerMotion.set(mask, frame: end, animation: motion)
    }
    // Behind a Peek its edges close in by a gutter on the Peek's spring (PaneCard's `peekInset`): the page's view and the
    // band by their own masks (shared, `BrowserContainerView.cutBack`, `ToolbarBandFillView.cutBack`), the fill and the
    // outline here, the new page with them.
    let peekInset = peek ? ShellGeometry.margin : 0
    let peekMotion = peekInset != self.peekInset ? AnimationPolicy.app(.spring(response: PeekSpring.response, dampingFraction: PeekSpring.dampingFraction)) : motion
    self.peekInset = peekInset
    newPage?.place(inside.insetBy(dx: peekInset, dy: peekInset), cornerRadius: contentRadius, animation: peekMotion)
    newPage?.searchTopInset = bandHeight
    // Update `fill`'s border outset BEFORE `fill.place` (preserving Peek/resize springs), and update `outline` AFTER
    // `outline.place` so `sizeMotionEnds` is already armed before `restingHidden` schedules its hide delay.
    updateFillEdge()
    fill.place(inside.insetBy(dx: peekInset, dy: peekInset), animation: peekMotion)
    outline.place(inside.insetBy(dx: peekInset, dy: peekInset), animation: peekMotion)
    updateOutlineEdge()
    focusCorners?.place(in: inside, radius: contentRadius, motion: motion)
    if peekChanged { updateFocusCorners() }
    if let halo {
      // The clip's size, at the card's place (PaneTypingHalo's frame); the other card in its space.
      LayerMotion.set(halo, frame: inside, animation: motion)
      haloAvoid = neighbor.map { $0.offsetBy(dx: -clip.minX, dy: -clip.minY) }
      updateHalo()
    }
    container.cutBack(by: peekInset, cornerRadius: contentRadius)
    LayerMotion.set(standIns, frame: inside.insetBy(dx: peekInset, dy: peekInset), animation: peekMotion)
    standIns.layer?.cornerRadius = contentRadius
    LayerMotion.set(reportLayer, frame: inside, animation: motion)
    LayerMotion.set(drawerLayer, frame: inside.insetBy(dx: peekInset, dy: peekInset), animation: peekMotion)
    LayerMotion.set(cardsLayer, frame: inside, animation: motion)
    cardsLayer.layer?.cornerRadius = contentRadius
    (reportLayer as? any PageReportOverlay)?.cutBack(peekInset, cornerRadius: contentRadius, animation: peekMotion)
    // PaneCard's `PixelHeight`: whole pixels, rounded up (a hair under one is that one), so the divider sits on a row.
    let pixel = window?.backingScaleFactor ?? 2
    let bandPixels = max(0, (bandHeight * pixel - 0.01).rounded(.up) / pixel)
    LayerMotion.set(self.band, frame: CGRect(x: 0, y: 0, width: inside.width, height: bandPixels), animation: motion)
    // Its fills and divider on the same curve (the divider rides the band's edge as it opens or closes).
    for (layer, frame) in self.band.insideFrames(at: CGSize(width: inside.width, height: bandPixels)) {
      LayerMotion.set(layer, frame: frame, animation: motion)
    }
    // Its clip (the cut-back mask it keeps, the pane's size: `ToolbarBandFillView.cutBack`) moves on the same curve.
    // The band's frame moves on the render server, so a mask set at its end size at once cut the band short of the
    // card's edge while the card slid (a test caught the page 307 pt past the band as the sidebar opened).
    if let mask = self.band.layer?.mask {
      let inset = mask.frame.origin
      LayerMotion.set(mask, frame: CGRect(x: inset.x, y: inset.y, width: max(0, inside.width - 2 * inset.x),
                                              height: max(0, inside.height - 2 * inset.y)), animation: motion)
    }
    // The page's top rides the band's edge (PaneCard's `PageTopProbe` → `slidePageTop`): entering or leaving focus mode
    // it moves on the band's frames instead of jumping to its end on the first (an audit: a 40 pt jump).
    let topMoves = contentInClip.minY - oldTop
    if let motion = AnimationPolicy.app(motion), abs(topMoves) > 0.5, abs(topMoves - (bandHeight - oldBand)) < 0.5 {
      followBand(endTop: contentInClip.minY, endBand: bandPixels, for: motion.duration)
    }
    // What's drawn over or instead of the page moves with the card on the same curve; the stand-ins cut back behind a
    // Peek take its spring. `updatePage` then finds each where it goes.
    let cut = contentInClip.insetBy(dx: peekInset, dy: peekInset)
    let moving: [(NSView?, CGRect, Animation?)] = [
      (poppedOut, standInFrame, peekMotion), (engineFullscreenCard, standInFrame, peekMotion),
      (errorPage?.view, cut, peekMotion),
      (incognitoPage, inside.insetBy(dx: peekInset, dy: peekInset), peekMotion),
      (findClip, Self.findClipFrame(inside, band: bandHeight), motion),
      (leavingFindClip, Self.findClipFrame(inside, band: bandHeight), motion),
      (findBar, CGRect(x: 0, y: 0, width: inside.width, height: findBar?.height ?? FindBar.height), motion),
      (comeback, contentInClip, motion), (slowPage, contentInClip, motion), (trouble, contentInClip, motion),
      (explain, contentInClip, motion), (magicPreview, contentInClip, motion), (linkPreview, contentInClip, motion),
      (prePaint, inside.insetBy(dx: peekInset, dy: peekInset), peekMotion), (agentCursor, contentInClip, motion),
      (agentPoint, contentInClip, motion), (suggestions, contentInClip, motion), (agentPage, inside, motion),
      (extensionMarkers, inside, motion),
      (agentPick, contentInClip, motion),
    ]
    for case let (view?, frame, animation) in moving { LayerMotion.set(view, frame: frame, animation: animation) }
    // Dew's own page keeps its size and is cut back behind a Peek (`peekCutBack`: a clip, on the Peek's spring).
    if let dewPageView, let dewPageClip {
      LayerMotion.set(dewPageClip, frame: inside, animation: motion)
      placeDewPage(dewPageView, in: inside.size, animation: motion)
      dewPageView.setTopInset(bandHeight, animation: motion)
      dewPageView.cut(inset: peekInset, radius: contentRadius, animation: peekMotion)
    }
    // The color and click target start below the band. The wallpaper fills the entire card.
    let coverFrame = CGRect(x: 0, y: bandHeight, width: inside.width, height: max(0, inside.height - bandHeight))
    LayerMotion.set(cover, frame: coverFrame, animation: motion)
    placeCoverCorners()
    placeCoverBackdrop(animation: peekMotion)
    updateCover()
    // Held for a fade the root didn't start (it shows the card after all): what was read is shown now (stored).
    if !leaving, held.any { settle() }
    updateBand(pageID: self.band.pageID)
    topBeforePlace = oldTop
    applyPage(animated: motion != nil)
    topBeforePlace = nil
  }

  /// PaneContent's `PresentationCover`: shown at once while a swipe chain holds the page, in the landed page's color (its
  /// background without one); it goes on a 0.12 s fade when the chain settles, at once for a click or key or with Reduce Motion.
  /// The landed pane's own backdrop, plain or frosted, goes over that color when it has one.
  private func updateCover() {
    let background = coverInputs.background
    let color = coverInputs.hold.map { hold -> NSColor in
      hold.cover?.nsColor ?? background.flatMap { NSColor(cgColor: $0.cgColor(in: effectiveAppearance)) } ?? .windowBackgroundColor
    }
    // Chosen as the cover comes or changes, kept as it fades.
    if let hold = coverInputs.hold { showCoverBackdrop(pane == .main ? hold.mainBackdrop : hold.sideBackdrop) }
    cover.update(color: color, fade: coverInputs.fades && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
  }

  /// One stand-in per chain. The picture can turn frosted or plain on successive landings without
  /// ever hiding the cover. Keep the last landing through the fade, then drop it with the cover.
  private var coverBackdrop: NewPage?

  private func showCoverBackdrop(_ kind: NewPage.Backdrop?) {
    // The band is just the old page's fill and divider. The controls stay above the card.
    if band.isHidden != (kind != nil) { band.isHidden = kind != nil }
    guard let kind else {
      if let view = coverBackdrop, !view.isHidden { view.isHidden = true }
      return
    }
    let view = coverBackdrop ?? {
      let view = NewPage(app: app, swipeFrost: swipeFrost, standIn: true)
      view.isHidden = true
      cover.addSubview(view)
      coverBackdrop = view
      return view
    }()
    let frosted = kind == .frosted
    guard view.isHidden || view.frosted != frosted else { return }
    view.frosted = frosted
    view.isHidden = false
    placeCoverBackdrop(animation: nil)
  }

  /// Where the card's own New Page lies (`showNewPage`, `place`), so the stand-in's picture or gradient lines up with it.
  private func placeCoverBackdrop(animation: Animation?) {
    guard let view = coverBackdrop, !view.isHidden else { return }
    let frame = cover.convert(CGRect(origin: .zero, size: bounds.size).insetBy(dx: peekInset, dy: peekInset), from: self)
    view.place(frame, cornerRadius: contentRadius, animation: animation)
  }

  /// The cover is out of sight (its fade ended): the stand-in goes with its picture or gradient.
  private func dropCoverBackdrop() {
    band.isHidden = false
    coverBackdrop?.removeFromSuperview()
    coverBackdrop = nil
  }

  /// The cover's corners: the card's content corners at its bottom, and at its top too with no band over it (the band
  /// rounds its own). Set in the root's layout pass with the cover's frame: its background and what's in it take them, no mask.
  /// Two device pixels tighter than the card's curve: the page under it is rounded to the card's, and on the same curve
  /// its soft edge showed through the cover's, a one-pixel fringe of the held page's color.
  private func placeCoverCorners() {
    guard let layer = cover.layer else { return }
    let flipped = layer.contentsAreFlipped()
    let top: CACornerMask = flipped ? [.layerMinXMinYCorner, .layerMaxXMinYCorner] : [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
    let bottom: CACornerMask = flipped ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner] : [.layerMinXMinYCorner, .layerMaxXMinYCorner]
    let corners = bandHeight > 0 ? bottom : bottom.union(top)
    let radius = max(0, contentRadius - 2 / (window?.backingScaleFactor ?? 2))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if layer.cornerRadius != radius { layer.cornerRadius = radius }
    if layer.cornerCurve != WindowCorners.layerCurve { layer.cornerCurve = WindowCorners.layerCurve }
    if layer.maskedCorners != corners { layer.maskedCorners = corners }
    // Only the cover's own fill takes these corners. Its wallpaper clips to the whole card itself.
    if layer.masksToBounds { layer.masksToBounds = false }
    CATransaction.commit()
  }

  /// The band in the stored tint (`tint`); `pageID`, the page it's for (a band re-tinted for the same page fades).
  private func updateBand(pageID: UUID?) {
    let tint = self.tint
    let width = max(1, bounds.width)
    let samePage = band.pageID == pageID
    band.pageID = pageID
    band.show(ToolbarBandFillView.Look(tint: tint, start: contentInClip.minX / width, end: contentInClip.maxX / width),
              fade: samePage && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    band.showDivider(tint.overBackdrop ? nil : ToolbarBandDivider.color(tint.colorScheme, in: effectiveAppearance),
                     scale: window?.backingScaleFactor ?? 2)
    band.cutBack(by: peekInset, cornerRadius: contentRadius, pane: bounds.size)
  }

  /// The page has the keyboard in a text field, or a video it holds has the plain keys (PaneCard's `typing`): not in
  /// Classic with single keys off. The setting is read first: with the indicator off, the edges observation doesn't track the page's editable focus, so a
  /// page moving focus in and out of its fields (TodoMVC, editors) fires nothing.
  private var isTyping: Bool {
    guard app.showsTypingIndicator, let tab = liveTab, tab.liveState.displaysEditableFocused || tab.liveState.videoHasKeys,
          let ws = tab.workspace else { return false }
    return (ws.liveState.focusedOn == .secondary) == tab.displayInSideView
  }

  private func updateEdges() {
    updateFillEdge()
    updateOutlineEdge()
    updateFocusCorners()
  }

  private func updateFocusCorners() {
    guard !peek, let accent = edgeInputs.focusAccent, let layer else {
      focusCorners?.show(nil)
      return
    }
    if focusCorners == nil {
      focusCorners = SplitFocusCorners(on: layer, above: outline.layer)
      focusCorners?.place(in: bounds, radius: contentRadius, motion: nil)
    }
    // The page can supply a dark toolbar in a light window, or an accent matching its own background.
    let appearance = tint.colorScheme?.appearance ?? effectiveAppearance
    let selection = NSColor(cgColor: accent.cgColor(in: effectiveAppearance)) ?? accent
    let color = Ink.accent(selection, on: tint.ink, appearance: appearance)
    focusCorners?.show(color.cgColor(in: appearance))
  }

  private func updateFillEdge() {
    let appearance = effectiveAppearance
    let restOutline = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    let typing = edgeInputs.typing && edgeInputs.accent != nil
    let outlineActive = typing || peekInset > 0
    let inset: CGFloat = cornerRadius > 0 ? ShellGeometry.cardOutlineInset : 0
    // Draw the resting 1 pt outline on `fill` behind `container` and hide the front `outline` layer at rest
    // (mirroring PaneCards.swift), letting WindowServer promote Chromium's `CALayerHost` to a hardware plane.
    fill.show(PeekCardEdgesView.Look(filled: true, color: NSColor(white: 0.1, alpha: 0.03).cgColor, lineWidth: 0,
                                     glow: NSColor.clear.cgColor, cornerRadius: cornerRadius,
                                     fillBorderColor: restOutline,
                                     fillBorderWidth: outlineActive ? 0 : 1,
                                     fillBorderOutset: inset))
  }

  private func updateOutlineEdge() {
    let appearance = effectiveAppearance
    let restOutline = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    let accent = edgeInputs.accent
    let typing = edgeInputs.typing && accent != nil
    let outlineActive = typing || peekInset > 0
    // (Both stored, read outside layout: `place` calls this in the root's layout pass.)
    outline.show(PeekCardEdgesView.Look(filled: false,
                                        color: typing ? accent!.cgColor(in: appearance) : restOutline,
                                        lineWidth: typing ? 2 : 1,
                                        glow: typing ? accent!.opacity(0.12).cgColor(in: appearance) : NSColor.clear.cgColor,
                                        cornerRadius: cornerRadius),
                 restingHidden: !outlineActive)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateEdges()
    updateHalo()
    // The cover's color (the palette's, compared by equality) resolves again in the new appearance.
    updateCover()
  }

  /// What the card shows of its page, read (and so observed) and compared as a whole: the same value written again
  /// (a page running) redoes nothing.
  private func readPage() -> Reads {
    var r = Reads()
    r.same(liveTab)
    // Dew's own page (unpacked extensions) needs the command system's extensions.
    r.same(app.commandSystem?.extensions)
    // Incognito decides what an empty pane shows too (a new private workspace has no page: its New Page is the incognito
    // one), so it's read before the page is: read after, a pane with no page never saw the palette turn incognito.
    r.add(app.palette.incognito)
    // The hub's middle: a setup started there over a chat with words draws its own chat here (read here, so the card
    // updates when it comes or goes). Read before the page: the hub may show none.
    if pane == .main { r.add(AppExtras.shell?.hubLiveChat(app, over: app.displayedPrimaryTab?.id)) }
    guard let tab = liveTab else { return r }
    r.add(tab.isNewPage)
    r.add(tab.dewPage)
    r.add(dewRoute(tab))
    // Catch the Raccoon's game is made again for a page turned private: that page has a game of its own.
    if tab.dewPage == .catchTheRaccoon { r.add(app.runtime.isPrivate(tab)) }
    // A settled page going to a native one (dew://…) changes nothing else here (its address alone, a pushState, isn't
    // read by `updatePage`).
    r.add(tab.isNativePage)
    r.add(tab.liveState.isFinding)
    r.add(tab.liveState.miniWindowID)
    r.add(tab.liveState.inFullscreenWindow)
    r.add(tab.liveState.inEngineFullscreenWindow)
    r.add(tab.liveState.loadError)
    r.add(tab.liveState.pendingDeletion)
    r.add(tab.liveState.browserGeneration)
    r.add(tab.liveState.trouble == nil)
    r.add(tab.liveState.comeback == nil)
    r.add(tab.liveState.currentSlowPage != nil)
    r.add(tab.liveState.hoveredLinkURL == nil)
    r.add(tab.liveState.protectedVideoBar != nil)
    let passwords = app.passwords
    r.add(passwords?.controller.suggestions[tab.id] != nil || passwords?.autofill?.controller.suggestions[tab.id] != nil)
    r.add(AgentOverlays.kinds(tab).union(AppExtras.shell?.pageOverlays(app: app, tab: tab) ?? []).rawValue)
    r.add(tab.liveState.startedFirstLoad)
    return r
  }

  /// The find bar's clip: the card's inside below the band.
  private static func findClipFrame(_ inside: CGRect, band: CGFloat) -> CGRect {
    CGRect(x: 0, y: band, width: inside.width, height: max(0, inside.height - band))
  }

  /// The page's find bar: over the page while it's finding, under the band. It slides in from under the band and back
  /// (0.2 s, `FindBar.slide`) as it opens or closes on the page shown (`FindBar.setShown`); another
  /// page's bar, or none, comes at once.
  private func showFindBar(_ tab: BrowserTab, samePage: Bool) {
    // `changeMotion` already went through the app's policy (`withAppAnimation` in `FindBar.setShown`).
    let slide = samePage ? changeMotion : nil
    let clipFrame = Self.findClipFrame(bounds, band: bandHeight)
    // Another page: a bar still sliding out goes at once.
    if !samePage { dropLeavingFindBar() }
    if page.isFinding {
      if findBar == nil || findBar.map({ $0.tab !== tab }) == true {
        dropFindBar(slide: nil)
        dropLeavingFindBar()
        let clip = FindBarClip()
        clip.frame = clipFrame
        addSubview(clip, positioned: .below, relativeTo: cover)
        let bar = FindBar(app: app, tab: tab)
        bar.onHeightChange = { [weak self] in self?.needsLayout = true }
        clip.addSubview(bar)
        findClip = clip
        findBar = bar
        let shown = CGRect(x: 0, y: 0, width: clipFrame.width, height: bar.height)
        if let slide {
          bar.frame = shown.offsetBy(dx: 0, dy: -shown.height)
          LayerMotion.set(bar, frame: shown, animation: slide)
        } else {
          bar.frame = shown
        }
        return
      }
      findClip?.frame = clipFrame
      if let bar = findBar { bar.frame.size = CGSize(width: clipFrame.width, height: bar.height) }
    } else {
      dropFindBar(slide: slide)
    }
  }

  /// Takes the find bar away: sliding up under the band (its clip goes once it has), or at once.
  private func dropFindBar(slide: Animation?) {
    let bar = findBar, clip = findClip
    findBar = nil
    findClip = nil
    guard let slide, let bar, let clip else {
      // The bar leaves its clip first: its `viewWillMove` marks this card as the place another page's bar may take over
      // (`FindBar.replacedIn`: the keys stay in the page).
      bar?.removeFromSuperview()
      clip?.removeFromSuperview()
      return
    }
    dropLeavingFindBar()
    leavingFindClip = clip
    LayerMotion.set(bar, frame: bar.frame.offsetBy(dx: 0, dy: -bar.frame.height), animation: slide)
    DispatchQueue.main.asyncAfter(deadline: .now() + slide.duration + 0.05) { [weak self, weak clip] in
      guard let self, let clip, self.leavingFindClip === clip else { return }
      self.dropLeavingFindBar()
    }
  }

  private func dropLeavingFindBar() {
    leavingFindClip?.removeFromSuperview()
    leavingFindClip = nil
  }

  /// PaneContent's slow-page overlay (`.id(tab.id)`: a new one per page), over the page and under the find bar.
  private func showSlowPage(_ tab: BrowserTab, frame: CGRect) {
    guard !page.hasTrouble, page.wantsSlowPage else {
      slowPage?.removeFromSuperview()
      slowPage = nil
      return
    }
    if slowPage?.tab !== tab {
      slowPage?.removeFromSuperview()
      slowPage = nil
      let view = SlowPageOverlay(app: app, tab: tab)
      let under: NSView = trouble ?? dewAgentFloor
      addSubview(view, positioned: .below, relativeTo: under)
      slowPage = view
    }
    slowPage?.frame = frame
    slowPage?.topInset = max(0, bandHeight - frame.minY)
  }

  /// The shown page's protected-video bar (a new one per page; nil: no live page here), its toast gone with it.
  private func showProtectedVideoBar(_ tab: BrowserTab?) {
    let active = page.hasProtectedVideo ? tab : nil
    guard protectedVideo?.tab !== active else { return }
    protectedVideo?.end()
    protectedVideo = active.map { ProtectedVideoBarHost(app: app, tab: $0) }
  }

  /// PaneContent's agent pointer (`AgentCursorOverlay`), pointings, suggestions and agent page banner, over the page
  /// view's frame, under the band — lazily mounted only while active on `tab` so normal tab switches allocate zero
  /// inactive overlay views or `CardShadow`s.
  private func showAgentCursor(_ tab: BrowserTab, frame: CGRect) {
    showAgentPage(tab, frame: frame)
    showExtensionMarkers(tab)
    let topAnchor: NSView = agentPage ?? findClip ?? cover
    if page.hasAgentCursor {
      if agentCursor?.overlayTab !== tab {
        agentCursor?.removeFromSuperview()
        agentCursor = AgentCursorOverlay(app: app, tab: tab)
        if let view = agentCursor { addSubview(view, positioned: .below, relativeTo: topAnchor) }
      }
      agentCursor?.frame = frame
    } else if let view = agentCursor {
      view.removeFromSuperview()
      agentCursor = nil
    }
    if page.hasAgentPoint {
      if agentPoint?.overlayTab !== tab {
        agentPoint?.removeFromSuperview()
        agentPoint = AgentPointOverlay(app: app, tab: tab)
        if let view = agentPoint { addSubview(view, positioned: .below, relativeTo: agentCursor ?? topAnchor) }
      }
      agentPoint?.frame = frame
      agentPoint?.origin = frame.origin
    } else if let view = agentPoint {
      view.removeFromSuperview()
      agentPoint = nil
    }
    if page.hasSuggestions {
      if suggestionsTab != tab.id {
        suggestions?.removeFromSuperview()
        suggestions = ExtensionShellSlots.pageSuggestions(app: app, tab: tab)
        suggestionsTab = tab.id
        if let suggestions { addSubview(suggestions, positioned: .below, relativeTo: agentPoint ?? agentCursor ?? topAnchor) }
      }
      suggestions?.frame = frame
    } else if suggestionsTab != tab.id, let view = suggestions {
      // Keep an already-mounted overlay for the same tab so its own fade-out completes; tear down on tab switch.
      view.removeFromSuperview()
      suggestions = nil
      suggestionsTab = nil
    } else {
      suggestions?.frame = frame
    }
  }

  /// PaneContent's `AgentPageOverlay`: over the whole card, the pointer and the page, under the band.
  private func showAgentPage(_ tab: BrowserTab, frame: CGRect) {
    if !page.hasAgentPage {
      // Keep an already-mounted overlay for the same tab so its 0.2 s exit animation completes; tear down on tab switch,
      // and at once when the page goes to a mini-window (the overlay draws what its page has: its question would stay
      // up here, under the pane's cover, beside the mini-window's).
      if let view = agentPage, view.overlayTab !== tab || page.miniWindow {
        view.removeFromSuperview()
        agentPage = nil
      }
      agentPage?.frame = bounds
      agentPage?.topInset = bandHeight
      agentPage?.contentFrame = frame
      agentPage?.place(card: cardInRoot, band: bandHeight)
      return
    }
    if agentPage?.overlayTab !== tab {
      agentPage?.removeFromSuperview()
      agentPage = AgentPageOverlay(app: app, tab: tab)
      if let view = agentPage { addSubview(view, positioned: .below, relativeTo: findClip ?? cover) }
    }
    agentPage?.frame = bounds
    agentPage?.topInset = bandHeight
    agentPage?.contentFrame = frame
    agentPage?.place(card: cardInRoot, band: bandHeight)
  }

  /// The page's `ExtensionPageMarkers`, beside the agent's overlay: mounted only while an extension controls the page.
  private func showExtensionMarkers(_ tab: BrowserTab) {
    if !page.hasExtensionMarker {
      // As the agent's overlay: kept for the same page so its markers fade out; torn down on a page switch.
      if let view = extensionMarkers, view.tab !== tab {
        view.removeFromSuperview()
        extensionMarkers = nil
      }
    } else if extensionMarkers?.tab !== tab {
      extensionMarkers?.removeFromSuperview()
      let view = ExtensionPageMarkers(app: app, page: .tab(tab))
      addSubview(view, positioned: .below, relativeTo: findClip ?? cover)
      extensionMarkers = view
    }
    extensionMarkers?.frame = bounds
    extensionMarkers?.topInset = bandHeight
    extensionMarkers?.place(card: cardInRoot, band: bandHeight)
  }

  /// The page's picking overlay (one per page), over the page view's frame: under the slow page, the trouble cover
  /// and Dew Agent's overlays.
  private func showAgentPick(_ tab: BrowserTab, frame: CGRect) {
    guard page.hasAgentPick else {
      hideAgentPick()
      return
    }
    if agentPick?.overlayTab !== tab {
      agentPick?.removeFromSuperview()
      agentPick = AppExtras.shell?.pageOverlay(.agentPick, app: app, tab: tab)
      if let view = agentPick { addSubview(view, positioned: .below, relativeTo: slowPage ?? trouble ?? dewAgentFloor) }
    }
    agentPick?.frame = frame
    agentPick?.topInset = max(0, bandHeight - frame.minY)
  }

  private func hideAgentPick() {
    agentPick?.removeFromSuperview()
    agentPick = nil
  }

  /// PaneContent's comeback picture, over the page view.
  private func showComeback(_ tab: BrowserTab, frame: CGRect) {
    if comeback?.tab !== tab {
      comeback?.removeFromSuperview()
      comeback = nil
      guard page.hasComeback else { return }
      let view = PageComebackOverlay(app: app, tab: tab)
      addSubview(view, positioned: .above, relativeTo: prePaint ?? container)
      comeback = view
    } else if !page.hasComeback {
      comeback?.removeFromSuperview()
      comeback = nil
      return
    }
    comeback?.frame = frame
  }

  /// PaneContent's trouble cover (one per page; it fades itself in and out).
  private func showTrouble(_ tab: BrowserTab, frame: CGRect) {
    if trouble?.tab !== tab {
      trouble?.removeFromSuperview()
      trouble = nil
      guard page.hasTrouble else { return }
      let view = PageTroubleOverlay(app: app, tab: tab)
      addSubview(view, positioned: .below, relativeTo: dewAgentFloor)
      trouble = view
    }
    trouble?.frame = frame
    trouble?.topInset = max(0, bandHeight - frame.minY)
  }

  /// PaneContent's Dew Agent Explains and Magic Previews (`pageOverlays`; not over a popped-out or error page), over the page
  /// view's frame: Explains under the report, Magic Previews over it.
  private func showDewAgentOverlays(_ tab: BrowserTab, shown: Bool, frame: CGRect) {
    guard shown else {
      explain?.removeFromSuperview()
      explain = nil
      magicPreview?.removeFromSuperview()
      magicPreview = nil
      return
    }
    if page.hasExplain {
      if explain?.overlayTab !== tab {
        explain?.removeFromSuperview()
        explain = AppExtras.shell?.pageOverlay(.explain, app: app, tab: tab)
        if let view = explain { addSubview(view, positioned: .below, relativeTo: reportLayer) }
      }
      explain?.frame = frame
    } else if let view = explain {
      view.removeFromSuperview()
      explain = nil
    }
    if magicPreview == nil || magicPreview?.overlayTab !== tab {
      magicPreview?.removeFromSuperview()
      magicPreview = AppExtras.shell?.pageOverlay(.magicPreview, app: app, tab: tab)
      if let view = magicPreview { addSubview(view, positioned: .above, relativeTo: reportLayer) }
    }
    magicPreview?.frame = frame
  }

  /// PaneContent's link address pill (`PageLinkPreview`, one per page; it shows itself while a link is hovered with the
  /// setting on), over the page view's frame: under the report and Magic Previews, over the slow page and the trouble cover.
  private func showLinkPreview(_ tab: BrowserTab?) {
    guard let tab, page.hasHoveredLink else {
      linkPreview?.removeFromSuperview()
      linkPreview = nil
      return
    }
    if linkPreview?.tab !== tab {
      linkPreview?.removeFromSuperview()
      let view = PageLinkPreview(app: app, tab: tab)
      addSubview(view, positioned: .below, relativeTo: reportLayer)
      linkPreview = view
    }
    linkPreview?.frame = contentInClip
  }

  /// Dismisses the pre-paint cover synchronously on `TabRuntime.onFirstLoadStarted` without waiting for the next
  /// `StateObservation` flush.
  private func hidePrePaintImmediately(for tabID: UUID) {
    guard page.tab?.id == tabID, !holdsChange() else { return }
    page.startedFirstLoad = true
    if let view = prePaint {
      view.removeFromSuperview()
      prePaint = nil
      stopPrePaintObservation()
    }
  }

  /// PaneContent's cover before the first load (`if !tab.liveState.startedFirstLoad { palette.titleBar }`): the whole
  /// card (`pageOverlays` fills it; the band is over it), cut back behind a Peek with the rest; at once both ways.
  private func showPrePaint(_ tab: BrowserTab?) {
    guard tab != nil, !page.startedFirstLoad else {
      prePaint?.removeFromSuperview()
      prePaint = nil
      stopPrePaintObservation()
      return
    }
    let view = prePaint ?? {
      let view = PrePaintCover()
      addSubview(view, positioned: .above, relativeTo: container)
      prePaint = view
      if prePaintObservation == nil, !visualObservationsPaused {
        visualObserveLater.startSoon { [weak self] in
          guard let self, self.prePaint != nil, !self.visualObservationsPaused else { return }
          let titleBar = self.app.palette.titleBar
          self.page.titleBar = titleBar
          self.prePaint?.color = titleBar
          self.startPrePaintObservation()
        }
      }
      return view
    }()
    if let titleBar = page.titleBar { view.color = titleBar }
    view.layer?.cornerRadius = contentRadius
    view.frame = CGRect(origin: .zero, size: bounds.size).insetBy(dx: peekInset, dy: peekInset)
  }

  /// PaneContent's `page` for a new page (or none): the backdrop, or in incognito its own new page, with the New Page's own
  /// search on a New Page.
  private func showNewPage(_ shown: Bool, dewPage: Bool = false) {
    let wanted = shown && page.backdrop != nil
    if shown, !dewPage, page.incognito {
      let view = incognitoPage ?? {
        let view = IncognitoNewPage(app: app)
        addSubview(view, positioned: .below, relativeTo: cover)
        incognitoPage = view
        return view
      }()
      view.frame = CGRect(origin: .zero, size: bounds.size).insetBy(dx: peekInset, dy: peekInset)
      view.topInset = bandHeight
      view.showSearch(for: page.tab?.isNewPage == true ? page.tab : nil, inSide: pane == .side)
    } else if let view = incognitoPage {
      view.showSearch(for: nil, inSide: pane == .side)
      view.removeFromSuperview()
      incognitoPage = nil
    }
    if wanted, newPage == nil {
      let view = NewPage(app: app, swipeFrost: swipeFrost)
      // Under Dew's own page when one shows (the backdrop is under it).
      addSubview(view, positioned: .below, relativeTo: dewPageClip ?? cover)
      newPage = view
      view.place(CGRect(origin: .zero, size: bounds.size), cornerRadius: contentRadius, animation: nil)
    } else if !wanted, let view = newPage {
      view.removeFromSuperview()
      newPage = nil
    }
    newPage?.frosted = page.backdrop == .frosted
    // The New Page's own search: an ordinary New Page only (not Dew's own pages or a hub's live chat); incognito's is
    // `IncognitoNewPage`'s, above.
    let searchTab = wanted && !dewPage && page.dewPage == nil && page.hubLiveChat == nil && page.tab?.isNewPage == true ? page.tab : nil
    newPage?.searchTopInset = bandHeight
    newPage?.showSearch(for: searchTab, inSide: pane == .side)
    // The palette written ahead for a New Page (`updatePage`) that didn't come after all (another page took its place
    // before the root's layout): `showsWallpaper` goes back to what the counted backdrops say (off unless another shows),
    // as the New Page's leaving would have put it; the count itself stays as it was.
    if paletteAhead {
      paletteAhead = false
      if newPage == nil {
        app.palette.backdropAppeared()
        app.palette.backdropDisappeared()
      }
    }
  }

  /// The thread an agent-thread page names, or whether an agents page is the wall (`dew://agents/live`) or `dew://agents`:
  /// an address edited in place from one to another keeps the same `DewPage`, so the pane compares this too.
  /// A thread's record coming or changing kind counts as well (`ShellExtras.agentPageRoute`).
  private func dewRoute(_ tab: BrowserTab) -> String? {
    switch tab.dewPage {
    case .agentThread?, .agents?: return AppExtras.shell?.agentPageRoute(app: app, tab: tab)
    default: return nil
    }
  }

  /// PaneContent's `page` for one of Dew's own pages: `DewPageView` (the unpacked extensions, the acknowledgements) over
  /// New Page's backdrop, under the band (`.padding(.top, topInset)`), cut back behind a Peek as the backdrop is.
  private func showDewPage(_ page: DewPage?) {
    let app = self.app
    var made: (() -> any DewPageView)?
    let raccoon = self.page.raccoon, tab = self.page.tab
    // The Agents hub's pages: an agent thread's chat, Agents at work, `dew://agents`, and a setup's live chat in the hub's
    // middle (`ShellExtras.agentPage`); nil for every other page.
    let agent = AppExtras.shell?.agentPage(app: app, tab: tab, page: page, liveChat: self.page.hubLiveChat)
    if self.page.hubLiveChat != nil, let agent {
      // A setup started in the hub over a chat with words: its own chat here, whatever the page under it is (Agents at
      // work too).
      made = agent.make
    } else if page == .catchTheRaccoon, let raccoon, let tab, tab.id == raccoon.tab {
      // Catch the Raccoon: the whole page area under the top bar, on the game's own night sky (no New Page backdrop).
      made = { RaccoonGamePage(app: app, tab: tab) }
    } else if page == .unpackedExtensions, let extensions = self.page.extensions {
      made = { UnpackedExtensionsPage(app: app, system: extensions) }
    } else if page == .acknowledgements {
      made = { AcknowledgementsPage(app: app) }
    } else if page == .recoveryCode {
      // The recovery code page, hidden from agents.
      made = { RecoveryCodePage(app: app) }
    } else if let agent {
      made = agent.make
    }
    // A game of its own for each page, and for a page turned private: never another's web view, names or best score.
    let otherGame = (dewPageView as? RaccoonGamePage).map { $0.identity != raccoon } ?? false
    // Another agent page (another thread, a setup's live chat come or gone, the wall or a redirect): its own view.
    let otherAgent = dewPageView != nil && dewPageAgentID != agent?.identity
    if dewPageShown != page || made == nil || otherGame || otherAgent {
      dewPageView?.removeFromSuperview()
      dewPageView = nil
      dewPageClip?.removeFromSuperview()
      dewPageClip = nil
      dewPageSettle?.invalidate()
      dewPageSettle = nil
      dewPageShown = nil
      dewPageAgentID = nil
    }
    guard let made else { return }
    let view = dewPageView ?? {
      let view = made()
      let clip = DewPageClip()
      clip.frame = bounds
      addSubview(clip, positioned: .below, relativeTo: cover)
      clip.addSubview(view)
      dewPageClip = clip
      dewPageView = view
      dewPageShown = page
      dewPageAgentID = agent?.identity
      return view
    }()
    dewPageClip?.frame = bounds
    placeDewPage(view, in: bounds.size, animation: nil)
    view.setTopInset(bandHeight, animation: nil)
    view.cut(inset: peekInset, radius: contentRadius, animation: nil)
  }

  /// Dew's own page at the card's size (`size`). While the window grows to its frame (the card giving way to the browser),
  /// at the size it ends at, as a web page is (`MainWindow.growthPageSize`): never laid out at the narrower width of a
  /// side panel opened with the hand-off, and not resized at each step. Clipped to the card meanwhile
  /// (`dewPageClip`), and fitted to it once the growth is over.
  private func placeDewPage(_ view: any DewPageView, in size: CGSize, animation: Animation?) {
    dewPageSettle?.invalidate()
    dewPageSettle = nil
    let grown = (window as? MainWindow)?.growthPageSize(size, held: view.frame.size, drawsAtOnce: true)
    let holds = grown.map { abs($0.width - size.width) > 0.01 || abs($0.height - size.height) > 0.01 } ?? false
    if let clip = dewPageClip {
      // Clipped only while it's held past the card's edge: its own cut rounds it otherwise.
      clip.layer?.masksToBounds = holds
      clip.layer?.cornerRadius = holds ? contentRadius : 0
      clip.layer?.cornerCurve = WindowCorners.layerCurve
    }
    guard holds, let grown else {
      LayerMotion.set(view, frame: CGRect(origin: .zero, size: size), animation: animation)
      return
    }
    let frame = CGRect(origin: .zero, size: grown)
    if view.frame != frame { view.frame = frame }
    // The growth's last step can end a fraction off the frame it grew to (or the growth cut short): fitted once it's over.
    let timer = Timer(timeInterval: 0.6, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, let view = self.dewPageView else { return }
        self.placeDewPage(view, in: self.bounds.size, animation: nil)
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    dewPageSettle = timer
  }

  /// BrowserHostView's `updateBrowser`, for a change of the page or its state (outside layout): reads it, then shows it.
  private func updatePage(animated: Bool) {
    // What it shows from now (or once the hold ends) is what it compares the next change with (`StateObservation.resync`).
    defer { observation?.resync() }
    guard !holdsChange() else {
      let heldPage = readPageInputs()
      held.page = heldPage
      if heldPage.tab != nil, !heldPage.startedFirstLoad { startPrePaintObservation() }
      return
    }
    let incoming = readPageInputs()
    let comesIn = incoming.tab !== page.tab
    page = incoming
    if pane == .side, !isHiddenOrHasHiddenAncestor, visualObservationsPaused, incoming.tab != nil {
      visualObserveLater.cancel()
      resumeVisualObservations()
    }
    if incoming.tab != nil, !incoming.startedFirstLoad {
      startPrePaintObservation()
    } else {
      stopPrePaintObservation()
    }
    // Another page comes in while the root lays out this turn (a workspace switch, which may move the page's top too:
    // the top bar docked on one and floating on the other): it joins at the root's `place`, at the frame of the layout
    // it comes in with. Shown here, it joined at the old layout's frame and was moved and resized in the window a
    // moment later, in the root's pass (UIPaneAttachTests' "a page shown at another page top", 1 frame write in
    // the window). The main card only: the root's pass always places it (the side card's `place` is conditional).
    if comesIn, pane == .main, window != nil, superview?.needsLayout == true {
      // A New Page coming in that way writes the palette here, in the update flush: its readers (the frame, top bar,
      // sidebar rows, the command bar's glass) then update in this flush too. Written as it appeared
      // (`NewPage.appeared`, in the root's layout, after the flush), they waited for another turn: a second screen
      // update in Magic. The same writes as `appeared` makes, so it finds them made and writes nothing
      // more. Not for an incognito New Page (`IncognitoNewPage` writes none), as `showNewPage` decides.
      if newPage == nil, incoming.backdrop != nil, !isHiddenOrHasHiddenAncestor {
        if NewPage.writePalette(app) { paletteAhead = true }
      }
      if InputLog.isOn { InputLog.note("card main defer \(incoming.tab?.id.uuidString.prefix(8) ?? "nil") to the root's layout") }
      return
    }
    applyPage(animated: animated)
  }

  /// Writes the New Page wallpaper palette ahead of `RootView.catchUpForCommandBar()`'s first update flush when
  /// this card is about to show a New Page backdrop, so every palette observer updates in flush #1 instead of forcing a
  /// second full-window flush and layout pass. Reverted automatically in `showNewPage` if no backdrop appears.
  func prepareNewPagePaletteAhead() {
    guard newPage == nil, !paletteAhead, !isHiddenOrHasHiddenAncestor, awaitsPage else { return }
    let incoming = readPageInputs()
    guard incoming.backdrop != nil else { return }
    if NewPage.writePalette(app) { paletteAhead = true }
  }

  /// The pane's page changed and this card doesn't show it yet (its update, or the root's layout that places it, is still
  /// to run). Read outside layout: a key opening the command bar brings the window up to date first
  /// (`RootView.catchUpForCommandBar`). A hidden or leaving side card waits for nothing.
  var awaitsPage: Bool {
    if pane == .side, isHidden || leaving { return false }
    return appliedTab !== liveTab
  }

  /// New Page's backdrop is in the window, shown (the command bar's commit lines and E2E check).
  var showsNewPageBackdrop: Bool { newPage.map { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor } ?? false }

  /// The incognito New Page (`IncognitoNewPage`, no backdrop or wallpaper) is in the window, shown: an incognito
  /// window's New Page (the command bar's first-commit check).
  var showsIncognitoNewPage: Bool { incognitoPage.map { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor } ?? false }

  /// In the root's `place`: the card's page top before this pass (`ShellPerfCounters.attachesAtOtherTop`).
  private var topBeforePlace: CGFloat?

  /// Shows the stored page (`page`) at the card's frames: also from `place`, in the root's layout pass, so it reads only
  /// what's stored. (A view it makes for a page starts its observations: only on the page's change, outside layout, but
  /// for the card's first layout.)
  private func applyPage(animated: Bool) {
    let tab = page.tab
    if InputLog.isOn, pane == .main, appliedTab !== tab {
      InputLog.note("card main apply \(tab?.id.uuidString.prefix(8) ?? "nil")\(topBeforePlace != nil ? " (root's layout)" : "")")
    }
    let samePage = appliedTab === tab
    appliedTab = tab
    container.layer?.cornerRadius = contentRadius
    if let report = reportLayer as? any PageReportOverlay, report.followedTab !== tab { report.follow(tab) }
    if drawerLayer.tab !== tab { drawerLayer.follow(tab) }
    // A New Page or one of Dew's own pages (`isNativePage`): drawn here, never loaded in the engine. A setup's live
    // chat in the hub's middle takes this place whatever the page under it is.
    let live = page.hubLiveChat != nil
    // The page's own cards show over it here while it's a web page in this pane (`PageCardsLayer`'s condition).
    let cardsShown = !page.isNativePage && !page.away && !page.engineFullscreenWindow
    cardsLayer.show(cardsShown ? tab?.id : nil, app: app, style: .pane, keysBlocked: false)
    guard let tab, !page.isNativePage, !live else {
      attach.release(frame: contentInClip)
      poppedOut?.removeFromSuperview()
      poppedOut = nil
      showEngineFullscreenCard(nil)
      // Dew's own page sits on New Page's backdrop, in incognito too (`NewPageBackgroundView`); Catch the Raccoon's on its
      // own night sky instead.
      showNewPage(live || page.dewPage != .catchTheRaccoon, dewPage: live || page.dewPage != nil)
      showDewPage(page.dewPage)
      dropFindBar(slide: nil)
      dropLeavingFindBar()
      slowPage?.removeFromSuperview()
      slowPage = nil
      showProtectedVideoBar(nil)
      trouble?.removeFromSuperview()
      trouble = nil
      comeback?.removeFromSuperview()
      comeback = nil
      explain?.removeFromSuperview()
      explain = nil
      magicPreview?.removeFromSuperview()
      magicPreview = nil
      showLinkPreview(nil)
      showPrePaint(nil)
      agentCursor?.removeFromSuperview()
      agentCursor = nil
      agentPage?.removeFromSuperview()
      agentPage = nil
      extensionMarkers?.removeFromSuperview()
      extensionMarkers = nil
      agentPoint?.removeFromSuperview()
      agentPoint = nil
      hideAgentPick()
      suggestions?.removeFromSuperview()
      suggestions = nil
      suggestionsTab = nil
      errorPage?.view.removeFromSuperview()
      errorPage = nil
      return
    }
    showNewPage(false)
    showDewPage(nil)
    showFindBar(tab, samePage: samePage)
    let away = page.away
    if away {
      let view = poppedOut.flatMap { $0.tab === tab ? $0 : nil } ?? {
        poppedOut?.removeFromSuperview()
        let view = PoppedOutPlaceholder(app: app, tab: tab)
        poppedOut = view
        return view
      }()
      showStandIn(view)
      hideAgentPick()
    } else if let view = poppedOut {
      view.removeFromSuperview()
      poppedOut = nil
      standIns.isHidden = standIns.subviews.isEmpty
    }
    // A load error: the error page in the page's place (not for a page that's away or closing).
    if !away, !page.pendingDeletion, let error = page.error {
      // Another error (another code, or the same one at another address: a warning for another host) is another card.
      if errorPage?.tab != ObjectIdentifier(tab) || errorPage?.view.error != error {
        errorPage?.view.removeFromSuperview()
        let view = ErrorPage(app: app, tab: tab, error: error)
        addSubview(view, positioned: .below, relativeTo: cover)
        errorPage = (ObjectIdentifier(tab), error.code, view)
      }
      let frame = contentInClip.insetBy(dx: peekInset, dy: peekInset)
      errorPage?.view.frame = frame
      errorPage?.view.topInset = max(0, bandHeight - frame.minY)
      showLinkPreview(nil)
      showPrePaint(nil)
      hideAgentPick()
      showEngineFullscreenCard(nil)
      attach.release(frame: contentInClip)
      return
    } else if let old = errorPage {
      old.view.removeFromSuperview()
      errorPage = nil
    }
    // Attach the browser view first (before updating overlays) so the incoming page is immediately in `container`.
    // Stored state only (this runs in layout): the deferred creation checks the tab's own.
    let owned = !page.pendingDeletion && !page.miniWindow && !page.fullscreenWindow
    // `show` runs at once, inside this call (an optional closure counts as escaping, hence the explicit self).
    // `animated` reaches only a browser made a turn later (`inAnimatedUpdate`): `show` shows an existing one.
    attach.update(tab, runtime: app.runtime, owned: owned, frame: contentInClip, containerSize: bounds.size,
                  animated: animated) { browser in
      LaunchMarks.mark("page.firstEngineView")
      // While the page switches engine, the page it leaves stays until the new one's first document (`switchEngine`).
      let shown = self.app.runtime.shownView(for: tab) ?? browser.view
      // A page joining while the top it is shown under still stood elsewhere: one joining in the root's pass that moves
      // the card's top (`topBeforePlace`).
      if ShellPerfCounters.enabled, shown.superview !== self.container, let before = self.topBeforePlace,
         abs(before - self.contentInClip.minY) > 0.5 {
        ShellPerfCounters.attachesAtOtherTop += 1
        ShellPerfCounters.touch()
      }
      if let hold = self.shrinkHold {
        SwitchCost.measure("pane.show") { self.container.show(shown, frame: hold.frame, containerSize: hold.size, animated: true) }
      } else {
        self.lastShownFrame = self.contentInClip
        SwitchCost.measure("pane.show") {
          self.container.show(shown, frame: self.contentInClip, containerSize: self.bounds.size, animated: animated)
        }
      }
    }
    // `pageOverlays` is over the live page only (not a popped-out one).
    showPrePaint(away ? nil : tab)
    showComeback(tab, frame: contentInClip)
    showSlowPage(tab, frame: contentInClip)
    showProtectedVideoBar(tab)
    showTrouble(tab, frame: contentInClip)
    showDewAgentOverlays(tab, shown: !away && page.error == nil, frame: contentInClip)
    showLinkPreview(away ? nil : tab)
    if !away { showAgentPick(tab, frame: contentInClip) }
    showAgentCursor(tab, frame: contentInClip)
    showEngineFullscreenCard(!away && page.engineFullscreenWindow ? tab : nil)
  }
}

extension PageCard {
  /// "Playing in full screen" while the engine's own window (WebKit's) shows `tab`, or none: over the page's view and
  /// everything drawn on it, right under the cover (`showStandIn`). Its click ends the fullscreen, as on the shell's
  /// window's card.
  fileprivate func showEngineFullscreenCard(_ tab: BrowserTab?) {
    guard let tab else {
      engineFullscreenCard?.removeFromSuperview()
      engineFullscreenCard = nil
      standIns.isHidden = standIns.subviews.isEmpty
      return
    }
    if let view = engineFullscreenCard, view.tab !== tab {
      view.removeFromSuperview()
      engineFullscreenCard = nil
    }
    let view = engineFullscreenCard ?? PoppedOutPlaceholder(app: app, tab: tab)
    engineFullscreenCard = view
    showStandIn(view)
  }

  /// `view` in the page's place, in `standIns` (the page's frame there: `contentInClip`, cut back as the clip is). The
  /// clip goes right under the cover, so it's over the page's view and everything drawn on it, put back there when one
  /// came in over it (they're made after it in `applyPage`).
  fileprivate func showStandIn(_ view: PoppedOutPlaceholder) {
    if view.superview !== standIns { standIns.addSubview(view) }
    if let coverIndex = subviews.firstIndex(of: cover), subviews.firstIndex(of: standIns) != coverIndex - 1 {
      addSubview(standIns, positioned: .below, relativeTo: cover)
    }
    standIns.isHidden = false
    view.frame = standInFrame
  }

  /// A stand-in's frame in `standIns`, whose origin is the card's cut back by `peekInset`: the page's place
  /// (`contentInClip`) cut back as the clip is, in the clip's coordinates.
  private var standInFrame: CGRect {
    CGRect(origin: contentInClip.origin, size: contentInClip.insetBy(dx: peekInset, dy: peekInset).size)
  }
}

/// A page that's in a mini-window or its HTML fullscreen window, in its card's place (Content/Feedback/
/// ContentFeedbackViews.swift's `PoppedOutPlaceholderView`): the main (or side) accent at 30 % on the theme's background;
/// its icon (30 pt medium, the pop-in icon mirrored) 10 pt round and "Page open in mini-window" (20 pt medium) 5 pt
/// under it, in secondary at 40 % (80 % hovered: "Bring back page", the icon breathing 1 % on an undamped 1 s spring,
/// 0.3 s ease between). A click brings the page back (ends the fullscreen).
@MainActor
final class PoppedOutPlaceholder: NSView {
  /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only brings
  /// the window forward); a background test run's posted press is no such click (`ActivatingPress`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
  private let app: AppState
  let tab: BrowserTab
  private let tint = StillLayer()
  /// The icon and the words, breathing together; flipped, so the icon is laid out above the words (top-down: a plain
  /// view's y runs up and put the words over the icon).
  private let stack = Stack()
  private final class Stack: NSView { override var isFlipped: Bool { true } }
  private let icon = StillLayer()
  private let label = Label(labelWithString: "")
  private var hovering = false
  private var tracking: NSTrackingArea?
  private var observation: StateObservation?

  init(app: AppState, tab: BrowserTab) {
    self.app = app
    self.tab = tab
    super.init(frame: .zero)
    wantsLayer = true
    for l in [tint, icon] { l.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "backgroundColor": NSNull()] }
    layer?.addSublayer(tint)
    stack.wantsLayer = true
    addSubview(stack)
    stack.layer?.addSublayer(icon)
    DewType.track(label, 20, weight: .medium)
    stack.addSubview(label)
    setAccessibilityIdentifier("content.poppedOutPlaceholder")
    ViewAnchors.tag(self, "content.poppedOutPlaceholder.\(tab.id.uuidString)")
    observation = StateObservation(value: { [weak self] in self?.readShown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = self.readShown()
      self.needsLayout = true
    })
    shown = readShown()
  }

  /// What it shows, read outside layout.
  private struct Shown: Equatable {
    var fullscreen = false
    var side = false
    var background: NSColor = .clear
  }
  private var shown = Shown()

  private func readShown() -> Shown {
    Shown(fullscreen: tab.liveState.inFullscreenWindow, side: tab.displayInSideView, background: app.palette.background)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// `content.poppedOutPlaceholder` is set on a container that isn't an element: each element in it carries the id
  /// (`AccessibilityFixes.identified`).
  override func accessibilityChildren() -> [Any]? {
    var children = AccessibilityFixes.unignored(super.accessibilityChildren() ?? [])
    // The icon (a layer): an image named as the symbol ("pip"), made once per symbol.
    if let symbol = iconSymbol, !icon.frame.isEmpty,
       let element = AccessibilityFixes.iconElement(.symbol(symbol), parent: stack, frame: icon.frame,
                                                   reuse: iconElement?.symbol == symbol ? iconElement?.element : nil, namesUnnamed: true) {
      iconElement = (symbol, element)
      children.insert(element, at: 0)
    }
    return AccessibilityFixes.identified(accessibilityIdentifier(), children)
  }

  /// The symbol drawn now (set in `layout()`), and its element.
  private var iconSymbol: String?
  private var iconElement: (symbol: String, element: NSAccessibilityElement)?

  override var isFlipped: Bool { true }

  private var fullscreen: Bool { shown.fullscreen }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    layer?.backgroundColor = shown.background.cgColor(in: appearance)
    tint.frame = bounds
    tint.backgroundColor = (shown.side ? NSColor.accentSide : NSColor.accentMain).opacity(0.3).cgColor(in: appearance)
    let color = NSColor.secondaryLabelColor.opacity(hovering ? 0.8 : 0.4)
    let symbol = fullscreen ? (hovering ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") : (hovering ? "pip.exit" : "pip")
    iconSymbol = symbol
    let words = fullscreen ? (hovering ? "Exit full screen" : "Playing in full screen") : (hovering ? "Bring back page" : "Page open in mini-window")
    // (Set only when it's different: setting a label's words lays the window out again.)
    if label.stringValue != words { label.stringValue = words }
    label.textColor = color
    let ls = label.intrinsicContentSize
    var iconSize = CGSize.zero
    if let image = SymbolImages.image(symbol, pointSize: 30, weight: .medium, color: color, appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      image.apply(to: icon)
      icon.bounds = CGRect(origin: .zero, size: image.size)
      icon.setAffineTransform(CGAffineTransform(scaleX: fullscreen ? 1 : -1, y: 1))
      iconSize = image.size
    }
    let size = CGSize(width: max(iconSize.width + 20, ls.width), height: iconSize.height + 20 + 5 + ls.height)
    // The stack and each of its children centered on whole pixels.
    let scale = window?.backingScaleFactor ?? 2
    func pixel(_ v: CGFloat) -> CGFloat { Pixel.round(v, scale: scale) }
    stack.frame = CGRect(x: pixel((bounds.width - size.width) / 2), y: pixel((bounds.height - size.height) / 2), width: size.width, height: size.height)
    icon.position = CGPoint(x: pixel((size.width - iconSize.width) / 2) + iconSize.width / 2, y: 10 + iconSize.height / 2)
    label.frame = CGRect(x: pixel((size.width - ls.width) / 2), y: pixel(iconSize.height + 20 + 5), width: ls.width, height: ls.height)
  }

  /// `contentPulsing(hovering, intensity: .soft)`: an undamped 1 s spring between 1 and 1.02 while hovered; at rest at once
  /// when the pointer leaves (the view is made again without it).
  private func pulse(_ on: Bool) {
    guard let layer = stack.layer else { return }
    layer.removeAnimation(forKey: "dew.pulse")
    guard on, AnimationPolicy.app.enabled else { return }
    // About its center, whatever the layer's anchor.
    let c = CGPoint(x: stack.bounds.width * (0.5 - layer.anchorPoint.x), y: stack.bounds.height * (0.5 - layer.anchorPoint.y))
    var grown = CATransform3DMakeTranslation(c.x, c.y, 0)
    grown = CATransform3DScale(grown, 1.02, 1.02, 1)
    grown = CATransform3DTranslate(grown, -c.x, -c.y, 0)
    let breathe = CABasicAnimation(keyPath: "transform")
    breathe.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
    breathe.toValue = NSValue(caTransform3D: grown)
    breathe.duration = 0.5  // motion: as designed — a loop while hovered
    breathe.autoreverses = true
    breathe.repeatCount = .infinity
    breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    layer.add(breathe, forKey: "dew.pulse")
  }

  private func setHovering(_ on: Bool) {
    hovering = on
    let fade = CATransition()
    fade.duration = AnimationPolicy.app.enabled ? Motion.duration(0.3) : 0  // through the app's animation policy
    fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    layer?.add(fade, forKey: "dew.hover")
    pulse(on)
    needsLayout = true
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
    // (Not while the side card it's on fades out.)
    guard !isInLeavingSideCard else { return }
    setHovering(true)
  }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { if hovering { setHovering(false) } }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    if fullscreen { app.runtime.browser(for: tab)?.exitFullscreen() } else { app.effects.returnFromMiniWindow(tab) }
  }
}

/// The floating sidebar shows over a page card: no tooltip of its controls through the panel (RootView's
/// `dewToolTipUnderPanel` on `PaneCard` and `SidePaneCard`).
extension PageCard: ToolTipUnderPanel {}

/// What stands in a page card's page's place (`PageCard.standIns`): the card's content corners, all four (the band
/// covers its top), clipping what's in it. It takes no clicks of its own (the page's place is under it), only theirs.
@MainActor
final class StandInClip: NSView {
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    isHidden = true
    layer?.masksToBounds = true
    layer?.cornerCurve = WindowCorners.layerCurve
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }
}

/// A page card's find bar's clip (`PageCard.findClip`): it takes no clicks of its own (the page is under it), only the
/// bar's.
@MainActor
final class FindBarClip: NSView {
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }
}

/// Dew's own page's clip (`PageCard.dewPageClip`), the card's size: a page held past the card's edge while the window
/// grows shows only inside it. It takes no clicks of its own: what the page doesn't take goes on to what's under it.
@MainActor
private final class DewPageClip: NSView {
  init() {
    super.init(frame: .zero)
    wantsLayer = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }
}
