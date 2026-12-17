import AppKit
import DewCore

/// How macOS made Dew the active app, from the activation event's `data2` (`NSApp.currentEvent` at
/// `willBecomeActiveNotification`). The bits are undocumented; measured the same on macOS 15.7, 26.6 and 27.2:
/// a link or file through Launch Services 0x440, ⌘-Tab and a Dock click 0x50, `open -a` with nothing to open, Dew's
/// own `activate` and a click on a Dew window 0x40. A click (or key) in a Dew window also makes AppKit activate Dew
/// inside that event, a moment before the activation event comes: the person's own input, nothing to open.
enum DewActivation: Equatable {
  /// Something to open: a link clicked in another app, a file. AppKit raises Dew's front window only.
  case link
  /// The person brought Dew forward (⌘-Tab, the Dock): every window comes forward.
  case allWindows
  /// Neither (`open -a` with nothing to open, Dew's own `activate`, a click or key in a Dew window).
  case plain
  /// No event, or an activation event without the bits above: a macOS that doesn't set them.
  case unknown

  static func of(_ event: NSEvent?) -> DewActivation {
    guard let event else { return .unknown }
    if [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown].contains(event.type) { return .plain }
    guard event.type == .appKitDefined, event.subtype == .applicationActivated else { return .unknown }
    let bits = event.data2
    guard bits & 0x40 != 0 else { return .unknown }
    return bits & 0x400 != 0 ? .link : bits & 0x10 != 0 ? .allWindows : .plain
  }
}

/// A window nobody sees (clear, 1×1, borderless, not in the Window menu, Mission Control, ⌘` or accessibility) that
/// takes the keyboard while Dew becomes active for a link, so AppKit's activation shows it instead of the main window:
/// activation re-shows the window Dew last had key and main, over the app in front, without asking `canBecomeKey`.
/// The main window is held (`MainWindow.heldForMiniWindow`) meanwhile. With no main window to hold (minimized, full
/// screen, none), it stands in for whichever window AppKit would re-show (an older mini-window). The link's mini-window
/// takes the keyboard from it when it opens (`MiniWindowRegistry.bringForward`).
///
/// It goes when that window takes over, at a click, when Dew stops being the active app, and once Dew knows nothing comes
/// (a link opening in the main window, a file, a refused link: `linkHandled`); else after `linkWait` (a link) or
/// `MiniWindowRegistry.frontTimeout` (Dew's own activation). With no window having taken the keyboard from it, the
/// window that was to come forward does, as the activation would have raised it. Keys typed while it has the keyboard
/// go to whichever window has it after; to a link's mini-window, once its page can take them (`pageWait`).
@MainActor enum ActivationStandIn {
  /// The longest a link activation waits for its link, from Dew becoming active. Links reach Dew 15–60 ms after.
  static let linkWait: TimeInterval = 0.5
  /// The longest held keys wait for the link's page after the stand-in goes, from then: its document is in
  /// (DOMContentLoaded) ~0.3–2 s after the link. Past it they go to the mini-window as they are.
  static let pageWait: TimeInterval = 3
  /// After the page's document is in, for its own focus (an `autofocus` field, a script focusing one) to land first.
  static let pageSettle: TimeInterval = 0.1

  private static var window: StandInWindow?
  private static var up = false
  private static var held: MainWindow?
  /// The window activation would have re-shown, with no main window held: Dew's front window.
  private static weak var restores: NSWindow?
  /// The window that comes forward when it goes, if nothing took the keyboard meanwhile: the mini-window
  /// `bringForward` is waiting to show (`handOff`); the held main window (or `restores`) otherwise.
  private static weak var next: NSWindow?
  /// The page in `next` (a link's mini-window): held keys wait for it to load (`waitForPage`).
  private static weak var nextPage: BrowserTab?
  /// `next` shows a question of its own (a page's sign-in, "Open subpage?", a modal): keys are for it, not the page.
  private static var nextPrompting: (() -> Bool)?
  private static var waitsForLink = false
  private static var request = 0
  private static var cleanup: [() -> Void] = []
  /// Keys typed while it had the keyboard, sent on to the window that has it after.
  private static var keys: [NSEvent] = []
  /// Gone, its held keys waiting for the page in `window` to load: the person's keys typed there meanwhile wait too,
  /// after them. What ends the wait (`sendOnKeys`).
  private static var pageWaiting: (window: NSWindow, request: Int, cleanup: [() -> Void])?
  /// The page `pageWaiting` waits for.
  private static weak var waitingPage: BrowserTab?
  /// Its window shows a question of its own (`nextPrompting`).
  private static var waitingPrompting: (() -> Bool)?
  /// It's the window AppKit has as key, or will make key as Dew becomes active (`NSApp.keyWindow` is nil until then).
  private static var hasKeyboard = false

  /// Up now (E2E).
  static var isUp: Bool { up }
  /// Its window (E2E: what it shows as, and that it never shows).
  static var windowForTests: NSWindow? { window }
  /// Called as it comes up, with Dew still not active (E2E: keys typed then).
  static var onShowForTests: (() -> Void)?
  /// Keys it held and sent on (E2E).
  static private(set) var keysSentOn = 0
  /// An agent's keys it passed straight to the window they were sent (E2E).
  static private(set) var agentKeysPassedOn = 0
  /// Held keys are waiting for a link's page to load (E2E).
  static var waitsForPage: Bool { pageWaiting != nil }

  /// Up for the activation now coming, holding `main` (nil: no main window to hold; it takes the place of Dew's front
  /// window, and with none, as Dew launches, there's nothing to stand in for). `forLink`: macOS is making Dew active for
  /// something to open, which reaches Dew a moment later. Already up: it takes the keyboard back.
  static func show(holding main: MainWindow?, forLink: Bool) {
    if let window, isUp {
      // Key: a regular window (`StandInWindow`), for the activation coming
      window.makeKeyAndOrderFront(nil)
      return
    }
    let front = main == nil ? NSApp.orderedWindows.first {
      $0 !== window && $0.isVisible && !$0.isMiniaturized && $0.parent == nil && $0.sheetParent == nil && $0.level == .normal && $0.canBecomeKey
    } : nil
    guard main != nil || front != nil else { return }
    // Keys still waiting for an earlier link's page go first, where they were going.
    if pageWaiting != nil { sendOnKeys() }
    request += 1
    let shown = request
    let window = Self.window ?? StandInWindow()
    Self.window = window
    up = true
    held = main
    restores = front
    next = nil
    nextPage = nil
    nextPrompting = nil
    waitsForLink = forLink
    keys = []
    main?.heldForMiniWindow = true
    main?.resignMain()
    let over = (main ?? restores)?.frame ?? NSScreen.main?.frame ?? .zero
    window.setFrameOrigin(NSPoint(x: over.midX.rounded(), y: over.midY.rounded()))
    // Key: a regular window (`StandInWindow`): AppKit's activation re-shows it instead of the main window
    window.makeKeyAndOrderFront(nil)
    hasKeyboard = true
    let center = NotificationCenter.default
    // Posted while Dew isn't active too: a window made key then is the one AppKit's activation makes key.
    let becameKey = center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { _ in
      MainActor.assumeIsolated { hasKeyboard = true }
    }
    let resignedKey = center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { _ in
      MainActor.assumeIsolated { hasKeyboard = false }
    }
    // Leaving the front: the window to come forward is the one macOS brings back next time, raised by nothing now.
    let resign = center.addObserver(forName: NSApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { if request == shown { end(raising: false) } }
    }
    cleanup = [{ center.removeObserver(resign) }, { center.removeObserver(becameKey) }, { center.removeObserver(resignedKey) }]
    if !forLink {
      // Dew's own activation: one turn after it lands, past `bringForward`'s own handling of it.
      let active = center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
        DispatchQueue.main.async { MainActor.assumeIsolated { if request == shown { end() } } }
      }
      cleanup.append { center.removeObserver(active) }
    }
    // Pointer action: none — a click goes where it was made, and ends the stand-in (keys wait: `holds`)
    let input = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
      MainActor.assumeIsolated { if request == shown { end(choosing: false) } }
      return event
    }
    if let input { cleanup.append { NSEvent.removeMonitor(input) } }
    DispatchQueue.main.asyncAfter(deadline: .now() + (forLink ? linkWait : MiniWindowRegistry.frontTimeout)) {
      MainActor.assumeIsolated { if request == shown { end() } }
    }
    onShowForTests?()
  }

  /// A key the person typed while it has the keyboard, held for the window that has it after (`Application.dispatchEvent`,
  /// before event monitors and Dew's shortcuts see it). Addressed to whichever window macOS had as key when it was typed
  /// (the bar, the main window), it would act there. An agent's key isn't held: it goes where it's addressed (an agent
  /// typing in its own window: `AgentInput`, `WindowInput.isAgents`, `passesOn`).
  ///
  /// Gone and waiting for the link's page (`pageWaiting`), the person's keys typed in its window wait too, after them; a
  /// key with ⌘ or ⌃, or Escape (`isShortcut`), or any key while the window asks something of its own
  /// (`waitingPrompting`), sends them all on at once, itself last (a shortcut or an answer doesn't wait for the page).
  static func holds(_ event: NSEvent) -> Bool {
    guard event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged else { return false }
    if let window, isUp && hasKeyboard || NSApp.keyWindow === window, isAgents(event) { return passesOn(event, from: window) }
    guard event.type != .flagsChanged else { return false }
    guard isUp && hasKeyboard || pageWaiting.map({ NSApp.keyWindow === $0.window }) == true else { return false }
    guard !isAgents(event) else { return false }
    keys.append(event)
    if !isUp, isShortcut(event) || waitingPrompting?() == true { sendOnKeys() }
    return true
  }

  /// A key down with ⌘ or ⌃, or Escape: it acts on the window, not the page, so it doesn't wait for the page.
  private static func isShortcut(_ event: NSEvent) -> Bool {
    event.type == .keyDown && (!event.modifierFlags.isDisjoint(with: [.command, .control]) || event.keyCode == 53)
  }

  /// An agent's key (or modifier) sent to another of Dew's windows while it has the keyboard: AppKit hands a key to
  /// the key window whatever window it was sent, so it would reach this one, which does nothing with it, and the agent's
  /// typing would be lost. It goes straight to the window it was sent, as `dew ui key` sends a window that isn't key.
  private static func passesOn(_ event: NSEvent, from standIn: NSWindow) -> Bool {
    guard let to = event.window, to !== standIn, to.isVisible else { return false }
    to.sendEvent(event)
    agentKeysPassedOn += 1
    return true
  }

  private static func isAgents(_ event: NSEvent) -> Bool {
    AgentInput.eventByAgent == true || AgentInput.inCommand || WindowInput.isAgents(event)
  }

  /// `window` is coming forward for this activation (a mini-window `bringForward` waits to show): it takes the
  /// keyboard when the stand-in goes, if nothing else took it meanwhile.
  /// - Parameters:
  ///   - page: its page: keys held for it wait until it can take them.
  ///   - prompting: the window asks something of its own (a page's sign-in, a modal): keys go to it at once.
  static func handOff(to window: NSWindow, page: BrowserTab? = nil, prompting: (() -> Bool)? = nil) {
    if isUp {
      next = window
      nextPage = page
      nextPrompting = prompting
    }
  }

  /// A link or file from another app was handled (`AppDelegate.open`): a mini-window it opened took over already;
  /// anything else (the main window, nothing) ends the wait for it now.
  static func linkHandled() {
    if isUp, waitsForLink { end() }
  }

  /// Gone, the main window no longer held. With the keyboard still on it (`choosing`), the window to come forward takes
  /// it: raised as activation would have while Dew is active (`raising`), else only made the one macOS brings back.
  static func end(choosing: Bool = true, raising: Bool = true) {
    guard isUp, let window else { return }
    request += 1
    cleanup.forEach { $0() }
    cleanup = []
    up = false
    let main = held
    held = nil
    main?.heldForMiniWindow = false
    // Inactive (macOS refused Dew's activation), it can still be the window macOS brings back.
    let to = next ?? main ?? restores
    let page = next == nil ? nil : nextPage
    let prompting = next == nil ? nil : nextPrompting
    nextPage = nil
    nextPrompting = nil
    restores = nil
    if choosing, hasKeyboard, let to, to.isVisible {
      // Key: a regular window: the mini-window coming forward, or the main window, as activation would have raised it
      if raising, NSApp.isActive { DesktopFollow.leavingAlone { to.makeKeyAndOrderFront(nil) } } else { to.makeKey() }
    }
    hasKeyboard = false
    if let to, to.isKeyWindow, !to.isMainWindow, to.canBecomeMain { to.makeMain() }
    window.orderOut(nil)
    next = nil
    // Typed before the link's page is in, keys reach no field: they wait for it, with the ones the person types in its
    // window meanwhile. Not a shortcut typed already, nor keys for a question the window shows: they go now.
    if let page, let to, NSApp.keyWindow === to, !page.liveState.canTakeKeys, !keys.contains(where: isShortcut),
       prompting?() != true {
      waitForPage(page, in: to, prompting: prompting)
    } else {
      sendOnKeys(to: NSApp.keyWindow ?? to)
    }
  }

  /// Held keys wait for `page`'s document to be in (`TabLiveState.canTakeKeys`), then `pageSettle` for its own focus,
  /// then go to `window`. Sooner, all at once: a key with ⌘ or ⌃ or Escape, or typed while `window` asks something of
  /// its own (`holds`), a click, the keyboard leaving `window`, `pageWait`. With `window` closing they're dropped: they
  /// were the page's.
  private static func waitForPage(_ page: BrowserTab, in window: NSWindow, prompting: (() -> Bool)?) {
    request += 1
    let waiting = request
    let center = NotificationCenter.default
    let closes = center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
      MainActor.assumeIsolated {
        guard pageWaiting?.request == waiting else { return }
        keys = []
        endPageWait()
      }
    }
    let leaves = center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { _ in
      MainActor.assumeIsolated { if pageWaiting?.request == waiting { sendOnKeys() } }
    }
    // Pointer action: none — a click ends the wait: the waiting keys go on right after it, to wherever it left the keyboard
    let input = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
      MainActor.assumeIsolated { if pageWaiting?.request == waiting { sendOnKeys() } }
      return event
    }
    pageWaiting = (window, waiting, [{ center.removeObserver(closes) }, { center.removeObserver(leaves) }, { if let input { NSEvent.removeMonitor(input) } }])
    DispatchQueue.main.asyncAfter(deadline: .now() + pageWait) {
      MainActor.assumeIsolated { if pageWaiting?.request == waiting { sendOnKeys() } }
    }
    waitingPage = page
    waitingPrompting = prompting
    watchPage(waiting: waiting)
  }

  /// Sends the waiting keys on `pageSettle` after `waitingPage` can take them, while `waiting` is the wait.
  private static func watchPage(waiting: Int) {
    guard pageWaiting?.request == waiting, let page = waitingPage else { return }
    if page.liveState.canTakeKeys {
      DispatchQueue.main.asyncAfter(deadline: .now() + pageSettle) {
        MainActor.assumeIsolated { if pageWaiting?.request == waiting { sendOnKeys() } }
      }
      return
    }
    withObservationTracking { _ = page.liveState.canTakeKeys } onChange: {
      Task { @MainActor in watchPage(waiting: waiting) }
    }
  }

  private static func endPageWait() {
    pageWaiting?.cleanup.forEach { $0() }
    pageWaiting = nil
    waitingPage = nil
    waitingPrompting = nil
  }

  /// The keys still waiting for a link's page, to its window: now.
  private static func sendOnKeys() {
    let to = pageWaiting?.window
    endPageWait()
    sendOnKeys(to: NSApp.keyWindow ?? to)
  }

  /// The keys it held, to the window that has the keyboard now, in order.
  private static func sendOnKeys(to: NSWindow?) {
    let held = keys
    keys = []
    guard let to, !held.isEmpty else { return }
    for key in held {
      guard let event = NSEvent.keyEvent(with: key.type, location: key.locationInWindow, modifierFlags: key.modifierFlags, timestamp: key.timestamp,
                                         windowNumber: to.windowNumber, context: nil, characters: key.characters ?? "",
                                         charactersIgnoringModifiers: key.charactersIgnoringModifiers ?? "", isARepeat: key.isARepeat,
                                         keyCode: key.keyCode) else { continue }
      NSApp.postEvent(event, atStart: false)
      keysSentOn += 1
    }
  }
}

/// `ActivationStandIn`'s window: can be key and main (or AppKit's activation re-shows the main window as main), shows
/// nothing and takes no clicks.
private final class StandInWindow: NSWindow {
  init() {
    super.init(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: .borderless, backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    ignoresMouseEvents = true
    isExcludedFromWindowsMenu = true
    animationBehavior = .none
    tabbingMode = .disallowed
    // Not in Mission Control or ⌘`, and on whichever desktop is showing (no Space switch for it).
    collectionBehavior = [.transient, .ignoresCycle, .canJoinAllSpaces, .fullScreenAuxiliary]
    setAccessibilityElement(false)
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
  override func isAccessibilityElement() -> Bool { false }
}

extension TabLiveState {
  /// Keys typed now reach the page: its document is in (DOMContentLoaded) with no navigation waiting to replace it, or
  /// its load failed (the error page is all there is).
  var canTakeKeys: Bool { navigationPendingSince == nil && (mainContentLoadedAt != nil || loadError != nil) }
}
