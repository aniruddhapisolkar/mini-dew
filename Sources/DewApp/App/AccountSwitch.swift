import AppKit
import os
import DewCore

/// Another account's data opens in this process, without a relaunch. A sign-in placed on another
/// account's folder, or Log out, closes every window and lets go of everything built on the open data (database,
/// library, history index, commands, extensions, passwords, the backend and its sync, Dew Agent, caches); the engine closes
/// every page and lets go of the account's profiles; then the next folder is chosen as a launch would choose it, and the
/// app is built on it again, its windows restored.
extension AppDelegate {
  static let switchLog = Logger(subsystem: "com.dewbrowser.macos", category: "accounts")

  /// What the last switch took and left behind (E2E `account-data` reads it): milliseconds per step, and what was
  /// still alive of the last data's objects once the next was open.
  struct AccountSwitchReport: Sendable {
    var closeMs: Double = 0
    var openMs: Double = 0
    var totalMs: Double = 0
    var leftAlive: [String] = []
    /// The addresses of what was left alive (diagnostics: `leaks --traceTree`).
    var leftAliveAddresses: [String] = []
    /// How long after the next data opened the last one's objects were all gone (nil: not within 10 s).
    var releasedAfterMs: Double?
    /// Automated runs: what holds what was left alive (`leaks --traceTree`, quoted text left out).
    var leakTrace = ""
    var folder = ""
  }

  @MainActor static var lastAccountSwitch: AccountSwitchReport?
  /// Bumped when a switch finishes, and its leak check (`leftAlive`) is in.
  @MainActor static var accountSwitchCount = 0

  /// Opens the data `AccountData` now says this Mac's session belongs on (the signed-in account's folder, or the one no
  /// account has), in place. Once at a time; a request while one runs is the same switch (it reads the registry then).
  /// `showingSignIn` (Log out): the sign-in card shows on the data opened, even where "Skip for now" was chosen there.
  func switchAccountData(showingSignIn: Bool = false) {
    if showingSignIn { nextDataShowsSignIn = true }
    guard !isSwitchingAccountData, accountData != nil else { return }
    // The launch's later steps (`LaunchAfterShow`) run for the data they were made for before it closes.
    cancelDeferredExternalLinkGate()
    afterShow?.runNow(.accountSwitch)
    isSwitchingAccountData = true
    // The pages hidden as the data closes don't float.
    services?.autoPictureInPicture.stop()
    Task { @MainActor in
      let clock = ContinuousClock()
      let started = clock.now
      let lastFolder = accountData?.folderName
      let letGo = await closeAccountData()
      let closed = clock.now
      do {
        accountData = try AccountDataWiring.open(options: &options, websiteDataInUse: Set([lastFolder].compactMap { $0 }))
      } catch {
        AccountDataWiring.failed(error)
      }
      if let accountData { engine.openProfiles(ofAccount: accountData.folderName) }
      isSwitchingAccountData = false
      do {
        try openAccountData(firstLaunch: false)
        AppExtras.core?.accountOpened()
      } catch {
        let alert = NSAlert()
        alert.messageText = "Dew couldn't open its database"
        alert.informativeText = String(describing: error)
        alert.runModal()
        NSApp.terminate(nil)
        return
      }
      let opened = clock.now
      func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
      var report = AccountSwitchReport(closeMs: ms(closed - started), openMs: ms(opened - closed), totalMs: ms(opened - started),
                                       folder: accountData?.folderName ?? "")
      Self.switchLog.notice("account data switched in \(Int(report.totalMs)) ms (closing \(Int(report.closeMs)) ms, opening \(Int(report.openMs)) ms)")
      // What still holds the last data's objects once the next one runs (each is a way to reach it). Some go a moment
      // later: AppKit lets go of a closed window's views on later turns, and tasks finishing with them end.
      while letGo.alive.count > 0, clock.now - opened < .seconds(10) {
        try? await Task.sleep(for: .milliseconds(50))
      }
      if letGo.alive.isEmpty { report.releasedAfterMs = ms(clock.now - opened) }
      report.leftAlive = letGo.alive
      report.leftAliveAddresses = letGo.addresses
#if DEW_E2E
      if !report.leftAlive.isEmpty, Self.isAutomatedRun, options.mockEngine, let hooks = Harness.hooks { report.leakTrace = hooks.leakReferenceTrace(report.leftAliveAddresses) }
#endif
      if !report.leftAlive.isEmpty {
        Self.switchLog.error("still alive after the account switch: \(report.leftAlive.joined(separator: ", "), privacy: .public)")
      }
      Self.lastAccountSwitch = report
      Self.accountSwitchCount += 1
    }
  }

  /// Weak references to what the open data was shown with: after a switch, each should be gone.
  struct LetGo {
    weak var services: AppServices?
    weak var app: AppState?
    weak var commands: CommandSystem?
    weak var backend: DewBackend?
    weak var liveSync: LiveSyncService?
    weak var extensions: ExtensionsSystem?
    weak var passwords: PasswordsSystem?
    weak var accountData: AccountData?
    weak var library: BrowserLibrary?
    weak var runtime: TabRuntime?
    weak var session: SessionStore?
    weak var historyIndex: HistoryIndex?
    weak var downloads: DownloadsModel?
    /// The private side's chat controller (`AppServices.dewAgentChat`, in `Private/`), if there is one.
    weak var chat: AnyObject?

    @MainActor var alive: [String] {
      var names: [String] = []
      if services != nil { names.append("AppServices") }
      if app != nil { names.append("AppState") }
      if commands != nil { names.append("CommandSystem") }
      if backend != nil { names.append("DewBackend") }
      if liveSync != nil { names.append("LiveSyncService") }
      if extensions != nil { names.append("ExtensionsSystem") }
      if passwords != nil { names.append("PasswordsSystem") }
      if accountData != nil { names.append("AccountData") }
      if library != nil { names.append("BrowserLibrary") }
      if runtime != nil { names.append("TabRuntime") }
      if session != nil { names.append("SessionStore") }
      if historyIndex != nil { names.append("HistoryIndex") }
      if downloads != nil { names.append("DownloadsModel") }
      if let chat { names.append(String(describing: type(of: chat))) }
      return names
    }

    @MainActor var addresses: [String] {
      let objects: [AnyObject?] = [services, app, library, accountData, runtime, session, historyIndex, downloads, chat]
      return objects.compactMap { $0.map { "\(Unmanaged.passUnretained($0).toOpaque())" } }
    }
  }

  /// Everything built on the open data closes and is let go; the engine closes every page and lets go of the
  /// account's profiles. The windows open now are what this account's data reopens next time.
  private func closeAccountData() async -> LetGo {
    let letGo = LetGo(services: services, app: firstApp, commands: commandSystem, backend: services?.backend, liveSync: services?.liveSync,
                      extensions: services?.extensions, passwords: passwords, accountData: accountData, library: services?.library,
                      runtime: services?.runtime, session: services?.session, historyIndex: services?.historyIndex,
                      downloads: services?.downloads, chat: services.flatMap { AppExtras.core?.chatObject(of: $0) })
    // First: whatever this account's work asks the engine from now on (a sync tick, an import, a cloud-session load
    // still running) is refused, so none of it reaches the next account's profiles.
    (services?.engine as? AccountScopedEngine)?.close()
    quickSearch.forgetContent()
    AppExtras.core?.accountClosing()
    // Dew's asks in this account's chats in Agents go unanswered with them (their dialog asks go with the windows).
    agentPermissions?.accountClosing()
    signInIntro = nil
    if let services {
      services.windows.prepareForQuit()
      services.stop()
      commandSystem?.uninstall()
      // Every window of this data: mini-windows, Picture in Picture, a page's full screen, then the browser windows.
      services.miniWindows.closeAll()
      PictureInPictureWindowController.closeAll()
      // Task Manager lists this account's pages: it goes with them.
      TaskManagerWindow.closeShown()
      for app in services.windows.open {
        app.closeHTMLFullscreenWindows()
        let window = services.windows.controller(of: app)?.window
        app.windowDidClose()
        window?.close()
      }
      // AppKit keeps a closed window a while, and its views hold the window's state: their content goes now.
      for window in NSApp.windows where window is MainWindow || window is MiniWindow || window is HTMLFullscreenWindow {
        window.close()
        window.contentViewController = nil
        window.contentView = nil
      }
    }
    // A cookie call live sync's canceled sync was waiting on ends while this account's profiles are still open.
    await services?.liveSync?.finished()
    await engine.closeAccountProfiles()
    await services?.closeDatabase()
    services?.letGo()
    let dewApp = NSApp as? DewApplication
    dewApp?.quitKeyDownFallback = nil
    dewApp?.keyUpDispatched = nil
    dewApp?.keyDownWillDispatch = nil
    dewApp?.keyDownDispatched = nil
    dewApp?.dropsKeyEvent = nil
    accountData?.openElsewhere = nil
    accountData?.signedOutByUser = nil
    accountData?.ownerDidChange = nil
    services = nil
    firstApp = nil
    commandSystem = nil
    menuBar = nil
    importer = nil
    onboarding = nil
    passwords = nil
    accountData = nil
    options.accountDirectory = nil
    // Caches of the last data's pages and history.
    FaviconLoader.shared.forgetAll()
    AppExtras.core?.forgetCaches()
    FavoritePickerSites.forget()
    return letGo
  }
}

/// Remove from this Mac (the sign-in card's, and Delete account's switch) after its quick part
/// (`AccountDataFolders.removeAccount`, or `prepare` for Delete account's): the removed folders and website data on disk,
/// then each removed account's passwords kept only on this Mac, its cards and addresses, and this Mac's copies of its sync key
/// (for This Mac's own data, the passwords saved on it). iCloud Keychain's
/// passwords and key are never touched: they're on the person's other devices. What doesn't finish (a crash, a locked
/// file) is done by the next launch's or switch's `AccountDataWiring.open`.
enum AccountDataRemoval {
  /// Whether `registry` (as `prepare` left it) has anything for `finish` to do.
  static func isLeft(_ registry: AccountDataFolders.Registry, in folders: AccountDataFolders) -> Bool {
    registry.secretsToDelete?.isEmpty == false || registry.websiteDataToDelete?.isEmpty == false || folders.hasRemovedData
  }

  /// Off the main thread (a profile's files can take a moment); the registry is written here, on the main actor.
  @MainActor
  static func finish(_ folders: AccountDataFolders, keys: (any SyncKeyStore)?) async {
    // Never an account that's back (it signed in again before this finished).
    let pending = folders.secretsStillToDelete()
    // Dev copies and E2E runs keep their passwords in memory: the real Keychain is never touched. A nil group is the
    // app's default one, as `PasswordsSystem` uses.
    let usesKeychain = !PasswordsSystem.usesTestStore
    let group = usesKeychain ? SystemKeychain().accessGroup(DewKeychainGroup.shared) : nil
    let done = await Task.detached { () -> [String] in
      folders.deleteRemoved()
      return pending.filter { accountID in
        // This Mac's own data: the logins saved on it, all on this Mac only (no sync key, cards or addresses of its own).
        if let folder = AccountDataFolders.thisMacFolder(ofSecrets: accountID) {
          guard usesKeychain else { return true }
          let scope = PasswordAccountScope(accountID: nil, adoptsUnscopedItems: false, folderName: folder)
          return (try? KeychainPasswordStore(configuration: .init(accessGroup: group, account: scope)).deleteItemsKeptOnlyHere()) != nil
        }
        keys?.deleteKeptOnlyHere(account: SyncKey.account(userID: accountID))
        guard usesKeychain else { return true }
        let scope = PasswordAccountScope(accountID: accountID, adoptsUnscopedItems: false)
        let passwords = KeychainPasswordStore(configuration: .init(accessGroup: group, synchronizable: { true }, account: scope))
        // Its cards and addresses are all on this Mac only (`KeychainAutofillStore`).
        let entries = KeychainAutofillStore(accessGroup: group, account: scope)
        return (try? passwords.deleteItemsKeptOnlyHere()) != nil && (try? entries.deleteAccountEntries()) != nil
      }
    }.value
    if !done.isEmpty { folders.secretsDeleted(done) }
  }
}
