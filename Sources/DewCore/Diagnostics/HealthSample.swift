import Darwin
import Foundation

// The flight recorder: what Dew and the Mac were doing, recorded
// before anyone asks, so a report can show the last two hours. A sample every 30 s on the census tick, about 1 KB;
// 24 hours kept in the profile's folder. Counts, sizes, rates and sites only: never an address, a title or page text.

/// One sample: Dew's processes by kind, the five largest renderers and the busiest one, the Mac, and Dew's own counts.
public struct HealthSample: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable, CaseIterable {
    case browser, renderer, gpu, utility, extensionProcess = "extension", other

    /// A census process's kind: Chromium's `--type=`, an extension's renderer apart.
    public init(_ process: ProcessCensus.Process) {
      switch process.type {
      case "": self = .browser
      case "renderer": self = process.isExtension ? .extensionProcess : .renderer
      case "gpu-process": self = .gpu
      case "utility": self = .utility
      default: self = .other
      }
    }
  }

  /// The processes of one kind, together.
  public struct Group: Codable, Sendable, Equatable {
    public var kind: Kind
    public var count: Int
    /// Physical footprint, bytes (Activity Monitor's Memory).
    public var footprint: UInt64
    /// CPU since the last sample, in percent of one core (200: two cores busy the whole time).
    public var cpu: Double
    /// The kernel's billed energy since the last sample, in its own units (shown relative to the rest).
    public var energy: UInt64
    /// Interrupt wakeups per second.
    public var wakeups: Double
    public var diskRead: UInt64
    public var diskWritten: UInt64

    public init(kind: Kind, count: Int = 0, footprint: UInt64 = 0, cpu: Double = 0, energy: UInt64 = 0, wakeups: Double = 0,
                diskRead: UInt64 = 0, diskWritten: UInt64 = 0) {
      self.kind = kind; self.count = count; self.footprint = footprint; self.cpu = cpu; self.energy = energy
      self.wakeups = wakeups; self.diskRead = diskRead; self.diskWritten = diskWritten
    }

    enum CodingKeys: String, CodingKey {
      case kind = "k", count = "n", footprint = "mem", cpu, energy = "e", wakeups = "wk", diskRead = "dr", diskWritten = "dw"
    }
  }

  /// A renderer: the site of a page it draws (`example.com +2` when it draws several), its footprint, its CPU since the
  /// last sample, and whether a page it draws is on screen.
  public struct Renderer: Codable, Sendable, Equatable {
    public var site: String?
    public var footprint: UInt64
    /// Percent of one core since the last sample (nil in a first sample, which has no rates).
    public var cpu: Double?
    /// A page it draws is really on screen: in a window that isn't minimized, covered or on another desktop, with Dew
    /// not hidden (nil: no page of Dew's is known to use it).
    public var shown: Bool?
    /// The busiest renderer only, each when it applies (nil otherwise): a page it draws is a favorite, one is marked
    /// "Keep loaded", and what keeps its hidden pages loaded (`HealthSample.Keep.reasons`).
    public var favorite: Bool?
    public var keepLoaded: Bool?
    public var kept: [String]?
    public init(site: String?, footprint: UInt64, cpu: Double? = nil, shown: Bool? = nil) {
      self.site = site; self.footprint = footprint; self.cpu = cpu; self.shown = shown
    }
    enum CodingKeys: String, CodingKey { case site = "s", footprint = "mem", cpu, shown = "v", favorite = "f", keepLoaded = "kl", kept = "kr" }

    /// `keep` on the renderer, leaving out what doesn't apply.
    mutating func apply(_ keep: Keep) {
      favorite = keep.favorite ? true : nil
      keepLoaded = keep.keepLoaded ? true : nil
      kept = keep.reasons.isEmpty ? nil : keep.reasons
    }
  }

  /// What keeps a renderer's pages loaded (`TabRuntime.rendererKeep`): whether one is a favorite or marked "Keep loaded",
  /// and for its hidden pages, at most two of: "unloading-off" ("Unload unused pages" is off and nothing else keeps it),
  /// "due" (the automatic pass would free it now), "favorite" or a `SuspensionPolicy.StayReason`, "waiting" (only its
  /// wait keeps it), in that order.
  public struct Keep: Sendable, Equatable {
    public var favorite: Bool
    public var keepLoaded: Bool
    public var reasons: [String]
    public init(favorite: Bool, keepLoaded: Bool, reasons: [String]) {
      self.favorite = favorite; self.keepLoaded = keepLoaded; self.reasons = reasons
    }
  }

  /// What Dew knows of a renderer's pages, for a sample: the site of the pages it draws (none for private pages and
  /// pages that aren't web addresses) and whether one of them is really on screen (`TabRuntime.rendererLabels`).
  public struct RendererLabel: Sendable, Equatable {
    public var site: String?
    public var shown: Bool
    public init(site: String?, shown: Bool) { self.site = site; self.shown = shown }
  }

  /// The Mac when the sample was taken.
  public struct Mac: Codable, Sendable, Equatable {
    /// `ProcessInfo.ThermalState`: 0 nominal, 1 fair, 2 serious, 3 critical.
    public var thermal: Int
    public var lowPower: Bool
    /// On battery (nil: no battery).
    public var onBattery: Bool?
    /// macOS's memory pressure: 1 normal, 2 warning, 4 critical.
    public var pressure: Int
    /// Seconds since the Mac last woke (or booted).
    public var sinceWake: Double?
    public init(thermal: Int = 0, lowPower: Bool = false, onBattery: Bool? = nil, pressure: Int = 1, sinceWake: Double? = nil) {
      self.thermal = thermal; self.lowPower = lowPower; self.onBattery = onBattery; self.pressure = pressure; self.sinceWake = sinceWake
    }
    enum CodingKeys: String, CodingKey { case thermal = "th", lowPower = "lp", onBattery = "bat", pressure = "pr", sinceWake = "wake" }
  }

  /// Dew's own counts.
  public struct Dew: Codable, Sendable, Equatable {
    public var windows: Int
    public var workspaces: Int
    public var pages: Int
    /// Pages with a running browser (not freed or not yet loaded).
    public var loaded: Int
    public var media: Int
    public var agents: Int
    public init(windows: Int = 0, workspaces: Int = 0, pages: Int = 0, loaded: Int = 0, media: Int = 0, agents: Int = 0) {
      self.windows = windows; self.workspaces = workspaces; self.pages = pages; self.loaded = loaded; self.media = media; self.agents = agents
    }
    enum CodingKeys: String, CodingKey { case windows = "win", workspaces = "ws", pages = "p", loaded = "ld", media = "md", agents = "ag" }
  }

  public var time: Date
  /// Seconds the rates cover (0 for a first sample, which has no rates).
  public var interval: Double
  public var groups: [Group]
  public var renderers: [Renderer]
  /// The page renderer that used the most CPU since the last sample, when it used at least `HealthSampler.busiestFloor`:
  /// one busy for a while needn't be one of the largest. Extensions' renderers are left out, as from `renderers`: their
  /// CPU is the extension group's.
  public var busiest: Renderer?
  public var mac: Mac
  public var dew: Dew

  public init(time: Date, interval: Double, groups: [Group], renderers: [Renderer] = [], busiest: Renderer? = nil, mac: Mac = Mac(),
              dew: Dew = Dew()) {
    self.time = time; self.interval = interval; self.groups = groups; self.renderers = renderers; self.busiest = busiest
    self.mac = mac; self.dew = dew
  }

  enum CodingKeys: String, CodingKey {
    case time = "t", interval = "i", groups = "g", renderers = "r", busiest = "b", mac = "m", dew = "d"
  }

  public var footprint: UInt64 { groups.reduce(0) { $0 + $1.footprint } }
  public var cpu: Double { groups.reduce(0) { $0 + $1.cpu } }
  public var energy: UInt64 { groups.reduce(0) { $0 + $1.energy } }
  public func group(_ kind: Kind) -> Group? { groups.first { $0.kind == kind } }
}

/// Turns censuses into samples: rates are the change in each process's lifetime counters since the previous census.
/// A process that started since then counts from zero; one that exited takes its last interval with it.
public struct HealthSampler: Sendable {
  struct Counters: Sendable {
    var cpuTicks: UInt64, energy: UInt64, wakeups: UInt64, read: UInt64, written: UInt64
    init(_ p: ProcessCensus.Process) {
      cpuTicks = p.cpuTicks; energy = p.billedEnergy; wakeups = p.wakeups; read = p.diskReadBytes; written = p.diskWrittenBytes
    }
    static let zero = Counters(ProcessCensus.Process(pid: 0, type: "", footprintBytes: 0))
  }

  var previous: [Int32: Counters] = [:]
  var previousTime: Date?
  /// Nanoseconds per mach tick (rusage's CPU times are ticks: 125/3 on Apple silicon, 1 on Intel).
  let nanosPerTick: Double

  public init() {
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    nanosPerTick = timebase.denom == 0 ? 1 : Double(timebase.numer) / Double(timebase.denom)
  }

  init(nanosPerTick: Double) { self.nanosPerTick = nanosPerTick }

  /// The least CPU, in percent of one core, that names a sample's busiest renderer: below it, nothing is busy.
  public static let busiestFloor = 5.0

  /// The sample for `census` at `time`. `labels` says what Dew knows of a renderer's pages, by its pid.
  public mutating func sample(_ census: ProcessCensus, at time: Date, mac: HealthSample.Mac = .init(), dew: HealthSample.Dew = .init(),
                              labels: [Int32: HealthSample.RendererLabel] = [:],
                              keep: (Int32) -> HealthSample.Keep? = { _ in nil }) -> HealthSample {
    let interval = previousTime.map { max(0, time.timeIntervalSince($0)) } ?? 0
    var groups: [HealthSample.Kind: HealthSample.Group] = [:]
    var next: [Int32: Counters] = [:]
    var cpuByPID: [Int32: Double] = [:]
    for process in census.processes {
      let kind = HealthSample.Kind(process)
      var group = groups[kind] ?? HealthSample.Group(kind: kind)
      group.count += 1
      group.footprint += process.footprintBytes
      let now = Counters(process)
      next[process.pid] = now
      if interval > 0 {
        let before = previous[process.pid] ?? .zero
        func delta(_ a: UInt64, _ b: UInt64) -> UInt64 { a >= b ? a - b : a }  // a reused pid starts over
        let cpuNanos: Double = Double(delta(now.cpuTicks, before.cpuTicks)) * nanosPerTick
        let wallNanos: Double = interval * 1e9
        let cpu = cpuNanos / wallNanos * 100
        group.cpu += cpu
        cpuByPID[process.pid] = cpu
        group.energy += delta(now.energy, before.energy)
        group.wakeups += Double(delta(now.wakeups, before.wakeups)) / interval
        group.diskRead += delta(now.read, before.read)
        group.diskWritten += delta(now.written, before.written)
      }
      groups[kind] = group
    }
    previous = next
    previousTime = time
    let ordered = HealthSample.Kind.allCases.compactMap { groups[$0] }.map { group -> HealthSample.Group in
      var g = group
      g.cpu = (g.cpu * 10).rounded() / 10
      g.wakeups = g.wakeups.rounded()
      return g
    }
    let all = census.processes.filter { HealthSample.Kind($0) == .renderer }
    func renderer(_ p: ProcessCensus.Process) -> HealthSample.Renderer {
      let label = labels[p.pid]
      return HealthSample.Renderer(site: label?.site, footprint: p.footprintBytes, cpu: cpuByPID[p.pid].map { ($0 * 10).rounded() / 10 },
                                   shown: label?.shown)
    }
    let largest = all.sorted { $0.footprintBytes > $1.footprintBytes }.prefix(5).map(renderer)
    // What keeps it loaded is asked of the busiest renderer alone, so a quiet sample asks nothing.
    let busiest = all.max { (cpuByPID[$0.pid] ?? 0) < (cpuByPID[$1.pid] ?? 0) }
      .flatMap { p -> HealthSample.Renderer? in
        guard (cpuByPID[p.pid] ?? 0) >= Self.busiestFloor else { return nil }
        var r = renderer(p)
        if let k = keep(p.pid) { r.apply(k) }
        return r
      }
    return HealthSample(time: time, interval: (interval * 10).rounded() / 10, groups: ordered, renderers: Array(largest), busiest: busiest,
                        mac: mac, dew: dew)
  }
}
