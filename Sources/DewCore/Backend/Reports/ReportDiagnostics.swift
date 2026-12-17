import Foundation

/// What a file attached to a report is (the server's `ATTACHMENT_KINDS`).
public enum DewReportAttachmentKind: String, Codable, Sendable, CaseIterable {
  /// Dew's own crash report (`.ips`).
  case crash
  /// The flight recorder's samples (JSON).
  case health
  /// The journal: what went wrong, when (text).
  case journal
  /// This run's lines from Dew's log (text).
  case log
  /// "Dew is slow right now": `/usr/bin/sample` of a process (text).
  case sample
  /// A MetricKit diagnostic payload (JSON).
  case metrickit
  /// A helper's crash dump from Crashpad (binary).
  case minidump
}

/// One file sent with a report, already redacted: text, or binary as base64 (a minidump).
public struct DewReportAttachment: Encodable, Equatable, Sendable {
  public var kind: DewReportAttachmentKind
  public var name: String
  public var contentType: String
  public var text: String?
  public var base64: String?
  /// Bytes as stored (UTF-8 for text, decoded for binary), as the server counts.
  public let bytes: Int

  public init(kind: DewReportAttachmentKind, name: String, text: String, contentType: String = "text/plain; charset=utf-8") {
    self.kind = kind; self.name = name; self.contentType = contentType; self.text = text; self.base64 = nil
    self.bytes = text.utf8.count
  }

  public init(kind: DewReportAttachmentKind, name: String, data: Data, contentType: String = "application/octet-stream") {
    self.kind = kind; self.name = name; self.contentType = contentType; self.text = nil; self.base64 = data.base64EncodedString()
    self.bytes = data.count
  }

  enum CodingKeys: String, CodingKey { case kind, name, contentType, text, base64 }

  public var tooLarge: Bool { bytes > DewReportLimits.attachment }
}

/// Text that leaves the Mac in a report (Dew's log, samples, MetricKit payloads), redacted first: secrets in addresses
/// (`DewRedaction.urls`: credentials, secret query values), the crash report's rules (home folder, name, volumes, the
/// Mac's ids), then every address becomes its site (an address without a scheme too; `data:` loses its data), paths in
/// the home folder lose their file names, and email addresses and anything shaped like a token are masked. The sheet
/// shows exactly this.
public enum ReportRedaction {
  public static func text(_ text: String, home: String = NSHomeDirectory(), userName: String = NSUserName(),
                          fullName: String = NSFullUserName()) -> String {
    var out = DewRedaction.urls(in: text)
    out = ReportCrashAttachment.redact(out, home: home, userName: userName, fullName: fullName)
    // Before addresses: a `file://` address in the home folder is cut by the same rules (its names have spaces).
    out = homePaths(in: out)
    out = sites(in: out)
    out = replace(dataPattern, in: out, with: "data:…")
    out = replace(emailPattern, in: out, with: "<email>")
    out = replace(barePattern, in: out, with: "$1")
    out = tokens(in: out)
    return out
  }

  /// `https://mail.example.com/u/0/#inbox?x=1` → `https://mail.example.com`; anything else with a scheme (`file:`,
  /// `chrome-extension:`) loses everything after its first part.
  static func sites(in text: String) -> String {
    guard text.contains("://") else { return text }
    let ns = text as NSString
    var out = ""
    var last = 0
    for match in addressPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
      let scheme = ns.substring(with: match.range(at: 1))
      var host = ns.substring(with: match.range(at: 2))
      // `user:password@host`: the host only.
      if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
      // An extension's id says which extensions the person has.
      if ["chrome-extension", "extension"].contains(scheme.lowercased()) { host = "<extension>" }
      out += "\(scheme)://\(host)"
      last = match.range.location + match.range.length
    }
    out += ns.substring(from: last)
    return out
  }

  /// A token: 32 or more letters, digits, `-`, `_`, `+`, `/`, `=` with both letters and digits in it. A UUID (a binary's
  /// in a sample, which symbolication needs) stays.
  static func tokens(in text: String) -> String {
    let ns = text as NSString
    var out = ""
    var last = 0
    for match in tokenPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      let word = ns.substring(with: match.range)
      let isUUID = word.range(of: #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#, options: .regularExpression) != nil
      guard !isUUID, word.rangeOfCharacter(from: .letters) != nil, word.rangeOfCharacter(from: .decimalDigits) != nil else { continue }
      out += ns.substring(with: NSRange(location: last, length: match.range.location - last)) + "<token>"
      last = match.range.location + match.range.length
    }
    out += ns.substring(from: last)
    return out
  }

  static func replace(_ pattern: NSRegularExpression, in text: String, with template: String) -> String {
    pattern.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
  }

  nonisolated(unsafe) static let addressPattern = try! NSRegularExpression(pattern: #"([A-Za-z][A-Za-z0-9+.-]*)://([^/\s'"<>`?#]*)[^\s'"<>`]*"#)
  /// `data:` addresses: their contents can be anything (an image, a page).
  nonisolated(unsafe) static let dataPattern = try! NSRegularExpression(pattern: #"\bdata:[^\s'"<>`]+"#)
  /// An address without a scheme (`www.example.com/inbox?id=1`): its host only. A host followed by a path, whose last
  /// label is letters only and not a bundle's or file's (so versions and `Dew Helper.app/Contents/…` stay).
  nonisolated(unsafe) static let barePattern = try! NSRegularExpression(
    pattern: #"(?<![\w@/.:~-])((?:[A-Za-z0-9-]+\.)+(?!(?:app|appex|framework|dylib|bundle|xpc|plist|json|txt|swift|mm|cc|h)/)[A-Za-z]{2,})/[^\s'"<>`]*"#)
  /// A path in the home folder (after `~` replaced it) becomes `~/…`: which files the person has is theirs. Names have
  /// spaces (`~/Documents/Bank Statement 2026.pdf`), so a path runs on past spaces, and ends at the first of: the end
  /// of the line, a quote or `<>`, `: ` or `; `, `, ` before `Key=`, or a bracket closing one opened before the `~/`
  /// (`write failed (~/…): disk I/O error`). What a message says after the path stays.
  static func homePaths(in text: String) -> String {
    guard text.contains("~/") else { return text }
    let chars = Array(text)
    var out = ""
    out.reserveCapacity(chars.count)
    var i = 0
    var lineStart = 0
    while i < chars.count {
      let c = chars[i]
      if c == "\n" || c == "\r" { lineStart = i + 1 }
      guard c == "~", i + 1 < chars.count, chars[i + 1] == "/", i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber) else {
        out.append(c)
        i += 1
        continue
      }
      // Brackets opened on this line before the path and not closed yet.
      var open: [Character] = []
      for ch in chars[lineStart..<i] {
        if "([{".contains(ch) { open.append(ch) }
        else if let last = open.last, (last, ch) == ("(", ")") || (last, ch) == ("[", "]") || (last, ch) == ("{", "}") { open.removeLast() }
      }
      let closers: [Character: Character] = ["(": ")", "[": "]", "{": "}"]
      let outerClosers = Set(open.compactMap { closers[$0] })
      var j = i + 2
      var inner = 0
      while j < chars.count {
        let ch = chars[j]
        let next = j + 1 < chars.count ? chars[j + 1] : "\0"
        if "\n\r'\"<>`".contains(ch) { break }
        if (ch == ":" || ch == ";") && next == " " { break }
        if ch == "," && next == " " {
          // `, NSUnderlyingError=…`: the next key of a description.
          var k = j + 2
          while k < chars.count, chars[k].isLetter || chars[k].isNumber || chars[k] == "_" { k += 1 }
          if k > j + 2, k < chars.count, chars[k] == "=" { break }
        }
        if "([{".contains(ch) { inner += 1 }
        if ")]}".contains(ch) {
          if inner > 0 { inner -= 1 } else if outerClosers.contains(ch) { break }
        }
        j += 1
      }
      out += "~/…"
      i = j
    }
    return out
  }
  nonisolated(unsafe) static let emailPattern = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)
  nonisolated(unsafe) static let tokenPattern = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_+/=-])[A-Za-z0-9_+/=-]{32,}(?![A-Za-z0-9_+/=-])"#)
}

/// The flight recorder's part of a report: the health samples and the journal from the last hours, as files.
public enum ReportFlightData {
  /// The samples as JSON, with keys spelled out for whoever reads them.
  public static func healthAttachment(_ samples: [HealthSample]) -> DewReportAttachment? {
    guard !samples.isEmpty else { return nil }
    let encoder = FlightRecorder.encoder()
    encoder.outputFormatting = [.sortedKeys]
    // JSON has no NaN or infinity: a rate that came out as one (a zero-length interval) is 0.
    let finite = samples.map { sample -> HealthSample in
      var s = sample
      s.groups = s.groups.map { g in
        var g = g
        if !g.cpu.isFinite { g.cpu = 0 }
        if !g.wakeups.isFinite { g.wakeups = 0 }
        return g
      }
      if !s.interval.isFinite { s.interval = 0 }
      if let wake = s.mac.sinceWake, !wake.isFinite { s.mac.sinceWake = nil }
      return s
    }
    let body = (try? encoder.encode(["samples": finite])).map { String(decoding: $0, as: UTF8.self) } ?? #"{"samples":[]}"#
    let legend = #"{"legend":{"t":"time","i":"seconds the rates cover","g":"process groups","k":"kind","n":"count","mem":"footprint bytes","cpu":"% of one core","e":"billed energy (relative)","wk":"wakeups/s","dr":"disk read bytes","dw":"disk written bytes","r":"5 largest renderers","b":"busiest renderer by CPU","s":"site","v":"a page it draws is shown","f":"a page it draws is a favorite","kl":"a page it draws is marked Keep loaded","kr":"what keeps its hidden pages loaded","m":"Mac","th":"thermal 0-3","lp":"Low Power Mode","bat":"on battery","pr":"memory pressure 1/2/4","wake":"seconds since wake","d":"Dew","win":"windows","ws":"workspaces","p":"pages","ld":"pages with a browser, freed in place included","md":"media playing","ag":"agents"},"#
    return DewReportAttachment(kind: .health, name: "health.json", text: legend + body.dropFirst(), contentType: "application/json")
  }

  /// One line per event, oldest first, in the Mac's time zone with its offset.
  public static func journalText(_ events: [JournalEvent], timeZone: TimeZone = .current) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss xxx"
    return events.map { $0.line(formatter) }.joined(separator: "\n") + (events.isEmpty ? "" : "\n")
  }

  public static func journalAttachment(_ events: [JournalEvent]) -> DewReportAttachment? {
    guard !events.isEmpty else { return nil }
    return DewReportAttachment(kind: .journal, name: "journal.txt", text: journalText(events))
  }

  /// What a report keeps of the main-thread freezes: the last day's, newest first, and at most `freezesLimit` bytes.
  public static let freezesWindow: TimeInterval = 24 * 60 * 60
  public static let freezesLimit = 1024 * 1024

  /// The freezes file: the recorder's totals since Dew started (every freeze by length, recorded or not, and how late
  /// each kind of input reached the main thread), then the last day's records as text, newest first (whole records
  /// only, within `limit` bytes), redacted like the log. Counts, times and stacks: no keys, text or addresses. Kind
  /// `sample`: stacks, as "Dew is slow right now"'s samples are. Nil only with neither totals nor records (no recorder).
  public static func freezesAttachment(_ freezes: [MainFreeze], totals: MainFreezeTotals?, timeZone: TimeZone = .current,
                                       limit: Int = freezesLimit) -> DewReportAttachment? {
    guard totals != nil || !freezes.isEmpty else { return nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss xxx"
    var text = "Main-thread freezes: the main thread 250 ms or more without a run-loop pass.\n"
    if let totals { text += "\n" + totalsText(totals, since: formatter.string(from: totals.since)) }
    let newest = freezes.sorted { $0.time > $1.time }
    text += newest.isEmpty ? "\nNo freezes recorded in the last day.\n" : "\nRecorded in the last day, newest first:\n"
    var kept = 0
    for freeze in newest {
      let block = "\nFreeze at \(formatter.string(from: freeze.time)) (\(freeze.lengthNote))\n"
        + freeze.lines.map { "  " + $0 }.joined(separator: "\n") + "\n"
      let redacted = ReportRedaction.text(block)
      guard text.utf8.count + redacted.utf8.count <= limit else { break }
      text += redacted
      kept += 1
    }
    if kept < newest.count {
      let left = newest.count - kept
      text += "\n\(left) older \(left == 1 ? "freeze" : "freezes") left out (size).\n"
    }
    return DewReportAttachment(kind: .sample, name: "freezes.txt", text: text)
  }

  static func totalsText(_ t: MainFreezeTotals, since: String) -> String {
    func list(_ buckets: [MainFreezeTotals.Bucket]) -> String { buckets.map { "\($0.name) \($0.count)" }.joined(separator: ", ") }
    var text = "Since Dew started (\(since)):\n"
    text += "  \(t.freezes) \(t.freezes == 1 ? "freeze" : "freezes")"
    if t.freezes > 0 { text += ": " + list(t.lengths) + String(format: "; longest %.2f s", t.longestMs / 1000) }
    text += "\n  \(t.recorded) recorded with stacks, \(t.notRecorded) counted only (past six an hour)\n"
    if t.nestedWaits > 0 { text += "  \(t.nestedWaits) waits in a menu or modal window, not counted as freezes\n" }
    let names = ["key": "key presses", "click": "clicks", "scroll": "scrolls", "gesture": "gestures"]
    text += "How late input reached the main thread:\n"
    for input in t.input {
      text += "  \(names[input.kind] ?? input.kind) \(input.count)"
      if input.count > 0 { text += ": " + list(input.delays) + String(format: "; worst %.0f ms", input.maxMs) }
      text += "\n"
    }
    return text
  }
}
