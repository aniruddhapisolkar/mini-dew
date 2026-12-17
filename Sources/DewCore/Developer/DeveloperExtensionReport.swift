import Foundation

/// Developer mode's extension diagnostics, read only to keep it simple, from Chromium's own
/// extension pages' API in the engine's hidden chrome://extensions page (`ExtensionsController.evaluateInManagementPage`):
/// each extension's state, its service worker (running or not), the errors Chromium keeps for it (errors first; it keeps
/// them only where its error collection is on, which this doesn't change), the pages it can see, and DevTools for its
/// worker. Nothing in Chrome's settings is changed and nothing listens.
public enum DeveloperExtensionReport {
  public struct Extension: Identifiable, Equatable, Sendable {
    public struct Worker: Equatable, Sendable {
      public var running: Bool
      public var renderProcessID: Int
      public var renderViewID: Int
      public var incognito: Bool
    }
    public struct Problem: Equatable, Sendable {
      public var isError: Bool
      public var message: String
      public var source: String
      public var occurrences: Int
      public var fromWorker: Bool
      public var stack: [String]
    }
    public var id: String
    public var name: String
    public var version: String
    /// Chromium's state: ENABLED, DISABLED, TERMINATED, BLOCKLISTED.
    public var state: String
    public var location: String
    /// Its MV3 worker (nil for one without a worker, an MV2 extension's background page counts as running).
    public var worker: Worker?
    public var hasWorker: Bool
    public var problems: [Problem]
    /// Errors Chromium kept from private pages: counted, never shown.
    public var privateErrors: Int
    public var hasAllHosts: Bool
    public var hosts: [String]
    public var incognito: Bool
    public var errorCollection: Bool

    public init(id: String, name: String, version: String, state: String, location: String, worker: Worker?, hasWorker: Bool,
                problems: [Problem], privateErrors: Int = 0, hasAllHosts: Bool, hosts: [String], incognito: Bool, errorCollection: Bool) {
      self.id = id; self.name = name; self.version = version; self.state = state; self.location = location; self.worker = worker
      self.hasWorker = hasWorker; self.problems = problems; self.privateErrors = privateErrors; self.hasAllHosts = hasAllHosts; self.hosts = hosts
      self.incognito = incognito; self.errorCollection = errorCollection
    }
  }

  public struct Report: Equatable, Sendable {
    public var extensions: [Extension]
  }

  // MARK: Script (run in chrome://extensions)

  /// Each extension as `Report` parses it.
  public static let reportScript = #"""
  (async () => {
    const items = await chrome.developerPrivate.getExtensionsInfo({ includeDisabled: true, includeTerminated: true });
    return {
      extensions: items.map(i => {
        const views = (i.views || []);
        const worker = views.find(v => v.type === 'EXTENSION_SERVICE_WORKER_BACKGROUND');
        const background = views.find(v => v.type === 'EXTENSION_BACKGROUND_PAGE');
        const hp = i.permissions && i.permissions.runtimeHostPermissions;
        return {
          id: i.id, name: i.name, version: i.version, state: i.state, location: i.location,
          hasWorker: !!(i.manifestVersion >= 3 || worker),
          worker: worker ? { running: true, renderProcessId: worker.renderProcessId, renderViewId: worker.renderViewId, incognito: !!worker.incognito }
                 : (background ? { running: true, renderProcessId: background.renderProcessId, renderViewId: background.renderViewId, incognito: !!background.incognito } : null),
          // Errors from private pages (Chromium's `fromIncognito`) are only counted: nothing of private browsing is shown.
          privateErrors: (i.runtimeErrors || []).filter(e => e.fromIncognito).length,
          problems: [].concat(
            (i.runtimeErrors || []).filter(e => !e.fromIncognito).map(e => ({ isError: e.severity === 'ERROR', message: e.message, source: e.source || '', occurrences: e.occurrences || 1,
                                               fromWorker: !!e.isServiceWorker, stack: (e.stackTrace || []).slice(0, 3).map(f => `${f.url}:${f.lineNumber}:${f.columnNumber} ${f.functionName || ''}`.trim()) })),
            (i.manifestErrors || []).map(e => ({ isError: true, message: e.message, source: e.source || 'manifest', occurrences: 1, fromWorker: false, stack: [] }))),
          hasAllHosts: !!(hp && hp.hasAllHosts && hp.hostAccess !== 'ON_CLICK'),
          hosts: hp ? (hp.hosts || []).filter(h => h.granted).map(h => h.host) : [],
          incognito: !!(i.incognitoAccess && i.incognitoAccess.isActive),
          errorCollection: !!(i.errorCollection && i.errorCollection.isActive),
        };
      }),
    };
  })()
  """#

  /// Opens DevTools for the extension's worker: the running one, else Chrome starts it first (an inactive worker).
  public static func openDevToolsScript(_ e: Extension) -> String {
    let process = e.worker?.renderProcessID ?? -1, view = e.worker?.renderViewID ?? -1
    let id = (try? JSONSerialization.data(withJSONObject: [e.id])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
    return """
    (async () => { await chrome.developerPrivate.openDevTools({ extensionId: \(id)[0], renderProcessId: \(process), renderViewId: \(view), \
    isServiceWorker: \(e.hasWorker), incognito: \(e.worker?.incognito ?? false) }); return true; })()
    """
  }

  // MARK: Parsing

  public static func parse(_ json: String) -> Report? {
    guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
          let list = object["extensions"] as? [[String: Any]] else { return nil }
    func int(_ v: Any?) -> Int? { (v as? Int) ?? (v as? Double).map(Int.init) }
    let extensions = list.map { d -> Extension in
      let w = d["worker"] as? [String: Any]
      let problems = (d["problems"] as? [[String: Any]] ?? []).map { p in
        Extension.Problem(isError: p["isError"] as? Bool ?? false, message: p["message"] as? String ?? "", source: p["source"] as? String ?? "",
                          occurrences: int(p["occurrences"]) ?? 1, fromWorker: p["fromWorker"] as? Bool ?? false, stack: p["stack"] as? [String] ?? [])
      }
      return Extension(id: d["id"] as? String ?? "", name: d["name"] as? String ?? "", version: d["version"] as? String ?? "",
                       state: d["state"] as? String ?? "", location: d["location"] as? String ?? "",
                       worker: w.map { Extension.Worker(running: $0["running"] as? Bool ?? false, renderProcessID: int($0["renderProcessId"]) ?? -1,
                                                       renderViewID: int($0["renderViewId"]) ?? -1, incognito: $0["incognito"] as? Bool ?? false) },
                       hasWorker: d["hasWorker"] as? Bool ?? false,
                       // Errors first, then warnings and logs; most frequent first within each.
                       problems: problems.sorted { ($0.isError ? 0 : 1, -$0.occurrences) < ($1.isError ? 0 : 1, -$1.occurrences) },
                       privateErrors: int(d["privateErrors"]) ?? 0,
                       hasAllHosts: d["hasAllHosts"] as? Bool ?? false, hosts: d["hosts"] as? [String] ?? [],
                       incognito: d["incognito"] as? Bool ?? false, errorCollection: d["errorCollection"] as? Bool ?? false)
    }
    return Report(extensions: extensions.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending })
  }

  // MARK: Pages it can see

  // Chromium's extension pages don't list the tabs an extension sees: they're worked out here from Chromium's own answer
  // for it (its granted hosts, all sites or not, allowed in incognito or not) and Dew's pages.

  /// A page of Dew's as an extension sees it.
  public struct Page: Equatable, Sendable {
    /// The extension API's tab id (the engine's browser id), nil before the engine made the page.
    public var tabID: Int?
    public var host: String
    public var isPrivate: Bool
    public init(tabID: Int?, host: String, isPrivate: Bool) { self.tabID = tabID; self.host = host; self.isPrivate = isPrivate }
  }

  /// `page` is a tab `e` can name, and whether it can read its address: a private page only when it's allowed in
  /// incognito; its address with access to all sites or to the page's site.
  public static func sees(_ page: Page, _ e: Extension) -> (tab: Bool, address: Bool) {
    guard page.tabID != nil, !page.isPrivate || e.incognito else { return (false, false) }
    let host = page.host.lowercased()
    let address = e.hasAllHosts || e.hosts.contains { pattern in
      // Chrome's host patterns: "*://*.example.com/*", "https://example.com/*", "<all_urls>".
      if pattern == "<all_urls>" { return true }
      let afterScheme = pattern.components(separatedBy: "://").last ?? pattern
      let hostPart = (afterScheme.components(separatedBy: "/").first ?? "").lowercased()
      if hostPart == "*" { return true }
      if hostPart.hasPrefix("*.") { let base = String(hostPart.dropFirst(2)); return host == base || host.hasSuffix("." + base) }
      return host == hostPart
    }
    return (true, address)
  }
}
