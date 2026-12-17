import AppKit
import Foundation
import Observation
import os

/// A page freed to save memory, coming back with its last picture: the
/// picture shows at once, sharp, with the sidebar's slow sweep of light passing over it, until the live page has painted;
/// then it hands over with a short fade (`PageComebackOverlay` in the app).
@MainActor
@Observable
public final class PageComeback {
  public enum Phase: Equatable, Sendable {
    /// Freed, not shown since: the picture is ready for the moment it is (so its first frame shows it).
    case waiting
    /// Shown: the live page is loading behind the picture.
    case coming
    /// The live page has painted (or the wait is over): the picture fades out.
    case live
  }

  /// The picture's size in points, address and background. Its bytes stay in `PagePictures`, their one owner (within
  /// its budget): when it lets the picture go, a comeback still waiting goes with it.
  public let pointSize: CGSize
  public let url: URL
  public let background: RGBA?
  /// The cookie jar it was taken in: shown only over the page in the same one (`PageComebacks.fits`).
  public let profile: ProfileKind?
  /// Freed in place (back where it was) rather than closed (back at its address, at its top).
  public let inPlace: Bool
  /// The page's document count when it was freed (`TabLiveState.documentGeneration`): only a document committed since is
  /// the live page (the freed page's own main-content time can linger until then).
  let document: Int
  let tabID: UUID
  @ObservationIgnored private weak var pictures: PagePictures?
  public internal(set) var phase: Phase = .waiting
  /// The picture decoded for display while it shows (from its first frame to the hand-over; not observed).
  @ObservationIgnored public var image: CGImage?

  init(picture: ComebackPicture, tabID: UUID, pictures: PagePictures, inPlace: Bool, document: Int) {
    pointSize = picture.pointSize
    url = picture.url
    background = picture.background
    profile = picture.profile
    self.tabID = tabID
    self.pictures = pictures
    self.inPlace = inPlace
    self.document = document
  }

  /// The picture's JPEG, read from `PagePictures` (nil once it has let it go).
  public var jpeg: Data? { pictures?.picture(for: tabID)?.jpeg }

  /// Of the page at `url` (the fragment aside): a navigation elsewhere ends the comeback.
  public func isOf(_ url: URL?) -> Bool {
    guard let url else { return false }
    return ComebackPicture.withoutFragment(url) == ComebackPicture.withoutFragment(self.url)
  }
}

/// Keeps a picture of each shown page fresh, and hands a freed page its last one when it comes back (`PageComeback`).
///
/// Chromium stops drawing a page the moment it's hidden (its view leaves the window) and a capture needs one more frame,
/// so the picture can't be taken as the page goes. It's taken while the page is shown instead, and only when it costs
/// nothing the person can feel (each capture is a copy request: Chromium draws that frame without its CALayer overlays):
/// - Only after something meaningful changed, once the page has settled for a second: a load or navigation finished
///   (its address, document, main content, load end), a scroll over the page ended, or the page was resized or zoomed;
///   and a page shown that has no picture yet. Not again while nothing changed since the last picture: a page that keeps
///   animating gets one per settle. No timer runs while the page sits still: a change arms one check (`arm`).
/// - Never while the page plays audio or video, shows protected video (EME, paused too), is in HTML fullscreen or picture
///   in picture, uses the camera, microphone or screen, nor while the person scrolls, types, clicks or drags anywhere in
///   the app (a second's quiet first). Never while it loads before its main content is in; while it loads after that,
///   only once its load has gone on 10 s.
/// - One capture at a time, at most one per page every 3 s.
/// The picture held when the page is hidden is its last. The engine draws, copies and encodes it off its UI thread
/// (`PagePictureCapturing`); kept compressed (`PagePictures`, within a budget), never for a private page, dropped when
/// the page closes.
///
/// When a freed page is shown again its picture shows if it's of the same address, was taken in the cookie jar the page
/// uses now and, for a page closed and reopened at its address (no patch 0009), taken at its top. Once the main content
/// of a document committed since the free is in, and the page has drawn two frames after it (`requestAnimationFrame`
/// twice: no capture), the picture hands over; a load error, a crash, a navigation away from the picture's address,
/// scrolling or clicking on the page, or 10 s end it at once. Hidden again first, or pictures switched off, it's
/// dropped. A workspace's profile or Incognito changing drops its pages' pictures, loaded or not.
@MainActor
public final class PageComebacks {
  public struct Timing: Sendable {
    /// Quiet this long after a change (and after the person's last scroll, key, click or drag) before a capture.
    public var settle: TimeInterval = 1.0
    /// At most one capture per page this often.
    public var minInterval: TimeInterval = 3.0
    /// A page still loading after its main content came in is captured once it has loaded this long.
    public var longLoad: TimeInterval = 10
    /// A comeback ends by itself after this long.
    public var handoverLimit: TimeInterval = 10
    /// The picture fades out over this (the design's 0.2 s), then it's dropped.
    public var fade: TimeInterval = 0.2
    /// A capture that hasn't come back in this long is given up (a hidden page draws nothing).
    public var captureTimeout: TimeInterval = 3
    /// JPEG quality (1–100).
    public var quality = 60
    public init() {}
  }

  /// What the captures cost so far (diagnostics, E2E).
  public struct Stats: Sendable, Equatable {
    public var captures = 0
    public var failed = 0
    public var bytes = 0
    public var totalMillis: Double = 0
    public var maxTotalMillis: Double = 0
    public var mainMillis: Double = 0
    public var maxMainMillis: Double = 0
    public var decodeMillis: Double = 0
    /// Checks that found a change but held the capture back (media, fullscreen, capture).
    public var heldBack = 0
    /// Captures not asked: Chromium still held the page's previous request.
    public var busy = 0
    /// Checks run (each armed by a change).
    public var checks = 0
    public var comebacks = 0
    public var handovers = 0
  }

  public let pictures: PagePictures
  public var timing = Timing()
  /// Off: no pictures are taken and freed pages come back as before.
  public var isEnabled = true {
    didSet {
      guard isEnabled != oldValue else { return }
      if isEnabled {
        for id in shown.keys { changed(id) }
      } else {
        // Nothing waits or shows any more: every comeback ends now (no limit timer would end it later).
        for (_, entry) in comebackTabs { if let tab = entry.tab, let comeback = tab.liveState.comeback { end(tab, comeback) } }
        comebackTabs.removeAll()
        disarm()
      }
    }
  }
  public private(set) var stats = Stats()

  /// What the person did (`noteInput`, from the app's event loop).
  public enum Input: Sendable { case scroll, key, pointer }
  /// The person's last scroll, key, click or drag anywhere in the app: captures wait for a second's quiet after it.
  public private(set) static var lastInputAt: TimeInterval = 0
  /// The person's first scroll, key, click or drag since launch (`TabRuntime`: pages load ahead only from then).
  public static var onFirstInput: (@MainActor () -> Void)?
  private static weak var current: PageComebacks?
  /// A scroll over a shown page counts as its change (it may have moved); keys and clicks only hold captures back (what
  /// they change shows up as a load, a navigation or a resize).
  public static func noteInput(_ input: Input = .key, at time: TimeInterval = ProcessInfo.processInfo.systemUptime,
                               window: NSWindow? = nil, location: NSPoint = .zero) {
    let first = lastInputAt == 0
    lastInputAt = time
    if first { onFirstInput?() }
    if input == .scroll { current?.scrolled(in: window, at: location, time: time) }
  }

  /// Monotonic seconds (tests set it).
  var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  /// A mouse button is held (a drag; tests set it).
  var mouseIsDown: () -> Bool = { NSEvent.pressedMouseButtons != 0 }
  /// Checks run on armed one-shot timers (tests call `check()` themselves).
  var usesTimer = true
  /// Runs the fade's end and a probe's second ask (tests set a `ManualScheduler`).
  var scheduler: any ShellScheduler = ClockScheduler()
  /// A page needs its view in a window for a picture (unit tests' pages have none).
  var needsWindow = true
  /// The page's window can draw it now: on screen, not covered all over, not minimized, on this Space (tests set it).
  /// A page that can't draw would make a capture wait for a frame that never comes.
  var canDraw: (NSView) -> Bool = { view in
    guard let window = view.window else { return false }
    return window.occlusionState.contains(.visible) && !window.isMiniaturized
  }

  private weak var runtime: TabRuntime?
  private var shown: [UUID: Shown] = [:]
  /// Per page while it has a browser: its last picture's look, and its own changes.
  private var pages: [UUID: PageState] = [:]
  private var comingSince: [UUID: TimeInterval] = [:]
  private var probing: Set<UUID> = []
  /// Pages with a comeback (waiting or showing).
  private var comebackTabs: [UUID: Shown] = [:]
  /// Captures under way (the keep-fresh ones wait for none; a comeback's own goes anyway).
  private var capturing = 0
  private var checkAt: TimeInterval?
  /// A check is armed (tests).
  var isArmed: Bool { checkAt != nil }
  private var checkTimer: Timer?
  private let log = Logger(subsystem: "com.dewbrowser.macos", category: "comeback")

  private final class Shown {
    weak var tab: BrowserTab?
    weak var view: NSView?
    var frameObserver: NSObjectProtocol?
    init(_ tab: BrowserTab) { self.tab = tab }
  }

  struct PageState: Equatable {
    /// The look the page's kept picture shows (set when a capture is kept).
    var pictureKey: Key?
    /// The look a capture failed for: not tried again until the page changes.
    var failedKey: Key?
    var lastCaptureAt: TimeInterval?
    var changedAt: TimeInterval = 0
    /// Scrolls over the page (a change of what it shows).
    var scrolls = 0
    /// The page's own count of scrolls that ended, last seen.
    var settles: Int?
  }

  init(runtime: TabRuntime, budget: Int = 16 << 20) {
    self.runtime = runtime
    pictures = PagePictures(budget: budget)
    Self.current = self
    pictures.onRemove = { [weak self] id in self?.pictureGone(id) }
    // A window that can draw again (uncovered, back on its Space, out of the Dock): its pages are looked at again.
    for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didDeminiaturizeNotification] {
      windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
        let window = note.object as? NSWindow
        MainActor.assumeIsolated { self?.windowChanged(window) }
      })
    }
  }

  private var windowObservers: [NSObjectProtocol] = []

  private func windowChanged(_ window: NSWindow?) {
    guard let window else { return }
    for (id, entry) in shown {
      guard let view = entry.tab.flatMap({ runtime?.browser(for: $0)?.view }), view.window === window else { continue }
      // Able to draw again: a capture that failed because it got covered mid-way is tried again.
      if canDraw(view) { pages[id]?.failedKey = nil }
      changed(id)
    }
  }

  // MARK: The runtime's hooks

  /// Which pages are on screen now (`TabRuntime.setVisibleTabs`).
  func visibleTabsChanged(_ tabs: [BrowserTab]) {
    let ids = Set(tabs.map(\.id))
    let hidden = shown.filter { !ids.contains($0.key) }
    shown = shown.filter { ids.contains($0.key) }
    for (id, entry) in hidden {
      if let observer = entry.frameObserver { NotificationCenter.default.removeObserver(observer) }
      guard let tab = entry.tab else { continue }
      // Hidden before its live page painted: the comeback is over (shown again, it's a plain switch).
      if let comeback = tab.liveState.comeback, comeback.phase != .waiting { end(tab, comeback) }
      // Changed since its picture (hidden within the settle second): the picture no longer shows where the page is.
      if let look = look(for: tab), look != pages[id]?.pictureKey { pictures.markStale(id) }
    }
    let now = now()
    for tab in tabs where shown[tab.id] == nil {
      shown[tab.id] = Shown(tab)
      pictures.touch(tab.id)
      if let comeback = tab.liveState.comeback, comeback.phase == .waiting, !dropIfItDoesntFit(comeback, tab) {
        comeback.phase = .coming
        comingSince[tab.id] = now
        stats.comebacks += 1
        arm(now + timing.handoverLimit)
        stateChanged(tab)
      }
      changed(tab.id)
    }
    if shown.isEmpty { disarm() }
  }

  /// `tab`'s hidden page was freed: in place (`TabRuntime.discard`), else its browser was closed (`free`). Its picture,
  /// when it fits, waits for the page to be shown again.
  func freed(_ tab: BrowserTab, inPlace: Bool) {
    pages[tab.id] = nil
    guard isEnabled, let runtime, !runtime.isPrivate(tab), let picture = pictures.picture(for: tab.id) else {
      tab.liveState.comeback = nil
      return
    }
    // Taken in another cookie jar than the page's now (its workspace moved profile, or it moved workspace): never shown.
    guard picture.profile?.isSameJar(as: runtime.expectedProfile(for: tab)) == true else {
      tab.liveState.comeback = nil
      pictures.remove(tab.id)
      return
    }
    // In place it comes back where it was: a stale picture would show where it was before, then jump.
    guard picture.isOf(tab.url), inPlace ? !picture.isStale : picture.atTop else {
      tab.liveState.comeback = nil
      return
    }
    tab.liveState.comeback = PageComeback(picture: picture, tabID: tab.id, pictures: pictures, inPlace: inPlace,
                                          document: tab.liveState.documentGeneration)
    comebackTabs[tab.id] = Shown(tab)
  }

  /// `tabs`' workspace changed profile or Incognito (`TabRuntime.workspaceProfileDidChange`; a deleted profile's
  /// workspaces move to another): their pictures, and comebacks waiting with them, go, loaded or not.
  func profileChanged(for tabs: [BrowserTab]) {
    for tab in tabs {
      pictures.remove(tab.id)
      pages[tab.id] = nil
      if let comeback = tab.liveState.comeback { end(tab, comeback) }
    }
  }

  /// `PagePictures` let `id`'s picture go (its budget, the page closed, a profile change): a comeback that hasn't shown it
  /// yet goes with it.
  private func pictureGone(_ id: UUID) {
    guard let tab = comebackTabs[id]?.tab, let comeback = tab.liveState.comeback, comeback.image == nil else { return }
    end(tab, comeback)
  }

  /// `tab`'s browser was closed (`TabRuntime.unload`: the page closed, archived, or freed, which `freed` follows):
  /// a waiting picture is the one of the page it had. Closed for good, its picture goes.
  func unloaded(_ tab: BrowserTab) {
    pages[tab.id] = nil
    if let comeback = tab.liveState.comeback { end(tab, comeback) }
    if tab.liveState.pendingDeletion { pictures.remove(tab.id) }
  }

  /// `tab`'s page state changed (`TabRuntime.apply`: its address, load, main content, zoom, media, fullscreen, capture,
  /// crash): a coming-back page may be live now; a shown page may be due a picture once it settles.
  func stateChanged(_ tab: BrowserTab) {
    if shown[tab.id] != nil {
      // Skip re-arming the capture timer when the page already has a picture matching its current look (e.g., subframe
      // loading <-> loaded flips on an already-loaded document like Speedometer).
      let unchanged = tab.liveState.comeback == nil && pages[tab.id]?.pictureKey != nil
        && pages[tab.id]?.pictureKey == look(for: tab) && pictures.hasPicture(for: tab.id)
      if !unchanged { changed(tab.id) }
    }
    guard let comeback = tab.liveState.comeback, !dropIfItDoesntFit(comeback, tab), comeback.phase == .coming else { return }
    let live = tab.liveState
    // A load error, a crash, or a card of its own (`trouble`: stuck, crashed, which wins): the live page takes over.
    if live.loadState.hasError || live.isCrashed || live.trouble != nil {
      handOver(tab)
    } else if live.mainContentLoadedAt != nil, live.documentGeneration != comeback.document, !probing.contains(tab.id),
              let handle = runtime?.browser(for: tab), let document = handle.state.documentURL,
              document.scheme?.lowercased() != "about" {
      // The main content of a document committed since the page was freed (a browser made to reopen it commits
      // about:blank first: not the page's). Once the page has drawn two frames after it, it takes over. No capture
      // here: its fresh picture comes later, by the usual rules.
      probing.insert(tab.id)
      let document = live.documentGeneration
      Task { @MainActor [weak self, weak tab, weak handle, weak comeback] in
        // A reload or navigation can end the wait with an error (its document went): that's no hand-over.
        // Only asks whether the page drew: let through on a page that runs without Dew (developer mode).
        let drawn = await DeveloperMode.$bypassesNoDewGate.withValue(true) { (try? await handle?.evaluateJavaScript(Self.twoFrames)) == "1" }
        guard let self, let tab, let comeback else { return }
        self.probing.remove(tab.id)
        guard tab.liveState.comeback === comeback, comeback.phase == .coming else { return }
        if drawn, let handle, self.runtime?.browser(for: tab) === handle, tab.liveState.documentGeneration == document {
          self.handOver(tab)
        } else if tab.liveState.documentGeneration != document {
          // Replaced meanwhile: wait for the new document's main content (its arrival is a state change too).
          self.stateChanged(tab)
        } else {
          // The same document and no answer (a dialog, a busy page): ask again shortly, within the 10 s limit.
          self.scheduler.schedule(after: .milliseconds(250)) { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.stateChanged(tab)
          }
        }
      }
    }
  }

  /// The comeback may show over `tab` now: of the page's address, taken in the cookie jar it uses now, not private.
  public func fits(_ comeback: PageComeback, _ tab: BrowserTab) -> Bool {
    guard let runtime, comeback.isOf(tab.url), !runtime.isPrivate(tab) else { return false }
    return comeback.profile?.isSameJar(as: runtime.expectedProfile(for: tab)) == true
  }

  /// Ends `comeback` if it doesn't fit `tab` now (a navigation away, another cookie jar: then its picture goes too).
  /// True when it did.
  private func dropIfItDoesntFit(_ comeback: PageComeback, _ tab: BrowserTab) -> Bool {
    guard !fits(comeback, tab) else { return false }
    let otherJar = comeback.isOf(tab.url)
    end(tab, comeback)
    if otherJar { pictures.remove(tab.id) }
    return true
  }

  /// Resolves once the page has drawn two frames (a hidden page draws none: the 10 s limit ends the wait).
  static let twoFrames = "new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => r(1))))"

  /// A scroll or click reached the page while its picture showed: the live page takes over now.
  public func pageTouched(_ tab: BrowserTab) {
    guard tab.liveState.comeback?.phase == .coming else { return }
    handOver(tab)
  }

  // MARK: Keeping pictures fresh

  /// What a picture shows: a capture is due only when one of these changed since the last.
  struct Key: Equatable {
    var url: URL?
    var document: Int
    var loading: Bool
    var contentIn: Bool
    var zoom: Double
    var scrolledFromTop: Bool
    var width: Int
    var height: Int
    var scrolls: Int
  }

  /// Something about shown page `id` may have changed now: checked once it has settled.
  private func changed(_ id: UUID) {
    guard isEnabled else { return }
    let now = now()
    pages[id, default: PageState()].changedAt = now
    arm(now + timing.settle)
  }

  /// A scroll event: over a shown page, that page changed.
  private func scrolled(in window: NSWindow?, at location: NSPoint, time: TimeInterval) {
    guard isEnabled, let window else { return }
    for (id, entry) in shown {
      guard let tab = entry.tab, let view = runtime?.browser(for: tab)?.view, view.window === window,
            view.bounds.contains(view.convert(location, from: nil)) else { continue }
      scrolledOver(id)
    }
  }

  /// The person scrolled over shown page `id`.
  func scrolledOver(_ id: UUID) {
    pages[id, default: PageState()].scrolls += 1
    changed(id)
  }

  /// The page reported a scroll that ended (`BrowserState.scrollSettles`, the renderer's own: the wheel, the scrollbar,
  /// the keyboard, a script): a change once it's new.
  func scrollSettled(_ tab: BrowserTab, count: Int) {
    guard shown[tab.id] != nil, pages[tab.id]?.settles != count else { return }
    pages[tab.id, default: PageState()].settles = count
    scrolledOver(tab.id)
  }

  /// The page's view changed size (a window resize, the sidebar, a split): it changed.
  private func observeFrame(of id: UUID, _ view: NSView) {
    guard let entry = shown[id], entry.view !== view else { return }
    if let observer = entry.frameObserver { NotificationCenter.default.removeObserver(observer) }
    entry.view = view
    entry.frameObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: nil) {
      [weak self] _ in MainActor.assumeIsolated { self?.changed(id) }
    }
  }

  /// The armed check: comebacks past their limit end; the first shown page that's due gets its picture; the next check
  /// is armed only for a change still settling.
  public func check() {
    checkAt = nil
    checkTimer?.invalidate()
    checkTimer = nil
    stats.checks += 1
    let now = now()
    var next: TimeInterval?
    for entry in shown.values {
      guard let tab = entry.tab, tab.liveState.comeback?.phase == .coming, let since = comingSince[tab.id] else { continue }
      if now - since >= timing.handoverLimit {
        log.info("comeback: the live page didn't paint in \(self.timing.handoverLimit, privacy: .public) s")
        handOver(tab)
      } else {
        next = min(next ?? .infinity, since + timing.handoverLimit)
      }
    }
    defer { arm(next) }
    // A capture under way re-arms the check when it's done.
    guard isEnabled, capturing == 0 else { return }
    let quietSince = max(Self.lastInputAt, mouseIsDown() ? now : 0)
    for (id, entry) in shown.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
      guard let tab = entry.tab, let handle = runtime?.browser(for: tab) else { continue }
      observeFrame(of: id, handle.view)
      guard let key = key(for: tab) else {
        // A private page (a workspace turned private): nothing of it is kept.
        if runtime?.isPrivate(tab) == true { pictures.remove(id) }
        continue
      }
      var page = pages[id, default: PageState()]
      guard key != page.pictureKey || !pictures.hasPicture(for: id), key != page.failedKey else { continue }
      if isBusy(tab, handle.state) {
        // Its media stopping, or fullscreen or capture ending, is a state change: checked again then.
        stats.heldBack += 1
        continue
      }
      if key.loading {
        // Before its main content: its coming in is a change. After it: once the load has gone on `longLoad`.
        guard key.contentIn, let contentAt = tab.liveState.mainContentLoadedAt else { continue }
        let loaded = Date().timeIntervalSince(contentAt)
        if loaded < timing.longLoad {
          next = min(next ?? .infinity, now + timing.longLoad - loaded)
          continue
        }
      }
      let readyAt = max(page.changedAt + timing.settle, quietSince + timing.settle,
                        (page.lastCaptureAt ?? -.infinity) + timing.minInterval)
      if readyAt > now {
        next = min(next ?? .infinity, readyAt)
        continue
      }
      page.lastCaptureAt = now
      page.failedKey = nil
      pages[id] = page
      capture(tab) { [weak self] outcome in
        guard let self else { return }
        switch outcome {
        case .kept:
          // The picture shows this look.
          self.pages[id]?.pictureKey = key
        case .failed:
          // It didn't draw in time: not again until the page changes.
          self.pages[id]?.failedKey = key
        case .busy:
          // Chromium still holds this page's previous request (it lets go within its 20 s): this look is still due,
          // asked again once the minimum interval has passed.
          self.arm(self.now() + self.timing.minInterval)
        }
        // Others may be due: look again.
        if !self.shown.isEmpty { self.arm(self.now()) }
      }
      return
    }
  }

  /// Playing audio or video, showing protected video (EME, paused too: a capture makes it blink on screen), in HTML
  /// fullscreen or picture in picture, using the camera, microphone or screen: no capture then.
  private func isBusy(_ tab: BrowserTab, _ state: BrowserState) -> Bool {
    let live = tab.liveState
    return live.isAudible || state.isAudible || live.hasVideo || state.hasVideo || state.hasProtectedVideo
      || live.isInPictureInPicture || live.isFullscreen || state.isFullscreen || live.inFullscreenWindow || state.isCapturingCamera
      || state.isCapturingMicrophone || state.isCapturingScreen
  }

  /// The page's look now, if it can have a picture: shown in a pane (not a mini-window or its HTML fullscreen window), not
  /// private, loaded (not freed, crashed, an error), not coming back, an http(s) or file page in a window. A pinned page
  /// has one too: its tile's preview card shows it, as a normal page row's does.
  private func key(for tab: BrowserTab) -> Key? {
    guard let runtime, let handle = runtime.browser(for: tab), handle is PagePictureCapturing, !runtime.isPrivate(tab) else { return nil }
    let live = tab.liveState
    guard live.miniWindowID == nil, !live.inFullscreenWindow, !live.isDiscarded, !live.isCrashed, !live.loadState.hasError,
          live.comeback == nil, let scheme = tab.url?.scheme?.lowercased(), ["http", "https", "file"].contains(scheme),
          canDraw(handle.view) || !needsWindow else { return nil }
    return look(for: tab)
  }

  /// What the page shows now (its address, document, load, zoom, size, scroll), shown or not.
  private func look(for tab: BrowserTab) -> Key? {
    guard let handle = runtime?.browser(for: tab) else { return nil }
    let live = tab.liveState
    let size = handle.view.bounds.size
    guard size.width >= 1, size.height >= 1 else { return nil }
    let state = handle.state
    return Key(url: tab.url, document: live.documentGeneration, loading: live.isLoading && !live.hasCompletedLoad, contentIn: live.mainContentLoadedAt != nil,
               zoom: state.zoomLevel, scrolledFromTop: state.pageScrolledFromTop, width: Int(size.width.rounded()),
               height: Int(size.height.rounded()), scrolls: pages[tab.id]?.scrolls ?? 0)
  }

  /// How a capture ended.
  enum Outcome { case kept, busy, failed }

  /// Takes `tab`'s picture now and keeps it if it's still of the same page.
  private func capture(_ tab: BrowserTab, done: @escaping @MainActor (Outcome) -> Void) {
    guard isEnabled, let runtime, let handle = runtime.browser(for: tab), let capturer = handle as? PagePictureCapturing,
          !runtime.isPrivate(tab), let url = tab.url else {
      done(.failed)
      return
    }
    let profile = handle.profile
    let pointSize = handle.view.bounds.size
    let state = handle.state
    let document = tab.liveState.documentGeneration
    let atTop = !state.pageScrolledFromTop
    // What's at the page's edge: its own background, else the default canvas it shows (white, or dark for a dark page).
    let background = state.pageBackgroundColor
    capturing += 1
    let timing = timing
    Task { @MainActor [weak self, weak tab, weak handle] in
      let result = await capturer.capturePicture(quality: timing.quality, timeout: timing.captureTimeout)
      guard let self else { return }
      self.capturing -= 1
      if case .busy = result {
        // Chromium still holds this page's previous request: nothing was asked, nothing failed.
        self.stats.busy += 1
        done(.busy)
        return
      }
      guard let tab, let handle, let capture = result.capture else {
        self.stats.failed += 1
        done(.failed)
        return
      }
      self.stats.captures += 1
      self.stats.bytes += capture.jpeg.count
      self.stats.totalMillis += capture.totalMillis
      self.stats.maxTotalMillis = max(self.stats.maxTotalMillis, capture.totalMillis)
      self.stats.mainMillis += capture.mainMillis
      self.stats.maxMainMillis = max(self.stats.maxMainMillis, capture.mainMillis)
      self.stats.decodeMillis += capture.decodeMillis
      // Still the same page, in the same browser, not private now: kept.
      guard self.isEnabled, self.runtime?.browser(for: tab) === handle,
            tab.url.map(ComebackPicture.withoutFragment) == ComebackPicture.withoutFragment(url),
            tab.liveState.documentGeneration == document, self.runtime?.isPrivate(tab) == false else {
        done(.failed)
        return
      }
      self.pictures.store(ComebackPicture(jpeg: capture.jpeg, pixelSize: capture.pixelSize, pointSize: pointSize, url: url,
                                      atTop: atTop, background: background, profile: profile),
                          for: tab.id, isPrivate: false)
      done(.kept)
    }
  }

  // MARK: Ending a comeback

  private func handOver(_ tab: BrowserTab) {
    guard let comeback = tab.liveState.comeback, comeback.phase == .coming else { return }
    comeback.phase = .live
    stats.handovers += 1
    comingSince[tab.id] = nil
    scheduler.schedule(after: .seconds(timing.fade + 0.05)) { [weak self, weak tab, weak comeback] in
      guard let tab, let comeback, tab.liveState.comeback === comeback else { return }
      self?.end(tab, comeback)
    }
  }

  private func end(_ tab: BrowserTab, _ comeback: PageComeback) {
    comingSince[tab.id] = nil
    probing.remove(tab.id)
    comebackTabs[tab.id] = nil
    if tab.liveState.comeback === comeback { tab.liveState.comeback = nil }
    // Shown: a load that settled while the picture showed gets its fresh picture (no capture ran meanwhile).
    if shown[tab.id] != nil { changed(tab.id) }
  }

  // MARK: The one check armed

  /// Arms the check for `time` (an earlier one already armed stands).
  private func arm(_ time: TimeInterval?) {
    guard let time, time.isFinite else { return }
    if let at = checkAt, at <= time + 0.01 { return }
    checkTimer?.invalidate()
    checkAt = time
    guard usesTimer else { return }
    let timer = Timer(timeInterval: max(0.01, time - now()), repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.check() }
    }
    timer.tolerance = 0.1
    RunLoop.main.add(timer, forMode: .common)
    checkTimer = timer
  }

  private func disarm() {
    checkTimer?.invalidate()
    checkTimer = nil
    checkAt = nil
  }
}
