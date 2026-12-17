import AppKit
import DewCore
import os

/// Takes the person to a browser window of Dew's left on another desktop (`BrowserWindows.bringForward(_:followToDesktop:)`,
/// `bringPageForward`): Dew activates and orders the window front with the keyboard, as Chromium brings a window forward
/// (`NativeWidgetNSWindowBridge::SetVisibilityState`), and macOS goes to its desktop.
///
/// Not with child windows attached to it: each page's hidden engine window rides on the browser window as one, and with a
/// child attached, ordering the window front made it key on its own desktop, unseen, while macOS stayed on the person's.
/// So they come off it for that moment: the engine's (`BrowserEngine.setPageWindowsOff`, attached again by the engine as
/// when their page is shown, a page that moved or closed meanwhile as it now is) and Dew's own panels over it (a popover,
/// a tip, a tooltip: unlinked where they are, linked again above it). Chromium likewise never attaches a child window to
/// one that isn't on the desktop showing (`NativeWidgetNSWindowBridge::OrderChildren`).
///
/// Every way the person brings a browser window forward ends in its `makeKeyAndOrderFront` (`MainWindow`): ⌥O and "Keep
/// in" from a mini-window, a modal asked for there, a page in a workspace another window shows, the Window menu. That
/// asks here (`follows`), and comes here when the person did it: Dew active, not keeping itself back, no `dew` command,
/// AppleScript command or agent's input behind it, and not code that brings the window forward for reasons of its own (`leavingAlone`: the
/// window shown at launch, the activation stand-in).
///
/// The window comes to the person's desktop instead (`.moveToActiveSpace` while it's ordered front, as a link's
/// mini-window does), its children back on it first so they come along, when macOS won't go there: Desktop & Dock's "When
/// switching to an application, switch to a Space with open windows for the application" off, Dew keeping itself from
/// activating (dev instances, background runs, `dew` commands), or no switch within `switchWait`, unless the person went
/// to another app meanwhile (it's left where it is then).
@MainActor enum DesktopFollow {
  /// The longest it waits for macOS to go to the window's desktop: its slide took about 0.4 to 0.6 s, so this leaves room
  /// (the window moved over mid-slide would land on the desktop being left). Only a switch that doesn't come waits it out.
  static let switchWait: TimeInterval = 1.5
  /// E2E: as if macOS didn't go to another desktop, for the move it falls back to at once.
  static var switchesOffForTests = false
  /// E2E: the window's children left on it, so macOS doesn't go there (as before they came off): the fallback after
  /// `switchWait`.
  static var keepsChildrenForTests = false

  /// macOS goes to an app's window's desktop as it comes forward (the Dock's `workspaces-auto-swoosh`, on unless turned off).
  static var macOSSwitches: Bool {
    !switchesOffForTests && CFPreferencesCopyAppValue("workspaces-auto-swoosh" as CFString, "com.apple.dock" as CFString) as? Bool != false
  }

  private static let log = Logger(subsystem: "com.dewbrowser.macos", category: "desktopFollow")
  /// While this orders a window itself: its own `makeKeyAndOrderFront` isn't the person's.
  private static var ordering = 0
  /// While code that brings a browser window forward for reasons of its own runs (`leavingAlone`).
  private static var heldBack = 0
  private static var started: TimeInterval = 0
  private static var request = 0
  private static var cleanup: [() -> Void] = []
  private static weak var target: NSWindow?
  /// The engine whose page windows are off `target` meanwhile.
  private static var engine: (any BrowserEngine)?
  /// Dew's own child windows taken off `target` meanwhile.
  private static var panels: [NSWindow] = []

  /// One line per request: how it ended, and when.
  private static func note(_ outcome: String, _ window: NSWindow) {
    let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
    log.notice("window \(window.windowNumber, privacy: .public): \(outcome, privacy: .public) after \(ms, privacy: .public) ms")
    trace("window \(window.windowNumber): \(outcome) after \(ms) ms")
  }

  /// E2E: what happened, newest last (requests and the window's own bring-forward from another desktop).
  static private(set) var traceForTests: [String] = []
  static func trace(_ line: @autoclosure () -> String) {
    guard TestLaunch.isCompiled else { return }
    traceForTests.append(line())
    if traceForTests.count > 200 { traceForTests.removeFirst(traceForTests.count - 200) }
  }

  /// `body` brings a browser window forward for reasons of its own (the window shown at launch, the activation stand-in):
  /// it doesn't take the person to another desktop.
  static func leavingAlone<T>(_ body: () throws -> T) rethrows -> T {
    heldBack += 1
    defer { heldBack -= 1 }
    return try body()
  }

  /// A request for `window` is under way (its own bring-forward already came here, `follows`).
  static func isGoing(to window: NSWindow) -> Bool { target === window }

  /// `window`'s `makeKeyAndOrderFront` from another desktop is the person's (`MainWindow`): it comes here (`go`).
  static func follows(_ window: NSWindow) -> Bool {
    ordering == 0 && heldBack == 0 && target !== window && NSApp.isActive && !AppActivation.suppressed
      && !AgentInput.isActive && DewCommands.caller == nil && NSScriptCommand.current() == nil && !TestLaunch.keepsOwnDesktop
      && window.isVisible && !window.isMiniaturized && !window.isOnActiveSpace && !window.styleMask.contains(.fullScreen)
  }

  /// `window` made key and ordered front by this, not taken for the person's own.
  private static func order(_ window: NSWindow) {
    ordering += 1
    defer { ordering -= 1 }
    window.makeKeyAndOrderFront(nil)
  }

  /// To `window`'s desktop (on another desktop, not in full screen), or `window` to the person's.
  static func go(to window: NSWindow, engine pages: any BrowserEngine) {
    if let previous = target { note("superseded", previous) }
    end()
    started = ProcessInfo.processInfo.systemUptime
    guard !AppActivation.suppressed, macOSSwitches else {
      move(window)
      return note("macOS won't switch: moved to this desktop", window)
    }
    let mine = request
    target = window
    engine = pages
    let spaces = NSWorkspace.shared.notificationCenter
    let changed = spaces.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated {
        guard request == mine, NSApp.isActive, let window = target, window.isOnActiveSpace else { return }
        note("switched", window)
        end()
      }
    }
    cleanup = [{ spaces.removeObserver(changed) }]
    if !keepsChildrenForTests { takeOffChildren(of: window) }
    // Activated first, as Chromium does (ordered front before, a window of an app that isn't active doesn't become key).
    NSApp.activate(ignoringOtherApps: true)
    order(window)
    DispatchQueue.main.asyncAfter(deadline: .now() + switchWait) { MainActor.assumeIsolated { if request == mine { settle() } } }
  }

  /// `window`'s child windows off it until `end`: with one attached, macOS stays on the person's desktop.
  private static func takeOffChildren(of window: NSWindow) {
    engine?.setPageWindowsOff(true, of: window)
    panels = window.childWindows ?? []
    for panel in panels { window.removeChildWindow(panel) }
  }

  /// The wait is over: on the window's desktop with Dew active, done. Otherwise its children go back on it and it comes to
  /// the person's desktop with them, unless the person went to another app meanwhile.
  private static func settle() {
    guard let window = target else { return end() }
    if NSApp.isActive, window.isOnActiveSpace, window.isKeyWindow {
      note("switched", window)
      return end()
    }
    let dewInFront = NSApp.isActive
    end()
    guard dewInFront else { return note("no switch, another app in front: left where it is", window) }
    move(window)
    note("no switch: moved to this desktop", window)
  }

  /// `window` to the desktop the person is on, in front with the keyboard, Dew active.
  private static func move(_ window: NSWindow) {
    guard window.isVisible, !window.isOnActiveSpace else { return front(window) }
    let added = !window.collectionBehavior.contains(.moveToActiveSpace)
    if added { window.collectionBehavior.insert(.moveToActiveSpace) }
    front(window)
    // Kept a moment: the window server moves it as AppKit orders it front.
    if added {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak window] in
        MainActor.assumeIsolated { _ = window?.collectionBehavior.remove(.moveToActiveSpace) }
      }
    }
  }

  private static func front(_ window: NSWindow) {
    order(window)
    if !NSApp.isActive { AppActivation.activate(ignoringOtherApps: true) }
  }

  /// Ends the request under way, on every path (a switch, no switch, a newer request): the page windows are the engine's
  /// again, and Dew's panels still shown go back above the window (one closed meanwhile stays closed).
  private static func end() {
    let window = target, pages = engine, kids = panels
    request += 1
    target = nil
    engine = nil
    panels = []
    cleanup.forEach { $0() }
    cleanup = []
    guard let window else { return }
    pages?.setPageWindowsOff(false, of: window)
    for kid in kids where kid.parent == nil && kid.isVisible { window.addChildPanel(kid, ordered: .above) }
  }
}
