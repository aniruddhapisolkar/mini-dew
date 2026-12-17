import AppKit
import Observation
import DewCore

/// Size reporting for a browser pane container (`BrowserContainerView`, or its app equivalent).
@MainActor
protocol BrowserPaneSizing: AnyObject {
  var currentPageSize: CGSize { get }
}

/// Direct synchronous AppKit pre-first-load cover dismissal: a new tab's cover goes without waiting a frame for an
/// observation.
@MainActor
protocol PreFirstLoadCoverHiding: AnyObject {
  func hidePreFirstLoadCover(for tabID: UUID)
}

/// One browser window's state (one session can have several windows): which workspace it shows, its layout,
/// panels, sidebar, modals and toasts. The services and the model are the app's (`AppServices`), read through
/// properties of the same names, so every window works on the same workspaces and pages. Built by `BrowserWindows` with
/// the window and handed down to its views; commands and model side effects act on the active window's
/// (`BrowserWindows.active`).
@MainActor
@Observable
final class AppState {
  @ObservationIgnored let services: AppServices

  // Services (the app's, shared by every window)
  var engine: any BrowserEngine { services.engine }
  var database: AppDatabase { services.database }
  var session: SessionStore { services.session }
  var history: HistoryStore { services.history }
  var scheduler: ClockScheduler { services.scheduler }
  var defaults: UserDefaults { services.defaults }
  var machineDefaults: UserDefaults { services.machineDefaults }
  var accountData: AccountData? { services.accountData }
  var dataDirectory: URL { services.dataDirectory }
  var library: BrowserLibrary { services.library }
  var preferences: Preferences { services.preferences }
  var tips: Tips { services.tips }
  /// Third-party cookies, default site permissions and "Never" notifications, given to the engine.
  var enginePreferences: EnginePreferences { services.enginePreferences }
  /// Which pages drop the notifications they create ("Notifications — From webpages").
  var notificationMuting: WebNotificationMuting { services.notificationMuting }
  var actions: BrowserActions { services.actions }
  var runtime: TabRuntime { services.runtime }
  var localProjects: LocalProjects { services.localProjects }
  var undoStack: UndoStack { services.undoStack }
  var downloads: DownloadsModel { services.downloads }
  var keyHandlerBox: KeyHandlerBox { services.keyHandlerBox }
  /// In-memory history for the command bar (loaded at `AppServices.start()`, updated per visit).
  var historyIndex: HistoryIndex { services.historyIndex }
  /// Command registry, keyboard pipeline, Lazy Search and command modals (installed by `AppDelegate`).
  var commandSystem: CommandSystem? {
    get { services.commandSystem }
    set { services.commandSystem = newValue }
  }
  /// Extensions UX (`ExtensionsSystem`); the shell hosts its views.
  var extensions: ExtensionsSystem? {
    get { services.extensions }
    set { services.extensions = newValue }
  }
  /// Built-in password manager (`PasswordsSystem`): suggestions over pages, title-bar key button.
  var passwords: PasswordsSystem? {
    get { services.passwords }
    set { services.passwords = newValue }
  }
  /// Dew's backend: account, cloud sync, Dew Agent (installed by `AppDelegate.installBackend`).
  var backend: DewBackend? {
    get { services.backend }
    set { services.backend = newValue }
  }
  /// Live sync (`AppState+Sync.swift`).
  var liveSync: LiveSyncService? {
    get { services.liveSync }
    set { services.liveSync = newValue }
  }
  /// Automatic updates (published builds only; installed by `AppDelegate.startUpdates`).
  var updater: AppUpdater? {
    get { services.updater }
    set { services.updater = newValue }
  }
  /// The downloaded update waiting for a restart ("0.0.4"): the Update ready card under the pages (`UpdateReadyCard`).
  var readyUpdateVersion: String? {
    get { services.readyUpdateVersion }
    set { services.readyUpdateVersion = newValue }
  }
  /// What the Update ready card shows (`ReadyUpdateFlow`).
  var updateCardState: UpdateCardState {
    get { services.updateCardState }
    set { services.updateCardState = newValue }
  }
  /// The Update ready card is in the sidebar's card place: an update is ready, one downloads, or Check for updates
  /// answers there.
  var showsUpdateCard: Bool { readyUpdateVersion != nil || updateCardState != .ready }
  /// Bumped by the recovery code nudge's Not now (`showsRecoveryNudge` reads the account's settings, which aren't observed).
  var recoveryNudgeChanged = 0
  /// Bumped by the encryption nudge's Not now (`showsEncryptionNudge`), as `recoveryNudgeChanged`.
  var encryptionNudgeChanged = 0
  /// The note after the app (or a page) quit unexpectedly in an earlier run (`CrashNoteCard`).
  var crashNote: CrashNote? {
    get { services.crashNote }
    set { services.crashNote = newValue }
  }
  /// The setup after sign-in, in the window's card (`SetupView`; nil once finished / skipped).
  var onboarding: OnboardingSystem? {
    get { services.onboarding }
    set { services.onboarding = newValue }
  }
  /// Tips: the tour and the hints, shared by every window (`HintSystem`).
  var hints: HintSystem? { services.hints }
  /// Signed out → the sign-in card, signed in → setup (still the card), then the browser.
  /// Automation explicitly opts out; account E2E turns this on for the welcome-window tests.
  var enforcesAccountGate: Bool {
    get { services.enforcesAccountGate }
    set { services.enforcesAccountGate = newValue }
  }
  var requiresSignIn: Bool { services.requiresSignIn }
  /// The window is the card: signed out (the sign-in), or setting up after sign-in (`onboarding`).
  var showsWelcomeCard: Bool { requiresSignIn || onboarding != nil }
  /// Runs `body` once the window stands at its frame after the welcome card gave way to the browser
  /// (`MainWindowController.afterCardGivesWay`), else on the next turn.
  func afterWelcomeCardGoes(_ body: @escaping @MainActor () -> Void) {
    if let controller = services.windows?.controller(of: self) {
      controller.afterCardGivesWay(body)
    } else {
      Task { @MainActor in body() }
    }
  }
  /// Setup's hand-off: the card gives way now (`MainWindowController.cardGivesWayNow`).
  func welcomeCardGoesNow() {
    services.windows?.controller(of: self)?.cardGivesWayNow()
  }
  /// The width the window is growing to as the welcome card gives way, nil when it isn't growing.
  var welcomeCardGrowthWidth: CGFloat? { services.windows?.controller(of: self)?.growthTargetWidth }
  /// Hook for the command bar: open "Lazy Search", optionally editing a tab's URL.
  var openCommandBar: (@MainActor (_ request: CommandBarRequest) -> Void)? {
    get { services.openCommandBar }
    set { services.openCommandBar = newValue }
  }

  // This window's
  /// Saved with the window (`BrowserWindows.SavedWindow`): its layout is saved under it (`ShellLayoutStore`).
  let windowID: UUID
  let palette: Palette
  let layout: LayoutState
  let focus: AppFocusState
  let rightPanel: RightPanelState
  /// The private side's objects for this window (`AppExtras`; `dewAgentField` in `Private/`), one per type.
  @ObservationIgnored let extras = ExtrasBag()
  /// This window's shortcuts cheat sheet, kept built after its first showing (`KeptCheatSheet`).
  @ObservationIgnored var keptCheatSheet: KeptCheatSheet?
  let toasts: ToastCenter
  /// The chat composers shown in this window, by view, in its coordinates (top-left origin): its toasts keep clear of
  /// them (`ToastPlacement`, `toastKeepsClear()`). Read only by the toast stack.
  var toastAvoids: [UUID: ToastPlacement.Avoid] = [:]
  let modals: ModalPresenter
  let sidebar: SidebarUIState
  /// "Customize Buttons": the bars' buttons edited in place ("Your buttons").
  let buttonEditing = ButtonEditing()
  @ObservationIgnored private(set) var effects: AppEffects!
  @ObservationIgnored private(set) var dragController: DragController!
  @ObservationIgnored private(set) var edgeReveal: EdgeRevealController!
  @ObservationIgnored private(set) var commandHold: CommandHoldMonitor!
  /// Settings › Advanced › Experimental › "Classic sidebar" off: the row of workspaces under the title.
  @ObservationIgnored private(set) var workspaceRow: WorkspaceRowController!
  /// The player card at the bottom of the sidebar: the page playing that this window isn't showing.
  @ObservationIgnored private(set) var nowPlaying: NowPlayingController!
  /// A site's suggestion as a toast, when that's the style (c1, for the pick).
  @ObservationIgnored private(set) var siteSuggestionToaster: SiteSuggestionToaster!
  @ObservationIgnored private var lastActiveTabID: UUID?
  /// Tracks which page Ask Dew was opened on so `Preferences.autoCollapseAskDew` collapses it when switching pages,
  /// creating a new page or changing workspace.
  @ObservationIgnored private var askDewAutoCollapse = AskDewAutoCollapse()
  /// Web area focus requested by `setKeyboardFocus` that the engine hasn't delivered yet (see `focusedArea`).
  @ObservationIgnored var pendingKeyboardFocus: (area: FocusArea, until: Date)?
  /// The pane a command run from the New Page's own field acts on (`CommandContext.commandPane`), for that run only.
  @ObservationIgnored var commandPane: FocusArea?
  @ObservationIgnored private var lastWorkspaceID: UUID?
  @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?

  /// The workspace this window shows. The active window's is the library's current workspace (`BrowserWindows` keeps
  /// them the same), the one commands and model actions work on; another window keeps its own until it's active again.
  var shownWorkspace: Workspace? {
    didSet { if let left = oldValue, left !== shownWorkspace { noteLeft(left) } }
  }
  /// The workspaces this window showed before, newest first, each once, at most 16: the sidebar's
  /// bottom bar offers the newest one still there (`recentWorkspace`). Dew's own aren't kept: Junk drawer and Agent hub
  /// have buttons there already. Only a change of what this window shows counts, not another window becoming active. A
  /// new window starts with the workspace it was opened from (`startHistory(from:)`). In memory only.
  private(set) var leftWorkspaceIDs: [UUID] = []
  /// The private workspace New Private Window opened this window on (`isPrivateWindowOnItsWorkspace`). In memory only.
  var privateWindowWorkspaceID: UUID?
  /// The favorite this window shows in its main pane (the active window's is the library's `activeFavorite`).
  var activeFavorite: BrowserTab?
  /// The browser window the user works in now (the last one made key): commands, the command bar, extension popups
  /// and model side effects are its.
  var isActiveWindow = false
  /// The window closed (`BrowserWindows.windowWillClose`): it shows nothing any more.
  @ObservationIgnored private(set) var isClosed = false
  /// The window (set by `MainWindowController`).
  @ObservationIgnored weak var window: NSWindow?
  /// The pointer is on this window's Tips card (`HintPresenter`): the card covers the page under it, which gets no
  /// moves meanwhile (`updateMouseShield`).
  @ObservationIgnored var pointerOnHintCard = false
  /// The pointer is on the strip's open drawer: it covers the page under it, which gets no moves meanwhile.
  @ObservationIgnored var pointerOnStripDrawer = false
  /// This window's layer for Catch the Raccoon's raccoons out at the sidebar (`RaccoonLayerView`).
  @ObservationIgnored weak var raccoonLayer: RaccoonLayerView?
  /// Catch the Raccoon is on screen in this window: the window is in the Dark theme while it is, whatever the theme
  /// setting, which is not touched (`updatePalette`).
  var raccoonNight: Bool { raccoonGames > 0 }
  /// The games on screen in this window: counted, since one game's view can appear before another's has gone.
  private var raccoonGames = 0

  func setRaccoonNight(_ on: Bool) {
    let was = raccoonNight
    raccoonGames = max(0, raccoonGames + (on ? 1 : -1))
    if raccoonNight != was { updatePalette() }
  }
  /// The window's command modal layer beside its root (`CommandLayer`); nil with `DEW_COMMAND_LAYER_IN_ROOT=1`.
  @ObservationIgnored weak var commandLayerView: NSView?
  /// Window overlay layers installed independently on demand by `MainWindowController`.
  enum OverlayLayer { case toast, command, modal, raccoon, corner }
  /// Installs a specific deferred window overlay layer synchronously on first use.
  @ObservationIgnored var ensureOverlayLayer: (@MainActor (OverlayLayer) -> Void)?
  /// The live browser panes' containers (`PageCard` sets them): a page's pre-first-load cover, and where a page's
  /// browser view goes.
  @ObservationIgnored weak var mainBrowserContainer: NSView?
  @ObservationIgnored weak var sideBrowserContainer: NSView?
  /// Synchronous flush for AppKit-backed shell views (`UpdateCycle.shared.flush()`) after an engine-driven tab switch.
  @ObservationIgnored var flushShellUpdates: (@MainActor () -> Void)?
  /// Attaches an already-created primary tab's browser view synchronously into the main pane container before
  /// `syncEngineVisibility()` runs, so a tab switch shows its page without a frame's delay.
  @ObservationIgnored var attachPrimaryBrowserImmediately: (@MainActor (BrowserTab) -> Void)?

  // Window state
  var isFullScreen = false
  /// The window is going into or out of its own full screen (`windowWillEnterFullScreen` / `windowWillExitFullScreen`
  /// until that transition ends or fails): a page's video waits for it to know which Space it shows in. One whose last
  /// notice never came (stalled) counts as over after 4 s, so later videos don't wait on it.
  var fullScreenTransitionUnderWay: Bool {
    get { fullScreenTransitionStart.map { ContinuousClock.now - $0 < .seconds(4) } ?? false }
    set { fullScreenTransitionStart = newValue ? .now : nil }
  }
  /// It started and never said it ended: which Space the window is in isn't known (a video waiting on it gives up).
  var fullScreenTransitionStalled: Bool { fullScreenTransitionStart != nil && !fullScreenTransitionUnderWay }
  @ObservationIgnored private var fullScreenTransitionStart: ContinuousClock.Instant?
  /// Windows presenting this window's pages in HTML fullscreen, one per page (see `HTMLFullscreen.swift`).
  var htmlFullscreenWindows: [HTMLFullscreenWindowController] = []
  /// This window's pages the engine's own fullscreen window took (WebKit's), kept while it shows them, shown here or
  /// not any more (the pane went to another page): closing this window ends their fullscreen (`engineFullscreenTabs`).
  @ObservationIgnored var engineFullscreenTabIDs: Set<UUID> = []
  /// Picture in Picture asked from a page's full screen, waiting for the page to leave it (`togglePictureInPicture(of:)`).
  @ObservationIgnored var pictureInPictureAfterFullscreen: (tabID: UUID, request: UUID, task: Task<Void, Never>)?
  var isKeyWindow = true
  /// Mission Control is open and this window shows its overlay: the window's content is lightly blurred under the card
  /// (`MissionControlOverlays`, `MissionControlBlurLayer`).
  var missionControlBlur = false
  /// The sign-in card's first-launch intro, while it plays (`SignInIntro`): nil, the card shows as it is. Ended, the
  /// window takes developer mode's Slow motion if it's set (its clock was left alone for the intro, design rule P4).
  var signInIntro: SignInIntroModel? {
    didSet { if signInIntro == nil, oldValue != nil { services.developer.windowsChanged() } }
  }
  /// The inactive window's dim shows (`WindowDimInCommandLayer`, the root's): the window isn't key, and the first-launch
  /// intro isn't playing. A macOS prompt taking the keyboard mid-intro would otherwise dim the card's whole frame, its
  /// glass and mark with it (seen on a test Mac: 2 of 10 launches under a password prompt); the dim comes in at its end.
  var showsInactiveDim: Bool { !isKeyWindow && signInIntro == nil }
  /// Snapshots and tests: a fixed picture under the Liquid Glass frame instead of the real desktop (`StandInDesktopView`).
  var showsStandInDesktop = false
  /// Snapshots and tests: the main window's frame solid on macOS 26 too, as in full screen (and on macOS 15, where focus
  /// mode and the mini-windows use the old material instead of glass, which this doesn't imitate).
  var forcesSolidFrame = false
  /// The theme picker shows over this window (`ThemePickerPanel`; `showThemePicker()`): color dots on Magic's HSLuv
  /// rails, for the Custom theme, or for one workspace's own colors (`themePickerWorkspaceID`).
  var showsThemePicker = false {
    didSet {
      guard oldValue != showsThemePicker, !showsThemePicker else { return }
      themePickerWorkspaceID = nil
      updatePalette()
      endNamingHandoff()
    }
  }
  /// The workspace whose own colors (`Workspace.theme`) the picker edits (`showWorkspaceThemePicker`); nil: the app's.
  var themePickerWorkspaceID: UUID?
  /// A new workspace whose settings handed their naming to the picker (`openWorkspaceThemePicker(fromSettingsOf:)`):
  /// they open again when it's put away (`endNamingHandoff`).
  @ObservationIgnored var namingHandoffWorkspaceID: UUID?
  @ObservationIgnored var windowWidth: CGFloat = 1200

  /// The private side's values for this window that views follow (`hubSetupPane` in `Private/`), by name.
  var observedExtraValues: [String: Any] = [:]

  /// Debounced (0.1 s) pages shown in the main / side panes (absorbs rapid j/k switching).
  private(set) var displayedPrimaryTab: BrowserTab?
  private(set) var displayedSecondaryTab: BrowserTab?
  @ObservationIgnored private var displayDebounce: Task<Void, Never>?
  /// `displayDebounce` is a next-turn refresh (`refreshDisplayedTabs(nextTurn:)`). The sidebar's list runs it sooner
  /// when the shown page closed (`TabListController.showNextIfShownClosed`).
  @ObservationIgnored private(set) var nextTurnRefreshPending = false
  /// When a next-turn refresh was last asked for: switches closer together than the debounce are a burst (a held j).
  @ObservationIgnored private var lastNextTurnRequest: TimeInterval = 0
  /// The page this window last went to (`AppEffects.didActivate`), until the next refresh applies: a Peek over another
  /// page closes then (`closePeekIfWindowMovedOn`).
  @ObservationIgnored var pageActivatedSinceRefresh: UUID?
  /// A Peek closed because this window moved on, brought back (Undo) once its page shows here (`reopenPeek`): the page,
  /// until when it may still come (its side pane opening), and the reopening.
  @ObservationIgnored private var peekReturning: (sourceID: UUID, until: TimeInterval, reopen: @MainActor () -> Void)?
  /// Page the last `focusDisplayedPage` pass was for: a pass for the same page (not a switch) leaves the keyboard focus
  /// in an extension popup.
  @ObservationIgnored private var focusPassTabID: UUID?
  /// The side page whose cards the person resized the panel over (the divider dragged while it was grown for them): it
  /// isn't grown for them again until its last card goes (`fitSideCard`).
  @ObservationIgnored var sideCardFitDeclined: UUID?
  /// The hub's agent page the person resized the panel over (the divider dragged while it was at its widest for it): it
  /// isn't widened again until the panel closes or shows another page (`fitSideCard`).
  @ObservationIgnored var agentPageFitDeclined: UUID?
  /// The side page whose FedCM account chooser this window gave room to, and the page width it asked for
  /// (`fedcmChooserWantsRoom`, Chromium patch 0059).
  @ObservationIgnored var fedcmChooserRoom: (tabID: UUID, width: CGFloat)?
  /// How much narrower the side page was than the panel when last read (`AppState.sidePageInset`).
  @ObservationIgnored var sidePageInsetSeen: CGFloat?
  /// A pass that found the window not key (a `dew` or agent switch while Dew is behind another app): the page gets the
  /// keyboard focus when the window next becomes key, if nothing else has it then (`windowBecameKey`). A page hidden
  /// with the focus in it hands it to the window (DewBrowser `-setVisible:`), so nothing else would give it back.
  @ObservationIgnored private var focusWhenKey = false

  /// - Parameters:
  ///   - workspace: what the window shows; `activeFavorite` the favorite open in it.
  ///   - windowID: the window's saved id, whose layout it opens with (a new one: none saved, the defaults).
  init(services: AppServices, workspace: Workspace?, activeFavorite: BrowserTab? = nil, windowID: UUID = UUID()) {
    self.services = services
    self.windowID = windowID
    let layoutStore = ShellLayoutStore(defaults: services.defaults, windowID: windowID)
    let preferences = services.preferences
    Palette.writesEqualUpdates = Self.paletteWritesAlways
    // Incognito from the start on a private workspace (`showsIncognito`): the window's views are made before `start()`
    // writes the palette, and a new window draws as it's ordered in, before their observations catch up. Made from a
    // palette that wasn't, ⇧⌘N's window drew the ordinary New Page and chrome first, the incognito look a turn later.
    palette = Palette(setting: preferences.colorScheme, systemIsDark: NSApp.effectiveAppearance.isDark,
                      incognito: workspace?.isPrivate == true)
    layout = LayoutState(store: layoutStore, autoHideTopBar: preferences.enableAutoHideTopBar)
    layout.sidebarPlacement = preferences.sidebarPlacement
    // Dew's own text and sidebar row spacing at the chosen size before anything is drawn (the same size again is nothing):
    // the text at Default on a signed-out welcome screen (`AppServices.shownTextSize`).
    DewType.apply(services.shownTextSize)
    DewSidebarSpacing.apply(preferences.sidebarSpacing)
    focus = AppFocusState(layout: layout, scheduler: services.scheduler)
    let rightPanel = RightPanelState(store: layoutStore, scheduler: services.scheduler)
    // The open's width step right after the commit that carries its first step, not 10 ms later on a timer (`RightPanelOpen`).
    rightPanel.openStepRunner = { action in RightPanelOpen.old ? nil : ScheduledWork.afterCommit(action) }
    self.rightPanel = rightPanel
    toasts = ToastCenter(scheduler: services.scheduler)
    modals = ModalPresenter()
    sidebar = SidebarUIState()
    buttonEditing.owner = self
    shownWorkspace = workspace
    self.activeFavorite = activeFavorite

    toasts.onPost = { [weak self] in self?.ensureOverlayLayer?(.toast) }
    // A corner card (a page's permission, an agent's box) shows in the corner layer, not the modal layer.
    modals.onPresent = { [weak self] corner in self?.ensureOverlayLayer?(corner ? .corner : .modal) }
    modals.onShownChange = { [weak self] showing in self?.shellModalShownChanged(showing) }
    modals.onStackChange = { [weak self] in
      guard let self else { return }
      self.peekQuestionKeyboard.listChanged(self.modals, app: self, window: self.window)
    }

    rightPanel.windowWidthProvider = { [weak self] in self?.windowWidth }
    rightPanel.didOpenStep = { [weak self] in
      self?.showSidePageAtOpenStep()
      self?.fitSideCard()
    }
    rightPanel.temporaryWidthDropped = { [weak self] in self?.sideCardFitDropped() }
    // An entry on Ask Dew is decided, and counted as the person's use when it's theirs, once the panel is open or
    // opening (the turn after: an open's width step comes after its entry), not only when the panel next draws
    // (Dew Agent's panel's hooks), which a window that isn't drawing may not do for a while. Each entry is handled once.
    rightPanel.onAssistantEntry = { [weak self] in
      self?.noteAskDewEntered()
      Task { @MainActor [weak self] in
        guard let self else { return }
        AppExtras.appChat?.assistantEntry(in: self)
      }
    }
    rightPanel.onPanelStateChange = { [weak self] in
      self?.syncCurrentWorkspaceSidePageMemory()
      self?.edgeReveal?.sidePanelChanged()
    }
    anchorAskDewAutoCollapseIfOpen()
    seedWorkspaceSidePageMemoryIfOpen()
    effects = AppEffects(app: self)
    dragController = DragController(app: self)
    edgeReveal = EdgeRevealController(app: self)
    commandHold = CommandHoldMonitor(app: self)
    workspaceRow = WorkspaceRowController(app: self)
    nowPlaying = NowPlayingController(app: self)
    siteSuggestionToaster = SiteSuggestionToaster(app: self)
    // The frame's glass from the start too (`updatePalette` writes it only once started, after the window's views are
    // made): a new window isn't in full screen yet. Without it, a new window's first frame had the frame's opaque fill
    // (incognito's near-black sidebar) and the glass came a turn later.
    palette.glassFrame = frameIsGlass
    // Observe the app, not a Magic-tinted window: its appearance must not feed back into the system input.
    appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
      Task { @MainActor [weak self] in
        self?.palette.updateSystemAppearance(NSApp.effectiveAppearance)
      }
    }
  }

  /// The active window's state (this one with a single window): where commands and app-wide side effects go.
  var activeApp: AppState { services.windows.active ?? self }

  /// Every open window's state (this one alone with a single window).
  var allWindows: [AppState] { services.windows.open }

  /// The workspaces this window's sidebar draws, in order (`SidebarWorkspaces`).
  var drawnWorkspaces: [Workspace] { SidebarWorkspaces.shown(in: library, window: currentWorkspace) }

  /// The bottom bar's recent workspace (left of Junk drawer, with the workspace row on): the workspace this window showed
  /// last that is still open, isn't Dew's own or the tour's Playground and isn't the one it shows. One another window
  /// shows counts too: a click brings that window forward, as its tile in the row does. Nil before
  /// this window has left one or was opened from one (its button stays, disabled).
  var recentWorkspace: Workspace? {
    let current = currentWorkspace
    for id in leftWorkspaceIDs where id != current?.id {
      guard let ws = library.workspaces.first(where: { $0.id == id }), !ws.isBuiltIn, ws.archivedTimestamp == nil else { continue }
      return ws
    }
    return nil
  }

  private func noteLeft(_ workspace: Workspace) {
    guard !workspace.isBuiltIn else { return }
    var ids = leftWorkspaceIDs.filter { $0 != workspace.id }
    ids.insert(workspace.id, at: 0)
    leftWorkspaceIDs = Array(ids.prefix(16))
  }

  /// A window the person opened (File › New Window) starts its list with the workspace `opener` showed, alone: its bottom
  /// bar's first button goes back to where it came from. None when that's one of Dew's own or the one it shows itself;
  /// from then on only what this window shows adds to it.
  func startHistory(from opener: AppState) {
    guard let from = opener.currentWorkspace, library.workspaces.contains(from), !from.isBuiltIn, from.archivedTimestamp == nil,
          from !== currentWorkspace else { return }
    leftWorkspaceIDs = [from.id]
  }

  /// Another open window shows `workspace`: its tile says so, and picking it brings that window forward.
  func isShownInAnotherWindow(_ workspace: Workspace) -> Bool {
    // Every window opened, closed or made active changes the library's list: the tiles follow it.
    guard !library.otherWindowsWorkspaces.isEmpty else { return false }
    return allWindows.contains { $0 !== self && !$0.isClosed && $0.currentWorkspace === workspace }
  }

  /// The window shows its pages (called once it is built).
  /// Set while cold-launching for an external http(s) link so the link's mini-window (or tab) gets exclusive
  /// Chromium UI-thread + renderer startup until it paints, before the main window's restored tab begins loading.
  var deferMainPaneUntilExternalLink = false

  /// Launches the initial view state (`refreshDisplayedTabs`).
  func start() {
    refreshDisplayedTabs(immediately: true)
    AppExtras.appChat?.windowStarted(self)
  }

  /// Whether this window has looked at the hub it opened on (`enterHubIfAway`, in `Private/`).
  @ObservationIgnored var openedOnHubChecked = false

  func shutdown() {
    // (Live sync's state goes with it.)
    session.flushSynchronously()
  }

  /// The window closed: it shows nothing any more (its state lives on while a mini-window it opened is rehomed, and the
  /// first window's for the app's lifetime: `AppDelegate`).
  func windowDidClose() {
    // A drag held while the window closed: its monitor, cursor, edge scroll and preview go with it (the next mouse-up
    // dropped against the closed window's targets). First, while the window still counts as open.
    if sidebar.isDragging { dragController.finish() }
    isClosed = true
    endNamingHandoff()
    siteSuggestionToaster?.stop()
    isActiveWindow = false
    keptCheatSheet = nil
    displayDebounce?.cancel()
    nextTurnRefreshPending = false
    displayedPrimaryTab = nil
    displayedSecondaryTab = nil
    commandHold.uninstall()
    workspaceRow.uninstall()
    nowPlaying.uninstall()
    edgeReveal.uninstall()
  }

  /// "Workspace row" switched: the row closes and its drop frames go (the row is the switcher; the column's frames come
  /// back with it).
  func workspaceRowSettingChanged() {
    // A hold timing now, or a drag laid out for the other sidebar, ends first.
    commandHold.endHolds()
    if sidebar.isDragging { dragController.finish() }
    workspaceRow.resetAll()
    // The "+" keeps its frame: it's its own button's (the column's, or the sidebar's corner one), which clears it when it
    // goes (`unregisterNewWorkspaceButton`). A corner "+" already on screen doesn't move, so it would never register
    // again: setting the setting to the value it already had would leave the button's frame empty.
    var frames = SidebarDropFrames()
    frames.newWorkspaceButton = sidebar.dropFrames.newWorkspaceButton
    frames.newWorkspaceButtonPinned = sidebar.dropFrames.newWorkspaceButtonPinned
    frames.newWorkspaceButtonOwner = sidebar.dropFrames.newWorkspaceButtonOwner
    // So do the bottom bar's workspace buttons (`SidebarBottomWorkspaceButton`), for the same reason; each clears its own
    // when it goes.
    frames.bottomBarWorkspaces = sidebar.dropFrames.bottomBarWorkspaces
    frames.recentWorkspace = sidebar.dropFrames.recentWorkspace
    sidebar.dropFrames = frames
  }

  /// The Window menu, the Dock and Mission Control name the window after its workspace (more windows tell apart).
  func updateWindowTitle() {
    let title = currentWorkspace?.displayTitle ?? "Dew"
    if let window, window.title != title { window.title = title }
  }

  /// The workspace this window shows (the library's current workspace in the active window).
  var currentWorkspace: Workspace? { shownWorkspace }

  /// Page shown in the focused pane (top bar title, shortcuts).
  var focusedTab: BrowserTab? {
    guard let ws = currentWorkspace else { return nil }
    if ws.liveState.focusedOn == .secondary, rightPanel.showing, !rightPanel.showHover, let s = ws.secondaryTab { return s }
    return mainPaneTab
  }

  /// The page of the main pane: the open favorite, else the current workspace's main page.
  var mainPaneTab: BrowserTab? {
    if let favorite = activeFavorite, favorite.favoriteScope != nil, favorite.favoriteScope == currentWorkspace?.favoriteScope { return favorite }
    return currentWorkspace?.primaryTab
  }

  /// The split screen shows the workspace's side page. Not in drag "hover mode" (the panel opened as a drop target
  /// while a main page is dragged): the side content is kept at opacity 0 there, so the side page is neither
  /// displayed nor made visible to the engine for the length of a drag.
  var splitScreenShowsSideTab: Bool {
    rightPanel.showing && !rightPanel.showHover && rightPanel.sideViewType == .sideWebView && currentWorkspace?.secondaryTab != nil
  }

  /// The split screen shows, or is opening to show, the workspace's side page.
  var splitScreenWillShowSideTab: Bool {
    rightPanel.isShowingOrOpening && !rightPanel.showHover && rightPanel.sideViewType == .sideWebView && currentWorkspace?.secondaryTab != nil
  }

  /// A pane of this window draws `tab` by its own rules (`refreshDisplayedTabs`): the main pane (a favorite over it wins),
  /// or the side pane while the split screen shows a page (not Dew Agent or another panel). A mini-window's page handed back
  /// keeps its questions only where it will show.
  func panesWouldShow(_ tab: BrowserTab) -> Bool {
    guard !isClosed else { return false }
    // As `refreshDisplayedTabs`: while the main pane waits for a link from another app, no side page shows either.
    if deferMainPaneUntilExternalLink { return mainPaneTab === tab && tab.liveState.cameFromOtherApp }
    return mainPaneTab === tab || (splitScreenShowsSideTab && currentWorkspace?.secondaryTab === tab)
  }

  // MARK: Swipe chain: the panes wait

  /// A quick chain of workspace swipes is under way: the sidebar
  /// switches at each landing, but the panes keep what they had, under a cover in the landed page's own color,
  /// until the chain settles; then only the last workspace's pages are shown, created and focused. A single swipe never
  /// holds (`WorkspaceRowController` holds only when a new gesture lands a swipe still settling).
  struct PresentationHold: Equatable {
    var generation: Int
    /// The landed workspace's page color (its last sampled top, its theme or background; plain on a private page).
    var cover: RGBA?
    /// The side the panes' color is read from, as it was when the hold began (the panes still show that workspace).
    var focusedSecondary: Bool
    /// The landed panes' backdrops, independent of the pages still displayed under the cover.
    var mainBackdrop: NewPage.Backdrop?
    var sideBackdrop: NewPage.Backdrop?
    /// The pages of every workspace landed on meanwhile (their questions go once the chain moves on).
    var landed: Set<UUID> = []
  }

  /// A swipe landing's own refresh requests (the switch's, its page's, the root view's a moment later) stay held;
  /// any other request for the pages now — a command, a menu, the CLI — ends the hold first.
  @ObservationIgnored private var swipeLandingUntil: CFTimeInterval = 0
  func swipeLanding() { swipeLandingUntil = CACurrentMediaTime() + 0.15 }

  private(set) var presentationHold: PresentationHold?
  /// How the last hold ended: a fade (the chain settled) or at once (a click or key needs the real page now).
  private(set) var presentationRevealFades = true
  @ObservationIgnored private var holdGeneration = 0
  /// Holds started (tests: a single swipe never holds).
  @ObservationIgnored private(set) var presentationHolds = 0
  /// A workspace switched to during a swipe chain opened a New Page whose command bar waits for the chain to settle.
  @ObservationIgnored var pendingNewPageCommandBar = false

  func holdPresentation() {
    guard presentationHold == nil, !isClosed, !requiresSignIn, onboarding == nil else { return }
    holdGeneration += 1
    presentationHolds += 1
    displayDebounce?.cancel()
    nextTurnRefreshPending = false
    var hold = PresentationHold(generation: holdGeneration, cover: holdCover(),
                                focusedSecondary: currentWorkspace?.liveState.focusedOn == .secondary)
    (hold.mainBackdrop, hold.sideBackdrop) = holdBackdrops()
    presentationHold = hold
  }

  /// A swipe landed on the current workspace (each landing of a chain too): a Side page with the keyboard that the split
  /// screen won't show hands it to Main now, as the swipe's preview showed (`PreviewLook`). The engine would move it only
  /// once Main's page shows (`focusDisplayedPage`), which waits for a chain to settle or the window to be key.
  func swipeLanded() {
    if let ws = currentWorkspace, ws.liveState.focusedOn == .secondary, !splitScreenWillShowSideTab {
      ws.liveState.focusedOn = .primary
    }
    holdLanded()
  }

  /// A landing during the hold: the cover takes that workspace's color. (The pages passed through keep their cards:
  /// a page's cards are its own, `PageCards`.)
  func holdLanded() {
    guard var hold = presentationHold, let ws = currentWorkspace else { return }
    let here = Set([ws.primaryTab, ws.secondaryTab].compactMap { $0?.id })
    let left = hold.landed.union([displayedPrimaryTab, displayedSecondaryTab].compactMap { $0?.id }).subtracting(here)
    // A running job's page's held kind goes back to the needs-you list unanswered; the page's other cards
    // stay with it (`PageCards`).
    services.needsYou.holdQuestions(ofPages: left)
    hold.landed.formUnion(here)
    hold.cover = holdCover()
    (hold.mainBackdrop, hold.sideBackdrop) = holdBackdrops()
    if hold != presentationHold { presentationHold = hold }
  }

  /// The chain settled (`fade`), or something needs the real page now (a click, a key: no fade). The final pages are
  /// shown once, from the model as it is now.
  func releasePresentation(fade: Bool) {
    guard presentationHold != nil else { return }
    let openNewPageBar = pendingNewPageCommandBar
    pendingNewPageCommandBar = false
    presentationRevealFades = fade
    presentationHold = nil
    refreshDisplayedTabs(immediately: true)
    if openNewPageBar, currentWorkspace?.primaryTab?.isFreshNewPage == true,
       let env = commandSystem?.env {
      env.dropEmbeddedNewPageSearchIfNotItsPages()
      if env.modals.modal == nil {
        openCommandBar?(CommandBarRequest(mode: .newPage(inSide: false)))
      }
    }
  }

  private func holdCover() -> RGBA? {
    guard let ws = currentWorkspace, !ws.isPrivate else { return nil }
    let tab = ws.liveState.focusedOn == .secondary ? (ws.secondaryTab ?? ws.primaryTab) : ws.primaryTab
    guard let tab, !tab.isNewPage else { return nil }
    let live = tab.liveState
    return live.pageTopColor ?? live.themeColor ?? live.pageBackgroundColor
  }

  /// The cover never borrows artwork from a private workspace. The side only has a landing if it has a page.
  private func holdBackdrops() -> (NewPage.Backdrop?, NewPage.Backdrop?) {
    guard let ws = currentWorkspace, !ws.isPrivate else { return (nil, nil) }
    let main = mainPaneTab
    let live = ws.isAgents && AppExtras.shell?.hubLiveChat(self, over: main?.id) != nil
    return (NewPage.backdrop(for: main, incognito: false, liveChat: live),
            ws.secondaryTab.flatMap { NewPage.backdrop(for: $0, incognito: false) })
  }

  // MARK: Displayed tabs (debounced) + engine visibility

  /// `refreshDisplayedTabs(engineAfterCommit:)` defers as asked (false: in place; perf comparison).
  static var defersEngineUntilCommitted = true

  /// Shows the panes' pages and syncs the engine: `immediately`, on the next main-loop turn (`nextTurn`: a page the user
  /// switched to, with whatever else the same input changed — the focused pane, a split screen opening), or after 100 ms
  /// (background changes, coalesced). The pages are read when it applies: rapid switching shows the last one asked for.
  /// Switches less than 100 ms apart (a held j, a burst of clicks) are debounced as before: the pages passed on the way
  /// aren't shown, so they aren't loaded either.
  func refreshDisplayedTabs(immediately: Bool = false, nextTurn: Bool = false, engineAfterCommit: Bool = false) {
    autoCollapseAskDewIfNeeded()
    noteActiveTabChange()
    // A swipe chain holds the panes: nothing is shown, created or focused until it settles (`releasePresentation`).
    // A request that isn't the landings' own and wants the pages now ends the hold (it shows the pages at once).
    if presentationHold != nil, !isClosed {
      if (immediately || nextTurn) && CACurrentMediaTime() > swipeLandingUntil {
        releasePresentation(fade: false)
      } else {
        SwitchCost.count("refresh.held")
      }
      return
    }
    var nextTurn = nextTurn
    if nextTurn {
      let now = ProcessInfo.processInfo.systemUptime
      if now - lastNextTurnRequest < 0.1 { nextTurn = false }
      lastNextTurnRequest = now
    }
    // A next-turn refresh is due: it shows the latest pages, sooner than a debounced one asked meanwhile would (each
    // switch is also seen by `DisplayedTabsTriggers` and the action that made it).
    if !immediately, !nextTurn, nextTurnRefreshPending { return }
    displayDebounce?.cancel()
    nextTurnRefreshPending = false
    SwitchCost.count(immediately ? "refresh.ask.immediate" : nextTurn ? "refresh.ask.nextTurn" : "refresh.ask.debounced")
    let apply: @MainActor () -> Void = { [weak self] in
      guard let self else { return }
      // `DEW_NEWPAGE_OLD=1`'s click: the pane waits for the commit that shows the bar (`NewPageOldArm`).
      if NewPageOldArm.holdsRefresh() { return }
      let timing = SwitchCost.start("refresh.apply")
      defer { timing.finish() }
      guard !self.isClosed else {
        self.services.windows.syncVisibility()
        return
      }
      let ws = self.currentWorkspace
      // Observation notifies on every write: re-writing the same tabs re-rendered the panes on every refresh
      // (e.g. twice per sidebar drag, when the split-screen drop target opens and closes).
      // The side card sliding out (⌘→ closing, `SideCardHost`) keeps the page it shows until it has gone past the window's
      // edge: let go after the close's 100 ms debounce, it left the card with part of its slide still to go.
      let rawPrimary = self.mainPaneTab
      let primary = (self.deferMainPaneUntilExternalLink && rawPrimary?.liveState.cameFromOtherApp != true) ? nil : rawPrimary
      let secondary = self.deferMainPaneUntilExternalLink
        ? nil
        : (self.splitScreenShowsSideTab ? ws?.secondaryTab : self.sideCardSlidingOut ? self.displayedSecondaryTab : nil)
      let left = Set([self.displayedPrimaryTab, self.displayedSecondaryTab].compactMap { $0?.id })
        .subtracting([primary, secondary].compactMap { $0?.id })
      let primaryChanged = self.displayedPrimaryTab !== primary
      if primaryChanged || self.displayedSecondaryTab !== secondary { SwitchCost.count("refresh.changedPanes") }
      // Read here, after a held refresh returned above: a switch it held is still this one's.
      let activated = self.pageActivatedSinceRefresh
      self.pageActivatedSinceRefresh = nil
      let peekClosed = self.closePeekIfWindowMovedOn(left: left, primaryChanged: primaryChanged, activated: activated)
      // A thread's chat a pane stops drawing: a quoted passage in it holds a screenshot off a moment longer, as the
      // panel's does when it closes (`CommandLineExtras.quotesReading(in:)`).
      let keptThreads = Set([primary, secondary].compactMap { DewPage.agentThreadID($0?.url) })
      let leftThreads = Set([self.displayedPrimaryTab, self.displayedSecondaryTab].compactMap { DewPage.agentThreadID($0?.url) })
        .subtracting(keptThreads)
      if !leftThreads.isEmpty { AppExtras.appChat?.panesLeft(leftThreads, in: self) }
      if primaryChanged { self.displayedPrimaryTab = primary }
      if self.displayedSecondaryTab !== secondary { self.displayedSecondaryTab = secondary }
      self.bringBackReturningPeek(activated: activated)
      // The Peek going gives the keyboard back to the page it was opened from: the page gone to takes it, as it does
      // without a Peek, when it's a pane's page already (a new main page takes it with the switch). Next turn, once the
      // Peek's card has gone.
      if peekClosed, let activated {
        let pane: FocusArea? = self.displayedSecondaryTab?.id == activated ? .secondary
          : !primaryChanged && self.displayedPrimaryTab?.id == activated ? .primary : nil
        if let pane {
          Task { @MainActor [weak self] in
            guard let self, (pane == .secondary ? self.displayedSecondaryTab : self.displayedPrimaryTab)?.id == activated else { return }
            self.setKeyboardFocus(pane)
          }
        }
      }
      if primary?.dewPage == .catchTheRaccoon || secondary?.dewPage == .catchTheRaccoon {
        self.ensureOverlayLayer?(.raccoon)
      }
      let hadPrimaryBrowser = primary.map { self.runtime.browser(for: $0) != nil } ?? false
      let deferTabHide = primaryChanged && !left.isEmpty && self.isActiveWindow
        && !(engineAfterCommit && Self.defersEngineUntilCommitted)
        && (hadPrimaryBrowser || primary.map { self.runtime.hasWarmSpare(for: $0) } == true)
        && primary.map {
          !$0.isNewPage && $0.dewPage == nil && !$0.liveState.pendingDeletion
            && !$0.liveState.isDiscarded && !$0.liveState.isCrashed
            && $0.liveState.loadError == nil
            && $0.liveState.trouble == nil && $0.liveState.comeback == nil
            && $0.liveState.miniWindowID == nil && !$0.liveState.inFullscreenWindow
            && ($0.workspace.map { self.library.workspaces.contains($0) } ?? true)
        } == true
      if primaryChanged, let primary, !self.requiresSignIn, self.onboarding == nil, self.presentationHold == nil {
        // Release firstResponder from outgoing pages before BrowserContainerView detaches their host views,
        // avoiding AppKit's whole-window nextValidKeyView search and preventing focus from landing on an NSTextView.
        if !left.isEmpty { self.releaseKeysFromPagesLeftBehind() }
        if hadPrimaryBrowser { self.attachPrimaryBrowserImmediately?(primary) }
      }
      // A page's cards (its pop-up, its questions, its alerts) go and come back with it, wherever it shows (`PageCards`):
      // nothing to move here, and its page's hover was set with them. A running job's page's held kind goes back to the
      // needs-you list unanswered.
      if !left.isEmpty { self.services.needsYou.holdQuestions(ofPages: left) }
      // A held question whose page shows now becomes its page's card; a chat's ask whose chat shows now goes (`NeedsYou`).
      self.services.needsYou.panesChanged()
      // A side page's card wider than its pane grows the panel for now, and the page shown there now may have none
      // (`fitSideCard`).
      self.fitSideCard()
      if engineAfterCommit, Self.defersEngineUntilCommitted {
        self.syncEngineVisibilityAfterCommit()
      } else {
        self.syncEngineVisibility(deferHide: deferTabHide)
        if primaryChanged, let primary, !hadPrimaryBrowser, !self.isClosed, self.displayedPrimaryTab === primary,
           !self.requiresSignIn, self.onboarding == nil, self.presentationHold == nil,
           self.runtime.browser(for: primary)?.view.superview !== self.mainBrowserContainer {
          self.attachPrimaryBrowserImmediately?(primary)
        }
      }
    }
    if immediately {
      apply()
      return
    }
    if nextTurn {
      nextTurnRefreshPending = true
      displayDebounce = Task { @MainActor [weak self] in
        guard !Task.isCancelled, let self else { return }
        self.nextTurnRefreshPending = false
        apply()
      }
      return
    }
    displayDebounce = Task { @MainActor in
      do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      apply()
    }
  }

  /// A Peek doesn't stay over another page (it would take the window's clicks and keys from it): this window going to
  /// another page closes it, as a click beside it does, with "Peek closed" and Undo, shown here (it may not be the active
  /// window). Another page gone to (⌃Tab, ⌘1-9, a workspace, a side page — or an agent or `dew` moving the window on:
  /// `activated`), the main page changed (⌘T's New Page), or the Peek's page gone from the panes. Not the split opening
  /// or closing around the same pages (nothing gone to), nor a Peek whose page only comes into a pane now (Undo brought
  /// it back: it wasn't over it yet). A mini-window's Peek isn't this window's (nothing switches under it).
  @discardableResult
  private func closePeekIfWindowMovedOn(left: Set<UUID>, primaryChanged: Bool, activated: UUID?) -> Bool {
    guard let peek = cards.windowPeek else { return false }
    let source = peek.sourceID
    let wasShown = displayedPrimaryTab?.id == source || displayedSecondaryTab?.id == source
    guard wasShown, left.contains(source) || primaryChanged || (activated != nil && activated != source) else { return false }
    // Its page closed: its Peek goes with it, with no Undo (`PageCards.pageClosed`).
    guard library.tab(withID: source)?.liveState.pendingDeletion != true else { return false }
    modals.dismissPopup(browserID: peek.handle.id)
    runtime.closePeek(peek.handle) { [weak self] toast in self?.effects.present(toast: toast) }
    updateMouseShield()
    return true
  }

  /// Undo of a Peek closed because this window moved on (`closePeekIfWindowMovedOn`), once it went back to `source`
  /// and showed its pages: the Peek comes back over `source` now if a pane shows it, else when its side pane, still
  /// opening, does (`bringBackReturningPeek`).
  func reopenPeek(over source: BrowserTab, _ reopen: @escaping @MainActor () -> Void) {
    peekReturning = nil
    if displayedPrimaryTab === source || displayedSecondaryTab === source { return reopen() }
    // Only a side page can still be on its way here: its pane opens a step later (`RightPanelState.openStepDelay`).
    guard rightPanel.isShowingOrOpening else { return }
    peekReturning = (source.id, ProcessInfo.processInfo.systemUptime + Self.peekReturnWait, reopen)
  }

  /// How long a Peek brought back waits for its side page's pane: well past the pane's open step.
  static let peekReturnWait: TimeInterval = 1

  /// A Peek brought back (`reopenPeek`) opens once its page shows; it's dropped if another page was gone to first, the
  /// page went, the pane's open was called off or it didn't come in time.
  private func bringBackReturningPeek(activated: UUID?) {
    guard let returning = peekReturning else { return }
    // Too late (no refresh came while it waited): it never comes back unasked, when the page shows later on.
    guard ProcessInfo.processInfo.systemUptime <= returning.until else { peekReturning = nil; return }
    // Another page gone to first, even one this refresh shows beside it: the window moved on again.
    guard activated == nil || activated == returning.sourceID else { peekReturning = nil; return }
    if displayedPrimaryTab?.id == returning.sourceID || displayedSecondaryTab?.id == returning.sourceID {
      peekReturning = nil
      return returning.reopen()
    }
    let pageGone = library.tab(withID: returning.sourceID).map { $0.liveState.pendingDeletion } ?? true
    if pageGone || !rightPanel.isShowingOrOpening { peekReturning = nil }
  }

  /// `DEW_SIDE_PAGE_DEBOUNCE=1` (read once): the side pane's refreshes wait the 100 ms debounce as before (perf
  /// comparison).
  static let sidePaneDebounces = ProcessInfo.processInfo.environment["DEW_SIDE_PAGE_DEBOUNCE"] == "1"
  /// A side-pane refresh was asked for in drag "hover mode" and none since it ended.
  @ObservationIgnored private var sideHoverSeen = false
  /// The side card is sliding out (`SideCardHostView`): the side pane's refresh keeps its page until it has gone, then
  /// lets it go (`sideCardSlidOut`).
  @ObservationIgnored private(set) var sideCardSlidingOut = false

  /// The side card started sliding out (`true`) or has gone or come back (`false`): its page is kept while it slides,
  /// and the side pane is refreshed once the slide is over.
  func sideCardSliding(out: Bool) {
    guard out != sideCardSlidingOut else { return }
    sideCardSlidingOut = out
    // The slide is over: the page it kept is let go on the next turn (not the close's 100 ms debounce, and not from the
    // side card's layout pass or commit that says so). Turned back (the card shown again, never gone past the edge), a side
    // page that left the workspace while it slid goes too; one still there stays.
    if !out { Task { @MainActor [weak self] in self?.refreshDisplayedTabs(nextTurn: true) } }
    // Over (gone past the edge, or opened again on its way): an extension popup that left this window's panel lets its
    // side view go back now.
    if !out { extensions?.endLeavingSide(from: self) }
  }
  /// When the first side-pane refresh after a hover mode was asked for (system uptime).
  @ObservationIgnored private var sideHoverEndedAt: TimeInterval = -1

  /// The split screen's side page or side view opened or changed (`DisplayedTabsTriggers`): shown on the next main-loop
  /// turn, with the focus and the engine (the first key typed reaches the side page), not 100 ms later.
  /// Requests under 0.1 s apart are still debounced (`refreshDisplayedTabs(nextTurn:)`), and drag "hover mode" keeps the
  /// debounce: the drop target opening and closing during a drag, and the requests of its end (0.1 s), as before.
  /// Only while the panel is showing: a close keeps the debounce (the page stays in the card as it slides shut, as
  /// before), and so does a request during the open's 10 ms step (`toggleSplitScreen` setting the side view type first),
  /// so the `showing` change that follows gets the next turn rather than the burst rule.
  func refreshSidePane() {
    let now = ProcessInfo.processInfo.systemUptime
    if rightPanel.showHover {
      sideHoverSeen = true
    } else if sideHoverSeen {
      sideHoverSeen = false
      sideHoverEndedAt = now
    }
    let nearHover = rightPanel.showHover || now - sideHoverEndedAt < 0.1
    // The open's own `showing` change, its side page already shown at the width step (`showSidePageAtOpenStep`):
    // nothing left to show.
    if sidePageShownAtOpenStep {
      sidePageShownAtOpenStep = false
      if !nearHover, rightPanel.showing, displayedSecondaryTab != nil, displayedSecondaryTab === currentWorkspace?.secondaryTab,
         splitScreenShowsSideTab { return }
    }
    refreshDisplayedTabs(nextTurn: !Self.sidePaneDebounces && !nearHover && rightPanel.showing)
  }

  /// `DEW_SPLIT_OLD=1` (read at each open): the side page comes with the refresh after the open, as before (perf
  /// comparison).
  static var splitOpensOld: Bool { ProcessInfo.processInfo.environment["DEW_SPLIT_OLD"] == "1" }
  /// The last open step showed the side page; its `showing` change has nothing left to refresh (`refreshSidePane`).
  @ObservationIgnored private var sidePageShownAtOpenStep = false

  /// The right panel's open has just set its width (`RightPanelState.didOpenStep`), before the side card is drawn:
  /// opening on the split screen's side page, the page goes into the card in this same pass. The card is made once, as
  /// the page's card (its band, its row in the top bar), instead of first as the side views' Home on glass, taken out a
  /// turn later (100 ms before it) for the page's. Nothing else changes: the same pages are shown, the engine's
  /// visibility, activation and focus come right after this pass's commit, as a ⌘T's do (`engineAfterCommit`). Not
  /// during a swipe chain (it holds the panes) or drag "hover mode" (no side page shown), and only when the panel
  /// opens: a side view, or a side page already shown, is left as it is.
  func showSidePageAtOpenStep() {
    sidePageShownAtOpenStep = false
    guard !Self.splitOpensOld, !isClosed, presentationHold == nil, splitScreenShowsSideTab,
          let side = currentWorkspace?.secondaryTab, displayedSecondaryTab !== side else { return }
    refreshDisplayedTabs(immediately: true, engineAfterCommit: true)
    sidePageShownAtOpenStep = displayedSecondaryTab === side
  }

  /// Tab-change notifications follow the model at once (not the 100 ms display debounce): a key pressed right after
  /// switching (e.g. one opening an extension's popup) must not be undone by a late "active tab changed". The active
  /// window's only: the extensions are about its page.
  func noteActiveTabChange() {
    guard isActiveWindow, focusedTab?.id != lastActiveTabID else { return }
    lastActiveTabID = focusedTab?.id
    extensions?.activeTabDidChange()
  }

  /// Current `(workspaceID, mainPaneTabID)` context for `AskDewAutoCollapse`.
  var askDewAutoCollapseContext: AskDewAutoCollapse.Context {
    .init(workspaceID: currentWorkspace?.id, pageID: mainPaneTab?.id)
  }

  /// Something keeps Ask Dew open across a page or workspace switch (welcome card, tour automation, Dew Agent's own
  /// tool call, active voice recording for Ask Dew, or Set Up with Dew).
  var holdsAskDewOpen: Bool {
    showsWelcomeCard
      || actions.hints.isAutomated
      || DewCommands.isDewAgentCall
      || AppExtras.appChat?.holdsAskDewPanelOpen(in: self) == true
  }

  /// Seeds per-workspace side-page memory at window creation when a restored window starts with its loose side page open.
  private func seedWorkspaceSidePageMemoryIfOpen() {
    guard let ws = currentWorkspace, rightPanel.isShowingOrOpening, !rightPanel.showHover,
          rightPanel.sideViewType == .sideWebView, ws.secondaryTab != nil, !actions.isShowingAttachedPair(ws)
    else { return }
    actions.sidePageMemory.setOpen(true, for: ws)
  }

  /// Keeps the current workspace's loose side-page memory in sync with direct right-panel opens and closes (shortcuts,
  /// top-bar button, divider drags). An open non-split tool panel (Ask Dew, Downloads, Extensions, Cheat Sheet, modal)
  /// leaves the workspace's remembered side-page state untouched while covering it; once the panel is closed while
  /// viewing this workspace, the workspace is viewed with no side page open so its remembered state becomes false.
  private func syncCurrentWorkspaceSidePageMemory() {
    guard !actions.suppressesSidePageMemorySync, let ws = currentWorkspace, !rightPanel.showHover,
          !actions.isShowingAttachedPair(ws)
    else { return }
    if rightPanel.isShowingOrOpening {
      if rightPanel.sideViewType == .sideWebView, ws.secondaryTab != nil {
        actions.sidePageMemory.setOpen(true, for: ws)
      } else if rightPanel.sideViewType == .home {
        actions.sidePageMemory.setOpen(false, for: ws)
      }
    } else {
      actions.sidePageMemory.setOpen(false, for: ws)
    }
  }

  private func noteAskDewEntered() {
    askDewAutoCollapse.anchor(on: askDewAutoCollapseContext)
  }

  func anchorAskDewAutoCollapseIfOpen() {
    if (rightPanel.isShowingOrOpening && rightPanel.sideViewType == .assistant)
      || rightPanel.extensionReturnsToAssistant {
      askDewAutoCollapse.anchor(on: askDewAutoCollapseContext)
    }
  }

  /// Collapses the Ask Dew right panel synchronously when the window moves to another page or workspace while
  /// Settings › AI › "Auto-collapse Ask Dew" is on.
  func autoCollapseAskDewIfNeeded() {
    switch askDewAutoCollapse.evaluate(
      context: askDewAutoCollapseContext,
      panelOnAssistant: rightPanel.isShowingOrOpening && rightPanel.sideViewType == .assistant,
      extensionReturnsToAssistant: rightPanel.extensionReturnsToAssistant,
      enabled: preferences.autoCollapseAskDew,
      heldOpen: holdsAskDewOpen
    ) {
    case .none:
      break
    case .collapsePanel:
      rightPanel.showing = false
      AppExtras.appChat?.askDewPanelCollapsed(in: self)
    case .collapseExtensionReturn:
      rightPanel.collapseAssistantReturn()
    }
  }

  /// A `syncEngineVisibilityAfterCommit` observer is waiting: one sync covers the refreshes of that pass.
  private var engineSyncAfterCommitPending = false

  /// `syncEngineVisibility` after the main run loop's Core Animation commit (its observer, at order 2,000,000 on these
  /// activities, as observed; not a documented guarantee): the frame with the new state is committed first. Perf
  /// (E2E captures) is what shows it reaching the screen sooner.
  private func syncEngineVisibilityAfterCommit() {
    guard !engineSyncAfterCommitPending else { return }
    engineSyncAfterCommitPending = true
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    let observer = CFRunLoopObserverCreateWithHandler(nil, activities, false, 2_000_001) { [weak self] _, _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.engineSyncAfterCommitPending = false
        guard !self.isClosed else { return }
        self.syncEngineVisibility()
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
  }

  /// `DEW_SWITCH_SYNC_SAME_TURN=1` (read once): a workspace switch hides the pages left behind in its own turn, as
  /// before (perf comparison). Also on with `DEW_SIDE_PAGE_DEBOUNCE=1`: a switch turned off turns off the later ones of
  /// its lane.
  static let switchSyncSameTurn = ProcessInfo.processInfo.environment["DEW_SWITCH_SYNC_SAME_TURN"] == "1" || sidePaneDebounces

  /// `DEW_TOASTS_IN_ROOT=1` (read once): the main window's toast stack is drawn in the root view as before, not in its
  /// own layer (`ToastLayer`), and a download's toast takes every progress tick, not at most 4 a second (perf
  /// comparison). Also on with `DEW_SWITCH_SYNC_SAME_TURN=1` or `DEW_SIDE_PAGE_DEBOUNCE=1`.
  static let toastsInRoot = ProcessInfo.processInfo.environment["DEW_TOASTS_IN_ROOT"] == "1" || switchSyncSameTurn

  /// `DEW_COMMAND_LAYER_IN_ROOT=1` (read once): the main window's command modals (⌘K, Lazy Search, the ⌘T card) and the
  /// inactive window's dim are drawn in the root view as before, the modals in a hosting view a representable makes
  /// (`CommandModalLayerHost`), not in the layer the window's controller puts beside the root (`CommandLayer`) (perf
  /// comparison). Also on with `DEW_TOASTS_IN_ROOT=1` and the switches that turn it on: the toasts' layer must stay
  /// above this one.
  static let commandLayerInRoot = ProcessInfo.processInfo.environment["DEW_COMMAND_LAYER_IN_ROOT"] == "1" || toastsInRoot

  /// `DEW_ROOT_ANIMATIONS_WHOLE=1` (read once): the shell's animations sit on the whole root view as before
  /// (`ShellAnimations`): a key-window change animates the whole root on its 0.2 s curve, not only the dim layer, the
  /// custom stoplights and the toast layer (perf comparison). Also on with `DEW_TOASTS_IN_ROOT=1` and the switches below
  /// it.
  static let rootAnimationsWhole = ProcessInfo.processInfo.environment["DEW_ROOT_ANIMATIONS_WHOLE"] == "1" || toastsInRoot

  /// `DEW_DROP_FRAMES_ALWAYS=1` (read once): the workspace column's drop targets (its tiles, its "+", its visible part)
  /// follow every layout and scroll as before, not only during a drag that can use them (`SidebarUIState.dropFramesLive`;
  /// perf comparison). Also on with `DEW_ROOT_ANIMATIONS_WHOLE=1` and the switches below it.
  static let dropFramesAlways = ProcessInfo.processInfo.environment["DEW_DROP_FRAMES_ALWAYS"] == "1" || rootAnimationsWhole

  /// `DEW_PEEK_IN_ROOT=1` (read once): Peek, the pages' questions and pop-ups (`ModalLayer`) are drawn in the root view as
  /// before, not in their own layer (`ModalLayer.install`; perf comparison). Also on with `DEW_DROP_FRAMES_ALWAYS=1` and
  /// the switches below it, and with `DEW_COMMAND_LAYER_IN_ROOT=1`: the command layer must stay above this one.
  static let peekInRoot = ProcessInfo.processInfo.environment["DEW_PEEK_IN_ROOT"] == "1" || dropFramesAlways || commandLayerInRoot

  /// `DEW_PALETTE_WRITE_ALWAYS=1` (read once): every palette update writes its inputs and outputs as before, even when
  /// they come out the same as the current ones (`Palette.writesEqualUpdates`; perf comparison). Also on with
  /// `DEW_PEEK_IN_ROOT=1` and the switches below it.
  static let paletteWritesAlways = ProcessInfo.processInfo.environment["DEW_PALETTE_WRITE_ALWAYS"] == "1" || peekInRoot

  /// `DEW_RETHEME_IN_ROOT=1` (read once): the root view reads the window's light or dark look in its own body as before,
  /// not in a modifier of its own (`RootColorScheme`), so a page color that turns the window light or dark re-runs the
  /// whole shell's body (for a perf comparison: a dark-to-light change in the middle of a load).
  static let rethemeInRoot = ProcessInfo.processInfo.environment["DEW_RETHEME_IN_ROOT"] == "1"

  /// A workspace switch showed its pages in its turn; hiding the pages left behind waits for the window's commit
  /// (`finishSwitchAfterCommit`). Every engine sync until then only shows.
  @ObservationIgnored private var switchFinishPending = false

  func syncEngineVisibility(deferHide: Bool = false) {
    // Held by a swipe chain: an engine sync already on its way (after a commit, a fullscreen change) waits for the
    // release, which syncs again (no page activated, notified or focused meanwhile).
    guard presentationHold == nil else { return }
    // A workspace switch or loaded page-to-page switch keeps what's drawn in its turn: the new
    // pages are shown, activated and colored, the extensions told, and the focus pass starts, as before; hiding the
    // pages left behind (`setVisible(false)` on every hidden page) waits for the window's commit. The root's own
    // refresh of the same switch (`DisplayedTabsTriggers`) comes before that commit: it only shows too.
    let showOnly = !Self.switchSyncSameTurn && !requiresSignIn && onboarding == nil && !isClosed
      && (switchFinishPending || (isActiveWindow && (deferHide || (lastWorkspaceID != nil && currentWorkspace?.id != lastWorkspaceID))))
    // Every window's pages and the mini-windows' are on screen (`BrowserWindows.syncVisibility`).
    SwitchCost.measure("engine.syncVisibility") { services.windows.syncVisibility(hidingOthers: !showOnly) }
    guard !requiresSignIn, onboarding == nil, !isClosed else { return }
    if showOnly {
      releaseKeysFromPagesLeftBehind()
      finishSwitchAfterCommit()
    }
    SwitchCost.measure("engine.activate") { activateFocusedPage() }
    // In the turn: a key queued behind the switch (one opening an extension's popup) isn't undone by a late notice.
    noteWorkspaceChange()
    SwitchCost.measure("palette.update") { updatePalette() }
    updateMouseShield()
    focusDisplayedPage()
  }

  /// The active window shows another workspace: the extensions are told (not for the first one it shows).
  private func noteWorkspaceChange() {
    guard isActiveWindow, currentWorkspace?.id != lastWorkspaceID else { return }
    let first = lastWorkspaceID == nil
    lastWorkspaceID = currentWorkspace?.id
    if !first { SwitchCost.measure("extensions.workspaceDidChange") { extensions?.workspaceDidChange() } }
  }

  /// A switch's show-only turn leaves the page left behind on screen until the commit, and with it the keyboard: a key
  /// already queued behind the switch would reach it. The window takes the keyboard now, as that page's hide does
  /// (`DewBrowser -setVisible:`); the new page gets it in the focus pass, at the end of this refresh.
  private func releaseKeysFromPagesLeftBehind() {
    guard let window, let responder = window.firstResponder as? NSView else { return }
    let shown = Set(windowVisibleTabs.map(\.id))
    for id in runtime.visibleTabIDs where !shown.contains(id) {
      guard let page = runtime.browser(forTabID: id)?.view, responder.isDescendant(of: page) else { continue }
      window.makeFirstResponder(nil)
      return
    }
  }

  /// A switch's turn showed its pages: after the window's commit, with the observer ⌘T's engine sync uses
  /// (`syncEngineVisibilityAfterCommit`, order 2,000,001 at `beforeWaiting`/`exit`, in the same run-loop pass, before
  /// the main thread waits for the next event), the pages left behind are hidden. The activation, the extensions'
  /// notice and the focus pass stay the turn's, and the page left behind lost the keyboard in it
  /// (`releaseKeysFromPagesLeftBehind`). The sidebar's hover reconcile of the switch (`TabListController`'s rebuild,
  /// queued with `DispatchQueue.main.async`) runs in a later pass, still after it.
  private func finishSwitchAfterCommit() {
    guard !switchFinishPending else { return }
    switchFinishPending = true
    SwitchCost.count("switch.hideAfterCommit")
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    let observer = CFRunLoopObserverCreateWithHandler(nil, activities, false, 2_000_001) { [weak self] _, _ in
      MainActor.assumeIsolated {
        guard let self, self.switchFinishPending else { return }
        self.switchFinishPending = false
        // Closed meanwhile: its pages are no one's (`windowVisibleTabs` is empty), hidden by the full sync.
        guard !self.isClosed else {
          self.services.windows.syncVisibility()
          return
        }
        // Held by a swipe chain since: the release syncs in full, as it does today.
        guard self.presentationHold == nil else { return }
        SwitchCost.measure("engine.syncVisibility.afterCommit") { self.services.windows.syncVisibility() }
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    // Added inside a `beforeWaiting` callout, it would miss this pass and wait for the next event: wake the loop.
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  /// The pages this window has on screen: its panes' (not those popped out or in their fullscreen window), and those
  /// in its HTML fullscreen windows.
  var windowVisibleTabs: [BrowserTab] {
    guard !isClosed else { return [] }
    let fullscreen = htmlFullscreenTabs
    // Not a page of a workspace that just went away (archived elsewhere, a cloud session): `BrowserWindows` gives the
    // window another one at once.
    return fullscreen + [displayedPrimaryTab, displayedSecondaryTab].compactMap { $0 }.filter { tab in
      tab.liveState.miniWindowID == nil && !fullscreen.contains { $0 === tab }
        && (tab.workspace.map { library.workspaces.contains($0) } ?? true)
    }
  }

  /// The active window's focused page is the active tab (Chrome's, for extensions); others only show theirs. While a
  /// mini-window is in focus its page is (`MiniWindowController.windowDidBecomeKey`), or Bitwarden would offer the main
  /// window's page's logins in a link's mini-window. Each Dew page is a Chrome window of its own, and Chrome's
  /// "current window" is the one `activate()` last made its last active one. In focus: the key mini-window; with Dew
  /// behind another app (no key window), the one that was key last (`AppEffects.focusedMiniWindowTabID`).
  func activateFocusedPage() {
    guard isActiveWindow, !requiresSignIn, onboarding == nil, !isClosed else { return }
    if let mini = effects.focusedMiniWindowTabID {
      if let tab = effects.miniWindowTabs.first(where: { $0.id == mini }), runtime.browser(for: tab) != nil {
        runtime.activate(tab, notesAccess: false)
      }
      return
    }
    if let focused = focusedTab, runtime.browser(for: focused) != nil { runtime.activate(focused) }
  }

  /// This window became the active one (`BrowserWindows.activate`): its workspace is where the extensions act now.
  func didBecomeActiveWindow() {
    lastWorkspaceID = currentWorkspace?.id
    lastActiveTabID = focusedTab?.id
  }

  /// A command modal closed: give the page its keyboard focus back, on the next turn. The modal's views go in the
  /// update after the close, and the command bar's field lets go of the keyboard only then
  /// (`NavigableNSTextField.leave`): a pass in the close's own turn would find the field still holding it and leave the
  /// page without the keyboard.
  func refocusDisplayedPage() {
    // Not once the window closed or a swipe chain holds the presentation meanwhile (its release syncs and focuses).
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.isClosed, self.presentationHold == nil else { return }
      self.focusDisplayedPage()
    }
  }

  /// What had the keyboard when the first card came up in this window (its own `modals`: What's new, a confirmation; or
  /// a shown page's, `PageCards`): given back once the last one goes (design rule M12).
  /// The keyboard kept off the pages under a question over a Peek (`PeekQuestionKeyboard`).
  @ObservationIgnored let peekQuestionKeyboard = PeekQuestionKeyboard()
  @ObservationIgnored private weak var keyboardBeforeShellModal: NSResponder?
  /// That field's selection then (a field taking the keyboard back selects all of its text).
  @ObservationIgnored private var selectionBeforeShellModal: NSRange?
  /// Where `modals` draw when not in the root (`RootView.shellModals`): a field left in it as a card fades out isn't
  /// one that took the keyboard.
  @ObservationIgnored weak var shellModalLayer: NSView?

  /// The first shell modal came up: what has the keyboard is remembered. The last one went: on the next turn (its views
  /// leave in the update after the close, a card's field with them), the keyboard goes back to what had it, if that is
  /// still in this window and nothing else took it meanwhile; with nothing remembered (What's new at launch, shown
  /// before any page had the keyboard) or that gone, the focus pass the modal held back runs (`focusDisplayedPage`).
  /// Not `refocusDisplayedPage`: that gives the page the keyboard even when a field had it.
  func shellModalShownChanged(_ showing: Bool) {
    guard let window else { return }
    if showing {
      // The first card's: one more on top (the window's over a page's, or another page's) keeps what had it before both.
      // With none up here yet it's taken afresh (told before the new card joins its list): one remembered for a page's
      // card that left the screen unanswered is stale by now.
      if keyboardBeforeShellModal != nil, cards.anyShownInWindow { return }
      keyboardBeforeShellModal = Self.keyboardHolder(in: window)
      selectionBeforeShellModal = (window.firstResponder as? NSTextView).flatMap { $0.isFieldEditor ? $0.selectedRange() : nil }
      return
    }
    // Another card is still up here (the window's own or a shown page's): what had the keyboard waits for the last.
    guard !cards.anyShownInWindow else { return }
    let before = keyboardBeforeShellModal, selection = selectionBeforeShellModal
    keyboardBeforeShellModal = nil
    selectionBeforeShellModal = nil
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.isClosed, !self.cards.anyShownInWindow, !self.isCommandModalShowing, let window = self.window else { return }
      let now = Self.keyboardHolder(in: window)
      if let before, now === before { return }
      // A field of Dew's took it meanwhile (a click through a page question's backdrop to the sidebar): it stays there.
      // Not a field left in the modal's own layer, nor a page taking it back by itself (the engine after its dialog).
      let layer = self.shellModalLayer ?? (window.windowController as? MainWindowController)?.modalLayer
      if let field = now as? NSView, field.window === window, field is NSText || field is NSTextField,
         self.webArea(containing: field) == nil, !(layer.map { field.isDescendant(of: $0) } ?? false),
         PageCardsLayerView.containing(field) == nil { return }
      if window.isKeyWindow, let view = before as? NSView, view.window === window, view.acceptsFirstResponder,
         window.makeFirstResponder(view) {
        if let selection, let editor = (view as? NSTextField)?.currentEditor() as? NSTextView,
           NSMaxRange(selection) <= (editor.string as NSString).length {
          editor.setSelectedRange(selection)
        }
        return
      }
      // A card's field can still hold the keyboard as the card goes (the AppKit app leaves a removed field's editor as
      // first responder, `ModalLayer.releaseKeyboard`): it lets go, or the pass below would see a field typing and
      // leave the keyboard on nothing.
      if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView,
         field.window !== window || (layer.map { field.isDescendant(of: $0) } ?? false) || PageCardsLayerView.containing(field) != nil {
        window.makeFirstResponder(nil)
      }
      self.focusDisplayedPage()
    }
  }

  /// What holds `window`'s keyboard: a text field rather than the field editor typing for it, nil for the window itself.
  private static func keyboardHolder(in window: NSWindow) -> NSResponder? {
    let responder = window.firstResponder
    if let editor = responder as? NSTextView, editor.isFieldEditor { return editor.delegate as? NSView }
    return responder === window ? nil : responder
  }

  /// The window became key: a focus pass that found it in the background runs now, when no view has the focus (the
  /// window itself is the first responder), with the pass's own rules (a modal up, a New Page: nothing).
  func windowBecameKey() {
    guard focusWhenKey else { return }
    focusWhenKey = false  // only this first time back: a later return finds the focus wherever the person put it
    guard let window, window.firstResponder === window else { return }
    focusDisplayedPage()
  }

  /// Any modal (a page prompt or popup, or a command-bar modal) is up in the main window.
  var isAnyModalShowing: Bool { cards.coversWindow || isCommandModalShowing }

  /// A command modal (Settings, Lazy Search, ⌘K, the command system's alerts) is up in this window: only the active one,
  /// and not while it shows in a mini-window.
  var isCommandModalShowing: Bool {
    guard isActiveWindow, let env = commandSystem?.env else { return false }
    let commandModals = env.modals
    // Not the New Page's own search: it's the page, not a modal over the window.
    return commandModals.modal != nil && !commandModals.showingInMiniWindow && !env.isNewPageSearchSession(commandModals.modal)
  }

  /// A modal covers the sidebar, so its rows don't hover: a command modal or one of the window's own (a page's cards
  /// cover only its page).
  var isSidebarUnderModal: Bool { isCommandModalShowing || cards.coversWindow }

  /// After a switch the page becomes first responder at once, in the switch's turn (as Chromium's `BrowserView` restores
  /// the new tab's focus in `OnActiveTabChanged`), unless the user is typing in our chrome (rename field, command bar) or
  /// a modal is up, or the buttons are being customized. A refresh that isn't a page
  /// switch also leaves the focus in an extension popup. A burst of switches (a held j or ⌃Tab) needs no wait of its own:
  /// the displayed tabs' 100 ms debounce shows, and so focuses, only the page it ends on. Deliberately no extra wait: one
  /// would send a key typed right after a quick page loads to Dew instead.
  ///
  /// The docked extension popup: opening it shows the right panel, which refreshes the displayed tabs (100 ms debounce)
  /// and ended here ~150 ms after the popup had taken the keyboard focus — the page took it back, and typing into the
  /// popup's field (a password manager's search) ran Dew single-key shortcuts on the page instead. Switching pages
  /// with the popup still docked focuses the new page, as before.
  func focusDisplayedPage() {
    focusWhenKey = false
    guard !requiresSignIn, onboarding == nil, !isAnyModalShowing, !buttonEditing.isEditing,
          sidebar.renamingTabID == nil, sidebar.renamingFolderItemID == nil,
          currentWorkspace?.liveState.editingAttribute == nil else { return }
    // Wait for the split panel's width step rather than focusing Main and overwriting `focusedOn` to `.primary`.
    if currentWorkspace?.liveState.focusedOn == .secondary, splitScreenWillShowSideTab, !splitScreenShowsSideTab { return }
    guard let tab = focusedTab, !tab.isNewPage, !PageCards.hasCard(tab.id), let window else { return }
    guard window.isKeyWindow else {
      focusWhenKey = true
      return
    }
    if window.firstResponder is NSTextView { return }
    let switched = focusPassTabID != tab.id
    focusPassTabID = tab.id
    if !switched, let responder = window.firstResponder, extensions?.popupBrowser(containing: responder) != nil { return }
    let browser = runtime.browser(for: tab)
    // The page's docked DevTools has the keyboard (⌥⌘J's Console prompt as it opens, a click in it): it's that page's, so
    // it stays there, as in Chrome.
    if !switched, let responder = window.firstResponder as? NSView, browser?.dockedDevToolsContains(responder) == true { return }
    SwitchCost.measure("focus.content") {
      // Automatic: a WebKit page not shown yet takes it at its reveal only if nobody moved the keyboard meanwhile; a page
      // under an engine switch's cover, when it shows (`defersFocus`).
      if !runtime.defersFocus(of: tab, explicit: false, in: window) { browser?.focusContent(unlessMovedFrom: window.firstResponder) }
    }
  }

  /// The displayed page's inputs to the Magic palette (nil on a New Page). RootView re-applies the palette whenever this
  /// changes: the page-top color is sampled after the page shows, so it usually arrives after the tab switch.
  var displayedPageColors: PageColors? {
    // The focused pane's page (old: `focusedOn == .secondary ? secondaryTab : primaryTab`).
    let secondary = presentationHold?.focusedSecondary ?? (currentWorkspace?.liveState.focusedOn == .secondary)
    let focusedSide = secondary ? displayedSecondaryTab : nil
    guard let tab = focusedSide ?? displayedPrimaryTab ?? focusedTab, !tab.isNewPage else { return nil }
    let live = tab.liveState
    return PageColors(sampledTop: live.pageTopColor, themeColor: live.themeColor, background: live.pageBackgroundColor,
                      faviconAccent: live.faviconAccentColor, accentOverride: live.accentOverride)
  }

  func updatePalette() {
    // Web pages take the app's theme alone: a workspace's colors are only Dew's (`WorkspaceTheme`).
    enginePreferences.applyColorScheme()
    // Only on a change: an observed write re-renders its readers even when the value is the same, and this runs at
    // every page switch and color change (`DEW_PALETTE_WRITE_ALWAYS=1`: every input written, as before).
    let always = Self.paletteWritesAlways
    // (Catch the Raccoon on screen: the Dark theme for as long as it is, `raccoonNight`.)
    let theme = effectiveTheme
    if always || palette.setting != theme.setting { palette.setting = theme.setting }
    if always || palette.customTheme != theme.customTheme { palette.customTheme = theme.customTheme }
    if always || palette.includeFaviconColor != paletteIncludesFaviconColor { palette.includeFaviconColor = paletteIncludesFaviconColor }
    // Only on a change: every sidebar row reads it, and this runs at every page switch.
    if palette.glassFrame != frameIsGlass { palette.glassFrame = frameIsGlass }
    if palette.incognito != showsIncognito { palette.incognito = showsIncognito }
    palette.apply(page: displayedPageColors)
  }

  /// The theme this window shows (`WorkspaceTheme.effective`): Catch the Raccoon's night, the app's while its picker is
  /// open here, the current workspace's own colors, else the app's.
  var effectiveTheme: WorkspaceTheme.Effective {
    WorkspaceTheme.effective(app: preferences.colorScheme, appTheme: preferences.customTheme, workspace: shownWorkspaceTheme,
                             raccoonNight: raccoonNight, previewsApp: showsThemePicker && themePickerWorkspaceID == nil)
  }

  /// Built-in and incognito workspaces never show custom workspace colors.
  var shownWorkspaceTheme: CustomTheme? {
    guard let ws = currentWorkspace, WorkspaceTheme.allows(ws) else { return nil }
    return ws.theme
  }

  /// The window is in an incognito workspace: its chrome takes the Ink glass look (`Palette.incognito`) until another
  /// workspace is current.
  var showsIncognito: Bool { currentWorkspace?.isPrivate == true }

  /// The window's frame is Liquid Glass wherever the OS has it (macOS 26+; deliberately no setting). Not in full
  /// screen, where the glass would only show the black behind a full-screen window.
  var frameIsGlass: Bool {
    LiquidGlass.isAvailable && !isFullScreen && !forcesSolidFrame
  }

  /// In Magic + focus mode with the sidebar and top bar hidden, a monochrome
  /// accent (typically the favicon's) still tints the chrome — the focus-mode frame glass.
  var paletteIncludesFaviconColor: Bool {
    effectiveTheme.setting == .magic && focus.focusMode && !layout.showLeftPanel && !layout.currentShowTopBar
      && !focus.focusModeLeftPanelAnimating
  }

  /// The ad blocker picked (`ExtensionDefaults`' "dew", "off" or an extension's id), whenever the extension settings
  /// change after launch: Gmail pages loaded from now on get Dew's answer to its promo request, or no longer do
  /// (`GmailPromoStandIn`; at launch the flag is set before the first list goes to the engine).
  /// A site's or the default row's "User agent" changed: the Safari choice's script is installed while any site loads
  /// as Safari (`SafariUserAgentData`), so pages loaded from now on have no `navigator.userAgentData` there.
  func userAgentChoicesChanged() {
    let safari = SafariUserAgentData.needed(in: library, engineHides: engine.supportsWorkerUserAgents)
    let mobile = engine.decidesSiteUserAgents && MobileNavigatorPlatform.needed(in: library)
    guard PageScripts.safariUserAgentData != safari || PageScripts.mobileNavigatorPlatform != mobile else { return }
    PageScripts.safariUserAgentData = safari
    PageScripts.mobileNavigatorPlatform = mobile
    if let passwords { passwords.onUserScriptsChanged() } else { engine.setUserScripts(PageScripts.all) }
  }

  func adBlockerChoiceChanged(_ choice: String) {
    let applies = GmailPromoStandIn.applies(adBlocker: choice)
    guard PageScripts.gmailPromoStandIn != applies else { return }
    PageScripts.gmailPromoStandIn = applies
    if let passwords { passwords.onUserScriptsChanged() } else { engine.setUserScripts(PageScripts.all) }
  }

  /// Side effects of a bool preference changed through `setBoolPreference` (Preferences rows, commands, alerts).
  func preferenceDidChange(_ key: AppPreference) {
    switch key {
    case .enableAutoHideTopbar:
      for app in allWindows { app.layout.autoHideTopBar = preferences.enableAutoHideTopBar }
    case .allowThirdPartyCookies:
      enginePreferences.applyThirdPartyCookies()
    case .allowSignInPrompts:
      enginePreferences.applySignInPrompts()
    case .enableAnimations:
      AnimationPolicy.app = AnimationPolicy(enabled: preferences.enableAnimations)
    case .preferHardwareVideoOnYouTube:
      // YouTube pages loaded from now on get the script (or no longer do).
      PageScripts.youTubeHardwareVideo = preferences.preferHardwareVideoOnYouTube
      if let passwords { passwords.onUserScriptsChanged() } else { engine.setUserScripts(PageScripts.all) }
    case .preloadTopSites:
      if !preferences.preloadTopSites { runtime.cancelSparePreload() }
    case .classicSidebar:
      for app in allWindows { app.workspaceRowSettingChanged() }
      // (The Pinned section follows the switch by itself: `Preferences.onClassicSidebarChange`.)
    case .orderedPinnedTabList:
      // Turned on (with Classic sidebar on): every workspace's pinned pages first, as before.
      if preferences.orderedPinnedTabList { actions.orderPinnedTabsFirst() }
    case .enableNudges, .reduceHints:
      hints?.settingsChanged()
    case .missionControlOverlay:
      // Turned off while it shows: it goes. Turned on: the next time Mission Control opens.
      MissionControlOverlays.shared.settingChanged()
    case .autoCollapseAskDew:
      if preferences.autoCollapseAskDew {
        for app in allWindows { app.anchorAskDewAutoCollapseIfOpen() }
      }
    case .rememberSidePagePerWorkspace:
      if preferences.rememberSidePagePerWorkspace {
        for app in allWindows { app.seedWorkspaceSidePageMemoryIfOpen() }
      }
    case .showLinksOnHover, .enableAutomaticPageSuspension, .pagePreviews,
         .showUrlInTitleBar, .addressBarInSidebar, .stoplightIsland, .onlyColorLoadedTabIcons, .peekFavoriteLinks,
         .peekPinnedPageLinks, .suggestions, .automaticPageWidthFit, .localProjectsKeepServers, .continueAgentsAfterRestarts,
         .agentsFullAccess, .askBeforeKeepingLoaded:
      break
    case .automaticPictureInPicture:
      // Its once-a-second read while Dew is in the back starts or ends with the switch.
      services.autoPictureInPicture.settingChanged()
    case .perPageProfiles:
      // Every flip reaches the library through `Preferences.onPerPageProfilesChange` (`AppServices`), another Mac's too.
      break
    case .localProjects:
      services.localProjects.settingChanged()
    case .playProtectedVideoWithWebKit:
      // WebKit routing reads its switch at each navigation (`WebKitRouting.isOn`); off, its pages go back to Chromium.
      runtime.webKitRouting.settingChanged()
    case .shareUsageStats:
      // Turned off here: what waited goes, with one last event that says so (docs/analytics.md).
      Analytics.client?.switchChanged()
    case .allowCommandLineControl:
      services.commandLine?.update()
      if preferences.allowCommandLineControl { (NSApp.delegate as? AppDelegate)?.agentPermissions?.switchTurnedOn() }
    case .developerMode:
      // The tools start or stop (the menu bar and command bar read the switch themselves).
      services.developer.settingChanged()
    case .fillCardsAndAddresses:
      passwords?.autofill?.setEnabled(preferences.fillCardsAndAddresses)
    }
  }

  // MARK: Web notifications ("Current workspace only" / "Never")

  /// Tells the open pages whether to drop the notifications they create (only the ones whose state changes).
  func updateNotificationMuting() {
    guard preferences.notificationSetting != .all || notificationMuting.hasMutedPages else { return }
    // With more windows, every window's workspace counts as current.
    let shown = allWindows.compactMap(\.currentWorkspace) + [library.currentWorkspace].compactMap { $0 }
    let pages = library.workspacesArray.flatMap { workspace in
      workspace.tabs.filter { $0.liveState.hasBrowser }.map {
        WebNotificationMuting.Page(tabID: $0.id, inCurrentWorkspace: shown.contains { $0 === workspace })
      }
    } + library.allFavorites.filter { $0.liveState.hasBrowser }.map { favorite in
      // The shared favorites belong to every workspace on the shared profile (never muted as "another workspace's"); a
      // workspace's own favorites belong to it.
      WebNotificationMuting.Page(tabID: favorite.id,
                                 inCurrentWorkspace: favorite.favoriteScope == .shared || shown.contains { $0.favoriteScope == favorite.favoriteScope })
    }
    for update in notificationMuting.updates(for: pages, setting: preferences.notificationSetting) {
      guard let tab = library.tab(withID: update.tabID), let browser = runtime.browser(for: tab) else { continue }
      browser.setNotificationsMuted(update.muted)
    }
  }

  /// A page's notification was dropped: with "Current workspace only" its workspace gets the badge.
  func notificationBlocked(tabID: UUID) {
    guard preferences.notificationSetting == .currentWorkspace, let workspace = library.tab(withID: tabID)?.workspace,
          workspace !== library.currentWorkspace, !library.isShownInOtherWindow(workspace) else { return }
    workspace.showBadge = true
  }

  // MARK: Undo (⌘Z / z)

  var undoChangeCount: Int { undoStack.changeCount }

  func undo() {
    // What an Undo puts back isn't the person doing it again: Tips count nothing of it. A step with nothing to show is
    // passed over, and the one before it undone too.
    for title in actions.hints.automated({ actions.undoPassingOver { undoStack.undo() } }) {
      // Its toast may show in another window (it was made there).
      for app in allWindows { app.toasts.dismiss(id: "undo.\(title)") }
    }
  }

  func reopenClosedPage() {
    // A step whose page is back already (picked from Recent Pages) undoes nothing: it's passed over, and the closed
    // page before it comes back.
    // (Only such a step: one that brought something back, or refused to, an incognito workspace in between, ends it.)
    while true {
      let passedOver = actions.undosPassedOver, run = actions.closeUndosRun
      guard let title = undoStack.undoLast(where: { BrowserActions.closedPageTitles.contains($0.title) }) else { return }
      for app in allWindows { app.toasts.dismiss(id: "undo.\(title)") }
      if actions.undosPassedOver == passedOver || actions.closeUndosRun != run { return }
    }
  }

  // MARK: Convenience used by views

  func open(_ url: URL, in tab: BrowserTab) { runtime.navigate(tab, to: url) }

  /// A ✓, a middle click or a menu's "Mark as done": the pages go, pinned ones too, without "It's pinned" (Undo
  /// brings them back pinned), and Tips hear of one pointer Done however many pages it took (none when nothing
  /// went).
  func markDoneByPointer(_ tabs: [BrowserTab]) {
    // A page with unsaved changes asks first ("Leave site?"), all of them in one question.
    actions.askBeforeLeaving(tabs.flatMap { [$0] + actions.pagesClosing(with: $0) }, .close) { [weak self] in
      self?.markingDoneByPointer(tabs)
    }
  }

  private func markingDoneByPointer(_ tabs: [BrowserTab]) {
    var done = false
    let before = undoChangeCount
    for tab in tabs {
      // A mini-window's ✓ (or its page's row ✓): its window closing goes where its close light goes, as D does
      // (`closeTab`, `MiniWindowRegistry.closingByPerson`).
      effects.miniWindows.closingByPerson = tab.id
      actions.removeTab(tab, stackUndo: undoChangeCount > before, donePinned: true)
      effects.miniWindows.closingByPerson = nil
      done = done || tab.liveState.pendingDeletion
    }
    if done { actions.hints.signal(.doneByPointer) }
  }

  /// A click on a page's row brought another page to the front (`before`: the one that was): a pointer switch for Tips.
  func noteSidebarClick(before: UUID?) {
    guard let now = focusedTab?.id, now != before else { return }
    actions.hints.pageSwitched(now, via: .pointer)
  }
}

struct CommandBarRequest: Sendable, Equatable {
  enum Mode: Sendable, Equatable { case newPage(inSide: Bool), editURL(tabID: UUID), search }
  var mode: Mode
}

/// Sidebar-only UI state (hover, rename, drags) that isn't part of the model.
@MainActor
@Observable
final class SidebarUIState {
  /// The rows the favorites' grid shows the room up to for a moment after the person raised "Favorite rows" here
  /// (`AppState.revealFavoriteRows`): the new rows' places empty. 0 the rest of the time.
  var favoriteRowsReveal = 0
  /// The rows the reveal's raises reached: rows below that (an Undo, a card going down, sync) end it at once, so no
  /// empty place shows for a row that's gone (`AppState.favoriteRowsRevealShown`).
  var favoriteRowsRevealTop = 0
  /// Ends the reveal once its hold is over; another raise meanwhile starts the hold again.
  @ObservationIgnored var favoriteRowsRevealEnd: DispatchWorkItem?
  /// The sidebar's frame (window top-left coordinates), registered by the sidebar view; past the window's left edge
  /// while the sidebar is hidden, nil while it isn't shown at all (HTML fullscreen).
  @ObservationIgnored var frameInWindow: CGRect?
  var renamingTabID: UUID?
  /// The page carried off by its title in the top bar (`DragController.beginAddressDrag`), until the drag ends: its title
  /// has left the bar (`TitlePill`).
  var addressDragTabID: UUID?
  /// The hidden sidebar waits where it shows, out of sight (`Sidebar.holdInPlace`): the tour's turn before it slides the
  /// sidebar out, so its rows are made and drawn before the slide and the slide moves a finished sidebar. Docked only.
  var heldInPlace = false
  /// The sidebar has been laid out held in place (`heldInPlace`) and is still there: the commit with it laid out is out once
  /// a commit follows.
  @ObservationIgnored var heldLaidOut = false
  /// The strip's open drop-down (`SidebarStrip`): a pill's drawer (its item's id) or the ☰ list's (`stripAllPagesID`).
  var stripDropDown: UUID?
  /// True while a `SidebarStrip` is mounted in this window (`DragController.strip`), so pane drop targets bind strip
  /// observations before the first strip drag without observing layout flags in left-column windows (2026-12-07).
  var stripMounted = false
  static let stripAllPagesID = UUID(uuidString: "00000000-0000-0000-0000-0000000057A1")!
  /// The folder or divider whose name is being edited (`FolderRowView`, `DividerRowView`).
  var renamingFolderItemID: UUID?
  /// The folder or divider whose icon picker is open.
  var iconPickerItemID: UUID?
  /// The folder or divider row under the pointer (`TabListController.reconcileHover` writes it, like the page rows').
  var hoveredFolderItemID: UUID?
  /// The closed folder or divider whose peek shows (`FolderPeek`).
  var peekItemID: UUID?
  @ObservationIgnored var peekTask: Task<Void, Never>?
  /// The pointer is in the peek.
  @ObservationIgnored var peekHovered = false
  /// The peek was typed in or keyed through: it stays until a pick, Esc or a click elsewhere.
  @ObservationIgnored var peekEngaged = false
  /// The row whose peek was just closed: no new peek there until the pointer has left it.
  @ObservationIgnored var peekSuppressedID: UUID?
  /// The folder whose row's ✓ the pointer is on: its peek keeps out of the way of the ✓'s tooltip (`FolderPeek`).
  @ObservationIgnored var folderButtonHoverID: UUID?
  /// The page whose row's button (✓, lock, ⋯, its sound, its mini-window, the caret) the pointer is on: its preview card
  /// keeps out of the way of the button's tooltip (`PageHoverCardController`).
  @ObservationIgnored var pageButtonHoverID: UUID? {
    didSet { if pageButtonHoverID != oldValue { onPageButtonHoverChange?() } }
  }
  /// The list samples its hover again when that changes (no pointer move need come with it).
  @ObservationIgnored var onPageButtonHoverChange: (() -> Void)?
  /// Pages just dropped into a closed folder or divider (`FolderDropIn`): its row plays the drop-in.
  var dropIn: FolderDropIn?
  /// How many times a page has landed in each closed folder or divider row: the trigger of its bounce and glow.
  var dropInLandings: [UUID: Int] = [:]
  var hoveringCleanUp = false
  /// Pointer is hovering the empty space above the workspace's hairline divider (reveals "Drop here to lock").
  var hoveringPinDropArea = false
  /// Pointer is specifically over the revealed "Drop here to lock" pill (drives its trailing tooltip without fighting Tidy/Clear).
  var hoveringPinDropTooltip = false
  /// Measured width of Tidy + Clear buttons on the hairline row (used to keep them outside the reveal trigger).
  @ObservationIgnored var actionsButtonsWidth: CGFloat = 0
  var tabDrag: TabDragSession?
  var workspaceDrag: WorkspaceDragSession?
  /// A favorite tile being dragged to another place.
  var favoriteDrag: FavoriteDragSession?
  /// Holding ⌘ for 0.8 s shows workspace number badges.
  var showWorkspaceNumbers = false
  /// Workspace switched while the sidebar is hidden → the switcher HUD flashes.
  var flashWorkspaceSwitcher = false
  @ObservationIgnored var flashTask: Task<Void, Never>?
  /// Live width while the resize divider is dragged (nil otherwise).
  var liveResizeWidth: CGFloat?
  var isDragging: Bool { tabDrag != nil || workspaceDrag != nil || favoriteDrag != nil }
  /// Frames (window top-left coordinates) of non-list drop targets, registered by their views.
  @ObservationIgnored var dropFrames = SidebarDropFrames()
  /// The workspace column's drop targets (tiles, "+", its visible part) follow layout and scroll: only during a drag,
  /// and once as it starts. Outside one they keep the frames they had (registered as
  /// they appear, removed as they go), so scrolling the column runs none of their closures. Every drag, not only the
  /// ones that can drop on a tile.
  var dropFramesLive: Bool { AppState.dropFramesAlways || isDragging }
  /// The page row under the pointer (`TabListController.reconcileHover` writes it; rows read their page's live state).
  @ObservationIgnored let hover = SidebarHoverTracker()
}

/// O(k) registry of the few non-row drop targets (workspace tiles, "+", split-screen target).
struct SidebarDropFrames {
  /// Tile frames as laid out (a scrolled-out tile keeps a frame inside the window).
  var workspaces: [UUID: CGRect] = [:]
  /// Tiles in the scrolling column (the others are pinned below it).
  var scrollingWorkspaceIDs: Set<UUID> = []
  /// The special workspaces' buttons in the sidebar's bottom bar with the workspace row on (Junk drawer, Agent hub,
  /// `SidebarBottomWorkspaceButton`): their own, as the row resets `workspaces` whenever its tiles move or it closes.
  var bottomBarWorkspaces: [UUID: CGRect] = [:]
  /// The bottom bar's recent-workspace button (`AppState.recentWorkspace`), while it has one: its workspace and frame. Pages dropped on it
  /// go there (`pageDropWorkspace(at:)`); a workspace dragged over it isn't reordered there (its tile is in the row).
  var recentWorkspace: RecentWorkspaceFrame?
  /// Visible part of the scrolling workspace column.
  var workspaceListViewport: CGRect?
  var newWorkspaceButton: CGRect?
  /// Which "+" registered it (`registerNewWorkspaceButton`): only that one clears it.
  var newWorkspaceButtonOwner: UUID?
  /// The "+" is pinned past the scrolling tiles (the workspace row), not one of them (the column).
  var newWorkspaceButtonPinned = false
  var splitScreen: CGRect?
  /// Hover mode's drop area over the main page, beside `splitScreen`: a release there pairs the page with it.
  var pairCard: CGRect?
  /// The main card while a side page is dragged, and the side card while a main page is, with the split screen open
  /// (`PaneDropTarget`): a release there sends the page across.
  var mainCard: CGRect?
  var sideCard: CGRect?
  /// The favorites section (current workspace's column).
  var favorites: CGRect?

  /// The part of a tile that is on screen (nil when scrolled out of the column).
  func visibleWorkspaceFrame(_ id: UUID) -> CGRect? {
    guard let frame = workspaces[id] else { return bottomBarWorkspaces[id] }
    guard scrollingWorkspaceIDs.contains(id), let viewport = workspaceListViewport else { return frame }
    let visible = frame.intersection(viewport)
    return visible.isNull || visible.isEmpty ? nil : visible
  }

  /// The part of the "+" button that is on screen: in the column it scrolls with the tiles, and scrolled out of the
  /// column it keeps a frame under the pinned special tiles (a page dropped on one of those created a new workspace
  /// instead); in the workspace row it's pinned, always whole.
  var visibleNewWorkspaceButton: CGRect? {
    guard let frame = newWorkspaceButton else { return nil }
    guard !newWorkspaceButtonPinned, let viewport = workspaceListViewport else { return frame }
    let visible = frame.intersection(viewport)
    return visible.isNull || visible.isEmpty ? nil : visible
  }

  /// A tile picked up at `actualMinY` (window top-left) where the column scrolled since the frames were last written
  /// (no drag on: `SidebarUIState.dropFramesLive`): the scrolling tiles and the column's "+" move by the same scroll, so
  /// the drag's first event finds the tile under the pointer. Less than `slack` is left alone: the pointer gives the
  /// tile's place to within a press's bounce. The column only scrolls up and down.
  mutating func realignScrolling(pickedUp id: UUID, actualMinY: CGFloat, slack: CGFloat = 4) {
    guard scrollingWorkspaceIDs.contains(id), let registered = workspaces[id] else { return }
    let dy = actualMinY - registered.minY
    guard abs(dy) > slack else { return }
    for tile in scrollingWorkspaceIDs { workspaces[tile] = workspaces[tile]?.offsetBy(dx: 0, dy: dy) }
    if !newWorkspaceButtonPinned, let plus = newWorkspaceButton { newWorkspaceButton = plus.offsetBy(dx: 0, dy: dy) }
  }

  /// Tiles under `point`, only where they are visible.
  func workspace(at point: CGPoint) -> (id: UUID, frame: CGRect)? {
    for id in workspaces.keys {
      if let f = visibleWorkspaceFrame(id), f.contains(point), let full = workspaces[id] { return (id, full) }
    }
    for (id, frame) in bottomBarWorkspaces where workspaces[id] == nil && frame.contains(point) { return (id, frame) }
    return nil
  }

  /// Where a page dropped at `point` goes: a tile (`workspace(at:)`), or the recent-workspace button.
  func pageDropWorkspace(at point: CGPoint) -> (id: UUID, frame: CGRect)? {
    if let hit = workspace(at: point) { return hit }
    if let recent = recentWorkspace, recent.frame.contains(point) { return (recent.id, recent.frame) }
    return nil
  }
}

/// The bottom bar's recent-workspace button's frame (window top-left) and the workspace it goes to.
struct RecentWorkspaceFrame: Equatable {
  var id: UUID
  var frame: CGRect
}

/// Scripts injected into every page (typing detection feeds `isEditableFocused` through the engine).
enum PageScripts {
  /// Preferences › Advanced › Experimental "Hardware video on YouTube" (set from the preference by `AppServices`).
  nonisolated(unsafe) static var youTubeHardwareVideo = false
  /// Preferences › Advanced "Notifications — From webpages": only inject the per-frame filter when muting is active
  /// (when switched on from `.all`, `muteScript(true)` bootstraps existing open pages inline).
  nonisolated(unsafe) static var notificationFilterNeeded = false
  /// An ad blocker is picked (`GmailPromoStandIn.applies`; set by `AppState.adBlockerChoiceChanged`).
  nonisolated(unsafe) static var gmailPromoStandIn = false
  /// A site or the default row's "User agent" is Safari, on an engine without patch 0076 (`SafariUserAgentData.needed`;
  /// set by `AppState.userAgentChoicesChanged`).
  nonisolated(unsafe) static var safariUserAgentData = false
  /// A site or the default row is Mobile on an engine that decides pages' user agents (`MobileNavigatorPlatform`).
  nonisolated(unsafe) static var mobileNavigatorPlatform = false

  /// Effective hardware AV1 decode flag used for `all`: conservative (`false`) on an uncached first launch so
  /// restored YouTube tabs on software-AV1 Macs never miss the script; `AppServices` refreshes once the probe finishes.
  static var effectiveHardwareDecodesAV1: Bool {
    YouTubeVideoCodec.cachedHardwareDecodesAV1 ?? false
  }

  static var all: [UserScript] {
    return (notificationFilterNeeded ? [WebNotificationFilter.userScript] : []) +
      [BrokenLinkRepair.userScript] +
      (gmailPromoStandIn ? [GmailPromoStandIn.userScript] : []) +
      (safariUserAgentData ? [SafariUserAgentData.userScript] : []) +
      (mobileNavigatorPlatform ? [MobileNavigatorPlatform.userScript] : []) +
      (YouTubeVideoCodec.applies(preferenceOn: youTubeHardwareVideo, hardwareDecodesAV1: effectiveHardwareDecodesAV1)
       ? [YouTubeVideoCodec.userScript] : [])
  }
}

extension NSAppearance {
  var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}
