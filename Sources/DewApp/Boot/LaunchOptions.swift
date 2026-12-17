import Foundation
import DewCore

/// Command-line options understood by Dew (owned by the host; add flags via the host).
struct LaunchOptions: Sendable {
  /// Use Chromium's mock keychain (dev/test; avoids blocking Keychain prompts). A test-run switch: the released app's id
  /// reads it only in a test run (`honorsTestRunSwitches`).
  var useMockKeychain = false
  /// Run Chromium's GPU thread in-process so window captures include web content (E2E only). It runs GPU code in the
  /// browser process, outside the GPU sandbox: never in a build without the harness (`TestLaunch.isCompiled`).
  var inProcessGPU: Bool {
    get { TestLaunch.isCompiled && parsedInProcessGPU }
    set { parsedInProcessGPU = newValue }
  }
  private var parsedInProcessGPU = false
  /// Expose CDP on 127.0.0.1:<port>: Debug builds only (a Release build ignores it, `ReleaseSwitches`).
  var remoteDebuggingPort: Int?
  /// Root directory for all app data (defaults to ~/Library/Application Support/Dew).
  var userDataDirectory: URL?
  /// `--account-data[=on|off]`: whether this launch divides the Mac's data by account (`AccountDataWiring`). Nil: on,
  /// except in automated runs. A test-run switch, as `useMockKeychain`.
  var accountData: Bool?
  /// The open account's folder inside the root (`AccountDataWiring.open`, before the engine starts); nil while the
  /// Mac's data isn't divided by account.
  var accountDirectory: URL?
  /// Use the in-memory MockBrowserEngine instead of Chromium.
  var mockEngine = false
  /// Launch the bare engine harness window instead of the Dew UI. Never in a build without the harness
  /// (`TestLaunch.isCompiled`).
  var engineHarness: Bool {
    get { TestLaunch.isCompiled && parsedEngineHarness }
    set { parsedEngineHarness = newValue }
  }
  private var parsedEngineHarness = false
  /// Run an E2E suite (`--e2e=<suite>`), writing results to `--e2e-output=<dir>`, then quit. Nil in a build without the
  /// harness (`TestLaunch.isCompiled`).
  var e2eSuite: String? {
    get { TestLaunch.isCompiled ? parsedE2ESuite : nil }
    set { parsedE2ESuite = newValue }
  }
  private var parsedE2ESuite: String?
  /// Where an E2E run writes its results and markers (`--e2e-output=<dir>`). Nil in a build without the harness.
  var e2eOutput: URL? {
    get { TestLaunch.isCompiled ? parsedE2EOutput : nil }
    set { parsedE2EOutput = newValue }
  }
  private var parsedE2EOutput: URL?
  /// Base URL of the local fixture server for E2E (`--fixtures-url=http://127.0.0.1:8765`).
  var fixturesURL: URL?
  /// Unpacked extensions to load at startup (`--load-extension=a,b`): Debug builds only, as above.
  var unpackedExtensions: [URL] = []
  /// Start with an empty profile (deletes the user data directory first; only honored with --user-data-dir).
  var resetState = false
  /// Dew backend to use instead of api.dewbrowser.com (E2E mock: `--dew-api=http://127.0.0.1:8765/mock-api`). It also
  /// keeps the session token, the history key and the seals' keys in files in the data root (`BackendWiring`), so it's a
  /// test-run switch, as `useMockKeychain`.
  var dewAPIBase: URL?
  /// Keep a `--user-data-dir` profile's settings in the profile folder (`settings.plist`) instead of a suite in
  /// ~/Library/Preferences, so they go with the folder (`--settings-in-profile`, scripts/dev-app.sh).
  var settingsInProfile = false
  /// Offer to bring over SigmaOS data in a dev copy or test run (`--sigmaos-offer`, scripts/dev-app.sh --sigmaos-offer),
  /// which otherwise never does (`offersSigmaOSData`): Settings › Account's row.
  var sigmaOSOffer = false
  /// Start a dev copy with "Search from anywhere" on (`--search-from-any-app`, scripts/dev-app.sh --search-from-any-app):
  /// otherwise each start turns it off (`CommandSettingsStore.startSearchFromAnyApp`).
  var searchFromAnyApp = false
  /// Send usage analytics from a dev copy (`--analytics`, with `DEW_POSTHOG_KEY` naming a test project): otherwise only
  /// someone's own published Dew sends (`AppDelegate.installAnalytics`, docs/analytics.md). A test-run switch, as
  /// `useMockKeychain`.
  var analytics = false
  /// Passwords, passkeys and AutoFill in memory (`--passwords-test-store`, `PasswordsSystem.usesTestStore`); Touch ID still
  /// asks outside automated runs.
  /// A test-run switch, as `useMockKeychain`.
  var passwordsTestStore = false
  /// The test-run switches this launch gave and left out (`ReleaseSwitches.testRunOnly`): a copy with the released app's
  /// bundle id outside a test run. Sorted, for the log (`main.swift`).
  var ignoredTestRunSwitches: [String] = []
  /// Remaining unrecognized `--switch[=value]` arguments, forwarded to Chromium (a Release build only those on
  /// `ReleaseSwitches.chromiumAllowed`).
  var passthroughSwitches: [String: String?] = [:]
  /// Positional URLs (`http://`, `https://`, `dew://`) passed on the command line.
  var launchURLs: [URL] = []

  static func parse(_ arguments: [String]) -> LaunchOptions {
    var o = LaunchOptions()
    var afterEndOfOptions = false
    var i = 1
    while i < arguments.count {
      let arg = arguments[i]
      if !afterEndOfOptions, arg.hasPrefix("--") {
        let body = arg.dropFirst(2)
        if body.isEmpty { afterEndOfOptions = true; i += 1; continue } // Standard end-of-options delimiter.
        let parts = body.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.first, !name.isEmpty else { i += 1; continue }
        let value = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
        switch name {
        case "use-mock-keychain": o.useMockKeychain = true
        case "in-process-gpu": o.inProcessGPU = true
        case "remote-debugging-port": o.remoteDebuggingPort = value.flatMap(Int.init)
        case "user-data-dir": o.userDataDirectory = value.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        case "mock-engine": o.mockEngine = true
        case TestLaunch.Parsed.engineHarness: o.engineHarness = true
        case TestLaunch.Parsed.suite: o.e2eSuite = value ?? "all"
        case TestLaunch.Parsed.output: o.e2eOutput = value.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        case "fixtures-url": o.fixturesURL = value.flatMap(URL.init(string:))
        case "load-extension": o.unpackedExtensions += (value ?? "").split(separator: ",").map { URL(fileURLWithPath: String($0)) }
        case "reset-state": o.resetState = true
        case "dew-api": o.dewAPIBase = value.flatMap(URL.init(string:))
        case "settings-in-profile": o.settingsInProfile = true
        case "sigmaos-offer": o.sigmaOSOffer = true
        case "search-from-any-app": o.searchFromAnyApp = true
        case "analytics": o.analytics = true
        case "passwords-test-store": o.passwordsTestStore = true
        case "background": break // `AppActivation.startedInBackground` (the `dew` tool's launches)
        case "intro": break // `FirstLaunchIntro.isHeldBack`: the intro in a dev copy or background launch
        case "account-data": o.accountData = value.map { $0 != "off" } ?? true
        case "NSDocumentRevisionsDebugMode", "ApplePersistenceIgnoreState": break
        default: o.passthroughSwitches[name] = value
        }
        i += 1
        continue
      }
      if !afterEndOfOptions, arg.hasPrefix("-") {
        // Cocoa user-defaults pairs (`-Key Value`, e.g. `-SUFeedURL https://...`): skip the paired value too so it is
        // never misparsed as a positional launch URL. LaunchServices `-psn_...` tokens carry no separate value.
        if !arg.hasPrefix("-psn_"), !arg.contains("="), i + 1 < arguments.count, !arguments[i + 1].hasPrefix("-") {
          i += 2
        } else {
          i += 1
        }
        continue
      }
      if let url = URL(string: arg), let scheme = url.scheme?.lowercased() {
        if (scheme == "http" || scheme == "https"), let host = url.host, !host.isEmpty {
          o.launchURLs.append(url)
        } else if scheme == "dew" {
          o.launchURLs.append(url)
        }
      }
      i += 1
    }
    o.gateTestRunSwitches(arguments)
    return o
  }

  /// Whether this launch reads the test-run switches (`ReleaseSwitches.testRunOnly`): a copy with another bundle id, or a
  /// test run with the released app's id (a build with the harness, on a profile of its own).
  var honorsTestRunSwitches: Bool {
    ReleaseSwitches.honorsTestRunSwitches(isProduction: Self.isProductionIdentity, harness: TestLaunch.isCompiled,
                                           ownProfile: usesOwnProfile)
  }

  /// Someone's own Dew relaunched by another program with test-run switches reads none of them: its Keychain keeps the
  /// session token, the history key, the seals' keys and Chromium's data key, and its data stays in the account's folder
  /// and goes to no other server.
  private mutating func gateTestRunSwitches(_ arguments: [String]) {
    guard !honorsTestRunSwitches else { return }
    ignoredTestRunSwitches = ReleaseSwitches.testRunSwitches(in: arguments)
    dewAPIBase = nil
    useMockKeychain = false
    accountData = nil
    analytics = false
    passwordsTestStore = false
  }

  /// This process's own launch, as parsed: for what reads it before `AppDelegate` has its options
  /// (`PasswordsSystem.usesTestStore`).
  static let atLaunch = parse(CommandLine.arguments)

  /// Where this launch's data lives: the open account's folder, or the root where the Mac's data isn't divided by
  /// account. The root itself keeps what is the Mac's (the profile lock, the token file, `Accounts/`).
  var dataDirectory: URL { accountDirectory ?? resolvedUserDataDirectory }

  /// The Mac's data root.
  var resolvedUserDataDirectory: URL {
    if let userDataDirectory { return userDataDirectory }
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return base.appendingPathComponent(Self.defaultDataFolderName(bundleIdentifier: Bundle.main.bundleIdentifier), isDirectory: true)
  }

  /// The real app's bundle id. Copies with another id (the update gate's `com.dewbrowser.macos.updatetest`) must never
  /// touch the real app's data or Keychain items, including after the updater relaunches them without arguments.
  static let productionBundleIdentifier = DewWire.productionBundleIdentifier

  static var isProductionIdentity: Bool { Bundle.main.bundleIdentifier == productionBundleIdentifier }

  /// A dev copy or a test run, not someone's own app: another bundle id, an E2E run or the engine harness, a mock
  /// backend (`--dew-api`, read only where `honorsTestRunSwitches`), or a dev instance that keeps itself in the
  /// background (`--no-activate`, background mode). With the released app's id that last counts only in a test run: it
  /// mutes agents' asks (no Dock bounce or notification, `AgentPermissions.drawsAttention`) and needs-you notifications,
  /// so someone's own Dew relaunched with `--no-activate` stays in the background but asks as loudly as ever.
  var isDevOrTestLaunch: Bool {
    !Self.isProductionIdentity || e2eSuite != nil || engineHarness || dewAPIBase != nil
      || (AppActivation.neverActivates && honorsTestRunSwitches)
  }

  /// Whether this launch's profile is a folder of its own (`--user-data-dir` elsewhere): neither this bundle id's default
  /// one nor the released app's, nor inside either (`TestLaunch.isProfileOfItsOwn`).
  var usesOwnProfile: Bool {
    guard let userDataDirectory else { return false }
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let released = base.appendingPathComponent(Self.defaultDataFolderName(bundleIdentifier: Self.productionBundleIdentifier), isDirectory: true)
    return TestLaunch.isProfileOfItsOwn(userDataDirectory, defaults: [LaunchOptions().resolvedUserDataDirectory, released])
  }

  /// A test run that lets agents in without asking: Settings › AI "Allow agents" starts on and outside agents aren't
  /// asked about sites (`AgentPermissions.asks`, which `--agent-permissions=ask` turns back on), so the suites' `dew`
  /// runs and a dev copy go on unasked. Only in a build with the test harness (`TestLaunch.isCompiled`), in a
  /// profile of its own, and only when the launch says so: an E2E suite or UI scenario, or `--agent-permissions=off`
  /// (scripts/dev-app.sh). Never by the bundle id: a build of the source with another id asks as the released app does,
  /// and a relaunch of someone's Dew on its default profile with test switches still asks.
  var letsAgentsInUnasked: Bool { TestLaunch.letsAgentsIn(ownProfile: usesOwnProfile) }

  /// SigmaOS's data may be offered (the passwords sheet's SigmaOS source, the SigmaOS account check): always in someone's
  /// own app; in a dev copy or test run only with `--sigmaos-offer`, since bringing it over copies the Mac's real SigmaOS
  /// workspaces, history and logins into the dev profile.
  var offersSigmaOSData: Bool { !isDevOrTestLaunch || sigmaOSOffer }

  /// "Dew" for the real app; "Dew (<id>)" for a copy with another bundle id.
  static func defaultDataFolderName(bundleIdentifier: String?) -> String {
    DewWire.defaultDataFolderName(bundleIdentifier: bundleIdentifier)
  }

  /// A copy with another bundle id uses Chromium's mock keychain: the real app's "Safe Storage" item would ask for
  /// Keychain access.
  func applyingBundleIdentity(isProduction: Bool = LaunchOptions.isProductionIdentity) -> LaunchOptions {
    var o = self
    if !isProduction { o.useMockKeychain = true }
    return o
  }
}
