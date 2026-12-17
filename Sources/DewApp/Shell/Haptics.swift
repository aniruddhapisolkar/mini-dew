import AppKit
import DewCore

/// A trackpad haptic, except in background test mode (it would buzz the trackpad of the person using the Mac).
@MainActor
enum Haptics {
  static func perform(_ pattern: NSHapticFeedbackManager.FeedbackPattern) {
    guard !TestLaunch.isBackground else { return }
    NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
  }
}
