import AppKit
import DewCore

/// `dew console` and `dew network`: a page's console and requests, written to a file under
/// `$TMPDIR/dew/` whose path and a short summary are printed, so an agent greps the file instead of reading it all.
///
/// A page is watched from the first `dew console` / `dew network` on it, not always: the DevTools domains this needs
/// (`Runtime`, `Log`, `Network`) cost the page time and memory and can be seen by it, so only pages an agent asks about
/// pay. `Runtime.enable` and `Log.enable` hand over what the page logged before (Chromium keeps the last 1000 messages
/// of its document), so the first look still has the load's errors. Requests from before are only the page's resource
/// timing (no method, headers or failures); `--reload` reloads the page under watch to see them all. A watch ends when
/// the page closes, 15 minutes after the last look (none while one follows), with `--stop`, or when "Allow agents"
/// goes off. Each page keeps at most `PageLogs.consoleLimit` messages and `DewNetworkLog.limit`
/// requests, and Chromium at most `networkBuffer` bytes of bodies. Secrets are always left out of both files
/// (`DewRedaction`).
extension DewCommands {
  func console(_ args: DewArguments) async throws -> Output {
    let summary = try tab(args[option: "tab"])
    let level = try args[option: "level"].map { name in
      guard let level = DewConsoleLevel(name: name) else { throw Failure("--level is one of debug, info, warning, error", code: 2) }
      return level
    } ?? .debug
    let since = try sinceOption(args)
    let format = try fileFormat(args, allowsHAR: false)
    if args.has("stop") { return stopWatching(summary, console: true) }
    try refuseLogsUnderErrorCard(summary)
    // A page's messages and requests are its site's content.
    let shown = try await requireAgentAccess(to: summary)
    let logs = try await watch(summary, console: true, network: false)
    if args.has("reload") { try await reloadUnderWatch(summary) }
    // Following starts from now unless --since says how far back.
    let from = since == nil && args.has("follow") ? Date() : logs.start(of: since, for: "console")
    // What it holds began when the console's watch did (the page's network watch may be older).
    let allowed = try await requireAgentAccess(toSitesIn: logs, since: max(from, logs.consoleSince), besides: shown)
    logs.asked("console")
    let keep: (DewConsoleEntry) -> Bool = { $0.time >= from && ($0.level >= level || $0.isNavigation) }
    let file = try logFile(args, "console", summary, format)
    if args.has("follow") {
      return try await follow(logs, file: file, format: format, timeout: args[option: "timeout"] == nil ? nil : timeout(args),
                              allowed: allowed, while: { $0.watchesConsole }) { [weak logs] writer in
        (logs?.console ?? []).filter(keep).forEach { writer.add(console: $0) }
        return logs?.onConsole { entry in if keep(entry), logs?.showsAllowedSite(allowed) == true { writer.add(console: entry) } }
      } done: { writer in Self.consoleSummary(writer.tally, file: file, logs: logs) }
    }
    // Messages from before the watch come by kind (the page's, then the browser's): in time order here.
    let entries = logs.console.enumerated().filter { keep($0.element) }
      .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    let writer = try write(file, format: format) { writer in entries.forEach { writer.add(console: $0) } }
    return Self.consoleSummary(writer.tally, file: file, logs: logs)
  }

  func network(_ args: DewArguments) async throws -> Output {
    let summary = try tab(args[option: "tab"])
    let since = try sinceOption(args)
    let format = try fileFormat(args, allowsHAR: true)
    let bodyLimit = try args[option: "body-limit"].map { text in
      guard let n = DewArguments.number(text), n >= 0, n <= 10_000_000 else { throw Failure("--body-limit is a number of bytes, up to 10000000", code: 2) }
      return Int(n)
    } ?? 64 * 1024
    if args.has("stop") { return stopWatching(summary, console: false) }
    try refuseLogsUnderErrorCard(summary)
    if args.has("bodies"), args.has("follow") { throw Failure("--bodies can't go with --follow: ask for them afterwards", code: 2) }
    let shown = try await requireAgentAccess(to: summary)
    let logs = try await watch(summary, console: false, network: true)
    if args.has("reload") { try await reloadUnderWatch(summary) }
    let from = since == nil && args.has("follow") ? Date() : logs.start(of: since, for: "network")
    // From the network watch's start: requests from before it are its first document's (resource timing).
    let allowed = try await requireAgentAccess(toSitesIn: logs, since: max(from, logs.networkSince), besides: shown)
    logs.asked("network")
    let failedOnly = args.has("failed")
    let keep: (DewNetworkEntry) -> Bool = { $0.started >= from && (!failedOnly || $0.failed) }
    let file = try logFile(args, "network", summary, format)
    if args.has("follow") {
      return try await follow(logs, file: file, format: format, timeout: args[option: "timeout"] == nil ? nil : timeout(args),
                              allowed: allowed, while: { $0.watchesNetwork }) { [weak logs] writer in
        (logs?.network.entries ?? []).filter { keep($0) && $0.isDone }.forEach { writer.add(request: $0) }
        return logs?.onRequest { entry in if keep(entry), logs?.showsAllowedSite(allowed) == true { writer.add(request: entry) } }
      } done: { writer in Self.networkSummary(writer.tally, file: file, logs: logs) }
    }
    let entries = logs.network.entries.filter(keep)
    let bodies = args.has("bodies") ? try await networkBodies(entries, logs: logs, limit: bodyLimit) : (found: [:], full: false)
    var tally: LogTally
    if format == .har {
      let har = DewHAR.document(entries.map { $0.redacted() }, bodies: bodies.found, pageURL: summary.url.map { DewRedaction.url($0.absoluteString) },
                                version: AppVersion.diagnostic())
      try writeData(Data(Self.json(har).utf8), to: file)
      let counter = LogWriter(format: .text, keepsLines: false)
      entries.forEach { counter.add(request: $0) }
      tally = counter.tally
    } else {
      tally = try write(file, format: format) { writer in entries.forEach { writer.add(request: $0, body: bodies.found[$0.id]) } }.tally
    }
    tally.bodiesStopped = bodies.full
    return Self.networkSummary(tally, file: file, logs: logs)
  }

  /// A listing holds what the page logged on every site it was on since `from`, not only the one it shows now: each of
  /// those asks, as reading it would (a watch outlasts navigations, and `navigate` doesn't ask). The sites allowed; nil
  /// where Dew doesn't ask.
  /// The page can go on to other sites while the person answers (another command's `navigate`): the sites are read
  /// again after each round of questions, until there's nothing new to ask about. What's listed is read right after,
  /// with nothing awaited in between.
  func requireAgentAccess(toSitesIn logs: PageLogs, since from: Date, besides shown: String?) async throws -> Set<String>? {
    guard isAsking else { return nil }
    var allowed = Set([shown].compactMap { $0 })
    for _ in 0..<5 {
      logs.noteAddress()
      let new = logs.sites(since: from).filter { !allowed.contains($0) }
      if new.isEmpty { return allowed }
      for site in new {
        try await requireAgentAccess(toSite: site)
        allowed.insert(site)
      }
    }
    throw Failure("the page kept going to other sites while Dew asked the person; try again")
  }

  // MARK: Options

  func sinceOption(_ args: DewArguments) throws -> DewSince? {
    try args[option: "since"].map { text in
      guard let since = DewSince.parse(text) else {
        throw Failure("--since takes 30s, 5m, 2h, a time as the log prints it (14:02:03), an ISO date, last, or load", code: 2)
      }
      return since
    }
  }

  enum LogFormat { case text, jsonl, har }

  func fileFormat(_ args: DewArguments, allowsHAR: Bool) throws -> LogFormat {
    if args.has("har") {
      guard allowsHAR else { throw Failure("--har is for dew network", code: 2) }
      guard !args.has("jsonl"), !args.has("follow") else { throw Failure("--har can't go with --jsonl or --follow", code: 2) }
      return .har
    }
    return args.has("jsonl") ? .jsonl : .text
  }

  /// `-o FILE`, else one file per page and kind in `$TMPDIR/dew/`, rewritten each time: the latest look is always there.
  /// A follow has a file of its own, which a look meanwhile doesn't replace under it.
  func logFile(_ args: DewArguments, _ kind: String, _ summary: TabSummary, _ format: LogFormat) throws -> URL {
    if let given = args[option: "output"] {
      let file = path(given)
      try refuseReplacing(file)
      return file
    }
    let ext = format == .har ? "har" : format == .jsonl ? "jsonl" : "log"
    let name = "\(kind)-\(Self.shortID(summary.id))\(args.has("follow") ? "-follow" : "")"
    return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dew/\(name).\(ext)")
  }

  // MARK: Watching

  /// The page's watch, started (or widened to `console` / `network`) as asked.
  func watch(_ summary: TabSummary, console: Bool, network: Bool) async throws -> PageLogs {
    if let question = pageDialog(of: summary) {
      throw Failure("the page is waiting on its dialog, so it can't be watched yet: \(question) (dew dialog accept or dismiss answers it)")
    }
    // Under Dew's error card (not a certificate warning) its logs are still the page's (`AgentErrorCard.refusesLogs`).
    let browser = try await browser(summary, underErrorCard: errorCard(on: summary).map { !$0.refusesLogs } ?? false)
    if let logs = pageLogs[summary.id], logs.browser !== browser {
      // The page was loaded again from nothing (unloaded to save memory, its process gone): a new DevTools session.
      logs.stop()
      pageLogs[summary.id] = nil
    }
    let logs = pageLogs[summary.id] ?? PageLogs(tabID: summary.id, browser: browser, commands: self)
    pageLogs[summary.id] = logs
    do {
      try await logs.start(console: console, network: network)
    } catch let failure as Failure {
      throw failure
    } catch {
      throw Failure("couldn't watch the page: \(error)")
    }
    return logs
  }

  func stopWatching(_ summary: TabSummary, console: Bool) -> Output {
    guard let logs = pageLogs[summary.id] else { return Output("that page isn't being watched") }
    logs.stop(console: console, network: !console)
    if logs.isIdle { pageLogs[summary.id] = nil }
    return Output("stopped watching the page's \(console ? "console" : "requests")")
  }

  /// Every watch ends: "Allow agents" went off.
  func stopWatchingPages() {
    for logs in pageLogs.values { logs.stop() }
    pageLogs = [:]
  }

  /// `dew console` and `dew network` under a card: refused under a certificate warning (or one being left); under Dew's
  /// other cards they go on (`AgentErrorCard.refusesLogs`).
  func refuseLogsUnderErrorCard(_ summary: TabSummary) throws {
    if let card = errorCard(on: summary), card.refusesLogs { throw Failure(card.refusal) }
  }

  func reloadUnderWatch(_ summary: TabSummary) async throws {
    let mark = try navigationMark(summary)
    agentNavigates(summary)
    try app.reload(summary.id, ignoringCache: false, byPerson: false)
    _ = try await waitForLoad(summary, timeout: 30, since: mark)
  }

  // MARK: Files

  /// `-o` replaces a file only when it's one of Dew's logs (`DewLogFormat.isDewLog`): a mistyped path mustn't wipe a
  /// person's file.
  func refuseReplacing(_ file: URL) throws {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory) else { return }
    if isDirectory.boolValue { throw Failure("\(file.path) is a folder: -o takes a file", code: 2) }
    let handle = try? FileHandle(forReadingFrom: file)
    let head = (try? handle?.read(upToCount: 64)) ?? nil
    try? handle?.close()
    guard DewLogFormat.isDewLog(name: file.lastPathComponent, head: head ?? Data()) else {
      throw Failure("\(file.path) is there and isn't one of Dew's logs, so it wasn't replaced: give -o a new file", code: 2)
    }
  }

  @discardableResult
  func write(_ file: URL, format: LogFormat, _ fill: (LogWriter) -> Void) throws -> LogWriter {
    let writer = LogWriter(format: format == .jsonl ? .jsonl : .text)
    fill(writer)
    try writeData(Data(writer.text.utf8), to: file)
    return writer
  }

  func writeData(_ data: Data, to file: URL) throws {
    do {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: file, options: .atomic)
    } catch {
      throw Failure("couldn't write \(file.path): \(error.localizedDescription)")
    }
  }

  /// `--follow`: what's there, then each new line as it comes, to the tool and to the file, until the tool leaves (^C),
  /// the page closes, its watch of this kind stops (`watching`) or `--timeout` passes. Ends with the summary. Nothing
  /// but the summary's tally is kept: a follow can run for hours.
  /// `allowed`: the sites the caller may read here (nil: Dew doesn't ask). The page going to another ends the follow, and
  /// what it logs there isn't sent.
  func follow(_ logs: PageLogs, file: URL, format: LogFormat, timeout: TimeInterval?, allowed: Set<String>?,
              while watching: (PageLogs) -> Bool, start: (LogWriter) -> AnyObject?, done: (LogWriter) -> Output) async throws -> Output {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard FileManager.default.createFile(atPath: file.path, contents: nil), let handle = try? FileHandle(forWritingTo: file) else {
      throw Failure("couldn't write \(file.path)")
    }
    defer { try? handle.close() }
    let stream = Self.stream
    let writer = LogWriter(format: format == .jsonl ? .jsonl : .text, keepsLines: false) { line in
      try? handle.write(contentsOf: Data((line + "\n").utf8))
      stream?(line)
    }
    let subscription = start(writer)
    logs.followers += 1
    defer { logs.followers -= 1; logs.asked(nil) }
    let started = Date()
    var lastBeat = Date()
    while !Task.isCancelled, pageLogs[logs.tabID] === logs, watching(logs), logs.browser != nil, !logs.leftAllowedSites(allowed) {
      if let timeout, Date().timeIntervalSince(started) >= timeout { break }
      // The tool stops reading after its --timeout of silence: an empty line now and then keeps it.
      if Date().timeIntervalSince(lastBeat) > 20 { stream?(""); lastBeat = Date() }
      try? await Task.sleep(for: .milliseconds(250))
    }
    withExtendedLifetime(subscription) {}
    var output = done(writer)
    if logs.leftAllowedSites(allowed), let site = logs.currentSite {
      output.text += "\nthe page went to \(site), which this follow wasn't allowed on, so it ended: run it again to ask"
      if var data = output.data as? [String: Any] {
        data["endedAtSite"] = site
        output.data = data
      }
    }
    return output
  }

  /// All of one `--bodies`' bodies together stop here: past it the rest go without.
  static let bodiesLimit = 50_000_000

  /// `--bodies`: what Chromium still has of each request's bodies (`Network.getResponseBody`, `getRequestPostData`), with
  /// secrets out, then each cut at `limit` bytes (redacted first: JSON cut short doesn't parse), up to
  /// `bodiesLimit` in all. `full`: that was reached.
  func networkBodies(_ entries: [DewNetworkEntry], logs: PageLogs, limit: Int) async throws -> (found: [String: DewNetworkBody], full: Bool) {
    guard let browser = logs.browser else { return ([:], false) }
    var out: [String: DewNetworkBody] = [:]
    var total = 0
    // A redirect's hop ("id#n") and requests from before the watch have nothing left to ask for.
    for entry in entries.suffix(300) where !entry.id.contains("#") && !entry.beforeWatching && entry.duration != nil {
      try Task.checkCancellation()
      guard total < Self.bodiesLimit else { return (out, true) }
      var body = DewNetworkBody()
      if entry.error == nil, let json = try? await browser.devToolsMethod("Network.getResponseBody", params: ["requestId": entry.id]),
         let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any], let text = object["body"] as? String {
        let base64 = object["base64Encoded"] as? Bool ?? false
        let shown = base64 ? text : DewRedaction.body(text, mimeType: entry.mimeType)
        let cut = Self.cut(shown, limit: base64 ? limit * 4 / 3 : limit)
        body.response = cut.text
        body.responseIsBase64 = base64
        body.truncated = cut.truncated
      }
      if entry.method != "GET", entry.method != "HEAD",
         let json = try? await browser.devToolsMethod("Network.getRequestPostData", params: ["requestId": entry.id]),
         let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any], let text = object["postData"] as? String {
        let type = entry.requestHeaders.first { $0.key.lowercased() == "content-type" }?.value
        let cut = Self.cut(DewRedaction.body(text, mimeType: type), limit: limit)
        body.request = cut.text
        body.truncated = body.truncated || cut.truncated
      }
      total += (body.request?.utf8.count ?? 0) + (body.response?.utf8.count ?? 0)
      if body.request != nil || body.response != nil { out[entry.id] = body }
    }
    return (out, false)
  }

  static func cut(_ text: String, limit: Int) -> (text: String, truncated: Bool) {
    guard text.utf8.count > limit else { return (text, false) }
    return (String(decoding: text.utf8.prefix(limit), as: UTF8.self), true)
  }

  // MARK: Summaries

  static func consoleSummary(_ tally: LogTally, file: URL, logs: PageLogs?) -> Output {
    let plural = { (n: Int, word: String) in "\(n) \(word)\(n == 1 ? "" : "s")" }
    var lines = [file.path, "\(plural(tally.messages, "message")): \(plural(tally.errors, "error")), \(plural(tally.warnings, "warning"))"]
    for error in tally.lastErrors { lines.append("  " + clip(error, 120)) }
    if let logs, logs.consoleDropped > 0 { lines.append("(\(logs.consoleDropped) older messages were let go: Dew keeps the last \(PageLogs.consoleLimit))") }
    if let logs, let note = logs.takeNote() { lines.append(note) }
    return Output(lines.joined(separator: "\n"), data: [
      "path": file.path, "messages": tally.messages, "errors": tally.errors, "warnings": tally.warnings,
      "lastErrors": tally.lastErrors, "watchingSince": DewLogFormat.iso(logs?.consoleSince ?? Date()),
    ] as [String: Any])
  }

  static func networkSummary(_ tally: LogTally, file: URL, logs: PageLogs?) -> Output {
    var head = "\(tally.requests) request\(tally.requests == 1 ? "" : "s"), \(tally.failed) failed, \(DewLogFormat.bytes(tally.bytes))"
    if tally.loading > 0 { head += ", \(tally.loading) still loading" }
    var lines = [file.path, head]
    for entry in tally.lastFailures {
      lines.append("  \(entry.status.map(String.init) ?? entry.error ?? "failed") \(entry.method ?? "") \(clip(entry.url, 100))")
    }
    if tally.bodiesStopped { lines.append("(bodies stopped at \(DewLogFormat.bytes(Self.bodiesLimit)) in all: the later requests have none)") }
    if let logs, let note = logs.takeNote() { lines.append(note) }
    return Output(lines.joined(separator: "\n"), data: [
      "path": file.path, "requests": tally.requests, "failed": tally.failed, "bytes": tally.bytes, "loading": tally.loading,
      "failures": tally.lastFailures.map { ["url": $0.url, "status": orNull($0.status), "error": orNull($0.error)] as [String: Any] },
      "bodiesStopped": tally.bodiesStopped, "watchingSince": DewLogFormat.iso(logs?.networkSince ?? Date()),
    ] as [String: Any])
  }
}

// MARK: - The writer

/// What a listing held, for its summary: counts and the last few problems, as written (secrets out).
struct LogTally {
  var messages = 0, errors = 0, warnings = 0
  var lastErrors: [String] = []
  var requests = 0, failed = 0, bytes = 0, loading = 0
  var lastFailures: [DewNetworkEntry] = []
  var bodiesStopped = false
}

/// Lines for a log file (and `--follow`): text an agent greps, or one JSON object per line. Secrets always out.
/// A follow's writer keeps no lines (`keepsLines` false), only the tally.
@MainActor final class LogWriter {
  enum Format { case text, jsonl }
  let format: Format
  let keepsLines: Bool
  let emit: ((String) -> Void)?
  private(set) var lines: [String] = []
  private(set) var tally = LogTally()

  init(format: Format, keepsLines: Bool = true, emit: ((String) -> Void)? = nil) {
    self.format = format; self.keepsLines = keepsLines; self.emit = emit
  }

  var text: String { lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n" }

  func add(console entry: DewConsoleEntry) {
    let shown = entry.redacted()
    if !shown.isNavigation {
      tally.messages += 1
      if shown.level == .warning { tally.warnings += 1 }
      if shown.level == .error {
        tally.errors += 1
        tally.lastErrors = Array((tally.lastErrors + [shown.text]).suffix(3))
      }
    }
    put(format == .jsonl ? DewLogFormat.jsonLine(shown) : shown.logText)
  }

  func add(request entry: DewNetworkEntry, body: DewNetworkBody? = nil) {
    let shown = entry.redacted()
    tally.requests += 1
    tally.bytes += shown.encodedSize ?? 0
    if !shown.isDone { tally.loading += 1 }
    if shown.failed {
      tally.failed += 1
      tally.lastFailures = Array((tally.lastFailures + [shown]).suffix(5))
    }
    guard keepsLines || emit != nil else { return }
    switch format {
    case .jsonl:
      put(DewLogFormat.jsonLine(NetworkLine(entry: shown, requestBody: body?.request, responseBody: body?.response,
                                     responseBodyIsBase64: body?.responseIsBase64 == true ? true : nil)))
    case .text:
      var text = shown.logText(redacting: false)
      if let request = body?.request { text += "\n    > " + request.replacingOccurrences(of: "\n", with: "\n      ") }
      if let response = body?.response {
        text += body?.responseIsBase64 == true ? "\n    < (binary, \(response.count * 3 / 4) bytes)"
          : "\n    < " + response.replacingOccurrences(of: "\n", with: "\n      ")
      }
      put(text)
    }
  }

  private func put(_ line: String) {
    if keepsLines { lines.append(line) }
    emit?(line)
  }
}

/// A request as one JSON line, with its bodies when asked for.
private struct NetworkLine: Encodable {
  var entry: DewNetworkEntry
  var requestBody: String?
  var responseBody: String?
  var responseBodyIsBase64: Bool?

  enum Keys: String, CodingKey { case requestBody, responseBody, responseBodyIsBase64 }

  func encode(to encoder: Encoder) throws {
    try entry.encode(to: encoder)
    var container = encoder.container(keyedBy: Keys.self)
    try container.encodeIfPresent(requestBody, forKey: .requestBody)
    try container.encodeIfPresent(responseBody, forKey: .responseBody)
    try container.encodeIfPresent(responseBodyIsBase64, forKey: .responseBodyIsBase64)
  }
}

// MARK: - A watched page

/// What one page logged and loaded since `dew` began watching it, from its DevTools events.
@MainActor final class PageLogs {
  static let consoleLimit = 2_000
  /// Chromium's buffer for the bodies of a watched page's responses (`Network.enable`; its default is 100 MB a page).
  static let networkBuffer = (total: 10_000_000, resource: 2_000_000)
  /// A watch nobody has looked at for this long ends.
  static let idleLimit: TimeInterval = 15 * 60

  let tabID: UUID
  weak var browser: (any BrowserHandle)?
  /// `browser`'s, for `DevToolsDomains` once it's gone.
  private let browserKey: ObjectIdentifier
  private weak var commands: DewCommands?
  private var observation: AnyObject?
  private(set) var watchesConsole = false
  private(set) var watchesNetwork = false
  private(set) var console: [DewConsoleEntry] = []
  private(set) var consoleDropped = 0
  var network = DewNetworkLog()
  private(set) var consoleSince = Date()
  private(set) var networkSince = Date()
  private var mainFrameID: String?
  /// When each kind was last asked about (`--since last`).
  private var lastAsked: [String: Date] = [:]
  private var lastLook = Date()
  var followers = 0
  private var consoleListeners: [UUID: (DewConsoleEntry) -> Void] = [:]
  private var requestListeners: [UUID: (DewNetworkEntry) -> Void] = [:]
  /// A navigation began; its line is waiting for the new document's address.
  private var pendingNavigation: Int?
  /// The navigation line, until the first message after it: its time is when the event got here, which can be after
  /// the new document's first messages were logged, so it takes theirs.
  private var navigationBeforeFirst: Int?
  private var releaseScheduled = false
  private var housekeeping: Task<Void, Never>?
  /// Said once, with the next summary (what the first look can't show).
  private var note: String?
  /// The site of each document the page showed since the watch began, from when it began: what was logged is theirs.
  private(set) var documents: [(at: Date, site: String?)] = []
  /// A new document began (the console's contexts cleared) and its address isn't known yet.
  private var documentPending = false
  var currentSite: String? { documents.last?.site }
  /// The site of the page's address when last looked at (`noteAddress`); nil before the first look.
  private var addressSite: String??

  init(tabID: UUID, browser: any BrowserHandle, commands: DewCommands) {
    self.tabID = tabID; self.browser = browser; self.commands = commands
    browserKey = ObjectIdentifier(browser)
  }

  var isWatching: Bool { (watchesConsole || watchesNetwork) && browser != nil }
  var isIdle: Bool { !watchesConsole && !watchesNetwork }

  func start(console wantsConsole: Bool, network wantsNetwork: Bool) async throws {
    guard let browser else { throw DewCommands.Failure("that page is gone") }
    lastLook = Date()
    if observation == nil {
      observation = browser.observeDevToolsEvents { [weak self] method, params in self?.receive(method, params) }
      guard observation != nil else { throw DewCommands.Failure("this engine has no DevTools protocol, so pages can't be watched") }
      let tree = try? await browser.devToolsMethod("Page.getFrameTree", params: [:])
      mainFrameID = tree.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        .flatMap { ($0["frameTree"] as? [String: Any])?["frame"] as? [String: Any] }?["id"] as? String
      noteDocument(browser.state.url)
      addressSite = .some(AgentSite.site(of: browser.state.url))
      keepHouse()
    }
    // Watching from before the enable (what it hands over comes as events meanwhile), and not if it failed: the next look
    // tries again.
    if wantsConsole, !watchesConsole {
      watchesConsole = true
      consoleSince = Date()
      do {
        try await DevToolsDomains.enable("Runtime", on: browser)
        do {
          try await DevToolsDomains.enable("Log", on: browser)
        } catch {
          DevToolsDomains.release("Runtime", on: browser)
          throw error
        }
      } catch {
        watchesConsole = false
        console = []
        throw error
      }
      // The messages from before arrive as events after the answer: give them a moment to land.
      try? await Task.sleep(for: .milliseconds(150))
    }
    if wantsNetwork, !watchesNetwork {
      watchesNetwork = true
      networkSince = Date()
      network.mainFrameID = mainFrameID
      do {
        try await DevToolsDomains.enable("Network", on: browser)
      } catch {
        watchesNetwork = false
        network = DewNetworkLog()
        throw error
      }
      await addRequestsFromBefore(browser)
    }
  }

  /// Ends the watch of `console` / `network` (both by default); the page's domains are let go once nothing else uses them.
  func stop(console: Bool = true, network: Bool = true) {
    let browser = browser
    if console, watchesConsole {
      watchesConsole = false
      self.console = []
      consoleListeners = [:]
      if let browser {
        DevToolsDomains.release("Runtime", on: browser)
        DevToolsDomains.release("Log", on: browser)
      }
    }
    if network, watchesNetwork {
      watchesNetwork = false
      self.network = DewNetworkLog()
      requestListeners = [:]
      if let browser { DevToolsDomains.release("Network", on: browser) }
    }
    if isIdle {
      observation = nil
      housekeeping?.cancel()
    }
    if browser == nil { DevToolsDomains.forget(browserKey) }
  }

  func asked(_ kind: String?) {
    lastLook = Date()
    if let kind { lastAsked[kind] = Date() }
  }

  /// Where a listing starts: `--since`, else the watch's start.
  func start(of since: DewSince?, for kind: String) -> Date {
    switch since {
    case nil: return .distantPast
    case .date(let date): return date
    case .last: return lastAsked[kind] ?? .distantPast
    case .load:
      if kind == "console" { return console.last(where: \.isNavigation)?.time ?? .distantPast }
      return network.entries.last(where: \.mainDocument)?.started ?? .distantPast
    }
  }

  /// The sites of the documents whose time overlaps `from` to now, in order, blank ones left out.
  func sites(since from: Date) -> [String] {
    var out: [String] = []
    for (index, document) in documents.enumerated() {
      let ended = index + 1 < documents.count ? documents[index + 1].at : .distantFuture
      guard ended > from, let site = document.site, !out.contains(site) else { continue }
      out.append(site)
    }
    return out
  }

  /// Whether what the page logs now may go to a follow: it's on a site in `allowed` (any, where Dew doesn't ask: nil; a
  /// blank page too). A document whose address isn't in yet is on none.
  func showsAllowedSite(_ allowed: Set<String>?) -> Bool {
    guard let allowed else { return true }
    noteAddress()
    guard !documentPending else { return false }
    return currentSite.map(allowed.contains) ?? true
  }

  /// Whether the page went to a site outside `allowed`, which ends a follow (a document still coming doesn't).
  func leftAllowedSites(_ allowed: Set<String>?) -> Bool {
    guard let allowed else { return false }
    noteAddress()
    guard let site = currentSite else { return false }
    return !allowed.contains(site)
  }

  /// A page restored from the back-forward cache makes no request and no new context: only its address says it moved.
  /// Noted when the address's site changes, not whenever it differs from the last document's: a navigation's request
  /// comes before its address does, and the old address mustn't count as a move back.
  func noteAddress() {
    let site = AgentSite.site(of: browser?.state.url)
    defer { addressSite = site }
    guard let previous = addressSite, previous != site, !documentPending, site != currentSite else { return }
    noteDocument(browser?.state.url)
  }

  private func noteDocument(_ url: URL?) {
    documentPending = false
    let site = AgentSite.site(of: url)
    if let last = documents.last, last.site == site { return }
    documents.append((Date(), site))
  }

  func takeNote() -> String? {
    defer { note = nil }
    return note
  }

  func onConsole(_ listener: @escaping (DewConsoleEntry) -> Void) -> AnyObject {
    let id = UUID()
    consoleListeners[id] = listener
    return Subscription { [weak self] in self?.consoleListeners[id] = nil }
  }

  func onRequest(_ listener: @escaping (DewNetworkEntry) -> Void) -> AnyObject {
    let id = UUID()
    requestListeners[id] = listener
    return Subscription { [weak self] in self?.requestListeners[id] = nil }
  }

  // MARK: Events

  private func receive(_ method: String, _ params: [String: Any]) {
    if method.hasPrefix("Network.") {
      guard watchesNetwork else { return }
      // A new document for the page (each hop of a redirect too): what follows is its site's.
      if method == "Network.requestWillBeSent", params["type"] as? String == "Document",
         mainFrameID == nil || params["frameId"] as? String == mainFrameID,
         let url = (params["request"] as? [String: Any])?["url"] as? String {
        noteDocument(URL(string: url))
      }
      for entry in network.apply(method: method, params: params) { requestListeners.values.forEach { $0(entry) } }
      return
    }
    guard watchesConsole else { return }
    switch method {
    case "Runtime.executionContextsCleared":
      // A new document: its line gets the address once the page's context comes back.
      append(DewConsoleEntry(time: Date(), level: .info, kind: "navigation", text: "page: …"), announce: false)
      pendingNavigation = console.count - 1
      navigationBeforeFirst = console.count - 1
      documentPending = true
    case "Runtime.executionContextCreated":
      let context = params["context"] as? [String: Any]
      let aux = context?["auxData"] as? [String: Any]
      guard aux?["isDefault"] as? Bool == true, mainFrameID == nil || aux?["frameId"] as? String == mainFrameID else { return }
      // The context's own origin first: the browser's address can still be the last document's.
      if documentPending {
        noteDocument((context?["origin"] as? String).flatMap(URL.init(string:)).flatMap { $0.host == nil ? nil : $0 } ?? browser?.state.url)
      }
      guard let index = pendingNavigation, index < console.count else { return }
      pendingNavigation = nil
      console[index].text = "page: \(browser?.state.url?.absoluteString ?? context?["origin"] as? String ?? "")"
      consoleListeners.values.forEach { $0(console[index]) }
    default:
      guard let entry = DewConsoleEvents.entry(method: method, params: params) else { return }
      append(entry, announce: true)
      if method == "Runtime.consoleAPICalled" { releaseObjects() }
    }
  }

  private func append(_ entry: DewConsoleEntry, announce: Bool) {
    if !entry.isNavigation, let index = navigationBeforeFirst, index < console.count {
      navigationBeforeFirst = nil
      if entry.time <= console[index].time { console[index].time = entry.time.addingTimeInterval(-0.001) }
    }
    console.append(entry)
    if console.count > Self.consoleLimit {
      let extra = console.count - Self.consoleLimit
      console.removeFirst(extra)
      consoleDropped += extra
      pendingNavigation = pendingNavigation.map { $0 - extra }.flatMap { $0 >= 0 ? $0 : nil }
      navigationBeforeFirst = navigationBeforeFirst.map { $0 - extra }.flatMap { $0 >= 0 ? $0 : nil }
    }
    if announce { consoleListeners.values.forEach { $0(entry) } }
  }

  /// A console message's objects are kept for the DevTools session that saw them (to expand later) until let go: let
  /// them go now and then, or a page logging objects would keep them all.
  private func releaseObjects() {
    guard !releaseScheduled else { return }
    releaseScheduled = true
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard let self else { return }
      releaseScheduled = false
      _ = try? await browser?.devToolsMethod("Runtime.releaseObjectGroup", params: ["objectGroup": "console"])
    }
  }

  /// Requests that finished before the watch began, from the page's resource timing (no method, headers or failures).
  private func addRequestsFromBefore(_ browser: any BrowserHandle) async {
    let script = """
      (() => performance.getEntriesByType('navigation').concat(performance.getEntriesByType('resource').slice(-499)).map(e => ({
        url: e.name, type: e.entryType === 'navigation' ? 'navigation' : e.initiatorType, start: performance.timeOrigin + e.startTime,
        duration: e.duration, size: e.transferSize, status: e.responseStatus || 0 })))()
      """
    guard let json = try? await browser.evaluateJavaScript(script),
          let list = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] else { return }
    let types = ["navigation": "Document", "script": "Script", "link": "Stylesheet", "css": "Stylesheet", "img": "Image", "image": "Image",
                 "fetch": "Fetch", "xmlhttprequest": "XHR", "font": "Font", "video": "Media", "audio": "Media", "beacon": "Ping"]
    let entries = list.enumerated().compactMap { i, item -> DewNetworkEntry? in
      guard let url = item["url"] as? String, let start = item["start"] as? Double else { return nil }
      let kind = item["type"] as? String ?? "other"
      let status = (item["status"] as? Double).flatMap(DewLogFormat.whole)
      return DewNetworkEntry(id: "before-\(i)", method: nil, url: url, type: types[kind] ?? kind.capitalized,
                             started: Date(timeIntervalSince1970: start / 1000), duration: item["duration"] as? Double,
                             status: status == 0 ? nil : status, encodedSize: (item["size"] as? Double).flatMap(DewLogFormat.whole),
                             mainDocument: kind == "navigation", beforeWatching: true)
    }
    network.addBeforeWatching(entries)
    if !entries.isEmpty {
      note = "(\(entries.count) from before watching, seen only in the page's resource timing: no methods, headers or failures; --reload to see them all)"
    }
  }

  /// Ends the watch when the page is gone, and after `idleLimit` with nobody looking.
  private func keepHouse() {
    housekeeping?.cancel()
    housekeeping = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(30))
        guard let self, !Task.isCancelled else { return }
        let gone = browser == nil || (try? commands?.app.tab(tabID)) == nil
        let idle = followers == 0 && Date().timeIntervalSince(lastLook) > Self.idleLimit
        guard gone || idle else { continue }
        stop()
        if commands?.pageLogs[tabID] === self { commands?.pageLogs[tabID] = nil }
        return
      }
    }
  }
}

/// Held while listening; letting it go stops the listening.
private final class Subscription {
  let end: () -> Void
  init(_ end: @escaping () -> Void) { self.end = end }
  deinit { end() }
}

// MARK: - Shared DevTools domains

/// A page has one DevTools session for everything Dew asks of it, so a domain (`Network`, `Runtime`…) enabled for one
/// use is enabled for all, and disabling it would stop another's events. Uses count here: the first enables, the last
/// disables. The parameters are the domain's own (`params`), not each use's: `Network.enable` without them would put
/// Chromium's 100 MB buffer back.
@MainActor enum DevToolsDomains {
  private static var users: [ObjectIdentifier: [String: Int]] = [:]

  static let params: [String: [String: any Sendable]] = [
    "Network": ["maxTotalBufferSize": PageLogs.networkBuffer.total, "maxResourceBufferSize": PageLogs.networkBuffer.resource],
  ]

  /// Enables on their way, by page and domain: a use that comes meanwhile waits for it, and fails with it, rather than
  /// counting on events that may never come.
  private static var enabling: [ObjectIdentifier: [String: Task<Void, any Error>]] = [:]

  static func enable(_ domain: String, on browser: any BrowserHandle) async throws {
    let key = ObjectIdentifier(browser)
    users[key, default: [:]][domain, default: 0] += 1
    let pending: Task<Void, any Error>
    if let inFlight = enabling[key]?[domain] {
      pending = inFlight
    } else if users[key]?[domain] == 1 {
      pending = Task { @MainActor in _ = try await browser.devToolsMethod("\(domain).enable", params: params[domain] ?? [:]) }
      enabling[key, default: [:]][domain] = pending
    } else {
      return
    }
    do {
      try await pending.value
      clear(pending, domain, key)
    } catch {
      clear(pending, domain, key)
      release(domain, on: browser, disabling: false)
      throw error
    }
  }

  private static func clear(_ task: Task<Void, any Error>, _ domain: String, _ key: ObjectIdentifier) {
    guard enabling[key]?[domain] == task else { return }
    enabling[key]?[domain] = nil
    if enabling[key]?.isEmpty == true { enabling[key] = nil }
  }

  /// A page that went away: nothing to disable, and its identifier may be reused.
  static func forget(_ key: ObjectIdentifier) {
    users[key] = nil
    enabling[key] = nil
  }

  static func release(_ domain: String, on browser: any BrowserHandle, disabling: Bool = true) {
    let key = ObjectIdentifier(browser)
    guard let count = users[key]?[domain] else { return }
    users[key]?[domain] = count > 1 ? count - 1 : nil
    if users[key]?.isEmpty == true { users[key] = nil }
    guard count == 1, disabling else { return }
    Task { @MainActor in
      // Taken up again meanwhile: it's in use, and its enable has gone already.
      guard users[key]?[domain] == nil else { return }
      _ = try? await browser.devToolsMethod("\(domain).disable", params: [:])
    }
  }
}
