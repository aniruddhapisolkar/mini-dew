import AppKit
import DewCore

extension AppExtras {
  static var onboarding: (any OnboardingExtras)? { object as? any OnboardingExtras }
}

/// Setup's private parts: the agents page (Dew Agent's switch and the agents on this Mac, connected through the dew
/// command) and Set Up with Dew, which Dew Agent runs once setup ends. Without them (nil) setup has no agents page and
/// never offers Set Up with Dew.
@MainActor
protocol OnboardingExtras: AnyObject {
  /// The agents page for `system`'s setup.
  func agentsStep(_ system: OnboardingSystem) -> any SetupAgentsStep
  /// Starts Set Up with Dew in `app` (in the background while the tour shows), or nil when Dew Agent isn't there.
  func setUpWithDew(_ app: AppState) -> ((_ app: AppState, _ inBackground: Bool) -> Void)?
  /// Setup's end with no tour and Set Up with Dew to come: Dew Agent's panel in `app`, open from the growth's first frame,
  /// at the width it has once grown (`RightPanelState.openAtOnce`).
  func openSetUpPanel(_ app: AppState)
}

/// Setup's AI pages: AI, Dew Agent's plans and the agents page (`OnboardingExtras.agentsStep`).
@MainActor
protocol SetupAgentsStep: AnyObject {
  /// Pages it has nothing for now (the plans unless Dew Agent is on and picked): read each time the path is.
  var leavesOut: Set<OnboardingPage> { get }
  /// Looks for the agents on this Mac, as the page shows. Safe to call again: it looks once.
  func load() async
  /// `page`'s choices take effect as setup leaves it: false keeps it there (what failed shows on it).
  func apply(_ page: OnboardingPage) async -> Bool
  /// The chevron left the agents page: a connect still under way stops.
  func wentBack()
  /// The column of the page setup is on.
  func column(app: AppState, system: OnboardingSystem) -> NSView
  /// What the right side shows on `page` in place of the app, or nil for the app.
  func picture(on page: OnboardingPage) -> SetupPicture?
  /// Rows Passwords shows under its AutoFill row while `manager` fills passwords in, or nil for none.
  func passwordsRows(manager: String) -> SetupRows?
  /// What the walkthrough's last card offers once setup ends, or nil for nothing.
  func finaleOffer() -> TourOffer?
}

/// A picture setup's right side shows in place of the app. Two are the same picture when their keys are.
struct SetupPicture: Equatable {
  let key: String
  let make: @MainActor (AppState) -> NSView

  static func == (lhs: SetupPicture, rhs: SetupPicture) -> Bool { lhs.key == rhs.key }
}

/// Rows a setup page adds to its column. They're made again when the key changes.
struct SetupRows {
  let key: String
  let make: @MainActor () -> [NSView]
}

/// What the walkthrough's last card offers besides Start browsing (`SetupAgentsStep.finaleOffer`).
struct TourOffer {
  /// The card's sentence about it.
  let text: String
  /// Its button's title.
  let button: String
  /// It can open in `app` now.
  let canOpen: @MainActor (AppState) -> Bool
  /// Opens it in `app`.
  let open: @MainActor (AppState) -> Void
  /// The card showed it, once a setup.
  let shown: @MainActor () -> Void
}
