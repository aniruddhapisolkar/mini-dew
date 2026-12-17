import Darwin
import Foundation

/// Task Manager: what each loaded page, each running extension and Dew's own processes use now (memory, CPU and Energy
/// Impact), and the two things a person can do about it: unload a page (it stays in its list and loads again when
/// opened) and end a renderer process (the pages in it load again when shown). The window, `dew tasks` and Dew Agent
/// read the same list.
public struct TaskList: Sendable, Equatable {
  public enum Kind: String, Sendable, Equatable, CaseIterable {
    /// A loaded page: its main frame's renderer and its out-of-process frames'.
    case page
    /// An extension's own process (its service worker, background page, popups and options).
    case extensionProcess = "extension"
    /// Dew itself (the browser process).
    case browser
    case gpu
    /// One of Chromium's services (network, storage, audio…).
    case utility
    /// A renderer no listed page or extension uses: one made ahead for the next page, a page closing, Dew's own hidden
    /// pages.
    case spare
    /// Another process Dew started.
    case helper
  }

  /// What End process ends, as the list saw it: the process (its pid, and its start time, so a pid used again later is
  /// never taken for it) and what it was listed for (a page whose main renderer it was, or an extension's process).
  public struct EndTarget: Sendable, Equatable, Hashable {
    public var pid: Int32
    public var startTime: UInt64
    /// The page whose main renderer it is; nil for an extension's process.
    public var pageID: UUID?
    /// The engine's id for an extension's process (`ProcessCensus.Process.clientID`), and the extension, when named.
    public var clientID: Int?
    public var extensionID: String?
    public init(pid: Int32, startTime: UInt64, pageID: UUID? = nil, clientID: Int? = nil, extensionID: String? = nil) {
      self.pid = pid; self.startTime = startTime; self.pageID = pageID; self.clientID = clientID; self.extensionID = extensionID
    }
  }

  public struct Row: Sendable, Equatable, Identifiable {
    /// `page:<uuid>`, `extension:<id>:<pid>` or `process:<pid>`: stable while it runs.
    public var id: String
    public var kind: Kind
    /// Its own name: the page's title, the extension's name, the service's.
    public var title: String
    public var pageID: UUID?
    public var extensionID: String?
    /// Its processes, the main one first.
    public var pids: [Int32]
    /// Physical footprint of its processes (Activity Monitor's Memory). A process two pages share counts in both.
    public var memoryBytes: UInt64
    /// CPU since the list before, in percent of one core (200: two cores busy); nil on the first list.
    public var cpu: Double?
    /// Energy Impact since the list before, as Activity Monitor gives it (`ProcessEnergy`); nil on the first list, or on a
    /// Mac without its weights.
    public var energy: Double?
    /// A page on screen now.
    public var isShown = false
    /// A private page (never named to an agent).
    public var isPrivate = false
    /// Other pages in its main process: they end with it.
    public var sharesProcessWith = 0
    /// What End process ends for it: a page's main renderer once the page has said which it is (never a guess: an
    /// out-of-process frame's renderer isn't the page's), an extension's process. Nil for Dew's own processes.
    public var endTarget: EndTarget?
    /// Its memory and CPU are known: false for a page whose processes aren't Dew's to measure (WebKit's) or haven't
    /// answered.
    public var measured = true

    public init(id: String, kind: Kind, title: String, pageID: UUID? = nil, extensionID: String? = nil, pids: [Int32],
                memoryBytes: UInt64, cpu: Double?) {
      self.id = id; self.kind = kind; self.title = title; self.pageID = pageID; self.extensionID = extensionID
      self.pids = pids; self.memoryBytes = memoryBytes; self.cpu = cpu
    }

    /// The process End process ends (`endTarget`'s).
    public var endablePID: Int32? { endTarget?.pid }

    /// A page Unload can free (`Page.canUnload`).
    public var unloadable = true
    public var canUnload: Bool { kind == .page && unloadable }

    /// What it is, before its name: "Extension: Reader"; a page's title alone.
    public var label: String {
      switch kind {
      case .page: return title
      case .extensionProcess: return extensionID == nil ? title : "Extension: \(title)"
      case .browser, .gpu, .spare: return title
      case .utility: return "Utility: \(title)"
      case .helper: return "Helper: \(title)"
      }
    }
  }

  public var rows: [Row]
  /// Every process once (shared ones aren't counted twice, as they are across the rows).
  public var memoryBytes: UInt64
  public var cpu: Double?
  public var energy: Double?

  public init(rows: [Row], memoryBytes: UInt64, cpu: Double?, energy: Double? = nil) {
    self.rows = rows; self.memoryBytes = memoryBytes; self.cpu = cpu; self.energy = energy
  }

  public func row(_ id: String) -> Row? { rows.first { $0.id == id } }

  // MARK: Making the list

  /// A loaded page as the runtime knows it.
  public struct Page: Sendable, Equatable {
    public var id: UUID
    public var title: String
    /// Every renderer its frames run in (`BrowserHandle.rendererProcessIDs`).
    public var pids: Set<Int32>
    /// Its main frame's (`BrowserHandle.mainRendererProcessID`), when known.
    public var mainPID: Int32?
    public var isShown: Bool
    public var isPrivate: Bool
    /// A page of a workspace or a favorite; false for one in no list (a link's mini-window, a popup kept as a page),
    /// which its window holds: listed and ended, not unloaded.
    public var canUnload: Bool
    public init(id: UUID, title: String, pids: Set<Int32>, mainPID: Int32?, isShown: Bool, isPrivate: Bool, canUnload: Bool = true) {
      self.id = id; self.title = title; self.pids = pids; self.mainPID = mainPID; self.isShown = isShown; self.isPrivate = isPrivate
      self.canUnload = canUnload
    }
  }

  /// An enabled extension and the engine's ids of the processes its views and worker run in (`ProcessCensus.Process
  /// .clientID`).
  public struct Extension: Sendable, Equatable {
    public var id: String
    public var name: String
    public var clientIDs: Set<Int>
    public init(id: String, name: String, clientIDs: Set<Int>) { self.id = id; self.name = name; self.clientIDs = clientIDs }
  }

  /// The list from a census: each page with its processes, each extension with its own, then the rest of Dew's
  /// processes one a row. Heaviest first. `root` is Dew's own pid; `cpu` and `energy` by pid (`ProcessCPU`,
  /// `ProcessEnergy`), nil on a first census.
  public static func make(census: ProcessCensus, root: Int32, cpu: [Int32: Double]?, energy: [Int32: Double]? = nil, pages: [Page],
                          extensions: [Extension]) -> TaskList {
    let byPID = Dictionary(census.processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
    func memory(_ pids: [Int32]) -> UInt64 { pids.reduce(0) { $0 + (byPID[$1]?.footprintBytes ?? 0) } }
    func usage(_ pids: [Int32]) -> Double? { cpu.map { c in pids.reduce(0) { $0 + (c[$1] ?? 0) } } }
    func impact(_ pids: [Int32]) -> Double? { energy.map { e in pids.reduce(0) { $0 + (e[$1] ?? 0) } } }
    var claimed = Set<Int32>()
    var rows: [Row] = []

    // Pages: their renderers that are still running, the main one first when the page has said which it is. A page
    // with none (WebKit's processes aren't Dew's; one that hasn't answered) is listed unmeasured, to unload.
    var mainUsers: [Int32: Int] = [:]
    for page in pages {
      if let main = page.mainPID { mainUsers[main, default: 0] += 1 }
    }
    for page in pages {
      let live = page.pids.filter { byPID[$0]?.type == "renderer" }
      let main = page.mainPID.flatMap { live.contains($0) ? $0 : nil }
      let pids = main.map { [$0] + live.subtracting([$0]).sorted() } ?? live.sorted()
      claimed.formUnion(pids)
      var row = Row(id: "page:\(page.id.uuidString)", kind: .page, title: page.title, pageID: page.id, pids: pids,
                    memoryBytes: memory(pids), cpu: pids.isEmpty ? nil : usage(pids))
      row.measured = !pids.isEmpty
      row.energy = pids.isEmpty ? nil : impact(pids)
      row.isShown = page.isShown
      row.isPrivate = page.isPrivate
      row.unloadable = page.canUnload
      if let main, let process = byPID[main] {
        row.endTarget = EndTarget(pid: main, startTime: process.startTime, pageID: page.id)
        row.sharesProcessWith = max(0, (mainUsers[main] ?? 1) - 1)
      }
      rows.append(row)
    }

    // Extensions: one row for each process an extension's views and worker run in (its engine id one of theirs).
    let byClientID = Dictionary(census.processes.compactMap { p in p.clientID.map { ($0, p) } }, uniquingKeysWith: { a, _ in a })
    for e in extensions {
      for process in e.clientIDs.compactMap({ byClientID[$0] }).filter({ $0.isExtension && !claimed.contains($0.pid) }).sorted(by: { $0.pid < $1.pid }) {
        claimed.insert(process.pid)
        var row = Row(id: "extension:\(e.id):\(process.pid)", kind: .extensionProcess, title: e.name, extensionID: e.id,
                      pids: [process.pid], memoryBytes: process.footprintBytes, cpu: usage([process.pid]))
        row.energy = impact([process.pid])
        row.endTarget = EndTarget(pid: process.pid, startTime: process.startTime, clientID: process.clientID, extensionID: e.id)
        rows.append(row)
      }
    }

    // Everything else, one process a row.
    for p in census.processes where !claimed.contains(p.pid) {
      let (kind, title) = describe(p, root: root)
      var row = Row(id: "process:\(p.pid)", kind: kind, title: title, pids: [p.pid], memoryBytes: p.footprintBytes,
                    cpu: cpu.map { $0[p.pid] ?? 0 })
      row.energy = energy.map { $0[p.pid] ?? 0 }
      // An extension's process Chromium didn't name: still the person's to end.
      if kind == .extensionProcess { row.endTarget = EndTarget(pid: p.pid, startTime: p.startTime, clientID: p.clientID) }
      rows.append(row)
    }
    rows.sort { ($0.memoryBytes, $1.id) > ($1.memoryBytes, $0.id) }
    let total = census.processes.reduce(0) { $0 + $1.footprintBytes }
    func all(_ rates: [Int32: Double]?) -> Double? { rates.map { r in census.processes.reduce(0) { $0 + (r[$1.pid] ?? 0) } } }
    return TaskList(rows: rows, memoryBytes: total, cpu: all(cpu), energy: all(energy))
  }

  /// A process no page or named extension claims: what it is and its name.
  static func describe(_ p: ProcessCensus.Process, root: Int32) -> (Kind, String) {
    if p.pid == root { return (.browser, "Dew") }
    switch p.type {
    case "renderer": return p.isExtension ? (.extensionProcess, "Extension") : (.spare, "Spare page process")
    case "gpu-process": return (.gpu, "GPU")
    case "utility": return (.utility, serviceName(p.service))
    case "crashpad-handler": return (.helper, "Crash reporter")
    case "": return (.helper, p.name.isEmpty ? "Process \(p.pid)" : p.name.contains("crashpad") ? "Crash reporter" : p.name)
    default: return (.helper, p.type)
    }
  }

  /// A utility process's service in words: `network.mojom.NetworkService` is "Network", `video_capture.mojom
  /// .VideoCaptureService` "Video capture".
  static func serviceName(_ service: String) -> String {
    let known = ["network.mojom.NetworkService": "Network", "storage.mojom.StorageService": "Storage",
                 "audio.mojom.AudioService": "Audio", "media.mojom.CdmServiceBroker": "Protected video",
                 "media.mojom.MediaFoundationServiceBroker": "Protected video"]
    if let name = known[service] { return name }
    guard var last = service.split(separator: ".").last.map(String.init), !last.isEmpty else { return "Service" }
    for suffix in ["Service", "Broker", "Factory"] where last.hasSuffix(suffix) && last.count > suffix.count {
      last.removeLast(suffix.count)
    }
    // CamelCase into words, the first capitalized: "VideoCapture" is "Video capture".
    var words: [String] = []
    for c in last {
      if c.isUppercase || words.isEmpty { words.append(String(c)) } else { words[words.count - 1].append(c) }
    }
    let text = words.joined(separator: " ").lowercased()
    return text.prefix(1).uppercased() + text.dropFirst()
  }

  // MARK: Words

  /// "302 MB", "1.2 GB" (Activity Monitor's units).
  public static func memoryText(_ bytes: UInt64) -> String {
    let mb = Double(bytes) / 1_048_576
    if mb >= 1024 { return String(format: "%.1f GB", mb / 1024) }
    return mb >= 10 ? "\(Int(mb.rounded())) MB" : String(format: "%.1f MB", mb)
  }

  /// A row's memory, or a dash when it isn't measured.
  public static func memoryText(_ row: Row) -> String { row.measured ? memoryText(row.memoryBytes) : "–" }

  /// "12.4", or a dash before there's a rate.
  public static func cpuText(_ cpu: Double?) -> String {
    guard let cpu else { return "–" }
    return String(format: "%.1f", cpu)
  }
}

/// CPU by process between two censuses: the change in each one's CPU time over the time between them (a process that
/// started since counts from zero).
public struct ProcessCPU: Sendable {
  private var previous: [Int32: UInt64] = [:]
  private var previousTime: Date?
  /// Nanoseconds per mach tick (rusage's CPU times are ticks: 125/3 on Apple silicon, 1 on Intel).
  private let nanosPerTick: Double

  public init() {
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    nanosPerTick = timebase.denom == 0 ? 1 : Double(timebase.numer) / Double(timebase.denom)
  }

  init(nanosPerTick: Double) { self.nanosPerTick = nanosPerTick }

  /// When the last census was taken.
  public var lastTime: Date? { previousTime }

  /// Percent of one core by pid since the census before, rounded to a tenth; nil for the first (or one at the same time).
  public mutating func rates(_ census: ProcessCensus, at time: Date) -> [Int32: Double]? {
    defer {
      previous = Dictionary(census.processes.map { ($0.pid, $0.cpuTicks) }, uniquingKeysWith: { a, _ in a })
      previousTime = time
    }
    guard let before = previousTime else { return nil }
    let interval = time.timeIntervalSince(before)
    guard interval > 0 else { return nil }
    var out: [Int32: Double] = [:]
    for p in census.processes {
      let was = previous[p.pid] ?? 0
      let ticks = p.cpuTicks >= was ? p.cpuTicks - was : p.cpuTicks  // a reused pid starts over
      out[p.pid] = (Double(ticks) * nanosPerTick / (interval * 1e9) * 1000).rounded() / 10
    }
    return out
  }
}

/// Task Manager's list, taken now, for the window, `dew tasks` and Dew Agent alike: one census (off the main thread),
/// each loaded page's renderers, and the extensions' processes as Chromium's own extensions page names them. And its two
/// actions, each checked again against the processes as they are when it runs.
@MainActor
public final class TaskManager {
  private let runtime: TabRuntime
  private let library: BrowserLibrary
  private let extensions: () -> (any ExtensionsController)?
  /// The census (tests give their own).
  var census: @Sendable () -> ProcessCensus = { ProcessCensus.current() }
  var root: Int32 = getpid()
  var now: () -> Date = Date.init
  private var cpu = ProcessCPU()
  private var energy = ProcessEnergy()
  /// A favorite open in a window whose workspace is private (`dewAgentIsOff` sees only the active window's): the app's.
  public var favoriteShownPrivately: (BrowserTab) -> Bool = { _ in false }
  /// Each extension process's extension, by the engine's id for it: what Chromium's extensions page said, kept while the
  /// process lives (its worker can go to sleep, and the page then gives no process for it).
  private var names: [Int: (id: String, name: String)] = [:]
  /// Extension processes Chromium was asked about and didn't name, and how many times: one still starting is asked
  /// about again, up to `namingAsks` times (a built-in extension's, another profile's never get a name).
  private var unnamed: [Int: Int] = [:]
  static let namingAsks = 3
  private var extensionsAskedAt: Date?
  /// The least time between two asks for the extensions' processes.
  var extensionsInterval: TimeInterval = 5
  /// How long after End process an extension Chromium stopped is loaded again: looked at twice, for one Chromium marks
  /// stopped late or a first ask that failed.
  var restartDelays: [Duration] = [.milliseconds(1_500), .seconds(5)]
  /// The list being taken: a second ask meanwhile gets it (two taken at once could finish out of order).
  private var taking: Task<TaskList, Never>?
  public private(set) var last: TaskList?

  public init(runtime: TabRuntime, library: BrowserLibrary, extensions: @escaping () -> (any ExtensionsController)?) {
    self.runtime = runtime; self.library = library; self.extensions = extensions
  }

  /// The list now. With `cpu`, a list taken more than 5 s after the last waits a second and takes another, so its CPU
  /// is now's (Dew Agent and `dew tasks` ask once; the window asks every 2 s and never waits).
  public func list(cpu wantsCPU: Bool = false) async -> TaskList {
    if wantsCPU, cpu.lastTime.map({ now().timeIntervalSince($0) > 5 }) ?? true {
      _ = await take()
      try? await Task.sleep(for: .seconds(1))
    }
    return await take()
  }

  private func take() async -> TaskList {
    if let taking { return await taking.value }
    let task = Task { @MainActor [weak self] () -> TaskList in
      await self?.makeList() ?? TaskList(rows: [], memoryBytes: 0, cpu: nil)
    }
    taking = task
    let list = await task.value
    if taking == task { taking = nil }
    return list
  }

  private func makeList() async -> TaskList {
    let takeCensus = census
    let census = await Task.detached(priority: .userInitiated) { takeCensus() }.value
    let at = now()
    let pids = await runtime.rendererProcessIDsByPage()
    let pages = pids.compactMap { id, set -> TaskList.Page? in
      guard let tab = runtime.anyTab(withID: id), !tab.liveState.isDiscarded else { return nil }
      return TaskList.Page(id: id, title: WorkspaceOverview.title(of: tab), pids: set,
                           mainPID: runtime.browser(forTabID: id)?.mainRendererProcessID,
                           isShown: runtime.visibleTabIDs.contains(id) && runtime.isOnScreen(tab),
                           isPrivate: isOffLimits(tab), canUnload: library.tab(withID: id) != nil)
    }
    let extensions = await extensionNames(for: census)
    let list = TaskList.make(census: census, root: root, cpu: cpu.rates(census, at: at), energy: energy.rates(census, at: at), pages: pages,
                             extensions: extensions)
    last = list
    return list
  }

  /// A page no agent may be told about or act on: a private page, and a favorite open in a private workspace, in any
  /// window (Dew Agent is off on both).
  public func isOffLimits(_ tab: BrowserTab) -> Bool {
    runtime.isPrivate(tab) || runtime.dewAgentIsOff(on: tab) || (tab.isFavorite && favoriteShownPrivately(tab))
  }

  /// The extensions' processes by name: Chromium's extensions page is asked (its views' and workers' process ids) only
  /// when an extension process shows up it hasn't been asked about, at most every `extensionsInterval`. The page is the
  /// engine's hidden one, opened for the ask and closed a while after.
  private func extensionNames(for census: ProcessCensus) async -> [TaskList.Extension] {
    let live = Set(census.processes.compactMap { $0.isExtension ? $0.clientID : nil })
    names = names.filter { live.contains($0.key) }
    unnamed = unnamed.filter { live.contains($0.key) }
    let new = live.subtracting(names.keys).filter { (unnamed[$0] ?? 0) < Self.namingAsks }
    if !new.isEmpty, extensionsAskedAt.map({ now().timeIntervalSince($0) >= extensionsInterval }) ?? true, let controller = extensions() {
      extensionsAskedAt = now()
      if let json = try? await controller.evaluateInManagementPage(Self.extensionProcessesScript) {
        for e in Self.parseExtensionProcesses(json) {
          for id in e.clientIDs where live.contains(id) { names[id] = (e.id, e.name) }
        }
      }
      // An ask that failed counts too, so a page that can't answer isn't opened again every few seconds.
      for id in new where names[id] == nil { unnamed[id, default: 0] += 1 }
    }
    var byExtension: [String: TaskList.Extension] = [:]
    for (clientID, e) in names {
      byExtension[e.id, default: TaskList.Extension(id: e.id, name: e.name, clientIDs: [])].clientIDs.insert(clientID)
    }
    return byExtension.values.sorted { $0.id < $1.id }
  }

  /// Each enabled extension with the processes its views (worker, background page, popups) run in.
  nonisolated static let extensionProcessesScript = #"""
  (async () => {
    const items = await chrome.developerPrivate.getExtensionsInfo({ includeDisabled: false, includeTerminated: false });
    return items.map(i => ({ id: i.id, name: i.name, processes: (i.views || []).map(v => v.renderProcessId).filter(p => p > 0) }));
  })()
  """#

  nonisolated static func parseExtensionProcesses(_ json: String) -> [TaskList.Extension] {
    guard let list = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] else { return [] }
    return list.compactMap { d in
      guard let id = d["id"] as? String, let name = d["name"] as? String else { return nil }
      let ids = (d["processes"] as? [Any] ?? []).compactMap { ($0 as? Int) ?? ($0 as? Double).map(Int.init) }
      return TaskList.Extension(id: id, name: name, clientIDs: Set(ids))
    }
  }

  // MARK: End process

  /// Ends these processes (Task Manager's End process), each only while it's still what the list said: the same process
  /// (pid and start time: a pid used again since is never ended), a renderer, and still the main renderer of the page it
  /// was listed for, or still that extension process. Only a row's `endTarget` can be given, so never Dew itself, its
  /// GPU or its services. With `onlyHolding` (the pages a card or a caller saw in each process, by pid), one that holds
  /// another page now is left alone: that page would lose its work too. With `refusing`, one that holds a page the
  /// caller may not act on now (made private, moved to another thread) is left alone. Both are asked after every wait,
  /// just before it ends, and a page that got its browser meanwhile (its processes not asked) leaves every one alone. The
  /// ones that ended.
  @discardableResult
  public func end(_ targets: [TaskList.EndTarget], onlyHolding seen: [Int32: Set<UUID>]? = nil,
                  refusing refused: ((BrowserTab) -> Bool)? = nil) async -> [TaskList.EndTarget] {
    let takeCensus = census
    let census = await Task.detached(priority: .userInitiated) { takeCensus() }.value
    let byPID = Dictionary(census.processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
    let checks = seen != nil || refused != nil
    let holders = checks ? await runtime.rendererProcessIDsByPage() : [:]
    let unasked = checks && runtime.tabIDsWithBrowsers.contains { id in
      holders[id] == nil && runtime.anyTab(withID: id).map { !$0.liveState.isDiscarded } ?? false
    }
    func mayEnd(_ target: TaskList.EndTarget) -> Bool {
      guard checks else { return true }
      guard !unasked else { return false }
      for (id, pids) in holders where pids.contains(target.pid) {
        guard let page = runtime.anyTab(withID: id) else { continue }  // gone
        if let seen, !(seen[target.pid] ?? []).contains(id) { return false }
        if refused?(page) == true { return false }
      }
      return true
    }
    var ended: [TaskList.EndTarget] = []
    for target in targets where !ended.contains(where: { $0.pid == target.pid }) && stillThere(target, in: byPID) && mayEnd(target) {
      if runtime.engine.endRendererProcess(target.pid, startTime: target.startTime) { ended.append(target) }
    }
    restartStopped(ended.compactMap(\.extensionID))
    return ended
  }

  /// `target` as it is now: its process, and what it was listed for.
  private func stillThere(_ target: TaskList.EndTarget, in census: [Int32: ProcessCensus.Process]) -> Bool {
    guard let process = census[target.pid], process.type == "renderer", process.startTime == target.startTime else { return false }
    if let page = target.pageID { return runtime.browser(forTabID: page)?.mainRendererProcessID == target.pid }
    return process.isExtension && (target.clientID == nil || process.clientID == target.clientID)
  }

  /// An extension whose process was ended: Chromium may mark one with a background page stopped, rather than start it
  /// again when it's next needed. A moment later, and again a few seconds on, one stopped so is loaded again, as Chrome's
  /// crash notice's Reload does. (An extension Chromium doesn't list for this profile, a built-in one, Chromium starts
  /// again itself.)
  private func restartStopped(_ ids: [String]) {
    guard !ids.isEmpty, let controller = extensions() else { return }
    let script = Self.restartScript(ids)
    let delays = restartDelays
    Task { @MainActor in
      var waited: Duration = .zero
      for delay in delays {
        try? await Task.sleep(for: delay - waited)
        waited = delay
        _ = try? await controller.evaluateInManagementPage(script)
      }
    }
  }

  /// Loads again each of `ids` Chromium has stopped (`TERMINATED`); the ones it loaded.
  nonisolated static func restartScript(_ ids: [String]) -> String {
    let list = (try? JSONSerialization.data(withJSONObject: ids)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    return """
    (async () => {
      const restarted = [];
      for (const id of \(list)) {
        const info = await chrome.developerPrivate.getExtensionInfo(id).catch(() => null);
        if (info && info.state === 'TERMINATED') {
          await chrome.developerPrivate.reload(id, { failQuietly: true });
          restarted.push(id);
        }
      }
      return restarted;
    })()
    """
  }

  // MARK: Unload

  /// What an Unload of `tabs` frees: each that's loaded and not already asleep, and the side page attached to a shown
  /// main page (it goes with it, as the page menu's Free does). For a card that asks first, and `unload`.
  public func unloadPlan(_ tabs: [BrowserTab]) -> [BrowserTab] {
    var out: [BrowserTab] = []
    func add(_ tab: BrowserTab) { if !out.contains(where: { $0 === tab }) { out.append(tab) } }
    for tab in tabs where isAwake(tab) {
      add(tab)
      if runtime.visibleTabIDs.contains(tab.id), !tab.isFavorite, let workspace = tab.workspace, workspace.primaryTab === tab,
         let side = workspace.attachedSide(of: tab), isAwake(side) {
        add(side)
      }
    }
    return out
  }

  private func isAwake(_ tab: BrowserTab) -> Bool { runtime.browser(for: tab) != nil && !tab.liveState.isDiscarded }

  /// Unloads these pages (Task Manager's Unload), each only while it's loaded and not already asleep. A hidden one is
  /// freed as Dew's own unloading frees a page (in place when the engine can: it keeps its history, scroll and typed
  /// fields, and loads again where it was when opened); a shown one or a favorite as the page menu's Free does (its pane
  /// lets go of it, an attached side page with it). None is loaded again ahead of time until it's shown. Only pages of
  /// `unloadPlan` go, and with `within` (what a card named), only those of it too: a side page attached since stays loaded.
  /// The pages it unloaded.
  @discardableResult
  public func unload(_ tabs: [BrowserTab], actions: BrowserActions, within named: [BrowserTab]? = nil) -> [BrowserTab] {
    let plan = unloadPlan(tabs).filter { tab in named?.contains { $0 === tab } ?? true }
    func planned(_ tab: BrowserTab) -> Bool { plan.contains { $0 === tab } }
    var byHand: [BrowserTab] = []
    for tab in tabs where planned(tab) {
      if !runtime.visibleTabIDs.contains(tab.id), !tab.isFavorite, runtime.freeHiddenPage(tab) { continue }
      byHand.append(tab)
    }
    // A side page asleep in place keeps its history: it leaves Side with its main page, and isn't unloaded.
    if !byHand.isEmpty { actions.unloadByHand(byHand, sideGoes: planned) }
    runtime.noteUnloadedByHand(plan.map(\.id))
    return plan
  }
}
