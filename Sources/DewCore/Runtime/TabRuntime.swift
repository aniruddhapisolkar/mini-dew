import AppKit
import CFNetwork
import Darwin
import Foundation
import Observation
import os

/// UI hooks the runtime needs from the app (prompts, popups, downloads, keyboard). All optional.
@MainActor
public protocol TabRuntimeHost: AnyObject {
  /// A page-initiated popup (window.open with features) should be shown in the popup modal for `source`.
  func presentPopup(_ popup: any BrowserHandle, for source: BrowserTab)
  /// An extension's own popup window (`chrome.windows.create({type: 'popup'})`) was just presented, not a page's sign-in
  /// pop-up and not one moved or shown again: the popup hanging from its icon closes, as in Chrome.
  func extensionWindowDidOpen()
  /// The page in the Peek `popup` went full screen (a video's full-screen button, `requestFullscreen()` after a click):
  /// the host makes it a page of its own, where a ⌘-click would have put it, and it goes full screen from there
  /// Called a turn after the engine's report, never inside it.
  func peekWentFullScreen(_ popup: any BrowserHandle)
  /// A popup's browser closed (window.close()).
  func popupDidClose(_ popup: any BrowserHandle)
  /// Document PiP window (documentPictureInPicture.requestWindow()).
  func presentPictureInPictureWindow(_ browser: any BrowserHandle, for source: BrowserTab?)
  /// A link in `source` wants a new tab while `source` is popped out in its mini-window ("Open subpage?").
  /// Return true when the host asks the user; it then calls `decide(true)` once the
  /// mini-window is closed (open the subpage in the main window) or `decide(false)` (drop it). False: open as usual.
  func confirmSubpage(from source: BrowserTab, decide: @escaping @MainActor (Bool) -> Void) -> Bool
  /// The page whose popup (a sign-in window, a Peek) is on top in the key window, if any: a page an extension opens
  /// then shows over that popup (`TabRuntime.unparented`).
  func pageWithPopupShown() -> BrowserTab?
  /// The pop-up on top in the key window (a Peek, a sign-in window), if any: an extension's popup window opened or
  /// brought forward over a Peek shows above it (`TabRuntime.extensionWindowPlace`).
  func popupInFront() -> (any BrowserHandle)?
  /// An extension's popup window shown for `source` now (`TabRuntime.extensionWindowWantsFront`, a Peek going): its
  /// card leaves the list it was in, unanswered, with the questions over it its own document asked (a pop-up's questions
  /// are filed as its opener's; its page's own stay with the page), and they show on top of `source`'s (or its Peek's)
  /// list, asked as `source`'s.
  func movePopup(_ popup: any BrowserHandle, to source: BrowserTab)
  /// The mini-window showing `tab` comes forward (an extension bringing forward its window sent there): only among Dew's
  /// windows on the desktop showing, with Dew active; never Dew with it, or the person to another desktop.
  func bringMiniWindowForward(of tab: BrowserTab)
  /// `tab`'s workspace changed its page in a window that isn't the active one (`TabRuntime.pageAskedToBeShown`): that
  /// window shows it, where it is.
  func refreshWindow(showing tab: BrowserTab)
  /// The engine asked to bring `tab` forward while it has a floating video or Document Picture-in-Picture window
  /// (`ActivationReason.pictureInPictureReturn`: its back to tab, and also the page's `window.focus()` or an extension's
  /// `tabs.update` meanwhile), or just after a click on its site's notification (`SiteNotificationClicks`): the window
  /// showing it comes forward, out of the Dock if it was minimized, and Dew with it, on its desktop
  /// (`TabRuntime.activationRequested`).
  func bringPageForward(_ tab: BrowserTab)
  /// The page in the mini-window in focus, if any (the key one; behind another app, the one that was key last): an
  /// extension's popup window then shows over it (`TabRuntime.unparented`).
  func pageInFocusedMiniWindow() -> BrowserTab?
  /// The page in focus in the active main window (its focused pane's), if any: an extension's popup window shows over
  /// it when no mini-window or popup comes first (`TabRuntime.unparented`).
  func pageInFocusedWindow() -> BrowserTab?
  /// A page's questions; `tab` is the asking page's (`TabRuntime.askingTab(for:)`: a popup's are its opener's), `browser`
  /// the one that asked (a pop-up over a Peek's show over it: `isOverPeek`).
  func present(jsDialog: any JSDialogRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?) -> Bool
  func present(permission: any PermissionRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?)
  func present(mediaCapture: any MediaCaptureRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?)
  func present(httpAuth: any HTTPAuthRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?)
  func present(fileChooser: any FileChooserRequest, for tab: BrowserTab?)
  func present(externalProtocol: any ExternalProtocolRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?)
  /// A site's device chooser (WebUSB, WebHID, Web Serial, Web Bluetooth) and its questions about files on the Mac.
  func present(deviceChooser: any DeviceChooserRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?)
  func present(fileAccess: any FileAccessQuestion, for tab: BrowserTab?, asking browser: (any BrowserHandle)?)
  /// A site's passkey request that needs the person (a phone or a security key).
  func present(passkey: any PasskeyRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?)
  /// Keyboard pipeline. Return true if the app handled the key.
  func handleKeyEvent(_ event: NSEvent, from tab: BrowserTab?, isPreDispatch: Bool) -> Bool
  /// "Ask me first" downloads: ask for a folder (nil cancels the download).
  func chooseDownloadFolder(for suggestedFilename: String, completion: @escaping @MainActor (URL?) -> Void)
  func downloadStarted(_ item: any DownloadItem)
  func downloadUpdated(_ item: any DownloadItem)
  func linkHovered(_ url: URL?, in tab: BrowserTab?)
  /// A link from another app redirected before its first page loaded (`TabLiveState.openingFromExternalLink`).
  func externalLinkDidRedirect(_ tab: BrowserTab)
  /// A click on a page in a mini-window took it to `clicked` (`TabLiveState.miniWindowClickedURL`).
  func miniWindowPageDidNavigate(_ tab: BrowserTab, clicked: URL)
  /// The page's document that asked its questions (a site permission, the camera) is gone: another document committed
  /// (a reload, a link), or its browser closed or was freed. Its questions go, answered as a click beside them is.
  func pageQuestionsEnded(of tab: BrowserTab)
  /// An engine-driven activation or foreground foreign tab (`Target.activateTarget`, `window.focus()`, `Target.createTarget`)
  /// already hopped off the engine callback; flush displayed tabs now instead of waiting another turn or hitting burst debounce.
  func flushDisplayedTabsImmediately()
  /// Undo of a Peek closed because its window went to another page (`TabRuntime.closePeek(_:windowMovedOn:)`), once it
  /// went back to `source`: `reopen` (the Peek again) runs once the window showing `source` shows it in a pane, now
  /// (after showing the window's pages at once) or when its side pane, still opening, does; not at all if another page is
  /// gone to first, the page goes, or the pane's open is called off.
  func reopenPeek(over source: BrowserTab, _ reopen: @escaping @MainActor () -> Void)
  /// Pages that asked before Dew leaves them (`TabRuntime.askBeforeLeaving`): the one question, to show and answer.
  func ask(leaving question: LeaveQuestion)
  /// `tab` never asks before it's left: a job's page, whose work must not wait on a question nobody is there to answer.
  func leavesWithoutAsking(_ tab: BrowserTab) -> Bool
  /// Dew is quitting or opening another account's data: a question the engine takes down then (its pages closing) drops
  /// its action rather than running it.
  var isEnding: Bool { get }
}

public extension TabRuntimeHost {
  func presentPopup(_ popup: any BrowserHandle, for source: BrowserTab) {}
  func extensionWindowDidOpen() {}
  func peekWentFullScreen(_ popup: any BrowserHandle) {}
  func popupDidClose(_ popup: any BrowserHandle) {}
  func presentPictureInPictureWindow(_ browser: any BrowserHandle, for source: BrowserTab?) {}
  func confirmSubpage(from source: BrowserTab, decide: @escaping @MainActor (Bool) -> Void) -> Bool { false }
  func pageWithPopupShown() -> BrowserTab? { nil }
  func popupInFront() -> (any BrowserHandle)? { nil }
  func movePopup(_ popup: any BrowserHandle, to source: BrowserTab) {}
  func bringMiniWindowForward(of tab: BrowserTab) {}
  func refreshWindow(showing tab: BrowserTab) {}
  func bringPageForward(_ tab: BrowserTab) {}
  func pageInFocusedMiniWindow() -> BrowserTab? { nil }
  func pageInFocusedWindow() -> BrowserTab? { nil }
  func present(jsDialog: any JSDialogRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?) -> Bool { false }
  func present(permission: any PermissionRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?) { permission.dismissUnseen() }
  func present(mediaCapture: any MediaCaptureRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?) { mediaCapture.respond(allowed: [], remember: false) }
  func present(httpAuth: any HTTPAuthRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?) { httpAuth.respond(username: nil, password: nil) }
  func present(fileChooser: any FileChooserRequest, for tab: BrowserTab?) { fileChooser.respond(urls: nil) }
  func present(externalProtocol: any ExternalProtocolRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?) { externalProtocol.respond(open: false, remember: false) }
  func present(deviceChooser: any DeviceChooserRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?) { deviceChooser.dismiss() }
  func present(fileAccess: any FileAccessQuestion, for tab: BrowserTab?, asking browser: (any BrowserHandle)?) { fileAccess.respond(.dismiss) }
  func present(passkey: any PasskeyRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)?) { passkey.perform(.cancel) }
  func handleKeyEvent(_ event: NSEvent, from tab: BrowserTab?, isPreDispatch: Bool) -> Bool { false }
  func chooseDownloadFolder(for suggestedFilename: String, completion: @escaping @MainActor (URL?) -> Void) { completion(nil) }
  func downloadStarted(_ item: any DownloadItem) {}
  func downloadUpdated(_ item: any DownloadItem) {}
  func linkHovered(_ url: URL?, in tab: BrowserTab?) {}
  func externalLinkDidRedirect(_ tab: BrowserTab) {}
  func miniWindowPageDidNavigate(_ tab: BrowserTab, clicked: URL) {}
  func pageQuestionsEnded(of tab: BrowserTab) {}
  func flushDisplayedTabsImmediately() {}
  func reopenPeek(over source: BrowserTab, _ reopen: @escaping @MainActor () -> Void) { reopen() }
  /// Nobody to ask: the pages stay.
  func ask(leaving question: LeaveQuestion) { question.answer(leave: false) }
  func leavesWithoutAsking(_ tab: BrowserTab) -> Bool { false }
  var isEnding: Bool { false }
}

/// Binds model tabs to engine browsers: lazy creation, visibility/activation, state mirroring
/// into `BrowserTab` + `TabLiveState`, history recording, the popup decision table, suspension, crash reload.
@MainActor
public final class TabRuntime {
  public let engine: any BrowserEngine
  public let library: BrowserLibrary
  public let actions: BrowserActions
  public let preferences: Preferences
  public let history: HistoryStore?
  /// Saved site rows' Location, Notifications, Auto-Play, Camera and Microphone in every persistent profile a page loads
  /// in; a profile's kept camera / microphone answers merged into rows once.
  public private(set) lazy var savedSiteSettings = SavedSiteContentSettings(
    engine: engine, defaults: preferences.store, rows: { [unowned self] in self.library.pagePreferencesArray },
    mergeMedia: { [unowned self] answers, filled in
      SitePreferenceRules.mergeMediaAnswers(answers, store: LibrarySitePreferenceStore(library: self.library), filled: &filled)
    })
  public weak var host: (any TabRuntimeHost)?
  /// Pages asked before Dew leaves them, for actions running now (`askBeforeLeaving`).
  let pagesAsked = LeavingPages()
  /// Set once the app's quit starts: a page Chromium brings forward as it closes it (Picture in Picture's "back to
  /// tab", `window.focus`) no longer goes to that page, so the current workspace stays the one at the quit.
  public var quitting = false {
    didSet {
      if quitting { discardSpareBrowser() }
    }
  }
  /// Called before every main-frame navigation with the navigating page's tab (nil for browsers without one); returning
  /// true cancels it (the app handled the URL, e.g. a Dew sign-in link).
  public var navigationInterceptor: (@MainActor (URL, UUID?) -> Bool)?
  /// Side-effect-free predicate matching `navigationInterceptor` (e.g. Dew sign-in magic links) so hidden spare
  /// preloads reject intercepted URLs without opening modals or mutating account state.
  public var isInterceptedURL: (@MainActor (URL) -> Bool)?
  /// A tab's main-frame navigation was allowed to start (or go on, redirected) to this URL: called inside the engine's
  /// `OnBeforeBrowse`, before the new document exists (`dew cdp` detaches a client from a page going to a file there).
  public var onMainFrameNavigationStarting: (@MainActor (UUID, URL) -> Void)?
  /// Browsers that never download: true for one of the app's hidden pages (Magic Previews' page loads a ⌘-hovered
  /// link, and a link to a file must not save it). Their downloads are canceled before they're tracked or shown.
  public var refusesDownloads: (@MainActor (BrowserID) -> Bool)?
  /// App items in pages' context menus, per feature (`PageContextMenu.swift`).
  public var contextMenuProviders: [String: PageContextMenuProvider] = [:]
  /// "Set as Profile Photo" in an image's menu, from the backend: shown while `isAvailable` (an account is signed in),
  /// `set` gets the image's URL (`ImageContextMenu.swift`).
  public var profilePhoto: (isAvailable: @MainActor () -> Bool, set: @MainActor (URL) -> Void)?
  /// The person's search engine, for "Search <engine> for" on a selection (`SelectionContextMenu.swift`); Google without it.
  public var searchEngine: (@MainActor () -> SearchEngine)?
  /// A history visit was stored (the app mirrors it into its `HistoryIndex`).
  public var onVisitRecorded: (@MainActor (AddToHistoryUseCase.Result, UUID) -> Void)?
  /// A recorded visit's title arrived later (SPA `pushState` or async title after load).
  public var onHistoryTitleUpdated: (@MainActor (Int64, URL, String) -> Void)?
  /// The engine delivered a page's favicon: the image of the URL (the app keeps it for the next launch).
  public var onFavicon: (@MainActor (BrowserTab, URL, NSImage) -> Void)?
  /// A page's passkey autofill request (Chromium patch 0067): its passkeys for Dew's list under the sign-in field, or nil
  /// when it ended.
  public var onPasskeyAutofill: (@MainActor (_ tabID: UUID, _ passkeys: [PasskeySuggestion]?, _ otherDevice: Bool) -> Void)?
  /// `window.dew.postMessage(name, body)` from an injected page script (body is untrusted page input).
  public var onScriptMessage: (@MainActor (_ name: String, _ body: String, _ origin: URL?, _ isMainFrame: Bool, _ tabID: UUID) -> Void)?
  /// The same from a pop-up's page (no tab of its own: a site's "Sign in" window): the pop-up, and the page that opened it.
  public var onPopupScriptMessage: (@MainActor (_ name: String, _ body: String, _ origin: URL?, _ isMainFrame: Bool,
                                                _ popup: any BrowserHandle, _ openerTabID: UUID) -> Void)?
  /// A pop-up's page started loading a new document (main frame), as `onDocumentLoadStarted` for a tab's.
  public var onPopupDocumentLoadStarted: (@MainActor (_ popup: any BrowserHandle) -> Void)?
  /// A pop-up or Peek is no longer one, every way it goes: closed by its page, the person or Dew (`closePopup`, which
  /// tells no host), or its browser made a page's (`adoptPopup`, a sign-in Peek moved into its page). Called as its entry
  /// goes, before the caller dismisses its card; the browser may be a tab's by the next turn.
  public var onPopupGone: (@MainActor (_ popup: any BrowserHandle) -> Void)?
  /// The site settings changed (`sitePreferenceDidChange`), before their pages reload: the app updates what depends on
  /// the "User agent" choices (the Safari choice's page script).
  public var onUserAgentChoicesChanged: (@MainActor () -> Void)?
  /// A tab's page started loading a new document (main frame).
  public var onDocumentLoadStarted: (@MainActor (UUID, URL?) -> Void)?
  /// A tab's first real document started loading (`startedFirstLoad` flipped false -> true), used to dismiss the
  /// AppKit pre-first-load cover synchronously without waiting for a SwiftUI pass.
  public var onFirstLoadStarted: (@MainActor (UUID) -> Void)?
  /// A tab's browser went away (unloaded, closed by the page or the engine), or its page was freed in place
  /// (`discard`): what belonged to its document is gone.
  public var onBrowserGone: (@MainActor (UUID) -> Void)?
  /// A tab's browser actually closed/unloaded: drops caches keyed by `BrowserID` (e.g. extension action cache).
  public var onBrowserIDGone: (@MainActor (BrowserID) -> Void)?
  /// A page's FedCM chooser asks for `width` points of page (0: the one given room is gone); returns whether the app
  /// widens it (Chromium patch 0059).
  public var onFedCmChooserRoom: (@MainActor (UUID, CGFloat) -> Bool)?
  /// A tab's page finished loading its document (main frame, no error).
  public var onDocumentLoaded: (@MainActor (UUID) -> Void)?
  /// Active pane viewport size (points) used to seed new browsers before their view is attached, avoiding a post-attach
  /// 1280x800 -> pane resize round-trip.
  public var preferredBrowserSize: (@MainActor (BrowserTab) -> CGSize)?
  /// Called right after a newly created/adopted browser is registered in `TabRuntime` and BEFORE `setVisible(true)`
  /// and `load(url)` run, so visible panes can attach `browser.view` into their window before `CreateBrowserView`
  /// builds the ghost window at `(0, 0)`.
  public var onBrowserBeforeLoad: (@MainActor (BrowserTab, any BrowserHandle) -> Void)?
  /// A browser was registered for a tab (made, adopted, or a spare taken). Set only while developer mode's Slow motion
  /// is (`DeveloperSlowMotion`): nil otherwise.
  public var onBrowserAttached: (@MainActor (BrowserTab, any BrowserHandle) -> Void)?
  /// A browser was registered for a tab (made, adopted, or a spare taken), always: what the engine reported for a browser
  /// before Dew had its page finds the page here (`ExtensionDebuggers`).
  public var onBrowserRegistered: (@MainActor (BrowserTab, any BrowserHandle) -> Void)?

  /// The pages with a media session now (each window's player card lists them).
  public let mediaSessionPages = MediaSessionPages()
  /// A card hidden with its ✕ comes back when the page is played again after being paused at least this long: a
  /// person's play, not a stall or the next track.
  public static let mediaDismissalPause: TimeInterval = 3
  /// The time media sessions are stamped with (tests move it).
  var mediaNow: () -> Date = { Date() }
  /// Clicks on sites' notifications: the one page each lets come forward takes the person to its window's desktop
  /// (`activationRequested`).
  var notificationClicks = SiteNotificationClicks.shared

  private var browsers: [UUID: any BrowserHandle] = [:]
  private var tabIDByBrowser: [BrowserID: UUID] = [:]
  /// Demand-armed 1-entry spare hidden browser created while Lazy Search is open for a new non-private page and
  /// optionally preloaded with the top high-confidence HTTPS match (Option B). Discarded after dismissal if unused.
  private struct SpareBrowser {
    let profile: ProfileKind
    let handle: any BrowserHandle
    var preloadedURL: URL?
    var preloadTainted = false
    var preloadSawLoading = false
    var preloadFinished = false
  }
  private var spareBrowser: SpareBrowser?
  private var sparePreloadReplacements = 0
  private var sparePreloadBudgetExhausted = false
  /// One-shot binding from a created tab's ID (from Lazy Search) to its exact submitted URL and whether that
  /// submission itself was a bare typed host allowing `http -> https` upgrade.
  private var commandBarSubmissions: [UUID: (url: URL, allowHTTPSUpgrade: Bool)] = [:]
  nonisolated(unsafe) private var spareArmTask: Task<Void, Never>?
  nonisolated(unsafe) private var spareArmObserver: CFRunLoopObserver?
  private var spareArmGeneration = 0
  nonisolated(unsafe) private var spareDisarmTask: Task<Void, Never>?
  private static let spareTabDisabled = ProcessInfo.processInfo.environment["DEW_NO_SPARE_TAB"] == "1"
  /// Test hook allowing deterministic unit tests on `MockBrowserEngine` to exercise spare-browser preload & adoption.
  internal static var allowMockSpareForTesting = false
  /// Pages the user typed into, pasted, dropped or dictated text into (a key reached a focused field, or a field of the
  /// page got a trusted `input`): what's typed is lost if the page is freed. For the browser's lifetime (Back can bring a
  /// draft back from the back/forward cache). A field only focused doesn't count: pages focus their own fields as they load.
  private var typedTabs: Set<UUID> = []
  /// Popups and Peeks the person typed into (as `typedTabs`): WebKit routing turned off leaves them open.
  private(set) var typedPopups: Set<BrowserID> = []
  /// Popups and Peeks whose committed document a form post (or another request with a body) reached: kept as a page, it
  /// isn't loaded again by itself (WebKit routing's `pageAdopted`). `pendingPosts` is the navigation under way's: only
  /// its commit changes the document's (a GET that fails leaves the post's document as it was).
  private(set) var postedPopups: Set<BrowserID> = []
  private(set) var pendingPosts: [BrowserID: Bool] = [:]
  /// Popups' and Peeks' sign-in or payment chains (`EngineSwitchLock`, as a tab's page has in WebKit routing): WebKit
  /// routing turned off leaves a popup holding one open; kept as a page, the lock comes with it.
  private(set) var popupLocks: [BrowserID: EngineSwitchLock] = [:]
  private var activeDownloads: [Int: any DownloadItem] = [:]
  /// Popup browsers (modal) keyed by browser id → source tab id.
  private var popups: [BrowserID: UUID] = [:]
  /// When to offer "Allow third-party cookies on this site". The days it showed per site are kept
  /// (never a private page's).
  private lazy var cookieNudge = ThirdPartyCookieNudge(shownAt: savedCookieNudges())
  /// The page each pop-up came from, for the nudge, until the pop-up's browser closes (`popups` can go first: a pop-up
  /// closing itself is let go by `closePopup`).
  private var cookieNudgePopups: [BrowserID: UUID] = [:]
  private var popupHandles: [BrowserID: any BrowserHandle] = [:] {
    didSet {
      if popupParents.keys.contains(where: { popupHandles[$0] == nil }) { popupParents = popupParents.filter { popupHandles[$0.key] != nil } }
      guard let onPopupGone else { return }
      // A pop-up or Peek that's no longer one, however it went (a Peek's handle moving to its browser's id stays one).
      for (id, handle) in oldValue where popupHandles[id] == nil && !popupHandles.values.contains(where: { $0 === handle }) {
        onPopupGone(handle)
      }
    }
  }
  /// The pop-up or Peek that opened a pop-up or Peek (`popups` has only the page under them all): what agents' site checks
  /// go through, every page between the page and the one acted in (`AgentPopup.openedVia`).
  private var popupParents: [BrowserID: BrowserID] = [:]
  /// Pages asked to open another (`willOpen`, every kind): a step that started none needn't look for a pop-up after it
  /// (`DewCommands.notingOpenedPopups`).
  public private(set) var windowOpens = 0
  /// Extensions' popup windows shown as popups (`unparented`): their cards take the size they ask for.
  private var unparentedPopups: Set<BrowserID> = [] {
    didSet {
      if extensionWindowPeeks.keys.contains(where: { !unparentedPopups.contains($0) }) {
        extensionWindowPeeks = extensionWindowPeeks.filter { unparentedPopups.contains($0.key) }
      }
      if !askedForPopups.isSubset(of: unparentedPopups) { askedForPopups.formIntersection(unparentedPopups) }
    }
  }
  /// Pop-ups the engine made for the page that asked (FedCM's sign-in): they stay with that page, never
  /// brought to another (`extensionWindowWantsFront`).
  private var askedForPopups: Set<BrowserID> = []
  /// Extensions' popup windows shown over a Peek, its page's, and that Peek: when it goes, the
  /// window moves down to the page the Peek was over (`forgetPeek`).
  private var extensionWindowPeeks: [BrowserID: BrowserID] = [:]
  /// Pop-ups a Peek's page opened (a sized `window.open`: Apple Pay's code window, a checkout's, a sign-in's), and
  /// that Peek: shown above it, in its list (`isOverPeek`), never on the page under it; they close with it, and go to
  /// the page it's kept as (`peekWent`, `adoptPopup`). Still the page's pop-ups otherwise (`popups`).
  private var peekPopups: [BrowserID: (peek: BrowserID, order: Int)] = [:]
  /// The next `peekPopups` order: the order they opened in, the order their cards stack in the Peek's list.
  private var nextPeekPopupOrder = 0
  /// Pages that were an extension's popup window (sent to a mini-window or the split screen): the extension bringing
  /// it forward shows it where it is (`activationRequested`).
  private var extensionWindowPages: Set<UUID> = []
  /// The popups that are Peeks (`opensInPeek`): a link shown over its page instead of in a page of its own.
  private var peeks: Set<BrowserID> = []
  /// Browsers whose last `willOpen` (a new page) was an identity provider's page (`LeftoverPages.isAuthorizationPage`):
  /// the engine may hand over the child before it has an address.
  private var authorizationOpens: Set<BrowserID> = []
  /// Pages whose next child was opened by a click of the person's (`willOpen`'s `userGesture`, read once by
  /// `didOpenChild`): Tips count a link opened as a page of its own from here, with nothing watching the page.
  private var clickedOpens: Set<BrowserID> = []
  /// The sign-in pop-ups a pinned page's or a favorite's link opened (an identity provider's page, `/auth/google`):
  /// followed as a Peek is, signed in, they close and their page is signed in.
  private var signInLinkPopups: Set<BrowserID> = []
  /// Peeks a link opened that haven't shown a page yet: one opened to sign in (at a sign-in link, or blank) and sent on
  /// to an identity provider first (the site's `/login` redirecting to its Okta, a blank page given Google's address)
  /// turns into the sign-in pop-up (`signInPopupInstead`). Not a Peek a plain click shows (`showInPeek`): a sign-in link
  /// clicked that way loads in its page, so those Peeks are pages the person opened.
  private var openingPeeks: Set<BrowserID> = []
  /// Pages whose browser was a sign-in Peek's or pop-up's (`moveSignInPage`), with the page's address before it: one
  /// that closes itself late (the sign-in page's own `window.close()`) keeps its page.
  private var signedInPages: [BrowserID: URL] = [:]
  /// Each Peek's find in page (its page has no tab to hold it).
  private var peekFinds: [BrowserID: PeekFindState] = [:]
  /// The modifier keys of the click that opened a link: the app's last mouse-down's (`LinkClickModifiers`), tests set
  /// them. ⌘⌥-click asks for a Peek; Chromium reads it as its "open in split view" (a new window to us, as ⇧-click).
  public var linkClickModifiers: @MainActor () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
  /// Engine-created children waiting for the "Open subpage?" answer (mini-window links), by identity.
  private var pendingSubpages: [ObjectIdentifier: any BrowserHandle] = [:]
  /// Pages another page opened (subpages, pop-ups), followed to see whether they went signing in and came back
  /// (`LeftoverPages.SignInTrail`), and the closing a returned one waits on.
  private var signInTrails: [BrowserID: LeftoverPages.SignInTrail] = [:]
  private var signInCloses: [BrowserID: Task<Void, Never>] = [:]
  /// Pages whose current document opened another app by itself (a launcher page, `LeftoverPages`).
  private var launcherPages: Set<BrowserID> = []
  /// Launcher pages already going back or closing: a page asking again before it's gone is left to it.
  private var leavingPages: Set<BrowserID> = []
  /// `LeftoverPages.signInGrace` (shorter in tests).
  var signInGrace: TimeInterval = LeftoverPages.signInGrace
  /// What that grace sleeps on: macOS's clock, or a test's virtual one.
  var signInSleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  /// Opens a link in another app; true when an app took it. Tests record the link instead.
  public var openInOtherApp: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
  /// Whether an app on this Mac opens `url` (tests set it: their links' apps aren't installed).
  public var hasAppToOpen: @MainActor (URL) -> Bool = { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil }
  /// Tabs whose browser is currently shown somewhere (main pane, side pane, mini-windows).
  public private(set) var visibleTabIDs: Set<UUID> = [] {
    didSet { if visibleTabIDs != oldValue { noteShownVideo() } }
  }
  /// Posted (object: the runtime) when the pages shown with a video playing change: one starts or stops playing while
  /// shown, or one playing is shown or hidden. Never per frame (`MiniWindowVideoGlass`).
  public static let shownVideoDidChange = Notification.Name("TabRuntime.shownVideoDidChange")
  /// Tabs whose page has a video playing now (`TabLiveState.isPlayingVideo`), shown or not.
  private var playingVideoTabIDs: Set<UUID> = []
  /// The shown ones last told (`shownVideoDidChange`).
  private var shownVideoTabIDs: Set<UUID> = []
  /// The views of the pages shown with a video playing now: the windows they're in are the ones a mini-window's glass
  /// would redo every video frame over (`MiniWindowVideoGlass`).
  public var shownPlayingVideoViews: [NSView] { shownVideoTabIDs.compactMap { browsers[$0]?.view } }

  /// The pages whose video, or Document Picture-in-Picture window, floats now (`TabLiveState.isInPictureInPicture`):
  /// automatic Picture in Picture opens none while one does (`AutoPictureInPicture`).
  public private(set) var pictureInPictureTabIDs: Set<UUID> = []

  private func setInPictureInPicture(_ on: Bool, of tab: BrowserTab) {
    if tab.liveState.isInPictureInPicture != on { tab.liveState.isInPictureInPicture = on }
    guard pictureInPictureTabIDs.contains(tab.id) != on else { return }
    if on { pictureInPictureTabIDs.insert(tab.id) } else { pictureInPictureTabIDs.remove(tab.id) }
  }

  private func setPlayingVideo(_ playing: Bool, of tab: BrowserTab) {
    if tab.liveState.isPlayingVideo != playing { tab.liveState.isPlayingVideo = playing }
    let changed = playing ? playingVideoTabIDs.insert(tab.id).inserted : playingVideoTabIDs.remove(tab.id) != nil
    if changed { noteShownVideo() }
  }

  private func noteShownVideo() {
    guard !playingVideoTabIDs.isEmpty || !shownVideoTabIDs.isEmpty else { return }
    let shown = playingVideoTabIDs.intersection(visibleTabIDs)
    guard shown != shownVideoTabIDs else { return }
    shownVideoTabIDs = shown
    NotificationCenter.default.post(name: Self.shownVideoDidChange, object: self)
  }
  /// Chained hook notified whenever the visible tabs set updates (used e.g. by Dew Agent's page rewording to defer
  /// page-language detection until a background tab is actually shown).
  public var onVisibleTabsChanged: (@MainActor ([BrowserTab]) -> Void)?
  /// Shown pages' last pictures, and a freed page's comeback with its own (`PageComebacks`).
  public private(set) lazy var comebacks = PageComebacks(runtime: self)
  private var lastRecordedURL: [UUID: (url: URL, documentGeneration: Int, session: UUID)] = [:]
  /// The last real (non-noise, non-placeholder) title recorded per tab with the route it came from, so an unread-count
  /// flash before `pushState` doesn't erase the previous route from the ignore set, while returning A → B → A never
  /// ignores A's own title.
  private var lastRealTitle: [UUID: (url: URL, title: String)] = [:]
  /// Serializes history writes per tab so a delayed title update always lands after the visit record for that URL.
  private var historyTasks: [UUID: Task<Void, Never>] = [:]
  /// One-shot delayed title expectation per tab: armed only when a visit is recorded with a missing, placeholder, or
  /// noise title (e.g. `"Slack"` or an SPA `pushState` before `document.title` updates), then disarmed on the first
  /// real title so later unread-count flashes never overwrite history.
  private var pendingHistoryTitle: [UUID: PendingHistoryTitle] = [:]
  @MainActor
  private final class VisitBox { var id: Int64? }
  private struct PendingHistoryTitle {
    var session: UUID
    var url: URL
    var documentURL: URL?
    var visitBox: VisitBox
    /// Normalized previous-route titles (`normalizedTitle(_:for:)`) that must not be accepted as this route's title.
    var ignoredTitles: Set<String>
  }
  /// The last `(documentGeneration, url)` for which document-loaded side effects (`offerKeptName`, `recordHistory`,
  /// `refreshSiteAccent`, `onDocumentLoaded`) ran for each tab, so subframe loads on the same document don't repeat them.
  private var lastDocumentLoaded: [UUID: (gen: Int, url: URL?)] = [:]
  /// Delay before surfacing script-driven editable focus (no recent person input) to visual typing indicators.
  public static let scriptFocusDisplayDelay: Duration = .milliseconds(150)
  /// `DEW_TYPING_DISPLAY_EAGER=1` (read once): surface every editable focus to visual indicators immediately.
  private static let eagerTypingDisplay = ProcessInfo.processInfo.environment["DEW_TYPING_DISPLAY_EAGER"] == "1"
  /// Whether the user interacted recently enough that an editable focus should surface immediately (tests may inject).
  public var isRecentPersonInput: @MainActor () -> Bool = {
    ProcessInfo.processInfo.systemUptime - PageComebacks.lastInputAt < 1.0
  }
  /// Schedules the deferred display update for a script-driven focus (tests may inject a controlled trigger).
  var scheduleEditableFocusDisplay: @MainActor (@escaping @MainActor () -> Void) -> Task<Void, Never> = { fire in
    let delay = TabRuntime.scriptFocusDisplayDelay
    return Task { @MainActor in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      fire()
    }
  }
  private var editableFocusDisplayTasks: [UUID: Task<Void, Never>] = [:]
  /// Pending 20 s slow-page timers per tab (`SlowPage.threshold`), owned here so `SlowPageOverlay` never mounts/unmounts
  /// on normal (< 20 s) navigations.
  private var slowPageTasks: [UUID: (since: Date, task: Task<Void, Never>)] = [:]
  /// The page (`ShelfItem.addressKey`, fragment aside) each tab last arrived on, which `offerKeptName` has offered its kept
  /// name for: once per arrival, so a reload or a frame's load doesn't give back a name the person cleared there.
  private var keptNamePage: [UUID: String] = [:]
  /// Fast-path URL cache matching `keptNamePage` to avoid `URLComponents` allocation on repeated loads of the same URL.
  private var keptNameURL: [UUID: URL] = [:]
  /// Same-site navigation: the band keeps the previous page's look until the next page's top has been sampled, for at most
  /// `toolbarHoldDuration` (its background, reported first, would otherwise flash the band on every link of a site whose
  /// header differs from its background, e.g. white under Slack's dark header).
  private var toolbarHolds: [UUID: ToolbarHold] = [:]
  /// Origin of the page whose sampled top the band shows (none while it shows colors reported before any sample).
  private var toolbarOrigins: [UUID: String] = [:]
  private var toolbarHoldCount = 0
  /// Each page's last sampled look, per tab (most recent last): a page shown again (back / forward, a reload, a page
  /// restored scrolled down, whose top isn't sampled until it's back at its top) starts with its own look.
  private var toolbarLooks: [UUID: [(page: String, look: ToolbarAppearance)]] = [:]
  private static let toolbarLooksPerTab = 32
  /// The engine's last measurement remembered per tab: a page's look is remembered once per capture, with the colors
  /// it was resolved with then, never from a later color report (after a pushState it would be another page's).
  private var toolbarLookSerials: [UUID: Int] = [:]
  private struct ToolbarHold {
    var origin: String
    var until: ContinuousClock.Instant
    var id: Int
  }
  var toolbarHoldDuration: TimeInterval = 1.5
  /// Ends a hold at its deadline (tests set a `ManualScheduler`).
  var toolbarHoldScheduler: any ShellScheduler = ClockScheduler()
  /// The error card's own retries (`ErrorAutoRetry`): fed from the engine's state (`apply`) and the pages on screen; the
  /// app tells it about the Mac's connection (`setOnline`).
  /// The page's window is really on screen (not minimized, not on another desktop or covered, the app not hidden): set
  /// by the app; `visibleTabIDs` counts every window's pages. The error card retries only pages on screen.
  public var isOnScreen: @MainActor (BrowserTab) -> Bool = { _ in true }
  public private(set) lazy var errorRetry = ErrorAutoRetry(
    scheduler: ClockScheduler(),
    page: { [weak self] id in self.flatMap { runtime in runtime.findTab(id).flatMap { runtime.errorRetryPage($0, state: nil) } } },
    retry: { [weak self] id in self?.retryFailedLoad(id) ?? false })
  private let delegateProxy = DelegateProxy()
  private let log = Logger(subsystem: "com.dewbrowser.macos", category: "runtime")

  public init(engine: any BrowserEngine, library: BrowserLibrary, actions: BrowserActions, preferences: Preferences, history: HistoryStore?) {
    self.engine = engine
    self.library = library
    self.actions = actions
    self.preferences = preferences
    self.history = history
    delegateProxy.runtime = self
    engine.delegate = delegateProxy
    installLinkContextMenu()
    installImageContextMenu()
    installSelectionContextMenu()
    installWebKitRoutingMenu()
    preferences.onAutomaticPageWidthFitChange = { [weak self] in
      guard let self else { return }
      let enabled = self.preferences.automaticPageWidthFit
      for browser in self.browsers.values { browser.setAutomaticPageWidthFit(enabled) }
      for id in self.peeks { self.popupHandles[id]?.setAutomaticPageWidthFit(enabled) }
    }
    // Chromium's pages watch protected playback only with WebKit routing on in this account: set both ways, since the
    // engine an account switch reuses keeps the last account's flag.
    engine.setProtectedPlaybackWatch(preferences.playProtectedVideoWithWebKit && engine.routing != nil)
    // Nothing loads ahead before the person's first scroll, key or click (`loadPageAfterClosing`): that one asks again.
    PageComebacks.onFirstInput = { [weak self] in self?.schedulePageAfterClosing() }
  }

  deinit {
    spareArmTask?.cancel()
    spareDisarmTask?.cancel()
    if let observer = spareArmObserver {
      CFRunLoopObserverInvalidate(observer)
    }
  }

  // MARK: Lookup

  public func browser(for tab: BrowserTab) -> (any BrowserHandle)? { browsers[tab.id] }
  /// The tabs that have a browser now.
  public var tabIDsWithBrowsers: [UUID] { Array(browsers.keys) }
  /// A tab's browser by its id.
  public func browser(forTabID id: UUID) -> (any BrowserHandle)? { browsers[id] }

  /// The browser whose view is `view` or holds it, of a page of an open workspace or a favorite
  /// (`BrowserLibrary.tab(withID:)`); the innermost one, should page views ever hold each other. Only the pages that have a
  /// browser now are looked at, not every page of every workspace: a key read while a view of Dew's own has the keyboard
  /// (Lazy Search's field, a rename) asks this, twice a key, and with thousands of pages the walk took ~1 ms each time.
  public func pageBrowser(containing view: NSView) -> (any BrowserHandle)? {
    guard !browsers.isEmpty else { return nil }
    var byView: [ObjectIdentifier: (tabID: UUID, browser: any BrowserHandle)] = [:]
    byView.reserveCapacity(browsers.count)
    for (id, browser) in browsers { byView[ObjectIdentifier(browser.view)] = (id, browser) }
    var current: NSView? = view
    while let v = current {
      if let found = byView[ObjectIdentifier(v)], library.tab(withID: found.tabID) != nil { return found.browser }
      current = v.superview
    }
    return nil
  }

  public func tab(for browser: any BrowserHandle) -> BrowserTab? {
    guard let id = tabIDByBrowser[registeredID(of: browser)] else { return nil }
    return findTab(id)
  }

  /// The page `browser`'s questions belong to: its tab, or for a popup the tab that opened it (they show where that
  /// page is, e.g. its mini-window).
  public func askingTab(for browser: any BrowserHandle) -> BrowserTab? { tab(for: browser) ?? popupSource(of: browser) }

  // MARK: Certificate warnings

  /// A certificate error has no card (Chrome's model): every question is turned down at once and the
  /// failed load is the warning, at the address the person wanted: Dew's error card over the page (a Peek's or pop-up's
  /// over its card, `popupCertificateWarning`), with Go back and, unless the host only allows secure connections,
  /// Continue anyway (`continuePastCertificate`). Kept by browser, so a Peek's and a pop-up's work as a page's.
  ///
  /// The host of each browser's last certificate question that had no way past (HSTS: `CertificateErrorRequest.canProceed`
  /// false): its warning has no Continue anyway (`certificateErrorHasNoWayPast`).
  private var noWayPastCertificateHosts: [BrowserID: String] = [:]

  /// The certificate error each browser's warning shows (its last question, turned down): what Continue anyway lets
  /// through, and nothing else (Chrome allows only the certificate and error it showed).
  private struct ShownCertificateError: Equatable {
    let host: String
    let code: Int
    /// The server's certificate, when the engine gave it.
    let certificate: Data?

    /// `request` is the shown error again: its host, its code, and its certificate when both sides have one.
    @MainActor func matches(_ request: any CertificateErrorRequest) -> Bool {
      guard request.url?.host() == host, request.errorCode == code else { return false }
      guard let certificate else { return true }
      return request.certificate == certificate
    }
  }
  private var shownCertificateErrors: [BrowserID: ShownCertificateError] = [:]

  /// Continue anyway lets the shown error through on the browser's next question for it, for the one load it starts:
  /// gone once that load ends without a question, or the page goes to another host or starts another navigation.
  private struct CertificatePass {
    let shown: ShownCertificateError
    var host: String { shown.host }
    var navigated = false
    var loading = false
  }
  private var certificatePasses: [BrowserID: CertificatePass] = [:]

  /// Each Peek's and pop-up's warning, for its card (they have no page of their own to show one).
  private var popupWarnings: [BrowserID: PopupCertificateWarning] = [:]

  /// Answers `browser`'s certificate question without a card: yes when its warning's Continue anyway asked for it and
  /// it's the error that warning showed (only when `canProceed`), else no, and its warning shows this one.
  func answerCertificateQuestion(_ request: any CertificateErrorRequest, browser: any BrowserHandle) {
    let id = registeredID(of: browser)
    let host = request.url?.host()
    noWayPastCertificateHosts[id] = request.canProceed ? nil : host
    let proceeds = request.canProceed && certificatePasses.removeValue(forKey: id)?.shown.matches(request) == true
    if !proceeds, let host {
      shownCertificateErrors[id] = ShownCertificateError(host: host, code: request.errorCode, certificate: request.certificate)
    }
    request.respond(proceed: proceeds)
  }

  /// The warning's Continue anyway: the browser's next question for that host is answered yes, and the failed address
  /// loads again, so the site opens with its certificate let through (Chrome's proceed). None for a host that only
  /// allows secure connections.
  public func continuePastCertificate(_ browser: any BrowserHandle, url: URL?) {
    let id = registeredID(of: browser)
    if let shown = shownCertificateErrors[id], shown.host == url?.host(), !certificateErrorHasNoWayPast(browser, url: url) {
      certificatePasses[id] = CertificatePass(shown: shown)
    }
    // The failed address again: a WebKit page's load never committed, so it has nothing to reload.
    browser.retryFailedLoad()
  }

  public func continuePastCertificate(_ tab: BrowserTab, url: URL?) {
    guard let browser = browsers[tab.id] else { reload(tab); return }
    continuePastCertificate(browser, url: url)
  }

  /// `browser`'s certificate warning for `url` has no way past (its host only allows secure connections).
  public func certificateErrorHasNoWayPast(_ browser: any BrowserHandle, url: URL?) -> Bool {
    guard let host = url?.host() else { return false }
    return noWayPastCertificateHosts[registeredID(of: browser)] == host
  }

  public func certificateErrorHasNoWayPast(_ tab: BrowserTab, url: URL?) -> Bool {
    guard let browser = browsers[tab.id] else { return false }
    return certificateErrorHasNoWayPast(browser, url: url)
  }

  /// A Peek's or pop-up's certificate warning, for its card. Nil for one Dew doesn't show.
  public func popupCertificateWarning(for popup: any BrowserHandle) -> PopupCertificateWarning? {
    let id = registeredID(of: popup)
    guard popups[id] != nil else { return nil }
    if let warning = popupWarnings[id] { return warning }
    let warning = PopupCertificateWarning()
    warning.update(popup.state)
    popupWarnings[id] = warning
    return warning
  }

  /// The Peeks and pop-ups over `tab` showing a certificate warning (an agent's click there acts for the failing site).
  public func popupCertificateWarnings(over tab: BrowserTab) -> [(popup: any BrowserHandle, error: LoadError)] {
    popupWarnings.compactMap { id, warning in
      guard popups[id] == tab.id, let error = warning.error, let popup = popupHandles[id] else { return nil }
      return (popup, error)
    }
  }

  /// A Peek's or pop-up's Go back over its warning: back in its own history, or, with none, it closes (back to the page
  /// it opened over).
  public func leaveCertificateWarning(_ popup: any BrowserHandle) {
    if popup.state.canGoBack { popup.goBack(); return }
    if peeks.contains(registeredID(of: popup)) { closePeek(popup) } else { closePopup(popup) }
    host?.popupDidClose(popup)
  }

  /// The page's main-frame navigation: a Continue anyway's pass holds for the one navigation it starts to its host.
  private func certificatePassNavigates(_ browser: any BrowserHandle, _ request: NavigationRequest) {
    let id = registeredID(of: browser)
    guard var pass = certificatePasses[id] else { return }
    if request.url.host() != pass.host || pass.navigated && !request.isRedirect {
      certificatePasses[id] = nil
    } else {
      pass.navigated = true
      certificatePasses[id] = pass
    }
  }

  /// The page's loading changed: a pass whose load ended without a certificate question is gone (it failed another way:
  /// offline, no such host, a timeout; or the site loaded). A load that ended on the certificate keeps it: WebKit asks
  /// after its load ended (`requiresSecureConnections` first).
  private func certificatePassLoading(_ browser: any BrowserHandle, _ state: BrowserState) {
    let id = registeredID(of: browser)
    guard var pass = certificatePasses[id] else { return }
    if state.isLoading {
      pass.loading = true
      certificatePasses[id] = pass
      return
    }
    guard pass.loading else { return }
    if let error = state.lastError {
      if !ErrorPageContent.NetError.certErrors.contains(error.code) { certificatePasses[id] = nil }
    } else if state.documentURL?.host() == pass.host {
      certificatePasses[id] = nil
    }
  }

  private func forgetCertificateWarning(_ id: BrowserID) {
    noWayPastCertificateHosts[id] = nil
    shownCertificateErrors[id] = nil
    certificatePasses[id] = nil
    popupWarnings[id] = nil
    errorCardsSeen[id] = nil
    mainDocumentsStarted[id] = nil
  }

  // MARK: Error cards for agents

  /// The error card each browser last showed (`AgentErrorCard`), how many main documents it had started by then (a
  /// navigation away from it is still leaving it until the next one starts, `errorCard(shownBy:)`), and whether it was
  /// seen with the browser done loading (a load after that is its Continue anyway, Try Again, a reload or the card's own
  /// retry; the load it failed in isn't: Chromium reports the error while it still commits its error page).
  private var errorCardsSeen: [BrowserID: (error: LoadError, documents: Int, idle: Bool)] = [:]
  /// Main documents each of those browsers has started since it was seen done loading (`browserDidStartMainDocument`;
  /// Chromium's own error page, committed while the failed load ends, isn't one).
  private var mainDocumentsStarted: [BrowserID: Int] = [:]

  /// The error card `browser` (a page's, a Peek's or a pop-up's) shows now, as agents meet it (`AgentErrorCard`): its
  /// load error while Dew shows a card for it (any but ERR_ABORTED, `AgentErrorCard.shows`), or, once a navigation away
  /// from it has started, the same card `leaving` until the next page's document starts; `loading` while it loads again
  /// (Continue anyway, Try Again, a reload, the card's own retries: the error stays until a page commits), once it was
  /// seen with the browser done loading (not the failed load still finishing). Keyed on the browser's state alone, so
  /// it's the same check for both engines: WebKit keeps the site from before the card running under it (hidden) until a
  /// page commits, and Chromium's committed error page is Chromium's, not Dew's card. Nil otherwise.
  public func errorCard(shownBy browser: any BrowserHandle) -> AgentErrorCard? {
    let state = browser.state
    let id = registeredID(of: browser)
    if let error = state.lastError, AgentErrorCard.shows(error) {
      let seenIdle = errorCardsSeen[id].map { $0.error == error && $0.idle } ?? false
      return AgentErrorCard(error: error, loading: state.isLoading && seenIdle)
    }
    guard state.isLoading, let seen = errorCardsSeen[id], seen.documents == mainDocumentsStarted[id, default: 0] else { return nil }
    return AgentErrorCard(error: seen.error, leaving: true)
  }

  /// What a read of `tab` gets for `card` (`AgentErrorCard.readout`): its ways out as this page has them (Go Back or
  /// Edit Link, Open in Chromium, the card's own retries, Catch the Raccoon in Try Again's place). `local`: a refused local page's card (`LocalProjects`, the
  /// app's).
  public func errorCardReadout(_ card: AgentErrorCard, on tab: BrowserTab, personOnly: Bool = false,
                               local: LocalProjectCopy.Refused? = nil) -> AgentErrorCard.Readout {
    let extras = AgentErrorCard.Extras(local: local, offersChromium: webKitRouting.offersChromium(onErrorOf: tab),
                                       retriesByItself: ErrorAutoRetry.retries(card.error),
                                       offersGame: true,
                                       logsReadable: browsers[tab.id]?.capabilities.hasDevTools == true)
    return card.readout(canGoBack: canGoBack(tab), noWayPast: card.isCertificate && certificateErrorHasNoWayPast(tab, url: card.url),
                        personOnly: personOnly, extras: extras)
  }

  /// `tab`'s page's card (`errorCard(shownBy:)`); with no browser, its load state's.
  public func errorCard(on tab: BrowserTab) -> AgentErrorCard? {
    if let browser = browsers[tab.id] { return errorCard(shownBy: browser) }
    guard let error = tab.liveState.loadState.error, AgentErrorCard.shows(error) else { return nil }
    return AgentErrorCard(error: error)
  }

  /// Notes the card `browser` shows, with the documents it had started when it first showed (a state change after the
  /// next document started, with the error not yet cleared, doesn't move it on), and forgets it once it's left: settled
  /// without it, or a page's document has started since.
  private func noteErrorCard(_ browser: any BrowserHandle) {
    let id = registeredID(of: browser)
    let state = browser.state
    if let error = state.lastError, AgentErrorCard.shows(error) {
      if let seen = errorCardsSeen[id], seen.error == error {
        if !seen.idle, !state.isLoading { errorCardsSeen[id]?.idle = true }
      } else {
        errorCardsSeen[id] = (error, mainDocumentsStarted[id, default: 0], !state.isLoading)
      }
    } else if let seen = errorCardsSeen[id], !state.isLoading || seen.documents != mainDocumentsStarted[id, default: 0] {
      errorCardsSeen[id] = nil
      mainDocumentsStarted[id] = nil
    }
  }

  /// Counted only while a card is noted and was seen done loading: the count is only ever compared with the one it was
  /// noted at, and Chromium's error page, committed while its failed load ends, isn't the next page.
  fileprivate func errorCardMainDocumentStarted(_ browser: any BrowserHandle) {
    let id = registeredID(of: browser)
    guard errorCardsSeen[id]?.idle == true else { return }
    mainDocumentsStarted[id, default: 0] &+= 1
  }

  /// The id `browser` was registered under. A handle's `id` isn't stable for its whole life (the CEF engine reports
  /// `-handleIdentifier` once the Chromium browser is gone, i.e. in close notifications), so unknown ids fall back to
  /// object identity.
  func registeredID(of browser: any BrowserHandle) -> BrowserID {
    let id = browser.id
    if tabIDByBrowser[id] != nil || popups[id] != nil { return id }
    if let entry = popupHandles.first(where: { $0.value === browser }) { return entry.key }
    if let tabID = browsers.first(where: { $0.value === browser })?.key,
       let entry = tabIDByBrowser.first(where: { $0.value == tabID }) { return entry.key }
    return id
  }

  private func findTab(_ id: UUID) -> BrowserTab? {
    library.tab(withID: id) ?? pendingTabs[id]
  }

  /// A page by its id: a workspace's or a favorite, or one that belongs to none while it has a browser (a link's
  /// mini-window, a popup kept as a page).
  public func anyTab(withID id: UUID) -> BrowserTab? { findTab(id) }
  /// Tabs not (yet/any more) in a workspace list but still owning a browser (popup adoption, limbo).
  private var pendingTabs: [UUID: BrowserTab] = [:]

  /// Pages with a document (a page freed in place, `discard`, has none).
  public var loadedTabCount: Int { browsers.keys.filter { findTab($0)?.liveState.isDiscarded != true }.count }

  // MARK: Lifecycle

  /// Returns the tab's browser, creating it (and loading the tab URL) if needed. New Pages have no browser.
  /// `stampsAccess` false: a page loaded ahead (`loadPageAfterClosing`) isn't a page the person used yet.
  @discardableResult
  public func ensureBrowser(for tab: BrowserTab, startsHidden: Bool = false, stampsAccess: Bool = true,
                            beforeLoad: (@MainActor (any BrowserHandle) -> Void)? = nil) -> (any BrowserHandle)? {
    defer { commandBarSubmissions.removeValue(forKey: tab.id) }
    // A pane can still reference the page during its display debounce after Done. It must not reload that page.
    guard !tab.liveState.pendingDeletion else { return nil }
    // A page of a deleted workspace (kept only for Undo) neither: a pane still showing it while the window moves on would
    // bring back the browser the delete just closed, with no page left in Dew to ever close it again.
    if let ws = tab.workspace, !library.contains(ws) { return nil }
    if let b = browsers[tab.id] {
      // Wanted loaded: a page freed in place loads its current entry again (with its history), shown or not.
      if tab.liveState.isDiscarded { b.reloadIfDiscarded() }
      return b
    }
    guard let url = tab.url, !tab.isNativePage else { return nil }
    // An Agents thread's page whose sign-ins are gone loads nothing, in no other profile either: its pane stays
    // empty until they're replaced. A page whose browser is recreated for it (`recreateBrowser`) is only unloaded.
    if tab.workspace?.browsingBlocked(forPage: tab.id) == true { return nil }
    // WebKit routing (off: Chromium, nothing asked): a page on the DRM list opens in a WebKit page.
    let pageEngine = webKitRouting.isOn ? webKitRouting.initialEngine(for: tab, url: url) : .chromium
    let profile = expectedProfile(for: tab)
    // Patch 0076 decides from the table as the page's first navigation starts, which is after this and before any policy
    // check: current first (sent only when it changed). Later navigations follow site settings changes, which send it.
    if sentWorkerUserAgents == nil || engine.decidesSiteUserAgents { syncWorkerUserAgents() }
    let customUA = pageEngine == .webkit ? nil : userAgent(for: url, isPrivate: isPrivate(tab))
    let handle: any BrowserHandle
    var adoptedSpare = false
    var alreadyPreloaded = false
    var preloadFinished = false
    if pageEngine == .chromium, !startsHidden, !profile.isIncognito, customUA == nil,
       let taken = takeSpareBrowser(for: tab.id, matching: profile, targetURL: url) {
      handle = taken.handle
      adoptedSpare = true
      alreadyPreloaded = taken.alreadyPreloaded
      preloadFinished = taken.preloadFinished
    } else {
      // Defer Chromium browser creation until `handle.load(url)` below (after `attach` wires `handle.delegate`), so new
      // tabs skip the initial `about:blank` navigation and second LoadURL while still routing `OnBeforeBrowse`, policy
      // checks, and `browserDidStartMainDocument` through the delegate. MockBrowserEngine, WebKit, incognito (needs content
      // settings applied before first request), and custom-UA tabs (needs DevTools Emulation override first) stay eager.
      let deferCreationUntilLoad = pageEngine == .chromium && !(engine.underlying is MockBrowserEngine) && !profile.isIncognito && customUA == nil
      let config = BrowserConfig(initialURL: nil, profile: profile, startsHidden: startsHidden, engine: pageEngine,
                                 deferCreationUntilLoad: deferCreationUntilLoad,
                                 initialSize: preferredBrowserSize?(tab) ?? .zero)
      handle = engine.createBrowser(config)
    }
    // A persistent profile's first page this run: its saved rows' Location, Notifications and Auto-Play are checked first.
    savedSiteSettings.profileWillLoad(handle.profile)
    // A private page's own off-the-record profile starts with the site settings changed on private pages, before it loads.
    if handle.profile.isIncognito {
      for row in library.privatePagePreferences { applyContentSettings(of: row, pageURL: url, to: handle.profile) }
    }
    let wantedMuted = tab.liveState.isMuted
    if adoptedSpare {
      handle.setSpeculativePreload(false)
      // Unmute BEFORE `attach` runs `apply(handle.state, to: tab, changed: ...)` so the spare's hidden-preload mute
      // never overwrites `tab.liveState.isMuted`.
      handle.setAudioMuted(wantedMuted)
    }
    // Always attach with `applyLoading: false` so the already-preloaded branch below owns loadState, start-of-document
    // callbacks, history visits, and documentLoaded exactly once from confirmed committed state. For an uncommitted
    // preload, suppress only stale `mainContentLoadedAt` (e.g. from the spare's earlier `about:blank`) while still
    // applying `navigationPendingSince` so stalled loads keep the slow-page UI.
    let preloadedCommitted = alreadyPreloaded && CommandBarPreloadPolicy.isCommittedWebDocument(handle.state.documentURL)
    attach(handle, to: tab, applyLoading: false, suppressMainContentLoaded: alreadyPreloaded && !preloadedCommitted)
    if adoptedSpare, tab.liveState.isMuted != wantedMuted {
      tab.liveState.isMuted = wantedMuted
    }
    if let beforeLoad {
      beforeLoad(handle)
    } else if !startsHidden {
      onBrowserBeforeLoad?(tab, handle)
    }
    if adoptedSpare, !startsHidden {
      handle.setVisible(true)
      handle.setNotificationsMuted(WebNotificationFilter.isMuted(preferences.notificationSetting, inCurrentWorkspace: true))
    }
    if alreadyPreloaded {
      let state = handle.state
      // Only treat the preloaded document as committed once `state.documentURL` holds a real committed web document
      // (never from synchronous `state.url` set before Chromium starts loading), preventing premature white flashes,
      // empty-title history writes, and duplicate `onDocumentLoaded` callbacks.
      let committedURL = state.documentURL
      let hasCommittedDocument = CommandBarPreloadPolicy.isCommittedWebDocument(committedURL)
      applySiteZoom(to: handle, url: url, isPrivate: isPrivate(tab), arriving: true)
      if hasCommittedDocument {
        // Replay start-of-document bookkeeping that `browserDidStartMainDocument` skipped while `tab(for:)` was nil.
        tab.liveState.documentGeneration &+= 1
        if !tab.liveState.startedFirstLoad {
          tab.liveState.startedFirstLoad = true
          onFirstLoadStarted?(tab.id)
        }
        host?.pageQuestionsEnded(of: tab)
        if tab.liveState.mediaDismissed { tab.liveState.mediaDismissed = false }
        if tab.liveState.mediaSession == nil, tab.liveState.mediaPausedAt != nil { tab.liveState.mediaPausedAt = nil }
        holdToolbar(of: tab)
        mainDocumentStarted(in: tab, url: committedURL)
        if webKitRouting.isOn || handle.pageEngine == .webkit { webKitRouting.documentCommitted(tab, browser: handle) }
        onDocumentLoadStarted?(tab.id, committedURL)
      }
      if preloadFinished, !state.isLoading, state.lastError == nil, hasCommittedDocument {
        tab.liveState.loadState = .loaded(nil)
        // Use the same `state.url` key as `apply(.loading)` so a preloaded SPA route change (`pushState`) followed by
        // a later subframe load-end never triggers a duplicate `onDocumentLoaded`.
        let loadedKey = (gen: tab.liveState.documentGeneration, url: state.url ?? committedURL ?? url)
        lastDocumentLoaded[tab.id] = loadedKey
        documentLoaded(tab, state: state)
        onDocumentLoaded?(tab.id)
      } else {
        tab.liveState.loadState = .loading(state.isLoading ? state.progress : 0)
      }
    } else {
      tab.liveState.loadState = .loading(0)
      applySiteZoom(to: handle, url: url, isPrivate: isPrivate(tab), arriving: true)
      if pageEngine == .webkit {
        // A WebKit page's user agent is Safari's shape, whatever "User agent" says; the sign-in carry-over first.
        webKitRouting.willLoad(handle, in: tab, url: url)
      } else if let userAgent = customUA {
        // "User agent": the first request already carries the site's user agent.
        setAppliedUserAgent(userAgent, of: handle)
        applyUserAgentOverride(userAgent, to: handle) { [weak handle] in handle?.load(url) }
      } else {
        handle.load(url)
      }
    }
    if stampsAccess { tab.lastAccessed = tab.lastAccessed ?? Date() }
    return handle
  }

  /// True when a healthy warm spare browser is already armed for `tab`'s profile.
  public func hasWarmSpare(for tab: BrowserTab) -> Bool {
    guard let url = tab.url, !tab.isNewPage, !tab.isNativePage, !isPrivate(tab),
          userAgent(for: url, isPrivate: false) == nil,
          let spare = spareBrowser, !spare.handle.state.isCrashed else { return false }
    return spare.profile == expectedProfile(for: tab)
  }

  private func cancelPendingSpareArm() {
    spareArmGeneration &+= 1
    spareArmTask?.cancel()
    spareArmTask = nil
    if let observer = spareArmObserver {
      CFRunLoopObserverInvalidate(observer)
      spareArmObserver = nil
    }
  }

  private func createArmedSpare(for profile: ProfileKind, preferredSize: CGSize) {
    guard !quitting, spareBrowser == nil else { return }
    let config = BrowserConfig(initialURL: nil, profile: profile, startsHidden: true, deferCreationUntilLoad: false,
                               initialSize: preferredSize, emptySpare: true)
    // The page it becomes loads in this profile: its saved rows first, as for any page.
    savedSiteSettings.profileWillLoad(profile)
    let handle = engine.createBrowser(config)
    handle.delegate = delegateProxy
    spareBrowser = SpareBrowser(profile: profile, handle: handle)
  }

  /// Arms a single hidden spare browser right after Core Animation commits Lazy Search's first frame (or after an
  /// explicit `delay`) so submitting a new page skips synchronous `CefBrowserView::CreateBrowserView` + renderer warm-up.
  public func armSpareBrowser(for profile: ProfileKind, preferredSize: CGSize, after delay: Duration? = nil) {
    let allowsEngine = Self.allowMockSpareForTesting || !(engine.underlying is MockBrowserEngine)
    guard !Self.spareTabDisabled, !quitting, !profile.isIncognito, allowsEngine else { return }
    spareDisarmTask?.cancel()
    spareDisarmTask = nil
    sparePreloadReplacements = 0
    sparePreloadBudgetExhausted = false
    if let existing = spareBrowser {
      if existing.profile == profile, existing.preloadedURL == nil, !existing.handle.state.isCrashed, !existing.preloadTainted { return }
      discardSpareBrowser()
    }
    cancelPendingSpareArm()
    if let delay {
      spareArmTask = Task { @MainActor [weak self] in
        if delay > .zero {
          try? await Task.sleep(for: delay)
        }
        guard !Task.isCancelled, let self else { return }
        self.spareArmTask = nil
        self.createArmedSpare(for: profile, preferredSize: preferredSize)
      }
      return
    }
    let generation = spareArmGeneration
    guard let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_055, { [weak self] observer, _ in
      MainActor.assumeIsolated {
        CFRunLoopObserverInvalidate(observer)
        guard let self, self.spareArmGeneration == generation else { return }
        self.spareArmObserver = nil
        self.createArmedSpare(for: profile, preferredSize: preferredSize)
      }
    }) else { return }
    spareArmObserver = observer
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .defaultMode)
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  /// Binds a newly created tab (opened from Lazy Search) to its exact submitted URL and bare-host HTTPS upgrade
  /// permission so `takeSpareBrowser` only adopts a preloaded spare for that specific tab and submission.
  public func bindCommandBarSubmission(tabID: UUID, url: URL, allowHTTPSUpgrade: Bool) {
    commandBarSubmissions[tabID] = (url: url, allowHTTPSUpgrade: allowHTTPSUpgrade)
  }

  /// Speculatively loads a high-confidence `https://` match into the hidden muted spare browser while Lazy Search is
  /// open. When the user presses Return for the same URL, `ensureBrowser(for:)` adopts the already-loading or loaded
  /// browser directly without reloading.
  public func preloadInSpareBrowser(url: URL, for profile: ProfileKind, preferredSize: CGSize) {
    let allowsEngine = Self.allowMockSpareForTesting || !(engine.underlying is MockBrowserEngine)
    guard preferences.preloadTopSites, !Self.spareTabDisabled, !CommandBarPreloadPolicy.disabledByEnv,
          !quitting, !profile.isIncognito, allowsEngine, !sparePreloadBudgetExhausted else { return }
    guard userAgent(for: url, isPrivate: false) == nil,
          !webKitRouting.wouldRouteToWebKit(url: url, profile: profile),
          !(isInterceptedURL?(url) ?? false) else { return }
    spareDisarmTask?.cancel()
    spareDisarmTask = nil
    if let existing = spareBrowser {
      if existing.profile == profile, !existing.handle.state.isCrashed, !existing.preloadTainted,
         let preloaded = existing.preloadedURL,
         CommandBarPreloadPolicy.matchesPreloaded(preloadedURL: preloaded,
                                                  committedURL: existing.handle.state.documentURL,
                                                  targetURL: url,
                                                  allowHTTPSUpgrade: false) {
        return
      }
      if existing.preloadedURL != nil {
        // Never navigate an already-preloaded spare to a second URL (which would leave an unvisited site in Back
        // history). Discard it and start a clean spare (capped per command-bar session to avoid renderer churn).
        discardSpareBrowser()
        guard sparePreloadReplacements < 2 else {
          sparePreloadBudgetExhausted = true
          return
        }
        sparePreloadReplacements += 1
      } else if existing.profile != profile || existing.handle.state.isCrashed || existing.preloadTainted {
        discardSpareBrowser()
      }
    }
    cancelPendingSpareArm()
    if spareBrowser == nil {
      createArmedSpare(for: profile, preferredSize: preferredSize)
    }
    guard var spare = spareBrowser else { return }
    spare.handle.setSpeculativePreload(true)
    spare.handle.setAudioMuted(true)
    spare.handle.setNotificationsMuted(true)
    spare.preloadedURL = url
    spare.preloadTainted = false
    spare.preloadSawLoading = false
    spare.preloadFinished = false
    spareBrowser = spare
    spare.handle.load(url)
  }

  /// True when the active non-tainted spare browser for `profile` is already preloading (or has committed via safe
  /// redirect) `url`.
  public func isPreloadingSpare(matching url: URL, for profile: ProfileKind) -> Bool {
    guard let spare = spareBrowser, spare.profile == profile,
          !spare.handle.state.isCrashed, !spare.preloadTainted,
          let preloaded = spare.preloadedURL else { return false }
    return CommandBarPreloadPolicy.matchesPreloaded(preloadedURL: preloaded,
                                                    committedURL: spare.handle.state.documentURL,
                                                    targetURL: url,
                                                    allowHTTPSUpgrade: false)
  }

  /// Immediately drops a preloaded webpage from the spare browser (e.g. when the user turns off "Preload top sites").
  public func cancelSparePreload() {
    if spareBrowser?.preloadedURL != nil {
      discardSpareBrowser()
    }
  }

  /// Cancels any pending arm and discards an unconsumed spare browser after `delay`. A spare holding a preloaded
  /// webpage is discarded promptly (`4 s`) so unchosen pages never sit in RAM; a clean `emptySpare` keeps the default
  /// idle window (`3 s`).
  public func disarmSpareBrowserAfterDelay(_ delay: Duration? = nil) {
    cancelPendingSpareArm()
    sparePreloadReplacements = 0
    sparePreloadBudgetExhausted = false
    guard let spare = spareBrowser else { return }
    let wait = delay ?? (spare.preloadedURL != nil ? .seconds(4) : .seconds(3))
    spareDisarmTask?.cancel()
    spareDisarmTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: wait)
      guard !Task.isCancelled else { return }
      self?.discardSpareBrowser()
    }
  }

  /// Immediately cancels and closes any armed spare browser.
  public func discardSpareBrowser() {
    cancelPendingSpareArm()
    spareDisarmTask?.cancel()
    spareDisarmTask = nil
    if let spare = spareBrowser {
      spareBrowser = nil
      spare.handle.delegate = nil
      spare.handle.close(force: true)
    }
  }

  private func takeSpareBrowser(for tabID: UUID, matching profile: ProfileKind, targetURL: URL) -> (handle: any BrowserHandle, alreadyPreloaded: Bool, preloadFinished: Bool)? {
    guard let spare = spareBrowser else {
      if commandBarSubmissions.removeValue(forKey: tabID) != nil {
        cancelPendingSpareArm()
        spareDisarmTask?.cancel()
        spareDisarmTask = nil
        sparePreloadReplacements = 0
        sparePreloadBudgetExhausted = false
      }
      return nil
    }
    if let preloaded = spare.preloadedURL {
      // Only the specific tab opened by Lazy Search may claim (or invalidate) a preloaded spare; unrelated tab
      // creation leaves an active preload undisturbed and creates its own browser.
      guard let submission = commandBarSubmissions.removeValue(forKey: tabID),
            submission.url == targetURL else { return nil }
      cancelPendingSpareArm()
      spareDisarmTask?.cancel()
      spareDisarmTask = nil
      sparePreloadReplacements = 0
      sparePreloadBudgetExhausted = false
      guard spare.profile == profile, !spare.handle.state.isCrashed, !spare.preloadTainted else {
        discardSpareBrowser()
        return nil
      }
      let matched = CommandBarPreloadPolicy.matchesPreloaded(preloadedURL: preloaded,
                                                             committedURL: spare.handle.state.documentURL,
                                                             targetURL: targetURL,
                                                             allowHTTPSUpgrade: submission.allowHTTPSUpgrade)
      // Never adopt a preloaded spare for a different URL, an explicit `http://` submission, an errored load, or
      // a preload navigation that finished without committing a real web document (e.g. HTTP 204 / empty download),
      // which would otherwise leave the tab stuck in `.loading(0)`.
      let endedWithoutDocument = (spare.preloadFinished || (spare.preloadSawLoading && !spare.handle.state.isLoading))
        && !CommandBarPreloadPolicy.isCommittedWebDocument(spare.handle.state.documentURL)
      guard matched, spare.handle.state.lastError == nil, !endedWithoutDocument else {
        discardSpareBrowser()
        return nil
      }
      spareBrowser = nil
      return (handle: spare.handle, alreadyPreloaded: true, preloadFinished: spare.preloadFinished)
    }
    cancelPendingSpareArm()
    spareDisarmTask?.cancel()
    spareDisarmTask = nil
    sparePreloadReplacements = 0
    sparePreloadBudgetExhausted = false
    guard spare.profile == profile, !spare.handle.state.isCrashed, !spare.preloadTainted else {
      discardSpareBrowser()
      return nil
    }
    spareBrowser = nil
    return (handle: spare.handle, alreadyPreloaded: false, preloadFinished: false)
  }

  /// Adopts an engine-created browser (popup child, unparented) for `tab`.
  public func attach(_ handle: any BrowserHandle, to tab: BrowserTab, applyLoading: Bool = true,
                     suppressMainContentLoaded: Bool = false) {
    lastActivatedHandle = nil
    handle.delegate = delegateProxy
    browsers[tab.id] = handle
    tabIDByBrowser[handle.id] = tab.id
    if tab.workspace == nil { pendingTabs[tab.id] = tab }
    if tab.lastAccessed == nil { openedAt[tab.id] = Date() }
    tab.liveState.hasBrowser = true
    tab.liveState.browserGeneration &+= 1
    tab.liveState.pageEngine = handle.pageEngine
    handle.setAutomaticPageWidthFit(preferences.automaticPageWidthFit)
    syncDetachedSize(of: tab, handle)
    var state = handle.state
    if suppressMainContentLoaded { state.mainContentLoadedAt = nil }
    apply(state, to: tab, changed: applyLoading ? .all : BrowserState.Fields.all.subtracting(.loading))
    onBrowserAttached?(tab, handle)
    onBrowserRegistered?(tab, handle)
  }

  // MARK: Profiles

  /// Private browsing for `tab`: a private page (`BrowserTab.isPrivatePage`), or one whose browser is off the record
  /// wherever the page is (a page Chrome opened in a private page's context, adopted after that page was closed).
  /// Nothing of it is kept (history, icons, site settings) or given to Dew Agent.
  public func isPrivate(_ tab: BrowserTab) -> Bool {
    // A page of a thread whose source is incognito now browses off the record, loaded or not.
    tab.isPrivatePage || browsers[tab.id]?.profile.isIncognito == true || library.agentThreadSourceIsPrivate(tab)
  }

  /// Dew Agent is off on `tab`: a private page, or a shared favorite while a private workspace is current
  /// (it shows the shared set there; the favorite itself isn't private).
  public func dewAgentIsOff(on tab: BrowserTab) -> Bool {
    isPrivate(tab) || (tab.isFavorite && library.currentWorkspace?.isPrivate == true)
  }

  /// The Chromium profile a page's browser belongs in now: its own while it has one (Settings › Advanced › Experimental
  /// "Per-page profiles"), else its workspace's (`Workspace.profileKind(for:)`: a private workspace gives each page an
  /// off-the-record context of its own).
  public func expectedProfile(for tab: BrowserTab) -> ProfileKind {
    if tab.isFavorite, let scope = tab.favoriteScope { return scope.engineProfile }
    return tab.workspace?.profileKind(for: tab) ?? .shared
  }

  /// Pages whose own profile may have changed (`BrowserLibrary.onPageProfilesChange`): each loaded one in another cookie
  /// jar than it belongs in now moves there, as a workspace's pages do (`workspaceProfileDidChange`). Returns the pages
  /// moved.
  @discardableResult
  public func pageProfilesDidChange(_ tabs: [BrowserTab]) -> [BrowserTab] {
    let moved = tabs.filter { tab in browsers[tab.id].map { !$0.profile.isSameJar(as: expectedProfile(for: tab)) } ?? false }
    guard !moved.isEmpty else { return [] }
    discardSpareBrowser()
    comebacks.profileChanged(for: moved)
    for tab in moved { recreateBrowser(for: tab) }
    log.info("page profiles changed: \(moved.count, privacy: .public) page(s) moved to their profile")
    return moved
  }

  /// A workspace's profile or Incognito setting changed: its open pages move to the profile it uses now. Each browser in
  /// another cookie jar closes (with its popup) and a new one loads the page's URL in the new profile — at once for pages
  /// on screen (main, side, mini-windows), when next shown for the others. The old profile's data stays (moving back
  /// finds its logins again). Returns the pages moved.
  @discardableResult
  public func workspaceProfileDidChange(_ workspace: Workspace) -> [BrowserTab] {
    discardSpareBrowser()
    // Pictures taken in the old cookie jar never show in the new one: every page's goes, loaded or not.
    comebacks.profileChanged(for: workspace.tabs)
    let moved = browsers.compactMap { id, handle -> BrowserTab? in
      guard let tab = findTab(id), tab.workspace === workspace, !handle.profile.isSameJar(as: expectedProfile(for: tab)) else { return nil }
      return tab
    }
    for tab in moved { recreateBrowser(for: tab) }
    if !moved.isEmpty { log.info("workspace profile changed: \(moved.count, privacy: .public) page(s) moved to the new profile") }
    return moved
  }

  /// Closes the tab's browser and, when it was on screen, creates a new one at the tab's URL (in its current profile).
  private func recreateBrowser(for tab: BrowserTab) {
    let wasVisible = visibleTabIDs.contains(tab.id)
    if let popup = popupHandle(for: tab) {
      closePopup(popup)
      host?.popupDidClose(popup)
    }
    unload(tab)
    guard wasVisible, let handle = ensureBrowser(for: tab) else { return }
    handle.setVisible(true)
    visibleTabIDs.insert(tab.id)
    extractFaviconAccentIfNeeded(for: tab)
  }

  /// Drops the tab's browser (done, suspension, archive). The tab keeps its URL (URL-only restore).
  /// `afterCommit` (a page closed: D, ⌘W, a row's ✓) with `closesBrowsersAfterCommit` on: the page is forgotten at once
  /// as always, and its browser is hidden and muted at once, but closed only after the window's commit
  /// (`closeAfterCommit`): that close's teardown in the engine (Chromium's message pump) then comes after the frame that
  /// shows the next page, not before it.
  public func unload(_ tab: BrowserTab, afterCommit: Bool = false) {
    comebacks.unloaded(tab)
    retiringFocus.remove(tab.id)
    retiringFocusWindows[tab.id] = nil
    finishEngineSwitch(of: tab)
    unshownBrowsers.removeValue(forKey: tab.id)?.close(force: true)
    crossEngineBack[tab.id] = nil
    if let handle = browsers[tab.id] { forgetCertificateWarning(registeredID(of: handle)) }
    // A tab that switched: its serial moves on (it only ever grows), so a late answer for a switch before the unload
    // matches neither the page made again nor a switch after it. A tab that never switched has none and gets none.
    if let serial = engineSwitchSerials[tab.id] { engineSwitchSerials[tab.id] = serial &+ 1 }
    guard let handle = browsers.removeValue(forKey: tab.id) else { return }
    if webKitRouting.isOn || handle.pageEngine == .webkit { webKitRouting.forget(tab, browser: handle) }
    let wasVisible = visibleTabIDs.contains(tab.id), wasInPictureInPicture = tab.liveState.isInPictureInPicture
    typedTabs.remove(tab.id)
    hiddenSince[tab.id] = nil
    leftAt[tab.id] = nil
    loadedAhead.remove(tab.id)
    loadEndedAhead[tab.id] = nil
    askedAfterLoad[tab.id] = nil
    freedBeforeAhead.remove(tab.id)
    askedWhileAhead.remove(tab.id)
    crashedWhileHidden.remove(tab.id)
    forgetTrouble(of: tab.id)
    openedAt[tab.id] = nil
    shownAt[tab.id] = nil
    toolbarHolds[tab.id] = nil
    toolbarOrigins[tab.id] = nil
    toolbarLooks[tab.id] = nil
    toolbarLookSerials[tab.id] = nil
    lastRecordedURL[tab.id] = nil
    lastRealTitle[tab.id] = nil
    historyTasks[tab.id] = nil
    pendingHistoryTitle[tab.id] = nil
    lastDocumentLoaded[tab.id] = nil
    faviconAccentImageID[tab.id] = nil
    errorRetry.forget(tab.id)
    if tab.liveState.pendingDeletion {
      lastRecordedURL[tab.id] = nil
      keptNameURL[tab.id] = nil
      keptNamePage[tab.id] = nil
    }
    host?.pageQuestionsEnded(of: tab)
    onBrowserGone?(tab.id)
    onBrowserIDGone?(handle.id)
    tabIDByBrowser = tabIDByBrowser.filter { $0.value != tab.id }
    pendingTabs[tab.id] = nil
    visibleTabIDs.remove(tab.id)
    handle.view.removeFromSuperview()
    if afterCommit, closesBrowsersAfterCommit {
      closeAfterCommit(handle, wasVisible: wasVisible, wasInPictureInPicture: wasInPictureInPicture)
    } else {
      handle.close(force: true)
    }
    let live = tab.liveState
    live.hasBrowser = false
    live.isDiscarded = false
    live.loadState = .notLoaded
    live.mainContentLoadedAt = nil
    live.navigationPendingSince = nil
    live.canGoBack = false
    live.canGoForward = false
    live.isAudible = false
    live.hasVideo = false
    setInPictureInPicture(false, of: tab)
    setPlayingVideo(false, of: tab)
    setScreenShare(nil, of: tab)  // its shares end with its browser
    editableFocusDisplayTasks.removeValue(forKey: tab.id)?.cancel()
    cancelSlowPageCheck(for: tab.id)
    live.isEditableFocused = false
    live.setDisplayedEditableFocused(false)
    setMediaSession(nil, of: tab)
    live.mediaDismissed = false
    live.isFullscreen = false
    live.fullscreenExitPending = false
    leaveEngineFullscreenWindow(live)
    live.startedFirstLoad = false
    live.findResult = nil
    live.findOpensBackward = false
    live.isFinding = false
    live.openingFromExternalLink = false
    live.externalLinkRedirected = false
    live.trouble = nil
    live.troublePicture = nil
  }

  // MARK: Closing after the window's commit

  /// A closed page's browser closes after the window's commit (`unload(_:afterCommit:)`). Off by default (core tests and
  /// other hosts close at once); the app turns it on unless `DEW_CLOSE_UNLOAD_NOW=1` (or an earlier switch of its lane).
  public var closesBrowsersAfterCommit = false
  /// True while the frame that shows the next page hasn't been committed yet (the app's next-turn refresh is still
  /// waiting): the closes wait for the next commit, at most `closeHeldPassesLimit` run-loop passes.
  public var holdsClosesAfterCommit: (@MainActor () -> Bool)?
  static let closeHeldPassesLimit = 3
  /// Closed pages' browsers waiting for the commit (`runClosesAfterCommit`). Each is already no page's: Undo of the close
  /// (or any reopen) makes a new browser, and only these old ones close.
  private var closesAfterCommit: [any BrowserHandle] = []
  private var closeObserverPending = false
  private var closeHeldPasses = 0
  /// Closes of closed pages' browsers run after the window's commit since launch (diagnostics, tests).
  public private(set) var closesRunAfterCommit = 0

  /// Hidden and muted now (and out of Picture in Picture), so in the gap the page is neither seen, heard nor given input
  /// (its view left the window above). Its delegate calls in the gap find no page (`tabIDByBrowser` no longer has it):
  /// nothing of it reaches the tab, its media card or its toolbar. Then closed by an observer of the main run loop after
  /// its Core Animation commit (order 2,000,001 at `beforeWaiting`/`exit`, as `AppState.syncEngineVisibilityAfterCommit`
  /// and the workspace switch's hide use), in the same pass, before the main thread waits for the next event.
  private func closeAfterCommit(_ handle: any BrowserHandle, wasVisible: Bool, wasInPictureInPicture: Bool) {
    handle.setAudioMuted(true)
    if wasInPictureInPicture { handle.exitPictureInPicture() }
    if wasVisible { handle.setVisible(false) }
    closesAfterCommit.append(handle)
    guard !closeObserverPending else { return }
    closeObserverPending = true
    closeHeldPasses = 0
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 2_000_001) { [weak self] observer, _ in
      MainActor.assumeIsolated {
        guard let self, self.closeObserverPending else {
          CFRunLoopObserverInvalidate(observer)
          return
        }
        if self.closeHeldPasses < Self.closeHeldPassesLimit, self.holdsClosesAfterCommit?() == true {
          self.closeHeldPasses += 1
          return
        }
        CFRunLoopObserverInvalidate(observer)
        self.runClosesAfterCommit()
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    // Added inside a `beforeWaiting` callout, it would miss this pass and wait for the next event: wake the loop.
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  /// Closes the closed pages' browsers waiting for the commit, now (the observer; tests).
  public func runClosesAfterCommit() {
    closeObserverPending = false
    let handles = closesAfterCommit
    closesAfterCommit = []
    closesRunAfterCommit += handles.count
    for handle in handles { handle.close(force: true) }
  }

  /// Closed pages' browsers still waiting for the commit (tests: none is left behind).
  public var closesWaitingForCommit: Int { closesAfterCommit.count }

  /// Frees hidden pages in place when the engine can (`BrowserEngine.canDiscardPages`, Chromium patch 0009). Off: the
  /// automatic passes close pages' browsers, as on an engine without the patch (tests of that path).
  public var discardsPages = true
  /// The automatic passes free a page keeping its history and page state (it reloads where it was when shown).
  public var keepsHistoryWhenFreeing: Bool { discardsPages && engine.canDiscardPages }
  /// Pages freed in place since launch (diagnostics).
  public private(set) var discardedCount = 0

  /// Frees `tab`'s hidden page in place (`BrowserHandle.discard`): its document goes, and its renderer once nothing else
  /// uses it; its browser keeps the back/forward history, the scroll position and typed form fields of each entry, and
  /// loads it again when the page is shown (or `ensureBrowser` wants it). False when the engine can't, the page is shown
  /// or loading, or the engine refuses (a navigation about to commit): nothing changed. Unlike `unload` this doesn't ask
  /// whether the page should go (`SuspensionPolicy` does).
  @discardableResult
  public func discard(_ tab: BrowserTab) -> Bool {
    guard keepsHistoryWhenFreeing, let handle = browsers[tab.id], handle.capabilities.canDiscard, !visibleTabIDs.contains(tab.id) else { return false }
    if tab.liveState.isDiscarded { return true }
    // A navigation in flight would be cut off (content reloads only the entry it was on). A crashed page has no renderer
    // to free and is reloaded when shown (`renderProcessTerminated`): recovered, never also discarded.
    guard !handle.state.isLoading, !tab.liveState.isCrashed, !crashedWhileHidden.contains(tab.id), handle.discard() else {
      return false
    }
    discardedCount += 1
    // Its reload when shown is the discard's, not a crash reload's (`CrashReload` follows only those).
    crashReloads[tab.id] = nil
    typedTabs.remove(tab.id)
    hiddenSince[tab.id] = nil
    toolbarHolds[tab.id] = nil
    lastDocumentLoaded[tab.id] = nil
    loadedAhead.remove(tab.id)
    loadEndedAhead[tab.id] = nil
    host?.pageQuestionsEnded(of: tab)
    onBrowserGone?(tab.id)
    let live = tab.liveState
    live.isDiscarded = true
    live.loadState = .notLoaded
    live.mainContentLoadedAt = nil
    live.navigationPendingSince = nil
    live.isAudible = false
    live.hasVideo = false
    setInPictureInPicture(false, of: tab)
    setPlayingVideo(false, of: tab)
    setScreenShare(nil, of: tab)
    editableFocusDisplayTasks.removeValue(forKey: tab.id)?.cancel()
    cancelSlowPageCheck(for: tab.id)
    live.isEditableFocused = false
    live.setDisplayedEditableFocused(false)
    setMediaSession(nil, of: tab)
    live.mediaDismissed = false
    live.isFullscreen = false
    live.fullscreenExitPending = false
    leaveEngineFullscreenWindow(live)
    live.startedFirstLoad = false
    live.findResult = nil
    live.findOpensBackward = false
    live.isFinding = false
    comebacks.freed(tab, inPlace: true)
    return true
  }

  /// Frees a hidden page for an automatic pass (suspension, memory pressure, closed windows): in place when the engine
  /// can (`discard`), else, when `orClose`, by closing its browser (it reopens at its URL only). True when freed.
  @discardableResult
  private func free(_ tab: BrowserTab, orClose: Bool) -> Bool {
    if discard(tab) { return true }
    guard orClose else { return false }
    unload(tab)
    comebacks.freed(tab, inPlace: false)
    return true
  }

  /// Frees `tab`'s hidden page as the automatic passes do (in place when the engine can, else by closing its browser),
  /// whatever the passes' rules say (E2E: a page's comeback). False when it's shown, loading or can't be freed in place.
  @discardableResult
  public func freeHiddenPage(_ tab: BrowserTab) -> Bool {
    guard browsers[tab.id] != nil, !visibleTabIDs.contains(tab.id), !tab.isFavorite else { return false }
    return free(tab, orClose: true)
  }

  /// Pages the person unloaded by hand (Task Manager's Unload, `noteUnloadedByHand`): not loaded ahead
  /// (`loadPageAfterClosing`) until they're shown again.
  private var unloadedByHand: Set<UUID> = []

  public func noteUnloadedByHand(_ ids: [UUID]) { unloadedByHand.formUnion(ids) }

  /// Declares which tabs are on screen. Visible browsers render; the rest are hidden (throttled).
  ///
  /// `hidingOthers: false` only shows `tabs` (a workspace switch's own turn): the pages on screen
  /// before stay shown and counted on screen, and hidden ones aren't touched, until the full call (after the window's
  /// commit, `AppState.syncEngineVisibility`) hides what's left behind. The full call sets every hidden page hidden again
  /// each time; this one costs only the pages it shows.
  public func setVisibleTabs(_ tabs: [BrowserTab], hidingOthers: Bool = true) {
    if !unloadedByHand.isEmpty { unloadedByHand.subtract(tabs.map(\.id)) }
    guard hidingOthers else {
      showTabs(tabs)
      return
    }
    let ids = Set(tabs.map(\.id))
    let now = Date()
    for (id, handle) in browsers {
      let visible = ids.contains(id)
      // Hidden now: an agent's page in the hub goes back to its one size once out of its window.
      if !visible, visibleTabIDs.contains(id) {
        leftAt[id] = now
        if let tab = findTab(id) {
          syncDetachedSize(of: tab, handle)
          // Off screen, a video's plain keys go back to Dew: shown again, it takes them only after a click.
          if tab.liveState.videoKeysClicked { tab.liveState.videoKeysClicked = false }
        }
      }
      if visible != visibleTabIDs.contains(id) || !visible { handle.setVisible(visible) }
      if visible { hiddenSince[id] = nil } else if hiddenSince[id] == nil { hiddenSince[id] = now }
    }
    let changed = ids != visibleTabIDs
    visibleTabIDs = ids
    for tab in tabs { extractFaviconAccentIfNeeded(for: tab) }
    shownAfterLoadingAhead(tabs)
    reloadCrashedWhileHidden(tabs)
    comebacks.visibleTabsChanged(tabs)
    errorRetry.refreshAll()  // a failed page's retries run only while it's on screen
    onVisibleTabsChanged?(tabs)
    if changed { schedulePageAfterClosing() }
  }

  /// An agent's page in the Agents hub is one size while its view is in no window (`AgentHub.hiddenPageSize`): every time
  /// it stops being shown (the panel closed, another page or chat shown, back from a mini-window or the main pane), not
  /// the size of where it was last shown (a side pane's ~400 pt put sites in their phone layout for the agent). Others
  /// keep the size they last had. Read as the page gets its browser and each time it's hidden, so a page moved in or out
  /// of the hub takes it, or drops it, the next time it's hidden.
  private func syncDetachedSize(of tab: BrowserTab, _ handle: any BrowserHandle) {
    handle.setDetachedSize(AgentHub.isAgentPage(tab) ? AgentHub.hiddenPageSize : .zero)
  }

  /// `setVisibleTabs(_:hidingOthers: false)`: `tabs` go on screen besides those already there.
  private func showTabs(_ tabs: [BrowserTab]) {
    let kept = visibleTabIDs.subtracting(tabs.map(\.id)).compactMap(findTab)
    var added = false
    for tab in tabs where !visibleTabIDs.contains(tab.id) {
      browsers[tab.id]?.setVisible(true)
      hiddenSince[tab.id] = nil
      visibleTabIDs.insert(tab.id)
      added = true
    }
    for tab in tabs { extractFaviconAccentIfNeeded(for: tab) }
    shownAfterLoadingAhead(tabs)
    if added { schedulePageAfterClosing() }
    reloadCrashedWhileHidden(tabs)
    let visible = tabs + kept
    comebacks.visibleTabsChanged(visible)
    errorRetry.refreshAll()
    onVisibleTabsChanged?(visible)
  }

  /// A page whose renderer crashed while it was hidden reloads as it's shown (`renderProcessTerminated`), in place.
  private func reloadCrashedWhileHidden(_ tabs: [BrowserTab]) {
    for tab in tabs where crashedWhileHidden.contains(tab.id) {
      reloadCrashed(tab, followed: endedWhileHidden.remove(tab.id) == nil)
      guard let handle = browsers[tab.id] else { continue }
      handle.setVisible(true)
      visibleTabIDs.insert(tab.id)
    }
  }

  /// When each loaded page was last hidden (memory pressure frees pages hidden for a while first).
  private var hiddenSince: [UUID: Date] = [:]
  /// When each page last went from on screen to hidden: the person left it. "Unload after" counts from it
  /// (`SuspensionPolicy.leftAt`). Unlike `hiddenSince`, a page loaded hidden (opened in the background, loaded ahead)
  /// was never left: its wait counts from when it was last used or opened.
  private var leftAt: [UUID: Date] = [:]
  /// When the browser of a page never shown yet was created (⌘-click, target=_blank, a tab an extension opens, in the
  /// background). Runtime only, read by suspension and memory pressure alone (`lastUsed`): such a page counts as just
  /// used, not idle, while `lastAccessed` (Lazy Search's Recent Pages, saved) stays unset until the page is shown.
  private var openedAt: [UUID: Date] = [:]
  /// When the page was last the active page (`activate`). Runtime only, for suspension and memory pressure: a page ⌥[ / ⌥]
  /// walked back over leaves the last-accessed history (`BrowserActions.noteAccessed`), and one only shown during a walk
  /// isn't stamped, but both still count as used then (a page without a stamp counts as just used, not idle).
  private var shownAt: [UUID: Date] = [:]

  /// The time suspension and memory pressure rank a page by: when it was last stamped as used or shown, whichever is
  /// later, else when it opened.
  private func lastUsed(_ tab: BrowserTab) -> Date? {
    [tab.lastAccessed, shownAt[tab.id]].compactMap { $0 }.max() ?? openedAt[tab.id]
  }

  /// Dew is about to fill the page (a saved login, one-time code, address or card): kept loaded as if typed into
  /// (`typedTabs`), since the fill script's input events aren't trusted and the page may not restore what it wrote.
  public func notePageFilled(tabID: UUID) {
    guard browsers[tabID] != nil else { return }
    typedTabs.insert(tabID)
  }

  /// Tests that age a page shown earlier by its stamp (`lastAccessed`): it's ranked by that stamp alone again.
  public func forgetWhenShown(_ tab: BrowserTab) { shownAt[tab.id] = nil }

  /// The browser `activate` last made current, until the engine creates or hands over another browser (which Chrome
  /// may treat as its last active one).
  private weak var lastActivatedHandle: AnyObject?

  /// The active page of the focused pane, or of the key mini-window: `activate()` on every switch (extension active-tab
  /// semantics). Asking the current browser again (every display refresh — e.g. twice per sidebar drag) re-ran
  /// Chromium's widget activation (focus, paint-as-active, a burst of UI-thread work) for nothing.
  /// - Parameter notesAccess: false: the page isn't stamped as accessed (a mini-window's page becoming key).
  public func activate(_ tab: BrowserTab, notesAccess: Bool = true) {
    guard let handle = ensureBrowser(for: tab) else { return }
    handle.setVisible(true)
    shownAt[tab.id] = Date()
    if notesAccess { actions.noteAccessed(tab, settlesWalk: false) }
    guard lastActivatedHandle !== (handle as AnyObject) else { return }
    handle.activate()
    lastActivatedHandle = handle as AnyObject
  }

  // MARK: Navigation

  public func navigate(_ tab: BrowserTab, to url: URL, startsHidden: Bool? = nil) {
    defer { commandBarSubmissions.removeValue(forKey: tab.id) }
    let hidden = startsHidden ?? (!visibleTabIDs.isEmpty && !visibleTabIDs.contains(tab.id))
    // A javascript: address runs in the page that's there (a bookmarklet, `dew navigate javascript:…`, AppleScript's
    // set URL): it isn't where the page goes, and no navigation commits to correct it, so the page keeps its address.
    if url.scheme?.lowercased() == "javascript" {
      (browsers[tab.id] ?? ensureBrowser(for: tab, startsHidden: hidden))?.load(url)
      return
    }
    crashReloads[tab.id] = nil
    let wasBlank = tab.isFreshNewPage
    tab.url = url
    offerKeptName(to: tab, at: url)
    tab.liveState.lastErrorCleared()
    // A New Page shown during a ⌥[ walk leaves the walk as it is while it's blank (`BrowserActions.setPrimary`): its
    // first address is when it's used, and what settles the walk.
    if wasBlank, !tab.isNewPage, tab.isPrimary || tab.isSecondary { actions.newPageGotItsAddress(tab) }
    // Dew's own pages (New Page, a `DewPage`) are drawn by Dew: the page they replace goes, with its sound and history.
    if BrowserTab.isNewPageAddress(url.absoluteString) || DewPage.page(url) != nil { unload(tab); return }
    // Blocked (an Agents thread whose sign-ins are gone): not in a browser that's still there either.
    if tab.workspace?.browsingBlocked(forPage: tab.id) == true { unload(tab); return }
    if let b = browsers[tab.id] { b.load(url) } else { ensureBrowser(for: tab, startsHidden: hidden) }
    if let ws = tab.workspace { actions.noteNavigation(in: ws) }
  }

  public func goBack(_ tab: BrowserTab) {
    crashReloads[tab.id] = nil
    if let b = browsers[tab.id], b.state.canGoBack { b.goBack(); return }
    // The page an engine switch left (WebKit routing): Back goes to it, in the engine routing gives it now (Chromium
    // with the switch off).
    if let b = browsers[tab.id], let back = crossEngineBack.removeValue(forKey: tab.id) {
      switchEngine(tab, to: webKitRouting.backEngine(for: tab, url: back.url, was: back.engine, browser: b), url: back.url, recordsBack: false)
      return
    }
    // "Back" on a tab opened from another tab closes it and returns to the opener.
    if let opener = tab.liveState.opener, opener.workspace != nil {
      actions.removeTab(tab, userInitiated: false, canUndo: true)
      actions.goToTab(opener)
    }
  }
  public func goForward(_ tab: BrowserTab) {
    crashReloads[tab.id] = nil
    browsers[tab.id]?.goForward()
  }
  /// A crashed page reloads as `reloadCrashed` does (in place; a crash within `crashRetryWindow` of it is a crash again);
  /// a page stuck since its last report (its card showing, or waited on), as the card's Reload does (a plain reload can't
  /// commit in the stuck renderer). `byPerson`: the person's own reload (⌘R, the reload button), which the third-party
  /// cookie nudge counts (`ThirdPartyCookieNudge`); Dew's own reloads (a sign-in's, a setting's) don't.
  public func reload(_ tab: BrowserTab, ignoringCache: Bool = false, startsHidden: Bool? = nil, byPerson: Bool = false) {
    if tab.liveState.trouble == .notResponding || hangSpells[tab.id] != nil { reloadUnresponsivePage(tab); return }
    if tab.liveState.isCrashed, browsers[tab.id] != nil { reloadCrashed(tab); return }
    crashReloads[tab.id] = nil
    if byPerson { cookieNudge.reloaded(page: tab.id, at: Date()) }
    let hidden = startsHidden ?? (!visibleTabIDs.isEmpty && !visibleTabIDs.contains(tab.id))
    guard let b = browsers[tab.id] else { ensureBrowser(for: tab, startsHidden: hidden); return }
    // A page whose browser is in another cookie jar than its workspace's (moved from a workspace
    // with other cookies) is recreated in the workspace's profile instead of reloaded.
    if !b.profile.isSameJar(as: expectedProfile(for: tab)) { recreateBrowser(for: tab); return }
    b.reload(ignoringCache: ignoringCache)
  }
  /// The error card's Try Again. A WebKit page's failed load loads the address that failed again (`retryFailedLoad`):
  /// WebKit commits nothing for it, so after a failed link a reload loads the page left under the card. Everything else
  /// reloads as `reload` does: a Chromium page's error is committed at the failed address, so its reload retries that
  /// (and drops the card at once; WebKit's retry keeps it until the try commits or fails); a crashed or stuck page, or one
  /// in another cookie jar; and a failed form submit (POST), which the retry would load as a GET without its form, as
  /// `ErrorAutoRetry` never retries one: the reload shows the form again.
  public func tryAgain(_ tab: BrowserTab) {
    guard let b = browsers[tab.id], b.pageEngine == .webkit, let error = b.state.lastError, !error.isPost,
          tab.liveState.trouble == nil, !tab.liveState.isCrashed, hangSpells[tab.id] == nil,
          b.profile.isSameJar(as: expectedProfile(for: tab)) else {
      reload(tab)
      return
    }
    crashReloads[tab.id] = nil
    b.retryFailedLoad()
  }
  public func stop(_ tab: BrowserTab) {
    tab.liveState.slowPageStopped(pendingURL: browsers[tab.id]?.state.pendingNavigationURL)  // "Stopped loading <host>"
    browsers[tab.id]?.stopLoading()
  }
  public func canGoBack(_ tab: BrowserTab) -> Bool {
    tab.liveState.canGoBack || crossEngineBack[tab.id] != nil || (tab.liveState.opener?.workspace != nil)
  }

  // MARK: The error card's retries (`ErrorAutoRetry`)

  /// The page as `errorRetry` sees it (`state`: the engine's, when the caller has it); nil without a browser.
  private func errorRetryPage(_ tab: BrowserTab, state: BrowserState?) -> ErrorAutoRetry.Page? {
    guard let browser = browsers[tab.id], !tab.liveState.pendingDeletion else { return nil }
    let state = state ?? browser.state
    return ErrorAutoRetry.Page(error: tab.liveState.loadState.error, busy: state.isLoading || state.navigationPendingSince != nil,
                               visible: shownForRetry(tab).map(isOnScreen) ?? false, failures: state.loadFailureCount)
  }

  /// The page that shows `tab`, for the error card's retries: itself, or Catch the Raccoon's page while the game `tab`
  /// offered is the one shown (`TabLiveState.raccoonOfferedBy`; the game covers it). Its retries go on, so it loads again
  /// when the internet is back, and the game then closes (`RaccoonGamePage`). Nil: neither is shown.
  private func shownForRetry(_ tab: BrowserTab) -> BrowserTab? {
    if visibleTabIDs.contains(tab.id) { return tab }
    for id in visibleTabIDs { if let shown = findTab(id), shown.liveState.raccoonOfferedBy == tab.id { return shown } }
    return nil
  }

  private func retryFailedLoad(_ id: UUID) -> Bool {
    guard let browser = browsers[id], browser.state.lastError != nil else { return false }
    browser.retryFailedLoad()
    return true
  }

  // MARK: Popups (modal)

  public func popupSource(of popup: any BrowserHandle) -> BrowserTab? { popups[registeredID(of: popup)].flatMap(findTab) }

  /// A page's pop-up or Peek as agents reach it (`dew tabs`, `--tab popup-<id>`): a page of its own over its opener.
  @MainActor public struct AgentPopup {
    /// Its browser's id when listed (`BrowserHandle.id`): what its ref and markers go by, as an extension's
    /// (`ExtensionDebuggers`).
    public let id: BrowserID
    public let handle: any BrowserHandle
    public let isPeek: Bool
    public let opener: BrowserTab
    /// The pop-ups and Peeks between `opener` and this one that opened it, outermost first (a Peek's page's pop-up: the
    /// Peek): each acts for the next, so agents' site checks go through every one.
    public let openedVia: [any BrowserHandle]

    init(handle: any BrowserHandle, isPeek: Bool, opener: BrowserTab, openedVia: [any BrowserHandle] = []) {
      id = handle.id; self.handle = handle; self.isPeek = isPeek; self.opener = opener; self.openedVia = openedVia
    }
  }

  /// The pop-ups and Peeks between a pop-up's page and it (`AgentPopup.openedVia`), by its registered id: its parent
  /// (`popupParents`, else the Peek it shows over), that one's, up to the page.
  private func openedVia(_ key: BrowserID) -> [any BrowserHandle] {
    var chain: [any BrowserHandle] = []
    var seen: Set<BrowserID> = [key]
    var at = key
    while let parent = popupParents[at] ?? peekPopups[at].map(\.peek), seen.insert(parent).inserted, let handle = popupHandles[parent] {
      chain.insert(handle, at: 0)
      at = parent
    }
    return chain
  }

  /// The pop-ups and Peeks over `tab` an agent may reach: its Peeks, then its pop-ups (a Peek's own among them), each in
  /// the order Chromium made them. Never an extension's own window shown as one (`unparentedPopups`): an extension's pages
  /// aren't an agent's.
  public func agentPopups(of tab: BrowserTab) -> [AgentPopup] {
    popups.filter { $0.value == tab.id && !unparentedPopups.contains($0.key) }
      .compactMap { id, _ in popupHandles[id].map { AgentPopup(handle: $0, isPeek: peeks.contains(id), opener: tab, openedVia: openedVia(id)) } }
      .sorted { ($0.isPeek ? 0 : 1, $0.id.rawValue) < ($1.isPeek ? 0 : 1, $1.id.rawValue) }
  }

  /// The pop-up or Peek whose browser is `id` (its id now, or the one it was registered under), as `agentPopups` lists it.
  public func agentPopup(_ id: BrowserID) -> AgentPopup? {
    guard let key = popupHandles[id] != nil ? id : popupHandles.first(where: { $0.value.id == id })?.key,
          let handle = popupHandles[key], !unparentedPopups.contains(key), let opener = popups[key].flatMap(findTab) else { return nil }
    return AgentPopup(handle: handle, isPeek: peeks.contains(key), opener: opener, openedVia: openedVia(key))
  }

  /// The size an extension's popup window asked for (`chrome.windows.create` / `update`), nil for other popups: its card
  /// takes it. Observable (the source page's `TabLiveState.popupContentSizes`).
  public func popupContentSize(of popup: any BrowserHandle) -> CGSize? {
    let id = registeredID(of: popup)
    return popups[id].flatMap(findTab)?.liveState.popupContentSizes[id]
  }

  /// The width a page's `popup` asked for when it opened (`window.open`'s `width=`); nil when it asked for none.
  public func popupRequestedWidth(of popup: any BrowserHandle) -> CGFloat? {
    let id = registeredID(of: popup)
    return popups[id].flatMap(findTab)?.liveState.popupRequestedWidths[id]
  }

  /// The page a download came from: the one whose browser started it (a popup's: the page that opened it), and whether
  /// Dew Agent is off for it (a private page or popup). Nil when no page has that browser.
  public func downloadSource(_ browser: BrowserID) -> (tab: BrowserTab, dewAgentIsOff: Bool)? {
    if let tab = tabIDByBrowser[browser].flatMap(findTab) { return (tab, dewAgentIsOff(on: tab)) }
    // A Peek kept as a page before Chromium made its browser is a page's under its earlier id.
    if let tab = browsers.first(where: { $0.value.id == browser }).flatMap({ findTab($0.key) }) { return (tab, dewAgentIsOff(on: tab)) }
    // A Peek made after its card showed is registered under its handle's id from before Chromium made the browser; the
    // download reports the browser's own (`registeredID(of:)`, by the handle).
    let id = popups[browser] != nil ? browser : popupHandles.first(where: { $0.value.id == browser })?.key ?? browser
    if let tab = popups[id].flatMap(findTab) { return (tab, dewAgentIsOff(on: tab) || popupHandles[id]?.profile.isIncognito == true) }
    return nil
  }

  /// The popup browser presented for `tab` (clicking the source tab re-presents it).
  public func popupHandle(for tab: BrowserTab) -> (any BrowserHandle)? {
    tab.liveState.popupBrowserID.flatMap { popupHandles[$0] }
  }

  public func closePopup(_ popup: any BrowserHandle) {
    lastActivatedHandle = nil
    let id = registeredID(of: popup)
    forgetPeek(id, browser: popup)
    peekPopups[id] = nil
    unparentedPopups.remove(id)
    typedPopups.remove(id)
    postedPopups.remove(id)
    pendingPosts[id] = nil
    popupLocks[id] = nil
    // The page sees its pop-up gone now (`window.closed`) and may ask for its cookies at once: the nudge counts the close
    // here, before the browser's own close comes (`didClose`).
    if let sourceID = cookieNudgePopups.removeValue(forKey: id) { cookieNudge.popupClosed(page: sourceID, at: Date()) }
    guard let sourceID = popups.removeValue(forKey: id) else { return }
    popupHandles[id] = nil
    findTab(sourceID)?.liveState.forgetPopup(id)
    popup.close(force: false)
  }

  /// "Send to side" / "Pop-out to mini-window": reuse the popup's browser as a real tab (a favorite's goes where its links
  /// do, `destination(forPagesOf:)`, signed in). Sent to the side, it's Side's page, in the split screen (that workspace
  /// is switched to). Anything else never changes what the main window shows ("Pop out" leaves the
  /// opener shown, an OAuth opener in Side among them): its panes, split screen and focus stay, and the page shows only
  /// in its mini-window. Keep as page and a favorite's sign-in show it themselves (`goToTab`). A subpage (`parent`, when
  /// it's a page of that workspace) goes in its parent's section, as its page's links do: a popup popped out from a Side
  /// page is a Side subpage, as one from a Main page is a Main one (rule: a subpage sits right after its parent,
  /// in the same section and folder). A kept Peek the same way.
  @discardableResult
  public func adoptPopup(_ popup: any BrowserHandle, inSide: Bool, asChildOf parent: BrowserTab?) -> BrowserTab? {
    // A Peek's page's pop-ups go to the page it becomes, in the order they opened (the last on top, the page linked to
    // it), not closed with the Peek (`peekWent`); closed if none is made.
    let id = registeredID(of: popup)
    let peekPopupIDs = peekPopups.filter { $0.value.peek == id }.sorted { $0.value.order < $1.value.order }.map(\.key)
    for child in peekPopupIDs { peekPopups[child] = nil }
    let tab = adoptAsPage(popup, inSide: inSide, asChildOf: parent)
    // A page docks its DevTools again (a sign-in popup's kept it in a window of its own: `AppEffects.presentPopup`).
    if tab != nil { popup.keepDevToolsInOwnWindow(false) }
    for child in peekPopupIDs {
      guard let handle = popupHandles[child] else { continue }
      if let tab { handPopup(child, handle, to: tab) } else { closePopup(handle); host?.popupDidClose(handle) }
    }
    return tab
  }

  /// A Peek's page's pop-up `id` becomes `tab`'s, the page the Peek was kept as: its card moves to that page's list.
  private func handPopup(_ id: BrowserID, _ handle: any BrowserHandle, to tab: BrowserTab) {
    guard let from = popups[id].flatMap(findTab) else { return }
    if let width = from.liveState.popupRequestedWidths[id] { tab.liveState.popupRequestedWidths[id] = width }
    from.liveState.forgetPopup(id)
    popups[id] = tab.id
    if cookieNudgePopups[id] != nil { cookieNudgePopups[id] = tab.id }
    tab.liveState.popupBrowserID = id
    host?.movePopup(handle, to: tab)
  }

  /// Where a link or kept Peek from `source` lands when it has no unpinned opener in `workspace`: the configured
  /// section edge with the Pinned section on, else `.nextToOpener` so Classic sidebar keeps its placement.
  func linkEdgePlacement(from source: BrowserTab?, into workspace: Workspace) -> CreateTabUseCase.Placement {
    guard PinnedSection.isEnabled, let source else { return .nextToOpener }
    return source.isFavorite || source.workspace !== workspace || PinnedSection.contains(source) ? .sectionEdge : .nextToOpener
  }

  private func adoptAsPage(_ popup: any BrowserHandle, inSide: Bool, asChildOf parent: BrowserTab?) -> BrowserTab? {
    let id = registeredID(of: popup)
    forgetPeek(id, browser: popup)
    peekPopups[id] = nil
    let wasExtensionWindow = unparentedPopups.remove(id) != nil
    let typed = typedPopups.remove(id) != nil, posted = postedPopups.remove(id) != nil
    let pendingPost = pendingPosts.removeValue(forKey: id)
    let lock = popupLocks.removeValue(forKey: id) ?? EngineSwitchLock()
    guard let sourceID = popups.removeValue(forKey: id) else { return nil }
    popupHandles[id] = nil
    let source = findTab(sourceID)
    source?.liveState.forgetPopup(id)
    let url = popup.state.url ?? URL(string: "about:blank")!
    // Another workspace is switched to only once the page has the popup's browser (`openChildTab`).
    guard let workspace = destination(forPagesOf: source) else {
      popup.close(force: true)
      return nil
    }
    let parent = inSide || parent?.workspace !== workspace ? nil : parent
    guard let tab = actions.createTab(in: workspace, url: url, switchToTab: inSide && workspace === library.currentWorkspace,
                                      displayInSideView: inSide || parent?.displayInSideView == true,
                                      parent: parent, placement: linkEdgePlacement(from: source, into: workspace),
                                      title: popup.state.title) else {
      popup.close(force: true)
      return nil
    }
    // Opened by a page of a thread's folder in Agents: in that folder, with its sign-ins, before it's adopted.
    actions.inheritAgentThread(tab, from: source)
    actions.inheritPageProfile(tab, from: source)
    if wasExtensionWindow { extensionWindowPages.insert(tab.id) }
    adopt(popup, for: tab)
    // What its document holds comes with it (WebKit routing's funnel, and turning routing off, keep such a page).
    if webKitRouting.isOn || popup.pageEngine == .webkit { webKitRouting.pageAdopted(tab, edited: typed, replayable: !posted, pendingReplayable: !(pendingPost ?? posted), lock: lock) }
    if inSide { didOpenPage(tab, from: source, foreground: true) }
    return tab
  }

  // MARK: Peek

  /// `popup` is a Peek: a link shown over its page (a popup that closes with Undo and can be kept as a page).
  public func isPeek(_ popup: any BrowserHandle) -> Bool { peeks.contains(registeredID(of: popup)) }

  /// The Peek's visible state (nil once it isn't a Peek).
  public func peekFind(for popup: any BrowserHandle) -> PeekFindState? { peekFinds[registeredID(of: popup)] }

  /// `id` is no longer a Peek: its find ends (a kept or sent-on page starts without the bar or its highlights).
  private func forgetPeek(_ id: BrowserID, browser: any BrowserHandle) {
    guard peeks.remove(id) != nil else { return }
    if peekFinds.removeValue(forKey: id)?.isFinding == true { browser.stopFinding(clearSelection: true) }
    peekWent(id)
  }

  /// The Peek `id` went (closed, kept as a page, sent on, its browser gone): an extension's window over it stays open,
  /// over the page in front once the Peek has gone (the one it was over, or the page it was kept as), on the next turn.
  private func peekWent(_ id: BrowserID) {
    // Its page's pop-ups close with it; kept as a page, they went to that page first (`adoptPopup`). Undo brings back
    // the Peek alone.
    for popup in peekPopups.filter({ $0.value.peek == id }).keys {
      peekPopups[popup] = nil
      guard let handle = popupHandles[popup] else { continue }
      closePopup(handle)
      host?.popupDidClose(handle)
    }
    let over = extensionWindowPeeks.filter { $0.value == id }.map(\.key)
    guard !over.isEmpty else { return }
    for window in over { extensionWindowPeeks[window] = nil }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      for window in over {
        guard let handle = self.popupHandles[window], let from = self.popups[window].flatMap(self.findTab) else { continue }
        // Where it may show (not a private page for a window of a kept profile); else on the page it was over.
        let place = self.extensionWindowPlace(moving: window).flatMap { self.mayShow(handle, over: $0.source) ? $0 : nil } ?? (from, nil)
        self.placeExtensionWindow(window, handle, from: from, at: place)
      }
    }
  }

  /// A link the page of `browser` opens in a new page shows in Peek instead: a ⌘⌥-click on any page (Chromium 154 opens
  /// it in split view, `.newWindow` here, where it went before Peek; ⇧-click still does); a link a favorite or a pinned
  /// page opens in a new page (target=_blank,
  /// `window.open`), each unless switched off in Preferences › External links. ⌘-click (or ⌘⇧-click) opens a page, on
  /// purpose. Not from a popup. A mini-window's page Peeks too, in its mini-window; its other new
  /// pages ask "Open subpage?" there.
  private func opensInPeek(_ disposition: OpenDisposition, from browser: any BrowserHandle, source: BrowserTab) -> Bool {
    guard tab(for: browser) === source, !source.liveState.pendingDeletion else { return false }
    // Pointer action: link-peek
    let modifiers = linkClickModifiers().intersection([.command, .option, .shift, .control])
    switch disposition {
    case .newWindow, .newBackgroundTab:
      return modifiers == [.command, .option]
    case .newForegroundTab:
      guard !modifiers.contains(.command) else { return false }
      return source.isFavorite ? preferences.peekFavoriteLinks : source.pinned && preferences.peekPinnedPageLinks
    default:
      return false
    }
  }

  /// A plain click on a link to another site in a favorite or a pinned page shows it in Peek instead of leaving the
  /// page. A link on the same site, a form, a script's navigation without a click, a modifier key held and a sign-in
  /// page (the site's own login, often on another domain) navigate normally; so do the off switches. In a mini-window
  /// too, its Peek shown there. A click through the site's own redirect (a search engine's or a forum's link tracker,
  /// `/url?q=…`, `out.reddit.com`) peeks when the redirect leaves the site: the page hasn't left yet, so it's compared
  /// with the page as shown.
  private func peeksLinkClick(_ request: NavigationRequest, in browser: any BrowserHandle, source: BrowserTab) -> Bool {
    guard request.userGesture, request.transition == "link", !source.liveState.pendingDeletion,
          source.isFavorite ? preferences.peekFavoriteLinks : source.pinned && preferences.peekPinnedPageLinks,
          // Pointer action: link-peek
          linkClickModifiers().intersection([.command, .option, .shift, .control]).isEmpty,
          let from = SiteMatching.host(of: browser.state.url ?? source.url), let to = SiteMatching.host(of: request.url),
          !SiteMatching.sameSite(from, to),
          // An identity provider sending the page back to its site (`/callback?code=…`): the sign-in ends in place.
          !LeftoverPages.isAuthorizationPage(browser.state.url ?? source.url) else { return false }
    return !Self.isSignInPage(request.url, host: to)
  }

  /// Sign-in and authorization pages: the ones a signed-in page is known by (`LeftoverPages.isSignInPage`: identity
  /// services, "/oauth/authorize", "/login", "/sessions", …) and a site's own sign-in host ("accounts.", "login.", …).
  static func isSignInPage(_ url: URL, host: String) -> Bool { LeftoverPages.isSignInLink(url) }

  /// Shows `child` in Peek over `source` (a popup of `source`'s, shown by the host).
  private func presentPeek(_ child: any BrowserHandle, for source: BrowserTab) {
    popups[child.id] = source.id
    popupHandles[child.id] = child
    peeks.insert(child.id)
    peekFinds[child.id] = PeekFindState()
    child.delegate = delegateProxy
    child.setAutomaticPageWidthFit(preferences.automaticPageWidthFit)
    source.liveState.popupBrowserID = child.id
    if source.workspace?.isPrivate != true { Analytics.capture(.peekOpened) }
    host?.presentPopup(child, for: source)
  }

  /// Closes the Peek `popup` (✓, D / ⌘W, Esc, a click beside it; the host dismisses its card). Undo shows its page in
  /// Peek again.
  ///
  /// `windowMovedOn`: closed because its window went to another page (⌃Tab, ⌘T, a workspace…,
  /// `AppState.closePeekIfWindowMovedOn`), which gets its toast and shows it in that window (it may not be the active
  /// one). Its Undo goes back to the page first and opens the Peek once the page shows (`TabRuntimeHost.reopenPeek`); a
  /// Peek closed in place reopens where its page is, as before.
  public func closePeek(_ popup: any BrowserHandle, windowMovedOn toast: ((ActionToast) -> Void)? = nil) {
    let source = popupSource(of: popup)
    let url = popup.state.url
    let signIn = signInTrails[registeredID(of: popup)]
    closePopup(popup)
    guard let source, let url else { return }
    // Closed at a sign-in's step ("check your email": the mail's magic link signs in in another page): its page shows
    // whatever it is now. Closed at the sign-in page itself (changed their mind): the page is left as it was.
    if signIn?.signingIn == true, LeftoverPages.hasSignInStepWord(url) { reload(source) }
    let movedOn = toast != nil
    // Peek again over its page (nothing if that page went).
    actions.fx.registerUndo(title: BrowserActions.peekClosedTitle, menuName: "Close Peek", stack: false, scope: .pages([source]),
                            undo: { [weak self, weak source] in
      guard let self, let source, !source.liveState.pendingDeletion, source.workspace != nil || source.isFavorite else { return }
      // In a mini-window it never moved on (nothing switches under it): reopened there, as a Peek closed in place.
      guard movedOn, source.liveState.miniWindowID == nil else { return self.showInPeek(url, over: source, signIn: signIn) }
      self.actions.goToTab(source, userInitiated: false)
      self.host?.reopenPeek(over: source) { [weak self, weak source] in
        guard let self, let source else { return }
        self.showInPeek(url, over: source, signIn: signIn)
      }
    }, cleanup: nil)
    let closed = ActionToast(title: "Peek closed", icon: "eye.slash", primary: !source.displayInSideView, showsUndo: true)
    if let toast { toast(closed) } else { actions.fx.present(toast: closed) }
  }

  /// Peek's browser is made at once, before its card shows, as before (`DEW_PEEK_OPEN_OLD=1`; kill switch).
  static let peekOpensOld = ProcessInfo.processInfo.environment["DEW_PEEK_OPEN_OLD"] == "1"

  /// `url` in a new browser, in Peek over `source` (a link clicked in it; Undo of a closed Peek): where `source` is now, its
  /// mini-window or the main window. The card shows first: Chromium makes the browser in the turn after the frame that
  /// opens it (making it took ~22 ms on an M2 before the card's first frame, 2.24), and its page loads from there.
  /// `pageEngine`: Chromium, unless the caller routed it (`openLinkInNewPage`).
  private func showInPeek(_ url: URL, over source: BrowserTab, signIn: LeftoverPages.SignInTrail? = nil, pageEngine: PageEngine = .chromium) {
    guard !source.liveState.pendingDeletion, source.workspace != nil || source.isFavorite else { return }
    let handle = engine.createBrowser(BrowserConfig(initialURL: nil, profile: expectedProfile(for: source),
                                                    createsAfterCommit: !Self.peekOpensOld, engine: pageEngine))
    handle.load(url)
    // A sign-in Peek brought back (Undo) is followed again, where its sign-in was (a code to type).
    followSignIn(handle, openedBy: source, isPopup: false, followsOwnSite: true)
    if let signIn { signInTrails[registeredID(of: handle)] = signIn }
    presentPeek(handle, for: source)
  }

  /// Keep as a page (⌥→, ⌘O in Classic): the Peek becomes a subpage of the page it was opened from, and is shown
  /// (a favorite's: a page where its links go, `destination(forPagesOf:)`, as before Peek).
  @discardableResult
  public func keepPeek(_ popup: any BrowserHandle) -> BrowserTab? {
    let source = popupSource(of: popup)
    // Kept while its sign-in's grace runs: it's the person's page now, never closed as signed in.
    let id = registeredID(of: popup)
    signInCloses.removeValue(forKey: id)?.cancel()
    signInTrails[id] = nil
    guard let tab = adoptPopup(popup, inSide: false, asChildOf: source?.isFavorite == true ? nil : source) else { return nil }
    tab.liveState.opener = source
    actions.goToTab(tab, userInitiated: false)
    didOpenPage(tab, from: source, foreground: true)
    return tab
  }

  /// The page's browser went (closed, replaced, unloaded): no engine window shows it any more.
  private func leaveEngineFullscreenWindow(_ live: TabLiveState) {
    guard live.inEngineFullscreenWindow else { return }
    live.inEngineFullscreenWindow = false
    live.inFullscreenWindow = false
  }

  /// The page whose browser shows its fullscreen in `window`, the engine's own (`BrowserHandle.ownFullscreenWindow`).
  public func tab(inOwnFullscreenWindow window: NSWindow) -> BrowserTab? {
    for (id, browser) in browsers where browser.ownFullscreenWindow === window {
      if let tab = findTab(id) { return tab }
    }
    return nil
  }

  /// Chromium let the page in the Peek `popup` go full screen, inside the card: the host makes it a page of its own (a
  /// turn later: moving it re-hosts its view, not inside the engine's report), whose full screen the shell presents as
  /// any page's. The same browser: the video plays on, where it was. Not once the Peek has gone (closed, kept, sent on),
  /// nor when its page has left full screen meanwhile (a page in and out within the turn stays a Peek).
  private func peekWentFullScreen(_ popup: any BrowserHandle) {
    let id = registeredID(of: popup)
    Task { @MainActor [weak self, weak popup] in
      guard let self, let popup, self.peeks.contains(id), popup.state.isFullscreen else { return }
      self.host?.peekWentFullScreen(popup)
    }
  }

  // MARK: Suspension

  /// Frees pages that are hidden and either left for longer than "Unload after" (`Preferences.pageUnloadDelay`) or not
  /// among the 10 most recently accessed: in place when the engine can, keeping their history (`discard`), else by
  /// closing their browser. Favorites keep theirs (they run like desktop apps).
  public func runSuspensionPass(now: Date = Date()) {
    // The list may have changed since (a page moved, closed or opened next to the one on screen, the page pinned).
    let next = nextUp().ids
    if next != nextUpTabIDs { nextUpTabIDs = next; schedulePageAfterClosing() }
    guard preferences.enableAutomaticPageSuspension else { return }
    for id in SuspensionPolicy.tabsToSuspend(suspensionCandidates, now: now, maxIdle: preferences.pageUnloadDelay.seconds) {
      guard let tab = findTab(id) else { continue }
      // The policy let a page with back/forward history go only to be freed in place: it never loses it here.
      free(tab, orClose: !tab.liveState.canGoBack && !tab.liveState.canGoForward)
    }
  }

  /// When the next hidden page's "Unload after" wait ends, for the suspension timer to run the pass then
  /// (`SuspensionPolicy.nextDeadline`); nil with suspension off or no page waiting.
  public func nextSuspensionDeadline(now: Date = Date()) -> Date? {
    guard preferences.enableAutomaticPageSuspension else { return nil }
    return SuspensionPolicy.nextDeadline(suspensionCandidates, now: now, maxIdle: preferences.pageUnloadDelay.seconds)
  }

  /// Read-only policy snapshot for diagnostics; it contains identities and protection flags, never page content. Pages
  /// already freed in place aren't candidates.
  public var suspensionCandidates: [SuspensionPolicy.Candidate] {
    browsers.keys.compactMap(findTab).filter { !$0.isFavorite && !$0.liveState.isDiscarded }.map(candidate(for:))
  }

  /// The screen share `tab` runs changed: its row and the shared page's row show it (`TabLiveState.screenShare`,
  /// `sharedBy`).
  func setScreenShare(_ share: ScreenShareState?, of tab: BrowserTab) {
    let changed = tab.liveState.screenShare != share
    if changed { tab.liveState.screenShare = share }
    // Every unload and discard comes here: with this page's share as it was and no page marked, there's nothing to do.
    guard changed || !sharedMarks.isEmpty else { return }
    refreshSharedMarks()
  }

  /// Every page's `sharedBy` from the shares running now: a live page shown in a page's share is marked with that page
  /// (with several, any one of them, so the mark stays while one still shares it); every other page marked before loses
  /// its mark, also one whose browser has gone (unloaded, closed, moved to the other engine) or that left the library.
  private func refreshSharedMarks() {
    // The pages sharing a page, in a fixed order (by id: only these are sorted), the first owning its mark.
    let sharers = browsers.keys.compactMap { id in findTab(id)?.liveState.screenShare?.sharedPage.map { (id: id, page: $0) } }
    var owners: [BrowserID: UUID] = [:]
    for sharer in sharers.sorted(by: { $0.id.uuidString < $1.id.uuidString }) where owners[sharer.page] == nil {
      owners[sharer.page] = sharer.id
    }
    var marked: [UUID: WeakTab] = [:]
    if !owners.isEmpty {
      for (id, handle) in browsers {
        guard let owner = owners[handle.id], let page = findTab(id) else { continue }
        if page.liveState.sharedBy != owner { page.liveState.sharedBy = owner }
        marked[id] = WeakTab(page)
      }
    }
    for (id, old) in sharedMarks where marked[id] == nil {
      if let page = old.tab, page.liveState.sharedBy != nil { page.liveState.sharedBy = nil }
    }
    sharedMarks = marked
  }

  /// The pages `refreshSharedMarks` marked, held weakly (a closed page may come back with ⌘Z, its mark gone).
  private var sharedMarks: [UUID: WeakTab] = [:]
  private struct WeakTab {
    weak var tab: BrowserTab?
    init(_ tab: BrowserTab) { self.tab = tab }
  }

  /// The page that runs the screen share `tab` is in: itself while it shares, or the page sharing it.
  public func screenShareOwner(of tab: BrowserTab) -> BrowserTab? {
    if tab.liveState.screenShare != nil { return tab }
    return tab.liveState.sharedBy.flatMap(findTab)
  }

  /// Ends the screen share `tab` runs or is shown in (its row's mark).
  public func stopScreenShare(involving tab: BrowserTab) {
    guard let owner = screenShareOwner(of: tab) else { return }
    browser(for: owner)?.stopScreenShare()
  }

  /// The page sharing another page that could share `tab` instead (Chrome's "Share this tab instead"): `tab` is a live
  /// Chromium page that isn't in a share, of the same kind of profile, and the share's page allows switching.
  public func shareInsteadOwner(for tab: BrowserTab) -> BrowserTab? {
    guard tab.liveState.screenShare == nil, tab.liveState.sharedBy == nil, !tab.isFavorite, !BrowserTab.isInternal(tab.url),
          let handle = browser(for: tab), handle.pageEngine == .chromium, !handle.state.isDiscarded else { return nil }
    let askingIsPrivate = isPrivate(tab)
    return browsers.keys.lazy.compactMap(findTab).first {
      $0.liveState.screenShare?.canSwitch == true && $0.id != tab.id && self.isPrivate($0) == askingIsPrivate
    }
  }

  /// Shares `tab` instead in the share `shareInsteadOwner(for:)` finds.
  public func shareInstead(_ tab: BrowserTab) {
    guard let owner = shareInsteadOwner(for: tab), let page = browser(for: tab) else { return }
    browser(for: owner)?.shareInstead(page.id)
  }

  /// The page whose browser is `id`.
  public func tab(forBrowser id: BrowserID) -> BrowserTab? {
    browsers.first { $0.value.id == id }.flatMap { findTab($0.key) }
  }

  /// Who asks with engine browser `id`, for a question the app asks for it (Dew's passkey store's Touch ID card): the
  /// page whose browser it is, or the Peek or pop-up's own page it shows over, and that browser. nil for a browser Dew
  /// shows no page for, or a page loaded ahead (it asks nothing until shown).
  public func asker(forBrowser id: BrowserID) -> (tab: BrowserTab, browser: any BrowserHandle)? {
    // A link's Peek is registered before Chromium makes its browser, under its handle's id from then (`agentPopup`).
    guard let browser = browsers.values.first(where: { $0.id == id }) ?? popupHandles[id]
            ?? popupHandles.values.first(where: { $0.id == id }),
          !asksWhileLoadedAhead(browser),
          let tab = askingTab(for: browser) else { return nil }
    return (tab, browser)
  }

  private func candidate(for tab: BrowserTab) -> SuspensionPolicy.Candidate {
    SuspensionPolicy.Candidate(id: tab.id, lastAccessed: lastUsed(tab), isVisible: visibleTabIDs.contains(tab.id),
                               leftAt: leftAt[tab.id], isPlayingAudio: tab.liveState.isPlayingAudio, inMiniWindow: tab.liveState.miniWindowID != nil,
                               // A page shown in a screen share counts too: freed, its share would end.
                               isCapturingMedia: tab.liveState.sharedBy != nil
                                 || (browsers[tab.id].map { $0.state.isCapturingCamera || $0.state.isCapturingMicrophone || $0.state.isCapturingScreen } ?? false),
                               notificationsAlwaysAllowed: library.pagePreference(for: tab.url, isPrivate: isPrivate(tab))?.notifications == .always,
                               hasPopup: tab.liveState.popupBrowserID != nil,
                               hasHistory: tab.liveState.canGoBack || tab.liveState.canGoForward,
                               keepsHistoryWhenFreed: keepsHistoryWhenFreeing,
                               isInPictureInPicture: tab.liveState.isInPictureInPicture,
                               hasActiveDownload: activeDownloads.values.contains {
                                 $0.originatingBrowser == nil || $0.originatingBrowser == browsers[tab.id]?.id
                               },
                               hasEdits: typedTabs.contains(tab.id), inFullscreenWindow: tab.liveState.inFullscreenWindow,
                               isNextUp: loadsPageAfterClosing && nextUpTabIDs.contains(tab.id),
                               // Not for a card closed with its ✕: nothing is left to play it again from.
                               pausedMediaSince: tab.liveState.mediaSession == nil || tab.liveState.mediaDismissed ? nil : tab.liveState.mediaPausedAt,
                               keepLoaded: tab.keepLoaded)
  }

  /// A hidden loaded page's place in the automatic pass: kept (a favorite, or its `StayReason`), or else, with
  /// "Unload unused pages" off, kept for that (no pass runs); with it on, due (the pass frees it now) or waiting.
  private func standing(of tab: BrowserTab, due: Set<UUID>, now: Date) -> String {
    if tab.isFavorite { return "favorite" }
    if let reason = SuspensionPolicy.stayReason(candidate(for: tab), now: now) { return reason.rawValue }
    guard preferences.enableAutomaticPageSuspension else { return "unloading-off" }
    return due.contains(tab.id) ? "due" : "waiting"
  }

  /// `rendererKeep`'s order: what most likely explains a busy page staying loaded first, `waiting` last.
  private static func keepRank(_ reason: String) -> Int {
    switch reason {
    case "unloading-off": return 0
    case "due": return 1
    case "waiting": return 3
    default: return 2
    }
  }

  /// What keeps the pages renderer `pid` draws loaded, as they last answered (`rendererLabels`), for the health sample's
  /// busiest renderer: nil when no page of Dew's is known to use it.
  public func rendererKeep(_ pid: Int32, now: Date = Date()) -> HealthSample.Keep? {
    let tabs = rememberedRenderers.filter { $0.value.contains(pid) }.keys
      .compactMap(findTab).filter { !$0.liveState.isDiscarded && browsers[$0.id] != nil }
    guard !tabs.isEmpty else { return nil }
    let hidden = tabs.filter { !visibleTabIDs.contains($0.id) }
    let due = hidden.isEmpty ? [] : Set(SuspensionPolicy.tabsToSuspend(suspensionCandidates, now: now, maxIdle: preferences.pageUnloadDelay.seconds))
    let reasons = Set(hidden.map { standing(of: $0, due: due, now: now) })
      .sorted { (Self.keepRank($0), $0) < (Self.keepRank($1), $1) }
    return HealthSample.Keep(favorite: tabs.contains(where: \.isFavorite), keepLoaded: tabs.contains(where: \.keepLoaded),
                             reasons: Array(reasons.prefix(2)))
  }

  // MARK: The page after the one on screen

  /// The pages marking a page on screen as done would show (`BrowserActions.pageAfterClosing`), for the window's
  /// workspace's Main and Side pages: kept loaded by automatic suspension. A page closed in turn (going down the list,
  /// marking each as done) showed the next one blank or half drawn for 1-8 s when it wasn't loaded: not opened since
  /// Dew started (pages load as they're first shown), or freed as one of the less recent pages.
  public private(set) var nextUpTabIDs: Set<UUID> = []
  /// How long the pages on screen stay the same, loaded, before the page after them loads (a quick walk through the
  /// list loads nothing ahead; the page on screen has the network and the CPU first).
  public var pageAfterClosingDelay: Duration = .seconds(2)
  /// The person's last scroll, key, click or drag is at least this far back before a page loads ahead: making its browser
  /// takes the main thread for a moment, never in the middle of a scroll, a drag or a sidebar move.
  public var pageAfterClosingInputQuiet: TimeInterval = 1
  /// After memory pressure freed pages, nothing loads ahead for this long (it would only be freed again).
  public var pageAfterClosingPressurePause: TimeInterval = 300
  /// Off: nothing loads ahead, and suspension keeps no page for being next (E2E runs, unless they ask; unit tests, unless
  /// theirs is about it: the person's last input is the process's, which another test may have set; `nextUpTabIDs` is
  /// still kept).
  public var loadsPageAfterClosing = NSClassFromString("XCTestCase") == nil
  /// macOS says memory is short (warning or critical): nothing loads ahead.
  public var memoryIsShort: @MainActor () -> Bool = { MacHealth.pressureLevel() > 1 }
  /// Seconds since the person's last scroll, key, click or drag in the app; nil before the first since launch, when nothing
  /// loads ahead (an untouched launch stays as quiet as before: one page loaded).
  public var sinceLastInput: @MainActor () -> TimeInterval? = {
    PageComebacks.lastInputAt > 0 ? ProcessInfo.processInfo.systemUptime - PageComebacks.lastInputAt : nil
  }
  /// The last census's footprint and the budget it was checked against (`relieveMemoryPressure`): nothing loads ahead
  /// from 85 % of the budget, where the budget's pass would free it again.
  private var lastFootprint: (bytes: UInt64, budget: UInt64)?
  /// When memory pressure last freed pages.
  private var lastPressureFreeAt: Date?
  private var pageAfterClosingTask: Task<Void, Never>?
  /// Pages loaded ahead and not shown since: not the person's yet. Dropped as soon as they aren't next any more; no field
  /// they focus holds them; their visit is recorded when they're shown (`loadEndedAhead`).
  private var loadedAhead: Set<UUID> = []
  /// Pages loaded ahead whose load ended while hidden, with that document: what follows a load (`documentLoaded`) runs as
  /// they're shown, while it's still that document.
  private var loadEndedAhead: [UUID: Int] = [:]
  /// The document of each shown page whose end of load asked for the page after it.
  private var askedAfterLoad: [UUID: Int] = [:]
  /// Pages loaded ahead that had been freed in place: freed in place again when they aren't next (closing them would
  /// lose where they were).
  private var freedBeforeAhead: Set<UUID> = []
  /// Pages loaded ahead that asked something (a sign-in box, a permission, a dialog), answered no: loaded again when
  /// they're shown, so they ask then, over their own page.
  private var askedWhileAhead: Set<UUID> = []
  /// Pages loaded ahead since launch (diagnostics, tests).
  public private(set) var pagesLoadedAhead = 0

  /// What follows a page's document loading (no error) once it's the person's: its name kept, its visit, its accent.
  private func documentLoaded(_ tab: BrowserTab, state: BrowserState) {
    if let url = state.url { offerKeptName(to: tab, at: url) }  // a tab's first load there (restored, opened on it)
    recordHistory(for: tab, state: state)
    refreshSiteAccent(for: tab)
  }

  /// Pages loaded ahead are the person's once shown: a load that ended meanwhile is recorded now (its frames may still
  /// be loading: the document did load).
  private func shownAfterLoadingAhead(_ tabs: [BrowserTab]) {
    for tab in tabs {
      freedBeforeAhead.remove(tab.id)
      let asked = askedWhileAhead.remove(tab.id) != nil
      guard loadedAhead.remove(tab.id) != nil else { continue }
      let ended = loadEndedAhead.removeValue(forKey: tab.id) == tab.liveState.documentGeneration
      guard let handle = browsers[tab.id] else { continue }
      // It was answered no while hidden: loaded again now, where its question shows over its own page (its history kept).
      if asked {
        // A page refused before its first document committed (a certificate) has nothing to reload: loaded at its address.
        // (Nor one whose only document is the blank page a browser starts on.)
        if let url = tab.url, handle.state.documentURL.map({ $0.scheme?.lowercased() == "about" }) ?? true {
          handle.load(url)
        } else {
          handle.reload(ignoringCache: false)
        }
        continue
      }
      if ended { documentLoaded(tab, state: handle.state) }
    }
  }

  func isSpareBrowser(_ browser: any BrowserHandle) -> Bool {
    spareBrowser?.handle === browser
  }

  func suppressPreapprovedMediaIfSpare(_ browser: any BrowserHandle) -> Bool {
    guard isSpareBrowser(browser) else { return false }
    spareBrowser?.preloadTainted = true
    return true
  }

  /// A page loaded ahead asks something while hidden: it isn't shown over the page the person reads. The caller answers
  /// no; the page loads again when it's shown (`shownAfterLoadingAhead`), and asks then. True when that's so.
  func asksWhileLoadedAhead(_ browser: any BrowserHandle) -> Bool {
    if let spare = spareBrowser, spare.handle === browser {
      spareBrowser?.preloadTainted = true
      return true
    }
    guard let tab = tab(for: browser), loadedAhead.contains(tab.id), !visibleTabIDs.contains(tab.id) else { return false }
    askedWhileAhead.insert(tab.id)
    return true
  }

  /// A page loaded ahead starts a download while hidden ("your download will begin shortly"): refused, as a question
  /// would be (no file, no folder panel over the page on screen); it loads again, and downloads, when it's shown.
  func downloadsWhileLoadedAhead(_ browser: BrowserID) -> Bool {
    if let spare = spareBrowser, spare.handle.id == browser {
      spareBrowser?.preloadTainted = true
      return true
    }
    // The engine names the browser by its live id, which can differ from the one its page was registered under.
    let id = tabIDByBrowser[browser] ?? browsers.first { $0.value.id == browser }?.key
    guard let id, loadedAhead.contains(id), !visibleTabIDs.contains(id) else { return false }
    askedWhileAhead.insert(id)
    return true
  }

  /// A page loaded ahead goes back to how it was: freed in place when it was, else closed. False when the engine refused
  /// (it's loading, or about to commit): it stays loaded ahead and its end of load tries again. Crashed, or now on an
  /// engine that can't free it in place (WebKit routing took it), it's left to what any hidden page gets (crash recovery,
  /// suspension), no longer loaded ahead.
  @discardableResult
  private func dropLoadedAhead(_ tab: BrowserTab) -> Bool {
    // Only a page freed in place before had a place to keep: any history it has now is its own load ahead's (a redirect,
    // a route), and a page the engine can't free in place (a WebKit page) would never go.
    let keepsPlace = freedBeforeAhead.contains(tab.id)
    if keepsPlace, !free(tab, orClose: false), !tab.liveState.isCrashed, !crashedWhileHidden.contains(tab.id),
       browsers[tab.id]?.capabilities.canDiscard == true { return false }
    if !keepsPlace { unload(tab) }
    loadedAhead.remove(tab.id)
    loadEndedAhead[tab.id] = nil
    freedBeforeAhead.remove(tab.id)
    askedWhileAhead.remove(tab.id)
    return true
  }

  /// The pages on screen changed, or one finished loading: once they've stayed so for `delay`, the page after them loads
  /// (`loadPageAfterClosing`), in the run loop's default mode (never inside a scroll's, a drag's or a live resize's).
  private func schedulePageAfterClosing(after delay: Duration? = nil) {
    pageAfterClosingTask?.cancel()
    let delay = delay ?? pageAfterClosingDelay
    pageAfterClosingTask = Task { @MainActor [weak self] in
      if delay > .zero { try? await Task.sleep(for: delay) }
      guard !Task.isCancelled, let self else { return }
      self.pageAfterClosingTask = nil
      guard delay > .zero else { return self.loadPageAfterClosing() }
      RunLoop.main.perform(inModes: [.default]) { [weak self] in
        MainActor.assumeIsolated { self?.loadPageAfterClosing() }
      }
    }
  }

  /// The pages next after the window's Main and Side pages, and those of them to load now: the page on screen has
  /// loaded, and its next page has no browser or was freed.
  private func nextUp() -> (ids: Set<UUID>, wanted: [BrowserTab]) {
    var ids: Set<UUID> = []
    var wanted: [BrowserTab] = []
    guard let workspace = library.currentWorkspace else { return (ids, wanted) }
    for shown in [workspace.primaryTab, workspace.secondaryTab].compactMap({ $0 }) where visibleTabIDs.contains(shown.id) {
      guard let after = actions.pageAfterClosing(shown), !visibleTabIDs.contains(after.id), !after.isFavorite,
            !unloadedByHand.contains(after.id) else { continue }
      ids.insert(after.id)
      // The page on screen loads first; its own end of load asks again.
      guard !shown.liveState.loadState.isLoading else { continue }
      if browsers[after.id] == nil || after.liveState.isDiscarded { wanted.append(after) }
    }
    return (ids, wanted)
  }

  /// Loads, hidden, the page marking the window's Main or Side page as done would show next, when it isn't loaded (never
  /// opened since launch, or freed): one page per pane, only once the page on screen has loaded. Not before the person's
  /// first input since launch, nor within `pageAfterClosingInputQuiet` of their last (it asks again then), nor while
  /// memory is short or pressure freed pages lately. It isn't stamped as used (Recent Pages, ⌥[, the most recent pages
  /// kept loaded), and a page loaded ahead that isn't next any more is freed again (in place, keeping its history, when
  /// it had some). Called after `pageAfterClosingDelay` by the runtime itself.
  public func loadPageAfterClosing() {
    guard !quitting else { return }
    let (next, wanted) = nextUp()
    nextUpTabIDs = next
    var dropRefused = false
    for id in loadedAhead.subtracting(next).subtracting(visibleTabIDs) {
      guard let tab = findTab(id) else { loadedAhead.remove(id); continue }
      if !dropLoadedAhead(tab) { dropRefused = true }
    }
    // One page loaded ahead per pane: a page that couldn't go yet (loading) goes first, and the whole pass waits for its
    // end of load, which asks again.
    guard loadsPageAfterClosing, !wanted.isEmpty, !dropRefused, !memoryIsShort() else { return }
    if let footprint = lastFootprint, footprint.bytes >= PressureRelief.targetBytes(budget: footprint.budget) { return }
    if let freed = lastPressureFreeAt, Date().timeIntervalSince(freed) < pageAfterClosingPressurePause { return }
    guard let quiet = sinceLastInput() else { return }
    guard quiet >= pageAfterClosingInputQuiet else {
      return schedulePageAfterClosing(after: .milliseconds(Int((pageAfterClosingInputQuiet - quiet) * 1000) + 50))
    }
    for tab in wanted {
      let freed = tab.liveState.isDiscarded
      loadedAhead.insert(tab.id)
      guard ensureBrowser(for: tab, startsHidden: true, stampsAccess: false) != nil else { loadedAhead.remove(tab.id); continue }
      if freed { freedBeforeAhead.insert(tab.id) }
      // Hidden from now: memory pressure ranks it as any hidden page. Not "just opened" for suspension (`lastUsed`): it
      // would take a recent page's place among the 10 kept loaded.
      hiddenSince[tab.id] = hiddenSince[tab.id] ?? Date()
      openedAt[tab.id] = nil
      pagesLoadedAhead += 1
      log.info("page after the one on screen: loading it ahead (\(freed ? "freed in place" : "not loaded", privacy: .public))")
    }
  }

  // MARK: Pages of closed windows

  /// How long a workspace a closed window showed keeps its pages loaded, in case it comes back to a window.
  public var closedWindowGracePeriod: Duration = .seconds(10)
  /// Between two pages freed: one page's browser closes per run-loop turn, never a burst in one frame.
  var closedWindowReleaseSpacing: Duration = .milliseconds(16)
  /// The time closed windows' passes read (since launch) and sleep on: macOS's clock, or a test's virtual one.
  var closedWindowNow: @MainActor () -> Duration = { ContinuousClock.now - TabRuntime.closedWindowClockOrigin }
  var closedWindowSleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  nonisolated private static let closedWindowClockOrigin = ContinuousClock.now
  /// Workspaces a closed window showed that no window has shown since, with when they're next looked at: the end of
  /// their grace period, then every grace period while a page is kept for what it's doing (capturing, in a mini-window,
  /// typed into…), so it's freed soon after that ends.
  private var closedWorkspaces: [UUID: ClosedWorkspace] = [:]
  private struct ClosedWorkspace {
    /// On `closedWindowNow`'s clock.
    var due: Duration
    /// Which closing this is: a workspace shown and closed again gets a new one, and a pass that started on the old one
    /// leaves it alone.
    var generation: Int
  }
  private var closedWorkspaceGeneration = 0
  private var closedWorkspaceTimer: Task<Void, Never>?
  private var releasingClosedWorkspaces = false
  private var observingShownWorkspaces = false

  /// What the last pass over closed windows' workspaces did (counts only; diagnostics and tests).
  public struct ClosedWindowRelease: Equatable, Sendable {
    public var freed = 0
    public var kept: [SuspensionPolicy.KeepReason: Int] = [:]
  }
  public private(set) var lastClosedWindowRelease = ClosedWindowRelease()
  /// Every page freed because its window closed, since launch.
  public private(set) var closedWindowFreedCount = 0

  /// A browser window closed and no other window shows `workspace`: after the grace period its pages are freed (their
  /// renderers go with them), unless a window shows it again first: in place when the engine can (`discard`: opened
  /// again, a page comes back with its history, scroll position and typed form fields), else by closing their browser
  /// (it reloads at its URL). Unlike automatic suspension this doesn't wait for the preference, the 10 most recent pages
  /// or 12 hours, and a page's back/forward history doesn't keep it. What the user still sees or would lose work in
  /// stays, not sound: it stops with its window (`SuspensionPolicy.closedWindowKeepReason`). Its title,
  /// icon, URL and place in the sidebar stay.
  public func releasePagesOfClosedWindow(showing workspace: Workspace) {
    guard !isShown(workspace) else { return }
    closedWorkspaceGeneration += 1
    closedWorkspaces[workspace.id] = ClosedWorkspace(due: closedWindowNow() + closedWindowGracePeriod, generation: closedWorkspaceGeneration)
    observeShownWorkspaces()
    scheduleClosedWorkspaceTimer()
  }

  /// The workspaces still waiting to be freed (tests, diagnostics).
  public var closedWorkspaceIDs: Set<UUID> { Set(closedWorkspaces.keys) }

  /// Shown in a window: the library's current workspace (the active window's, or the last one's while only mini-windows
  /// are open) or another window's.
  private func isShown(_ workspace: Workspace) -> Bool {
    library.currentWorkspace === workspace || library.isShownInOtherWindow(workspace)
  }

  /// A window shows one of them again: it's no longer a closed window's (leaving it later is an ordinary switch).
  private func observeShownWorkspaces() {
    guard !observingShownWorkspaces, !closedWorkspaces.isEmpty else { return }
    observingShownWorkspaces = true
    withObservationTracking {
      _ = library.currentWorkspace
      _ = library.otherWindowsWorkspaces
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.observingShownWorkspaces = false
        self.forgetShownWorkspaces()
        self.observeShownWorkspaces()
      }
    }
  }

  private func forgetShownWorkspaces() {
    for id in closedWorkspaces.keys {
      guard let workspace = library.workspaces.first(where: { $0.id == id }) else { closedWorkspaces[id] = nil; continue }
      if isShown(workspace) { closedWorkspaces[id] = nil }
    }
    if closedWorkspaces.isEmpty {
      closedWorkspaceTimer?.cancel()
      closedWorkspaceTimer = nil
    }
  }

  /// Wakes when the next workspace is due, at once for one that became due while a pass was running.
  private func scheduleClosedWorkspaceTimer() {
    closedWorkspaceTimer?.cancel()
    closedWorkspaceTimer = nil
    guard let deadline = closedWorkspaces.values.map(\.due).min() else { return }
    let sleep = closedWindowSleep, wait = max(.zero, deadline - closedWindowNow())
    closedWorkspaceTimer = Task { @MainActor [weak self] in
      do { try await sleep(wait) } catch { return }
      guard !Task.isCancelled else { return }
      // Its own task: a window showing one of them meanwhile cancels the timer, not a pass that's freeing pages.
      Task { @MainActor [weak self] in await self?.releaseClosedWorkspacePages() }
    }
  }

  /// Frees the pages of closed windows' workspaces that are due. Each page is checked again right before its browser
  /// closes.
  private func releaseClosedWorkspacePages() async {
    guard !releasingClosedWorkspaces else { return }
    forgetShownWorkspaces()
    let now = closedWindowNow()
    let due = closedWorkspaces.filter { $0.value.due <= now }.map { ($0.key, $0.value.generation) }
    guard !due.isEmpty else { scheduleClosedWorkspaceTimer(); return }
    releasingClosedWorkspaces = true
    defer {
      releasingClosedWorkspaces = false
      scheduleClosedWorkspaceTimer()
    }
    var pass = ClosedWindowRelease()
    for (id, generation) in due {
      guard let workspace = library.workspaces.first(where: { $0.id == id }) else { closedWorkspaces[id] = nil; continue }
      var kept = false
      for tab in workspace.tabs where browsers[tab.id] != nil && !tab.liveState.isDiscarded {
        // Anything may have changed while the previous page closed: the workspace back in a window (and maybe closed
        // again: a new grace period), the page shown, deleted (waiting for Undo).
        guard closedWorkspaces[id]?.generation == generation, !isShown(workspace), browsers[tab.id] != nil, tab.workspace === workspace,
              !tab.liveState.pendingDeletion, !tab.liveState.isDiscarded else { continue }
        if let reason = SuspensionPolicy.closedWindowKeepReason(candidate(for: tab)) {
          pass.kept[reason, default: 0] += 1
          // A page kept loaded by the person stays until it's unmarked: nothing to look at again a grace period later.
          if reason != .keepLoaded { kept = true }
          continue
        }
        free(tab, orClose: true)
        pass.freed += 1
        closedWindowFreedCount += 1
        try? await closedWindowSleep(closedWindowReleaseSpacing)
      }
      // Done once nothing is kept; a page kept for now is looked at again a grace period later.
      if closedWorkspaces[id]?.generation == generation {
        closedWorkspaces[id] = kept ? ClosedWorkspace(due: closedWindowNow() + closedWindowGracePeriod, generation: generation) : nil
      }
    }
    lastClosedWindowRelease = pass
    if pass.freed > 0 || !pass.kept.isEmpty {
      let keptCount = pass.kept.values.reduce(0, +)
      log.info("closed window: \(pass.freed, privacy: .public) page(s) freed, \(keptCount, privacy: .public) kept")
    }
  }

  // MARK: Memory pressure (proposal B)

  /// A page hidden for less than this stays, unless the pressure is critical.
  public var pressureMinimumHidden: TimeInterval = PressureRelief.minimumHidden
  /// The app's watch (macOS memory pressure, the 30 s budget check) runs passes only while this is on (a test running
  /// its own passes turns it off).
  public var automaticPressureRelief = true
  private var relievingPressure = false
  /// A pressure pass is running (tests).
  var isRelievingPressure: Bool { relievingPressure }
  /// macOS's warning or critical that came while a pass was running (macOS says it once): the strongest runs next.
  private var pendingPressureLevel: PressureRelief.Level?
  /// The census that pass takes when it starts (tests give their own).
  var pressureCensus: @Sendable () -> ProcessCensus = { ProcessCensus.current() }
  /// What a pressure pass sleeps on between two pages freed: macOS's clock, or a test's (`VirtualTime`).
  var pressureReleaseSleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  /// Pressure passes that ran to the end (tests wait on it).
  private(set) var pressurePassesFinished = 0
  /// The last pass that freed pages, or found it needed to (counts and sizes only).
  public private(set) var lastPressureRelief: PressureRelief.Result?

  /// The renderer processes each loaded page (favorites included) lives in. All pages are asked at once (each answers
  /// within half a second).
  /// Pages with a running browser (the flight recorder's "loaded").
  public var loadedPageCount: Int { browsers.count }

  /// What the flight recorder says of each renderer (`HealthSample.RendererLabel`): the site of the pages it draws (a
  /// page's host, `example.com`, or `example.com +2` for a renderer several sites share; private pages and pages that
  /// aren't web addresses left out) and whether one of them is really on screen now: shown in a window that isn't
  /// minimized, covered or on another desktop, with Dew not hidden (`isOnScreen`), not merely shown in its window.
  ///
  /// Which renderers a page uses is asked of the engine only with `refresh` (asking costs each page a round trip to its
  /// renderers) and remembered between; the engine counts a frame too busy to answer in time with its last answer.
  public func rendererLabels(refresh: Bool) async -> [Int32: HealthSample.RendererLabel] {
    if refresh { rememberedRenderers = await rendererProcessIDsByPage() }
    var sites: [Int32: Set<String>] = [:]
    var shown: [Int32: Bool] = [:]
    for (id, pids) in rememberedRenderers {
      // Closed or freed since it answered: its renderers aren't this page's any more.
      guard let tab = findTab(id), !tab.liveState.isDiscarded, browsers[id] != nil else { continue }
      let site = isPrivate(tab) ? nil : FlightJournal.site(of: tab.url)
      let onScreen = visibleTabIDs.contains(id) && isOnScreen(tab)
      for pid in pids {
        if let site { sites[pid, default: []].insert(site) }
        shown[pid] = (shown[pid] ?? false) || onScreen
      }
    }
    return shown.reduce(into: [:]) { labels, item in
      let sorted = (sites[item.key] ?? []).sorted()
      let site = sorted.isEmpty ? nil : sorted.count == 1 ? sorted[0] : "\(sorted[0]) +\(sorted.count - 1)"
      labels[item.key] = HealthSample.RendererLabel(site: site, shown: item.value)
    }
  }

  /// Each page's renderers as it last answered (`rendererLabels`).
  private var rememberedRenderers: [UUID: Set<Int32>] = [:]

  /// The journal's site for a page: none for a private one.
  func journalSite(_ tab: BrowserTab) -> String? { isPrivate(tab) ? nil : FlightJournal.site(of: tab.url) }

  public func rendererProcessIDsByPage() async -> [UUID: Set<Int32>] {
    let asked = browsers.filter { findTab($0.key)?.liveState.isDiscarded != true }
      .map { id, handle in (id, Task { @MainActor in await handle.rendererProcessIDs() }) }
    var out: [UUID: Set<Int32>] = [:]
    for (id, answer) in asked { out[id] = Set(await answer.value) }
    return out
  }

  /// The hidden pages a pass may free now, with what their own renderers hold (`census`).
  public func pressureCandidates(census: ProcessCensus, level: PressureRelief.Level) async -> [PressureRelief.Page] {
    let pids = await rendererProcessIDsByPage()
    var users: [Int32: Int] = [:]
    for set in pids.values { for pid in set { users[pid, default: 0] += 1 } }
    let renderers = census.renderers
    let now = Date()
    return browsers.keys.compactMap(findTab).compactMap { tab -> PressureRelief.Page? in
      guard !tab.isFavorite, !tab.liveState.pendingDeletion, !tab.liveState.isDiscarded,
            SuspensionPolicy.pressureKeepReason(candidate(for: tab), level: level) == nil else { return nil }
      if level != .critical, now.timeIntervalSince(hiddenSince[tab.id] ?? now) < pressureMinimumHidden { return nil }
      let own = (pids[tab.id] ?? []).filter { users[$0] == 1 && renderers[$0] != nil }
      return PressureRelief.Page(id: tab.id, reclaimableBytes: own.reduce(0) { $0 + (renderers[$1] ?? 0) }, ownRenderers: own.count,
                                 lastAccessed: lastUsed(tab))
    }
  }

  /// Frees hidden pages until the app is under `budget`'s target (`PressureRelief`), after idle engine memory
  /// (`reclaimIdleEngineMemory`) whose renderers count against it: the ones whose own renderers hold the most first, one
  /// per run-loop turn, each checked again right before it's freed (in place when the engine can, `discard`, else its
  /// browser closes). Favorites stay.
  @discardableResult
  public func relieveMemoryPressure(_ level: PressureRelief.Level, census: ProcessCensus,
                                    budget: UInt64 = PressureRelief.budgetBytes) async -> PressureRelief.Result {
    var result = PressureRelief.Result(level: level)
    lastFootprint = (census.footprintBytes, budget)
    var excess = PressureRelief.excess(at: level, footprint: census.footprintBytes, budget: budget)
    guard excess != 0 else { return result }
    guard !relievingPressure else {
      if level != .budget, (pendingPressureLevel.map { Self.strength($0) < Self.strength(level) } ?? true) { pendingPressureLevel = level }
      return result
    }
    relievingPressure = true
    defer {
      relievingPressure = false
      pressurePassesFinished += 1
      if let next = pendingPressureLevel {
        pendingPressureLevel = nil
        let takeCensus = pressureCensus
        Task { @MainActor [weak self] in
          let census = await Task.detached(priority: .utility) { takeCensus() }.value
          await self?.relieveMemoryPressure(next, census: census, budget: budget)
        }
      }
    }
    // Idle engine memory first: what it gives back counts against what's to free, so pages the person looked at reload
    // only when that wasn't enough.
    let idle = await reclaimIdleEngineMemory(census: census, level: level)
    result.idleReclaimed = idle.count
    result.idleBytes = idle.bytes
    if idle.count > 0 { lastPressureFreeAt = Date() }
    excess = excess.map { $0 > idle.bytes ? $0 - idle.bytes : 0 }
    guard excess != 0 else {
      lastPressureRelief = result
      log.info("memory pressure (\(level.rawValue, privacy: .public)): \(idle.count, privacy: .public) idle browser(s) freed, ~\(idle.bytes >> 20, privacy: .public) MB; no page needed")
      return result
    }
    var pages = await pressureCandidates(census: census, level: level)
    // The app's own budget: only pages whose own renderers give memory back (the browser, GPU and shared processes alone
    // can be over it; freeing the rest every 30 s would change nothing). macOS's warning and critical free them too.
    if level == .budget { pages.removeAll { $0.reclaimableBytes == 0 } }
    result.candidates = pages.count
    let byID = Dictionary(uniqueKeysWithValues: pages.map { ($0.id, $0) })
    for id in PressureRelief.pagesToFree(pages, excessBytes: excess) {
      // Checked again after the previous page's turn: shown, a favorite, deleted, kept for a reason, or shown moments ago.
      guard let tab = findTab(id), browsers[id] != nil, !tab.isFavorite, !tab.liveState.pendingDeletion, !tab.liveState.isDiscarded,
            SuspensionPolicy.pressureKeepReason(candidate(for: tab), level: level) == nil,
            level == .critical || Date().timeIntervalSince(hiddenSince[id] ?? Date()) >= pressureMinimumHidden else { continue }
      free(tab, orClose: true)
      result.freed.append(id)
      result.estimatedBytes += byID[id]?.reclaimableBytes ?? 0
      result.renderers += byID[id]?.ownRenderers ?? 0
      try? await pressureReleaseSleep(closedWindowReleaseSpacing)
    }
    lastPressureRelief = result
    if !result.freed.isEmpty { lastPressureFreeAt = Date() }
    if !result.freed.isEmpty {
      FlightJournal.shared.note(.memoryRelief, count: result.freed.count, bytes: result.estimatedBytes, note: level.rawValue)
    }
    log.info("memory pressure (\(level.rawValue, privacy: .public)): \(idle.count, privacy: .public) idle browser(s) freed first (~\(idle.bytes >> 20, privacy: .public) MB), then \(result.freed.count, privacy: .public) of \(result.candidates, privacy: .public) hidden page(s), ~\(result.estimatedBytes >> 20, privacy: .public) MB in \(result.renderers, privacy: .public) renderer(s)")
    return result
  }

  /// A pressure pass's first step: browsers holding idle engine memory that no page the person looked at needs, closed
  /// before any hidden page is freed. The Lazy Search spare (empty, or preloading a guess: made again when Lazy Search
  /// next asks) and pages loaded ahead and not shown since (`loadPageAfterClosing`: freed as when they stop being next,
  /// loaded again when shown). How many went, and what the census says their renderers held: a renderer counts once the
  /// last browser using it has gone (two idle browsers sharing one count it when the second closes; one a kept page
  /// still uses never counts).
  func reclaimIdleEngineMemory(census: ProcessCensus, level: PressureRelief.Level) async -> (count: Int, bytes: UInt64) {
    let spareHandle = spareBrowser?.handle
    let ahead = loadedAhead.subtracting(visibleTabIDs)
    guard spareHandle != nil || !ahead.isEmpty else { return (0, 0) }
    var pids = await rendererProcessIDsByPage()
    let sparePIDs = Set(await spareHandle?.rendererProcessIDs() ?? [])
    var users: [Int32: Int] = [:]
    for set in pids.values { for pid in set { users[pid, default: 0] += 1 } }
    for pid in sparePIDs { users[pid, default: 0] += 1 }
    let renderers = census.renderers
    var count = 0
    var bytes: UInt64 = 0
    // A browser closed: its renderers lose a user, and one left with none is given back.
    func closed(_ set: Set<Int32>) {
      count += 1
      for pid in set {
        let left = (users[pid] ?? 1) - 1
        users[pid] = left
        if left == 0 { bytes += renderers[pid] ?? 0 }
      }
    }
    // Checked again after the awaits: a spare adopted stays, and a page shown, no longer ahead, or now kept as any hidden
    // page is (a favorite, being deleted, a keep reason: `SuspensionPolicy.pressureKeepReason`) stays.
    if let spareHandle, spareBrowser?.handle === spareHandle {
      discardSpareBrowser()
      closed(sparePIDs)
    }
    for id in ahead.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard loadedAhead.contains(id), !visibleTabIDs.contains(id), let tab = findTab(id), browsers[id] != nil,
            !tab.isFavorite, !tab.liveState.pendingDeletion,
            SuspensionPolicy.pressureKeepReason(candidate(for: tab), level: level) == nil else { continue }
      let set = pids.removeValue(forKey: id) ?? []
      guard dropLoadedAhead(tab) else { continue }
      closed(set)
    }
    return (count, bytes)
  }

  private static func strength(_ level: PressureRelief.Level) -> Int {
    switch level {
    case .budget: return 0
    case .warning: return 1
    case .critical: return 2
    }
  }

  // MARK: Site preferences (zoom)

  private func trackDownload(_ item: any DownloadItem) {
    switch item.state {
    case .inProgress, .paused: activeDownloads[item.id] = item
    case .completed, .cancelled, .failed: activeDownloads[item.id] = nil
    }
  }

  /// Site zoom (Settings for <domain> › Zoom, else the default row): Chromium level = log(factor) / log(1.2). A private
  /// page reads the settings changed on private pages first (`BrowserLibrary.privatePagePreferences`).
  ///
  /// `arriving`: the page has just gone to another site. Without a zoom of the site's own and with the default row at
  /// 100 %, the site keeps the zoom Chromium remembers for it (⌘+ / ⌘−, per site on this Mac). The page's zoom level is
  /// still the last site's then (it's read again only once the page has loaded), so a zoom that's asked for is set
  /// whatever it says: compared with it, the last site's ⌘+ set the next site to 100 %.
  ///
  /// A level set here is recorded for the host (`siteZoomsFromSettings`, regular pages only: a private page's levels
  /// end with it), so a site whose setting went back to 100 % while none of its pages was open is put back to 100 % on
  /// its next visit, instead of opening at the level Chromium remembers Dew set. A person's own zoom is left alone.
  func applySiteZoom(to browser: any BrowserHandle, url: URL?, isPrivate: Bool, arriving: Bool = false) {
    let own = library.pagePreference(for: url, isPrivate: isPrivate)?.zoomFactor
    let factor = own ?? library.defaultPagePreference.zoomFactor ?? 1
    let level = factor > 0 ? Foundation.log(factor) / Foundation.log(1.2) : 0
    // Private pages aren't kept (`SiteZoomsFromSettings`): their levels end with them.
    let host = isPrivate ? nil : url?.host()
    if arriving {
      // A level Dew set before is taken back once the page reports it (`takeBackSettingsZoom`): here the page's level
      // is still the last site's, and a page not yet created takes its site's level when it first loads.
      if own == nil, abs(level) <= 0.0001 { return }
      browser.setZoomLevel(level)
      siteZoomsFromSettings.record(level, host: host, profile: browser.profile)
    } else if abs(browser.state.zoomLevel - level) > 0.0001 {
      browser.setZoomLevel(level)
      siteZoomsFromSettings.record(level, host: host, profile: browser.profile)
    }
  }

  /// The page reports its zoom (Chromium gives it its site's level as it loads): a level Dew set there from settings
  /// whose setting has gone back to 100 % is put back to 100 %. Only that exact level: anything else on the page (a
  /// person's zoom, the last site's level before the new one is read) is left alone.
  private func takeBackSettingsZoom(_ tab: BrowserTab, state: BrowserState) {
    guard !isPrivate(tab), let browser = browsers[tab.id], let host = state.url?.host() ?? tab.url?.host(),
          let recorded = siteZoomsFromSettings.level(for: host, profile: browser.profile),
          abs(state.zoomLevel - recorded) <= 0.0001,
          library.pagePreference(for: tab.url, isPrivate: false)?.zoomFactor == nil,
          abs((library.defaultPagePreference.zoomFactor ?? 1) - 1) <= 0.0001 else { return }
    _ = siteZoomsFromSettings.takeBack(host: host, profile: browser.profile)
    browser.setZoomLevel(0)
  }

  /// The levels Dew set from Website settings, by profile and host (`SiteZoomsFromSettings`); a person's zoom drops its
  /// host in that profile.
  public private(set) lazy var siteZoomsFromSettings = SiteZoomsFromSettings(defaults: preferences.store)

  /// A site preference changed (nil host = the default row): re-apply zoom and "User agent" to the open pages it
  /// covers; a page whose user agent changes is reloaded with it. The content settings an edit on a private
  /// page wrote (`privateContentSettings`) go to every open private page's profile (`applyPrivateContentSettings`).
  public func sitePreferenceDidChange(host: String?, privateContentSettings: [ContentSettingWrite] = []) {
    let target = PagePreference.normalizedHost(host)
    applyPrivateContentSettings(host: target, writes: privateContentSettings)
    syncWorkerUserAgents()
    onUserAgentChoicesChanged?()
    for (id, browser) in browsers {
      guard let tab = findTab(id) else { continue }
      guard target == nil || PagePreference.normalizedHost(tab.url?.host()) == target else { continue }
      applySiteZoom(to: browser, url: tab.url, isPrivate: isPrivate(tab))
      applyUserAgent(to: browser, url: tab.url, isPrivate: isPrivate(tab))
    }
    // Pop-ups and Peeks aren't pages of their own: they follow their site's too.
    for popup in popupHandles.values where popup.pageEngine != .webkit {
      guard target == nil || PagePreference.normalizedHost(popup.state.url?.host()) == target else { continue }
      applyUserAgent(to: popup, url: popup.state.url, isPrivate: isPrivateBrowser(popup))
    }
  }

  /// `url`'s user agent for an open page or pop-up, applied and reloaded with when it isn't the one it has.
  private func applyUserAgent(to browser: any BrowserHandle, url: URL?, isPrivate: Bool) {
    let wanted = userAgent(for: url, isPrivate: isPrivate)
    guard wanted != userAgentState(of: browser).value else { return }
    setAppliedUserAgent(wanted, of: browser)
    applyUserAgentOverride(wanted, to: browser) { [weak browser] in browser?.reload(ignoringCache: false) }
  }

  /// The DevTools override (`setUserAgentOverride`), then `then` once it applies; with an engine that decides pages'
  /// user agents itself (patch 0076, `decidesSiteUserAgents`) none is set: the next navigation takes the site's in the
  /// engine, so `then` runs at once.
  private func applyUserAgentOverride(_ wanted: UserAgentOverride?, to browser: any BrowserHandle,
                                      then: @escaping @MainActor () -> Void) {
    guard !engine.decidesSiteUserAgents else { return then() }
    browser.setUserAgentOverride(wanted, completion: then)
  }

  // MARK: Third-party cookies per site (patch 0054)

  /// Third-party cookies on `site`'s site changed: its open pages reload, so their frames see it.
  public func reloadPages(onSiteOf site: URL) {
    guard let host = SiteMatching.host(of: site) else { return }
    let target = SiteMatching.registrableSite(of: host)
    for (id, _) in browsers {
      guard let tab = findTab(id), let tabHost = SiteMatching.host(of: tab.url),
            SiteMatching.registrableSite(of: tabHost) == target else { continue }
      reload(tab)
    }
  }

  /// A frame of `browser`'s page was refused its cookies: offer to allow them on the page's site when the refusal looks
  /// like a broken sign-in (`ThirdPartyCookieNudge`): a toast with the one action, which allows them and reloads.
  /// Refusals that reached a page, and the last one's reason (diagnostics, E2E).
  public private(set) var storageAccessRefusalsSeen = 0
  public private(set) var lastStorageAccessRefusal: StorageAccessRefusal?

  fileprivate func storageAccessRefused(_ browser: any BrowserHandle, topLevelSite: String, reason: StorageAccessRefusal) {
    storageAccessRefusalsSeen += 1
    lastStorageAccessRefusal = reason
    guard let tab = tab(for: browser), let url = browsers[tab.id]?.state.url ?? tab.url, let host = SiteMatching.host(of: url),
          engine.supportsThirdPartyCookiesPerSite, !engine.areThirdPartyCookiesAllowed(onSite: url, profile: browser.profile),
          let trigger = cookieNudge.refused(page: tab.id, site: topLevelSite, reason: reason, at: Date()) else { return }
    if !isPrivate(tab) { saveCookieNudges(cookieNudge.shownAt) }
    let copy = ThirdPartyCookieNudge.copy(trigger, host: SiteMatching.registrableSite(of: host))
    let profile = browser.profile
    actions.fx.present(toast: ActionToast(title: copy.title, subtitle: copy.text, icon: "eye.slash", sticky: true, actionTitle: copy.action) { [weak self] in
      guard let self else { return }
      self.engine.setThirdPartyCookies(true, onSite: url, profile: profile)
      self.reloadPages(onSiteOf: url)
    })
  }

  private static let cookieNudgeKey = "thirdPartyCookieNudgeShown"

  private func savedCookieNudges() -> [String: Date] {
    let saved = preferences.store.dictionary(forKey: Self.cookieNudgeKey) as? [String: Double] ?? [:]
    return saved.mapValues { Date(timeIntervalSince1970: $0) }.filter { Date().timeIntervalSince($0.value) < ThirdPartyCookieNudge.quietPeriod }
  }

  private func saveCookieNudges(_ shown: [String: Date]) {
    let recent = shown.filter { Date().timeIntervalSince($0.value) < ThirdPartyCookieNudge.quietPeriod }
    preferences.store.set(recent.mapValues(\.timeIntervalSince1970), forKey: Self.cookieNudgeKey)
  }

  // MARK: Camera / microphone from a site's row

  /// An extension uninstalled: its row (camera and microphone, keyed by its id) goes, here and, synced, on other Macs,
  /// and what it wrote in every profile with it.
  public func forgetExtensionRow(_ extensionID: String) {
    let host = extensionID.lowercased()
    guard SitePreferenceRules.isExtensionHost(host) else { return }
    let rows = library.pagePreferencesArray.filter { PagePreference.normalizedHost($0.host) == host }
    guard !rows.isEmpty else { return }
    for row in rows { library.removePagePreference(row) }
    savedSiteSettings.refresh()
  }

  /// A card's lasting camera / microphone answer ("Always allow", "Never allow") for `site` (a page's origin, or an
  /// extension's): its site's row, so every workspace's profile has it and it syncs. Not a private page's (the caller's),
  /// not Allow once or Don't allow (nothing kept).
  public func keepMediaAnswer(allowed: Bool, kinds: Set<MediaCaptureKind>, site: URL?) {
    guard let host = SitePreferenceRules.mediaRowHost(of: site) else { return }
    let store = LibrarySitePreferenceStore(library: library)
    var changed = false
    for kind in kinds {
      let permission: SitePermissionKind
      switch kind {
      case .camera: permission = .camera
      case .microphone: permission = .microphone
      default: continue
      }
      savedSiteSettings.mediaChosen(host: host, kinds: [permission])
      changed = SitePreferenceRules.keepMediaAnswer(allowed ? .always : .deny, kind: permission, host: host, store: store) || changed
    }
    guard changed else { return }
    savedSiteSettings.refresh()
    sitePreferenceDidChange(host: host)
  }

  /// Camera / microphone the site's own Website settings row decides ("Allow", "Never", "Ask me first") where Chrome
  /// doesn't have it yet: a row's settings go to the site's https origins and the origins already seen, and Chrome keys
  /// them by exact origin (http, another port); a row's choice also beats the default's or the regular profile's block.
  /// Each asked kind the row decides is written for this origin; with a Never, or Always for all, the request is answered
  /// here (true), else the engine reads the settings again and asks what is left (false). Only for a known site (an
  /// about:blank page's request may come from a frame of another one), and never from the default row (camera /
  /// microphone can't be allowed for every site).
  func answerFromSiteRow(_ request: any MediaCaptureRequest, browser: any BrowserHandle) -> Bool {
    if asksWhileLoadedAhead(browser) {
      request.respond(allowed: [], remember: false)
      return true
    }
    let kinds = request.kinds
    guard let origin = request.site, !kinds.isEmpty, kinds.isSubset(of: [.camera, .microphone]),
          let row = library.pagePreference(for: origin, isPrivate: browser.profile.isIncognito) else { return false }
    let savedRowOnPrivatePage = browser.profile.isIncognito && !library.privatePagePreferences.contains { $0 === row }
    func rowValue(_ kind: MediaCaptureKind) -> PagePreference.Permission? {
      SitePreferenceRules.mediaAnswer(kind == .camera ? .camera : .microphone, of: row, savedRowOnPrivatePage: savedRowOnPrivatePage)
    }
    for kind in kinds {
      // This origin only, and only a change: not an edit (another origin's answer, or one pending here, stays).
      guard let value = rowValue(kind) else { continue }
      engine.reconcileContentSetting(kind == .camera ? .camera : .microphone, origin: origin, value: value.contentSettingValue,
                                     profile: browser.profile)
    }
    if kinds.contains(where: { rowValue($0) == .deny }) {
      request.respond(allowed: [], remember: false)
    } else if kinds.allSatisfy({ rowValue($0) == .always }), request.macOSTurnedOff.isEmpty {
      // (macOS keeping one from the app: the engine asks in the app's prompt instead, now that the row is written.)
      // Kept, as the row says (not "this time only").
      request.respond(allowed: kinds, remember: true)
    } else {
      return false
    }
    return true
  }

  // MARK: Site settings of private pages

  /// Site settings changed on a private page apply to every private page (`BrowserLibrary.privatePagePreferences`, one row
  /// per site), but each private page has an off-the-record profile of its own, so the content settings an edit wrote
  /// (camera, location…) go to every open private page's profile, here, and every row to each new one (`ensureBrowser`).
  /// Only those: rewriting another one would undo what a private page's prompt was answered, and stop its call. (The
  /// engine takes camera / microphone on to the origins of the site a prompt was answered for in each profile.)
  private func applyPrivateContentSettings(host: String?, writes: [ContentSettingWrite]) {
    guard let host, !host.isEmpty, !writes.isEmpty else { return }
    for (id, browser) in browsers where browser.profile.isIncognito {
      for origin in SitePreferenceRules.origins(host: host, pageURL: browser.state.url ?? findTab(id)?.url) {
        for write in writes { write.apply(to: engine, origin: origin, profile: browser.profile) }
      }
    }
  }

  /// A private site row's content settings in a private page's profile, for its page at `pageURL` too
  /// (`SitePreferenceRules.origins`).
  private func applyContentSettings(of row: PagePreference, pageURL: URL?, to profile: ProfileKind) {
    guard let host = PagePreference.normalizedHost(row.host), !host.isEmpty else { return }
    applyContentSettings(SitePreferenceRules.contentSettings(for: row), host: host, pageURL: pageURL, to: profile)
  }

  private func applyContentSettings(_ settings: [(ContentSettingKind, ContentSettingValue)], host: String, pageURL: URL?,
                                    to profile: ProfileKind) {
    for origin in SitePreferenceRules.origins(host: host, pageURL: pageURL) {
      for (kind, value) in settings {
        engine.setContentSetting(kind, origin: origin, value: value, profile: profile)
      }
    }
  }

  // MARK: "User agent" (site user agent)

  /// Per browser, a tab's page, a pop-up's or a Peek's: the user agent override in force (nil = the engine's own) and
  /// its latest main-frame navigation decision (`userAgentPolicy`: a held one goes on only while it's current). Held
  /// weakly: a new browser (a page's own again after a switch or a crash) starts with the engine's own, as Chromium's does.
  private struct UserAgentState {
    weak var browser: AnyObject?
    var value: UserAgentOverride?
    var hold = 0
    /// The navigation a hold loads again (its address, and the request as the page or the person sent it): when that
    /// address arrives, it's that navigation, not a new one of Dew's.
    var replay: NavigationRequest?
    /// Redirect hops held in the current chain (back to 0 on a navigation that isn't a replay or a redirect): past
    /// `maxHeldRedirects` the chain keeps its override, so a pair of sites that send each other's user agents back
    /// (a desktop site set to Mobile and its own m. site) can't loop.
    var heldRedirects = 0
  }

  /// Site switches a redirect chain may hold before it keeps its override for the rest (`UserAgentState.heldRedirects`).
  static let maxHeldRedirects = 4
  private var userAgentStates: [ObjectIdentifier: UserAgentState] = [:]

  private func userAgentState(of browser: any BrowserHandle) -> UserAgentState {
    guard let state = userAgentStates[ObjectIdentifier(browser)], state.browser === browser else {
      return UserAgentState(browser: browser)
    }
    return state
  }

  private func setUserAgentState(_ state: UserAgentState, of browser: any BrowserHandle) {
    userAgentStates = userAgentStates.filter { $0.value.browser != nil }
    userAgentStates[ObjectIdentifier(browser)] = state
  }

  private func setAppliedUserAgent(_ value: UserAgentOverride?, of browser: any BrowserHandle) {
    var state = userAgentState(of: browser)
    state.value = value
    setUserAgentState(state, of: browser)
  }

  /// A browser's pages are private: a tab's by its own rule, a pop-up's or Peek's by the page that opened it, else its
  /// profile.
  private func isPrivateBrowser(_ browser: any BrowserHandle) -> Bool {
    if let tab = tab(for: browser) ?? popupSource(of: browser) { return isPrivate(tab) }
    return browser.profile.isIncognito
  }

  /// The site's "User agent" setting: its user agent and client hints (the default row's when the site has none; nil = Dew).
  /// Chrome carries the engine's own Chromium build; Edge its own build of the engine's major (`SiteUserAgentVersions`).
  public func userAgent(for url: URL?, isPrivate: Bool = false) -> UserAgentOverride? {
    let title = library.pagePreference(for: url, isPrivate: isPrivate)?.userAgent ?? library.defaultPagePreference.userAgent
    guard title != nil else { return nil }
    return SiteUserAgent.override(for: title, engineVersion: engineVersion)
  }

  private lazy var engineVersion = engine.versionDescription

  /// The worker tables last given to the engine (on disk, off the record); nil before the first.
  private var sentWorkerUserAgents: (WorkerUserAgentTable, WorkerUserAgentTable)?

  /// "User agent" for service and shared workers (pending Chromium patch 0076): the engine gets every site's user
  /// agent, the default row's for the rest, and again on a change. Private pages read their own rows first.
  func syncWorkerUserAgents() {
    guard engine.supportsWorkerUserAgents else { return }
    func table(_ rows: [PagePreference]) -> WorkerUserAgentTable {
      var hosts: [String: UserAgentOverride] = [:]
      for row in rows.reversed() {   // the first row of a host wins, as in `pagePreference(for:)`
        guard let host = PagePreference.normalizedHost(row.host), let title = row.userAgent,
              let agent = SiteUserAgent.override(for: title, engineVersion: engineVersion) else { continue }
        hosts[host] = agent
      }
      return WorkerUserAgentTable(everySite: SiteUserAgent.override(for: library.defaultPagePreference.userAgent,
                                                                     engineVersion: engineVersion), hosts: hosts)
    }
    let onDisk = table(library.pagePreferencesArray)
    let offTheRecord = table(library.privatePagePreferences + library.pagePreferencesArray)
    if sentWorkerUserAgents?.0 != onDisk { engine.setWorkerUserAgents(onDisk, offTheRecord: false) }
    if sentWorkerUserAgents?.1 != offTheRecord { engine.setWorkerUserAgents(offTheRecord, offTheRecord: true) }
    sentWorkerUserAgents = (onDisk, offTheRecord)
  }

  /// Each main-frame navigation uses its site's user agent, in a tab's page, a pop-up or a Peek, redirect hops included.
  /// Going to a site with another user agent than the browser has, its own or back to the default, the navigation
  /// waits for the override (canceled, then loaded again): Chromium works out a request's client hints before its
  /// User-Agent header, so one let through while the override changes would send the old site's hints. A redirect hop
  /// to such a site is loaded again the same way, from its own address. Reloads, form posts and what can't be sent
  /// again (a POST, its redirects, its page reached by Back) change the override without holding.
  ///
  /// A held history step (Back, Forward) takes the same step again once the override applies, to the entry with its
  /// address nearest the current one, so the history stays as it was. A hold goes on only while it's the browser's
  /// latest navigation (`UserAgentState.hold`): two in flight never undo each other.
  fileprivate func userAgentPolicy(_ browser: any BrowserHandle, _ request: NavigationRequest) -> (NavigationPolicy, NavigationRequest) {
    var state = userAgentState(of: browser)
    state.hold &+= 1
    let hold = state.hold
    // A hold's own load arriving (Dew's `load`, "typed"; or the history step it took): it's the held navigation.
    var seen = request
    if let replay = state.replay, !request.isRedirect, request.url == replay.url {
      seen = replay
      state.replay = nil
    } else if !request.isRedirect {
      state.replay = nil
      state.heldRedirects = 0
    }
    let wanted = userAgent(for: request.url, isPrivate: isPrivateBrowser(browser))
    // A chain past its held site switches keeps the override it has, as redirects did before they were held.
    if request.isRedirect, state.heldRedirects >= Self.maxHeldRedirects {
      setUserAgentState(state, of: browser)
      return (.allow, seen)
    }
    let changes = wanted != state.value
    state.value = wanted
    // With patch 0076 the engine gives a navigation its site's user agent as it starts (back and forward included): only
    // a redirect hop to another user agent is held, loaded again as a navigation of its own.
    guard changes, !(engine.decidesSiteUserAgents && !request.isRedirect) else {
      setUserAgentState(state, of: browser)
      return (.allow, seen)
    }
    guard EngineRouter.isReplayable(isMainFrame: true, method: request.method, hasBody: request.hasBody),
          !["form_submit", "reload"].contains(request.transition) else {
      setUserAgentState(state, of: browser)
      applyUserAgentOverride(wanted, to: browser) {}
      return (.allow, seen)
    }
    state.replay = seen
    if request.isRedirect { state.heldRedirects += 1 }
    setUserAgentState(state, of: browser)
    let url = request.url, backForward = request.isBackForward
    applyUserAgentOverride(wanted, to: browser) { [weak self, weak browser] in
      guard let self, let browser, self.userAgentState(of: browser).hold == hold else { return }
      guard backForward else { return browser.load(url) }
      Task { @MainActor [weak self, weak browser] in
        guard let self, let browser else { return }
        let entries = await browser.navigationHistory()
        guard self.userAgentState(of: browser).hold == hold else { return }
        if let step = entries.filter({ $0.offset != 0 && $0.url == url }).min(by: { abs($0.offset) < abs($1.offset) }) {
          browser.goToHistoryOffset(step.offset)
        } else {
          browser.load(url)
        }
      }
    }
    return (.cancel, seen)
  }

  // MARK: WebKit routing (`WebKitRouting`)

  /// WebKit routing: on with Settings › Advanced › Experimental "Play protected video with WebKit" and an engine that
  /// makes WebKit pages (`RoutingEngine`); off, only its `isOn` is asked.
  public private(set) lazy var webKitRouting = WebKitRouting(runtime: self, defaults: preferences.store)

  /// Pages kept on screen while the page that replaces them in the other engine loads (`switchEngine`): until its first
  /// document commits, at most `engineSwitchCoverLimit`.
  private var retiringBrowsers: [UUID: any BrowserHandle] = [:]
  /// What shows the page an engine switch left, over it: it takes no mouse, keys or accessibility for it or for the new
  /// page under it. And the tabs whose old page held the keyboard: the new page gets it when it shows.
  private var retiringCovers: [UUID: EngineSwitchCover] = [:]
  private var retiringFocus: Set<UUID> = []
  /// The window each of those asks is for: a person's ask in a window drops the others there (`defersFocus`).
  private var retiringFocusWindows: [UUID: ObjectIdentifier] = [:]
  /// A switch undone before its Chromium page showed, to a WebKit page: that page, off screen and stopped, stays live
  /// until the WebKit page's cookie port no longer reads Chromium through it (`WebKitRouting.willLoad`'s `sourceDone`).
  private var unshownBrowsers: [UUID: any BrowserHandle] = [:]
  static let engineSwitchCoverLimit: Duration = .seconds(3)
  /// Tests may fire a cover's backstop without waiting for the clock.
  var scheduleEngineSwitchCoverDeadline: @MainActor (@escaping @MainActor () -> Void) -> Void = { expire in
    Task { @MainActor in
      try? await Task.sleep(for: TabRuntime.engineSwitchCoverLimit)
      expire()
    }
  }
  /// Per tab, the one Back entry an engine switch leaves (one cross-engine Back entry): the page
  /// it left (its address and engine), or, for the same page loaded again in the other engine, the one before it. Back
  /// asks routing for its engine then (`WebKitRouting.backEngine`).
  private var crossEngineBack: [UUID: (url: URL, engine: PageEngine)] = [:]
  /// Per tab that switched engine, its switches and unloads since its first switch: a late history answer is only for
  /// the switch that asked. Never reset, only increased.
  private(set) var engineSwitchSerials: [UUID: Int] = [:]

  /// The view to show for `tab`: the page it's leaving while its replacement in the other engine loads, else its page's
  /// (a replacement holds the page it's leaving itself, `switchEngine`).
  public func shownView(for tab: BrowserTab) -> NSView? {
    guard let cover = retiringCovers[tab.id], cover.superview !== browsers[tab.id]?.view else { return browsers[tab.id]?.view }
    return cover
  }

  /// Loads `url` in `tab` again in the other engine: a new page in the tab's profile. The old page stays on screen
  /// (muted, stopped, no longer the tab's) until the new one's first document draws (`finishEngineSwitch`), so the switch
  /// shows no blank frame. Back returns to the page it left (`crossEngineBack`; `recordsBack` false: this switch is that
  /// Back).
  public func switchEngine(_ tab: BrowserTab, to pageEngine: PageEngine, url: URL, recordsBack: Bool = true) {
    guard let old = browsers[tab.id] else { return }
    guard old.pageEngine != pageEngine else { old.load(url); return }
    // A switch still showing the page before: that page's keyboard goes to this switch's new page, and that page stays
    // on screen, over this one; the earlier switch's page, never shown, goes (and the earlier backstop with it).
    let focusCarried = retiringFocus.remove(tab.id) != nil, focusWindow = retiringFocusWindows.removeValue(forKey: tab.id)
    let shown = retiringBrowsers.removeValue(forKey: tab.id).flatMap { page in retiringCovers.removeValue(forKey: tab.id).map { (page, $0) } }
    if shown != nil { tab.liveState.browserGeneration &+= 1 } else { finishEngineSwitch(of: tab) }
    engineSwitchSerials[tab.id, default: 0] &+= 1
    if recordsBack { recordCrossEngineBack(of: tab, leaving: old, for: url) }
    let wasVisible = visibleTabIDs.contains(tab.id)
    let handle = engine.createBrowser(BrowserConfig(initialURL: nil, profile: old.profile, startsHidden: !wasVisible,
                                                    engine: pageEngine))
    browsers.removeValue(forKey: tab.id)
    tabIDByBrowser = tabIDByBrowser.filter { $0.value != tab.id }
    old.delegate = nil
    old.setAudioMuted(true)
    old.stopLoading()
    if tab.liveState.isInPictureInPicture { old.exitPictureInPicture() }
    setPlayingVideo(false, of: tab)   // the new page says when its own plays
    // The old page stays to look at only: under a cover that takes every click, scroll and accessibility query, and
    // without the keyboard (the new page gets it when it shows, if the old one had it).
    if focusCarried || Self.holdsFocus(old.view) {
      retiringFocus.insert(tab.id)
      retiringFocusWindows[tab.id] = old.view.window.map(ObjectIdentifier.init) ?? focusWindow
      old.view.window?.makeFirstResponder(nil)
    }
    let cover: EngineSwitchCover
    if case let (page, shownCover)? = shown {
      shownCover.removeFromSuperview()
      old.view.removeFromSuperview()
      webKitRouting.browserClosed(old)
      if pageEngine == .webkit { unshownBrowsers.updateValue(old, forKey: tab.id)?.close(force: true) } else { old.close(force: true) }
      retiringBrowsers[tab.id] = page
      cover = shownCover
    } else {
      retiringBrowsers[tab.id] = old
      old.setIgnoresMouseMoves(true)
      cover = EngineSwitchCover(frame: old.view.frame)
      old.view.superview?.addSubview(cover, positioned: .above, relativeTo: old.view)
      old.view.frame = cover.bounds
      old.view.autoresizingMask = [.width, .height]
      cover.addSubview(old.view)
    }
    retiringCovers[tab.id] = cover
    typedTabs.remove(tab.id)
    errorRetry.forget(tab.id)
    forgetTrouble(of: tab.id)
    host?.pageQuestionsEnded(of: tab)
    onBrowserGone?(tab.id)
    tab.liveState.protectedVideoBar = nil
    attach(handle, to: tab)
    // A page draws, and runs the animation frames its draw check waits for, only in a window: it goes on screen at once,
    // with the page it replaces on top of it (inside its view) until it drew. Underneath, it starts on the engine's white
    // base (`dew::PageBaseColor`), never the old page's color: shown before it drew, a dark page to a dark page flashed
    // white. It takes no input until it shows (the cover takes the pointer; WebKit: `WebKitBrowserHandle`).
    cover.frame = handle.view.bounds
    cover.autoresizingMask = [.width, .height]
    handle.view.addSubview(cover)
    if wasVisible { handle.setVisible(true) }
    tab.liveState.loadState = .loading(0)
    applySiteZoom(to: handle, url: url, isPrivate: isPrivate(tab))
    log.info("engine switch: \(old.pageEngine.rawValue, privacy: .public) → \(pageEngine.rawValue, privacy: .public)")
    let generation = tab.liveState.browserGeneration
    scheduleEngineSwitchCoverDeadline { [weak self, weak tab] in
      guard let self, let tab, tab.liveState.browserGeneration == generation else { return }
      self.finishEngineSwitch(of: tab)
    }
    if pageEngine == .webkit {
      let tabID = tab.id
      webKitRouting.willLoad(handle, in: tab, url: url, source: old) { [weak self, weak old] in
        guard let self, let old, self.unshownBrowsers[tabID] === old else { return }
        self.unshownBrowsers.removeValue(forKey: tabID)?.close(force: true)
      }
    } else if let userAgent = userAgent(for: url, isPrivate: isPrivate(tab)) {
      setAppliedUserAgent(userAgent, of: handle)
      // Only while it's still the tab's page (a switch undone meanwhile closed it).
      applyUserAgentOverride(userAgent, to: handle) { [weak self, weak handle, weak tab] in
        guard let self, let handle, let tab, self.browsers[tab.id] === handle else { return }
        handle.load(url)
      }
    } else {
      handle.load(url)
    }
  }

  /// Back after a switch from `old` to `url`: the page `old` showed, else (the same page in the other engine) the entry
  /// before it in `old`, else what an earlier switch left.
  private func recordCrossEngineBack(of tab: BrowserTab, leaving old: any BrowserHandle, for url: URL) {
    if let shown = old.state.url, EngineRouter.isWeb(shown), shown != url {
      crossEngineBack[tab.id] = (shown, old.pageEngine)
      return
    }
    guard old.state.canGoBack else { return }
    let serial = engineSwitchSerials[tab.id], engine = old.pageEngine
    Task { @MainActor [weak self, weak tab] in
      guard let back = await old.navigationHistory().last(where: { $0.offset == -1 })?.url, let self, let tab,
            self.browsers[tab.id] != nil, self.engineSwitchSerials[tab.id] == serial, EngineRouter.isWeb(back) else { return }
      self.crossEngineBack[tab.id] = (back, engine)
      tab.liveState.canGoBack = true
    }
  }

  /// `a` and `b` are the same page, the fragment aside.
  static func samePage(_ a: URL, _ b: URL?) -> Bool {
    guard let b else { return false }
    return ComebackPicture.withoutFragment(a) == ComebackPicture.withoutFragment(b)
  }

  /// WebKit routing turned off: its pop-ups and Peeks (pages no tab holds) close, their cards too; one typed into,
  /// signing in, in a sign-in or payment chain (`popupLocks`), or on (or going to) a form post's document stays as it is (a popup keeps its opener's engine for its life; it has no bar of its own).
  func closeWebKitPopups() {
    for (id, popup) in popupHandles where popup.pageEngine == .webkit {
      if typedPopups.contains(id) || signInTrails[id]?.signingIn == true || postedPopups.contains(id) || pendingPosts[id] == true
        || popupLocks[id]?.isHeld == true { continue }
      closePopup(popup)
      host?.popupDidClose(popup)
    }
  }

  /// The page an engine switch left goes: its view leaves the screen and it closes; the pane shows the new page, with
  /// the keyboard if the old page had it.
  func finishEngineSwitch(of tab: BrowserTab) {
    guard let old = retiringBrowsers.removeValue(forKey: tab.id) else { return }
    retiringCovers.removeValue(forKey: tab.id)?.removeFromSuperview()
    old.view.removeFromSuperview()
    webKitRouting.browserClosed(old)  // its delegate went at the switch: no close reaches routing by itself
    old.close(force: true)
    tab.liveState.browserGeneration &+= 1
    retiringFocusWindows[tab.id] = nil
    if retiringFocus.remove(tab.id) != nil, let handle = browsers[tab.id] { focusWhenShown(handle) }
  }

  /// A Chromium page an engine switch made committed its document: the page it left goes once this one has drawn its
  /// content (`drawnAfterContent`), as a WebKit page's paint check lets it go. A failed answer (the document went), a
  /// later document or another page meanwhile leaves it to the next commit or the backstop (`engineSwitchCoverLimit`).
  /// The new browser's first blank document isn't the page (`DewBrowser`'s `mainDocumentCommitted:`): its real one follows.
  func finishEngineSwitchWhenDrawn(of tab: BrowserTab, _ browser: any BrowserHandle) {
    guard retiringBrowsers[tab.id] != nil, browser.addresses.document?.absoluteString.hasPrefix("about:blank") != true else { return }
    let document = tab.liveState.documentGeneration
    Task { @MainActor [weak self, weak tab, weak browser] in
      // Only asks whether the page drew: let through on a page that runs without Dew (developer mode).
      let drawn = await DeveloperMode.$bypassesNoDewGate.withValue(true) { (try? await browser?.evaluateJavaScript(Self.drawnAfterContent)) == "1" }
      guard drawn, let self, let tab, let browser, self.browsers[tab.id] === browser,
            tab.liveState.documentGeneration == document else { return }
      self.finishEngineSwitch(of: tab)
    }
  }

  /// Resolves once the document's HTML is parsed (its own background known) and two frames drew after it.
  static let drawnAfterContent = """
    new Promise(r => { const drawn = () => requestAnimationFrame(() => requestAnimationFrame(() => r(1)));
      document.readyState === 'loading' ? addEventListener('DOMContentLoaded', drawn, { once: true }) : drawn(); })
    """

  /// A keyboard ask for `tab`'s page while an engine switch's cover still shows the page before: it waits, and the
  /// page gets the keyboard when it shows (`finishEngineSwitch`). `explicit` (a person's ask): from wherever it is now,
  /// and the last word in `window`: an ask waiting there behind another cover is dropped.
  public func defersFocus(of tab: BrowserTab, explicit: Bool, in window: NSWindow?) -> Bool {
    let id = window.map(ObjectIdentifier.init)
    if explicit, let id {
      for other in retiringFocus where retiringFocusWindows[other] == id {
        retiringFocus.remove(other)
        retiringFocusWindows[other] = nil
      }
    }
    guard retiringBrowsers[tab.id] != nil else { return false }
    retiringFocus.insert(tab.id)
    retiringFocusWindows[tab.id] = id ?? retiringFocusWindows[tab.id]
    if explicit { window?.makeFirstResponder(nil) }
    return true
  }

  /// `browser`'s page takes the keyboard (`focusContent()`: the picker or a popup closing, a mini-window brought forward
  /// or its question ending, fullscreen): a tab's page under an engine switch's cover takes it when it shows
  /// (`defersFocus`, a person's ask). `window`: the window the ask is for, by default the page's.
  public func focusPage(_ browser: any BrowserHandle, in window: NSWindow? = nil) {
    if let tab = tab(for: browser), browsers[tab.id] === browser,
       defersFocus(of: tab, explicit: true, in: window ?? browser.view.window) { return }
    browser.focusContent()
  }

  /// `view` or a view in it has the keyboard.
  static func holdsFocus(_ view: NSView) -> Bool {
    guard let responder = view.window?.firstResponder as? NSView else { return false }
    return responder === view || responder.isDescendant(of: view)
  }

  /// The page gets the keyboard once it's in a window (the pane attaches a Chromium page on its next update), unless
  /// something else took it meanwhile. An automatic ask: a page not shown yet takes it at its reveal only if nobody
  /// moved the keyboard since (`focusContent(unlessMovedFrom:)`).
  private func focusWhenShown(_ handle: any BrowserHandle, tries: Int = 10) {
    if let window = handle.view.window {
      if window.firstResponder == nil || window.firstResponder === window { handle.focusContent(unlessMovedFrom: window.firstResponder) }
      return
    }
    guard tries > 0 else { return }
    DispatchQueue.main.async { [weak self, weak handle] in
      guard let self, let handle, self.browsers.values.contains(where: { $0 === handle }) else { return }
      self.focusWhenShown(handle, tries: tries - 1)
    }
  }

  // MARK: Media session

  /// The page's media session as the engine reports it (nil: none), with when it started playing and since when it's
  /// paused.
  private func setMediaSession(_ session: PageMediaSession?, of tab: BrowserTab) {
    let live = tab.liveState
    mediaSessionPages.set(tab.id, hasSession: session != nil)
    guard live.mediaSession != session else { return }
    let wasPlaying = live.mediaSession?.isPlaying ?? false
    live.mediaSession = session
    guard let session else {
      live.mediaStartedAt = nil
      // Hidden with ✕: kept, as the time it was paused for its ✕ is what lets a person's play bring the card back (a
      // player that empties itself once paused, then is played again, started a session with no pause before it).
      if !live.mediaDismissed { live.mediaPausedAt = nil }
      return
    }
    let now = mediaNow()
    if session.isPlaying, !wasPlaying {
      // Played again by a person (it was paused for a while): a card hidden with its ✕ may show again.
      if live.mediaDismissed, let pausedAt = live.mediaPausedAt, now.timeIntervalSince(pausedAt) >= Self.mediaDismissalPause {
        live.mediaDismissed = false
      }
      live.mediaStartedAt = now
      live.mediaPausedAt = nil
    } else if !session.isPlaying, wasPlaying || live.mediaPausedAt == nil {
      live.mediaPausedAt = now
    }
  }

  /// The player card's ✕: the card is hidden until the page is played again after a pause, and its media is paused.
  /// The pause is dated now, not when the page reports it: a player that empties itself as it pauses reports no paused
  /// session at all, and a person's play later must still bring the card back. Asked of a session that isn't playing too
  /// (YouTube's gap between an ad and the video, shown paused): the page's own pause can stop what it would play next.
  public func dismissMedia(of tab: BrowserTab) {
    let live = tab.liveState
    live.mediaDismissed = true
    guard live.mediaSession != nil else { return }
    live.mediaPausedAt = mediaNow()
    mediaControl(.pause, of: tab)
  }

  /// Play, pause, next or previous, asked of the page's media session (the player card's buttons).
  public func mediaControl(_ action: MediaControlAction, of tab: BrowserTab) {
    guard tab.liveState.mediaSession != nil else { return }
    browsers[tab.id]?.mediaControl(action)
  }

  // MARK: State mirroring

  func apply(_ state: BrowserState, to tab: BrowserTab, changed: BrowserState.Fields) {
    let live = tab.liveState
    let previousURL = tab.url
    let previousTitle = tab.title
    var urlChanged = false
    let wasPlayingVideo = live.hasVideo && live.isPlayingAudio
    if changed.contains(.url), let url = state.url, !url.absoluteString.isEmpty, url.absoluteString != "about:blank" || tab.url == nil {
      if tab.url != url {
        let hostChanged = PagePreference.normalizedHost(tab.url?.host()) != PagePreference.normalizedHost(url.host())
        tab.url = url
        urlChanged = true
        offerKeptName(to: tab, at: url)
        if hostChanged, let browser = browsers[tab.id] { applySiteZoom(to: browser, url: url, isPrivate: isPrivate(tab), arriving: true) }
        if live.openingFromExternalLink {
          live.externalLinkRedirected = true
        } else if let clicked = live.miniWindowClickedURL, live.miniWindowID != nil {
          live.miniWindowClickedURL = nil
          // Deferred like a redirect: the page may move to another workspace.
          Task { @MainActor [weak self, weak tab] in
            guard let self, let tab, !tab.liveState.pendingDeletion else { return }
            self.host?.miniWindowPageDidNavigate(tab, clicked: clicked)
          }
        }
      }
    }
    if changed.contains(.title), !state.title.isEmpty, tab.title != state.title { tab.title = state.title }
    // Apply a delayed title to a pending visit BEFORE an SPA route change in the same coalesced batch replaces it
    // (e.g. CEF coalesces channel A's title callback with pushState to channel B, or a query/fragment tweak on A).
    // Accept titles arriving while a subframe is loading inside the same committed main document.
    let sameDocumentWhileLoading = !state.isLoading || state.documentURL == nil
      || pendingHistoryTitle[tab.id]?.documentURL == state.documentURL
    if changed.contains(.title), !state.title.isEmpty, !state.isDiscarded, sameDocumentWhileLoading,
       let titleURL = state.titleURL ?? state.url,
       let pending = pendingHistoryTitle[tab.id], Self.sameRoute(pending.url, titleURL) {
      updateRecordedHistoryTitle(for: tab, title: state.title, titleURL: titleURL)
    }
    if changed.contains(.discard), live.isDiscarded != state.isDiscarded { live.isDiscarded = state.isDiscarded }
    if changed.contains(.loading), state.isDiscarded {
      if live.loadState != .notLoaded { live.loadState = .notLoaded }  // no document: no load ended, nothing recorded
    } else if changed.contains(.loading) {
      let wasLoading = live.loadState.isLoading
      if !state.isLoading, let reload = crashReloads[tab.id] { crashReloads[tab.id] = reload.afterLoad(failed: state.lastError != nil) }
      if wasLoading, !state.isLoading { endReloadingCover(of: tab, state: state) }
      if wasLoading, !state.isLoading, visibleTabIDs.contains(tab.id),
         askedAfterLoad[tab.id] != live.documentGeneration {
        // Once per document (a page's frames and requests end loads of their own).
        askedAfterLoad[tab.id] = live.documentGeneration
        schedulePageAfterClosing()
      } else if wasLoading, !state.isLoading, pageAfterClosingTask == nil, visibleTabIDs.contains(tab.id)
                  || (loadedAhead.contains(tab.id) && !nextUpTabIDs.contains(tab.id)),
                nextUpTabIDs.contains(where: { browsers[$0] == nil || findTab($0)?.liveState.isDiscarded == true })
                  || loadedAhead.contains(where: { !nextUpTabIDs.contains($0) }) {
        // A frame loading when the page after was due held it back, or a page dropped while it loaded: ask again.
        schedulePageAfterClosing()
      }
      if let error = state.lastError, error.code != -3 {
        live.setLoadState(.loaded(error))
      } else if state.isLoading {
        live.setLoadState(.loading(state.progress))
        if !live.startedFirstLoad, state.progress > 0.1 || state.mainContentLoadedAt != nil {
          live.startedFirstLoad = true
          onFirstLoadStarted?(tab.id)
        }
      } else {
        live.setLoadState(.loaded(nil))
        if !live.startedFirstLoad, let loadedURL = state.documentURL ?? state.url,
           !loadedURL.absoluteString.lowercased().hasPrefix("about:blank") {
          live.startedFirstLoad = true
          onFirstLoadStarted?(tab.id)
        }
        if state.url != nil {
          let loadedKey = (gen: live.documentGeneration, url: state.url)
          let isNewDocumentLoad = lastDocumentLoaded[tab.id].map { $0.gen != loadedKey.gen || $0.url != loadedKey.url } ?? true
          if isNewDocumentLoad {
            lastDocumentLoaded[tab.id] = loadedKey
            if loadedAhead.contains(tab.id) {
              // Not visited yet: its visit, name and accent wait until it's shown.
              loadEndedAhead[tab.id] = live.documentGeneration
            } else {
              documentLoaded(tab, state: state)
            }
            onDocumentLoaded?(tab.id)
          }
        }
      }
      // A link from another app that went to another URL before its first page loaded
      // goes where that URL's "open in" rule says (deferred: the move re-hosts the page view, not inside an engine
      // callback).
      if live.externalLinkRedirected, live.loadState.progress > 0, !live.loadState.hasError {
        live.externalLinkRedirected = false
        Task { @MainActor [weak self, weak tab] in
          guard let self, let tab, !tab.liveState.pendingDeletion else { return }
          self.host?.externalLinkDidRedirect(tab)
        }
      }
      if wasLoading, case .loaded(nil) = live.loadPhase, live.openingFromExternalLink { live.openingFromExternalLink = false }
      if !live.isLoading, live.miniWindowClickedURL != nil { live.miniWindowClickedURL = nil }
    } else if urlChanged, !state.isLoading, !live.isLoading, !state.isDiscarded, live.startedFirstLoad,
              state.lastError == nil, let url = state.url, Self.isSPARouteChange(from: previousURL, to: url) {
      // Single-page app route change (`history.pushState`, e.g. switching Slack channels): no load event fires, and
      // `state.title` still holds the previous route's title until JS updates `document.title` a moment later. Only
      // trust `state.title` when CEF reported it for `url` itself (not coalesced from the previous route), or when
      // returning A -> B -> A where B never changed `document.title` and `lastRealTitle`/`titleURL` still belong to A.
      let returningToOwnTitle = Self.sameRoute(state.titleURL, url)
        && lastRealTitle[tab.id].map { Self.sameRoute($0.url, url) } == true
      let titleMatchesRoute = (changed.contains(.title) && Self.sameRoute(state.titleURL, url)) || returningToOwnTitle
      let title = titleMatchesRoute
        ? (changed.contains(.title) ? state.title : (lastRealTitle[tab.id]?.title ?? state.title))
        : ""
      let staleTitle = (!titleMatchesRoute && changed.contains(.title)) ? state.title : previousTitle
      // A page loaded ahead isn't visited yet: shown, its address then is recorded (`shownAfterLoadingAhead`).
      if !loadedAhead.contains(tab.id) { recordHistory(for: tab, state: state, title: title, ignoredTitle: staleTitle) }
    } else if urlChanged, !Self.sameRoute(pendingHistoryTitle[tab.id]?.url, state.url) {
      pendingHistoryTitle[tab.id] = nil
    }
    if changed.contains(.navigation) {
      let canGoBack = state.canGoBack || crossEngineBack[tab.id] != nil
      if live.canGoBack != canGoBack { live.canGoBack = canGoBack }
      if live.canGoForward != state.canGoForward { live.canGoForward = state.canGoForward }
    }
    if changed.contains(.content) {
      if live.mainContentLoadedAt != state.mainContentLoadedAt { live.mainContentLoadedAt = state.mainContentLoadedAt }
      if state.mainContentLoadedAt != nil {
        endReloadingCover(of: tab, state: state)
        if !live.startedFirstLoad, !state.isDiscarded,
           (state.documentURL ?? state.url)?.absoluteString.lowercased().hasPrefix("about:blank") != true {
          live.startedFirstLoad = true
          onFirstLoadStarted?(tab.id)
        }
      }
      if live.navigationPendingSince != state.navigationPendingSince {
        live.navigationPendingSince = state.navigationPendingSince
        scheduleSlowPageCheck(for: tab, pendingSince: state.navigationPendingSince)
      }
    }
    if changed.contains(.loading) || changed.contains(.content), live.loadState.hasError || errorRetry.tracks(tab.id) {
      errorRetry.refresh(tab.id, page: errorRetryPage(tab, state: state))
    }
    if changed.contains(.favicon), let f = state.faviconURL, tab.faviconURL != f { tab.faviconURL = f }
    if changed.contains(.developer) {
      let site = state.runsWithoutDew ? (state.runsWithoutDewSite ?? "") : nil
      if live.runsWithoutDewSite != site { live.runsWithoutDewSite = site }
    }
    if changed.contains(.audio) {
      if live.isAudible != state.isAudible { live.isAudible = state.isAudible }
      if live.isMuted != state.isMuted { live.isMuted = state.isMuted }
    }
    if changed.contains(.capture), live.screenShare != state.screenShare { setScreenShare(state.screenShare, of: tab) }
    if changed.contains(.fullscreen) {
      if live.isFullscreen != state.isFullscreen { live.isFullscreen = state.isFullscreen }
      if !state.isFullscreen, live.fullscreenExitPending { live.fullscreenExitPending = false }
      // The engine's own window (WebKit's) shows the page: it's in a fullscreen window, which the shell then doesn't
      // open (`AppState.htmlFullscreenRequests`), until that window has given the page back.
      if state.isInOwnFullscreenWindow != live.inEngineFullscreenWindow {
        live.inEngineFullscreenWindow = state.isInOwnFullscreenWindow
        if live.inFullscreenWindow != state.isInOwnFullscreenWindow { live.inFullscreenWindow = state.isInOwnFullscreenWindow }
      }
    }
    if changed.contains(.colors) {
      if live.themeColor != state.themeColor { live.themeColor = state.themeColor }
      if live.pageTopColor != state.pageTopColor { live.pageTopColor = state.pageTopColor }
      if live.pageBackgroundColor != state.pageBackgroundColor { live.pageBackgroundColor = state.pageBackgroundColor }
      updateToolbar(of: tab, state: state)
    }
    if changed.contains(.zoom) {
      takeBackSettingsZoom(tab, state: state)
      if live.zoomLevel != state.zoomLevel { live.zoomLevel = state.zoomLevel }
      if live.pageWidthFitFactor != state.pageWidthFitFactor { live.pageWidthFitFactor = state.pageWidthFitFactor }
    }
    if changed.contains(.crash) {
      if live.isCrashed != state.isCrashed { live.isCrashed = state.isCrashed }
      // Recovered some other way (reloaded, gone to another address): nothing to reload when shown.
      if !state.isCrashed { crashedWhileHidden.remove(tab.id); endedWhileHidden.remove(tab.id) }
      // Loading again from its crash card (Reload, Go Back, an address): the frost stays until the page is in.
      if !state.isCrashed, live.trouble?.isCrashed == true { coverWhileReloading(tab) }
    }
    if changed.contains(.media) {
      if live.hasVideo != state.hasVideo { live.hasVideo = state.hasVideo }
      setInPictureInPicture(state.isInPictureInPicture, of: tab)
      setPlayingVideo(state.isPlayingVideo, of: tab)
    }
    if changed.contains(.mediaSession) { setMediaSession(state.mediaSession, of: tab) }
    // A video with sound began on a page in front (a muted one playing by itself is nobody's doing): the moment for
    // Tips' "this video can float". Skip fullscreen playback.
    if !wasPlayingVideo, live.hasVideo, live.isPlayingAudio, live.miniWindowID == nil, !live.isFullscreen, !live.inFullscreenWindow,
       let workspace = tab.workspace, workspace === library.currentWorkspace,
       tab === workspace.primaryTab || tab === workspace.secondaryTab {
      actions.hints.lastVideoStartedInSide = (tab === workspace.secondaryTab && tab !== workspace.primaryTab)
      actions.hints.signal(.videoStarted)
    }
    if changed.contains(.focus) {
      if live.isEditableFocused != state.isEditableFocused {
        live.isEditableFocused = state.isEditableFocused
        updateDisplayedEditableFocus(for: tab, focused: state.isEditableFocused)
      }
      if live.isMediaFocused != state.isMediaFocused { live.isMediaFocused = state.isMediaFocused }
    }
    if live.isSecure != state.isSecure { live.isSecure = state.isSecure }
    // A coming-back page may be live now; a shown page's picture may be due once it settles, or held back (media).
    if live.comeback != nil || visibleTabIDs.contains(tab.id) {
      if !changed.isDisjoint(with: [.url, .content, .loading, .crash, .zoom, .audio, .media, .capture, .fullscreen]) {
        comebacks.stateChanged(tab)
      }
      if changed.contains(.scroll) { comebacks.scrollSettled(tab, count: state.scrollSettles) }
    }
  }

  /// The band's look from the page's colors (`PageColors.toolbarAppearance(edge:)`). Until the page's top is sampled:
  /// the page's own last sampled look if it was shown before, else a same-site hold keeps the previous page's. No colors
  /// at all (a navigation cleared them) keep it too. Scrolled from the top, the color under the bar (`pageUnderBar`).
  private func updateToolbar(of tab: BrowserTab, state: BrowserState) {
    // Scrolled from its top: what's under the bar now, as the page moves (the top's look while that's what is there);
    // unknown keeps what's shown.
    if state.pageScrolledFromTop {
      switch state.pageUnderBar {
      case .color(let c)?:
        toolbarHolds[tab.id] = nil
        if tab.liveState.toolbarAppearance != .solid(c) { tab.liveState.toolbarAppearance = .solid(c) }
        return
      case nil where tab.liveState.toolbarAppearance != nil:
        return
      default:
        break
      }
    }
    // Sampled while loading with nothing but the window's default background under the bar: what's shown stays.
    if state.topEdgeSampled, state.topEdgeIsProvisional, tab.liveState.toolbarAppearance != nil { return }
    // The committed document's origin: `url` can already show a pending navigation.
    let origin = Self.origin(of: state.documentURL)
    let page = Self.pageKey(of: state.documentURL)
    if !state.topEdgeSampled, let page, let look = toolbarLooks[tab.id]?.last(where: { $0.page == page })?.look {
      toolbarHolds[tab.id] = nil
      if tab.liveState.toolbarAppearance != look { tab.liveState.toolbarAppearance = look }
      toolbarOrigins[tab.id] = origin
      return
    }
    if let hold = toolbarHolds[tab.id] {
      if !state.topEdgeSampled, hold.origin == origin, ContinuousClock.now < hold.until { return }
      toolbarHolds[tab.id] = nil
    }
    // Never the window's default background (a page that sets none, Slack while it loads): measured or declared only.
    let colors = PageColors(state: state, background: state.pageBackgroundIsDefault ? nil : state.pageBackgroundColor)
    guard let appearance = colors.toolbarAppearance(edge: state.pageTopEdge) else { return }
    if tab.liveState.toolbarAppearance != appearance { tab.liveState.toolbarAppearance = appearance }
    toolbarOrigins[tab.id] = state.topEdgeSampled ? origin : nil
    // Remembered once per accepted capture, from the colors the page had then and under the page it was taken on: a
    // later color report (another page's, after a pushState) never reaches it, even delivered with the capture.
    if state.topEdgeSampled, let sample = state.topEdgeSample, toolbarLookSerials[tab.id] != sample.serial {
      toolbarLookSerials[tab.id] = sample.serial
      if let sampled = Self.pageKey(of: sample.pageURL), let look = sample.colors.toolbarAppearance(edge: state.pageTopEdge) {
        rememberLook(look, of: sampled, in: tab)
      }
    }
  }

  private func rememberLook(_ look: ToolbarAppearance, of page: String, in tab: BrowserTab) {
    var looks = toolbarLooks[tab.id] ?? []
    if looks.last?.page == page, looks.last?.look == look { return }
    looks.removeAll { $0.page == page }
    looks.append((page, look))
    if looks.count > Self.toolbarLooksPerTab { looks.removeFirst(looks.count - Self.toolbarLooksPerTab) }
    toolbarLooks[tab.id] = looks
  }

  /// A new document started: on the site whose sampled top the band shows, hold the band until the new page's top is
  /// sampled or the hold runs out (then it takes the page's reported colors).
  fileprivate func holdToolbar(of tab: BrowserTab) {
    toolbarHolds[tab.id] = nil
    guard let origin = toolbarOrigins[tab.id], tab.liveState.toolbarAppearance != nil else { return }
    toolbarHoldCount += 1
    let id = toolbarHoldCount
    toolbarHolds[tab.id] = ToolbarHold(origin: origin, until: .now + .seconds(toolbarHoldDuration), id: id)
    toolbarHoldScheduler.schedule(after: .seconds(toolbarHoldDuration)) { [weak self, weak tab] in
      guard let self, let tab, self.toolbarHolds[tab.id]?.id == id else { return }
      self.toolbarHolds[tab.id] = nil
      if let browser = self.browsers[tab.id] { self.updateToolbar(of: tab, state: browser.state) }
    }
  }

  /// A page's identity for its remembered look: the URL without its fragment.
  private static func pageKey(of url: URL?) -> String? {
    guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
    parts.fragment = nil
    return parts.string
  }

  /// Scheme, host and effective port.
  private static func origin(of url: URL?) -> String? {
    guard let url, let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
    let port = url.port ?? (scheme == "https" || scheme == "wss" ? 443 : scheme == "http" || scheme == "ws" ? 80 : -1)
    return "\(scheme)://\(host):\(port)"
  }

  /// Whether two URLs refer to the same host and path (ignoring query and fragment).
  private static func sameRoute(_ a: URL?, _ b: URL?) -> Bool {
    guard let a, let b else { return false }
    return a.host()?.lowercased() == b.host()?.lowercased() && a.path == b.path
  }

  /// Whether an in-document URL change is an SPA route transition worth recording: limited to apps with a registered
  /// `AppScope` and a host or path change so in-page `#section` anchors, query-only filters, and map pan `replaceState`
  /// updates don't spam history.
  private static func isSPARouteChange(from previous: URL?, to current: URL) -> Bool {
    guard let previous, AppScopes.hasRegisteredScope(for: current) else { return false }
    return !sameRoute(previous, current)
  }

  /// Strips leading unread counts (`(3)`), unread markers (`*`, `!`, `•`), and the app name suffix so unread variants
  /// of the previous route's title (`"* general"`, `"(2) * general"`) still compare equal to it.
  private static func normalizedTitle(_ title: String, for url: URL) -> String {
    let appName = AppScopes.app(for: url)?.name
    var current = title.trimmingCharacters(in: .whitespacesAndNewlines)
    while true {
      let stripped = AppScopes.cleanTitle(current, appName: appName)
      var bare = stripped
      while let first = bare.first, "*!•".contains(first) {
        bare = String(bare.dropFirst()).trimmingCharacters(in: .whitespaces)
      }
      if bare == current { break }
      current = bare
    }
    return current.lowercased()
  }

  /// Whether a page's title at visit-record time is missing, a raw host/URL, an app placeholder ("Slack"), or an unread
  /// count ("2 new items - Slack") so we should wait for the first real title.
  private static func needsDelayedTitle(_ title: String, for url: URL) -> Bool {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return true }
    if let host = url.host()?.lowercased(),
       trimmed.lowercased() == host || trimmed.lowercased().hasPrefix("\(host)/") {
      return true
    }
    guard let app = AppScopes.app(for: url) else { return false }
    let cleaned = AppScopes.cleanTitle(trimmed, appName: app.name)
    if cleaned.isEmpty || cleaned.caseInsensitiveCompare(app.name) == .orderedSame { return true }
    if AppScopes.isNoise(cleaned) { return true }
    let bare = cleaned.drop { "*!• ".contains($0) }
    if let first = AppScopes.titleParts(String(bare)).first, AppScopes.isNoise(first) { return true }
    return false
  }

  private func recordHistory(for tab: BrowserTab, state: BrowserState, title: String? = nil, ignoredTitle: String? = nil) {
    // An Incognito workspace saves no history ("History won't be saved").
    // Nor does a page whose browser is off the record wherever it is (`isPrivate(_:)`).
    guard !isPrivate(tab), !tab.liveState.isDewsOwn else { return }
    guard let history, let url = state.url, HistoryStore.shouldRecord(url) else { return }
    if let ws = tab.workspace { actions.noteNavigation(in: ws) }
    guard let session = history.recording.session else { return }
    let documentGeneration = tab.liveState.documentGeneration
    if let last = lastRecordedURL[tab.id], last.session == session,
       last.url == url || (last.documentGeneration == documentGeneration && AppScopes.hasRegisteredScope(for: url) && Self.sameRoute(last.url, url)) {
      return
    }
    lastRecordedURL[tab.id] = (url: url, documentGeneration: documentGeneration, session: session)
    var ignoredTitles = Set<String>()
    if let ignoredTitle {
      if !Self.sameRoute(state.titleURL, url), !Self.needsDelayedTitle(ignoredTitle, for: url) {
        let normalized = Self.normalizedTitle(ignoredTitle, for: url)
        if !normalized.isEmpty { ignoredTitles.insert(normalized) }
      }
      if let last = lastRealTitle[tab.id], !Self.sameRoute(last.url, url), !Self.needsDelayedTitle(last.title, for: url) {
        let normalized = Self.normalizedTitle(last.title, for: url)
        if !normalized.isEmpty { ignoredTitles.insert(normalized) }
      }
    }
    let rawTitle = title ?? state.title
    let ignoredMatch = !ignoredTitles.isEmpty && ignoredTitles.contains(Self.normalizedTitle(rawTitle, for: url))
    let needsDelayed = Self.needsDelayedTitle(rawTitle, for: url) || ignoredMatch
    let recordedTitle = needsDelayed ? "" : rawTitle
    let tabID = tab.id
    let visitBox = VisitBox()
    if needsDelayed {
      pendingHistoryTitle[tabID] = PendingHistoryTitle(session: session, url: url, documentURL: state.documentURL,
                                                       visitBox: visitBox, ignoredTitles: ignoredTitles)
    } else {
      pendingHistoryTitle[tabID] = nil
      lastRealTitle[tabID] = (url: url, title: rawTitle)
    }
    let request = AddToHistoryUseCase.Request(url: url, title: recordedTitle, favicon: state.faviconURL,
                                              workspaceId: tab.workspace?.id, tabId: tabID)
    let previous = historyTasks[tabID]
    historyTasks[tabID] = Task { @MainActor [weak self] in
      await previous?.value
      guard let result = try? await history.recordVisit(request, session: session) else { return }
      visitBox.id = result.visit.id
      self?.onVisitRecorded?(result, tabID)
    }
  }

  private func updateRecordedHistoryTitle(for tab: BrowserTab, title: String, titleURL: URL) {
    guard !isPrivate(tab), let history,
          let pending = pendingHistoryTitle[tab.id],
          Self.sameRoute(pending.url, titleURL),
          HistoryStore.shouldRecord(pending.url) else { return }
    guard !Self.needsDelayedTitle(title, for: pending.url) else { return }
    if !pending.ignoredTitles.isEmpty,
       pending.ignoredTitles.contains(Self.normalizedTitle(title, for: pending.url)) {
      return
    }
    pendingHistoryTitle[tab.id] = nil
    lastRealTitle[tab.id] = (url: pending.url, title: title)
    let targetURL = pending.url
    let session = pending.session
    let tabID = tab.id
    let visitBox = pending.visitBox
    let previous = historyTasks[tabID]
    historyTasks[tabID] = Task { @MainActor [weak self] in
      await previous?.value
      guard let visitID = visitBox.id,
            (try? await history.updateTitle(title, forVisitID: visitID, url: targetURL, session: session)) == true else { return }
      self?.onHistoryTitleUpdated?(visitID, targetURL, title)
    }
  }

  /// A page on Shelves with a title the person gave it gives it back (`ShelfItem.keepsTitle`), as a tagged page did; its
  /// shelf row keeps it, so a Clear history doesn't take it. It's that page's name only (`BrowserTab.takeVisitName`):
  /// offered when the tab arrives on the page (its address changes to it: a link, back/forward, a one-page app's route;
  /// `navigate`; a tab's first load there), once per arrival. A `#section` of the page is the page, and the name is
  /// given for the saved page's address, so Save page on a `#section` is as before. No name on private pages, nor on
  /// pages history leaves out, as before.
  private func offerKeptName(to tab: BrowserTab, at url: URL) {
    guard keptNameURL[tab.id] != url else { return }
    let page = URLComponents(url: url, resolvingAgainstBaseURL: false).flatMap { parts -> URL? in
      var parts = parts
      parts.fragment = nil
      return parts.url
    } ?? url
    let key = ShelfItem.addressKey(page)
    keptNameURL[tab.id] = url
    guard keptNamePage[tab.id] != key else { return }
    keptNamePage[tab.id] = key
    guard !isPrivate(tab), HistoryStore.shouldRecord(url),
          let kept = (library.shelvedPages(for: url) + library.shelvedPages(for: page)).first(where: \.keepsTitle),
          !kept.title.isEmpty else { return }
    tab.takeVisitName(kept.title, for: kept.url ?? url)
  }

  /// A special case: on Slack the sidebar's theme color is the page accent (Magic), read 1 s after
  /// the load; any other site clears it.
  private func refreshSiteAccent(for tab: BrowserTab) {
    guard tab.url?.host()?.contains("slack.com") == true else {
      if tab.liveState.accentOverride != nil { tab.liveState.accentOverride = nil }
      return
    }
    guard let browser = browsers[tab.id] else { return }
    let script = #"(document.querySelector("style.p-channel_sidebar__theme--custom_theme, style.p-channel_sidebar__theme--default_theme")?.innerText.match(/-webkit-text-stroke-color: .*;/g)?.[1] || "").split(" ")[1]?.split(";")[0] || null"#
    Task { [weak tab] in
      try? await Task.sleep(for: .seconds(1))
      guard let tab, !tab.liveState.isLoading, let result = try? await browser.evaluateJavaScript(script),
            let color = RGBA(hex: result) else { return }
      if tab.liveState.accentOverride != color { tab.liveState.accentOverride = color }
    }
  }

  // MARK: Delegate handling

  fileprivate func stateChanged(_ browser: any BrowserHandle, _ changed: BrowserState.Fields) {
    if let spare = spareBrowser, spare.handle === browser {
      let state = browser.state
      if state.lastError != nil || state.isCrashed {
        spareBrowser?.preloadTainted = true
      }
      if spare.preloadedURL != nil {
        if state.isLoading {
          spareBrowser?.preloadSawLoading = true
          spareBrowser?.preloadFinished = false
        } else if changed.contains(.loading) || spare.preloadSawLoading {
          if CommandBarPreloadPolicy.isCommittedWebDocument(state.documentURL) {
            spareBrowser?.preloadFinished = true
          } else {
            // Navigation ended without committing a web document (e.g. HTTP 204 / download): discard on adoption.
            spareBrowser?.preloadTainted = true
          }
        }
      }
      return
    }
    let state = browser.state
    if changed.contains(.url), let url = state.url { signInAddressChanged(browser, url) }
    if changed.contains(.loading), !state.isLoading {
      // A Peek that showed a page stays one.
      if let url = state.url, url.absoluteString != "about:blank" { openingPeeks.remove(registeredID(of: browser)) }
      signInPageLoaded(browser)
    }
    if changed.contains(.preferredSize), unparentedPopups.contains(registeredID(of: browser)) { popupContentSizeChanged(browser) }
    let id = registeredID(of: browser)
    if changed.contains(.zoom) { peekFinds[id]?.pageWidthFitFactor = state.pageWidthFitFactor }
    if changed.contains(.fullscreen), state.isFullscreen, peeks.contains(id) { peekWentFullScreen(browser) }
    if !popupWarnings.isEmpty { popupWarnings[id]?.update(state) }
    if changed.contains(.loading) { certificatePassLoading(browser, state) }
    noteErrorCard(browser)
    guard let tab = tab(for: browser) else { return }
    apply(state, to: tab, changed: changed)
  }

  private func cancelSlowPageCheck(for tabID: UUID) {
    slowPageTasks.removeValue(forKey: tabID)?.task.cancel()
  }

  private func scheduleSlowPageCheck(for tab: BrowserTab, pendingSince since: Date?) {
    guard let since, let due = SlowPage.dueDate(pendingSince: since) else {
      cancelSlowPageCheck(for: tab.id)
      return
    }
    if slowPageTasks[tab.id]?.since == since { return }
    cancelSlowPageCheck(for: tab.id)
    let tabID = tab.id
    let task = Task { @MainActor [weak self, weak tab] in
      while true {
        let wait = due.timeIntervalSinceNow + 0.05
        if wait <= 0 { break }
        do { try await Task.sleep(for: .seconds(wait)) } catch { return }
      }
      guard !Task.isCancelled, let self else { return }
      if self.slowPageTasks[tabID]?.since == since { self.slowPageTasks[tabID] = nil }
      guard let tab, tab.liveState.navigationPendingSince == since else { return }
      let pendingURL = self.browsers[tabID]?.addresses.pending ?? tab.url
      tab.liveState.showSlowPageIfDue(now: Date(), pendingURL: pendingURL)
    }
    slowPageTasks[tabID] = (since, task)
  }

  private func updateDisplayedEditableFocus(for tab: BrowserTab, focused: Bool) {
    editableFocusDisplayTasks.removeValue(forKey: tab.id)?.cancel()
    guard focused else {
      tab.liveState.setDisplayedEditableFocused(false)
      return
    }
    if Self.eagerTypingDisplay || isRecentPersonInput() {
      tab.liveState.setDisplayedEditableFocused(true)
      return
    }
    editableFocusDisplayTasks[tab.id] = scheduleEditableFocusDisplay { [weak self, weak tab] in
      guard let self, let tab else { return }
      self.editableFocusDisplayTasks[tab.id] = nil
      if tab.liveState.isEditableFocused { tab.liveState.setDisplayedEditableFocused(true) }
    }
  }

  private var faviconAccentImageID: [UUID: ObjectIdentifier] = [:]

  private func extractFaviconAccentIfNeeded(for tab: BrowserTab) {
    guard tab.liveState.faviconAccentColor == nil, let image = tab.liveState.faviconImage else { return }
    let imageID = ObjectIdentifier(image)
    guard faviconAccentImageID[tab.id] != imageID else { return }
    guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
    faviconAccentImageID[tab.id] = imageID
    nonisolated(unsafe) let input = cgImage
    Task { [weak tab] in
      let accent = await Task.detached(priority: .utility) {
        KeyColorExtraction.colors(of: input, precision: .low, adjustAccent: true).accent
      }.value
      guard let tab, tab.liveState.faviconImage === image else { return }   // a newer favicon arrived meanwhile
      if tab.liveState.faviconAccentColor != accent { tab.liveState.faviconAccentColor = accent }
    }
  }

  fileprivate func faviconChanged(_ browser: any BrowserHandle, _ image: NSImage?) {
    guard let tab = tab(for: browser) else { return }
    if tab.liveState.faviconImage !== image { tab.liveState.faviconImage = image }
    faviconAccentImageID[tab.id] = nil
    if tab.liveState.faviconAccentColor != nil { tab.liveState.faviconAccentColor = nil }
    if let image, let url = browser.state.faviconURL { onFavicon?(tab, url, image) }
    // The favicon's key color feeds the Magic palette's accent (only for shown tabs): defer extraction for hidden
    // background tabs until shown so 20-tab opens don't run 19 unused CGImage + histogram passes.
    if visibleTabIDs.contains(tab.id) || browsers.count <= 1 {
      extractFaviconAccentIfNeeded(for: tab)
    }
  }

  /// Decision table for page-initiated windows. Always let Chromium create the child so
  /// `window.opener` survives (never cancel + reload).
  fileprivate func willOpen(_ browser: any BrowserHandle, url: URL?, disposition: OpenDisposition, features: PopupFeatures, userGesture: Bool) -> OpenDecision {
    if let spare = spareBrowser, spare.handle === browser {
      spareBrowser?.preloadTainted = true
      return .block
    }
    windowOpens &+= 1
    // Dew's own pages (`dew://extensions` included) open only from Dew: a page's `window.open` / `target=_blank` to one
    // would be canceled in the new page anyway, leaving a blank one behind.
    if BrowserTab.isInternal(url) { return .block }
    // A page a Dew Agent step's page opens to a site the step wasn't allowed (`DewExtras.agentWatchesNavigation`).
    if let extras = DewExtras.core, extras.agentWatchesNavigation, let url,
       let source = tab(for: browser)?.id ?? popups[registeredID(of: browser)],
       !extras.agentAllowsNavigation(source, opener: nil, to: url) { return .block }
    let id = registeredID(of: browser)
    authorizationOpens.remove(id)
    if userGesture { clickedOpens.insert(id) } else { clickedOpens.remove(id) }
    // A link the Peek opens in a new page (target=_blank, `window.open` without a pop-up's size) loads in the Peek
    // itself: a page opened behind it, under the page it shows over, would go unseen. An identity provider's
    // page keeps its pop-up (it answers its opener); a ⌘-, ⇧- or middle click still opens a page, on purpose. Only a
    // click's, to a web address: a script's own window (an ad's) or a blank one it fills in later (a sign-in's) opens as
    // before. A form sent to a new page is loaded by its address (the engine doesn't tell it from a link).
    if peeks.contains(id), userGesture, disposition == .newForegroundTab, let url, url.scheme == "http" || url.scheme == "https",
       // Pointer action: link-peek
       !LeftoverPages.isAuthorizationPage(url), linkClickModifiers().intersection([.command, .option, .shift, .control]).isEmpty {
      browser.load(url)
      return .handled
    }
    if disposition == .newForegroundTab, let url, let source = tab(for: browser), opensInPeek(disposition, from: browser, source: source) {
      let sameSite = SiteMatching.host(of: browser.state.url ?? source.url).flatMap { from in
        SiteMatching.host(of: url).map { SiteMatching.sameSite(from, $0) } } ?? false
      if sameSite, LeftoverPages.isSignInLink(url), !LeftoverPages.startsProviderSignIn(url) {
        // A pinned page's or a favorite's own sign-in on its own site (Slack's, Gmail's "Add another account"): signed in
        // in place, as a plain click to it is, and the site sends the page back to its app.
        navigate(source, to: url)
        return .handled
      }
      // An identity provider's page, or the site's link that starts one (`/auth/google`): the sign-in pop-up.
      if LeftoverPages.isAuthorizationPage(url) || sameSite && LeftoverPages.isSignInLink(url) { authorizationOpens.insert(id) }
    }
    switch disposition {
    case .currentTab: return .allow
    case .saveToDisk: return .allow
    default: return .allow
    }
  }

  /// Where the pages `source` opens go: a favorite's to `BrowserActions.workspace(forLinksOf:)` (its profile's, never a
  /// private one: signed in, as an installed web app's links open in a normal window); else its own workspace, else the
  /// current one. Nil: nowhere (a favorite whose set no workspace takes).
  func destination(forPagesOf source: BrowserTab?) -> Workspace? {
    if let source, source.isFavorite { return actions.workspace(forLinksOf: source) }
    return source?.workspace ?? library.currentWorkspace
  }

  /// A new page landed in another workspace than the current one (a favorite's from a private workspace, a mini-window
  /// page's of its own workspace): switched to there when `foreground` (once it has its browser: `openChildTab`); an
  /// favorite's opened in the background is said in a toast.
  func didOpenPage(_ tab: BrowserTab, from source: BrowserTab?, foreground: Bool) {
    guard let workspace = tab.workspace, workspace !== library.currentWorkspace else { return }
    if foreground {
      actions.goToTab(tab, userInitiated: false)
    } else if source?.isFavorite == true {
      actions.fx.present(toast: .init(title: "Opened in \(workspace.titleWithIcon())", icon: "arrow.up.right.square", primary: true,
                                      showsUndo: false))
    }
  }

  fileprivate func didOpenChild(_ browser: any BrowserHandle, child: any BrowserHandle, disposition: OpenDisposition, features: PopupFeatures) {
    if let spare = spareBrowser, spare.handle === browser {
      spareBrowser?.preloadTainted = true
      child.close(force: true)
      return
    }
    if webKitRouting.isOn || browser.pageEngine == .webkit { webKitRouting.noteChild(child) }
    lastActivatedHandle = nil
    let source = tab(for: browser) ?? popupSource(of: browser)
    let url = child.state.url ?? URL(string: "about:blank")!
    let authorizing = authorizationOpens.remove(registeredID(of: browser)) != nil
      || disposition == .newForegroundTab && LeftoverPages.isAuthorizationPage(url)
    let byClick = clickedOpens.remove(registeredID(of: browser)) != nil
    // A click of the person's on a link of a page (not a sign-in's window, nor a page opening one by itself).
    let clicked = byClick && !authorizing && source != nil
    if let source, opensInPeek(disposition, from: browser, source: source) {
      // An identity provider's sign-in (Google's account picker) shows in the sign-in pop-up, as a site's own would,
      // followed as a Peek is: signed in, it closes and its page is signed in.
      if authorizing {
        didOpenChild(browser, child: child, disposition: .newPopup, features: features)
        guard popups[registeredID(of: child)] != nil else { return }
        // A sign-in pop-up as a page's own is: patch 0054's login pop-up rule (the engine arms only pop-up windows).
        if byClick, let opener = browser.state.url ?? source.url { child.watchAsLoginPopup(openedFrom: opener) }
        signInLinkPopups.insert(registeredID(of: child))
        followSignIn(child, openedBy: source, isPopup: false, followsOwnSite: true)
        return
      }
      // Followed like the page it would have been: a sign-in link on another site (a bank's "Log in") shows in
      // Peek, big enough for any sign-in (a pop-up is too small for some), and closes once signed
      // in, its page reloaded, or, signed in on another site, its page goes there.
      followSignIn(child, openedBy: source, isPopup: false, followsOwnSite: true)
      presentPeek(child, for: source)
      if self.tab(for: browser) == nil, popups[registeredID(of: browser)] != nil { popupParents[child.id] = registeredID(of: browser) }
      openingPeeks.insert(registeredID(of: child))
      // ⌘⌥-click (a favorite's or a pinned page's own Peeks come as `.newForegroundTab`).
      if clicked, disposition == .newWindow || disposition == .newBackgroundTab { actions.hints.signal(.peekOpened) }
      return
    }
    switch disposition {
    case .newPopup:
      guard let source else { fallthrough }
      popups[child.id] = source.id
      cookieNudgePopups[child.id] = source.id
      popupHandles[child.id] = child
      // Opened by a pop-up or Peek (not the page itself): kept, for the chain agents' checks go through.
      if self.tab(for: browser) == nil, popups[registeredID(of: browser)] != nil { popupParents[child.id] = registeredID(of: browser) }
      if let width = features.width, width > 0 { source.liveState.popupRequestedWidths[child.id] = CGFloat(width) }
      child.delegate = delegateProxy
      // A Peek's page's pop-up (or one of its pop-ups' own) shows above that Peek; the page keeps its link to the Peek.
      if let peek = peek(openedFrom: browser) {
        peekPopups[child.id] = (peek, nextPeekPopupOrder)
        nextPeekPopupOrder += 1
      } else {
        source.liveState.popupBrowserID = child.id
      }
      followSignIn(child, openedBy: source, isPopup: true)
      host?.presentPopup(child, for: source)
    case .newPictureInPicture:
      child.delegate = delegateProxy
      host?.presentPictureInPictureWindow(child, for: source)
    // Pointer action: link-shift-click
    case .newWindow:
      // ⇧-click: new tab in the other pane, switched to, no parent.
      let inSide = !(source?.displayInSideView ?? false)
      guard let workspace = destination(forPagesOf: source) else { child.close(force: true); return }
      // Another workspace is switched to only once the page has Chrome's child (`openChildTab`).
      if let tab = actions.createTab(in: workspace, url: url, switchToTab: workspace === library.currentWorkspace,
                                     displayInSideView: inSide,
                                     placement: linkEdgePlacement(from: source, into: workspace)) {
        actions.inheritAgentThread(tab, from: source)
        actions.inheritPageProfile(tab, from: source)
        adopt(child, for: tab)
        tab.liveState.opener = source
        didOpenPage(tab, from: source, foreground: true)
      }
    // Pointer action: link-command-click
    case .newBackgroundTab, .newForegroundTab, .offTheRecord, .other, .currentTab, .saveToDisk:
      if let source, source.liveState.miniWindowID != nil, disposition == .newForegroundTab || disposition == .newBackgroundTab,
         askBeforeOpeningSubpage(child, from: source) { return }
      if openChildTab(child, from: source, url: url, foreground: disposition != .newBackgroundTab), clicked {
        actions.hints.signal(.linkOpenedPage)
      }
    }
  }

  @discardableResult
  private func openChildTab(_ child: (any BrowserHandle)?, from source: BrowserTab?, url: URL, foreground: Bool) -> Bool {
    guard let workspace = destination(forPagesOf: source) else { child?.close(force: true); return false }
    // A favorite's links open as top-level pages (`destination(forPagesOf:)`), not as its subpages (it belongs to no
    // workspace).
    let parent = source?.isFavorite == true ? nil : source
    // Another workspace is switched to only once the page has Chrome's child: a switch shows its page at once, which
    // would give it a browser of its own first.
    if let tab = actions.createTab(in: workspace, url: url, switchToTab: foreground && workspace === library.currentWorkspace,
                                   displayInSideView: parent?.displayInSideView ?? false, parent: parent,
                                   placement: linkEdgePlacement(from: source, into: workspace)) {
      actions.inheritPageProfile(tab, from: source)
      // No child (a link the engine left to Dew, `openLinkInNewPage`): the page's own browser, made now, behind too, in
      // the engine routing picks for its address.
      let page: (any BrowserHandle)?
      if let child { adopt(child, for: tab); page = child } else { page = ensureBrowser(for: tab, startsHidden: !foreground) }
      tab.liveState.opener = source
      if let source, let page { followSignIn(page, openedBy: source, isPopup: false) }
      if foreground { actions.goToTab(tab, userInitiated: false) }
      didOpenPage(tab, from: source, foreground: foreground)
      return true
    }
    return false
  }

  /// A modifier-clicked link the engine left to Dew (`BrowserHandleDelegate.opensLinkInNewPage`), after `willOpen`
  /// allowed it: opened where `didOpenChild` would put that child (a Peek, the other pane, a page behind or in front, the
  /// mini-window's "Open subpage?"), but as a page of its own: it has no `window.opener`, so it isn't a child that keeps
  /// its opener's engine, and WebKit routing picks its engine from its address (a ⌘-click from Netflix to an ordinary
  /// site opens in Chromium, one from an ordinary site to Netflix in WebKit). Its referrer doesn't go with it. A Chromium
  /// page's link takes this way only to an address routed to WebKit; others stay its children, as before (their referrer
  /// kept). False: not from one of Dew's pages, or a Chromium page's link to a Chromium address (the engine opens it
  /// itself).
  fileprivate func openLinkInNewPage(_ browser: any BrowserHandle, url: URL, disposition: OpenDisposition) -> Bool {
    guard let source = tab(for: browser) ?? popupSource(of: browser) else { return false }
    let pageDispositions: [OpenDisposition] = [.newWindow, .newBackgroundTab, .newForegroundTab]
    let fromChromium = browser.pageEngine == .chromium
    if fromChromium, !pageDispositions.contains(disposition) || webKitRouting.engine(forPageOpening: url, from: source) != .webkit {
      return false
    }
    guard pageDispositions.contains(disposition) else { return false }
    let peek = opensInPeek(disposition, from: browser, source: source)
    lastActivatedHandle = nil
    let clicked = clickedOpens.remove(registeredID(of: browser)) != nil
    if fromChromium {
      // Chromium asks inside its OnOpenURLFromTab: the page opens on the next turn, as Chromium's own children reach
      // `didOpenChild`, never in the middle of the engine's callback.
      DispatchQueue.main.async { [weak self, weak source] in
        guard let self, let source else { return }
        self.openLink(url, disposition: disposition, from: source, peek: peek, clicked: clicked)
      }
    } else {
      openLink(url, disposition: disposition, from: source, peek: peek, clicked: clicked)
    }
    return true
  }

  /// `openLinkInNewPage`'s page, opened.
  private func openLink(_ url: URL, disposition: OpenDisposition, from source: BrowserTab, peek: Bool, clicked: Bool) {
    if peek {
      showInPeek(url, over: source, pageEngine: webKitRouting.engine(forPageOpening: url, from: source))
      if clicked, disposition == .newWindow || disposition == .newBackgroundTab { actions.hints.signal(.peekOpened) }
      return
    }
    switch disposition {
    // Pointer action: link-shift-click
    case .newWindow:
      guard let workspace = destination(forPagesOf: source) else { return }
      if let tab = actions.createTab(in: workspace, url: url, switchToTab: workspace === library.currentWorkspace,
                                     displayInSideView: !source.displayInSideView,
                                     placement: linkEdgePlacement(from: source, into: workspace)) {
        actions.inheritAgentThread(tab, from: source)
        actions.inheritPageProfile(tab, from: source)
        ensureBrowser(for: tab)
        tab.liveState.opener = source
        didOpenPage(tab, from: source, foreground: true)
        if clicked { actions.hints.signal(.linkOpenedPage) }
      }
    // Pointer action: link-command-click
    default:
      if source.liveState.miniWindowID != nil, let host {
        // "Open subpage?" in the mini-window; yes opens it in the main window, switched to.
        if host.confirmSubpage(from: source, decide: { [weak self, weak source] open in
          guard let self, open, let source else { return }
          self.openChildTab(nil, from: source, url: url, foreground: true)
        }) { return }
      }
      if openChildTab(nil, from: source, url: url, foreground: disposition == .newForegroundTab), clicked {
        actions.hints.signal(.linkOpenedPage)
      }
    }
  }

  /// Gives the new page `tab` Chrome's `child`, unless `tab` is private and `child` isn't off the record (a tab an
  /// extension of a separate profile no normal workspace is on created while a private workspace is current: any other
  /// kept profile's goes to a normal workspace, `unparented`). The child closes and the page loads its URL in its own
  /// off-the-record context when shown, so a private page never runs in a kept profile.
  private func adopt(_ child: any BrowserHandle, for tab: BrowserTab) {
    guard !tab.isPrivatePage || child.profile.isIncognito else {
      child.close(force: true)
      return
    }
    attach(child, to: tab)
  }

  /// A ⌘-click / target=_blank in a popped-out page: the host asks "Open subpage?" in the
  /// mini-window. Yes → the host returns the mini-window, then the subpage opens as a switched-to child tab of `source`
  /// in the main window — keeping Chromium's child browser, so `window.opener` survives (not reloaded from the URL).
  /// No → the child is closed. A child that closed itself meanwhile is reopened by URL.
  private func askBeforeOpeningSubpage(_ child: any BrowserHandle, from source: BrowserTab) -> Bool {
    guard let host else { return false }
    let key = ObjectIdentifier(child as AnyObject)
    let requestedURL = child.state.url
    pendingSubpages[key] = child
    child.delegate = delegateProxy
    let asked = host.confirmSubpage(from: source) { [weak self, weak source] open in
      guard let self else { child.close(force: true); return }
      let pending = self.pendingSubpages.removeValue(forKey: key)
      guard open, let source else { pending?.close(force: true); return }
      let url = pending?.state.url ?? child.state.url ?? requestedURL ?? URL(string: "about:blank")!
      if let pending {
        self.openChildTab(pending, from: source, url: url, foreground: true)
      } else if let workspace = self.destination(forPagesOf: source),
                let tab = self.actions.createTab(in: workspace, url: url, switchToTab: true, displayInSideView: source.displayInSideView,
                                                 parent: source.isFavorite ? nil : source) {
        self.actions.goToTab(tab, userInitiated: false)
      }
    }
    if !asked { pendingSubpages[key] = nil }
    return asked
  }

  /// Engine-created children still waiting for the "Open subpage?" answer.
  public var pendingSubpageCount: Int { pendingSubpages.count }

  fileprivate func requestClose(_ browser: any BrowserHandle) {
    if popups[registeredID(of: browser)] != nil {
      // window.close() from the popup (OAuth done): dismiss the modal, clear the source tab's link, close the handle.
      closePopup(browser)
      host?.popupDidClose(browser)
      return
    }
    guard let tab = tab(for: browser) else { browser.close(force: true); return }
    // The page a sign-in gave its browser to (`moveSignInPage`), closed by the sign-in page's own late `window.close()`:
    // the page stays (a page that's signed in never closes) and loads again, signed in.
    if let before = signedInPages[registeredID(of: browser)] {
      didClose(browser)
      browser.close(force: true)
      // Closed at the sign-in's last step (`/auth/callback?code=…`): loading that again would spend its answer twice.
      if let url = tab.url, LeftoverPages.carriesSignInAnswer(url) || LeftoverPages.isSignInLink(url) { tab.url = before }
      ensureBrowser(for: tab, startsHidden: !visibleTabIDs.contains(tab.id))
      return
    }
    // A subpage closing itself (a sign-in done) goes back to the page that opened it, not to the last page shown.
    removeReturningToOpener(tab, opener: tab.liveState.opener)
  }

  fileprivate func didClose(_ browser: any BrowserHandle) {
    if spareBrowser?.handle === browser {
      spareBrowser = nil
      spareDisarmTask?.cancel()
      spareDisarmTask = nil
      return
    }
    lastActivatedHandle = nil
    webKitRouting.browserClosed(browser)
    pendingSubpages[ObjectIdentifier(browser as AnyObject)] = nil
    let registered = registeredID(of: browser)
    signInTrails[registered] = nil
    signInCloses.removeValue(forKey: registered)?.cancel()
    launcherPages.remove(registered)
    leavingPages.remove(registered)
    if peeks.remove(registered) != nil { peekWent(registered) }
    peekPopups[registered] = nil
    unparentedPopups.remove(registered)
    typedPopups.remove(registered)
    postedPopups.remove(registered)
    pendingPosts[registered] = nil
    popupLocks[registered] = nil
    authorizationOpens.remove(registered)
    clickedOpens.remove(registered)
    signInLinkPopups.remove(registered)
    openingPeeks.remove(registered)
    signedInPages[registered] = nil
    peekFinds[registered] = nil
    forgetCertificateWarning(registered)
    if let sourceID = cookieNudgePopups.removeValue(forKey: registered) { cookieNudge.popupClosed(page: sourceID, at: Date()) }
    if let sourceID = popups.removeValue(forKey: registered) {
      popupHandles[registered] = nil
      findTab(sourceID)?.liveState.forgetPopup(registered)
      host?.popupDidClose(browser)
    }
    onBrowserIDGone?(browser.id)
    guard let id = tabIDByBrowser.removeValue(forKey: registered) else { return }
    if browsers[id]?.id == browser.id {
      browsers[id] = nil
      if let tab = findTab(id) { setPlayingVideo(false, of: tab) } else if playingVideoTabIDs.remove(id) != nil { noteShownVideo() }
      // Its Picture in Picture went with it: one left listed would stop automatic Picture in Picture for good.
      if let tab = findTab(id) { setInPictureInPicture(false, of: tab) } else { pictureInPictureTabIDs.remove(id) }
      cookieNudge.forget(page: id)
      typedTabs.remove(id)
      extensionWindowPages.remove(id)
      hiddenSince[id] = nil
      leftAt[id] = nil
      openedAt[id] = nil
      shownAt[id] = nil
      toolbarHolds[id] = nil
      toolbarOrigins[id] = nil
      toolbarLooks[id] = nil
      toolbarLookSerials[id] = nil
      lastRecordedURL[id] = nil
      lastRealTitle[id] = nil
      historyTasks[id] = nil
      pendingHistoryTitle[id] = nil
      lastDocumentLoaded[id] = nil
      faviconAccentImageID[id] = nil
      errorRetry.forget(id)
      onBrowserGone?(id)
    }
    forgetTrouble(of: id)
    mediaSessionPages.set(id, hasSession: false)
    cancelSlowPageCheck(for: id)
    if let tab = findTab(id) {
      if tab.liveState.pendingDeletion {
        lastRecordedURL[id] = nil
        keptNameURL[id] = nil
        keptNamePage[id] = nil
      }
      comebacks.unloaded(tab)
      editableFocusDisplayTasks.removeValue(forKey: tab.id)?.cancel()
      tab.liveState.setDisplayedEditableFocused(false)
      if tab.liveState.isEditableFocused { tab.liveState.isEditableFocused = false }
      if tab.liveState.isMediaFocused { tab.liveState.isMediaFocused = false }
      if tab.liveState.videoKeysClicked { tab.liveState.videoKeysClicked = false }
      setMediaSession(nil, of: tab)
      tab.liveState.mediaDismissed = false
      tab.liveState.mediaPausedAt = nil
      tab.liveState.hasBrowser = false; tab.liveState.isDiscarded = false; tab.liveState.loadState = .notLoaded; tab.liveState.isFullscreen = false; tab.liveState.fullscreenExitPending = false
      leaveEngineFullscreenWindow(tab.liveState)
      tab.liveState.mainContentLoadedAt = nil; tab.liveState.navigationPendingSince = nil
      tab.liveState.trouble = nil; tab.liveState.troublePicture = nil
    } else {
      lastRecordedURL[id] = nil
      keptNameURL[id] = nil
      keptNamePage[id] = nil
    }
    pendingTabs[id] = nil
  }

  /// A hidden page that crashes again this soon after a crash reload isn't reloaded when shown (no crash loops).
  /// Measured on a monotonic clock that counts the Mac's sleep: a crash after a long sleep isn't a loop.
  public var crashRetryWindow: Duration = .seconds(30)
  /// The clock the window is measured on (tests move it).
  var crashClock: () -> ContinuousClock.Instant = { ContinuousClock.now }
  /// A page's renderer crashed, for the engine's reason (counted for the crash summary, `CrashReports`).
  public var onPageCrash: (@MainActor (String) -> Void)?
  /// Which page's renderer stopped, at what address, and why (the engine's reason: "crashed", "oom", "killed"…). Page
  /// tweaks that ran there may pause (`PageTweakRuntime`).
  public var onTabCrashed: (@MainActor (UUID, URL?, String) -> Void)?

  /// A crash reload and how far its navigation got. Forgotten once another page loads in the tab,
  /// if it fails or is canceled, or after a reload by hand: a crash then is a new one.
  struct CrashReload: Equatable {
    var at: ContinuousClock.Instant
    /// The site the reload loads: a document of another site isn't the reload's.
    var host: String?
    /// The reload's document started.
    var started = false
    /// It loaded: a later error belongs to another load.
    var loaded = false
    /// The new browser's first document can be its own empty placeholder (about:blank, `DewBrowser`), not a page.
    var placeholderPossible = true

    /// After a main document started at `url`; nil once it's another page.
    func afterDocument(at url: URL?) -> CrashReload? {
      var next = self
      next.placeholderPossible = false
      if placeholderPossible, url?.absoluteString == "about:blank" { return next }
      guard !started, url?.host() == host else { return nil }
      next.started = true
      return next
    }

    /// After a load ended (`failed`: with an error, a cancel included); nil if the reload failed.
    func afterLoad(failed: Bool) -> CrashReload? {
      if loaded { return self }
      if failed { return nil }
      var next = self
      next.loaded = started
      return next
    }
  }
  fileprivate var crashReloads: [UUID: CrashReload] = [:]
  /// A crash reload of `tab` is being followed (diagnostics, tests).
  public func isFollowingCrashReload(of tab: BrowserTab) -> Bool { crashReloads[tab.id] != nil }
  /// Pages whose renderer crashed while hidden: reloaded when shown (`setVisibleTabs`).
  private var crashedWhileHidden: Set<UUID> = []

  /// The page's renderer crashed (or was killed by something other than Dew: Dew frees a page by closing its
  /// browser, or in place, `discard`, whose renderer ends normally; neither comes here). On screen, the crash card shows
  /// over the page's last picture (recreating the page at once would lose its history). Hidden, it's reloaded when
  /// next shown. Crashing again within `crashRetryWindow` of a reload of the
  /// crashed page, it says "It crashed again" and isn't reloaded by itself (no crash loops).
  fileprivate func renderProcessTerminated(_ browser: any BrowserHandle, reason: String) {
    guard let tab = tab(for: browser) else { return }
    // A page freed in place has no document to lose (a renderer it shared with another page crashed): not a page crash,
    // it loads again when shown, with its history. The engine doesn't report it either (`DewBrowser`).
    guard !tab.liveState.isDiscarded else { return }
    tab.liveState.isCrashed = true
    hangSpells[tab.id] = nil
    hangRequests[tab.id] = nil
    let askedReload = hangReloads.remove(tab.id) != nil
    if askedReload || reason == RenderTermination.endedStuck {
      // Dew ended a stuck renderer for a card's Reload: not a crash, for this page or any other in that renderer
      // (it was stuck with it). Shown, it reloads now; hidden, when it's shown.
      hangReloadFallbacks.removeValue(forKey: tab.id)?.cancel()
      if askedReload || visibleTabIDs.contains(tab.id) {
        reloadCrashed(tab, followed: false)
      } else {
        crashedWhileHidden.insert(tab.id)
        endedWhileHidden.insert(tab.id)
      }
      return
    }
    onPageCrash?(reason)
    onTabCrashed?(tab.id, tab.url, reason)
    let again = crashReloads[tab.id].map { crashClock() - $0.at < crashRetryWindow } ?? false
    FlightJournal.shared.note(again ? .pageCrashedAgain : .pageCrashed, site: journalSite(tab), note: reason)
    if visibleTabIDs.contains(tab.id) || again {
      if again { log.info("page renderer \(reason, privacy: .public) again soon after its reload: left crashed") }
      crashedWhileHidden.remove(tab.id)
      tab.liveState.troublePicture = picture(of: browser)
      tab.liveState.trouble = .crashed(again: again)
      comebacks.stateChanged(tab)  // its card wins over a comeback's picture
    } else {
      crashedWhileHidden.insert(tab.id)
    }
  }

  /// Reloads a crashed page in place, keeping its history: content loads its entry again in a new renderer. Recreated
  /// at its URL only when that can't be (its browser is in another cookie jar than its workspace's, `reload`). The
  /// frost stays meanwhile (`PageTrouble.reloading`). `followed`: a crash within `crashRetryWindow` is a crash again.
  private func reloadCrashed(_ tab: BrowserTab, followed: Bool = true) {
    let now = crashClock()
    crashReloads = crashReloads.filter { now - $0.value.at < crashRetryWindow }
    crashReloads[tab.id] = followed ? CrashReload(at: now, host: tab.url?.host()) : nil
    crashedWhileHidden.remove(tab.id)
    guard let handle = browsers[tab.id], handle.profile.isSameJar(as: expectedProfile(for: tab)) else {
      let follow = crashReloads[tab.id]
      recreateBrowser(for: tab)
      if browsers[tab.id] == nil { ensureBrowser(for: tab) }
      crashReloads[tab.id] = follow
      return
    }
    if tab.liveState.troublePicture == nil { tab.liveState.troublePicture = picture(of: handle) }
    coverWhileReloading(tab)
    handle.reload(ignoringCache: false)
  }

  /// The page's last picture, if it's of the page it shows (an older address's would be another page).
  private func picture(of browser: any BrowserHandle) -> CGImage? {
    guard let picture = browser.lastPicture, let url = browser.state.url, Self.samePage(picture.url, url) else { return nil }
    return picture.image
  }

  static func samePage(_ a: URL?, _ b: URL?) -> Bool {
    func page(_ u: URL?) -> String? {
      guard let u, var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
      c.fragment = nil
      return c.string
    }
    guard let a = page(a) else { return false }
    return a == page(b)
  }

  // MARK: Pages that stop working

  /// How long the frost may stay over a reloading page whose main content doesn't come (a stalled server).
  public var reloadingCoverLimit: Duration = .seconds(10)
  /// How long the card's Reload waits for the stuck renderer to go before the page is recreated instead.
  public var hangReloadLimit: Duration = .seconds(5)
  private var hangSpells: [UUID: HangSpell] = [:]
  /// The engine's request for each page reported stuck, until answered.
  private var hangRequests: [UUID: any UnresponsivePageRequest] = [:]
  /// Pages whose stuck renderer Dew ended for a Reload: its termination isn't a crash.
  private var hangReloads: Set<UUID> = []
  /// Hidden pages in a stuck renderer Dew ended: reloaded when shown, as a new start (`crashedWhileHidden`).
  private var endedWhileHidden: Set<UUID> = []
  private var hangReloadFallbacks: [UUID: Task<Void, Never>] = [:]
  private var reloadingCoverLimits: [UUID: Task<Void, Never>] = [:]

  private func forgetTrouble(of id: UUID) {
    hangSpells[id] = nil
    hangRequests[id] = nil
    hangReloads.remove(id)
    endedWhileHidden.remove(id)
    hangReloadFallbacks.removeValue(forKey: id)?.cancel()
    reloadingCoverLimits.removeValue(forKey: id)?.cancel()
  }

  /// The page's renderer stopped answering (the engine's watch). The card shows, at most twice in a spell.
  fileprivate func becameUnresponsive(_ browser: any BrowserHandle, request: any UnresponsivePageRequest) {
    guard let tab = tab(for: browser), !tab.liveState.isCrashed, !hangReloads.contains(tab.id) else { return }
    var spell = hangSpells[tab.id] ?? HangSpell()
    let ask = spell.reported()
    hangSpells[tab.id] = spell
    hangRequests[tab.id] = request
    log.info("page not responding (ask \(spell.asked)\(ask ? "" : ", not shown", privacy: .public))")
    if spell.asked == 1 { FlightJournal.shared.note(.pageNotResponding, site: journalSite(tab)) }
    guard ask, tab.liveState.trouble == nil || tab.liveState.trouble == .reloading else { return }
    reloadingCoverLimits.removeValue(forKey: tab.id)?.cancel()
    tab.liveState.trouble = .notResponding
    tab.liveState.troublePicture = nil  // the stuck card shows the page itself; a picture goes with the trouble it was for
    comebacks.stateChanged(tab)  // its card wins: a comeback's picture ends, and doesn't come back after Wait
  }

  /// The page answers again (or was hidden: the engine doesn't watch hidden pages): the frost goes, the spell is over.
  fileprivate func becameResponsive(_ browser: any BrowserHandle) {
    guard let tab = tab(for: browser), !hangReloads.contains(tab.id) else { return }
    hangSpells[tab.id] = nil
    hangRequests[tab.id] = nil
    if tab.liveState.trouble == .notResponding {
      tab.liveState.trouble = nil
      tab.liveState.troublePicture = nil
    }
  }

  /// The stuck-page card's Wait: the card goes and the page stays as it is. The engine keeps watching while one more
  /// ask can follow: still stuck 15 s later, it asks again; after that, not until the page answers.
  public func waitForUnresponsivePage(_ tab: BrowserTab) {
    guard tab.liveState.trouble == .notResponding else { return }
    tab.liveState.trouble = nil
    tab.liveState.troublePicture = nil
    // Kept (until the page answers): Reload by hand can still end the stuck renderer after a Wait.
    if hangSpells[tab.id]?.watchesAfterWait == true { hangRequests[tab.id]?.wait() }
  }

  /// The stuck-page card's Reload (and Reload by hand while the page is stuck, `reload`): its renderer is ended
  /// (`renderProcessTerminated` reloads it in place, not as a crash). Recreated if there's no request to end it with or
  /// the renderer doesn't go within `hangReloadLimit`.
  public func reloadUnresponsivePage(_ tab: BrowserTab) {
    guard tab.liveState.trouble == .notResponding || hangSpells[tab.id] != nil else { return }
    hangSpells[tab.id] = nil
    tab.liveState.trouble = .reloading
    comebacks.stateChanged(tab)
    guard let request = hangRequests.removeValue(forKey: tab.id) else {
      recreateStuckPage(tab)
      return
    }
    hangReloads.insert(tab.id)
    let limit = hangReloadLimit
    hangReloadFallbacks[tab.id]?.cancel()
    hangReloadFallbacks[tab.id] = Task { @MainActor [weak self, weak tab] in
      do { try await Task.sleep(for: limit) } catch { return }
      guard let self, let tab, self.hangReloads.remove(tab.id) != nil else { return }
      self.log.info("stuck page's renderer didn't go: recreated")
      self.recreateStuckPage(tab)
    }
    request.terminate()
  }

  private func recreateStuckPage(_ tab: BrowserTab) {
    hangReloadFallbacks.removeValue(forKey: tab.id)?.cancel()
    recreateBrowser(for: tab)
    if browsers[tab.id] == nil { ensureBrowser(for: tab) }
    tab.liveState.trouble = nil
    tab.liveState.troublePicture = nil
  }

  /// The frost stays over the page (no card) until it's in again, at most `reloadingCoverLimit`.
  private func coverWhileReloading(_ tab: BrowserTab) {
    tab.liveState.trouble = .reloading
    comebacks.stateChanged(tab)
    let limit = reloadingCoverLimit
    reloadingCoverLimits[tab.id]?.cancel()
    reloadingCoverLimits[tab.id] = Task { @MainActor [weak tab] in
      do { try await Task.sleep(for: limit) } catch { return }
      guard let tab, tab.liveState.trouble == .reloading else { return }
      tab.liveState.trouble = nil
      tab.liveState.troublePicture = nil
    }
  }

  /// The reloaded page is in (its main content, or its load ended, with an error too): the frost goes.
  private func endReloadingCover(of tab: BrowserTab, state: BrowserState) {
    guard tab.liveState.trouble == .reloading, !state.isCrashed, !hangReloads.contains(tab.id) else { return }
    reloadingCoverLimits.removeValue(forKey: tab.id)?.cancel()
    tab.liveState.trouble = nil
    tab.liveState.troublePicture = nil
  }

  fileprivate func mainDocumentStarted(in tab: BrowserTab, url: URL?) {
    pendingHistoryTitle[tab.id] = nil
    lastRealTitle[tab.id] = nil
    if let reload = crashReloads[tab.id] { crashReloads[tab.id] = reload.afterDocument(at: url) }
  }

  fileprivate func decidePolicy(_ browser: any BrowserHandle, _ request: NavigationRequest) -> NavigationPolicy {
    if let spare = spareBrowser, spare.handle === browser {
      // Hidden spare preload: block non-replayable (POST/body) navigations on all frames.
      guard EngineRouter.isReplayable(isMainFrame: true, method: request.method, hasBody: request.hasBody) else {
        spareBrowser?.preloadTainted = true
        return .cancel
      }
      if !request.isMainFrame {
        if BrowserTab.isInternal(request.url) { return .cancel }
        let raw = request.url.absoluteString.lowercased()
        if raw == "about:blank" || raw == "about:srcdoc" { return .allow }
        guard CommandBarPreloadPolicy.isSafePreloadRedirectURL(request.url) else {
          spareBrowser?.preloadTainted = true
          return .cancel
        }
        return .allow
      }
      // Hidden spare main frame & redirects: allow only safe public HTTPS destinations that do not require WebKit
      // routing, a site-specific user agent, or Dew's sign-in link interceptor (checked side-effect-free).
      guard CommandBarPreloadPolicy.isSafePreloadRedirectURL(request.url),
            userAgent(for: request.url, isPrivate: false) == nil,
            !webKitRouting.wouldRouteToWebKit(url: request.url, profile: spare.profile),
            !(isInterceptedURL?(request.url) ?? false) else {
        spareBrowser?.preloadTainted = true
        return .cancel
      }
      return .allow
    }
    // A Dew Agent step in a chat holding the person's data: its page (or a page it opened) can't go to a site the step wasn't
    // allowed, and a frame can't be redirected to one (`DewExtras.agentWatchesNavigation`).
    if let extras = DewExtras.core, extras.agentWatchesNavigation, request.isMainFrame || request.isRedirect, let tab = tab(for: browser),
       !extras.agentAllowsNavigation(tab.id, opener: tab.liveState.opener?.id, to: request.url) {
      return .cancel
    }
    // A pop-up's or Peek's own navigations, every one (a sign-in window that opens blank and goes on): judged as its
    // opener's page, which a step in it, or the step that opened it, watches (`agentAllowsNavigation` below).
    if let extras = DewExtras.core, extras.agentWatchesNavigation, request.isMainFrame || request.isRedirect, tab(for: browser) == nil,
       let opener = popups[registeredID(of: browser)], !extras.agentAllowsNavigation(opener, opener: nil, to: request.url) {
      return .cancel
    }
    guard request.isMainFrame else { return BrowserTab.isInternal(request.url) ? .cancel : .allow }
    certificatePassNavigates(browser, request)
    // Dew sign-in links opened as a page are the app's (it asks before using one).
    if let navigationInterceptor, navigationInterceptor(request.url, tab(for: browser)?.id) { return .cancel }
    // Dew's own pages (`dew://`) are drawn natively: never loaded. A link to a New Page opens Dew's in this page.
    if BrowserTab.isInternal(request.url) {
      if BrowserTab.isNewPageAddress(request.url.absoluteString), let tab = tab(for: browser) {
        let url = request.url
        DispatchQueue.main.async { [weak self] in self?.navigate(tab, to: url) }
      }
      return .cancel
    }
    if let source = tab(for: browser), peeksLinkClick(request, in: browser, source: source) {
      showInPeek(request.url, over: source)
      return .handledByApp
    }
    // A popup's or Peek's document reached by a form post (no tab's page notes it): kept with it if it becomes a page.
    // Routing off, a Chromium one is left alone (as a tab's page: off is no routing work).
    if webKitRouting.isOn || browser.pageEngine == .webkit, tab(for: browser) == nil, popups[registeredID(of: browser)] != nil {
      let id = registeredID(of: browser)
      pendingPosts[id] = !EngineRouter.isReplayable(isMainFrame: true, method: request.method, hasBody: request.hasBody)
      popupLocks[id, default: EngineSwitchLock()].navigationStarts(to: request.url, method: request.method, hasBody: request.hasBody,
                                                                   isRedirect: request.isRedirect)
    }
    // WebKit routing, after every guard: the page loads in the other engine instead, canceled here before its request.
    if webKitRouting.isOn, let page = tab(for: browser) {
      if let target = webKitRouting.switchTarget(for: request, in: page, browser: browser) {
        // On the next turn, unless the page started another navigation meanwhile or isn't the tab's any more.
        let url = request.url, serial = webKitRouting.navigationSerial(of: page)
        DispatchQueue.main.async { [weak self, weak browser] in
          guard let self, let browser, self.browsers[page.id] === browser, self.webKitRouting.isOn,
                self.webKitRouting.navigationSerial(of: page) == serial else { return }
          self.switchEngine(page, to: target, url: url)
        }
        return .handledByApp
      }
      // A WebKit page entering another listed service: its sign-in carry-over first, then it loads.
      if webKitRouting.portsFirst(for: request, in: page, browser: browser) { return .handledByApp }
    } else if engine.routing != nil, browser.pageEngine == .webkit, let page = tab(for: browser) {
      // Off, a WebKit page kept for what a reload would lose (`WebKitRouting.settingChanged`): its next page is
      // Chromium's (a link within the same page, `#fragment`, isn't a next page: what's typed stays; a reload, even of
      // an address with a fragment, or a link to its own address without one is).
      // A sign-in or payment under way stays where it began (`EngineSwitchLock`), as with the switch on.
      let (serial, pinned) = webKitRouting.navigationStartsWhileOff(request, in: page)
      if !pinned, !request.isRedirect, EngineRouter.isWeb(request.url),
         EngineRouter.isReplayable(isMainFrame: true, method: request.method, hasBody: request.hasBody),
         !(request.transition != "reload" && request.url.fragment != nil && Self.samePage(request.url, browser.state.url)) {
        let url = request.url
        DispatchQueue.main.async { [weak self, weak browser] in
          guard let self, let browser, self.browsers[page.id] === browser, !self.webKitRouting.isOn,
                self.webKitRouting.navigationSerial(of: page) == serial else { return }
          self.switchEngine(page, to: .chromium, url: url)
        }
        return .handledByApp
      }
    }
    // A WebKit page's user agent is Safari's shape: "User agent" doesn't change it.
    // `seen`: the navigation as the page or the person sent it (a "User agent" replay carries the held one's flags).
    let (policy, seen): (NavigationPolicy, NavigationRequest) =
      browser.pageEngine == .webkit ? (.allow, request) : userAgentPolicy(browser, request)
    if policy == .allow { signInPageNavigated(browser, seen) }
    // Allowed, or canceled only to load it again with the site's "User agent" (no user gesture then).
    if seen.userGesture, !seen.isRedirect, let source = tab(for: browser), source.liveState.miniWindowID != nil {
      source.liveState.miniWindowClickedURL = seen.url
    }
    return policy
  }

  fileprivate func activationRequested(_ browser: any BrowserHandle, _ reason: ActivationReason) {
    guard !quitting else { return }
    // A held page just let go behind: Chrome's ask to bring it forward as it's shown isn't the person's.
    let now = Date()
    releasedBehind = releasedBehind.filter { $0.value > now }
    if releasedBehind[registeredID(of: browser)] != nil { return }
    guard let tab = tab(for: browser) else { extensionWindowWantsFront(browser); return }
    // An extension's popup window sent to a mini-window comes forward there, not as the main window's placeholder.
    if extensionWindowPages.contains(tab.id), tab.liveState.miniWindowID != nil {
      host?.bringMiniWindowForward(of: tab)
      return
    }
    // Just after a click on its site's notification (`SiteNotificationClicks`, once): the page the site chose to show,
    // from the notification's click handler or the site's service worker (`client.focus()`), or any page an extension
    // shows after a click on its own. A page Chrome opens for the click comes through `unparented`. A WebKit page's
    // comes labeled.
    let notificationClick = reason == .notificationClick
      || (reason == .pageFocus && !browser.profile.isIncognito && notificationClicks.claim(pageURL: browser.state.url ?? tab.url))
    // Back to tab (or any request to bring the page forward while it floats: the engine labels them alike): the page's
    // window comes forward too. Chromium leaves Dew's activation to Dew, and the click on the float brings forward only a
    // window on screen on this desktop as the float goes: a minimized one stayed in the Dock. After a notification's
    // click, the site's choice: the click alone left Dew where it was, as Chrome does.
    guard reason == .pictureInPictureReturn || notificationClick else { return pageAskedToBeShown(tab) }
    actions.goToTab(tab, userInitiated: false)
    host?.flushDisplayedTabsImmediately()
    host?.bringPageForward(tab)
  }

  /// The page asked to be shown itself: its `window.focus()` or `opener.focus()`, an extension's `tabs.update({active})`
  /// or `windows.update({focused})` (the engine passes them all up as `.pageFocus`). It's shown in its window, as Chrome
  /// selects the tab, and nothing more: no window brought forward or made the active one (a workspace another window
  /// shows stays there, `goToTab`'s `inItsWindow`), Dew not activated, the person not taken to another desktop. Any
  /// exception for an ask the person started goes here.
  private func pageAskedToBeShown(_ tab: BrowserTab) {
    actions.goToTab(tab, userInitiated: false, inItsWindow: true)
    host?.flushDisplayedTabsImmediately()
    host?.refreshWindow(showing: tab)
  }

  /// An extension asked to bring its popup window forward (`chrome.windows.update(id, {focused: true})`; Chromium
  /// activates the window, which is Dew's card): its card moves to the page in front and shows there, over a Peek when
  /// one is up. Bitwarden's "Unlock account" focuses the unlock window it has open instead of opening another: left on
  /// a page out of sight (another page shown, another workspace, under a Peek), every later click would do nothing.
  /// Nothing moves when nothing is in front to show it over.
  private func extensionWindowWantsFront(_ browser: any BrowserHandle) {
    let id = registeredID(of: browser)
    guard unparentedPopups.contains(id), !askedForPopups.contains(id), let handle = popupHandles[id] else { return }
    // Already the card in front: it stays where it is.
    if let front = host?.popupInFront(), registeredID(of: front) == id { return }
    // Never as a private page's pop-up for a window of a kept profile (as `unparented`): it stays where it is.
    guard let place = extensionWindowPlace(moving: id), mayShow(handle, over: place.source) else { return }
    placeExtensionWindow(id, handle, from: popups[id].flatMap(findTab), at: place)
  }

  /// A popup window of `browser`'s profile may show over `source`: a private page takes only one of its own context.
  private func mayShow(_ browser: any BrowserHandle, over source: BrowserTab) -> Bool {
    !source.isPrivatePage || browser.profile.isIncognito
  }

  /// Shows the extension's popup window `id` over `place` (its card's size goes with it to its new page).
  private func placeExtensionWindow(_ id: BrowserID, _ handle: any BrowserHandle, from: BrowserTab?,
                                    at place: (source: BrowserTab, peek: BrowserID?)) {
    if let from, from !== place.source {
      if let size = from.liveState.popupContentSizes[id] { place.source.liveState.popupContentSizes[id] = size }
      from.liveState.forgetPopup(id)
    }
    popups[id] = place.source.id
    extensionWindowPeeks[id] = place.peek
    host?.movePopup(handle, to: place.source)
  }

  /// Where an extension's popup window shows: over the Peek in front of the focused window (its page's), else over the
  /// page with a pop-up up there, the page in the mini-window in focus, or the page in the main window. The window being
  /// moved (`moving`) is no pop-up to show it over: in front still, it's the focused page that counts.
  private func extensionWindowPlace(moving: BrowserID? = nil) -> (source: BrowserTab, peek: BrowserID?)? {
    let front = host?.popupInFront()
    let frontIsMoving = front.map { registeredID(of: $0) == moving } ?? false
    if !frontIsMoving, let popup = front, let source = popupSource(of: popup) {
      if isPeek(popup) { return (source, registeredID(of: popup)) }
      // Another extension window over a Peek: over that Peek too.
      if let peek = peekUnder(popup) { return (source, peek) }
    }
    let withPopup = frontIsMoving ? nil : host?.pageWithPopupShown()
    guard let source = withPopup ?? host?.pageInFocusedMiniWindow() ?? host?.pageInFocusedWindow() else { return nil }
    return (source, nil)
  }

  /// `popup` shows over a Peek, in the Peek's list above it: an extension's popup window shown over a Peek (its page's),
  /// or a pop-up the Peek's page opened.
  public func isOverPeek(_ popup: any BrowserHandle) -> Bool { peekUnder(popup) != nil }

  /// `popup` is a popup window an extension opened (`chrome.windows.create({type: 'popup'})`), shown as a card: not a
  /// sign-in pop-up the engine made for a page.
  public func isExtensionWindow(_ popup: any BrowserHandle) -> Bool {
    let id = registeredID(of: popup)
    return unparentedPopups.contains(id) && !askedForPopups.contains(id)
  }

  /// The Peek `popup` shows over (`isOverPeek`), while it's still one.
  private func peekUnder(_ popup: any BrowserHandle) -> BrowserID? {
    let id = registeredID(of: popup)
    guard let peek = unparentedPopups.contains(id) ? extensionWindowPeeks[id] : peekPopups[id]?.peek, peeks.contains(peek) else { return nil }
    return peek
  }

  /// The Peek whose page `browser` is, or whose page opened it (a pop-up over a Peek opening one of its own).
  private func peek(openedFrom browser: any BrowserHandle) -> BrowserID? {
    let id = registeredID(of: browser)
    return peeks.contains(id) ? id : peekPopups[id].flatMap { peeks.contains($0.peek) ? $0.peek : nil }
  }

  fileprivate func findResult(_ browser: any BrowserHandle, _ result: FindResult) {
    if let tab = tab(for: browser) {
      tab.liveState.findResult = result
    } else {
      peekFinds[registeredID(of: browser)]?.findResult = result
    }
  }

  /// A key the app didn't take goes to the page: typed into a focused field (characters, delete, return, paste or cut),
  /// the page now holds the user's edits.
  fileprivate func noteKeyReachingPage(_ event: NSEvent, in browser: any BrowserHandle) {
    guard event.type == .keyDown, browser.state.isEditableFocused, let tab = tab(for: browser), !typedTabs.contains(tab.id) else { return }
    let mods = event.modifierFlags.intersection([.command, .control])
    let edits: Bool
    if mods == .command {
      let key = event.commandKeyCharacter ?? ""
      edits = key == "v" || key == "x"
    } else if mods.isEmpty {
      // Not a function key (arrows, F-keys, Home…: private-use characters), Tab or Esc.
      let scalar = event.characters?.unicodeScalars.first?.value ?? 0
      edits = scalar != 0 && scalar != 0x09 && scalar != 0x1b && !(0xF700...0xF8FF).contains(scalar)
    } else {
      edits = false
    }
    if edits { typedTabs.insert(tab.id) }
  }

  fileprivate func focusChanged(_ browser: any BrowserHandle, _ focused: Bool) {
    guard focused, let tab = tab(for: browser) else { return }
    if tab === library.activeFavorite {
      // The open favorite is the main pane's page.
      library.currentWorkspace?.liveState.focusedOn = .primary
      return
    }
    // A page in a mini-window is in neither of the main window's panes: its focus (a click into it, a pop-up popped out
    // there taking the keyboard in its own mini-window) leaves the pane the main window's keyboard goes to.
    guard let ws = tab.workspace, tab.liveState.miniWindowID == nil else { return }
    ws.liveState.focusedOn = tab.displayInSideView ? .secondary : .primary
  }

  // MARK: Pages Chrome opens by itself, held

  /// A tab Chrome made by itself, waiting: alive in the engine, not a page yet (`fateOfChromeMadeTab`; a pop-up window
  /// never waits).
  public struct HeldChromeMadeTab {
    public let browser: any BrowserHandle
    public let heldAt: Date
  }

  /// What becomes of a tab or window Chrome made by itself (an extension's `tabs.create` / `windows.create`).
  public enum ChromeMadeTabFate: Sendable {
    /// Shown now: a page, or a window over the page.
    case show
    /// Waits, alive, until let go (`releaseHeldChromeMadeTabs`).
    case hold
    /// Closed unseen (an imported extension's own welcome page, its data having come over).
    case close
  }

  /// What a tab or window Chrome made by itself becomes, when nothing in Dew asked for it (unlike a page's pop-up), by
  /// how it opens (a pop-up window, a tab). The app: `ExtensionPagesAfterTour`. nil: shown.
  public var fateOfChromeMadeTab: (@MainActor (any BrowserHandle, OpenDisposition) -> ChromeMadeTabFate)?
  /// One was held, or let go, closed or gone (the app saves their addresses, for a quit).
  public var heldChromeMadeTabsChanged: (@MainActor () -> Void)?
  /// Held, in the order they came.
  public private(set) var heldChromeMadeTabs: [HeldChromeMadeTab] = []
  private let heldDelegate = HeldChromeMadeTabDelegate()
  /// Held pages let go behind, until when: Chrome made them active (an extension's `tabs.create` is active by default)
  /// and asks to bring their window forward as they're shown, which would put them in front after all.
  private var releasedBehind: [BrowserID: Date] = [:]
  private static let releasedBehindAsks: TimeInterval = 3

  /// Shows the held ones `which` picks, in the order they came, as pages behind; with `front`, the first is switched to.
  /// Returns how many.
  @discardableResult
  public func releaseHeldChromeMadeTabs(front: Bool = false, where which: (any BrowserHandle) -> Bool = { _ in true }) -> Int {
    let going = heldChromeMadeTabs.filter { which($0.browser) }
    guard !going.isEmpty else { return 0 }
    heldChromeMadeTabs.removeAll { held in going.contains { $0.browser === held.browser } }
    for (index, held) in going.enumerated() {
      held.browser.delegate = nil
      let disposition: OpenDisposition = front && index == 0 ? .newForegroundTab : .newBackgroundTab
      unparented(held.browser, disposition: disposition, mayHold: false)
      if disposition == .newBackgroundTab {
        releasedBehind[registeredID(of: held.browser)] = Date().addingTimeInterval(Self.releasedBehindAsks)
      }
    }
    heldChromeMadeTabsChanged?()
    return going.count
  }

  /// Closes the held ones `which` picks, unseen.
  public func closeHeldChromeMadeTabs(where which: (any BrowserHandle) -> Bool) {
    let going = heldChromeMadeTabs.filter { which($0.browser) }
    guard !going.isEmpty else { return }
    heldChromeMadeTabs.removeAll { held in going.contains { $0.browser === held.browser } }
    for held in going { held.browser.close(force: true) }
    heldChromeMadeTabsChanged?()
  }

  fileprivate func heldBrowserClosed(_ browser: any BrowserHandle) {
    let count = heldChromeMadeTabs.count
    heldChromeMadeTabs.removeAll { $0.browser === browser }
    if heldChromeMadeTabs.count != count { heldChromeMadeTabsChanged?() }
  }

  fileprivate func unparented(_ browser: any BrowserHandle, disposition: OpenDisposition, mayHold: Bool = true) {
    // A popup window an extension opens while a popup is up (a password manager's passkey or unlock window during a
    // sign-in popup) shows over that popup, where the person is looking: as a page in the sidebar it was hidden behind
    // it. Its popup's page is the asker; the popup below comes back once the extension closes its window. The same over
    // a page in a mini-window, popup or not: the sidebar is in the main window, behind it. An extension's tab or normal
    // window is a page, wherever the person is. With neither, over the page in the main window (a new page in the
    // sidebar is jarring); a page only when there's none to show it over. A pop-up the engine made for
    // a page (FedCM's sign-in) shows over that page, wherever the focus is (the other pane of a split,
    // another window): it's that page's sign-in.
    // Over a Peek, it's the Peek's page's: it shows above the Peek, not on the page under it.
    let asker = browser.unparentedOpener.flatMap(askingTab(for:))
    // Nothing in Dew asked for it (a page's pop-up has its asker): the app may hold it, alive, or close it unseen.
    if mayHold, asker == nil, !browser.profile.isIncognito, let fate = fateOfChromeMadeTab {
      switch fate(browser, disposition) {
      case .show: break
      case .close:
        browser.close(force: true)
        return
      case .hold:
        heldDelegate.runtime = self
        browser.delegate = heldDelegate
        heldChromeMadeTabs.append(HeldChromeMadeTab(browser: browser, heldAt: Date()))
        heldChromeMadeTabsChanged?()
        return
      }
    }
    let place = asker.map { (source: $0, peek: BrowserID?.none) } ?? extensionWindowPlace()
    if disposition == .newPopup, let place, mayShow(browser, over: place.source) {
      let source = place.source
      popups[browser.id] = source.id
      popupHandles[browser.id] = browser
      unparentedPopups.insert(browser.id)
      if asker != nil { askedForPopups.insert(browser.id) }
      extensionWindowPeeks[browser.id] = place.peek
      browser.delegate = delegateProxy
      // Usually known by now (the engine reports it once Chrome's window is known, before handing the popup over).
      popupContentSizeChanged(browser)
      host?.presentPopup(browser, for: source)
      if asker == nil { host?.extensionWindowDidOpen() }
      return
    }
    let url = browser.state.url ?? URL(string: "about:blank")!
    // A tab Chrome created in a profile other than Personal (its extensions) belongs to a workspace on that profile: the
    // current one if it is, else the most recently used; one created in a private page's context (an extension acting
    // on it) to that page's workspace. Never to a normal workspace (it would be saved and synced): with that page gone,
    // to the workspace it was closed from, else to a private workspace, a new one if there is none. With Chromium patch
    // 0052 an extension allowed in incognito opens a web page from a private page in that page's context (above), so one
    // in a kept profile while a private workspace is current is from an extension not allowed there, or is an extension
    // page: never a private page, it's the extension's own tab, and the extension reaches it by its id (Dashlane's
    // security check: `tabs.sendMessage` to the tab it created), which an off-the-record copy wouldn't have. It goes,
    // with Chrome's browser, to the workspace on its profile used last, else (the shared profile) Quick, as Chrome opens
    // a tab of an extension not allowed in Incognito in a normal window, and as a shared favorite's links do
    // (`BrowserActions.workspace(forLinksOf:)`). Only with no such workspace (a separate profile none is on), or on an
    // engine without the patch, does it load its URL off the record there (`adopt`).
    let workspace = workspaceForChromeMadePage(browser.profile, hasBrowser: true)
    let foreground = disposition != .newBackgroundTab
    // Another workspace is switched to only once the page has Chrome's browser (`openChildTab`).
    let here = workspace == nil || workspace === library.currentWorkspace
    if let tab = actions.createTab(in: workspace, url: url, switchToTab: foreground && here) {
      keepPageProfile(browser.profile, for: tab)
      adopt(browser, for: tab)
      if foreground, !here { actions.goToTab(tab, userInitiated: false) }
      if foreground { host?.flushDisplayedTabsImmediately() }
      // Just after a click on a notification: the page its site opened for it (`SiteNotificationClicks.claimOpenedPage`)
      // comes forward with its window and Dew, as Chrome shows the window it opens it in.
      if foreground, asker == nil, !browser.profile.isIncognito, notificationClicks.claimOpenedPage() {
        host?.bringPageForward(tab)
      }
    }
  }

  /// A page Chrome made in a profile no workspace is on, only pages (Settings › Advanced › Experimental "Per-page
  /// profiles"): the page is on that profile too, so it keeps its sign-ins.
  private func keepPageProfile(_ profile: ProfileKind, for tab: BrowserTab) {
    if case .isolated(let id) = profile, library.perPageProfiles, let uuid = UUID(uuidString: id),
       library.profile(withID: uuid) != nil, !profile.isSameJar(as: expectedProfile(for: tab)) {
      actions.setPageProfile(uuid, for: [tab])
    }
  }

  /// Where a page Chrome made in `profile` goes (`unparented`), or one opened again by its address
  /// (`openChromeMadePage`, `hasBrowser` false).
  private func workspaceForChromeMadePage(_ profile: ProfileKind, hasBrowser: Bool) -> Workspace? {
    var workspace = library.currentWorkspace
    switch profile {
    case .isolated(let id):
      let onProfile = UUID(uuidString: id).map { uuid in library.workspaces.filter { $0.profileID == uuid && !$0.isPrivate } } ?? []
      if let current = library.currentWorkspace, onProfile.contains(current) {
        workspace = current
      } else if let owner = onProfile.max(by: { ($0.liveState.lastAccessed ?? .distantPast) < ($1.liveState.lastAccessed ?? .distantPast) }) {
        workspace = owner
      }
    case .incognito(let id, _):
      let uuid = UUID(uuidString: id)
      let closedFrom = uuid.flatMap { uuid in actions.recentlyClosed.first { $0.id == uuid }?.privateWorkspaceID }
      let open = library.workspaces.filter { $0.isPrivate && $0.archivedTimestamp == nil }
      workspace = uuid.flatMap { library.tab(withID: $0)?.workspace }.flatMap { $0.isPrivate ? $0 : nil }
        ?? closedFrom.flatMap { id in open.first { $0.id == id } }
        ?? (library.currentWorkspace?.isPrivate == true ? library.currentWorkspace : nil)
        ?? open.max { ($0.liveState.lastAccessed ?? .distantPast) < ($1.liveState.lastAccessed ?? .distantPast) }
        ?? actions.createPrivateWorkspace(goTo: false)
    case .shared:
      break
    }
    // Only with Chromium patch 0052: before it, an extension allowed in incognito also opens its tabs from a private page
    // in its kept profile, and those stay private pages (off the record) as before, until the engine carries the patch.
    // A page opened again by its address (no Chrome browser) never becomes a private page.
    if workspace?.isPrivate == true, !profile.isIncognito, engine.extensionsSeePrivatePages || !hasBrowser {
      workspace = library.workspaceToOpen(onEngineProfile: profile) ?? (profile == .shared || !hasBrowser ? actions.ensureQuick() : workspace)
    }
    // Nor in the Agents hub, which holds agents' chats and their pages: the workspace on its profile used last, else
    // Quick, as a shared favorite's links go.
    if let current = workspace, current.isAgents {
      workspace = library.workspaceToOpen(onEngineProfile: profile) ?? actions.ensureQuick()
    }
    return workspace
  }

  /// A page Chrome made that waited and whose browser went with a quit (`ExtensionPagesAfterTour`): opened again by its
  /// address, where it would have gone (its profile's workspace; never the Agents hub or a private workspace), behind
  /// unless `front`.
  @discardableResult
  public func openChromeMadePage(_ url: URL, profile: ProfileKind, front: Bool) -> BrowserTab? {
    let workspace = workspaceForChromeMadePage(profile, hasBrowser: false)
    let here = workspace == nil || workspace === library.currentWorkspace
    guard let tab = actions.createTab(in: workspace, url: url, switchToTab: front && here) else { return nil }
    keepPageProfile(profile, for: tab)
    if front, !here { actions.goToTab(tab, userInitiated: false) }
    return tab
  }

  /// An extension's popup window asked for a size (`chrome.windows.create`, then `chrome.windows.update` or the page's
  /// `window.resizeTo`): its card follows.
  private func popupContentSizeChanged(_ browser: any BrowserHandle) {
    let id = registeredID(of: browser)
    guard let source = popups[id].flatMap(findTab) else { return }
    let size = browser.state.preferredContentSize
    if source.liveState.popupContentSizes[id] != size { source.liveState.popupContentSizes[id] = size }
  }

  // MARK: Leftover pages (`LeftoverPages`)

  /// A page wants to open a link in another app: opened at once when the person said "Always allow opening <App>",
  /// else asked ("Open <App>?"). The runtime opens the app itself (`openInOtherApp`), never the engine. A page that
  /// asked by itself, not on a click, is a launcher page: once the app took a link from it, it's left behind.
  fileprivate func externalProtocol(_ browser: any BrowserHandle, _ request: any ExternalProtocolRequest) {
    let url = request.url
    // A page loaded ahead opens no app, not even one always allowed: it's asked again when it's shown.
    if asksWhileLoadedAhead(browser) { request.respond(open: false, remember: false); return }
    // No app on this Mac opens it: nothing to ask (an "Open another app?" whose Open does nothing).
    guard hasAppToOpen(url) else { request.respond(open: false, remember: false); return }
    if !request.userGesture { launcherPages.insert(registeredID(of: browser)) }
    // While a call through `dew mcp` runs (or just after), even an app always let open is asked about (`OtherAppLinks`).
    if let appID = Self.appID(toOpen: url), preferences.appsOpenedWithoutAsking.contains(appID), !OtherAppLinks.held() {
      request.respond(open: false, remember: false)
      openOtherApp(url, from: browser)
      return
    }
    guard let host else { request.respond(open: false, remember: false); return }
    // A pop-up of the page asking (no tab of its own): its question goes with it.
    let asked = OtherAppRequest(asked: request, askingPopup: tab(for: browser) == nil ? browser : nil) { [weak self, weak browser] open, remember in
      guard let self, open else { return }
      if remember, let appID = Self.appID(toOpen: url), !self.preferences.appsOpenedWithoutAsking.contains(appID) {
        self.preferences.appsOpenedWithoutAsking.append(appID)
      }
      self.openOtherApp(url, from: browser)
    }
    host.present(externalProtocol: asked, for: askingTab(for: browser), asking: browser)
  }

  /// The bundle id of the app that opens `url`.
  static func appID(toOpen url: URL) -> String? {
    NSWorkspace.shared.urlForApplication(toOpen: url).flatMap { Bundle(url: $0)?.bundleIdentifier }
  }

  private func openOtherApp(_ url: URL, from browser: (any BrowserHandle)?) {
    guard openInOtherApp(url), let browser, launcherPages.contains(registeredID(of: browser)) else { return }
    let appURL = NSWorkspace.shared.urlForApplication(toOpen: url)
    let title = "Opened in \(PromptCopy.appName(at: appURL) ?? "another app")"
    let icon = "arrow.up.forward.app"
    if popups[registeredID(of: browser)] != nil {
      // A pop-up that only opened an app: nothing to come back to in it.
      closePopup(browser)
      host?.popupDidClose(browser)
      actions.fx.present(toast: ActionToast(title: title, icon: icon))
      return
    }
    guard let tab = tab(for: browser), !tab.liveState.pendingDeletion, !tab.pinned, !tab.isFavorite,
          !tab.liveState.keptAfterAppHandoff, leavingPages.insert(registeredID(of: browser)).inserted else { return }
    let current = browser.state.url
    Task { @MainActor [weak self, weak tab, weak browser] in
      guard let browser else { return }
      let history = await browser.navigationHistory()
      guard let self, let tab, !tab.liveState.pendingDeletion, self.browsers[tab.id] === browser else { return }
      if let offset = LeftoverPages.backOffset(in: history, from: current) {
        // Opened in this page's tab after other pages: back to the page before it.
        browser.goToHistoryOffset(offset)
        self.actions.fx.present(toast: ActionToast(title: title, icon: icon, primary: !tab.displayInSideView))
      } else {
        tab.liveState.keptAfterAppHandoff = true   // only Undo brings it back
        self.closeLeftover(tab, returningTo: tab.liveState.opener, toast: ActionToast(title: title, icon: icon, showsUndo: true))
      }
    }
  }

  /// Closes the leftover `tab` (Undo brings it back). If it was on screen, `opener` is shown, else the page the person
  /// was on before.
  private func closeLeftover(_ tab: BrowserTab, returningTo opener: BrowserTab?, toast: ActionToast) {
    var toast = toast
    toast.primary = !tab.displayInSideView
    if let workspace = tab.workspace, tab === workspace.primaryTab || tab === workspace.secondaryTab {
      actions.voluntaryChange = false   // the successor is the last page shown, not the next in the list
    }
    removeReturningToOpener(tab, opener: opener)
    guard tab.liveState.pendingDeletion else { actions.voluntaryChange = true; return }
    actions.fx.present(toast: toast)
  }

  /// Removes `tab` as the page closing itself (Undo brings it back) and, when it was on screen, shows the page that
  /// opened it (the page the person started from), if that's still there.
  private func removeReturningToOpener(_ tab: BrowserTab, opener: BrowserTab?) {
    let wasShown = visibleTabIDs.contains(tab.id)
    actions.removeTab(tab, userInitiated: false, canUndo: true, showPinWarning: false)
    guard tab.liveState.pendingDeletion, wasShown, let opener, opener.workspace != nil, !opener.liveState.pendingDeletion else { return }
    actions.goToTab(opener)
  }

  /// Starts following `child`, opened by `opener`, for a sign-in that ends back on the opener's site.
  private func followSignIn(_ child: any BrowserHandle, openedBy opener: BrowserTab, isPopup: Bool, followsOwnSite: Bool = false) {
    guard var trail = LeftoverPages.SignInTrail(openerURL: browsers[opener.id]?.state.url ?? opener.url,
                                                fromSignInPageOnly: !isPopup, followsOwnSite: followsOwnSite) else { return }
    // Its first navigation may have been decided before the page was handed over.
    if let url = child.state.url { trail.navigated(to: url, sentByPage: false) }
    signInTrails[registeredID(of: child)] = trail
  }

  private func signInPageNavigated(_ browser: any BrowserHandle, _ request: NavigationRequest) {
    let id = registeredID(of: browser)
    guard var trail = signInTrails[id] else { return }
    // A load Dew started (`load`, "typed": a link a Peek opens in itself, an address typed) is the person's, not the page's.
    let sentByPage = request.isRedirect || !request.userGesture && request.transition != "typed"
    trail.navigated(to: request.url, sentByPage: sentByPage, formSubmitted: request.transition == "form_submit")
    signInTrails[id] = trail
    // Only a Peek that is signing in (opened at a sign-in link, or blank): a page the person opened that is sent to
    // sign in first (a Google Doc signed out) stays their Peek, never followed as a sign-in that ends in their page.
    if openingPeeks.contains(id), trail.signingIn, LeftoverPages.isAuthorizationPage(request.url) { signInPopupInstead(browser) }
    if !signInEnds(id) { signInCloses.removeValue(forKey: id)?.cancel() }
  }

  /// A one-page app's address changed (no new page): a sign-in form that signed in shows the app at once.
  private func signInAddressChanged(_ browser: any BrowserHandle, _ url: URL) {
    let id = registeredID(of: browser)
    guard var trail = signInTrails[id] else { return }
    let wasEnded = signInEnds(id)
    trail.addressChanged(to: url)
    signInTrails[id] = trail
    if !signInEnds(id) {
      signInCloses.removeValue(forKey: id)?.cancel()
    } else if !wasEnded, !browser.state.isLoading {
      signInPageLoaded(browser)
    }
  }

  /// The sign-in of the page with browser `id` ended where its page is done: back on its opener's site, or on another
  /// site in a Peek (its page goes there; a site's own pop-up is the site's).
  private func signInEnds(_ id: BrowserID) -> Bool {
    guard let trail = signInTrails[id] else { return false }
    return trail.returned || trail.landedElsewhere && signsInItsPage(id)
  }

  /// A Peek, or a sign-in pop-up a link opened: signed in, its page is signed in, wherever the sign-in ended.
  private func signsInItsPage(_ id: BrowserID) -> Bool { peeks.contains(id) || signInLinkPopups.contains(id) }

  /// A page that went signing in loaded back on its opener's site: unless it closes itself in
  /// `LeftoverPages.signInGrace`, it closes and its opener is shown and reloaded, signed in. A Peek signed in on
  /// another site closes and its page goes there.
  private func signInPageLoaded(_ browser: any BrowserHandle) {
    let id = registeredID(of: browser)
    // A page that failed to load (no network, a certificate) isn't signed in: its error stays to retry.
    guard signInEnds(id), browser.state.lastError == nil else { return }
    signInCloses[id]?.cancel()
    let grace = signInGrace, sleep = signInSleep
    signInCloses[id] = Task { @MainActor [weak self, weak browser] in
      try? await sleep(.seconds(grace))
      guard !Task.isCancelled, let self, let browser else { return }
      self.signInCloses[id] = nil
      guard self.signInEnds(id), !browser.state.isLoading, browser.state.lastError == nil else { return }
      self.closeSignedInPage(browser)
    }
  }

  /// A Peek opened to sign in and sent on to an identity provider before it showed a page (the site's `/login`
  /// redirecting to its Okta, a blank page given Google's address) shows in the sign-in pop-up instead, as one opened at
  /// the provider's page does, followed on as it was: signed in, it closes and its page is signed in.
  private func signInPopupInstead(_ browser: any BrowserHandle) {
    let id = registeredID(of: browser)
    openingPeeks.remove(id)
    guard peeks.contains(id), let source = popupSource(of: browser) else { return }
    host?.popupDidClose(browser)
    forgetPeek(id, browser: browser)
    _ = browser.cancelPageWidthFit()
    browser.setAutomaticPageWidthFit(false)
    signInLinkPopups.insert(id)
    source.liveState.popupBrowserID = id
    host?.presentPopup(browser, for: source)
  }

  /// The signed-in Peek's (or link's sign-in pop-up's) own browser becomes `source`'s, whose browser closes: the page is
  /// the one that signed in, with what the sign-in kept only in that page (a site keeping its session in the tab's
  /// `sessionStorage`), never its address loaded again in another. Its back list is the sign-in's. False when it can't
  /// be (another cookie jar, a page gone or in a mini-window): the caller loads the address in `source` instead.
  private func moveSignInPage(_ browser: any BrowserHandle, into source: BrowserTab) -> Bool {
    guard !source.liveState.pendingDeletion, source.liveState.miniWindowID == nil,
          browser.profile.isSameJar(as: expectedProfile(for: source)), let before = browsers[source.id]?.state.url ?? source.url else { return false }
    // A favorite only ever takes a page of its own site (a Twitter favorite's Vercel sign-in
    // never turns it into Vercel; that one becomes a page of its own, `closeSignedInPage`). A safety net here: the
    // callers send a favorite's sign-in that ended on another site elsewhere first.
    if source.isFavorite {
      guard let from = SiteMatching.host(of: browsers[source.id]?.state.url ?? source.url), let to = SiteMatching.host(of: browser.state.url),
            SiteMatching.sameSite(from, to) else { return false }
    }
    let id = registeredID(of: browser)
    host?.popupDidClose(browser)
    forgetPeek(id, browser: browser)
    unparentedPopups.remove(id)
    signInLinkPopups.remove(id)
    authorizationOpens.remove(id)
    clickedOpens.remove(id)
    openingPeeks.remove(id)
    popups[id] = nil
    popupHandles[id] = nil
    source.liveState.forgetPopup(id)
    let wasVisible = visibleTabIDs.contains(source.id)
    unload(source)
    attach(browser, to: source)
    browser.keepDevToolsInOwnWindow(false)  // a page docks its DevTools again (`AppEffects.presentPopup`)
    // Under the id it's registered by now (`attach`: its current one): a Peek made after its card showed had another.
    signedInPages[registeredID(of: browser)] = before
    if wasVisible {
      browser.setVisible(true)
      visibleTabIDs.insert(source.id)
    }
    return true
  }

  private func closeSignedInPage(_ browser: any BrowserHandle) {
    let id = registeredID(of: browser)
    if signsInItsPage(id), let source = popupSource(of: browser), let signedIn = browser.state.url,
       !LeftoverPages.isSignInLink(signedIn), !LeftoverPages.carriesSignInAnswer(signedIn) {
      // Signed in (a bank's app, on its own domain; `app.site.com/dashboard` from `www.site.com`): the Peek closes
      // and the page it was opened from goes to the signed-in page, signed in with the profile's cookies. A callback
      // page (`/auth/callback?code=…`) would spend its answer twice: the page is reloaded instead.
      signInTrails[id] = nil
      let toast = ActionToast(title: "Signed in", subtitle: SiteMatching.host(of: signedIn) ?? source.titleForTabRow,
                              icon: "person.crop.circle.badge.checkmark", sentiment: .positive)
      // A favorite stays on its own site (a Grafana login link in Slack never turns Slack
      // into Grafana): the signed-in app becomes a page of its own, where the favorite's links go, with the Peek's browser.
      let favoriteSite = SiteMatching.host(of: browsers[source.id]?.state.url ?? source.url)
      if source.isFavorite, let to = SiteMatching.host(of: signedIn), !(favoriteSite.map { SiteMatching.sameSite($0, to) } ?? false) {
        host?.popupDidClose(browser)
        guard let tab = adoptPopup(browser, inSide: false, asChildOf: nil) else { return }
        tab.liveState.opener = source
        actions.goToTab(tab, userInitiated: false)
        didOpenPage(tab, from: source, foreground: true)
        actions.fx.present(toast: toast)
        return
      }
      if !moveSignInPage(browser, into: source) {
        closePopup(browser)
        host?.popupDidClose(browser)
        navigate(source, to: signedIn)
      }
      actions.fx.present(toast: toast)
      return
    }
    if let source = popupSource(of: browser) {
      signInTrails[id] = nil
      // A Peek sent back to its page's site (`/auth/callback?code=…` taken): its page is that page, signed in. A pop-up
      // answered its opener, which is reloaded.
      if peeks.contains(id), moveSignInPage(browser, into: source) {
        actions.fx.present(toast: ActionToast(title: "Signed in", subtitle: source.titleForTabRow, icon: "person.crop.circle.badge.checkmark",
                                              sentiment: .positive))
        return
      }
      closePopup(browser)
      host?.popupDidClose(browser)
      reload(source)
      actions.fx.present(toast: ActionToast(title: "Signed in", subtitle: source.titleForTabRow, icon: "person.crop.circle.badge.checkmark",
                                            sentiment: .positive))
      return
    }
    // The page the sign-in started from must still be there: else the signed-in page is the only one left.
    guard let tab = tab(for: browser), !tab.liveState.pendingDeletion, !tab.pinned, !tab.isFavorite,
          let opener = tab.liveState.opener, opener.workspace != nil, !opener.liveState.pendingDeletion else { return }
    signInTrails[id] = nil
    closeLeftover(tab, returningTo: opener, toast: ActionToast(title: "Signed in", subtitle: "Back to \(opener.titleForTabRow)",
                                                                icon: "person.crop.circle.badge.checkmark", sentiment: .positive,
                                                                showsUndo: true))
    reload(opener)
  }

  // MARK: Engine delegate proxy (keeps TabRuntime's API free of the delegate protocols)

  @MainActor
  final class DelegateProxy: BrowserHandleDelegate, BrowserEngineDelegate {
    weak var runtime: TabRuntime?
    var wantsSubframeNavigationPolicy: Bool { false }

    func browserDidUpdateState(_ browser: any BrowserHandle, changed: BrowserState.Fields) {
      runtime?.stateChanged(browser, changed)
      // A WebKit page that replaced another drew its first document: the old one goes.
      if changed.contains(.content), browser.pageEngine == .webkit, !browser.state.awaitsFirstDraw, browser.state.documentURL != nil,
         let runtime, let tab = runtime.tab(for: browser) {
        runtime.finishEngineSwitch(of: tab)
      }
      // The sign-in lock ends once its chain lands on an ordinary page that finished loading.
      if changed.contains(.loading), let runtime, runtime.webKitRouting.isOn || browser.pageEngine == .webkit, !browser.state.isLoading,
         browser.state.lastError == nil {
        if let tab = runtime.tab(for: browser) {
          runtime.webKitRouting.loadFinished(tab, url: browser.state.url)
        } else {
          runtime.popupLocks[runtime.registeredID(of: browser)]?.loadFinished(at: browser.state.url)
        }
      }
    }
    func browserDidStartMainDocument(_ browser: any BrowserHandle) {
      runtime?.errorCardMainDocumentStarted(browser)
      let id = runtime?.registeredID(of: browser) ?? browser.id
      runtime?.launcherPages.remove(id)
      runtime?.leavingPages.remove(id)
      // A popup's or Peek's document: how it was reached is now its own.
      if let posted = runtime?.pendingPosts.removeValue(forKey: id) {
        if posted { runtime?.postedPopups.insert(id) } else { runtime?.postedPopups.remove(id) }
      }
      guard let runtime, let tab = runtime.tab(for: browser) else {
        if let runtime, runtime.popupSource(of: browser) != nil { runtime.onPopupDocumentLoadStarted?(browser) }
        return
      }
      tab.liveState.documentGeneration &+= 1
      // Drop the pre-paint title-bar cover as soon as a real main document commits instead of waiting up to ~100 ms
      // for Chromium's throttled `OnLoadingProgressChange` (`progress > 0.1`) or `OnLoadEnd`. Skip `about:blank` and
      // `chrome-error://` so pre-commit waits (`SlowPage`) and error cards stay intact.
      let committedURL = browser.addresses.document
      if !tab.liveState.startedFirstLoad,
         let committedURL,
         committedURL.scheme?.lowercased() != "chrome-error",
         !committedURL.absoluteString.lowercased().hasPrefix("about:blank") {
        tab.liveState.startedFirstLoad = true
        runtime.onFirstLoadStarted?(tab.id)
      }
      runtime.host?.pageQuestionsEnded(of: tab)  // the last document's: Chromium dropped them (its card's Allow did nothing)
      if tab.liveState.mediaDismissed { tab.liveState.mediaDismissed = false }  // another document: its media is something else
      if tab.liveState.mediaSession == nil, tab.liveState.mediaPausedAt != nil { tab.liveState.mediaPausedAt = nil }  // kept for the ✕ only
      runtime.holdToolbar(of: tab)
      runtime.mainDocumentStarted(in: tab, url: committedURL)
      // The page an engine switch left stays on screen until the new one drew (a WebKit page: `awaitsFirstDraw`; a
      // Chromium page: `finishEngineSwitchWhenDrawn`).
      if browser.pageEngine == .chromium {
        runtime.finishEngineSwitchWhenDrawn(of: tab, browser)
      } else if !browser.state.awaitsFirstDraw {
        runtime.finishEngineSwitch(of: tab)
      }
      if runtime.webKitRouting.isOn || browser.pageEngine == .webkit { runtime.webKitRouting.documentCommitted(tab, browser: browser) }
      runtime.onDocumentLoadStarted?(tab.id, browser.state.documentURL)
    }
    func browserDidCancelMainFrameNavigation(_ browser: any BrowserHandle) {
      guard let runtime, let tab = runtime.tab(for: browser), let reload = runtime.crashReloads[tab.id] else { return }
      runtime.crashReloads[tab.id] = reload.afterLoad(failed: true)
    }
    func browser(_ browser: any BrowserHandle, didUpdateFavicon image: NSImage?) { runtime?.faviconChanged(browser, image) }
    func browser(_ browser: any BrowserHandle, willOpen url: URL?, disposition: OpenDisposition, features: PopupFeatures, userGesture: Bool) -> OpenDecision {
      runtime?.willOpen(browser, url: url, disposition: disposition, features: features, userGesture: userGesture) ?? .allow
    }
    func browser(_ browser: any BrowserHandle, didOpenChild child: any BrowserHandle, disposition: OpenDisposition, features: PopupFeatures) {
      runtime?.didOpenChild(browser, child: child, disposition: disposition, features: features)
    }
    func browser(_ browser: any BrowserHandle, opensLinkInNewPage url: URL, disposition: OpenDisposition) -> Bool {
      runtime?.openLinkInNewPage(browser, url: url, disposition: disposition) ?? false
    }
    func browser(_ browser: any BrowserHandle, decidePolicyFor request: NavigationRequest) -> NavigationPolicy {
      let policy = runtime?.decidePolicy(browser, request) ?? .allow
      if policy == .allow, request.isMainFrame, let runtime, let tab = runtime.tab(for: browser) {
        runtime.onMainFrameNavigationStarting?(tab.id, request.url)
      }
      return policy
    }
    func browserDidRequestClose(_ browser: any BrowserHandle) { runtime?.requestClose(browser) }
    func browserDidClose(_ browser: any BrowserHandle) { runtime?.didClose(browser) }
    func browser(_ browser: any BrowserHandle, storageAccessRefusedFor site: String, on topLevelSite: String,
                 reason: StorageAccessRefusal) {
      runtime?.storageAccessRefused(browser, topLevelSite: topLevelSite, reason: reason)
    }
    func browser(_ browser: any BrowserHandle, didReceiveScriptMessage name: String, body: String, origin: URL?, isMainFrame: Bool) {
      guard let runtime else { return }
      guard let tab = runtime.tab(for: browser) else {
        // A pop-up's page: its passwords and addresses (the engines' own media watchers are a tab's only).
        if name != ProtectedPlaybackReport.messageName, let source = runtime.popupSource(of: browser) {
          runtime.onPopupScriptMessage?(name, body, origin, isMainFrame, browser, source.id)
        }
        return
      }
      // The engines' own media watchers (never a page's: both engines drop a page's message of that name).
      if name == ProtectedPlaybackReport.messageName {
        runtime.webKitRouting.playbackReport(body, origin: origin, isMainFrame: isMainFrame, browser: browser, tab: tab)
        return
      }
      runtime.onScriptMessage?(name, body, origin, isMainFrame, tab.id)
    }
    func browser(_ browser: any BrowserHandle, requestsPermission request: any PermissionRequest) {
      if runtime?.asksWhileLoadedAhead(browser) == false, let host = runtime?.host { host.present(permission: request, for: runtime?.askingTab(for: browser), asking: browser) } else { request.dismissUnseen() }
    }
    func browser(_ browser: any BrowserHandle, requestsMediaCapture request: any MediaCaptureRequest) {
      if runtime?.asksWhileLoadedAhead(browser) == false, let host = runtime?.host { host.present(mediaCapture: request, for: runtime?.askingTab(for: browser), asking: browser) } else { request.respond(allowed: [], remember: false) }
    }
    func browserSuppressesPreapprovedMedia(_ browser: any BrowserHandle) -> Bool {
      runtime?.suppressPreapprovedMediaIfSpare(browser) ?? false
    }
    func browser(_ browser: any BrowserHandle, answersMediaCaptureFromSiteSettings request: any MediaCaptureRequest) -> Bool {
      runtime?.answerFromSiteRow(request, browser: browser) ?? false
    }
    func browser(_ browser: any BrowserHandle, requestsHTTPAuth request: any HTTPAuthRequest) {
      if runtime?.asksWhileLoadedAhead(browser) == false, let host = runtime?.host { host.present(httpAuth: request, for: runtime?.askingTab(for: browser), asking: browser) } else { request.respond(username: nil, password: nil) }
    }
    func browser(_ browser: any BrowserHandle, requestsCertificateDecision request: any CertificateErrorRequest) {
      // A page loaded ahead asks again when it's shown (`asksWhileLoadedAhead`): its warning is that one's.
      if runtime?.asksWhileLoadedAhead(browser) == false, let runtime { runtime.answerCertificateQuestion(request, browser: browser) } else { request.respond(proceed: false) }
    }
    func browser(_ browser: any BrowserHandle, requestsClientCertificate request: any ClientCertificateRequest) { request.respond(selectedIndex: nil) }
    func browser(_ browser: any BrowserHandle, requestsFileChooser request: any FileChooserRequest) {
      if runtime?.asksWhileLoadedAhead(browser) == false, let host = runtime?.host {
        host.present(fileChooser: request, for: runtime?.tab(for: browser))
      } else {
        request.respond(urls: nil)
      }
    }
    func browser(_ browser: any BrowserHandle, requestsExternalProtocol request: any ExternalProtocolRequest) {
      if let runtime { runtime.externalProtocol(browser, request) } else { request.respond(open: false, remember: false) }
    }
    func browser(_ browser: any BrowserHandle, requestsDeviceChooser request: any DeviceChooserRequest) {
      if runtime?.asksWhileLoadedAhead(browser) == false, let host = runtime?.host { host.present(deviceChooser: request, for: runtime?.askingTab(for: browser), asking: browser) } else { request.dismiss() }
    }
    func browser(_ browser: any BrowserHandle, asksFileAccess question: any FileAccessQuestion) {
      if runtime?.asksWhileLoadedAhead(browser) == false, let host = runtime?.host { host.present(fileAccess: question, for: runtime?.askingTab(for: browser), asking: browser) } else { question.respond(.dismiss) }
    }
    func browser(_ browser: any BrowserHandle, fedcmChooserWantsWidth width: CGFloat) -> Bool {
      guard let runtime, let tab = runtime.tab(for: browser) else { return false }
      return runtime.onFedCmChooserRoom?(tab.id, width) ?? false
    }
    func browser(_ browser: any BrowserHandle, requestsPasskey request: any PasskeyRequest) {
      if runtime?.asksWhileLoadedAhead(browser) == false, let host = runtime?.host { host.present(passkey: request, for: runtime?.askingTab(for: browser), asking: browser) } else { request.perform(.cancel) }
    }
    func browser(_ browser: any BrowserHandle, requestsActivation reason: ActivationReason) { runtime?.activationRequested(browser, reason) }
    func browser(_ browser: any BrowserHandle, didHoverLink url: URL?) {
      let tab = runtime?.tab(for: browser)
      // Pointer action: link-hover
      if let tab, tab.liveState.hoveredLinkURL != url { tab.liveState.hoveredLinkURL = url }
      runtime?.host?.linkHovered(url, in: tab)
    }
    func browser(_ browser: any BrowserHandle, renderProcessTerminated reason: String) { runtime?.renderProcessTerminated(browser, reason: reason) }
    func browser(_ browser: any BrowserHandle, becameUnresponsive request: any UnresponsivePageRequest) {
      runtime?.becameUnresponsive(browser, request: request)
    }
    func browserBecameResponsive(_ browser: any BrowserHandle) { runtime?.becameResponsive(browser) }
    func browser(_ browser: any BrowserHandle, requestsJSDialog request: any JSDialogRequest) -> Bool {
      // Asked before Dew leaves the page: held for its action's one question.
      if runtime?.pagesAsked.claim(request, from: browser) == true { return true }
      // An agent's navigation of this page: it goes ahead, as an agent's actions don't ask.
      if request.kind == .beforeUnload, AgentNavigations.take(browser) { request.respond(accept: true, text: nil); return true }
      if runtime?.asksWhileLoadedAhead(browser) == true { request.respond(accept: false, text: nil); return true }
      return runtime?.host?.present(jsDialog: request, for: runtime?.askingTab(for: browser), asking: browser) ?? false
    }
    func browser(_ browser: any BrowserHandle, findResult: FindResult) { runtime?.findResult(browser, findResult) }
    func browser(_ browser: any BrowserHandle, handleKeyEvent event: NSEvent, isPreDispatch: Bool) -> Bool {
      let handled = runtime?.host?.handleKeyEvent(event, from: runtime?.tab(for: browser), isPreDispatch: isPreDispatch) ?? false
      if isPreDispatch, !handled { runtime?.noteKeyReachingPage(event, in: browser) }
      return handled
    }
    func browser(_ browser: any BrowserHandle, didChangeFocus focused: Bool) { runtime?.focusChanged(browser, focused) }
    func browserUserDidEdit(_ browser: any BrowserHandle) {
      guard let runtime else { return }
      guard let tab = runtime.tab(for: browser) else {
        let id = runtime.registeredID(of: browser)
        if runtime.popups[id] != nil, runtime.webKitRouting.isOn || browser.pageEngine == .webkit { runtime.typedPopups.insert(id) }
        return
      }
      runtime.typedTabs.insert(tab.id)
      // The funnel's unsaved-input check is the committed document's (WebKit's watcher tells each document's first edit).
      if runtime.webKitRouting.isOn || browser.pageEngine == .webkit { runtime.webKitRouting.noteEdit(tab) }
    }
    func browser(_ browser: any BrowserHandle, contextMenuActionsFor context: ContextMenuContext) -> [ContextMenuAction] {
      guard let runtime else { return [] }
      // A WebKit page's menu is WebKit's: only WebKit routing's items and the selection's search join it (the others reach
      // into Chromium's page).
      if browser.pageEngine == .webkit, let tab = runtime.tab(for: browser) {
        return runtime.contextMenuActions(for: tab, context: context, keys: TabRuntime.webKitContextMenuKeys)
      }
      if let tab = runtime.tab(for: browser) { return runtime.contextMenuActions(for: tab, context: context) }
      // A Peek's or a pop-up's page: Chrome's "Open link in new tab" is left out there too, so these are its only ways.
      guard let source = runtime.popupSource(of: browser) else { return [] }
      return runtime.contextMenuActions(for: source, context: context, keys: TabRuntime.popupContextMenuKeys)
    }
    func browser(_ browser: any BrowserHandle, didSelectContextMenuAction id: String, context: ContextMenuContext) {
      guard let runtime else { return }
      if browser.pageEngine == .webkit, let tab = runtime.tab(for: browser) {
        return runtime.performContextMenuAction(id, tab: tab, context: context, keys: TabRuntime.webKitContextMenuKeys)
      }
      if let tab = runtime.tab(for: browser) { return runtime.performContextMenuAction(id, tab: tab, context: context) }
      guard let source = runtime.popupSource(of: browser) else { return }
      runtime.performContextMenuAction(id, tab: source, context: context, keys: TabRuntime.popupContextMenuKeys)
    }

    /// Preferences › Advanced "File download location".
    func engine(_ engine: any BrowserEngine, destinationFor suggestedFilename: String, mimeType: String) -> URL? {
      runtime?.preferences.downloadsFolder
    }
    /// "Ask me first": the host asks for a folder for each download ("Choose download folder"); none cancels
    /// it.
    func engine(_ engine: any BrowserEngine, chooseDestinationFor suggestedFilename: String, mimeType: String,
                completion: @escaping @MainActor (URL?) -> Void) -> Bool {
      guard let runtime, runtime.preferences.downloadsFolder == nil, let host = runtime.host else { return false }
      host.chooseDownloadFolder(for: suggestedFilename, completion: completion)
      return true
    }
    /// The engine asks first (before "Ask me first" asks for a folder); `refused` below stays for an engine that doesn't.
    func engine(_ engine: any BrowserEngine, refusesDownloadFrom browser: BrowserID) -> Bool {
      runtime?.downloadsWhileLoadedAhead(browser) == true || runtime?.refusesDownloads?(browser) ?? false
    }
    func engine(_ engine: any BrowserEngine, didStartDownload item: any DownloadItem) {
      if refused(item) {
        item.cancel()   // (the engine may not take it yet: the updates below stop it)
        return
      }
      runtime?.trackDownload(item)
      runtime?.host?.downloadStarted(item)
    }
    func engine(_ engine: any BrowserEngine, downloadDidUpdate item: any DownloadItem) {
      guard !refused(item) else {
        // The engine can cancel from its first update on; a small file may already be complete by then: the file
        // this download just wrote is removed (its name was made free for it, so it's no one else's).
        switch item.state {
        case .inProgress, .paused: item.cancel()
        case .completed: if let file = item.destination { try? FileManager.default.removeItem(at: file) }
        case .cancelled, .failed: break
        }
        return
      }
      runtime?.trackDownload(item)
      runtime?.host?.downloadUpdated(item)
    }
    /// Started by a browser that never downloads (`TabRuntime.refusesDownloads`).
    private func refused(_ item: any DownloadItem) -> Bool {
      guard let browser = item.originatingBrowser, let refuses = runtime?.refusesDownloads else { return false }
      return refuses(browser)
    }
    func engine(_ engine: any BrowserEngine, didCreateUnparentedBrowser browser: any BrowserHandle, disposition: OpenDisposition) {
      runtime?.unparented(browser, disposition: disposition)
    }
  }
}

extension TabLiveState {
  func lastErrorCleared() {
    if loadState.hasError { loadState = .notLoaded }
  }

  /// `id`'s popup is gone: the page's link to it goes, unless it's another popup's (an extension's window shown over
  /// the page's sign-in popup isn't the page's own).
  func forgetPopup(_ id: BrowserID) {
    if popupBrowserID == id { popupBrowserID = nil }
    popupContentSizes[id] = nil
    popupRequestedWidths[id] = nil
  }
}

/// Automatic page suspension: a hidden page is freed once it has been left for longer than the person's "Unload after"
/// (`PageUnloadDelay`, 12 h unless picked), or when it is not among the 10 most recently accessed; never while audible,
/// capturing, typed into, in a mini-window, holding a popup, or when its site may always show notifications. A page
/// with back/forward history goes only when the engine frees it in place, keeping that history (`TabRuntime.discard`).
///
/// "Left" is the later of when it was last used and when it last went off screen: a page read for 10 minutes and then
/// switched away from gets the whole wait from the switch, not 10 minutes less.
public enum SuspensionPolicy {
  public struct Candidate: Sendable {
    public var id: UUID
    public var lastAccessed: Date?
    public var isVisible: Bool
    /// When the page last went from on screen to hidden (nil: never since its browser was made): the wait counts from it
    /// when it's later than `lastAccessed`.
    public var leftAt: Date?
    public var isPlayingAudio: Bool
    public var inMiniWindow: Bool
    public var isCapturingMedia: Bool
    public var notificationsAlwaysAllowed: Bool
    public var hasPopup: Bool
    /// Back / forward history, which a page freed by closing its browser loses.
    public var hasHistory: Bool
    /// The engine frees the page in place, keeping its history (`BrowserEngine.canDiscardPages`).
    public var keepsHistoryWhenFreed: Bool
    public var isInPictureInPicture: Bool
    /// Its media session is paused, since then (nil: playing, or none): it stays for `pausedMediaKeep`.
    public var pausedMediaSince: Date?
    public var hasActiveDownload: Bool
    /// The user typed into a field of the page (`TabRuntime.noteKeyReachingPage`).
    public var hasEdits: Bool
    /// The page plays in its own full-screen window (a video's full screen).
    public var inFullscreenWindow: Bool
    /// Marking a shown page as done would show it next (`TabRuntime.nextUpTabIDs`): it stays loaded for that.
    public var isNextUp: Bool
    /// The person chose "Keep loaded" (`BrowserTab.keepLoaded`).
    public var keepLoaded: Bool
    public init(id: UUID, lastAccessed: Date?, isVisible: Bool, leftAt: Date? = nil, isPlayingAudio: Bool = false,
                inMiniWindow: Bool = false, isCapturingMedia: Bool = false, notificationsAlwaysAllowed: Bool = false,
                hasPopup: Bool = false, hasHistory: Bool = false, keepsHistoryWhenFreed: Bool = false,
                isInPictureInPicture: Bool = false, hasActiveDownload: Bool = false,
                hasEdits: Bool = false, inFullscreenWindow: Bool = false, isNextUp: Bool = false, pausedMediaSince: Date? = nil,
                keepLoaded: Bool = false) {
      self.id = id; self.lastAccessed = lastAccessed; self.isVisible = isVisible; self.leftAt = leftAt
      self.isPlayingAudio = isPlayingAudio
      self.inMiniWindow = inMiniWindow; self.isCapturingMedia = isCapturingMedia
      self.notificationsAlwaysAllowed = notificationsAlwaysAllowed; self.hasPopup = hasPopup
      self.hasHistory = hasHistory; self.keepsHistoryWhenFreed = keepsHistoryWhenFreed
      self.isInPictureInPicture = isInPictureInPicture; self.hasActiveDownload = hasActiveDownload
      self.hasEdits = hasEdits; self.inFullscreenWindow = inFullscreenWindow
      self.isNextUp = isNextUp
      self.pausedMediaSince = pausedMediaSince
      self.keepLoaded = keepLoaded
    }
  }

  /// Why a page of a closed window's workspace keeps its browser.
  public enum KeepReason: String, CaseIterable, Sendable {
    /// On screen: in a window, a mini-window or a full-screen video window.
    case shown
    /// Picture in picture (a video's, or a document's PiP window).
    case pictureInPicture
    /// Using the camera, the microphone or sharing the screen.
    case capturing
    /// Playing sound the user hears (a muted page isn't heard): kept under memory pressure only. A closed window's
    /// page stops playing with its window.
    case audible
    /// Typed into: what was typed would be lost.
    case edits
    /// Its popup (a sign-in window) is open.
    case popup
    /// A download it started is running.
    case download
    /// The person chose "Keep loaded" (`BrowserTab.keepLoaded`): kept by every pass but macOS's critical memory
    /// (`pressureKeepReason(_:level:)`). Never looked at again by a closed window's pass: it stays until it's unmarked.
    case keepLoaded
  }

  /// A closed window's page stays loaded only for what the user still sees, or would lose, or chose to keep: not for
  /// sound it plays (it stops with its window), not for being recent, not for its back/forward history
  /// (it reloads at its URL), and not for its site being allowed to notify (its notifications come again once the page
  /// is open). "Keep loaded" comes last: a reason that ends (a call, a download) shows first, as the pressure pass reads it.
  public static func closedWindowKeepReason(_ c: Candidate) -> KeepReason? {
    if c.isVisible || c.inMiniWindow || c.inFullscreenWindow { return .shown }
    if c.isInPictureInPicture { return .pictureInPicture }
    if c.isCapturingMedia { return .capturing }
    if c.hasEdits { return .edits }
    if c.hasPopup { return .popup }
    if c.hasActiveDownload { return .download }
    if c.keepLoaded { return .keepLoaded }
    return nil
  }

  /// A hidden page stays loaded under memory pressure for a closed window's reasons and for sound it plays (a page of an
  /// open window the user is listening to). At `.critical`, "Keep loaded" alone keeps nothing: one reload beats macOS
  /// ending Dew (the mark stays for when it's next shown).
  public static func pressureKeepReason(_ c: Candidate, level: PressureRelief.Level) -> KeepReason? {
    let reason = closedWindowKeepReason(c)
    if let reason, reason != .keepLoaded { return reason }
    if c.isPlayingAudio { return .audible }
    return reason == .keepLoaded && level != .critical ? .keepLoaded : nil
  }

  /// "Unload after"'s default (`PageUnloadDelay.standard`): the wait when nothing else is passed.
  public static let maxIdle: TimeInterval = PageUnloadDelay.standard.seconds
  public static let keepRecent = 10
  /// A page whose media session was paused stays loaded this long (the sidebar's player card can play it again, as
  /// long: `NowPlayingBoard.pausedLife`): pressing pause doesn't free the page. Automatic suspension only; a closed
  /// window's pages and memory pressure don't wait for it.
  public static let pausedMediaKeep: TimeInterval = NowPlayingBoard.pausedLife

  /// The pages to free now. `maxIdle` is the person's "Unload after" (`PageUnloadDelay.seconds`): a page left longer than
  /// that goes, even among the 10 most recent (a Mac short of memory with a few pages and a 3-minute wait frees them after
  /// 3 minutes); one not among the 10 most recent goes at once.
  public static func tabsToSuspend(_ candidates: [Candidate], now: Date, maxIdle: TimeInterval = maxIdle) -> [UUID] {
    let recent = recentIDs(candidates)
    return candidates.filter { c in
      guard mayFree(c, now: now) else { return false }
      return now.timeIntervalSince(leftAt(c)) > maxIdle || !recent.contains(c.id)
    }.map(\.id)
  }

  /// When the next page now kept only for its wait (left too recently, or its media paused too recently) is due, so the
  /// pass can run then rather than up to a minute later (`AppServices`' suspension timer). Nil when none is waiting:
  /// pages kept for anything else (on screen, playing, typed into…) are looked at again on the regular pass.
  public static func nextDeadline(_ candidates: [Candidate], now: Date, maxIdle: TimeInterval = maxIdle) -> Date? {
    let recent = recentIDs(candidates)
    return candidates.compactMap { c -> Date? in
      // A page not among the 10 most recent goes at the next pass whatever its wait.
      guard recent.contains(c.id), mayFree(c, now: .distantFuture) else { return nil }
      var due = leftAt(c).addingTimeInterval(maxIdle)
      if let paused = c.pausedMediaSince { due = max(due, paused.addingTimeInterval(pausedMediaKeep)) }
      return due > now ? due : nil
    }.min()
  }

  /// The later of when the page was last used and when it last went off screen: when the person left it.
  static func leftAt(_ c: Candidate) -> Date {
    max(c.lastAccessed ?? .distantPast, c.leftAt ?? .distantPast)
  }

  /// The 10 most recently used pages outside mini-windows.
  private static func recentIDs(_ candidates: [Candidate]) -> Set<UUID> {
    let ranked = candidates.filter { !$0.inMiniWindow }
      .sorted { ($0.lastAccessed ?? .distantPast) > ($1.lastAccessed ?? .distantPast) }
    return Set(ranked.prefix(keepRecent).map(\.id))
  }

  /// Nothing keeps the page loaded but its wait: hidden, silent, not capturing, not typed into, not kept by the person…
  private static func mayFree(_ c: Candidate, now: Date) -> Bool { stayReason(c, now: now) == nil }

  /// What keeps a page loaded through the automatic pass whatever its wait, as the health sample's busiest renderer names
  /// it (`stayReason(_:now:)`).
  public enum StayReason: String, CaseIterable, Sendable {
    case keepLoaded = "keep-loaded", shown, audible, miniWindow = "mini-window", capturing, notifications, popup
    case nextUp = "next-up", edits, pictureInPicture = "picture-in-picture", download, pausedMedia = "paused-media", history
  }

  /// The first thing that keeps the page loaded whatever its wait, or nil when only its wait does (`mayFree`).
  public static func stayReason(_ c: Candidate, now: Date) -> StayReason? {
    if c.keepLoaded { return .keepLoaded }
    if c.isVisible { return .shown }
    if c.isPlayingAudio { return .audible }
    if c.inMiniWindow { return .miniWindow }
    if c.isCapturingMedia { return .capturing }
    if c.notificationsAlwaysAllowed { return .notifications }
    if c.hasPopup { return .popup }
    // Closing the page on screen shows it next: loaded ahead for that (`TabRuntime.loadPageAfterClosing`).
    if c.isNextUp { return .nextUp }
    // Typed into (a key in a field, or a trusted input: a checkbox, a slider, a paste): a page restores only some of that
    // (not `autocomplete=off` fields, not its own editors), so it stays, as on the other two paths. A field merely
    // focused (a search box focusing itself as the page loads, a chat's composer) holds nothing yet: it doesn't keep it.
    if c.hasEdits { return .edits }
    if c.isInPictureInPicture { return .pictureInPicture }
    if c.hasActiveDownload { return .download }
    if let paused = c.pausedMediaSince, now.timeIntervalSince(paused) < pausedMediaKeep { return .pausedMedia }
    // Closing the browser would lose the page's history; freed in place it keeps it.
    return c.hasHistory && !c.keepsHistoryWhenFreed ? .history : nil
  }
}

/// "Open <App>?" as the runtime asks it: the answer goes to the runtime, which opens the app (the engine is told no).
@MainActor
private final class OtherAppRequest: ExternalProtocolRequest {
  private let asked: any ExternalProtocolRequest
  private var answered: (@MainActor (_ open: Bool, _ remember: Bool) -> Void)?
  private(set) weak var askingPopup: (any BrowserHandle)?

  init(asked: any ExternalProtocolRequest, askingPopup: (any BrowserHandle)?, answered: @escaping @MainActor (_ open: Bool, _ remember: Bool) -> Void) {
    self.asked = asked
    self.askingPopup = askingPopup
    self.answered = answered
  }

  var url: URL { asked.url }
  var origin: URL? { asked.origin }
  var userGesture: Bool { asked.userGesture }

  func respond(open: Bool, remember: Bool) {
    guard let answered else { return }
    self.answered = nil
    asked.respond(open: false, remember: false)
    answered(open, remember)
  }
}

/// Over the page an engine switch left (`TabRuntime.switchEngine`), holding it: it shows it and nothing more. Every
/// click, scroll and right-click inside stops here (not the old page, not the new one under it), it never takes the
/// keyboard, and accessibility sees nothing in it.
final class EngineSwitchCover: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
  override var acceptsFirstResponder: Bool { false }
  // Pointer action: none — the engine switch's cover swallows it
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — the engine switch's cover swallows it
  override func mouseUp(with event: NSEvent) {}
  // Pointer action: none — the engine switch's cover swallows it
  override func mouseDragged(with event: NSEvent) {}
  // Pointer action: none — the engine switch's cover swallows it
  override func rightMouseDown(with event: NSEvent) {}
  // Pointer action: none — the engine switch's cover swallows it
  override func rightMouseUp(with event: NSEvent) {}
  // Pointer action: none — the engine switch's cover swallows it
  override func otherMouseDown(with event: NSEvent) {}
  // Pointer action: none — the engine switch's cover swallows it
  override func otherMouseUp(with event: NSEvent) {}
  // Pointer action: none — the engine switch's cover swallows it
  override func scrollWheel(with event: NSEvent) {}
  // Pointer action: none — the engine switch's cover swallows it
  override func menu(for event: NSEvent) -> NSMenu? { nil }
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { [] }
  override func accessibilityHitTest(_ point: NSPoint) -> Any? { nil }
}

/// A held page's delegate (`TabRuntime.heldChromeMadeTabs`): it isn't anyone's page yet, so its asks get the safe
/// answers (`BrowserHandleDelegate`'s defaults); closing itself (`window.close()`, the extension's `tabs.remove`) lets it go.
@MainActor
private final class HeldChromeMadeTabDelegate: BrowserHandleDelegate {
  weak var runtime: TabRuntime?
  func browserDidRequestClose(_ browser: any BrowserHandle) { browser.close(force: true) }
  func browserDidClose(_ browser: any BrowserHandle) { runtime?.heldBrowserClosed(browser) }
  /// Its address (kept for a quit) is known once it loads, and changes as it goes.
  func browserDidUpdateState(_ browser: any BrowserHandle, changed: BrowserState.Fields) {
    if changed.contains(.url) { runtime?.heldChromeMadeTabsChanged?() }
  }
}

extension TabRuntime.DelegateProxy: PasskeyAutofillDelegate {
  func browser(_ browser: any BrowserHandle, offersPasskeys passkeys: [PasskeySuggestion], otherDevice: Bool) {
    guard let runtime, let tab = runtime.tab(for: browser) else { return }
    runtime.onPasskeyAutofill?(tab.id, passkeys, otherDevice)
  }

  func browserPasskeysEnded(_ browser: any BrowserHandle) {
    guard let runtime, let tab = runtime.tab(for: browser) else { return }
    runtime.onPasskeyAutofill?(tab.id, nil, false)
  }
}
