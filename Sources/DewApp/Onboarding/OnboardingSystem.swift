import AppKit
import Observation
import DewCore

/// The setup after sign-in, in the sign-in's card: bring your things over from
/// another browser, pick your apps (only when the import brought none), the look, the basics, the default browser and
/// the welcome card. `SetupView` draws it; this holds where it is and drives what each page sets: the import (an inline
/// `ImportFlow` run by `ImportSystem`), the favorites, the color scheme, the search engine, the password manager and ad
/// blocker, Dew Agent, the shortcut mode, the default browser and the Dock.
@MainActor
@Observable
final class OnboardingSystem {
  @ObservationIgnored let commands: CommandSystem
  @ObservationIgnored let store: OnboardingStateStore
  /// Left by a build before 2026-11-30, whose walkthrough waited for Set Up with Dew to settle (it runs beside the tour
  /// now): a relaunch with it still there starts the walkthrough, so it isn't lost. Nothing writes it any more.
  @ObservationIgnored let walkthroughMarker: URL
  let model = OnboardingModel()
  /// Nil: no import page content (tests, a build without the importer): Start fresh only.
  @ObservationIgnored let importer: ImportSystem?
  /// The import pages' flow (inline: no modal, no alerts; problems shown on the page).
  let importFlow: ImportFlow?
  /// The window setup runs in: its library (the preview, the favorites).
  @ObservationIgnored weak var app: AppState?

  // MARK: Import

  /// "More browsers" opened: every browser in a scrolling list.
  var showsAllSources = false
  /// "Start fresh": no import, Pick your apps next.
  private(set) var startedFresh = false
  /// An import landed before a relaunch (the flow's summary is gone with it): the preview keeps the user's library.
  private(set) var importLanded = false
  /// Pick your apps' place on the path as it was before a relaunch (nil: none kept).
  @ObservationIgnored private var keptShowsApps: Bool?
  @ObservationIgnored private var importPrepared = false
  /// Follows the flow while it imports, waits for a permission or shows a problem (`followImport`).
  @ObservationIgnored private var importFollower: Task<Void, Never>?

  // MARK: Apps

  /// Pick your apps' tiles: popular apps of the favorite catalog, with their bundled icons.
  struct AppChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let icon: String
  }

  static let appChoices: [AppChoice] = [
    AppChoice(id: "gmail", name: "Gmail", icon: "gmail"), AppChoice(id: "google calendar", name: "Calendar", icon: "calendar"),
    AppChoice(id: "slack", name: "Slack", icon: "slack"), AppChoice(id: "notion", name: "Notion", icon: "notion"),
    AppChoice(id: "figma", name: "Figma", icon: "figma"), AppChoice(id: "spotify", name: "Spotify", icon: "spotify"),
    AppChoice(id: "whatsapp", name: "WhatsApp", icon: "whatsapp"), AppChoice(id: "x", name: "X", icon: "x"),
    AppChoice(id: "linear", name: "Linear", icon: "linear"), AppChoice(id: "github", name: "GitHub", icon: "github"),
    AppChoice(id: "youtube", name: "YouTube", icon: "youtube"), AppChoice(id: "discord", name: "Discord", icon: "discord"),
  ]

  /// Picked tiles, in the order they show in the favorites: the order picked, or where each was dropped on the preview.
  private(set) var pickedApps: [String] = []
  /// An app tile dragged over the preview's favorite places: the app, and the place under the pointer (nil: none).
  struct PickDrag: Equatable {
    var id: String
    var slot: Int?
  }
  /// The drag going on (nil: none). The preview shows where it would land; nothing is picked until it's dropped.
  private(set) var pickDrag: PickDrag?
  /// A drop changed the picks' order (more than a pick added after the others): Continue then puts the pinned pages this
  /// setup added in that order. Clicks alone never move one.
  @ObservationIgnored private var picksReordered = false
  /// The tiles whose pinned pages this setup added itself (not ones it found already pinned, `adoptAppsAlreadyAdded`):
  /// the only ones a drag's order moves.
  @ObservationIgnored private var addedThisSetup: Set<String> = []
  /// The favorites setup added, by tile: going back and unpicking one takes it off again.
  @ObservationIgnored var addedFavorites: [String: UUID] = [:]

  // MARK: Agents

  /// The agents page (`OnboardingExtras.agentsStep`): nil in a build without it, whose setup has no such page.
  @ObservationIgnored private(set) lazy var agents: (any SetupAgentsStep)? = AppExtras.onboarding?.agentsStep(self)

  // MARK: Default browser

  private(set) var defaultBrowserName: String?
  private(set) var defaultBrowserURL: URL?
  private(set) var dewIsDefault = false
  /// macOS's prompt is up (the wait after asking).
  private(set) var askingForDefault = false
  /// Asked, and Dew isn't the default: the page says so.
  private(set) var defaultDeclined = false

  // MARK: Welcome

  var keepInDock = true
  /// The "Set Up with Dew" tick: on by default when it shows
  /// (`offersSetup`). Set Up with Dew starts immediately once the card gives way to the browser, and the walkthrough
  /// waits for it.
  var setUpWithDew = true {
    didSet { if oldValue != setUpWithDew { saveProgressIfActive() } }
  }
  /// Pages an import must bring for Set Up with Dew: any. Deliberately no minimum: one of 15 hid it after an 8-page
  /// Arc import.
  static let setupMinimumPages = OnboardingAutoSetup.minimumPages
  /// Persisted import eligibility and spaces flag across a mid-setup relaunch.
  @ObservationIgnored private var keptImportEligible: Bool?
  @ObservationIgnored private var keptImportBroughtSpaces: Bool?
  @ObservationIgnored private var keptImportBroughtAdBlocker: Bool?

  /// The welcome card offers Set Up with Dew (ticked on by default) and starts it automatically on landing:
  /// an import brought pages or readable bookmarks (including before a mid-setup relaunch) and AI is enabled.
  var offersSetup: Bool {
    OnboardingAutoSetup.shouldStart(
      hasDewAgent: app.map { AppExtras.onboarding?.setUpWithDew($0) != nil } ?? false,
      aiEnabled: app?.backend?.ai.isOn(.chat) == true,
      skippedForReturningAccount: model.skipped,
      importedTabs: importSummary?.tabs,
      importedBookmarks: importSummary?.bookmarks,
      importLanded: importLanded,
      importEligible: keptImportEligible,
      libraryCounts: {
        let counts = setupCounts
        return (counts.pages, counts.bookmarks)
      }
    )
  }

  /// What Set Up with Dew would sort, as the library is now.
  var setupCounts: SetupCounts {
    guard let library = app?.library else { return SetupCounts(pages: 0, bookmarks: 0) }
    return SetupCounts(library: library)
  }
  /// Dew is already in the Dock: the tick is left out (read when the welcome card shows).
  private(set) var isInDock = false
  /// Dew can be kept there: it's in an Applications folder (not run from its disk image or Downloads). Read with
  /// `isInDock`.
  private(set) var canKeepInDock = true
  /// The welcome card offers "Keep Dew in the Dock".
  var offersKeepInDock: Bool { !isInDock && canKeepInDock }

  // MARK: Shell hooks

  /// Setup completed (persisted): the card gives way to the browser.
  @ObservationIgnored var onFinished: () -> Void = {}
  /// Snapshot/test builds: never touch the system default browser.
  @ObservationIgnored var allowsDefaultBrowserChange = true
  /// Tests: stands in for macOS's default-browser prompt (returns once "answered").
  @ObservationIgnored var askForDefault: (() async -> Void)?
  /// macOS's default-browser call while it's out (it returns once its prompt is answered).
  @ObservationIgnored private var macOSCall: Task<Bool, Never>?
  @ObservationIgnored private var defaultAskCancelled = false
  /// Snapshot/test builds: never touch the Dock.
  @ObservationIgnored var allowsDockChange = true
  /// Tests: the Dock as it would be.
  @ObservationIgnored var dock: any SetupDock = SystemDock()
  /// Snapshots: the app taken as the system's default browser (the test Mac's may be Dew itself).
  @ObservationIgnored var defaultBrowserForSnapshots: URL?
  /// Snapshots: the account the welcome card names (none is signed in there), and its user id (its mascot).
  @ObservationIgnored var accountForSnapshots: (name: String, memberSince: Date?, userID: String?)?
  /// Snapshots: the member card held tilted toward this point (−1…1, y down), as if the pointer were there.
  var memberCardTiltForSnapshots: CGPoint?
  /// Snapshots: another name on the member card (a long one, to show two lines).
  var memberNameForSnapshots: String?
  /// Snapshots: the member card doesn't follow the Mac's pointer.
  @ObservationIgnored var memberCardFollowsPointer = true
  /// Completing starts the walkthrough (off for a returning account, and in tests). The short setup never starts it
  /// (`finish`): its account knows Dew from another Mac. Help › Restart walkthrough still does.
  @ObservationIgnored var startsWalkthroughOnCompletion = true

  var env: CommandEnvironment { commands.env }

  @ObservationIgnored private var cachedLaunchState: OnboardingStateStore.State?

  init(commands: CommandSystem, importer: ImportSystem?, userDataDirectory: URL, preloadDefaultBrowser: Bool = true) {
    self.commands = commands
    self.importer = importer
    self.store = OnboardingStateStore(userDataDirectory: userDataDirectory)
    self.cachedLaunchState = LaunchPrefetch.onboardingState(for: userDataDirectory)
    keyboardNewAtStart = commands.env.settings.settings.untouched
    // A new setup shows Browse in peace's ad before the blocker pops it, as the first one did.
    PreviewAdPage.popped = false
    walkthroughMarker = userDataDirectory.appendingPathComponent("walkthrough-after-setup")
    if let importer {
      let flow = ImportFlow(presetTypes: nil)
      flow.inline = true
      importFlow = flow
      importer.inlineFlow = flow
    } else {
      importFlow = nil
    }
    model.canLeave = { [weak self] page in await self?.canLeave(page) ?? true }
    model.onComplete = { [weak self] in self?.finish() }
    // A build without Dew Agent has no AI pages (and its plans only while it's picked); one without Dew's server has
    // no Sync.
    model.leftOut = { [weak self, weak commands] in
      var out: Set<OnboardingPage> = AppExtras.onboarding == nil ? [.ai, .plan, .agents] : self?.agents?.leavesOut ?? []
      if commands?.env.backend == nil { out.insert(.sync) }
      return out
    }
    if preloadDefaultBrowser, needsOnboarding { refreshDefaultBrowser() }
  }

  var needsOnboarding: Bool {
    if let state = cachedLaunchState {
      let args = ProcessInfo.processInfo.arguments
      guard !TestLaunch.has("e2e", in: args), !DevLaunch.skipsOnboarding(args) else { return false }
      return !state.completed
    }
    return store.shouldPresent()
  }

  /// Runs in `app`'s window: its library, and when it's done the card gives way to the browser there.
  func attach(to app: AppState) {
    self.app = app
    importFlow?.isHostShowing = { [weak self, weak app] in
      guard let self, let app else { return false }
      return app.onboarding === self && !app.requiresSignIn
    }
    followSignIn(app)
    resumeWhereItWas()
    onFinished = { [weak app, weak self] in
      guard let app else { return }
      // Done another way (a returning account) while Sync's ask was up: it ends with setup.
      app.services.setupAsksSignIn = false
      app.backend?.account.finishedSetup()
      // With a tour to come, the window grows to the browser with the sidebar closed, and the tour's first step slides it
      // out. Closed as it is, not slid shut: the browser behind the card lays out as it's shown, and a slide played there
      // over the growth's first frames. With none, it grows as it is.
      if self?.tourComesAfterSetup == true { AnimationTransaction.withoutAnimations { app.layout.showLeftPanel = false } }
      app.onboarding = nil
      app.refreshDisplayedTabs(immediately: true)
      // The card goes in this turn: the browser's first frame, drawn now, is the growth's (no frame of it at the card's
      // size with the card's window buttons fading over its own).
      app.welcomeCardGoesNow()
      // The other browser's extensions from folders: their page, once ("Open the page once"), and the pages extensions
      // opened by themselves meanwhile (`ExtensionPagesAfterTour`). With no tour to come, at once, so the window grows
      // showing the page it lands on: opened after the growth, it took the growing page's place and the sidebar jumped
      // to its row, for no less frame time. With one, once the tour is over: under its cards, it was the first page.
      app.services.extensionPagesAfterTour.setupEnded(tourComes: self?.tourComesAfterSetup ?? false)
    }
  }

  // MARK: Pages

  private func canLeave(_ page: OnboardingPage) async -> Bool {
    switch page {
    case .apps: applyPickedApps()
    case .ai, .plan, .agents: return await agents?.apply(page) ?? true
    case .browsing: installDewAdBlocker()
    case .sync:
      if askForAccount() { return false }
      applySyncChoice()
    case .defaultBrowser: return await makeDewDefault()
    case .welcome: keepInDockIfAsked()
    default: break
    }
    return true
  }

  /// AI or Sync on with no account here: the sign-in card asks for one first; signed in, setup goes on (`followSignIn`);
  /// Not now turns both off (`declineAccount`). True when it asks.
  private func askForAccount() -> Bool {
    guard asksForAccount else { return false }
    // The switch as shown, kept: signing in changes its default (no account: off), never what was chosen.
    if syncChoice == nil { syncChoice = syncOn }
    app?.services.setupAsksSignIn = true
    return true
  }

  /// Past the account ask, signed in or not: Later's jump to the default browser (sync left alone), or on from Sync with
  /// its choice.
  private func goOnPastAccountAsk() {
    if laterAsked {
      laterAsked = false
      model.go(to: .defaultBrowser)
    } else if model.page == .sync {
      applySyncChoice()
      model.advance()
    }
  }

  /// A relaunch mid-setup (a quit, the import's Quit & Reopen): setup opens at the page it had reached, with what was
  /// decided before it (Start fresh, an import that landed); Back still reaches the browsers.
  private func resumeWhereItWas() {
    let state = cachedLaunchState ?? store.load()
    guard let page = state.resumePage, !model.completed else { return }
    startedFresh = state.startedFresh ?? false
    importLanded = state.importLanded ?? false
    if importLanded { model.importStage = .done }
    keptShowsApps = state.showsApps
    keptImportEligible = state.importEligibleForDewAgent
    keptImportBroughtSpaces = state.importBroughtSpaces
    keptImportBroughtAdBlocker = state.importBroughtAdBlocker
    updatePath()
    // A page a saved setup may name that this setup folds into another; the plans page waits on billing, not known
    // yet at launch, so a setup saved there resumes on Your AI.
    model.go(to: page == .basics ? .browsing : page == .plan ? .ai : page)
    setUpWithDew = state.setUpWithDew ?? true
    syncChoice = state.syncOn
  }

  private var currentImportEligibleForDewAgent: Bool? {
    if let summary = importSummary {
      if summary.tabs >= Self.setupMinimumPages { return true }
      return summary.bookmarks > 0 && setupCounts.bookmarks > 0
    }
    return keptImportEligible
  }

  private var currentImportBroughtSpaces: Bool? {
    importSummary?.broughtSpaces ?? keptImportBroughtSpaces
  }

  /// The import brought uBlock Origin Lite turned on (kept across a relaunch mid-setup).
  private var currentImportBroughtAdBlocker: Bool? {
    if let summary = importSummary { return ExtensionDefaults.bringsAdBlockerOn(summary.extensions) }
    return keptImportBroughtAdBlocker
  }

  private func saveProgressIfActive() {
    guard !model.completed else { return }
    store.saveProgress(
      page: model.page,
      startedFresh: startedFresh,
      importLanded: importLanded || importSummary != nil,
      showsApps: model.showsApps,
      importEligibleForDewAgent: currentImportEligibleForDewAgent,
      importBroughtSpaces: currentImportBroughtSpaces,
      importBroughtAdBlocker: currentImportBroughtAdBlocker,
      setUpWithDew: setUpWithDew,
      syncOn: syncChoice
    )
  }

  /// The page changed: what it needs.
  func pageDidAppear() {
    // Ready before the browser first shows its folders, off the main thread (`CarveBlurContext`).
    CarveBlurContext.warm()
    cachedLaunchState = nil
    LaunchPrefetch.clearOnboardingState()
    if !model.completed {
      // Where setup is (docs/analytics.md): a page's name, nothing picked on it.
      Analytics.capture(.setupPageShown(model.page.rawValue))
      saveProgressIfActive()
    }
    // Off the import page (Continue, Continue without it, Start fresh): a wait for a System Settings switch stops, so
    // nothing comes in later behind another page.
    if model.page != .importData { stopWaitingForSwitch() }
    // Look opens on its tiles, coming back to it too; the default browser's step on its own column, not What Dew shares.
    if model.page != .look { editingCustomTheme = false }
    if model.page != .defaultBrowser { showingUsageStats = false }
    if keyWaitWatch == nil, app != nil { watchKeyWait() }
    switch model.page {
    case .importData:
      prepareImportIfNeeded()
    case .apps: adoptAppsAlreadyAdded()
    case .passwords, .ai, .plan, .agents: Task { await agents?.load() }
    case .defaultBrowser: refreshDefaultBrowser()
    case .joinSync:
      // The step stands for the page that lets this Mac in: that page doesn't open by itself after setup too.
      if let app, let account = app.liveSync?.syncedAccountID { app.defaults.set(true, forKey: AppServices.joinPageOpenedKey(account)) }
    case .welcome:
      isInDock = dock.contains(Bundle.main.bundleURL, bundleID: Bundle.main.bundleIdentifier)
      canKeepInDock = dock.canAdd(Bundle.main.bundleURL)
    default: break
    }
  }

  var hasPendingWalkthrough: Bool { FileManager.default.fileExists(atPath: walkthroughMarker.path) }

  /// Consumes a pending walkthrough marker (an older build's, `walkthroughMarker`) when the person starts the walkthrough
  /// themselves, returning its saved cohort.
  func consumePendingWalkthroughCohort() -> TourCohort? {
    guard FileManager.default.fileExists(atPath: walkthroughMarker.path) else { return nil }
    let cohort = (try? String(contentsOf: walkthroughMarker, encoding: .utf8))
      .flatMap { TourCohort(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? .fresh
    try? FileManager.default.removeItem(at: walkthroughMarker)
    return cohort
  }

  /// Completing asks for the walkthrough: never after the short setup, whose account was set up on another Mac (which
  /// had it).
  var walksOnCompletion: Bool { startsWalkthroughOnCompletion && !model.isShort }

  /// Set Up is ending with a tour to come (`finish`), read by `onFinished`.
  private var tourComesAfterSetup = false
  /// The pause between the growth's end and the tour's first step (`HintSystem.setupFinished(after:)`): the grown window
  /// is seen standing still first, so the sidebar's slide reads as a step of its own and not as the growth running on.
  /// The growth's end comes about 0.2 s after the window looks still (its ease-in-out tail), so from there this reads as
  /// about a second of stillness.
  static let tourPause: Duration = .milliseconds(800)

  /// Back from the default-browser choice should retrace the jump, including the Personal picker.
  @ObservationIgnored private var deferredFrom: (page: OnboardingPage, personal: Bool)?
  /// Later passes Sync, so it asks for the account Sync would have asked for first (`askForAccount`).
  @ObservationIgnored private var laterAsked = false

  func setUpLater() {
    guard !model.completed, [.look, .appIcon, .browsing, .sync].contains(model.page) else { return }
    // Default only the choices being deferred. Keep pages already confirmed with Continue.
    if model.page == .look { colorScheme = .system }
    if model.page == .look || model.page == .appIcon { appIcon = .dew }
    if model.page != .sync {
      if !adBlockerOn { setAdBlocker(on: true) }
      if settings.shortcutMappingMode != .classic { setShortcutMode(.classic) }
    }
    deferredFrom = (model.page, editingCustomTheme)
    laterAsked = askForAccount()
    if !laterAsked { model.go(to: .defaultBrowser) }
  }

  private func finish() {
    cachedLaunchState = nil
    LaunchPrefetch.clearOnboardingState()
    store.markCompleted()
    // The short setup has no Browse in peace: the pick (on by default) installs now.
    installDewAdBlocker()
    let setsUp = offersSetup && setUpWithDew
    let broughtSpaces = currentImportBroughtSpaces ?? false
    let walks = walksOnCompletion
    tourComesAfterSetup = app?.hints?.toursAfterSetup(walks) ?? false
    onFinished()
    let cohort: TourCohort = broughtSpaces ? .imported : .fresh
    guard let app else { return }
    guard setsUp, let extras = AppExtras.onboarding, let setUpWithDew = extras.setUpWithDew(app) else {
      let offer = !model.isShort && !model.skipped && env.backend?.account.isSignedIn == true ? agents?.finaleOffer() : nil
      // The tour once the window has grown to the browser (its card and rings in the growth's frames took them), and has
      // stood still for a moment (`tourPause`).
      app.afterWelcomeCardGoes { [weak app] in
        app?.hints?.setupFinished(cohort: cohort, tour: walks, dewAgentSetup: false, offer: offer, after: Self.tourPause)
        app?.services.extensionPagesAfterTour.tourStartAnswered()
      }
      return
    }
    // No tour to come: the window grows with Dew Agent's panel open, where Set Up with Dew shows once it starts.
    if !tourComesAfterSetup, !app.isClosed { extras.openSetUpPanel(app) }
    // The tour first, with Set Up with Dew running out of sight meanwhile, so its result is ready: its plan waits for
    // the tour's Sort with Dew step (`HintSystem`). With no tour to show it (Tips off), it opens in Dew Agent's panel at
    // once, as the command's does. Both once the window has grown to the browser: the tour's card and the setup's chat,
    // built in the growth, took its frames.
    app.afterWelcomeCardGoes { [weak app] in
      guard let app else { return }
      let tours = app.hints?.setupFinished(cohort: cohort, tour: walks, dewAgentSetup: true, after: Self.tourPause) ?? false
      app.services.extensionPagesAfterTour.tourStartAnswered()
      setUpWithDew(app, tours)
    }
  }

  /// Launched with the walkthrough still waiting for a setup from the last run (it quit first): the walkthrough now.
  func resumeWalkthroughIfWaiting() {
    guard !needsOnboarding, hasPendingWalkthrough else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      defer { self?.app?.services.extensionPagesAfterTour.check() }
      guard let self, let cohort = self.consumePendingWalkthroughCohort() else { return }
      guard self.app?.hints?.ledger.setupFinished != true else { return }
      self.app?.hints?.setupFinished(cohort: cohort, tour: true)
    }
  }

  /// The route was taken (`follow(_:)`): a later check-in doesn't change it under the user.
  @ObservationIgnored private var routeTaken = false

  /// The signed-in account's route (`DewAccount.SetupRoute`), taken once, before setup has moved on: the whole setup, or
  /// the short one (its library comes by sync, which the account's routing turns on: `AppState.syncLibraryOnNewMac`).
  func follow(_ route: DewAccount.SetupRoute) {
    guard !routeTaken, !model.completed else { return }
    let untouched = model.page == .importData && model.importStage == .pick
    switch route {
    case .full:
      routeTaken = true
    case .short:
      // A setup already under way (resumed past the browsers) keeps its path unless it's on the short one's pages.
      guard untouched || [.defaultBrowser, .joinSync, .welcome].contains(model.page) else { routeTaken = true; return }
      routeTaken = true
      model.takeShortPath()
    case .serverWithoutFlag:
      break
    }
  }

  // MARK: The encrypted account's key

  /// The short setup follows whether this Mac waits for its encrypted account's key (`LiveSyncService.waitsForKey`,
  /// while live sync runs): the wait's step joins the path, and leaves it (moving on from it) once the wait is over.
  private func watchKeyWait() {
    keyWaitWatch = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.model.isShort
      _ = self.model.page
      _ = self.waitsForKey
    }, changed: { [weak self] _ in self?.followKeyWait() })
    followKeyWait()
  }

  @ObservationIgnored private var keyWaitWatch: StateObservation?

  /// This Mac waits for the key: live sync runs, and it asked the account's other Macs for the key it doesn't have (not
  /// while the first download is still finding out: iCloud Keychain's copy may come at its end).
  private var waitsForKey: Bool {
    guard let live = app?.liveSync else { return false }
    return live.isActive && live.waitsForKey
  }

  private func followKeyWait() {
    guard model.isShort, !model.completed else { return }
    if waitsForKey {
      model.keyWaitStarted()
    } else {
      model.keyWaitEnded()
      if joinUsesCode { joinUsesCode = false }
    }
  }

  /// The wait's step shows the recovery code's field in place of the numbers (its "Use recovery code"; "Use your other
  /// Mac" goes back). The right code lets this Mac in, so the step moves on as it does after Allow.
  var joinUsesCode = false

  /// The code typed on the wait's step and its answer: the recovery code page's own model, so its words and checks are
  /// the page's.
  var joinCode: RecoveryCodePageModel? {
    if joinCodeModel == nil, let app { joinCodeModel = RecoveryCodePageModel(app: app) }
    return joinCodeModel
  }

  @ObservationIgnored private var joinCodeModel: RecoveryCodePageModel?

  /// Skip for now, on the wait's step: setup goes on, and sync goes off on this Mac (Workspaces & Pages and Cookies),
  /// which then keeps its own data. Its request goes with it (`LiveSyncService` takes it back as it stops), so the other
  /// Mac's card goes too. Turning it back on in Settings › Account starts the join again, and Cookies follows the other
  /// Macs again (`SyncService.skipForNow`).
  func skipKeyWait() {
    guard model.page == .joinSync else { return }
    model.advance()
    guard let sync = env.backend?.sync, sync.autoSync.contains(.session) else { return }
    sync.skipForNow()
  }

  /// A returning account already completed setup on another profile/device.
  func completeForReturningAccount() {
    guard !model.completed else { return }
    startsWalkthroughOnCompletion = false
    model.complete(skipped: true)
  }

  /// Pick your apps comes when the import brings no favorites: the browser picked doesn't (anything but Arc or Zen), the
  /// import didn't, or there's no import.
  private func updatePath() {
    if startedFresh { model.showsApps = true; return }
    if let summary = importFlow?.summary { model.showsApps = summary.favorites == 0 && libraryFavoriteCount == 0; return }
    // Before a relaunch: what it brought is in the library now.
    // Before a relaunch: the path as it was (the library now holds the apps setup added, which mustn't take Pick your
    // apps away), else what it brought.
    if importLanded { model.showsApps = keptShowsApps ?? (libraryFavoriteCount == 0); return }
    model.showsApps = !(importFlow?.browser?.importsSidebar ?? false)
  }

  private var libraryFavoriteCount: Int { app.map { $0.library.favorites(for: $0.library.currentWorkspace).count } ?? 0 }

  // MARK: Import

  /// Readies the import page once: the browsers on this Mac, and the one a "Quit & Reopen" left waiting (it goes on), else
  /// the system default, else the first with something to bring. Reads nothing macOS protects: this pick is Dew's, not
  /// the person's, so a protected browser's folder isn't even listed (a turned-down listing may bring macOS's notice or
  /// a Files & Folders switch) until they pick it or go on.
  func prepareImportIfNeeded() {
    guard !importPrepared, let importer, let flow = importFlow else { return }
    importPrepared = true
    importer.loadAppIcons()
    importer.refreshBrowsers(flow)
    let pending = importer.takePendingImport().flatMap { $0.inline ? $0 : nil }
    let sources = SetupImport.sources(flow)
    if let browser = pending?.browser ?? sources.first(where: \.hasData)?.browser {
      select(browser, types: pending?.types, checksAccess: false)
    }
    if pending != nil {
      model.importStage = .what
      bringItOver()
    }
  }

  /// A SigmaOS account to bring over was found (`ImportSystem.sigmaOSAccount`'s listing).
  /// Before the import page is readied, `prepareImportIfNeeded` lists its row (picked when it's first); after, the row
  /// slides in without taking the pick from the browser the page already chose, unless that was this Mac's SigmaOS and
  /// the account's row takes its place (`SigmaOSSources`).
  func sigmaOSAccountFound() {
    guard importPrepared, let importer, let flow = importFlow, flow.stage != .importing else { return }
    withAppAnimation(.easeInOut(duration: 0.25)) { importer.refreshBrowsers(flow) }
    if let picked = flow.browser, !flow.browsers.contains(where: { $0.browser == picked }),
       flow.browsers.contains(where: { $0.browser == .sigmaOSAccount }) {
      chooseSource(.sigmaOSAccount)
    }
  }

  /// The browsers offered (`SetupImport.sources`).
  var sources: [ImportBrowserOption] { importFlow.map(SetupImport.sources) ?? [] }
  var selectedBrowser: ImportBrowser? { importFlow?.browser }
  var selectedSourceName: String { importFlow?.browser?.displayName ?? "your browser" }

  func chooseSource(_ browser: ImportBrowser) {
    guard let flow = importFlow, flow.stage != .importing, flow.browser != browser else { return }
    select(browser)
  }

  private func select(_ browser: ImportBrowser, types: [ImportDataType]? = nil, checksAccess: Bool = true) {
    guard let importer, let flow = importFlow else { return }
    flow.initialTypes = types ?? SetupImport.initialTypes(browser)
    importer.select(browser, in: flow, checksAccess: checksAccess)
    updatePath()
  }

  /// Continue on the browsers: pick profiles when the browser has two or more, else straight to what comes over.
  func showWhatComesOver() async {
    guard let flow = importFlow, let browser = flow.browser else { startFresh(); return }
    if let check = flow.accessCheck {
      await check.value
      guard flow.accessCheck == check else { return }
    }
    // The profiles' count decides the next stage: a click before it lands waits for it.
    if flow.scanning, let count = flow.scanTask {
      await count.value
      // Another pick since the click started a new count: that click is void.
      guard flow.scanTask == count else { return }
    }
    guard model.page == .importData, model.importStage == .pick, flow.browser == browser else { return }
    model.importStage = importProfiles.isEmpty ? .what : .profiles
  }

  /// Continue on Pick your profiles: move onto what comes over, or Start fresh when every profile is unticked.
  func continueFromProfiles() {
    guard let flow = importFlow, flow.browser != nil, !flow.includedProfiles.isEmpty else {
      startFresh()
      return
    }
    model.importStage = .what
  }

  /// The rows of what comes over (`SetupImport.rows`).
  var importRows: [SetupImportRow] { importFlow.map(SetupImport.rows) ?? [] }

  /// The row is ticked: all its kinds are.
  func isOn(_ row: SetupImportRow) -> Bool {
    guard let flow = importFlow else { return false }
    return row.types.isSubset(of: flow.selectedTypes)
  }

  func toggle(_ row: SetupImportRow) {
    guard let flow = importFlow, flow.stage != .importing else { return }
    if isOn(row) { flow.selectedTypes.subtract(row.types) } else { flow.selectedTypes.formUnion(row.types) }
  }

  /// The browser's profiles when it has several (each ticked unless left out), else none.
  var importProfiles: [ImportProfile] { importFlow.map { $0.showsProfiles ? $0.profiles : [] } ?? [] }
  func isProfileOn(_ profile: ImportProfile) -> Bool { importFlow?.isIncluded(profile) ?? false }

  func toggleProfile(_ profile: ImportProfile) {
    guard let importer, let flow = importFlow, flow.stage != .importing else { return }
    importer.toggleProfile(profile, in: flow)
  }

  /// Something came over (the user's library in the preview and downstream setup steps).
  var importSummary: BrowserImportSummary? {
    guard let summary = importFlow?.summary, summary.hasAppliedData else { return nil }
    return summary
  }

  /// "Bring it over": the one call that gets what macOS needs first and imports with progress. The page then follows
  /// the flow: bringing it over, waiting for a switch in System Settings, a problem with what to do, or what landed.
  func bringItOver() {
    guard let importer, let flow = importFlow, flow.browser != nil, flow.stage != .importing else { return }
    // Back from Start fresh to an import: what it brings decides Pick your apps.
    startedFresh = false
    model.importStage = .importing
    importer.startImport(flow)
    followImport()
  }

  var importHasIssue: Bool {
    guard let flow = importFlow, let result = flow.summary else { return true }
    return flow.problem != nil || !result.failures.isEmpty || !result.hasAppliedData
  }

  /// Read the chosen profile only when some data came over. A fresh profile already uses Google.
  private func useImportedSearch(_ flow: ImportFlow) async {
    guard settings.preferredSearchEngine == .google, flow.browser?.family == .chromium,
          flow.includedProfiles.count == 1, let directory = flow.includedProfiles.first?.directory else { return }
    let engine = await Task.detached(priority: .userInitiated) {
      ChromiumImportReader.searchEngine(profile: directory)
    }.value
    guard !Task.isCancelled, !model.completed, model.page == .importData, let engine,
          settings.preferredSearchEngine == .google else { return }
    setSearchEngine(engine)
  }

  /// Mirrors the flow on the page until the import is over (or the page is left).
  private func followImport() {
    importFollower?.cancel()
    importFollower = Task { @MainActor [weak self] in
      var searchRead = false
      while !Task.isCancelled {
        guard let self, let flow = self.importFlow, self.model.page == .importData else { return }
        let stage = Self.stage(of: flow)
        if stage == .done, !searchRead, flow.summary?.hasAppliedData == true {
          // Resolve the preference before enabling Continue, including after a partial import (once: a partial one
          // can stay done here while it waits).
          searchRead = true
          await self.useImportedSearch(flow)
          guard !Task.isCancelled, self.model.page == .importData else { return }
          // Another try started meanwhile (macOS's access answered): keep following it.
          if Self.stage(of: flow) != .done { continue }
        }
        if self.model.importStage != stage { self.model.importStage = stage }
        if stage == .done { self.updatePath() }
        if flow.stage == .finished, flow.progress == nil {
          if stage == .done, !self.importHasIssue {
            // A brief success state on the transfer page. No extra confirmation and no timer on a partial result.
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled, !self.model.completed, self.model.page == .importData,
                  self.model.importStage == .done, !self.importHasIssue else { return }
            self.leaveImport()
          }
          return
        }
        // Until the flow or the page moves on: every input above is the observed flow's or the setup model's.
        await ObservedChange.next {
          _ = self.model.page
          _ = flow.stage
          _ = flow.access
          _ = flow.progress
          _ = flow.summary
          _ = flow.problem
        }
      }
    }
  }

  /// The page's stage for the flow's state: bringing it over (or checking with macOS), the recorded outcome (even when
  /// nothing came over), else what comes over (with its heads-up, the wait for a switch, or a pre-read problem).
  static func stage(of flow: ImportFlow) -> OnboardingImportStage {
    let waitingForAccess = flow.access == .authorizingFolder
      || flow.access == .waitingForBrowserData
      || flow.access == .waitingForFullDiskAccess
    return BrowserImportSummary.onboardingStage(
      isImporting: flow.stage == .importing,
      isCheckingAccess: flow.access == .checking,
      isWaitingForAccess: waitingForAccess,
      isFinished: flow.stage == .finished,
      summary: flow.summary
    )
  }

  /// Asks again for what was declined, or tries the wait's switch again.
  func retryImport() {
    guard let importer, let flow = importFlow else { return }
    if flow.problem != nil {
      importer.retryDeclined(flow)
    } else {
      importer.startImport(flow)
    }
    followImport()
  }

  /// Goes on without what's left: what came over stays (and the page shows it), or, with nothing, Start fresh.
  func continueWithoutRest() {
    guard let importer, let flow = importFlow else { return }
    if flow.stage == .importing { importer.cancelImport(flow); return }
    if importSummary != nil {
      importer.finishWithoutDeclined(flow)
      model.importStage = .done
      leaveImport()
    } else if flow.problem?.canContinueWithout == true {
      // Nothing came over yet, but some of it can (Safari's second folder left private).
      importer.finishWithoutDeclined(flow)
      followImport()
    } else {
      importer.cancelImport(flow)
      flow.problem = nil
      startFresh()
    }
  }

  /// Continue on what landed: what's left out stays out.
  func leaveImport() {
    guard model.page == .importData else { return }
    if let importer, let flow = importFlow {
      if flow.problem != nil { importer.finishWithoutDeclined(flow) }
    }
    importFollower?.cancel()
    updatePath()
    model.advance()
  }

  /// The chevron. From what comes over back to the browsers, the page stops following the import, and a wait for a System
  /// Settings switch stops (it doesn't go on behind the browsers once the switch is on).
  func goBack() {
    if model.page == .agents { agents?.wentBack() }
    if model.page == .look, editingCustomTheme { closeCustomTheme(); return }
    if model.page == .defaultBrowser, showingUsageStats { closeUsageStats(); return }
    if model.page == .defaultBrowser, let origin = deferredFrom {
      deferredFrom = nil
      model.go(to: origin.page)
      model.moveWithinPage(back: true)
      if origin.personal { colorScheme = .custom }
      editingCustomTheme = origin.personal
      return
    }
    if model.page == .importData, model.importStage == .what {
      importFollower?.cancel()
      if stopWaitingForSwitch() { importFlow?.problem = nil }
    }
    model.back(importHasProfiles: !importProfiles.isEmpty)
  }

  /// Signing out (setup gives way to the sign-in card): a wait for a System Settings switch stops, so it can't go on by
  /// itself after signing back in; the page then says it was canceled, with Try again.
  ///
  /// Signed in from Sync's ask (`asksForAccount`): on to the next page at once, so the card comes back past Sync (a new
  /// account's name still comes first, on the sign-in card).
  private func followSignIn(_ app: AppState) {
    withObservationTracking {
      _ = app.requiresSignIn
      _ = app.backend?.account.isSignedIn
      _ = app.backend?.account.signInStep
    } onChange: { [weak self, weak app] in
      Task { @MainActor [weak self, weak app] in
        guard let self, let app else { return }
        if app.requiresSignIn { self.stopWaitingForSwitch() }
        // Only the setup on screen: the app keeps one attached that isn't shown (`AppDelegate`), which mustn't take it.
        // A new account's name first: on once it's given (the card asks it while the flag stays).
        if app.onboarding === self, app.services.setupAsksSignIn, let account = app.backend?.account, account.isSignedIn,
           account.signInStep != .askForName {
          app.services.setupAsksSignIn = false
          self.goOnPastAccountAsk()
        }
        self.followSignIn(app)
      }
    }
  }

  /// Stops a wait for a System Settings switch (Files & Folders, Full Disk Access) or for Safari's folder panel (it
  /// closes); true if one was waiting.
  @discardableResult private func stopWaitingForSwitch() -> Bool {
    guard let importer, let flow = importFlow,
          [.waitingForBrowserData, .waitingForFullDiskAccess, .authorizingFolder].contains(flow.access) else { return false }
    importer.cancelImport(flow)
    return true
  }

  /// Safari's data stays private (its folder wasn't authorized): Full Disk Access instead, and the import goes on once
  /// it's on. Otherwise just the pane.
  func openSettings(for permission: ImportPermission) {
    // A wait already has its pane open: just the pane again.
    guard permission != .keychain, let importer, let flow = importFlow, [.needsFullDiskAccess, .denied].contains(flow.access) else {
      importer?.openSettings(for: permission)
      return
    }
    importer.allowInSettings(flow)
    followImport()
  }

  func relaunchToContinue() {
    guard let importer, let flow = importFlow else { return }
    importer.relaunchToContinue(flow)
  }

  /// "Start fresh": no import; the user's own (empty) library from now on, and Pick your apps next.
  func startFresh() {
    startedFresh = true
    model.showsApps = true
    model.go(to: .apps)
  }

  // MARK: Apps

  /// Places left for picks: six less the favorites already there (not counting setup's own picks).
  var favoritePlaces: Int {
    let setupAdded = Set(addedFavorites.values)
    let existing = app.map { $0.library.favorites(for: $0.library.currentWorkspace).filter { !setupAdded.contains($0.id) }.count } ?? 0
    return max(0, BrowserLibrary.defaultFavoriteLimit - existing)
  }

  func togglePick(_ id: String) {
    if let index = pickedApps.firstIndex(of: id) {
      pickedApps.remove(at: index)
    } else if pickedApps.count < favoritePlaces {
      pickedApps.append(id)
    }
  }

  /// An app tile dragged over the preview: over `drag.slot` (nil: over no place), or let go (nil). Moves on fastSnap.
  func dragPick(_ drag: PickDrag?) {
    guard drag != pickDrag else { return }
    withAppAnimation(Self.pickMotion) { pickDrag = drag }
  }

  /// The picks' moves on the preview: fastSnap, or under Reduce Motion a short crossfade (design rule M7; the preview
  /// keys its drop outline by place then, so it fades rather than moves).
  static var pickMotion: Animation { Motion.reduceMotion ? .easeInOut(duration: 0.15) : .fastSnap }

  /// An app tile dropped on the preview's place `slot` (nil: off the places): picked there, or a pick moved there, as
  /// `SetupPickDrop` places it, with the same limit as a click. The place it landed in; nil: refused, nothing changes.
  @discardableResult
  func dropPick(_ id: String, onSlot slot: Int?) -> Int? {
    let placed = slot.flatMap { SetupPickDrop.place(id, onSlot: $0, picks: pickedApps, places: favoritePlaces) }
    if let placed, placed.picks != pickedApps, placed.picks != pickedApps + [id] { picksReordered = true }
    withAppAnimation(Self.pickMotion) {
      pickDrag = nil
      if let placed, placed.picks != pickedApps { pickedApps = placed.picks }
    }
    return placed?.slot
  }

  /// The picks as the preview shows them: with a drag over a place that takes it, as they'd be after the drop, and the
  /// place it would land in.
  var shownPicks: (picks: [String], dropSlot: Int?) {
    guard let drag = pickDrag, let slot = drag.slot,
          let placed = SetupPickDrop.place(drag.id, onSlot: slot, picks: pickedApps, places: favoritePlaces) else { return (pickedApps, nil) }
    return (placed.picks, placed.slot)
  }

  /// Continue on Pick your apps: the picks become favorites (not opened), and the ones unpicked since go. After a drag
  /// changed the picks' order, the pinned pages this setup added follow it, after the rest; pages that were pinned before
  /// (a relaunch's, found by `adoptAppsAlreadyAdded`) never move.
  private func applyPickedApps() {
    guard let app else { return }
    for (id, tabID) in addedFavorites where !pickedApps.contains(id) {
      if let tab = app.library.allFavorites.first(where: { $0.id == tabID }) { app.library.removeFavorite(tab) }
      addedFavorites[id] = nil
      addedThisSetup.remove(id)
    }
    for id in pickedApps where addedFavorites[id] == nil {
      guard let catalog = FavoriteCatalog.all.first(where: { $0.id == id }) else { continue }
      if let tab = app.actions.addFavorite(url: catalog.url, title: catalog.name, open: false) {
        addedFavorites[id] = tab.id
        addedThisSetup.insert(id)
      }
    }
    guard picksReordered else { return }
    let set = app.library.favorites(for: app.library.currentWorkspace)
    let ours = pickedApps.filter(addedThisSetup.contains).compactMap { id in addedFavorites[id].flatMap { tabID in set.first { $0.id == tabID } } }
    let others = set.filter { tab in !ours.contains { $0 === tab } }
    // Only when they're out of order: a move is a change to sync.
    guard set.map(\.id) != (others + ours).map(\.id) else { return }
    // Each to the end in turn (they're the set's last, added after the rest): the others keep their places.
    for tab in ours { app.library.moveFavorite(tab, to: set.count - 1) }
  }

  /// The tiles' apps already among the favorites that setup isn't keeping track of: added before a relaunch (setup starts
  /// over, its picks stay in the sidebar). They show picked and count as setup's, so picking one again doesn't add it a
  /// second time, and unpicking it takes it off as it would have before the relaunch.
  private func adoptAppsAlreadyAdded() {
    guard let app else { return }
    let tracked = Set(addedFavorites.values)
    for favorite in app.library.favorites(for: app.library.currentWorkspace) where !tracked.contains(favorite.id) {
      guard let host = FavoriteCatalog.normalizedHost(favorite.url?.host()),
            let choice = Self.appChoices.first(where: { choice in
              addedFavorites[choice.id] == nil && FavoriteCatalog.all.first { $0.id == choice.id }?.hosts.contains(host) == true
            }) else { continue }
      addedFavorites[choice.id] = favorite.id
      if !pickedApps.contains(choice.id) { pickedApps.append(choice.id) }
    }
  }

  /// Picks that still need to be added when revisiting the page.
  var newPickCount: Int { pickedApps.filter { addedFavorites[$0] == nil }.count }

  var favoritesAction: String {
    let count = pickedApps.count
    return count == 0 ? "Not now" : "Add \(count) favorite\(count == 1 ? "" : "s")"
  }

  // MARK: Look

  var colorScheme: ColorSchemeSetting {
    get { env.context.colorScheme }
    set { env.context.colorScheme = newValue }
  }

  /// The Custom theme's colors (the theme picker's; Settings' Edit theme changes the same).
  var customTheme: CustomTheme {
    get { env.context.customTheme }
    set { env.context.customTheme = newValue }
  }

  /// Look shows the theme picker in place of the tiles (Personal picked), the app on the right following it.
  var editingCustomTheme = false

  /// Personal's tile: picks the Custom theme and opens the picker.
  func editCustomTheme() {
    colorScheme = .custom
    model.moveWithinPage(back: false)
    editingCustomTheme = true
  }

  /// Back from the picker to the tiles (Personal stays picked).
  func closeCustomTheme() {
    model.moveWithinPage(back: true)
    editingCustomTheme = false
  }

  /// The passwords the import brought ("214" from "Arc"), for The basics.
  var importedPasswords: (count: String, source: String)? {
    guard let summary = importSummary, summary.passwords > 0 else { return nil }
    return (SetupImport.format(summary.passwords), summary.browser.displayName)
  }

  // MARK: App icon

  /// Dew's icon in the Dock (Settings › General › Look's App icon): picked here, it's on the Dock at once.
  var appIcon: AppIconController.Choice {
    get { AppIconController.shared.choice }
    set { AppIconController.shared.select(newValue) }
  }

  // MARK: Basics

  var settings: CommandSettings { env.settings.settings }

  var extensionDefaults: (any ExtensionDefaultsProviding)? { env.extensions as? any ExtensionDefaultsProviding }

  /// Settings › General's "Share usage stats" (docs/analytics.md), on the default browser's step as a tick
  /// off, nothing at all is sent, as from Settings.
  var shareUsageStats: Bool {
    get { env.context.boolPreference(.shareUsageStats) }
    set { env.context.setBoolPreference(.shareUsageStats, newValue) }
  }

  /// The default browser's step shows What Dew shares (`AnalyticsDisclosure`) in its column, the switch on top: a move
  /// inside the step, as Look's Personal picker. Done, or the chevron, goes back.
  var showingUsageStats = false

  /// "See what’s shared".
  func showUsageStats() {
    model.moveWithinPage(back: false)
    showingUsageStats = true
  }

  /// Back to the default browser's own column.
  func closeUsageStats() {
    model.moveWithinPage(back: true)
    showingUsageStats = false
  }

  /// The Sync step's switch (`SyncColumn`): on unless the person turns it off on the page, and off to start with no
  /// account here. It's only a choice until they leave the step forwards (`applySyncChoice`), so nothing goes up while
  /// they're still deciding.
  var syncOn: Bool { syncChoice ?? !needsAccount }
  /// The person's flip of the switch (or Not now's off); nil: the default above. Kept with setup's progress, so Back to
  /// it after a relaunch shows what they chose.
  private var syncChoice: Bool? {
    didSet { if oldValue != syncChoice { saveProgressIfActive() } }
  }

  func setSync(_ on: Bool) { syncChoice = on }

  /// Leaving the Sync step: on, auto-sync's Workspaces & Pages (everything live sync carries; Cookies stays as it was);
  /// off, auto-sync off on this Mac. As Settings › Account › Sync sets it (live sync itself only runs for the account
  /// that owns the open data).
  private func applySyncChoice() {
    // Sync is installed at launch (`services.sync`), long before anyone reaches this step.
    guard let sync = env.backend?.sync else { return }
    // Their choice stands: a synced library seen later in setup doesn't turn sync back on (`syncLibraryOnNewMac`).
    if let app, let id = env.backend?.account.profile?.userID { app.defaults.set(true, forKey: AppState.syncLibraryKey(id)) }
    let wanted: AutoSyncOptions = syncOn ? sync.autoSync.union(.session) : []
    guard wanted != sync.autoSync else { return }
    sync.setAutoSync(wanted, showNotification: false)
  }

  /// Settings › AI's "AI" switch: every Dew AI feature.
  var aiOn: Bool { AppExtras.isPresent && (env.backend?.ai.enabled ?? true) }

  func setAI(_ on: Bool) { env.backend?.ai.enabled = on }

  // MARK: The account

  /// No account here (skipped on the sign-in card: the account is only for AI and Sync). Never in
  /// automated runs without the account gate.
  var needsAccount: Bool { app?.enforcesAccountGate == true && env.backend?.account.isSignedIn != true }

  /// Leaving Sync asks for an account: none here, and AI or Sync on. Both off: setup goes on without one.
  var asksForAccount: Bool { needsAccount && (aiOn || syncOn) }

  /// "Not now" on the sign-in card Sync (or Later, which passes it) asked for: AI and Sync off, and on with the setup.
  func declineAccount() {
    setAI(false)
    syncChoice = false
    app?.services.setupAsksSignIn = false
    goOnPastAccountAsk()
  }

  /// The ad blocker isn't off (Dew's own, or an extension).
  var adBlockerOn: Bool { (extensionDefaults?.currentAdBlocker ?? ExtensionDefaults.builtIn) != ExtensionDefaults.off }

  /// The blocker that was on when the switch turned it off: on again, the same one comes back (an extension stays the
  /// extension), not Dew's own in its place.
  @ObservationIgnored private var adBlockerBeforeOff: String?

  /// Browse in peace starts with the ad blocker off, once a setup, so the person has time to turn it on and see the ad
  /// go away: the ad stays on the page until they turn the
  /// blocker on and it pops. Left off, it stays off: that's their choice on the page. Not again once the ad has popped.
  /// An import that brought uBlock Origin Lite turned on starts it on instead (`adBlockerStartsOn`).
  @ObservationIgnored private var adBlockerStartedOff = false

  func adBlockerStartsOff() {
    guard !adBlockerStartedOff, !PreviewAdPage.popped else { return }
    adBlockerStartedOff = true
    if adBlockerOn, !adBlockerStartsOn { setAdBlocker(on: false) }
  }

  /// The import brought uBlock Origin Lite turned on, and it's the blocker: the person has it already, so Browse in peace
  /// starts with it on (that copy, never uninstalled and installed again) and the ad shown already blocked.
  var adBlockerStartsOn: Bool {
    guard let provider = extensionDefaults else { return false }
    return ExtensionDefaults.setupAdBlockerStartsOn(importBroughtIt: currentImportBroughtAdBlocker ?? false,
                                                    current: provider.currentAdBlocker)
  }

  /// Browse in peace's switch: off, or back to what blocked ads before (Dew's own the first time). Dew's own installs
  /// once the person leaves the page with it on (`installDewAdBlocker`), not while they're deciding.
  func setAdBlocker(on: Bool) {
    guard let provider = extensionDefaults else { return }
    let (set, keep) = ExtensionDefaults.adBlocker(on: on, current: provider.currentAdBlocker, before: adBlockerBeforeOff)
    adBlockerBeforeOff = keep
    provider.setDefaultInSetup(set, kind: .adBlocker)
  }

  /// Dew's ad blocker (uBlock Origin Lite) installs behind the next pages, quietly, when it's the pick.
  private func installDewAdBlocker() {
    commands.extensions?.installDewAdBlocker(announce: false)
  }

  func setSearchEngine(_ engine: SearchEngine) { env.settings.settings.preferredSearchEngine = engine }
  func setShortcutMode(_ mode: ShortcutMappingMode) { env.setMappingMode(mode) }

  @ObservationIgnored private var shortcutsStartedClassic = false
  /// The keyboard was a new profile's when this setup opened (`CommandSettings.untouched`).
  @ObservationIgnored private let keyboardNewAtStart: Bool

  /// Browse in peace's Shortcuts start on Classic, once a setup, while the keyboard is still a new profile's: it was
  /// when the setup opened, and nothing but Search your way's engine (and a dev copy's start of Search from anywhere,
  /// `startSearchFromAnyApp`) has changed since. Modern stays the app's default,
  /// and a person who picked a style or changed a shortcut, before this setup or from the account's other Macs while
  /// it's open, keeps theirs.
  func shortcutsStartClassic() {
    guard !shortcutsStartedClassic else { return }
    shortcutsStartedClassic = true
    var keyboard = settings
    keyboard.preferredSearchEngine = CommandSettings().preferredSearchEngine
    keyboard.searchFromAnyApp = CommandSettings().searchFromAnyApp
    guard keyboardNewAtStart, keyboard.sameForAccount(as: CommandSettings()) else { return }
    setShortcutMode(.classic)
  }

  // MARK: Default browser

  func refreshDefaultBrowser() {
    // The launch's first look was taken on another thread while the engine started (`LaunchPrefetch`); later ones here.
    let early = LaunchPrefetch.takeDefaultBrowser()
    let browser = defaultBrowserForSnapshots.map(DefaultBrowserApp.init(url:)) ?? early ?? DefaultBrowserApp.current()
    dewIsDefault = browser.bundleIdentifier == Bundle.main.bundleIdentifier
    defaultBrowserURL = browser.url
    defaultBrowserName = browser.name
  }

  /// "Make Dew my default": asks macOS (the system shows its prompt) and waits for the answer: macOS's no, or a yes
  /// read back, or its prompt gone (`DefaultBrowserWait`), whichever comes first. Stays on the page when declined, and
  /// says so. While the prompt is up the page waits (`askingForDefault`): the preview and Back follow it; Not now goes on.
  private func makeDewDefault() async -> Bool {
    refreshDefaultBrowser()
    if dewIsDefault { return true }
    let ask: (() async -> Void)? = askForDefault ?? (allowsDefaultBrowserChange ? { [weak self] in
      guard let self else { return }
      // A call still out (Not now left its prompt up, then Back and ask again): wait on it rather than ask twice.
      let call = macOSCall ?? Task { await DefaultBrowser.askMacOS() }
      macOSCall = call
      _ = await DefaultBrowserWait(ask: { await call.value }, isDefault: { DefaultBrowser.isDew },
                                   promptShowing: { IntroStage.promptShowing }, changing: { DefaultBrowser.handlesHTTP },
                                   stopped: { [weak self] in self?.defaultAskCancelled ?? true },
                                   onAnswer: { [weak self] in
                                     self?.macOSCall = nil
                                     self?.defaultAnswerArrived()
                                   }).run()
    } : nil)
    guard let ask else { return true }
    // One ask at a time (Return fires the button too): two would mean two of macOS's prompts.
    guard !askingForDefault else { return false }
    askingForDefault = true
    defaultAskCancelled = false
    // Asking again after a decline: the page says macOS is about to ask, not that it was declined.
    defaultDeclined = false
    defer { askingForDefault = false }
    await ask()
    refreshDefaultBrowser()
    defaultDeclined = !dewIsDefault && !defaultAskCancelled
    if dewIsDefault { Analytics.capture(.defaultBrowserSet(from: "setup")) }
    return dewIsDefault
  }

  /// Not now while macOS asks (someone who never answers would wait for ever): setup goes on. Dew
  /// can't take macOS's prompt away, so it stays until it's answered, and the answer still counts (`defaultAnswerArrived`).
  func notNowWhileAsking() {
    guard askingForDefault else { return }
    defaultAskCancelled = true
    model.advance()
  }

  /// macOS's call came back after the page stopped waiting (its prompt had gone, or Not now): the page reads the
  /// default browser again, so a yes that was slow to show, or came after Not now, still counts.
  private func defaultAnswerArrived() {
    guard !askingForDefault else { return }
    refreshDefaultBrowser()
    if dewIsDefault { defaultDeclined = false }
  }

  // MARK: Welcome

  /// The account's name for the card ("you're in, Ada"): the first name.
  var memberName: String {
    if let name = memberNameForSnapshots { return name }
    if let account = accountForSnapshots { return account.name }
    return MemberCard.name(for: env.backend?.account.profile)
  }

  var firstName: String { memberName.split(separator: " ").first.map(String.init) ?? memberName }

  /// When the account started (its first sign-in), if the backend says.
  var memberSince: Date? { accountForSnapshots.map(\.memberSince) ?? env.backend?.account.profile?.createdAt }

  /// The card's look (`MemberMascot.look(for:)`): the account's own mascot, landscape and window, from its user id;
  /// Nibbles on a starry night in the arch without one.
  var memberLook: MemberLook {
    MemberMascot.look(for: accountForSnapshots.map(\.userID) ?? env.backend?.account.profile?.userID)
  }

  private func keepInDockIfAsked() {
    guard keepInDock, offersKeepInDock, allowsDockChange else { return }
    if dock.add(Bundle.main.bundleURL, bundleID: Bundle.main.bundleIdentifier) { isInDock = true }
  }

}

// MARK: The Dock

/// The Dock's kept apps (`com.apple.dock` `persistent-apps`).
@MainActor
protocol SetupDock {
  func contains(_ appURL: URL, bundleID: String?) -> Bool
  /// Adds the app at the end of the kept apps; false when it couldn't.
  func add(_ appURL: URL, bundleID: String?) -> Bool
  /// The app at `appURL` can be kept there (`add` would take it).
  func canAdd(_ appURL: URL) -> Bool
}

extension SetupDock {
  func canAdd(_ appURL: URL) -> Bool { true }
}

/// The real Dock: its preferences, then a restart of the Dock so it shows (as the Dock's own "Keep in Dock" would).
/// Only for an app in an Applications folder: a development build elsewhere is left out.
struct SystemDock: SetupDock {
  private static var domain: CFString { "com.apple.dock" as CFString }
  private static var key: CFString { "persistent-apps" as CFString }

  func contains(_ appURL: URL, bundleID: String?) -> Bool {
    let tiles = CFPreferencesCopyAppValue(Self.key, Self.domain) as? [[String: Any]] ?? []
    return tiles.contains { tile in
      guard let data = tile["tile-data"] as? [String: Any] else { return false }
      if let bundleID, (data["bundle-identifier"] as? String)?.caseInsensitiveCompare(bundleID) == .orderedSame { return true }
      let file = (data["file-data"] as? [String: Any])?["_CFURLString"] as? String
      return file.flatMap(URL.init(string:))?.standardizedFileURL.path == appURL.standardizedFileURL.path
    }
  }

  /// Only an app in an Applications folder: one run from its disk image (gone once it's ejected) or Downloads isn't kept.
  func canAdd(_ appURL: URL) -> Bool {
    let path = appURL.standardizedFileURL.path
    return ["/Applications/", NSHomeDirectory() + "/Applications/"].contains { path.hasPrefix($0) }
  }

  func add(_ appURL: URL, bundleID: String?) -> Bool {
    let path = appURL.standardizedFileURL.path
    guard canAdd(appURL), !contains(appURL, bundleID: bundleID) else { return false }
    var tiles = CFPreferencesCopyAppValue(Self.key, Self.domain) as? [[String: Any]] ?? []
    var data: [String: Any] = [
      "file-data": ["_CFURLString": appURL.absoluteString, "_CFURLStringType": 15],
      "file-label": FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: ""),
      "file-type": 41,
    ]
    if let bundleID { data["bundle-identifier"] = bundleID }
    tiles.append(["tile-data": data, "tile-type": "file-tile"])
    CFPreferencesSetAppValue(Self.key, tiles as CFArray, Self.domain)
    guard CFPreferencesAppSynchronize(Self.domain) else { return false }
    // The Dock reads its kept apps when it starts.
    let restart = Process()
    restart.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
    restart.arguments = ["Dock"]
    try? restart.run()
    return true
  }
}
