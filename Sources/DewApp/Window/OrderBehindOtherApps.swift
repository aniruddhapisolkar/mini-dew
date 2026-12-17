import AppKit

/// Dew's windows that had another app's window in front of them, each with the window just in front of it, as the
/// window server ordered them. A mini-window brought forward from another app puts them back there once Dew is active
/// (`MiniWindowRegistry.bringForward`), should activating Dew have raised its main window with the mini-window, over
/// the app the person had in front of it, on that display or another one (`ActivationStandIn` keeps it from that).
/// Only the mini-window comes forward.
@MainActor struct OrderBehindOtherApps {
  /// Front to back: a Dew window's number, and the number of the other app's window nearest in front of it.
  private let pairs: [(own: Int, under: Int)]

  /// The order before Dew last became active (`NSApplication.willBecomeActiveNotification`), and when: macOS makes Dew
  /// active for a link from another app before the link reaches it. Kept only when macOS made Dew active for something
  /// to open (`DewActivation.link`), or didn't say why (`.unknown`). Then also dropped at the first click or key in Dew
  /// after that: the person brought Dew forward themselves, and what they raised stays raised. macOS making Dew active
  /// for a link presses nothing in Dew.
  private static var beforeActivation: (order: OrderBehindOtherApps, at: TimeInterval)?
  private static var observer: NSObjectProtocol?
  /// Watches for that first click or key while `beforeActivation` is kept.
  private static var inputMonitor: Any?

  /// From launch, before any link (`applicationWillFinishLaunching`).
  static func start() {
    guard observer == nil else { return }
    observer = NotificationCenter.default.addObserver(forName: NSApplication.willBecomeActiveNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { keepBeforeActivation() }
    }
  }

  private static func keepBeforeActivation() {
    // Read while AppKit handles the activation event, before it re-shows the window it last had key.
    let activation = DewActivation.of(NSApp.currentEvent)
    // ⌘-Tab, the Dock (every window comes forward, and stays), Dew's own activation: nothing to put back.
    guard activation == .link || activation == .unknown else { return dropBeforeActivation() }
    beforeActivation = (now(), ProcessInfo.processInfo.systemUptime)
    // With no main window to hold (minimized, full screen), it stands in for the window AppKit would re-show.
    if activation == .link, !NSApp.isHidden {
      ActivationStandIn.show(holding: MiniWindowRegistry.mainWindowToHold(awayFrom: nil), forLink: true)
    }
    guard inputMonitor == nil else { return }
    // Pointer action: none — the person's first click or key in Dew: what they raised stays
    inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { event in
      MainActor.assumeIsolated { dropBeforeActivation() }
      return event
    }
  }

  private static func dropBeforeActivation() {
    beforeActivation = nil
    if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
    inputMonitor = nil
  }

  /// As the window server has it now: windows showing at the normal level.
  static func now() -> OrderBehindOtherApps {
    let own = ProcessInfo.processInfo.processIdentifier
    var inFront: Int?
    var pairs: [(own: Int, under: Int)] = []
    for (number, pid) in showing() {
      if pid == own {
        if let inFront { pairs.append((number, inFront)) }
      } else {
        inFront = number
      }
    }
    return OrderBehindOtherApps(pairs: pairs)
  }

  /// The order from before Dew became active, when that was less than `seconds` ago.
  static func beforeActivation(within seconds: TimeInterval) -> OrderBehindOtherApps? {
    guard let beforeActivation, ProcessInfo.processInfo.systemUptime - beforeActivation.at < seconds else {
      dropBeforeActivation()
      return nil
    }
    return beforeActivation.order
  }

  /// Each of Dew's windows back behind the other app's window that was in front of it, back to front, but `except`
  /// (the mini-window coming forward). One no longer showing, a child window or a sheet (it goes with its parent), or
  /// one whose other window is gone is left where it is.
  func restore(except: NSWindow) {
    guard !pairs.isEmpty else { return }
    let shown = Set(Self.showing().map(\.number))
    for pair in pairs.reversed() where pair.own != except.windowNumber && shown.contains(pair.under) && shown.contains(pair.own) {
      guard let window = NSApp.window(withWindowNumber: pair.own), window.isVisible, window.parent == nil, window.sheetParent == nil else { continue }
      window.order(.below, relativeTo: pair.under)
    }
  }

  /// Windows on screen at the normal level, front to back. Owner and number need no Screen Recording permission.
  private static func showing() -> [(number: Int, pid: pid_t)] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { info in
      guard (info[kCGWindowLayer as String] as? Int) == 0, let number = info[kCGWindowNumber as String] as? Int,
            let pid = info[kCGWindowOwnerPID as String] as? pid_t else { return nil }
      return (number, pid)
    }
  }
}
