import AppKit
import DewCore

/// `BrowserEngine` backed by Chromium (CEF 158, Chrome style, ghost-window reparenting).
@MainActor
final class CEFBrowserEngine: NSObject, BrowserEngine, DewEngineDelegate {
  let core: DewEngineCore
  weak var delegate: (any BrowserEngineDelegate)? {
    didSet {
      guard delegate != nil, !pendingUnparentedBrowsers.isEmpty else { return }
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated { self?.drainPendingUnparentedBrowsers() }
      }
    }
  }
  private var handles: [Int: CEFBrowserHandle] = [:]  // handleIdentifier -> wrapper (alive until closed)
  private var pendingUnparentedBrowsers: [(CEFBrowserHandle, OpenDisposition)] = []
  private var pageFitsWaitingForResizeEnd: Set<Int> = []
  private var resizeEndMonitor: Any?
  private var downloads: [Int: CEFDownloadItem] = [:]
  private(set) lazy var extensionsController = CEFExtensionsController(engine: self)
  var extensions: any ExtensionsController { extensionsController }

  init(core: DewEngineCore) {
    self.core = core
    super.init()
    core.delegate = self
  }

  var versionDescription: String { core.versionDescription }
  var canDiscardPages: Bool { core.canDiscardPages }
  var holdsPageFocus: Bool { core.holdsPageFocus }
  var canKeepPopupsInPage: Bool { core.canKeepPopupsInPage }
  var extensionsSeePrivatePages: Bool { core.extensionsSeePrivatePages }
  var canReadPageContent: Bool { core.canReadPageContent }

  func createBrowser(_ config: BrowserConfig) -> any BrowserHandle {
    let (kind, profileID) = Self.coreProfile(config.profile)
    let native = core.createBrowser(with: config.initialURL.map(EnginePages.engineURL), profileKind: kind, profileID: profileID,
                                hidden: config.startsHidden,
                                afterCommit: config.createsAfterCommit, deferUntilLoad: config.deferCreationUntilLoad,
                                initialSize: config.initialSize, emptySpare: config.emptySpare)
    return handle(for: native)
  }

  func endRendererProcess(_ pid: Int32, startTime: UInt64) -> Bool { DewBrowser.endRendererProcess(pid, startTime: startTime) }

  /// Wrapper for an engine browser (created lazily for popups / adopted browsers).
  func handle(for native: DewBrowser) -> CEFBrowserHandle {
    if let h = handles[native.handleIdentifier] { return h }
    let h = CEFBrowserHandle(core: native, engine: self)
    handles[native.handleIdentifier] = h
    return h
  }

  func existingHandle(for native: DewBrowser) -> CEFBrowserHandle? { handles[native.handleIdentifier] }

  func handleClosed(_ h: CEFBrowserHandle) {
    waitForPageWidthFitResizeEnd(h, waiting: false)
    handles[h.core.handleIdentifier] = nil
    pendingUnparentedBrowsers.removeAll { $0.0 === h }
  }

  private func drainPendingUnparentedBrowsers() {
    guard !core.isShutDown, let delegate, !pendingUnparentedBrowsers.isEmpty else { return }
    let pending = pendingUnparentedBrowsers
    pendingUnparentedBrowsers.removeAll()
    for (handle, disposition) in pending where !handle.core.isClosed {
      delegate.engine(self, didCreateUnparentedBrowser: handle, disposition: disposition)
    }
  }

  func waitForPageWidthFitResizeEnd(_ handle: CEFBrowserHandle, waiting: Bool) {
    let id = handle.core.handleIdentifier
    if waiting {
      pageFitsWaitingForResizeEnd.insert(id)
      observePageWidthFitResizeEnd()
    } else {
      pageFitsWaitingForResizeEnd.remove(id)
      if pageFitsWaitingForResizeEnd.isEmpty { stopObservingPageWidthFitResizeEnd() }
    }
  }

  private func observePageWidthFitResizeEnd() {
    guard resizeEndMonitor == nil else { return }
    // Pointer action: none — restart page fit's settle timer after pointer input ends.
    resizeEndMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp, .otherMouseUp]) { [weak self] event in
      // Let the sidebar and split gestures finish processing this mouse-up before restarting settle.
      DispatchQueue.main.async { self?.pageWidthFitResizeEnded() }
      return event
    }
    NotificationCenter.default.addObserver(self, selector: #selector(pageWidthFitResizeNotification(_:)),
                                           name: NSWindow.didEndLiveResizeNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(pageWidthFitResizeNotification(_:)),
                                           name: NSApplication.didBecomeActiveNotification, object: nil)
  }

  @objc private func pageWidthFitResizeNotification(_ notification: Notification) {
    pageWidthFitResizeEnded()
  }

  private func pageWidthFitResizeEnded() {
    for id in pageFitsWaitingForResizeEnd { handles[id]?.pageWidthFitResizeInputEnded() }
  }

  private func stopObservingPageWidthFitResizeEnd() {
    guard let resizeEndMonitor else { return }
    NSEvent.removeMonitor(resizeEndMonitor)
    self.resizeEndMonitor = nil
    NotificationCenter.default.removeObserver(self, name: NSWindow.didEndLiveResizeNotification, object: nil)
    NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
  }

  var nativePasskeyGateActive: Bool { DewEngineCore.nativePasskeyGateActive }

  /// "Run this page without Dew"'s visit is the page's site: the app's registrable domain (`DeveloperMode.site`).
  static func installSiteOfHost() {
    guard DewBrowser.siteOfHost == nil else { return }
    DewBrowser.siteOfHost = { host in DeveloperMode.site(of: host) }
  }

  func setUserScripts(_ scripts: [UserScript]) {
    core.setUserScripts(scripts.map { s in
      let u = DewUserScript()
      u.name = s.name
      u.source = s.source
      u.atDocumentStart = s.injectionTime == .documentStart
      u.allFrames = s.allFrames
      u.matches = s.matches
      u.matchAboutBlank = s.matchAboutBlank
      u.preludeName = s.prelude?.name
      u.preludeSource = s.prelude?.source
      return u
    })
  }

  func clearWebsiteData(profile: ProfileKind) async -> WebsiteDataClearResult {
    let (kind, id) = Self.coreProfile(profile)
    return await withCheckedContinuation { c in
      core.clearWebsiteData(forProfile: kind, profileID: id) { c.resume(returning: Self.websiteDataClearResult($0)) }
    }
  }

  func requiresSecureConnections(host: String, profile: ProfileKind) async -> Bool {
    let (kind, id) = Self.coreProfile(profile)
    return await withCheckedContinuation { c in
      core.hstsActive(forHost: host, profile: kind, profileID: id) { c.resume(returning: $0) }
    }
  }

  func clearCookies(profile: ProfileKind) async -> Bool {
    let (kind, id) = Self.coreProfile(profile)
    return await withCheckedContinuation { c in
      core.clearCookies(forProfile: kind, profileID: id) { c.resume(returning: $0) }
    }
  }

  func setCookies(_ cookies: [HTTPCookie], profile: ProfileKind) async -> Int {
    let (kind, id) = Self.coreProfile(profile)
    return await withCheckedContinuation { (c: CheckedContinuation<Int, Never>) in
      core.setCookies(cookies, profile: kind, profileID: id) { n in c.resume(returning: n) }
    }
  }

  func importCookies(_ cookies: [CookieRecord], profile: ProfileKind) async -> Int {
    let (kind, id) = Self.coreProfile(profile)
    let list = cookies.map(Self.coreCookie)
    return await withCheckedContinuation { (c: CheckedContinuation<Int, Never>) in
      core.importCookies(list, profile: kind, profileID: id) { n in c.resume(returning: n) }
    }
  }

  func allCookies(profile: ProfileKind) async -> [CookieRecord] {
    let (kind, id) = Self.coreProfile(profile)
    let list = await withCheckedContinuation { (c: CheckedContinuation<[DewCookie], Never>) in
      core.allCookies(forProfile: kind, profileID: id) { c.resume(returning: $0) }
    }
    return list.map(Self.cookieRecord)
  }

  func websiteDataInventory(profile: ProfileKind) async -> WebsiteDataInventory {
    let (kind, id) = Self.coreProfile(profile)
    let json: String? = await withCheckedContinuation { c in
      core.websiteData(profile: kind, profileID: id) { c.resume(returning: $0) }
    }
    guard let json, let sites = try? JSONDecoder().decode([String: [String]].self, from: Data(json.utf8)) else {
      return WebsiteDataInventory(records: WebsiteDataCatalog.records(from: await allCookies(profile: profile)))
    }
    return WebsiteDataInventory(records: sites.keys.sorted().map { WebsiteDataRecord(domain: $0, kinds: sites[$0] ?? []) },
                                includesSiteStorage: true)
  }

  @discardableResult
  func deleteWebsiteData(sites: [String], profile: ProfileKind) async -> WebsiteDataClearResult {
    let (kind, id) = Self.coreProfile(profile)
    return await withCheckedContinuation { c in
      core.deleteWebsiteData(forSites: sites, profile: kind, profileID: id) { c.resume(returning: Self.websiteDataClearResult($0)) }
    }
  }

  private static func websiteDataClearResult(_ result: DewWebsiteDataClearResult) -> WebsiteDataClearResult {
    switch result {
    case .cleared: return .cleared
    case .partial: return .partial
    case .failed: return .failed
    @unknown default: return .failed
    }
  }

  func flushCookies(profile: ProfileKind) async {
    let (kind, id) = Self.coreProfile(profile)
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      core.flushCookies(forProfile: kind, profileID: id) { c.resume() }
    }
  }

  /// Model → engine (docs/cookies.md "Mapping"). Partition keys can't be passed to CEF (callers drop partitioned
  /// cookies first, `ChromiumCookieRules.prepare`).
  static func coreCookie(_ r: CookieRecord) -> DewCookie {
    let c = DewCookie()
    c.name = r.name
    c.value = r.value
    c.domain = r.domain
    c.path = r.path.isEmpty ? "/" : r.path
    c.secure = r.isSecure
    c.httpOnly = r.isHTTPOnly
    switch r.sameSite {
    case .unspecified: c.sameSite = .unspecified
    case .none: c.sameSite = .none
    case .lax: c.sameSite = .lax
    case .strict: c.sameSite = .strict
    }
    switch r.priority {
    case .low: c.priority = .low
    case .medium: c.priority = .medium
    case .high: c.priority = .high
    }
    c.expires = r.expiresDate
    c.creation = r.creationDate
    c.lastAccess = r.lastAccessDate
    c.sourceURL = ChromiumCookieRules.setURL(for: r)
    return c
  }

  /// Engine → model. CEF reports no partition key: a partitioned cookie reads as unpartitioned (docs/cookies.md).
  static func cookieRecord(_ c: DewCookie) -> CookieRecord {
    let sameSite: CookieRecord.SameSite
    switch c.sameSite {
    case .none: sameSite = .none
    case .lax: sameSite = .lax
    case .strict: sameSite = .strict
    default: sameSite = .unspecified
    }
    let priority: CookieRecord.Priority = c.priority == .low ? .low : c.priority == .high ? .high : .medium
    return CookieRecord(domain: c.domain, name: c.name, path: c.path, value: c.value, isSecure: c.secure, isHTTPOnly: c.httpOnly,
                        sameSite: sameSite, expiresDate: c.expires, creationDate: c.creation, lastAccessDate: c.lastAccess,
                        priority: priority)
  }

  func setContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind) {
    let (pk, id) = Self.coreProfile(profile)
    let (setting, v) = Self.coreContentSetting(kind, value)
    core.setContentSetting(setting, origin: origin, value: v, profile: pk, profileID: id)
  }

  func clearContentSetting(_ kind: ContentSettingKind, origin: URL, ifCurrently value: ContentSettingValue, profile: ProfileKind) {
    let (pk, id) = Self.coreProfile(profile)
    let (setting, v) = Self.coreContentSetting(kind, value)
    core.clear(setting, origin: origin, ifCurrently: v, profile: pk, profileID: id)
  }

  func reconcileContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind) {
    let (pk, id) = Self.coreProfile(profile)
    let (setting, v) = Self.coreContentSetting(kind, value)
    core.reconcileContentSetting(setting, origin: origin, value: v, profile: pk, profileID: id)
  }

  func contentSettingIsAllowedOnce(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> Bool {
    guard kind == .camera || kind == .microphone else { return false }
    let (pk, id) = Self.coreProfile(profile)
    let (setting, _) = Self.coreContentSetting(kind, .default)
    return core.contentSettingIsAllowedOnce(setting, origin: origin, profile: pk, profileID: id)
  }

  func contentSetting(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> ContentSettingValue {
    let (pk, id) = Self.coreProfile(profile)
    let (setting, _) = Self.coreContentSetting(kind, .default)
    switch core.contentSetting(setting, origin: origin, profile: pk, profileID: id) {
    case .allow: return .allow
    case .block: return .block
    case .ask: return .ask
    default: return .default
    }
  }

  func setDefaultContentSetting(_ kind: ContentSettingKind, value: ContentSettingValue) {
    let (setting, v) = Self.coreContentSetting(kind, value)
    core.setDefaultContentSetting(setting, value: v)
  }

  static func coreContentSetting(_ kind: ContentSettingKind, _ value: ContentSettingValue) -> (DewContentSetting, DewContentSettingValue) {
    let setting: DewContentSetting
    switch kind {
    case .camera: setting = .camera
    case .microphone: setting = .microphone
    case .geolocation: setting = .geolocation
    case .notifications: setting = .notifications
    case .autoplay: setting = .autoplay
    case .popups: setting = .popups
    case .ads: setting = .ads
    case .javascript: setting = .javaScript
    case .clipboard: setting = .clipboard
    case .screenCapture: setting = .screenCapture
    case .signInPrompts: setting = .signInPrompts
    }
    let v: DewContentSettingValue
    switch value {
    case .default: v = .default
    case .allow: v = .allow
    case .block: v = .block
    // Auto-Play's "Silent only" (patch 0073); an engine without it keeps no ASK for autoplay, so it blocks, as before.
    case .ask: v = kind == .autoplay && !DewEngineCore.autoplaySitePolicySupported ? .block : .ask
    }
    return (setting, v)
  }

  func setThirdPartyCookiesAllowed(_ allowed: Bool) { core.setThirdPartyCookiesAllowed(allowed) }

  var supportsThirdPartyCookiesPerSite: Bool { core.supportsThirdPartyCookiesPerSite }

  var supportsWorkerUserAgents: Bool { DewEngineCore.workerUserAgentsSupported }

  /// Patch 0076's page switch, on with its worker table; `DEW_SITE_USER_AGENT_CDP=1` keeps the DevTools path (a measured comparison).
  var decidesSiteUserAgents: Bool {
    DewEngineCore.workerUserAgentsSupported && DewEngineCore.siteUserAgentNavigationsSupported
      && ProcessInfo.processInfo.environment["DEW_SITE_USER_AGENT_CDP"] != "1"
  }

  func setWorkerUserAgents(_ table: WorkerUserAgentTable, offTheRecord: Bool) {
    DewEngineCore.setWorkerUserAgentsJSON(table.json, offTheRecord: offTheRecord)
    // The table decides pages' navigations too once it's there (patch 0076).
    if decidesSiteUserAgents { DewEngineCore.setSiteUserAgentNavigations(true) }
  }

  var supportsSignInPrompts: Bool { core.fedcmEnabled }

  var keepsDevToolsInOwnWindow: Bool { DewEngineCore.devToolsInOwnWindowSupported }

  @discardableResult
  func setThirdPartyCookies(_ allowed: Bool, onSite site: URL, profile: ProfileKind) -> Bool {
    let (pk, id) = Self.coreProfile(profile)
    return core.setThirdPartyCookies(allowed, onSite: site, profile: pk, profileID: id)
  }

  func areThirdPartyCookiesAllowed(onSite site: URL, profile: ProfileKind) -> Bool {
    let (pk, id) = Self.coreProfile(profile)
    return core.thirdPartyCookiesAllowed(onSite: site, profile: pk, profileID: id)
  }

  func whenProfileReady(_ profile: ProfileKind, run block: @escaping @MainActor () -> Void) {
    let (pk, id) = Self.coreProfile(profile)
    core.whenProfileReady(pk, profileID: id) { MainActor.assumeIsolated { block() } }
  }

  func mediaOrigins(profile: ProfileKind) -> [URL] {
    let (pk, id) = Self.coreProfile(profile)
    return core.mediaOriginURLs(for: pk, profileID: id)
  }

  func thirdPartyCookieSites(profile: ProfileKind) -> [String] {
    let (pk, id) = Self.coreProfile(profile)
    return core.thirdPartyCookieSites(for: pk, profileID: id)
  }

  func storageAccessGrants(onSite site: URL, profile: ProfileKind) -> [StorageAccessGrant] {
    let (pk, id) = Self.coreProfile(profile)
    return core.storageAccessGrants(onSite: site, profile: pk, profileID: id).map { StorageAccessGrant(site: $0.site, expires: $0.expires) }
  }

  @discardableResult
  func revokeStorageAccess(for embeddedSite: String, onSite site: URL, profile: ProfileKind) -> Bool {
    let (pk, id) = Self.coreProfile(profile)
    return core.revokeStorageAccess(forSite: embeddedSite, onSite: site, profile: pk, profileID: id)
  }

  func setColorScheme(_ scheme: BrowserColorScheme) {
    switch scheme {
    case .system: core.setColorScheme(.system)
    case .light: core.setColorScheme(.light)
    case .dark: core.setColorScheme(.dark)
    }
  }

  func setPictureInPictureCorners(radius: CGFloat, continuous: Bool) {
    DewEngineCore.setPictureInPictureCornerRadius(radius, continuous: continuous)
  }

  @discardableResult
  func setPictureInPictureCloseHandler(_ handler: PictureInPictureCloseHandler?) -> Bool {
    guard let handler else { return DewEngineCore.setPictureInPictureCloseHandler(nil) }
    // Chromium asks on the UI thread, which is the main thread.
    return DewEngineCore.setPictureInPictureCloseHandler { pause, close in
      MainActor.assumeIsolated { handler(pause) { close() } }
    }
  }

  func setProtectedPlaybackWatch(_ on: Bool) { core.protectedPlaybackWatch = on }

  func setPageWindowMovesHeld(_ held: Bool, in window: NSWindow) {
    DewBrowser.setGhostMovesHeld(held, for: window)
  }

  func setPageWindowsOff(_ off: Bool, of window: NSWindow) {
    DewBrowser.setGhostsOff(off, for: window)
  }

  func deleteProfileData(_ profile: ProfileKind) async {
    let (kind, id) = Self.coreProfile(profile)
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      core.deleteProfileData(kind, profileID: id) { c.resume() }
    }
  }

  func closeAccountProfiles() async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      core.closeAccountProfile { c.resume() }
    }
    downloads = [:]
  }

  func openProfiles(ofAccount account: String) {
    core.openAccountProfile(account)
    extensionsController.profilesDidSwitch()
  }

  func shutdown() async {
    stopObservingPageWidthFitResizeEnd()
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      core.shutdown { c.resume() }
    }
  }

  /// Synchronous shutdown for `applicationWillTerminate` (pumps Chromium until browsers are closed).
  func shutdownNow() {
    stopObservingPageWidthFitResizeEnd()
    core.shutdown()
  }

  func startMessagePump() { core.startMessagePump() }
  func pumpLaunchWork() { core.pumpLaunchWork() }
  func pumpLaunchWork(budgetMs: Double) { core.pumpLaunchWork(withBudgetMs: budgetMs) }
  @discardableResult func pumpUntilAccountProfileReady(budgetMs: Double) -> Bool {
    core.pumpUntilAccountProfileReady(withBudgetMs: budgetMs)
  }

  /// A private page's id goes to the engine as "<parent>/<id>" when its parent is an isolated profile (the engine's
  /// `dew::OffTheRecordParentID`), so every engine call keeps taking one profile id.
  static func coreProfile(_ p: ProfileKind) -> (DewProfileKind, String?) {
    switch p {
    case .shared: return (.shared, nil)
    case .isolated(let id): return (.isolated, id)
    case .incognito(let id, let parent): return (.incognito, parent.map { "\($0)/\(id)" } ?? id)
    }
  }

  static func profileKind(_ kind: DewProfileKind, _ id: String?) -> ProfileKind {
    switch kind {
    case .isolated: return .isolated(id: id ?? "default")
    case .incognito:
      let id = id ?? "default"
      guard let slash = id.firstIndex(of: "/") else { return .incognito(id: id) }
      return .incognito(id: String(id[id.index(after: slash)...]), parent: String(id[..<slash]))
    default: return .shared
    }
  }

  // MARK: DewEngineDelegate

  func engine(_ engine: DewEngineCore, destinationForSuggestedFilename filename: String, mimeType: String) -> URL? {
    delegate?.engine(self, destinationFor: filename, mimeType: mimeType)
  }

  func engine(_ engine: DewEngineCore, chooseDestinationForSuggestedFilename filename: String, mimeType: String,
              completion: @escaping (URL?) -> Void) -> Bool {
    delegate?.engine(self, chooseDestinationFor: filename, mimeType: mimeType) { completion($0) } ?? false
  }

  func engine(_ engine: DewEngineCore, refusesDownloadFromBrowser browserIdentifier: Int) -> Bool {
    delegate?.engine(self, refusesDownloadFrom: BrowserID(browserIdentifier)) ?? false
  }

  func engine(_ engine: DewEngineCore, didStart download: DewDownload) {
    // One item per download, whichever call comes first: its Finder bar has one owner.
    let item = downloads[download.identifier] ?? CEFDownloadItem(core: download)
    downloads[download.identifier] = item
    item.refreshFinder()
    delegate?.engine(self, didStartDownload: item)
  }

  func engine(_ engine: DewEngineCore, downloadDidUpdate download: DewDownload) {
    let item = downloads[download.identifier] ?? CEFDownloadItem(core: download)
    item.refreshFinder()
    delegate?.engine(self, downloadDidUpdate: item)
    switch download.state {
    case .completed, .cancelled, .failed: downloads[download.identifier] = nil
    default: downloads[download.identifier] = item
    }
  }

  func engine(_ engine: DewEngineCore, didCreateUnparentedBrowser browser: DewBrowser, disposition: DewDisposition) {
    let h = handle(for: browser)
    let mapped = CEFBrowserHandle.disposition(disposition)
    if let delegate {
      delegate.engine(self, didCreateUnparentedBrowser: h, disposition: mapped)
    } else if !pendingUnparentedBrowsers.contains(where: { $0.0 === h }) {
      pendingUnparentedBrowsers.append((h, mapped))
    }
  }

  func engineExtensionsDidChange(_ engine: DewEngineCore) {
    extensionsController.coreDidChange()
  }

  func engine(_ engine: DewEngineCore, passwordSavingControllersDidChange extensionIDs: Set<String>) {
    extensionsController.passwordSavingControllersDidChange(extensionIDs)
  }

  func engine(_ engine: DewEngineCore, isolatedProfileDidLoad profileID: String) {
    extensionsController.isolatedProfileDidLoad(profileID)
  }

  func engine(_ engine: DewEngineCore, isolatedProfileExtensionsChangedByPage profileID: String) {
    extensionsController.isolatedProfileChangedByPage(profileID)
  }

  func engine(_ engine: DewEngineCore, extensionActionDidChange extensionID: String, browser browserIdentifier: Int) {
    extensionsController.actionDidChange(extensionID, browser: browserIdentifier)
  }

  func engine(_ engine: DewEngineCore, extensionInstallRequest request: DewExtensionInstallRequest) {
    extensionsController.deliverInstallRequest(request)
  }

  func engine(_ engine: DewEngineCore, extensionPrompt prompt: DewExtensionPrompt) {
    extensionsController.deliverExtensionPrompt(prompt)
  }

  func engine(_ engine: DewEngineCore, extensionDebuggerAttached session: DewExtensionDebuggerSession) -> Bool {
    extensionsController.debuggerAttached(session)
  }

  func engine(_ engine: DewEngineCore, extensionDebuggerDetached sessionID: Int) {
    extensionsController.debuggerDetached(sessionID)
  }

  @objc(engine:extensionPopupRequest:forTab:open:)
  func engine(_ engine: DewEngineCore, extensionPopupRequest identifier: String, forTab tab: DewBrowser,
              open: @escaping (@escaping (DewBrowser?, String?) -> Void) -> Void) -> Bool {
    extensionsController.deliverPopupRequest(identifier, tab: tab, open: open)
  }

  func engine(_ engine: DewEngineCore, extensionSidePanelRequest request: Int, extension identifier: String, forTab tab: DewBrowser,
              scope: Int) {
    extensionsController.deliverSidePanelRequest(request, extensionID: identifier, tab: tab, scope: scope)
  }

  func engine(_ engine: DewEngineCore, extensionSidePanelOptionsDidChange identifier: String, forTab tab: DewBrowser?) {
    extensionsController.deliverSidePanelOptionsChange(identifier, tab: tab)
  }
}

// Dew's own passkey store (Chromium patch 0067): Chromium's calls go to the app's `PasskeyStoreHost`.
extension CEFBrowserEngine: PasskeyStoreEngine {
  var passkeyStoreAvailable: Bool { DewPasskeyStore.isSupported }

  func installPasskeyStore(_ store: (any PasskeyStoreHost)?) {
    guard DewPasskeyStore.isSupported else { return }
    guard let store else {
      DewPasskeyStore.setRequestHandler(nil, cancel: nil, available: nil)
      return
    }
    let calls = PasskeyStoreCalls(store: store)
    // The engine calls these on the main thread (Chromium's UI thread).
    DewPasskeyStore.setRequestHandler({ token, kind, json in
      MainActor.assumeIsolated { calls.start(token: token, kind: kind, json: json) }
    }, cancel: { token in
      MainActor.assumeIsolated { calls.cancel(token: token) }
    }, available: {
      MainActor.assumeIsolated { calls.store?.canVerifyPerson ?? false }
    })
  }
}

/// Chromium's open calls into the store: each answered once, unless Chromium canceled it first.
@MainActor
private final class PasskeyStoreCalls {
  weak var store: (any PasskeyStoreHost)?
  private var running: [Int: Task<Void, Never>] = [:]

  init(store: any PasskeyStoreHost) { self.store = store }

  func start(token: Int, kind: String, json: Data) {
    guard let store else { DewPasskeyStore.answer(token, json: Data(#"{"status":"error"}"#.utf8)); return }
    running[token] = Task { @MainActor [weak self] in
      let answer = await store.handle(kind: kind, json: json)
      guard let self, self.running.removeValue(forKey: token) != nil, !Task.isCancelled else { return }
      DewPasskeyStore.answer(token, json: answer)
    }
  }

  func cancel(token: Int) { running.removeValue(forKey: token)?.cancel() }
}
