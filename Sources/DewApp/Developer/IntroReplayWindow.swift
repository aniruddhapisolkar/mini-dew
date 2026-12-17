import AppKit
import DewCore

/// Developer mode's Replay intro (`DeveloperAction.replayIntro`, the Developer menu's): the first-launch intro played
/// again, as a first launch on this Mac would play it now (`IntroReplay`, `SignInIntro.replay`), on a sign-in card in a
/// window of its own, the card's size, centered on the screen of the window it was asked from. The browser windows stay
/// as they are, whoever is signed in: the card reads and changes nothing of the account, setup or the intro's played
/// flag (`SignInCard`'s replay), and its window's state is a stand-in made for it and dropped with it, never saved.
///
/// It plays as the intro does (the other windows slide aside and back, it takes every press, macOS prompts wait under
/// it), on a clock at developer mode's Speed. Once the card is at rest it stays till it's dismissed: Escape, ⌘W, ⌘.,
/// its close button, one of its sign-in controls, or going to another window or app. ⌘W or ⌘. while it plays, or a
/// Space change, end it at once. Then the window it was asked from has the focus again. One at a time.
@MainActor
final class IntroReplayWindow: NSObject, NSWindowDelegate {
  /// The one playing (or at rest), till it's closed.
  private(set) static var current: IntroReplayWindow?

  /// Plays it from `app`'s window, unless one is playing.
  static func start(from app: AppState) {
    guard current == nil else { return }
    let replay = IntroReplayWindow(from: app)
    current = replay
    replay.play()
  }

  private weak var origin: NSWindow?
  /// The card's window state: a stand-in, never a browser window's.
  private let state: AppState
  private let window: NSWindow
  private var card: SignInCard?
  private var intro: SignInIntro?
  private let rate: Double
  private let layerStretch: Double
  private var observers: [NSObjectProtocol] = []
  private var previousIntercept: ((NSEvent) -> Bool)?
  private var atRest = false
  private var ending = false
  private var closed = false

  private init(from app: AppState) {
    origin = app.window
    let preferences = app.services.preferences
    rate = IntroReplay.rate(speedFactor: preferences.developerSpeedFactor)
    layerStretch = IntroReplay.layerStretch(speedFactor: preferences.developerSpeedFactor,
                                            slowsWholeClock: preferences.developerSlowsWholeClock)
    state = AppState(services: app.services, workspace: nil)
    let size = Metrics.signInWindowSize
    let visible = (app.window?.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(origin: .zero, size: size)
    let frame = NSRect(x: (visible.midX - size.width / 2).rounded(), y: (visible.midY - size.height / 2).rounded(),
                       width: size.width, height: size.height)
    // The sign-in card's window: titled for its corners and lights, its content under the title bar, not resizable.
    window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                      backing: .buffered, defer: false)
    super.init()
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.isReleasedWhenClosed = false
    window.isMovableByWindowBackground = true
    window.collectionBehavior.insert(.fullScreenNone)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.setFrame(frame, display: false)
    window.delegate = self
    // The card's appearance, as the sign-in card's (`RootView`'s): the theme's when Light or Dark, else the Mac's.
    switch app.palette.setting {
    case .light: window.appearance = NSAppearance(named: .aqua)
    case .dark: window.appearance = NSAppearance(named: .darkAqua)
    default: window.appearance = nil
    }
    state.window = window
    state.layout.windowCornerRadius = WindowCorners.radius(of: window)
  }

  private func play() {
    let card = SignInCard(app: state, replayEnd: { [weak self] in self?.end() })
    card.frame = NSRect(origin: .zero, size: window.frame.size)
    card.autoresizingMask = [.width, .height]
    window.contentView = card
    self.card = card
    observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                                       object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.end() }
    })
    // Before the window shows, as at launch: the intro hides the card from its first frame.
    intro = SignInIntro.replay(app: state, window: window, rate: rate, layerStretch: layerStretch) { [weak self] in
      self?.reachedRest()
    }
    intro?.onReplayEnd = { [weak self] in self?.end() }
    AppActivation.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  /// The card is at rest and the other windows are back: it stays till it's dismissed.
  private func reachedRest() {
    guard !atRest, !closed else { return }
    atRest = true
    guard !ending else { return close() }
    let app = NSApp as? DewApplication
    previousIntercept = app?.interceptsEvent
    app?.interceptsEvent = { [weak self] event in
      guard let self else { return false }
      return intercept(event) || previousIntercept?(event) == true
    }
    observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window,
                                                            queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.end() }
    })
    observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                                            queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.end() }
    })
  }

  /// At rest, the card's window's keys: Escape, ⌘W and ⌘. dismiss it; ⌘Q quits as ever; Dew's other shortcuts wait
  /// (they'd act on a browser window under it). The rest go to the card.
  private func intercept(_ event: NSEvent) -> Bool {
    guard event.type == .keyDown, event.window === window else { return false }
    let command = event.modifierFlags.contains(.command)
    let key = event.charactersIgnoringModifiers?.lowercased()
    if event.keyCode == 53 || command && (key == "w" || key == ".") {
      end()
      return true
    }
    return command && key != "q"
  }

  /// Dismissed. While it plays, the card goes from sight at once and the intro ends as when cut short (the glass fades,
  /// the other windows slide back); the window closes once they're back.
  func end() {
    guard !ending, !closed else { return }
    ending = true
    if atRest { return close() }
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    if let intro, !intro.isFinished { intro.skip() }
    // Should the windows never be seen back, it closes all the same.
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.close() }
  }

  private func close() {
    guard !closed else { return }
    closed = true
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
    observers = []
    if atRest, let app = NSApp as? DewApplication { app.interceptsEvent = previousIntercept }
    previousIntercept = nil
    window.delegate = nil
    window.orderOut(nil)
    card?.removeFromSuperview()
    card = nil
    window.contentView = nil
    intro = nil
    state.windowDidClose()
    if let origin, origin.isVisible, NSApp.isActive { origin.makeKeyAndOrderFront(nil) }
    Self.current = nil
  }

  // MARK: For its checks (E2E `developer mode: Replay intro`)

  /// The card's window.
  var cardWindow: NSWindow { window }
  /// The card is at rest, the other windows back, and it waits to be dismissed.
  var isAtRest: Bool { atRest && !ending }
  /// The intro's story time now (the ripple's clock, held at the welcome); nil once the card is at rest.
  var storyTime: Double? { state.signInIntroModel?.reveal.frame.rippleTime }

  // MARK: NSWindowDelegate

  /// The close button: the replay ends (its own close).
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    end()
    return false
  }
}
