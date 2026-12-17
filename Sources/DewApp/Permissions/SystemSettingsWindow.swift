import AppKit

/// Where System Settings' window is, for the permission guide to sit on it (`PermissionGuide`).
///
/// Read from the window server's list (`CGWindowListCopyWindowInfo`): an app's window bounds, owner and layer need no
/// permission (only window titles need Screen Recording since macOS 10.15), so this works before any grant. Only windows
/// on the Space being shown are listed: System Settings minimized, closed, or on another Space reads as nil, and the
/// guide then stands on its own.
enum SystemSettingsWindow {
  static let bundleID = "com.apple.systempreferences"

  /// The running System Settings, if any.
  static var app: NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
  }

  /// System Settings' main window on screen, in AppKit screen coordinates (bottom-left origin), or nil. Its largest
  /// normal-level window: a sheet (an authentication prompt) or a popover is smaller.
  static func frame() -> NSRect? { mainWindow()?.frame }

  /// That window's id in the window server (tests capture it with the guide).
  static func windowID() -> CGWindowID? { mainWindow()?.id }

  /// An alert or sheet over System Settings' window — macOS's "… will not have full disk access until it is quit" as the
  /// switch goes on: `alertIsUp(in:)` on the window server's list.
  static func alertIsUp() -> Bool {
    guard let pid = app?.processIdentifier, let list = windowList() else { return false }
    return alertIsUp(in: list, settingsPID: pid, ownPID: ProcessInfo.processInfo.processIdentifier) {
      NSRunningApplication(processIdentifier: $0)?.activationPolicy
    }
  }

  /// The layer of another process's alert (modal panels'): above windows, below the Dock and the menu bar.
  static let alertLayer = Int(CGWindowLevelForKey(.modalPanelWindow))

  /// Whether `list` (the window server's) has a window smaller than System Settings' main one and on it: one of System
  /// Settings' own, up to modal panels' layer (on macOS 26.7 the "until it is quit" alert, and the password prompt before
  /// it, are its own at layer 0, about 260 pt wide: seen 2026-11-03), or a modal panel (`alertLayer`) of a helper without
  /// a Dock icon (the pane's extension, a macOS agent). Not the window of a utility without a Dock icon that happens to be
  /// on it (layer 0 or floating: System Information, a menu bar app's widget), not another app's, not Dew's.
  static func alertIsUp(in list: [[String: Any]], settingsPID: pid_t, ownPID: pid_t,
                        policy: (pid_t) -> NSApplication.ActivationPolicy?) -> Bool {
    guard let main = mainWindow(pid: settingsPID, in: list) else { return false }
    for info in list {
      guard let owner = info[kCGWindowOwnerPID as String] as? pid_t, owner != ownPID,
            let number = info[kCGWindowNumber as String] as? CGWindowID, number != main.id,
            let layer = info[kCGWindowLayer as String] as? Int,
            let bounds = info[kCGWindowBounds as String] as? NSDictionary,
            let rect = CGRect(dictionaryRepresentation: bounds),
            rect.width >= 150, rect.height >= 80, rect.width < main.rect.width || rect.height < main.rect.height,
            rect.intersects(main.rect) else { continue }
      if (info[kCGWindowAlpha as String] as? Double).map({ $0 < 0.01 }) == true { continue }
      if owner == settingsPID {
        if (0...alertLayer).contains(layer) { return true }
      } else if layer == alertLayer, let policy = policy(owner), policy != .regular {
        return true
      }
    }
    return false
  }

  private static func windowList() -> [[String: Any]]? {
    CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
  }

  private static func mainWindow() -> (id: CGWindowID, frame: NSRect)? {
    guard let pid = app?.processIdentifier, let list = windowList(), let main = mainWindow(pid: pid, in: list) else { return nil }
    return (main.id, appKitRect(main.rect))
  }

  /// In the window server's coordinates.
  private static func mainWindow(pid: pid_t, in list: [[String: Any]]) -> (id: CGWindowID, rect: CGRect)? {
    var best: (id: CGWindowID, rect: CGRect)?
    for info in list {
      guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
            (info[kCGWindowLayer as String] as? Int) == 0,
            let number = info[kCGWindowNumber as String] as? CGWindowID,
            let bounds = info[kCGWindowBounds as String] as? NSDictionary,
            let rect = CGRect(dictionaryRepresentation: bounds),
            rect.width > 300, rect.height > 200 else { continue }
      if (info[kCGWindowAlpha as String] as? Double).map({ $0 < 0.01 }) == true { continue }
      if best.map({ rect.width * rect.height > $0.rect.width * $0.rect.height }) ?? true { best = (number, rect) }
    }
    return best
  }

  /// The window server's top-left-origin rect (y down from the top of the primary screen) as AppKit's (y up from its
  /// bottom).
  static func appKitRect(_ rect: CGRect) -> NSRect {
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    return NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
  }
}
