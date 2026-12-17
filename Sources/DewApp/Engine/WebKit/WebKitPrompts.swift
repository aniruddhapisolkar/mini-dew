import AppKit
import AVFoundation
import CoreGraphics
import DewCore
import WebKit

// A WebKit page's prompts (WebKit routing), asked through the engine-neutral contract a Chromium page's use, so the same
// cards come up and the same site settings answer them (`WebKitSiteDecisions`):
// - location: WebKit's private UI-delegate call (the only way WKWebView on macOS grants it) → `requestsPermission`;
// - camera, microphone: `decideMediaCapturePermissionsFor` → the site's row (`answersMediaCaptureFromSiteSettings`),
//   then `requestsMediaCapture`, then macOS (as `CEFMediaCaptureRequest`: the System Settings guide when it's off);
// - screen sharing: WebKit's private display-capture call → `requestsMediaCapture` (asked every time), after Screen
//   Recording;
// - file uploads: `runOpenPanelWith` → `requestsFileChooser`;
// - HTTP sign-in: the authentication challenge → `requestsHTTPAuth`;
// - certificate errors: the failed load → `requestsCertificateDecision`, then the host's certificate let through for
//   this run (the challenge) and the page loaded again;
// - another app's link: `decidePolicyFor` → `requestsExternalProtocol` (`WebKitBrowserHandle`).
// Notifications: `WebKitNotifications` (WebKit's private notification calls, Dew's card, posted by Dew).
// Every question still open when the page closes is answered no (`waitingPrompts`), and an answer comes once.

extension WebKitBrowserHandle {
  /// The site of the page's committed top-level document: what its prompts name and their answers are kept for (Chrome's
  /// key for a frame's delegated permissions too). Never the address being loaded: while a load is under way WebKit's
  /// `url` (and the request's own origin) is already the next address, but the page asking is still the committed one.
  /// Nil before a document committed, or for one without a site (about:blank).
  var promptSite: URL? { WebKitSiteDecisions.origin(of: state.documentURL) }

  /// Waits for `start`'s question to be answered once, or for the page to close (`ifClosed`). `start` returns what takes
  /// the question back when the page closes first.
  func answer<T: Sendable>(ifClosed: T, _ start: (_ answer: @escaping @MainActor (T) -> Void) -> (@MainActor () -> Void)?) async -> T {
    guard !closed else { return ifClosed }
    return await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
      let id = UUID()
      let once = WebKitOnce()
      let finish: @MainActor (T) -> Void = { [weak self] value in
        guard once.take() else { return }
        self?.waitingPrompts[id] = nil
        continuation.resume(returning: value)
      }
      let withdraw = start(finish)
      if once.isTaken { return }
      waitingPrompts[id] = {
        withdraw?()
        finish(ifClosed)
      }
    }
  }

  // MARK: Location

  /// WebKit's private call for `navigator.geolocation` (no public one on macOS; without it the page's request never
  /// answers).
  @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
  func webKitRequestGeolocation(_ webView: WKWebView, origin: WKSecurityOrigin, frame: WKFrameInfo,
                                decisionHandler: @escaping (WKPermissionDecision) -> Void) {
    Task { @MainActor in
      decisionHandler(await self.sitePermission(.geolocation) ? .grant : .deny)
    }
  }

  /// A site permission (location): the site's settings answer it, else the person (`requestsPermission`), whose answer
  /// is kept as Chrome keeps it (`WebKitSiteDecisions.record`).
  func sitePermission(_ kind: PermissionKind) async -> Bool {
    guard let setting = ContentSettingKind(kind), let engine, let delegate, !closed else { return false }
    let decisions = engine.siteDecisions
    let site = promptSite
    if let site {
      switch decisions.value(setting, origin: site, profile: profile) {
      case .allow: return true
      case .block: return false
      case .ask, .default: break
      }
    }
    // Chrome grants location once (`canAllowOnce`); an unknown site's answer can't be kept.
    let canAllowOnce = kind == .geolocation && site != nil
    let (decision, remember) = await answer(ifClosed: (PermissionDecision.dismiss, false)) { answered in
      delegate.browser(self, requestsPermission: WebKitPermissionRequest(origin: site, kinds: [kind], canAllowOnce: canAllowOnce,
                                                                          answer: { answered(($0, $1)) }))
      return nil
    }
    if let site, decision != .dismiss {
      decisions.record([setting], origin: site, profile: profile, allowed: decision == .allow, remember: remember, canAllowOnce: canAllowOnce)
    }
    return decision == .allow
  }

  // MARK: Camera and microphone

  /// Camera / microphone, in the order a Chromium page's go: a Never for the site refuses, an Allow for all of it
  /// grants, the site's own Website settings row decides what it can, the person is asked the rest, and macOS last.
  func mediaCapturePermission(_ type: WKMediaCaptureType) async -> WKPermissionDecision {
    let kinds: Set<MediaCaptureKind>
    switch type {
    case .camera: kinds = [.camera]
    case .microphone: kinds = [.microphone]
    case .cameraAndMicrophone: kinds = [.camera, .microphone]
    @unknown default: return .deny
    }
    guard let engine, let delegate, !closed else { return .deny }
    let decisions = engine.siteDecisions
    let site = promptSite
    /// What is left to ask (nil: refused for the site).
    func undecided() -> Set<MediaCaptureKind>? {
      guard let site else { return kinds }
      var ask = Set<MediaCaptureKind>()
      for kind in kinds {
        switch decisions.value(ContentSettingKind(kind), origin: site, profile: profile) {
        case .block: return nil
        case .allow: break
        case .ask, .default: ask.insert(kind)
        }
      }
      return ask
    }
    let turnedOff = Self.turnedOff(kinds)
    // The site's own row first (it writes what it decides, then may answer).
    if site != nil {
      let row = WebKitMediaCaptureRequest(origin: site, site: site, kinds: kinds, macOSTurnedOff: turnedOff, canAllowOnce: true) { _, _ in }
      if delegate.browser(self, answersMediaCaptureFromSiteSettings: row), let answered = row.answered {
        guard kinds.isSubset(of: answered.0) else { return .deny }
        return await macOSAllows(kinds, site: site, askedInApp: false) ? .grant : .deny
      }
    }
    guard var ask = undecided() else { return .deny }
    // Allowed for the site already, but macOS keeps it from Dew: asked in the app's prompt, whose Allow leads to System
    // Settings (as Chromium's `askAboutTurnedOff`). Nothing is kept from that answer.
    let onlyTurnedOff = ask.isEmpty && !turnedOff.isEmpty
    if onlyTurnedOff { ask = turnedOff }
    var keep: (kinds: Set<MediaCaptureKind>, remember: Bool)?
    if !ask.isEmpty {
      let canAllowOnce = site != nil && !onlyTurnedOff
      let asked = ask
      let (allowed, remember) = await answer(ifClosed: (Set<MediaCaptureKind>(), false)) { answered in
        delegate.browser(self, requestsMediaCapture: WebKitMediaCaptureRequest(
          origin: site, site: site, kinds: asked, macOSTurnedOff: turnedOff, canAllowOnce: canAllowOnce, answer: { answered(($0, $1)) }))
        return nil
      }
      guard asked.isSubset(of: allowed) else {
        if let site, remember, !onlyTurnedOff {
          decisions.record(Set(asked.map(ContentSettingKind.init)), origin: site, profile: profile, allowed: false, remember: true,
                           canAllowOnce: canAllowOnce)
        }
        return .deny
      }
      if !onlyTurnedOff { keep = (asked, remember) }
    }
    guard await macOSAllows(kinds, site: site, askedInApp: !ask.isEmpty) else { return .deny }
    // The site keeps the person's answer only when macOS allowed all of it (Chromium's rule).
    if let site, let keep {
      decisions.record(Set(keep.kinds.map(ContentSettingKind.init)), origin: site, profile: profile, allowed: true, remember: keep.remember,
                       canAllowOnce: true)
    }
    return closed ? .deny : .grant
  }

  /// Camera / microphone macOS has turned off for Dew in System Settings.
  static func turnedOff(_ kinds: Set<MediaCaptureKind>) -> Set<MediaCaptureKind> {
    guard !WebKitBrowserEngine.usesMockCaptureDevices else { return [] }
    var off = Set<MediaCaptureKind>()
    if kinds.contains(.camera), AVCaptureDevice.authorizationStatus(for: .video) == .denied { off.insert(.camera) }
    if kinds.contains(.microphone), AVCaptureDevice.authorizationStatus(for: .audio) == .denied { off.insert(.microphone) }
    return off
  }

  /// macOS lets Dew use all of `kinds`: asked where it hasn't decided, and, after the app's own prompt, the System Settings
  /// guide for what is turned off (`PermissionGuide.siteNeeds`, as for a Chromium page). WebKit takes the camera and
  /// microphone of one request together, so a kind macOS refuses refuses the request.
  private func macOSAllows(_ kinds: Set<MediaCaptureKind>, site: URL?, askedInApp: Bool) async -> Bool {
    guard !WebKitBrowserEngine.usesMockCaptureDevices else { return true }
    let off = Self.turnedOff(kinds)
    if !off.isEmpty, askedInApp {
      let went = await answer(ifClosed: false) { answered in
        PermissionGuide.shared.siteNeeds(off, site: site) { _ in answered(true) }
      }
      guard went else { return false }
    }
    for kind in kinds {
      let type: AVMediaType = kind == .camera ? .video : .audio
      switch AVCaptureDevice.authorizationStatus(for: type) {
      case .authorized: continue
      case .notDetermined: if await AVCaptureDevice.requestAccess(for: type) { continue }
      default: break
      }
      return false
    }
    return !closed
  }

  // MARK: Screen sharing

  /// WebKit's private call for `getDisplayMedia`: asked every time (as a Chromium page's: no site setting answers it),
  /// then macOS must let Dew record the screen; allowed, WebKit asks which screen.
  @objc(_webView:requestDisplayCapturePermissionForOrigin:initiatedByFrame:withSystemAudio:decisionHandler:)
  func webKitRequestDisplayCapture(_ webView: WKWebView, origin: WKSecurityOrigin, frame: WKFrameInfo, withSystemAudio: Bool,
                                   decisionHandler: @escaping (Int) -> Void) {
    Task { @MainActor in
      decisionHandler(await self.displayCapturePermission(systemAudio: withSystemAudio))
    }
  }

  /// `WKDisplayCapturePermissionDecision` (WebKit's private enum): macOS then asks which screen or which window.
  static let displayCaptureDeny = 0
  static let displayCaptureScreenPrompt = 1
  static let displayCaptureWindowPrompt = 2

  /// Dew's screen share picker without its pages (WebKit can't share a Chromium page): A window or Entire screen, then
  /// macOS asks which. The decision for WebKit.
  func displayCapturePermission(systemAudio: Bool) async -> Int {
    guard let delegate, !closed else { return Self.displayCaptureDeny }
    let site = promptSite
    let kinds: Set<MediaCaptureKind> = systemAudio ? [.screenVideo, .screenAudio] : [.screenVideo]
    // WebKit's answer is a window or a screen prompt, with no sound of its own: what the page asked for (system audio)
    // goes either way, so the card says so rather than offering a box it couldn't keep.
    let options = ScreenShareOptions(offersPages: false, sharesMacSound: systemAudio)
    let (allowed, _, picked) = await answer(ifClosed: (Set<MediaCaptureKind>(), false, ScreenShareKind?.none)) { answered in
      let request = WebKitMediaCaptureRequest(origin: site, site: nil, kinds: kinds, macOSTurnedOff: [], canAllowOnce: false,
                                              answer: { answered(($0, $1, nil)) })
      request.screenShare = options
      request.picked = { answered(([.screenVideo], false, $0.kind)) }
      delegate.browser(self, requestsMediaCapture: request)
      return nil
    }
    guard allowed.contains(.screenVideo), !closed else { return Self.displayCaptureDeny }
    guard WebKitBrowserEngine.usesMockCaptureDevices || CGPreflightScreenCaptureAccess() else {
      // A grant reaches only a reopened app: refused now, and the guide takes the person through Screen Recording and
      // "Quit & Reopen" (as for a Chromium page).
      PermissionGuide.shared.siteNeeds([.screenVideo], site: site) { _ in }
      return Self.displayCaptureDeny
    }
    return picked == .window ? Self.displayCaptureWindowPrompt : Self.displayCaptureScreenPrompt
  }

  // MARK: Files

  /// `<input type=file>`: Dew's file panel (`requestsFileChooser`); without an answer WebKit acts as if it was canceled.
  func fileChooser(_ parameters: WKOpenPanelParameters) async -> [URL]? {
    guard let delegate, !closed else { return nil }
    let mode: FileChooserMode = parameters.allowsDirectories ? .openFolder : parameters.allowsMultipleSelection ? .openMultiple : .open
    return await answer(ifClosed: nil) { answered in
      delegate.browser(self, requestsFileChooser: WebKitFileChooserRequest(mode: mode, answer: answered))
      return nil
    }
  }

  // MARK: Sign-in and certificates

  /// An authentication challenge other than a server certificate's (`serverTrust`): HTTP sign-in asks the person
  /// (`requestsHTTPAuth`); everything else is WebKit's.
  func challenge(_ challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
    let space = challenge.protectionSpace
    switch space.authenticationMethod {
    case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodDefault:
      guard let delegate, !closed else { return (.performDefaultHandling, nil) }
      var c = URLComponents()
      c.scheme = space.protocol ?? (space.isProxy() ? "http" : "https")
      c.host = space.host
      if space.port != 0, space.port != (c.scheme == "https" ? 443 : 80) { c.port = space.port }
      let origin = c.url, realm = space.realm ?? "", isProxy = space.isProxy()
      let credentials: (String, String)? = await answer(ifClosed: nil) { answered in
        delegate.browser(self, requestsHTTPAuth: WebKitHTTPAuthRequest(origin: origin, realm: realm, isProxy: isProxy) { user, password in
          answered(user.map { ($0, password ?? "") })
        })
        return nil
      }
      guard let credentials else { return (.performDefaultHandling, nil) }
      return (.useCredential, URLCredential(user: credentials.0, password: credentials.1, persistence: .forSession))
    default:
      return (.performDefaultHandling, nil)
    }
  }

  /// The server's certificate (DER) of a failed load's error: its trust, or its certificate chain.
  static func peerCertificate(in error: NSError) -> Data? {
    if let peer = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey].map({ $0 as AnyObject }), CFGetTypeID(peer) == SecTrustGetTypeID() {
      return leafCertificate(of: peer as! SecTrust)  // its type checked
    }
    if let first = (error.userInfo["NSErrorPeerCertificateChainKey"] as? [Any])?.first.map({ $0 as AnyObject }),
       CFGetTypeID(first) == SecCertificateGetTypeID() {
      return SecCertificateCopyData(first as! SecCertificate) as Data  // its type checked
    }
    return nil
  }

  /// A server certificate: let through only when the person continued past this host's error with this certificate;
  /// everything else is WebKit's own check. Answered at once (no hop through a task).
  func serverTrust(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
    let space = challenge.protectionSpace
    guard let engine, let trust = space.serverTrust, engine.siteDecisions.hasCertificateException(host: space.host, profile: profile),
          let leaf = Self.leafCertificate(of: trust),
          engine.siteDecisions.allowsCertificate(leaf, host: space.host, profile: profile) else { return (.performDefaultHandling, nil) }
    return (.useCredential, URLCredential(trust: trust))
  }

  static func leafCertificate(of trust: SecTrust) -> Data? {
    guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
    return SecCertificateCopyData(leaf) as Data
  }

  /// A main-frame load failed on its server's certificate: asked as a Chromium page's (`requestsCertificateDecision`,
  /// answered at once by the runtime). Yes (the warning's Continue anyway asked for it), the host's certificate is let
  /// through for this run and the page loads again; no, the warning shows (`show`). A host that only allows secure
  /// connections (HSTS, as Chromium knows it for the profile: `requiresSecureConnections`) gets no way past, as on a
  /// Chromium page. False when the error isn't a certificate's (the caller shows it).
  /// `item`: the history entry the load went to (`pendingHistoryItem`): a yes loads it again, not the address as a new
  /// entry.
  func certificateError(_ error: Error, url: URL?, item: WKBackForwardListItem?, show: @escaping @MainActor () -> Void) -> Bool {
    let e = error as NSError
    guard e.domain == NSURLErrorDomain, Self.certificateErrorCodes.contains(e.code), let url, let host = url.host(),
          let delegate, let engine, !closed,
          let leaf = Self.peerCertificate(in: e),
          // Let through already and still failing (App Transport Security, a handshake error): the error card.
          !engine.siteDecisions.allowsCertificate(leaf, host: host, profile: profile),
          let mapped = Self.loadError(error, url: url, isPost: false) else { return false }
    let profile = profile
    let load = loadGeneration
    Task { @MainActor [weak self] in
      let strict = await engine.siteDecisions.requiresSecureConnections(host: host, profile: profile)
      guard let self, !self.closed, self.loadGeneration == load else { return }
      let proceed = await self.answer(ifClosed: false) { answered in
        delegate.browser(self, requestsCertificateDecision: WebKitCertificateErrorRequest(url: url, errorCode: mapped.code,
                                                                                          errorDescription: mapped.description,
                                                                                          canProceed: !strict, certificate: leaf,
                                                                                          answer: answered))
        return nil
      }
      // The page went elsewhere meanwhile: the answer was about a load that's gone.
      guard !self.closed, self.loadGeneration == load else { return }
      guard proceed, !strict else { show(); return }
      engine.siteDecisions.allowCertificate(leaf, host: host, profile: profile)
      self.repeatWarningLoad(url, item: item)
    }
    return true
  }

  static let certificateErrorCodes: Set<Int> = [
    NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateHasBadDate,
    NSURLErrorServerCertificateNotYetValid,
  ]

  // MARK: Other apps' links

  /// A link WebKit can't show (mailto:, zoommtg:): asked of the app as a Chromium page's (`requestsExternalProtocol`),
  /// which opens the app itself. On the next turn, after WebKit has its answer for the navigation.
  func openInAnotherApp(_ url: URL, from frame: WKFrameInfo?, userGesture: Bool) {
    let origin = frame.flatMap { Self.url(of: $0.securityOrigin) } ?? promptSite
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, !self.closed, let delegate = self.delegate else { return }
        delegate.browser(self, requestsExternalProtocol: WebKitExternalProtocolRequest(url: url, origin: origin, userGesture: userGesture))
      }
    }
  }

  /// WebKit's own word for a navigation a person started (a click, a key), where it has one.
  static func isUserInitiated(_ action: WKNavigationAction) -> Bool {
    if action.navigationType == .linkActivated { return true }
    return WebKitSPI.bool("_isUserInitiated", of: action) == true
  }
}

/// WebKit's private Boolean getters, called by selector where WebKit has them.
@MainActor
enum WebKitSPI {
  static func bool(_ getter: String, of object: NSObject) -> Bool? {
    let selector = NSSelectorFromString(getter)
    guard object.responds(to: selector), let method = class_getInstanceMethod(type(of: object), selector) else { return nil }
    typealias Getter = @convention(c) (NSObject, Selector) -> Bool
    return unsafeBitCast(method_getImplementation(method), to: Getter.self)(object, selector)
  }
}

/// Taken once.
@MainActor
final class WebKitOnce {
  private(set) var isTaken = false
  func take() -> Bool {
    guard !isTaken else { return false }
    isTaken = true
    return true
  }
}

// MARK: Requests

/// A WebKit page's site permission question (location). Answered once; later answers do nothing.
@MainActor
final class WebKitPermissionRequest: PermissionRequest {
  let origin: URL?
  let kinds: Set<PermissionKind>
  let canAllowOnce: Bool
  private var answer: ((PermissionDecision, Bool) -> Void)?
  init(origin: URL?, kinds: Set<PermissionKind>, canAllowOnce: Bool, answer: @escaping (PermissionDecision, Bool) -> Void) {
    self.origin = origin; self.kinds = kinds; self.canAllowOnce = canAllowOnce; self.answer = answer
  }
  func respond(_ decision: PermissionDecision, remember: Bool) {
    let answer = self.answer
    self.answer = nil
    answer?(decision, remember)
  }
}

/// A WebKit page's camera, microphone or screen question. `answered`: what it was answered (the site row's answer
/// comes before the person is asked).
@MainActor
final class WebKitMediaCaptureRequest: MediaCaptureRequest {
  let origin: URL?
  let site: URL?
  let kinds: Set<MediaCaptureKind>
  let macOSTurnedOff: Set<MediaCaptureKind>
  let canAllowOnce: Bool
  /// A screen share: Dew's picker without its pages (`displayCapturePermission`).
  var screenShare: ScreenShareOptions?
  /// The source picked in it (a window or a screen; WebKit has macOS ask which).
  var picked: ((ScreenShareSource) -> Void)?
  private(set) var answered: (Set<MediaCaptureKind>, Bool)?
  private var answer: ((Set<MediaCaptureKind>, Bool) -> Void)?
  init(origin: URL?, site: URL?, kinds: Set<MediaCaptureKind>, macOSTurnedOff: Set<MediaCaptureKind>, canAllowOnce: Bool,
       answer: @escaping (Set<MediaCaptureKind>, Bool) -> Void) {
    self.origin = origin; self.site = site; self.kinds = kinds; self.macOSTurnedOff = macOSTurnedOff; self.canAllowOnce = canAllowOnce
    self.answer = answer
  }
  func respond(allowed: Set<MediaCaptureKind>, remember: Bool) {
    guard answered == nil else { return }
    answered = (allowed, remember)
    let answer = self.answer
    self.answer = nil
    picked = nil
    answer?(allowed, remember)
  }

  @discardableResult
  func share(_ source: ScreenShareSource, sound: Bool) -> Bool {
    guard answered == nil else { return false }
    guard let picked, source.kind != .page else { respond(allowed: [], remember: false); return false }
    answered = ([.screenVideo], false)
    answer = nil
    self.picked = nil
    picked(source)
    return true
  }
}

@MainActor
final class WebKitHTTPAuthRequest: HTTPAuthRequest {
  let origin: URL?
  let realm: String
  let isProxy: Bool
  private var answer: ((String?, String?) -> Void)?
  init(origin: URL?, realm: String, isProxy: Bool, answer: @escaping (String?, String?) -> Void) {
    self.origin = origin; self.realm = realm; self.isProxy = isProxy; self.answer = answer
  }
  func respond(username: String?, password: String?) {
    let answer = self.answer
    self.answer = nil
    answer?(username, password)
  }
}

@MainActor
final class WebKitCertificateErrorRequest: CertificateErrorRequest {
  let url: URL?
  let errorCode: Int
  let errorDescription: String
  let canProceed: Bool
  let certificate: Data?
  private var answer: ((Bool) -> Void)?
  init(url: URL?, errorCode: Int, errorDescription: String, canProceed: Bool = true, certificate: Data? = nil,
       answer: @escaping (Bool) -> Void) {
    self.url = url; self.errorCode = errorCode; self.errorDescription = errorDescription; self.canProceed = canProceed
    self.certificate = certificate; self.answer = answer
  }
  func respond(proceed: Bool) {
    let answer = self.answer
    self.answer = nil
    answer?(proceed && canProceed)
  }
}

/// `<input type=file>`. WebKit doesn't say what the input accepts on macOS (no public call), so the panel takes any
/// file, as Dew's panel does for a Chromium page (it doesn't filter either).
@MainActor
final class WebKitFileChooserRequest: FileChooserRequest {
  let mode: FileChooserMode
  var title: String { "" }
  var defaultPath: String { "" }
  var acceptTypes: [String] { [] }
  private var answer: (([URL]?) -> Void)?
  init(mode: FileChooserMode, answer: @escaping ([URL]?) -> Void) { self.mode = mode; self.answer = answer }
  func respond(urls: [URL]?) {
    let answer = self.answer
    self.answer = nil
    answer?(urls)
  }
}

/// Another app's link from a WebKit page. The app opens it itself (`TabRuntime.externalProtocol`) and answers the engine
/// "don't": WebKit has canceled the navigation already, so the answer changes nothing here.
@MainActor
final class WebKitExternalProtocolRequest: ExternalProtocolRequest {
  let url: URL
  let origin: URL?
  let userGesture: Bool
  init(url: URL, origin: URL?, userGesture: Bool) { self.url = url; self.origin = origin; self.userGesture = userGesture }
  func respond(open: Bool, remember: Bool) {}
}
