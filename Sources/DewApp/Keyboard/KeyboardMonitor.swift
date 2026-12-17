import AppKit
import Carbon.HIToolbox
import DewCore

/// Builds `KeyboardFocusSnapshot`s from the live window/responder state. The shell configures how to recognize its
/// windows and web views; defaults cover the common cases.
@MainActor
final class KeyboardFocusResolver {
  /// The active browser window's (`CommandSystem.retarget(to:)`).
  var context: any CommandContext
  /// A Dew browser window (there can be several); nil until the shell sets it (every window counts).
  var isBrowserWindow: ((NSWindow) -> Bool)?
  /// Tab shown by a pop-out mini-window, if `window` is one.
  var miniWindowTabID: (NSWindow) -> UUID? = { _ in nil }
  /// The window the key being handled came from (the one its snapshot was taken for), while the pipeline handles it:
  /// the commands it runs take their mini-window from it (`AppState.miniWindowTabID`), not from whichever window is key
  /// by then.
  weak var keyEventWindow: NSWindow?
  /// Tab whose HTML5 fullscreen window this is (the PiP shortcut keeps working there).
  var htmlFullscreenTabID: (NSWindow) -> UUID? = { _ in nil }
  /// Web area of a responder (a view inside a browser's `BrowserHandle.view`). Defaults to the context's focus area.
  var webArea: (NSResponder) -> FocusArea? = { _ in nil }
  /// Responder is a DevTools view.
  var isDevTools: (NSResponder) -> Bool = { _ in false }
  /// Responder belongs to an extension popup hosted by Dew (docked in the right panel or centered).
  var isExtensionPopup: (NSResponder) -> Bool = { _ in false }
  /// Responder belongs to a page's popup modal (window.open), in the main window or a mini-window.
  var isPopupModal: (NSResponder) -> Bool = { _ in false }
  /// Engine browser whose view contains the responder — any page (main, split, pop-out, popup modal) or an extension
  /// popup. Its editable-focus state is the one that counts for this key (not the workspace's focused tab).
  var browserContaining: (NSResponder) -> (any BrowserHandle)? = { _ in nil }

  init(context: any CommandContext) { self.context = context }

  func snapshot(for window: NSWindow?) -> KeyboardFocusSnapshot {
    guard let window else { return KeyboardFocusSnapshot(window: .none, responder: .window) }
    let kind: KeyboardFocusSnapshot.Window
    let miniTabID = miniWindowTabID(window)
    if let tabID = miniTabID {
      kind = .miniWindow(tabID: tabID)
    } else if let fullscreenTabID = htmlFullscreenTabID(window) {
      // A page in its HTML fullscreen window behaves like the old separate fullscreen window: only ⌘W and the PiP
      // shortcut are handled; everything else goes to the page.
      kind = .other(htmlFullscreenTabID: fullscreenTabID)
    } else if isBrowserWindow?(window) ?? true {
      kind = .main
    } else {
      kind = .other(htmlFullscreenTabID: htmlFullscreenTabID(window))
    }
    let isMiniWindow = miniTabID != nil
    let responder = responder(in: window, isMiniWindow: isMiniWindow, isBrowserWindow: kind == .main)
    return KeyboardFocusSnapshot(window: kind, responder: responder,
                                 editableFocused: responder == .findField || editableFocused(in: window, isMiniWindow: isMiniWindow),
                                 isAskDewField: (window.firstResponder as? DewAgentFieldTextView)?.answersAskDewKeys == true,
                                 mediaFocused: mediaFocused(in: window, responder: responder))
  }

  /// The page holding the first responder has a video, audio or a player holding one focused (`BrowserState.isMediaFocused`),
  /// and the person's last click landed in that page (`lastClickedPage`): a player a page focuses by itself as it
  /// loads (YouTube's) doesn't take the plain keys from someone walking their pages with ↓.
  private func mediaFocused(in window: NSWindow, responder: KeyboardFocusSnapshot.Responder) -> Bool {
    guard case .webContent = responder, let firstResponder = window.firstResponder, firstResponder !== window,
          let browser = browserContaining(firstResponder), let clicked = lastClickedPage, clicked === browser,
          pageKeysClicked(browser) != false else { return false }
    return browser.state.isMediaFocused
  }

  /// The page's own record of that click (`TabLiveState.videoKeysClicked`, which a page switch clears); nil for a page
  /// that's no tab (a Peek, an extension popup), where the click alone counts.
  var pageKeysClicked: (any BrowserHandle) -> Bool? = { _ in nil }
  /// The click moved to another page, or an Esc took it back (`new` nil): the shell keeps `TabLiveState.videoKeysClicked`.
  var onClickedPageChanged: ((_ old: (any BrowserHandle)?, _ new: (any BrowserHandle)?) -> Void)?

  /// The page the person's last click (any button) landed in; nil after a click anywhere else in Dew (the sidebar, the
  /// top bar, another window) or an Esc that gave its video's keys back (`releaseMediaKeys`). Set before the click reaches
  /// the page (`KeyboardMonitor`'s mouse-down monitor).
  private(set) weak var lastClickedPage: (any BrowserHandle)?

  /// A mouse-down in `window` (before it's delivered): which page, if any, it lands in.
  func noteClick(_ event: NSEvent, in window: NSWindow?) {
    let old = lastClickedPage
    if let frame = window?.contentView?.superview, let hit = frame.hitTest(frame.convert(event.locationInWindow, from: nil)) {
      lastClickedPage = browserContaining(hit)
    } else {
      lastClickedPage = nil
    }
    if old != nil || lastClickedPage != nil { onClickedPageChanged?(old, lastClickedPage) }
  }

  /// Esc to a page whose video has the plain keys: they're Dew's again until the next click in it. Not while the page
  /// is in full screen, where Esc only takes it out of full screen and the video keeps them.
  func releaseMediaKeys() {
    guard let page = lastClickedPage, !page.state.isFullscreen else { return }
    lastClickedPage = nil
    onClickedPageChanged?(page, nil)
  }

  /// Editable focus of the browser holding the first responder; when no browser holds it, the focused tab's (window /
  /// native views, or right after focus moved to a page: the engine moves focus asynchronously). A mini-window's keys
  /// never reach the main window's page: nothing is being typed in unless its own page holds the keyboard (a field
  /// focused in the main window's page counted as typing there).
  private func editableFocused(in window: NSWindow, isMiniWindow: Bool) -> Bool {
    if let firstResponder = window.firstResponder, firstResponder !== window, let browser = browserContaining(firstResponder) {
      return browser.state.isEditableFocused
    }
    return isMiniWindow ? false : context.isEditableFocused
  }

  /// `view` is, or is inside, a `LockedWebView` whose page plays with single keys.
  static func takesKeys(_ view: NSView) -> Bool {
    var current: NSView? = view
    while let v = current {
      if let web = v as? LockedWebView { return web.takesKeys }
      current = v.superview
    }
    return false
  }

  private func responder(in window: NSWindow, isMiniWindow: Bool, isBrowserWindow: Bool) -> KeyboardFocusSnapshot.Responder {
    guard let firstResponder = window.firstResponder, firstResponder !== window else { return .window }
    if isDevTools(firstResponder) { return .devTools }
    if isExtensionPopup(firstResponder) { return .extensionPopup }
    if let area = webArea(firstResponder) { return .webContent(area) }
    // A mini-window's page: its only web content (`.primary`, as the pipeline treats it). A popup modal's page too, in
    // either window: typing in its fields is typing. So is the page of a window that isn't a browser window (Google
    // sign-in's): the main window's panes don't stand in for it, and its fields' ⌘Z is its own (`EditUndo`).
    if isMiniWindow || !isBrowserWindow, browserContaining(firstResponder) != nil { return .webContent(.primary) }
    if isPopupModal(firstResponder) { return .webContent(.primary) }
    if let textView = firstResponder as? NSTextView {
      let isCommandBar = CommandBarFieldRegistry.isCommandBarFieldEditor(textView)
      if !isCommandBar, FindFieldRegistry.isFindFieldEditor(textView) { return .findField }
      return .textField(isCommandBar: isCommandBar, isEmpty: textView.string.isEmpty)
    }
    if firstResponder is NSTextField { return .textField(isCommandBar: false, isEmpty: false) }
    // The main window's focus is about its own panes; a mini-window's other views are its chrome.
    if isMiniWindow { return .window }
    let area = context.focusedArea
    return area == .app ? .window : .webContent(area)
  }
}

/// Carries an `NSEvent` through `MainActor.assumeIsolated` (monitors are always called on the main thread).
private struct EventBox: @unchecked Sendable {
  let event: NSEvent?
  init(_ event: NSEvent?) { self.event = event }
}

/// Installs the NSEvent local monitors (keyDown, keyUp, flagsChanged) that feed the pipeline. Local monitors run for
/// events dequeued from the app's event queue — real input and `NSApp.postEvent(_:atStart:)` — before any view (and
/// before Chromium) sees them. Modifier state is always read from the event, never from hardware.
@MainActor
final class KeyboardMonitor {
  let pipeline: KeyEventPipeline
  let resolver: KeyboardFocusResolver
  var translator: SystemKeyTranslator?
  /// Counts events seen by the monitor (E2E self-test: prove posted events went through it).
  private(set) var observedKeyDowns = 0
  private var monitors: [Any] = []
  private var observers: [NSObjectProtocol] = []
  private var distributedObservers: [NSObjectProtocol] = []
  private var installGeneration: UInt64 = 0

  init(pipeline: KeyEventPipeline, resolver: KeyboardFocusResolver, translator: SystemKeyTranslator?) {
    self.pipeline = pipeline
    self.resolver = resolver
    self.translator = translator
    pipeline.releaseMediaKeys = { [weak resolver] in resolver?.releaseMediaKeys() }
  }

  /// A key typed right behind the pick in ⌥⌘N's bar (↩, then D at once): macOS addressed it to the bar, gone by the time
  /// it's read. It goes to the mini-window the pick opened, which has the keyboard now, rather than nowhere. Only to
  /// that mini-window while it has the keyboard: once it's closed (a
  /// second D), the key isn't another window's. Same timestamp: still the same key for the pipeline.
  static func readdressed(_ event: NSEvent) -> NSEvent {
    guard let window = event.window as? QuickSearchNSPanel, !window.isVisible, let key = window.handedOff, key.isKeyWindow,
          let characters = event.characters, let ignoring = event.charactersIgnoringModifiers else { return event }
    return NSEvent.keyEvent(with: event.type, location: event.locationInWindow, modifierFlags: event.modifierFlags,
                            timestamp: event.timestamp, windowNumber: key.windowNumber, context: nil, characters: characters,
                            charactersIgnoringModifiers: ignoring, isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event
  }

  func install() {
    guard monitors.isEmpty else { return }
    // Monitors run on the main thread; events are boxed to cross the (nominal) isolation boundary.
    if let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
      let box = EventBox(event)
      // `self?.keyDown(_:)` flattens to `NSEvent?`, so `?? event` would resurrect consumed events: unwrap self first.
      return MainActor.assumeIsolated { () -> EventBox in
        guard let self else { return box }
        return EventBox(self.keyDown(Self.readdressed(box.event!)))
      }.event
    }) { monitors.append(monitor) }
    if let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp, handler: { [weak self] event in
      let box = EventBox(event)
      return MainActor.assumeIsolated { () -> EventBox in
        guard let self else { return box }
        let event = Self.readdressed(box.event!)
        // Noted: `keyUpDispatched` runs after every key-up's dispatch, also one held here.
        if self.holdsAfterHeldKey(event) {
          self.noteHandled(event)
          return EventBox(nil)
        }
        return EventBox(self.keyUp(event))
      }.event
    }) { monitors.append(monitor) }
    if let monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
      let box = EventBox(event)
      MainActor.assumeIsolated { self?.flagsChanged(box.event!) }
      return event
    }) { monitors.append(monitor) }
    // Pointer action: none — notes which page a click lands in (a focused player there keeps the plain keys); the click
    // goes on as it was
    if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] event in
      let box = EventBox(event)
      MainActor.assumeIsolated {
        guard let self, let event = box.event else { return }
        self.resolver.noteClick(event, in: event.window)
      }
      return event
    }) { monitors.append(monitor) }

    let center = NotificationCenter.default
    observers.append(center.addObserver(forName: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.keyboardLayoutChanged() }
    })
    // The input source changed anywhere, also while another app was in front (the notification above comes only from
    // Dew's own text input). Each key checks again too (`followKeyboardLayout`). Register asynchronously so cold launch
    // avoids synchronous `distnoted` XPC before frame 0; guard with `installGeneration` against rapid uninstall/install.
    installGeneration &+= 1
    let gen = installGeneration
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.installGeneration == gen, !self.monitors.isEmpty, self.followsKeyboardLayout else { return }
        self.distributedObservers.append(DistributedNotificationCenter.default().addObserver(
          forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.keyboardLayoutChanged() }
        })
      }
    }
    observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.pipeline.env.recentPages.cancel() }
    })
    // Releasing focus resets override mode (a held fn/⌃ won't deliver its keyUp to us).
    observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.pipeline.env.recentPages.cancel()
        self?.pipeline.handleFlagsChanged([], timestamp: ProcessInfo.processInfo.systemUptime)
      }
    })
    CommandBarFieldRegistry.fieldTookKeyboard = { [weak self] session in self?.commandBarFieldTookKeyboard(session) }
    CommandBarFieldRegistry.fieldDidEdit = { [weak self] session in self?.commandBarFieldDidEdit(session) }
    CommandBarFieldRegistry.isCurrentSession = { [weak self] session in
      guard let session, let modals = self?.pipeline.env.modals else { return true }
      return modals.modal?.isLazySearch == true && modals.modalID == session
    }
    // `CommandEnvironment.init` already built shortcuts for `translator.currentLayoutID`; skip a duplicate rebuild.
    if translator?.currentLayoutID != pipeline.env.shortcuts.layoutID {
      keyboardLayoutChanged()
    }
  }

  /// Off once quit begins (`stopFollowingKeyboardLayout`).
  private var followsKeyboardLayout = true

  /// Quit began: the input source is no longer followed. A layout change macOS held back while Dew was hidden can be
  /// delivered when Dew comes back to the front after Chromium shut down; reading the layout then
  /// (`TISCopyCurrentKeyboardLayoutInputSource`) runs Chromium's pasteboard hook with no main-thread task runner left,
  /// a crash. Keys are still handled.
  func stopFollowingKeyboardLayout() {
    followsKeyboardLayout = false
    distributedObservers.forEach(DistributedNotificationCenter.default().removeObserver)
    distributedObservers = []
  }

  func uninstall() {
    installGeneration &+= 1
    pipeline.env.recentPages.cancel()
    monitors.forEach(NSEvent.removeMonitor)
    monitors = []
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    distributedObservers.forEach(DistributedNotificationCenter.default().removeObserver)
    distributedObservers = []
  }

  // MARK: Key events the local monitors never saw
  //
  // AppKit sometimes dispatches a key event without calling the local monitors. Measured (E2E probe, posted events)
  // in the second after the main window leaves full screen, e.g. after HTML fullscreen: a ⌘Q key-down then went
  // straight to the page as a key equivalent (no "Quitting Dew?"), or its key-up was missed and the ⌘Q hold timer
  // quit the app after a single tap. Such events are caught where they surface — the page's pre-dispatch (key-downs),
  // a Dew window (key-downs to native views), and after the app dispatched a key-up — and run through the pipeline
  // as if the monitor had seen them. Events the monitors handled are recognized by type + timestamp (a replacement
  // and a page's re-dispatch of an unhandled key-down keep the timestamp).

  private var recentlyHandled: [(type: NSEvent.EventType, timestamp: TimeInterval)] = []
  /// Key events handled through a fallback because the monitors missed them (diagnostics / E2E).
  private(set) var missedByMonitors = 0
  /// Chromium re-dispatches of keys the page already got, not dispatched again (`ChromiumKeyRedispatch`; E2E).
  private(set) var droppedRedispatches = 0
  /// Key-downs whose "page didn't handle it" second pass already ran (engine or re-dispatch path), and whether it
  /// consumed the key.
  private var secondPassDone: [(timestamp: TimeInterval, consumed: Bool)] = []
  /// Unhandled key-downs handed to the main menu (⌘C / ⌘V / … in pages; E2E).
  private(set) var menuKeyEquivalents = 0

  private func noteHandled(_ event: NSEvent) {
    recentlyHandled.append((event.type, event.timestamp))
    if recentlyHandled.count > 32 { recentlyHandled.removeFirst(recentlyHandled.count - 32) }
  }

  private func wasHandled(_ event: NSEvent) -> Bool {
    recentlyHandled.contains { $0.type == event.type && $0.timestamp == event.timestamp }
  }

  /// Chromium re-dispatching a key event the page already got (`ChromiumKeyRedispatch`). Call before the application
  /// dispatches a key event (`DewApplication.sendEvent`): true = drop it. The re-dispatch is how Chromium hands a key
  /// the page didn't handle back to the app, so a dropped key-down still gets what the re-dispatch was for:
  /// - the main menu: ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z in a page are Edit menu key equivalents (the renderer never handles them;
  ///   Chromium's own CommandDispatcher offers them to the menu the same way). While a field is being edited the menu
  ///   comes first, as in any text field (⌘Z undoes typing, not Dew's "undo last action");
  /// - Dew's "page didn't handle it" second pass (layer-behind / ⌘ shortcuts), unless the engine already ran it,
  ///   then the menu if the second pass left the key alone (old order).
  func dropsChromiumRedispatch(_ event: NSEvent) -> Bool {
    guard ChromiumKeyRedispatch.isRedispatch(type: event.type, eventWindow: event.window, keyWindow: NSApp.keyWindow,
                                              alreadyDelivered: wasHandled(event)) else { return false }
    droppedRedispatches += 1
    guard event.type == .keyDown else { return true }
    let window = NSApp.keyWindow ?? NSApp.mainWindow
    let snapshot = resolver.snapshot(for: window)
    let started = ProcessInfo.processInfo.systemUptime, modalBefore = pipeline.env.modals.modalID, outerKey = handlingKey
    handlingKey = event.timestamp
    defer { pageAnswered(event.timestamp) }
    defer { focusCommandBarIfPresented(since: modalBefore, by: event, handlerStarted: started) }
    defer { handlingKey = outerKey }
    if pageOpenerWasCancelled(event) {
      noteSecondPass(event, consumed: true)
      return true
    }
    if snapshot.editableFocused, performMenuKeyEquivalent(event) { return true }
    let consumed: Bool
    if let done = secondPassDone.first(where: { $0.timestamp == event.timestamp }) {
      consumed = done.consumed
    } else {
      consumed = handling(from: window) { pipeline.handleUnconsumedKeyDown(KeyEvent(event), snapshot: snapshot) }
      noteSecondPass(event, consumed: consumed)
    }
    if !consumed, !snapshot.editableFocused { _ = performMenuKeyEquivalent(event) }
    return true
  }

  /// Offers a re-dispatched ⌘ key-down to the main menu (Edit ▸ Copy, Paste, …; actions go to the first responder,
  /// the page's view).
  private func performMenuKeyEquivalent(_ event: NSEvent) -> Bool {
    guard event.modifierFlags.contains(.command) else { return false }
    MenuBarBuilder.offeringKeyEquivalent = true
    defer { MenuBarBuilder.offeringKeyEquivalent = false }
    guard NSApp.mainMenu?.performKeyEquivalent(with: menuEvent(event)) == true else { return false }
    menuKeyEquivalents += 1
    return true
  }

  /// A key a page under a modal of Dew's passed on (the centered extension popup, itself the window's modal): only the Edit
  /// menu's own items take it (⌘A, ⌘C, ⌘X, ⌘V, ⌘Z, ⇧⌘Z…), never its submenus (Find) or a Dew shortcut, which would act
  /// on the window behind the modal. The first pass for a key the monitors missed runs as for any page.
  func handleEditMenuKeyEvent(_ event: NSEvent, isPreDispatch: Bool) -> Bool {
    if isPreDispatch { return handleEngineKeyEvent(event, isPreDispatch: true) }
    guard event.type == .keyDown, event.modifierFlags.contains(.command),
          let edit = NSApp.mainMenu?.items.lazy.compactMap(\.submenu).first(where: { $0.title == "Edit" }) else { return false }
    let modifiers: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
    let flags = event.modifierFlags.intersection(modifiers)
    // What ⌘ types (`characters`: QWERTY's letters on Dvorak with QWERTY ⌘) as AppKit's own matching takes it, or the key's
    // letter.
    let keys = Set([event.characters, event.charactersIgnoringModifiers].compactMap { $0?.lowercased() })
    let ownItem = edit.items.contains { item in
      guard !item.hasSubmenu, !item.keyEquivalent.isEmpty else { return false }
      var mask = item.keyEquivalentModifierMask.intersection(modifiers)
      if item.keyEquivalent != item.keyEquivalent.lowercased() { mask.insert(.shift) }
      return mask == flags && keys.contains(item.keyEquivalent.lowercased())
    }
    guard ownItem else { return false }
    MenuBarBuilder.offeringKeyEquivalent = true
    defer { MenuBarBuilder.offeringKeyEquivalent = false }
    guard edit.performKeyEquivalent(with: event) else { return false }
    menuKeyEquivalents += 1
    return true
  }

  /// The event as the main menu should match it: ⌘ + a number-row key is ⌘ + its digit (`KeyEventPipeline.menuEvent`).
  private func menuEvent(_ event: NSEvent) -> NSEvent {
    guard event.type == .keyDown, let digitEvent = pipeline.menuEvent(KeyEvent(event)) else { return event }
    return digitEvent.nsEvent(type: .keyDown, windowNumber: event.windowNumber) ?? event
  }

  private func noteSecondPass(_ event: NSEvent, consumed: Bool) {
    secondPassDone.append((event.timestamp, consumed))
    if secondPassDone.count > 16 { secondPassDone.removeFirst(secondPassDone.count - 16) }
  }

  /// Runs `body` (the pipeline handling a key) with `window`, the key's, as the window its commands act from
  /// (`KeyboardFocusResolver.keyEventWindow`).
  private func handling<T>(from window: NSWindow?, _ body: () -> T) -> T {
    let outer = resolver.keyEventWindow
    resolver.keyEventWindow = window
    defer { resolver.keyEventWindow = outer }
    return body()
  }

  /// A key event reached a Dew window (native first responder). Returns the event to deliver (nil = consumed).
  func handleWindowKeyEvent(_ event: NSEvent) -> NSEvent? {
    // Also here: AppKit may route a re-dispatch retargeted to a Chrome window to the key (Dew) window.
    if dropsChromiumRedispatch(event) { return nil }
    guard event.type == .keyDown || event.type == .keyUp, !wasHandled(event) else { return event }
    missedByMonitors += 1
    return event.type == .keyDown ? keyDown(event) : keyUp(event)
  }

  /// The app finished dispatching a key-up (`DewApplication.sendEvent`): late pipeline pass for a missed one, so
  /// hold state (⌘Q, override key) is released.
  func keyUpDispatched(_ event: NSEvent) {
    guard event.type == .keyUp, !wasHandled(event) else { return }
    missedByMonitors += 1
    _ = keyUp(event)
  }

  /// Keys a list open over the page takes before anything else (address and card suggestions' ↑ ↓ ⏎ ⎋, the person's
  /// own presses): true = taken.
  var listKeys: (@MainActor (NSEvent) -> Bool)?
  /// ⌘W in a window that isn't Dew's (`KeyboardFocusSnapshot.Window.other`): it closes, unless the shell says otherwise.
  var closeKeyWindow: @MainActor (NSWindow) -> Void = { $0.performClose(nil) }

  private func keyDown(_ event: NSEvent) -> NSEvent? {
    if gameTakes(event) {
      noteHandled(event)
      if event.keyCode == KeyCode.escape, !event.isARepeat { handKeyboardBack(from: event.window ?? NSApp.keyWindow) }
      return event
    }
    if handleRecentPagesKey(event) { noteHandled(event); return nil }
    // Not while the command bar is up or a key waits on the page to open it: those keys are the bar's.
    if awaitingPage == nil, pipeline.env.modals.modal?.isLazySearch != true, listKeys?(event) == true {
      noteHandled(event)
      return nil
    }
    if holdsForCommandBar(event) { return nil }
    let started = ProcessInfo.processInfo.systemUptime, modalBefore = pipeline.env.modals.modalID
    observedKeyDowns += 1
    noteHandled(event)
    followKeyboardLayout()
    let window = event.window ?? NSApp.keyWindow
    let snapshot = resolver.snapshot(for: window)
    let outerKey = handlingKey
    handlingKey = event.timestamp
    let dispatch = handling(from: window) { pipeline.handleKeyDown(KeyEvent(event), snapshot: snapshot) }
    handlingKey = outerKey
    if pipeline.env.recentPages.isOpen {
      if event.modifierFlags.contains(.control) { scheduleRecentPagesReveal() }
      else { pipeline.env.commitRecentPage() }
    }
    focusCommandBarIfPresented(since: modalBefore, by: event, handlerStarted: started)
    switch dispatch {
    case .passThrough:
      // The game passes on every key with ⌘, ⌃ or ⌥ (a page would hand it back to Dew, `pageDidNotHandle`): Dew's second
      // pass runs it now ("Always the website" ⌘;), then the menus.
      if gameHasKeyboard(event) {
        if handling(from: window, { pipeline.handleUnconsumedKeyDown(KeyEvent(event), snapshot: snapshot) }) || performMenuKeyEquivalent(event) {
          return nil
        }
        return event
      }
      awaitPageIfOpensCommandBar(event, snapshot: snapshot)
      // A native view's key goes on to AppKit, which offers ⌘ keys to the main menu itself: there ⌘ + a number-row key
      // is its digit too. A page, DevTools or an extension popup (Chromium views) keeps the real event
      // (`performMenuKeyEquivalent` gives the menu the digit on a page's way back).
      switch snapshot.responder {
      case .window, .textField: return menuEvent(event)
      case .findField: return findFieldKeyDown(event, snapshot: snapshot, modalBefore: modalBefore, started: started)
      case .webContent, .devTools, .extensionPopup: return event
      }
    case .consume:
      return nil
    case .consumeAndCloseKeyWindow:
      if let window = event.window ?? NSApp.keyWindow { closeKeyWindow(window) }
      return nil
    }
  }

  /// A key the pipeline left to the find bar's field: Dew's ⌘ shortcuts the field doesn't use run, as a page's field
  /// passes them on (`KeyEventPipeline.handleFindFieldKeyDown`: ⌘W, ⌘T, ⌘L). The rest goes on to AppKit as for any field:
  /// the Edit and Find menus (⌘A, ⌘C, ⌘V, ⌘X, ⌘Z, ⌘G), then the field. Before, AppKit had all of them, and the menus have
  /// no ⌘W or ⌘T: the field dropped them. Dew asks before the menus, as for a key a page passes on while not typing: its
  /// shortcut is what the key means here, whatever a menu item happens to answer.
  private func findFieldKeyDown(_ event: NSEvent, snapshot: KeyboardFocusSnapshot, modalBefore: UUID, started: TimeInterval) -> NSEvent? {
    let key = KeyEvent(event)
    guard key.relevantModifiers.contains(.command) else { return menuEvent(event) }
    let outerKey = handlingKey
    handlingKey = event.timestamp
    defer { handlingKey = outerKey }
    defer { focusCommandBarIfPresented(since: modalBefore, by: event, handlerStarted: started) }
    return handling(from: event.window ?? NSApp.keyWindow, { pipeline.handleFindFieldKeyDown(key, snapshot: snapshot) }) ? nil : menuEvent(event)
  }

  // MARK: Opening the command bar by key

  /// How the last opening of the command bar by a key went (E2E, perf), on the clock of `NSEvent.timestamp` (system
  /// uptime).
  struct CommandBarOpening {
    let session: UUID
    /// The key that opened it (its event timestamp), and when its handler started: the monitor (pre-dispatch), the
    /// page handing it back (second pass) or the menu.
    let keyTimestamp: TimeInterval
    let handlerStarted: TimeInterval
    /// The field took the keyboard (in its key window), and whether before that handler returned.
    var focused: TimeInterval?
    var focusedInHandler = false
    /// The opening's work in that handler done: the command, the card's layout, the field's focus.
    var handlerReturned: TimeInterval?
    /// The first text typed into the field.
    var firstEdit: TimeInterval?
    /// How long the card's layout took in that handler (`layOutCommandBar`: the card, its rows and chips included).
    var layOutDuration: TimeInterval?
    /// The main run loop's first commit point (where Core Animation commits) once the card's field is in the window: a
    /// proxy for the card being on its way to the screen, not its display.
    var commitPoint: TimeInterval?
    /// Keys that waited for the page to answer, or for the field.
    var heldForPage = 0
    var heldForField = 0
  }

  private(set) var lastCommandBarOpening: CommandBarOpening?
  /// A key that opens the command bar lays the bar out and focuses its field before the key's handler returns (false:
  /// on the next layout pass, as before; E2E / perf comparison).
  var focusesCommandBarInHandler = true
  /// Lays out the command modal layer's hosting view now (`CommandSystem`).
  var layOutCommandBar: (() -> Void)?
  /// `ModalCenter.modalID` before each key-down being dispatched (`keyDownWillDispatch`) and when, innermost last.
  private var dispatching: [(modalID: UUID, started: TimeInterval, outerKey: TimeInterval?)] = []

  /// AppKit is dispatching a key-down (`DewApplication.sendEvent`): a menu key equivalent may open the command bar.
  func keyDownWillDispatch(_ event: NSEvent) {
    dispatching.append((pipeline.env.modals.modalID, ProcessInfo.processInfo.systemUptime, handlingKey))
    handlingKey = event.timestamp
  }

  func keyDownDispatched(_ event: NSEvent) {
    guard let before = dispatching.popLast() else { return }
    handlingKey = before.outerKey
    focusCommandBarIfPresented(since: before.modalID, by: event, handlerStarted: before.started)
  }

  /// A key just ran a command: if that presented the command bar, its card is laid out now and its field takes the
  /// keyboard before the key's handler returns, so the next key read from the queue already goes to the field. Without
  /// this, the bar was drawn on the next layout pass and the field focused itself after that: keys typed in between
  /// were lost (⌘T and typing at once gave "ttp://…"). Presentations that aren't a key's (a click)
  /// keep the field's own focusing.
  private func focusCommandBarIfPresented(since modalID: UUID, by event: NSEvent, handlerStarted: TimeInterval) {
    let modals = pipeline.env.modals
    // Once per presentation: a key the monitors missed runs `keyDown` inside the window's dispatch.
    guard modals.modal?.isLazySearch == true, modals.modalID != modalID, lastCommandBarOpening?.session != modals.modalID else { return }
    let session = modals.modalID
    lastCommandBarOpening = CommandBarOpening(session: session, keyTimestamp: event.timestamp, handlerStarted: handlerStarted)
    noteCommitPoint(session)
    if focusesCommandBarInHandler, focusedCommandBarID != session {
      let layOutStarted = ProcessInfo.processInfo.systemUptime
      layOutCommandBar?()
      lastCommandBarOpening?.layOutDuration = ProcessInfo.processInfo.systemUptime - layOutStarted
      if let field = CommandBarFieldRegistry.field, field.commandBarSession == session, let window = field.window,
         showsCommandBar(in: window), window.isKeyWindow {
        field.takeKeyboardFocus()
      }
      if focusedCommandBarID == session { lastCommandBarOpening?.focusedInHandler = true }
    }
    lastCommandBarOpening?.handlerReturned = ProcessInfo.processInfo.systemUptime
  }

  /// The first point where the main run loop commits Core Animation transactions (CA's own observer runs at order
  /// 2,000,000 on the same activities) with the session's field in its window.
  private func noteCommitPoint(_ session: UUID) {
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 2_000_001) { [weak self] observer, _ in
      MainActor.assumeIsolated {
        guard let self, self.lastCommandBarOpening?.session == session, self.lastCommandBarOpening?.commitPoint == nil,
              self.pipeline.env.modals.modal?.isLazySearch == true, self.pipeline.env.modals.modalID == session else {
          CFRunLoopObserverInvalidate(observer)
          return
        }
        guard let field = CommandBarFieldRegistry.field, field.commandBarSession == session, field.window != nil else { return }
        self.lastCommandBarOpening?.commitPoint = ProcessInfo.processInfo.systemUptime
        CFRunLoopObserverInvalidate(observer)
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
  }

  private func commandBarFieldDidEdit(_ session: UUID?) {
    guard let session, lastCommandBarOpening?.session == session, lastCommandBarOpening?.firstEdit == nil else { return }
    lastCommandBarOpening?.firstEdit = ProcessInfo.processInfo.systemUptime
  }

  // MARK: Keys typed while the command bar opens

  /// A key handed to the page that opens the command bar if the page passes on it (⌘T in Modern, ⌘L: layer-behind
  /// shortcuts, the page has them first), with the keys typed since, oldest first.
  private var awaitingPage: (timestamp: TimeInterval, windowNumber: Int, held: [NSEvent])?
  private let awaitingPageTimeout = DelayedAction()
  /// Keys that opened no bar after all (Esc while the page still had them, or a newer opening), by event timestamp: when
  /// the page passes on one, it runs nothing. The latest few.
  private var cancelledPageOpeners: [TimeInterval] = []
  /// Keys typed after the command bar was asked for but before its field had the keyboard, oldest first, with the
  /// presentation (`ModalCenter.modalID`) they were typed for.
  private var commandBarTypeAhead: (modalID: UUID, events: [NSEvent])?
  /// The presentation whose field has taken the keyboard.
  private var focusedCommandBarID: UUID?
  /// Keys held for the command bar, handed to its field, and dropped with a bar that didn't open (E2E diagnostics).
  private(set) var heldForCommandBar = 0
  private(set) var releasedForCommandBar = 0
  private(set) var droppedForCommandBar = 0

  /// The safety net for the keys the opening can't take yet: on a page the bar opens only once the page has passed on
  /// the key; and when its field couldn't take the keyboard with the key (`focusCommandBarIfPresented`) it focuses
  /// itself on the next layout pass. Typing keys that come meanwhile are held, then handed to the field in order (to
  /// the page as typed if it kept the shortcut). Esc while the page still has the key cancels the bar
  /// ⌘ / ⌃ shortcuts (but ⌘V) go on as usual, and so do auto-repeats and releases of keys that weren't
  /// held.
  private func holdsForCommandBar(_ event: NSEvent) -> Bool {
    // A bar showing that the awaited key didn't open (a click opened it, or a newer key): that key is out.
    if let awaiting = awaitingPage, pipeline.env.modals.modal?.isLazySearch == true, lastCommandBarOpening?.keyTimestamp != awaiting.timestamp {
      retireAwaitingPage()
    }
    if let awaiting = awaitingPage, awaiting.windowNumber == event.windowNumber, event.keyCode == KeyCode.escape, !event.isARepeat {
      retireAwaitingPage()
      return true
    }
    if event.isARepeat { return holdsAfterHeldKey(event) }
    let flags = event.modifierFlags.intersection([.command, .control, .option])
    let paste = flags == .command && event.commandKeyCharacter == "v"
    guard event.keyCode != KeyCode.escape, paste || flags.isDisjoint(with: [.command, .control]) else { return false }
    if awaitingPage?.windowNumber == event.windowNumber {
      awaitingPage?.held.append(event)
      heldForCommandBar += 1
      return true
    }
    let modals = pipeline.env.modals
    guard modals.modal?.isLazySearch == true, focusedCommandBarID != modals.modalID,
          let window = event.window ?? NSApp.keyWindow, showsCommandBar(in: window) else { return false }
    heldForCommandBar += 1
    if lastCommandBarOpening?.session == modals.modalID { lastCommandBarOpening?.heldForField += 1 }
    holdForCommandBar([event])
    return true
  }

  /// A held key's repeats and its release wait behind it: the field or the page gets them in order.
  private func holdsAfterHeldKey(_ event: NSEvent) -> Bool {
    func isDown(in held: [NSEvent]) -> Bool { held.last { $0.keyCode == event.keyCode }?.type == .keyDown }
    if let awaiting = awaitingPage, awaiting.windowNumber == event.windowNumber, isDown(in: awaiting.held) {
      awaitingPage?.held.append(event)
    } else if let typeAhead = commandBarTypeAhead, typeAhead.modalID == pipeline.env.modals.modalID, isDown(in: typeAhead.events) {
      commandBarTypeAhead?.events.append(event)
    } else {
      return false
    }
    heldForCommandBar += 1
    return true
  }

  /// `events` wait for the command bar's field: after the keys already waiting, or before them (typed earlier).
  private func holdForCommandBar(_ events: [NSEvent], first: Bool = false) {
    let modals = pipeline.env.modals
    var waiting = commandBarTypeAhead?.modalID == modals.modalID ? commandBarTypeAhead?.events ?? [] : []
    waiting.insert(contentsOf: events, at: first ? 0 : waiting.count)
    commandBarTypeAhead = (modals.modalID, waiting)
    // Already on screen, its own focus still queued: now.
    if focusesCommandBarInHandler, let field = CommandBarFieldRegistry.field, field.commandBarSession == modals.modalID,
       let window = field.window, showsCommandBar(in: window), window.isKeyWindow {
      field.takeKeyboardFocus()
    }
  }

  /// The command bar shows in a browser window (the active one), never in a mini-window (`Modal.canShowInMiniWindow`).
  /// A browser window, or the mini-window whose own page's address the bar edits (it shows there).
  private func showsCommandBar(in window: NSWindow) -> Bool {
    if let tabID = resolver.miniWindowTabID(window) { return pipeline.env.modals.showingInMiniWindowTabID == tabID }
    return resolver.isBrowserWindow?(window) ?? true
  }

  /// A key-down is going to the page: if the page passing on it opens the command bar, keys typed until it answers wait.
  private func awaitPageIfOpensCommandBar(_ event: NSEvent, snapshot: KeyboardFocusSnapshot) {
    guard awaitingPage == nil, snapshot.isWebContent,
          let command = pipeline.secondPassCommand(KeyEvent(event), snapshot: snapshot), pipeline.env.opensCommandBar(command) else { return }
    let timestamp = event.timestamp
    awaitingPage = (timestamp, event.windowNumber, [])
    // A page that keeps the key never says so: then the held keys go to it after a moment.
    awaitingPageTimeout.schedule(after: 0.5) { [weak self] in self?.pageAnswered(timestamp) }
  }

  /// The key whose handling is running (pre-dispatch, a second pass, a menu key equivalent): a bar presented meanwhile
  /// is that key's.
  private var handlingKey: TimeInterval?

  /// Lazy Search was presented (`CommandSystem`, from `CommandEnvironment.modalPresented`): unless the key still waiting
  /// for the page's answer opened it, that key opens nothing now (a click or another key replaced it), before its late
  /// answer can replace this bar.
  func commandBarPresented() {
    guard let awaiting = awaitingPage, handlingKey != awaiting.timestamp else { return }
    retireAwaitingPage()
  }

  /// The awaited key opens no bar after all (Esc, or a newer opening replaced it): the keys typed for that bar go with it.
  private func retireAwaitingPage() {
    guard let awaiting = awaitingPage else { return }
    awaitingPage = nil
    awaitingPageTimeout.cancel()
    cancelledPageOpeners.append(awaiting.timestamp)
    if cancelledPageOpeners.count > 8 { cancelledPageOpeners.removeFirst(cancelledPageOpeners.count - 8) }
    droppedForCommandBar += awaiting.held.count
  }

  /// The page passed on a key whose bar was canceled meanwhile: nothing runs.
  private func pageOpenerWasCancelled(_ event: NSEvent) -> Bool {
    guard let index = cancelledPageOpeners.firstIndex(of: event.timestamp) else { return false }
    cancelledPageOpeners.remove(at: index)
    return true
  }

  /// The page passed on a key (its second pass ran) or kept it (timeout): keys held meanwhile go to the command bar if
  /// that opened it, else on as typed.
  private func pageAnswered(_ timestamp: TimeInterval) {
    guard let awaiting = awaitingPage, awaiting.timestamp == timestamp else { return }
    awaitingPage = nil
    awaitingPageTimeout.cancel()
    let modals = pipeline.env.modals
    // The bar this key opened, not any other showing.
    let opened = modals.modal?.isLazySearch == true && lastCommandBarOpening?.session == modals.modalID
      && lastCommandBarOpening?.keyTimestamp == timestamp
    guard opened else { return repost(awaiting.held) }
    lastCommandBarOpening?.heldForPage = awaiting.held.count
    if focusedCommandBarID != modals.modalID {
      holdForCommandBar(awaiting.held, first: true)
    } else {
      releasedForCommandBar += awaiting.held.count
      repost(awaiting.held)
    }
  }

  /// The command bar's field took the keyboard: the held keys go to it, ahead of anything typed since (a held key left
  /// for a bar that has closed since is dropped: it would reach the page as a shortcut).
  private func commandBarFieldTookKeyboard(_ session: UUID?) {
    let modals = pipeline.env.modals
    let held = commandBarTypeAhead
    commandBarTypeAhead = nil
    guard modals.modal?.isLazySearch == true, session == nil || session == modals.modalID else { return }
    focusedCommandBarID = modals.modalID
    if lastCommandBarOpening?.session == modals.modalID, lastCommandBarOpening?.focused == nil {
      lastCommandBarOpening?.focused = ProcessInfo.processInfo.systemUptime
    }
    guard let held, held.modalID == modals.modalID else { return }
    releasedForCommandBar += held.events.count
    repost(held.events)
  }

  /// Back to the front of the event queue, in order: they come through the monitors again, now as typed.
  private func repost(_ events: [NSEvent]) {
    for event in events.reversed() { NSApp.postEvent(event, atStart: true) }
  }

  private func keyUp(_ event: NSEvent) -> NSEvent? {
    noteHandled(event)
    if gameTakes(event) { return event }
    let window = event.window ?? NSApp.keyWindow
    let snapshot = resolver.snapshot(for: window)
    switch handling(from: window, { pipeline.handleKeyUp(KeyEvent(event), snapshot: snapshot) }) {
    case .passThrough: return event
    case .consume, .consumeAndCloseKeyWindow: return nil
    }
  }

  /// Catch the Raccoon has the keyboard (a `LockedWebView` that takes keys): its plain keys (Space, arrows, P, M, Esc)
  /// are the game's, before any of Dew's single-key shortcuts (Space is Lazy Search on a page); Esc also hands the
  /// keyboard back to Dew (`handKeyboardBack`). ⇧ changes nothing: ⇧→ is still the light's (Dew's ⇧ single keys move
  /// pages between panes, which would end the game on a slip of the finger), and Esc gives them back. A key with ⌘, ⌃ or ⌥
  /// goes through Dew as on a page, so ⌘L, ⌘T and the rest still work while it's played.
  private func gameTakes(_ event: NSEvent) -> Bool {
    event.modifierFlags.intersection([.command, .control, .option]).isEmpty && gameHasKeyboard(event)
  }

  /// Esc on the game: the game gets the key and pauses itself,
  /// then the keyboard is the window's, so Dew's single keys work again. A click on the game takes it back.
  private func handKeyboardBack(from window: NSWindow?) {
    DispatchQueue.main.async { [weak window] in
      guard let window, let view = window.firstResponder as? NSView, let game = RaccoonGameWebView.game(containing: view) else { return }
      game.gaveKeyboardBack = true
      window.makeFirstResponder(nil)
    }
  }

  private func gameHasKeyboard(_ event: NSEvent) -> Bool {
    guard let view = (event.window ?? NSApp.keyWindow)?.firstResponder as? NSView else { return false }
    return KeyboardFocusResolver.takesKeys(view)
  }

  private func flagsChanged(_ event: NSEvent) {
    if pipeline.env.recentPages.isOpen && !event.modifierFlags.contains(.control) {
      pipeline.env.commitRecentPage()
    }
    pipeline.handleFlagsChanged(ShortcutModifiers(rawValue: event.modifierFlags.rawValue), timestamp: event.timestamp)
  }

  private func keyboardLayoutChanged() {
    guard followsKeyboardLayout else { return }
    translator?.invalidate()
    pipeline.env.shortcuts.setKeyboardLayout(pipeline.translator.currentLayoutID)
  }

  /// The layout table follows the input source even if no notification said it changed (a key-down is the moment it
  /// matters; the id lookup is one TIS call).
  private func followKeyboardLayout() {
    guard followsKeyboardLayout else { return }
    let id = pipeline.translator.currentLayoutID
    if id != pipeline.env.shortcuts.layoutID { pipeline.env.shortcuts.setKeyboardLayout(id) }
  }

  /// Engine path: `BrowserHandleDelegate.browser(_:handleKeyEvent:isPreDispatch:)`. Pre-dispatch events were already
  /// handled by the monitor (a key-down the monitors missed runs the pipeline now); unconsumed key-downs run the
  /// layer-behind second pass.
  func handleEngineKeyEvent(_ event: NSEvent, isPreDispatch: Bool) -> Bool {
    if isPreDispatch, event.type == .keyDown, !wasHandled(event) {
      missedByMonitors += 1
      return keyDown(event) == nil
    }
    guard !isPreDispatch, event.type == .keyDown else { return false }
    let started = ProcessInfo.processInfo.systemUptime, modalBefore = pipeline.env.modals.modalID, outerKey = handlingKey
    handlingKey = event.timestamp
    // In this order: the bar it opened takes the keyboard, then the keys held while the page decided go to it.
    defer { pageAnswered(event.timestamp) }
    defer { focusCommandBarIfPresented(since: modalBefore, by: event, handlerStarted: started) }
    defer { handlingKey = outerKey }
    if pageOpenerWasCancelled(event) {
      noteSecondPass(event, consumed: true)
      return true
    }
    let window = event.window ?? NSApp.keyWindow
    let snapshot = resolver.snapshot(for: window)
    // Chromium hands a key the page didn't handle to the menus by re-dispatching it through the Chromium window the
    // event arrived in (`UnhandledKeyboardEventHandler` → `NativeWidgetMacNSWindowHost::RedispatchKeyEvent`). A page
    // shown in a Dew window has no such window, so nothing re-dispatched it and ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z never reached
    // the Edit menu (X's post editor). Do what that re-dispatch would. Chromium windows (DevTools, Chrome's own)
    // still re-dispatch themselves.
    let chromiumRedispatches = event.window.map(ChromiumKeyRedispatch.isCommandDispatchingWindow) ?? false
    // A key docked DevTools passed on (the update of engine patch 0057 hands it over through its page), as Chrome takes one: a ⌘ key
    // goes to the menus (⌘C / ⌘V / ⌘X / ⌘A / ⌘Z to the Edit menu), then to Dew's shortcuts after a page (⌘L, ⌘T, ⌘W).
    // Any other key stays DevTools': no single-key shortcut runs from it.
    if snapshot.responder == .devTools {
      var consumed = false
      if !chromiumRedispatches, event.modifierFlags.contains(.command) {
        consumed = performMenuKeyEquivalent(event)
          || handling(from: window) { pipeline.handleUnconsumedKeyDown(KeyEvent(event), snapshot: snapshot) }
      }
      noteSecondPass(event, consumed: consumed)
      return consumed
    }
    if !chromiumRedispatches, snapshot.editableFocused, performMenuKeyEquivalent(event) {
      noteSecondPass(event, consumed: true)
      return true
    }
    var consumed = handling(from: window) { pipeline.handleUnconsumedKeyDown(KeyEvent(event), snapshot: snapshot) }
    if !consumed, !snapshot.editableFocused, #available(macOS 15.4, *),
       let sessionExt = (NSApp.delegate as? AppDelegate)?.services?.engine.underlying.extensions as? SessionExtensions,
       let app = (window?.windowController as? MainWindowController)?.app {
      let profile = app.focusedTab.flatMap { app.runtime.browser(for: $0)?.profile } ?? .shared
      consumed = sessionExt.performNonActionCommand(for: event, profile: profile)
    }
    if !consumed, !chromiumRedispatches, !snapshot.editableFocused { consumed = performMenuKeyEquivalent(event) }
    noteSecondPass(event, consumed: consumed)
    return consumed
  }
}
