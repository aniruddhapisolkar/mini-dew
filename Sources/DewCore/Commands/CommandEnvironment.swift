import AppKit
import Foundation
import Synchronization

/// A cancellable delay that **drops** its action on cancellation (unlike `try? await Task.sleep`, which runs canceled
/// actions immediately).
@MainActor
public final class DelayedAction {
  private var task: Task<Void, Never>?
  public init() {}

  public func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) {
    task?.cancel()
    task = Task { @MainActor in
      do {
        try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      action()
    }
  }

  public func cancel() {
    task?.cancel()
    task = nil
  }

  public var isScheduled: Bool { task != nil && !(task?.isCancelled ?? true) }

  /// Returns once the scheduled action has run or been dropped (tests: no wall-clock wait for it).
  func settled() async { await task?.value }
}

/// Root of the command system: owns settings, shortcut mappings, the modal state and keyboard modes, and runs commands
/// against the app's `CommandContext`.
@MainActor
public final class CommandEnvironment {
  public struct Timing: Sendable {
    public var quitHold: TimeInterval = 1
    public var escapeUnfocusDelay: TimeInterval = 0.01
    public var escapeUnfocusGoogleDocsDelay: TimeInterval = 0.1
    /// Two Esc presses a page gets this close together (event timestamps) are a double Esc: the firm leave of its field
    /// (design rule M12).
    public var doubleEscapeWindow: TimeInterval = 0.5
    public var blockedShortcutDoublePress: TimeInterval = 0.5
    public var modifierLongPress: TimeInterval = KeyboardModeState.longPressInterval
    public var modifierDoubleTap: TimeInterval = KeyboardModeState.doubleTapInterval
    /// A ⌘T this soon after Lazy Search opened by itself for a just-named workspace keeps it open
    /// (`newPageAfterNamingWorkspace`).
    public var newPageAfterNamingKeepsOpen: TimeInterval = 2
    public init() {}
  }

  /// When Lazy Search last opened by itself for a just-named workspace (system uptime) and that presentation's id, until
  /// the next ⌘T.
  var openedAfterNaming: (at: TimeInterval, modalID: UUID)?

  /// The active browser window's (more windows: `retarget(to:)` when another one becomes active).
  public private(set) var context: any CommandContext
  public let settings: CommandSettingsStore
  public let shortcuts: ShortcutStore
  /// Rows run from this window's Lazy Search: a Help guide's `page.opened` counts a page opened from it, not one the page
  /// went to by itself or one opened in another window (`GuideState.commandBarChoices`).
  public var lazySearchChoices = 0
  public let modals: ModalCenter
  public let recentPages = RecentPagesSwitcher()
  public let keyboard: KeyboardModeState
  public let registry: CommandRegistry
  /// Tokenized history for Lazy Search, kept across presentations.
  public let lazySearchCache = LazySearchIndexCache()
  /// The app's extensions system (pinned icons, manager, popups); commands prefer it over the context hooks.
  public weak var extensions: (any ExtensionCommandHandling)?
  /// Dew's backend (account, cloud sync, Dew Agent); nil in previews and tests without one.
  public var backend: DewBackend?
  /// The tab Settings › Passwords & AutoFill opens on ("Show saved addresses", the suggestions' "Manage addresses").
  public var autofillSection: AutofillSection = .passwords
  /// Where Settings › General opens scrolled to, once (`SettingsScrollMark`): the theme alert's Change Theme ("settings.theme").
  public var settingsScrollTarget: String?
  /// The flight recorder and the files a report can carry (Help's send sheet).
  public var diagnostics: (any ReportDiagnosticsSource)?
  public var timing = Timing()
  public var now: () -> Date = Date.init
  /// Current keyboard focus (installed by the AppKit monitor; derived from the context by default).
  public var focusSnapshotProvider: (() -> KeyboardFocusSnapshot)?
  /// The person's icon for a command (`CommandIcons.icon(for:in:)`, set by the app from its button layout): its rows
  /// (`row(_:)`, `paletteCommands()`) carry it, so Lazy Search, ⌘K, Customize Buttons' list and a button for the
  /// command all show it. Nil, or nil for a command: Dew's own.
  public var chosenIcon: ((CommandID) -> IconSpec?)?
  /// Called when the app should quit (defaults to `context.terminateApp()`).
  public var terminate: (() -> Void)?
  /// Called right after a modal is presented, with its `modalID` (the app builds the Lazy Search model here, outside
  /// view updates: its snapshot reads the whole app state and must not become a view's dependency).
  public var modalPresented: ((Modal, UUID) -> Void)?
  /// A modal is going away (before the modal is cleared, so before its views are invalidated): with nothing in its place
  /// (the second value nil), or another modal replacing it.
  public var modalDismissing: ((Modal, Modal?) -> Void)?
  /// Esc closes a small panel over the modal or page first (the import options); returns true when it closed one.
  public var escapeClosesTransientPanel: (() -> Bool)?
  /// DevTools docked beside a page holds the key window's keyboard: that page takes it (Modern's Esc twice there,
  /// design rule M12). Returns the page's tab, nil when DevTools doesn't hold the keyboard any more.
  public var keyboardFromDevToolsToPage: (() -> UUID?)?
  /// Command-bar openings reuse the rows that never change (`CommandRegistry.row(of:in:)`); off with
  /// `DEW_PALETTE_CACHE_OFF=1` (tests turn it off to compare).
  public var paletteCachesFixedRows = !CommandRegistry.fixedRowCacheOff
  /// Tips: what the person did with commands and keys (`HintReporter`; the app shares its `BrowserActions`' one).
  public var hints = HintReporter()
  /// Commands running inside one another: only the outermost says which page came to the front.
  private var runDepth = 0
  /// Commands run so far, and how many had run when the modal that's up was presented. Help's rows run one each
  /// (`ModalSearchList` closes Help, then runs the row's command, in one turn): none by the turn after it closed means
  /// the person left it empty-handed.
  private var runCount = 0
  private var runCountAtModal = 0
  /// The Lazy Search that just closed was left on three words or more with nothing picked (the app's `CommandSystem`
  /// holds its model). What was typed stays there: only the answer comes back.
  public var closedLazySearchWasLeftEmpty: (() -> Bool)?
  /// The model of the Lazy Search shown now (the app's `CommandSystem` holds it): the New Page's own search steps through
  /// it on Esc and ⌘T (`modalCenterKeepsLazySearch`, `newPageCommand`).
  public var currentLazySearchModel: () -> LazySearchModel? = { nil }


  public init(context: any CommandContext, settingsPersistence: any CommandSettingsPersistence, keyboardLayoutID: String? = nil) {
    self.context = context
    self.settings = CommandSettingsStore(persistence: settingsPersistence)
    self.registry = CommandRegistry.standard
    self.shortcuts = ShortcutStore(settings: settings, remappableOrder: registry.remappableOrder, layoutID: keyboardLayoutID)
    self.modals = ModalCenter()
    self.keyboard = KeyboardModeState()
    modals.delegate = self
    modals.miniWindowTabID = { [weak self] in self?.context.miniWindowTabID }
    modals.bringBrowserWindowForward = { [weak self] in self?.context.bringWindowForwardFromMiniWindow() }
    modals.returnToMiniWindow = { [weak self] in self?.context.returnToMiniWindow($0) }
    shortcuts.commandRunsOverPages = { [weak self] id in self.map { $0.isGlobal(id) || $0.isLayerBehind(id) } ?? false }
  }

  /// Commands act on `context` from now on (another browser window became the active one).
  public func retarget(to context: any CommandContext) {
    recentPages.cancel()
    self.context = context
  }

  /// Browser commands route only once the account is onboarded. Native Edit actions remain AppKit responders.
  public var allowsBrowserCommands: () -> Bool = { true }

  // MARK: Running commands

  public func definition(_ id: CommandID) -> CommandDefinition? {
    registry[id] ?? UserCommands.definition(for: id, in: context.tweakLibrary, workspaceID: context.currentWorkspaceID, askDewOn: askDewOn)
  }

  /// The person's own commands (`UserCommands`), after Dew's: the workspace in front's, and no AI one while Ask Dew is
  /// off.
  public func userCommands() -> [CommandDefinition] {
    UserCommands.definitions(context.tweakLibrary, workspaceID: context.currentWorkspaceID, askDewOn: askDewOn)
  }

  private var askDewOn: Bool { backend?.ai.isOn(.chat) ?? true }

  /// Keeps the shortcut store's user command ids (`ShortcutStore.extraRemappableOrder`) to those that are commands here
  /// now (`userCommands`): one for another workspace, or an AI one with Ask Dew off, holds no key, which goes to the
  /// page. Cheap when nothing changed (no rebuild).
  ///
  /// Runs on every key (`KeyEventPipeline`), so the ids are kept (`userCommandIDs`) for as long as everything they are
  /// worked out from stays the same: the library (`tweakLibrary`, and its `tweaksRevision`, bumped by every change to
  /// the tweaks, whether added, edited, removed, restored or synced in, all through `tweaks`' didSet, and by their
  /// switches, "Turn off all tweaks", the ⌥ start, pauses and the workspaces), the workspace in front and Ask Dew.
  /// Those are read fresh on each call, so the result is the one a fresh build gives.
  /// `DEW_KEY_PATH_FULL=1`: builds them every time, as before.
  public func followUserCommands() {
    let ids = userCommandIDs()
    if shortcuts.extraRemappableOrder != ids { shortcuts.extraRemappableOrder = ids }
  }

  /// The ids of `userCommands()`, kept while what they come from is unchanged (`followUserCommands`).
  func userCommandIDs() -> [CommandID] {
    guard cachesUserCommandIDs else { return userCommands().map(\.id) }
    let library = context.tweakLibrary
    let key = UserCommandIDsKey(revision: library?.tweaksRevision ?? 0, workspaceID: context.currentWorkspaceID, askDewOn: askDewOn)
    if let kept = keptUserCommandIDs, kept.key == key, kept.library === library, (kept.library == nil) == kept.hadNoLibrary {
      return kept.ids
    }
    let ids = UserCommands.definitions(library, workspaceID: key.workspaceID, askDewOn: key.askDewOn).map(\.id)
    keptUserCommandIDs = KeptUserCommandIDs(library: library, hadNoLibrary: library == nil, key: key, ids: ids)
    return ids
  }

  /// Off with `DEW_KEY_PATH_FULL=1` (and in tests comparing the two): `userCommandIDs` builds every time.
  var cachesUserCommandIDs = !KeyPathSwitch.full

  struct UserCommandIDsKey: Equatable {
    var revision: Int
    var workspaceID: UUID?
    var askDewOn: Bool
  }

  /// The library is held weakly and compared by identity: another library (a new profile) is a fresh build even with
  /// the same revision. `hadNoLibrary` tells "there was none" from "it went away".
  private struct KeptUserCommandIDs {
    weak var library: BrowserLibrary?
    var hadNoLibrary: Bool
    var key: UserCommandIDsKey
    var ids: [CommandID]
  }

  private var keptUserCommandIDs: KeptUserCommandIDs?

  /// Last command run through `run(_:)` (shortcut pipeline, command bar, menus) — E2E / diagnostics.
  public private(set) var lastExecutedCommandID: CommandID?
  /// Extra history rows merged into Lazy Search snapshots (E2E latency stress: `e2eSeedHistory`).
  public var syntheticHistory: [HistoryEntry] = []
  /// The agents driving Dew lately, for Lazy Search (the app's `AgentPresence`); nil: none.
  public var lazySearchAgents: (@MainActor () -> [LazySearchAgent])?
  /// Agents mode's ⌘⏎: stops the agent with this id (`LazySearchAgent.id`), or resumes it (false).
  public var lazySearchStopAgent: (@MainActor (String, Bool) -> Void)?
  /// An agent's scope: answers its open question, Done (with the reply, when it takes one) or Can't.
  public var lazySearchAnswerAgent: (@MainActor (_ id: String, _ done: Bool, _ reply: String?) -> Void)?
  /// Suggestions (`Suggestions`): the one the bar offers on its empty list; nil: none.
  public var suggestions: Suggestions?
  /// Records something the person did on a page (`tabID`) for suggestions (c2); the app leaves out an agent's and
  /// incognito's.
  public var recordSuggestionSignal: (@MainActor (SuggestionSignal, _ tabID: UUID?) -> Void)?
  /// Paste and Go: the clipboard copy last seen (its change count), when it was first seen, and whether its row was used
  /// or the copy came from Dew itself (Copy link): then it isn't offered again.
  public var copySeen: (count: Int, at: Date, done: Bool)?

  /// - Parameters:
  ///   - source: how it was run, for analytics (`command_used`); nil: its keys, else a button or another control.
  ///   - via: how the person ran it, for Tips (`HintEvent.command`). Nil: by its key (`keyboardShortcut`), else some other
  ///     way. The key pipeline passes `.classicKey` for a classic alias of a command with a Dew key.
  ///   - pane: the pane whose page's own native field the key came from (the New Page's own search field): the command
  ///     acts on that page and pane (`CommandContext.commandPane`), as a key typed in the page would. Nil: the keyboard's.
  public func run(_ id: CommandID, keyboardShortcut: Bool = false, eventCharacters: String? = nil, isRepeat: Bool = false,
                  source: AnalyticsCommandSource? = nil, via: HintVia? = nil, inPane pane: FocusArea? = nil) {
    if let pane, context.commandPane != pane {
      let window = context
      let before = window.commandPane
      window.commandPane = pane
      defer { window.commandPane = before }
      run(id, keyboardShortcut: keyboardShortcut, eventCharacters: eventCharacters, isRepeat: isRepeat, source: source, via: via)
      return
    }
    guard allowsBrowserCommands() || [.showEmojiPicker, .windowFullscreen].contains(id) else { return }
    if let refusal = Self.agentRefusal?(id) {
      AgentInput.refused = refusal
      return
    }
    lastExecutedCommandID = id
    noteRun(id, source: source ?? (keyboardShortcut ? .shortcut : .button))
    guard let definition = definition(id) else { return }
    // Nobody listening (tests, Tips off for this launch), or not the person (a script, the `dew` tool): nothing to note.
    let listening = hints.sink != nil && !hints.isAutomated
    let via = via ?? (keyboardShortcut ? .key : .other)
    let byKey = via == .key || via == .classicKey
    let pageBefore = listening && byKey && runDepth == 0 ? context.activeTabID : nil
    // A New Page's own search whose page left meanwhile (a sidebar click) isn't up for the command, nor left up by it (⌘W).
    if runDepth == 0 { dropEmbeddedNewPageSearchIfNotItsPages() }
    runDepth += 1
    runCount += 1
    definition.perform(CommandInvocation(env: self, keyboardShortcut: keyboardShortcut, eventCharacters: eventCharacters,
                                         isRepeat: isRepeat, isAutomated: source == .agent || AgentInput.isActive))
    runDepth -= 1
    if runDepth == 0 { dropEmbeddedNewPageSearchIfNotItsPages() }
    guard listening else { return }
    hints.report(.command(id, via: via))
    if byKey, runDepth == 0, let page = context.activeTabID, page != pageBefore { hints.pageSwitched(page, via: .key) }
  }

  /// Runs `id` on a named page or workspace (`CommandInvocationTarget`), in `window`'s context when that isn't the active
  /// one (the window that shows the target), then acts on the active window again. The same `perform` the command bar
  /// runs. False when the command doesn't exist or browser commands are held.
  @discardableResult
  public func run(_ id: CommandID, target: CommandInvocationTarget, in window: (any CommandContext)? = nil,
                  source: AnalyticsCommandSource = .agent) -> Bool {
    guard allowsBrowserCommands(), let definition = definition(id) else { return false }
    if let refusal = Self.agentRefusal?(id) {
      AgentInput.refused = refusal
      return false
    }
    // Last, in the active window's context: an agent's open took the New Page with its own search out of its pane.
    defer { dropEmbeddedNewPageSearchIfNotItsPages() }
    lastExecutedCommandID = id
    noteRun(id, source: source)
    let active = context
    if let window, window !== active { context = window }
    defer { if context !== active { context = active } }
    definition.perform(CommandInvocation(env: self, keyboardShortcut: false, target: target,
                                         isAutomated: source == .agent || AgentInput.isActive))
    return true
  }

  /// What an outside agent's input may not run, however it reaches a command (the command bar, a shortcut, a menu, a
  /// button): why not, or nil to go ahead. Set by the app (`DewCommands.installAgentCommandGate`): the person's account,
  /// passwords, clipboard and imports, and settings while Full access is off.
  @MainActor public static var agentRefusal: ((CommandID) -> String?)?

  /// `command_used` (docs/analytics.md): Dew's own id for the command; one the person made is "custom", so nothing of
  /// theirs is in it. Input another agent delivers (`dew ui`, `dew press`) counts as the agent's.
  private func noteRun(_ id: CommandID, source: AnalyticsCommandSource) {
    Analytics.capture(.commandUsed(id, source: AgentInput.isActive ? .agent : source))
  }

  /// `global` commands run even when Dew shortcuts are blocked. Focus mode is global iff "Enter and Leave Focus
  /// mode with the same shortcut" is on and the preference isn't Prefer Website.
  public func isGlobal(_ id: CommandID) -> Bool {
    if id == .focusMode {
      let s = settings.settings
      return s.mergeEnterAndExitFocusMode && s.shortcutPreference != .preferWebsite
    }
    return registry[id]?.global ?? false
  }

  public func isLayerBehind(_ id: CommandID) -> Bool {
    registry[id]?.layerBehind == true
  }

  /// Row for a command (nil when it has none or is inactive).
  public func row(_ id: CommandID) -> CommandRow? {
    definition(id).flatMap { registry.row(of: $0, in: self, cached: paletteCachesFixedRows) }.map { withChosenIcon(id, $0) }
  }

  /// `row` with the person's icon for `id`, when one is chosen and this Mac draws it (`chosenIcon`).
  public func withChosenIcon(_ id: CommandID, _ row: CommandRow) -> CommandRow {
    guard let icon = chosenIcon?(id) else { return row }
    var row = row
    row.icon = icon
    row.iconChosen = true
    return row
  }

  /// Human-readable title for any command, falling back to shortcut-only names for Settings-only commands.
  public func commandTitle(for id: CommandID) -> String? {
    row(id)?.title ?? Commands.shortcutOnlyName(id, rowTitles: [:])
  }

  /// The keycaps a row shows: its fixed shortcut or the command's current shortcut.
  public func rowShortcutStrings(_ id: CommandID, row: CommandRow) -> [String] {
    row.fixedShortcut.map(shortcuts.keycaps(for:)) ?? shortcuts.keycaps(for: id)
  }

  // MARK: Focus & shortcut mode

  public var focusSnapshot: KeyboardFocusSnapshot {
    if let focusSnapshotProvider { return focusSnapshotProvider() }
    let responder: KeyboardFocusSnapshot.Responder = context.focusedArea == .app ? .window : .webContent(context.focusedArea)
    let window: KeyboardFocusSnapshot.Window = context.miniWindowTabID.map { .miniWindow(tabID: $0) } ?? .main
    return KeyboardFocusSnapshot(window: window, responder: responder, editableFocused: context.isEditableFocused)
  }

  /// Which mapping applies (strict), or `nil` (no Dew shortcuts; the key goes to
  /// the responder). `overPageTyping`: a page's or an extension popup's field being typed in doesn't count (Chrome's
  /// reserved shortcuts, which it runs before a popup's page as before a tab's).
  public func strictMappingState(_ snapshot: KeyboardFocusSnapshot, overPageTyping: Bool = false) -> ShortcutMappingState? {
    let override = keyboard.overrideMode
    let appFieldFocused: Bool = {
      switch snapshot.responder {
      case .webContent, .window, .findField: return false
      case .textField, .devTools, .extensionPopup: return true
      }
    }()
    // Typing in a web view — a page or an extension popup — or in the find bar's field over a
    // page: no Dew shortcuts.
    let webViewFocused = (snapshot.isWebContent || snapshot.responder == .extensionPopup) && !overPageTyping && snapshot.editableFocused
      || (snapshot.responder == .findField && !overPageTyping)
    if case .miniWindow(let tabID) = snapshot.window {
      // A sign-in popup or a Peek over the mini-window's page: its own commands, like the main window's.
      if context.popupModalTabID != nil { return (!webViewFocused || override) && !appFieldFocused ? popupState(inMiniWindow: true) : nil }
      let modalInMiniWindow = modals.showingInMiniWindowTabID == tabID || context.isMiniWindowPrompting(tabID)
      return (!webViewFocused || override) && !appFieldFocused && !modalInMiniWindow ? .popout : nil
    }
    if modals.modal?.isPopup == true || context.popupModalTabID != nil {
      return (!webViewFocused || override) && !appFieldFocused ? popupState(inMiniWindow: false) : nil
    }
    let extensionPopupFocused = snapshot.responder == .extensionPopup
    let noBlockingModal = (modals.modal == nil || modals.showingInMiniWindow) && !context.isShowingUIModal
    if (!webViewFocused || override) && (extensionPopupFocused || !appFieldFocused) && noBlockingModal { return .app }
    return nil
  }

  public func guaranteedMappingState(_ snapshot: KeyboardFocusSnapshot) -> ShortcutMappingState {
    if case .miniWindow = snapshot.window { return context.popupModalTabID != nil ? popupState(inMiniWindow: true) : .popout }
    if modals.modal?.isPopup == true || context.popupModalTabID != nil { return popupState(inMiniWindow: false) }
    return .app
  }

  /// The mapping of the pop-up in front: a Peek's (its own keys, then the app's that work over a Peek: ⌘T, ⌃Tab, a
  /// workspace…, `ShortcutStore.peekMapping`), or another pop-up's (a sign-in's, one over a Peek), which keeps its own
  /// keys only: a page switch would close the Peek under it, and the sign-in with it.
  private func popupState(inMiniWindow: Bool) -> ShortcutMappingState {
    guard modals.modal?.isPopup != true, context.popupModalIsPeek else { return .popup }
    return inMiniWindow ? .miniWindowPeek : .peek
  }

  /// `ignoringOverride`: as if the override key were up.
  public func shortcutMode(ignoreTextField: Bool = false, includePanelOverride: Bool = false, snapshot: KeyboardFocusSnapshot? = nil,
                           ignoringOverride: Bool = false) -> ShortcutMode {
    let snapshot = snapshot ?? focusSnapshot
    let chrome = context.chrome
    return ShortcutModePreference.mode(ShortcutModeInputs(
      preference: settings.settings.shortcutPreference,
      overrideMode: keyboard.overrideMode && !ignoringOverride,
      focusMode: chrome.focusMode,
      ignoreTextField: ignoreTextField,
      includePanelOverride: includePanelOverride,
      mappingState: guaranteedMappingState(snapshot),
      firstResponderIsWebContent: snapshot.isWebContent,
      webContentEditableFocused: snapshot.editableFocused,
      chromePeeking: chrome.leftPanelShowing || chrome.topBarShowing
    ))
  }

  public var currentShortcutMode: ShortcutMode { shortcutMode() }

  public var overrideFlag: ShortcutModifiers { settings.settings.overrideModifier.flag }

  // MARK: Override key

  /// The override key is held where the website has the keys without it (a page's field being typed in, Focus mode,
  /// "Always the website"): holding it is what gives them to Dew, so the sidebar peeks and the page dims. Where Dew has
  /// them anyway it changes nothing, and nothing shows.
  public var overrideGivesDewTheKeys: Bool {
    keyboard.overrideMode && shortcutMode(ignoringOverride: true) == .preferWebsite
  }

  /// Override key held: Dew has the keys everywhere (`ShortcutModePreference.mode`). The app mirrors it into its focus
  /// state (sidebar peek after 0.08 s where that gives Dew the keys, restored on release).
  public func setOverrideMode(_ on: Bool) {
    guard keyboard.overrideMode != on else { return }
    keyboard.overrideMode = on
    context.overrideModeDidChange(on)
  }

  // MARK: Focus mode

  public func toggleFocusMode() {
    guard context.chrome.walkthroughComplete else { return }
    let turningOn = !context.chrome.focusMode
    context.setFocusMode(turningOn)
    // Only "Dew (not in Focus)" changes sides with Focus mode; under the others the same side wins either way, so
    // there's nothing "now preferred" to say.
    let preferred = currentShortcutMode == .preferDew ? "Dew" : "Website"
    let subtitle = settings.settings.shortcutPreference == .preferWebsiteInFocusMode ? "\(preferred) shortcuts are now preferred." : nil
    if turningOn {
      context.showToastSoon(ToastRequest(title: "Focus mode activated", subtitle: subtitle, icon: "target",
                                     importance: .critical, sentiment: .default, showDismiss: false, primary: true))
    } else {
      context.showToastSoon(ToastRequest(title: "Left Focus mode", subtitle: subtitle, icon: "circle.slash",
                                     importance: .critical, sentiment: .negative, showDismiss: false, primary: true))
    }
  }

  // MARK: Lazy Search

  /// `command` opens the command bar, so keys typed right after its shortcut are meant for its field: the commands that
  /// always do (`CommandID.opensCommandBar`), the ⌘ number that is Quick's (it is Q, `goToWorkspace(_:)`), and workspace
  /// switches when "When switching workspaces" is New page.
  public func opensCommandBar(_ command: CommandID) -> Bool {
    if CommandID.opensCommandBar.contains(command) { return true }
    let numbered = context.numberedWorkspaceIDs.prefix(9)
    if let index = numbered.firstIndex(of: Workspace.quickWorkspaceId), command == .goToWorkspace(index) { return true }
    guard context.workspaceSwitchLanding == .newPage else { return false }
    if command == .nextWorkspace || command == .previousWorkspace { return true }
    if let index = (0..<9).first(where: { command == .goToWorkspace($0) }), index < numbered.count {
      let target = numbered[index]
      return target != context.currentWorkspaceID && target != Workspace.agentsWorkspaceId
        && target != Workspace.playgroundWorkspaceID
    }
    return false
  }

  /// `modal` is the New Page's own search (`NewPageSearchLook`): a New Page's bar (`createLastTab`, which only ⌘T, a
  /// New Page click and New Side Page ask for) bound to its page (`LazySearchRequest.newPageID`), while that page is
  /// still the fresh New Page its pane shows. The page card shows it, not the modal layer.
  public func isEmbeddedNewPageSearch(_ modal: Modal?) -> Bool {
    guard case .lazySearch(let request)? = modal, let page = request.newPageID else { return false }
    return showsOwnSearch(request, page: page)
  }

  /// A New Page's bar for `page` can be its own search there, an incognito New Page's and the tour's too: `page` is the
  /// fresh New Page shown in the bar's pane (not navigated, closed, popped out or switched away from; the Side Page's
  /// only while the split screen shows it). Never a floating bar over a New Page.
  private func showsOwnSearch(_ request: LazySearchRequest, page: UUID) -> Bool {
    guard request.createLastTab, !request.opensInMiniWindow, request.tabID == nil, request.filter == nil else { return false }
    let inSide = request.modifiers?.contains(.side) == true
    guard (inSide ? context.secondaryTabID : context.primaryTabID) == page, !inSide || context.sidePageShown,
          let tab = context.tab(page) else { return false }
    return tab.isFreshNewPage && !tab.isPoppedOut
  }

  /// `modal` was presented as a New Page's own search (`LazySearchRequest.newPageID`): shown in its page, or about to go
  /// because the page left (`dropEmbeddedNewPageSearchIfNotItsPages`). Never drawn over the window as a floating bar.
  public func isNewPageSearchSession(_ modal: Modal?) -> Bool {
    guard case .lazySearch(let request)? = modal else { return false }
    return request.newPageID != nil
  }

  /// The app's say: false while the tour has a card in this window. A search that's up hides that card, so there the New
  /// Page's own search shows only when the person (or Show me) opens it, never by itself after a bar or dialog closes.
  public var newPageSearchComesBackByItself: () -> Bool = { true }

  /// A Lazy Search over the page is up (Space's, ⌘J's, ⌘K's, ⌘L's): not the New Page's own
  /// search, which stays under such a bar. The keys that open a bar close only this one.
  public var floatingLazySearchShown: Bool { modals.modal?.isLazySearch == true && !isNewPageSearchSession(modals.modal) }

  /// The New Page's own search is up but isn't its page's any more, and goes (dismissed: nothing else is discarded, and
  /// the field keeps its words for the page coming back): its page left the pane (a sidebar or workspace click, a swipe,
  /// an agent's or the CLI's open, a navigation in place, a tab switch, the page closed, the split screen closed or
  /// showing something else), or the keyboard is in the other
  /// pane's page (`keyboardIn`), whose Esc and keys are that page's. True when it went.
  @discardableResult
  public func dropEmbeddedNewPageSearchIfNotItsPages(keyboardIn area: FocusArea? = nil) -> Bool {
    guard case .lazySearch(let request)? = modals.modal, let page = request.newPageID else { return false }
    let inSide = request.modifiers?.contains(.side) == true
    let otherPane: FocusArea = inSide ? .primary : .secondary
    guard !showsOwnSearch(request, page: page) || area == otherPane else { return false }
    modals.dismiss()
    return true
  }

  /// The New Page in this pane can be given up for something to go back to: Quick's way back, a workspace that
  /// closes when empty, another page of the pane, or, for the Side Page's, the main pane's page (its Esc closes
  /// the split and the keyboard goes back there). A sole ordinary New Page has nowhere to go.
  public func embeddedNewPageCanGoBack(inSide: Bool) -> Bool {
    guard let page = (inSide ? context.secondaryTabID : context.primaryTabID).flatMap({ context.tab($0) }), page.isFreshNewPage,
          let workspace = context.currentWorkspace else { return false }
    if workspace.isQuick || workspace.closesWhenEmpty { return true }
    if inSide, context.primaryTabID != nil { return true }
    return context.tabs(inWorkspace: workspace.id).contains { $0.id != page.id && $0.isInSideView == inSide && !$0.isPendingDeletion }
  }

  /// The New Page's own search comes back once nothing is over it: a bar or a dialog over the page closed, or a
  /// finish left the page shown (an on-Mac answer copied, a setting changed), which starts it again as a usable empty
  /// field. Only on a New Page that showed its own search (⌘T's, Q's, a New Page click's, New Side Page's) and, under
  /// Modern, whose search its Esc didn't leave (Classic, switched to since,
  /// shows it again), in the pane that has the keyboard, else the one the last search was in; only where the page's own
  /// search may show, with no modal up, and not under the tour's card (`newPageSearchComesBackByItself`). True when it
  /// presented one.
  @discardableResult
  public func restoreEmbeddedNewPageSearch() -> Bool {
    guard modals.modal == nil, newPageSearchComesBackByItself() else { return false }
    let inSide = ownSearchPaneIsSide
    guard let page = inSide ? context.secondaryTabID : context.primaryTabID, ownSearch.pages.contains(page),
          shortcuts.mappingMode != .modern || !ownSearch.left.contains(page),
          ownSearchRequest(inSide: inSide) != nil else { return false }
    presentLazySearch(inSide: inSide, createLastTab: true)
    return true
  }

  /// The pane whose New Page's own search the keys are for: the one with the keyboard, else the one the last search was in.
  private var ownSearchPaneIsSide: Bool {
    let sideShown = context.secondaryTabID != nil && context.sidePageShown
    switch context.focusedArea {
    case .primary: return false
    case .secondary: return sideShown
    case .app: return sideShown && ownSearch.lastInSide
    }
  }

  /// Which of Lazy Search's keys reached a New Page's own search (`toggleNewPagesOwnSearch`): the plain one's (Space, /,
  /// ⌘J, ⌥⌘N in the window, the sidebar's search button), the Side Page's (⇧Space, ⇧/: its ⇧ chip, opening what's
  /// picked in a Side Page), or a mode's (⌘K's commands, ⌘Y's history, bookmarks, quick actions).
  public enum NewPageSearchKey: Equatable, Sendable {
    case plain, side
    case mode(LazySearchFilter)
  }

  /// A New Page in front: Lazy Search's keys are its own search's, never a second bar over it, in both styles. Not up,
  /// they bring it up with the caret, in their mode or with their ⇧ chip. Up, under Modern, the plain one leaves it as
  /// Esc does, cleared, and Dew has the keys; a mode's or the ⇧ chip's key puts the field in it, and again (already in
  /// it) leaves. Leaving with these keys keeps the New Page, any New Page (only Esc gives one up). Up, under Classic,
  /// they never leave the field: the plain one goes back to the plain search, what's typed kept; a mode's key puts the
  /// field in it, and again goes back to the plain search; the ⇧ chip's turns the chip on and off; the caret stays where
  /// it was. True when they did; another page, a mini-window with the keys, or anything else up: false, their bar as
  /// before.
  @discardableResult
  public func toggleNewPagesOwnSearch(_ key: NewPageSearchKey = .plain, keyboardShortcut: Bool = false) -> Bool {
    // A mini-window with the keys: its bar, never the browser window's New Page.
    guard context.miniWindowTabID == nil else { return false }
    if isEmbeddedNewPageSearch(modals.modal), case .lazySearch(let request)? = modals.modal, let page = request.newPageID {
      let classic = shortcuts.mappingMode != .modern
      guard let model = currentLazySearchModel() else {
        if key == .plain, !classic { leaveNewPagesOwnSearch(page) }
        return true
      }
      // The modifiers of the key that got here (⇧⌘K's ⇧) don't count in the search that's up.
      model.ignoreHeldModifiers()
      if classic {
        switch key {
        case .plain:
          model.returnToPlainSearch()
        case .side where model.openingModifiers.contains(.side):
          break   // The Side Page's own search: what's picked already opens there, and stays so.
        case .side where model.lockedModifiers.contains(.side):
          model.lockedModifiers.remove(.side)
        case .side:
          model.lockedModifiers = .side
        case .mode(let filter) where Self.sameMode(model.filter, filter):
          model.filter = nil
        case .mode(let filter):
          model.enterMode(.filter(filter))
        }
        model.requestFieldCaret()
        return true
      }
      switch key {
      case .plain:
        leaveNewPagesOwnSearch(page)
      case .side where model.lockedModifiers.contains(.side):
        leaveNewPagesOwnSearch(page)
      case .side:
        model.lockedModifiers = .side
        model.requestFieldFocus()
      case .mode(let filter) where Self.sameMode(model.filter, filter):
        leaveNewPagesOwnSearch(page)
      case .mode(let filter):
        model.enterMode(.filter(filter))
        model.requestFieldFocus()
      }
      return true
    }
    let inSide = ownSearchPaneIsSide
    // Another bar or dialog up over the New Page (Shelves, Reword's bar) gives way to its own search, as it gave way to the
    // bar these keys opened before; not one shown in a mini-window.
    guard !modals.showingInMiniWindow, ownSearchRequest(inSide: inSide) != nil else { return false }
    presentLazySearch(inSide: inSide, createLastTab: true, keyboardShortcut: keyboardShortcut)
    // Its model is the presentation's from the start (the app makes it as the modal is presented).
    if isEmbeddedNewPageSearch(modals.modal), let model = currentLazySearchModel() {
      switch key {
      case .plain: break
      case .side: model.lockedModifiers = .side
      case .mode(let filter): model.enterMode(.filter(filter))
      }
    }
    return true
  }

  /// Modern: a click out of the New Page's own search (the sidebar's or the top bar's empty space, `EmptyChromeClick`;
  /// the New Page around its field) can leave it (`leaveNewPagesOwnSearchOnClickOut`).
  public var clickOutLeavesNewPagesOwnSearch: Bool {
    shortcuts.mappingMode == .modern && context.miniWindowTabID == nil && isEmbeddedNewPageSearch(modals.modal)
  }

  /// Modern: a click out of the New Page's own search leaves it as Esc does, but what's typed and its mode stay, for
  /// when it comes back (Lazy Search's keys, ⌘T, ⌘L, a click on its field). The page stays and Dew has the keys. True
  /// when it left one.
  @discardableResult
  public func leaveNewPagesOwnSearchOnClickOut() -> Bool {
    guard clickOutLeavesNewPagesOwnSearch, case .lazySearch(let request)? = modals.modal, let page = request.newPageID else { return false }
    leaveNewPagesOwnSearch(page, clearing: false)
    return true
  }

  /// ★ in any shelf or folder is bookmarks' mode, as its key goes.
  private static func sameMode(_ shown: LazySearchFilter?, _ asked: LazySearchFilter) -> Bool {
    if case .bookmarks? = shown, case .bookmarks = asked { return true }
    return shown == asked
  }

  /// Modern leaves the New Page's own search on `page` (Esc and Lazy Search's keys `clearing` what's in it, a click out
  /// keeping it): it closes, the page stays, and it doesn't come back by itself until asked for
  /// (`restoreEmbeddedNewPageSearch`).
  private func leaveNewPagesOwnSearch(_ page: UUID, clearing: Bool = true) {
    if clearing { currentLazySearchModel()?.clearForLeaving() }
    ownSearch.left.insert(page)
    modals.dismiss()
  }

  /// A click on a New Page's field in `inSide`'s pane: its own search opens there, the New Page's own entry point (a page
  /// no search was shown on yet too). True when it presented one.
  @discardableResult
  public func openEmbeddedNewPageSearch(inSide: Bool) -> Bool {
    guard modals.modal == nil, ownSearchRequest(inSide: inSide) != nil else { return false }
    presentLazySearch(inSide: inSide, createLastTab: true)
    return true
  }

  /// The New Page's own search for the page `inSide`'s pane shows, when it can be one there (`showsOwnSearch`).
  private func ownSearchRequest(inSide: Bool) -> LazySearchRequest? {
    guard let page = inSide ? context.secondaryTabID : context.primaryTabID else { return nil }
    let request = LazySearchRequest(modifiers: inSide ? .side : nil, createLastTab: true, newPageID: page)
    return showsOwnSearch(request, page: page) ? request : nil
  }

  /// Lazy Search's own ⌘ keys (⌘J in both styles) pressed while a Lazy Search bar has the keyboard
  /// (`KeyEventPipeline`): they close the plain one, and make any other (history, commands, the Side Page's, a page's
  /// address) the plain one. Over a New Page under Modern they are its own search's (`toggleNewPagesOwnSearch`).
  public func toggleQuickSearch(keyboardShortcut: Bool = true) {
    if toggleNewPagesOwnSearch(keyboardShortcut: keyboardShortcut) { return }
    if case .lazySearch(let request)? = modals.modal, request.isPlain, floatingLazySearchShown {
      modals.dismissCancelled()
    } else {
      presentLazySearch(keyboardShortcut: keyboardShortcut)
    }
  }

  public func presentLazySearch(inSide: Bool = false, createLastTab: Bool = false, keyboardShortcut: Bool = false) {
    // A New Page's bar is that page's own search where it can be (bound to it), else the floating bar as before.
    let own = createLastTab ? ownSearchRequest(inSide: inSide) : nil
    modals.present(.lazySearch(own ?? LazySearchRequest(modifiers: inSide ? .side : nil, createLastTab: createLastTab)),
                   keyboardShortcut: keyboardShortcut)
    // The pane's New Page now has its own search: a bar over it closing leaves it, and it comes back there. Pages
    // gone or used since are forgotten.
    if let page = own?.newPageID, isEmbeddedNewPageSearch(modals.modal) {
      let window = ownSearch
      window.pages = window.pages.filter { context.tab($0)?.isFreshNewPage == true }
      window.pages.insert(page)
      window.left = window.left.filter { context.tab($0)?.isFreshNewPage == true }
      window.left.remove(page)
      window.lastInSide = inSide
    }
  }

  /// What this window (its context) remembers of the New Page's own search: the New Pages that showed it
  /// (`presentLazySearch`: a bar over one closing doesn't give it up, and only they get it back,
  /// `restoreEmbeddedNewPageSearch`), and whether it last showed in the Side Page (where it comes back when the keyboard is
  /// in neither pane: a bar or a dialog over a Side New Page closed). Each window its own.
  private var ownSearch: OwnSearchMemory {
    if let memory = ownSearchByWindow.object(forKey: context) { return memory }
    let memory = OwnSearchMemory()
    ownSearchByWindow.setObject(memory, forKey: context)
    return memory
  }
  private let ownSearchByWindow = NSMapTable<AnyObject, OwnSearchMemory>.weakToStrongObjects()

  /// ⌥⌘N from another app: Lazy Search alone, opening what's picked in a mini-window (`LazySearchRequest.opensInMiniWindow`).
  public func presentQuickSearch() {
    modals.present(.lazySearch(LazySearchRequest(opensInMiniWindow: true)))
  }

  /// Lazy Search prefilled with the URL (or the decoded query of a search on the preferred engine),
  /// Replace locked (+ Split Screen for side tabs); toggles when identical. The request names the page and its workspace:
  /// what's entered goes to that page, wherever it is (a mini-window).
  public func editTabURL(_ tabID: UUID, keyboardShortcut: Bool = false) {
    // A New Page showing its own search: that field is its address field; it takes the keyboard, its text selected.
    if isEmbeddedNewPageSearch(modals.modal), case .lazySearch(let request)? = modals.modal, request.newPageID == tabID {
      currentLazySearchModel()?.requestFieldFocus()
      return
    }
    // A New Page whose search isn't up (Modern's Esc left it, it never opened: a New Page restored at launch, or another
    // bar or dialog is over it): its own search opens, the page's address field, never a Lazy Search over the New Page.
    let inSide = context.secondaryTabID == tabID
    if !modals.showingInMiniWindow, ownSearch.left.contains(tabID) || context.tab(tabID)?.isFreshNewPage == true,
       ownSearchRequest(inSide: inSide)?.newPageID == tabID {
      presentLazySearch(inSide: inSide, createLastTab: true, keyboardShortcut: keyboardShortcut)
      return
    }
    guard let tab = context.tab(tabID), var text = tab.url?.absoluteString else { return }
    if let terms = settings.settings.preferredSearchEngine.searchTerms(in: text) { text = terms }
    let modifiers: LazySearchModifiers = tab.isInSideView ? [.here, .side] : .here
    let request = LazySearchRequest(text: text, modifiers: modifiers, isPrivate: tab.isPrivate, tabID: tab.id,
                                    workspaceID: tab.workspaceID ?? tab.privateWorkspaceID)
    if modals.modal == .lazySearch(request) {
      modals.dismiss()
    } else {
      modals.present(.lazySearch(request), keyboardShortcut: keyboardShortcut)
    }
  }

  // MARK: Nudges
  //
  // Both were toasts shown every time. Now they are chances Tips count (`HintEvent.shortcutChance`): the engine shows
  // "Next time, use the shortcut!" / "Next time, try the Dew way!" after a few, paced like any hint, and never again
  // once the person uses the key (`HintID.shortcut`, `.dewWay`).

  /// A panel was opened with the pointer and its command has a key the person could have used.
  public func shortcutNudge(for id: CommandID) {
    guard shortcuts.displayShortcut(for: id) != nil else { return }
    hints.report(.shortcutChance(id, classic: false))
  }

  /// The command a Modern-mode classic alias stands for, when Dew has another key for it (⌘Z for Z): what "the Dew
  /// way" would teach. Nil for any other shortcut.
  public func classicAliasCommand(for usedShortcut: Shortcut) -> CommandID? {
    guard let classic = shortcuts.modernClassicAlias(for: usedShortcut),
          // Compared as the mapping has it (French ⌘[ is ⌘[, whatever its key reads).
          let hint = shortcuts.hintShortcut(for: classic.command), hint != usedShortcut, shortcuts.onLayout(hint) != usedShortcut
    else { return nil }
    return classic.command
  }

  /// A Modern-mode classic alias was used where the command has a Dew key.
  public func classicShortcutNudgeIfNeeded(for usedShortcut: Shortcut) {
    guard let command = classicAliasCommand(for: usedShortcut) else { return }
    hints.report(.shortcutChance(command, classic: true))
  }

  /// Change the default mapping. Switching to Modern forces single-key shortcuts on; switching to Classic turns
  /// single-key shortcuts off by default (opt-in in Settings › Shortcuts). Switching style also moves "When shortcuts
  /// clash" to the new style's default, also when it was picked by hand.
  public func setMappingMode(_ mode: ShortcutMappingMode) {
    var updated = settings.settings
    updated.switchMappingMode(to: mode)
    settings.settings = updated
    shortcuts.rebuild()
  }

  /// "When shortcuts clash" picked by hand (Preferences, `dew settings`): kept until the shortcut style next changes,
  /// which moves it to that style's default (`setMappingMode`).
  public func setShortcutPreference(_ preference: ShortcutModePreference) {
    settings.settings.shortcutPreference = preference
  }
}

extension CommandEnvironment: ModalCenterDelegate {
  public func modalCenterLazySearchClickOut(keyboardShortcut: Bool) {
    // Remove the fresh new pages (no undo); Q's goes back to where Q was pressed (`BrowserActions.discardNewPage`); leave an
    // empty incognito workspace that closes. The New Page's own Esc gives up only its pane's page; a bar over a New
    // Page that showed its own search (Space, ⌘J) leaves it and its search as they are; a New Page with only the
    // floating bar over it goes, as before.
    var panes = [context.primaryTabID, context.secondaryTabID].filter { $0.map { !ownSearch.pages.contains($0) } ?? false }
    if isEmbeddedNewPageSearch(modals.modal), case .lazySearch(let request)? = modals.modal {
      panes = [request.modifiers?.contains(.side) == true ? context.secondaryTabID : context.primaryTabID]
    }
    let going = panes.compactMap { $0 }.filter { context.tab($0)?.isFreshNewPage == true }
    // A private window's own workspace this would empty (Esc on the New Page New Private Window opened it with, nothing
    // else in it): the window closes, its workspace going with it as a window leaving it takes it, rather than the
    // workspace closing under the window and the window showing another. Not the last window, whose close quits.
    if context.isPrivateWindowOnItsWorkspace, context.hasOtherBrowserWindow, let workspace = context.currentWorkspace,
       workspace.closesWhenEmpty, !going.isEmpty, context.tabs(inWorkspace: workspace.id).allSatisfy({ going.contains($0.id) }) {
      context.closeWindow()
      return
    }
    for tabID in going { context.discardNewPage(tabID) }
    if let workspace = context.currentWorkspace, workspace.closesWhenEmpty, context.tabs(inWorkspace: workspace.id).isEmpty {
      context.goToLastAccessedWorkspace()
    } else if let workspace = context.currentWorkspace, workspace.isQuick, context.tabs(inWorkspace: workspace.id).isEmpty {
      // Lazy Search canceled over an empty Quick with no New Page of its own (⌘L there): Quick closes as with its last
      // page.
      context.leaveEmptyQuick()
    }
  }

  /// The New Page's own search: a click never closes it (on its picture it keeps the field and the text). Under Modern
  /// one Esc leaves it, as it leaves a page's field (design rule M12), whatever is in it: what's typed and any mode go,
  /// and the page is given up where there's something to go back to. A sole ordinary New Page (a new workspace's)
  /// stays, its search closed and Dew's keys, single keys too, working on it; it doesn't come back by itself
  /// (`restoreEmbeddedNewPageSearch`) until the person asks for it: a click on its field, ⌘T, ⌘L, a New Page click,
  /// Lazy Search's keys (`toggleNewPagesOwnSearch`). A click out leaves it too, keeping what's typed
  /// (`leaveNewPagesOwnSearchOnClickOut`). Under Classic, Esc steps out of a mode, then clears the text, then gives the
  /// page up where it can; a sole New Page's search stays open with the caret.
  public func modalCenterKeepsLazySearch(keyboardShortcut: Bool) -> Bool {
    guard isEmbeddedNewPageSearch(modals.modal), case .lazySearch(let request)? = modals.modal else { return false }
    guard keyboardShortcut else { return true }
    let inSide = request.modifiers?.contains(.side) == true
    if shortcuts.mappingMode == .modern {
      if embeddedNewPageCanGoBack(inSide: inSide) { return false }
      if let page = request.newPageID { leaveNewPagesOwnSearch(page) }
      return true
    }
    if let model = currentLazySearchModel(), model.stepOutOnEscape() { return true }
    return !embeddedNewPageCanGoBack(inSide: inSide)
  }

  public func modalCenterClosePopup() { run(.closePopup) }

  public func modalCenterToggleExtensionPopup(_ extensionID: String) {
    toggleExtensionPopup(extensionID)
    modals.dismiss()
  }

  public func modalCenterShouldBlur(for request: LazySearchRequest) -> Bool {
    request.modifiers?.contains(.here) != true && context.primaryTab?.isNewPage == false
  }

  public func modalCenterWillChange(from oldValue: Modal?, to newValue: Modal?) {
    if let oldValue, newValue != oldValue { modalDismissing?(oldValue, newValue) }
  }

  public func modalCenterDidChange(from oldValue: Modal?, to newValue: Modal?) {
    extensions?.modalDidChange(from: oldValue, to: newValue)
    if (oldValue == nil) != (newValue == nil) { context.modalPresentationDidChange(isPresented: newValue != nil) }
    if let newValue { modalPresented?(newValue, modals.modalID) }
    if newValue != nil { runCountAtModal = runCount }
    if let oldValue, newValue == nil { noteLeftEmptyHanded(oldValue) }
  }

  /// Someone who looked for a page in Lazy Search and left without picking anything (History's tip). Closing Help
  /// never counts as looking for browsing history; nor does ⌥⌘N's bar, an address being edited, or a filtered list.
  private func noteLeftEmptyHanded(_ closed: Modal) {
    guard hints.sink != nil, !hints.isAutomated else { return }
    switch closed {
    case .lazySearch(let request):
      guard !request.opensInMiniWindow, request.filter == nil, request.tabID == nil else { return }
      if closedLazySearchWasLeftEmpty?() == true { hints.signal(.lookedLost) }
    default:
      break
    }
  }
}

/// JavaScript run in pages for keyboard focus (design rule M12): leaving a page's field under Modern.
public enum PageFocusScripts {
  /// Leaves the focused field of the frame it runs in: blurs the deepest focused element (through open shadow roots; a
  /// frame element too, so a field in a child frame loses the focus from its parent's side). `hold`, the firm leave (a
  /// double Esc, a click on empty chrome): the page can't put the focus back into a field by script either (its
  /// `focus()` and `select()` on an editable element do nothing, and a field it focuses another way, such as
  /// `autofocus`, is blurred) until the person's next input that reaches the page, in any of its frames: a click or
  /// touch, or a key (not Esc, not a modifier alone; Dew's own keys never reach the page). A ⌘ or ⌃ key ends it only if
  /// the page takes it (focuses a field while it's handled, or `preventDefault`), since Dew may run it after the page
  /// passes on it. The page's own focus while it handles that input goes through (a button that focuses an editor in a
  /// frame, a ⌘K palette). It ends too when the document goes hidden; there is no timer. A new firm
  /// leave starts the hold over. "Editable" is `WebKitFocusScript`'s: a text input, a textarea, a select,
  /// contenteditable, role textbox. Each frame's hold is `window.__dewFieldHold`; its `endAll()` ends every frame's.
  public static func leaveField(hold: Bool) -> String {
    let holdPart = hold ? """
      const key = '__dewFieldHold', mark = '__dewFieldHoldEnd';
      if (window[key]) window[key].end();
      const methods = [[HTMLElement.prototype, 'focus'], [HTMLInputElement.prototype, 'select'],
        [HTMLTextAreaElement.prototype, 'select']];
      if (window.SVGElement) methods.push([SVGElement.prototype, 'focus']);
      const saved = methods.map(([o, n]) => [o, n, Object.getOwnPropertyDescriptor(o, n)]);
      const modifierKeys = new Set(['Shift', 'Meta', 'Control', 'Alt', 'AltGraph', 'CapsLock', 'Fn', 'FnLock', 'Hyper', 'Super', 'OS']);
      let ended = false, blurs = 0, since = 0;
      const hold = { inInput: false };
      // The person's input is being handled in this frame or a same-origin one above it (a click in the page that focuses
      // an editor in its frame).
      const inputNow = () => {
        let w = window;
        for (let i = 0; i < 32; i++) {
          try { const h = w[key]; if (h && h.inInput) return true; } catch (e) { return false; }
          if (w === w.parent) return false;
          w = w.parent;
        }
        return false;
      };
      // Every frame's hold: same-origin ones at once, cross-origin ones by a message.
      const endAll = () => {
        const visit = w => {
          try { if (w[key]) w[key].end(); } catch (e) { try { w.postMessage(mark, '*'); } catch (e2) {} }
          try { for (let i = 0; i < w.length; i++) visit(w[i]); } catch (e) {}
        };
        try { visit(window.top); } catch (e) { end(); }
      };
      const during = () => { hold.inInput = true; setTimeout(() => { hold.inInput = false; }, 0); };
      const onFocus = e => {
        const t = e.composedPath ? e.composedPath()[0] : e.target;
        if (!editable(t)) return;
        if (inputNow()) { endAll(); return; }
        const now = performance.now();
        if (now - since > 100) { since = now; blurs = 0; }
        // A page that takes the focus back on blur by a way the hold can't stop: later, not in a loop.
        if (++blurs <= 3) { t.blur(); return; }
        setTimeout(() => { if (!ended && editable(deepActive())) leave(); }, 50);
      };
      const onPointer = e => { if (!e.isTrusted) return; during(); endAll(); };
      const onKey = e => {
        if (!e.isTrusted || e.key === 'Escape' || modifierKeys.has(e.key)) return;
        during();
        if (!e.metaKey && !e.ctrlKey) endAll();
      };
      const onKeyHandled = e => { if (e.isTrusted && (e.metaKey || e.ctrlKey) && e.defaultPrevented) endAll(); };
      const onMessage = e => { if (e.data === mark) end(); };
      const onHidden = () => { if (document.hidden) endAll(); };
      function end() {
        if (ended) return;
        ended = true;
        for (const [o, n, d] of saved) if (d) Object.defineProperty(o, n, d);
        removeEventListener('focusin', onFocus, true);
        for (const t of ['pointerdown', 'mousedown', 'touchstart']) removeEventListener(t, onPointer, true);
        removeEventListener('keydown', onKey, true);
        removeEventListener('keydown', onKeyHandled, false);
        removeEventListener('message', onMessage, false);
        document.removeEventListener('visibilitychange', onHidden, true);
        if (window[key] === hold) delete window[key];
      }
      hold.end = end;
      hold.endAll = endAll;
      for (const [o, n, d] of saved) {
        if (!d || typeof d.value !== 'function') continue;
        const original = d.value;
        Object.defineProperty(o, n, { ...d, value: function () {
          if (!ended && editable(this)) {
            if (!inputNow()) return undefined;
            endAll();
          }
          return original.apply(this, arguments);
        } });
      }
      addEventListener('focusin', onFocus, true);
      for (const t of ['pointerdown', 'mousedown', 'touchstart']) addEventListener(t, onPointer, true);
      addEventListener('keydown', onKey, true);
      addEventListener('keydown', onKeyHandled, false);
      addEventListener('message', onMessage, false);
      document.addEventListener('visibilitychange', onHidden, true);
      Object.defineProperty(window, key, { value: hold, configurable: true });
    """ : ""
    return """
    (() => {
      const text = new Set(['text', 'search', 'email', 'password', 'url', 'tel', 'number']);
      const editable = el => !!el && el.nodeType === 1 && (el.isContentEditable || el instanceof HTMLTextAreaElement ||
        el instanceof HTMLSelectElement || (el instanceof HTMLInputElement && text.has(el.type)) ||
        String(el.getAttribute('role') || '').toLowerCase() === 'textbox');
      const deepActive = () => {
        let a = document.activeElement;
        while (a && a.shadowRoot && a.shadowRoot.activeElement) a = a.shadowRoot.activeElement;
        return a;
      };
      const leave = () => {
        const a = deepActive();
        if (a && a !== document.body && a !== document.documentElement && typeof a.blur === 'function') a.blur();
      };
      leave();
    \(holdPart)
    })();
    """
  }

  /// Ends a firm leave's hold in the frame it runs in (`leaveField`): run in every frame, it ends it for the page, in a
  /// frame the hold's own messages can't reach too.
  public static let endHold = "(() => { const h = window.__dewFieldHold; if (h) h.end(); })();"

  public static func isGoogleDocs(host: String?) -> Bool {
    guard let host else { return false }
    return host.contains("docs.google") || host.contains("sheets.google")
  }
}

public enum IconText {
  /// Answers by name (a symbol lookup creates an image; icon views ask on every render).
  private static let symbolNames = Mutex<[String: Bool]>([:])

  public static func isSFSymbol(_ name: String) -> Bool {
    guard !name.isEmpty else { return false }
    if let known = symbolNames.withLock({ $0[name] }) { return known }
    let isSymbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
    symbolNames.withLock { $0[name] = isSymbol }
    return isSymbol
  }

  public static func titleWithIcon(_ workspace: WorkspaceSummary, prefix: String? = nil, titleFirst: Bool = true) -> String {
    var title = workspace.title
    if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { title = "Unnamed workspace" }
    let icon = workspace.icon
    let titleAndIcon: String
    // Symbols (SF or the catalog's: the incognito hat; the Dew mark) aren't text.
    if !icon.isEmpty, !isSFSymbol(icon), DewSymbol(rawValue: icon) == nil, !Workspace.isIncognitoIcon(icon), !DewMark.drawsMark(icon) {
      titleAndIcon = titleFirst ? "\(title) \(icon)" : "\(icon) \(title)"
    } else {
      titleAndIcon = title
    }
    guard let prefix else { return titleAndIcon }
    return "\(prefix) \(titleAndIcon)"
  }
}

/// A window's memory of the New Page's own search (`CommandEnvironment.ownSearch`).
@MainActor
private final class OwnSearchMemory {
  var pages: Set<UUID> = []
  var lastInSide = false
  /// The New Pages whose search Modern left (Esc, Lazy Search's keys, a click out): it doesn't come back by itself on them
  /// until the person asks for it (a click on its field, ⌘T, ⌘L, Lazy Search's keys), which opens it again.
  var left: Set<UUID> = []
}
