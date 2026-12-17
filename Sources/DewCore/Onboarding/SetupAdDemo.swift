import Foundation

/// Browse in peace's spam ad in the setup's preview (`PreviewAdPage`): whether it shows, rests before the ad blocker pops
/// it, bursts, or is gone. No timers of its own: the view tells it the step was entered, the rest or the burst ended, and
/// the switch moved; each change bumps `generation`, so a rest or a burst that ends after a newer change does nothing.
///
/// The blocker starts on, so the first visit shows the ad and, after a rest, pops it: everyone sees the joke once.
/// Off brings the ad back; On pops it again. A visit after it has popped once shows the clean page.
public struct SetupAdDemo: Equatable, Sendable {
  public enum Phase: Equatable, Sendable {
    /// On the page (the blocker is off).
    case shown
    /// On the page for a moment, before the blocker that's on pops it.
    case resting
    /// Popping: a wobble, then it bursts.
    case bursting
    /// Gone, the text closed up.
    case blocked
  }

  public private(set) var phase: Phase = .shown
  /// It popped once in this setup: a later visit with the blocker on starts clean.
  public private(set) var played: Bool
  public private(set) var generation = 0

  public init(played: Bool = false) {
    self.played = played
  }

  /// The ad is in the page's layout (popping included).
  public var showsAd: Bool { phase != .blocked }

  /// The step shows, with the blocker on or off.
  public mutating func enter(blocked: Bool) {
    generation += 1
    phase = blocked ? (played ? .blocked : .resting) : .shown
  }

  /// The step went: anything still pending is stale.
  public mutating func leave() {
    generation += 1
  }

  /// The rest that began at `generation` ended: it pops.
  public mutating func restEnded(_ generation: Int) {
    guard generation == self.generation, phase == .resting else { return }
    phase = .bursting
    played = true
  }

  /// The burst that began at `generation` ended: it's gone.
  public mutating func burstEnded(_ generation: Int) {
    guard generation == self.generation, phase == .bursting else { return }
    phase = .blocked
  }

  /// The switch moved: on pops a showing ad, off brings it back.
  public mutating func switched(on: Bool) {
    generation += 1
    if on {
      guard phase != .blocked else { return }
      phase = .bursting
      played = true
    } else {
      phase = .shown
    }
  }
}
