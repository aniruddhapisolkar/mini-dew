import AppKit
import DewCore

/// Where a link from another app was opened (`LinkDisplay`): its mini-window opens on that display, not on the main
/// window's. `screenInUse` alone took the key window's display whenever Dew was already the active app as the link
/// arrived, which macOS makes it before the link's Apple Event is handled: a link clicked on a second display opened on
/// the main window's.
@MainActor enum LinkSourceDisplay {
  /// When Dew last became the active app.
  private static var activeSince: Date?
  /// The last other app that was in front: the one a link came from when macOS made Dew active for it.
  private static var lastOtherApp: pid_t?
  private static var observers: [NSObjectProtocol] = []
  /// E2E: other apps' windows as a test sets them (Finder may show windows of its own).
  static var windowsForTests: [LinkDisplay.Window]?
  /// E2E: how the link was opened, as a test sets it (its moves and opens press nothing).
  static var inputForTests: LinkDisplay.Input?

  /// From launch (`applicationWillFinishLaunching`, before any link's Apple Event).
  static func start() {
    guard observers.isEmpty else { return }
    let own = ProcessInfo.processInfo.processIdentifier
    if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front != own { lastOtherApp = front }
    if NSApp.isActive { activeSince = Date() }
    observers.append(NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
      let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
      MainActor.assumeIsolated { if let pid, pid != own { lastOtherApp = pid } }
    })
    // AppKit's own, as Dew becomes active (the workspace's comes later).
    observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willBecomeActiveNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated {
        // Still the app the person was in: the workspace hasn't moved on yet.
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front != own { lastOtherApp = front }
        activeSince = Date()
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { activeSince = nil }
    })
  }

  /// The display a link from another app opens its mini-window on (`LinkDisplay.display`); the main one when none fits.
  static var screen: NSScreen? {
    let screens = NSScreen.screens
    let own = ProcessInfo.processInfo.processIdentifier
    let active = NSApp.isActive
    // Active with no time kept: it became so as this launch began, for the link.
    let activeFor = active ? activeSince.map { Date().timeIntervalSince($0) } ?? 0 : nil
    let keyScreen = active ? NSApp.keyWindow?.screen.flatMap { key in screens.firstIndex { MiniWindowRegistry.isOn($0, key) } } : nil
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let source = active ? lastOtherApp : (front == own ? lastOtherApp : front)
    let index = LinkDisplay.display(screens: screens.map(\.frame), keyScreen: keyScreen, activeFor: activeFor,
                                    input: inputForTests ?? lastInput, source: source,
                                    windows: windowsForTests ?? windows(excluding: own), pointer: NSEvent.mouseLocation)
    return index.map { screens[$0] } ?? NSScreen.main
  }

  /// The person's last press anywhere on the Mac: a click or a key. The times need no Input Monitoring permission (no
  /// event is read, only when the last of a kind was).
  private static var lastInput: LinkDisplay.Input {
    func since(_ type: CGEventType) -> TimeInterval { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type) }
    return LinkDisplay.lastInput(sinceClick: min(since(.leftMouseDown), since(.rightMouseDown), since(.otherMouseDown)),
                                 sinceKey: since(.keyDown))
  }

  /// Other apps' ordinary windows showing now, front to back, in AppKit's coordinates. Owner, layer and bounds need no
  /// Screen Recording permission. Tiny or see-through ones (an app's hidden helper window) don't count.
  private static func windows(excluding own: pid_t) -> [LinkDisplay.Window] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
          let primary = NSScreen.screens.first?.frame else { return [] }
    return list.compactMap { info in
      guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != own,
            (info[kCGWindowLayer as String] as? Int) == 0,
            ((info[kCGWindowAlpha as String] as? Double) ?? 1) >= 0.01,
            let bounds = info[kCGWindowBounds as String] as? NSDictionary,
            let rect = CGRect(dictionaryRepresentation: bounds),
            rect.width >= 100, rect.height >= 60 else { return nil }
      // The window server's origin is the main display's top left.
      return LinkDisplay.Window(pid: pid, frame: CGRect(x: rect.minX, y: primary.maxY - rect.maxY, width: rect.width, height: rect.height))
    }
  }
}
