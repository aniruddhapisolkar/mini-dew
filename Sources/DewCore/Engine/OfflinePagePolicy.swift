import Foundation

/// A page Dew draws in a web view of its own that may never reach the network or the Mac's files (Catch the Raccoon, the
/// views in Dew Agent's answers): its policy and its content rule list.
public enum OfflinePagePolicy {
  /// The page's policy, first in the document's `<head>`: inline styles and scripts, pictures, fonts and media only from
  /// `data:` and `blob:`, and nothing else. A policy only ever adds restrictions, so one of the page's own can't loosen
  /// it, and one in the body is ignored.
  public static let contentSecurityPolicy = [
    "default-src 'none'", "script-src 'unsafe-inline'", "style-src 'unsafe-inline'", "img-src data: blob:",
    "font-src data:", "media-src data: blob:", "connect-src 'none'", "form-action 'none'", "frame-src 'none'",
    "child-src 'none'", "worker-src 'none'", "object-src 'none'", "manifest-src 'none'", "base-uri 'none'",
  ].joined(separator: "; ")

  /// The view's content rule list (WebKit's `WKContentRuleList` JSON): every address that leaves the Mac, or reads its
  /// files, is blocked, whatever asks for it (a picture, a fetch, a beacon, a socket, a style sheet, a font, media).
  /// `data:` and `blob:` stay: they're in the page already. One rule a scheme: the patterns have no alternation (`|`),
  /// and a list that doesn't compile loads nothing.
  public static let blockList = "[" + ["^https?:", "^wss?:", "^ftp:", "^file:"]
    .map { #"{"trigger":{"url-filter":"\#($0)"},"action":{"type":"block"}}"# }.joined(separator: ",") + "]"
}
