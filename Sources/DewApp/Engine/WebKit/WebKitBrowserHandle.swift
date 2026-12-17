import AppKit
import DewCore
import WebKit

/// One WebKit page (`WebKitBrowserEngine`) behind Dew's `BrowserHandle`: a `WKWebView` in a view of the page's color.
/// Loading, history and state come from WebKit's own properties; navigation policy (with the request's method and body),
/// popups (WebKit's configuration, so `window.opener` holds), dialogs and the media watcher (`WebKitPageScripts`) go to
/// the delegate as a Chromium page's do, and so do its prompts (`WebKitPrompts.swift`: location, camera, microphone,
/// screen sharing, file uploads, HTTP sign-in, certificate errors, other apps' links), its editable focus
/// (`WebKitFocusScript`), its keyboard focus (the web view becoming first responder) and its links clicked with ⌘, ⇧ or
/// the middle button (`OpenDisposition.forLinkClick`: WebKit asks them as navigations of the page, Chromium opens them
/// itself). Downloads save as Chromium's (`WebKitDownloadPolicy`, `WebKitDownload`). A site's notifications go through
/// Dew (`WebKitNotifications`). DevTools and view source
/// do nothing, and the page can't be freed in place: `capabilities` says so. No snapshot is taken while it shows
/// protected video. The web view stays transparent until its first document has drawn (`painted`), so the page's color
/// shows until then, never a white frame (transparent, not hidden: WebKit runs no animation frames for a hidden view,
/// so the paint check could never see one).
@MainActor
final class WebKitBrowserHandle: NSObject, BrowserHandle {
  let id: BrowserID
  let profile: ProfileKind
  let view: NSView
  weak var delegate: (any BrowserHandleDelegate)?
  private(set) var state = BrowserState()
  var pageEngine: PageEngine { .webkit }
  var capabilities: PageCapabilities { .none }

  private(set) var webView: DewWebView
  private(set) weak var engine: WebKitBrowserEngine?
  private var extensionConfigHostID: String?
  private var lastAppliedAppearance: NSAppearance?
  private var observations: [NSKeyValueObservation] = []
  private(set) var closed = false
  /// A document of this page drew (`showWhenPainted`); `commits` counts its documents, so a late answer is its own's.
  private var painted = false
  /// A focus ask came before the page showed. An explicit one (`focusContent`): the page takes the keyboard when it
  /// shows. An automatic one (`focusContent(unlessMovedFrom:)`, the displayed page's after a switch): only if the
  /// keyboard is still where it was at the ask, or nowhere (nobody moved it into Dew's UI meanwhile).
  private enum RevealFocus { case explicit, unlessMoved(ObjectIdentifier?) }
  private var focusAtReveal: RevealFocus?
  /// The paint check answered (`showWhenPainted`): the page shows once nothing covers it (`revealIfUncovered`).
  private var paintAnswered = false
  private var commits = 0
  /// The latest documents' paint checks (`showWhenPainted`): whether two frames drew, and how long the check took.
  private(set) var paintChecks: [(drew: Bool, ms: Int)] = []
  /// A main-frame load is under way and hasn't committed: a navigation action for it now is a server redirect.
  private var provisional = false
  /// The page's alert / confirm / prompt waiting for an answer: answered "cancel" and taken down when the page closes.
  private var dialogs: [WebKitJSDialog] = []
  /// The page's questions waiting for an answer (`WebKitPrompts.swift`): each answered no when the page closes.
  var waitingPrompts: [UUID: @MainActor () -> Void] = [:]
  /// Main-frame loads started: an answer about one load (a certificate error's) is for that load only.
  private(set) var loadGeneration = 0
  /// The page's notification questions on Dew's card: answered dismissed when the page closes.
  private var notificationQuestions: [WebKitNotificationPermissionRequest] = []
  /// Preferences › Advanced "From webpages" muted this page's document (`setNotificationsMuted`).
  private(set) var notificationsMuted = false
  private let messages: WebKitMessageProxy
  /// The documents' media sessions (the player card's), and the frame each document reported from: its play / pause
  /// go there.
  private var sessions = WebKitMediaSessions()
  private var sessionFrames: [String: WKFrameInfo] = [:]
  /// The frames whose focused element is editable (their documents' keys, `WebKitFocusScript`): a field of any of them
  /// has the page's focus. A new main document starts them over, as a Chromium page's commit does.
  private var editableFrames: Set<String> = []
  /// Each frame that has said what its focus is (its document's key): where `runFocusScript` reaches a field in a frame.
  private var focusFrames: [String: WKFrameInfo] = [:]

  init(
    id: BrowserID,
    profile: ProfileKind,
    configuration: WKWebViewConfiguration,
    engine: WebKitBrowserEngine,
    extensionHostID: String? = nil
  ) {
    self.id = id
    self.profile = profile
    self.engine = engine
    self.extensionConfigHostID = extensionHostID
    let messages = WebKitMessageProxy()
    self.messages = messages
    let container = WebKitPageContainer(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    container.wantsLayer = true
    container.layer?.backgroundColor = NSColor.white.cgColor  // until the page reports its own (`refresh`)
    let web = DewWebView(frame: container.bounds, configuration: configuration)
    web.autoresizingMask = [.width, .height]
    // `underPageBackgroundColor` is never set: WebKit derives it from each document (its root's or body's background,
    // a `color-scheme: dark` page's dark canvas, else white) and reports it here. Setting it pins it for the view's
    // life: every later page would report (and bounce over) that color, and pages that paint no background show it.
    web.allowsBackForwardNavigationGestures = true
    web.allowsMagnification = true
    web.alphaValue = 0
    container.addSubview(web)
    webView = web
    view = container
    super.init()
    messages.page = self
    container.page = self
    webView.page = self
    webView.navigationDelegate = self
    webView.uiDelegate = self
    WebKitMessageMux.attach(self, to: configuration.userContentController)
    observe()
  }

  func handleScriptMessage(_ message: WKScriptMessage) {
    received(message)
  }

  private func swapWebViewIfNeeded(for url: URL) -> Bool {
    guard !closed, let engine else { return false }
    let scheme = url.scheme?.lowercased()
    let isExtensionURL = scheme == "chrome-extension" || scheme == "webkit-extension"
    let targetExtID = isExtensionURL ? url.host?.lowercased() : nil
    guard targetExtID != extensionConfigHostID else { return false }

    let nextConfig: WKWebViewConfiguration
    if isExtensionURL, let extConfig = engine.extensionConfiguration(for: url, profile: profile) {
      engine.configureCommonWebViewConfiguration(extConfig, profile: profile, isExtensionPage: true)
      nextConfig = extConfig
    } else if !isExtensionURL {
      let std = engine.makeStandardConfiguration(for: profile)
      engine.configureCommonWebViewConfiguration(std, profile: profile, isExtensionPage: false)
      nextConfig = std
    } else {
      return false
    }

    WebKitMessageMux.detach(webView: webView, from: webView.configuration.userContentController)
    observations.removeAll()
    webView.stopLoading()
    webView.navigationDelegate = nil
    webView.uiDelegate = nil
    let oldWeb = webView
    let wasFirstResponder = oldWeb.window?.firstResponder === oldWeb
    let wasRevealed = oldWeb.revealed
    let newWeb = DewWebView(frame: view.bounds, configuration: nextConfig)
    newWeb.autoresizingMask = [.width, .height]
    newWeb.allowsBackForwardNavigationGestures = true
    newWeb.allowsMagnification = true
    newWeb.appearance = lastAppliedAppearance ?? oldWeb.appearance
    newWeb.revealed = wasRevealed
    newWeb.alphaValue = wasRevealed ? 1 : 0
    newWeb.page = self
    newWeb.navigationDelegate = self
    newWeb.uiDelegate = self
    view.addSubview(newWeb)
    oldWeb.removeFromSuperview()

    webView = newWeb
    extensionConfigHostID = targetExtID
    WebKitMessageMux.attach(self, to: nextConfig.userContentController)
    observe()
    if wasFirstResponder {
      newWeb.window?.makeFirstResponder(newWeb)
    }
    return true
  }

  // MARK: State

  private func observe() {
    func watch<V>(_ path: KeyPath<DewWebView, V>, _ fields: BrowserState.Fields) {
      observations.append(webView.observe(path, options: [.new]) { [weak self] _, _ in
        MainActor.assumeIsolated { self?.refresh(fields) }
      })
    }
    watch(\.title, .title)
    watch(\.url, .url)
    watch(\.isLoading, .loading)
    watch(\.estimatedProgress, .loading)
    watch(\.canGoBack, .navigation)
    watch(\.canGoForward, .navigation)
    watch(\.hasOnlySecureContent, .url)
    watch(\.themeColor, .colors)
    watch(\.underPageBackgroundColor, .colors)
    watch(\.fullscreenState, .fullscreen)
  }

  private func refresh(_ fields: BrowserState.Fields) {
    guard !closed else { return }
    var s = state
    // Over a certificate warning, its address, and Back leaves it (`certificateWarningURL`).
    s.url = certificateWarningURL ?? webView.url ?? s.url
    // Over a warning, its host (the page under it has its own title).
    s.title = certificateWarningURL.map { $0.host() ?? "" } ?? webView.title ?? ""
    s.isLoading = webView.isLoading
    s.progress = webView.estimatedProgress
    if certificateWarningURL == nil {
      s.canGoBack = webView.canGoBack
      s.canGoForward = webView.canGoForward
    } else {
      s.canGoBack = warningHistoryTarget(-1) != nil
      s.canGoForward = warningHistoryTarget(1) != nil
    }
    s.isSecure = certificateWarningURL == nil && webView.url?.scheme == "https" && webView.hasOnlySecureContent
    s.themeColor = webView.themeColor.flatMap(Self.rgba)
    s.pageBackgroundColor = webView.underPageBackgroundColor.flatMap(Self.rgba)
    if fields.contains(.colors) { updateContainerBackground(s.pageBackgroundColor) }
    s.isFullscreen = webView.fullscreenState == .inFullscreen || webView.fullscreenState == .enteringFullscreen
    // WebKit presents fullscreen itself: the web view moves to its own window, in a Space of its own, and back.
    s.isInOwnFullscreenWindow = webView.fullscreenState != .notInFullscreen
    set(s, fields)
    // That window is named after the page (Mission Control, the Window menu), as the shell's fullscreen window is.
    if webView.fullscreenState == .inFullscreen, let window = ownFullscreenWindow, window.title != s.title { window.title = s.title }
  }

  private func set(_ next: BrowserState, _ fields: BrowserState.Fields) {
    guard next != state else { return }
    state = next
    delegate?.browserDidUpdateState(self, changed: fields)
    if #available(macOS 15.4, *) {
      var wkProps = WKWebExtension.TabChangedProperties()
      if fields.contains(.url) { wkProps.insert(.URL) }
      if fields.contains(.title) { wkProps.insert(.title) }
      if fields.contains(.loading) { wkProps.insert(.loading) }
      if fields.contains(.audio) { wkProps.formUnion([.playingAudio, .muted]) }
      if fields.contains(.zoom) { wkProps.insert(.zoomFactor) }
      if !wkProps.isEmpty {
        engine?.extensionHost?.noteTabPropertiesChanged(wkProps, for: self)
      }
    }
  }

  /// What shows behind the web view where it hasn't drawn (before its first draw, a resize strip): the page's color as
  /// WebKit reports it, else white, as a Chromium page's host follows its canvas (`DewBrowser.updateHostBackground`).
  /// Not behind `set`'s equal-state check: a refresh with no change still brings the layer up to date. A view's own
  /// layer: no implicit animation.
  private func updateContainerBackground(_ color: RGBA?) {
    let opaque = color.flatMap { $0.a >= 1 ? $0 : nil } ?? RGBA(r: 1, g: 1, b: 1)
    view.layer?.backgroundColor = opaque.nsColor.cgColor
  }

  private static func rgba(_ color: NSColor) -> RGBA? {
    guard let c = color.usingColorSpace(.sRGB) else { return nil }
    return RGBA(r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent), a: Double(c.alphaComponent))
  }

  /// What the page is asked for (`prefers-color-scheme`, its form controls and dark canvas). `.system` is the Mac's
  /// own Light / Dark (the app's appearance, followed by `WebKitBrowserEngine`), never the window's: in Magic the window
  /// takes the page's color, so an inherited appearance asked the next pages for dark after a dark one on a light Mac,
  /// and a page that half supports dark drew its dark background under light-mode text. Chromium follows the Mac too.
  func applyColorScheme(_ scheme: BrowserColorScheme) {
    let appearance: NSAppearance?
    switch scheme {
    case .system: appearance = NSAppearance(named: NSApp.effectiveAppearance.name)
    case .light: appearance = NSAppearance(named: .aqua)
    case .dark: appearance = NSAppearance(named: .darkAqua)
    }
    lastAppliedAppearance = appearance
    webView.appearance = appearance
  }

  // MARK: Navigation

  func load(_ url: URL) {
    guard !closed else { return }
    if url.scheme?.lowercased() == "javascript" {
      let source = String(url.absoluteString.dropFirst("javascript:".count)).removingPercentEncoding ?? ""
      webView.evaluateJavaScript(source, completionHandler: nil)
      return
    }
    _ = swapWebViewIfNeeded(for: url)
    // A load of Dew's own: never the redirect of one still under way (WebKit asks for both as `.other`).
    provisional = false
    pendingHistoryItem = nil
    webView.load(URLRequest(url: url))
  }
  // With no certificate warning, Back, Forward, the history menu and reload are WebKit's own: the entry they go to is
  // only noted, for a warning their load may end on (`pendingHistoryItem`).
  func goBack() {
    if certificateWarningURL != nil { goFromWarning(-1); return }
    pendingHistoryItem = webView.backForwardList.backItem
    webView.goBack()
  }
  func goForward() {
    if certificateWarningURL != nil { goFromWarning(1); return }
    pendingHistoryItem = webView.backForwardList.forwardItem
    webView.goForward()
  }
  func goToHistoryOffset(_ offset: Int) {
    if certificateWarningURL != nil { goFromWarning(offset); return }
    guard let item = webView.backForwardList.item(at: offset) else { return }
    pendingHistoryItem = item
    webView.go(to: item)
  }
  /// Over a certificate warning, history counts from the warning's own place, as a Chromium page's committed error
  /// entry does (`warningHistoryTarget`): the page under it shows again, any other entry loads.
  private func goFromWarning(_ offset: Int) {
    guard let target = warningHistoryTarget(offset) else { return }
    if target == 0 { leaveCertificateWarning(); return }
    guard let item = webView.backForwardList.item(at: target) else { return }
    pendingHistoryItem = item
    webView.go(to: item)
  }
  /// Over a certificate warning, numbered from the warning's place (`warningPlace`), the warning itself at 0 under its
  /// address, as on a Chromium page, so the history menu, `goToHistoryOffset` and a switch's Back agree.
  func navigationHistory() async -> [NavigationEntry] {
    let list = webView.backForwardList
    var items: [(offset: Int, item: WKBackForwardListItem)] = list.backList.enumerated().map { ($0.offset - list.backList.count, $0.element) }
    if let current = list.currentItem { items.append((0, current)) }
    items += list.forwardList.enumerated().map { ($0.offset + 1, $0.element) }
    guard let warning = certificateWarningURL else {
      return items.map { NavigationEntry(offset: $0.offset, url: $0.item.url, title: $0.item.title ?? "") }
    }
    let place = warningPlace
    var entries = items.compactMap { entry -> NavigationEntry? in
      let offset = entry.offset - place.offset
      guard offset != 0, !(place.newEntry && offset > 0) else { return nil }  // its own entry; nothing after a new one
      return NavigationEntry(offset: offset, url: entry.item.url, title: entry.item.title ?? "")
    }
    entries.append(NavigationEntry(offset: 0, url: warning, title: warning.host() ?? ""))
    return entries.sorted { $0.offset < $1.offset }
  }
  func reload(ignoringCache: Bool) {
    // Over a certificate warning: its load again (the page under it isn't the one shown).
    if let url = certificateWarningURL { repeatWarningLoad(url, item: warningHistoryItem); return }
    pendingHistoryItem = webView.backForwardList.currentItem  // a failing reload's warning stands for this entry
    if ignoringCache { webView.reloadFromOrigin() } else { webView.reload() }
  }
  func retryFailedLoad() {
    if let url = certificateWarningURL { repeatWarningLoad(url, item: warningHistoryItem); return }
    guard let url = state.lastError?.failedURL ?? state.url else { return }
    // The card stays until the try commits or fails, as Chromium's (`ErrorAutoRetry`: no flashing card, and the try's
    // failure counts, so the next gap is longer).
    if state.lastError != nil { failedLoadRetry.trying(url) }
    load(url)
  }
  func stopLoading() { webView.stopLoading() }

  // MARK: Showing

  func setVisible(_ visible: Bool) {}
  func activate() {}
  /// Before the page shows (`showWhenPainted`) it takes no keyboard: it gets it when it shows.
  func focusContent() {
    guard certificateWarningURL == nil else { return }  // the page under a warning takes no keys
    guard webView.revealed else { focusAtReveal = .explicit; return }
    webView.window?.makeFirstResponder(webView)
  }
  /// The automatic ask (`responder`: the window's first responder at the ask). An explicit ask before the reveal wins.
  func focusContent(unlessMovedFrom responder: NSResponder?) {
    guard certificateWarningURL == nil else { return }
    guard webView.revealed else {
      if case .explicit? = focusAtReveal { return }
      focusAtReveal = .unlessMoved(responder.map(ObjectIdentifier.init))
      return
    }
    webView.window?.makeFirstResponder(webView)
  }
  func setIgnoresMouseMoves(_ ignore: Bool) {}
  /// Only while the web view is out of the page's container: entering, WebKit says so before it moves the view, and
  /// leaving, it puts the view back and waits for a paint before it says it's out. Its window then is the browser
  /// window (or the mini-window), never the video window.
  var ownFullscreenWindow: NSWindow? {
    webView.fullscreenState == .notInFullscreen || webView.superview === view ? nil : webView.window
  }
  func exitFullscreen() {
    guard webView.fullscreenState != .notInFullscreen else { return }
    webView.evaluateJavaScript("document.exitFullscreen && document.exitFullscreen()", in: nil, in: .page) { _ in }
  }

  // MARK: Find, zoom, media

  func find(_ text: String, forward: Bool, matchCase: Bool, findNext: Bool) {
    let configuration = WKFindConfiguration()
    configuration.backwards = !forward
    configuration.caseSensitive = matchCase
    configuration.wraps = true
    webView.find(text, configuration: configuration) { [weak self] result in
      MainActor.assumeIsolated {
        guard let self else { return }
        let found = result.matchFound
        self.delegate?.browser(self, findResult: FindResult(matchCount: found ? 1 : 0, activeMatchOrdinal: found ? 1 : 0, isFinal: true))
      }
    }
  }
  func stopFinding(clearSelection: Bool) {
    if clearSelection { webView.evaluateJavaScript("getSelection().removeAllRanges()", in: nil, in: WebKitPageScripts.world) { _ in } }
  }

  /// Chromium's zoom level (each step about 20%) as WebKit's page zoom.
  func setZoomLevel(_ level: Double) {
    webView.pageZoom = pow(1.2, level)
    var s = state
    s.zoomLevel = level
    set(s, .zoom)
  }
  func setAudioMuted(_ muted: Bool) {
    webView.evaluateJavaScript("document.querySelectorAll('video,audio').forEach(e => { e.muted = \(muted) })", in: nil,
                               in: WebKitPageScripts.world) { _ in }
    var s = state
    s.isMuted = muted
    set(s, .audio)
  }
  func mediaControl(_ action: MediaControlAction) {
    // The session's own element, in its own document (a frame's too).
    if action == .play || action == .pause, let document = sessions.current?.document, let frame = sessionFrames[document] {
      webView.evaluateJavaScript(WebKitPageScripts.mediaControl(action.rawValue, document: document), in: frame,
                                 in: WebKitPageScripts.world) { _ in }
      return
    }
    let call: String
    switch action {
    case .play: call = "play()"
    case .pause: call = "pause()"
    case .next, .previous: return  // the page's media session handlers are the page's own
    }
    webView.evaluateJavaScript("(() => { const e = document.querySelector('video,audio'); e && e.\(call); })()", in: nil,
                               in: WebKitPageScripts.world) { _ in }
  }
  /// Out of the page's Picture in Picture when it has one, else the largest playing video into it (as a Chromium page's
  /// toggle chooses, `DewBrowser -togglePictureInPicture`). WebKit gives Dew's scripts a user gesture.
  func togglePictureInPicture() {
    guard !closed else { return }
    if state.isInPictureInPicture { return exitPictureInPicture() }
    // A frame's video in Picture in Picture is the page's too (`isInPictureInPicture`): out above, whatever frame.
    webView.callAsyncJavaScript(WebKitPageScripts.togglePictureInPicture, arguments: [:], in: nil, in: WebKitPageScripts.world, completionHandler: nil)
  }

  /// Automatic Picture in Picture, the page left playing: the main frame's heard video floats
  /// (`WebKitPageScripts.enterPictureInPictureAutomatically`). WebKit gives Dew's scripts a user gesture.
  func enterPictureInPictureAutomatically(completion: @escaping @MainActor (Bool) -> Void) {
    guard !closed, !state.isInPictureInPicture else { return completion(false) }
    Task { @MainActor [weak self] in
      guard let self, !self.closed else { return completion(false) }
      let answer = try? await self.webView.callAsyncJavaScript(WebKitPageScripts.enterPictureInPictureAutomatically, arguments: [:],
                                                                in: nil, contentWorld: WebKitPageScripts.world)
      completion(answer as? String == "entered")
    }
  }

  /// Closes the page's Picture in Picture, in any frame, and never opens one (the player card's ✕). Not while the page is
  /// in fullscreen: WebKit's call would end that too. `closeAllMediaPresentations` never gets a completion here: macOS
  /// 15's WebKit calls it off the main thread, and a closure written in this main-actor class traps there.
  func exitPictureInPicture() {
    guard !closed, state.isInPictureInPicture else { return }
    if webView.fullscreenState == .notInFullscreen {
      webView.closeAllMediaPresentations(completionHandler: nil)
    } else {
      webView.evaluateJavaScript(WebKitPageScripts.leavePictureInPicture, in: nil, in: WebKitPageScripts.world) { _ in }
    }
  }

  // MARK: Scripts

  func evaluateJavaScript(_ script: String) async throws -> String? { try await evaluateJavaScript(script, userGesture: false) }

  /// The result's JSON, as a Chromium page gives it (nil for undefined). WebKit gives every script a user gesture.
  func evaluateJavaScript(_ script: String, userGesture: Bool) async throws -> String? {
    let value = try await webView.callAsyncJavaScript("const v = await (0, eval)(s); return v === undefined ? null : JSON.stringify(v);",
                                                      arguments: ["s": script], in: nil, contentWorld: .page)
    return value as? String
  }

  /// The main frame, and unless `mainFrameOnly` each frame that said what its focus is (a frame that never had a field
  /// focused has none to leave). In the page's world, as the function's body, not an `eval`: a page's Content Security
  /// Policy has nothing to refuse.
  func runFocusScript(_ script: String, mainFrameOnly: Bool) {
    guard !closed else { return }
    let frames: [WKFrameInfo?] = [nil] + (mainFrameOnly ? [] : focusFrames.values.filter { !$0.isMainFrame })
    for frame in frames {
      webView.callAsyncJavaScript(script, arguments: [:], in: frame, in: .page) { _ in }
    }
  }

  /// `script`, an expression, in Dew's own world (`WebKitPageScripts.world`), the main frame: the result's JSON (nil
  /// for undefined). `--settled`'s page side (`DewWorldScripting`). The script is the function's body, not an `eval`, so
  /// a page's Content Security Policy has nothing to refuse.
  func evaluateInDewWorld(_ script: String) async throws -> String? {
    let value = try await webView.callAsyncJavaScript("const v = await (\n\(script)\n); return v === undefined ? null : JSON.stringify(v);",
                                                      arguments: [:], in: nil, contentWorld: WebKitPageScripts.world)
    return value as? String
  }

  func showDevTools() {}
  func printPage() {
    guard let window = webView.window else { return }
    let operation = webView.printOperation(with: NSPrintInfo.shared)
    operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
  }
  func viewSource() {}

  /// Nil while the page shows protected video (a capture would make it blink on screen).
  func captureSnapshot() async -> NSImage? {
    guard !state.hasProtectedVideo, !closed else { return nil }
    return try? await webView.takeSnapshot(configuration: nil)
  }

  // MARK: Closing

  func close(force: Bool) {
    guard !closed else { return }
    // Its fullscreen window or Picture in Picture goes with it (WebKit's own windows, which hold the web view).
    if webView.fullscreenState != .notInFullscreen || state.isInPictureInPicture { webView.closeAllMediaPresentations(completionHandler: nil) }
    closed = true
    observations.removeAll()
    webView.stopLoading()
    webView.navigationDelegate = nil
    webView.uiDelegate = nil
    WebKitMessageMux.detach(webView: webView, from: webView.configuration.userContentController)
    for dialog in dialogs {
      dialog.onEngineCancel?()
      dialog.respond(accept: false, text: nil)
    }
    dialogs.removeAll()
    downloadQuestion?.respond(.dismiss, remember: false)
    let waiting = waitingPrompts.values
    waitingPrompts.removeAll()
    for answerNo in waiting { answerNo() }
    for question in notificationQuestions { question.respond(.dismiss, remember: false) }
    notificationQuestions.removeAll()
    WebKitNotifications.shared.pageClosed(self)
    view.removeFromSuperview()
    engine?.pageClosed(self)
    delegate?.browserDidClose(self)
  }

  // MARK: Notifications (`WebKitNotifications`)

  /// WebKit's handle for this page in its C calls (a notification's page).
  var pageRef: UnsafeRawPointer? {
    let selector = NSSelectorFromString("_pageRefForTransitionToWKWebView")
    guard webView.responds(to: selector), let imp = webView.method(for: selector) else { return nil }
    typealias Getter = @convention(c) (AnyObject, Selector) -> UnsafeRawPointer?
    return unsafeBitCast(imp, to: Getter.self)(webView, selector)
  }

  func setNotificationsMuted(_ muted: Bool) { notificationsMuted = muted }

  /// A notification dropped while muted: reported as a Chromium page's filter reports it (its workspace's badge).
  func reportBlockedNotification() {
    delegate?.browser(self, didReceiveScriptMessage: WebNotificationFilter.messageName, body: "", origin: state.url, isMainFrame: true)
  }

  /// Its notification was clicked: the page shows (as a Chromium page's `focus()` from its click handler would).
  func notificationClicked() {
    guard !closed else { return }
    delegate?.browser(self, requestsActivation: .notificationClick)
  }

  /// The site's notification question on Dew's card; with no delegate (or closed), dismissed.
  func ask(_ question: WebKitNotificationPermissionRequest) {
    guard !closed, let delegate else { question.respond(.dismiss, remember: false); return }
    notificationQuestions.append(question)
    delegate.browser(self, requestsPermission: question)
    notificationQuestions.removeAll { $0.isAnswered }
  }

  // MARK: Messages from the page's watcher

  fileprivate func received(_ message: WKScriptMessage) {
    guard !closed, let body = message.body as? String else { return }
    let frame = message.frameInfo
    let origin = Self.url(of: frame.securityOrigin)
    switch message.name {
    case WebKitPageScripts.drmHandler:
      delegate?.browser(self, didReceiveScriptMessage: ProtectedPlaybackReport.messageName, body: body, origin: origin ?? frame.request.url,
                        isMainFrame: frame.isMainFrame)
    case WebKitPageScripts.mediaHandler:
      guard let data = body.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Bool] else { return }
      // The main frame says what plays; a frame (a player in an iframe) can only add to it.
      var s = state
      let main = frame.isMainFrame
      s.hasVideo = (o["v"] ?? false) || (!main && s.hasVideo)
      s.hasProtectedVideo = (o["p"] ?? false) || (!main && s.hasProtectedVideo)
      s.isAudible = (o["a"] ?? false) || (!main && s.isAudible)
      set(s, [.media, .audio])
    case WebKitPageScripts.sessionHandler:
      guard let document = WebKitMediaSessions.document(in: body) else { return }
      sessionFrames[document] = frame
      guard sessions.apply(body, isMainFrame: frame.isMainFrame) else { return }
      var s = state
      s.mediaSession = sessions.current?.session
      set(s, .mediaSession)
    case WebKitPageScripts.editHandler:
      // Something typed into a field: a reload would lose it (the funnel's unsaved-input check).
      delegate?.browserUserDidEdit(self)
    case WebKitPageScripts.focusHandler:
      guard let data = body.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let key = o["f"] as? String, let editable = o["e"] as? Bool else { return }
      focusFrames[key] = frame
      if editable { editableFrames.insert(key) } else { editableFrames.remove(key) }
      setEditableFocused(!editableFrames.isEmpty)
    default: break
    }
  }

  private func setEditableFocused(_ focused: Bool) {
    var s = state
    s.isEditableFocused = focused
    set(s, .focus)
  }

  /// The web view took or gave up the keyboard (`DewWebView`): a click into the page makes its pane the focused one, as
  /// a Chromium page's does. Said every time, never only on a change: AppKit tells a view taken out of its window (a
  /// page switched away, moved to another pane) nothing as the window takes the keyboard back, so a remembered "has it"
  /// would swallow the next click's.
  fileprivate func keyboardFocusChanged(_ focused: Bool) {
    guard !closed else { return }
    delegate?.browser(self, didChangeFocus: focused)
  }

  /// A frame's origin as a URL, nil for an opaque one (a sandboxed frame's, a `data:` document's), whose protocol is
  /// empty. `URLComponents` traps on a scheme that isn't one (RFC 3986: a letter, then letters, digits, `+`, `-`, `.`)
  /// and on a negative port, so neither is handed to it.
  static func url(of origin: WKSecurityOrigin) -> URL? {
    let scheme = origin.protocol
    guard let first = scheme.unicodeScalars.first, first.isASCII, CharacterSet.letters.contains(first),
          scheme.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "+-.".unicodeScalars.contains($0)) })
    else { return nil }
    var c = URLComponents()
    c.scheme = scheme
    c.host = origin.host
    if origin.port > 0 { c.port = origin.port }
    return c.url
  }

  /// The view shows once its first document drew (two animation frames after the commit). When that can't be known
  /// (the script failed: the document went, or no world; or it timed out with no frame drawn), it shows anyway, and the page an engine switch left stays
  /// until its backstop (`TabRuntime.engineSwitchCoverLimit`) or the next document's draw: only a document that drew
  /// counts as painted, and only for itself.
  private func showWhenPainted() {
    guard !painted else { return }
    commits &+= 1
    let document = commits
    Task { @MainActor [weak self] in
      guard let self else { return }
      let started = Date()
      let drew: Bool
      do {
        // `false` is the script's 1.5 s timeout: no frame drew, so it isn't a draw.
        let result = try await self.webView.callAsyncJavaScript(WebKitPageScripts.twoFrames, arguments: [:], in: nil, contentWorld: WebKitPageScripts.world)
        drew = (result as? Bool) == true
      } catch {
        drew = false
      }
      guard !self.closed else { return }
      self.paintChecks = Array((self.paintChecks + [(drew, Int(Date().timeIntervalSince(started) * 1000))]).suffix(8))
      self.webView.alphaValue = 1
      self.paintAnswered = true
      self.revealIfUncovered()
      guard drew, document == self.commits else { return }
      self.painted = true
      guard self.state.awaitsFirstDraw else { return }
      var s = self.state
      s.awaitsFirstDraw = false
      self.set(s, .content)
    }
  }

  /// The page takes clicks, keys and accessibility only once it really shows: its paint check answered and the page an
  /// engine switch is leaving (`TabRuntime.switchEngine`'s cover, inside `view`) is gone, never from the paint answer
  /// alone (a failed check while the cover is up waits for the cover's backstop). An explicit `focusContent` made
  /// before then gets the keyboard now; an automatic one only if nobody moved the keyboard since (`RevealFocus`).
  fileprivate func revealIfUncovered(removing leaving: NSView? = nil) {
    guard paintAnswered, !webView.revealed, !closed else { return }
    guard !view.subviews.contains(where: { $0 !== webView && $0 !== leaving }) else { return }
    webView.revealed = true
    if let ask = focusAtReveal, let window = webView.window {
      switch ask {
      case .explicit: window.makeFirstResponder(webView)
      case .unlessMoved(let from):
        let now = window.firstResponder
        if now == nil || now === window || now.map(ObjectIdentifier.init) == from { window.makeFirstResponder(webView) }
      }
    }
    focusAtReveal = nil
  }

  // MARK: Downloads the page starts

  /// Chrome's limit on downloads the page starts by itself (`AutomaticDownloadLimit`), for the site of its document.
  private var downloadLimit = AutomaticDownloadLimit()
  private var downloadLimitHost: String?
  /// Dew's "Download multiple files" question while it's up: downloads started meanwhile wait for its answer too.
  private var downloadQuestion: WebKitDownloadsQuestion?

  /// The page's document now: WebKit's own committed address (`_committedURL`, private): set at a commit and moved only
  /// by an in-page change (`pushState`, `replaceState`, a fragment, a Back within the document). Neither `url` nor the
  /// back-forward list's current entry: WebKit moves both to where a load or a Back is going before it commits, so a
  /// download meanwhile, or an in-page change then, would name the page being gone to. Where this macOS's WebKit hasn't
  /// it, the last commit's (`documentURL`).
  var committedURL: URL? {
    (webView.responds(to: Self.committedURLSelector) ? webView.value(forKey: "_committedURL") as? URL : nil) ?? state.documentURL
  }
  private static let committedURLSelector = NSSelectorFromString("_committedURL")

  /// A click or key press on the page (`DewWebView`): it may start one more download.
  fileprivate func userInteracted() { downloadLimit.userInteracted() }

  /// Whether a download the page started may go on, asking Dew's question where Chrome's limit would. The site's kept
  /// answer (Remember for this site) is the engine's, for this run.
  func mayStartDownload() async -> Bool {
    guard !closed else { return false }
    let host = committedURL?.host?.lowercased()
    if host != downloadLimitHost {
      downloadLimitHost = host
      downloadLimit.leftSite()
    }
    let remembered = host.flatMap { engine?.rememberedAutomaticDownloads(host: $0, profile: profile) }
    switch downloadLimit.downloadStarting(remembered: remembered) {
    case .allow: return true
    case .refuse: return false
    case .ask: break
    }
    if let asking = downloadQuestion { return await asking.answer() }
    let question = WebKitDownloadsQuestion(origin: committedURL)
    downloadQuestion = question
    question.onAnswer = { [weak self] decision, remember in
      guard let self else { return }
      self.downloadQuestion = nil
      let allow: Bool? = decision == .allow ? true : decision == .deny ? false : nil
      // The page may have gone to another site meanwhile: the answer is the asking site's.
      if host == self.downloadLimitHost { self.downloadLimit.answered(allow: allow) }
      if remember, let allow, let host { self.engine?.rememberAutomaticDownloads(allow, host: host, profile: self.profile) }
    }
    if let delegate { delegate.browser(self, requestsPermission: question) } else { question.respond(.deny, remember: false) }
    return await question.answer()
  }

  // MARK: Errors

  /// A WebKit (NSURL) error as Chromium's net error the error page knows.
  static func loadError(_ error: Error, url: URL?, isPost: Bool) -> LoadError? {
    let e = error as NSError
    if e.domain == NSURLErrorDomain, e.code == NSURLErrorCancelled { return nil }
    // "Frame load interrupted" (a navigation the policy canceled or handed to the app) and a plug-in's handling.
    if e.domain == "WebKitErrorDomain", [102, 204].contains(e.code) { return nil }
    let net: (Int, String)
    switch (e.domain, e.code) {
    case (NSURLErrorDomain, NSURLErrorCannotFindHost), (NSURLErrorDomain, NSURLErrorDNSLookupFailed): net = (-105, "ERR_NAME_NOT_RESOLVED")
    case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet): net = (-106, "ERR_INTERNET_DISCONNECTED")
    case (NSURLErrorDomain, NSURLErrorTimedOut): net = (-118, "ERR_CONNECTION_TIMED_OUT")
    case (NSURLErrorDomain, NSURLErrorCannotConnectToHost): net = (-102, "ERR_CONNECTION_REFUSED")
    case (NSURLErrorDomain, NSURLErrorNetworkConnectionLost): net = (-101, "ERR_CONNECTION_RESET")
    case (NSURLErrorDomain, NSURLErrorSecureConnectionFailed): net = (-107, "ERR_SSL_PROTOCOL_ERROR")
    case (NSURLErrorDomain, NSURLErrorServerCertificateUntrusted), (NSURLErrorDomain, NSURLErrorServerCertificateHasUnknownRoot):
      net = (-202, "ERR_CERT_AUTHORITY_INVALID")
    case (NSURLErrorDomain, NSURLErrorServerCertificateHasBadDate), (NSURLErrorDomain, NSURLErrorServerCertificateNotYetValid):
      net = (-201, "ERR_CERT_DATE_INVALID")
    case (NSURLErrorDomain, NSURLErrorBadURL), (NSURLErrorDomain, NSURLErrorUnsupportedURL): net = (-300, "ERR_INVALID_URL")
    default: net = (-2, "ERR_FAILED")
    }
    return LoadError(code: net.0, description: net.1, failedURL: url, isPost: isPost)
  }

  private var pendingIsPost = false

  /// The address of the certificate warning shown, while it shows (Chrome's committed interstitial): the load never
  /// committed, so the page that was there is still under it. The address bar says the warning's address, Back leaves the
  /// warning for that page (`leaveCertificateWarning`), reload asks for the address again, and nothing is forward.
  private var certificateWarningURL: URL?

  /// The history entry a load goes to (Back, Forward, the history menu's, a reload's own), or nil for a new navigation.
  /// Only noted on the way: it's read only when the load fails on a certificate (`didFailProvisionalNavigation` →
  /// `certificateError`), whose warning keeps it (`warningHistoryItem`): the failed load never committed, but the
  /// warning stands for that entry, as Chrome commits its interstitial there. The entry, not an offset: where it sits
  /// is found at each use (`position(of:)`), whatever WebKit makes its current entry after the failure. Everything
  /// that reads `warningHistoryItem` runs only while a warning shows (`certificateWarningURL`).
  var pendingHistoryItem: WKBackForwardListItem?
  private var warningHistoryItem: WKBackForwardListItem?

  /// Where `item` is in the history now, as an offset from its current entry; nil when it's gone from it.
  private func position(of item: WKBackForwardListItem) -> Int? {
    let list = webView.backForwardList
    if item === list.currentItem { return 0 }
    if let i = list.backList.lastIndex(where: { $0 === item }) { return i - list.backList.count }
    if let i = list.forwardList.firstIndex(where: { $0 === item }) { return i + 1 }
    return nil
  }

  /// The warning's place, as an offset from WebKit's current entry: its entry's, or (a new navigation's, or one whose
  /// entry is gone) right after the current one, with nothing after it.
  private var warningPlace: (offset: Int, newEntry: Bool) {
    if let item = warningHistoryItem, let offset = position(of: item) { return (offset, false) }
    return (1, true)
  }

  /// The entry `offset` from the warning's place, as an offset from WebKit's current entry (0: the page under it), if
  /// there is one.
  private func warningHistoryTarget(_ offset: Int) -> Int? {
    let place = warningPlace
    let target = place.offset + offset
    if offset == 0 || place.newEntry && target > 0 { return nil }
    if target == 0 { return hasPageUnderWarning ? 0 : nil }
    return webView.backForwardList.item(at: target) != nil ? target : nil
  }

  /// A load of the warning's own entry again (reload, Continue anyway): the warning stays until it commits or fails.
  private var repeatsWarningLoad = false
  /// A try of the failed load under way (`retryFailedLoad`): its start keeps the error, so the card stays.
  private var failedLoadRetry = WebKitFailedLoadRetry()

  /// The warning's load again: its history entry (reloaded when it's the current one), or its address as a new
  /// navigation.
  func repeatWarningLoad(_ url: URL, item: WKBackForwardListItem?) {
    repeatsWarningLoad = true
    guard let item, position(of: item) != nil else { load(url); return }
    pendingHistoryItem = item
    if item === webView.backForwardList.currentItem { webView.reload() } else { webView.go(to: item) }
  }

  /// The page under a warning is still running (the load never committed): it's hidden, takes no keys and plays
  /// nothing while a warning covers it, as Chrome's interstitial replaces the page, so another site's page never shows
  /// with the warning's address (a mini-window, Peek or pop-up draws the warning over the view; a pane replaces it).
  /// Left by navigating, it stays hidden until the next page commits.
  private var pageUnderWarningCovered = false

  private func coverPageUnderWarning() {
    guard hasPageUnderWarning, !pageUnderWarningCovered else { return }
    pageUnderWarningCovered = true
    if let window = webView.window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: webView) {
      window.makeFirstResponder(nil)
    }
    webView.isHidden = true
    webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
  }

  private func uncoverPageUnderWarning() {
    guard pageUnderWarningCovered else { return }
    pageUnderWarningCovered = false
    webView.isHidden = false
    webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
  }

  /// A page was there under the warning (not a first load).
  private var hasPageUnderWarning: Bool { state.documentURL.map { $0.absoluteString != "about:blank" } ?? false }

  /// The failed load is the warning, at its address.
  private func showCertificateWarning(_ error: Error, url: URL?, item: WKBackForwardListItem?) {
    failed(error, keepsWarning: true)
    certificateWarningURL = url
    warningHistoryItem = item
    coverPageUnderWarning()
    refresh([.url, .title, .navigation])
  }

  /// Back over a certificate warning: it goes (with a load of its address still under way), and the page that was
  /// there shows as it was.
  private func leaveCertificateWarning() {
    certificateWarningURL = nil
    warningHistoryItem = nil
    uncoverPageUnderWarning()
    if webView.isLoading { webView.stopLoading() }
    var s = state
    s.lastError = nil
    s.isLoading = webView.isLoading
    s.navigationPendingSince = nil
    s.pendingNavigationURL = nil
    set(s, [.loading, .content])
    refresh([.url, .title, .navigation])
    delegate?.browserDidCancelMainFrameNavigation(self)
  }

  /// `keepsWarning`: a certificate warning shows again (`showCertificateWarning`): the page under it stays covered.
  private func failed(_ error: Error, keepsWarning: Bool = false) {
    provisional = false
    failedLoadRetry.ended()
    pendingHistoryItem = nil
    if !keepsWarning {
      certificateWarningURL = nil
      warningHistoryItem = nil
      uncoverPageUnderWarning()
    }
    let url = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? state.pendingNavigationURL ?? state.url
    var s = state
    s.isLoading = webView.isLoading
    s.navigationPendingSince = nil
    s.pendingNavigationURL = nil
    if let loadError = Self.loadError(error, url: url, isPost: pendingIsPost) {
      s.lastError = loadError
      s.loadFailureCount += 1
      set(s, [.loading, .content])
    } else {
      set(s, [.loading, .content])
      delegate?.browserDidCancelMainFrameNavigation(self)
    }
  }
}

// MARK: Navigation delegate

extension WebKitBrowserHandle: WKNavigationDelegate {
  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
    guard let url = navigationAction.request.url, let delegate else { return .allow }
    if Self.isSideButtonLink(navigationAction) { return .cancel }
    if navigationAction.targetFrame?.isMainFrame == true {
      failedLoadRetry.decided(url)  // another address than the try's: the try is over (it may never have started)
      switch navigationAction.navigationType {
      case .backForward where pendingHistoryItem?.url != url:
        // One Dew didn't start (a swipe, the page's own history.back()): the entry it goes to.
        let list = webView.backForwardList
        pendingHistoryItem = list.backItem?.url == url ? list.backItem : list.forwardItem?.url == url ? list.forwardItem : nil
      case .backForward: break
      case .reload: pendingHistoryItem = webView.backForwardList.currentItem
      case .other where provisional: break  // a redirect of the load under way: still its step
      default: pendingHistoryItem = nil  // a new navigation (a link, a form, the page's own)
      }
    }
    // `<a download>`, a blob: or data: export, a ⌥-click: saved, the page stays (a download, not a navigation: no
    // link rule or routing asks about it). A page that never downloads refuses it as it starts (`WebKitDownload`).
    let flags = navigationAction.modifierFlags
    if WebKitDownloadPolicy.actionSaves(shouldPerformDownload: navigationAction.shouldPerformDownload,
                                        isLinkClick: navigationAction.navigationType == .linkActivated, button: navigationAction.buttonNumber,
                                        option: flags.contains(.option), command: flags.contains(.command), shift: flags.contains(.shift),
                                        control: flags.contains(.control)) {
      return .download
    }
    if opensLinkClickElsewhere(navigationAction, url: url) { return .cancel }
    if engine?.shouldBlockExtensionNavigation(url: url, documentURL: state.documentURL, profile: profile) == true {
      return .cancel
    }
    if navigationAction.targetFrame?.isMainFrame == true, swapWebViewIfNeeded(for: url) {
      provisional = false
      pendingHistoryItem = nil
      webView.load(URLRequest(url: url))
      return .cancel
    }
    let transition: String
    switch navigationAction.navigationType {
    case .linkActivated: transition = "link"
    case .formSubmitted, .formResubmitted: transition = "form_submit"
    case .backForward: transition = "back_forward"
    case .reload: transition = "reload"
    case .other: transition = navigationAction.targetFrame?.isMainFrame == false ? "auto_subframe" : "link"
    @unknown default: transition = "link"
    }
    let request = navigationAction.request
    let isMain = navigationAction.targetFrame?.isMainFrame ?? true
    // WebKit asks again for a server redirect of the load under way (as `.other`): it's that load's redirect.
    let isRedirect = isMain && provisional && navigationAction.navigationType == .other
    let navigation = NavigationRequest(url: url, isMainFrame: isMain, userGesture: navigationAction.navigationType == .linkActivated,
                                       isRedirect: isRedirect, transition: transition, method: request.httpMethod?.uppercased() ?? "GET",
                                       hasBody: request.httpBody != nil || request.httpBodyStream != nil)
    if isMain { pendingIsPost = navigation.method == "POST" }
    switch delegate.browser(self, decidePolicyFor: navigation) {
    case .allow:
      // Another app's link (mailto:, zoommtg:): WebKit can't show it; the app asks and opens it.
      if WebKitLinkSchemes.opensAnotherApp(url) {
        openInAnotherApp(url, from: navigationAction.sourceFrame, userGesture: Self.isUserInitiated(navigationAction))
        return .cancel
      }
      // Its origin's notification permission, in WebKit before the document exists.
      WebKitNotifications.shared.navigating(to: url, profile: profile)
      return .allow
    case .cancel, .handledByApp: return .cancel
    }
  }

  /// A link WebKit activates on a mouse's Back or Forward side button (its button number is the pressed-buttons mask:
  /// 8 Back, 16 Forward): Chromium follows no link on those, so it neither loads here nor opens elsewhere. In Dew's
  /// windows the press never reaches WebKit (`MouseSideButtons` keeps it and moves the page); this covers the others.
  static func isSideButtonLink(_ action: WKNavigationAction) -> Bool {
    // Pointer action: mouse-back-forward
    action.navigationType == .linkActivated && MouseSideButton(pressedButtons: action.buttonNumber) != nil
  }

  /// A link clicked with ⌘, ⇧ or the middle button: WebKit asks it as a navigation (of this page, or a new one for
  /// target=_blank) and leaves where it opens to the app. Where it goes is Chromium's (`OpenDisposition.forLinkClick`),
  /// asked of the delegate as a page the page opens (`willOpen`). It has no `window.opener`, so the delegate opens it
  /// as a page of its own (`opensLinkInNewPage`: its engine by routing); a delegate that doesn't leaves it to navigate
  /// this page, as before. True: it isn't this page's navigation (opened elsewhere, or refused).
  private func opensLinkClickElsewhere(_ action: WKNavigationAction, url: URL) -> Bool {
    // Pointer action: link-command-click, link-shift-click, link-peek
    // WebKit's button number is the pressed-buttons mask (`NSEvent.pressedMouseButtons`): 1 left, 2 right, 4 middle.
    guard action.navigationType == .linkActivated, ["http", "https", "file"].contains(url.scheme?.lowercased() ?? ""),
          let disposition = OpenDisposition.forLinkClick(modifiers: action.modifierFlags, middleButton: action.buttonNumber == 4),
          let delegate else { return false }
    switch delegate.browser(self, willOpen: url, disposition: disposition, features: PopupFeatures(), userGesture: true) {
    case .handled, .block: return true
    case .allow: break
    }
    return delegate.browser(self, opensLinkInNewPage: url, disposition: disposition)
  }

  /// An attachment, or what WebKit can't show, saves as on a Chromium page (`WebKitDownloadPolicy.response`).
  func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
    let response = navigationResponse.response
    let http = response as? HTTPURLResponse
    switch WebKitDownloadPolicy.response(canShowMIMEType: navigationResponse.canShowMIMEType, mimeType: response.mimeType,
                                         contentDisposition: http?.value(forHTTPHeaderField: "Content-Disposition"), statusCode: http?.statusCode) {
    case .show: return .allow
    case .download: return .download
    case .cancel: return .cancel
    }
  }

  func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
    engine?.adopt(download, from: self)
  }

  func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
    // The page stays where it was, as a Chromium page does, before the download is reported (WebKit's `url` still says
    // the load's address until its provisional load ends). A new page with no document yet is the download's.
    if navigationResponse.isForMainFrame, let document = committedURL, state.url != document {
      var s = state
      s.url = document
      set(s, .url)
    }
    engine?.adopt(download, from: self)
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    provisional = true
    loadGeneration &+= 1
    var s = state
    s.isLoading = true
    s.navigationPendingSince = s.navigationPendingSince ?? Date()
    s.pendingNavigationURL = webView.url
    // The last load's error card goes as the next load starts, as on a Chromium page (`clearError`), a certificate
    // warning's with it, unless the load is of the warning's own address (reload, Continue anyway): the warning stays
    // until it commits or fails, since the page under it isn't the one shown. A try of the failed load
    // (`retryFailedLoad`) keeps its card the same way.
    // (The page under a warning left this way stays hidden until the next page commits.)
    let isRetry = failedLoadRetry.started()
    if !repeatsWarningLoad && !isRetry {
      s.lastError = nil
      certificateWarningURL = nil
      warningHistoryItem = nil
    }
    repeatsWarningLoad = false
    set(s, [.loading, .content])
  }

  func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
    var s = state
    s.pendingNavigationURL = webView.url
    state = s
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    provisional = false
    var s = state
    // The first document stays hidden (the page's color shows) until it drew; an engine switch keeps the old page
    // on screen until then.
    s.awaitsFirstDraw = !painted
    certificateWarningURL = nil
    warningHistoryItem = nil
    pendingHistoryItem = nil
    failedLoadRetry.ended()
    uncoverPageUnderWarning()
    s.url = webView.url
    s.documentURL = webView.url
    s.lastError = nil
    s.navigationPendingSince = nil
    s.pendingNavigationURL = nil
    s.mainContentLoadedAt = nil
    s.hasVideo = false
    s.hasProtectedVideo = false
    s.isAudible = false
    s.isCrashed = false
    // The old document's sessions, its frames' too, went with it.
    sessions.reset()
    sessionFrames.removeAll()
    s.mediaSession = nil
    // A main-frame commit: the documents that had a field focused are gone (one back from the cache says so again).
    editableFrames.removeAll()
    focusFrames.removeAll()
    s.isEditableFocused = false
    // A new document starts unmuted (as a Chromium page's filter script does); the app sends the mute again.
    notificationsMuted = false
    notificationQuestions.removeAll { $0.isAnswered }
    set(s, [.url, .loading, .content, .media, .crash, .mediaSession, .focus])
    delegate?.browserDidStartMainDocument(self)
    showWhenPainted()
    engine?.observeWebKitToken(webView)
    engine?.visitsChanged()
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    var s = state
    s.isLoading = webView.isLoading
    s.progress = 1
    s.mainContentLoadedAt = Date()
    set(s, [.loading, .content])
    refresh(.all)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    let url = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? state.pendingNavigationURL
    // A certificate error asks first (as a Chromium page's): no shows the warning at its address.
    let item = pendingHistoryItem
    if certificateError(error, url: url, item: item,
                        show: { [weak self] in self?.showCertificateWarning(error, url: url, item: item) }) {
      provisional = false
      var s = state
      s.isLoading = webView.isLoading
      s.navigationPendingSince = nil
      set(s, [.loading, .content])
      return
    }
    failed(error)
  }

  func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
               completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
      let (disposition, credential) = serverTrust(challenge)
      completionHandler(disposition, credential)
      return
    }
    Task { @MainActor in
      let (disposition, credential) = await self.challenge(challenge)
      completionHandler(disposition, credential)
    }
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    var s = state
    s.isCrashed = true
    s.isLoading = false
    editableFrames.removeAll()
    focusFrames.removeAll()
    s.isEditableFocused = false
    set(s, [.crash, .loading, .focus])
    delegate?.browser(self, renderProcessTerminated: "crashed")
  }
}

// MARK: Picture in Picture

extension WebKitBrowserHandle {
  /// WebKit's private UI delegate call (`WKUIDelegatePrivate`, macOS 10.13 on): a video of the page, in any frame, went
  /// into Picture in Picture or came back, whoever asked (Dew's toggle, the page's own button, WebKit's controls).
  @objc(_webView:hasVideoInPictureInPictureDidChange:)
  func webView(_ webView: WKWebView, hasVideoInPictureInPictureDidChange inPictureInPicture: Bool) {
    guard !closed, state.isInPictureInPicture != inPictureInPicture else { return }
    var s = state
    s.isInPictureInPicture = inPictureInPicture
    set(s, .media)
  }
}

// MARK: UI delegate

extension WebKitBrowserHandle: WKUIDelegate {
  /// A popup or `target=_blank`: asked of the delegate as a Chromium page's; allowed, the child is made from WebKit's
  /// configuration (it keeps `window.opener` and this page's store) and handed over on the next turn.
  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction,
               windowFeatures: WKWindowFeatures) -> WKWebView? {
    guard let delegate, let engine, !Self.isSideButtonLink(navigationAction) else { return nil }
    let features = PopupFeatures(x: windowFeatures.x?.intValue, y: windowFeatures.y?.intValue, width: windowFeatures.width?.intValue,
                                 height: windowFeatures.height?.intValue, isPopup: windowFeatures.width != nil || windowFeatures.height != nil)
    let disposition: OpenDisposition = features.isPopup ? .newPopup : .newForegroundTab
    let gesture = navigationAction.navigationType == .linkActivated
    switch delegate.browser(self, willOpen: navigationAction.request.url, disposition: disposition, features: features, userGesture: gesture) {
    case .handled, .block: return nil
    case .allow: break
    }
    let child = engine.makePage(configuration: configuration,
                                config: BrowserConfig(initialURL: nil, profile: profile), opener: self)
    // Held here until Dew adopts it (the engine keeps its pages weakly); closed when its opener went meanwhile.
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, !self.closed, let delegate = self.delegate else { child.close(force: true); return }
        delegate.browser(self, didOpenChild: child, disposition: disposition, features: features)
      }
    }
    return child.webView
  }

  func webViewDidClose(_ webView: WKWebView) { delegate?.browserDidRequestClose(self) }

  func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
    _ = await dialog(.alert, message: message, frame: frame)
  }

  func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
    await dialog(.confirm, message: message, frame: frame).accept
  }

  func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
               initiatedByFrame frame: WKFrameInfo) async -> String? {
    let answer = await dialog(.prompt, message: prompt, defaultText: defaultText ?? "", frame: frame)
    return answer.accept ? answer.text ?? "" : nil
  }

  /// Dew's dialog for the page's alert / confirm / prompt; without one (the delegate declines), the page's call is
  /// answered as dismissed.
  private func dialog(_ kind: JSDialogKind, message: String, defaultText: String = "", frame: WKFrameInfo) async -> (accept: Bool, text: String?) {
    let answer = await withCheckedContinuation { continuation in
      let request = WebKitJSDialog(kind: kind, origin: Self.url(of: frame.securityOrigin), message: message, defaultPrompt: defaultText,
                                   continuation: continuation)
      guard !closed else { request.respond(accept: false, text: nil); return }
      dialogs.append(request)
      if delegate?.browser(self, requestsJSDialog: request) != true { request.respond(accept: kind == .alert, text: nil) }
    }
    dialogs.removeAll { $0.isAnswered }
    return answer
  }

  /// A site's `Notification.requestPermission()` (WebKit's private UI-delegate call; WebKit asks only with a user
  /// gesture).
  @objc(_webView:requestNotificationPermissionForSecurityOrigin:decisionHandler:)
  func webView(_ webView: WKWebView, requestNotificationPermissionFor origin: WKSecurityOrigin, decisionHandler: @escaping (Bool) -> Void) {
    WebKitNotifications.shared.requestPermission(from: self, origin: Self.url(of: origin), decide: decisionHandler)
  }

  /// A service worker's `client.focus()` for this page (from its `notificationclick`): the page shows.
  @objc(_focusWebViewFromServiceWorker:)
  func focusFromServiceWorker(_ webView: WKWebView) {
    guard !closed else { return }
    delegate?.browser(self, requestsActivation: .notificationClick)
  }

  func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
               type: WKMediaCaptureType) async -> WKPermissionDecision {
    await mediaCapturePermission(type)
  }

  func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
    await fileChooser(parameters)
  }

  /// The context menu's Download Linked File, Download Image and Download Video (WebKit's private UI delegate call:
  /// without it WebKit's download has no delegate and never starts).
  @objc(_webView:contextMenuDidCreateDownload:)
  func webView(_ webView: WKWebView, contextMenuDidCreateDownload download: WKDownload) {
    engine?.adopt(download, from: self, startedByPage: false)
  }

  /// The PDF viewer's save button (WebKit's private UI delegate call): its data saves as a download.
  @objc(_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:)
  func webView(_ webView: WKWebView, saveDataToFile data: Data, suggestedFilename: String, mimeType: String, originatingURL url: URL?) {
    engine?.save(data, suggestedFilename: suggestedFilename, mimeType: mimeType, url: url, from: self)
  }
}

/// The page's view, holding its web view and, during an engine switch to it, the page being left on top
/// (`TabRuntime.switchEngine`): when that goes, the page may show (`WebKitBrowserHandle.revealIfUncovered`).
@MainActor
final class WebKitPageContainer: NSView {
  weak var page: WebKitBrowserHandle?
  override func willRemoveSubview(_ subview: NSView) {
    super.willRemoveSubview(subview)
    page?.revealIfUncovered(removing: subview)
  }
}

/// The page's web view: its context menu gets the app's items for the page (`BrowserHandleDelegate.contextMenuActionsFor`,
/// as a Chromium page's), after WebKit's own; on a selection, Dew's "Search <engine> for" in place of WebKit's "Search
/// With <engine>" (which hands the words to macOS's Services: Safari's engine, in the default browser).
@MainActor
final class DewWebView: WKWebView {
  weak var page: WebKitBrowserHandle?
  /// It shows (`WebKitBrowserHandle.showWhenPainted`). Until then, transparent, it takes no click, no keyboard and no
  /// accessibility query: what shows is its color, or the page an engine switch is leaving.
  var revealed = false

  override func hitTest(_ point: NSPoint) -> NSView? { revealed ? super.hitTest(point) : nil }
  // A person's click or key press on the page (`WebKitBrowserHandle.mayStartDownload`); WebKit handles the event as before.
  // Pointer action: none — counts a person's click for the page's download limit
  override func mouseDown(with event: NSEvent) { page?.userInteracted(); super.mouseDown(with: event) }
  // Pointer action: none — counts a person's click for the page's download limit
  override func rightMouseDown(with event: NSEvent) { page?.userInteracted(); super.rightMouseDown(with: event) }
  // Pointer action: none — counts a person's click for the page's download limit
  override func otherMouseDown(with event: NSEvent) { page?.userInteracted(); super.otherMouseDown(with: event) }
  override func keyDown(with event: NSEvent) { page?.userInteracted(); super.keyDown(with: event) }
  override var acceptsFirstResponder: Bool { revealed && super.acceptsFirstResponder }
  override func becomeFirstResponder() -> Bool {
    let took = revealed && super.becomeFirstResponder()
    if took { page?.keyboardFocusChanged(true) }
    return took
  }
  override func resignFirstResponder() -> Bool {
    let gave = super.resignFirstResponder()
    if gave { page?.keyboardFocusChanged(false) }
    return gave
  }
  override func isAccessibilityElement() -> Bool { revealed && super.isAccessibilityElement() }
  override func accessibilityChildren() -> [Any]? { revealed ? super.accessibilityChildren() : [] }
  override func accessibilityHitTest(_ point: NSPoint) -> Any? { revealed ? super.accessibilityHitTest(point) : nil }

  /// WebKit's own items for a link, an image, media, a field or a selection: the click wasn't on the page itself.
  static let targetItemNames: Set<String> = [
    "OpenLink", "OpenLinkInNewWindow", "DownloadLinkedFile", "CopyLink", "OpenImageInNewWindow", "DownloadImage", "CopyImage",
    "OpenMediaInNewWindow", "DownloadMediaFile", "CopyMediaLink", "Copy", "Cut", "Paste", "LookUp", "SearchWeb",
  ]

  /// The context menu a WebKit page shows now, if any (a test closes the menu it opened).
  nonisolated(unsafe) static weak var shownMenu: NSMenu?

  override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
    super.didCloseMenu(menu, with: event)
    if Self.shownMenu === menu { Self.shownMenu = nil }
  }

  override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
    super.willOpenMenu(menu, with: event)
    Self.shownMenu = menu
    guard let page, let delegate = page.delegate else { return }
    let point = convert(event.locationInWindow, from: nil)
    let at = CGPoint(x: point.x, y: isFlipped ? point.y : bounds.height - point.y)
    let extensionMenuItems = page.engine?.extensionMenuItems(for: page) ?? []
    // Dew's page items are for a right-click in the page itself (as on a Chromium page).
    let prefix = "WKMenuItemIdentifier"
    if menu.items.contains(where: { item in
      guard let id = item.identifier?.rawValue, id.hasPrefix(prefix) else { return false }
      return Self.targetItemNames.contains(String(id.dropFirst(prefix.count)))
    }) {
      replaceSearchWeb(in: menu, page: page, delegate: delegate, at: at)
      appendExtensionMenuItems(extensionMenuItems, to: menu)
      return
    }
    let context = ContextMenuContext(pageURL: url, point: at)
    let actions = delegate.browser(page, contextMenuActionsFor: context).filter { $0.placement == .top }
    if !actions.isEmpty {
      menu.addItem(.separator())
      for action in actions {
        if action.isSeparator { menu.addItem(.separator()); continue }
        menu.addItem(item(for: action, context: context))
      }
    }
    appendExtensionMenuItems(extensionMenuItems, to: menu)
  }

  private func appendExtensionMenuItems(_ items: [NSMenuItem], to menu: NSMenu) {
    guard !items.isEmpty else { return }
    menu.addItem(.separator())
    for item in items { menu.addItem(item) }
  }

  /// WebKit's "Search With <engine>" on a selection: Dew's selection items in its place once the selection reads, none
  /// when Dew offers none (`WebKitSearchWebItem`).
  private func replaceSearchWeb(in menu: NSMenu, page: WebKitBrowserHandle, delegate: any BrowserHandleDelegate, at point: CGPoint) {
    let pageURL = url
    func context(_ selection: String) -> ContextMenuContext { ContextMenuContext(selectionText: selection, pageURL: pageURL, point: point) }
    WebKitSearchWebItem.replace(in: menu, selection: { selectedText() },
                                items: { delegate.browser(page, contextMenuActionsFor: context($0)) },
                                make: { item(for: $0, context: context($1)) })
  }

  /// The page's selected words, as WebKit hands them to a Service (`NSServicesMenuRequestor`'s
  /// `writeSelectionToPasteboard:types:`, which `WKWebView` answers from the page), through a pasteboard of its own.
  /// WebKit writes words only for its string type (the legacy `NSStringPboardType`), and empty data for any other it is
  /// asked for, so each type is asked for alone.
  func selectedText() -> String? {
    let selector = NSSelectorFromString("writeSelectionToPasteboard:types:")
    guard responds(to: selector) else { return nil }
    typealias Write = @convention(c) (AnyObject, Selector, NSPasteboard, NSArray) -> Bool
    let write = unsafeBitCast(method(for: selector), to: Write.self)
    for type in [NSPasteboard.PasteboardType("NSStringPboardType"), .string] {
      let pasteboard = NSPasteboard.withUniqueName()
      defer { pasteboard.releaseGlobally() }
      if write(self, selector, pasteboard, [type] as NSArray), let text = pasteboard.string(forType: type) ?? pasteboard.string(forType: .string),
         !text.isEmpty {
        return text
      }
    }
    return nil
  }

  private func item(for action: ContextMenuAction, context: ContextMenuContext) -> NSMenuItem {
    let item = NSMenuItem(title: action.title, action: #selector(pick(_:)), keyEquivalent: "")
    item.target = self
    item.representedObject = MenuPick(id: action.id, context: context)
    return item
  }

  @objc private func pick(_ item: NSMenuItem) {
    guard let page, let pick = item.representedObject as? MenuPick else { return }
    page.delegate?.browser(page, didSelectContextMenuAction: pick.id, context: pick.context)
  }

  private final class MenuPick: NSObject {
    let id: String
    let context: ContextMenuContext
    init(id: String, context: ContextMenuContext) { self.id = id; self.context = context }
  }
}

/// The page's dialog, answered once (`JSDialogRequest`).
@MainActor
final class WebKitJSDialog: JSDialogRequest {
  let kind: JSDialogKind
  let origin: URL?
  let message: String
  let defaultPrompt: String
  var onEngineCancel: (@MainActor () -> Void)?
  private var continuation: CheckedContinuation<(accept: Bool, text: String?), Never>?

  init(kind: JSDialogKind, origin: URL?, message: String, defaultPrompt: String,
       continuation: CheckedContinuation<(accept: Bool, text: String?), Never>) {
    self.kind = kind; self.origin = origin; self.message = message; self.defaultPrompt = defaultPrompt; self.continuation = continuation
  }

  var isAnswered: Bool { continuation == nil }

  func respond(accept: Bool, text: String?) {
    continuation?.resume(returning: (accept, text))
    continuation = nil
  }
}

/// Dew's "Download multiple files" question for a WebKit page (`WebKitBrowserHandle.mayStartDownload`), answered once:
/// every download waiting on it hears the answer.
@MainActor
final class WebKitDownloadsQuestion: PermissionRequest {
  let origin: URL?
  var kinds: Set<PermissionKind> { [.multipleDownloads] }
  var onAnswer: (@MainActor (PermissionDecision, Bool) -> Void)?
  private var allowed: Bool?
  private var waiting: [CheckedContinuation<Bool, Never>] = []

  init(origin: URL?) { self.origin = origin }

  func respond(_ decision: PermissionDecision, remember: Bool) {
    guard allowed == nil else { return }
    let allow = decision == .allow
    allowed = allow
    onAnswer?(decision, remember)
    onAnswer = nil
    for continuation in waiting { continuation.resume(returning: allow) }
    waiting.removeAll()
  }

  func answer() async -> Bool {
    if let allowed { return allowed }
    return await withCheckedContinuation { waiting.append($0) }
  }
}

/// The content world's message handlers, held weakly (the content controller keeps its handlers).
@MainActor
final class WebKitMessageProxy: NSObject, WKScriptMessageHandler {
  weak var page: WebKitBrowserHandle?
  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    page?.received(message)
  }
}
