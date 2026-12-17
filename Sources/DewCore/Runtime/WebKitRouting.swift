import AppKit
import Foundation

/// Another browser on this Mac that can play protected video, offered beside Safari as "Open in <name>"
/// (`WebKitRouting.otherBrowser()`): in a DRM-list page's menu and on the protected-video bar.
public struct ProtectedVideoBrowser: Equatable, Sendable {
  public let bundleID: String
  /// Short, for the label: "Edge", not "Microsoft Edge".
  public let name: String
  public init(bundleID: String, name: String) { self.bundleID = bundleID; self.name = name }
}

/// The bar over a page whose protected video can't play (the funnel's last step): "This video can't play in Dew", Open
/// in Safari, Open in <another browser that plays protected video> (when one is installed), and Try in WebKit or Load in
/// Chromium as the funnel offers.
public struct ProtectedVideoBar: Equatable, Sendable {
  public enum Reason: Sendable, Equatable {
    /// An explicit error (`ProtectedPlaybackClassifier`).
    case failed
    /// No key for a while, no error ("This video isn't playing"): a Chromium page, or a WebKit page that stays.
    case stalled
    /// The switch was turned off while this WebKit page held something a reload would lose (typed, or a form post's).
    case routingOff
  }
  public var offer: ProtectedVideoFunnel.BarOffer
  public var reason: Reason
  /// The bar's second browser (`WebKitRouting.otherBrowser()`, when the bar came up); nil: none installed.
  public var otherBrowser: ProtectedVideoBrowser?
  /// Bumped for each bar: one shown again after it was dismissed is a new one. Its actions act only while it's up.
  public var serial: Int
  public init(offer: ProtectedVideoFunnel.BarOffer, reason: Reason = .failed, otherBrowser: ProtectedVideoBrowser?, serial: Int) {
    self.offer = offer; self.reason = reason; self.otherBrowser = otherBrowser; self.serial = serial
  }
}

/// WebKit routing in the running app (Settings › Advanced › Experimental "Play protected video with WebKit"): which
/// engine a page opens in and when it switches (`EngineRouter`, `EngineSwitchLock`, `DRMRouteMatcher`),
/// protected playback's failures (`ProtectedPlaybackClassifier`) through the visit's funnel (`ProtectedVideoFunnel`):
/// WebKit fails → Chromium by itself; Chromium fails → the bar. The page menu's manual exits are saved per site
/// (`PagePreference.engine`). The sign-in carry-over (`WebKitCookiePort`) runs before a service's first WebKit page in a
/// profile, and the one-time sign-in note on its first sign-in page there. Off (the switch, or an engine without WebKit:
/// `RoutingEngine`), nothing here runs: `isOn` is the only thing asked.
@MainActor
public final class WebKitRouting {
  private unowned let runtime: TabRuntime
  public let failures: WebKitPlaybackFailures
  private let defaults: UserDefaults
  private var pages: [UUID: Page] = [:]
  /// Pages another page opened (popups, `target=_blank`): they keep their opener's engine for their whole life. Gone
  /// with the page (`browserClosed`).
  private var children: Set<BrowserID> = []
  private var barSerial = 0
  /// The cookie ports under way, per service, profile and account: a second page entering the service waits for the
  /// first's (one import at a time, never two racing for the same store).
  private var portsInFlight: [String: Task<Bool, Never>] = [:]

  private struct Page {
    var lock = EngineSwitchLock()
    var funnel = ProtectedVideoFunnel()
    /// In WebKit because the list put it there (not the person's choice): a failure there goes to Chromium by itself.
    var automaticWebKit = false
    /// The committed document came from a GET without a body: it can be loaded again by its address.
    var replayable = true
    /// The navigation under way: whether its latest request (a redirect's too) is one; the document's once it commits.
    var pendingReplayable = true
    /// Something was typed into the committed document (a reload would lose it).
    var edited = false
    /// Counts the page's main-frame navigations: a deferred load or switch goes only if none began since.
    var serial = 0
    /// The services (`WebKitPlaybackFailures.key`) whose cookie port this page tried: once per page (one that couldn't
    /// run is tried again by the next page entering the service).
    var portTried: Set<String> = []
    /// The bar's Try in WebKit / Load in Chromium for this visit (its site): it wins over the site's saved choice until
    /// the visit ends, and isn't saved.
    var barChoice: (site: String, engine: PageEngine)?
  }

  /// An app with this bundle id is on this Mac (`otherBrowser()`). Tests set it.
  public var isInstalled: @MainActor (String) -> Bool = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
  /// The bundle id of the app that opens web links (the person's default browser), or nil. Tests set it.
  public var defaultBrowser: @MainActor () -> String? = {
    guard let url = URL(string: "https://example.com"), let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
    return Bundle(url: app)?.bundleIdentifier
  }
  /// Opens `url` in the app with that bundle id; false when it isn't there. Tests record instead.
  public var openInApp: @MainActor (URL, String) -> Bool = { url, bundleID in
    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
    NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    return true
  }
  /// The one-time sign-in note ("Sign in once here with your password; Dew keeps it."): the app shows it.
  public var onSignInNote: (@MainActor (BrowserTab) -> Void)?
  /// Log lines (counts, engines, reasons; never a URL's path or query).
  public var log: (@MainActor (String) -> Void)?

  public static let safariBundleID = "com.apple.Safari"
  /// The browsers "Open in <name>" can offer beside Safari, in order after the person's default: each plays protected
  /// video (Widevine). Plain Chromium has none, so it isn't here; neither is Dew.
  public static let otherBrowsers: [ProtectedVideoBrowser] = [
    .init(bundleID: "com.google.Chrome", name: "Chrome"),
    .init(bundleID: "com.microsoft.edgemac", name: "Edge"),
    .init(bundleID: "com.brave.Browser", name: "Brave"),
    .init(bundleID: "com.vivaldi.Vivaldi", name: "Vivaldi"),
    .init(bundleID: "com.operasoftware.Opera", name: "Opera"),
    .init(bundleID: "company.thebrowser.Browser", name: "Arc"),
    .init(bundleID: "company.thebrowser.dia", name: "Dia"),
    .init(bundleID: "org.mozilla.firefox", name: "Firefox"),
  ]
  public static let signInNote = "Sign in once here with your password; Dew keeps it."
  /// The services and profiles whose cookies were carried over (`willLoad`), and whose sign-in note showed.
  public static let portedKey = "webKitCookiePorted"
  public static let notedKey = "webKitSignInNoted"

  /// The browser to offer beside Safari: the person's default when it's on `otherBrowsers` and installed, else the first
  /// installed one in the list's order; nil when none is. Read each time (a menu, a bar), so an install shows at once.
  public func otherBrowser() -> ProtectedVideoBrowser? { Self.otherBrowser(default: defaultBrowser(), installed: isInstalled) }

  static func otherBrowser(default defaultID: String?, installed: @MainActor (String) -> Bool) -> ProtectedVideoBrowser? {
    if let defaultID, let browser = otherBrowsers.first(where: { $0.bundleID.caseInsensitiveCompare(defaultID) == .orderedSame }),
       installed(browser.bundleID) { return browser }
    return otherBrowsers.first { installed($0.bundleID) }
  }

  init(runtime: TabRuntime, defaults: UserDefaults = .standard) {
    self.runtime = runtime
    self.defaults = defaults
    failures = WebKitPlaybackFailures(defaults: defaults)
  }

  /// The switch is on and the engine makes WebKit pages.
  public var isOn: Bool { runtime.preferences.playProtectedVideoWithWebKit && runtime.engine.routing != nil }

  private func site(of url: URL?) -> String? { SiteMatching.host(of: url).map(SiteMatching.site(of:)) }

  /// The web address the page's exits (the menu, the bar, the error card) load elsewhere: the failed load's when the page
  /// shows an error (a WebKit page that failed its first load is still at about:blank), else the document's, else the
  /// tab's. nil when none is http(s).
  func pageAddress(_ tab: BrowserTab, browser: (any BrowserHandle)?) -> URL? {
    [browser?.state.lastError?.failedURL, browser?.state.url, tab.url].lazy.compactMap { $0 }.first(where: EngineRouter.isWeb)
  }

  /// A WebKit page that failed to load offers "Open in Chromium" on Dew's error card (button and right-click), as its
  /// page menu does when it shows: the card is drawn in place of the page, so that menu can't open over it. Not for no
  /// internet or a host that doesn't resolve (`notOfferedOn`): Chromium fails the same way, and the choice it saves for
  /// the site would keep the site out of WebKit (its protected video) after the network is back. Not on a certificate
  /// warning either: Chromium shows the same warning, and refuses outright on an HSTS host.
  public func offersChromium(onErrorOf tab: BrowserTab) -> Bool {
    guard isOn, let browser = runtime.browser(for: tab), browser.pageEngine == .webkit, let error = browser.state.lastError,
          !Self.notOfferedOn.contains(error.code), !ErrorPageContent.NetError.certErrors.contains(error.code) else {
      return false
    }
    return pageAddress(tab, browser: browser) != nil
  }

  /// The failures whose card doesn't offer Chromium: no internet, a host that doesn't resolve.
  static let notOfferedOn: Set<Int> = [ErrorPageContent.NetError.internetDisconnected, ErrorPageContent.NetError.nameNotResolved]

  // MARK: Deciding

  private func decision(url: URL, request: NavigationRequest?, tab: BrowserTab, current: PageEngine, popup: Bool, lockHeld: Bool) -> EngineRouter.Decision {
    let profile = runtime.expectedProfile(for: tab)
    let saved = runtime.library.pagePreference(for: url, isPrivate: runtime.isPrivate(tab))?.engine
    // The list is looked up only for a request that could switch (a main-frame bodyless GET of http(s)).
    let replayable = EngineRouter.isWeb(url)
      && EngineRouter.isReplayable(isMainFrame: request?.isMainFrame ?? true, method: request?.method ?? "GET", hasBody: request?.hasBody ?? false)
    let listed = replayable && !popup && !lockHeld && saved == nil && DRMRouteMatcher.shipped.match(url) != nil
    let failed = listed && site(of: url).map { failures.failed(site: $0, profile: profile) } == true
    return EngineRouter.decide(.init(url: url, isMainFrame: request?.isMainFrame ?? true, method: request?.method ?? "GET",
                                     hasBody: request?.hasBody ?? false, current: current, isPopup: popup, lockHeld: lockHeld,
                                     savedChoice: saved, savedWebKitFailure: failed, listMatched: listed))
  }

  /// The engine a new page for `tab` opens `url` in (`TabRuntime.ensureBrowser`). The lock sees it first: a new page
  /// on a sign-in or payment page opens in Chromium, whatever the list or a saved choice says.
  func initialEngine(for tab: BrowserTab, url: URL) -> PageEngine {
    guard isOn else { return .chromium }
    var page = pages[tab.id] ?? Page()
    let locked = page.lock.navigationStarts(to: url, method: "GET", hasBody: false, isRedirect: false)
    let d = decision(url: url, request: nil, tab: tab, current: .chromium, popup: false, lockHeld: locked)
    page.automaticWebKit = d.engine == .webkit && d.reason == .list
    page.replayable = true
    page.pendingReplayable = true
    pages[tab.id] = page
    if d.engine == .webkit { log?("webkit routing: new page in WebKit (\(d.reason.rawValue))") }
    return d.engine
  }

  /// The engine a page opened by its address from `source`, with no tab of its own (a Peek of a link a WebKit page left
  /// to Dew, `TabRuntime.openLinkInNewPage`), opens `url` in: a new page's decision (`initialEngine`), for `source`'s
  /// profile, with the lock seeing only `url` (a sign-in or payment page opens in Chromium).
  func engine(forPageOpening url: URL, from source: BrowserTab) -> PageEngine {
    guard isOn else { return .chromium }
    return decision(url: url, request: nil, tab: source, current: .chromium, popup: false, lockHeld: EngineSwitchLock.isLockPage(url)).engine
  }

  /// True when a new non-private page for `url` in `profile` would open in WebKit instead of Chromium (used to avoid
  /// wasting a Chromium spare preload on DRM/streaming sites that `ensureBrowser` routes to WebKit).
  func wouldRouteToWebKit(url: URL, profile: ProfileKind) -> Bool {
    guard isOn, !profile.isIncognito else { return false }
    let saved = runtime.library.pagePreference(for: url, isPrivate: false)?.engine
    let lockHeld = EngineSwitchLock.isLockPage(url)
    let replayable = EngineRouter.isWeb(url)
    let listed = replayable && !lockHeld && saved == nil && DRMRouteMatcher.shipped.match(url) != nil
    let failed = listed && site(of: url).map { failures.failed(site: $0, profile: profile) } == true
    return EngineRouter.decide(.init(url: url, isMainFrame: true, method: "GET", hasBody: false,
                                     current: .chromium, isPopup: false, lockHeld: lockHeld,
                                     savedChoice: saved, savedWebKitFailure: failed, listMatched: listed)).engine == .webkit
  }

  /// A main-frame navigation of `browser` (the tab's page) is about to start: the engine it should run in when that's
  /// the other one, else nil (it goes on where it is). The lock sees every one.
  func switchTarget(for request: NavigationRequest, in tab: BrowserTab, browser: any BrowserHandle) -> PageEngine? {
    guard request.isMainFrame else { return nil }
    var page = pages[tab.id] ?? Page()
    page.serial &+= 1
    page.pendingReplayable = EngineRouter.isReplayable(isMainFrame: true, method: request.method, hasBody: request.hasBody)
    let locked = page.lock.navigationStarts(to: request.url, method: request.method, hasBody: request.hasBody, isRedirect: request.isRedirect)
    pages[tab.id] = page
    let d = decision(url: request.url, request: request, tab: tab, current: browser.pageEngine,
                     popup: children.contains(browser.id), lockHeld: locked)
    guard d.switches(from: browser.pageEngine) else { return nil }
    // The visit's switches hold within the visit (the site the page is on), never for the next site in the tab:
    // - never back to WebKit by itself once it went to Chromium (a failure, the bar's Load in Chromium); a failure is
    //   also saved, so the next visit goes to Chromium too;
    // - the bar's Try in WebKit holds against the saved failure: only a saved choice (the menu) moves it.
    let visit = page.funnel
    let sameVisit = visit.site != nil && visit.site == site(of: request.url)
    if sameVisit, d.engine == .webkit, d.reason == .list, visit.switchedToChromium { return nil }
    if sameVisit, d.engine == .chromium, d.reason == .savedWebKitFailure, visit.switchedToWebKit { return nil }
    // - the bar's engine holds against the site's saved choice for the rest of the visit.
    if d.reason == .savedChoice, let bar = page.barChoice, bar.engine == browser.pageEngine, bar.site == site(of: request.url) { return nil }
    pages[tab.id]?.automaticWebKit = d.engine == .webkit && d.reason == .list
    log?("webkit routing: \(browser.pageEngine.rawValue) → \(d.engine.rawValue) (\(d.reason.rawValue))")
    return d.engine
  }

  /// The tab's main-frame navigations so far (`switchTarget`): a deferred load or switch checks nothing began since.
  func navigationSerial(of tab: BrowserTab) -> Int { pages[tab.id]?.serial ?? 0 }

  /// A main-frame navigation in a WebKit page enters a listed service whose cookies weren't carried over yet in the
  /// profile (another service than the one the page opened on): it's held, the port runs, then it loads. True: held.
  func portsFirst(for request: NavigationRequest, in tab: BrowserTab, browser: any BrowserHandle) -> Bool {
    guard isOn, browser.pageEngine == .webkit, request.isMainFrame, !request.isRedirect,
          EngineRouter.isReplayable(isMainFrame: true, method: request.method, hasBody: request.hasBody),
          pages[tab.id]?.lock.isHeld != true, portKey(for: request.url, profile: browser.profile, tab: tab) != nil else { return false }
    willLoad(browser, in: tab, url: request.url)
    return true
  }

  /// The engine Back to `url` (the page an engine switch left, in `was`; `TabRuntime.goBack`) loads it in: Chromium
  /// with the switch off, else the routing decision for it now (a saved choice or failure since), `was` where nothing
  /// says otherwise. The lock sees the page Back goes to too (a sign-in or payment page keeps `was`); and, as
  /// `switchTarget`, never back to WebKit by itself once the visit went to Chromium. The visit's bar choice (its site)
  /// wins over all but the lock, as it does for the visit's next pages.
  func backEngine(for tab: BrowserTab, url: URL, was: PageEngine, browser: any BrowserHandle) -> PageEngine {
    guard isOn else { return .chromium }
    let page = pages[tab.id]
    let lockHeld = page?.lock.isHeld == true || EngineSwitchLock.isLockPage(url)
    if !lockHeld, let bar = page?.barChoice, bar.site == site(of: url) { return bar.engine }
    let d = decision(url: url, request: nil, tab: tab, current: was, popup: children.contains(browser.id), lockHeld: lockHeld)
    if d.engine == .webkit, d.reason == .list || d.reason == .current, let visit = page?.funnel, visit.switchedToChromium,
       visit.site != nil, visit.site == site(of: url) { return .chromium }
    return d.engine
  }

  /// Off, a main-frame navigation of a WebKit page kept for what a reload would lose (`settingChanged`) starts: as
  /// `switchTarget` does on, it's counted (a deferred switch checks nothing began since) and its document's flag noted.
  /// The lock sees it too: `locked`, a sign-in or payment under way, keeps the page where it is.
  func navigationStartsWhileOff(_ request: NavigationRequest, in tab: BrowserTab) -> (serial: Int, locked: Bool) {
    var page = pages[tab.id] ?? Page()
    page.serial &+= 1
    page.pendingReplayable = EngineRouter.isReplayable(isMainFrame: true, method: request.method, hasBody: request.hasBody)
    let locked = page.lock.navigationStarts(to: request.url, method: request.method, hasBody: request.hasBody, isRedirect: request.isRedirect)
    pages[tab.id] = page
    return (page.serial, locked)
  }

  /// Something was typed into the tab's committed document (the funnel's unsaved-input check).
  func noteEdit(_ tab: BrowserTab) { pages[tab.id, default: Page()].edited = true }

  /// A popup or Peek kept as the page `tab` (`TabRuntime.adoptPopup`): its document's safety comes with it, typed into
  /// or reached by a form post; and the navigation under way's, for when it commits; and its sign-in or payment chain.
  func pageAdopted(_ tab: BrowserTab, edited: Bool, replayable: Bool, pendingReplayable: Bool, lock: EngineSwitchLock = EngineSwitchLock()) {
    var page = pages[tab.id] ?? Page()
    page.lock = lock
    page.edited = edited
    page.replayable = replayable
    page.pendingReplayable = pendingReplayable
    pages[tab.id] = page
  }

  /// A page another page opened: it keeps the opener's engine for its whole life.
  func noteChild(_ child: any BrowserHandle) { children.insert(child.id) }

  /// A page closed (a tab's, a popup's, a Peek's).
  func browserClosed(_ browser: any BrowserHandle) { children.remove(browser.id) }

  func forget(_ tab: BrowserTab, browser: (any BrowserHandle)?) {
    pages[tab.id] = nil
    if let browser { children.remove(browser.id) }
    tab.liveState.protectedVideoBar = nil
  }

  /// The switch changed (or the app started with it on). Off: Chromium's pages install no EME hooks from their next
  /// document, every WebKit page loads its address again in Chromium (one holding what a reload would lose, typed, a
  /// form post's document or one under way, or a sign-in or payment under way, shows the bar with Load in Chromium
  /// instead, and goes at its next navigation once the sign-in or payment ended), WebKit pop-ups and Peeks close, and
  /// the bars and deferred loads and switches go.
  public func settingChanged() {
    runtime.engine.setProtectedPlaybackWatch(isOn)
    guard !isOn else { return }
    let kept = pages
    // What a navigation left waiting (a cookie port's held load, a deferred switch) goes: every page's count moves on.
    pages = kept.mapValues { var fresh = Page(); fresh.serial = $0.serial &+ 1; return fresh }
    runtime.closeWebKitPopups()
    for id in runtime.tabIDsWithBrowsers {
      guard let browser = runtime.browser(forTabID: id), let tab = runtime.tab(for: browser) else { continue }
      tab.liveState.protectedVideoBar = nil
      guard browser.pageEngine == .webkit, let url = pageAddress(tab, browser: browser) else { continue }
      if let page = kept[tab.id], page.edited || !page.replayable || !page.pendingReplayable || page.lock.isHeld {
        // Its document's safety flags and lock stay until it's replaced or closed (turned on and off again, it's kept again).
        var safe = Page()
        safe.lock = page.lock
        safe.edited = page.edited
        safe.replayable = page.replayable
        safe.pendingReplayable = page.pendingReplayable
        safe.serial = page.serial &+ 1
        pages[tab.id] = safe
        barSerial += 1
        tab.liveState.protectedVideoBar = ProtectedVideoBar(offer: .init(tryChromium: true), reason: .routingOff,
                                                            otherBrowser: otherBrowser(), serial: barSerial)
        continue
      }
      runtime.switchEngine(tab, to: .chromium, url: url)
    }
  }

  // MARK: The page's life

  /// The tab's main document committed in `browser`.
  func documentCommitted(_ tab: BrowserTab, browser: any BrowserHandle) {
    let url = browser.state.documentURL ?? browser.state.url
    var page = pages[tab.id] ?? Page()
    // The document's own: how it was reached, and nothing typed into it yet.
    page.replayable = page.pendingReplayable
    page.edited = false
    if let bar = page.barChoice, SiteMatching.host(of: url) != nil, bar.site != site(of: url) { page.barChoice = nil }
    // A page's first, empty document (about:blank) is no visit of a site: the funnel keeps what it knows.
    if SiteMatching.host(of: url) != nil { page.funnel.documentCommitted(url, engine: browser.pageEngine) }
    pages[tab.id] = page
    tab.liveState.pageEngine = browser.pageEngine
    // Each document its own bar (the old one's actions were for its address), an empty one's too.
    tab.liveState.protectedVideoBar = nil
    guard browser.pageEngine == .webkit, let url, SiteMatching.host(of: url) != nil else { return }
    noteSignIn(tab, url: url, profile: browser.profile)
    // A service's first document here that no port ran before (a redirect, Back, a page Dew didn't load): its port now,
    // for what loads next.
    if isOn, let port = portKey(for: url, profile: browser.profile, tab: tab) { runPort(port, for: browser, in: tab, then: nil) }
  }

  func loadFinished(_ tab: BrowserTab, url: URL?) {
    pages[tab.id]?.lock.loadFinished(at: url)
  }

  /// The one-time note on the first sign-in page in a WebKit page of a service and profile (never a private one).
  private func noteSignIn(_ tab: BrowserTab, url: URL, profile: ProfileKind) {
    guard IdentityProviders.isSignInRequest(url) || LeftoverPages.isSignInPage(url) || LeftoverPages.isSignInStep(url),
          let key = serviceKey(for: tab, url: url, profile: profile) else { return }
    var noted = Set(defaults.stringArray(forKey: Self.notedKey) ?? [])
    guard noted.insert(key).inserted else { return }
    defaults.set(noted.sorted(), forKey: Self.notedKey)
    onSignInNote?(tab)
  }

  /// A service and profile's key: the list's service (else the site) and the profile; nil for a private page.
  private func serviceKey(for tab: BrowserTab, url: URL, profile: ProfileKind) -> String? {
    let service = DRMRouteMatcher.shipped.match(url)?.service ?? tab.url.flatMap { DRMRouteMatcher.shipped.match($0)?.service } ?? site(of: url)
    guard let service, let key = WebKitPlaybackFailures.key(site: service, profile: profile) else { return nil }
    return key
  }

  // MARK: Protected playback's failures

  /// A watcher's report (`ProtectedPlaybackReport.messageName`) from `browser`'s frame at `origin`.
  func playbackReport(_ body: String, origin: URL?, isMainFrame: Bool, browser: any BrowserHandle, tab: BrowserTab) {
    guard isOn, let report = ProtectedPlaybackReport.decode(body) else { return }
    let engine = browser.pageEngine
    guard let failure = ProtectedPlaybackClassifier.classify(report, engine: engine, frameURL: origin, isMainFrame: isMainFrame,
                                                             pageURL: browser.state.url) else { return }
    var page = pages[tab.id] ?? Page()
    // Loading it again by itself only when nothing is lost: nothing typed, no sign-in or payment under way, and a
    // document a bodyless GET reached (a form post's isn't loaded again as a GET).
    let held = page.edited || page.lock.isHeld || !page.replayable
    let action = page.funnel.failed(in: engine, automaticWebKit: page.automaticWebKit, hasUnsavedInput: held)
    pages[tab.id] = page
    log?("webkit routing: protected playback failed in \(engine.rawValue) (\(failure.rawValue)): \(action)")
    switch action {
    case .none: break
    case .reloadInChromium:
      guard let url = browser.state.url else { return }
      // A stall (no key for `webKitKeyWaitSeconds`) may have been a slow license: Chromium this visit, WebKit next time;
      // the site's second this run is saved (no 15 s wait on every visit).
      if let site = site(of: url) {
        if failure == .stall { failures.stalled(site: site, profile: browser.profile) } else { failures.save(site: site, profile: browser.profile) }
      }
      runtime.switchEngine(tab, to: .chromium, url: url)
    case .showBar(let offer):
      barSerial += 1
      tab.liveState.protectedVideoBar = ProtectedVideoBar(offer: offer, reason: failure == .stall ? .stalled : .failed,
                                                          otherBrowser: otherBrowser(), serial: barSerial)
    }
  }

  // MARK: The person's exits (the page menu, the bar)

  /// "Open in WebKit" / "Open in Chromium" from the page menu: saved for the site (it wins over the list and a saved
  /// failure) and the page loads again there. A private page's choice stays with its own row (never saved).
  public func open(_ tab: BrowserTab, in engine: PageEngine) {
    guard isOn, let browser = runtime.browser(for: tab), let url = pageAddress(tab, browser: browser) else { return }
    saveChoice(engine, for: url, tab: tab)
    if let site = site(of: url) { failures.forget(site: site, profile: browser.profile) }
    tryIn(tab, engine)
  }

  /// The bar's "Try in WebKit" / "Load in Chromium": once, not saved. Load in Chromium works with the switch off too
  /// (the bar `settingChanged` leaves).
  public func tryIn(_ tab: BrowserTab, _ engine: PageEngine) {
    guard isOn || engine == .chromium, let browser = runtime.browser(for: tab), let url = pageAddress(tab, browser: browser) else { return }
    tab.liveState.protectedVideoBar = nil
    if isOn {
      var page = pages[tab.id] ?? Page()
      page.funnel.switched(to: engine)
      page.automaticWebKit = false
      if let site = site(of: url) { page.barChoice = (site: site, engine: engine) } else { page.barChoice = nil }
      pages[tab.id] = page
    }
    guard browser.pageEngine != engine else { browser.reload(ignoringCache: false); return }
    runtime.switchEngine(tab, to: engine, url: url)
  }

  /// Open in Safari / Open in <another browser>: the page's address in that app.
  @discardableResult
  public func openOutside(_ tab: BrowserTab, bundleID: String) -> Bool {
    guard let url = pageAddress(tab, browser: runtime.browser(for: tab)) else { return false }
    tab.liveState.protectedVideoBar = nil
    return openInApp(url, bundleID)
  }

  private func saveChoice(_ engine: PageEngine, for url: URL, tab: BrowserTab) {
    guard let host = PagePreference.normalizedHost(url.host())?.lowercased() else { return }
    let library = runtime.library
    if runtime.isPrivate(tab) {
      if let own = library.privatePagePreferences.first(where: { PagePreference.normalizedHost($0.host) == host }) {
        own.engine = engine
      } else {
        let row = (library.pagePreference(for: url)?.copy(host: host)) ?? PagePreference(host: host)
        row.engine = engine
        library.addPrivatePagePreference(row)
      }
      return
    }
    if let row = library.pagePreference(for: url) { row.engine = engine } else {
      let row = PagePreference(host: host)
      row.engine = engine
      library.addPagePreference(row)
    }
  }

  // MARK: Loading a WebKit page

  /// The service of `url` whose cookies `profile` hasn't had carried into WebKit (nor tried to, in `tab`'s page).
  private func portKey(for url: URL, profile: ProfileKind, tab: BrowserTab) -> (key: String, match: DRMRouteMatch)? {
    guard !profile.isIncognito, runtime.engine.routing != nil, let match = DRMRouteMatcher.shipped.match(url),
          let key = WebKitPlaybackFailures.key(site: match.service, profile: profile), pages[tab.id]?.portTried.contains(key) != true,
          !(defaults.stringArray(forKey: Self.portedKey) ?? []).contains(key) else { return nil }
    return (key, match)
  }

  /// `handle` is about to load `url` in `tab`: a WebKit page of a service the profile hasn't had in WebKit first gets
  /// the service's cookies from Chromium (`WebKitCookiePort`), then loads, unless the page navigated meanwhile or isn't
  /// the tab's any more. `source`: the Chromium page an engine switch is leaving (no longer the tab's, still live);
  /// `sourceDone` runs once the port no longer reads through it.
  func willLoad(_ handle: any BrowserHandle, in tab: BrowserTab, url: URL, source: (any BrowserHandle)? = nil,
                sourceDone: (@MainActor () -> Void)? = nil) {
    guard handle.pageEngine == .webkit, let port = portKey(for: url, profile: handle.profile, tab: tab) else {
      handle.load(url)
      sourceDone?()
      return
    }
    runPort(port, for: handle, in: tab, then: url, source: source, sourceDone: sourceDone)
  }

  /// Runs the cookie port for `port`'s service into `handle`'s store, then loads `url` there (nil: nothing to load),
  /// unless the page navigated meanwhile or isn't the tab's any more.
  private func runPort(_ port: (key: String, match: DRMRouteMatch), for handle: any BrowserHandle, in tab: BrowserTab, then url: URL?,
                       source: (any BrowserHandle)? = nil, sourceDone: (@MainActor () -> Void)? = nil) {
    guard let routing = runtime.engine.routing else { sourceDone?(); return }
    let key = port.key
    pages[tab.id, default: Page()].portTried.insert(key)
    let hosts = DRMRouteList.cookieHosts[port.match.service] ?? [port.match.ruleHost]
    let profile = handle.profile
    let serial = navigationSerial(of: tab), account = routing.accountGeneration
    let flight = "\(key)#\(account)"
    let port: Task<Bool, Never>
    let joined = portsInFlight[flight]
    if let joined {
      port = joined
    } else {
      port = Task { @MainActor [weak self, weak source] in
        guard let self else { return false }
        let ran = await self.portCookies(hosts: hosts, profile: profile, routing: routing, account: account, source: source)
        if ran { self.markPorted(key) }
        self.portsInFlight[flight] = nil
        return ran
      }
      portsInFlight[flight] = port
    }
    Task { @MainActor [weak self, weak handle, weak tab, weak source] in
      defer { sourceDone?() }
      let ran = await port.value
      guard let self else { return }
      // The port this page joined couldn't read Chromium (its page had no DevTools answer): once more, with the
      // Chromium page this page's own switch is leaving, before it loads without the service's cookies.
      if !ran, joined != nil, let source, routing.accountGeneration == account,
         await self.portCookies(hosts: hosts, profile: profile, routing: routing, account: account, source: source) {
        self.markPorted(key)
      }
      guard let url else { return }
      guard let handle, let tab, self.runtime.browser(for: tab) === handle, self.navigationSerial(of: tab) == serial else {
        self.log?("webkit routing: the page moved on during the cookie port: its load was dropped")
        return
      }
      handle.load(url)
    }
  }

  private func markPorted(_ key: String) {
    var ported = Set(defaults.stringArray(forKey: Self.portedKey) ?? [])
    ported.insert(key)
    defaults.set(ported.sorted(), forKey: Self.portedKey)
  }

  /// Copies what both of Chromium's reads agree on into the WebKit store of the account the port began in; false when
  /// the check couldn't run (no live Chromium page of the profile to ask, or the account changed meanwhile).
  private func portCookies(hosts: [String], profile: ProfileKind, routing: RoutingEngine, account: Int,
                           source: (any BrowserHandle)?) async -> Bool {
    let pages = [source].compactMap { $0 } + runtime.tabIDsWithBrowsers.compactMap { runtime.browser(forTabID: $0) }
    let live = pages
      .first { $0.pageEngine == .chromium && $0.capabilities.hasDevTools && $0.profile.isSameJar(as: profile) && !$0.state.isCrashed }
    let tabRead: [WebKitCookiePort.TabCookie]?
    if let live, let json = try? await live.devToolsMethod("Network.getAllCookies", params: [:]) {
      tabRead = WebKitCookiePort.tabCookies(fromDevTools: json)
    } else {
      tabRead = nil
    }
    let chromium = await routing.primary.allCookies(profile: profile)
    let webKit = routing.webKitEngine()
    let existing = await webKit.allCookies(profile: profile)
    guard routing.accountGeneration == account else {
      log?("webkit routing: cookie port dropped (the account changed)")
      return false
    }
    let plan = WebKitCookiePort.plan(chromium: chromium, tab: tabRead, hosts: hosts, webKit: existing)
    if let skipped = plan.skipped {
      log?("webkit routing: cookie port skipped (\(skipped.rawValue); partitioned \(plan.partitioned), opaque \(plan.opaque), ambiguous \(plan.ambiguous))")
      return skipped != .noDevToolsRead
    }
    // At each cookie's write: one WebKit's store got or changed since its read (a page there signed in meanwhile, the
    // batch's earlier writes awaiting) stays. Read again just before that cookie's write, never once for the batch.
    var stored = 0, changed = 0
    for cookie in plan.cookies {
      let now = await webKit.allCookies(profile: profile)
      guard routing.accountGeneration == account else {
        log?("webkit routing: cookie port dropped (the account changed)")
        return false
      }
      guard !WebKitCookiePort.unchangedSinceRead([cookie], read: existing, now: now).isEmpty else { changed += 1; continue }
      stored += await webKit.importCookies([cookie], profile: profile)
    }
    log?("webkit routing: cookie port copied \(stored) of \(plan.cookies.count) (partitioned \(plan.partitioned), opaque \(plan.opaque), kept \(plan.alreadyInWebKit), changed since the read \(changed))")
    return true
  }
}

// MARK: The page's context menu: the manual exits

/// "Open in WebKit" / "Open in Chromium" (saved for the site) on any web page, and "Open in Safari" / "Open in <another
/// browser that plays protected video>" (`WebKitRouting.otherBrowser()`, when one is installed) on a page the DRM list
/// matches (`DRMRouteMatcher`), in a page's context menu while WebKit routing is on: for what the failure watcher misses
/// (a "browser not supported" page). A Chromium page's menu is Chromium's (`contextMenuActionsFor`); a WebKit page's is
/// WebKit's, with the same items (`WebKitBrowserHandle`). On a right-click in the page itself (not a link, an image, a
/// field or a selection, which have their own items).
extension TabRuntime {
  static let webKitRoutingMenuKey = "webkit-routing"
  enum WebKitRoutingMenu: String {
    case openWebKit = "webkit.openWebKit", openChromium = "webkit.openChromium", openSafari = "webkit.openSafari", openOtherBrowser = "webkit.openOtherBrowser"
  }

  func webKitRoutingMenuItems(_ tab: BrowserTab, _ context: ContextMenuContext) -> [ContextMenuAction] {
    guard webKitRouting.isOn, context.linkURL == nil, context.imageURL == nil, !context.isEditable,
          context.selectionText?.isEmpty ?? true, let browser = browser(for: tab),
          let url = webKitRouting.pageAddress(tab, browser: browser) else { return [] }
    var items = [browser.pageEngine == .chromium ? ContextMenuAction(id: WebKitRoutingMenu.openWebKit.rawValue, title: "Open in WebKit")
                                                 : ContextMenuAction(id: WebKitRoutingMenu.openChromium.rawValue, title: "Open in Chromium")]
    // Another browser only where protected video is the point: a page the DRM list matches.
    guard DRMRouteMatcher.shipped.match(url) != nil else { return items }
    items.append(ContextMenuAction(id: WebKitRoutingMenu.openSafari.rawValue, title: "Open in Safari"))
    if let other = webKitRouting.otherBrowser() {
      items.append(ContextMenuAction(id: WebKitRoutingMenu.openOtherBrowser.rawValue, title: "Open in \(other.name)"))
    }
    return items
  }

  func installWebKitRoutingMenu() {
    // Pointer action: page-right-click
    contextMenuProviders[Self.webKitRoutingMenuKey] = PageContextMenuProvider(
      items: { [weak self] tab, context in self?.webKitRoutingMenuItems(tab, context) ?? [] },
      perform: { [weak self] id, tab, _ in
        guard let self, let item = WebKitRoutingMenu(rawValue: id) else { return }
        switch item {
        case .openWebKit: self.webKitRouting.open(tab, in: .webkit)
        case .openChromium: self.webKitRouting.open(tab, in: .chromium)
        case .openSafari: self.webKitRouting.openOutside(tab, bundleID: WebKitRouting.safariBundleID)
        case .openOtherBrowser:
          if let other = self.webKitRouting.otherBrowser() { self.webKitRouting.openOutside(tab, bundleID: other.bundleID) }
        }
      })
  }
}
