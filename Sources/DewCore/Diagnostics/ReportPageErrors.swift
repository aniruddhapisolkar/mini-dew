import Foundation

/// A problem report's `page-errors.txt`: the errors the page in front reported, offered on the report sheet unticked,
/// for telling whether a page broke on its own or because of Dew. Read only when the sheet opens, from the page's
/// current document (what its DevTools console already holds), kept in memory and sent only when ticked.
///
/// What goes: uncaught exceptions, `console.error` and failed `console.assert`, and the browser's own error lines (a
/// failed or blocked request). Never `console.log`, info, debug or warnings, the page's title or address, or anything
/// else from the page. Each error is its message's first line and where it happened (function, site, line and
/// column), every address cut to its site and other paths and queries cut; `console.error`'s objects are dropped, its
/// strings kept. Emails, tokens, secret values, ids and long numbers are masked (`mask`). At most `firstKept` + `lastKept` errors, each cut at `messageLimit`
/// characters, the whole file at `byteLimit` bytes.
public enum ReportPageErrors {
  public static let fileName = "page-errors.txt"
  /// The first errors are usually the cause, the last what the person saw: those are kept, the middle counted.
  public static let firstKept = 10
  public static let lastKept = 10
  public static let messageLimit = 300
  public static let byteLimit = 8 * 1024

  /// One error, as the page reported it (not yet masked).
  public struct Entry: Equatable, Sendable {
    public var message: String
    public var function: String?
    /// The site of the script it happened in (`example.com`, `<extension>`), nil when the page didn't say.
    public var site: String?
    /// 1-based.
    public var line: Int?
    public var column: Int?
    /// The same error again: counted, not repeated.
    public var count: Int
    /// The site of the request a browser line is about (a failed load), said after its message.
    public var request: String?

    public init(message: String, function: String? = nil, site: String? = nil, line: Int? = nil, column: Int? = nil, count: Int = 1,
                request: String? = nil) {
      self.message = message; self.function = function; self.site = site; self.line = line; self.column = column; self.count = count
      self.request = request
    }

    func isSame(as other: Entry) -> Bool {
      message == other.message && function == other.function && site == other.site && line == other.line && column == other.column
        && request == other.request
    }
  }

  /// The error in one DevTools event (`Runtime.exceptionThrown`, `Runtime.consoleAPICalled`, `Log.entryAdded`), or nil
  /// for anything that isn't one.
  public static func entry(method: String, params: [String: Any]) -> Entry? {
    switch method {
    case "Runtime.exceptionThrown":
      guard let details = params["exceptionDetails"] as? [String: Any],
            let text = DewConsoleEvents.entry(method: method, params: params)?.text else { return nil }
      var place: [String: Any] = [:]
      for key in ["url", "lineNumber", "columnNumber"] { place[key] = details[key] }
      return make(text, frame: frames(details["stackTrace"]).first ?? place)
    case "Runtime.consoleAPICalled":
      let type = params["type"] as? String
      guard type == "error" || type == "assert" else { return nil }
      let text = strings(params["args"] as? [[String: Any]] ?? [])
      let said = type == "assert" ? "Assertion failed" + (text.isEmpty ? "" : ": " + text) : "console.error: " + text
      return make(said, frame: frames(params["stackTrace"]).first)
    case "Log.entryAdded":
      // The browser's own lines. Script errors and console calls come through Runtime above.
      guard let entry = params["entry"] as? [String: Any], entry["level"] as? String == "error",
            let text = entry["text"] as? String,
            !["javascript", "console-api"].contains(entry["source"] as? String ?? "") else { return nil }
      if let top = frames(entry["stackTrace"]).first { return make(text, frame: top) }
      // A request's line names the request: its site alone, after the message.
      var made = make(text, frame: nil)
      made?.request = (entry["url"] as? String).flatMap(site(of:))
      return made
    default:
      return nil
    }
  }

  /// The errors in order, each once with how many times it came.
  public static func collapse(_ entries: [Entry]) -> [Entry] {
    var out: [Entry] = []
    for entry in entries {
      if let i = out.firstIndex(where: { $0.isSame(as: entry) }) { out[i].count += entry.count } else { out.append(entry) }
    }
    return out
  }

  /// The file a report carries for `entries` from a page on `site`; nil with no errors.
  public static func attachment(site: String, entries: [Entry]) -> DewReportAttachment? {
    let errors = collapse(entries)
    guard !errors.isEmpty else { return nil }
    return DewReportAttachment(kind: .log, name: fileName, text: text(site: site, errors: errors))
  }

  /// The row's label: how many errors, and the site that goes with them.
  public static func label(count: Int, site: String) -> String {
    "\(count) \(count == 1 ? "error" : "errors") on this page, with its site (\(site))"
  }

  static func text(site: String, errors: [Entry]) -> String {
    let head = "Errors on \(site), from this page only, read when the report sheet opened. Each error's message and where it "
      + "happened; nothing else from the page.\n\n"
    var first = Array(errors.prefix(firstKept))
    var last = errors.count > firstKept ? Array(errors.suffix(min(lastKept, errors.count - firstKept))) : []
    func build() -> String {
      let left = errors.count - first.count - last.count
      var lines = first.enumerated().map { block($0.offset + 1, $0.element, own: site) }
      if left > 0 { lines.append("\(left) more \(left == 1 ? "error" : "errors") in between, not sent.") }
      lines += last.enumerated().map { block(errors.count - last.count + $0.offset + 1, $0.element, own: site) }
      return head + lines.joined(separator: "\n") + "\n"
    }
    var out = build()
    // Over the cap: errors go from the middle out, the first and the last stay longest.
    while out.utf8.count > byteLimit, !(first.isEmpty && last.isEmpty) {
      if last.count >= first.count { last.removeFirst() } else { first.removeLast() }
      out = build()
    }
    return out
  }

  static func block(_ number: Int, _ entry: Entry, own: String) -> String {
    var message = mask(entry.message, own: own)
    if message.count > messageLimit { message = String(message.prefix(messageLimit)) + "…" }
    if let request = entry.request { message += " (\(shown(request, own: own)))" }
    var out = "\(number). \(message)"
    if entry.count > 1 { out += " (\(entry.count) times)" }
    let place = [entry.site.map { shown($0, own: own) }, entry.line.map { "line \($0)" }, entry.column.map { "column \($0)" }]
      .compactMap { $0 }
    let function = entry.function.map { mask($0, own: own) }.flatMap { $0.isEmpty ? nil : $0 }
    switch (function, place.isEmpty) {
    case let (function?, false): out += "\n   at \(function) (\(place.joined(separator: ", ")))"
    case let (function?, true): out += "\n   at \(function)"
    case (nil, false): out += "\n   at \(place.joined(separator: ", "))"
    case (nil, true): break
    }
    return out
  }

  /// Error text as a report may carry it, from a page on `own`. In order: ids (UUIDs, `<id>`); each address cut to its
  /// site (`shown`), a bare host with a path too, and a tenant's name on a shared host even with no path
  /// (`<name>.github.io`); what's left of a path of two or more parts (`/…`) and a query (`?…`); a value whose key names
  /// a secret, `token=<token>` or JSON-shaped (`{"session":"<token>"}`); the log's redaction (emails, 32+ character
  /// tokens, home folders); emails written with `%40`; IPv4 addresses but loopback, private ones and versions
  /// (`120.0.0.0`) (`<ip>`); phone numbers and runs of 6 or more digits (`<number>`, spaces and dashes between them
  /// allowed: card, phone, account and order numbers); runs of 16 or more hex digits (`<id>`); and words of 16 or more
  /// letters and digits mixed (`<token>`), unless a word on its own is shaped like a Web API's name (`apiNamePattern`).
  /// A word joined by `_` (`user_12345678`) is masked as one on its own. Short words with digits stay: a chunk's hash,
  /// `#418`, `HTTP 404`. Punctuation after an address stays.
  static func mask(_ text: String, own: String? = nil) -> String {
    var out = ReportRedaction.replace(uuidPattern, in: text, with: "<id>")
    out = replacing(ReportRedaction.addressPattern, in: out) { match, ns in
      let scheme = ns.substring(with: match.range(at: 1))
      guard ["http", "https", "ws", "wss"].contains(scheme.lowercased()) else { return nil }
      let whole = ns.substring(with: match.range)
      let tail = trailing(whole)
      var host = String(whole.dropLast(tail.count).dropFirst(scheme.count + 3).prefix { !"/?#".contains($0) })
      if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
      guard let site = AgentSite.site(of: URL(string: "https://\(host)")) else { return "\(scheme)://" + tail }
      return "\(scheme)://\(shown(site, own: own))" + tail
    }
    out = replacing(ReportRedaction.barePattern, in: out) { match, ns in
      let tail = trailing(ns.substring(with: match.range))
      return AgentSite.site(of: URL(string: "https://" + ns.substring(with: match.range(at: 1)))).map { shown($0, own: own) + tail }
    }
    // A bare host on its own (`could not reach jane-doe.github.io`): only a tenant's name goes, every other host stays.
    out = replacing(hostPattern, in: out) { match, ns in
      let host = ns.substring(with: match.range)
      guard let site = AgentSite.site(of: URL(string: "https://" + host)) else { return nil }
      let named = shown(site, own: own)
      return named == site ? nil : named
    }
    out = ReportRedaction.replace(pathPattern, in: out, with: "/…")
    out = ReportRedaction.replace(queryPattern, in: out, with: "?…")
    out = replacing(secretPattern, in: out) { match, ns in
      let key = ns.substring(with: match.range(at: 1))
      return DewRedaction.isSecret(key) ? "\(key)=<token>" : nil
    }
    // `{"session":"…"}`: JSON-shaped text, by the same rule `dew console` uses for a body that doesn't parse.
    out = DewRedaction.jsonByPattern(out).replacingOccurrences(of: "\"\(DewRedaction.placeholder)\"", with: "\"<token>\"")
    // A Web API's name (`CanvasRenderingContext2D`, `Uint8ClampedArray`) is what points at the engine: it stays, set
    // aside from the masks below (the log's takes 32 characters for a token) and put back last. Only a word on its own
    // by the token rule's own bounds: one inside a longer token (`…-Zx9_Vb8…`) stays in it, so the token is masked whole.
    var names: [String] = []
    out = replacing(standaloneWordPattern, in: out) { match, ns in
      let word = ns.substring(with: match.range)
      guard isAPIName(word) else { return nil }
      names.append(word)
      return "\u{E000}\(names.count - 1)\u{E001}"
    }
    out = ReportRedaction.text(out)
    out = ReportRedaction.replace(encodedEmailPattern, in: out, with: "<email>")
    out = replacing(ipPattern, in: out) { match, ns in
      let octets = ns.substring(with: match.range).split(separator: ".").compactMap { Int($0) }
      guard octets.count == 4, octets.allSatisfy({ $0 <= 255 }) else { return nil }
      // Loopback and private networks say nothing about who the person is.
      let local = octets[0] == 127 || octets[0] == 10 || (octets[0] == 192 && octets[1] == 168)
        || (octets[0] == 172 && (16...31).contains(octets[1])) || octets == [0, 0, 0, 0]
      // `Chrome/120.0.0.0`: a version (the user agent's frozen one), not an address.
      let version = octets.dropFirst().allSatisfy { $0 == 0 }
      return local || version ? nil : "<ip>"
    }
    out = ReportRedaction.replace(phonePattern, in: out, with: "<number>")
    out = ReportRedaction.replace(numberPattern, in: out, with: "<number>")
    out = ReportRedaction.replace(hexPattern, in: out, with: "<id>")
    out = replacing(wordPattern, in: out) { match, ns in
      let word = ns.substring(with: match.range)
      return word.rangeOfCharacter(from: .letters) != nil && word.rangeOfCharacter(from: .decimalDigits) != nil ? "<token>" : nil
    }
    for (i, name) in names.enumerated() { out = out.replacingOccurrences(of: "\u{E000}\(i)\u{E001}", with: name) }
    return out
  }

  /// Letters and digits shaped like a Web API's name (`apiNamePattern`).
  static func isAPIName(_ word: String) -> Bool {
    word.rangeOfCharacter(from: .letters) != nil && word.rangeOfCharacter(from: .decimalDigits) != nil
      && word.range(of: apiNamePattern, options: .regularExpression) != nil
  }

  /// A site as an error may name it. A tenant's own name on a shared host (`jane-doe.github.io`) can be a person's or
  /// an employer's, so it goes (`<name>.github.io`), unless it's the page's own site, which the report names anyway.
  static func shown(_ site: String, own: String?) -> String {
    guard site != own else { return site }
    let labels = site.split(separator: ".")
    guard labels.count >= 3 else { return site }
    let suffix = labels.dropFirst().joined(separator: ".")
    // `co.uk`, `com.au`: a country's own second level, whose sites are names like any other.
    let generic: Set<Substring> = ["co", "com", "net", "org", "ac", "edu", "gov", "go", "ne", "or", "ltd", "plc", "me"]
    guard SiteMatching.multiLabelSuffixes.contains(suffix) || PublicSuffixList.hostingAdditions.contains(suffix),
          !generic.contains(labels[1]) else { return site }
    return "<name>." + suffix
  }

  /// What an address match took that isn't the address's: punctuation after it (`(see https://example.com/a).`),
  /// a closing bracket only when the address didn't open it.
  static func trailing(_ address: String) -> String {
    var rest = Substring(address)
    var tail = ""
    while let last = rest.last, ".,;:!)]".contains(last) {
      if last == ")", rest.filter({ $0 == "(" }).count >= rest.filter({ $0 == ")" }).count { break }
      if last == "]", rest.filter({ $0 == "[" }).count >= rest.filter({ $0 == "]" }).count { break }
      tail = String(last) + tail
      rest = rest.dropLast()
    }
    return tail
  }

  /// Each match of `pattern` replaced by what `with` gives, or left as it is when it gives nil.
  static func replacing(_ pattern: NSRegularExpression, in text: String,
                        with replacement: (NSTextCheckingResult, NSString) -> String?) -> String {
    let ns = text as NSString
    var out = ""
    var last = 0
    for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
      out += replacement(match, ns) ?? ns.substring(with: match.range)
      last = match.range.location + match.range.length
    }
    return out + ns.substring(from: last)
  }

  nonisolated(unsafe) static let uuidPattern = try! NSRegularExpression(
    pattern: #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#)
  /// A host name with no scheme or path (`jane-doe.github.io`).
  nonisolated(unsafe) static let hostPattern = try! NSRegularExpression(
    pattern: #"(?<![\w@/.:~<>-])(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}(?![\w>-])"#)
  /// `73.12.34.56`: an IPv4 address.
  nonisolated(unsafe) static let ipPattern = try! NSRegularExpression(pattern: #"(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?![\w.]|\.\d)"#)
  /// `/api/users/jane-doe/orders`: a path of two or more parts not part of an address (those are sites by now).
  nonisolated(unsafe) static let pathPattern = try! NSRegularExpression(
    pattern: #"(?<![\w.~:/%-])(?:/[^\s/'"<>`?#()\[\]{},;]+){2,}/?"#)
  /// `?session=…&email=…`: a query, which has a `=` in it (a question's `?` stays).
  nonisolated(unsafe) static let queryPattern = try! NSRegularExpression(pattern: #"\?(?=[^\s'"<>`]*=)[^\s'"<>`)]+"#)
  /// `name=value`, masked when the name is a secret's (`DewRedaction.isSecret`: token, session, key, password…).
  nonisolated(unsafe) static let secretPattern = try! NSRegularExpression(
    pattern: #"(?<![A-Za-z0-9])([A-Za-z_][A-Za-z0-9_.-]*)=([^\s&'"<>`,;)]+)"#)
  nonisolated(unsafe) static let encodedEmailPattern = try! NSRegularExpression(
    pattern: #"[A-Za-z0-9._+-]+%40[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)
  /// `415.555.0100`, `(415) 555-0100`, `+1 415 555 0100`.
  nonisolated(unsafe) static let phonePattern = try! NSRegularExpression(
    pattern: #"(?<![A-Za-z0-9.])(?:\+\d{1,3}[ .-]?)?\(?\d{3}\)?[ .-]?\d{3}[ .-]\d{4}(?![A-Za-z0-9])"#)
  nonisolated(unsafe) static let numberPattern = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])\d(?:[ -]?\d){5,}(?![A-Za-z0-9])"#)
  nonisolated(unsafe) static let hexPattern = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])[0-9A-Fa-f]{16,}(?![A-Za-z0-9])"#)
  /// Words in CamelCase, short capitals (`GL`, `HTML`) and one or two digits (`2D`, `8`): a Web API's name. A random
  /// token of 16 characters has this shape about 2% of the time, of 32 under 0.1%.
  static let apiNamePattern = #"^(?:[A-Z]?[a-z]{2,}|[A-Z]{2,5}(?=[A-Z][a-z]|\d|$)|\d{1,2}[A-Z]?)+$"#
  /// A word of 16 or more letters and digits bounded as the log's token rule bounds a token (`_`, `-`, `+`, `/`, `=`
  /// join it to its neighbors), so setting it aside never splits a token.
  nonisolated(unsafe) static let standaloneWordPattern = try! NSRegularExpression(
    pattern: #"(?<![A-Za-z0-9_+/=-])[A-Za-z0-9]{16,}(?![A-Za-z0-9_+/=-])"#)
  nonisolated(unsafe) static let wordPattern = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])[A-Za-z0-9]{16,}(?![A-Za-z0-9])"#)

  /// The site an address is on: a website's site (`AgentSite`), `<extension>` for an extension's script, else its scheme.
  static func site(of address: String) -> String? {
    guard !address.isEmpty, let url = URL(string: address), let scheme = url.scheme?.lowercased() else { return nil }
    switch scheme {
    case "http", "https": return AgentSite.site(of: url)
    case "chrome-extension", "extension": return "<extension>"
    default: return scheme
    }
  }

  static func frames(_ trace: Any?) -> [[String: Any]] {
    (trace as? [String: Any])?["callFrames"] as? [[String: Any]] ?? []
  }

  static func make(_ text: String, frame: [String: Any]?) -> Entry? {
    let message = String(text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
      .trimmingCharacters(in: .whitespaces)
    guard !message.isEmpty else { return nil }
    let name = (frame?["functionName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let site = (frame?["url"] as? String).flatMap(site(of:))
    // CDP counts lines and columns from 0.
    return Entry(message: message, function: name, site: site, line: site == nil ? nil : (frame?["lineNumber"] as? Int).map { $0 + 1 },
                 column: site == nil ? nil : (frame?["columnNumber"] as? Int).map { $0 + 1 })
  }

  /// A console call's words: its strings and plain values, never an object's contents (`[object]`). `%c` and the
  /// style it takes are left out.
  static func strings(_ args: [[String: Any]]) -> String {
    var rest = args[...]
    var parts: [String] = []
    if let first = rest.first, first["type"] as? String == "string", let format = first["value"] as? String, format.contains("%c") {
      rest = rest.dropFirst()
      parts.append(format.replacingOccurrences(of: "%c", with: ""))
      rest = rest.dropFirst(format.components(separatedBy: "%c").count - 1)
    }
    for arg in rest {
      switch arg["type"] as? String {
      case "string": parts.append(arg["value"] as? String ?? "")
      case "number", "boolean", "bigint", "undefined": parts.append(DewConsoleEvents.describe(arg))
      case "object" where arg["subtype"] as? String == "error":
        // An Error passed in: its first line ("TypeError: …"), as an uncaught one gives.
        parts.append(String((arg["description"] as? String ?? "Error").split(separator: "\n").first ?? "Error"))
      case "object" where arg["subtype"] as? String == "null": parts.append("null")
      default: parts.append("[object]")
      }
    }
    return parts.joined(separator: " ").trimmingCharacters(in: .whitespaces)
  }
}
