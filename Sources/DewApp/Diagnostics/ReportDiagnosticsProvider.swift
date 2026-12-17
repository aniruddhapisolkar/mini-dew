import AppKit
import DewCore
import DewEngine
import MetricKit
import OSLog

/// The app's side of a report's diagnostics (`ReportDiagnosticsSource`): the flight recorder, Dew's log for this run
/// (`OSLogStore` reads only the current process: macOS gives an app no earlier run's log), Crashpad's dumps in the
/// engine root, MetricKit's payloads, and "Dew is slow right now".
@MainActor
final class ReportDiagnosticsProvider: ReportDiagnosticsSource {
  private weak var services: AppServices?
  /// `<data>/Diagnostics/MetricKit`: each payload MetricKit delivers, kept 7 days.
  let metricKitFolder: URL
  nonisolated static let metricKitKept: TimeInterval = 7 * 24 * 60 * 60

  init(services: AppServices) {
    self.services = services
    metricKitFolder = services.dataDirectory.appendingPathComponent("Diagnostics/MetricKit", isDirectory: true)
    if FlightRecorder.isEnabled {
      MetricKitWatch.shared.start(folder: metricKitFolder)
      Self.keepFreezes(in: services)
    }
  }

  /// The engine's main-thread freezes (on its recorder's thread, once each has ended): kept with the flight recorder's
  /// samples, and a line in the journal. Made with each account's data, so the open account's recorder takes them; one
  /// whose data is closing (`stopped`) takes none.
  private static func keepFreezes(in services: AppServices) {
    DewEngineBootstrap.onMainFreeze { [weak services] record in
      guard let freeze = MainFreeze(engineRecord: record) else { return }
      Task { @MainActor [weak services] in
        guard let recorder = services?.flightRecorder, !recorder.stopped else { return }
        recorder.add(freeze)
        recorder.journal.note(.freeze, note: freeze.lengthNote, at: freeze.time)
      }
    }
  }

  func healthSamples(since: Date) -> [HealthSample] { services?.flightRecorder.samples(since: since) ?? [] }

  func journalEvents(since: Date) -> [JournalEvent] {
    FlightRecorder.isEnabled ? FlightJournal.shared.events(since: since) : []
  }

  func freezes(since: Date) -> [MainFreeze] { services?.flightRecorder.freezes(since: since) ?? [] }

  func settingsFile() -> DewReportAttachment? {
    guard let env = services?.commandSystem?.env else { return nil }
    return ReportSettings.attachment(settings: ReportSettings.values(env: env))
  }

  func freezeTotals() -> MainFreezeTotals? {
    guard FlightRecorder.isEnabled, let engine = services?.engine else { return nil }
    return MainFreezeTotals(engineStats: DewEngineBootstrap.mainFreezes(engine))
  }

  /// The log since `since`, and never from before this account's data opened in this process (another account's may
  /// have been open earlier in the same run: `FlightRecorder.openedAt`).
  func logText(since: Date, limit: Int) async -> String {
    let from = max(since, services?.flightRecorder.openedAt ?? since)
    return await Task.detached(priority: .userInitiated) { Self.readLog(since: from, limit: limit) }.value
  }

  /// Read from the Mac's whole log store (`OSLogStore.local()`), narrowed to this process and Dew's subsystem by the
  /// predicate: macOS then skips the files outside the time asked for. The current-process scope
  /// (`.currentProcessIdentifier`) reads every file in the store whatever the time or predicate: measured 2026-11-12 on
  /// a test Mac (1.1 GB of logs), 12–17 s the first time and 1.2 s after, against 3.7–4.1 s and 0.7–0.8 s. The whole
  /// store needs an administrator account; on another account it's the current-process scope.
  nonisolated static func readLog(since: Date, limit: Int) -> String {
    let started = ContinuousClock.now
    var how = "local"
    defer { FlightRecorder.time("log-read", main: .zero, total: ContinuousClock.now - started, detail: how) }
    let subsystem = "com.dewbrowser.macos"
    let entries: AnySequence<OSLogEntry>
    if let store = try? OSLogStore.local(),
       let found = try? store.getEntries(at: store.position(date: since),
                                         matching: NSPredicate(format: "processIdentifier == %d AND subsystem == %@",
                                                               getpid(), subsystem)) {
      entries = found
    } else if let store = try? OSLogStore(scope: .currentProcessIdentifier),
              let found = try? store.getEntries(at: store.position(date: since),
                                                matching: NSPredicate(format: "subsystem == %@", subsystem)) {
      how = "process"
      entries = found
    } else {
      how = "none"
      return ""
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    var lines: [String] = []
    var bytes = 0
    let pid = getpid()
    for case let entry as OSLogEntryLog in entries {
      // The predicate narrows the read; this keeps it Dew's own lines even if macOS hands back more.
      guard entry.processIdentifier == pid, entry.subsystem == subsystem else { continue }
      let level: String
      switch entry.level {
      case .debug: level = "debug"
      case .info: level = "info"
      case .notice: level = "notice"
      case .error: level = "error"
      case .fault: level = "fault"
      default: level = "log"
      }
      let line = "\(formatter.string(from: entry.date)) [\(entry.category)] \(level): \(entry.composedMessage)"
      lines.append(line)
      bytes += line.utf8.count + 1
      // The newest lines matter most: drop the oldest past twice the limit (redaction can only shorten them).
      while bytes > limit * 2, !lines.isEmpty { bytes -= lines.removeFirst().utf8.count + 1 }
    }
    var text = ReportRedaction.text(lines.joined(separator: "\n"))
    if text.utf8.count > limit {
      let tail = text.utf8.suffix(limit)
      text = String(decoding: tail, as: UTF8.self)
      if let newline = text.firstIndex(of: "\n") { text = String(text[text.index(after: newline)...]) }
    }
    return text
  }

  /// Crashpad's database is the engine root itself (CEF's `root_cache_path`): its `pending`, `completed` and `new`
  /// folders. With no upload address, a dump stays in `pending`.
  /// The engine root is the process's, every account's: only dumps written while this account's data was open (this
  /// run, or an earlier one: `FlightRecorder.wasOpen`), so one account's sheet never offers another's.
  func helperCrashDumps(since: Date) -> [URL] {
    guard let services, let root = DewEngineBootstrap.engineRoot(services.engine) else { return [] }
    let recorder = services.flightRecorder
    return LocalReportFiles.list(in: ["pending", "completed", "new"].map { root.appendingPathComponent($0, isDirectory: true) },
                                 extensions: ["dmp"], since: since, limit: 50)
      .filter { LocalReportFiles.modified($0).map(recorder.wasOpen(at:)) ?? false }
  }

  func metricKitPayloads(since: Date) -> [URL] {
    LocalReportFiles.list(in: [metricKitFolder], extensions: ["json"], since: since)
  }

  func captureSlow() async -> [DewReportAttachment] {
    guard let services else { return [] }
    FlightJournal.shared.note(.slow)
    // For the measurement (`--flight-recorder-timing`): the CPU `sample` takes, and how late the main thread runs
    // meanwhile (a 50 ms timer's worst lateness).
    var childrenBefore = rusage()
    getrusage(RUSAGE_CHILDREN, &childrenBefore)
    var lateness: Duration = .zero
    var last = ContinuousClock.now
    let probe = FlightRecorder.timing ? Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
      let now = ContinuousClock.now
      lateness = max(lateness, now - last - .milliseconds(50))
      last = now
    } : nil
    let captureStart = ContinuousClock.now
    defer {
      probe?.invalidate()
      var childrenAfter = rusage()
      getrusage(RUSAGE_CHILDREN, &childrenAfter)
      func secs(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
      let cpu = (secs(childrenAfter.ru_utime) + secs(childrenAfter.ru_stime)) - (secs(childrenBefore.ru_utime) + secs(childrenBefore.ru_stime))
      FlightRecorder.time("slow-capture", main: lateness, total: ContinuousClock.now - captureStart,
                          detail: String(format: "sample-cpu=%.2fs (main = worst lateness of a 50 ms timer)", cpu))
    }
    let census = await services.recordHealth(refreshSites: true)
    let gpu = census.processes.first { $0.type == "gpu-process" }?.pid
    let targets: [(String, Int32)] = [("Dew", getpid())] + (gpu.map { [("GPU", $0)] } ?? [])
    async let samples = withTaskGroup(of: (String, String?).self) { group in
      for (name, pid) in targets { group.addTask { (name, await Self.sample(pid: pid, seconds: 3)) } }
      var out: [(String, String)] = []
      for await (name, text) in group { if let text { out.append((name, text)) } }
      return out.sorted { $0.0 < $1.0 }
    }
    // A health sample every second meanwhile (ten in all), in the recorder with the others.
    for _ in 0..<10 {
      try? await Task.sleep(for: .seconds(1))
      await services.recordHealth()
    }
    return await samples.map { name, text in
      DewReportAttachment(kind: .sample, name: "sample-\(name.lowercased()).txt", text: ReportRedaction.text(text))
    }
  }

  /// `/usr/bin/sample <pid> <seconds>`: a process's call stacks, about a thousand times a second (no administrator
  /// needed for one's own processes). Given up on after 30 s.
  nonisolated static func sample(pid: Int32, seconds: Int) async -> String? {
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("dew-sample-\(pid)-\(UUID().uuidString).txt")
    defer { try? FileManager.default.removeItem(at: out) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
    process.arguments = [String(pid), String(seconds), "-file", out.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let deadline = Date().addingTimeInterval(30)
    while process.isRunning {
      if Date() > deadline { process.terminate(); return nil }
      try? await Task.sleep(for: .milliseconds(200))
    }
    guard process.terminationStatus == 0, let data = try? Data(contentsOf: out) else { return nil }
    return String(decoding: data.prefix(DewReportLimits.attachment), as: UTF8.self)
  }
}

/// MetricKit's diagnostics (crashes, hangs, CPU and disk-write exceptions), delivered by macOS about once a day: each
/// payload is kept as JSON for 7 days, for a report to attach.
final class MetricKitWatch: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
  static let shared = MetricKitWatch()
  private let lock = NSLock()
  private var folder: URL?
  private var started = false

  func start(folder: URL) {
    lock.lock()
    self.folder = folder
    let first = !started
    started = true
    lock.unlock()
    LocalReportFiles.prune(folder, before: Date().addingTimeInterval(-ReportDiagnosticsProvider.metricKitKept))
    if first { MXMetricManager.shared.add(self) }
  }

  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    lock.lock(); let folder = self.folder; lock.unlock()
    guard let folder else { return }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    for (i, payload) in payloads.enumerated() {
      try? payload.jsonRepresentation().write(to: folder.appendingPathComponent("\(stamp)-\(i).json"), options: .atomic)
    }
  }
}
