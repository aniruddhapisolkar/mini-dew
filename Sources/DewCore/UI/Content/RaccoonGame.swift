import Foundation

/// Catch the Raccoon, the game the "No internet!" card offers:
/// a flashlight, raccoons in an alley, pretend tabs they steal and Pashmak the Pomeranian. The game is one bundled HTML
/// file (`Sources/DewApp/Resources/CatchTheRaccoon.html`) in a locked `WKWebView`; this is what Dew decides about it.
/// It plays on its own page, `DewPage.catchTheRaccoon`, over Main's whole page area; the card (in Main, in the split
/// screen's side pane or in a mini-window) has the game's raccoon and the button that open it. A mini-window's page goes
/// back to the main window as the game opens over it there.
///
/// The page gets its own best score and sound switch and, as an experiment, the names of up to five of
/// the workspace's Main pages for its tabs (`tabNames`), so the raccoons steal the person's own pages by name. It can
/// send back its best score, its sound switch and which of those tabs a raccoon has (`Message.taken`): Dew shows that on
/// the pages' sidebar rows and nowhere else. No page is closed, moved or changed. A private page's game gets no names.
public enum RaccoonGame {
  /// The bundled page (`Bundle.main`, `CatchTheRaccoon.html`).
  public static let resource = "CatchTheRaccoon"
  /// The card's button, and the raccoon's name for VoiceOver and agents.
  public static let playTitle = "Catch the Raccoon!"
  /// The page's one message handler (`window.webkit.messageHandlers.raccoon`).
  public static let handler = "raccoon"
  /// `UserDefaults` keys: the best score and the sound switch (off until the player turns it on).
  public static let bestKey = "CatchTheRaccoon.best"
  public static let soundKey = "CatchTheRaccoon.sound"
  /// The same keys from before the game's rename: their values go to the new keys once (`carryFormerKeys`).
  static let formerKeys = [bestKey: "FindTheRaccoon.best", soundKey: "FindTheRaccoon.sound"]

  /// A best score or sound switch kept under its key from before the rename goes to its own key, once: only when its own
  /// key has nothing yet, and the old key is removed after.
  public static func carryFormerKeys(_ defaults: UserDefaults) {
    for (key, former) in formerKeys {
      guard let value = defaults.object(forKey: former) else { continue }
      if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
      defaults.removeObject(forKey: former)
    }
  }
  /// Scores above this are not a score the game can make; the message is dropped.
  public static let maxScore = 999_999
  /// The smallest card the game's button fits in (points): below it the card offers no game. Split and side panes are 280 to
  /// 315 pt wide at the smallest window (`Tokens.windowMinSize`, `rightPanelMaxFraction`), so they still get it.
  public static let minCardSize = CGSize(width: 240, height: 200)

  /// The card offers the game: only when the Mac has no internet (Chromium's ERR_INTERNET_DISCONNECTED), as other errors
  /// have a page to fix or a server to wait for. In a mini-window too: its page goes back to the main window, where the
  /// game plays over it (`AppState.playCatchTheRaccoon`).
  public static func offered(code: Int) -> Bool {
    code == ErrorPageContent.NetError.internetDisconnected
  }

  /// The game is the card's way instead of Try Again: no internet, and a failure the card retries by itself
  /// (`ErrorAutoRetry.retries`), so the page comes back once the Mac is online. A sent form never loads again by itself
  /// (a resent form would lose what it sent): its card keeps Try Again, and the game's button sits beside it.
  public static func replacesTryAgain(_ error: LoadError) -> Bool {
    offered(code: error.code) && ErrorAutoRetry.retries(error)
  }

  /// The card offers the game at this size.
  public static func fits(_ size: CGSize) -> Bool { size.width >= minCardSize.width && size.height >= minCardSize.height }

  /// What the page may say. Anything else (another key, a fraction, a bool for a score, a number out of range, more
  /// than one key) is nothing.
  public enum Message: Equatable, Sendable {
    case best(Int)
    case sound(Bool)
    /// Which of the tabs Dew named a raccoon has (being carried, or lost): bit `i` for tab `i`.
    case taken(Int)
    /// Which of them a raccoon is out at Dew's sidebar for right now (the sidebar's rows are the tabs, `rows`): bit `i`
    /// for tab `i`, and bit `5 + i` when that raccoon came from the window's far edge, not from the game, or bit `10 + i`
    /// when it came down from the window's top (`raidFlags`).
    case raid(Int)
  }

  /// The game's tabs (its lives).
  public static let tabCount = 5
  /// A page's name as the game gets it: at most this many characters (the page cuts it to its tab's width anyway).
  public static let tabNameLength = 40

  /// The page's message body (`postMessage({best: 1200})` or `postMessage({sound: true})`), checked.
  public static func message(_ body: Any) -> Message? {
    guard let dict = body as? [String: Any], dict.count == 1, let (key, value) = dict.first else { return nil }
    switch key {
    case "best":
      // A JS number arrives as NSNumber; a JS boolean does too, so it is told apart by its type.
      guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
      let double = number.doubleValue
      guard double.isFinite, double == double.rounded(), double >= 0, double <= Double(maxScore) else { return nil }
      return .best(Int(double))
    case "sound":
      guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
      return .sound(number.boolValue)
    case "taken", "raid":
      guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
      let double = number.doubleValue
      let limit = key == "taken" ? 1 << tabCount : 1 << (3 * tabCount)
      guard double.isFinite, double == double.rounded(), double >= 0, double < Double(limit) else { return nil }
      return key == "taken" ? .taken(Int(double)) : .raid(Int(double))
    default:
      return nil
    }
  }

  /// The best score to keep: never lower than the one kept.
  public static func keptBest(stored: Int, reported: Int) -> Int { max(stored, min(max(reported, 0), maxScore)) }

  /// Where the game keeps its best score and sound switch: `UserDefaults`, except on a private page, where it starts
  /// from nothing and keeps nothing ("Nothing of it is kept", `TabRuntime.isPrivate`).
  public static func keeps(isPrivate: Bool) -> Bool { !isPrivate }

  /// How long the game's tabs wait to be dealt at most, and how many looks in a row (50 ms apart) must find the same
  /// rows in the same places (`dealWaits`).
  public static let dealWait: TimeInterval = 2
  public static let dealSteadyLooks = 3

  /// The game's tabs can't be dealt yet: the sidebar is shown and `eligible` pages could be tabs, but none of their rows
  /// can be read on screen, or the rows on screen are not at rest (`steadyLooks`: the looks in a row that found the same
  /// rows in the same places, this one counted). The sidebar lays its rows out and scrolls them a moment after the page
  /// area, on a workspace switch and at launch. Dealt before it had any, the game would take the sidebar for hidden and
  /// draw a strip of tabs of its own at the top; dealt from a list on its way, it would play for rows out of sight a
  /// moment later, raccoons grabbing pages from parts of the sidebar that aren't visible. After `dealWait` the deal goes
  /// by what is on screen then (none: the strip, as with a hidden sidebar).
  public static func dealWaits(eligible: Int, onScreen: Int, steadyLooks: Int, sidebarShown: Bool, waited: TimeInterval) -> Bool {
    eligible > 0 && sidebarShown && waited < dealWait && (onScreen == 0 || steadyLooks < dealSteadyLooks)
  }

  /// The names the game's tabs get: the first `tabCount` of `titles` that have something to show, each without control
  /// characters and cut to `tabNameLength`.
  public static func tabNames(_ titles: [String]) -> [String] {
    var out: [String] = []
    for title in titles {
      // No control characters, line separators or direction marks (they would reorder or hide text).
      let scalars = title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !unshown.contains($0) }
      let name = String(String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces).prefix(tabNameLength))
      if !name.isEmpty { out.append(name) }
      if out.count == tabCount { break }
    }
    return out
  }

  private static let unshown = CharacterSet(charactersIn: "\u{2028}\u{2029}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}")

  /// A `raid` message's three parts: the tabs a raccoon is out for, those of them whose raccoon came from the window's
  /// far edge, and those whose raccoon came down from the window's top.
  public static func raidFlags(_ value: Int, count: Int) -> (out: [Bool], fromEdge: [Bool], fromTop: [Bool]) {
    (takenFlags(value, count: count), takenFlags(value >> tabCount, count: count), takenFlags(value >> (2 * tabCount), count: count))
  }

  /// Which tabs a `taken` message names: one flag per tab Dew named.
  public static func takenFlags(_ mask: Int, count: Int) -> [Bool] {
    (0..<max(0, min(count, tabCount))).map { mask & (1 << $0) != 0 }
  }

  /// Run before the page's own scripts: what it starts with (`window.__dew`). `tabs` (nil: the page keeps its made-up
  /// names and says nothing of them) goes in as JSON text. `rows`: those tabs are rows in Dew's sidebar, so the game
  /// draws no tabs of its own and its thieves go to the sidebar for them.
  public static func bootstrapScript(best: Int, sound: Bool, tabs: [String]? = nil, rows: Bool = false) -> String {
    let clamped = min(max(best, 0), maxScore)
    var fields = "best: \(clamped), sound: \(sound ? "true" : "false")"
    if let tabs, let data = try? JSONSerialization.data(withJSONObject: tabNames(tabs)), let json = String(data: data, encoding: .utf8) {
      fields += ", tabs: Object.freeze(\(json))"
      if rows { fields += ", rows: true" }
    }
    return "window.__dew = Object.freeze({ \(fields) });"
  }
}
