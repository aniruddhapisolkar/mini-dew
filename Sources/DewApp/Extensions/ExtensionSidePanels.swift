import AppKit
import DewCore
import Observation

/// Extensions' side panels (`chrome.sidePanel`) in Dew's right panel. Chrome shows an extension's
/// side panel in its window's side panel column; Dew's pages are Chrome windows it never shows, so the engine hands
/// every request to the app (Chromium patch 0014) and the panel page is a browser of its own here, like a docked popup.
///
/// As Chrome does: a page's own panel (options for that page, `sidePanel.setOptions({tabId})`, e.g. Claude) shows only
/// while that page is in front and stays alive behind it; an extension's default panel stays as the page in front
/// changes, on pages that have it. While one shows it has the right panel; a page without a panel gives the right panel
/// back what it showed before (`RightPanelState.showExtensionSidePanel`). One panel shows at a time.
@MainActor
@Observable
final class ExtensionSidePanels {
  @MainActor
  final class Session {
    let extensionID: String
    var url: URL
    let isPageSpecific: Bool
    /// The page a page's own panel belongs to (or the page a default panel was opened on).
    weak var page: (any BrowserHandle)?
    let pageID: BrowserID
    let handle: any BrowserHandle
    var delegate: SidePanelPageDelegate?
    /// The extension heard `sidePanel.onOpened` (it hears `onClosed` when the panel closes).
    var announced = false

    init(extensionID: String, url: URL, isPageSpecific: Bool, page: any BrowserHandle, handle: any BrowserHandle) {
      self.extensionID = extensionID
      self.url = url
      self.isPageSpecific = isPageSpecific
      self.page = page
      self.pageID = page.id
      self.handle = handle
    }
  }

  @ObservationIgnored weak var system: ExtensionsSystem?
  /// The panel in the right panel now.
  private(set) var shown: Session?
  /// Pages' own panels, by page (one per page, as Chrome keeps one per tab).
  @ObservationIgnored private var pagePanels: [BrowserID: Session] = [:]
  /// The extension's default panel (Chrome keeps one per window; Dew one for the app, shown in the active window).
  @ObservationIgnored private var windowPanel: Session?
  /// Panels being created, by extension and page (a second request meanwhile is the same panel), and whether a toggle
  /// closed it before it was there.
  @ObservationIgnored private var opening: [String: Bool] = [:]

  /// Puts the extension's side panel in the active window's right panel, or (nil) gives the right panel back. Unset: the
  /// shell can't show side panels, and requests are ignored.
  @ObservationIgnored var showInRightPanel: ((_ extensionID: String?) -> Void)?

  private var controller: (any ExtensionsController)? { system?.controller }

  /// The shown panel's browser when `responder` is (inside) its web view: typing there is typing.
  func browser(containing responder: NSResponder) -> (any BrowserHandle)? {
    guard let handle = shown?.handle, var view = responder as? NSView else { return nil }
    while true {
      if view === handle.view { return handle }
      guard let parent = view.superview else { return nil }
      view = parent
    }
  }

  /// Panels still being made (the specs wait on it).
  var isMakingPanels: Bool { !opening.isEmpty }

  /// The panel for `extensionID` in the right panel (the view shows it while it's `shown`).
  func shownSession(_ extensionID: String) -> Session? { shown?.extensionID == extensionID ? shown : nil }

  // MARK: Requests

  /// A click on the extension's action: true when it toggles its side panel there (`openPanelOnActionClick`), done.
  func toggleOnAction(_ extensionID: String, tab: any BrowserHandle) -> Bool {
    guard let controller, controller.supportsSidePanels, showInRightPanel != nil,
          controller.sidePanelOpensOnAction(extensionID, for: tab) else { return false }
    handle(ExtensionSidePanelRequest(kind: .toggle, extensionID: extensionID, tab: tab, scope: .fromOptions))
    return true
  }

  /// The engine's request (Chrome already checked the user gesture for `sidePanel.open()`).
  func handle(_ request: ExtensionSidePanelRequest) {
    guard let controller, showInRightPanel != nil else { return }
    let id = request.extensionID
    let tab = request.tab
    switch request.kind {
    case .close:
      if request.scope != .window, let session = pagePanels[tab.id], session.extensionID == id {
        // The panel showing: Chrome closes its side panel (the window's panel of the extension with it). Behind its page:
        // that page's panel only.
        if shown === session { closeSidePanel() } else { close(session) }
      } else if request.scope != .page, let session = windowPanel, session.extensionID == id {
        close(session)
      }
      refresh()
    case .toggle:
      if let session = shown, session.extensionID == id, session.pageID == tab.id || !session.isPageSpecific {
        closeSidePanel()
        return
      }
      // A second click while it's being made: it closes as soon as it's there.
      let keys = [Self.openingKey(id, page: tab.id), Self.openingKey(id, page: nil)].filter { opening[$0] != nil }
      if !keys.isEmpty {
        for key in keys { opening[key]?.toggle() }
        return
      }
      open(id, for: tab, options: controller.sidePanel(id, for: tab), focus: true)
    case .open:
      // Chrome only asks for a page the extension may run on.
      guard var options = controller.sidePanel(id, for: tab), options.isAllowedHere else { return }
      // Chrome opens the window's panel for `sidePanel.open({windowId})` even on a page with its own options.
      if request.scope == .window, options.isPageSpecific { options.isPageSpecific = false }
      open(id, for: tab, options: options, focus: true)
    }
  }

  private func open(_ id: String, for tab: any BrowserHandle, options: ExtensionSidePanelOptions?, focus: Bool) {
    guard let options, let controller else { return }
    let existing = options.isPageSpecific ? pagePanels[tab.id] : windowPanel
    // Not on a private page the extension may not run on yet: a new panel there replaces it, which allows the extension
    // (the open one would only stay hidden on that page).
    if let existing, existing.extensionID == id, options.isAllowedHere {
      if existing.url != options.url {
        existing.url = options.url
        existing.handle.load(options.url)
      }
      refresh()
      if focus, shown === existing { existing.handle.focusContent() }
      return
    }
    let key = Self.openingKey(id, page: options.isPageSpecific ? tab.id : nil)
    guard opening[key] == nil else { return }
    opening[key] = false
    Task { [weak self] in
      let handle = try? await controller.openSidePanel(id, url: options.url, for: tab)
      guard let self else {
        handle?.close(force: true)
        return
      }
      let closedMeanwhile = self.opening.removeValue(forKey: key) == true
      if closedMeanwhile, !options.isPageSpecific, let old = self.windowPanel, old.extensionID == id {
        // The side panel was closed meanwhile: the default panel this one was to replace goes with it, made or not.
        self.close(old)
      }
      guard let handle else {
        // Not made: a default panel it was to replace shows again where it may.
        self.refresh()
        return
      }
      if closedMeanwhile {
        handle.close(force: true)
        self.refresh()
        return
      }
      let session = Session(extensionID: id, url: options.url, isPageSpecific: options.isPageSpecific, page: tab, handle: handle)
      let delegate = SidePanelPageDelegate(panels: self, session: session)
      handle.delegate = delegate
      session.delegate = delegate
      // The page's (or window's) panel of another extension goes, as in Chrome (one per tab, one per window).
      if options.isPageSpecific {
        if let old = self.pagePanels[tab.id] { self.close(old) }
        self.pagePanels[tab.id] = session
      } else {
        if let old = self.windowPanel { self.close(old) }
        self.windowPanel = session
      }
      self.refresh()
      if focus, self.shown === session {
        Task { @MainActor in
          try? await Task.sleep(nanoseconds: 100_000_000)  // once its view is in the right panel
          if self.shown === session { session.handle.focusContent() }
        }
      }
    }
  }

  private static func openingKey(_ id: String, page: BrowserID?) -> String {
    "\(id) \(page.map { "\($0.rawValue)" } ?? "window")"
  }

  /// Closes the panel: its page goes, and the extension hears `sidePanel.onClosed`.
  func close(_ session: Session) {
    if pagePanels[session.pageID] === session { pagePanels[session.pageID] = nil }
    if windowPanel === session { windowPanel = nil }
    if shown === session { shown = nil }
    if session.announced, let page = session.page {
      controller?.sidePanelDidChange(session.extensionID, url: session.url, for: page, isPageSpecific: session.isPageSpecific,
                                     opened: false)
    }
    session.handle.delegate = nil
    if let system { system.closeExtensionPage(session.handle) } else { session.handle.close(force: true) }
  }

  // MARK: Following the page in front

  /// A new default panel of the same extension is being made to replace the default panel (a click on a private page it
  /// wasn't allowed on): the old one stays hidden meanwhile. Allowing the extension there is part of making the new one,
  /// and would otherwise show the old one on that page until the new one is there.
  private var windowPanelBeingReplaced: Bool {
    guard let session = windowPanel else { return false }
    return opening[Self.openingKey(session.extensionID, page: nil)] != nil
  }

  /// The panel for the page in front: its own, else the default panel when the page has it, else none.
  func refresh() {
    for (id, session) in pagePanels where session.page == nil { pagePanels[id] = nil; close(session) }
    guard let page = system?.activeBrowser() else {
      // The page in front has no browser yet (just made): the default panel stays, a page's own goes; looked at again
      // shortly, once it has one.
      show(shown === windowPanel && !windowPanelBeingReplaced ? shown : nil)
      if windowPanel != nil || !pagePanels.isEmpty { retryRefresh() }
      return
    }
    var candidate = pagePanels[page.id]
    if candidate == nil, windowPanelBeingReplaced {
      // The new default panel shows once made (`open`).
      show(nil)
      return
    }
    if candidate == nil, let session = windowPanel, let lookup = controller?.sidePanelLookup(session.extensionID, for: page) {
      let options: ExtensionSidePanelOptions
      switch lookup {
      case .panel(let found) where found.isAllowedHere: options = found
      case .panel, .none:
        // None here, or a private page the extension may not run on: the default panel doesn't follow there.
        show(nil)
        return
      case .unknown:
        // A page just made isn't in Chromium yet: looked at again shortly.
        show(nil)
        retryRefresh()
        return
      }
      if !options.isPageSpecific {
        if options.url != session.url {
          session.url = options.url
          session.handle.load(options.url)
        }
        candidate = session
      } else {
        // The extension's panel is open and this page has its own options: Chrome shows the page's own panel here (one
        // key for both, the tab's entry first). It shows once made.
        open(session.extensionID, for: page, options: options, focus: false)
      }
    }
    show(candidate)
  }

  @ObservationIgnored private var retry: Task<Void, Never>?
  @ObservationIgnored private var retries = 0

  private func retryRefresh() {
    guard retry == nil, retries < 40 else { return }
    retries += 1
    retry = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 250_000_000)
      self?.retry = nil
      self?.refresh()
    }
  }

  private func show(_ session: Session?) {
    if session !== shown {
      shown?.handle.setVisible(false)
      shown = session
    }
    // The right panel follows: the active window's (the shell does nothing when it already shows it there).
    showInRightPanel?(session?.extensionID)
    guard let session, !session.announced, let page = session.page else { return }
    session.announced = true
    controller?.sidePanelDidChange(session.extensionID, url: session.url, for: page, isPageSpecific: session.isPageSpecific,
                                   opened: true)
  }

  /// The page in front changed (or the workspace).
  func activePageDidChange() {
    retries = 0
    refresh()
  }

  /// Whether an extension side panel will be shown on `targetTab` after switching to its workspace, matching
  /// `refresh()`. When `afterPairTakesPanel` is true and an extension is currently showing (`shown != nil`),
  /// `followPair` runs `closeSidePanel()` first (closing `shown` and `windowPanel`, while leaving other pages'
  /// `pagePanels` intact).
  func panelStays(on targetTab: BrowserTab?, runtime: TabRuntime, afterPairTakesPanel: Bool = false) -> Bool {
    let active = shown
    let pairClosesActive = afterPairTakesPanel && active != nil
    guard let page = targetTab, let browser = runtime.browser(for: page) else {
      return !pairClosesActive && windowPanel != nil && !windowPanelBeingReplaced && active === windowPanel
    }
    if let pageSession = pagePanels[browser.id], !(pairClosesActive && pageSession === active) { return true }
    if pairClosesActive || windowPanelBeingReplaced { return false }
    guard let session = windowPanel, let lookup = controller?.sidePanelLookup(session.extensionID, for: browser) else {
      return false
    }
    if case .panel(let found) = lookup, found.isAllowedHere { return true }
    return false
  }

  /// The user closed the right panel, or put another side view in it, over `extensionID`'s panel: the side panel closes.
  func rightPanelLeft(_ extensionID: String) {
    guard let session = shown, session.extensionID == extensionID else { return }
    closeSidePanel()
  }

  /// Closes the side panel, as closing the right panel does; the specs use it.
  func closeShown() { closeSidePanel() }

  /// What closing Chrome's side panel does: the panel showing goes, and the window's (default) panel with it, so none
  /// comes back on the next page; pages' own panels behind their pages stay. Panels still being made close as soon as
  /// they're there, as on a second click.
  func closeSidePanel() {
    for key in opening.keys { opening[key] = true }
    if let session = shown { close(session) }
    if let session = windowPanel { close(session) }
    refresh()
  }

  /// Installed or enabled extensions changed: panels of extensions no longer there go.
  func extensionsDidChange() {
    guard let system else { return }
    let sessions = Array(pagePanels.values) + [windowPanel].compactMap { $0 }
    for session in sessions where system.model.info(session.extensionID)?.isEnabled != true { close(session) }
    refresh()
  }

  /// `sidePanel.setOptions()`: a panel disabled for its page closes, a new path loads.
  func optionsDidChange(_ extensionID: String, tab: (any BrowserHandle)?) {
    guard let controller else { return }
    let sessions = Array(pagePanels.values) + [windowPanel].compactMap { $0 }
    for session in sessions where session.extensionID == extensionID {
      guard let page = session.page else { continue }
      if session.isPageSpecific {
        guard tab == nil || tab?.id == session.pageID else { continue }
        guard let options = controller.sidePanel(extensionID, for: page), options.isPageSpecific else {
          close(session)
          continue
        }
        if options.url != session.url {
          session.url = options.url
          session.handle.load(options.url)
        }
      } else if tab == nil, controller.sidePanel(extensionID, for: page) == nil {
        close(session)
      }
    }
    refresh()
  }

}

/// A side panel page's lifecycle: `window.close()` closes it, links open as Dew pages.
@MainActor
final class SidePanelPageDelegate: BrowserHandleDelegate {
  weak var panels: ExtensionSidePanels?
  weak var session: ExtensionSidePanels.Session?

  init(panels: ExtensionSidePanels, session: ExtensionSidePanels.Session) {
    self.panels = panels
    self.session = session
  }

  func browserDidRequestClose(_ browser: any BrowserHandle) {
    guard let panels, let session else { return }
    panels.close(session)
    panels.refresh()
  }

  func browserDidClose(_ browser: any BrowserHandle) {
    guard let panels, let session, session.handle === browser else { return }
    panels.close(session)
    panels.refresh()
  }

  /// The panel's keys go to Dew as a page's do, its fields' ⌘A / ⌘C / ⌘X / ⌘V / ⌘Z / ⇧⌘Z to the Edit menu (the popup's
  /// `ExtensionPopupDelegate`).
  func browser(_ browser: any BrowserHandle, handleKeyEvent event: NSEvent, isPreDispatch: Bool) -> Bool {
    panels?.system?.commands.handleEngineKeyEvent(event, isPreDispatch: isPreDispatch) ?? false
  }

  /// The camera or microphone: Dew's card on the page the panel is beside (the page in front, or the panel's own page).
  func browser(_ browser: any BrowserHandle, requestsMediaCapture request: any MediaCaptureRequest) {
    guard let system = panels?.system else { request.respond(allowed: [], remember: false); return }
    system.askMediaCapture(request, browser, system.activeBrowser() ?? session?.page)
  }

  func browser(_ browser: any BrowserHandle, willOpen url: URL?, disposition: OpenDisposition, features: PopupFeatures,
               userGesture: Bool) -> OpenDecision {
    // A link from the panel opens as a Dew page; the panel stays (Chrome opens it in a tab beside).
    guard let url, let system = panels?.system else { return .block }
    system.context.createTab(url: url, options: TabOpenOptions())
    return .handled
  }
}
