import Foundation

/// The tour's practice pages: three small pages kept in the app itself (`data:` addresses), so the Playground works
/// with no network, loads at once, and nothing of it reaches History (which only keeps http, https and file addresses).
/// Each is one friendly sentence, follows light and dark, and has nothing to type into: a key pressed on one is Dew's.
///
/// The words sit in the page's top 120 pt and the rest is empty: the tour's cards lie over the page (the Done step's
/// beside the practice rows, from about 150 pt down), and a card never cuts through a line of the page's words. On a
/// page wide enough the words also start right of where the first and third steps' cards lie (the page's first 370 pt).
public enum PlaygroundPages {
  public static let workspaceTitle = "Playground"
  public static let workspaceIcon = "🛝"

  public struct Page: Sendable, Equatable {
    public var title: String
    public var emoji: String
    public var line: String
  }

  /// In sidebar order. `Page one` is staged only on an empty fresh workspace so something is in front before Lazy Search;
  /// `Page two` is what the tour asks the person to find and mark done (`TourScript.practicePage`).
  public static let pageOne = Page(title: "Page one", emoji: "🌱", line: "This is a practice page. Nothing here can break.")
  public static let pageTwo = Page(title: TourScript.practicePage, emoji: "🎈",
                                   line: "You found it. That's Lazy Search: type a few letters, press Return.")

  public static let pages: [Page] = [pageOne, pageTwo]

  /// What every practice page's address starts with: how one is told from a page the person opened in the Playground.
  public static let addressPrefix = "data:text/html;charset=utf-8,%3C!--dew-playground--%3E"

  public static func url(for page: Page) -> URL {
    let html = """
    <!doctype html><html lang="en"><head><meta charset="utf-8"><title>\(page.title)</title>\
    <meta name="color-scheme" content="light dark"><style>\
    html{color-scheme:light dark}\
    body{margin:0;padding:26px 24px 0;font:15px -apple-system,system-ui,sans-serif;background:Canvas;color:CanvasText;\
    text-align:center;user-select:none;cursor:default}\
    @media (min-width:640px){body{padding-left:330px}}@media (min-width:900px){body{padding-left:394px}}\
    h1{font:700 26px/32px ui-rounded,-apple-system,system-ui,sans-serif;margin:0 0 6px}\
    p{margin:0 auto;max-width:560px;opacity:.7;line-height:22px}\
    </style></head><body><h1>\(page.emoji) \(page.title)</h1><p>\(page.line)</p></body></html>
    """
    // Everything but plain letters and digits is escaped: the address is one token whatever the sentence holds.
    let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
    let escaped = html.addingPercentEncoding(withAllowedCharacters: plain) ?? ""
    return URL(string: addressPrefix + escaped) ?? URL(string: addressPrefix)!
  }

  public static func isPractice(_ url: URL?) -> Bool {
    url?.absoluteString.hasPrefix(addressPrefix) ?? false
  }
}

extension BrowserTab {
  /// One of the tour's practice pages, still on its own address (one the person took somewhere else is theirs).
  public var isPlaygroundPractice: Bool { PlaygroundPages.isPractice(url) }
}
