import AppKit
import AVFoundation
import CoreGraphics
import CoreLocation
import DewCore
import UserNotifications

// Swift wrappers conforming Dew* request objects to the engine contract protocols.

@MainActor
final class CEFPermissionRequest: PermissionRequest {
  let core: DewPermissionRequest
  let pageURL: URL?
  init(core: DewPermissionRequest, pageURL: URL? = nil) { self.core = core; self.pageURL = pageURL }
  var origin: URL? { core.origin }
  var kinds: Set<PermissionKind> {
    var s = Set<PermissionKind>()
    let k = core.kinds
    if k.contains(.camera) { s.insert(.camera) }
    if k.contains(.microphone) { s.insert(.microphone) }
    if k.contains(.screenCapture) { s.insert(.screenCapture) }
    if k.contains(.geolocation) { s.insert(.geolocation) }
    if k.contains(.notifications) { s.insert(.notifications) }
    if k.contains(.clipboard) { s.insert(.clipboard) }
    if k.contains(.midi) { s.insert(.midi) }
    if k.contains(.idleDetection) { s.insert(.idleDetection) }
    if k.contains(.multipleDownloads) { s.insert(.multipleDownloads) }
    if k.contains(.storageAccess) { s.insert(.storageAccess) }
    if k.contains(.localFonts) { s.insert(.localFonts) }
    if k.contains(.windowManagement) { s.insert(.windowManagement) }
    if k.contains(.protocolHandler) { s.insert(.protocolHandler) }
    if k.contains(.localNetwork) { s.insert(.localNetwork) }
    if k.contains(.loopbackNetwork) { s.insert(.loopbackNetwork) }
    if k.contains(.sensors) { s.insert(.sensors) }
    if k.contains(.other) { s.insert(.other) }
    return s
  }
  var canAllowOnce: Bool { core.canAllowOnce }
  func respond(_ decision: PermissionDecision, remember: Bool) {
    switch decision {
    case .allow: core.respond(with: .allow, remember: remember)
    case .deny: core.respond(with: .deny, remember: remember)
    case .dismiss: core.respond(with: .dismiss, remember: remember)
    }
    if decision == .allow, kinds.contains(.geolocation) { SiteLocationAuthorization.siteAllowed() }
  }
  func dismissUnseen() { core.dismissUnseen() }
  var onClose: (@MainActor () -> Void)? {
    didSet { core.onEngineClose = onClose.map { close in { close() } } }
  }
}

/// macOS's Location question for Dew, asked once a site is allowed location (Always allow or Allow once) while macOS
/// hasn't decided for this Dew. Chromium reads a site's Allow as "ask" until macOS has (GeolocationPermissionContextSystem),
/// so without it the site asks again at every load. Chrome asks macOS then from its address bar's location icon, which
/// Dew doesn't have. macOS's answer reaches Chromium through its own location manager; System Settings changes it later.
@MainActor
enum SiteLocationAuthorization {
  /// Tests: macOS's answer instead of CoreLocation's. macOS's dialog isn't raised while it's set; `asked` still counts.
  static var statusOverride: CLAuthorizationStatus?
  /// Off for automation (`EngineOptions.asksMacOSForLocation`: E2E runs and the engine self-tests, whose Macs nobody
  /// answers): the ask is counted and logged, macOS's dialog isn't raised.
  static var raisesQuestion = true
  /// How many times Dew asked macOS in this run.
  static private(set) var asked = 0
  /// Kept for the run: macOS's question goes away with the manager that asked it.
  private static let manager = CLLocationManager()

  static var status: CLAuthorizationStatus { statusOverride ?? manager.authorizationStatus }

  static func siteAllowed() {
    guard status == .notDetermined else { return }
    asked += 1
    DewEngineCore.logLine("location: a site was allowed and macOS hasn't decided for Dew; asking")
    guard statusOverride == nil, raisesQuestion else { return }
    manager.requestWhenInUseAuthorization()
  }
}

/// macOS's question about notifications, at launch: with patch 0038 Chromium posts sites' banners through
/// UNUserNotificationCenter, which (unlike NSUserNotificationCenter) never asks macOS by itself, so Dew asks once at
/// launch while macOS hasn't been asked for this Dew, as Chrome's own old-API connection does at its launch. Once
/// decided, nothing is asked again (System Settings changes it).
@MainActor
enum SiteNotificationsAuthorization {
  /// Tests: macOS's answer for this Dew as read at launch, and whether Dew asked then (nil: not read, no patch 0038).
  static private(set) var launchStatus: UNAuthorizationStatus?
  static private(set) var askedAtLaunch = false

  static func askAtLaunchIfUndecided() {
    guard DewEngineCore.siteNotificationsUseUserNotifications() else { return }
    let center = UNUserNotificationCenter.current()
    center.getNotificationSettings { settings in
      let status = settings.authorizationStatus
      let ask = status == .notDetermined
      Task { @MainActor in
        launchStatus = status
        askedAtLaunch = ask
        DewEngineCore.logLine("notifications: macOS's answer at launch \(status.rawValue)\(ask ? "; asking" : "")")
      }
      guard ask else { return }
      center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
        let detail = error.map { " (\($0.localizedDescription))" } ?? ""
        Task { @MainActor in DewEngineCore.logLine("notifications: macOS answered \(granted ? "allowed" : "not allowed")\(detail)") }
      }
    }
  }
}

@MainActor
final class CEFUnresponsiveRequest: UnresponsivePageRequest {
  let core: DewUnresponsiveRequest
  init(core: DewUnresponsiveRequest) { self.core = core }
  func wait() { core.keepWaiting() }
  func terminate() { core.terminate() }
}

final class CEFJSDialogRequest: JSDialogRequest {
  let core: DewJSDialogRequest
  init(core: DewJSDialogRequest) { self.core = core }
  var kind: JSDialogKind {
    switch core.kind {
    case .confirm: return .confirm
    case .prompt: return .prompt
    case .beforeUnload: return .beforeUnload
    default: return .alert
    }
  }
  var origin: URL? { core.origin }
  var message: String { core.message }
  var defaultPrompt: String { core.defaultPrompt }
  var isReload: Bool { core.isReload }
  var onEngineCancel: (@MainActor () -> Void)? {
    didSet { core.onEngineCancel = onEngineCancel.map { cancel in { cancel() } } }
  }
  func respond(accept: Bool, text: String?) { core.respondAccept(accept, text: text) }
}

@MainActor
final class CEFHTTPAuthRequest: HTTPAuthRequest {
  let core: DewPromptRequest
  init(core: DewPromptRequest) { self.core = core }
  var origin: URL? { core.origin }
  var realm: String { core.realm }
  var isProxy: Bool { core.forProxy }
  func respond(username: String?, password: String?) { core.respondUsername(username, password: password) }
}

@MainActor
final class CEFCertificateErrorRequest: CertificateErrorRequest {
  let core: DewPromptRequest
  init(core: DewPromptRequest) { self.core = core }
  var url: URL? { core.url }
  var errorCode: Int { core.errorCode }
  var errorDescription: String { core.errorDescription }
  var canProceed: Bool { !core.strict }
  var certificate: Data? { core.serverCertificate }
  /// No: Chromium commits its error page at the failed address, Dew's warning over it (Chrome's committed interstitial).
  func respond(proceed: Bool) { core.respondProceed(proceed && canProceed) }
}

@MainActor
final class CEFClientCertificateRequest: ClientCertificateRequest {
  let core: DewPromptRequest
  init(core: DewPromptRequest) { self.core = core }
  var host: String { core.host }
  var certificateSubjects: [String] { core.certificateSubjects }
  func respond(selectedIndex: Int?) { core.respondSelectedIndex(selectedIndex ?? -1) }
}

@MainActor
final class CEFFileChooserRequest: FileChooserRequest {
  let core: DewPromptRequest
  init(core: DewPromptRequest) { self.core = core }
  var mode: FileChooserMode {
    switch core.fileMode {
    case .openMultiple: return .openMultiple
    case .openFolder: return .openFolder
    case .save: return .save
    default: return .open
    }
  }
  var title: String { core.title }
  var defaultPath: String { core.defaultPath }
  var acceptTypes: [String] { core.acceptTypes }
  func respond(urls: [URL]?) { core.respondFileURLs(urls) }
}

@MainActor
final class CEFExternalProtocolRequest: ExternalProtocolRequest {
  let core: DewPromptRequest
  init(core: DewPromptRequest) { self.core = core }
  var url: URL { core.url ?? URL(string: "about:blank")! }
  var origin: URL? { core.origin }
  var userGesture: Bool { core.userGesture }
  func respond(open: Bool, remember: Bool) { core.respondOpen(open, remember: remember) }
}

@MainActor
final class CEFMediaCaptureRequest: MediaCaptureRequest {
  let core: DewPromptRequest
  init(core: DewPromptRequest) { self.core = core }
  var origin: URL? { core.origin }
  /// What the person is asked for (the site may already allow the camera or the microphone of the request; a site that
  /// allows all of it is asked about what macOS keeps from Dew, `askAboutTurnedOff`).
  var kinds: Set<MediaCaptureKind> { Self.kinds(askedKinds ?? core.mediaAskKinds) }
  /// The camera / microphone of the whole request macOS has turned off for Dew, when the app can take the user to
  /// System Settings for them (its prompt says so).
  var macOSTurnedOff: Set<MediaCaptureKind> {
    Self.systemAccessHandler == nil || Self.usesFakeDevices ? [] : Self.turnedOff(Self.kinds(core.mediaKinds))
  }
  /// A getDisplayMedia request the person picks a source for (Chromium patch 0053): the page's hints. Pages need no macOS
  /// permission (Chromium draws them), and windows and screens are picked in macOS's own picker, which needs none either.
  var screenShare: ScreenShareOptions? { core.displayHints.map(ScreenShareOptions.init(engineHints:)) }

  @discardableResult
  func share(_ source: ScreenShareSource, sound: Bool) -> Bool {
    guard core.displayHints != nil else {
      respond(allowed: sound ? kinds : kinds.subtracting([.screenAudio]), remember: false)
      return true
    }
    core.noteMediaAnswered()
    switch source {
    case .page(let page): return core.respondShareKind(1, page: page.rawValue, sound: sound)
    case .window: return core.respondShareKind(2, page: 0, sound: sound)
    case .screen: return core.respondShareKind(3, page: 0, sound: sound)
    }
  }

  /// The app's prompt was shown for this request: its answer may take the user to System Settings
  /// (`systemAccessHandler`). Never without that click (a site allowed already, the site's own row).
  private(set) var askedInApp = false
  /// The screen's guide was started for this request.
  private var guidedScreen = false
  private var askedKinds: DewMediaKinds?

  /// The app is about to show its prompt for this request.
  func noteAskedInApp() { askedInApp = true }

  /// A request the site allows already, whose camera / microphone macOS has turned off: asked in the app's prompt
  /// (those kinds, with its macOS note) instead of answered, so System Settings opens only after a click there.
  func askAboutTurnedOff() {
    var asked = DewMediaKinds()
    for kind in macOSTurnedOff {
      if kind == .camera { asked.insert(.camera) }
      if kind == .microphone { asked.insert(.microphone) }
    }
    askedKinds = asked
    askedInApp = true
  }
  var site: URL? { core.mediaSite }
  var canAllowOnce: Bool { core.mediaCanAllowOnce }
  /// Chromium's fake capture devices (tests) never need the macOS permission.
  static var usesFakeDevices = false
  /// Automation: how long an allowed fake-device answer takes to reach the engine, standing in for macOS asking (0: at once).
  static var fakeDeviceAnswerDelay: TimeInterval = 0
  static var lastSystemMediaDenial: String?
  /// The app's way back from a macOS refusal (`DewEngineBootstrap.systemMediaAccessHandler`).
  static var systemAccessHandler: DewEngineBootstrap.SystemMediaAccessHandler?

  /// The site is allowed by Dew; macOS must allow the app too. Chromium's audio service queries CoreAudio's input
  /// device as soon as capture starts, and that call blocks until the user answers the system microphone prompt
  /// (measured: gUM audio stalled 2×10 s in unattended runs). So ask macOS first — the same order Chrome uses — and
  /// drop kinds macOS denies (the page gets NotAllowedError instead of a hung stream). The site keeps only the person's
  /// answer: a request macOS cut short remembers nothing (an Allow must not become "blocked" for the site).
  func respond(allowed: Set<MediaCaptureKind>, remember: Bool) {
    // A screen share the picker answers (patch 0053), allowed from elsewhere (`dew dialog`, a test's Allow): the engine
    // shares only what is picked, so the person picks a screen in macOS's picker (CEF's own first screen can't be opened
    // with UseSCContentSharingPicker on). A refusal refuses as before.
    if screenShare != nil, allowed.contains(.screenVideo), !core.hasResponded {
      share(.screen, sound: allowed.contains(.screenAudio))
      return
    }
    core.noteMediaAnswered()
    guard kinds.isSubset(of: allowed) else {
      core.respondMediaAllowed([], remember: remember)  // refused (CEF takes all or nothing): macOS isn't asked
      return
    }
    var k = core.mediaKinds.subtracting(core.mediaAskKinds)  // allowed for the site already; CEF wants the whole request
    if allowed.contains(.camera) { k.insert(.camera) }
    if allowed.contains(.microphone) { k.insert(.microphone) }
    if allowed.contains(.screenVideo) { k.insert(.screenVideo) }
    if allowed.contains(.screenAudio) { k.insert(.screenAudio) }
    let answered = k
    if (k.contains(.screenVideo) || k.contains(.screenAudio)) && !Self.usesFakeDevices && !CGPreflightScreenCaptureAccess() {
      // macOS hasn't allowed Dew to record the screen; a grant only reaches a reopened app, so this share can't work.
      // With the app's handler (its System Settings guide), the kinds are refused now (NotAllowedError) and the guide
      // takes the user to the switch and through "Quit & Reopen". Without one, ask like Chrome: the first time macOS
      // shows its prompt ("Open System Settings") and lists Dew under Screen & System Audio Recording. Without either
      // Chromium's capture just fails with NotReadableError and nothing tells the user why.
      if askedInApp, let handler = Self.systemAccessHandler {
        k.remove(.screenVideo)
        k.remove(.screenAudio)
        guidedScreen = true
        _ = handler([.screenVideo], core.mediaSite ?? core.origin) { _ in }  // refused already: the guide outlives the page
        if !k.contains(.microphone) && !k.contains(.camera) {
          core.respondMediaAllowed(k, remember: false)
          return
        }
      } else {
        _ = CGRequestScreenCaptureAccess()
      }
    }
    if Self.usesFakeDevices {
      // Automation: Chromium's fake audio capture still opens CoreAudio's input device, which blocks until macOS
      // microphone permission is decided for this build. Fail fast instead of hanging: the microphone is refused
      // (NotAllowedError) and the reason is recorded (DewEngineBootstrap.lastSystemMediaDenial).
      if k.contains(.microphone), AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
        k.remove(.microphone)
        Self.lastSystemMediaDenial = "microphone: macOS permission for this build is not granted (automation; CoreAudio input would block)"
      }
      let core = self.core, delay = Self.fakeDeviceAnswerDelay
      if delay > 0 {
        Task { @MainActor in
          try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
          core.respondMediaAllowed(k, remember: remember && k == answered)
        }
      } else {
        core.respondMediaAllowed(k, remember: remember && k == answered)
      }
      return
    }
    if !k.contains(.microphone) && !k.contains(.camera) {
      core.respondMediaAllowed(k, remember: remember)
      return
    }
    let core = self.core
    Task { @MainActor in
      // Turned off for Dew in System Settings before this request (not just refused at macOS's own prompt): the app
      // may take the user there (its guide) and the request goes on once they're back, with what macOS allows then.
      // Not after the screen's guide (one at a time: it keeps the site for after the relaunch).
      let off = Self.turnedOff(Self.kinds(k))
      if !off.isEmpty, askedInApp, !guidedScreen, let handler = Self.systemAccessHandler {
        guard !core.hasResponded else { return }  // its page closed meanwhile
        let withdraw = handler(off, core.mediaSite ?? core.origin) { _ in
          Task { @MainActor in await Self.finish(core, kinds: k, answered: answered, remember: remember) }
        }
        // The page that asked closes while the guide is up: the guide goes too.
        core.onCancel = { MainActor.assumeIsolated { withdraw() } }
        return
      }
      await Self.finish(core, kinds: k, answered: answered, remember: remember)
    }
  }

  /// Answers with the kinds macOS allows (asking it where it hasn't decided yet); the site keeps the person's answer only
  /// when macOS allowed all of it.
  private static func finish(_ core: DewPromptRequest, kinds: DewMediaKinds, answered: DewMediaKinds, remember: Bool) async {
    var k = kinds
    if k.contains(.microphone), !(await Self.systemAccess(.audio)) { k.remove(.microphone) }
    if k.contains(.camera), !(await Self.systemAccess(.video)) { k.remove(.camera) }
    core.respondMediaAllowed(k, remember: remember && k == answered)
  }

  /// The camera / microphone of `kinds` macOS has turned off for the app (System Settings' switch is off; not
  /// restricted by an administrator, not undecided).
  static func turnedOff(_ kinds: Set<MediaCaptureKind>) -> Set<MediaCaptureKind> {
    var off = Set<MediaCaptureKind>()
    if kinds.contains(.camera), AVCaptureDevice.authorizationStatus(for: .video) == .denied { off.insert(.camera) }
    if kinds.contains(.microphone), AVCaptureDevice.authorizationStatus(for: .audio) == .denied { off.insert(.microphone) }
    return off
  }

  static func systemAccess(_ type: AVMediaType) async -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: type) {
    case .authorized: return true
    case .notDetermined: return await AVCaptureDevice.requestAccess(for: type)
    default: return false
    }
  }
  static func kinds(_ k: DewMediaKinds) -> Set<MediaCaptureKind> {
    var s = Set<MediaCaptureKind>()
    if k.contains(.camera) { s.insert(.camera) }
    if k.contains(.microphone) { s.insert(.microphone) }
    if k.contains(.screenVideo) { s.insert(.screenVideo) }
    if k.contains(.screenAudio) { s.insert(.screenAudio) }
    return s
  }
}

@MainActor
final class CEFDownloadItem: DownloadItem {
  let core: DewDownload
  init(core: DewDownload) { self.core = core }

  /// Finder's progress bar on the file, as Chrome's download status updater would show it: Chrome's own shows none in
  /// Dew, since it shows one only while it writes "name.crdownload" and CEF writes Dew's downloads under their final
  /// name. Shown while in progress (paused too) and not flagged; taken down at the end or a flag. A path that is a
  /// ".crdownload" is Chrome's own to show (an engine that writes one), so Dew shows none.
  private lazy var finder = FinderDownloadProgress { [weak self] in self?.cancel() }
  func refreshFinder() {
    switch state {
    case .inProgress, .paused:
      guard danger == .none, let file = destination, !file.path.hasSuffix(DownloadNaming.partialSuffix) else { return finder.end() }
      finder.update(file: file, received: receivedBytes, total: totalBytes)
    case .completed, .cancelled, .failed:
      finder.end()
    }
  }
  var id: Int { core.identifier }
  var url: URL? { core.url }
  var suggestedFilename: String { core.suggestedFilename }
  var destination: URL? { core.destination }
  var receivedBytes: Int64 { core.receivedBytes }
  var totalBytes: Int64 { core.totalBytes }
  var state: DownloadState {
    switch core.state {
    case .inProgress: return .inProgress
    case .paused: return .paused
    case .completed: return .completed
    case .cancelled: return .cancelled
    default: return .failed(core.failureReason)
    }
  }
  var mimeType: String { core.mimeType }
  var originatingBrowser: BrowserID? { core.browserIdentifier != 0 ? BrowserID(core.browserIdentifier) : nil }
  var danger: DownloadDanger {
    switch core.danger {
    case .dangerous: return .dangerous
    case .uncommon: return .uncommon
    default: return .none
    }
  }
  func cancel() { core.cancel() }
  func pause() { core.pause() }
  func resume() { core.resume() }
  @discardableResult func keepDangerous() -> Bool { core.keepDangerous() }
}

@MainActor
final class CEFExtensionInstallRequest: ExtensionInstallRequest {
  let core: DewExtensionInstallRequest
  init(core: DewExtensionInstallRequest) { self.core = core }
  var extensionID: String { core.extensionID }
  var name: String { core.name }
  var iconPNG: Data? { core.iconPNG }
  var permissions: [String] { core.permissions }
  var isDeclinedTheme: Bool { core.declinedTheme }
  func respond(install: Bool) { core.respondInstall(install) }
}

@MainActor
final class CEFExtensionPromptRequest: ExtensionPromptRequest {
  let core: DewExtensionPrompt
  init(core: DewExtensionPrompt) { self.core = core }
  var kind: ExtensionPromptKind { core.kind == .removal ? .removal : .permissions }
  var extensionID: String? { core.extensionID }
  var extensionName: String { core.extensionName }
  var lines: [String] { core.lines }
  var onEnd: (@MainActor () -> Void)? {
    get { nil }
    set { core.endedHandler = newValue.map { handler in { MainActor.assumeIsolated { handler() } } } }
  }
  func respond(allow: Bool) { core.respondAllow(allow) }
}

/// Chromium's device chooser, shown by the app (patch 0018).
@MainActor
final class CEFDeviceChooserRequest: DeviceChooserRequest {
  let core: DewDeviceChooserRequest
  init(core: DewDeviceChooserRequest) {
    self.core = core
    core.onChange = { [weak self] in self?.onChange?() }
    core.onClose = { [weak self] in self?.onClose?() }
  }
  var onChange: (@MainActor () -> Void)?
  var onClose: (@MainActor () -> Void)?

  var state: DeviceChooserState { Self.state(core.state) }

  static func state(_ d: [String: Any]) -> DeviceChooserState {
    func text(_ key: String, _ fallback: String) -> String {
      (d[key] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
    }
    func flag(_ key: String) -> Bool { d[key] as? Bool ?? false }
    let options = (d["options"] as? [[String: Any]] ?? []).map {
      DeviceChooserState.Option(name: $0["name"] as? String ?? "", isConnected: $0["connected"] as? Bool ?? false,
                                isPaired: $0["paired"] as? Bool ?? false, signal: $0["signal"] as? Int)
    }
    return DeviceChooserState(title: text("title", "A site wants to connect to a device"), options: options,
                              noOptionsText: text("noOptionsText", "No compatible devices found."),
                              okLabel: text("okLabel", "Connect"), cancelLabel: text("cancelLabel", "Cancel"),
                              scanningLabel: text("scanningLabel", "Scanning…"), allowsMultiple: flag("multiple"),
                              canRescan: flag("rescan"), isPrompt: flag("listDisabled") && flag("bothButtonsAlwaysEnabled"),
                              adapterOff: flag("adapterOff"), notAllowed: flag("notAllowed"), isScanning: flag("scanning"))
  }

  func select(_ indices: [Int]) { core.selectIndices(indices.map { NSNumber(value: $0) }) }
  func cancel() { core.cancel() }
  func dismiss() { core.dismiss() }
  func rescan() { core.rescan() }
}

/// A passkey request with a phone or a security key, shown by the app instead of Chromium's dialog (patch 0029).
@MainActor
final class CEFPasskeyRequest: PasskeyRequest {
  let core: DewPasskeyRequest
  let browser: BrowserID?
  init(core: DewPasskeyRequest, browser: BrowserID?) {
    self.core = core
    self.browser = browser
    core.onChange = { [weak self] in self?.onChange?() }
    core.onClose = { [weak self] succeeded in self?.onClose?(succeeded) }
  }
  var onChange: (@MainActor () -> Void)?
  var onClose: (@MainActor (_ succeeded: Bool) -> Void)?

  var state: PasskeyState { PasskeyState.parse(core.state) }
  var isClosed: Bool { core.isClosed }
  var didSucceed: Bool { core.didSucceed }

  @discardableResult func perform(_ action: PasskeyAction) -> Bool {
    let code = action.engineCode
    return core.performAction(code.action, index: code.index)
  }

  @discardableResult func enterPIN(_ pin: String) -> Bool { core.enterPIN(pin) }
}

/// A File System Access question Chromium would ask in its own dialog, asked by the app (patch 0018).
@MainActor
final class CEFFileAccessQuestion: FileAccessQuestion {
  let core: DewSiteQuestion
  let kind: FileAccessQuestionKind
  init?(core: DewSiteQuestion) {
    switch core.question["kind"] as? String {
    case "fileAccess": kind = .access
    case "fileAccessRestore": kind = .restore
    case "restrictedFolder": kind = .restrictedFolder
    case "dangerousFile": kind = .dangerousFile
    default: return nil
    }
    self.core = core
  }
  var origin: URL? { (core.question["origin"] as? String).flatMap(URL.init(string:)) }
  var isDirectory: Bool { core.question["directory"] as? Bool ?? false }
  var onClose: (@MainActor () -> Void)?

  /// Its page went to `url`: a question from another site no longer applies (Chrome closes its dialog on such a
  /// navigation). Dismissed, and taken down.
  func pageDidCommit(_ url: URL?) {
    guard let origin, !Self.sameOrigin(origin, url) else { return }
    withdraw()
  }

  /// The page it was asked for is gone (another site's document, or an error page in its place): dismissed, taken down.
  func withdraw() {
    guard !core.hasAnswered else { return }
    core.answer(-1)
    onClose?()
  }

  static func sameOrigin(_ a: URL, _ b: URL?) -> Bool {
    guard let b else { return false }
    return a.scheme?.lowercased() == b.scheme?.lowercased() && a.host()?.lowercased() == b.host()?.lowercased()
      && (a.port ?? Self.defaultPort(a)) == (b.port ?? Self.defaultPort(b))
  }

  private static func defaultPort(_ url: URL) -> Int? {
    switch url.scheme?.lowercased() { case "https": return 443; case "http": return 80; default: return nil }
  }
  var files: [FileAccessFile] {
    (core.question["files"] as? [[String: Any]] ?? []).map {
      let path = $0["path"] as? String ?? ""
      return FileAccessFile(path: path, name: $0["name"] as? String ?? (path as NSString).lastPathComponent,
                            isDirectory: $0["directory"] as? Bool ?? false,
                            access: ($0["access"] as? String).flatMap(FileAccessFile.Access.init(rawValue:)))
    }
  }

  func respond(_ answer: FileAccessAnswer) {
    switch answer {
    case .allowEveryVisit: core.answer(kind == .restore ? 2 : 1)
    case .allow: core.answer(1)
    case .deny: core.answer(0)
    case .dismiss: core.answer(-1)
    }
  }
}
