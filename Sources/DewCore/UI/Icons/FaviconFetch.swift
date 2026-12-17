import Foundation

/// Rules for loading page icons (`FaviconLoader`): `data:` URLs, and which failures are worth another try.
public enum FaviconFetch {
  /// The bytes of a `data:` URL (`data:[<type>][;base64],<data>`), nil if it isn't one. Pages that draw their icon
  /// (Slack's unread badge, many web apps) report it as one, a few KB long.
  public static func payload(ofDataURL url: URL) -> Data? {
    guard url.scheme?.lowercased() == "data" else { return nil }
    let string = url.absoluteString
    guard let comma = string.firstIndex(of: ",") else { return nil }
    let header = string[string.index(string.startIndex, offsetBy: 5)..<comma].lowercased()
    let body = percentDecoded(string[string.index(after: comma)...])
    guard header.hasSuffix(";base64") else { return body }
    // Lenient, like browsers: whitespace and other stray characters ignored, base64url accepted, padding optional.
    var base64 = String(decoding: body, as: UTF8.self).compactMap { c -> Character? in
      switch c {
      case "-": return "+"
      case "_": return "/"
      case "a"..."z", "A"..."Z", "0"..."9", "+", "/": return c
      default: return nil
      }
    }.reduce(into: "") { $0.append($1) }
    if base64.count % 4 == 1 { return nil }
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    return Data(base64Encoded: base64)
  }

  /// Percent-escapes decoded byte by byte (the payload needn't be UTF-8); a malformed escape is kept as is.
  private static func percentDecoded(_ s: Substring) -> Data {
    let bytes = Array(s.utf8)
    var out = Data(capacity: bytes.count)
    var i = 0
    while i < bytes.count {
      if bytes[i] == UInt8(ascii: "%"), i + 2 < bytes.count, let high = hexValue(bytes[i + 1]), let low = hexValue(bytes[i + 2]) {
        out.append(high << 4 | low)
        i += 3
      } else {
        out.append(bytes[i])
        i += 1
      }
    }
    return out
  }

  private static func hexValue(_ byte: UInt8) -> UInt8? {
    switch byte {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
    case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
    default: return nil
    }
  }

  /// What a failed try calls for (`FaviconLoader`). Whatever it is, the view shows its fallback meanwhile.
  public enum Retry: Sendable, Equatable {
    /// Final: no such icon (404, not an image, a bad URL, the request canceled).
    case never
    /// The site or its name didn't answer (a timeout, DNS, TLS, 408 / 429 / 5xx): it may be back in a moment (just after
    /// waking) or gone for good (a dead domain), so two more tries, then again only when the network changes.
    case brief
    /// The Mac is offline or its network is changing: every try of `retryDelays`, then again whenever the network changes.
    case untilOnline
  }

  public static func retry(after error: any Error) -> Retry {
    guard let error = error as? URLError else { return .never }
    switch error.code {
    case .notConnectedToInternet, .networkConnectionLost, .internationalRoamingOff, .dataNotAllowed, .callIsActive,
         .cannotLoadFromNetwork, .backgroundSessionWasDisconnected:
      return .untilOnline
    case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed:
      return .brief
    default:
      return .never
    }
  }

  /// Google's favicon service (`FaviconLoader.faviconURL(forSite:)`, `FaviconURL.forPage`): Dew's fallback for a page
  /// whose own icon isn't known. A site it has no icon for, it answers with 404 and a globe of its own: no icon
  /// (`FaviconLoader.fetch`), so the row shows the Dew mark.
  public static func isGoogleFallback(_ url: URL) -> Bool {
    url.host()?.lowercased() == "www.google.com" && url.path() == "/s2/favicons"
  }

  /// A response without an image: worth another try for a request timeout, a rate limit or a server error.
  public static func retry(afterStatus status: Int) -> Retry {
    status == 408 || status == 429 || (500...599).contains(status) ? .brief : .never
  }

  /// Waits before the second, third, … try of an icon that failed for lack of a network (`Retry.untilOnline`; `.brief`
  /// uses the first two).
  public static let retryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(15), .seconds(45), .seconds(120)]
  public static let briefRetries = 2
}
