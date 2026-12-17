import AppKit
import CryptoKit
import DewCore
import Foundation
import ObjectiveC
import OSLog
import WebKit

private let extLog = Logger(subsystem: "com.dewbrowser.macos", category: "extensions-webkit")

// MARK: - Prompt & Install Request Implementations

@MainActor
final class WebKitSimpleInstallRequest: ExtensionInstallRequest {
  let extensionID: String
  let name: String
  let iconPNG: Data?
  let permissions: [String]
  private var responder: ((Bool) -> Void)?

  init(
    extensionID: String,
    name: String,
    iconPNG: Data?,
    permissions: [String],
    onRespond: @escaping @MainActor (Bool) -> Void
  ) {
    self.extensionID = extensionID
    self.name = name
    self.iconPNG = iconPNG
    self.permissions = permissions
    self.responder = onRespond
  }

  func respond(install: Bool) {
    let fn = responder
    responder = nil
    fn?(install)
  }
}

@MainActor
final class WebKitSimplePromptRequest: ExtensionPromptRequest {
  let kind: ExtensionPromptKind
  let extensionID: String?
  let extensionName: String
  let lines: [String]
  let message: String?
  var onEnd: (@MainActor () -> Void)?
  private var responder: ((Bool) -> Void)?

  init(
    kind: ExtensionPromptKind,
    extensionID: String?,
    extensionName: String,
    lines: [String],
    message: String?,
    onRespond: @escaping @MainActor (Bool) -> Void
  ) {
    self.kind = kind
    self.extensionID = extensionID
    self.extensionName = extensionName
    self.lines = lines
    self.message = message
    self.responder = onRespond
  }

  func respond(allow: Bool) {
    let fn = responder
    responder = nil
    fn?(allow)
  }
}

// MARK: - Chrome Web Store Bridge Handler

@MainActor
final class DewWebStoreBridgeHandler: NSObject, WKScriptMessageHandler {
  private static var associatedKey: UInt8 = 0
  private weak var engine: WebKitBrowserEngine?

  static func attach(engine: WebKitBrowserEngine, to controller: WKUserContentController) {
    if objc_getAssociatedObject(controller, &associatedKey) != nil { return }
    let handler = DewWebStoreBridgeHandler(engine: engine)
    objc_setAssociatedObject(controller, &associatedKey, handler, .OBJC_ASSOCIATION_RETAIN)
    let script = WKUserScript(
      source: ChromeCompatScript.webStorePageScript,
      injectionTime: .atDocumentEnd,
      forMainFrameOnly: true
    )
    controller.addUserScript(script)
    controller.add(handler, name: ChromeCompatScript.webStoreHandlerName)
  }

  init(engine: WebKitBrowserEngine) {
    self.engine = engine
  }

  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let body = message.body as? [String: Any],
          (body["action"] as? String) == "install",
          let id = body["id"] as? String,
          ChromeExtensionID.isValid(id),
          let extensions = engine?.extensions else { return }
    let fallbackName = (body["name"] as? String) ?? id
    if #available(macOS 15.4, *), let sessionExt = extensions as? SessionExtensions {
      Task { @MainActor in
        await sessionExt.handleWebStorePageInstallClick(id: id, displayName: fallbackName)
      }
    }
  }
}

// MARK: - AdBlock WKContentRuleList Compiler

@available(macOS 15.4, *)
@MainActor
private final class AdBlockRuleListManager {
  struct CompiledSet {
    var versionKey: String
    var ruleLists: [WKContentRuleList]
  }

  private var compiledByExt: [String: CompiledSet] = [:]
  private var dynamicRulesByExt: [String: [[String: Any]]] = [:]
  private var dynamicRuleKeysByExt: [String: Set<String>] = [:]
  private var dynamicHostBlocksByExt: [String: Set<String>] = [:]
  private var dynamicCompileTasks: [String: Task<Void, Never>] = [:]
  private var staticCompileTasks: [String: Task<Void, Never>] = [:]

  func allActiveLists(allowedExtensionIDs: Set<String>?) -> [WKContentRuleList] {
    var out: [WKContentRuleList] = []
    for (extID, set) in compiledByExt {
      if let allowedExtensionIDs, !allowedExtensionIDs.contains(extID) { continue }
      out.append(contentsOf: set.ruleLists)
    }
    return out
  }

  func lists(for extID: String) -> [WKContentRuleList] {
    compiledByExt[extID]?.ruleLists ?? []
  }

  func removeLists(for extID: String, on pages: [WebKitBrowserHandle]) {
    staticCompileTasks[extID]?.cancel()
    staticCompileTasks.removeValue(forKey: extID)
    dynamicCompileTasks[extID]?.cancel()
    dynamicCompileTasks.removeValue(forKey: extID)
    let removed = compiledByExt.removeValue(forKey: extID)?.ruleLists ?? []
    dynamicRulesByExt.removeValue(forKey: extID)
    dynamicRuleKeysByExt.removeValue(forKey: extID)
    dynamicHostBlocksByExt.removeValue(forKey: extID)
    guard !removed.isEmpty else { return }
    for page in pages {
      let ucc = page.webView.configuration.userContentController
      for list in removed { ucc.remove(list) }
    }
  }

  private struct CachedRuleManifest: Codable {
    let versionKey: String
    let identifiers: [String]
  }

  func ensureStaticRules(
    for extID: String,
    version: String,
    stagedDir: URL,
    onReady: @escaping @MainActor ([WKContentRuleList]) -> Void
  ) {
    let versionKey = "\(extID)|\(version)"
    if compiledByExt[extID]?.versionKey == versionKey, !(compiledByExt[extID]?.ruleLists.isEmpty ?? true) {
      onReady(compiledByExt[extID]!.ruleLists)
      return
    }
    staticCompileTasks[extID]?.cancel()
    staticCompileTasks[extID] = Task { @MainActor [weak self] in
      guard let self else { return }
      let store = WKContentRuleListStore.default()
      let manifestFile = stagedDir.deletingLastPathComponent().appendingPathComponent(".dew-rulelist-ids.json")

      // Fast warm-launch path: look up previously compiled rule-list IDs directly without re-parsing EasyList.
      if let data = try? Data(contentsOf: manifestFile),
         let cachedMeta = try? JSONDecoder().decode(CachedRuleManifest.self, from: data),
         cachedMeta.versionKey == versionKey,
         !cachedMeta.identifiers.isEmpty,
         let store {
        var loaded: [WKContentRuleList] = []
        for id in cachedMeta.identifiers {
          if let list = try? await store.contentRuleList(forIdentifier: id) {
            loaded.append(list)
          }
        }
        if loaded.count == cachedMeta.identifiers.count, !Task.isCancelled {
          let dynamicLists = self.compiledByExt[extID]?.ruleLists.filter { $0.identifier.contains(".dynamic") } ?? []
          self.compiledByExt[extID] = CompiledSet(versionKey: versionKey, ruleLists: loaded + dynamicLists)
          onReady(loaded + dynamicLists)
          return
        }
      }

      let chunkPayloads: [Data] = await Task.detached(priority: .utility) {
        let texts = AdBlockRuleConverter.collectDefaultFilterTexts(in: stagedDir)
        guard !texts.isEmpty else { return [] }
        return AdBlockRuleConverter.compileContentBlockerChunks(fromFilterTexts: texts)
      }.value

      guard !Task.isCancelled, !chunkPayloads.isEmpty else { return }
      var lists: [WKContentRuleList] = []
      for (idx, chunk) in chunkPayloads.enumerated() {
        let identifier = "dew.ext.v2.\(extID).static.\(idx).v.\(version)"
        if let cached = try? await store?.contentRuleList(forIdentifier: identifier) {
          lists.append(cached)
          continue
        }
        let compiled = await Self.compileResilient(identifier: identifier, jsonData: chunk, store: store)
        lists.append(contentsOf: compiled)
      }
      guard !Task.isCancelled else { return }
      extLog.info("Compiled \(lists.count) content rule list(s) for extension \(extID, privacy: .public)")
      if !lists.isEmpty, let encoded = try? JSONEncoder().encode(CachedRuleManifest(versionKey: versionKey, identifiers: lists.map(\.identifier))) {
        try? encoded.write(to: manifestFile, options: .atomic)
      }
      let dynamicLists = self.compiledByExt[extID]?.ruleLists.filter { $0.identifier.contains(".dynamic") } ?? []
      self.compiledByExt[extID] = CompiledSet(versionKey: versionKey, ruleLists: lists + dynamicLists)
      onReady(lists + dynamicLists)
    }
  }

  func recordDynamicBlockRule(
    urlString: String,
    initiator: String?,
    extID: String,
    onReady: @escaping @MainActor ([WKContentRuleList], [WKContentRuleList]) -> Void
  ) {
    guard let parsed = URL(string: urlString), let host = parsed.host?.lowercased(), !host.isEmpty else { return }
    let initHost = initiator.flatMap { URL(string: $0)?.host?.lowercased() }
    let dedupeKey = "\(host)\(parsed.path)|\(initHost ?? "")"
    var seen = dynamicRuleKeysByExt[extID] ?? []
    guard seen.insert(dedupeKey).inserted else { return }
    dynamicRuleKeysByExt[extID] = seen

    var hostSet = dynamicHostBlocksByExt[extID] ?? []
    // Track exact URL host matches only when full-URL or path-less host blocks are flagged cleanly.
    if parsed.path.isEmpty || parsed.path == "/" {
      hostSet.insert(host)
      dynamicHostBlocksByExt[extID] = hostSet
    }

    guard let ruleObj = AdBlockRuleConverter.dynamicURLRuleJSON(
      urlString: urlString,
      initiatorHost: initHost,
      isThirdParty: initHost != nil && initHost != host,
      isAllow: false
    ) else { return }

    var arr = dynamicRulesByExt[extID] ?? []
    arr.append(ruleObj)
    if arr.count > 5000 { arr.removeFirst(arr.count - 5000) }
    dynamicRulesByExt[extID] = arr

    dynamicCompileTasks[extID]?.cancel()
    dynamicCompileTasks[extID] = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 200_000_000)
      guard let self, !Task.isCancelled,
            let current = self.dynamicRulesByExt[extID],
            let data = try? JSONSerialization.data(withJSONObject: current),
            let json = String(data: data, encoding: .utf8),
            let store = WKContentRuleListStore.default() else { return }
      let identifier = "dew.ext.\(extID).dynamic"
      guard let compiled = try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) else {
        return
      }
      guard !Task.isCancelled else { return }
      let oldDynamic = self.compiledByExt[extID]?.ruleLists.filter { $0.identifier == identifier } ?? []
      let statics = self.compiledByExt[extID]?.ruleLists.filter { $0.identifier != identifier } ?? []
      self.compiledByExt[extID] = CompiledSet(
        versionKey: self.compiledByExt[extID]?.versionKey ?? extID,
        ruleLists: statics + [compiled]
      )
      onReady(oldDynamic, [compiled])
    }
  }

  func shouldBlockDynamicNavigation(url: URL, documentURL: URL?, enabledIDs: Set<String>) -> Bool {
    guard let host = url.host?.lowercased(), host != documentURL?.host?.lowercased() else { return false }
    for extID in enabledIDs {
      if let blocked = dynamicHostBlocksByExt[extID], blocked.contains(host) {
        return true
      }
    }
    return false
  }

  /// Compiles a JSON rule chunk; if any single rule causes a compile failure, binary-splits recursively so
  /// all valid rules succeed and invalid individual rules are skipped without spoiling the filter list.
  private static func compileResilient(
    identifier: String,
    jsonData: Data,
    store: WKContentRuleListStore?,
    depth: Int = 0
  ) async -> [WKContentRuleList] {
    guard let store, let jsonString = String(data: jsonData, encoding: .utf8) else { return [] }
    do {
      if let compiled = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: jsonString) {
        return [compiled]
      }
      return []
    } catch {
      guard let array = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]], array.count > 1, depth < 14 else {
        return []
      }
      let mid = array.count / 2
      let left = Array(array[..<mid])
      let right = Array(array[mid...])
      var results: [WKContentRuleList] = []
      if let ld = try? JSONSerialization.data(withJSONObject: left) {
        results.append(contentsOf: await compileResilient(identifier: "\(identifier).L\(depth)", jsonData: ld, store: store, depth: depth + 1))
      }
      if let rd = try? JSONSerialization.data(withJSONObject: right) {
        results.append(contentsOf: await compileResilient(identifier: "\(identifier).R\(depth)", jsonData: rd, store: store, depth: depth + 1))
      }
      return results
    }
  }
}

// MARK: - Fallback Controller (macOS < 15.4)

@MainActor
class WebKitNoExtensions: NSObject, ExtensionsController {
  var installed: [ExtensionInfo] { [] }
  var isInstalledListCurrent: Bool { true }
  var onChange: (@MainActor () -> Void)?
  var onInstallRequest: (@MainActor (any ExtensionInstallRequest) -> Void)?
  var onExtensionPrompt: (@MainActor (any ExtensionPromptRequest) -> Void)?
  var onPopupRequest: (@MainActor (String, any BrowserHandle, @escaping @MainActor () async -> (any BrowserHandle)?) -> Bool)?
  var isolatedProfileExtensions: (@MainActor (String) -> Set<String>)?
  var onActionChange: (@MainActor (String, BrowserID?) -> Void)?
  var onPasswordSavingControllersChange: (@MainActor () -> Void)?
  var onSidePanelRequest: (@MainActor (ExtensionSidePanelRequest) -> Void)?
  var onSidePanelOptionsChange: (@MainActor (String, (any BrowserHandle)?) -> Void)?
  var webStoreURL: URL { URL(string: "https://chromewebstore.google.com/category/extensions")! }
  var reportsActionChanges: Bool { false }
  var supportsSidePanels: Bool { false }
  var passwordSavingControllers: Set<String> { [] }
  var keyBindingsRevision: Int { 0 }

  func refresh() async {}
  func setEnabled(_ id: String, enabled: Bool) async throws {}
  func acceptNewPermissions(_ id: String, version: String?) async throws {}
  func uninstall(_ id: String) async throws {}
  func loadUnpacked(at url: URL) async throws -> String {
    throw NSError(domain: "Dew.WebKit", code: 1, userInfo: [NSLocalizedDescriptionKey: "Extensions require macOS 15.4 or later."])
  }
  func actionState(_ id: String, for tab: any BrowserHandle) -> ExtensionActionState? { nil }
  func actionShortcuts(for tab: any BrowserHandle) -> [ExtensionActionShortcut] { [] }
  func openAction(_ id: String, for tab: any BrowserHandle, presentation: ExtensionPopupPresentation) async throws -> (any BrowserHandle)? { nil }
  func installFromWebStore(_ id: String, manifest: String, name: String) async -> (installed: Bool, result: String) {
    (false, "Extensions require macOS 15.4 or later.")
  }
  func profileFolder(for profile: ProfileKind) async -> URL? { nil }
  func isolatedProfileExtensionsDidChange() {}
  func sidePanelLookup(_ id: String, for tab: any BrowserHandle) -> ExtensionSidePanelLookup { .none }
  func sidePanelOpensOnAction(_ id: String, for tab: any BrowserHandle) -> Bool { false }
  func openSidePanel(_ id: String, url: URL, for tab: any BrowserHandle) async throws -> any BrowserHandle {
    throw SidePanelsUnavailable()
  }
  func sidePanelDidChange(_ id: String, url: URL, for tab: any BrowserHandle, isPageSpecific: Bool, opened: Bool) {}
}

// MARK: - Full macOS 15.4+ WebKit Extension Controller

@available(macOS 15.4, *)
@MainActor
final class SessionExtensions: WebKitNoExtensions, WKWebExtensionControllerDelegate {
  private static var customSchemesRegistered = false

  private(set) var controller = WKWebExtensionController()
  private var isolatedControllers: [String: WKWebExtensionController] = [:]
  private var contexts: [String: WKWebExtensionContext] = [:]
  private var isolatedContexts: [String: [String: WKWebExtensionContext]] = [:]
  private var metadataByID: [String: ChromeExtensionMetadata] = [:]
  private var cachedInstalled: [ExtensionInfo] = []
  private var listCurrent = false
  private var badgeTextColors: [String: RGBA] = [:]
  private var root: URL?
  private var profileID: UUID?
  private var keyBindingsRev = 0
  private var restorationTask: Task<Void, Never>?

  weak var host: WebKitExtensionHost?
  weak var engine: WebKitBrowserEngine?
  private lazy var bridge = WebKitCompatBridge(extensions: self)
  private let adBlocker = AdBlockRuleListManager()

  override init() {
    super.init()
    Self.registerCustomSchemesOnce()
    controller.delegate = self
  }

  private static func registerCustomSchemesOnce() {
    guard !customSchemesRegistered else { return }
    customSchemesRegistered = true
    WKWebExtension.MatchPattern.registerCustomURLScheme("chrome-extension")
    WKWebExtension.MatchPattern.registerCustomURLScheme("ws")
    WKWebExtension.MatchPattern.registerCustomURLScheme("wss")
  }

  var allControllers: [WKWebExtensionController] {
    [controller] + Array(isolatedControllers.values)
  }

  func controller(for profile: ProfileKind) -> WKWebExtensionController {
    if case .isolated(let id) = profile {
      return ensureIsolatedController(for: id)
    }
    return controller
  }

  func metadata(for id: String) -> ChromeExtensionMetadata? {
    metadataByID[id]
  }

  func context(for id: String) -> WKWebExtensionContext? {
    contexts[id]
  }

  // MARK: Overrides

  override var installed: [ExtensionInfo] { cachedInstalled }
  override var isInstalledListCurrent: Bool { listCurrent }
  override var reportsActionChanges: Bool { true }
  override var supportsSidePanels: Bool { true }
  override var passwordSavingControllers: Set<String> { bridge.passwordSavingControllers }
  override var keyBindingsRevision: Int { keyBindingsRev }

  // MARK: Lifecycle

  func start(root: URL, profile: UUID) {
    guard self.root != root || self.profileID != profile else { return }
    reset()
    self.root = root
    self.profileID = profile
    let config = WKWebExtensionController.Configuration(identifier: profile)
    if let ds = engine?.store(for: .shared) {
      config.defaultWebsiteDataStore = ds
    }
    let newController = WKWebExtensionController(configuration: config)
    newController.delegate = self
    self.controller = newController
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    restorationTask = Task { @MainActor [weak self] in
      await self?.restoreStoredExtensions()
    }
  }

  func reset() {
    restorationTask?.cancel()
    restorationTask = nil
    for id in Array(contexts.keys) {
      if let ctx = contexts.removeValue(forKey: id) {
        try? controller.unload(ctx)
      }
      bridge.extensionUnloaded(id)
    }
    for (profileKey, ctrl) in isolatedControllers {
      for ctx in isolatedContexts[profileKey]?.values ?? Dictionary<String, WKWebExtensionContext>().values {
        try? ctrl.unload(ctx)
      }
    }
    isolatedControllers.removeAll()
    isolatedContexts.removeAll()
    metadataByID.removeAll()
    badgeTextColors.removeAll()
    cachedInstalled = []
    listCurrent = false
    root = nil
    profileID = nil
    onChange?()
  }

  override func refresh() async {
    rebuildInstalledList()
    onChange?()
  }

  // MARK: Extension Installation & Management

  override func loadUnpacked(at url: URL) async throws -> String {
    guard let root else {
      throw ChromeExtensionPackageError("Extension storage unavailable")
    }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
      throw ChromeExtensionPackageError("Choose the folder, .zip, or .crx extension package")
    }
    let staged = try ChromeExtensionPackager.stagePackage(
      at: url,
      into: root,
      preferredID: nil,
      isUnpacked: isDir.boolValue,
      installedFromWebStore: false,
      isEnabled: true
    )
    try await activateStagedExtension(staged.metadata, stagedDir: staged.stagedDirectory)
    rebuildInstalledList()
    onChange?()
    bridge.pushEvent("managementInstalled", args: [staged.id])
    return staged.id
  }

  override func installFromWebStore(_ id: String, manifest: String, name: String) async -> (installed: Bool, result: String) {
    guard let root else { return (false, "Extension storage unavailable") }
    guard ChromeExtensionID.isValid(id) else { return (false, "Invalid extension id") }
    guard let packageData = await Self.fetchCRXPackageData(for: id) else {
      return (false, "Could not download extension package from Chrome Web Store")
    }
    let tmpCRX = root.appendingPathComponent(".cws-\(id)-\(UUID().uuidString).crx")
    defer { try? FileManager.default.removeItem(at: tmpCRX) }
    do {
      try packageData.write(to: tmpCRX)
      let staged = try ChromeExtensionPackager.stagePackage(
        at: tmpCRX,
        into: root,
        preferredID: id,
        isUnpacked: false,
        installedFromWebStore: true,
        isEnabled: true
      )
      try await activateStagedExtension(staged.metadata, stagedDir: staged.stagedDirectory)
      rebuildInstalledList()
      onChange?()
      bridge.pushEvent("managementInstalled", args: [staged.id])
      return (true, "")
    } catch {
      return (false, error.localizedDescription)
    }
  }

  func handleWebStorePageInstallClick(id: String, displayName: String) async {
    guard let packageData = await Self.fetchCRXPackageData(for: id) else {
      host?.activeAppState?.toasts.post(Toast(title: "Download failed", text: "Couldn't download \(displayName) from Chrome Web Store.", icon: "exclamationmark.triangle.fill"))
      return
    }
    let manifestStr = (try? WebStoreManifest.manifest(fromPackage: packageData)) ?? "{}"
    let parsedManifest = (try? JSONSerialization.jsonObject(with: Data(manifestStr.utf8)) as? [String: Any]) ?? [:]
    let extName = (parsedManifest["name"] as? String).flatMap { $0.hasPrefix("__MSG_") ? nil : $0 } ?? displayName
    let permissions = ExtensionPermissionMessages.lines(forManifest: manifestStr)
    let iconPNG = Self.extractIconFromPackageData(packageData)

    let shouldInstall: Bool
    if let onInstallRequest {
      shouldInstall = await withCheckedContinuation { cont in
        onInstallRequest(WebKitSimpleInstallRequest(
          extensionID: id,
          name: extName,
          iconPNG: iconPNG,
          permissions: permissions
        ) { install in
          cont.resume(returning: install)
        })
      }
    } else {
      shouldInstall = true
    }

    guard shouldInstall, let root else { return }
    let tmpCRX = root.appendingPathComponent(".cws-ui-\(id)-\(UUID().uuidString).crx")
    defer { try? FileManager.default.removeItem(at: tmpCRX) }
    do {
      try packageData.write(to: tmpCRX)
      let staged = try ChromeExtensionPackager.stagePackage(
        at: tmpCRX,
        into: root,
        preferredID: id,
        isUnpacked: false,
        installedFromWebStore: true,
        isEnabled: true
      )
      try await activateStagedExtension(staged.metadata, stagedDir: staged.stagedDirectory)
      rebuildInstalledList()
      onChange?()
      bridge.pushEvent("managementInstalled", args: [staged.id])
    } catch {
      extLog.error("Web Store install failed for \(id): \(error.localizedDescription)")
    }
  }

  override func setEnabled(_ id: String, enabled: Bool) async throws {
    guard let root, var meta = metadataByID[id] else { return }
    meta.isEnabled = enabled
    metadataByID[id] = meta
    try ChromeExtensionPackager.saveMetadata(meta, to: root.appendingPathComponent(id, isDirectory: true))

    if enabled {
      let stagedDir = root.appendingPathComponent("\(id)/source", isDirectory: true)
      try await activateStagedExtension(meta, stagedDir: stagedDir)
      bridge.pushEvent("managementEnabled", args: [id])
    } else {
      if let ctx = contexts.removeValue(forKey: id) {
        try? controller.unload(ctx)
      }
      adBlocker.removeLists(for: id, on: engine?.livePages ?? [])
      bridge.extensionUnloaded(id)
      bridge.pushEvent("managementDisabled", args: [id])
    }
    syncIsolatedProfiles()
    rebuildInstalledList()
    keyBindingsRev += 1
    onChange?()
    onActionChange?(id, nil)
  }

  override func acceptNewPermissions(_ id: String, version: String?) async throws {
    try await setEnabled(id, enabled: true)
  }

  override func uninstall(_ id: String) async throws {
    if let ctx = contexts.removeValue(forKey: id) {
      try? controller.unload(ctx)
    }
    for (profileKey, var map) in isolatedContexts {
      if let ctx = map.removeValue(forKey: id), let ctrl = isolatedControllers[profileKey] {
        try? ctrl.unload(ctx)
        isolatedContexts[profileKey] = map
      }
    }
    adBlocker.removeLists(for: id, on: engine?.livePages ?? [])
    bridge.extensionUnloaded(id)
    metadataByID.removeValue(forKey: id)
    if let root {
      try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
    }
    rebuildInstalledList()
    keyBindingsRev += 1
    onChange?()
    bridge.pushEvent("managementUninstalled", args: [id])
  }

  override func isolatedProfileExtensionsDidChange() {
    syncIsolatedProfiles()
  }

  override func profileFolder(for profile: ProfileKind) async -> URL? {
    root
  }

  // MARK: Actions & Popups

  override func actionState(_ id: String, for tab: any BrowserHandle) -> ExtensionActionState? {
    guard let meta = metadataByID[id], meta.isEnabled, meta.actionType != nil else { return nil }
    let ctrl = controller(for: tab.profile)
    let ctx = contexts[id] ?? ctrl.extensionContexts.first(where: { $0.uniqueIdentifier == id })
    guard let ctx else { return nil }
    let wkTab = host?.tabAdapter(for: tab)
    let action = ctx.action(for: wkTab)
    let image = action?.icon(for: CGSize(width: 32, height: 32)) ?? ctx.webExtension.actionIcon(for: CGSize(width: 32, height: 32))
    let iconPNG = image.flatMap(Self.pngData(from:))
    let badgeText = action?.badgeText ?? ""
    let title = action?.label ?? meta.actionDefaultTitle ?? meta.name
    let presentsPopup = action?.presentsPopup ?? (meta.actionDefaultPopup != nil)
    let isEnabled = action?.isEnabled ?? true
    let tabUUID = host?.runtime.tab(for: tab)?.id
    let textColor = badgeTextColor(forExtension: id, tabID: tabUUID)
    return ExtensionActionState(
      title: title,
      iconPNG: iconPNG,
      badgeText: badgeText,
      badgeBackground: nil,
      badgeTextColor: textColor,
      iconIsDynamic: true,
      hasPopup: presentsPopup,
      isEnabled: isEnabled
    )
  }

  override func openAction(
    _ id: String,
    for tab: any BrowserHandle,
    presentation: ExtensionPopupPresentation
  ) async throws -> (any BrowserHandle)? {
    let ctrl = controller(for: tab.profile)
    let ctx = contexts[id] ?? ctrl.extensionContexts.first(where: { $0.uniqueIdentifier == id })
    guard let ctx else { return nil }
    let wkTab = host?.tabAdapter(for: tab)
    if let wkTab { ctx.userGesturePerformed(in: wkTab) }
    guard let action = ctx.action(for: wkTab) else { return nil }
    action.hasUnreadBadgeText = false

    guard action.presentsPopup else {
      ctx.performAction(for: wkTab)
      return nil
    }
    guard let popupWebView = action.popupWebView, let engine else {
      ctx.performAction(for: wkTab)
      return nil
    }
    let handleID = engine.allocateBrowserID()
    return WebKitExtensionPageHandle(id: handleID, profile: tab.profile, webView: popupWebView) {
      action.closePopup()
    }
  }

  override func actionShortcuts(for tab: any BrowserHandle) -> [ExtensionActionShortcut] {
    var result: [ExtensionActionShortcut] = []
    let ctrl = controller(for: tab.profile)
    for ctx in ctrl.extensionContexts {
      let id = ctx.uniqueIdentifier
      for cmd in ctx.commands {
        guard ExtensionActionShortcut.actionCommandNames.contains(cmd.id),
              let keyChar = cmd.activationKey?.first else { continue }
        var mods: ShortcutModifiers = []
        let flags = cmd.modifierFlags
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.shift) { mods.insert(.shift) }
        guard !mods.isEmpty else { continue }
        let shortcut = Shortcut(Character(String(keyChar).lowercased()), mods)
        result.append(ExtensionActionShortcut(extensionID: id, shortcut: shortcut))
      }
    }
    return result.sorted { $0.extensionID < $1.extensionID }
  }

  func performNonActionCommand(for event: NSEvent, profile: ProfileKind) -> Bool {
    let ctrl = controller(for: profile)
    for ctx in ctrl.extensionContexts {
      if let cmd = ctx.command(for: event),
         !ExtensionActionShortcut.actionCommandNames.contains(cmd.id) {
        if ctx.performCommand(for: event) {
          return true
        }
      }
    }
    return false
  }

  func menuItems(for handle: WebKitBrowserHandle) -> [NSMenuItem] {
    guard let host else { return [] }
    let wkTab = host.tabAdapter(for: handle)
    let ctrl = controller(for: handle.profile)
    var items: [NSMenuItem] = []
    for ctx in ctrl.extensionContexts {
      if handle.profile.isIncognito && !ctx.hasAccessToPrivateData { continue }
      items.append(contentsOf: ctx.menuItems(for: wkTab))
    }
    return items
  }

  // MARK: Side Panels

  override func sidePanelLookup(_ id: String, for tab: any BrowserHandle) -> ExtensionSidePanelLookup {
    bridge.resolvedSidePanelLookup(id, for: tab)
  }

  override func sidePanelOpensOnAction(_ id: String, for tab: any BrowserHandle) -> Bool {
    bridge.sidePanelOpensOnAction(id)
  }

  override func openSidePanel(_ id: String, url: URL, for tab: any BrowserHandle) async throws -> any BrowserHandle {
    guard let engine, let ctx = contexts[id], let cfg = ctx.webViewConfiguration else {
      throw SidePanelsUnavailable()
    }
    let handleID = engine.allocateBrowserID()
    let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 360, height: 600), configuration: cfg)
    let handle = WebKitExtensionPageHandle(id: handleID, profile: tab.profile, webView: webView)
    handle.load(url)
    return handle
  }

  override func sidePanelDidChange(_ id: String, url: URL, for tab: any BrowserHandle, isPageSpecific: Bool, opened: Bool) {
    let eventName = opened ? "sidePanelOpened" : "sidePanelClosed"
    var info: [String: Any] = ["path": url.path]
    if let tabUUID = host?.runtime.tab(for: tab)?.id {
      info["tabId"] = tabUUID.uuidString
    }
    bridge.pushEvent(eventName, args: [info], to: id)
  }

  // MARK: Configuration, Content Rules, Dynamic Filtering

  func configurationForExtensionURL(_ url: URL, profile: ProfileKind) -> WKWebViewConfiguration? {
    let scheme = url.scheme?.lowercased()
    guard scheme == "chrome-extension" || scheme == "webkit-extension" else { return nil }
    let ctrl = controller(for: profile)
    if let ctx = ctrl.extensionContext(for: url) {
      return ctx.webViewConfiguration
    }
    if let hostID = url.host?.lowercased(), let ctx = contexts[hostID] {
      return ctx.webViewConfiguration
    }
    return nil
  }

  func installActiveContentRuleLists(on userContentController: WKUserContentController, profile: ProfileKind) {
    let allowed: Set<String>?
    if case .isolated(let isoID) = profile {
      allowed = isolatedProfileExtensions?(isoID)
    } else if profile.isIncognito {
      allowed = Set(contexts.values.filter(\.hasAccessToPrivateData).map(\.uniqueIdentifier))
    } else {
      allowed = nil
    }
    for list in adBlocker.allActiveLists(allowedExtensionIDs: allowed) {
      userContentController.add(list)
    }
  }

  func shouldBlockNavigation(url: URL, documentURL: URL?, profile: ProfileKind) -> Bool {
    let enabledIDs: Set<String>
    if case .isolated(let isoID) = profile {
      enabledIDs = isolatedProfileExtensions?(isoID) ?? []
    } else if profile.isIncognito {
      enabledIDs = Set(contexts.values.filter(\.hasAccessToPrivateData).map(\.uniqueIdentifier))
    } else {
      enabledIDs = Set(contexts.keys)
    }
    return adBlocker.shouldBlockDynamicNavigation(url: url, documentURL: documentURL, enabledIDs: enabledIDs)
  }

  func recordDynamicBlockRule(urlString: String, initiator: String?, for extID: String) {
    adBlocker.recordDynamicBlockRule(urlString: urlString, initiator: initiator, extID: extID) { [weak self] oldLists, newLists in
      self?.swapContentRuleListsOnLivePages(extID: extID, removing: oldLists, adding: newLists)
    }
  }

  func setBadgeTextColor(_ color: RGBA?, forExtension extID: String, tabID: UUID?) {
    let key = "\(extID)|\(tabID?.uuidString ?? "default")"
    if let color {
      badgeTextColors[key] = color
    } else {
      badgeTextColors.removeValue(forKey: key)
    }
    let browserID = tabID.flatMap { host?.runtime.browser(forTabID: $0)?.id }
    onActionChange?(extID, browserID)
  }

  func badgeTextColor(forExtension extID: String, tabID: UUID?) -> RGBA? {
    if let tabID, let exact = badgeTextColors["\(extID)|\(tabID.uuidString)"] {
      return exact
    }
    return badgeTextColors["\(extID)|default"]
  }

  // MARK: WKWebExtensionControllerDelegate

  func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor extensionContext: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
    host?.openWindows(for: extensionContext) ?? []
  }

  func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor extensionContext: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
    host?.focusedWindow(for: extensionContext)
  }

  func webExtensionController(
    _ controller: WKWebExtensionController,
    openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
    for extensionContext: WKWebExtensionContext,
    completionHandler: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void
  ) {
    guard let host else {
      completionHandler(nil, ChromeExtensionPackageError("Window host unavailable"))
      return
    }
    let win = host.openNewWindow(configuration: configuration, context: extensionContext)
    completionHandler(win, nil)
  }

  func webExtensionController(
    _ controller: WKWebExtensionController,
    openNewTabUsing configuration: WKWebExtension.TabConfiguration,
    for extensionContext: WKWebExtensionContext,
    completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void
  ) {
    guard let host else {
      completionHandler(nil, ChromeExtensionPackageError("Tab host unavailable"))
      return
    }
    let tab = host.openNewTab(configuration: configuration, context: extensionContext)
    completionHandler(tab, nil)
  }

  func webExtensionController(
    _ controller: WKWebExtensionController,
    openOptionsPageFor extensionContext: WKWebExtensionContext,
    completionHandler: @escaping ((any Error)?) -> Void
  ) {
    guard let url = extensionContext.optionsPageURL, let host,
          let app = host.activeAppState,
          let tab = host.actions.createTab(in: app.currentWorkspace, url: url, switchToTab: true) else {
      completionHandler(nil)
      return
    }
    host.noteTabOpened(tab)
    host.noteTabActivated(tab, previous: nil)
    completionHandler(nil)
  }

  func webExtensionController(
    _ controller: WKWebExtensionController,
    promptForPermissions permissions: Set<WKWebExtension.Permission>,
    in tab: (any WKWebExtensionTab)?,
    for extensionContext: WKWebExtensionContext,
    completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
  ) {
    let fakeManifestData = try? JSONSerialization.data(withJSONObject: ["permissions": permissions.map(\.rawValue)])
    let fakeManifestStr = fakeManifestData.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    let parsedLines = ExtensionPermissionMessages.lines(forManifest: fakeManifestStr)
    let lines = parsedLines.isEmpty ? permissions.map { "Access \($0.rawValue)" } : parsedLines
    guard let onExtensionPrompt else {
      completionHandler(permissions, nil)
      return
    }
    let id = extensionContext.uniqueIdentifier
    let name = metadataByID[id]?.name ?? extensionContext.webExtension.displayName ?? id
    onExtensionPrompt(WebKitSimplePromptRequest(
      kind: .permissions,
      extensionID: id,
      extensionName: name,
      lines: lines,
      message: nil
    ) { allow in
      completionHandler(allow ? permissions : [], nil)
    })
  }

  func webExtensionController(
    _ controller: WKWebExtensionController,
    promptForPermissionToAccess urls: Set<URL>,
    in tab: (any WKWebExtensionTab)?,
    for extensionContext: WKWebExtensionContext,
    completionHandler: @escaping (Set<URL>, Date?) -> Void
  ) {
    guard let onExtensionPrompt else {
      completionHandler(urls, nil)
      return
    }
    let id = extensionContext.uniqueIdentifier
    let name = metadataByID[id]?.name ?? extensionContext.webExtension.displayName ?? id
    let hosts = urls.compactMap(\.host).sorted()
    let lines = hosts.isEmpty ? ["Access requested websites"] : ["Read and change your data on " + hosts.joined(separator: ", ")]
    onExtensionPrompt(WebKitSimplePromptRequest(
      kind: .permissions,
      extensionID: id,
      extensionName: name,
      lines: lines,
      message: nil
    ) { allow in
      completionHandler(allow ? urls : [], nil)
    })
  }

  func webExtensionController(
    _ controller: WKWebExtensionController,
    promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
    in tab: (any WKWebExtensionTab)?,
    for extensionContext: WKWebExtensionContext,
    completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
  ) {
    guard let onExtensionPrompt else {
      completionHandler(matchPatterns, nil)
      return
    }
    let id = extensionContext.uniqueIdentifier
    let name = metadataByID[id]?.name ?? extensionContext.webExtension.displayName ?? id
    let strings = matchPatterns.map(\.string).sorted()
    onExtensionPrompt(WebKitSimplePromptRequest(
      kind: .permissions,
      extensionID: id,
      extensionName: name,
      lines: strings,
      message: nil
    ) { allow in
      completionHandler(allow ? matchPatterns : [], nil)
    })
  }

  func webExtensionController(
    _ controller: WKWebExtensionController,
    didUpdate action: WKWebExtension.Action,
    forExtensionContext context: WKWebExtensionContext
  ) {
    let id = context.uniqueIdentifier
    let browserID: BrowserID?
    if let tabAdapter = action.associatedTab as? WebKitExtensionTabAdapter,
       let tab = tabAdapter.tab,
       let handle = host?.runtime.browser(for: tab) {
      browserID = handle.id
    } else if let tabAdapter = action.associatedTab as? WebKitExtensionTabAdapter,
              let handle = tabAdapter.standaloneHandle {
      browserID = handle.id
    } else {
      browserID = nil
    }
    onActionChange?(id, browserID)
  }

  func webExtensionController(
    _ controller: WKWebExtensionController,
    presentActionPopup action: WKWebExtension.Action,
    for context: WKWebExtensionContext,
    completionHandler: @escaping ((any Error)?) -> Void
  ) {
    let id = context.uniqueIdentifier
    guard let engine,
          let app = host?.activeAppState,
          let tab = app.focusedTab,
          let activeHandle = host?.runtime.browser(for: tab),
          let onPopupRequest else {
      completionHandler(ChromeExtensionPackageError("Popup host unavailable"))
      return
    }
    let accepted = onPopupRequest(id, activeHandle) { [weak action] in
      guard let action, let webView = action.popupWebView else { return nil }
      return WebKitExtensionPageHandle(id: engine.allocateBrowserID(), profile: activeHandle.profile, webView: webView) {
        action.closePopup()
      }
    }
    completionHandler(accepted ? nil : ChromeExtensionPackageError("Popup request declined"))
  }

  func webExtensionController(
    _ controller: WKWebExtensionController,
    sendMessage message: Any,
    toApplicationWithIdentifier applicationIdentifier: String?,
    for extensionContext: WKWebExtensionContext,
    replyHandler: @escaping (Any?, (any Error)?) -> Void
  ) {
    bridge.handleSendMessage(
      message,
      toApplicationWithIdentifier: applicationIdentifier,
      for: extensionContext,
      replyHandler: replyHandler
    )
  }

  func webExtensionController(
    _ controller: WKWebExtensionController,
    connectUsing port: WKWebExtension.MessagePort,
    for extensionContext: WKWebExtensionContext,
    completionHandler: @escaping ((any Error)?) -> Void
  ) {
    bridge.handleConnect(using: port, for: extensionContext, completionHandler: completionHandler)
  }

  // MARK: Internal Staging & Loading

  private func restoreStoredExtensions() async {
    guard let root else { return }
    let fm = FileManager.default
    let entries = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []

    // Auto-import any raw `.zip` / `.crx` placed directly in root (keeps `scripts/smoke-webkit.py` fixture working!).
    var activatedIDs: Set<String> = []
    for entry in entries where entry.pathExtension.lowercased() == "zip" || entry.pathExtension.lowercased() == "crx" {
      do {
        let staged = try ChromeExtensionPackager.stagePackage(
          at: entry,
          into: root,
          preferredID: nil,
          isUnpacked: false,
          installedFromWebStore: false,
          isEnabled: true
        )
        try? fm.removeItem(at: entry)
        activatedIDs.insert(staged.id)
        try await activateStagedExtension(staged.metadata, stagedDir: staged.stagedDirectory)
      } catch {
        extLog.error("Failed auto-staging \(entry.lastPathComponent): \(error.localizedDescription)")
      }
    }

    // Load previously staged extension folders (`<root>/<id>/source/` + `.dew-extension-meta.json`).
    let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
    for folder in dirs {
      if activatedIDs.contains(folder.lastPathComponent) { continue }
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { continue }
      let stagedDir = folder.appendingPathComponent("source", isDirectory: true)
      if var meta = ChromeExtensionPackager.loadMetadata(from: folder),
         fm.fileExists(atPath: stagedDir.appendingPathComponent("manifest.json").path) {
        // Re-normalize compat script on upgrade without wiping metadata.
        if let updated = try? ChromeExtensionPackager.normalizeInPlace(
          directory: stagedDir,
          id: meta.id,
          isUnpacked: meta.isUnpacked,
          installedFromWebStore: meta.installedFromWebStore,
          sourcePath: meta.sourcePath,
          isEnabled: meta.isEnabled
        ) {
          meta = updated
        }
        metadataByID[meta.id] = meta
        if meta.isEnabled {
          try? await activateStagedExtension(meta, stagedDir: stagedDir)
        }
      } else if fm.fileExists(atPath: folder.appendingPathComponent("manifest.json").path) {
        // Legacy flat directory in WebExtensions/<folder>/manifest.json -> migrate seamlessly.
        if let staged = try? ChromeExtensionPackager.stagePackage(
          at: folder,
          into: root,
          preferredID: ChromeExtensionID.isValid(folder.lastPathComponent) ? folder.lastPathComponent : nil,
          isUnpacked: true,
          installedFromWebStore: false,
          isEnabled: true
        ) {
          try? fm.removeItem(at: folder)
          try? await activateStagedExtension(staged.metadata, stagedDir: staged.stagedDirectory)
        }
      }
    }

    syncIsolatedProfiles()
    rebuildInstalledList()
    listCurrent = true
    keyBindingsRev += 1
    onChange?()

    // Ensure any initial tab that already committed before restoration finished gets injected scripts / rule lists.
    if !contexts.isEmpty, let pages = engine?.livePages {
      for page in pages where !page.closed && !page.state.isLoading {
        if let url = page.state.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           contexts.values.contains(where: { $0.hasInjectedContent && $0.hasAccess(to: url) }) {
          page.reload(ignoringCache: false)
        }
      }
    }
  }

  private func activateStagedExtension(_ meta: ChromeExtensionMetadata, stagedDir: URL) async throws {
    metadataByID[meta.id] = meta
    guard meta.isEnabled else { return }

    if let old = contexts.removeValue(forKey: meta.id) {
      try? controller.unload(old)
    }

    let ctx = try await makeAndLoadContext(meta: meta, stagedDir: stagedDir, on: controller)
    contexts[meta.id] = ctx
    keyBindingsRev += 1

    // Compile EasyList / uBO content blocking rules natively for MV2 ad blockers!
    if meta.hasWebRequestBlocking {
      adBlocker.ensureStaticRules(for: meta.id, version: meta.version, stagedDir: stagedDir) { [weak self] lists in
        self?.swapContentRuleListsOnLivePages(extID: meta.id, removing: [], adding: lists)
      }
    }
  }

  private func makeAndLoadContext(
    meta: ChromeExtensionMetadata,
    stagedDir: URL,
    on targetController: WKWebExtensionController
  ) async throws -> WKWebExtensionContext {
    let wkExt = try await Self.loadWKWebExtension(at: stagedDir)
    let ctx = WKWebExtensionContext(for: wkExt)
    ctx.uniqueIdentifier = meta.id
    if let customBase = URL(string: "chrome-extension://\(meta.id)/") {
      ctx.baseURL = customBase
    }
    ctx.isInspectable = true
    ctx.hasAccessToPrivateData = meta.incognitoAllowed
    for perm in wkExt.requestedPermissions {
      ctx.setPermissionStatus(.grantedExplicitly, for: perm)
    }
    for pattern in wkExt.allRequestedMatchPatterns {
      ctx.setPermissionStatus(.grantedExplicitly, for: pattern)
    }
    for pattern in wkExt.requestedPermissionMatchPatterns {
      ctx.setPermissionStatus(.grantedExplicitly, for: pattern)
    }
    try targetController.load(ctx)
    if wkExt.hasBackgroundContent {
      Task { @MainActor in
        try? await ctx.loadBackgroundContent()
      }
    }
    return ctx
  }

  private func ensureIsolatedController(for profileID: String) -> WKWebExtensionController {
    if let existing = isolatedControllers[profileID] { return existing }
    let storeUUID = engine?.storeIdentifier(for: .isolated(id: profileID)) ?? UUID()
    let cfg = WKWebExtensionController.Configuration(identifier: storeUUID)
    if let ds = engine?.store(for: .isolated(id: profileID)) {
      cfg.defaultWebsiteDataStore = ds
    }
    let ctrl = WKWebExtensionController(configuration: cfg)
    ctrl.delegate = self
    isolatedControllers[profileID] = ctrl
    return ctrl
  }

  private func syncIsolatedProfiles() {
    guard let resolver = isolatedProfileExtensions, let root else { return }
    for (isoID, ctrl) in isolatedControllers {
      let desired = resolver(isoID)
      var currentMap = isolatedContexts[isoID] ?? [:]
      for (extID, ctx) in currentMap where !desired.contains(extID) || metadataByID[extID]?.isEnabled != true {
        try? ctrl.unload(ctx)
        currentMap.removeValue(forKey: extID)
      }
      isolatedContexts[isoID] = currentMap

      for extID in desired where currentMap[extID] == nil {
        guard let meta = metadataByID[extID], meta.isEnabled else { continue }
        let stagedDir = root.appendingPathComponent("\(extID)/source", isDirectory: true)
        Task { @MainActor [weak self] in
          guard let self,
                let loaded = try? await self.makeAndLoadContext(meta: meta, stagedDir: stagedDir, on: ctrl) else { return }
          var map = self.isolatedContexts[isoID] ?? [:]
          map[extID] = loaded
          self.isolatedContexts[isoID] = map
        }
      }
    }
  }

  private func swapContentRuleListsOnLivePages(
    extID: String,
    removing: [WKContentRuleList],
    adding: [WKContentRuleList]
  ) {
    guard let pages = engine?.livePages else { return }
    let allowedPrivate = contexts[extID]?.hasAccessToPrivateData ?? false
    for page in pages {
      if page.profile.isIncognito && !allowedPrivate { continue }
      if case .isolated(let isoID) = page.profile,
         let allowedSet = isolatedProfileExtensions?(isoID),
         !allowedSet.contains(extID) {
        continue
      }
      let ucc = page.webView.configuration.userContentController
      for old in removing { ucc.remove(old) }
      for list in adding { ucc.add(list) }
    }
  }

  private func rebuildInstalledList() {
    guard let root else {
      cachedInstalled = []
      return
    }
    var list: [ExtensionInfo] = []
    for meta in metadataByID.values.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
      let stagedDir = root.appendingPathComponent("\(meta.id)/source", isDirectory: true)
      let ctx = contexts[meta.id]
      let iconPNG = ChromeExtensionPackager.iconPNGData(for: meta, stagedDir: stagedDir)
      let optionsURL: URL?
      if let url = ctx?.optionsPageURL {
        optionsURL = url
      } else if let rel = meta.optionsPagePath, let base = URL(string: "chrome-extension://\(meta.id)/") {
        optionsURL = URL(string: rel, relativeTo: base)?.absoluteURL
      } else {
        optionsURL = nil
      }
      let info = ExtensionInfo(
        id: meta.id,
        name: meta.name,
        version: meta.version,
        description: meta.description,
        isEnabled: meta.isEnabled,
        iconPNG: iconPNG,
        hasPopup: meta.actionDefaultPopup != nil,
        optionsURL: optionsURL,
        homepageURL: meta.homepageURLString.flatMap(URL.init(string:)),
        isUnpacked: meta.isUnpacked,
        permissions: meta.permissionWarnings,
        newPermissions: nil,
        apiPermissions: meta.originalPermissions,
        hostPermissions: meta.originalHostPermissions,
        permissionsKnown: true
      )
      list.append(info)
    }
    cachedInstalled = list
  }

  // MARK: Static Fetchers & Converters

  private static func loadWKWebExtension(at dir: URL) async throws -> WKWebExtension {
    do {
      return try await WKWebExtension(resourceBaseURL: dir)
    } catch let firstError {
      let manifestURL = dir.appendingPathComponent("manifest.json")
      if let data = try? Data(contentsOf: manifestURL),
         var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
         sanitizeUnrecognizedSchemes(in: &obj),
         let patched = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) {
        try? patched.write(to: manifestURL)
        return try await WKWebExtension(resourceBaseURL: dir)
      }
      throw firstError
    }
  }

  private static func sanitizeUnrecognizedSchemes(in manifest: inout [String: Any]) -> Bool {
    let supportedPrefixes = ["http://", "https://", "ws://", "wss://", "*://", "<all_urls>", "file://"]
    func isSafePattern(_ s: String) -> Bool {
      !s.contains("://") && s != "<all_urls>" ? true : supportedPrefixes.contains { s.lowercased().hasPrefix($0) }
    }
    var changed = false
    for key in ["permissions", "host_permissions", "optional_permissions", "optional_host_permissions"] {
      if let arr = manifest[key] as? [Any] {
        let strs = arr.compactMap { $0 as? String }
        let filtered = strs.filter { !$0.contains("://") || isSafePattern($0) }
        if filtered.count != strs.count {
          manifest[key] = filtered
          changed = true
        }
      }
    }
    if var scripts = manifest["content_scripts"] as? [[String: Any]] {
      for i in scripts.indices {
        if let matches = scripts[i]["matches"] as? [Any] {
          let strs = matches.compactMap { $0 as? String }
          let filtered = strs.filter { isSafePattern($0) }
          if filtered.count != strs.count {
            scripts[i]["matches"] = filtered
            changed = true
          }
        }
      }
      manifest["content_scripts"] = scripts
    }
    return changed
  }

  private static func fetchCRXPackageData(for id: String) async -> Data? {
    // Try current Chromium version (MV3), then Chrome 126 fallback for MV2 extensions still hosted on CWS.
    for ver in [WebStoreManifest.fallbackChromeVersion, "126.0.6478.127"] {
      var req = URLRequest(url: WebStoreManifest.packageURL(id, chromeVersion: ver), timeoutInterval: 60)
      req.cachePolicy = .reloadIgnoringLocalCacheData
      if let (data, resp) = try? await URLSession.shared.data(for: req),
         let http = resp as? HTTPURLResponse,
         http.statusCode == 200,
         !data.isEmpty {
        return data
      }
    }
    return nil
  }

  private static func extractIconFromPackageData(_ data: Data) -> Data? {
    guard let tmpDir = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else {
      return nil
    }
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let file = tmpDir.appendingPathComponent("pkg.crx")
    try? data.write(to: file)
    if let result = try? ChromeExtensionPackager.stagePackage(at: file, into: tmpDir, preferredID: nil, isUnpacked: false, installedFromWebStore: false) {
      return ChromeExtensionPackager.iconPNGData(for: result.metadata, stagedDir: result.stagedDirectory)
    }
    return nil
  }

  private static func pngData(from image: NSImage) -> Data? {
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff) else { return nil }
    return rep.representation(using: .png, properties: [:])
  }
}
