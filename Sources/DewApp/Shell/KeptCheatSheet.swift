import AppKit
import DewCore
import Observation

// The kept cheat sheet: the open runner and `keptCheatSheet` that AppState holds, for the `right-panel-open` E2E,
// with the sheet itself a `CheatSheet`.

/// How the right panel opens (`DEW_RIGHT_PANEL_OPEN_OLD=1`: as before, for comparison).
/// - New: the open's width step runs right after the commit carrying its first step (`ScheduledWork.afterCommit`, set
///   by the shared `AppState.init`), not 10 ms later on a timer that fired behind whatever the main thread was doing;
///   the shortcuts cheat sheet is kept built after its first showing (`KeptCheatSheet`), so opening it again doesn't
///   build its rows again.
/// - Old: the 10 ms timer, and a new cheat sheet on every showing.
/// The motion is the same either way: the same width change (0 to the saved width) on the same animation.
@MainActor
enum RightPanelOpen {
  /// Read at every open and every showing of the cheat sheet; a test may flip it between presses.
  static var old = ProcessInfo.processInfo.environment["DEW_RIGHT_PANEL_OPEN_OLD"] == "1"
}

/// The cheat sheet's own choices: the search and the Side Page switch. A model rather than the view's own state, so a
/// kept cheat sheet (`KeptCheatSheet`) can be put back to how a new one starts.
@MainActor
@Observable
final class CheatSheetModel {
  var includeSplitScreen = false
  var searchText = ""
  /// Counts resets: a kept sheet's list goes back to its top on each.
  private(set) var resets = 0
  /// Counts showings: a kept sheet's rows are worked out again at each (`SideViews.prepare`).
  private(set) var showings = 0
  /// The keycaps of each command the sheet last drew (by command id), for tests.
  @ObservationIgnored var drawnKeycaps: [String: [String]] = [:]

  /// Back to how a new cheat sheet starts: no search, Side Page off, the list at its top. Only what differs is written,
  /// so the rows are drawn again only if the search or the switch had changed them (as a new sheet would).
  func reset() {
    if includeSplitScreen { includeSplitScreen = false }
    if !searchText.isEmpty { searchText = "" }
    resets += 1
  }

  /// The sheet shows again (put into the side panel).
  func shown() {
    showings += 1
  }
}

/// The shortcuts cheat sheet, kept built after its first showing: its own view, kept by the window
/// (`AppState.keptCheatSheet`) while the panel is closed or shows something else, and put back into the side panel
/// (`SideViews`) when the cheat sheet shows again. Its rows stay built, so the open doesn't build them again.
/// - Put back to how a new sheet starts each time it leaves the panel (`SideViews.release`): no search, Side Page off,
///   at the top (`CheatSheetModel.reset()`), and its search field doesn't keep the keyboard (a view out of the window
///   can't).
/// - Shows the current shortcuts and settings: it reads them as before, and redraws on a change, kept or not; its rows
///   are worked out again at each showing, as a new sheet's were (`CheatSheetModel.showings`).
/// - Drawn with the window's palette (`AppState.palette`, one per window, so it never changes under a kept sheet); the
///   appearance is the view's own (`viewDidChangeEffectiveAppearance`).
@MainActor
final class KeptCheatSheet {
  let commands: CommandSystem
  let model: CheatSheetModel
  let host: CheatSheet

  init(commands: CommandSystem, palette: Palette) {
    self.commands = commands
    let model = CheatSheetModel()
    self.model = model
    host = CheatSheet(env: commands.env, palette: palette, kept: model)
  }

  /// This window's kept sheet for `commands` (a new one the first time, or for another command system).
  static func kept(in app: AppState, commands: CommandSystem) -> KeptCheatSheet {
    if let kept = app.keptCheatSheet, kept.commands === commands { return kept }
    let kept = KeptCheatSheet(commands: commands, palette: app.palette)
    app.keptCheatSheet = kept
    return kept
  }
}

/// The switches for a closed side view (the side card is `SideViews` in `RootView`).
@MainActor
enum SidePaneCard {
  /// `DEW_PANEL_VIEWS_REATTACH=1`: a closed cheat sheet leaves the window, as before (its kept sheet taken out of the
  /// window after the close's fade, put back at the next opening).
  static let reattaches = ProcessInfo.processInfo.environment["DEW_PANEL_VIEWS_REATTACH"] == "1"

  /// The side view stays in the window while closed: the kept cheat sheet (`KeptCheatSheet`; not with
  /// `DEW_RIGHT_PANEL_OPEN_OLD=1`, which makes a new one each time). Not the other side views: they stay in it,
  /// hidden, without this switch.
  static func keepsClosed(_ app: AppState) -> Bool {
    !reattaches && !RightPanelOpen.old && app.rightPanel.sideViewType == .cheatSheet && app.commandSystem != nil
  }
}

/// The side panel's cheat sheet: holds the window's kept sheet while the panel shows it, and keeps it while the panel
/// is closed, so closing and opening the panel takes none of its views out of the window and puts none back
/// (with an assistive app running, each view joining the window costs accessibility work, and the engine's window hooks
/// for any it holds).
/// - Closed (`park(true)`, right after the close's first commit: `SideViews.parkAfterCommit`, whose panel went at once,
///   opacity 0): its field lets go of the keyboard, the sheet is out of VoiceOver's reach, and the slot takes no
///   clicks; after `hideDelay` its sheet is hidden (no drawing, cursor rects or layout) and put back to how a new one
///   starts.
/// - Opened again (`park(false)`): the same sheet shows, put back as a new one starts if the close was too short to do
///   it, its rows worked out again for the showing.
/// - Let go (`release`): another side view or a side page takes the panel, or `DEW_PANEL_VIEWS_REATTACH=1`: the sheet
///   goes back to the window's keeping, put back as a new one starts.
@MainActor
final class KeptCheatSheetSlotView: NSView {
  private(set) var sheet: KeptCheatSheet?
  private(set) var parked = false
  /// Out of VoiceOver's reach (from the close's first commit until the next opening).
  private var axHidden = false
  private var startsOver = false
  private var parkGeneration = 0
  /// How long a closed sheet waits, not drawn (its panel at opacity 0), before it's hidden and put back to how a new
  /// one starts: past the close's frames, so that work never lands on them.
  static let hideDelay: Duration = .milliseconds(600)

  init(sheet: KeptCheatSheet) {
    self.sheet = sheet
    super.init(frame: .zero)
    // Placed by hand (`setFrameSize`), not resized with the slot while hidden.
    autoresizesSubviews = false
    sheet.host.frame = bounds
    addSubview(sheet.host)
    sheet.host.shown()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Kept closed, it takes no clicks or scrolls over the page under its place.
  override func hitTest(_ point: NSPoint) -> NSView? { parked ? nil : super.hitTest(point) }
  override func accessibilityChildren() -> [Any]? { axHidden ? [] : super.accessibilityChildren() }
  override func accessibilityHitTest(_ point: NSPoint) -> Any? { axHidden ? nil : super.accessibilityHitTest(point) }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    // Hidden while kept closed: not laid out at every step of a window resize (placed again as it opens).
    guard let host = sheet?.host, !host.isHidden else { return }
    host.frame = bounds
  }

  /// The panel closed (`true`, the sheet kept here) or opened again (`false`).
  func park(_ now: Bool) {
    guard now != parked, let sheet else { return }
    parked = now
    parkGeneration &+= 1
    if now {
      // A hidden field keeps no keyboard (its field editor is inside the sheet while it edits).
      if let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: sheet.host) {
        window.makeFirstResponder(nil)
      }
      axHidden = true
      sheet.host.setAccessibilityHidden(true)
      startsOver = true
      let generation = parkGeneration
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: Self.hideDelay)
        guard let self, self.parkGeneration == generation, self.parked, let sheet = self.sheet else { return }
        sheet.host.isHidden = true
        // As a new sheet starts, unseen.
        self.startsOver = false
        sheet.model.reset()
      }
    } else {
      sheet.host.frame = bounds
      sheet.host.isHidden = false
      axHidden = false
      sheet.host.setAccessibilityHidden(false)
      if startsOver {
        startsOver = false
        sheet.model.reset()
      }
      sheet.host.shown()
    }
  }

  /// The sheet goes back to the window's keeping, put back to how a new one starts.
  func release() {
    guard let sheet else { return }
    self.sheet = nil
    parked = false
    axHidden = false
    startsOver = false
    parkGeneration &+= 1
    guard sheet.host.superview === self else { return }
    sheet.host.removeFromSuperview()
    sheet.host.isHidden = false
    sheet.host.setAccessibilityHidden(false)
    sheet.model.reset()
  }
}
