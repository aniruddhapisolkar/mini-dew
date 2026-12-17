import AppKit
import DewCore

/// A page host's attachment (a page card, `BrowserHost`): shows a tab's page in the host's container while the host
/// owns it. A tab without a browser gets one made after the update, never inside it, and only while no later update (or
/// a dismantle) has taken the container since, the tab isn't closing and this host still owns it. The update itself
/// reads only what it's given and the runtime's browsers (it runs in layout); the deferred creation reads
/// the tab's live state.
@MainActor
final class PageAttach {
  enum Role { case pane, miniWindow, fullscreenWindow }

  let container: BrowserContainerView
  let role: Role
  /// `Coordinator.updateGeneration`: each update and dismantle takes the container; a creation queued before is dropped.
  private(set) var generation = 0
  /// The host's own extra check before a queued creation (a page card's: the tab is still its pane's).
  var stillShows: (@MainActor (BrowserTab) -> Bool)?

  init(container: BrowserContainerView, role: Role) {
    self.container = container
    self.role = role
  }

  /// `BrowserHostView.owns`: a page in its fullscreen window belongs to that window's host, a popped-out page to its
  /// mini-window's host, otherwise to its pane. The other hosts release it (never re-claim), whichever updates first.
  /// In the engine's own fullscreen window (WebKit's), the page's view stays where it was: the engine put its placeholder
  /// there and gives the page back to it.
  static func owns(_ tab: BrowserTab, role: Role) -> Bool {
    if tab.liveState.inFullscreenWindow, !tab.liveState.inEngineFullscreenWindow { return role == .fullscreenWindow }
    return role != .fullscreenWindow && (tab.liveState.miniWindowID != nil) == (role == .miniWindow)
  }

  /// Whether `tab`'s page shows in this host, from its live state (outside layout): not closing, and this host's.
  func shows(_ tab: BrowserTab) -> Bool { !tab.liveState.pendingDeletion && Self.owns(tab, role: role) }

  /// An update that shows no page here (none, or another kind of page in its place).
  func release(frame: CGRect) {
    generation &+= 1
    container.show(nil, frame: frame)
  }

  /// `updateBrowser`: `tab`'s page at `frame` in the container, when `owned` (`shows(tab)` as the host has it stored);
  /// otherwise nothing. `show` puts an existing browser's view in the container itself (default: at `frame` and
  /// `containerSize`, moving with the container when `animated`). A browser made a turn later is shown at `frame`, as
  /// part of an animated update when `animated` (`inAnimatedUpdate`: its top may still move).
  func update(_ tab: BrowserTab, runtime: TabRuntime, owned: Bool, frame: CGRect, containerSize: CGSize? = nil,
              animated: Bool = false, show: ((any BrowserHandle) -> Void)? = nil) {
    generation &+= 1
    let generation = self.generation
    guard owned else {
      container.show(nil, frame: frame)
      return
    }
    if let browser = runtime.browser(for: tab) {
      // While the page switches engine, the page it leaves stays until the new one's first document (`switchEngine`):
      // `show` reads the same (`runtime.shownView(for:)`).
      let shown = runtime.shownView(for: tab) ?? browser.view
      if shown.superview !== container { SwitchCost.count("pane.attach") }
      if let show {
        show(browser)
      } else {
        SwitchCost.measure("pane.show") { container.show(shown, frame: frame, containerSize: containerSize, animated: animated) }
      }
    } else {
      // Creating a browser mutates observable state; never do it inside an update.
      container.show(nil, frame: frame)
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated {
          // A later update (or dismantle) owns the container now. Check before creating or attaching any browser.
          guard let self, self.generation == generation, self.shows(tab), self.stillShows?(tab) ?? true,
                let browser = SwitchCost.measure("browser.create", { runtime.ensureBrowser(for: tab) }) else { return }
          LaunchMarks.mark("page.firstEngineView")
          // The probe may not have moved yet (as PaneCards' deferred show): an animated update's page still
          // starts at its top.
          SwitchCost.measure("pane.show") {
            self.container.show(browser.view, frame: frame, containerSize: containerSize, inAnimatedUpdate: animated)
          }
        }
      }
    }
  }

  /// `dismantleNSView`: the container goes; a queued creation is dropped.
  func dismantle() {
    generation &+= 1
    container.hideAll()
  }
}

/// A page's host outside the main window's cards (PaneCards.swift's `BrowserHostView`, in AppKit): its
/// `BrowserContainerView`, rounded and cut back like a card's, showing the page while this host owns it
/// (`PageAttach`, which the page cards share).
@MainActor
final class BrowserHost: NSView {
  typealias Role = PageAttach.Role

  private let app: AppState
  let tab: BrowserTab
  private let role: Role
  let container = BrowserContainerView()
  private let attach: PageAttach
  private var observation: StateObservation?
  var cornerRadius: CGFloat = 0 { didSet { if cornerRadius != oldValue { needsLayout = true } } }
  /// Behind a Peek: the page cut back by this on every side.
  var cutBack: CGFloat = 0 { didSet { if cutBack != oldValue { needsLayout = true } } }
  /// Dew's error card is in the page's place: the page's view is taken out of the window, as a pane's is under its card
  /// (`PageAttach.release`), so the engine sees it hidden (Chromium's own error page under it doesn't retry as well).
  var pageCovered = false { didSet { if pageCovered != oldValue { needsLayout = true } } }
  /// Whether a browser view is currently attached inside this host's container.
  var hasAttachedPage: Bool { container.hasShownView }
  /// Told when `hasAttachedPage` flips (deferred attach after order-in, browser creation, or detach).
  var onAttachmentChanged: (() -> Void)? {
    get { container.onAttachmentChanged }
    set { container.onAttachmentChanged = newValue }
  }
  /// Whether it shows the page (not closing, and this host owns it), and the page's browser's generation (a new browser
  /// is shown again): read outside layout.
  private var shown = Shown(showsPage: false, browserGeneration: 0)

  private struct Shown: Equatable {
    var showsPage: Bool
    var browserGeneration: Int
  }

  init(app: AppState, tab: BrowserTab, role: Role) {
    self.app = app
    self.tab = tab
    self.role = role
    attach = PageAttach(container: container, role: role)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(container)
    observation = StateObservation(value: { [weak self] in self?.readShown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = self.readShown()
      self.needsLayout = true
    })
    shown = readShown()
  }

  private func readShown() -> Shown {
    Shown(showsPage: attach.shows(tab), browserGeneration: tab.liveState.browserGeneration)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// A new mini-window's page joins it a turn after the window is ordered in. Shown in the window's first layout
  /// instead, the page was in it when AppKit set up the window's first responder as it ordered it front
  /// (`_setUpFirstResponder`, picking the first key view): a popped-out page then held the keyboard, not the window,
  /// and D or ⌘W went to the page.
  private var waitsForOrderIn = false

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard role == .miniWindow, let window, !window.isVisible, !waitsForOrderIn else { return }
    waitsForOrderIn = true
    // `MiniWindowRegistry.open` shows the window in the same turn it's made (`showWindow`), so this runs after.
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.waitsForOrderIn else { return }
        self.waitsForOrderIn = false
        self.needsLayout = true
      }
    }
  }

  override func layout() {
    super.layout()
    container.frame = bounds
    updateBrowser()
  }

  /// `updateBrowser(in:coordinator:)`.
  private func updateBrowser() {
    let frame = CGRect(origin: .zero, size: bounds.size)
    container.layer?.cornerRadius = cornerRadius
    container.cutBack(by: cutBack, cornerRadius: cornerRadius)
    guard !waitsForOrderIn else { return }
    attach.update(tab, runtime: app.runtime, owned: shown.showsPage && !pageCovered, frame: frame)
  }

  override func removeFromSuperview() {
    attach.dismantle()
    super.removeFromSuperview()
  }
}

/// The HTML fullscreen window's content, in AppKit: black, the page edge to edge (no radius, no margins) until it's on
/// its way out; the window takes the page's title.
///
/// Not built yet: the stuck or crashed page's frost and card (`Stub`).
@MainActor
final class HTMLFullscreenRoot: NSView {
  private let app: AppState
  private let tab: BrowserTab
  private let state: HTMLFullscreenWindowState
  private let host: BrowserHost
  /// Stuck or crashed: `PageTroubleOverlay` over the whole window (it fades itself in and out).
  private let trouble: PageTroubleOverlay
  /// The page's own cards (an alert, a question, its pop-up: `PageCards`) over it here, where it is.
  private let pageCards = PageCardsLayerView()
  private var observation: StateObservation?
  private weak var hostWindow: NSWindow?
  /// The page is on its way out (read outside layout).
  private var isEnding = false
  /// The page's view is in this window now (its host attached it).
  var onPageAttached: (() -> Void)?

  init(app: AppState, tab: BrowserTab, state: HTMLFullscreenWindowState, window: NSWindow) {
    self.app = app
    self.tab = tab
    self.state = state
    hostWindow = window
    host = BrowserHost(app: app, tab: tab, role: .fullscreenWindow)
    trouble = PageTroubleOverlay(app: app, tab: tab)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.cgColor
    addSubview(host)
    // Over the page and its trouble card (which goes in right above the page).
    addSubview(pageCards)
    setAccessibilityIdentifier("htmlFullscreen")
    host.onAttachmentChanged = { [weak self] in
      guard let self, self.host.hasAttachedPage else { return }
      self.onPageAttached?()
    }
    // Value-compared: a page rewriting the same title (or a load report its title is read through) updates nothing.
    observation = StateObservation(value: { [weak self] in self?.readShown() }, changed: { [weak self] _ in self?.update() })
    update()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The `htmlFullscreen` id sits on the window's root, which isn't an element: the page's view and the stuck or
  /// crashed page's card carry it, the card over its own `content.pageTrouble` (a page's view reads a container's id
  /// too: the raccoon game's web view, axids 26 Nov). The page's view is the tab's own and goes back to its pane after:
  /// it gets its own id back as it leaves (`handed`).
  override func accessibilityChildren() -> [Any]? {
    handed.identified(accessibilityIdentifier(), super.accessibilityChildren() ?? [], in: self)
  }

  /// The ids `htmlFullscreen` went over, put back as the page leaves (else the page keeps it in its pane).
  private let handed = AccessibilityFixes.HandedIDs()

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { handed.restore() }
  }

  override var isFlipped: Bool { true }

  /// What `update` (and the layout after it) follows, compared as a whole.
  private func readShown() -> Reads {
    var r = Reads()
    r.add(state.isEnding)
    r.add(tab.titleForWindow)
    r.add(tab.liveState.trouble)
    // `.preferredColorScheme(palette.resolvedColorScheme)`: a theme change while it's up is followed.
    r.add(app.palette.resolvedColorScheme)
    return r
  }

  private func update() {
    hostWindow?.title = tab.titleForWindow
    appearance = NSAppearance(named: app.palette.resolvedColorScheme == .dark ? .darkAqua : .aqua)
    isEnding = state.isEnding
    pageCards.show(isEnding ? nil : tab.id, app: app, style: .pane, keysBlocked: false)
    needsLayout = true
  }

  override func layout() {
    super.layout()
    // Stored state only (`isEnding`).
    host.isHidden = isEnding
    if isEnding {
      if host.superview != nil { host.removeFromSuperview() }
      handed.restore()
    } else {
      if host.superview == nil { addSubview(host) }
      host.frame = bounds
      // What the page's view and the card are called of their own, read here, out of any accessibility request; the host
      // laid out first, so the page view it shows is in it to be read (AppKit lays out top-down).
      host.layoutSubtreeIfNeeded()
      handed.keep(host)
      handed.keep(trouble)
    }
    // `if !state.isEnding { … PageTroubleOverlay }`.
    if isEnding {
      trouble.removeFromSuperview()
    } else {
      if trouble.superview == nil { addSubview(trouble, positioned: .above, relativeTo: host) }
      trouble.frame = bounds
      pageCards.frame = bounds
    }
  }
}

/// The Quick Search panel's content, in AppKit: the command bar alone at the panel's top right (12 pt from the screen's
/// corner, room for its glass shadow left of it and below), at its own height (cut at the bottom on a short screen);
/// the panel takes the bar's size, and closes once the bar goes.
@MainActor
final class QuickSearchPanelView: NSView {
  private let system: CommandSystem
  private let app: AppState
  private let maxHeight: CGFloat
  private let resized: @MainActor (CGSize) -> Void
  private let closed: @MainActor () -> Void
  private let barShadow = CardShadow(style: .glassPanel)
  private var bar: LazySearch?
  private var barModalID: UUID?
  private var observation: StateObservation?
  private var wasShown = false
  private var reported: CGSize?
  /// The bar's modal, read outside layout.
  private var shownModal: Modal?

  init(system: CommandSystem, app: AppState, maxHeight: CGFloat, resized: @escaping @MainActor (CGSize) -> Void,
       closed: @escaping @MainActor () -> Void) {
    self.system = system
    self.app = app
    self.maxHeight = maxHeight
    self.resized = resized
    self.closed = closed
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(barShadow)
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.system.env.modals.modal
      _ = self.system.env.modals.modalID
      _ = self.app.palette.resolvedColorScheme
    }, changed: { [weak self] _ in self?.update() })
    update()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func update() {
    // The panel follows the palette while the bar stays open.
    appearance = NSAppearance(named: app.palette.resolvedColorScheme == .dark ? .darkAqua : .aqua)
    let modals = system.env.modals
    shownModal = modals.modal
    if let modal = modals.modal, modal.isQuickSearch, case .lazySearch(let request) = modal {
      wasShown = true
      if barModalID != modals.modalID {
        bar?.removeFromSuperview()
        let view = LazySearch(system: system, app: app, model: system.lazySearchModel(modalID: modals.modalID, request: request),
                                  sessionID: modals.modalID)
        addSubview(view)
        bar = view
        barModalID = modals.modalID
      }
    } else {
      bar?.removeFromSuperview()
      bar = nil
      barModalID = nil
      if wasShown {
        wasShown = false
        let closed = self.closed
        Task { @MainActor in closed() }
      }
    }
    needsLayout = true
  }

  /// The panel takes the bar's size (`QuickSearchPanel.fit`) by setting this view's frame: the bar is placed again from
  /// the new size's corner.
  override func setFrameSize(_ newSize: NSSize) {
    let old = frame.size
    super.setFrameSize(newSize)
    if newSize != old { needsLayout = true }
  }

  override func layout() {
    super.layout()
    guard let bar, let modal = shownModal else {
      barShadow.frame = bounds
      barShadow.isHidden = true
      return
    }
    let dimensions = ModalLayout.dimensions(for: modal)
    let width = dimensions.width.map { min($0, QuickSearchPanel.barWidth) } ?? QuickSearchPanel.barWidth
    if bar.frame.width != width { bar.frame.size.width = width; bar.layoutSubtreeIfNeeded() }
    let height = min(dimensions.height ?? bar.fittingHeight, maxHeight)
    // The bar's size goes to the panel first: the panel takes it here (`resized` → `QuickSearchPanel.fit` sets this
    // view's frame), and the bar is placed from that size's top-right corner. Placed first, from the size the panel had
    // (the 560 pt it's made at, at the first showing), the bar sat 12 pt past the panel's left edge, cut straight there,
    // and nothing laid it out again.
    let size = CGSize(width: width, height: height)
    if reported != size {
      reported = size
      resized(size)
    }
    barShadow.frame = bounds
    let inset = QuickSearchPanel.cornerInset
    bar.frame = CGRect(x: bounds.width - inset - width, y: inset, width: width, height: height)
    barShadow.isHidden = false
    // At the screen's corner: its shadow fades out within the room the panel leaves on the right (the corner inset) and
    // below (`shadowRoom`, less on a short screen); above it there is none (QuickSearchPanelView's `shadowRoom`).
    // Below: none (nil) until the panel has its size, both its heights known.
    let below = bounds.height > 0 ? max(0, bounds.height - inset - height) : nil
    barShadow.show([CardShadow.Card(rect: bar.frame.insetBy(dx: 1, dy: 1), cornerRadius: 13, coverRadius: 13)],
                   fade: ShadowFade(bottom: below, trailing: inset), animation: nil)
  }
}
