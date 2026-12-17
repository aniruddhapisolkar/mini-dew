import CoreGraphics

/// Where an agent's `dew ui` command last moved the pointer, while it counts as the pointer for Dew's own hover (a
/// sidebar row's …, which shows only while its row is hovered). With Dew in the background the person's real pointer is
/// in another app: without this, `dew ui click` on a row's … found no … there and clicked the row.
///
/// It counts from a move made while Dew is inactive until Dew becomes active, or the person's real pointer comes over
/// one of Dew's windows (moved from where it was at the agent's move, and over one of them now). The person using the
/// pointer elsewhere (another app, the desktop) leaves it: their work there between the agent's move and its click
/// mustn't undo the hover. It never moves the real pointer: only Dew's hover code reads it (`AgentHoverPointer`).
public struct AgentPointerState: Equatable, Sendable {
  /// The agent's point, in screen coordinates; nil when it doesn't count.
  public private(set) var point: CGPoint?
  /// The real pointer when the agent moved: a person's pointer resting over Dew's window behind theirs hasn't "come
  /// over" it.
  private var realAtMove: CGPoint?

  public init() {}

  public var counts: Bool { point != nil }

  /// An agent's move to `point`. With Dew active it doesn't count: the person's pointer is Dew's then.
  public mutating func moved(to point: CGPoint, real: CGPoint, appActive: Bool) {
    if appActive { clear(); return }
    self.point = point
    realAtMove = real
  }

  /// Checks it against the person: returns true when that ended it.
  /// - Parameters:
  ///   - real: the real pointer now (screen coordinates);
  ///   - realOverDew: whether one of Dew's windows is the frontmost window under it;
  ///   - appActive: whether Dew is the active app.
  @discardableResult
  public mutating func check(real: CGPoint, realOverDew: Bool, appActive: Bool) -> Bool {
    guard counts else { return false }
    guard appActive || (real != realAtMove && realOverDew) else { return false }
    clear()
    return true
  }

  private mutating func clear() {
    point = nil
    realAtMove = nil
  }
}
