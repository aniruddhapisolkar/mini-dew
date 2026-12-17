import Foundation
import Observation

/// An error a watched local page threw or logged: uncaught exceptions and
/// `console.error`, from the page's own code (its dev server's address), with where it is in the project once the
/// dev server's source map says.
public struct LocalPageError: Equatable, Sendable, Identifiable {
  public var id: UUID
  public var time: Date
  /// "TypeError: Cannot read properties of undefined (reading 'total')", addresses' secrets out.
  public var message: String
  public var exception: Bool
  /// The page's own frames, top first, as the page reported them (`App (http://localhost:5173/src/App.tsx:42:7)`).
  public var stack: [String]
  /// The top frame's script and place (1-based), on the dev server.
  public var script: URL?
  public var line: Int?
  public var column: Int?
  /// Where that is in the project, once resolved (`src/Cart.tsx:42:7`).
  public var file: URL?
  public var fileLine: Int?
  public var fileColumn: Int?
  /// The same error again (a render loop logs it each frame): shown once, counted.
  public var repeats: Int

  public init(id: UUID = UUID(), time: Date, message: String, exception: Bool, stack: [String], script: URL?, line: Int?, column: Int?,
              file: URL? = nil, fileLine: Int? = nil, fileColumn: Int? = nil, repeats: Int = 1) {
    self.id = id; self.time = time; self.message = message; self.exception = exception; self.stack = stack; self.script = script
    self.line = line; self.column = column; self.file = file; self.fileLine = fileLine; self.fileColumn = fileColumn; self.repeats = repeats
  }

  /// Two reports of the same error.
  public func isSame(as other: LocalPageError) -> Bool {
    message == other.message && script == other.script && line == other.line && column == other.column
  }
}

public enum LocalPageErrors {
  /// The error message's length in what an agent is handed.
  public static let handoffMessage = 2_000

  /// A page keeps this many distinct errors; the oldest go.
  public static let limit = 50

  // One stack frame: `fn (url:line:col)` or `url:line:col`, as `DewConsoleEvents` writes frames.
  private static let frame = try! NSRegularExpression(pattern: #"(https?://[^\s()]+?):(\d+):(\d+)\)?\s*$"#)

  /// The page's own error from a console entry: an exception or `console.error` whose top frame (or address) is on the
  /// page's dev server (`origin`). Errors from extensions, other sites' scripts and the browser's own messages ("Failed
  /// to load resource") don't count.
  public static func error(from entry: DewConsoleEntry, origin: String) -> LocalPageError? {
    guard entry.level == .error, ["exception", "error", "assert"].contains(entry.kind) else { return nil }
    let served = entry.stack.filter { frame in place(frame).map { Self.origin(of: $0.0) == origin } ?? false }
    // The project's own code first: a dependency's frames (React logging what a component did) only count as the
    // server's, the component's own frame below them says where.
    let own = served.filter { frame in place(frame).map { isProjectCode($0.0) } ?? false }
    var script: URL?, line: Int?, column: Int?
    if let top = own.first, let (u, l, c) = place(top) { (script, line, column) = (u, l, c) }
    else if entry.stack.isEmpty, let url = entry.url, let u = URL(string: url), Self.origin(of: u) == origin {
      (script, line, column) = (u, entry.line, entry.column)
    }
    guard script != nil || !served.isEmpty else { return nil }
    let message = entry.text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? entry.text
    return LocalPageError(time: entry.time, message: message, exception: entry.kind == "exception", stack: own.isEmpty ? served : own,
                          script: script, line: line, column: column)
  }

  /// An address of the project's own code on its dev server, not a dependency's (`node_modules`, Vite's prebundled
  /// `/node_modules/.vite/deps`, `/@vite/client`, `/@react-refresh`, Next's `_next/static/chunks/node_modules…`).
  public static func isProjectCode(_ url: URL) -> Bool {
    let path = url.path
    // Vite's `/@fs/<absolute path>` is a file outside its root: a linked workspace package is the project's.
    if path.hasPrefix("/@fs/") { return !path.contains("/node_modules/") }
    return !path.contains("/node_modules/") && !path.hasPrefix("/@") && !path.contains("/.vite/") && !path.contains("node_modules_")
  }

  /// `http://localhost:5173`: an address's origin (scheme, host, port), as a page's own scripts share it.
  public static func origin(of url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
    let shownHost = host.contains(":") ? "[\(host)]" : host
    return "\(scheme)://\(shownHost)" + (url.port.map { ":\($0)" } ?? "")
  }

  /// A frame's address, line and column.
  public static func place(_ frame: String) -> (URL, Int, Int)? {
    let ns = frame as NSString
    guard let match = Self.frame.firstMatch(in: frame, range: NSRange(location: 0, length: ns.length)),
          let url = URL(string: ns.substring(with: match.range(at: 1))),
          let line = Int(ns.substring(with: match.range(at: 2))), let column = Int(ns.substring(with: match.range(at: 3))) else { return nil }
    return (url, line, column)
  }

  /// `error` added to a page's list: the same error again counts on the one shown; the newest last, `limit` at most.
  public static func add(_ error: LocalPageError, to list: inout [LocalPageError]) -> Bool {
    if let i = list.lastIndex(where: { $0.isSame(as: error) }) {
      list[i].repeats += 1
      list[i].time = error.time
      return false
    }
    list.append(error)
    if list.count > limit { list.removeFirst(list.count - limit) }
    return true
  }

  /// A script address's place in the project with no source map: the address's path in the server's folder (Vite serves
  /// `/src/App.tsx` as is), when that file exists. Its line is the served code's, so only a source map's is exact.
  public static func servedFile(_ script: URL, folder: URL, root: URL?, exists: (URL) -> Bool) -> URL? {
    let full = script.path.removingPercentEncoding ?? script.path
    let base = (root ?? folder).standardizedFileURL.path
    if full.hasPrefix("/@fs/") {
      let file = URL(fileURLWithPath: String(full.dropFirst(4))).standardizedFileURL
      guard file.path.hasPrefix(base + "/"), !file.path.contains("/node_modules/"), exists(file) else { return nil }
      return file
    }
    let path = full.drop { $0 == "/" }
    guard !path.isEmpty, !path.hasPrefix("@"), !path.hasPrefix("node_modules/") else { return nil }
    let file = folder.appendingPathComponent(String(path)).standardizedFileURL
    guard file.path.hasPrefix(base + "/"), exists(file) else { return nil }
    return file
  }

  /// What an agent gets to fix it (the seam for "Fix with <agent>"; today the card copies it): the error, where it is in
  /// the project, the page's own frames and the page's address, addresses' secrets out. The error's message is the
  /// page's: `console.error("…", response)` carries the object's preview, so it's cut at `handoffMessage` characters.
  /// Dew adds nothing else of the page (no text, no HTML). Before an agent gets it without the person's Copy (slice
  /// 3b), token-shaped values in it are to be redacted too, and the cut made much shorter.
  public static func handoff(_ error: LocalPageError, page: URL?, project: LocalProject) -> String {
    var out = "The \(project.name) page at \(page.map { DewRedaction.url($0.absoluteString) } ?? "a local address") "
    out += error.exception ? "threw an uncaught error" : "logged an error"
    if error.repeats > 1 { out += " (\(error.repeats) times)" }
    let message = DewRedaction.urls(in: error.message)
    out += ":\n\n    \(message.count > handoffMessage ? String(message.prefix(handoffMessage)) + "…" : message)\n"
    if let file = error.file {
      let shown = relative(file, to: project.root ?? project.folder)
      out += "\nIt points at \(shown)" + (error.fileLine.map { ":\($0)" } ?? "") + (error.fileColumn.map { ":\($0)" } ?? "") + ".\n"
    }
    if !error.stack.isEmpty {
      out += "\nStack (the page's own frames):\n" + error.stack.prefix(10).map { "    " + DewRedaction.urls(in: $0) }.joined(separator: "\n") + "\n"
    }
    out += "\nThe project is in \(project.folder.path)"
    if let branch = project.branch { out += " (branch \(branch))" }
    out += ". Find the cause and fix it."
    return out
  }

  public static func relative(_ file: URL, to base: URL) -> String {
    let path = file.standardizedFileURL.path
    let prefix = base.standardizedFileURL.path + "/"
    return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
  }
}

/// The projects whose pages are watched for errors: opt-in per project folder, on this Mac, 60 at most,
/// forgotten when the switch goes off.
@MainActor
@Observable
public final class LocalErrorWatchList {
  public static let limit = 60
  static let key = "localProjects.watchedFolders"
  @ObservationIgnored private let defaults: UserDefaults
  public private(set) var folders: [String]

  public init(defaults: UserDefaults) {
    self.defaults = defaults
    folders = defaults.stringArray(forKey: Self.key) ?? []
  }

  public func watches(_ folder: URL) -> Bool { folders.contains(folder.standardizedFileURL.path) }

  public func set(_ folder: URL, watched: Bool) {
    let path = folder.standardizedFileURL.path
    folders.removeAll { $0 == path }
    if watched { folders.append(path) }
    if folders.count > Self.limit { folders.removeFirst(folders.count - Self.limit) }
    if folders.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(folders, forKey: Self.key) }
  }

  public func clear() {
    folders = []
    defaults.removeObject(forKey: Self.key)
  }
}
