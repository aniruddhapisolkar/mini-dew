import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import DewCore

/// Touch ID inside Dew's own view, with no macOS sheet: the lock of Settings › Passwords & AutoFill's lists shows the
/// sensor's glyph (`view`) and waits for a touch (`evaluate`). macOS asks through the glyph because the evaluation runs on
/// the context the glyph's `LAAuthenticationView` holds (LocalAuthenticationEmbeddedUI). Each wait is one session: a
/// context can't be evaluated again after a touch, so the lock asks for a new one (`PasswordsAuthenticating
/// .embeddedTouchID(controlSize:)`) each time it arms.
@MainActor
protocol EmbeddedTouchID: AnyObject, Sendable {
  /// What the lock shows while it waits: the system's glyph, live (it shakes on a finger it doesn't know).
  var view: NSView { get }
  /// Waits for a touch until it's recognized, fails or is stopped.
  func evaluate(reason: String) async -> EmbeddedTouchIDResult
  /// Ends the wait (the lock was hidden or left its window): `evaluate` returns `.stopped`.
  func stop()
}

/// The system's: `LAPolicy.deviceOwnerAuthenticationWithBiometrics` on the context of an `LAAuthenticationView`.
@MainActor
final class SystemEmbeddedTouchID: EmbeddedTouchID {
  /// Only where Touch ID can answer now: a sensor (not a closed lid with no Touch ID keyboard), a finger enrolled, and not
  /// locked out. Elsewhere the lock asks with the system's sheet (`.deviceOwnerAuthentication`). `controlSize`: the
  /// glyph's (`.regular` 64 pt, `.small` 32 pt).
  static func make(controlSize: NSControl.ControlSize) -> SystemEmbeddedTouchID? {
    let context = LAContext()
    guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return nil }
    return SystemEmbeddedTouchID(context: context, controlSize: controlSize)
  }

  static var isAvailable: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) }

  /// macOS's Touch ID view as Dew shows it: its shake is Dew's (`DewAuthenticationView`).
  static func systemView(context: LAContext, controlSize: NSControl.ControlSize) -> LAAuthenticationView {
    DewAuthenticationView(context: context, controlSize: controlSize)
  }

  private let context: LAContext
  let view: NSView

  private init(context: LAContext, controlSize: NSControl.ControlSize) {
    self.context = context
    view = TouchIDGlyph(content: Self.systemView(context: context, controlSize: controlSize),
                        size: TouchIDGlyph.size(for: controlSize))
  }

  func evaluate(reason: String) async -> EmbeddedTouchIDResult {
    let result: (Bool, LAError.Code?) = await withCheckedContinuation { continuation in
      context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { ok, error in
        continuation.resume(returning: (ok, (error as? LAError)?.code))
      }
    }
    if result.0 { return .unlocked }
    return EmbeddedTouchIDResult.outcome(of: result.1)
  }

  func stop() { context.invalidate() }
}

/// The Touch ID glyph, as macOS draws it in an `LAAuthenticationView` (its own color; Dew doesn't tint it): 64 pt on
/// the lock, 32 pt in the sign-in cards' Touch ID strip and on the highlighted row of a field's list (`ListTouchID`).
/// Always at its own size on screen: macOS's view cancels its wait at any other. `content` is the system's live glyph, or
/// between waits and in E2E the `touchid` symbol drawn as the system's glyph looks.
@MainActor
final class TouchIDGlyph: NSView {
  let size: CGFloat
  private let content: NSView
  /// Holds `content`: masked while a copy of macOS's glyph stands in for it (`standIn`), so one picture shows at a time.
  /// A mask, not `isHidden` or `alphaValue`, which macOS's view reads as not shown and pauses its wait for.
  private let holder = NSView()
  /// macOS's own view's size, read once: asking it again (`fittingSize`) mid-animation re-solves its layout.
  private var systemSize: CGSize?

  static func size(for controlSize: NSControl.ControlSize) -> CGFloat { controlSize == .small ? 32 : 64 }

  init(content: NSView, size: CGFloat) {
    self.content = content
    self.size = size
    super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
    wantsLayer = true
    // Design exception R4: the system's Touch ID glyph is round, and so is Dew's own picture of it, clipped round, on the
    // lock, in the sign-in cards and on a list's row (design rule X17). macOS's live view isn't clipped: it draws its
    // own round glyph, and its animations (a finger it doesn't know) move past that circle, as in its own sheet.
    if !(content is LAAuthenticationView) {
      layer?.cornerRadius = size / 2
      layer?.masksToBounds = true
    }
    holder.wantsLayer = true
    addSubview(holder)
    holder.addSubview(content)
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityLabel("Touch ID")
  }

  /// The glyph when no system view is waiting: the `touchid` symbol in the system glyph's color and size.
  static func resting(size: CGFloat) -> TouchIDGlyph {
    let resting = NSImageView()
    resting.image = NSImage(systemSymbolName: "touchid", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: size * 0.8, weight: .regular).applying(.init(paletteColors: [.systemRed])))
    resting.imageScaling = .scaleProportionallyUpOrDown
    return TouchIDGlyph(content: resting, size: size)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    // The system's view keeps its own size (its constraints undo another frame): centered. The stand-in fills the slot.
    // Set only when it changes: a layout pass while macOS animates leaves its view alone.
    if content is LAAuthenticationView, systemSize == nil {
      let natural = content.fittingSize
      if natural.width > 0, natural.height > 0 { systemSize = natural }
    }
    let fit = systemSize ?? bounds.size
    let frame = CGRect(x: (bounds.width - fit.width) / 2, y: (bounds.height - fit.height) / 2, width: fit.width, height: fit.height)
    if holder.frame != bounds { holder.frame = bounds }
    if content.frame != frame { content.frame = frame }
  }

  /// What shows in the glyph's place while its live view paints its own (it starts empty).
  enum Standing {
    /// The live view.
    case live
    /// macOS's glyph as it last drew it: the copy shows and the live view is masked, so the glyph neither blinks out
    /// nor shows twice.
    case copy(NSImage)
    /// Nothing of the glyph's: no copy yet (macOS hasn't drawn once), so the row keeps drawing ⏎ there (design rule M6).
    case nothing
  }

  /// Shows `standing` in one change. The live view is masked, not hidden: macOS reads `isHidden` and `alphaValue` as not
  /// shown and pauses its wait.
  func show(_ standing: Standing) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    standingIn?.removeFromSuperview()
    standingIn = nil
    switch standing {
    case .live:
      holder.layer?.mask = nil
    case .copy(let image):
      let view = NSImageView(image: image)
      view.imageScaling = .scaleNone
      view.frame = bounds
      addSubview(view, positioned: .above, relativeTo: holder)
      standingIn = view
      holder.layer?.mask = CALayer()
    case .nothing:
      holder.layer?.mask = CALayer()
    }
    CATransaction.commit()
  }
  private var standingIn: NSImageView?

  /// Nothing of the glyph shows yet: whoever lays it out draws ⏎ in its place.
  var showsNothing: Bool { standingIn == nil && holder.layer?.mask != nil }

  /// The copy and the live view both show (the specs check never).
  var showsTwoPictures: Bool { standingIn != nil && holder.layer?.mask == nil }

  /// How much of the glyph its content (macOS's view, or the picture standing in for it) has drawn so far.
  var contentInk: Int { SystemTouchIDLook.ink(drawnBy: content) }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// macOS's Touch ID view with Dew's shake for a finger it doesn't know. macOS's own (the animation its view adds as
/// `shake`) is a linear ±10 pt sweep, three times in 0.35 s, the same on a 32 pt glyph as on a large sheet: it reads as
/// sliding side to side. Dew's is a damped spring (`DewShake`). Only the animation macOS adds under that key is swapped:
/// should macOS name it otherwise, its own shake shows, unchanged.
@MainActor
final class DewAuthenticationView: LAAuthenticationView {
  override func makeBackingLayer() -> CALayer { ShakeSwappingLayer() }

  /// The view's layer: macOS's shake comes in as an animation keyed `shake`; Dew's goes in its place.
  final class ShakeSwappingLayer: CALayer {
    override init() { super.init() }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { super.init(coder: coder) }

    override func add(_ animation: CAAnimation, forKey key: String?) {
      guard key == DewShake.key else { return super.add(animation, forKey: key) }
      super.add(DewShake.animation(), forKey: key)
    }
  }
}

/// Dew's shake for a Touch ID glyph a finger it doesn't know touched: a few quick sideways swings, each smaller, settling
/// in about 0.4 s, the motion of the shared spring (`Animation.spring`, design rule M1) kicked from rest, at most 4 pt.
/// Under Reduce Motion, or with Allow Animations off, a short dip in opacity instead of any move (design rules M7, M1).
/// Plays at the app's length (`Motion.duration`).
enum DewShake {
  /// The key macOS's Touch ID view adds its shake under.
  static let key = "shake"
  /// The furthest it swings, either side.
  static let amplitude: CGFloat = 4
  /// The spring: quick and lightly damped, so it swings a few times and settles in about 0.4 s.
  static let spring = Animation.spring(response: 0.16, dampingFraction: 0.3)
  static let length: Double = 0.4

  static func animation() -> CAAnimation {
    if Motion.reduceMotion || !Motion.animationsAllowed {
      let dip = CAKeyframeAnimation(keyPath: "opacity")
      dip.values = [1, 0.35, 1]
      dip.keyTimes = [0, 0.5, 1]
      dip.duration = Motion.duration(0.15)
      return dip
    }
    let shake = CAKeyframeAnimation(keyPath: "position.x")
    shake.values = offsets().map { $0 as NSNumber }
    shake.calculationMode = .linear
    shake.isAdditive = true
    shake.duration = Motion.duration(length)
    return shake
  }

  /// Where it is over `length`, 120 times a second: x(t) = a·e^(−ζω₀t)·sin(ω_d·t), the spring's motion from rest with a
  /// kick, scaled so its first swing reaches `amplitude`; ends at 0.
  static func offsets() -> [Double] {
    guard case let .spring(mass, stiffness, damping) = spring.curve else { return [0] }
    let w0 = (stiffness / mass).squareRoot()
    let zeta = damping / (2 * (stiffness * mass).squareRoot())
    let wd = w0 * (1 - zeta * zeta).squareRoot()
    let peak = atan(wd / (zeta * w0)) / wd
    let scale = Double(amplitude) / (exp(-zeta * w0 * peak) * sin(wd * peak))
    let steps = Int(length * 120)
    return (0...steps).map { i in
      i == steps ? 0 : scale * exp(-zeta * w0 * Double(i) / 120) * sin(wd * Double(i) / 120)
    }
  }
}


/// macOS's own Touch ID glyph as its view last drew it during a wait, per size: a glyph that rests between waits looking
/// exactly like the live one (art, size, color, place). macOS draws nothing in its view outside a wait, so Dew's
/// `touchid` symbol, the only other picture of it, differs from it in all four.
@MainActor
enum SystemTouchIDLook {
  /// The latest kept at each size, and how much of it is glyph (`ink`).
  private static var latest: [Int: (image: NSImage, ink: Int)] = [:]

  /// Keeps what `glyph` (the live glyph of a wait going now, in a window) draws, once macOS has drawn it.
  static func remember(_ glyph: TouchIDGlyph) {
    // Not yet drawn (macOS fills its view a moment after the wait starts): keep the last one.
    guard let (rep, ink) = drawing(of: glyph), ink > 20 else { return }
    let image = NSImage(size: glyph.bounds.size)
    image.addRepresentation(rep)
    latest[Int(glyph.size)] = (image, ink)
  }

  /// The glyph as macOS last drew it at `size`, and its ink; nil until it has.
  static func copy(size: CGFloat) -> (image: NSImage, ink: Int)? { latest[Int(size)] }

  /// Forgets every copy (tests: a run's first wait, before macOS has drawn).
  static func forget() { latest = [:] }

  /// Pixels of glyph `view` draws, sampled every other one.
  static func ink(drawnBy view: NSView) -> Int { drawing(of: view)?.1 ?? 0 }

  private static func drawing(of view: NSView) -> (NSBitmapImageRep, Int)? {
    guard view.window != nil, view.bounds.width > 0, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
    view.cacheDisplay(in: view.bounds, to: rep)
    var ink = 0
    for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
      for x in stride(from: 0, to: rep.pixelsWide, by: 2) where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 { ink += 1 }
    }
    return (rep, ink)
  }

  /// A glyph that draws `image` exactly where the live one draws.
  static func glyph(_ image: NSImage, size: CGFloat) -> TouchIDGlyph {
    let view = NSImageView(image: image)
    view.imageScaling = .scaleNone
    return TouchIDGlyph(content: view, size: size)
  }
}

/// One Touch ID wait in a Dew view, the glyph's whole life there: Settings' lock and the sign-in cards share it. It
/// waits only while its view shows in a visible window and, where macOS answers only the app in front, Dew is active
/// and that window isn't covered; it ends when the view hides, leaves its window or Dew goes to the background, and
/// starts again when they come back. A stop macOS answers after Dew is back in front starts one new wait, never a loop.
/// Each wait is a new session (`PasswordsAuthenticating.embeddedTouchID(controlSize:)`): a context can't be evaluated
/// twice.
@MainActor
final class TouchIDWait {
  /// What an arm found (`onArmed`): Touch ID can't answer on this Mac now, the glyph rests until a wait can run, or
  /// a wait started.
  enum Armed { case unavailable, resting, waiting }

  /// The view the glyph shows in.
  private weak var host: NSView?
  /// Who answers Touch ID; nil: the password way only.
  var authenticator: () -> (any PasswordsAuthenticating)? = { nil }
  /// The words Touch ID is asked with (macOS keeps them; the glyph shows none).
  var reason: () -> String = { "" }
  /// A finger the Mac knows.
  var onRecognized: (() -> Void)?
  /// Touch ID gave up while it showed (too many unknown fingers, locked out, the sensor went away).
  var onGaveUp: (() -> Void)?
  /// The glyph or `usesTouchID` changed: lay out again.
  var onChange: (() -> Void)?
  /// Every arm while the view shows, with what it found.
  var onArmed: ((Armed) -> Void)?
  /// A stop macOS answers while the view still shows starts one new wait (a quick switch away and back). False: it
  /// doesn't, and the next wait starts only when the owner arms again or Dew comes back to the front (the list's, so a
  /// wait macOS cancels isn't put up again and again).
  var restartsAfterStop = true
  /// No wait while the system's sheet shows (Use password): the owner sets it around the sheet.
  var paused = false {
    didSet {
      guard paused != oldValue else { return }
      if paused { stop() } else { arm() }
    }
  }

  /// Touch ID is offered (the glyph and Use password); false: the password way alone.
  private(set) var usesTouchID = false
  /// Touch ID gave up while the view showed: the password until it shows anew.
  private(set) var passwordOnly = false
  private var session: (any EmbeddedTouchID)? {
    didSet {
      guard (session == nil) != (oldValue == nil) else { return }
      Self.waits.removeAll { $0.wait == nil }
      if session != nil, !Self.waits.contains(where: { $0.wait === self }) { Self.waits.append(WeakWait(self)) }
      NotificationCenter.default.post(name: Self.liveChanged, object: nil)
    }
  }
  /// Every wait that has waited, app-wide (weakly: one that goes counts no more). macOS answers one wait at a time, so
  /// the list's (`ListTouchID`) holds off while another is going.
  private static var waits: [WeakWait] = []
  private final class WeakWait {
    weak var wait: TouchIDWait?
    init(_ wait: TouchIDWait) { self.wait = wait }
  }
  /// Posted when a wait starts or ends.
  static let liveChanged = Notification.Name("TouchIDWait.liveChanged")
  /// A wait other than this one is going.
  var othersWaiting: Bool { Self.waits.contains { $0.wait !== self && $0.wait?.isWaiting == true } }
  private let restingGlyph: TouchIDGlyph
  private var restartsLeft = 1
  private let observers = Observers()
  /// The glyph's size: `.regular` (64 pt) on the lock, `.small` (32 pt) in a card's strip.
  let controlSize: NSControl.ControlSize

  init(host: NSView, controlSize: NSControl.ControlSize = .regular) {
    self.host = host
    self.controlSize = controlSize
    restingGlyph = TouchIDGlyph.resting(size: TouchIDGlyph.size(for: controlSize))
  }

  /// The wait Touch ID just gave up on, kept showing through its shake (`DewShake.length`): macOS ends the wait together
  /// with the finger it didn't know, so the glyph going at once would cut that finger's shake off.
  private var holding: (any EmbeddedTouchID)?

  /// The glyph to show: live while a wait is going (and through the last shake), at rest between waits; nil when Touch
  /// ID isn't offered.
  var glyph: TouchIDGlyph? { usesTouchID ? (((session ?? holding)?.view as? TouchIDGlyph) ?? restingGlyph) : nil }
  var isWaiting: Bool { session != nil }
  /// The live glyph shows: a wait is going, or the one Touch ID gave up on is still shaking.
  var showsLive: Bool { session != nil || holding != nil }

  // MARK: The host's life (call from the view's overrides)

  func hostWillMove(toWindow newWindow: NSWindow?) {
    observers.clear()
    if newWindow == nil { stop(); passwordOnly = false }
  }

  func hostDidMoveToWindow() {
    guard let window = host?.window else { return }
    // Back in front (Touch ID stops while Dew is in the background), or its window shown again: wait again. Dew in the
    // background, or its window covered or put away: the wait ends.
    let center = NotificationCenter.default
    let watched: [(NSNotification.Name, AnyObject?)] = [(NSApplication.didBecomeActiveNotification, nil),
                                                         (NSApplication.didResignActiveNotification, nil),
                                                         (NSWindow.didBecomeKeyNotification, window),
                                                         (NSWindow.didChangeOcclusionStateNotification, window)]
    for (name, object) in watched {
      let cameToFront = name == NSApplication.didBecomeActiveNotification || name == NSWindow.didBecomeKeyNotification
      observers.list.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          if cameToFront { self.restartsLeft = 1 }
          if self.canWait { self.arm() } else { self.stop() }
        }
      })
    }
    arm()
  }

  func hostDidHide() {
    stop()
    passwordOnly = false
  }

  func hostDidUnhide() { arm() }

  /// The view shows anew (a card's Touch ID step begins): Touch ID is offered again even after it gave up.
  func reset() {
    stop()
    passwordOnly = false
    restartsLeft = 1
  }

  // MARK: Waiting

  /// A wait can run: the view shows in a visible window and, where macOS answers only the app in front, Dew is active
  /// and its window isn't covered.
  private var canWait: Bool {
    guard let host, let window = host.window, window.isVisible, !host.isHiddenOrHasHiddenAncestor else { return false }
    guard authenticator()?.embeddedTouchIDNeedsFront ?? true else { return true }
    return NSApp.isActive && window.occlusionState.contains(.visible)
  }

  /// Starts a wait while the view shows, unless one is going, the sheet is up, or Touch ID gave up. In the background
  /// the glyph rests until Dew comes to the front.
  func arm() {
    // Not while the wait Touch ID gave up on still shakes: its end decides what comes next.
    guard session == nil, holding == nil, !paused, let host, let window = host.window, window.isVisible,
          !host.isHiddenOrHasHiddenAncestor else { return }
    guard !passwordOnly, let authenticator = authenticator(), authenticator.canUseEmbeddedTouchID else {
      setUses(false)
      onArmed?(.unavailable)
      return
    }
    setUses(true)
    guard canWait else {
      onArmed?(.resting)
      return
    }
    guard let session = authenticator.embeddedTouchID(controlSize: controlSize) else {
      // Gone between the check and the wait (a Touch ID keyboard unplugged): the password.
      setUses(false)
      onArmed?(.unavailable)
      return
    }
    self.session = session
    onChange?()
    onArmed?(.waiting)
    Task { @MainActor [weak self] in
      let result = await session.evaluate(reason: self?.reason() ?? "")
      guard let self, self.session === session else { return }
      self.session = nil
      switch result {
      case .unlocked:
        self.onChange?()
        self.onRecognized?()
      case .usePassword:
        // The finger that made Touch ID give up shakes the glyph too: it stays for the shake, then the password.
        self.holding = session
        try? await Task.sleep(for: .seconds(Motion.duration(DewShake.length)))
        guard self.holding === session else { return }
        self.holding = nil
        self.passwordOnly = true
        self.setUses(false)
        self.onGaveUp?()
      case .stopped:
        self.onChange?()
        // Waits again when Dew comes back to the front or the view shows again. A stop that answers after Dew is back
        // in front (a quick switch away and back) starts one new wait now.
        if self.restartsAfterStop, self.restartsLeft > 0, self.canWait {
          self.restartsLeft -= 1
          self.arm()
        }
      }
    }
  }

  /// Ends the wait in progress, if any. One Touch ID gave up on and still shaking ends as given up, with no password asked
  /// (the view went, or Dew left the front).
  func stop() {
    if holding != nil {
      holding = nil
      passwordOnly = true
      setUses(false)
    }
    guard let session else { return }
    self.session = nil
    session.stop()
    onChange?()
  }

  private func setUses(_ uses: Bool) {
    usesTouchID = uses
    onChange?()
  }

  /// The notification tokens, removed when replaced or when the wait goes.
  private final class Observers {
    var list: [NSObjectProtocol] = []
    func clear() {
      for o in list { NotificationCenter.default.removeObserver(o) }
      list = []
    }
    deinit { for o in list { NotificationCenter.default.removeObserver(o) } }
  }
}

/// Touch ID inside one of Dew's sign-in cards (Dew's passkey card, Dew Agent's sign-in card), as the card's yes: a strip
/// carved into the card (`AgentInsetCardWell`, design rule G5), the system's glyph (32 pt) at its leading edge, then
/// what the touch does ("Save with Touch ID") and the password way: a quiet "Use Password" at the strip's trailing end,
/// or under the words in a narrow card ("Or use password"), and in a card whose strip is too narrow for the words and
/// "Use Password" side by side, so the words are never cut short. `ask` answers true for a recognized finger; the password
/// way, or Touch ID giving up or unavailable, asks with the system's sheet at once (Touch ID, Apple Watch or the Mac's
/// password) and answers with it; `cancel` answers false; `release` answers nil (the question goes on, asked
/// elsewhere). Waits only as `TouchIDWait` lets it (Dew in front, the card's window uncovered).
@MainActor
final class TouchIDCardPart: NSView, CornerPart {
  /// The password way at the strip's trailing end, or under the words (a narrow card).
  enum PasswordPlacement { case trailing, below }
  /// The card's choice: `.trailing` goes under the words at a width where both don't fit (`placement(width:)`).
  private let preferred: PasswordPlacement
  /// The placement shown now (its link is the one in the strip).
  private var placement: PasswordPlacement
  /// The part came into a window (true) or left it (false).
  var onShown: ((Bool) -> Void)?
  private let well: AgentInsetCardWell
  private let label = Label(labelWithString: "")
  /// The password way: `trailingLink` at the strip's end, `belowLink` under the words; only the placement's own shows.
  private let trailingLink: ModalTextButton
  private let belowLink: ModalTextButton
  /// `belowLink`'s words and font, for lining its ink up under the title's.
  private let belowWords: String
  private let belowFont: NSFont
  private var link: ModalTextButton { placement == .below ? belowLink : trailingLink }
  private let id: String
  /// The trailing way's words ("Use Password"): the whole strip's once Touch ID gave up.
  private let passwordWords: String
  /// What the touch does ("Save with Touch ID").
  var title: String {
    get { touchTitle }
    set {
      touchTitle = newValue
      if !gaveUp { label.stringValue = newValue }
      showPlacement(placement(width: bounds.width))
      needsLayout = true
    }
  }
  private var touchTitle: String
  /// Touch ID gave up while it asked (too many unknown fingers, locked out): the strip is a single "Use Password" row,
  /// no glyph and no "with Touch ID", the card's default (⏎ or a click opens macOS's prompt). Nothing opens by itself.
  private(set) var gaveUp = false {
    didSet { if gaveUp != oldValue { showGivenUp() } }
  }
  /// ⏎ beside "Use Password" once Touch ID gave up, drawn as a card button's key (Cancel's esc: `PromptCard`'s caps).
  private let returnKey = StillLayer()
  private let keyMonitor = Monitor()
  /// The row under the pointer, or held down (a card button's hover and press, design rule K2).
  private var hovering = false
  private var pressed = false
  /// The row's hover tint over the well.
  private let hoverTint = CALayer()

  /// The key monitor's token, removed when it changes and in `deinit` (the strip going with its card).
  private final class Monitor {
    var token: Any? { didSet { if let oldValue { NSEvent.removeMonitor(oldValue) } } }
    deinit { if let token { NSEvent.removeMonitor(token) } }
  }
  private lazy var wait: TouchIDWait = {
    let wait = TouchIDWait(host: self, controlSize: .small)
    // None once Touch ID gave up in this ask: the strip shown again (another tab and back) waits for nothing under the row.
    wait.authenticator = { [weak self] in self?.continuation == nil || self?.gaveUp == true ? nil : self?.authenticator }
    wait.reason = { [weak self] in self?.reason ?? "" }
    wait.onRecognized = { [weak self] in self?.finish(true) }
    // After the last finger's shake (`TouchIDWait`'s hold): the password row, which asks only when the person picks it.
    wait.onGaveUp = { [weak self] in self?.giveUp() }
    wait.onChange = { [weak self] in self?.showGlyph() }
    // Touch ID can't answer now (a Touch ID keyboard unplugged, locked out): the password row.
    wait.onArmed = { [weak self] armed in
      if armed == .unavailable, self?.continuation != nil { self?.giveUp() }
    }
    return wait
  }()
  private let resting = TouchIDGlyph.resting(size: TouchIDGlyph.size(for: .small))
  private var shown: NSView?
  private var authenticator: (any PasswordsAuthenticating)?
  /// The password way for this ask: the system's sheet, as the card's owner asks it (`ask`'s `sheet`).
  private var sheet: (@MainActor (String) async -> Bool)?
  /// The sheet while it shows: the card's no (or its request going away) takes it down where the asker can.
  private var sheetTask: Task<Bool, Never>?
  private var reason = ""
  private var continuation: CheckedContinuation<Bool?, Never>?
  /// Asks so far: the sheet's answer goes only to the ask it was opened in.
  private var asks = 0
  /// The system's sheet is up (the password way, or after Touch ID gave up).
  private(set) var sheetShows = false {
    didSet { if sheetShows != oldValue { onSheet?(sheetShows) } }
  }
  /// The system's sheet went up (true) or came down (false): what else the card offers waits meanwhile.
  var onSheet: ((Bool) -> Void)?

  /// `id`: the card's anchor; the part is `<id>.touchID`, its password way `<id>.usePassword`. `password`: the
  /// trailing way's words ("Use Password"); under the words it reads "Or use password" (`below`), as in a narrow card.
  init(app: AppState, id: String, title: String, password: String = "Use Password", below: String = "Or use password",
       placement: PasswordPlacement = .trailing) {
    self.id = id
    passwordWords = password
    touchTitle = title
    preferred = placement
    self.placement = placement
    well = AgentInsetCardWell(app: app)
    trailingLink = ModalTextButton(title: password, symbol: nil, spacing: 0, font: DewType.font(13))
    let font = DewType.font(12)
    belowWords = below
    belowFont = font
    belowLink = ModalTextButton(title: below, symbol: nil, spacing: 0, font: font)
    super.init(frame: .zero)
    addSubview(well)
    DewType.track(label, 13, weight: .semibold)
    label.textColor = .labelColor
    label.lineBreakMode = .byTruncatingTail
    label.stringValue = title
    addSubview(label)
    for way in [trailingLink, belowLink] {
      way.action = { [weak self] in self?.askWithSheet() }
      way.setAccessibilityIdentifier("\(id).usePassword")
      addSubview(way)
    }
    trailingLink.isHidden = placement == .below
    belowLink.isHidden = placement != .below
    wantsLayer = true
    hoverTint.cornerRadius = AgentInsetCardWell.cornerRadius
    hoverTint.isHidden = true
    returnKey.isHidden = true
    layer?.addSublayer(hoverTint)
    layer?.addSublayer(returnKey)
    ViewAnchors.tag(link, "\(id).usePassword")
    ViewAnchors.tag(self, "\(id).touchID")
    showLink()
    showGlyph()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// 10 pt above and below the glyph, or the words beside it when they're taller.
  var height: CGFloat { height(placement) }
  func height(width: CGFloat) -> CGFloat { height(placement(width: width)) }
  private func height(_ placement: PasswordPlacement) -> CGFloat {
    let words = ceil(label.intrinsicContentSize.height) + (placement == .below ? 2 + belowLink.fittingSize.height : 0)
    return 20 + max(TouchIDGlyph.size(for: .small), words)
  }

  /// Where the password way goes at `width`: the card's choice, or under the words when the words and the trailing way
  /// don't both fit beside the glyph.
  func placement(width: CGFloat) -> PasswordPlacement {
    guard preferred == .trailing, width > 0 else { return preferred }
    let needed = 12 + TouchIDGlyph.size(for: .small) + 10 + ceil(label.intrinsicContentSize.width) + 8
      + trailingLink.fittingSize.width + 12
    return width >= needed ? .trailing : .below
  }

  /// Shows `placement`'s password way (its link takes the anchor).
  private func showPlacement(_ new: PasswordPlacement) {
    guard new != placement else { return }
    if !gaveUp { ViewAnchors.untag(link, id: "\(id).usePassword") }
    placement = new
    trailingLink.isHidden = gaveUp || new == .below
    belowLink.isHidden = gaveUp || new != .below
    if !gaveUp { ViewAnchors.tag(link, "\(id).usePassword") }
    showLink()
  }

  /// Touch ID gave up while the card asks: the password row (after its last shake), unless the sheet is up already.
  private func giveUp() {
    guard continuation != nil, !sheetShows else { return }
    gaveUp = true
  }

  /// The strip as the "Use Password" row, or back to Touch ID (a new ask): the row takes the password way's anchor.
  private func showGivenUp() {
    ViewAnchors.untag(link, id: "\(id).usePassword")
    ViewAnchors.untag(self, id: "\(id).usePassword")
    label.stringValue = gaveUp ? passwordWords : touchTitle
    trailingLink.isHidden = gaveUp || placement == .below
    belowLink.isHidden = gaveUp || placement != .below
    returnKey.isHidden = !gaveUp
    if !gaveUp { hovering = false; pressed = false }
    ViewAnchors.tag(gaveUp ? self : link, "\(id).usePassword")
    // VoiceOver: the row is one button, its words its label (the words and the key not read again), while it asks.
    label.setAccessibilityElement(!gaveUp)
    showAsButton()
    watchReturn()
    showGlyph()
    showLink()
    drawKey()
  }

  /// The row is a button only while its question is open.
  private func showAsButton() {
    let button = gaveUp && continuation != nil
    setAccessibilityElement(button)
    setAccessibilityRole(button ? .button : nil)
    setAccessibilityLabel(button ? passwordWords : nil)
  }

  /// ⏎ in the label's ink at half strength, full while hovered, as a card button draws its key; the hover tint.
  private func drawKey() {
    guard gaveUp else { hoverTint.isHidden = true; return }
    let ink = NSColor.labelColor.withAlphaComponent(hovering ? 1 : 0.5)
    let scale = window?.backingScaleFactor ?? 2
    if let image = SymbolImages.image(Keycap.symbol("return"), pointSize: 13, weight: .bold, color: ink,
                                      appearance: effectiveAppearance, scale: scale) {
      image.apply(to: returnKey)
      returnKey.bounds.size = image.size
    }
    effectiveAppearance.performAsCurrentDrawingAppearance {
      hoverTint.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
    }
    hoverTint.isHidden = !(hovering && continuation != nil && !sheetShows)
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    drawKey()
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    // Pointer action: none — the hover look
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) {
    hovering = gaveUp
    drawKey()
  }

  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) {
    hovering = false
    drawKey()
  }

  /// Pressed in: a card button's press (it goes down a little), the sheet on the release inside.
  private func setPressed(_ on: Bool) {
    guard pressed != on, let layer else { return }
    pressed = on
    let scale: CGFloat = on ? 0.98 : 1
    let transform = PeekSpring.transform(scale: CGSize(width: scale, height: scale), of: layer, size: bounds.size)
    LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: transform),
                        animation: AnimationPolicy.app(on ? .interactiveSpring() : .spring(response: 0.2, dampingFraction: 0.3)))
  }

  /// ⏎ picks the "Use Password" row while it shows and the card takes the keys, never while the person types in a field
  /// of Dew's (Dew Agent's message field beside its card).
  private func watchReturn() {
    keyMonitor.token = nil
    guard gaveUp, window != nil else { return }
    keyMonitor.token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, let window = self.window, event.window === window, event.keyCode == 36 || event.keyCode == 76,
            event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
            self.gaveUp, self.continuation != nil, !self.sheetShows, !self.isHiddenOrHasHiddenAncestor else { return event }
      if PageCardsLayerView.containing(self) != nil {
        // A page's card: only the one that takes the keys, never while a field of Dew's has them.
        guard PageCardsLayerView.takesKeys(self) else { return event }
        if let editor = window.firstResponder as? NSTextView, editor.isEditable { return event }
      } else if AgentAskCard.personIsTyping(in: window) {
        // Dew Agent's card beside the pages: a key typed in a page or a field is the person's there.
        return event
      }
      self.askWithSheet()
      return nil
    }
  }

  // Pointer action: none — a button (the Use Password row)
  override func mouseDown(with event: NSEvent) {
    guard gaveUp, continuation != nil, !sheetShows else { return super.mouseDown(with: event) }
    setPressed(true)
  }

  // Pointer action: none — a button (the Use Password row)
  override func mouseUp(with event: NSEvent) {
    guard pressed else { return super.mouseUp(with: event) }
    setPressed(false)
    if bounds.contains(convert(event.locationInWindow, from: nil)) { askWithSheet() }
  }

  override func accessibilityPerformPress() -> Bool {
    guard gaveUp, continuation != nil else { return false }
    askWithSheet()
    return true
  }
  override var fittingSize: NSSize { NSSize(width: 240, height: height) }

  /// How far in from where `text`'s words start its first letter's ink begins in `font` (the glyph's left side
  /// bearing): 0 without one.
  private static func inkInset(_ text: String, _ font: NSFont?) -> CGFloat {
    guard let font, let first = text.first else { return 0 }
    var units = Array(String(first).utf16)
    var glyphs = [CGGlyph](repeating: 0, count: units.count)
    guard CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count) else { return 0 }
    return CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, nil, 1).minX
  }
  /// A touch is being waited for or the sheet asks: the card's question is open.
  var isAsking: Bool { continuation != nil }
  var isWaiting: Bool { wait.isWaiting }

  /// Waits for a touch (or the sheet's answer) with `reason`, macOS's words for it: Touch ID through `authenticator`'s
  /// embedded wait, the password way through `sheet` (the passkey card's: the store's own sheet verifier, which goes
  /// when the request is canceled and never says yes on a Mac that can't verify; Dew Agent's: the password manager's).
  /// nil: released unanswered.
  func ask(reason: String, authenticator: any PasswordsAuthenticating,
           sheet: @escaping @MainActor (String) async -> Bool) async -> Bool? {
    if let continuation {
      self.continuation = nil
      continuation.resume(returning: nil)
    }
    self.authenticator = authenticator
    self.sheet = sheet
    self.reason = reason
    asks += 1
    gaveUp = false
    return await withCheckedContinuation { continuation in
      self.continuation = continuation
      showLink()
      wait.reset()
      wait.paused = false
      wait.arm()
    }
  }

  /// The card's no (Cancel, Don't allow) or its request went away: false, the wait ends.
  func cancel() { finish(false) }

  /// Stops asking without an answer (another view of the same question asks now, or the card left its window). Not
  /// while the sheet shows: its answer is this ask's. False when it didn't.
  @discardableResult
  func release() -> Bool {
    guard !sheetShows else { return false }
    finish(nil)
    return true
  }

  private func askWithSheet() {
    guard continuation != nil, !sheetShows, let sheet else { return }
    sheetShows = true
    wait.paused = true
    showLink()
    let reason = reason
    let asking = asks
    let task = Task { @MainActor in await sheet(reason) }
    sheetTask = task
    Task { @MainActor [weak self] in
      let ok = await task.value
      guard let self, self.asks == asking else { return }
      // The sheet's answer is for the question it was opened for.
      self.sheetTask = nil
      self.sheetShows = false
      self.finish(ok)
    }
  }

  private func finish(_ ok: Bool?) {
    guard let continuation else { return }
    self.continuation = nil
    wait.paused = true
    sheetTask?.cancel()
    sheetTask = nil
    sheetShows = false
    sheet = nil
    continuation.resume(returning: ok)
    showGlyph()
    showLink()
  }

  /// The password way: full ink while the card asks, dimmed outside an ask or while the sheet shows (the row too).
  private func showLink() {
    let live: CGFloat = continuation != nil && !sheetShows ? 1 : 0.5
    for way in [trailingLink, belowLink] { way.alphaValue = live }
    guard gaveUp else { label.alphaValue = 1; return }
    label.alphaValue = live
    returnKey.opacity = Float(live)
    showAsButton()
    drawKey()
  }

  private func showGlyph() {
    // No glyph once Touch ID gave up: neither macOS's nor Dew's picture of it.
    guard !gaveUp else {
      shown?.removeFromSuperview()
      shown = nil
      needsLayout = true
      return
    }
    let glyph: NSView = wait.glyph ?? resting
    needsLayout = true
    guard glyph !== shown else { return }
    shown?.removeFromSuperview()
    addSubview(glyph)
    shown = glyph
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    wait.hostWillMove(toWindow: newWindow)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    wait.hostDidMoveToWindow()
    watchReturn()
    onShown?(window != nil)
  }

  override func viewDidHide() {
    super.viewDidHide()
    wait.hostDidHide()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    wait.hostDidUnhide()
  }

  override func layout() {
    super.layout()
    showPlacement(placement(width: bounds.width))
    well.frame = bounds
    let g = TouchIDGlyph.size(for: .small)
    // Only when it changes: the glyph is macOS's own view while it waits.
    let glyphFrame = CGRect(x: 12, y: ((bounds.height - g) / 2).rounded(), width: g, height: g)
    if shown?.frame != glyphFrame { shown?.frame = glyphFrame }
    let t = ceil(label.intrinsicContentSize.height)
    if gaveUp {
      // The row: its words where the glyph was, ⏎ 15 pt in from the end (a card button's key).
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      hoverTint.frame = bounds
      let k = returnKey.bounds.size
      returnKey.frame = CGRect(x: bounds.width - 15 - k.width, y: ((bounds.height - k.height) / 2).rounded(), width: k.width, height: k.height)
      CATransaction.commit()
      label.frame = CGRect(x: 12, y: ((bounds.height - t) / 2).rounded(), width: max(0, returnKey.frame.minX - 8 - 12), height: t)
      return
    }
    let x = 12 + g + 10
    let l = link.fittingSize
    switch placement {
    case .trailing:
      link.frame = CGRect(x: bounds.width - 12 - l.width, y: ((bounds.height - l.height) / 2).rounded(), width: l.width, height: l.height)
      label.frame = CGRect(x: x, y: ((bounds.height - t) / 2).rounded(), width: max(0, link.frame.minX - 8 - x), height: t)
    case .below:
      let stack = t + 2 + l.height
      let top = ((bounds.height - stack) / 2).rounded()
      label.frame = CGRect(x: x, y: top, width: max(0, bounds.width - 12 - x), height: t)
      // One leading edge for the two lines, on their ink (design rule S5): the title's words start 2 pt inside its
      // label (its cell's inset) and the link's at its own edge (`ModalTextButton` takes its label's inset back); each
      // first letter's ink then starts its side bearing further in, as its font draws it ("S" and "A" at 13 pt
      // semibold, "O" at 12 pt), so the link moves by the difference, to the nearest pixel.
      let scale = window?.backingScaleFactor ?? 2
      let lx = ((x + 2 + Self.inkInset(label.stringValue, label.font) - Self.inkInset(belowWords, belowFont)) * scale).rounded() / scale
      link.frame = CGRect(x: lx, y: top + t + 2, width: min(l.width, max(0, bounds.width - 12 - lx)), height: l.height)
    }
  }
}
