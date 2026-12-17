import Darwin
import Foundation

/// What crashed in a profile's previous run (groundwork for a note that Dew or a page crashed last time; no UI
/// yet). Dew itself crashing is found at the next launch in macOS's crash report
/// (~/Library/Logs/DiagnosticReports, `Dew-<date>.ips`, moved to its Retired folder later), matched to the run by its
/// pid, start time and boot session. A page's renderer crashing is counted by the run itself as it happens (its own crash
/// callback), in its record. Helper reports (renderers, GPU, utilities) aren't read: which run a helper belonged to can't
/// be told for certain from them. Only times and counts are kept; nothing is ever sent anywhere.
public enum CrashReports {
  /// One run of Dew on a profile.
  public struct Run: Codable, Equatable, Sendable {
    public var pid: Int32
    /// When the process started (the kernel's start time, which a report's `procLaunch` gives too).
    public var launchedAt: Date
    /// macOS's boot session (`kern.bootsessionuuid`): a pid only names one process within a boot session.
    public var bootSession: String?
    /// Pages whose renderer crashed during the run, and the last time.
    public var pageCrashes = 0
    public var lastPageCrash: Date?
    /// Those crashes by the engine's reason ("crashed", "oom", "killed"…). Optional: a record from before it was kept
    /// still decodes.
    public var pageCrashReasons: [String: Int]?
    public init(pid: Int32, launchedAt: Date, bootSession: String?) {
      self.pid = pid; self.launchedAt = launchedAt; self.bootSession = bootSession
    }

    /// The same process: pid, start time and boot session.
    public func isSameProcess(as other: Run) -> Bool {
      pid == other.pid && launchedAt == other.launchedAt && bootSession == other.bootSession
    }
  }

  /// Dew's own crash report.
  public struct Crash: Equatable, Sendable {
    public var time: Date
    public var pid: Int32
    /// When the crashed process started.
    public var launchedAt: Date?
    public var bootSession: String?
    /// The report's file, as it was found (macOS moves it to Retired later: `reportFile(at:)`).
    public var file: URL?
  }

  /// What crashed in a run.
  public struct Summary: Codable, Equatable, Sendable {
    /// When the run started.
    public var launchedAt: Date
    /// When Dew itself crashed (its crash report), if it did.
    public var appCrashedAt: Date?
    /// That crash report's path, as found (the note's Show report, `CrashNote`).
    public var reportPath: String?
    /// Pages whose renderer crashed, and the last time.
    public var pageCrashes: Int
    public var lastPageCrash: Date?
    /// Those crashes by the engine's reason (nil: a run from before reasons were kept).
    public var pageCrashReasons: [String: Int]?
    public var appCrashed: Bool { appCrashedAt != nil }

    /// The page crashes for the log: "2 (last 2026-03-14 09:41:05 +00:00; killed 1, oom 1)". Times and reasons only.
    public func pageCrashesDescription(timeZone: TimeZone = .current) -> String {
      var details: [String] = []
      if let lastPageCrash {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss xxx"
        details.append("last \(formatter.string(from: lastPageCrash))")
      }
      if let reasons = pageCrashReasons, !reasons.isEmpty {
        details.append(reasons.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
      }
      return details.isEmpty ? "\(pageCrashes)" : "\(pageCrashes) (\(details.joined(separator: "; ")))"
    }
  }

  /// How much a scan may look at (it runs at every launch).
  public struct Limits: Sendable {
    /// Folder entries looked at, per folder.
    public var entriesPerFolder = 2_000
    /// Reports read (newest first).
    public var reports = 100
    /// Bytes read of each report: its first line and the start of the report, where every field used is (about 2 KB
    /// in; the thread dumps come after).
    public var bytesPerReport = 16 << 10
    public var time: Duration = .seconds(2)
    public init() {}
  }

  /// `~/Library/Logs/DiagnosticReports` and its Retired folder.
  public static var directories: [URL] {
    let reports = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    return [reports, reports.appendingPathComponent("Retired", isDirectory: true)]
  }

  // MARK: Parsing

  /// The crash a report records (its JSON first line, then at least the start of the JSON report), if it's Dew's own:
  /// bundle id `appBundleID` (not its helpers', nor another app's), a crash (not a hang or another report).
  public static func crash(in text: Substring, appBundleID: String) -> Crash? {
    guard let newline = text.firstIndex(of: "\n"),
          let header = try? JSONSerialization.jsonObject(with: Data(text[..<newline].utf8)) as? [String: Any],
          header["bug_type"] as? String == "309", header["bundleID"] as? String == appBundleID else { return nil }
    let body = text[text.index(after: newline)...]
    guard let pid = field("pid", in: body).flatMap({ Int32($0) }),
          let time = date(field("captureTime", in: body)) ?? date(header["timestamp"] as? String) else { return nil }
    return Crash(time: time, pid: pid, launchedAt: date(field("procLaunch", in: body)), bootSession: field("bootSessionUUID", in: body))
  }

  // MARK: Attributing

  /// `run`'s report among `crashes`: the same pid, start time (to 10 ms; reports give it to 0.1 ms) and boot session.
  public static func isRun(_ crash: Crash, _ run: Run) -> Bool {
    guard let boot = run.bootSession, crash.bootSession == boot, crash.pid == run.pid, let started = crash.launchedAt else { return false }
    return abs(started.timeIntervalSince(run.launchedAt)) <= 0.01
  }

  /// What crashed in `run`: Dew itself (its report among `crashes`) and the pages it counted; nil if nothing did.
  public static func summary(of crashes: [Crash], in run: Run) -> Summary? {
    let appCrash = crashes.filter { isRun($0, run) }.min { $0.time < $1.time }
    guard appCrash != nil || run.pageCrashes > 0 else { return nil }
    return Summary(launchedAt: run.launchedAt, appCrashedAt: appCrash?.time, reportPath: appCrash?.file?.path,
                   pageCrashes: run.pageCrashes, lastPageCrash: run.lastPageCrash, pageCrashReasons: run.pageCrashReasons)
  }

  /// `run`'s summary, its report looked for in `directories` within `limits`.
  public static func scan(_ directories: [URL], for run: Run, appName: String, appBundleID: String, limits: Limits = Limits()) -> Summary? {
    summary(of: reports(in: directories, since: run.launchedAt, appName: appName, appBundleID: appBundleID, limits: limits).crashes, in: run)
  }

  /// Dew's own crash reports in `directories` written since `since`: only files named after the app's process
  /// (`<appName>-<date>.ips`; its helpers' are "<appName> Helper…"), the newest `limits.reports`, each read to
  /// `limits.bytesPerReport`, until `limits.time` is up.
  static func reports(in directories: [URL], since: Date, appName: String, appBundleID: String,
                      limits: Limits) -> (crashes: [Crash], entries: Int, read: Int) {
    let deadline = ContinuousClock.now + limits.time
    let fm = FileManager.default
    var entries = 0
    var named: [URL] = []
    for dir in directories {
      guard let items = fm.enumerator(at: dir, includingPropertiesForKeys: nil,
                                      options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
      var seen = 0
      while seen < limits.entriesPerFolder, ContinuousClock.now < deadline, let url = items.nextObject() as? URL {
        seen += 1
        if url.pathExtension == "ips", url.lastPathComponent.hasPrefix(appName + "-") { named.append(url) }
      }
      entries += seen
    }
    var recent: [(URL, Date)] = []
    for url in named {
      guard ContinuousClock.now < deadline else { break }
      if let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, modified >= since {
        recent.append((url, modified))
      }
    }
    var crashes: [Crash] = []
    var read = 0
    for (url, _) in recent.sorted(by: { $0.1 > $1.1 }).prefix(limits.reports) {
      guard ContinuousClock.now < deadline, let handle = try? FileHandle(forReadingFrom: url) else { break }
      defer { try? handle.close() }
      read += 1
      guard let data = try? handle.read(upToCount: limits.bytesPerReport),
            var crash = crash(in: Substring(String(decoding: data, as: UTF8.self)), appBundleID: appBundleID) else { continue }
      crash.file = url
      crashes.append(crash)
    }
    return (crashes, entries, read)
  }

  /// The report found at `path`, where it is now: macOS moves reports from DiagnosticReports into its Retired folder after a
  /// while. nil when it's in neither (deleted).
  public static func reportFile(at path: String, fileManager: FileManager = .default) -> URL? {
    let found = URL(fileURLWithPath: path)
    if fileManager.fileExists(atPath: found.path) { return found }
    let folder = found.deletingLastPathComponent()
    let retired = folder.lastPathComponent == "Retired" ? folder.deletingLastPathComponent() : folder.appendingPathComponent("Retired", isDirectory: true)
    let moved = retired.appendingPathComponent(found.lastPathComponent)
    return fileManager.fileExists(atPath: moved.path) ? moved : nil
  }

  // MARK: The profile's runs

  static let lastRunKey = "crashReports.lastRun"
  static let previousRunSummaryKey = "crashReports.previousRunSummary"

  /// This process as a run: its pid, start time and boot session.
  public static func currentRun() -> Run {
    let pid = getpid()
    return Run(pid: pid, launchedAt: startTime(of: pid) ?? Date(), bootSession: bootSession())
  }

  /// At launch, once this copy holds the profile (`ProfileLock`) and before the engine starts (a crash while it starts
  /// is still this run's): records `run` as the profile's latest and returns the one before it (nil on its first launch).
  public static func recordLaunch(_ run: Run, in defaults: UserDefaults) -> Run? {
    let previous = lastRun(in: defaults)
    store(run, in: defaults)
    return previous
  }

  /// The profile's latest recorded run.
  public static func lastRun(in defaults: UserDefaults) -> Run? {
    defaults.data(forKey: lastRunKey).flatMap { try? JSONDecoder().decode(Run.self, from: $0) }
  }

  /// A page's renderer crashed in `run` (its own crash callback, as it happens), for `reason` (the engine's).
  public static func notePageCrash(in run: Run, reason: String, at date: Date = Date(), defaults: UserDefaults) {
    guard var record = lastRun(in: defaults), record.isSameProcess(as: run) else { return }
    record.pageCrashes += 1
    record.lastPageCrash = date
    record.pageCrashReasons = (record.pageCrashReasons ?? [:]).merging([reason: 1], uniquingKeysWith: +)
    store(record, in: defaults)
  }

  /// What crashed in the profile's previous run (nil: nothing, or not looked at yet).
  public static func previousRunSummary(in defaults: UserDefaults) -> Summary? {
    defaults.data(forKey: previousRunSummaryKey).flatMap { try? JSONDecoder().decode(Summary.self, from: $0) }
  }

  public static func storePreviousRunSummary(_ summary: Summary?, in defaults: UserDefaults) {
    defaults.set(summary.flatMap { try? JSONEncoder().encode($0) }, forKey: previousRunSummaryKey)
  }

  private static func store(_ run: Run, in defaults: UserDefaults) {
    defaults.set(try? JSONEncoder().encode(run), forKey: lastRunKey)
  }

  // MARK: Helpers

  /// A top-level number or string field of a report's JSON (`"key" : value`), from its first occurrence: the report's
  /// first fields come before any nested object that could have the same key.
  static func field(_ key: String, in text: Substring) -> String? {
    guard let found = text.range(of: "\"\(key)\"") else { return nil }
    var rest = text[found.upperBound...].drop { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
    guard rest.first == ":" else { return nil }
    rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
    if rest.first == "\"" {
      let value = rest.dropFirst()
      return value.firstIndex(of: "\"").map { String(value[..<$0]) }
    }
    let value = rest.prefix { $0.isNumber || $0 == "-" || $0 == "." }
    return value.isEmpty ? nil : String(value)
  }

  /// "2026-10-29 00:56:49.3320 -0700" (any number of fraction digits).
  static func date(_ text: String?) -> Date? {
    guard let text else { return nil }
    let parts = text.split(separator: " ")
    guard parts.count == 3 else { return nil }
    let seconds = parts[1].split(separator: ".", maxSplits: 1)
    let fraction = seconds.count == 2 ? Double("0." + seconds[1]) ?? 0 : 0
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    return formatter.date(from: "\(parts[0]) \(seconds[0]) \(parts[2])")?.addingTimeInterval(fraction)
  }

  static func startTime(of pid: Int32) -> Date? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
  }

  static func bootSession() -> String? {
    var size = 0
    guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }
}
