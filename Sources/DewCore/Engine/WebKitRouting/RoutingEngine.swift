import AppKit
import Foundation

/// Dew's engine with a second one beside it: Chromium (`primary`, CEF) for every page, and a system
/// WebKit engine for the pages WebKit routing sends there (`BrowserConfig.engine`, `WebKitRouting`). The WebKit engine
/// is made on the first WebKit page, never at launch and never warmed: with the feature off, or before its first
/// page, nothing of WebKit loads. Extensions, content settings and cookie imports stay Chromium's (a WebKit page's site
/// prompts read and keep their answers there, a private page's in the WebKit engine); profile data calls
/// (clearing browsing data, a site's data, a deleted profile's) reach both engines: WebKit's stores are cleared even when
/// no WebKit page was made in this run, once a store was ever made (`webKitStoresUsed`).
@MainActor
public final class RoutingEngine: BrowserEngine {
  public let primary: any BrowserEngine
  private let makeWebKit: @MainActor () -> any BrowserEngine
  private let defaults: UserDefaults
  /// The WebKit engine, once made.
  public private(set) var webKit: (any BrowserEngine)?
  private var colorScheme: BrowserColorScheme?
  private var thirdPartyCookiesAllowed: Bool?
  private var account: String?
  /// Bumped when the open account's profiles close or another account's open: work begun for one account (the cookie
  /// port) checks it before writing, so nothing of one account lands in another's store.
  public private(set) var accountGeneration = 0
  nonisolated static let storesUsedKey = "webKitStoresUsed"

  public init(primary: any BrowserEngine, defaults: UserDefaults = .standard, makeWebKit: @escaping @MainActor () -> any BrowserEngine) {
    self.primary = primary
    self.defaults = defaults
    self.makeWebKit = makeWebKit
  }

  /// A WebKit store was made with these settings (any run): data clearing must reach WebKit. `defaults` is the launch's
  /// profile settings: the Mac's for a person's install, a data folder's own for a launch with one.
  public var webKitStoresUsed: Bool { defaults.bool(forKey: Self.storesUsedKey) }

  /// The WebKit engine, made now if it isn't yet (the first WebKit page).
  public func webKitEngine() -> any BrowserEngine {
    if let webKit { return webKit }
    let engine = makeWebKit()
    engine.delegate = primary.delegate
    if let colorScheme { engine.setColorScheme(colorScheme) }
    if let thirdPartyCookiesAllowed { engine.setThirdPartyCookiesAllowed(thirdPartyCookiesAllowed) }
    if let account { engine.openProfiles(ofAccount: account) }
    webKit = engine
    defaults.set(true, forKey: Self.storesUsedKey)
    return engine
  }

  /// For data calls: the WebKit engine when it has (or ever had) stores; nil costs nothing.
  private var webKitForData: (any BrowserEngine)? { webKit ?? (webKitStoresUsed ? webKitEngine() : nil) }

  public var delegate: (any BrowserEngineDelegate)? {
    get { primary.delegate }
    set {
      primary.delegate = newValue
      webKit?.delegate = newValue
    }
  }
  public var extensions: any ExtensionsController { primary.extensions }
  public var canDiscardPages: Bool { primary.canDiscardPages }
  public var holdsPageFocus: Bool { primary.holdsPageFocus }
  public var canKeepPopupsInPage: Bool { primary.canKeepPopupsInPage }
  public var extensionsSeePrivatePages: Bool { primary.extensionsSeePrivatePages }
  public var canReadPageContent: Bool { primary.canReadPageContent }
  public var versionDescription: String { primary.versionDescription }

  public func createBrowser(_ config: BrowserConfig) -> any BrowserHandle {
    switch config.engine {
    case .chromium: return primary.createBrowser(config)
    case .webkit: return webKitEngine().createBrowser(config)
    }
  }

  public func setUserScripts(_ scripts: [UserScript]) { primary.setUserScripts(scripts) }

  /// WebKit's pages run in WebKit's own processes, outside Dew's: only the primary engine's renderers end.
  public func endRendererProcess(_ pid: Int32, startTime: UInt64) -> Bool { primary.endRendererProcess(pid, startTime: startTime) }

  public func requiresSecureConnections(host: String, profile: ProfileKind) async -> Bool {
    await primary.requiresSecureConnections(host: host, profile: profile)
  }

  public func clearWebsiteData(profile: ProfileKind) async -> WebsiteDataClearResult {
    let generation = accountGeneration
    let primaryResult = await primary.clearWebsiteData(profile: profile)
    guard accountGeneration == generation else { return .failed }
    return primaryResult.combining(await webKitForData?.clearWebsiteData(profile: profile))
  }

  public func clearCookies(profile: ProfileKind) async -> Bool {
    let generation = accountGeneration
    let primaryCleared = await primary.clearCookies(profile: profile)
    guard accountGeneration == generation else { return false }
    let webKitCleared = await webKitForData?.clearCookies(profile: profile) ?? true
    return primaryCleared && webKitCleared
  }

  public func setCookies(_ cookies: [HTTPCookie], profile: ProfileKind) async -> Int { await primary.setCookies(cookies, profile: profile) }
  public func importCookies(_ cookies: [CookieRecord], profile: ProfileKind) async -> Int { await primary.importCookies(cookies, profile: profile) }
  public func allCookies(profile: ProfileKind) async -> [CookieRecord] { await primary.allCookies(profile: profile) }
  public func websiteDataInventory(profile: ProfileKind) async -> WebsiteDataInventory {
    let generation = accountGeneration
    var inventory = await primary.websiteDataInventory(profile: profile)
    guard accountGeneration == generation else { return WebsiteDataInventory() }
    let webKit = await webKitForData?.websiteDataInventory(profile: profile)
    guard accountGeneration == generation else { return WebsiteDataInventory() }
    inventory.records = WebsiteDataCatalog.merged(inventory.records + (webKit?.records ?? []))
    return inventory
  }
  public func flushCookies(profile: ProfileKind) async { await primary.flushCookies(profile: profile) }

  @discardableResult
  public func deleteWebsiteData(sites: [String], profile: ProfileKind) async -> WebsiteDataClearResult {
    let generation = accountGeneration
    let primaryResult = await primary.deleteWebsiteData(sites: sites, profile: profile)
    guard accountGeneration == generation else { return .failed }
    return primaryResult.combining(await webKitForData?.deleteWebsiteData(sites: sites, profile: profile))
  }

  // A WebKit page's site prompts read the persistent profiles' settings from Chromium (`WebKitSiteDecisions`). Writes
  // reach the WebKit engine too: it keeps its private pages' (Chromium has no context for them), and a lasting write
  // ends a WebKit page's Allow for this visit, as it ends Chromium's.
  public func setContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind) {
    primary.setContentSetting(kind, origin: origin, value: value, profile: profile)
    webKit?.setContentSetting(kind, origin: origin, value: value, profile: profile)
  }
  public func clearContentSetting(_ kind: ContentSettingKind, origin: URL, ifCurrently value: ContentSettingValue, profile: ProfileKind) {
    primary.clearContentSetting(kind, origin: origin, ifCurrently: value, profile: profile)
    webKit?.clearContentSetting(kind, origin: origin, ifCurrently: value, profile: profile)
  }
  public func reconcileContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind) {
    primary.reconcileContentSetting(kind, origin: origin, value: value, profile: profile)
    webKit?.reconcileContentSetting(kind, origin: origin, value: value, profile: profile)
  }
  public func contentSetting(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> ContentSettingValue {
    let value = primary.contentSetting(kind, origin: origin, profile: profile)
    guard value == .default, profile.isIncognito, let webKit else { return value }
    return webKit.contentSetting(kind, origin: origin, profile: profile)
  }
  public func contentSettingIsAllowedOnce(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> Bool {
    primary.contentSettingIsAllowedOnce(kind, origin: origin, profile: profile)
      || webKit?.contentSettingIsAllowedOnce(kind, origin: origin, profile: profile) == true
  }

  public func deleteProfileData(_ profile: ProfileKind) async {
    await primary.deleteProfileData(profile)
    await webKitForData?.deleteProfileData(profile)
  }

  public func setThirdPartyCookiesAllowed(_ allowed: Bool) {
    thirdPartyCookiesAllowed = allowed
    primary.setThirdPartyCookiesAllowed(allowed)
    webKit?.setThirdPartyCookiesAllowed(allowed)
  }

  // Third-party cookies per site live in Chromium only (patch 0054); WebKit-routed sites keep WebKit's own rules.
  public var supportsThirdPartyCookiesPerSite: Bool { primary.supportsThirdPartyCookiesPerSite }
  // Workers' user agents are Chromium's (patch 0076); a WebKit page's are Safari's shape anyway.
  public var supportsWorkerUserAgents: Bool { primary.supportsWorkerUserAgents }
  public var decidesSiteUserAgents: Bool { primary.decidesSiteUserAgents }
  public func setWorkerUserAgents(_ table: WorkerUserAgentTable, offTheRecord: Bool) {
    primary.setWorkerUserAgents(table, offTheRecord: offTheRecord)
  }
  // FedCM is Chromium's (WebKit-routed sites have none).
  public var supportsSignInPrompts: Bool { primary.supportsSignInPrompts }
  public var keepsDevToolsInOwnWindow: Bool { primary.keepsDevToolsInOwnWindow }

  @discardableResult
  public func setThirdPartyCookies(_ allowed: Bool, onSite site: URL, profile: ProfileKind) -> Bool {
    primary.setThirdPartyCookies(allowed, onSite: site, profile: profile)
  }

  public func areThirdPartyCookiesAllowed(onSite site: URL, profile: ProfileKind) -> Bool {
    primary.areThirdPartyCookiesAllowed(onSite: site, profile: profile)
  }

  public func thirdPartyCookieSites(profile: ProfileKind) -> [String] { primary.thirdPartyCookieSites(profile: profile) }

  public func mediaOrigins(profile: ProfileKind) -> [URL] { primary.mediaOrigins(profile: profile) }

  public func whenProfileReady(_ profile: ProfileKind, run block: @escaping @MainActor () -> Void) {
    primary.whenProfileReady(profile, run: block)
  }

  public func storageAccessGrants(onSite site: URL, profile: ProfileKind) -> [StorageAccessGrant] {
    primary.storageAccessGrants(onSite: site, profile: profile)
  }

  @discardableResult
  public func revokeStorageAccess(for embeddedSite: String, onSite site: URL, profile: ProfileKind) -> Bool {
    primary.revokeStorageAccess(for: embeddedSite, onSite: site, profile: profile)
  }

  public func setColorScheme(_ scheme: BrowserColorScheme) {
    colorScheme = scheme
    primary.setColorScheme(scheme)
    webKit?.setColorScheme(scheme)
  }

  public func setDefaultContentSetting(_ kind: ContentSettingKind, value: ContentSettingValue) {
    primary.setDefaultContentSetting(kind, value: value)
    if kind == .notifications { webKit?.setDefaultContentSetting(kind, value: value) }
  }
  public func setProtectedPlaybackWatch(_ on: Bool) { primary.setProtectedPlaybackWatch(on) }
  public func setPictureInPictureCorners(radius: CGFloat, continuous: Bool) { primary.setPictureInPictureCorners(radius: radius, continuous: continuous) }
  // The system's Picture in Picture (WebKit pages) has no such hook: only Chromium's window asks.
  @discardableResult
  public func setPictureInPictureCloseHandler(_ handler: PictureInPictureCloseHandler?) -> Bool {
    primary.setPictureInPictureCloseHandler(handler)
  }
  public func setPageWindowMovesHeld(_ held: Bool, in window: NSWindow) { primary.setPageWindowMovesHeld(held, in: window) }
  public func setPageWindowsOff(_ off: Bool, of window: NSWindow) { primary.setPageWindowsOff(off, of: window) }
  public func startMessagePump() { primary.startMessagePump() }
  public func pumpLaunchWork() { primary.pumpLaunchWork() }
  public func pumpLaunchWork(budgetMs: Double) { primary.pumpLaunchWork(budgetMs: budgetMs) }
  @discardableResult
  public func pumpUntilAccountProfileReady(budgetMs: Double) -> Bool {
    primary.pumpUntilAccountProfileReady(budgetMs: budgetMs)
  }

  public func closeAccountProfiles() async {
    accountGeneration &+= 1
    await primary.closeAccountProfiles()
    await webKit?.closeAccountProfiles()
  }

  public func openProfiles(ofAccount account: String) {
    self.account = account
    accountGeneration &+= 1
    primary.openProfiles(ofAccount: account)
    webKit?.openProfiles(ofAccount: account)
  }

  public func shutdown() async {
    await webKit?.shutdown()
    await primary.shutdown()
  }
}

extension WebsiteDataClearResult {
  /// A profile's clear reaches both engines once WebKit has stores; neither engine can hide the other's incomplete clear.
  func combining(_ other: Self?) -> Self {
    if self == .failed || other == .failed { return .failed }
    if self == .partial || other == .partial { return .partial }
    return .cleared
  }
}

public extension BrowserEngine {
  /// The engine that makes WebKit pages, if this one routes (`RoutingEngine`), under an account's scope or not.
  var routing: RoutingEngine? {
    var engine: any BrowserEngine = self
    while let scoped = engine as? AccountScopedEngine { engine = scoped.wrapped }
    return engine as? RoutingEngine
  }
}
