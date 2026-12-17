import Foundation
import DewCore

/// The account's extensions from live sync (`webext`, `LiveExtensions.swift`): ones another
/// Mac installed come in here by themselves, as the import's do (`DefaultExtensionInstaller`: a real store install of the
/// store's current version, nothing opening). The person's install on the other Mac is the consent, as the import's tick
/// is. Each lands where the account has it on and pinned (`ExtensionsModel.reloadInstalled`), one at a time, with one
/// toast for the lot once they're in.
///
/// One that doesn't come in stays the account's (its record isn't taken for an uninstall); the queue's rules for trying
/// again are `SyncedExtensionInstaller`'s.
extension ExtensionsSystem {
  /// The toast once the account's extensions came in: "Added 3 extensions", "From your other Macs."
  static func syncedInstallsToast(count: Int, firstName: String) -> ToastRequest {
    ToastRequest(title: count == 1 ? "Added \(firstName)" : "Added \(count) extensions",
                 subtitle: count == 1 ? "From your other Mac." : "From your other Macs.",
                 icon: "puzzlepiece.extension.fill", sentiment: .positive)
  }

  /// The toast after an uninstall here; the account's extensions go from the other Macs too (live sync, `webext`).
  static func uninstalledToast(name: String, fromOtherMacs: Bool) -> ToastRequest {
    ToastRequest(title: "\(name) was uninstalled", subtitle: fromOtherMacs ? "Removed from your other Macs too." : nil, icon: "trash.fill")
  }

  /// The model's live-sync calls (set at init).
  func installLiveSyncHooks() {
    syncedInstaller = makeSyncedInstaller()
    model.onSyncedInstallsWanted = { [weak self] in self?.installSyncedExtensions() }
    model.onSyncedDefault = { [weak self] id, kind in self?.takeSyncedDefault(id, kind: kind) }
    model.onDefaultsWaiting = { [weak self] in self?.reinstallDefaults() }
  }

  /// The engine's profile was lost: the defaults' extensions install again (`ExtensionsModel.keepDefaultsOfLostProfile`).
  func reinstallDefaults() {
    installDewAdBlocker(announce: false)
    for (kind, id) in model.pendingDefaults { installDefaultExtension(id, kind: kind, announce: false) }
  }

  /// Another Mac's default password manager / ad blocker, picked here as Settings picks it: one not installed waits for
  /// its install (Dew Keychain keeps filling until then); None turns the blocker off as Settings' None does. Dew Keychain
  /// picked there answers asking about the extensions holding saving off here, as Settings' pick does
  /// (`setDefaultPasswordManager`), and a card already showing is worked out again.
  func takeSyncedDefault(_ id: String, kind: ExtensionDefaultKind) {
    guard kind == .passwordManager else { return pickDefault(id, kind: kind, install: .now(announce: false)) }
    if id == ExtensionDefaults.builtIn { model.notePasswordDefaultAsked(controller.passwordSavingControllers) }
    pickDefault(id, kind: kind, install: .now(announce: false))
    passwordDefaultMayAsk()
  }

  /// Live sync's first sync for this account here is through (`LiveSyncService.onExtensionsJoined`): Dew's own ad blocker
  /// installs now if the account's choice is still it (it waited, so it never went in over an account's "off").
  func accountExtensionsJoined() {
    installDewAdBlocker(announce: false)
    installSyncedExtensions()
  }

  /// Installs the account's extensions this Mac hasn't got (`SyncedExtensionInstaller`). `retrying`: the launch's look and
  /// the hourly retry, which try again what failed for now.
  func installSyncedExtensions(retrying: Bool = false) {
    syncedInstaller.start(retrying: retrying)
  }

  /// The queue of the account's installs (set at init, `installLiveSyncHooks`).
  func makeSyncedInstaller() -> SyncedExtensionInstaller {
    let installer = SyncedExtensionInstaller(model: model) { [unowned self] in
      self.defaultsStore ?? EngineWebStoreInstaller(controller: self.controller, engineDescription: self.engineDescription())
    }
    installer.isEnabled = { [weak self] in self?.installsDefaultExtensions ?? false }
    installer.didLand = { [weak self] landed in
      guard let self, let first = landed.first else { return }
      // Chrome's list is current by now for most; one still on its way is named from the account's record.
      let name = model.info(first)?.name ?? model.settings.account[first]?.name ?? "An extension"
      context.showToast(Self.syncedInstallsToast(count: landed.count, firstName: name))
    }
    installer.scheduleRetry = { [weak self] in
      guard let self, syncedRetry == nil else { return }
      syncedRetry = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: .seconds(SyncedExtensionInstaller.retryInterval)) } catch { return }
        self?.syncedRetry = nil
        self?.installSyncedExtensions(retrying: true)
      }
    }
    return installer
  }
}
