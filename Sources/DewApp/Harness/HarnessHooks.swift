
#if DEW_E2E
import AppKit
import DewCore
import DewEngine

/// What the app calls in the test harness (Sources/DewApp/Testing), all in one place. The harness reaches into the app
/// freely (`@testable import Dew`); the app reaches the harness only through these.
///
/// Debug builds the harness as a bundle of its own, `Contents/PlugIns/DewHarness.bundle` (project.yml's `DewHarness`),
/// so a change to an app file doesn't make Swift re-read the harness's declarations, nor a change to a suite the app's.
/// ReleaseE2E compiles the harness into the app as before, and Release has none of it. `Harness.load()` finds the entry
/// class either way.
@MainActor
protocol HarnessHooks: AnyObject {
  /// Background test runs keep every window on the test desktop: before any window exists (`E2EBackground`).
  func installBackground()
  /// An E2E suite's runner, once the app delegate exists (`E2EHooks`).
  func install(options: LaunchOptions, appDelegate: AppDelegate)
  /// `--engine-harness`: the bare engine window's self-tests (`EngineHarness`).
  func runEngineHarness(engine: any BrowserEngine, options: LaunchOptions)
  /// `--ui-scenario=…` (`UIScenarios`).
  func runUIScenarios(app: AppState, window: NSWindow, options: LaunchOptions)
  /// `--ui-import-browser=<spec>` and its switches (`ImportScriptedRun`).
  func runScriptedImport(spec: String, importer: ImportSystem, app: AppState, reportDirectory: URL)
  /// Every pointer event the app takes, for background mode's own pointer (`E2EVirtualPointer`).
  func trackPointer(_ event: NSEvent)
  /// What still holds an account's objects after a switch, by address (`E2ELeakTrace`).
  func leakReferenceTrace(_ addresses: [String]) -> String
  /// The E2E command driver, in an E2E run (`E2ECommandDriver`).
  func registerCommandDriver(_ system: CommandSystem)
  /// The engine is up: the runner's view of which windows it owns (`EngineIntrospection`).
  func engineStarted(_ engine: any BrowserEngine)
  /// `--engine-quit-test=…` and `--engine-webstore-test` (`EngineWiring+Tests`).
  func scheduleEngineTests(options: LaunchOptions)
  /// The account folder the engine self-tests open (`SelfTestAccounts.folderA`).
  var selfTestAccountFolder: String { get }
  /// The window as drawn, for what draws a window under its own glass in a snapshot run (`WindowSnapshot`).
  func windowImage(_ window: NSWindow) -> CGImage?
  /// The in-app glass capture for snapshots (`InAppGlassCapture`).
  func installInAppGlassCapture()
  /// Where the UI scenarios write their snapshots (`UIScenarios.snapshotDir`).
  var snapshotDirectory: URL { get }
}

/// The harness of this run: loaded once, at the top of main.swift, before anything else.
@MainActor
enum Harness {
  /// The entry class's Objective-C name: the bundle's principal class, or compiled into the app (ReleaseE2E).
  static let entryClassName = "DewHarnessEntry"

  /// The harness's entry points; nil when this build has no harness to load.
  private(set) static var hooks: (any HarnessHooks)?

  /// Loads `Contents/PlugIns/DewHarness.bundle` when the build has one (Debug), else looks for the entry class compiled
  /// into the app (ReleaseE2E). The harness's own installs check their switches, as when it was always compiled in.
  static func load() {
    guard hooks == nil else { return }
    var why = "no DewHarness.bundle in Contents/PlugIns and no \(entryClassName) in the app"
    if let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("DewHarness.bundle"),
       FileManager.default.fileExists(atPath: url.path) {
      if let bundle = Bundle(url: url) {
        do {
          try bundle.loadAndReturnError()
          why = "\(url.path) loaded, but no \(entryClassName) in it"
        } catch {
          why = "\(url.path) didn't load: \(error)"
        }
      } else {
        why = "\(url.path) isn't a bundle"
      }
    }
    if let entry = NSClassFromString(entryClassName) as? NSObject.Type {
      hooks = entry.init() as? any HarnessHooks
      if hooks == nil { why = "\(entryClassName) isn't the app's HarnessHooks" }
    }
    // A launch that asks for the harness can't go on without it: stop with the reason, rather than leave the runner to
    // wait out its launch timeout. The reason goes where run-e2e looks (the run's output folder, which it prints) and
    // into the crash report. A Debug launch by hand goes on without it.
    guard hooks == nil, asksForHarness else { return }
    let message = "the test harness didn't load: \(why)"
    if let output = TestLaunch.value("e2e-output") {
      try? message.write(to: URL(fileURLWithPath: output).appendingPathComponent("harness-load-failure.txt"),
                         atomically: true, encoding: .utf8)
    }
    fatalError("Dew: \(message)")
  }

  /// Any test launch: an `--e2e…` or `--ui-…` switch (a suite, `--e2e-output=` for the engine's quit and web store tests,
  /// a UI scenario or scripted import), or the engine harness. A plain Debug launch has none (dev-app.sh's own desktop
  /// is `--dev-space`).
  private static var asksForHarness: Bool { TestLaunch.isAutomated() || TestLaunch.has("engine-harness") }
}
#endif
