import AppKit
import DewCore
import Observation

/// Errors on a watched project's local pages: opt-in per project from its card. A watched page's DevTools console (the
/// same `Runtime` domain `dew console` uses, shared through
/// `DevToolsDomains`) gives its uncaught exceptions and `console.error`s; only those from its dev server's own code count
/// (`LocalPageErrors.error`), and the server's source maps say where each is in the project. Counted on the project
/// button, listed on the card. Kept in memory for the page's current document only; nothing leaves the Mac.
@MainActor
@Observable
final class LocalPageErrorWatch {
  /// By page, the current document's errors, oldest first.
  private(set) var errors: [UUID: [LocalPageError]] = [:]

  @ObservationIgnored let list: LocalErrorWatchList
  @ObservationIgnored private var watches: [UUID: Watch] = [:]
  @ObservationIgnored private weak var runtime: TabRuntime?
  @ObservationIgnored private weak var library: BrowserLibrary?
  @ObservationIgnored private let maps = SourceMaps()
  @ObservationIgnored private var housekeeping: Task<Void, Never>?
  /// How often watches whose page closed or whose engine view went are let go.
  static let houseEvery: Duration = .seconds(20)

  private final class Watch {
    /// Weak: a closed or unloaded page's view goes with it (`DevToolsDomains.forget` then).
    weak var browser: (any BrowserHandle)?
    let key: ObjectIdentifier
    let origin: String
    let folder: URL
    let root: URL?
    var observation: AnyObject?
    var enabled = false
    init(browser: any BrowserHandle, origin: String, folder: URL, root: URL?) {
      self.browser = browser; key = ObjectIdentifier(browser); self.origin = origin; self.folder = folder; self.root = root
    }
  }

  init(defaults: UserDefaults, runtime: TabRuntime, library: BrowserLibrary) {
    list = LocalErrorWatchList(defaults: defaults)
    self.runtime = runtime
    self.library = library
  }

  func count(for tab: BrowserTab) -> Int { errors[tab.id]?.count ?? 0 }
  func isWatching(_ tab: BrowserTab) -> Bool { watches[tab.id] != nil }
  /// Watches held now, for tests (a closed page's goes at the next housekeeping).
  var watchCount: Int { watches.count }

  /// What's known of the page changed (loaded, looked at, the project's watch switched): watch it when its project is
  /// found and watched, else stop.
  func update(_ tab: BrowserTab, state: LocalProjectState?) {
    guard case .found(let found)? = state, list.watches(found.project.folder), let url = tab.url,
          let origin = LocalPageErrors.origin(of: url), let runtime, let browser = runtime.browser(for: tab) else {
      if state != .looking { stop(tab.id) }
      return
    }
    if let watch = watches[tab.id], watch.browser === browser, watch.origin == origin, watch.folder == found.project.folder { return }
    stop(tab.id)
    let watch = Watch(browser: browser, origin: origin, folder: found.project.folder, root: found.project.root)
    watches[tab.id] = watch
    let id = tab.id
    watch.observation = browser.observeDevToolsEvents { [weak self] method, params in self?.receive(id, method, params) }
    guard watch.observation != nil else { watches[id] = nil; return }
    keepHouse()
    Task {
      do {
        try await DevToolsDomains.enable("Runtime", on: browser)
        guard watches[id] === watch else { DevToolsDomains.release("Runtime", on: browser); return }
        watch.enabled = true
      } catch {
        if watches[id] === watch { watches[id] = nil }
      }
    }
  }

  /// Watching the project's pages, from its card.
  func setWatched(_ folder: URL, _ on: Bool, tabs: [BrowserTab], state: (BrowserTab) -> LocalProjectState?) {
    list.set(folder, watched: on)
    for tab in tabs { update(tab, state: state(tab)) }
    if !on { for tab in tabs where watches[tab.id] == nil { errors[tab.id] = nil } }
  }

  func clear(_ tab: BrowserTab) { errors[tab.id] = nil }

  func stop(_ id: UUID) {
    guard let watch = watches.removeValue(forKey: id) else {
      if errors[id] != nil { errors[id] = nil }
      return
    }
    watch.observation = nil
    if watch.enabled {
      if let browser = watch.browser { DevToolsDomains.release("Runtime", on: browser) } else { DevToolsDomains.forget(watch.key) }
    }
    if errors[id] != nil { errors[id] = nil }
  }

  /// The switch went off: every watch ends and the watched projects are forgotten.
  func turnOff() {
    for id in Array(watches.keys) { stop(id) }
    errors = [:]
    list.clear()
  }

  /// While anything is watched: a watch whose page closed, or whose engine view went (unloaded to save memory), is let
  /// go, with its errors. `PageLogs` does the same for `dew console`.
  private func keepHouse() {
    guard housekeeping == nil else { return }
    housekeeping = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.houseEvery)
        guard let self else { return }
        self.sweep()
        if self.watches.isEmpty { self.housekeeping = nil; return }
      }
    }
  }

  /// Lets go of watches whose page or engine view is gone (also run by tests).
  func sweep() {
    for (id, watch) in watches where watch.browser == nil || library?.tab(withID: id) == nil { stop(id) }
    for id in errors.keys where watches[id] == nil { errors[id] = nil }
  }

  private func receive(_ id: UUID, _ method: String, _ params: [String: Any]) {
    switch method {
    case "Runtime.exceptionThrown":
      break
    case "Runtime.consoleAPICalled":
      // Only errors and failed asserts are read; a page's other messages go no further than this.
      guard let type = params["type"] as? String, type == "error" || type == "assert" else { return }
    case "Runtime.executionContextsCleared":
      // A new document: its own errors from here.
      if errors[id] != nil { errors[id] = nil }
      return
    default:
      return
    }
    guard let watch = watches[id], let entry = DewConsoleEvents.entry(method: method, params: params)?.redacted(),
          var error = LocalPageErrors.error(from: entry, origin: watch.origin) else { return }
    if let script = error.script {
      error.file = LocalPageErrors.servedFile(script, folder: watch.folder, root: watch.root,
                                              exists: { FileManager.default.fileExists(atPath: $0.path) })
      error.fileLine = error.file == nil ? nil : error.line
      error.fileColumn = error.file == nil ? nil : error.column
    }
    var list = errors[id] ?? []
    guard LocalPageErrors.add(error, to: &list) else { errors[id] = list; return }
    errors[id] = list
    resolve(error, page: id, watch: watch)
  }

  /// Where the error is in the project, from the dev server's source map (fetched off the main thread).
  private func resolve(_ error: LocalPageError, page id: UUID, watch: Watch) {
    guard let script = error.script, let line = error.line, let column = error.column else { return }
    let (folder, root, maps) = (watch.folder, watch.root, maps)
    Task {
      guard let place = await maps.place(script: script, line: line, column: column, folder: folder, root: root) else { return }
      guard var list = errors[id], let i = list.firstIndex(where: { $0.id == error.id }) else { return }
      list[i].file = place.file
      list[i].fileLine = place.line
      list[i].fileColumn = place.column
      errors[id] = list
    }
  }
}

/// Source maps fetched from local dev servers, by script address (with its query: Vite's `?t=` changes with each edit),
/// within a byte budget (the oldest go first). Only addresses on this Mac are fetched, redirects to anywhere else are
/// refused, each download stops at `maxBytes` and `deadline`, and a failure isn't kept (a map asked for while the server
/// compiles is fetched again next time).
actor SourceMaps {
  struct Resolved: Sendable { var file: URL; var line: Int; var column: Int }
  private var maps: [String: (map: SourceMap, mapURL: URL)] = [:]
  private var order: [String] = []
  private var bytes = 0
  static let budget = 48 * 1024 * 1024
  static let maxBytes = 20 * 1024 * 1024
  static let deadline: Duration = .seconds(5)

  /// Fetches on their way, by script address: a second error in the same script waits for the first's fetch rather
  /// than download (and count) the map again.
  private var inFlight: [String: Task<(map: SourceMap, mapURL: URL)?, Never>] = [:]

  func place(script: URL, line: Int, column: Int, folder: URL, root: URL?) async -> Resolved? {
    guard LocalAddress(script) != nil else { return nil }
    let key = script.absoluteString
    var entry = maps[key]
    if entry == nil {
      let fetching = inFlight[key]
      let task = fetching ?? Task { await Self.fetch(script) }
      if fetching == nil { inFlight[key] = task }
      let fetched = await task.value
      if fetching == nil {
        inFlight[key] = nil
        if let fetched, maps[key] == nil {
          maps[key] = fetched
          order.append(key)
          bytes += fetched.map.byteCount
          while bytes > Self.budget, order.count > 1, let oldest = order.first {
            order.removeFirst()
            bytes -= maps.removeValue(forKey: oldest)?.map.byteCount ?? 0
          }
        }
      }
      entry = fetched
    }
    guard let entry, let place = entry.map.place(line: line, column: column),
          let file = SourceMap.file(for: place.source, sourceRoot: entry.map.sourceRoot, mapURL: entry.mapURL, folder: folder, root: root)
    else { return nil }
    return Resolved(file: file, line: place.line, column: place.column)
  }

  /// An address Dew may fetch from: on this Mac, and a name (`shop.test`, `app.localhost`) only when it resolves to
  /// this Mac (as finding a local page's project requires before crediting what listens here).
  static func isHere(_ url: URL) async -> Bool {
    guard let address = LocalAddress(url) else { return false }
    if address.isLoopback { return true }
    let host = address.host
    return await Task.detached(priority: .utility) { LocalAddress.resolvesToLoopback(host) }.value
  }

  static func fetch(_ script: URL) async -> (map: SourceMap, mapURL: URL)? {
    guard await isHere(script), let body = await data(script), let written = SourceMap.mappingURL(in: String(decoding: body, as: UTF8.self)) else { return nil }
    if let inline = SourceMap.inline(written) { return SourceMap(json: inline).map { ($0, script) } }
    guard let mapURL = URL(string: written, relativeTo: script)?.absoluteURL, await isHere(mapURL),
          let mapData = await data(mapURL), let map = SourceMap(json: mapData) else { return nil }
    return (map, mapURL)
  }

  /// A local address's body: streamed, given up past `maxBytes` or `deadline` (the whole download, not just a quiet
  /// spell), and only from this Mac (`LocalOnly` refuses a redirect anywhere else).
  static func data(_ url: URL) async -> Data? {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
    request.setValue("Dew (source map)", forHTTPHeaderField: "User-Agent")
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let download = Task { () -> Data? in
      guard let (stream, response) = try? await session.bytes(for: request, delegate: LocalOnly()),
            (response as? HTTPURLResponse)?.statusCode == 200,
            response.expectedContentLength <= Int64(maxBytes) else { return nil }
      var data = Data()
      do {
        for try await byte in stream {
          data.append(byte)
          if data.count > maxBytes { return nil }
        }
      } catch { return nil }
      return data
    }
    let timer = Task {
      try? await Task.sleep(for: deadline)
      download.cancel()
    }
    defer { timer.cancel() }
    return await download.value
  }

  /// Follows a redirect only to another address on this Mac (a name only when it resolves here).
  final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
      guard let url = request.url, await SourceMaps.isHere(url) else { return nil }
      return request
    }
  }
}
