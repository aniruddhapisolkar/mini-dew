import AppKit
import DewCore

// `FullKeyboardAccess`: the page row (`TabRow`: a keyboard stop while it's on) and
// UISidebarRowLookTests (its `override`) read it.

/// Whether keyboard navigation is on (System Settings › Keyboard › Keyboard navigation, `AppleKeyboardUIMode`: AppKit's
/// `isFullKeyboardAccessEnabled`, what makes buttons Tab stops), followed live: read again when the system says the
/// keyboard mode changed (and once more on the next turn, after AppKit's own observer of it), and when the app becomes
/// active. A page row's pill is then a keyboard stop, as it always was (`TabRow.acceptsFirstResponder`). Not the
/// separate Accessibility › Full Keyboard Access, which moves through accessibility elements: the row stays a button for
/// those.
@MainActor @Observable
final class FullKeyboardAccess {
  static let shared = FullKeyboardAccess()
  private(set) var isOn: Bool
  /// Tests: on or off whatever the system says; nil follows the system.
  @ObservationIgnored var override: Bool? { didSet { refresh() } }
  @ObservationIgnored private var observers: [NSObjectProtocol] = []

  private init() {
    isOn = NSApplication.shared.isFullKeyboardAccessEnabled
    let refresh: @Sendable (Notification) -> Void = { _ in MainActor.assumeIsolated { FullKeyboardAccess.shared.refresh() } }
    let modeChanged: @Sendable (Notification) -> Void = { _ in
      MainActor.assumeIsolated { FullKeyboardAccess.shared.refresh() }
      DispatchQueue.main.async { MainActor.assumeIsolated { FullKeyboardAccess.shared.refresh() } }
    }
    observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.KeyboardUIModeDidChange"), object: nil,
                                                                         queue: .main, using: modeChanged))
    observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main,
                                                            using: refresh))
  }

  func refresh() {
    let now = override ?? NSApplication.shared.isFullKeyboardAccessEnabled
    if now != isOn { isOn = now }
  }
}
