import Foundation

/// Pages an agent just sent somewhere else (`dew navigate`, `back`, `forward`, `reload`; Dew Agent's steps run the same
/// commands): the page's "Leave site?" for that navigation is answered Leave, as an agent's actions don't ask
/// (`TabRuntime`'s dialog routing). Marked by the page, not by when agent input runs, so the person's own reload or link
/// on another page asks as always, and on this page too once the mark is used or a moment has passed.
@MainActor
public enum AgentNavigations {
  /// How long a mark waits for its page's question: it comes before the navigation starts, within moments.
  static let lasts: TimeInterval = 2
  /// The clock (tests set it).
  static var now: () -> Date = Date.init
  private static var marks: [ObjectIdentifier: Date] = [:]

  /// An agent is about to navigate or reload `browser`.
  public static func mark(_ browser: any BrowserHandle) {
    let at = now()
    marks = marks.filter { at.timeIntervalSince($0.value) < lasts }
    marks[ObjectIdentifier(browser)] = at
  }

  /// `browser`'s question is for an agent's navigation: true once, while its mark lasts.
  static func take(_ browser: any BrowserHandle) -> Bool {
    guard let at = marks.removeValue(forKey: ObjectIdentifier(browser)) else { return false }
    return now().timeIntervalSince(at) < lasts
  }
}
