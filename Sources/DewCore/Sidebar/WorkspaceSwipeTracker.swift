import CoreGraphics
import Foundation

/// The fluid workspace swipe on the sidebar: a swipe still sliding is caught where it is, as a desktop Space is,
/// instead of jumping to where it was going. Dew's own tracker on the sidebar gesture's scroll
/// deltas, in place of AppKit's `trackSwipeEvent`, which starts every gesture at 0 and can be stopped but not resumed.
///
/// Positions are in workspaces: 0 the current one, −1 the next (the column moved left, fingers right to left with
/// natural scrolling), +1 the previous one.
///
/// - Following: the column moves with the fingers, one column per workspace; past a side with no workspace it moves
///   with a rubber band's resistance.
/// - Lift: a flick (`flickSpeed` or faster) goes to the next workspace in its direction; a slower lift goes to where the
///   column would coast (its place plus its speed times `projection`), rounded: a slow short drag goes back.
/// - Chains: a swipe caught on its way to a neighbor switches to it at once (`rebase`, nothing moves on screen), and a
///   flick the same way goes one further, so quick swipes keep going, one workspace each; a swipe back returns.
/// - Settling: a critically damped spring from the lift's speed to the target, at `slowSmooth`'s designed response
///   played at the app's length (`Motion.response`, design rule M1). It always finishes (`step`); it's stepped per
///   display frame, not handed to the render server, so a new gesture can catch it where it is.
/// - Caught: a new sideways gesture on the sidebar while it settles stops it where it is and follows the fingers from
///   there. A touch, a vertical scroll or a wheel's tick leaves it to land.
///
/// Times are passed in (the events' and the display's), so tests drive it with their own clock.
public struct WorkspaceSwipeTracker: Equatable, Sendable {
  public enum Phase: Equatable, Sendable { case idle, following, settling }

  /// How far ahead a slow lift's speed carries the column, in seconds of that speed.
  public static let projection: CGFloat = 0.12
  /// A lift this fast (workspaces per second) is a flick.
  public static let flickSpeed: CGFloat = 2
  /// The settling spring's designed response: `slowSmooth`'s (design rule M1, "Big reveal"); the app plays it at
  /// `Motion.response(settleResponse)`. The token is `Animation.slowSmoothResponse`
  /// (`DewCore/DesignSystem/Animation.swift`): the same number here until it moves to a plain type (`Motion`), when
  /// this reads it.
  public static let settleResponse: TimeInterval = 0.4
  /// Speed is read from the last 80 ms of finger motion; fingers still for 60 ms before lifting lift with none.
  public static let velocityWindow: TimeInterval = 0.08
  public static let restBeforeLift: TimeInterval = 0.06
  /// A flick's speed is capped (workspaces per second).
  public static let maxSpeed: CGFloat = 20
  /// The rubber band's reach past a side with no workspace (UIScrollView's curve, c = 0.55).
  public static let bandReach: CGFloat = 0.2
  /// Close enough to rest.
  static let restDistance: CGFloat = 0.002
  static let restSpeed: CGFloat = 0.02

  public private(set) var phase: Phase = .idle
  /// Where the column is now, in workspaces (what's drawn).
  public private(set) var position: CGFloat = 0
  /// The spring's target while settling.
  public private(set) var target: CGFloat = 0
  /// The column's speed while settling (workspaces per second).
  public private(set) var speed: CGFloat = 0
  /// The sides it may land on: −1 with a next workspace, +1 with a previous one, else 0.
  public private(set) var lower: CGFloat
  public private(set) var upper: CGFloat
  /// The spring's natural frequency (rad/s), 2π over its response.
  public let stiffness: CGFloat

  /// The fingers' place before the rubber band.
  private var raw: CGFloat = 0
  /// The way a caught swipe was going when it switched (`rebase`): a flick the same way goes one further.
  private var chain: Int = 0
  private var samples: [Sample] = []
  private var springTime: TimeInterval = 0
  private var lastFrame: TimeInterval = 0
  private var brakeRemaining: TimeInterval = 0
  private var springOffset: CGFloat = 0
  private var springRate: CGFloat = 0

  struct Sample: Equatable, Sendable {
    var time: TimeInterval
    var raw: CGFloat
  }

  /// `response`: the settling spring's response as played (the app passes `Motion.response(settleResponse)`).
  public init(hasPrevious: Bool, hasNext: Bool, response: TimeInterval) {
    lower = hasNext ? -1 : 0
    upper = hasPrevious ? 1 : 0
    stiffness = 2 * .pi / CGFloat(max(0.05, response))
  }

  // MARK: Following

  /// The fingers start moving the column (a new swipe at 0, or a caught one where it is).
  public mutating func follow(at time: TimeInterval) {
    raw = Self.unbanded(position, lower: lower, upper: upper)
    samples = [Sample(time: time, raw: raw)]
    speed = 0
    phase = .following
  }

  /// The fingers moved by `delta` workspaces (a scroll delta over the column's pitch).
  /// A packet that doesn't move (a lift's, or fingers at rest) records nothing: their rest shows in the time since the
  /// last move (`restBeforeLift`).
  public mutating func move(by delta: CGFloat, at time: TimeInterval) {
    guard phase == .following, delta != 0 else { return }
    raw += delta
    position = Self.banded(raw, lower: lower, upper: upper)
    samples.append(Sample(time: time, raw: raw))
    samples.removeAll { time - $0.time > Self.velocityWindow }
  }

  /// The fingers are at `place` (in workspaces, before the rubber band): tests and the debug hooks place them.
  public mutating func place(at place: CGFloat, at time: TimeInterval) {
    move(by: place - raw, at: time)
  }

  /// The fingers lifted: the spring starts toward where the column would coast, from the fingers' speed. Returns the
  /// target.
  @discardableResult
  public mutating func lift(at time: TimeInterval) -> CGFloat {
    guard phase == .following else { return target }
    let v = fingerSpeed(at: time)
    let goal: CGFloat
    if abs(v) >= Self.flickSpeed {
      let way = v < 0 ? -1 : 1
      // Same way as the chain: one further than the workspace it switched to; else the next boundary ahead.
      goal = way == chain ? CGFloat(way) : (v < 0 ? position.rounded(.up) - 1 : position.rounded(.down) + 1)
    } else {
      goal = (position + v * Self.projection).rounded()
    }
    target = min(upper, max(lower, goal))
    settle(from: v, at: time)
    return target
  }

  /// Let go with no speed where it is (a vertical scroll caught a settling column, the window lost the fingers).
  public mutating func release(at time: TimeInterval) {
    guard phase == .following else { return }
    target = min(upper, max(lower, position.rounded()))
    settle(from: 0, at: time)
  }

  private mutating func settle(from v: CGFloat, at time: TimeInterval) {
    phase = .settling
    speed = v
    springTime = time
    lastFrame = time
    brakeRemaining = Self.restBeforeLift
    springOffset = position - target
    springRate = v
  }

  /// The fingers' speed at `time`, from the samples in the last `velocityWindow` (none if they rested before lifting),
  /// over the last run of motion one way only: a flick back at the end of a long drag is a flick back.
  func fingerSpeed(at time: TimeInterval) -> CGFloat {
    var recent = samples.filter { time - $0.time <= Self.velocityWindow }
    guard let last = recent.last, time - last.time <= Self.restBeforeLift else { return 0 }
    var start = recent.count - 1
    let way: CGFloat = recent.count > 1 ? (last.raw - recent[recent.count - 2].raw).sign == .minus ? -1 : 1 : 0
    while start > 0, (recent[start].raw - recent[start - 1].raw) * way >= 0 { start -= 1 }
    recent = Array(recent[start...])
    guard let first = recent.first else { return 0 }
    let dt = last.time - first.time
    guard dt > 0.004 else { return 0 }
    // In what's drawn: past a side the band slows it as it slows the column.
    let v = (Self.banded(last.raw, lower: lower, upper: upper) - Self.banded(first.raw, lower: lower, upper: upper)) / CGFloat(dt)
    return min(Self.maxSpeed, max(-Self.maxSpeed, v))
  }

  // MARK: Settling

  // Design exception M1: the settle is a spring stepped per display frame on the main thread, from `slowSmooth`'s
  // response at `Motion.response`, not a render-server `CASpringAnimation`, so a new gesture can catch it where it is
  // (as AppKit's swipe tracker steps frame by frame).
  /// Moves the spring on to `time`. True once it has come to rest on its target (the position is then exactly it).
  @discardableResult
  public mutating func step(to time: TimeInterval, pending: WorkspaceSwipeRecognizer? = nil) -> Bool {
    guard phase == .settling else { return false }
    // Hold the last frame for at most one rest interval while the axis is undecided. No switch or
    // handoff until lock. A stray packet, a turn vertical or even a lost lift leaves the spring running.
    if brakeRemaining > 0, pending?.brakes(target - position) == true {
      let delay = min(brakeRemaining, max(0, time - lastFrame))
      springTime += delay
      brakeRemaining -= delay
    }
    lastFrame = time
    let t = CGFloat(max(0, time - springTime))
    let w = stiffness
    // Critically damped: x(t) = (x0 + (v0 + w x0) t) e^(−w t), its speed (v0 − w (v0 + w x0) t) e^(−w t).
    let decay = exp(-w * t)
    let b = springRate + w * springOffset
    let offset = (springOffset + b * t) * decay
    speed = (springRate - w * b * t) * decay
    if abs(offset) < Self.restDistance && abs(speed) < Self.restSpeed {
      position = target
      speed = 0
      phase = .idle
      return true
    }
    position = target + offset
    return false
  }

  /// A new sideways gesture on the sidebar while the column settles: it stops where it is on screen at `time` (the
  /// last frame drawn) and follows the fingers from their packet at `fingersAt` (their speed is measured on the
  /// packets' clock). Returns where it was going (−1 the next workspace, +1 the previous one, 0 back), for `rebase`.
  @discardableResult
  public mutating func catchIt(at time: TimeInterval, fingersAt: TimeInterval? = nil) -> Int {
    guard phase == .settling else { return 0 }
    let heading = Int(target)
    step(to: time)
    if phase == .idle { return 0 }
    follow(at: fingersAt ?? time)
    return heading
  }

  /// Apply the lock packet after catching and rebasing. A reversal includes the distance before
  /// lock. The first movement has no known duration, so measure velocity from its end, on the
  /// packet clock. Charging all those points to the next packet would turn a slow drag into a flick.
  public mutating func moveAtCatch(_ gesture: WorkspaceSwipeRecognizer, delta: CGFloat, pitch: CGFloat, at time: TimeInterval) {
    guard phase == .following else { return }
    guard gesture.netX * (target - position) < 0, let first = gesture.firstMoveTime else {
      move(by: delta / pitch, at: time)
      return
    }
    move(by: gesture.firstX / pitch, at: first)
    follow(at: first)
    move(by: (gesture.netX - gesture.firstX) / pitch, at: time)
  }

  /// A caught swipe that was going to a neighbor switches to it now: the column's place is measured from the new
  /// workspace from here on, so it doesn't move on screen, and a flick the same way goes one further. `step` is −1
  /// for the next workspace, +1 for the previous one.
  public mutating func rebase(onto step: Int, hasPrevious: Bool, hasNext: Bool, at time: TimeInterval) {
    position -= CGFloat(step)
    target -= CGFloat(step)
    lower = hasNext ? -1 : 0
    upper = hasPrevious ? 1 : 0
    chain = step
    if phase == .following { follow(at: time) }
  }

  /// Lands now on `place` (−1, 0 or +1): a click during the settle, or a test.
  public mutating func finish(at place: Int) {
    position = min(upper, max(lower, CGFloat(place)))
    target = position
    speed = 0
    phase = .idle
  }

  /// Where it lands, while settling: −1 the next workspace, +1 the previous one, 0 back where it began.
  public var landing: Int? { phase == .settling ? Int(target) : nil }

  // MARK: The rubber band

  /// What's drawn for the fingers at `raw`: itself between the sides it may land on, then UIScrollView's band.
  static func banded(_ raw: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
    if raw > upper { return upper + band(raw - upper) }
    if raw < lower { return lower - band(lower - raw) }
    return raw
  }

  /// The fingers' place for what's drawn (`banded`'s inverse), to catch a column past a side.
  static func unbanded(_ shown: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
    if shown > upper { return upper + unband(shown - upper) }
    if shown < lower { return lower - unband(lower - shown) }
    return shown
  }

  private static func band(_ over: CGFloat) -> CGFloat {
    (1 - 1 / (over * 0.55 / bandReach + 1)) * bandReach
  }

  private static func unband(_ shown: CGFloat) -> CGFloat {
    let s = min(shown, bandReach * 0.999)
    return (1 / (1 - s / bandReach) - 1) * bandReach / 0.55
  }
}
