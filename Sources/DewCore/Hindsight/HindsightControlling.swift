import Foundation

/// Hindsight as History and Settings reach it (the app's `HindsightService`).
@MainActor
public protocol HindsightControlling: AnyObject {
  var preferences: HindsightPreferences { get }
  /// Turns it on: pages read from now on are kept.
  func turnOn()
  /// Turns it off and deletes what was kept, with its key.
  func turnOff() async
  /// Deletes what was kept; it stays on.
  func deleteEverything() async
  /// A new keep period (nil: Dew's default), applied at once to what's kept.
  func setKeepMonths(_ months: Int?)
  /// How many pages a keep period would delete text of now (pages by address, not versions).
  func wouldDelete(keepMonths: Int?) async -> Int
  /// A kind of site kept or not.
  func setAlsoKeep(_ kind: HindsightCategory, _ keep: Bool)
  /// Pages kept and the bytes on disk.
  func usage() async -> (pages: Int, bytes: Int)
  /// Why the key couldn't be had, and the copies set aside because no key opened them; Settings observes it.
  var status: HindsightStatus { get }
  /// Asks the Keychain for the key again, letting it show its dialog.
  func retryKey()
  /// Deletes the set-aside copies.
  func deleteLockedCopies()
  /// The kept pages whose words match, best first.
  func search(_ text: String, limit: Int) async -> [HindsightHit]
  /// What was kept of these pages goes.
  @discardableResult func forget(urls: [URL]) async -> HindsightForgot
  /// What was read since `since` goes.
  @discardableResult func forget(since: Date) async -> HindsightForgot
  /// Never keep `url`'s site again, and forget what was kept of it.
  @discardableResult func exclude(siteOf url: URL) async -> HindsightForgot
  /// Keep a site again.
  func include(site: String)
  /// Nothing is kept until `until` (`distantFuture`: until resumed); nil resumes.
  func pause(until: Date?)
  /// Shows what was kept of `url`'s page, if anything ("What Hindsight kept").
  func showKept(url: URL) async -> Bool
  /// Writes every kept page as a Markdown file into a folder the person picks.
  func exportMarkdown()
}

/// What one of Hindsight's forgets did: how many kept versions went, or that it waits because Hindsight can't reach its
/// key now; it's applied as soon as the store opens (`HindsightLink`, `hindsight-pending.json`).
public enum HindsightForgot: Equatable, Sendable {
  case forgot(Int)
  case waiting

  public var count: Int { if case let .forgot(n) = self { n } else { 0 } }
}

public extension HindsightControlling {
  var isOn: Bool { preferences.settings.isOn }
}
