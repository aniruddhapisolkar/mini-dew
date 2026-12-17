import AppKit
import AVFoundation
import CoreLocation
import DewCore
import UserNotifications

/// Options for starting the Chromium engine.
public struct EngineOptions: Sendable {
  /// Root for Chromium profiles (shared profile + isolated workspace profiles).
  public var userDataDirectory: URL
  /// Each account's data of its own: the open account's name for its profiles (`userDataDirectory/<name>` and
  /// `<name>.Isolated-…`; Chromium only makes profiles directly in its root). Nil: Chromium's global profile is shared.
  public var accountProfile: String?
  /// Use the mock keychain for cookie encryption (dev/test builds; avoids blocking Keychain prompts).
  public var useMockKeychain: Bool
  /// Run the GPU thread in-process (E2E only: lets window captures include web content).
  public var inProcessGPU: Bool
  /// Expose CDP on 127.0.0.1:port (tests only). Normal runs never open a TCP debugging port.
  public var remoteDebuggingPort: Int?
  /// Unpacked extensions to load at startup (tests / bundled extensions).
  public var unpackedExtensions: [URL]
  /// Extra Chromium switches (name → optional value).
  public var extraSwitches: [String: String?]
  /// Run helper processes in Chromium's seatbelt sandbox.
  public var sandboxed: Bool
  /// "High refresh rate" switches without a restart where the engine can (Chromium patch 0027; `DewEngineSettings`):
  /// pages start at the display's rate when `mainFrameFullRate`, and `DewEngineBootstrap.setMainFrameFullRate` changes it.
  public var liveMainFrameRate = false
  public var mainFrameFullRate = false
  /// Sites' notifications go to macOS (not Chromium's own pop-ups: `NativeNotifications` isn't turned off). With patch
  /// 0038 the app's `DewEngineBootstrap.notificationCenterDelegate` then becomes the notification center's delegate
  /// before Chromium starts, and Dew asks macOS at launch while it hasn't been asked (`SiteNotificationsAuthorization`).
  public var systemNotifications = false
  /// An Allow of a site's location asks macOS for Location while it hasn't decided for Dew (`SiteLocationAuthorization`).
  /// Off for automation (E2E runs, the engine self-tests), whose Macs nobody answers: the ask is counted, not raised.
  public var asksMacOSForLocation = true
  /// The app keeps its own passkeys (Chromium patch 0067, docs/passkeys-dew-store.md): Dew answers sites' WebAuthn as
  /// this Mac's passkey authenticator, and passkey autofill goes to its list. The app installs the store
  /// (`BrowserEngine.setPasskeyStore`); a harness that doesn't (the engine self-tests) leaves it off.
  public var passkeyStore = false
  /// Defer starting the external CEF message pump until `BrowserEngine.startMessagePump()` is called after window show.
  public var deferMessagePumpStart = false
  /// The Keychain item Chromium keeps its data key's password in (`SafeStorage.names`: "Dew Safe Storage" in someone's
  /// own Dew). Nil: Chromium's own name ("Chromium Safe Storage"), which no Dew build uses.
  public var keychainNames: SafeStorage.Names?
  public init(userDataDirectory: URL, accountProfile: String? = nil, useMockKeychain: Bool = false, inProcessGPU: Bool = false, remoteDebuggingPort: Int? = nil,
              unpackedExtensions: [URL] = [], extraSwitches: [String: String?] = [:], sandboxed: Bool = true) {
    self.userDataDirectory = userDataDirectory
    self.accountProfile = accountProfile
    self.useMockKeychain = useMockKeychain
    self.inProcessGPU = inProcessGPU
    self.remoteDebuggingPort = remoteDebuggingPort
    self.unpackedExtensions = unpackedExtensions
    self.extraSwitches = extraSwitches
    self.sandboxed = sandboxed
  }
}

public enum DewEngineBootstrap {
  /// Why the last `start` returned nil.
  @MainActor public private(set) static var lastStartFailure: String?
  /// CefGetExitCode() of a failed start (e.g. another instance already owns the profile directory).
  @MainActor public private(set) static var lastExitCode: Int32 = 0
  /// CefInitialize succeeded in the last `start`: Chromium has opened (and may have upgraded) the data in
  /// `userDataDirectory`, even when the start then failed its self-check and returned nil.
  @MainActor public private(set) static var engineInitialized = false

  /// The Chromium major version of the framework this app loads (156), read from the framework before the engine
  /// starts; 0 when it can't be loaded.
  @MainActor public static var chromiumMajorVersion: Int { DewEngineCore.chromiumMajorVersion }
  /// The framework's whole Chromium version ("156.0.8078.80"), "" when it can't be loaded.
  @MainActor public static var chromiumVersion: String { DewEngineCore.chromiumVersion }

  /// Initializes Chromium. Call from `main` after `DewApplication.shared` exists and before `NSApp.run()`.
  /// Returns nil if the engine could not start (the app should fall back / exit).
  /// `afterFrameworkLoad` runs on this thread right after the CEF framework is loaded, before CefInitialize (not if the
  /// load fails). From then on the process's default malloc zone is PartitionAlloc's: work on another thread that
  /// allocates with `malloc` (SQLite does) starts there, never before (`DewEngineSettings.frameworkLoaded`).
  @MainActor public static func start(options: EngineOptions, afterFrameworkLoad: (@MainActor () -> Void)? = nil) -> (any BrowserEngine)? {
    let settings = DewEngineSettings()
    if let afterFrameworkLoad {
      settings.frameworkLoaded = { MainActor.assumeIsolated { afterFrameworkLoad() } }
    }
    settings.userDataDirectory = options.userDataDirectory
    settings.accountProfile = options.accountProfile
    settings.useMockKeychain = options.useMockKeychain
    settings.inProcessGPU = options.inProcessGPU
    settings.remoteDebuggingPort = options.remoteDebuggingPort ?? 0
    settings.unpackedExtensions = options.unpackedExtensions
    settings.extraSwitches = options.extraSwitches.mapValues { $0 ?? "" }
    settings.sandboxed = options.sandboxed
    settings.passkeyStore = options.passkeyStore
    settings.liveMainFrameRate = options.liveMainFrameRate
    settings.mainFrameFullRate = options.mainFrameFullRate
    settings.keychainServiceName = options.keychainNames?.service
    settings.keychainAccountName = options.keychainNames?.account
    if options.systemNotifications { settings.notificationCenterDelegate = notificationCenterDelegate }
    settings.deferMessagePumpStart = options.deferMessagePumpStart
    var exitCode: Int32 = 0
    guard let core = DewEngineCore.start(with: settings, exitCode: &exitCode) else {
      lastExitCode = exitCode
      lastStartFailure = "CefInitialize failed (exit code \(exitCode))"
      return nil
    }
    engineInitialized = true
    let failures = core.selfCheckFailures
    if !failures.isEmpty {
      // Loud failure: the ghost-window embedding depends on private Chromium classes.
      let message = "DewEngine self-check failed: " + failures.joined(separator: "; ")
      NSLog("%@", message)
      lastStartFailure = message
      core.shutdown()
      return nil
    }
    CEFMediaCaptureRequest.usesFakeDevices = options.extraSwitches["use-fake-device-for-media-stream"] != nil
    SiteNotificationsAuthorization.askAtLaunchIfUndecided()
    SiteLocationAuthorization.raisesQuestion = options.asksMacOSForLocation
    return CEFBrowserEngine(core: core)
  }

  /// Automation (fake capture devices): how long an allowed camera / microphone answer takes to reach the engine, standing
  /// in for macOS asking (self-tests of late answers). 0: at once.
  @MainActor public static var fakeDeviceAnswerDelay: TimeInterval {
    get { CEFMediaCaptureRequest.fakeDeviceAnswerDelay }
    set { CEFMediaCaptureRequest.fakeDeviceAnswerDelay = newValue }
  }

  /// What the app does when macOS stands between a site and a capture kind it allowed: `kinds` turned off for the app in
  /// System Settings (camera / microphone), or `.screenVideo` when it may not record the screen; `site` is the page's.
  /// `done` (camera / microphone) goes on with the request, with whatever macOS allows by then; screen sharing is
  /// refused at once (a grant needs the app reopened) and its `done` does nothing. Returns what takes it back when the
  /// request goes away first (the page that asked closed): `done` is then never called.
  public typealias SystemMediaAccessHandler = @MainActor (_ kinds: Set<MediaCaptureKind>, _ site: URL?,
                                                          _ done: @escaping @MainActor (Bool) -> Void) -> @MainActor () -> Void

  /// nil: refused kinds are just dropped (the page gets NotAllowedError), and screen sharing asks macOS's own prompt.
  @MainActor public static var systemMediaAccessHandler: SystemMediaAccessHandler? {
    get { CEFMediaCaptureRequest.systemAccessHandler }
    set { CEFMediaCaptureRequest.systemAccessHandler = newValue }
  }

  /// The app's activation rules (AppActivation), for what Chromium would otherwise decide itself: while
  /// `mayActivate` says no, or Dew isn't the active app, Chromium's windows open without activating the app; a second
  /// launch on the profile brings Dew forward through `activate`.
  @MainActor public static func setAppActivationPolicy(mayActivate: @escaping @MainActor () -> Bool, activate: @escaping @MainActor () -> Void) {
    DewEngineCore.setAppActivationPolicyMayActivate({ MainActor.assumeIsolated { mayActivate() } },
                                               activate: { MainActor.assumeIsolated { activate() } })
  }

  /// Why the engine last refused a capture kind on macOS-permission grounds in automation (nil if never).
  @MainActor public static var lastSystemMediaDenial: String? { CEFMediaCaptureRequest.lastSystemMediaDenial }

  /// macOS privacy status for the app's microphone / camera ("authorized", "denied", "notDetermined", "restricted").
  @MainActor public static func systemMediaPermissions() -> [String: String] {
    func name(_ s: AVAuthorizationStatus) -> String {
      switch s {
      case .authorized: return "authorized"
      case .denied: return "denied"
      case .restricted: return "restricted"
      case .notDetermined: return "notDetermined"
      @unknown default: return "unknown"
      }
    }
    return ["microphone": name(AVCaptureDevice.authorizationStatus(for: .audio)),
            "camera": name(AVCaptureDevice.authorizationStatus(for: .video))]
  }

  /// The browser was closed (tests).
  @MainActor public static func isClosed(_ handle: any BrowserHandle) -> Bool {
    (handle as? CEFBrowserHandle)?.core.isClosed ?? false
  }

  /// The open account's profiles (account data), and Chromium's root.
  @MainActor public static func accountProfile(_ engine: any BrowserEngine) -> String? {
    (engine.underlying as? CEFBrowserEngine)?.core.accountProfile
  }
  /// Tests: an import's install still closes the tabs Chrome opens (`DewEngineCore installWebStoreExtension:…`).
  @MainActor public static func hasQuietExtensionInstalls(_ engine: any BrowserEngine) -> Bool {
    (engine.underlying as? CEFBrowserEngine)?.core.testHasQuietExtensionInstalls ?? false
  }
  @MainActor public static func engineRoot(_ engine: any BrowserEngine) -> URL? {
    (engine.underlying as? CEFBrowserEngine)?.core.userDataDirectory
  }

  /// Synchronous engine teardown for `applicationWillTerminate` (closes browsers, CefShutdown).
  @MainActor public static func shutdownNow(_ engine: any BrowserEngine) {
    (engine.underlying as? CEFBrowserEngine)?.shutdownNow()
  }

  /// Tests: dew-engine.log rotates past `bytes` (0: the default, 10 MB).
  @MainActor public static func setEngineLogSizeLimitForTesting(_ bytes: Int) { DewEngineCore.setLogSizeLimitForTesting(bytes) }
  /// Tests: how many layout changes of an adopted Chrome window the engine follows per second (default 10).
  @MainActor public static func setForeignLayoutBurstLimitForTesting(_ limit: Int) { DewEngineCore.setForeignLayoutBurstLimitForTesting(limit) }
  /// The app's notification center delegate (its own notifications'), shared with Chromium's on an engine with patch
  /// 0038 (`EngineOptions.systemNotifications`). It must answer `-dew_addChromiumNotificationDelegate:` and
  /// `-dew_removeChromiumNotificationDelegate:` and pass on the responses for Chromium's notifications. Set before `start`.
  @MainActor public static var notificationCenterDelegate: (any NSObjectProtocol & UNUserNotificationCenterDelegate)?
  /// Chromium posts sites' banners through UNUserNotificationCenter this run (patch 0038, app delegate installed).
  @MainActor public static var siteNotificationsUseUserNotifications: Bool { DewEngineCore.siteNotificationsUseUserNotifications() }
  /// Tests: macOS's answer for this Dew as read at launch (nil without patch 0038), and whether Dew asked then.
  @MainActor public static var siteNotificationsLaunchStatus: UNAuthorizationStatus? { SiteNotificationsAuthorization.launchStatus }
  @MainActor public static var siteNotificationsAskedAtLaunch: Bool { SiteNotificationsAuthorization.askedAtLaunch }
  /// macOS's Location answer for this Dew (CoreLocation's, or a test's `siteLocationStatusOverride`).
  @MainActor public static var siteLocationStatus: CLAuthorizationStatus { SiteLocationAuthorization.status }
  /// Tests: macOS's Location answer as Dew reads it; macOS's dialog isn't raised while it's set.
  @MainActor public static var siteLocationStatusOverride: CLAuthorizationStatus? {
    get { SiteLocationAuthorization.statusOverride }
    set { SiteLocationAuthorization.statusOverride = newValue }
  }
  /// Tests: how many times Dew asked macOS for Location after a site was allowed it, this run.
  @MainActor public static var siteLocationAsked: Int { SiteLocationAuthorization.asked }
  /// Tests: writes `line` to dew-engine.log.
  @MainActor public static func engineLogForTesting(_ line: String) { DewEngineCore.logLine(forTesting: line) }
  /// Tests: `address` as dew-engine.log writes it, in a published build's form (site only) or a development build's.
  @MainActor public static func engineLogAddressForTesting(_ address: String, private isPrivate: Bool = false, full: Bool) -> String {
    DewEngineCore.logAddress(forTesting: address, offTheRecord: isPrivate, fullAddress: full)
  }
  /// Tests: a download's file as dew-engine.log writes it.
  @MainActor public static func engineLogFileForTesting(_ path: String, private isPrivate: Bool = false, full: Bool) -> String {
    DewEngineCore.logFile(forTesting: path, offTheRecord: isPrivate, fullPath: full)
  }
  /// This build's dew-engine.log keeps whole page addresses (development builds only).
  @MainActor public static var engineLogKeepsFullAddresses: Bool { DewEngineCore.logKeepsFullAddresses() }

  /// Engine diagnostics (browser/ghost window counts, pump, pipe) for tests and perf runs.
  @MainActor public static func diagnostics(_ engine: any BrowserEngine) -> [String: Any] {
    guard let e = engine.underlying as? CEFBrowserEngine else { return [:] }
    var d = e.core.debugInfo()
    d["unintendedGhostKeyCount"] = DewEngineCore.unintendedGhostKeyCount()
    return d
  }

  /// Tests: a profile's values of the prefs that keep Chrome's password, autofill and Translate UI
  /// off (`true` / `false`; nil when the pref isn't registered); empty when the profile isn't loaded.
  @MainActor public static func chromiumUIPreferences(_ engine: any BrowserEngine, profile: ProfileKind) -> [String: Bool?] {
    guard let e = engine.underlying as? CEFBrowserEngine else { return [:] }
    let (kind, id) = CEFBrowserEngine.coreProfile(profile)
    return e.core.chromiumUIPreferences(forProfile: kind, profileID: id).mapValues { ($0 as? NSNumber)?.boolValue }
  }

  /// Tests: sets one of the Chromium UI prefs in a loaded profile; `exempt` leaves Chrome's own UI on there (a
  /// positive control) until called again with `exempt: false`.
  @MainActor @discardableResult
  public static func setChromiumPreference(_ engine: any BrowserEngine, _ name: String, _ value: Bool, profile: ProfileKind,
                                           exempt: Bool) -> Bool {
    guard let e = engine.underlying as? CEFBrowserEngine else { return false }
    let (kind, id) = CEFBrowserEngine.coreProfile(profile)
    return e.core.setChromiumPreferenceForTesting(name, value: value, profile: kind, profileID: id, exempt: exempt)
  }

  /// Tests: the extension holding the browser's own password saving off in one loaded profile (nil: none, or the
  /// profile isn't loaded).
  @MainActor public static func passwordSavingController(_ engine: any BrowserEngine, profile: ProfileKind) -> String? {
    guard let e = engine.underlying as? CEFBrowserEngine else { return nil }
    let (kind, id) = CEFBrowserEngine.coreProfile(profile)
    return e.core.passwordSavingController(forProfile: kind, profileID: id)
  }

  /// Tests: a switch on the browser process's Chromium command line (nil: absent, "": no value).
  @MainActor public static func chromiumSwitch(_ name: String) -> String? { DewEngineCore.chromiumSwitchValue(name) }

  /// "High refresh rate" (Chromium patch 0027): pages' own frames at the display's rate, or at 60 Hz, from their next
  /// frame. False when it can't switch live (an engine without the patch, or not started with `liveMainFrameRate`).
  @MainActor @discardableResult
  public static func setMainFrameFullRate(_ fullRate: Bool) -> Bool {
    DewEngineCore.sharedIfStarted()?.setMainFrameFullRate(fullRate) ?? false
  }

  /// Whether "High refresh rate" switches live in this engine (`setMainFrameFullRate`).
  @MainActor public static var mainFrameRateIsLive: Bool { DewEngineCore.sharedIfStarted()?.mainFrameRateIsLive ?? false }

  /// Launch marks (DEW_LAUNCH_MARKS=1): pump turns since the process started and the request contexts made (`+[DewEngineCore launchStats]`).
  @MainActor public static func launchStats() -> [String: Any] { DewEngineCore.launchStats() }

  /// Tests: CEF's own --disable-features as CEF wrote it, before Dew merged its list in.
  @MainActor public static var cefOwnDisabledFeatures: String { DewEngineCore.cefOwnDisabledFeatures() }

  /// Pump turns, fallback arms and last activity age. Reading them leaves the pump's state alone.
  @MainActor public static func pumpStatus(_ engine: any BrowserEngine) -> [String: Any] {
    (engine.underlying as? CEFBrowserEngine)?.core.pumpStatus() ?? [:]
  }

  /// Message pump statistics (cumulative; see `-[DewEngineCore pumpStats]`) for perf runs. `recentMaxMs` covers the time since
  /// the previous read, so one reader at a time.
  @MainActor public static func pumpStats(_ engine: any BrowserEngine) -> [String: Any] {
    (engine.underlying as? CEFBrowserEngine)?.core.pumpStats() ?? [:]
  }

  /// Pages whose profiles the engine watches for extension action changes, and the changes reported (tests).
  @MainActor public static func extensionActionDiagnostics(_ engine: any BrowserEngine) -> String {
    (engine.underlying as? CEFBrowserEngine)?.core.extensionActionDiagnostics ?? "not the CEF engine"
  }

  /// Freeze heartbeat (see `-[DewEngineCore pumpFreezes]`): long pump turns and the last freeze report in dew-engine.log.
  /// Safe to read any time; it resets nothing.
  @MainActor public static func pumpFreezes(_ engine: any BrowserEngine) -> [String: Any] {
    (engine.underlying as? CEFBrowserEngine)?.core.pumpFreezes() ?? [:]
  }

  /// Main-thread freezes (see `-[DewEngineCore mainFreezes]`): counts, lengths, how late input reached the main thread.
  @MainActor public static func mainFreezes(_ engine: any BrowserEngine) -> [String: Any] {
    (engine.underlying as? CEFBrowserEngine)?.core.mainFreezes() ?? [:]
  }

  /// Each recorded main-thread freeze, on the recorder's own thread (`+[DewEngineCore setMainFreezeHandler:]`): {at, ms, lines,
  /// inputWaited, inFront}. One handler for the process; a later one replaces it.
  @MainActor public static func onMainFreeze(_ handler: (@Sendable ([String: Any]) -> Void)?) {
    DewEngineCore.setMainFreezeHandler(handler.map { h in { @Sendable record in h(record) } })
  }

  /// E2E: the main-thread freeze recorder's hourly limit starts over.
  @MainActor public static func resetMainFreezeBudgetForTesting() { DewEngineCore.resetMainFreezeBudgetForTesting() }

  /// Extensions installed in an isolated profile (workspace with separate cookies); nil if unavailable (tests).
  @MainActor public static func isolatedProfileExtensions(_ engine: any BrowserEngine, profileID: String) async -> [ExtensionInfo]? {
    guard let e = engine.underlying as? CEFBrowserEngine else { return nil }
    return await e.extensionsController.extensions(inIsolatedProfile: profileID)
  }

  /// Last extension-sync report per isolated profile id and the number of finished syncs (tests).
  @MainActor public static func isolatedExtensionSyncState(_ engine: any BrowserEngine) -> (reports: [String: [String]], count: Int) {
    guard let e = engine.underlying as? CEFBrowserEngine else { return ([:], 0) }
    return (e.extensionsController.isolatedSyncReports, e.extensionsController.isolatedSyncCount)
  }

  /// Per-browser diagnostics (reparent state, ghost frame/visibility/key, reattach count).
  @MainActor public static func diagnostics(_ handle: any BrowserHandle) -> [String: Any] {
    (handle as? CEFBrowserHandle)?.core.debugInfo() ?? [:]
  }

  /// Test hook: `handle`'s page is asked to answer now, as the "not responding" watch does after a person's input.
  @MainActor public static func testAskPageToAnswer(_ handle: any BrowserHandle) {
    (handle as? CEFBrowserHandle)?.core.testAskPageToAnswer()
  }

  /// Test hook: the next context menu of `handle` isn't shown; the item titled `title` is chosen (nil = dismiss).
  @MainActor public static func testAutoSelectNextContextMenu(_ handle: any BrowserHandle, title: String?) {
    (handle as? CEFBrowserHandle)?.core.setContextMenuTestAutoSelect(title)
  }

  /// The engine has pending patch 0024 (no way past a certificate error on a host that only allows secure connections).
  @MainActor public static var strictCertificateErrors: Bool { DewEngineCore.strictCertificateErrorsSupported() }

  /// The engine has pending patch 0053 (screen sharing picked in the app: a page, a window, a screen).
  @MainActor public static var screenSharePicker: Bool { DewEngineCore.screenSharePickerSupported() }

  /// Test hook: a Chromium page's context menu being shown now, if any.
  @MainActor public static var testShownContextMenu: NSMenu? { DewBrowser.testShownContextMenu() }

  /// View/layer tree around a browser's host view and inside its ghost window (diagnostics).
  @MainActor public static func viewTreeDump(_ handle: any BrowserHandle) -> String {
    (handle as? CEFBrowserHandle)?.core.viewTreeDump() ?? ""
  }

  /// Quit-test helper: in every open page, runs `script` with a user gesture (results returned, 5 s cap per page);
  /// opens DevTools for the first file:// page.
  @MainActor public static func quitTestExercise(_ engine: any BrowserEngine, script: String) async -> [String] {
    guard let e = engine.underlying as? CEFBrowserEngine else { return ["not CEF"] }
    var devtools = false
    var out: [String] = []
    for b in e.core.allBrowsers() where !b.isInternal && !b.isClosed {
      let r: String = await withCheckedContinuation { c in
        var done = false
        b.evaluateJavaScript(script, userGesture: true) { json, err in
          if !done { done = true; c.resume(returning: json ?? "err:\(err ?? "?")") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if !done { done = true; c.resume(returning: "timeout") } }
      }
      out.append("\(b.url?.lastPathComponent ?? "?")=\(r.prefix(40))")
      if !devtools, b.url?.scheme == "file" { b.showDevTools(); devtools = true }
    }
    return out
  }

  /// Tests: the engine's pages still open (not its own internal ones, not closed): a close leaves none behind. Nil when
  /// the engine isn't CEF.
  @MainActor public static func openPageCount(_ engine: any BrowserEngine) -> Int? {
    guard let e = engine.underlying as? CEFBrowserEngine else { return nil }
    return e.core.allBrowsers().filter { !$0.isInternal && !$0.isClosed }.count
  }

  /// Test helper: runs `script` with a user gesture in the first page whose host is `host`; returns its result.
  @MainActor public static func evaluateInPage(_ engine: any BrowserEngine, host: String, script: String) async -> String? {
    guard let e = engine.underlying as? CEFBrowserEngine,
          let b = e.core.allBrowsers().first(where: { !$0.isInternal && !$0.isClosed && $0.url?.host == host }) else { return nil }
    return await withCheckedContinuation { c in
      b.evaluateJavaScript(script, userGesture: true) { json, err in c.resume(returning: json ?? "err:\(err ?? "?")") }
    }
  }

  /// Tests: installs a packed extension (.crx) the way a file dropped on chrome://extensions is (Chrome's confirmation
  /// accepted); returns its id, or the error.
  @MainActor public static func installCRX(_ engine: any BrowserEngine, at url: URL) async -> (id: String?, error: String?) {
    guard let e = engine.underlying as? CEFBrowserEngine else { return (nil, "not CEF") }
    return await withCheckedContinuation { c in e.core.testInstallCRX(atPath: url.path) { id, err in c.resume(returning: (id, err)) } }
  }

  /// Tests: Chrome checks every extension's update URL now and installs the updates it finds.
  @MainActor public static func checkExtensionUpdates(_ engine: any BrowserEngine) async -> String? {
    guard let e = engine.underlying as? CEFBrowserEngine else { return "not CEF" }
    return await withCheckedContinuation { c in e.core.testCheckExtensionUpdates { c.resume(returning: $0) } }
  }

  /// The engine's hidden ghost windows (tests: a ghost must never become key).
  @MainActor public static func isGhostWindow(_ window: NSWindow) -> Bool { DewEngineCore.isGhostWindow(window) }
  /// Chrome asks Dew to confirm extension prompts (patch 0032) instead of making its dialogs.
  @MainActor public static var asksExtensionPrompts: Bool { DewEngineCore.asksExtensionPrompts() }
  /// Chrome makes no window for an install (patch 0032 v2): none for a download's prompt, nor after the install.
  @MainActor public static var showsNothingAfterInstalls: Bool { DewEngineCore.showsNothingAfterInstalls() }
  /// Browsers Chrome made on its own that the engine adopted so far (closed at once or delivered).
  @MainActor public static var unparentedBrowsersAdopted: Int { DewEngineCore.unparentedBrowsersAdopted() }
  /// Chrome Views windows made so far that could be a dialog.
  @MainActor public static var viewsDialogWindowsMade: Int { DewEngineCore.viewsDialogWindowsMade() }
  /// The hook counting them is installed (a count of 0 means nothing without it).
  @MainActor public static var viewsDialogWatcherInstalled: Bool { DewEngineCore.viewsDialogWatcherInstalled() }

  /// The engine's Chrome Web Store label script ("Add to Chrome" → "Add to Dew"), for tests on a fixture page.
  @MainActor public static var webStoreLabelScript: String { DewEngineCore.webStoreLabelScript() }

  /// Cookies Chromium would send to `url` in the shared profile (tests / diagnostics).
  @MainActor public static func cookies(_ engine: any BrowserEngine, for url: URL) async -> [HTTPCookie] {
    guard let e = engine.underlying as? CEFBrowserEngine else { return [] }
    return await withCheckedContinuation { c in
      e.core.cookies(for: url, profile: .shared, profileID: nil) { c.resume(returning: $0) }
    }
  }

  /// Imports cookies against `scheme://host/path` instead of `ChromiumCookieRules.setURL`'s choice (tests of the
  /// source scheme Chromium records).
  @MainActor public static func importCookies(_ engine: any BrowserEngine, _ cookies: [CookieRecord], profile: ProfileKind, scheme: String) async -> Int {
    guard let e = engine.underlying as? CEFBrowserEngine else { return 0 }
    let (kind, id) = CEFBrowserEngine.coreProfile(profile)
    let list = cookies.map { record -> DewCookie in
      let c = CEFBrowserEngine.coreCookie(record)
      c.sourceURL = URL(string: "\(scheme)://\(record.host)\(record.path.isEmpty ? "/" : record.path)")
      return c
    }
    return await withCheckedContinuation { c in
      e.core.importCookies(list, profile: kind, profileID: id) { c.resume(returning: $0) }
    }
  }

  /// Test hook: Chrome's New Tab pages opened within `seconds` are dropped like Web Store post-install tabs (on any
  /// engine: the rule engines without patch 0032 v2 need).
  @MainActor public static func suppressPostInstallTabs(_ engine: any BrowserEngine, seconds: TimeInterval) {
    (engine.underlying as? CEFBrowserEngine)?.core.testSuppressPostInstallTabs(for: seconds)
  }

  /// Test hook: the side DevTools opens on next in the page's profile (Chrome's own `currentDockState`: "bottom", "left",
  /// "right", "undocked"), as its ⋮ Dock side menu leaves it. False when the profile has no DevTools preferences to set.
  @MainActor @discardableResult public static func setDevToolsDockSide(_ handle: any BrowserHandle, _ side: String) -> Bool {
    (handle as? CEFBrowserHandle)?.core.setDevToolsDockSide(side) ?? false
  }

  /// Test hook: the frames, in the page's host view, of the page's web contents and of DevTools docked beside it (nil
  /// when DevTools isn't docked there). Nil for a page without an engine view.
  @MainActor public static func devToolsDockFrames(_ handle: any BrowserHandle) -> (page: NSRect, devTools: NSRect?)? {
    guard let core = (handle as? CEFBrowserHandle)?.core, core.pageContentFrame.width > 0 else { return nil }
    return (core.pageContentFrame, core.hasDockedDevTools ? core.dockedDevToolsFrame : nil)
  }

  /// Test hook: closes the page's DevTools, docked or in its own window (CEF's `CloseDevTools`).
  @MainActor public static func closeDevTools(_ handle: any BrowserHandle) {
    (handle as? CEFBrowserHandle)?.core.closeDevTools()
  }

  /// Raw DevTools protocol call on a page (tests).
  @MainActor public static func devTools(_ handle: any BrowserHandle, method: String, params: String?) async -> (String?, String?) {
    guard let h = handle as? CEFBrowserHandle else { return (nil, "not a CEF handle") }
    return await withCheckedContinuation { c in
      h.core.executeDevToolsMethod(method, paramsJSON: params) { r, e in c.resume(returning: (r, e)) }
    }
  }
}
