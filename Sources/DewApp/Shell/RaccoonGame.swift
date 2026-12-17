import AppKit
import DewCore
import WebKit


/// Catch the Raccoon on its own page: the bundled page in macOS's own `WKWebView`, never Dew's engine, made only when
/// the person asks for the game and gone with its page (`RaccoonGamePage`). Locked down:
/// - our own file, read from the app (`CatchTheRaccoon.html`) and loaded as a string with no base address, so its origin
///   is shared with nothing;
/// - no network: an offline page's policy (`OfflinePagePolicy.contentSecurityPolicy`) first in its `<head>` and its rule
///   list (`OfflinePageRules`), which blocks every address; nothing loads without the rule list;
/// - a store of its own that's never written to disk; no navigation after Dew's own load, no windows, no panels;
/// - Lockdown Mode, as Dew Agent's views;
/// - one message handler, for its best score, its sound switch and its tabs (`RaccoonGame.message`), kept in
///   `UserDefaults`; on a private page it starts from nothing and keeps nothing (`RaccoonGame.keeps`).
@MainActor
final class RaccoonGameWebView: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
  /// The game's web view now, for E2E (`evaluateJavaScript` on what's drawn).
  static weak var live: LockedWebView?
  /// Each game page's game, for Dew's keyboard focus.
  private static let games = NSMapTable<NSString, LockedWebView>.strongToWeakObjects()

  /// The game shown on page `tabID`, if any.
  static func game(for tabID: UUID) -> LockedWebView? { games.object(forKey: tabID.uuidString as NSString) }

  /// The game whose web view is, or holds, `view`.
  static func game(containing view: NSView) -> LockedWebView? {
    var current: NSView? = view
    while let v = current {
      if let web = v as? LockedWebView, web.gameTabID != nil { return web }
      current = v.superview
    }
    return nil
  }

  /// The bundled page with Dew's policy first in its `<head>`, or nil when the app doesn't carry it.
  static func document(bundle: Bundle = .main) -> String? {
    guard let url = bundle.url(forResource: RaccoonGame.resource, withExtension: "html"),
          let html = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    let policy = #"<meta http-equiv="Content-Security-Policy" content="\#(OfflinePagePolicy.contentSecurityPolicy)">"#
    guard let head = html.range(of: "<head>", options: .caseInsensitive) else { return policy + html }
    var out = html
    out.insert(contentsOf: policy, at: head.upperBound)
    return out
  }

  let web: LockedWebView
  private let defaults: UserDefaults
  private let isPrivate: Bool
  private let tookKeyboard: () -> Void
  private let failed: () -> Void
  /// Those tabs are rows in Dew's sidebar: the game draws none of its own (`RaccoonGame.bootstrapScript`).
  private let rows: Bool
  /// Which of the tabs a raccoon has now / is out at the sidebar for (`RaccoonGame.Message`); 0 when the view goes.
  private let taken: (Int) -> Void
  private let raid: (Int) -> Void
  /// With `rows`: the page is in, with its sprites (nil: none to be had); and the view is gone, or failed.
  private let began: (RaccoonSprites?) -> Void
  private let ended: () -> Void
  /// Still on its page (`dismantle` clears it).
  private(set) var attached = true
  /// Dew's own first load has been let through; nothing after it navigates the view.
  private var loaded = false

  /// `makeNSView`. `tabNames`: the names its tabs carry (the person's own pages, `RaccoonTabs`), nil for made-up ones.
  init(tabID: UUID, defaults: UserDefaults, isPrivate: Bool, tookKeyboard: @escaping () -> Void, failed: @escaping () -> Void,
       tabNames: [String]?, rows: Bool, taken: @escaping (Int) -> Void, raid: @escaping (Int) -> Void,
       began: @escaping (RaccoonSprites?) -> Void, ended: @escaping () -> Void) {
    self.defaults = defaults
    self.isPrivate = isPrivate
    self.tookKeyboard = tookKeyboard
    self.failed = failed
    self.rows = rows
    self.taken = taken
    self.raid = raid
    self.began = began
    self.ended = ended
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.preferences.javaScriptCanOpenWindowsAutomatically = false
    config.preferences.isFraudulentWebsiteWarningEnabled = false
    config.preferences.isElementFullscreenEnabled = false
    config.mediaTypesRequiringUserActionForPlayback = .all
    config.defaultWebpagePreferences.allowsContentJavaScript = true
    config.defaultWebpagePreferences.isLockdownModeEnabled = true
    RaccoonGame.carryFormerKeys(defaults)
    let keeps = RaccoonGame.keeps(isPrivate: isPrivate)
    let best = keeps ? defaults.integer(forKey: RaccoonGame.bestKey) : 0
    let sound = keeps ? defaults.bool(forKey: RaccoonGame.soundKey) : false
    config.userContentController.addUserScript(
      WKUserScript(source: RaccoonGame.bootstrapScript(best: best, sound: sound, tabs: keeps ? tabNames : nil, rows: keeps && rows),
                   injectionTime: .atDocumentStart, forMainFrameOnly: true))
    web = LockedWebView(frame: .zero, configuration: config)
    super.init()
    config.userContentController.add(RaccoonMessageHandler(self), name: RaccoonGame.handler)
    web.takesKeys = true
    web.gameTabID = tabID
    web.tookKeyboard = { [weak self] in
      guard let self, self.attached else { return }
      self.tookKeyboard()
    }
    Self.games.setObject(web, forKey: tabID.uuidString as NSString)
    web.navigationDelegate = self
    web.uiDelegate = self
    web.allowsBackForwardNavigationGestures = false
    web.allowsMagnification = false
    web.allowsLinkPreview = false
    web.isInspectable = false
    web.setAccessibilityLabel(DewPage.catchTheRaccoon.title)
    // Hidden until its page is in (`didFinish`): a web view draws white before that.
    web.alphaValue = 0
    Self.live = web

    guard let html = Self.document() else {
      NSLog("Catch the Raccoon: the app carries no CatchTheRaccoon.html")
      DispatchQueue.main.async { failed() }
      return
    }
    OfflinePageRules.withRuleList { [weak web, weak self] list in
      guard let web, self?.attached == true else { return }
      // No rule list, no page: it would load with nothing but its policy between it and the network.
      guard let list else { return failed() }
      web.configuration.userContentController.add(list)
      web.loadHTMLString(html, baseURL: nil)
    }
  }

  /// `dismantleNSView`: gone from its page, no tab is a raccoon's any more, and a load, failure or focus callback still on
  /// its way does nothing.
  func dismantle() {
    guard attached else { return }
    raid(0)
    taken(0)
    ended()
    attached = false
    web.tookKeyboard = nil
    web.navigationDelegate = nil
    web.uiDelegate = nil
    web.stopLoading()
    web.configuration.userContentController.removeAllScriptMessageHandlers()
    // The keyboard goes back to the window (Dew's own keys, then the page), not to a view that's gone.
    if let window = web.window, let responder = window.firstResponder as? NSView, responder === web || responder.isDescendant(of: web) {
      window.makeFirstResponder(nil)
    }
    if Self.live === web { Self.live = nil }
    if let tabID = web.gameTabID, Self.games.object(forKey: tabID.uuidString as NSString) === web {
      Self.games.removeObject(forKey: tabID.uuidString as NSString)
    }
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
    if !loaded, action.targetFrame?.isMainFrame == true, action.request.url?.absoluteString == "about:blank" {
      loaded = true
      return decisionHandler(.allow)
    }
    decisionHandler(.cancel)
  }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
               windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

  /// The game listens for keys (Space starts it): it takes the keyboard once its page is in, as the person's click on
  /// Play asked for it. Otherwise Space would go on to Dew, which opens the command bar.
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard attached else { return }
    webView.alphaValue = 1
    // Not from a field the person is typing in by now (the address bar, opened while the page came in): the bar's
    // closing gives the game the keyboard (`AppState.modalPresentationDidChange`).
    if !(webView.window?.firstResponder is NSText) { webView.window?.makeFirstResponder(webView) }
    // The sidebar's rows are the tabs: Dew draws the raccoons out there itself, with the page's own sprites.
    guard rows else { return }
    webView.evaluateJavaScript(RaccoonSprites.script) { [weak self] value, _ in
      MainActor.assumeIsolated {
        guard let self, self.attached else { return }
        self.began(RaccoonSprites(json: value))
      }
    }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { fail() }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { fail() }
  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }
  private func fail() { if attached { raid(0); taken(0); ended(); failed() } }

  func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
               completionHandler: @escaping @MainActor () -> Void) { completionHandler() }
  func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
               completionHandler: @escaping @MainActor (Bool) -> Void) { completionHandler(false) }
  func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
               initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
    completionHandler(nil)
  }
  func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
               completionHandler: @escaping @MainActor ([URL]?) -> Void) { completionHandler(nil) }
  func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
               type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
    decisionHandler(.deny)
  }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.name == RaccoonGame.handler, message.frameInfo.isMainFrame, RaccoonGame.keeps(isPrivate: isPrivate),
          let said = RaccoonGame.message(message.body) else { return }
    switch said {
    case .best(let score):
      let stored = defaults.integer(forKey: RaccoonGame.bestKey)
      let kept = RaccoonGame.keptBest(stored: stored, reported: score)
      if kept != stored { defaults.set(kept, forKey: RaccoonGame.bestKey) }
    case .sound(let on):
      defaults.set(on, forKey: RaccoonGame.soundKey)
    case .taken(let mask):
      if attached { taken(mask) }
    case .raid(let mask):
      if attached { raid(mask) }
    }
  }
}

/// Catch the Raccoon's own page (RaccoonGameView.swift's `RaccoonGamePage`, in AppKit; PageCard's `showDewPage`). In
/// Main the game fills the whole page area under the top bar, on the game's night sky (the band too, `PaneToolbarTint`):
/// nothing but the sky until its tabs are dealt (`RaccoonTabs.settle`), then the game. While it is on screen the window is
/// in the Dark theme (`AppState.setRaccoonNight`). In the split screen's side pane it never plays: the offer (the raccoon,
/// the name, one line and "Play in Main"), in Dark. The page that offered the game loading again closes it
/// (`AppState.raccoonGameIsOver`).
@MainActor
final class RaccoonGamePage: NSView, DewPageView {
  /// What makes a game its own: a new view for another page, or the page turned private.
  struct Identity: Hashable {
    let tab: UUID
    let isPrivate: Bool
  }

  private let app: AppState
  let tab: BrowserTab
  let identity: Identity
  /// The page area under the band: the game's place (`content.raccoonGame`), or the offer's.
  private let board = Flipped()
  /// Its id (`content.raccoonGame`, in Main) goes to the element in it, the game's web view, which reads it (axids,
  /// 26 Nov: AXGroup "Catch the Raccoon").
  private final class Flipped: NSView {
    override var isFlipped: Bool { true }
    override func accessibilityChildren() -> [Any]? {
      AccessibilityFixes.identified(accessibilityIdentifier(), super.accessibilityChildren() ?? [])
    }
  }
  private var offer: RaccoonOffer?
  private var game: RaccoonGameWebView?
  /// The pages whose names this page's game uses for its tabs: dealt once, so the game's tabs and Dew's rows agree.
  private var tabs = RaccoonTabs()
  private var dealt: RaccoonTabs.Deal?
  private var dealing: Task<Void, Never>?
  /// This view has asked for the Dark theme (`setRaccoonNight(true)`), to be given back once.
  private var night = false
  private var topInset: CGFloat = 0
  private let cutMask = StillShapeLayer()
  /// What it shows, read outside layout: the side pane or Main, and whether the page that offered the game
  /// loaded again.
  private struct Shown: Equatable {
    var side = false
    var offeringPageLoaded = false
  }
  private var shown = Shown()
  private var observation: StateObservation?

  init(app: AppState, tab: BrowserTab) {
    self.app = app
    self.tab = tab
    identity = Identity(tab: tab.id, isPrivate: app.runtime.isPrivate(tab))
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = RaccoonGame.nightColor.cgColor
    addSubview(board)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func readShown() -> Shown {
    var s = Shown()
    s.side = tab.displayInSideView
    // The page whose "No internet!" card opened the game has loaded again (the internet is back).
    if let id = tab.liveState.raccoonOfferedBy, let page = app.library.tab(withID: id) {
      s.offeringPageLoaded = page.liveState.loadPhase == .loaded(nil)
    }
    return s
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      guard observation == nil else { return }
      shown = readShown()
      observation = StateObservation(value: { [weak self] in self?.readShown() }, changed: { [weak self] _ in self?.shownChanged() })
      // `.onAppear`: that page loaded while the game was not shown, and the person came back to the game: it is theirs
      // to close now.
      if shown.offeringPageLoaded { tab.liveState.raccoonOfferedBy = nil }
      show()
    } else {
      // Gone from the window: the game goes, the window has its own theme again.
      observation?.cancel()
      observation = nil
      tearDown()
    }
  }

  private func shownChanged() {
    let now = readShown()
    let was = shown
    shown = now
    // `.onChange(of: offeringPageLoaded)`: the internet is back and the page that offered the game loaded: that page is
    // shown again and the game closes, with every row back (its view going clears them).
    if now.offeringPageLoaded, !was.offeringPageLoaded { app.raccoonGameIsOver(tab) }
    if now.side != was.side {
      tearDown()
      show()
    }
  }

  /// Main: the game (once its tabs are dealt) and the Dark theme; the side pane: the offer.
  private func show() {
    guard window != nil else { return }
    if shown.side {
      // The offer has its own id (`content.raccoonGame.offer`); the game's is only Main's.
      board.setAccessibilityIdentifier(nil)
      let view = offer ?? {
        let view = RaccoonOffer(app: app)
        board.addSubview(view)
        offer = view
        return view
      }()
      view.frame = board.bounds
      return
    }
    // One container whatever is in it (`content.raccoonGame`), so the theme and the deal are the page's.
    board.setAccessibilityIdentifier("content.raccoonGame")
    ViewAnchors.tag(board, "content.raccoonGame")
    if !night {
      night = true
      app.setRaccoonNight(true)
    }
    if let dealt {
      startGame(dealt)
    } else if dealing == nil {
      // The game starts once its tabs are dealt: at once as a rule, a moment later when the sidebar's rows are not laid
      // out yet (back from another workspace, at launch). Until then: the night sky.
      dealing = Task { @MainActor [weak self] in
        guard let self, let deal = await self.tabs.settle(for: self.tab, app: self.app) else { return }
        // Torn down meanwhile (a newer deal may be under way): this one is over.
        guard !Task.isCancelled else { return }
        self.dealing = nil
        self.dealt = deal
        self.startGame(deal)
      }
    }
  }

  private func startGame(_ dealt: RaccoonTabs.Deal) {
    guard game == nil, window != nil, !shown.side else { return }
    let app = self.app, tab = self.tab, tabs = self.tabs
    let pages = dealt.pages.map { $0.id }
    let made = RaccoonGameWebView(
      tabID: tab.id, defaults: app.defaults, isPrivate: identity.isPrivate,
      tookKeyboard: { app.gameTookKeyboard(tab) }, failed: {},
      tabNames: dealt.pages.isEmpty ? nil : dealt.pages.map { $0.name }, rows: dealt.rows,
      taken: { mask in tabs.taken = mask; app.raccoons(raid: tabs.raid, taken: mask, of: pages) },
      raid: { mask in tabs.raid = mask; app.raccoons(raid: mask, taken: tabs.taken, of: pages) },
      began: { app.raccoonGameBegan(tab, pages: pages, sprites: $0) },
      ended: { app.raccoonLayer?.end() })
    game = made
    made.web.frame = board.bounds
    made.web.autoresizingMask = [.width, .height]
    board.addSubview(made.web)
  }

  /// Leaving the window: the game is dismantled, the deal is over, the Dark theme is given back.
  private func tearDown() {
    dealing?.cancel()
    dealing = nil
    if let game {
      game.dismantle()
      game.web.removeFromSuperview()
      self.game = nil
    }
    dealt = nil
    tabs = RaccoonTabs()
    offer?.removeFromSuperview()
    offer = nil
    board.setAccessibilityIdentifier(nil)
    ViewAnchors.untag(board)
    if night {
      night = false
      app.setRaccoonNight(false)
    }
  }

  override func layout() {
    super.layout()
    board.frame = CGRect(x: 0, y: topInset, width: bounds.width, height: max(0, bounds.height - topInset))
    offer?.frame = board.bounds
  }

  func setTopInset(_ inset: CGFloat, animation: Animation?) {
    guard inset != topInset else { return }
    topInset = inset
    let frame = CGRect(x: 0, y: inset, width: bounds.width, height: max(0, bounds.height - inset))
    if animation == nil || board.frame == .zero { board.frame = frame } else { LayerMotion.set(board, frame: frame, animation: animation) }
    needsLayout = true
  }

  /// `peekCutBack`: cut back by `inset` with `radius` corners, moved on `animation` (the Peek's spring).
  func cut(inset: CGFloat, radius: CGFloat, animation: Animation?) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    cutMask.frame = bounds
    cutMask.fillColor = NSColor.black.cgColor
    if layer?.mask !== cutMask { layer?.mask = cutMask }
    CATransaction.commit()
    let rect = bounds.insetBy(dx: inset, dy: inset)
    LayerMotion.set(cutMask, path: Shapes.roundedRect(rect, radius: min(radius, rect.width / 2, rect.height / 2)),
                        animation: animation)
  }
}

/// The side pane's offer (RaccoonGamePage's `offer`): the raccoon (30 pt bold in 34 pt), 10 pt above the name (18 pt bold)
/// and, 4 pt under it, "Needs more room. It plays in Main." (callout, secondary, at most 3 lines), 10 pt above "Play in
/// Main" (`RaccoonPlayButton`, filled); 10 pt in, centered, in Dark.
@MainActor
final class RaccoonOffer: NSView {
  private let icon = Label(labelWithString: "🦝")
  private let title = WrapLabel(wrappingLabelWithString: DewPage.catchTheRaccoon.title)
  private let text = WrapLabel(wrappingLabelWithString: "Needs more room. It plays in Main.")
  private let button: ContentNavigationButton

  init(app: AppState) {
    button = RaccoonPlayButton.make(app: app, style: .mainAlt, title: "Play in Main")
    super.init(frame: .zero)
    appearance = NSAppearance(named: .darkAqua)
    DewType.track(icon, 30, weight: .bold)
    icon.alignment = .center
    DewType.track(title, 18, weight: .bold)
    title.alignment = .center
    title.textColor = .labelColor
    DewType.track(text, 12)
    text.alignment = .center
    text.textColor = .secondaryLabelColor
    text.maximumNumberOfLines = 3
    text.cell?.truncatesLastVisibleLine = true
    for view in [icon, title, text, button] as [NSView] { addSubview(view) }
    setAccessibilityIdentifier("content.raccoonGame.offer")
    ViewAnchors.tag(self, "content.raccoonGame.offer")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The offer's `content.raccoonGame.offer` is set on a container that isn't an element: each element in it carries
  /// the id (`AccessibilityFixes.identified`).
  override func accessibilityChildren() -> [Any]? {
    AccessibilityFixes.identified(accessibilityIdentifier(), super.accessibilityChildren() ?? [])
  }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let area = bounds.insetBy(dx: 10, dy: 10)
    let width = max(0, area.width)
    let th = ceil(title.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height)
    let xh = ceil(text.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height)
    let bs = button.fittingSize
    let total = 34 + 10 + th + 4 + xh + 10 + bs.height
    var y = area.minY + max(0, (area.height - total) / 2)
    let es = icon.intrinsicContentSize
    icon.frame = CGRect(x: area.midX - es.width / 2, y: y + (34 - es.height) / 2, width: es.width, height: es.height)
    y += 34 + 10
    title.frame = CGRect(x: area.minX, y: y, width: width, height: th)
    y += th + 4
    text.frame = CGRect(x: area.minX, y: y, width: width, height: xh)
    y += xh + 10
    button.frame = CGRect(x: area.midX - bs.width / 2, y: y, width: bs.width, height: bs.height)
  }
}

/// "Catch the Raccoon!": the "No internet!" card's main button, with ↩ (design rule K4), filled in the accent (the side's
/// in a side page, `ErrorPage`), and the game page's offer in the side pane ("Play in Main", filled, the side's accent).
/// Either way the game opens in Main (`AppState.playCatchTheRaccoon`). `offeredBy`: the page whose "No internet!" card
/// the button is on (the game closes when it loads again). On the card it's as wide as the buttons it's stacked with: the
/// card's layout sets its width (`ErrorPage`), and its title stays centered in it.
@MainActor
enum RaccoonPlayButton {
  /// The game's name as the card offers it: the button's title, and the card's raccoon's tooltip and VoiceOver name.
  static let title = RaccoonGame.playTitle

  static func make(app: AppState, style: ContentNavigationButton.Style, title: String = RaccoonPlayButton.title,
                   keys: [String] = [], offeredBy: BrowserTab? = nil) -> ContentNavigationButton {
    let button = ContentNavigationButton(app: app, title: title, style: style, keys: keys)
    button.action = { [weak app, weak offeredBy] in app?.playCatchTheRaccoon(offeredBy: offeredBy) }
    button.setAccessibilityIdentifier(RaccoonGame.playButtonID)
    ViewAnchors.tag(button, RaccoonGame.playButtonID)
    return button
  }
}

/// The person's own pages a game's tabs are named after (RaccoonGameView.swift's `RaccoonTabs`, line for line): up to five
/// of the game's workspace's Main pages, in the sidebar's order: a page with a title of its own (or the person's own name
/// for it), never its address or its search; no private page, none of Dew's own pages. A private game gets none.
@MainActor
final class RaccoonTabs {
  typealias Deal = (pages: [(id: UUID, name: String)], rows: Bool)
  private var dealt: Deal?
  /// The rows found on screen at the last look and where, and how many looks in a row found just that: the tabs are
  /// dealt from a sidebar at rest (`RaccoonGame.dealWaits`).
  private var lastLook: [UUID: NSRect] = [:]
  private var steadyLooks = 0
  /// What the game last said of them (`RaccoonGame.Message`).
  var raid = 0, taken = 0

  /// The pages, and whether they are in play as rows (`RaccoonTabs.deal`). Nil: not yet.
  func deal(for game: BrowserTab, app: AppState, waited: TimeInterval) -> Deal? {
    if let dealt { return dealt }
    var eligible: [(id: UUID, name: String)] = []
    if !app.runtime.isPrivate(game), let workspace = game.workspace {
      for page in workspace.primaryTabs {
        guard !page.isNativePage, !app.runtime.isPrivate(page), !page.isPrivatePage, SearchTerms.extract(from: page.url) == nil,
              let title = [page.overriddenTitle, page.title].compactMap({ $0 }).first(where: { !$0.isEmpty }),
              let name = RaccoonGame.tabNames([title]).first else { continue }
        eligible.append((page.id, name))
      }
    }
    var onScreen: [(id: UUID, name: String)] = []
    var look: [UUID: NSRect] = [:]
    if let window = app.window, app.layout.sidebarVisible {
      for page in eligible {
        guard let frame = RaccoonRows.onScreen(page.id, in: window) else { continue }
        onScreen.append(page)
        look[page.id] = frame
      }
    }
    steadyLooks = look == lastLook ? steadyLooks + 1 : 1
    lastLook = look
    if RaccoonGame.dealWaits(eligible: eligible.count, onScreen: onScreen.count, steadyLooks: steadyLooks,
                             sidebarShown: app.layout.sidebarVisible, waited: waited) {
      return nil
    }
    let atRest = steadyLooks >= RaccoonGame.dealSteadyLooks
    let result: Deal
    if !onScreen.isEmpty, atRest {
      result = (pages: Array(onScreen.prefix(RaccoonGame.tabCount)), rows: true)
    } else if app.layout.sidebarVisible {
      result = (pages: [], rows: false)
    } else {
      result = (pages: Array(eligible.prefix(RaccoonGame.tabCount)), rows: false)
    }
    dealt = result
    return result
  }

  /// The deal, as soon as it can be made: looked at again every 50 ms while it waits. Nil: the view went meanwhile.
  func settle(for game: BrowserTab, app: AppState) async -> Deal? {
    let began = CACurrentMediaTime()
    while !Task.isCancelled {
      if let deal = deal(for: game, app: app, waited: CACurrentMediaTime() - began) { return deal }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return nil
  }
}

/// The trash a raccoon leaves in the row of a page whose tab it took (RaccoonGameView.swift's `RaccoonTrash`, the same
/// bits): the first stands where the page's icon was (`Favicon`), the rest where its name was (`TabRow`).
enum RaccoonTrash {
  private static let all = ["🍌", "🥫", "🐟", "🍕", "🧦", "🥡", "🍎", "🦴"]

  static func bits(for id: UUID) -> [String] {
    let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
    return (0..<4).map { all[Int(bytes[$0 * 3]) % all.count] }
  }
}

extension RaccoonGame {
  /// The game's night sky (`#0b0e22`, the page's background; RaccoonGameView.swift's `night` / `nightRGBA`): behind the
  /// game while it loads, around its board, and the top bar's band over its page.
  static let nightRGBA = RGBA(r: 11 / 255, g: 14 / 255, b: 34 / 255)
  static var nightColor: NSColor { NSColor(srgbRed: 11 / 255, green: 14 / 255, blue: 34 / 255, alpha: 1) }
  /// The play button's identifier (the card's and the side offer's: one of them is on screen for a pane).
  static let playButtonID = "content.errorPage.raccoonGame.play"
}

/// The handler without the content controller holding the game (it would never be freed).
private final class RaccoonMessageHandler: NSObject, WKScriptMessageHandler {
  weak var target: WKScriptMessageHandler?
  init(_ target: WKScriptMessageHandler) { self.target = target }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    target?.userContentController(controller, didReceive: message)
  }
}
