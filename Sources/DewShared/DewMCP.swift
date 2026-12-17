import Foundation
import ImageIO
import UniformTypeIdentifiers

/// `dew mcp`: Dew as a Model Context Protocol server over stdio, so any MCP client (Claude Code,
/// Claude Desktop, Cursor, Codex) can drive it with `{"command": "dew", "args": ["mcp"]}`.
///
/// One tool per command of the running app's catalog (`DewCatalog`), never a list of its own: a command the app gains
/// is a tool the next time the client asks. Every call is an ordinary `DewRequest` over the socket, so the app's checks,
/// the command-line switch and the exit statuses all apply as they do to a `dew` typed in a shell.
///
/// Speaks the 2026-07-28 revision (no handshake: each request carries its version in `_meta`; `server/discover`), and the
/// older `initialize` one (2024-11-05 to 2025-11-25), which most clients still use.
public final class DewMCPServer: @unchecked Sendable {
  /// What a request needs from outside: the catalog and the socket.
  public struct Backend: Sendable {
    /// The app's catalog, got as `way` says.
    public var catalog: @Sendable (_ way: CatalogWay) throws -> DewCatalog
    /// Sends one request and waits for the answer, for at most `timeout`; `cancel` closes the connection when the client
    /// gives up (the app then stops the command, `DewControlServer`). What the app says before its answer goes to `heard`.
    public var run: @Sendable (_ request: DewRequest, _ timeout: TimeInterval, _ cancel: DewMCPCancellation,
                               _ heard: @escaping @Sendable (DewLine) -> Void) throws -> DewResponse
    public var cwd: String
    /// How long a call waits when it doesn't give its own `timeout` (`dew --timeout S mcp`).
    public var timeout: TimeInterval

    public init(catalog: @escaping @Sendable (CatalogWay) throws -> DewCatalog,
                run: @escaping @Sendable (DewRequest, TimeInterval, DewMCPCancellation, @escaping @Sendable (DewLine) -> Void) throws -> DewResponse,
                cwd: String, timeout: TimeInterval = 120) {
      self.catalog = catalog; self.run = run; self.cwd = cwd; self.timeout = timeout
    }
  }

  /// How to get the catalog.
  public enum CatalogWay: Sendable {
    /// What the app saved in its profile when it last started (`DewWire.catalogFileName`); never connects.
    case saved
    /// The running app's, else what it saved; starts Dew only when there's neither (a profile it never ran on).
    case current
  }

  /// A failure the tool reports with its exit status (connecting, starting Dew).
  public typealias Failure = DewToolFailure

  public static let latestVersion = "2026-07-28"
  /// What the `initialize` handshake can agree on, newest first.
  public static let handshakeVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  public static var supportedVersions: [String] { [latestVersion] + handshakeVersions }
  /// A call's answer is cut at this many characters unless it says (`max_chars`): the app cuts it (`--max-chars`), and
  /// says where to read on (`offset`).
  public static let defaultMaxChars = 20_000
  /// The longest side of a picture sent to the model; the file keeps every pixel. (What Claude takes without scaling.)
  public static let imageMaxSide = 1568

  let backend: Backend
  let serverVersion: String
  /// Writes a notification to the client while a call runs (its progress, what Dew is waiting for).
  let notify: @Sendable (Data) -> Void
  private let lock = NSLock()
  private var cached: DewCatalog?
  private var handshakeVersion: String?
  /// `logging/setLevel` (the handshake): the least a log message must be to be sent.
  private var logLevel: String?
  static let logLevels = ["debug", "info", "notice", "warning", "error", "critical", "alert", "emergency"]

  public init(backend: Backend, serverVersion: String, notify: @escaping @Sendable (Data) -> Void = { _ in }) {
    self.backend = backend
    self.serverVersion = serverVersion
    self.notify = notify
  }

  // MARK: Messages

  public typealias JSON = [String: Any]

  /// Answers one JSON-RPC message (a request, a notification, or a batch of them); nil when there is nothing to send.
  public func handle(_ message: Any) -> Any? {
    if let batch = message as? [Any] {
      guard !batch.isEmpty else { return Self.error(id: NSNull(), code: -32600, message: "empty batch") }
      let answers = batch.compactMap { handle($0) }
      return answers.isEmpty ? nil : answers
    }
    guard let request = message as? JSON, request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String else {
      // A response (this server sends no requests) or nonsense.
      if let object = message as? JSON, object["result"] != nil || object["error"] != nil { return nil }
      return Self.error(id: (message as? JSON)?["id"] ?? NSNull(), code: -32600, message: "not a JSON-RPC 2.0 request")
    }
    let params = request["params"] as? JSON ?? [:]
    guard let id = request["id"] else {
      // Notifications need no answer: `initialized`, and anything newer, are noted and dropped.
      // lint: spelling-ok MCP's own notification name
      if method == "notifications/cancelled", let requestID = params["requestId"] { cancel(requestID: requestID) }
      return nil
    }
    let meta = params["_meta"] as? JSON ?? [:]
    let requested = meta["io.modelcontextprotocol/protocolVersion"] as? String
    if let requested, !Self.supportedVersions.contains(requested) {
      return Self.error(id: id, code: -32022, message: "Unsupported protocol version",
                        data: ["supported": Self.supportedVersions, "requested": requested])
    }
    // Stateless (2026-07-28): each request says which version it speaks and what the client can do.
    let stateless = requested != nil
    if stateless, meta["io.modelcontextprotocol/clientCapabilities"] as? JSON == nil {
      return Self.error(id: id, code: -32602, message: "_meta needs io.modelcontextprotocol/clientCapabilities")
    }
    if !stateless, method != "initialize", method != "server/discover", method != "ping", currentHandshake == nil {
      return Self.error(id: id, code: -32602, message: "missing _meta io.modelcontextprotocol/protocolVersion (or an initialize first)",
                        data: ["supported": Self.supportedVersions])
    }
    do {
      var result: JSON
      switch method {
      case "initialize": result = initialize(params)
      case "server/discover": result = discover()
      case "ping": result = [:]
      case "logging/setLevel":
        guard let level = params["level"] as? String, Self.logLevels.contains(level) else {
          throw RequestError(code: -32602, message: "level is one of \(Self.logLevels.joined(separator: ", "))")
        }
        lock.lock(); logLevel = level; lock.unlock()
        result = [:]
      case "tools/list": result = try listTools(stateless: stateless)
      case "tools/call": result = try callTool(params, id: id, stateless: stateless)
      default: return Self.error(id: id, code: -32601, message: "no method \(method)")
      }
      if stateless || method == "server/discover" {
        if result["resultType"] == nil { result["resultType"] = "complete" }
        var resultMeta = result["_meta"] as? JSON ?? [:]
        resultMeta["io.modelcontextprotocol/serverInfo"] = serverInfo
        result["_meta"] = resultMeta
      }
      return ["jsonrpc": "2.0", "id": id, "result": result]
    } catch let error as RequestError {
      return Self.error(id: id, code: error.code, message: error.message)
    } catch let failure as Failure {
      return Self.error(id: id, code: -32603, message: failure.message, data: ["exitCode": Int(failure.code)])
    } catch {
      return Self.error(id: id, code: -32603, message: "\(error)")
    }
  }

  struct RequestError: Error {
    var code: Int32
    var message: String
  }

  static func error(id: Any, code: Int32, message: String, data: Any? = nil) -> JSON {
    var error: JSON = ["code": Int(code), "message": message]
    if let data { error["data"] = data }
    return ["jsonrpc": "2.0", "id": id, "error": error]
  }

  var serverInfo: JSON { ["name": "dew", "title": "Dew", "version": serverVersion] }

  private var currentHandshake: String? {
    lock.lock(); defer { lock.unlock() }
    return handshakeVersion
  }

  // MARK: Lifecycle

  func initialize(_ params: JSON) -> JSON {
    let asked = params["protocolVersion"] as? String
    let version = asked.flatMap { Self.handshakeVersions.contains($0) ? $0 : nil } ?? Self.handshakeVersions[0]
    lock.lock(); handshakeVersion = version; lock.unlock()
    var result: JSON = ["protocolVersion": version, "capabilities": ["tools": ["listChanged": false], "logging": [:] as JSON],
                        "serverInfo": serverInfo]
    if let instructions = knownCatalog()?.instructions { result["instructions"] = instructions }
    return result
  }

  func discover() -> JSON {
    var result: JSON = ["supportedVersions": Self.supportedVersions, "capabilities": ["tools": [:] as JSON],
                        "ttlMs": 60_000, "cacheScope": "private"]
    if let instructions = knownCatalog()?.instructions { result["instructions"] = instructions }
    return result
  }

  /// The catalog if it can be had without asking Dew (the handshake shouldn't wait on it, or start it).
  func knownCatalog() -> DewCatalog? {
    lock.lock(); let known = cached; lock.unlock()
    if let known { return known }
    guard let saved = try? backend.catalog(.saved) else { return nil }
    lock.lock(); if cached == nil { cached = saved }; lock.unlock()
    return saved
  }

  /// The current catalog, kept for the calls after.
  func currentCatalog() throws -> DewCatalog {
    let fresh = try backend.catalog(.current)
    lock.lock(); cached = fresh; lock.unlock()
    return fresh
  }

  /// The catalog a call goes by: the one known, unless it hasn't the command (Dew was updated, or none is known yet).
  func catalog(for name: String) throws -> DewCatalog {
    lock.lock(); let known = cached; lock.unlock()
    if let known, known.command(name) != nil { return known }
    return try currentCatalog()
  }

  // MARK: Tools

  func listTools(stateless: Bool) throws -> JSON {
    let catalog = try currentCatalog()
    var result: JSON = ["tools": catalog.commands.filter(\.isTool).map(Self.tool)]
    if stateless {
      result["ttlMs"] = 60_000
      result["cacheScope"] = "private"
    }
    return result
  }

  /// An option's name as a tool property: `--keep-going` is `keep_going`.
  static func property(_ option: DewOptionInfo) -> String { option.name.replacingOccurrences(of: "-", with: "_") }

  /// Commands whose words are data rather than words: `batch` takes its steps as one JSON array of argument arrays
  /// (`dew batch -- '[["open", "…", "--wait"], ["text"]]'`), which a usage line can't say. The property, and its schema.
  static func dataWords(of command: DewCommandInfo) -> (property: String, schema: JSON)? {
    guard command.name == "batch", command.takesArguments else { return nil }
    return ("steps", ["type": "array", "minItems": 1, "items": ["type": "array", "minItems": 1, "items": ["type": "string"]] as JSON,
                      "description": "The commands to run, in order, each as its words after dew: [[\"open\", \"https://example.com\", \"--wait\"], [\"text\"]]"])
  }

  /// `--max-chars` and `--offset`, which every command takes (`DewOutputWindow`): the tool's `max_chars` and `offset`.
  static let windowOptions: Set<String> = ["max-chars", "offset"]

  /// Takes `--offset`: all but a command with a budget of its own, and one whose usage has `--max-chars` and no `--offset`
  /// (`batch`, whose cut is each step's).
  static func takesOffset(_ command: DewCommandInfo) -> Bool {
    let names = Set(command.options.map(\.name))
    return !command.ownBudget && (names.contains("offset") || !names.contains("max-chars"))
  }

  /// What `args` holds: the command's words, never its options. The usage line shows both, and a model that copied it
  /// wrote `["@5", "--note", "…"]` (Sonnet 5.5, in evals): everything in args goes after `--`, so the note became
  /// the label's text, too long for one, and the model kept reshaping its call. The options it may set are named. That
  /// it's a list, a string a word, is said in words too: "The command's words" alone had Sonnet send `"@2 Cleaning"`, one word.
  static func argsDescription(_ command: DewCommandInfo) -> String {
    let options = command.options.filter { !windowOptions.contains($0.name) }.map(property)
    let words = "A list of the command's words, one string each, in order: those of dew \(command.usage)"
    guard !options.isEmpty else { return words }
    return words + ", without its options. The options are inputs of their own (\(options.joined(separator: ", "))): not in this list, where a word that starts with a dash is still a word."
  }

  /// A command as an MCP tool: its words as `args`, each option a property of its own type.
  public static func tool(_ command: DewCommandInfo) -> JSON {
    var properties: JSON = [:]
    var required: [String] = []
    if let data = dataWords(of: command) {
      properties[data.property] = data.schema
      required.append(data.property)
    } else if command.takesArguments {
      properties["args"] = ["type": "array", "items": ["type": "string"], "description": argsDescription(command)] as JSON
    }
    for option in command.options where !windowOptions.contains(option.name) {
      if let value = option.value {
        properties[property(option)] = ["type": option.isNumber ? "number" : "string", "description": "--\(option.name) \(value)"] as JSON
      } else {
        properties[property(option)] = ["type": "boolean", "description": "--\(option.name)"] as JSON
      }
    }
    let own = Set(command.options.map(property))
    if !own.contains("json") {
      properties["json"] = ["type": "boolean", "description": "Data as JSON (ids, numbers) instead of text"] as JSON
    }
    if command.ownBudget {
      properties["max_chars"] = ["type": "integer", "minimum": 1, "description": "--max-chars n: how many characters to fit the answer into"] as JSON
    } else {
      properties["max_chars"] = ["type": "integer", "minimum": 0,
                                 "description": "Longest answer to return (default \(defaultMaxChars); 0: no limit). A longer one ends with the offset to read on from"] as JSON
    }
    if takesOffset(command) {
      properties["offset"] = ["type": "integer", "minimum": 0, "description": "Where to start reading a long answer: the offset a cut one gives"] as JSON
    }
    var description = command.summary + "\n\nUsage: dew " + command.usage
    if !command.personOnly.isEmpty {
      description += "\n\nOnly a person can use \(command.personOnly.map { "`\(command.name) \($0)`" }.joined(separator: ", ")), in Dew or a terminal."
    }
    var schema: JSON = ["type": "object", "properties": properties, "additionalProperties": false]
    if !required.isEmpty { schema["required"] = required }
    var tool: JSON = ["name": command.name, "description": description, "inputSchema": schema]
    var annotations: JSON = [:]
    if command.readOnly { annotations["readOnlyHint"] = true }
    if !annotations.isEmpty { tool["annotations"] = annotations }
    return tool
  }

  /// What a call's arguments mean on the command line: options first, then `--` and the words, so text that starts with a
  /// dash stays text.
  public static func argv(for command: DewCommandInfo, arguments: JSON) throws -> [String] {
    var argv = [command.name]
    let data = dataWords(of: command)
    let known = Set(command.options.map(property)).union([data?.property ?? "args", "json", "max_chars"]).union(takesOffset(command) ? ["offset"] : [])
    if let unknown = arguments.keys.sorted().first(where: { !known.contains($0) }) {
      throw Failure("\(command.name) has no argument \"\(unknown)\" (usage: dew \(command.usage))", code: 2)
    }
    // The app cuts the answer: by default too, except for a picture (its JSON is short) and a command with a budget of its
    // own (it has its own default).
    func count(_ key: String) throws -> Int? {
      guard let given = arguments[key], !(given is NSNull) else { return nil }
      guard let number = given as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue >= 0,
            number.doubleValue == number.doubleValue.rounded(), number.doubleValue <= Double(Int32.max) else {
        throw Failure("\(key) is a whole number, 0 or more", code: 2)
      }
      return number.intValue
    }
    let maxChars = try count("max_chars") ?? (command.ownBudget || command.image ? nil : defaultMaxChars)
    if let maxChars, maxChars > 0 { argv += ["--max-chars", String(maxChars)] }
    if let offset = try count("offset"), offset > 0 { argv += ["--offset", String(offset)] }
    for option in command.options where !windowOptions.contains(option.name) {
      guard let given = arguments[property(option)], !(given is NSNull) else { continue }
      if option.value == nil {
        guard let on = given as? Bool else { throw Failure("\(option.name) is true or false", code: 2) }
        if on { argv.append("--\(option.name)") }
      } else {
        guard let text = word(given) else { throw Failure("\(option.name) takes \(option.isNumber ? "a number" : "text")", code: 2) }
        argv += ["--\(option.name)", text]
      }
    }
    if let data {
      guard let steps = arguments[data.property] as? [Any], !steps.isEmpty else { throw Failure("\(data.property) is a list of commands, each a list of words", code: 2) }
      var lines: [[String]] = []
      for step in steps {
        guard let step = step as? [Any], !step.isEmpty else { throw Failure("each of \(data.property) is a list of words", code: 2) }
        var line: [String] = []
        for item in step {
          guard let text = word(item) else { throw Failure("each of \(data.property) is a list of words", code: 2) }
          line.append(text)
        }
        lines.append(line)
      }
      guard let encoded = try? JSONSerialization.data(withJSONObject: lines, options: [.withoutEscapingSlashes]) else {
        throw Failure("\(data.property) couldn't be written as JSON", code: 2)
      }
      return argv + ["--", String(decoding: encoded, as: UTF8.self)]
    }
    var words: [String] = []
    switch arguments["args"] {
    case nil, is NSNull: break
    case let list as [Any]:
      for item in list {
        guard let text = word(item) else { throw Failure("args is a list of words", code: 2) }
        words.append(text)
      }
    case let single?:
      guard let text = word(single) else { throw Failure("args is a list of words", code: 2) }
      words.append(text)
    }
    if !words.isEmpty {
      guard command.takesArguments else { throw Failure("\(command.name) takes no words, only its options (usage: dew \(command.usage))", code: 2) }
      if let first = words.first?.lowercased(), command.personOnly.contains(first) {
        throw Failure("only a person can use `dew \(command.name) \(first)`: ask them to, in Dew or a terminal", code: 1)
      }
      argv.append("--")
      argv += words
    }
    return argv
  }

  /// A word for the command line: text, or a number written the way a person would.
  static func word(_ value: Any) -> String? {
    if let text = value as? String { return text }
    if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
      let double = number.doubleValue
      guard double.isFinite else { return nil }
      return double == double.rounded() && abs(double) < 1e15 ? String(Int64(double)) : String(double)
    }
    return nil
  }

  func callTool(_ params: JSON, id: Any, stateless: Bool = false) throws -> JSON {
    guard let name = params["name"] as? String else { throw RequestError(code: -32602, message: "tools/call needs a name") }
    let arguments = params["arguments"] as? JSON ?? [:]
    // Cancellable from the moment it arrives: getting the catalog can mean starting Dew.
    let token = cancellation(for: id)
    let catalog: DewCatalog
    do {
      catalog = try self.catalog(for: name)
    } catch let failure as Failure {
      return Self.toolError(failure.message, code: failure.code, meaning: nil)
    }
    guard let command = catalog.command(name), command.isTool else {
      throw RequestError(code: -32602, message: "no tool \(name)")
    }
    let argv: [String]
    do { argv = try Self.argv(for: command, arguments: arguments) } catch let failure as Failure {
      return Self.toolError(failure.message, code: failure.code, meaning: catalog.exitMeaning(failure.code))
    }
    let wantsJSON = arguments["json"] as? Bool ?? false
    // A command's own `--timeout` is how long it may take; the answer gets a little longer, as in the tool.
    var timeout = backend.timeout
    if let seconds = (arguments["timeout"]).flatMap(Self.word).flatMap(Double.init), seconds.isFinite, seconds > 0 {
      timeout = max(timeout, min(seconds, 86_400) + 10)
    }
    // `picked --wait` and `replies --wait` wait for the person (five minutes unless their own timeout says), as the tool does.
    if command.name == "picked" || command.name == "replies", arguments["timeout"] == nil, arguments["wait"] as? Bool == true || arguments["pick"] as? Bool == true {
      timeout = max(timeout, 310)
    }
    let request = DewRequest.fromTool(argv, cwd: backend.cwd, json: wantsJSON || command.image, timeout: timeout, client: DewRequest.agentToolClient)
    let heard = Heard(announce: announcer(meta: params["_meta"] as? JSON ?? [:], stateless: stateless))
    let response: DewResponse
    do {
      guard !token.isCancelled else { throw Failure("canceled") }
      response = try backend.run(request, timeout, token) { heard.add($0) }
    } catch let failure as Failure {
      return Self.toolError(heard.prefix + failure.message, code: failure.code, meaning: catalog.exitMeaning(failure.code))
    }
    guard response.exitCode == 0 else {
      let message = [response.stderr, response.stdout].first { !$0.isEmpty } ?? "failed"
      return Self.toolError(heard.prefix + message.trimmingCharacters(in: .whitespacesAndNewlines), code: response.exitCode,
                            meaning: catalog.exitMeaning(response.exitCode))
    }
    if command.image, let picture = picture(from: response.stdout) {
      let text = wantsJSON ? response.stdout : picture.caption
      return ["content": [picture.content, ["type": "text", "text": heard.prefix + text]], "isError": false]
    }
    var answer = response.stdout
    // `--max-chars` makes a `--json` answer `{content, more, nextOffset…}` (`DewCommands.windowed`): when it all fit, the
    // JSON itself, as without it; when it didn't, the wrapper, which says where to read on.
    if wantsJSON, argv.prefix(while: { $0 != "--" }).contains("--max-chars") || argv.prefix(while: { $0 != "--" }).contains("--offset"),
       let window = try? JSONSerialization.jsonObject(with: Data(answer.utf8)) as? JSON, window["more"] as? Bool == false,
       (window["offset"] as? NSNumber)?.intValue == 0, let content = window["content"] as? String {
      answer = content
    }
    // What the app says beside a good answer (a cut text answer's "use --offset N") is part of it.
    let note = response.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    let output = (heard.streamed + [answer] + (note.isEmpty ? [] : [note])).joined(separator: "\n")
    return ["content": [["type": "text", "text": heard.prefix + output]], "isError": false]
  }

  /// What Dew said during one call: its notices (shown to the client as they come, and at the top of the answer) and the
  /// lines it streamed (part of the answer).
  final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var notices: [String] = []
    private var streams: [String] = []
    private var heard = 0
    let announce: @Sendable (String, Int, Bool) -> Void

    init(announce: @escaping @Sendable (String, Int, Bool) -> Void) { self.announce = announce }

    /// A notice the same as the last (a wait that keeps saying it's waiting, `dew ask-human`) is said once in the answer,
    /// but still counts as progress, which keeps the call alive.
    func add(_ line: DewLine) {
      lock.lock()
      var repeated = false
      switch line {
      case .notice(let text):
        repeated = text == notices.last
        if !repeated { notices.append(text) }
        heard += 1
      case .stream(let text): streams.append(text)
      }
      let count = heard
      lock.unlock()
      if case .notice(let text) = line { announce(text, count, repeated) }
    }

    var prefix: String {
      lock.lock(); defer { lock.unlock() }
      return notices.map { "dew: \($0)\n" }.joined()
    }

    var streamed: [String] {
      lock.lock(); defer { lock.unlock() }
      return streams
    }
  }

  /// How a notice reaches the client while the call waits: as progress when the call asked for it (`progressToken`), else
  /// as a log message where the client takes those (the handshake's `logging`, or a stateless call's `logLevel`).
  func announcer(meta: JSON, stateless: Bool) -> @Sendable (String, Int, Bool) -> Void {
    let token = meta["progressToken"].flatMap { $0 is NSNull ? nil : Self.sendable($0) }
    lock.lock(); let set = logLevel; lock.unlock()
    let level = stateless ? meta["io.modelcontextprotocol/logLevel"] as? String : set ?? "notice"
    let logs = level.flatMap { Self.logLevels.firstIndex(of: $0) }.map { $0 <= Self.logLevels.firstIndex(of: "notice")! } ?? false
    let notify = self.notify
    return { text, count, repeated in
      var message: JSON
      if let token {
        message = ["jsonrpc": "2.0", "method": "notifications/progress", "params": ["progressToken": token.value, "progress": count, "message": text] as JSON]
      } else if logs, !repeated {
        message = ["jsonrpc": "2.0", "method": "notifications/message", "params": ["level": "notice", "logger": "dew", "data": text] as JSON]
      } else {
        return
      }
      if let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) { notify(data) }
    }
  }

  /// A progress token (a string or a number) carried into the call's closures.
  struct Token: @unchecked Sendable { var value: Any }
  static func sendable(_ value: Any) -> Token? { value is String || value is NSNumber ? Token(value: value) : nil }

  /// A failed command: the app's message and what its exit status means (the app's catalog says), as a result the model
  /// reads (not a protocol error).
  static func toolError(_ message: String, code: Int32, meaning: String?) -> JSON {
    let text = message + "\n(exit \(code)\(meaning.map { ": " + $0 } ?? ""))"
    return ["content": [["type": "text", "text": text]], "isError": true]
  }

  // MARK: Pictures

  struct Picture {
    var content: JSON
    var caption: String
  }

  /// The screenshot `--json` names, as image content no bigger than `imageMaxSide`; the caption says how its pixels map
  /// to the window's points (`dew ui click`) when it was made smaller.
  func picture(from output: String) -> Picture? {
    guard let info = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? JSON, let path = info["path"] as? String,
          let image = Self.scaledPNG(at: URL(fileURLWithPath: path), maxSide: Self.imageMaxSide) else { return nil }
    let width = (info["width"] as? NSNumber)?.intValue ?? image.width
    let height = (info["height"] as? NSNumber)?.intValue ?? image.height
    // What the command says of it first (`dew symbol draw`: its id and what it measured).
    var caption = (info["message"] as? String).map { $0 + "\n" } ?? ""
    caption += "\(path) (\(width)×\(height))"
    if image.width != width {
      caption += ", shown at \(image.width)×\(image.height)"
    }
    if (info["what"] as? String)?.hasPrefix("window") == true, let scale = (info["scale"] as? NSNumber)?.doubleValue, scale > 0 {
      let perPoint = Double(image.width) / (Double(width) / scale)
      caption += String(format: ". Window points for dew ui click: this picture's pixels ÷ %.3g", perPoint)
    }
    return Picture(content: ["type": "image", "data": image.data.base64EncodedString(), "mimeType": "image/png"], caption: caption)
  }

  /// A PNG at most `maxSide` pixels on its longest side (the file as it is when it already fits).
  public static func scaledPNG(at url: URL, maxSide: Int) -> (data: Data, width: Int, height: Int)? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
          let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return nil }
    if max(width, height) <= maxSide, let data = try? Data(contentsOf: url) { return (data, width, height) }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxSide,
                                    kCGImageSourceCreateThumbnailWithTransform: true]
    guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, thumbnail, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return (data as Data, thumbnail.width, thumbnail.height)
  }

  // MARK: Canceling

  private var running: [String: DewMCPCancellation] = [:]

  func cancellation(for id: Any) -> DewMCPCancellation {
    lock.lock(); defer { lock.unlock() }
    let token = DewMCPCancellation()
    running[Self.key(id)] = token
    return token
  }

  /// `notifications/cancelled`: the call's connection closes, so the app stops the command. True when it was running.
  @discardableResult
  public func cancel(requestID: Any) -> Bool {
    lock.lock()
    let token = running[Self.key(requestID)]
    lock.unlock()
    token?.cancel()
    return token != nil
  }

  /// The call has answered: it can't be canceled any more.
  public func finished(requestID: Any) -> Bool {
    lock.lock(); defer { lock.unlock() }
    return running.removeValue(forKey: Self.key(requestID))?.isCancelled ?? false
  }

  static func key(_ id: Any) -> String { "\(type(of: id)):\(id)" }
}

/// `dew mcp --config`: what to put in each MCP client's settings. Absolute paths: a client started from the Dock has
/// launchd's PATH, without /usr/local/bin or ~/.local/bin. Nothing here edits anyone's settings.
public enum DewMCPConfig {
  /// How long Codex lets a call take (its own default is 60 s): a `--wait` or `--timeout` can be longer.
  public static let codexToolTimeout = 600

  public static func text(tool: String, arguments: [String]) -> String {
    let entry: [String: Any] = ["mcpServers": ["dew": ["command": tool, "args": arguments]]]
    let json = (try? JSONSerialization.data(withJSONObject: entry, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
      .map { String(decoding: $0, as: UTF8.self) } ?? ""
    return """
      Claude Desktop (~/Library/Application Support/Claude/claude_desktop_config.json) and Cursor (~/.cursor/mcp.json):
      \(json)

      Claude Code:
        claude mcp add --scope user dew -- \(([tool] + arguments).map(shellQuoted).joined(separator: " "))

      Codex (~/.codex/config.toml):
        [mcp_servers.dew]
        command = \(tomlString(tool))
        args = [\(arguments.map(tomlString).joined(separator: ", "))]
        tool_timeout_sec = \(codexToolTimeout)
      """
  }

  /// A word for a POSIX shell: as it is when that's safe, else in single quotes.
  public static func shellQuoted(_ word: String) -> String {
    let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%_+=:,./-")
    if !word.isEmpty, word.unicodeScalars.allSatisfy(safe.contains) { return word }
    return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// A TOML basic string.
  public static func tomlString(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\n": out += "\\n"
      case "\t": out += "\\t"
      case "\r": out += "\\r"
      default:
        if scalar.value < 0x20 || scalar.value == 0x7F { out += String(format: "\\u%04X", scalar.value) } else { out.unicodeScalars.append(scalar) }
      }
    }
    return out + "\""
  }
}

/// Lets a call's connection be closed from another thread when the client cancels it.
public final class DewMCPCancellation: @unchecked Sendable {
  private let lock = NSLock()
  private var fd: Int32 = -1
  private var cancelled = false

  public init() {}

  public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

  /// The connection to close on cancel; false when already canceled (don't send).
  public func attach(_ fd: Int32) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard !cancelled else { return false }
    self.fd = fd
    return true
  }

  public func detach() {
    lock.lock(); fd = -1; lock.unlock()
  }

  public func cancel() {
    lock.lock(); defer { lock.unlock() }
    cancelled = true
    if fd >= 0 { shutdown(fd, SHUT_RDWR) }
  }
}
