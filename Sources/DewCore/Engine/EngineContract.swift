import AppKit

// MARK: - Engine contract
//
// The UI layer talks to the web engine exclusively through these protocols.
// `DewEngine` (CEF/Chromium) and `MockBrowserEngine` both implement them.
// Everything is main-actor isolated: engine callbacks are delivered on the main thread.
//
// Contract v2 notes:
// - `BrowserHandle.view` may be moved to ANY NSWindow/superview (mini-window, popup modal, split pane);
//   the engine re-syncs Chromium (frame, Space, backing scale) itself. Visibility comes only from `setVisible`.
// - `BrowserID.rawValue` is the engine's browser identifier (CefBrowser::GetIdentifier()). It is NOT the extension
//   API tabId: Chrome identifies tabs by SessionID (e.g. 1850559455, measured on CEF 154). Extension actions reach
//   the app as handles (didCreateUnparentedBrowser, requestsActivation, browserDidClose, openAction's target), so
//   the app never needs raw extension tab ids. It changes if a page is discarded and recreated, so the app maps its
//   own BrowserTab UUIDs to BrowserIDs.
// - `didOpenChild` is delivered on the next main-actor turn after `willOpen` returned `.allow`.
// - `state.url` is the committed (visible) URL.

public struct BrowserID: Hashable, Sendable, CustomStringConvertible {
  public let rawValue: Int
  public init(_ rawValue: Int) { self.rawValue = rawValue }
  public var description: String { "browser#\(rawValue)" }
}

/// sRGB color value that is Sendable (NSColor is not).
public struct RGBA: Hashable, Sendable, Codable {
  public var r: Double, g: Double, b: Double, a: Double
  public init(r: Double, g: Double, b: Double, a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }
  public var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

/// Which Chromium profile (cookie jar, storage, extensions) a browser belongs to.
public enum ProfileKind: Hashable, Sendable {
  /// Default persistent profile shared by all normal workspaces. Extensions are installed here.
  case shared
  /// Separate persistent profile (workspace with "separate cookies"), keyed by a stable id (the workspace id). Its
  /// extensions are copies of the shared profile's, with their own data.
  case isolated(id: String)
  /// Off-the-record context of its own, keyed by an id (a private workspace's page: its tab id). Nothing is written to
  /// disk and two ids never share cookies or storage.
  /// Pages it opens (popups, `window.open`, new tabs) stay in it; it is released when its last browser closes. It is
  /// an off-the-record child of its workspace's profile, as Chrome's incognito is of a Chrome profile: `parent` is that
  /// profile's isolated id, nil for the shared one. The parent's extensions run in it (those allowed in incognito).
  /// An engine without Chromium patch 0010 makes every private page a child of the shared profile.
  case incognito(id: String, parent: String? = nil)

  public var isIncognito: Bool {
    if case .incognito = self { return true }
    return false
  }

  /// Same cookie jar as far as a workspace is concerned: the same persistent profile, or both off the record of the
  /// same profile (a private page and the popups it opened share one context; a page's workspace can't tell them
  /// apart). A page whose browser isn't `isSameJar` as its workspace's profile is recreated there (its Profile or
  /// Incognito changed, or a private workspace moved to another profile).
  public func isSameJar(as other: ProfileKind) -> Bool {
    switch (self, other) {
    case (.shared, .shared): return true
    case (.isolated(let a), .isolated(let b)): return a == b
    case (.incognito(_, let a), .incognito(_, let b)): return a == b
    default: return false
    }
  }
}

public struct BrowserConfig: Sendable {
  public var initialURL: URL?
  public var profile: ProfileKind
  /// Create the underlying browser hidden (background tab restore).
  public var startsHidden: Bool
  /// Make the engine's browser in the turn after the first commit that shows its view (at the latest 0.25 s after the ask), not
  /// at once: the handle (its view, `load`) is there at once, the page from then. For a page whose
  /// first frame should not wait on making a browser (Peek: its card opens a turn sooner).
  public var createsAfterCommit: Bool
  /// Which engine makes the page (`RoutingEngine`): Chromium, or a WebKit page (WebKit routing). Engines that aren't a
  /// `RoutingEngine` make every page themselves.
  public var engine: PageEngine
  /// Hold off creating the Chromium browser until the caller invokes `load(_:)` (after wiring `delegate`), so the first
  /// navigation goes straight to the target URL without an intermediate `about:blank` load or pre-delegate callbacks.
  public var deferCreationUntilLoad: Bool
  /// Preferred initial viewport size (points) for the new browser before its view is attached to a pane, avoiding an
  /// immediate 1280x800 -> pane-size resize and relayout on attach. `.zero` lets the engine pick its default.
  public var initialSize: CGSize
  /// When true and `initialURL == nil`, create the browser with an empty URL (`chrome://ignore/` in CEF) so zero
  /// initial `about:blank` navigation commits and the first `load(_:)` becomes history entry #0 (`canGoBack == false`).
  public var emptySpare: Bool
  public init(initialURL: URL?, profile: ProfileKind = .shared, startsHidden: Bool = false,
              createsAfterCommit: Bool = false, engine: PageEngine = .chromium, deferCreationUntilLoad: Bool = false,
              initialSize: CGSize = .zero, emptySpare: Bool = false) {
    self.initialURL = initialURL
    self.profile = profile
    self.startsHidden = startsHidden
    self.createsAfterCommit = createsAfterCommit
    self.engine = engine
    self.deferCreationUntilLoad = deferCreationUntilLoad
    self.initialSize = initialSize
    self.emptySpare = emptySpare
  }
}

public struct LoadError: Hashable, Sendable {
  public var code: Int            // Chromium net error code (e.g. -105 NAME_NOT_RESOLVED)
  public var description: String  // e.g. "ERR_NAME_NOT_RESOLVED"
  public var failedURL: URL?
  /// The failed request was a form sent with POST: loading it again would send the form again (`ErrorAutoRetry` never
  /// does).
  public var isPost: Bool
  public init(code: Int, description: String, failedURL: URL?, isPost: Bool = false) {
    self.code = code; self.description = description; self.failedURL = failedURL; self.isPost = isPost
  }
}

/// An accepted top measurement (`BrowserState.topEdgeSample`).
public struct TopEdgeSample: Equatable, Sendable {
  /// Bumped by every accepted measurement.
  public var serial: Int
  /// The main frame's committed URL at the capture (same-document navigations included); nil if it changed meanwhile.
  public var pageURL: URL?
  /// The page's colors when it was accepted.
  public var colors: PageColors

  public init(serial: Int, pageURL: URL?, colors: PageColors) {
    self.serial = serial
    self.pageURL = pageURL
    self.colors = colors
  }
}

/// What's under the top bar while the page is scrolled from its top (`BrowserState.pageUnderBar`), read from the page's
/// layout as it moves, never from its pixels.
public enum PageUnderBar: Equatable, Sendable {
  /// What was under the bar at the page's top is there again (a header still in view, a sticky one): the top's look.
  case top
  /// The color of the page's backgrounds there.
  case color(RGBA)
}

/// Where a page is: what it shows, the document it has committed, and where a navigation that's started is going
/// (`BrowserState`'s fields of those names).
public struct BrowserAddresses: Equatable, Sendable {
  public var url: URL?
  public var document: URL?
  public var pending: URL?
  public init(url: URL?, document: URL?, pending: URL?) { self.url = url; self.document = document; self.pending = pending }
}

/// Snapshot of page state. `BrowserHandleDelegate.browserDidUpdateState` reports which fields changed.
public struct BrowserState: Equatable, Sendable {
  public var url: URL?
  public var title: String = ""
  /// The page URL that was current when the engine last delivered `title` (nil until a title arrives for the current
  /// document). Lets consumers ignore a previous route's title when a title change and a `pushState` URL change are
  /// coalesced into one notification.
  public var titleURL: URL?
  public var isLoading: Bool = false
  /// 0...1 load progress.
  public var progress: Double = 0
  public var canGoBack: Bool = false
  public var canGoForward: Bool = false
  public var faviconURL: URL?
  public var isAudible: Bool = false
  public var isMuted: Bool = false
  /// HTML fullscreen (element.requestFullscreen).
  public var isFullscreen: Bool = false
  /// The engine shows the page's fullscreen in a window of its own (WebKit's, in its own Space): the shell presents no
  /// window for it, and the page counts as shown there. Still true while that window takes the page back (`isFullscreen`
  /// is false by then). Told with `.fullscreen`.
  public var isInOwnFullscreenWindow: Bool = false
  /// `<meta name="theme-color">` if present.
  public var themeColor: RGBA?
  /// Sampled color of the top rows of the rendered page ("Magic" theme input); nil when the strip isn't uniform.
  public var pageTopColor: RGBA?
  /// The same capture measured column by column (the unified top bar's band continues it); nil until measured and when
  /// the strip wasn't measurable.
  public var pageTopEdge: PageTopEdge?
  /// A painted top-color capture of the current document has been analyzed (a nil `pageTopColor` / `pageTopEdge` then
  /// means "not uniform / not smooth" rather than "not sampled yet").
  public var topEdgeSampled: Bool = false
  /// The sampled top showed only the window's default background while the page was loading (it cleared its own and
  /// hasn't painted yet): the top bar's band keeps its look until a capture once loaded.
  public var topEdgeIsProvisional: Bool = false
  /// The committed main document's URL, from its load start (`url` can already show a pending navigation).
  public var documentURL: URL?
  /// The last accepted top measurement: which page it was captured on and the page's colors then (the look remembered
  /// for that page). Color reports from the page don't change it.
  public var topEdgeSample: TopEdgeSample?
  /// The page is scrolled away from its top. The page's top color is the top of the document (as in WebKit):
  /// it isn't sampled meanwhile, and the colors sampled at the top stay (Magic's).
  public var pageScrolledFromTop: Bool = false
  /// Scrolls of the page that ended (the renderer's own: wheel, scrollbar, keyboard or script, of a scroller that moves
  /// the page's top), counted: a freed page's picture is taken again after one (`PageComebacks`).
  public var scrollSettles: Int = 0
  /// Scrolled from the top: what's under the top bar now (the band follows it); nil when it can't be told (an image, a
  /// gradient), or at the top.
  public var pageUnderBar: PageUnderBar?
  /// The page's background (body / root, else the default canvas color): the Magic
  /// fallback after the sampled top and the theme color.
  public var pageBackgroundColor: RGBA?
  /// `pageBackgroundColor` is the default canvas (the page sets no background): the top bar's band never takes it (it
  /// shows while a page loads, then the page's real top replaces it: a flash).
  public var pageBackgroundIsDefault: Bool = false
  /// Chromium zoom level (0 == 100%, each step ≈ 20%).
  public var zoomLevel: Double = 0
  public var pageWidthFitFactor: Double?
  public var isCrashed: Bool = false
  /// Developer mode's "Run this page without Dew" (`BrowserHandle.setRunsWithoutDew`): the page's documents get none of
  /// Dew's page scripts, in any frame, until it closes or goes to another site. Told with `.developer`.
  public var runsWithoutDew: Bool = false
  /// The site it holds for (registrable domain), nil while off.
  public var runsWithoutDewSite: String?
  /// The page was freed in place (`BrowserHandle.discard`) and hasn't started loading again: no document, its history
  /// kept.
  public var isDiscarded: Bool = false
  public var lastError: LoadError?
  /// When the main frame's current document reached DOMContentLoaded (its HTML is parsed: the main content is in), at the
  /// latest its full load; nil before, after a failed load, and from the next document's commit until it gets there.
  /// Additive: `isLoading` / `progress` keep their meaning (the page can go on loading long after).
  public var mainContentLoadedAt: Date?
  /// A main-frame navigation started and nothing has committed (nor failed, nor been aborted, nor stopped) since: when it started (its
  /// redirects keep the time). nil otherwise.
  public var navigationPendingSince: Date?
  /// Where that pending navigation is going (after its redirects so far); nil when none is pending. Read when needed
  /// ("Still waiting for <host>…", `SlowPage`): a redirect changes it without a notification.
  public var pendingNavigationURL: URL?
  /// Main-frame loads that failed so far (not ERR_ABORTED), counted: a failure reported in the same coalesced
  /// notification as its start still shows as a new one (`ErrorAutoRetry`).
  public var loadFailureCount = 0
  public var hasVideo: Bool = false
  /// A video with media keys (EME / Widevine), playing or paused: the page isn't captured then (a capture makes protected
  /// video blink on screen). Told with `.media`.
  public var hasProtectedVideo: Bool = false
  public var isInPictureInPicture: Bool = false
  /// A video in the page is playing now (its frames are being drawn), told with `.media` only as one starts or stops:
  /// a mini-window over it draws its glass on the desktop picture meanwhile (`MiniWindowVideoGlass`). Chromium's only.
  public var isPlayingVideo: Bool = false
  /// The page's media session, nil when it has none (`PageMediaSession`). Told with `.mediaSession`.
  public var mediaSession: PageMediaSession?
  public var isSecure: Bool = false
  /// An editable element (input/textarea/contenteditable) in the page has keyboard focus.
  /// Drives the shortcut pipeline (single-key shortcuts are suppressed while typing).
  public var isEditableFocused: Bool = false
  /// The page's focus is a video or audio element, or a player holding one (YouTube's): the plain keys are its (Space
  /// and ↑ ↓ play / pause and change the volume). Told with `.focus`.
  public var isMediaFocused: Bool = false
  /// Media capture in use (also exempts the tab from suspension).
  public var isCapturingCamera: Bool = false
  public var isCapturingMicrophone: Bool = false
  public var isCapturingScreen: Bool = false
  /// The screen share this page runs (getDisplayMedia answered with a source the person picked), nil for none. Told with
  /// `.capture`.
  public var screenShare: ScreenShareState?
  /// MIME type of the main document (e.g. "application/pdf").
  public var contentMIMEType: String?
  /// The committed document hasn't drawn yet: a WebKit page's view stays hidden (its color shows) until it has, so an
  /// engine switch keeps the old page on screen until then. Told with `.content`. Chromium pages draw with their commit.
  public var awaitsFirstDraw: Bool = false
  /// Preferred content size reported by the page when auto-resize is on (extension action popups opened with
  /// `openAction(.hosted)`, clamped by Chromium to 25×25…800×600), or the size of an extension's popup window
  /// (`chrome.windows.create` / `update` width and height, without Chrome's title bar); nil otherwise.
  public var preferredContentSize: CGSize?
  public init() {}

  public struct Fields: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let url = Fields(rawValue: 1 << 0)
    public static let title = Fields(rawValue: 1 << 1)
    public static let loading = Fields(rawValue: 1 << 2)   // isLoading / progress / lastError
    public static let navigation = Fields(rawValue: 1 << 3) // canGoBack / canGoForward
    public static let favicon = Fields(rawValue: 1 << 4)
    public static let audio = Fields(rawValue: 1 << 5)
    public static let fullscreen = Fields(rawValue: 1 << 6)
    public static let colors = Fields(rawValue: 1 << 7)     // themeColor / pageTopColor / pageTopEdge / topEdgeSampled / pageBackgroundColor
    public static let zoom = Fields(rawValue: 1 << 8)
    public static let crash = Fields(rawValue: 1 << 9)
    public static let media = Fields(rawValue: 1 << 10)     // hasVideo / hasProtectedVideo / isInPictureInPicture / isPlayingVideo
    public static let focus = Fields(rawValue: 1 << 11)     // isEditableFocused / isMediaFocused
    public static let capture = Fields(rawValue: 1 << 12)   // isCapturingCamera/Microphone/Screen
    public static let preferredSize = Fields(rawValue: 1 << 13)  // preferredContentSize
    public static let content = Fields(rawValue: 1 << 14)   // mainContentLoadedAt / navigationPendingSince
    public static let discard = Fields(rawValue: 1 << 15)   // isDiscarded
    public static let scroll = Fields(rawValue: 1 << 16)    // scrollSettles
    public static let mediaSession = Fields(rawValue: 1 << 17)  // mediaSession
    public static let developer = Fields(rawValue: 1 << 18)  // runsWithoutDew / runsWithoutDewSite
    public static let all = Fields(rawValue: ~0)
  }
}

/// What a page is playing, for the sidebar's player card: sound the person could hear started in the page (a muted
/// autoplaying video or a sound under 5 s never starts one) and that media hasn't ended or left. It stays through a
/// pause. Of a page's frames, the one playing now, else the one that played last.
public struct PageMediaSession: Equatable, Sendable {
  public var isPlaying: Bool
  /// What the page told `navigator.mediaSession`; "" when it told nothing (the card shows the page's title).
  public var title: String
  public var artist: String
  /// The page took a handler for the next / previous track: the only way to ask for one.
  public var canGoNext: Bool
  public var canGoPrevious: Bool
  /// It's a video of the page (not of a frame in it) that may go to Picture in Picture
  /// (`BrowserHandle.togglePictureInPicture` finds it): the card offers that.
  public var hasVideo: Bool
  public init(isPlaying: Bool, title: String = "", artist: String = "", canGoNext: Bool = false, canGoPrevious: Bool = false,
              hasVideo: Bool = false) {
    self.isPlaying = isPlaying; self.title = title; self.artist = artist
    self.canGoNext = canGoNext; self.canGoPrevious = canGoPrevious; self.hasVideo = hasVideo
  }
}

/// A button of the player card, asked of the page's media session (`BrowserHandle.mediaControl`).
public enum MediaControlAction: String, Sendable, CaseIterable { case play, pause, next, previous }

/// How a page asked for new content to be shown (mirrors Chromium WindowOpenDisposition).
public enum OpenDisposition: Sendable, Equatable {
  case currentTab
  case newForegroundTab   // target=_blank, cmd+shift+click
  case newBackgroundTab   // cmd+click / middle click
  case newPopup           // window.open with features (auth popups, PiP-ish windows)
  case newWindow          // shift+click, window.open without features in some cases
  case newPictureInPicture // documentPictureInPicture.requestWindow()
  case saveToDisk         // ⌥-click / download attribute
  case offTheRecord
  case other

  /// Where a link clicked with `modifiers` (or the middle button) opens, as Chromium decides it on a Mac
  /// (`DispositionFromClick`): ⌘ or the middle button a page behind (⇧ too: in front), ⇧ alone the other pane, ⌘⌥
  /// Chromium 158's split view (`.newWindow`; Dew shows it in Peek, `TabRuntime.opensInPeek`). Nil: the page itself (a
  /// plain click; ⌥ alone, Chromium's download; ⌃, a right-click on a Mac). For an engine that leaves modifier clicks
  /// to the app (WebKit).
  public static func forLinkClick(modifiers: NSEvent.ModifierFlags, middleButton: Bool) -> OpenDisposition? {
    let shift = modifiers.contains(.shift)
    if middleButton || modifiers.contains(.command) {
      if !middleButton, !shift, modifiers.contains(.option) { return .newWindow }
      return shift ? .newForegroundTab : .newBackgroundTab
    }
    return shift ? .newWindow : nil
  }
}

public struct PopupFeatures: Sendable, Equatable {
  public var x: Int?, y: Int?, width: Int?, height: Int?
  public var isPopup: Bool
  public init(x: Int? = nil, y: Int? = nil, width: Int? = nil, height: Int? = nil, isPopup: Bool = false) {
    self.x = x; self.y = y; self.width = width; self.height = height; self.isPopup = isPopup
  }
}

public enum PermissionKind: String, Sendable, CaseIterable {
  case camera, microphone, screenCapture, geolocation, notifications, clipboard, midi, idleDetection
  case multipleDownloads, storageAccess, localFonts, windowManagement, protocolHandler, localNetwork, loopbackNetwork
  case sensors, other
}

public enum PermissionDecision: Sendable { case allow, deny, dismiss }

/// A pending permission prompt. The app must call `respond` exactly once.
@MainActor public protocol PermissionRequest: AnyObject {
  var origin: URL? { get }
  var kinds: Set<PermissionKind> { get }
  /// An Allow without `remember` lasts this visit only (Chrome's "Allow this time": location). False: Chrome can't grant
  /// a kind of it once (notifications, clipboard) or the engine can't, and an Allow is kept for the site.
  var canAllowOnce: Bool { get }
  /// The page that asks (its main frame), when it isn't the requesting origin's: a frame's storage access names the site
  /// it's on.
  var pageURL: URL? { get }
  func respond(_ decision: PermissionDecision, remember: Bool)
  /// Dew's own no to a question nobody saw (a page no window shows): `respond(.dismiss, remember: false)`, except that
  /// it never adds to the site's count of turned-down asks (Chromium blocks a site's asks of a kind for 7 days after
  /// three), so the site still asks the person later.
  func dismissUnseen()
  /// Set by whoever shows the question: called when the engine closed it before it was answered (the asking frame went
  /// away or navigated; Chromium's `OnDismissPermissionPrompt`). Answering it does nothing then; it's taken down.
  var onClose: (@MainActor () -> Void)? { get set }
}

public extension PermissionRequest {
  var canAllowOnce: Bool { false }
  /// An engine that never closes its questions by itself (WebKit's, a test's own).
  var onClose: (@MainActor () -> Void)? {
    get { nil }
    set {}
  }
  /// No count to keep apart (WebKit, mocks): a plain dismissal.
  func dismissUnseen() { respond(.dismiss, remember: false) }
  var pageURL: URL? { nil }
}

public struct FindResult: Sendable, Equatable {
  public var matchCount: Int
  public var activeMatchOrdinal: Int
  public var isFinal: Bool
  public init(matchCount: Int, activeMatchOrdinal: Int, isFinal: Bool) {
    self.matchCount = matchCount; self.activeMatchOrdinal = activeMatchOrdinal; self.isFinal = isFinal
  }
}

public struct NavigationEntry: Sendable, Equatable, Identifiable {
  public var id: Int { offset }
  public var offset: Int          // relative to current (-1 = back one)
  public var url: URL?
  public var title: String
  public init(offset: Int, url: URL?, title: String) { self.offset = offset; self.url = url; self.title = title }
}

public enum DownloadState: Sendable, Equatable { case inProgress, paused, completed, cancelled, failed(String) }

/// Safe Browsing's verdict on a download: a flagged file stays in progress until it's kept (`keepDangerous()`) or
/// deleted (`cancel()`).
public enum DownloadDanger: Sendable, Equatable { case none, dangerous, uncommon }

@MainActor public protocol DownloadItem: AnyObject {
  var id: Int { get }
  var url: URL? { get }
  var suggestedFilename: String { get }
  var destination: URL? { get }
  var receivedBytes: Int64 { get }
  var totalBytes: Int64 { get }   // -1 when unknown
  var state: DownloadState { get }
  var mimeType: String { get }
  /// Browser that started the download (e.g. to close a blank tab that turned into a download).
  var originatingBrowser: BrowserID? { get }
  var danger: DownloadDanger { get }
  func cancel()
  func pause()
  func resume()
  /// Keeps a flagged download; false if there was nothing to keep.
  @discardableResult func keepDangerous() -> Bool
}

public enum JSDialogKind: Sendable { case alert, confirm, prompt, beforeUnload }

/// A page whose renderer stopped answering: no answer 15 s after a person's click or key press for it (the engine's own
/// watch; Chromium's hang monitor too, when it reports). The app asks the person; Chrome's own "Page unresponsive"
/// dialog never shows.
@MainActor public protocol UnresponsivePageRequest: AnyObject {
  /// Keep waiting: if the page is still stuck after the engine's hang delay, it asks again (a new request).
  func wait()
  /// Ends the page's renderer (`renderProcessTerminated` follows); pages sharing that renderer go with it. Works after
  /// `wait()` too, until the page answers.
  func terminate()
}

/// `BrowserHandleDelegate.browser(_:renderProcessTerminated:)` reasons that aren't crashes.
public enum RenderTermination {
  /// Dew ended a stuck page's renderer (its card's Reload, `UnresponsivePageRequest.terminate`), or the person ended it
  /// (Task Manager's End process, `BrowserEngine.endRendererProcess`): every page in that renderer (pages of one site can
  /// share one) hears this, and none of them crashed.
  public static let endedStuck = "ended-stuck"
}

/// The page's last picture the engine took (small: it's shown behind frost), and the address it showed then.
public struct PagePicture {
  public let image: CGImage
  public let url: URL?
  public init(image: CGImage, url: URL?) {
    self.image = image
    self.url = url
  }
}

@MainActor public protocol JSDialogRequest: AnyObject {
  var kind: JSDialogKind { get }
  var origin: URL? { get }
  var message: String { get }
  var defaultPrompt: String { get }
  /// A `.beforeUnload` question asked for a reload of the page, rather than leaving it.
  var isReload: Bool { get }
  /// Set by whoever shows the dialog: called when the engine ended it before it was answered (the page went to another
  /// site or closed; CEF's `OnResetDialogState`). It was answered "cancel"; the dialog is taken down.
  var onEngineCancel: (@MainActor () -> Void)? { get set }
  func respond(accept: Bool, text: String?)
}

public struct ContextMenuContext: Sendable, Equatable {
  public var linkURL: URL?
  public var imageURL: URL?
  public var selectionText: String?
  public var isEditable: Bool
  public var pageURL: URL?
  /// Where the menu was opened: the page view's points from its top-left (nil when the engine doesn't say).
  public var point: CGPoint?
  public init(linkURL: URL? = nil, imageURL: URL? = nil, selectionText: String? = nil, isEditable: Bool = false, pageURL: URL? = nil,
              point: CGPoint? = nil) {
    self.linkURL = linkURL; self.imageURL = imageURL; self.selectionText = selectionText; self.isEditable = isEditable; self.pageURL = pageURL
    self.point = point
  }
}

/// App-provided context menu items appended to the engine's default menu. An empty `id` is a separator.
public struct ContextMenuAction: Sendable, Identifiable {
  /// Where the engine puts the item in its menu.
  public enum Placement: Sendable, Equatable {
    /// In Dew's own group at the top of the menu.
    case top
    /// With the selection's items, where Chrome puts its "Search <engine> for" item: after Copy, or after Select All
    /// in a field (WebKit: in place of its own "Search With <engine>").
    case selection
  }

  public var id: String
  public var title: String
  public var placement: Placement
  public init(id: String, title: String, placement: Placement = .top) { self.id = id; self.title = title; self.placement = placement }

  public static let separator = ContextMenuAction(id: "", title: "")
  public var isSeparator: Bool { id.isEmpty }
}

// MARK: Navigation policy

public struct NavigationRequest: Sendable, Equatable {
  public var url: URL
  public var isMainFrame: Bool
  public var userGesture: Bool
  public var isRedirect: Bool
  /// Chromium page transition core type name ("link", "typed", "reload", "form_submit", "auto_bookmark", …).
  public var transition: String
  /// The request's method, uppercase ("GET", "POST", "HEAD", "PUT"…), and whether it carries a body: only a main-frame
  /// GET without a body may be loaded again in another engine by its URL (`EngineRouter`, WebKit routing).
  public var method: String
  public var hasBody: Bool
  /// A history step (Back, Forward, a history menu's entry) to an entry of the page's own history.
  public var isBackForward: Bool
  public init(url: URL, isMainFrame: Bool, userGesture: Bool, isRedirect: Bool, transition: String, method: String = "GET",
              hasBody: Bool = false, isBackForward: Bool = false) {
    self.url = url; self.isMainFrame = isMainFrame; self.userGesture = userGesture; self.isRedirect = isRedirect; self.transition = transition
    self.method = method; self.hasBody = hasBody; self.isBackForward = isBackForward
  }
}

public enum NavigationPolicy: Sendable, Equatable {
  case allow
  case cancel
  /// Cancel here; the app opens it elsewhere (new tab, external app, download…).
  case handledByApp
}

// MARK: Prompts (each must be answered exactly once; dropping the object answers "cancel")

@MainActor public protocol HTTPAuthRequest: AnyObject {
  var origin: URL? { get }
  var realm: String { get }
  var isProxy: Bool { get }
  func respond(username: String?, password: String?)   // nil → cancel
}

@MainActor public protocol CertificateErrorRequest: AnyObject {
  var url: URL? { get }
  var errorCode: Int { get }
  var errorDescription: String { get }
  /// False for a host that only allows secure connections (HSTS, as Chrome does): no way past the error, and a
  /// `respond(proceed: true)` is a no.
  var canProceed: Bool { get }
  /// The server's certificate (DER), when the engine gives it: Continue anyway lets through only the one its warning
  /// showed.
  var certificate: Data? { get }
  /// No: the load fails and its error is the warning (`TabRuntime.answerCertificateQuestion`, which answers every one at
  /// once, with no card). Yes: the site loads, its certificate let through for this run.
  func respond(proceed: Bool)
}

@MainActor public protocol ClientCertificateRequest: AnyObject {
  var host: String { get }
  var certificateSubjects: [String] { get }
  func respond(selectedIndex: Int?)   // nil → continue without certificate
}

public enum FileChooserMode: Sendable { case open, openMultiple, openFolder, save }

@MainActor public protocol FileChooserRequest: AnyObject {
  var mode: FileChooserMode { get }
  var title: String { get }
  var defaultPath: String { get }
  var acceptTypes: [String] { get }
  func respond(urls: [URL]?)   // nil → cancel
}

/// A site asks to connect to a device (WebUSB, WebHID, Web Serial, Web Bluetooth): the app shows the chooser. Its state
/// changes while it is up (devices come and go, a scan runs): `onChange`. `onClose`: the page stopped asking (it went
/// away); the app takes the chooser down and answering does nothing. Answer once (`select`, `cancel` or `dismiss`); a
/// request dropped unanswered is dismissed.
@MainActor public protocol DeviceChooserRequest: AnyObject {
  var state: DeviceChooserState { get }
  var onChange: (@MainActor () -> Void)? { get set }
  var onClose: (@MainActor () -> Void)? { get set }
  /// Indices into `state.options` (one, or several when `allowsMultiple`; none for a prompt: Allow).
  func select(_ indices: [Int])
  /// The Cancel button (a prompt's Block).
  func cancel()
  /// Closed without an answer (a click beside it, the page left the screen).
  func dismiss()
  /// Looks for devices again (`state.canRescan`).
  func rescan()
}

public struct DeviceChooserState: Sendable, Equatable {
  public struct Option: Sendable, Equatable {
    public var name: String
    public var isConnected: Bool
    public var isPaired: Bool
    /// Bluetooth signal strength, 0–4 (nil: not shown).
    public var signal: Int?
    public init(name: String, isConnected: Bool = false, isPaired: Bool = false, signal: Int? = nil) {
      self.name = name; self.isConnected = isConnected; self.isPaired = isPaired; self.signal = signal
    }
  }
  /// Chromium's title, which names the site ("example.com wants to connect").
  public var title: String
  public var options: [Option]
  public var noOptionsText: String
  public var okLabel: String
  public var cancelLabel: String
  public var scanningLabel: String
  public var allowsMultiple: Bool
  public var canRescan: Bool
  /// Bluetooth scanning's permission prompt: the list is only shown, the buttons are Allow / Block.
  public var isPrompt: Bool
  /// Bluetooth is off on the Mac / macOS doesn't allow Dew to use it.
  public var adapterOff: Bool
  public var notAllowed: Bool
  public var isScanning: Bool
  public init(title: String, options: [Option] = [], noOptionsText: String = "No compatible devices found.",
              okLabel: String = "Connect", cancelLabel: String = "Cancel", scanningLabel: String = "Scanning…",
              allowsMultiple: Bool = false, canRescan: Bool = false, isPrompt: Bool = false, adapterOff: Bool = false,
              notAllowed: Bool = false, isScanning: Bool = false) {
    self.title = title; self.options = options; self.noOptionsText = noOptionsText; self.okLabel = okLabel
    self.cancelLabel = cancelLabel; self.scanningLabel = scanningLabel; self.allowsMultiple = allowsMultiple
    self.canRescan = canRescan; self.isPrompt = isPrompt; self.adapterOff = adapterOff; self.notAllowed = notAllowed
    self.isScanning = isScanning
  }
}

/// A site's question about files on the Mac (File System Access), which Chromium would ask in a dialog of its own.
public enum FileAccessQuestionKind: String, Sendable {
  /// Let the site view / edit `files` (a folder it was given, a file it wants to save to).
  case access
  /// The same, for files the site had before: "Allow on every visit" is an answer too.
  case restore
  /// The person picked a folder or file a site can't have (system files, the home folder): pick another or cancel.
  case restrictedFolder
  /// A file to save whose type can harm the Mac: save anyway or cancel.
  case dangerousFile
}

public enum FileAccessAnswer: Sendable {
  /// Allow (this time, for `restore`), pick another (`restrictedFolder`), save anyway (`dangerousFile`).
  case allow
  /// `restore` only: on every visit.
  case allowEveryVisit
  /// Don't allow / cancel.
  case deny
  /// Closed without an answer.
  case dismiss
}

@MainActor public protocol FileAccessQuestion: AnyObject {
  var kind: FileAccessQuestionKind { get }
  var origin: URL? { get }
  var files: [FileAccessFile] { get }
  /// `restrictedFolder`: the site asked for a folder (else a file).
  var isDirectory: Bool { get }
  /// The page went to another site: the question no longer applies (the engine answered it dismissed); the app takes
  /// it down.
  var onClose: (@MainActor () -> Void)? { get set }
  /// Answer once; a question dropped unanswered is dismissed.
  func respond(_ answer: FileAccessAnswer)
}

public struct FileAccessFile: Sendable, Equatable {
  public enum Access: String, Sendable { case read, write, readwrite }
  public var path: String
  public var name: String
  public var isDirectory: Bool
  public var access: Access?
  public init(path: String, name: String, isDirectory: Bool, access: Access?) {
    self.path = path; self.name = name; self.isDirectory = isDirectory; self.access = access
  }
}

@MainActor public protocol ExternalProtocolRequest: AnyObject {
  var url: URL { get }
  var origin: URL? { get }
  var userGesture: Bool { get }
  /// The page's pop-up that asked, when one did rather than the page itself: its question goes with that pop-up, never
  /// over the page that opened it. Nil: the page asked.
  var askingPopup: (any BrowserHandle)? { get }
  func respond(open: Bool, remember: Bool)
}

public extension ExternalProtocolRequest {
  var askingPopup: (any BrowserHandle)? { nil }
}

public enum MediaCaptureKind: String, Sendable, CaseIterable { case camera, microphone, screenVideo, screenAudio }

/// getUserMedia / getDisplayMedia. The app shows the Dew prompt (and macOS TCC pre-checks) before allowing.
@MainActor public protocol MediaCaptureRequest: AnyObject {
  var origin: URL? { get }
  var kinds: Set<MediaCaptureKind> { get }
  /// The top-level site a camera / microphone answer is kept for (nil: unknown — an about:blank page — or screen sharing).
  var site: URL? { get }
  /// The camera / microphone of the request macOS has turned off for the app, where the app can take the user to System
  /// Settings for them after its prompt (empty otherwise).
  var macOSTurnedOff: Set<MediaCaptureKind> { get }
  /// Camera / microphone of a known site: an Allow without `remember` lasts this visit only (Chrome's "Allow this time",
  /// in memory, ended by Chrome). False: an Allow is kept for the site (an engine without it, screen sharing).
  var canAllowOnce: Bool { get }
  func respond(allowed: Set<MediaCaptureKind>, remember: Bool)
  /// A screen share the person picks the source of (Dew's screen share picker); nil: an Allow / Don't allow card (camera,
  /// microphone, or an engine without the picker).
  var screenShare: ScreenShareOptions? { get }
  /// Answers a `screenShare` request with what the person picked; `sound` where `ScreenShareOptions.sound(for:)` offers
  /// it. A window or a screen is picked next in macOS's picker (its Cancel refuses the page). Refusing is
  /// `respond(allowed: [], remember: false)`. False: the engine refused the choice (the page is refused).
  @discardableResult
  func share(_ source: ScreenShareSource, sound: Bool) -> Bool
}

public extension MediaCaptureRequest {
  var macOSTurnedOff: Set<MediaCaptureKind> { [] }
  var canAllowOnce: Bool { false }
  var screenShare: ScreenShareOptions? { nil }
  /// Without a picker (`screenShare` nil): an Allow, as before (the engine picks what is shared).
  @discardableResult
  func share(_ source: ScreenShareSource, sound: Bool) -> Bool {
    respond(allowed: sound ? kinds : kinds.subtracting([.screenAudio]), remember: false)
    return true
  }
}

/// What a screen share shows: one of Dew's pages, a window or a whole screen.
public enum ScreenShareKind: String, Sendable, Equatable, CaseIterable { case page, window, screen }

/// What the person picked for a screen share: a page (by its browser) or, picked next in macOS's own picker, a window or
/// a screen.
public enum ScreenShareSource: Sendable, Equatable {
  case page(BrowserID)
  case window
  case screen

  public var kind: ScreenShareKind {
    switch self {
    case .page: return .page
    case .window: return .window
    case .screen: return .screen
    }
  }
}

/// A `getDisplayMedia` request the person picks a source for (`MediaCaptureRequest.screenShare`), with what the page
/// asked for (Chrome's hints: `preferCurrentTab`, `displaySurface`, `selfBrowserSurface`, `monitorTypeSurfaces`,
/// `systemAudio`, `windowAudio`).
public struct ScreenShareOptions: Sendable, Equatable {
  /// The engine can share one of Dew's pages (Chromium); a WebKit page's request offers windows and screens only.
  public var offersPages: Bool
  /// `preferCurrentTab`: only the page that asked can be shared.
  public var thisPageOnly: Bool
  /// `selfBrowserSurface: "exclude"`: the page that asked isn't offered.
  public var excludesAskingPage: Bool
  /// `monitorTypeSurfaces: "exclude"` turns this off.
  public var offersScreens: Bool
  /// `displaySurface`: what is chosen when the picker opens.
  public var preferred: ScreenShareKind?
  /// The sound each kind can share, where the page asked for sound: the page's own, the window's app (never the Mac's),
  /// the Mac's.
  public var pageSound: Bool
  public var windowSound: Bool
  public var screenSound: Bool
  /// The engine shares the Mac's sound with a window or a screen whatever the person picks (a WebKit page asking for
  /// system audio: WebKit's answer has no sound of its own): no box, the card says so.
  public var sharesMacSound: Bool

  public init(offersPages: Bool = true, thisPageOnly: Bool = false, excludesAskingPage: Bool = false, offersScreens: Bool = true,
              preferred: ScreenShareKind? = nil, pageSound: Bool = false, windowSound: Bool = false, screenSound: Bool = false,
              sharesMacSound: Bool = false) {
    self.offersPages = offersPages; self.thisPageOnly = thisPageOnly; self.excludesAskingPage = excludesAskingPage
    self.offersScreens = offersScreens; self.preferred = preferred; self.pageSound = pageSound; self.windowSound = windowSound
    self.screenSound = screenSound; self.sharesMacSound = sharesMacSound
  }

  /// From Chromium patch 0053's hints (`dew_display_capture_hints_v1`: thisTab, audio, surface, excludeSelf,
  /// excludeMonitor, excludeSystemAudio, windowAudio, windowSound, systemAudioSupported). A window's
  /// sound is only ever its app's: the engine says whether a window share would carry it (`windowSound: "app"`), even
  /// for a page asking `windowAudio: "system"`, and shares the window silent rather than with the Mac's sound.
  public init(engineHints hints: [String: Any]) {
    let flag = { (key: String) in (hints[key] as? Bool) ?? false }
    let audio = flag("audio")
    let preferred: ScreenShareKind? = switch hints["surface"] as? String {
    case "browser": .page
    case "window": .window
    case "monitor": .screen
    default: nil
    }
    self.init(offersPages: true, thisPageOnly: flag("thisTab"), excludesAskingPage: flag("excludeSelf"),
              offersScreens: !flag("excludeMonitor"), preferred: preferred, pageSound: audio,
              windowSound: audio && hints["windowSound"] as? String == "app",
              screenSound: audio && !flag("excludeSystemAudio") && flag("systemAudioSupported"))
  }

  /// Whether `kind` can share sound here.
  public func sound(for kind: ScreenShareKind) -> Bool {
    switch kind {
    case .page: return pageSound
    case .window: return windowSound
    case .screen: return screenSound
    }
  }
}

/// A screen share a page runs (`BrowserState.screenShare`): what it shows. The page that shares owns it; the shared page
/// is told by `sharedPage`.
public struct ScreenShareState: Sendable, Equatable {
  public var id: UInt64
  public var kind: ScreenShareKind
  /// The page shown, for `.page`.
  public var sharedPage: BrowserID?
  /// Another page can be shared instead (`BrowserHandle.shareInstead`): a page share whose page allows switching.
  public var canSwitch: Bool
  public init(id: UInt64, kind: ScreenShareKind, sharedPage: BrowserID? = nil, canSwitch: Bool = false) {
    self.id = id; self.kind = kind; self.sharedPage = sharedPage; self.canSwitch = canSwitch
  }
}

public enum ActivationReason: Sendable, Equatable {
  case pageFocus               // window.focus() / opener focus
  case pictureInPictureReturn  // PiP "back to tab"
  case notificationClick
  case extensionRequest        // chrome.tabs.update({active}) / windows.update({focused})
  case other(String)
}

/// What one page can do beyond the contract's basics. A Chromium page has what its engine has (`BrowserEngine
/// .canDiscardPages` …); a WebKit page has none of these and says so (its calls answer false or throw).
public struct PageCapabilities: Sendable, Equatable {
  public var canDiscard: Bool
  public var canKeepPopupsInPage: Bool
  public var canReadPageContent: Bool
  /// DevTools protocol calls (`devToolsMethod`, `dew` page input and screenshots).
  public var hasDevTools: Bool
  public init(canDiscard: Bool, canKeepPopupsInPage: Bool, canReadPageContent: Bool, hasDevTools: Bool) {
    self.canDiscard = canDiscard; self.canKeepPopupsInPage = canKeepPopupsInPage; self.canReadPageContent = canReadPageContent
    self.hasDevTools = hasDevTools
  }
  /// As far as the page goes: the engine's flags decide.
  public static let engine = PageCapabilities(canDiscard: true, canKeepPopupsInPage: true, canReadPageContent: true, hasDevTools: true)
  public static let none = PageCapabilities(canDiscard: false, canKeepPopupsInPage: false, canReadPageContent: false, hasDevTools: false)
}

// MARK: Browser handle

@MainActor public protocol BrowserHandle: AnyObject {
  /// The width this page's FedCM chooser was promised can't be kept (`fedcmChooserWantsWidth`): it shows at once in the
  /// page as it is (Chromium patch 0059). `forGood` (the person resized the pane): it isn't asked about again;
  /// otherwise it is, when next laid out (the page back in a pane that can grow).
  func withdrawFedCmRoom(forGood: Bool)
  var id: BrowserID { get }
  var profile: ProfileKind { get }
  /// The engine the page runs in (a default: Chromium).
  var pageEngine: PageEngine { get }
  /// What the page can do beyond the basics (a default: as its engine).
  var capabilities: PageCapabilities { get }
  /// The view to embed in the UI. Stable for the handle's lifetime; the engine owns its subviews.
  /// Size it with autoresizing/constraints; the engine keeps Chromium in sync with its frame.
  var view: NSView { get }
  var delegate: (any BrowserHandleDelegate)? { get set }
  var state: BrowserState { get }
  /// `state`'s `url`, `documentURL` and `pendingNavigationURL` alone, for what reads them very often (every message a
  /// `dew cdp` client gets from a page).
  var addresses: BrowserAddresses { get }

  func load(_ url: URL)
  func goBack()
  func goForward()
  func goToHistoryOffset(_ offset: Int)
  func navigationHistory() async -> [NavigationEntry]
  /// The renderer processes the page's frames run in (its main frame's and each out-of-process iframe's); empty when
  /// the engine doesn't tell (diagnostics: a freed page's processes are gone).
  func rendererProcessIDs() async -> [Int32]
  /// The main frame's renderer process, when the engine knows it (nil before the page has answered, and once it's freed
  /// or crashed): the one Task Manager's End process ends for the page.
  var mainRendererProcessID: Int32? { get }
  func reload(ignoringCache: Bool)
  /// Loads a page that failed again, as Chrome's own error page retries: its error stays (`state.lastError`, so the
  /// error card, the page's pill and the top bar don't change) until a document commits or the next failure replaces
  /// it. Nothing when the page has no error (`ErrorAutoRetry`).
  func retryFailedLoad()
  func stopLoading()

  /// Visible pages render at full rate; hidden ones report `document.hidden` and are throttled.
  /// Split screen / mini-windows can have several visible browsers at once.
  func setVisible(_ visible: Bool)
  /// Makes this browser the "current" one (Chrome last-active browser → extension `tabs.query({active, lastFocusedWindow})`,
  /// focus eligibility). Exactly one browser per profile should be active; call on every tab switch.
  func activate()
  /// Give keyboard focus to the page: an explicit ask (the user's Focus Page and the like).
  func focusContent()
  /// The automatic ask (`responder`: the window's first responder at the ask, as the hand-over after an engine switch
  /// or the displayed page's focus): a page not shown yet takes the keyboard when it shows only if it's still there.
  func focusContent(unlessMovedFrom responder: NSResponder?)
  /// While true, mouse-move/hover events are not delivered to the page (the floating sidebar's panel, modals over content).
  func setIgnoresMouseMoves(_ ignore: Bool)
  func exitFullscreen()
  /// The engine's own fullscreen window while the page is in it (`BrowserState.isInOwnFullscreenWindow`), else nil.
  var ownFullscreenWindow: NSWindow? { get }

  /// Find in page, as Chrome's find bar does: a new search (`findNext` false) starts on its first match, a step
  /// (`findNext` true) goes to the next (`forward`) or previous match, a step with another text is a new search, and a
  /// new search for the current search's text changes nothing until `stopFinding`. Results arrive as `findResult`.
  func find(_ text: String, forward: Bool, matchCase: Bool, findNext: Bool)
  func stopFinding(clearSelection: Bool)

  func setZoomLevel(_ level: Double)
  var supportsPageWidthFit: Bool { get }
  var canFitPageWidth: Bool { get }
  func setAutomaticPageWidthFit(_ enabled: Bool)
  func fitPageWidth()
  func cancelPageWidthFit() -> Bool
  /// Hosted extension popups: the page lays out between these sizes and reports the size it wants in
  /// `state.preferredContentSize` (a page wider than `maximum` scrolls).
  func setAutoResize(minimum: CGSize, maximum: CGSize)
  func setAudioMuted(_ muted: Bool)
  /// Preferences › Advanced "Notifications — From webpages" (`WebNotificationMuting`): while muted, the page's current
  /// document shows no notification and reports each one it tried (`WebNotificationFilter.messageName`). A new document
  /// starts unmuted. Default: the filter script in the page's main world (Chromium); a WebKit page holds the flag itself.
  func setNotificationsMuted(_ muted: Bool)
  /// Enables strict navigation policy routing (including ordinary http/https subframes) while a hidden spare preloads.
  func setSpeculativePreload(_ enabled: Bool)
  /// The page's size while its `view` is in no window (an agent's page in the Agents hub, nobody looking at it,
  /// `TabRuntime.syncDetachedSize`): it takes it after the pass that takes the view out, and at once if it's out now.
  /// `.zero`: none, it keeps its last size. Default: nothing.
  func setDetachedSize(_ size: CGSize)
  /// Asks the page's media session to play, pause, or go to the next / previous track: the page's own handler when it
  /// took one, else (play and pause) the element the session follows. Nothing happens without a session.
  func mediaControl(_ action: MediaControlAction)
  /// Site "User agent": the user agent sent by this page and seen by its scripts from now on, with its UA client hints
  /// (nil = the engine's own). `completion` runs once it applies (load after it so the request carries it).
  func setUserAgentOverride(_ override: UserAgentOverride?, completion: @escaping @MainActor () -> Void)

  /// Evaluates JS in the main frame; returns the JSON-encoded result (or nil for undefined).
  func evaluateJavaScript(_ script: String) async throws -> String?
  /// Same, optionally with transient user activation (required by e.g. requestPictureInPicture, fullscreen, clipboard).
  func evaluateJavaScript(_ script: String, userGesture: Bool) async throws -> String?
  /// Reads what the page says about its language (`PageLanguageSample`: visible prose by block, its declared language,
  /// its "don't translate") for the translator's offer, without attaching a DevTools session / V8 Inspector. Default
  /// implementation falls back to `evaluateJavaScript(PageLanguageSample.script)`.
  func sampleLanguage() async -> PageLanguageSample?
  /// Installs a field script (with its optional prelude) in the main frame so native reset callbacks stay helper-owned.
  /// Default implementation falls back to `evaluateJavaScript(script.fullSource + "\n0")`.
  func installPasswordScript(_ script: UserScript) async
  /// Probes the main frame's renderer-owned document-stream nonce for an unreported-form Dew Agent fill.
  func probePasswordStream() async -> String?
  /// Delivers a password payload privately to the exact reporting frame matching `token` (never via `postMessage` relay).
  func dispatchPasswordPayloadJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String) async -> String?
  /// Synchronous FIFO fire-and-forget password dispatch (used for `list` show/hide replies to preserve main-actor ordering).
  func dispatchPasswordPayloadFireAndForgetJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String)
  /// Delivers an autofill (address/card/list) payload privately to the exact registered frame matching `token`.
  func dispatchAutofillPayloadJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String)
  /// Delivers a card autofill payload to the target frame and waits for renderer confirmation (target validity and applied writes).
  func dispatchAutofillPayloadConfirmingJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String) async -> AutofillPageScript.DispatchResult

  /// Runs a keyboard-focus script (`PageFocusScripts`) in the page's own world: the main frame, and unless
  /// `mainFrameOnly` every frame the engine can reach (cross-site ones too), where a field may have the focus. Fire and
  /// forget; a page's Content Security Policy has nothing to refuse.
  func runFocusScript(_ script: String, mainFrameOnly: Bool)

  /// Runs `script` in the page's main world of each frame whose URL `match` accepts (cross-site frames too), sent to
  /// each such frame alone: the main frame's scripts never see what goes to another frame. Fire and forget; how many
  /// frames it went to (0 for engines without frames).
  @discardableResult
  func runScript(_ script: String, inFramesWhere match: @escaping (URL) -> Bool) -> Int

  func showDevTools()
  /// Chrome's ⌥⌘I (`IDC_DEV_TOOLS`): DevTools opens (docked by default, with an engine that docks it), closes when it's
  /// docked, and comes forward when it's a window of its own.
  func toggleDevTools()
  /// Chrome's ⌥⌘J: DevTools opens on its Console panel; an open one comes forward on the panel it's on (Chrome picks the
  /// panel only when DevTools opens).
  func showDevToolsConsole()
  /// DevTools opened for this page from now on, by any way (⌥⌘I, ⌥⌘J, right-click › Inspect), is a window of its own,
  /// never docked beside it (`ownWindow`), as Chrome's is for a pop-up window, or docks as any page's (false). A DevTools
  /// already open stays as it is; the profile's Dock side isn't touched. False when the engine can't
  /// (`BrowserEngine.keepsDevToolsInOwnWindow`).
  @discardableResult func keepDevToolsInOwnWindow(_ ownWindow: Bool) -> Bool
  /// `responder` is in DevTools docked inside this page's own view (beside the page, `showDevTools`' Dock side): keys
  /// typed there are DevTools', like keys in DevTools' own window.
  func dockedDevToolsContains(_ responder: NSResponder) -> Bool
  /// Where the page itself is in `view` (points, top left origin) while DevTools is docked beside it; nil when the page
  /// is the whole view. Dew's things over the page (picking, the agent's pointer and pointings) place and read their
  /// points from it.
  var dockedPageRect: CGRect? { get }
  /// Developer mode (`DeveloperMode`): on, the page reloads with none of Dew's page scripts, observers, passkey stand-ins
  /// or field scripts in any frame (no `window.dew` either), until it closes or a main-frame navigation goes to another
  /// site; off, it reloads with them. `state.runsWithoutDew` follows. Engines without Dew's page scripts do nothing.
  func setRunsWithoutDew(_ on: Bool)
  /// It runs without Dew, or an "on" press is still being carried out (developer mode turning off undoes either).
  var runsWithoutDewPressed: Bool { get }
  func printPage()
  func viewSource()
  /// Toggle picture-in-picture for the page's primary playing video.
  func togglePictureInPicture()
  /// Closes the page's own Picture in Picture, a video's (in any of its frames) and a document's, and never opens one:
  /// the player card's ✕. Nothing when it has none.
  func exitPictureInPicture()
  /// Automatic Picture in Picture (`AutoPictureInPicture`), the page left playing: floats the video heard now in the
  /// page's own document, playing and drawn at least 100 × 100, and never closes one. `completion(true)`: it floats.
  func enterPictureInPictureAutomatically(completion: @escaping @MainActor (Bool) -> Void)
  /// `state.scrollSettles`, and whether the page uses the camera or microphone, read on their own: for a caller that
  /// looks often (automatic Picture in Picture's coverage check), without building the whole state.
  var scrollSettlesNow: Int { get }
  var usesCameraOrMicrophoneNow: Bool { get }
  /// Patch 0054's login pop-up rule for this page, a sign-in a click on `openerURL`'s page opened as a page (Dew's sign-in
  /// pop-up): a click or key in it while it shows another site gives that site storage access on the opener's site, as
  /// for a pop-up window, which the engine arms by itself. No-op on an engine without the rule.
  func watchAsLoginPopup(openedFrom openerURL: URL)
  /// Ends the page's screen share (`BrowserState.screenShare`): its track ends, as with the page's own Stop.
  func stopScreenShare()
  /// Shares `page` instead in the page's screen share, where `ScreenShareState.canSwitch` (Chrome's "Share this tab
  /// instead").
  func shareInstead(_ page: BrowserID)
  /// Renders the current page to an image (thumbnails, previews, tests).
  func captureSnapshot() async -> NSImage?
  /// The page's last picture, from the captures the engine takes anyway (the top color's): kept after a crash, so the
  /// crashed page can show behind frost. Nil when there's none.
  var lastPicture: PagePicture? { get }
  /// The page that asked for this browser, when the engine made it for one (FedCM's IdP sign-in pop-up, Chromium patch
  /// 0055), so the app shows it over that page. Nil for every other browser.
  var unparentedOpener: (any BrowserHandle)? { get }
  /// For a page Chrome made by itself (`BrowserEngineDelegate.didCreateUnparentedBrowser`): the extension that opened
  /// it, and whether the person's click asked for it. Nil when no extension is known to have.
  var extensionOpener: ExtensionOpener? { get }
  /// The address of the frame that has the keyboard: the page's, one of its frames', or an extension's frame in it (a
  /// password manager's menu, `ExtensionFrames`). Nil when the engine can't tell.
  var focusedFrameURL: URL? { get }
  /// A raw DevTools protocol call on the page (`Input.dispatchKeyEvent`, `Page.captureScreenshot`…): the result
  /// object's JSON. The `dew` command line tool's page input and screenshots.
  func devToolsMethod(_ method: String, params: [String: any Sendable]) async throws -> String
  /// DevTools protocol events on that same session (`Network.requestWillBeSent` once `Network.enable` was called through
  /// `devToolsMethod`), for as long as the returned token is kept: `dew`'s `--settled`. Nil when the engine has none.
  func observeDevToolsEvents(_ handler: @escaping @MainActor (_ method: String, _ params: [String: Any]) -> Void) -> AnyObject?
  /// A DevTools session on this page for a client outside Dew (`dew cdp`): flat, so its
  /// messages carry its `sessionId`, and apart from the page's own, so what the client turns on stays its own and goes
  /// when the session is closed. Every message on it, and on the sessions it attaches (the page's frames and workers),
  /// goes to `receive` raw and in order, and nowhere else. Throws when the engine has none.
  func openDevToolsSession(receive: @escaping @MainActor (Data) -> Void) async throws -> any PageDevToolsSession

  /// Frees the hidden page in place (`BrowserEngine.canDiscardPages`): its document and, when nothing else uses it,
  /// its renderer go; the browser keeps its history and each entry's page state (scroll position, typed form fields)
  /// and reloads its current entry when shown or when `reloadIfDiscarded` is called (`state.isDiscarded` meanwhile).
  /// False when the engine can't or the page refuses (shown, a navigation about to commit): nothing changed.
  func discard() -> Bool
  /// A discarded page starts loading again now, shown or not. Nothing for a page that isn't discarded.
  func reloadIfDiscarded()
  /// While on, the page draws `<select>` and other popups itself instead of a native menu (`BrowserEngine
  /// .canKeepPopupsInPage`): a popup opened then shows in the page's screenshots and takes DevTools keys, and a DevTools
  /// click on a `<select>` doesn't wait in a native menu until someone picks. A popup already open stays as it opened.
  /// False when the engine can't.
  @discardableResult func keepPopupsInPage(_ on: Bool) -> Bool
  /// Chromium's Annotated Page Content for the page (`BrowserEngine.canReadPageContent`): its page model from layout,
  /// every frame's (out-of-process ones too), with what takes input and its geometry, and password and one-time-code
  /// values left out by Chromium itself. Throws `PageContentUnavailable` when the engine can't.
  func pageContent() async throws -> PageContentReply

  /// Closes the page. Its beforeunload never asks (the app asked first or doesn't ask: Chromium patch 0087,
  /// `askBeforeLeaving`); `force` skips waiting on its handlers where the engine can. Delegate gets `browserDidClose`
  /// afterwards.
  func close(force: Bool)
}

/// Passkey autofill (Chromium patch 0067): the person's pick from Dew's list under the sign-in field.
public extension BrowserHandle {
  /// The page's passkey autofill request goes on with this passkey (`PasskeySuggestion.credentialID`); Dew's store then
  /// asks for Touch ID. False when the page has none waiting, or the engine has no Dew passkey store.
  @discardableResult func selectPasskey(credentialID: Data) -> Bool { (self as? any PasskeyAutofillHandle)?.selectPasskeyNow(credentialID) ?? false }
  /// "Use a phone or security key": the request becomes Dew's passkey card.
  @discardableResult func usePasskeyFromAnotherDevice() -> Bool { (self as? any PasskeyAutofillHandle)?.usePasskeyFromAnotherDeviceNow() ?? false }
}

/// Asking a page before Dew leaves it (Chromium patch 0087): before Dew closes the page, moves it to other cookies or
/// ends it otherwise, the page's beforeunload handlers run without closing it, and a page that asks the person ("Leave
/// site?") sends its `.beforeUnload` JS dialog (`isReload` false) before `done` has the answer.
public extension BrowserHandle {
  /// The page has a beforeunload handler, so it could ask. False when it has none, and on an engine that can't ask.
  var mayAskBeforeLeaving: Bool { (self as? any BeforeUnloadAskingHandle)?.hasBeforeUnloadHandlerNow ?? false }
  /// Runs the page's beforeunload handlers without closing it. `done` gets the answer once: true to leave (also when the
  /// page went away first), false to stay. False, and no `done`, when the engine can't ask this page now.
  @discardableResult func askBeforeLeaving(_ done: @escaping @MainActor (Bool) -> Void) -> Bool {
    (self as? any BeforeUnloadAskingHandle)?.askBeforeUnloadNow(done) ?? false
  }
}

/// An engine browser that can ask a page before Dew leaves it (the CEF one with patch 0087).
@MainActor public protocol BeforeUnloadAskingHandle: AnyObject {
  var hasBeforeUnloadHandlerNow: Bool { get }
  func askBeforeUnloadNow(_ done: @escaping @MainActor (Bool) -> Void) -> Bool
}

/// An engine browser that can answer passkey autofill (the CEF one with patch 0067).
@MainActor public protocol PasskeyAutofillHandle: AnyObject {
  func selectPasskeyNow(_ credentialID: Data) -> Bool
  func usePasskeyFromAnotherDeviceNow() -> Bool
}

/// A passkey a page's autofill request can use, for Dew's list under its sign-in field (no key: names and ids only).
public struct PasskeySuggestion: Equatable, Sendable {
  public enum Source: String, Sendable { case dew, icloud, phone, other }
  public var credentialID: Data
  public var rpID: String
  public var userName: String
  public var displayName: String
  public var source: Source
  public init(credentialID: Data, rpID: String, userName: String, displayName: String = "", source: Source = .dew) {
    self.credentialID = credentialID; self.rpID = rpID; self.userName = userName; self.displayName = displayName
    self.source = source
  }

  /// One of patch 0067's `passkeys` entries.
  public init?(engine d: [String: Any]) {
    guard let id = (d["id"] as? String).flatMap({ Data(base64URLEncoded: $0) }) else { return nil }
    self.init(credentialID: id, rpID: d["rpId"] as? String ?? "", userName: d["name"] as? String ?? "",
              displayName: d["displayName"] as? String ?? "", source: Source(rawValue: d["source"] as? String ?? "") ?? .other)
  }

  public var accountName: String { userName.isEmpty ? displayName : userName }
}

/// Dew's own passkey store as the engine sees it (`PasskeyService`): one engine call in, its answer out.
@MainActor public protocol PasskeyStoreHost: AnyObject {
  func handle(kind: String, json: Data) async -> Data
  /// The Mac can verify the person: `isUserVerifyingPlatformAuthenticatorAvailable`.
  var canVerifyPerson: Bool { get }
}

public extension BrowserHandle {
  func sampleLanguage() async -> PageLanguageSample? {
    guard let json = try? await evaluateJavaScript(PageLanguageSample.script),
          let data = json.data(using: .utf8),
          let decoded = try? JSONDecoder().decode(String.self, from: data) else { return nil }
    return PageLanguageSample.decode(decoded)
  }

  func installPasswordScript(_ script: UserScript) async {
    _ = try? await evaluateJavaScript(script.fullSource + "\n0")
  }

  func probePasswordStream() async -> String? { nil }

  func dispatchPasswordPayloadJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String) async -> String? {
    PasswordsPageScript.notDispatchedJSON
  }

  func dispatchPasswordPayloadFireAndForgetJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String) {}

  func dispatchAutofillPayloadJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String) {}

  func dispatchAutofillPayloadConfirmingJSON(_ payloadJSON: String, token: String, frameOrigin: String, pageOrigin: String) async -> AutofillPageScript.DispatchResult {
    AutofillPageScript.DispatchResult(accepted: false, wrote: false)
  }
}

/// A page's DevTools session for a client outside Dew (`BrowserHandle.openDevToolsSession`).
@MainActor public protocol PageDevToolsSession: AnyObject {
  var sessionID: String { get }
  /// The page's target as `Target.getTargetInfo` gave it when the session opened (`targetId`, `type`, `url`…).
  var targetInfo: [String: Any] { get }
  /// A raw protocol message for this session or one it attached (its `sessionId` in it). False when the page is gone.
  @discardableResult func send(_ message: Data) -> Bool
  /// Detaches: what the session turned on in the page is undone, and nothing more comes to its `receive`.
  func close()
}

/// The extension that opened a page Chrome made by itself (`BrowserHandle.extensionOpener`).
public struct ExtensionOpener: Equatable, Sendable {
  public var extensionID: String
  /// The person's click asked for it (the extension's call had a user gesture: its icon, its pop-up, a menu item or
  /// shortcut of its). Only Chromium's tag says this (patch 0060); false otherwise.
  public var byClick: Bool
  /// Chromium tagged the page with its extension (patch 0060). False: the engine told it from the time, as an import
  /// installs that extension (the window around its install), and `byClick` isn't known.
  public var isTagged: Bool

  public init(extensionID: String, byClick: Bool, isTagged: Bool) {
    self.extensionID = extensionID
    self.byClick = byClick
    self.isTagged = isTagged
  }
}

@MainActor public protocol BrowserHandleDelegate: AnyObject {
  func browserDidUpdateState(_ browser: any BrowserHandle, changed: BrowserState.Fields)
  /// A new main document committed, including a same-URL reload. Subframe loads and same-document URL changes
  /// must not invalidate document-bound state such as password field tokens.
  func browserDidStartMainDocument(_ browser: any BrowserHandle)
  /// A main-frame navigation was canceled before it committed (stopped, replaced, a download). Not an error.
  func browserDidCancelMainFrameNavigation(_ browser: any BrowserHandle)
  func browser(_ browser: any BrowserHandle, didUpdateFavicon image: NSImage?)

  /// Called before any new browser is created by the page. Return `.allow` to let the engine create a
  /// child browser (it then arrives via `didOpenChild`, keeping `window.opener`), `.handled` if the app
  /// opened the URL itself, or `.block`.
  func browser(_ browser: any BrowserHandle, willOpen url: URL?, disposition: OpenDisposition, features: PopupFeatures, userGesture: Bool) -> OpenDecision
  /// A child browser created by the page (window.open / target=_blank). The app decides where it lives.
  func browser(_ browser: any BrowserHandle, didOpenChild child: any BrowserHandle, disposition: OpenDisposition, features: PopupFeatures)
  /// A link clicked with a modifier (⌘, ⇧, ⌘⌥, the middle button) that the engine offers the app rather than opening
  /// a child itself, after `willOpen` allowed it: WebKit asks it as a navigation of the page; Chromium opens it by its
  /// address (`OnOpenURLFromTab`). It has no `window.opener`, so the app may open it as a new page of its own would
  /// open, where `disposition` says, in the engine routing picks for `url`. True: the app opened it (or dropped it);
  /// false: the engine goes on as before (WebKit: the click navigates the page itself; Chromium: it opens the link as
  /// the page's child).
  func browser(_ browser: any BrowserHandle, opensLinkInNewPage url: URL, disposition: OpenDisposition) -> Bool

  /// Every main-frame and sub-frame navigation before it starts (locked tabs, external schemes, per-site prefs).
  func browser(_ browser: any BrowserHandle, decidePolicyFor request: NavigationRequest) -> NavigationPolicy

  func browserDidRequestClose(_ browser: any BrowserHandle)   // window.close() from the page
  func browserDidClose(_ browser: any BrowserHandle)

  func browser(_ browser: any BrowserHandle, requestsPermission request: any PermissionRequest)
  func browser(_ browser: any BrowserHandle, requestsMediaCapture request: any MediaCaptureRequest)
  /// True when a hidden preloaded / loaded-ahead page must not automatically activate preapproved camera or microphone
  /// capture before the user actually navigates to it.
  func browserSuppressesPreapprovedMedia(_ browser: any BrowserHandle) -> Bool
  /// Before a camera / microphone request the engine doesn't answer from its own settings is refused (blocked for the
  /// site, e.g. by the default) or asked: true when the app's own settings for the site answered it. They may also just
  /// write some of its kinds' settings (false): the engine then reads them again and asks only what is undecided.
  func browser(_ browser: any BrowserHandle, answersMediaCaptureFromSiteSettings request: any MediaCaptureRequest) -> Bool
  func browser(_ browser: any BrowserHandle, requestsHTTPAuth request: any HTTPAuthRequest)
  func browser(_ browser: any BrowserHandle, requestsCertificateDecision request: any CertificateErrorRequest)
  func browser(_ browser: any BrowserHandle, requestsClientCertificate request: any ClientCertificateRequest)
  func browser(_ browser: any BrowserHandle, requestsFileChooser request: any FileChooserRequest)
  func browser(_ browser: any BrowserHandle, requestsExternalProtocol request: any ExternalProtocolRequest)
  /// A device chooser (WebUSB, WebHID, Web Serial, Web Bluetooth). Default: dismissed.
  func browser(_ browser: any BrowserHandle, requestsDeviceChooser request: any DeviceChooserRequest)
  /// A question about files on the Mac (File System Access). Default: dismissed.
  func browser(_ browser: any BrowserHandle, asksFileAccess question: any FileAccessQuestion)
  /// A passkey request that needs the person: a phone or a security key (Chromium patch 0029). Default: canceled.
  func browser(_ browser: any BrowserHandle, requestsPasskey request: any PasskeyRequest)
  /// FedCM's account chooser doesn't fit whole in this page and asks for it to be `width` points wide (pending
  /// Chromium patch 0059). True: the app widens the page (the side pane grows) and the chooser waits until it fits;
  /// false: not now, it shows at once, over the page's edge, and asks again when it's next laid out. `width` 0: the
  /// chooser that was given room is gone. Default: false.
  func browser(_ browser: any BrowserHandle, fedcmChooserWantsWidth width: CGFloat) -> Bool
  /// A frame of this page asked for its cookies (`requestStorageAccess()`) and the engine refused without asking: `site`
  /// is the frame's schemeful site ("https://google.com"), `topLevelSite` the page's (pending patch 0054). Default:
  /// nothing.
  func browser(_ browser: any BrowserHandle, storageAccessRefusedFor site: String, on topLevelSite: String,
               reason: StorageAccessRefusal)
  /// A login pop-up this page opened gave `site` its cookies on `topLevelSite` for a while (patch 0054's pop-up rule).
  /// Default: nothing.
  func browser(_ browser: any BrowserHandle, storageAccessGrantedTo site: String, on topLevelSite: String)
  /// Chromium wants this browser brought to front (the app decides: switch tab/workspace, activate app, or ignore).
  func browser(_ browser: any BrowserHandle, requestsActivation reason: ActivationReason)
  /// Hovered link URL (nil when hover ends) — "Preview URL when hovering".
  func browser(_ browser: any BrowserHandle, didHoverLink url: URL?)
  func browser(_ browser: any BrowserHandle, renderProcessTerminated reason: String)
  /// The page stopped answering input (`UnresponsivePageRequest`); the request is answered by the app, or kept.
  func browser(_ browser: any BrowserHandle, becameUnresponsive request: any UnresponsivePageRequest)
  /// A page reported unresponsive answers again (or was hidden: the engine stops watching hidden pages).
  func browserBecameResponsive(_ browser: any BrowserHandle)
  /// The user changed a field of the page (a trusted `input` event: typing, paste, drop, dictation, autofill), once per
  /// frame document.
  func browserUserDidEdit(_ browser: any BrowserHandle)
  func browser(_ browser: any BrowserHandle, requestsJSDialog request: any JSDialogRequest) -> Bool  // false → engine default UI
  func browser(_ browser: any BrowserHandle, findResult: FindResult)

  /// Key events the page did not consume (and pre-dispatch shortcuts). Return true if handled by the app.
  func browser(_ browser: any BrowserHandle, handleKeyEvent event: NSEvent, isPreDispatch: Bool) -> Bool
  func browser(_ browser: any BrowserHandle, didChangeFocus focused: Bool)

  func browser(_ browser: any BrowserHandle, contextMenuActionsFor context: ContextMenuContext) -> [ContextMenuAction]
  func browser(_ browser: any BrowserHandle, didSelectContextMenuAction id: String, context: ContextMenuContext)

  /// Message posted by Dew-injected page scripts: `window.dew.postMessage(name, body)`.
  /// Main-world messages are spoofable by pages — treat `body` as untrusted input.
  func browser(_ browser: any BrowserHandle, didReceiveScriptMessage name: String, body: String, origin: URL?, isMainFrame: Bool)
  /// When false, the engine may skip bridging simple non-redirect http(s) subframe requests to `decidePolicyFor`.
  /// Defaults to true so test probes and external delegates observe every subframe navigation.
  var wantsSubframeNavigationPolicy: Bool { get }
}

public extension BrowserHandleDelegate {
  var wantsSubframeNavigationPolicy: Bool { true }
}

/// Passkey autofill (Chromium patch 0067): a delegate that shows Dew's list under the sign-in field conforms.
@MainActor public protocol PasskeyAutofillDelegate: AnyObject {
  /// The page's passkey autofill request can use these (replacing an earlier list); `otherDevice`: a phone or security
  /// key can answer too.
  func browser(_ browser: any BrowserHandle, offersPasskeys passkeys: [PasskeySuggestion], otherDevice: Bool)
  /// The page's request ended (aborted).
  func browserPasskeysEnded(_ browser: any BrowserHandle)
}

public enum OpenDecision: Sendable { case allow, handled, block }

// MARK: Extensions

public struct ExtensionInfo: Identifiable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var version: String
  public var description: String
  public var isEnabled: Bool
  public var iconPNG: Data?
  public var hasPopup: Bool
  public var optionsURL: URL?
  public var homepageURL: URL?
  public var isUnpacked: Bool
  public var permissions: [String]
  /// Chrome turned the extension off until the user accepts what its update asks for (Chrome's "permissions
  /// increase"): those permissions in Chrome's words ("Read and change all your data on all websites"). nil when it
  /// doesn't need the user. Enabling it is refused; `ExtensionsController.acceptNewPermissions` grants and enables.
  public var newPermissions: [String]?
  public var needsPermissionApproval: Bool { newPermissions != nil }
  /// Its API permissions by name ("cookies", "tabs") and host permissions as patterns ("<all_urls>"), as
  /// `chrome.management` gives them: what it can reach beyond its own pages (`AgentSite.reachesOtherSites`).
  public var apiPermissions: [String]
  public var hostPermissions: [String]
  /// Whether the engine could read them (`chrome.management` answered): false is treated as reaching other sites.
  public var permissionsKnown: Bool
  public init(id: String, name: String, version: String, description: String, isEnabled: Bool, iconPNG: Data?, hasPopup: Bool, optionsURL: URL?, homepageURL: URL?, isUnpacked: Bool, permissions: [String],
              newPermissions: [String]? = nil, apiPermissions: [String] = [], hostPermissions: [String] = [], permissionsKnown: Bool = true) {
    self.id = id; self.name = name; self.version = version; self.description = description; self.isEnabled = isEnabled
    self.iconPNG = iconPNG; self.hasPopup = hasPopup; self.optionsURL = optionsURL; self.homepageURL = homepageURL
    self.isUnpacked = isUnpacked; self.permissions = permissions; self.newPermissions = newPermissions
    self.apiPermissions = apiPermissions; self.hostPermissions = hostPermissions; self.permissionsKnown = permissionsKnown
  }
}

/// Per-tab action state (chrome.action.setTitle/setIcon/setBadgeText/…).
public struct ExtensionActionState: Hashable, Sendable {
  public var title: String
  public var iconPNG: Data?
  public var badgeText: String
  /// Nil: not set by the extension (the default badge color).
  public var badgeBackground: RGBA?
  /// Nil: not set by the extension (the color that contrasts most with the background).
  public var badgeTextColor: RGBA?
  /// `iconPNG` is one the extension set (setIcon), not its manifest's.
  public var iconIsDynamic: Bool
  public var hasPopup: Bool
  public var isEnabled: Bool
  public init(title: String, iconPNG: Data?, badgeText: String, badgeBackground: RGBA?, badgeTextColor: RGBA? = nil,
              iconIsDynamic: Bool = false, hasPopup: Bool, isEnabled: Bool) {
    self.title = title; self.iconPNG = iconPNG; self.badgeText = badgeText; self.badgeBackground = badgeBackground
    self.badgeTextColor = badgeTextColor; self.iconIsDynamic = iconIsDynamic; self.hasPopup = hasPopup; self.isEnabled = isEnabled
  }
}

/// A pending extension installation (e.g. Chrome Web Store "Add to Chrome"). The app shows the Dew prompt.
@MainActor public protocol ExtensionInstallRequest: AnyObject {
  var extensionID: String { get }
  var name: String { get }
  var iconPNG: Data? { get }
  var permissions: [String] { get }
  /// A Web Store theme, which Dew doesn't install (Dew draws its own window, so a Chrome theme would change nothing):
  /// the engine has already declined it and the store's call ended as canceled. The app says so instead of asking.
  var isDeclinedTheme: Bool { get }
  func respond(install: Bool)
}

extension ExtensionInstallRequest {
  public var isDeclinedTheme: Bool { false }
}

/// Load unpacked refused a theme's folder: Dew installs no Chrome themes.
public struct ThemeNotSupportedError: Error, CustomStringConvertible {
  public init() {}
  public var description: String { "Themes aren't supported in Dew." }
}

public enum ExtensionPromptKind: Sendable { case permissions, removal }

/// Something an extension asked for that Chrome confirms with a dialog of its own: `chrome.permissions.request`
/// (Allow / Deny) or `chrome.management.uninstallSelf` with a confirmation (Remove / Cancel). The engine keeps Chrome's
/// dialog off screen; the app asks and answers.
@MainActor public protocol ExtensionPromptRequest: AnyObject {
  var kind: ExtensionPromptKind { get }
  /// The extension's id when it's listed under the name Chrome's dialog shows.
  var extensionID: String? { get }
  var extensionName: String { get }
  /// Chrome's lines, in its words: the permissions asked for, or who asks to remove it.
  var lines: [String] { get }
  /// Its icon when Dew doesn't have the extension yet (an import's: the other browser's copy); nil: Dew's or the puzzle.
  var iconFile: URL? { get }
  /// The sentence above the lines, when not the usual "It asks to:".
  var message: String? { get }
  /// Called if Chrome's dialog went away unanswered (the extension's page closed): the app's prompt goes too.
  var onEnd: (@MainActor () -> Void)? { get set }
  /// Allow (permissions) / Remove (removal), or Deny / Cancel.
  func respond(allow: Bool)
}

public enum ExtensionPopupPresentation: Sendable {
  /// Dew-docked presentation (right panel / centered card): the engine returns a handle hosting the popup page.
  case hosted
  /// Chrome's native action bubble, anchored at a screen point (correct activeTab semantics).
  /// NOTE: CDP Extensions.triggerAction crashed the browser when tried; engines must throw until a safe path is proven.
  case native(anchorInScreen: NSPoint)
}

/// An extension's side panel for a page (`chrome.sidePanel`).
public struct ExtensionSidePanelOptions: Hashable, Sendable {
  /// The panel page (chrome-extension://<id>/<path>).
  public var url: URL
  /// From options for that page (`sidePanel.setOptions({tabId})`): the page's own panel, shown only with it. Else the
  /// extension's default panel, which stays as the page in front changes.
  public var isPageSpecific: Bool
  /// False on a private page where the extension may not run in incognito yet: it shows only when the person opens it
  /// (which allows the extension there, as opening its popup does), never by itself.
  public var isAllowedHere: Bool
  public init(url: URL, isPageSpecific: Bool, isAllowedHere: Bool = true) {
    self.url = url
    self.isPageSpecific = isPageSpecific
    self.isAllowedHere = isAllowedHere
  }
}

/// What the engine knows of an extension's side panel for a page.
public enum ExtensionSidePanelLookup: Sendable, Equatable {
  case panel(ExtensionSidePanelOptions)
  /// None there (or disabled there, or not on a private page for an extension that may not run in incognito).
  case none
  /// The engine doesn't know the page yet (just made) or the extension: ask again later.
  case unknown
}

/// An extension's `chrome.debugger` session: the extension controlling a page (or a worker) through the DevTools
/// protocol.
public struct ExtensionDebuggerSession: Hashable, Sendable {
  public let id: Int
  public let extensionID: String
  /// The extension's name, as its manifest gives it.
  public let name: String
  /// The page it's on; nil for a target that isn't a page of the app's (a worker, the extension's own background page).
  public let browser: BrowserID?
  /// The target's DevTools type ("page", "iframe", "worker", "service_worker", "background_page", "other").
  public let targetKind: String

  public init(id: Int, extensionID: String, name: String, browser: BrowserID?, targetKind: String) {
    self.id = id
    self.extensionID = extensionID
    self.name = name
    self.browser = browser
    self.targetKind = targetKind
  }
}

/// An extension asking for its side panel (Chrome's own side panel never shows when the engine delivers these).
@MainActor public struct ExtensionSidePanelRequest {
  public enum Kind: Sendable, Equatable {
    /// A click on its action with `openPanelOnActionClick`.
    case toggle
    /// `sidePanel.open()` (Chrome checked the user gesture).
    case open
    /// `sidePanel.close()`.
    case close
  }
  /// Which panel Chrome means.
  public enum Scope: Sendable, Equatable {
    /// The one the page's options give.
    case fromOptions
    /// The page's own (`sidePanel.open({tabId})` with options for that page).
    case page
    /// The extension's default panel (`sidePanel.open({windowId})`, or a page without options of its own).
    case window
  }
  public var kind: Kind
  public var extensionID: String
  /// The page it's for (the page a popup or panel asking is for).
  public var tab: any BrowserHandle
  public var scope: Scope
  public init(kind: Kind, extensionID: String, tab: any BrowserHandle, scope: Scope) {
    self.kind = kind
    self.extensionID = extensionID
    self.tab = tab
    self.scope = scope
  }
}

@MainActor public protocol ExtensionsController: AnyObject {
  /// Developer mode's extension diagnostics (`DeveloperExtensionReport`): runs `script` in the engine's extension
  /// management page (Chrome's chrome://extensions, with `chrome.developerPrivate`), awaiting a promise; its JSON value.
  func evaluateInManagementPage(_ script: String) async throws -> String?
  /// Installed extensions for the shared profile.
  var installed: [ExtensionInfo] { get }
  /// Whether `installed` is Chrome's list: false until the first listing after launch, and after a failed one (then
  /// `installed` is empty, not "nothing installed").
  var isInstalledListCurrent: Bool { get }
  /// Called on main after `installed` changes (install, uninstall, enable, update).
  var onChange: (@MainActor () -> Void)? { get set }
  func refresh() async
  func setEnabled(_ id: String, enabled: Bool) async throws
  /// Grants what an extension's update asks for (`ExtensionInfo.newPermissions`) and turns it on in Chrome: the user
  /// answered Dew's prompt. `version`: the version whose permissions the prompt showed; refused (throws) when the
  /// extension is another version by then (an update came in under the prompt), so it never gets what the user didn't
  /// see. nil: whatever version it is. Throws when it's still off afterwards.
  func acceptNewPermissions(_ id: String, version: String?) async throws
  func uninstall(_ id: String) async throws
  func loadUnpacked(at url: URL) async throws -> String
  /// Current action state of an extension for a tab (nil if the extension has no action).
  func actionState(_ id: String, for tab: any BrowserHandle) -> ExtensionActionState?
  /// The extensions' "Activate the extension" shortcuts in `tab`'s profile, as Chrome has them now (a key set or cleared
  /// at dew://extensions/shortcuts counts at once). Empty when the engine has none to read.
  func actionShortcuts(for tab: any BrowserHandle) -> [ExtensionActionShortcut]
  /// Goes up whenever `actionShortcuts` may answer differently for the same page (a key set, cleared or assigned at
  /// install, in any profile): an unchanged value means a read made before is still current.
  var keyBindingsRevision: Int { get }
  /// Whether `actionState` is the extension's live state (setIcon, setBadgeText, …) and `onActionChange` reports its
  /// changes. False: the manifest's title and icon, no badge.
  var reportsActionChanges: Bool { get }
  /// Called on main when an extension's action state changed: for one page (a navigation clears a page's own values),
  /// or for every page without values of their own (`nil`).
  var onActionChange: (@MainActor (_ extensionID: String, _ browser: BrowserID?) -> Void)? { get set }
  /// Called when an extension asks to be installed (Web Store). Unset → engine default behavior.
  var onInstallRequest: (@MainActor (any ExtensionInstallRequest) -> Void)? { get set }
  /// Called when an extension asks for something Chrome confirms (permissions.request, uninstallSelf). Unset → "no".
  var onExtensionPrompt: (@MainActor (any ExtensionPromptRequest) -> Void)? { get set }
  /// Opens the extension's action for `tab`, as a click on it. `.hosted` returns a handle to embed (the popup page), or
  /// nil when the action ran without a popup (`action.onClicked`); `.native` returns nil.
  func openAction(_ id: String, for tab: any BrowserHandle, presentation: ExtensionPopupPresentation) async throws -> (any BrowserHandle)?
  var webStoreURL: URL { get }
  /// An extension asks to show its popup over `tab` (`chrome.action.openPopup()`): `tab` is the page in front of the
  /// window Chromium takes as current. Return false to refuse (the extension's call fails, as Chrome's does for a window
  /// that isn't in front). True: call `open` once; it opens the popup page without running the action and returns its
  /// handle to embed, as `openAction(.hosted)` does (nil if it couldn't). Unset → refused.
  var onPopupRequest: (@MainActor (_ extensionID: String, _ tab: any BrowserHandle,
                                   _ open: @escaping @MainActor () async -> (any BrowserHandle)?) -> Bool)? { get set }
  /// Installs a Chrome Web Store extension by its id with nothing shown (no store page, no prompt), as a real store
  /// install that updates from the store. `manifest`: its manifest.json (another browser's copy will do: an older
  /// version matches as long as the current one asks for no permission it lacks). `result` says why when it didn't.
  func installFromWebStore(_ id: String, manifest: String, name: String) async -> (installed: Bool, result: String)
  /// The Chromium profile's folder on disk once it's ready (an isolated one not open yet is opened, as a workspace on it
  /// would); nil when it has none (no account's profiles open, quitting). An import puts an extension's own data there
  /// before installing it (`ImportExtensionDataSeeding`).
  func profileFolder(for profile: ProfileKind) async -> URL?
  /// Extensions a workspace with separate cookies should have active, by its isolated profile id
  /// (`ProfileKind.isolated(id:)`). The engine installs them into that profile from the shared profile's copies
  /// (a Web Store install for store extensions, the same directory for unpacked ones), enables them, disables the
  /// other shared extensions there and removes extensions the shared profile no longer has — when the profile loads
  /// and after `isolatedProfileExtensionsDidChange()`. Extension data (e.g. a password manager's login) stays per
  /// profile. Unset → isolated profiles get no extensions.
  var isolatedProfileExtensions: (@MainActor (String) -> Set<String>)? { get set }
  /// Re-applies `isolatedProfileExtensions` to the loaded isolated profiles (scope / install changes).
  func isolatedProfileExtensionsDidChange()

  // MARK: The browser's own password saving

  /// Extensions that turned the browser's own password saving off and hold it so
  /// (`chrome.privacy.services.passwordSavingEnabled` set to false: a password manager making itself the default), in
  /// any loaded profile but a private page's.
  var passwordSavingControllers: Set<String> { get }
  /// Called on main when `passwordSavingControllers` changed.
  var onPasswordSavingControllersChange: (@MainActor () -> Void)? { get set }

  // MARK: Extensions controlling pages (`chrome.debugger`)

  /// The engine reports extensions' `chrome.debugger` sessions (`onDebuggerAttach` / `onDebuggerDetach`); false: none is
  /// reported.
  var reportsDebuggerSessions: Bool { get }
  /// A session attached, asked inside the engine's attach: answer at once. False refuses it (the extension's attach
  /// fails). Unset: every session goes ahead.
  var onDebuggerAttach: (@MainActor (ExtensionDebuggerSession) -> Bool)? { get set }
  /// A session told to `onDebuggerAttach` ended, whichever way it went.
  var onDebuggerDetach: (@MainActor (_ sessionID: Int) -> Void)? { get set }
  /// Ends a session as the person's cancel: the extension hears `chrome.debugger.onDetach` ("canceled_by_user").
  /// False when it's gone already.
  @discardableResult func detachDebugger(_ sessionID: Int) -> Bool

  // MARK: Side panels (`chrome.sidePanel`; the app shows them)

  /// The engine hands extension side panels to the app (`onSidePanelRequest`); false: they don't show at all.
  var supportsSidePanels: Bool { get }
  /// An extension asks to open, close or toggle its side panel.
  var onSidePanelRequest: (@MainActor (ExtensionSidePanelRequest) -> Void)? { get set }
  /// An extension changed its side panel options (`sidePanel.setOptions`): for that page, or nil for its default ones.
  var onSidePanelOptionsChange: (@MainActor (_ extensionID: String, _ tab: (any BrowserHandle)?) -> Void)? { get set }
  /// The side panel the extension has for `tab` (`sidePanel(_:for:)` when only a panel matters).
  func sidePanelLookup(_ id: String, for tab: any BrowserHandle) -> ExtensionSidePanelLookup
  /// A click on the extension's action toggles its side panel on `tab` (`openPanelOnActionClick`).
  func sidePanelOpensOnAction(_ id: String, for tab: any BrowserHandle) -> Bool
  /// Opens the panel page `url` in a handle to embed, in `tab`'s profile: its "current window" is the page in front.
  func openSidePanel(_ id: String, url: URL, for tab: any BrowserHandle) async throws -> any BrowserHandle
  /// The app showed (`opened`) or hid the panel `url` for `tab`: the extension hears `sidePanel.onOpened` / `onClosed`.
  func sidePanelDidChange(_ id: String, url: URL, for tab: any BrowserHandle, isPageSpecific: Bool, opened: Bool)
}

public enum ContentSettingKind: String, Sendable, CaseIterable {
  case camera, microphone, geolocation, notifications, autoplay, popups, ads, javascript, clipboard, screenCapture
  /// Sites' own sign-in prompts through FedCM (One Tap; Chromium's FEDERATED_IDENTITY_API): Settings › Websites
  /// "Sign-in prompts". A sign-in button the person clicks isn't held back by it.
  case signInPrompts
}
public enum ContentSettingValue: Sendable { case `default`, allow, block, ask }

/// An embedded site's storage-access grant on a top-level site (pending patch 0054): `site` is the embedded schemeful
/// site ("https://google.com"); `expires` nil when it's kept until removed.
public struct StorageAccessGrant: Sendable, Equatable {
  public let site: String
  public let expires: Date?
  public init(site: String, expires: Date?) { self.site = site; self.expires = expires }
}

/// Why the engine refused a frame's `requestStorageAccess()` without asking.
public enum StorageAccessRefusal: Int, Sendable {
  case other = 0
  /// Cookies are blocked for the frame's site.
  case cookiesBlocked = 1
  /// The frame asked without a click in it (Google's sign-in frame after a pop-up).
  case noClick = 2
  /// The frame's site was never visited as a page.
  case neverVisited = 3
}

// MARK: User scripts

/// JavaScript injected by Dew into pages (main world). Scripts may call
/// `window.dew.postMessage(name, body)` which arrives at `BrowserHandleDelegate.didReceiveScriptMessage`.
public struct UserScript: Sendable, Hashable {
  public enum InjectionTime: Sendable, Hashable { case documentStart, documentEnd }
  public var name: String
  public var source: String
  public var injectionTime: InjectionTime
  public var allFrames: Bool
  /// Chrome-style match patterns ("<all_urls>", "https://*.google.com/*"); empty = all http(s) pages.
  public var matches: [String]
  /// Code this script needs before its own, shared by `name` with other scripts that need it (the field detector
  /// under the login and the address / card scripts). `source` is then the script's own code alone; `fullSource` is
  /// both, as one script.
  public var prelude: Prelude?
  /// Also runs in a blank, srcdoc or blob frame (a fresh iframe), matched by the origin it inherits from the page that
  /// made it; else only in http(s) frames. A frame with an opaque origin (data:, sandboxed) gets nothing.
  public var matchAboutBlank: Bool
  public init(name: String, source: String, injectionTime: InjectionTime = .documentEnd, allFrames: Bool = false, matches: [String] = [],
              prelude: Prelude? = nil, matchAboutBlank: Bool = false) {
    self.name = name; self.source = source; self.injectionTime = injectionTime; self.allFrames = allFrames; self.matches = matches
    self.prelude = prelude; self.matchAboutBlank = matchAboutBlank
  }

  /// The prelude, then the script: what a frame runs for this script when no other script brought the prelude.
  public var fullSource: String { prelude.map { $0.source + ";\n" + source } ?? source }

  /// A prelude shared by several scripts. The CEF engine sends its source once per script list and, in each frame
  /// (main world), evaluates it once, on its own, right before the first document-start script that names it, applies
  /// to the frame and isn't skipped (`DEW_ENGINE_SKIP_SCRIPTS`): a frame running two such scripts parses it once, not
  /// twice, and one script's error (a syntax error included) stops neither the prelude nor the other script. With no
  /// such script in a frame it isn't evaluated there. A document-end script brings its prelude into its own
  /// DOMContentLoaded run unless an earlier script brought it already; there the two share one evaluation, so the
  /// error rule above covers document-start scripts only (no Dew script that names a prelude runs at document end).
  /// Scripts naming one prelude give the same source (a different one is logged, and the first sent is kept),
  /// and a prelude stays harmless when run twice (another engine may run `fullSource` per script).
  public struct Prelude: Sendable, Hashable {
    public var name: String
    public var source: String
    public init(name: String, source: String) { self.name = name; self.source = source }
  }
}

// MARK: Engine

@MainActor public protocol BrowserEngineDelegate: AnyObject {
  /// Where to save a download (no dialog). Return nil for the default (~/Downloads with "name (1).ext" de-dup); a
  /// directory URL gets the de-duplicated name inside it.
  func engine(_ engine: any BrowserEngine, destinationFor suggestedFilename: String, mimeType: String) -> URL?
  /// "Ask me first": return true to choose the folder asynchronously, then call `completion` with a directory (the engine
  /// de-duplicates the name inside it) or nil to cancel. Asked before `destinationFor`; false = use `destinationFor`.
  func engine(_ engine: any BrowserEngine, chooseDestinationFor suggestedFilename: String, mimeType: String,
              completion: @escaping @MainActor (URL?) -> Void) -> Bool
  /// Whether `browser` never downloads (`TabRuntime.refusesDownloads`): asked as a download starts, before
  /// `chooseDestinationFor`; true cancels it before anything is asked, saved or shown.
  func engine(_ engine: any BrowserEngine, refusesDownloadFrom browser: BrowserID) -> Bool
  func engine(_ engine: any BrowserEngine, didStartDownload item: any DownloadItem)
  func engine(_ engine: any BrowserEngine, downloadDidUpdate item: any DownloadItem)
  /// A browser created outside any page's control (e.g. extension `chrome.tabs.create`). The app should adopt it as a tab.
  func engine(_ engine: any BrowserEngine, didCreateUnparentedBrowser browser: any BrowserHandle, disposition: OpenDisposition)
}

/// Page appearance, independent of Magic's page-driven native palette.
public enum BrowserColorScheme: Sendable {
  case system, light, dark
}

/// The outcome of clearing website data. Older engines can clear cookies even when some storage cannot be cleared.
public enum WebsiteDataClearResult: Equatable, Sendable {
  case cleared, partial, failed

  public var cookiesCleared: Bool { self != .failed }
}

/// An engine with Dew's own passkey store (the CEF one with patch 0067).
@MainActor public protocol PasskeyStoreEngine: AnyObject {
  var passkeyStoreAvailable: Bool { get }
  func installPasskeyStore(_ store: (any PasskeyStoreHost)?)
}

/// Asked before the Picture-in-Picture window's own minimize or close closes it (`BrowserEngine.setPictureInPictureCloseHandler`):
/// `pause` is true for close, and the answer says whether the handler took the close and will call `close`.
public typealias PictureInPictureCloseHandler = @MainActor (_ pause: Bool, _ close: @escaping @MainActor () -> Void) -> Bool

@MainActor public protocol BrowserEngine: AnyObject {
  var delegate: (any BrowserEngineDelegate)? { get set }
  var extensions: any ExtensionsController { get }
  /// Dew's passkey gate runs inside the engine (Chromium patch 0049) for every page, one without Dew's scripts too.
  var nativePasskeyGateActive: Bool { get }
  /// Hidden pages can be freed in place, keeping their history (`BrowserHandle.discard`); without it a page is freed by
  /// closing its browser and reopens at its URL only.
  var canDiscardPages: Bool { get }
  /// The engine is activating a page for Chromium while one of the app's text fields has the keys (`DewEngineCore
  /// holdsPageFocus`): a page taking the keys now would end that field's editing, so the window refuses it.
  var holdsPageFocus: Bool { get }
  /// Pages can draw `<select>` and other popups themselves (`BrowserHandle.keepPopupsInPage`); without it a `<select>`
  /// opens a native menu.
  var canKeepPopupsInPage: Bool { get }
  /// Pages give Chromium's Annotated Page Content (`BrowserHandle.pageContent`); without it `dew snapshot` can't see into
  /// another site's frames.
  var canReadPageContent: Bool { get }
  /// Extensions allowed in incognito see private pages (Chromium patch 0052): a web page one opens from a private page
  /// is made in that page's own context. Without it, `TabRuntime.unparented` keeps its old handling of a kept profile's
  /// tab over a private workspace, so people see no change until a release engine carries the patch.
  var extensionsSeePrivatePages: Bool { get }
  /// e.g. "Chromium 158.0.8127.18 (CEF 158.0.3+g8c29be2+chromium-158.0.8127.18)".
  var versionDescription: String { get }
  func createBrowser(_ config: BrowserConfig) -> any BrowserHandle
  /// Ends one of the engine's renderer processes now (Task Manager's End process): only a child process of this app, and
  /// only the one that started at `startTime` (`ri_proc_start_abstime`: a pid used again since is another process).
  /// Every page in it hears `RenderTermination.endedStuck`, as for a stuck page Dew ended, never a crash: shown, it
  /// loads again at once; hidden, when it's next shown. False when it isn't one the engine may end, or is already gone.
  func endRendererProcess(_ pid: Int32, startTime: UInt64) -> Bool
  /// Scripts injected into every browser created after the call (and into new documents of existing ones).
  func setUserScripts(_ scripts: [UserScript])
  func clearWebsiteData(profile: ProfileKind) async -> WebsiteDataClearResult
  /// Whether `host` only allows secure connections in `profile` (HSTS: the engine's preload list and what sites asked
  /// for there; a private profile, or one the engine hasn't loaded, gets the preload list only). False when the engine
  /// can't say.
  func requiresSecureConnections(host: String, profile: ProfileKind) async -> Bool
  /// Clears the profile's cookie jar, including cookies of sites with no open page, and flushes the change to disk.
  func clearCookies(profile: ProfileKind) async -> Bool
  /// Import cookies (SigmaOS / other browsers) into a profile.
  func setCookies(_ cookies: [HTTPCookie], profile: ProfileKind) async -> Int
  /// Stores engine-neutral cookies in a profile with every attribute the engine keeps and returns how many were
  /// stored. Apply `ChromiumCookieRules.prepare` first. CEF keeps host-only vs domain, path, Secure, HttpOnly, SameSite
  /// and expiry; creation / last-access time become the import time and priority becomes medium (docs/cookies.md).
  func importCookies(_ cookies: [CookieRecord], profile: ProfileKind) async -> Int
  /// Every cookie in a profile's store, expired ones excluded (engine → model, docs/cookies.md). CEF reports partitioned
  /// (CHIPS) cookies without their partition key.
  func allCookies(profile: ProfileKind) async -> [CookieRecord]
  /// Lists stored website data on demand, including sites with no open page.
  func websiteDataInventory(profile: ProfileKind) async -> WebsiteDataInventory
  /// Writes a profile's pending cookie changes to disk.
  func flushCookies(profile: ProfileKind) async
  /// Deletes cookies and site storage for the selected site keys in one profile.
  /// Engines without storage-aware filtering can report partial coverage.
  @discardableResult
  func deleteWebsiteData(sites: [String], profile: ProfileKind) async -> WebsiteDataClearResult
  /// Per-origin content setting (camera, mic, geolocation, notifications, autoplay, popups, ads…). Camera / microphone
  /// also go to the origins of that site (host with or without "www.") a prompt was answered for in the profile (http,
  /// another port): the app's settings for a site reach its prompts' answers.
  func setContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind)
  /// Back to `.default` where the setting still is `value` (a removed site row's own value: a prompt's answer given since
  /// stays). Camera / microphone: also for the origins of that site a prompt was answered for, as `setContentSetting`.
  func clearContentSetting(_ kind: ContentSettingKind, origin: URL, ifCurrently value: ContentSettingValue, profile: ProfileKind)
  /// `origin` only (not the other origins of its site), and only when what applies there differs: the app's settings for
  /// a site brought to an origin as it asks — not an edit, so answers pending there stay valid.
  func reconcileContentSetting(_ kind: ContentSettingKind, origin: URL, value: ContentSettingValue, profile: ProfileKind)
  /// The content setting that applies to `origin` now: its own, else the profile's default (`.default`: unknown).
  /// Camera / microphone also hold what the site's prompts were answered (not in the site's settings row).
  func contentSetting(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> ContentSettingValue
  /// Camera / microphone `origin` has for this visit only (Chrome's "Allow this time", Chromium patch 0033):
  /// `contentSetting` reads it as `.allow`, but nothing keeps it and it ends with the visit. False otherwise, and on an
  /// engine without the patch.
  func contentSettingIsAllowedOnce(_ kind: ContentSettingKind, origin: URL, profile: ProfileKind) -> Bool
  /// The origins in `profile` that asked for the camera or microphone or had either set (a page's own origin, an
  /// extension's `chrome-extension://<id>/`): where a kept answer may be. Empty on an engine that doesn't keep them.
  func mediaOrigins(profile: ProfileKind) -> [URL]
  /// Runs `block` once `profile` has loaded (Chromium reads a profile's settings only then; its content settings read
  /// as the default before): at once when it has, else when it's ready. On an engine without profiles: at once.
  func whenProfileReady(_ profile: ProfileKind, run block: @escaping @MainActor () -> Void)
  /// Delete an isolated profile's data (profile deleted): its browsers close, its cookies and cache go at once and its
  /// folder, site storage too, at the next launch; an incognito context: close its browsers.
  /// Cookie / data calls on an incognito context that doesn't exist (no open page) do nothing and never create one.
  func deleteProfileData(_ profile: ProfileKind) async
  /// Third-party cookies in every profile (Preferences › Advanced "Third-party cookies"; Chrome's "Block third-party
  /// cookies"). Applied to the profiles already loaded and to every profile created later.
  func setThirdPartyCookiesAllowed(_ allowed: Bool)
  /// FedCM is on (Chromium patch 0055): sites can sign you in with Google and the like through
  /// Chromium's bubble, and Settings › Websites "Sign-in prompts" (`ContentSettingKind.signInPrompts`) applies.
  var supportsSignInPrompts: Bool { get }
  /// A page's DevTools can be kept in a window of its own (`BrowserHandle.keepDevToolsInOwnWindow`; the pending update
  /// of Chromium patch 0057): a sign-in pop-up's page is inspected only with it.
  var keepsDevToolsInOwnWindow: Bool { get }
  /// Service and shared workers start with their site's "User agent" setting's user agent and client hints (pending Chromium
  /// patch 0076, export `dew_worker_user_agents_v1`): false without it, and they start with the engine's own.
  var supportsWorkerUserAgents: Bool { get }
  /// Pages' navigations take their site's "User agent" in the engine too (pending Chromium patch 0076, export
  /// `dew_site_user_agent_navigations_v1`, on with the worker table): the page's per-page override from its first
  /// request, out-of-process frames included, so the app sets no DevTools override and holds no navigation for it.
  var decidesSiteUserAgents: Bool { get }
  /// The user agents service and shared workers start with, per site: in profiles on disk, or off the record (private
  /// pages). Replaces the last table; a worker that runs keeps the one it started with. Nothing without the patch.
  func setWorkerUserAgents(_ table: WorkerUserAgentTable, offTheRecord: Bool)
  /// Third-party cookies on one site while they're blocked everywhere (pending Chromium patch 0054): false without it.
  var supportsThirdPartyCookiesPerSite: Bool { get }
  /// Allows third-party cookies while `site`'s site is the page (Chrome's "allow on this site"), or takes that back.
  /// false when it couldn't (no patch; a private profile with no page open).
  @discardableResult
  func setThirdPartyCookies(_ allowed: Bool, onSite site: URL, profile: ProfileKind) -> Bool
  func areThirdPartyCookiesAllowed(onSite site: URL, profile: ProfileKind) -> Bool
  /// The schemeful sites ("https://fancode.com") where they're allowed by a site exception.
  func thirdPartyCookieSites(profile: ProfileKind) -> [String]
  /// The embedded sites that may use their cookies on `site`'s site for a while (a login pop-up's grant, or a prompt's).
  func storageAccessGrants(onSite site: URL, profile: ProfileKind) -> [StorageAccessGrant]
  @discardableResult
  func revokeStorageAccess(for embeddedSite: String, onSite site: URL, profile: ProfileKind) -> Bool
  /// Page color scheme in every existing and future profile, including incognito.
  func setColorScheme(_ scheme: BrowserColorScheme)
  /// Default of a content setting for every site in every profile (Preferences › Websites › Default, "Notifications
  /// from webpages: Never"). Per-site settings keep precedence; `.default` restores the engine's own default. Applied
  /// to the profiles already loaded and to every profile created later (not incognito).
  func setDefaultContentSetting(_ kind: ContentSettingKind, value: ContentSettingValue)
  /// Corners of the engine's own video Picture-in-Picture window (the app matches its pages' corners). Applies to PiP
  /// windows opened afterwards.
  func setPictureInPictureCorners(radius: CGFloat, continuous: Bool)
  /// The engine's video Picture-in-Picture window asks `handler` before its own minimize or close closes it: `handler`
  /// gets whether the video pauses (close) and a `close` that closes the window, and answers whether it took the close
  /// (then it calls `close`, once; Chromium patch 0094). Back to tab isn't asked. False: the engine has no such hook,
  /// and the window closes at once as before. Nil removes the handler.
  @discardableResult
  func setPictureInPictureCloseHandler(_ handler: PictureInPictureCloseHandler?) -> Bool
  /// Protected playback's failure watch in Chromium's pages (WebKit routing's funnel):
  /// off, the media observer installs none of its EME hooks. Pages made from then on get it. Default: nothing.
  func setProtectedPlaybackWatch(_ on: Bool)
  /// While `window`'s shell slides, its pages' hidden engine windows don't follow every frame of the slide; released,
  /// they move once (`DewBrowser.setGhostMovesHeld`). An engine without such windows does nothing.
  func setPageWindowMovesHeld(_ held: Bool, in window: NSWindow)
  /// While `window` is brought forward from another desktop, its pages' hidden engine windows are off it (macOS doesn't
  /// go to the desktop of a window with a child window attached); let go, they're attached again as when their page is
  /// shown (`DewBrowser.setGhostsOff`). An engine without such windows does nothing.
  func setPageWindowsOff(_ off: Bool, of window: NSWindow)
  /// Another account's data in this process, first half: every page closes, the
  /// engine's internal ones too, and the profiles in use flush their cookies and are let go. Nothing is made until
  /// `openProfiles(ofAccount:)`. An engine without profiles of each account's own only closes its pages.
  func closeAccountProfiles() async
  /// Second half: from now on the shared and isolated profiles are `account`'s (its folder's name).
  func openProfiles(ofAccount account: String)
  /// Close all browsers, flush cookies/storage, tear down Chromium. Called on quit.
  func shutdown() async
  /// Starts the engine's external message pump if deferred at launch (idempotent; no-op for mock engines).
  func startMessagePump()
  /// Runs a brief bounded turn of the engine's external message pump during cold launch so newly created browsers
  /// dispatch renderer spawn and initial navigation before main-window setup blocks the main thread.
  func pumpLaunchWork()
  /// Same as `pumpLaunchWork()` with an explicit millisecond budget.
  func pumpLaunchWork(budgetMs: Double)
  /// Pumps Chromium's UI thread for up to `budgetMs` until the open account's async profile context has initialized
  /// so cold-launch early browser creation executes immediately instead of queuing behind shell initialization.
  @discardableResult func pumpUntilAccountProfileReady(budgetMs: Double) -> Bool
}

public extension BrowserEngine {
  /// Dew keeps its own passkeys (Chromium patch 0067 with 0029): `setPasskeyStore` answers sites' WebAuthn.
  /// Chromium's engine answers it, under an account's scope and beside WebKit (`underlying`).
  var supportsPasskeyStore: Bool { (underlying as? any PasskeyStoreEngine)?.passkeyStoreAvailable ?? false }
  /// The store that answers (nil: every call fails at once).
  func setPasskeyStore(_ store: (any PasskeyStoreHost)?) { (underlying as? any PasskeyStoreEngine)?.installPasskeyStore(store) }
  func startMessagePump() {}
  func pumpLaunchWork() {}
  func pumpLaunchWork(budgetMs: Double) { pumpLaunchWork() }
  @discardableResult func pumpUntilAccountProfileReady(budgetMs: Double) -> Bool { true }
}
