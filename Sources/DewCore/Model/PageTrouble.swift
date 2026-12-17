import Foundation

/// What the page area says over a page that stopped working: only that page frosts over,
/// with a small glass card ("Frozen glass" for a stuck page, "Last view, frosted" for a crashed one). The sidebar and
/// the other pages keep working. `TabLiveState.trouble`, set by `TabRuntime`.
public enum PageTrouble: Equatable, Sendable {
  /// Its renderer hasn't answered for 15 s after a click or key press (the engine's watch): "This page isn't
  /// responding", Reload or Wait.
  case notResponding
  /// Its renderer crashed or was killed: "This page crashed" with Reload; `again` when that happened within
  /// `TabRuntime.crashRetryWindow` of a reload of the crashed page ("It crashed again", Reload and Go Back).
  case crashed(again: Bool)
  /// Reload was chosen (or a page that crashed while hidden reloads as it's shown): the frost stays, without a card,
  /// until the reloaded page's main content is in, so the empty page in between never shows.
  case reloading

  public var isCrashed: Bool { if case .crashed = self { return true } else { return false } }
}

/// A stuck page's spell, from the engine's first report until the page answers again (if it's still
/// stuck after Wait, it's asked once more, 15 s later, then not again until it recovers).
struct HangSpell: Equatable {
  /// The card shows at most this often in one spell.
  static let asks = 2
  /// Times the card was shown in this spell.
  private(set) var asked = 0

  /// The engine reports the page stuck (again): whether the card shows.
  mutating func reported() -> Bool {
    guard asked < Self.asks else { return false }
    asked += 1
    return true
  }

  /// After Wait: the engine is asked to keep watching only while another ask can follow (else it would only report
  /// again to be ignored).
  var watchesAfterWait: Bool { asked < Self.asks }
}
