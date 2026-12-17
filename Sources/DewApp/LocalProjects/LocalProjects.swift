import AppKit
import DewCore
import Observation

/// "This page's project": for a page served from this Mac, which folder serves it, read off the main thread when the
/// page loads, cached by address, and remembered so the refused page can name it. Shared by every window. Nothing is
/// read with Settings' "Show the project behind local pages" off, and turning it off forgets everything kept. Dev
/// servers are pages' business here, never Agents threads.
@MainActor
@Observable
final class LocalProjects {
  typealias State = LocalProjectState
  typealias Found = LocalProjectFound

  /// Another local page served from the same project (its API, its Storybook).
  struct OtherPage: Equatable, Identifiable, Sendable {
    var url: URL
    var label: String
    var tool: String
    var id: String { url.absoluteString }
  }

  private(set) var states: [String: State] = [:]
  /// By project folder, filled when its card opens.
  private(set) var otherPages: [String: [OtherPage]] = [:]
  /// A card to open again once Dew is active: macOS's prompt for a guarded folder closed it, and the folder has been read
  /// (or refused) since. The page's project button opens it and takes the request (`tookReopen`).
  struct Reopen: Equatable {
    var tab: UUID
    /// What was asked about: the card opens again only while the page still shows that address and that folder.
    var address: String
    var folder: String
    var id = UUID()
  }
  private(set) var reopenCard: Reopen?
  /// Guarded folders whose first read has taken long enough that macOS is likely asking (`askingAfter`): the card says
  /// so. A read that's over at once (macOS allowed the place before, a relisted folder) shows nothing.
  private(set) var askingShown: Set<String> = []

  @ObservationIgnored let memory: LocalPortMemory
  /// The dev servers Dew runs for these projects.
  @ObservationIgnored let servers: DevServers
  /// What Start would run, by address, read when a remembered project isn't running (nil: no Start, Open in Terminal).
  private(set) var startPlans: [String: DevServerPlan] = [:]
  @ObservationIgnored private var planTasks: [String: Task<Void, Never>] = [:]
  /// Errors on watched projects' pages.
  @ObservationIgnored let errors: LocalPageErrorWatch
  @ObservationIgnored private let table: ListeningTable
  @ObservationIgnored private let files: ProjectFiles
  @ObservationIgnored private let preferences: Preferences
  @ObservationIgnored private let library: BrowserLibrary
  @ObservationIgnored private weak var runtime: TabRuntime?
  @ObservationIgnored private var looks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private var lookStarted: [String: Date] = [:]
  /// Which look's answer counts, by address: a newer look (or a refused load) makes an older answer stale.
  @ObservationIgnored private var lookGeneration: [String: Int] = [:]
  @ObservationIgnored private var lastLook: [String: Date] = [:]
  @ObservationIgnored private var otherPagesTask: Task<Void, Never>?
  /// Guarded folders read for the first time from a card, by folder: the page whose card asked.
  /// Guarded folders being read for the first time from a card, until their address's look settles (`GuardedFirstReads`).
  @ObservationIgnored private var firstReads = GuardedFirstReads()
  /// A read longer than this is taken for macOS asking.
  static let askingAfter: Duration = .milliseconds(400)
  /// A reopen waiting this long is dropped: the person has moved on.
  static let reopenFor: TimeInterval = 5
  @ObservationIgnored private var activeObserver: NSObjectProtocol?
  /// The refused page's port checks made (`ErrorPageView`), counted for tests: none with the switch off.
  @ObservationIgnored var portChecks = 0
  @ObservationIgnored private var installed = false
  /// Changed-file counts by folder, for 30 s: a page that reloads on every save doesn't run git each time.
  @ObservationIgnored private let changedCounts = ChangedCounts()
  /// A look again within this is answered from what's kept (an SPA's loads, several pages of one server).
  static let freshFor: TimeInterval = 3
  /// A look with no answer after this is given up: the next one starts afresh.
  static let stuckAfter: TimeInterval = 15
  /// Every look and process read, one at a time, off the shared pool (`lsof` and git block while they run).
  nonisolated static let queue = LookQueue()

  init(defaults: UserDefaults, preferences: Preferences, library: BrowserLibrary, runtime: TabRuntime,
       table: ListeningTable = SystemListeningTable(), files: ProjectFiles = DiskProjectFiles()) {
    memory = LocalPortMemory(defaults: defaults)
    servers = DevServers(defaults: defaults, preferences: preferences)
    errors = LocalPageErrorWatch(defaults: defaults, runtime: runtime, library: library)
    self.preferences = preferences
    self.library = library
    self.runtime = runtime
    self.table = table
    self.files = files
  }

  var isOn: Bool { preferences.localProjects }

  /// Hooks into page loads (chained with the hooks already set), then looks at the local pages already loaded.
  func install() {
    guard !installed, let runtime else { return }
    installed = true
    servers.adoptKept()
    let loaded = runtime.onDocumentLoaded
    runtime.onDocumentLoaded = { [weak self] id in
      loaded?(id)
      self?.documentLoaded(id)
    }
    for tab in library.allTabs where tab.isLoaded { pageLoaded(tab) }
  }

  /// The page's local address and what Dew knows of it (nil: not a local page, or the switch is off).
  func state(for url: URL?) -> (address: LocalAddress, state: State)? {
    guard isOn, let address = LocalAddress(url) else { return nil }
    return (address, states[address.key] ?? .looking)
  }

  func found(for url: URL?) -> Found? {
    guard case .found(let found)? = state(for: url)?.state else { return nil }
    return found
  }

  /// The project that last served `url`'s address, for the refused page.
  func remembered(for url: URL?) -> RememberedProject? {
    guard isOn, let address = LocalAddress(url) else { return nil }
    return memory.project(for: address)
  }

  /// A refused local page's card, as `ErrorPageView` draws it in place of Dew's usual one (its server isn't running):
  /// its title and text, the project's command and folder, and the server button it shows (as `ErrorPageView` picks it:
  /// the server Dew started, else Start); nil for any other failure, or with the switch off.
  func refusedCard(_ error: LoadError, pageURL: URL?) -> LocalProjectCopy.Refused? {
    let url = error.failedURL ?? pageURL
    guard error.code == ErrorPageContent.NetError.connectionRefused, isOn, let address = LocalAddress(url) else { return nil }
    var card = LocalProjectCopy.refused(address, remembered: remembered(for: url))
    if let run = serverRun(for: url) {
      card.server = run.isRunning ? .running : .ended
    } else if startPlan(for: url) != nil {
      card.server = .start
    }
    return card
  }

  // MARK: Looking

  private func documentLoaded(_ id: UUID) {
    guard let tab = library.tab(withID: id) else { return }
    pageLoaded(tab)
  }

  private func pageLoaded(_ tab: BrowserTab) {
    guard isOn, let address = LocalAddress(tab.url) else {
      if tab.liveState.localProjectName != nil { tab.liveState.localProjectName = nil }
      errors.stop(tab.id)
      return
    }
    // The name it had for this address straight away; a look then confirms it.
    name(tab, from: states[address.key])
    errors.update(tab, state: states[address.key])
    look(address)
  }

  /// Finds who serves `address`, off the main thread. `force`: even if just looked at (the card opened).
  func look(_ address: LocalAddress, force: Bool = false) {
    guard isOn else { return }
    let key = address.key
    let now = Date()
    // Kept "not running" or "nothing" isn't fresh: a server back within seconds (Ctrl-C and run again) is looked at.
    var settled = true
    if case .notRunning? = states[key] { settled = false }
    if case .nothing? = states[key] { settled = false }
    if !force, settled, let last = lastLook[key], now.timeIntervalSince(last) < Self.freshFor { return }
    if !force, looks[key] != nil, let started = lookStarted[key], now.timeIntervalSince(started) < Self.stuckAfter { return }
    lastLook[key] = now
    lookStarted[key] = now
    if states[key] == nil { states[key] = .looking }
    let kept = memory.project(for: address)
    let manual = kept.flatMap { $0.manual ? $0 : nil }
    let mayRead = memory.readFolders
    let (table, files, counts) = (table, files, changedCounts)
    looks[key]?.cancel()
    let generation = (lookGeneration[key] ?? 0) + 1
    lookGeneration[key] = generation
    looks[key] = Task { [weak self] in
      let found = await Self.queue.run {
        LocalProjectLook.find(address, manual: manual, remembered: kept, mayRead: mayRead, table: table, files: files,
                              changedCount: { counts.count($0, fresh: force) })
      }
      guard let self, !Task.isCancelled, self.lookGeneration[key] == generation else { return }
      self.looks[key] = nil
      self.lookStarted[key] = nil
      // Nil: the process table couldn't be read in time (a busy Mac); what's shown stays.
      guard let state = found else {
        self.firstReadsSettled(key, nil)
        if self.states[key] == .looking { self.states[key] = nil }
        return
      }
      self.settle(address, state)
    }
  }

  /// A local page's load was refused (its card shows): its project isn't running. Nothing is read; what's remembered
  /// says which project, and a look in flight is dropped.
  func refused(_ url: URL?) {
    guard isOn, let address = LocalAddress(url) else { return }
    let key = address.key
    looks.removeValue(forKey: key)?.cancel()
    lookStarted[key] = nil
    lookGeneration[key] = (lookGeneration[key] ?? 0) + 1
    lastLook[key] = Date()
    settle(address, memory.project(for: address).map { .notRunning($0) } ?? .nothing)
  }

  private func settle(_ address: LocalAddress, _ state: State) {
    guard isOn else { return }
    if states[address.key] != state { states[address.key] = state }
    // A guarded folder's first read is done (macOS was answered): the card it closed opens again.
    firstReadsSettled(address.key, state)
    if case .notRunning(let remembered) = state { prepareStart(address, remembered) } else { dropPlan(address.key) }
    if case .found(let found) = state {
      memory.remember(RememberedProject(folder: found.project.folder.path, name: found.project.name, tool: found.tool,
                                        command: found.command, manual: found.manual, seen: Date()), for: address)
    }
    for tab in library.allTabs where LocalAddress(tab.url)?.key == address.key {
      name(tab, from: state)
      errors.update(tab, state: state)
    }
  }

  private func name(_ tab: BrowserTab, from state: State?) {
    var name: String?
    if case .found(let found)? = state { name = found.project.name }
    if case .notRunning(let remembered)? = state { name = remembered.name }
    if tab.liveState.localProjectName != name { tab.liveState.localProjectName = name }
  }

  // MARK: Starting it

  /// The server Dew runs for the page's project, by what's known of the page now or, while it's being looked at again,
  /// by the project remembered for its address.
  func serverRun(for url: URL?) -> DevServers.Run? {
    guard isOn, let address = LocalAddress(url) else { return nil }
    if let run = servers.run(for: states[address.key]) { return run }
    return servers.run(for: memory.project(for: address)?.folderURL)
  }

  /// What Start runs for the page's project while it isn't running.
  func startPlan(for url: URL?) -> DevServerPlan? {
    guard isOn, let address = LocalAddress(url) else { return nil }
    return startPlans[address.key]
  }

  /// A remembered project isn't running: its folder is read again (off the main thread) for its script. A folder macOS
  /// guards is read only when the person let Dew read it, so Start never shows for one Dew hasn't read.
  private func prepareStart(_ address: LocalAddress, _ remembered: RememberedProject) {
    let key = address.key
    // Read each time it's found not running (a pull may have changed the script); one read at a time.
    if planTasks[key] != nil { return }
    let files = files
    let mayRead = memory.mayRead(remembered.folderURL)
    let port: Int? = address.isLoopback || address.host.hasSuffix(".localhost") ? address.port : nil
    planTasks[key] = Task { [weak self] in
      let plan = await Self.queue.run { DevServerPlan.make(remembered, port: port, files: files, mayRead: mayRead) }
      guard let self, !Task.isCancelled, self.isOn else { return }
      self.planTasks[key] = nil
      guard case .notRunning(let now)? = self.states[key], now.folder == remembered.folder else { return }
      if self.startPlans[key] != plan { self.startPlans[key] = plan }
    }
  }

  private func dropPlan(_ key: String) {
    planTasks.removeValue(forKey: key)?.cancel()
    if startPlans[key] != nil { startPlans[key] = nil }
  }

  /// Run pressed on what the person saw (`shown`): the project's files are read again, and only if they still say the
  /// same (the script, its hooks, the `.npmrc` settings) does it start; otherwise the new plan is shown to agree to.
  /// The page's log drawer opens.
  func start(_ shown: DevServerPlan, from tab: BrowserTab?, toasts: ToastCenter) {
    let key = tab.flatMap { LocalAddress($0.url)?.key }
    Task {
      guard let now = await reread(shown) else {
        toasts.post(Toast(title: "Couldn't start \(shown.name)", text: "Its dev script is gone.", icon: "exclamationmark.triangle", iconColorRole: .accent))
        return
      }
      guard now.agreement == shown.agreement else {
        if let key, case .notRunning? = states[key] { startPlans[key] = now }
        toasts.post(Toast(title: "\(shown.name)'s dev script changed", text: "Check what it runs now, then Run.", icon: "exclamationmark.triangle", iconColorRole: .accent))
        return
      }
      servers.memory.agree(now.agreement, in: now.folder.path)
      if let tab { servers.drawers.insert(tab.id) }
      if let problem = await servers.start(now) {
        toasts.post(Toast(title: "Couldn't start \(now.name)", text: problem, icon: "exclamationmark.triangle", iconColorRole: .accent))
      }
    }
  }

  /// Restart (or Start again): the project's script is read again; when it no longer says what the person agreed to,
  /// the server stops and its page offers Start, which shows what runs now.
  func restart(_ folder: URL, toasts: ToastCenter) {
    guard let run = servers.run(for: folder) else { return }
    let shown = DevServerPlan(folder: run.folder, root: run.root, name: run.name, command: run.command, port: run.port)
    Task {
      let now = await reread(shown)
      guard let now, servers.memory.hasAgreed(now.agreement, in: now.folder.path) else {
        await servers.stop(folder)
        toasts.post(Toast(title: "\(run.name)'s dev script changed", text: "Start it again to see what it runs now.", icon: "exclamationmark.triangle", iconColorRole: .accent))
        return
      }
      if let problem = await servers.restart(folder, as: now) {
        toasts.post(Toast(title: "Couldn't start \(run.name)", text: problem, icon: "exclamationmark.triangle", iconColorRole: .accent))
      }
    }
  }

  /// `plan`'s folder read again, off the main thread.
  private func reread(_ plan: DevServerPlan) async -> DevServerPlan? {
    let (files, mayRead, folder, port) = (files, memory.mayRead(plan.folder), plan.folder, plan.port)
    var now = await Self.queue.run { DevServerPlan.make(folder: folder, port: port, files: files, mayRead: mayRead) }
    now?.lastServedBy = plan.lastServedBy
    return now
  }

  // MARK: Errors

  /// The card's "Watch for errors": this project's open pages are watched (or not) from now on.
  func watchErrors(_ folder: URL, _ on: Bool) {
    let tabs = library.allTabs.filter { LocalAddress($0.url) != nil }
    errors.setWatched(folder, on, tabs: tabs) { [weak self] tab in
      LocalAddress(tab.url).flatMap { self?.states[$0.key] }
    }
  }

  // MARK: The card

  /// The card's page asks for it again; Dew may still be behind macOS's prompt: then once it's active again.
  /// `address`'s look settled (nil: no answer): its first reads are over, whatever it found; a folder read or refused opens
  /// its card again.
  private func firstReadsSettled(_ address: String, _ state: State?) {
    guard !firstReads.asked.isEmpty else { return }
    let reopen = firstReads.settled(address: address, state: state)
    let shown = askingShown.filter { firstReads.isAsking($0) }
    if shown != askingShown { askingShown = shown }
    if let reopen { reopenWhenActive(Reopen(tab: reopen.tab, address: address, folder: reopen.folder)) }
  }

  /// Only soon after the read: coming back to Dew much later doesn't open a card the person has left.
  private func reopenWhenActive(_ request: Reopen) {
    if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    activeObserver = nil
    if NSApp.isActive {
      ask(request)
      return
    }
    let read = Date()
    activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                            queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        if let observer = self.activeObserver { NotificationCenter.default.removeObserver(observer) }
        self.activeObserver = nil
        if Date().timeIntervalSince(read) < Self.reopenFor { self.ask(request) }
      }
    }
  }

  /// The request stands for `reopenFor`, then goes (no button took it: the page moved on).
  private func ask(_ request: Reopen) {
    reopenCard = request
    let id = request.id
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(Self.reopenFor))
      guard let self, self.reopenCard?.id == id else { return }
      self.reopenCard = nil
    }
  }

  /// Whether `request` is for `tab` as it is now: the same page, still at the address and folder that were asked about.
  func reopens(_ request: Reopen, for tab: BrowserTab) -> Bool {
    request.tab == tab.id && LocalAddress(tab.url)?.key == request.address
      && found(for: tab.url)?.project.folder.path == request.folder
  }

  /// The project button opened its card again (or it was open): the request is done.
  func tookReopen() { reopenCard = nil }

  /// The card opened: look again now, and find the project's other local pages. A guarded folder's first card reads it
  /// at once, which is when macOS asks; never a page's load or the button.
  func cardOpened(for url: URL?, tab: UUID? = nil) {
    guard isOn, let address = LocalAddress(url) else { return }
    // Editors and terminals installed since the last card.
    ProjectApps.refresh()
    if let found = found(for: url), found.guardedPlace != nil, memory.firstOpen(found.project.folder) {
      let path = found.project.folder.path
      firstReads.begin(folder: path, tab: tab, address: address.key)
      Task { [weak self] in
        try? await Task.sleep(for: Self.askingAfter)
        guard let self, self.firstReads.isAsking(path) else { return }
        self.askingShown.insert(path)
        // A look that never settles (stuck): the entry goes, and the line with it.
        try? await Task.sleep(for: .seconds(GuardedFirstReads.expireAfter))
        guard self.firstReads.isAsking(path) else { return }
        self.firstReads.expire()
        self.askingShown = self.askingShown.filter { self.firstReads.isAsking($0) }
      }
    }
    look(address, force: true)
    guard let found = found(for: url) else { return }
    let folder = found.project.folder
    let root = found.project.root
    let table = table
    let own = getpid()
    otherPagesTask?.cancel()
    otherPagesTask = Task { [weak self] in
      let pages = await Self.otherPages(folder: folder, root: root, excluding: address.port, own: own, table: table)
      guard let self, !Task.isCancelled, self.isOn else { return }
      if self.otherPages[folder.path] != pages { self.otherPages[folder.path] = pages }
    }
  }

  /// Local pages whose server runs in the same project (its folder, or the same git work tree), that answer HTTP.
  nonisolated static func otherPages(folder: URL, root: URL?, excluding port: Int, own: pid_t, table: ListeningTable) async -> [OtherPage] {
    let candidates: [(port: Int, tool: String)] = await queue.run {
      var seen = Set<Int>()
      var out: [(Int, String)] = []
      let base = (root ?? folder).path
      for listener in table.allListeners() {
        guard let p = listener.port, p != port, listener.pid != own, !seen.contains(p),
              let cwd = table.workingFolder(listener.pid).map({ ServingProcesses.canonical($0).path }),
              cwd == folder.path || cwd == base || cwd.hasPrefix(base + "/") else { continue }
        seen.insert(p)
        out.append((p, ServingProcesses.toolName(table.arguments(listener.pid), fallback: table.name(listener.pid) ?? "")))
      }
      return out.sorted { $0.0 < $1.0 }
    }
    var pages: [OtherPage] = []
    for candidate in candidates.prefix(8) {
      if Task.isCancelled { return [] }
      guard let url = URL(string: "http://localhost:\(candidate.port)/"), await answersHTTP(url) else { continue }
      pages.append(OtherPage(url: url, label: "localhost:\(candidate.port)", tool: candidate.tool))
    }
    return pages
  }

  /// A page, not a database or a debugger port: any HTTP answer within half a second.
  nonisolated static func answersHTTP(_ url: URL) async -> Bool {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.5)
    request.httpMethod = "HEAD"
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    guard let (_, response) = try? await session.data(for: request) else { return false }
    return response is HTTPURLResponse
  }

  /// Choose Folder…: the person links an address Dew can't place (Docker, a proxy) to a folder.
  func link(_ url: URL?, to folder: URL) {
    guard isOn, let address = LocalAddress(url) else { return }
    let resolved = folder.resolvingSymlinksInPath()
    memory.remember(RememberedProject(folder: resolved.path, name: resolved.lastPathComponent, tool: "the server", command: nil,
                                      manual: true, seen: Date()), for: address)
    look(address, force: true)
  }

  /// Unlink a folder linked by hand.
  func unlink(_ url: URL?) {
    guard let address = LocalAddress(url) else { return }
    memory.forget(address)
    states[address.key] = nil
    look(address, force: true)
  }

  /// Settings' switch moved. Off: everything kept goes, and pages go back to their own titles. On: open local pages are
  /// looked at again.
  func settingChanged() {
    looks.values.forEach { $0.cancel() }
    looks = [:]
    lookStarted = [:]
    lookGeneration = lookGeneration.mapValues { $0 + 1 }
    otherPagesTask?.cancel()
    otherPagesTask = nil
    lastLook = [:]
    states = [:]
    otherPages = [:]
    firstReads = GuardedFirstReads()
    askingShown = []
    reopenCard = nil
    planTasks.values.forEach { $0.cancel() }
    planTasks = [:]
    startPlans = [:]
    if isOn {
      for tab in library.allTabs where tab.isLoaded { pageLoaded(tab) }
    } else {
      memory.clear()
      servers.memory.forgetAgreements()
      // The dev servers Dew started stop: off, nothing would show them or stop them.
      let servers = servers
      Task { await servers.stopAll() }
      errors.turnOff()
      changedCounts.clear()
      for tab in library.allTabs where tab.liveState.localProjectName != nil { tab.liveState.localProjectName = nil }
    }
  }
}

/// `ProjectGit.changedCount` by folder, kept 30 s (read off the main thread).
final class ChangedCounts: @unchecked Sendable {
  static let keepFor: TimeInterval = 30
  private let lock = NSLock()
  private var kept: [String: (count: Int?, at: Date)] = [:]

  func count(_ folder: URL, fresh: Bool) -> Int? {
    lock.lock()
    if !fresh, let hit = kept[folder.path], Date().timeIntervalSince(hit.at) < Self.keepFor { lock.unlock(); return hit.count }
    lock.unlock()
    let count = ProjectGit.changedCount(in: folder)
    lock.lock()
    kept[folder.path] = (count, Date())
    lock.unlock()
    return count
  }

  func clear() {
    lock.lock()
    kept = [:]
    lock.unlock()
  }
}

/// One serial queue for every look (`LocalProjects.queue`): `lsof`, `proc_pidinfo`, file reads and git block while they
/// run, so they stay off Swift's shared pool, one at a time. Each is bounded (`ProcessRun` times out).
final class LookQueue: Sendable {
  private let queue = DispatchQueue(label: "dew.localProjects", qos: .utility)

  func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: work()) } }
  }
}
