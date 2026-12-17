import DewCore
import Foundation
import Observation

/// What a problem report can carry from the Mac besides Dew's crash report, gathered when the sheet opens: each part is
/// a row with its own tick, and what's ticked is sent, redacted as the person sees it. Defaults: health, recent
/// problems, Dew's settings and the log on; crash dumps, macOS's reports and the page's errors off. Every send asks again. The freeze recorder's counts
/// and the last day's main-thread freezes (freezes.txt) go with Dew's health (in every problem report).
@Observable @MainActor
final class ReportBundle {
  static let window = FlightRecorder.reportWindow
  static let dumpWindow: TimeInterval = 24 * 60 * 60
  static let payloadWindow: TimeInterval = 7 * 24 * 60 * 60
  static let logLimit = 1 * 1024 * 1024
  static let dumpsAtMost = 3
  static let payloadsAtMost = 5

  var samples: [HealthSample] = []
  var events: [JournalEvent] = []
  var freezes: [MainFreeze] = []
  /// Dew's log: read from when the sheet opens, waited for by Send.
  let logReading = ReportLogReading()
  /// nil while it's being read.
  var log: String? { logReading.text }
  var dumps: [(url: URL, bytes: Int)] = []
  var payloads: [(url: URL, bytes: Int)] = []
  var slow: [DewReportAttachment] = []
  var capturingSlow = false
  /// "Dew is slow right now" was asked for and macOS gave no samples (it can refuse to let one process read another).
  var slowFailed = false
  /// The files as they'd be sent, built once when what they're made of arrives (never on a redraw): each keystroke in
  /// the sheet reads only their sizes. Crash dumps are read only at Send and See everything.
  private(set) var healthFile: DewReportAttachment?
  private(set) var journalFile: DewReportAttachment?
  private(set) var freezesFile: DewReportAttachment?
  /// Dew's settings (`ReportSettings`), read when the sheet opens.
  private(set) var settingsFile: DewReportAttachment?
  /// The page in front's errors (`ReportPageErrorsReading`), read when the sheet opens; nil with none to offer.
  var pageErrors: ReportPageErrorsReading.Found?
  var logFile: DewReportAttachment? { logReading.file }
  private(set) var payloadFiles: [DewReportAttachment] = []
  /// Dew's crash report as a file, built once when the sheet finds it (`setCrash`).
  private(set) var crashFile: DewReportAttachment?

  func setCrash(_ crash: ReportCrashAttachment?) {
    crashFile = crash.flatMap { $0.tooLarge ? nil : DewReportAttachment(kind: .crash, name: $0.name, text: $0.redacted) }
  }

  var includeHealth = true
  var includeProblems = true
  var includeSettings = true
  /// Unticked while Send waits for the log: the report goes now, without it.
  var includeLog = true {
    didSet { if !includeLog { logReading.stopWaiting() } }
  }
  var includeDumps = false
  var includePayloads = false
  var includeSlow = true
  /// Unticked on every sheet, never remembered: the person opts in each time.
  var includePageErrors = false

  var problems: [String] { FlightJournal.problems(in: events) }
  var dumpBytes: Int { dumps.reduce(0) { $0 + $1.bytes } }
  var payloadBytes: Int { payloads.reduce(0) { $0 + $1.bytes } }

  func load(_ source: (any ReportDiagnosticsSource)?, slow wantsSlow: Bool, now: Date = Date()) async {
    guard let source else { logReading.none(); return }
    let started = ContinuousClock.now
    let since = now.addingTimeInterval(-Self.window)
    // The log first, the slowest part (macOS's log store), and shown as soon as it's in.
    logReading.start {
      let text = await source.logText(since: since, limit: Self.logLimit)
      FlightRecorder.time("log-ready", main: .zero, total: ContinuousClock.now - started, detail: "\(text.utf8.count) bytes")
      return text
    }
    takeFlight(source, since: since, now: now)
    FlightRecorder.time("sheet-rows", main: ContinuousClock.now - started, detail: "\(samples.count) samples, \(events.count) events")
    dumps = Self.sized(source.helperCrashDumps(since: now.addingTimeInterval(-Self.dumpWindow)).prefix(Self.dumpsAtMost))
    payloads = Self.sized(source.metricKitPayloads(since: now.addingTimeInterval(-Self.payloadWindow)).prefix(Self.payloadsAtMost))
    let payloadURLs = payloads.map(\.url)
    payloadFiles = await Task.detached(priority: .userInitiated) {
      payloadURLs.compactMap { url -> DewReportAttachment? in
        guard let data = try? Data(contentsOf: url) else { return nil }
        return DewReportAttachment(kind: .metrickit, name: url.lastPathComponent,
                                   text: ReportRedaction.text(String(decoding: data, as: UTF8.self)), contentType: "application/json")
      }
    }.value
    if wantsSlow {
      capturingSlow = true
      slow = await source.captureSlow()
      slowFailed = slow.isEmpty
      capturingSlow = false
      // The quicker samples taken meanwhile, and the "slow" event.
      takeFlight(source, since: since, now: Date())
    }
    await logReading.finished()
    FlightRecorder.time("sheet-ready", main: .zero, total: ContinuousClock.now - started, detail: "log \(log?.utf8.count ?? 0) bytes")
  }

  /// How long Send waits for a log still being read, from the press. The read starts when the sheet opens; the
  /// slowest first read measured was 17 s (an hour back, on a Mac where only Dew's own process scope can be read).
  /// A var for E2E.
  static var logWait: Duration = .seconds(20)

  /// Send's wait (`ReportLogReading.wait`): at once if the log is in or isn't wanted; otherwise until it's in, the
  /// row is unticked, or `logWait` runs out (then the log's file says it wasn't ready, and the report still goes).
  func waitForLog() async {
    guard includeLog else { return }
    _ = await logReading.wait(timeout: Self.logWait)
  }

  static func logNotReady(after timeout: Duration) -> String { ReportLogReading.notReady(after: timeout) }

  private func takeFlight(_ source: any ReportDiagnosticsSource, since: Date, now: Date) {
    samples = source.healthSamples(since: since)
    events = source.journalEvents(since: since)
    freezes = source.freezes(since: now.addingTimeInterval(-ReportFlightData.freezesWindow))
    healthFile = ReportFlightData.healthAttachment(samples)
    journalFile = ReportFlightData.journalAttachment(events)
    freezesFile = ReportFlightData.freezesAttachment(freezes, totals: source.freezeTotals())
    if settingsFile == nil { settingsFile = source.settingsFile() }
  }

  static func sized(_ urls: some Sequence<URL>) -> [(url: URL, bytes: Int)] {
    urls.map { ($0, (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
      .filter { $0.1 > 0 && $0.1 <= DewReportLimits.attachment }
  }

  /// The health row's label, naming what its tick sends: health.json with samples, freezes.txt with the recorder's
  /// counts and records. No count of freezes: they stay out of the sheet's summary (See everything shows the file). Nil
  /// with neither: no row.
  var healthLabel: String? {
    switch (!samples.isEmpty, freezesFile != nil) {
    case (true, true): "Dew's health, last 2 hours: memory, CPU, energy, the sites using the most resources, and freezes"
    case (true, false): "Dew's health, last 2 hours: memory, CPU, energy, and the sites using the most resources"
    case (false, true): "Dew's health: freezes and how late keys reached Dew"
    case (false, false): nil
    }
  }

  /// The settings row's label.
  static let settingsLabel = "Dew's settings"

  /// The ticked files that are already built, in the sheet's order (no dumps).
  private func built(crash: ReportCrashAttachment?, includeCrash: Bool) -> [DewReportAttachment] {
    var out: [DewReportAttachment] = []
    if includeHealth, let healthFile { out.append(healthFile) }
    if includeHealth, let freezesFile { out.append(freezesFile) }
    if includeSettings, let settingsFile { out.append(settingsFile) }
    if includeProblems, let journalFile { out.append(journalFile) }
    if includeLog, let logFile { out.append(logFile) }
    if includePageErrors, let file = pageErrors?.file { out.append(file) }
    if includeSlow { out += slow }
    if includeCrash, crash != nil, let crashFile { out.append(crashFile) }
    if includePayloads { out += payloadFiles }
    return out
  }

  /// What's ticked, as the cap counts it: bytes as stored (a dump's file size) and how many files. Cheap: sizes only.
  func selection(crash: ReportCrashAttachment?, includeCrash: Bool) -> (bytes: Int, count: Int) {
    let files = built(crash: crash, includeCrash: includeCrash)
    let dumpsChosen = includeDumps ? dumps : []
    return (files.reduce(0) { $0 + $1.bytes } + dumpsChosen.reduce(0) { $0 + $1.bytes }, files.count + dumpsChosen.count)
  }

  /// The files to send (Send, See everything): what's built, and the ticked dumps read now.
  func attachments(crash: ReportCrashAttachment?, includeCrash: Bool) -> [DewReportAttachment] {
    var out = built(crash: crash, includeCrash: includeCrash)
    if includeDumps {
      for dump in dumps {
        guard let data = try? Data(contentsOf: dump.url) else { continue }
        out.append(DewReportAttachment(kind: .minidump, name: dump.url.lastPathComponent, data: data))
      }
    }
    return out
  }

  static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
}
