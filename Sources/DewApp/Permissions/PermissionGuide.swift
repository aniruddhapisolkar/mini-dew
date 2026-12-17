import AVFoundation
import AppKit
import Observation
import os
import DewCore

/// Walks the user through a System Settings privacy switch (`SystemPermission`): opens Settings on the pane and docks a strip
/// below its window, following it as it moves (as the Finder guide sits below its panel; short of room, as low as the
/// screen allows, over the window's bottom only by what it's short),
/// saying the one thing to do there — drag Dew, a row like the list's, into a list that takes apps, else turn on the
/// switch next to Dew — sees the grant by itself, celebrates it, and brings the user back to where they were, where the
/// caller goes on (`onGranted`). A grant macOS only gives a reopened Dew gets
/// "Quit & Reopen", and the caller's resume is kept across it (`PermissionResume`).
///
/// One guide at a time: a new one replaces the one up (that one's caller hears `onCancel`).
@MainActor
@Observable
final class PermissionGuide {
  static let shared = PermissionGuide()

  struct Request {
    let permission: SystemPermission
    /// Opens System Settings (the import's, which its tests replace); nil: `PermissionGuide.openSettings`.
    var openSettings: (@MainActor (URL) -> Void)?
    /// The grant was seen (Dew is back in front): go on.
    var onGranted: @MainActor () -> Void = {}
    /// The user closed the guide without the grant.
    var onCancel: @MainActor () -> Void = {}
    /// Keeps what has to go on after a relaunch (`PermissionResume`): before "Quit & Reopen", and right away for a grant
    /// that needs one (macOS's own "Quit & Reopen" quits Dew without asking).
    var beforeRelaunch: (@MainActor () -> Void)?
    /// The caller's own "Quit & Reopen" (the import keeps its own resume); nil: Dew's.
    var relaunch: (@MainActor () -> Void)?
    /// How Dew sees the grant, when the caller knows better than `SystemPermission.status()` (Safari's folder).
    var isGranted: (@MainActor () -> Bool)?
    /// Dew comes back to the front with the grant (false: another switch follows on the next pane).
    var returnsToDew = true
    /// Where this switch is in a chain of them (the camera, then the microphone): "1 of 2"; nil alone.
    var step: (index: Int, count: Int)?
    /// The caller shows its own wait in Dew (the import's): back in Dew without the switch, the strip just hides. Else
    /// it stays up in Dew, saying the switch is still off, with "Open System Settings" / "Not now".
    var callerShowsWait = false
  }

  enum Phase: Equatable {
    /// System Settings is open on the pane; waiting for the switch.
    case waiting
    /// Seen: the check, then back to Dew.
    case granted
    /// Turned on, but macOS hands it over only to a reopened Dew.
    case needsRelaunch
  }

  private(set) var request: Request?
  private(set) var phase: Phase = .waiting
  /// Full Disk Access is on and macOS's own "Quit & Reopen" alert is up over System Settings (`macOSOffersNeedlessReopen`):
  /// the strip says to click Later, and Dew comes back once the alert is gone, so it isn't left behind Dew.
  private(set) var asksForLater = false
  /// Whether macOS's alert is up (`SystemSettingsWindow.alertIsUp`; tests replace it).
  @ObservationIgnored var alertIsUp: @MainActor () -> Bool = { SystemSettingsWindow.alertIsUp() }
  /// Whether System Settings (or a system agent over it) is in front, for the alert's watch (`isSettingsFront`; tests
  /// replace it).
  @ObservationIgnored var settingsIsFront: @MainActor () -> Bool = { PermissionGuide.isSettingsFront() }
  /// System Settings' window was found and the strip is docked to it (else it stands on its own).
  private(set) var isDocked = false
  /// System Settings was closed (or its window is gone) without the grant.
  private(set) var settingsGone = false
  /// The user came back to Dew without the switch (⌘Tab, the Dock, a click on a window): the strip stays up in Dew.
  private(set) var waitingInDew = false
  @ObservationIgnored private var sawSettings = false
  /// System Settings has been in front without its window since then (it's still opening it).
  @ObservationIgnored private var windowMissingSince: Date?
  /// How long the strip waits for System Settings' window before it stands on its own (another Space, full screen).
  static let windowWait: TimeInterval = 4
  /// How long after a Full Disk Access grant seen in System Settings the strip waits for macOS's alert before Dew comes
  /// back as for the rest.
  static let alertWait: TimeInterval = 2.5
  /// How long nothing is up over System Settings before its alert counts as gone.
  static let alertGap: TimeInterval = 0.6
  static let log = Logger(subsystem: "com.dewbrowser.macos", category: "permission-guide")
  static let openingToastID = "permissionGuide.opening"
  /// "Opening System Settings…" is said in Dew (`onOpening`) until the strip first shows.
  @ObservationIgnored private var saysOpening = false
  /// Says, in Dew, that System Settings is opening (true) or that it's up (false): set at launch (a toast).
  @ObservationIgnored var onOpening: (@MainActor (Bool) -> Void)?
  /// The strip's width: the pane's, in System Settings' window (`stripWidth(in:)`); on its own, a fixed one.
  private(set) var stripWidth: CGFloat = PermissionGuide.standaloneWidth
  static let standaloneWidth: CGFloat = 460

  @ObservationIgnored private var panel: PermissionGuidePanel?
  @ObservationIgnored private var tracker: Timer?
  @ObservationIgnored private var poller: Task<Void, Never>?
  @ObservationIgnored private var observers: [NSObjectProtocol] = []
  @ObservationIgnored private var appearanceObserver: NSObjectProtocol?
  /// The window the user was in, brought back with the grant.
  @ObservationIgnored private weak var returnWindow: NSWindow?
  /// The last request was granted and left System Settings in front for the next one (`returnsToDew` off).
  @ObservationIgnored private var handsOnWindow = false
  @ObservationIgnored private var lastSettingsFrame: NSRect?
  @ObservationIgnored private var missingSince: Date?
  @ObservationIgnored private var session = 0
  /// Scenarios and tests: shown in a set phase whatever app is in front (`preview`).
  @ObservationIgnored private var previewing = false

  /// Relaunches Dew (`CommandEnvironment.relaunchApp`, set at launch).
  @ObservationIgnored var relaunchApp: (@MainActor () -> Void)?
  /// Opens a System Settings pane. Automated runs record the URL instead (`opened`): a test never opens the real
  /// Settings on the Mac it runs on.
  @ObservationIgnored var openSettings: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
  /// The panes opened while `openSettings` records (tests).
  @ObservationIgnored var opened: [URL] = []
  /// Dew's palette (accent, glass, light / dark), set at launch; nil: the defaults.
  @ObservationIgnored var palette: (@MainActor () -> Palette?)?
  /// Where `PermissionResume` is kept (the profile's preferences).
  @ObservationIgnored var defaults: UserDefaults = .standard

  var isActive: Bool { request != nil }

  /// Shows the guide for `request` and opens System Settings on its pane. A permission macOS can still ask for itself
  /// (camera, microphone not decided yet) isn't for the guide: the caller asks.
  func present(_ request: Request) {
    // One already on, its check still playing: it's granted, not canceled (Dew Agent's voice waited on it and didn't start).
    // Not a step that hands on to another (a site's camera before its microphone): its `onGranted` would present the next
    // step from in here, then this request would cancel it. That one is canceled, as before.
    if let current = self.request, phase == .granted, current.returnsToDew { completeGranted(bringBack: false) }
    if self.request != nil { finish(cancelled: true) }
    session += 1
    self.request = request
    phase = .waiting
    asksForLater = false
    settingsGone = false
    waitingInDew = false
    sawSettings = false
    windowMissingSince = nil
    isDocked = false
    lastSettingsFrame = nil
    missingSince = nil
    // The microphone's step after the camera's comes with System Settings in front (no key or main window in Dew): it
    // brings back the window the camera's was asked from.
    returnWindow = NSApp.keyWindow ?? NSApp.mainWindow ?? (handsOnWindow ? returnWindow : nil)
    handsOnWindow = false
    // The strip shows with System Settings' window; until then Dew says it's opening (not when its window is up
    // already: the strip comes at once, and the toast would only flash).
    saysOpening = SystemSettingsWindow.frame() == nil
    if saysOpening { onOpening?(true) }
    if request.permission.macOSMayRelaunch {
      // macOS's own "Quit & Reopen" (shown as the switch goes on) quits Dew without asking us: what was going on is kept
      // from the start, and dropped if the guide is closed.
      request.beforeRelaunch?()
    }
    (request.openSettings ?? openSettings)(request.permission.settingsURL)
    showPanel()
    observeFront()
    startPolling()
    followFront()
  }

  /// The caller saw the grant itself (the import read Safari's folder).
  func noteGranted(_ permission: SystemPermission) {
    guard request?.permission == permission, phase == .waiting else { return }
    granted()
  }

  /// Closes the guide; its caller hears `onCancel` (if it wasn't granted).
  func cancel() { finish(cancelled: true) }

  /// The strip's ‹ (Codex's): back to Dew, where the window the user was in comes to the front; the caller goes on
  /// without the switch (`onCancel`), or with it once it's on.
  func backToDew() {
    if phase == .granted { return completeGranted(bringBack: true) }
    finish(cancelled: true)
    bringBack()
  }

  /// The caller stopped waiting for `permission` (its flow went away): the guide goes, quietly.
  func dismiss(_ permission: SystemPermission) {
    guard request?.permission == permission else { return }
    stop()
    request = nil
  }

  /// The guide's own "Open System Settings" (it was closed).
  func reopenSettings() {
    guard let request else { return }
    settingsGone = false
    waitingInDew = false
    sawSettings = false
    windowMissingSince = nil
    missingSince = Date()
    placeAgain(after: Self.missingWait + 0.1)
    (request.openSettings ?? openSettings)(request.permission.settingsURL)
  }

  /// "Quit & Reopen": the caller keeps what goes on after, then Dew relaunches.
  func relaunch() {
    guard let request else { return }
    if !request.permission.macOSMayRelaunch { request.beforeRelaunch?() }
    stop()
    self.request = nil
    if let relaunch = request.relaunch { relaunch() } else if let relaunchApp { relaunchApp() } else { NSApp.terminate(nil) }
  }

  /// "Done" for a switch Dew can't see without trying (Files & Folders): back to Dew, whose caller tries again.
  func returnToDew() {
    guard let request else { return }
    let onGranted = request.onGranted
    stop()
    self.request = nil
    bringBack()
    onGranted()
  }

  // MARK: Callers

  /// Camera / microphone for something Dew does itself (Dew Agent voice): macOS's own prompt if it hasn't asked yet, the
  /// guide if the switch is off; `then(true)` once Dew may use it.
  func ensure(_ permission: SystemPermission, then: @escaping @MainActor (Bool) -> Void) {
    switch permission.status() {
    case .granted: then(true)
    case .notDetermined:
      let type: AVMediaType = permission == .camera ? .video : .audio
      Task { @MainActor in then(await AVCaptureDevice.requestAccess(for: type)) }
    case .denied:
      present(Request(permission: permission, onGranted: { then(true) }, onCancel: { then(false) }))
    case .restricted, .unknown:
      then(false)
    }
  }

  /// A site's capture kinds macOS stands in the way of (`DewEngineBootstrap.systemMediaAccessHandler`): the guide for
  /// each switch that's off — the camera, then the microphone — and the request goes on with what's on by then. Screen
  /// sharing: the guide through Screen Recording and "Quit & Reopen", the site noted for after the relaunch.
  /// Returns what takes the camera / microphone guide back, quietly, when the site's request goes away first (its page
  /// closed): `done` is then never called. The screen's stays (its request was refused already).
  @discardableResult
  func siteNeeds(_ kinds: Set<MediaCaptureKind>, site: URL?, done: @escaping @MainActor (Bool) -> Void) -> @MainActor () -> Void {
    let host = site?.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
    if kinds.contains(.screenVideo) || kinds.contains(.screenAudio) {
      let defaults = self.defaults
      present(Request(permission: .screenRecording, onCancel: { done(false) },
                      beforeRelaunch: { PermissionResume(permission: .screenRecording, site: host).save(in: defaults) }))
      return {}
    }
    var withdrawn = false
    var shown: Int?  // the guide's session for this site's switch
    var queue: [SystemPermission] = []
    if kinds.contains(.camera) { queue.append(.camera) }
    if kinds.contains(.microphone) { queue.append(.microphone) }
    let count = queue.count
    func next() {
      guard !withdrawn else { return }
      guard let permission = queue.first else { return done(true) }
      queue.removeFirst()
      let index = count - queue.count
      var request = Request(permission: permission, onGranted: { next() },
                            // Not now for this one: the request goes on with what is on.
                            onCancel: { done(false) })
      // The microphone's pane next: System Settings stays in front.
      request.returnsToDew = queue.isEmpty
      if count > 1 { request.step = (index, count) }
      present(request)
      shown = session
    }
    next()
    return { [weak self] in
      withdrawn = true
      guard let self, let shown, self.session == shown, let permission = self.request?.permission else { return }
      self.dismiss(permission)
    }
  }

  /// After a "Quit & Reopen" the guide asked for: says the permission is on now, and what to do on the site.
  func noteAfterRelaunch(toast: (ToastRequest) -> Void) {
    guard let resume = PermissionResume.take(from: defaults), resume.permission == .screenRecording,
          SystemPermission.screenRecording.status() == .granted else { return }
    toast(ToastRequest(id: "permissionGuide.resumed",
                       title: resume.site.map { "You can share your screen on \($0) now" } ?? "You can share your screen now",
                       subtitle: "If macOS asks again, click Allow.", icon: "rectangle.inset.filled.badge.record", sentiment: .positive))
  }

  /// Scenarios and tests: the guide up for `request` (nothing opened, nothing polled), held in `phase`, shown wherever the
  /// user is — docked in `settingsFrame` when given, else on its own.
  func preview(_ request: Request, phase: Phase, settingsGone: Bool = false, waitingInDew: Bool = false, asksForLater: Bool = false,
               settingsFrame: NSRect? = nil) {
    if self.request != nil { stop() }
    session += 1
    self.request = request
    self.phase = phase
    self.settingsGone = settingsGone
    self.waitingInDew = waitingInDew
    self.asksForLater = asksForLater
    previewing = true
    previewFrame = settingsFrame
    showPanel()
  }
  @ObservationIgnored private var previewFrame: NSRect?

  /// The guide's window, while it's up (tests, snapshots).
  var window: NSWindow? { panel }

  // MARK: Detection

  private func isGrantedNow() -> Bool {
    guard let request else { return false }
    if let check = request.isGranted { return check() }
    return request.permission.status() == .granted
  }

  /// Checks twice a second while the guide is up, whatever is in front (each check is a status read or one folder
  /// listing: a grant that doesn't come through System Settings is seen too), and at once as any app comes to the front
  /// or System Settings opens or quits (`frontChanged`). Files & Folders isn't checked: a turned-down read brings a
  /// notice; the user says "Done".
  private func startPolling() {
    poller?.cancel()
    guard let request, request.permission.canPoll else { return }
    let current = session
    poller = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        guard let self, self.session == current, self.phase == .waiting else { return }
        if self.isGrantedNow() {
          self.granted()
          return
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
      }
    }
  }

  private func granted() {
    guard let request, phase == .waiting else { return }
    poller?.cancel()
    // The strip shows the check or "Quit & Reopen" wherever the user is now, not only once something else places it
    // (System Settings isn't followed while another app is in front: `followFront`).
    defer { place() }
    if request.permission.grantNeedsRelaunch {
      phase = .needsRelaunch
      return
    }
    phase = .granted
    let current = session
    // Full Disk Access: macOS may put up its own "Quit & Reopen" though Dew has it already (seen: Dew
    // came back over it, the alert left behind). It comes with the switch, over System Settings: the grant seen there,
    // the strip says to click Later while the alert is up, and Dew comes back once it's gone; no alert within a moment,
    // as for the rest. Seen with Dew in front (back by the Dock, any alert behind it), there's nothing to click Later on
    // in sight: as for the rest. The user going to another app meanwhile ends it there.
    let watchesAlert = request.permission.macOSOffersNeedlessReopen && settingsIsFront()
    // The check and its burst play (`PermissionGuideView`), then the user is back where they were and the caller goes on.
    Task { @MainActor [weak self] in
      let start = Date()
      /// When macOS's alert (or the password prompt before it) was last seen up.
      var alertSeen: Date?
      var noAlert = false
      while true {
        try? await Task.sleep(nanoseconds: 200_000_000)
        guard let self, self.session == current, self.request != nil else { return }
        let elapsed = Date().timeIntervalSince(start)
        guard watchesAlert else {
          if elapsed >= 1.3 { break } else { continue }
        }
        if !self.settingsIsFront() { return self.completeGranted(bringBack: false) }
        if self.alertIsUp() {
          if alertSeen == nil { Self.log.notice("macOS's reopen alert is up \(elapsed, format: .fixed(precision: 1)) s after the grant was seen") }
          alertSeen = Date()
          if !self.asksForLater { self.asksForLater = true }
        } else if let alertSeen {
          // Gone for a moment, not between two windows (the password prompt fading out, then the alert).
          if Date().timeIntervalSince(alertSeen) >= Self.alertGap { break }
        } else if elapsed >= Self.alertWait {
          Self.log.notice("no reopen alert within \(Self.alertWait, format: .fixed(precision: 1)) s of the grant")
          noAlert = true
          break
        }
      }
      guard let self, self.session == current, let request = self.request else { return }
      let alertIsUp = self.alertIsUp
      // The person gone to another app meanwhile (⌘Tab to Slack) stays there, as with Full Disk Access's alert.
      self.completeGranted(bringBack: request.returnsToDew && (self.settingsIsFront() || NSRunningApplication.current.isActive))
      guard noAlert else { return }
      // An alert later than the wait is left behind Dew: logged, to see if the wait should be longer.
      try? await Task.sleep(nanoseconds: 3_000_000_000)
      if alertIsUp() { Self.log.notice("macOS's reopen alert came after the wait, behind Dew") }
    }
  }

  private func completeGranted(bringBack: Bool) {
    guard let request else { return }
    stop()
    self.request = nil
    handsOnWindow = !request.returnsToDew
    if bringBack { self.bringBack() }
    request.onGranted()
  }

  /// System Settings in front, or a system agent over it (the password / Touch ID prompt after a drop, a macOS alert):
  /// not Dew, not another app the user went to.
  static func isSettingsFront() -> Bool {
    let front = NSWorkspace.shared.frontmostApplication
    return front?.bundleIdentifier == SystemSettingsWindow.bundleID
      || (front.map { $0.activationPolicy != .regular && $0 != NSRunningApplication.current } ?? false)
  }

  private func bringBack() {
    AppActivation.activate(ignoringOtherApps: true)
    if let window = returnWindow, window.isVisible { window.makeKeyAndOrderFront(nil) }
  }

  private func finish(cancelled: Bool) {
    guard let request else { return }
    stop()
    self.request = nil
    if cancelled {
      if request.permission.grantNeedsRelaunch { PermissionResume.clear(in: defaults) }
      request.onCancel()
    }
  }

  private func stop() {
    session += 1
    poller?.cancel()
    poller = nil
    previewing = false
    previewFrame = nil
    asksForLater = false
    tracker?.invalidate()
    tracker = nil
    if saysOpening {
      saysOpening = false
      onOpening?(false)
    }
    for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    observers = []
    if let appearanceObserver { DistributedNotificationCenter.default().removeObserver(appearanceObserver) }
    appearanceObserver = nil
    panel?.orderOut(nil)
    panel = nil
  }

  // MARK: Placement

  private func showPanel() {
    let panel = PermissionGuidePanel()
    // Dew's palette for its accent only: the strip follows the Mac's appearance, as System Settings does.
    panel.appearance = Self.systemAppearance
    self.panel = panel
    place()
  }

  /// How long System Settings may be missing (not opened yet, or quit) before the guide says so (`settingsGone`).
  static let missingWait: TimeInterval = 2.5

  /// Follows what's in front for as long as the guide is up: an app coming to the front, System Settings opening or
  /// quitting (`frontChanged`).
  private func observeFront() {
    let center = NSWorkspace.shared.notificationCenter
    observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.frontChanged() }
    })
    let settings = SystemSettingsWindow.bundleID
    for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
      observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        let app = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
        guard app == settings else { return }
        MainActor.assumeIsolated { self?.frontChanged() }
      })
    }
    // The Mac's appearance switched while the strip is up: it follows, as System Settings does.
    appearanceObserver = DistributedNotificationCenter.default().addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
                                                                            object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.panel?.appearance = Self.systemAppearance }
    }
  }

  /// Another app came to the front, or System Settings opened or quit: a switch turned on just before is seen now, not up
  /// to half a second later (`startPolling`), and System Settings is followed only while it's in front (`followFront`).
  func frontChanged() {
    guard let request else { return }
    if phase == .waiting, request.permission.canPoll, isGrantedNow() { granted() }
    followFront()
  }

  /// While System Settings (or a system agent over it) is in front: its window followed 30 times a second (the window
  /// server's list: no permission needed, about a millisecond a read). Otherwise it isn't: the strip is placed once now,
  /// and again only as something changes (`frontChanged`), so it never floats over Dew or what the user went to. The
  /// switch's check runs either way (`startPolling`).
  private func followFront() {
    guard request != nil, !previewing else { return }
    if settingsIsFront() {
      if tracker == nil {
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
          MainActor.assumeIsolated { self?.place() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tracker = timer
      }
    } else {
      tracker?.invalidate()
      tracker = nil
    }
    place()
  }

  /// The strip placed again in `seconds` while nothing follows System Settings (its wait for System Settings to open).
  private func placeAgain(after seconds: TimeInterval) {
    let current = session
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.session == current, self.tracker == nil else { return }
        self.place()
      }
    }
  }

  private func place() {
    guard let panel else { return }
    if previewing {
      let hosting = content(of: panel)
      let width = previewFrame.map(Self.stripWidth(in:)) ?? Self.standaloneWidth
      if stripWidth != width { stripWidth = width; hosting.layoutSubtreeIfNeeded() }
      panel.setFrame(Self.placement(for: hosting.fittingSize, in: previewFrame), display: true)
      panel.orderFrontRegardless()
      return
    }
    let settingsFront = Self.isSettingsFront()
    let running = SystemSettingsWindow.app != nil
    if running {
      missingSince = nil
      settingsGone = false
    } else if phase == .waiting {
      // Never opened (or quit): after a moment the guide says so and offers it again.
      if missingSince == nil {
        missingSince = Date()
        placeAgain(after: Self.missingWait + 0.1)
      }
      if let since = missingSince, Date().timeIntervalSince(since) > Self.missingWait { settingsGone = true }
    }
    if settingsFront { sawSettings = true }
    // Back in Dew without the switch, after System Settings was up: the request still waits, so the strip says so in Dew
    // (unless its caller shows its own wait there, as the import does).
    let inDew = phase == .waiting && sawSettings && !settingsGone && NSRunningApplication.current.isActive
      && request?.callerShowsWait == false
    if waitingInDew != inDew { waitingInDew = inDew }
    // While waiting it shows over System Settings, or in Dew as above — never over another app the user went to — or on
    // its own once Settings is gone; the check and "Quit & Reopen" stay up wherever the user is.
    let frame = running && !inDew ? SystemSettingsWindow.frame() : nil
    // System Settings in front without its window yet: it's still opening it, and the strip comes with it. Only a window
    // that doesn't come (another Space, full screen) leaves the strip on its own, after a while.
    var awaitingWindow = false
    if phase == .waiting, settingsFront, frame == nil, !inDew, !settingsGone {
      if windowMissingSince == nil { windowMissingSince = Date() }
      awaitingWindow = Date().timeIntervalSince(windowMissingSince ?? Date()) < Self.windowWait
    } else if frame != nil {
      windowMissingSince = nil
    }
    let show = (phase != .waiting || settingsFront || settingsGone || inDew) && !awaitingWindow
    guard show else {
      if panel.isVisible { panel.orderOut(nil) }
      return
    }
    if saysOpening {
      saysOpening = false
      onOpening?(false)
    }
    let hosting = content(of: panel)
    isDocked = frame != nil
    lastSettingsFrame = frame ?? lastSettingsFrame
    let window = frame ?? (phase == .waiting ? nil : lastSettingsFrame)
    let width = window.map(Self.stripWidth(in:)) ?? Self.standaloneWidth
    if stripWidth != width {
      stripWidth = width
      hosting.layoutSubtreeIfNeeded()
    }
    let size = hosting.fittingSize
    let target = Self.placement(for: size, in: window)
    if panel.frame != target {
      panel.setFrame(target, display: true)
      panel.invalidateShadow()
    }
    if !panel.isVisible { panel.orderFrontRegardless() }
  }

  /// The left part of System Settings' window that is its sidebar (macOS 26: about 250 pt of 715); the panes' lists are
  /// right of it.
  static let settingsSidebarWidth: CGFloat = 250
  /// How far the strip reaches over the sidebar (Codex's: its ‹ sits under the sidebar's edge), and its inset above the
  /// Dock and, over the window, from its right edge.
  static let stripOverhang: CGFloat = 46
  static let stripInset: CGFloat = 8
  /// The gap between System Settings' window and the strip below it (the Finder guide's, `ImportFolderGuide`).
  static let stripGap: CGFloat = 10

  /// The strip's width in System Settings' `window`: the pane's, plus its overhang over the sidebar.
  static func stripWidth(in window: NSRect) -> CGFloat {
    max(360, window.width - settingsSidebarWidth + stripOverhang - stripInset)
  }

  /// Where the strip goes: under System Settings' `window`, a gap below it, its right edge on the window's and its left
  /// just over the sidebar's edge, so its arrow is under the pane's list (below the window, as the Finder guide is
  /// below its panel). Short of room below on the window's screen (`visible`: the window low on the screen or over the
  /// Dock), it sits as low as the screen allows, the inset above the Dock, over the window's bottom only by what it's
  /// short; a window zoomed to the screen's height has it inside along its bottom, 8 pt in. Over the window its right
  /// edge comes in with it, up to the inset, off the
  /// window's rounded corner. The list stays above it either way, so the line's "above" and the arrow hold. Kept on
  /// the screen sideways (a window pushed past the screen's edge). Without the window: the top right of the screen with
  /// the pointer.
  static func placement(for size: CGSize, in window: NSRect?, visible: NSRect? = nil) -> NSRect {
    guard let window else {
      let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
      let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
      return NSRect(x: visible.maxX - size.width - 20, y: visible.maxY - size.height - 20, width: size.width, height: size.height)
    }
    let visible = visible ?? visibleFrame(around: window)
    let y = max(window.minY - stripGap - size.height, visible.minY + stripInset)
    let overlap = max(0, y + size.height - window.minY)
    let x = window.maxX - size.width - min(overlap, stripInset)
    return NSRect(x: min(max(x, visible.minX), visible.maxX - size.width), y: y, width: size.width, height: size.height)
  }

  /// The visible part (without the menu bar and the Dock) of the screen with most of `window` on it; none of it on any
  /// screen: the main one's. `screens`: each screen's frame and visible part (tests give their own).
  static func visibleFrame(around window: NSRect,
                           screens: [(frame: NSRect, visible: NSRect)] = NSScreen.screens.map { ($0.frame, $0.visibleFrame) }) -> NSRect {
    func overlap(_ frame: NSRect) -> CGFloat {
      let part = frame.intersection(window)
      return part.isNull ? 0 : part.width * part.height
    }
    if let best = screens.max(by: { overlap($0.frame) < overlap($1.frame) }), overlap(best.frame) > 0 { return best.visible }
    return NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
  }

  /// The Mac's own appearance (System Settings follows it; Dew's windows may follow Dew's theme instead).
  static var systemAppearance: NSAppearance? {
    if let appearanceOverride { return appearanceOverride }
    return NSAppearance(named: UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? .darkAqua : .aqua)
  }
  /// Scenarios: the strip in this appearance whatever the Mac's.
  static var appearanceOverride: NSAppearance?

}

/// The guide's window: floats over System Settings while it's in front, never takes the keyboard or makes Dew active (a
/// drag from it or a click on it leaves System Settings in front), on whichever Space is shown.
final class PermissionGuidePanel: NSPanel {
  init() {
    super.init(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200), styleMask: [.borderless, .nonactivatingPanel],
               backing: .buffered, defer: false)
    isFloatingPanel = true
    level = .floating
    hidesOnDeactivate = false
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true
    isReleasedWhenClosed = false
    isMovableByWindowBackground = false
    becomesKeyOnlyIfNeeded = true
    // Not `.transient`: Stage Manager would pull it aside with Dew's windows. Background test runs keep it on their
    // own desktop.
    collectionBehavior = TestLaunch.keepsOwnDesktop ? [.fullScreenAuxiliary, .ignoresCycle] : [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}
