import AppKit
import Foundation
import Observation

/// Live, in-memory per-tab state, separated from the persisted `BrowserTab` fields.
/// One instance per logical tab
/// (owned by the `BrowserTab`, keyed by its id through `TabRuntime`). Dew Agent reports are snapshotted separately for local session persistence.
@MainActor
@Observable
public final class TabLiveState {
  public enum LoadState: Equatable, Sendable {
    case notLoaded
    case loading(Double)
    case loaded(LoadError?)

    public var isLoading: Bool { if case .loading = self { return true } else { return false } }
    public var progress: Double {
      switch self {
      case .notLoaded: return 0
      case .loading(let p): return p
      case .loaded: return 1
      }
    }
    public var error: LoadError? { if case .loaded(let e) = self { return e } else { return nil } }
    public var hasError: Bool { error != nil }
    /// Where the load is, without how far along: `loadPhase`.
    public var phase: LoadPhase {
      switch self {
      case .notLoaded: return .notLoaded
      case .loading: return .loading
      case .loaded(let e): return .loaded(e)
      }
    }
  }

  /// A page's load without its progress. Views that only show whether the page is loading, loaded or failed read this
  /// (or `isLoading`, `loadError`): each progress step of a load leaves it alone, so they don't update ~60 times a load.
  public enum LoadPhase: Equatable, Sendable {
    case notLoaded
    case loading
    case loaded(LoadError?)

    public var isLoading: Bool { self == .loading }
    public var error: LoadError? { if case .loaded(let e) = self { return e } else { return nil } }
    public var hasError: Bool { error != nil }
  }

  // Deletion (undo "limbo")
  public var pendingDeletion = false { didSet { timeDeleted = pendingDeletion ? Date() : nil } }
  public private(set) var timeDeleted: Date?

  /// What ⇧→ / ⇧← changed, for the next one on this page to put back (`BrowserActions.toggleTabInSideView`); gone once
  /// used, or when the page changes section another way (a drag). Kept while the page is closed, since ⌘Z brings back
  /// the same page, and gone with the page once it can't come back (it holds the other pages weakly). Never saved.
  @ObservationIgnored var sideTrip: SideTrip?

  /// Catch the Raccoon (an experiment, `RaccoonGame.Message.taken`): a raccoon in the game has the tab that carries this
  /// page's name, so its sidebar row shows it as stolen. A look only, never saved: the page is untouched.
  public var takenByRaccoon = false
  /// On Catch the Raccoon's page: the page whose "No internet!" card opened the game. When that page loads again the game
  /// closes and it is shown (`RaccoonGamePage`). Never saved.
  public var raccoonOfferedBy: UUID?

  // Engine
  /// A `BrowserHandle` exists for this tab (loaded). Unloaded tabs render desaturated icons.
  public var hasBrowser = false
  /// Bumped whenever the tab gets a new browser (`TabRuntime.attach`): a page recreated in the same run-loop turn (crash
  /// reload, profile change) makes its host views embed the new browser's view.
  public var browserGeneration = 0
  /// The engine the page's document runs in (`WebKitRouting`): the page menu offers the other one.
  public var pageEngine: PageEngine = .chromium
  /// WebKit routing's bar: protected video can't play in Dew (`ProtectedVideoBar`); nil when none shows.
  public var protectedVideoBar: ProtectedVideoBar?
  /// Where the page's load is (`LoadPhase`), stored apart from its progress: a progress step doesn't touch it.
  public private(set) var loadPhase: LoadPhase = .notLoaded
  /// How far along the load is, 0…1: 0 not loaded, 1 loaded (`LoadState.progress`). Only progress readers read it.
  public private(set) var loadProgress: Double = 0
  /// The load with its progress, made of `loadPhase` and `loadProgress`: a reader reads the progress only while the page
  /// loads, so it updates at each step then (and a view that needs only the phase reads `loadPhase` instead). Every write
  /// goes through `setLoadState(_:)`, which stores each half only when it changes.
  public var loadState: LoadState {
    get {
      switch loadPhase {
      case .notLoaded: return .notLoaded
      case .loading: return .loading(loadProgress)
      case .loaded(let e): return .loaded(e)
      }
    }
    set { setLoadState(newValue) }
  }
  /// When the page's main content came in (`BrowserState.mainContentLoadedAt`: its document reached DOMContentLoaded);
  /// nil until then. Dew Agent reads a page once it's in; `loadState` is unchanged by it.
  public var mainContentLoadedAt: Date? { didSet { if oldValue != mainContentLoadedAt { updateLoadDisplay() } } }
  /// A main-frame navigation started and nothing has committed yet, since then (`BrowserState.navigationPendingSince`).
  /// After `SlowPage.threshold` the page says it's still waiting (`slowPage`).
  public var navigationPendingSince: Date? { didSet { if oldValue != navigationPendingSince { updateLoadDisplay() } } }
  /// The page's pill fill, 0…1 (`PageLoadDisplay.progress`): the load's progress until the page looks loaded, then full.
  /// Stored, and written only when it changes (`updateLoadDisplay`): a page's iframes flip its load loading <-> loaded
  /// many times a second (about 20 on Speedometer) with the pill full both ways, and each flip told every reader of a value
  /// made from `loadState` again (the row's fill, the top bar's Stop / Reload and its tooltip), for nothing.
  public private(set) var displayedLoadProgress: Double = 0
  /// The top bar's reload button shows Stop (`PageLoadDisplay.showsStop`): it doesn't change at each progress step.
  /// Stored and written only when it changes, as `displayedLoadProgress`.
  public private(set) var displaysLoading = false
  /// Stored and written only when it changes (`updateLoadDisplay`): readers that only care about a load error
  /// (`PaneToolbarTint`, `PaneContent`, `PageHoverCardController`, the agent picker) don't re-render on every iframe
  /// loading <-> loaded flip.
  public private(set) var loadError: LoadError?
  /// `loadState == .notLoaded`, stored and written only when it changes (`updateLoadDisplay`): sidebar rows and
  /// `SidebarRowFeed` don't wake on every iframe loading <-> loaded flip.
  public private(set) var isNotLoaded = true
  /// The current main document has completed a load (`.loaded`), stored and written only when it changes
  /// (`updateLoadDisplay`, reset on `documentGeneration` change or `.notLoaded`): observers like
  /// `SiteSuggestionToaster` and `PageComebacks` aren't re-triggered by subframe loads after the main document loaded.
  public private(set) var hasCompletedLoad = false
  /// True while a navigation is still pending or completing its first full load (before `.loaded`), and false across
  /// later subframe loads on the same document. Reads only stored flags (`displaysLoading`, `isNotLoaded`,
  /// `hasCompletedLoad`) so favicon/row observers keep the offline-only guard through full load without waking on
  /// subframe load churn.
  public var isInitialLoadActive: Bool { displaysLoading || (!isNotLoaded && !hasCompletedLoad) }
  /// The "Still waiting for <host>…" / "Stopped loading <host>" the page shows (`SlowPage`, `slowPagePhase`); stale once
  /// a document commits.
  public var slowPage: SlowPage.Record?
  /// Bumped at every main-document commit (`browserDidStartMainDocument`, same-address reloads too; never an error
  /// page), at once: Dew Agent checks that its scripts all ran on the document it chose to read.
  public var documentGeneration = 0 {
    didSet {
      if oldValue != documentGeneration, hasCompletedLoad { hasCompletedLoad = false }
    }
  }
  public var canGoBack = false
  public var canGoForward = false
  public var isAudible = false
  public var isMuted = false
  /// Developer mode's "Run this page without Dew" holds for this page (`BrowserState.runsWithoutDew`), for this site.
  public var runsWithoutDewSite: String?
  /// The screen share this page runs (`BrowserState.screenShare`): its row shows it, with Stop.
  public var screenShare: ScreenShareState?
  /// This page is shown in a screen share the page with this id runs: its row shows it, with Stop; never freed meanwhile.
  public var sharedBy: UUID?
  public var hasVideo = false
  public var isInPictureInPicture = false
  /// A video in the page is playing now (`BrowserState.isPlayingVideo`), whether or not the page is shown.
  public var isPlayingVideo = false
  /// What the page is playing (`PageMediaSession`), nil when nothing: the sidebar's player card.
  public var mediaSession: PageMediaSession?
  /// When that session last started playing, and since when it's paused (nil while it plays, and without a session).
  public var mediaStartedAt: Date?
  public var mediaPausedAt: Date?
  /// The player card was closed with its ✕ (which pauses the page), until the page is played again (after a pause of
  /// `TabRuntime.mediaDismissalPause`) or loads another document: a new track alone doesn't bring it back.
  public var mediaDismissed = false
  public var isCrashed = false
  /// What the page area says over the page while it doesn't work (stuck, crashed, reloading from either); nil when it
  /// works (`TabRuntime`).
  public var trouble: PageTrouble?
  /// The crashed page's last picture, shown behind the frost (nil: none of this page, the card stands on its own).
  public var troublePicture: CGImage?
  /// Freed in place to save memory (`TabRuntime.discard`): the browser keeps the page's history and page state and
  /// loads it again when it's shown; `loadState` is `.notLoaded` meanwhile.
  public var isDiscarded = false
  /// Freed to save memory and coming back with its last picture (`PageComebacks`), until the live page has painted.
  public var comeback: PageComeback?
  public var isEditableFocused = false
  /// Visual display state for editable-field indicators (top bar "Currently typing" icon and page typing halo/ring).
  /// Updates immediately after user input or on blur; script-driven focuses without recent user input settle briefly
  /// (`TabRuntime.scriptFocusDisplayDelay`) so rapid programmatic focus/blur cycles (e.g. TodoMVC/editor workloads)
  /// don't churn title-bar layout and AppKit drag regions.
  public private(set) var displaysEditableFocused = false

  public func setDisplayedEditableFocused(_ value: Bool) {
    if displaysEditableFocused != value { displaysEditableFocused = value }
  }
  /// The page's focus is a video or audio element, or a player holding one (`BrowserState.isMediaFocused`).
  public var isMediaFocused = false
  /// The person's last click landed in this page, with no Esc to it since, and it stayed on screen: a focused video here
  /// has the plain keys (`KeyEventPipeline` step 13b). Set by the shell's key monitor; cleared when the page hides.
  public var videoKeysClicked = false
  /// A video here has the plain keys: the top bar's focus slot shows "Currently on a video", the card's typing look
  /// shows.
  public var videoHasKeys: Bool { isMediaFocused && videoKeysClicked }
  public var isFullscreen = false
  public var zoomLevel: Double = 0
  public var pageWidthFitFactor: Double?
  public var isSecure = false
  /// First navigation committed (hides the pre-paint color overlay).
  public var startedFirstLoad = false

  // Page theming inputs (Magic theme)
  public var themeColor: RGBA?
  public var pageTopColor: RGBA?
  public var pageBackgroundColor: RGBA?
  /// Site-specific page accent (Slack's sidebar theme color).
  public var accentOverride: RGBA?
  public var faviconAccentColor: RGBA?
  /// The page card's toolbar band (`PageColors.toolbarAppearance(edge:)`). A navigation clears the engine's colors; this
  /// keeps the previous page's until the next page's arrive, and on the same site until the next page's top has been
  /// sampled (`TabRuntime`), so the band doesn't flash on every link.
  public var toolbarAppearance: ToolbarAppearance?

  public var faviconImage: NSImage?

  // Windows / presentation
  /// Non-nil while the tab lives in a mini-window (pop-out); the value identifies that window.
  public var miniWindowID: UUID?
  /// Its mini-window can be seen: open, not in the Dock, not wholly covered (on another desktop it can't be). A page in
  /// a mini-window behind the browser window plays unseen: it gets the browser window's player card.
  public var miniWindowOnScreen = false
  /// The page is shown in its own HTML fullscreen window (a video's full screen button), not in its pane.
  public var inFullscreenWindow = false
  /// That window is the engine's own (WebKit's: `BrowserState.isInOwnFullscreenWindow`), not the shell's: the page's
  /// view stays in its pane, holding the engine's placeholder, under the "Playing in full screen" card. Set with
  /// `inFullscreenWindow` by the runtime.
  public var inEngineFullscreenWindow = false
  /// That window was let go and the page was asked to leave fullscreen, which it hasn't confirmed yet: it gets no new
  /// window meanwhile (cleared when the engine reports the page out of fullscreen).
  public var fullscreenExitPending = false
  /// A link from another app shown in a mini-window, until its first page finishes loading: a redirect
  /// to another host in that time re-applies the final host's "open in" rule.
  public var openingFromExternalLink = false
  /// It opened as a link from another app, and stays so (suggestions count where the person moves such pages, c2).
  public var cameFromOtherApp = false
  /// A page Dew opened for itself for a moment (T3 Code's approval page): never synced to the
  /// person's other Macs and never in History; Dew removes it once it's done with it.
  @ObservationIgnored public var isDewsOwn = false
  /// Original URL of a tab pre-created (or pre-warmed) before `MainWindowController` during a cold external-link
  /// launch so Chromium spawns the renderer and begins loading in parallel with window construction; matched by
  /// original URL (even across immediate redirects or workspace moves) and adopted in `openLinkFromOtherApp`.
  @ObservationIgnored public var launchLinkOriginalURL: URL?
  /// Whether the cold-launch external-link tab matched by `launchLinkOriginalURL` was already open in the workspace.
  @ObservationIgnored public var launchLinkAlreadyOpen = false
  /// The display the cold-launch link's mini-window opens on, decided once as the link arrived (sized, placed and adopted
  /// on it): read again later, Dew in front for a while by then would make it the main window's.
  @ObservationIgnored public var launchLinkScreen: NSScreen?
  /// The URL changed while `openingFromExternalLink`; acted on at the load's next progress.
  public var externalLinkRedirected = false
  /// The address a click on the page in a mini-window went to: once the page gets there, that address's rule can move the
  /// page to its workspace (`TabRuntimeHost.miniWindowPageDidNavigate`). Where redirects then take it (a sign-in), and the
  /// page's own navigations, don't count. Cleared when the page gets there or the load ends without it (a download).
  public var miniWindowClickedURL: URL?
  /// A page-initiated popup presented modally for this (source) tab (window.open with features).
  public var popupBrowserID: BrowserID?
  /// The sizes extensions' popup windows shown over this page asked for (`chrome.windows.create` / `update` width and
  /// height), by browser: their cards take them (`TabRuntime.popupContentSize(of:)`).
  public var popupContentSizes: [BrowserID: CGSize] = [:]
  /// The width each of its popups asked for when it opened (`window.open`'s `width=`), by browser: a side page's pane grows
  /// for it for now (`AppState.fitSideCard`). Not observed: read when its card comes up.
  @ObservationIgnored public var popupRequestedWidths: [BrowserID: CGFloat] = [:]
  /// The tab was opened by another tab (window.open/_blank): "back" closes it and returns to the opener.
  public weak var opener: BrowserTab?
  /// What its pane showed when this New Page took it (⌘T, the New Page button, a folder's New Page): the page, the
  /// favorite open over it, and the pane that had the keyboard. Esc on its command bar, or anything else that takes the
  /// unused New Page away while it's shown, goes back there, not to the next page of the list
  /// (`BrowserActions.goToSubsequentTabAfterRemoving`).
  public weak var shownBeforeNewPage: BrowserTab?
  /// Its pane showed no page when this New Page took it (its page unloaded by hand, or none yet): left unused, the pane
  /// goes back to showing none (Main the empty workspace's background, Side its home), never to a page that would load.
  @ObservationIgnored public var paneShowedNothingBefore = false
  /// Where Q was pressed, for the New Page it opened in Quick (`BrowserActions.openQuick`): Esc on it goes back there,
  /// its workspace (and window) and the favorite open over it. Only that page has one, and only while it's unused: a New
  /// Page made in Quick any other way has none.
  public struct QuickSource {
    public weak var workspace: Workspace?
    public weak var favorite: BrowserTab?
    public init(workspace: Workspace?, favorite: BrowserTab?) { self.workspace = workspace; self.favorite = favorite }
  }
  @ObservationIgnored public var quickSource: QuickSource?
  public weak var favoriteBeforeNewPage: BrowserTab?
  public var focusBeforeNewPage: FocusedPane?
  /// A Side New Page: what the window's right panel showed when it took it (Dew Agent, Downloads, hidden…).
  public var panelBeforeNewPage: RightPanelShown?
  /// The page closed itself after opening another app and Undo brought it back: it stays this time (it opens the app
  /// again as it reloads), `LeftoverPages`.
  public var keptAfterAppHandoff = false

  // Sidebar
  /// The page is being dragged in the sidebar: only its row observes the drag session (the other rows would all
  /// re-render at every drag start and drop).
  public var isDraggedInSidebar = false
  /// The pointer is over this page's row (`SidebarHoverTracker`, set only by the sidebar list): only the row it leaves
  /// and the one it reaches re-render.
  public var sidebarHover: SidebarRowHover = .none
  /// The pointer is on this page's ✓ in the sidebar: its sub-pages' titles strike through too (only they read it).
  public var sidebarDonePreview = false

  // Find in page
  public var findQuery: String = ""
  public var findResult: FindResult?
  public var isFinding = false
  /// Each ⌘F counts one: the find bar takes the keys again when it's already open.
  public var findFocusRequests = 0
  /// Find Previous opened the bar: once the bar's search lands on the first match, it steps back to the last.
  public var findOpensBackward = false
  /// Link under the pointer in this page (Preview URL).
  public var hoveredLinkURL: URL?

  // Dew Agent
  /// Dew Agent is rewording / translating this page in place (the top bar's Dew Agent button pulses).
  public var isDewAgentRewording = false
  /// Dew Agent just named this page as it was locked: its row's title shimmers once. A flag on the page, not a set
  /// every row reads, so only that row redraws when it starts and ends.
  public var dewAgentNameShimmer = false
  /// The project serving this local page (`LocalProjects`): while the page keeps a dev
  /// template's title ("Vite + React + TS"), it reads as this name (`BrowserTab.userFacingTitle`). Nil on other pages,
  /// and with Settings' "Show the project behind local pages" off. Never saved.
  public var localProjectName: String?
  /// The page's language (ISO 639 code), detected after each load (nil while loading, or when the
  /// text is too short to tell). The title bar's translator icon shows when it isn't the system's.
  public var pageLanguage: String?
  /// The page's Dew Agent report ("Summarize page"), shown over it (saved by SessionStore).
  public var pageReport: (any PageReport)? {
    didSet {
      oldValue?.onPersistenceChange = nil
      pageReport?.onPersistenceChange = { [weak self] in self?.onReportChange?() }
      onReportChange?()
    }
  }
  @ObservationIgnored var onReportChange: (() -> Void)?
  /// A saved report this build can't show (one without Dew Agent, `DewExtras.core` nil): its saved form, written back
  /// as it was (`SessionStore`), so a launch here doesn't erase it, and the page still counts as used (`isFreshNewPage`).
  public var keptReportJSON: String?
  /// The report to save: the one shown, else the one kept.
  public var savedReportJSON: String? { pageReport?.persistenceJSON() ?? keptReportJSON }

  public init() {}

  /// The page is loading; reads only `loadPhase`.
  public var isLoading: Bool { loadPhase.isLoading }

  /// The one place a load state is stored: its phase, its progress, its error, whether it has a load at all, and
  /// whether the current document has completed a load, each only when it differs (`loadError` and `isNotLoaded` always
  /// agree with `loadPhase`).
  public func setLoadState(_ state: LoadState) {
    let phase = state.phase
    update(\.loadPhase, to: phase)
    update(\.loadProgress, to: state.progress)
    update(\.loadError, to: phase.error)
    update(\.isNotLoaded, to: phase == .notLoaded)
    if phase == .notLoaded {
      update(\.hasCompletedLoad, to: false)
    } else if case .loaded = phase {
      update(\.hasCompletedLoad, to: true)
    }
    updateLoadDisplay()
  }

  /// `displayedLoadProgress` and `displaysLoading` from the load and the page's main content, each written only when it
  /// changes. Runs at each write of what they're made of (`setLoadState`, `mainContentLoadedAt`, `navigationPendingSince`).
  private func updateLoadDisplay() {
    let isLoading = loadPhase.isLoading
    let looksLoaded = PageLoadDisplay.looksLoaded(isLoading: isLoading, mainContentLoadedAt: mainContentLoadedAt,
                                                  navigationPendingSince: navigationPendingSince)
    update(\.displayedLoadProgress, to: looksLoaded ? 1 : loadProgress)
    update(\.displaysLoading, to: PageLoadDisplay.showsStop(isLoading: isLoading, mainContentLoadedAt: mainContentLoadedAt,
                                                             navigationPendingSince: navigationPendingSince))
  }

  public var isPlayingAudio: Bool { isAudible && !isMuted }

  /// Stores `value` only when it differs from what's there. An `@Observable` property's setter tells every view that
  /// reads it to update even when the value is the same, and the engine reports a page's loading, history buttons and
  /// security over and over with nothing new (`TabRuntime.apply`): those repeats would lay out the shell each time.
  private func update<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<TabLiveState, T>, to value: T) {
    if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
  }
}

/// Where a page was and what the panes showed before ⇧→ (or ⇧←) sent it to the other section (`TabLiveState.sideTrip`).
/// The places are its neighbors, not an index, so siblings reordered meanwhile don't matter.
@MainActor
struct SideTrip {
  /// The way it went: to the split screen (⇧→), or back to Main (⇧←).
  var toSide: Bool
  /// It was a subpage, of `parent`.
  var subpage: Bool
  weak var parent: BrowserTab?
  /// The pages right above and below it among its parent's subpages, or its folder section's pages; and whether it was
  /// the first there.
  weak var above: BrowserTab?
  weak var below: BrowserTab?
  var first: Bool
  /// The page the other pane showed.
  weak var shown: BrowserTab?
  /// The right panel (the split screen closed or open, or Dew Agent…).
  var panel: RightPanelShown?
  /// Its subpages were collapsed (the move opens them). Its parent's aren't kept: the move back shows the page, and a
  /// page shown under a collapsed parent opens it.
  var collapsed: Bool
  /// The pins it and its subpages let go of on the way to the split screen (`BrowserActions.unpinGoingToSide`), back on
  /// the way to Main.
  var pins: [Pin] = []

  /// A page's pin, with its pinned address.
  struct Pin {
    weak var tab: BrowserTab?
    var url: URL?
  }
}
