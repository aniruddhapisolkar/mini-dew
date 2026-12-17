import AppKit

/// One control's tooltip state (docs/app-ui.md): `DewToolTipSession` and `DewToolTipCenter` (timing, warm windows,
/// dismissal on clicks, keys, scrolls and window moves), behind a public face for the app module. The app draws the
/// bubble (`ToolTip`); this says when it shows.
@MainActor
public final class ToolTipState {
  private let session = DewToolTipSession()

  public init() {}

  /// The pointer came over the control or left it (`DewToolTipModifier.hoverChanged`).
  public func hover(_ inside: Bool, kind: DewToolTipKind, layer: DewToolTipLayer, inLane: Bool, hidden: Bool) {
    session.kind = kind
    session.layer = layer
    session.inLane = inLane
    session.hover(inside && !hidden)
  }

  // Observable: reading these in a `StateObservation` follows them.
  public var hovering: Bool { session.hovering }
  public var ready: Bool { session.ready }
  public var expired: Bool { session.expired }
  public var instant: Bool { session.instant }
  public var retries: Int { session.retries }

  /// `DewToolTipModifier.shouldShow`: `rowHovered` false (the list row it's in has lost the list's hover) keeps it down.
  public func shouldShow(rows: [DewToolTip], hidden: Bool, showWhen: Bool? = nil, rowHovered: Bool? = nil) -> Bool {
    (showWhen ?? session.hovering) && session.ready && !session.expired && !rows.isEmpty && !hidden && rowHovered != false
  }

  public var presented: Bool {
    get { session.presented }
    set { session.presented = newValue }
  }

  public var closeNow: (() -> Void)? {
    get { session.closeNow }
    set { session.closeNow = newValue }
  }

  public var leftPointer: ((ObjectIdentifier) -> Bool)? {
    get { session.leftPointer }
    set { session.leftPointer = newValue }
  }

  /// The pointer is on the control itself (`DewToolTipAnchor.Coordinator.pointerIsOnAnchor`): which of two bubbles stays.
  public var pointerIsOver: (() -> Bool)? {
    get { session.pointerIsOver }
    set { session.pointerIsOver = newValue }
  }

  /// One bubble at a time (`DewToolTipCenter.mayPresent`): this one is about to show while another is up. False: the
  /// other's control has the pointer and this one's doesn't, so this one doesn't show; true: the others go.
  public func mayPresent() -> Bool { DewToolTipCenter.shared.mayPresent(session) }

  /// Gone with no hover change (hidden, its window moved it from under the pointer).
  public func dismiss() { DewToolTipCenter.shared.dismiss(session) }

  /// Where the pointer is for the control, as the app's pointer check finds it (`DewToolTipPointer`).
  public enum Pointer: Equatable {
    /// On the control, with nothing over it there.
    case onControl
    /// Off the control (give or take the check's slack): it left, whether or not its hover's exit came yet.
    case left
    /// Where the control is, but it can't be seen there: covered, hidden, or gone with its window.
    case lost

    fileprivate var shared: DewToolTipPointer {
      switch self {
      case .onControl: .onControl
      case .left: .left
      case .lost: .lost
      }
    }
  }

  /// `DewToolTipPointer.found`: `control` is the control's frame in its window (nil when it is hidden or its window
  /// isn't visible), `pointer` the pointer in the same coordinates.
  public static func pointer(onControl: Bool, control: CGRect?, pointer: CGPoint, slack: CGFloat) -> Pointer {
    switch DewToolTipPointer.found(onControl: onControl, control: control, pointer: pointer, slack: slack) {
    case .onControl: .onControl
    case .left: .left
    case .lost: .lost
    }
  }

  /// What a check of the pointer found (`DewToolTipCenter.pointerChecked`): off the control is a leave, so the next
  /// button's tooltip still shows at once after a quick move that got there before this one's exit; covered, hidden or
  /// gone is a dismissal (the next one waits).
  public func pointerChecked(_ found: Pointer) { DewToolTipCenter.shared.pointerChecked(found.shared, session) }

  /// The control is gone.
  public func end() { session.end() }

  /// Why the last tooltip refused to show or went (`DewToolTipCenter.lastRefusal`, which the E2E tests print).
  public static func refuse(_ why: String) { DewToolTipCenter.shared.lastRefusal = why }

  /// Hidden-desktop test runs (`--e2e-background`): other windows aren't asked what's over a control (`DewToolTipAnchor`).
  public static var hiddenDesktopTest: Bool { DewToolTipCenter.hiddenDesktopTest }

  /// The bubbles fading out, as `DewToolTipCenter`'s do.
  private static var fading: [NSWindow] = []

  /// Fades a bubble out as `DewToolTipCenter.fadeOut` does (0.1 s, ordered out 120 ms after), in Core Animation: the
  /// bubble's layer opacity to 0, not the window's alpha. `flushFading` takes it away at once (the next bubble is
  /// showing). Whether the glass reads the same mid-fade needs a real screen.
  public static func fadeOut(_ window: NSWindow) {
    guard let view = window.contentView, let layer = view.layer else {
      window.orderOut(nil)
      return
    }
    fading.append(window)
    let from = layer.presentation()?.opacity ?? layer.opacity
    layer.removeAnimation(forKey: "dew.toolTip.fadeIn")
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = from
    fade.toValue = 0
    fade.duration = Motion.duration(0.1)  // `DewToolTipCenter`'s fade, at the app's length
    // `NSAnimationContext`'s default timing.
    fade.timingFunction = CAMediaTimingFunction(name: .default)
    view.alphaValue = 0
    layer.add(fade, forKey: "dew.toolTip.fadeOut")
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(Motion.duration(0.1) + 0.02))
      guard fading.contains(where: { $0 === window }) else { return }
      window.orderOut(nil)
      fading.removeAll { $0 === window }
    }
  }

  public static func flushFading() {
    for window in fading { window.orderOut(nil) }
    fading.removeAll()
  }

  // The center's bubble handling.
  public static func gate(_ window: NSWindow, _ layer: DewToolTipLayer) -> Bool { DewToolTipCenter.shared.gate(window, layer) }
}
