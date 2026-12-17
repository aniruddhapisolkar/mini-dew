import Foundation

/// The host as the top bar's address shows it ("Show website address"): with the port when the address names one other
/// than its scheme's own, as other browsers show it (`127.0.0.1:8080`, `localhost:3000`), so two local servers on
/// different ports don't look like one site; an IPv6 host in its brackets (`[::1]:8080`).
public enum AddressHost {
  public static func text(_ comps: URLComponents) -> String {
    guard var host = comps.host, !host.isEmpty else { return "" }
    if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
    // The scheme's own port isn't shown: the engine drops it from a committed address, but the address a navigation
    // starts with is the page's until then (`TabRuntime.navigate`), as it was typed.
    guard let port = comps.port, port != defaultPort(comps.scheme) else { return host }
    return "\(host):\(port)"
  }

  /// An address's path, query or fragment as shown, decoded (`URLComponents.path`, `.query`, `.fragment`), on one line:
  /// a line break in it (`%0A`, `%0D`, a vertical tab, a form feed, a line or paragraph separator) stays percent-encoded,
  /// as other browsers show it, instead of breaking the address over lines above and below its row.
  public static func oneLine(_ decoded: String) -> String {
    guard decoded.contains(where: \.isNewline) else { return decoded }
    var out = ""
    for character in decoded {
      guard character.isNewline else {
        out.append(character)
        continue
      }
      for byte in String(character).utf8 { out += String(format: "%%%02X", byte) }
    }
    return out
  }

  private static func defaultPort(_ scheme: String?) -> Int? {
    switch scheme?.lowercased() {
    case "http", "ws": 80
    case "https", "wss": 443
    default: nil
    }
  }
}
