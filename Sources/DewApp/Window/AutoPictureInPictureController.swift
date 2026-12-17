import AppKit
import DewCore
import Observation

/// Automatic Picture in Picture (Settings › Pages & Links), for every window: which pages are in sight, which of them
/// went out of sight in a way that counts, and the pages' answers, given to `AutoPictureInPicture`, whose actions it
/// carries out.
///
/// Shown: in a main window's panes or its full-screen windows, or in a mini-window, while that window isn't minimized.
/// In sight: shown, its window can be seen (`occlusionState`: not fully covered, on this desktop, not behind another
/// app's full screen), and with another app in front, other apps' windows cover less than `coveredShare` of its video.
/// A page leaves in Dew (`.page`) when a main window that showed it stops showing it and is still open (another page or
/// workspace there, the window minimized), or when its mini-window is minimized; it goes out of sight (`.sight`) when
/// still shown but no longer in sight. Pages that go off screen with their window closing, a mini-window ending, or
/// behind the sign-in card or setup don't float; nor after quit or an account switch (`stop`); nor while the screen is
/// locked, asleep or under the screen saver. Dew hidden (⌘H) is out of sight too: Chromium's floating window stays on
/// screen through a hide (set where the engine reshapes it), as the system's does for WebKit pages. A click on Chromium's
/// floating window (its buttons, a drag) makes Dew the active app with the float taking the keyboard: that isn't coming
/// back to the page, so the float stays; a click or key of the person's in another of Dew's windows is
/// (`activeThroughFloat`). A float Dew closes waits for the mouse button to be up, so a press or drag on it ends first.
///
/// The float's own minimize and close, pressed from another app, keep that app in front (`floatClosing`, Chromium patch
/// 0094): the front goes back to it before the float closes, so no browser window comes forward over it. Either one, from
/// anywhere, holds the page back from floating again on its own (`AutoPictureInPicture.closedByPerson`).
///
/// Coverage is read 0.5 s after Dew goes to the back (once the other app's windows have come forward; at the switch
/// itself they usually aren't yet), when a window's occlusion changes, the desktop does or another app comes forward,
/// hides, shows or quits, and once a second while it could matter (`coverageCheckNeeded`: Dew in the background, a video
/// that may float playing in sight in a window that can be seen, nothing floating, the screen on). That last read runs
/// off the main thread (`AutoPictureInPictureCoverageWatch`) and wakes it only when the video's coverage changes: it
/// finds another app's window moved over the video later on.
@MainActor
final class AutoPictureInPictureController {
  private unowned let services: AppServices
  private var rule = AutoPictureInPicture()
  /// Each page shown, and where: leaving it counts while that main window stays open, or while that mini-window is
  /// minimized (not closed).
  private var shownIn: [UUID: Place] = [:]
  /// Each page waiting to float, where it was and how it left: its window closed meanwhile (or out of the Dock), it
  /// doesn't.
  private var leftFrom: [UUID: (place: Place, leave: AutoPictureInPicture.Leave)] = [:]
  /// Pages Dew put in Picture in Picture whose window has been seen open: one closed after that is no longer Dew's.
  private var seenFloating: Set<UUID> = []
  /// Where each playing page's video is in its view, read from the page the first time another app's window overlaps
  /// the page, and kept while the page's document, size and scrolling stay as they were (`VideoPlace.Key`) and the same
  /// windows lie over it; until then, the page's own view stands in for it. Asked again when the windows over the page
  /// change (the page may have moved its video meanwhile, as content above it loads), and forgotten when Dew goes to the
  /// back (it may have moved while the person was in Dew).
  private var videoPlaces: [UUID: VideoPlace] = [:]
  /// Pages being asked for their video's place.
  private var videoPlacesAsked: Set<UUID> = []

  private struct VideoPlace {
    struct Key: Equatable {
      var document: Int
      var size: CGSize
      var scrolls: Int
    }
    var key: Key
    /// In the page's view; nil: no video heard there when asked.
    var inView: NSRect?
    /// Other apps' windows over the page when it was asked.
    var covers: [CGRect]
  }
  /// The windows on screen, front to back, as last read (off the main thread: the window server can take tens of
  /// milliseconds to answer while another app comes forward); nil until a read after Dew went to the back.
  private var windowList: [WindowEntry]?
  /// A read under way, and what waits for the next one (asked while one was under way: it needs a list read after).
  private var readingWindows = false
  private var afterRead: [@MainActor () -> Void] = []
  private var wake: Task<Void, Never>?
  private var settle: Task<Void, Never>?
  /// The once-a-second coverage read, off the main thread (`updateCoverageCheck`).
  private lazy var coverageWatch = AutoPictureInPictureCoverageWatch { [weak self] in
    MainActor.assumeIsolated { self?.coverageMayHaveChanged() }
  }
  /// It watches pages now.
  private var watchingCoverage = false
  /// The pages in sight at the last look.
  private var seenNow: Set<UUID> = []
  /// Counts the watches on the watched pages' state: only the latest asks again.
  private var pageWatchSerial = 0

  private var refreshQueued = false
  private var observers: [any NSObjectProtocol] = []
  private var distributedObservers: [any NSObjectProtocol] = []
  private var stopped = false
  /// The screen is locked, asleep or under the screen saver: nobody sees anything, nothing floats.
  private var screenLocked = false, displaysAsleep = false, screenSaver = false
  /// Floats anything at all. Not in E2E runs (`DEW_E2E_AUTO_PIP=1`, or a test that sets it, turns it on): their pages
  /// left playing would float a window over every desktop, the person's included.
  var isArmed = !TestLaunch.isE2E() || ProcessInfo.processInfo.environment["DEW_E2E_AUTO_PIP"] == "1"
  /// Counts the watches on the floating pages: only the latest asks again.
  private var watchSerial = 0
  /// The app the person was in last, other than Dew: a float closed from there gives it the front back.
  private var previousApp: NSRunningApplication?
  /// A float's close waiting for Dew to go to the back (`floatClosing`), and which one.
  private var closeInBack: (serial: Int, close: @MainActor () -> Void)?
  private var closeSerial = 0
  /// The engine's float asks before its own minimize or close closes it (`floatClosing`); without it, those close at
  /// once and hold nothing back.
  private(set) var asksBeforeClose = false
  /// The longest a float's close waits for Dew to go to the back: past it, the float closes all the same.
  private static let closeWait: Duration = .milliseconds(250)

  /// A main window or a page's mini-window, held weakly.
  @MainActor private struct Place {
    weak var app: AppState?
    weak var miniWindow: NSWindow?
    var window: NSWindow? { app?.window ?? miniWindow }
  }

  init(services: AppServices) {
    self.services = services
  }

  func start() {
    let runtime = services.runtime
    let previous = runtime.onVisibleTabsChanged
    runtime.onVisibleTabsChanged = { [weak self] tabs in
      previous?(tabs)
      self?.refresh()
    }
    let center = NotificationCenter.default
    let observe = { [weak self] (center: NotificationCenter, name: Notification.Name, body: @escaping @MainActor (AutoPictureInPictureController) -> Void) in
      self?.observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { if let self { body(self) } }
      })
    }
    for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
      observe(center, name) { $0.refresh() }
    }
    // A window's occlusion changes in bursts (every window of a switch): one look for each burst.
    observe(center, NSWindow.didChangeOcclusionStateNotification) { $0.lookAgain() }
    observe(center, NSApplication.didResignActiveNotification) { $0.wentToTheBack() }
    // How Dew is becoming active, read while AppKit handles the activation event (as `OrderBehindOtherApps` does).
    observe(center, NSApplication.willBecomeActiveNotification) { controller in
      let event = NSApp.currentEvent
      let input = event.map { [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].contains($0.type) } ?? false
      controller.activation = (DewActivation.of(event), Self.isFloat(event?.window), input, event?.window?.windowNumber)
    }
    // Back by a click on one of its windows, the others may still lie under other apps' windows: one taking the keyboard
    // (the person clicked it) has them read again.
    observe(center, NSWindow.didBecomeKeyNotification) { if $0.frontOnly != nil { $0.lookAgain() } }
    observe(center, NSApplication.didBecomeActiveNotification) { $0.cameToTheFront() }
    let workspace = NSWorkspace.shared.notificationCenter
    observe(workspace, NSWorkspace.activeSpaceDidChangeNotification) { $0.lookAgain() }
    observers.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil,
                                           queue: .main) { [weak self] note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      MainActor.assumeIsolated {
        if let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier { self?.previousApp = app }
      }
    })
    asksBeforeClose = services.engine.setPictureInPictureCloseHandler { [weak self] pause, close in
      self?.floatClosing(pause: pause, close: close) ?? false
    }
    // Another app came forward, hid, showed or quit (Dew in the back): its windows may cover the video now, or not.
    for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                 NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
      observe(workspace, name) { if !$0.personInDew || $0.frontOnly != nil { $0.lookAgain() } }
    }
    // Dew's own window moved or resized while a page is watched: the page's place on screen changed.
    for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
      observe(center, name) { if $0.watchingCoverage { $0.queueRefresh() } }
    }
    observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.displaysAsleep = true; $0.queueRefresh() }
    observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.displaysAsleep = false; $0.queueRefresh() }
    let distributed = DistributedNotificationCenter.default()
    for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
      distributedObservers.append(distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.screenLocked = locked; self?.queueRefresh() }
      })
    }
    for (name, on) in [("com.apple.screensaver.didstart", true), ("com.apple.screensaver.didstop", false)] {
      distributedObservers.append(distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.screenSaver = on; self?.queueRefresh() }
      })
    }
  }

  /// Quitting or switching accounts: nothing more floats, and nothing Dew opened is followed.
  func stop() {
    stopped = true
    services.engine.setPictureInPictureCloseHandler(nil)
    asksBeforeClose = false
    if let pending = closeInBack {
      closeInBack = nil
      pending.close()
    }
    previousApp = nil
    wake?.cancel()
    wake = nil
    coverageWatch.watch([])
    watchingCoverage = false
    pageWatchSerial &+= 1
    settle?.cancel()
    settle = nil
    activeThroughFloat = false
    frontOnly = nil
    outWake?.cancel()
    outWake = nil
    outNow = []
    outSince = [:]
    outOfSight.update(ids: [], waiting: [])
    rule.reset()
    shownIn = [:]
    leftFrom = [:]
    seenFloating = []
    videoPlaces = [:]
    videoPlacesAsked = []
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
    for observer in distributedObservers { DistributedNotificationCenter.default().removeObserver(observer) }
    observers = []
    distributedObservers = []
  }

  // MARK: Watching

  private func queueRefresh() {
    guard !refreshQueued, !stopped else { return }
    refreshQueued = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.refreshQueued = false
      self.refresh()
    }
  }

  /// Another app came forward: a look now (a window no longer seen at all), and one with the windows on screen once that
  /// app's are up.
  private func wentToTheBack() {
    if let pending = closeInBack {
      closeInBack = nil
      pending.close()
    }
    activeThroughFloat = false
    frontOnly = nil
    videoPlaces = [:]
    refresh()
    settle?.cancel()
    settle = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(0.5))
      guard !Task.isCancelled, let self, self.coverageReadsOn else { return }
      self.readWindows { [weak self] in self?.refresh() }
    }
  }

  /// Windows are read (for partial cover), and the player card told about floats out of sight, only with the setting on
  /// (and armed): off, nothing reads them, and the card is as it was without the setting.
  private var coverageReadsOn: Bool { isArmed && services.preferences.automaticPictureInPicture }

  /// The pages whose video floats, or is about to, while still shown in a window (covered, on another desktop, Dew
  /// hidden), for the player card: it shows for them as for a page the window doesn't show, from when the float opens
  /// until it closes, whatever covers the page meanwhile (`updateOutOfSight`).
  let outOfSight = PagesOutOfSight()
  /// The pages shown but out of sight at the last look.
  private var outNow: Set<UUID> = []
  /// Each page whose float is coming, since when (with the setting on).
  private var outSince: [UUID: Date] = [:]
  private var outWake: Task<Void, Never>?
  /// A page counts as out of sight for the card this long after it went: the card comes `NowPlayingBoard.showDelay`
  /// after that, as its video floats (`AutoPictureInPicture.sightDelay`).
  private static let cardLead = AutoPictureInPicture.sightDelay - NowPlayingBoard.showDelay

  /// Dew is the active app only through a click on a floating video (Chromium's float takes the keyboard): its play,
  /// pause and other buttons, a drag. That isn't coming back to the page: the float stays, the page still out of sight.
  /// Ends when the person clicks or types in another of Dew's windows (`personMonitor`), comes back by ⌘-Tab, the Dock, a
  /// link or the float's back to tab (`cameBackByBackToTab`), or Dew goes to the back. Not when one of Dew's windows takes the keyboard by itself: AppKit's own activation
  /// gives it back to the browser window a moment after the click, while the button is still on the float.
  private var activeThroughFloat = false {
    didSet {
      guard activeThroughFloat != oldValue else { return }
      if let personMonitor { NSEvent.removeMonitor(personMonitor) }
      personMonitor = nil
      guard activeThroughFloat else { return }
      // Pointer action: none — observes a return to the window without handling the click.
      personMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
        let number = event.windowNumber
        MainActor.assumeIsolated {
          // In one of Dew's windows other than the float: the person is back (after the event, which goes where it was made).
          guard let self, self.activeThroughFloat, let window = NSApp.window(withWindowNumber: number), !Self.isFloat(window) else { return }
          DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { if self?.activeThroughFloat == true { self?.cameBack(front: number) } }
          }
        }
        return event
      }
    }
  }
  /// Watches for the person's own click or key in Dew while `activeThroughFloat`.
  private var personMonitor: Any?
  /// The activation under way (`willBecomeActiveNotification`): how, whether its event was on the float, whether that
  /// event was the person's click or key, and the window it was in.
  private var activation: (how: DewActivation, onFloat: Bool, input: Bool, window: Int?)?
  /// The last activation the person's own click or key decided: whether it was on the float, when, and in which window.
  /// A click makes Dew active in two steps (the click, then AppKit's application-activated event about 0.1 s later, which
  /// gives the keyboard back to the window Dew had key last, the float after a click on it): the second keeps the
  /// click's answer.
  private var lastInputActivation: (onFloat: Bool, at: TimeInterval, window: Int?)?
  /// Back in Dew with only one window brought forward (a click in it; nil: with every window, by ⌘-Tab, the Dock or a
  /// link): the person is back with the pages that one shows, and with another window's only once a fresh read finds no
  /// other app's window over its video. -1: none of them is known to have come forward (no click or key to go by). Only
  /// while a float Dew opened out of sight is up for a page in another window (`floatElsewhere`): with none, Dew in
  /// front counts as in sight, as by ⌘-Tab.
  private var frontOnly: Int?

  /// A float Dew opened out of sight is up for a page shown in a window other than `front`.
  private func floatElsewhere(than front: Int) -> Bool {
    rule.opened.contains { id, leave in
      leave == .sight && shownIn[id]?.window.map { $0.windowNumber != front } == true
    }
  }

  /// The floating video's own minimize or close (`pause`), asked before Chromium closes it: its page is held back from
  /// floating again on its own. With Dew active only through a click on the float, the front goes back to the app the
  /// person was in, and the float closes once Dew is in the back (`wentToTheBack`, or after `closeWait`): closed while
  /// Dew is still the active app, macOS brings a browser window forward over that app, and gives it the keyboard.
  /// Otherwise (Dew in front at the click, that app gone) it closes now, as before.
  private func floatClosing(pause: Bool, close: @escaping @MainActor () -> Void) -> Bool {
    guard !stopped else { return false }
    let runtime = services.runtime
    for id in runtime.pictureInPictureTabIDs {
      rule.closedByPerson(id, address: AutoPictureInPicture.address(of: runtime.anyTab(withID: id)?.url))
    }
    queueRefresh()
    // A second press while the first one's close waits (the click made Dew active again): the float closes with the
    // first, a close after a minimize pausing it, and the front goes back again. Closed now, Dew active, a browser window
    // would come forward.
    if let pending = closeInBack {
      if pause { closeInBack = (pending.serial, close) }
      if NSApp.isActive, let other = previousApp, !other.isTerminated {
        NSApp.yieldActivation(to: other)
        _ = other.activate()
      }
      return true
    }
    guard NSApp.isActive, activeThroughFloat, let other = previousApp, !other.isTerminated else { return false }
    NSApp.yieldActivation(to: other)
    guard other.activate() else { return false }
    closeSerial &+= 1
    let serial = closeSerial
    closeInBack = (serial, close)
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: Self.closeWait)
      // The controller gone (it closes what waits as it stops): the float closes all the same.
      guard let self else { close(); return }
      guard let pending = self.closeInBack, pending.serial == serial else { return }
      self.closeInBack = nil
      pending.close()
    }
    return true
  }

  /// Back to tab on a float brought `window` forward with its page (`BrowserWindows.bringPageForward`): the person is
  /// back, though the click that made Dew active was on the float. The click is forgotten too, so an activation it still
  /// has coming (Dew made active just now) isn't read as one through the float.
  func cameBackByBackToTab(in window: NSWindow) {
    guard !stopped else { return }
    lastInputActivation = nil
    activation = nil
    cameBack(front: window.windowNumber)
  }

  /// The person is in Dew: it's the active app, and not only through a click on a floating video.
  private var personInDew: Bool { NSApp.isActive && !activeThroughFloat }

  /// Chromium's floating video window (Picture in Picture), one of Dew's own windows.
  static func isFloat(_ window: NSWindow?) -> Bool {
    guard let window else { return false }
    return window.level == .floating && NSStringFromClass(type(of: window)).hasPrefix("NativeWidgetMac")
  }

  private func cameToTheFront() {
    // Made active by a click on the float: still in the back. A click or key elsewhere in Dew, ⌘-Tab or the Dock (every
    // window forward), or a link, is coming back, even when the float had the keyboard last. With no click or key to go
    // by (`open -a`, a launcher), the float having the keyboard decides.
    let how = activation?.how ?? .unknown, onFloat = activation?.onFloat == true, input = activation?.input == true
    let clicked = activation?.window
    activation = nil
    let now = ProcessInfo.processInfo.systemUptime
    let throughFloat: Bool, front: Int?
    if how == .allWindows || how == .link {
      throughFloat = false
      front = nil
    } else if input {
      throughFloat = onFloat
      front = clicked ?? -1
      lastInputActivation = (onFloat, now, clicked)
    } else if let last = lastInputActivation, now - last.at < 0.5 {
      throughFloat = last.onFloat
      front = last.window ?? -1
    } else {
      throughFloat = Self.isFloat(NSApp.keyWindow)
      front = -1
    }
    if throughFloat {
      activeThroughFloat = true
      queueRefresh()
      return
    }
    cameBack(front: front)
  }

  /// The person is back in Dew: with every window (`front` nil), or with the one window that came forward.
  private func cameBack(front: Int?) {
    activeThroughFloat = false
    settle?.cancel()
    settle = nil
    windowList = nil
    frontOnly = coverageReadsOn ? front.flatMap { floatElsewhere(than: $0) ? $0 : nil } : nil
    refresh()
    if frontOnly != nil { readWindows { [weak self] in self?.refresh() } }
  }

  /// A window's occlusion or the desktop changed: a look now, and with another app in front and a video playing, once more
  /// with a fresh window list.
  private func lookAgain() {
    queueRefresh()
    if needsWindows { readWindows { [weak self] in self?.refresh() } }
  }

  /// Coverage matters now: another app is in front and a shown page plays.
  private var needsWindows: Bool {
    guard coverageReadsOn, !personInDew || frontOnly != nil, !NSApp.isHidden else { return false }
    return shownIn.keys.contains { services.runtime.anyTab(withID: $0)?.liveState.mediaSession?.isPlaying == true }
  }

  /// Reads the windows on screen off the main thread, then runs `then` with them (one read at a time; asked meanwhile,
  /// `then` waits for the next read, which starts when this one ends, so it never runs on a list older than its ask).
  private func readWindows(then: @escaping @MainActor () -> Void) {
    afterRead.append(then)
    if !readingWindows { startRead() }
  }

  private func startRead() {
    readingWindows = true
    let waiting = afterRead
    afterRead = []
    Task { @MainActor [weak self] in
      let list = await Task.detached(priority: .userInitiated) { Self.windowsOnScreen() }.value
      guard let self, !self.stopped else { return }
      self.readingWindows = false
      self.windowList = self.personInDew && self.frontOnly == nil ? nil : list
      for body in waiting { body() }
      if !self.readingWindows, !self.afterRead.isEmpty { self.startRead() }
    }
  }

  private func refresh() {
    guard !stopped else { return }
    let gated = services.requiresSignIn || services.onboarding != nil
    let active = personInDew
    let now = Date()
    var places: [UUID: Place] = [:]
    if !gated {
      for app in services.windows.open where !app.isClosed {
        guard let window = app.window, !window.isMiniaturized else { continue }
        for tab in app.windowVisibleTabs { places[tab.id] = Place(app: app) }
      }
      let minis = services.miniWindows
      for tab in minis.tabs {
        guard let window = minis.window(for: tab.id), !window.isMiniaturized else { continue }
        if places[tab.id] == nil { places[tab.id] = Place(miniWindow: window) }
      }
    }
    var seen: Set<UUID> = [], back: Set<UUID> = []
    let reads = coverageReadsOn
    for (id, place) in places {
      // Dew hidden: none of its windows can be seen. A background test run's windows are on a desktop of their own,
      // never seen: open and out of the Dock is seen there.
      guard !NSApp.isHidden, let window = place.window,
            window.occlusionState.contains(.visible) || TestLaunch.keepsOwnDesktop else { continue }
      if active, frontOnly == nil || frontOnly == window.windowNumber {
        seen.insert(id)
        back.insert(id)
      } else if active {
        // Another of Dew's windows than the one that came forward: in sight, and the person back with it, by a fresh read
        // (until it comes, as it was and not back).
        if windowList == nil {
          if seenNow.contains(id) { seen.insert(id) }
        } else if !isCovered(id, in: window) {
          seen.insert(id)
          back.insert(id)
        }
      } else if !reads || !isCovered(id, in: window) {
        seen.insert(id)
      }
    }
    outNow = Set(places.keys).subtracting(seen)
    // The rule keeps only leaves of pages that were in sight.
    var left: [UUID: AutoPictureInPicture.Leave] = [:]
    if !gated {
      for (id, from) in shownIn where !seen.contains(id) {
        if places[id] == nil {
          guard stillLeft(id, from: from, .page) else { continue }
          left[id] = .page
          leftFrom[id] = (from, .page)
        } else if let place = places[id] {
          left[id] = .sight
          leftFrom[id] = (place, .sight)
        }
      }
    }
    shownIn = places
    seenNow = seen
    for id in seen { leftFrom[id] = nil }
    carryOut(rule.update(seen: seen, back: back, left: left, at: now))
    updateOutOfSight(at: now)
    // Back with the last of those floats (or it closed): Dew in front is in sight again, and nothing is read for it.
    if let front = frontOnly, !floatElsewhere(than: front) {
      frontOnly = nil
      windowList = nil
    }
    schedule()
    updateCoverageCheck()
  }

  /// Tells the player card which shown pages float: a page out of sight whose float is coming `cardLead` after it went,
  /// so its card comes with the float, and until then as waiting (the card holds off, as for a page seen: a mini-window's
  /// own occlusion says it's unseen at once); one Dew floated out of sight, until its float closes. Any other page is as
  /// without the setting: covering it brings no card. With the setting off, none.
  private func updateOutOfSight(at now: Date) {
    outWake?.cancel()
    outWake = nil
    let coming = rule.floatsComing(anyPictureInPicture: !services.runtime.pictureInPictureTabIDs.isEmpty) { [self] in page($0) }
    outSince = coverageReadsOn ? outNow.intersection(coming).reduce(into: [:]) { $0[$1] = outSince[$1] ?? now } : [:]
    var due: Set<UUID> = coverageReadsOn ? Set(rule.opened.filter { $0.value == .sight }.keys) : []
    var waiting: Set<UUID> = [], next: Date?
    for (id, since) in outSince {
      let at = since.addingTimeInterval(Self.cardLead)
      if at <= now {
        due.insert(id)
      } else {
        waiting.insert(id)
        next = min(next ?? at, at)
      }
    }
    outOfSight.update(ids: due, waiting: waiting)
    guard let next else { return }
    outWake = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(max(0.01, next.timeIntervalSinceNow)))
      guard !Task.isCancelled, let self, !self.stopped else { return }
      self.refresh()
    }
  }

  /// A coverage read once a second may be worth it: Dew is in the background (not hidden), the setting is on, nothing
  /// floats anywhere, and the screen is on. Which pages it watches is `coverageTargets`.
  private var coverageCheckNeeded: Bool {
    !stopped && isArmed && services.preferences.automaticPictureInPicture && !personInDew && !NSApp.isHidden
      && services.runtime.pictureInPictureTabIDs.isEmpty && !screenLocked && !displaysAsleep && !screenSaver
  }

  /// The pages in sight, in a window that can be seen, that play a video that may float: their windows, views and
  /// videos' places on screen.
  private func coverageTargets() -> [AutoPictureInPictureCoverageWatch.Target] {
    let runtime = services.runtime
    return seenNow.compactMap { id -> AutoPictureInPictureCoverageWatch.Target? in
      guard let window = shownIn[id]?.window, window.occlusionState.contains(.visible), page(id)?.qualifies == true,
            let tab = runtime.anyTab(withID: id), let view = screenRect(of: tab) else { return nil }
      guard let key = placeKey(of: tab), let place = videoPlaces[id], place.key == key else {
        return .init(id: id, window: CGWindowID(window.windowNumber), view: view, area: view, hasPlace: false)
      }
      // Asked, and no video heard there, or none of it in the page's view: nothing to watch.
      guard let inView = place.inView, let area = screenRect(of: tab, inView: inView)?.intersection(view),
            !area.isEmpty else { return nil }
      return .init(id: id, window: CGWindowID(window.windowNumber), view: view, area: area, hasPlace: true)
    }.sorted { $0.id.uuidString < $1.id.uuidString }
  }

  /// Gives the off-main read the pages to watch now (none ends it), and follows those pages' state while it runs.
  private func updateCoverageCheck() {
    let needed = coverageCheckNeeded
    // Dew in front (most looks): nothing watched, nothing to tell the read.
    guard needed || watchingCoverage else { return }
    let targets = needed ? coverageTargets() : []
    watchingCoverage = !targets.isEmpty
    coverageWatch.watch(targets)
    pageWatchSerial &+= 1
    if watchingCoverage { watchWatchedPages() }
  }

  /// While pages are watched: a change in what makes them worth watching (playing, muted, another document, Picture in
  /// Picture, full screen, its browser) looks again, instead of the read asking every second.
  private func watchWatchedPages() {
    let serial = pageWatchSerial
    let runtime = services.runtime
    let tabs = seenNow.compactMap { runtime.anyTab(withID: $0) }
    guard !tabs.isEmpty else { return }
    withObservationTracking {
      for tab in tabs {
        let live = tab.liveState
        _ = live.mediaSession; _ = live.isMuted; _ = live.documentGeneration; _ = live.isInPictureInPicture
        _ = live.isFullscreen; _ = live.inFullscreenWindow; _ = live.hasBrowser; _ = live.hasVideo
      }
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, !self.stopped, self.pageWatchSerial == serial else { return }
        self.queueRefresh()
      }
    }
  }

  /// The off-main read found a page's video covered or uncovered, or another app's window first over a page whose
  /// video's place isn't known: a look with the windows on screen now.
  private func coverageMayHaveChanged() {
    guard !stopped else { return }
    readWindows { [weak self] in self?.refresh() }
  }

  /// Settings' switch changed: the watch starts or ends with it.
  func settingChanged() { queueRefresh() }

  /// Other apps' windows in front of `window` cover `coveredShare` of the page's video (or of its view, until the page
  /// said where its video is), by the last window list read. Only for a page whose media plays: nothing else could
  /// float. No list yet, or the window not in it: not covered.
  private func isCovered(_ id: UUID, in window: NSWindow) -> Bool {
    guard let list = windowList, let tab = services.runtime.anyTab(withID: id), tab.liveState.mediaSession?.isPlaying == true,
          let view = screenRect(of: tab),
          let index = list.firstIndex(where: { $0.number == window.windowNumber }) else { return false }
    let me = ProcessInfo.processInfo.processIdentifier
    let covers = list[..<index].filter { $0.pid != me && $0.isOrdinary && $0.rect.intersects(view) }.map(\.rect)
    // Nothing of another app over the page: no need to ask where its video is.
    guard !covers.isEmpty else { return false }
    let area: CGRect
    if let key = placeKey(of: tab), let place = videoPlaces[id], place.key == key {
      // Other windows over it now: ask again, and judge by the last answer meanwhile.
      if place.covers != covers { askWhereTheVideoIs(tab, covers: covers) }
      // Only the part of the video in the page's view (scrolled partly out of it, the rest can't be covered).
      guard let inView = place.inView, let rect = screenRect(of: tab, inView: inView)?.intersection(view), !rect.isEmpty else {
        return false
      }
      area = rect
    } else {
      askWhereTheVideoIs(tab, covers: covers)
      area = view
    }
    return AutoPictureInPicture.coveredFraction(of: area, by: covers) >= AutoPictureInPicture.coveredShare
  }

  /// What a video's place in the page is kept for: the page's document, its view's size and its scrolling (a WebKit page
  /// doesn't report its scrolling, so there only the first two).
  private func placeKey(of tab: BrowserTab) -> VideoPlace.Key? {
    guard let browser = services.runtime.browser(for: tab) else { return nil }
    return VideoPlace.Key(document: tab.liveState.documentGeneration, size: browser.view.bounds.size,
                          scrolls: browser.scrollSettlesNow)
  }

  /// A window on screen, in window-server coordinates.
  private struct WindowEntry: Sendable {
    var number: Int
    var pid: Int32
    var rect: CGRect
    /// At the normal level, not see-through, at least 50 x 50: the menu bar, the Dock, banners and Control Center
    /// never count (not at the normal level).
    var isOrdinary: Bool
  }

  /// The windows on screen, front to back (`CGWindowListCopyWindowInfo`). Off the main thread.
  nonisolated private static func windowsOnScreen() -> [WindowEntry] {
    let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    return list.compactMap { info in
      guard let number = info[kCGWindowNumber as String] as? Int, let pid = info[kCGWindowOwnerPID as String] as? Int32,
            let bounds = info[kCGWindowBounds as String] as? [String: Any],
            let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
      let ordinary = (info[kCGWindowLayer as String] as? Int) == 0 && (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05
        && rect.width >= 50 && rect.height >= 50
      return WindowEntry(number: number, pid: pid, rect: rect, isOrdinary: ordinary)
    }
  }

  /// The page's view on screen, in window-server coordinates.
  private func screenRect(of tab: BrowserTab, inView rect: NSRect? = nil) -> CGRect? {
    guard let view = services.runtime.browser(for: tab)?.view, let window = view.window,
          let primary = NSScreen.screens.first else { return nil }
    let onScreen = window.convertToScreen(view.convert(rect ?? view.bounds, to: nil))
    return CGRect(x: onScreen.minX, y: primary.frame.maxY - onScreen.maxY, width: onScreen.width, height: onScreen.height)
  }

  /// Asks the page where its heard video is (one script call), keeps the answer, and looks again with it.
  private func askWhereTheVideoIs(_ tab: BrowserTab, covers: [CGRect]) {
    let runtime = services.runtime
    guard !videoPlacesAsked.contains(tab.id), let browser = runtime.browser(for: tab), let key = placeKey(of: tab) else { return }
    videoPlacesAsked.insert(tab.id)
    let id = tab.id
    Task { @MainActor [weak self, weak tab] in
      let json = try? await browser.evaluateJavaScript(Self.videoRectScript)
      guard let self, !self.stopped else { return }
      self.videoPlacesAsked.remove(id)
      guard let tab, let view = runtime.browser(for: tab)?.view else { return }
      var inView: NSRect?
      if let data = json?.data(using: .utf8), let r = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
         let x = r["x"], let y = r["y"], let w = r["w"], let h = r["h"], let vw = r["vw"], vw > 0 {
        let b = view.bounds, scale = b.width / vw
        let top = y * scale, height = h * scale
        inView = NSRect(x: b.minX + x * scale, y: view.isFlipped ? b.minY + top : b.maxY - top - height, width: w * scale,
                        height: height)
      }
      self.videoPlaces[id] = VideoPlace(key: key, inView: inView, covers: covers)
      self.refresh()
    }
  }

  /// The heard video's place in the page's viewport (CSS pixels), and the viewport's width; null when none plays heard.
  private static let videoRectScript = """
    (() => {
      const all = [];
      const collect = root => { root.querySelectorAll('video').forEach(v => all.push(v));
        root.querySelectorAll('*').forEach(e => { if (e.shadowRoot) collect(e.shadowRoot); }); };
      collect(document);
      const vids = all.filter(v => !v.paused && !v.ended && !v.muted && v.volume > 0)
        .map(v => v.getBoundingClientRect()).filter(r => r.width >= 100 && r.height >= 100)
        .sort((a, b) => b.width * b.height - a.width * a.height);
      if (!vids.length) return null;
      const r = vids[0];
      return { x: r.left, y: r.top, w: r.width, h: r.height, vw: window.innerWidth };
    })()
    """

  private func schedule() {
    wake?.cancel()
    wake = nil
    guard let due = rule.nextDue else { return }
    let delay = max(0.02, due.timeIntervalSinceNow)
    wake = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled else { return }
      self?.fire()
    }
  }

  private func fire() {
    guard !stopped else { return }
    // A fresh look first: coverage is read only at events, and another app's window that passed over the video may have
    // moved off since (the page then counts as in sight again, and its float isn't due).
    guard !needsWindows else {
      readWindows { [weak self] in self?.decide() }
      return
    }
    decide()
  }

  private func decide() {
    guard !stopped else { return }
    refresh()
    let runtime = services.runtime
    // Behind the sign-in card or setup, or with nobody seeing the screen, those due are dropped.
    let gated = services.requiresSignIn || services.onboarding != nil || screenLocked || displaysAsleep || screenSaver
      || Self.sessionIsLocked()
    let actions = rule.takeDue(at: Date(), enabled: isArmed && !gated && services.preferences.automaticPictureInPicture,
                               anyPictureInPicture: !runtime.pictureInPictureTabIDs.isEmpty) { [self] id in page(id) }
    for case .enter(let id) in actions { leftFrom[id] = nil }
    carryOut(actions)
    // A float dropped (another floating, the page paused): its card doesn't come either.
    updateOutOfSight(at: Date())
    schedule()
  }

  /// The login window's lock, read when a float is due (the lock's notice can come after the windows go out of sight).
  private static func sessionIsLocked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return session["CGSSessionScreenIsLocked"] as? Bool == true
  }

  /// The page went out of sight from `from` in a way that counts: its main window is still open; or its mini-window is
  /// still its own, and minimized when it left in Dew (a mini-window closed, by Done or otherwise, doesn't count).
  private func stillLeft(_ id: UUID, from: Place, _ leave: AutoPictureInPicture.Leave) -> Bool {
    if let app = from.app { return !app.isClosed && services.windows.open.contains { $0 === app } }
    guard let window = from.miniWindow else { return false }
    return services.miniWindows.window(for: id) === window && (leave == .sight || window.isMiniaturized)
  }

  /// What the page does now, as the rule reads it; nil when it can't float at all (gone, freed, its window closed).
  private func page(_ id: UUID) -> AutoPictureInPicture.Page? {
    let runtime = services.runtime
    guard let tab = runtime.anyTab(withID: id), let browser = runtime.browser(for: tab) else { return nil }
    let live = tab.liveState
    guard live.hasBrowser, !live.isDiscarded, !live.isCrashed, !live.pendingDeletion else { return nil }
    if let from = leftFrom[id], !stillLeft(id, from: from.place, from.leave) { return nil }
    if let workspace = tab.workspace {
      guard workspace.archivedTimestamp == nil, services.library.workspaces.contains(workspace) else { return nil }
    }
    let session = live.mediaSession
    return AutoPictureInPicture.Page(
      id: id, isPlaying: session?.isPlaying == true, hasVideo: session?.hasVideo == true || live.hasVideo, isMuted: live.isMuted,
      isExcluded: tab.isPrivatePage || runtime.isPrivate(tab) || tab.workspace?.isAgents == true,
      usesCameraOrMicrophone: browser.usesCameraOrMicrophoneNow,
      isFullscreen: live.isFullscreen || live.inFullscreenWindow, isInPictureInPicture: live.isInPictureInPicture,
      startedAt: live.mediaStartedAt, address: AutoPictureInPicture.address(of: tab.url))
  }

  private func carryOut(_ actions: [AutoPictureInPicture.Action]) {
    let runtime = services.runtime
    for action in actions {
      switch action {
      case .enter(let id):
        guard let browser = runtime.browser(forTabID: id) else {
          carryOut(rule.answered(id, entered: false))
          continue
        }
        browser.enterPictureInPictureAutomatically { [weak self] entered in
          guard let self, !self.stopped else { return }
          self.carryOut(self.rule.answered(id, entered: entered))
          self.watchFloating()
        }
      case .exit(let id):
        seenFloating.remove(id)
        closeWhenReleased(id)
      }
    }
  }

  /// Closes the float Dew opened for `id` once no mouse button is down: closed under a press or a drag on it, Chromium's
  /// window went with the button still down and the page kept reporting Picture in Picture with no window to show it.
  private func closeWhenReleased(_ id: UUID) {
    guard NSEvent.pressedMouseButtons != 0 else {
      services.runtime.browser(forTabID: id)?.exitPictureInPicture()
      return
    }
    Task { @MainActor [weak self] in
      while NSEvent.pressedMouseButtons != 0 {
        try? await Task.sleep(for: .milliseconds(50))
        guard let self, !self.stopped else { return }
      }
      guard let self, !self.stopped else { return }
      self.services.runtime.browser(forTabID: id)?.exitPictureInPicture()
    }
  }

  /// Follows the pages Dew put in Picture in Picture: once one's window has been seen open and then closes (its ✕, the
  /// player card, the page), it is no longer Dew's to close.
  private func watchFloating() {
    watchSerial &+= 1
    let serial = watchSerial
    let runtime = services.runtime
    let tabs = rule.opened.keys.map { id in (id, runtime.anyTab(withID: id)) }
    for (id, tab) in tabs {
      guard let tab, tab.liveState.hasBrowser else {
        rule.ended(id)
        seenFloating.remove(id)
        continue
      }
      if tab.liveState.isInPictureInPicture {
        seenFloating.insert(id)
      } else if seenFloating.remove(id) != nil {
        rule.ended(id)
      }
    }
    // The card goes with a float that closed, or one that never opened.
    updateOutOfSight(at: Date())
    let watched = tabs.compactMap(\.1)
    guard !rule.opened.isEmpty, !watched.isEmpty else { return }
    withObservationTracking {
      for tab in watched { _ = tab.liveState.isInPictureInPicture; _ = tab.liveState.hasBrowser }
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, !self.stopped, self.watchSerial == serial else { return }
        self.watchFloating()
      }
    }
  }
}

/// The pages shown in a window whose video floats, or is about to, out of sight
/// (`AutoPictureInPictureController.outOfSight`): observable, written only when it changes.
@MainActor
@Observable
final class PagesOutOfSight {
  /// Floating, or out of sight long enough for the card to come with the float: the player card shows for them.
  private(set) var ids: Set<UUID> = []
  /// Out of sight with a float coming, not long enough yet: the card holds off, as for a page seen.
  private(set) var waiting: Set<UUID> = []

  func update(ids: Set<UUID>, waiting: Set<UUID>) {
    if self.ids != ids { self.ids = ids }
    if self.waiting != waiting { self.waiting = waiting }
  }
}
