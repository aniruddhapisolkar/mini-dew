import AppKit
import DewCore
import Observation

/// A window's player card (`NowPlayingCard`, at the bottom of its sidebar): which page it's for, by
/// `NowPlayingBoard`'s rules, from the pages that have a media session and what this window shows. It watches those by
/// itself (a page starting to play in the background, the window going to another page, a mini-window opening), and
/// wakes for the board's delays.
@MainActor
@Observable
final class NowPlayingController {
  /// What the card shows; nil: no card.
  private(set) var card: NowPlayingBoard.Card?
  /// The card's page alone: what the sidebar's layout follows (it doesn't change with the track or a pause).
  private(set) var cardID: UUID?

  @ObservationIgnored private unowned let app: AppState
  @ObservationIgnored private var board = NowPlayingBoard()
  @ObservationIgnored private var observing = false
  @ObservationIgnored private var wake: Task<Void, Never>?
  /// Counts the installs: a watch left from before the window closed asks for nothing.
  @ObservationIgnored private var installs = 0

  init(app: AppState) {
    self.app = app
  }

  func install() {
    guard !observing else { return }
    observing = true
    installs &+= 1
    refresh()
  }

  func uninstall() {
    observing = false
    wake?.cancel()
    wake = nil
    board = NowPlayingBoard()
    if card != nil { card = nil }
    if cardID != nil { cardID = nil }
  }

  /// The card's page.
  var tab: BrowserTab? { card.flatMap { app.runtime.anyTab(withID: $0.id) } }

  // MARK: The card's buttons

  func togglePlay() {
    guard let tab, let session = tab.liveState.mediaSession else { return }
    app.actions.hints.signal(.mediaPlayerUsed)
    app.runtime.mediaControl(session.isPlaying ? .pause : .play, of: tab)
  }

  func next() {
    guard let tab else { return }
    app.actions.hints.signal(.mediaPlayerUsed)
    app.runtime.mediaControl(.next, of: tab)
  }
  func previous() {
    guard let tab else { return }
    app.actions.hints.signal(.mediaPlayerUsed)
    app.runtime.mediaControl(.previous, of: tab)
  }

  /// The page's video out to Picture in Picture, or back from it.
  func togglePictureInPicture() {
    guard let tab else { return }
    app.actions.hints.signal(.mediaPlayerUsed)
    app.togglePictureInPicture(of: tab)
  }

  func toggleMute() {
    guard let tab else { return }
    app.actions.hints.signal(.mediaPlayerUsed)
    app.runtime.browser(for: tab)?.setAudioMuted(!tab.liveState.isMuted)
  }

  /// The card's ✕: the page's media is paused and the card goes, and so does the page's Picture in Picture (a paused
  /// video would otherwise stay floating). Only ever closed, never toggled, and asked whatever `isInPictureInPicture`
  /// says: that is
  /// the page's report, and one a moment old must neither open a window (a toggle would) nor leave one open.
  /// Back when the page is played again.
  func dismiss() {
    guard let tab else { return }
    app.actions.hints.signal(.mediaPlayerUsed)
    app.runtime.dismissMedia(of: tab)
    // Picture in Picture asked from full screen and still waiting for it to end goes too.
    app.cancelPictureInPictureAfterFullscreen(for: tab)
    app.runtime.browser(for: tab)?.exitPictureInPicture()
  }

  /// To the page that plays: its workspace, its window, its mini-window's place in the list; one in a mini-window
  /// that's covered or in the Dock, that mini-window brought forward.
  func open() {
    guard let tab else { return }
    app.actions.hints.signal(.mediaPlayerUsed)
    if tab.liveState.miniWindowID != nil, app.effects.miniWindows.window(for: tab.id) != nil {
      app.effects.miniWindows.bringForward(tabID: tab.id)
      return
    }
    app.actions.goToTab(tab)
  }

  // MARK: Watching

  /// Works the card out again. `watching`: and watches what it read, to do so again at the next change; exactly one
  /// watch stands at a time, so a wake (a delay or a life of the board's running out) looks without leaving another.
  private func refresh(watching: Bool = true) {
    guard observing else { return }
    let pages: [NowPlayingBoard.Page]
    if watching {
      let install = installs
      pages = withObservationTracking { self.pages() } onChange: { [weak self] in
        Task { @MainActor [weak self] in
          guard let self, self.installs == install else { return }
          self.refresh()
        }
      }
    } else {
      pages = self.pages()
    }
    let now = Date()
    let wasShowing = card != nil
    let result = board.update(pages, now: now)
    if card != result.card { card = result.card }
    if cardID != result.card?.id { cardID = result.card?.id }
    if !wasShowing, card != nil { app.actions.hints.signal(.mediaCardShown) }
    wake?.cancel()
    wake = nil
    if let next = result.next {
      let delay = max(0.02, next.timeIntervalSince(now))
      wake = Task { [weak self] in
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled else { return }
        self?.refresh(watching: false)
      }
    }
  }

  /// The pages with a session, and those the board still follows, as this window sees them. A page without a browser
  /// (closed, freed, crashed) isn't listed: its card goes at once.
  private func pages() -> [NowPlayingBoard.Page] {
    let runtime = app.runtime
    let ids = Set(runtime.mediaSessionPages.tabIDs).union(board.trackedIDs)
    guard !ids.isEmpty, !app.isClosed else { return [] }
    let shown = app.windowVisibleTabs
    let outOfSight = app.services.autoPictureInPicture.outOfSight
    let current = app.currentWorkspace
    return ids.compactMap { id -> NowPlayingBoard.Page? in
      guard let tab = runtime.anyTab(withID: id) else { return nil }
      let live = tab.liveState
      guard live.hasBrowser, !live.isDiscarded, !live.isCrashed else { return nil }
      // A private page's sound is only named in its own workspace's window; an archived workspace's page nowhere.
      let allowed = (!tab.isPrivatePage || (tab.workspace != nil && tab.workspace === current))
        && tab.workspace?.archivedTimestamp == nil
        && (tab.workspace.map { app.library.workspaces.contains($0) } ?? true)
      // A mini-window counts while it can be seen (one behind the browser window plays unseen: Spotify popped out).
      // Shown, but its video floats out of sight (another app's window over it, on another desktop, Dew hidden), with
      // Automatic Picture in Picture on: as for a page the window doesn't show from when the card comes with the float
      // until the float closes, and until then as seen, a mini-window too (`AutoPictureInPictureController.outOfSight`).
      let miniShows = live.miniWindowOnScreen || outOfSight.waiting.contains(id)
      let shownHere = (shown.contains { $0 === tab } || (live.miniWindowID != nil && miniShows) || live.inFullscreenWindow)
        && !outOfSight.ids.contains(id)
      return NowPlayingBoard.Page(id: id, session: live.mediaSession, startedAt: live.mediaStartedAt, pausedAt: live.mediaPausedAt,
                                  isShownHere: shownHere, isAllowedHere: allowed, isDismissed: live.mediaDismissed)
    }
  }
}
