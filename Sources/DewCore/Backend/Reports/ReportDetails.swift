import Darwin
import Foundation

/// What a report carries besides the person's words: the app's version, the Mac and Dew's crash report when there is
/// one, and nothing else. The send sheet shows each before it goes.
public struct ReportDetails: Equatable, Sendable {
  public var app: DewReport.App
  public var mac: DewReport.Mac
  /// The Mac as the sheet shows it ("Mac14,6, Apple M3 Pro, 36 GB, macOS 26.1").
  public var macLine: String { "\(mac.model), macOS \(mac.macOS)" }

  public init(app: DewReport.App, mac: DewReport.Mac) { self.app = app; self.mac = mac }

  /// This app and this Mac.
  public static func current(info: [String: Any]? = Bundle.main.infoDictionary) -> ReportDetails {
    let app = DewReport.App(version: AppVersion.display(info: info), build: AppVersion.build(info: info) ?? 0)
    var parts = [sysctlString("hw.model"), sysctlString("machdep.cpu.brand_string")].compactMap { $0 }
    let memory = ProcessInfo.processInfo.physicalMemory
    if memory > 0 { parts.append("\(Int((Double(memory) / 1_073_741_824).rounded())) GB") }
    let v = ProcessInfo.processInfo.operatingSystemVersion
    let os = v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
    return ReportDetails(app: app, mac: DewReport.Mac(model: String(parts.joined(separator: ", ").prefix(80)), macOS: os))
  }

  static func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
    var bytes = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
    let value = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
      .trimmingCharacters(in: .whitespaces)
    return value.isEmpty ? nil : value
  }
}

/// Dew's own crash report, ready to attach: found, read and redacted on the Mac before the sheet shows it.
public struct ReportCrashAttachment: Equatable, Sendable {
  /// The report's file name (`Dew-2026-11-05-140211.ips`).
  public var name: String
  public var url: URL
  public var time: Date
  /// What is sent: the report with the person's name, folders and the Mac's crash-reporter id taken out.
  public var redacted: String
  /// UTF-8 bytes, as the server counts.
  public var bytes: Int { redacted.utf8.count }
  public var tooLarge: Bool { bytes > DewReportLimits.crashReport }

  /// How far back Help offers Dew's last crash report.
  public static let window: TimeInterval = 7 * 24 * 60 * 60

  /// Dew's newest crash report in `directories` from the last 7 days, or the one at `path` (the crash note's).
  public static func find(path: String? = nil, in directories: [URL] = CrashReports.directories, appName: String, appBundleID: String,
                          now: Date = Date(), home: String = NSHomeDirectory(), userName: String = NSUserName(),
                          fullName: String = NSFullUserName()) -> ReportCrashAttachment? {
    let url: URL
    let time: Date
    if let path, let file = CrashReports.reportFile(at: path) {
      url = file
      time = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
    } else {
      let found = CrashReports.reports(in: directories, since: now.addingTimeInterval(-window), appName: appName, appBundleID: appBundleID,
                                       limits: CrashReports.Limits()).crashes
      guard let newest = found.max(by: { $0.time < $1.time }), let file = newest.file else { return nil }
      url = file
      time = newest.time
    }
    // Twice the limit is read at most: past that, it couldn't be sent anyway.
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: DewReportLimits.crashReport * 2 + 1), !data.isEmpty else { return nil }
    let text = String(decoding: data, as: UTF8.self)
    return ReportCrashAttachment(name: url.lastPathComponent, url: url, time: time,
                                 redacted: redact(text, home: home, userName: userName, fullName: fullName))
  }

  /// The person's home folder becomes `~`, their user name and full name `<user>`, a volume's name (`/Volumes/<name>`)
  /// `<volume>`, and the ids macOS uses to tell this Mac and this boot apart (`crashReporterKey`, `sleepWakeUUID`,
  /// `bootSessionUUID`, the device ids) `<removed>`.
  public static func redact(_ text: String, home: String, userName: String, fullName: String = "") -> String {
    var out = text
    if home.count > 1 { out = out.replacingOccurrences(of: home, with: "~") }
    // JSON escapes slashes in some reports ("\/Users\/ada").
    let escapedHome = home.replacingOccurrences(of: "/", with: "\\/")
    if home.count > 1 { out = out.replacingOccurrences(of: escapedHome, with: "~") }
    if userName.count > 1 {
      out = out.replacingOccurrences(of: "/Users/\(userName)", with: "/Users/<user>")
      out = out.replacingOccurrences(of: "\\/Users\\/\(userName)", with: "\\/Users\\/<user>")
    }
    // A full name of two words or more, as a whole phrase: a one-word name ("Apple") would match the Mac's own words.
    let name = fullName.trimmingCharacters(in: .whitespaces)
    if name.contains(" "), name.count > 3 {
      let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: name) + "(?![\\p{L}\\p{N}])"
      out = out.replacingOccurrences(of: pattern, with: "<user>", options: .regularExpression)
    }
    // A volume's name is whatever the person called their disk.
    out = out.replacingOccurrences(of: #"/Volumes/[^/"\\\n]+"#, with: "/Volumes/<volume>", options: .regularExpression)
    out = out.replacingOccurrences(of: #"\\/Volumes\\/[^/"\\\n]+"#, with: "\\\\/Volumes\\\\/<volume>", options: .regularExpression)
    for key in ["crashReporterKey", "sleepWakeUUID", "bootSessionUUID", "deviceIdentifierForVendor", "deviceIdentifierForAdvertiser"] {
      let pattern = "(\"\(key)\"\\s*:\\s*\")[^\"]*(\")"
      out = out.replacingOccurrences(of: pattern, with: "$1<removed>$2", options: .regularExpression)
    }
    return out
  }
}
