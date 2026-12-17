import AppKit
import DewCore

/// HTML (element / video) fullscreen presentation. The engine keeps its ghost and
/// host windows out of fullscreen and only reports `BrowserState.isFullscreen`; the shell presents it the way WebKit's
/// `WebCoreFullScreenWindow` does: the page moves to a window of its own that enters macOS full screen in its own
/// Space, named after the page (Mission Control, the Window menu). The browser window stays where it was and usable,
/// its pane showing a placeholder. Esc, ⌘W, leaving that window's full screen or closing the browser window call
/// `BrowserHandle.exitFullscreen()`; the page comes back to its pane and the window closes.
/// With the browser window in its own full screen already (a Space of its own), macOS takes a second window straight
/// back out of full screen there, which ended the page's: the same window then shows over the browser window, borderless
/// and edge to edge in that Space, and goes when the page leaves fullscreen or the browser window leaves its full screen.
/// A WebKit page's fullscreen is WebKit's own: it moves the web view into a window of its own in its own Space (no API
/// keeps it in place) and gives it back. The shell opens no window for it (the runtime marks the page as in a
/// fullscreen window, `BrowserState.isInOwnFullscreenWindow`), the pane keeps the page's view under the "Playing in full
/// screen" card, and ⌘W, ⌃⌘F and the Picture in Picture shortcut in WebKit's window act as in the shell's.
extension AppState {
  /// Displayed main-window pages that asked for HTML fullscreen and have no window for it yet (pop-out pages go full
  /// screen in their mini-window). Not while the page's last window is still on its way out, nor until the page has
  /// confirmed it left fullscreen: its exit is asynchronous, and it still says fullscreen for a moment after ⌘W, the
  /// green button or a closing browser window ended that window.
  var htmlFullscreenRequests: [BrowserTab] {
    [displayedPrimaryTab, displayedSecondaryTab].compactMap { $0 }.filter { tab in
      let live = tab.liveState
      return live.isFullscreen && !live.fullscreenExitPending && live.miniWindowID == nil && !live.inFullscreenWindow
        && !live.pendingDeletion && !htmlFullscreenWindows.contains { $0.tab === tab }
    }
  }

  /// The pages presented in a fullscreen window of this browser window.
  var htmlFullscreenTabs: [BrowserTab] { htmlFullscreenWindows.filter { !$0.state.isEnding }.map(\.tab) }

  /// What `updateHTMLFullscreen` follows: pages to present, and presented pages that left fullscreen (or went away).
  var htmlFullscreenChanges: [UUID] {
    htmlFullscreenRequests.map(\.id) + htmlFullscreenWindows.filter { !$0.state.isEnding && !$0.staysOpen }.map(\.tab.id)
      + displayedEngineFullscreenTabs.map(\.id)
  }

  /// Opens a window for each new request and ends the windows whose page left fullscreen.
  func updateHTMLFullscreen() {
    for controller in htmlFullscreenWindows where !controller.state.isEnding && !controller.staysOpen { controller.end() }
    for tab in htmlFullscreenRequests { presentHTMLFullscreenWindow(for: tab) }
    // The ones out of fullscreen (or gone) go; the shown ones come in.
    engineFullscreenTabIDs = engineFullscreenTabIDs.filter { runtime.anyTab(withID: $0)?.liveState.inEngineFullscreenWindow == true }
      .union(displayedEngineFullscreenTabs.map(\.id))
  }

  private func presentHTMLFullscreenWindow(for tab: BrowserTab) {
    guard let browser = runtime.browser(for: tab) else { return }
    // The window zooms into full screen from where the page was.
    let view = browser.view
    let pageFrame = view.window.map { $0.convertToScreen(view.convert(view.bounds, to: nil)) }
    let frame = pageFrame.flatMap { $0.width > 1 && $0.height > 1 ? $0 : nil } ?? mainWindow?.frame
      ?? NSRect(x: 0, y: 0, width: 960, height: 540)
    let controller = HTMLFullscreenWindowController(tab: tab, app: self, frame: frame) { [weak self] closed in
      guard let self else { return }
      self.htmlFullscreenWindows.removeAll { $0 === closed }
      self.syncEngineVisibility()
    }
    htmlFullscreenWindows.append(controller)
    tab.liveState.inFullscreenWindow = true
    syncEngineVisibility()
    controller.present()
  }

  /// The browser window leaves its full screen: pages shown over it in its Space leave fullscreen and their windows go
  /// at once (left behind, they would cover the desktop).
  func endHTMLFullscreenInWindowSpace() {
    for controller in htmlFullscreenWindows where controller.showsInWindowSpace && !controller.state.isEnding { controller.end() }
  }

  /// A modal opened (`CommandEnvironment.modalPresented`, as it opens: who opened it is known then) from a page's video
  /// shown over its browser window, with the keyboard there (Settings, the command bar: from the menu or a key): it shows
  /// in the browser window under the video, so that window's videos end for it (another page's beside it too, which
  /// would take the keyboard and cover it). Not a page's pop-up (its page's), ⌥⌘N's bar (a panel of its own), one in a
  /// mini-window, nor one an agent opened.
  func endVideosOverBrowserWindow(for modal: Modal, in modals: ModalCenter) {
    guard !modal.isPopup, !modal.isQuickSearch, !modals.showingInMiniWindow, !AgentInput.isActive, let key = NSApp.keyWindow,
          let owner = services.windows?.open.first(where: { window in
            window.htmlFullscreenWindows.contains { $0.window === key && $0.showsInWindowSpace && !$0.state.isEnding }
          })
    else { return }
    owner.endHTMLFullscreenInWindowSpace()
  }

  /// The browser window is closing (its views stop updating): the pages leave fullscreen and their windows close at
  /// once, without animating out of full screen (AppKit can ignore that toggle while the browser window closes). A
  /// page in the engine's own window leaves it the engine's way.
  func closeHTMLFullscreenWindows() {
    for controller in htmlFullscreenWindows { controller.end(animated: false) }
    for tab in engineFullscreenTabs { runtime.browser(for: tab)?.exitFullscreen() }
  }

  /// This window's pages that the engine's own fullscreen window shows (WebKit's: `BrowserState
  /// .isInOwnFullscreenWindow`), whether its panes still show them or went to other pages meanwhile. The shell presents
  /// nothing for them: the engine moves the page and gives it back.
  var engineFullscreenTabs: [BrowserTab] {
    let kept = engineFullscreenTabIDs.compactMap { runtime.anyTab(withID: $0) }.filter { $0.liveState.inEngineFullscreenWindow }
    return kept + displayedEngineFullscreenTabs.filter { tab in !kept.contains { $0 === tab } }
  }

  /// The ones its panes show now (the window takes them as its own: `engineFullscreenTabIDs`).
  private var displayedEngineFullscreenTabs: [BrowserTab] {
    [displayedPrimaryTab, displayedSecondaryTab].compactMap { $0 }.filter { $0.liveState.inEngineFullscreenWindow }
  }

  /// The page's video into Picture in Picture, or back (the shortcut, the command, the top bar's and the player card's
  /// buttons). From a page's full screen (its own window, in a Space of its own or over its browser window's; or its
  /// mini-window's), the page leaves full screen first and the video goes once that window is out of it: asked at once,
  /// the floating window came up in the Space being left, and went with it. The page's own exit-and-wait
  /// (`togglePictureInPicture` in the engine) only covers the page's side.
  func togglePictureInPicture(of tab: BrowserTab) {
    guard let browser = runtime.browser(for: tab) else { return }
    // Pressed again while the first press still waits on full screen: that one's undone, nothing toggles.
    if pictureInPictureAfterFullscreen?.tabID == tab.id {
      cancelPictureInPictureAfterFullscreen(for: tab)
      return
    }
    let live = tab.liveState
    if !live.isInPictureInPicture, tab.workspace?.isPrivate != true { Analytics.capture(.pictureInPictureUsed) }
    // Or a window still on its way out of full screen for the page (its mini-window, the page out of it already).
    guard !live.isInPictureInPicture, live.isFullscreen || live.inFullscreenWindow || Self.pageIsInFullScreenWindow(tab) else {
      browser.togglePictureInPicture()
      return
    }
    pictureInPictureAfterFullscreen?.task.cancel()
    browser.exitFullscreen()
    // For this page's document of the moment only: another document (a reload, a page away and back), its browser
    // replaced, the card's ✕ or PiP pressed again meanwhile: nothing opens.
    let document = live.documentGeneration, browserID = browser.id, request = UUID()
    let task = Task { @MainActor [weak self, weak tab] in
      // However it ends, this request no longer waits (a newer one keeps its place): the next press starts afresh.
      defer { if self?.pictureInPictureAfterFullscreen?.request == request { self?.pictureInPictureAfterFullscreen = nil } }
      let deadline = ContinuousClock.now + Self.fullscreenExitWait
      while ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(50))
        guard !Task.isCancelled, let tab, self?.isClosed == false else { return }
        if !tab.liveState.isFullscreen && !Self.pageIsInFullScreenWindow(tab) { break }
      }
      // The Space change ends a moment after the window says it left.
      try? await Task.sleep(for: .milliseconds(250))
      guard !Task.isCancelled, let tab, let self, !self.isClosed, !tab.liveState.isInPictureInPicture,
            tab.liveState.documentGeneration == document,
            let browser = self.runtime.browser(for: tab), browser.id == browserID else { return }
      browser.togglePictureInPicture()
    }
    pictureInPictureAfterFullscreen = (tab.id, request, task)
  }

  /// Picture in Picture asked from `tab`'s full screen, still waiting, isn't wanted any more (the player card's ✕).
  func cancelPictureInPictureAfterFullscreen(for tab: BrowserTab) {
    guard let pending = pictureInPictureAfterFullscreen, pending.tabID == tab.id else { return }
    pending.task.cancel()
    pictureInPictureAfterFullscreen = nil
  }

  /// How long Picture in Picture waits for a page to leave full screen before it's asked anyway.
  static let fullscreenExitWait: Duration = .seconds(4)

  /// A window still in macOS full screen shows the page: its full-screen video window (or the same window over its
  /// browser window's full screen), or its mini-window.
  static func pageIsInFullScreenWindow(_ tab: BrowserTab) -> Bool {
    // The engine's own (WebKit's), until it has given the page back.
    if tab.liveState.inEngineFullscreenWindow { return true }
    return NSApp.windows.contains { window in
      guard window.isVisible else { return false }
      if let fullscreen = window as? HTMLFullscreenWindow { return fullscreen.tabID == tab.id }
      // A mini-window in (or going into) full screen for the page, until it is out (macOS can drop the style's full
      // screen before the exit is over). One the person put in full screen stays there as the page leaves: no Space
      // change to wait for.
      guard window is MiniWindow, tab.liveState.miniWindowID != nil, let mini = window.windowController as? MiniWindowController
      else { return false }
      return mini.tab === tab && mini.fullScreenIsPages
    }
  }

  /// Fullscreen window of `window`'s page, if it is one (the keyboard snapshot treats it as a separate window).
  func htmlFullscreenTab(in window: NSWindow) -> BrowserTab? {
    htmlFullscreenWindows.first { $0.window === window && !$0.state.isEnding }?.tab
  }

  /// Esc exits HTML fullscreen (from the engine's key path; the command pipeline passes Esc through to the page).
  func handleHTMLFullscreenKey(_ event: NSEvent, from tab: BrowserTab?) -> Bool {
    guard event.type == .keyDown, event.keyCode == 53,
          event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
          let tab, tab.liveState.isFullscreen else { return false }
    runtime.browser(for: tab)?.exitFullscreen()
    return true
  }
}

/// What the fullscreen window's view follows.
@MainActor
@Observable
final class HTMLFullscreenWindowState {
  /// The page left fullscreen: the window is on its way out and no longer holds the page.
  var isEnding = false
}

/// The window a page's HTML fullscreen is presented in: black, the page edge to edge,
/// in macOS full screen in a Space of its own. Closed once it is back out of full screen. Over a browser window in its
/// own full screen, the window shows in that window's Space instead (`showsInWindowSpace`), closed as the page leaves.
@MainActor
final class HTMLFullscreenWindowController: NSWindowController, NSWindowDelegate {
  let tab: BrowserTab
  let state = HTMLFullscreenWindowState()
  /// Held until the window closes (`onClose` lets the browser window's state drop it).
  private let app: AppState
  private let onClose: (HTMLFullscreenWindowController) -> Void
  private enum Phase { case windowed, entering, fullScreen, exiting }
  private var phase = Phase.windowed
  /// Closing hands the keys back to the browser window (not when that window is the one closing).
  private var returnsKeyToBrowserWindow = true
  /// How long the window waits for a full-screen transition before it closes anyway.
  private static let transitionDeadline: Duration = .seconds(3)
  /// Shown over its browser window, in that window's full-screen Space (borderless, never in full screen of its own).
  private(set) var showsInWindowSpace = false
  /// What keeps it with its browser window while it shows there: that window's frame, and that window taking the
  /// keyboard or a sheet (`browserWindowChosen`).
  private var browserObservers: [NSObjectProtocol] = []

  init(tab: BrowserTab, app: AppState, frame: NSRect, onClose: @escaping (HTMLFullscreenWindowController) -> Void) {
    self.tab = tab
    self.app = app
    self.onClose = onClose
    let window = HTMLFullscreenWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                      backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.backgroundColor = .black
    window.isReleasedWhenClosed = false
    window.tabbingMode = .disallowed
    window.collectionBehavior = [.fullScreenPrimary]
    window.tabID = tab.id
    window.title = tab.titleForWindow
    // Unwrap first: `…?.handleWindowKeyEvent(event) ?? event` would turn a consumed key (nil) back into the event.
    window.keyEventFallback = { [weak services = app.services] event in
      guard let monitor = services?.commandSystem?.monitor else { return event }
      return monitor.handleWindowKeyEvent(event)
    }
    super.init(window: window)
    window.delegate = self
    window.contentView = Self.makeRootView(tab: tab, state: state, app: app, window: window)
    window.setFrame(frame, display: false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The page still belongs here: it is fullscreen, has its browser, and wasn't closed or popped out.
  var staysOpen: Bool {
    let live = tab.liveState
    return live.isFullscreen && live.hasBrowser && !live.pendingDeletion && live.miniWindowID == nil
  }

  func present() {
    guard !state.isEnding else { return }
    // The browser window is going into or out of its own full screen: which Space the video goes to is known once that
    // is done.
    if app.fullScreenTransitionUnderWay { return waitForBrowserTransition() }
    // Asked while macOS is still changing Space towards the browser window (it was brought forward from another
    // video's full-screen Space): the window would go full screen in the Space being left and macOS takes it straight
    // back out, which ends the page's fullscreen. It goes once that Space change is done (at most a second). Not from
    // another of its pages' videos over the browser window in its Space: no Space change comes from there.
    let fromVideoHere = app.htmlFullscreenWindows.contains { $0.showsInWindowSpace && $0.window === NSApp.keyWindow }
    if let main = app.mainWindow, main.isVisible, !main.isOnActiveSpace || (NSApp.keyWindow is HTMLFullscreenWindow && !fromVideoHere) {
      return waitForSpaceChange()
    }
    enterFullScreen()
  }

  /// Set while `present` waits for a Space change; `spaceWait` tells this wait's timer from an earlier wait's.
  private var spaceChangeObserver: NSObjectProtocol?
  private var spaceWait = 0
  private static let spaceChangeWait: Duration = .seconds(1)

  private func waitForSpaceChange() {
    stopWaitingForSpaceChange()
    spaceWait &+= 1
    let wait = spaceWait
    spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.spaceChanged(wait, timedOut: false) }
    }
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: Self.spaceChangeWait)
      self?.spaceChanged(wait, timedOut: true)
    }
  }

  /// A Space changed, or the wait is over. Another display's Space changing (or the browser window's Space not in front
  /// yet as it's announced) leaves the browser window's still to come: that is looked for again every 50 ms, to the
  /// wait's end.
  private func spaceChanged(_ wait: Int, timedOut: Bool) {
    guard wait == spaceWait, spaceChangeObserver != nil else { return }
    if !timedOut, let main = app.mainWindow, main.isVisible, !main.isOnActiveSpace {
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .milliseconds(50))
        self?.spaceChanged(wait, timedOut: false)
      }
      return
    }
    stopWaitingForSpaceChange()
    enterFullScreen()
  }

  private func stopWaitingForSpaceChange() {
    if let observer = spaceChangeObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    spaceChangeObserver = nil
  }

  /// Until the browser window's full-screen transition is over, then `present` again (a transition starting meanwhile,
  /// during a Space change, is waited for too). One still under way at the deadline, or given up as stalled meanwhile,
  /// ends the page's fullscreen rather than show the video in a Space that may be going.
  private func waitForBrowserTransition() {
    Task { @MainActor [weak self] in
      let deadline = ContinuousClock.now + Self.transitionDeadline
      while ContinuousClock.now < deadline {
        guard let self, !self.state.isEnding else { return }
        if !self.app.fullScreenTransitionUnderWay { return self.app.fullScreenTransitionStalled ? self.end() : self.present() }
        try? await Task.sleep(for: .milliseconds(50))
      }
      guard let self, !self.state.isEnding else { return }
      if self.app.fullScreenTransitionUnderWay || self.app.fullScreenTransitionStalled { self.end() } else { self.present() }
    }
  }

  private func enterFullScreen() {
    guard let window, !state.isEnding else { return }
    // The page left fullscreen (or went away) while this waited, before its window heard of it.
    guard staysOpen else { return end() }
    if app.fullScreenTransitionUnderWay { return waitForBrowserTransition() }
    if let main = app.mainWindow, main.isVisible, main.styleMask.contains(.fullScreen) { return showInWindowSpace(of: main) }
    window.makeKeyAndOrderFront(nil)
    window.toggleFullScreen(nil)
    if let browser = app.runtime.browser(for: tab) { app.runtime.focusPage(browser, in: window) }
    // AppKit can ignore the toggle without a word (a Space change under way), or start it and never finish: a window
    // not in full screen by the deadline ends rather than staying a plain window over the browser.
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: Self.transitionDeadline)
      guard let self, !self.state.isEnding, self.phase == .windowed || self.phase == .entering else { return }
      let stalled = self.phase == .entering
      self.end()
      if stalled { self.close() }
    }
  }

  /// The browser window is in its own full screen: macOS takes a second window there straight back out of full screen
  /// (`windowWillExitFullScreen` within the entry's first frames), which ended the page's. The window shows over the
  /// browser window instead, in its Space, without a full screen of its own: no Space change in or out.
  private func showInWindowSpace(of main: NSWindow) {
    guard let window else { return }
    // Its Space isn't the one in front (it didn't come forward in time): shown now, the window would cover another. Nor
    // over a sheet the browser window shows meanwhile.
    guard main.isOnActiveSpace, main.attachedSheet == nil else { return end() }
    showsInWindowSpace = true
    window.styleMask = [.borderless]
    window.collectionBehavior = [.fullScreenAuxiliary]
    window.hasShadow = false
    window.setFrame(main.frame, display: false)
    let center = NotificationCenter.default
    // Over the browser window's frame as it changes (a display's resolution, its Space moved to another display).
    for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.didChangeScreenNotification] {
      browserObservers.append(center.addObserver(forName: name, object: main, queue: .main) { [weak self, weak main] _ in
        MainActor.assumeIsolated {
          guard let self, let main, !self.state.isEnding, let window = self.window, window.frame != main.frame else { return }
          window.setFrame(main.frame, display: true)
        }
      })
    }
    browserObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: main, queue: .main) { [weak self] _ in
      // A turn later: a click on its title bar's green button makes it key just before it leaves full screen (which
      // ends this window by then).
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.browserWindowChosen() } }
    })
    // Before the sheet has the keyboard (this window may still have it, and the sheet can take it without the browser
    // window ever becoming key).
    browserObservers.append(center.addObserver(forName: NSWindow.willBeginSheetNotification, object: main, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.browserWindowChosen(evenIfKey: true) }
    })
    phase = .fullScreen
    window.makeKeyAndOrderFront(nil)
    focusPageWhenHere()
  }

  /// The browser window under the video was chosen over it: it took the keyboard (Settings, a link opened from another
  /// app, the Window menu, ⌘`) or a sheet. The page leaves fullscreen and shows in its pane, rather than cover what was
  /// asked for or play on unseen behind it; the browser window keeps the keyboard.
  private func browserWindowChosen(evenIfKey: Bool = false) {
    guard showsInWindowSpace, !state.isEnding, let window, window.isVisible, evenIfKey || !window.isKeyWindow,
          !app.fullScreenTransitionUnderWay else { return }
    end()
  }

  /// The page takes the keyboard here once its view is in this window (its host attaches it on its next update): asked
  /// before that, the engine gives it the keyboard in the browser window it is leaving, and keys typed here go nowhere.
  private func focusPageWhenHere() {
    (window?.contentView as? HTMLFullscreenRoot)?.onPageAttached = { [weak self] in self?.focusPageHere() }
    focusPageHere()
  }

  /// Not over a field of the page's own card that has the keyboard already (a sign-in, a prompt).
  private func focusPageHere() {
    guard showsInWindowSpace, !state.isEnding, let window, window.isKeyWindow, let browser = app.runtime.browser(for: tab),
          browser.view.window === window else { return }
    if let field = window.firstResponder as? NSText, !field.isDescendant(of: browser.view) { return }
    app.runtime.focusPage(browser, in: window)
  }

  /// The page goes back to its pane (leaving HTML fullscreen if it hasn't yet); the window leaves full screen (once
  /// entering it is done) and closes. `animated: false` closes it straight away.
  func end(animated: Bool = true) {
    if !animated { returnsKeyToBrowserWindow = false }
    guard !state.isEnding else {
      // Already on its way out (⌘W, Esc) when its browser window closes: no waiting for the animation any more.
      if !animated, window?.isVisible == true { close() }
      return
    }
    state.isEnding = true
    if tab.liveState.inFullscreenWindow { tab.liveState.inFullscreenWindow = false }
    if tab.liveState.isFullscreen {
      tab.liveState.fullscreenExitPending = true
      app.runtime.browser(for: tab)?.exitFullscreen()
    }
    app.syncEngineVisibility()
    switch phase {
    case .windowed: close()
    case _ where !animated: close()
    case _ where showsInWindowSpace: close()  // no full screen of its own to leave
    // Ended from the browser window (its placeholder, the page's tab closed) with the video in a Space you aren't
    // looking at: leaving full screen there would take you to that Space for the animation and back.
    case .fullScreen where window?.isOnActiveSpace == false: close()
    case .fullScreen:
      window?.toggleFullScreen(nil)
      closeAfterDeadline()
    case .entering, .exiting: closeAfterDeadline()  // windowDidEnterFullScreen / windowDidExitFullScreen go on from there.
    }
  }

  /// AppKit ignores a full-screen toggle it can't start (another window's transition or a Space change under way), and
  /// a transition can stall without its last notification: a window still there after the deadline closes without the
  /// animation.
  private func closeAfterDeadline() {
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: Self.transitionDeadline)
      guard let self, self.window?.isVisible == true else { return }
      self.close()
    }
  }

  /// The browser window takes the keys back when this one was in front; another of its pages' videos over it in its
  /// Space does, when there is one (the browser window would come up over that one).
  override func close() {
    if returnsKeyToBrowserWindow, window?.isKeyWindow == true, !app.isClosed, let main = app.mainWindow, main.isVisible {
      let other = app.htmlFullscreenWindows.first { $0 !== self && $0.showsInWindowSpace && !$0.state.isEnding && $0.window?.isVisible == true }
      if let other = other?.window { other.makeKeyAndOrderFront(nil) } else { main.makeKeyAndOrderFront(nil) }
    }
    super.close()
  }

  // MARK: NSWindowDelegate

  /// Over its browser window, the video having the keyboard makes that browser window the active one (Settings, the
  /// command bar and other commands go to it, under the video), as the browser window's own keyboard does
  /// (`MainWindowController.windowDidBecomeKey`): from another browser window on another display, a click on the video.
  func windowDidBecomeKey(_ notification: Notification) {
    if showsInWindowSpace, !state.isEnding, !app.isClosed { app.services.windows.activate(app) }
  }

  /// ⌘W and the close button (shown in full screen) take the page out of fullscreen; the window closes after.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    end()
    return false
  }

  func windowWillEnterFullScreen(_ notification: Notification) { phase = .entering }

  func windowDidEnterFullScreen(_ notification: Notification) {
    phase = .fullScreen
    if state.isEnding { window?.toggleFullScreen(nil) } else if let browser = app.runtime.browser(for: tab) {
      app.runtime.focusPage(browser, in: window)
    }
  }

  /// macOS wouldn't take the window to full screen: the page leaves HTML fullscreen and goes back to its pane rather
  /// than staying in a plain window.
  func windowDidFailToEnterFullScreen(_ window: NSWindow) {
    phase = .windowed
    if state.isEnding { close() } else { end() }
  }

  /// Leaving full screen (green button, ⌃⌘F, Esc in Mission Control) also takes the page out of HTML fullscreen.
  func windowWillExitFullScreen(_ notification: Notification) {
    phase = .exiting
    if !state.isEnding, tab.liveState.isFullscreen { app.runtime.browser(for: tab)?.exitFullscreen() }
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    phase = .windowed
    if state.isEnding { close() } else { end() }
  }

  func windowDidFailToExitFullScreen(_ window: NSWindow) {
    phase = .fullScreen
    if state.isEnding { close() } else { end(animated: false) }
  }

  func windowWillClose(_ notification: Notification) {
    stopWaitingForSpaceChange()
    browserObservers.forEach(NotificationCenter.default.removeObserver)
    browserObservers = []
    if !state.isEnding {
      state.isEnding = true
      if tab.liveState.inFullscreenWindow { tab.liveState.inFullscreenWindow = false }
    }
    onClose(self)
  }
}

final class HTMLFullscreenWindow: NSWindow {
  /// The page it presents.
  var tabID: UUID?
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  /// See `MainWindow.keyEventFallback`: ⌘W and the PiP shortcut (`KeyboardFocusSnapshot.Window.other`).
  var keyEventFallback: (@MainActor (NSEvent) -> NSEvent?)?

  // Its page learns it's on screen as the app's other windows tell theirs (`HostWindowShown`).
  private let shown = HostWindowShown.Teller()
  override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
    let wasVisible = isVisible
    super.order(place, relativeTo: otherWin)
    shown.ordered(self, wasVisible: wasVisible)
  }
  override func orderFrontRegardless() {
    let wasVisible = isVisible
    super.orderFrontRegardless()
    shown.ordered(self, wasVisible: wasVisible)
  }
  override func makeKeyAndOrderFront(_ sender: Any?) { shown.makingKey(self) { super.makeKeyAndOrderFront(sender) } }

  /// Shown over its browser window (borderless: no close button), ⌘W, ⇧⌘W and File › Close Window still ask it to close
  /// (`windowShouldClose` ends the page's fullscreen); AppKit's would only beep.
  override func performClose(_ sender: Any?) {
    guard !styleMask.contains(.titled) else { return super.performClose(sender) }
    if delegate?.windowShouldClose?(self) ?? true { close() }
  }

  /// Esc that reaches the window itself (the page doesn't have the keyboard) ends the page's fullscreen there too, as
  /// leaving a full screen of its own does.
  override func cancelOperation(_ sender: Any?) {
    guard !styleMask.contains(.titled) else { return super.cancelOperation(sender) }
    performClose(sender)
  }

  // Pointer action: none — keys only
  override func sendEvent(_ event: NSEvent) {
    switch PageCardsLayerView.filter(event, in: self) {
    case .drop: return
    case .resend(let first): return sendEvent(first)
    case .pass: break
    }
    PageCardsLayerView.linkFieldsBeforeTab(event, in: self)
    guard event.type == .keyDown || event.type == .keyUp, let fallback = keyEventFallback else { return super.sendEvent(event) }
    if let event = fallback(event) { super.sendEvent(event) }
  }
}

