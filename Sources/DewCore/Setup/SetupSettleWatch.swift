import Foundation

/// When a setup that something waits for (onboarding's walkthrough) counts as settled though the person never answered:
/// they went on with their day. Ten minutes in, and every minute after, it looks at the setup as it is now, never waiting
/// for a run to end (a run waiting on the preview never does): pages still being placed, it looks again later; a preview
/// or an edit the person can see, again later; anything else (a preview or an edit wait off screen, or nothing left
/// going), it's settled, once. Settling leaves the setup as it is: the card still waits in its chat.
@MainActor
public enum SetupSettleWatch {
  public enum State: Equatable, Sendable {
    /// Settled already (answered, applied, a New chat): the watch ends.
    case settled
    /// Pages are being placed, or Dew Agent is working on a change.
    case working
    /// A preview, or the field for an edit, on screen (the chat, or the preview's sheet).
    case shown
    /// Waiting where the person can't see it, or nothing going.
    case idle
  }

  public static let firstLook: Duration = .seconds(600)
  public static let lookEvery: Duration = .seconds(60)

  /// Runs until the setup settles (or the task is canceled). `sleep`: the clock (a test's controls it).
  public static func run(first: Duration = firstLook, every: Duration = lookEvery, sleep: @escaping @MainActor (Duration) async -> Void,
                         state: @escaping @MainActor () -> State, settle: @escaping @MainActor () -> Void) async {
    await sleep(first)
    while !Task.isCancelled {
      switch state() {
      case .settled: return
      case .idle:
        settle()
        return
      case .working, .shown:
        await sleep(every)
      }
    }
  }
}
