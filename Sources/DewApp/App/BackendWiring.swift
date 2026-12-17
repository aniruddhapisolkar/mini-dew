import AppKit
import DewCore

/// Dew's server in the app: which server and token store, and the hooks it needs (modals, toasts, sign-in links).
extension AppDelegate {
  /// The build's own server (`DewBackendConfig.Server.current`, from Config/Backend.xcconfig), or another given by
  /// `--dew-api` (a dev deployment, or the E2E mock under `/mock-api`); nil when there is neither: a build without a
  /// server has no account (docs/public-repo.md). `defaults`: the Mac's (the sign-in); `accountDefaults`: the open
  /// account's.
  static func makeDewBackend(options: LaunchOptions, defaults: UserDefaults, accountDefaults: UserDefaults,
                             preloadedToken: String?? = nil) -> DewBackend? {
    let config: DewBackendConfig
    let deviceID = deviceID(defaults: defaults)
    if let api = options.dewAPIBase {
      config = DewBackendConfig.isMock(api) ? .mock(api: api) : .custom(api: api, deviceID: deviceID)
    } else if let own = DewBackendConfig.bundled(deviceID: deviceID) {
      config = own
    } else {
      return nil
    }
    return DewBackend(config: config, tokenStore: tokenStore(options: options), defaults: defaults,
                      accountDefaults: accountDefaults, preloadedToken: preloadedToken)
  }

  /// The Mac's session store, whoever it is for (the launch reads it to choose the account folder,
  /// `AccountDataWiring`). Automated runs, other servers and copies with another bundle id keep the token in a file in
  /// the data root, never in the Keychain. Another server (`--dew-api`) moves this store, the history key's and the seals'
  /// out of the Keychain, so a copy with the released app's id reads it only in a test run
  /// (`LaunchOptions.honorsTestRunSwitches`): someone's own Dew relaunched with it keeps all three in the Keychain.
  static func tokenStore(options: LaunchOptions) -> any DewTokenStore {
    if isAutomatedRun || options.dewAPIBase != nil || !LaunchOptions.isProductionIdentity {
      return FileDewTokenStore(url: options.resolvedUserDataDirectory.appendingPathComponent(AccountDataFolders.tokenFileName))
    }
    let profileKey = options.userDataDirectory.map(defaultsSuiteName(forProfile:)) ?? LaunchOptions.productionBundleIdentifier
    return KeychainDewTokenStore(profileKey: profileKey)
  }

  /// Where this Mac keeps the account's history key: the Keychain for the shipped
  /// app, a file in the data root for dev copies, automated runs and other servers, as the session token.
  static func syncKeyStore(options: LaunchOptions) -> any SyncKeyStore {
    if isAutomatedRun || options.dewAPIBase != nil || !LaunchOptions.isProductionIdentity {
      return FileSyncKeyStore(directory: options.resolvedUserDataDirectory)
    }
    return KeychainSyncKeyStore()
  }

  /// Where the key that seals auto mode's "on" lives (`DewAgentAutoModeSeal`): beside the session token, in the Keychain,
  /// or a file in the data root for automated runs and other servers.
  static func autoModeSealStore(options: LaunchOptions) -> any DewTokenStore { sealStore(options: options, name: DewAgentAutoModeSeal.Name.autoMode.token) }

  /// Where a seal's token is kept (`DewAgentAutoModeSeal`): the Keychain, or for automated and dev runs a file in the data
  /// root, as the session token is.
  static func sealStore(options: LaunchOptions, name: String) -> any DewTokenStore {
    if isAutomatedRun || options.dewAPIBase != nil || !LaunchOptions.isProductionIdentity {
      return FileDewTokenStore(url: options.resolvedUserDataDirectory.appendingPathComponent("\(name).key"))
    }
    let profileKey = options.userDataDirectory.map(defaultsSuiteName(forProfile:)) ?? LaunchOptions.productionBundleIdentifier
    // Dew's own keychain alone: a login-keychain item of the same name, which any program can add, never stands for it.
    return KeychainDewTokenStore(profileKey: profileKey + ".\(name)", ownKeychainOnly: true)
  }

  /// The names of the seals' tokens `sealStore` keeps now: its key files' names in the data root, or its Keychain items'
  /// accounts after the profile's key (attributes only). For a seal kept from before Dew Agent's rename
  /// (`DewAgentAutoModeSeal.moveEarlier`).
  static func sealTokenNames(options: LaunchOptions) -> [String] {
    if isAutomatedRun || options.dewAPIBase != nil || !LaunchOptions.isProductionIdentity {
      return FileDewTokenStore.keyNames(in: options.resolvedUserDataDirectory)
    }
    let profileKey = options.userDataDirectory.map(defaultsSuiteName(forProfile:)) ?? LaunchOptions.productionBundleIdentifier
    return KeychainDewTokenStore.names(after: profileKey + ".")
  }

  /// The seals on Settings › AI's "Allow agents" and "Full access" (`Preferences.AgentSwitchSeals`): kept as auto mode's
  /// are, each with its own token, per account as the switches are.
  /// `accountFolder`: the open account's folder name (`AccountData.folderName`), nil where data isn't divided by account.
  static func agentSwitchSeals(options: LaunchOptions, accountFolder: String?) -> Preferences.AgentSwitchSeals {
    let suffix = accountFolder.map { "-" + $0 } ?? ""
    return .init(commandLine: DewAgentAutoModeSeal(store: sealStore(options: options, name: "agents-command-line" + suffix), purpose: "agentsCommandLine"),
                 fullAccess: DewAgentAutoModeSeal(store: sealStore(options: options, name: "agents-full-access" + suffix), purpose: "agentsFullAccess"))
  }

  /// Auto mode's default found "on" without Dew's seal (`defaults write`, another program): the person decides.
  func confirmAutoModeChangedOutside(app: AppState, backend: DewBackend) {
    guard backend.dewAgentSettings.autoModeChangedOutside else { return }
    let title = "Keep auto mode on?"
    // The card never closes itself (`ConfirmationModalView`): each answer removes it, a click or Return alike.
    let answer: @MainActor @Sendable (Bool) -> Void = { [weak app, weak backend] keepOn in
      app?.modals.remove(id: "confirm.\(title)")
      backend?.dewAgentSettings.confirmAutoModeChangedOutside(keepOn: keepOn)
    }
    app.modals.present(.confirmation(ConfirmationRequest(
      title: title, message: "Something outside Dew turned on Dew Agent's auto mode. With it on, Dew Agent asks only when it can't tell you meant a step.",
      icon: "checkmark.shield", buttons: [
        .init(title: "Keep it on", style: .main) {
          // Not for input another agent delivers (`dew ui`): only the person turns auto mode on, so the question stays.
          if AgentInput.refuse("Auto mode can only be turned on by you.") { return }
          answer(true)
        },
        .init(title: "Turn it off", style: .cancel) { answer(false) },
      ])))
  }

  /// This Mac and profile, as the server knows it: a random id kept in the profile's defaults, bound to this Mac's
  /// hardware UUID. A profile copied to another Mac (Migration Assistant, a restored backup, a copied folder) is then
  /// another device there, so the two Macs offer each other's sessions instead of taking them for their own.
  static func deviceID(defaults: UserDefaults) -> String {
    let key = MachineSettings.deviceIDKey
    var profileID = defaults.string(forKey: key) ?? ""
    if profileID.isEmpty {
      profileID = UUID().uuidString
      defaults.set(profileID, forKey: key)
    }
    return DewBackendConfig.deviceID(profileID: profileID, machineID: DewBackendConfig.machineID())
  }

  /// `later`: at a launch, sync's build and the backend's start (check-in, timers, reports, models; all network) wait for
  /// the window's first frame (`LaunchAfterShow.service`); everything the window reads (the backend itself, the sign-in
  /// state, setup's routing) is set here.
  func installBackend(app: AppState, commands: CommandSystem, later: LaunchAfterShow) {
    guard let backend = Self.makeDewBackend(options: options, defaults: app.machineDefaults, accountDefaults: app.defaults,
                                            preloadedToken: AccountDataWiring.consumePreloadedToken()) else {
      // No server: no account to ask for, and no sign-in card, sync or cloud sessions.
      app.backend = nil
      app.enforcesAccountGate = false
      app.runtime.navigationInterceptor = nil
      app.runtime.isInterceptedURL = nil
      commands.env.diagnostics = services?.reportDiagnostics
      app.services.followTextSize()
      return
    }
    app.backend = backend
    // This Mac's own threads' replies cut off mid-send at the last quit, now that it's known which Mac this is.
    app.library.settleInterruptedReplies(thisMac: backend.config.deviceID)
    // The private side's settings on the open account (Dew Agent coordinating the person's agents), sealed as below.
    let launchOptions = options
    // A seal turned on before Dew Agent's rename holds under its names now, unasked (`DewAgentAutoModeSeal.moveEarlier`).
    var listed: [String]?
    let sealNames = {
      if listed == nil { listed = Self.sealTokenNames(options: launchOptions) }
      return listed ?? []
    }
    let sealStore = { (name: String) in Self.sealStore(options: launchOptions, name: name) }
    AppExtras.backendWiring?.backendMade(backend, app: app, sealNames: sealNames, sealStore: sealStore)
    DewAgentAutoModeSeal.moveEarlier(.autoMode, digestAt: DewAgentSettings.Keys.autoModeSeal, in: app.defaults, names: sealNames, store: sealStore)
    backend.dewAgentSettings.installAutoModeSeal(DewAgentAutoModeSeal(store: Self.autoModeSealStore(options: options)))
    // Auto mode allowing sign-ins: the Mac's setting, as auto mode is, sealed with its own token.
    DewAgentSignInSettings.store = app.machineDefaults
    let signIns = DewAgentAutoModeSeal.Name.signIns
    DewAgentAutoModeSeal.moveEarlier(signIns, digestAt: DewAgentSignInSettings.autoAllowSealKey, in: app.machineDefaults, names: sealNames, store: sealStore)
    DewAgentSignInSettings.installSeal(DewAgentAutoModeSeal(store: sealStore(signIns.token), purpose: signIns.purpose))
    // Auto mode deciding sites: the Mac's setting too, with its own token.
    DewAgentSiteSettings.store = app.machineDefaults
    let sites = DewAgentAutoModeSeal.Name.sites
    DewAgentAutoModeSeal.moveEarlier(sites, digestAt: DewAgentSiteSettings.autoDecideSealKey, in: app.machineDefaults, names: sealNames, store: sealStore)
    DewAgentSiteSettings.installSeal(DewAgentAutoModeSeal(store: sealStore(sites.token), purpose: sites.purpose))
    // Only a build with Dew Agent asks about its auto mode.
    if AppExtras.isPresent { confirmAutoModeChangedOutside(app: app, backend: backend) }
    if let accountData = app.accountData {
      backend.account.accountData = accountData
      // A session for another account, or Log out: the app opens that account's data (or none) in place.
      accountData.openElsewhere = { [weak self] in self?.switchAccountData() }
      // Log out always ends on the sign-in card.
      accountData.signedOutByUser = { [weak self] in self?.switchAccountData(showingSignIn: true) }
    }
    commands.env.backend = backend
    commands.env.diagnostics = services?.reportDiagnostics
    // The sign-in state is known now: a signed-out welcome screen's Default, or the open data's Text size.
    app.services.followTextSize()
    let env = commands.env
    backend.openURL = { [weak app] url in
      guard let app else { return }
      // Junk drawer, where links from elsewhere land, External links included.
      let inbox = app.actions.ensureQuick()
      if let tab = app.actions.createTab(in: inbox, url: url, switchToTab: true, placement: .sectionEdge) {
        app.actions.hints.signal(.linkArrivedInJunkDrawer)
        app.actions.goToTab(tab)
      }
    }
    backend.presentSignIn = { [weak env] in env?.modals.present(.signIn) }
    backend.toast = { [weak app] title, subtitle, icon, negative in
      app?.activeApp.toasts.post(Toast(title: title, text: subtitle ?? "", icon: icon, iconColorRole: negative ? .failure : .accent))
    }
    // Signed out: a report or answer waiting for Try again goes with the account (its toast, words and copies).
    backend.reports.onCleared = { ReportRetry.forgetAll() }
    // A report changed for the person (a status, the Dew team's answer): one toast per change (`ReportsStore`).
    backend.reports.onNotice = { [weak backend] report in
      backend?.toast?(ReportsStore.noticeTitle(report, currentBuild: AppVersion.build()), "Open it in Help › Your reports.", "tray.full.fill", false)
    }
    // Dev copies and test runs don't offer it: it would copy the Mac's real SigmaOS data into their profile.
    backend.offersSigmaOSData = options.offersSigmaOSData
    var askedForName = false
    backend.account.onMissingName = { [weak env] in
      guard !askedForName, let env, env.modals.modal == nil else { return }
      askedForName = true
      env.modals.present(.askForName)
    }
    app.runtime.navigationInterceptor = { [weak self, weak app] url, tabID in
      // Billing's pages and plan links (`BackendExtras.intercepts`): a checkout come back, a plan's "Get started".
      if let app, AppExtras.backendWiring?.intercepts(url, tabID: tabID, in: app) == true { return true }
      // A report's link: Your reports on it instead of the page. A page that only held the link closes.
      if let app, app.handleReportLink(url) {
        if let tabID, let tab = app.findTab(tabID), let apiBase = app.backend?.config.apiBase,
           tab.url.map({ DewOwnLink.isOwn($0, apiBase: apiBase) }) ?? true {
          Task { @MainActor in app.actions.removeTab(tab, userInitiated: false, canUndo: false) }
        }
        return true
      }
      guard let self, self.handleDewURL(url) else { return false }
      // A page that only held the link (opened from an email) is closed: reloading it would replay a used link.
      if let app, let tabID, let tab = app.findTab(tabID), let apiBase = app.backend?.config.apiBase,
         tab.url.map({ DewMagicLink.parse($0, apiBase: apiBase) != nil }) ?? true {
        Task { @MainActor in app.actions.removeTab(tab, userInitiated: false, canUndo: false) }
      }
      return true
    }
    app.runtime.isInterceptedURL = { [weak app] url in
      guard let backend = app?.backend else { return false }
      return DewOwnLink.isOwn(url, apiBase: backend.config.apiBase)
        || AppExtras.backendWiring?.isInterceptedURL(url, backend: backend) == true
    }
    // Dew Agent's features on this backend (rewording, Rename downloads, the chat, Tidy) and billing's pages.
    AppExtras.backendWiring?.backendWired(backend, app: app, env: env)
    app.runtime.profilePhoto = (isAvailable: { [weak backend] in backend?.account.isSignedIn == true },
                                set: { [weak backend] url in Task { await backend?.setProfilePhoto(url) } })
    // Install before sync so returning accounts leave setup before any cloud-session prompt is presented.
    backend.account.onUserRefreshed = { [weak app, weak backend] user, afterSignIn in
      // The server's update channel, for a Mac where nobody chose Nightly updates themselves (app-wide, not per profile).
      if NightlyUpdates.isAvailable() { NightlyUpdates.applyServerChannel(user.updateChannel) }
      // Just signed in: that account's reports (and nothing from the one before).
      if afterSignIn, let backend { backend.reports.clear(); Task { await backend.reports.refresh() } }
      // Signed in, however: what asked for the account has its answer.
      if afterSignIn { backend?.signInAsk = nil }
      // A plan's link from the landing page that asked for the account goes on.
      if afterSignIn, let app { AppExtras.backendWiring?.signedIn(app) }
      app?.reconcileAccountOnboarding()
      if let app, let backend { AppExtras.sigmaOSAccount?.accountRefreshed(backend, app: app) }
      // Classic sidebar's switch: the account's flag, as the server says now.
      if let app, let profile = backend?.account.profile { AppDelegate.showClassicSidebar(profile.has(.classicSidebar), app: app) }
      // Developer mode's switch: the account's flag, as the server says now (a dev build has it anyway).
      if let app, let profile = backend?.account.profile { AppDelegate.showDeveloperMode(profile.has(.developer), app: app) }
    }
    // Signed out (a session the server ended keeps this data open): no account, no switch.
    let signedOut = backend.account.onSignedOut
    backend.account.onSignedOut = { [weak app] in
      signedOut?()
      if let app { AppDelegate.showClassicSidebar(false, app: app) }
      if let app { AppDelegate.showDeveloperMode(false, app: app) }
    }
    app.reconcileAccountOnboarding()
    let dataDirectory = options.dataDirectory
    let keyStore = Self.syncKeyStore(options: options)
    // Another device's request for the key may ask macOS to let Dew notify, as a site's notification may, except on dev
    // and test launches without --system-notifications.
    KeyRequestNotification.mayAskMacOS = !options.isDevOrTestLaunch || options.passthroughSwitches["system-notifications"] != nil
    later.service("services.sync") { [weak app, weak backend, weak env] in
      guard let app, let backend, let env else { return }
      app.installCloudSync(backend: backend, modals: env.modals, shortcuts: env.shortcuts, userDataDirectory: dataDirectory,
                           keyStore: keyStore)
    }
    later.service("services.backend") { [weak backend] in backend?.start() }
  }

  /// Classic sidebar's switch shown or not (`Preferences.classicSidebarShown`; the app's own launches only). A change of
  /// Classic sidebar ends a drag or hold as the switch does (`preferenceDidChange`); the Pinned section follows by itself.
  static func showClassicSidebar(_ shown: Bool, app: AppState) {
    guard AppServices.gatesClassicSidebar, app.preferences.classicSidebarShown != shown else { return }
    let was = app.preferences.classicSidebar
    app.preferences.classicSidebarShown = shown
    if app.preferences.classicSidebar != was { app.preferenceDidChange(.classicSidebar) }
  }

  /// Developer mode's switch shown or not (`Preferences.developerModeShown`; the app's own launches only): the account's
  /// `developer` flag, or a dev build. Hidden, developer mode is off and its tools stop.
  static func showDeveloperMode(_ flagged: Bool, app: AppState) {
    let shown = flagged || DeveloperMode.isDevBuild
    guard AppServices.gatesClassicSidebar, app.preferences.developerModeShown != shown else { return }
    app.preferences.developerModeShown = shown
    app.services.developer.settingChanged()
  }

  /// A Dew sign-in link (clicked in a page, opened by another app): checked with the backend, then the sign-in
  /// modal asks "Sign in as <email>?" — a page or app never signs in (or switches accounts) by itself. True when `url`
  /// was one.
  @discardableResult
  func handleDewURL(_ url: URL) -> Bool {
    guard let backend = appState?.backend, let link = DewMagicLink.parse(url, apiBase: backend.config.apiBase) else { return false }
    let env = commandSystem?.env
    // The sign-in card already over Settings asks there; otherwise the card opens as the modal.
    if appState?.requiresSignIn != true, env?.modals.shownSettingsSheetID != "signIn" { backend.signInAsk = nil; env?.modals.present(.signIn) }
    Task { @MainActor in await backend.account.completeMagicLink(link, confirm: true) }
    return true
  }

}
