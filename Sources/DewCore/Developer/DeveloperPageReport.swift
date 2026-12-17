import Foundation

/// Developer mode's page report: one text block for a bug report, about the page in front. The build, engine and
/// extensions with their versions; the page's site and whether it ran without Dew; what it sees of the engine; its
/// console's errors and warnings, read when the report is made (`DeveloperConsole`: the page's own words, cut short,
/// every address in them cut to its host, the script by host); and each extension's worker and errors. No addresses past
/// the host, cookies or storage.
public enum DeveloperPageReport {
  public struct Input: Sendable {
    public var app: String
    public var engine: String
    public var macOS: String
    public var site: String?
    /// A private page: its console isn't read, and its site isn't named (Dew's logging rule).
    public var isPrivate: Bool
    public var pageEngine: String
    public var runsWithoutDew: Bool
    /// What the page sees of the engine (`DeveloperFingerprint.summary`), nil when not read.
    public var pageSees: [String]?
    /// The page's console errors and warnings (`DeveloperConsole.read`), nil when it couldn't be read.
    public var console: [DeveloperConsole.Message]?
    public var extensions: [DeveloperExtensionReport.Extension]
    public var now: Date
    public init(app: String, engine: String, macOS: String, site: String?, isPrivate: Bool = false, pageEngine: String, runsWithoutDew: Bool, pageSees: [String]?,
                console: [DeveloperConsole.Message]?, extensions: [DeveloperExtensionReport.Extension], now: Date = Date()) {
      self.app = app; self.engine = engine; self.macOS = macOS; self.site = site; self.isPrivate = isPrivate; self.pageEngine = pageEngine
      self.runsWithoutDew = runsWithoutDew; self.pageSees = pageSees; self.console = console
      self.extensions = extensions; self.now = now
    }
  }

  /// A private page's console, in the report.
  public static let privateNote = "Private pages aren't read: Dew keeps nothing of private browsing."

  /// At most this many characters of a console message, and at most this many messages (errors first).
  static let messageLimit = 300
  static let consoleLimit = 50

  public static func text(_ input: Input) -> String {
    // A private page: nothing of its console, whatever came in.
    let consoleNotes = input.isPrivate ? [] : input.console ?? []
    var lines: [String] = []
    lines.append("Dew page report")
    lines.append("Made: \(ISO8601DateFormatter().string(from: input.now))")
    lines.append("App: \(input.app)")
    lines.append("Engine: \(input.engine)")
    lines.append("macOS: \(input.macOS)")
    lines.append("Page: \(input.isPrivate ? "a private page" : input.site ?? "none") (\(input.pageEngine)\(input.runsWithoutDew ? ", running without Dew" : ""))")
    lines.append("")
    lines.append("## What this page sees")
    lines += input.pageSees ?? ["not read (no Chromium page in front)"]
    lines.append("")
    lines.append("## Extensions (\(input.extensions.count))")
    if input.extensions.isEmpty { lines.append("none") }
    for e in input.extensions {
      let worker = e.worker.map { $0.running ? "worker running" : "worker stopped" } ?? (e.hasWorker ? "worker stopped" : "no worker")
      let errors = e.problems.filter(\.isError).count
      lines.append("- \(e.name) \(e.version) [\(e.id)] \(e.state.lowercased()), \(worker), \(errors) error\(errors == 1 ? "" : "s")")
      if e.privateErrors > 0 { lines.append("    \(e.privateErrors) error\(e.privateErrors == 1 ? "" : "s") in private pages, not shown") }
      // An extension's errors can be about any of its tabs: only the front page's site is named.
      for p in e.problems.prefix(5) {
        lines.append("    \(p.isError ? "error" : "warning"): \(cut(redacted(p.message, keepingSite: input.site)))\(p.occurrences > 1 ? " (x\(p.occurrences))" : "")")
      }
    }
    lines.append("")
    lines.append("## Console errors and warnings (\(consoleNotes.count), since the page loaded)")
    if input.isPrivate {
      lines.append(Self.privateNote)
    } else if input.console == nil {
      lines.append("couldn't be read")
    } else if consoleNotes.isEmpty {
      lines.append("none")
    }
    let shown = consoleNotes.sorted(by: { ($0.isError ? 0 : 1, $0.date) < ($1.isError ? 0 : 1, $1.date) }).prefix(consoleLimit)
    for m in shown {
      let source = URL(string: m.source)?.host() ?? (m.source.isEmpty ? "" : "script")
      lines.append("- \(time(m.date)) \(m.isError ? "error" : "warning") \(source.isEmpty ? "" : "\(source):\(m.line) ")\(cut(redacted(m.message)))")
    }
    if consoleNotes.count > shown.count { lines.append("and \(consoleNotes.count - shown.count) more") }

    return lines.joined(separator: "\n")
  }

  /// A time as the report shows it (local, to the millisecond).
  public static func time(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm:ss.SSS"
    return f.string(from: date)
  }

  /// `text` with every address in it cut to its scheme and host (`https://a.example.com/u/1?t=2` → `https://a.example.com`).
  /// With `keepingSite`, a host outside that site becomes "another site" (an extension's error about another tab).
  static func redacted(_ text: String, keepingSite site: String?? = nil) -> String {
    guard let pattern = try? NSRegularExpression(pattern: #"[A-Za-z][A-Za-z0-9+.-]*://[^\s"'<>()\[\]{}]+"#) else { return text }
    var out = text
    for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
      guard let range = Range(match.range, in: text) else { continue }
      let raw = String(text[range])
      let url = URL(string: raw)
      let scheme = url?.scheme ?? raw.components(separatedBy: "://").first ?? ""
      let host = url?.host() ?? ""
      var short = host.isEmpty ? "\(scheme)://" : "\(scheme)://\(host)"
      if case .some(let keep) = site, !host.isEmpty, scheme.hasPrefix("http") {
        let inSite = keep.map { host == $0 || host.hasSuffix("." + $0) || $0.hasSuffix("." + host) } ?? false
        if !inSite { short = "another site" }
      }
      out.replaceSubrange(Range(match.range, in: out)!, with: short)
    }
    return out
  }

  static func cut(_ text: String) -> String {
    let one = text.replacingOccurrences(of: "\n", with: " ")
    return one.count > messageLimit ? String(one.prefix(messageLimit)) + "…" : one
  }
}
