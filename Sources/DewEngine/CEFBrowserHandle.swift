import AppKit
import ImageIO
import DewCore

/// `BrowserHandle` over one `DewBrowser` (Chrome-style CEF browser reparented into `view`).
@MainActor
final class CEFBrowserHandle: NSObject, BrowserHandle, DewBrowserDelegate {
  let core: DewBrowser
  private weak var engine: CEFBrowserEngine?
  /// `core.topEdge` converted once per measurement (state is read on every engine notification).
  private var topEdgeCache: (source: DewTopEdge, edge: PageTopEdge?)?
  /// Identity-keyed `NSColor -> RGBA` caches so `usingColorSpace(.sRGB)` never reruns on unchanged colors.
  private var themeColorCache: (source: NSColor, rgba: RGBA?)?
  private var pageTopColorCache: (source: NSColor, rgba: RGBA?)?
  private var underBarColorCache: (source: NSColor, rgba: RGBA?)?
  private var sampleTopColorCache: (source: NSColor, rgba: RGBA?)?
  private var sampleThemeColorCache: (source: NSColor, rgba: RGBA?)?
  private var sampleBackgroundColorCache: (source: NSColor, rgba: RGBA?)?
  private var pageBackgroundColorCache: (source: NSColor, rgba: RGBA?)?
  weak var delegate: (any BrowserHandleDelegate)? {
    didSet {
      core.skipsSimpleSubframePolicy = !(delegate?.wantsSubframeNavigationPolicy ?? true)
    }
  }
  private lazy var widthFit = PageWidthFit(
    dragging: { [weak self] in self?.core.pageWidthFitGeometryInMotion == true || NSEvent.pressedMouseButtons != 0 },
    screenScale: { [weak self] in self?.view.window.map { Double($0.backingScaleFactor) } },
    measure: { [weak self] scale, size, widthQueries, fitted, reply in
      guard let self else { reply?(.unavailable); return }
      let completion: ((DewPageWidthFitReading, Int32, Int32, Int32, Double, Bool) -> Void)?
      if let reply {
        completion = { status, viewport, content, cssWidth, scale, changes in
          switch status {
          case .measured:
            reply(.measured(.init(viewport: Int(viewport), content: Int(content), deviceScale: scale,
                                  cssViewport: Int(cssWidth), actualSizeChangesWidthQuery: changes)))
          case .locked:
            reply(.locked)
          case .timedOut:
            reply(.timedOut)
          default:
            reply(.unavailable)
          }
        }
      } else {
        completion = nil
      }
      self.core.samplePageWidthFit(size: NSSize(width: size.width, height: size.height), expectedScale: scale ?? 0,
                                   actualWidth: Int32(widthQueries?.actualSize ?? 0),
                                   previousFittedWidth: Int32(widthQueries?.previousFitted ?? 0),
                                   fitted: fitted, completion: completion)
    },
    stopObservingLayout: { [weak self] in self?.core.stopPageWidthFitObservation() },
    resizeWaitChanged: { [weak self] waiting in
      guard let self else { return }
      self.engine?.waitForPageWidthFitResizeEnd(self, waiting: waiting)
    },
    apply: { [weak self] factor in self?.core.setPageWidthFitFactor(factor) ?? false },
    changed: { [weak self] in
      guard let self else { return }
      self.delegate?.browserDidUpdateState(self, changed: .zoom)
    }
  )
  /// `observeDevToolsEvents`' handlers, by their token.
  private var devToolsObservers: [ObjectIdentifier: @MainActor (String, [String: Any]) -> Void] = [:]

  init(core: DewBrowser, engine: CEFBrowserEngine) {
    self.core = core
    self.engine = engine
    super.init()
    core.delegate = self
  }

  /// Equals the extension API tabId (CefBrowser::GetIdentifier()).
  var id: BrowserID { BrowserID(core.cefIdentifier != 0 ? core.cefIdentifier : -core.handleIdentifier) }
  var profile: ProfileKind { CEFBrowserEngine.profileKind(core.profileKind, core.profileIdentifier) }
  var view: NSView { core.hostView }

  var state: BrowserState {
    var s = BrowserState()
    // The engine never has a page at Dew's own address (`load` turns `dew://extensions` into `chrome://`, the rest is
    // canceled): one it names is a page's attempt (`window.open`, a `target=_blank` link, a child it hasn't committed),
    // reported as the document it shows, if any, so no page keeps an address a web page chose.
    s.url = EnginePages.appURL(BrowserTab.isInternal(core.url) ? core.documentURL : core.url)
    s.title = core.title
    s.titleURL = core.titleURL.flatMap { EnginePages.appURL($0) }
    s.isLoading = core.isLoading
    s.progress = core.progress
    s.canGoBack = core.canGoBack
    s.canGoForward = core.canGoForward
    s.faviconURL = core.faviconURL
    s.isAudible = core.isAudible
    s.isMuted = core.isMuted
    s.isFullscreen = core.isFullscreen
    s.themeColor = Self.cachedRGBA(core.themeColor, cache: &themeColorCache)
    s.pageTopColor = Self.cachedRGBA(core.pageTopColor, cache: &pageTopColorCache)
    s.pageTopEdge = topEdge
    s.topEdgeSampled = core.topEdgeSampled
    s.topEdgeIsProvisional = core.topEdgeIsProvisional
    s.documentURL = core.documentURL
    s.pageScrolledFromTop = core.pageScrolledFromTop
    s.scrollSettles = Int(core.scrollSettles)
    s.pageUnderBar = core.underBarShowsTop ? .top : Self.cachedRGBA(core.underBarColor, cache: &underBarColorCache).map { .color($0) }
    if core.topEdgeSampleSerial > 0 {
      s.topEdgeSample = TopEdgeSample(serial: Int(core.topEdgeSampleSerial), pageURL: core.topEdgePageURL,
                                      colors: PageColors(sampledTop: Self.cachedRGBA(core.topEdgeSampleTopColor, cache: &sampleTopColorCache),
                                                         themeColor: Self.cachedRGBA(core.topEdgeSampleThemeColor, cache: &sampleThemeColorCache),
                                                         background: Self.cachedRGBA(core.topEdgeSampleBackgroundColor, cache: &sampleBackgroundColorCache)))
    }
    s.pageBackgroundColor = Self.cachedRGBA(core.pageBackgroundColor, cache: &pageBackgroundColorCache)
    s.pageBackgroundIsDefault = core.pageBackgroundIsDefault
    s.zoomLevel = core.zoomLevel
    if core.supportsPageWidthFit { s.pageWidthFitFactor = widthFit.fittedFactor }
    s.isCrashed = core.isCrashed
    s.isDiscarded = core.isDiscarded
    if core.errorCode != 0 {
      s.lastError = LoadError(code: core.errorCode, description: core.errorDescription ?? "", failedURL: core.failedURL,
                              isPost: core.failedLoadWasPost)
      // A certificate warning is at the address wanted, as Chrome commits its interstitial there: CEF reports no address
      // for an error page, so the old page's would stay in the bar.
      if showsCertificateWarning, let failed = core.failedURL {
        s.url = failed
        s.title = failed.host() ?? ""  // its host, not Chromium's "Privacy error" (as a WebKit page's warning)
      }
    }
    s.mainContentLoadedAt = core.mainContentLoadedAt
    s.navigationPendingSince = core.navigationPendingSince
    s.pendingNavigationURL = core.pendingNavigationURL
    s.loadFailureCount = core.loadFailureCount
    s.hasVideo = core.hasVideo
    s.hasProtectedVideo = core.hasProtectedVideo
    s.isInPictureInPicture = core.isInPictureInPicture
    s.isPlayingVideo = core.hasPlayingVideo
    if core.hasMediaSession {
      s.mediaSession = PageMediaSession(isPlaying: core.mediaSessionPlaying, title: core.mediaSessionTitle,
                                        artist: core.mediaSessionArtist, canGoNext: core.mediaSessionCanGoNext,
                                        canGoPrevious: core.mediaSessionCanGoPrevious, hasVideo: core.mediaSessionHasVideo)
    }
    s.isSecure = core.isSecure && !showsCertificateWarning
    s.isEditableFocused = core.isEditableFocused
    s.isMediaFocused = core.isMediaFocused
    s.isCapturingCamera = core.isCapturingCamera
    s.isCapturingMicrophone = core.isCapturingMicrophone
    s.isCapturingScreen = core.isCapturingScreen
    if core.screenShareID != 0, let kind = Self.screenShareKind(core.screenShareKind) {
      s.screenShare = ScreenShareState(id: core.screenShareID, kind: kind,
                                       sharedPage: kind == .page ? BrowserID(core.screenShareBrowser) : nil,
                                       canSwitch: core.screenShareCanSwitch)
    }
    s.contentMIMEType = core.contentMIMEType
    let auto = core.autoSize
    s.preferredContentSize = auto.width > 0 && auto.height > 0 ? auto : nil
    s.runsWithoutDewSite = core.runsWithoutDewSite
    s.runsWithoutDew = core.runsWithoutDewSite != nil
    return s
  }

  /// As `state` has them, without building the rest.
  var addresses: BrowserAddresses {
    BrowserAddresses(url: EnginePages.appURL(BrowserTab.isInternal(core.url) ? core.documentURL : core.url), document: core.documentURL,
                     pending: core.pendingNavigationURL)
  }

  static func screenShareKind(_ raw: Int) -> ScreenShareKind? {
    switch raw {
    case 1: .page
    case 2: .window
    case 3: .screen
    default: nil
    }
  }

  private var topEdge: PageTopEdge? {
    guard let source = core.topEdge else { return nil }
    if let cache = topEdgeCache, cache.source === source { return cache.edge }
    let edge = Self.pageTopEdge(source)
    topEdgeCache = (source, edge)
    return edge
  }

  /// `DewTopEdge`'s packed floats (see DewTypes.h) as the engine contract's `PageTopEdge`.
  static func pageTopEdge(_ e: DewTopEdge) -> PageTopEdge? {
    let count = e.columnCount, perColumn = 11
    guard count > 0, e.columns.count == count * perColumn * MemoryLayout<Float>.size,
          e.ends.count == 6 * MemoryLayout<Float>.size else { return nil }
    let v = e.columns.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let ends = e.ends.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    func color(_ f: [Float], _ i: Int) -> RGBA { RGBA(r: Double(f[i]), g: Double(f[i + 1]), b: Double(f[i + 2])) }
    let columns = (0..<count).map { c in
      let o = c * perColumn
      return PageTopEdge.Column(mean: color(v, o), top: color(v, o + 3), bottom: color(v, o + 6),
                                deviation: Double(v[o + 9]), withinTolerance: Double(v[o + 10]))
    }
    return PageTopEdge(columns: columns, leading: color(ends, 0), trailing: color(ends, 3), start: e.start, end: e.end)
  }

  private static func cachedRGBA(_ color: NSColor?, cache: inout (source: NSColor, rgba: RGBA?)?) -> RGBA? {
    guard let color else { cache = nil; return nil }
    if let existing = cache, existing.source === color { return existing.rgba }
    let converted = rgba(color)
    cache = (color, converted)
    return converted
  }

  static func rgba(_ c: NSColor) -> RGBA? {
    guard let s = c.usingColorSpace(.sRGB) else { return nil }
    return RGBA(r: s.redComponent, g: s.greenComponent, b: s.blueComponent, a: s.alphaComponent)
  }

  // MARK: Navigation

  /// `dew://extensions` is Chromium's `chrome://extensions` (`EnginePages`): loaded as that, reported back as Dew's.
  func load(_ url: URL) { core.load(EnginePages.engineURL(url)) }
  func goBack() { core.goBack() }
  func goForward() { core.goForward() }
  func goToHistoryOffset(_ offset: Int) { core.go(toHistoryOffset: offset) }
  func navigationHistory() async -> [NavigationEntry] {
    await withCheckedContinuation { c in
      core.navigationHistory { entries in
        c.resume(returning: entries.map { NavigationEntry(offset: $0.offset, url: EnginePages.appURL($0.url), title: $0.title) })
      }
    }
  }
  func rendererProcessIDs() async -> [Int32] {
    await withCheckedContinuation { c in
      core.rendererProcessIDs { pids in c.resume(returning: pids.map(\.int32Value)) }
    }
  }
  var mainRendererProcessID: Int32? {
    let pid = core.mainRendererProcessID
    return pid > 1 ? Int32(pid) : nil
  }
  func reload(ignoringCache: Bool) { core.reloadIgnoringCache(ignoringCache) }
  func watchAsLoginPopup(openedFrom openerURL: URL) { core.watchAsLoginPopup(openedFrom: openerURL) }
  func retryFailedLoad() { core.retryFailedLoad() }
  func stopLoading() { core.stopLoading() }

  // MARK: Visibility / focus

  func setVisible(_ visible: Bool) { core.setVisible(visible) }
  func activate() { core.activate() }
  func focusContent() { core.focusContent() }
  func setIgnoresMouseMoves(_ ignore: Bool) { core.setIgnoresMouseMoves(ignore) }
  func exitFullscreen() { core.exitFullscreen() }

  // MARK: Page actions

  func find(_ text: String, forward: Bool, matchCase: Bool, findNext: Bool) {
    core.find(text, forward: forward, matchCase: matchCase, findNext: findNext)
  }
  func stopFinding(clearSelection: Bool) { core.stopFindingClearSelection(clearSelection) }
  func setZoomLevel(_ level: Double) {
    _ = cancelPageWidthFit()
    core.setZoomLevel(level)
  }

  func cancelPageWidthFit() -> Bool {
    core.supportsPageWidthFit && widthFit.cancelForManualZoom()
  }

  var supportsPageWidthFit: Bool { core.supportsPageWidthFit }
  var canFitPageWidth: Bool { core.supportsPageWidthFit && widthFit.canRequest }
  func setAutomaticPageWidthFit(_ enabled: Bool) {
    guard core.supportsPageWidthFit else { return }
    updatePageWidthFitViewport()
    widthFit.setAutomatic(enabled)
  }
  func fitPageWidth() {
    guard canFitPageWidth else { return }
    widthFit.request()
  }

  private func updatePageWidthFitViewport() {
    let size = core.pageWidthFitViewport
    widthFit.viewportChanged(width: Int(size.width), height: Int(size.height))
    updatePageWidthFitAvailability()
  }

  private var pageWidthFitMainLoadFinished = false

  private func updatePageWidthFitAvailability() {
    let scheme = core.documentURL?.scheme?.lowercased()
    if core.isFullscreen || core.contentMIMEType == "application/pdf" || abs(core.zoomLevel) > 0.0001
      || core.isCrashed || core.isDiscarded || core.errorCode != 0 || (scheme != "http" && scheme != "https") {
      widthFit.setAvailability(.suspended)
    } else {
      // Subsequent iframe loads must not tear the observer down or disable the manual command.
      if !core.isLoading { pageWidthFitMainLoadFinished = true }
      widthFit.setAvailability(core.pageWidthFitVisible && pageWidthFitMainLoadFinished && core.pendingNavigationURL == nil
                               ? .ready : .hidden)
    }
  }

  func pageWidthFitResizeInputEnded() {
    if core.supportsPageWidthFit { widthFit.resizeInputEnded() }
  }

  func setAutoResize(minimum: CGSize, maximum: CGSize) { core.enableAutoResizeMin(minimum, max: maximum) }
  func setAudioMuted(_ muted: Bool) { core.setAudioMuted(muted) }
  func setSpeculativePreload(_ enabled: Bool) { core.speculativePreload = enabled }
  func setDetachedSize(_ size: CGSize) { core.setDetachedSize(size) }

  func evaluateJavaScript(_ script: String) async throws -> String? {
    try await evaluateJavaScript(script, userGesture: false)
  }

  func evaluateJavaScript(_ script: String, userGesture: Bool) async throws -> String? {
    if refusesAppScripts { throw EngineError.javaScript(DeveloperMode.refusedWithoutDew) }
    let (json, error): (String?, String?) = await withCheckedContinuation { c in
      core.evaluateJavaScript(script, userGesture: userGesture) { j, e in c.resume(returning: (j, e)) }
    }
    if let error { throw EngineError.javaScript(error) }
    return json
  }

  @discardableResult
  func runScript(_ script: String, inFramesWhere match: @escaping (URL) -> Bool) -> Int {
    if refusesAppScripts { return 0 }
    return core.executeJavaScript(script, inFramesMatching: { match($0) })
  }

  // MARK: Developer mode: no app scripts in a page without Dew

  /// The page runs without Dew and the call isn't developer mode's own (`DeveloperMode.bypassesNoDewGate`): the app's
  /// script calls are refused (page tweaks, Hindsight's read, an agent's snapshot, the notification filter…), as the
  /// renderer helper leaves out Dew's page scripts.
  private var refusesAppScripts: Bool { (core.runsWithoutDewSite != nil || noDewPressedOn) && !DeveloperMode.bypassesNoDewGate }
  /// The last press of "Run this page without Dew" was on: refused from the press, before its new-document scripts
  /// are out and the site is set, so nothing registered meanwhile stays in.
  private var noDewPressedOn = false
  /// Presses run one at a time, the last one deciding (`noDewPress` counts them).
  private var noDewToggle: Task<Void, Never>?
  private var noDewPress = 0
  /// A press is still being carried out (its scripts going out or back, its site not set yet).
  private var noDewSettling = false
  /// Protocol methods that run script in the page (or make a world for it).
  static let scriptMethods: Set<String> = ["Runtime.evaluate", "Runtime.callFunctionOn", "Runtime.compileScript", "Runtime.runScript",
                                           "Page.createIsolatedWorld", "Page.addScriptToEvaluateOnNewDocument"]
  /// Scripts the app registered for the page's new documents (`Page.addScriptToEvaluateOnNewDocument`), by the identifier
  /// it was given: their parameters, and the engine's identifier of now (nil while the page runs without Dew, when
  /// they're taken out; put back with a new one after, and the app's removals are translated).
  private var newDocumentScripts: [String: (params: [String: any Sendable], current: String?)] = [:]

  /// Takes the app's new-document scripts out for the visit, or puts them back.
  private func setNewDocumentScriptsSuspended(_ suspended: Bool) async {
    for (original, entry) in newDocumentScripts {
      if suspended, let current = entry.current {
        _ = try? await rawDevToolsMethod("Page.removeScriptToEvaluateOnNewDocument", params: ["identifier": current])
        newDocumentScripts[original]?.current = nil
      } else if !suspended, entry.current == nil,
                let json = try? await rawDevToolsMethod("Page.addScriptToEvaluateOnNewDocument", params: entry.params),
                let id = ((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any])?["identifier"] as? String {
        if newDocumentScripts[original] != nil {
          newDocumentScripts[original]?.current = id
        } else {
          // The app removed it while it was being put back: the new one goes too.
          _ = try? await rawDevToolsMethod("Page.removeScriptToEvaluateOnNewDocument", params: ["identifier": id])
        }
      }
    }
  }

  func sampleLanguage() async -> PageLanguageSample? {
    let sampled: String? = await withCheckedContinuation { c in
      core.sampleLanguageText { text in c.resume(returning: text) }
    }
    if let sampled { return PageLanguageSample.decode(sampled) }
    // Fall back to CDP Runtime.evaluate only when renderer IPC eval could not run (e.g. site JS disabled).
    guard !core.isClosed, !state.isDiscarded else { return nil }
    guard let json = try? await evaluateJavaScript(PageLanguageSample.script),
          let data = json.data(using: .utf8),
          let decoded = try? JSONDecoder().decode(String.self, from: data) else { return nil }
    return PageLanguageSample.decode(decoded)
  }

  func installPasswordScript(_ script: UserScript) async {
    if refusesAppScripts { return }
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      core.installFieldScript(script.name, preludeName: script.prelude?.name ?? "", preludeSource: script.prelude?.source ?? "",
                              source: script.source) { c.resume() }
    }
  }

  func probePasswordStream() async -> String? {
    if refusesAppScripts { return nil }
    return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
      core.probePasswordStream { token in c.resume(returning: token) }
    }
  }

  func dispatchPasswordPayloadJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String) async -> String? {
    if refusesAppScripts { return PasswordsPageScript.notDispatchedJSON }
    return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
      core.dispatchPasswordPayloadJSON(payloadJSON, token: token, frameOrigin: frameOrigin, pageOrigin: pageOrigin) { result in
        c.resume(returning: result)
      }
    }
  }

  func dispatchPasswordPayloadFireAndForgetJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String) {
    if refusesAppScripts { return }
    core.dispatchPasswordPayloadJSON(payloadJSON, token: token, frameOrigin: frameOrigin, pageOrigin: pageOrigin) { _ in }
  }

  func dispatchAutofillPayloadJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String) {
    if refusesAppScripts { return }
    core.dispatchAutofillPayloadJSON(payloadJSON, token: token, frameOrigin: frameOrigin, pageOrigin: pageOrigin)
  }

  func dispatchAutofillPayloadConfirmingJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String) async -> AutofillPageScript.DispatchResult {
    if refusesAppScripts { return AutofillPageScript.DispatchResult(accepted: false, wrote: false, unanswered: false) }
    return await withCheckedContinuation { (c: CheckedContinuation<AutofillPageScript.DispatchResult, Never>) in
      core.dispatchAutofillPayloadJSON(payloadJSON, token: token, frameOrigin: frameOrigin, pageOrigin: pageOrigin) { accepted, wrote, unanswered in
        c.resume(returning: AutofillPageScript.DispatchResult(accepted: accepted, wrote: wrote, unanswered: unanswered))
      }
    }
  }

  var focusedFrameURL: URL? { core.focusedFrameURL }

  func devToolsMethod(_ method: String, params: [String: any Sendable]) async throws -> String {
    if refusesAppScripts, Self.scriptMethods.contains(method) { throw EngineError.failed("\(method): \(DeveloperMode.refusedWithoutDew)") }
    switch method {
    case "Page.addScriptToEvaluateOnNewDocument":
      let json = try await rawDevToolsMethod(method, params: params)
      if let id = ((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any])?["identifier"] as? String {
        newDocumentScripts[id] = (params, id)
      }
      return json
    case "Page.removeScriptToEvaluateOnNewDocument":
      guard let id = params["identifier"] as? String, let entry = newDocumentScripts.removeValue(forKey: id) else { break }
      // Taken out for a visit without Dew: nothing to remove; put back under another identifier: that one.
      guard let current = entry.current else { return "{}" }
      return try await rawDevToolsMethod(method, params: ["identifier": current])
    default:
      break
    }
    return try await rawDevToolsMethod(method, params: params)
  }

  private func rawDevToolsMethod(_ method: String, params: [String: any Sendable]) async throws -> String {
    let paramsJSON = params.isEmpty ? nil
      : (try? JSONSerialization.data(withJSONObject: params)).flatMap { String(data: $0, encoding: .utf8) }
    let (json, error): (String?, String?) = await withCheckedContinuation { c in
      core.executeDevToolsMethod(method, paramsJSON: paramsJSON) { j, e in c.resume(returning: (j, e)) }
    }
    if let error { throw EngineError.failed("\(method): \(error)") }
    return json ?? "{}"
  }

  /// Keeps one handler on the core while anyone observes; events are parsed once for all of them.
  func observeDevToolsEvents(_ handler: @escaping @MainActor (_ method: String, _ params: [String: Any]) -> Void) -> AnyObject? {
    if devToolsObservers.isEmpty {
      core.setDevToolsEventHandler { [weak self] method, params in
        MainActor.assumeIsolated {
          guard let self, !self.devToolsObservers.isEmpty else { return }
          let parsed = (try? JSONSerialization.jsonObject(with: Data(params.utf8))) as? [String: Any] ?? [:]
          for observer in Array(self.devToolsObservers.values) { observer(method, parsed) }
        }
      }
    }
    let token = DevToolsObservation()
    let key = ObjectIdentifier(token)
    devToolsObservers[key] = handler
    token.end = { [weak self] in
      guard let self else { return }
      devToolsObservers[key] = nil
      if devToolsObservers.isEmpty { core.setDevToolsEventHandler(nil) }
    }
    return token
  }

  func openDevToolsSession(receive: @escaping @MainActor (Data) -> Void) async throws -> any PageDevToolsSession {
    func object(_ json: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:] }
    let info = object(try await devToolsMethod("Target.getTargetInfo", params: [:]))["targetInfo"] as? [String: Any] ?? [:]
    guard let target = info["targetId"] as? String else { throw EngineError.failed("Target.getTargetInfo: no target") }
    // The page's own session may attach to its own target: a second, flat session on the same page.
    let attached = object(try await devToolsMethod("Target.attachToTarget", params: ["targetId": target, "flatten": true]))
    guard let id = attached["sessionId"] as? String else { throw EngineError.failed("Target.attachToTarget: no session") }
    core.routeDevToolsSession(id) { message in MainActor.assumeIsolated { receive(message) } }
    return CEFPageDevToolsSession(core: core, sessionID: id, targetInfo: info)
  }

  /// CDP `Emulation.setUserAgentOverride` on the page's own DevTools session (kept for the browser's life, so it holds
  /// across navigations); an empty user agent removes the override. With `userAgentMetadata` the page's requests send
  /// the UA client hints and `navigator.userAgentData` reports them, in the page, its same-process frames and its
  /// dedicated workers; without it Chromium sends none.
  func setUserAgentOverride(_ override: UserAgentOverride?, completion: @escaping @MainActor () -> Void) {
    var body: [String: Any] = ["userAgent": override?.userAgent ?? ""]
    if let metadata = override?.metadata { body["userAgentMetadata"] = metadata.cdpParameter }
    if let platform = override?.platform { body["platform"] = platform }
    let params = (try? JSONSerialization.data(withJSONObject: body)).flatMap { String(data: $0, encoding: .utf8) }
    core.executeDevToolsMethod("Emulation.setUserAgentOverride", paramsJSON: params) { _, _ in
      MainActor.assumeIsolated { completion() }
    }
  }

  func showDevTools() { core.showDevTools() }
  func showDevToolsConsole() { core.showDevToolsConsole() }
  func toggleDevTools() { core.toggleDevTools() }
  func keepDevToolsInOwnWindow(_ ownWindow: Bool) -> Bool { core.setDevToolsInOwnWindow(ownWindow) }
  var dockedPageRect: CGRect? {
    guard core.hasDockedDevTools else { return nil }
    let page = core.pageContentFrame, host = view.bounds
    return CGRect(x: page.minX, y: view.isFlipped ? page.minY : host.height - page.maxY, width: page.width, height: page.height)
  }
  func dockedDevToolsContains(_ responder: NSResponder) -> Bool {
    guard let view = responder as? NSView else { return false }
    return core.dockedDevToolsContains(view)
  }

  /// Developer mode: on for the page's site of now (the app's registrable domain), off with nil; the page reloads.
  var runsWithoutDewPressed: Bool { core.runsWithoutDewSite != nil || noDewPressedOn }

  func setRunsWithoutDew(_ on: Bool) {
    CEFBrowserEngine.installSiteOfHost()
    var site: String?
    if on {
      guard let host = (core.documentURL ?? core.url)?.host(), !host.isEmpty else { return }
      site = DeveloperMode.site(of: host)
    }
    noDewPress += 1
    let press = noDewPress
    noDewPressedOn = on
    let previous = noDewToggle
    // One press at a time, after the one before; a later press makes this one do nothing (on then off quickly ends off).
    noDewSettling = true
    noDewToggle = Task { @MainActor [weak self] in
      await previous?.value
      guard let self, self.noDewPress == press else { return }
      defer { if self.noDewPress == press { self.noDewSettling = false } }  // a later press settles itself
      // On: the app's new-document scripts out first, so the reload's documents start without them. Off: back first,
      // while the page still refuses the app's other calls.
      await self.setNewDocumentScriptsSuspended(on)
      guard self.noDewPress == press else { return }
      self.core.setRunsWithoutDewSite(site)
    }
  }

  func printPage() { core.printPage() }
  func viewSource() { core.viewSource() }
  func togglePictureInPicture() { core.togglePictureInPicture() }
  func exitPictureInPicture() { core.exitPictureInPicture() }
  var scrollSettlesNow: Int { Int(core.scrollSettles) }
  var usesCameraOrMicrophoneNow: Bool { core.isCapturingCamera || core.isCapturingMicrophone }
  func enterPictureInPictureAutomatically(completion: @escaping @MainActor (Bool) -> Void) {
    core.enterPictureInPictureAutomatically { entered in MainActor.assumeIsolated { completion(entered) } }
  }
  func stopScreenShare() { core.stopScreenShare() }
  func shareInstead(_ page: BrowserID) { core.shareInsteadBrowser(page.rawValue) }
  func mediaControl(_ action: MediaControlAction) { core.mediaControl(action.rawValue) }

  func captureSnapshot() async -> NSImage? {
    await withCheckedContinuation { c in core.captureSnapshot { c.resume(returning: $0) } }
  }

  var unparentedOpener: (any BrowserHandle)? { core.unparentedOpener.flatMap { engine?.handle(for: $0) } }
  var extensionOpener: ExtensionOpener? {
    var byClick: ObjCBool = false
    var tagged: ObjCBool = false
    guard let id = core.extensionOpener(byClick: &byClick, tagged: &tagged) else { return nil }
    return ExtensionOpener(extensionID: id, byClick: byClick.boolValue, isTagged: tagged.boolValue)
  }

  var lastPicture: PagePicture? {
    guard let data = core.lastPictureData, let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    return PagePicture(image: image, url: core.lastPictureURL)
  }
  func discard() -> Bool { core.discard() }
  func reloadIfDiscarded() { core.reloadIfDiscarded() }
  func keepPopupsInPage(_ on: Bool) -> Bool { core.setPopupsInPage(on) }

  /// Actionable (geometry, what takes input), now (not at the page's next frame), node ids only where they're needed.
  func pageContent() async throws -> PageContentReply {
    let flags: Int32 = 1 | 2 | 4
    let began = Date()
    let reply: Result<PageContentReply, Error> = await withCheckedContinuation { c in
      let started = core.pageContent(withFlags: flags) { proto, ms, error in
        if let proto, error == nil {
          c.resume(returning: .success(PageContentReply(proto: proto, engineMilliseconds: ms, milliseconds: Date().timeIntervalSince(began) * 1000)))
        } else {
          c.resume(returning: .failure(EngineError.failed("page content: \(error ?? "no answer")")))
        }
      }
      if !started { c.resume(returning: .failure(PageContentUnavailable())) }
    }
    return try reply.get()
  }

  func close(force: Bool) { core.close(force) }

  // MARK: DewBrowserDelegate

  func browserDidStartMainDocument(_ browser: DewBrowser) {
    if core.supportsPageWidthFit {
      pageWidthFitMainLoadFinished = false
      widthFit.setAvailability(.hidden)
      widthFit.documentChanged()
    }
    for question in fileAccessQuestions.allObjects { question.pageDidCommit(core.documentURL) }
    delegate?.browserDidStartMainDocument(self)
  }

  func browserPageWidthFitViewportChanged(_ browser: DewBrowser) {
    if core.supportsPageWidthFit { updatePageWidthFitViewport() }
  }

  func browserPageWidthFitRendererLayoutChanged(_ browser: DewBrowser) {
    widthFit.layoutChanged()
  }

  func browserPageWidthFitMotionEnded(_ browser: DewBrowser) {
    pageWidthFitResizeInputEnded()
  }

  func browser(_ browser: DewBrowser, didEndPageWidthFitForManualZoom manualZoom: Bool) {
    widthFit.engineEnded(manualZoom: manualZoom)
  }

  /// File access questions still up, withdrawn when the page goes to another site.
  private let fileAccessQuestions = NSHashTable<CEFFileAccessQuestion>.weakObjects()
  func browserDidCancelMainFrameNavigation(_ browser: DewBrowser) {
    delegate?.browserDidCancelMainFrameNavigation(self)
  }

  func browser(_ browser: DewBrowser, didChangeState fields: DewStateFields) {
    // The visit without Dew ended by going to another site (no press under way): the app's calls are let through again
    // and its new-document scripts come back.
    if fields.contains(.developer), core.runsWithoutDewSite == nil, !noDewSettling {
      noDewPressedOn = false
      if newDocumentScripts.values.contains(where: { $0.current == nil }) {
        // In line with the presses: one that comes meanwhile runs after it (and takes them out again for its visit).
        let press = noDewPress
        let previous = noDewToggle
        noDewToggle = Task { @MainActor [weak self] in
          await previous?.value
          guard let self, self.noDewPress == press, self.core.runsWithoutDewSite == nil else { return }
          await self.setNewDocumentScriptsSuspended(false)
        }
      }
    }
    // A failed main-frame load puts an error page in the document's place (CEF reports no commit for it).
    if fields.contains(.loading), core.loadFailureCount != seenLoadFailures {
      seenLoadFailures = core.loadFailureCount
      for question in fileAccessQuestions.allObjects { question.withdraw() }
    }
    var changed = BrowserState.Fields(rawValue: Int(fields.rawValue))
    // The warning's address comes with its error (`state`), not with an address change of CEF's.
    if fields.contains(.loading), showsCertificateWarning { changed.formUnion([.url, .title]) }
    if core.supportsPageWidthFit, !changed.isDisjoint(with: [.url, .navigation, .content, .loading, .fullscreen, .crash, .zoom]) {
      updatePageWidthFitAvailability()
    }
    delegate?.browserDidUpdateState(self, changed: changed)
  }

  /// The page shows a certificate warning (its load failed on the server's certificate).
  private var showsCertificateWarning: Bool { ErrorPageContent.NetError.certErrors.contains(core.errorCode) }
  private var seenLoadFailures = 0

  func browser(_ browser: DewBrowser, didUpdateFavicon image: NSImage?) {
    delegate?.browser(self, didUpdateFavicon: image)
  }

  static func disposition(_ d: DewDisposition) -> OpenDisposition {
    switch d {
    case .currentTab: return .currentTab
    case .newForegroundTab: return .newForegroundTab
    case .newBackgroundTab: return .newBackgroundTab
    case .newPopup: return .newPopup
    case .newWindow: return .newWindow
    case .pictureInPicture: return .newPictureInPicture
    case .saveToDisk: return .saveToDisk
    case .offTheRecord: return .offTheRecord
    default: return .other
    }
  }

  static func features(_ f: DewPopupFeatures) -> PopupFeatures {
    PopupFeatures(x: f.hasX ? f.x : nil, y: f.hasY ? f.y : nil, width: f.hasWidth ? f.width : nil,
                  height: f.hasHeight ? f.height : nil, isPopup: f.isPopup)
  }

  func browser(_ browser: DewBrowser, willOpen url: URL?, disposition: DewDisposition, features: DewPopupFeatures,
               userGesture: Bool) -> DewOpenDecision {
    guard let delegate else { return .block }
    switch delegate.browser(self, willOpen: url, disposition: Self.disposition(disposition), features: Self.features(features), userGesture: userGesture) {
    case .allow: return .allow
    case .handled: return .handled
    case .block: return .block
    }
  }

  func browser(_ browser: DewBrowser, didOpenChild child: DewBrowser, disposition: DewDisposition, features: DewPopupFeatures) {
    guard let engine else { return }
    let h = engine.handle(for: child)
    delegate?.browser(self, didOpenChild: h, disposition: Self.disposition(disposition), features: Self.features(features))
  }

  func browser(_ browser: DewBrowser, opensURLInNewPage url: URL, disposition: DewDisposition) -> Bool {
    delegate?.browser(self, opensLinkInNewPage: url, disposition: Self.disposition(disposition)) ?? false
  }

  func browser(_ browser: DewBrowser, decidePolicyFor url: URL, isMainFrame: Bool, userGesture: Bool, isRedirect: Bool,
               transition: String) -> DewNavigationPolicy {
    guard let delegate else { return .allow }
    let request = NavigationRequest(url: url, isMainFrame: isMainFrame, userGesture: userGesture, isRedirect: isRedirect, transition: transition,
                                    method: browser.policyMethod, hasBody: browser.policyHasBody,
                                    isBackForward: browser.policyIsBackForward)
    switch delegate.browser(self, decidePolicyFor: request) {
    case .allow: return .allow
    case .cancel: return .cancel
    case .handledByApp: return .handledByApp
    }
  }

  func browserDidRequestClose(_ browser: DewBrowser) { delegate?.browserDidRequestClose(self) }

  func browserDidClose(_ browser: DewBrowser) {
    if core.supportsPageWidthFit { widthFit.setAvailability(.hidden) }
    delegate?.browserDidClose(self)
    engine?.handleClosed(self)
  }

  func browser(_ browser: DewBrowser, requestsPermission request: DewPermissionRequest) {
    // No delegate (a spare handle, an old one after an engine swap): Dew's own no, uncounted (`dismissUnseen`).
    guard let delegate else { request.dismissUnseen(); return }
    delegate.browser(self, requestsPermission: CEFPermissionRequest(core: request, pageURL: browser.url))
  }

  @objc(browser:requestsDeviceChooser:)
  func browser(_ browser: DewBrowser, requestsDeviceChooser request: DewDeviceChooserRequest) {
    guard let delegate else { request.dismiss(); return }
    delegate.browser(self, requestsDeviceChooser: CEFDeviceChooserRequest(core: request))
  }

  @objc(browser:fedcmChooserWantsWidth:)
  func browser(_ browser: DewBrowser, fedcmChooserWantsWidth width: CGFloat) -> Bool {
    delegate?.browser(self, fedcmChooserWantsWidth: width) ?? false
  }

  func withdrawFedCmRoom(forGood: Bool) { core.fedcmRoomWithdrawn(forGood: forGood) }

  @objc(browser:requestsPasskey:)
  func browser(_ browser: DewBrowser, requestsPasskey request: DewPasskeyRequest) {
    guard let delegate else { request.performAction(0, index: 0); return }
    delegate.browser(self, requestsPasskey: CEFPasskeyRequest(core: request, browser: id))
  }

  // Passkey autofill (Chromium patch 0067): Dew's list under the sign-in field.
  @objc(browser:offersPasskeys:otherDevice:)
  func browser(_ browser: DewBrowser, offersPasskeys passkeys: [[String: Any]], otherDevice: Bool) {
    (delegate as? any PasskeyAutofillDelegate)?.browser(self, offersPasskeys: passkeys.compactMap(PasskeySuggestion.init(engine:)),
                                                        otherDevice: otherDevice)
  }

  @objc(browserPasskeysEnded:)
  func browserPasskeysEnded(_ browser: DewBrowser) {
    (delegate as? any PasskeyAutofillDelegate)?.browserPasskeysEnded(self)
  }

  @objc(browser:storageAccessRefusedForSite:onSite:reason:)
  func browser(_ browser: DewBrowser, storageAccessRefusedForSite site: String, onSite topLevelSite: String, reason: Int) {
    delegate?.browser(self, storageAccessRefusedFor: site, on: topLevelSite, reason: StorageAccessRefusal(rawValue: reason) ?? .other)
  }

  @objc(browser:storageAccessGrantedToSite:onSite:)
  func browser(_ browser: DewBrowser, storageAccessGrantedToSite site: String, onSite topLevelSite: String) {
    delegate?.browser(self, storageAccessGrantedTo: site, on: topLevelSite)
  }

  @objc(browser:asksSiteQuestion:)
  func browser(_ browser: DewBrowser, asksSiteQuestion question: DewSiteQuestion) {
    guard let delegate, let fileAccess = CEFFileAccessQuestion(core: question) else { question.answer(-1); return }
    fileAccessQuestions.add(fileAccess)
    delegate.browser(self, asksFileAccess: fileAccess)
  }

  func browser(_ browser: DewBrowser, requestsPrompt request: DewPromptRequest) {
    guard let delegate else { request.cancel(); return }
    switch request.kind {
    case .httpAuth: delegate.browser(self, requestsHTTPAuth: CEFHTTPAuthRequest(core: request))
    case .certificateError: delegate.browser(self, requestsCertificateDecision: CEFCertificateErrorRequest(core: request))
    case .clientCertificate: delegate.browser(self, requestsClientCertificate: CEFClientCertificateRequest(core: request))
    case .fileChooser: delegate.browser(self, requestsFileChooser: CEFFileChooserRequest(core: request))
    case .externalProtocol: delegate.browser(self, requestsExternalProtocol: CEFExternalProtocolRequest(core: request))
    case .mediaCapture:
      // getUserMedia's "desktop" source (`chromeMediaSource: 'desktop'`, an extension's desktopCapture id) with the screen
      // share picker on (patch 0053): every screen capture goes through what macOS's picker gives, which such a request
      // never opens, so its capture can't start. Refused now, before any card or System Settings guide.
      if request.displayHints == nil, !request.mediaKinds.isDisjoint(with: [.screenVideo, .screenAudio]),
         DewEngineCore.screenSharePickerSupported() {
        request.respondMediaAllowed([], remember: false)
        return
      }
      let capture = CEFMediaCaptureRequest(core: request)
      // Hidden preloaded / loaded-ahead pages must never silently activate a previously preapproved camera or mic.
      if delegate.browserSuppressesPreapprovedMedia(self) {
        capture.respond(allowed: [], remember: false)
        return
      }
      // The site already allows it (an earlier "Allow", Website settings): no prompt; macOS still has to allow Dew.
      // Where macOS has turned the camera / microphone off for Dew, the app's prompt says so first: System Settings
      // opens only after a click there, never by itself as a page loads.
      func answerPreapproved() {
        if capture.macOSTurnedOff.isEmpty {
          capture.respond(allowed: capture.kinds, remember: true)
        } else {
          capture.askAboutTurnedOff()
          delegate.browser(self, requestsMediaCapture: capture)
        }
      }
      if request.mediaPreapproved { answerPreapproved(); return }
      // The app's own settings for the site first (an origin Chrome hasn't had them for, a default's block)…
      if delegate.browser(self, answersMediaCaptureFromSiteSettings: capture) { return }
      request.refreshMediaFromSettings()
      if request.mediaBlocked {
        capture.respond(allowed: [], remember: false)  // …then blocked: refused without a prompt
      } else if request.mediaPreapproved {
        answerPreapproved()
      } else {
        capture.noteAskedInApp()
        delegate.browser(self, requestsMediaCapture: capture)  // …else asked for what is still undecided
      }
    @unknown default: request.cancel()
    }
  }

  func browser(_ browser: DewBrowser, requestsActivation reason: DewActivationReason, detail: String) {
    let r: ActivationReason
    switch reason {
    case .pageFocus: r = .pageFocus
    case .pictureInPictureReturn: r = .pictureInPictureReturn
    case .notificationClick: r = .notificationClick
    case .extensionRequest: r = .extensionRequest
    default: r = .other(detail)
    }
    delegate?.browser(self, requestsActivation: r)
  }

  func browser(_ browser: DewBrowser, didHoverLink url: URL?) { delegate?.browser(self, didHoverLink: url) }

  func browser(_ browser: DewBrowser, becameUnresponsive request: DewUnresponsiveRequest) {
    delegate?.browser(self, becameUnresponsive: CEFUnresponsiveRequest(core: request))
  }
  func browserBecameResponsive(_ browser: DewBrowser) {
    delegate?.browserBecameResponsive(self)
  }
  func browser(_ browser: DewBrowser, renderProcessTerminated reason: String) {
    delegate?.browser(self, renderProcessTerminated: reason)
  }

  func browserUserDidEdit(_ browser: DewBrowser) { delegate?.browserUserDidEdit(self) }

  func browser(_ browser: DewBrowser, requestsJSDialog request: DewJSDialogRequest) -> Bool {
    guard let delegate else { return false }
    return delegate.browser(self, requestsJSDialog: CEFJSDialogRequest(core: request))
  }

  func browser(_ browser: DewBrowser, findResultCount count: Int, activeOrdinal ordinal: Int, final isFinal: Bool) {
    delegate?.browser(self, findResult: FindResult(matchCount: count, activeMatchOrdinal: ordinal, isFinal: isFinal))
  }

  func browser(_ browser: DewBrowser, handleKeyEvent event: NSEvent, preDispatch: Bool) -> Bool {
    delegate?.browser(self, handleKeyEvent: event, isPreDispatch: preDispatch) ?? false
  }

  func browser(_ browser: DewBrowser, didChangeFocus focused: Bool) { delegate?.browser(self, didChangeFocus: focused) }

  static func context(_ c: DewContextMenuContext) -> ContextMenuContext {
    ContextMenuContext(linkURL: c.linkURL, imageURL: c.imageURL, selectionText: c.selectionText, isEditable: c.isEditable, pageURL: c.pageURL, point: c.point)
  }

  func browser(_ browser: DewBrowser, contextMenuActionsFor context: DewContextMenuContext) -> [DewContextMenuAction] {
    guard let delegate else { return [] }
    return delegate.browser(self, contextMenuActionsFor: Self.context(context)).map { action in
      let item = DewContextMenuAction(identifier: action.id, title: action.title)
      item.withSelection = action.placement == .selection
      return item
    }
  }

  func browser(_ browser: DewBrowser, didSelectContextMenuAction identifier: String, context: DewContextMenuContext) {
    delegate?.browser(self, didSelectContextMenuAction: identifier, context: Self.context(context))
  }

  func browser(_ browser: DewBrowser, didReceiveScriptMessage name: String, body: String, origin: URL?, isMainFrame: Bool) {
    delegate?.browser(self, didReceiveScriptMessage: name, body: body, origin: origin, isMainFrame: isMainFrame)
  }
}

public enum EngineError: Error, CustomStringConvertible {
  case javaScript(String)
  case unsupported(String)
  case failed(String)
  public var description: String {
    switch self {
    case .javaScript(let m): return "JavaScript error: \(m)"
    case .unsupported(let m): return "Unsupported: \(m)"
    case .failed(let m): return m
    }
  }
}

@MainActor
private final class CEFPageDevToolsSession: PageDevToolsSession {
  let sessionID: String
  let targetInfo: [String: Any]
  private weak var core: DewBrowser?
  private var closed = false

  init(core: DewBrowser, sessionID: String, targetInfo: [String: Any]) {
    self.core = core; self.sessionID = sessionID; self.targetInfo = targetInfo
  }

  func send(_ message: Data) -> Bool {
    guard !closed, let core else { return false }
    return core.sendDevToolsMessage(message)
  }

  func close() {
    guard !closed else { return }
    closed = true
    core?.routeDevToolsSession(sessionID, handler: nil)
    let params = (try? JSONSerialization.data(withJSONObject: ["sessionId": sessionID])).flatMap { String(data: $0, encoding: .utf8) }
    // Work for the engine, which can come from a command that otherwise leaves the pump at rest (`dew status` ending a
    // dead agent session): the message pump keeps its 33 ms bound for it.
    notePumpActivity()
    core?.executeDevToolsMethod("Target.detachFromTarget", paramsJSON: params) { _, _ in }
  }
}

/// Held by whoever observes a page's DevTools events; letting it go ends the observation.
private final class DevToolsObservation: @unchecked Sendable {
  var end: (@MainActor @Sendable () -> Void)?
  deinit {
    guard let end else { return }
    if Thread.isMainThread { MainActor.assumeIsolated { end() } } else { Task { @MainActor in end() } }
  }
}

extension CEFBrowserHandle: PageInputViewHandle {
  func pressReachesEngine(on view: NSView) -> Bool { core.pressReachesEngine(on: view) }
}

extension CEFBrowserHandle: PasskeyAutofillHandle {
  func selectPasskeyNow(_ credentialID: Data) -> Bool { core.selectPasskey(credentialID.base64URLEncoded) }
  func usePasskeyFromAnotherDeviceNow() -> Bool { core.usePasskeyFromAnotherDevice() }
}

extension CEFBrowserHandle: BeforeUnloadAskingHandle {
  var hasBeforeUnloadHandlerNow: Bool { core.beforeUnloadHandlerState == 1 }
  func askBeforeUnloadNow(_ done: @escaping @MainActor (Bool) -> Void) -> Bool {
    core.askBeforeUnload { leave in MainActor.assumeIsolated { done(leave) } }
  }
}
