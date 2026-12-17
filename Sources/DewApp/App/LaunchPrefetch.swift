import AppKit
import DewCore
import Foundation

/// A launch's work that needs no main-actor state, started on another thread while the engine starts (CefInitialize
/// holds the main thread ~75 ms) instead of after it: the database's open (with its migrations), the library's rows read
/// from it (`SessionStore.readLibraryRows`), the bundled fonts' registration and the default browser's lookup in
/// LaunchServices. It saves the main thread about 30 ms before the window.
///
/// Started once the engine's framework is loaded (`EngineWiring.makeEngine`'s `afterFrameworkLoad`), never before. The
/// framework's load makes PartitionAlloc's malloc zone the process's default (its static initializer). SQLite allocates
/// through the default zone and asks that zone for a block's size: a block allocated before the switch and grown after it
/// stays in the system's zone, and PartitionAlloc's zone answers 0 for its size. SQLite's statement compiler then grows
/// its op array forever (`growOp3`, 99% CPU) and the launch waits for this work in `takeLibrary` for good (17 Nov:
/// 4 hangs in 100 fresh-profile launches). `defaultZoneAtStart` records the zone the work started under: the
/// launch stress checks it is the zone the app ends with.
///
/// Nothing changes order. Each result is taken where the main thread did that work before (the database and the rows
/// in `AppServices.init`, the default browser in `OnboardingSystem.refreshDefaultBrowser`, the fonts in
/// `applicationDidFinishLaunching`), and the main thread waits there for the other thread if it isn't done. The library's
/// objects, the window and everything shown are still made on the main thread, in their old order.
///
/// No data race: the other thread makes values only (an `AppDatabase`, which is `Sendable`; the rows; a URL and two
/// strings) into `Results`, and touches no main-actor state. The main thread reads `Results` only after
/// `DispatchWorkItem.wait()` has returned, which orders the work's writes before those reads (and lends the work the
/// waiting thread's priority). `pending` and the taken flags are main-actor state. The fonts go through
/// `DewFont.registerBundledFonts`, a `static let` the runtime makes once, whichever thread asks first: the main thread's
/// call waits for the other's. Nothing else writes the database before `AppServices` opens it at a launch, so the rows
/// read early are the rows it would read.
///
/// A step that fails here isn't kept: the main thread does it again in its old place and meets the error there (the
/// database alert), as before. Another data folder than the one read early (none at a launch today) is read in place too.
///
/// Starts after the framework's load because starting it earlier hung a stress run: this thread spun inside the
/// database's migration while the main thread waited in `takeLibrary` (the malloc zone switch above).
///
/// `DEW_LAUNCH_SERIAL=1`: nothing starts early; every step runs in its old place on the main thread.
enum LaunchPrefetch {
  /// The kill switch: `1` keeps the old serial launch.
  static let serialVariable = "DEW_LAUNCH_SERIAL"
  static var isSerial: Bool { ProcessInfo.processInfo.environment[serialVariable] == "1" }

  /// Written by the work item only, read only after it has finished.
  private final class Results: @unchecked Sendable {
    var database: AppDatabase?
    var rows: LibraryRows?
    var defaultBrowser: DefaultBrowserApp?
    var onboardingState: OnboardingStateStore.State?
    var suggestionMemory: SuggestionMemory?
    var extensionSettings: ExtensionSettings?
    var hasExtensionSettings = false
    var unpackedRecord: UnpackedExtensionsRecord?
  }

  private struct Pending {
    let dataDirectory: URL
    let databaseURL: URL
    let libraryWork: DispatchWorkItem
    let auxiliaryWork: DispatchWorkItem
    let browserWork: DispatchWorkItem?
    let results: Results
  }

  @MainActor private static var pending: Pending?
  /// Each work item can be waited for once only.
  @MainActor private static var libraryFinished = false
  @MainActor private static var auxiliaryFinished = false
  @MainActor private static var browserFinished = false
  @MainActor private static var libraryTaken = false
  @MainActor private static var auxiliaryCollected = false
  @MainActor private static var browserTaken = false
  /// The process's default malloc zone's name when the work started (nil: not started at this launch).
  @MainActor private(set) static var defaultZoneAtStart: String?

  /// Seeds the already-read `onboarding.json` state from `main.swift` so neither `LaunchPrefetch` nor `AppServices`
  /// reads `onboarding.json` from disk a second or third time during cold launch.
  @MainActor static func seedOnboardingState(_ state: OnboardingStateStore.State, for dataDirectory: URL) {
    cachedOnboardingState = (dataDirectory.standardizedFileURL, state)
  }

  /// The work's start for `EngineWiring.makeEngine`'s `afterFrameworkLoad`. Nil (the launch reads in place, serially): an
  /// engine-harness launch, which has no library, or a launch that doesn't own the profile's lock (`ProfileLock`
  /// unavailable). Without the lock only CefInitialize's own check (exit 24) stops a second copy, after the framework's
  /// load: the database's migrations must not have run in it by then, as in a serial launch.
  @MainActor static func starter(for options: LaunchOptions, ownsProfile: Bool,
                                 skipDefaultBrowser: Bool? = nil) -> (@MainActor () -> Void)? {
    if options.engineHarness || !ownsProfile { return nil }
    let dataDirectory = options.dataDirectory
    let skipBrowser = skipDefaultBrowser
      ?? (AppDelegate.isAutomatedRun || DevLaunch.skipsOnboarding()
          || (onboardingState(for: dataDirectory)?.completed
              ?? OnboardingStateStore(userDataDirectory: dataDirectory).load().completed))
    return { start(dataDirectory: dataDirectory, skipDefaultBrowser: skipBrowser) }
  }

  /// Starts the work on a background queue (once; not with `DEW_LAUNCH_SERIAL=1`). Only after the engine's framework is
  /// loaded (see above).
  @MainActor static func start(dataDirectory: URL, skipDefaultBrowser: Bool = false) {
    guard !isSerial, pending == nil else { return }
    defaultZoneAtStart = defaultZoneName()
    let databaseURL = AppServices.databaseURL(in: dataDirectory)
    let results = Results()
    let alreadyHasOnboarding = onboardingState(for: dataDirectory) != nil
    // `@Sendable`: not isolated to the main actor (whose runtime check would stop the app on this queue).
    // Bundled onboarding/recap fonts register lazily on first use (DewFont.display/pixel) and post-show so CoreText
    // never stalls `takeLibrary`.
    let libraryWork = DispatchWorkItem(qos: .userInitiated) { @Sendable in
      if let database = try? AppDatabase.open(at: databaseURL) {
        results.database = database
        results.rows = try? SessionStore.readLibraryRows(from: database)
      }
      if !alreadyHasOnboarding {
        results.onboardingState = OnboardingStateStore(userDataDirectory: dataDirectory).load()
      }
    }
    // Load auxiliary JSON stores in a separate parallel work item so `takeLibrary` unblocks immediately once SQLite
    // finishes instead of waiting on `suggestions.json` / `extensions.json` / `UnpackedExtensions` / `machineID`.
    let auxiliaryWork = DispatchWorkItem(qos: .userInitiated) { @Sendable in
      results.suggestionMemory = Suggestions.loadMemory(from: dataDirectory.appendingPathComponent("suggestions.json"))
      results.extensionSettings = JSONFileExtensionSettingsPersistence(url: dataDirectory.appendingPathComponent("extensions.json")).load()
      results.hasExtensionSettings = true
      results.unpackedRecord = UnpackedExtensionsStore(directory: dataDirectory.appendingPathComponent("UnpackedExtensions", isDirectory: true)).load()
      _ = DewBackendConfig.machineID()
    }
    let browserWork: DispatchWorkItem?
    if skipDefaultBrowser {
      browserWork = nil
      browserFinished = true
      browserTaken = true
    } else {
      browserWork = DispatchWorkItem(qos: .utility) { @Sendable in
        results.defaultBrowser = DefaultBrowserApp.current()
      }
    }
    pending = Pending(dataDirectory: dataDirectory, databaseURL: databaseURL, libraryWork: libraryWork,
                      auxiliaryWork: auxiliaryWork, browserWork: browserWork, results: results)
    DispatchQueue.global(qos: .userInitiated).async(execute: libraryWork)
    DispatchQueue.global(qos: .userInitiated).async(execute: auxiliaryWork)
    if let browserWork { DispatchQueue.global(qos: .utility).async(execute: browserWork) }
    // Probe hardware AV1 decode on its own background queue only when not yet cached for this exact hardware+OS
    // pair, avoiding unnecessary `dlopen(VideoToolbox)` framework mapping (~3-8 MB) on every launch.
    if YouTubeVideoCodec.cachedHardwareDecodesAV1 == nil {
      YouTubeVideoCodec.warmHardwareAV1Decode()
    }
    // Warm wallpaper store plist, Aerial manifest JSON, and ImageIO codecs off-main while CefInitialize runs so
    // `MaxGlassWallpaper.prewarm` hits warm caches instead of spending ~35 ms synchronously on the main thread.
    if LiquidGlass.isAvailable {
      DispatchQueue.global(qos: .userInitiated).async {
        MaxGlassDesktop.prefetchForLaunch()
      }
    }
  }

  @MainActor private static var cachedOnboardingState: (directory: URL, state: OnboardingStateStore.State)?
  @MainActor private static var cachedSuggestionMemory: (directory: URL, memory: SuggestionMemory)?
  @MainActor private static var cachedExtensionSettings: (directory: URL, settings: ExtensionSettings?)?
  @MainActor private static var cachedUnpackedRecord: (directory: URL, record: UnpackedExtensionsRecord)?

  /// The database opened early and the library's rows read from it, if they were for `databaseURL`; once. Nil: nothing
  /// started, already taken, another file, or the open failed (the caller opens and reads in place). `rows` nil: the read
  /// failed (the caller reads in place).
  @MainActor static func takeLibrary(for databaseURL: URL) -> (database: AppDatabase, rows: LibraryRows?)? {
    guard let pending, !libraryTaken else { return nil }
    libraryTaken = true
    if !libraryFinished {
      pending.libraryWork.wait()
      libraryFinished = true
    }
    let results = pending.results
    let dir = pending.dataDirectory.standardizedFileURL
    if let state = results.onboardingState {
      cachedOnboardingState = (dir, state)
    }
    defer {
      results.database = nil
      results.rows = nil
      results.onboardingState = nil
      releaseIfTaken()
    }
    guard pending.databaseURL.standardizedFileURL == databaseURL.standardizedFileURL else {
      results.database?.close()
      return nil
    }
    guard let database = results.database else { return nil }
    return (database, results.rows)
  }

  /// Waits once for the parallel auxiliary JSON prefetch (`suggestions.json`, `extensions.json`, `UnpackedExtensions`)
  /// and moves its results into the main-actor caches before releasing the work item.
  @MainActor private static func collectAuxiliaryIfNeeded() {
    guard let pending, !auxiliaryCollected else { return }
    auxiliaryCollected = true
    if !auxiliaryFinished {
      pending.auxiliaryWork.wait()
      auxiliaryFinished = true
    }
    let results = pending.results
    let dir = pending.dataDirectory.standardizedFileURL
    if let memory = results.suggestionMemory {
      cachedSuggestionMemory = (dir, memory)
    }
    if results.hasExtensionSettings {
      cachedExtensionSettings = (dir, results.extensionSettings)
    }
    if let unpacked = results.unpackedRecord {
      cachedUnpackedRecord = (dir, unpacked)
    }
    results.suggestionMemory = nil
    results.extensionSettings = nil
    results.unpackedRecord = nil
    releaseIfTaken()
  }

  /// Pre-loaded `onboarding.json` state for `dataDirectory`, if prefetched at launch (avoids repeated disk reads).
  @MainActor static func onboardingState(for dataDirectory: URL) -> OnboardingStateStore.State? {
    guard let cached = cachedOnboardingState, cached.directory == dataDirectory.standardizedFileURL else { return nil }
    return cached.state
  }

  /// Drops cached `onboarding.json` state once setup changes or switches accounts so future opens read fresh disk state.
  @MainActor static func clearOnboardingState() {
    cachedOnboardingState = nil
  }

  /// Consumes pre-loaded `suggestions.json` memory for `dataDirectory` once at launch.
  @MainActor static func takeSuggestionMemory(for dataDirectory: URL) -> SuggestionMemory? {
    collectAuxiliaryIfNeeded()
    guard let cached = cachedSuggestionMemory, cached.directory == dataDirectory.standardizedFileURL else { return nil }
    cachedSuggestionMemory = nil
    return cached.memory
  }

  /// Peeks pre-loaded `extensions.json` settings for `dataDirectory` (used by early launch script selection).
  @MainActor static func peekExtensionSettings(for dataDirectory: URL) -> (loaded: Bool, settings: ExtensionSettings?) {
    collectAuxiliaryIfNeeded()
    guard let cached = cachedExtensionSettings, cached.directory == dataDirectory.standardizedFileURL else { return (false, nil) }
    return (true, cached.settings)
  }

  /// Consumes pre-loaded `extensions.json` settings for `dataDirectory` once when `ExtensionsSystem` initializes.
  @MainActor static func takeExtensionSettings(for dataDirectory: URL) -> (loaded: Bool, settings: ExtensionSettings?) {
    collectAuxiliaryIfNeeded()
    guard let cached = cachedExtensionSettings, cached.directory == dataDirectory.standardizedFileURL else { return (false, nil) }
    cachedExtensionSettings = nil
    return (true, cached.settings)
  }

  /// Consumes pre-loaded `UnpackedExtensions/record.json` once when `ExtensionsSystem` initializes.
  @MainActor static func takeUnpackedRecord(for dataDirectory: URL) -> UnpackedExtensionsRecord? {
    collectAuxiliaryIfNeeded()
    guard let cached = cachedUnpackedRecord, cached.directory == dataDirectory.standardizedFileURL else { return nil }
    cachedUnpackedRecord = nil
    return cached.record
  }

  /// The default browser looked up early; once (nil: nothing started or already taken).
  @MainActor static func takeDefaultBrowser() -> DefaultBrowserApp? {
    guard let pending, !browserTaken, let browserWork = pending.browserWork else { return nil }
    browserTaken = true
    if !browserFinished {
      browserWork.wait()
      browserFinished = true
    }
    defer { releaseIfTaken() }
    return pending.results.defaultBrowser
  }

  /// True once CEF's PartitionAlloc malloc zone is installed as the default zone (always true before `main()` when the
  /// main executable links CEF via `-needed_framework`).
  nonisolated static var isPartitionAllocActive: Bool {
    defaultZoneName()?.localizedCaseInsensitiveContains("PartitionAlloc") == true
  }

  /// The process's default malloc zone's name: the first registered zone, which `malloc` and `malloc_default_zone()` use.
  nonisolated static func defaultZoneName() -> String? {
    var addresses: UnsafeMutablePointer<vm_address_t>?
    var count: UInt32 = 0
    guard malloc_get_all_zones(mach_task_self_, nil, &addresses, &count) == KERN_SUCCESS, count > 0, let addresses,
          let zone = UnsafeMutablePointer<malloc_zone_t>(bitPattern: UInt(addresses[0])),
          let name = malloc_get_zone_name(zone) else { return nil }
    return String(cString: name)
  }

  /// All work items taken: nothing is kept.
  @MainActor private static func releaseIfTaken() {
    if libraryTaken, auxiliaryCollected, browserTaken { pending = nil }
  }
}
