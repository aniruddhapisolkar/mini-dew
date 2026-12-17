import AppKit
import DewCore

/// `dew ui`'s pointer, as Dew's own hover sees it with Dew in the background (`AgentPointerState` has the rules).
///
/// `dew ui click` / `pick` move the pointer to their point with a sent move, then wait for the hover to draw: a sidebar
/// row's … shows only while its row is hovered. The sidebar samples the pointer (`TabListController.reconcileHover`),
/// and with Dew in the background the real one is in the person's app: the row never hovered, the … never showed, and
/// the click landed on the row. Here the agent's point is that pointer for the sidebar's hover until Dew becomes
/// active or the person's pointer comes over one of Dew's windows (a window of another app over it doesn't count). The
/// person's pointer is never moved, and everything else (`NSEvent.mouseLocation`, the takeover watch) still reads the
/// real one.
@MainActor
enum AgentHoverPointer {
  /// Posted when the agent's point starts or stops counting, or moves (the sidebar samples its hover again).
  static let didChange = Notification.Name("DewAgentHoverPointerDidChange")

  private static var state = AgentPointerState()
  private static var timer: Timer?
  private static var activeObserver: NSObjectProtocol?

  /// A `dew ui` command moved the pointer to `point` (window coordinates of `window`).
  static func moved(to point: NSPoint, in window: NSWindow) {
    state.moved(to: window.convertPoint(toScreen: point), real: NSEvent.mouseLocation, appActive: NSApp.isActive)
    if state.counts { watch() } else { stopWatching() }
    NotificationCenter.default.post(name: didChange, object: nil)
  }

  /// Whether the agent's point is the pointer now (as last checked).
  static var counts: Bool { state.counts }

  /// The agent's point in `window`'s coordinates while it counts; nil: the real pointer is the pointer.
  static func location(in window: NSWindow) -> NSPoint? {
    check()
    return state.point.map { window.convertPoint(fromScreen: $0) }
  }

  /// The pointer Dew's own hover follows in `window`: the agent's while it counts, else the real one.
  static func pointer(in window: NSWindow) -> NSPoint { location(in: window) ?? window.mouseLocationOutsideOfEventStream }

  /// Whether `window` is the frontmost of Dew's own windows at `point` (its coordinates): the cover check for the agent's
  /// point, which is in Dew's window wherever the person's app is (`dew ui` screenshots and clicks it there too).
  static func isFrontmostOfOwnWindows(_ window: NSWindow, at point: NSPoint) -> Bool {
    let screen = window.convertPoint(toScreen: point)
    for number in NSWindow.windowNumbers(options: []) ?? [] {
      guard let w = NSApp.window(withWindowNumber: number.intValue), w.isVisible, !w.ignoresMouseEvents,
            w.frame.contains(screen) else { continue }
      return w === window
    }
    return false
  }

  private static func check() {
    guard state.counts else { return }
    let real = NSEvent.mouseLocation
    let number = NSWindow.windowNumber(at: real, belowWindowWithWindowNumber: 0)
    if state.check(real: real, realOverDew: NSApp.window(withWindowNumber: number) != nil, appActive: NSApp.isActive) { ended() }
  }

  private static func ended() {
    stopWatching()
    NotificationCenter.default.post(name: didChange, object: nil)
  }

  /// While it counts: the person's pointer is looked at 4× a second (moves over another app reach no code of Dew's), and
  /// at once when Dew becomes active. Hover reads check it too (`location(in:)`).
  private static func watch() {
    if timer == nil {
      let timer = Timer(timeInterval: 0.25, repeats: true) { _ in MainActor.assumeIsolated { check() } }
      RunLoop.main.add(timer, forMode: .common)
      self.timer = timer
    }
    if activeObserver == nil {
      activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                              queue: .main) { _ in
        MainActor.assumeIsolated { check() }
      }
    }
  }

  private static func stopWatching() {
    timer?.invalidate()
    timer = nil
    if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    activeObserver = nil
  }
}
