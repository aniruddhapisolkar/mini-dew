import AppKit
import DewCore

/// Extension management for the shared profile (Chrome's own extension system).
@MainActor
final class CEFExtensionsController: ExtensionsController {
  private weak var engine: CEFBrowserEngine?
  private(set) var installed: [ExtensionInfo] = []
  private(set) var isInstalledListCurrent = false
  var onChange: (@MainActor () -> Void)?
  var onInstallRequest: (@MainActor (any ExtensionInstallRequest) -> Void)?
  var onActionChange: (@MainActor (_ extensionID: String, _ browser: BrowserID?) -> Void)?
  var reportsActionChanges: Bool { engine?.core.extensionActionChangesSupported ?? false }
  var onExtensionPrompt: (@MainActor (any ExtensionPromptRequest) -> Void)?
  var onPopupRequest: (@MainActor (String, any BrowserHandle, @escaping @MainActor () async -> (any BrowserHandle)?) -> Bool)?
  var onSidePanelRequest: (@MainActor (ExtensionSidePanelRequest) -> Void)?
  var onSidePanelOptionsChange: (@MainActor (_ extensionID: String, _ tab: (any BrowserHandle)?) -> Void)?
  private(set) var passwordSavingControllers: Set<String> = []
  var onPasswordSavingControllersChange: (@MainActor () -> Void)?

  init(engine: CEFBrowserEngine) {
    self.engine = engine
    // Warm up the management page off the launch path; publishes the installed list via onChange.
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      self?.engine?.core.warmUpExtensions()
    }
  }

  var webStoreURL: URL { URL(string: "https://chromewebstore.google.com/category/extensions")! }

  func coreDidChange() {
    guard let core = engine?.core else { return }
    installed = core.installedExtensions.map(Self.info)
    isInstalledListCurrent = core.installedExtensionsListed
    onChange?()
    scheduleIsolatedSync()  // installs / uninstalls reach the isolated profiles even without a scope change
  }

  func passwordSavingControllersDidChange(_ ids: Set<String>) {
    guard ids != passwordSavingControllers else { return }
    passwordSavingControllers = ids
    onPasswordSavingControllersChange?()
  }

  // MARK: Extensions controlling pages (`chrome.debugger`, Chromium patch 0075)

  var reportsDebuggerSessions: Bool { engine?.core.reportsExtensionDebuggers ?? false }
  var onDebuggerAttach: (@MainActor (ExtensionDebuggerSession) -> Bool)?
  var onDebuggerDetach: (@MainActor (_ sessionID: Int) -> Void)?

  func debuggerAttached(_ session: DewExtensionDebuggerSession) -> Bool {
    let browser = session.browserIdentifier
    return onDebuggerAttach?(ExtensionDebuggerSession(id: session.sessionID, extensionID: session.extensionID, name: session.name,
                                                      browser: browser == 0 ? nil : BrowserID(browser),
                                                      targetKind: session.targetKind)) ?? true
  }

  func debuggerDetached(_ sessionID: Int) {
    onDebuggerDetach?(sessionID)
  }

  @discardableResult func detachDebugger(_ sessionID: Int) -> Bool {
    engine?.core.detachExtensionDebugger(sessionID) ?? false
  }

  /// Another account's profiles: nothing listed or synced for the last one's stays, and the new one's list is read.
  func profilesDidSwitch() {
    installed = []
    isInstalledListCurrent = false
    isolatedSyncReports = [:]
    lastIsolatedRequest = [:]
    forcedIsolatedProfiles = []
    isolatedRetries = [:]
    isolatedSyncsPerProfile = [:]
    engine?.core.warmUpExtensions()
  }

  // MARK: Isolated profiles (workspaces with separate cookies)

  var isolatedProfileExtensions: (@MainActor (String) -> Set<String>)? {
    didSet { scheduleIsolatedSync() }
  }

  /// Last sync report per isolated profile id, and the number of finished syncs (diagnostics / tests).
  private(set) var isolatedSyncReports: [String: [String]] = [:]
  private(set) var isolatedSyncCount = 0
  /// What was last sent per profile (active ids + shared ids): identical requests are skipped.
  private var lastIsolatedRequest: [String: (active: Set<String>, shared: Set<String>)] = [:]
  private var isolatedSyncScheduled = false
  private var forcedIsolatedProfiles: Set<String> = []
  /// Failed syncs in a row per profile and the extensions they asked for (each retry waits longer; asking for another set
  /// starts over); cleared by one that worked.
  private var isolatedRetries: [String: (attempts: Int, active: Set<String>)] = [:]
  /// Waits before retrying a profile's failed sync (a Web Store install that didn't go through, a page not ready).
  static let isolatedRetryDelays: [UInt64] = [5, 30, 120, 600]

  func isolatedProfileExtensionsDidChange() { scheduleIsolatedSync() }

  /// The profile's Chromium profile loaded (first page of that workspace, or launch): always sync it once.
  func isolatedProfileDidLoad(_ id: String) {
    forcedIsolatedProfiles.insert(id)
    scheduleIsolatedSync()
  }

  /// A page's own Web Store install in the profile, mirrored into the shared profile: the profile has it without a sync,
  /// so its next sync runs even when it asks for what the last one sent. Its uninstall right after the mirror (in the
  /// same coalesced burst) asked for exactly the request before the install, was skipped, and the copy stayed until the
  /// 30-minute recheck (isoext-page-behind-setup).
  func isolatedProfileChangedByPage(_ id: String) {
    forcedIsolatedProfiles.insert(id)
    scheduleIsolatedSync()
  }

  private func scheduleIsolatedSync() {
    guard !isolatedSyncScheduled else { return }
    isolatedSyncScheduled = true
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 400_000_000)  // coalesce bursts (install + scope + settings save)
      self?.isolatedSyncScheduled = false
      self?.runIsolatedSyncs()
    }
  }

  /// A profile's sync didn't work: it's tried again on its own after a while, not only at the next scope change or
  /// launch (an extension added to all workspaces stayed missing in another profile's workspaces until then).
  private func retryIsolatedSync(_ id: String, active: Set<String>) {
    let attempt = isolatedRetries[id].flatMap { $0.active == active ? $0.attempts : nil } ?? 0
    guard attempt < Self.isolatedRetryDelays.count else { return }
    isolatedRetries[id] = (attempt + 1, active)
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: Self.isolatedRetryDelays[attempt] * 1_000_000_000)
      // Not when it worked meanwhile, failed again (that one waits on its own) or the account changed.
      guard let self, let now = self.isolatedRetries[id], now.attempts == attempt + 1, now.active == active else { return }
      self.forcedIsolatedProfiles.insert(id)
      self.scheduleIsolatedSync()
    }
  }

  /// A sync report line saying something wasn't done (a retry may get it done). A copy kept off for new permissions is
  /// one: the shared copy may reach that version, or be accepted, after the sync.
  static func isFailedSyncLine(_ line: String) -> Bool {
    ["failed", "FAILED", "unavailable", "not available", "not ready", "not installed", "STILL INSTALLED", "no manifest",
     "directory unknown", "error:", "asks for new permissions"].contains { line.contains($0) }
  }

  /// A profile's copies update from the store on their own, and one asking for new permissions is turned off by Chrome
  /// with nothing telling Dew: each loaded profile is checked again this long after its last sync.
  static let isolatedRecheckDelay: UInt64 = 30 * 60
  private var isolatedSyncsPerProfile: [String: Int] = [:]

  private func scheduleIsolatedRecheck(_ id: String) {
    let count = isolatedSyncsPerProfile[id, default: 0]
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: Self.isolatedRecheckDelay * 1_000_000_000)
      // Not when it synced again meanwhile (that one schedules its own) or the account changed.
      guard let self, self.isolatedSyncsPerProfile[id] == count, self.engine?.core.loadedIsolatedProfileIDs.contains(id) == true else { return }
      self.forcedIsolatedProfiles.insert(id)
      self.scheduleIsolatedSync()
    }
  }

  private func runIsolatedSyncs() {
    guard let core = engine?.core, let desired = isolatedProfileExtensions else { return }
    // Before the shared profile's first listing the app knows no extension yet: a sync then switched every extension
    // of the loaded profiles off, and on again once the list came (each launch). The listing schedules the sync.
    guard core.installedExtensionsListed else { return }
    // Versions and new-permission states too: an extension the user accepted, or that updated, syncs its copies again.
    let sharedIDs = Set(core.installedExtensions.map { "\($0.identifier)@\($0.version)\($0.needsPermissionApproval ? "!" : "")" })
    for id in core.loadedIsolatedProfileIDs {
      let active = desired(id)
      let forced = forcedIsolatedProfiles.remove(id) != nil
      if !forced, let last = lastIsolatedRequest[id], last.active == active, last.shared == sharedIDs { continue }
      lastIsolatedRequest[id] = (active, sharedIDs)
      core.syncExtensions(ofIsolatedProfile: id, activeIDs: active) { [weak self] report in
        guard let self else { return }
        self.isolatedSyncReports[id] = report
        self.isolatedSyncCount += 1
        self.isolatedSyncsPerProfile[id, default: 0] += 1
        self.scheduleIsolatedRecheck(id)
        // Something didn't work (network, page not ready): the same request is sent again, at the next trigger or the retry.
        if report.contains(where: Self.isFailedSyncLine) {
          self.lastIsolatedRequest[id] = nil
          self.retryIsolatedSync(id, active: active)
        } else {
          self.isolatedRetries[id] = nil
        }
      }
    }
  }

  /// Extensions installed in an isolated profile (tests / diagnostics).
  func extensions(inIsolatedProfile id: String) async -> [ExtensionInfo]? {
    guard let core = engine?.core else { return nil }
    return await withCheckedContinuation { (c: CheckedContinuation<[ExtensionInfo]?, Never>) in
      core.extensions(ofIsolatedProfile: id) { list, _ in c.resume(returning: list?.map(Self.info)) }
    }
  }

  func deliverInstallRequest(_ request: DewExtensionInstallRequest) {
    if let onInstallRequest {
      onInstallRequest(CEFExtensionInstallRequest(core: request))
    } else {
      // Nobody to ask is a no: Chrome's own confirmation (patch 0032) and a private page's install, which Chrome never
      // confirms (the engine installs it into the shared profile itself), both come here.
      request.respondInstall(false)
    }
  }

  func deliverExtensionPrompt(_ prompt: DewExtensionPrompt) {
    if let onExtensionPrompt {
      onExtensionPrompt(CEFExtensionPromptRequest(core: prompt))
    } else {
      prompt.respondAllow(false)  // nobody to ask: the extension hears "no"
    }
  }

  static func info(_ e: DewExtensionInfo) -> ExtensionInfo {
    ExtensionInfo(id: e.identifier, name: e.name, version: e.version, description: e.extensionDescription, isEnabled: e.enabled,
                  iconPNG: e.iconPNG, hasPopup: e.hasPopup, optionsURL: e.optionsURL, homepageURL: e.homepageURL,
                  isUnpacked: e.unpacked, permissions: e.permissions,
                  newPermissions: e.needsPermissionApproval ? e.addedPermissions : nil,
                  apiPermissions: e.apiPermissions, hostPermissions: e.hostPermissions, permissionsKnown: e.permissionsKnown)
  }

  func refresh() async {
    guard let core = engine?.core else { return }
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in core.refreshExtensions { c.resume() } }
    let before = installed
    installed = core.installedExtensions.map(Self.info)
    // A change Chrome's state events didn't bring (they can arrive before Chrome's listing has it, e.g. an update's new
    // permissions): the app hears it too.
    if installed != before { onChange?() }
  }

  func evaluateInManagementPage(_ script: String) async throws -> String? {
    guard let core = engine?.core else { throw DeveloperDiagnosticsUnavailable() }
    let (json, error) = await withCheckedContinuation { (c: CheckedContinuation<(String?, String?), Never>) in
      core.evaluate(inExtensionManagement: script) { j, e in c.resume(returning: (j, e)) }
    }
    if let error { throw ExtensionManagementError(message: error) }
    return json
  }

  struct ExtensionManagementError: Error, CustomStringConvertible { let message: String; var description: String { message } }

  func setEnabled(_ id: String, enabled: Bool) async throws {
    guard let core = engine?.core else { throw EngineError.failed("engine gone") }
    let error: String? = await withCheckedContinuation { c in core.setExtension(id, enabled: enabled) { c.resume(returning: $0) } }
    if let error { throw EngineError.failed(error) }
    await refresh()
    onChange?()
  }

  func acceptNewPermissions(_ id: String, version: String?) async throws {
    guard let core = engine?.core else { throw EngineError.failed("engine gone") }
    let error: String? = await withCheckedContinuation { c in
      core.acceptNewPermissions(ofExtension: id, version: version) { c.resume(returning: $0) }
    }
    if let error { throw EngineError.failed(error) }
    await refresh()
    onChange?()
  }

  func uninstall(_ id: String) async throws {
    guard let core = engine?.core else { throw EngineError.failed("engine gone") }
    let error: String? = await withCheckedContinuation { c in core.uninstallExtension(id) { c.resume(returning: $0) } }
    if let error { throw EngineError.failed(error) }
    await refresh()
    onChange?()
  }

  func installFromWebStore(_ id: String, manifest: String, name: String) async -> (installed: Bool, result: String) {
    guard let core = engine?.core else { return (false, "engine gone") }
    let answer: (Bool, String) = await withCheckedContinuation { c in
      core.installWebStoreExtension(id, manifest: manifest, name: name) { c.resume(returning: ($0, $1)) }
    }
    await refresh()
    onChange?()
    return answer
  }

  func profileFolder(for profile: ProfileKind) async -> URL? {
    guard let core = engine?.core else { return nil }
    let (kind, id) = CEFBrowserEngine.coreProfile(profile)
    let path: String? = await withCheckedContinuation { c in core.profileFolder(kind: kind, profileID: id) { c.resume(returning: $0) } }
    return path.map { URL(fileURLWithPath: $0, isDirectory: true) }
  }

  func loadUnpacked(at url: URL) async throws -> String {
    guard let core = engine?.core else { throw EngineError.failed("engine gone") }
    let (id, error): (String?, String?) = await withCheckedContinuation { c in
      core.loadUnpackedExtension(atPath: url.path) { i, e in c.resume(returning: (i, e)) }
    }
    if id == nil, error == DewThemesNotSupported { throw ThemeNotSupportedError() }
    guard let id else { throw EngineError.failed(error ?? "load failed") }
    await refresh()
    onChange?()
    return id
  }

  func actionState(_ id: String, for tab: any BrowserHandle) -> ExtensionActionState? {
    guard let core = engine?.core, let h = tab as? CEFBrowserHandle, let s = core.actionState(forExtension: id, tab: h.core) else { return nil }
    return ExtensionActionState(title: s.title, iconPNG: s.iconPNG, badgeText: s.badgeText,
                                badgeBackground: s.badgeBackground.flatMap(CEFBrowserHandle.rgba),
                                badgeTextColor: s.badgeTextColor.flatMap(CEFBrowserHandle.rgba), iconIsDynamic: s.iconIsDynamic,
                                hasPopup: s.hasPopup, isEnabled: s.enabled)
  }

  var keyBindingsRevision: Int { Int(engine?.core.extensionKeyBindingsRevision ?? 0) }

  func actionShortcuts(for tab: any BrowserHandle) -> [ExtensionActionShortcut] {
    guard let core = engine?.core, let h = tab as? CEFBrowserHandle else { return [] }
    let entries = core.extensionKeyBindings(forTab: h.core).compactMap { binding -> ExtensionActionShortcut.BindingEntry? in
      guard let key = binding["key"], let id = binding["extension"], let command = binding["command"] else { return nil }
      return ExtensionActionShortcut.BindingEntry(key: key, extensionID: id, commandName: command)
    }
    return ExtensionActionShortcut.actionShortcuts(from: entries)
  }

  /// Patch 0013: an extension's action state changed on a page (its CEF browser id) or for every page (0).
  func actionDidChange(_ id: String, browser: Int) {
    onActionChange?(id, browser == 0 ? nil : BrowserID(browser))
  }

  func openAction(_ id: String, for tab: any BrowserHandle, presentation: ExtensionPopupPresentation) async throws -> (any BrowserHandle)? {
    switch presentation {
    case .native:
      // CDP Extensions.triggerAction crashes the browser process without a toolbar extensions container.
      throw EngineError.unsupported("native action popups are disabled (Chromium crashes without a toolbar); use .hosted")
    case .hosted:
      guard let engine, let h = tab as? CEFBrowserHandle else { throw EngineError.failed("engine gone") }
      let (popup, error): (DewBrowser?, String?) = await withCheckedContinuation { c in
        engine.core.openHostedExtensionPopup(id, forTab: h.core) { p, e in c.resume(returning: (p, e)) }
      }
      if popup == nil && error == nil { return nil }  // the action ran without a popup (action.onClicked)
      guard let popup else { throw EngineError.failed(error ?? "popup failed") }
      return engine.handle(for: popup)
    }
  }

  /// `chrome.action.openPopup()` (Chromium patch 0017): the app decides, and opens it through `open`.
  func deliverPopupRequest(_ id: String, tab: DewBrowser,
                           open: @escaping (@escaping (DewBrowser?, String?) -> Void) -> Void) -> Bool {
    guard let engine, let onPopupRequest, let handle = engine.existingHandle(for: tab) else { return false }
    return onPopupRequest(id, handle) { [weak engine] in
      let (popup, error): (DewBrowser?, String?) = await withCheckedContinuation { c in
        open { p, e in c.resume(returning: (p, e)) }
      }
      _ = error  // logged by the engine
      guard let popup, let engine else { return nil }
      return engine.handle(for: popup)
    }
  }

  // MARK: Side panels (Chromium patch 0014)

  var supportsSidePanels: Bool { engine?.core.extensionSidePanelsSupported ?? false }

  func sidePanelLookup(_ id: String, for tab: any BrowserHandle) -> ExtensionSidePanelLookup {
    guard let core = engine?.core, core.extensionSidePanelsSupported, let h = tab as? CEFBrowserHandle else { return .none }
    guard let panel = core.sidePanel(forExtension: id, tab: h.core) else { return .unknown }
    guard let url = panel.url else { return .none }
    return .panel(ExtensionSidePanelOptions(url: url, isPageSpecific: panel.pageSpecific, isAllowedHere: panel.allowedHere))
  }

  func sidePanelOpensOnAction(_ id: String, for tab: any BrowserHandle) -> Bool {
    guard let core = engine?.core, let h = tab as? CEFBrowserHandle else { return false }
    return core.sidePanelOpensOnAction(forExtension: id, tab: h.core)
  }

  func openSidePanel(_ id: String, url: URL, for tab: any BrowserHandle) async throws -> any BrowserHandle {
    guard let engine, let h = tab as? CEFBrowserHandle else { throw EngineError.failed("engine gone") }
    let (panel, error): (DewBrowser?, String?) = await withCheckedContinuation { c in
      engine.core.openHostedExtensionSidePanel(id, url: url, forTab: h.core) { p, e in c.resume(returning: (p, e)) }
    }
    guard let panel else { throw EngineError.failed(error ?? "side panel failed") }
    return engine.handle(for: panel)
  }

  func sidePanelDidChange(_ id: String, url: URL, for tab: any BrowserHandle, isPageSpecific: Bool, opened: Bool) {
    guard let core = engine?.core, let h = tab as? CEFBrowserHandle else { return }
    core.extensionSidePanel(id, url: url, forTab: h.core, pageSpecific: isPageSpecific, didOpen: opened)
  }

  func deliverSidePanelRequest(_ request: Int, extensionID: String, tab: DewBrowser, scope: Int) {
    guard let engine, let onSidePanelRequest else { return }
    let kind: ExtensionSidePanelRequest.Kind = request == 2 ? .close : request == 1 ? .open : .toggle
    let scope: ExtensionSidePanelRequest.Scope = scope == 1 ? .page : scope == 2 ? .window : .fromOptions
    onSidePanelRequest(ExtensionSidePanelRequest(kind: kind, extensionID: extensionID, tab: engine.handle(for: tab), scope: scope))
  }

  func deliverSidePanelOptionsChange(_ extensionID: String, tab: DewBrowser?) {
    guard let engine, let onSidePanelOptionsChange else { return }
    onSidePanelOptionsChange(extensionID, tab.flatMap { engine.existingHandle(for: $0) })
  }
}
