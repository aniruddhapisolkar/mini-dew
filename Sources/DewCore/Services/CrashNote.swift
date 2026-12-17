import Foundation

/// The quiet note under the pages on the launch after the app quit unexpectedly: where "✨ Update ready" lives, in the
/// same card. "🩹 Dew quit unexpectedly" / "Report saved on this Mac only." / Show report / ✕, from the previous run's
/// summary (`CrashReports`: Dew's own crash report, found by pid, start time and boot session). Pages that crashed in
/// that run (counted as they happened) give "A page crashed last time" instead, with
/// ✕ only: there's no report of theirs to show. It stays, launch after launch, until it's acted on (Show report or ✕), and
/// never comes back for that run. Nothing is ever sent anywhere.
public struct CrashNote: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable {
    /// Dew itself quit unexpectedly: its crash report is on this Mac.
    case appQuit
    /// Only pages crashed (their renderers): no report to show.
    case pageCrashed
  }

  public var kind: Kind
  /// The run it's about (when that run started): a run's note is shown until acted on, then never again.
  public var runLaunchedAt: Date
  /// Dew's crash report, as the look found it (`CrashReports.reportFile(at:)` finds it once macOS moves it).
  public var reportPath: String?

  public init(kind: Kind, runLaunchedAt: Date, reportPath: String? = nil) {
    self.kind = kind; self.runLaunchedAt = runLaunchedAt; self.reportPath = reportPath
  }

  /// The note for a run's summary: Dew quitting comes before pages crashing; nil if nothing crashed.
  public init?(_ summary: CrashReports.Summary) {
    if summary.appCrashed {
      self.init(kind: .appQuit, runLaunchedAt: summary.launchedAt, reportPath: summary.reportPath)
    } else if summary.pageCrashes > 0 {
      self.init(kind: .pageCrashed, runLaunchedAt: summary.launchedAt)
    } else {
      return nil
    }
  }

  public var title: String { kind == .appQuit ? "Dew quit unexpectedly" : "A page crashed last time" }
  /// The line under the title (no em dashes, plain words).
  public var detail: String { kind == .appQuit ? "Report saved on this Mac only." : "Nothing was sent." }
  /// Show report is offered only with a report.
  public var hasReport: Bool { kind == .appQuit }

  // MARK: The profile's note

  static let pendingKey = "crashNote.pending"
  static let actedOnKey = "crashNote.actedOn"
  /// Runs whose note was acted on, remembered (the newest).
  static let actedOnLimit = 20

  /// The note to show now (nil: none).
  public static func pending(in defaults: UserDefaults) -> CrashNote? {
    defaults.data(forKey: pendingKey).flatMap { try? JSONDecoder().decode(CrashNote.self, from: $0) }
  }

  /// The look at the previous run (`CrashReports.scan`, once per launch) found `summary` (nil: nothing crashed). Its note
  /// becomes the one to show, unless that run's note was acted on already, or a Dew quit not acted on yet would give
  /// way to pages crashing (the bigger news stays). A note not acted on yet stays when nothing new crashed. Returns the
  /// note to show now.
  @discardableResult
  public static func previousRunLooked(at summary: CrashReports.Summary?, in defaults: UserDefaults) -> CrashNote? {
    let current = pending(in: defaults)
    guard let summary, let note = CrashNote(summary), !actedOn(in: defaults).contains(note.runLaunchedAt) else { return current }
    if let current, current.kind == .appQuit, note.kind == .pageCrashed { return current }
    store(note, in: defaults)
    return note
  }

  /// Acted on (Show report or ✕): gone, and never shown again for its run.
  public static func actedOn(_ note: CrashNote, in defaults: UserDefaults) {
    if pending(in: defaults)?.runLaunchedAt == note.runLaunchedAt { store(nil, in: defaults) }
    var runs = actedOn(in: defaults).filter { $0 != note.runLaunchedAt }
    runs.append(note.runLaunchedAt)
    defaults.set(runs.suffix(actedOnLimit).map(\.timeIntervalSinceReferenceDate), forKey: actedOnKey)
  }

  static func actedOn(in defaults: UserDefaults) -> [Date] {
    (defaults.array(forKey: actedOnKey) as? [Double] ?? []).map(Date.init(timeIntervalSinceReferenceDate:))
  }

  private static func store(_ note: CrashNote?, in defaults: UserDefaults) {
    defaults.set(note.flatMap { try? JSONEncoder().encode($0) }, forKey: pendingKey)
  }

  /// Where Show report points Finder: the report, wherever macOS keeps it now; else the folder it was in (it was deleted,
  /// or the note is from before reports were kept with it), so Finder still opens where Dew's reports are.
  public func reportLocation(fileManager: FileManager = .default) -> (url: URL, isReport: Bool)? {
    guard hasReport else { return nil }
    if let path = reportPath, let file = CrashReports.reportFile(at: path, fileManager: fileManager) { return (file, true) }
    let folder = reportPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent() } ?? CrashReports.directories[0]
    return (folder, false)
  }
}
