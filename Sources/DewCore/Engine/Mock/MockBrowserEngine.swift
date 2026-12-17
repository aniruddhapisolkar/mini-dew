import AppKit

/// In-memory engine for UI development, previews and unit tests (keep it contract-complete).
///
/// Pages are drawn natively (title, URL and three "links"), loads animate progress, favicons and theme colors
/// are generated per host, and popups / downloads / dialogs / permission prompts can be triggered either by
/// clicking the fake links or through the `simulate…` hooks (tests, E2E).
///
/// Special URLs: `https://error.test/<code>` fails with that Chromium net error (e.g. -105); a path containing
/// `audio` makes the page audible; `https://slow.test/…` loads slowly (2 s).
@MainActor
public final class MockBrowserEngine: BrowserEngine {
  public weak var delegate: (any BrowserEngineDelegate)?
  public let mockExtensions = MockExtensionsController()
  public var extensions: any ExtensionsController { mockExtensions }
  public var versionDescription: String { "Mock engine" }
  /// Patch 0076's export (off by default) and every worker table given, oldest first, with whether it's off the record.
  public var supportsWorkerUserAgents = false
  /// Patch 0076's page switch (off by default): the engine decides pages' user agents, the app sets no override.
  public var decidesSiteUserAgents = false
  public private(set) var workerUserAgentTables: [(table: WorkerUserAgentTable, offTheRecord: Bool)] = []
  public func setWorkerUserAgents(_ table: WorkerUserAgentTable, offTheRecord: Bool) {
    workerUserAgentTables.append((table, offTheRecord))
  }
  /// Total simulated load time (0 = synchronous commit; tests use 0).
  public var loadDuration: Duration
  /// Loads commit and then wait for the test (`simulateMainContent()`), instead of running on `loadDuration`'s clock.
  public var holdsLoads = false
  public private(set) var browsers: [BrowserID: MockBrowserHandle] = [:]
  public private(set) var userScripts: [UserScript] = []
  public private(set) var contentSettings: [String: ContentSettingValue] = [:]
  private var downloads: [MockDownloadItem] = []

  /// Pages are freed in place, keeping their history (an engine with patch 0009); off by default, like a stock engine.
  public var canDiscardPages = false
  public var extensionsSeePrivatePages = false
  /// Hosts whose server is down: a load there fails with ERR_CONNECTION_REFUSED without committing anything, as in
  /// Chromium (the previous page stays; the error replaces it). Take one out and the next load, or retry, gets through.
  public var unreachableHosts: Set<String> = []

  public init(loadDuration: Duration = .milliseconds(350)) {
    self.loadDuration = loadDuration
  }

  /// The renderers `endRendererProcess` ended, in order.
  public private(set) var endedRendererProcesses: [Int32] = []
  /// Ends a renderer as the CEF engine does: every page whose main renderer it was hears `endedStuck`. False for a pid no
  /// page reports (`simulatedRendererPIDs`), unless `endableProcesses` has it (an extension's).
  public var endableProcesses: Set<Int32> = []
  public func endRendererProcess(_ pid: Int32, startTime: UInt64) -> Bool {
    let pages = browsers.values.filter { !$0.state.isDiscarded && !$0.state.isCrashed && $0.mainRendererProcessID == pid }
    guard !pages.isEmpty || endableProcesses.contains(pid) else { return false }
    endedRendererProcesses.append(pid)
    for page in pages.sorted(by: { $0.id.rawValue < $1.id.rawValue }) { page.simulateCrash(reason: RenderTermination.endedStuck) }
    return true
  }

  public func createBrowser(_ config: BrowserConfig) -> any BrowserHandle {
    let handle = MockBrowserHandle(config: config, engine: self)
    browsers[handle.id] = handle
    handle.start()
    return handle
  }

  func forget(_ handle: MockBrowserHandle) { browsers[handle.id] = nil }

  func makeChild(of parent: MockBrowserHandle, url: URL?) -> MockBrowserHandle {
    let child = MockBrowserHandle(config: BrowserConfig(initialURL: url, profile: parent.profile, engine: parent.pageEngine), engine: self)
    browsers[child.id] = child
    return child
  }

  public func setUserScripts(_ scripts: [UserScript]) { userScripts = scripts }
  public private(set) var clearedProfiles: [ProfileKind] = []
  /// A controlled completion boundary for tests of an account switch during a data clear.
  public var didClearData: (@MainActor () -> Void)?
  /// Hosts that only allow secure connections, by profile (`requiresSecureConnections`), and the questions asked.
  public var secureOnlyHosts: [ProfileKind: Set<String>] = [:]
  public private(set) var secureConnectionQuestions: [(host: String, profile: ProfileKind)] = []

  public func requiresSecureConnections(host: String, profile: ProfileKind) async -> Bool {
    secureConnectionQuestions.append((host, profile))
    return secureOnlyHosts[profile]?.contains(host) == true
  }

  public func clearWebsiteData(profile: ProfileKind) async -> WebsiteDataClearResult {
    clearedProfiles.append(profile)
    cookieStores[profile] = nil
    didClearData?()
    return .cleared
  }
  public func clearCookies(profile: ProfileKind) async -> Bool {
    cookieStores[profile] = nil
    didClearData?()
    return true
  }
  public func setCookies(_ cookies: [HTTPCookie], profile: ProfileKind) async -> Int { cookies.count }
  /// In-memory cookie stores (`importCookies` / `allCookies`), per profile.
  public private(set) var cookieStores: [ProfileKind: [CookieRecord.Key: CookieRecord]] = [:]
  /// Cookies `importCookies` refuses (tests of engine rejections).
  public var rejectCookie: (@MainActor (CookieRecord) -> Bool)?
  /// `importCookies` calls so far.
  public private(set) var importCookiesCalls = 0
  /// A cookie a page sets right after `importCookies` wrote this one (tests of a write racing a page).
  public var cookieSetAfterImport: (@MainActor (CookieRecord) -> CookieRecord?)?
  public func importCookies(_ cookies: [CookieRecord], profile: ProfileKind) async -> Int {
    importCookiesCalls += 1
    var stored = 0
    for cookie in cookies where rejectCookie?(cookie) != true {
      cookieStores[profile, default: [:]][cookie.key] = cookie
      stored += 1
      if let set = cookieSetAfterImport?(cookie) { cookieStores[profile, default: [:]][set.key] = set }
    }
    return stored
  }
  public func allCookies(profile: ProfileKind) async -> [CookieRecord] {
    Array((cookieStores[profile] ?? [:]).values).sorted { ($0.domain, $0.name, $0.path) < ($1.domain, $1.name, $1.path) }
  }
  public func flushCookies(profile: ProfileKind) async {}
  public func setContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind) {
    allowedOnce[profile]?.remove("\(kind.rawValue)|\(origin.absoluteString)")
    contentSettings["\(kind.rawValue)|\(origin.absoluteString)"] = value
    profileContentSettings[profile, default: [:]]["\(kind.rawValue)|\(origin.absoluteString)"] = value
  }
  /// `contentSettings` per profile.
  public private(set) var profileContentSettings: [ProfileKind: [String: ContentSettingValue]] = [:]
  public func clearContentSetting(_ kind: ContentSettingKind, origin: URL, ifCurrently value: ContentSettingValue, profile: ProfileKind) {
    if contentSetting(kind, origin: origin, profile: profile) == value { setContentSetting(kind, origin: origin, value: .default, profile: profile) }
  }

  public func reconcileContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind) {
    if contentSetting(kind, origin: origin, profile: profile) != value { setContentSetting(kind, origin: origin, value: value, profile: profile) }
  }

  /// As Chromium reads it: the site's own value, else the default (`setDefaultContentSetting`).
  public func contentSetting(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> ContentSettingValue {
    if let own = profileContentSettings[profile]?["\(kind.rawValue)|\(origin.absoluteString)"], own != .default { return own }
    return defaultContentSettings[kind] ?? .default
  }
  /// Tests: `whenProfileReady` waits for `makeProfileReady` (a profile Chromium hasn't loaded yet), else runs at once.
  public var defersProfileReady = false
  private var waitingForReady: [ProfileKind: [@MainActor () -> Void]] = [:]
  public func whenProfileReady(_ profile: ProfileKind, run block: @escaping @MainActor () -> Void) {
    guard defersProfileReady else { block(); return }
    waitingForReady[profile, default: []].append(block)
  }
  /// `profile` has loaded: what waited for it runs.
  public func makeProfileReady(_ profile: ProfileKind) {
    for block in waitingForReady.removeValue(forKey: profile) ?? [] { block() }
  }
  /// The origins with a camera or microphone setting written in `profile`, as Chromium's side notes them.
  public func mediaOrigins(profile: ProfileKind) -> [URL] {
    let keys = (profileContentSettings[profile] ?? [:]).keys
    let origins = keys.compactMap { key -> String? in
      let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
      guard parts.count == 2, parts[0] == ContentSettingKind.camera.rawValue || parts[0] == ContentSettingKind.microphone.rawValue else { return nil }
      return parts[1]
    }
    return Set(origins).sorted().compactMap(URL.init(string:))
  }
  /// One-time grants (`simulateAllowOnce`), per profile: an Allow `contentSetting` reads, ended by any write there.
  private var allowedOnce: [ProfileKind: Set<String>] = [:]
  /// The page's prompt was allowed for this visit only (Chrome's "Allow this time").
  public func simulateAllowOnce(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) {
    setContentSetting(kind, origin: origin, value: .allow, profile: profile)
    allowedOnce[profile, default: []].insert("\(kind.rawValue)|\(origin.absoluteString)")
  }
  public func contentSettingIsAllowedOnce(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> Bool {
    allowedOnce[profile]?.contains("\(kind.rawValue)|\(origin.absoluteString)") == true
      && contentSetting(kind, origin: origin, profile: profile) == .allow
  }
  public func deleteProfileData(_ profile: ProfileKind) async {}
  public private(set) var deletedWebsiteData: [(sites: [String], profile: ProfileKind)] = []
  @discardableResult
  public func deleteWebsiteData(sites: [String], profile: ProfileKind) async -> WebsiteDataClearResult {
    deletedWebsiteData.append((sites, profile))
    cookieStores[profile] = cookieStores[profile]?.filter { !WebsiteDataCatalog.cookie(domain: $0.value.domain, isIn: Set(sites)) }
    didClearData?()
    return .cleared
  }
  /// Last values passed to the profile-wide settings (nil = never set).
  public private(set) var thirdPartyCookiesAllowed: Bool?
  public private(set) var colorScheme: BrowserColorScheme?
  public func setColorScheme(_ scheme: BrowserColorScheme) { colorScheme = scheme }
  public private(set) var defaultContentSettings: [ContentSettingKind: ContentSettingValue] = [:]
  public func setThirdPartyCookiesAllowed(_ allowed: Bool) { thirdPartyCookiesAllowed = allowed }
  public func setDefaultContentSetting(_ kind: ContentSettingKind, value: ContentSettingValue) { defaultContentSettings[kind] = value }
  public private(set) var protectedPlaybackWatch = false
  public func setProtectedPlaybackWatch(_ on: Bool) { protectedPlaybackWatch = on }
  /// Accounts whose profiles were switched to, in order (tests).
  public private(set) var switchedProfiles: [String] = []
  public func closeAccountProfiles() async {
    for b in browsers.values { b.close(force: true) }
  }
  public func openProfiles(ofAccount account: String) { switchedProfiles.append(account) }
  public func shutdown() async {
    for b in browsers.values { b.close(force: true) }
  }

  /// Starts a fake download that progresses to completion (or failure) over `duration`.
  @discardableResult
  /// `flagged`: Safe Browsing's verdict once all bytes are in; the download then waits for `keepDangerous()` or `cancel()`.
  public func simulateDownload(filename: String, totalBytes: Int64 = 5_000_000, duration: Duration = .seconds(2),
                               fails: Bool = false, flagged: DownloadDanger = .none, from browser: BrowserID? = nil) -> MockDownloadItem {
    let item = MockDownloadItem(id: downloads.count + 1, filename: filename, totalBytes: totalBytes, originatingBrowser: browser)
    item.flagged = flagged
    downloads.append(item)
    let start: @MainActor (URL?) -> Void = { [weak self] folder in
      guard let self else { return }
      let chosen = folder ?? self.delegate?.engine(self, destinationFor: filename, mimeType: item.mimeType)
        ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
      item.destination = chosen.hasDirectoryPath ? chosen.appendingPathComponent(filename) : chosen
      self.delegate?.engine(self, didStartDownload: item)
      item.run(duration: duration, fails: fails) { [weak self] in
        guard let self else { return }
        self.delegate?.engine(self, downloadDidUpdate: item)
      }
    }
    let asks = delegate?.engine(self, chooseDestinationFor: filename, mimeType: item.mimeType) { [weak self] folder in
      guard folder != nil else { self?.cancelledDownloads.append(item); return }
      start(folder)
    } ?? false
    if !asks { start(nil) }
    return item
  }

  /// Downloads canceled because no folder was chosen ("Ask me first").
  public private(set) var cancelledDownloads: [MockDownloadItem] = []

  /// A browser created outside any page (extension `chrome.tabs.create`; `.newPopup`: `chrome.windows.create` with type
  /// popup), in `profile` (the extension's / page's).
  /// `size`: an extension's popup window's size (`chrome.windows.create` width / height), known when it's delivered.
  /// `opener`: the page the engine made it for (FedCM's sign-in pop-up, `BrowserHandle.unparentedOpener`).
  @discardableResult
  public func simulateUnparentedBrowser(url: URL, profile: ProfileKind = .shared, disposition: OpenDisposition = .newForegroundTab,
                                        size: CGSize? = nil, opener: (any BrowserHandle)? = nil,
                                        extensionOpener: ExtensionOpener? = nil) -> MockBrowserHandle {
    let handle = MockBrowserHandle(config: BrowserConfig(initialURL: url, profile: profile), engine: self)
    handle.unparentedOpener = opener
    handle.extensionOpener = extensionOpener
    browsers[handle.id] = handle
    handle.start()
    if let size { handle.simulatePreferredSize(size) }
    delegate?.engine(self, didCreateUnparentedBrowser: handle, disposition: disposition)
    return handle
  }
}

// MARK: - Browser

@MainActor
public final class MockBrowserHandle: BrowserHandle, PagePictureCapturing {
  private static var nextID = 1
  private let registeredID: BrowserID
  private var identifierDetached = false
  /// Like the CEF engine: `-id` once the underlying browser is detached (see `simulateIdentifierDetached`).
  public var id: BrowserID { identifierDetached ? BrowserID(-registeredID.rawValue) : registeredID }
  public let profile: ProfileKind
  /// The engine its config asked for (`BrowserConfig.engine`): a mock engine standing in for WebKit makes WebKit pages.
  public let pageEngine: PageEngine
  public var capabilities: PageCapabilities { pageEngine == .webkit ? .none : .engine }
  public let view: NSView
  public weak var delegate: (any BrowserHandleDelegate)?
  public private(set) var state = BrowserState()
  private weak var engine: MockBrowserEngine?
  private var history: [(url: URL, title: String)] = []
  private var index = -1
  private var loadTask: Task<Void, Never>?
  private let initialURL: URL?
  public private(set) var isVisible = true
  public private(set) var isActive = false
  public private(set) var ignoresMouseMoves = false
  public private(set) var isClosed = false
  public private(set) var evaluatedScripts: [String] = []
  /// Explicit initial document titles by URL (tests simulating placeholder titles like `"Slack"` on load).
  public var pageTitles: [URL: String] = [:]
  private var pendingFields: BrowserState.Fields = []
  private var findText = ""
  private var findOrdinal = 0

  init(config: BrowserConfig, engine: MockBrowserEngine) {
    registeredID = BrowserID(Self.nextID); Self.nextID += 1
    profile = config.profile
    pageEngine = config.engine
    self.engine = engine
    initialURL = config.initialURL
    let page = MockPageView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    view = page
    page.handle = self
    isVisible = !config.startsHidden
    page.isHidden = config.startsHidden
  }

  func start() {
    if let initialURL { load(initialURL) }
  }

  // MARK: Navigation

  /// As the engine reports a load the app starts: "typed", with no user gesture.
  public func load(_ url: URL) {
    navigate(NavigationRequest(url: url, isMainFrame: true, userGesture: false, isRedirect: false, transition: "typed"))
  }

  /// DevTools protocol answers by method (callers that read a page's DevTools, the cookie port's check); a method
  /// without one throws as an engine without DevTools.
  public var devToolsAnswers: [String: String] = [:]
  /// A controlled reply to the cookie port's DevTools read.
  public var getAllCookiesReply: (@MainActor () async throws -> String)?
  public func devToolsMethod(_ method: String, params: [String: any Sendable]) async throws -> String {
    if method == "Network.getAllCookies", let getAllCookiesReply { return try await getAllCookiesReply() }
    guard let answer = devToolsAnswers[method] else { throw DevToolsUnavailable() }
    return answer
  }

  /// A navigation the page or its server started (a server redirect by default): decided as such, then loaded.
  public func simulateNavigation(to url: URL, userGesture: Bool = false, isRedirect: Bool = true, method: String = "GET", hasBody: Bool = false,
                                 transition: String = "link") {
    navigate(NavigationRequest(url: url, isMainFrame: true, userGesture: userGesture, isRedirect: isRedirect, transition: transition,
                               method: method, hasBody: hasBody))
  }

  private func navigate(_ request: NavigationRequest) {
    let url = request.url
    let policy = delegate?.browser(self, decidePolicyFor: request) ?? .allow
    guard policy == .allow else { return }
    loadedURLs.append(url)
    history = Array(history.prefix(index + 1)) + [(url, MockPage.title(for: url))]
    index = history.count - 1
    if !request.isRedirect || state.navigationPendingSince == nil {
      state.navigationPendingSince = Date()
      notify(.content)
    }
    state.pendingNavigationURL = url
    if let host = url.host(), engine?.unreachableHosts.contains(host) == true {
      failUnreachable(url, isPost: request.method.uppercased() == "POST")
      return
    }
    if url.host() == "pending.test" {
      // The server never answers: loading, nothing committed.
      loadTask?.cancel()
      state.isLoading = true
      state.progress = 0.1
      notify(.loading)
      return
    }
    startLoad(url)
  }

  private func startLoad(_ url: URL) {
    loadTask?.cancel()
    if state.isDiscarded {
      state.isDiscarded = false
      notify(.discard)
    }
    // Like the CEF engine (`onLoadStartMainFrame`): the new page's colors come with it, and the previous page's are
    // cleared before the new document is announced.
    state.documentURL = url
    state.titleURL = nil
    state.themeColor = nil
    state.pageTopColor = nil
    state.pageTopEdge = nil
    state.topEdgeSampled = false
    state.topEdgeSample = nil
    state.pageBackgroundColor = nil
    state.pageScrolledFromTop = false
    state.pageUnderBar = nil
    state.pageBackgroundIsDefault = false
    state.topEdgeIsProvisional = false
    notify(.colors)
    delegate?.browserDidStartMainDocument(self)
    state.isLoading = true
    state.progress = 0.1
    state.lastError = nil
    // As the CEF engine: a load in a crashed page's browser says it's no longer crashed.
    let wasCrashed = state.isCrashed
    state.isCrashed = false
    state.url = url
    // Committed: nothing pending; the new document's main content comes in as it loads.
    state.navigationPendingSince = nil
    state.pendingNavigationURL = nil
    state.mainContentLoadedAt = nil
    notify(wasCrashed ? [.loading, .url, .crash, .content] : [.loading, .url, .content])
    if url.host() == "stalled.test" {
      // Its HTML is in, and one of its resources never finishes: loading for ever.
      state.title = MockPage.title(for: url)
      state.titleURL = url
      state.mainContentLoadedAt = Date()
      notify([.title, .content])
      return
    }
    if url.host() == "nocontent.test" {
      return  // committed, and its HTML never finishes arriving: loading for ever, no main content
    }
    if engine?.holdsLoads == true { return }  // committed: the test brings its main content in
    let duration = url.host() == "slow.test" ? Duration.seconds(2) : (engine?.loadDuration ?? .zero)
    if duration == .zero {
      finishLoad(url)
      return
    }
    loadTask = Task { @MainActor [weak self] in
      for p in [0.3, 0.55, 0.8] {
        do { try await Task.sleep(for: duration / 4) } catch { return }
        guard let self else { return }
        self.state.progress = p
        if p >= 0.55, self.state.mainContentLoadedAt == nil, MockPage.errorCode(for: url) == nil {
          self.state.mainContentLoadedAt = Date()
          self.notify([.loading, .content])
        } else {
          self.notify(.loading)
        }
      }
      do { try await Task.sleep(for: duration / 4) } catch { return }
      self?.finishLoad(url)
    }
  }

  private func finishLoad(_ url: URL) {
    let entry = history[safe: index] ?? (url, MockPage.title(for: url))
    state.url = entry.url
    state.canGoBack = index > 0
    state.canGoForward = index < history.count - 1
    state.isLoading = false
    state.progress = 1
    state.isSecure = url.scheme == "https"
    if let code = MockPage.errorCode(for: url) {
      state.lastError = LoadError(code: code, description: MockPage.errorName(code), failedURL: url)
      state.loadFailureCount += 1
      state.title = ""
      state.mainContentLoadedAt = nil
      notify([.url, .title, .navigation, .loading, .content])
      (view as? MockPageView)?.render(title: "", url: url, error: code)
      return
    }
    let title = pageTitles[entry.url] ?? entry.title
    state.title = title
    state.titleURL = entry.url
    state.faviconURL = MockPage.faviconURL(for: url)
    // Most real pages have a white top and no theme-color; a few hosts get a colorful one (Magic theme testing).
    state.themeColor = MockPage.hasThemeColor(url) ? MockPage.themeColor(for: url) : nil
    if samplesTopOnLoad {
      state.pageTopColor = state.themeColor ?? RGBA(r: 1, g: 1, b: 1)
      state.topEdgeSampled = true
      recordSample(page: url)
    } else {
      // Like the renderer's color report, which arrives before the engine's first top capture.
      state.pageBackgroundColor = RGBA(r: 1, g: 1, b: 1)
    }
    state.isAudible = url.path.contains("audio")
    state.hasVideo = url.path.contains("video")
    state.mediaSession = nil  // another document
    state.mainContentLoadedAt = state.mainContentLoadedAt ?? Date()
    (view as? MockPageView)?.render(title: entry.title, url: url, error: nil)
    notify([.url, .title, .navigation, .loading, .favicon, .colors, .audio, .media, .mediaSession, .content])
    delegate?.browser(self, didUpdateFavicon: MockPage.favicon(for: url))
  }

  private func notify(_ fields: BrowserState.Fields) {
    delegate?.browserDidUpdateState(self, changed: fields)
  }

  public func goBack() { historyStep(to: index - 1) }
  public func goForward() { historyStep(to: index + 1) }
  public func goToHistoryOffset(_ offset: Int) { historyStep(to: index + offset) }
  /// As Chromium does, a history step is decided as a navigation too (`isBackForward`), and goes ahead only when allowed.
  private func historyStep(to t: Int) {
    guard history.indices.contains(t) else { return }
    let request = NavigationRequest(url: history[t].url, isMainFrame: true, userGesture: true, isRedirect: false,
                                    transition: "link", isBackForward: true)
    guard (delegate?.browser(self, decidePolicyFor: request) ?? .allow) == .allow else { return }
    index = t
    startLoad(history[t].url)
  }
  public func navigationHistory() async -> [NavigationEntry] {
    history.enumerated().map { NavigationEntry(offset: $0.offset - index, url: $0.element.url, title: $0.element.title) }
  }
  public private(set) var reloadCount = 0
  public func reload(ignoringCache: Bool) {
    reloadCount += 1
    if let url = history[safe: index]?.url { startLoad(url) }
  }
  /// `retryFailedLoad` calls (`ErrorAutoRetry`).
  public private(set) var retryCount = 0
  public func retryFailedLoad() {
    guard let error = state.lastError, let url = error.failedURL ?? history[safe: index]?.url else { return }
    retryCount += 1
    // As Chromium: the error stays while it tries; it goes when a document commits, or the next failure replaces it.
    state.navigationPendingSince = Date()
    state.pendingNavigationURL = url
    state.isLoading = true
    state.progress = 0.1
    notify([.loading, .content])
    if let host = url.host(), engine?.unreachableHosts.contains(host) == true {
      failUnreachable(url, isPost: error.isPost)
    } else {
      startLoad(url)
    }
  }
  public func stopLoading() {
    loadTask?.cancel()
    loadTask = nil
    if state.isLoading {
      state.isLoading = false
      state.progress = 1
      state.navigationPendingSince = nil
      state.pendingNavigationURL = nil
      notify([.loading, .content])
    }
  }

  /// A load to a server that's down: ERR_CONNECTION_REFUSED after the engine's load time, nothing committed (the error
  /// replaces what the page showed, as Chromium's error page does). `isPost`: it was a form's POST (`LoadError.isPost`).
  private func failUnreachable(_ url: URL, isPost: Bool = false) {
    loadTask?.cancel()
    state.isLoading = true
    state.progress = 0.1
    notify(.loading)
    let fail = { @MainActor [weak self] in
      guard let self else { return }
      self.state.lastError = LoadError(code: -102, description: "ERR_CONNECTION_REFUSED", failedURL: url, isPost: isPost)
      self.state.loadFailureCount += 1
      self.state.navigationPendingSince = nil
      self.state.pendingNavigationURL = nil
      self.state.mainContentLoadedAt = nil
      self.state.isLoading = false
      self.state.progress = 1
      self.notify([.loading, .content])
    }
    let duration = engine?.loadDuration ?? .zero
    if duration == .zero { fail(); return }
    loadTask = Task { @MainActor in
      do { try await Task.sleep(for: duration) } catch { return }
      fail()
    }
  }

  // MARK: Presentation

  /// `setVisible` calls, shown or hidden (tests: a show-only `TabRuntime.setVisibleTabs` leaves the other pages alone).
  public private(set) var setVisibleCalls = 0
  public func setVisible(_ visible: Bool) {
    setVisibleCalls += 1
    isVisible = visible
    view.isHidden = !visible
    // Like content's NavigationController::SetActive: a discarded page reloads its current entry once shown.
    if visible { reloadIfDiscarded() }
  }

  // MARK: Discard (patch 0009)

  /// Times the page was discarded; a discard the page refuses (shown, `refusesDiscard`) doesn't count.
  public private(set) var discardCount = 0
  /// The next discard is refused, as content refuses one while a navigation is about to commit.
  public var refusesDiscard = false
  public func discard() -> Bool {
    guard engine?.canDiscardPages == true, !isClosed else { return false }
    if state.isDiscarded { return true }
    guard !isVisible, !refusesDiscard, !state.isCrashed else { return false }
    loadTask?.cancel()
    discardCount += 1
    state.isDiscarded = true
    state.isLoading = false
    state.isAudible = false
    state.hasVideo = false
    state.isInPictureInPicture = false
    state.isEditableFocused = false
    state.isMediaFocused = false
    state.mediaSession = nil
    state.mainContentLoadedAt = nil
    state.navigationPendingSince = nil
    notify([.discard, .loading, .audio, .media, .mediaSession, .focus, .content])
    return true
  }
  public func reloadIfDiscarded() {
    guard state.isDiscarded, let url = history[safe: index]?.url else { return }
    state.isDiscarded = false
    notify(.discard)
    startLoad(url)
  }
  public func activate() {
    isActive = true
    engine?.browsers.values.forEach { if $0 !== self && $0.profile == profile { $0.isActive = false } }
  }
  public func setIgnoresMouseMoves(_ ignore: Bool) { ignoresMouseMoves = ignore }
  public func exitFullscreen() {
    guard state.isFullscreen || state.isInOwnFullscreenWindow else { return }
    state.isFullscreen = false
    state.isInOwnFullscreenWindow = false
    notify(.fullscreen)
  }
  public func focusContent() { view.window?.makeFirstResponder(view) }
  /// Automatic focus asks (`focusContent(unlessMovedFrom:)`) so far; the mock is always shown, so it takes the keyboard.
  public private(set) var automaticFocusAsks = 0
  public func focusContent(unlessMovedFrom responder: NSResponder?) {
    automaticFocusAsks += 1
    focusContent()
  }

  // MARK: Find

  public func find(_ text: String, forward: Bool, matchCase: Bool, findNext: Bool) {
    let haystack = MockPage.bodyText(title: state.title, url: state.url)
    let options: String.CompareOptions = matchCase ? [] : [.caseInsensitive]
    var count = 0
    var range = haystack.startIndex..<haystack.endIndex
    while !text.isEmpty, let r = haystack.range(of: text, options: options, range: range) {
      count += 1
      range = r.upperBound..<haystack.endIndex
    }
    if text != findText {
      findOrdinal = count > 0 ? 1 : 0
      findText = text
    } else if findNext && count > 0 {
      findOrdinal = forward ? (findOrdinal % count) + 1 : ((findOrdinal - 2 + count) % count) + 1
    }
    delegate?.browser(self, findResult: FindResult(matchCount: count, activeMatchOrdinal: findOrdinal, isFinal: true))
  }
  public func stopFinding(clearSelection: Bool) { findText = ""; findOrdinal = 0 }

  public func setZoomLevel(_ level: Double) { state.zoomLevel = level; notify(.zoom) }
  public private(set) var speculativePreload = false
  public private(set) var notificationsMuted = false
  public func setAudioMuted(_ muted: Bool) { state.isMuted = muted; notify(.audio) }
  public func setSpeculativePreload(_ enabled: Bool) { speculativePreload = enabled }
  /// The last `setDetachedSize` (`.zero`: none).
  public private(set) var detachedSize: CGSize = .zero
  public func setDetachedSize(_ size: CGSize) { detachedSize = size }
  public func setNotificationsMuted(_ muted: Bool) { notificationsMuted = muted }
  /// Simulates an in-flight pre-commit navigation where Chromium has set `state.url` (with a stale `mainContentLoadedAt`
  /// and active `navigationPendingSince`) before `documentURL` commits.
  public func simulatePreCommitState(url: URL) {
    loadTask?.cancel()
    state.url = url
    state.documentURL = nil
    state.isLoading = true
    state.progress = 0.1
    state.lastError = nil
    state.mainContentLoadedAt = Date()
    state.navigationPendingSince = state.navigationPendingSince ?? Date()
  }

  /// Simulates a navigation that ended without committing a document (e.g. HTTP 204 No Content).
  public func simulateUncommittedLoadEnd() {
    loadTask?.cancel()
    state.documentURL = nil
    state.isLoading = false
    state.progress = 1.0
    state.lastError = nil
    notify(.loading)
  }

  /// A held load's main content comes in (`MockBrowserEngine.holdsLoads`), as at a timed load's 55 %.
  public func simulateMainContent() {
    state.progress = 0.55
    state.mainContentLoadedAt = Date()
    notify([.loading, .content])
  }

  /// Simulates an SPA `history.pushState` route change where `state.url` diverges from `state.documentURL`.
  public func simulateSPARouteChange(to url: URL) {
    state.url = url
    notify(.url)
  }

  /// Simulates a late subframe load-end notification after the main document already finished loading.
  public func simulateLateLoadingEndNotification() {
    state.isLoading = false
    notify(.loading)
  }
  /// Every control asked of the page's media session, in order. Play and pause change the session as a page would.
  public private(set) var mediaControls: [MediaControlAction] = []
  public func mediaControl(_ action: MediaControlAction) {
    mediaControls.append(action)
    guard var session = state.mediaSession else { return }
    switch action {
    case .play: session.isPlaying = true
    case .pause: session.isPlaying = false
    case .next, .previous: return
    }
    simulateMediaSession(session)
  }
  /// The page's media session starts, changes or (nil) ends; playing, it's heard too unless `audible` says otherwise.
  public func simulateMediaSession(_ session: PageMediaSession?, audible: Bool? = nil) {
    state.mediaSession = session
    state.isAudible = audible ?? (session?.isPlaying ?? false)
    notify([.mediaSession, .audio])
  }
  /// Last user agent override (nil = none), its client hints, and every URL loaded, in order.
  public var userAgentOverride: String? { userAgentOverrideValue?.userAgent }
  public var userAgentMetadataOverride: UserAgentMetadata? { userAgentOverrideValue?.metadata }
  public private(set) var userAgentOverrideValue: UserAgentOverride?
  public private(set) var loadedURLs: [URL] = []
  public func setUserAgentOverride(_ override: UserAgentOverride?, completion: @escaping @MainActor () -> Void) {
    userAgentOverrideValue = override
    completion()
  }
  /// A controlled reply to the engine switch's draw check.
  public var engineSwitchDrawReply: (@MainActor () async throws -> String?)?
  /// A controlled reply to a comeback's wait for two frames (`PageComebacks.twoFrames`).
  public var comebackDrawReply: (@MainActor () async throws -> String?)?
  public func evaluateJavaScript(_ script: String) async throws -> String? { try await evaluateJavaScript(script, userGesture: false) }
  public func evaluateJavaScript(_ script: String, userGesture: Bool) async throws -> String? {
    evaluatedScripts.append(script)
    if script == TabRuntime.drawnAfterContent, let engineSwitchDrawReply { return try await engineSwitchDrawReply() }
    if script == PageComebacks.twoFrames, let comebackDrawReply { return try await comebackDrawReply() }
    if scriptBusyMainThread > 0 {
      let busyUntil = Date().addingTimeInterval(scriptBusyMainThread)
      while Date() < busyUntil {}   // the main thread kept busy: nothing else runs on it meanwhile
    }
    if scriptDelay > .zero { try? await Task.sleep(for: scriptDelay) }
    if scriptAnswerBusyMainThread > 0 {
      let busyUntil = Date().addingTimeInterval(scriptAnswerBusyMainThread)
      while Date() < busyUntil {}
    }
    if let scriptResult, let result = scriptResult(script) { return result }
    // A comeback's wait for two frames (`PageComebacks.twoFrames`), an engine switch's (`TabRuntime.drawnAfterContent`):
    // drawn, unless the page has no document.
    if script == PageComebacks.twoFrames || script == TabRuntime.drawnAfterContent { return state.isDiscarded || isClosed ? nil : "1" }
    if script.contains("document.title") { return "\"\(state.title)\"" }
    if script.contains("location.href") { return "\"\(state.url?.absoluteString ?? "")\"" }
    return nil
  }
  public func showDevTools() {}
  /// The last "never dock" mark set on this page (`BrowserHandle.keepDevToolsInOwnWindow`).
  public private(set) var keepsDevToolsInOwnWindow = false
  @discardableResult public func keepDevToolsInOwnWindow(_ ownWindow: Bool) -> Bool {
    keepsDevToolsInOwnWindow = ownWindow
    return true
  }
  public func printPage() {}
  public func viewSource() {}
  public func togglePictureInPicture() {
    guard state.hasVideo else { return }
    state.isInPictureInPicture.toggle()
    notify(.media)
  }
  /// The page's video goes to Picture in Picture or leaves it, by the page's own doing.
  public func simulatePictureInPicture(_ on: Bool) {
    state.isInPictureInPicture = on
    notify(.media)
  }
  /// Pages asked to float their video by themselves (`enterPictureInPictureAutomatically`), in order.
  public private(set) var automaticPictureInPictureAsks = 0
  public func enterPictureInPictureAutomatically(completion: @escaping @MainActor (Bool) -> Void) {
    automaticPictureInPictureAsks += 1
    guard state.hasVideo, !state.isInPictureInPicture else { return completion(false) }
    state.isInPictureInPicture = true
    notify(.media)
    completion(true)
  }
  /// A screen share the page runs (`BrowserState.screenShare`), as the engine reports it, or none.
  public func simulateScreenShare(_ share: ScreenShareState?) {
    state.screenShare = share
    notify(.capture)
  }
  /// `stopScreenShare` asked, and the pages `shareInstead` asked to share.
  public private(set) var screenShareStops = 0
  public private(set) var sharedInstead: [BrowserID] = []
  public func stopScreenShare() { screenShareStops += 1 }
  public func shareInstead(_ page: BrowserID) { sharedInstead.append(page) }
  /// How many times `exitPictureInPicture` was asked (the player card's ✕).
  public private(set) var pictureInPictureExits = 0
  public func exitPictureInPicture() {
    pictureInPictureExits += 1
    guard state.isInPictureInPicture else { return }
    state.isInPictureInPicture = false
    notify(.media)
  }
  /// Pictures taken (`PagePictureCapturing`); `pictureResult` decides what each gives (default: a small JPEG-sized blob
  /// of `pictureBytes`, none while hidden like a page that draws nothing).
  public private(set) var pictureCaptures = 0
  public var pictureBytes = 300_000
  public var pictureResult: (@MainActor (MockBrowserHandle) -> PagePictureResult)?
  public func capturePicture(quality: Int, timeout: TimeInterval) async -> PagePictureResult {
    pictureCaptures += 1
    if let pictureResult { return pictureResult(self) }
    guard isVisible, !isClosed, !state.isDiscarded else { return .failed }
    let size = view.bounds.size
    return .picture(PagePictureCapture(jpeg: Data(repeating: 0xFF, count: pictureBytes), pixelSize: CGSize(width: size.width * 2, height: size.height * 2)))
  }

  public func captureSnapshot() async -> NSImage? {
    let bounds = view.bounds
    guard bounds.width > 0, bounds.height > 0, let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
    view.cacheDisplay(in: bounds, to: rep)
    let image = NSImage(size: bounds.size)
    image.addRepresentation(rep)
    return image
  }

  public func close(force: Bool) {
    guard !isClosed else { return }
    isClosed = true
    loadTask?.cancel()
    view.removeFromSuperview()
    engine?.forget(self)
    delegate?.browserDidClose(self)
  }

  // MARK: Simulation hooks

  /// Page-initiated new window (window.open / target=_blank / ⌘-click). Mirrors CEF: `willOpen` first, then the
  /// child arrives via `didOpenChild` on the next main-actor turn.
  public func simulateWindowOpen(url: URL?, disposition: OpenDisposition, features: PopupFeatures = PopupFeatures(), userGesture: Bool = true) {
    guard let engine else { return }
    let decision = delegate?.browser(self, willOpen: url, disposition: disposition, features: features, userGesture: userGesture) ?? .allow
    guard decision == .allow else { return }
    let child = engine.makeChild(of: self, url: url)
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.delegate?.browser(self, didOpenChild: child, disposition: disposition, features: features)
      child.start()
    }
  }

  /// `window.close()` from the page.
  public func simulateWindowClose() { delegate?.browserDidRequestClose(self) }
  /// The main-frame load of `url` failed with `code` (a certificate warning's deny, `ERR_CERT_*`).
  /// `stillLoading`: the error comes while the failed load still loads, as Chromium's does (it commits its error page,
  /// then stops loading).
  public func simulateLoadError(code: Int, url: URL, stillLoading: Bool = false) {
    state.lastError = LoadError(code: code, description: MockPage.errorName(code), failedURL: url)
    state.loadFailureCount += 1
    state.isLoading = stillLoading
    notify([.loading, .content])
  }
  /// A main-frame navigation to `url` began and nothing has committed yet: the last load's error goes, as WebKit's
  /// `didStartProvisionalNavigation` clears it (a certificate warning's page then stays under it until a page commits).
  public func simulateNavigationStart(to url: URL) {
    state.lastError = nil
    state.isLoading = true
    state.navigationPendingSince = Date()
    state.pendingNavigationURL = url
    notify([.loading, .content])
  }
  /// A one-page app's route (`history.pushState`): the address changes, no navigation, no new page.
  /// `deliver: false` holds the notification back to simulate CEF coalescing callbacks in one run-loop turn.
  public func simulateAddressChange(to url: URL, deliver: Bool = true) {
    if history.indices.contains(index) { history[index].url = url } else { history = [(url, MockPage.title(for: url))]; index = 0 }
    state.url = url
    if deliver {
      let fields = pendingFields.union(.url)
      pendingFields = []
      notify(fields)
    } else {
      pendingFields.insert(.url)
    }
  }
  /// The page updates `document.title` after a load or `history.pushState` (CEF `OnTitleChange`).
  /// `deliver: false` holds the notification back to simulate CEF coalescing callbacks in one run-loop turn.
  public func simulateTitleChange(_ title: String, deliver: Bool = true) {
    if history.indices.contains(index) { history[index].title = title }
    state.title = title
    state.titleURL = state.url
    if deliver {
      let fields = pendingFields.union(.title)
      pendingFields = []
      notify(fields)
    } else {
      pendingFields.insert(.title)
    }
  }
  /// A subframe starts or finishes loading inside the current main document (no `browserDidStartMainDocument`).
  public func simulateSubframeLoading(_ loading: Bool) {
    state.isLoading = loading
    state.progress = loading ? 0.5 : 1
    notify(.loading)
  }
  /// The pointer entered (`url`) or left (nil) a link (CEF `OnStatusMessage`).
  public func simulateHoverLink(_ url: URL?) { delegate?.browser(self, didHoverLink: url) }
  /// False: a finished load reports only the page's background, and the top is sampled later (`simulateColors`).
  public var samplesTopOnLoad = true
  /// What a script evaluates to (JSON), when not nil (else the built-in answers).
  public var scriptResult: (@MainActor (String) -> String?)?
  /// How long a script takes to answer (a busy renderer, a script held behind a navigation).
  public var scriptDelay: Duration = .zero
  /// How long a script keeps the main thread busy as it starts (a busy app).
  public var scriptBusyMainThread: TimeInterval = 0
  /// How long a script keeps the main thread busy as it answers (after `scriptDelay`).
  public var scriptAnswerBusyMainThread: TimeInterval = 0
  /// A color report: the renderer's theme color / background, or an analyzed top capture (`sampled`).
  /// `page`: the URL the sample was taken on (default: the document's; a same-document navigation can change it).
  /// `deliver: false` holds the notification back (the engine coalesces notifications until its run loop turn ends).
  /// `provisional`: the capture saw only the window's default background while the page was loading.
  public func simulateColors(theme: RGBA? = nil, background: RGBA? = nil, top: RGBA? = nil, edge: PageTopEdge? = nil, sampled: Bool,
                             page: URL? = nil, provisional: Bool = false, deliver: Bool = true) {
    state.themeColor = theme
    state.pageBackgroundColor = background
    state.pageTopColor = top
    state.pageTopEdge = edge
    state.topEdgeSampled = sampled
    state.topEdgeIsProvisional = provisional
    if sampled { recordSample(page: page ?? state.documentURL) }
    if deliver { notify(.colors) }
  }
  /// The page scrolled from its top (or back), and what's under the top bar then (the renderer's color report).
  /// A scroll of the page ended (the renderer's settle report: the wheel, the scrollbar, the keyboard).
  public func simulateScrollEnd() {
    state.scrollSettles += 1
    notify(.scroll)
  }

  public func simulateScroll(fromTop scrolled: Bool, underBar: PageUnderBar? = nil) {
    state.pageScrolledFromTop = scrolled
    state.pageUnderBar = scrolled ? underBar : nil
    notify(.colors)
  }
  /// The page's own color report (theme color / background) after a capture: the capture's state stays.
  /// `defaultBackground`: the background is the default canvas (the page sets none).
  public func simulateColorReport(theme: RGBA? = nil, background: RGBA?, defaultBackground: Bool = false) {
    state.themeColor = theme
    state.pageBackgroundColor = background
    state.pageBackgroundIsDefault = defaultBackground
    notify(.colors)
  }
  /// Counts accepted samples for the browser's lifetime, across navigations (like the CEF engine's).
  private var sampleSerial = 0
  private func recordSample(page: URL?) {
    sampleSerial += 1
    state.topEdgeSample = TopEdgeSample(serial: sampleSerial, pageURL: page,
                                        colors: PageColors(sampledTop: state.pageTopColor, themeColor: state.themeColor,
                                                           background: state.pageBackgroundIsDefault ? nil : state.pageBackgroundColor))
  }

  /// The page's beforeunload handler (Chromium patch 0087), nil without one: `.leaves` lets the page go without asking,
  /// `.asks` asks the person ("Leave site?") with a beforeunload dialog, whose answer is the ask's, `.hangs` never
  /// answers (a page stuck in its handler).
  public enum BeforeUnload { case leaves, asks, hangs }
  public var beforeUnload: BeforeUnload?
  /// The beforeunload dialogs the page sent when asked before Dew leaves it, newest last.
  public private(set) var beforeUnloadDialogs: [MockJSDialogRequest] = []
  /// How many times Dew asked the page before leaving it.
  public private(set) var beforeUnloadAsks = 0
  /// As the engine: an ask's answer comes back a moment after the person's (once the page's handlers finish), by
  /// `finishBeforeUnload()`. Until then the page reports no handler and can't be asked again. Off: at once.
  public var beforeUnloadAnswersLate = false
  private var lateBeforeUnloadAnswers: [@MainActor () -> Void] = []
  private var beforeUnloadBusy: Bool { !lateBeforeUnloadAnswers.isEmpty }
  /// The page's handlers finish: the answers held by `beforeUnloadAnswersLate` come back.
  public func finishBeforeUnload() {
    let answers = lateBeforeUnloadAnswers
    lateBeforeUnloadAnswers = []
    for answer in answers { answer() }
  }

  /// The CEF engine's handle ids change (to `-handleIdentifier`) once the Chromium browser is gone — e.g. in the close
  /// notifications of a page that called `window.close()`.
  public func simulateIdentifierDetached() { identifierDetached = true }

  @discardableResult
  public func simulateJSDialog(_ kind: JSDialogKind, message: String, defaultPrompt: String = "") -> MockJSDialogRequest {
    let req = MockJSDialogRequest(kind: kind, origin: state.url, message: message, defaultPrompt: defaultPrompt)
    if delegate?.browser(self, requestsJSDialog: req) != true { req.respond(accept: kind == .alert, text: nil) }
    return req
  }

  /// The page opens a link in another app (a `zoommtg:` link).
  @discardableResult
  public func simulateExternalProtocol(_ url: URL, userGesture: Bool = false) -> MockExternalProtocolRequest {
    let req = MockExternalProtocolRequest(url: url, origin: state.url, userGesture: userGesture)
    delegate?.browser(self, requestsExternalProtocol: req)
    return req
  }

  @discardableResult
  public func simulatePermissionRequest(_ kinds: Set<PermissionKind>) -> MockPermissionRequest {
    let req = MockPermissionRequest(origin: state.url, kinds: kinds)
    delegate?.browser(self, requestsPermission: req)
    return req
  }

  /// The renderer processes the page reports (`rendererProcessIDs`).
  public var simulatedRendererPIDs: [Int32] = []
  /// Awaited by each renderer lookup first (tests that change a page while a pass waits on its answer).
  public var rendererProcessIDsGate: (@MainActor () async -> Void)?
  public func rendererProcessIDs() async -> [Int32] {
    if let gate = rendererProcessIDsGate { await gate() }
    return state.isDiscarded ? [] : simulatedRendererPIDs
  }
  /// The first of `simulatedRendererPIDs`, as the page's main frame's; nil while `mainRendererPIDKnown` is off (a page
  /// that hasn't said which yet).
  public var mainRendererProcessID: Int32? {
    state.isDiscarded || state.isCrashed || !mainRendererPIDKnown ? nil : simulatedRendererPIDs.first
  }
  public var mainRendererPIDKnown = true

  /// The page uses the camera, the microphone or shares the screen (or stops).
  public func simulateCapture(camera: Bool = false, microphone: Bool = false, screen: Bool = false) {
    state.isCapturingCamera = camera
    state.isCapturingMicrophone = microphone
    state.isCapturingScreen = screen
    notify(.capture)
  }

  /// A key pressed while the page has the keyboard: the engine asks before the page gets it. Returns whether the app
  /// took it.
  @discardableResult
  public func simulateKeyDown(_ characters: String, modifiers: NSEvent.ModifierFlags = []) -> Bool {
    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                                       context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                       isARepeat: false, keyCode: 0) else { return false }
    return delegate?.browser(self, handleKeyEvent: event, isPreDispatch: true) ?? false
  }

  /// Text arrived in a field without a key (Paste from a menu, a drop, dictation, autofill): the page's `input` event.
  public func simulateUserEdit() { delegate?.browserUserDidEdit(self) }

  public func simulateEditableFocus(_ focused: Bool) {
    state.isEditableFocused = focused
    notify(.focus)
  }

  /// A video, audio or a player holding one takes the page's focus (or leaves it).
  public func simulateMediaFocus(_ focused: Bool) {
    state.isMediaFocused = focused
    notify(.focus)
  }

  /// Simulates Chromium's generic loading-state flip (e.g. a subframe load on the same document).
  public func simulateLoading(_ loading: Bool, progress: Double? = nil) {
    state.isLoading = loading
    if let progress { state.progress = progress }
    notify(.loading)
  }

  /// A main-frame navigation canceled before it committed, as the CEF engine reports ERR_ABORTED.
  public func simulateNavigationCancelled() { delegate?.browserDidCancelMainFrameNavigation(self) }

  public func simulateCrash(reason: String = "crashed") {
    // Like DewBrowser: a page freed in place has no document to lose, its renderer going isn't reported.
    guard !state.isDiscarded else { return }
    state.isCrashed = true
    notify(.crash)
    delegate?.browser(self, renderProcessTerminated: reason)
  }

  /// The page stopped answering input, as the engine reports it. Terminating the request ends the renderer
  /// (`simulateCrash(reason: RenderTermination.endedStuck)`; a page sharing it: call that on it too).
  @discardableResult
  public func simulateUnresponsive() -> MockUnresponsiveRequest {
    let request = MockUnresponsiveRequest(browser: self)
    delegate?.browser(self, becameUnresponsive: request)
    return request
  }

  public func simulateResponsive() { delegate?.browserBecameResponsive(self) }

  /// The page's last picture (`BrowserHandle.lastPicture`), set by tests.
  public var lastPicture: PagePicture?
  public var unparentedOpener: (any BrowserHandle)?
  public var extensionOpener: ExtensionOpener?

  /// The size the page asks to be shown at (an action popup's auto-resize, an extension's popup window resized).
  public func simulatePreferredSize(_ size: CGSize?) {
    state.preferredContentSize = size
    notify(.preferredSize)
  }

  public func simulateHTMLFullscreen(_ on: Bool) {
    state.isFullscreen = on
    notify(.fullscreen)
  }

  /// Fullscreen in the engine's own window, as WebKit shows it: `fullscreen` false with `window` true is that window
  /// still taking the page back.
  public func simulateOwnFullscreenWindow(fullscreen: Bool, window: Bool) {
    state.isFullscreen = fullscreen
    state.isInOwnFullscreenWindow = window
    notify(.fullscreen)
  }

  /// A video with media keys (EME) in the page, paused: not playing, but protected.
  public func simulateProtectedVideo(_ on: Bool) {
    state.hasProtectedVideo = on
    notify(.media)
  }

  /// A video in the page starts or stops playing (`BrowserState.isPlayingVideo`).
  public func simulatePlayingVideo(_ on: Bool) {
    state.isPlayingVideo = on
    notify(.media)
  }

  /// Clicks one of the fake links drawn on the page (0: same tab, 1: target=_blank, 2: popup with features).
  func clickLink(_ index: Int, modifiers: NSEvent.ModifierFlags) {
    guard let base = state.url else { return }
    let next = MockPage.linkURL(from: base, index: index)
    if modifiers.contains(.command) {
      simulateWindowOpen(url: next, disposition: modifiers.contains(.shift) ? .newForegroundTab : .newBackgroundTab)
      return
    }
    if modifiers.contains(.shift) {
      simulateWindowOpen(url: next, disposition: .newWindow)
      return
    }
    switch index {
    case 1: simulateWindowOpen(url: next, disposition: .newForegroundTab)
    case 2: simulateWindowOpen(url: URL(string: "https://accounts.example.com/signin"), disposition: .newPopup,
                               features: PopupFeatures(width: 480, height: 560, isPopup: true))
    default: load(next)
    }
  }

  func keyDown(_ event: NSEvent) -> Bool {
    delegate?.browser(self, handleKeyEvent: event, isPreDispatch: false) ?? false
  }

  func focusChanged(_ focused: Bool) {
    delegate?.browser(self, didChangeFocus: focused)
  }
}

// MARK: - Page view

/// Native stand-in for web content: white page, theme-colored header strip, big title, URL, three clickable "links".
@MainActor
final class MockPageView: NSView {
  weak var handle: MockBrowserHandle?
  private var title = ""
  private var url: URL?
  private var errorCode: Int?
  static let linkTitles = ["Next page →", "Open in new tab ↗", "Sign in with popup"]

  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }

  func render(title: String, url: URL?, error: Int?) {
    self.title = title
    self.url = url
    self.errorCode = error
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.white.setFill()
    bounds.fill()
    if let url, MockPage.hasThemeColor(url) {
      let theme = MockPage.themeColor(for: url)
      NSColor(srgbRed: theme.r, green: theme.g, blue: theme.b, alpha: 1).setFill()
      NSRect(x: 0, y: 0, width: bounds.width, height: 64).fill()
    }
    guard errorCode == nil else { return }
    let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: NSColor.black]
    (title as NSString).draw(at: NSPoint(x: 40, y: 96), withAttributes: titleAttrs)
    let urlAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.darkGray]
    ((url?.absoluteString ?? "") as NSString).draw(at: NSPoint(x: 40, y: 142), withAttributes: urlAttrs)
    let body = MockPage.loremIpsum as NSString
    body.draw(in: NSRect(x: 40, y: 250, width: max(100, bounds.width - 80), height: max(0, bounds.height - 270)),
              withAttributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.gray])
    for (i, text) in Self.linkTitles.enumerated() {
      (text as NSString).draw(at: Self.linkRect(i).origin, withAttributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium),
                                                                           .foregroundColor: NSColor.linkColor, .underlineStyle: 1])
    }
  }

  static func linkRect(_ i: Int) -> NSRect { NSRect(x: 40 + CGFloat(i) * 200, y: 190, width: 180, height: 24) }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    let p = convert(event.locationInWindow, from: nil)
    for i in 0..<Self.linkTitles.count where Self.linkRect(i).contains(p) {
      handle?.clickLink(i, modifiers: event.modifierFlags)
      return
    }
  }

  override func otherMouseDown(with event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    for i in 0..<Self.linkTitles.count where Self.linkRect(i).contains(p) {
      handle?.clickLink(i, modifiers: [.command])
      return
    }
  }

  override func keyDown(with event: NSEvent) {
    if handle?.keyDown(event) == true { return }
    super.keyDown(with: event)
  }

  override func becomeFirstResponder() -> Bool { handle?.focusChanged(true); return true }
  override func resignFirstResponder() -> Bool { handle?.focusChanged(false); return true }
}

/// Deterministic fake page data derived from the URL.
public enum MockPage {
  public static let loremIpsum = "Dew mock page. Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat."

  public static func title(for url: URL) -> String {
    // A page kept in its own address (`data:text/html`, like the tour's practice pages) has the `<title>` written in
    // it, as an engine reads it.
    if url.scheme == "data", let html = url.absoluteString.removingPercentEncoding, let open = html.range(of: "<title>"),
       let close = html.range(of: "</title>", range: open.upperBound..<html.endIndex), open.upperBound < close.lowerBound {
      return String(html[open.upperBound..<close.lowerBound])
    }
    guard let host = url.host(), !host.isEmpty else { return url.absoluteString }
    var name = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    if let dot = name.firstIndex(of: ".") { name = String(name[..<dot]) }
    let base = name.prefix(1).uppercased() + name.dropFirst()
    let last = url.lastPathComponent
    return (last.isEmpty || last == "/") ? base : "\(base) – \(last)"
  }

  public static func bodyText(title: String, url: URL?) -> String { "\(title) \(url?.absoluteString ?? "") \(loremIpsum)" }

  public static func faviconURL(for url: URL) -> URL? {
    guard let host = url.host() else { return nil }
    return URL(string: "https://\(host)/favicon.ico")
  }

  public static func hue(for url: URL) -> Double {
    let s = url.host() ?? url.absoluteString
    let sum = s.unicodeScalars.reduce(UInt32(7)) { ($0 &* 31) &+ $1.value }
    return Double(sum % 360) / 360
  }

  /// Hosts whose mock page declares a theme color (`theme.test`, and any host containing "color").
  public static func hasThemeColor(_ url: URL) -> Bool {
    let host = url.host() ?? ""
    return host == "theme.test" || host.contains("color") || host.contains("figma") || host.contains("linear")
  }

  public static func themeColor(for url: URL) -> RGBA {
    let c = NSColor(calibratedHue: hue(for: url), saturation: 0.55, brightness: 0.92, alpha: 1).usingColorSpace(.sRGB)!
    return RGBA(r: c.redComponent, g: c.greenComponent, b: c.blueComponent)
  }

  public static func favicon(for url: URL) -> NSImage {
    let letter = String(title(for: url).prefix(1))
    let color = NSColor(calibratedHue: hue(for: url), saturation: 0.7, brightness: 0.8, alpha: 1)
    return NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
      color.setFill()
      NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
      let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 20, weight: .bold), .foregroundColor: NSColor.white]
      let size = (letter as NSString).size(withAttributes: attrs)
      (letter as NSString).draw(at: NSPoint(x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2), withAttributes: attrs)
      return true
    }
  }

  public static func errorCode(for url: URL) -> Int? {
    guard url.host() == "error.test" else { return nil }
    return Int(url.lastPathComponent) ?? -105
  }

  public static func errorName(_ code: Int) -> String {
    switch code {
    case -105: return "ERR_NAME_NOT_RESOLVED"
    case -106: return "ERR_INTERNET_DISCONNECTED"
    case -102: return "ERR_CONNECTION_REFUSED"
    case -118: return "ERR_CONNECTION_TIMED_OUT"
    case -200: return "ERR_CERT_COMMON_NAME_INVALID"
    default: return "ERR_FAILED"
    }
  }

  static func linkURL(from base: URL, index: Int) -> URL {
    var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) ?? URLComponents()
    let n = (Int(base.lastPathComponent.replacingOccurrences(of: "page", with: "")) ?? 0) + 1
    comps.path = "/page\(n)"
    comps.query = nil
    return comps.url ?? base
  }
}

// MARK: - Prompts / downloads / extensions

@MainActor
public final class MockUnresponsiveRequest: UnresponsivePageRequest {
  public private(set) var waits = 0
  public private(set) var terminations = 0
  weak var browser: MockBrowserHandle?
  init(browser: MockBrowserHandle) { self.browser = browser }
  public func wait() { waits += 1 }
  public func terminate() {
    terminations += 1
    browser?.simulateCrash(reason: RenderTermination.endedStuck)
  }
}

extension MockBrowserHandle: BeforeUnloadAskingHandle {
  public var hasBeforeUnloadHandlerNow: Bool { beforeUnload != nil && !isClosed && !beforeUnloadBusy }
  /// As the engine: a page that lets go answers at once; one that asks sends its dialog first, and its answer is the
  /// ask's.
  public func askBeforeUnloadNow(_ done: @escaping @MainActor (Bool) -> Void) -> Bool {
    guard let beforeUnload, !isClosed, !beforeUnloadBusy else { return false }
    beforeUnloadAsks += 1
    switch beforeUnload {
    case .leaves:
      done(true)
    case .hangs:
      break
    case .asks:
      let dialog = MockJSDialogRequest(kind: .beforeUnload, origin: state.url, message: "", defaultPrompt: "")
      dialog.onRespond = { [weak self] leave in
        guard let self, self.beforeUnloadAnswersLate else { done(leave); return }
        self.lateBeforeUnloadAnswers.append { done(leave) }
      }
      beforeUnloadDialogs.append(dialog)
      if delegate?.browser(self, requestsJSDialog: dialog) != true { dialog.respond(accept: true, text: nil) }
    }
    return true
  }
}

@MainActor
public final class MockJSDialogRequest: JSDialogRequest {
  public let kind: JSDialogKind
  public let origin: URL?
  public let message: String
  public let defaultPrompt: String
  public let isReload: Bool
  public private(set) var response: (accept: Bool, text: String?)?
  public var onEngineCancel: (@MainActor () -> Void)?
  /// The page hears the answer (a beforeunload asked before leaving: its ask's answer).
  var onRespond: (@MainActor (Bool) -> Void)?
  init(kind: JSDialogKind, origin: URL?, message: String, defaultPrompt: String, isReload: Bool = false) {
    self.kind = kind; self.origin = origin; self.message = message; self.defaultPrompt = defaultPrompt; self.isReload = isReload
  }
  public func respond(accept: Bool, text: String?) {
    guard response == nil else { return }
    response = (accept, text)
    onRespond?(accept)
  }
  /// The engine ends the dialog unanswered (the page went to another site or closed): answered "cancel".
  public func simulateEngineCancel() {
    guard response == nil else { return }
    response = (false, nil)
    onRespond?(false)
    onEngineCancel?()
  }
}

@MainActor
public final class MockExternalProtocolRequest: ExternalProtocolRequest {
  public let url: URL
  public let origin: URL?
  public let userGesture: Bool
  public private(set) var response: (open: Bool, remember: Bool)?
  init(url: URL, origin: URL?, userGesture: Bool) { self.url = url; self.origin = origin; self.userGesture = userGesture }
  public func respond(open: Bool, remember: Bool) { if response == nil { response = (open, remember) } }
}

@MainActor
public final class MockPermissionRequest: PermissionRequest {
  public let origin: URL?
  public let kinds: Set<PermissionKind>
  /// What a test says the engine can grant once (`PermissionRequest.canAllowOnce`).
  public var canAllowOnce = false
  /// The page that asks, when it isn't the requesting origin's (`PermissionRequest.pageURL`).
  public var pageURL: URL?
  public private(set) var decision: PermissionDecision?
  public private(set) var remembered = false
  /// Answered by Dew with nobody looking (`dismissUnseen`): a dismissal that doesn't count toward the site's block.
  public private(set) var dismissedUnseen = false
  public var onClose: (@MainActor () -> Void)?
  init(origin: URL?, kinds: Set<PermissionKind>) { self.origin = origin; self.kinds = kinds }
  /// A request no page made (UI scenarios, tests).
  public static func make(origin: URL?, kinds: Set<PermissionKind>) -> MockPermissionRequest { .init(origin: origin, kinds: kinds) }
  public func dismissUnseen() {
    guard decision == nil else { return }
    dismissedUnseen = true
    respond(.dismiss, remember: false)
  }
  public func respond(_ decision: PermissionDecision, remember: Bool) {
    guard self.decision == nil else { return }
    self.decision = decision; remembered = remember
  }
}

@MainActor
public final class MockMediaCaptureRequest: MediaCaptureRequest {
  public let origin: URL?
  public let kinds: Set<MediaCaptureKind>
  public let site: URL?
  /// What a test says macOS keeps from the app (`MediaCaptureRequest.macOSTurnedOff`).
  public var macOSTurnedOff: Set<MediaCaptureKind> = []
  /// What a test says the engine can grant once (`MediaCaptureRequest.canAllowOnce`).
  public var canAllowOnce = false
  /// What a test says the page asked a screen share picker for (`MediaCaptureRequest.screenShare`).
  public var screenShare: ScreenShareOptions?
  public private(set) var allowed: Set<MediaCaptureKind>?
  public private(set) var remembered = false
  /// The source picked (`share(_:sound:)`) and whether with sound.
  public private(set) var shared: (source: ScreenShareSource, sound: Bool)?
  public init(origin: URL?, kinds: Set<MediaCaptureKind>, site: URL? = nil) { self.origin = origin; self.kinds = kinds; self.site = site }
  public func respond(allowed: Set<MediaCaptureKind>, remember: Bool) {
    guard self.allowed == nil else { return }
    self.allowed = allowed; remembered = remember
  }
  @discardableResult
  public func share(_ source: ScreenShareSource, sound: Bool) -> Bool {
    guard allowed == nil else { return false }
    shared = (source, sound)
    allowed = sound ? kinds : kinds.subtracting([.screenAudio])
    return true
  }
}

@MainActor
public final class MockDownloadItem: DownloadItem {
  public let id: Int
  public let url: URL?
  public let suggestedFilename: String
  public var destination: URL?
  public private(set) var receivedBytes: Int64 = 0
  public let totalBytes: Int64
  public private(set) var state: DownloadState = .inProgress
  public var mimeType: String { suggestedFilename.hasSuffix(".pdf") ? "application/pdf" : "application/octet-stream" }
  public let originatingBrowser: BrowserID?
  public private(set) var danger: DownloadDanger = .none
  var flagged: DownloadDanger = .none
  private var task: Task<Void, Never>?
  private var onUpdate: (@MainActor () -> Void)?

  init(id: Int, filename: String, totalBytes: Int64, originatingBrowser: BrowserID?) {
    self.id = id
    self.suggestedFilename = filename
    self.totalBytes = totalBytes
    self.url = URL(string: "https://downloads.example.com/\(filename)")
    self.originatingBrowser = originatingBrowser
  }

  func run(duration: Duration, fails: Bool, onUpdate: @escaping @MainActor () -> Void) {
    self.onUpdate = onUpdate
    task = Task { @MainActor [weak self] in
      for step in 1...10 {
        do { try await Task.sleep(for: duration / 10) } catch { return }
        guard let self, self.state == .inProgress else { return }
        if fails && step == 6 { self.state = .failed("NETWORK_FAILED"); onUpdate(); return }
        self.receivedBytes = self.totalBytes * Int64(step) / 10
        if step == 10 {
          if self.flagged != .none { self.danger = self.flagged } else { self.state = .completed }
        }
        onUpdate()
      }
    }
  }

  public func cancel() { task?.cancel(); danger = .none; state = .cancelled; onUpdate?() }
  @discardableResult public func keepDangerous() -> Bool {
    guard danger != .none, state == .inProgress else { return false }
    danger = .none
    state = .completed
    onUpdate?()
    return true
  }
  public func pause() { if state == .inProgress { state = .paused; onUpdate?() } }
  public func resume() { if state == .paused { state = .inProgress; onUpdate?() } }
}

@MainActor
public final class MockExtensionsController: ExtensionsController {
  public var installed: [ExtensionInfo]
  public var isInstalledListCurrent = true
  public var onChange: (@MainActor () -> Void)?
  public var onInstallRequest: (@MainActor (any ExtensionInstallRequest) -> Void)?
  public var onExtensionPrompt: (@MainActor (any ExtensionPromptRequest) -> Void)?
  public private(set) var openedActions: [String] = []
  public var isolatedProfileExtensions: (@MainActor (String) -> Set<String>)?
  /// What the hidden extensions page answers a script (`evaluateInManagementPage`; nil: it throws, as an engine without
  /// one), and the scripts it was given.
  public var managementPageAnswer: String?
  public private(set) var managementPageScripts: [String] = []
  public func evaluateInManagementPage(_ script: String) async throws -> String? {
    managementPageScripts.append(script)
    guard let managementPageAnswer else { throw DeveloperDiagnosticsUnavailable() }
    return managementPageAnswer
  }
  /// Number of `isolatedProfileExtensionsDidChange()` calls (tests).
  public private(set) var isolatedProfileExtensionsChangeCount = 0
  public func isolatedProfileExtensionsDidChange() { isolatedProfileExtensionsChangeCount += 1 }

  public init(sample: Bool = true) {
    installed = sample ? [
      ExtensionInfo(id: "aeblfdkhhhdcdjpifhhbdiojplfjncoa", name: "1Password – Password Manager", version: "8.10.40",
                    description: "The best way to experience 1Password in your browser.", isEnabled: true,
                    iconPNG: MockExtensionsController.icon(hue: 0.6), hasPopup: true, optionsURL: nil, homepageURL: nil,
                    isUnpacked: false, permissions: ["storage", "tabs"]),
      ExtensionInfo(id: "ddkjiahejlhfcafbddmgiahcphecmpfh", name: "uBlock Origin Lite", version: "2025.1",
                    description: "An efficient content blocker.", isEnabled: true, iconPNG: MockExtensionsController.icon(hue: 0.0),
                    hasPopup: true, optionsURL: nil, homepageURL: nil, isUnpacked: false, permissions: ["declarativeNetRequest"]),
      ExtensionInfo(id: "mock.unpacked.example", name: "Grammar Helper", version: "0.1", description: "Unpacked test extension.",
                    isEnabled: false, iconPNG: MockExtensionsController.icon(hue: 0.33), hasPopup: false, optionsURL: nil,
                    homepageURL: nil, isUnpacked: true, permissions: [])
    ] : []
  }

  public static func icon(hue: Double) -> Data? {
    let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
      NSColor(calibratedHue: hue, saturation: 0.7, brightness: 0.85, alpha: 1).setFill()
      NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2)).fill()
      return true
    }
    guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
    return rep.representation(using: .png, properties: [:])
  }

  public func refresh() async {}
  public func setEnabled(_ id: String, enabled: Bool) async throws {
    guard let i = installed.firstIndex(where: { $0.id == id }) else { return }
    // As Chrome: an extension waiting for its new permissions stays off until they're accepted.
    if enabled, installed[i].needsPermissionApproval { throw MockExtensionError.needsPermissionApproval }
    installed[i].isEnabled = enabled
    onChange?()
  }
  public enum MockExtensionError: Error { case needsPermissionApproval, versionChanged }
  /// Ids whose new permissions were accepted (tests).
  public private(set) var acceptedPermissions: [String] = []
  /// As the engine: refused when `version` (the prompt's) isn't the installed one any more.
  public func acceptNewPermissions(_ id: String, version: String?) async throws {
    guard let i = installed.firstIndex(where: { $0.id == id }) else { return }
    if let version, version != installed[i].version { throw MockExtensionError.versionChanged }
    acceptedPermissions.append(id)
    installed[i].newPermissions = nil
    installed[i].isEnabled = true
    onChange?()
  }
  /// An extension's own icon (snapshots: a real one rather than the colored placeholder).
  public func setIconPNG(_ id: String, _ png: Data) {
    guard let i = installed.firstIndex(where: { $0.id == id }) else { return }
    installed[i].iconPNG = png
    onChange?()
  }

  /// An extension asks for something Chrome confirms (tests, snapshots); returns the request the app got.
  @discardableResult
  public func simulateExtensionPrompt(_ kind: ExtensionPromptKind, extensionID: String, lines: [String]) -> MockExtensionPrompt {
    let name = installed.first { $0.id == extensionID }?.name ?? extensionID
    let prompt = MockExtensionPrompt(kind: kind, extensionID: extensionID, extensionName: name, lines: lines)
    onExtensionPrompt?(prompt)
    return prompt
  }

  /// An update asked for more (Chrome disabled it): what the app sees for a real "permissions increase" (tests, snapshots).
  public func simulatePermissionsIncrease(_ id: String, newPermissions: [String]) {
    guard let i = installed.firstIndex(where: { $0.id == id }) else { return }
    installed[i].newPermissions = newPermissions
    installed[i].isEnabled = false
    onChange?()
  }
  /// Set to make the next uninstalls fail like Chrome refusing one (tests).
  public var uninstallError: (any Error)?
  public func uninstall(_ id: String) async throws {
    if let uninstallError { throw uninstallError }
    installed.removeAll { $0.id == id }
    onChange?()
  }
  public func loadUnpacked(at url: URL) async throws -> String {
    let id = "unpacked.\(url.lastPathComponent)"
    installed.append(ExtensionInfo(id: id, name: url.lastPathComponent, version: "1.0", description: "Unpacked", isEnabled: true,
                                   iconPNG: Self.icon(hue: 0.8), hasPopup: false, optionsURL: nil, homepageURL: nil, isUnpacked: true, permissions: []))
    onChange?()
    return id
  }
  public func actionState(_ id: String, for tab: any BrowserHandle) -> ExtensionActionState? {
    guard let ext = installed.first(where: { $0.id == id }) else { return nil }
    return ExtensionActionState(title: ext.name, iconPNG: ext.iconPNG, badgeText: "", badgeBackground: nil, hasPopup: ext.hasPopup, isEnabled: ext.isEnabled)
  }
  public func openAction(_ id: String, for tab: any BrowserHandle, presentation: ExtensionPopupPresentation) async throws -> (any BrowserHandle)? {
    openedActions.append(id)
    return nil
  }
  public var webStoreURL: URL { URL(string: "https://chromewebstore.google.com/")! }
}

@MainActor
public final class MockExtensionPrompt: ExtensionPromptRequest {
  public let kind: ExtensionPromptKind
  public let extensionID: String?
  public let extensionName: String
  public let lines: [String]
  public var onEnd: (@MainActor () -> Void)?
  /// The answer, once given.
  public private(set) var answer: Bool?
  init(kind: ExtensionPromptKind, extensionID: String?, extensionName: String, lines: [String]) {
    self.kind = kind; self.extensionID = extensionID; self.extensionName = extensionName; self.lines = lines
  }
  public func respond(allow: Bool) { if answer == nil { answer = allow } }
}
