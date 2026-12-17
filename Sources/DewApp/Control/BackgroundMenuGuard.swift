import AppKit
import DewCore

/// Closes a native menu that opens while `dew ui click` or `dew ui key` acts on Dew in the background
/// (`DewBackgroundMenus`): one the click's view couldn't tell in advance (a button whose action pops a menu, a page's
/// `<select>`). It's closed 50 ms after it begins tracking, which gives the keyboard back to the app in front; the menu
/// bar's own, and one the person opened (their right-click on Dew's window), are left alone.
@MainActor final class BackgroundMenuGuard {
  static let shared = BackgroundMenuGuard()

  /// How long the guard stays on after the input (a menu can open a hop after the click's action).
  static let watchAfter: Duration = .milliseconds(400)
  /// From inside its tracking loop, once it's up, as the page list guard does. Closed as it begins (tried on a test
  /// Mac, 2026-11-05), its window went but the keyboard never came back to the app in front, and a later menu's
  /// tracking never returned (the app hung).
  static let closeAfter: TimeInterval = 0.05

  private var holds = 0
  private var closed = 0
  private var observer: (any NSObjectProtocol)?
  /// The person's own presses and releases while the guard is on, not `dew ui`'s (`WindowInput.isSending`, or posted
  /// as Dew's own: `WindowInput.isOwn`).
  private var personMonitor: Any?
  private var personInputAt: TimeInterval?

  /// Runs `body` with the guard on; returns how many menus it closed meanwhile.
  func watching(_ body: () async throws -> Void) async throws -> Int {
    hold()
    defer {
      Task { @MainActor in
        try? await Task.sleep(for: Self.watchAfter)
        self.release()
      }
    }
    let before = closed
    try await body()
    return closed - before
  }

  private func hold() {
    holds += 1
    guard observer == nil else { return }
    // Pointer action: none — a click closes a list an agent opened
    personMonitor = NSEvent.addLocalMonitorForEvents(matching: DewNativeLists.personEvents) { [weak self] event in
      MainActor.assumeIsolated {
        if event.windowNumber != 0, !WindowInput.isSending, !WindowInput.isOwn(event) { self?.personInputAt = event.timestamp }
      }
      return event
    }
    observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] note in
      nonisolated(unsafe) let menu = note.object as? NSMenu
      MainActor.assumeIsolated {
        guard let self, let menu else { return }
        self.close(menu)
      }
    }
  }

  private func release() {
    holds -= 1
    guard holds == 0, let observer else { return }
    NotificationCenter.default.removeObserver(observer)
    self.observer = nil
    if let personMonitor { NSEvent.removeMonitor(personMonitor) }
    personMonitor = nil
    personInputAt = nil
  }

  private func close(_ menu: NSMenu) {
    // With Dew in front the person's keyboard is already Dew's.
    guard !NSApp.isActive, !DewBackgroundMenus.isInMenuBar(menu, mainMenu: NSApp.mainMenu),
          DewBackgroundMenus.closes(personInputAt: personInputAt, now: ProcessInfo.processInfo.systemUptime) else { return }
    // Only ever on the main run loop, as this is.
    nonisolated(unsafe) let menu = menu
    let timer = Timer(timeInterval: Self.closeAfter, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        // Brought forward meanwhile: the person's now.
        guard !NSApp.isActive else { return }
        self?.closed += 1
        menu.cancelTracking()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
  }
}
