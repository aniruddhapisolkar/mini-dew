import AppKit
import DewCore

extension AppExtras {
  static var core: (any AppCoreExtras)? { object as? any AppCoreExtras }
}

/// The private side's part in the app's start and end (`AppServices`, `AppDelegate`, an account switch): its objects for
/// the whole app (the needs-you cards, Send to Agent, Dew Agent's chat) live in `services.extras` and start here. Without
/// it each step skips its part.
@MainActor
protocol AppCoreExtras: AnyObject {
  /// Dew finished launching, before the engine: what it left from an earlier run goes once the launch has settled.
  func appLaunched()
  /// The Mac's data root is known (`LaunchOptions.resolvedUserDataDirectory`): the private side's files there.
  func dataRootReady(_ root: URL)
  /// The engine's runtime has its hooks: page-level features may start.
  func runtimeReady(_ services: AppServices)
  /// The library is the services' and its workspaces are settled; `interrupted` are the agent chats the last quit (or a
  /// crash) cut off; `later` runs what the window doesn't show after its first frame (`AppServices.start`).
  func libraryLoaded(_ services: AppServices, interrupted: [AgentThread], later: @MainActor (String, @escaping () -> Void) -> Void)
  /// Tips started for the first window: what waited for the tour (Set Up with Dew kept across the quit) comes back.
  func tipsStarted(_ app: AppState)
  /// An import brought tab groups without a name (`BrowserImportSummary.unnamedFolders`).
  func importedUnnamedFolders(_ ids: [UUID], in app: AppState)
  /// Dew came to the front or the Mac woke: credits added elsewhere may show up.
  func creditsMayHaveChanged(_ backend: DewBackend)
  /// An account's data opened in place (after a switch), or is closing.
  func accountOpened()
  func accountClosing()
  /// The last account's caches go (its pages' pictures).
  func forgetCaches()
  /// The private side's chat object on `services`, for the account switch's check that nothing of the old data lives
  /// on (`AccountSwitch.LetGo`).
  func chatObject(of services: AppServices) -> AnyObject?
  /// The quit is saving: chats running now come back as interrupted (with Continue); agents' runs are stamped with it.
  func savingRunningChats(_ services: AppServices)
  func savingRunsForQuit()
  /// Dew is terminating: agents' runs stop, waits revoked, files only this run needed deleted.
  func terminating(_ services: AppServices?)
  /// The services are going away (`AppServices.letGo`): nothing of the private side's may keep them alive.
  func letGo(_ services: AppServices)
  /// How many agents are working now, for the health sample.
  var runningAgents: Int { get }
}
