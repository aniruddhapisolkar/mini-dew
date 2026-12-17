import Darwin
import Foundation
import IOKit.ps
import os

/// Keeps the samples, the journal and the main-thread freezes (`MainFreeze`): the last 24 hours in memory, and in `<profile>/Diagnostics/flight.jsonl`, one JSON
/// object a line. What's new is appended every 5 minutes and at quit (a crash loses at most 5 minutes, and a write is a
/// few KB, not the whole day); the file is rewritten with only the last 24 hours once a launch, and when a run has
/// appended 4 MB. It also keeps when this account's data was open (`spans`): Crashpad's dumps and this run's log are the
/// process's, every account's, so a report offers only what was written while this account's data was open.
@MainActor
public final class FlightRecorder {
  public static let sampleInterval: TimeInterval = 30
  public static let kept: TimeInterval = 24 * 60 * 60
  public static let writeEvery: TimeInterval = 5 * 60
  /// Appended this much in one run, the file is rewritten with the last 24 hours only.
  public static let compactAfter = 4 * 1024 * 1024
  /// What a report attaches by default.
  public static let reportWindow: TimeInterval = 2 * 60 * 60

  public let journal: FlightJournal
  public private(set) var samples: [HealthSample] = []
  /// Main-thread freezes the engine recorded, oldest first (at most 6 an hour: the engine's limit).
  public private(set) var freezes: [MainFreeze] = []
  public let file: URL?
  /// Earlier times this account's data was open (from the file), within the last 24 hours; the current one is
  /// `openedAt` until now.
  public private(set) var spans: [DateInterval] = []
  public let openedAt: Date
  /// This data opened in place of another account's (not at launch): the other account's renderers can still crash as
  /// they close, so the first `switchGrace` seconds aren't counted as this account's (`wasOpen`).
  public let openedBySwitch: Bool
  public static let switchGrace: TimeInterval = 10
  private var sampler = HealthSampler()
  private var lastWrite: Date
  private var savedSamplesUpTo: Date = .distantPast
  private var savedEventsUpTo: Date = .distantPast
  private var savedFreezesUpTo: Date = .distantPast
  private var appended = 0
  /// Another account's data opened (or Dew is quitting): a load still reading the file off the main thread doesn't
  /// merge it into the shared journal or rewrite the file when it comes back (`apply`).
  public private(set) var stopped = false
  private let clock: () -> Date
  nonisolated private static let writer = DispatchQueue(label: "dew.flight-recorder.write", qos: .utility)

  /// When Dew launched lately, from what every account shares (the Mac's defaults): a span can't reach past the next
  /// launch, so a crashed run's extension never takes in the next run's time, whichever account it opened.
  let launches: [Date]

  public init(folder: URL?, journal: FlightJournal = .shared, openedBySwitch: Bool = false, launches: [Date] = [],
              clock: @escaping () -> Date = Date.init) {
    self.launches = launches.sorted()
    self.file = folder?.appendingPathComponent("flight.jsonl")
    self.journal = journal
    self.clock = clock
    self.lastWrite = clock()
    self.openedAt = clock()
    self.openedBySwitch = openedBySwitch
  }

  /// One line of the file: a sample, an event, a main-thread freeze (`f`), or a span of this account's data being open (`[start, until]`; the last
  /// line for a start wins). `closed`: the span ended there (Dew quit, or another account's data opened). An unclosed
  /// one ended in a crash or a force-quit, up to `writeEvery` after its last line, so it reaches that far. `sw`: it
  /// opened in place of another account's data (its first `switchGrace` seconds aren't this account's).
  struct Line: Codable, Sendable {
    var s: HealthSample?
    var e: JournalEvent?
    var f: MainFreeze?
    var span: [Double]?
    var closed: Bool?
    var sw: Bool?
  }

  nonisolated static func encoder() -> JSONEncoder {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .custom { date, encoder in
      var c = encoder.singleValueContainer()
      try c.encode((date.timeIntervalSince1970 * 10).rounded() / 10)
    }
    return e
  }

  nonisolated static func decoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .secondsSince1970
    return d
  }

  /// What a file holds, read off the main thread (`parse`).
  struct Parsed: Sendable {
    var samples: [HealthSample] = []
    var events: [JournalEvent] = []
    var freezes: [MainFreeze] = []
    var spanEnds: [Double: SpanEnd] = [:]
  }
  struct SpanEnd: Sendable { var end: Double; var closed: Bool; var bySwitch: Bool }

  nonisolated static func parse(_ data: Data, since: Date) -> Parsed {
    let decoder = decoder()
    var out = Parsed()
    for line in data.split(separator: UInt8(ascii: "\n")) {
      guard let item = try? decoder.decode(Line.self, from: Data(line)) else { continue }
      if let s = item.s, s.time >= since { out.samples.append(s) }
      if let e = item.e, e.time >= since { out.events.append(e) }
      if let f = item.f, f.time >= since { out.freezes.append(f) }
      if let span = item.span, span.count == 2 {
        let known = out.spanEnds[span[0]]
        out.spanEnds[span[0]] = SpanEnd(end: max(known?.end ?? 0, span[1]), closed: (known?.closed ?? false) || item.closed == true,
                                        bySwitch: (known?.bySwitch ?? false) || item.sw == true)
      }
    }
    out.samples.sort { $0.time < $1.time }
    out.events.sort { $0.time < $1.time }
    out.freezes.sort { $0.time < $1.time }
    return out
  }

  /// Earlier runs' samples, events and spans within the last 24 hours; then the file is rewritten with only those. Read
  /// and decoded off the main thread (a full day is about 3,000 lines); only the merge happens on it.
  public func loadInBackground() async {
    let start = ContinuousClock.now
    let since = clock().addingTimeInterval(-Self.kept)
    let file = self.file
    let parsed = await Task.detached(priority: .utility) { () -> Parsed? in
      guard let file, let data = try? Data(contentsOf: file) else { return nil }
      return Self.parse(data, since: since)
    }.value
    let mainStart = ContinuousClock.now
    apply(parsed)
    Self.time("load", main: ContinuousClock.now - mainStart, total: ContinuousClock.now - start,
              detail: "\(parsed?.samples.count ?? 0) samples")
  }

  /// The same, on the calling thread (tests).
  public func load() {
    let since = clock().addingTimeInterval(-Self.kept)
    apply(file.flatMap { try? Data(contentsOf: $0) }.map { Self.parse($0, since: since) })
  }

  /// This data is closing: what a load brings back afterwards is dropped (`stopped`).
  public func stop() { stopped = true }

  private func apply(_ parsed: Parsed?) {
    guard !stopped else { return }
    defer { compact(sync: false) }
    guard let parsed else { return }
    let firstNow = samples.first?.time ?? .distantFuture
    samples = parsed.samples.filter { $0.time < firstNow } + samples
    let firstFreeze = freezes.first?.time ?? .distantFuture
    freezes = parsed.freezes.filter { $0.time < firstFreeze } + freezes
    savedFreezesUpTo = max(savedFreezesUpTo, parsed.freezes.last?.time ?? .distantPast)
    journal.restore(parsed.events)
    spans = parsed.spanEnds.map { start, info in
      // Unclosed: the run ended in a crash or a force-quit, at most `writeEvery` after its last line (a few seconds on).
      var end = info.closed ? info.end : info.end + Self.writeEvery + Self.sampleInterval
      if let next = launches.first(where: { $0.timeIntervalSince1970 > info.end }) { end = min(end, next.timeIntervalSince1970) }
      // Opened by a switch: the other account's last crashes belong to it.
      let from = info.bySwitch ? min(start + Self.switchGrace, end) : start
      return DateInterval(start: Date(timeIntervalSince1970: from), end: Date(timeIntervalSince1970: max(from, min(end, openedAt.timeIntervalSince1970))))
    }
    .filter { $0.end >= clock().addingTimeInterval(-Self.kept) && $0.start < openedAt }
    .sorted { $0.start < $1.start }
  }

  /// `--no-flight-recorder`: no samples, no file, no MetricKit (and a copy without `crash_reporter.cfg`, no Crashpad):
  /// the "off" side when measuring what it costs.
  nonisolated public static let isEnabled = !ProcessInfo.processInfo.arguments.contains("--no-flight-recorder")
  /// `--flight-recorder-timing`: how long the recorder's main-thread work takes, in Dew's log (category `flight`).
  nonisolated public static let timing = ProcessInfo.processInfo.arguments.contains("--flight-recorder-timing")
  nonisolated static let log = Logger(subsystem: "com.dewbrowser.macos", category: "flight")

  nonisolated public static func time(_ what: String, main: Duration, total: Duration? = nil, detail: @autoclosure () -> String = "") {
    guard timing else { return }
    let detail = detail()
    func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
    let totalText = total.map { String(format: " total=%.2fms", ms($0)) } ?? ""
    log.notice("flight-timing \(what, privacy: .public) main=\(String(format: "%.2f", ms(main)), privacy: .public)ms\(totalText, privacy: .public) \(detail, privacy: .public)")
  }

  /// Whether this account's data was open at `date` (now included). By the clock: a clock set back or forward between
  /// runs can make a dump's time fall outside.
  public func wasOpen(at date: Date) -> Bool {
    let from = openedBySwitch ? openedAt.addingTimeInterval(Self.switchGrace) : openedAt
    if date >= from && date <= clock() { return true }
    return spans.contains { $0.contains(date) }
  }

  /// A sample from `census`; written out when the last write is 5 minutes old.
  @discardableResult
  public func record(_ census: ProcessCensus, mac: HealthSample.Mac, dew: HealthSample.Dew,
                     labels: [Int32: HealthSample.RendererLabel] = [:],
                     keep: (Int32) -> HealthSample.Keep? = { _ in nil }) -> HealthSample {
    let now = clock()
    let sample = sampler.sample(census, at: now, mac: mac, dew: dew, labels: labels, keep: keep)
    samples.append(sample)
    let since = now.addingTimeInterval(-Self.kept)
    if let first = samples.firstIndex(where: { $0.time >= since }), first > 0 { samples.removeFirst(first) }
    if now.timeIntervalSince(lastWrite) >= Self.writeEvery { save() }
    return sample
  }

  public func samples(since: Date) -> [HealthSample] { samples.filter { $0.time >= since } }

  /// A freeze the engine recorded: kept with the samples, written with the next write.
  public func add(_ freeze: MainFreeze) {
    freezes.append(freeze)
    let since = clock().addingTimeInterval(-Self.kept)
    if let first = freezes.firstIndex(where: { $0.time >= since }), first > 0 { freezes.removeFirst(first) }
  }

  public func freezes(since: Date) -> [MainFreeze] { freezes.filter { $0.time >= since } }

  /// Appends what's new off the main thread (or rewrites the file, past `compactAfter`).
  public func save() { write(sync: false, closing: false) }

  /// At quit, or another account's data opening: written before returning, and this account's span closed there.
  public func saveNow() { write(sync: true, closing: true) }

  private var closing = false

  private func write(sync: Bool, closing: Bool) {
    let start = ContinuousClock.now
    lastWrite = clock()
    self.closing = closing
    guard let file else { return }
    if appended >= Self.compactAfter { return compact(sync: sync) }
    // On the main thread only what's new is picked (a few samples); encoding and writing are the writer queue's.
    let newSamples = samples.filter { $0.time > savedSamplesUpTo }
    let newEvents = journal.events().filter { $0.time > savedEventsUpTo }
    let newFreezes = freezes.filter { $0.time > savedFreezesUpTo }
    savedSamplesUpTo = newSamples.last?.time ?? savedSamplesUpTo
    savedEventsUpTo = newEvents.map(\.time).max() ?? savedEventsUpTo
    savedFreezesUpTo = newFreezes.map(\.time).max() ?? savedFreezesUpTo
    let lines = newSamples.map { Line(s: $0) } + newEvents.map { Line(e: $0) } + newFreezes.map { Line(f: $0) } + [currentSpan()]
    // About a kilobyte a line: counted ahead, so the compaction check needn't wait for the encoder.
    appended += lines.count * 1_000 + newFreezes.count * 8_000  // a freeze's stacks: several kilobytes
    let work = {
      guard let data = Self.encode(lines) else { return }
      Self.append(data, to: file)
    }
    if sync { Self.writer.sync(execute: work) } else { Self.writer.async(execute: work) }
    Self.time("write", main: ContinuousClock.now - start, detail: "\(lines.count) lines\(sync ? " (sync)" : "")")
  }

  private func currentSpan() -> Line {
    Line(span: [openedAt.timeIntervalSince1970, clock().timeIntervalSince1970].map { ($0 * 10).rounded() / 10 },
         closed: closing ? true : nil, sw: openedBySwitch ? true : nil)
  }

  /// The file rewritten with the last 24 hours only.
  private func compact(sync: Bool) {
    guard let file else { return }
    let since = clock().addingTimeInterval(-Self.kept)
    let events = journal.events(since: since)
    savedSamplesUpTo = samples.last?.time ?? savedSamplesUpTo
    savedEventsUpTo = events.map(\.time).max() ?? savedEventsUpTo
    let keptFreezes = freezes.filter { $0.time >= since }
    savedFreezesUpTo = keptFreezes.map(\.time).max() ?? savedFreezesUpTo
    // Earlier spans as loaded (their ends already reach as far as they can): closed, so they aren't extended again.
    let earlier = spans.map { Line(span: [$0.start.timeIntervalSince1970, $0.end.timeIntervalSince1970], closed: true) }
    let start = ContinuousClock.now
    let lines = samples.filter { $0.time >= since }.map { Line(s: $0) } + events.map { Line(e: $0) } + keptFreezes.map { Line(f: $0) }
      + earlier + [currentSpan()]
    appended = 0
    let work = {
      guard let data = Self.encode(lines) else { return }
      try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? data.write(to: file, options: .atomic)
    }
    if sync { Self.writer.sync(execute: work) } else { Self.writer.async(execute: work) }
    Self.time("compact", main: ContinuousClock.now - start, detail: "\(lines.count) lines\(sync ? " (sync)" : "")")
  }

  /// Until every queued write has landed (tests).
  nonisolated static func waitForWrites() { writer.sync {} }

  nonisolated static func encode(_ lines: [Line]) -> Data? {
    let encoder = encoder()
    var out = Data()
    for line in lines {
      guard let data = try? encoder.encode(line) else { continue }
      out.append(data)
      out.append(UInt8(ascii: "\n"))
    }
    return out.isEmpty ? nil : out
  }

  nonisolated static func append(_ data: Data, to file: URL) {
    let fm = FileManager.default
    if !fm.fileExists(atPath: file.path) {
      try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? data.write(to: file, options: .atomic)
      return
    }
    guard let handle = try? FileHandle(forWritingTo: file) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: data)
  }
}

/// The Mac's side of a sample.
public enum MacHealth {
  public static func current(now: Date = Date()) -> HealthSample.Mac {
    let info = ProcessInfo.processInfo
    return HealthSample.Mac(thermal: info.thermalState.rawValue, lowPower: info.isLowPowerModeEnabled, onBattery: onBattery(),
                            pressure: pressureLevel(), sinceWake: lastWake().map { max(0, now.timeIntervalSince($0)) })
  }

  /// On battery, on power, or nil for a Mac without a battery.
  public static func onBattery() -> Bool? {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef], !list.isEmpty,
          let type = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String? else { return nil }
    return type == kIOPMBatteryPowerKey
  }

  /// `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warning, 4 critical.
  public static func pressureLevel() -> Int {
    var level: Int32 = 1
    var size = MemoryLayout<Int32>.size
    guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return 1 }
    return Int(level)
  }

  /// When the Mac last woke (`kern.waketime`), or booted if it hasn't slept since.
  public static func lastWake() -> Date? {
    func time(_ name: String) -> Date? {
      var value = timeval()
      var size = MemoryLayout<timeval>.size
      guard sysctlbyname(name, &value, &size, nil, 0) == 0, value.tv_sec > 0 else { return nil }
      return Date(timeIntervalSince1970: Double(value.tv_sec) + Double(value.tv_usec) / 1e6)
    }
    return time("kern.waketime") ?? time("kern.boottime")
  }
}
