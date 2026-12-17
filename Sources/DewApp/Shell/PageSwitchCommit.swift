import AppKit
import DewCore
import Observation
import QuartzCore

/// A page switched to in the same workspace (j / k, ↑ / ↓, a row clicked) puts the sidebar's change on screen in its
/// own commit, ahead of the pass's page refresh.
///
/// The switch asks for its refresh on the next turn (`AppState.refreshDisplayedTabs(nextTurn:)`, a main-actor
/// task): the
/// panes' pages, the engine's visibility and the new page's attach all run there, and the views (the rows' highlight
/// with them) could be laid out and committed only after that. Held back for the whole pass, the rows changed 28 to 30
/// ms after the key (60 Hz; 12 to 14 in the reference, with the row's change ahead of its page refresh). Here a
/// block queued as the main pane's page is written (ahead of the refresh's own block, so it runs first) flushes the
/// pending view updates, lays the window out and commits it; the refresh then shows the page and the pass commits
/// again, as before (the page still lands in the input's own pass).
///
/// Only for a page switch: the same workspace in front, a next-turn refresh due, the main pane not showing the page
/// yet, and the page leaving it still shows the browser it had (not one closed, unloaded or replaced on the way). A
/// burst under 0.1 s apart (debounced), a swipe chain (it holds the panes), a background change (100 ms) or a workspace
/// switch commit once, as before. `DEW_SWITCH_COMMIT_OLD=1`: one commit at the pass's end, as before.
@MainActor
final class PageSwitchCommit {
  /// On by default: the switch's refresh is a next-turn task, and without this commit the rows' highlight waits for the
  /// whole pass and the new page's first frame (measured: the first change 53-77 ms after the reference's).
  static let isOn = ProcessInfo.processInfo.environment["DEW_SWITCH_COMMIT_OLD"] != "1"

  private weak var app: AppState?
  /// The root whose window commits.
  private weak var host: NSView?
  /// A block is queued for the change being made.
  private var queued = false

  init(app: AppState, host: NSView) {
    self.app = app
    self.host = host
    if Self.isOn { track() }
  }

  /// Watches the main pane's page of the workspace in front. The change is seen as it's about to be written, before the
  /// switch asks for its refresh, so the block queued here runs ahead of the refresh's; it watches again from there.
  private func track() {
    guard let app else { return }
    let workspace = app.currentWorkspace
    let workspaceID = workspace?.id
    withObservationTracking {
      _ = app.currentWorkspace?.id
      _ = workspace?.primaryTab?.id
    } onChange: { [weak self] in
      MainActor.assumeIsolated {
        guard let self, !self.queued else { return }
        self.queued = true
        // The page in the main pane as the switch starts, and its browser's generation (it grows with every browser
        // the page gets, so a reused address can't pass for it): the early commit is for that same browser still
        // being there when the block runs (`commitIfSwitch`).
        let leaving = self.app?.displayedPrimaryTab
        let generation = leaving.flatMap { tab in
          self.app?.runtime.browser(for: tab).map { _ in tab.liveState.browserGeneration }
        }
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
          MainActor.assumeIsolated {
            guard let self else { return }
            self.queued = false
            self.commitIfSwitch(in: workspaceID, leaving: leaving, generation: generation)
            self.track()
          }
        }
      }
    }
  }

  private func commitIfSwitch(in workspaceID: UUID?, leaving: BrowserTab?, generation: Int?) {
    guard let app, let window = host?.window, window.isVisible, !app.isClosed, app.presentationHold == nil,
          app.currentWorkspace?.id == workspaceID, app.nextTurnRefreshPending,
          app.displayedPrimaryTab !== app.mainPaneTab,
          // The page leaving the main pane must still show the browser it had as the switch started. One unloaded on
          // the way (closed, its agent chat archived, dropped by a side pane's close) or replaced (moved to another
          // profile's workspace: reloaded there) has left the pane already, so an early commit would put an empty pane
          // or the replacement's loading frame on screen before the refresh shows the next page. That switch commits
          // once, at the pass's end.
          let shown = app.displayedPrimaryTab, shown === leaving, !shown.liveState.pendingDeletion,
          let generation, app.runtime.browser(for: shown) != nil,
          shown.liveState.browserGeneration == generation,
          // Nor a leaving page with a load error: its pane trades the page for the error card as it's laid out, so the
          // early frame could show that card before the next page.
          shown.liveState.loadError == nil else { return }
    SwitchCost.measure("switch.earlyCommit") {
      UpdateCycle.shared.flush()
      window.layoutIfNeeded()
      window.displayIfNeeded()
      CATransaction.flush()
    }
  }
}
