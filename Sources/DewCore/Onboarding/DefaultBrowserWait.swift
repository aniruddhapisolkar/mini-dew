import Foundation
import os

/// Setup's wait for macOS's answer to "Make Dew my default", ended by the first sign of it (a fixed check for a change
/// would wait out its whole 6 s after Keep, since a no never brings one).
///
/// - macOS's call (`ask`) returns once its prompt is answered: a no (Keep) is the answer at once; after a yes the change
///   can take a moment to read back, so the wait goes on until it does (up to `afterYes`).
/// - The prompt going away is the other sign: once it's been gone for `settle`, the wait ends with what the default
///   browser is then, without waiting for the call. If the call comes back later, `onAnswer` runs, so a yes that was
///   slow to show still counts.
/// - Once the change has begun (`changing`: http is Dew's, https not yet), the prompt going away doesn't end it: http can
///   read as Dew's a moment before https while macOS makes the change; it waits for the call, up to `afterYes` with no
///   prompt on screen (a prompt left up holds it, as the first one did).
/// - While the prompt is up the wait goes on, so Back waits for it, until `stopped` says to stop (Not now:
///   the prompt stays, and `onAnswer` still runs when it's answered).
@MainActor
public struct DefaultBrowserWait {
  nonisolated private static let log = Logger(subsystem: "com.dewbrowser.macos", category: "onboarding")
  nonisolated private static let origin = ContinuousClock.now

  /// macOS's call: `false` when it said no (Keep, or it couldn't ask).
  public var ask: @MainActor () async -> Bool
  public var isDefault: @MainActor () -> Bool
  public var promptShowing: @MainActor () -> Bool
  /// The change has begun but isn't whole (http handled by Dew, https not yet).
  public var changing: @MainActor () -> Bool = { false }
  /// Stop waiting (Not now): the wait ends with what the default browser is now.
  public var stopped: @MainActor () -> Bool = { false }
  /// How long the prompt stays gone before the page reads the default browser (its fade is about 0.2 s).
  public var settle: Duration = .milliseconds(250)
  /// After a yes, how long to wait for the change to read back.
  public var afterYes: Duration = .seconds(6)
  public var tick: Duration = .milliseconds(50)
  /// The time the wait reads and sleeps on: macOS's clock, or a test's virtual one.
  public var now: @MainActor () -> Duration = { ContinuousClock.now - DefaultBrowserWait.origin }
  public var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  /// Once macOS's call is back (and after a yes, the change has read back or `afterYes` is up), even when the wait
  /// ended before it.
  public var onAnswer: @MainActor () -> Void = {}

  public init(ask: @escaping @MainActor () async -> Bool, isDefault: @escaping @MainActor () -> Bool,
              promptShowing: @escaping @MainActor () -> Bool, changing: @escaping @MainActor () -> Bool = { false },
              stopped: @escaping @MainActor () -> Bool = { false }, onAnswer: @escaping @MainActor () -> Void = {}) {
    self.ask = ask
    self.isDefault = isDefault
    self.promptShowing = promptShowing
    self.changing = changing
    self.stopped = stopped
    self.onAnswer = onAnswer
  }

  /// Whether Dew is the default browser once the answer is known.
  public func run() async -> Bool {
    let ask = ask, isDefault = isDefault, afterYes = afterYes, tick = tick, onAnswer = onAnswer, now = now, sleep = sleep
    let start = now()
    let answer = Answer()
    Task { @MainActor in
      let yes = await ask()
      answer.yes = yes
      let waited = Self.seconds(now() - start)
      Self.log.notice("default browser: macOS answered \(yes ? "yes" : "no", privacy: .public) after \(waited, privacy: .public)")
      if yes {
        let asked = now()
        while !isDefault(), now() - asked < afterYes { await sleep(tick) }
      }
      answer.done = true
      onAnswer()
    }
    var seenPrompt = false
    var goneSince: Duration?
    var changingStarted = false
    var quietSince: Duration?
    while true {
      if isDefault() { return true }
      if answer.yes == false || answer.done { return isDefault() }
      if stopped() {
        let waited = Self.seconds(now() - start)
        Self.log.notice("default browser: stopped waiting \(waited, privacy: .public) in; macOS's prompt stays until it's answered")
        return isDefault()
      }
      let showing = promptShowing()
      if !changingStarted, changing() { changingStarted = true }
      if changingStarted {
        if showing {
          quietSince = nil
        } else {
          let since = quietSince ?? now()
          quietSince = since
          if now() - since >= afterYes { return isDefault() }
        }
      }
      if showing {
        seenPrompt = true
        goneSince = nil
      } else if seenPrompt, answer.yes == nil, !changingStarted {
        let since = goneSince ?? now()
        goneSince = since
        if now() - since >= settle {
          Self.log.notice("default browser: the prompt went away \(Self.seconds(since - start), privacy: .public) in; the page reads it now")
          return isDefault()
        }
      }
      await sleep(tick)
    }
  }

  nonisolated private static func seconds(_ duration: Duration) -> String {
    String(format: "%.2f s", Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
  }
}

@MainActor
private final class Answer {
  var yes: Bool?
  var done = false
}
