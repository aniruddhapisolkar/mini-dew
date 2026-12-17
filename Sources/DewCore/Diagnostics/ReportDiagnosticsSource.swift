import Foundation

/// What Help's send sheet asks the app for (`CommandEnvironment.diagnostics`): the flight recorder's last hours, this
/// run's log, the crash dumps and payloads kept on the Mac, and "Dew is slow right now". Nothing here leaves the Mac;
/// the sheet shows each part and sends what the person leaves ticked.
@MainActor
public protocol ReportDiagnosticsSource: AnyObject {
  func healthSamples(since: Date) -> [HealthSample]
  func journalEvents(since: Date) -> [JournalEvent]
  /// Main-thread freezes the engine recorded (stacks and timings, no page content), oldest first.
  func freezes(since: Date) -> [MainFreeze]
  /// The freeze recorder's counts since Dew started: freezes by length, and how late input reached the main thread.
  func freezeTotals() -> MainFreezeTotals?
  /// This run's lines from Dew's own log since `since`, redacted, the newest `limit` bytes at most.
  func logText(since: Date, limit: Int) async -> String
  /// Helpers' crash dumps (Crashpad), newest first.
  func helperCrashDumps(since: Date) -> [URL]
  /// MetricKit's diagnostic payloads, newest first.
  func metricKitPayloads(since: Date) -> [URL]
  /// "Dew is slow right now": `/usr/bin/sample` of Dew and its GPU process for 3 s, with a health sample every second
  /// meanwhile. The samples, redacted, ready to attach.
  func captureSlow() async -> [DewReportAttachment]
  /// Dew's settings (`ReportSettings`), as the report attaches them: read now.
  func settingsFile() -> DewReportAttachment?
}

public extension ReportDiagnosticsSource {
  func settingsFile() -> DewReportAttachment? { nil }
}

/// Files kept on the Mac for reports (Crashpad's dumps, MetricKit's payloads): listed newest first, and pruned.
public enum LocalReportFiles {
  public static func list(in folders: [URL], extensions: Set<String>, since: Date, limit: Int = 20) -> [URL] {
    let fm = FileManager.default
    var found: [(URL, Date)] = []
    for folder in folders {
      guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
                                                     options: [.skipsHiddenFiles]) else { continue }
      for url in items where extensions.contains(url.pathExtension.lowercased()) {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if date >= since { found.append((url, date)) }
      }
    }
    return found.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
  }

  /// Removes files in `folder` older than `before`.
  public static func prune(_ folder: URL, before: Date) {
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
    for url in items {
      let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
      if date < before { try? fm.removeItem(at: url) }
    }
  }

  public static func modified(_ url: URL) -> Date? {
    (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
  }
}
