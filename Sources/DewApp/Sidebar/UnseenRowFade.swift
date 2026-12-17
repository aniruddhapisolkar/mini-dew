import AppKit
import DewCore

/// A page row's icon grays over half a second when its page is freed (and colors again when it loads).
/// Pages are mostly freed while no one looks (the 60 s suspension pass and the memory budget's relief run while Dew is
/// hidden, minimized or covered); then the row takes its new look at once (`TabRow.layoutFaviconLook`). With a Dew
/// window on screen, or Dew in front, the fade plays. `DEW_UNSEEN_ROW_FADE_OLD=1` (or `true`, `yes`): the
/// fade always plays. The title takes its loaded look at once already, so only the icon's fade is gated.
@MainActor
enum UnseenRowFade {
  static let old = ["1", "true", "yes"].contains(ProcessInfo.processInfo.environment["DEW_UNSEEN_ROW_FADE_OLD"]?.lowercased() ?? "")
  /// Whether a row's fade plays now: left out only when Dew isn't the active app and no part of its windows is on screen
  /// (`NSApplication.occlusionState`). Active counts as seen (the occlusion answer comes a little after a ⌘-Tab). E2E
  /// background mode plays it too, so its numbers stay those of a Dew on screen.
  static var plays: Bool {
    old || TestLaunch.isBackground || NSApplication.shared.isActive || NSApplication.shared.occlusionState.contains(.visible)
  }

  /// Tests (`UIUnseenRowFadeTests.swift`): a page row's icon taking a new look (grayed or colored), and the fade
  /// Core Animation got for it: the length of the opacity motion added to the icon's layer, nil when it took the look at
  /// once. A row's first look (a fresh row) isn't one.
  struct IconLook {
    let page: UUID
    let gray: Bool
    let fadeSeconds: Double?
  }

  /// Recorded only while a test asks (non-nil); nothing is kept or read otherwise.
  static var iconLooksForTesting: [IconLook]?
}
