import AppKit
import DewCore

/// Entry point the shell uses to host the command system: keyboard pipeline + monitors, modals (incl. Lazy Search),
/// menus. Create one per app with the active window's `CommandContext` (`retarget(to:)` when another browser window
/// becomes active), call `install()`, put `modalLayer` above the active window's content, and forward the engine's
/// unconsumed keys to `handleEngineKeyEvent`.
@MainActor
final class CommandSystem {
  let env: CommandEnvironment
  let pipeline: KeyEventPipeline
  let resolver: KeyboardFocusResolver
  let monitor: KeyboardMonitor
  let imageCache: CommandImageCache
  var suggestionsClient: any SearchSuggestionsFetching
  /// Set by `ExtensionsSystem` (extension popups / install prompt in the modal layer).
  weak var extensions: ExtensionsSystem?
  /// Set by `ImportSystem` (the "Migrate browser" / "Import …" modal).
  weak var importer: ImportSystem?
  /// Set by `PasswordsSystem` (credentials / save-password / import-passwords modals, Preferences › Passwords).
  weak var passwords: PasswordsSystem?
  /// Site preferences (Preferences › Websites › Settings, website settings list, page settings popover). Set by the app:
  /// `SitePreferencesHost(store: LibrarySitePreferenceStore(library:onChange:), engine: engine)`.
  var sitePreferences: SitePreferencesHost?
  /// The command modal layer's own hosting view, laid out at once when a key opens the bar: the active window's
  /// (`CommandLayer`, in its frame view), or with `DEW_COMMAND_LAYER_IN_ROOT=1` the one in its root
  /// (`CommandModalLayerHost`).
  var modalHostingView: NSView? {
    if AppState.commandLayerInRoot { return modalHostingViewInRoot }
    guard let app = env.context as? AppState else { return nil }
    if app.commandLayerView == nil { app.ensureOverlayLayer?(.command) }
    return app.commandLayerView
  }
  /// `CommandModalLayerHost`'s hosting view (`DEW_COMMAND_LAYER_IN_ROOT=1`).
  weak var modalHostingViewInRoot: NSView?
  /// The modal backdrop showing now (`ModalBackdropLayer`), which goes at once with the Workspaces sheet as it closes.
  weak var modalBackdrop: ModalBackdropNSView?

  /// - Parameters:
  ///   - userDataDirectory: settings persist to `<dir>/commands.json` (isolated per `--user-data-dir`).
  ///   - networkSuggestions: fetch the search engine's own suggestions (disabled for tests/snapshots).
  init(context: any CommandContext, userDataDirectory: URL, networkSuggestions: Bool = true) {
    let translator = SystemKeyTranslator()
    let env = CommandEnvironment(context: context,
                                 settingsPersistence: JSONFileSettingsPersistence(url: userDataDirectory.appendingPathComponent("commands.json")),
                                 keyboardLayoutID: translator.currentLayoutID)
    if let custom = try? Data(contentsOf: userDataDirectory.appendingPathComponent("KeyboardMappings/custom.json")) {
      env.shortcuts.customLayoutTables = KeyboardLayouts.parseCustom(custom)
      env.shortcuts.rebuild()
    }
    self.env = env
    (context as? AppState)?.actions.shortcuts = env.shortcuts
    env.allowsBrowserCommands = { [weak env] in
      guard let app = env?.context as? AppState else { return true }
      return !app.requiresSignIn && app.onboarding == nil
    }
    // The person's icons (`CommandIcons`): every command row carries the one chosen for it.
    env.chosenIcon = { [weak env] id in
      guard let app = env?.context as? AppState else { return nil }
      return CommandIcons.icon(for: id, in: app.preferences.buttonLayout)
    }
    env.recentPages.onReveal = { [weak env] in (env?.context as? AppState)?.ensureOverlayLayer?(.command) }
    // Labels read the layout through it, and every rebuild asks it for macOS's keys for the shortcuts in use.
    env.shortcuts.translator = translator
    self.pipeline = KeyEventPipeline(env: env, translator: translator)
    self.resolver = KeyboardFocusResolver(context: context)
    self.monitor = KeyboardMonitor(pipeline: pipeline, resolver: resolver, translator: translator)
    self.imageCache = CommandImageCache { [weak env] url in await env?.context.image(for: url) }
    // Lazy Search in private browsing and archived incognito pages show only icons already on this Mac (`LazySearchView`,
    // `ArchivedWorkspacesModalView`).
    imageCache.offlineLoader = { [weak env] url in
      if let app = env?.context as? AppState { return await app.offlineImage(for: url) }
      return await FaviconLoader.shared.cachedImage(for: url)
    }
    // Whatever view shows it (Rename, a modal's list): a private page's icon never goes to the network, not even through
    // the cache's own fallback.
    imageCache.isOfflineOnly = { [weak env] url in (env?.context as? AppState)?.isPrivateIcon(url) ?? false }
    // Each engine's own suggestions (none for most), never Google's for another engine.
    self.suggestionsClient = networkSuggestions ? WebSuggestionsClient() : NoSuggestionsClient()
    env.focusSnapshotProvider = { [weak resolver] in
      resolver?.snapshot(for: NSApp.keyWindow) ?? KeyboardFocusSnapshot()
    }
    // Build the Lazy Search model (snapshot of tabs, history, commands) when the bar is presented, not inside the
    // modal layer's body: there, every model property read would become an observation dependency of the view.
    env.modalPresented = { [weak self] modal, modalID in
      // Hidden as the Workspaces sheet closed (`hideModalLayerUntilCommitted`): a modal presented since shows.
      if let view = self?.modalHostingView, view.alphaValue < 1 { view.alphaValue = 1 }
      // Opened from a page's video over its browser window: in front of the video, not behind it.
      if let self, let app = self.env.context as? AppState { app.endVideosOverBrowserWindow(for: modal, in: self.env.modals) }
      guard let self, case .lazySearch(let request) = modal else { return }
      self.lazySearchViewsWarm = true
      if let backend = self.env.backend, backend.currencyRates.rates == nil {
        Task { _ = await backend.currencyRates.refreshIfDue() }
      }
      let model = self.lazySearchModel(modalID: modalID, request: request)
      self.monitor.commandBarPresented()
      if !model.snapshot.tabIndexesMade { self.makeSnapshotIndexesAfterCommit(model, session: modalID) }
      if (request.createLastTab || request.filter == nil), !request.isPrivate, !request.opensInMiniWindow,
         let app = self.env.context as? AppState {
        let inSide = request.modifiers?.contains(.side) == true
        let replaceTarget: BrowserTab? = {
          guard request.tabID != nil || request.modifiers?.contains(.here) == true else { return nil }
          let id = request.tabID ?? (inSide ? app.secondaryTabID : app.primaryTabID)
          return id.flatMap { app.findTab($0) }
        }()
        // Never arm or preload over a tab that already has a live browser (Replace keeps its Back/Forward history),
        // an orphaned/favorite tab with no workspace, or any private tab/workspace.
        let armProfile: ProfileKind? = {
          if let target = replaceTarget {
            guard let targetWS = target.workspace, !targetWS.isPrivate, !app.runtime.isPrivate(target),
                  app.runtime.browser(for: target) == nil else { return nil }
            let profile = app.runtime.expectedProfile(for: target)
            return profile.isIncognito ? nil : profile
          }
          let ws: Workspace? = if let pinnedID = request.workspaceID {
            app.library.workspace(withID: pinnedID)
          } else {
            app.currentWorkspace
          }
          guard let ws, !ws.isPrivate else { return nil }
          let profile = ws.profileKind(forPage: UUID())
          return profile.isIncognito ? nil : profile
        }()
        if let profile = armProfile {
          let size = app.services.preferredBrowserSizeForNewPage(in: app, inSide: inSide)
          // Cmd+T arms right after the bar's first commit; Cmd+K/Space/Cmd+L-on-New-Page waits 150 ms so quick
          // open/Esc or tab-switch interactions pay 0 ms and 0 MB RAM while typing a URL gets a warm spare browser.
          let delay: Duration? = request.createLastTab ? nil : .milliseconds(150)
          app.runtime.armSpareBrowser(for: profile, preferredSize: size, after: delay)
          self.watchModelForPreload(model, session: modalID, app: app)
        }
      }
    }
    // Tips: the bar that just closed held a few words and nothing was picked (its model outlives it until the next one).
    env.closedLazySearchWasLeftEmpty = { [weak self] in self?.lazySearchSession?.model.wasLeftEmpty ?? false }
    // A key opened the bar: its card is laid out now, so its field takes the keyboard before the next key is read. The New
    // Page's own search is laid out in its page card: the modal layer's pass brings the window up to date for a new New
    // Page, then the page's host lays its bar out (a reused New Page needs no catch-up).
    monitor.layOutCommandBar = { [weak self] in
      guard let self else { return }
      self.modalHostingView?.layoutSubtreeIfNeeded()
      if self.env.isEmbeddedNewPageSearch(self.env.modals.modal) { NewPageSearchHost.layOutOpening(self.env.modals.modalID) }
    }
    // The New Page's own search steps through its model on Esc and ⌘T.
    env.currentLazySearchModel = { [weak self] in self?.currentLazySearchModel }
    // The tour's card steps aside while a search is up: while it has a card in this window (shown or stepped aside, not a
    // silenced tour's or one waiting for another launch), the New Page's own search there never comes back by itself.
    env.newPageSearchComesBackByItself = { [weak env] in
      guard let app = env?.context as? AppState, let card = app.hints?.tourCard, let window = app.window else { return true }
      return card.windowNumber != window.windowNumber
    }
    env.modalDismissing = { [weak self] modal, next in
      if case .lazySearch = modal {
        self?.cancelCommandPreload()
        (self?.env.context as? AppState)?.runtime.disarmSpareBrowserAfterDelay()
      }
      if modal == .workspaceOverview, next == nil { self?.hideModalLayerUntilCommitted() }
      self?.passwords?.autofill?.modalDismissing(modal)
    }
  }

  /// The Workspaces sheet leaves the screen in the frame of the key or click that closes it: the modal layer's view is
  /// hidden and that sent to the screen at once, before the sheet's views are taken down (on a big profile that took
  /// about 100 ms, during which the sheet stayed on screen). The empty layer shows again once the frame without the
  /// sheet is committed (`modalLayerShowsAfterCommit`, as the sheet goes), or with the next modal. The backdrop goes
  /// at once with it: still fading out when the layer shows again, it would bring the dim back for a moment, a flicker
  /// on close. It runs before the modal is cleared
  /// (`modalCenterWillChange`): the commit runs AppKit's layout, and after the clear that layout took the sheet down
  /// inside it, so the hide waited for it (~80 ms, wso-speed profile).
  private func hideModalLayerUntilCommitted() {
    guard let view = modalHostingView else { return }
    hiddenModalLayer = view
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    view.alphaValue = 0
    modalBackdrop?.hideNow()
    CATransaction.commit()
    CATransaction.flush()
  }

  /// The layer `hideModalLayerUntilCommitted` hid: each window has its own (`CommandLayer`), and the sheet can close as
  /// another window becomes active, before its `onDisappear` asks for it back.
  private weak var hiddenModalLayer: NSView?

  /// The hidden modal layer (`hideModalLayerUntilCommitted`) shows again after this pass's Core Animation commit.
  func modalLayerShowsAfterCommit() {
    let hidden = hiddenModalLayer
    hiddenModalLayer = nil
    guard let view = hidden ?? modalHostingView, view.alphaValue < 1 else { return }
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    guard let observer = CFRunLoopObserverCreateWithHandler(nil, activities, false, 2_000_001, { [weak view] _, _ in
      MainActor.assumeIsolated { view?.alphaValue = 1 }
    }) else {
      view.alphaValue = 1
      return
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  /// Install the NSEvent monitors. Browser windows (`MainWindow`) get every command; other windows only ⌘W/PiP.
  func install() {
    resolver.isBrowserWindow = { $0 is MainWindow }
    monitor.install()
    // History is re-indexed off the main actor after each change (`historyDidChange`): an opening reads the last one
    // indexed meanwhile. `AppServices.start` invokes `prewarmLazySearch()` once `historyIndex.load` completes.
    LazySearchSnapshot.opensOnIndexedHistory = ProcessInfo.processInfo.environment["DEW_COMMAND_OPEN_OLD"] != "1"
    // ★'s index follows Shelves: rebuilt off the main actor after each change, not by the next ⌘K.
    env.context.shelfLibrary?.onShelvesChange = { [weak self] in
      self?.shelvesRewarm.schedule(after: 0.3) { [weak self] in self?.prewarmShelves() }
    }
#if DEW_E2E
    Harness.hooks?.registerCommandDriver(self)
#endif
  }

  /// Another account's data opens in this process: the monitors and the command bar's hooks go (the next data has a
  /// command system of its own).
  func uninstall() {
    monitor.uninstall()
    CommandBarFieldRegistry.fieldTookKeyboard = nil
    CommandBarFieldRegistry.fieldDidEdit = nil
    CommandBarFieldRegistry.isCurrentSession = { _ in true }
    viewWarmUp.cancel()
    historyRewarm.cancel()
    shelvesRewarm.cancel()
    cancelCommandPreload()
    env.context.shelfLibrary?.onShelvesChange = nil
  }

  private var commandPreloadTask: Task<Void, Never>?
  private weak var commandPreloadModel: LazySearchModel?
  private var commandPreloadScheduler = CommandBarPreloadPolicy.SchedulerState()

  private func cancelCommandPreload() {
    commandPreloadModel?.onHighlightOrOptionsChanged = nil
    commandPreloadModel = nil
    env.keyboard.onCommandPreloadModifiersChanged = nil
    commandPreloadTask?.cancel()
    commandPreloadTask = nil
    commandPreloadScheduler.reset()
  }

  private static func monotonicMilliseconds() -> Int64 {
    Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
  }

  private struct LivePreloadTarget {
    let profile: ProfileKind
    let targetTabHasLiveBrowser: Bool
    let targetTabURL: URL?
    let workspaceIsPrivate: Bool
  }

  /// Resolves the live target workspace, privacy, and Chromium profile fresh on every check so a workspace switch
  /// while the bar is open or an unloaded favorite/private page never sends speculative requests with the wrong cookies.
  private static func resolveLivePreloadTarget(for model: LazySearchModel, app: AppState) -> LivePreloadTarget? {
    if model.highlightedOptionReplacesCurrentTab {
      guard let replaceTab = model.replaceTargetTabID.flatMap({ app.findTab($0) }),
            let tabWS = replaceTab.workspace, !tabWS.isPrivate, !app.runtime.isPrivate(replaceTab) else { return nil }
      let profile = app.runtime.expectedProfile(for: replaceTab)
      guard !profile.isIncognito else { return nil }
      return LivePreloadTarget(
        profile: profile,
        targetTabHasLiveBrowser: app.runtime.browser(for: replaceTab) != nil,
        targetTabURL: replaceTab.url,
        workspaceIsPrivate: tabWS.isPrivate
      )
    }
    let liveWS: Workspace?
    if let pinnedID = model.pinnedWorkspaceID {
      liveWS = app.library.workspace(withID: pinnedID)
    } else {
      liveWS = app.currentWorkspace
    }
    guard let liveWS, !liveWS.isPrivate else { return nil }
    let profile = liveWS.profileKind(forPage: UUID())
    guard !profile.isIncognito else { return nil }
    return LivePreloadTarget(
      profile: profile,
      targetTabHasLiveBrowser: true,
      targetTabURL: nil,
      workspaceIsPrivate: liveWS.isPrivate
    )
  }

  /// Watches Lazy Search's highlighted match with a confidence-tiered, non-resetting debounce and preloads
  /// high-confidence `https://` destinations into `TabRuntime`'s hidden muted spare browser.
  private func watchModelForPreload(_ model: LazySearchModel, session: UUID, app: AppState) {
    cancelCommandPreload()
    commandPreloadModel = model
    let schedule: @MainActor () -> Void = { [weak self, weak model, weak app] in
      guard let self, let model, let app else { return }
      // Never cancel a newer bar session's pending task if a retained previous model invokes this callback.
      guard self.env.modals.modalID == session, self.env.modals.modal?.isLazySearch == true else { return }
      let target = Self.resolveLivePreloadTarget(for: model, app: app)
      let plan: CommandBarPreloadPolicy.PreloadPlan? = target.flatMap { t in
        CommandBarPreloadPolicy.plan(
          for: model,
          preloadEnabled: app.preferences.preloadTopSites,
          targetWorkspaceIsPrivate: t.workspaceIsPrivate,
          targetTabHasLiveBrowser: t.targetTabHasLiveBrowser,
          targetTabURL: t.targetTabURL
        )
      }
      let alreadyPreloading: Bool = {
        guard let plan, let target else { return false }
        return app.runtime.isPreloadingSpare(matching: plan.url, for: target.profile)
      }()
      let action = self.commandPreloadScheduler.update(plan: plan, alreadyPreloadingMatch: alreadyPreloading,
                                                       nowMs: Self.monotonicMilliseconds())
      switch action {
      case .cancelPending:
        self.commandPreloadTask?.cancel()
        self.commandPreloadTask = nil
      case .keepExisting:
        return
      case let .schedule(_, key, waitMs):
        self.commandPreloadTask?.cancel()
        self.commandPreloadTask = Task { @MainActor [weak self, weak model, weak app] in
          if waitMs > 0 { try? await Task.sleep(for: .milliseconds(waitMs)) }
          guard !Task.isCancelled, let self else { return }
          self.commandPreloadScheduler.markFired(key: key)
          guard let model, let app else { return }
          guard self.env.modals.modalID == session, self.env.modals.modal?.isLazySearch == true else { return }
          guard let liveTarget = Self.resolveLivePreloadTarget(for: model, app: app) else { return }
          guard let confirmed = CommandBarPreloadPolicy.plan(
            for: model,
            preloadEnabled: app.preferences.preloadTopSites,
            targetWorkspaceIsPrivate: liveTarget.workspaceIsPrivate,
            targetTabHasLiveBrowser: liveTarget.targetTabHasLiveBrowser,
            targetTabURL: liveTarget.targetTabURL
          ), confirmed.key == key else { return }
          let size = app.services.preferredBrowserSizeForNewPage(in: app, inSide: model.openInSide)
          app.runtime.preloadInSpareBrowser(url: confirmed.url, for: liveTarget.profile, preferredSize: size)
        }
      }
    }
    model.onHighlightOrOptionsChanged = schedule
    env.keyboard.onCommandPreloadModifiersChanged = schedule
    schedule()
  }

  /// Tokenize / index history off the main actor so the first Lazy Search opens fast (call again after large history
  /// imports).
  func prewarmLazySearch(after delay: TimeInterval = 0) {
    Task { @MainActor [env] in
      if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
      await LazySearchSnapshot.prewarm(env)
      await LazySearchSnapshot.prewarmShelves(env)
      await Task.detached(priority: .utility) { CommandBarPreloadPolicy.prewarmSearchTemplates() }.value
    }
  }

  /// The opening's snapshot leaves its pages' search indexes for later (`LazySearchSnapshot.buildsTabIndexesLater`): they
  /// are worked out right after the main run loop's first Core Animation commit (2,000,000) with the opening's field in
  /// its window, the one that carries the card, so its first frame doesn't wait for them and a key typed after it
  /// doesn't either. A key typed before (in the same pass) reads them, which works them out then. Another bar, or none,
  /// by then: nothing (they're worked out at a read, if any).
  private func makeSnapshotIndexesAfterCommit(_ model: LazySearchModel, session: UUID) {
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 2_000_050) { [weak self, weak model] observer, _ in
      MainActor.assumeIsolated {
        guard let self, let model, self.env.modals.modalID == session, self.env.modals.modal?.isLazySearch == true else {
          CFRunLoopObserverInvalidate(observer)
          return
        }
        guard let field = CommandBarFieldRegistry.field, field.commandBarSession == session, field.window != nil else { return }
        CFRunLoopObserverInvalidate(observer)
        model.makeSnapshotIndexes()
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
  }

  private let viewWarmUp = DelayedAction()
  /// Set by the first Lazy Search presentation or warm-up.
  private var lazySearchViewsWarm = false

  /// Lays the command bar out once, detached from any window, so the first real presentation doesn't pay AppKit's
  /// first-use costs (view metadata, fonts, symbol images, text field) on top of its own (~15 ms at launch scale).
  /// Skipped once a Lazy Search was presented.
  func warmUpLazySearchViews() {
    guard !lazySearchViewsWarm, env.modals.modal == nil else { return }
    lazySearchViewsWarm = true
    let model = LazySearchModel(env: env, request: LazySearchRequest())
    layOutLazySearchOnce(model)
    // Its page indexes too: the first opening starts from their tokens (`LazySearchIndexCache.tabTokenSource`).
    model.makeSnapshotIndexes()
  }

  private let historyRewarm = DelayedAction()
  private let shelvesRewarm = DelayedAction()

  private func prewarmShelves() {
    Task { @MainActor [env] in await LazySearchSnapshot.prewarmShelves(env) }
  }

  /// History changed (visit recorded, reload): re-index it for Lazy Search once browsing settles, off the main actor, so
  /// the next presentation doesn't rebuild the history-derived lists itself (meanwhile it reads the history as last
  /// indexed). A reload can have removed pages: until it's indexed, the next presentation indexes it itself.
  func historyDidChange(reloaded: Bool = false) {
    if reloaded { env.lazySearchCache.forgetIndexedHistory() }
    currentLazySearchModel?.refreshAppScopesFromLiveHistory()
    historyRewarm.schedule(after: 35) { [weak self] in
      guard let env = self?.env else { return }
      Task { @MainActor in await LazySearchSnapshot.prewarm(env) }
    }
  }

  /// Forward `BrowserHandleDelegate.browser(_:handleKeyEvent:isPreDispatch:)` here.
  func handleEngineKeyEvent(_ event: NSEvent, isPreDispatch: Bool) -> Bool {
    monitor.handleEngineKeyEvent(event, isPreDispatch: isPreDispatch)
  }

  func run(_ id: CommandID) { env.run(id) }

  /// Another browser window became the active one: commands, the keyboard and Lazy Search act on it.
  func retarget(to context: any CommandContext) {
    env.retarget(to: context)
    resolver.context = context
  }

  // MARK: Modals

  private var lazySearchSession: (modalID: UUID, model: LazySearchModel)?

  /// The Lazy Search model of the presented command bar, if any.
  var currentLazySearchModel: LazySearchModel? {
    guard let session = lazySearchSession, session.modalID == env.modals.modalID, env.modals.modal?.isLazySearch == true else { return nil }
    return session.model
  }

  /// The Lazy Search model of the current presentation (one per `modalID`, so each presentation starts fresh).
  func lazySearchModel(modalID: UUID, request: LazySearchRequest) -> LazySearchModel {
    if let session = lazySearchSession, session.modalID == modalID { return session.model }
    // The New Page's own search coming back from under another bar or a dialog keeps its model, its text with it.
    if let kept = NewPageSearchHost.keptModel(for: request, env: env) {
      kept.ignoreHeldModifiers()   // Opened again: the modifiers of the keys that brought it back don't count.
      lazySearchSession = (modalID, kept)
      return kept
    }
    let model = LazySearchModel(env: env, request: request, suggestionsClient: suggestionsClient)
    lazySearchSession = (modalID, model)
    return model
  }
}
