import Foundation

/// What a `dew cdp` client may send. The client sees one workspace's pages; each page's
/// session reaches the whole browser through some domains (`Target`, `Browser`, the profile's cookies and storage), so
/// those are refused or kept to the page's own site, and everything else a page does is forwarded as it is.
public enum ScopedCDPPolicy {
  public enum Verdict: Equatable, Sendable {
    case forward
    /// The router answers it: `Page.close` (Dew closes the page), `Page.bringToFront` (the page the workspace shows,
    /// never Dew's window over the person's).
    case handle
    case refuse(String)
  }

  /// Domains that act on the page whose session it is, and nothing else: forwarded (with the exceptions below).
  static let pageDomains: Set<String> = [
    "Accessibility", "Animation", "Audits", "CSS", "Console", "DOM", "DOMDebugger", "DOMSnapshot", "Debugger",
    "DeviceOrientation", "Emulation", "EventBreakpoints", "Fetch", "HeapProfiler", "IO", "Input", "Inspector",
    "LayerTree", "Log", "Media", "Network", "Overlay", "Page", "Performance", "PerformanceTimeline", "Preload",
    "Profiler", "Runtime", "Schema", "Security", "WebAudio",
  ]

  /// Whether a page-session command waits while the person has the page (as `dew` commands do): everything but reads and
  /// the plumbing a page needs to go on (`goesWhilePaused`). A script can change the page as much as a click (`el.click()`,
  /// `form.submit()`), so `Runtime.evaluate` waits, as `dew js` does.
  public static func heldWhilePaused(_ method: String, params: [String: Any] = [:]) -> Bool { !goesWhilePaused(method, params: params) }

  /// The client's input and navigation: they start the watch for the person's own use, as `dew` input does (a script
  /// doesn't, as `dew js` doesn't: clients evaluate all the time just to read).
  public static func isInputOrNavigation(_ method: String) -> Bool {
    method.hasPrefix("Input.") || ["Page.navigate", "Page.reload", "Page.navigateToHistoryEntry"].contains(method)
  }

  /// Reads, and what the page itself waits on: a frame or worker started paused (`Runtime.runIfWaitingForDebugger`)
  /// would stay blank, a request the client intercepts would stall the person's page unless it's let through as it is
  /// (`Fetch.continueRequest` with nothing changed), and a breakpoint would freeze it (`Debugger.resume`, `step*`).
  /// Answering a request with something else (`fulfillRequest`, `failRequest`, overrides) changes the page: held.
  static func goesWhilePaused(_ method: String, params: [String: Any] = [:]) -> Bool {
    if method.hasSuffix(".enable") || method.hasSuffix(".disable") { return true }
    let parts = method.split(separator: ".", maxSplits: 1)
    guard parts.count == 2 else { return false }
    let (domain, name) = (String(parts[0]), String(parts[1]))
    switch domain {
    case "Accessibility", "DOMSnapshot", "Log", "Console": return true
    case "Fetch":
      if name == "continueWithAuth" { return true }
      guard name == "continueRequest" || name == "continueResponse" else { return false }
      return params.keys.allSatisfy { ["requestId", "interceptResponse"].contains($0) }
    case "Debugger": return name == "resume" || name.hasPrefix("step")
    case "DOM": return name.hasPrefix("get") || ["describeNode", "querySelector", "querySelectorAll", "resolveNode", "requestNode",
                                                 "pushNodesByBackendIdsToFrontend", "pushNodeByPathToFrontend", "performSearch",
                                                 "getSearchResults", "discardSearchResults"].contains(name)
    case "CSS", "Network": return name.hasPrefix("get")
    case "Target": return ["setAutoAttach", "getTargetInfo", "detachFromTarget"].contains(name)
    default: return readsAndPlumbing.contains(method)
    }
  }

  static let readsAndPlumbing: Set<String> = [
    "Page.captureScreenshot", "Page.getFrameTree", "Page.getLayoutMetrics", "Page.getNavigationHistory", "Page.getResourceTree",
    "Page.getResourceContent", "Page.createIsolatedWorld", "Page.setLifecycleEventsEnabled", "Page.removeScriptToEvaluateOnNewDocument", "Runtime.getProperties", "Runtime.runIfWaitingForDebugger", "Runtime.addBinding",
    "Runtime.releaseObject", "Runtime.releaseObjectGroup", "Storage.getStorageKeyForFrame", "Emulation.setFocusEmulationEnabled",
    "Browser.getVersion",
  ]

  /// The refusal's words: "not available through Dew's workspace endpoint: <why>".
  public static func refusal(_ why: String) -> String { "not available through Dew's workspace endpoint: \(why)" }

  // MARK: Dew's own world

  /// The isolated world Dew's own scripts run in (`DewCommands.dewWorld`): refs, and the watcher that tells Dew where what
  /// agents point out is (`dew point`). A client running code there could move any agent's boxes, so it can't name the
  /// world (`pageCommand`) or one of its contexts (`reachesDewsWorld`).
  public static let dewWorld = "dew"
  /// Dew Agent's Tidy Downloads reads the clicked link's text in a world of its own.
  public static let tidyWorld = "dew-tidy"

  /// Whether a world by this name is Dew's: "dew" and any "dew-…".
  public static func isDewsWorld(_ name: String?) -> Bool {
    guard let name else { return false }
    return name == dewWorld || name.hasPrefix(dewWorld + "-")
  }

  /// The commands that run in, or hand out objects from, a context they name, and the parameters that name it: a number
  /// (per page) and, for some, a unique id.
  static let contextParameters: [String: (id: String, unique: String?)] = [
    "Runtime.evaluate": ("contextId", "uniqueContextId"),
    "Runtime.callFunctionOn": ("executionContextId", "uniqueContextId"),
    "Runtime.compileScript": ("executionContextId", nil),
    "Runtime.runScript": ("executionContextId", nil),
    "Runtime.globalLexicalScopeNames": ("executionContextId", nil),
    "Runtime.addBinding": ("executionContextId", nil),
    "DOM.resolveNode": ("executionContextId", nil),
  ]

  /// Whether a page command names one of Dew's world's contexts (`ids`, `uniqueIDs`: what the page said of them,
  /// `dewWorldContext(created:)`, and what Dew knows of its own), or hands over an object that lives in one (it runs
  /// there: `Runtime.callFunctionOn` on an object, `objectContexts`). An object id that isn't V8's exact form is refused
  /// too: V8 reads its parts loosely (spaces, signs), so one Dew can't read could still be Dew's.
  public static func reachesDewsWorld(_ method: String, params: [String: Any], ids: Set<Int>, uniqueIDs: Set<String>) -> Bool {
    guard let objects = objectContexts(params) else { return true }
    if !objects.isDisjoint(with: ids) { return true }
    guard let names = contextParameters[method] else { return false }
    if let id = (params[names.id] as? NSNumber)?.intValue, ids.contains(id) { return true }
    if let unique = names.unique.flatMap({ params[$0] as? String }), uniqueIDs.contains(unique) { return true }
    return false
  }

  /// The contexts of the objects a command hands over (`objectId`, `prototypeObjectId`, `promiseObjectId`,
  /// `errorObjectId`, and `callFunctionOn`'s arguments): V8's ids say which (`<isolate>.<context>.<n>`). Nil when one of
  /// them isn't in that exact form. An object from a page's own world, as `DOM.resolveNode` gives, is the client's to use.
  public static func objectContexts(_ params: [String: Any]) -> Set<Int>? {
    var values = ["objectId", "prototypeObjectId", "promiseObjectId", "errorObjectId"].compactMap { params[$0] }
    values += (params["arguments"] as? [[String: Any]] ?? []).compactMap { $0["objectId"] }
    var contexts: Set<Int> = []
    for value in values {
      guard let text = value as? String, let context = objectContext(text) else { return nil }
      contexts.insert(context)
    }
    return contexts
  }

  /// `<isolate>.<context>.<n>`, nothing else: an optionally negative number, then two numbers, ASCII digits only.
  static func objectContext(_ objectID: String) -> Int? {
    let parts = objectID.split(separator: ".", omittingEmptySubsequences: false)
    func digits(_ part: Substring) -> Bool { !part.isEmpty && part.utf8.allSatisfy { $0 >= 48 && $0 <= 57 } }
    guard parts.count == 3, digits(parts[0].hasPrefix("-") ? parts[0].dropFirst() : parts[0]), digits(parts[1]), digits(parts[2])
    else { return nil }
    return Int(parts[1])
  }

  /// The context a page command runs in when it names one (`contextParameters`): its number, its unique id, or both;
  /// nil when it names none (it runs in the page's own).
  public static func namedContext(_ method: String, params: [String: Any]) -> (id: Int?, unique: String?)? {
    guard let names = contextParameters[method] else { return nil }
    let id = (params[names.id] as? NSNumber)?.intValue
    let unique = names.unique.flatMap { params[$0] as? String }
    return id == nil && unique == nil ? nil : (id, unique)
  }

  /// A context the page announced (`Runtime.executionContextCreated`'s params): its id, unique id, and whether it's one of
  /// Dew's worlds.
  /// `dews`: Dew's own world. `extension`: an extension's content-script world in the page (its origin is
  /// `chrome-extension://…`): it has the extension's `chrome.runtime`, so a client never sees or names it.
  /// An extension the person lets agents debug (`opened`, `AgentDebugExtensions`) isn't one of these.
  public static func createdContext(_ params: [String: Any], opened: Set<String> = []) -> (id: Int, unique: String?, dews: Bool, extension: Bool)? {
    guard let context = params["context"] as? [String: Any], let id = (context["id"] as? NSNumber)?.intValue else { return nil }
    let origin = context["origin"] as? String ?? ""
    return (id, context["uniqueId"] as? String, isDewsWorld(context["name"] as? String), ExtensionFrames.isExtensionAddress(origin, opened: opened))
  }

  /// A context of Dew's world the page announced (`Runtime.executionContextCreated`'s params): its id and unique id.
  public static func dewWorldContext(created params: [String: Any]) -> (id: Int, unique: String?)? {
    guard let context = params["context"] as? [String: Any], isDewsWorld(context["name"] as? String),
          let id = (context["id"] as? NSNumber)?.intValue else { return nil }
    return (id, context["uniqueId"] as? String)
  }

  /// A command on a page's session (or a frame's or worker's it attached). `pageURL`: what the page shows now. `opened`:
  /// the extensions the person lets agents debug, whose own pages a client may open too.
  public static func pageCommand(_ method: String, params: [String: Any], pageURL: URL?, opened: Set<String> = []) -> Verdict {
    let parts = method.split(separator: ".", maxSplits: 1)
    guard parts.count == 2 else { return .refuse(refusal("\(method) isn't a method")) }
    let domain = String(parts[0])
    let site = AgentSite.site(of: pageURL)
    switch method {
    case "Page.navigate":
      let url = params["url"] as? String ?? ""
      return isWebURL(url, opened: opened) ? .forward : .refuse(refusal("only web pages can be opened (http, https, data:, about:blank), not \(shortURL(url))"))
    // Browser.getVersion: Lighthouse asks it on the page's session. Dew answers it, as on the browser session.
    case "Page.close", "Page.bringToFront", "Browser.getVersion":
      return .handle
    // An object found in the heap can be one of Dew's world's (`dew point`'s watcher): the client reaches the page's own
    // through Runtime.
    case "HeapProfiler.getObjectByHeapObjectId":
      return .refuse(refusal("an object from the heap can be Dew's own; Runtime reaches the page's"))
    case "Input.dispatchDragEvent":
      let files = (params["data"] as? [String: Any])?["files"] as? [Any] ?? []
      return files.isEmpty ? .forward : .refuse(refusal("dragging files onto a page; use DOM.setFileInputFiles, which asks the person"))
    // Dew's own world (refs, what agents point out, `dew point`'s binding) is Dew's: a client making one by its name (as
    // a world or a new document's script's), or giving it a binding, could stand in for it.
    case "Page.createIsolatedWorld" where isDewsWorld(params["worldName"] as? String),
         "Page.addScriptToEvaluateOnNewDocument" where isDewsWorld(params["worldName"] as? String),
         "Runtime.addBinding" where isDewsWorld(params["executionContextName"] as? String):
      return .refuse(refusal("the \"\(dewWorld)\" worlds are Dew's own; name yours something else"))
    case "Page.setDownloadBehavior":
      return .refuse(refusal("downloads stay the person's, in Dew"))
    case "Network.getAllCookies":
      return .refuse(refusal("that's every site's cookies; Network.getCookies gives this page's"))
    case "Network.clearBrowserCookies", "Network.clearBrowserCache":
      return .refuse(refusal("that clears the person's whole browser"))
    case "Network.getCookies":
      let urls = params["urls"] as? [String] ?? []
      return sameSite(urls.map { URL(string: $0) }, as: site, what: "cookies")
    case "Network.setCookie", "Network.deleteCookies":
      return sameSite([cookieURL(params)], as: site, what: "cookies")
    case "Network.setCookies":
      let cookies = params["cookies"] as? [[String: Any]] ?? []
      return sameSite(cookies.map(cookieURL), as: site, what: "cookies")
    case "Storage.getStorageKeyForFrame":
      return .forward
    case "Target.setAutoAttach":
      return .forward
    case "Target.getTargetInfo":
      return params["targetId"] == nil ? .forward : .refuse(refusal("Target.getTargetInfo of another target: ask the browser session"))
    case "Target.detachFromTarget":
      // The router lets a page detach the frames and workers it attached; anything else stops there.
      return .forward
    default:
      break
    }
    if domain == "DOMStorage" {
      guard let storage = params["storageId"] as? [String: Any] else { return .forward }
      let origin = storage["securityOrigin"] as? String ?? (storage["storageKey"] as? String).map(storageKeyOrigin)
      return sameSite([origin.flatMap(URL.init(string:))], as: site, what: "storage")
    }
    if pageDomains.contains(domain) { return .forward }
    switch domain {
    case "Target": return .refuse(refusal("only this workspace's pages are open to the client: use the browser session's Target methods"))
    case "Browser": return .refuse(refusal("Browser is the whole browser's"))
    case "Storage", "IndexedDB", "CacheStorage", "FileSystem", "ServiceWorker", "BackgroundService", "SharedStorage":
      return .refuse(refusal("\(domain) reaches every site's data"))
    case "Autofill", "WebAuthn", "FedCm", "PWA", "Extensions":
      return .refuse(refusal("\(domain) reaches the person's saved data or apps"))
    default:
      return .refuse(refusal("\(domain) reaches beyond this workspace's pages"))
    }
  }

  /// Why a command on the browser session that Dew doesn't answer is refused.
  public static func browserRefusal(_ method: String) -> String {
    switch method {
    case "Browser.grantPermissions", "Browser.setPermission", "Browser.resetPermissions":
      return refusal("site permissions stay the person's: a page asks them in Dew")
    case "Target.createBrowserContext", "Target.disposeBrowserContext":
      return refusal("the client gets this workspace only, no browser contexts of its own")
    case "Storage.setCookies", "Storage.clearCookies", "Storage.deleteCookies":
      return refusal("that changes every site's cookies; use Network.setCookie on a page of that site")
    case "Browser.setWindowBounds":
      return refusal("Dew's windows stay where the person put them")
    default:
      let domain = method.split(separator: ".").first.map(String.init) ?? method
      return refusal("\(domain) on the browser session reaches beyond this workspace's pages")
    }
  }

  /// A URL a client may open: the web, `data:`, `about:blank`, and the pages of an extension the person lets agents debug
  /// (`opened`, `AgentDebugExtensions`). Never the Mac's files, the engine's own pages (`chrome:`, some of which show
  /// history or passwords), other extensions or DevTools.
  public static func isWebURL(_ string: String, opened: Set<String> = []) -> Bool {
    if let id = ExtensionFrames.extensionID(of: string), opened.contains(id) { return true }
    guard let url = URL(string: string), let scheme = url.scheme?.lowercased() else { return false }
    switch scheme {
    case "http", "https": return url.host?.isEmpty == false
    case "data": return true
    case "about": return string.lowercased().hasPrefix("about:blank")
    default: return false
    }
  }

  /// Whether a page is the client's to see: one on the web (or not loaded yet, or blank). A page the person took to a
  /// file or an engine page leaves the client's view until it's back on the web. A page of an extension the person lets
  /// agents debug (`opened`) is the client's too.
  public static func showsWebPage(_ url: URL?, opened: Set<String> = []) -> Bool {
    guard let url, let scheme = url.scheme?.lowercased() else { return true }
    if let id = ExtensionFrames.extensionID(of: url.absoluteString), opened.contains(id) { return true }
    switch scheme {
    case "http", "https", "data", "about": return true
    case "blob": return URL(string: String(url.absoluteString.dropFirst(5))).map { showsWebPage($0) && $0.scheme != nil } ?? false
    default: return false
    }
  }

  /// The local files a command hands the page, as the client names them: `DOM.setFileInputFiles`'s `files`. Empty for
  /// every other command and a cleared file input (`files: []`). The router asks the person before these go
  /// through. A drag with files (`Input.dispatchDragEvent`'s `data.files`) is refused instead
  /// (`pageCommand`): where a drop lands (the page, or a frame of another site under the point) can't be told beforehand.
  public static func files(_ method: String, params: [String: Any]) -> [String] {
    guard method == "DOM.setFileInputFiles" else { return [] }
    return (params["files"] as? [Any] ?? []).map { ($0 as? String) ?? "\($0)" }
  }

  /// Whether the router checks a command before it goes, after any wait for the person: one
  /// that hands the page files (the person is asked), or goes to a history entry (its URL is checked as `Page.navigate`'s).
  public static func needsCheck(_ method: String, params: [String: Any]) -> Bool {
    method == "Page.navigateToHistoryEntry" || !files(method, params: params).isEmpty || checksInput(method, params: params) != nil
  }

  /// Input the router checks against an extension's frame before it goes (`ExtensionFrames`): presses at their points,
  /// keys and text where the focus is. Only Escape goes unchecked, so a client can close a password manager's menu.
  public enum InputCheck: Equatable {
    case press([Point])
    case keys
  }

  public struct Point: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
  }

  public static func checksInput(_ method: String, params: [String: Any]) -> InputCheck? {
    func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
    func point(_ p: [String: Any]) -> Point? { number(p["x"]).flatMap { x in number(p["y"]).map { Point(x: x, y: $0) } } }
    switch (method, params["type"] as? String) {
    case ("Input.dispatchMouseEvent", "mousePressed"), ("Input.emulateTouchFromMouseEvent", "mousePressed"), ("Input.synthesizeTapGesture", _):
      return point(params).map { .press([$0]) }
    case ("Input.dispatchTouchEvent", "touchStart"), ("Input.dispatchTouchEvent", "touchMove"), ("Input.dispatchTouchEvent", "touchEnd"):
      let points = (params["touchPoints"] as? [[String: Any]] ?? []).compactMap(point)
      return points.isEmpty ? nil : .press(points)
    case ("Input.dispatchKeyEvent", "keyDown"), ("Input.dispatchKeyEvent", "rawKeyDown"), ("Input.dispatchKeyEvent", "char"):
      return isPlainEscape(params) ? nil : .keys
    case ("Input.insertText", _), ("Input.imeSetComposition", _):
      return .keys
    default:
      return nil
    }
  }

  /// A key down that is Escape and nothing else: its key, code and key codes all Escape's (or left out), no text, no
  /// editing commands. A `char` is never one (its text is what it types).
  static func isPlainEscape(_ params: [String: Any]) -> Bool {
    guard ["keyDown", "rawKeyDown"].contains(params["type"] as? String ?? ""), params["key"] as? String == "Escape" else { return false }
    if let code = params["code"], code as? String != "Escape" { return false }
    for key in ["windowsVirtualKeyCode", "nativeVirtualKeyCode"] {
      if let value = params[key], (value as? NSNumber)?.intValue != 27 { return false }
    }
    for key in ["text", "unmodifiedText"] {
      if let value = params[key], (value as? String)?.isEmpty != true { return false }
    }
    if let commands = params["commands"], (commands as? [Any])?.isEmpty != true { return false }
    return true
  }

  /// `Page.navigateToHistoryEntry` to an entry at `url` (nil: the page has no entry with that id): the same rule as
  /// `Page.navigate`'s, so a client can't go back to a file or an engine page the person opened in that tab.
  public static func historyEntry(url: String?, opened: Set<String> = []) -> Verdict {
    guard let url else { return .refuse(refusal("the page has no history entry with that id")) }
    return isWebURL(url, opened: opened) ? .forward : .refuse(refusal("only web pages can be opened (http, https, data:, about:blank), not \(shortURL(url))"))
  }

  /// Whether a page is the client's to see this moment: what it shows (`url`), the document it has committed, and where a
  /// navigation that's started is going. Nothing from a page out of view reaches the client.
  /// What keeps the client's own scripts (`Page.addScriptToEvaluateOnNewDocument`) out of a file or an engine page is
  /// the router's detach as such a navigation starts, not this. A `javascript:` address never
  /// commits nor ends as a navigation does, so it doesn't count as one.
  public static func showsWebPage(url: URL?, document: URL?, pending: URL?, opened: Set<String> = []) -> Bool {
    guard showsWebPage(url, opened: opened), showsWebPage(document, opened: opened) else { return false }
    guard let pending, pending.scheme?.lowercased() != "javascript" else { return true }
    return showsWebPage(pending, opened: opened)
  }

  /// Every URL is on the page's site (none at all is the page's own: `Network.getCookies` without `urls`).
  static func sameSite(_ urls: [URL?], as site: String?, what: String) -> Verdict {
    for url in urls {
      let other = AgentSite.site(of: url)
      guard let other, other == site else {
        let theirs = other ?? url?.absoluteString ?? "a page Dew can't tell"
        return .refuse(refusal("\(what) of \(theirs), not this page's site (\(site ?? "none"))"))
      }
    }
    return .forward
  }

  /// The URL a cookie belongs to: its `url`, else `https://<domain><path>`. Nil when it says neither.
  static func cookieURL(_ cookie: [String: Any]) -> URL? {
    if let url = cookie["url"] as? String, !url.isEmpty { return URL(string: url) }
    guard var domain = cookie["domain"] as? String, !domain.isEmpty else { return nil }
    if domain.hasPrefix(".") { domain.removeFirst() }
    return URL(string: "https://\(domain)\(cookie["path"] as? String ?? "/")")
  }

  /// A storage key's origin: "https://example.com/^0https://other.com" → "https://example.com/".
  static func storageKeyOrigin(_ key: String) -> String {
    String(key.prefix { $0 != "^" })
  }

  static func shortURL(_ string: String) -> String {
    string.isEmpty ? "an empty URL" : String(string.prefix(80))
  }

  // MARK: Cookies in headers

  /// `message` with no cookies in it: Cookie and Set-Cookie dropped from every header map or list (a request's and a
  /// response's, `Network.*ExtraInfo`'s, `Fetch.requestPaused`'s `responseHeaders`), their lines from raw header text
  /// (`headersText`), and the cookie lists the extra-info events carry (HttpOnly ones included). For an agent while Full
  /// access is off (`OutsideAgentAccess.Held.cookies`). A message with no cookie in it comes back as it was.
  public static func withoutCookies(_ message: Data) -> Data {
    guard message.range(of: Data("ookie".utf8)) != nil || message.range(of: Data("OOKIE".utf8)) != nil,
          let parsed = try? JSONSerialization.jsonObject(with: message) else { return message }
    let stripped = withoutCookies(parsed)
    return (try? JSONSerialization.data(withJSONObject: stripped)) ?? message
  }

  static let cookieHeaders: Set<String> = ["cookie", "set-cookie", "cookie2", "set-cookie2"]
  static let headerContainers: Set<String> = ["headers", "requestHeaders", "responseHeaders"]
  static let cookieLists: Set<String> = ["associatedCookies", "blockedCookies", "exemptedCookies"]

  static func withoutCookies(_ value: Any) -> Any {
    if let list = value as? [Any] { return list.map(withoutCookies) }
    guard let object = value as? [String: Any] else { return value }
    var out: [String: Any] = [:]
    for (key, item) in object where !cookieLists.contains(key) {
      if headerContainers.contains(key), let map = item as? [String: Any] {
        out[key] = map.filter { !cookieHeaders.contains($0.key.lowercased()) }
      } else if headerContainers.contains(key), let entries = item as? [[String: Any]] {
        out[key] = entries.filter { !cookieHeaders.contains(($0["name"] as? String ?? "").lowercased()) }
      } else if key == "headersText" || key == "requestHeadersText", let text = item as? String {
        out[key] = text.components(separatedBy: "\r\n").filter { line in
          !cookieHeaders.contains(line.split(separator: ":", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "")
        }.joined(separator: "\r\n")
      } else {
        out[key] = withoutCookies(item)
      }
    }
    return out
  }
}
