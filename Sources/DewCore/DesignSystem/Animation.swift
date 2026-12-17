import AppKit
import QuartzCore

// The app's animations (`Animation`, `withAppAnimation`; docs/app-ui.md), with SwiftUI's names and call
// shapes (`withAppAnimation(.fastSnap) { … }`). An animation here is only its curve's numbers; the app's views turn it
// into a Core Animation animation (`caAnimation(keyPath:)`), and `AnimationTransaction.current` says which one a state
// change happened under.
//
// The numbers are SwiftUI's own: `interpolatingSpring(stiffness:damping:)` is a mass-1 spring with those constants;
// `spring(response:dampingFraction:)` is stiffness (2π/response)², damping 4π·dampingFraction/response;
// `spring(duration:bounce:)` is response = duration, dampingFraction = 1 − bounce; the eases are CSS's cubic Béziers.
// Each was checked against SwiftUI's own Core Animation templates.

/// An animation curve with SwiftUI's names.
public struct Animation: Equatable, Sendable {
  public enum Curve: Equatable, Sendable {
    /// A damped spring (mass, stiffness, damping), Core Animation's `CASpringAnimation`.
    case spring(mass: Double, stiffness: Double, damping: Double)
    /// A cubic Bézier over `duration` seconds.
    case bezier(duration: Double, x1: Double, y1: Double, x2: Double, y2: Double)
  }

  public var curve: Curve
  /// Seconds before it starts (`delay(_:)`).
  public var delay: Double = 0
  /// Playback speed (`speed(_:)`).
  public var speed: Double = 1

  public init(_ curve: Curve) { self.curve = curve }

  // MARK: Springs

  public static func interpolatingSpring(mass: Double = 1, stiffness: Double, damping: Double, initialVelocity: Double = 0) -> Animation {
    Animation(.spring(mass: mass, stiffness: stiffness, damping: damping))
  }

  public static func spring(response: Double = 0.5, dampingFraction: Double = 0.825, blendDuration: Double = 0) -> Animation {
    let k = pow(2 * .pi / response, 2)
    return Animation(.spring(mass: 1, stiffness: k, damping: 4 * .pi * dampingFraction / response))
  }

  public static func spring(duration: Double = 0.5, bounce: Double = 0, blendDuration: Double = 0) -> Animation {
    spring(response: duration, dampingFraction: 1 - bounce, blendDuration: blendDuration)
  }

  public static func interactiveSpring(response: Double = 0.15, dampingFraction: Double = 0.86, blendDuration: Double = 0.25) -> Animation {
    spring(response: response, dampingFraction: dampingFraction, blendDuration: blendDuration)
  }

  public static var spring: Animation { spring(response: 0.5, dampingFraction: 0.825) }
  /// SwiftUI's `.smooth`: a spring of 0.5 s with no bounce.
  public static var smooth: Animation { spring(duration: 0.5, bounce: 0) }
  public static func smooth(duration: Double = 0.5, extraBounce: Double = 0) -> Animation { spring(duration: duration, bounce: extraBounce) }
  /// SwiftUI's `.snappy`: 0.5 s, bounce 0.15.
  public static var snappy: Animation { spring(duration: 0.5, bounce: 0.15) }
  public static func snappy(duration: Double = 0.5, extraBounce: Double = 0) -> Animation { spring(duration: duration, bounce: 0.15 + extraBounce) }
  /// SwiftUI's `.default` (since macOS 14 a smooth spring; checked against SwiftUI's template).
  public static var `default`: Animation { smooth }

  // MARK: Eases (SwiftUI's default duration is 0.35 s)

  public static func linear(duration: Double = 0.35) -> Animation { Animation(.bezier(duration: duration, x1: 0, y1: 0, x2: 1, y2: 1)) }
  public static func easeIn(duration: Double = 0.35) -> Animation { Animation(.bezier(duration: duration, x1: 0.42, y1: 0, x2: 1, y2: 1)) }
  public static func easeOut(duration: Double = 0.35) -> Animation { Animation(.bezier(duration: duration, x1: 0, y1: 0, x2: 0.58, y2: 1)) }
  public static func easeInOut(duration: Double = 0.35) -> Animation { Animation(.bezier(duration: duration, x1: 0.42, y1: 0, x2: 0.58, y2: 1)) }
  public static func timingCurve(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, duration: Double = 0.35) -> Animation {
    Animation(.bezier(duration: duration, x1: x1, y1: y1, x2: x2, y2: y2))
  }
  public static var linear: Animation { linear() }
  public static var easeIn: Animation { easeIn() }
  public static var easeOut: Animation { easeOut() }
  public static var easeInOut: Animation { easeInOut() }

  // MARK: Dew's tokens

  /// Critically damped ~120 ms spring.
  public static let fastSnap = Animation.interpolatingSpring(stiffness: pow(2 * .pi / fastSnapResponse, 2), damping: 4 * .pi / fastSnapResponse)
  /// Critically damped ~400 ms spring.
  public static let slowSmooth = Animation.interpolatingSpring(stiffness: pow(2 * .pi / slowSmoothResponse, 2), damping: 4 * .pi / slowSmoothResponse)
  /// `.instant`: no animation.
  public static let instant: Animation? = nil

  /// `fastSnap`'s and `slowSmooth`'s responses as designed (Core Animation built from them takes
  /// `Motion.response(_:)`).
  public static let fastSnapResponse: Double = 0.12
  public static let slowSmoothResponse: Double = 0.4

  // MARK: Modifiers

  public func delay(_ seconds: Double) -> Animation { var a = self; a.delay += seconds; return a }
  public func speed(_ speed: Double) -> Animation { var a = self; a.speed *= speed; return a }
}

public extension AnimationPolicy {
  /// The animation to use: `animation` at the app's length (`Motion`, Tokens.swift) when enabled, nil (instant)
  /// otherwise.
  func callAsFunction(_ animation: Animation?) -> Animation? {
    enabled ? Motion.scaled(animation) : nil
  }

  /// `animation` as designed when enabled, nil otherwise: for a loop, whose period isn't a move's length (`Motion`).
  func loop(_ animation: Animation?) -> Animation? {
    enabled ? animation : nil
  }
}

/// `Motion`'s part over the app's `Animation`: for the few animations that skip the policy on purpose
/// (`Motion.scaled`). Never on an animation that already came through the policy.
public extension Motion {
  /// `animation` played at `effectiveFactor` of its length: the same curve and bounce, `speed` times as fast (a delay
  /// in it too: `caAnimation` divides it by the speed).
  static func scaled(_ animation: Animation) -> Animation {
    let factor = effectiveFactor
    return factor == 1 ? animation : animation.speed(1 / factor)
  }

  /// `scaled(_:)` for an optional animation (nil stays nil: no animation).
  @_disfavoredOverload
  static func scaled(_ animation: Animation?) -> Animation? { animation.map { scaled($0) } }

  /// Reduce Motion's stand-in for a move, as designed (design rule M7): a short crossfade where the thing ends.
  static let reducedFade = Animation.easeInOut(duration: 0.15)

  /// A shell change that shows, hides or docks the sidebar, opens or closes the right panel, or turns Focus on or off, on
  /// `motion`: with Reduce Motion on, nothing moves (`move` is nil, so the cards, the top bar's controls, the sidebar and
  /// the panel take their new places at once) and what comes and goes crossfades where it ends on `fade` (design rule M7). Otherwise
  /// `motion` as it was and no fade. No motion (animations off, or a change made without one) stays none either way.
  static func sidebarChange(_ motion: Animation?, reduceMotion: Bool) -> (move: Animation?, fade: Animation?) {
    guard reduceMotion, motion != nil else { return (motion, nil) }
    return (nil, scaled(reducedFade))
  }

  /// `fastSnap` / `slowSmooth` rebuilt at the app's length (response × `factor`, still critically damped).
  static var fastSnap: Animation { spring(response: Animation.fastSnapResponse) }
  static var slowSmooth: Animation { spring(response: Animation.slowSmoothResponse) }

  private static func spring(response designed: Double) -> Animation {
    let d = response(designed)
    return Animation.interpolatingSpring(stiffness: pow(2 * .pi / d, 2), damping: 4 * .pi / d)
  }
}

/// The animation the state changes running now happen under: set for the length of a `withAppAnimation` body. A view
/// observing state reads it in its change handler (which runs inside the body) and animates the change with it.
@MainActor
public enum AnimationTransaction {
  public private(set) static var current: Animation?
  /// The rest of the transaction: SwiftUI's `disablesAnimations` (implicit animations don't take over) and the
  /// focus-mode toggle's mark (the shell keeps its curve).
  public private(set) static var flags: Flags = []

  public struct Flags: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let disablesAnimations = Flags(rawValue: 1)
    public static let focusModeToggle = Flags(rawValue: 2)
  }

  /// Runs `body` with `animation` as the current one (nil: no animation, also inside an animated body).
  public static func with<Result>(_ animation: Animation?, flags: Flags = [], _ body: () throws -> Result) rethrows -> Result {
    let previous = (current, self.flags)
    current = animation
    self.flags = flags
    defer { (current, self.flags) = previous }
    return try body()
  }

  /// `withTransaction` with `disablesAnimations`: no animation, and no implicit one takes over.
  public static func withoutAnimations<Result>(_ body: () throws -> Result) rethrows -> Result {
    try with(nil, flags: .disablesAnimations, body)
  }
}

/// `withAnimation` gated by the app's "Allow Animations" preference.
@MainActor
public func withAppAnimation<Result>(_ animation: Animation? = .default, _ body: () throws -> Result) rethrows -> Result {
  try AnimationTransaction.with(AnimationPolicy.app(animation), body)
}

/// `withAnimation` that calls `completion` once the change is logically complete: when the curve has run its time (a
/// spring's settling time; checked against SwiftUI's `.logicallyComplete`).
@MainActor
public func withAnimationCompletion(_ animation: Animation?, _ body: () -> Void, completion: @escaping @Sendable () -> Void) {
  AnimationTransaction.with(animation, body)
  DispatchQueue.main.asyncAfter(deadline: .now() + (animation?.duration ?? 0)) { completion() }
}

// MARK: - Core Animation

public extension Animation {
  /// This curve as a Core Animation animation of `keyPath` (from/to left to the caller), to add to `layer`. A spring runs
  /// for its own settling time, as SwiftUI's does. A delay starts on the layer's own clock, which differs from the media
  /// clock while developer mode's Slow motion slows the window's (`DeveloperSpeed`): the layer is required so a delayed
  /// move never starts on the media clock.
  func caAnimation(keyPath: String, in layer: CALayer) -> CAAnimation {
    curveAnimation(keyPath: keyPath, now: { layer.convertTime(CACurrentMediaTime(), from: nil) })
  }

  /// The curve's animation, a delay starting at `now()` (asked only when there's a delay).
  private func curveAnimation(keyPath: String, now: () -> CFTimeInterval) -> CAAnimation {
    let animation: CAAnimation
    switch curve {
    case let .spring(mass, stiffness, damping):
      let spring = CASpringAnimation(keyPath: keyPath)
      spring.mass = mass
      spring.stiffness = stiffness
      spring.damping = damping
      spring.duration = spring.settlingDuration  // motion: the curve as given; `speed` (Motion.scaled through the policy) plays it at the app's length
      animation = spring
    case let .bezier(duration, x1, y1, x2, y2):
      let basic = CABasicAnimation(keyPath: keyPath)
      basic.duration = duration  // motion: the curve as given; `speed` plays it at the app's length
      basic.timingFunction = CAMediaTimingFunction(controlPoints: Float(x1), Float(y1), Float(x2), Float(y2))
      animation = basic
    }
    animation.speed = Float(speed)
    // `beginTime` is in the layer's time, which `speed` doesn't touch: the delay plays at the curve's speed, as SwiftUI's
    // `.speed` plays it (and as `duration` counts it).
    if delay > 0 {
      let start = now()
      // motion: the delay at the curve's speed (above)
      animation.beginTime = start + delay / speed
      animation.fillMode = .backwards
    }
    return animation
  }

  /// How long it runs, in seconds (a spring's settling time).
  var duration: Double {
    switch curve {
    case .spring: return (curveAnimation(keyPath: "x", now: { 0 }).duration + delay) / speed
    case let .bezier(duration, _, _, _, _): return (duration + delay) / speed
    }
  }
}
