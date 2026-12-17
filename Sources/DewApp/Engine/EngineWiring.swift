import AppKit
import DewCore
import DewEngine

/// Builds the BrowserEngine for this launch.
@MainActor
enum EngineWiring {
  /// Launch flags consumed by the engine harness / self-tests; never forwarded to Chromium.
  static let harnessOnlySwitches: Set<String> = ["e2e-background", "e2e-space", "engine-selftest", "fixtures-dir", "engine-perf", "harness-url", "no-sandbox-helpers", "real-media",
                                                  "engine-quit-test", "engine-webstore-test", "system-notifications",
                                                  PowerSourceOverride.launchSwitch, NewerEngineGuard.forceSwitch,
                                                  InstallerHandoff.forceSwitch,
                                                  "installer-check-answer"]

  private(set) static var liveEngine: (any BrowserEngine)?
  /// Pages' tools for agents (WebMCP) were turned on at this launch (`dew tools`).
  private(set) static var webMCPAtLaunch = false
  /// This launch's cookie key (`CookieKeyChoice`), nil where it wasn't chosen (Chromium's default: the protection on).
  private(set) static var cookieKeyAtLaunch: CookieKeyChoice.Decision?
  /// Other browsers' native messaging hosts (1Password, Bitwarden, …) mirrored into the engine's user-data directory.
  private(set) static var nativeMessagingHosts: NativeMessagingHostSync?
  private static var pendingNativeHostsStart = false

  /// Starts `nativeMessagingHosts` after the first frame commits (idempotent).
  static func startDeferredNativeMessagingHosts() {
    guard pendingNativeHostsStart else { return }
    pendingNativeHostsStart = false
    nativeMessagingHosts?.start()
    LaunchMarks.mark("engine.nativeHostsStarted")
  }
  /// Pre-computes this launch's cookie key and writes `Engine.json` before `LaunchPrefetch` opens `Dew.sqlite`
  /// so production builds with `-needed_framework` can overlap DB/library/wallpaper prefetch with `CefInitialize`.
  static func prepareCookieKeyAndMark(_ options: LaunchOptions) -> CookieKeyChoice.Decision? {
    let chromiumRoot = engineRoot(options)
    LaunchMarks.mark("engine.cookieKeyStart")
    let cookieKey = NewerEngineGuard.cookieKey(options, engineRoot: chromiumRoot)
    LaunchMarks.mark("engine.cookieKeyChosen")
    NewerEngineGuard.markBeforeStart(options, cookieKey: cookieKey?.record, cookieKeyRoot: cookieKey?.root)
    return cookieKey
  }

  /// `afterFrameworkLoad`: run once the CEF framework is loaded, before CefInitialize (`DewEngineBootstrap.start`); with
  /// the mock engine (no framework), at once.
  static func makeEngine(_ options: LaunchOptions,
                         preparedCookieKey: CookieKeyChoice.Decision? = nil,
                         alreadyMarked: Bool = false,
                         afterFrameworkLoad: (@MainActor () -> Void)? = nil,
                         onFatalFailure: (@MainActor () -> Void)? = nil) -> any BrowserEngine {
    if options.mockEngine {
      afterFrameworkLoad?()
      return MockBrowserEngine()
    }
    // A Release build runs pages in Chromium's sandbox and opens the browser to no other program, whatever its arguments
    // say: no debugging port, pipe or address, no extensions from a folder, and only the Chromium switches on
    // `ReleaseSwitches.chromiumAllowed`. Dew's own switches are still read from `options`.
    #if DEBUG
    let release = false
    #else
    let release = true
    #endif
    let asked = ReleaseSwitches.Engine(remoteDebuggingPort: options.remoteDebuggingPort,
                                       unpackedExtensions: options.unpackedExtensions,
                                       chromiumSwitches: options.passthroughSwitches)
    let (engineArguments, ignored, notPassed) = ReleaseSwitches.filtering(asked, release: release)
    if !ignored.isEmpty { NSLog("Dew: ignored in a Release build: --%@", ignored.joined(separator: " --")) }
    if !notPassed.isEmpty { NSLog("Dew: not passed to Chromium in a Release build: --%@", notPassed.joined(separator: " --")) }
    let passthrough = engineArguments.chromiumSwitches
    var switches = passthrough.filter { !harnessOnlySwitches.contains($0.key) }
    if options.engineHarness, options.passthroughSwitches["engine-selftest"] != nil {
      // Self-tests share the screen with other apps: an occluded window must not throttle the page under test.
      switches["disable-backgrounding-occluded-windows"] = .some(nil)
      // Camera/mic tests use Chromium's fake capture devices (no TCC); the permission flow stays ours.
      if options.passthroughSwitches["real-media"] == nil {
        switches["use-fake-device-for-media-stream"] = .some(nil)
      }
      // Safe Browsing calls the `prompts` suite's flagged download dangerous, as if Google's server had (no network).
      // Only for runs with that suite: the switch also keeps Safe Browsing on, which Dew otherwise turns off in every
      // profile (`DewEngineCore.mm`, kChromiumUIOffPrefs).
      if case let .some(.some(suite)) = options.passthroughSwitches["engine-selftest"],
         suite == "all" || suite.split(separator: ",").contains("prompts") {
        switches["safebrowsing-manual-download-blacklist"] = .some(FixtureServer.flaggedDownloadSHA256)
      }
    }
    // Chromium's own DNS client sends its queries straight to the network's DNS server. When that server is on the local
    // network (a home router, often by its IPv6 address), macOS counts every query as local-network access and shows
    // "Allow Dew to find devices on the local network?" at launch, taking the keyboard from whatever app is in
    // front, once per build identity. Dev copies and test runs resolve through macOS instead, like other apps;
    // `--chromium-dns` keeps Chromium's client, for watching that ask (E2E `intro/census`).
    if options.isDevOrTestLaunch, options.passthroughSwitches["chromium-dns"] == nil {
      let passed = switches["disable-features"].flatMap { $0 }.map { [$0] } ?? []
      switches["disable-features"] = .some((passed + ["AsyncDns"]).joined(separator: ","))
    }
    // Chromium connects the app and its Alerts helper to macOS notifications at launch, with no page open, and macOS
    // asks "Allow Dew to send notifications?" once per build identity. Dev copies and test runs show pages'
    // notifications in Chromium's own pop-ups instead and never ask; `--system-notifications` keeps macOS's, for testing them.
    if options.isDevOrTestLaunch, options.passthroughSwitches["system-notifications"] == nil {
      let passed = switches["disable-features"].flatMap { $0 }.map { [$0] } ?? []
      switches["disable-features"] = .some((passed + ["NativeNotifications", "SystemNotifications"]).joined(separator: ","))
    }
    // WebRTC tests connect two peers inside one page. Chromium would announce the Mac's address under an mDNS name
    // (multicast on every interface) and pair over the LAN address, and macOS asks "Allow Dew to find devices on the
    // local network?" on the test Mac. Test launches use no mDNS names and add a loopback network to a page's WebRTC
    // networks; the test pages signal 127.0.0.1 only (Tests/Fixtures/media/rtc-loopback.js). Real pages keep both, and
    // so do perf runs (scripts/run-perf.sh launches its `perf*` specs through --e2e): they measure the app as shipped.
    let perfRun = options.e2eSuite?.hasPrefix("perf") == true
    if (options.e2eSuite != nil || options.engineHarness) && !perfRun {
      switches["allow-loopback-in-peer-connection"] = .some(nil)
      let passed = switches["disable-features"].flatMap { $0 }.map { [$0] } ?? []
      switches["disable-features"] = .some((passed + ["WebRtcHideLocalIpsWithMdns"]).joined(separator: ","))
    }
    // Run from Downloads, Desktop or Documents, Chromium's code-sign clone would make macOS ask for that folder over the
    // welcome card (`CodeSignClone`).
    switches = CodeSignClone.applying(bundlePath: Bundle.main.bundlePath, home: NSHomeDirectory(), to: switches)
    // Background E2E runs while someone uses the Mac: pages' sound stays off their speakers. The pages still play and
    // `isAudible` still follows them (`engine/media: audible state + mute` passes muted).
    if TestLaunch.isBackground { switches["mute-audio"] = .some(nil) }
    // Launch-time preferences (Advanced "High refresh rate (120 FPS)").
    // The open account's (its folder is chosen before the engine starts; `AccountDataWiring.open`).
    let defaults = AccountDataWiring.settings(options)
    // Test runs that let agents in take `dew` commands unless turned off (as `AppDelegate.openAccountData` registers later).
    if options.letsAgentsInUnasked { defaults.register(defaults: [Preferences.Keys.allowCommandLineControl: true]) }
    let preferences = Preferences(defaults: defaults)
    // "Let agents control Dew" through its seal, as the app reads it later (`AppDelegate.openAccountData`): an unsealed
    // "on" in the settings file doesn't turn on pages' tools for agents (`EnginePreferences.launchFeatures`).
    preferences.installAgentSwitchSeals(AppDelegate.agentSwitchSeals(options: options, accountFolder: options.accountDirectory?.lastPathComponent),
                                        commandLineWithoutSeal: options.letsAgentsInUnasked)
    // "High refresh rate": "When plugged in" goes by the power source of now (`--power-source` stands in for it in
    // measurements), then switches live on an engine with patch 0027 (`HighRefreshRateWatch`).
    let forcedOnBattery = PowerSourceOverride.onBattery(switchValue: options.passthroughSwitches[PowerSourceOverride.launchSwitch].flatMap { $0 },
                                                        environment: ProcessInfo.processInfo.environment)
    let refreshRate = HighRefreshRateWatch.start(mode: preferences.highRefreshRate, forcedOnBattery: forcedOnBattery)
    var features = EnginePreferences.launchFeatures(preferences, onBattery: refreshRate.onBattery)
    // E2E runs and the harness turn the command line on after launch: they get pages' tools from the start.
    if options.e2eSuite != nil || options.engineHarness, !features.contains(EnginePreferences.webMCPFeature) {
      features.append(EnginePreferences.webMCPFeature)
    }
    webMCPAtLaunch = features.contains(EnginePreferences.webMCPFeature)
    if !features.isEmpty {
      let passed = switches["enable-features"].flatMap { $0 }.map { [$0] } ?? []
      switches["enable-features"] = .some((passed + features).joined(separator: ","))
    }
    // Chromium 158's cookie key protection, per data root (`CookieKeyChoice`): off where it would delete v10 cookies a
    // Dew before 158 wrote, and only where no profile holds a v11 one. Read before the marker is raised (below).
    let chromiumRoot = engineRoot(options)
    let cookieKey: CookieKeyChoice.Decision?
    if alreadyMarked {
      cookieKey = preparedCookieKey
    } else {
      LaunchMarks.mark("engine.cookieKeyStart")
      cookieKey = NewerEngineGuard.cookieKey(options, engineRoot: chromiumRoot)
      LaunchMarks.mark("engine.cookieKeyChosen")
    }
    if let cookieKey {
      switches = CookieKeyChoice.applying(cookieKey, to: switches)
      NSLog("Dew: cookie key %@ (%@)", cookieKey.key, cookieKey.reason)
    }
    cookieKeyAtLaunch = cookieKey
    var engineOptions = EngineOptions(
      userDataDirectory: chromiumRoot,
      accountProfile: accountProfile(options),
      useMockKeychain: options.useMockKeychain,
      inProcessGPU: options.inProcessGPU,
      remoteDebuggingPort: engineArguments.remoteDebuggingPort,
      unpackedExtensions: engineArguments.unpackedExtensions,
      extraSwitches: switches,
      sandboxed: passthrough["no-sandbox-helpers"] == nil)
    engineOptions.liveMainFrameRate = true
    // Dew's own Keychain item for the data key ("Dew Safe Storage"; dev copies and test runs another), never Chromium's
    // default "Chromium Safe Storage".
    engineOptions.keychainNames = SafeStorage.names(bundleIdentifier: Bundle.main.bundleIdentifier)
    engineOptions.mainFrameFullRate = refreshRate.pagesAtFullRate
    // Sites' notifications through macOS (as above): on an engine with patch 0038 Chromium posts them through
    // UNUserNotificationCenter and shares the center's delegate with Dew's own (`AgentNotifications`).
    engineOptions.systemNotifications = !options.isDevOrTestLaunch || options.passthroughSwitches["system-notifications"] != nil
    DewEngineBootstrap.notificationCenterDelegate = AgentNotifications.shared
    // Dew's own passkeys (patch 0067): the password manager installs the store (`PasswordsSystem.installPasskeyStore`);
    // the engine harness (self-tests) has none, so Chromium's own answers stay (its passkey checks).
    engineOptions.passkeyStore = !options.engineHarness
    // macOS's Location question after a site's Allow: not raised in automation, whose Macs nobody answers.
    engineOptions.asksMacOSForLocation = options.e2eSuite == nil && !options.engineHarness
    // Keep the external CEF message pump running right after `CefInitialize()` so account profile init (`accountContext`),
    // GPU/NetworkService bootstrap, and first-tab renderer creation overlap with AppDelegate and MainWindowController setup.
    engineOptions.deferMessagePumpStart = false
    // Chromium never brings Dew forward on its own: Dew's rules decide.
    DewEngineBootstrap.setAppActivationPolicy(mayActivate: { !AppActivation.suppressed },
                                              activate: { AppActivation.activate(ignoringOtherApps: true) })
    LaunchMarks.mark("engine.optionsMade")
    // Before Chromium can open (and upgrade) the data: Engine.json says this build's engine from here on, kept even if
    // the start crashes, hangs or fails; a failed write stops here. Run inside `afterFrameworkLoad` (right after CEF is
    // dlopened and before `LaunchPrefetch` / `CefInitialize`) so deferred `dlopen(CEF)` is never forced early and
    // `LaunchPrefetch` still overlaps `CefInitialize`.
    let combinedAfterFrameworkLoad: @MainActor () -> Void = {
      if !alreadyMarked {
        NewerEngineGuard.markBeforeStart(options, cookieKey: cookieKey?.record, cookieKeyRoot: cookieKey?.root,
                                         onFatalFailure: onFatalFailure)
      }
      afterFrameworkLoad?()
    }
    if let engine = DewEngineBootstrap.start(options: engineOptions, afterFrameworkLoad: combinedAfterFrameworkLoad) {
      LaunchMarks.mark("engine.bootstrapped")
      refreshRate.watchPowerSource()
      // Safety net: Chromium must be shut down (CefShutdown) before the process exits, whoever owns quit. The app
      // delegate normally awaits `engine.shutdown()` (terminateLater); this synchronous pass is then a no-op.
      liveEngine = engine
#if DEW_E2E
      Harness.hooks?.engineStarted(engine)
#endif
      // A site's camera / microphone turned off for Dew in System Settings, or screen sharing without Screen Recording:
      // the permission guide takes the user there and the request goes on (a share, after "Quit & Reopen").
      DewEngineBootstrap.systemMediaAccessHandler = { kinds, site, done in
        PermissionGuide.shared.siteNeeds(kinds, site: site, done: done)  // taken back if the page closes first
      }
      // After start: a second copy that loses the profile lock (exit 24 below) must not touch the folder.
      let hosts = NativeMessagingHostSync(chromiumUserDataDirectory: engineOptions.userDataDirectory)
      nativeMessagingHosts = hosts
      if options.engineHarness || LaunchAfterShow.sameTurn {
        hosts.start()
        LaunchMarks.mark("engine.nativeHostsStarted")
      } else {
        pendingNativeHostsStart = true
      }
      NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated {
          QuitMarks.mark("engine.safetyNetStart")
          if let e = EngineWiring.liveEngine { DewEngineBootstrap.shutdownNow(e) }
          QuitMarks.mark("engine.safetyNetDone")
        }
      }
#if DEW_E2E
      Harness.hooks?.scheduleEngineTests(options: options)
#endif
      return engine
    }
    let reason = DewEngineBootstrap.lastStartFailure ?? "unknown"
    NSLog("Dew: Chromium engine failed to start (%@)", reason)
    onFatalFailure?()
    // CEF_RESULT_CODE_NORMAL_EXIT_PROCESS_NOTIFIED: another instance owns this profile and was notified.
    if DewEngineBootstrap.lastExitCode == 24 { exit(0) }
    // Never fall back to the mock engine silently: the mock is only for --mock-engine.
    let automated = options.e2eSuite != nil || options.engineHarness || options.e2eOutput != nil
    if !automated {
      NSApp.setActivationPolicy(.regular)
      AppActivation.activate(ignoringOtherApps: true)
      let alert = NSAlert()
      alert.alertStyle = .critical
      alert.messageText = "Dew couldn't start its web engine"
      alert.informativeText = "Chromium failed to initialize: \(reason)\n\nTry quitting other copies of Dew and opening it again. If this keeps happening, please contact Dew support."
      alert.addButton(withTitle: "Quit")
      alert.runModal()
    } else {
      FileHandle.standardError.write(Data("Dew: engine start failed: \(reason)\n".utf8))
    }
    exit(70)  // EX_SOFTWARE
  }

  /// The app's engine: Chromium, with a WebKit engine beside it for WebKit routing (`RoutingEngine`), made on the first
  /// WebKit page only (Settings › Advanced › Experimental "Play protected video with WebKit"; off, it never is).
  static func withWebKit(_ engine: any BrowserEngine, options: LaunchOptions) -> any BrowserEngine {
    let account = accountProfile(options), root = engineRoot(options)
    // `webKitStoresUsed` goes in this data folder's settings, as its stores do: one run's WebKit page doesn't reach
    // another data folder's runs (`.standard` for a person's install, as before).
    // A site's notification on a WebKit page may ask macOS while it's undecided, as Chromium's do, except on dev and
    // test launches without --system-notifications.
    let mayAsk = !options.isDevOrTestLaunch || options.passthroughSwitches["system-notifications"] != nil
    return RoutingEngine(primary: engine, defaults: AppDelegate.profileDefaults(options)) {
      // Its pages' site prompts and notifications share Chromium's site settings.
      WebKitBrowserEngine(account: account, dataRoot: root, settings: engine, mayAskMacOSForNotifications: mayAsk)
    }
  }

  /// Chromium's root (`root_cache_path`). Each account's data of its own: `Accounts/Chromium`, every account's website
  /// data, each account's profiles named after its folder (`AccountDataFolders.websiteDataDirectory`: Chromium makes
  /// profiles only directly in its root), with Chromium's Mac-wide files (Local State, GPU caches, components, logs).
  /// Otherwise the data folder's `Chromium`, as before.
  static func engineRoot(_ options: LaunchOptions) -> URL {
    if options.accountDirectory != nil {
      return AccountDataFolders(root: options.resolvedUserDataDirectory).websiteDataDirectory
    }
    return options.dataDirectory.appendingPathComponent("Chromium", isDirectory: true)
  }

  /// The open account's profiles (its folder's name), switched in place at an account switch
  /// (`BrowserEngine.closeAccountProfiles` and `openProfiles(ofAccount:)`). The engine self-test `accounts` uses two of its own.
  /// The engine harness opens no account's data (`main.swift`): `--account-data` there puts any suite on account A's
  /// profiles instead, as the app's are with account data (`run-selftest.sh profiles <out> --account-data`).
  static func accountProfile(_ options: LaunchOptions) -> String? {
    if let folder = options.accountDirectory { return folder.lastPathComponent }
#if DEW_E2E
    if let folder = Harness.hooks?.selfTestAccountFolder, options.engineHarness {
      if options.accountData == true { return folder }
      if case let .some(.some(suite)) = options.passthroughSwitches["engine-selftest"], suite.split(separator: ",").contains("accounts") {
        return folder
      }
    }
#endif
    return nil
  }

}
