import AppKit
import DewCore

// The fan's timing; WorkspaceOverviewSheet's `CardView` moves the cards (each card's place and depth while it slides).

/// The Workspaces sheet's opening fan: the sheet opens at once with the current workspace, and the other cards slide
/// out from underneath it like a hand of cards instead of just appearing. The sheet's first frame shows this window's
/// card, the other cards in view right under it; once that frame is on screen they slide out to their places
/// (`WorkspaceOverview.fan`, `WorkspaceOverviewState.startFan`): both ways from a card in the middle, one way from the
/// strip's first or last.
///
/// The cards that slide are the real ones (their names and page counts), not stand-ins: they're built in the first
/// frame anyway, they fade at the strip's edges as any card does, and nothing is swapped at the end. Flat shapes
/// sliding on the render server, with the real cards shown in their place when they stopped, didn't work: the slide
/// was timed from the first frame's layout and reached the screen mostly over, so the cards seemed to appear.
///
/// **The pages' glide**, like Tidy's: when a card first draws its pages (after the fan, or as the strip brings it
/// near), they come in one at a time from the top down, each row a little after the one above it
/// (`WorkspaceOverviewCardView`). This window's card has its pages in the first frame. Both play at the app's length
/// (`Motion`).
///
/// The cards move on Core Animation (`CardView.applyFan`). An earlier attempt that gave each card its own view for it
/// made every card update on every frame of a sideways scroll (wso-speed: 93 % of the frames late against
/// none with Core Animation).
///
/// Off with Reduce Motion, with animations off, and with `defaults write <bundle id> WorkspaceOverviewFan -bool NO`.
enum WorkspaceOverviewFan {
  /// The defaults key that turns it off (on when absent).
  static let defaultsKey = "WorkspaceOverviewFan"

  /// The last opening's slides as scheduled, at the app's length: each card's length and delay (s; the motion-length
  /// test checks them).
  @MainActor static var lastScheduled: [(duration: CFTimeInterval, delay: CFTimeInterval)] = []

  /// The pages' glide, as designed (`Motion` scales them): each row over 0.22 s, the next 30 ms after it, from 6 pt up.
  static let glideRowDuration: Double = 0.22
  static let glideRowDelay: Double = 0.03
  static let glideRise: CGFloat = 6

  /// Whether the sheet opens with the fan now.
  @MainActor static var isOn: Bool {
    (UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true)
      && AnimationPolicy.app.enabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  }
}
