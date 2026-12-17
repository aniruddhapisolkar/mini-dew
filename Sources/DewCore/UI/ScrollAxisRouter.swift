import CoreGraphics
import Foundation

/// Which way a scroll over a vertical list that sits in a sideways strip goes: up and down to the list, sideways to the
/// strip around it (the Shelves cards, the workspaces sheet's cards). The list only scrolls vertically, so a
/// sideways scroll that starts over it still moves the strip.
///
/// - A trackpad gesture goes one way from start to end, momentum included: the way its first `slop` points lean,
///   sideways when they're more sideways than up or down (a diagonal swipe goes the way it leans and stays there when it
///   turns; a 1 pt twitch at the start of a slow swipe doesn't decide it).
/// - Until then its events are held, and then handed on together, so the strip gets the whole gesture from its start: a
///   scroll view handed a gesture's moves without its start takes the first and drops the rest. A gesture that ends
///   before it has moved that far goes the way it leaned, and one that never moved was the list's.
/// - Each gesture decides afresh. A list also sees gestures whose start it never saw (the strip moving another card under
///   a still pointer, its momentum carrying over a card): a move after its last gesture's fingers lifted, or momentum
///   that doesn't start within `momentumWait` of that lift, belongs to another gesture and decides again, from its own
///   points. A lift (or a momentum's end) that comes with none of its gesture before it can only be from a gesture
///   that moved the strip, which carried this list under the pointer: it goes to the strip, and the momentum after it
///   decides from its own points.
/// - A mouse wheel's tick (no phases) goes the way it leans, tick by tick.
///
/// `Event` is what is routed (`NSEvent` in the app); the router reads only what it's told about it.
public struct ScrollAxisRouter<Event> {
  /// What an event is to its gesture: from its phase (`start`: may begin or began; `end`: ended or canceled) or its
  /// momentum phase, or `wheel` with neither.
  public enum Kind: Sendable {
    case start, move, end, momentumStart, momentumMove, momentumEnd, wheel
  }

  /// Where `event` goes: `sideways` to the strip, else to the list.
  public struct Routed {
    public let event: Event
    public let sideways: Bool
  }

  /// How far a gesture moves, its sideways and its up and down points added, before its way is decided.
  public static var slop: CGFloat { 4 }
  /// How soon after a lift its momentum starts, at the latest: the system starts it on the lift's own frame. Momentum
  /// that starts later, at this list, is another gesture's.
  public static var momentumWait: TimeInterval { 0.25 }

  /// Where the gesture this list last saw is: fingers on, just lifted (momentum may follow), in its momentum.
  private enum Stage { case idle, fingers, lifted, momentum }
  private var stage = Stage.idle
  private var liftedAt: TimeInterval = 0
  private var decided = false
  private var sideways = false
  private var held: [Event] = []
  private var sumX: CGFloat = 0
  private var sumY: CGFloat = 0

  public init() {}

  /// Takes the next scroll event and returns what to hand on now, in order: nothing while its gesture's way is still
  /// open, then everything held with it. `dx`, `dy`: its scrolling deltas; `time`: when it happened (its timestamp).
  public mutating func take(_ event: Event, kind: Kind, dx: CGFloat, dy: CGFloat, time: TimeInterval) -> [Routed] {
    switch kind {
    case .wheel:
      // A tick isn't part of a gesture: whatever a gesture held is stale.
      forget()
      stage = .idle
      return [Routed(event: event, sideways: abs(dx) > abs(dy))]
    case .start:
      // May begin, then began: one gesture's start, held together.
      if stage != .fingers || decided { forget() }
      stage = .fingers
    case .move:
      if stage != .fingers { forget() }
      stage = .fingers
    case .end:
      guard stage == .fingers else {
        // A lift with none of its gesture before it: the strip's (above), its momentum still to decide.
        forget()
        stage = .lifted
        liftedAt = time
        return [Routed(event: event, sideways: true)]
      }
    case .momentumStart:
      if stage != .lifted || time - liftedAt > Self.momentumWait { forget() }
      stage = .momentum
    case .momentumMove:
      if stage != .momentum { forget() }
      stage = .momentum
    case .momentumEnd:
      guard stage == .momentum else {
        // A momentum's end with none of it before it: the strip's, as a lone lift.
        forget()
        stage = .idle
        return [Routed(event: event, sideways: true)]
      }
    }
    var routed: [Routed] = []
    if decided {
      routed = [Routed(event: event, sideways: sideways)]
    } else {
      held.append(event)
      sumX += abs(dx)
      sumY += abs(dy)
      if sumX + sumY >= Self.slop || kind == .end || kind == .momentumEnd {
        sideways = sumX > sumY
        decided = true
        routed = held.map { Routed(event: $0, sideways: sideways) }
        held = []
      }
    }
    switch kind {
    case .end:
      stage = .lifted
      liftedAt = time
    case .momentumEnd:
      forget()
      stage = .idle
    default: break
    }
    return routed
  }

  private mutating func forget() {
    decided = false
    held = []
    sumX = 0
    sumY = 0
  }
}
