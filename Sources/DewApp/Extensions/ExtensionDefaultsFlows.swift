import Foundation
import DewCore

extension ExtensionsSystem: ExtensionDefaultsProviding {
  // MARK: Choices

  /// Dew Keychain, the known password-manager extensions (installed or in the Web Store; Enpass only with its app here,
  /// `listedOnlyWithApp`; the hidden list's only once installed, picked or the default), the default when it's another
  /// installed extension (one that asked to replace Dew Keychain, `PasswordDefaultAsk`), "No password manager".
  var passwordManagerChoices: [ExtensionDefaultChoice] {
    [ExtensionDefaultChoice(id: ExtensionDefaults.builtIn, title: "Dew Keychain", subtitle: "Dew default", icon: .symbol("key.icloud.fill"),
                            help: "Dew uses Apple’s iCloud Keychain to safely store passwords across your devices.")]
      + ExtensionDefaults.listedPasswordManagers(kept: { [shown = shownDefault(.passwordManager), current = currentPasswordManager] id in
          id == shown || id == current || self.model.info(id) != nil
        }, appFound: { self.desktopApp(for: $0) != nil }).map(choice)
      + [otherPasswordManagerChoice].compactMap { $0 }
      + [ExtensionDefaultChoice(id: ExtensionDefaults.off, title: "No password manager", icon: .symbol("viewfinder"))]
  }

  /// The default password manager when it's an installed extension Dew's lists don't name: its own icon and name.
  private var otherPasswordManagerChoice: ExtensionDefaultChoice? {
    let id = currentPasswordManager
    guard id != ExtensionDefaults.builtIn, id != ExtensionDefaults.off, !ExtensionDefaults.isKnownPasswordManager(id),
          let info = model.info(id) else { return nil }
    let icon: IconSpec = iconFileURL(id).map { .image($0, fallback: "puzzlepiece.extension.fill") } ?? .symbol("puzzlepiece.extension.fill")
    return ExtensionDefaultChoice(id: id, title: info.name, icon: icon)
  }

  /// Dew's ad blocker, uBlock Origin Lite (its id once Dew installed it as the pick, "dew" until then), the other known
  /// ad blockers, "None (show ads)".
  var adBlockerChoices: [ExtensionDefaultChoice] {
    let uBOL = UBlockOriginLite.id
    var dews = ExtensionDefaults.adBlockers.first { $0.id == uBOL }.map(choice)
      ?? ExtensionDefaultChoice(id: uBOL, title: UBlockOriginLite.name, icon: .symbol("shield.checkerboard"))
    dews.id = currentAdBlocker == uBOL ? uBOL : ExtensionDefaults.builtIn
    dews.subtitle = "Dew default"
    dews.help = "A free, open-source blocker. Dew installs and updates it."
    return [dews]
      + ExtensionDefaults.adBlockers.filter { $0.id != uBOL }.map(choice)
      + [ExtensionDefaultChoice(id: ExtensionDefaults.off, title: "None (show ads)", icon: .symbol("eye.circle.fill"))]
  }

  /// The known extensions show their bundled logo and short name
  /// ("Dashlane", not the store name "Dashlane — Password Manager" or the toolbar icon); one with no logo (the hidden
  /// list's) its own extension icon once installed, and its short name; others their own icon and name.
  private func choice(_ known: ExtensionDefaults.KnownExtension) -> ExtensionDefaultChoice {
    let icon: IconSpec = known.assetName.map(IconSpec.asset)
      ?? iconFileURL(known.id).map { .image($0, fallback: "puzzlepiece.extension.fill") }
      ?? URL(string: "https://\(known.site)").map { .favicon(page: $0, fallback: "puzzlepiece.extension.fill") } ?? .symbol("puzzlepiece.extension.fill")
    // Its Mac app is here (LaunchServices, as the import finds browsers): the person likely uses it already.
    return ExtensionDefaultChoice(id: known.id, title: known.name, subtitle: desktopApp(for: known) == nil ? nil : Self.onThisMac, icon: icon)
  }

  /// A choice's subtitle when its Mac app is installed here.
  static let onThisMac = "On this Mac"

  var currentPasswordManager: String { model.settings.defaultPasswordManager }
  var currentAdBlocker: String { model.settings.defaultAdBlocker }

  func shownDefault(_ kind: ExtensionDefaultKind) -> String {
    model.pendingDefaults[kind] ?? (kind == .adBlocker ? currentAdBlocker : currentPasswordManager)
  }

  // MARK: Changing defaults

  /// Extension choices are activated everywhere and pinned. One not installed yet
  /// installs in the background, with no store page (`DefaultExtensionInstalls`), and becomes the default once it's in;
  /// until then the default stays as it was (Dew Keychain keeps filling).
  /// Dew Keychain picked again while an extension still holds the browser's password saving off: that's the answer to
  /// asking about it (`PasswordDefaultAsk`).
  func setDefaultPasswordManager(_ id: String) {
    if id == ExtensionDefaults.builtIn { model.notePasswordDefaultAsked(controller.passwordSavingControllers) }
    pickDefault(id, kind: .passwordManager, install: .now(announce: true))
    passwordDefaultMayAsk()
  }

  func setDefaultAdBlocker(_ id: String) { pickDefault(id, kind: .adBlocker, install: .now(announce: true)) }

  /// Setup's picks: quiet. Dew's own ad blocker waits until the person leaves Browse in peace (`installDewAdBlocker`);
  /// a password manager installs at once, behind the setup.
  func setDefaultInSetup(_ id: String, kind: ExtensionDefaultKind) {
    pickDefault(id, kind: kind, install: id == ExtensionDefaults.builtIn ? .later : .now(announce: false))
  }

  enum DefaultInstallTiming: Equatable {
    case now(announce: Bool)
    case later
  }

  /// Dew's own ad blocker is uBlock Origin Lite once it's in (`DefaultExtensionInstalls`); not installed (or on its way
  /// out), picking it is picking Dew's own, which installs it. Another pick turns the blocker extension it replaces off,
  /// so two blockers never run at once. None (show ads) uninstalls uBlock Origin Lite, whoever installed it: picked
  /// again, Dew installs it again.
  func pickDefault(_ id: String, kind: ExtensionDefaultKind, install: DefaultInstallTiming) {
    let before = kind == .adBlocker ? currentAdBlocker : currentPasswordManager
    let uBOL = UBlockOriginLite.id
    let id = kind == .adBlocker && id == uBOL && (model.info(uBOL) == nil || model.adBlockerRemoval != nil) ? ExtensionDefaults.builtIn : id
    if let waiting = model.pendingDefaults[kind], waiting != id { pendingDefaultIDs.remove(waiting) }
    // What the pick waited for, if its install already ended (it didn't come in): forgotten, so picked again it's a
    // first install ("Installing <name>…"), with no "didn't install" left over. One still running ends unseen
    // (`defaultInstallDidFinish`).
    if let waiting = waitingID(kind), waiting != id, defaultInstallers[waiting]?.state != .installing { defaultInstallers[waiting] = nil }
    if model.pickDefault(id, kind: kind) {
      // None: uBlock Origin Lite is on its way out (`ExtensionsModel.pickDefault`), off in Chrome first (it stays off if
      // the uninstall fails, whatever the blocker was before); its popup closes, its icons go after.
      if kind == .adBlocker, id == ExtensionDefaults.off, let removal = model.adBlockerRemoval {
        if popup?.extensionID == uBOL { closePopup() }
        Task { await model.syncChromeEnabledState(for: currentWorkspaceID) }
        Task { @MainActor [weak self] in
          await removal.value
          if let self, model.info(uBOL) == nil { removeIconFiles(uBOL) }
        }
      }
      // The blocker it replaces goes off: two blockers never run at once.
      if kind == .adBlocker, before != id, model.info(before) != nil {
        model.move(before, to: .disabled, from: currentWorkspaceID)
        Task { await model.syncChromeEnabledState(for: currentWorkspaceID) }
      }
      if kind == .adBlocker, id == ExtensionDefaults.builtIn, case .now(let announce) = install { installDewAdBlocker(announce: announce) }
      adoptDefault(id)
      return
    }
    if case .now(let announce) = install { installDefaultExtension(id, kind: kind, announce: announce) }
  }

  /// An installed extension as the default: on everywhere and pinned.
  func adoptDefault(_ id: String) {
    guard id != ExtensionDefaults.builtIn, id != ExtensionDefaults.off, model.info(id) != nil else { return }
    model.move(id, to: .global, from: currentWorkspaceID)
    model.setPinned(id, in: currentWorkspaceID, pinned: true)
    Task { await model.syncChromeEnabledState(for: currentWorkspaceID) }
  }

  /// Called after installs: finishes default adoption, or offers to make a new password manager / ad blocker default.
  func handleNewlyInstalledDefaultCandidate(_ id: String) {
    guard let info = model.info(id) else { return }
    if pendingDefaultIDs.remove(id) != nil {
      model.setPinned(id, in: currentWorkspaceID, pinned: true)
      model.dismissNewExtension()
      context.showToast(ToastRequest(title: "\(info.name) was added to Dew!", icon: "checkmark.circle.fill", sentiment: .positive))
      return
    }
    // The hidden list's managers too (`ExtensionDefaults.hiddenPasswordManagers`): asked here, by their short name.
    let isPasswordManager = ExtensionDefaults.isKnownPasswordManager(id) && currentPasswordManager == ExtensionDefaults.builtIn
    let isAdBlocker = ExtensionDefaults.isAdBlocker(id) && currentAdBlocker == ExtensionDefaults.builtIn
    guard isPasswordManager || isAdBlocker else { return }
    if isPasswordManager { passwordInstallAskedAt[id] = Date() }
    model.dismissNewExtension()
    // The person's own key for Open password manager (remapped, or none), as a sentence shows it.
    let keys = isPasswordManager ? env.shortcuts.glyphs(for: .openPasswordManager) : nil
    env.modals.present(.sensitiveOperation(SensitiveOperation(
      title: "Set \(info.name) as your default \(isPasswordManager ? "password manager" : "ad blocker")?",
      message: keys.map { "The extension will be pinned to your top bar, and you will be able to open it quickly by hitting \($0)." }
        ?? "The extension will be pinned to your top bar.",
      icon: .symbol(isPasswordManager ? "key.fill" : "shield.checkerboard"),
      buttons: [ModalButton(title: "", style: .mainAction) { [weak self] in
        if isPasswordManager { self?.setDefaultPasswordManager(id) } else { self?.setDefaultAdBlocker(id) }
      }])))
  }

  // MARK: Protecting defaults

  /// The default password manager / ad blocker can't be disabled or uninstalled: offer to change it instead
  /// (old "Change password manager?" / "Change ad blocker?"). Returns true when the action may proceed.
  func allowRemoval(of id: String) -> Bool {
    let isPasswordManager = currentPasswordManager == id
    guard isPasswordManager || currentAdBlocker == id, let info = model.info(id) else { return true }
    let kind = isPasswordManager ? "password manager" : "ad blocker"
    env.modals.present(.sensitiveOperation(SensitiveOperation(
      title: "Change \(kind)?", message: "Otherwise, you can't disable \(info.name) because it's your default \(kind).",
      icon: .symbol("exclamationmark.octagon.fill"),
      buttons: [ModalButton(title: "", style: .mainAction) { [weak self] in
        self?.env.modals.enqueue(isPasswordManager ? .chooseDefaultPasswordManager(source: .app) : .chooseDefaultAdBlocker(source: .app))
      }])))
    return false
  }

  func disable(_ id: String) {
    guard allowRemoval(of: id) else { return }
    model.move(id, to: .disabled, from: currentWorkspaceID)
    Task { await model.syncChromeEnabledState(for: currentWorkspaceID) }
  }

  /// The default password manager / ad blocker is uninstalled too, after a question: Dew's own takes over.
  func uninstall(_ id: String) {
    guard let info = model.info(id) else { return }
    let isPasswordManager = currentPasswordManager == id
    guard isPasswordManager || currentAdBlocker == id else {
      performUninstall(info)
      return
    }
    let kind = isPasswordManager ? "password manager" : "ad blocker"
    let after = isPasswordManager ? "Dew Keychain takes over once it's gone."
      : id == UBlockOriginLite.id ? "Ads show once it's gone. Turn it on again in Settings › Websites."
      : "\(UBlockOriginLite.name), Dew's ad blocker, takes over once it's gone."
    env.modals.present(.sensitiveOperation(SensitiveOperation(
      title: "Uninstall \(info.name)?",
      message: "It's your \(kind). \(after)",
      icon: .symbol("trash.fill"),
      buttons: [ModalButton(title: "Uninstall", style: .mainAction) { [weak self] in self?.performUninstall(info) },
                ModalButton(title: "Cancel", style: .cancelAction) {}])))
  }

  func performUninstall(_ info: ExtensionInfo) {
    if popup?.extensionID == info.id { closePopup() }
    let wasAdBlocker = currentAdBlocker == info.id
    Task {
      do {
        try await model.uninstall(info.id)
        removeIconFiles(info.id)
        // The account's: it goes from the other Macs too (live sync, `webext`).
        context.showToast(Self.uninstalledToast(name: info.name, fromOtherMacs: syncsWithOtherMacs() && ExtensionsModel.syncs(info)))
        // Another blocker gone: Dew's own takes over, as the question said.
        if wasAdBlocker { installDewAdBlocker(announce: true) }
      } catch {
        context.showToast(ToastRequest(title: "Couldn't uninstall \(info.name)", subtitle: "Try again, or remove it in dew://extensions.",
                                       icon: "exclamationmark.triangle.fill", importance: .critical, sentiment: .negative))
      }
    }
  }
}

extension CommandContext {
  /// The open Chrome Web Store page of `extensionID`, if any.
  func webStoreTabID(for extensionID: String) -> UUID? {
    tabs.first { tab in
      guard let url = tab.url, let host = url.host?.lowercased(), host == "chromewebstore.google.com" || host == "chrome.google.com" else { return false }
      return url.path.contains(extensionID)
    }?.id
  }

  /// The extension's Chrome Web Store page: the open one if there is one (shown when `switchToTab`), else a new page.
  func openWebStorePage(_ extensionID: String, switchToTab: Bool = true) {
    if let existing = webStoreTabID(for: extensionID) {
      if switchToTab { goToTab(existing) }
      return
    }
    createTab(url: URL(string: "https://chromewebstore.google.com/detail/\(extensionID)")!, options: TabOpenOptions(switchToTab: switchToTab))
  }
}
