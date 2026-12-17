import CoreGraphics
import Foundation

/// Two fingers sideways on the sidebar switch to the next or previous workspace (Workspace row): one switch per
/// gesture, decided from AppKit's delivered scroll deltas, so a vertical scroll of the page list is never taken for a
/// swipe.
///
/// - The first 8 pt decide the axis: horizontal only when the sideways path is more than twice the vertical one,
///   vertical when it's the other way round, and vertical when it's still unclear after 16 pt. Vertical packets go on
///   to the list as they come; clearly sideways ones are eaten while deciding (none are held back and replayed).
/// - Locked sideways, it switches once the fingers have moved 44 pt net (going back before that cancels).
/// - The rest of the gesture and its momentum are eaten: no second switch, no list scrolling on the way out.
/// - Only phased, precise (trackpad / Magic Mouse) scrolls: a wheel mouse's sideways clicks don't switch.
///
/// Direction: `deltaX` as delivered (AppKit already applies natural scrolling). Content moving left (fingers left with
/// natural scrolling) is `deltaX < 0` and means the next workspace, the one on the right of the row.
public struct WorkspaceSwipeRecognizer: Equatable, Sendable {
  public enum GesturePhase: Equatable, Sendable { case began, changed, ended, cancelled, mayBegin, none }
  public enum MomentumPhase: Equatable, Sendable { case none, began, changed, ended }

  public enum Output: Equatable, Sendable {
    /// The event goes on to what's under the pointer.
    case passThrough
    /// The event is eaten.
    case consume
    /// Switch: +1 the next workspace, −1 the previous one (and the event is eaten).
    case commit(step: Int)
    /// Locked sideways (with `nativeTracking`): the fluid swipe (`WorkspaceSwipeTracker`) takes the gesture from this
    /// event on.
    case lock
  }

  enum State: Equatable, Sendable { case idle, pending, vertical, horizontal, committed, draining }

  public static let slop: CGFloat = 8
  public static let undecidedLimit: CGFloat = 16
  public static let commitDistance: CGFloat = 44

  private(set) var state: State = .idle
  private var pathX: CGFloat = 0
  private var pathY: CGFloat = 0
  private(set) var netX: CGFloat = 0
  private(set) var firstX: CGFloat = 0
  private(set) var firstMoveTime: TimeInterval?

  /// Brake only while a clear opposing movement is still deciding its axis. The usual 8 pt still
  /// decide whether to catch. A 3 pt packet can precede that decision by two display frames.
  func brakes(_ direction: CGFloat) -> Bool {
    nativeTracking && state == .pending && netX * direction < 0 && abs(netX) >= 3 && abs(netX) > 3 * pathY
  }

  /// True from the first finger packet until lift, including while the axis is still undecided.
  public var isTrackingFingers: Bool { state != .idle && state != .draining }
  private var sideways: Bool { state == .horizontal || state == .committed || state == .draining }

  /// Lock and hand over (`Output.lock`) instead of switching at 44 pt: the fluid, Spaces-like swipe
  /// (`WorkspaceSwipeTracker`). Off: the threshold switch (the system's "Swipe between pages" off, Reduce Motion).
  public var nativeTracking = false

  public init(nativeTracking: Bool = false) { self.nativeTracking = nativeTracking }

  public mutating func reset() {
    state = .idle
    pathX = 0
    pathY = 0
    netX = 0
    firstX = 0
    firstMoveTime = nil
  }

  public mutating func feed(dx: CGFloat, dy: CGFloat, phase: GesturePhase, momentum: MomentumPhase,
                            precise: Bool, at time: TimeInterval? = nil) -> Output {
    // Momentum beginning implies a lift even without a separate finger end. A trailing end alone can belong to
    // the previous gesture, so only let it clear a gesture already draining. A finger phase takes precedence.
    if phase == .none, momentum != .none {
      let eat = sideways
      if momentum == .began { state = eat ? .draining : .idle }
      if momentum == .ended, state == .draining { reset() }
      return eat ? .consume : .passThrough
    }
    // A terminal packet can have no precise delta. It still ends a gesture, but can't start one.
    guard precise || phase == .ended || phase == .cancelled else { return .passThrough }
    switch phase {
    case .mayBegin:
      return .passThrough
    case .began:
      reset()
      state = .pending
    case .none:
      // A phase-less event (a wheel mouse, or a stray one): not ours.
      return state == .committed || state == .horizontal ? .consume : .passThrough
    case .changed:
      if state == .idle || state == .draining {
        // A gesture whose began we didn't see (it started outside the sidebar, or before a reset): left alone.
        return state == .draining ? .consume : .passThrough
      }
    case .ended, .cancelled:
      if sideways {
        // Its momentum still to come is eaten.
        state = .draining
        return .consume
      }
      let out: Output = state == .pending && abs(dx) > abs(dy) ? .consume : .passThrough
      reset()
      return out
    }
    if nativeTracking, state == .pending, firstMoveTime == nil, dx != 0 {
      firstX = dx
      firstMoveTime = time
    }
    pathX += abs(dx)
    pathY += abs(dy)
    netX += dx
    switch state {
    case .pending:
      if pathX + pathY >= Self.slop {
        if pathX > 2 * pathY {
          state = .horizontal
        } else if pathY > 2 * pathX || pathX + pathY >= Self.undecidedLimit {
          state = .vertical
          return .passThrough
        }
      }
      if state == .pending { return abs(dx) > abs(dy) ? .consume : .passThrough }
      if nativeTracking {
        state = .committed
        return .lock
      }
      return commitIfFar()
    case .horizontal:
      return commitIfFar()
    case .committed, .draining:
      return .consume
    case .vertical, .idle:
      return .passThrough
    }
  }

  private mutating func commitIfFar() -> Output {
    guard abs(netX) >= Self.commitDistance else { return .consume }
    state = .committed
    return .commit(step: netX < 0 ? 1 : -1)
  }
}
