import AppKit
import DewCore
import Observation

/// Pop-out "mini-windows": 600×600 default (persisted size, min 400×400), borderless with a
/// header over a frosted background (`MiniWindowHeaderView`, 43 pt; Liquid Glass from macOS 26, `MiniWindowBackground`),
/// page card inset 8 (r8), whole window masked to r10 continuous, cascaded from the center by (+20, −44)·index. The tab's
/// browser view moves into the window (no reload).
@MainActor
@Observable
final class MiniWindowRegistry {
  private var controllers: [UUID: MiniWindowController] = [:]
  /// Count of external-link mini-windows opened in this Tips session, independent of whether Dew was active when the
  /// first link arrived (so a suppressed intro tip does not also block the Search from anywhere strip).
  @ObservationIgnored private var externalOpensCount = 0
  /// Tips session (`HintSystem.currentSessionID`) in which the Search from anywhere strip was already offered.
  /// Resets automatically when Tips begins a new session after 30 minutes of inactivity.
  @ObservationIgnored private var offeredSearchTipSession: Date?
  @ObservationIgnored private var offeredSearchTipWithoutSession = false
  static let sizeKey = "popoutInitialFrameSize"
  /// The size a new mini-window opens at on `screen` (nil: the main display): the size kept for new ones, fitted to that
  /// display (`MiniWindowSize.initial`). A link's page made before its window (`AppEffects.startLinkPage`, a launch link
  /// in `AppDelegate`) is sized from this too, so it isn't resized when the window shows it.
  static func initialSize(on screen: NSScreen?, defaults: UserDefaults) -> CGSize {
    MiniWindowSize.initial(
      saved: defaults.string(forKey: sizeKey).map(NSSizeFromString),
      visible: (screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: CGFloat.infinity, height: .infinity),
      displays: NSScreen.screens.map(\.frame.size))
  }
  var isShowingTeachingTip: Bool {
    controllers.values.contains { $0.isShowingIntroTip || $0.isShowingSearchTip }
  }
  /// True while any open mini-window visibly displays the introductory `MiniWindowExternalTip` (so the Search tip defers).
  var hasActiveIntroTip: Bool {
    controllers.values.contains { $0.isShowingIntroTip }
  }
  /// Dismisses the Search from anywhere tip from every open mini-window once retired or mastered.
  func clearSearchTip() { for controller in controllers.values { controller.state.offersSearchTip = false } }
  /// A UI scenario's: the first-time tip on every mini-window that is open.
  func showTipForScenario() { for controller in controllers.values { controller.state.showsTip = true } }

  /// The header's height (`MiniWindowHeader`), so `preferredBrowserSize` and `MiniWindowEarlyContentView` place the
  /// page card at the exact frame the window's full content uses.
  static let headerHeight: CGFloat = 46
  /// Dew's window that was key last (`lastKeyMiniWindowTabID`).
  @ObservationIgnored private weak var lastKeyWindow: NSWindow?
  @ObservationIgnored private var keyObserver: NSObjectProtocol?
  /// A window of Dew's came forward, moved or was resized: whether each mini-window is still seen
  /// (`MiniWindowController.noteOnScreen`; macOS's occlusion doesn't say when it's behind one of Dew's windows).
  @ObservationIgnored private var stackObservers: [NSObjectProtocol] = []

  init() {
    keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
      let window = note.object as? NSWindow
      MainActor.assumeIsolated { self?.lastKeyWindow = window }
    }
    let changes: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification]
    stackObservers = changes.map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        // On the next turn: the window server has the new order by then.
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.controllers.values.forEach { $0.noteOnScreen() } } }
      }
    }
  }

  /// The page of the mini-window that was key last, when it's still on screen and no other window has been key since.
  /// Dew behind another app has no key window, and `NSApp.orderedWindows` can't say which is in front: off the active
  /// Space it's creation order.
  var lastKeyMiniWindowTabID: UUID? {
    guard let window = lastKeyWindow, window.isVisible, !window.isMiniaturized else { return nil }
    return tabID(for: window)
  }

  var tabs: [BrowserTab] { controllers.values.compactMap(\.tab) }

  /// - Parameters:
  ///   - external: a link from another app (or an address picked in ⌥⌘N's bar): it opens on the first free spot of the
  ///     cascade (`freeOrigin`), as each link has a mini-window of its own. Else centered, cascaded
  ///     by `index`.
  ///   - alreadyOpen: a link from another app showing the page it found open: another workspace
  ///     picked in its ⌄ list gets a copy (`AppEffects.openInWorkspace`).
  ///   - screen: the display it opens on (⌥⌘N's bar's); nil: `screenInUse`.
  ///   - ordersFront: false: neither an existing nor a newly created mini-window is ordered front here; callers passing
  ///     `ordersFront: false` must call `bringForward(tabID:)` immediately afterward (which moves from another desktop
  ///     if needed and orders front once).
  func open(tab: BrowserTab, app: AppState, index: Int, external: Bool = false, alreadyOpen: Bool = false,
            screen: NSScreen? = nil, ordersFront: Bool = true, deferSwiftUIChrome: Bool = false,
            linkHeadStart: Bool = false) {
    // Only the cold-link launch can preview with the preloaded session, while the backend's gate is still being wired.
    let pendingGate = linkHeadStart && app.backend == nil && external && deferSwiftUIChrome && !ordersFront
    guard pendingGate || !app.requiresSignIn else { return }
    // An agent thread's chat stays in the hub, whatever asked (`DewPage.canPopOut`): a mini-window would be empty.
    guard controllers[tab.id] != nil || DewPage.canPopOut(tab.url) else { return }
    if let existing = controllers[tab.id] {
      // The same link again while its page shows here: still the link's own page (or still the one found open). Asked
      // for on another display (⌥⌘N's bar there, or a link with the display in use there), it moves there — not out of
      // full screen or the Dock. Left on another desktop, `bringForward` brings it to the one showing.
      if let screen, let window = existing.window, !Self.isOn(screen, window.screen),
         !window.styleMask.contains(.fullScreen), !window.isMiniaturized {
        window.setFrameOrigin(Self.centeredOrigin(for: window.frame.size, on: screen))
      }
      if ordersFront { existing.window?.makeKeyAndOrderFront(nil) }
      return
    }
    // Mark the tab popped out BEFORE the mini-window renders: the main pane then never re-claims its page view
    // (BrowserHostView only takes a popped-out page when it is the mini-window's).
    let id = UUID()
    tab.liveState.miniWindowID = id
    // On screen as it opens (macOS tells when it's covered): no player card shows for the moment it takes.
    tab.liveState.miniWindowOnScreen = true
    let screen = screen ?? Self.screenInUse
    let initialOrigin: NSPoint?
    if external, let screen {
      let size = Self.initialSize(on: screen, defaults: app.defaults)
      initialOrigin = freeOrigin(for: size, on: screen)
    } else {
      initialOrigin = nil
    }
    let controller = MiniWindowController(id: id, tab: tab, app: app, index: index, external: external,
                                          screen: screen, initialOrigin: initialOrigin,
                                          deferSwiftUIChrome: deferSwiftUIChrome, waitsForLaunchGate: pendingGate) { [weak self] app in
      guard let self else { return }
      self.controllers[tab.id] = nil
      tab.liveState.miniWindowID = nil
      tab.liveState.miniWindowOnScreen = false
      app.refreshDisplayedTabs(immediately: true)
    }
    controller.state.alreadyOpen = alreadyOpen
    controllers[tab.id] = controller
    if !pendingGate { finishOpening(controller, tab: tab, app: app) }
    if ordersFront { controller.showWindow(nil) }
    // Shown already covered (opened behind the window in front), its occlusion may never change: looked at once.
    DispatchQueue.main.async { [weak controller] in
      controller?.matchTitlebarBackdrop()
      controller?.noteOnScreen()
    }
  }

  /// Commit the preview after the authoritative gate checks, keeping the existing controller and browser attached.
  func confirmLinkHeadStart(tab: BrowserTab, app: AppState, window: NSWindow) -> Bool {
    guard !app.showsWelcomeCard, let controller = controllers[tab.id], controller.window === window,
          controller.waitsForLaunchGate else { return false }
    controller.waitsForLaunchGate = false
    finishOpening(controller, tab: tab, app: app)
    return true
  }

  private func finishOpening(_ controller: MiniWindowController, tab: BrowserTab, app: AppState) {
    let external = controller.state.external
    if tab.workspace?.isPrivate != true { Analytics.capture(.miniWindowOpened(fromOtherApp: external)) }
    // What the page asks (its pop-up, its questions) comes with it: its own cards show over it here (`PageCards`).
    // The first link from another app shows `MiniWindowExternalTip` (once: `Tips`). Track external opens separately so
    // an intro suppressed while Dew was inactive does not also block the Search from anywhere strip on subsequent links.
    let session = app.hints?.currentSessionID
    let alreadyOfferedInSession = session != nil ? offeredSearchTipSession == session : offeredSearchTipWithoutSession
    // Clear any stale pending offer left on a hidden/background mini-window from an earlier Tips session.
    if external, !alreadyOfferedInSession {
      clearSearchTip()
    }
    func markSearchTipOffered() {
      if let session { offeredSearchTipSession = session } else { offeredSearchTipWithoutSession = true }
    }
    if external { externalOpensCount += 1 }
    let mayOfferSearchTip = external && !alreadyOfferedInSession
      && !controllers.values.contains(where: { $0.state.offersSearchTip })
      && app.hints?.miniWindowSearchTip() != nil
    if external, app.tips.shouldShow(.miniWindowLinks) {
      if app.hints?.mayShowOtherTeaching() ?? true {
        app.tips.markSeen(.miniWindowLinks)
        controller.state.showsTip = true
        app.hints?.otherTeachingShown()
      } else if externalOpensCount >= 2, mayOfferSearchTip {
        markSearchTipOffered()
        controller.state.offersSearchTip = true
      }
    } else if mayOfferSearchTip, externalOpensCount >= 2 || !app.tips.shouldShow(.miniWindowLinks) {
      // Keep one pending Search from anywhere offer once per Tips session; if an intro tip is still visibly showing
      // elsewhere, rendering defers until that intro tip clears.
      markSearchTipOffered()
      controller.state.offersSearchTip = true
    }
  }

  /// The display in use: the key Dew window's while Dew is in front, else the pointer's (a link clicked in another
  /// app). A new mini-window opens there, not on the main display (else ⌥⌘N's picks on an external display open on
  /// the laptop's).
  static var screenInUse: NSScreen? {
    if NSApp.isActive, let screen = NSApp.keyWindow?.screen { return screen }
    let mouse = NSEvent.mouseLocation
    return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
  }

  /// Where a link's new mini-window of `size` goes on `screen`: centered, or the first spot down the cascade from there
  /// (+20, −44 a step, as pages popped out together) where it covers no part of the top 44 pt (a step: the header's
  /// title and buttons) of a mini-window showing on that display's desktop, whatever its size or place. Kept on the
  /// screen: at the bottom it slides right along it; with no such spot left, centered.
  func freeOrigin(for size: NSSize, on screen: NSScreen) -> NSPoint {
    let visible = screen.visibleFrame
    // The test desktop isn't the one showing in background mode: every window there counts.
    let shown = controllers.values.compactMap(\.window).filter {
      $0.isVisible && !$0.isMiniaturized && !$0.styleMask.contains(.fullScreen) && ($0.isOnActiveSpace || TestLaunch.keepsOwnDesktop)
        && Self.isOn(screen, $0.screen)
    }
    func taken(_ origin: NSPoint) -> Bool {
      let frame = NSRect(origin: origin, size: size)
      return shown.contains {
        let header = frame.intersection(NSRect(x: $0.frame.minX, y: $0.frame.maxY - 44, width: $0.frame.width, height: 44))
        return header.width > 1 && header.height > 1
      }
    }
    let centered = Self.centeredOrigin(for: size, on: screen)
    var origin = centered
    while taken(origin) {
      let next = NSPoint(x: min(origin.x + 20, max(visible.minX, visible.maxX - size.width)), y: max(origin.y - 44, visible.minY))
      guard next != origin else { return centered }
      origin = next
    }
    return origin
  }

  /// A window of `size` centered on `screen` as `NSWindow.center()` places it on its own (across the middle, a little above
  /// it), inside the screen's visible frame.
  static func centeredOrigin(for size: NSSize, on screen: NSScreen) -> NSPoint {
    let visible = screen.visibleFrame
    let x = visible.midX - size.width / 2
    let y = visible.minY + max(0, visible.height - size.height) * 2 / 3
    return NSPoint(x: max(visible.minX, x).rounded(), y: min(y, visible.maxY - size.height).rounded())
  }

  /// A window's `windowScreen` is `screen`'s display (AppKit may hand out a new `NSScreen` for the same one).
  static func isOn(_ screen: NSScreen, _ windowScreen: NSScreen?) -> Bool {
    guard let windowScreen else { return false }
    let key = NSDeviceDescriptionKey("NSScreenNumber")
    guard let a = screen.deviceDescription[key] as? NSNumber, let b = windowScreen.deviceDescription[key] as? NSNumber else {
      return screen == windowScreen
    }
    return a == b
  }

  /// M in a mini-window: its "Keep in" ⌄ list (a link from another app's; a popped-out page has none).
  func toggleWorkspaceList(tabID: UUID) {
    controllers[tabID]?.installSwiftUIChromeIfNeeded()
    controllers[tabID]?.workspaceList?.toggle()
  }

  /// "Change" on a link's toast: the mini-window's "Keep in" list shows, once its ⌄ is in the window that just opened.
  func showWorkspaceList(tabID: UUID) {
    controllers[tabID]?.installSwiftUIChromeIfNeeded()
    controllers[tabID]?.workspaceList?.showWhenReady()
  }

  /// Every mini-window closes (another account's data opens in this process).
  func closeAll() {
    for id in Array(controllers.keys) { close(tabID: id) }
  }

  /// The page's own cards go with it wherever it shows next (`PageCards`); this window's own (a Peek) go as
  /// `settleWindowCards` says.
  /// - Parameters:
  ///   - main: the page goes back to that window: a Peek up here goes there when it shows the page (else it closes).
  ///   - showingPage: the main window shows the page. False (the close light, "Open subpage?"): the page stays in its
  ///     workspace unseen.
  ///   - backToOtherApp: closed by the person with nothing to show instead (the close light; marked done:
  ///     `closingByPerson`): a mini-window asked for from another app (a link, a pick in ⌥⌘N's bar:
  ///     `MiniWindowState.backToOtherApp`) that was the Dew window in front with the keyboard, over another app's window
  ///     and no other Dew window: that app takes the keyboard back (`appBehind`), the person back where they were; not
  ///     the Dew window behind it. A pop-out from a Dew window leaves the keyboard to the Dew window behind it.
  func close(tabID: UUID, handingPromptsTo main: ModalPresenter? = nil, showingPage: Bool = true, backToOtherApp: Bool = false) {
    guard let controller = controllers[tabID] else { return }
    let back = (backToOtherApp || closingByPerson == tabID) && controller.state.backToOtherApp
    let behind = back ? controller.window.flatMap(Self.appBehind(closing:)) : nil
    controller.promptsHandOff = main
    controller.handOffShowsPage = showingPage
    Self.handKeyboardBack(to: behind) { controller.close() }
  }

  /// The page the person is marking done (D, ⌘W: `AppState.closeTab`; its ✓: `markDoneByPointer`), while that runs: its window closing
  /// goes back to the other app as its close light does (`close`). Only once the page really goes: a pinned page stays,
  /// asking to be unpinned, and a command or script closing a page leaves the app in front as it is.
  @ObservationIgnored var closingByPerson: UUID?

  /// While the keyboard goes back to the app a closing mini-window came from (`handKeyboardBack`): Dew's browser windows
  /// and mini-windows don't take it, so AppKit doesn't make the one behind key and raise it over that app's window as the
  /// mini-window goes.
  private(set) static var handingKeyboardBack = false
  /// Dew still active this long after (macOS didn't switch): the window in front takes the keyboard, as with no app to
  /// go back to.
  static let handBackWait: TimeInterval = 0.5
  private static var handBackRequest = 0
  private static var handBackCleanup: (() -> Void)?

  /// `close` closes a window of Dew's, `app` (`appBehind`) taking the keyboard: asked first, so it's coming as the window
  /// goes, and none of Dew's windows takes the keyboard meanwhile, until Dew is no longer active (or `handBackWait`).
  /// With no app, only `close`.
  static func handKeyboardBack(to app: NSRunningApplication?, closing close: () -> Void) {
    guard let app else { return close() }
    endHandingKeyboardBack()
    handingKeyboardBack = true
    handBackRequest += 1
    let request = handBackRequest
    _ = app.activate(from: .current, options: [])
    close()
    let center = NotificationCenter.default
    let resigned = center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { if handBackRequest == request { endHandingKeyboardBack() } }
    }
    handBackCleanup = { center.removeObserver(resigned) }
    DispatchQueue.main.asyncAfter(deadline: .now() + handBackWait) {
      MainActor.assumeIsolated { if handBackRequest == request { endHandingKeyboardBack() } }
    }
  }

  private static func endHandingKeyboardBack() {
    guard handingKeyboardBack else { return }
    handingKeyboardBack = false
    handBackCleanup?()
    handBackCleanup = nil
    // Still active: the window in front on this desktop takes the keyboard, as AppKit would have given it (one on another
    // desktop would take the person there).
    if NSApp.isActive, NSApp.keyWindow == nil {
      NSApp.orderedWindows.first { $0.isVisible && !$0.isMiniaturized && $0.isOnActiveSpace && $0.canBecomeKey }?.makeKeyAndOrderFront(nil)
    }
  }

  /// The app whose window is in front once `window` closes, when `window` has Dew's keyboard and no other Dew window is
  /// in front of that app's: the window server's order at the normal level, `window`'s own child windows left out.
  /// Nil while Dew isn't the app in front, or when it keeps its windows behind the person's (`AppActivation.suppressed`).
  static func appBehind(closing window: NSWindow) -> NSRunningApplication? {
    guard !AppActivation.suppressed, NSApp.isActive, inFront, var key = NSApp.keyWindow else { return nil }
    while let up = key.sheetParent ?? key.parent { key = up }
    guard key === window else { return nil }
    let own = ProcessInfo.processInfo.processIdentifier
    let its = Set([window.windowNumber] + (window.childWindows ?? []).map(\.windowNumber))
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let front = list.lazy.compactMap { info -> (number: Int, pid: pid_t)? in
      guard (info[kCGWindowLayer as String] as? Int) == 0, (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
            let number = info[kCGWindowNumber as String] as? Int, let pid = info[kCGWindowOwnerPID as String] as? pid_t else { return nil }
      return (number, pid)
    }.first { !its.contains($0.number) }
    guard let front, front.pid != own, let other = NSRunningApplication(processIdentifier: front.pid),
          other.activationPolicy == .regular, !other.isTerminated else { return nil }
    return other
  }

  func isOpen(_ tab: BrowserTab) -> Bool { controllers[tab.id] != nil }

  /// The pages of the open mini-windows of links from other apps ("Keep in <workspace>").
  var externalTabs: [BrowserTab] { controllers.values.filter(\.state.external).compactMap(\.tab) }

  func isExternal(_ tab: BrowserTab) -> Bool { controllers[tab.id]?.state.external ?? false }

  /// `tab`'s mini-window was asked for from ⌥⌘N's bar: closing it goes back to the app the person was in
  /// (`MiniWindowState.backToOtherApp`).
  func pickedInBar(_ tab: BrowserTab) { controllers[tab.id]?.state.backToOtherApp = true }

  /// A link's mini-window showing the page that was already open where the link went (`MiniWindowState.alreadyOpen`).
  func showsAlreadyOpenPage(_ tab: BrowserTab) -> Bool { controllers[tab.id]?.state.alreadyOpen ?? false }

  /// Tab shown by `window` when it is a pop-out mini-window.
  func tabID(for window: NSWindow) -> UUID? {
    controllers.first { $0.value.window === window }?.key
  }

  /// Tab of the mini-window `window` is, or belongs to: its sheet, a popover or panel shown from it (a child window), at
  /// any depth. A key window of a mini-window's own is still that mini-window for its commands (⌥O takes its page back,
  /// never the main window's page). Nil for a browser window and what belongs to one.
  func tabID(owning window: NSWindow) -> UUID? {
    var current: NSWindow? = window
    while let w = current {
      if let tabID = tabID(for: w) { return tabID }
      current = w.sheetParent ?? w.parent
    }
    return nil
  }

  func window(for tabID: UUID) -> NSWindow? { controllers[tabID]?.window }

  /// The mini-window controller of `window`, if it is one.
  func controller(for window: NSWindow) -> MiniWindowController? {
    controllers.values.first { $0.window === window }
  }

  /// The pending `bringForward` request: its number (a newer one replaces it), and what ends it.
  private var frontRequest = 0
  private var frontCleanup: [() -> Void] = []

  /// A mini-window just opened for something asked from another app (a link, a pick in ⌥⌘N's bar) comes to the front
  /// with the keyboard, its page focused, Dew with it, not behind the app in front.
  /// Dew becomes active (`requestActivation`, a moment later): then the mini-window is made key and front again if
  /// another window took over meanwhile. Not granted within `frontTimeout`, it's shown over the app in front (without the
  /// keyboard: a click gives it), unless another app came forward meanwhile. Any click or key in Dew, the window closing or a newer request ends
  /// the wait.
  /// Only the mini-window comes forward: while Dew becomes active a window nobody sees has the keyboard
  /// (`ActivationStandIn`), so activation raises nothing else, and it hands the keyboard to the mini-window. Should
  /// something else have come forward anyway, Dew's windows that had another app's window in front of them go back
  /// behind it once Dew is active (`OrderBehindOtherApps`).
  /// - Parameter fromOtherApp: a link from another app (or a pick in ⌥⌘N's bar). macOS may have made Dew active for it
  ///   already: the order from before that is the one put back.
  func bringForward(tabID: UUID, fromOtherApp: Bool = false) {
    guard let window = window(for: tabID) else { return }
    endBringForward()
    let order: OrderBehindOtherApps? = AppActivation.suppressed ? nil
      : !Self.inFront ? OrderBehindOtherApps.now()
      : fromOtherApp ? OrderBehindOtherApps.beforeActivation(within: LinkDisplay.broughtForwardFor) : nil
    // Left on another desktop (the same link again), it comes to the one showing, where the link was clicked, instead
    // of macOS switching desktops to it. Whether AppKit moves it as it's ordered front or as Dew becomes active,
    // `.moveToActiveSpace` is on for both: until the wait below ends.
    var restoreSpaces: (() -> Void)?
    if window.isVisible, !window.isOnActiveSpace, !window.styleMask.contains(.fullScreen), !window.isMiniaturized,
       !TestLaunch.keepsOwnDesktop, !window.collectionBehavior.contains(.moveToActiveSpace) {
      window.collectionBehavior.insert(.moveToActiveSpace)
      restoreSpaces = { [weak window] in window?.collectionBehavior.remove(.moveToActiveSpace) }
    }
    // The window (and page) the activation's stand-in gives the keyboard to as it goes, whichever way it goes: with Dew
    // already active (below) it goes at once, and keys it held wait for this page.
    let controller = controllers[tabID]
    ActivationStandIn.handOff(to: window, page: controller?.tab, prompting: { [weak controller] in controller?.isPrompting ?? false })
    window.makeKeyAndOrderFront(nil)
    controllers[tabID]?.focusPage()
    // Background test runs and dev instances keep the app behind the user's. Dew counted as frontmost but not made
    // active by AppKit yet waits below too, so its order is put back after AppKit raises its windows.
    guard !AppActivation.suppressed, !(Self.inFront && NSApp.isActive) else {
      ActivationStandIn.end()
      order?.restore(except: window)
      restoreSpaces?()
      return
    }
    frontRequest += 1
    let request = frontRequest
    let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let center = NotificationCenter.default
    let active = center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, let window = self.frontWindow(request: request, tabID: tabID) else { return }
        self.endBringForward()
        if !window.isKeyWindow || NSApp.orderedWindows.first !== window { window.makeKeyAndOrderFront(nil) }
        ActivationStandIn.end()
        // After AppKit's own ordering for the activation.
        DispatchQueue.main.async { [weak window] in MainActor.assumeIsolated { if let window { order?.restore(except: window) } } }
      }
    }
    let closed = center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.frontRequest == request else { return }
        self.endBringForward()
      }
    }
    // Pointer action: none — a click or key stops bringing the window forward
    let input = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
      MainActor.assumeIsolated {
        if let self, self.frontRequest == request { self.endBringForward() }
      }
      return event
    }
    frontCleanup = [
      { center.removeObserver(active) },
      { center.removeObserver(closed) },
      { if let input { NSEvent.removeMonitor(input) } },
      { restoreSpaces?() },
    ]
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.frontTimeout) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, let window = self.frontWindow(request: request, tabID: tabID) else { return }
        self.endBringForward()
        // Still not granted, and the app the user was in is still in front: kept over it.
        guard !Self.inFront, NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost else { return }
        window.orderFrontRegardless()
      }
    }
    // On its display: a link clicked on another display than the main window's doesn't slide the main window's display
    // to its desktop, as a pick in ⌥⌘N's bar there doesn't.
    Self.requestActivation(on: window.screen)
  }

  /// Dew is the app in front for macOS. (`NSApp.isActive` is already true while ⌥⌘N's panel has the keyboard over
  /// another app.)
  static var inFront: Bool {
    NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
  }

  /// Makes Dew the active app, unless it is: only for what the user just asked of it from another app (a link, a
  /// pick in ⌥⌘N's bar). ⌥⌘N's bar asks before it closes, while it still has the keyboard.
  ///
  /// `activate(ignoringOtherApps:)`, deprecated: measured on macOS 27 (2026-10-29) with T3 Code (an Electron app)
  /// brought forward by the user, `NSApp.activate()` was refused every time (the mini-window stayed behind it, the
  /// reported bug) and this was granted every time. Should a later macOS refuse it too, `bringForward` still shows the
  /// mini-window over the app in front.
  static func requestActivation(on screen: NSScreen? = nil) {
    // Background test runs and dev instances keep the app behind the user's.
    guard !AppActivation.suppressed, !inFront else { return }
    if let main = mainWindowToHold(awayFrom: screen) { ActivationStandIn.show(holding: main, forLink: false) }
    NSApp.activate(ignoringOtherApps: true)
  }

  /// The main window to hold back while Dew becomes active for ⌥⌘N's bar or a link's mini-window on `screen`
  /// (`ActivationStandIn`). Not full screen, minimized or hidden: those keep the usual activation.
  /// - On a desktop showing (on any display): activating would raise it over the app in front of it there. With
  ///   several browser windows, the one macOS would raise: the main one (the front one when AppKit reports none).
  /// - On a desktop not showing, on another display: raising it would switch that display to its desktop (a pick on the
  ///   external display slid the MacBook to the desktop the main window is on). Displays have separate Spaces, and it's
  ///   the only browser window.
  static func mainWindowToHold(awayFrom screen: NSScreen?) -> MainWindow? {
    let mains = NSApp.windows.compactMap { $0 as? MainWindow }.filter(\.isVisible)
    guard !NSApp.isHidden else { return nil }
    func holdable(_ main: MainWindow) -> Bool { !main.isMiniaturized && !main.styleMask.contains(.fullScreen) }
    // With several, AppKit's main window; while Dew isn't active it may report none: then the front one.
    let front = (NSApp.mainWindow as? MainWindow).flatMap { mains.contains($0) ? $0 : nil }
      ?? NSApp.orderedWindows.lazy.compactMap { $0 as? MainWindow }.first { $0.isVisible }
    if let main = mains.count == 1 ? mains.first : front, holdable(main), main.isOnActiveSpace {
      return main
    }
    guard NSScreen.screensHaveSeparateSpaces, let screen, mains.count == 1, let main = mains.first, holdable(main),
          !main.isOnActiveSpace, !isOn(screen, main.screen) else { return nil }
    return main
  }

  /// How long `bringForward` waits for macOS to make Dew active.
  static let frontTimeout: TimeInterval = 1

  /// `tabID`'s mini-window while `request` is the pending `bringForward` and it is still open.
  private func frontWindow(request: Int, tabID: UUID) -> NSWindow? {
    guard frontRequest == request, let window = window(for: tabID), window.isVisible else { return nil }
    return window
  }

  /// Ends the pending `bringForward` request, if any.
  private func endBringForward() {
    frontRequest += 1
    frontCleanup.forEach { $0() }
    frontCleanup = []
  }

  /// The question shown over the page of `tabID`'s mini-window, if it is open.
  func prompt(for tabID: UUID) -> MiniWindowPrompt? {
    controllers[tabID]?.installSwiftUIChromeIfNeeded()
    return controllers[tabID]?.prompt
  }

  /// What the page of `tabID`'s mini-window asks there (open another app, JS dialogs, permissions, sign-in pop-ups…),
  /// if it is open.
  func modals(for tabID: UUID) -> ModalPresenter? {
    controllers[tabID]?.installSwiftUIChromeIfNeeded()
    return controllers[tabID]?.modals
  }

  /// `tabID`'s mini-window is asking something (its keyboard shortcuts stand down, like the main window's for its
  /// modals).
  func isPrompting(_ tabID: UUID) -> Bool { controllers[tabID]?.isPrompting ?? false }

  /// A popup's browser closed (window.close()).
  func dismissPopup(_ popup: any BrowserHandle) {
    for controller in controllers.values { controller.modals.dismissPopup(popup) }
  }

  /// `popup` off every mini-window's list, to show elsewhere (`AppEffects.withdrawPopup`).
  func withdrawPopup(_ popup: any BrowserHandle) -> [ModalPresenter.Modal] {
    controllers.values.flatMap { $0.modals.withdrawPopup(popup) }
  }

  /// The browser window `old` closed: the mini-windows opened from it belong to `new` now (their page returns there).
  func rehome(from old: AppState, to new: AppState) {
    for controller in controllers.values where controller.app === old { controller.rehome(to: new) }
  }
}

/// A confirmation shown inside a mini-window, over its page (the key mini-window shows the
/// alerts whose `canShowInMiniWindow` holds — "Open subpage?" among them — over a 10% black scrim; a click on the
/// scrim dismisses). Answered exactly once: a button, Esc / Return, a click on the scrim, a newer question, or the
/// window closing (no).
@MainActor
@Observable
final class MiniWindowPrompt {
  private(set) var request: ConfirmationRequest?
  @ObservationIgnored private var onAnswer: (@MainActor (Bool) -> Void)?

  func ask(_ request: ConfirmationRequest, onAnswer: @escaping @MainActor (Bool) -> Void) {
    answer(false)
    self.request = request
    self.onAnswer = onAnswer
  }

  func answer(_ yes: Bool) {
    guard let onAnswer else { return }
    self.onAnswer = nil
    request = nil
    onAnswer(yes)
  }
}

/// What the mini-window's chrome follows about its window.
@MainActor
@Observable
final class MiniWindowState {
  /// A link from another app: "Open in <workspace>" instead of the
  /// window controls.
  let external: Bool
  /// Closed by the person while over another app's window, the keyboard goes back to that app (`close`): a link from
  /// another app, or a page or address picked in ⌥⌘N's bar (`AppEffects.openInMiniWindow`, which sets it). Not a pop-out
  /// from a Dew window.
  @ObservationIgnored var backToOtherApp: Bool
  var isKey = false
  /// Mission Control is open and this mini-window shows its overlay: its content is lightly blurred under the card.
  var missionControlBlur = false
  /// macOS full screen: the native traffic lights show instead of the header's own.
  var isFullScreen = false
  /// The header's workspace list shows (its ⌄, or M): mirrors `MiniWindowWorkspaceList`, which sets it.
  var showWorkspaceList = false
  /// Lights colored, toasts shown: the window has the keyboard, or its own ⌄ list has (a popover's window stays the
  /// active one, as in macOS — the lights graying and toasts fading under the opening list redrew the whole window).
  var looksKey: Bool { isKey || showWorkspaceList }
  /// `MiniWindowExternalTip` shows.
  var showsTip = false
  /// Eligible to display the live Search from anywhere (⌥⌘N) strip (derived from live `HintSystem` state).
  var offersSearchTip = false
  /// A link from another app whose page was already open in its workspace shows that page. It stays there: another
  /// workspace picked in the ⌄ list gets a copy, and a click inside doesn't move it.
  var alreadyOpen = false

  init(external: Bool) {
    self.external = external
    backToOtherApp = external
  }
}

@MainActor
final class MiniWindowController: NSWindowController, NSWindowDelegate {
  let id: UUID
  weak var tab: BrowserTab?
  let prompt = MiniWindowPrompt()
  /// The window's own cards (a Peek of its page's, `AppEffects.peekModals(for:)`), shown over it like `prompt`. The page's
  /// own cards are its (`PageCards`).
  let modals = ModalPresenter()
  /// The keyboard kept off the pages under a question over a Peek (`PeekQuestionKeyboard`).
  private let peekQuestionKeyboard = PeekQuestionKeyboard()
  /// Where the window's own cards go when it closes (`MiniWindowRegistry.close(tabID:handingPromptsTo:)`).
  var promptsHandOff: ModalPresenter?
  /// `promptsHandOff`'s window shows the page: a Peek goes there (else it closes).
  var handOffShowsPage = true
  let state: MiniWindowState
  /// The window is in (or going into) full screen for its page's HTML fullscreen, not the person's own full screen: the
  /// page's way out takes it back out (`leaveFullScreenForPage`), and Picture in Picture waits for that
  /// (`pageIsInFullScreenWindow`). Until the window is out of full screen, or its entry was given up (by macOS, or
  /// never started by the deadline).
  private(set) var fullScreenIsPages = false
  /// Between `windowWillExitFullScreen` and the exit's end (or macOS giving it up).
  private var isLeavingFullScreen = false
  /// The page went back into fullscreen while the window was still leaving its full screen: in again once out.
  private var pageFullScreenAfterExit = false
  /// The page's latest entry (`enterFullScreenForPage`), and whether macOS started it (`windowWillEnterFullScreen`).
  private var pageEntry = 0
  private var pageEntryStarted = false
  /// Ways out of the page's full screen tried again after macOS gave one up (a couple at most).
  private var exitRetries = 0
  /// The page's latest way out (`leaveFullScreenForPage`); an exit macOS starts (or gives up) makes its re-ask stale.
  private var pageExit = 0

  /// The page went into fullscreen: the window goes full screen for it, unless it is in full screen already (the person's
  /// own, which the page's way out then leaves as it was, or still the page's after a way out macOS gave up), or is
  /// still leaving it (in again once out). macOS can ignore the toggle without a word (a Space change under way): an
  /// entry not started by the deadline is given up as one macOS gives up, and the page leaves fullscreen.
  func enterFullScreenForPage() {
    guard let window else { return }
    if isLeavingFullScreen { pageFullScreenAfterExit = true; return }
    guard !window.styleMask.contains(.fullScreen) else { return }
    fullScreenIsPages = true
    pageEntryStarted = false
    pageEntry &+= 1
    let entry = pageEntry
    window.toggleFullScreen(nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, entry == self.pageEntry, self.fullScreenIsPages, !self.pageEntryStarted,
              self.window?.styleMask.contains(.fullScreen) == false else { return }
        self.fullScreenIsPages = false
        if self.pageWantsFullScreen, let tab = self.tab { self.app.runtime.browser(for: tab)?.exitFullscreen() }
      }
    }
  }

  /// The page left fullscreen: the window leaves the full screen it went into for the page, never the person's own. One
  /// still on its way in leaves once in (`windowDidEnterFullScreen`).
  func leaveFullScreenForPage() {
    pageFullScreenAfterExit = false
    // An entry macOS hasn't started (it may have dropped it) is the page's no more: a full screen the person enters
    // meanwhile stays theirs.
    if fullScreenIsPages, !pageEntryStarted, window?.styleMask.contains(.fullScreen) == false {
      fullScreenIsPages = false
      return
    }
    guard fullScreenIsPages, !isLeavingFullScreen, let window, window.styleMask.contains(.fullScreen) else { return }
    pageExit &+= 1
    let exit = pageExit
    window.toggleFullScreen(nil)
    // macOS can drop the toggle without a word (a Space change under way): no exit begun a second later, it's asked
    // again (with the retries after a failed exit, a couple at most). One macOS started has its own way on.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, exit == self.pageExit, self.fullScreenIsPages, !self.isLeavingFullScreen, !self.pageWantsFullScreen,
              self.exitRetries < 2 else { return }
        self.exitRetries += 1
        self.leaveFullScreenForPage()
      }
    }
  }

  /// The page is in HTML fullscreen shown in this window (not the engine's own window: WebKit's).
  private var pageWantsFullScreen: Bool {
    guard let tab else { return false }
    return tab.liveState.isFullscreen && !tab.liveState.inEngineFullscreenWindow
  }
  /// A link's "Keep in" ⌄ list, kept built for the window's life (nil for a page popped out from the sidebar).
  private(set) var workspaceList: MiniWindowWorkspaceList?
  private let onClose: (AppState) -> Void
  /// The browser window's state it was opened from (another one's once that window closed: `rehome`). Held: a closed
  /// window's state lives on while its mini-windows do.
  private(set) var app: AppState

  /// True while the cold-launch external-link window is showing its lightweight early content before the full content.
  private(set) var hasDeferredSwiftUIChrome = false
  private weak var earlyContentView: MiniWindowEarlyContentView?
  var waitsForLaunchGate: Bool
  private let titlebarBackdrop = MaxGlassTitlebarBackdrop()

  /// - Parameter screen: the display it's centered on (`MiniWindowRegistry.screenInUse`); nil: the main one.
  /// - Parameter initialOrigin: precomputed frame origin (e.g. `freeOrigin` for external links) to place the window
  ///   once.
  /// - Parameter deferSwiftUIChrome: cold-launch external link optimization: mount a bare page container first so
  ///   Chromium starts and paints without waiting for the window's content to be built, then swap in `makeRootView`.
  init(id: UUID, tab: BrowserTab, app: AppState, index: Int, external: Bool, screen: NSScreen?,
       initialOrigin: NSPoint? = nil, deferSwiftUIChrome: Bool = false, waitsForLaunchGate: Bool = false,
       onClose: @escaping (AppState) -> Void) {
    self.id = id
    self.tab = tab
    self.app = app
    self.onClose = onClose
    self.waitsForLaunchGate = waitsForLaunchGate
    self.state = MiniWindowState(external: external)
    // Fitted to the display it opens on; a screen-sized one kept from full screen opens at the default.
    let size = MiniWindowRegistry.initialSize(on: screen, defaults: app.defaults)
    let resolvedOrigin: NSPoint?
    if let initialOrigin {
      resolvedOrigin = initialOrigin
    } else if let screen {
      var o = MiniWindowRegistry.centeredOrigin(for: size, on: screen)
      o.x += CGFloat(20 * index)
      o.y -= CGFloat(44 * index)
      resolvedOrigin = o
    } else {
      resolvedOrigin = nil
    }
    let window = MiniWindow(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = true
    window.isMovableByWindowBackground = true
    window.contentMinSize = Metrics.miniWindowMin
    window.tabbingMode = .disallowed
    for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(kind)?.isHidden = true }
    // Unwrap first: `…?.handleWindowKeyEvent(event) ?? event` would turn a consumed key (nil) back into the event.
    super.init(window: window)
    window.keyEventFallback = { [weak self, weak services = app.services] event in
      self?.installSwiftUIChromeIfNeeded()
      guard let monitor = services?.commandSystem?.monitor else { return event }
      return monitor.handleWindowKeyEvent(event)
    }
    window.delegate = self
    // Like the main window's: a question owns the keys until it is answered, even if Chromium refocuses the page.
    // And, as the main window's, the page doesn't take the keys from the mini-window's own field (its address) while the
    // engine activates it for Chromium (`BrowserEngine.holdsPageFocus`).
    // Nor its Peek's or a pop-up's page under a question over the Peek (`ModalCards.heldOffByQuestion`).
    window.acceptsResponder = { [weak self] responder in
      guard let self else { return true }
      if let responder, ModalCards.heldOffByQuestion(responder, in: self.modals, app: self.app) { return false }
      guard self.isPrompting || self.app.engine.holdsPageFocus, let view = responder as? NSView,
            let page = self.pageView else { return true }
      return !view.isDescendant(of: page)
    }
    modals.onStackChange = { [weak self] in
      guard let self else { return }
      self.peekQuestionKeyboard.listChanged(self.modals, app: self.app, window: self.window)
    }
    if deferSwiftUIChrome {
      hasDeferredSwiftUIChrome = true
      let early = MiniWindowEarlyContentView(frame: NSRect(origin: .zero, size: size),
                                             windowCornerRadius: app.layout.windowCornerRadius)
      early.onNeedFullChrome = { [weak self] in self?.installSwiftUIChromeIfNeeded() }
      earlyContentView = early
      window.contentView = early
    } else {
      if external { workspaceList = MiniWindowWorkspaceList(tab: tab, state: state, app: app) }
      window.contentView = makeRootView(tab: tab)
      if let list = workspaceList {
        DispatchQueue.main.async { [weak list] in list?.prepareSoon() }
      }
    }
    if let resolvedOrigin {
      // Place once after init: `NSWindow.init(contentRect:...)` constrains to the primary screen.
      window.setFrameOrigin(resolvedOrigin)
    } else {
      window.center()
      if index != 0 {
        var origin = window.frame.origin
        origin.x += CGFloat(20 * index)
        origin.y -= CGFloat(44 * index)
        window.setFrameOrigin(origin)
      }
    }
    followPageTitle()
    matchTitlebarBackdrop()
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeSpaceDidChange),
                                                       name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    // Every window's key changes, not only its own: its sheets' and panels' too (`keyboardMoved`).
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: name, object: nil)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Named after its page, as the full-screen video window is (`titleVisibility` keeps it off screen): AppKit leaves a
  /// window without a title out of the Dock icon's window list, the Window menu and Mission Control's names, so a
  /// mini-window behind another window couldn't be found there. Follows the page's
  /// title until the window closes.
  private func followPageTitle() {
    guard let tab, let window, (window as? StaysClosedWindow)?.isClosed != true else { return }
    let pageTitle = withObservationTracking { tab.titleForWindow } onChange: { [weak self] in
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.followPageTitle() } }
    }
    // A search with no words names the page "" or " " (`SearchTerms.extract`): still listed, by a name.
    let title = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Dew" : pageTitle
    if window.title != title { window.title = title }
  }

  /// Attaches `browser` directly into the deferred bare container so Chromium paints before the full content is built.
  func attachEarlyBrowser(_ browser: any BrowserHandle) {
    guard hasDeferredSwiftUIChrome, let early = earlyContentView else { return }
    early.attach(browser.view)
    browser.setVisible(true)
  }

  /// Replaces the temporary cold-launch container with the window's full content (`makeRootView`, idempotent).
  func installSwiftUIChromeIfNeeded() {
    guard hasDeferredSwiftUIChrome, !waitsForLaunchGate else { return }
    hasDeferredSwiftUIChrome = false
    earlyContentView?.onNeedFullChrome = nil
    earlyContentView = nil
    guard let tab, let window, (window as? StaysClosedWindow)?.isClosed != true else { return }
    if state.external, workspaceList == nil {
      workspaceList = MiniWindowWorkspaceList(tab: tab, state: state, app: app)
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let root = makeRootView(tab: tab)
    window.contentView = root
    root.layoutSubtreeIfNeeded()
    CATransaction.commit()
    matchTitlebarBackdrop()
    if let list = workspaceList {
      DispatchQueue.main.async { [weak list] in list?.prepareSoon() }
    }
    if window.isKeyWindow { focusPage() }
  }

  /// The browser window it was opened from closed: `app` is another window's now (its palette, its questions when the
  /// page returns).
  func rehome(to app: AppState) {
    self.app = app
    hasDeferredSwiftUIChrome = false
    earlyContentView?.onNeedFullChrome = nil
    earlyContentView = nil
    guard let tab, let window else { return }
    workspaceList?.dispose()
    workspaceList = state.external ? MiniWindowWorkspaceList(tab: tab, state: state, app: app) : nil
    window.contentView = makeRootView(tab: tab)
    matchTitlebarBackdrop()
    workspaceList?.prepareSoon()
  }

  /// "Open subpage?", a question of the page, or a command modal that shows here (`ModalCenter.showingInMiniWindowTabID`).
  var isPrompting: Bool {
    guard prompt.request == nil, modals.current == nil, !PageCards.hasCard(tab?.id) else { return true }
    guard let tab, let commands = app.commandSystem else { return false }
    return CommandModalLayer.showsContent(commands.env.modals, miniWindowTabID: tab.id)
  }

  /// Single observable visibility rule shared by rendering and `HintSystem` arbitration: the mini-window is on screen
  /// (not hidden, miniaturized, occluded, or covered behind another Dew window), not in HTML fullscreen, and not
  /// covered by a prompt, modal, or workspace picker.
  var canShowOverlayTip: Bool {
    guard let tab else { return false }
    // Nor while a card shows over the page's top right: an agent's question at its corner or a needs-you card it shows,
    // or an agent's question's banner on the page, as the window draws its tip. Its page's own cards are `isPrompting`.
    return tab.liveState.miniWindowOnScreen && !tab.liveState.isFullscreen && !isPrompting && !state.showWorkspaceList && modals.corner.isEmpty
      && app.services.needsYou.cards(for: .miniWindow(tab.id)).isEmpty && AgentPresence.shared.questions[tab.id] == nil
  }

  var isShowingIntroTip: Bool { state.showsTip && canShowOverlayTip }

  var isShowingSearchTip: Bool {
    state.offersSearchTip && !state.showsTip && canShowOverlayTip && !app.effects.miniWindows.hasActiveIntroTip
      && app.hints?.miniWindowSearchTip() != nil
  }

  private var pageView: NSView? { tab.flatMap { app.runtime.browser(for: $0)?.view } }

  /// The page takes the keyboard, as a click on it does: a mini-window opened from another app
  /// (`MiniWindowRegistry.bringForward`). A page still loading takes it once it shows here; not under a question.
  func focusPage() {
    guard !isPrompting, let tab, let browser = app.runtime.browser(for: tab), let window, !(window.firstResponder is NSTextView) else { return }
    app.runtime.focusPage(browser, in: window)
  }

  /// While a question shows, the page under the scrim gets no hover effects and gives up the keyboard (the main
  /// window: `updateMouseShield`, `modalPresentationDidChange`); afterwards the page takes the keyboard back.
  func questionDidChange(showing: Bool) {
    guard let tab, let browser = app.runtime.browser(for: tab), let window else { return }
    browser.setIgnoresMouseMoves(showing)
    if showing {
      if let responder = window.firstResponder as? NSView, responder.isDescendant(of: browser.view) { window.makeFirstResponder(nil) }
    } else if window.isKeyWindow, !(window.firstResponder is NSTextView) {
      app.runtime.focusPage(browser, in: window)
    }
  }

  /// The native close button (shown in full screen) is the close light: the window closes quietly, the page kept in its
  /// workspace with its questions (`AppEffects.closeMiniWindow`). Done, signing out and quitting close it directly.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard let tab else { return true }
    app.effects.closeMiniWindow(tab)
    return false
  }

  func windowWillClose(_ notification: Notification) {
    NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
    NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
    workspaceList?.dispose()
    keyKeeper.cancel()
    prompt.answer(false)
    if let window { MiniWindowVideoGlassWatch.shared.leave(window) }   // live glass as it goes, no hold
    settleWindowCards()
    (window?.contentView as? MiniWindowRoot)?.dropAgentParts()
    if let tab {
      app.commandSystem?.env.modals.miniWindowDidClose(tabID: tab.id, pageReturns: promptsHandOff != nil)
      // Its page hovers again, unless a card of its own is still up over it (it shows with the page, `PageCards`).
      app.runtime.browser(for: tab)?.setIgnoresMouseMoves(PageCards.hasCard(tab.id))
    }
    onClose(app)
  }

  /// This window's own cards as it closes (the page's own go with the page, `PageCards`): a Peek follows the page to the
  /// main window when that shows it, else it closes; a "Close pop-up?" asked here is dropped (its buttons act on this
  /// window's cards); anything else follows the page back, or is answered no when it closes instead (Done, signing out,
  /// quitting).
  private func settleWindowCards() {
    for modal in modals.take() {
      if case .confirmation = modal, promptsHandOff != nil { continue }
      if case .popup(let handle, _) = modal {
        // Over a Peek (its page's pop-up, an extension's window), with the page going back unseen: folded back for the
        // Peek to be kept as a page (its full screen), the kept page takes it next (`TabRuntime.adoptPopup`); closed
        // with the close light while the main window wouldn't show the page (`AppEffects.closeMiniWindow`), or
        // otherwise with its Peek here, it goes with that Peek (`peekWent`: a pop-up closes, an extension's window
        // moves to the page in front).
        if promptsHandOff != nil, !handOffShowsPage, app.runtime.isOverPeek(handle) { continue }
        // Closed quietly, as Done closes a pop-up (no "Peek closed" toast or Undo: its page isn't shown).
        if let promptsHandOff, handOffShowsPage { promptsHandOff.present(modal, for: tab?.id) } else { app.runtime.closePopup(handle) }
      } else if let promptsHandOff {
        promptsHandOff.present(modal, for: tab?.id)
      } else {
        ModalPresenter.answerDefault(modal)
      }
    }
    // Back to its workspace unseen (the close light): its page's cards wait with it (`PageCards`), but a running job's
    // page's held kinds go back to the needs-you list, as at a pane leave.
    if promptsHandOff != nil, !handOffShowsPage, let id = tab?.id { app.services.needsYou.holdQuestions(ofPages: [id]) }
  }

  func windowDidBecomeKey(_ notification: Notification) {
    matchTitlebarBackdrop()
    // Its page is the one extensions act on now (Chrome's active tab and current window: `AppState.activateFocusedPage`).
    // Not as the app quits, when it is key only because the browser window left the screen before it.
    guard app.services.windows?.quitting != true else { return }
    if let tab, app.runtime.browser(for: tab) != nil { app.runtime.activate(tab, notesAccess: false) }
  }
  func windowDidResignKey(_ notification: Notification) {
    matchTitlebarBackdrop()
    keyKeeper.keyMoved()
  }

  /// Whether it has the keyboard (`MiniWindowState.isKey`): itself, or one of its own sheets or panels (the list a
  /// corner card's ⌄ opens, a popover from its header), which keep it the window in use (`KeyboardOwner`), as macOS keeps
  /// a window active under its popover. A window becoming key decides; one of its own resigning clears it, and its next
  /// panel becoming key sets it again within the same event, so the lights and toasts never see the gap.
  @objc private nonisolated func keyboardMoved(_ notification: Notification) {
    let id = (notification.object as AnyObject?).map(ObjectIdentifier.init)
    let became = notification.name == NSWindow.didBecomeKeyNotification
    MainActor.assumeIsolated {
      guard let window, let moved = NSApp.windows.first(where: { ObjectIdentifier($0) == id }) else { return }
      let ours = KeyboardOwner.owner(of: moved) === window
      if became {
        if state.isKey != ours { state.isKey = ours }
      } else if ours, state.isKey {
        state.isKey = false
      }
    }
  }

  // Whether its page can be seen (`TabLiveState.miniWindowOnScreen`, the player card's rule).
  func windowDidChangeOcclusionState(_ notification: Notification) { noteOnScreen() }
  func windowDidMiniaturize(_ notification: Notification) { noteOnScreen() }
  func windowDidDeminiaturize(_ notification: Notification) { noteOnScreen() }
  func windowDidChangeScreen(_ notification: Notification) { matchTitlebarBackdrop() }
  func windowDidEndLiveResize(_ notification: Notification) { matchTitlebarBackdrop() }

  @objc private nonisolated func activeSpaceDidChange(_ notification: Notification) {
    scheduleTitlebarBackdropMatch()
  }

  /// AppKit can replace its titlebar while propagating appearance or Space changes.
  nonisolated func scheduleTitlebarBackdropMatch() {
    DispatchQueue.main.async { [weak self] in self?.matchTitlebarBackdrop() }
  }

  func matchTitlebarBackdrop() {
    guard let window, (window as? StaysClosedWindow)?.isClosed != true else { return }
    titlebarBackdrop.update(in: window, suppress: !state.isFullScreen && !window.styleMask.contains(.fullScreen))
  }

  func noteOnScreen() {
    guard let window, let tab, tab.liveState.miniWindowID == id else { return }
    // A background test run's windows are on a desktop of their own, never seen: open and out of the Dock is on screen.
    let seen = window.isVisible && !window.isMiniaturized
      && (TestLaunch.keepsOwnDesktop || (window.occlusionState.contains(.visible) && !Self.isBehindOwnWindow(window)))
    if tab.liveState.miniWindowOnScreen != seen { tab.liveState.miniWindowOnScreen = seen }
  }

  /// Wholly behind a browser window or another mini-window. macOS's occlusion still counts it as seen there: Dew's
  /// windows aren't opaque (the frame and the sidebar show what's behind them), so none of them ever occludes another.
  /// The order is the window server's (`NSApp.orderedWindows` is creation order off the active Space).
  static func isBehindOwnWindow(_ window: NSWindow) -> Bool {
    guard window.windowNumber > 0,
          let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], CGWindowID(window.windowNumber)) as? [[String: Any]]
    else { return false }
    let pid = ProcessInfo.processInfo.processIdentifier
    return above.contains { info in
      guard (info[kCGWindowOwnerPID as String] as? Int32) == pid, let number = info[kCGWindowNumber as String] as? Int,
            let other = NSApp.window(withWindowNumber: number), other is MainWindow || other is MiniWindow else { return false }
      return other.isVisible && !other.isMiniaturized && other.alphaValue > 0.5 && other.frame.contains(window.frame)
    }
  }

  /// Out of full screen, macOS hands the keyboard to the browser window about half a second later: the mini-window that
  /// was key as it began leaving keeps it, unless something chose another window meanwhile (`ExitKeyKeeper`).
  private lazy var keyKeeper = ExitKeyKeeper(window: window, browserWindow: { [weak self] in self?.app.window })

  func windowWillEnterFullScreen(_ notification: Notification) {
    defer { if let window { MiniWindowVideoGlassWatch.shared.leave(window) } }   // live glass for full screen, no hold
    installSwiftUIChromeIfNeeded()
    pageEntryStarted = true
    state.isFullScreen = true
    matchTitlebarBackdrop()
    setStandardButtonsHidden(false)
  }

  /// In full screen for its page, which left fullscreen while the window was still on its way in (Esc during the
  /// animation: macOS ignored the way out asked then): out again now.
  func windowDidEnterFullScreen(_ notification: Notification) {
    exitRetries = 0
    if !pageWantsFullScreen { leaveFullScreenForPage() }
  }

  /// Leaving window full screen also takes the page out of HTML fullscreen.
  func windowWillExitFullScreen(_ notification: Notification) {
    isLeavingFullScreen = true
    pageExit &+= 1
    if window?.isKeyWindow == true { keyKeeper.exitBegan() }
    state.isFullScreen = false
    setStandardButtonsHidden(true)
    guard let tab, tab.liveState.isFullscreen else { return }
    app.runtime.browser(for: tab)?.exitFullscreen()
  }

  /// macOS gave up an entry it announced (⌃⌘F again while the window was still leaving full screen): back to the
  /// windowed look `windowWillEnterFullScreen` changed, or the window stays windowed with the system's stoplights shown
  /// over its header and its own hidden. As the browser window (`MainWindowController.windowDidFailToEnterFullScreen`).
  func windowDidFailToEnterFullScreen(_ window: NSWindow) {
    state.isFullScreen = false
    matchTitlebarBackdrop()
    fullScreenIsPages = false
    setStandardButtonsHidden(true)
    MiniWindowVideoGlassWatch.shared.recheck()   // windowed again: over a video, the picture again
    // An entry for the page's HTML fullscreen: the page leaves it too, as on the way out (`windowWillExitFullScreen`),
    // or it stays in fullscreen inside a plain window.
    guard let tab, tab.liveState.isFullscreen else { return }
    app.runtime.browser(for: tab)?.exitFullscreen()
  }

  /// Out of full screen. The page went back into fullscreen meanwhile (its button again during the exit): in again.
  func windowDidExitFullScreen(_ notification: Notification) {
    fullScreenIsPages = false
    isLeavingFullScreen = false
    exitRetries = 0
    matchTitlebarBackdrop()
    keyKeeper.exitEnded()
    if pageFullScreenAfterExit {
      pageFullScreenAfterExit = false
      if pageWantsFullScreen { enterFullScreenForPage() }
    }
  }

  /// The way back that `windowWillExitFullScreen` announced didn't happen: still in full screen, its look again. Still
  /// the page's full screen with the page out of it: tried again once the transition in the way is over.
  func windowDidFailToExitFullScreen(_ window: NSWindow) {
    isLeavingFullScreen = false
    pageExit &+= 1
    pageFullScreenAfterExit = false
    keyKeeper.cancel()
    state.isFullScreen = true
    setStandardButtonsHidden(false)
    guard fullScreenIsPages, exitRetries < 2 else { return }
    let exit = pageExit
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      MainActor.assumeIsolated {
        // Not once a newer way out has been asked or begun (⌃⌘F meanwhile): that one has its own retry.
        guard let self, exit == self.pageExit, self.fullScreenIsPages, !self.pageWantsFullScreen, self.exitRetries < 2 else { return }
        self.exitRetries += 1
        self.leaveFullScreenForPage()
      }
    }
  }

  private func setStandardButtonsHidden(_ hidden: Bool) {
    window?.setStandardButtonsHidden(hidden)
  }

  /// The size new mini-windows take: this one's as the person sized it, not the screen's while it's in full screen (it
  /// stayed the screen's when the window closed there, and the next mini-window opened as big as the display).
  func windowDidResize(_ notification: Notification) {
    installSwiftUIChromeIfNeeded()
    guard let window, !state.isFullScreen, !window.styleMask.contains(.fullScreen) else { return }
    app.defaults.set(NSStringFromSize(window.frame.size), forKey: MiniWindowRegistry.sizeKey)
  }
}

/// Bare placeholder content view used briefly on cold external-link launches (`deferSwiftUIChrome: true`) so Chromium
/// composites and paints the page at its exact final `pageFrame` before the window's full content is built.
@MainActor
private final class MiniWindowEarlyContentView: NSView {
  let browserContainer: BrowserContainerView
  var onNeedFullChrome: (@MainActor () -> Void)?
  private let headerHeight = MiniWindowRegistry.headerHeight
  private var headerTracking: NSTrackingArea?

  init(frame: NSRect, windowCornerRadius: CGFloat) {
    let radius = ShellGeometry.cardCornerRadius(windowCornerRadius: windowCornerRadius)
    let pageRadius = max(0, radius - ShellGeometry.cardOutlineInset)
    let pageFrame = Self.pageRect(in: frame.size, header: MiniWindowRegistry.headerHeight)
    browserContainer = BrowserContainerView(frame: pageFrame)
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = true
    layer?.cornerRadius = windowCornerRadius
    layer?.cornerCurve = WindowCorners.layerCurve
    layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    browserContainer.layer?.cornerRadius = pageRadius
    addSubview(browserContainer)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    (window?.windowController as? MiniWindowController)?.scheduleTitlebarBackdropMatch()
  }

  static func pageRect(in size: CGSize, header: CGFloat) -> CGRect {
    let card = CGRect(x: 8, y: header, width: max(0, size.width - 16), height: max(0, size.height - header - 8))
    return card.insetWithin(dx: ShellGeometry.cardOutlineInset, dy: ShellGeometry.cardOutlineInset)
  }

  func attach(_ browserView: NSView) {
    let pageFrame = Self.pageRect(in: bounds.size, header: headerHeight)
    browserContainer.frame = pageFrame
    browserContainer.show(browserView, frame: CGRect(origin: .zero, size: pageFrame.size))
  }

  override func layout() {
    super.layout()
    let pageFrame = Self.pageRect(in: bounds.size, header: headerHeight)
    if browserContainer.frame != pageFrame { browserContainer.frame = pageFrame }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let headerTracking { removeTrackingArea(headerTracking) }
    let strip = NSRect(x: 0, y: 0, width: bounds.width, height: headerHeight)
    // Pointer action: none — mount full mini-window chrome as soon as the pointer enters the top header strip
    let area = NSTrackingArea(rect: strip, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
    addTrackingArea(area)
    headerTracking = area
  }

  // Pointer action: none — mount full mini-window chrome on header hover
  override func mouseEntered(with event: NSEvent) { onNeedFullChrome?() }
  // Pointer action: none — mount full mini-window chrome on header click before forwarding drag/click
  override func mouseDown(with event: NSEvent) {
    onNeedFullChrome?()
    super.mouseDown(with: event)
  }
}

/// Keeps the keyboard for a mini-window leaving full screen: macOS hands it to the browser window around the end of the
/// exit (⌃⌘F pressed to go back in, and every key, went there). Armed as the exit begins, if the mini-window is key. It
/// gives up as soon as anything chooses another window: a mouse button pressed or let go, or a key pressed, anywhere but
/// in this mini-window (input there goes on choosing it, unless the keyboard moves while it's handled: ⌘`, a key
/// equivalent bringing a window forward); another window taking the keyboard while such input is handled; a menu item; the app leaving the front or hiding; a Space change after the exit's own; an Apple event; or the
/// app bringing a window forward itself (`BrowserWindows.bringForward`, a link from another app). Otherwise, as the exit
/// ends, it makes the mini-window key again if the keyboard went to its own browser window (or nowhere); and once,
/// within the 1.5 s after, takes it back the same way. Everything is checked again when that runs.
@MainActor
final class ExitKeyKeeper {
  static let windowChosen = Notification.Name("DewWindowChosen")
  /// How long after the exit it takes the keyboard back (macOS's handoff comes around the exit's end).
  static let keepsKeyFor: TimeInterval = 1.5
  /// How many times a keeper made its mini-window key again (E2E: who moved the keyboard).
  static private(set) var takeBacks = 0
  private static let choosingInput: Set<NSEvent.EventType> = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                                             .otherMouseDown, .otherMouseUp, .keyDown]
  /// The last clicks and keys browser windows and mini-windows were sent (timestamp, window): one delivered by a
  /// full-screen transition's own event loop reaches no event monitor, only the window.
  private static var inputs: [(time: TimeInterval, window: ObjectIdentifier)] = []

  /// Clicks and keys noted so far (E2E: did the windows see the input).
  static private(set) var notedInputs = 0

  static func noteInput(_ event: NSEvent, in window: NSWindow) {
    guard choosingInput.contains(event.type) else { return }
    notedInputs += 1
    inputs.append((event.timestamp, ObjectIdentifier(window)))
    if inputs.count > 32 { inputs.removeFirst(inputs.count - 32) }
  }

  /// A click or a key since the exit began in another window than this mini-window, other than the one it began with.
  private var inputElsewhereSinceArming: Bool {
    guard let armedAt else { return false }
    let mine = window.map(ObjectIdentifier.init)
    return Self.inputs.contains { $0.time > armedAt && $0.time != armingEvent && $0.window != mine }
  }

  /// Input that chooses another window: a click or a key, not the one the exit began with, not in this mini-window.
  private func choosesElsewhere(_ event: NSEvent) -> Bool {
    Self.choosingInput.contains(event.type) && event.timestamp != armingEvent && (event.window == nil || event.window !== window)
  }
  private weak var window: NSWindow?
  private let browserWindow: () -> NSWindow?
  private var armed = false
  /// A key pressed in this mini-window (its timestamp) is being handled: set by the monitor, cleared on the next
  /// main-queue turn. If the keyboard moves while that very key is the event being handled, the key chose the other
  /// window (⌘`, a key equivalent bringing a window forward); macOS's own handoff comes with an event of its own.
  private var ownKeyInFlight: TimeInterval?
  private var exitDone = false
  private var deadline: TimeInterval = 0
  private var monitor: Any?
  private var observers: [(NotificationCenter, NSObjectProtocol)] = []
  private var generation = 0
  /// The event the exit began with (⌃⌘F, the green button): what it brings along (its menu action, its key-up) isn't a
  /// new choice.
  private var armingEvent: TimeInterval?
  /// When it was armed, on the events' clock (`ProcessInfo.systemUptime`).
  private var armedAt: TimeInterval?

  init(window: NSWindow?, browserWindow: @escaping () -> NSWindow?) {
    self.window = window
    self.browserWindow = browserWindow
  }

  func exitBegan() {
    cancel()
    armed = true
    exitDone = false
    generation &+= 1
    // The event the exit began with is this mini-window's (⌃⌘F pressed there, its green button). On a busy Mac the
    // exit can be announced while other input is handled (a click on the browser window): that one is a choice, not
    // the exit's own.
    let current = NSApp.currentEvent
    armingEvent = current.flatMap { $0.window === window ? $0.timestamp : nil }
    armedAt = armingEvent ?? ProcessInfo.processInfo.systemUptime
    let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .keyDown]
    // Pointer action: none — input while a mini-window question is up
    monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
      nonisolated(unsafe) let event = event
      MainActor.assumeIsolated {
        guard let self else { return }
        if self.choosesElsewhere(event) {
          self.cancel()
        } else if event.type == .keyDown, event.window === self.window, event.timestamp != self.armingEvent {
          let key = event.timestamp
          self.ownKeyInFlight = key
          DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { if self?.ownKeyInFlight == key { self?.ownKeyInFlight = nil } }
          }
        }
      }
      return event
    }
    let center = NotificationCenter.default, workspace = NSWorkspace.shared.notificationCenter
    let cancelling: [(NotificationCenter, Notification.Name)] = [
      (center, NSApplication.didResignActiveNotification), (center, NSApplication.didHideNotification),
      (center, NSMenu.didSendActionNotification), (center, Self.windowChosen),
    ]
    for (c, name) in cancelling {
      observers.append((c, c.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.cancelUnlessArmingEvent() }
      }))
    }
    // The exit's own Space change comes before it ends: only one after it counts.
    observers.append((workspace, workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { if self?.exitDone == true { self?.cancel() } }
    }))
    // An exit that never ends (a stalled transition) doesn't keep it armed.
    let armedGeneration = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
      MainActor.assumeIsolated { if let self, self.generation == armedGeneration, !self.exitDone { self.cancel() } }
    }
  }

  func exitEnded() {
    guard armed else { return }
    if inputElsewhereSinceArming { cancel(); return }
    exitDone = true
    deadline = ProcessInfo.processInfo.systemUptime + Self.keepsKeyFor
    takeBackIfAllowed()
    let armedGeneration = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepsKeyFor) { [weak self] in
      MainActor.assumeIsolated { if let self, self.generation == armedGeneration { self.cancel() } }
    }
  }

  /// The mini-window stopped being key. While a click or a key elsewhere is being handled, or a key of this
  /// mini-window's (⌘`, a key equivalent bringing another window forward), that input chose the other window (the
  /// transition's own event loop can deliver a click unseen by the monitor): it stays. Otherwise it's macOS handing the
  /// keyboard on: once the exit is over, taken back on the next turn (checked again there); during it, as it ends.
  func keyMoved() {
    guard armed else { return }
    if let key = ownKeyInFlight, let event = NSApp.currentEvent, event.type == .keyDown, event.timestamp == key {
      cancel()
      return
    }
    if let event = NSApp.currentEvent, choosesElsewhere(event) {
      cancel()
      return
    }
    guard exitDone else { return }
    let armedGeneration = generation
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == armedGeneration, self.armed else { return }
        if self.takeBackIfAllowed() { self.cancel() }
      }
    }
  }

  /// Makes the mini-window key when nothing chose another window: still armed, within the deadline, the app in front,
  /// no Apple event under way, and the keyboard with its own browser window or nowhere. True when it did.
  @discardableResult
  private func takeBackIfAllowed() -> Bool {
    guard armed, !inputElsewhereSinceArming, let window, window.isVisible, !window.isKeyWindow, NSApp.isActive,
          ProcessInfo.processInfo.systemUptime < deadline, NSAppleEventManager.shared().currentAppleEvent == nil
    else { return false }
    let key = NSApp.keyWindow
    guard key == nil || key === browserWindow() else { return false }
    window.makeKeyAndOrderFront(nil)
    Self.takeBacks += 1
    return true
  }

  /// A menu action, a chosen window…: unless it came with the event the exit began with. One that came with a key
  /// pressed in this mini-window (a key equivalent typed there) cancels only if the keyboard went elsewhere with it
  /// (seen once the key is handled: `bringForward` announces the window before making it key).
  private func cancelUnlessArmingEvent() {
    if let event = NSApp.currentEvent {
      if let armingEvent, event.timestamp == armingEvent { return }
      if event.type == .keyDown, event.window === window {
        let armedGeneration = generation
        DispatchQueue.main.async { [weak self] in
          MainActor.assumeIsolated {
            guard let self, self.generation == armedGeneration, self.armed, let key = NSApp.keyWindow, key !== self.window else { return }
            self.cancel()
          }
        }
        return
      }
    }
    cancel()
  }

  func cancel() {
    armed = false
    generation &+= 1
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    for (center, token) in observers { center.removeObserver(token) }
    observers.removeAll()
  }
}

final class MiniWindow: StaysClosedWindow {
  // Takes the keyboard whenever it is open (never once closed: `StaysClosedWindow`), except while Dew gives it back to
  // the app a closing mini-window came from (`MiniWindowRegistry.handingKeyboardBack`).
  override var canBecomeKey: Bool { !isClosed && !MiniWindowRegistry.handingKeyboardBack }
  override var canBecomeMain: Bool { super.canBecomeMain && !MiniWindowRegistry.handingKeyboardBack }

  /// Never under `Metrics.miniWindowMin`: its root NSHostingView clears the window's content minimum to 0 × 0, as the
  /// main window's does (`MainWindow.contentMinSize`).
  override var contentMinSize: NSSize {
    get { super.contentMinSize }
    set { super.contentMinSize = MainWindow.floored(newValue, at: Metrics.miniWindowMin) }
  }

  var acceptsResponder: ((NSResponder?) -> Bool)?

  override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
    guard acceptsResponder?(responder) != false else { return false }
    return super.makeFirstResponder(responder)
  }

  /// See `MainWindow.keyEventFallback` (a pop-out leaves full screen after HTML fullscreen too).
  var keyEventFallback: (@MainActor (NSEvent) -> NSEvent?)?

  /// macOS's title-bar double-click counts no clicks here: two quick clicks on ⌄ or the header's other buttons never zoom
  /// the window, and a double-click on the header's empty strip zooms it once, by the strip's own (`TopBarChromeNSView`).
  private(set) lazy var titleBarDoubleClick = TitleBarDoubleClickFilter(window: self) { _ in false }

  // Pointer action: none — keys, and the title bar's double-click kept to the strip
  override func sendEvent(_ event: NSEvent) {
    switch PageCardsLayerView.filter(event, in: self) {
    case .drop: return
    case .resend(let first): return sendEvent(first)
    case .pass: break
    }
    if event.type == .leftMouseDown { titleBarDoubleClick.prepare() }
    ExitKeyKeeper.noteInput(event, in: self)
    PageCardsLayerView.linkFieldsBeforeTab(event, in: self)
    guard event.type == .keyDown || event.type == .keyUp, let fallback = keyEventFallback else { return super.sendEvent(event) }
    if let event = fallback(event) { super.sendEvent(event) }
  }
}

/// Floating window for Document Picture-in-Picture (`documentPictureInPicture.requestWindow()`).
@MainActor
enum PictureInPictureWindowController {
  private static var panels: [BrowserID: NSPanel] = [:]

  /// Every Picture in Picture window closes (another account's data opens in this process).
  static func closeAll() {
    for panel in panels.values { panel.close() }
    panels = [:]
  }

  static func show(_ browser: any BrowserHandle) {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.level = .floating
    // Follows the user across Spaces — except in background test runs, where it stays on the app's own desktop.
    panel.collectionBehavior = TestLaunch.keepsOwnDesktop ? [.fullScreenAuxiliary] : [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.title = browser.state.title.isEmpty ? "Picture in Picture" : browser.state.title
    let container = BrowserContainerView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    container.autoresizingMask = [.width, .height]
    browser.view.autoresizingMask = [.width, .height]
    panel.contentView = container
    container.show(browser.view, frame: container.bounds)
    browser.setVisible(true)
    if let screen = NSScreen.main {
      panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - 420, y: screen.visibleFrame.minY + 20))
    }
    panel.orderFrontRegardless()
    // Its page draws now, as other windows' pages do when they come on screen: a panel ordered in without becoming key
    // gets no key change, and AppKit tells of the panel only by its occlusion, which isn't sure to change.
    HostWindowShown.post(panel)
    panels[browser.id] = panel
  }
}
