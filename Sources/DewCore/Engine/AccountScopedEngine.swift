import AppKit
import Foundation

/// The engine as one account's data sees it. The engine
/// outlives an account switch; the work an account started may not (a sync tick reading its cookies, a cloud-session
/// load or a browser import writing them). Each account's services get one of these, closed when its data closes: from
/// then on what that account's work asks the engine is refused (nothing read, nothing written, no page made), so it
/// never reaches the next account's profiles, whenever it finishes.
@MainActor
public final class AccountScopedEngine: BrowserEngine {
  public let wrapped: any BrowserEngine
  public private(set) var isOpen = true
  /// Engine calls refused since the account closed (diagnostics, tests).
  public private(set) var refusedCalls = 0

  public init(_ engine: any BrowserEngine) {
    wrapped = engine
  }

  /// The account's data closed: nothing of its work reaches the engine any more, extensions included.
  public func close() {
    isOpen = false
    scopedExtensions.close()
  }

  private func refuse() -> Bool {
    guard !isOpen else { return false }
    refusedCalls += 1
    return true
  }


  public var delegate: (any BrowserEngineDelegate)? {
    get { wrapped.delegate }
    set { if isOpen { wrapped.delegate = newValue } }
  }
  /// The engine's extensions as this account sees them: closed with it (an enable loop still running for its
  /// workspaces stops, it never reaches the next account's profile).
  public var extensions: any ExtensionsController { scopedExtensions }
  private lazy var scopedExtensions = AccountScopedExtensions(wrapped.extensions) { [weak self] in self?.refusedCalls += 1 }
  public var canDiscardPages: Bool { wrapped.canDiscardPages }
  public var holdsPageFocus: Bool { wrapped.holdsPageFocus }
  public var canKeepPopupsInPage: Bool { wrapped.canKeepPopupsInPage }
  public var extensionsSeePrivatePages: Bool { wrapped.extensionsSeePrivatePages }
  public var canReadPageContent: Bool { wrapped.canReadPageContent }
  public var versionDescription: String { wrapped.versionDescription }

  public func createBrowser(_ config: BrowserConfig) -> any BrowserHandle {
    guard !refuse() else { return ClosedBrowserHandle(profile: config.profile) }
    return wrapped.createBrowser(config)
  }

  public func endRendererProcess(_ pid: Int32, startTime: UInt64) -> Bool {
    guard !refuse() else { return false }
    return wrapped.endRendererProcess(pid, startTime: startTime)
  }

  public func setUserScripts(_ scripts: [UserScript]) {
    guard !refuse() else { return }
    wrapped.setUserScripts(scripts)
  }

  public func clearWebsiteData(profile: ProfileKind) async -> WebsiteDataClearResult {
    guard !refuse() else { return .failed }
    return await wrapped.clearWebsiteData(profile: profile)
  }

  public func requiresSecureConnections(host: String, profile: ProfileKind) async -> Bool {
    guard !refuse() else { return false }
    return await wrapped.requiresSecureConnections(host: host, profile: profile)
  }

  public func clearCookies(profile: ProfileKind) async -> Bool {
    guard !refuse() else { return false }
    return await wrapped.clearCookies(profile: profile)
  }

  public func setCookies(_ cookies: [HTTPCookie], profile: ProfileKind) async -> Int {
    guard !refuse() else { return 0 }
    return await wrapped.setCookies(cookies, profile: profile)
  }

  public func importCookies(_ cookies: [CookieRecord], profile: ProfileKind) async -> Int {
    guard !refuse() else { return 0 }
    return await wrapped.importCookies(cookies, profile: profile)
  }

  public func allCookies(profile: ProfileKind) async -> [CookieRecord] {
    guard !refuse() else { return [] }
    return await wrapped.allCookies(profile: profile)
  }

  public func websiteDataInventory(profile: ProfileKind) async -> WebsiteDataInventory {
    guard !refuse() else { return WebsiteDataInventory() }
    let inventory = await wrapped.websiteDataInventory(profile: profile)
    return isOpen ? inventory : WebsiteDataInventory()
  }

  public func flushCookies(profile: ProfileKind) async {
    guard !refuse() else { return }
    await wrapped.flushCookies(profile: profile)
  }

  public func deleteWebsiteData(sites: [String], profile: ProfileKind) async -> WebsiteDataClearResult {
    guard !refuse() else { return .failed }
    return await wrapped.deleteWebsiteData(sites: sites, profile: profile)
  }

  public func setContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind) {
    guard !refuse() else { return }
    wrapped.setContentSetting(kind, origin: origin, value: value, profile: profile)
  }

  public func clearContentSetting(_ kind: ContentSettingKind, origin: URL, ifCurrently value: ContentSettingValue, profile: ProfileKind) {
    guard !refuse() else { return }
    wrapped.clearContentSetting(kind, origin: origin, ifCurrently: value, profile: profile)
  }

  public func reconcileContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind) {
    guard !refuse() else { return }
    wrapped.reconcileContentSetting(kind, origin: origin, value: value, profile: profile)
  }

  public func contentSetting(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> ContentSettingValue {
    guard !refuse() else { return .default }
    return wrapped.contentSetting(kind, origin: origin, profile: profile)
  }

  public func contentSettingIsAllowedOnce(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> Bool {
    guard !refuse() else { return false }
    return wrapped.contentSettingIsAllowedOnce(kind, origin: origin, profile: profile)
  }

  public func deleteProfileData(_ profile: ProfileKind) async {
    guard !refuse() else { return }
    await wrapped.deleteProfileData(profile)
  }

  public func setThirdPartyCookiesAllowed(_ allowed: Bool) {
    guard !refuse() else { return }
    wrapped.setThirdPartyCookiesAllowed(allowed)
  }

  public var supportsThirdPartyCookiesPerSite: Bool { wrapped.supportsThirdPartyCookiesPerSite }
  public var supportsWorkerUserAgents: Bool { wrapped.supportsWorkerUserAgents }
  public var decidesSiteUserAgents: Bool { wrapped.decidesSiteUserAgents }
  public func setWorkerUserAgents(_ table: WorkerUserAgentTable, offTheRecord: Bool) {
    wrapped.setWorkerUserAgents(table, offTheRecord: offTheRecord)
  }
  public var supportsSignInPrompts: Bool { wrapped.supportsSignInPrompts }
  public var keepsDevToolsInOwnWindow: Bool { wrapped.keepsDevToolsInOwnWindow }

  @discardableResult
  public func setThirdPartyCookies(_ allowed: Bool, onSite site: URL, profile: ProfileKind) -> Bool {
    guard !refuse() else { return false }
    return wrapped.setThirdPartyCookies(allowed, onSite: site, profile: profile)
  }

  public func areThirdPartyCookiesAllowed(onSite site: URL, profile: ProfileKind) -> Bool {
    guard !refuse() else { return false }
    return wrapped.areThirdPartyCookiesAllowed(onSite: site, profile: profile)
  }

  public func whenProfileReady(_ profile: ProfileKind, run block: @escaping @MainActor () -> Void) {
    guard !refuse() else { return }
    wrapped.whenProfileReady(profile, run: block)
  }

  public func mediaOrigins(profile: ProfileKind) -> [URL] {
    guard !refuse() else { return [] }
    return wrapped.mediaOrigins(profile: profile)
  }

  public func thirdPartyCookieSites(profile: ProfileKind) -> [String] {
    guard !refuse() else { return [] }
    return wrapped.thirdPartyCookieSites(profile: profile)
  }

  public func storageAccessGrants(onSite site: URL, profile: ProfileKind) -> [StorageAccessGrant] {
    guard !refuse() else { return [] }
    return wrapped.storageAccessGrants(onSite: site, profile: profile)
  }

  @discardableResult
  public func revokeStorageAccess(for embeddedSite: String, onSite site: URL, profile: ProfileKind) -> Bool {
    guard !refuse() else { return false }
    return wrapped.revokeStorageAccess(for: embeddedSite, onSite: site, profile: profile)
  }

  public func setColorScheme(_ scheme: BrowserColorScheme) {
    guard !refuse() else { return }
    wrapped.setColorScheme(scheme)
  }

  public func setDefaultContentSetting(_ kind: ContentSettingKind, value: ContentSettingValue) {
    guard !refuse() else { return }
    wrapped.setDefaultContentSetting(kind, value: value)
  }

  public func setPictureInPictureCorners(radius: CGFloat, continuous: Bool) {
    guard !refuse() else { return }
    wrapped.setPictureInPictureCorners(radius: radius, continuous: continuous)
  }

  @discardableResult
  public func setPictureInPictureCloseHandler(_ handler: PictureInPictureCloseHandler?) -> Bool {
    guard !refuse() else { return false }
    return wrapped.setPictureInPictureCloseHandler(handler)
  }

  public func setPageWindowsOff(_ off: Bool, of window: NSWindow) {
    wrapped.setPageWindowsOff(off, of: window)
  }

  public func setPageWindowMovesHeld(_ held: Bool, in window: NSWindow) {
    wrapped.setPageWindowMovesHeld(held, in: window)
  }

  public func setProtectedPlaybackWatch(_ on: Bool) { wrapped.setProtectedPlaybackWatch(on) }

  // The app's own (`AppDelegate`): never refused.
  public func closeAccountProfiles() async { await wrapped.closeAccountProfiles() }
  public func openProfiles(ofAccount account: String) { wrapped.openProfiles(ofAccount: account) }
  public func shutdown() async { await wrapped.shutdown() }
  public func startMessagePump() { wrapped.startMessagePump() }
  public func pumpLaunchWork() { wrapped.pumpLaunchWork() }
  public func pumpLaunchWork(budgetMs: Double) { wrapped.pumpLaunchWork(budgetMs: budgetMs) }
  @discardableResult public func pumpUntilAccountProfileReady(budgetMs: Double) -> Bool {
    wrapped.pumpUntilAccountProfileReady(budgetMs: budgetMs)
  }
}

/// What an account's closed data asked of the engine's extensions is refused (`AccountScopedEngine.close`).
public struct AccountDataClosedError: Error, CustomStringConvertible {
  public var description: String { "this account's data is closed" }
}

/// The engine's extensions controller (one for the engine) as one account's data sees it. Closed with that data: its
/// hooks into the app go, and enables, uninstalls, installs and popups asked for afterwards are refused.
@MainActor
final class AccountScopedExtensions: ExtensionsController {
  private let wrapped: any ExtensionsController
  private let refused: () -> Void
  private var isOpen = true

  init(_ controller: any ExtensionsController, refused: @escaping () -> Void) {
    wrapped = controller
    self.refused = refused
  }

  func close() {
    guard isOpen else { return }
    isOpen = false
    // The next account's extensions system sets its own (it's built after this one closed).
    wrapped.onChange = nil
    wrapped.onInstallRequest = nil
    wrapped.onExtensionPrompt = nil
    wrapped.onPopupRequest = nil
    wrapped.isolatedProfileExtensions = nil
    wrapped.onActionChange = nil
    wrapped.onSidePanelRequest = nil
    wrapped.onSidePanelOptionsChange = nil
    wrapped.onPasswordSavingControllersChange = nil
    wrapped.onDebuggerAttach = nil
    wrapped.onDebuggerDetach = nil
  }

  private func open() throws {
    guard isOpen else {
      refused()
      throw AccountDataClosedError()
    }
  }

  var installed: [ExtensionInfo] { isOpen ? wrapped.installed : [] }
  var isInstalledListCurrent: Bool { isOpen && wrapped.isInstalledListCurrent }
  var webStoreURL: URL { wrapped.webStoreURL }
  var onChange: (@MainActor () -> Void)? {
    get { isOpen ? wrapped.onChange : nil }
    set { if isOpen { wrapped.onChange = newValue } }
  }
  var onInstallRequest: (@MainActor (any ExtensionInstallRequest) -> Void)? {
    get { isOpen ? wrapped.onInstallRequest : nil }
    set { if isOpen { wrapped.onInstallRequest = newValue } }
  }
  var onExtensionPrompt: (@MainActor (any ExtensionPromptRequest) -> Void)? {
    get { isOpen ? wrapped.onExtensionPrompt : nil }
    set { if isOpen { wrapped.onExtensionPrompt = newValue } }
  }
  var passwordSavingControllers: Set<String> { isOpen ? wrapped.passwordSavingControllers : [] }
  var onPasswordSavingControllersChange: (@MainActor () -> Void)? {
    get { isOpen ? wrapped.onPasswordSavingControllersChange : nil }
    set { if isOpen { wrapped.onPasswordSavingControllersChange = newValue } }
  }
  var reportsDebuggerSessions: Bool { wrapped.reportsDebuggerSessions }
  var onDebuggerAttach: (@MainActor (ExtensionDebuggerSession) -> Bool)? {
    get { isOpen ? wrapped.onDebuggerAttach : nil }
    set { if isOpen { wrapped.onDebuggerAttach = newValue } }
  }
  var onDebuggerDetach: (@MainActor (_ sessionID: Int) -> Void)? {
    get { isOpen ? wrapped.onDebuggerDetach : nil }
    set { if isOpen { wrapped.onDebuggerDetach = newValue } }
  }
  @discardableResult func detachDebugger(_ sessionID: Int) -> Bool { isOpen && wrapped.detachDebugger(sessionID) }
  var onPopupRequest: (@MainActor (String, any BrowserHandle, @escaping @MainActor () async -> (any BrowserHandle)?) -> Bool)? {
    get { isOpen ? wrapped.onPopupRequest : nil }
    set { if isOpen { wrapped.onPopupRequest = newValue } }
  }
  var isolatedProfileExtensions: (@MainActor (String) -> Set<String>)? {
    get { isOpen ? wrapped.isolatedProfileExtensions : nil }
    set { if isOpen { wrapped.isolatedProfileExtensions = newValue } }
  }
  var reportsActionChanges: Bool { wrapped.reportsActionChanges }
  var onActionChange: (@MainActor (_ extensionID: String, _ browser: BrowserID?) -> Void)? {
    get { isOpen ? wrapped.onActionChange : nil }
    set { if isOpen { wrapped.onActionChange = newValue } }
  }

  func refresh() async {
    guard (try? open()) != nil else { return }
    await wrapped.refresh()
  }

  /// A script in the engine's hidden extensions page (Task Manager's names, developer mode's report): the account's own,
  /// and an answer that comes after it closed is dropped.
  func evaluateInManagementPage(_ script: String) async throws -> String? {
    try open()
    let answer = try await wrapped.evaluateInManagementPage(script)
    try open()
    return answer
  }

  func setEnabled(_ id: String, enabled: Bool) async throws {
    try open()
    try await wrapped.setEnabled(id, enabled: enabled)
  }

  func acceptNewPermissions(_ id: String, version: String?) async throws {
    try open()
    try await wrapped.acceptNewPermissions(id, version: version)
  }

  func uninstall(_ id: String) async throws {
    try open()
    try await wrapped.uninstall(id)
  }

  func installFromWebStore(_ id: String, manifest: String, name: String) async -> (installed: Bool, result: String) {
    guard isOpen else {
      refused()
      return (false, "account data closed")
    }
    return await wrapped.installFromWebStore(id, manifest: manifest, name: name)
  }

  func profileFolder(for profile: ProfileKind) async -> URL? {
    guard isOpen else { return nil }
    return await wrapped.profileFolder(for: profile)
  }

  func loadUnpacked(at url: URL) async throws -> String {
    try open()
    return try await wrapped.loadUnpacked(at: url)
  }

  func actionState(_ id: String, for tab: any BrowserHandle) -> ExtensionActionState? {
    isOpen ? wrapped.actionState(id, for: tab) : nil
  }

  func actionShortcuts(for tab: any BrowserHandle) -> [ExtensionActionShortcut] {
    isOpen ? wrapped.actionShortcuts(for: tab) : []
  }

  var keyBindingsRevision: Int { wrapped.keyBindingsRevision }

  func openAction(_ id: String, for tab: any BrowserHandle, presentation: ExtensionPopupPresentation) async throws -> (any BrowserHandle)? {
    try open()
    return try await wrapped.openAction(id, for: tab, presentation: presentation)
  }

  func isolatedProfileExtensionsDidChange() {
    guard (try? open()) != nil else { return }
    wrapped.isolatedProfileExtensionsDidChange()
  }

  var supportsSidePanels: Bool { wrapped.supportsSidePanels }
  var onSidePanelRequest: (@MainActor (ExtensionSidePanelRequest) -> Void)? {
    get { isOpen ? wrapped.onSidePanelRequest : nil }
    set { if isOpen { wrapped.onSidePanelRequest = newValue } }
  }
  var onSidePanelOptionsChange: (@MainActor (_ extensionID: String, _ tab: (any BrowserHandle)?) -> Void)? {
    get { isOpen ? wrapped.onSidePanelOptionsChange : nil }
    set { if isOpen { wrapped.onSidePanelOptionsChange = newValue } }
  }

  func sidePanelLookup(_ id: String, for tab: any BrowserHandle) -> ExtensionSidePanelLookup {
    isOpen ? wrapped.sidePanelLookup(id, for: tab) : .none
  }

  func sidePanelOpensOnAction(_ id: String, for tab: any BrowserHandle) -> Bool {
    isOpen && wrapped.sidePanelOpensOnAction(id, for: tab)
  }

  func openSidePanel(_ id: String, url: URL, for tab: any BrowserHandle) async throws -> any BrowserHandle {
    try open()
    return try await wrapped.openSidePanel(id, url: url, for: tab)
  }

  func sidePanelDidChange(_ id: String, url: URL, for tab: any BrowserHandle, isPageSpecific: Bool, opened: Bool) {
    // A panel closing as the account's data closes still tells the extension.
    wrapped.sidePanelDidChange(id, url: url, for: tab, isPageSpecific: isPageSpecific, opened: opened)
  }
}

/// A page that's already closed, never made in the engine: what a closed account's data gets when it asks for one.
@MainActor
final class ClosedBrowserHandle: BrowserHandle {
  private static var lastID = 0
  let id: BrowserID
  let profile: ProfileKind
  let view = NSView()
  weak var delegate: (any BrowserHandleDelegate)?
  let state = BrowserState()

  init(profile: ProfileKind) {
    Self.lastID -= 1
    id = BrowserID(Self.lastID)
    self.profile = profile
  }

  func load(_ url: URL) {}
  func goBack() {}
  func goForward() {}
  func goToHistoryOffset(_ offset: Int) {}
  func navigationHistory() async -> [NavigationEntry] { [] }
  func reload(ignoringCache: Bool) {}
  func stopLoading() {}
  func setVisible(_ visible: Bool) {}
  func activate() {}
  func focusContent() {}
  func setIgnoresMouseMoves(_ ignore: Bool) {}
  func exitFullscreen() {}
  func find(_ text: String, forward: Bool, matchCase: Bool, findNext: Bool) {}
  func stopFinding(clearSelection: Bool) {}
  func setZoomLevel(_ level: Double) {}
  func setAudioMuted(_ muted: Bool) {}
  func mediaControl(_ action: MediaControlAction) {}
  func evaluateJavaScript(_ script: String) async throws -> String? { throw AccountDataClosedError() }
  func evaluateJavaScript(_ script: String, userGesture: Bool) async throws -> String? { throw AccountDataClosedError() }
  func showDevTools() {}
  func printPage() {}
  func viewSource() {}
  func togglePictureInPicture() {}
  func captureSnapshot() async -> NSImage? { nil }
  func close(force: Bool) {}
}

public extension BrowserEngine {
  /// Chromium's engine itself, under an account's scope (`AccountScopedEngine`) and beside WebKit (`RoutingEngine`).
  var underlying: any BrowserEngine {
    var engine: any BrowserEngine = self
    while true {
      if let scoped = engine as? AccountScopedEngine { engine = scoped.wrapped; continue }
      if let routing = engine as? RoutingEngine { engine = routing.primary; continue }
      return engine
    }
  }
}
