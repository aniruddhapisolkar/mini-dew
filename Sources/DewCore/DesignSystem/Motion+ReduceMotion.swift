import AppKit

/// The system's Reduce Motion, read once and then kept by its change notification (the policy asks on every animated
/// change, so it's not read from `NSWorkspace` each time).
enum SystemReduceMotion {
  private static let lock = NSLock()
  private nonisolated(unsafe) static var cached: Bool?

  static var value: Bool {
    lock.lock()
    if let cached { lock.unlock(); return cached }
    lock.unlock()
    let now = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    lock.lock()
    let first = cached == nil
    cached = now
    lock.unlock()
    if first { observe() }
    return now
  }

  private static func observe() {
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                      object: nil, queue: nil) { _ in
      let now = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
      lock.lock()
      cached = now
      lock.unlock()
    }
  }
}
