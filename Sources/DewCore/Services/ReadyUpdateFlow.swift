import Foundation

/// What the Update ready card under the pages shows (`UpdateReadyCard`): its words and the button beside them. It
/// answers Restart and Check for updates in place, with no modal.
public enum UpdateCardState: Equatable, Sendable {
  /// "Update ready" and the restart button (shown while an update is ready; with none, no card).
  case ready
  /// "Restarting…" and a spinner: Restart was chosen (the feed is being read, or the quit was sent).
  case restarting
  /// "Downloading…" and a spinner: a build Restart or Check for updates found downloads.
  case downloading(version: String)
  /// "Couldn't download" and Try again: that download failed. `restarts`: it was Restart's (Try again restarts too, and it
  /// stays until a download works); Check for updates' goes after `answerTime`, like "Couldn't check".
  case failed(version: String, restarts: Bool)
  /// "Checking…" and a spinner: Check for updates is reading the feed.
  case checking
  /// "You're up to date" and a gray check, for a while (`answerTime`): Check for updates found nothing newer than
  /// `version`, the running one.
  case upToDate(version: String)
  /// "Couldn't check" and Try again, for a while (`answerTime`): Check for updates failed.
  case checkFailed

  /// Check for updates' own answers (Checking…, You're up to date, Couldn't check), which show the icon's plain window.
  public var isAnswer: Bool {
    switch self {
    case .checking, .upToDate, .checkFailed: true
    case .ready, .restarting, .downloading, .failed: false
    }
  }

  /// An answer that goes by itself after `answerTime` (the pointer over the card keeps it).
  public var goesByItself: Bool {
    switch self {
    case .upToDate, .checkFailed: true
    case let .failed(_, restarts): !restarts
    default: false
    }
  }

  /// The card's mark has its badge (an update to get): Update ready and what follows Restart or a found build. Check for
  /// updates' own answers show the plain window (design rule W6: "You're up to date" beside an update badge says the
  /// opposite).
  public var showsUpdateBadge: Bool { !isAnswer }

  /// How long "You're up to date" and "Couldn't check" stay, and how long a hidden sidebar is held out to show the card.
  public static let answerTime: Duration = .seconds(5)
}

/// The Update ready card's answers to Restart and Check for updates, apart from Sparkle: which state the card shows,
/// and what the updater does next. `SparkleAppUpdater` feeds it the updater's events.
///
/// Restart shows "Restarting…" at once. A newer build found then replaces the ready one: the card stays and shows it
/// downloading, then restarts into it. A download that fails shows "Couldn't download" with Try again; a quiet retry
/// that gets the build first offers Restart again rather than restarting by itself. Check for updates shows
/// "Checking…", then "Downloading…" (and Update ready, with no restart), "You're up to date" or "Couldn't check".
public struct ReadyUpdateFlow: Equatable, Sendable {
  public enum Asked: Equatable, Sendable { case restart, check }

  public enum Effect: Equatable, Sendable {
    /// Quit and install the ready update.
    case install
    /// A plain Check for updates: the ready update went while the feed was read.
    case check
  }

  /// How a check's cycle ended with no update ready.
  public enum CycleEnd: Equatable, Sendable {
    /// The check or download failed.
    case failed
    /// Nothing newer than the running build.
    case nothingNew
    /// Sparkle stopped it (an install canceled or put off): no answer.
    case cancelled
  }

  /// What Try again does.
  public enum Retry: Equatable, Sendable {
    case none
    /// Download the build again.
    case download
    /// Check again.
    case check
  }

  /// Who ended Sparkle's session for the ready update (`sessionEnded`).
  public enum SessionEnd: Equatable, Sendable {
    /// Dew did: it stopped the ready update's installer to replace it with a newer build, or that installer stopped.
    /// The code that ended it forgets the ready update itself (keeping the card for Restart and Check for updates), and
    /// the updater checks again soon.
    case byDew
    /// Sparkle did: the ready update, if any, is gone, and the card with it.
    case bySparkle
  }

  public private(set) var card = UpdateCardState.ready
  /// A newer build replaced the ready one for Restart: restart as soon as that one is ready.
  public private(set) var restartWhenReady = false
  /// Dew is ending Sparkle's session itself (`endingSession`): its end isn't the ready update going.
  public private(set) var dewEndsSession = false

  public init() {}

  /// The card shows with no update ready: a download, its failure, or an answer.
  public var keepsCard: Bool { card != .ready && card != .restarting }

  /// Restart on the card.
  public mutating func restartAsked() { card = .restarting }

  /// Check for updates: "Checking…", unless a download it would find is already showing.
  public mutating func checkAsked() {
    if case .downloading = card { return }
    card = .checking
  }

  /// The feed read that answers `asked` ended. `newer`: the build that replaced the ready one, if it did. `stillReady`:
  /// an update is still ready (none was found, or the ready one couldn't be stopped).
  public mutating func readEnded(asked: Asked, newer: String?, stillReady: Bool) -> Effect? {
    if let newer {
      restartWhenReady = asked == .restart
      card = .downloading(version: newer)
      return nil
    }
    guard stillReady else {
      restartWhenReady = false
      card = asked == .check ? .checking : .ready
      return asked == .check ? .check : nil
    }
    if asked == .restart { return .install }
    card = .ready
    return nil
  }

  /// A check someone waits on found `version`, which downloads.
  public mutating func found(_ version: String) { card = .downloading(version: version) }

  /// An update is ready (the newer build, or a quiet retry's). Returns whether to install it now: Restart was waiting.
  public mutating func ready() -> Bool {
    let restart = restartWhenReady
    restartWhenReady = false
    card = restart ? .restarting : .ready
    return restart
  }

  /// The quit was sent (Restart, or the newer build was ready): the card says it's restarting.
  public mutating func quitSent() { card = .restarting }

  /// The quit was sent a while ago and Dew is still here (a quit confirmation was canceled): Restart again.
  public mutating func quitDidNotCome() {
    if card == .restarting { card = .ready }
  }

  /// A check's cycle ended with no update ready. `currentVersion`: the running build's, for "You're up to date". Returns
  /// whether the card still shows (with no update ready).
  public mutating func cycleEnded(_ end: CycleEnd, currentVersion: String) -> Bool {
    let restart = restartWhenReady
    restartWhenReady = false
    switch card {
    case let .downloading(version), let .failed(version, _):
      switch end {
      case .failed:
        // A quiet retry failing keeps whose download it was.
        if case let .failed(_, restarts) = card {
          card = .failed(version: version, restarts: restarts)
        } else {
          card = .failed(version: version, restarts: restart)
        }
      case .nothingNew, .cancelled:
        // The build left the feed: nothing to download any more.
        card = .ready
      }
    case .checking:
      switch end {
      case .failed: card = .checkFailed
      case .nothingNew: card = .upToDate(version: currentVersion)
      case .cancelled: card = .ready
      }
    case .ready, .restarting, .upToDate, .checkFailed:
      break
    }
    return keepsCard
  }

  /// Try again on "Couldn't download" (downloads again, and restarts when it's ready if it was for a Restart) or
  /// "Couldn't check" (checks again).
  public mutating func tryAgain() -> Retry {
    switch card {
    case let .failed(version, restarts):
      card = .downloading(version: version)
      restartWhenReady = restarts
      return .download
    case .checkFailed:
      card = .checking
      return .check
    default:
      return .none
    }
  }

  /// "You're up to date", "Couldn't check" or Check for updates' "Couldn't download" had its time: the card goes back to
  /// what it showed (Update ready, or none).
  public mutating func answerSeen() {
    if card.goesByItself { card = .ready }
  }

  /// Dew is about to end Sparkle's session for the ready update (stopping its installer ends it). Returns whether this
  /// call marked it, for `sessionNotEnded`.
  public mutating func endingSession() -> Bool {
    defer { dewEndsSession = true }
    return !dewEndsSession
  }

  /// The installer couldn't be stopped. Returns whether the session ended meanwhile all the same (its installer went by
  /// itself while Dew was stopping it): then the ready update is gone after all, though no session end forgot it.
  public mutating func sessionNotEnded() -> Bool {
    defer { dewEndsSession = false }
    return !dewEndsSession
  }

  /// Sparkle's session ended. A session Dew ended (`endingSession`) can end before the code that ended it has replaced
  /// the ready update: that code forgets it, so the card isn't dropped and added again in between.
  public mutating func sessionEnded() -> SessionEnd {
    defer { dewEndsSession = false }
    return dewEndsSession ? .byDew : .bySparkle
  }

  /// The ready update is gone and the card with it.
  public mutating func forgotten() {
    card = .ready
    restartWhenReady = false
  }
}
