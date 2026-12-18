import AppKit
import DewCore
import Foundation
import os

/// Hindsight in the app: watches which page is in front of the person, and keeps the text of
/// the ones they read in `HindsightStore`, on this Mac. Off until the person turns it on; nothing of it runs while off
/// beyond reading its settings at launch.
@MainActor
final class HindsightService: HindsightControlling {
  private let log = Logger(subsystem: "com.dewbrowser.macos", category: "hindsight")

  let preferences: HindsightPreferences
  private unowned let services: AppServices
  private let keyStore: any HindsightKeyStore
  private let databaseURL: URL
  /// Open while Hindsight is on, and while it's off with a file still there (history's clears reach it).
  private(set) var store: HindsightStore?
  private var reading = HindsightReading()
  private var recordingSession: UUID?
  private var ticker: Timer?
  /// The keep period's daily look, hourly while watching, so it runs with Dew in the background too (`HindsightTicking.pruneCheckInterval`).
  private var pruneTimer: Timer?
  private var observers: [any NSObjectProtocol] = []
  /// Pages being read now, so one isn't read twice at once.
  private var inFlight: Set<UUID> = []

  /// How often the page in front is checked while Dew is the active app.
  static let tickInterval: TimeInterval = 2
  /// The kill switch: the tick runs while Dew isn't the active app too, as it did before (`HindsightTicking`).
  static let tickAlways = ProcessInfo.processInfo.environment["DEW_HINDSIGHT_TICK_ALWAYS"] == "1"

  /// What the last keeps cost, for the measurement spec and logs (no titles or addresses).
  struct Cost: Equatable {
    var milliseconds: Double
    var characters: Int
    var kept: HindsightStore.Kept?
    var skipped: HindsightRules.Skip?
  }
  private(set) var recentCosts: [Cost] = []

  private let defaults: UserDefaults
  private let dataDirectory: URL

  init(services: AppServices, defaults: UserDefaults, dataDirectory: URL, keyStore: any HindsightKeyStore) {
    self.services = services
    self.defaults = defaults
    self.dataDirectory = dataDirectory
    preferences = HindsightPreferences(defaults: defaults)
    self.keyStore = keyStore
    databaseURL = dataDirectory.appendingPathComponent(HindsightDatabase.fileName)
    // Made before the backend starts (`AppDelegate`): history's link to the store is set now, so a synced clear that
    // arrives while the store opens waits for it.
    if isOn || FileManager.default.fileExists(atPath: databaseURL.path) { openStore() }
    // History's Remove and clears hold back the pages they took, as Forget this page does.
    services.history.hindsightLink.setDidForget { [weak self] urls in
      Task { @MainActor in
        self?.holdBack(urls)
        self?.noteForgot()
      }
    }
  }

  /// The key store a profile uses: the Keychain for the shipped app, a file in the profile for dev copies and test runs
  /// (which keep nothing in the Keychain, as `BackendWiring.tokenStore` decides).
  static func keyStore(options: LaunchOptions, dataDirectory: URL) -> any HindsightKeyStore {
    if AppDelegate.isAutomatedRun || options.dewAPIBase != nil || !LaunchOptions.isProductionIdentity {
      return FileHindsightKeyStore(url: dataDirectory.appendingPathComponent("hindsight.key"))
    }
    let profileKey = options.userDataDirectory.map(AppDelegate.defaultsSuiteName(forProfile:)) ?? LaunchOptions.productionBundleIdentifier
    return KeychainHindsightKeyStore(profileKey: profileKey)
  }

  var isOn: Bool { preferences.settings.isOn }
  /// `start` ran (E2E: at a launch, after the window's first frame).
  private(set) var started = false

  // MARK: On and off

  /// At launch: starts watching when Hindsight is on (the store is opening since `init`; the keep period runs once it's
  /// open); while it's off, counts toward the offer.
  func start() {
    started = true
    status.lockedCopies = HindsightOpening.lockedCopies(in: dataDirectory)
    if isOn { startWatching() } else { startOfferClock() }
  }

  // MARK: The offer (after an hour of use, once)

  /// Dew in front this long, summed over launches, before Hindsight is offered.
  static let offerAfter: TimeInterval = 3600
  static let offerUseKey = "hindsightOfferUse"
  static let offeredKey = "hindsightOffered"
  static let offerToastID = "hindsight-offer"
  /// Where the offer shows (the front window's toasts), set by the app.
  var postToast: ((Toast) -> Void)?
  var dismissToast: ((Toast.ID) -> Void)?
  /// Tips' arbiter (`HintSystem.mayShowOtherTeaching`): the offer waits while a tour, a hint or a quiet moment (typing,
  /// a modal, a private page, a video) has the stage, and is counted there once it shows. Nil: nobody to ask.
  var mayOffer: (() -> Bool)?
  var didOffer: (() -> Void)?
  private var offerTimer: Timer?
  private var offerActiveSince: CFTimeInterval?
  private var offerObservers: [any NSObjectProtocol] = []
  private var offerWorkspaceObservers: [any NSObjectProtocol] = []

  private func startOfferClock() {
    guard offerObservers.isEmpty, !defaults.bool(forKey: Self.offeredKey), !AppDelegate.isAutomatedRun else { return }
    let center = NotificationCenter.default
    offerObservers = [
      center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.armOfferForActiveSession() }
      },
      center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.flushOfferActiveSession() }
      },
    ]
    let workspace = NSWorkspace.shared.notificationCenter
    offerWorkspaceObservers = [
      workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.flushOfferActiveSession() }
      },
      workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { if NSApp.isActive { self?.armOfferForActiveSession() } }
      },
    ]
    if NSApp.isActive { armOfferForActiveSession() }
  }

  private func armOfferForActiveSession() {
    if offerActiveSince != nil { flushOfferActiveSession() }
    guard !isOn, !defaults.bool(forKey: Self.offeredKey) else { stopOfferClock(); return }
    let used = defaults.double(forKey: Self.offerUseKey)
    if used >= Self.offerAfter {
      stopOfferClock()
      showOffer()
      return
    }
    offerActiveSince = CACurrentMediaTime()
    offerTimer?.invalidate()
    let remaining = max(1, Self.offerAfter - used)
    let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.flushOfferActiveSession()
        if NSApp.isActive, !self.isOn, !self.defaults.bool(forKey: Self.offeredKey) {
          self.armOfferForActiveSession()
        }
      }
    }
    timer.tolerance = min(30, remaining * 0.1)
    RunLoop.main.add(timer, forMode: .common)
    offerTimer = timer
  }

  private func flushOfferActiveSession() {
    offerTimer?.invalidate()
    offerTimer = nil
    guard let since = offerActiveSince else { return }
    offerActiveSince = nil
    let elapsed = max(0, CACurrentMediaTime() - since)
    if elapsed > 0 { recordOfferUse(elapsed) }
  }

  private func stopOfferClock() {
    offerTimer?.invalidate()
    offerTimer = nil
    offerActiveSince = nil
    offerObservers.forEach(NotificationCenter.default.removeObserver)
    offerObservers = []
    offerWorkspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    offerWorkspaceObservers = []
  }

  private func recordOfferUse(_ seconds: TimeInterval) {
    guard !isOn else { return }
    let used = defaults.double(forKey: Self.offerUseKey) + seconds
    defaults.set(used, forKey: Self.offerUseKey)
    guard used >= Self.offerAfter else { return }
    // Not the moment (Tips' arbiter says so): asked again in a minute.
    guard showOffer() else { return }
    stopOfferClock()
  }

  /// The one-time card: what Hindsight does, Turn on or Not now. Either answer ends it for good; Settings › AI keeps
  /// the switch.
  /// False: it is still owed, and this isn't the moment for it.
  @discardableResult
  func showOffer() -> Bool {
    guard !isOn, !defaults.bool(forKey: Self.offeredKey), services.preferences.enableNudges else { return true }
    guard mayOffer?() != false else { return false }
    defaults.set(true, forKey: Self.offeredKey)
    didOffer?()
    let id = Self.offerToastID
    postToast?(Toast(id: id, title: "Find pages by what they said",
                     text: "Hindsight keeps the text of pages you read, on this Mac. Never private pages, passwords or mail.",
                     icon: "text.magnifyingglass", sticky: true, showsDismissButton: true,
                     action: .init(title: "Turn on", plain: true) { [weak self] in self?.turnOnFromOffer() },
                     secondaryAction: .init(title: "Not now", plain: true) { [weak self] in self?.dismissToast?(id) }))
    return true
  }

  /// E2E: keeps `tab`'s page now, as if it were due, every rule applying.
  func keepNowForTests(_ tab: BrowserTab) async {
    guard let url = tab.url, let session = currentRecordingSession() else { return }
    await keep(HindsightReading.Due(tabID: tab.id, url: url), session: session)
  }

  /// E2E: the offer as if never shown.
  func resetOfferForTests() { defaults.removeObject(forKey: Self.offeredKey) }

  /// History's keys as the active window's hints show them; nil when it has none.
  private var historyKeys: String? { services.windows.active?.glyphs(.lazySearchHistory) }

  private func turnOnFromOffer() {
    turnOn()
    postToast?(Toast(title: "Hindsight is on", text: "Search a page's words in \(ShortcutSentences.history(keys: historyKeys)). Settings › AI has the rest.",
                     icon: "text.magnifyingglass", iconColorRole: .success))
  }

  /// Turns Hindsight on: makes its key and file if needed, and starts watching.
  func turnOn() {
    stopOfferClock()
    defaults.set(true, forKey: Self.offeredKey)
    preferences.settings.isOn = true
    openStore()
    startWatching()
  }

  /// Turns it off: nothing more is kept, and what was kept goes, with its key (Settings asks first).
  func turnOff() async {
    preferences.settings.isOn = false
    stopWatching()
    await deleteEverything()
  }

  /// Delete everything: the file, any set-aside copies, and the key. A new key comes when Hindsight is next on.
  func deleteEverything() async {
    let store = await openedStore()
    self.store = nil
    opening = nil
    services.history.setHindsight(nil)
    try? await store?.forgetAll()
    for file in HindsightDatabase.files(at: databaseURL) { try? FileManager.default.removeItem(at: file) }
    try? FileManager.default.removeItem(at: pendingURL)
    deleteLockedCopies()
    keyStore.delete()
    noteForgot()
    if isOn { openStore() }
  }

  /// A new keep period (nil: Dew's default): applied at once to what's kept.
  func setKeepMonths(_ months: Int?) {
    preferences.settings.keepMonths = months
    prune()
  }

  func setAlsoKeep(_ kind: HindsightCategory, _ keep: Bool) {
    if keep { preferences.settings.alsoKeep.insert(kind) } else { preferences.settings.alsoKeep.remove(kind) }
  }

  /// Pages kept, and the bytes of the file (with its WAL) on disk.
  func usage() async -> (pages: Int, bytes: Int) {
    guard let store = await openedStore() else { return (0, 0) }
    let pages = (try? await store.stats().pages) ?? 0
    let bytes = HindsightDatabase.files(at: databaseURL).reduce(0) {
      $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0)
    }
    return (pages, bytes)
  }

  func search(_ text: String, limit: Int) async -> [HindsightHit] {
    guard isOn, let store = await openedStore() else { return [] }
    // Lazy Search and History: pages with any of the words fill in after the ones with every word.
    return (try? await store.search(HindsightSearch(text, limit: limit, anyWord: true))) ?? []
  }

  // MARK: Forgetting, pausing, what was kept, export

  // The person's forgets go through history's link to the store, as history's own clears do: while the store can't open
  // (its key can't be reached) they wait in `hindsight-pending.json` and are applied as it opens, rather than being
  // dropped.

  @discardableResult
  func forget(urls: [URL]) async -> HindsightForgot {
    holdBack(Set(urls))
    let forgot = await services.history.hindsightLink.forgetting(.urls(urls.map(\.absoluteString)))
    noteForgot()
    return forgot.waited ? .waiting : .forgot(forgot.removed.count)
  }

  @discardableResult
  func forget(since: Date) async -> HindsightForgot {
    // Waiting, it reaches up to when the store opens: nothing is kept until then.
    let forgot = await services.history.hindsightLink.forgetting(.range(from: since, until: nil))
    holdBack(forgot.removed.urls)
    noteForgot()
    return forgot.waited ? .waiting : .forgot(forgot.removed.count)
  }

  @discardableResult
  func exclude(siteOf url: URL) async -> HindsightForgot {
    guard let site = AgentSite.site(of: url) else { return .forgot(0) }
    preferences.settings.excludedSites.insert(site)
    // Not open (its key can't be reached): the store forgets the sites it skips as it opens (`openStore`).
    guard let store = await openedStore() else { return .waiting }
    let removed = (try? await store.forget(sites: [site])) ?? HindsightStore.Removed()
    noteForgot()
    return .forgot(removed.count)
  }

  /// Open pages at a forgotten address that aren't kept again until they move to another one: Forget this page on the
  /// page in front would otherwise bring it back within the minute.
  private var heldBack: [UUID: URL] = [:]

  private func holdBack(_ urls: Set<URL>) {
    guard !urls.isEmpty else { return }
    for workspace in services.library.workspaces {
      for tab in workspace.tabs { if let url = tab.url, urls.contains(url) { heldBack[tab.id] = url } }
    }
    for tab in services.miniWindows.tabs { if let url = tab.url, urls.contains(url) { heldBack[tab.id] = url } }
  }

  func include(site: String) { preferences.settings.excludedSites.remove(site) }

  func pause(until: Date?) {
    preferences.settings.pausedUntil = until
    // Paused: what's read meanwhile doesn't count toward a later keep either.
    if until != nil { reading = HindsightReading() }
  }

  /// When Hindsight last kept each of these pages, for those it holds (Organize's sheet notes it, on this Mac only).
  /// Empty while it's off or its store isn't open.
  func lastKept(urls: [URL]) async -> [URL: Date] {
    guard isOn, let store = await openedStore() else { return [:] }
    return (try? await store.lastKept(for: urls)) ?? [:]
  }

  /// "What Hindsight kept" of a page: its latest version, read-only, with Forget.
  func showKept(url: URL) async -> Bool {
    guard let store, let id = try? await store.latest(for: url), let page = try? await store.read(id) else { return false }
    HindsightKeptPanel.show(page) { [weak self] in
      Task { await self?.forget(urls: [url]) }
    }
    return true
  }

  /// Posted once something Hindsight kept was forgotten (a page, a range, a site, the keep period, history's clears,
  /// everything): Dew Agent's "From what you read" checks its rows again.
  static let didForget = Notification.Name("HindsightService.didForget")

  private func noteForgot() { NotificationCenter.default.post(name: Self.didForget, object: self) }

  /// Which of these kept versions are still there (Dew Agent's "From what you read" quotes only those). None while
  /// Hindsight is off, since turning it off deletes what it kept; nil while it's on but its store isn't open.
  func kept(ids: [String]) async -> Set<String>? {
    guard let store = await openedStore() else { return isOn ? nil : [] }
    return try? await store.kept(ids)
  }

  /// Export as Markdown: a folder the person picks gets a file per kept page.
  func exportMarkdown() {
    guard let store else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = "Export"
    panel.message = "Dew writes a Markdown file for each page Hindsight kept."
    guard panel.runModal() == .OK, let folder = panel.url else { return }
    let target = folder.appendingPathComponent("Hindsight", isDirectory: true)
    // Off the main thread, a batch of pages at a time (a year of reading is tens of thousands).
    Task { [weak self] in
      let done = await Task.detached(priority: .utility) { () -> Int in
        var exporter = HindsightExport.Writer(folder: target)
        var written = 0
        var offset = 0
        while true {
          let batch = (try? await store.latestPages(limit: 200, offset: offset)) ?? []
          if batch.isEmpty { break }
          written += (try? exporter.write(batch)) ?? 0
          offset += batch.count
        }
        return written
      }.value
      self?.postToast?(Toast(title: done == 1 ? "Exported 1 page" : "Exported \(done) pages", text: target.path,
                             icon: "square.and.arrow.up", iconColorRole: .success,
                             action: .init(title: "Show in Finder", plain: true) { NSWorkspace.shared.activateFileViewerSelecting([target]) }))
    }
  }

  /// How many pages a keep period would delete text of now (Settings asks before a shorter one does).
  func wouldDelete(keepMonths: Int?) async -> Int {
    var settings = preferences.settings
    settings.keepMonths = keepMonths
    guard let store = await openedStore(), let cutoff = settings.cutoff(now: Date()) else { return 0 }
    return (try? await store.count(before: cutoff)) ?? 0
  }

  /// The store being opened (the key, the file, its index), off the main thread.
  private var opening: Task<HindsightStore?, Never>?

  /// What Settings shows: why the key couldn't be had (nothing is kept meanwhile, history's clears wait for the store,
  /// `HindsightLink`) and the set-aside copies.
  let status = HindsightStatus()
  private var retryObserver: (any NSObjectProtocol)?

  /// History's clears that waited while the store couldn't open.
  private var pendingURL: URL { databaseURL.deletingLastPathComponent().appendingPathComponent("hindsight-pending.json") }

  /// Opens the store off the main thread; history's link points at it at once.
  /// `allowingUI`: the Keychain may ask (launch, turning on, Try again); Dew's own retries never show its dialog.
  private func openStore(allowingUI: Bool = true) {
    guard store == nil, opening == nil else { return }
    let keyStore = self.keyStore
    let url = databaseURL
    let pending = pendingURL
    let link = services.history.hindsightLink
    let log = self.log
    let failure = KeyFailure()
    // Sites the person said not to keep while the store couldn't open: what it kept of them goes as it opens.
    let skipped = Array(preferences.settings.excludedSites)
    let task = Task.detached(priority: .utility) { () -> HindsightStore? in
      // Locked before the read: a cancel then is of the unlock dialog (`HindsightKeyProblem`).
      let wasLocked = !keyStore.isUnlocked
      do {
        // A file no key opens is set aside, never deleted (`HindsightOpening`).
        let store = try HindsightOpening.open(at: url, keyStore: keyStore, pending: pending, allowingUI: allowingUI)
        await HindsightLink.applyPending(in: pending, to: store)
        _ = try? await store.forget(sites: skipped)
        return store
      } catch {
        log.error("Hindsight couldn't open: \(String(describing: error), privacy: .public)")
        if case HindsightKeyFailure.keychain(let status) = error { failure.set(status, wasLocked: wasLocked) }
        // Before the task ends, so a clear waiting on it finds the link waiting and keeps the clear for later.
        link.setWaiting(file: pending)
        return nil
      }
    }
    opening = task
    link.set(task)
    Task { @MainActor [weak self] in
      let store = await task.value
      guard let self, self.opening == task else { return }
      self.store = store
      self.opening = nil
      self.status.keyProblem = store == nil ? failure.value.map { HindsightKeyProblem(status: $0.status, keychainWasLocked: $0.wasLocked) } : nil
      self.status.lockedCopies = self.lockedCopies()
      self.retryWhenActive(self.status.keyProblem != nil)
      if store != nil { self.tidyWhenInactive() }
      if store != nil, self.isOn { self.prune() }
    }
  }

  private var tidyObserver: (any NSObjectProtocol)?

  /// The index is rewritten without what was forgotten while Dew isn't the active app, at most daily
  /// (`HindsightStore.tidyIfDue`).
  private func tidyWhenInactive() {
    guard tidyObserver == nil else { return }
    tidyObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) {
      [weak self] _ in
      MainActor.assumeIsolated {
        guard let store = self?.store else { return }
        Task.detached(priority: .background) { _ = try? await store.tidyIfDue() }
      }
    }
  }

  private func retryWhenActive(_ retry: Bool) {
    if !retry {
      retryObserver.map(NotificationCenter.default.removeObserver)
      retryObserver = nil
      return
    }
    guard retryObserver == nil else { return }
    retryObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) {
      [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.isOn || FileManager.default.fileExists(atPath: self.databaseURL.path),
              self.status.keyProblem?.retriesQuietly(keychainUnlocked: self.keyStore.isUnlocked) == true else { return }
        self.openStore(allowingUI: false)
      }
    }
  }

  /// The E2E spec's view of the "Can't reach its key" row.
  func setKeyProblemForTests(_ problem: HindsightKeyProblem?) {
    status.keyProblem = problem
    status.lockedCopies = lockedCopies()
  }

  /// Settings' Try again: the Keychain may ask this time.
  func retryKey() { openStore(allowingUI: true) }

  /// Copies set aside because no key opened them (Settings offers to delete them).
  func lockedCopies() -> [HindsightOpening.LockedCopy] {
    HindsightOpening.lockedCopies(in: databaseURL.deletingLastPathComponent())
  }

  func deleteLockedCopies() {
    HindsightOpening.deleteLockedCopies(in: databaseURL.deletingLastPathComponent())
    status.lockedCopies = lockedCopies()
  }

  /// The store, once open (waiting for it while it opens).
  func openedStore() async -> HindsightStore? {
    if let store { return store }
    return await opening?.value
  }

  /// The keep period over what's kept now (once open at launch, when it changes, and once a day while Dew runs).
  func prune() {
    guard let cutoff = preferences.settings.cutoff(now: Date()) else { return }
    Task {
      guard let store = await openedStore(), let pruned = try? await store.prune(before: cutoff), pruned > 0 else { return }
      noteForgot()
    }
  }

  // MARK: Watching

  private func startWatching() {
    guard observers.isEmpty else { return }
    let center = NotificationCenter.default
    for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification, NSApplication.didHideNotification,
                 NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didChangeOcclusionStateNotification,
                 NSWindow.didMiniaturizeNotification] {
      observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          // Coming forward: the check at once (what's in front starts counting now), then the tick again.
          self?.check()
          self?.updateTicker()
        }
      })
    }
    updateTicker()
    // The keep period doesn't wait for Dew to come forward: its daily prune is looked at hourly while watching (the tick is off in the background).
    let pruneTimer = Timer(timeInterval: HindsightTicking.pruneCheckInterval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.pruneDaily?(Date()) }
    }
    pruneTimer.tolerance = HindsightTicking.pruneCheckInterval / 6
    RunLoop.main.add(pruneTimer, forMode: .common)
    self.pruneTimer = pruneTimer
    var lastPrune = Date()
    pruneDaily = { [weak self] now in
      guard now.timeIntervalSince(lastPrune) > 86_400 else { return }
      lastPrune = now
      self?.prune()
    }
    check()
  }

  private var pruneDaily: ((Date) -> Void)?

  /// The 2 s tick runs only while Dew is the active app (`HindsightTicking`): no page is in front of the person
  /// otherwise (`BrowserWindows.frontPage`), so a tick then reads nothing and keeps nothing.
  private func updateTicker() {
    let runs = HindsightTicking.runs(appActive: NSApp.isActive, always: Self.tickAlways)
    if runs, ticker == nil {
      let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.check() }
      }
      timer.tolerance = 0.5
      RunLoop.main.add(timer, forMode: .common)
      ticker = timer
    } else if !runs, let ticker {
      ticker.invalidate()
      self.ticker = nil
    }
  }

  private func stopWatching() {
    ticker?.invalidate()
    ticker = nil
    pruneTimer?.invalidate()
    pruneTimer = nil
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    _ = reading.setFront(nil, url: nil, at: Date())
    reading = HindsightReading()
  }

  func stop() {
    flushOfferActiveSession()
    stopWatching()
    stopOfferClock()
  }

  /// A page moved to another address (`TabRuntime.onVisitRecorded`).
  func navigated(tabID: UUID) {
    guard isOn, let session = currentRecordingSession(),
          let tab = services.library.tab(withID: tabID), let url = tab.url else { return }
    if heldBack[tabID] != url { heldBack[tabID] = nil }
    keep(reading.navigated(tabID, to: url, at: Date()), session: session)
  }

  /// Which page is in front now, and what's due.
  func check() {
    guard isOn else { return }
    let now = Date()
    pruneDaily?(now)
    guard let session = currentRecordingSession() else { return }
    let tab = services.windows.frontPage()
    keep(reading.setFront(tab?.id, url: tab?.url, at: now, paused: preferences.settings.isPaused(now: now)), session: session)
  }

  private func currentRecordingSession() -> UUID? {
    let session = services.history.recording.session
    if recordingSession != session {
      reading = HindsightReading()
      recordingSession = session
    }
    return session
  }

  // MARK: Keeping

  private func keep(_ due: [HindsightReading.Due], session: UUID) {
    for item in due { Task { await keep(item, session: session) } }
  }

  /// Reads a page that's due and keeps it, if every rule allows.
  private func keep(_ due: HindsightReading.Due, session: UUID) async {
    let recording = services.history.recording
    guard recording.session == session, let store, !inFlight.contains(due.tabID), let tab = services.library.tab(withID: due.tabID), tab.url == due.url,
          heldBack[due.tabID] != due.url else { return }
    let started = Date()
    // Private pages, incognito workspaces, and a shared favorite while a private workspace is current (`dewAgentIsOff`).
    let skip = HindsightRules.skip(url: tab.url, settings: preferences.settings, isPrivate: services.runtime.dewAgentIsOff(on: tab) || tab.isPrivatePage,
                                   agent: isAgentPage(tab))
    if let skip { return note(Cost(milliseconds: 0, characters: 0, kept: nil, skipped: skip)) }
    guard let browser = services.runtime.browser(for: tab), !browser.state.isLoading else {
      reading.postpone(due.tabID)
      return
    }
    inFlight.insert(due.tabID)
    defer { inFlight.remove(due.tabID) }
    guard let read = await Self.read(browser) else { return }
    // Still the same page, and still not an agent's (it may have started while the page was read).
    guard recording.session == session, tab.url == due.url, !isAgentPage(tab) else { return }
    if let skip = HindsightRules.skip(sensitiveField: read.sensitive, characters: read.text.count) {
      return note(Cost(milliseconds: Date().timeIntervalSince(started) * 1000, characters: read.text.count, kept: nil, skipped: skip))
    }
    let page = HindsightPage(url: due.url, title: read.title.isEmpty ? (tab.title ?? "") : read.title, text: read.text, capturedAt: Date(),
                             hiddenBytes: read.hiddenBytes)
    let kept = try? await store.keep(page, shouldRecord: { recording.session == session })
    note(Cost(milliseconds: Date().timeIntervalSince(started) * 1000, characters: read.text.count, kept: kept, skipped: nil))
  }

  private func note(_ cost: Cost) {
    recentCosts.append(cost)
    if recentCosts.count > 200 { recentCosts.removeFirst(recentCosts.count - 200) }
  }

  /// An agent's session workspace, or a page an agent is acting on: an agent's reading isn't the person's.
  private func isAgentPage(_ tab: BrowserTab) -> Bool {
    AppExtras.appChat?.isAgentPage(tab, dataDirectory: services.dataDirectory) ?? false
  }

  struct Read {
    var title: String
    var text: String
    var hiddenBytes: Int
    var sensitive: Bool
  }

  /// The page's visible main text as `dew text --markdown` reads it (`DewCommands.pageReadScript`), in an isolated
  /// world the page's own scripts can't see or change, and whether a password, card or one-time-code field shows.
  static func read(_ browser: any BrowserHandle) async -> Read? {
    let options = #"{"format":"markdown","all":false,"full":false,"selector":null}"#
    let script = """
      (() => {
        const shows = (e) => { const r = e.getClientRects(); return r.length > 0 && r[0].width > 0 && r[0].height > 0 &&
          getComputedStyle(e).visibility !== 'hidden'; };
        const FIELDS = 'input[type=password], input[autocomplete^="cc-"], input[autocomplete="one-time-code"]';
        // Card fields in a payment provider's frame (Stripe, Braintree, Adyen, PayPal, Square, Checkout.com, Recurly),
        // which the page itself can't see into.
        const PAY = 'iframe[src*="js.stripe.com"], iframe[src*="stripe.network"], iframe[name^="__privateStripeFrame"], ' +
          'iframe[src*="braintreegateway.com"], iframe[src*="braintree-api.com"], iframe[src*="adyen.com"], iframe[src*="checkoutshopper"], ' +
          'iframe[src*="paypal.com/sdk"], iframe[src*="paypalobjects.com"], iframe[src*="squarecdn.com"], iframe[src*="squareup.com"], ' +
          'iframe[src*="checkout.com"], iframe[src*="recurly.com"]';
        const inDocument = (doc) => Array.prototype.some.call(doc.querySelectorAll(FIELDS), shows) ||
          Array.prototype.some.call(doc.querySelectorAll(PAY), shows);
        let sensitive = inDocument(document);
        // Frames of the page's own origin are looked into too (a cross-origin one can't be, and throws or gives null).
        for (const frame of document.querySelectorAll('iframe')) {
          if (sensitive) break;
          try { const doc = frame.contentDocument; if (doc && shows(frame)) sensitive = inDocument(doc); } catch (e) {}
        }
        if (sensitive) return { sensitive: true };
        const read = \(DewCommands.pageReadScript)(\(options));
        return { sensitive: false, read };
      })()
      """
    do {
      let tree = DewCommands.object(try await browser.devToolsMethod("Page.getFrameTree", params: [:]))
      guard let frame = ((tree["frameTree"] as? [String: Any])?["frame"] as? [String: Any])?["id"] as? String else { return nil }
      let world = DewCommands.object(try await browser.devToolsMethod("Page.createIsolatedWorld", params: ["frameId": frame, "worldName": "dew-hindsight"]))
      guard let context = (world["executionContextId"] as? NSNumber)?.intValue else { return nil }
      let answer = DewCommands.object(try await browser.devToolsMethod("Runtime.evaluate", params: [
        "expression": script, "contextId": context, "returnByValue": true,
      ]))
      guard answer["exceptionDetails"] == nil, let value = (answer["result"] as? [String: Any])?["value"] as? [String: Any] else { return nil }
      if value["sensitive"] as? Bool == true { return Read(title: "", text: "", hiddenBytes: 0, sensitive: true) }
      guard let result = value["read"] as? [String: Any], result["error"] == nil else { return nil }
      let hidden = result["hidden"] as? [String: Any] ?? [:]
      return Read(title: result["title"] as? String ?? "", text: result["text"] as? String ?? "", hiddenBytes: hidden["bytes"] as? Int ?? 0,
                  sensitive: false)
    } catch {
      return nil
    }
  }
}

/// Set from the opening task when the Keychain didn't give the key: what it answered.
private final class KeyFailure: @unchecked Sendable {
  private let lock = NSLock()
  private var answer: (status: OSStatus, wasLocked: Bool)?
  func set(_ status: OSStatus, wasLocked: Bool) { lock.withLock { answer = (status, wasLocked) } }
  var value: (status: OSStatus, wasLocked: Bool)? { lock.withLock { answer } }
}
