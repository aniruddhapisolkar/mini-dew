import AppKit
import DewCore

/// `CommandContext` hooks for features that use Dew's server (they replace the protocol's "needs the backend"
/// defaults). Account actions are here; cloud sync is in `AppState+Sync.swift`. Dew Agent's hooks (chat
/// panel, explain, voice, summaries, rewording and translating pages in place) are the private side's.
extension AppState {
  /// The signed-in account's setup on this Mac (`DewAccount.SetupRoute`): never finished anywhere
  /// (or finished with nothing synced), the whole setup; finished on another Mac with a synced library, the short one.
  /// A server from before the flag: as before, an existing account skips setup and one the server made during this
  /// setup's sign-in (`isNew`) goes through it.
  func reconcileAccountOnboarding() {
    guard let account = backend?.account, account.isSignedIn, account.profile != nil, let route = account.setupRoute else { return }
    syncLibraryOnNewMac(account)
    // Set up on this Mac before the server kept the flag: it's finished, so the next Mac gets the short setup.
    if route != .serverWithoutFlag, account.profile?.setupFinished == false,
       OnboardingStateStore(userDataDirectory: services.dataDirectory).load().completed {
      account.reportSetupFinished()
    }
    guard let onboarding else { return }
    guard route == .serverWithoutFlag else { return onboarding.follow(route) }
    guard !account.isNewAccount else { return }
    onboarding.completeForReturningAccount()
    self.onboarding = nil
    refreshDisplayedTabs(immediately: true)
  }

  /// A returning account with a synced library, signing in on a new Mac (its own folder, setup pending here):
  /// auto-sync's Workspaces & Pages turns on by itself, so its workspaces come without asking. Once per account and
  /// folder: turned off later, it stays off. Data the account doesn't own (a shared Mac, another account's) keeps the
  /// guard (`SyncService.accountSeen`). Its Cookies switch follows the account's other Macs at the first join: on if one
  /// of them syncs cookies (`SyncService.carryCookiesOnJoin`).
  /// Set once auto-sync was turned on for the account's synced library here, or once setup's Sync step chose for them.
  static func syncLibraryKey(_ userID: String) -> String { "sync.autoOnForSyncedLibrary.\(userID)" }

  func syncLibraryOnNewMac(_ account: DewAccount) {
    // No sync yet (launch, before `installCloudSync`): nothing is marked done, and installing it comes back here.
    // Only while setup is pending in this window (signing in on a new Mac): never for a sign-in elsewhere (tests that
    // plant synced records included).
    guard onboarding != nil, account.profile?.hasSyncedLibrary == true, account.ownsOpenData, let sync = backend?.sync,
          let id = account.profile?.userID else { return }
    let key = Self.syncLibraryKey(id)
    guard !defaults.bool(forKey: key), !OnboardingStateStore(userDataDirectory: services.dataDirectory).load().completed else { return }
    defaults.set(true, forKey: key)
    sync.carryCookiesOnJoin(userID: id)
    guard !sync.autoSync.contains(.session) else { return }
    sync.setAutoSync(sync.autoSync.union(.session), showNotification: false)
  }

  func performBackendAction(_ action: BackendAction) {
    switch action {
    // The command logs out at once; Preferences › Account asks first.
    case .logOut: logOutOfDew()
    case .resetAccount: askResetAccount()
    case .checkForUpdates: checkForUpdates()
    // Every tip shows again, on every Mac (`Tips`), with Tips turned back on: a reset while they're
    // off would otherwise show nothing. What the hints learned starts over too (`HintSystem.reset`).
    case .resetNudges:
      preferences.enableNudges = true
      tips.resetAll()
      hints?.reset()
      showToast(ToastRequest(title: "Tips will show again", icon: "lightbulb", sentiment: .positive))
    }
  }

  /// Dew Agent's commands (Ask Dew, Summarize, Translate, …): nothing in a build without it.
  func performAIAction(_ action: AIAction, tabID: UUID?) {
    guard let chat = AppExtras.appChat else {
      // Without Dew Agent, Ask Dew is its panel with only the field (`AskDewPanel`): its key and button open it (the
      // panel takes the field's keyboard) and close it.
      if action == .toggleAssistant { toggleAskDewPanel() }
      return
    }
    chat.perform(action, tabID: tabID, in: self)
  }

  /// Ask Dew's panel in the right panel, open or closed (`AskDewPanel`).
  private func toggleAskDewPanel() {
    if rightPanel.showing, rightPanel.sideViewType == .assistant {
      rightPanel.showing = false
      return
    }
    rightPanel.sideViewType = .assistant
    rightPanel.showing = true
  }

  /// Check for updates: answered in the Update ready card, brought into sight (Checking…, Downloading…, Update ready,
  /// You're up to date, Couldn't check), not Sparkle's window (`AppUpdater`, `ReadyUpdateFlow`, `UpdateCardReveal`).
  func checkForUpdates() {
    guard let updater else {
      showToast(ToastRequest(title: "Updates are off", subtitle: "This build doesn't update itself.", icon: "arrow.down.circle"))
      return
    }
    updater.checkForUpdates()
  }

  func rewordPage(_ tabID: UUID?, prompt: String) { AppExtras.appChat?.reword(tabID, prompt: prompt, in: self) }

  /// Hindsight, for History and Settings (`HindsightService`).
  var hindsight: (any HindsightControlling)? { services.hindsight }

  // MARK: Account

  var activeDownloadCount: Int { downloads.activeEntries.count }
  var dewAgentRunningChatCount: Int { library.dewAgentRunningThreadCount }

  /// With "Continue agents after restarts" on, what a restart or a quit does to the agents working now, as far as known
  /// before it, by the same rule the next launch reads, for Dew Agent's chats and coding agents' runs alike. Nil
  /// with the setting off.
  var agentsAtRestart: AgentsAtRestart? {
    guard services.preferences.continueAgentsAfterRestarts else { return nil }
    var agents = AgentsAtRestart()
    AppExtras.appChat?.countAtRestart(&agents, in: self)
    return agents
  }

  /// The command logs out at once, unless downloads are running: Log out opens no account's data in place,
  /// which stops them, so it asks first and says so.
  func logOutOfDew(confirmed: Bool = false) {
    guard let backend, backend.account.isSignedIn else {
      // Signed out, Log out asks for a sign-in instead: the card on the data open now, whose "Skip for now" ends.
      if backend != nil {
        services.signInSkipped = false
        return
      }
      showToast(ToastRequest(title: "You're not signed in", subtitle: "Sign in from Settings › Account.", icon: "person.crop.circle"))
      return
    }
    if !confirmed, activeDownloadCount > 0, let modals = commandSystem?.env.modals {
      modals.present(.sensitiveOperation(AlertCatalog.logOut(activeDownloads: activeDownloadCount, logOut: { [weak self] in
        modals.dismiss()
        self?.logOutOfDew(confirmed: true)
      }, cancel: { modals.dismiss() })))
      return
    }
    backend.account.logOut()
    showToast(ToastRequest(title: "Logged out of Dew", subtitle: "Your workspaces and pages stay on this Mac.", icon: "hand.wave.fill"))
  }

  /// Reset account's dialog (`AlertCatalog.resetAccount`), from the command bar and the recovery code page: the same
  /// one Settings shows over itself (`resetAccountOperation`).
  func askResetAccount(newKey: Bool = false) {
    guard let modals = commandSystem?.env.modals else { return }
    modals.present(.sensitiveOperation(resetAccountOperation(newKey: newKey) { modals.present(.sensitiveOperation($0)) }))
  }

  /// The dialog's key, from the condition the reset itself uses
  /// (`LiveSyncService.resetKeepsKey`): no switch on a readable account; "Also make a new key" off on a Mac whose key the
  /// server has confirmed as the account's, on and locked on any other (none, not confirmed yet, or a sealed account's
  /// new epoch with no key sent yet).
  func resetKey(newKey: Bool) -> AlertCatalog.ResetKey {
    guard let live = liveSync, let keeps = live.resetKeepsKey else { return .readable }
    return keeps ? .here(newKey: newKey) : .notHere
  }

  /// Reset account's dialog; `show` shows it again when its switch changes.
  func resetAccountOperation(newKey: Bool, show: @escaping @MainActor (SensitiveOperation) -> Void) -> SensitiveOperation {
    AlertCatalog.resetAccount(resetKey(newKey: newKey), reset: { [weak self] newKey in
      // The person's alone: deleting the account's synced data, and maybe its key, isn't an agent's to confirm.
      if AgentInput.isActive {
        AgentInput.refused = "Only you can reset your Dew account."
        return
      }
      self?.resetDewAccount(newKey: newKey)
    }, changed: { [weak self] on in
      guard let self else { return }
      show(self.resetAccountOperation(newKey: on, show: show))
    }, cancel: {})
  }

  /// "Reset account" (confirmed in its dialog): deletes what's synced (`DELETE /v1/sync`: every record, a new epoch).
  /// The local session is kept — this build never wipes local data from an account action; with sync on,
  /// this Mac joins the new epoch and sends its session again. A sealed account keeps its key unless `newKey`
  /// (`LiveSyncService.resettingAccount`).
  func resetDewAccount(newKey: Bool = false) {
    guard let backend, let token = backend.account.token else {
      backend?.askToSignIn(for: nil)
      return
    }
    let live = liveSync
    Task { @MainActor [weak self] in
      do {
        if let live {
          // The epoch change that follows is this Mac's own: it joins the new epoch at once, while other Macs wait for its
          // session before asking.
          try await live.resetAccount(newKey: newKey)
        } else {
          try await backend.api.clearSync(sealing: true, token: token)
        }
        _ = try? await backend.account.refreshUser()
        self?.showToast(ToastRequest(title: "Synced data deleted", subtitle: "Your pages on this Mac are unchanged.",
                                     icon: "icloud.slash", sentiment: .positive))
      } catch {
        self?.showToast(ToastRequest(title: "Couldn't reset your account", subtitle: DewAPIError.from(error).errorDescription,
                                     icon: "exclamationmark.triangle.fill", sentiment: .negative))
      }
    }
  }
}
