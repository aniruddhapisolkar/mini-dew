import DewCore
import Foundation

// The cards' design switches, for comparing looks in a debug build: the chosen looks are the defaults, and the
// alternatives not yet turned down stay reachable from the launch arguments of a debug build (a dev copy:
// `scripts/dev-app.sh … -- -hintTitle rounded`). A published build has none of them: there every switch is its
// default, whatever it is launched with. Once picked, the picks are baked in and this file goes. One
// switch changes one aspect only: how the card is tied to its control, or how it comes in.
//
//   -hintTitle display|rounded         the title's face: the setup's (display, the default) / the toasts' rounded bold
//   -hintConnector pointer|line|ring   the tooltip's soft tip on the card / a line to a ring round the control
// /                                      the ring alone. With none: the hint card has the tip, the tour has line and
//                                      ring.
//   -hintEntrance settle|rise|fade     a pop, softened (a little larger, settling) / up from just
//                                      below / a fade
//   -hintTargetCue tint|none           the hint card's control lit with the rows' 25 % tint / as it is
//   -hintRoute corners|curve           the tour's line with two rounded corners (kept: no clear winner) / as
// one                                      smooth curve
//   -hintLive                          a snapshot run on the shown desktop: the cards' real glass, no stand-in under it
//   -hintSidebar row                   UI scenarios: the workspace row and the Locked section, not the workspace column
//   -hintSidebarSteps one|all          the tour's sidebar step: a card for each part in turn, its drop area ringed (the
//                                      default) / one card, each part's own words in its drop area
//   -hintLine marker|thin              the line to the control: the agents' marker, a 4 pt felt tip with an open head
//                                      / a thin line
// Clean-up switches, to make the cards less cluttered, one aspect each:
//   -hintStepColour steps|accent       a color per step / the accent on every step
//   -hintQuiet now|light|small         the quiet action ("Skip tour", "Later") 13 pt medium at 62 % / 13 pt regular at
//                                      60 % / 12 pt medium at 55 %
//   -hintTourTitle <pt>   -hintPadding <pt>   -hintWidth <pt>
//   -hintRingWidth <pt>   -hintLineOpacity <0…1>   -hintRingFill on|off

/// The cards' checks: the UI scenarios (a card put up with no Tips behind it) and the hooks they and the Tips E2E read
/// (more room round a card, what the panel handed on, what VoiceOver was told, the last card shown). The hooks: an
/// automated run of a build with the test harness (`DEW_E2E`: Debug and ReleaseE2E, whose Tips E2E presses a card's
/// buttons once `HintPresenter.lastShown` is in). A `--ui-scenario` run's: a debug build's only (`hintrealclick`
/// posts real clicks). In a published build none of it does anything, whatever the app is launched with:
/// `--ui-scenario=hintcard` there puts no card up.
@MainActor
enum HintChecks {
  static var enabled: Bool {
    #if DEBUG || DEW_E2E
    AppDelegate.isAutomatedRun
    #else
    false
    #endif
  }

  /// The UI scenarios (`HintScenarios`, a `--ui-scenario` run).
  static var scenarios: Bool {
    #if DEBUG
    AppDelegate.isAutomatedRun
    #else
    false
    #endif
  }

  /// Checks only: whether the shown card's buttons are lit under the pointer ("main": "Got it!", "Show me", "Done";
  /// "quiet": "Later", "Skip tour"), as they last said.
  static var buttonHover: [String: Bool] = [:]

  /// Checks only: the last things the tour's card and its presenters did, with when (uptime), for a wait that gives up
  /// to say how it got there.
  private(set) static var trail: [String] = []
  static func note(_ what: @autoclosure () -> String) {
    guard enabled else { return }
    trail.append(String(format: "%.3f ", ProcessInfo.processInfo.systemUptime) + what())
    if trail.count > 40 { trail.removeFirst(trail.count - 40) }
  }
}

enum HintLook {
  enum TitleFace: String { case display, rounded }
  enum Connector: String { case pointer, line, ring }
  enum Entrance: String, CaseIterable { case settle, rise, fade }
  enum TargetCue: String { case none, tint }
  enum Route: String { case corners, curve }
  enum StepColor: String { case steps, accent }
  enum Quiet: String { case now, light, small }

  static let titleFace: TitleFace = argument("-hintTitle").flatMap(TitleFace.init) ?? .display
  /// Nil: the baseline for each card (the hint card's tip, the tour's line and ring).
  static let connector: Connector? = argument("-hintConnector").flatMap(Connector.init)
  /// Settable: the `hintentrance` scenario records each entrance in one run.
  @MainActor static var entrance: Entrance = argument("-hintEntrance").flatMap(Entrance.init) ?? .settle
  static let targetCue: TargetCue = argument("-hintTargetCue").flatMap(TargetCue.init) ?? .tint
  static let live = argument("-hintLive", flag: true) != nil
  static let route: Route = argument("-hintRoute").flatMap(Route.init) ?? .corners
  static let stepColor: StepColor = argument("-hintStepColour").flatMap(StepColor.init) ?? .accent
  static let quiet: Quiet = argument("-hintQuiet").flatMap(Quiet.init) ?? .light
  static let tourTitle: CGFloat = number("-hintTourTitle") ?? 22
  static let padding: CGFloat = number("-hintPadding") ?? 20
  static let width: CGFloat = number("-hintWidth") ?? 340
  static let ringWidth: CGFloat = number("-hintRingWidth") ?? 1
  static let lineOpacity: CGFloat = number("-hintLineOpacity") ?? 1
  static let ringFill = argument("-hintRingFill") == "on"
  /// UI scenarios: which catalog hint `hintcard` shows (`-hintScenarioHint just-ask`; a compact one shows as its
  /// toast), so every hint can be looked at as it is drawn.
  static let scenarioHint: HintID? = argument("-hintScenarioHint").map { HintID(rawValue: $0) }
  /// UI scenarios: the sidebar with the workspace row and the Locked section (`-hintSidebar row`; Experimental's
  /// switch off), so every card can be looked at beside both sidebars.
  static let rowSidebar = argument("-hintSidebar") == "row"
  /// The tour's sidebar step shows its parts one at a time, each ringed, with "Next".
  /// `-hintSidebarSteps all`: one card, each part's own words in its drop area, to look at again.
  static let sidebarOneAtATime = argument("-hintSidebarSteps") != "all"
  enum Line: String { case marker, thin }
  /// The line from a tour card to its control.
  static let line: Line = argument("-hintLine").flatMap(Line.init) ?? .marker
  /// UI scenarios: the Classic shortcuts (`-hintKeys classic`), so every card can be looked at with the keys of
  /// someone who picked them (the cards' keys are the person's own: `ShortcutStore.keycaps`).
  static let classicKeys = argument("-hintKeys") == "classic"

  private static func number(_ name: String) -> CGFloat? { argument(name).flatMap(Double.init).map { CGFloat($0) } }

  /// How a hint card (`tour` false) or a tour card is tied to its control.
  static func connector(tour: Bool) -> Connector { connector ?? (tour ? .line : .pointer) }

  /// `-name value` or `-name=value` among the launch arguments (`flag`: `-name` alone). Debug builds only: a published
  /// build never reads them.
  private static func argument(_ name: String, flag: Bool = false) -> String? {
    #if DEBUG
    let arguments = ProcessInfo.processInfo.arguments
    if flag { return arguments.contains(name) ? name : nil }
    if let index = arguments.firstIndex(of: name), index + 1 < arguments.count { return arguments[index + 1] }
    return arguments.first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) }
    #else
    return nil
    #endif
  }
}
