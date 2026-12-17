import AppKit
import DewCore
import DewEngine

/// Keeps an older Dew from opening data a newer Dew's engine has upgraded (`EngineDataMarker`): an old build reopened
/// from an old disk image or a copy in Downloads after an engine update, or a re-shipped older engine. And data a newer
/// Dew moved to a newer data format of its own (`DataFormat`, `DataFormatMarker` in `Accounts/`): checked in the same
/// step, shown in the same alert, with "Open Dew <version>" when the copy that moved it is still on this Mac.
///
/// Right after the profile lock is taken (`main`), before the run record, the accounts' folders or the engine touch the
/// data root, the marker there is compared with this build's Chromium; a newer one
/// shows "Your data needs a newer version of Dew" with Update Dew (Sparkle's own update window, published builds only)
/// or Quit, and Dew quits without starting the engine. Just before the engine starts (`markBeforeStart`, the statement
/// before `DewEngineBootstrap.start`) the marker is raised to this build's Chromium and kept, whatever the start does:
/// a crash or a hang inside CefInitialize still leaves it. A raising write that fails stops the start.
///
/// Only someone's own Dew (`EngineDataMarker.guardApplies`): unattended runs and copies with another bundle id (dev
/// copies, the update gate's) neither check nor write. Their data folders are their own, an alert must never hold an
/// unattended run, and an agent may open one folder with builds on different engines. `--engine-data-guard` turns it on
/// in a dev copy, to try it by hand.
@MainActor
enum NewerEngineGuard {
  /// The launch flag that turns the guard on in a dev copy or test run.
  static let forceSwitch = "engine-data-guard"

  /// Whether this launch checks and writes the marker.
  static func applies(_ options: LaunchOptions) -> Bool {
    EngineDataMarker.guardApplies(
      productionIdentity: LaunchOptions.isProductionIdentity,
      automated: options.e2eSuite != nil || options.engineHarness || options.e2eOutput != nil || AppDelegate.isAutomatedRun,
      forced: options.passthroughSwitches[forceSwitch] != nil)
  }

  /// What the two markers in the data root say about this build: the engine's (`EngineDataMarker`) and Dew's own data
  /// format's (`DataFormatMarker`, `DataFormat`).
  struct Refusal {
    /// The data's Chromium major, when it's newer than this build's.
    var engine: (dataMajor: Int, engineMajor: Int)?
    /// The data's format marker, when it's on a newer format than this build's.
    var format: DataFormatMarker?
    var refuses: Bool { engine != nil || format != nil }
  }

  /// Reads both markers (and loads the framework, for its Chromium major). Nothing is written.
  static func refusal(_ options: LaunchOptions) -> Refusal {
    guard applies(options) else { return Refusal() }
    let root = options.resolvedUserDataDirectory
    var refusal = Refusal()
    let engineMajor = DewEngineBootstrap.chromiumMajorVersion
    if case let .refuse(dataMajor, _) = EngineDataMarker.decide(markerData: EngineDataMarker.read(in: root), engineMajor: engineMajor) {
      refusal.engine = (dataMajor, engineMajor)
    }
    if case let .refuse(marker) = DataFormatMarker.decide(markerData: DataFormatMarker.read(dataRoot: root), current: DataFormat.current) {
      refusal.format = marker
    }
    return refusal
  }

  /// Before the engine starts, and before anything migrates: returns when this build may open the data, otherwise tells
  /// the person and quits (never returns).
  static func checkBeforeStart(_ options: LaunchOptions) {
    let refusal = refusal(options)
    guard refusal.refuses else { return }
    let root = options.resolvedUserDataDirectory
    if let engine = refusal.engine {
      NSLog("Dew: data in %@ was last opened by Chromium %ld, newer than this build's %ld: not starting the engine",
            root.path, engine.dataMajor, engine.engineMajor)
    }
    if let format = refusal.format {
      NSLog("Dew: data in %@ is on Dew data format %ld (build %ld), newer than this build's %ld: not opening it",
            root.path, format.dataFormat, format.raisedByBuild ?? -1, DataFormat.current)
    }
    refuse(refusal, options: options)
  }

  /// Right after `checkBeforeStart` let this build open the data, before `EarlierNames.migrate`, the accounts' folders and
  /// the database (anything that migrates): `Accounts/DataFormat.json` is raised to this build's format (never lowered),
  /// with which build raised it and where that copy is, so an older one can offer it back. When that write fails, or
  /// the file is there but can't be read, Dew says so and quits (never returns then): it would migrate the data with
  /// nothing to stop an older Dew.
  /// Every launch of the real app's identity raises it, unattended ones too (an agent's `--skip-onboarding` launch on the
  /// person's data migrates it as any other launch), as `cookieKey` chooses; only launches the guard covers check it.
  static func raiseDataFormat(_ options: LaunchOptions) {
    guard applies(options) || LaunchOptions.isProductionIdentity else { return }
    let published = AppVersion.isPublished()
    let marker = DataFormatMarker(dataFormat: DataFormat.current, raisedByBuild: published ? AppVersion.build() : nil,
                                  raisedByVersion: published ? AppVersion.value("CFBundleShortVersionString", in: Bundle.main.infoDictionary) : nil,
                                  raisedByPath: AppLocation.originalPath(of: Bundle.main.bundleURL))
    let accounts = AccountDataFolders(root: options.resolvedUserDataDirectory).accountsDirectory
    guard case let .failed(reason) = marker.raise(inAccounts: accounts) else { return }
    NSLog("Dew: couldn't raise %@ to data format %ld (%@): not opening the data", DataFormatMarker.fileName,
          DataFormat.current, reason)
    failedToMark(reason, options: options, file: DataFormatMarker.fileName)
  }

  /// Which key this launch's cookies use (`CookieKeyChoice`), from the marker as the last Dew left it and the cookie
  /// databases in `engineRoot`: before `markBeforeStart` raises the marker, and before Chromium opens any of them.
  /// Every launch of the real app's identity chooses, unattended ones too (an agent's `--skip-onboarding` launch on the
  /// person's data would otherwise delete v10 cookies and write v11 with no marker); only launches the guard covers
  /// record the choice (`markBeforeStart`). Dev copies (another bundle id, their own data and the mock keychain) keep
  /// Chromium's default: nil. An engine before 158 has no such feature: nil.
  /// The framework is loaded first (its version), as `checkBeforeStart` does, so the scan's SQLite work never runs
  /// across its load (`LaunchPrefetch`).
  static func cookieKey(_ options: LaunchOptions, engineRoot: URL) -> CookieKeyChoice.Decision? {
    guard applies(options) || LaunchOptions.isProductionIdentity else { return nil }
    guard DewEngineBootstrap.chromiumMajorVersion >= CookieKeyChoice.firstProtectedMajor else { return nil }
    let dataRoot = options.resolvedUserDataDirectory.standardizedFileURL.path
    let rootPath = engineRoot.standardizedFileURL.path
    // The engine root as the marker names it: relative to the data root (`Accounts/Chromium`), else its whole path.
    let rootName = rootPath.hasPrefix(dataRoot + "/") ? String(rootPath.dropFirst(dataRoot.count + 1)) : rootPath
    return CookieKeyChoice.decide(markerData: EngineDataMarker.read(in: options.resolvedUserDataDirectory),
                                  engineRoot: rootName) {
      // Ensure CEF (and PartitionAlloc as default malloc zone) is loaded before opening Chromium SQLite DBs.
      _ = DewEngineBootstrap.chromiumVersion
      return CookieKeyChoice.scan(engineRoot: engineRoot)
    }
  }

  /// Just before `DewEngineBootstrap.start` (`EngineWiring`), so the marker means "CefInitialize was called on this
  /// data": raises it to this build's Chromium (never lowers it; major 0, a framework that didn't load, writes nothing),
  /// with this launch's cookie key and the engine root it was chosen for (`cookieKey`'s `record` and `root`; nil keeps
  /// the file's).
  /// When that write fails, or the file is there but can't be read, the engine doesn't start, or it could upgrade the
  /// data with no marker saying so: Dew says so and quits (never returns then).
  static func markBeforeStart(_ options: LaunchOptions, cookieKey: String?, cookieKeyRoot: String?,
                              onFatalFailure: (@MainActor () -> Void)? = nil) {
    guard applies(options) else { return }
    let root = options.resolvedUserDataDirectory
    let major = DewEngineBootstrap.chromiumMajorVersion
    let version = DewEngineBootstrap.chromiumVersion
    let marker = EngineDataMarker(chromiumMajor: major,
                                  chromiumVersion: version.isEmpty ? nil : version,
                                  appBuild: AppVersion.isPublished() ? AppVersion.build() : nil,
                                  cookieKey: cookieKey,
                                  cookieKeyRoot: cookieKey == nil ? nil : cookieKeyRoot)
    guard case let .failed(reason) = marker.markBeforeStart(in: root) else { return }
    onFatalFailure?()
    NSLog("Dew: couldn't raise %@ in %@ to Chromium %ld (%@): not starting the engine. The way out: free space, or "
            + "make the folder and the file readable and writable, then open Dew again",
          EngineDataMarker.fileName, root.path, major, reason)
    failedToMark(reason, options: options, file: EngineDataMarker.fileName)
  }

  /// A marker couldn't be written or read: says so and quits (`EX_SOFTWARE`, as a failed engine start).
  private static func failedToMark(_ reason: String, options: LaunchOptions, file: String) -> Never {
    let automated = options.e2eSuite != nil || options.engineHarness || options.e2eOutput != nil
    if !automated {
      NSApp.setActivationPolicy(.regular)
      if !TestLaunch.isBackground { NSApp.activate(ignoringOtherApps: true) }
      let alert = NSAlert()
      alert.alertStyle = .critical
      alert.messageText = "Dew couldn't open your data safely"
      alert.informativeText = "It couldn't read or save a small file in its data folder before starting (\(reason)). "
        + "Make sure your Mac has free space and Dew's data folder and the files in it can be read and written, then "
        + "open Dew again."
      alert.addButton(withTitle: "Quit")
      alert.runModal()
    } else {
      FileHandle.standardError.write(Data("Dew: couldn't raise \(file): \(reason); not starting the engine\n".utf8))
    }
    exit(70)  // EX_SOFTWARE, as a failed engine start
  }

  /// How the alert offers the newer Dew.
  enum Offer {
    /// Sparkle's update window replaces this copy.
    case update
    /// Sparkle can't replace this copy where it is (`EngineDataMarker.canUpdateInPlace`): the disk image, in a browser.
    case download(URL)
    /// A local build: no feed.
    case none
  }

  static func offer() -> Offer {
    guard AppUpdater.disabledReason() == nil else { return .none }
    let app = Bundle.main.bundleURL
    let readOnly = (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
    if EngineDataMarker.canUpdateInPlace(appPath: app.path, onReadOnlyVolume: readOnly) { return .update }
    guard let feed = AppVersion.value("SUFeedURL", in: Bundle.main.infoDictionary).flatMap(URL.init(string:)),
          let dmg = EngineDataMarker.downloadURL(feedURL: feed) else { return .none }
    return .download(dmg)
  }

  /// What an E2E run with `--engine-data-guard` checks from outside (`engine-guard-refuse`,
  /// `Tests/E2E/tools/engine-guard-refusal.py`): the app never reaches its E2E runner, so it says here what it decided
  /// and what the alert shows, just before the alert.
  static let e2eRefusalFile = "engine-guard-refused.json"

  /// What a button of the refusal alert does.
  enum Choice: Equatable {
    /// Opens the copy that moved the data to its format (`DataFormatMarker.raisedByPath`), and quits.
    case open(URL)
    case update
    case download(URL)
    case quit
  }

  /// The copy that can open the data, still on this Mac (`newerCopy(for:)`).
  struct NewerCopy: Equatable {
    var url: URL
    /// Its version as people see it, read from the copy itself (it may have been updated in place since it raised the
    /// format); nil for a local build.
    var version: String?
  }

  /// "Your data needs a newer version of Dew", as `refuse` shows it (the E2E capture builds it here too), and what its
  /// buttons do, in order. `format`: the data's format marker when it's newer than this build's; `newerCopy`: the copy
  /// that can open it.
  static func refusalAlert(format: DataFormatMarker?, newerCopy: NewerCopy?, offer: Offer) -> (alert: NSAlert, choices: [Choice]) {
    let alert = NSAlert()
    alert.alertStyle = .critical
    alert.messageText = "Your data needs a newer version of Dew"
    var lines: [String] = []
    if let format {
      lines.append(format.raisedByVersion.map { "Dew \($0) changed how it keeps your data." } ?? "A newer Dew changed how it keeps your data.")
    }
    lines.append("This version can't open it safely.")
    var choices: [Choice] = []
    if let newerCopy {
      // Design exception W5: the label names which copy opens, so someone with several Dews knows what they're choosing
      // (as the installer's "Open newer Dew").
      alert.addButton(withTitle: newerCopy.version.map { "Open Dew \($0)" } ?? "Open newer Dew")
      choices.append(.open(newerCopy.url))
    }
    switch offer {
    case .update:
      if newerCopy == nil { lines.append("Update to the latest Dew to carry on.") }
      alert.addButton(withTitle: "Update Dew")
      choices.append(.update)
    case .download(let url):
      if newerCopy == nil { lines.append("Download the latest Dew to carry on.") }
      alert.addButton(withTitle: "Download Dew")
      choices.append(.download(url))
    case .none:
      if newerCopy == nil { lines.append("Install the latest Dew to carry on.") }
    }
    alert.addButton(withTitle: "Quit")
    choices.append(.quit)
    // Esc quits (design rule K8: a dialog's Esc cancels); NSAlert gives it only to a button titled "Cancel". A lone
    // Quit keeps Return.
    if alert.buttons.count > 1 { alert.buttons.last?.keyEquivalent = "\u{1b}" }
    alert.informativeText = lines.joined(separator: " ")
    return (alert, choices)
  }

  /// The copy that moved the data to its format, when it's still where it was and can open it: Dew's bundle id, not
  /// this copy, and (for published builds) at least the build that raised it.
  static func newerCopy(for format: DataFormatMarker?) -> NewerCopy? {
    guard let format, let path = format.raisedByPath else { return nil }
    let url = URL(fileURLWithPath: path, isDirectory: true)
    let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
    guard format.offersCopy(atPath: path, bundleID: info?["CFBundleIdentifier"] as? String, build: AppVersion.build(info: info),
                            thisAppPath: AppLocation.originalPath(of: Bundle.main.bundleURL) ?? Bundle.main.bundlePath,
                            thisBundleID: Bundle.main.bundleIdentifier) else { return nil }
    return NewerCopy(url: url, version: AppVersion.isPublished(info: info) ? AppVersion.value("CFBundleShortVersionString", in: info) : nil)
  }

  private static func refuse(_ refusal: Refusal, options: LaunchOptions) -> Never {
    NSApp.setActivationPolicy(.regular)
    // The alert is the whole launch, so it comes forward even with --no-activate (AppActivation would keep it behind
    // the front app with nothing saying why Dew didn't open). Only a background test run stays behind.
    if !TestLaunch.isBackground { NSApp.activate(ignoringOtherApps: true) }
    // The file or link this launch was opened with arrives as an Apple Event, which the alert would swallow: caught for
    // the copy "Open" starts.
    let events = LaunchEvents()
    let (alert, choices) = refusalAlert(format: refusal.format, newerCopy: newerCopy(for: refusal.format), offer: offer())
    if let e2eOutput = options.e2eOutput {
      var shown: [String: Any] = ["messageText": alert.messageText, "informativeText": alert.informativeText,
                                  "buttons": alert.buttons.map(\.title), "currentDataFormat": DataFormat.current]
      if let engine = refusal.engine { shown["dataMajor"] = engine.dataMajor; shown["engineMajor"] = engine.engineMajor }
      if let format = refusal.format { shown["dataFormat"] = format.dataFormat }
      if let data = try? JSONSerialization.data(withJSONObject: shown, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: e2eOutput.appendingPathComponent(e2eRefusalFile), options: .atomic)
      }
    }
    let index = answer(alert, options: options)
    events.pump()
    let urls = options.launchURLs + events.finish()
    switch index >= 0 && index < choices.count ? choices[index] : .quit {
    case .open(let app): openNewerCopy(app, urls: urls, options: options)
    case .update: AppUpdater.runLatestUpdateAndExit()
    case .download(let url): openOutsideDew(url)
    case .quit: break
    }
    exit(0)
  }

  /// The button pressed, counted from 0. A forced guard (`--engine-data-guard`) in a build with the test harness takes
  /// `--engine-guard-answer=first`, `second` or `last` instead of a click (the live check on a test Mac, where nothing
  /// can click), as the installer's prompts do.
  private static func answer(_ alert: NSAlert, options: LaunchOptions) -> Int {
#if DEW_E2E
    if options.passthroughSwitches[forceSwitch] != nil, let given = TestLaunch.value("engine-guard-answer") {
      NSLog("Dew: data guard alert answered %@ (buttons: %@)", given, alert.buttons.map(\.title).joined(separator: ", "))
      switch given {
      case "first": return 0
      case "second": return 1
      default: return alert.buttons.count - 1
      }
    }
#endif
    return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
  }

  /// Opens the copy that can open the data, with this launch's links and files, and quits. This copy lets go of the data
  /// folder's lock first, or the other would find it held and only show this one.
  private static func openNewerCopy(_ app: URL, urls: [URL], options: LaunchOptions) -> Never {
    ProfileLock.release(in: options.resolvedUserDataDirectory)
    NSLog("Dew: opening %@ with %ld links and files from this launch; quitting", app.path, urls.count)
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = !TestLaunch.isBackground
    // A new instance at that path: the same bundle id as this copy, which LaunchServices would otherwise take for it.
    configuration.createsNewApplicationInstance = true
    // A forced guard (a dev copy or test run on a data folder of its own): the copy gets this launch's switches, its data
    // folder included, as the installer's forced check passes them. Someone's own Dew passes none: the same default folder.
    if options.passthroughSwitches[forceSwitch] != nil {
      configuration.arguments = CommandLine.arguments.dropFirst().filter { $0.hasPrefix("--") && !$0.hasPrefix("--engine-guard-answer") }
    }
    let finish: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { running, error in
      if let error { NSLog("Dew: couldn't open %@: %@", app.path, String(describing: error)) }
      if let running { NSLog("Dew: opened %@ (pid %d)", app.path, running.processIdentifier) }
      DispatchQueue.main.async { exit(0) }
    }
    if urls.isEmpty {
      NSWorkspace.shared.openApplication(at: app, configuration: configuration, completionHandler: finish)
    } else {
      NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: configuration, completionHandler: finish)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { exit(0) }
    NSApp.run()
    exit(0)
  }

  /// Opens `url` in the person's browser, or Safari when that's Dew (this Dew quits without starting its engine, so it
  /// couldn't), then quits.
  private static func openOutsideDew(_ url: URL) -> Never {
    let workspace = NSWorkspace.shared
    var chosen = workspace.urlForApplication(toOpen: url)
    if let found = chosen, let id = Bundle(url: found)?.bundleIdentifier,
       id == Bundle.main.bundleIdentifier || id == LaunchOptions.productionBundleIdentifier {
      chosen = nil
    }
    guard let browser = chosen ?? workspace.urlForApplication(withBundleIdentifier: "com.apple.Safari") else { exit(0) }
    workspace.open([url], withApplicationAt: browser, configuration: NSWorkspace.OpenConfiguration()) { _, error in
      if let error { NSLog("Dew: couldn't open the download: %@", String(describing: error)) }
      DispatchQueue.main.async { exit(0) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(0) }
    NSApp.run()
    exit(0)
  }
}
