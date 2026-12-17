import AppKit
import DewCore
import os

/// Dew's import log, every source's: counts, sizes and outcomes only, each marked public (never a name, address, path,
/// what's in an extension's data or an error's text). Each import ends with its `ImportLogSummary` line.
let importLog = Logger(subsystem: "com.dewbrowser.macos", category: "import")

/// The engine and the Chrome Web Store behind an import's installs (`ImportExtensionInstaller`).
@MainActor
final class EngineWebStoreInstaller: WebStoreInstalling {
  let controller: any ExtensionsController
  /// The engine's Chromium version: the store hands out the package for it.
  let chromeVersion: String

  init(controller: any ExtensionsController, engineDescription: String?) {
    self.controller = controller
    chromeVersion = engineDescription.flatMap(WebStoreManifest.chromeVersion(fromEngineDescription:))
      ?? WebStoreManifest.fallbackChromeVersion
  }

  func install(_ id: String, manifest: String, name: String) async -> (installed: Bool, result: String) {
    await controller.installFromWebStore(id, manifest: manifest, name: name)
  }

  func currentManifest(_ id: String) async -> WebStoreManifest.Lookup {
    await WebStoreManifest.fetch(id, chromeVersion: chromeVersion)
  }

  func isInstalled(_ id: String) async -> Bool {
    await controller.refresh()
    return controller.installed.contains { $0.id == id }
  }

  func permissionWarnings(forManifest manifest: String) async -> [String]? {
    ExtensionPermissionMessages.lines(forManifest: manifest)
  }
}

/// Dew's "<name> asks for more" prompt for an imported extension whose current version asks for more than the person's
/// copy did: Allow installs it, Deny (Esc, a click outside) leaves it out.
@MainActor
final class ImportApprovalRequest: ExtensionPromptRequest {
  let kind = ExtensionPromptKind.permissions
  let extensionID: String?
  let extensionName: String
  let lines: [String]
  let iconFile: URL?
  var message: String? { lines.isEmpty ? "Its current version asks for new permissions." : "Its current version asks to:" }
  var onEnd: (@MainActor () -> Void)?
  private var answer: (@MainActor (Bool) -> Void)?

  init(_ ext: ImportedExtension, lines: [String], answer: @escaping @MainActor (Bool) -> Void) {
    extensionID = ext.id
    extensionName = ext.name
    self.lines = lines
    iconFile = ext.iconFile
    self.answer = answer
  }

  func respond(allow: Bool) {
    answer?(allow)
    answer = nil
  }
}

extension ImportSystem {
  /// The import's extensions install by themselves, on in every workspace (off when they were off in the other browser),
  /// one at a time behind whatever is on screen; `flow.installer` has each one's state for the list and the setup's row.
  /// A password manager or ad blocker becomes Dew's default while Dew's own is. What the store's current version asks
  /// for beyond the person's copy waits for Dew's prompt, which shows once the import is out of the way.
  func installExtensions(_ flow: ImportFlow) {
    guard flow.installer == nil, !flow.extensions.isEmpty else { return }
    guard let extensions = commands.extensions else {
      // No extensions system (tests without one): the old path, their store pages.
      for (index, item) in flow.extensions.enumerated() { context.openWebStorePage(item.id, switchToTab: index == 0) }
      return
    }
    flow.installer = startInstalls(flow.extensions, extensions: extensions, flow: flow)
  }

  /// Dew quit while an import's extensions were still installing (`PendingExtensionInstalls`): the ones left install
  /// behind the window as they would have, with the same toast at the end. Only for the account they were for: another
  /// account's services starting drops the record.
  func resumeExtensionInstalls() {
    let record = PendingExtensionInstalls.load(from: defaults)
    let current = record.map { isCurrent($0) } ?? false
    sweepExtensionData(keep: current ? Set(record!.items.flatMap { $0.data ?? [] }.map(\.folder)) : [])
    guard let record else { return }
    guard current else { return PendingExtensionInstalls.clear(in: defaults) }  // another account's, or a week old
    guard let extensions = commands.extensions, resumedInstaller == nil else { return }
    for item in record.items where item.defaultPick { extensions.pendingDefaultIDs.insert(item.id) }
    resumedInstaller = startInstalls(record.items.map(\.ext), extensions: extensions, flow: nil)
  }

  /// What puts the extensions' own data in their profiles, and takes it out (`ImportExtensionDataSeeder`).
  func extensionDataSeeder(_ extensions: ExtensionsSystem) -> ImportExtensionDataSeeder {
    ImportExtensionDataSeeder(account: accountKey, defaults: defaults,
                              profileFolder: { [weak extensions] profile in await extensions?.controller.profileFolder(for: profile) },
                              installedInShared: { [weak extensions] id in extensions?.controller.installed.contains { $0.id == id } ?? false })
  }

  /// At launch: seeded data of extensions that never came, and staging no pending install needs
  /// (`ImportExtensionDataSeeder.sweep`), once Chrome's extension list is known (an installed one's data never goes).
  private func sweepExtensionData(keep: Set<URL>) {
    guard let extensions = commands.extensions else { return }
    let seeder = extensionDataSeeder(extensions)
    let root = dataDirectory.map(ImportExtensionDataSeeder.stagingRoot(in:))
    guard !seeder.records.isEmpty || root.map({ FileManager.default.fileExists(atPath: $0.path) }) == true else { return }
    Task { @MainActor [weak extensions] in
      for _ in 0..<120 {
        guard let extensions else { return }
        if extensions.controller.isInstalledListCurrent { break }
        try? await Task.sleep(for: .milliseconds(500))
      }
      guard let extensions, extensions.controller.isInstalledListCurrent, self.accountIsOpen else { return }
      seeder.sweep(stagingRoot: root, keep: keep)
    }
  }

  /// The extensions `resumeExtensionInstalls` will install (Dew's own ad blocker waits for an imported uBO Lite among them).
  var extensionsToResume: [ImportedExtension] {
    guard let record = PendingExtensionInstalls.load(from: defaults), isCurrent(record) else { return [] }
    return record.items.map(\.ext)
  }

  private func isCurrent(_ record: PendingExtensionInstalls) -> Bool {
    record.account == accountKey && !record.items.isEmpty && Date().timeIntervalSince(record.date) < 7 * 86_400
  }

  private func startInstalls(_ list: [ImportedExtension], extensions: ExtensionsSystem, flow: ImportFlow?) -> ImportExtensionInstaller {
    let store = webStore ?? EngineWebStoreInstaller(controller: extensions.controller, engineDescription: engine?.versionDescription)
    let installer = ImportExtensionInstaller(extensions: list, store: store)
    let seeder = extensionDataSeeder(extensions)
    // uBlock Origin Lite turned on in the other browser keeps the ad blocker on (`ExtensionsModel.importBrings`).
    extensions.model.importBrings(list, fresh: flow != nil)
    // What's left is written down as it goes, for a quit mid-way (`resumeExtensionInstalls`).
    let note = { [weak self, weak installer, weak extensions] in
      guard let self, let installer else { return }
      // Cut off by an account switch: never resumed (for this account or the next).
      if let reason = installer.stopReason, reason.hasPrefix("account") {
        return PendingExtensionInstalls.clear(in: self.defaults, account: self.accountKey)
      }
      PendingExtensionInstalls.note(installer.unfinished, account: self.accountKey,
                                    defaultPicks: extensions?.pendingDefaultIDs ?? [], in: self.defaults)
    }
    installer.willInstall = { [weak extensions] ext in
      defer { note() }
      extensions?.importedInstalls[ext.id] = .init(dataCameOver: !ext.data.isEmpty, endedAt: nil)
      return extensions?.expectImportedInstall(ext) ?? ext.isEnabled
    }
    // Its own data from the other browser goes in first, so its first run finds it.
    installer.prepare = { ext in
      guard !ext.data.isEmpty else { return }
      let results = await seeder.seed(ext)
      let line = results.map { "seeded=\($0.seeded.count) skipped=\($0.skipped.count) failed=\($0.failed.count)" }.joined(separator: "; ")
      importLog.info("extension data \(ext.id, privacy: .public): \(line, privacy: .public)")
    }
    installer.didInstall = { [weak extensions] ext in
      extensions?.importedInstalls[ext.id]?.endedAt = Date()
      seeder.added(ext)
      extensions?.adoptImportedDefault(ext)
      note()
    }
    // Its store page opened: it lands as the import said (on, or off) whether it's late or the person adds it there,
    // announced, since that's the person's own Add. Otherwise a later install of it is an ordinary one.
    installer.didNotInstall = { [weak extensions, weak installer] ext, storePage in
      extensions?.importedInstalls[ext.id]?.endedAt = Date()
      // Its data by why it didn't come (cut off by a quit or the account closing: kept for the resumed run).
      seeder.notAdded(ext, state: installer?.items.first { $0.id == ext.id }?.state ?? .declined)
      if storePage {
        extensions?.expectImportedInstall(ext, announce: true)
      } else {
        extensions?.model.cancelExpectedInstall(ext.id)
      }
      // Cut off by a quit: the next launch installs it, so the ad blocker keeps waiting for that copy.
      if installer?.resumesLater != true { extensions?.importedAdBlockerDidNotLand(ext) }
      note()
    }
    installer.openStorePage = { [weak self] id in self?.context.openWebStorePage(id, switchToTab: false) }
    installer.askApproval = { [weak self, weak flow, weak extensions] ext, lines in
      guard let self, let extensions, await self.waitUntilPromptCanShow(flow) else { return false }
      return await withCheckedContinuation { continuation in
        extensions.presentExtensionPrompt(ImportApprovalRequest(ext, lines: lines) { continuation.resume(returning: $0) })
      }
    }
    installer.onFinished = { [weak self, weak flow, weak installer] in
      guard let self, let installer else { return }
      PendingExtensionInstalls.clear(in: self.defaults, account: self.accountKey)
      self.extensionsDidFinish(installer, flow: flow)
      if self.resumedInstaller === installer { self.resumedInstaller = nil }
    }
    note()
    Task { @MainActor in await installer.run() }
    return installer
  }

  /// Dew's prompt waits for the import (its list, the setup) and any other modal to be gone.
  /// A resumed run (no flow) waits for the setup too: its installs go on behind it, its prompt and toast don't show over
  /// it. False once the account's data closed: nothing of it shows any more.
  private func waitUntilPromptCanShow(_ flow: ImportFlow?) async -> Bool {
    while true {
      guard accountIsOpen else { return false }
      let importShowing = flow.map { $0.inline ? $0.isHostShowing() : isShowingFlow($0) } ?? setupIsShowing()
      if env.modals.modal == nil, !importShowing { return true }
      try? await Task.sleep(for: .milliseconds(300))
    }
  }

  /// This account's data is still open (a switch or sign-out closes it: `AccountScopedEngine`).
  var accountIsOpen: Bool {
    guard let engine else { return false }
    return (engine as? AccountScopedEngine)?.isOpen ?? true
  }

  /// All of them tried: when the summary isn't on screen to say it, a toast does (the setup's only when some didn't come).
  private func extensionsDidFinish(_ installer: ImportExtensionInstaller, flow: ImportFlow?) {
    guard accountIsOpen else { return }
    if installer.total == 0 || (installer.addedCount == 0 && installer.notAdded.isEmpty) {
      return
    }
    if let flow, flow.stage == .finished, isShowingFlow(flow) { return }
    let notAdded = installer.notAdded
    if flow?.inline == true && notAdded.isEmpty { return }
    if flow == nil, setupIsShowing() {
      // Resumed after a quit mid-setup: the toast waits for the setup to be done.
      Task { @MainActor [weak self, weak installer] in
        while let self, self.accountIsOpen, self.setupIsShowing() { try? await Task.sleep(for: .seconds(1)) }
        guard let self, let installer, self.accountIsOpen else { return }
        self.showExtensionsToast(installer)
      }
      return
    }
    flow?.didToastExtensions = true
    showExtensionsToast(installer)
  }

  /// Surfaces extension install results (including Web Store fallbacks) that completed while "All moved in" was open.
  func postFinishedExtensionsToastIfNeeded(_ flow: ImportFlow) {
    guard accountIsOpen, !flow.didToastExtensions, let installer = flow.installer,
          installer.isFinished, installer.stopReason == nil else { return }
    guard installer.total > 0, installer.addedCount > 0 || !installer.notAdded.isEmpty else { return }
    flow.didToastExtensions = true
    showExtensionsToast(installer)
  }

  private func showExtensionsToast(_ installer: ImportExtensionInstaller) {
    let notAdded = installer.notAdded
    let added = installer.addedCount
    context.dismissToast(id: "browserImport.extensions")
    context.showToast(ToastRequest(
      id: "browserImport.extensions",
      title: added == 0 ? "Couldn't add your extensions" : "Added \(added) extension\(added == 1 ? "" : "s")",
      subtitle: Self.notAddedText(notAdded), icon: added == 0 ? "exclamationmark.triangle.fill" : "puzzlepiece.extension.fill",
      importance: notAdded.isEmpty ? .normal : .critical, sentiment: added == 0 ? .negative : .positive))
  }

  /// "Opened in the Chrome Web Store: A and B." (`notAdded`: only those whose store page opened)
  static func notAddedText(_ items: [ImportExtensionInstaller.Item]) -> String? {
    let names = items.filter { $0.state == .storePage }.map(\.ext.name)
    return names.isEmpty ? nil : "Opened in the Chrome Web Store: \(names.formatted(.list(type: .and)))."
  }
}

extension ExtensionsSystem {
  /// Where an imported extension lands: on in every workspace, or off when it was off in the other browser, with no "New
  /// extension!" popover for each. The password manager / ad blocker already picked as Dew's (onboarding's Preferences)
  /// finishes its own setup instead (pinned, on everywhere). Returns whether it lands on.
  @discardableResult
  func expectImportedInstall(_ ext: ImportedExtension, announce: Bool = false) -> Bool {
    if pendingDefaultIDs.contains(ext.id) || currentPasswordManager == ext.id || currentAdBlocker == ext.id {
      model.expectInstall(ext.id, scope: .global)
      return true
    }
    model.expectInstall(ext.id, scope: ext.isEnabled ? .global : .disabled, announce: announce)
    return ext.isEnabled
  }

  /// An imported password manager / ad blocker becomes Dew's while Dew's own is (as the old import did): pinned and on
  /// everywhere. One that was off in the other browser stays an ordinary, off extension.
  func adoptImportedDefault(_ ext: ImportedExtension) {
    guard ext.isEnabled else { return }
    if model.info(ext.id) == nil { model.reloadInstalled() }
    guard model.info(ext.id) != nil else { return } // never the store page from here
    // (Not over another one picked in Setup that's still waiting for its install, nor one that fills only through a Mac
    // app this Mac lacks, `listedOnlyWithApp`: Dew Keychain keeps filling.)
    let needsItsApp = ExtensionDefaults.passwordManagers.first { $0.id == ext.id && $0.listedOnlyWithApp }.map { desktopApp(for: $0) == nil } ?? false
    if ExtensionDefaults.isPasswordManager(ext.id), !needsItsApp, currentPasswordManager == ExtensionDefaults.builtIn,
       model.pendingDefaults[.passwordManager].map({ $0 == ext.id }) ?? true {
      setDefaultPasswordManager(ext.id)
    } else if ExtensionDefaults.isAdBlocker(ext.id), currentAdBlocker == ExtensionDefaults.builtIn,
              model.pendingDefaults[.adBlocker].map({ $0 == ext.id }) ?? true {
      setDefaultAdBlocker(ext.id)
    }
  }
}

/// An import's extensions still to install when Dew quits (`ImportSystem.resumeExtensionInstalls`): each one's copy,
/// where it lands, and whether it's the password manager / ad blocker picked as Dew's. In the Mac's profile settings,
/// with the account they were for (another account's services drop it); dropped once they're all tried.
struct PendingExtensionInstalls: Codable, Equatable {
  struct Item: Codable, Equatable {
    var id: String
    var name: String
    var iconPath: String?
    var manifest: String?
    var isEnabled: Bool
    var defaultPick: Bool
    /// Its own data, staged (`ImportedExtension.data`); nil in records from before.
    var data: [ImportedExtensionData]?

    var ext: ImportedExtension {
      var ext = ImportedExtension(id: id, name: name, iconFile: iconPath.map { URL(fileURLWithPath: $0) }, manifest: manifest, isEnabled: isEnabled)
      ext.data = data ?? []
      return ext
    }
  }

  var account: String
  var items: [Item]
  var date: Date

  static let key = "browserImport.pendingExtensions"

  @MainActor static func note(_ unfinished: [ImportExtensionInstaller.Item], account: String, defaultPicks: Set<String>,
                              in defaults: UserDefaults) {
    guard !unfinished.isEmpty else { return clear(in: defaults, account: account) }
    let items = unfinished.map {
      Item(id: $0.ext.id, name: $0.ext.name, iconPath: $0.ext.iconFile?.path, manifest: $0.ext.manifest,
           isEnabled: $0.ext.isEnabled, defaultPick: defaultPicks.contains($0.ext.id), data: $0.ext.data.isEmpty ? nil : $0.ext.data)
    }
    let record = PendingExtensionInstalls(account: account, items: items, date: Date())
    if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: key) }
  }

  static func load(from defaults: UserDefaults) -> PendingExtensionInstalls? {
    defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(PendingExtensionInstalls.self, from: $0) }
  }

  static func clear(in defaults: UserDefaults) { defaults.removeObject(forKey: key) }

  /// Only that account's: one install run ending late never drops another's record.
  static func clear(in defaults: UserDefaults, account: String) {
    if load(from: defaults)?.account == account { clear(in: defaults) }
  }
}
