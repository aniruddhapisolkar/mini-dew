import AppKit
import DewCore
import Observation

/// Tips in the app: the tour after setup and the hints that follow it.
///
/// The rules are `HintEngine`'s (DewCore, pure): what the person does comes in as events, what to show comes out as
/// effects. This is its host. It owns the engine and the ledger (`<account data>/hints.json`), gives the engine the time
/// and the app's state right now (`HintContext`, built when an event arrives, never polled), and does what the effects
/// say: a card hint becomes `card` and the tour's step `tourCard` (the card UI, `HintPresenter`, shows each in its
/// window's panel and reports back), a compact hint a sticky toast in the key main window. One surface at a time: the
/// engine has one hint up, and none while the tour runs. One per account data folder, on `AppServices`, rebuilt when
/// another account's data opens.
///
/// A hint never takes the keyboard and never brings its control into view: everything here only reads the app.
@MainActor
@Observable
final class HintSystem {
  /// Visual cue on the closed workspace row title during Beat 1 of the Workspaces walkthrough step.
  enum WorkspaceTitleCue: Equatable {
    /// Beat 1 header highlight: real hover fill + downward chevron in place of the workspace icon.
    case hoverChevron
    /// Beat 1 "Show me" press: brief click-press right before the switcher drops down.
    case clickPress
  }

  /// Active scripted hover → click cue on the workspace title in a specific window.
  struct TourWorkspaceTitleCue: Equatable {
    var windowNumber: Int
    var cue: WorkspaceTitleCue
  }

  /// The card hint to show (style `.card`), or nil. The UI shows it beside `anchor` in `window`, then calls `cardPresented`.
  private(set) var card: HintCardModel? {
    didSet { if card?.hint != .markDone { cardDoneRow = nil } }
  }
  /// The compact hint to show in the sidebar footer strip (style `.compact`), or nil.
  private(set) var footerCard: HintCardModel?
  /// Increments whenever a contextual tip (Lazy Search side tip or Mini Window search tip) retires or resets, so the
  /// views that show it refresh at once.
  private(set) var contextualRevision = 0
  /// The tour's card, or nil.
  private(set) var tourCard: TourCardModel? {
    didSet { HintChecks.note("model \(tourCard.map { "\($0.step.rawValue) hidden \($0.hidden) waiting \($0.waiting) anchor \($0.anchor.map { "\($0)" } ?? "-") result \($0.result != nil)" } ?? "nil")") }
  }
  /// Active scripted hover → click cue on the workspace row title while the Workspaces step opens the switcher.
  private(set) var tourWorkspaceTitleCue: TourWorkspaceTitleCue?
  /// What Lazy Search's own 💡 line says while the tour's first step has it open (the card steps aside for it), over the
  /// bar.
  private(set) var lazySearchLine: String?
  /// The practice page whose row shows its ✓ without the pointer on it: the tour's Done step says "click its ✓", and
  /// the card points at this row.
  private(set) var tourDoneRow: UUID?
  /// The active clearable page whose row shows its ✓ without hover while the `markDone` tip card points at it.
  private(set) var cardDoneRow: UUID?

  /// True when a sidebar page row should keep its ✓ Done button visible without hover.
  func showsDoneForRow(_ id: UUID) -> Bool { tourDoneRow == id || cardDoneRow == id }

  // MARK: State

  @ObservationIgnored private weak var services: AppServices?
  @ObservationIgnored private var engine: HintEngine {
    didSet { if tourRuns != engine.ledger.tour.isActive { tourRuns = engine.ledger.tour.isActive } }
  }
  /// The tour runs (`isTourRunning`), kept observable for `holdsSidebarNudges`.
  private(set) var tourRuns = false
  @ObservationIgnored private let store: HintStore
  @ObservationIgnored private let scheduler: any ShellScheduler
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let machineDefaults: UserDefaults
  /// Tips run this launch. Off when the ledger can't be read or is a newer Dew's (it is then left as it is; Reset tips
  /// replaces one that can't be read), and in automated runs (`--e2e…`, `--ui-…`, `--skip-onboarding`) unless `--hints`
  /// is passed.
  @ObservationIgnored private(set) var isEnabled: Bool
  /// Why not, for `dew hints state`.
  @ObservationIgnored private(set) var offReason: String?
  /// This data is past setup (`start`), kept for a ledger replaced later in the launch.
  @ObservationIgnored private var setupDone = false
  /// Which engine the cards' tokens are of. A new engine counts its tokens from 1 again (another account's data,
  /// Reset tips on a ledger that couldn't be read, a test starting over): the card UI, which remembers the tokens it
  /// has seen the end of, forgets them when this changes.
  @ObservationIgnored private(set) var tokenEpoch: Int
  private static var tokenEpochs = 0
  private static func newTokenEpoch() -> Int {
    tokenEpochs += 1
    return tokenEpochs
  }

  /// A test run: the app may never be in front there (`--e2e-background`), so "Dew isn't in front" holds nothing back.
  @ObservationIgnored var ignoresInactive = E2EViewFrames.enabled
  /// Tests: the timers that pace hints (the engine's wake, a compact hint's fade) only move with `advance`.
  @ObservationIgnored var holdsTimers = false
  /// Tests: stats the next events see instead of the app's own (`dew hints fire --stat`).
  @ObservationIgnored var statOverrides: [HintStat: Int] = [:]
  /// Tests: flags the next events see as well as the app's own (a test profile is signed out).
  @ObservationIgnored var flagOverrides: Set<HintFlag> = []

  /// The windows with a sheet coming down or up (a file picker, print, a page's dialog), by window number.
  @ObservationIgnored private var sheets: Set<Int> = []

  @ObservationIgnored private var handling = false
  @ObservationIgnored private var queued: [HintEvent] = []
  @ObservationIgnored private var lastBusy: HintBusy = []
  @ObservationIgnored private var lastSidebarVisible: Bool?
  @ObservationIgnored private var sidebarRevealWork: ScheduledWork?
  @ObservationIgnored private var anchorRecheckWork: ScheduledWork?
  @ObservationIgnored private var observers: [any NSObjectProtocol] = []
  @ObservationIgnored private var stopped = false
  /// The watch on the quiet-moment reasons now in force (`watchQuiet`), and the window it was set up for: an older watch
  /// that fires does nothing, and another window in front gets a new one. Only there while something is at stake.
  @ObservationIgnored private var quietWatch = 0
  @ObservationIgnored private var quietWatching = false
  @ObservationIgnored private weak var watchedApp: AppState?

  // Time: the clock the engine sees (the real one, moved on by tests), and what's due on it.
  @ObservationIgnored private var clockOffset: TimeInterval = 0
  /// What is due on that clock.
  private enum Due: Hashable { case wake, cardAnswer }
  @ObservationIgnored private var deadlines: [Due: Date] = [:]
  @ObservationIgnored private var timers: [Due: ScheduledWork] = [:]
  @ObservationIgnored private var saveWork: ScheduledWork?
  @ObservationIgnored private var unsaved = false
  @ObservationIgnored private var tourPoll: ScheduledWork?
  /// A step's result beat: when it ends, the step is said done (`stepDone`).
  /// The Done step's "Marked as done" toast, about a practice page: it goes when the window leaves the Playground or the
  /// tour ends (else it would follow them out, pointing at a page that's gone).
  @ObservationIgnored private weak var practiceToastApp: AppState?
  @ObservationIgnored private var cardGoneWork: ScheduledWork?

  // Typing and use.
  /// The last key that went to a page or a field (typing), by uptime.
  @ObservationIgnored private var lastKeyDown: TimeInterval?
  /// The last key of the person's, and the last time a key ran a command: a key that runs a command isn't typing.
  @ObservationIgnored private var rawKeyDown: TimeInterval?
  @ObservationIgnored private var commandKey: TimeInterval?
  /// When Dew last posted a key or a click of its own (`dew press`, `dew ui`): what that input sets off a moment later
  /// (a command, a page switch) isn't the person's either.
  @ObservationIgnored private var dewInputAt: TimeInterval = 0
  @ObservationIgnored private var typingCheckQueued = false
  @ObservationIgnored private var lastActivity: Date?
  @ObservationIgnored private var menuTracking = false

  /// The qualifying page and workspace a shown Folder card points at.
  @ObservationIgnored private var folderCardPage: UUID?
  @ObservationIgnored private var folderCardWorkspace: UUID?
  /// `showForScenario(card:)` is staging a Folder card: with no site repeated 3x on screen it points at the page in front.
  @ObservationIgnored private var stagingScenarioFolderCard = false

  /// The compact hint on screen: a sidebar footer strip in a main window.
  private struct Compact {
    var token: Int
    var hint: HintID
    weak var app: AppState?
    var shownAt: Date
  }
  @ObservationIgnored private var compact: Compact?
  /// When the card UI said the card is on screen (nil: not yet).
  @ObservationIgnored private var cardShownAt: Date?
  /// How the last card hint that was on screen ended ("Got it!", "Later", hidden when its moment passed), for
  /// `dew hints state` and tests.
  @ObservationIgnored private(set) var lastCardEnding: (token: Int, ending: HintEnding)?

  /// The tour while it runs.
  private struct TourRun {
    var step: TourStep
    var cohort: TourCohort
    var resumed: Bool
    /// The window it started in: it stays there.
    weak var app: AppState?
    /// The user's real regular non-private workspace acting as the tour stage (nil if none available in this window).
    var stageWorkspaceID: UUID?
    /// The stage workspace is ready and the step's card may show.
    var prepared = false
    /// The sidebar was hidden and the tour showed it: docked, or over the page in a small window or focus mode, where it
    /// closes again when the tour ends.
    var showedSidebar = false
    /// Steps this tour leaves out, decided once and kept: the dots count the same from the first card to the last.
    var leftOut: Set<TourStep>?
    /// Workspaces step: they hopped to another workspace (Quick, Agents, or another space) and need to return.
    var hopped = false
    /// The outward hop was done manually by the user (not Show me).
    var hoppedByUser = false
    /// Show me hopped for them: the card there says where they are, and its one button is Hop back (`TourCopy.bodyDemo`).
    var hopDemo = false
    /// Whether Quick held zero real pages when this hop entered it (decides if Esc returns to the stage workspace).
    var quickWasEmptyBeforeHop = false
    /// Quick is currently shown in another window: show the local workspace / Next fallback instead of stealing focus.
    var quickInOtherWindow = false
    /// Dew Agent panel was already open when `.askDew` prepared (advances without practice credit).
    var dewAgentWasOpenAtPrepare = false
    /// The sidebar step one part at a time (`HintLook.sidebarOneAtATime`): the part its card is on.
    var sidebarPart = 0
    /// Set Up with Dew's "Go ahead": it runs, its card is down, and the finale waits for it to settle.
    var dewAgentSetupRunning = false
    /// Set Up with Dew's step opened Dew Agent's chat, a new one, so its prompt is in the list the card points at (once:
    /// closed by the person, it stays closed).
    var dewAgentSetupOpened = false
    /// Show me just demonstrated the step: its card stays where it is and says what happened until the person presses
    /// Next (`stepDone`, `tourNext`). Self-performed steps advance immediately without a result gate.
    var result: String?
    /// Provenance carried by `result` for `tourNext()` (false for Show me / already-open panel).
    var resultPerformed = false
  }
  @ObservationIgnored private var tour: TourRun?
  /// Monotonic serial bumped on every step change, start, end, or test reset to cancel stale async Show me demos.
  @ObservationIgnored private var tourRunSerial = 0
  @ObservationIgnored private var searchDemoTask: Task<Void, Never>?
  @ObservationIgnored private var workspaceOpenTask: Task<Void, Never>?
  /// Source window for the one-shot Skip tour footer receipt (`tourSkipped`).
  @ObservationIgnored private weak var skipReceiptApp: AppState?
  /// While the last card is up: Return and Esc are its "Start browsing" (its panel can't take the keyboard, so they'd
  /// reach the page). ⌘, ⌥ and ⌃ keys pass through.
  @ObservationIgnored private var finaleKeys: Any?
  /// Return presses Next while a step's result card is up (`watchResultKeys`).
  @ObservationIgnored private var resultKeys: Any?
  /// The person asked for this tour themselves (Help › Restart walkthrough): it runs with Tips off too.
  @ObservationIgnored private var tourAskedFor = false
  /// The tour waits for something only a look can tell (the app getting ready, its control coming into sight), and
  /// until when it keeps looking (uptime).
  @ObservationIgnored private var tourWaits = false
  /// What it waits for comes within a frame (the ✓ the Done step holds up on its row): the next looks come at once.
  /// A few only; a ✓ that stays away (the row being renamed) is looked for at the usual pace.
  @ObservationIgnored private var tourLooksSoon = false
  @ObservationIgnored private var tourQuickLooks = 0
  @ObservationIgnored private var tourLooksUntil: TimeInterval = 0
  /// Setup's end: the tour's first step gets ready no sooner than this (uptime), the grown window seen standing still
  /// first (`setupFinished(after:)`), and the look that starts it then.
  @ObservationIgnored private var tourPreparesAt: TimeInterval = 0
  @ObservationIgnored private var tourPauseOver: ScheduledWork?
  /// When the tour last slid a sidebar out for its step (uptime): its card looks for its control at once meanwhile.
  @ObservationIgnored private var tourSlidSidebarAt: TimeInterval?
  /// The window whose sidebar the tour is sliding out, from the turn that holds it in place until the slide's first commit
  /// is out (`showSidebarForTour`): its sidebar counts as out, and the card waits.
  @ObservationIgnored private weak var tourSlideApp: AppState?
  /// After the tour's slide, its card shows no sooner than this (uptime): the slide nearly out, so the card comes as it
  /// settles (`slideAfterHold`). A look before then keeps it hidden.
  @ObservationIgnored private var tourCardNotBefore: TimeInterval = 0
  /// What the tour depended on at the last look (`tourInputs`): only a change of these starts the two minutes again.
  @ObservationIgnored private var tourInputsSeen: [String] = []

  private static let homeKey = "hints.playgroundHome"
  /// The person kept Set Up with Dew's tick on the welcome card (`setupFinished(dewAgentSetup:)`): the tour's
  /// `dewAgentSetup` step asks them. Cleared once answered, when that tour ends however it ends (`endTour`), and at a
  /// restart (`restartTour`): it belongs to that welcome card's tour, so Help's Restart walkthrough never asks it.
  private static let dewAgentSetupKey = "hints.tour.dewAgentSetup"
  /// This launch ended an unfinished tour by the two-launch rule (`launched(ordinary:)`): onboarding's setup kept across
  /// the quit is dropped, not left in Dew Agent's panel.
  private(set) var tourGaveUpAtLaunch = false
  /// The welcome card's tour runs, with its Sort with Dew step still to come or up: onboarding's setup kept across a
  /// quit is that step's.
  var setupStepAhead: Bool {
    isEnabled && !stopped && !tourSilenced && engine.ledger.tour.isActive && dewAgentSetupWanted && engine.ledger.tour.step != .finale
  }
  private var dewAgentSetupWanted: Bool { defaults.bool(forKey: Self.dewAgentSetupKey) }
  private static let cleanQuitKey = "hints.quitCleanly"
  static let restartedByUpdaterKey = "hints.restartedByUpdater"

  // MARK: Life

  /// `--hints`, or `DEW_HINTS=1` (what the test Macs' runners can pass: `--env`, not switches) turns them on.
  static var offForAutomation: Bool {
    AppDelegate.isAutomatedRun && !ProcessInfo.processInfo.arguments.contains("--hints")
      && ProcessInfo.processInfo.environment["DEW_HINTS"] != "1"
  }

  /// - Parameter store: tests: another folder's ledger.
  init(services: AppServices, store: HintStore? = nil) {
    self.services = services
    scheduler = services.scheduler
    defaults = services.defaults
    machineDefaults = services.machineDefaults
    let store = store ?? HintStore(userDataDirectory: services.dataDirectory)
    self.store = store
    var ledger: HintLedger?
    if Self.offForAutomation {
      offReason = "an automated run (pass --hints)"
    } else {
      switch store.find() {
      case .ledger(let found): ledger = found
      case .newer: offReason = "hints.json is a newer Dew's"
      case .unreadable: offReason = "hints.json can't be read (Reset tips replaces it)"
      }
    }
    engine = HintEngine(ledger: ledger ?? HintLedger())
    tokenEpoch = Self.newTokenEpoch()
    isEnabled = ledger != nil
    tourRuns = engine.ledger.tour.isActive
    if isEnabled { wire() }
  }

  /// Listens to what the person does (`HintReporter`). (Tests call it again after another `HintSystem` took over.)
  func wire() {
    guard let reporter = services?.actions.hints else { return }
    reporter.sink = { [weak self] event in self?.reported(event) }
    reporter.onLazySearchPick = { [weak self] id in self?.lazySearchPicked(id) }
    reporter.onPageDone = { [weak self] id, workspaceID in self?.practicePageDone(id, inWorkspace: workspaceID) }
    reporter.onSideOpened = { [weak self] id in self?.sideOpened(id) }
    // A `dew` command's own task, and the keys and clicks it posts (and what those set off right after): not the person.
    reporter.isAutomatedElsewhere = { [weak self] in
      DewCommands.caller != nil || AppActivation.dewCommandsRunning > 0
        || ProcessInfo.processInfo.systemUptime - (self?.dewInputAt ?? 0) < 0.25
    }
    AppExtras.hints?.watchAgents(asked: { [weak self] in
      self?.services?.actions.hints.agentSignal(.agentWaiting)
    }, answeredFromSearch: { [weak self] in
      self?.services?.actions.hints.signal(.agentRepliedFromSearch)
    })
    HintAnchors.onRegister = { [weak self] in
      self?.scheduleAnchorRecheck()
    }
  }

  /// Coalesced recheck when a tagged control mounts in a window, so waiting anchored hints wake immediately.
  private func scheduleAnchorRecheck() {
    guard isEnabled, !stopped, hasStake, card == nil, anchorRecheckWork == nil else { return }
    anchorRecheckWork = scheduler.schedule(after: .milliseconds(100)) { [weak self] in
      guard let self else { return }
      self.anchorRecheckWork = nil
      guard self.hasStake, self.card == nil else { return }
      self.send(.contextChanged)
    }
  }

  /// Dew opened (or another account's data did). `setupDone`: this data is past setup already (a profile older than
  /// Tips gets no tour: it is told once). `personOpenedDew`: a launch of the person's own, not an account switch.
  func start(setupDone: Bool, personOpenedDew: Bool) {
    self.setupDone = setupDone
    // The updater's restart and a launch after a crash aren't the person coming back: they never count against a tour.
    let updater = Self.restartedByUpdater(stamp: machineDefaults.double(forKey: Self.restartedByUpdaterKey), now: Date().timeIntervalSince1970)
    let quitCleanly = machineDefaults.object(forKey: Self.cleanQuitKey) as? Bool ?? true
    machineDefaults.removeObject(forKey: Self.restartedByUpdaterKey)
    machineDefaults.set(false, forKey: Self.cleanQuitKey)
    guard isEnabled else {
      // Tips aren't running this launch (the ledger can't be read or is a newer Dew's, a test run): any practice pages
      // or legacy Playground left by a tour are still Dew's to sweep.
      sweepPracticePages()
      return
    }
    observe()
    launched(ordinary: personOpenedDew && quitCleanly && !updater)
  }

  /// A launch as the engine sees it (tests call it for "quit and opened again"): the tour picks up or gives up, data past
  /// setup is told so once, and practice pages or a legacy Playground no tour needs any more are swept.
  func launched(ordinary: Bool) {
    guard isEnabled else { return }
    let touring = engine.ledger.tour.isActive
    send(.launched(ordinary: ordinary))
    // The two-launch rule ended it just now (`HintEngine.launched`): onboarding's setup kept across the quit goes too.
    if touring, !engine.ledger.tour.isActive { tourGaveUpAtLaunch = true }
    if setupDone, !engine.ledger.setupFinished { send(.setupFinished(cohort: .fresh, tour: false)) }
    // A link that launched Dew landed in Junk drawer before Tips listened: told now, in this launch's session.
    services?.actions.hints.releaseHeldLinkArrival()
    // A tour cut short by a quit after it ended: sweep any lingering practice pages or legacy Playground.
    if !engine.ledger.tour.isActive { sweepPracticePages() }
  }

  /// The updater's Restart was asked for `stamp` (seconds since 1970; 0: never) and this launch follows it. Not one from
  /// long ago: a restart that never came (the quit was canceled) isn't this launch's.
  static func restartedByUpdater(stamp: Double, now: Double) -> Bool {
    stamp > 0 && now >= stamp && now - stamp < 3600
  }

  /// How long the updater's quit may take to begin after its Restart was asked for.
  static let updaterQuitGrace: TimeInterval = 15

  /// The updater's Restart was asked for at `stamp`, and `updaterQuitGrace` later Dew is still here with no quit under
  /// way: that restart never came (its quit didn't arrive, or was held up and dropped). Its mark goes, so a quit by
  /// hand that follows is the person's own and so is the launch after it. A quit under way keeps the mark (it is the
  /// updater's), and so does a newer Restart's mark (another `stamp`).
  static func forgetUpdaterRestartThatNeverCame(stamp: Double, quitUnderWay: Bool, in defaults: UserDefaults) {
    guard !quitUnderWay, defaults.double(forKey: restartedByUpdaterKey) == stamp else { return }
    defaults.removeObject(forKey: restartedByUpdaterKey)
  }

  /// At quit: the updater's Restart was asked for more than a minute ago and this is only the quit now, so it isn't the
  /// updater's (its own comes within seconds): the next launch is the person's.
  static func updaterRestartIsStale(stamp: Double, now: Double) -> Bool {
    stamp > 0 && now - stamp > 60
  }

  private func observe() {
    guard observers.isEmpty else { return }
    for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                 NSWindow.didEndLiveResizeNotification, NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification,
                 NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification, NSView.boundsDidChangeNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        let name = note.name
        nonisolated(unsafe) let menu = note.object as? NSMenu
        let sheetWindow = note.object as? NSWindow
        MainActor.assumeIsolated {
          guard let self else { return }
          // Scrolling a sidebar table can bring an existing target row (e.g. `.folderTarget`) into view without mounting a new probe.
          if name == NSView.boundsDidChangeNotification {
            guard self.hasStake, self.card == nil else { return }
            self.scheduleAnchorRecheck()
            return
          }
          // A sheet on a window is a modal there (it isn't attached yet when it's announced: it's kept by window).
          if name == NSWindow.willBeginSheetNotification, let sheetWindow { self.sheets.insert(sheetWindow.windowNumber) }
          if name == NSWindow.didEndSheetNotification, let sheetWindow {
            self.sheets.remove(sheetWindow.windowNumber)
            // (The window may still say it has the sheet as this is announced: one more look right after.)
            self.scheduler.schedule(after: .milliseconds(150)) { [weak self] in self?.quietMayHaveChanged() }
          }
          // Only the menu bar's menus (a page's or a row's menu closes as fast as it opens something).
          let isMainMenu = menu.map { $0 === NSApp.mainMenu } ?? false
          if name == NSMenu.didBeginTrackingNotification { if isMainMenu { self.menuTracking = true } else { return } }
          if name == NSMenu.didEndTrackingNotification { if isMainMenu { self.menuTracking = false } else { return } }
          if name == NSApplication.didResignActiveNotification {
            self.flush()
            self.awayFromDew = true
          }
          // Dew came to the front: a tour waiting for its control looks again for a while.
          if name == NSApplication.didBecomeActiveNotification {
            self.lookForTour()
            // Back from another app (not Dew's own launch, nor a `dew` command bringing it forward): the moment for
            // "Lazy Search from anywhere".
            if self.awayFromDew {
              self.awayFromDew = false
              self.services?.actions.hints.signal(.cameBackToDew)
            }
          }
          self.quietMayHaveChanged()
        }
      })
    }
  }

  /// Quit, or this account's data closing: what was learned is written now.
  func stop(quitting: Bool) {
    if quitting {
      let stamp = machineDefaults.double(forKey: Self.restartedByUpdaterKey)
      if Self.updaterRestartIsStale(stamp: stamp, now: Date().timeIntervalSince1970) { machineDefaults.removeObject(forKey: Self.restartedByUpdaterKey) }
    }
    guard isEnabled, !stopped else { return }
    // A tip up at quit (or as this account's data closes) is hidden by that, as by any moment passing: never retired.
    endVisible(.withdrawn)
    stopped = true
    if quitting { machineDefaults.set(true, forKey: Self.cleanQuitKey) }
    flush()
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    sheets = []
    for work in timers.values { work.cancel() }
    timers = [:]
    deadlines = [:]
    sidebarRevealWork?.cancel()
    sidebarRevealWork = nil
    anchorRecheckWork?.cancel()
    anchorRecheckWork = nil
    saveWork?.cancel()
    tourPoll?.cancel()
    tourPoll = nil
    cancelSearchDemo()
    watchFinaleKeys(false)
    watchResultKeys(false)
    cardGoneWork?.cancel()
    quietWatch += 1
    quietWatching = false
    compact = nil
    footerCard = nil
    card = nil
    tourCard = nil
    lazySearchLine = nil
    tourDoneRow = nil
    cardDoneRow = nil
    AppExtras.hints?.watchAgents(asked: nil, answeredFromSearch: nil)
    HintAnchors.onRegister = nil
    let reporter = services?.actions.hints
    reporter?.sink = nil
    reporter?.onLazySearchPick = nil
    reporter?.onPageDone = nil
    reporter?.onSideOpened = nil
    reporter?.onPageSwitch = nil
    reporter?.isAutomatedElsewhere = nil
  }

  private var keyApp: AppState? { services?.windows.active }
  /// Another app has been in front since Dew last was.
  private var awayFromDew = false
  private var env: CommandEnvironment? { services?.commandSystem?.env }

  // MARK: The clock

  var now: Date { Date().addingTimeInterval(clockOffset) }

  private func arm(_ timer: Due, after seconds: TimeInterval) {
    deadlines[timer] = now.addingTimeInterval(max(0, seconds))
    timers[timer]?.cancel()
    timers[timer] = nil
    guard !holdsTimers else { return }
    timers[timer] = scheduler.schedule(after: .milliseconds(Int(max(0, seconds) * 1000))) { [weak self] in self?.fire(timer) }
  }

  private func disarm(_ timer: Due) {
    deadlines[timer] = nil
    timers[timer]?.cancel()
    timers[timer] = nil
  }

  private func fire(_ timer: Due) {
    guard deadlines[timer] != nil else { return }
    disarm(timer)
    switch timer {
    case .wake: send(.wake)
    case .cardAnswer: cardNeverAnswered()
    }
  }

  /// Tests (`dew hints advance`): the clock moves on by `seconds` and what fell due runs. `using`: as if the person
  /// used Dew all that time (something every minute), so use time passes too.
  func advance(by seconds: TimeInterval, using: Bool = false) {
    guard seconds > 0 else { return }
    var left = seconds
    while left > 0 {
      let step = using ? min(60, left) : left
      clockOffset += step
      left -= step
      if using { send(.activity) }
      fireDue()
    }
  }

  private func fireDue() {
    for _ in 0..<32 {
      let moment = now
      guard let due = deadlines.filter({ $0.value <= moment }).min(by: { $0.value < $1.value })?.key else { return }
      fire(due)
    }
  }

  // MARK: Events in

  /// Something the person did, said by the code that did it (`HintReporter`).
  private func reported(_ event: HintEvent) {
    if case .signal(.workspaceSwitched) = event { workspaceSwitched() }
    if case .signal(.searchedFromAnyApp) = event {
      services?.miniWindows.clearSearchTip()
      contextualRevision &+= 1
    }
    if case .signal(.siteSearchUsed) = event { contextualRevision &+= 1 }
    if case .signal(.hindsightUsed) = event { contextualRevision &+= 1 }
    if case .command(_, let via) = event, via == .key || via == .classicKey {
      // The key ran a command: that isn't typing.
      commandKey = ProcessInfo.processInfo.systemUptime
    }
    lastActivity = now
    send(event)
  }

  /// Gives the engine an event with the app as it is now, and does what it says.
  func send(_ event: HintEvent) {
    guard isEnabled, !stopped else { return }
    if handling {
      queued.append(event)
      return
    }
    handling = true
    handle(event)
    while !queued.isEmpty { handle(queued.removeFirst()) }
    handling = false
    watchQuietIfNeeded()
  }

  private func handle(_ event: HintEvent) {
    checkPinCard()
    // The controls' places are only looked up when a hint could show: most events are just counted.
    let atStake = hasStake
    let context = makeContext(anchors: atStake)
    lastBusy = context.busy
    perform(engine.handle(event, context: context, now: now))
    if !atStake, hasStake {
      // The event opened a chance: look again, this time knowing which controls are in sight.
      perform(engine.handle(.contextChanged, context: makeContext(anchors: true), now: now))
    }
  }

  /// A hint is up, waiting or has a chance open: what the app looks like matters to the engine right now.
  private var hasStake: Bool { engine.visibleHint != nil || engine.waitingHint != nil || !engine.openChances.isEmpty }

  /// Input of the person's own: not what `dew` posted (`WindowInput.asDew`), nor anything while a script or an agent
  /// acts (`HintReporter.isAutomated`). Posted input never counts as using Dew.
  private func isPersons(_ event: NSEvent) -> Bool {
    if WindowInput.isOwn(event) {
      dewInputAt = ProcessInfo.processInfo.systemUptime
      return false
    }
    return services?.actions.hints.isAutomated != true
  }

  /// A key went down (`DewApplication`, every key before it is dispatched): the person is here, and may be typing.
  /// Typing is a key that goes to a page or a field; one that runs a command isn't (pressing the very key a hint
  /// teaches must not take the hint down). Which it was is known a moment later: a key the page hands back runs its
  /// command after the page has seen it.
  func keyDown(_ event: NSEvent) {
    guard isEnabled, !stopped, isPersons(event) else { return }
    rawKeyDown = ProcessInfo.processInfo.systemUptime
    guard !typingCheckQueued else { return }
    typingCheckQueued = true
    scheduler.schedule(after: .milliseconds(150)) { [weak self] in
      guard let self else { return }
      self.typingCheckQueued = false
      guard let key = self.rawKeyDown, !self.stopped else { return }
      if (self.commandKey ?? 0) < key {
        // No command ran for it: it went to a page or a field.
        self.lastKeyDown = key
        if self.engine.visibleHint != nil { self.send(.contextChanged) }
      }
      self.noteUse()
    }
  }

  /// A mouse button went down in one of Dew's windows.
  func mouseDown(_ event: NSEvent) {
    guard isEnabled, isPersons(event) else { return }
    noteUse()
  }

  /// The person did something nothing here counts (a click, a key, a page loaded): they're using Dew. At most one event
  /// every 20 seconds reaches the engine.
  func noteUse() {
    guard isEnabled, !stopped else { return }
    let moment = now
    if let lastActivity, moment.timeIntervalSince(lastActivity) < 20, moment >= lastActivity { return }
    lastActivity = moment
    send(.activity)
  }

  /// A setting Tips read changed (Tips on or off, fewer hints): look again now. Tips switched off silence a tour too
  /// (it keeps its step for when they're back on), also one the person had asked for.
  func settingsChanged() {
    guard isEnabled else { return }
    if services?.preferences.enableNudges == false { tourAskedFor = false }
    send(.contextChanged)
    lookForTour()
    watchQuietIfNeeded()
  }

  // MARK: The app right now

  private var isTyping: Bool { typingReason != nil }

  /// Why the person counts as typing right now, or nil (`dew hints state` says it: "why didn't the hint show?").
  private var typingReason: String? {
    if let lastKeyDown, ProcessInfo.processInfo.systemUptime - lastKeyDown < 4 { return "a key went to a page or a field in the last 4 s" }
    guard let app = keyApp, let window = app.window else { return nil }
    return fieldHasKeyboard(app, window)
  }

  /// A field of Dew's or of the page has the keyboard: what's typed goes there.
  private func fieldHasKeyboard(_ app: AppState, _ window: NSWindow) -> String? {
    if window.firstResponder is NSTextView { return "a field has the keyboard" }
    if app.focusedArea != .app, app.focusedTab?.liveState.isEditableFocused == true { return "the page's field has the keyboard" }
    return nil
  }

  /// Every reason to stay quiet that holds now. Reads the app's observable state, so `watchQuiet` hears when one changes.
  /// `watched`: read for that watch, so nothing that changes many times a second is read (a page's load progress: an
  /// error page is then seen at the next event instead of at once).
  func busyNow(watched: Bool = false) -> HintBusy {
    guard let services, let app = keyApp, let window = app.window, !app.isClosed else { return [.inactive] }
    var busy: HintBusy = []
    let key = NSApp.keyWindow
    if key is MiniWindow {
      busy.insert(.miniWindow)
    } else if !ignoresInactive, !NSApp.isActive || !app.isKeyWindow {
      busy.insert(.inactive)
    }
    if key is HTMLFullscreenWindow { busy.insert(.media) }
    if isTyping { busy.insert(.typing) }
    if NSEvent.pressedMouseButtons != 0 || app.sidebar.isDragging { busy.insert(.pointer) }
    // (The theme picker isn't one of the modal systems' modals: the window around it is its preview.)
    if app.isAnyModalShowing || services.commandSystem?.env.modals.modal != nil || app.extensions?.popup != nil || menuTracking
        || hasSheet(window) || app.showsThemePicker {
      busy.insert(.modal)
    }
    // Another of Dew's teaching surfaces is up: one at a time. Hindsight's one-time offer and a site's suggestion toast
    // (they asked first: `mayShowOtherTeaching`, `isTeaching`), a mini-window's tip, and a guide Dew Agent is playing (its box and card
    // point at controls as the tour's do; the person asked for it, so Tips wait until it ends).
    if app.toasts.toasts.contains(where: { $0.id == HindsightService.offerToastID || $0.id.hasPrefix(SiteSuggestionToaster.toastIDPrefix) || $0.id == "shelves.saved" })
        || services.miniWindows.isShowingTeachingTip || GuidePlayer.shared.isPlaying {
      busy.insert(.attention)
    }
    if app.focus.focusMode { busy.insert(.focusMode) }
    let shown = app.windowVisibleTabs
    if app.currentWorkspace?.isPrivate == true || shown.contains(where: { services.runtime.isPrivate($0) }) { busy.insert(.privatePage) }
    if !app.htmlFullscreenWindows.isEmpty || shown.contains(where: { Self.usesMedia($0, services.runtime) }) { busy.insert(.media) }
    if AppExtras.hints?.agentShows(on: shown.map(\.id)) == true { busy.insert(.agent) }
    // A Mac waiting for an encrypted account's key: its sidebar is empty until it's let in, so Tips and the tour wait.
    if services.requiresSignIn || services.onboarding != nil || PermissionGuide.shared.request != nil || services.crashNote != nil
        || services.liveSync?.needsHistoryKey == true
        || shown.contains(where: { Self.needsAttention($0, loadErrors: !watched) }) {
      busy.insert(.attention)
    }
    if window.inLiveResize { busy.insert(.resizing) }
    return busy
  }

  /// A sheet is on the window (a page's file picker, print, a dialog shown as a sheet): a modal there, for a hint and
  /// for the tour's card.
  private func hasSheet(_ window: NSWindow) -> Bool { window.attachedSheet != nil || sheets.contains(window.windowNumber) }

  /// Playing sound or video, in a page's full screen or picture in picture, or using the camera, the microphone or the
  /// screen (`PageComebacks.isBusy`'s list).
  private static func usesMedia(_ tab: BrowserTab, _ runtime: TabRuntime) -> Bool {
    let live = tab.liveState
    if live.isAudible || live.hasVideo || live.isInPictureInPicture || live.isFullscreen || live.inFullscreenWindow { return true }
    guard let state = runtime.browser(for: tab)?.state else { return false }
    return state.isCapturingCamera || state.isCapturingMicrophone || state.isCapturingScreen
  }

  /// The page shows an error, a "something's wrong" card or is coming back: that matters more than a hint.
  private static func needsAttention(_ tab: BrowserTab, loadErrors: Bool) -> Bool {
    let live = tab.liveState
    if live.isCrashed || live.trouble != nil || live.comeback != nil { return true }
    return loadErrors && live.loadError != nil
  }

  private func makeContext(anchors: Bool) -> HintContext {
    guard let services else { return HintContext(tipsOn: false, busy: [.inactive]) }
    var context = HintContext(tipsOn: services.preferences.enableNudges, reduceHints: services.preferences.reduceHints, busy: busyNow())
    guard let app = keyApp, let window = app.window else { return context }
    if let workspace = app.currentWorkspace {
      let regular = !workspace.isPrivate && !workspace.isBuiltIn
      if regular { context.flags.insert(.regularWorkspace) }
      if workspace.isAgents { context.flags.insert(.inAgentsHub) }
      context.stats[.pagesInWorkspace] = workspace.tabs.count
      // 0 while Clear has nothing to close (only open pages are left: it keeps them, `PinnedSection.closedByClear`), so its
      // tip never points at it grayed out. Those are two pages at most, under Mark Done's counts either way.
      let clearable = workspace.tabs.reduce(0) { $0 + (PinnedSection.isClearTarget($1) ? 1 : 0) }
      context.stats[.clearablePagesInWorkspace] = workspace.tabs.contains(where: PinnedSection.closedByClear) ? clearable : 0
      if let active = workspace.primaryTab, !active.displayInSideView, PinnedSection.isClearTarget(active) {
        context.flags.insert(.activePageClearable)
      }
      // "Too many pages" is the list no longer fitting the sidebar, whatever their number; then, the most loose
      // pages one site has (a folder's worth).
      let overflows = app.dragController.tabList?.mainListOverflows == true
      context.stats[.pageListOverflows] = overflows ? 1 : 0
      if overflows && regular {
        context.stats[.pagesOfOneSite] = Self.topLooseSitePages(in: workspace).count
      }
      // Tidy asks Dew: only where Dew Agent may be asked (signed in, Tidy on, regular workspace, canTidy, not already tidying).
      if regular, AppExtras.hints?.tidyAsksDew(workspace, services: services) == true {
        context.flags.insert(.dewAgentOn)
      }
    }
    if env?.shortcuts.searchFromAnyAppShortcut != nil { context.flags.insert(.globalSearchReady) }
    if !app.layout.showLeftPanel && !app.focus.focusMode { context.flags.insert(.sidebarHiddenNow) }
    if !app.splitScreenShowsSideTab { context.flags.insert(.splitClosed) }
    // Dew Agent can be asked (Settings › AI), and answers someone signed in.
    if askDewOn { context.flags.insert(.askDewOn) }
    if services.backend?.ai.isOn(.previews) == true { context.flags.insert(.previewsOn) }
    if app.nowPlaying.card != nil { context.flags.insert(.mediaCardVisible) }
    if !(NSApp.keyWindow is MiniWindow), app.layout.showLeftPanel, app.crashNote == nil, !app.showsUpdateCard {
      context.flags.insert(.sidebarFooterFree)
    }
    if AppExtras.hints?.agentQuestionWaiting == true { context.flags.insert(.agentQuestionWaiting) }
    if services.preferences.allowCommandLineControl || !services.library.agentThreads.isEmpty || AppExtras.hints?.agentMarksShown == true {
      context.flags.insert(.hasConnectedAgent)
    }
    // The workspaces the person made or was given: not incognito ones or Dew's own (Junk drawer, Agent hub, the Playground).
    context.stats[.workspaces] = services.library.workspaces.filter { !$0.isPrivate && !$0.isBuiltIn }.count
    context.stats[.windowWidth] = Int(window.frame.width)
    context.stats.merge(statOverrides) { _, forced in forced }
    context.flags.formUnion(flagOverrides)
    if anchors { context.visibleAnchors = visibleAnchors(in: app, window) }
    return context
  }

  private func visibleAnchors(in app: AppState, _ window: NSWindow) -> Set<HintAnchorID> {
    setRowTargets(for: app, window)
    return Set(HintAnchorID.allCases.filter { HintAnchors.visibleFrame($0, in: window) != nil })
  }

  /// The loose top-level Main pages of the site with the most such pages in `workspace`.
  private static func topLooseSitePages(in workspace: Workspace) -> [BrowserTab] {
    var byHost: [String: [BrowserTab]] = [:]
    for tab in workspace.tabs where !tab.pinned && tab.folderID == nil && tab.parent == nil && !tab.displayInSideView {
      if let host = tab.url?.host, !host.isEmpty { byHost[host, default: []].append(tab) }
    }
    return byHost.values.max(by: { $0.count < $1.count }) ?? []
  }

  /// Which page (or workspace) each anchor that is one of several means in this window now: the page in front, the
  /// qualifying folder target page, the tour's practice page and its ✓, and the tile of the workspace the tour goes back to.
  private func setRowTargets(for app: AppState, _ window: NSWindow) {
    var targets: [HintAnchorID: UUID] = [:]
    if let workspace = app.currentWorkspace {
      if let active = workspace.primaryTab { targets[.activePageRow] = active.id }
      if !workspace.isPrivate && !workspace.isBuiltIn {
        // Keep a visible Folder card pinned to its original row so scrolling never jumps "this page" onto another tab.
        if card?.hint == .folder, card?.windowNumber == window.windowNumber, let pinned = folderCardPage {
          targets[.folderTarget] = pinned
        } else {
          let group = Self.topLooseSitePages(in: workspace)
          if group.count >= 3,
             let visible = group.first(where: { HintAnchors.pageRowFrame($0.id, in: window) != nil }) {
            targets[.folderTarget] = visible.id
          } else if stagingScenarioFolderCard, let active = workspace.primaryTab {
            // UI scenarios show every tip over demo data even when no site repeats 3x. Only them: elsewhere, with no
            // qualifying row on screen, the Folder card has nothing to point at and isn't presented.
            targets[.folderTarget] = active.id
          }
        }
      }
    }
    // Tour practice row target (Page two preferred, else first practice primary tab in the current workspace or stage)
    // and return workspace tile target (the starting stage workspace when hopped away during `.workspaces`).
    if let ws = app.currentWorkspace {
      let practice = ws.primaryTabs.filter(\.isPlaygroundPractice)
      if let page = practice.first(where: { $0.title == TourScript.practicePage })
            ?? practice.first(where: { $0 === ws.primaryTab })
            ?? practice.first {
        targets[.playgroundPageRow] = page.id
        targets[.practiceDoneButton] = page.id
      }
    }
    if let doneRow = cardDoneRow {
      targets[.practiceDoneButton] = doneRow
    }
    if let stage = currentStageWorkspace(for: app) {
      if app.currentWorkspace !== stage {
        targets[.homeWorkspaceTile] = stage.id
      } else if let other = services?.library.visibleWorkspacesInThisWindow.first(where: { $0 !== stage && !$0.isPrivate }) {
        targets[.homeWorkspaceTile] = other.id
      }
    } else if let playground = services?.actions.playground {
      // UI scenario / legacy fallback when a Playground workspace is explicitly mounted.
      let all = services?.library.workspaces ?? []
      let before = all.firstIndex { $0 === playground }.flatMap { $0 > 0 ? all[$0 - 1] : nil }
      if app.currentWorkspace === playground, let back = home() ?? before {
        targets[.homeWorkspaceTile] = back.id
      } else if app.currentWorkspace !== playground {
        targets[.homeWorkspaceTile] = playground.id
      }
    }
    HintAnchors.targets[window.windowNumber] = targets
  }

  /// Something is at stake for which a quiet moment beginning or ending matters: a hint with a chance open, waiting or
  /// up, or a tour that shows. Otherwise nothing watches (Tips off, nothing to teach right now).
  private var needsQuietWatch: Bool { hasStake || (tour != nil && !tourSilenced) || card != nil }

  /// Sets the watch up when something is at stake and it isn't there, or is another window's.
  private func watchQuietIfNeeded() {
    guard isEnabled, !stopped, needsQuietWatch, !quietWatching || watchedApp !== keyApp else { return }
    watchQuiet()
  }

  /// Hears when a reason to stay quiet begins or ends (a modal, focus mode, sound, an agent, sign-out…), through
  /// Observation: no timer looks. Each change is one cheap look, and the watch is set up again only while it's needed.
  private func watchQuiet() {
    guard isEnabled, !stopped else { return }
    quietWatch += 1
    let watch = quietWatch
    quietWatching = true
    if watchedApp !== keyApp || lastSidebarVisible == nil { lastSidebarVisible = keyApp?.layout.sidebarVisible }
    watchedApp = keyApp
    withObservationTracking {
      _ = busyNow(watched: true)
      _ = tourInputs()
      if hasStake {
        _ = keyApp?.layout.sidebarVisible
        _ = keyApp?.layout.showLeftPanel
        _ = keyApp?.showsUpdateCard
        _ = keyApp?.crashNote
        _ = services?.windows.active
      }
      if let compact {
        _ = compact.app?.isClosed
        _ = compact.app?.layout.showLeftPanel
        _ = compact.app?.showsUpdateCard
        _ = compact.app?.crashNote
      }
      // The Folder card points at a specific row: another page or workspace coming to the front is heard too.
      if let card, card.hint == .folder { _ = pageInFront(ofWindow: card.windowNumber) }
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.quietWatch == watch else { return }
        self.quietWatching = false
        self.quietMayHaveChanged()
      }
    }
  }

  private func quietMayHaveChanged() {
    guard isEnabled, !stopped else { return }
    if tour != nil {
      // Something of the tour's own changed: it looks for a while again. Anything else: one look.
      let inputs = tourInputs()
      if inputs != tourInputsSeen {
        tourInputsSeen = inputs
        lookForTour()
      } else {
        refreshTour()
      }
    }
    checkPinCard()
    if let compact {
      let owner = compact.app
      if owner == nil || owner?.isClosed == true || owner !== keyApp || owner?.layout.showLeftPanel != true
          || owner?.showsUpdateCard == true || owner?.crashNote != nil {
        endCompact(.withdrawn)
      }
    }
    let busy = busyNow()
    // A mastered card playing its ✓ and its way home has nothing of the engine's behind it any more (the hint is
    // retired), so no withdrawal would come: a quiet moment beginning drops its model here, and the card UI takes the
    // card down at once instead of leaving it over a modal or over another app.
    if let card, card.mastered, !busy.isDisjoint(with: HintEngine.withdrawing) {
      cardGoneWork?.cancel()
      self.card = nil
    }
    let sidebarVisible = keyApp?.layout.sidebarVisible
    let sidebarChanged = sidebarVisible != lastSidebarVisible
    if busy != lastBusy {
      lastBusy = busy
      if hasStake { send(.contextChanged) }
    }
    if sidebarChanged {
      lastSidebarVisible = sidebarVisible
      sidebarRevealWork?.cancel()
      sidebarRevealWork = nil
      if sidebarVisible == true, hasStake {
        // Wait for the sidebar slide animation (`fastSnap`) to bring its anchors inside window bounds.
        sidebarRevealWork = scheduler.schedule(after: .milliseconds(350)) { [weak self] in
          guard let self, self.hasStake else { return }
          self.sidebarRevealWork = nil
          self.send(.contextChanged)
        }
      }
    }
    watchQuietIfNeeded()
  }

  /// A main window closed: withdraw any sidebar footer strip owned by it so it never stays stranded.
  func windowClosed(_ app: AppState) {
    if compact?.app === app {
      endCompact(.withdrawn)
    } else if footerCard?.windowNumber == app.window?.windowNumber {
      footerCard = nil
    }
  }

  /// The page in front in a window (read under the quiet watch, so its change is heard).
  private func pageInFront(ofWindow number: Int) -> BrowserTab? {
    services?.windows.open.first { $0.window?.windowNumber == number }?.currentWorkspace?.primaryTab
  }

  /// The Folder card points at a specific row ("this page"): if the page or workspace moved on, withdraw as
  /// nobody's choice rather than pointing at the wrong page.
  private func checkPinCard() {
    guard let card, !card.mastered, card.hint == .folder else { return }
    let ws = services?.windows.open.first { $0.window?.windowNumber == card.windowNumber }?.currentWorkspace
    let stillValid = ws?.id == folderCardWorkspace
      && ws?.tabs.contains(where: { $0.id == folderCardPage && !$0.pinned && $0.folderID == nil }) == true
    if !stillValid { cardEnded(token: card.token, .withdrawn, visibleFor: 0) }
  }

  // MARK: Effects out

  private func perform(_ effects: [HintEffect]) {
    for effect in effects {
      switch effect {
      case .present(let presentation): present(presentation)
      case .withdraw(let token, let mastered): withdraw(token, mastered: mastered)
      case .tour(.show(let step, let cohort, let resumed)): beginStep(step, cohort: cohort, resumed: resumed)
      case .tour(.end): endTour()
      case .wake(let after): arm(.wake, after: after)
      case .save: saveSoon()
      }
    }
  }

  // MARK: Saving

  /// Two seconds after the last change worth writing (and at quit, and when Dew stops being the app in front).
  private func saveSoon() {
    unsaved = true
    saveWork?.cancel()
    saveWork = scheduler.schedule(after: .seconds(2)) { [weak self] in self?.flush() }
  }

  func flush() {
    guard isEnabled else { return }
    saveWork?.cancel()
    saveWork = nil
    unsaved = false
    store.save(engine.ledger)
  }

  // MARK: Showing a hint

  /// A hint's words with its keys as they are now (the mode, the layout, the person's own keys, none a page keeps under
  /// "Always the website": `ShortcutStore.isOffOverPages`). Nil: its command has
  /// no key and the hint has nothing to say without one.
  func words(_ copy: HintCopy, command: CommandID?, hint: HintID? = nil, app: AppState? = nil) -> (title: String, text: String, keys: [String])? {
    let targetApp = app ?? keyApp
    if let hint, hint == .askDew || hint == .tourSkipped {
      let keys = command.flatMap { env?.shortcuts.keycaps(for: shownCommand($0)) } ?? []
      let avail = askDewAvailability(in: targetApp)
      guard let resolved = HintCatalog.dewAgentTipCopy(for: hint, availability: avail, hasKey: !keys.isEmpty) else { return nil }
      return (resolved.title, resolved.body, resolved.usesKey ? keys : [])
    }
    if hint == .workspace {
      let row = targetApp.map(rowIsOn) ?? true
      return (copy.title, HintCatalog.workspaceTipBody(row: row, recent: targetApp?.recentWorkspace != nil), [])
    }
    // Mark pages done with ✓ hidden from page rows: the row's menu, not a ✓ that isn't there.
    var copy = copy
    if hint == .markDone, let targetApp, !PageRowLayout(targetApp.preferences.buttonLayout).shows(.pageDone) {
      copy = HintCatalog.markDoneWithoutButton
    }
    let keys = !copy.staticKeys.isEmpty ? copy.staticKeys : (command.flatMap { env?.shortcuts.keycaps(for: shownCommand($0)) } ?? [])
    var title = copy.title
    guard var text = copy.text(hasKey: !keys.isEmpty) else { return nil }
    // Give common per-command shortcut nudges concrete press-release copy instead of a generic template.
    if title.contains("{command}") || text.contains("{command}") || text.contains("{commandLower}") {
      if let command, let specific = Self.commandBenefit(command) {
        title = specific.title
        text = specific.body
      } else {
        let bare = command.flatMap { commandTitle($0) } ?? "This action"
        let lower: String = {
          guard let first = bare.first else { return bare }
          if bare.dropFirst().first?.isUppercase == true { return bare }
          return first.lowercased() + bare.dropFirst()
        }()
        title = title.replacingOccurrences(of: "{command}", with: bare)
        text = text.replacingOccurrences(of: "{command}", with: bare)
          .replacingOccurrences(of: "{commandLower}", with: lower)
      }
    }
    return (title, text, text.contains("{keys}") ? keys : [])
  }

  /// Outcome-focused copy for high-frequency commands surfaced by `.shortcut` and `.dewWay`.
  private static func commandBenefit(_ id: CommandID) -> (title: String, body: String)? {
    switch id {
    case .toggleExtensionsManager:
      ("Extensions in one press", "Turn extensions on or off and reach their controls without a menu. Press {keys}.")
    case .copyLinkMainPage:
      ("Copy a page’s link fast", "Copy this page’s link to paste anywhere, no address bar needed. Press {keys}.")
    case .reloadPage:
      ("Reload in one press", "Refresh the current page right from your keyboard. Press {keys}.")
    case .reopenClosedPage:
      ("Bring back a closed page", "Reopen the last page you closed without digging through History. Press {keys}.")
    case .findText:
      ("Find words on a page", "Jump straight to any text on this page from your keyboard. Press {keys}.")
    default:
      nil
    }
  }

  /// Human-readable command name for `{command}` in per-command shortcut nudges.
  private func commandTitle(_ id: CommandID) -> String? {
    guard let env, let title = env.registry[id]?.row?(env)?.title, !title.isEmpty else { return nil }
    return title
  }

  /// SF Symbol icon for per-command shortcut nudges, normalized to outline style so toast icons stay visually consistent.
  private func commandIcon(_ id: CommandID) -> String? {
    guard let env, case .symbol(let name) = env.registry[id]?.row?(env)?.icon, !name.isEmpty else { return nil }
    return name.hasSuffix(".fill") ? String(name.dropLast(5)) : name
  }

  private func present(_ presentation: HintPresentation) {
    let token = presentation.token
    guard let definition = HintCatalog.definition(presentation.hint, in: engine.catalog),
          let app = keyApp, let window = app.window, !app.isClosed else {
      return send(.notPresented(token: token))
    }
    // Revalidate mode for Dew-way shortcut nudges (a queued Modern chance must not show after switching to Classic).
    if presentation.hint == .dewWay, env?.shortcuts.mappingMode != .modern {
      return send(.notPresented(token: token))
    }
    // Pop-out: verify a visible foreground pane (active favorite or primary tab, or visible side tab) is still playing
    // audible video and not fullscreen, and match its pane's shortcut.
    var effectiveCommand = presentation.command ?? definition.command
    if presentation.hint == .popOut {
      guard app.htmlFullscreenWindows.isEmpty else { return send(.notPresented(token: token)) }
      let primary = app.library.activeFavorite ?? app.currentWorkspace?.primaryTab
      let secondary = app.splitScreenShowsSideTab ? app.currentWorkspace?.secondaryTab : nil
      let isPlaying: (BrowserTab?) -> Bool = { tab in
        guard let live = tab?.liveState else { return false }
        return live.hasVideo && live.isPlayingAudio && live.miniWindowID == nil && !live.isFullscreen && !live.inFullscreenWindow
      }
      let sidePreferred = services?.actions.hints.lastVideoStartedInSide == true
      if isPlaying(secondary) && (sidePreferred || !isPlaying(primary)) {
        effectiveCommand = .toggleSidePagePopOut
      } else if !isPlaying(primary) && !isPlaying(secondary) {
        return send(.notPresented(token: token))
      }
    }
    // The Skip tour footer receipt only presents in the source window where the tour ended.
    if presentation.hint == .tourSkipped, let source = skipReceiptApp, app !== source {
      return send(.notPresented(token: token))
    }
    guard let wording = words(definition.copy, command: effectiveCommand, hint: presentation.hint, app: app) else {
      return send(.notPresented(token: token))
    }
    // The Folder hint must point at an actual qualifying loose page in a regular workspace.
    if presentation.hint == .folder {
      setRowTargets(for: app, window)
      guard let ws = app.currentWorkspace, !ws.isPrivate, !ws.isBuiltIn,
            let target = HintAnchors.targets[window.windowNumber]?[.folderTarget] else {
        return send(.notPresented(token: token))
      }
      folderCardPage = target
      folderCardWorkspace = ws.id
    }
    switch definition.style {
    case .compact:
      let rawIcon = (presentation.hint == .shortcut || presentation.hint == .dewWay)
        ? (effectiveCommand.flatMap { commandIcon($0) } ?? definition.copy.icon)
        : definition.copy.icon
      let icon = HintCatalog.sanitizedIcon(rawIcon, fallback: definition.copy.icon)
      presentCompact(token: token, hint: presentation.hint, icon: icon, title: wording.title, text: wording.text, keys: wording.keys, in: app)
    case .card:
      if presentation.hint == .markDone, let active = app.currentWorkspace?.primaryTab, !active.pinned {
        cardDoneRow = active.id
        setRowTargets(for: app, window)
      } else {
        cardDoneRow = nil
      }
      guard let model = cardModel(presentation.hint, command: effectiveCommand, token: token, window: window.windowNumber) else {
        cardDoneRow = nil
        return send(.notPresented(token: token))
      }
      cardGoneWork?.cancel()
      cardShownAt = nil
      card = model
      // No card UI answering (it isn't there, or its window went): as if it couldn't be placed.
      arm(.cardAnswer, after: 3)
    }
  }

  /// A catalog hint's card with its words and keys as they are now, for a main window. Nil: the hint has no control
  /// to sit beside, or nothing to say without a key its command hasn't got. (UI scenarios build theirs here too.)
  func cardModel(_ hint: HintID, command: CommandID? = nil, token: Int, window: Int) -> HintCardModel? {
    let targetApp = services?.windows.open.first { $0.window?.windowNumber == window } ?? keyApp
    guard let definition = HintCatalog.definition(hint, in: engine.catalog), let anchor = definition.anchor,
          let wording = words(definition.copy, command: command ?? definition.command, hint: hint, app: targetApp) else { return nil }
    return HintCardModel(token: token, hint: hint, icon: HintCatalog.sanitizedIcon(definition.copy.icon), title: wording.title,
                         body: HintText.withoutKeys(wording.text), bodyParts: HintText.parts(wording.text, keys: wording.keys),
                         keys: wording.keys, anchor: anchor, windowNumber: window, mastered: false)
  }

  // The card UI (`HintPresenter`) reports back. It shows the card and says what the person did with it; the times are
  // kept here, on the one clock (`now`), so a test moves them with `advance`.

  /// It's on screen. (VoiceOver hears it from the card UI, which knows the moment it shows.)
  func cardPresented(token: Int) {
    guard let card, card.token == token, !card.mastered else { return }
    disarm(.cardAnswer)
    // Once per card: a window that lost its content and got it back shows the same card again.
    guard cardShownAt == nil else { return }
    cardShownAt = now
    send(.presented(token: token))
  }

  /// Couldn't place it (its control is gone).
  func cardNotPresented(token: Int) {
    guard card?.token == token else { return }
    disarm(.cardAnswer)
    card = nil
    cardShownAt = nil
    send(.notPresented(token: token))
  }

  /// "Got it!", "Later", or its control went away under it. A card never times out: it stays until one of those.
  func cardEnded(token: Int, _ ending: HintEnding, visibleFor: TimeInterval) {
    guard let card, card.token == token, !card.mastered else { return }
    disarm(.cardAnswer)
    // By this clock when the card was seen on it (the card UI's own count is the wall clock's).
    let seen = cardShownAt.map { now.timeIntervalSince($0) } ?? visibleFor
    self.card = nil
    cardShownAt = nil
    lastCardEnding = (token, ending)
    send(.ended(token: token, ending, visibleFor: seen))
  }

  private func cardNeverAnswered() {
    guard let card, cardShownAt == nil else { return }
    self.card = nil
    send(.notPresented(token: card.token))
  }

  private func withdraw(_ token: Int, mastered: Bool) {
    if let compact, compact.token == token {
      self.compact = nil
      self.footerCard = nil
    }
    guard card?.token == token else { return }
    disarm(.cardAnswer)
    let onScreen = cardShownAt != nil
    cardShownAt = nil
    // The person just did what it teaches: a card on screen plays its way home (its ✓, then back into its control).
    guard mastered, onScreen else {
      card = nil
      return
    }
    card?.mastered = true
    dropMasteredCard(token)
  }

  /// The card UI plays a mastered card's exit by itself and reports nothing: the model goes once that's over.
  private func dropMasteredCard(_ token: Int) {
    cardGoneWork?.cancel()
    cardGoneWork = scheduler.schedule(after: .milliseconds(1500)) { [weak self] in
      guard let self, self.card?.token == token else { return }
      self.card = nil
    }
  }

  /// The toast after "Turn off tips" on a tip.
  static let tipsOffToastID = "tips.off"

  /// "Turn off tips" on a tip (its right-click, or VoiceOver's action on it): Tips go off as Settings › General's
  /// "Tips and shortcut hints" and the Disable tips command turn them off (`enableNudges`), so the tip goes at once and
  /// counts for nothing, and a toast says where they come back on, with Undo.
  func turnOffTips(in app: AppState? = nil) {
    guard let app = app ?? keyApp else { return }
    app.setBoolPreference(.enableNudges, false)
    app.toasts.post(Toast(id: Self.tipsOffToastID, title: "Tips are off", text: "Turn them back on in Settings › General.",
                          icon: "lightbulb.slash", showsDismissButton: true,
                          action: Toast.Action(title: "Undo", plain: true) { [weak app] in
                            app?.setBoolPreference(.enableNudges, true)
                            app?.toasts.dismiss(id: Self.tipsOffToastID)
                          }))
  }

  /// "Hide tip" (a command, so the keyboard can reach a hint that never takes the keyboard): as its "Got it!".
  func hideTip() {
    if compact != nil {
      endCompact(.gotIt)
    } else if let card, !card.mastered {
      cardEnded(token: card.token, .gotIt, visibleFor: cardShownAt.map { now.timeIntervalSince($0) } ?? 0)
    }
  }

  /// Tests and `dew hints fire`: the hint on screen ends this way, as its buttons or its moment passing would end it.
  func endVisible(_ ending: HintEnding) {
    if compact != nil {
      endCompact(ending)
    } else if let card {
      cardEnded(token: card.token, ending, visibleFor: cardShownAt.map { now.timeIntervalSince($0) } ?? 0)
    }
  }

  /// A hint is on screen (not the tour's card: "End walkthrough" is its command).
  var isShowingTip: Bool { compact != nil || card != nil }

  // MARK: Compact hints: sidebar footer strip in the key main window

  private func footerCardModel(token: Int, hint: HintID, icon: String, title: String, text: String, keys: [String],
                               windowNumber: Int) -> HintCardModel {
    HintCardModel(token: token, hint: hint, icon: icon, title: title, body: HintText.withoutKeys(text),
                  bodyParts: HintText.parts(text, keys: keys), keys: keys, anchor: .newPageButton,
                  windowNumber: windowNumber, mastered: false)
  }

  /// UI scenarios only: a compact hint's sidebar footer strip with the catalog's words, with no chance, pacing or ledger behind it.
  /// Pass `nil` to clear the scenario strip.
  func showForScenario(compact hint: HintID?, in app: AppState) {
    guard HintChecks.enabled else { return }
    guard let hint else {
      if compact == nil { footerCard = nil }
      return
    }
    guard let definition = HintCatalog.definition(hint, in: engine.catalog), let window = app.window else { return }
    let command: CommandID? = definition.command ?? (hint == .shortcut ? .toggleExtensionsManager : hint == .dewWay ? .copyLinkMainPage : nil)
    guard let wording = words(definition.copy, command: command, hint: hint, app: app) else { return }
    let rawIcon = (hint == .shortcut || hint == .dewWay)
      ? (command.flatMap { commandIcon($0) } ?? definition.copy.icon)
      : definition.copy.icon
    let icon = HintCatalog.sanitizedIcon(rawIcon, fallback: definition.copy.icon)
    footerCard = footerCardModel(token: -2, hint: hint, icon: icon, title: wording.title, text: wording.text,
                                 keys: wording.keys, windowNumber: window.windowNumber)
  }

  /// The command whose keys a card or tip shows for `id`: its own, except where the person's shortcuts have a key they
  /// know better for the same thing. In Classic, Lazy Search is ⌘T (New Page opens it), not
  /// Space; and wherever Space and / are kept by pages (Modern with "Always the
  /// website" picked by hand: `ShortcutStore.isOffOverPages`).
  private func shownCommand(_ id: CommandID) -> CommandID {
    guard let shortcuts = env?.shortcuts else { return id }
    if id == .lazySearch, shortcuts.mappingMode == .classic || shortcuts.keycaps(for: .lazySearch).isEmpty,
       !shortcuts.keycaps(for: .newPage).isEmpty { return .newPage }
    return id
  }

  private func presentCompact(token: Int, hint: HintID, icon: String, title: String, text: String, keys: [String], in app: AppState) {
    // Only in a main window whose sidebar is open and free of higher-priority footer cards (crash note or update card).
    guard !(NSApp.keyWindow is MiniWindow), let window = app.window, app.layout.showLeftPanel,
          app.crashNote == nil, !app.showsUpdateCard else {
      return send(.notPresented(token: token))
    }
    compact = Compact(token: token, hint: hint, app: app, shownAt: now)
    footerCard = footerCardModel(token: token, hint: hint, icon: icon, title: title, text: text, keys: keys, windowNumber: window.windowNumber)
    // Rebuild the quiet watch so `compact.app`'s update/crash/sidebar/close fields are tracked immediately.
    watchQuiet()
    announce(title, HintText.spoken(HintText.parts(text, keys: keys)))
    // It never times out: it stays until "Got it!", the thing done, Turn off tips, or its moment passing.
    send(.presented(token: token))
  }

  /// The footer strip's ✓ button clicked: "Got it!".
  func footerCardDismissed(_ token: Int) {
    if compact == nil, footerCard?.token == token {
      footerCard = nil
      return
    }
    compactDismissed(token)
  }

  /// Its ✓ button: "Got it!".
  private func compactDismissed(_ token: Int) {
    guard let compact, compact.token == token else { return }
    self.compact = nil
    self.footerCard = nil
    send(.ended(token: token, .gotIt, visibleFor: now.timeIntervalSince(compact.shownAt)))
  }

  private func endCompact(_ ending: HintEnding) {
    guard let compact else { return }
    self.compact = nil
    self.footerCard = nil
    send(.ended(token: compact.token, ending, visibleFor: now.timeIntervalSince(compact.shownAt)))
  }

  // MARK: Contextual tips (beside Lazy Search rows & inside Mini Windows)

  /// Site Search or Ask Hindsight card shown right beside the matching Lazy Search row.
  func lazySearchSideTip(for model: LazySearchModel) -> HintCardModel? {
    _ = contextualRevision
    guard isEnabled, !stopped, services?.preferences.enableNudges == true, services?.preferences.reduceHints == false, !isTourRunning else { return nil }
    // One tip at a time: not while a card or the footer strip is up (both gone, it shows; they're observed).
    guard card == nil, footerCard == nil else { return nil }
    if model.siteSearchTip != nil, !engine.isRetired(.siteSearch) {
      return contextualModel(.siteSearch)
    }
    if model.flatOptions.contains(where: \.fromHindsight), !engine.isRetired(.hindsight) {
      return contextualModel(.hindsight)
    }
    return nil
  }

  /// Site Search's side tip while it may still show (tips on, the tip not done or dismissed), whatever's typed: what a
  /// Lazy Search draws ahead as it opens (`LazySearchSideTips`). Nil: it won't show.
  func siteSearchTipToCome() -> HintCardModel? {
    guard isEnabled, !stopped, services?.preferences.enableNudges == true, services?.preferences.reduceHints == false,
          !engine.isRetired(.siteSearch) else { return nil }
    return contextualModel(.siteSearch)
  }

  /// Start timestamp of the current Tips session (advances after 30 min of inactivity).
  var currentSessionID: Date? { engine.ledger.sessionStartedAt }

  /// Search from anywhere (⌥⌘N) strip shown once per session on a 2nd+ external Mini Window.
  func miniWindowSearchTip() -> HintCardModel? {
    _ = contextualRevision
    guard isEnabled, !stopped, services?.preferences.enableNudges == true, services?.preferences.reduceHints == false, !isTourRunning,
          env?.shortcuts.searchFromAnyAppShortcut != nil, !engine.isRetired(.lazyAnywhere) else { return nil }
    return contextualModel(.lazyAnywhere)
  }

  /// Retires a contextual tip (Site Search, Hindsight, or Mini Window Search from anywhere) directly in the persisted ledger.
  func retireContextualTip(_ id: HintID, mastered: Bool) {
    guard isEnabled, !stopped else { return }
    perform(engine.retireDirect(id, why: mastered ? .mastered : .gotIt, now: now))
    contextualRevision &+= 1
    if id == .lazyAnywhere { services?.miniWindows.clearSearchTip() }
  }

  private func contextualModel(_ id: HintID) -> HintCardModel? {
    guard let definition = HintCatalog.definition(id, in: engine.catalog),
          let wording = words(definition.copy, command: definition.command) else { return nil }
    return HintCardModel(token: -1, hint: id, icon: definition.copy.icon, title: wording.title,
                         body: HintText.withoutKeys(wording.text), bodyParts: HintText.parts(wording.text, keys: wording.keys),
                         keys: wording.keys, anchor: definition.anchor ?? .newPageButton, windowNumber: 0, mastered: false)
  }

  /// VoiceOver reads a compact hint once when it shows: its title, then its words with the keys spelled out. (A card
  /// and the tour's card are announced by the card UI when they come on screen.)
  private func announce(_ title: String, _ body: String) {
    guard NSWorkspace.shared.isVoiceOverEnabled, let window = keyApp?.window else { return }
    NSAccessibility.post(element: window, notification: .announcementRequested,
                         userInfo: [.announcement: "\(title). \(body)", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
  }

  // MARK: Settings and commands

  /// What setup offers on the last card (`SetupAgentsStep.finaleOffer`), kept only for the tour that follows it.
  private var setupOffer: TourOffer?
  private var countedOffer = false

  /// Setup finished (`OnboardingSystem.finish`). `tour`: a new account's first time (a returning account gets none),
  /// and only with Tips on.
  /// `dewAgentSetup`: the welcome card's Set Up with Dew tick was kept: onboarding starts the setup out of sight
  /// (`AppExtras.hints`' `backgroundSetup`), and the tour's `dewAgentSetup` step shows its plan.
  /// `pause`: its first step (the sidebar sliding out, its card) waits this long, the grown window seen standing still
  /// first (`OnboardingSystem.tourPause`); the tour is under way meanwhile.
  /// `offer`: what the last card offers once setup ends; only the tour that follows setup keeps it.
  /// Returns whether the tour runs.
  @discardableResult
  func setupFinished(cohort: TourCohort, tour: Bool, dewAgentSetup: Bool = false, offer: TourOffer? = nil,
                     after pause: Duration = .zero) -> Bool {
    guard isEnabled, services != nil else { return false }
    let tours = toursAfterSetup(tour)
    setupOffer = tours && !dewAgentSetup ? offer : nil
    countedOffer = false
    if tours { defaults.set(dewAgentSetup, forKey: Self.dewAgentSetupKey) }
    if tours, pause > .zero {
      tourPreparesAt = ProcessInfo.processInfo.systemUptime + Double(pause.components.seconds)
        + Double(pause.components.attoseconds) / 1e18
      tourPauseOver?.cancel()
      tourPauseOver = scheduler.schedule(after: pause) { [weak self] in
        self?.tourPauseOver = nil
        self?.lookForTour()
      }
    }
    send(.setupFinished(cohort: cohort, tour: tours))
    return tours
  }

  /// Whether Set Up ending with `tour` asked starts the tour (`setupFinished`): Tips working and on.
  func toursAfterSetup(_ tour: Bool) -> Bool { isEnabled && tour && services?.preferences.enableNudges == true }

  /// Help › Restart walkthrough, and the Restart walkthrough command: the tour again, whatever Tips are set to.
  func restartTour(cohort: TourCohort? = nil) {
    guard isEnabled else { return }
    tourAskedFor = true
    setupOffer = nil
    // A restart is never the welcome card's tour: a tick still stored (kept by a build before it went with its tour)
    // doesn't ask Set Up with Dew.
    defaults.removeObject(forKey: Self.dewAgentSetupKey)
    send(.tourRestart(cohort: cohort ?? engine.ledger.tour.cohort ?? .fresh))
  }

  /// Settings › Reset tips (`AppState.performBackendAction(.resetNudges)`, which says so with its toast): what was
  /// learned and shown starts over; the pacing stays, so nothing pops up at once.
  /// A ledger that can't be read kept Tips off: the person asking is what replaces it (never a newer Dew's file, never
  /// in an automated run), and Tips run from here on.
  func reset() {
    if !isEnabled {
      guard !Self.offForAutomation, let ledger = store.replaceUnreadable() else { return }
      engine = HintEngine(ledger: ledger)
      tokenEpoch = Self.newTokenEpoch()
      isEnabled = true
      offReason = nil
      stopped = false
      wire()
      observe()
      launched(ordinary: false)
    } else {
      send(.reset)
    }
    contextualRevision &+= 1
  }

  // MARK: - Dew's other teaching surfaces

  /// Another teaching surface of Dew's (Hindsight's one-time offer) may show now: no tour, no hint up or about to be,
  /// and none of the quiet moments (typing, a modal, a private page, a video, Dew not in front…). Whether Tips are on
  /// is its owner's to ask. With Tips not running this launch there is nothing to arbitrate.
  func mayShowOtherTeaching() -> Bool {
    guard isEnabled, !stopped else { return true }
    return !isTeaching && busyNow().isEmpty
  }

  /// The tour is running, or a tip is up or about to be. For a surface that picks its own calm moment (a site's
  /// suggestion toast, `SiteSuggestionToaster`): it only needs to know not to come over Tips.
  var isTeaching: Bool {
    guard isEnabled, !stopped else { return false }
    return engine.ledger.tour.isActive || card != nil || compact != nil || engine.visible != nil || engine.waitingHint != nil
  }

  /// It showed: it counts against the day and the gap, as a hint does.
  func otherTeachingShown() {
    guard isEnabled, !stopped else { return }
    send(.outsideTeaching)
  }

  // MARK: - The tour

  var isTourRunning: Bool { engine.ledger.tour.isActive }

  /// The sidebar's own nudges (the recovery code's and turning on encryption's) wait for the tour: they show once it's
  /// over, finished or skipped (or given up by the two-launch rule). A profile whose Set Up ended without a tour, or that
  /// is older than Tips, never has one running, so nothing waits. Neither does a tour that Tips being off silenced: it
  /// shows nothing, so it holds nothing back. Observed: the nudge shows the moment the tour ends.
  var holdsSidebarNudges: Bool { tourRuns && !tourSilenced }

  /// Whether the Workspaces step is in Beat 2 (opened row, or column mode) rather than Beat 1 (closed header).
  /// Includes `.opening` so Beat 1's card holds quietly with `waiting = true` until `.open` lands, while a canceled
  /// opening or later close (`.closing` / `.hidden`) cleanly restores Beat 1.
  private func workspaceRowShowsOpen(_ app: AppState?) -> Bool {
    guard let app, rowIsOn(app), let row = app.workspaceRow else { return true }
    return row.phase == .open || row.phase == .opening
  }

  /// The Workspaces step's card names ⋯ in `window`: shows without the pointer, lit (Beat 1 header beat in row mode,
  /// or column mode where there is no drop-down header beat).
  func tourShowsWorkspaceMenu(inWindow window: Int?) -> Bool {
    guard let card = tourCard, card.step == .workspaceRow || card.step == .workspaces, !card.hidden, !(tour?.hopped ?? false) else { return false }
    guard card.windowNumber == window else { return false }
    if card.step == .workspaces, let app = services?.windows.open.first(where: { $0.window?.windowNumber == window }), rowIsOn(app) {
      return !workspaceRowShowsOpen(app)
    }
    return true
  }

  /// Visual cue on the closed workspace title in `window` during the Workspaces step:
  /// - Beat 1 (header closed): keeps the hover highlight and downward chevron up so the circled header matches its real
  ///   hover state; clicking "Show me" plays a brief click-press dip and opens the row.
  func tourWorkspaceTitleCue(inWindow window: Int?) -> WorkspaceTitleCue? {
    guard let window else { return nil }
    if let active = tourWorkspaceTitleCue, active.windowNumber == window { return active.cue }
    guard let card = tourCard, card.step == .workspaces,
          !card.hidden, !(tour?.hopped ?? false), card.windowNumber == window else { return nil }
    guard let app = services?.windows.open.first(where: { $0.window?.windowNumber == window }), rowIsOn(app) else { return nil }
    return workspaceRowShowsOpen(app) ? nil : .hoverChevron
  }

  /// "Skip tour" on the card, and the End walkthrough command. With Set Up with Dew's tick kept, its one card first,
  /// then the tour ends: they asked for it on the welcome card, and skipping a tour isn't
  /// saying no to that. Not in a build without Dew Agent, nor from the step itself or the last card.
  func tourSkip() {
    cancelSearchDemo()
    if let run = tour, dewAgentSetupWanted, dewAgentAvailable, ![.dewAgentSetup, .finale].contains(run.step),
       run.leftOut?.contains(.dewAgentSetup) != true {
      tourSkipsToSetup = true
      clearPracticeToast(always: true)
      sweepPracticePages(clearHome: false)
      return send(.tourSkipTo(.dewAgentSetup))
    }
    skipReceiptApp = tour?.app ?? keyApp
    send(.tourSkip)
  }

  private func canOpenOffer(in app: AppState?) -> Bool {
    guard let app, !app.isClosed, let setupOffer, backgroundSetup == nil else { return false }
    return setupOffer.canOpen(app)
  }

  /// The last card's offer button: ends the tour, then opens what setup offered.
  func tourOpenOffer() {
    guard tourCard?.offerButton != nil, tourCard?.hidden == false, let offer = setupOffer,
          let app = tour?.app, canOpenOffer(in: app) else { return }
    tourFinish()
    // Ending the tour drops `setupOffer`; recheck the window and the page with the offer kept above. Closing practice
    // pages can change the active page and its privacy settings.
    guard !app.isClosed, backgroundSetup == nil, offer.canOpen(app) else { return }
    offer.open(app)
  }

  /// The last card's "Start browsing" (and Return or Esc while it's up).
  func tourFinish() {
    cancelSearchDemo()
    closeTourDewAgent()
    send(.tourFinish)
  }

  /// Called by Dew Agent's chat when the person themselves opens the Dew Agent panel from closed.
  func userOpenedDewAgent(in app: AppState) {
    guard let run = tour, run.step == .askDew, run.prepared, run.result == nil, !tourSilenced,
          run.app === app, !tourOpenedDewAgent, !run.dewAgentWasOpenAtPrepare else { return }
    send(.tourStepDone(.askDew, performed: true))
  }

  private func cancelSearchDemo() {
    tourRunSerial &+= 1
    searchDemoTask?.cancel()
    searchDemoTask = nil
    cancelWorkspaceOpenDemo()
  }

  private func cancelWorkspaceOpenDemo() {
    workspaceOpenTask?.cancel()
    workspaceOpenTask = nil
    if tourWorkspaceTitleCue != nil { tourWorkspaceTitleCue = nil }
  }

  /// Plays a brief click-press beat on the already-highlighted closed workspace header and opens the workspace row
  /// (invoked by Beat 1's "Show me"; skips straight to `pinOpen()` under Reduce Motion or non-animated runs).
  private func openWorkspaceRowForTour(in app: AppState) {
    guard workspaceOpenTask == nil else { return }
    guard rowIsOn(app), let row = app.workspaceRow, row.phase == .hidden || row.phase == .closing else { return }
    guard AnimationPolicy.app.enabled, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
          let windowNumber = app.window?.windowNumber else {
      row.pinOpen()
      return
    }
    let serial = tourRunSerial
    tourWorkspaceTitleCue = TourWorkspaceTitleCue(windowNumber: windowNumber, cue: .clickPress)
    workspaceOpenTask = Task { @MainActor [weak self] in
      let stillReady: @MainActor () -> Bool = { [weak self] in
        guard let self, !Task.isCancelled, !self.tourSilenced, let services = self.services else { return false }
        return self.tourRunSerial == serial && self.tour?.step == .workspaces && self.tour?.hopped != true
          && self.tour?.result == nil && self.tour?.app === app && app === self.keyApp && !app.isClosed
          && self.rowIsOn(app) && (row.phase == .hidden || row.phase == .closing)
          && (self.ignoresInactive || (NSApp.isActive && app.isKeyWindow))
          && !services.requiresSignIn && services.onboarding == nil
          && !app.isAnyModalShowing && !app.showsThemePicker
          && services.commandSystem?.env.modals.modal == nil
          && !(app.window.map(self.hasSheet) ?? true)
      }
      try? await Task.sleep(for: .milliseconds(Int((Motion.duration(0.14) * 1000).rounded())))
      guard let self, stillReady() else {
        self?.tourWorkspaceTitleCue = nil
        self?.workspaceOpenTask = nil
        return
      }
      self.tourWorkspaceTitleCue = nil
      self.workspaceOpenTask = nil
      row.pinOpen()
    }
  }

  /// When Set Up with Dew's step opened Dew Agent (uptime): the field's focus is given up for a moment after.
  @ObservationIgnored private var setupOpenedAt: TimeInterval?
  /// Set Up with Dew was started from the tour: its chat is the person's work now, and stays open at the end.
  @ObservationIgnored private var tourStartedSetup = false
  /// Onboarding's setup wasn't done at its step, and the person chose to see it later: the last card says where it is.
  @ObservationIgnored private var setupShownLater = false

  /// Onboarding's setup, run out of sight while this launch's tour goes on (`AppExtras.hints`' `backgroundSetup`).
  /// Nil when none ran this launch (a quit loses it): the Sort with Dew step asks for one instead.
  private var backgroundSetup: TourBackgroundSetup? { services.flatMap { AppExtras.hints?.backgroundSetup($0) } }

  /// How the Sort with Dew card shows onboarding's setup (nil: none ran, and the card asks for one). Answered with Apply,
  /// it's the plan's card that says so. Its plan ready while Dew Agent's panel shows another chat (New chat, the list, the
  /// panel closed): the card brings it back (`tourSetupShowPlan`).
  private var tourSetupCard: TourSetupCard? {
    guard let setup = backgroundSetup else { return nil }
    switch setup.phase {
    case .working: return .working
    // Saying what to change, in its chat: the card is aside (`updateTourCard`). Gone from Dew Agent (New chat, the list, the
    // panel closed): the card brings the chat back.
    case .editing: return setupChatShown(tour?.app) ? .working : .editingElsewhere
    case .ready, .done: return setupChatShown(tour?.app) ? .ready : .readyElsewhere
    case .couldNot(let why): return .couldNot(why)
    }
  }

  /// Dew Agent's panel in `app` shows onboarding's setup chat.
  private func setupChatShown(_ app: AppState?) -> Bool {
    guard let app, Self.showsDewAgent(app), let id = backgroundSetup?.chatID,
          let shown = AppExtras.hints?.panelThread(in: app) else { return false }
    return shown == id
  }
  /// The tour opened Dew Agent's panel itself (Ask Dew's Show me, Set Up with Dew's step); opened by the person's own
  /// key or button, it's theirs and stays.
  @ObservationIgnored private var tourOpenedDewAgent = false

  /// At "Start browsing": Dew Agent's panel, opened in the tour's window by its Dew Agent steps, closes (else half the window
  /// stays the tour's Dew Agent), unless the person picked "Set up my browser": that runs there, and stays.
  private func closeTourDewAgent() {
    defer { tourStartedSetup = false }
    guard tourOpenedDewAgent, !tourStartedSetup, let app = tour?.app ?? keyApp, !app.isClosed, Self.showsDewAgent(app) else { return }
    closeDewAgentPanel(in: app)
  }

  /// The tour's close of Dew Agent's panel in `app`: not in an animated transaction, as ⌘→ (`AppState.toggleSplitScreen`):
  /// the root's width animation moves the cards. In one, on macOS 26, the close was lost about 1 time in 4 at a
  /// half-second rhythm with Ask Dew in the side card.
  func closeDewAgentPanel(in app: AppState) {
    app.rightPanel.showing = false
    AppExtras.hints?.letGoOfAskField(in: app)
    app.refreshDisplayedTabs()
  }

  /// "Show me" on a step's card: does the step for the person, the way they would, and shows the result beat (`Next`)
  /// so a slow reader can see what happened. Never grants `practiced` credit so tips still back up watched skills.
  func tourShowMe() {
    guard let services, let tour, tour.prepared, tour.result == nil else { return }
    let actions = services.actions
    switch tour.step {
    case .lazySearch:
      guard let app = tour.app, let stage = currentStageWorkspace(for: app) else {
        return send(.tourStepDone(.lazySearch, performed: false))
      }
      guard let page = stage.tabs.first(where: { $0.isPlaygroundPractice && $0.title == TourScript.practicePage })
              ?? stage.tabs.first(where: \.isPlaygroundPractice) else {
        return send(.tourStepDone(.lazySearch, performed: false))
      }
      showLazySearch(finding: page)
    case .done:
      guard let app = tour.app, let stage = currentStageWorkspace(for: app) else {
        return send(.tourStepDone(.done, performed: false))
      }
      let practice = stage.primaryTabs.filter(\.isPlaygroundPractice)
      guard let page = practice.first(where: { $0.title == TourScript.practicePage })
              ?? practice.first(where: { $0 === stage.primaryTab })
              ?? practice.first else {
        return send(.tourStepDone(.done, performed: false))
      }
      // Detach genuine subpages before removing the practice parent, keeping the "Marked as done" toast.
      actions.removePracticeTabForShowMe(page)
      tour.app?.refreshDisplayedTabs(immediately: true)
      guard page.liveState.pendingDeletion else { return }
      notePracticeToast()
      stepDone(.done, said: result(of: .done), performed: false)
    case .sidebar:
      // Walks through Pinned pages → Pages → Side one section at a time in the person's own workspace.
      if HintLook.sidebarOneAtATime, tour.sidebarPart + 1 < TourStep.sidebarParts(pinned: PinnedSection.isEnabled) {
        self.tour?.sidebarPart += 1
        refreshTour()
      } else {
        clearTourSections()
        send(.tourStepDone(.sidebar, performed: true))
      }
    case .workspaceRow:
      guard let app = tour.app, app === keyApp, let row = app.workspaceRow, row.isOn else { return }
      row.pinOpen()
      refreshTour()
    case .split:
      guard let app = tour.app, let stage = currentStageWorkspace(for: app) else {
        return send(.tourStepDone(.split, performed: false))
      }
      let practice = stage.primaryTabs.filter(\.isPlaygroundPractice)
      guard let page = practice.first(where: { $0 === stage.primaryTab }) ?? practice.first else { return }
      actions.hints.automated { actions.toggleTabInSideView(page, userInitiated: true) }
      tour.app?.refreshDisplayedTabs(immediately: true)
      guard page.displayInSideView else { return }
      stepDone(.split, said: result(of: .split), performed: false)
    case .workspaces:
      // The first run teaches where the list lives. Only the full tour opened from Help practices a switch.
      if !tourAskedFor { return send(.tourStepDone(.workspaces, performed: false)) }
      guard let app = tour.app, app === keyApp else { return }
      // Beat 1 (row mode, switcher not yet open): ignore repeats mid-press/mid-drop so a double-tap cannot skip Beat 2,
      // and otherwise demonstrate clicking the highlighted workspace name to open the row.
      if rowIsOn(app), !tour.hopped {
        if workspaceOpenTask != nil || app.workspaceRow.phase == .opening { return }
        if app.workspaceRow.phase != .open {
          openWorkspaceRowForTour(in: app)
          return
        }
      }
      // Quick shown in another window: card button is "Next", advances without stealing another window or granting credit.
      if tour.quickInOtherWindow && !tour.hopped {
        return send(.tourStepDone(.workspaces, performed: false))
      }
      let stage = currentStageWorkspace(for: app)
      if !tour.hopped, app.currentWorkspace === stage || stage == nil {
        let quick = actions.ensureQuick()
        guard !services.library.isShownInOtherWindow(quick) else {
          return send(.tourStepDone(.workspaces, performed: false))
        }
        // Show me switches cleanly into Quick without opening Lazy Search, so the away card with "Hop back" stays visible.
        actions.hints.automated { actions.goToWorkspace(quick, userInitiated: false) }
        guard app.currentWorkspace === quick else { return }
        self.tour?.hopped = true
        self.tour?.hoppedByUser = false
        self.tour?.hopDemo = true
        if rowIsOn(app) { app.workspaceRow?.pinOpen() }
        refreshTour()
      } else {
        // "Hop back": returns directly to the starting workspace and advances with `performed: false`.
        actions.hints.automated {
          if let stage, !services.library.isShownInOtherWindow(stage), services.library.workspaces.contains(stage),
             stage.archivedTimestamp == nil {
            actions.goToWorkspace(stage, userInitiated: false)
          } else {
            actions.goToLastAccessedWorkspace()
          }
        }
        app.refreshDisplayedTabs(immediately: true)
        send(.tourStepDone(.workspaces, performed: false))
      }
    case .askDew:
      guard let app = tour.app, app === keyApp else { return }
      // AI off: its button is "Turn on AI". AI and Ask Dew come on, and the card asks again.
      guard askDewOn else { return turnOnAI() }
      if !Self.showsDewAgent(app) {
        tourOpenedDewAgent = true
        actions.hints.automated { AppExtras.hints?.showAskDew(in: app, list: false) }
      }
      stepDone(.askDew, said: result(of: .askDew), performed: false)
    case .dewAgentSetup:
      tourDewAgentSetupGoAhead()
    case .finale:
      tourFinish()
    }
  }

  /// Show me on Lazy Search: a New Page, as its button opens one (its own search), then "page two" typed and picked.
  /// Bound to the run serial, step, window, and exact Lazy Search modal it opened; checks cancellation and modal
  /// ownership after each suspension and before any edit, highlight, dismiss, or navigation.
  private func showLazySearch(finding page: BrowserTab) {
    guard let services, let app = tour?.app, let env = services.commandSystem?.env, env.modals.modal == nil else { return }
    cancelSearchDemo()
    let serial = tourRunSerial
    let actions = services.actions
    // (New Page reuses a blank one already open: only one it made is its to discard.)
    let blankBefore = Set((page.workspace?.tabs ?? []).filter(\.isFreshNewPage).map(\.id))
    let made = actions.hints.automated { app.actions.newPage(inSide: false, in: page.workspace) }
      .flatMap { blankBefore.contains($0.id) ? nil : $0 }
    // (A New Page that didn't bring its search: the New Page's own search, never a floating bar over it.)
    if !(env.modals.modal?.isLazySearch ?? false) { env.presentLazySearch(createLastTab: true) }
    let ownedModalID = env.modals.modalID
    searchDemoTask = Task { @MainActor [weak self] in
      let stillHere: @MainActor () -> Bool = { [weak self] in
        guard let self, !Task.isCancelled else { return false }
        return self.tourRunSerial == serial && self.tour?.step == .lazySearch && self.tour?.result == nil
          && self.tour?.app === app
      }
      let ownsModal: @MainActor () -> Bool = {
        env.modals.modal != nil && env.modals.modalID == ownedModalID
      }
      // (Stopped short: the New Page it opened goes too if still blank, as a click out takes it.)
      let dismissOwned: @MainActor () -> Void = { [weak made] in
        if ownsModal() { env.modals.dismiss() }
        if let made { actions.discardNewPage(made) }
      }
      let openPlainly: @MainActor () -> Void = { [weak self] in
        guard let self, stillHere() else { return }
        actions.hints.automated { actions.goToTab(page, userInitiated: false) }
        app.refreshDisplayedTabs(immediately: true)
        self.stepDone(.lazySearch, said: self.result(of: .lazySearch), performed: false)
      }
      try? await Task.sleep(for: Self.showMeBoxPause)
      guard let self, stillHere() else { return dismissOwned() }
      guard ownsModal(), let model = services.commandSystem?.currentLazySearchModel else {
        // Another modal replaced ours (or user dismissed it): never touch a replacement modal.
        if env.modals.modal == nil { openPlainly() }
        return
      }
      let words = TourScript.practicePage.lowercased()
      for count in 1...words.count {
        guard stillHere(), ownsModal(), services.commandSystem?.currentLazySearchModel === model else {
          if !stillHere() { dismissOwned() }
          return
        }
        if let editor = CommandBarFieldRegistry.field?.currentEditor() as? NSTextView,
           editor.string.lowercased().hasPrefix(String(words.prefix(count - 1))) {
          editor.insertText(String(words.dropFirst(count - 1).prefix(1)), replacementRange: editor.selectedRange())
        } else {
          model.searchText = String(words.prefix(count))
        }
        try? await Task.sleep(for: Self.showMeLetter)
        guard stillHere() else { return dismissOwned() }
        guard ownsModal(), services.commandSystem?.currentLazySearchModel === model else { return }
      }
      var row: Int?
      for _ in 0..<20 {
        guard stillHere(), ownsModal(), services.commandSystem?.currentLazySearchModel === model else {
          if !stillHere() { dismissOwned() }
          return
        }
        row = model.flatOptions.firstIndex {
          switch $0.action {
          case .tab(let id, _): id == page.id
          case .historyItem(_, let open, _): open == page.id
          default: false
          }
        }
        if row != nil { break }
        try? await Task.sleep(for: .milliseconds(50))
        guard stillHere() else { return dismissOwned() }
        guard ownsModal(), services.commandSystem?.currentLazySearchModel === model else { return }
      }
      guard let row else {
        dismissOwned()
        return openPlainly()
      }
      guard stillHere(), ownsModal(), services.commandSystem?.currentLazySearchModel === model else {
        if !stillHere() { dismissOwned() }
        return
      }
      model.highlightedIndex = row
      try? await Task.sleep(for: Self.showMeRowHold)
      guard stillHere() else { return dismissOwned() }
      guard ownsModal(), services.commandSystem?.currentLazySearchModel === model else { return }
      actions.hints.automated { model.choose(at: row) }
      app.refreshDisplayedTabs(immediately: true)
      if app.currentWorkspace?.primaryTab === page {
        self.stepDone(.lazySearch, said: self.result(of: .lazySearch), performed: false)
      } else {
        dismissOwned()
        openPlainly()
      }
    }
  }

  /// Show me's Lazy Search, paced to be watched: the box seen before typing, each letter, Page two's row held.
  static let showMeBoxPause: Duration = .milliseconds(600)
  static let showMeLetter: Duration = .milliseconds(110)
  static let showMeRowHold: Duration = .milliseconds(1200)

  /// Set Up with Dew's card, "Go ahead" (after a quit lost onboarding's setup): it starts as the command does, its card
  /// goes, and the finale comes once it's settled (applied, Not now, or left). With AI off the button is "Turn on AI":
  /// AI and Ask Dew come on, and the card asks again.
  func tourDewAgentSetupGoAhead() {
    guard var run = tour, run.step == .dewAgentSetup, run.prepared, !run.dewAgentSetupRunning,
          let app = run.app, app === keyApp else { return }
    // Onboarding's setup is this step's: only "Turn on AI" goes on from here.
    if backgroundSetup != nil {
      if !askDewOn { turnOnAI() }
      return
    }
    guard askDewOn else { return turnOnAI() }
    defaults.removeObject(forKey: Self.dewAgentSetupKey)
    guard let hints = AppExtras.hints, hints.hasChat(app.services) else { return dewAgentSetupAnswered() }
    run.dewAgentSetupRunning = true
    tourStartedSetup = true
    tour = run
    refreshTour()
    _ = hints.startSetup(in: app) { [weak self] in
      guard let self, self.tour?.step == .dewAgentSetup else { return }
      self.dewAgentSetupAnswered()
    }
  }

  /// Return and Esc finish the tour while its last card is up (`finaleKeys`), only when no input field has focus so a
  /// question typed into Dew Agent while the finale is up is sent cleanly instead of swallowed.
  private func watchFinaleKeys(_ on: Bool) {
    if on, finaleKeys == nil {
      finaleKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        nonisolated(unsafe) let e = event
        let taken = MainActor.assumeIsolated { () -> Bool in
          guard let self, self.tourCard?.step == .finale, self.tourCard?.hidden == false,
                let app = self.tour?.app, let window = app.window, e.window === window,
                e.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                [36, 76, 53].contains(e.keyCode),  // Return, Enter, Esc
                self.fieldHasKeyboard(app, window) == nil else { return false }
          self.tourFinish()
          return true
        }
        return taken ? nil : event
      }
    } else if !on, let monitor = finaleKeys {
      NSEvent.removeMonitor(monitor)
      finaleKeys = nil
    }
  }

  /// Return (and Enter) press Next while a step's result card is up in the window in front, as the last card's
  /// `finaleKeys` take them. Not while a field of Dew's or the page's has the
  /// keyboard (Dew Agent's input just opened, a form on the page): the key is theirs then.
  private func watchResultKeys(_ on: Bool) {
    if on, resultKeys == nil {
      resultKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        nonisolated(unsafe) let e = event
        let taken = MainActor.assumeIsolated { () -> Bool in
          guard let self, let card = self.tourCard, card.result != nil, !card.hidden,
                let app = self.tour?.app, let window = app.window, e.window === window,
                e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                [36, 76].contains(e.keyCode),  // Return, Enter
                self.fieldHasKeyboard(app, window) == nil else { return false }
          self.tourNext()
          return true
        }
        return taken ? nil : event
      }
    } else if !on, let monitor = resultKeys {
      NSEvent.removeMonitor(monitor)
      resultKeys = nil
    }
  }

  /// A Dew Agent step's "Turn on AI" (AI off): Settings opens at AI, where the person turns it on themselves. The card
  /// steps aside while Settings is up, and the step waits:
  /// back from Settings with AI on, its card goes on from there ("Show me"); still off, it asks again.
  private func turnOnAI() {
    guard let env = services?.commandSystem?.env else { return }
    env.modals.present(.accountPreferences(.dewAgent), keyboardShortcut: false)
    refreshTour()
  }

  /// The tour's Set Up with Dew step is up in this window and its setup hasn't started: Dew Agent's Set Up bubble shows for
  /// it, though the setup was used before on this Mac or the chat is in Help mode (the card has no other way on).
  func tourOffersDewAgentSetup(in app: AppState) -> Bool {
    // Read through the card first: it's observed and `tour` isn't, so the bubble comes and goes with the step.
    guard tourCard?.step == .dewAgentSetup, let run = tour, run.step == .dewAgentSetup, run.app === app, backgroundSetup == nil else { return false }
    return !run.dewAgentSetupRunning
  }

  /// Dew Agent's Set Up with Dew bubble, picked in the tour's window while its Set Up with
  /// Dew Agent step is up: that step's way on, as the card's Go ahead was. False otherwise: it starts as the command does.
  func tourDewAgentSetupPicked(in app: AppState) -> Bool {
    guard let run = tour, run.step == .dewAgentSetup, run.prepared, run.app === app, backgroundSetup == nil else { return false }
    tourDewAgentSetupGoAhead()
    return true
  }

  /// "Not now": on Set Up with Dew's card, on to the finale (it stays in Lazy Search and Help as the command). On Ask
  /// Dew Agent's card with AI off (a way on besides turning AI on or skipping the whole tour): AI stays off and the tour
  /// goes to its last card, past Set Up with Dew too, which needs AI.
  func tourDewAgentSetupNotNow() {
    switch tour?.step {
    case .dewAgentSetup:
      defaults.removeObject(forKey: Self.dewAgentSetupKey)
      // Onboarding's plan, waiting: set aside as its own Not now does (nothing moves).
      if backgroundSetup?.phase == .ready, let services { AppExtras.hints?.setBackgroundSetupAside(services) }
      dewAgentSetupAnswered()
    case .askDew where !askDewOn:
      defaults.removeObject(forKey: Self.dewAgentSetupKey)
      let out = (tour?.leftOut ?? []).union([.dewAgentSetup])
      tour?.leftOut = out
      send(.tourStepDone(.askDew, performed: false))
    default:
      break
    }
  }

  /// "Show it later" on Sort with Dew's card while onboarding's setup still works: on to the last card, which says it
  /// waits in Dew Agent; its chat stays in the panel, which stays open at the end (no pop-up when it's done).
  func tourSetupLater() {
    guard tour?.step == .dewAgentSetup, backgroundSetup?.phase.isOver == false else { return }
    defaults.removeObject(forKey: Self.dewAgentSetupKey)
    setupShownLater = true
    tourStartedSetup = true
    dewAgentSetupAnswered()
  }

  /// "Show plan" on Sort with Dew's card while Dew Agent's panel shows another chat: the setup's chat again, open.
  func tourSetupShowPlan() {
    guard let run = tour, run.step == .dewAgentSetup, let app = run.app, let hints = AppExtras.hints, hints.hasChat(app.services)
    else { return }
    services?.actions.hints.automated { _ = hints.showBackgroundSetup(open: true, in: app, services: app.services) }
    tourOpenedDewAgent = true
    refreshTour()
  }

  /// Next on Sort with Dew's card when onboarding's setup couldn't run: on, as Not now.
  func tourSetupNext() {
    guard tour?.step == .dewAgentSetup else { return }
    defaults.removeObject(forKey: Self.dewAgentSetupKey)
    dewAgentSetupAnswered()
  }

  /// Set Up with Dew's step is over (started and settled, Not now, or not to be asked): on to the last card; after
  /// "Skip tour" brought it (`tourSkip`), the tour ends there, as skipped (starting the skip receipt's 120s chance now).
  private func dewAgentSetupAnswered() {
    if tourSkipsToSetup {
      skipReceiptApp = tour?.app ?? keyApp
      send(.tourSkip)
    } else {
      send(.tourStepDone(.dewAgentSetup, performed: false))
    }
  }

  /// "Skip tour" brought Set Up with Dew's card: answering it ends the tour.
  @ObservationIgnored private var tourSkipsToSetup = false

  /// Dew Agent is in this build (its chat and the backend): the tour has its steps, with AI off too.
  private var dewAgentAvailable: Bool {
    guard let services else { return false }
    return AppExtras.hints?.hasChat(services) == true && services.backend != nil
  }

  private var askDewOn: Bool {
    guard let services, AppExtras.hints?.hasChat(services) == true, let backend = services.backend else { return false }
    return backend.ai.isOn(.chat)
  }

  /// Unified Ask Dew availability check (matching Dew Agent's chat's page/workspace privacy checks and panel
  /// open state) used across opening card, finale, `tourSkipped`, and `askDew`.
  func askDewAvailability(in app: AppState?) -> AskDewAvailability {
    guard dewAgentAvailable, let app else { return .unavailable }
    if app.currentWorkspace?.isPrivate == true || app.currentWorkspace?.isAgents == true { return .unavailable }
    if let tab = app.focusedTab ?? app.mainPaneTab, app.runtime.dewAgentIsOff(on: tab) { return .unavailable }
    guard askDewOn else { return .aiOff }
    return .ready(panelOpen: Self.showsDewAgent(app))
  }

  /// Dew Agent's chat is open in this window's right panel.
  private static func showsDewAgent(_ app: AppState) -> Bool {
    app.rightPanel.showing && app.rightPanel.sideViewType == .assistant
  }

  /// The stored starting workspace (for legacy Playground cleanup and resuming a mid-tour stage).
  private func home() -> Workspace? {
    guard let services, let id = defaults.string(forKey: Self.homeKey).flatMap(UUID.init(uuidString:)) else { return nil }
    return services.library.workspaces.first { $0.id == id && !$0.isPlayground && !$0.isAgents }
  }

  /// Whether a candidate workspace is a valid stage in this window (regular, non-private, unarchived, not in another window).
  private func isValidStage(_ workspace: Workspace, in app: AppState) -> Bool {
    guard let services else { return false }
    guard !workspace.isPrivate, !workspace.isBuiltIn, workspace.archivedTimestamp == nil,
          services.library.workspaces.contains(workspace) else { return false }
    return app.currentWorkspace === workspace || !services.library.isShownInOtherWindow(workspace)
  }

  /// The active stage workspace already pinned to the current tour run, if still valid in `app`.
  private func currentStageWorkspace(for app: AppState) -> Workspace? {
    guard let services else { return nil }
    if let id = tour?.stageWorkspaceID,
       let ws = services.library.workspaces.first(where: { $0.id == id }),
       isValidStage(ws, in: app) {
      return ws
    }
    if let ws = home(), isValidStage(ws, in: app) { return ws }
    return nil
  }

  /// Resolves the user's real regular non-private workspace for staging the tour: stored/pinned stage first, then `app`'s
  /// current workspace, then the first regular non-private workspace not shown in another window. Nil if none exists.
  private func resolveStageWorkspace(for app: AppState) -> Workspace? {
    guard let services else { return nil }
    if let existing = currentStageWorkspace(for: app) { return existing }
    if let current = app.currentWorkspace, isValidStage(current, in: app) { return current }
    return services.library.workspaces.first { isValidStage($0, in: app) }
  }

  private func beginStep(_ step: TourStep, cohort: TourCohort, resumed: Bool) {
    cancelSearchDemo()
    if step != tour?.step { closeTourRow() }
    if step != .sidebar { clearTourSections() }
    tourQuickLooks = 0
    var run = TourRun(step: step, cohort: cohort, resumed: resumed)
    // It stays in the window it started in (a closed one: the window in front).
    run.app = tour?.app.flatMap { $0.isClosed ? nil : $0 } ?? keyApp
    run.stageWorkspaceID = tour?.stageWorkspaceID ?? defaults.string(forKey: Self.homeKey).flatMap(UUID.init(uuidString:))
    run.showedSidebar = tour?.showedSidebar ?? false
    run.leftOut = tour?.leftOut
    tour = run
    tourCard = nil
    lazySearchLine = nil
    tourDoneRow = nil
    cardDoneRow = nil
    // The quiet watch reads the step's own inputs (`tourInputs`: Sort with Dew's setup, say), but is set up again only
    // after one of the inputs it read changed: rebuilt now, so it reads this step's, as `presentCompact` does for its tip.
    if isEnabled, !stopped { watchQuiet() }
    lookForTour()
  }

  /// The workspace steps opened the row and keep it open (`pinOpen`) while they teach it: once the tour leaves them (on
  /// to Ask Dew, skipped, ended), it closes, as a click elsewhere would.
  private func closeTourRow() {
    guard let run = tour, run.step == .workspaces || run.step == .workspaceRow, let app = run.app,
          let row = app.workspaceRow, row.isPinned else { return }
    row.dismiss()
  }

  /// Tips are off and the person didn't ask for this tour themselves: it shows nothing and nothing moves it on. It
  /// keeps its step for when Tips are back on.
  private var tourSilenced: Bool { services?.preferences.enableNudges == false && !tourAskedFor }

  /// Something the tour depends on may have changed (a step began, Dew came to the front, a setting, the app's state):
  /// it looks now, and keeps looking for two minutes if it waits for something only a look can tell.
  private func lookForTour() {
    guard tour != nil, !stopped else { return }
    tourLooksUntil = ProcessInfo.processInfo.systemUptime + 120
    refreshTour()
  }

  /// A look every 0.4 s, only while the tour waits for what nothing announces (the app getting ready for its first
  /// card, its control coming into sight), only with Dew in front, and for two minutes at most (`lookForTour`).
  /// Everything else reaches it as it happens: Lazy Search's pick, a Done, the workspace left, a modal, Dew in front.
  private func pollTourIfWaiting() {
    guard tourPoll == nil else { return }
    guard tour != nil, !stopped, tourWaits, !tourSilenced, NSApp.isActive || ignoresInactive,
          ProcessInfo.processInfo.systemUptime < tourLooksUntil else { return }
    let soon = tourLooksSoon && tourQuickLooks < 10
    if soon { tourQuickLooks += 1 }
    tourPoll = scheduler.schedule(after: .milliseconds(soon ? 50 : 400)) { [weak self] in
      guard let self else { return }
      self.tourPoll = nil
      self.refreshTour()
    }
  }

  /// What the tour's state depends on, read so `watchQuiet` hears a change at once (the workspace left, Lazy Search
  /// opened, the sidebar hidden, active page or selection changed for Done key safety).
  @discardableResult
  private func tourInputs() -> [String] {
    guard let tour, let services else { return [] }
    let ws = tour.app?.shownWorkspace
    return ["\(ws?.tabs.count ?? -1)", ws?.id.uuidString ?? "", ws?.primaryTab?.id.uuidString ?? "",
            "\(ws?.liveState.selection.count ?? 0)", "\(tour.app.map(Self.showsDewAgent) ?? false)", "\(askDewOn)",
            "\(tour.app.map(rowIsOn) ?? false)", "\(tour.app?.workspaceRow?.phase ?? .hidden)",
            "\(tour.app?.workspaceRow?.isVisible ?? false)", "\(tour.app?.workspaceRow?.isInteractive ?? false)",
            "\(tour.app?.layout.showLeftPanel ?? false)",
            "\(tour.app?.layout.leftPanelFloatingEnabled ?? false)",
            "\(services.commandSystem?.env.modals.modal != nil)", "\(tour.app?.isAnyModalShowing ?? false)",
            "\(tour.app?.showsThemePicker ?? false)", "\(services.preferences.enableNudges)",
            "\(tour.app.map { AppExtras.hints?.askFieldFocused(in: $0) == true } ?? false)", "\(env?.shortcuts.revision ?? 0)",
            env?.shortcuts.mappingMode.rawValue ?? "",
            // Set Up with Dew: a question asked, New chat pressed, the list or a chat opened (`setupNeedsNewChat`).
            "\(tour.step == .dewAgentSetup && tour.app.map(setupNeedsNewChat) == true)",
            // Onboarding's setup, as it runs: its chat there, its plan coming or ending first, and whether Dew Agent shows it.
            tour.step == .dewAgentSetup ? backgroundSetup.map { "\($0.phase)|\($0.chatID?.uuidString ?? "")|\(setupChatShown(tour.app))" } ?? "" : ""]
  }

  /// The tour may show in its window now: setup's pause is over, its card is gone, the windows of the last quit are back, no modal is up.
  private func tourMayPrepare(_ app: AppState) -> Bool {
    guard ProcessInfo.processInfo.systemUptime >= tourPreparesAt else { return false }
    guard let services, !services.requiresSignIn, services.onboarding == nil, !services.windows.isRestoringWindows, !app.isClosed,
          app === keyApp, let window = app.window, window.isVisible, !window.inLiveResize, !hasSheet(window),
          !app.isAnyModalShowing, !app.showsThemePicker, services.commandSystem?.env.modals.modal == nil else { return false }
    return true
  }

  /// Gets the step ready once the app is (the Playground there and in front, the sidebar in sight), sees whether the
  /// step was done, and keeps the card's model in step with the app.
  private func refreshTour() {
    defer { pollTourIfWaiting() }
    tourWaits = false
    tourLooksSoon = false
    guard var run = tour, let services, engine.ledger.tour.isActive else {
      cancelWorkspaceOpenDemo()
      return
    }
    if run.step != .workspaces { cancelWorkspaceOpenDemo() }
    let actions = services.actions
    if tourSilenced {
      cancelWorkspaceOpenDemo()
      if tourCard != nil { tourCard = nil }
      if lazySearchLine != nil { lazySearchLine = nil }
      if tourDoneRow != nil { tourDoneRow = nil }
      clearTourSections()
      if actions.hasAnyPracticePages || actions.playground != nil { sweepPracticePages(clearHome: false) }
      return
    }
    if run.app == nil || run.app?.isClosed == true { run.app = keyApp }
    clearPracticeToast()
    guard let app = run.app else {
      tourWaits = true
      return
    }

    if !run.prepared {
      guard tourMayPrepare(app) else {
        tour = run
        tourWaits = true
        return
      }
      // First resume of a legacy active tour that still has an old Playground workspace: put it away cleanly first
      // (preserving user pages, return workspace, and requested Dew Agent setup) before staging in the real workspace.
      if actions.playground != nil {
        putAwayPlayground(clearHome: false)
      }
      let stage = resolveStageWorkspace(for: app)
      // Which steps this tour leaves out: decided at its first card, as things are then.
      if run.leftOut == nil {
        var out = omittedExercises
        if stage == nil {
          out.insert(.sidebar)
          out.insert(.lazySearch)
          out.insert(.done)
        }
        if !dewAgentAvailable || stage?.isPrivate == true { out.insert(.askDew) }
        if !dewAgentSetupWanted { out.insert(.dewAgentSetup) }
        run.leftOut = out
      }
      if let stage {
        run.stageWorkspaceID = stage.id
        defaults.set(stage.id.uuidString, forKey: Self.homeKey)
      }
      switch run.step {
      case .workspaceRow, .split:
        // Dormant steps: always bypassed without granting practice credit so tips still teach them.
        run.leftOut = (run.leftOut ?? []).union([run.step])
        tour = run
        return send(.tourStepDone(run.step, performed: false))
      case .sidebar:
        guard let stage, run.leftOut?.contains(.sidebar) != true else {
          run.leftOut = (run.leftOut ?? []).union([.sidebar])
          tour = run
          return send(.tourStepDone(.sidebar, performed: false))
        }
        if app.currentWorkspace !== stage {
          actions.hints.automated { actions.goToWorkspace(stage, userInitiated: false) }
        }
        stage.liveState.showsSections = true
        app.refreshDisplayedTabs(immediately: true)
        // The steps point into the sidebar: shown for them, docked, and left out after (`showSidebarForTour`). (Only
        // peeking at the edge: closed, and kept out from here.)
        if !sidebarOut(app) {
          run.showedSidebar = true
          showSidebarForTour(in: app)
        }
      case .lazySearch:
        guard let stage, run.leftOut?.contains(.lazySearch) != true else {
          run.leftOut = (run.leftOut ?? []).union([.lazySearch])
          tour = run
          return send(.tourStepDone(.lazySearch, performed: false))
        }
        if app.currentWorkspace !== stage {
          actions.hints.automated { actions.goToWorkspace(stage, userInitiated: false) }
        }
        let needsFront = stage.primaryTabs.allSatisfy(\.isPlaygroundPractice)
        let pagesToStage = needsFront ? [PlaygroundPages.pageOne, PlaygroundPages.pageTwo] : [PlaygroundPages.pageTwo]
        actions.stagePracticePages(in: stage, needsFrontPage: needsFront, pages: pagesToStage)
        if stage.primaryTab?.title == TourScript.practicePage,
           let other = stage.primaryTabs.first(where: { $0.title != TourScript.practicePage }) {
          actions.hints.automated { stage.primaryTab = other }
        }
        app.refreshDisplayedTabs(immediately: true)
        if !sidebarOut(app) {
          run.showedSidebar = true
          showSidebarForTour(in: app)
        }
      case .done:
        guard let stage, run.leftOut?.contains(.done) != true else {
          run.leftOut = (run.leftOut ?? []).union([.done])
          tour = run
          return send(.tourStepDone(.done, performed: false))
        }
        if app.currentWorkspace !== stage {
          actions.hints.automated { actions.goToWorkspace(stage, userInitiated: false) }
        }
        if !stage.tabs.contains(where: \.isPlaygroundPractice) {
          actions.stagePracticePages(in: stage, needsFrontPage: false, pages: [PlaygroundPages.pageTwo])
        }
        app.refreshDisplayedTabs(immediately: true)
        if !sidebarOut(app) {
          run.showedSidebar = true
          showSidebarForTour(in: app)
        }
      case .workspaces:
        if let stage, app.currentWorkspace !== stage {
          actions.hints.automated { actions.goToWorkspace(stage, userInitiated: false) }
          app.refreshDisplayedTabs(immediately: true)
        }
        if !sidebarOut(app) {
          run.showedSidebar = true
          showSidebarForTour(in: app)
        }
        if tourAskedFor {
          run.quickInOtherWindow = services.library.isShownInOtherWindow(actions.ensureQuick())
        } else if rowIsOn(app) {
          app.workspaceRow?.pinOpen()
        }
      case .askDew:
        if !dewAgentAvailable || run.leftOut?.contains(.askDew) == true {
          run.leftOut = (run.leftOut ?? []).union([.askDew])
          tour = run
          return send(.tourStepDone(.askDew, performed: false))
        }
        if app.currentWorkspace.map({ $0.isPlayground || $0.isAgents || $0.isQuick }) == true, let stage {
          actions.hints.automated { actions.goToWorkspace(stage, userInitiated: false) }
          app.refreshDisplayedTabs(immediately: true)
        }
        if app.currentWorkspace?.isPrivate == true {
          run.leftOut = (run.leftOut ?? []).union([.askDew])
          tour = run
          return send(.tourStepDone(.askDew, performed: false))
        }
        run.dewAgentWasOpenAtPrepare = Self.showsDewAgent(app)
      case .dewAgentSetup:
        // Sweep ephemeral practice pages before Set Up with Dew inspects or sorts the user's workspaces.
        sweepPracticePages(clearHome: false)
        if !dewAgentSetupWanted || run.leftOut?.contains(.dewAgentSetup) == true {
          run.leftOut = (run.leftOut ?? []).union([.dewAgentSetup])
          tour = run
          return dewAgentSetupAnswered()
        }
        if app.currentWorkspace.map({ $0.isPlayground || $0.isAgents }) == true, let stage {
          actions.hints.automated { actions.goToWorkspace(stage, userInitiated: false) }
          app.refreshDisplayedTabs(immediately: true)
        }
      case .finale:
        break
      }
      run.prepared = true
      tour = run
    }

    // Step-specific live progress checks (real workspace stage).
    switch run.step {
    case .done where run.result == nil:
      if let stage = currentStageWorkspace(for: app), !stage.tabs.contains(where: \.isPlaygroundPractice) {
        actions.stagePracticePages(in: stage, needsFrontPage: false, pages: [PlaygroundPages.pageTwo])
        app.refreshDisplayedTabs(immediately: true)
      }
    case .workspaces where tourAskedFor && run.result == nil:
      if rowIsOn(app), app.workspaceRow?.phase == .opening || app.workspaceRow?.phase == .open {
        cancelWorkspaceOpenDemo()
      }
      let quickElsewhere = services.library.isShownInOtherWindow(actions.ensureQuick())
      if run.quickInOtherWindow != quickElsewhere {
        run.quickInOtherWindow = quickElsewhere
        tour = run
      }
      if run.hopped {
        if let stageID = run.stageWorkspaceID, app.currentWorkspace?.id == stageID {
          // Returned to the starting workspace (including Quick's Esc `returnFromQuick`, which sets `userInitiated: false`).
          let performed = run.hoppedByUser && !run.hopDemo
          return send(.tourStepDone(.workspaces, performed: performed))
        }
        // Starting workspace deleted, archived, or moved to another window: bypass return without practice credit.
        if currentStageWorkspace(for: app) == nil {
          return send(.tourStepDone(.workspaces, performed: false))
        }
      }
    default:
      break
    }
    if run.step == .askDew, run.result == nil {
      if app.currentWorkspace?.isPrivate == true || app.currentWorkspace?.isAgents == true {
        return send(.tourStepDone(.askDew, performed: false))
      }
      if Self.showsDewAgent(app) {
        // User opening from closed already advanced immediately via `userOpenedDewAgent(in:)`; arriving here means Dew Agent
        // was already open at prepare or opened by Show me / automation — advance via result beat without credit.
        return stepDone(.askDew, said: result(of: .askDew), performed: false)
      }
    }
    if run.step == .dewAgentSetup, run.prepared, run.result == nil, let setup = backgroundSetup {
      switch setup.phase {
      case .done(applied: true):
        return stepDone(.dewAgentSetup, said: "Your pages are sorted", performed: false)
      case .done(applied: false):
        // Not now on the plan's card in the chat (or its sheet): as the step's own Not now.
        defaults.removeObject(forKey: Self.dewAgentSetupKey)
        return dewAgentSetupAnswered()
      case .working, .ready, .editing:
        // Its chat in this window's Dew Agent panel, opened once it's there (closed by the person, it stays closed: the card
        // brings it back): its progress, then its plan, which the card rings.
        if !run.dewAgentSetupOpened, setup.chatID != nil, app.currentWorkspace?.isPrivate != true, let hints = AppExtras.hints,
           hints.hasChat(app.services),
           actions.hints.automated({ hints.showBackgroundSetup(open: true, in: app, services: app.services) }) != nil {
          tourOpenedDewAgent = true
          hints.letGoOfAskField(in: app)
          if hints.askFieldFocused(in: app), let window = app.window, window.firstResponder is NSTextView { window.makeFirstResponder(nil) }
          tour?.dewAgentSetupOpened = true
          setupOpenedAt = ProcessInfo.processInfo.systemUptime
        }
      case .couldNot:
        break
      }
    }
    if run.step == .dewAgentSetup, backgroundSetup == nil, askDewOn, !run.dewAgentSetupRunning, !run.dewAgentSetupOpened, run.prepared,
       app.currentWorkspace?.isPrivate != true, let hints = AppExtras.hints, hints.hasChat(app.services) {
      // Its prompt is in Dew Agent's list, open
      // in this window. Open on a chat with something in it (Ask Dew's step may have left a question there), the card
      // rings New chat instead: the person makes it, the tour never does (`setupNeedsNewChat`).
      actions.hints.automated { hints.showAskDew(in: app, list: true) }
      tourOpenedDewAgent = true
      // The prompt the card rings is the one cue: the field gives up the keyboard and its focus glow (Ask Dew's step
      // focused it) until the person clicks into it.
      hints.letGoOfAskField(in: app)
      if hints.askFieldFocused(in: app), let window = app.window, window.firstResponder is NSTextView { window.makeFirstResponder(nil) }
      tour?.dewAgentSetupOpened = true
      setupOpenedAt = ProcessInfo.processInfo.systemUptime
    }
    // The field can take the keyboard a moment after the panel opens (the panel's own focus as it slides in, Ask Dew's
    // key): for the card's first two seconds it gives it up again, so the ringed prompt stays the one cue
    // (the glow on the input would read as the circle). After that a focus is the person's own click.
    if run.step == .dewAgentSetup, !run.dewAgentSetupRunning, let opened = setupOpenedAt,
       ProcessInfo.processInfo.systemUptime - opened < 2, AppExtras.hints?.askFieldFocused(in: app) == true,
       let window = app.window, window.firstResponder is NSTextView {
      AppExtras.hints?.letGoOfAskField(in: app)
      window.makeFirstResponder(nil)
    }
    updateTourCard(run, in: app)
  }

  /// A step's words as they are in `app`'s window: workspace row vs column, Ask Dew availability, remaining practice
  /// pages, Quick away/other-window state.
  private func tourCopy(_ step: TourStep, cohort: TourCohort, app: AppState?) -> TourCopy {
    let copy: TourCopy
    if step == .sidebar, HintLook.sidebarOneAtATime {
      copy = TourScript.sidebarPart(scenarioSidebarPart ?? tour?.sidebarPart ?? 0, pinned: PinnedSection.isEnabled)
    } else if step == .workspaces && !tourAskedFor {
      copy = TourScript.workspaceList(row: app.map(rowIsOn) == true)
    } else {
      // Set Up with Dew's card names what it would sort, as it is now, and asks for a new chat when Dew Agent shows one
      // with something in it.
      let setup = step == .dewAgentSetup ? backgroundSetup.map { $0.counts } ?? app.map { SetupCounts(library: $0.library) } : nil
      let newChat = step == .dewAgentSetup && app.map(setupNeedsNewChat) == true
      let avail = askDewAvailability(in: app ?? keyApp)
      let hasPractice = services?.actions.hasAnyPracticePages ?? false
      let awayInQuick = app?.currentWorkspace?.isQuick == true
      let quickElsewhere = tour?.quickInOtherWindow ?? false
      let otherLocal = (services?.library.visibleWorkspacesInThisWindow.count ?? 0) > 1
      let rowOn = app.map(rowIsOn) ?? false
      let rowOpen = workspaceRowShowsOpen(app)
      copy = TourScript.copy(step, cohort: cohort, dewAgent: askDewOn, row: rowOn, rowOpen: rowOpen, setup: setup,
                             dewAgentAvailability: avail, hasPracticePages: hasPractice, awayInQuick: awayInQuick,
                             backButton: step == .workspaces && tourBackButton(app),
                             quickInOtherWindow: quickElsewhere, otherLocalWorkspace: otherLocal, newChat: newChat,
                             setupRun: step == .dewAgentSetup ? tourSetupCard : nil, setupWaits: step == .finale && setupShownLater,
                             list: rowOn && WorkspaceRowLayout.shared.isList,
                             doneButton: app.map { PageRowLayout($0.preferences.buttonLayout).shows(.pageDone) } ?? true)
    }
    return app.map { asksForSidebar(step, in: $0) } == true ? TourScript.openSidebar(copy) : copy
  }

  /// `app`'s sidebar is out for the tour: shown, and not just peeking at the left edge or held for a moment by ⌘ (those
  /// go again by themselves, as the pointer heads for the card).
  private func sidebarOut(_ app: AppState) -> Bool {
    (app.layout.showLeftPanel && app.edgeReveal?.isPeeking != true) || tourSlideApp === app
  }

  /// The tour's step `step` is in the sidebar, which is closed in `app` (the person closed it during the step, or it only
  /// peeks): its card asks for it back. Not on the step's result (what happened, then Next).
  private func asksForSidebar(_ step: TourStep, in app: AppState) -> Bool {
    guard let tour, tour.step == step, tour.prepared, tour.result == nil, tour.app === app else { return false }
    return TourScript.needsSidebar(step) && !sidebarOut(app)
  }

  /// The card's Open sidebar: out as the tour opens it (`showSidebarForTour`). The card goes back to the step.
  func tourOpenSidebar() {
    guard let tour, let app = tour.app, !app.isClosed, asksForSidebar(tour.step, in: app) else { return }
    showSidebarForTour(in: app)
    refreshTour()
  }

  /// The tour opens `app`'s sidebar docked, as ⌘← leaves it, so the page makes room once, at that step, and it's the
  /// person's own open sidebar after the tour. A small window or focus mode, which keep it over the page, open it there.
  /// Kept out either way (a peek doesn't go).
  ///
  /// A hidden docked sidebar is held in place out of sight first (`SidebarUIState.heldInPlace`), so its rows are made and
  /// drawn, with the step's own changes (the stage's sections), in this turn's commit; it slides out on the next turn, a
  /// finished sidebar, ⌘←'s slide with nothing else in its commit. Slid in the same turn, its first frame came a refresh
  /// late, half out. The card waits until the slide's turn has committed and the slide is nearly out (`updateTourCard`):
  /// built in the slide's turn, before that turn's commit, its art (a long turn in Debug) held the slide's first frame
  /// until the slide had run its course, and the sidebar showed out in one frame.
  private func showSidebarForTour(in app: AppState) {
    tourQuickLooks = 0
    let docks = !app.layout.showLeftPanel && !app.layout.isSmallWindow && !app.layout.focusModeActive
      && AnimationPolicy.app.enabled
    // Its slide already coming (held in place now): that one.
    if tourSlideApp === app { return }
    guard docks, tourSlideApp == nil else { return slideSidebarForTour(in: app) }
    tourSlideApp = app
    app.sidebar.heldInPlace = true
    slideAfterHold(in: app, until: ProcessInfo.processInfo.systemUptime + 0.3)
  }

  /// The slide once the sidebar has been laid out held in place and its turn's commit has taken that out
  /// (`heldLaidOut`), looked at after each turn's commit (`afterTurnCommits`). By `deadline` (uptime) the slide goes
  /// whatever.
  private func slideAfterHold(in app: AppState, until deadline: TimeInterval) {
    let now = ProcessInfo.processInfo.systemUptime
    Self.afterTurnCommits(limit: max(0.02, deadline - now)) { [weak self, weak app] in
      guard let self, let app else { return }
      guard self.tourSlideApp === app, self.tour != nil, !app.isClosed else {
        app.sidebar.heldInPlace = false
        if self.tourSlideApp === app { self.tourSlideApp = nil }
        return
      }
      // Shown meanwhile (⌘←, its own slide let go of the hold): nothing to wait for.
      guard app.sidebar.heldLaidOut || app.layout.showLeftPanel || ProcessInfo.processInfo.systemUptime >= deadline else {
        return self.slideAfterHold(in: app, until: deadline)
      }
      self.slideSidebarForTour(in: app)
      app.sidebar.heldInPlace = false
      // The card first looks 200 ms after the slide's turn has committed, once the web page beside the sidebar has
      // taken its new width: through the slide the page keeps its old size, clipped, and takes the new one in a single
      // resize as ⌘←'s spring ends (`PageCard`'s shrink hold). The card's build, a long turn, then comes in neither the
      // slide's own turn nor before that resize, which it held until the card showed, the screen still in between.
      Self.afterTurnCommits { [weak self, weak app] in
        guard let self, let app, self.tourSlideApp === app else { return }
        self.tourSlideApp = nil
        self.tourCardNotBefore = ProcessInfo.processInfo.systemUptime + Double(Self.cardAfterSlideMs) / 1000
        self.tourPoll?.cancel()
        self.tourWaits = true
        self.tourLooksSoon = true
        self.tourPoll = self.scheduler.schedule(after: .milliseconds(Self.cardAfterSlideMs)) { [weak self] in
          guard let self else { return }
          self.tourPoll = nil
          self.refreshTour()
        }
      }
    }
  }

  /// How long after the commit of the tour's slide's turn its card first looks (`slideAfterHold`): past the end of
  /// ⌘←'s 0.2 s spring, when the page beside the sidebar is fitted to its new width.
  private static let cardAfterSlideMs = 200

  private func slideSidebarForTour(in app: AppState) {
    tourSlidSidebarAt = ProcessInfo.processInfo.systemUptime
    LayoutState.slideDocked(app.layout)
    if !app.layout.showLeftPanel { withAppAnimation(.fastSnap) { app.layout.showLeftPanel = true } }
    app.edgeReveal?.keepOut()
  }

  /// Runs `body` once the turn of the run loop this is called in has had its Core Animation commit: at that run loop's
  /// next `beforeWaiting` (or the one of a run loop it runs inside), after CA's commit there (an observer after CA's at
  /// order 2,000,000, as `AppState.syncEngineVisibilityAfterCommit`), so what it changes goes in a commit of its own.
  /// Run loops run inside the turn (the engine's pump, many a turn with a web page in front) commit too, before the
  /// turn's own layout and commit: their `beforeWaiting`s and exits don't count, told apart by their `entry` (as
  /// `UpdateCycle` does). `body` runs right there, in that run loop, not in a block a run loop inside it could run. By
  /// `limit` (seconds) it runs anyway, from a timer: a menu's or a live resize's tracking loop can hold the turn.
  private static func afterTurnCommits(limit: TimeInterval = 0.3, _ body: @escaping @MainActor () -> Void) {
    final class Wait { var depth = 0; var done = false; var observers: [CFRunLoopObserver] = []; var timer: CFRunLoopTimer? }
    let wait = Wait()
    let run: @MainActor () -> Void = {
      guard !wait.done else { return }
      wait.done = true
      wait.observers.forEach { CFRunLoopObserverInvalidate($0) }
      if let timer = wait.timer { CFRunLoopTimerInvalidate(timer) }
      body()
    }
    let loop = CFRunLoopGetMain()
    let entry = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.entry.rawValue, true, 0) { _, _ in
      MainActor.assumeIsolated { wait.depth += 1 }
    }
    let turnEnd = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
                                                     true, 2_000_001) { _, activity in
      MainActor.assumeIsolated {
        if activity == .exit { wait.depth -= 1 } else if wait.depth <= 0 { run() }
      }
    }
    let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + limit, 0, 0, 0) { _ in
      MainActor.assumeIsolated { run() }
    }
    for observer in [entry, turnEnd].compactMap({ $0 }) {
      wait.observers.append(observer)
      CFRunLoopAddObserver(loop, observer, .commonModes)
    }
    wait.timer = timer
    CFRunLoopAddTimer(loop, timer, .commonModes)
    CFRunLoopWakeUp(loop)
  }

  /// Set Up with Dew: Dew Agent's panel in `app`'s window shows a chat with something in it (asked, or on its way), where
  /// its prompts aren't, Set Up's among them. Its card then rings the panel's New chat, and once that's pressed, the
  /// prompt in the new chat. The list and an empty chat show the prompts: no.
  /// Read from what the panel shows, never from where the prompt last was: a prompt that's gone is never pointed at.
  private func setupNeedsNewChat(_ app: AppState) -> Bool {
    guard Self.showsDewAgent(app), app.currentWorkspace?.isAgents != true else { return false }
    return AppExtras.hints?.panelThreadHasWords(in: app) == true
  }

  /// UI scenarios: the sidebar step's part their card shows.
  @ObservationIgnored var scenarioSidebarPart: Int?

  /// A page was picked in Lazy Search by the person: credits the skill for any page picked in the tour window.
  private func lazySearchPicked(_ id: UUID) {
    guard let tour, tour.step == .lazySearch, tour.prepared, !tourSilenced, tour.result == nil,
          tour.app === keyApp else { return }
    send(.tourStepDone(.lazySearch, performed: true))
  }

  /// A page went to the side by the person's own doing (dormant `.split` step).
  private func sideOpened(_ id: UUID) {
    guard let tour, tour.step == .split, tour.prepared, !tourSilenced, tour.result == nil,
          let app = tour.app, let stage = currentStageWorkspace(for: app),
          app.currentWorkspace === stage,
          stage.tabs.contains(where: { $0.id == id && $0.displayInSideView }) else { return }
    send(.tourStepDone(.split, performed: true))
  }

  /// The person went to another workspace themselves (`HintSignal.workspaceSwitched`): handles the outward hop and
  /// manual return on `.workspaces`.
  private func workspaceSwitched() {
    guard let tour, tour.step == .workspaces, tour.prepared, !tourSilenced, tour.result == nil,
          let app = tour.app, let stageID = tour.stageWorkspaceID else { return }
    cancelWorkspaceOpenDemo()
    if !tourAskedFor {
      if app.currentWorkspace?.id != stageID { send(.tourStepDone(.workspaces, performed: true)) }
      return
    }
    if app.currentWorkspace?.id != stageID {
      if !tour.hopped {
        let quickEmpty = app.currentWorkspace.map { $0.isQuick && $0.tabs.allSatisfy(\.isFreshNewPage) && currentStageWorkspace(for: app) != nil } ?? false
        self.tour?.hopped = true
        self.tour?.hoppedByUser = true
        self.tour?.hopDemo = false
        if app.currentWorkspace?.isQuick == true {
          self.tour?.quickWasEmptyBeforeHop = quickEmpty
        }
      }
      if rowIsOn(app), services?.commandSystem?.env.modals.modal == nil { app.workspaceRow?.pinOpen() }
      refreshTour()
    } else if tour.hopped {
      let performed = tour.hoppedByUser && !tour.hopDemo
      send(.tourStepDone(.workspaces, performed: performed))
    }
  }

  /// Show me (or an already-open Dew Agent panel) finished `step`: hold the card with what happened and `Next` until the
  /// person presses it (`tourNext`), carrying `performed` provenance (false for Show me / already-open).
  private func stepDone(_ step: TourStep, said result: String, performed: Bool) {
    guard var run = tour, run.step == step, run.result == nil else { return }
    run.result = result
    run.resultPerformed = performed
    tour = run
    refreshTour()
  }

  /// Next on a step's result card: on to the next step.
  func tourNext() {
    guard let run = tour, run.result != nil else { return }
    if run.step == .dewAgentSetup { return dewAgentSetupAnswered() }
    send(.tourStepDone(run.step, performed: run.resultPerformed))
  }

  /// A practice page's Done put its "Marked as done" toast up in the tour's window, to dismiss when leaving the stage or ending.
  private func notePracticeToast() { practiceToastApp = tour?.app }

  /// Takes the practice page's toast down when the tour ends or leaves the stage workspace.
  private func clearPracticeToast(always: Bool = false) {
    guard let app = practiceToastApp else { return }
    if !always, let stageID = tour?.stageWorkspaceID, app.currentWorkspace?.id == stageID { return }
    for toast in app.toasts.toasts where toast.title == BrowserActions.markedAsDoneTitle { app.toasts.dismiss(id: toast.id) }
    practiceToastApp = nil
  }

  /// What a Show me result beat says.
  private func result(of step: TourStep) -> String {
    switch step {
    case .lazySearch: "Found it"
    case .done: "Marked as done"
    case .workspaceRow: "There they are"
    case .workspaces: "Back in your workspace"
    case .split: "Side by side"
    case .askDew: "Use the same shortcut or click Close Chat to close it."
    case .sidebar, .dewAgentSetup, .finale: ""
    }
  }

  /// Single-press return shortcut from `app`'s current away workspace back to the starting stage workspace: returns
  /// `.nextWorkspace` or `.previousWorkspace` ONLY when one press lands directly on the starting workspace.
  private func hopBackCommand(from app: AppState?) -> CommandID? {
    guard let services, let app, let stage = currentStageWorkspace(for: app), let here = app.currentWorkspace else { return nil }
    let list = services.library.visibleWorkspacesInThisWindow
    guard list.count > 1, let from = list.firstIndex(of: here), let to = list.firstIndex(of: stage), from != to else { return nil }
    if (from + 1) % list.count == to { return .nextWorkspace }
    if (from - 1 + list.count) % list.count == to { return .previousWorkspace }
    return nil
  }

  /// Whether advertising the Done shortcut key on `.done` is guaranteed to close only clearable practice pages (no
  /// genuine front page, no genuine subpages, no mixed selection, and not in a mini-window).
  private func canSafelyAdvertiseDoneKey(in app: AppState, stage: Workspace) -> Bool {
    guard !(NSApp.keyWindow is MiniWindow), app.currentWorkspace === stage else { return false }
    let targets: [BrowserTab]
    if !stage.liveState.selection.isEmpty {
      targets = stage.liveState.selection
    } else if let primary = stage.primaryTab {
      targets = [primary]
    } else {
      return false
    }
    guard !targets.isEmpty else { return false }
    for tab in targets {
      guard tab.isPlaygroundPractice, !tab.displayInSideView, PinnedSection.isClearTarget(tab) else { return false }
      let genuineSubpages = TabRemovalUseCase.orderedChildren(of: tab, in: stage).contains { child in
        !child.isPlaygroundPractice && child.displayInSideView == tab.displayInSideView && !child.pinned
      }
      if genuineSubpages { return false }
    }
    return true
  }

  /// The workspaces are a row that opens from the workspace's name in this window (Classic sidebar off).
  private func rowIsOn(_ app: AppState) -> Bool { app.workspaceRow?.isOn == true }

  /// The bottom bar's recent-workspace button goes back to the tour's starting workspace in `app` (the row on, hopped
  /// away from it): the Workspaces step's way back names it ("Back to <workspace>", left of Junk drawer).
  private func tourBackButton(_ app: AppState?) -> Bool {
    guard let app, rowIsOn(app), let stage = currentStageWorkspace(for: app), app.currentWorkspace !== stage else { return false }
    return app.recentWorkspace === stage
  }

  private var omittedExercises: Set<TourStep> {
    tourAskedFor ? [.workspaceRow, .split] : [.workspaceRow, .split, .lazySearch, .done]
  }

  /// The steps this tour runs, for its dots: dormant steps (`.workspaceRow`, `.split`) stay out unless
  /// explicitly being shown (e.g. a UI scenario).
  private func tourSteps(including step: TourStep) -> [TourStep] {
    let out: Set<TourStep>
    if let decided = tour?.leftOut {
      out = decided
    } else {
      var now = omittedExercises
      if !dewAgentAvailable { now.insert(.askDew) }
      if !dewAgentSetupWanted { now.insert(.dewAgentSetup) }
      out = now
    }
    return TourStep.allCases.filter { $0 != .finale && ($0 == step || !out.contains($0)) }
  }

  /// A page was marked done by the person (`HintReporter.pageDone`): credits the skill for any page marked done in the
  /// stage workspace during `.done`.
  private func practicePageDone(_ id: UUID, inWorkspace workspaceID: UUID) {
    guard let tour, tour.step == .done, tour.prepared, !tourSilenced, tour.result == nil,
          tour.stageWorkspaceID == workspaceID else { return }
    if services?.actions.recentlyClosed.contains(where: { $0.id == id && $0.isPlaygroundPractice }) == true {
      notePracticeToast()
    }
    send(.tourStepDone(.done, performed: true))
  }

  private func updateTourCard(_ run: TourRun, in app: AppState) {
    guard let services, let window = app.window else { return }
    let copy = tourCopy(run.step, cohort: run.cohort, app: app)
    setRowTargets(for: app, window)
    let stage = currentStageWorkspace(for: app)
    let onStage = stage != nil && app.currentWorkspace === stage
    // Something covers the card (a modal, Lazy Search, a sheet, another app in front): it goes. Otherwise a hidden card
    // is waiting for its step to get ready or its control to come into sight (`TourCardModel.waiting`).
    var covered = services.requiresSignIn || services.onboarding != nil || app !== keyApp
      || app.isAnyModalShowing || app.showsThemePicker || services.commandSystem?.env.modals.modal != nil || hasSheet(window)
      || (!ignoresInactive && (!NSApp.isActive || !app.isKeyWindow))
    var hidden = !run.prepared || covered
    // `.sidebar`, `.lazySearch`, and `.done` wait on the stage workspace; `.workspaces` shows on stage and when hopped away.
    if (run.step == .sidebar || run.step == .lazySearch || run.step == .done), !onStage {
      covered = true
      hidden = true
    } else if run.step == .workspaces, !onStage, !run.hopped {
      covered = true
      hidden = true
    }
    // Set Up with Dew is running: Dew Agent's chat and its preview are what's up. So is onboarding's setup while the person
    // says what to change in its chat: the card comes back on the new plan.
    if run.dewAgentSetupRunning || (run.step == .dewAgentSetup && backgroundSetup?.phase == .editing && setupChatShown(app)) {
      covered = true
      hidden = true
    }
    var pointsAtControl = true
    let anchor = tourAnchor(copy.anchor, in: window)
    // The Done step says "click its ✓": the practice row the card points at shows it without the pointer on it.
    let doneRow = run.step == .done && run.prepared && onStage ? HintAnchors.targets[window.windowNumber]?[.playgroundPageRow] : nil
    if run.result != nil {
      tourQuickLooks = 0
    } else if let anchor, HintAnchors.visibleFrame(anchor, in: window) == nil {
      // (The sidebar's button off screen too, the top bar hidden: the ask still shows, and its key and button work.) On
      // `.done`, if the practice row itself is visible we wait briefly (~50ms) for the row to draw its ✓ button before
      // showing the card; if the row is scrolled below the fold, fall back cleanly without a marker.
      let waitingForDoneButton = run.step == .done && anchor == .practiceDoneButton && doneRow != nil
        && HintAnchors.visibleFrame(.playgroundPageRow, in: window) != nil
      // The sidebar the tour just slid out brings the control in within its slide: looked for at once meanwhile, so the
      // card comes as the slide settles.
      let sidebarSliding = tourSlidSidebarAt.map { ProcessInfo.processInfo.systemUptime - $0 < 0.6 } == true
      if !waitingForDoneButton && (run.step == .askDew || run.step == .dewAgentSetup || run.step == .lazySearch || run.step == .done
          || anchor == .sidebarToggle) {
        pointsAtControl = false
        if !hidden { tourWaits = true }
      } else {
        if !hidden {
          tourWaits = true
          tourLooksSoon = waitingForDoneButton || sidebarSliding
        }
        hidden = true
      }
    } else {
      tourQuickLooks = 0
    }
    // The tour is sliding the sidebar out, or the page beside it hasn't taken its new width yet (`showSidebarForTour`,
    // `slideAfterHold`): the card waits, so its art goes neither in the slide's turn nor before that resize, and looks
    // again once both are done.
    if tourSlideApp === app || ProcessInfo.processInfo.systemUptime < tourCardNotBefore, run.result == nil {
      if !hidden { tourWaits = true }
      hidden = true
    }
    if covered { cancelWorkspaceOpenDemo() }
    let waitingForRowOpen = run.step == .workspaces && !run.hopped && run.result == nil && rowIsOn(app)
      && app.workspaceRow?.phase == .opening
    if waitingForRowOpen {
      // Hold quietly only while the row is actively opening until `.open` claims `.workspaceRow`.
      if !hidden {
        tourWaits = true
        tourLooksSoon = true
      }
      hidden = true
    }
    var model = tourModel(run.step, cohort: run.cohort, resumed: run.resumed, hidden: hidden, window: window.windowNumber,
                          pointsAtControl: pointsAtControl, hopDemo: run.hopDemo, result: run.result)
    model.waiting = hidden && !covered
    model.waitingForWorkspaceRow = waitingForRowOpen && !covered
    if tourCard != model { tourCard = model }
    if model.offerButton != nil && !model.hidden && !countedOffer {
      countedOffer = true
      setupOffer?.shown()
    }
    watchFinaleKeys(model.step == .finale && !model.hidden)
    watchResultKeys(model.result != nil && !model.hidden)
    // While Lazy Search is open, show the tour's pill over its field (the New Page's own search's, `NewPageSearchHost`, or
    // the floating bar's) for `.lazySearch` OR for the `.workspaces` Quick hop.
    let lazySearchOpen: Bool = { if case .lazySearch = services.commandSystem?.env.modals.modal { true } else { false } }()
    var line: String?
    if run.prepared, run.result == nil, lazySearchOpen {
      if run.step == .lazySearch, onStage {
        line = copy.inLazySearch
      } else if run.step == .workspaces, let quick = app.currentWorkspace, quick.isQuick {
        let willReturnOnEsc = run.quickWasEmptyBeforeHop
          && !quick.tabs.isEmpty
          && quick.tabs.allSatisfy(\.isFreshNewPage)
          && quick.liveState.cameFrom?.workspace?.id == run.stageWorkspaceID
          && currentStageWorkspace(for: app) != nil
        line = willReturnOnEsc ? TourScript.quickEmptyPill : TourScript.quickOccupiedPill
      }
    }
    if lazySearchLine != line { lazySearchLine = line }
    if tourDoneRow != doneRow { tourDoneRow = doneRow }
  }

  /// What a step's card rings in `window`: the exact control the step asks for, or its fallback container when missing.
  private func tourAnchor(_ anchor: HintAnchorID?, in window: NSWindow) -> HintAnchorID? {
    let app = services?.windows.open.first { $0.window === window }
    switch anchor {
    case .practiceDoneButton:
      let page = HintAnchors.targets[window.windowNumber]?[.practiceDoneButton]
      let pinned = app?.currentWorkspace?.tabs.first { $0.id == page }?.pinned == true
      return pinned ? .playgroundPageRow : anchor
    case .homeWorkspaceTile:
      return HintAnchors.visibleFrame(.homeWorkspaceTile, in: window) == nil ? .workspaceRow : anchor
    default:
      return anchor
    }
  }

  /// A step's card with its words and keys as they are now. (UI scenarios build theirs here too.)
  func tourModel(_ step: TourStep, cohort: TourCohort, resumed: Bool, hidden: Bool, window: Int,
                 pointsAtControl: Bool = true, hopDemo: Bool = false, result: String? = nil) -> TourCardModel {
    let shownApp = services?.windows.open.first { $0.window?.windowNumber == window }
    let copy = tourCopy(step, cohort: cohort, app: shownApp)
    setRowTargets(inWindow: window)
    let shown = shownApp?.window
    let away = step == .workspaces && copy.bodyAway != nil && (tour?.hopped == true
      || (tour == nil && shownApp?.currentWorkspace?.isQuick == true))
    let awayInQuick = away && shownApp?.currentWorkspace?.isQuick == true
    // In Junk drawer the card rings Junk drawer (its words name the button on its left as the way back); in another
    // workspace, the way back itself.
    let rawAnchor: HintAnchorID? = !away ? copy.anchor
      : awayInQuick ? .quickButton : tourBackButton(shownApp) ? .recentWorkspaceButton : .homeWorkspaceTile
    let anchor = pointsAtControl ? shown.flatMap { tourAnchor(rawAnchor, in: $0) } ?? rawAnchor : nil
    // The keys are the person's own: Modern or Classic, their layout, their remaps (`ShortcutStore.keycaps`). None a
    // page keeps under "Always the website" (`ShortcutStore.isOffOverPages`): then the step names its click or drag.
    let keys = copy.command.flatMap { env?.shortcuts.keycaps(for: shownCommand($0)) } ?? []
    var keys2: [String] = []
    if away {
      if let back = hopBackCommand(from: shownApp) {
        keys2 = env?.shortcuts.keycaps(for: shownCommand(back)) ?? []
      }
    } else if let cmd2 = copy.command2 {
      // A key named on its own (Lazy Search's over a page, after New Page's): its own command's, never the one it stands
      // for elsewhere (`shownCommand` gives Lazy Search New Page's ⌘T in Classic), and not when it's the first key again.
      keys2 = env?.shortcuts.keycaps(for: copy.bodyWithoutKey2 != nil ? cmd2 : shownCommand(cmd2)) ?? []
    }
    let hasKey2 = !keys2.isEmpty && keys2 != keys
    var hasKey = away ? !keys2.isEmpty : !keys.isEmpty && (copy.command2 == nil || copy.bodyWithoutKey2 != nil || !keys2.isEmpty)
    // (Done's own key, that is: the sidebar's, while the card asks for it back, is always safe to name.)
    if copy.command == .doneMainPage, let shownApp,
       let stage = currentStageWorkspace(for: shownApp) ?? shownApp.currentWorkspace {
      if !canSafelyAdvertiseDoneKey(in: shownApp, stage: stage) { hasKey = false }
    }
    // Show me took them there: its button is Hop back wherever they are; its words say where it took them, Junk
    // drawer, only while they're still there.
    let demo = away && hopDemo && copy.bodyDemo != nil
    let offer = step == .finale && canOpenOffer(in: shownApp) ? setupOffer : nil
    let text: String
    if let offer {
      let lead = services?.actions.hasAnyPracticePages == true ? "The practice pages close now. " : ""
      text = lead + offer.text
    } else {
      text = copy.text(hasKey: hasKey, hasControl: pointsAtControl, away: away, demo: demo && awayInQuick, hasKey2: hasKey2)
    }
    if text.contains("{keys}/{keys2}"), keys.count > 1, keys2.count == keys.count, keys.dropLast() == keys2.dropLast() {
      keys2 = Array(keys2.suffix(1))
    }
    let shownKeys = text.contains("{keys}") ? keys : []
    let shownKeys2 = text.contains("{keys2}") ? keys2 : []
    let steps = tourSteps(including: step)
    let parts = HintLook.sidebarOneAtATime && steps.contains(.sidebar) ? TourStep.sidebarParts(pinned: PinnedSection.isEnabled) : 1
    let part = min(scenarioSidebarPart ?? tour?.sidebarPart ?? 0, parts - 1)
    let position = steps.firstIndex(of: step).map { $0 + 1 } ?? 0
    let afterSidebar = steps.firstIndex(of: .sidebar).map { position > $0 + 1 } ?? false
    let stepIndex = position == 0 ? 0 : step == .sidebar ? position + part : position + (afterSidebar ? parts - 1 : 0)
    // (Asking for the sidebar back, it's no beat: the row's own closing isn't another card for VoiceOver.)
    let needsSidebar = shownApp.map { asksForSidebar(step, in: $0) } ?? false
    let rowOpen = step == .workspaces && !away && !needsSidebar && workspaceRowShowsOpen(shownApp)
    // Its button says Next before the hop too: it takes them to Junk drawer (no Lazy Search), not a demo of a key.
    let usesNext = step == .workspaces && !away && !needsSidebar && (!tourAskedFor || rowOpen || shownApp.map(rowIsOn) != true)
    return TourCardModel(step: step, subtitle: copy.subtitle, title: copy.title,
                         bodyParts: HintText.parts(text, keys: shownKeys, keys2: shownKeys2),
                         keys: shownKeys + shownKeys2, anchor: step == .lazySearch && result != nil ? nil : anchor,
                         windowNumber: window, resumed: resumed, hidden: hidden,
                         stepIndex: stepIndex, stepCount: steps.count + parts - 1,
                         needsAI: (step == .dewAgentSetup || step == .askDew) && !askDewOn, away: away, asks: copy.anchor,
                         rowOpen: rowOpen, needsSidebar: needsSidebar, demo: demo, usesNextButton: usesNext, result: result,
                         setup: step == .dewAgentSetup ? tourSetupCard : nil, offerButton: offer?.button)
  }

  /// The tour is over (finished, skipped, or given up after two launches without a step done): cancel demos, close card,
  /// sweep practice pages cleanly.
  private func endTour() {
    setupOffer = nil
    cancelSearchDemo()
    closeTourRow()
    watchFinaleKeys(false)
    watchResultKeys(false)
    tourPoll?.cancel()
    tourPoll = nil
    clearPracticeToast(always: true)
    if engine.ledger.tour.status == .skipped, skipReceiptApp == nil {
      skipReceiptApp = tour?.app ?? keyApp
    }
    tourStartedSetup = false
    tourOpenedDewAgent = false
    tourSkipsToSetup = false
    setupShownLater = false
    // Onboarding's setup not answered yet (the tour ended before its step, or there with Show it later): its chat is what
    // Dew Agent's panel shows from now on, the panel as it was. Nothing pops up when it's done.
    if let setup = backgroundSetup, !setup.phase.isOver, let services, AppExtras.hints?.hasChat(services) == true {
      AppExtras.hints?.showBackgroundSetup(open: false, in: tour?.app.flatMap { $0.isClosed ? nil : $0 }, services: services)
    }
    // The tick asked for this tour's Set Up with Dew card: ended without an answer (End walkthrough at that card, the
    // silent end), the next tour doesn't ask it.
    defaults.removeObject(forKey: Self.dewAgentSetupKey)
    let run = tour
    tour = nil
    // A slide of the sidebar still to come (`showSidebarForTour`) doesn't: held in place, it goes back past the edge.
    if let app = tourSlideApp {
      app.sidebar.heldInPlace = false
      tourSlideApp = nil
    }
    tourCardNotBefore = 0
    tourAskedFor = false
    tourWaits = false
    tourCard = nil
    lazySearchLine = nil
    tourDoneRow = nil
    cardDoneRow = nil
    clearTourSections()
    sweepPracticePages(clearHome: true)
    // The sidebar stays as it is: the tour opened it docked, the person's own from here on. Only one it opened over the
    // page (a small window, focus mode) and still out there closes again.
    if let run, run.showedSidebar, let app = run.app, !app.isClosed, app.layout.showLeftPanel,
       app.layout.leftPanelFloatingEnabled {
      withAppAnimation(.fastSnap) { app.layout.showLeftPanel = false }
    }
  }

  /// Clears the temporary section drop-zone display on every workspace when leaving `.sidebar` or ending the tour.
  private func clearTourSections() {
    guard let services else { return }
    var cleared = false
    for ws in services.library.workspaces where ws.liveState.showsSections {
      ws.liveState.showsSections = false
      cleared = true
    }
    if cleared {
      for app in services.windows.open { app.refreshDisplayedTabs(immediately: true) }
    }
  }

  /// Sweeps all ephemeral practice pages across open & archived workspaces and cleans up any legacy Playground.
  private func sweepPracticePages(clearHome: Bool = true) {
    guard let services else { return }
    let hadAny = services.actions.hasAnyPracticePages || services.actions.playground != nil
    let cleaned = services.actions.sweepPracticePages(home: home())
    if clearHome, cleaned { defaults.removeObject(forKey: Self.homeKey) }
    guard hadAny else { return }
    for app in services.windows.open { app.refreshDisplayedTabs(immediately: true) }
  }

  /// Legacy Playground cleanup kept for active-tour resumes upgrading from an older build.
  private func putAwayPlayground(clearHome: Bool = true) {
    guard let services else { return }
    let wasThere = services.actions.playground != nil
    guard services.actions.putAwayPlayground(home: home()) else { return }
    if clearHome { defaults.removeObject(forKey: Self.homeKey) }
    guard wasThere else { return }
    for app in services.windows.open { app.refreshDisplayedTabs(immediately: true) }
  }

  // MARK: - For `dew hints` and tests

  var ledger: HintLedger { engine.ledger }
  var openChances: [HintID] { engine.openChances }
  var waitingHint: HintID? { engine.waitingHint }
  var visibleHint: (token: Int, hint: HintID, command: CommandID?, presented: Bool)? { engine.visible }
  var tourStep: TourStep? { engine.ledger.tour.step }

  /// Tests: the pacing the engine runs on (to shorten a wait a test can't sit through).
  var pacing: HintPacing {
    get { engine.pacing }
    set { engine.pacing = newValue }
  }

  /// Checks: Set Up with Dew's tick as stored, and one stored with no tour running (as a build before it went with its
  /// tour could leave it).
  var dewAgentSetupTickForTests: Bool {
    get { dewAgentSetupWanted }
    set { defaults.set(newValue, forKey: Self.dewAgentSetupKey) }
  }

  /// Tests: Tips as on a profile that just finished setup without a tour, with nothing learned or shown yet. Whatever
  /// was up goes, a Playground left over is put away, and the timers only move with `advance` from here on.
  func startOverForTests() {
    guard isEnabled else { return }
    holdsTimers = true
    compact = nil
    footerCard = nil
    contextualRevision &+= 1
    card = nil
    cardShownAt = nil
    lastCardEnding = nil
    cardGoneWork?.cancel()
    tourPoll?.cancel()
    tourPoll = nil
    cancelSearchDemo()
    skipReceiptApp = nil
    if let run = tour, run.showedSidebar, let app = run.app, !app.isClosed { app.layout.showLeftPanel = false }
    tour = nil
    tourAskedFor = false
    tourWaits = false
    tourCard = nil
    lazySearchLine = nil
    tourDoneRow = nil
    cardDoneRow = nil
    rawKeyDown = nil
    commandKey = nil
    for work in timers.values { work.cancel() }
    timers = [:]
    deadlines = [:]
    sidebarRevealWork?.cancel()
    sidebarRevealWork = nil
    anchorRecheckWork?.cancel()
    anchorRecheckWork = nil
    queued = []
    defaults.removeObject(forKey: Self.dewAgentSetupKey)
    engine = HintEngine(ledger: HintLedger())
    // (Without the crucial hints' safety nets: a test that uses Dew for half an hour is offered nothing by itself.)
    engine.pacing.safetyNets = false
    tokenEpoch = Self.newTokenEpoch()
    folderCardPage = nil
    folderCardWorkspace = nil
    lastKeyDown = nil
    lastActivity = nil
    statOverrides = [:]
    flagOverrides = []
    clearTourSections()
    sweepPracticePages(clearHome: true)
    send(.launched(ordinary: true))
    send(.setupFinished(cohort: .fresh, tour: false))
  }

  /// What the engine would be told about the app right now.
  func contextNow() -> HintContext { makeContext(anchors: true) }

  /// The card UI said the card hint is on screen.
  var isCardOnScreen: Bool { card != nil && cardShownAt != nil }

  // MARK: - UI scenarios

  /// UI scenarios only (`HintScenarios`, in a `--ui-scenario` run, where Tips themselves are off): puts a hint's card
  /// up as given, with no chance, pacing or ledger behind it, so a snapshot shows the cards with the catalog's words
  /// whatever the profile has learned. The card UI is answered as for a real one: "Got it!" takes it down, it never
  /// times out, and one given again as `mastered` goes after its ✓. Nil takes it down.
  func showForScenario(card model: HintCardModel?) {
    guard HintChecks.enabled else { return }
    cardGoneWork?.cancel()
    disarm(.cardAnswer)
    if model?.token != card?.token || model?.mastered == true {
      cardShownAt = nil
    }
    folderCardPage = nil
    folderCardWorkspace = nil
    if let model {
      if model.hint == .markDone,
         let targetApp = services?.windows.open.first(where: { $0.window?.windowNumber == model.windowNumber }),
         let active = targetApp.currentWorkspace?.primaryTab, !active.pinned {
        cardDoneRow = active.id
      } else {
        cardDoneRow = nil
      }
      stagingScenarioFolderCard = model.hint == .folder
      setRowTargets(inWindow: model.windowNumber)
      stagingScenarioFolderCard = false
      if model.hint == .folder {
        folderCardPage = HintAnchors.targets[model.windowNumber]?[.folderTarget]
        folderCardWorkspace = services?.windows.open.first { $0.window?.windowNumber == model.windowNumber }?.currentWorkspace?.id
      }
    } else {
      cardDoneRow = nil
    }
    card = model
    if let model, model.mastered { dropMasteredCard(model.token) }
  }

  /// UI scenarios only: the tour's card as given, with no tour running. The scenario sets the stage itself (the
  /// Playground, the window on it); the rows the card points at are found here, as for a real step.
  func showForScenario(tour model: TourCardModel?) {
    guard HintChecks.enabled else { return }
    if let model { setRowTargets(inWindow: model.windowNumber) }
    let doneRow = model.flatMap { $0.step == .done ? HintAnchors.targets[$0.windowNumber]?[.playgroundPageRow] : nil }
    if tourDoneRow != doneRow { tourDoneRow = doneRow }
    tourCard = model
  }

  private func setRowTargets(inWindow number: Int) {
    guard let app = services?.windows.open.first(where: { $0.window?.windowNumber == number }), let window = app.window else { return }
    setRowTargets(for: app, window)
  }

  /// Everything a test or a person debugging wants to see, as JSON-ready values (`dew hints state`).
  func state() -> [String: Any] {
    var out: [String: Any] = ["enabled": isEnabled]
    if let offReason { out["off"] = offReason }
    guard isEnabled else { return out }
    let ledger = engine.ledger
    let context = contextNow()
    func record(_ r: HintRecord) -> [String: Any] {
      var d: [String: Any] = ["shows": r.shows, "laters": r.laters, "hides": r.hides, "keyUses": r.keyUses,
                              "chances": r.chances.count]
      if let retired = r.retired { d["retired"] = retired.rawValue }
      if let notBefore = r.notBefore { d["notBeforeIn"] = Int(notBefore.timeIntervalSince(now)) }
      return d
    }
    var tourState: [String: Any] = ["status": ledger.tour.status.rawValue, "launchesWithoutProgress": ledger.tour.launchesWithoutProgress]
    if let step = ledger.tour.step { tourState["step"] = step.rawValue }
    if let cohort = ledger.tour.cohort { tourState["cohort"] = cohort.rawValue }
    out["tipsOn"] = context.tipsOn
    out["reduceHints"] = context.reduceHints
    out["ledger"] = [
      "setupFinished": ledger.setupFinished, "tour": tourState, "sessions": ledger.sessions, "activeDays": ledger.activeDays,
      "activeSeconds": Int(ledger.activeSeconds), "backoff": ledger.backoff, "unreadStreak": ledger.unreadStreak,
      "impressions": ledger.impressions.count, "totals": ledger.totals, "sessionCounts": ledger.sessionCounts,
      "keyCommands": ledger.keyCommands.count, "records": ledger.records.mapValues(record), "shortcuts": ledger.shortcuts.mapValues(record),
      "stats": ["toursStarted": ledger.stats.toursStarted, "toursCompleted": ledger.stats.toursCompleted,
                "toursSkippedAt": ledger.stats.toursSkippedAt, "outcomes": ledger.stats.outcomes] as [String: Any],
    ] as [String: Any]
    out["openChances"] = engine.openChances.map(\.rawValue)
    if let waiting = engine.waitingHint { out["waiting"] = waiting.rawValue }
    if let visible = engine.visible {
      var d: [String: Any] = ["hint": visible.hint.rawValue, "token": visible.token, "presented": visible.presented,
                              "style": compact != nil ? "compact" : "card"]
      if let command = visible.command { d["command"] = command.rawValue }
      if let card {
        d["title"] = card.title; d["anchor"] = card.anchor.rawValue; d["keys"] = card.keys; d["mastered"] = card.mastered
        d["onScreen"] = cardShownAt != nil
      }
      if let compact { d["surface"] = "footer"; d["title"] = footerCard?.title ?? ""; d["hint"] = compact.hint.rawValue }
      out["visible"] = d
    }
    if let tourCard {
      out["tourCard"] = ["step": tourCard.step.rawValue, "title": tourCard.title, "hidden": tourCard.hidden,
                         "resumed": tourCard.resumed, "anchor": tourCard.anchor?.rawValue ?? "", "keys": tourCard.keys,
                         "stepIndex": tourCard.stepIndex, "stepCount": tourCard.stepCount] as [String: Any]
    }
    if let lastCardEnding { out["lastCardEnding"] = ["token": lastCardEnding.token, "ending": lastCardEnding.ending.rawValue] as [String: Any] }
    if let lazySearchLine { out["lazySearchLine"] = lazySearchLine }
    if let result = tour?.result { out["tourResult"] = ["said": result] as [String: Any] }
    out["busy"] = HintText.names(of: context.busy)
    if let typingReason { out["typing"] = typingReason }
    out["anchors"] = context.visibleAnchors.map(\.rawValue).sorted()
    out["stats"] = Dictionary(uniqueKeysWithValues: context.stats.map { ($0.key.rawValue, $0.value) })
    out["flags"] = context.flags.map(\.rawValue).sorted()
    out["playground"] = services?.actions.playground != nil
    out["clockAhead"] = Int(clockOffset)
    return out
  }
}

// MARK: - What the card UI draws

struct HintCardModel: Equatable, Identifiable {
  var token: Int
  var id: Int { token }
  var hint: HintID
  /// SF Symbol.
  var icon: String
  var title: String
  /// "{keys}" already cut out: see `keys`.
  var body: String
  /// The body split around its keycaps.
  var bodyParts: [HintTextPart]
  /// Keycap strings (`app.keycaps`), empty when none.
  var keys: [String]
  var anchor: HintAnchorID
  /// The main window it belongs to.
  var windowNumber: Int
  /// Just did what it teaches: the UI plays its "going home" exit, then drops it.
  var mastered: Bool
}

struct TourCardModel: Equatable {
  var step: TourStep
  var subtitle: String
  var title: String
  var bodyParts: [HintTextPart]
  var keys: [String]
  /// Nil: centered low over the page (the finale).
  var anchor: HintAnchorID?
  var windowNumber: Int
  /// "Picking up where you left off".
  var resumed: Bool
  /// Hidden for now (a modal or Lazy Search is open, the app isn't in front): keep the model, don't draw.
  var hidden: Bool
  /// 1…3 of 3 (the finale has none: 0).
  var stepIndex: Int
  var stepCount: Int
  /// Set Up with Dew's card with AI off: its button turns AI on.
  var needsAI = false
  /// Hop between them's second half, gone to another workspace: the way back (VoiceOver hears it as a new card).
  var away = false
  /// The control the step's words ask for, before `anchor`'s stand-ins (none while it's out of sight, the column for a
  /// tile scrolled out of it): what VoiceOver hears the card again for (the sidebar's next part, New chat or the prompt).
  var asks: HintAnchorID?
  /// Workspaces step Beat 2 (row open, or column mode): lets VoiceOver announce Beat 2 separately from Beat 1.
  var rowOpen = false
  /// A step in the sidebar with the sidebar closed (or only peeking): the card asks for it back, and its button opens
  /// it (`TourScript.openSidebar`).
  var needsSidebar = false
  /// Show me did the step's first half (the hop there): its one button is Hop back.
  var demo = false
  /// Fallback step where Show me isn't applicable (e.g. Quick shown in another window): main button says "Next".
  var usesNextButton = false
  /// Hidden only while its step gets ready or its control comes into sight (the row opening, the window going to
  /// another workspace), not because something covers it: the card before it holds in place meanwhile
  /// (`HintPresenter.hold`).
  var waiting = false
  /// Workspaces row is actively opening (`.opening`): presenters hold even if the card on screen already carries Beat 2
  /// wording (e.g. a quick close-and-reopen before Beat 1 glides in).
  var waitingForWorkspaceRow = false
  /// The step was just done: what happened, said in place of its instructions until Next (`HintSystem.stepDone`).
  var result: String?
  /// Sort with Dew's card: onboarding's setup that ran during the tour, as it shows it (nil: the card asks for one).
  var setup: TourSetupCard?
  /// The last card's offer from setup (`TourOffer.button`), or nil for none.
  var offerButton: String?
}

/// A hint's sentence and its `{keys}` placeholder, in the shapes its surfaces need.
enum HintText {
  /// The sentence split around its keycaps, control icons, and `**highlighted**` keywords.
  /// `{keys2}` is a second command's keycaps (`TourCopy.command2`: "press ⌘↑ and ⌘↓").
  static func parts(_ text: String, keys: [String], keys2: [String] = []) -> [HintTextPart] {
    let hasMarkup = text.contains("{more}") || text.contains("{done}") || text.contains("**")
    guard (!keys.isEmpty && text.contains("{keys}")) || (!keys2.isEmpty && text.contains("{keys2}")) || hasMarkup else {
      let plain = withoutKeys(text)
      return plain.isEmpty ? [] : [.text(plain)]
    }
    var parts: [HintTextPart] = []
    var rest = text[...]
    func emitText(_ slice: Substring) {
      guard !slice.isEmpty else { return }
      if slice.trimmingCharacters(in: .whitespaces).isEmpty {
        if !parts.isEmpty { parts.append(.text(" ")) }
        return
      }
      parts.append(.text(String(slice)))
    }
    let tokens: [(String, HintTextPart?)] = [("{keys2}", keys2.isEmpty ? nil : .keys(keys2)),
                                              ("{keys}", keys.isEmpty ? nil : .keys(keys)), ("{more}", .icon("more")),
                                              ("{done}", .icon("done"))]
    while true {
      let nextToken = tokens.compactMap { token -> (Range<Substring.Index>, HintTextPart?)? in
        rest.range(of: token.0).map { ($0, token.1) }
      }.min(by: { $0.0.lowerBound < $1.0.lowerBound })
      let nextBold: (open: Range<Substring.Index>, close: Range<Substring.Index>)? = {
        guard let open = rest.range(of: "**"),
              let close = rest[open.upperBound...].range(of: "**") else { return nil }
        return (open, close)
      }()
      let pickBold: Bool = switch (nextToken, nextBold) {
      case (.none, .some): true
      case (.some(let t), .some(let b)): b.open.lowerBound < t.0.lowerBound
      default: false
      }
      if pickBold, let bold = nextBold {
        emitText(rest[..<bold.open.lowerBound])
        let inner = rest[bold.open.upperBound..<bold.close.lowerBound]
        if !inner.isEmpty { parts.append(.emphasis(String(inner))) }
        rest = rest[bold.close.upperBound...]
      } else if let token = nextToken {
        emitText(rest[..<token.0.lowerBound])
        if let part = token.1 { parts.append(part) }
        rest = rest[token.0.upperBound...]
      } else {
        break
      }
    }
    if !rest.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(.text(String(rest))) }
    return parts
  }

  /// The sentence with its placeholders and emphasis markers cut out and gaps closed ("Press and type…").
  static func withoutKeys(_ text: String) -> String {
    var out = HintCatalog.plainText(text).replacingOccurrences(of: "{keys2}", with: "").replacingOccurrences(of: "{keys}", with: "")
      .replacingOccurrences(of: "{more}", with: "⋯").replacingOccurrences(of: "{done}", with: "✓")
    while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
    for mark in [",", ".", ":", ";"] { out = out.replacingOccurrences(of: " \(mark)", with: mark) }
    return out.trimmingCharacters(in: .whitespaces)
  }

  /// What VoiceOver says: the keys spelled as words ("command K").
  static func spoken(_ parts: [HintTextPart]) -> String {
    parts.map { part in
      switch part {
      case .text(let text), .emphasis(let text): return text
      case .keys(let keys): return keys.joined(separator: " ")
      case .icon(let name): return name == "done" ? "check mark" : "More"
      }
    }.joined().trimmingCharacters(in: .whitespaces)
  }

  static func names(of busy: HintBusy) -> [String] {
    let all: [(HintBusy, String)] = [
      (.typing, "typing"), (.pointer, "pointer"), (.modal, "modal"), (.focusMode, "focusMode"), (.miniWindow, "miniWindow"),
      (.privatePage, "privatePage"), (.media, "media"), (.inactive, "inactive"), (.agent, "agent"), (.attention, "attention"),
      (.resizing, "resizing"),
    ]
    return all.filter { busy.contains($0.0) }.map(\.1)
  }
}
