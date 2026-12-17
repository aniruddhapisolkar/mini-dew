import AppKit
import DewCore
import DewEngine

// Boot sequence (owned by the host). The parts plug in via:
//   Engine  → EngineWiring.makeEngine / EngineHarness.run   (Sources/DewApp/Engine)
//   UI      → AppDelegate                                   (Sources/DewApp/*)
//   E2E     → E2EHooks.install                              (Sources/DewApp/Testing)

@objc(DewApplication)
final class DewApplication: DewEngineApplication {
  /// Called after a key-up was dispatched (a missed one still releases the keyboard pipeline's hold state; see
  /// `KeyboardMonitor.keyUpDispatched`).
  @MainActor var keyUpDispatched: ((NSEvent) -> Void)?
  /// Returns true for a key event that must not be dispatched: Chromium re-dispatching a key the page already got
  /// (`KeyboardMonitor.dropsChromiumRedispatch`).
  @MainActor var dropsKeyEvent: ((NSEvent) -> Bool)?

  /// AppKit can consume a key equivalent during a full-screen transition before it reaches a window.
  /// Give missed quit key-downs the same pipeline path before that happens.
  @MainActor var quitKeyDownFallback: ((NSEvent) -> Bool)?

  /// Called around a key-down's dispatch: a menu key equivalent that opens the command bar focuses its field before the
  /// next key is read (`KeyboardMonitor.keyDownDispatched`).
  @MainActor var keyDownWillDispatch: ((NSEvent) -> Void)?
  @MainActor var keyDownDispatched: ((NSEvent) -> Void)?

  /// Sees every event but the quit key before it's dispatched; true: it goes no further (the sign-in card's intro
  /// skipping on a click or a key, `SignInIntro`).
  @MainActor var interceptsEvent: ((NSEvent) -> Bool)?

  private static let pictureInput: [NSEvent.EventType: PageComebacks.Input] = [
    .scrollWheel: .scroll, .keyDown: .key, .keyUp: .key, .leftMouseDown: .pointer, .leftMouseUp: .pointer,
    .leftMouseDragged: .pointer, .rightMouseDown: .pointer, .rightMouseUp: .pointer, .otherMouseDown: .pointer,
    .otherMouseUp: .pointer,
  ]

  private static let pointerInput: Set<NSEvent.EventType> = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown]
  private static let pressInput: Set<NSEvent.EventType> = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
  private static let mouseDownInput: Set<NSEvent.EventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

  /// Input that's someone's: the person's, or an agent's that a `dew` command sent (`AgentInput`).
  private static let personOrAgentInput: Set<NSEvent.EventType> = [
    .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown,
    .otherMouseUp, .otherMouseDragged, .mouseMoved, .scrollWheel, .keyDown, .keyUp, .flagsChanged,
  ]

  /// The event `sendEvent` is dispatching now (nil between events): what a hit test made for it may go by, as
  /// `ScrollHitMemory` does. `NSApp.currentEvent` stays the last event after it's dispatched, so code run between events
  /// (a `dew` command asking what's at a point) would read a scroll that has ended. Main thread only.
  nonisolated(unsafe) static private(set) var eventInDispatch: NSEvent?

  // Pointer action: new-workspace-click-outside
  override func sendEvent(_ event: NSEvent) {
    let outer = Self.eventInDispatch
    Self.eventInDispatch = event
    defer { Self.eventInDispatch = outer }
    let eventType = event.type
    // Fast path for 120 Hz mouseMoved: skip pump-activity pinning and non-applicable key/press/picture checks.
    if eventType == .mouseMoved {
      MainActor.assumeIsolated {
        AgentInput.handling(byAgent: AgentInput.inCommand || WindowInput.isAgents(event)) {
          if interceptsEvent?(event) == true { return }
          if NewWorkspaceClickCancel.drops(event) { return }
          (event.window as? MainWindow)?.endMotionCursorHold()
          if ShellPerfCounters.enabled { ShellPerfCounters.events[eventType.rawValue, default: 0] += 1 }
          super.sendEvent(event)
        }
      }
      return
    }
    // The message pump's bound (DewPumpBound.h): the paths below that return before `super.sendEvent` count too.
    Self.notePumpActivity(for: event)
    guard Self.personOrAgentInput.contains(eventType) else { return dispatchEvent(event) }
    // Whose it is decides what it may press (`AgentInput`): an agent's when a command is sending it now, or sent or
    // posted it earlier (`WindowInput.isAgents`: a key Chromium hands back); the person's otherwise, even while a command
    // runs or waits for them.
    MainActor.assumeIsolated {
      AgentInput.handling(byAgent: AgentInput.inCommand || WindowInput.isAgents(event)) { dispatchEvent(event) }
    }
  }

  private func dispatchEvent(_ event: NSEvent) {
    let eventType = event.type
    // Typed while the window standing in for an activation has the keyboard: for the window that takes it (an agent's
    // key or modifier: for the window it was sent).
    if eventType == .keyDown || eventType == .keyUp || eventType == .flagsChanged,
       MainActor.assumeIsolated({ ActivationStandIn.holds(event) }) { return }
    if eventType == .keyDown || eventType == .keyUp, MainActor.assumeIsolated({ dropsKeyEvent?(event) }) == true { return }
    if eventType == .keyDown, event.modifierFlags.contains(.command),
       event.commandKeyCharacter == "q",
       MainActor.assumeIsolated({ quitKeyDownFallback?(event) }) == true { return }
    if MainActor.assumeIsolated({ interceptsEvent?(event) }) == true { return }
    // The click that canceled a new workspace from outside its settings does nothing else.
    if MainActor.assumeIsolated({ NewWorkspaceClickCancel.drops(event) }) { return }
    // The person scrolling, typing, clicking or dragging: no page picture until a second after (`PageComebacks`).
    if let input = Self.pictureInput[eventType] {
      MainActor.assumeIsolated {
        PageComebacks.noteInput(input, at: event.timestamp, window: event.window, location: event.locationInWindow)
      }
    }
    if eventType == .keyDown { MainActor.assumeIsolated { keyDownWillDispatch?(event) } }
    MainActor.assumeIsolated {
      // The person moving the pointer or clicking: a shell motion's cursor-rect hold ends, so its shape is right at once.
      if Self.pointerInput.contains(eventType) { (event.window as? MainWindow)?.endMotionCursorHold() }
      // A key press or a click can move the keyboard focus (Tab, ⌘L, a field): the root view's motion cache of who takes
      // it is asked again.
      if Self.pressInput.contains(eventType) {
        (event.window as? MainWindow)?.noteFocusInput()
      }
      // A click or a window drag meets the drag regions of what's on screen now (`MainWindow.releaseDragRegionHold`).
      if Self.mouseDownInput.contains(eventType) {
        (event.window as? MainWindow)?.releaseDragRegionHold()
      }
      if ShellPerfCounters.enabled {
        ShellPerfCounters.events[eventType.rawValue, default: 0] += 1
        if eventType == .cursorUpdate {
          let owner = event.trackingArea?.owner.map { String(describing: type(of: $0)) } ?? "cursor rect"
          ShellPerfCounters.cursorUpdateOwners[owner, default: 0] += 1
        }
      }
    }
    // An agent's press while Dew is behind another app: the window stays where it is (`AgentClickNoRaise`).
    let agentPress = MainActor.assumeIsolated {
      event.window.flatMap { window -> NSWindow? in
        Self.pressInput.contains(event.type) && AgentInput.keepsWindowBehind(appIsActive: NSApp.isActive) ? window : nil
      }
    }
    if let window = agentPress { MainActor.assumeIsolated { AgentClickNoRaise.willPress(event, in: window) } }
    super.sendEvent(event)
    if agentPress != nil { MainActor.assumeIsolated { AgentClickNoRaise.pressHandled() } }
    if eventType == .keyDown { MainActor.assumeIsolated { keyDownDispatched?(event) } }
    if eventType == .keyUp { MainActor.assumeIsolated { keyUpDispatched?(event) } }
  }
}

// A `dew` link made before the command moved to Contents/Helpers reaches this executable (on a case-insensitive disk
// Contents/MacOS/dew is Contents/MacOS/Dew). It never starts Dew: it fixes the link where it can, says so, and fails.
if DewInstaller.startedAsOldTool(arguments: CommandLine.arguments) {
  // Bundle.main is the link's folder here: the app is three folders up from the executable the link resolves to.
  let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
  let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
  FileHandle.standardError.write(Data(DewInstaller.answerOldTool(app: app, path: path).utf8))
  exit(EX_CONFIG)
}
// The permission trial's copy reopened bare (macOS's own "Quit & Reopen"): again, with its trial arguments.
TrialRelaunch.reopenWithTrialArgumentsIfNeeded()
var launchOptions = LaunchOptions.parse(CommandLine.arguments).applyingBundleIdentity()
// Test-run switches someone's own Dew doesn't read (another server, the mock keychain…), as `EngineWiring` logs the
// Chromium switches a Release build ignores.
if !launchOptions.ignoredTestRunSwitches.isEmpty {
  NSLog("Dew: ignored outside a test run: --%@", launchOptions.ignoredTestRunSwitches.joined(separator: " --"))
}
// Opened from the disk image or App Translocation (`InstallerHandoff`): the copy in Applications opens instead, or Dew asks
// or offers to move there, before anything below reads the engine's files or touches the data folder.
MainActor.assumeIsolated { InstallerHandoff.checkBeforeStart(&launchOptions) }
// Overlap cold disk page-in of the Chromium Embedded Framework and helper binaries with AppKit startup using pure-C
// `dispatch_async_f` F_RDADVISE read-ahead (zero Swift/ARC allocations across PartitionAlloc's zone swap).
if !launchOptions.mockEngine, ProcessInfo.processInfo.environment["DEW_NO_CEF_PREFAULT"] != "1" {
  let frameworks = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks")
  if !LaunchPrefetch.isPartitionAllocActive {
    prefaultFileAsync(frameworks
      .appendingPathComponent("Chromium Embedded Framework.framework/Chromium Embedded Framework").path)
  }
  prefaultFileAsync(frameworks
    .appendingPathComponent("Dew Helper (Renderer).app/Contents/MacOS/Dew Helper (Renderer)").path)
  prefaultFileAsync(frameworks
    .appendingPathComponent("Dew Helper (GPU).app/Contents/MacOS/Dew Helper (GPU)").path)
}
let app = DewApplication.shared

MainActor.assumeIsolated {
#if DEW_E2E
  Harness.load()  // the test harness, before anything else asks it (Harness/HarnessHooks.swift)
  Harness.hooks?.installBackground()  // background test runs: keep every window on the test desktop (before any window exists)
#endif
  // Which panels may take the Mac's keyboard (`PanelKeyboard`): an agent's input isn't the person's, and a background
  // test run counts as Dew in front (its posted input is the test's "person"; the rule's own tests put Dew behind).
  PanelKeyboard.isAgentsEvent = { WindowInput.isAgents($0) }
  if TestLaunch.isBackground { PanelKeyboard.frontOverride = true }
  _ = PanelKeyboard.FrontApp.shared
  // Before any window: Dew's own text fields take the keyboard with a content type, so macOS's AutoFill never flashes
  // its empty card over them (`NativeFieldAutoFill`).
  NativeFieldAutoFill.install()
  LaunchMarks.mark("main.start")
  let profile = launchOptions.resolvedUserDataDirectory
  try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
  // One Dew per profile (`ProfileLock`), before anything else touches it (already held when the installer's question
  // took it, `InstallerHandoff`). A second copy (`open -n`, another copy of the
  // app) starts nothing: no engine, no clean-up, no logs, no run record. It shows the copy that owns the profile and
  // quits (links and files reach a running Dew through Apple Events, never a second process). A lock that can't be
  // taken at all isn't another copy: the app runs without it.
  // Only a copy that owns the profile reads its database beside the engine start (`LaunchPrefetch.starter`): without the
  // lock, Chromium's own check at CefInitialize is the only thing that stops a second copy, and it must not have run the
  // database's migrations by then (as before the early start).
  let ownsProfile: Bool
  switch ProfileLock.holdForLifetime(in: profile) {
  case .owned: ownsProfile = true
  case .heldElsewhere(let pid): SecondCopy.showOwnerAndQuit(ownerPID: pid)
  case .unavailable(let code):
    NSLog("Dew: the profile lock couldn't be taken (errno %d: %s); running without it", code, strerror(code))
    ownsProfile = false
  }
  if launchOptions.resetState, launchOptions.userDataDirectory != nil {
    // Everything but the lock this copy holds.
    for item in (try? FileManager.default.contentsOfDirectory(at: profile, includingPropertiesForKeys: nil)) ?? []
    where item.lastPathComponent != ProfileLock.fileName {
      try? FileManager.default.removeItem(at: item)
    }
  }
  // Data a newer Dew's engine upgraded (`EngineDataMarker`): an older build says so and quits before it touches anything
  // in the folder (its run record, the accounts' folders, the engine).
  // Data a newer Dew moved to a newer format of its own (`DataFormat`) is checked in the same step, and one alert says so.
  NewerEngineGuard.checkBeforeStart(launchOptions)
  // This build's data format goes into `Accounts/DataFormat.json` before anything below migrates the data (the names,
  // the accounts' folders, the database), so an older Dew opened after it never runs on what it can't read.
  NewerEngineGuard.raiseDataFormat(launchOptions)
  // In someone's own Dew the check loads the CEF framework (to read its version), so its time shows apart from the lock's.
  LaunchMarks.mark("main.engineGuardChecked")
  // The AI switches' settings under their keys from before sync format 2 take their keys now, before anything below
  // reads them, once NewerEngineGuard let this build run.
  EarlierNames.migrate(dataRoot: profile, machineDefaults: AppDelegate.profileDefaults(launchOptions))
  // Recorded right before the engine starts inside `makeEngine` so a crash while it starts is this run's too,
  // without blocking the early splash window before AppKit connects to WindowServer.
  LaunchMarks.mark("main.lockTaken")
  // Whose data this launch opens (each account has its own): before the engine, whose
  // profile is in that folder.
  var accountData: AccountData?
  if !launchOptions.engineHarness {
    do { accountData = try AccountDataWiring.open(options: &launchOptions) } catch { AccountDataWiring.failed(error) }
  }
  LaunchMarks.mark("main.accountDataOpened")
  // Warm SQLite DB and Chromium profile Preferences into the OS page cache off-main via pure-C F_RDADVISE
  // while AppKit boots and CEF initializes (safe across PartitionAlloc's zone swap).
  if ownsProfile, !launchOptions.engineHarness, !launchOptions.mockEngine,
     ProcessInfo.processInfo.environment["DEW_NO_CEF_PREFAULT"] != "1" {
    prefaultFileAsync(AppServices.databaseURL(in: launchOptions.dataDirectory).path)
    let profileDirName = EngineWiring.accountProfile(launchOptions) ?? "Default"
    prefaultFileAsync(EngineWiring.engineRoot(launchOptions)
      .appendingPathComponent(profileDirName)
      .appendingPathComponent("Preferences").path)
  }
  // When the main executable links CEF directly (-needed_framework), PartitionAlloc is already the default malloc zone
  // before main() runs, so LaunchPrefetch can overlap DB open + library read + default browser lookup + AV1 probe +
  // MaxGlass desktop prefetch with CefInitialize instead of waiting until afterFrameworkLoad. When NewerEngineGuard
  // applies (production builds), validate/write Engine.json right here first so Dew.sqlite is never migrated before
  // Engine.json is secured, while still getting full early LaunchPrefetch in shipped builds.
  var preparedCookieKey: CookieKeyChoice.Decision?
  var alreadyMarkedEngine = false
  let onboardingState = OnboardingStateStore(userDataDirectory: launchOptions.dataDirectory).load()
  LaunchPrefetch.seedOnboardingState(onboardingState, for: launchOptions.dataDirectory)
  let onboardingCompleted = onboardingState.completed
  let skipDefaultBrowserPrefetch = AppDelegate.isAutomatedRun || DevLaunch.skipsOnboarding() || onboardingCompleted
  if ownsProfile, !launchOptions.engineHarness, !launchOptions.mockEngine, LaunchPrefetch.isPartitionAllocActive {
    if NewerEngineGuard.applies(launchOptions) {
      preparedCookieKey = EngineWiring.prepareCookieKeyAndMark(launchOptions)
      alreadyMarkedEngine = true
    }
    LaunchPrefetch.start(dataDirectory: launchOptions.dataDirectory, skipDefaultBrowser: skipDefaultBrowserPrefetch)
  }
  // A launch the intro will play in (as `SignInIntro.start` decides it): its glass starts compiling now, while the engine
  // loads (`GlassIntro.compileEarly`).
  let arguments = CommandLine.arguments
  let earlyMachineDefaults = AppDelegate.profileDefaults(launchOptions)
  if !launchOptions.engineHarness, !FirstLaunchIntro.isAutomated(arguments: arguments),
     !FirstLaunchIntro.isHeldBack(devOrTest: launchOptions.isDevOrTestLaunch, background: AppActivation.suppressedAtLaunch,
                                  arguments: arguments),
     FirstLaunchIntroStore(defaults: earlyMachineDefaults).isFirstLaunch(setupCompleted: onboardingCompleted),
     !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
    GlassIntro.compileEarly(.signIn)
  }
  // Decide whether to show the early splash window without touching `NSScreen.screens` (DisplayServices IPC) before
  // `app.run()`: `AppDelegate.applicationDidFinishLaunching` resolves the screen frame only after `kAEGetURL` has run,
  // so cold external-link launches skip both `NSScreen.screens` and main-window creation.
  var earlyWindowSavedFrame: NSRect??
  let hasLaunchExternalHTTPURL = launchOptions.launchURLs.contains { url in
    let scheme = url.scheme?.lowercased()
    return scheme == "http" || scheme == "https"
  }
  if ownsProfile, !launchOptions.engineHarness, !launchOptions.mockEngine, !AppActivation.suppressedAtLaunch,
     !hasLaunchExternalHTTPURL,
     !TestLaunch.isAutomated(), !MainWindowController.launchFrameOld, !LaunchAfterShow.sameTurn,
     !arguments.contains("--intro"), !arguments.contains("--sign-in"), !arguments.contains("--onboarding"),
     !SignInIntroCapture.isRequested(in: arguments) {
    let earlyAccountDefaults = accountData.map(AccountDataWiring.accountDefaults) ?? earlyMachineDefaults
    let wantsFullScreen = earlyAccountDefaults.bool(forKey: MainWindowController.fullScreenKey)
    let hasSignedInProfile = earlyMachineDefaults.data(forKey: DewAccount.profileDefaultsKey) != nil
    if !wantsFullScreen, DevLaunch.skipsOnboarding() || (onboardingCompleted && hasSignedInProfile) {
      let saved = earlyAccountDefaults.string(forKey: MainWindowController.frameKey).map(NSRectFromString)
      earlyWindowSavedFrame = .some(saved)
    }
  }
  // While the engine starts (CefInitialize, on this thread): the database's open, the library's rows, the fonts and the
  // default browser's lookup, on another thread (`LaunchPrefetch`; not with DEW_LAUNCH_SERIAL=1). Started once the
  // engine's framework is loaded, never before: its load switches the process's malloc zone, and SQLite work running
  // across that switch can spin forever (LaunchPrefetch's notes).
  let makeEngine: @MainActor (@escaping @MainActor () -> Void) -> any BrowserEngine = { [launchOptions, ownsProfile, preparedCookieKey, alreadyMarkedEngine, skipDefaultBrowserPrefetch] onFatalFailure in
    if !launchOptions.engineHarness {
      AppDelegate.recordRun(options: launchOptions)
      LaunchMarks.mark("main.runRecorded")
    }
    LaunchMarks.mark("engine.makeStart")
    let engine = EngineWiring.makeEngine(launchOptions,
                                         preparedCookieKey: preparedCookieKey,
                                         alreadyMarked: alreadyMarkedEngine,
                                         afterFrameworkLoad: LaunchPrefetch.starter(for: launchOptions, ownsProfile: ownsProfile,
                                                                                    skipDefaultBrowser: skipDefaultBrowserPrefetch),
                                         onFatalFailure: onFatalFailure)
    LaunchMarks.mark("engine.made")
    return launchOptions.engineHarness ? engine : EngineWiring.withWebKit(engine, options: launchOptions)
  }
  if launchOptions.engineHarness {
    let engine = makeEngine({})
#if DEW_E2E
    Harness.hooks?.runEngineHarness(engine: engine, options: launchOptions)
#endif
  } else if let earlyWindowSavedFrame {
    // Normal GUI main-window launch: enter `app.run()` immediately BEFORE `dlopen(CEF)` / `CefInitialize()`, so
    // AppKit connects to WindowServer, receives any `kAEGetURL` Apple event first, and paints the early window in ~100 ms.
    let delegate = AppDelegate(makeEngine: makeEngine, options: launchOptions, accountData: accountData,
                               earlyWindowSavedFrame: earlyWindowSavedFrame)
    app.delegate = delegate
#if DEW_E2E
    Harness.hooks?.install(options: launchOptions, appDelegate: delegate)
#endif
  } else {
    let engine = makeEngine({})
    let delegate = AppDelegate(engine: engine, options: launchOptions, accountData: accountData,
                               precreatedWindow: nil)
    app.delegate = delegate
#if DEW_E2E
    Harness.hooks?.install(options: launchOptions, appDelegate: delegate)
#endif
  }
  // Running from Applications with Dew's disk image still mounted: it's ejected, a few seconds in.
  if !launchOptions.engineHarness { InstallerHandoff.ejectInstallerImagesLater(launchOptions) }
}
app.run()
