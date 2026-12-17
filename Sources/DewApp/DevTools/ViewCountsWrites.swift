import AppKit
import DewCore
import Observation

/// `DEW_COUNTS=1`: which state the app's views read is written, property by property (`dew.counts … | writes …`).
/// An observation that fires with nothing changed (`unchanged`) was told of a write it doesn't see: a property it reads
/// written with the same value, or one whose change leaves what it derives the same (a load's phase flipping with the
/// pill's fill full both ways). Each property here is watched on its own, so the report names the one written (one count
/// per run-loop turn it was written in, as an observation fires): the main pane's page and its live state, its workspace,
/// and the window's state every shell view reads. Off, nothing is watched.
@MainActor
enum ViewCountsWrites {
  private static var probes: [Probe] = []

  /// The first window's (the one a page-speed run measures).
  static func watch(_ app: AppState) {
    guard ViewCounts.isOn, probes.isEmpty else { return }
    probes = sources(app).map { Probe(name: $0.0, make: $0.1) }
    for probe in probes { probe.arm() }
    // The page shown changes (a test selects its own): every probe takes the page and workspace as they are now.
    timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
      MainActor.assumeIsolated { for probe in probes { probe.arm() } }
    }
  }
  private static var timer: Timer?

  @MainActor
  private final class Probe {
    let name: String
    /// What to read, resolved outside the tracking (the page and workspace as they are now), so only the property is tracked.
    let make: @MainActor () -> (@MainActor () -> Void)?
    init(name: String, make: @escaping @MainActor () -> (@MainActor () -> Void)?) {
      self.name = name
      self.make = make
    }

    /// The live tracking's (an older one's write, still registered, counts nothing).
    private var generation = 0
    private var pending = false

    func arm() {
      generation &+= 1
      pending = false
      let mine = generation
      // No page or workspace yet: the next re-arm looks again.
      guard let read = make() else { return }
      withObservationTracking { read() } onChange: { [weak self] in
        MainActor.assumeIsolated {
          guard let self, self.generation == mine, !self.pending else { return }
          self.pending = true
          ViewCounts.writes[self.name, default: 0] += 1
          DispatchQueue.main.async { MainActor.assumeIsolated { if self.generation == mine { self.arm() } } }
        }
      }
    }
  }

  private typealias Source = (String, @MainActor () -> (@MainActor () -> Void)?)

  private static func sources(_ app: AppState) -> [Source] {
    func a(_ name: String, _ read: @escaping @MainActor (AppState) -> Void) -> Source {
      (name, { [weak app] () -> (@MainActor () -> Void)? in
        guard let app else { return nil }
        return { read(app) }
      })
    }
    func t(_ name: String, _ read: @escaping @MainActor (BrowserTab) -> Void) -> Source {
      ("tab." + name, { [weak app] () -> (@MainActor () -> Void)? in
        guard let tab = app?.mainPaneTab else { return nil }
        return { read(tab) }
      })
    }
    func l(_ name: String, _ read: @escaping @MainActor (TabLiveState) -> Void) -> Source {
      ("live." + name, { [weak app] () -> (@MainActor () -> Void)? in
        guard let live = app?.mainPaneTab?.liveState else { return nil }
        return { read(live) }
      })
    }
    func w(_ name: String, _ read: @escaping @MainActor (Workspace) -> Void) -> Source {
      ("ws." + name, { [weak app] () -> (@MainActor () -> Void)? in
        guard let ws = app?.currentWorkspace else { return nil }
        return { read(ws) }
      })
    }
    return [
      l("loadState") { _ = $0.loadState }, l("displayedLoadProgress") { _ = $0.displayedLoadProgress },
      l("displaysLoading") { _ = $0.displaysLoading }, l("mainContentLoadedAt") { _ = $0.mainContentLoadedAt },
      l("navigationPendingSince") { _ = $0.navigationPendingSince }, l("slowPage") { _ = $0.slowPage },
      l("documentGeneration") { _ = $0.documentGeneration }, l("canGoBack") { _ = $0.canGoBack },
      l("canGoForward") { _ = $0.canGoForward }, l("isAudible") { _ = $0.isAudible }, l("isMuted") { _ = $0.isMuted },
      l("hasVideo") { _ = $0.hasVideo }, l("isInPictureInPicture") { _ = $0.isInPictureInPicture },
      l("mediaSession") { _ = $0.mediaSession }, l("isCrashed") { _ = $0.isCrashed }, l("trouble") { _ = $0.trouble },
      l("comeback") { _ = $0.comeback }, l("isEditableFocused") { _ = $0.isEditableFocused },
      l("isFullscreen") { _ = $0.isFullscreen }, l("zoomLevel") { _ = $0.zoomLevel }, l("isSecure") { _ = $0.isSecure },
      l("startedFirstLoad") { _ = $0.startedFirstLoad }, l("themeColor") { _ = $0.themeColor },
      l("pageTopColor") { _ = $0.pageTopColor }, l("pageBackgroundColor") { _ = $0.pageBackgroundColor },
      l("accentOverride") { _ = $0.accentOverride }, l("faviconAccentColor") { _ = $0.faviconAccentColor },
      l("toolbarAppearance") { _ = $0.toolbarAppearance }, l("faviconImage") { _ = $0.faviconImage },
      l("hasBrowser") { _ = $0.hasBrowser }, l("browserGeneration") { _ = $0.browserGeneration },
      l("findResult") { _ = $0.findResult }, l("hoveredLinkURL") { _ = $0.hoveredLinkURL },
      l("pageLanguage") { _ = $0.pageLanguage }, l("pageReport") { _ = $0.pageReport },
      l("sidebarHover") { _ = $0.sidebarHover }, l("isDewAgentRewording") { _ = $0.isDewAgentRewording },
      l("popupContentSizes") { _ = $0.popupContentSizes }, l("miniWindowID") { _ = $0.miniWindowID },
      l("pendingDeletion") { _ = $0.pendingDeletion }, l("isDiscarded") { _ = $0.isDiscarded },
      t("url") { _ = $0.url }, t("title") { _ = $0.title }, t("overriddenTitle") { _ = $0.overriddenTitle },
      t("faviconURL") { _ = $0.faviconURL }, t("lastAccessed") { _ = $0.lastAccessed }, t("children") { _ = $0.children },
      t("parent") { _ = $0.parent }, t("locked") { _ = $0.pinned },
      w("primaryTab") { _ = $0.primaryTab }, w("secondaryTab") { _ = $0.secondaryTab }, w("tabs") { _ = $0.tabsArray },
      w("title") { _ = $0.title }, w("focusedOn") { _ = $0.liveState.focusedOn },
      w("selection") { _ = $0.liveState.selection },
      a("shownWorkspace") { _ = $0.shownWorkspace }, a("activeApplet") { _ = $0.activeFavorite },
      a("displayedPrimaryTab") { _ = $0.displayedPrimaryTab }, a("displayedSecondaryTab") { _ = $0.displayedSecondaryTab },
      a("presentationHold") { _ = $0.presentationHold }, a("isFullScreen") { _ = $0.isFullScreen },
      a("isActiveWindow") { _ = $0.isActiveWindow }, a("isKeyWindow") { _ = $0.isKeyWindow },
      a("windowWidth") { _ = $0.windowWidth }, a("rightPanel.showing") { _ = $0.rightPanel.showing },
      a("rightPanel.showHover") { _ = $0.rightPanel.showHover }, a("rightPanel.sideViewType") { _ = $0.rightPanel.sideViewType },
      a("layout.showLeftPanel") { _ = $0.layout.showLeftPanel }, a("layout.hoveringLeftPanel") { _ = $0.layout.hoveringLeftPanel },
      a("layout.currentShowTopBar") { _ = $0.layout.currentShowTopBar }, a("focus.focusMode") { _ = $0.focus.focusMode },
      a("palette.accent") { _ = $0.palette.accent }, a("palette.background") { _ = $0.palette.background },
      a("palette.titleBar") { _ = $0.palette.titleBar }, a("palette.preferredColorScheme") { _ = $0.palette.preferredColorScheme },
      a("palette.systemIsDark") { _ = $0.palette.systemIsDark }, a("palette.incognito") { _ = $0.palette.incognito },
      a("palette.glassFrame") { _ = $0.palette.glassFrame }, a("downloads.entries") { _ = $0.downloads.hasDownloads },
      a("sidebar.hoveringCleanUp") { _ = $0.sidebar.hoveringCleanUp }, a("sidebar.tabDrag") { _ = $0.sidebar.tabDrag },
    ]
  }
}
