import Darwin
import Foundation

/// The app's processes: the browser process and Chromium's helpers under it (renderers, GPU, utilities), each with its
/// physical footprint (the figure Activity Monitor shows as Memory; shared pages aren't counted twice the way RSS does).
public struct ProcessCensus: Sendable {
  public struct Process: Sendable {
    public var pid: Int32
    /// Chromium's `--type=` (renderer, gpu-process, utility…); "" for the browser process.
    public var type: String
    public var footprintBytes: UInt64
    /// A renderer that runs an extension (`--extension-process`), counted apart from pages' renderers.
    public var isExtension = false
    /// A renderer's id inside the engine (`--renderer-client-id`): what Chromium's own pages call its process (an
    /// extension's views in `chrome.developerPrivate`), never the pid. Nil for other processes.
    public var clientID: Int?
    /// A utility process's service (`--utility-sub-type`, `network.mojom.NetworkService`); "" for others.
    public var service = ""
    /// Its executable's name (argv[0]'s last part): "" for the browser process.
    public var name = ""
    /// When it started, in mach ticks (`ri_proc_start_abstime`): with its pid, which process it is (a pid is used again
    /// once its process has gone).
    public var startTime: UInt64 = 0
    /// The kernel's lifetime counters (`rusage_info_v4`), for the flight recorder's rates (`HealthSampler`): user and
    /// system CPU time in mach ticks, billed energy (its own units), interrupt wakeups, disk bytes.
    public var cpuTicks: UInt64 = 0
    public var billedEnergy: UInt64 = 0
    public var wakeups: UInt64 = 0
    public var diskReadBytes: UInt64 = 0
    public var diskWrittenBytes: UInt64 = 0
    /// For Energy Impact (`ProcessEnergy`): its CPU time by the QoS it ran at, in mach ticks, and its idle wakeups
    /// (ones that woke the CPU from idle).
    public var cpuByQoS = CPUByQoS()
    public var idleWakeups: UInt64 = 0
    public init(pid: Int32, type: String, footprintBytes: UInt64) {
      self.pid = pid; self.type = type; self.footprintBytes = footprintBytes
    }
  }

  public var processes: [Process]
  public init(processes: [Process]) { self.processes = processes }

  public var footprintBytes: UInt64 { processes.reduce(0) { $0 + $1.footprintBytes } }
  /// Renderer processes by pid.
  public var renderers: [Int32: UInt64] {
    Dictionary(processes.filter { $0.type == "renderer" }.map { ($0.pid, $0.footprintBytes) }, uniquingKeysWith: { a, _ in a })
  }

  /// What a child's arguments say of it (`arguments(of:)`): read once per process.
  struct Metadata: Sendable, Equatable {
    var type: String
    var isExtension: Bool
    var clientID: Int?
    var service: String
    var name: String

    init(type: String = "", isExtension: Bool = false, clientID: Int? = nil, service: String = "", name: String = "") {
      self.type = type; self.isExtension = isExtension; self.clientID = clientID; self.service = service; self.name = name
    }

    /// From a child's argv (argv[0] first).
    init(arguments args: [String]) {
      func value(_ key: String) -> String? { args.first { $0.hasPrefix(key) }.map { String($0.dropFirst(key.count)) } }
      self.init(type: value("--type=") ?? "", isExtension: args.contains("--extension-process"),
                clientID: value("--renderer-client-id=").flatMap { Int($0) }, service: value("--utility-sub-type=") ?? "",
                name: args.first.map { ($0 as NSString).lastPathComponent } ?? "")
    }
  }

  /// Cached `Metadata` per live child `(pid, ri_proc_start_abstime)` so periodic 30 s census ticks avoid
  /// re-running `sysctl(KERN_PROCARGS2)` for long-lived helper processes.
  private final class MetadataCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [pid_t: (startTime: UInt64, metadata: Metadata)] = [:]

    func lookup(pid: pid_t, startTime: UInt64) -> Metadata? {
      lock.lock()
      defer { lock.unlock() }
      guard let entry = entries[pid], entry.startTime == startTime else { return nil }
      return entry.metadata
    }

    func store(pid: pid_t, startTime: UInt64, metadata: Metadata) {
      lock.lock()
      entries[pid] = (startTime, metadata)
      lock.unlock()
    }

    func prune(keeping live: Set<pid_t>) {
      lock.lock()
      entries = entries.filter { live.contains($0.key) }
      lock.unlock()
    }
  }
  private static let metadataCache = MetadataCache()

  /// This process and everything under it, now (a few ms for ~100 processes; call it off the main thread).
  public static func current(root: pid_t = getpid()) -> ProcessCensus {
    var out: [Process] = []
    var queue = [root]
    var seen = Set<pid_t>()
    while let pid = queue.popLast() {
      guard seen.insert(pid).inserted else { continue }
      var info = rusage_info_v4()
      let rc = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
      }
      if rc == 0 {
        let metadata: Metadata
        if pid == root {
          metadata = Metadata()
        } else if let cached = metadataCache.lookup(pid: pid, startTime: info.ri_proc_start_abstime) {
          metadata = cached
        } else {
          let args = arguments(of: pid)
          metadata = Metadata(arguments: args)
          if !args.isEmpty, info.ri_proc_start_abstime != 0 {
            metadataCache.store(pid: pid, startTime: info.ri_proc_start_abstime, metadata: metadata)
          }
        }
        var process = Process(pid: pid, type: metadata.type, footprintBytes: info.ri_phys_footprint)
        process.isExtension = metadata.isExtension
        process.clientID = metadata.clientID
        process.service = metadata.service
        process.name = metadata.name
        process.startTime = info.ri_proc_start_abstime
        process.cpuTicks = info.ri_user_time &+ info.ri_system_time
        process.billedEnergy = info.ri_billed_energy
        // Interrupt wakeups alone: package idle wakeups (Intel) are those of them that woke the whole package.
        process.wakeups = info.ri_interrupt_wkups
        process.diskReadBytes = info.ri_diskio_bytesread
        process.diskWrittenBytes = info.ri_diskio_byteswritten
        process.cpuByQoS = CPUByQoS(default: info.ri_cpu_time_qos_default, maintenance: info.ri_cpu_time_qos_maintenance,
                                    background: info.ri_cpu_time_qos_background, utility: info.ri_cpu_time_qos_utility,
                                    legacy: info.ri_cpu_time_qos_legacy, userInitiated: info.ri_cpu_time_qos_user_initiated,
                                    userInteractive: info.ri_cpu_time_qos_user_interactive)
        process.idleWakeups = info.ri_pkg_idle_wkups
        out.append(process)
      }
      queue.append(contentsOf: children(of: pid))
    }
    if root == getpid() { metadataCache.prune(keeping: seen) }
    return ProcessCensus(processes: out)
  }

  static func children(of pid: pid_t) -> [pid_t] {
    let n = proc_listchildpids(pid, nil, 0)
    guard n > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(n) * 2 + 16)
    let got = proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return Array(pids.prefix(Int(max(0, got)))).filter { $0 > 0 }
  }

  /// argv of a process of this user (sysctl KERN_PROCARGS2).
  public static func arguments(of pid: pid_t) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
    var buf = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
    let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
    var i = MemoryLayout<Int32>.size
    while i < size && buf[i] != 0 { i += 1 }        // executable path
    while i < size && buf[i] == 0 { i += 1 }        // padding
    var out: [String] = []
    while out.count < Int(argc) && i < size {
      let start = i
      while i < size && buf[i] != 0 { i += 1 }
      out.append(String(decoding: buf[start..<i], as: UTF8.self))
      i += 1
    }
    return out
  }
}

/// Memory pressure: when the Mac runs short of memory, or the app's processes
/// pass a budget, hidden pages are freed — first those whose own renderer processes hold the most memory (a page
/// full of iframes from other sites has a renderer for each), so freeing one takes its whole process tree away. A page
/// keeps its browser for what the user sees, hears or typed (`SuspensionPolicy.pressureKeepReason`), and one hidden
/// for less than `minimumHidden` stays unless the Mac's pressure is critical. It reloads at its URL when opened again.
public enum PressureRelief {
  public enum Level: String, Sendable {
    /// The app's processes are over `budgetBytes`: free down to `targetBytes`.
    case budget
    /// macOS says memory is getting short: free down to the target, and at least `warningMinimumBytes`.
    case warning
    /// macOS says memory is critically short: free every page that may be.
    case critical
  }

  /// A hidden page that may be freed, with what its renderers hold.
  public struct Page: Sendable, Equatable {
    public var id: UUID
    /// Footprint of the renderer processes only this page uses (they exit with it).
    public var reclaimableBytes: UInt64
    /// How many renderer processes only this page uses.
    public var ownRenderers: Int
    public var lastAccessed: Date?
    public init(id: UUID, reclaimableBytes: UInt64, ownRenderers: Int, lastAccessed: Date?) {
      self.id = id; self.reclaimableBytes = reclaimableBytes; self.ownRenderers = ownRenderers; self.lastAccessed = lastAccessed
    }
  }

  /// This Mac's budget (`budget(forMemory:overrideMiB:)`), with `DEW_MEMORY_BUDGET_MIB` for A/B runs.
  public static var budgetBytes: UInt64 { thisMacBudget }
  private static let thisMacBudget = budget(forMemory: ProcessInfo.processInfo.physicalMemory,
                                            overrideMiB: ProcessInfo.processInfo.environment["DEW_MEMORY_BUDGET_MIB"])

  /// A Mac with this much memory or less (a base M1–M3) gets the tighter budget and the sooner first check: a third of
  /// 8 GB (2.67 GB) left macOS and the person's other apps 0.3–0.8 GB before Dew freed anything.
  public static let lowMemoryMacBytes: UInt64 = 8 << 30
  /// The budget on such a Mac: 2.1 GB, so passes free down to 1.78 GB (`targetBytes`).
  public static let lowMemoryBudgetBytes: UInt64 = 2_150 << 20

  /// What `DEW_MEMORY_BUDGET_MIB` may set, in MiB (256 MB to 32 GB); outside it, the Mac's own budget.
  public static let budgetOverrideRangeMiB: ClosedRange<UInt64> = 256...32_768

  /// The budget for a Mac with `bytes` of memory: 2.1 GB at 8 GB or less, else a third of it (8 GB on 24 GB, 5.3 GB on
  /// 16 GB). `overrideMiB`, a whole number of MiB in `budgetOverrideRangeMiB` (`DEW_MEMORY_BUDGET_MIB=2731` is 8 GB's
  /// old third), wins.
  public static func budget(forMemory bytes: UInt64, overrideMiB: String? = nil) -> UInt64 {
    if let mib = overrideMiB.flatMap({ UInt64($0.trimmingCharacters(in: .whitespaces)) }), budgetOverrideRangeMiB.contains(mib) {
      return mib << 20
    }
    return bytes <= lowMemoryMacBytes ? lowMemoryBudgetBytes : bytes / 3
  }

  /// How long after launch the first budget check waits (macOS's own warnings come at once regardless): 25 s at 8 GB or
  /// less, where a restored window can pass the budget before 75 s, else 75 s, past the launch's first idle stretch.
  /// `overrideSeconds` (`DEW_MEMORY_FIRST_CHECK_S`), a whole number of seconds from 1 to 3,600, wins.
  public static func firstCheckDelay(forMemory bytes: UInt64, overrideSeconds: String? = nil) -> TimeInterval {
    if let seconds = overrideSeconds.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), (1...3_600).contains(seconds) {
      return TimeInterval(seconds)
    }
    return bytes <= lowMemoryMacBytes ? 25 : 75
  }

  /// This Mac's first check (`firstCheckDelay(forMemory:overrideSeconds:)`).
  public static let firstCheckDelayOnThisMac = firstCheckDelay(
    forMemory: ProcessInfo.processInfo.physicalMemory,
    overrideSeconds: ProcessInfo.processInfo.environment["DEW_MEMORY_FIRST_CHECK_S"])

  /// Passes free down to 85 % of the budget, so the next sample doesn't start another pass at once.
  public static func targetBytes(budget: UInt64) -> UInt64 { budget / 100 * 85 }
  public static let warningMinimumBytes: UInt64 = 512 << 20
  public static let minimumHidden: TimeInterval = 60

  /// The pages to free, in order: the most memory their own renderers hold first, then the least recently used.
  /// `excessBytes` nil frees them all; otherwise pages are taken until their renderers add up to it (a page none of whose
  /// renderers is its own alone still counts for nothing and comes last).
  public static func pagesToFree(_ pages: [Page], excessBytes: UInt64?) -> [UUID] {
    let ranked = pages.sorted {
      if $0.reclaimableBytes != $1.reclaimableBytes { return $0.reclaimableBytes > $1.reclaimableBytes }
      return ($0.lastAccessed ?? .distantPast) < ($1.lastAccessed ?? .distantPast)
    }
    guard let excess = excessBytes else { return ranked.map(\.id) }
    var freed: UInt64 = 0
    var out: [UUID] = []
    for page in ranked where freed < excess {
      out.append(page.id)
      freed += page.reclaimableBytes
    }
    return out
  }

  /// How much a pass at `level` should free from `footprint` (nil: all it may).
  public static func excess(at level: Level, footprint: UInt64, budget: UInt64) -> UInt64? {
    let target = targetBytes(budget: budget)
    let over = footprint > target ? footprint - target : 0
    switch level {
    case .budget: return footprint > budget ? over : 0
    case .warning: return max(over, warningMinimumBytes)
    case .critical: return nil
    }
  }

  /// What a pass did (counts and sizes only).
  public struct Result: Sendable, Equatable {
    public var level: Level
    public var freed: [UUID] = []
    public var estimatedBytes: UInt64 = 0
    public var renderers = 0
    public var candidates = 0
    /// Idle engine memory given back before any page: the Lazy Search spare browser and pages loaded ahead
    /// (`TabRuntime.reclaimIdleEngineMemory`), how many, and what their own renderers held.
    public var idleReclaimed = 0
    public var idleBytes: UInt64 = 0
    public init(level: Level) { self.level = level }
  }
}
