import Foundation

/// Onboarding's Set Up with Dew while the tour goes on, so its result is ready for the tour's Sort with Dew step
/// (`HintSystem`): where its run is. Nothing of it shows until then.
public enum SetupInBackground: Equatable, Sendable {
  /// Reading the library and placing pages.
  case working
  /// The plan waits for the person in its chat (its card with Open and Apply).
  case ready
  /// Edit in chat, or words typed under the plan: the person says what to change and Dew Agent redoes the plan; the tour's
  /// card steps aside until the new one comes.
  case editing
  /// It didn't get to a plan: why, in a sentence (a limit, nothing to sort, the run ended first).
  case couldNot(String)
  /// The person answered the plan: Apply, or Not now.
  case done(applied: Bool)

  public enum Event: Equatable, Sendable {
    /// The plan came: its card is up in the chat.
    case presented
    case applied
    /// Not now, on the card or the sheet.
    case setAside
    /// Edit in chat, or words typed under the card: Dew Agent redoes the plan.
    case editing
    /// A run of its chat ended. `forEdit`: the one Edit in chat ended, which waits for the person's words. `why`: the
    /// run's own reason, where it has one (a limit, a failure).
    case runEnded(forEdit: Bool, why: String? = nil)
    /// It didn't start, or Apply found the pages had changed under it: why.
    case couldNot(String)
  }

  /// What a run that ended before its plan says.
  public static let stoppedEarly = "It stopped before it finished."

  /// Answered or given up: nothing moves it any more.
  public var isOver: Bool {
    switch self {
    case .working, .ready, .editing: false
    case .couldNot, .done: true
    }
  }

  public func after(_ event: Event) -> SetupInBackground {
    guard !isOver else { return self }
    switch event {
    case .presented: return .ready
    case .applied: return .done(applied: true)
    case .setAside: return .done(applied: false)
    case .editing: return .editing
    case .couldNot(let why): return .couldNot(why)
    case .runEnded(let forEdit, let why):
      if forEdit { return self }
      // A run ends after its plan was answered (already over), so here it ended without one; a plan left unanswered as
      // its chat went is set aside.
      return self == .ready ? .done(applied: false) : .couldNot(why ?? Self.stoppedEarly)
    }
  }
}
