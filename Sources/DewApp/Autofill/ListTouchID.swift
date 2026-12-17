import AppKit
import DewCore

/// Touch ID in a field's list (`SuggestionList`): the highlighted row a touch can pick (a login, a one-time code, a passkey
/// of Dew's, a card) shows the Touch ID glyph in ⏎'s place, and a touch picks that row and fills or signs in with no
/// other ask. ⏎ and a click work as before. The glyph follows the highlight at once; the wait for it starts once the
/// highlight has rested on the row (`settle`), and not in the list's first moments (`ListTouchPicking.touchArmableAt`).
///
/// One wait at a time (`TouchIDWait`, macOS's glyph in Dew's view, no sheet), only while the list shows in the key window
/// with Dew in front, no other Touch ID wait is going, and the person focused the field themselves
/// (`PasswordsController.Suggestion.byPerson`, read through `touchRow`). Each wait is armed for
/// one row by its identity (`ListTouchPicking.armTouch`): a touch is handed back to the list's controller, which picks
/// the row only if that arm is still the tab's and the row is still the highlighted one of the same list
/// (`ListTouchPicking.touched`); otherwise nothing is filled and the highlighted row is armed again. Rows a touch can't
/// pick, a Mac where Touch ID can't answer in Dew's view, and a list whose Touch ID gave up show ⏎.
@MainActor
final class ListTouchID {
  /// The glyph on the highlighted row: the cards' strip's 32 pt (`.small`), one of the sizes macOS draws its own at. Its
  /// view runs only at those: drawn at any other size on screen, macOS cancels every wait at once ("View did layout with
  /// invalid dimensions"), so it is never scaled.
  static let glyphSize: CGFloat = TouchIDGlyph.size(for: .small)
  /// Between the row's words and the glyph.
  static let glyphGap: CGFloat = 8
  /// How long the highlight rests on a row before its wait starts: arrowing through the list doesn't arm each row.
  static let settle: TimeInterval = 0.3

  private let picker: any ListTouchPicking
  private let tabID: UUID
  private let authenticator: () -> (any PasswordsAuthenticating)?
  /// Touch ID can answer in Dew's view on this Mac, read once per list (each read makes a context): Touch ID going away
  /// while it shows ends its wait as unavailable (`giveUp`).
  private let touchIDAvailable: Bool
  private let wait: TouchIDWait
  private weak var host: NSView?
  /// The arm the wait going now is for.
  private var armed: ListTouchArm?
  /// The highlighted row the glyph is on.
  /// The highlighted row the glyph is on, and the field it's on (`ListTouchPicking.touchFocus`).
  private var target: (row: ListTouchRow, focus: Int)?
  private var settleTask: Task<Void, Never>?
  /// Touch ID gave up in this list (too many unknown fingers, locked out), or can't answer: ⏎ from then on.
  private var gaveUp = false
  /// Between waits: macOS's own glyph as it last drew it (`SystemTouchIDLook`), and the image it was made from.
  private var resting: (image: NSImage, glyph: TouchIDGlyph)?
  private var rememberTask: Task<Void, Never>?
  private let observers = Observers()
  /// The glyph changed (a wait started or ended, Touch ID gave up), or a touch found its row gone: show the list again.
  var onChange: (() -> Void)?

  init(host: NSView, picker: any ListTouchPicking, tabID: UUID, authenticator: @escaping () -> (any PasswordsAuthenticating)?) {
    self.host = host
    self.picker = picker
    self.tabID = tabID
    self.authenticator = authenticator
    touchIDAvailable = authenticator()?.canUseEmbeddedTouchID == true
    wait = TouchIDWait(host: host, controlSize: .small)
    // Only `armNow` starts a wait, one live glyph per arm: a wait macOS ends isn't put up again until the list arms anew.
    wait.paused = true
    wait.restartsAfterStop = false
    wait.authenticator = authenticator
    wait.reason = { [weak self] in self?.reason ?? "" }
    wait.onRecognized = { [weak self] in self?.recognized() }
    wait.onGaveUp = { [weak self] in self?.giveUp() }
    wait.onArmed = { [weak self] armed in if armed == .unavailable { self?.giveUp() } }
    wait.onChange = { [weak self] in
      self?.rememberLook()
      self?.onChange?()
    }
  }

  /// The glyph the highlighted row shows in ⏎'s place: live while a wait is going, and while it settles, macOS's own
  /// glyph as it last drew it, so the two look the same. nil: ⏎, also before macOS has drawn its glyph once (Dew's own
  /// picture of it would differ from macOS's), and once a wait has ended with none after it (macOS ended it, or Dew isn't
  /// in front): a glyph there would promise a touch that does nothing.
  var glyph: TouchIDGlyph? {
    guard target != nil else { return nil }
    if wait.showsLive, let live = wait.glyph { return live }
    if armed != nil { return nil }
    return restingGlyph
  }

  private var restingGlyph: TouchIDGlyph? {
    guard let image = SystemTouchIDLook.copy(size: Self.glyphSize)?.image else { return nil }
    if let resting, resting.image === image { return resting.glyph }
    let glyph = SystemTouchIDLook.glyph(image, size: Self.glyphSize)
    resting = (image, glyph)
    return glyph
  }

  /// As a wait starts, macOS's new view is empty and paints its glyph a moment later: the copy of its glyph (the one
  /// the row showed while it settled) stands in for it until it has painted as much, or, before macOS has drawn once,
  /// the row keeps ⏎; then the live view shows and the stand-in goes in one change, and the copy is taken again from what
  /// macOS drew. One picture at a time: the glyph never blinks out, shows twice, nor changes weight as the wait starts.
  private func rememberLook() {
    rememberTask?.cancel()
    guard wait.isWaiting, let live = wait.glyph else { return }
    let copy = SystemTouchIDLook.copy(size: Self.glyphSize)
    live.show(copy.map { .copy($0.image) } ?? .nothing)
    let painted = copy.map { $0.ink * 9 / 10 } ?? 20
    rememberTask = Task { @MainActor [weak self, weak live] in
      for _ in 0..<40 {
        try? await Task.sleep(for: .seconds(0.05))
        guard !Task.isCancelled, let self, let live, self.wait.isWaiting, self.wait.glyph === live else {
          live?.show(.live)
          return
        }
        if live.contentInk >= painted { break }
      }
      guard !Task.isCancelled, let self, let live else { return }
      live.show(.live)
      // The row drew ⏎ while nothing of the glyph showed: it goes in the same step, never both at once.
      live.superview?.needsLayout = true
      live.superview?.layoutSubtreeIfNeeded()
      guard self.wait.isWaiting, self.wait.glyph === live, NSApp.isActive || self.authenticator()?.embeddedTouchIDNeedsFront == false
      else { return }
      SystemTouchIDLook.remember(live)
    }
  }

  private var usable: Bool { touchIDAvailable && !gaveUp }

  /// macOS's words for the touch (the glyph shows none).
  private var reason: String {
    switch armed?.row {
    case .code: "fill your one-time code on this page"
    case .passkey: "sign in with your passkey on this page"
    case .card: "fill your card on this page"
    case .login, nil: "fill your login on this page"
    }
  }

  /// The list changed (its rows or highlight): the glyph moves to the highlighted row at once, or goes; a new row's wait
  /// starts once the highlight has rested there.
  func update() {
    let next = (usable ? picker.touchRow(tabID: tabID) : nil).map { (row: $0, focus: picker.touchFocus(tabID: tabID)) }
    guard next?.row != target?.row || next?.focus != target?.focus else { return }
    target = next
    disarm()
    if next != nil { schedule() }
  }

  /// The list hides: no wait, no glyph.
  func stop() {
    disarm()
    target = nil
  }

  // MARK: The host's life (`SuggestionList`'s overrides)

  func hostWillMove(toWindow newWindow: NSWindow?) {
    observers.clear()
    if newWindow == nil { disarm() }
    wait.hostWillMove(toWindow: newWindow)
  }

  func hostDidMoveToWindow() {
    wait.hostDidMoveToWindow()
    guard let window = host?.window else { return }
    let center = NotificationCenter.default
    // Only in the key window: it waits again when the window is key again, and holds off while another wait is going.
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      observers.list.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.conditionsChanged() }
      })
    }
    observers.list.append(center.addObserver(forName: TouchIDWait.liveChanged, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.conditionsChanged() }
    })
    conditionsChanged()
  }

  func hostDidHide() { disarm() }

  func hostDidUnhide() { conditionsChanged() }

  // MARK: Waiting

  /// The list's window is key (where macOS answers only the app in front: E2E's stand-in answers in background runs)
  /// and no other Touch ID wait is going.
  private var canWaitHere: Bool {
    guard let host, let window = host.window, !host.isHiddenOrHasHiddenAncestor, !wait.othersWaiting else { return false }
    return window.isKeyWindow || authenticator()?.embeddedTouchIDNeedsFront == false
  }

  private func conditionsChanged() {
    if !canWaitHere {
      if armed != nil { disarm() }
    } else if target != nil, armed == nil, settleTask == nil {
      schedule()
    }
  }

  private func schedule() {
    settleTask?.cancel()
    let at = max(Date().addingTimeInterval(Self.settle), picker.touchArmableAt(tabID: tabID) ?? .distantPast)
    settleTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow)))
      guard !Task.isCancelled, let self else { return }
      self.settleTask = nil
      self.armNow()
    }
  }

  private func armNow() {
    guard let target, canWaitHere, picker.touchRow(tabID: tabID) == target.row, picker.touchFocus(tabID: tabID) == target.focus,
          let arm = picker.armTouch(tabID: tabID) else { return }
    armed = arm
    wait.paused = false
  }

  private func disarm() {
    settleTask?.cancel()
    settleTask = nil
    if armed != nil { picker.disarmTouch(tabID: tabID) }
    armed = nil
    wait.paused = true
  }

  private func recognized() {
    guard let arm = armed else { return }
    armed = nil
    wait.paused = true
    // The controller's check picks the row and fills, or nothing: then the row highlighted now is armed again.
    guard !picker.touched(arm) else { return }
    target = nil
    update()
    onChange?()
  }

  private func giveUp() {
    gaveUp = true
    stop()
    onChange?()
  }

  /// The notification tokens, removed when replaced or when the list goes.
  private final class Observers {
    var list: [NSObjectProtocol] = []
    func clear() {
      for o in list { NotificationCenter.default.removeObserver(o) }
      list = []
    }
    deinit { for o in list { NotificationCenter.default.removeObserver(o) } }
  }
}
