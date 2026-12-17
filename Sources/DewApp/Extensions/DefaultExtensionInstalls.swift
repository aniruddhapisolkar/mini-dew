import Foundation
import DewCore

/// A picked default's extension installs in the background, with nothing opening (`DefaultExtensionInstaller`): Dew's
/// ad blocker, uBlock Origin Lite, and a password manager or ad blocker picked before it's installed. No store page.
///
/// Dew's ad blocker: the setting reads `ExtensionDefaults.builtIn` ("dew") until uBO Lite is in, then uBO Lite's id, so
/// the rest (pins, "Change ad blocker?", the uninstall question) treats it as the extension default it is. It installs
/// when the person leaves Setup's Browse in peace with it on, at the launch of a profile past setup whose setting is
/// "dew", and when someone picks it.
///
/// Another pick not installed yet waits for its install (`ExtensionsModel.pendingDefaults`, kept across launches): the
/// default stays as it was until it's in (Dew Keychain keeps filling), then it takes over, on everywhere and pinned.
///
/// One that doesn't come in (offline, the store or Chrome refusing): the pick stays, Settings says "Not installed yet"
/// with Try again, and the next launch tries once. Setup and the launch stay quiet; a pick in the app gets a toast once
/// it's in, or says it couldn't be.
extension ExtensionsSystem {
  // MARK: Rows

  /// Only once an install was tried this launch: running, or it didn't come in (before the launch's look, or with
  /// nothing tried, the rows say nothing).
  func defaultInstall(_ kind: ExtensionDefaultKind) -> DefaultExtensionInstall? {
    guard let id = waitingID(kind) else { return nil }
    if defaultsAwaitingRemoval.contains(id) { return DefaultExtensionInstall(name: Self.name(id, model: model), isInstalling: true) }
    guard let installer = defaultInstallers[id] else { return nil }
    switch installer.state {
    case .installing: return DefaultExtensionInstall(name: Self.name(id, model: model), isInstalling: true, hasFailed: installer.hasFailed)
    case .failed: return DefaultExtensionInstall(name: Self.name(id, model: model), isInstalling: false, hasFailed: true)
    case .idle, .installed, .declined: return nil
    }
  }

  func retryDefaultInstall(_ kind: ExtensionDefaultKind) {
    guard let id = waitingID(kind) else { return }
    // Dew's own ad blocker: through its own path, which waits for None's uninstall if one still runs.
    if kind == .adBlocker, model.pendingDefaults[.adBlocker] == nil { return installDewAdBlocker(announce: true) }
    installDefaultExtension(id, kind: kind, announce: true)
  }

  /// The extension a pick waits for: one picked before its install, or Dew's own ad blocker while the setting is it.
  func waitingID(_ kind: ExtensionDefaultKind) -> String? {
    if let id = model.pendingDefaults[kind] { return id }
    if kind == .adBlocker, currentAdBlocker == ExtensionDefaults.builtIn { return UBlockOriginLite.id }
    return nil
  }

  // MARK: Installs

  /// Dew's own ad blocker is the pick and isn't the extension yet: uBO Lite becomes it when it's in already (an import
  /// brought it, say), else it installs. `announce`: someone turned it on in the app.
  func installDewAdBlocker(announce: Bool) {
    guard currentAdBlocker == ExtensionDefaults.builtIn, model.pendingDefaults[.adBlocker] == nil else { return }
    // An import's uBO Lite on its way in: that copy becomes it (`adoptImportedDefault`), with the person's settings;
    // Dew's own installs only if it doesn't come (`importedAdBlockerDidNotLand`).
    if model.adBlockerComesWithImport {
      dewAdBlockerWaitsForImport = true
      return
    }
    // Live sync is on and the account's choice hasn't come yet (a new Mac's first sync): it may be another blocker, or
    // none. It installs once they met (`accountExtensionsJoined`), if the choice is still Dew's own.
    if awaitsAccountExtensions() { return }
    // None's uninstall still running: it installs again once that's done.
    if let removal = model.adBlockerRemoval {
      Task { @MainActor [weak self] in
        await removal.value
        self?.installDewAdBlocker(announce: announce)
      }
      return
    }
    installDefaultExtension(UBlockOriginLite.id, kind: .adBlocker, forPick: ExtensionDefaults.builtIn, announce: announce)
  }

  /// The import's uBO Lite didn't come in: Dew's own, asked for meanwhile, installs now.
  func importedAdBlockerDidNotLand(_ ext: ImportedExtension) {
    guard ext.id == UBlockOriginLite.id, model.adBlockerComesWithImport else { return }
    model.importedAdBlockerDidNotLand()
    guard dewAdBlockerWaitsForImport else { return }
    dewAdBlockerWaitsForImport = false
    installDewAdBlocker(announce: false)
  }

  /// Installs `id` for the `kind` pick (`forPick`: Dew's own ad blocker's "dew", else `id`), behind whatever is on
  /// screen: on in every workspace and profile, with no "New extension!" popover. A pick that moves on before it lands
  /// leaves it off, and Dew uninstalls it (`ExtensionsModel.beginSilentInstall`).
  func installDefaultExtension(_ id: String, kind: ExtensionDefaultKind, forPick pick: String? = nil, announce: Bool) {
    guard installsDefaultExtensions else { return }
    // Picked away and back after it landed: its withdrawn copy is on its way out. Installed again once it's gone (if
    // it's still the pick), so the pick doesn't fall back to Dew's own when that uninstall ends.
    if let removal = model.withdrawnRemoval(id) {
      defaultsAwaitingRemoval.insert(id)
      Task { @MainActor [weak self] in
        await removal.value
        guard let self else { return }
        guard waitingID(kind) == id else {
          defaultsAwaitingRemoval.remove(id)
          return
        }
        // The install that brought that copy hasn't reported yet: it would stop this one (one at a time), then land
        // with nothing in, so this one starts once it ends instead (`defaultInstallDidFinish`).
        if defaultInstallers[id]?.state == .installing { return }
        defaultsAwaitingRemoval.remove(id)
        installDefaultExtension(id, kind: kind, forPick: pick, announce: announce)
      }
      return
    }
    if model.info(id) != nil {
      defaultExtensionIsIn(id, kind: kind, announce: false)
      return
    }
    let installer = defaultInstallers[id] ?? makeInstaller(id)
    model.beginSilentInstall(id, kind: kind, forPick: pick ?? id)
    guard installer.state != .installing else { return }
    Task { @MainActor [weak self] in
      let state = await installer.install()
      self?.defaultInstallDidFinish(id, kind: kind, state: state, announce: announce)
    }
  }

  /// The launch's look, once the engine has listed its extensions (`installedDidChange` runs it when it has): Dew's own
  /// ad blocker, and picks still waiting for their install.
  func installDefaultsAtLaunch() {
    defaultsLaunchCheckWaits = true
    runDefaultsLaunchCheckIfReady()
  }

  func runDefaultsLaunchCheckIfReady() {
    guard defaultsLaunchCheckWaits, controller.isInstalledListCurrent else { return }
    defaultsLaunchCheckWaits = false
    // An import resumed after a quit that brings uBO Lite turned on: Dew's own waits for that copy, whether the resume
    // (a later launch step) has started yet or not.
    model.importBrings(importExtensionsToResume(), fresh: false)
    installDewAdBlocker(announce: false)
    for (kind, id) in model.pendingDefaults { installDefaultExtension(id, kind: kind, announce: false) }
    installSyncedExtensions(retrying: true)
  }

  private func makeInstaller(_ id: String) -> DefaultExtensionInstaller {
    let store = defaultsStore ?? EngineWebStoreInstaller(controller: controller, engineDescription: engineDescription())
    let installer = id == UBlockOriginLite.id ? DefaultExtensionInstaller.uBlockOriginLite(store: store)
      : DefaultExtensionInstaller(id: id, name: Self.name(id, model: model), store: store)
    // The store's current version asks for more than Dew expects (uBO Lite's): the "asks for more" prompt, once Setup
    // and any modal are out of the way (as the import's). Only "Don't allow" is a no; Esc or another modal over it is no
    // answer (it's asked again at the next try).
    let ext = ImportedExtension(id: installer.id, name: installer.name)
    installer.askApproval = { [weak self] lines in
      guard let self else { return nil }
      while self.env.modals.modal != nil || self.isSetupShowing() {
        if self.model.isWithdrawn(ext.id) { return nil }
        try? await Task.sleep(for: .milliseconds(300))
      }
      // The pick moved on meanwhile: nothing to ask about (it wouldn't stay).
      if self.model.isWithdrawn(ext.id) { return nil }
      return await withCheckedContinuation { continuation in
        self.presentExtensionPrompt(DefaultInstallApprovalRequest(ext, lines: lines) { continuation.resume(returning: $0) })
      }
    }
    defaultInstallers[id] = installer
    return installer
  }

  private func defaultInstallDidFinish(_ id: String, kind: ExtensionDefaultKind, state: DefaultExtensionInstaller.State, announce: Bool) {
    let name = Self.name(id, model: model)
    // The pick moved on while it installed (Dew Keychain, another extension): nothing it says is the person's any more.
    // Landed, it lands off and goes (`ExtensionsModel.beginSilentInstall`); didn't, it says nothing, and picked again it
    // starts as a first install ("Installing <name>…"), not as one that failed.
    let stillPicked = waitingID(kind) == id
    // Picked again while Dew removed the copy this install brought, and this install outlived that removal: it's the
    // one that starts again now, whatever it says (the copy it reports is gone).
    if defaultsAwaitingRemoval.contains(id), model.withdrawnRemoval(id) == nil {
      defaultsAwaitingRemoval.remove(id)
      if stillPicked {
        let pick = kind == .adBlocker && id == UBlockOriginLite.id && model.pendingDefaults[kind] == nil ? ExtensionDefaults.builtIn : id
        return installDefaultExtension(id, kind: kind, forPick: pick, announce: announce)
      }
    }
    switch state {
    case .installed:
      if model.info(id) == nil { model.reloadInstalled() }
      guard model.info(id) != nil else { return }
      defaultExtensionIsIn(id, kind: kind, announce: announce)
    case .declined:
      // "Don't allow": the pick stops waiting, the default stays as it was; Dew's own ad blocker declined shows ads.
      model.silentInstallDidNotLand(id, declined: true)
      model.cancelExpectedInstall(id)
      if kind == .adBlocker, id == UBlockOriginLite.id, currentAdBlocker == ExtensionDefaults.builtIn {
        model.setDefaultAdBlocker(ExtensionDefaults.off)
      }
    case .failed:
      // The pick stays (Settings: "Not installed yet", Try again); the next launch tries once more. A late landing still
      // follows the pick.
      model.silentInstallDidNotLand(id, declined: false)
      guard stillPicked else {
        defaultInstallers[id] = nil
        return
      }
      if announce {
        context.showToast(ToastRequest(title: "Couldn't install \(name)", subtitle: "Try again in Settings.",
                                       icon: "exclamationmark.triangle.fill", sentiment: .negative))
      }
    case .idle, .installing:
      break
    }
  }

  /// It's in: the default now, on everywhere and pinned, if it's still the pick (another picked meanwhile: it stays an
  /// ordinary extension).
  private func defaultExtensionIsIn(_ id: String, kind: ExtensionDefaultKind, announce: Bool) {
    let current = kind == .adBlocker ? currentAdBlocker : currentPasswordManager
    let dewsOwn = kind == .adBlocker && id == UBlockOriginLite.id && current == ExtensionDefaults.builtIn
    guard model.pendingDefaults[kind] == id || dewsOwn || current == id else { return }
    // Not the default yet: the copy that's in is a withdrawn one on its way out, and the pick installs again after it.
    guard model.pickDefault(id, kind: kind) else { return }
    adoptDefault(id)
    guard announce else { return }
    let name = Self.name(id, model: model)
    context.showToast(kind == .adBlocker
      ? ToastRequest(title: "Ad blocker on", subtitle: "\(name) blocks ads on every site.", icon: "checkmark.shield.fill", sentiment: .positive)
      : ToastRequest(title: "\(name) is your password manager", icon: "checkmark.circle.fill", sentiment: .positive))
  }

  private static func name(_ id: String, model: ExtensionsModel) -> String {
    model.info(id)?.name ?? ExtensionDefaults.catalogNames[id] ?? "The extension"
  }
}

/// Dew's "<name> asks for more" prompt for a default's extension whose current version asks for more than Dew expects:
/// Allow installs it, "Don't allow" leaves it out; closed any other way (Esc, a click outside, another modal) it's no
/// answer, and the install is tried again later.
@MainActor
final class DefaultInstallApprovalRequest: ExtensionPromptRequest, UnansweredPromptHandling {
  let kind = ExtensionPromptKind.permissions
  let extensionID: String?
  let extensionName: String
  let lines: [String]
  let iconFile: URL?
  var message: String? { lines.isEmpty ? "Its current version asks for new permissions." : "Its current version asks to:" }
  var onEnd: (@MainActor () -> Void)?
  private var answer: (@MainActor (Bool?) -> Void)?

  init(_ ext: ImportedExtension, lines: [String], answer: @escaping @MainActor (Bool?) -> Void) {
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

  func closedUnanswered() {
    answer?(nil)
    answer = nil
  }
}

/// A prompt whose request tells a "no" from a close (Esc, a click outside, another modal): its Deny reads "Don't allow"
/// and takes no Esc, and a close calls `closedUnanswered` instead of `respond(allow: false)`.
@MainActor
protocol UnansweredPromptHandling: AnyObject {
  func closedUnanswered()
}

