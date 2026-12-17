import Foundation

// `dew console` and `dew network`: what a watched page logged and loaded, taken from its DevTools
// events, as lines an agent greps, JSON lines, or a HAR. Reading the events, redaction and the file formats are here,
// tested without a browser; the watching itself is `PageLogs` in the app.

// MARK: - Console

public enum DewConsoleLevel: String, Codable, Sendable, CaseIterable, Comparable {
  case debug, info, warning, error

  var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
  public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }

  /// `--level`, and the names the console API and the browser use for them.
  public init?(name: String) {
    switch name.lowercased() {
    case "debug", "verbose", "trace": self = .debug
    case "info", "log", "all": self = .info
    case "warning", "warn", "warnings": self = .warning
    case "error", "errors": self = .error
    default: return nil
    }
  }
}

/// One console message: `console.*`, an uncaught exception, or one of the browser's own (a failed resource, a violation).
public struct DewConsoleEntry: Codable, Sendable, Equatable {
  public var time: Date
  public var level: DewConsoleLevel
  /// The console call ("log", "error", "table"…), "exception", "navigation" (a new document), or the browser's source
  /// ("network", "violation", "security"…).
  public var kind: String
  public var text: String
  public var url: String?
  /// 1-based, as editors count.
  public var line: Int?
  public var column: Int?
  public var stack: [String]

  public init(time: Date, level: DewConsoleLevel, kind: String, text: String, url: String? = nil, line: Int? = nil,
              column: Int? = nil, stack: [String] = []) {
    self.time = time; self.level = level; self.kind = kind; self.text = text; self.url = url; self.line = line
    self.column = column; self.stack = stack
  }

  public var isNavigation: Bool { kind == "navigation" }

  /// The same with secrets out of every address in it (`DewRedaction.urls`): its own, its stack's, and those its text
  /// quotes ("Failed to load resource" and CORS lines name the request; a navigation line names the page).
  public func redacted() -> DewConsoleEntry {
    var copy = self
    copy.url = url.map(DewRedaction.url)
    copy.text = DewRedaction.urls(in: text)
    copy.stack = stack.map(DewRedaction.urls(in:))
    return copy
  }

  /// One line, then the stack indented under it: `grep error` finds the line, `grep -A5` its stack.
  public var logText: String {
    var head = "\(DewLogFormat.clock(time)) \(level.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)) "
    if isNavigation { return head + "── \(text)" }
    if kind != "log", kind != "info", kind != level.rawValue, kind != "warning" { head += "[\(kind)] " }
    var out = head + text.replacingOccurrences(of: "\n", with: "\n    ")
    if let url, !url.isEmpty, stack.isEmpty { out += "  (\(DewConsoleEvents.location(url, line, column)))" }
    for frame in stack { out += "\n    \(frame)" }
    return out
  }
}

/// Console entries from DevTools events: `Runtime.consoleAPICalled`, `Runtime.exceptionThrown` and `Log.entryAdded`.
public enum DewConsoleEvents {
  /// A message's text is cut here, and its stack after this many frames: a page that logs a megabyte at a time mustn't
  /// fill Dew's memory.
  public static let maxText = 8_000
  public static let maxFrames = 20

  public static func entry(method: String, params: [String: Any]) -> DewConsoleEntry? {
    switch method {
    case "Runtime.consoleAPICalled":
      let type = params["type"] as? String ?? "log"
      // Groups and timers say nothing an agent greps for; `clear` is the page's, not the agent's.
      if ["endGroup", "clear", "profile", "profileEnd"].contains(type) { return nil }
      let args = params["args"] as? [[String: Any]] ?? []
      let level: DewConsoleLevel
      switch type {
      case "error", "assert": level = .error
      case "warning": level = .warning
      case "debug": level = .debug
      default: level = .info
      }
      var text = message(args)
      if type == "assert" { text = "Assertion failed" + (text.isEmpty ? "" : ": " + text) }
      let frames = (params["stackTrace"] as? [String: Any])?["callFrames"] as? [[String: Any]] ?? []
      // A whole stack for what goes wrong; where it was said for the rest.
      let wantsStack = level >= .warning || type == "trace"
      let top = frames.first
      return DewConsoleEntry(time: time(params["timestamp"]), level: level, kind: type, text: clip(text),
                             url: wantsStack ? nil : top?["url"] as? String,
                             line: wantsStack ? nil : (top?["lineNumber"] as? Int).map { $0 + 1 },
                             column: wantsStack ? nil : (top?["columnNumber"] as? Int).map { $0 + 1 },
                             stack: wantsStack ? stack(frames) : [])
    case "Runtime.exceptionThrown":
      guard let details = params["exceptionDetails"] as? [String: Any] else { return nil }
      let exception = details["exception"] as? [String: Any]
      // "TypeError: x is not a function\n    at f (…)": its first line says what; the frames come from stackTrace.
      let what = (exception?["description"] as? String).map { String($0.split(separator: "\n", maxSplits: 1).first ?? "") }
        ?? exception.map(describe)
      let prefix = details["text"] as? String ?? "Uncaught"
      let text = [prefix, what].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
      let frames = (details["stackTrace"] as? [String: Any])?["callFrames"] as? [[String: Any]] ?? []
      let url = details["url"] as? String
      return DewConsoleEntry(time: time(params["timestamp"]), level: .error, kind: "exception", text: clip(text),
                             url: frames.isEmpty ? url : nil,
                             line: frames.isEmpty ? (details["lineNumber"] as? Int).map { $0 + 1 } : nil,
                             column: frames.isEmpty ? (details["columnNumber"] as? Int).map { $0 + 1 } : nil,
                             stack: stack(frames))
    case "Log.entryAdded":
      guard let entry = params["entry"] as? [String: Any], let text = entry["text"] as? String else { return nil }
      let level = DewConsoleLevel(name: entry["level"] as? String ?? "info") ?? .info
      let frames = (entry["stackTrace"] as? [String: Any])?["callFrames"] as? [[String: Any]] ?? []
      return DewConsoleEntry(time: time(entry["timestamp"]), level: level, kind: entry["source"] as? String ?? "other",
                             text: clip(text), url: entry["url"] as? String, line: (entry["lineNumber"] as? Int).map { $0 + 1 },
                             stack: level >= .warning ? stack(frames) : [])
    default:
      return nil
    }
  }

  /// CDP's `Runtime.Timestamp`: milliseconds since 1970.
  static func time(_ value: Any?) -> Date {
    guard let ms = value as? Double, ms > 0 else { return Date() }
    return Date(timeIntervalSince1970: ms / 1000)
  }

  static func clip(_ text: String) -> String {
    text.count > maxText ? String(text.prefix(maxText)) + "… (\(text.count - maxText) more characters)" : text
  }

  static func location(_ url: String, _ line: Int?, _ column: Int?) -> String {
    [url, line.map(String.init), column.map(String.init)].compactMap { $0 }.joined(separator: ":")
  }

  static func stack(_ frames: [[String: Any]]) -> [String] {
    var lines = frames.prefix(maxFrames).map { frame -> String in
      let name = frame["functionName"] as? String ?? ""
      let at = location(frame["url"] as? String ?? "", (frame["lineNumber"] as? Int).map { $0 + 1 }, (frame["columnNumber"] as? Int).map { $0 + 1 })
      return name.isEmpty ? "at \(at)" : "at \(name) (\(at))"
    }
    if frames.count > maxFrames { lines.append("… \(frames.count - maxFrames) more frames") }
    return lines
  }

  /// The console's own rendering of its arguments: `%s`, `%d`, `%i`, `%f`, `%o`, `%O` and `%c` in a first string, then
  /// the rest separated by spaces.
  static func message(_ args: [[String: Any]]) -> String {
    guard let first = args.first else { return "" }
    var rest = args.dropFirst()
    var parts: [String] = []
    if first["type"] as? String == "string", let format = first["value"] as? String, format.contains("%") {
      var out = ""
      var chars = format.makeIterator()
      while let c = chars.next() {
        guard c == "%" else { out.append(c); continue }
        guard let spec = chars.next() else { out.append("%"); break }
        switch spec {
        case "%": out.append("%")
        case "c": _ = rest.popFirst()
        case "s", "d", "i", "f", "o", "O":
          guard let arg = rest.popFirst() else { out += "%\(spec)"; continue }
          if spec == "d" || spec == "i", let n = (arg["value"] as? Double).flatMap({ DewLogFormat.whole($0.rounded(.towardZero)) }) {
            out += String(n)
          } else {
            out += describe(arg)
          }
        default: out += "%\(spec)"
        }
      }
      parts.append(out)
    } else {
      parts.append(describe(first))
    }
    parts += rest.map(describe)
    return parts.joined(separator: " ")
  }

  /// A `Runtime.RemoteObject` as the console shows it: strings bare, objects from their preview.
  static func describe(_ object: [String: Any]) -> String {
    let type = object["type"] as? String ?? "object"
    switch type {
    case "string": return object["value"] as? String ?? ""
    case "undefined": return "undefined"
    case "number", "boolean", "bigint":
      if let raw = object["unserializableValue"] as? String { return raw }
      if let value = object["value"] { return scalar(value) }
      return object["description"] as? String ?? type
    case "object":
      if object["subtype"] as? String == "null" { return "null" }
      if let preview = object["preview"] as? [String: Any], object["subtype"] as? String != "error" { return describePreview(preview) }
      return object["description"] as? String ?? "Object"
    default:
      return object["description"] as? String ?? type
    }
  }

  static func scalar(_ value: Any) -> String {
    if let n = value as? NSNumber {
      if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
      let d = n.doubleValue
      return d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d)
    }
    return "\(value)"
  }

  static func describePreview(_ preview: [String: Any]) -> String {
    let properties = preview["properties"] as? [[String: Any]] ?? []
    let isArray = preview["subtype"] as? String == "array"
    let values = properties.map { p -> String in
      var value = p["value"] as? String ?? ""
      if p["type"] as? String == "string" { value = "\"\(value)\"" }
      return isArray ? value : "\(p["name"] as? String ?? ""): \(value)"
    } + (preview["overflow"] as? Bool == true ? ["…"] : [])
    let body = values.joined(separator: ", ")
    if isArray { return "[\(body)]" }
    let name = preview["description"] as? String ?? "Object"
    return (name == "Object" ? "" : name + " ") + "{\(body)}"
  }
}

// MARK: - Network

/// One request, from `Network.requestWillBeSent` to `loadingFinished` / `loadingFailed`. A redirect is its own entry.
public struct DewNetworkEntry: Codable, Sendable, Equatable {
  public var id: String
  public var method: String?
  public var url: String
  /// The browser's kind of resource: Document, Stylesheet, Script, XHR, Fetch, Image…
  public var type: String?
  public var started: Date
  /// Milliseconds from asking to the last byte (or the failure); nil while it's loading.
  public var duration: Double?
  public var status: Int?
  public var statusText: String?
  public var mimeType: String?
  public var httpVersion: String?
  public var remoteAddress: String?
  public var requestHeaders: [String: String]
  public var responseHeaders: [String: String]
  /// Bytes on the wire.
  public var encodedSize: Int?
  public var fromCache: Bool
  /// `net::ERR_…`, or what blocked it.
  public var error: String?
  public var canceled: Bool
  public var redirectedTo: String?
  /// The page's own document (a navigation), not a frame's or a resource.
  public var mainDocument: Bool
  /// CDP's `ResourceTiming` (milliseconds from `requestTime`), for the HAR.
  public var timing: [String: Double]?
  /// Loaded before the watch began: from the page's resource timing, so method, headers and failures aren't known.
  public var beforeWatching: Bool

  public init(id: String, method: String?, url: String, type: String?, started: Date, duration: Double? = nil, status: Int? = nil,
              statusText: String? = nil, mimeType: String? = nil, httpVersion: String? = nil, remoteAddress: String? = nil,
              requestHeaders: [String: String] = [:], responseHeaders: [String: String] = [:], encodedSize: Int? = nil,
              fromCache: Bool = false, error: String? = nil, canceled: Bool = false, redirectedTo: String? = nil,
              mainDocument: Bool = false, timing: [String: Double]? = nil, beforeWatching: Bool = false) {
    self.id = id; self.method = method; self.url = url; self.type = type; self.started = started; self.duration = duration
    self.status = status; self.statusText = statusText; self.mimeType = mimeType; self.httpVersion = httpVersion
    self.remoteAddress = remoteAddress; self.requestHeaders = requestHeaders; self.responseHeaders = responseHeaders
    self.encodedSize = encodedSize; self.fromCache = fromCache; self.error = error; self.canceled = canceled
    self.redirectedTo = redirectedTo; self.mainDocument = mainDocument; self.timing = timing; self.beforeWatching = beforeWatching
  }

  public var isDone: Bool { duration != nil || error != nil || beforeWatching }
  /// An error or a 4xx/5xx. A canceled request (a navigation away, an aborted fetch) isn't.
  public var failed: Bool { (error != nil && !canceled) || (status ?? 0) >= 400 }

  /// `14:02:03.120  GET   404  Fetch       1.2 KB     35 ms  https://…`, with the error at the end.
  public func logText(redacting: Bool) -> String {
    let what: String
    if let status { what = String(status) } else if canceled { what = "CANCEL" } else if error != nil { what = "ERR" } else if beforeWatching { what = "-" } else { what = "…" }
    let size = encodedSize.map(DewLogFormat.bytes) ?? (fromCache ? "cache" : "-")
    let time = duration.flatMap { DewLogFormat.whole($0.rounded()) }.map { "\($0) ms" } ?? (isDone ? "-" : "loading")
    var line = [DewLogFormat.clock(started), pad(method ?? "?", 6), pad(what, 6), pad(type ?? "", 11), pad(size, 9), pad(time, 9),
                redacting ? DewRedaction.url(url) : url].joined(separator: " ")
    if let error { line += "  \(error)" }
    if let redirectedTo { line += "  → \(redacting ? DewRedaction.url(redirectedTo) : redirectedTo)" }
    if fromCache, encodedSize != nil { line += "  (cache)" }
    if beforeWatching { line += "  (before watching)" }
    return line
  }

  func pad(_ text: String, _ width: Int) -> String { text.count >= width ? text : text + String(repeating: " ", count: width - text.count) }

  /// The same, with secrets out (`DewRedaction`), for a file or `--json`.
  public func redacted() -> DewNetworkEntry {
    var copy = self
    copy.url = DewRedaction.url(url)
    copy.redirectedTo = redirectedTo.map(DewRedaction.url)
    copy.requestHeaders = DewRedaction.headers(requestHeaders)
    copy.responseHeaders = DewRedaction.headers(responseHeaders)
    return copy
  }
}

/// A page's requests, in the order they began, from its `Network.*` events. At most `limit`: the oldest go first.
public struct DewNetworkLog: Sendable {
  public private(set) var order: [String] = []
  public private(set) var byID: [String: DewNetworkEntry] = [:]
  public var limit: Int
  /// The page's top frame (`Page.getFrameTree`), to tell its documents from frames'.
  public var mainFrameID: String?
  /// Wall clock minus the events' monotonic clock, from the last `requestWillBeSent` (the only one that has both).
  var clockOffset: Double?
  var redirects = 0

  public init(limit: Int = 2_000) { self.limit = limit }

  public var entries: [DewNetworkEntry] { order.compactMap { byID[$0] } }

  /// Applies one event; returns what it finished (one entry, or a redirect's), for `--follow`.
  @discardableResult
  public mutating func apply(method: String, params: [String: Any]) -> [DewNetworkEntry] {
    guard let id = params["requestId"] as? String else { return [] }
    let monotonic = params["timestamp"] as? Double
    switch method {
    case "Network.requestWillBeSent":
      var finished: [DewNetworkEntry] = []
      if let wall = params["wallTime"] as? Double, let monotonic { clockOffset = wall - monotonic }
      let request = params["request"] as? [String: Any] ?? [:]
      // The same id again is a redirect: the old hop ends with its response and keeps a name of its own.
      if var hop = byID[id], let response = params["redirectResponse"] as? [String: Any] {
        apply(response: response, to: &hop)
        hop.redirectedTo = request["url"] as? String
        hop.duration = duration(hop, until: monotonic)
        redirects += 1
        hop.id = "\(id)#\(redirects)"
        byID[id] = nil
        if let at = order.firstIndex(of: id) { order[at] = hop.id }
        byID[hop.id] = hop
        finished.append(hop)
      }
      let started = monotonic.map(date) ?? Date()
      let type = params["type"] as? String
      let frame = params["frameId"] as? String
      let entry = DewNetworkEntry(id: id, method: request["method"] as? String, url: request["url"] as? String ?? "", type: type,
                                  started: started, requestHeaders: Self.headers(request["headers"]),
                                  mainDocument: type == "Document" && frame != nil && frame == mainFrameID)
      byID[id] = entry
      order.append(id)
      trim()
      return finished
    case "Network.responseReceived":
      guard var entry = byID[id], let response = params["response"] as? [String: Any] else { return [] }
      apply(response: response, to: &entry)
      if let type = params["type"] as? String { entry.type = type }
      byID[id] = entry
      return []
    case "Network.loadingFinished":
      guard var entry = byID[id] else { return [] }
      if let size = (params["encodedDataLength"] as? Double).flatMap(DewLogFormat.whole) { entry.encodedSize = size }
      entry.duration = duration(entry, until: monotonic)
      byID[id] = entry
      return [entry]
    case "Network.loadingFailed":
      guard var entry = byID[id] else { return [] }
      entry.canceled = params["canceled"] as? Bool ?? false
      entry.error = (params["blockedReason"] as? String).map { "blocked: \($0)" } ?? params["errorText"] as? String ?? "failed"
      if let type = params["type"] as? String { entry.type = type }
      entry.duration = duration(entry, until: monotonic)
      byID[id] = entry
      return [entry]
    case "Network.requestServedFromCache":
      byID[id]?.fromCache = true
      return []
    default:
      return []
    }
  }

  /// Requests from before the watch began (`performance.getEntriesByType('resource')` and the navigation), listed first.
  public mutating func addBeforeWatching(_ entries: [DewNetworkEntry]) {
    let known = Set(byID.values.map(\.url))
    let fresh = entries.filter { !known.contains($0.url) }
    for entry in fresh { byID[entry.id] = entry }
    order.insert(contentsOf: fresh.map(\.id), at: 0)
    trim()
  }

  mutating func trim() {
    guard order.count > limit else { return }
    for id in order.prefix(order.count - limit) { byID[id] = nil }
    order.removeFirst(order.count - limit)
  }

  func date(_ monotonic: Double) -> Date { Date(timeIntervalSince1970: monotonic + (clockOffset ?? (Date().timeIntervalSince1970 - monotonic))) }

  func duration(_ entry: DewNetworkEntry, until monotonic: Double?) -> Double {
    let end = monotonic.map(date) ?? Date()
    return max(0, end.timeIntervalSince(entry.started) * 1000)
  }

  func apply(response: [String: Any], to entry: inout DewNetworkEntry) {
    entry.status = (response["status"] as? Double).flatMap(DewLogFormat.whole)
    entry.statusText = response["statusText"] as? String
    entry.mimeType = response["mimeType"] as? String
    entry.httpVersion = response["protocol"] as? String
    entry.remoteAddress = (response["remoteIPAddress"] as? String).map { ip in
      (response["remotePort"] as? Double).flatMap(DewLogFormat.whole).map { "\(ip):\($0)" } ?? ip
    }
    entry.responseHeaders = Self.headers(response["headers"])
    if response["fromDiskCache"] as? Bool == true || response["fromPrefetchCache"] as? Bool == true { entry.fromCache = true }
    if let size = (response["encodedDataLength"] as? Double).flatMap(DewLogFormat.whole), entry.encodedSize == nil { entry.encodedSize = size }
    entry.timing = (response["timing"] as? [String: Any])?.compactMapValues { $0 as? Double }
  }

  static func headers(_ value: Any?) -> [String: String] {
    (value as? [String: Any])?.compactMapValues { $0 as? String ?? ($0 as? NSNumber)?.stringValue } ?? [:]
  }
}

// MARK: - Redaction

/// What `dew network` and `dew console` always leave out: cookies, credentials and tokens in headers, in a URL's
/// query and user part, and in the keys of a JSON or form body. Matched by name, so a value that merely looks secret
/// stays (and a name that merely sounds it goes: only its value).
public enum DewRedaction {
  public static let placeholder = "[redacted]"

  /// Names whose values are secrets: any containing one of these.
  static let secretWords = ["cookie", "authorization", "auth", "token", "secret", "password", "passwd", "session", "csrf", "xsrf",
                            "api-key", "apikey", "api_key", "credential", "signature", "private"]
  /// And these exactly (as query keys they're nearly always credentials).
  static let secretNames: Set<String> = ["key", "sig", "code", "jwt", "otp", "pass", "pwd", "access_token", "client_secret"]

  public static func isSecret(_ name: String) -> Bool {
    let lower = name.lowercased()
    return secretNames.contains(lower) || secretWords.contains { lower.contains($0) }
  }

  public static func headers(_ headers: [String: String]) -> [String: String] {
    Dictionary(uniqueKeysWithValues: headers.map { ($0.key, isSecret($0.key) ? placeholder : $0.value) })
  }

  /// The URL with a secret query value, fragment value or `user:password@` replaced. Taken apart by hand, not by
  /// `URLComponents`, which refuses what pages send anyway (`filter[a]=1`) and would hand it back untouched.
  public static func url(_ text: String) -> String {
    let (head, query, fragment) = split(text)
    var authority = head
    // `user:password@host`, when the part before the query has a scheme (`data:` and `about:` have none; a `://` after
    // a `?` or `#` is a value, not this address's). Every index here is `authority`'s own.
    if let schemeEnd = authority.range(of: "://") {
      let start = schemeEnd.upperBound
      let end = authority[start...].firstIndex(of: "/") ?? authority.endIndex
      if let at = authority[start..<end].lastIndex(of: "@") { authority.replaceSubrange(start..<at, with: placeholder) }
    }
    return authority + (query.map { "?" + form($0) } ?? "") + (fragment.map { "#" + Self.fragment($0) } ?? "")
  }

  /// `head?query#fragment`, each a string of its own.
  static func split(_ text: String) -> (head: String, query: String?, fragment: String?) {
    var rest = Substring(text)
    var fragment: String?
    if let hash = rest.firstIndex(of: "#") { fragment = String(rest[rest.index(after: hash)...]); rest = rest[..<hash] }
    var query: String?
    if let mark = rest.firstIndex(of: "?") { query = String(rest[rest.index(after: mark)...]); rest = rest[..<mark] }
    return (String(rest), query, fragment)
  }

  /// OAuth's implicit flow puts the token in the fragment (`#access_token=…&state=…`), and a page's own router a query
  /// in it (`#/callback?code=…`).
  static func fragment(_ text: String) -> String {
    if let mark = text.firstIndex(of: "?") { return String(text[..<mark]) + "?" + form(String(text[text.index(after: mark)...])) }
    return text.contains("=") ? form(text) : text
  }

  /// A URL's query as name and value pairs, decoded, by hand like `url(_:)`.
  public static func queryItems(_ text: String) -> [(name: String, value: String)] {
    guard let query = split(text).query else { return [] }
    return query.split(separator: "&").map { pair in
      let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).replacingOccurrences(of: "+", with: " ") }
      return (parts[0].removingPercentEncoding ?? parts[0], parts.count > 1 ? parts[1].removingPercentEncoding ?? parts[1] : "")
    }
  }

  /// Every address in free text (`scheme://…` up to a space, quote or `<>`) through `url(_:)`. Brackets end one only
  /// when they close what the text opened around it (`at f (https://…/a.js:10:5)`): a query may hold its own
  /// (`filter[a]=1`, `q=(1)`). A stack frame's `:line:col` is set aside first, so it stays the place it names.
  public static func urls(in text: String) -> String {
    guard text.contains("://") else { return text }
    let range = NSRange(text.startIndex..., in: text)
    var out = text
    for match in addressPattern.matches(in: text, range: range).reversed() {
      guard let r = Range(match.range, in: text) else { continue }
      var address = Substring(text[r])
      // What closes or ends the sentence around the address isn't part of it.
      while let last = address.last {
        let opens = address.filter { $0 == (last == ")" ? "(" : "[") }.count
        let closes = address.filter { $0 == last }.count
        if ".,;:!?".contains(last) || ((last == ")" || last == "]") && closes > opens) { address = address.dropLast() } else { break }
      }
      var place = ""
      if let at = address.range(of: #":\d+(:\d+)?$"#, options: .regularExpression), address[..<at.lowerBound].contains("/") {
        place = String(address[at])
        address = address[..<at.lowerBound]
      }
      let redacted = url(String(address)) + place
      guard redacted != String(address) + place, let at = Range(NSRange(location: match.range.location, length: (String(address) + place).utf16.count), in: out)
      else { continue }
      out.replaceSubrange(at, with: redacted)
    }
    return out
  }

  nonisolated(unsafe) static let addressPattern = try! NSRegularExpression(pattern: #"[A-Za-z][A-Za-z0-9+.-]*://[^\s'"<>`]+"#)

  /// A request or response body: secret keys of JSON (any depth) and of a form left out; other text as it is. JSON that
  /// doesn't parse (cut short, one object per line) has its secret keys' values left out by pattern instead, never shown
  /// as it is.
  public static func body(_ text: String, mimeType: String?) -> String {
    let type = (mimeType ?? "").lowercased()
    let trimmed = text.drop { $0.isWhitespace }
    if type.contains("json") || trimmed.first == "{" || trimmed.first == "[" {
      if let value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]),
         let data = try? JSONSerialization.data(withJSONObject: json(value), options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) {
        return String(decoding: data, as: UTF8.self)
      }
      return jsonByPattern(text)
    }
    if type.contains("x-www-form-urlencoded") || (type.isEmpty && text.contains("=") && !text.contains(" ")) { return form(text) }
    return text
  }

  static func json(_ value: Any) -> Any {
    if let object = value as? [String: Any] {
      return object.reduce(into: [String: Any]()) { out, pair in out[pair.key] = isSecret(pair.key) ? placeholder : json(pair.value) }
    }
    if let array = value as? [Any] { return array.map(json) }
    return value
  }

  /// `"name": value` pairs whose name is a secret, in JSON that doesn't parse: a string or plain value becomes the
  /// placeholder; an object or array can't be told apart from what follows it, so the text ends there.
  static func jsonByPattern(_ text: String) -> String {
    var out = text
    let range = NSRange(text.startIndex..., in: text)
    for match in pairPattern.matches(in: text, range: range).reversed() {
      guard let keyRange = Range(match.range(at: 1), in: text), isSecret(String(text[keyRange])),
            let valueRange = Range(match.range(at: 2), in: out) else { continue }
      let value = out[valueRange]
      if value.hasPrefix("{") || value.hasPrefix("[") {
        out = String(out[..<valueRange.lowerBound]) + "\"\(placeholder)\" … (the rest left out: it was inside a secret)"
      } else {
        out.replaceSubrange(valueRange, with: "\"\(placeholder)\"")
      }
    }
    return out
  }

  /// `"key"` `:` then a string (closed or cut off), an object or array's first character, or a plain value.
  nonisolated(unsafe) static let pairPattern = try! NSRegularExpression(
    pattern: #""((?:[^"\\]|\\.)*)"\s*:\s*("(?:[^"\\]|\\.)*(?:"|$)|[{\[]|[^,{}\[\]\s]+)"#)

  static func form(_ text: String, placeholder: String = placeholder) -> String {
    text.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
      let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2 else { return String(pair) }
      let name = String(parts[0]).removingPercentEncoding ?? String(parts[0])
      return isSecret(name) && !parts[1].isEmpty ? "\(parts[0])=\(placeholder)" : String(pair)
    }.joined(separator: "&")
  }
}

// MARK: - HAR

/// A request's bodies for `--bodies`, as far as Chromium still had them and up to the cap.
public struct DewNetworkBody: Sendable, Equatable {
  public var request: String?
  public var response: String?
  public var responseIsBase64: Bool
  public var truncated: Bool
  public init(request: String? = nil, response: String? = nil, responseIsBase64: Bool = false, truncated: Bool = false) {
    self.request = request; self.response = response; self.responseIsBase64 = responseIsBase64; self.truncated = truncated
  }
}

/// HAR 1.2 (http://www.softwareishard.com/blog/har-12-spec/), the format DevTools, proxies and Playwright read.
public enum DewHAR {
  public static func document(_ entries: [DewNetworkEntry], bodies: [String: DewNetworkBody] = [:], pageURL: String?,
                              version: String) -> [String: Any] {
    let started = entries.map(\.started).min() ?? Date()
    var log: [String: Any] = [
      "version": "1.2",
      "creator": ["name": "Dew", "version": version],
      "entries": entries.filter { !$0.beforeWatching }.map { entry($0, body: bodies[$0.id]) },
    ]
    if let pageURL {
      log["pages"] = [["id": "page_1", "title": pageURL, "startedDateTime": DewLogFormat.iso(started), "pageTimings": [String: Any]()]]
    }
    return ["log": log]
  }

  static func entry(_ e: DewNetworkEntry, body: DewNetworkBody?) -> [String: Any] {
    let timings = self.timings(e)
    let query = DewRedaction.queryItems(e.url).map { ["name": $0.name, "value": $0.value] }
    var request: [String: Any] = [
      "method": e.method ?? "GET", "url": e.url, "httpVersion": e.httpVersion ?? "", "cookies": [Any](),
      "headers": headers(e.requestHeaders), "queryString": query, "headersSize": -1, "bodySize": body?.request.map { $0.utf8.count } ?? 0,
    ]
    if let text = body?.request {
      request["postData"] = ["mimeType": e.requestHeaders.first { $0.key.lowercased() == "content-type" }?.value ?? "", "text": text]
    }
    var content: [String: Any] = ["size": e.encodedSize ?? 0, "mimeType": e.mimeType ?? ""]
    if let text = body?.response {
      content["text"] = text
      if body?.responseIsBase64 == true { content["encoding"] = "base64" }
      if body?.truncated == true { content["comment"] = "cut at dew's --body-limit" }
    }
    var out: [String: Any] = [
      "startedDateTime": DewLogFormat.iso(e.started),
      "time": timings.values.filter { $0 > 0 }.reduce(0, +) - max(0, timings["ssl"] ?? 0),
      "request": request,
      "response": [
        "status": e.status ?? 0, "statusText": e.statusText ?? "", "httpVersion": e.httpVersion ?? "", "cookies": [Any](),
        "headers": headers(e.responseHeaders), "content": content, "redirectURL": e.redirectedTo ?? "",
        "headersSize": -1, "bodySize": e.encodedSize ?? -1,
      ] as [String: Any],
      "cache": [String: Any](),
      "timings": timings,
      "_resourceType": (e.type ?? "other").lowercased(),
    ]
    if e.mainDocument { out["pageref"] = "page_1" }
    if let address = e.remoteAddress { out["serverIPAddress"] = address }
    if let error = e.error { out["_error"] = error }
    return out
  }

  static func headers(_ headers: [String: String]) -> [[String: String]] {
    headers.sorted { $0.key.lowercased() < $1.key.lowercased() }.map { ["name": $0.key, "value": $0.value] }
  }

  /// HAR's phases from CDP's `ResourceTiming` (each a millisecond offset from `requestTime`; -1 when it didn't happen).
  /// Without it (a failure, the cache), the whole time is waiting.
  static func timings(_ e: DewNetworkEntry) -> [String: Double] {
    let total = e.duration ?? 0
    guard let t = e.timing, let sendStart = t["sendStart"], sendStart >= 0 else {
      return ["blocked": -1, "dns": -1, "connect": -1, "ssl": -1, "send": 0, "wait": total, "receive": 0]
    }
    func span(_ a: String, _ b: String) -> Double {
      guard let start = t[a], let end = t[b], start >= 0, end >= start else { return -1 }
      return end - start
    }
    let first = ["dnsStart", "connectStart", "sendStart"].compactMap { t[$0] }.first { $0 >= 0 } ?? sendStart
    let headersEnd = t["receiveHeadersEnd"] ?? sendStart
    let send = max(0, (t["sendEnd"] ?? sendStart) - sendStart)
    let wait = max(0, headersEnd - (t["sendEnd"] ?? sendStart))
    return ["blocked": first, "dns": span("dnsStart", "dnsEnd"), "connect": span("connectStart", "connectEnd"),
            "ssl": span("sslStart", "sslEnd"), "send": send, "wait": wait, "receive": max(0, total - headersEnd)]
  }
}

// MARK: - Shared

public enum DewLogFormat {
  /// A number a page or the engine gave (a console argument, resource timing) as an `Int`; nil when it isn't finite or
  /// is past 2^53. `Int(_:)` traps on those, and a page that logs `1e300` mustn't take Dew down.
  public static func whole(_ value: Double) -> Int? {
    guard value.isFinite, abs(value) <= 9_007_199_254_740_992 else { return nil }
    return Int(value)
  }

  /// Whether a file that's there may be replaced by `dew console` / `dew network -o`: one of Dew's logs, by its name (a
  /// log, JSON lines, a HAR, text) and how it starts (nothing, a JSON object, or a line's time). Never `~/.zshrc`.
  public static func isDewLog(name: String, head: Data) -> Bool {
    let ext = (name as NSString).pathExtension.lowercased()
    guard ["log", "jsonl", "har", "txt"].contains(ext) else { return false }
    let text = String(decoding: head.prefix(64), as: UTF8.self)
    return text.isEmpty || text.hasPrefix("{") || text.range(of: #"^\d\d:\d\d:\d\d\.\d\d\d "#, options: .regularExpression) != nil
  }

  /// `14:02:03.120`, local time: what `--since 14:02:03` takes back.
  public static func clock(_ date: Date) -> String {
    let c = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
    return String(format: "%02d:%02d:%02d.%03d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0, (c.nanosecond ?? 0) / 1_000_000)
  }

  public static func iso(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
  }

  public static func bytes(_ count: Int) -> String {
    if count < 1024 { return "\(count) B" }
    if count < 1024 * 1024 { return String(format: "%.1f KB", Double(count) / 1024) }
    return String(format: "%.1f MB", Double(count) / 1024 / 1024)
  }

  /// One JSON object per line.
  public static func jsonLine(_ value: some Encodable) -> String {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(iso(date))
    }
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }
}

/// `--since`: how far back a listing goes.
public enum DewSince: Equatable, Sendable {
  /// Since this caller last asked about this page (`dew console --since last`).
  case last
  /// Since the page's document loaded (its last navigation).
  case load
  case date(Date)

  /// `30s`, `5m`, `2h`, `1d` or plain seconds back; a time of day as the log prints it (`14:02:03.120`, the last time it
  /// was that); an ISO 8601 date; `last`; `load`.
  public static func parse(_ text: String, now: Date = Date(), calendar: Calendar = .current) -> DewSince? {
    let text = text.trimmingCharacters(in: .whitespaces).lowercased()
    switch text {
    case "last": return .last
    case "load", "navigation", "page": return .load
    default: break
    }
    let units: [Character: Double] = ["s": 1, "m": 60, "h": 3_600, "d": 86_400]
    if let unit = text.last.flatMap({ units[$0] }), let n = DewArguments.number(String(text.dropLast())), n >= 0 {
      return .date(now.addingTimeInterval(-n * unit))
    }
    if let n = DewArguments.number(text), n >= 0 { return .date(now.addingTimeInterval(-n)) }
    let clock = text.split(separator: ":")
    if (2...3).contains(clock.count), let h = Int(clock[0]), let m = Int(clock[1]), (0..<24).contains(h), (0..<60).contains(m) {
      let seconds = clock.count == 3 ? Double(clock[2]) : 0
      guard let seconds, seconds >= 0, seconds < 61 else { return nil }
      var parts = calendar.dateComponents([.year, .month, .day], from: now)
      parts.hour = h; parts.minute = m; parts.second = Int(seconds)
      parts.nanosecond = Int((seconds - seconds.rounded(.down)) * 1_000_000_000)
      guard var date = calendar.date(from: parts) else { return nil }
      if date > now { date = calendar.date(byAdding: .day, value: -1, to: date) ?? date }
      return .date(date)
    }
    let iso = ISO8601DateFormatter()
    for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
      iso.formatOptions = options
      if let date = iso.date(from: text.uppercased()) { return .date(date) }
    }
    return nil
  }
}
