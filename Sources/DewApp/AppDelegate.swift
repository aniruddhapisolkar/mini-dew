import AppKit
import CryptoKit
import os
import QuartzCore
import DewCore

/// Builds the shared `AppServices` with the engine it is given (CEF or mock), restores the
/// session and the browser windows, owns the menu bar and default-browser URL handling.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private var liveEngine: (any BrowserEngine)?
  private var pendingEngineFactory: (@MainActor (@escaping @MainActor () -> Void) -> any BrowserEngine)?
  var engine: any BrowserEngine { liveEngine! }
  /// This launch's options; `accountDirectory` follows the account data open now (`switchAccountData`).
  var options: LaunchOptions
  var services: AppServices?
  /// The first window's state, kept for the app's lifetime: long-lived hooks hold it (weakly) for the shared services,
  /// even once its window closed.
  var firstApp: AppState?
  /// The active browser window's state: what menus and commands act on.
  var appState: AppState? { services?.windows.active ?? firstApp }
  /// The active browser window's controller.
  var mainWindowController: MainWindowController? { appState.flatMap { services?.windows.controller(of: $0) } }
  var pendingURLs: [URL] = []
  /// A link from another app that came while the sign-in card was up (`AppState.requiresSignIn`): kept aside, one at a
  /// time (the newest replaces it), until the card and any setup after it have gone (`openHeldSignInLinkOnceSignedIn`).
  /// Not kept across a quit.
  var heldSignInLink: URL?
  /// The held link has waited through setup's pages (the card gave way to setup, here or in data closed since): it's
  /// added quietly, not opened (`AppEffects.addLinkFromOtherAppQuietly`).
  private(set) var heldSignInLinkWaitedForSetup = false
  /// Which watch of the card is the current one (an earlier one, or one on data closed since, does nothing).
  private var heldSignInLinkWatch = 0
  var commandSystem: CommandSystem?
  var menuBar: MenuBarBuilder?
  /// Import from other browsers (`CommandSystem.importer` is weak).
  var importer: ImportSystem?
  var offerImport = false
  var onboarding: OnboardingSystem?
  var passwords: PasswordsSystem?
  /// ⌥⌘N from other apps: Lazy Search floating over them, opening what's picked in a mini-window.
  var quickSearchHotKey: QuickSearchHotKey?
  let quickSearch = QuickSearchPanel()
  /// The sign-in card's first-launch intro, while it plays.
  var signInIntro: SignInIntro?
  private var isTerminating = false
  /// Quitting or opening another account's data: a page's "Leave site?" doesn't hold it up (no question is asked).
  var leavesPagesWithoutAsking: Bool { isTerminating || isSwitchingAccountData }
  /// A reopen came while quitting: the app opens again once this process has gone.
  private var reopensAfterQuit = false
  /// Automatic updates (published builds only), kept across account switches.
  var updater: AppUpdater?
  /// The launch's steps that wait for the window's first frame (`LaunchAfterShow`), until they've run.
  var afterShow: LaunchAfterShow?
  /// The look for the previous run's crashes started (`lookForPreviousRunCrashes`; E2E: after the first frame).
  private(set) var crashLookStarted = false
  /// Another account's data is being opened in place (`switchAccountData`): windows closing don't quit the app, and
  /// links from other apps wait.
  var isSwitchingAccountData = false
  /// The next data opened shows the sign-in card even where "Skip for now" was chosen there: Log out (`switchAccountData`).
  var nextDataShowsSignIn = false

  /// The account folder open now (nil where the Mac's data isn't divided by account); another after a switch.
  var accountData: AccountData?

  private var precreatedWindow: MainWindow?
  private var earlyWindowSavedFrame: NSRect??
  /// Holds the cold-launch external-link gate (deferring `MainWindowController` and/or `app.start()` until the
  /// external link finishes first load or times out). Canceled on quit or account switch.
  private var externalLinkGate: ExternalLinkMainPaneGate?
  /// Holds the content-first restored-tab gate (deferring full shell `MainWindowController` construction until the
  /// early-mounted restored tab paints its first real frame, input arrives, or the safety cap expires).
  private var restoredTabGate: RestoredTabChromeGate?

  func cancelDeferredExternalLinkGate() {
    externalLinkGate?.cancel()
    externalLinkGate = nil
    restoredTabGate?.cancel()
    restoredTabGate = nil
    services?.windows.ensureFirstWindow = nil
  }

  init(engine: any BrowserEngine, options: LaunchOptions, accountData: AccountData? = nil, precreatedWindow: MainWindow? = nil) {
    self.liveEngine = engine
    self.options = options
    self.accountData = accountData
    self.precreatedWindow = precreatedWindow
    self.pendingURLs = options.launchURLs
  }

  init(makeEngine: @escaping @MainActor (@escaping @MainActor () -> Void) -> any BrowserEngine, options: LaunchOptions,
       accountData: AccountData? = nil, earlyWindowSavedFrame: NSRect??) {
    self.pendingEngineFactory = makeEngine
    self.options = options
    self.accountData = accountData
    self.earlyWindowSavedFrame = earlyWindowSavedFrame
    self.pendingURLs = options.launchURLs
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    LaunchMarks.mark("app.willFinishLaunching")
    BackingScaleRelayout.install()
    LinkSourceDisplay.start()  // before any link: which app a link came from
    OrderBehindOtherApps.start()  // before any link: what was in front of Dew's windows as it became active
    NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURL(_:withReply:)),
                                                 forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    LaunchMarks.mark("app.didFinishLaunching")
    // A build made with Private/ that didn't find its private side is broken, not public (`PrivateExpected`).
    PrivateExpected.check()
    // The private side's part of a finished launch (what it left from an earlier run).
    AppExtras.core?.appLaunched()
    // What a run that ended mid-way left in the temporary folder: pictures half-received from a drop (Dew Agent's field and a
    // report's, `DewAgentPicturePasteboard.dropsFolder`), and report pictures and recordings made ready before their sheet
    // closed (`DewReportMediaPrep`). Gone, in the background, once the launch has settled.
    let launched = Date()
    DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 10) {
      DewAgentPicturePasteboard.clearLeftDrops(before: launched)
      DewReportMediaPrep.clearLeft(before: launched)
    }
    LaunchMarks.stepTotals("atDidFinish")
    if let factory = pendingEngineFactory {
      pendingEngineFactory = nil
      let savedFrame = earlyWindowSavedFrame
      earlyWindowSavedFrame = nil
      let hasExternalHTTPURL = pendingURLs.contains { url in
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
      }
      if let savedFrame, !hasExternalHTTPURL, !AppActivation.suppressedAtLaunch {
        // Resolve screen placement and flush the early window right after AppKit connected to WindowServer and
        // delivered any `kAEGetURL` Apple event, then yield one run-loop turn (~0.5 ms) so CoreAnimation commits
        // before `dlopen(CEF)` + `CefInitialize()`.
        let frame = MainWindowController.initialWindowFrame(saved: savedFrame)
        let early = MainWindowController.makeEarlyWindow(frame: frame)
        precreatedWindow = early
        NSApp.setActivationPolicy(.regular)
        early.orderFront(nil)
        early.markEarlyShown()
        early.displayIfNeeded()
        CATransaction.flush()
        LaunchMarks.mark("window.earlyShown")
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.isTerminating else { return }
          MainWindowController.warmLaunchShadowSlices()
          self.liveEngine = factory { [weak self] in
            if let early = self?.precreatedWindow {
              self?.precreatedWindow = nil
              MaxGlassWallpaper.clearFirstShowDeferral(for: early)
              early.orderOut(nil)
              early.close()
            }
          }
          self.completeDidFinishLaunching()
        }
        return
      }
      MainWindowController.warmLaunchShadowSlices()
      liveEngine = factory({})
    }
    completeDidFinishLaunching()
  }

  private func prewarmLaunchWallpaper() {
    let early = accountData.map(AccountDataWiring.accountDefaults) ?? Self.profileDefaults(options)
    let frames = ([early.string(forKey: MainWindowController.frameKey)].compactMap { $0 }
      + BrowserWindows.savedWindows(in: early).map(\.frame)).map(NSRectFromString).filter { !$0.isEmpty }
    let systemIsDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    MaxGlassWallpaper.prewarm(windowFrames: frames, looks: MaxGlassWallpaper.launchLooks(defaults: early, systemIsDark: systemIsDark))
  }

  private func completeDidFinishLaunching() {
    PowerOffQuit.install()   // after AppKit's own quit handler, which it wraps
    LaunchMarks.mark("app.powerOffInstalled")
    MaxGlass.log(MaxGlass.arm)   // the glass's arm, for every perf result (MaxGlass.swift)
    #if DEW_MAX_GLASS_LAB   // the lab's keys and strict exit; the product has neither
    if MaxGlass.strict, MaxGlass.mode == .own, !MaxGlass.isSupported {
      MaxGlass.log("VOID: our glass was asked for, and this macOS draws our flat color (unsupported)")
      fflush(stderr)
      _exit(78)
    }
    if MaxGlass.mode == .own { installMaxGlassBackdropKey() }
    #endif
    #if DEW_MAX_GLASS_LAB
    if MaxGlassCloseTrace.enabled {
      // Every key's timestamp, so a close's line starts at the Esc that caused it (`MaxGlassCloseTrace`).
      _ = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        nonisolated(unsafe) let e = event
        MainActor.assumeIsolated { MaxGlassCloseTrace.key(e) }
        return event
      }
    }
    #endif
    #if DEW_MAX_GLASS_LAB
    MaxGlassCensus.startIfAsked()
    #endif
    installAnalytics()
    do {
      try openAccountData(firstLaunch: true)
    } catch {
      if let early = precreatedWindow {
        MaxGlassWallpaper.clearFirstShowDeferral(for: early)
        early.orderOut(nil)
        early.close()
        precreatedWindow = nil
      }
      engine.startMessagePump()
      let alert = NSAlert()
      alert.messageText = "Dew couldn't open its database"
      alert.informativeText = String(describing: error)
      alert.runModal()
      NSApp.terminate(nil)
    }
    // The private side's files in the Mac's data root (agents' chats with no project, its logs).
    AppExtras.core?.dataRootReady(options.resolvedUserDataDirectory)
    LaunchMarks.mark("app.didFinishLaunchingEnd")
  }

  /// Everything the open account's data is shown with: its database and library, the windows, commands, extensions,
  /// passwords, the backend. At launch, and again after each account switch (`switchAccountData`); `firstLaunch`: what
  /// only a launch does (the intro, updates, scripted runs).
  func openAccountData(firstLaunch: Bool) throws {
    if !firstLaunch { LaunchPrefetch.clearOnboardingState() }
    do {
      let machineDefaults = Self.profileDefaults(options)
      let defaults = accountData.map(AccountDataWiring.accountDefaults) ?? machineDefaults
      // Test runs that let agents in take `dew` commands unless turned off (`Preferences.allowCommandLineControl`).
      if options.letsAgentsInUnasked { defaults.register(defaults: [Preferences.Keys.allowCommandLineControl: true]) }
      // The engine as this account's data sees it: closed with the data (`closeAccountData`), so work it started can't
      // reach the next account's profiles.
      LaunchMarks.mark("account.defaultsReady")
      let services = try AppServices(engine: accountData == nil ? engine : AccountScopedEngine(engine), userDataDirectory: options.dataDirectory, defaults: defaults,
                                     machineDefaults: machineDefaults, accountData: accountData, installUserScripts: false)
      // "Allow agents" and "Full access" hold only with Dew's seal, before anything reads them. A test run set up to let
      // agents in (`letsAgentsInUnasked`, only in a build with the test harness) goes without one: that launch condition,
      // not the registered default above.
      services.preferences.installAgentSwitchSeals(Self.agentSwitchSeals(options: options, accountFolder: accountData?.folderName),
                                                   commandLineWithoutSeal: options.letsAgentsInUnasked)
      self.services = services
      // Log out always shows the sign-in card: the folder it opens (often the one no account has, reused) loses its skip.
      if nextDataShowsSignIn {
        services.signInSkipped = false
        nextDataShowsSignIn = false
      }
      LaunchMarks.mark("services.made")
      // The first window's state, active from the start: the systems below and the first side effects act on it. It is
      // the window that was active at quit, with that window's layout (`BrowserWindows.prepareSavedWindows`).
      let app = AppState(services: services, workspace: services.library.currentWorkspace,
                         windowID: BrowserWindows.prepareSavedWindows(in: defaults))
      LaunchMarks.mark("appState.made")
      // "High refresh rate" is this account's (another account's data opens in this process, `switchAccountData`): live
      // on an engine with patch 0027; at the launch's own account it's the mode the engine started with (no change).
      HighRefreshRateWatch.shared?.setMode(app.preferences.highRefreshRate)
      firstApp = app
      services.windows.add(app)
      services.windows.configureWindow = { [weak self] app, controller in self?.configure(app, controller) }
      // In place before any early browser starts so an early renderer crash is always recorded.
      noteRunCrashes(app: app, defaults: machineDefaults)
      LaunchMarks.mark("crashes.looked")
      // Content-first restored-tab head start: on a normal cold launch with an early window already on screen, create
      // and mount the restored primary tab's Chromium browser BEFORE installCommandSystem / HindsightService /
      // installBackend / services.start (~40-65 ms) so renderer posix_spawn, V8/Blink init, and disk-cache/HTTP fetch
      // run in parallel with Swift shell subsystem wiring instead of waiting serially behind it.
      var earlyMountedPrimaryTab: BrowserTab?
      var earlyMountedClipView: NSView?
      var earlyMountedBrowser: (any BrowserHandle)?
      let earlyWantsFullScreen = defaults.bool(forKey: MainWindowController.fullScreenKey)
      let earlyOnboardingCompleted = LaunchPrefetch.onboardingState(for: options.dataDirectory)?.completed
        ?? OnboardingStateStore(userDataDirectory: options.dataDirectory).load().completed
      let earlyHasSignedInProfile = machineDefaults.data(forKey: DewAccount.profileDefaultsKey) != nil
      let earlyCanSkipGate = DevLaunch.skipsOnboarding() || (earlyOnboardingCompleted && earlyHasSignedInProfile)
      let earlyCanPrewarmExternalLink = DevLaunch.skipsOnboarding()
        || (earlyOnboardingCompleted && earlyHasSignedInProfile && AccountDataWiring.hasPreloadedToken)
      var precreatedExternalTab: BrowserTab?
      var precreatedExternalWasNew = false
      var precreatedExternalClosePopOut = false
      var earlyExternalAppNavigation: URL?
      var earlyExternalMiniWindow: NSWindow?
      var deferAppStartForExternalLink = false

      func openLaunchMiniWindow(for tab: BrowserTab, deferChrome: Bool, linkHeadStart: Bool = false) {
        app.updatePalette()
        if let early = precreatedWindow {
          app.layout.windowCornerRadius = WindowCorners.radius(of: early)
        } else if #available(macOS 26, *) {
          app.layout.windowCornerRadius = 16
        } else {
          app.layout.windowCornerRadius = 10
        }
        app.effects.miniWindows.open(tab: tab, app: app, index: 0, external: true,
                                     alreadyOpen: tab.liveState.launchLinkAlreadyOpen,
                                     screen: tab.liveState.launchLinkScreen,
                                     ordersFront: false, deferSwiftUIChrome: deferChrome, linkHeadStart: linkHeadStart)
      }

      func discardPrecreatedMainWindow() {
        guard let early = precreatedWindow else { return }
        MaxGlassWallpaper.clearFirstShowDeferral(for: early)
        early.orderOut(nil)
        early.close()
        precreatedWindow = nil
      }

      func showLaunchMiniWindow(for tab: BrowserTab, deferChrome: Bool) -> NSWindow? {
        guard let mini = app.effects.miniWindows.window(for: tab.id) else { return nil }
        if deferChrome, let browser = app.runtime.browser(for: tab) {
          app.effects.miniWindows.controller(for: mini)?.attachEarlyBrowser(browser)
        }
        if !AppActivation.suppressedAtLaunch {
          mini.orderFront(nil)
          LaunchMarks.mark("link.miniWindowOrdered")
        }
        mini.contentView?.layoutSubtreeIfNeeded()
        mini.displayIfNeeded()
        CATransaction.flush()
        app.engine.pumpLaunchWork()
        LaunchMarks.mark("link.miniWindowPumped")
        return mini
      }

      if firstLaunch, !LaunchAfterShow.sameTurn, !earlyWantsFullScreen, !pendingURLs.isEmpty,
         !AppActivation.suppressedAtLaunch, !AppActivation.startedInBackground,
         options.e2eSuite == nil, !options.engineHarness, !TestLaunch.isAutomated(),
         earlyCanPrewarmExternalLink {
        let earlyAPIBase = options.dewAPIBase ?? DewBackendConfig.Server.current?.api
        // Dew's own links (a sign-in link, a report's) open no page, so nothing is started for them.
        let isDewLink = { (url: URL) in DewOwnLink.isOwn(url, apiBase: earlyAPIBase) }
        let earlyHasPendingDewURL = pendingURLs.contains { url in url.scheme?.lowercased() == "dew" || isDewLink(url) }
        let earlyFirstExternalHTTPURL = pendingURLs.first { url in
          let scheme = url.scheme?.lowercased()
          return (scheme == "http" || scheme == "https") && !isDewLink(url)
        }
        if !earlyHasPendingDewURL, let url = earlyFirstExternalHTTPURL {
          // Start the renderer and show its bare mini-window while command, backend and service setup is still ahead.
          // The preloaded session allows this preview; the authoritative gate below still has the final word.
          services.applyInitialEnginePreferencesIfNeeded()
          engine.setUserScripts(Self.earlyLaunchUserScripts(dataDirectory: options.dataDirectory))
          // The ready single-profile context returns without pumping. Older engines can still need to open it.
          _ = engine.pumpUntilAccountProfileReady(budgetMs: 25)
          _ = app.actions.ensureWorkspaceExists()
          let plan = OpenInWorkspaceUseCase.externalLinkPlan(for: url, in: app.library)
          let target = plan.targetWorkspace ?? app.actions.ensureQuick()
          let existing = target.openPage(at: url).flatMap {
            app.effects.miniWindows.isOpen($0) && !app.effects.miniWindows.isExternal($0) ? nil : $0
          }
          let externalTab: BrowserTab?
          if let existing {
            existing.liveState.launchLinkOriginalURL = url
            existing.liveState.launchLinkAlreadyOpen = true
            externalTab = existing
          } else if let made = app.actions.createTab(in: target, url: url, switchToTab: false, placement: .sectionEdge) {
            made.liveState.openingFromExternalLink = true
            made.liveState.cameFromOtherApp = true
            made.liveState.launchLinkOriginalURL = url
            made.liveState.launchLinkAlreadyOpen = false
            precreatedExternalWasNew = true
            externalTab = made
          } else {
            externalTab = nil
          }
          if let externalTab {
            precreatedExternalTab = externalTab
            precreatedExternalClosePopOut = plan.closePopOut
            let activeTabID = app.library.currentWorkspace?.activeTab?.id
            deferAppStartForExternalLink = !plan.closePopOut || (externalTab.id != activeTabID)
            if deferAppStartForExternalLink {
              app.deferMainPaneUntilExternalLink = true
            }
            if !plan.closePopOut, let screen = LinkSourceDisplay.screen {
              externalTab.liveState.launchLinkScreen = screen  // placed and adopted on the display it's sized for
              services.earlyExternalMiniWindowSize = MiniWindowRegistry.initialSize(on: screen, defaults: app.defaults)
            }
            // A cached redirect can arrive in the first pump. Hold app-owned destinations for the backend's
            // navigation interceptor so it can still handle sign-in, report links and billing before Chromium loads them.
            if !plan.closePopOut {
              app.runtime.navigationInterceptor = { url, tabID in
                guard tabID == externalTab.id,
                      isDewLink(url)
                        || AppExtras.backendWiring?.isEarlyInterceptedURL(url, apiBase: earlyAPIBase) == true
                else { return false }
                earlyExternalAppNavigation = url
                return true
              }
            }
            if let existing, url.fragment != nil, existing.url != url {
              app.runtime.navigate(existing, to: url)
            } else {
              app.runtime.ensureBrowser(for: externalTab)
            }
            LaunchMarks.mark("link.earlyHeadStart")
            if !plan.closePopOut {
              openLaunchMiniWindow(for: externalTab, deferChrome: true, linkHeadStart: true)
              if app.effects.miniWindows.isOpen(externalTab) {
                app.engine.startMessagePump()
                earlyExternalMiniWindow = showLaunchMiniWindow(for: externalTab, deferChrome: true)
              }
            }
          }
        }
      }
      if firstLaunch, !LaunchAfterShow.sameTurn, !earlyWantsFullScreen, pendingURLs.isEmpty,
         !AppActivation.suppressedAtLaunch, !AppActivation.startedInBackground, !MainWindowController.launchFrameOld,
         options.e2eSuite == nil, !options.engineHarness, !TestLaunch.isAutomated(),
         earlyCanSkipGate,
         ProcessInfo.processInfo.environment["DEW_NO_EARLY_BROWSER_MOUNT"] != "1",
         let early = precreatedWindow, let placeholder = early.contentView,
         let primary = app.library.currentWorkspace?.primaryTab,
         !primary.isNativePage, !primary.isNewPage, primary.url != nil,
         primary.liveState.miniWindowID == nil, primary.liveState.comeback == nil, primary.liveState.trouble == nil {
        services.earlyWindowSize = early.frame.size
        services.applyInitialEnginePreferencesIfNeeded()
        engine.setUserScripts(Self.earlyLaunchUserScripts(dataDirectory: options.dataDirectory))
        _ = engine.pumpUntilAccountProfileReady(budgetMs: 25)
        let winSize = early.frame.size
        app.windowWidth = winSize.width
        app.layout.windowCornerRadius = WindowCorners.radius(of: early)
        app.layout.updateWindowWidth(winSize.width)
        app.rightPanel.fitToWindow()
        let geo = ShellGeometry(ShellGeometry.Input(app: app, size: placeholder.bounds.size))
        let inset = geo.cornerRadius > 0 ? ShellGeometry.cardOutlineInset : 0
        let (clipRect, contentRect) = ShellGeometry.cardClip(card: geo.mainHole, content: geo.mainContent, inset: inset)
        if clipRect.width >= 50, clipRect.height >= 50 {
          let clipView = FlippedEarlyBrowserClipView(frame: clipRect)
          clipView.wantsLayer = true
          clipView.layer?.masksToBounds = true
          clipView.layer?.cornerRadius = max(0, geo.cornerRadius - inset)
          clipView.layer?.cornerCurve = WindowCorners.layerCurve
          clipView.layer?.maskedCorners = geo.toolbarBand > 0
            ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
          clipView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
          if let browser = services.runtime.ensureBrowser(for: primary, beforeLoad: { browser in
            browser.view.frame = contentRect
            browser.view.autoresizingMask = []
            clipView.addSubview(browser.view)
            placeholder.addSubview(clipView)
          }) {
            if browser.view.superview !== clipView {
              browser.view.frame = contentRect
              browser.view.autoresizingMask = []
              clipView.addSubview(browser.view)
              placeholder.addSubview(clipView)
            }
            browser.setVisible(true)
            // Keep main-thread CEF callbacks queued until installCommandSystem / Hindsight / installBackend wire
            // hooks; CreateBrowserView + LoadURL already started synchronously (now that accountContext is ready)
            // and app.engine.pumpLaunchWork() flushes the UI queue right before MainWindowController.init.
            earlyMountedPrimaryTab = primary
            earlyMountedClipView = clipView
            earlyMountedBrowser = browser
            LaunchMarks.mark("page.earlyHeadStart")
          }
        }
      }
      let deferMenuInstall = firstLaunch && !LaunchAfterShow.sameTurn
      let commands = installCommandSystem(app: app, deferMenuInstall: deferMenuInstall)
      LaunchMarks.mark("commands.made")
      // Before the backend: history's link to Hindsight's store is set before live sync can bring a clear.
      services.hindsight = HindsightService(services: services, defaults: defaults, dataDirectory: options.dataDirectory,
                                            keyStore: HindsightService.keyStore(options: options, dataDirectory: options.dataDirectory))
      services.hindsight?.postToast = { [weak app] toast in _ = app?.activeApp.toasts.post(toast) }
      services.hindsight?.dismissToast = { [weak app] id in app?.activeApp.toasts.dismiss(id: id) }
      // What the first picture and the first key don't need waits until the window's first frame is committed
      // (`LaunchAfterShow`; at a launch only). Background services (`later.service`: sync's and the backend's start,
      // Hindsight's watch, the services' timers, the crash look, the Dock icon) are queued first, here, in their old
      // order (not with `DEW_SERVICES_SAME_TURN=1`: then they start in place); the window's steps after the show (not
      // with `DEW_AFTER_SHOW_SAME_TURN=1`). The PRs have the tables of what moved and why the rest stays.
      let later = LaunchAfterShow(deferred: firstLaunch)
      afterShow = later
      LaunchMarks.mark("hindsight.made")
      // One teaching surface at a time: the offer asks Tips first, and counts there.
      services.hindsight?.mayOffer = { [weak services] in services?.hints?.mayShowOtherTeaching() ?? true }
      services.hindsight?.didOffer = { [weak services] in services?.hints?.otherTeachingShown() }
      installBackend(app: app, commands: commands, later: later)
      LaunchMarks.mark("backend.installed")
      // After the backend's start (queued just above): the stored session is read by then, so the launch is the account's.
      // After an account switch: the switch and the waiting sign-in are this data's now.
      if firstLaunch { later.service("services.analytics") { Analytics.client?.launched() } } else { Analytics.client?.dataOpened() }
      services.start(later: later.service)
      LaunchMarks.mark("services.started")
      // External http(s) link opened on cold launch: pre-create (or reuse) its tab, start its Chromium renderer, and
      // when it previews in a mini-window, open that mini-window immediately BEFORE constructing MainWindowController
      // so its host view is on screen and Chromium composites/paints FCP in parallel with the main window's setup.
      let apiBase = app.backend?.config.apiBase
      let isDewLink: (URL) -> Bool = { DewOwnLink.isOwn($0, apiBase: apiBase) }
      // First launch, signed out: the sign-in card's intro (`SignInIntro`, below). Not in a dev copy, a test run or a
      // background launch.
      let introHeldBack = FirstLaunchIntro.isHeldBack(devOrTest: options.isDevOrTestLaunch,
                                                      background: AppActivation.suppressedAtLaunch,
                                                      arguments: ProcessInfo.processInfo.arguments)
      // Read now: the window becoming the active one again rewrites it with its own (still windowed) state, and
      // full-screen transitions should install overlays upfront rather than mid-Space animation.
      let wantsFullScreen = app.defaults.bool(forKey: MainWindowController.fullScreenKey)
      let hasPendingDewURL = pendingURLs.contains { $0.scheme?.lowercased() == "dew" || isDewLink($0) }
      let deferMiniChrome = firstLaunch && !LaunchAfterShow.sameTurn && !app.showsWelcomeCard
        && !wantsFullScreen && !hasPendingDewURL && !AppActivation.suppressedAtLaunch
        && options.e2eSuite == nil && !options.engineHarness && !TestLaunch.isAutomated()
      let firstExternalHTTPURL = pendingURLs.first { url in
        let scheme = url.scheme?.lowercased()
        return (scheme == "http" || scheme == "https") && !isDewLink(url)
      }
      services.earlyExternalMiniWindowSize = nil
      if let earlyTab = precreatedExternalTab {
        let resolution = Self.reconcileExternalLinkHeadStart(tab: earlyTab, wasNew: precreatedExternalWasNew, app: app,
                                                             window: earlyExternalMiniWindow, closePopOut: precreatedExternalClosePopOut) {
          openLaunchMiniWindow(for: earlyTab, deferChrome: deferMiniChrome)
          guard app.effects.miniWindows.isOpen(earlyTab) else { return nil }
          discardPrecreatedMainWindow()
          return showLaunchMiniWindow(for: earlyTab, deferChrome: deferMiniChrome)
        }
        switch resolution {
        case .heldForAccount:
          earlyExternalMiniWindow = nil
          precreatedExternalTab = nil
          deferAppStartForExternalLink = false
        case .confirmed:
          discardPrecreatedMainWindow()
        case .ready(let window):
          earlyExternalMiniWindow = window
        }
        if precreatedExternalTab != nil, let url = earlyExternalAppNavigation {
          app.runtime.browser(for: earlyTab)?.load(url)
        }
      } else if firstLaunch, !LaunchAfterShow.sameTurn, !app.requiresSignIn, app.onboarding == nil, let url = firstExternalHTTPURL {
        let plan = OpenInWorkspaceUseCase.externalLinkPlan(for: url, in: app.library)
        let target = plan.targetWorkspace ?? app.actions.ensureQuick()
        let existing = target.openPage(at: url).flatMap {
          app.effects.miniWindows.isOpen($0) && !app.effects.miniWindows.isExternal($0) ? nil : $0
        }
        let externalTab: BrowserTab?
        if let existing {
          existing.liveState.launchLinkOriginalURL = url
          existing.liveState.launchLinkAlreadyOpen = true
          externalTab = existing
        } else if let made = app.actions.createTab(in: target, url: url, switchToTab: false, placement: .sectionEdge) {
          made.liveState.openingFromExternalLink = true
          made.liveState.cameFromOtherApp = true
          made.liveState.launchLinkOriginalURL = url
          made.liveState.launchLinkAlreadyOpen = false
          externalTab = made
        } else {
          externalTab = nil
        }
        if let externalTab {
          precreatedExternalTab = externalTab
          let activeTabID = app.library.currentWorkspace?.activeTab?.id
          deferAppStartForExternalLink = !plan.closePopOut || (externalTab.id != activeTabID)
          if deferAppStartForExternalLink {
            app.deferMainPaneUntilExternalLink = true
          }
          app.engine.startMessagePump()
          if !plan.closePopOut {
            // Open before ensureBrowser/navigate so preferredBrowserSize sees the exact mini-window dimensions.
            externalTab.liveState.launchLinkScreen = LinkSourceDisplay.screen
            openLaunchMiniWindow(for: externalTab, deferChrome: deferMiniChrome)
          }
          if let existing, url.fragment != nil, existing.url != url {
            app.runtime.navigate(existing, to: url)
          } else {
            app.runtime.ensureBrowser(for: externalTab)
          }
          if !plan.closePopOut, app.effects.miniWindows.isOpen(externalTab) {
            discardPrecreatedMainWindow()
            earlyExternalMiniWindow = showLaunchMiniWindow(for: externalTab, deferChrome: deferMiniChrome)
          }
        }
      }
      if !deferAppStartForExternalLink {
        app.start()
      }
      let deferMainWindowForExternalLink = earlyExternalMiniWindow != nil
        && firstLaunch && !LaunchAfterShow.sameTurn && !app.showsWelcomeCard
        && !wantsFullScreen && !hasPendingDewURL && !AppActivation.suppressedAtLaunch
        && options.e2eSuite == nil && !options.engineHarness && !TestLaunch.isAutomated()
      let adoptedEarlyWindow: MainWindow?
      if firstLaunch, !app.showsWelcomeCard, !deferMainWindowForExternalLink {
        adoptedEarlyWindow = precreatedWindow
        precreatedWindow = nil
      } else {
        if let early = precreatedWindow {
          MaxGlassWallpaper.clearFirstShowDeferral(for: early)
          early.orderOut(nil)
          early.close()
          precreatedWindow = nil
          LaunchMarks.mark("window.earlyClosed")  // the release preflight's expired-session launch checks for it
        }
        adoptedEarlyWindow = nil
      }
      // Reconcile any browser mounted early before installCommandSystem/installBackend: keep it if the same tab and
      // early window still apply (avoiding a duplicate clipView + CA flush), otherwise cleanly detach it.
      if let mountedTab = earlyMountedPrimaryTab {
        let stillValid = adoptedEarlyWindow != nil && !app.showsWelcomeCard && !wantsFullScreen
          && app.displayedPrimaryTab === mountedTab
          && !mountedTab.isNativePage && !mountedTab.isNewPage
          && mountedTab.liveState.miniWindowID == nil
          && mountedTab.liveState.comeback == nil
          && mountedTab.liveState.trouble == nil
          && earlyMountedBrowser === app.runtime.browser(for: mountedTab)
        if !stillValid {
          earlyMountedBrowser?.setVisible(false)
          earlyMountedClipView?.removeFromSuperview()
          services.earlyWindowSize = nil
          if app.showsWelcomeCard {
            app.runtime.unload(mountedTab)
          }
          earlyMountedPrimaryTab = nil
          earlyMountedClipView = nil
          earlyMountedBrowser = nil
        }
      }
      // Mount the restored tab's browser view directly into the early native window at exact ShellGeometry coordinates
      // BEFORE MainWindowController.init (~90 ms of view construction) so Chromium un-hides its compositor and paints
      // the restored page immediately. When `RestoredTabChromeGate` is eligible, also defer `MainWindowController`
      // construction until the restored tab paints its first real frame (or input arrives / 450 ms cap) so the chrome's
      // setup and wallpaper glaze never block Chromium's first paint on the main thread.
      if earlyMountedBrowser == nil, firstLaunch, !LaunchAfterShow.sameTurn, !wantsFullScreen, !app.showsWelcomeCard, !MainWindowController.launchFrameOld,
         ProcessInfo.processInfo.environment["DEW_NO_EARLY_BROWSER_MOUNT"] != "1",
         let early = adoptedEarlyWindow,
         let primary = app.displayedPrimaryTab,
         !primary.isNativePage, !primary.isNewPage,
         primary.liveState.miniWindowID == nil,
         primary.liveState.comeback == nil,
         primary.liveState.trouble == nil,
         let browser = app.runtime.browser(for: primary),
         let placeholder = early.contentView {
        let winSize = early.frame.size
        app.windowWidth = winSize.width
        app.layout.windowCornerRadius = WindowCorners.radius(of: early)
        app.layout.updateWindowWidth(winSize.width)
        app.rightPanel.fitToWindow()
        let geo = ShellGeometry(ShellGeometry.Input(app: app, size: placeholder.bounds.size))
        let inset = geo.cornerRadius > 0 ? ShellGeometry.cardOutlineInset : 0
        let (clipRect, contentRect) = ShellGeometry.cardClip(card: geo.mainHole, content: geo.mainContent, inset: inset)
        if clipRect.width >= 50, clipRect.height >= 50 {
          let clipView = FlippedEarlyBrowserClipView(frame: clipRect)
          clipView.wantsLayer = true
          clipView.layer?.masksToBounds = true
          clipView.layer?.cornerRadius = max(0, geo.cornerRadius - inset)
          clipView.layer?.cornerCurve = WindowCorners.layerCurve
          clipView.layer?.maskedCorners = geo.toolbarBand > 0
            ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
          clipView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
          browser.view.frame = contentRect
          browser.view.autoresizingMask = []
          clipView.addSubview(browser.view)
          placeholder.addSubview(clipView)
          browser.setVisible(true)
          earlyMountedPrimaryTab = primary
          earlyMountedClipView = clipView
          earlyMountedBrowser = browser
        }
      }
      // Flush the newly created browser's NavigationRequest + renderer posix_spawn onto Chromium's IO thread right
      // before MainWindowController.init (~90-110 ms of view construction) blocks the main thread, so renderer boot and
      // HTTP fetch overlap with the window's setup.
      if firstLaunch, !LaunchAfterShow.sameTurn, !app.showsWelcomeCard,
         !(earlyExternalMiniWindow != nil && deferAppStartForExternalLink) {
        app.engine.pumpLaunchWork()
      }
      LaunchMarks.mark("appState.started")
      if firstLaunch {
        if app.showsWelcomeCard {
          // Welcome / sign-in / onboarding cards render bundled fonts in the first frame.
          _ = DewFont.registerBundledFonts()
          LaunchMarks.mark("app.fontsRegistered")
        } else {
          later.service("services.fonts") {
            // Bundled display fonts (the brand font, Pixel) register lazily on first DewFont access so idle web browsing
            // never maps unused font faces into CoreText / process memory.
          }
        }
      }
      if firstLaunch {
        let tidyRoot = options.resolvedUserDataDirectory
        let tidyBundle = Bundle.main.bundleURL
        later.service("services.crashLook") { [weak self, weak app] in
          if let self, let app { lookForPreviousRunCrashes(app: app, defaults: machineDefaults) }
          Task.detached(priority: .background) {
            DewInstaller.repointOldLinks(app: tidyBundle, in: DewInstaller.defaultDirectories())
            SessionBackup.removeSnapshotSyncBackups(root: tidyRoot)
            PagePictures.removeStaleSpillFolders()
          }
        }
      }
      // The Mac's pick of Dew's icon: the in-app logo now (it can be in the first picture: the sign-in and setup cards), the
      // Dock's and Finder's after the first frame. A test run, and a launch on a profile of its own, leave the app's
      // bundle as it is (`writesBundleIcon`).
      if firstLaunch {
        AppIconController.shared.writesBundleIcon = options.e2eSuite == nil && options.userDataDirectory == nil
        AppIconController.shared.start(defaults: machineDefaults) { later.service("services.dockIcon", $0) }
      }
      LaunchMarks.mark("appIcon.started")
      // "Dew is here" on Dew's windows in Mission Control (grouping off), with this account data's windows, while its
      // switch in Settings is on (off by default).
      MissionControlOverlays.shared.info = { [weak services] window in services?.missionControlOverlayInfo(for: window) }
      MissionControlOverlays.shared.isOn = { [weak services] in services?.preferences.missionControlOverlay ?? false }
      if firstLaunch {
        let devOrTest = options.isDevOrTestLaunch
        later.service("services.missionControl") { MissionControlOverlays.shared.start(devOrTest: devOrTest) }
      }
      if firstLaunch { LaunchMarks.stepTotals("atControllerStart") }   // not again at an account switch
      LaunchMarks.mark("window.controllerStart")
      let shouldDeferOverlays: @MainActor () -> Bool = { [weak app] in
        guard let app else { return false }
        let ws = app.library.currentWorkspace
        let showsRaccoon = app.displayedPrimaryTab?.dewPage == .catchTheRaccoon
          || app.displayedSecondaryTab?.dewPage == .catchTheRaccoon
          || ws?.primaryTab?.dewPage == .catchTheRaccoon
          || ws?.secondaryTab?.dewPage == .catchTheRaccoon
        return firstLaunch && !LaunchAfterShow.sameTurn && !app.showsWelcomeCard
          && !wantsFullScreen
          && !hasPendingDewURL
          && app.toasts.visibleToasts.isEmpty && !app.cards.anyShownInWindow && !app.isCommandModalShowing
          && !showsRaccoon
      }
      let deferChromeForRestoredTab = firstLaunch && !LaunchAfterShow.sameTurn
        && !app.showsWelcomeCard && !wantsFullScreen && !hasPendingDewURL && pendingURLs.isEmpty
        && !AppActivation.suppressedAtLaunch && !AppActivation.startedInBackground
        && !MainWindowController.launchFrameOld
        && options.e2eSuite == nil && !options.engineHarness && !TestLaunch.isAutomated()
        && !deferMainWindowForExternalLink && earlyExternalMiniWindow == nil && firstExternalHTTPURL == nil
        && ProcessInfo.processInfo.environment["DEW_NO_RESTORED_TAB_GATE"] != "1"
        && adoptedEarlyWindow != nil && earlyMountedPrimaryTab != nil && earlyMountedClipView != nil
      if firstLaunch, !LaunchAfterShow.sameTurn {
        later.beforeSteps = { [weak self] in
          self?.menuBar?.install()

        }
      } else {
        menuBar?.install()

      }
      var commandsInstalled = false
      let installCommandsOnce: @MainActor () -> Void = { [weak commands] in
        guard !commandsInstalled, let commands else { return }
        commandsInstalled = true
        commands.install()
        LaunchMarks.mark("commands.installed")
      }
      if !deferChromeForRestoredTab && !deferMainWindowForExternalLink {
        installCommandsOnce()
      }
      // A dev copy starts with "Search from anywhere" off, on with `--search-from-any-app`; Settings › Shortcuts turns it
      // on for the run. Each start, so a profile that saved it on starts off too.
      if options.isDevOrTestLaunch, QuickSearchHotKey.isEnabled { commands.env.settings.startSearchFromAnyApp(on: options.searchFromAnyApp) }
      if firstLaunch, QuickSearchHotKey.isEnabled {
        later.service("services.quickSearchHotKey") { [weak self] in
          guard let self, !self.isTerminating else { return }
          // Kept for the app's lifetime (Carbon holds it unretained); its keys are the open data's command system's.
          self.quickSearchHotKey = QuickSearchHotKey(store: { [weak self] in self?.commandSystem?.env.shortcuts },
                                                     runInApp: { [weak self] id in self?.commandSystem?.env.run(id, keyboardShortcut: true) }) { [weak self] in
            self?.showQuickSearch(personAsked: true)
          }
        }
      }
      (NSApp as? DewApplication)?.quitKeyDownFallback = { [weak commands] event in
        guard let commands else { return false }
        // The welcome gate blocks browser shortcuts, but quitting must remain available there.
        if !commands.env.allowsBrowserCommands(), KeyEvent(event).relevantModifiers.subtracting(.option) == .command {
          NSApp.terminate(nil)
          return true
        }
        return commands.monitor.handleWindowKeyEvent(event) == nil
      }
      (NSApp as? DewApplication)?.keyUpDispatched = { [weak commands] event in commands?.monitor.keyUpDispatched(event) }
      (NSApp as? DewApplication)?.keyDownWillDispatch = { [weak commands, weak services] event in
        commands?.monitor.keyDownWillDispatch(event)
        // Tips: a key is the person here, and maybe typing (a hint stays out of the way).
        services?.hints?.keyDown(event)
      }
      (NSApp as? DewApplication)?.keyDownDispatched = { [weak commands] event in commands?.monitor.keyDownDispatched(event) }
      (NSApp as? DewApplication)?.dropsKeyEvent = { [weak commands] event in commands?.monitor.dropsChromiumRedispatch(event) ?? false }
      let startHints: @MainActor () -> Void = { [weak self, weak services] in
        guard let self, let services, services.hints == nil else { return }
        // Tips, once the windows are there: the tour picks up where a quit left it, and hints follow what the person does.
        // Data past setup already (older than Tips, or a test run's) is told so once: no tour for it.
        let hints = HintSystem(services: services)
        services.hints = hints
        hints.start(setupDone: (!(self.onboarding?.needsOnboarding ?? false) && !(self.onboarding?.hasPendingWalkthrough ?? false)) || Self.isAutomatedRun, personOpenedDew: firstLaunch)
        // Extension pages still waiting for the tour from an earlier run: on, or now that it's known to be over.
        services.extensionPagesAfterTour.check()
        if self.offerImport, let app = self.appState, !app.requiresSignIn {
          self.offerImport = false
          let makeDefault = Toast.Action(title: "Make default", plain: true) { [weak app] in
            app?.commandSystem?.env.run(.setDefaultBrowser)
          }
          app.toasts.post(Toast(id: "welcome.import", title: "Welcome to Mini Browser", icon: "globe",
                                sticky: true, showsDismissButton: true,
                                action: Toast.Action(title: "Import from Chrome…") { [weak app] in
                                  app?.commandSystem?.env.run(.migrateBrowser)
                                }, secondaryAction: DefaultBrowser.status.isDew ? nil : makeDefault))
        }
        LinkClickModifiers.shared.onMouseDown = { [weak hints] event in hints?.mouseDown(event) }
        // Onboarding's Set Up with Dew kept across the quit, now that Tips knows where the tour is.
        if let app = self.appState { AppExtras.core?.tipsStarted(app) }
      }

      let deferWindowRestore = !services.requiresSignIn && services.onboarding == nil
        && !wantsFullScreen && ProcessInfo.processInfo.environment["DEW_AFTER_SHOW_SAME_TURN"] != "1"
        && BrowserWindows.savedWindows(in: services.defaults).count > 1

      // The window's own later steps (`later`, made above; not with `DEW_AFTER_SHOW_SAME_TURN=1`).
      if firstLaunch {
        later.add("updates") { [weak self, weak app] in
          if let app { self?.startUpdates(app: app) }
          LaunchMarks.mark("after.updatesStarted")
        }
      } else {
        attachUpdater(to: app)
      }
      // The `dew` tool's socket answers for the open data's services (stopped with them at a switch). `dew` waits for it
      // (45 s after starting Dew, `DewTarget`).
      later.add("commandLine") { [weak self, weak services] in
        if let services { self?.startCommandLineControl(services: services) }
        LaunchMarks.mark("after.commandLineStarted")
        // Coding agents' runs a restart cut off carry on by themselves where they may (`AppExtras.commandLineStart`).
        if let self { AppExtras.commandLineStart?.commandLineStartedAfterShow(self) }
      }
      // After the passwords' and Dew Agent' load hooks, which it chains. A page that started or finished loading before it
      // runs gets its tweaks when it does (`PageTweakRuntime.install` catches up the pages with a browser).
      later.add("pageTweaks") { [weak services] in
        services?.pageTweaks.install()
        LaunchMarks.mark("after.pageTweaksInstalled")
      }
      // Local pages' projects: chains the load hooks too, then looks at the local pages already loaded.
      later.add("localProjects") { [weak services] in services?.localProjects.install() }
      // In the turn: the person's own commands' shortcuts (command tweaks), for a first key that is one; the shortcut
      // pipeline's monitor sees a key before anything could run these.
      later.inTurn("userCommands") { [weak services, weak commands] in
        if let services, let commands { UserCommands.follow(services.library, env: commands.env) }
        LaunchMarks.mark("after.userCommandsFollowed")
      }

      if deferMainWindowForExternalLink {
        // Cold-launch external link previewing in a mini-window: keep `MainWindowController` (~100 ms build) and
        // deferred launch services off the main thread until the mini-window finishes first load (or 450 ms / user
        // action needing the main window), so Chromium composites and paints the link with zero main-thread stalls.
        later.add("resumeImports") { [weak self, weak app] in
          guard let self, let app else { return }
          if app.onboarding == nil { importer?.resumePendingImport() }
          importer?.resumeExtensionInstalls()
        }
        later.add("permissionGuide") { [weak app] in
          PermissionGuide.shared.noteAfterRelaunch { [weak app] in app?.showToast($0) }
          LaunchMarks.mark("account.opened")
        }
        // `behind`: the launch is for the link alone, the person still in the app it came from: the main window comes up
        // behind that app's windows, as with Dew running only the link's mini-window comes forward. Not when the person
        // needs it (`ensureFirstWindow`: a shortcut or command for it, a Dock click).
        let buildAndShowMainWindow: @MainActor (Bool) -> Void = { [weak self, weak app, weak services] behind in
          guard let self, let app, let services, !self.isTerminating, !self.isSwitchingAccountData else { return }
          guard services.windows.controller(of: app) == nil else { return }
          services.windows.ensureFirstWindow = nil
          installCommandsOnce()
          self.prewarmLaunchWallpaper()
          let controller = MainWindowController(app: app, deferOverlays: shouldDeferOverlays(), precreatedWindow: nil)
          LaunchMarks.mark("window.controllerMade")
          services.windows.attach(controller, to: app)
          LaunchMarks.mark("window.attached")
          if deferWindowRestore {
            services.windows.deferSavedWindowsRestore()
          } else {
            LaunchMarks.mark("windows.restoreStart")
            services.windows.restoreSavedWindows()
            LaunchMarks.mark("windows.restored")
          }
          startHints()
          controller.showAndRestoreFullScreen(behindOtherApps: behind || AppActivation.suppressedAtLaunch && !NSApp.isActive)
          LaunchMarks.mark("window.fullScreenRestored")
          if deferWindowRestore {
            services.windows.scheduleDeferredSavedWindowsRestore()
          }
          later.schedule()
        }
        services.windows.ensureFirstWindow = { [weak self] in
          if let gate = self?.externalLinkGate {
            gate.resumeNow(behindOtherApps: false)
          } else {
            buildAndShowMainWindow(false)
          }
        }
        let urls = pendingURLs
        pendingURLs = []
        for url in urls { open(url) }
        precreatedExternalTab?.liveState.launchLinkOriginalURL = nil
        precreatedExternalTab?.liveState.launchLinkAlreadyOpen = false
        precreatedExternalTab?.liveState.launchLinkScreen = nil
        if services.windows.controller(of: app) == nil || app.deferMainPaneUntilExternalLink {
          let externalTab = precreatedExternalTab ?? app.library.allTabs.first { $0.liveState.cameFromOtherApp }
          let gate = ExternalLinkMainPaneGate(app: app, externalTab: externalTab, miniWindow: earlyExternalMiniWindow,
                                              cap: 0.45, buildMainWindow: buildAndShowMainWindow) { [weak self] in
            self?.externalLinkGate = nil
          }
          externalLinkGate = gate
          gate.start()
        } else {
          services.windows.ensureFirstWindow = nil
        }
        app.engine.startMessagePump()
        // Install macOS mainMenu and global command shortcuts right after the mini-window flushes its first frame
        // so menu-backed and browser shortcuts (⌘C/V/X/Z/A/F/G/M/H/W) work immediately while the main window stays deferred.
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.isTerminating, !self.isSwitchingAccountData else { return }
          installCommandsOnce()
          self.menuBar?.install()
        }
        return
      }

      if deferChromeForRestoredTab, let early = adoptedEarlyWindow, let primary = earlyMountedPrimaryTab,
         let clipView = earlyMountedClipView {
        // Content-first restored-tab launch: the early window already shows the restored page at exact
        // `ShellGeometry.cardClip` coordinates. Yield to the run loop so Chromium paints the first real frame
        // unblocked before `MainWindowController.init` builds the chrome and runs deferred launch services.
        later.inTurn("activate") {
          if !AppActivation.startedInBackground { AppActivation.activate() }
          LaunchMarks.mark("after.activated")
        }
        later.add("scenarios") { [weak self, weak app] in
          guard let self, let app else { return }
#if DEW_E2E
          if let window = self.services?.windows.controller(of: app)?.window { Harness.hooks?.runUIScenarios(app: app, window: window, options: options) }
#endif
          runScriptedImports(app: app)
        }
        later.inTurn("pendingURLs") { [weak self] in
          guard let self else { return }
          let urls = pendingURLs
          pendingURLs = []
          for url in urls { open(url) }
        }
        later.add("resumeImports") { [weak self, weak app] in
          guard let self, let app else { return }
          if app.onboarding == nil { importer?.resumePendingImport() }
          importer?.resumeExtensionInstalls()
        }
        later.add("permissionGuide") { [weak app] in
          PermissionGuide.shared.noteAfterRelaunch { [weak app] in app?.showToast($0) }
          LaunchMarks.mark("account.opened")
        }
        let buildAndShowMainWindow: @MainActor (Bool) -> Void = { [weak self, weak app, weak services, weak commands] fromInput in
          guard let self, let app, let services, !self.isTerminating, !self.isSwitchingAccountData else { return }
          guard services.windows.controller(of: app) == nil else { return }
          services.windows.ensureFirstWindow = nil
          if let commands {
            commands.install()
            LaunchMarks.mark("commands.installed")
          }
          self.prewarmLaunchWallpaper()
          let controller = MainWindowController(app: app, deferOverlays: shouldDeferOverlays(), precreatedWindow: early)
          LaunchMarks.mark("window.controllerMade")
          services.windows.attach(controller, to: app)
          services.earlyWindowSize = nil
          LaunchMarks.mark("window.attached")
          if deferWindowRestore {
            services.windows.deferSavedWindowsRestore()
          } else {
            LaunchMarks.mark("windows.restoreStart")
            services.windows.restoreSavedWindows()
            LaunchMarks.mark("windows.restored")
          }
          startHints()
          controller.showAndRestoreFullScreen(behindOtherApps: AppActivation.suppressedAtLaunch && !NSApp.isActive)
          LaunchMarks.mark("window.fullScreenRestored")
          if fromInput {
            self.menuBar?.install()
            controller.window?.contentView?.layoutSubtreeIfNeeded()
          }
          if deferWindowRestore {
            services.windows.scheduleDeferredSavedWindowsRestore()
          }
          later.schedule()
        }
        services.windows.ensureFirstWindow = { [weak self] in
          if let gate = self?.restoredTabGate {
            gate.resumeNow(fromInput: true)
          } else {
            buildAndShowMainWindow(true)
          }
        }
        if !AppActivation.startedInBackground { AppActivation.activate() }
        // Key: regular main browser window (`MainWindow`), never a floating panel that can steal keyboard from other apps.
        DesktopFollow.leavingAlone { early.makeKeyAndOrderFront(nil) }
        earlyMountedBrowser?.focusContent()
        CATransaction.flush()
        app.engine.startMessagePump()
        app.engine.pumpLaunchWork()
        let gate = RestoredTabChromeGate(app: app, primaryTab: primary, earlyWindow: early, clipView: clipView,
                                         commands: commands, cap: 0.45,
                                         buildMainWindow: buildAndShowMainWindow) { [weak self] in
          self?.restoredTabGate = nil
        }
        restoredTabGate = gate
        gate.start()
        return
      }

      if firstLaunch { prewarmLaunchWallpaper() }
      let controller = MainWindowController(app: app, deferOverlays: shouldDeferOverlays(), precreatedWindow: adoptedEarlyWindow)
      LaunchMarks.mark("window.controllerMade")
      services.windows.attach(controller, to: app)
      services.earlyWindowSize = nil
      LaunchMarks.mark("window.attached")
      // The other windows open at the last quit, behind this one: while signed out or setting up, register the
      // observation now (O(1), opens no windows); when restoring multiple windowed windows,
      // defer opening the background windows until right after Window 1's first frame commits so Window 1 paints immediately.
      if deferWindowRestore {
        services.windows.deferSavedWindowsRestore()
      } else {
        LaunchMarks.mark("windows.restoreStart")
        services.windows.restoreSavedWindows()
        LaunchMarks.mark("windows.restored")
      }
      startHints()
      // Signed out, the sign-in card's intro: the card builds on the glass (`SignInIntro`). Only at launch: a Log out
      // later shows the card without it.
      signInIntro = SignInIntro.start(app: app, window: controller.window, userDataDirectory: options.dataDirectory,
                                      heldBack: introHeldBack || !firstLaunch)
      signInIntro?.onFinished = { [weak self] in self?.signInIntro = nil }
      LaunchMarks.mark("signInIntro.decided")
      // A launch for a link opening in its mini-window: behind the app it came from (`buildAndShowMainWindow`).
      controller.showAndRestoreFullScreen(behindOtherApps: earlyExternalMiniWindow?.isVisible == true
                                            || AppActivation.suppressedAtLaunch && !NSApp.isActive)
      LaunchMarks.mark("window.fullScreenRestored")
      if deferWindowRestore {
        services.windows.scheduleDeferredSavedWindowsRestore()
      }
      guard firstLaunch else {
        app.engine.startMessagePump()
        later.schedule()
        // A link held for the sign-in card in the data closed (the account's own opening after its sign-in): first, before
        // the links that came during the switch. Held again if this data has the card or setup up too.
        openHeldSignInLinkOnceSignedIn()
        for url in pendingURLs { open(url) }
        pendingURLs = []
        if app.onboarding == nil { importer?.resumePendingImport() }
        importer?.resumeExtensionInstalls()
        return
      }
      // In the turn (`inTurn`; with the kill switch, in the old order with the rest): the window is in front and key for
      // the first typed key.
      later.inTurn("activate") {
        if !AppActivation.startedInBackground { AppActivation.activate() }
        LaunchMarks.mark("after.activated")
      }
      // Scripted runs (test and dev switches only). Registered before `pendingURLs` so `DEW_AFTER_SHOW_SAME_TURN=1`
      // preserves `UILaunchAfterShowTests`'s `oldOrder` (`scenarios` before `pendingURLs`), while normal launches run
      // `pendingURLs` in-turn before the first commit and `scenarios` after it.
      later.add("scenarios") { [weak self, weak app, weak controller] in
        guard let self, let app else { return }
#if DEW_E2E
        if let window = controller?.window { Harness.hooks?.runUIScenarios(app: app, window: window, options: options) }
#endif
        runScriptedImports(app: app)
      }
      // In the turn: a link opened from another app during the launch is the page the first picture shows.
      later.inTurn("pendingURLs") { [weak self, weak app, weak precreatedExternalTab] in
        guard let self else { return }
        let urls = pendingURLs
        pendingURLs = []
        for url in urls { open(url) }
        precreatedExternalTab?.liveState.launchLinkOriginalURL = nil
        precreatedExternalTab?.liveState.launchLinkAlreadyOpen = false
        precreatedExternalTab?.liveState.launchLinkScreen = nil
        if deferAppStartForExternalLink, let app {
          let externalTab = precreatedExternalTab ?? app.library.allTabs.first { $0.liveState.cameFromOtherApp }
          let gate = ExternalLinkMainPaneGate(app: app, externalTab: externalTab, miniWindow: nil,
                                              cap: 0.6, buildMainWindow: nil) { [weak self] in
            self?.externalLinkGate = nil
          }
          self.externalLinkGate = gate
          gate.start()
        }
      }
      later.add("resumeImports") { [weak self, weak app] in
        guard let self, let app else { return }
        if app.onboarding == nil { importer?.resumePendingImport() }
        importer?.resumeExtensionInstalls()
      }
      later.add("permissionGuide") { [weak app] in
        PermissionGuide.shared.noteAfterRelaunch { [weak app] in app?.showToast($0) }
        LaunchMarks.mark("account.opened")
      }
      // Safety net: ensure the deferred message pump starts even on glass-intro or hidden launches.
      app.engine.startMessagePump()
      later.schedule()
    }
  }

  enum ExternalLinkHeadStartResolution {
    case heldForAccount
    case confirmed
    case ready(NSWindow?)
  }

  /// The backend and onboarding are authoritative now. A rejected preview releases its window before the page unloads.
  static func reconcileExternalLinkHeadStart(tab: BrowserTab, wasNew: Bool, app: AppState, window: NSWindow?,
                                             closePopOut: Bool, reopenMiniWindow: () -> NSWindow?) -> ExternalLinkHeadStartResolution {
    let miniWindows = app.effects.miniWindows
    if app.showsWelcomeCard {
      miniWindows.close(tabID: tab.id, showingPage: false)
      app.runtime.unload(tab)
      tab.liveState.launchLinkOriginalURL = nil
      tab.liveState.launchLinkAlreadyOpen = false
      tab.liveState.launchLinkScreen = nil
      if wasNew {
        app.actions.keepingRecentlyClosed {
          app.actions.removeTab(tab, userInitiated: false, canUndo: false)
        }
      }
      app.deferMainPaneUntilExternalLink = false
      return .heldForAccount
    }
    app.engine.startMessagePump()
    if let window, miniWindows.confirmLinkHeadStart(tab: tab, app: app, window: window) {
      LaunchMarks.mark("link.miniWindowConfirmed")
      return .confirmed
    }
    return .ready(closePopOut ? nil : reopenMiniWindow())
  }

  /// Flipped container for early-mounted restored-tab views inside `adoptedEarlyWindow`.
  private final class FlippedEarlyBrowserClipView: NSView {
    override var isFlipped: Bool { true }
  }

  /// Restores the main window (and its saved tab) once a cold-launch external link has finished its first load (or
  /// after a short cap / mini-window close), preventing background main-window construction and tab restore from
  /// competing with the external link's first paint.
  @MainActor
  private final class ExternalLinkMainPaneGate {
    private weak var app: AppState?
    private weak var externalTab: BrowserTab?
    private weak var miniWindow: NSWindow?
    private let cap: TimeInterval
    private var buildMainWindow: (@MainActor (Bool) -> Void)?
    private var onComplete: (@MainActor () -> Void)?
    private var resumed = false
    private var fastSettleScheduled = false
    private var keepAlive: ExternalLinkMainPaneGate?
    private var timer: DispatchWorkItem?
    private var settleTimer: DispatchWorkItem?
    private var closeObserver: (any NSObjectProtocol)?

    init(app: AppState, externalTab: BrowserTab?, miniWindow: NSWindow?, cap: TimeInterval,
         buildMainWindow: (@MainActor (Bool) -> Void)?, onComplete: (@MainActor () -> Void)?) {
      self.app = app
      self.externalTab = externalTab
      self.miniWindow = miniWindow
      self.cap = cap
      self.buildMainWindow = buildMainWindow
      self.onComplete = onComplete
    }

    func start() {
      guard externalTab != nil else { resumeNow(); return }
      keepAlive = self
      if let miniWindow {
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: miniWindow, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.resumeNow(behindOtherApps: Self.closedBackToOtherApp) }
        }
      }
      watch()
      guard !resumed else { return }
      let work = DispatchWorkItem { [weak self] in
        MainActor.assumeIsolated { self?.resumeNow() }
      }
      timer = work
      DispatchQueue.main.asyncAfter(deadline: .now() + cap, execute: work)
    }

    func cancel() {
      guard !resumed else { return }
      resumed = true
      let mini = miniWindow
      let app = self.app
      cleanup()
      app?.services.windows.ensureFirstWindow = nil
      if let mini {
        app?.effects.miniWindows.controller(for: mini)?.installSwiftUIChromeIfNeeded()
      }
    }

    /// Its mini-window closed with the keyboard going back to the app the link came from
    /// (`MiniWindowRegistry.handingKeyboardBack`), or with Dew not active: the main window comes up behind that app's.
    /// Else (the page closing itself with Dew active) it comes up in front with the keyboard, as before the gate.
    static var closedBackToOtherApp: Bool { MiniWindowRegistry.handingKeyboardBack || !NSApp.isActive }

    /// - Parameter behindOtherApps: the main window comes up behind other apps' windows (`buildAndShowMainWindow`).
    func resumeNow(behindOtherApps: Bool = true) {
      guard !resumed else { return }
      resumed = true
      let build = buildMainWindow
      let complete = onComplete
      cleanup()
      if let mini = miniWindow {
        app?.effects.miniWindows.controller(for: mini)?.installSwiftUIChromeIfNeeded()
      }
      build?(behindOtherApps)
      if let app {
        app.deferMainPaneUntilExternalLink = false
        if !app.isClosed { app.start() }
      }
      complete?()
    }

    private func cleanup() {
      timer?.cancel()
      timer = nil
      settleTimer?.cancel()
      settleTimer = nil
      if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
      closeObserver = nil
      buildMainWindow = nil
      onComplete = nil
      keepAlive = nil
    }

    private func watch() {
      guard !resumed else { return }
      guard let app, !app.isClosed else {
        cancel()
        return
      }
      guard let externalTab else { resumeNow(); return }
      if (externalTab.liveState.startedFirstLoad && !externalTab.liveState.isLoading) || externalTab.liveState.loadError != nil {
        // Yield one display frame (~16 ms), matching RestoredTabChromeGate, so Chromium's GPU process commits
        // and WindowServer presents the painted link IOSurface before chrome swaps and builds the main window.
        guard !fastSettleScheduled else { return }
        fastSettleScheduled = true
        let settle = DispatchWorkItem { [weak self] in
          MainActor.assumeIsolated { self?.resumeNow() }
        }
        settleTimer = settle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016, execute: settle)
        return
      }
      withObservationTracking {
        _ = externalTab.liveState.startedFirstLoad
        _ = externalTab.liveState.isLoading
        _ = externalTab.liveState.loadError
      } onChange: { [weak self] in
        Task { @MainActor [weak self] in self?.watch() }
      }
    }
  }

  /// Defers full main-window chrome (`MainWindowController` + wallpaper build) until an early-mounted restored tab
  /// paints its first real frame, user input arrives, or a short cap elapses, so Chromium composites and presents the
  /// restored page without main-thread contention.
  @MainActor
  private final class RestoredTabChromeGate {
    private weak var app: AppState?
    private weak var primaryTab: BrowserTab?
    private weak var earlyWindow: MainWindow?
    private weak var clipView: NSView?
    private weak var commands: CommandSystem?
    private let cap: TimeInterval
    private var buildMainWindow: (@MainActor (Bool) -> Void)?
    private var onComplete: (@MainActor () -> Void)?
    private var resumed = false
    private var fastSettleScheduled = false
    private var dclSettleDeadline: DispatchTime?
    private var keepAlive: RestoredTabChromeGate?
    private var capTimer: DispatchWorkItem?
    private var settleTimer: DispatchWorkItem?
    private var closeObserver: (any NSObjectProtocol)?
    private var inputMonitor: Any?

    init(app: AppState, primaryTab: BrowserTab, earlyWindow: MainWindow, clipView: NSView, commands: CommandSystem,
         cap: TimeInterval, buildMainWindow: @escaping @MainActor (Bool) -> Void, onComplete: @escaping @MainActor () -> Void) {
      self.app = app
      self.primaryTab = primaryTab
      self.earlyWindow = earlyWindow
      self.clipView = clipView
      self.commands = commands
      self.cap = cap
      self.buildMainWindow = buildMainWindow
      self.onComplete = onComplete
    }

    func start() {
      keepAlive = self
      if let early = earlyWindow {
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: early, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.cancel(closeEarlyWindow: false) }
        }
      }
      // Pointer action: none — plumbing: routes live-page input directly and wakes deferred shell chrome safely.
      inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
        nonisolated(unsafe) let e = event
        nonisolated(unsafe) var result: NSEvent? = event
        MainActor.assumeIsolated {
          guard let self, !self.resumed else { return }
          if e.type == .keyDown {
            if e.modifierFlags.contains(.command), e.commandKeyCharacter == "q" {
              self.cancel(closeEarlyWindow: false)
              NSApp.terminate(nil)
              result = nil
              return
            }
            if e.modifierFlags.intersection([.command, .control]).isEmpty {
              // Plain typing goes directly to the focused live web page without reparenting mid-event; build chrome next turn.
              DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.resumeNow(fromInput: true) }
              }
              return
            }
            // Command/Control shortcut: build full shell + commands + menu bar first, then route through KeyboardMonitor.
            let commands = self.commands
            self.resumeNow(fromInput: true)
            result = commands?.monitor.handleWindowKeyEvent(e)
            return
          }
          guard let early = self.earlyWindow, e.window === early else { return }
          if let clip = self.clipView, clip.bounds.contains(clip.convert(e.locationInWindow, from: nil)) {
            // Click inside the live web page: deliver untouched to Chromium, then mount chrome on the next turn.
            DispatchQueue.main.async { [weak self] in
              MainActor.assumeIsolated { self?.resumeNow(fromInput: true) }
            }
            return
          }
          // Click on the placeholder frame outside the page: materialize chrome and swallow so unseen buttons aren't clicked.
          self.resumeNow(fromInput: true)
          result = nil
        }
        return result
      }
      watch()
      guard !resumed else { return }
      let work = DispatchWorkItem { [weak self] in
        MainActor.assumeIsolated { self?.resumeNow(fromInput: false) }
      }
      capTimer = work
      DispatchQueue.main.asyncAfter(deadline: .now() + cap, execute: work)
    }

    func cancel(closeEarlyWindow: Bool = true) {
      guard !resumed else { return }
      resumed = true
      let early = earlyWindow
      let app = self.app
      let complete = onComplete
      cleanup()
      app?.services.windows.ensureFirstWindow = nil
      if let early {
        MaxGlassWallpaper.clearFirstShowDeferral(for: early)
        if closeEarlyWindow {
          early.orderOut(nil)
          early.close()
        }
      }
      if !closeEarlyWindow, let app {
        app.services.windows.windowWillClose(app)
      }
      complete?()
    }

    func resumeNow(fromInput: Bool) {
      guard !resumed else { return }
      resumed = true
      let build = buildMainWindow
      let complete = onComplete
      cleanup()
      build?(fromInput)
      complete?()
    }

    private func cleanup() {
      capTimer?.cancel()
      capTimer = nil
      settleTimer?.cancel()
      settleTimer = nil
      if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
      closeObserver = nil
      if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
      inputMonitor = nil
      buildMainWindow = nil
      onComplete = nil
      keepAlive = nil
    }

    private func watch() {
      guard !resumed else { return }
      guard let app, !app.isClosed, earlyWindow != nil else {
        cancel()
        return
      }
      guard let tab = primaryTab else { resumeNow(fromInput: false); return }
      let live = tab.liveState
      let fullReady = (live.startedFirstLoad && !live.isLoading) || live.loadError != nil
      if fullReady {
        guard !fastSettleScheduled else { return }
        fastSettleScheduled = true
        settleTimer?.cancel()
        // Yield at most one display frame (~16 ms), never overshooting an active DCL settle deadline.
        let oneFrame = DispatchTime.now() + 0.016
        let deadline = dclSettleDeadline.map { min(oneFrame, $0) } ?? oneFrame
        let settle = DispatchWorkItem { [weak self] in
          MainActor.assumeIsolated { self?.resumeNow(fromInput: false) }
        }
        settleTimer = settle
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: settle)
        return
      }
      if live.startedFirstLoad && live.mainContentLoadedAt != nil && dclSettleDeadline == nil {
        let deadline = DispatchTime.now() + 0.080
        dclSettleDeadline = deadline
        // DOMContentLoaded fired while subresources/styles/cold GPU shaders may still be finishing first paint:
        // allow up to 80 ms (short-circuited to <= 16 ms above if full load finishes sooner, or instantly on user
        // input) so MainWindowController.init (~90-110 ms) does not preempt the first painted IOSurface swap.
        let settle = DispatchWorkItem { [weak self] in
          MainActor.assumeIsolated { self?.resumeNow(fromInput: false) }
        }
        settleTimer = settle
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: settle)
      }
      withObservationTracking {
        _ = live.startedFirstLoad
        _ = live.isLoading
        _ = live.mainContentLoadedAt
        _ = live.loadError
      } onChange: { [weak self] in
        Task { @MainActor [weak self] in self?.watch() }
      }
    }
  }

  /// The launch's scripted imports (`ui-import-*` switches, test and dev runs only).
  private func runScriptedImports(app: AppState) {
#if DEW_E2E
    if let spec = TestLaunch.value("ui-import-browser"), let importer {
      Harness.hooks?.runScriptedImport(spec: spec, importer: importer, app: app, reportDirectory: options.dataDirectory)
    }
#endif
  }

  /// What every browser window gets once built: sidebar drags, the edge reveal, held-⌘ badges, its keys through the
  /// keyboard pipeline, and the shortcut mode for its focus state.
  private func configure(_ app: AppState, _ controller: MainWindowController) {
    guard let window = controller.window as? MainWindow else { return }
    app.dragController.window = window
    app.edgeReveal.install(on: window)
    app.commandHold.install()
    app.workspaceRow.install()
    app.nowPlaying.install()
    let commands = commandSystem
    // Unwrap first: `commands?.monitor.handleWindowKeyEvent(event) ?? event` flattens a consumed key (nil) back into the event.
    window.keyEventFallback = { [weak commands] event in
      guard let commands else { return event }
      return commands.monitor.handleWindowKeyEvent(event)
    }
    app.focus.shortcutModeProvider = { [weak env = commands?.env] in env?.currentShortcutMode ?? .preferDew }
    app.focus.overrideGivesKeysProvider = { [weak env = commands?.env] in env?.overrideGivesDewTheKeys ?? false }
  }

  /// The browser window's state that `responder` is in, else the active one's (the keyboard resolver asks about the
  /// key window's first responder).
  private func app(containing responder: NSResponder) -> AppState? {
    let window = (responder as? NSView)?.window ?? (responder as? NSWindow)
    return window.flatMap { window in services?.windows.open.first { $0.window === window } } ?? appState
  }

  /// Command registry + keyboard pipeline + Lazy Search, wired to the active window's state.
  private func installCommandSystem(app: AppState, deferMenuInstall: Bool = false) -> CommandSystem {
    let commands = CommandSystem(context: app, userDataDirectory: options.dataDirectory,
                                 networkSuggestions: !options.mockEngine)
    commandSystem = commands
    app.commandSystem = commands
    app.historyIndex.didChange = { [weak commands] reloaded in commands?.historyDidChange(reloaded: reloaded) }
    // A new workspace got its first name, however its settings closed (Return, Save, a click outside): Lazy Search opens
    // in it, once those settings are gone, while the active window shows it and it holds nothing yet.
    // (Actions are shared by every window; the command system acts on the active one.)
    // A click outside that kept the name is still down: checked once it's released (its row's tap may switch away).
    app.actions.onNamedAfterCreating = { [weak app, weak commands] ws in
      @MainActor func open() {
        guard let app, let commands, commands.env.context.currentWorkspaceID == ws.id, ws.onlyContainsFreshNewPage,
              ws.liveState.editingAttribute == nil, app.library.workspaces.contains(ws) else { return }
        commands.env.newPageAfterNamingWorkspace()
      }
      guard NSEvent.pressedMouseButtons != 0 else { return DispatchQueue.main.async { open() } }
      Task { @MainActor in
        var waited = 0
        while NSEvent.pressedMouseButtons != 0, waited < 300 { try? await Task.sleep(for: .milliseconds(10)); waited += 1 }
        try? await Task.sleep(for: .milliseconds(30))   // the release's own action (a row's tap) first
        open()
      }
    }
    let env = commands.env
    // "Search <engine> for" on a page's selection searches the engine Lazy Search does.
    services?.runtime.searchEngine = { [weak env] in env?.settings.settings.preferredSearchEngine ?? .google }
    // One reporter for what the person does with pages and with commands (Tips: `HintSystem` listens).
    env.hints = app.actions.hints
    commands.resolver.miniWindowTabID = { [weak app] window in app?.effects.miniWindows.tabID(for: window) }
    // Each browser window's own panes and questions (more windows: the responder's window's).
    commands.resolver.webArea = { [weak self] responder in self?.app(containing: responder)?.webArea(containing: responder) }
    commands.resolver.browserContaining = { [weak self] responder in
      let app = self?.app(containing: responder)
      return app?.browserHandle(containing: responder) ?? app?.extensions?.popupBrowser(containing: responder)
        ?? GoogleBrowserSignInWindow.browser(containing: responder)
    }
    // Which page the person last clicked in (a focused video there has the plain keys), kept on its tab for the top
    // bar's "Currently on a video" and the card's look; a page switch clears it there (`TabRuntime`).
    commands.resolver.pageKeysClicked = { [weak self] browser in
      self?.services?.runtime.tab(for: browser)?.liveState.videoKeysClicked
    }
    commands.resolver.onClickedPageChanged = { [weak self] old, new in
      guard let runtime = self?.services?.runtime else { return }
      if let old, let tab = runtime.tab(for: old), tab.liveState.videoKeysClicked { tab.liveState.videoKeysClicked = false }
      if let new, let tab = runtime.tab(for: new), !tab.liveState.videoKeysClicked { tab.liveState.videoKeysClicked = true }
    }
    // DevTools docked beside a page, in that page's own view: no shortcuts while typing there, as in DevTools' window.
    commands.resolver.isDevTools = { [weak self] responder in
      self?.app(containing: responder)?.browserHandle(containing: responder)?.dockedDevToolsContains(responder) == true
    }
    // Modern's Esc twice in docked DevTools: the page it's docked beside takes the keyboard (design rule M12). A pane's
    // page in the browser window takes it as a pane does (`setKeyboardFocus`: it's the focused pane too, which Dew's
    // keys act on); a mini-window's or a Peek's just takes it. A Peek's page goes by its popup id, as its focus scripts
    // do.
    commands.env.keyboardFromDevToolsToPage = { [weak self] in
      guard let window = NSApp.keyWindow, let responder = window.firstResponder, let app = self?.app(containing: responder),
            let browser = app.browserHandle(containing: responder), browser.dockedDevToolsContains(responder),
            let id = app.runtime.tab(for: browser)?.id
              ?? (app.popupModalBrowser(containing: responder) != nil ? AppState.popupModalID(browser.id) : nil) else { return nil }
      if window === app.window, let area = app.webArea(containing: responder) {
        app.setKeyboardFocus(area)
      } else {
        app.runtime.focusPage(browser, in: window)
      }
      return id
    }
    commands.resolver.isExtensionPopup = { [weak app] responder in app?.extensions?.popupBrowser(containing: responder) != nil }
    commands.resolver.isPopupModal = { [weak self] responder in self?.app(containing: responder)?.popupModalBrowser(containing: responder) != nil }
    commands.resolver.htmlFullscreenTabID = { [weak self] window in
      // WebKit's own fullscreen window (`BrowserHandle.ownFullscreenWindow`) is a page's video window too.
      guard window is HTMLFullscreenWindow else { return self?.services?.runtime.tab(inOwnFullscreenWindow: window)?.id }
      return self?.services?.windows.open.lazy.compactMap { $0.htmlFullscreenTab(in: window) }.first?.id
    }
    // ⌘W in the engine's own fullscreen window takes the page out of fullscreen, as in the shell's window
    // (`HTMLFullscreenWindowController.windowShouldClose`); it has no close of its own.
    commands.monitor.closeKeyWindow = { [weak self] window in
      guard let runtime = self?.services?.runtime, let tab = runtime.tab(inOwnFullscreenWindow: window) else { return window.performClose(nil) }
      runtime.browser(for: tab)?.exitFullscreen()
    }
    app.keyEventHandler = { [weak commands] event, isPreDispatch in
      commands?.handleEngineKeyEvent(event, isPreDispatch: isPreDispatch) ?? false
    }
    app.services.showQuickSearch = { [weak self] in self?.showQuickSearch() }
    app.services.hideQuickSearch = { [weak self] in self?.quickSearch.hide() }
    app.services.quickSearchScreen = { [weak self] in self?.quickSearch.screen }
    app.openCommandBar = { [weak env] request in
      guard let env else { return }
      switch request.mode {
      // Over a New Page under Modern, its own search instead (`toggleNewPagesOwnSearch`).
      case .search: if !env.toggleNewPagesOwnSearch() { env.presentLazySearch() }
      case .newPage(let inSide): env.presentLazySearch(inSide: inSide, createLastTab: true)
      case .editURL(let tabID): env.editTabURL(tabID)
      }
    }
    let menu = MenuBarBuilder(env: env, appTarget: self)
    if !deferMenuInstall { menu.install() }
    menuBar = menu
    installExtensionsSystem(app: app, commands: commands)
    let importer = ImportSystem(commands: commands, library: app.library, database: app.database, engine: app.engine)
    // The profile's own preferences (a `--user-data-dir` profile has its own suite, never the installed app's).
    importer.defaults = Self.profileDefaults(options)
    importer.accountKey = options.accountDirectory?.lastPathComponent ?? ""
    importer.dataDirectory = options.dataDirectory
    importer.setupIsShowing = { [weak app] in app?.onboarding != nil }
    let importSources = ImportSourcesStore(userDataDirectory: options.dataDirectory)
    importer.onImportApplied = { [weak app] summary in
      importSources.add(summary.sources)
      guard let app else { return }
      // Imported tab groups without a name: Dew Agent names them in the background (Name pages and workspaces on).
      AppExtras.core?.importedUnnamedFolders(summary.unnamedFolders, in: app)
      // SigmaOS's site settings, as after an edit in Preferences › Websites › Default.
      if summary.browser.family == .sigmaOS, summary.succeeded.contains(.session) {
        app.runtime.sitePreferenceDidChange(host: nil)
        app.enginePreferences.applyDefaultContentSettings()
        app.runtime.savedSiteSettings.refresh()
      }
      Task { @MainActor in
        await app.historyIndex.reload(from: app.history)
        for window in app.allWindows { window.refreshDisplayedTabs(immediately: true) }
      }
    }
    // SigmaOS from this Mac's own home: never in a dev copy or test run (they don't read the real SigmaOS; E2E uses a
    // fixture home and scripts the passwords).
    importer.offersSigmaOS = !options.isDevOrTestLaunch
    if !options.isDevOrTestLaunch {
      importer.countSigmaOSPasswords = { await SigmaOSPasswordImport.countWithinCap { await SigmaOSPasswordImporter.count() } }
      importer.bringOverSigmaOSPasswords = { [weak self] in
        guard let app = self?.appState else { return .failed }
        return await SigmaOSPasswordImportFlow.bringOverForImport(app: app)
      }
    }
    // Setup's SigmaOS account source, which only Dew's own build has.
    AppExtras.sigmaOSAccount?.importerMade(importer, app: app)
    self.importer = importer
    // Lazy Search's suggestion row.
    env.suggestions = app.services.suggestions
    env.recordSuggestionSignal = { [weak app] signal, tabID in app?.services.record(signal, page: tabID.flatMap { app?.findTab($0) }) }
    // The agents in the commands' and Lazy Search's view: Esc ends "Send to Agent"'s picking first, Lazy Search lists
    // the agents asking a question or at work, suggestions wait while one acts (`AppChatExtras.commandsMade`).
    AppExtras.appChat?.commandsMade(env, app: app)
    // Pointings over a page placed where the page is while DevTools is docked beside it.
    AgentPresence.shared.pageFrame = { [weak app] id in
      guard let runtime = app?.services.runtime, let tab = runtime.anyTab(withID: id) else { return nil }
      return runtime.browser(for: tab)?.dockedPageRect
    }
    PermissionGuide.shared.defaults = importer.defaults
    PermissionGuide.shared.relaunchApp = { [weak env] in env?.relaunchApp() }
    PermissionGuide.shared.palette = { [weak app] in app?.palette }
    PermissionGuide.shared.onOpening = { [weak app] opening in
      if opening {
        app?.showToast(ToastRequest(id: PermissionGuide.openingToastID, title: "Opening System Settings…", icon: "gearshape.fill"))
      } else {
        app?.toasts.dismiss(id: PermissionGuide.openingToastID)
      }
    }
    if Self.isAutomatedRun { PermissionGuide.shared.openSettings = { PermissionGuide.shared.opened.append($0) } }
    installPasswords(app: app, commands: commands)
    let automatedRun = Self.isAutomatedRun
    let onboarding = OnboardingSystem(commands: commands, importer: importer, userDataDirectory: options.dataDirectory,
                                      preloadDefaultBrowser: !automatedRun)
    onboarding.attach(to: app)
    self.onboarding = onboarding
    let needsOnboarding = onboarding.needsOnboarding
    if needsOnboarding && !automatedRun {
      app.onboarding = onboarding
      app.services.extensionPagesAfterTour.setupStarted()
    }
    app.services.extensionPagesAfterTour.walkthroughPending = { [weak onboarding] in onboarding?.hasPendingWalkthrough ?? false }
    // A profile past setup whose ad blocker is Dew's and not in (the first launch of this build, or a try that failed),
    // or with a pick still waiting for its install: it installs behind the window, once the engine has listed its
    // extensions. Setup installs them itself.
    if !needsOnboarding { app.extensions?.installDefaultsAtLaunch() }
    if !automatedRun { onboarding.resumeWalkthroughIfWaiting() }
    let siteStore = LibrarySitePreferenceStore(library: app.library) { [weak app] preference in
      // Rows live in the library (each saved when it changes); re-apply zoom to the open pages the row covers.
      app?.runtime.sitePreferenceDidChange(host: preference?.host)
      // The default row is every site's default in the engine; a site's Location and Notifications go to every profile
      // (the edit itself wrote the shared profile and the page's).
      if preference == nil { app?.enginePreferences.applyDefaultContentSettings() } else { app?.runtime.savedSiteSettings.refresh() }
    }
    // A site's camera or microphone chosen in its settings: the person's own now, not what the one-time merge filled.
    siteStore.onContentSettings = { [weak app] preference, writes in
      guard let host = PagePreference.normalizedHost(preference?.host), !host.isEmpty else { return }
      let kinds: [SitePermissionKind] = writes.compactMap { $0.kind == .camera ? .camera : $0.kind == .microphone ? .microphone : nil }
      if !kinds.isEmpty { app?.runtime.savedSiteSettings.mediaChosen(host: host, kinds: kinds) }
    }
    // A private page's edits: kept in memory, re-applied to the open private pages they cover (nothing to save).
    let privateSiteStore = PrivateSitePreferenceStore(library: app.library) { [weak app] preference, contentSettings in
      app?.runtime.sitePreferenceDidChange(host: preference?.host, privateContentSettings: contentSettings)
    }
    // Third-party cookies allowed or blocked on a site: its open pages reload.
    siteStore.onThirdPartyCookiesChange = { [weak app] site in app?.runtime.reloadPages(onSiteOf: site) }
    privateSiteStore.onThirdPartyCookiesChange = { [weak app] site in app?.runtime.reloadPages(onSiteOf: site) }
    commands.sitePreferences = SitePreferencesHost(store: siteStore, engine: app.engine, privateStore: privateSiteStore)
    return commands
  }

  /// Built-in password manager: page script, script messages, navigation / close
  /// notifications; the shell shows its suggestions over pages and the title-bar key button.
  private func installPasswords(app: AppState, commands: CommandSystem) {
    let passwords = PasswordsSystem(commands: commands, userDataDirectory: options.dataDirectory, account: accountData?.passwordScope)
    passwords.autofill = AutofillSystem(passwords: passwords, account: accountData?.passwordScope)
    passwords.autofill?.setEnabled(app.preferences.fillCardsAndAddresses)
    passwords.unlockChoice = { [weak app] in app?.preferences.passwordsUnlock ?? .default }
    // Address and card suggestions take their keys first, before Dew's shortcuts (bare ↓ is "Next page").
    commands.monitor.listKeys = { [weak passwords] event in passwords?.autofill?.handleWindowKey(event) ?? false }
    // An account taking the open folder in this launch has its own saved passwords: the list read for no one goes.
    accountData?.ownerDidChange = { [weak passwords] in
      if passwords?.sharesUnlock == true { passwords?.managerUnlock.lock() }  // another account's logins: its own answer
      passwords?.controller.storeDidChange()
      passwords?.autofill?.controller.storeDidChange()
      passwords?.passkeysDidChange()
    }
    self.passwords = passwords
    app.passwords = passwords
    importer?.savePasswords = { [weak passwords] logins in
      await passwords?.importRows(logins.map { PasswordCSV.Row(host: $0.host, username: $0.username, password: $0.password) }) ?? 0
    }
    passwords.browserForTab = { [weak app, weak passwords] id in
      app?.findTab(id).flatMap { app?.runtime.browser(for: $0) } ?? passwords?.popup(forPage: id)
    }
    // A page's pop-up (a site's "Sign in" window): its logins and addresses as a page's of its own (`PasswordsSystem+Popups`).
    app.runtime.onPopupScriptMessage = { [weak passwords] name, body, origin, isMainFrame, popup, openerTabID in
      passwords?.handlePopupScriptMessage(name: name, body: body, origin: origin, isMainFrame: isMainFrame, popup: popup, openerTabID: openerTabID)
    }
    app.runtime.onPopupDocumentLoadStarted = { [weak passwords, weak app] popup in
      passwords?.popupDidNavigate(popup)
      // Open-app questions the popup's previous document asked: Cancel, wherever they show.
      guard let app else { return }
      for presenter in ModalCards.allPresenters(app) { presenter.popupNavigated(popup) }
    }
    app.runtime.onPopupGone = { [weak passwords, weak app] popup in
      passwords?.popupGone(popup)
      if let app { ModalCards.askerGone(popup, app: app) }
    }
    passwords.pageOfBrowser = { [weak app] browser in app?.runtime.tab(for: browser)?.id }
    passwords.onPageFilled = { [weak app] id in app?.runtime.notePageFilled(tabID: id) }
    let engine = app.engine
    // Dew's own passkeys answer sites' WebAuthn (Chromium patch 0067); a page's autofill passkeys go to Dew's list.
    passwords.installPasskeyStore(engine: engine)
    // A sign-in no card of Chromium's showed asks for Touch ID in Dew's passkey card over its page, as Chromium's cards
    // show (`present(passkey:for:asking:)`).
    // A fill picked in the list under a field asks for Touch ID in Dew's card over its page, as a passkey's question does.
    // A copy's card asks over the focused page.
    passwords.focusedPage = { [weak app] in app?.focusedTab?.id }
    // No list under a page's card: the person answers the card first (Dew back in front refocuses the field under it).
    let opensLists: (UUID) -> Bool = { tabID in PageCards.existingPresenter(for: tabID)?.current == nil }
    passwords.controller.opensLists = opensLists
    passwords.autofill?.controller.opensLists = opensLists
    passwords.presentFillAsk = { [weak app, weak passwords] ask, tabID in
      guard let app, let tab = app.findTab(tabID) else { return false }
      app.effects.present(fillAsk: ask, for: tab, asking: passwords?.browserForTab(tabID))
      return true
    }
    passwords.passkeyCards.presentQuestion = { [weak app] question, id in
      guard let app, let asker = app.runtime.asker(forBrowser: id), let host = app.runtime.host else { return false }
      host.present(passkey: question, for: asker.tab, asking: asker.browser)
      return true
    }
    app.runtime.onPasskeyAutofill = { [weak passwords] tabID, passkeys, otherDevice in
      passwords?.passkeyAutofill(tabID: tabID, passkeys: passkeys, otherDevice: otherDevice)
    }
    passwords.onUserScriptsChanged = { [weak passwords] in engine.setUserScripts(PageScripts.all + (passwords?.userScripts ?? [])) }
    // The Safari choice's script (no `navigator.userAgentData`), from the site settings now and on each change.
    PageScripts.safariUserAgentData = SafariUserAgentData.needed(in: app.library, engineHides: engine.supportsWorkerUserAgents)
    PageScripts.mobileNavigatorPlatform = engine.decidesSiteUserAgents && MobileNavigatorPlatform.needed(in: app.library)
    app.runtime.onUserAgentChoicesChanged = { [weak app] in app?.userAgentChoicesChanged() }
    engine.setUserScripts(PageScripts.all + passwords.userScripts)
    app.runtime.onScriptMessage = { [weak passwords, weak app] name, body, origin, isMainFrame, tabID in
      if name == WebNotificationFilter.messageName { app?.notificationBlocked(tabID: tabID); return }
      passwords?.handleScriptMessage(name: name, body: body, origin: origin, isMainFrame: isMainFrame, tabID: tabID)
    }
    DewWorldContexts.shared.pageOf = { [weak app] browser in app?.runtime.tab(for: browser)?.id }
    // WebKit routing's one-time sign-in note (on a service's first sign-in page in a WebKit page), in the active window.
    app.runtime.webKitRouting.onSignInNote = { [weak app] _ in
      app?.activeApp.toasts.post(Toast(id: "webkit.signInNote", title: WebKitRouting.signInNote, icon: "key.fill", sticky: false,
                                       showsDismissButton: true))
    }
    app.runtime.webKitRouting.log = { line in NSLog("Dew: %@", line) }
    app.runtime.onDocumentLoadStarted = { [weak passwords, weak app] id, url in
      passwords?.tabDidNavigate(id)
      // Dew Agent's "Always": the tab the person asked from leaving their site ends it for that question. What an agent
      // pointed out was on the document that's gone, and so were Dew's world's contexts.
      if let app { AppExtras.appChat?.documentLoadStarted(id, url: url, in: app) }
      AgentPresence.shared.changePointings { $0.pageChanged(id) }
      DewWorldContexts.shared.forget(id)
    }
    app.runtime.onDocumentLoaded = { [weak app] id in
      app?.notificationMuting.documentChanged(id)
      app?.updateNotificationMuting()
    }
    app.runtime.onFedCmChooserRoom = { [weak app] tabID, width in
      guard let app else { return false }
      if width <= 0 {
        app.allWindows.forEach { $0.fedcmChooserGone(tabID) }
        return false
      }
      return app.allWindows.contains { $0.fedcmChooserWantsRoom(tabID, width) }
    }
    app.runtime.onBrowserGone = { [weak passwords, weak app] id in
      PageCards.browserGone(id)
      app?.allWindows.forEach { $0.fedcmChooserGone(id) }
      AgentPresence.shared.changePointings { $0.pageChanged(id) }
      DewWorldContexts.shared.forget(id)
      passwords?.tabDidClose(id)
      app?.notificationMuting.documentChanged(id)
    }
    app.runtime.onBrowserIDGone = { [weak app] browserID in
      app?.extensions?.browserDidClose(browserID)
    }
  }

  /// Initial user script list for early cold-launch browser creation, matching `installPasswords` on the first call so
  /// `engine.setUserScripts` stays at v1 without triggering a mid-launch 105 KB broadcast.
  private static func earlyLaunchUserScripts(dataDirectory: URL) -> [UserScript] {
    let prefetched = LaunchPrefetch.peekExtensionSettings(for: dataDirectory)
    let settings = prefetched.loaded
      ? prefetched.settings
      : JSONFileExtensionSettingsPersistence(url: dataDirectory.appendingPathComponent("extensions.json")).load()
    let isBuiltInDefault = (settings?.defaultPasswordManager ?? ExtensionDefaults.builtIn) == ExtensionDefaults.builtIn
    // Gmail's promo stand-in from the same settings, so an early browser (a restored Gmail page, a Gmail link that
    // opened Dew) has it from its first document; `installExtensionsSystem` sets it again from the loaded model.
    PageScripts.gmailPromoStandIn = GmailPromoStandIn.applies(adBlocker: settings?.defaultAdBlocker ?? ExtensionDefaults.builtIn)
    return PageScripts.all + (isBuiltInDefault ? [PasswordsPageScript.userScript] : []) + [AutofillPageScript.userScript]
  }

  /// E2E / UI-scenario / perf launches never show onboarding (`--e2e=<spec>` isn't matched by the model's own check).
  static var isAutomatedRun: Bool {
    TestLaunch.isAutomated() || DevLaunch.skipsOnboarding()
  }

  /// Extensions UX: pinned icons, manager, launcher, popups docked in the right panel.
  private func installExtensionsSystem(app: AppState, commands: CommandSystem) {
    let extensions = ExtensionsSystem(commands: commands, controller: app.engine.extensions,
                                      userDataDirectory: options.dataDirectory)
    app.extensions = extensions
    if #available(macOS 15.4, *),
       let sessionExtensions = app.engine.underlying.extensions as? SessionExtensions {
      app.services.extensionHost = WebKitExtensionHost(services: app.services, extensions: sessionExtensions)
    }
    // Extensions controlling pages (`chrome.debugger`): their page markers and Stop.
    ExtensionDebuggers.shared.connect(app.engine.extensions) { [weak app] browser in app?.runtime.tab(forBrowser: browser)?.id }
    // A page Chrome made (an extension's `chrome.tabs.create`) reaches Dew once Chrome's window is known, after the
    // extension may already have attached to it: its session finds the page then.
    app.runtime.onBrowserRegistered = { tab, handle in
      ExtensionDebuggers.shared.browserRegistered(handle.id, tab: tab.id)
      AgentPresence.shared.browserRegistered(handle.id, tab: tab.id)
    }
    extensions.personOpenedExtension = { [weak pages = app.services.extensionPagesAfterTour] id in pages?.personOpened(id) ?? false }
    // Gmail's promo stand-in follows the ad blocker pick: at launch only the flag, as `installPasswords` sends the list
    // next (the one the early launch sent, so no second broadcast); later picks through `AppState.adBlockerChoiceChanged`.
    PageScripts.gmailPromoStandIn = GmailPromoStandIn.applies(adBlocker: extensions.model.settings.defaultAdBlocker)
    let settingsChanged = extensions.model.onSettingsChange
    extensions.model.onSettingsChange = { [weak app, weak model = extensions.model] in
      settingsChanged?()
      if let model { app?.adBlockerChoiceChanged(model.settings.defaultAdBlocker) }
    }
    // Picked defaults' extensions (Dew's ad blocker, uBlock Origin Lite) install by themselves, never under automation
    // (the ad blocker's E2E spec turns it on).
    extensions.installsDefaultExtensions = !Self.isAutomatedRun
    extensions.engineDescription = { [weak app] in app?.engine.versionDescription }
    extensions.isSetupShowing = { [weak app] in app?.onboarding != nil }
    extensions.syncsWithOtherMacs = { [weak app] in app?.liveSync?.isActive == true }
    extensions.awaitsAccountExtensions = { [weak app] in app?.liveSync?.awaitsAccountExtensions ?? false }
    extensions.importExtensionsToResume = { [weak self] in self?.importer?.extensionsToResume ?? [] }
    app.connectExtensionsToLiveSync()
    // The popups hang from, dock in and act on the active window's pages and panels.
    extensions.activeBrowser = { [weak self] in
      guard let app = self?.appState, let id = app.activeTabID, let tab = app.findTab(id) else { return nil }
      return app.runtime.browser(for: tab)
    }
    extensions.focusPage = { [weak self] page in self?.appState?.runtime.focusPage(page) }
    // A camera or microphone question from an extension's popup or side panel: Dew's card on the page it acts on, gone
    // with the extension's page.
    // Uninstalled: its camera and microphone row goes (the engine clears its answers in every profile itself).
    extensions.model.onUninstalled = { [weak self] id in self?.appState?.runtime.forgetExtensionRow(id) }
    extensions.askMediaCapture = { [weak self] request, asker, page in
      guard let app = self?.appState else { request.respond(allowed: [], remember: false); return }
      app.effects.present(mediaCapture: request, for: page.flatMap { app.runtime.tab(for: $0) }, extensionPage: asker)
    }
    extensions.extensionPageClosed = { [weak self] page in
      if let app = self?.appState { ModalCards.askerGone(page, app: app) }
    }
    // A workspace title row's buttons show the action state (setIcon, badges) of the page that workspace shows: in the
    // window that shows it (each has its own open favorite and right panel), its focused pane's page; never a
    // mini-window's. A workspace no window shows: its focused pane's page.
    extensions.rowBrowser = { [weak self] workspaceID in
      guard let services = self?.services, let workspace = services.library.workspace(withID: workspaceID) else { return nil }
      let tab = services.windows.window(showing: workspace)?.focusedTab ?? workspace.activeTab
      return tab.flatMap { services.runtime.browser(for: $0) }
    }
    extensions.isRightPanelShowingSplitPage = { [weak self] in self?.appState?.splitScreenShowsSideTab ?? false }
    extensions.isKeyWindowMiniWindow = { [weak self] in self?.appState?.miniWindowTabID != nil }
    // A corner card counts too: an extension's popup opening by itself would cover a page's question at the top right,
    // or take the keyboard from it.
    extensions.isQuestionShowing = { [weak self] in
      guard let app = self?.appState else { return false }
      return app.cards.questionInWindow || app.cards.questionInFocusedMiniWindow
    }
    extensions.setSidePopupVisible = { [weak self, weak extensions] visible in
      guard let app = self?.appState else { return }
      withAppAnimation(.fastSnap) {
        if visible, let id = extensions?.sidePopupExtensionID {
          app.rightPanel.sideViewType = .modal(.extensionPopup(extensionID: id))
          app.rightPanel.showing = true
        } else if case .modal(.extensionPopup) = app.rightPanel.sideViewType {
          let popupView = app.rightPanel.sideViewType
          app.rightPanel.showing = false  // which leaves the manager for next time (`RightPanelState.setShowing`)
          // Leaving with a slide: the popup's side view stays (its page mirrored) until the slide is over (`sideLeft`),
          // put back in this same change, so the manager never shows.
          if extensions?.leavingSide == nil {
            app.rightPanel.sideViewType = .home
          } else {
            app.rightPanel.sideViewType = popupView
            extensions?.holdSide(in: app)
          }
        }
      }
      app.refreshDisplayedTabs()
    }
    extensions.sidePopupToManager = { [weak self] swap in
      guard let app = self?.appState, app.rightPanel.isShowingOrOpening,
            case .modal(.extensionPopup) = app.rightPanel.sideViewType else { return false }
      if swap {
        app.rightPanel.sideViewType = .extensions
        app.refreshDisplayedTabs()
      }
      return true
    }
    extensions.sideLeft = { [weak self, weak extensions] window in
      guard let app = window as? AppState ?? self?.appState, case .modal(.extensionPopup) = app.rightPanel.sideViewType,
            extensions?.sidePopupExtensionID == nil else { return }
      app.rightPanel.sideViewType = .home
      app.refreshDisplayedTabs()
    }
    // Side panels show in the active window's right panel; a window that has one gives its right panel back when it goes
    // there, or when the panel moves to another window (one shows at a time). A closed window's is gone with it.
    let sidePanelWindow = SidePanelWindowBox()
    extensions.sidePanels.showInRightPanel = { [weak self, weak extensions] id in
      guard let active = self?.appState else { return }
      let previous = sidePanelWindow.value
      if let id, previous === active, active.rightPanel.extensionSidePanelID == id { return }
      if let previous, previous !== active || id == nil {
        withAppAnimation(.fastSnap) { previous.rightPanel.hideExtensionSidePanel() }
        previous.refreshDisplayedTabs()
        sidePanelWindow.value = nil
      }
      guard let id else { return }
      active.rightPanel.extensionSidePanelDidLeave = { [weak extensions] id in extensions?.sidePanels.rightPanelLeft(id) }
      withAppAnimation(.fastSnap) { active.rightPanel.showExtensionSidePanel(id) }
      active.refreshDisplayedTabs()
      sidePanelWindow.value = active
    }
    // Each hold is let go in the window that took it (the active one may have changed since).
    let promptWindow = SidePanelWindowBox(), popupWindow = SidePanelWindowBox()
    extensions.holdTopBarForPrompt = { [weak self] hold in
      guard let app = hold ? self?.appState : promptWindow.value, app.layout.showingExtensionPrompt != hold else { return }
      if hold, let previous = promptWindow.value, previous !== app { previous.layout.showingExtensionPrompt = false }
      promptWindow.value = hold ? app : nil
      withAppAnimation(.fastSnap) { app.layout.showingExtensionPrompt = hold }
    }
    extensions.holdTopBarShown = { [weak self] hold in
      guard let app = hold ? self?.appState : popupWindow.value, app.layout.showingExtensionPopover != hold else { return }
      if hold, let previous = popupWindow.value, previous !== app { previous.layout.showingExtensionPopover = false }
      popupWindow.value = hold ? app : nil
      withAppAnimation(.fastSnap) { app.layout.showingExtensionPopover = hold }
    }
    extensions.openWorkspaceSettings = { [weak self] id in self?.appState?.startEditingWorkspace(id, attribute: .settings) }
    extensions.workspacesOnProfile = { [weak self] id in self?.services?.library.workspacesUsing(profile: id).map(\.id) ?? [] }
  }

  // MARK: Updates

  /// Brings Check for updates' answer in the Update ready card into sight, in the open data's windows
  /// (`UpdateCardReveal`; made again for each account's services by `attachUpdater`).
  private var updateCardReveal: UpdateCardReveal?

  /// The What's new history this build carries (published builds only).
  private(set) lazy var whatsNewHistory: WhatsNewHistory? = AppUpdater.runsTestSuite() ? nil : WhatsNewHistory.load()

  /// "Update Dew to keep using it" when the server's minimum build is above this one (`MinimumBuildGate`): made in every
  /// launch (an E2E run drives it), asking the server only from a published build.
  private(set) var minimumBuild: MinimumBuildGate?

  private func startMinimumBuild() {
    guard minimumBuild == nil else { return }
    let check = MinimumBuildCheck(fetch: { [weak self] in
      guard let api = await MainActor.run(body: { self?.appState?.backend?.api }) else { throw DewAPIError.notSignedIn }
      return try await api.minimumBuild()
    })
    let gate = MinimumBuildGate(check: check, currentBuild: AppVersion.isPublished() ? AppVersion.build() : nil)
    gate.client = { [weak self] in self?.appState?.backend?.api }
    gate.readyVersion = { [weak self] in self?.updater?.readyVersion }
    gate.canInstall = { MinimumBuildGate.canInstallHere() }
    gate.checkForUpdates = { [weak self] in self?.appState?.checkForUpdates() }
    gate.restart = { [weak self] in self?.updater?.restartToUpdate() }
    minimumBuild = gate
    gate.start()
  }

  /// What's new for a newly installed build, the minimum build's check, then automatic updates (published builds only;
  /// `Updates/`).
  private func startUpdates(app: AppState) {
    presentWhatsNewIfNeeded(app: app)
    startMinimumBuild()
    if let reason = AppUpdater.disabledReason() {
      AppUpdater.log.notice("updates off: \(reason, privacy: .public)")
      return
    }
    let updater = AppUpdater()
    self.updater = updater
    attachUpdater(to: app)
    updater.start()
  }

  /// The updater shows in the open data's windows (at launch, and after an account switch: the update found before it
  /// is still ready).
  func attachUpdater(to app: AppState) {
    guard let updater else { return }
    let ready = updater.cardVersion
    updater.onUpdateReady = { [weak app, weak self] version in
      app?.readyUpdateVersion = version
      self?.minimumBuild?.evaluate()
    }
    // Check for updates' answers are in the card, in the active window's sidebar, brought into sight: by this account's
    // services (an account switch lets the last ones go).
    updateCardReveal?.stop()
    let reveal = UpdateCardReveal(services: app.services)
    updateCardReveal = reveal
    updater.revealCard = { [weak reveal] in reveal?.reveal() }
    // An answer the last account's reveal was timing goes by itself here too.
    reveal.cardChanged(to: updater.cardState)
    updater.onCardState = { [weak app, weak self] state in
      app?.updateCardState = state
      self?.updateCardReveal?.cardChanged(to: state)
    }
    let machineDefaults = app.machineDefaults
    // (The update can't be installed any more: no restart is coming. Unless Dew's quit is already under way: then
    // the mark stays, the quit may be the updater's.)
    let profile = options.resolvedUserDataDirectory
    updater.onUpdateLost = { [weak app, weak self] in
      app?.readyUpdateVersion = nil
      self?.minimumBuild?.evaluate()
      if self?.isTerminating != true {
        machineDefaults.removeObject(forKey: HintSystem.restartedByUpdaterKey)
        DewWire.clearUpdating(profile: profile)
      }
    }
    // Marked when it's asked for. A restart that doesn't come doesn't mark a later launch: if Dew is still here a
    // while after with no quit under way, the mark goes (a quit by hand after that is the person's own).
    updater.onRestartToUpdate = { [weak self] in
      let stamp = Date().timeIntervalSince1970
      machineDefaults.set(stamp, forKey: HintSystem.restartedByUpdaterKey)
      // Outside agents' `dew` waits for the new Dew rather than opening one in the middle of the install.
      let until = Date().addingTimeInterval(DewWire.updatingFor)
      DewWire.markUpdating(profile: profile, until: until)
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(HintSystem.updaterQuitGrace))
        let quitUnderWay = self?.isTerminating ?? true
        HintSystem.forgetUpdaterRestartThatNeverCame(stamp: stamp, quitUnderWay: quitUnderWay, in: machineDefaults)
        // Only this attempt's mark: a later Restart's stays.
        if !quitUnderWay { DewWire.clearUpdating(profile: profile, onlyUntil: until) }
      }
    }
    app.updater = updater
    if let ready {
      app.readyUpdateVersion = ready
      app.updateCardState = updater.cardState
    }
  }

  /// Once per newly installed build, per profile (`WhatsNewSchedule`). A profile with no record yet records the current
  /// build silently; one that's still onboarding or signed out keeps its record, so the modal shows once it's in.
  private func presentWhatsNewIfNeeded(app: AppState) {
    guard let history = whatsNewHistory, let build = AppVersion.build() else { return }
    let lastSeen = app.machineDefaults.object(forKey: WhatsNewSchedule.lastSeenBuildKey) as? Int
    // The release gate reads these log lines: keep their wording.
    switch WhatsNewSchedule.decide(history: history, currentBuild: build, lastSeen: lastSeen) {
    case .none:
      AppUpdater.log.notice("whatsNew none build=\(build)")
      return
    case .record:
      AppUpdater.log.notice("whatsNew record build=\(build)")
      // An update whose releases have no notes can still have fixed what the person reported: What's new opens with
      // just that, once their reports have been looked at.
      if let lastSeen, lastSeen < build { presentFixesIfAny(app: app, since: lastSeen, build: build) }
    case .show(let releases):
      guard Self.isFreeForWhatsNew(app) else {
        AppUpdater.log.notice("whatsNew deferred build=\(build)")
        presentWhatsNewOnceReady(app: app)
        return
      }
      if let lastSeen {
        services?.backend?.reports.quietFixes = (lastSeen + 1)...build
        // Every release since `lastSeen` on the card (the ones the line below logs); older ones under Earlier updates.
        app.modals.present(.whatsNew(history.card(afterUpdateFrom: lastSeen, currentBuild: build, currentVersion: Self.shortVersion)))
      }
      AppUpdater.log.notice("whatsNew show builds=\(releases.map(\.build).map(String.init).joined(separator: ","), privacy: .public)")
    }
    app.machineDefaults.set(build, forKey: WhatsNewSchedule.lastSeenBuildKey)
  }

  /// What's new with only "Fixed what you reported", when the person's reports have fixes in builds after `since` up to
  /// this one and no release in between had notes (so What's new didn't open by itself).
  /// Like What's new itself, it waits while the person is onboarding, signed out or answering another modal (looked at
  /// every 2 s, for up to an hour).
  private func presentFixesIfAny(app: AppState, since: Int, build: Int) {
    guard let reports = services?.backend?.reports else { return }
    Task { @MainActor [weak app] in
      await reports.presentFixes(since: since, build: build, ready: { app.map(Self.isFreeForWhatsNew) ?? false }) {
        guard let app, let history = self.whatsNewHistory else { return }
        app.modals.present(.whatsNew(history.card(afterUpdateFrom: since, currentBuild: build, currentVersion: Self.shortVersion)))
        AppUpdater.log.notice("whatsNew fixes since=\(since) build=\(build)")
      }
    }
  }

  /// What's new waits while the person is onboarding, signed out, or in another modal: a page's or Dew's question (the
  /// prompt stack, a card at the top right included: centered, What's New would hide it) or one of Dew's own
  /// (Help, Settings, Lazy Search, the report sheet).
  static func isFreeForWhatsNew(_ app: AppState) -> Bool {
    app.onboarding == nil && !app.requiresSignIn && !app.cards.questionInWindow && app.commandSystem?.env.modals.modal == nil
  }

  /// Tries again when onboarding finishes, the person signs in or the modal closes (same rules; re-arms while still
  /// deferred).
  private func presentWhatsNewOnceReady(app: AppState) {
    withObservationTracking {
      _ = Self.isFreeForWhatsNew(app)
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, let app = self.appState else { return }
          self.presentWhatsNewIfNeeded(app: app)
        }
      }
    }
  }

  /// What's New in the app menu: the newest release with notes, the ones before it under Earlier updates.
  @objc func showWhatsNew(_ sender: Any?) {
    guard let app = appState, let history = whatsNewHistory, let build = AppVersion.build(),
          let card = history.menuCard(currentBuild: build, currentVersion: Self.shortVersion) else { return }
    app.modals.present(.whatsNew(card))
  }

  /// The version the update card's title names ("0.0.96"): this app's, as published.
  static var shortVersion: String { AppVersion.value("CFBundleShortVersionString", in: Bundle.main.infoDictionary) ?? "" }

  /// About Dew, with the version people see ("0.0.4" or "Development").
  @objc func showAboutPanel(_ sender: Any?) {
    NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: AppVersion.display(), .version: ""])
  }

  var hasWhatsNew: Bool {
    guard let history = whatsNewHistory, let build = AppVersion.build() else { return false }
    return !history.releases(upTo: build).isEmpty
  }

  /// This launch's run and the profile's run before it, recorded before the engine starts (`recordRun`).
  private static var launchRun: (run: CrashReports.Run, previous: CrashReports.Run?)?

  /// main.swift, once this copy holds the profile's lock and before the engine starts: this launch is the profile's
  /// latest run, so a crash while the engine starts is the next launch's to find.
  static func recordRun(options: LaunchOptions) {
    let defaults = profileDefaults(options)
    let run = CrashReports.currentRun()
    launchRun = (run, CrashReports.recordLaunch(run, in: defaults))
  }

  /// How long after the window's first frame the previous run's crashes are looked for (`lookForPreviousRunCrashes`):
  /// 25 s, so the note after a crash shows soon after the relaunch, with time for macOS to have
  /// written Dew's own crash report. The relaunch spec waits from it.
  static let previousRunCrashLookDelay: TimeInterval = 25

  /// What crashed in this profile's previous run (`CrashReports`): Dew's own crash report, looked for off the main
  /// actor `previousRunCrashLookDelay` after the first frame (macOS writes it a few seconds after a crash, so a relaunch
  /// right after one still finds it), and the page crashes that run counted. This run counts its own as they happen. A
  /// note not acted on yet shows at once; the look's note, if any, when it's done (`CrashNote`, the card under the pages).
  private func lookForPreviousRunCrashes(app: AppState, defaults: UserDefaults) {
    crashLookStarted = true
    guard let launch = Self.launchRun, let previous = launch.previous, let bundleID = Bundle.main.bundleIdentifier else { return }
    let appName = Bundle.main.executableURL?.lastPathComponent ?? "Dew"
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(Self.previousRunCrashLookDelay))
      await Self.lookAtPreviousRun(previous, in: CrashReports.directories, appName: appName, appBundleID: bundleID, app: app)
    }
  }

  /// The look itself (E2E runs it on a made-up run and reports folder): the summary is kept, and the note to show now set.
  static func lookAtPreviousRun(_ previous: CrashReports.Run, in directories: [URL], appName: String, appBundleID: String,
                                app: AppState) async {
    let summary = await Task.detached(priority: .utility) {
      CrashReports.scan(directories, for: previous, appName: appName, appBundleID: appBundleID)
    }.value
    CrashReports.storePreviousRunSummary(summary, in: app.machineDefaults)
    app.crashNote = CrashNote.previousRunLooked(at: summary, in: app.machineDefaults)
    if let summary {
      crashLog.info("previous run: Dew crashed: \(summary.appCrashed, privacy: .public), page crashes: \(summary.pageCrashesDescription(), privacy: .public)")
    }
  }
  static let crashLog = Logger(subsystem: "com.dewbrowser.macos", category: "crashes")

  /// This run counts its page crashes as they happen, and a note not acted on yet shows (whichever account's data is
  /// open: crash notes are the Mac's).
  private func noteRunCrashes(app: AppState, defaults: UserDefaults) {
    app.crashNote = CrashNote.pending(in: defaults)
    guard let launch = Self.launchRun else { return }
    app.runtime.onPageCrash = { reason in CrashReports.notePageCrash(in: launch.run, reason: reason, defaults: defaults) }
  }

  /// The settings of a `--user-data-dir` profile (the app's standard defaults without one): the suite
  /// `defaultsSuiteName(forProfile:)` in ~/Library/Preferences, or with `--settings-in-profile` the profile's own
  /// `settings.plist` (an absolute path as the suite name: UserDefaults keeps the domain in that file).
  static func profileDefaults(_ options: LaunchOptions) -> UserDefaults {
    guard let directory = options.userDataDirectory else { return .standard }
    let suite = options.settingsInProfile
      ? directory.appendingPathComponent("settings.plist").standardizedFileURL.path
      : defaultsSuiteName(forProfile: directory)
    return UserDefaults(suiteName: suite) ?? .standard
  }

  /// The name of `profileDefaults`' domain (to read it whole: `UserDefaults.persistentDomain(forName:)`).
  static func profileDefaultsDomain(_ options: LaunchOptions) -> String {
    guard let directory = options.userDataDirectory else { return Bundle.main.bundleIdentifier ?? LaunchOptions.productionBundleIdentifier }
    return options.settingsInProfile
      ? directory.appendingPathComponent("settings.plist").standardizedFileURL.path
      : defaultsSuiteName(forProfile: directory)
  }

  /// Stable per-profile defaults suite (SHA-256 of the standardized path; `String.hashValue` is seeded per process).
  static func defaultsSuiteName(forProfile directory: URL) -> String {
    let digest = SHA256.hash(data: Data(directory.standardizedFileURL.path.utf8))
    return "\(LaunchOptions.productionBundleIdentifier).profile." + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
  }

  /// ⌘Q's hold / double-tap is the keyboard pipeline's (`KeyEventPipeline.handleQuit`, with "Hold or double tap ⌘Q to
  /// quit" from `CommandSettings`): a quit that reaches here is confirmed.
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    QuitMarks.mark("app.shouldTerminate")
    let reply = shutDownThenTerminate()
    // A held log out / restart / shutdown quit whose request ends here without starting Dew's quit ("Quitting Dew?"):
    // answered at once, canceled, as AppKit did, instead of never (`PowerOffQuit`). Checked here, not after the
    // request: DewEngineApplication runs the terminate later.
    if reply == .terminateCancel, !isTerminating { PowerOffQuit.answerHeld(cancelled: true) }
    return reply
  }

  /// Quit: flush the session synchronously, then let the engine close its browsers and tear Chromium down
  /// (`BrowserEngine.shutdown()`) on the NORMAL run loop — the first request is canceled and terminate is sent again
  /// once the engine is done (a `.terminateLater` modal loop can starve the engine's message pump). A background-thread
  /// deadline exits the process if the teardown stalls (the session is already on disk).
  ///
  /// A log out, restart or shutdown's quit is held meanwhile and answered just before Dew terminates (`PowerOffQuit`):
  /// canceling it would show "“Dew” interrupted logout" until Dew is gone.
  private func shutDownThenTerminate() -> NSApplication.TerminateReply {
    if engineShutDown { QuitMarks.mark("app.terminateNow"); return .terminateNow }
    guard !isTerminating else { return .terminateCancel }
    isTerminating = true
    // The pages hidden as the windows close don't float.
    services?.autoPictureInPicture.stop()
    // Before the windows leave the screen: the deactivation that brings must not register the hot key again, nor a
    // layout change read the layout.
    quickSearchHotKey?.stop()
    commandSystem?.monitor.stopFollowingKeyboardLayout()
    cancelDeferredExternalLinkGate()
    QuitMarks.watchQuit()
    // A first-launch intro playing: from now on it takes no focus, and the windows it slid aside come back (below).
    IntroStage.quitting = true
    // A page brought forward as Chromium closes it doesn't switch the workspace the session saves last
    // (DEW_QUIT_FOCUS_OLD=1: it does, as before).
    if ProcessInfo.processInfo.environment["DEW_QUIT_FOCUS_OLD"] != "1" { appState?.runtime.quitting = true }
    Self.quitLog.notice("quit: flushing session, shutting the engine down")
    // The windows open now come back at the next launch.
    services?.windows.prepareForQuit()
    QuitMarks.mark("quit.windowsSaved")
    // Dew Agent's runs going now come back as interrupted, with Continue (saved before the flush); coding agents' runs:
    // each one's record stamped with the quit, before they're stopped.
    if let services { AppExtras.core?.savingRunningChats(services) }
    AppExtras.core?.savingRunsForQuit()
    appState?.shutdown()
    QuitMarks.mark("quit.sessionFlushed")
    services?.stopFlightRecorder(quitting: true)
    QuitMarks.mark("quit.recorderFlushed")
    let forcedExitMarker = options.e2eOutput?.appendingPathComponent("shutdown-forced")
    Thread.detachNewThread {
      Thread.sleep(forTimeInterval: Self.quitDeadline)
      if let forcedExitMarker { try? "quit watchdog\n".write(to: forcedExitMarker, atomically: true, encoding: .utf8) }
      QuitMarks.mark("quit.watchdogExit")
      _exit(70)
    }
    // An engine shutdown that overruns: macOS's held quit is still answered (no error) before the watchdog exits.
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.quitDeadline - 1) { PowerOffQuit.answerHeld() }
    pendingEngineFactory = nil
    guard let engine = self.liveEngine else {
      engineShutDown = true
      return .terminateNow
    }
    if let output = options.e2eOutput {
      quitKept = QuitKept(marker: output.appendingPathComponent("quit-kept.json"),
                          workspace: appState?.library.currentWorkspace?.id, active: services?.windows.active)
    }
    // Before the watchdog, with time left to quit.
    let quitStarted = CACurrentMediaTime()
    let restoreDeadline = quitStarted + Self.quitDeadline - 2
    let restored = Task { @MainActor in await IntroStage.restoreForQuit(until: restoreDeadline) }
    // Nothing of Dew stays on screen while the engine shuts down: Chromium's teardown can hold the main thread for
    // seconds (a frozen window, a beach ball). Once the intro's slid-aside windows are back (at once without an intro).
    let hiddenMarker = options.e2eOutput?.appendingPathComponent("quit-hidden.json")
    Task { @MainActor in
      await restored.value
      QuitMarks.mark("quit.introRestored")
      Self.leaveScreenForQuit()
      QuitMarks.mark("quit.windowsOffScreen")
      if QuitMarks.isOn {
        // The hide completes after `hide` returns.
        if NSApp.isHidden { QuitMarks.mark("quit.appHidden") } else {
          Self.quitMarksHideObserver = NotificationCenter.default.addObserver(forName: NSApplication.didHideNotification, object: nil,
                                                                              queue: .main) { _ in QuitMarks.mark("quit.appHidden") }
        }
      }
      Self.quitLog.notice("quit: Dew's windows are off the screen")
      guard let hiddenMarker else { return }
      // E2E: what's on screen now, written again once the hide has taken effect (it completes after `hide` returns).
      let write = {
        let visible = NSApp.windows.filter(\.isVisible).count
        let ms = Int((CACurrentMediaTime() - quitStarted) * 1000)
        try? #"{"visibleWindows": \#(visible), "hidden": \#(NSApp.isHidden), "ms": \#(ms)}"#
          .write(to: hiddenMarker, atomically: true, encoding: .utf8)
      }
      write()
      if !NSApp.isHidden {
        Self.quitHideObserver = NotificationCenter.default.addObserver(forName: NSApplication.didHideNotification, object: nil,
                                                                       queue: .main) { _ in write() }
      }
    }
    Task { @MainActor [weak self] in
      QuitMarks.mark("engine.awaitStart")
      await engine.shutdown()
      QuitMarks.mark("engine.awaitDone")
      Self.quitLog.notice("quit: engine shut down")
      await restored.value
      self?.engineShutDown = true
      QuitMarks.mark("app.terminateAgain")
      NSApp.terminate(nil)
    }
    return .terminateCancel
  }

  /// Quitting: every window leaves the screen, ordered out so a Dock click during the quit (which unhides the app) brings
  /// back nothing frozen; it reopens Dew once this process has gone (`applicationShouldHandleReopen`). Then the app
  /// hides, handing the menu bar and the keyboard to the app behind. A full-screen window and Chromium's own windows
  /// (picture in picture, Chromium's hidden ones) only go with the hide: ordering one out would leave its Space empty,
  /// or take a window from under Chromium, which closes its own as the engine shuts down.
  private static func leaveScreenForQuit() {
    for window in NSApp.windows where window.isVisible && !window.styleMask.contains(.fullScreen)
      && !NSStringFromClass(type(of: window)).hasPrefix("NativeWidgetMac") {
      window.orderOut(nil)
    }
    letFloatingWindowsHideWithDew()
    NSApp.hide(nil)
  }

  /// Chromium's Picture in Picture windows stay on screen through ⌘H (`canHide = NO`, set as they're made): at quit they
  /// go with Dew's hide again, as Chromium's other windows do, until the engine closes them.
  static func letFloatingWindowsHideWithDew() {
    for window in NSApp.windows where !window.canHide && NSStringFromClass(type(of: window)).hasPrefix("NativeWidgetMac") {
      window.canHide = true
    }
  }

  /// E2E runs: rewrites `quit-hidden.json` once the quit's hide has taken effect.
  private static var quitHideObserver: (any NSObjectProtocol)?
  /// Quit marks on (`DEW_QUIT_MARKS=1`): `quit.appHidden` once the quit's hide has taken effect.
  private static var quitMarksHideObserver: (any NSObjectProtocol)?
  /// E2E runs: the active window and current workspace as the quit began, compared as the app terminates (the session's
  /// last flush saves the current workspace then) in `quit-kept.json`.
  private struct QuitKept {
    let marker: URL
    let workspace: UUID?
    weak var active: AppState?
  }
  private var quitKept: QuitKept?
  static let quitDeadline: TimeInterval = 10
  /// This launch took down an update's restart mark (`startCommandLineControl`).
  private static var updatingMarkCleared = false
  static let quitLog = Logger(subsystem: "com.dewbrowser.macos", category: "quit")
  private var engineShutDown = false

  /// Asks the person before an agent reads or acts on a site through `dew` (`AgentPermissions`).
  private(set) var agentPermissions: AgentPermissions?
  /// The app's `dew` commands, which the socket and Dew's tools share.
  private(set) var dewCommands: DewCommands?

  /// The `dew` command line tool's socket (`DewControlServer`), while Settings › AI allows it.
  private func startCommandLineControl(services: AppServices) {
    let commands = DewCommands(appDelegate: self)
    dewCommands = commands
    let table = LiveProcessTable()
    let grantsSeal = DewAgentAutoModeSeal(store: Self.sealStore(options: options, name: AgentGrantStore.sealName.token),
                                          purpose: AgentGrantStore.sealName.purpose)
    let store = AgentGrantStore(file: options.resolvedUserDataDirectory.appendingPathComponent(AgentGrantStore.fileName), seal: grantsSeal,
                                isAlive: { $0.isAlive(in: table) })
    AgentGrantStore.current = store
    // Dew Agent's and outside agents' files: Use your files' folders and logs, attached and sent copies, kept per
    // account in its data folder (`options.dataDirectory`, read each time: an account switch moves it).
    AppExtras.commandLineStart?.commandLineStarting(commands, services: services,
                                                    dataDirectory: { [weak self] in self?.options.dataDirectory },
                                                    dataRoot: options.resolvedUserDataDirectory)
    // Every Dew asks, whatever its bundle id. Only a test run set up to let agents in doesn't (`letsAgentsInUnasked`:
    // the suites' `dew` runs, a dev copy), unless `--agent-permissions=ask`.
    let permissions = AgentPermissions(store: store,
                                       asks: !options.letsAgentsInUnasked || options.passthroughSwitches["agent-permissions"] == "ask")
    permissions.gateDefaults = services.machineDefaults
    // What an outside agent's input runs through the command bar, a shortcut or a menu: held as `dew run` is.
    DewCommands.installAgentCommandGate { [weak self] in self?.services?.preferences.agentsFullAccess == true }
    // Only the real app bounces the Dock or posts a notification: a dev copy or test run's would reach someone at work.
    permissions.drawsAttention = !options.isDevOrTestLaunch
    // The box, in the window in front: the agent's page may be behind another or in another workspace.
    let showBox = { [weak self] (question: AgentAsk) in
      if let modal = ModalPresenter.Modal.agent(question) { self?.appState?.activeApp.modals.present(modal) }
    }
    let hideBox = { [weak self] (question: AgentAsk) in
      guard let modal = ModalPresenter.Modal.agent(question) else { return }
      for window in self?.appState?.allWindows ?? [] { window.modals.remove(id: modal.id) }
    }
    permissions.threadIsKept = { [weak self] id in
      self?.appState?.library.agentThread(id).map { $0.archivedAt == nil } ?? false
    }
    permissions.present = { [weak self, weak permissions] question in
      // An outside agent's ask in its session's chat in Agents, as its other asks are; never the box
      // (`threadIsKept` was checked as it opened).
      if question.threadID != nil {
        if let app = self?.appState, let permissions {
          AppExtras.commandLineStart?.openThreadAsk(question, permissions: permissions, app: app)
        }
        return
      }
      // Dew Agent's: in its chat while that's on screen, else the box (`AppExtras.commandLineStart`'s `placeAsk`).
      if let app = self?.appState, let permissions,
         AppExtras.commandLineStart?.placeAsk(question, permissions: permissions, app: app,
                                              showBox: { showBox(question) }, hideBox: { hideBox(question) }) == true {
        return
      }
      showBox(question)
    }
    permissions.withdraw = { [weak self] question in
      if let app = self?.appState { AppExtras.commandLineStart?.threadAskClosed(question, app: app) }
      hideBox(question)
      if let app = self?.appState { AppExtras.commandLineStart?.askClosed(question, app: app) }
    }
    permissions.turnOn = { [weak self] in self?.appState?.setBoolPreference(.allowCommandLineControl, true) }
    agentPermissions = permissions
    let server = DewControlServer(profile: options.resolvedUserDataDirectory,
                                  isEnabled: { [weak services] in services?.preferences.allowCommandLineControl ?? false },
                                  // Off, a Dew that asks keeps listening, only to ask (`AgentSwitchGate`).
                                  listensWhenOff: { [weak permissions] in permissions?.asks == true },
                                  handle: { request, caller, stream, notice in
                                    await commands.handle(request, caller: caller, stream: stream, notice: notice)
                                  })
    server.onStop = {
      commands.stopWatchingPages()
      AppExtras.commandLineStart?.commandLineStopped()
    }
    services.commandLine = server
    server.update()
    // The update's restart is over: this is the new Dew (`DewWire.markUpdating`). Once per launch: an account switch
    // later in this process must not take down a Restart's mark.
    if !Self.updatingMarkCleared {
      Self.updatingMarkCleared = true
      DewWire.clearUpdating(profile: options.resolvedUserDataDirectory)
    }
    DewCommands.saveCatalog(in: options.resolvedUserDataDirectory)
    // Connect's and the agents' skill: which Dew this is, its skill file saved, and its plain copies kept current.
    DewCommands.profile = (options.resolvedUserDataDirectory, isOwn: options.userDataDirectory == nil)
    DewConnectModel.thisDew = { DewCommands.thisDew() }
    DewCommands.saveSkill(devOrTest: options.isDevOrTestLaunch)
  }

  func applicationWillTerminate(_ notification: Notification) {
    QuitMarks.mark("app.willTerminate")
    // However the quit came (here without `applicationShouldTerminate`'s window save too): the engine closing the pages
    // that wait for the tour isn't them going.
    services?.extensionPagesAfterTour?.stopSaving()
    quickSearchHotKey?.stop()
    // A password or card number Dew copied leaves with Dew, unless something was copied since.
    SecretClipboardClear.shared.clearIfUnchanged()
    Analytics.client?.suspend()
    Self.quitLog.notice("quit: will terminate")
    PowerOffQuit.answerHeld()
    services?.commandLine?.stop()
    QuitMarks.mark("quit.commandLineStopped")
    // A quit that came here without `applicationShouldTerminate` is still a quit, not a crash: agents' runs saved and
    // stopped, a Connect T3 Code still waiting revoked, Send to Agent's crops deleted.
    AppExtras.core?.savingRunsForQuit()
    AppExtras.core?.terminating(services)
    services?.runtime.comebacks.pictures.cleanUpSpillFolder()
    QuitMarks.mark("quit.cropsDeleted")
    services?.hints?.stop(quitting: true)
    // Dev servers Dew started stop with it, unless Settings keeps them.
    services?.localProjects?.servers.quit()
    QuitMarks.mark("quit.devServersStopped")
    // Done already when the quit came through `shutDownThenTerminate`; not when something terminates Dew directly.
    if let services { AppExtras.core?.savingRunningChats(services) }
    appState?.shutdown()
    QuitMarks.mark("quit.sessionFlushedAgain")
    defer { QuitMarks.mark("app.willTerminateEnd") }
    if let kept = quitKept, let windows = services?.windows {
      let workspaceKept = appState?.library.currentWorkspace?.id == kept.workspace
      let activeKept = windows.active === kept.active
      try? #"{"workspaceKept": \#(workspaceKept), "activeKept": \#(activeKept), "keyChanges": \#(windows.keyChangesWhileQuitting), "windows": \#(windows.open.count)}"#
        .write(to: kept.marker, atomically: true, encoding: .utf8)
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    QuitMarks.mark("app.lastWindowClosed")
    if !isTerminating, !isSwitchingAccountData, let gate = externalLinkGate {
      gate.resumeNow(behindOtherApps: ExternalLinkMainPaneGate.closedBackToOtherApp)
      if services?.windows.open.contains(where: { !$0.isClosed && services?.windows.controller(of: $0)?.window?.isVisible == true }) == true {
        return false
      }
    }
    return !isSwitchingAccountData
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    // Asked to open while quitting: macOS's own "Quit & Reopen" (as a privacy switch goes on) quits the app and opens it
    // right away, while the engine is still shutting down (a few seconds), and a click on the Dock icon does the same.
    // That open reached this process, which then went, and nothing opened again. Now the app opens once it has gone.
    if isTerminating {
      if !reopensAfterQuit {
        reopensAfterQuit = true
        Self.quitLog.notice("quit: asked to open again while quitting; reopening once quit")
        CommandEnvironment.reopenAfterThisProcessExits()
      }
      return false
    }
    // Which windows count as open is Dew's call (`BrowserWindows.hasWindowOnScreen`), not `hasVisibleWindows`'s.
    services?.windows.reopen()
    return true
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    AppActivation.startedInBackground = false
    Analytics.client?.becameActive()
  }

  // MARK: Default browser / external URLs

  func application(_ application: NSApplication, open urls: [URL]) {
    for url in urls { open(url) }
  }

  @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
    guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: string) else { return }
    open(url)
  }

  /// ⌥⌘N from another app: Lazy Search floating over it (`QuickSearchPanel`). `personAsked`: the hot key's press (the
  /// command's run takes the keyboard only as `PanelKeyboard` says).
  func showQuickSearch(personAsked: Bool = false) {
    // Run from the command bar inside Dew too ("Search from anywhere").
    guard let app = appState, !app.requiresSignIn, let commands = commandSystem else { return }
    // (Its system-wide key never passes the command runner: Tips hear of it here.)
    app.actions.hints.signal(.searchedFromAnyApp)
    quickSearch.show(app: app, system: commands, personAsked: personAsked)
  }

  /// External link (Dew as default browser): `AppEffects.openLinkFromOtherApp`.
  func open(_ url: URL) {
    LaunchMarks.mark("link.received")  // the release preflight's cold link (launch 4) checks the app got it
    // A link from another app (an Apple Event, never through `sendEvent:`): the message pump keeps its 33 ms bound.
    NotificationCenter.default.post(name: ExitKeyKeeper.windowChosen, object: nil)  // a link from another app chose a window
    if let gate = restoredTabGate {
      gate.resumeNow(fromInput: true)
    }
    guard let app = appState, !isSwitchingAccountData else {
      let scheme = url.scheme?.lowercased()
      if services == nil, (scheme == "http" || scheme == "https"), let early = precreatedWindow {
        MaxGlassWallpaper.clearFirstShowDeferral(for: early)
        early.orderOut(nil)
        early.close()
        precreatedWindow = nil
      }
      pendingURLs.append(url)
      return
    }
    // Opened in a mini-window, that took the keyboard from the window standing in for macOS's activation for it; else
    // the main window comes forward now (`ActivationStandIn`). A link kept for later (above) ends it when it's opened.
    defer { ActivationStandIn.linkHandled() }
    if handleDewURL(url) { return }
    if app.handleReportLink(url) { return }
    // Another app's `dew://` address that isn't one Dew answers (`DewOwnLink.fromOtherApps`): Dew comes forward and opens
    // nothing. Dew's own pages open only from inside Dew.
    if url.scheme?.lowercased() == BrowserTab.internalScheme {
      AppActivation.activate()
      return
    }
    if app.requiresSignIn { return holdUntilSignedIn(url, app: app) }
    app.effects.openLinkFromOtherApp(url)
  }

  /// A link while the sign-in card is up: no page is made or loaded for it (in the data open now, which may not be the
  /// account's that signs in), and the card's window comes forward. It goes once the card has (Skip, in this data; a
  /// sign-in placed here; or one that opens the account's own data, which `openAccountData` hands it to) and any setup
  /// after it has ended (`openHeldSignInLinkOnceSignedIn`).
  private func holdUntilSignedIn(_ url: URL, app: AppState) {
    heldSignInLink = url
    // The card's first-launch intro brings it forward and settles the keyboard itself (`SignInIntro`, which takes the
    // focus only as `IntroStage.mayActivate` allows): nothing is brought forward under it.
    if signInIntro == nil {
      app.services.windows?.showActiveWindow()
      AppActivation.activate()
    }
    openHeldSignInLinkOnceSignedIn()
  }

  /// The held link once the open data's card has gone and setup isn't on screen; until then, watches both. Straight from
  /// the card to the browser, it opens the usual way (`openLinkFromOtherApp`: its mini-window, or the main window by
  /// Settings › Pages & Links). After setup's pages, it's one more page where links go, added quietly
  /// (`addLinkFromOtherAppQuietly`), so nothing comes over setup's end or the tour after it.
  func openHeldSignInLinkOnceSignedIn() {
    heldSignInLinkWatch &+= 1
    let watch = heldSignInLinkWatch
    guard let url = heldSignInLink, !isTerminating, !isSwitchingAccountData, let app = appState else { return }
    if !app.requiresSignIn, app.onboarding != nil {
      heldSignInLinkWaitedForSetup = true
    } else if !app.requiresSignIn {
      let quietly = heldSignInLinkWaitedForSetup
      heldSignInLink = nil
      heldSignInLinkWaitedForSetup = false
      if quietly { app.effects.addLinkFromOtherAppQuietly(url) } else { app.effects.openLinkFromOtherApp(url) }
      return
    }
    withObservationTracking {
      _ = app.requiresSignIn
      _ = app.onboarding
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.heldSignInLinkWatch == watch else { return }
        self.openHeldSignInLinkOnceSignedIn()
      }
    }
  }

  // MARK: Menu actions (first-responder chain fallbacks)

  @objc func newPage(_ sender: Any?) { appState?.actions.newPage() }
  @objc func newWorkspace(_ sender: Any?) { appState?.actions.createWorkspace(title: "", icon: "", editTitle: true) }
  @objc func closePage(_ sender: Any?) {
    guard let app = appState, let tab = app.focusedTab else { return }
    // A page with unsaved changes asks first ("Leave site?").
    app.actions.askBeforeLeaving(app.actions.pagesClosing(with: tab), .close) { [weak app] in app?.actions.removeTab(tab) }
  }
  @objc func reloadPage(_ sender: Any?) {
    guard let app = appState, let tab = app.focusedTab else { return }
    app.runtime.reload(tab)
  }
  @objc func toggleSidebar(_ sender: Any?) {
    guard let app = appState else { return }
    if !app.toggleSidebarFocusIfNeeded() { withAppAnimation(.fastSnap) { app.layout.toggleLeftPanel(focusMode: app.focus.focusMode) } }
  }
  @objc func toggleSplitScreen(_ sender: Any?) {
    appState?.toggleSplitScreen()
  }
  @objc func findInPage(_ sender: Any?) {
    guard let (find, _) = findTarget() else { return }
    if find.findQuery.isEmpty, let s = NSPasteboard(name: .find).string(forType: .string) { find.findQuery = s }
    FindBar.setShown(true, for: find)
    find.findFocusRequests += 1
  }
  @objc func findNext(_ sender: Any?) { find(forward: true) }
  @objc func findPrevious(_ sender: Any?) { find(forward: false) }
  private func find(forward: Bool) {
    guard let (find, browser) = findTarget(), !find.findQuery.isEmpty else { return }
    // Its bar closed (a pane's page, a mini-window's or a Peek's): the bar's search as it opens is Find Next's match (the
    // first, the search ended with the bar), and Find Previous's is one back from it. A step now would be replaced by
    // that search.
    if !find.isFinding {
      find.findOpensBackward = !forward
      FindBar.setShown(true, for: find)
      return
    }
    find.findOpensBackward = false
    browser?.find(find.findQuery, forward: forward, matchCase: false, findNext: true)
  }
  /// Edit › Find's items act on a Peek over the key window's page, else the key mini-window's page, else the focused
  /// pane's (`focusedTab`). Not `activeTabID`: while a find bar's field has the typing focus `focusedArea` is `.app`, the
  /// main page, even in the side page's bar. ⌘G and ⇧⌘G are only the menu's keys.
  private func findTarget() -> (any FindInPageState, (any BrowserHandle)?)? {
    guard let app = appState else { return nil }
    if let peek = app.shownPeek, let find = app.runtime.peekFind(for: peek) { return (find, peek) }
    guard let tab = app.miniWindowTabID.flatMap(app.findTab) ?? app.focusedTab else { return nil }
    return (tab.liveState, app.runtime.browser(for: tab))
  }
  @objc func toggleFullScreenWindow(_ sender: Any?) { appState?.window?.toggleFullScreen(nil) }
  @objc func showDownloads(_ sender: Any?) {
    guard let app = appState else { return }
    app.rightPanel.sideViewType = .downloadManager
    app.rightPanel.showing = true
  }
  @objc func importFromBrowser(_ sender: Any?) { importer?.presentImport() }
  @objc func showExtensions(_ sender: Any?) {
    guard let app = appState else { return }
    app.rightPanel.sideViewType = .extensions
    app.rightPanel.showing = true
  }
}

/// The window whose right panel shows an extension's side panel.
@MainActor
/// A window's state, held weakly: the one an extension's side panel or a top bar hold is in.
private final class SidePanelWindowBox {
  weak var value: AppState?
}

#if DEW_MAX_GLASS_LAB
extension AppDelegate {
  /// The max glass lab: ⌃⌥⌘G cycles the frame's backdrop (wallpaper, live, plain) while Dew runs, to
  /// compare them by eye; a toast names the one now showing and what it measured. ⌃⌥⌘C cycles the glass's color
  /// constants (c3 → c2 → c1 → old, `MaxGlassColorSet`) the same way, with a toast naming the set.
  func installMaxGlassBackdropKey() {
    _ = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      nonisolated(unsafe) let e = event
      let handled = MainActor.assumeIsolated { () -> Bool in
        guard e.modifierFlags.intersection([.control, .option, .command, .shift]) == [.control, .option, .command]
        else { return false }
        let letter = e.charactersIgnoringModifiers?.lowercased()
        if letter == "c" {
          if e.isARepeat { return true }
          // Named for what the active window really shows (c3 draws as c2 where it doesn't show the desktop picture).
          let window = self?.appState?.activeApp.window?.windowNumber
          MaxGlassColorSet.next(window: window)
          let toast = Toast(title: MaxGlassColorSet.title(window: window), text: MaxGlassColorSet.code,
                            icon: "paintpalette", keys: ["control", "option", "command", "c"], keysLabel: "Next")
          _ = self?.appState?.activeApp.toasts.post(toast)
          return true
        }
        guard letter == "g" else { return false }
        if e.isARepeat { return true }
        MaxGlassBackdrop.shared.next()
        // What the active window really shows now: its proof line, written as it redrew for the switch.
        // No line yet (no window, or it hasn't drawn): the backdrop asked for.
        let shown = self?.appState?.activeApp.window.flatMap { MaxGlassWallpaperView.shown[$0.windowNumber] }
        let shows = shown?.shows ?? MaxGlassBackdrop.shared.backdrop.rawValue
        let (title, detail) = MaxGlassToast.text(shows: shows, asked: MaxGlassBackdrop.shared.backdrop, brief: shown?.brief ?? "")
        _ = self?.appState?.activeApp.toasts.post(Toast(title: title, text: detail, icon: "square.on.square",
                                                        keys: ["control", "option", "command", "g"], keysLabel: "Next"))
        return true
      }
      return handled ? nil : event
    }
  }
}
#endif
