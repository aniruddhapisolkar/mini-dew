import AppKit

// Conservative defaults so implementers only override what they handle.
// Prompts default to the safe answer (deny / cancel), navigation defaults to allow.
public extension BrowserHandleDelegate {
  func browserDidUpdateState(_ browser: any BrowserHandle, changed: BrowserState.Fields) {}
  func browserDidStartMainDocument(_ browser: any BrowserHandle) {}
  func browserDidCancelMainFrameNavigation(_ browser: any BrowserHandle) {}
  func browser(_ browser: any BrowserHandle, didUpdateFavicon image: NSImage?) {}
  func browser(_ browser: any BrowserHandle, willOpen url: URL?, disposition: OpenDisposition, features: PopupFeatures, userGesture: Bool) -> OpenDecision { .allow }
  func browser(_ browser: any BrowserHandle, didOpenChild child: any BrowserHandle, disposition: OpenDisposition, features: PopupFeatures) {}
  func browser(_ browser: any BrowserHandle, opensLinkInNewPage url: URL, disposition: OpenDisposition) -> Bool { false }
  func browser(_ browser: any BrowserHandle, decidePolicyFor request: NavigationRequest) -> NavigationPolicy { .allow }
  func browserDidRequestClose(_ browser: any BrowserHandle) {}
  func browserDidClose(_ browser: any BrowserHandle) {}
  func browser(_ browser: any BrowserHandle, requestsPermission request: any PermissionRequest) { request.dismissUnseen() }
  func browser(_ browser: any BrowserHandle, requestsMediaCapture request: any MediaCaptureRequest) { request.respond(allowed: [], remember: false) }
  func browserSuppressesPreapprovedMedia(_ browser: any BrowserHandle) -> Bool { false }
  func browser(_ browser: any BrowserHandle, answersMediaCaptureFromSiteSettings request: any MediaCaptureRequest) -> Bool { false }
  func browser(_ browser: any BrowserHandle, requestsHTTPAuth request: any HTTPAuthRequest) { request.respond(username: nil, password: nil) }
  func browser(_ browser: any BrowserHandle, requestsCertificateDecision request: any CertificateErrorRequest) { request.respond(proceed: false) }
  func browser(_ browser: any BrowserHandle, requestsClientCertificate request: any ClientCertificateRequest) { request.respond(selectedIndex: nil) }
  func browser(_ browser: any BrowserHandle, requestsFileChooser request: any FileChooserRequest) { request.respond(urls: nil) }
  func browser(_ browser: any BrowserHandle, requestsExternalProtocol request: any ExternalProtocolRequest) { request.respond(open: false, remember: false) }
  func browser(_ browser: any BrowserHandle, requestsDeviceChooser request: any DeviceChooserRequest) { request.dismiss() }
  func browser(_ browser: any BrowserHandle, asksFileAccess question: any FileAccessQuestion) { question.respond(.dismiss) }
  func browser(_ browser: any BrowserHandle, requestsPasskey request: any PasskeyRequest) { request.perform(.cancel) }
  func browser(_ browser: any BrowserHandle, fedcmChooserWantsWidth width: CGFloat) -> Bool { false }
  func browser(_ browser: any BrowserHandle, storageAccessRefusedFor site: String, on topLevelSite: String,
               reason: StorageAccessRefusal) {}
  func browser(_ browser: any BrowserHandle, storageAccessGrantedTo site: String, on topLevelSite: String) {}
  func browser(_ browser: any BrowserHandle, requestsActivation reason: ActivationReason) {}
  func browser(_ browser: any BrowserHandle, didHoverLink url: URL?) {}
  func browser(_ browser: any BrowserHandle, renderProcessTerminated reason: String) {}
  func browser(_ browser: any BrowserHandle, becameUnresponsive request: any UnresponsivePageRequest) {}
  func browserBecameResponsive(_ browser: any BrowserHandle) {}
  func browserUserDidEdit(_ browser: any BrowserHandle) {}
  func browser(_ browser: any BrowserHandle, requestsJSDialog request: any JSDialogRequest) -> Bool { false }
  func browser(_ browser: any BrowserHandle, findResult: FindResult) {}
  func browser(_ browser: any BrowserHandle, handleKeyEvent event: NSEvent, isPreDispatch: Bool) -> Bool { false }
  func browser(_ browser: any BrowserHandle, didChangeFocus focused: Bool) {}
  func browser(_ browser: any BrowserHandle, contextMenuActionsFor context: ContextMenuContext) -> [ContextMenuAction] { [] }
  func browser(_ browser: any BrowserHandle, didSelectContextMenuAction id: String, context: ContextMenuContext) {}
  func browser(_ browser: any BrowserHandle, didReceiveScriptMessage name: String, body: String, origin: URL?, isMainFrame: Bool) {}
}

public extension BrowserHandle {
  var extensionOpener: ExtensionOpener? { nil }
}

public extension JSDialogRequest {
  var isReload: Bool { false }
}

public extension BrowserEngineDelegate {
  func engine(_ engine: any BrowserEngine, refusesDownloadFrom browser: BrowserID) -> Bool { false }
  func engine(_ engine: any BrowserEngine, destinationFor suggestedFilename: String, mimeType: String) -> URL? { nil }
  func engine(_ engine: any BrowserEngine, chooseDestinationFor suggestedFilename: String, mimeType: String,
              completion: @escaping @MainActor (URL?) -> Void) -> Bool { false }
  func engine(_ engine: any BrowserEngine, didStartDownload item: any DownloadItem) {}
  func engine(_ engine: any BrowserEngine, downloadDidUpdate item: any DownloadItem) {}
  func engine(_ engine: any BrowserEngine, didCreateUnparentedBrowser browser: any BrowserHandle, disposition: OpenDisposition) {}
}

// Cookie conversion layer (docs/cookies.md): engines without a native path fall back to `HTTPCookie`s.
public extension BrowserEngine {
  func requiresSecureConnections(host: String, profile: ProfileKind) async -> Bool { false }
  func importCookies(_ cookies: [CookieRecord], profile: ProfileKind) async -> Int {
    await setCookies(cookies.compactMap(\.httpCookie), profile: profile)
  }
  func allCookies(profile: ProfileKind) async -> [CookieRecord] { [] }
  func websiteDataInventory(profile: ProfileKind) async -> WebsiteDataInventory {
    WebsiteDataInventory(records: WebsiteDataCatalog.records(from: await allCookies(profile: profile)))
  }
  func flushCookies(profile: ProfileKind) async {}
  func deleteWebsiteData(sites: [String], profile: ProfileKind) async -> WebsiteDataClearResult { .failed }
  func setThirdPartyCookiesAllowed(_ allowed: Bool) {}
  var supportsThirdPartyCookiesPerSite: Bool { false }
  var supportsWorkerUserAgents: Bool { false }
  var decidesSiteUserAgents: Bool { false }
  func setWorkerUserAgents(_ table: WorkerUserAgentTable, offTheRecord: Bool) {}
  var supportsSignInPrompts: Bool { false }
  var keepsDevToolsInOwnWindow: Bool { false }
  @discardableResult
  func setThirdPartyCookies(_ allowed: Bool, onSite site: URL, profile: ProfileKind) -> Bool { false }
  func areThirdPartyCookiesAllowed(onSite site: URL, profile: ProfileKind) -> Bool { false }
  func thirdPartyCookieSites(profile: ProfileKind) -> [String] { [] }
  func mediaOrigins(profile: ProfileKind) -> [URL] { [] }
  func whenProfileReady(_ profile: ProfileKind, run block: @escaping @MainActor () -> Void) { block() }
  func storageAccessGrants(onSite site: URL, profile: ProfileKind) -> [StorageAccessGrant] { [] }
  @discardableResult
  func revokeStorageAccess(for embeddedSite: String, onSite site: URL, profile: ProfileKind) -> Bool { false }
  func setDefaultContentSetting(_ kind: ContentSettingKind, value: ContentSettingValue) {}
  func setPictureInPictureCorners(radius: CGFloat, continuous: Bool) {}
  func setPictureInPictureCloseHandler(_ handler: PictureInPictureCloseHandler?) -> Bool { false }
  func setProtectedPlaybackWatch(_ on: Bool) {}
  func setPageWindowMovesHeld(_ held: Bool, in window: NSWindow) {}
  func setPageWindowsOff(_ off: Bool, of window: NSWindow) {}
  var canDiscardPages: Bool { false }
  var holdsPageFocus: Bool { false }
  var canKeepPopupsInPage: Bool { false }
  var extensionsSeePrivatePages: Bool { false }
  var canReadPageContent: Bool { false }
}

public extension ExtensionPromptRequest {
  var iconFile: URL? { nil }
  var message: String? { nil }
}

public extension ExtensionsController {
  /// Whatever version it is now (self-tests and scenarios, where no prompt showed a version).
  func acceptNewPermissions(_ id: String) async throws { try await acceptNewPermissions(id, version: nil) }
  var isInstalledListCurrent: Bool { true }
  func actionShortcuts(for tab: any BrowserHandle) -> [ExtensionActionShortcut] { [] }
  var keyBindingsRevision: Int { 0 }
  var passwordSavingControllers: Set<String> { [] }
  var onPasswordSavingControllersChange: (@MainActor () -> Void)? {
    get { nil }
    set {}
  }
  var reportsDebuggerSessions: Bool { false }
  var onDebuggerAttach: (@MainActor (ExtensionDebuggerSession) -> Bool)? {
    get { nil }
    set {}
  }
  var onDebuggerDetach: (@MainActor (_ sessionID: Int) -> Void)? {
    get { nil }
    set {}
  }
  @discardableResult func detachDebugger(_ sessionID: Int) -> Bool { false }
  func installFromWebStore(_ id: String, manifest: String, name: String) async -> (installed: Bool, result: String) {
    (false, "unsupported")
  }
  func profileFolder(for profile: ProfileKind) async -> URL? { nil }
  var onExtensionPrompt: (@MainActor (any ExtensionPromptRequest) -> Void)? {
    get { nil }
    set {}
  }
  var isolatedProfileExtensions: (@MainActor (String) -> Set<String>)? {
    get { nil }
    set {}
  }
  var onPopupRequest: (@MainActor (String, any BrowserHandle, @escaping @MainActor () async -> (any BrowserHandle)?) -> Bool)? {
    get { nil }
    set {}
  }
  func isolatedProfileExtensionsDidChange() {}
  var reportsActionChanges: Bool { false }
  var onActionChange: (@MainActor (_ extensionID: String, _ browser: BrowserID?) -> Void)? {
    get { nil }
    set {}
  }
  var supportsSidePanels: Bool { false }
  var onSidePanelRequest: (@MainActor (ExtensionSidePanelRequest) -> Void)? {
    get { nil }
    set {}
  }
  var onSidePanelOptionsChange: (@MainActor (_ extensionID: String, _ tab: (any BrowserHandle)?) -> Void)? {
    get { nil }
    set {}
  }
  func sidePanelLookup(_ id: String, for tab: any BrowserHandle) -> ExtensionSidePanelLookup { .none }
  /// The side panel the extension has for `tab`; nil when it has none there (or the engine doesn't know yet).
  func sidePanel(_ id: String, for tab: any BrowserHandle) -> ExtensionSidePanelOptions? {
    if case .panel(let options) = sidePanelLookup(id, for: tab) { return options }
    return nil
  }
  func sidePanelOpensOnAction(_ id: String, for tab: any BrowserHandle) -> Bool { false }
  func openSidePanel(_ id: String, url: URL, for tab: any BrowserHandle) async throws -> any BrowserHandle {
    throw SidePanelsUnavailable()
  }
  func sidePanelDidChange(_ id: String, url: URL, for tab: any BrowserHandle, isPageSpecific: Bool, opened: Bool) {}
}

/// An engine without Annotated Page Content (`BrowserHandle.pageContent`).
public struct PageContentUnavailable: Error, CustomStringConvertible {
  public init() {}
  public var description: String { "this engine has no page content" }
}

/// An engine that doesn't hand extension side panels to the app (`ExtensionsController.supportsSidePanels`).
public struct SidePanelsUnavailable: Error, CustomStringConvertible {
  public init() {}
  public var description: String { "this engine doesn't show extension side panels" }
}

/// An engine that has no DevTools protocol (`BrowserHandle.devToolsMethod`).
public struct DevToolsUnavailable: Error, CustomStringConvertible {
  public init() {}
  public var description: String { "this engine has no DevTools protocol" }
}

public extension BrowserHandle {
  func exitPictureInPicture() {}
  func enterPictureInPictureAutomatically(completion: @escaping @MainActor (Bool) -> Void) { completion(false) }
  var scrollSettlesNow: Int { state.scrollSettles }
  var usesCameraOrMicrophoneNow: Bool { state.isCapturingCamera || state.isCapturingMicrophone }
  /// An engine whose FedCM chooser never asks for room has nothing to withdraw.
  func withdrawFedCmRoom(forGood: Bool) {}
  /// An engine with no Console panel of its own opens its inspector as it is.
  func showDevToolsConsole() { showDevTools() }
  /// An engine without Chrome's toggle opens its inspector, or brings it forward.
  func toggleDevTools() { showDevTools() }
  /// An engine without the mark (the update of patch 0057) can't keep a page's DevTools out of the page.
  func keepDevToolsInOwnWindow(_ ownWindow: Bool) -> Bool { false }
  /// An engine whose DevTools never docks in the page.
  func dockedDevToolsContains(_ responder: NSResponder) -> Bool { false }
  var dockedPageRect: CGRect? { nil }
  /// An engine without a login pop-up rule (patch 0054's): nothing to arm.
  func watchAsLoginPopup(openedFrom openerURL: URL) {}
  /// Ends the page's screen share (`BrowserState.screenShare`); an engine without the picker has none.
  func stopScreenShare() {}
  /// Shares `page` instead in the page's screen share (`ScreenShareState.canSwitch`).
  func shareInstead(_ page: BrowserID) {}
  /// A page that's shown when asked: the same as `focusContent()`.
  func focusContent(unlessMovedFrom responder: NSResponder?) { focusContent() }
  /// The engine the page runs in (`WebKitBrowserHandle` says WebKit).
  var pageEngine: PageEngine { .chromium }
  var ownFullscreenWindow: NSWindow? { nil }
  /// What the page can do (`PageCapabilities`): a Chromium page as its engine.
  var capabilities: PageCapabilities { .engine }

  var addresses: BrowserAddresses {
    let state = state
    return BrowserAddresses(url: state.url, document: state.documentURL, pending: state.pendingNavigationURL)
  }
  func rendererProcessIDs() async -> [Int32] { [] }
  var mainRendererProcessID: Int32? { nil }
  @discardableResult
  func runScript(_ script: String, inFramesWhere match: @escaping (URL) -> Bool) -> Int { 0 }
  /// Every frame `runScript` reaches (the main frame among them), else the main frame alone.
  func runFocusScript(_ script: String, mainFrameOnly: Bool) {
    if !mainFrameOnly, runScript(script, inFramesWhere: { _ in true }) > 0 { return }
    Task { @MainActor in _ = try? await evaluateJavaScript(script, userGesture: true) }
  }
  func devToolsMethod(_ method: String, params: [String: any Sendable]) async throws -> String { throw DevToolsUnavailable() }
  var focusedFrameURL: URL? { nil }
  func observeDevToolsEvents(_ handler: @escaping @MainActor (_ method: String, _ params: [String: Any]) -> Void) -> AnyObject? { nil }
  func openDevToolsSession(receive: @escaping @MainActor (Data) -> Void) async throws -> any PageDevToolsSession { throw DevToolsUnavailable() }
  func setUserAgentOverride(_ override: UserAgentOverride?, completion: @escaping @MainActor () -> Void) { completion() }
  var supportsPageWidthFit: Bool { false }
  var canFitPageWidth: Bool { false }
  func setAutomaticPageWidthFit(_ enabled: Bool) {}
  func fitPageWidth() {}
  func cancelPageWidthFit() -> Bool { false }
  func setAutoResize(minimum: CGSize, maximum: CGSize) {}
  func discard() -> Bool { false }
  func reloadIfDiscarded() {}
  func keepPopupsInPage(_ on: Bool) -> Bool { false }
  func pageContent() async throws -> PageContentReply { throw PageContentUnavailable() }
  var lastPicture: PagePicture? { nil }
  var unparentedOpener: (any BrowserHandle)? { nil }
  func retryFailedLoad() {}
  func setNotificationsMuted(_ muted: Bool) {
    Task { @MainActor in _ = try? await evaluateJavaScript(WebNotificationFilter.muteScript(muted)) }
  }
  func setSpeculativePreload(_ enabled: Bool) {}
  func setDetachedSize(_ size: CGSize) {}
  func setRunsWithoutDew(_ on: Bool) {}
  var runsWithoutDewPressed: Bool { false }
}

/// An engine without an extension management page (developer mode's extension diagnostics).
public struct DeveloperDiagnosticsUnavailable: Error, CustomStringConvertible {
  public init() {}
  public var description: String { "this engine has no extension management page" }
}

public extension BrowserEngine {
  var nativePasskeyGateActive: Bool { false }
  func endRendererProcess(_ pid: Int32, startTime: UInt64) -> Bool { false }
}

public extension ExtensionsController {
  func evaluateInManagementPage(_ script: String) async throws -> String? { throw DeveloperDiagnosticsUnavailable() }
}
