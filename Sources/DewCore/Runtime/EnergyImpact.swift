import Darwin
import Foundation
import IOKit

/// A process's CPU time by the QoS its threads ran at (`rusage_info_v4`'s `ri_cpu_time_qos_*`), in mach ticks.
public struct CPUByQoS: Sendable, Equatable {
  public var `default`: UInt64 = 0
  public var maintenance: UInt64 = 0
  public var background: UInt64 = 0
  public var utility: UInt64 = 0
  public var legacy: UInt64 = 0
  public var userInitiated: UInt64 = 0
  public var userInteractive: UInt64 = 0

  public init(default: UInt64 = 0, maintenance: UInt64 = 0, background: UInt64 = 0, utility: UInt64 = 0, legacy: UInt64 = 0,
              userInitiated: UInt64 = 0, userInteractive: UInt64 = 0) {
    self.default = `default`; self.maintenance = maintenance; self.background = background; self.utility = utility
    self.legacy = legacy; self.userInitiated = userInitiated; self.userInteractive = userInteractive
  }

  var total: UInt64 { `default` &+ maintenance &+ background &+ utility &+ legacy &+ userInitiated &+ userInteractive }
}

/// What macOS's energy model counts a process's work as (Activity Monitor's Energy Impact): this Mac's own weights
/// (`/usr/share/pmenergy/<board-id>.plist`, else `default.plist`, as on Apple silicon, which has no board id; their
/// `energy_constants`), each the CPU time a unit of it is worth, in seconds: a second of CPU at each QoS (1, background
/// 0.8 in default.plist), a wakeup from idle (200 µs), a byte read or written. Network packets count too, but aren't
/// known per process.
public struct EnergyCoefficients: Sendable, Equatable {
  public var cpuTime: Double
  public var cpuWakeup: Double
  public var qosDefault: Double
  public var qosBackground: Double
  public var qosUtility: Double
  public var qosLegacy: Double
  public var qosUserInitiated: Double
  public var qosUserInteractive: Double
  public var diskRead: Double
  public var diskWritten: Double

  public init(cpuTime: Double, cpuWakeup: Double, qosDefault: Double, qosBackground: Double, qosUtility: Double, qosLegacy: Double,
              qosUserInitiated: Double, qosUserInteractive: Double, diskRead: Double, diskWritten: Double) {
    self.cpuTime = cpuTime; self.cpuWakeup = cpuWakeup; self.qosDefault = qosDefault; self.qosBackground = qosBackground
    self.qosUtility = qosUtility; self.qosLegacy = qosLegacy; self.qosUserInitiated = qosUserInitiated
    self.qosUserInteractive = qosUserInteractive; self.diskRead = diskRead; self.diskWritten = diskWritten
  }

  /// From a coefficients file's contents: nil without its `energy_constants`; a weight it doesn't give counts nothing.
  init?(plist: [String: Any]) {
    guard let constants = plist["energy_constants"] as? [String: Any] else { return nil }
    func k(_ key: String) -> Double { (constants[key] as? NSNumber)?.doubleValue ?? 0 }
    self.init(cpuTime: k("kcpu_time"), cpuWakeup: k("kcpu_wakeups"), qosDefault: k("kqos_default"), qosBackground: k("kqos_background"),
              qosUtility: k("kqos_utility"), qosLegacy: k("kqos_legacy"), qosUserInitiated: k("kqos_user_initiated"),
              qosUserInteractive: k("kqos_user_interactive"), diskRead: k("kdiskio_bytesread"), diskWritten: k("kdiskio_byteswritten"))
  }

  /// The weights in `directory` for board `boardID`, else its `default.plist`'s.
  static func load(from directory: URL, boardID: String?) -> EnergyCoefficients? {
    func read(_ name: String) -> EnergyCoefficients? {
      (NSDictionary(contentsOf: directory.appendingPathComponent(name)) as? [String: Any]).flatMap(EnergyCoefficients.init(plist:))
    }
    return boardID.flatMap { read("\($0).plist") } ?? read("default.plist")
  }

  /// This Mac's, read once; nil when macOS has none (then no Energy Impact is shown).
  public static let thisMac: EnergyCoefficients? = load(from: URL(fileURLWithPath: "/usr/share/pmenergy"), boardID: boardID())

  /// The Mac's board id (`IOPlatformExpertDevice`'s `board-id`), which names its weights file.
  static func boardID() -> String? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    guard let data = IORegistryEntryCreateCFProperty(service, "board-id" as CFString, kCFAllocatorDefault, 0)?
      .takeRetainedValue() as? Data else { return nil }
    let id = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
    return id.isEmpty ? nil : id
  }
}

/// Energy Impact by process between two censuses, by macOS's energy model: the CPU time each process's work was worth
/// over the time between them (its CPU time weighted by QoS, its wakeups from idle, its disk reads and writes, each by
/// this Mac's weights), in percent (one core busy is about 100). A process busy with CPU alone reads about as its CPU
/// does; one that wakes the CPU often, writes a lot or works in the background reads more or less. (`top`'s POWER is
/// a plainer cut: CPU and 500 µs a wakeup from idle.) A process that started since counts from zero.
public struct ProcessEnergy: Sendable {
  private var previous: [Int32: ProcessCensus.Process] = [:]
  private var previousTime: Date?
  private let coefficients: EnergyCoefficients?
  private let nanosPerTick: Double

  public init(coefficients: EnergyCoefficients? = EnergyCoefficients.thisMac) {
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    self.init(coefficients: coefficients, nanosPerTick: timebase.denom == 0 ? 1 : Double(timebase.numer) / Double(timebase.denom))
  }

  init(coefficients: EnergyCoefficients?, nanosPerTick: Double) {
    self.coefficients = coefficients; self.nanosPerTick = nanosPerTick
  }

  /// Energy Impact by pid since the census before, rounded to a tenth; nil for the first, or on a Mac without weights.
  public mutating func rates(_ census: ProcessCensus, at time: Date) -> [Int32: Double]? {
    defer {
      previous = Dictionary(census.processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
      previousTime = time
    }
    guard let k = coefficients, let before = previousTime else { return nil }
    let interval = time.timeIntervalSince(before)
    guard interval > 0 else { return nil }
    var out: [Int32: Double] = [:]
    for p in census.processes {
      // A pid used again (counters lower than before) starts over.
      let was = previous[p.pid].flatMap { $0.startTime == p.startTime ? $0 : nil }
      out[p.pid] = (Self.cpuSeconds(of: p, since: was, k, nanosPerTick: nanosPerTick) / interval * 1000).rounded() / 10
    }
    return out
  }

  /// The CPU time `p`'s work since `was` is worth, in seconds.
  static func cpuSeconds(of p: ProcessCensus.Process, since was: ProcessCensus.Process?, _ k: EnergyCoefficients, nanosPerTick: Double) -> Double {
    func d(_ now: UInt64, _ before: UInt64?) -> Double { Double(now >= (before ?? 0) ? now - (before ?? 0) : now) }
    func seconds(_ ticks: Double) -> Double { ticks * nanosPerTick / 1e9 }
    let q = p.cpuByQoS, b = was?.cpuByQoS
    let byQoS = k.qosDefault * d(q.default, b?.default)
      + k.qosBackground * (d(q.background, b?.background) + d(q.maintenance, b?.maintenance))
      + k.qosUtility * d(q.utility, b?.utility)
      + k.qosLegacy * d(q.legacy, b?.legacy)
      + k.qosUserInitiated * d(q.userInitiated, b?.userInitiated)
      + k.qosUserInteractive * d(q.userInteractive, b?.userInteractive)
    // CPU time no QoS counted, at the plain CPU weight.
    let rest = max(0, d(p.cpuTicks, was?.cpuTicks) - d(q.total, b?.total))
    return seconds(byQoS + k.cpuTime * rest)
      + k.cpuWakeup * d(p.idleWakeups, was?.idleWakeups)
      + k.diskRead * d(p.diskReadBytes, was?.diskReadBytes)
      + k.diskWritten * d(p.diskWrittenBytes, was?.diskWrittenBytes)
  }
}
