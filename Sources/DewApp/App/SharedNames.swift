import AppKit
import DewCore

// Names that shared code and the E2E suites call, for the app's own surfaces (each is built; none is a stub: `Stub` is
// how the app says 'not built').


/// Settings' scrolling page height, for the scenario runner's scrolls.
enum SettingsMetrics {
  static let pageHeight: CGFloat = 470
  /// The sheet's corners (`SettingsMetrics.sheetRadius`).
  static let sheetRadius: CGFloat = 18
}




/// An agent's question on the page (Content/Feedback/AgentAskCard.swift): its VoiceOver announcement is the same.
@MainActor
enum AgentAskCard {
  /// Said by VoiceOver at once, over what it was reading: the person is needed. Quote marks aren't read out.
  static func announce(_ text: String) {
    let spoken = text.replacingOccurrences(of: "“", with: "").replacingOccurrences(of: "”", with: "")
    NSAccessibility.post(element: NSApp.mainWindow ?? NSApp as Any, notification: .announcementRequested,
                         userInfo: [.announcement: spoken, .priority: NSAccessibilityPriorityLevel.high.rawValue])
  }

  /// The keyboard is in a page (its view sits in a `BrowserContainerView`) or in a text field or view: the person's keys
  /// are theirs.
  static func personIsTyping(in window: NSWindow) -> Bool {
    guard let responder = window.firstResponder else { return false }
    if responder is NSText { return true }
    var view = responder as? NSView
    while let current = view {
      if current is BrowserContainerView { return true }
      view = current.superview
    }
    return false
  }
}



/// The command modal layer's rule (Modals/CommandModalLayer.swift; the app's layer is `ModalLayer`): whether it shows
/// a modal.
@MainActor
enum CommandModalLayer {
  /// Popups are the shell's; a modal presented from a mini-window shows there, the others in the main window; ⌥⌘N's bar
  /// only in its own panel.
  static func showsContent(_ modals: ModalCenter, miniWindowTabID: UUID? = nil) -> Bool {
    guard let modal = modals.modal, !modal.isPopup, !modal.isQuickSearch else { return false }
    // The New Page's own search is drawn in its page card (`NewPageSearchHost`), not over the window.
    // One whose page just left isn't drawn either: it goes on the next turn (`dropEmbeddedNewPageSearchIfNotItsPages`).
    if (modals.delegate as? CommandEnvironment)?.isNewPageSearchSession(modal) == true { return false }
    return modals.showingInMiniWindowTabID == miniWindowTabID
  }

  /// `DEW_COMMAND_CARD_FRESH=1`, or the palette cache's own switch (`DEW_PALETTE_CACHE_OFF=1`, which this builds on):
  /// the command bar's card is made afresh at every opening, as every other modal is; otherwise `ModalLayer` keeps it.
  static let rebuildsCommandBar = ProcessInfo.processInfo.environment["DEW_COMMAND_CARD_FRESH"] == "1"
    || CommandRegistry.fixedRowCacheOff
}

/// The mini-window's "Open in workspace" list (Window/MiniWindowWorkspaceList.swift): which workspaces it offers.
@MainActor
enum OpenInWorkspaceList {
  static func workspaces(for tab: BrowserTab, app: AppState) -> [Workspace] {
    let current = tab.workspace
    return (current.map { [$0] } ?? []) + app.library.workspacesArray.filter { $0 !== current && app.actions.canMove(tab, to: $0) }
  }
}

extension QuickSearchPanel {
  /// Room for the bar's shadow on its left and below it.
  static var shadowRoom: CGFloat { 40 }
}

/// A popup modal's container (Shell/ShellChrome.swift's `PopupModalContainer`): how far a popup behind another sits.
enum PopupModalContainer {
  static let behindOffset: CGFloat = 24
}

// Names that the app's code and the suites both use. Here, not under Sources/DewApp/Testing, which Release leaves out
// (project.yml's DEW_HARNESS_EXCLUDES_Release).

// From the speed suites' names (the suites read these switches and counters; `TabRow` feeds and honors them,
// `RootView` counts its root bodies).

/// `TabRow`'s kill switches (Rows/TabRow.swift), read from the same environment.
extension TabRow {
  /// `DEW_LOADING_SPRING_EVERY_TICK=1` (or `true`, `yes`): every load step springs the fill and redraws the row, as before.
  static let loadingSpringEveryTick: Bool = {
    let env = ProcessInfo.processInfo.environment["DEW_LOADING_SPRING_EVERY_TICK"]?.lowercased()
    return env == "1" || env == "true" || env == "yes"
  }()

  /// `DEW_CLEANUP_HOVER_ALL_ROWS=1` (or `true`, `yes`): every row reads Clean up's hover first, as before.
  static let cleanUpHoverAllRows: Bool = {
    let env = ProcessInfo.processInfo.environment["DEW_CLEANUP_HOVER_ALL_ROWS"]?.lowercased()
    return env == "1" || env == "true" || env == "yes"
  }()

  /// `TabRow.pillPressTracking`: the pill counts as the press-tracking style, as before
  /// (`DEW_ROW_LAYOUT_OLD=1` or an earlier switch of the lane; tests set it to draw both in one run). The row has one
  /// AppKit click either way (`TabRow`'s mouse handling: on the mouse up of a press that never went 10 pt, the
  /// activating click too, its controls' presses their own), so only the count below follows it; rows given a cell
  /// after that take it.
  @MainActor static var pillPressTracking = SidebarDragFixes.rowLayoutOld

  /// A lit pair row keeps its section's tint under both tiles.
  /// `DEW_PAIR_ROW_LOOK=plain`: its glass is neutral instead, only the half in front tinted, for side-by-side captures.
  static let pairRowTinted: Bool = ProcessInfo.processInfo.environment["DEW_PAIR_ROW_LOOK"]?.lowercased() != "plain"
  /// `TabRow.pillStylesDrawn`: how many rows drew each pill (true: the press-tracking one: `pillPressTracking`, or
  /// keyboard navigation on). A row's layout counts as one (`TabRow.noteLaidOut`). nil (one check) unless a test sets
  /// it.
  @MainActor static var pillStylesDrawn: [Bool: Int]?
  @MainActor static func notePillStyle(_ old: Bool) {
    if pillStylesDrawn != nil { pillStylesDrawn![old, default: 0] += 1 }
  }
}

/// `TabRowCounters` (Rows/TabRow.swift): row bodies, pill closures and fills redrawn per page while a test counts
/// (nil: not counting). The app's row counts a layout of itself (or of its title alone) as a row body, a full layout as
/// a pill closure too (it draws the pill), and each fill frame it sets (a layout, or a loading step on its own) as a fill.
@MainActor enum TabRowCounters {
  static var rows: [UUID: Int]?
  static var backgrounds: [UUID: Int]?
  static var fills: [UUID: Int]?
  static func noteRow(_ id: UUID) { if rows != nil { rows![id, default: 0] += 1 } }
  static func noteBackground(_ id: UUID) { if backgrounds != nil { backgrounds![id, default: 0] += 1 } }
  static func noteFill(_ id: UUID) { if fills != nil { fills![id, default: 0] += 1 } }
}

/// `RootView.bodies` (Shell/RootView.swift; UIRootAnimationScopeTests): how often the root re-read its state. The
/// app's root has no body; it counts each time it reads AppState for its shell again on a key-window change, which it
/// does only with the old whole-root animations (`AppState.rootAnimationsWhole`, `RootView.observeState`). Scoped
/// (the default), a key change fades the dim, the stoplights and the toast layer in Core Animation and the count stays 0.
@MainActor extension RootView {
  static var bodies = 0
  static func noteBody() { bodies &+= 1 }
}

// From UIYourButtonsTests.swift (`TitlePill` answers it under E2E).

/// The title pill's test hook (`TitlePill.showSiteSettings`): the site's settings shown from a test. The main row's
/// pill answers it under E2E.
extension TitlePill {
  static let showSiteSettings = Notification.Name("dew.titleBar.showSiteSettings")
}

// From the agent suites' helpers (the shared keyboard and focus code reads it too, for Catch the Raccoon).

// Names of views that shared code calls, doing what the app needs of them.

/// `FindBar` (Shell/FindBar.swift): the commands open and close a page's find bar through `setShown`,
/// under the bar's slide. A page card slides its bar only when the change comes with it (opening or closing, not
/// another page's bar shown); a mini-window and a Peek slide on every change.
extension FindBar {
  /// The bar's slide in and out, the same over a page in a pane, a mini-window's page and a Peek.
  static let slide: Animation = .easeInOut(duration: 0.2)

  /// Opens or closes `find`'s bar, sliding (as the app's animations allow).
  @MainActor static func setShown(_ shown: Bool, for find: any FindInPageState) {
    withAppAnimation(slide) { find.isFinding = shown }
  }
}
