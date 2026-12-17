import AppKit
import DewCore

/// A browser window (AppKit-owned): hidden title bar, custom traffic lights (native ones only in
/// full screen), transparent/opaque=false for focus-mode glass, min 700×400, frame + full-screen persistence, Esc never
/// leaves full screen. One per `AppState`; more of them share the session (`BrowserWindows`).
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
  let app: AppState
  /// The toast stack's layer, beside the root hosting view (`ToastLayer`); nil with `DEW_TOASTS_IN_ROOT=1` (and in the
  /// app, whose layer is in its root: `makeToastLayer`).
  private var toastLayer: ToastHostingView?
  /// The command modals' layer with the inactive window's dim, beside the root hosting view under the toasts' layer
  /// (`CommandLayer`); nil with `DEW_COMMAND_LAYER_IN_ROOT=1` (and in the app, whose layer is in its root:
  /// `makeCommandLayer`).
  private var commandLayer: NSView?
  /// Peek, the pages' questions and pop-ups, beside the root hosting view under the command layer (`ModalLayer.install`);
  /// nil with `DEW_PEEK_IN_ROOT=1` (and in the app, whose layer is in its root: `makeModalLayer`).
  private(set) var modalLayer: NSView?
  /// The needs-you cards at the top right (`NeedsYouCornerLayer`), beside the root hosting view above the modal layer and
  /// under the command layer; made on demand when the window first has a card. In the AppKit app it is a view of its root
  /// (`NeedsYouLayer`), as its other layers are.
  private var cornerLayer: NSView?
  /// Makes the corner layer (set by `makeRootView`).
  static var makeCornerLayer: (@MainActor (_ root: NSView, _ anchor: NSView?, _ app: AppState) -> NSView?)?
  private var raccoonLayer: RaccoonLayerView?
  /// Lightweight AppKit inactive-window dim used while `CommandLayer` is deferred, so background launches or focus loss
  /// don't instantiate unused `NSHostingView` trees (`AG::Graph` + RenderBox surfaces) just to draw a 12% gray veil.
  /// Removed once `ensureCommandLayer()` mounts `CommandLayer` (which draws `WindowDimInCommandLayer` above modals & Peek).
  private var inactiveDimView: InactiveWindowDimView?
  /// Reclaims `toastLayer` after 5 s of empty idle so transient toasts (e.g. "Marked as done" during tab-close bursts)
  /// don't keep an idle overlay view and its layers for good.
  private var toastTeardownWork: DispatchWorkItem?
  private var deferOverlays = false
  /// The active window's frame and full screen: where the next launch's first window opens (the other windows are in
  /// `BrowserWindows.savedWindowsKey`).
  static let frameKey = "mainWindowFrame"
  static let fullScreenKey = "mainWindowInitialFullScreen"
  /// The window's frame out of full screen (a new window cascades from it; saved for the next launch).
  private(set) var windowedFrame: NSRect = .zero

  /// While signed out the window is the sign-in card (`SignInModalView`), and it stays the
  /// card through the setup after sign-in (`SetupView`): `Metrics.signInWindowSize`, centered, not resizable, with the
  /// system's stoplights. Signed in and set up, it goes back to `frame` (and full screen) for the browser.
  private struct SignInCard {
    /// Where the window goes once signed in and set up.
    var frame: NSRect
    var fullScreen: Bool
  }
  private var signInCard: SignInCard?
  /// Signed out in full screen: the card shows once the window is out of it.
  private var leavingFullScreenForSignIn = false
  /// Where an animated `place(_:animated:)` is taking the window; a card shown on the way goes back there, not to the
  /// frame it was passing through (still about the card's size right after the card went away).
  private var movingTo: NSRect?
  /// The window is the sign-in (or setup) card.
  var showsSignInCard: Bool { signInCard != nil }

  /// Computes the restored frame for `saved` (or main screen fallback) without creating a window.
  static func initialWindowFrame(saved: NSRect?) -> NSRect {
    if let saved {
      return WindowPlacement.restoredFrame(saved, displays: NSScreen.screens.map(\.visibleFrame),
                                           fallback: NSScreen.main?.visibleFrame,
                                           minSize: Metrics.windowMinSize)
    }
    if let screen = NSScreen.main { return screen.visibleFrame }
    return NSRect(x: 0, y: 0, width: 1440, height: 900)
  }

  /// Creates a native `MainWindow` at `frame` with an opaque system-tinted placeholder layer so the window can appear on
  /// screen before `CefInitialize()` finishes and later be adopted in place by `MainWindowController.init`.
  static func makeEarlyWindow(frame: NSRect) -> MainWindow {
    MainWindow.installDragRegionHold()
    let window = MainWindow(contentRect: frame,
                            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
    // Early splash windows have no NSWindowController yet; without this, discarding `early` via `early.close()`
    // before adoption (e.g. expired session / sign-in gate / cold external link) triggers AppKit's extra `-release`
    // and over-releases `MainWindow` during `_NSWindowTransformAnimation dealloc`.
    window.isReleasedWhenClosed = false
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.tabbingMode = .disallowed
    window.isOpaque = true
    window.backgroundColor = .windowBackgroundColor
    window.contentMinSize = NSSize(width: Metrics.windowMinSize.width, height: Metrics.windowMinSize.height)
    window.isMovableByWindowBackground = false
    window.collectionBehavior.insert(.fullScreenPrimary)
    window.title = "Dew"
    window.setStandardButtonsHidden(true)
    window.isEarlySplash = true
    MaxGlassWallpaper.deferFirstShow(for: window)
    let placeholder = FlippedEarlyWindowPlaceholder(frame: NSRect(origin: .zero, size: window.contentRect(forFrameRect: frame).size))
    placeholder.wantsLayer = true
    placeholder.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    window.contentView = placeholder
    return window
  }

  /// Flipped placeholder content view for `makeEarlyWindow(frame:)` so an early-mounted restored tab can be framed in
  /// identical top-left `ShellGeometry` coordinates before `RootHostingView` replaces it.
  private final class FlippedEarlyWindowPlaceholder: NSView {
    override var isFlipped: Bool { true }
  }

  /// - Parameter frame: where the window opens (fitted to a screen); nil: the active window's last frame
  ///   (`frameKey`), else the main screen.
  /// - Parameter deferOverlays: defer installing the 4 overlay layers (`toastLayer`, `commandLayer`, `modalLayer`,
  ///   `raccoonLayer`) until immediately after the first Core Animation commit (or on demand before then).
  /// - Parameter precreatedWindow: optional native `MainWindow` pre-ordered before `CefInitialize()` to adopt in place.
  init(app: AppState, frame: NSRect? = nil, deferOverlays: Bool = false, precreatedWindow: MainWindow? = nil) {
    self.app = app
    MainWindow.installDragRegionHold()
    LaunchMarks.mark("controller.windowStart")
    let contentFirst = MainWindowController.launchFrameOld
    let saved = frame ?? app.defaults.string(forKey: Self.frameKey).map(NSRectFromString)
    let initialFrame: NSRect
    if contentFirst {
      initialFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
    } else {
      initialFrame = Self.initialWindowFrame(saved: saved)
    }
    let window: MainWindow
    if let existing = precreatedWindow, !contentFirst {
      window = existing
      // Keep `isEarlySplash = true` and `MaxGlassWallpaper.deferFirstShow` active until `showAndRestoreFullScreen`
      // so attaching `rootView` doesn't arm `firstFrameObserver` prematurely or block `init` on a wrong-appearance
      // wallpaper wait. Only keep `isOpaque = true` when `MaxGlassWallpaperView` will actually mount and manage it;
      // otherwise restore transparent window backing immediately so macOS 15 / non-.own glass modes aren't opaque.
      if !(MaxGlass.mode == .own && LiquidGlass.isAvailable) {
        window.isOpaque = false
        window.backgroundColor = .clear
      }
    } else {
      window = MainWindow(contentRect: initialFrame,
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
      window.titlebarAppearsTransparent = true
      window.titleVisibility = .hidden
      window.tabbingMode = .disallowed
      window.isOpaque = false
      window.backgroundColor = .clear
      window.contentMinSize = NSSize(width: Metrics.windowMinSize.width, height: Metrics.windowMinSize.height)
    }
    LaunchMarks.mark("controller.windowMade")
    app.layout.windowCornerRadius = WindowCorners.radius(of: window)
    app.engine.setPictureInPictureCorners(radius: ShellGeometry.pageCornerRadius(windowCornerRadius: app.layout.windowCornerRadius),
                                          continuous: WindowCorners.layerCurve == .continuous)
    window.isMovableByWindowBackground = false
    window.collectionBehavior.insert(.fullScreenPrimary)
    window.title = "Dew"
    window.setStandardButtonsHidden(true)
    window.acceptsResponder = { [weak app] responder in
      guard let app, let responder else { return true }
      // A page activated for Chromium after the commit while one of Dew's fields has the keys (a rename, with another
      // page shown by `dew select` or an agent): Chromium's focus restore for it would end that field's editing, and
      // AppKit ends it before asking the page. The page doesn't get the keys then; Chromium is still told.
      if app.engine.holdsPageFocus, app.webArea(containing: responder) != nil { return false }
      // Chromium's CommitPending can focus a replacement renderer without asking CEF's OnSetFocus. A modal owns
      // input until dismissed; web popups and native controls remain eligible because they are not the main panes. A
      // page's card owns its page's input only: the other pane's page takes the keyboard.
      // Nor a Peek's or a pop-up's page under a question over the Peek (`ModalCards.heldOffByQuestion`).
      if ModalCards.heldOffByQuestion(responder, in: app.modals, app: app) { return false }
      if app.isAnyModalShowing { return app.webArea(containing: responder) == nil }
      switch app.webArea(containing: responder) {
      case .primary?: return !PageCards.hasCard(app.displayedPrimaryTab?.id)
      case .secondary?: return !PageCards.hasCard(app.displayedSecondaryTab?.id)
      default: return true
      }
    }

    window.responderDidChange = { [weak app] responder in app?.focusPane(ofCardResponder: responder) }

    // While the shell slides, the pages' hidden engine windows stay put and move once after (`setPageWindowMovesHeld`).
    window.shellMotionChanged = { [weak app, weak window] moving in
      guard let app, let window else { return }
      app.engine.setPageWindowMovesHeld(moving, in: window)
    }

    // The window takes its frame first and its content after, so the root's first layout is at the frame it opens at
    // (launch split 2026-11-15: set first, the content was laid out at 1440×900 and again at the saved frame).
    if contentFirst {
      LaunchMarks.mark("root.viewStart")
      window.contentView = MainWindowController.makeRootView(app: app, initialSize: initialFrame.size)
      LaunchMarks.mark("root.viewMade")
    }
    super.init(window: window)
    LaunchMarks.mark("controller.superInit")
    window.delegate = self
    app.window = window
    // The keyboard goes back to the page whenever nothing has it (design rule M12); started once, for every Dew window.
    KeyboardHome.shared.install()
    ModalWayBackWatch.install()
    EmptyChromeClick.install()
    MouseSideButtons.install()
    LaunchMarks.mark("controller.windowSet")
    restoreFrame(saved, alreadySized: !contentFirst, expectedFrame: initialFrame)
    launchFrame = (saved, window.frame)
    LaunchMarks.mark("controller.frameRestored")
    if !contentFirst {
      LaunchMarks.mark("root.viewStart")
      let contentSize = window.contentRect(forFrameRect: window.frame).size
      window.contentView = MainWindowController.makeRootView(app: app, initialSize: contentSize)
      LaunchMarks.mark("root.viewMade")
    }
    self.deferOverlays = deferOverlays
    if deferOverlays {
      // Install each overlay layer strictly on first demand (toast, modal, command bar, Peek, Raccoon, sign-in card)
      // so idle windows avoid constructing unused NSHostingView trees at launch or on transient toasts.
      app.ensureOverlayLayer = { [weak self] layer in self?.ensureOverlayLayer(layer) }
      if Self.usesExternalCommandLayer, !AppState.toastsInRoot {
        app.toasts.onEmpty = { [weak self] in self?.scheduleToastLayerTeardown() }
      }
      // Defensively mount any overlay whose state became active before this controller attached.
      if !app.toasts.toasts.isEmpty { ensureToastLayer() }
      if app.cards.windowTop != nil { ensureModalLayer() }
      if !app.modals.corner.isEmpty { ensureCornerLayer() }
      if app.isCommandModalShowing || app.commandSystem?.env.recentPages.isVisible == true { ensureCommandLayer() }
      if app.displayedPrimaryTab?.dewPage == .catchTheRaccoon || app.displayedSecondaryTab?.dewPage == .catchTheRaccoon {
        ensureRaccoonLayer()
      }
    } else {
      installOverlayLayers()
    }
    followSignInGate()
    LaunchMarks.mark("controller.gateFollowed")
    // Its own sheets' and panels' key changes too, not only its own (`panelKeyboardMoved`).
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(panelKeyboardMoved), name: name, object: nil)
    }
  }

  /// Lightweight AppKit stand-in for `WindowDimInCommandLayer` while overlay hosting views remain deferred.
  private final class InactiveWindowDimView: NSView {
    private var dimmed = false
    private var animationGen = 0

    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      wantsLayer = true
      layerContentsRedrawPolicy = .onSetNeedsDisplay
      alphaValue = 0
      isHidden = true
      autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
      layer?.backgroundColor = NSColor(white: 0.37, alpha: 0.12).cgColor
    }

    // Pointer action: none — visual-only inactive-window dim overlay; all events pass through
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setDimmed(_ show: Bool, animated: Bool) {
      guard show != dimmed || (show && isHidden) || (!show && !isHidden && alphaValue == 0) else { return }
      dimmed = show
      animationGen &+= 1
      let gen = animationGen
      if show {
        isHidden = false
        needsDisplay = true
      }
      let target: CGFloat = show ? 1 : 0
      if animated, AnimationPolicy.app.enabled {
        NSAnimationContext.runAnimationGroup({ ctx in
          ctx.duration = Motion.duration(0.2)
          ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
          self.animator().alphaValue = target
        }, completionHandler: { [weak self] in
          MainActor.assumeIsolated {
            guard let self, self.animationGen == gen, !self.dimmed else { return }
            self.isHidden = true
          }
        })
      } else {
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = 0
          self.animator().alphaValue = target
        }
        alphaValue = target
        isHidden = !show
      }
    }
  }

  /// Updates the lightweight AppKit inactive-window dim when `CommandLayer` is still deferred and not in the root view.
  private func updateDeferredInactiveDim(dimmed: Bool, animated: Bool) {
    guard Self.usesExternalCommandLayer, commandLayer == nil, !AppState.commandLayerInRoot else { return }
    if dimmed {
      guard let rootView = window?.contentView, let frameView = rootView.superview else { return }
      let dim: InactiveWindowDimView
      if let existing = inactiveDimView {
        dim = existing
        if dim.frame != rootView.frame { dim.frame = rootView.frame }
      } else {
        dim = InactiveWindowDimView(frame: rootView.frame)
        let anchor: NSView = cornerLayer ?? modalLayer ?? raccoonLayer ?? rootView
        frameView.addSubview(dim, positioned: .above, relativeTo: anchor)
        inactiveDimView = dim
      }
      dim.setDimmed(true, animated: animated)
    } else {
      inactiveDimView?.setDimmed(false, animated: animated)
    }
  }

  /// Installs a single window overlay layer at its exact z-order (`root < raccoon < modal < corner < command/dim < toast`).
  func ensureOverlayLayer(_ layer: AppState.OverlayLayer) {
    switch layer {
    case .toast: ensureToastLayer()
    case .command: ensureCommandLayer()
    case .modal: ensureModalLayer()
    case .raccoon: ensureRaccoonLayer()
    case .corner: ensureCornerLayer()
    }
  }

  /// Right above the modal layer (or what it would be above), under the command layer, its dim and the toasts.
  private func ensureCornerLayer() {
    guard cornerLayer == nil, let make = Self.makeCornerLayer, let rootView = window?.contentView else { return }
    let anchor: NSView = modalLayer ?? raccoonLayer ?? rootView
    cornerLayer = make(rootView, anchor, app)
  }

  private func ensureRaccoonLayer() {
    guard raccoonLayer == nil, let rootView = window?.contentView else { return }
    raccoonLayer = RaccoonLayerView.install(above: rootView, relativeTo: rootView, app: app)
  }

  private func ensureModalLayer() {
    guard modalLayer == nil, !AppState.peekInRoot, let rootView = window?.contentView else { return }
    let anchor: NSView = raccoonLayer ?? rootView
    modalLayer = Self.makeModalLayer(above: rootView, relativeTo: anchor, app: app)
  }

  private func ensureCommandLayer() {
    guard commandLayer == nil, !AppState.commandLayerInRoot, let rootView = window?.contentView else { return }
    inactiveDimView?.removeFromSuperview()
    inactiveDimView = nil
    let anchor: NSView = cornerLayer ?? modalLayer ?? raccoonLayer ?? rootView
    commandLayer = Self.makeCommandLayer(above: rootView, relativeTo: anchor, app: app)
  }

  private func ensureToastLayer() {
    toastTeardownWork?.cancel()
    toastTeardownWork = nil
    guard toastLayer == nil, !AppState.toastsInRoot, let rootView = window?.contentView else { return }
    let anchor: NSView = commandLayer ?? inactiveDimView ?? cornerLayer ?? modalLayer ?? raccoonLayer ?? rootView
    toastLayer = Self.makeToastLayer(above: rootView, relativeTo: anchor, app: app)
  }

  private func scheduleToastLayerTeardown(after delay: TimeInterval = 5.0) {
    toastTeardownWork?.cancel()
    toastTeardownWork = nil
    guard deferOverlays, toastLayer != nil, Self.usesExternalCommandLayer, !AppState.toastsInRoot else { return }
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.toastTeardownWork = nil
        guard self.app.toasts.toasts.isEmpty, let layer = self.toastLayer else { return }
        if self.app.toasts.isHovered || layer.isExiting {
          self.scheduleToastLayerTeardown(after: 1.0)
          return
        }
        layer.removeFromSuperview()
        self.toastLayer = nil
      }
    }
    toastTeardownWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  /// Installs all 4 window overlay layers beside the root content view (idempotent).
  func installOverlayLayers() {
    guard window?.contentView != nil else { return }
    // Once the root is in the window (the layers go beside it, in the frame view).
    ensureRaccoonLayer()
    ensureModalLayer()
    ensureCornerLayer()
    ensureCommandLayer()
    ensureToastLayer()
    LaunchMarks.mark("controller.toastLayer")
  }

  /// The content view first, then the saved frame, as before (`DEW_LAUNCH_FRAME_OLD=1`, read once; measuring arms and
  /// the E2E A/B).
  static let launchFrameOld: Bool = {
    let env = ProcessInfo.processInfo.environment["DEW_LAUNCH_FRAME_OLD"]?.lowercased()
    return env == "1" || env == "true" || env == "yes"
  }()

  /// The frame `init` was given or read from `frameKey` (nil: none, the main screen's), and the one the window took
  /// (fitted to a screen) (E2E).
  private(set) var launchFrame: (saved: NSRect?, frame: NSRect) = (nil, .zero)

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func restoreFrame(_ saved: NSRect?, alreadySized: Bool = false, expectedFrame: NSRect? = nil) {
    guard let window else { return }
    let earlyState = (window as? MainWindow)?.takeEarlyFrameState()
    var earlyMoved = false
    if alreadySized {
      if let expectedFrame,
         WindowPlacement.shouldApplyExpectedFrame(current: window.frame, expected: expectedFrame,
                                                  earlyShown: earlyState?.shown,
                                                  earlyAdjusted: earlyState?.adjusted ?? false) {
        window.setFrame(expectedFrame, display: false)
      } else if earlyState?.adjusted == true {
        earlyMoved = true
      }
    } else if let saved {
      let frame = WindowPlacement.restoredFrame(saved, displays: NSScreen.screens.map(\.visibleFrame), fallback: NSScreen.main?.visibleFrame,
                                                minSize: Metrics.windowMinSize)
      window.setFrame(frame, display: false)
    } else if let screen = NSScreen.main {
      window.setFrame(screen.visibleFrame, display: false)
    }
    windowedFrame = window.frame
    app.windowWidth = window.frame.width
    app.layout.updateWindowWidth(window.frame.width)
    fitRightPanelToWindow()
    if earlyMoved, !app.showsWelcomeCard {
      saveFrame(deferDuringLiveResize: true)
    }
  }

  /// Shows the window key and in front, in full screen when `fullScreen` (nil: as the active window was, `fullScreenKey`).
  /// The sign-in card never is: it enters full screen once signed in.
  /// `behindOtherApps` (and not entering full screen): behind every other app's window instead, without the keyboard.
  func showAndRestoreFullScreen(_ fullScreen: Bool? = nil, behindOtherApps: Bool = false) {
    guard let window else { return }
    LaunchMarks.mark("window.show")
    LaunchMarks.beforeFirstShow(window)
    if let main = window as? MainWindow, main.isEarlySplash {
      main.isEarlySplash = false
      MaxGlassWallpaper.clearFirstShowDeferral(for: window)
    }
    let entersFullScreen = signInCard == nil && (fullScreen ?? app.defaults.bool(forKey: Self.fullScreenKey))
      && !window.styleMask.contains(.fullScreen)
    if behindOtherApps, !entersFullScreen {
      // A launch for a link from another app opening in a mini-window (`AppDelegate`), or in the background
      // (`--no-activate`, `--background`, a test run) with another app in front: the window goes behind that app's
      // windows, as `openWindow(behindEverything:)` puts one; `makeKeyAndOrderFront` would put it over them (an
      // inactive app's too). ⌘-Tab and the Dock bring it forward. The windows restored before it stay under it.
      // Shown dimmed at once: `windowDidResignKey` won't come.
      app.isKeyWindow = false
      updateDeferredInactiveDim(dimmed: true, animated: false)
      window.orderBack(nil)
      for other in NSApp.windows where other !== window && other.isVisible && other is MainWindow {
        other.order(.below, relativeTo: window.windowNumber)
      }
    } else {
      DesktopFollow.leavingAlone { window.makeKeyAndOrderFront(nil) }
      // If Dew launched in background or another app stole focus during launch, `makeKeyAndOrderFront` leaves this
      // window non-key without firing `windowDidResignKey`: show the lightweight AppKit dim without mounting all 4
      // deferred overlay layers.
      if !window.isKeyWindow {
        app.isKeyWindow = false
        updateDeferredInactiveDim(dimmed: true, animated: false)
      }
    }
    app.engine.startMessagePump()
    LaunchMarks.mark("window.shown")
    restoreFullScreen(fullScreen)
  }

  /// Full screen when `fullScreen` (nil: as the active window was), not on the sign-in card. Entering it moves to a Space
  /// of its own.
  func restoreFullScreen(_ fullScreen: Bool? = nil) {
    if let window, signInCard == nil, fullScreen ?? app.defaults.bool(forKey: Self.fullScreenKey),
       !window.styleMask.contains(.fullScreen) {
      window.toggleFullScreen(nil)
    }
  }

  /// Moves the window to `frame` (animated: the card giving way to the browser).
  func place(_ frame: NSRect, animated: Bool = false) {
    guard let window else { return }
    guard animated else {
      window.setFrame(frame, display: true)
      Task { @MainActor [weak self] in self?.runAfterGrowth() }
      return
    }
    movingTo = frame
    // The page keeps the size it ends at through the growth: resized on each of its steps, it held the window's frames
    // until it had drawn again at every size (not through the first-launch intro's, which stays as it is:
    // design rule P4). The content view's size there: a full-size content view covers the whole frame, title bar
    // included, which `contentRect(forFrameRect:)` takes off.
    if app.signInIntro == nil, let main = window as? MainWindow {
      main.growthContentSize = window.styleMask.contains(.fullSizeContentView) ? frame.size : window.contentRect(forFrameRect: frame).size
      main.growthStartSize = window.contentView?.bounds.size
    }
    NSAnimationContext.runAnimationGroup { context in
      // motion: as designed — the sign-in card giving way to the browser, the first-launch intro's
      context.duration = 0.5
      context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      window.animator().setFrame(frame, display: true)
    } completionHandler: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if self.movingTo == frame {
          self.movingTo = nil
          // A frame that ended a fraction off the one it grew to is fitted by the page's settle pass.
          (self.window as? MainWindow)?.growthContentSize = nil
          (self.window as? MainWindow)?.growthStartSize = nil
          self.runAfterGrowth()
        }
        // Signed out again while it was moving: the animation ran on past the card's frame.
        self.fitSignInCard()
        // Small-window mode from where the window ended, not from a frame on the way: the card shown and gone again
        // during the move (or a frame set meanwhile) could leave it on from the card-sized frames, the sidebar hidden in
        // a full-sized window until the next resize.
        if self.movingTo == nil, self.signInCard == nil, let window = self.window {
          self.app.layout.updateWindowWidth(window.frame.width)
          // The side panel too, once, at the frame the growth ended at (`windowDidResize` leaves it alone on the way).
          if self.app.rightPanel.showing { self.fitRightPanelToWindow() }
        }
      }
    }
  }

  // MARK: After the card gives way

  /// What waits for the window to stand at its frame once the welcome card has given way (`afterCardGivesWay`).
  private var afterGrowth: [@MainActor () -> Void] = []
  private var afterGrowthDeadline: Task<Void, Never>?

  /// Runs `body` once the window stands at its frame after the card gave way (the growth's end, or the next turn when
  /// nothing moves): setup's Dew Agent, its tour and the pages it opens come after the growth, not in its frames. Never held
  /// for good: a card that stays (signed out again) or a growth that doesn't end lets it go after 2 s.
  func afterCardGivesWay(_ body: @escaping @MainActor () -> Void) {
    afterGrowth.append(body)
    guard signInCard != nil || movingTo != nil else {
      Task { @MainActor [weak self] in self?.runAfterGrowth() }
      return
    }
    guard afterGrowthDeadline == nil else { return }
    afterGrowthDeadline = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled else { return }
      self?.runAfterGrowth()
    }
  }

  /// Setup's hand-off: the card gives way in this turn, not the next (`followSignInGate`), so the window's buttons go and
  /// the growth starts in the same frame that first shows the browser.
  func cardGivesWayNow() {
    updateSignInCard()
  }

  /// The width the window is growing to (the card giving way), nil when it isn't moving.
  var growthTargetWidth: CGFloat? { movingTo?.width }

  private func runAfterGrowth() {
    afterGrowthDeadline?.cancel()
    afterGrowthDeadline = nil
    let bodies = afterGrowth
    afterGrowth = []
    for body in bodies { body() }
  }

  /// A window of `contentSize` in the middle of the window's screen.
  func centeredFrame(contentSize: CGSize) -> NSRect {
    guard let window else { return .zero }
    let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize)).size
    guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return NSRect(origin: window.frame.origin, size: size) }
    return NSRect(x: (visible.midX - size.width / 2).rounded(), y: (visible.midY - size.height / 2).rounded(),
                  width: size.width, height: size.height)
  }

  // MARK: Signed out and setting up: the card

  /// The card while the sign-in gate is up (`AppState.requiresSignIn`: signed out, or an E2E turning the gate on) or
  /// setup runs (`AppState.onboarding`), from now on.
  private func followSignInGate() {
    updateSignInCard()
    withObservationTracking {
      _ = app.showsWelcomeCard
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, !self.app.isClosed else { return }
        self.followSignInGate()
      }
    }
  }

  private func updateSignInCard() {
    guard let window else { return }
    if app.showsWelcomeCard, signInCard == nil {
      if window.styleMask.contains(.fullScreen) {
        // Out of full screen first (`windowDidExitFullScreen` comes back here).
        guard !leavingFullScreenForSignIn else { return }
        leavingFullScreenForSignIn = true
        window.toggleFullScreen(nil)
        return
      }
      // At launch (not shown yet), as the last launch left it; after a sign-out, as it was.
      let fullScreen = leavingFullScreenForSignIn || (!window.isVisible && app.defaults.bool(forKey: Self.fullScreenKey))
      leavingFullScreenForSignIn = false
      showSignInCard(fullScreen: fullScreen)
    } else if !app.showsWelcomeCard {
      leavingFullScreenForSignIn = false
      if let card = signInCard { hideSignInCard(card) }
    }
  }

  private func showSignInCard(fullScreen: Bool) {
    installOverlayLayers()
    guard let window = window as? MainWindow else { return }
    if window.isEarlySplash, window.isOpaque {
      window.isOpaque = false
      window.backgroundColor = .clear
      MaxGlassTitlebarBackdrop.reapply(in: window)
    }
    signInCard = SignInCard(frame: movingTo ?? window.frame, fullScreen: fullScreen)
    // A growth cut short by the card: the page fits the card's frame, not the one the window was growing to.
    window.growthContentSize = nil
    window.growthStartSize = nil
    // Not resizable and not full-screen capable: the zoom light shows grayed out (`.fullScreenNone` would hide it).
    window.styleMask.remove(.resizable)
    window.collectionBehavior.remove(.fullScreenPrimary)
    window.setStandardButtonsHidden(false)
    window.setFrame(centeredFrame(contentSize: Metrics.signInWindowSize), display: true)
    setMovableByBackground(true)
    app.layout.windowCornerRadius = WindowCorners.radius(of: window)
  }

  /// The card moves the window by its empty space, never by a control (`MainWindow.movesByBackground`). Not AppKit's
  /// `isMovableByWindowBackground`: that moved it from a color picker's drag too, and every hosting view in the window
  /// observes it, so one going away on sign-out, its graph already gone, crashed when it changed. Nothing observes this
  /// one.
  private func setMovableByBackground(_ movable: Bool) {
    (window as? MainWindow)?.movesByBackground = movable
  }

  /// The card's size again, if something else moved the window.
  private func fitSignInCard() {
    guard signInCard != nil, let window, window.frame.size != centeredFrame(contentSize: Metrics.signInWindowSize).size else { return }
    window.setFrame(centeredFrame(contentSize: Metrics.signInWindowSize), display: true)
  }

  private func hideSignInCard(_ card: SignInCard) {
    guard let window = window as? MainWindow else { return }
    signInCard = nil
    window.styleMask.insert(.resizable)
    window.collectionBehavior.insert(.fullScreenPrimary)
    window.setStandardButtonsHidden(true)
    setMovableByBackground(false)
    app.layout.windowCornerRadius = WindowCorners.radius(of: window)
    // Small-window mode as for the frame it goes back to: a frame it passed through since the card showed (an animated
    // move cut short by a sign-out) may have turned it on, and none of the card's frames turn it off.
    app.layout.updateWindowWidth(card.frame.width)
    if card.fullScreen {
      window.setFrame(card.frame, display: true)
      window.toggleFullScreen(nil)
      Task { @MainActor [weak self] in self?.runAfterGrowth() }
    } else {
      place(card.frame, animated: window.isVisible)
    }
  }

  /// It became the active window: its frame and full screen are the ones the next launch's first window takes.
  func windowBecameActive() {
    guard let window else { return }
    saveFrame()
    // In full screen too: the frame it leaves full screen to.
    app.defaults.set(NSStringFromRect(windowedFrame), forKey: Self.frameKey)
    app.defaults.set(window.styleMask.contains(.fullScreen), forKey: Self.fullScreenKey)
  }

  /// Re-fits an open side panel to the window without the shell's split-screen animation (`RootView`): during a live
  /// resize it follows the window's edge instead of trailing it on a spring.
  private func fitRightPanelToWindow() {
    withoutShellAnimation {
      app.rightPanel.fitToWindow()
      // A FedCM chooser waiting for the side pane to grow: the narrower window may no longer have the room it was given.
      if app.fedcmChooserRoom != nil { app.fitSideCard() }
    }
  }

  private var frameSavePending = false

  func flushPendingFrameSave() {
    guard frameSavePending else { return }
    frameSavePending = false
    guard window != nil, signInCard == nil, app.isActiveWindow else { return }
    app.defaults.set(NSStringFromRect(windowedFrame), forKey: Self.frameKey)
  }

  private func saveFrame(deferDuringLiveResize: Bool = false) {
    // The sign-in card's frame isn't the window's: it keeps the one it goes back to.
    guard let window, !window.styleMask.contains(.fullScreen), signInCard == nil else {
      frameSavePending = false
      return
    }
    windowedFrame = window.frame
    guard app.isActiveWindow else {
      frameSavePending = false
      return
    }
    if deferDuringLiveResize, window.inLiveResize {
      frameSavePending = true
      return
    }
    frameSavePending = false
    app.defaults.set(NSStringFromRect(window.frame), forKey: Self.frameKey)
  }

  // MARK: NSWindowDelegate

  func windowDidResize(_ notification: Notification) {
    guard let window else { return }
    if let content = window.contentView {
      let frame = content.frame
      if toastLayer?.frame != frame { toastLayer?.frame = frame }
      if commandLayer?.frame != frame { commandLayer?.frame = frame }
      if modalLayer?.frame != frame { modalLayer?.frame = frame }
      if cornerLayer?.frame != frame { cornerLayer?.frame = frame }
      if raccoonLayer?.frame != frame { raccoonLayer?.frame = frame }
      if inactiveDimView?.frame != frame { inactiveDimView?.frame = frame }
    }
    app.windowWidth = window.frame.width
    // Not the sign-in card's frame (940 pt): it isn't a small window the person chose. Taken for one, it hid the sidebar
    // and saved it hidden, so the window the person signed in to had no sidebar.
    // Nor a frame on the way while the window grows to its own (`growthContentSize`): the growth's end decided it
    // (`hideSignInCard`), and the card's width passed under the threshold on its first steps, which hid the sidebar and
    // showed it again mid-growth.
    let growing = (window as? MainWindow)?.growthContentSize != nil
    if signInCard == nil, !growing { app.layout.updateWindowWidth(window.frame.width) }
    // Nor the side panel, opened at the width the growth ends at (`RightPanelState.openAtOnce`): fitted to each frame on
    // the way, it squeezed the page as the window grew.
    if app.rightPanel.showing, !growing { fitRightPanelToWindow() }
    saveFrame(deferDuringLiveResize: true)
  }

  func windowDidEndLiveResize(_ notification: Notification) {
    if frameSavePending { saveFrame() }
  }

  func windowDidMove(_ notification: Notification) { saveFrame(deferDuringLiveResize: true) }

  func windowWillEnterFullScreen(_ notification: Notification) {
    flushPendingFrameSave()
    (window as? MainWindow)?.setStandardButtonsHidden(false)
    app.isFullScreen = true
    app.fullScreenTransitionUnderWay = true
    if app.isActiveWindow { app.defaults.set(true, forKey: Self.fullScreenKey) }
  }

  /// macOS gave up an entry it announced (⌃⌘F again while the window was still leaving full screen): back to what
  /// `windowWillEnterFullScreen` changed, or the window stays windowed with the app's full-screen look (no stoplights
  /// of its own, the system's shown, a solid frame) and the next launch opens in full screen.
  func windowDidFailToEnterFullScreen(_ window: NSWindow) {
    (window as? MainWindow)?.setStandardButtonsHidden(true)
    app.isFullScreen = false
    app.fullScreenTransitionUnderWay = false
    app.layout.shiftTopBar = false
    if app.isActiveWindow { app.defaults.set(false, forKey: Self.fullScreenKey) }
  }

  /// The system's green button again: without it the title bar macOS slides down in full screen has only the red and
  /// the gray one, so nothing there leaves full screen. The cause was `windowWillEnterFullScreen` missing the
  /// button while a fig light's was in the window (`titleBarZoomButton`); this stays as a second chance.
  func windowDidEnterFullScreen(_ notification: Notification) {
    (window as? MainWindow)?.setStandardButtonsHidden(false)
    app.fullScreenTransitionUnderWay = false
  }

  func windowWillExitFullScreen(_ notification: Notification) {
    app.layout.shiftTopBar = false
    app.fullScreenTransitionUnderWay = true
    // A page's video shown over this window in its full-screen Space has no Space to stay in: it ends now, before the
    // window leaves (else it would be left on the desktop, covering the screen).
    app.endHTMLFullscreenInWindowSpace()
  }

  /// macOS kept the window in full screen (a transition under way): it is still there, without the video its
  /// `windowWillExitFullScreen` ended.
  func windowDidFailToExitFullScreen(_ window: NSWindow) {
    app.fullScreenTransitionUnderWay = false
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    (window as? MainWindow)?.setStandardButtonsHidden(true)
    app.isFullScreen = false
    app.fullScreenTransitionUnderWay = false
    // Shown over it meanwhile all the same (nothing should): it would cover the desktop.
    app.endHTMLFullscreenInWindowSpace()
    // Shifted during the exit's animation (the pointer still at the top): a docked layout would stay down.
    app.layout.shiftTopBar = false
    // Left for the sign-in card: the next launch still opens in full screen once signed in.
    if app.isActiveWindow, !leavingFullScreenForSignIn { app.defaults.set(false, forKey: Self.fullScreenKey) }
    if leavingFullScreenForSignIn { updateSignInCard() }
  }

  /// The system's close button (full screen) and a script's `close window` close the last browser window as its close
  /// light does (`BrowserWindows.shouldClose`).
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    app.services.windows.shouldClose(app)
  }

  func windowWillClose(_ notification: Notification) {
    flushPendingFrameSave()
    toastTeardownWork?.cancel()
    toastTeardownWork = nil
    app.toasts.onEmpty = nil
    app.ensureOverlayLayer = nil
    // Its views hold the window's state, as the content view's do (`AccountSwitch`).
    toastLayer?.removeFromSuperview()
    toastLayer = nil
    commandLayer?.removeFromSuperview()
    commandLayer = nil
    modalLayer?.removeFromSuperview()
    modalLayer = nil
    cornerLayer?.removeFromSuperview()
    cornerLayer = nil
    raccoonLayer?.end()
    raccoonLayer?.removeFromSuperview()
    raccoonLayer = nil
    inactiveDimView?.removeFromSuperview()
    inactiveDimView = nil
    if app.isActiveWindow { app.extensions?.mainWindowWillClose() }
    app.services.windows.windowWillClose(app)
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.removeObserver(self, name: name, object: nil)
    }
  }

  func windowDidBecomeKey(_ notification: Notification) {
    app.isKeyWindow = true
    updateDeferredInactiveDim(dimmed: false, animated: true)
    app.services.windows.activate(app)
    // Back from a mini-window (or another app's window): its page is the active tab again, for extensions.
    app.activateFocusedPage()
    app.windowBecameKey()
  }

  func windowDidResignKey(_ notification: Notification) {
    app.isKeyWindow = false
    updateDeferredInactiveDim(dimmed: true, animated: true)
  }

  /// One of its own sheets or panels (the list a corner card's ⌄ opens, a popover from the sidebar) taking the keyboard
  /// keeps it the window in use (`KeyboardOwner`), as macOS keeps a window active under its popover: its lights, toasts
  /// and look stay as they are. The window resigns key first and its panel becomes key next, within the same event, so
  /// the lights never see the gap; that panel resigning to anything but the window, or another of its panels, clears it.
  @objc private nonisolated func panelKeyboardMoved(_ notification: Notification) {
    let id = (notification.object as AnyObject?).map(ObjectIdentifier.init)
    let became = notification.name == NSWindow.didBecomeKeyNotification
    MainActor.assumeIsolated {
      guard let window, let moved = NSApp.windows.first(where: { ObjectIdentifier($0) == id }), moved !== window,
            KeyboardOwner.owner(of: moved) === window else { return }
      if became, !app.isKeyWindow {
        app.isKeyWindow = true
        updateDeferredInactiveDim(dimmed: false, animated: true)
      } else if !became, app.isKeyWindow {
        app.isKeyWindow = false
        updateDeferredInactiveDim(dimmed: true, animated: true)
      }
    }
  }

  var isActiveWindow: Bool { app.isActiveWindow }
}

/// A modal a mini-window opened in a browser window goes back there on a cancel only while the keyboard stays in that
/// window or its own panels (a popover over Settings): once it goes anywhere else (another app, another Dew window, the
/// mini-window, a system panel such as a file picker), the way back is forgotten (`ModalCenter.forgetMiniWindowReturn`).
/// When a browser window or one of its panels resigns key, the next window to become key decides: one whose top parent
/// is that browser window keeps the way back, any other forgets it; Dew going to the background forgets it too. One set
/// of observers for the app.
@MainActor
final class ModalWayBackWatch {
  private static var observers: [NSObjectProtocol] = []
  /// The browser window whose keyboard (its own or a panel's) just went, until the next window becomes key.
  private static weak var resignedFrom: MainWindowController?

  static func install() {
    guard observers.isEmpty else { return }
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { note in
        let resigned = (note.object as AnyObject?).map(ObjectIdentifier.init)
        MainActor.assumeIsolated {
          guard let window = window(resigned), let browser = root(of: window).windowController as? MainWindowController
          else { return }
          resignedFrom = browser
        }
      },
      center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
        let became = (note.object as AnyObject?).map(ObjectIdentifier.init)
        MainActor.assumeIsolated {
          guard let browser = resignedFrom else { return }
          resignedFrom = nil
          if let window = window(became), root(of: window) === browser.window { return }
          browser.app.commandSystem?.env.modals.forgetMiniWindowReturn()
        }
      },
      center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated {
          resignedFrom = nil
          NSApp.windows.lazy.compactMap { $0.windowController as? MainWindowController }.first?
            .app.commandSystem?.env.modals.forgetMiniWindowReturn()
        }
      },
    ]
  }

  private static func window(_ id: ObjectIdentifier?) -> NSWindow? {
    id.flatMap { id in NSApp.windows.first { ObjectIdentifier($0) == id } }
  }

  /// The window at the top of `window`'s parents: a popover's browser window.
  private static func root(of window: NSWindow) -> NSWindow {
    var window = window
    while let parent = window.parent { window = parent }
    return window
  }
}

extension NSView {
  /// A modal is up in this view's browser window (`AppState.isAnyModalShowing`): its hover stops, as its clicks do.
  /// AppKit sends a view's tracking areas their events whatever is drawn over them (the shell's hover, the top bar's
  /// back and forward). False outside a browser window (a mini-window).
  var isUnderDewModal: Bool { (window?.windowController as? MainWindowController)?.app.isAnyModalShowing ?? false }
}

// The window's root is the shell view (`RootView`), and the shell's motion goes through `AnimationTransaction`.

extension MainWindowController {
  /// The app draws its own `KeyDim` inside `RootView` rather than an external `CommandLayer` hosting view.
  static let usesExternalCommandLayer = false

  /// Warms the app's card shadow slices off-main once AppKit is running (called right before `CefInitialize` so
  /// RenderBox/Metal setup overlaps engine boot without touching `NSScreen.main` before `app.run()`).
  static func warmLaunchShadowSlices() {
    CardShadow.warmUpSlices()
  }

  /// The window's content: the whole shell (`RootView`).
  static func makeRootView(app: AppState, initialSize: CGSize = CGSize(width: 1440, height: 900)) -> NSView {
    // The cards' shadow slices start drawing off the main thread now, before the shell is built (RenderBox's first
    // picture costs 110-320 ms; made ahead, the first layout finds them).
    CardShadow.warmUpSlices()
    // In-app snapshots draw the app's glass as its tint over what's behind (`InAppGlassCapture`).
#if DEW_E2E
    Harness.hooks?.installInAppGlassCapture()
#endif
    // The launch marks (only with DEW_LAUNCH_MARKS=1): the root has no value apart from its view, so the value
    // is "made" as the view starts and the view ("hosting") once it's made.
    LaunchMarks.mark("root.rootValueMade")
    // The needs-you cards' own layer, in the root, made on demand (`ensureOverlayLayer(.corner)`).
    if makeCornerLayer == nil { makeCornerLayer = { root, _, _ in (root as? RootView)?.installCornerLayer() } }
    // Pages' permission cards and agents' boxes go to that layer.
    ModalPresenter.hasCorner = true
    let root = RootView(app: app, initialSize: initialSize)
    LaunchMarks.mark("root.hostingMade")
    return root
  }

  /// None: the toast layer is in the root (`RootView.toastLayer`, an AppKit view whose layout never lays out the root),
  /// so a frame-view layer isn't needed (see RootView's toast note).
  static func makeToastLayer(above root: NSView, relativeTo anchor: NSView? = nil, app: AppState) -> ToastHostingView? { nil }

  /// None: the command modals and the not-key dim are in the root (`ModalLayer`, `RootView.keyDim`), AppKit views whose
  /// layout never lays out the root, so a frame-view layer isn't needed, as the toast layer's isn't.
  /// The bar's layout-at-once still reaches the layer: it sets `AppState.commandLayerView` itself.
  static func makeCommandLayer(above root: NSView, relativeTo anchor: NSView? = nil, app: AppState) -> NSView? { nil }

  /// None: Peek, pages' questions and pop-ups are in the root (`ShellModalLayer`, its `ModalLayerHostingView`), AppKit
  /// views whose layout never lays out the root, so a frame-view layer isn't needed (it kept a hosting view held
  /// in the root's tree from sharing the root's updates).
  static func makeModalLayer(above root: NSView, relativeTo anchor: NSView? = nil, app: AppState) -> NSView? { nil }

  /// Runs `body` with the shell's animations off (a live resize follows the window's edge instead of a spring).
  func withoutShellAnimation(_ body: () -> Void) {
    AnimationTransaction.withoutAnimations(body)
  }
}
