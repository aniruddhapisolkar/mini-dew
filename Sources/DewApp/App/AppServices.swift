import AppKit
import Observation
import DewCore

/// What every browser window shares (one session can have several windows): the engine, the model and its
/// persistence, the runtime, preferences, downloads, undo and the app-wide systems (commands, extensions, passwords,
/// the backend, updates). Built once by `AppDelegate`; each window's `AppState` reads these through its own properties
/// of the same names, so a change made in one window is the same change in every other.
@MainActor
@Observable
final class AppServices {
  @ObservationIgnored let engine: any BrowserEngine
  @ObservationIgnored let database: AppDatabase
  @ObservationIgnored let session: SessionStore
  @ObservationIgnored let history: HistoryStore
  @ObservationIgnored let scheduler: ClockScheduler
  /// The open account's settings (`settings.plist` in its folder; the Mac's where its data isn't divided by account).
  @ObservationIgnored let defaults: UserDefaults
  /// This Mac's settings, whoever is signed in: the sign-in, the device id, what's new, the first-launch intro and crash
  /// records.
  @ObservationIgnored let machineDefaults: UserDefaults
  /// Which account owns the data this launch has open (nil where the Mac's data isn't divided by account).
  @ObservationIgnored let accountData: AccountData?
  /// Where this launch's data lives: the open account's folder (the root where the Mac's data isn't divided).
  @ObservationIgnored let dataDirectory: URL
  let library: BrowserLibrary
  let preferences: Preferences
  /// The tips seen (`Tips`), the account's.
  let tips: Tips
  /// Third-party cookies, default site permissions and "Never" notifications, given to the engine.
  let enginePreferences: EnginePreferences
  /// Which pages drop the notifications they create ("Notifications — From webpages").
  @ObservationIgnored let notificationMuting = WebNotificationMuting()
  let actions: BrowserActions
  @ObservationIgnored let runtime: TabRuntime
  let undoStack: UndoStack
  let downloads: DownloadsModel
  /// Pop-out mini-windows, whichever window they came from.
  @ObservationIgnored let miniWindows = MiniWindowRegistry()
  /// What agents need from the person while they can't see where it asks: the top-right cards (`NeedsYou`).
  @ObservationIgnored let needsYou = NeedsYou()
  /// The private side's objects for the whole app (`AppExtras`; `agentPicker`, … in `Private/`), one per
  /// type, made on first use.
  @ObservationIgnored let extras = ExtrasBag()
  /// The browser windows; also where model and engine side effects go (`actions.effects`, `runtime.host`).
  @ObservationIgnored private(set) var windows: BrowserWindows!
  @ObservationIgnored let keyHandlerBox = KeyHandlerBox()
  /// In-memory history for the command bar (loaded at `start()`, updated per visit).
  @ObservationIgnored let historyIndex = HistoryIndex()
  /// Command registry, keyboard pipeline, Lazy Search and command modals (installed by `AppDelegate`; they act on the
  /// active window: `BrowserWindows.activate`).
  @ObservationIgnored var commandSystem: CommandSystem?
  /// Extensions UX (`ExtensionsSystem`); the shell hosts its views.
  @ObservationIgnored var extensions: ExtensionsSystem?
  /// Connects Dew windows, tabs, library, history, downloads, and toasts to `WKWebExtensionController`.
  @ObservationIgnored private var _extensionHost: AnyObject?
  @available(macOS 15.4, *)
  var extensionHost: WebKitExtensionHost? {
    get { _extensionHost as? WebKitExtensionHost }
    set { _extensionHost = newValue }
  }
  /// Task Manager's list (`TaskManager`): the window, `dew tasks` and Dew Agent share one, so its CPU is since the last
  /// list any of them took.
  var taskManager: TaskManager {
    if let made = madeTaskManager { return made }
    let made = TaskManager(runtime: runtime, library: library) { [weak self] in self?.extensions?.controller }
    made.favoriteShownPrivately = { [weak self] tab in self?.windows?.showsFavoriteInPrivateWorkspace(tab) ?? false }
    madeTaskManager = made
    return made
  }
  @ObservationIgnored private var madeTaskManager: TaskManager?
  /// Built-in password manager (`PasswordsSystem`): suggestions over pages, title-bar key button.
  @ObservationIgnored var passwords: PasswordsSystem?
  /// Dew's backend: account, cloud sync, Dew Agent (installed by `AppDelegate.installBackend`).
  @ObservationIgnored var backend: DewBackend?
  /// The Mac woke: runs paused for credits check whether they're back.
  @ObservationIgnored private var creditWakeObserver: (any NSObjectProtocol)?
  /// The `dew` command line tool's socket (`AppDelegate.startCommandLineControl`).
  @ObservationIgnored var commandLine: DewControlServer?
  /// Live sync (`AppState+Sync.swift`). Observed: it's installed after the windows first draw (`later.service`), and the
  /// sidebar's encrypted sync cards (the recovery code nudge, another device's request) read it. Set once, so it costs
  /// nothing.
  var liveSync: LiveSyncService?
  /// Keeps the text of the pages the person reads, when they've turned it on (Hindsight).
  @ObservationIgnored var hindsight: HindsightService?
  /// Automatic updates (published builds only; installed by `AppDelegate.startUpdates`).
  @ObservationIgnored var updater: AppUpdater?
  /// "This page's project" for pages served from this Mac (`LocalProjects`).
  @ObservationIgnored private(set) var localProjects: LocalProjects!
  /// Automatic Picture in Picture: a video playing with sound floats when its page is left (`AutoPictureInPicture`).
  @ObservationIgnored private(set) var autoPictureInPicture: AutoPictureInPictureController!
  /// Developer mode's tools (`DeveloperTools`): started by its switch.
  @ObservationIgnored private(set) var developer: DeveloperTools!
  /// Page tweaks in pages (`PageTweakRuntime`), installed once the app's own load hooks are set.
  @ObservationIgnored private(set) var pageTweaks: PageTweakRuntime!
  /// What extensions open by themselves, and "From folders on your Mac", wait for the tour after Set Up
  /// (`ExtensionPagesAfterTour`).
  @ObservationIgnored private(set) var extensionPagesAfterTour: ExtensionPagesAfterTour!
  /// Suggestions: what Dew saw on this Mac, in the account's folder, never synced.
  @ObservationIgnored private(set) var suggestions: Suggestions!
  /// The downloaded update waiting for a restart ("0.0.4"): the Update ready card under the pages (`UpdateReadyCard`).
  var readyUpdateVersion: String?
  /// What that card shows: Update ready, Restarting…, Downloading…, Couldn't download, or Check for updates' answers
  /// (`ReadyUpdateFlow`). With no update ready it shows only for a state other than `.ready`.
  var updateCardState = UpdateCardState.ready
  /// The card was brought into sight for Check for updates (`UpdateCardReveal`): Update ready's icon plays again.
  var updateCardReveals = 0
  /// Check for updates' answer is being brought into sight (`UpdateCardReveal`): for that time the card takes the card
  /// place over a crash note, a nudge or a tip.
  var updateCardAnswering = false
  /// The pointer is over the card: an answer that goes by itself stays (`UpdateCardReveal`).
  @ObservationIgnored var updateCardHovered = false
  /// The note after the app (or a page) quit unexpectedly in an earlier run, until acted on: the card under the pages
  /// (`CrashNoteCard`, `AppDelegate.lookForPreviousRunCrashes`).
  var crashNote: CrashNote?
  /// The private side's objects whose coming and going views follow (`tidyTabs`, `dewAgentChat` in `Private/`), by
  /// name: kept here so reading one is observed.
  var observedExtras: [String: AnyObject] = [:]
  /// The setup after sign-in, in the window's card (`SetupView`; nil once finished / skipped).
  var onboarding: OnboardingSystem?
  /// Tips: the tour after setup and the hints that follow it, for this account's data (`HintSystem`; installed by
  /// `AppDelegate.openAccountData`).
  var hints: HintSystem?
  /// Signed out → the sign-in card, signed in → setup (still the card), then the browser.
  /// Automation explicitly opts out; account E2E turns this on for the welcome-window tests.
  var enforcesAccountGate = !AppDelegate.isAutomatedRun
  /// Signed out, or signed in to a new account that is still being asked its name (the server makes the account at the
  /// code, before "What should we call you?").
  /// Skipped ("Skip for now" on the sign-in card) stays out of it, until setup's Sync asks for an account
  /// (`setupAsksSignIn`).
  /// A skip covers no account's data only: an account's folder left open by a session that ended keeps its card.
  var requiresSignIn: Bool {
    let skipped = signInSkipped && !setupAsksSignIn
    guard enforcesAccountGate, let account = backend?.account else { return enforcesAccountGate && !skipped }
    if account.signInStep == .askForName { return true }
    return !account.isSignedIn && !(skipped && account.accountData?.ownerID == nil)
  }
  /// "Skip for now" on the sign-in card: setup and the browser open signed out, on this Mac's own data; AI and Sync are
  /// what need an account, asked for after setup's Sync when either is on (Settings › Account signs
  /// in any time). Kept in the folder it covers (its `settings.plist`), across launches: a new, emptied or deleted folder
  /// has none, so Log out's new folder and data deleted in Finder show the card again. Chosen on this Mac's own data, that
  /// data counts as used without an account from then on (the sign-in card's This Mac row).
  var signInSkipped = false {
    didSet {
      guard signInSkipped != oldValue else { return }
      defaults.set(signInSkipped, forKey: Self.signInSkippedKey)
      if signInSkipped, let accountData, accountData.ownerID == nil {
        accountData.folders.markUsedWithoutAccount(folderNamed: accountData.folderName)
      }
    }
  }
  /// Setup's Sync asked for an account (AI or Sync on, none here): the sign-in card shows over setup, with "Not now"
  /// (`OnboardingSystem.asksForAccount`). Not kept: a relaunch opens setup on Sync again.
  var setupAsksSignIn = false

  /// A welcome screen with no account signed in: the sign-in card (`requiresSignIn`), and setup before an account (a new
  /// person's first setup, setup after Skip for now). Text size is each account's own (its data's Preferences), so none
  /// applies there: these screens are at Default. The browser after Skip for now is This Mac's own data's, at its own
  /// size. False until the backend is in (a launch's first window takes the open data's size, then `followTextSize`).
  var showsSignedOutWelcome: Bool {
    guard enforcesAccountGate, let account = backend?.account else { return false }
    return requiresSignIn || (onboarding != nil && !account.isSignedIn)
  }

  /// The size Dew's own text takes now: Default on a signed-out welcome screen, else the open data's Text size (an
  /// automated run's `TextSize.launchOverride` in its place).
  var shownTextSize: TextSize { showsSignedOutWelcome ? .default : TextSize.launchOverride ?? preferences.textSize }

  /// Applies `shownTextSize` now, and again each time a signed-out welcome screen comes or goes (Log out, a session the
  /// server ended, a sign-in, setup's start and end). Text size's own changes apply where they're made
  /// (`CommandContext.textSize`).
  func followTextSize() {
    DewType.apply(shownTextSize)
    textSizeWatch = StateObservation(value: { [weak self] in self?.showsSignedOutWelcome ?? false }, changed: { [weak self] _ in
      guard let self else { return }
      DewType.apply(self.shownTextSize)
    })
  }

  @ObservationIgnored private var textSizeWatch: StateObservation?

  /// A Mac joining an encrypted account that doesn't have its key yet: the page that lets it in (`dew://recovery-code`,
  /// led by the approve step) opens in front by itself, once per account here, after Set Up and the sign-in (never over
  /// them), once the Mac waits for the key (`LiveSyncService.waitsForKey`: not during its first download, whose end
  /// may bring iCloud Keychain's copy). Its Needs you card says the same while the page isn't showing.
  func watchJoinWait() {
    joinWaitWatch = StateObservation(read: { [weak self] in
      _ = self?.liveSync?.waitsForKey
      _ = self?.onboarding
      _ = self?.requiresSignIn
    }, changed: { [weak self] _ in self?.openJoinPageIfDue() })
    openJoinPageIfDue()
  }

  @ObservationIgnored private var joinWaitWatch: StateObservation?

  static func joinPageOpenedKey(_ account: UUID) -> String { "sync.joinPageOpened.\(account.uuidString)" }

  private func openJoinPageIfDue() {
    guard let live = liveSync, live.isActive, live.waitsForKey, onboarding == nil, !requiresSignIn,
          let account = live.syncedAccountID, let app = windows?.active, !app.isClosed else { return }
    let key = Self.joinPageOpenedKey(account)
    guard !defaults.bool(forKey: key) else { return }
    defaults.set(true, forKey: key)
    app.openRecoveryCodePage()
  }
  static let signInSkippedKey = "signInSkipped"

  /// The open folder's "Skip for now". Builds before it was kept per folder kept it in the Mac's settings: that goes to
  /// the folder once, when it's the one no account has (the data that skip was for), and leaves the Mac's either way, so
  /// no later folder inherits it. Where the data isn't divided by account the Mac's settings are the folder's.
  static func signInSkipped(in defaults: UserDefaults, machineDefaults: UserDefaults, accountData: AccountData?) -> Bool {
    if let accountData, defaults !== machineDefaults, machineDefaults.object(forKey: signInSkippedKey) != nil {
      if accountData.ownerID == nil, machineDefaults.bool(forKey: signInSkippedKey) { defaults.set(true, forKey: signInSkippedKey) }
      machineDefaults.removeObject(forKey: signInSkippedKey)
    }
    return defaults.bool(forKey: signInSkippedKey)
  }
  /// Hook for the command bar: open "Lazy Search", optionally editing a tab's URL.
  @ObservationIgnored var openCommandBar: (@MainActor (_ request: CommandBarRequest) -> Void)?
  /// ⌥⌘N's floating bar (`QuickSearchPanel`, owned by the app delegate).
  @ObservationIgnored var showQuickSearch: (@MainActor () -> Void)?
  /// Closes ⌥⌘N's bar (`QuickSearchPanel.hide`), before what was picked in it opens.
  @ObservationIgnored var hideQuickSearch: (@MainActor () -> Void)?
  /// The display ⌥⌘N's bar was last shown on (`QuickSearchPanel.screen`): what's picked in it opens there.
  @ObservationIgnored var quickSearchScreen: (@MainActor () -> NSScreen?)?

  /// Whether ⌥ was held as Dew opened: read once, at the first library's load, so another account's data opened later
  /// in the same launch starts the same way.
  static let openedWithOption = NSEvent.modifierFlags.contains(.option)

  /// The data folder's database file.
  nonisolated static func databaseURL(in userDataDirectory: URL) -> URL {
    userDataDirectory.appendingPathComponent(AccountDataFolders.databaseFileName)
  }

  /// Known early-window size during cold launch before `MainWindowController` attaches `app.window`, avoiding a
  /// synchronous `NSScreen.screens` IPC inside `preferredBrowserSizeForNewPage`.
  @ObservationIgnored var earlyWindowSize: CGSize?
  /// Tiny snapshot of pre-fetched `appState` rows from `LaunchPrefetch` so `PreparedRows` is freed immediately after
  /// `init` while `start()` avoids synchronous SQLite reads for startup flags. Cleared at the end of `start()`.
  @ObservationIgnored private var initialAppState: [String: String?]?
  /// `PinnedSection.isEnabled` value under which `SessionStore.loadLibrary` already normalized every workspace.
  @ObservationIgnored private var normalizedPinnedSectionEnabled: Bool?

  /// - Parameter installUserScripts: Pass `false` only when the caller synchronously installs the combined script set
  ///   (for example via `installPasswords`) in the same main-actor turn before any browser is created.
  init(engine: any BrowserEngine, userDataDirectory: URL, defaults: UserDefaults = .standard, machineDefaults: UserDefaults? = nil,
       accountData: AccountData? = nil, installUserScripts: Bool = true) throws {
    self.engine = engine
    self.defaults = defaults
    self.machineDefaults = machineDefaults ?? defaults
    signInSkipped = Self.signInSkipped(in: defaults, machineDefaults: self.machineDefaults, accountData: accountData)
    self.accountData = accountData
    LaunchMarks.mark("services.initStart")
    dataDirectory = userDataDirectory
    Self.servicesMade += 1
    let dbURL = Self.databaseURL(in: userDataDirectory)
    // At a launch the database was opened and the library's rows read on another thread while the engine started
    // (`LaunchPrefetch`); here, if that read failed or didn't run.
    LaunchMarks.mark("db.openStart")
    let early = LaunchPrefetch.takeLibrary(for: dbURL)
    database = try early?.database ?? AppDatabase.open(at: dbURL)
    if Self.servicesMade == 1 { Self.launchDatabaseOpenedHere = early == nil }
    LaunchMarks.mark("db.opened")
    // Classic sidebar: off for a new account, its switch only the flagged accounts' (`Preferences.prepareLaunch`).
    // Automated runs and unit tests start as an account without the flag does: off, no switch (`Preferences`' defaults).
    // Developer mode's switch (`DeveloperMode`): a Debug build or a dev id has it, on; otherwise only the accounts with
    // the server's `developer` flag, as the Mac last stored the account, until the check-in says (`BackendWiring`).
    // Automated runs and unit tests turn it on themselves.
    if Self.gatesClassicSidebar {
      let flagged = DewAccount.storedFlags(in: self.machineDefaults)?.contains(DewFlag.developer.rawValue) ?? false
      Preferences.developerModeShownDefault = DeveloperMode.isDevBuild || flagged
      Preferences.developerModeDefault = DeveloperMode.isDevBuild
    }
    if Self.gatesClassicSidebar {
      Preferences.prepareLaunch(in: defaults, flags: DewAccount.storedFlags(in: self.machineDefaults)) {
        OnboardingStateStore(userDataDirectory: userDataDirectory).load().completed
      }
    }
    // Before the library loads: its tidy-up puts the Pinned section's pages first only with the section on.
    PinnedSection.isEnabled = Preferences.pinnedSectionEnabled(in: defaults)
    let library = try SessionStore.loadLibrary(from: database, rows: early?.rows)
    initialAppState = early?.rows?.appStateValues
    normalizedPinnedSectionEnabled = PinnedSection.isEnabled
    LaunchMarks.mark("services.libraryLoaded")
    // A failed tidy-up never stops a launch: the rows wait for the next one.
    try? SessionStore.deleteRowsLeftOut(by: library, in: database, rows: early?.rows)
    LaunchMarks.mark("services.rowsTidied")
    // A Dew Agent run Dew didn't save on its way out (a crash, a force quit): back from its run journal as a quit would have
    // saved it (`DewExtras.core`'s `libraryRead`). A journal that can't be read never stops a launch.
    do { try DewExtras.core?.libraryRead(library, in: database) } catch { NSLog("Dew: run journals not read: %@", String(describing: error)) }
    // ⌥ held while Dew opened: it starts with every tweak off, the way out of one that breaks things.
    library.tweaksHeldThisLaunch = Self.openedWithOption
    self.library = library
    // Custom icons saved under another folder (the Mac's root, before each account had its own data) are this folder's.
    WorkspaceIconFiles.relocate(library.workspaces + library.archivedWorkspaces, to: userDataDirectory)
    LaunchMarks.mark("services.iconsRelocated")
    session = SessionStore(database: database, library: library)
    scheduler = ClockScheduler()
    preferences = Preferences(defaults: defaults)
    history = HistoryStore(database: database, recording: preferences.historyRecording)
    if let filename = preferences.customHomepageBackgroundFile {
      HomepageBackgroundStore.activate(filename: filename, in: userDataDirectory)
    }
    // Settings › Advanced › Experimental "Per-page profiles": the library reads it for every page's profile, before any
    // browser is made.
    library.perPageProfiles = preferences.perPageProfiles
    preferences.onPerPageProfilesChange = { [weak library, weak preferences] in
      guard let library, let preferences else { return }
      library.perPageProfiles = preferences.perPageProfiles
    }
    // "Your buttons": a deleted command tweak's buttons go with it (here or by sync); one that's only off stays, hidden.
    library.tweakRemoved.append { [preferences] id in preferences.buttonLayout.removeCommand(UserCommands.id(id)) }
    // A drawn symbol a command's icon names is in use: never trimmed past the cap (`BrowserLibrary.trimDrawnSymbols`).
    library.feedsDrawnSymbolCatalog = true
    library.drawnSymbolInUse = { [preferences] id in preferences.buttonLayout.icons.values.contains(.custom(DrawnSymbol.text(for: id))) }
    let onboardingCompleted = LaunchPrefetch.onboardingState(for: userDataDirectory)?.completed
      ?? OnboardingStateStore(userDataDirectory: userDataDirectory).load().completed
    tips = Tips(defaults: defaults, isOn: { [preferences] in preferences.enableNudges },
                newHere: !onboardingCompleted)
    AnimationPolicy.app = AnimationPolicy(enabled: preferences.enableAnimations)
    enginePreferences = EnginePreferences(engine: engine, preferences: preferences) { [library] in library.defaultPagePreference }
    let sidePageMemory = WorkspaceSidePageMemory(defaults: defaults)
    sidePageMemory.prune(keeping: Set(library.workspaces.map(\.id)))
    actions = BrowserActions(library: library, preferences: preferences, sidePageMemory: sidePageMemory)
    runtime = TabRuntime(engine: engine, library: library, actions: actions, preferences: preferences, history: history)
    undoStack = UndoStack()
    downloads = DownloadsModel(scheduler: scheduler)
    LaunchMarks.mark("services.beforeWindows")
    windows = BrowserWindows(services: self)
    // A page's own profile changed (its menu, another Mac, the switch, a profile added or deleted): loaded pages move to
    // the cookie jar they belong in now.
    library.onPageProfilesChange = { [weak windows = self.windows] tabs in windows?.pageProfilesDidChange(tabs) }
    needsYou.start(services: self)
    runtime.preferredBrowserSize = { [weak self] tab in
      self?.preferredBrowserSize(for: tab) ?? .zero
    }
    runtime.onBrowserBeforeLoad = { [weak windows = self.windows] tab, _ in
      guard let windows else { return }
      for app in windows.open
      where !app.isClosed && app.displayedPrimaryTab === tab && !app.requiresSignIn
         && app.onboarding == nil && app.presentationHold == nil {
        app.attachPrimaryBrowserImmediately?(tab)
        break
      }
    }
    runtime.onFirstLoadStarted = { [weak windows = self.windows] tabID in
      guard let windows else { return }
      for app in windows.open {
        (app.mainBrowserContainer as? any PreFirstLoadCoverHiding)?.hidePreFirstLoadCover(for: tabID)
        (app.sideBrowserContainer as? any PreFirstLoadCoverHiding)?.hidePreFirstLoadCover(for: tabID)
      }
    }
    AppExtras.core?.runtimeReady(self)
    extensionPagesAfterTour = ExtensionPagesAfterTour(runtime: runtime, defaults: defaults, setupDone: onboardingCompleted)
    // Tips start once the windows are there (nil until then: where the tour is isn't known yet).
    extensionPagesAfterTour.tourHolds = { [weak self] in self?.hints.map(\.holdsSidebarNudges) }
    extensionPagesAfterTour.imports = { [weak self] in self?.extensions?.importedInstalls ?? [:] }
    extensionPagesAfterTour.folderPageWaits = { [weak self] in self?.extensions?.opensUnpackedPageAfterSetup ?? false }
    extensionPagesAfterTour.openFolderPage = { [weak self] in self?.extensions?.openUnpackedExtensionsPageAfterSetup() }
    pageTweaks = PageTweakRuntime(services: self)
    localProjects = LocalProjects(defaults: self.machineDefaults, preferences: preferences, library: library, runtime: runtime)
    developer = DeveloperTools(services: self)
    autoPictureInPicture = AutoPictureInPictureController(services: self)
    autoPictureInPicture.start()
    suggestions = Suggestions(file: userDataDirectory.appendingPathComponent("suggestions.json"),
                              preloadedMemory: LaunchPrefetch.takeSuggestionMemory(for: userDataDirectory))
    suggestions.isOn = { [preferences] in preferences.suggestions }
    installSuggestionMakers()
    actions.effects = windows
    runtime.host = windows
    // A closed page's browser closes after the window's commit that shows the next page (`TabRuntime.unload(_:afterCommit:)`),
    // and waits while a window's next-turn refresh (the next page's) hasn't run yet. `DEW_CLOSE_UNLOAD_NOW=1` (or an
    // earlier switch of the lane): at once, as before.
    runtime.closesBrowsersAfterCommit = !SidebarDragFixes.closeUnloadsNow
    runtime.holdsClosesAfterCommit = { [weak windows = self.windows] in windows?.open.contains { $0.nextTurnRefreshPending } ?? false }
    // E2E runs drive pages and count what's loaded and freed: a page loading ahead by itself (`loadPageAfterClosing`)
    // would be one more. Off there unless the run asks (`DEW_E2E_LOAD_AHEAD=1`); its own spec turns it on.
    runtime.loadsPageAfterClosing = !TestLaunch.isE2E() || ProcessInfo.processInfo.environment["DEW_E2E_LOAD_AHEAD"] == "1"
    // Watching clicks from the start: the session's first ⌘⌥-click is known by its keys too, not by those still held.
    _ = LinkClickModifiers.shared
    // Pointer action: link-command-click, link-shift-click, link-peek
    runtime.linkClickModifiers = { LinkClickModifiers.shared.current() }
    runtime.onVisitRecorded = { [weak self] result, tabID in
      self?.historyIndex.noteVisit(result, tabID: tabID)
      self?.liveSync?.visitRecorded()
      self?.hindsight?.navigated(tabID: tabID)
    }
    runtime.onHistoryTitleUpdated = { [weak self] visitID, url, title in
      self?.historyIndex.updateTitle(title, forVisitID: visitID, url: url)
    }
    // Page icons outlive the session: the next launch shows them before the pages load (`FaviconLoader`).
    FaviconLoader.shared.useDiskCache(at: userDataDirectory.appendingPathComponent("Favicons", isDirectory: true))
    // The sidebar's icons stay in memory while their pages are here: a workspace switch draws them in its first frame.
    FaviconLoader.shared.keptPages = { [weak library = self.library] in library.map { $0.allTabs + $0.allFavorites } ?? [] }
    runtime.onFavicon = { [weak runtime = self.runtime] tab, url, image in
      guard runtime?.isPrivate(tab) == false else { return }   // its row uses `liveState.faviconImage`; nothing kept
      FaviconLoader.shared.store(image, for: url)
    }
    PageScripts.youTubeHardwareVideo = preferences.preferHardwareVideoOnYouTube
    PageScripts.notificationFilterNeeded = preferences.notificationSetting != .all
    let publishedYouTubeCodec = YouTubeVideoCodec.applies(
      preferenceOn: PageScripts.youTubeHardwareVideo,
      hardwareDecodesAV1: PageScripts.effectiveHardwareDecodesAV1)
    LaunchMarks.mark("services.beforeUserScripts")
    if YouTubeVideoCodec.cachedHardwareDecodesAV1 == nil {
      YouTubeVideoCodec.warmHardwareAV1Decode { [weak self] supported in
        Task { @MainActor in
          guard let self else { return }
          let resolvedYouTubeCodec = YouTubeVideoCodec.applies(
            preferenceOn: self.preferences.preferHardwareVideoOnYouTube,
            hardwareDecodesAV1: supported)
          guard resolvedYouTubeCodec != publishedYouTubeCodec else { return }
          if let passwords = self.passwords {
            passwords.onUserScriptsChanged()
          } else if installUserScripts {
            self.engine.setUserScripts(PageScripts.all)
          }
        }
      }
    }
    if installUserScripts {
      engine.setUserScripts(PageScripts.all)
    }
    LaunchMarks.mark("services.initEnd")
  }

  /// Data from before the Pinned section, with it on (Classic sidebar off): its pinned pages and folders go
  /// above the hairline. The folders once (a folder holding pinned and unpinned pages is split), the first time the
  /// section is on on this Mac; a pinned subpage of an unpinned page every launch. With Classic sidebar on, nothing is
  /// touched, and the one-time update waits for the first time it's turned off (`AppServices.pinnedSectionSwitched`).
  static let saveFailureToastID = "session.saveFailed"

  /// The toast for a save that didn't go through (`SessionStore.onSaveFailure`, once per streak): sticky, in the active
  /// window (or the first one, if none is up yet).
  static func saveFailureToast(_ failure: SaveFailure) -> Toast {
    Toast(id: saveFailureToastID, title: "Dew can't save your changes",
          text: failure == .diskFull ? "Your Mac's disk is full. Free up some space and Dew saves them again."
                                     : "Dew keeps trying. If this doesn't go away, restart your Mac.",
          icon: "exclamationmark.triangle.fill", iconColorRole: .failure, sticky: true)
  }

  private func showSaveFailure(_ failure: SaveFailure, attempt: Int = 0) {
    guard let window = windows.active, !window.isClosed else {
      guard attempt < 10 else { return }
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(1))
        guard let self, self.session.failedSaves > 0 else { return }
        self.showSaveFailure(failure, attempt: attempt + 1)
      }
      return
    }
    _ = window.toasts.post(Self.saveFailureToast(failure))
  }

  /// The warning goes, and the person is told what was waiting is saved.
  private func showSaveRecovered() {
    for window in windows.open { window.toasts.dismiss(id: Self.saveFailureToastID) }
    guard let window = windows.active, !window.isClosed else { return }
    _ = window.toasts.post(Toast(title: "Your changes are saved", icon: "checkmark.circle.fill", iconColorRole: .success))
  }

  private func readLaunchAppState(_ key: String) -> String? {
    if let initialAppState { return initialAppState[key] ?? nil }
    return session.readAppState(key)
  }

  func settlePinnedSection(alreadyNormalized: Bool = false) {
    // Classic sidebar: only side pages let go of a pin they can't have (`PinnedSection.repair`).
    guard PinnedSection.isEnabled else { return actions.repairPinnedSections() }
    let migrated = readLaunchAppState(AppStateKey.didMigratePinnedSection) != nil
    actions.repairPinnedSections(migrating: !migrated)
    if !alreadyNormalized {
      for workspace in library.workspacesArray + library.archivedWorkspacesArray { FolderLayout.normalize(workspace) }
    }
    if !migrated {
      // Saved before it's marked done: a quit in between would leave the folders as they were for good. A save that
      // didn't go through (a full disk) leaves it to run again next time.
      if session.flushSynchronously() {
        session.writeAppState(AppStateKey.didMigratePinnedSection, "1")
        initialAppState?[AppStateKey.didMigratePinnedSection] = "1"
      }
    }
  }

  /// Tags become shelves (`TagShelves.settle`), once on this Mac: read off the main actor, added in one change, saved,
  /// then marked done only once saved; a quit or a failed write runs it again next time, adding nothing twice.
  func settleTagShelves() {
    guard readLaunchAppState(AppStateKey.didShelveTags) == nil else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      await TagShelves.settle(history: self.history, library: self.library, session: self.session)
    }
  }

  /// Classic sidebar flipped: the Pinned section comes in (its one-time update of older data the first time, pinned pages
  /// above the line) or goes (nothing moves: the pages stay in the order they have). Every window's list keeps the rows
  /// both sidebars have, and only the rest come or go (`TabListController.keepRowsAcrossSwitch`).
  func pinnedSectionSwitched() {
    guard PinnedSection.isEnabled != preferences.pinnedSectionEnabled else { return }
    PinnedSection.isEnabled = preferences.pinnedSectionEnabled
    settlePinnedSection()
    for app in windows.open { app.dragController.tabList?.rebuildForPinnedSectionSwitch() }
  }

  /// Set when cold launch applies `enginePreferences.applyAll()` early before the restored/external browser starts, so
  /// `start(later:)` skips a duplicate pass over every engine preference.
  var didApplyInitialEnginePreferences = false

  func applyInitialEnginePreferencesIfNeeded() {
    guard !didApplyInitialEnginePreferences else { return }
    didApplyInitialEnginePreferences = true
    enginePreferences.applyAll()
    runtime.savedSiteSettings.profileWillLoad(.shared)
  }

  /// First launch: seed a workspace; then start autosave, suspension and the history index (once, for every window).
  /// `later`: where the background parts the window doesn't show start (Hindsight's watch, the suspension pass, the
  /// flight recorder's file load, the memory watch, the connection watch): at a launch, after the window's first frame
  /// (`LaunchAfterShow.service`); by default, here.
  func start(later: @MainActor (String, @escaping () -> Void) -> Void = { $1() }) {
    // Before the first pages load: the engine keeps the values and gives them to every profile once it's ready.
    applyInitialEnginePreferencesIfNeeded()
    let ws = actions.ensureWorkspaceExists()
    // Quick: always there, nothing in it pinned (a Mac on an earlier build may have sent one).
    let quick = actions.ensureQuick()
    if quick.settleQuick() { FolderLayout.normalize(quick) }
    // Agents: always there, after Junk drawer, in a build with agents (`AppExtras`), its chats and folders saved under
    // Dew Agent's earlier name renamed.
    if AppExtras.isPresent { actions.ensureAgents(renamingFormerTitles: true) }
    // Agent runs the last quit cut off (or a crash): the private side carries on with them or asks.
    let interrupted = library.interruptedAtLoad
    library.interruptedAtLoad = []
    AppExtras.core?.libraryLoaded(self, interrupted: interrupted, later: later)
    PinnedSection.isEnabled = preferences.pinnedSectionEnabled
    preferences.onClassicSidebarChange = { [weak self] in self?.pinnedSectionSwitched() }
    let alreadyNormalized = normalizedPinnedSectionEnabled == PinnedSection.isEnabled
    normalizedPinnedSectionEnabled = nil
    settlePinnedSection(alreadyNormalized: alreadyNormalized)
    settleTagShelves()
    if ws.tabs.isEmpty && library.workspaces.count == 1 && readLaunchAppState(AppStateKey.didSeedDefaultWorkspace) == nil {
      session.writeAppState(AppStateKey.didSeedDefaultWorkspace, "1")
    }
    initialAppState = nil
    // A save that doesn't go through (a full disk) is tried again; the person is told once, and when it's saved.
    session.onSaveFailure = { [weak self] failure in self?.showSaveFailure(failure) }
    session.onSaveRecovered = { [weak self] in self?.showSaveRecovered() }
    // Kept here: cheap (a hook, and a flush only once something changed), and it saves what this turn changes.
    session.startAutosave()
    // Repeating work and watches nothing in the first picture reads: after it, in this order, at a launch.
    later("services.hindsight") { [weak self] in self?.hindsight?.start() }
    later("services.suspension") { [weak self] in self?.startSuspensionTimer() }
    // Developer mode's tools, when its switch is on (`DeveloperTools`); nothing otherwise.
    later("services.developer") { [weak self] in self?.developer.start() }
    // The recorder itself is made here: its `openedAt` is when this data opened (the report's log and which crash dumps
    // are this account's start there, and this run's span in the file), "Dew opened" leads this run's events, and its
    // watches (sleep, wake, heat, low power) miss nothing; only the file load waits.
    openFlightRecorder()
    later("services.flightRecorder") { [weak self] in self?.startFlightRecorder() }
    later("services.memoryWatch") { [weak self] in self?.startMemoryPressureWatch() }
    // Agents' 7-day sweep: after the first picture (so its toast has a window), whenever Dew
    // comes to the front, and at the next deadline.
    later("services.agentSweep") { [weak self] in
      // Older builds' empty New chats go first, once a launch.
      self?.actions.removeEmptyHubChats()
      self?.sweepAgentThreads()
    }
    agentSweepObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                                queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.sweepAgentThreads()
        // Runs paused for credits: credits added elsewhere show up when Dew comes to the front.
        if let backend = self?.backend { AppExtras.core?.creditsMayHaveChanged(backend) }
      }
    }
    creditWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                                           queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { if let backend = self?.backend { AppExtras.core?.creditsMayHaveChanged(backend) } }
    }
    // The error card retries a failed page at once when the Mac's connection comes back (`ErrorAutoRetry`), and only
    // pages really on screen: checked again when a window is minimized, covered or uncovered, or the app hidden. The
    // monitor's first answer comes from its own queue, after this turn either way.
    connectivity.onChange = { [weak runtime = self.runtime] online in runtime?.errorRetry.setOnline(online) }
    later("services.connectivity") { [weak self] in
      self?.connectivity.start()
      self?.connectivityStarted = true
    }
    runtime.isOnScreen = { [weak windows = self.windows] tab in windows?.isOnScreen(tab) ?? false }
    // The account's last active day (its other Macs read it: `Tips`): a key pressed, a click or a scroll in Dew by the
    // person, not a launch (macOS reopens Dew after a restart, an update relaunches it), coming to the front, or `dew ui`
    // driving Dew (`AutofillSystem.isPersonEvent`). Once a day: the check until then is one comparison, made first
    // (the person check walks Dew's own recent inputs), unless `DEW_KEY_PATH_FULL=1`.
    // Pointer action: none — notes the account was used today
    activityMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) {
      [weak tips] event in
      MainActor.assumeIsolated {
        guard let tips, KeyPathSwitch.full || !tips.activeNotedToday() else { return }
        if AutofillSystem.isPersonEvent(event) { tips.noteActive() }
      }
      return event
    }
    for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                 NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
      onScreenObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak runtime = self.runtime] _ in
        MainActor.assumeIsolated { runtime?.errorRetry.refreshAll() }
      })
    }
    // History index load and Lazy Search prewarm aren't needed for the window's first frame (`LaunchAfterShow.service`).
    later("services.historyIndex") { [weak self] in
      guard let self, !self.stopped else { return }
      self.historyIndexLoadTask = Task { @MainActor [weak self] in
        guard let self, !self.stopped else { return }
        await self.historyIndex.load(from: self.history)
        guard !Task.isCancelled, !self.stopped else { return }
        self.commandSystem?.prewarmLazySearch()
      }
    }
  }

  /// The flight recorder: a health sample every 30 s and the journal, kept in the data folder's `Diagnostics`.
  @ObservationIgnored private(set) lazy var flightRecorder = FlightRecorder(
    folder: dataDirectory.appendingPathComponent("Diagnostics", isDirectory: true), openedBySwitch: Self.servicesMade > 1,
    launches: Self.recordLaunch(in: machineDefaults))

  /// The last 50 times Dew launched, kept in the Mac's defaults (every account's): this process's added once.
  static func recordLaunch(in defaults: UserDefaults) -> [Date] {
    let key = "flightRecorder.launches"
    var times = (defaults.array(forKey: key) as? [Double]) ?? []
    if !launchRecorded {
      launchRecorded = true
      times = Array((times + [Date().timeIntervalSince1970]).suffix(50))
      defaults.set(times, forKey: key)
    }
    return times.map { Date(timeIntervalSince1970: $0) }
  }
  private static var launchRecorded = false
  /// How many data openings this process has had: more than one, and this one replaced another account's.
  /// The app's own launches: Classic sidebar's switch goes by the account's flag, its default off. Not automated runs
  /// or unit tests.
  static var gatesClassicSidebar: Bool {
    !AppDelegate.isAutomatedRun && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
  }
  private static var servicesMade = 0
  /// Where this launch's database was first opened: true here (serially, after the engine started), false on the
  /// prefetch thread (`LaunchPrefetch`); nil before the launch's services exist. Tests read it (launch stress).
  private(set) static var launchDatabaseOpenedHere: Bool?
  /// What Help's send sheet attaches (`CommandEnvironment.diagnostics`).
  @ObservationIgnored private(set) lazy var reportDiagnostics = ReportDiagnosticsProvider(services: self)
  /// Look up which renderers each page uses (`TabRuntime.rendererLabels`) on the fifth sample (avoid a `DEW_MSG_PROCESS`
  /// IPC burst across all renderers at t = 30 s).
  @ObservationIgnored private var samplesSinceSites = 0
  private static var notedLaunch = false
  @ObservationIgnored private var healthObservers: [any NSObjectProtocol] = []
  @ObservationIgnored private var memoryPressureSource: DispatchSourceMemoryPressure?
  @ObservationIgnored private let connectivity = ConnectivityMonitor()
  @ObservationIgnored private var onScreenObservers: [any NSObjectProtocol] = []
  @ObservationIgnored private var activityMonitor: Any?
  @ObservationIgnored private var memoryBudgetTimer: Task<Void, Never>?
  @ObservationIgnored private var suspensionTimer: Task<Void, Never>?
  /// Agents' next sweep (`sweepAgentThreads`), and Dew coming to the front's.
  @ObservationIgnored private var agentSweepTimer: Task<Void, Never>?
  @ObservationIgnored private var agentSweepObserver: (any NSObjectProtocol)?
  @ObservationIgnored private var historyIndexLoadTask: Task<Void, Never>?
  @ObservationIgnored private var stopped = false
  @ObservationIgnored private var connectivityStarted = false
  @ObservationIgnored private var flightRecorderLoadStarted = false

  /// Which background parts of `start` have started (E2E: they wait for the window's first frame at a launch).
  var backgroundStarted: (suspension: Bool, flightRecorder: Bool, memoryWatch: Bool, connectivity: Bool) {
    (suspensionTimer != nil, flightRecorderLoadStarted, memoryPressureSource != nil, connectivityStarted)
  }

  /// Another account's data opens in this process (`AppDelegate.switchAccountData`), first step: nothing of this data
  /// runs any more (timers, live sync, autosave after a last flush, the backend), and what the engine does while its
  /// pages close isn't saved (as at quit).
  func stop() {
    stopped = true
    historyIndexLoadTask?.cancel()
    historyIndexLoadTask = nil
    memoryBudgetTimer?.cancel()
    suspensionTimer?.cancel()
    agentSweepTimer?.cancel()
    agentSweepTimer = nil
    if let agentSweepObserver { NotificationCenter.default.removeObserver(agentSweepObserver) }
    agentSweepObserver = nil
    if let creditWakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(creditWakeObserver) }
    creditWakeObserver = nil
    memoryPressureSource?.cancel()
    memoryPressureSource = nil
    stopFlightRecorder(quitting: false)
    connectivity.stop()
    onScreenObservers.forEach(NotificationCenter.default.removeObserver)
    onScreenObservers = []
    if let activityMonitor { NSEvent.removeMonitor(activityMonitor) }
    activityMonitor = nil
    commandLine?.stop()
    liveSync?.stop()
    hindsight?.stop()
    hints?.stop(quitting: false)
    session.flushSynchronously()
    session.stopAutosave()
    backend?.stop()
    runtime.onVisitRecorded = nil
    runtime.onHistoryTitleUpdated = nil
    runtime.onFavicon = nil
    runtime.onFirstLoadStarted = nil
    runtime.onBrowserBeforeLoad = nil
    developer.stop()
    runtime.discardSpareBrowser()
  }

  /// After the switch: the systems built on this data let go of it and of each other (they hold each other, and the
  /// windows hold these services), so nothing of it stays alive.
  func letGo() {
    windows.forgetAll()
    commandSystem = nil
    extensions = nil
    passwords = nil
    backend = nil
    liveSync = nil
    updater = nil
    commandLine = nil
    AppExtras.core?.letGo(self)
    onboarding = nil
    hints = nil
    openCommandBar = nil
    showQuickSearch = nil
    hideQuickSearch = nil
    actions.effects = nil
    runtime.host = nil
  }

  /// Last step, once the pages are closed: the database closes once its writes are in. Any later read or write of it
  /// fails rather than reaching the file.
  func closeDatabase() async {
    await session.waitForPendingWrites()
    database.close()
  }

  /// Agents' threads untouched for over 7 days archive (`BrowserActions.sweepAgentThreads`, on its
  /// injected clock), with a toast and Undo while Dew is in front; then the next sweep waits for the next deadline
  /// (`nextAgentSweep`), at least a minute away. Run at launch, on activation, and by its own timer.
  func sweepAgentThreads() {
    agentSweepTimer?.cancel()
    actions.sweepAgentThreads(announce: NSApp.isActive)
    let now = actions.agentClock()
    let wait = max(60, actions.nextAgentSweep(after: now).timeIntervalSince(now))
    agentSweepTimer = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(wait))
      guard !Task.isCancelled else { return }
      self?.sweepAgentThreads()
    }
  }

  /// Hidden pages are freed when macOS says memory is short, or when the app's processes pass their budget (a third of
  /// the Mac's memory, 2.1 GB at 8 GB or less: `PressureRelief.budgetBytes`; checked every 30 s, off the main thread):
  /// `TabRuntime.relieveMemoryPressure`.
  private func startMemoryPressureWatch() {
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    source.setEventHandler { [weak self, weak source] in
      guard let event = source?.data else { return }
      let level: PressureRelief.Level = event.contains(.critical) ? .critical : .warning
      Task { @MainActor [weak self] in await self?.relieveMemoryPressure(level) }
    }
    source.resume()
    memoryPressureSource = source
    memoryBudgetTimer = Task { @MainActor [weak self] in
      var firstTick = true
      while true {
        // The first periodic census: past the post-launch fresh-idle window (75 s, well before 2-min settled idle), or
        // 25 s on a Mac with 8 GB or less (`PressureRelief.firstCheckDelay`); macOS memory pressure notifications
        // (`memoryPressureSource`) still fire immediately.
        let delay = firstTick ? PressureRelief.firstCheckDelayOnThisMac : FlightRecorder.sampleInterval
        firstTick = false
        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        guard let self else { return }
        // Off (`--no-flight-recorder`): as before the recorder, a census only for the memory budget.
        guard FlightRecorder.isEnabled else {
          await self.relieveMemoryPressure(.budget)
          continue
        }
        let census = await self.recordHealth()
        if self.runtime.automaticPressureRelief { await self.runtime.relieveMemoryPressure(.budget, census: census) }
      }
    }
  }

  private func relieveMemoryPressure(_ level: PressureRelief.Level) async {
    guard runtime.automaticPressureRelief else { return }
    let census = await Task.detached(priority: .utility) { ProcessCensus.current() }.value
    await runtime.relieveMemoryPressure(level, census: census)
  }

  /// One flight recorder sample (the census tick, and "Dew is slow right now"'s quicker ones): the census it took.
  @discardableResult
  func recordHealth(refreshSites: Bool = false) async -> ProcessCensus {
    let started = ContinuousClock.now
    let census = await Task.detached(priority: .utility) { ProcessCensus.current() }.value
    // Off: "Dew is slow right now" still samples Dew, but nothing is recorded or written.
    guard FlightRecorder.isEnabled else { return census }
    let censusDone = ContinuousClock.now
    samplesSinceSites += 1
    let sitesStart = ContinuousClock.now
    let refresh = refreshSites || samplesSinceSites >= 5
    if refresh { samplesSinceSites = 0 }
    // Every sample: whether a page is on screen changes more often than which renderers it uses (asked every 5th).
    let rendererLabels = await runtime.rendererLabels(refresh: refresh)
    let sitesTime = ContinuousClock.now - sitesStart
    let mainStart = ContinuousClock.now
    defer {
      FlightRecorder.time("sample", main: ContinuousClock.now - mainStart, total: ContinuousClock.now - started,
                          detail: "census-off-main=\(censusDone - started) sites-wall=\(sitesTime) processes=\(census.processes.count)")
    }
    let tabs = library.allTabs
    let dew = HealthSample.Dew(windows: windows.open.count, workspaces: library.workspaces.count, pages: tabs.count,
                               loaded: runtime.loadedPageCount, media: tabs.filter { $0.liveState.isPlayingAudio }.count,
                               agents: AppExtras.core?.runningAgents ?? 0)
    let runtime = runtime
    flightRecorder.record(census, mac: MacHealth.current(), dew: dew, labels: rendererLabels) { runtime.rendererKeep($0) }
    return census
  }

  /// The recorder made (its `openedAt` is now) and this run's events (opened, sleep and wake, the Mac getting hot): in
  /// `start`'s turn, cheap (a few observers and one note).
  private func openFlightRecorder() {
    guard FlightRecorder.isEnabled else { return }
    let journal = flightRecorder.journal
    // Once a launch: another account's data opening isn't Dew opening.
    if !Self.notedLaunch {
      Self.notedLaunch = true
      journal.note(.launched, note: AppVersion.diagnostic(info: Bundle.main.infoDictionary))
    }
    let workspace = NSWorkspace.shared.notificationCenter
    healthObservers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in journal.note(.sleep) })
    healthObservers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in journal.note(.wake) })
    healthObservers.append(NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { _ in
      let state = ProcessInfo.processInfo.thermalState.rawValue
      if state >= ProcessInfo.ThermalState.serious.rawValue { journal.note(.thermal, count: state) }
    })
    healthObservers.append(NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { _ in
      if ProcessInfo.processInfo.isLowPowerModeEnabled { journal.note(.lowPower) }
    })
  }

  /// The recorder's start: earlier runs' data (at a launch, after the window's first frame; the load puts them before
  /// this run's events, `FlightJournal.restore`).
  private func startFlightRecorder() {
    flightRecorderLoadStarted = true
    guard FlightRecorder.isEnabled else { return }
    Task { @MainActor [weak self] in await self?.flightRecorder.loadInBackground() }
  }

  /// Quitting, or another account's data opening: the recorder writes what it has before returning.
  func stopFlightRecorder(quitting: Bool) {
    // Another account's data opens next: its sheet and file get its own events, not this account's sites (off too).
    defer { if !quitting { FlightJournal.shared.removeAll() } }
    guard FlightRecorder.isEnabled else { return }
    if quitting { flightRecorder.journal.note(.quit) }
    healthObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0); NotificationCenter.default.removeObserver($0) }
    healthObservers = []
    flightRecorder.saveNow()
    // A load still reading the file must not bring this account's events back after the switch.
    flightRecorder.stop()
  }

  func preferredBrowserSizeForNewPage(in app: AppState, inSide: Bool) -> CGSize {
    let container = inSide ? app.sideBrowserContainer : app.mainBrowserContainer
    if let container, container.window === app.window, !container.isHiddenOrHasHiddenAncestor {
      let size = (container as? any BrowserPaneSizing)?.currentPageSize ?? container.bounds.size
      if size.width >= 50, size.height >= 50 {
        return size
      }
    }
    let winSize: CGSize
    if !app.showsWelcomeCard, let frame = app.window?.frame, frame.size.width >= 300, frame.size.height >= 200 {
      winSize = frame.size
    } else if let earlySize = earlyWindowSize, earlySize.width >= 300, earlySize.height >= 200 {
      winSize = earlySize
    } else if let saved = defaults.string(forKey: MainWindowController.frameKey).map(NSRectFromString) {
      winSize = WindowPlacement.restoredFrame(
        saved,
        displays: NSScreen.screens.map(\.visibleFrame),
        fallback: NSScreen.main?.visibleFrame,
        minSize: Metrics.windowMinSize
      ).size
    } else {
      winSize = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
    }
    var input = ShellGeometry.Input(app: app, size: winSize)
    if app.window == nil, winSize.width < LayoutState.smallWindowWidthThreshold {
      input.sidebarDocked = false
    }
    if inSide, !app.rightPanel.showing, app.rightPanel.openWidth > 0 {
      input.rightPanelWidth = app.rightPanel.openWidth
      input.rightPanelOverlay = false
    }
    let geo = ShellGeometry(input)
    let rect = inSide ? (geo.sideContent ?? geo.mainContent) : geo.mainContent
    let outline = geo.cornerRadius > 0 ? 2 * ShellGeometry.cardOutlineInset : 0
    let size = CGSize(width: rect.size.width - outline, height: rect.size.height - outline)
    return size.width >= 50 && size.height >= 50 ? size : .zero
  }

  /// Set when cold launch pre-spawns an external-link browser before `MiniWindowController` opens so `preferredBrowserSize`
  /// seeds the exact mini-window content size on first create (zero post-open resize).
  var earlyExternalMiniWindowSize: CGSize?
  /// The same for a link from another app while Dew runs (`AppEffects.startLinkPage`): its page's browser is made, and
  /// its load started, just before its mini-window is built, at the size that window gives it.
  var linkMiniWindowSize: (tabID: UUID, size: CGSize)?

  private func preferredBrowserSize(for tab: BrowserTab) -> CGSize {
    let outlineInset = 2 * ShellGeometry.cardOutlineInset
    if let miniWindow = miniWindows.window(for: tab.id),
       let raw = miniWindow.contentView?.bounds.size,
       raw.width >= 100, raw.height >= 120 {
      if tab.liveState.isFullscreen { return raw }
      return CGSize(
        width: max(50, raw.width - 16 - outlineInset),
        height: max(50, raw.height - MiniWindowRegistry.headerHeight - 8 - outlineInset)
      )
    }
    if tab.liveState.miniWindowID != nil {
      let saved = defaults.string(forKey: MiniWindowRegistry.sizeKey).map(NSSizeFromString)
      let raw = (saved?.width ?? 0) >= 400 && (saved?.height ?? 0) >= 400 ? saved! : CGSize(width: 600, height: 600)
      if tab.liveState.isFullscreen { return raw }
      return CGSize(
        width: max(50, raw.width - 16 - outlineInset),
        height: max(50, raw.height - MiniWindowRegistry.headerHeight - 8 - outlineInset)
      )
    }
    let early = tab.liveState.launchLinkOriginalURL != nil ? earlyExternalMiniWindowSize
      : linkMiniWindowSize.flatMap { $0.tabID == tab.id ? $0.size : nil }
    if let raw = early, raw.width >= 100, raw.height >= 120 {
      return CGSize(
        width: max(50, raw.width - 16 - outlineInset),
        height: max(50, raw.height - MiniWindowRegistry.headerHeight - 8 - outlineInset)
      )
    }
    // An agent's page in the hub that no window's pane is about to show: its one hidden size, not the active window's
    // page size (`AgentHub.hiddenPageSize`; it takes it each time it's hidden, `TabRuntime.syncDetachedSize`).
    if AgentHub.isAgentPage(tab), !windows.open.contains(where: { $0.panesWouldShow(tab) }) {
      return AgentHub.hiddenPageSize
    }
    let hosting = windows.open.first { $0.activeFavorite === tab }
      ?? tab.workspace.flatMap(windows.window(showing:))
      ?? windows.active
    if let app = hosting {
      return preferredBrowserSizeForNewPage(in: app, inSide: tab.displayInSideView)
    }
    return .zero
  }

  /// The suspension pass every minute, and also as the next hidden page's "Unload after" wait ends
  /// (`TabRuntime.nextSuspensionDeadline`): a 3-minute wait frees the page at 3 minutes, not up to a minute later, with no
  /// more wake-ups than the minute's when no page is waiting.
  private func startSuspensionTimer() {
    suspensionTimer = Task { @MainActor [weak self] in
      while true {
        let wait = self.map { Self.suspensionWait(until: $0.runtime.nextSuspensionDeadline()) } ?? 60
        do { try await Task.sleep(for: .seconds(wait), tolerance: .seconds(1)) } catch { return }
        guard let self else { return }
        // The pass checks the preference itself: the page after the one on screen is read again either way.
        guard self.runtime.loadedTabCount > 0 else { continue }
        self.runtime.runSuspensionPass()
      }
    }
  }

  /// Seconds until the suspension timer's next pass: a minute, or just past `deadline` when that's sooner (the wait must
  /// have gone by, not only reached, `SuspensionPolicy.tabsToSuspend`), at least a second.
  nonisolated static func suspensionWait(until deadline: Date?, now: Date = Date()) -> Double {
    guard let deadline else { return 60 }
    return min(60, max(1, deadline.timeIntervalSince(now) + 1))
  }
}
