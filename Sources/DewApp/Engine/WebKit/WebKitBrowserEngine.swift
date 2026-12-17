import AppKit
import CryptoKit
import DewCore
import WebKit

/// Dew's WebKit engine: system `WKWebView` pages for WebKit routing
/// (FairPlay). Made by `RoutingEngine` on the first WebKit page, never at launch. Each profile has its own store:
/// `WKWebsiteDataStore(forIdentifier:)` with an id fixed per account and profile (shared, a workspace's isolated one),
/// a private page's context `.nonPersistent()`, shared with the pages it opens and emptied when its last page closes.
/// Site prompts
/// (location, camera, microphone, screen sharing) answer from Chromium's site settings and keep their answers there
/// (`siteDecisions`), so both engines' pages share them; a private page's are kept here.
/// A site's notifications (`WebKitNotifications`) answer from and keep to the same site settings (`siteDecisions`).
@MainActor
final class WebKitBrowserEngine: BrowserEngine {
  weak var delegate: (any BrowserEngineDelegate)?
  let extensions: any ExtensionsController = {
    if #available(macOS 15.4, *) { return SessionExtensions() }
    return WebKitNoExtensions()
  }()
  var versionDescription: String { "WebKit (system, Safari \(SafariShapedUserAgent.installedSafariVersion() ?? "?"))" }

  /// The open account's folder name: its stores are its own (`openProfiles(ofAccount:)`).
  private var account: String?
  /// Dew's website data folder: WebKit keeps its stores in the app's own library, so a test run's or a dev copy's data
  /// folder keys its stores apart from the person's.
  private let dataRoot: String
  private var colorScheme: BrowserColorScheme = .system
  /// The Mac's Light / Dark (the app's appearance, which Dew never sets): pages following it are updated when it changes.
  private var macAppearanceObservation: NSKeyValueObservation?
  private var pages: [WeakPage] = []
  private var privateStores: [String: WKWebsiteDataStore] = [:]
  /// The persistent profiles' stores of the open account, made once each: pages and the cookie port share one.
  private var stores: [UUID: WKWebsiteDataStore] = [:]
  /// Each persistent store's profile (a service worker's notification names its store).
  private var storeProfiles: [UUID: ProfileKind] = [:]
  private var nextID = 0
  /// `applicationNameForUserAgent` of every page; nil: the stock user agent. Set when a page is made, so its
  /// redirects and popups keep it. Its WebKit token is WebKit's frozen one until the first page's own user agent was
  /// read (`observeWebKitToken`): a WebKit that sends another token gets it on its later pages.
  private(set) lazy var applicationName: String? = SafariShapedUserAgent.applicationName(safariVersion: safariVersion)
  private lazy var safariVersion = SafariShapedUserAgent.installedSafariVersion()
  private var tokenObserved = false

  /// Reads the stock WebKit token from a page's own user agent, once per run.
  func observeWebKitToken(_ webView: WKWebView) {
    guard !tokenObserved else { return }
    tokenObserved = true
    webView.evaluateJavaScript("navigator.userAgent") { [weak self] result, _ in
      MainActor.assumeIsolated {
        guard let self, let ua = result as? String, let token = SafariShapedUserAgent.webKitToken(inUserAgent: ua),
              token != SafariShapedUserAgent.frozenWebKitToken else { return }
        self.applicationName = SafariShapedUserAgent.applicationName(safariVersion: self.safariVersion, webKitToken: token)
      }
    }
  }

  private struct WeakPage { weak var page: WebKitBrowserHandle? }

  /// The site prompts' answers and Website settings (Chromium's, `settings`; private pages' here).
  let siteDecisions: WebKitSiteDecisions

  /// `settings`: the engine whose site settings a WebKit page's prompts share (Chromium, `RoutingEngine.primary`).
  init(account: String?, dataRoot: URL, settings: (any BrowserEngine)? = nil, mayAskMacOSForNotifications: Bool = false) {
    self.account = account
    self.dataRoot = dataRoot.standardizedFileURL.path
    siteDecisions = WebKitSiteDecisions(shared: settings)
    let notifications = WebKitNotifications.shared
    notifications.engine = self
    notifications.setting = { [weak self] origin, profile in
      self?.siteDecisions.value(.notifications, origin: origin, profile: profile) ?? .default
    }
    notifications.keep = { [weak self] origin, value, profile in
      self?.siteDecisions.set(.notifications, origin: origin, value: value, profile: profile)
    }
    notifications.poster.mayAskMacOS = mayAskMacOSForNotifications
    startExtensions()
    macAppearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
      Task { @MainActor [weak self] in
        guard let self, self.colorScheme == .system else { return }
        for page in self.livePages { page.applyColorScheme(.system) }
      }
    }
  }

  /// Automation: WebKit's own fake camera and microphone (a test Mac has none), as Chromium's fake devices.
  static var usesMockCaptureDevices = false

  var livePages: [WebKitBrowserHandle] {
    pages = pages.filter { $0.page != nil }
    return pages.compactMap(\.page)
  }

  // MARK: Stores

  /// The store's fixed id for a persistent profile of the open account.
  func storeIdentifier(for profile: ProfileKind) -> UUID? { Self.storeIdentifier(dataRoot: dataRoot, account: account, profile: profile) }

  static func storeIdentifier(dataRoot: String, account: String?, profile: ProfileKind) -> UUID? {
    let key: String
    switch profile {
    case .shared: key = "shared"
    case .isolated(let id): key = "isolated:" + id
    case .incognito: return nil
    }
    var bytes = Array(SHA256.hash(data: Data("dew-webkit-store|\(dataRoot)|\(account ?? "")|\(key)".utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0F) | 0x50  // a name-based UUID (version 5's bits)
    bytes[8] = (bytes[8] & 0x3F) | 0x80
    return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10],
                       bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
  }

  func store(for profile: ProfileKind) -> WKWebsiteDataStore {
    if case .incognito(let id, _) = profile {
      if let store = privateStores[id] { return store }
      let store = WKWebsiteDataStore.nonPersistent()
      privateStores[id] = store
      return store
    }
    let id = storeIdentifier(for: profile)!
    if let store = stores[id] { return store }
    let store = WKWebsiteDataStore(forIdentifier: id)
    stores[id] = store
    storeProfiles[id] = profile
    return store
  }

  /// A store that exists now, never one made for asking: an incognito context without pages has none.
  private func existingStore(for profile: ProfileKind) -> WKWebsiteDataStore? {
    if case .incognito(let id, _) = profile { return privateStores[id] }
    return store(for: profile)
  }

  // MARK: Pages

  /// Each profile's process pool (a popup's configuration is its opener's copy, so it keeps its opener's). WebKit keeps
  /// its notification permission map per pool (`WebKitNotifications`), so profiles never share one: a private page never
  /// hears the person's answers, and one profile's never hides another's. A persistent profile's pool is kept for the
  /// run (macOS 15 gives each new configuration a pool of its own, and a notification manager whose pool went crashed
  /// WebKit); a private context's goes with its store, and no provider is ever installed on it.
  private var pools: [String: WKProcessPool] = [:]

  func processPool(for profile: ProfileKind) -> WKProcessPool {
    let key = WebKitNotifications.profileKey(profile)
    if let pool = pools[key] { return pool }
    let pool = WKProcessPool()
    pools[key] = pool
    return pool
  }

  func createBrowser(_ config: BrowserConfig) -> any BrowserHandle {
    let configuration = WKWebViewConfiguration()
    configuration.processPool = processPool(for: config.profile)
    configuration.websiteDataStore = store(for: config.profile)
    if #available(macOS 15.4, *), case .shared = config.profile {
      configuration.webExtensionController = (extensions as? SessionExtensions)?.controller
    }
    return makePage(configuration: configuration, config: config)
  }

  /// A page with `configuration` (a popup's is WebKit's own, which keeps `window.opener`).
  func makePage(configuration: WKWebViewConfiguration, config: BrowserConfig, opener: WebKitBrowserHandle? = nil) -> WebKitBrowserHandle {
    nextID += 1
    // A popup's configuration is its opener's copy, with the opener's content controller: the page's own scripts and
    // message handlers go on a controller of its own (adding a handler name twice throws).
    if opener != nil { configuration.userContentController = WKUserContentController() }
    configuration.applicationNameForUserAgent = applicationName
    configuration.mediaTypesRequiringUserActionForPlayback = []
    configuration.preferences.isElementFullscreenEnabled = true
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
    configuration.allowsAirPlayForMediaPlayback = true
    // Picture in Picture (Dew's toggle and the page's own): off by default for an app's WebKit (private; Dew turns it on).
    Self.setPrivatePreference("allowsPictureInPictureMediaPlayback", true, in: configuration.preferences)
    if Self.usesMockCaptureDevices { Self.setPrivatePreference("mockCaptureDevicesEnabled", true, in: configuration.preferences) }
    // Delete with no field focused goes Back in WebKit (its default; Chromium dropped it in 2016): a Delete on a player
    // left the video. Off, as on Dew's Chromium pages.
    Self.setPrivatePreference("backspaceKeyNavigationEnabled", false, in: configuration.preferences)
    WebKitNotifications.shared.prepare(configuration, profile: config.profile)
    let page = WebKitBrowserHandle(id: BrowserID(Self.idBase + nextID), profile: config.profile, configuration: configuration,
                                   engine: self)
    page.applyColorScheme(colorScheme)
    if let url = config.initialURL { page.load(url) }
    pages.append(WeakPage(page: page))
    return page
  }

  /// A private `WKPreferences` setting (`_set<Key>:`, found by key-value coding), only where this macOS's WebKit has it:
  /// a key it doesn't know would throw.
  static func setPrivatePreference(_ key: String, _ value: Bool, in preferences: WKPreferences) {
    let setter = "_set" + key.prefix(1).uppercased() + key.dropFirst() + ":"
    guard preferences.responds(to: NSSelectorFromString(setter)) else { return }
    preferences.setValue(value, forKey: key)
  }

  /// The persistent profile of a store this run made (a service worker's notification).
  func profile(forStoreIdentifier id: UUID) -> ProfileKind? { storeProfiles[id] }

  /// A service worker's `clients.openWindow(url)` (its notification's click): a new page in the profile, adopted as a
  /// tab as an extension's would be.
  func openPageForServiceWorker(_ url: URL, profile: ProfileKind) -> WKWebView? {
    let page = createBrowser(BrowserConfig(initialURL: url, profile: profile)) as! WebKitBrowserHandle
    delegate?.engine(self, didCreateUnparentedBrowser: page, disposition: .newForegroundTab)
    return page.webView
  }

  /// WebKit pages' ids sit far above Chromium's (`BrowserID`), so the two never meet in Dew's tables. Downloads' too
  /// (`DownloadItem.id`, Chromium's count from 1).
  static let idBase = 1_000_000_000

  // MARK: Downloads

  /// Downloads under way, held until they end (a page's `WKDownload` outlives the page).
  private var downloads: [Int: WebKitDownload] = [:]
  private var nextDownloadID = 0
  /// Names given to downloads under way: free on disk until WebKit writes, so not given twice meanwhile.
  private var reservedPaths: Set<String> = []

  /// A `WKDownload` a page started (a navigation or response that saves, its context menu's Download items).
  /// `startedByPage`: false for one the person started from Dew (the context menu), which Chrome's limit on a page's own
  /// downloads doesn't count (`WebKitBrowserHandle.mayStartDownload`).
  func adopt(_ download: WKDownload, from page: WebKitBrowserHandle?, startedByPage: Bool = true) {
    nextDownloadID += 1
    let item = WebKitDownload(id: Self.idBase + nextDownloadID, download: download, page: page, startedByPage: startedByPage, engine: self)
    downloads[item.id] = item
  }

  /// Data WebKit hands over to save (the PDF viewer's save button).
  func save(_ data: Data, suggestedFilename: String, mimeType: String, url: URL?, from page: WebKitBrowserHandle?) {
    nextDownloadID += 1
    let item = WebKitDownload(id: Self.idBase + nextDownloadID, data: data, suggestedFilename: suggestedFilename, mimeType: mimeType,
                              url: url, page: page, engine: self)
    downloads[item.id] = item
  }

  func downloadEnded(_ item: WebKitDownload) { downloads[item.id] = nil }

  /// Sites' kept answers to the "Download multiple files" question (Remember for this site), per profile, for this run:
  /// Chromium keeps its own, which a WebKit page can't read.
  private var automaticDownloads: [(profile: ProfileKind, host: String, allow: Bool)] = []
  func rememberedAutomaticDownloads(host: String, profile: ProfileKind) -> Bool? {
    automaticDownloads.last { $0.host == host && $0.profile.isSameJar(as: profile) }?.allow
  }
  func rememberAutomaticDownloads(_ allow: Bool, host: String, profile: ProfileKind) {
    forgetAutomaticDownloads(of: profile, host: host)
    automaticDownloads.append((profile, host, allow))
  }
  private func forgetAutomaticDownloads(of profile: ProfileKind?, host: String? = nil) {
    automaticDownloads.removeAll { kept in
      (profile.map { kept.profile.isSameJar(as: $0) } ?? true) && (host.map { kept.host == $0 } ?? true)
    }
  }

  /// A free name for `name` in `folder` (`DownloadNaming`, made if missing), held until the download ends.
  func reserveDestination(in folder: URL, name: String) -> URL {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let fm = FileManager.default
    return reserve(DownloadNaming.uniqueDestination(in: folder, name: name) { [reservedPaths] in
      reservedPaths.contains($0) || fm.fileExists(atPath: $0)
    })
  }
  @discardableResult func reserve(_ url: URL) -> URL {
    reservedPaths.insert(url.path)
    return url
  }
  func release(_ url: URL) { reservedPaths.remove(url.path) }

  /// Cancels the downloads of `profile`'s pages (its pages and store go), or all.
  private func cancelDownloads(of profile: ProfileKind? = nil) {
    for item in Array(downloads.values) where profile.map({ item.profile?.isSameJar(as: $0) ?? false }) ?? true { item.cancel() }
  }

  /// A page closed: a private context with no page left is emptied and let go (nothing of it stays in memory).
  func pageClosed(_ page: WebKitBrowserHandle) {
    pages.removeAll { $0.page == nil || $0.page === page }
    visitsChanged()
    guard case .incognito(let id, _) = page.profile,
          !livePages.contains(where: { if case .incognito(let other, _) = $0.profile { return other == id } else { return false } }),
          let store = privateStores.removeValue(forKey: id) else { return }
    forgetAutomaticDownloads(of: page.profile)
    pools[WebKitNotifications.profileKey(page.profile)] = nil
    store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
    siteDecisions.forget(page.profile)
  }

  /// A page committed a document or closed: an Allow for this visit ends for a site no page of its profile shows.
  func visitsChanged() {
    siteDecisions.endVisits(showing: livePages.map { ($0.profile, $0.promptSite) })
  }

  func setUserScripts(_ scripts: [UserScript]) {
    // Dew's page scripts are written for Chromium's main world (`window.dew`); a WebKit page runs only its own
    // (`WebKitPageScripts`).
  }

  // MARK: Data

  func clearWebsiteData(profile: ProfileKind) async -> WebsiteDataClearResult {
    guard let store = existingStore(for: profile) else { return .cleared }
    await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    return .cleared
  }

  func clearCookies(profile: ProfileKind) async -> Bool {
    guard let store = existingStore(for: profile) else { return true }
    await store.removeData(ofTypes: [WKWebsiteDataTypeCookies], modifiedSince: .distantPast)
    return true
  }

  func setCookies(_ cookies: [HTTPCookie], profile: ProfileKind) async -> Int {
    let store = store(for: profile).httpCookieStore
    for cookie in cookies { await store.setCookie(cookie) }
    return cookies.count
  }

  func importCookies(_ cookies: [CookieRecord], profile: ProfileKind) async -> Int {
    await setCookies(cookies.compactMap(\.httpCookie), profile: profile)
  }

  func allCookies(profile: ProfileKind) async -> [CookieRecord] {
    guard let store = existingStore(for: profile) else { return [] }
    return await store.httpCookieStore.allCookies().map(CookieRecord.init(httpCookie:))
  }

  func websiteDataInventory(profile: ProfileKind) async -> WebsiteDataInventory {
    guard let store = existingStore(for: profile) else { return WebsiteDataInventory() }
    let records = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
    let rows = records.compactMap { record -> WebsiteDataRecord? in
      guard let site = Self.websiteDataSite(record) else { return nil }
      let names = [
        (WKWebsiteDataTypeCookies, "Cookies"),
        (WKWebsiteDataTypeLocalStorage, "Local Storage"),
        (WKWebsiteDataTypeIndexedDBDatabases, "IndexedDB"),
        (WKWebsiteDataTypeFetchCache, "Cache Storage"),
      ]
      var kinds = names.filter { record.dataTypes.contains($0.0) }.map { $0.1 }
      if !record.dataTypes.isSubset(of: Set(names.map { $0.0 })) { kinds.append("Site storage") }
      return WebsiteDataRecord(domain: site, kinds: kinds)
    }
    return WebsiteDataInventory(records: WebsiteDataCatalog.merged(rows))
  }

  @discardableResult
  func deleteWebsiteData(sites: [String], profile: ProfileKind) async -> WebsiteDataClearResult {
    guard !sites.isEmpty else { return .failed }
    guard let store = existingStore(for: profile) else { return .cleared }
    let wanted = Set(sites.map { $0.lowercased() })
    let types = WKWebsiteDataStore.allWebsiteDataTypes()
    let records = await store.dataRecords(ofTypes: types).filter { Self.websiteDataSite($0).map(wanted.contains) ?? false }
    guard !records.isEmpty else { return .cleared }
    await store.removeData(ofTypes: types, for: records)
    return .cleared
  }

  private static func websiteDataSite(_ record: WKWebsiteDataRecord) -> String? {
    // WebKit already groups its records by site. Match that key when deleting the records.
    return SiteMatching.normalizedHost(record.displayName).flatMap(PublicSuffixList.asciiHost)
  }

  func deleteProfileData(_ profile: ProfileKind) async {
    cancelDownloads(of: profile)
    forgetAutomaticDownloads(of: profile)
    for page in livePages where page.profile.isSameJar(as: profile) { page.close(force: true) }
    if case .incognito(let id, _) = profile {
      privateStores[id]?.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
      privateStores[id] = nil
      pools[WebKitNotifications.profileKey(profile)] = nil
      return
    }
    guard let id = storeIdentifier(for: profile) else { return }
    stores[id] = nil
    // WebKit's class-level store calls crash (in the completion's hop back to the main run loop) when they are the
    // process's first WebKit call: a relaunch with no WebKit page yet that deletes a profile. An API object first sets
    // WebKit up; an in-memory store writes nothing.
    _ = WKWebsiteDataStore.nonPersistent()
    do { try await WKWebsiteDataStore.remove(forIdentifier: id) } catch {
      // Still in use (a page closing): its data goes at least.
      await WKWebsiteDataStore(forIdentifier: id).removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }
  }

  // Content settings are Chromium's, which a WebKit page's prompts read (`siteDecisions`); `RoutingEngine` sends its
  // writes here too. A private profile's are kept here (Chromium has no context for a WebKit page's); for any profile a
  // lasting write ends an Allow for this visit, as Chrome's do (a site row's "Ask me first" doesn't, patch 0033).
  func setContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind) {
    if profile.isIncognito { siteDecisions.set(kind, origin: origin, value: value, profile: profile) } else { siteDecisions.endOnce(kind, origin: origin, profile: profile) }
    if kind == .notifications { WebKitNotifications.shared.settingChanged(origin: origin, profile: profile) }
  }
  func clearContentSetting(_ kind: ContentSettingKind, origin: URL, ifCurrently value: ContentSettingValue, profile: ProfileKind) {
    if profile.isIncognito, siteDecisions.keptValue(kind, origin: origin, profile: profile) == value {
      siteDecisions.set(kind, origin: origin, value: .default, profile: profile)
    }
    if kind == .notifications { WebKitNotifications.shared.settingChanged(origin: origin, profile: profile) }
  }
  func reconcileContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind) {
    if kind == .notifications { WebKitNotifications.shared.settingChanged(origin: origin, profile: profile) }
    if value == .ask || value == .default, siteDecisions.isAllowedOnce(kind, origin: origin, profile: profile) { return }
    guard profile.isIncognito else { siteDecisions.endOnce(kind, origin: origin, profile: profile); return }
    guard siteDecisions.keptValue(kind, origin: origin, profile: profile) != value else { return }
    siteDecisions.set(kind, origin: origin, value: value, profile: profile)
  }
  func contentSetting(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> ContentSettingValue {
    profile.isIncognito ? siteDecisions.value(kind, origin: origin, profile: profile) : .default
  }
  func contentSettingIsAllowedOnce(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> Bool {
    siteDecisions.isAllowedOnce(kind, origin: origin, profile: profile)
  }
  func setDefaultContentSetting(_ kind: ContentSettingKind, value: ContentSettingValue) {
    if kind == .notifications { WebKitNotifications.shared.defaultChanged() }
  }

  func setColorScheme(_ scheme: BrowserColorScheme) {
    colorScheme = scheme
    for page in livePages { page.applyColorScheme(scheme) }
  }

  func closeAccountProfiles() async {
    cancelDownloads()
    forgetAutomaticDownloads(of: nil)
    for page in livePages { page.close(force: true) }
    if #available(macOS 15.4, *) { (extensions as? SessionExtensions)?.reset() }
    WebKitNotifications.shared.accountClosed()
    privateStores.removeAll()
    stores.removeAll()
  }

  func openProfiles(ofAccount account: String) {
    self.account = account
    startExtensions()
  }

  private func startExtensions() {
    if #available(macOS 15.4, *), let id = storeIdentifier(for: .shared) {
      let root = URL(fileURLWithPath: dataRoot).appendingPathComponent("WebExtensions").appendingPathComponent(id.uuidString)
      (extensions as? SessionExtensions)?.start(root: root, profile: id)
    }
  }

  func shutdown() async {
    for page in livePages { page.close(force: true) }
  }
}

/// Fallback for macOS versions without WKWebExtension.
@MainActor
class WebKitNoExtensions: ExtensionsController {
  struct Unsupported: Error, CustomStringConvertible { var description: String { "This extension feature is unavailable in WebKit" } }
  var installed: [ExtensionInfo] = []
  var onChange: (@MainActor () -> Void)?
  var onInstallRequest: (@MainActor (any ExtensionInstallRequest) -> Void)?
  var webStoreURL: URL { URL(string: "https://chromewebstore.google.com/")! }
  func refresh() async {}
  func setEnabled(_ id: String, enabled: Bool) async throws { throw Unsupported() }
  func acceptNewPermissions(_ id: String, version: String?) async throws { throw Unsupported() }
  func uninstall(_ id: String) async throws { throw Unsupported() }
  func loadUnpacked(at url: URL) async throws -> String { throw Unsupported() }
  func actionState(_ id: String, for tab: any BrowserHandle) -> ExtensionActionState? { nil }
  func openAction(_ id: String, for tab: any BrowserHandle, presentation: ExtensionPopupPresentation) async throws -> (any BrowserHandle)? {
    throw Unsupported()
  }
}

@available(macOS 15.4, *)
@MainActor
final class SessionExtensions: WebKitNoExtensions {
  private(set) var controller = WKWebExtensionController(configuration: .nonPersistent())
  private var contexts: [String: WKWebExtensionContext] = [:]

  private var root: URL?
  private var restoration: Task<Void, Never>?

  func start(root: URL, profile: UUID) {
    guard self.root != root else { return }
    reset()
    self.root = root
    let config = WKWebExtensionController.Configuration(identifier: profile)
    config.defaultWebsiteDataStore = WKWebsiteDataStore(forIdentifier: profile)
    controller = WKWebExtensionController(configuration: config)
    restoration = Task { [weak self] in
      let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
      for file in files where file.pathExtension == "zip" {
        guard !Task.isCancelled, let self else { return }
        let id = file.deletingPathExtension().lastPathComponent
        do {
          guard try Self.digest(file) == id else { throw Unsupported() }
          let ext = try await WKWebExtension(resourceBaseURL: file)
          guard !Task.isCancelled, self.root == root else { return }
          try register(ext, id: id, enabled: !FileManager.default.fileExists(atPath: file.appendingPathExtension("off").path))
        } catch { NSLog("Extension restore failed: %@", error.localizedDescription) }
      }
    }
  }

  nonisolated private static func digest(_ url: URL) throws -> String {
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  func reset() {
    restoration?.cancel()
    root = nil
    controller = WKWebExtensionController(configuration: .nonPersistent())
    contexts.removeAll()
    installed.removeAll()
    onChange?()
  }

  override func loadUnpacked(at url: URL) async throws -> String {
    let session = controller
    await restoration?.value
    guard let root, controller === session else { throw CancellationError() }
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let copy = root.appendingPathComponent(UUID().uuidString + ".pending.zip")
    defer { try? fm.removeItem(at: copy) }
    let id = try await Task.detached {
      if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        zip.arguments = ["-c", "-k", "--norsrc", url.path, copy.path]
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else { throw Unsupported() }
      } else {
        guard url.pathExtension.lowercased() == "zip" else { throw Unsupported() }
        try Data(contentsOf: url).write(to: copy, options: .withoutOverwriting)
      }
      return try Self.digest(copy)
    }.value
    guard controller === session else { throw CancellationError() }
    if contexts[id] != nil { return id }
    let ext = try await WKWebExtension(resourceBaseURL: copy)
    guard controller === session else { throw CancellationError() }
    let alert = NSAlert()
    alert.messageText = "Install \(ext.displayName ?? url.lastPathComponent)?"
    let sites = ext.allRequestedMatchPatterns.subtracting(ext.optionalPermissionMatchPatterns).map(\.string).sorted()
    let permissions = ext.requestedPermissions.map(\.rawValue).sorted()
    alert.informativeText = (["Only install extensions you trust. This extension can read and change data on the listed sites in the shared profile. Reload open pages after installation.", url.path] + sites + permissions).joined(separator: "\n")
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Install")
    guard alert.runModal() == .alertSecondButtonReturn, controller === session else { throw CancellationError() }
    let file = root.appendingPathComponent(id + ".zip")
    try fm.moveItem(at: copy, to: file)
    do {
      try register(ext, id: id, enabled: true)
    } catch {
      try? fm.removeItem(at: file)
      throw error
    }
    return id
  }

  private func register(_ ext: WKWebExtension, id: String, enabled: Bool) throws {
    let name = ext.displayName ?? "Web extension"
    let patterns = ext.allRequestedMatchPatterns.subtracting(ext.optionalPermissionMatchPatterns)
    let sites = patterns.map(\.string).sorted()
    let permissions = ext.requestedPermissions.map(\.rawValue).sorted()
    let context = WKWebExtensionContext(for: ext)
    for site in patterns { context.setPermissionStatus(.grantedExplicitly, for: site) }
    for permission in ext.requestedPermissions { context.setPermissionStatus(.grantedExplicitly, for: permission) }
    context.uniqueIdentifier = id
    if enabled { try controller.load(context) }
    contexts[id] = context
    installed.append(ExtensionInfo(id: id, name: name, version: ext.version ?? "", description: ext.displayDescription ?? "",
      isEnabled: enabled, iconPNG: nil, hasPopup: false, optionsURL: nil, homepageURL: nil, isUnpacked: true,
      permissions: permissions + sites, apiPermissions: permissions, hostPermissions: sites))
    onChange?()
  }

  override func setEnabled(_ id: String, enabled: Bool) async throws {
    guard let context = contexts[id], let index = installed.firstIndex(where: { $0.id == id }) else { throw Unsupported() }
    guard installed[index].isEnabled != enabled else { return }
    guard let root else { throw Unsupported() }
    let marker = root.appendingPathComponent(id + ".zip.off")
    if enabled {
      try controller.load(context)
      do { try FileManager.default.removeItem(at: marker) }
      catch { try? controller.unload(context); throw error }
    } else {
      try Data().write(to: marker)
      do { try controller.unload(context) }
      catch { try? FileManager.default.removeItem(at: marker); throw error }
    }
    installed[index].isEnabled = enabled
    onChange?()
  }

  override func uninstall(_ id: String) async throws {
    if installed.contains(where: { $0.id == id && $0.isEnabled }), let context = contexts[id] {
      try controller.unload(context)
    }
    guard let root, contexts[id] != nil else { throw Unsupported() }
    let file = root.appendingPathComponent(id + ".zip")
    try FileManager.default.removeItem(at: file)
    try? FileManager.default.removeItem(at: file.appendingPathExtension("off"))
    contexts[id] = nil
    installed.removeAll { $0.id == id }
    onChange?()
  }
}
