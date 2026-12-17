import Foundation

/// The page's console errors and warnings for developer mode's page report, read once when the report is made and never
/// recorded. A DevTools session of its own opens on the page (`BrowserHandle.openDevToolsSession`) and turns on the
/// Runtime and Log domains: turning one on sends what the page's renderer already kept (Chromium keeps a page's console
/// messages and uncaught errors for DevTools, open or not, and drops them with the document). The session closes as soon
/// as both have answered, which turns them off again. Nothing listens before or after: developer mode being on costs
/// nothing until a report is copied.
public enum DeveloperConsole {
  public struct Message: Equatable, Sendable {
    public var date: Date
    public var isError: Bool
    public var message: String
    /// The script's address ("" when the console gave none).
    public var source: String
    public var line: Int
    public init(date: Date, isError: Bool, message: String, source: String, line: Int) {
      self.date = date; self.isError = isError; self.message = message; self.source = source; self.line = line
    }
  }

  /// At most this many messages are kept from one read (the renderer keeps up to a thousand).
  static let limit = 200

  /// The page's console errors and warnings, oldest first; nil when the page has no DevTools session (a WebKit page) or
  /// didn't answer within `timeout`.
  @MainActor public static func read(_ handle: any BrowserHandle, timeout: TimeInterval = 3) async -> [Message]? {
    let read = Read()
    let session: (any PageDevToolsSession)?
    do {
      session = try await DeveloperMode.$bypassesNoDewGate.withValue(true) {
        try await handle.openDevToolsSession(receive: { [weak read] data in read?.receive(data) })
      }
    } catch {
      session = nil
    }
    guard let session else { return nil }
    defer { session.close() }
    for (id, method) in [(1, "Runtime.enable"), (2, "Log.enable")] {
      guard let data = try? JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": [:], "sessionId": session.sessionID])
      else { return nil }
      session.send(data)
    }
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      read.done = done
      if read.answered.isSuperset(of: [1, 2]) { read.finish() }
      Task { @MainActor [weak read] in
        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        read?.finish()
      }
    }
    guard read.answered.isSuperset(of: [1, 2]) else { return nil }
    return deduplicated(read.messages)
  }

  /// One protocol message as a console error or warning: `Runtime.consoleAPICalled` (error, warning, assert),
  /// `Runtime.exceptionThrown` (an uncaught error), `Log.entryAdded` (the engine's own: failed loads, blocked requests,
  /// interventions). Nil for anything else.
  public static func message(from object: [String: Any]) -> Message? {
    guard let method = object["method"] as? String, let params = object["params"] as? [String: Any] else { return nil }
    func date(_ ms: Any?) -> Date { (ms as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date() }
    func top(_ stack: Any?) -> (String, Int)? {
      guard let frame = ((stack as? [String: Any])?["callFrames"] as? [[String: Any]])?.first else { return nil }
      return (frame["url"] as? String ?? "", ((frame["lineNumber"] as? Int) ?? 0) + 1)
    }
    switch method {
    case "Runtime.consoleAPICalled":
      let type = params["type"] as? String ?? ""
      guard ["error", "warning", "assert"].contains(type) else { return nil }
      let text = (params["args"] as? [[String: Any]] ?? []).map(describe).joined(separator: " ")
      let (source, line) = top(params["stackTrace"]) ?? ("", 0)
      return Message(date: date(params["timestamp"]), isError: type != "warning",
                     message: type == "assert" ? "Assertion failed: \(text)" : text, source: source, line: line)
    case "Runtime.exceptionThrown":
      guard let details = params["exceptionDetails"] as? [String: Any] else { return nil }
      let text = ((details["exception"] as? [String: Any])?["description"] as? String) ?? details["text"] as? String ?? ""
      let (source, line) = top(details["stackTrace"]) ?? (details["url"] as? String ?? "", ((details["lineNumber"] as? Int) ?? 0) + 1)
      return Message(date: date(params["timestamp"]), isError: true, message: text, source: source, line: line)
    case "Log.entryAdded":
      guard let entry = params["entry"] as? [String: Any], let level = entry["level"] as? String, level == "error" || level == "warning"
      else { return nil }
      return Message(date: date(entry["timestamp"]), isError: level == "error", message: entry["text"] as? String ?? "",
                     source: entry["url"] as? String ?? "", line: ((entry["lineNumber"] as? Int) ?? -1) + 1)
    default:
      return nil
    }
  }

  /// A console argument as DevTools prints it: a string's own text, a number's or boolean's value, else its description.
  static func describe(_ arg: [String: Any]) -> String {
    if let s = arg["value"] as? String { return s }
    if let v = arg["value"], !(v is NSNull) { return "\(v)" }
    if let u = arg["unserializableValue"] as? String { return u }
    if let d = arg["description"] as? String { return d }
    return arg["type"] as? String ?? ""
  }

  /// The same message twice (the Runtime and the Log domains can both have it): kept once, oldest first, those of the
  /// same time in the order they came.
  static func deduplicated(_ messages: [Message]) -> [Message] {
    var seen = Set<String>()
    let sorted = messages.enumerated().sorted { ($0.element.date, $0.offset) < ($1.element.date, $1.offset) }.map(\.element)
    let unique = sorted.filter { seen.insert("\($0.isError)|\($0.message)|\($0.source)|\($0.line)|\(Int($0.date.timeIntervalSince1970))").inserted }
    return Array(unique.suffix(limit))
  }

  @MainActor private final class Read {
    var messages: [Message] = []
    var answered: Set<Int> = []
    var done: CheckedContinuation<Void, Never>?

    func receive(_ data: Data) {
      guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
      if let id = object["id"] as? Int {
        answered.insert(id)
        if answered.isSuperset(of: [1, 2]) { finish() }
        return
      }
      // Bounded by what the renderer keeps; the newest `limit` are kept at the end.
      if let m = DeveloperConsole.message(from: object) { messages.append(m) }
    }

    func finish() {
      done?.resume()
      done = nil
    }
  }
}
