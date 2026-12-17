import Foundation

/// The full builds the "User agent" setting's presets report in their client hints (`SiteUserAgent.metadata`). Chrome
/// and Mobile report the engine's own Chromium build, for "Chromium", "Google Chrome" and the full version alike. Edge
/// is numbered in Microsoft's own series, so Edge reports Edge for Mac's latest real build of the engine's Chromium
/// major (`edgeMacByMajor`), from Microsoft's public release feed (edgeupdates.microsoft.com/api/products): stable, else
/// beta or dev of that major. The engine train writes the engine's major there when it moves the engine. A major never
/// borrows another's build, and a build is never made up: a major missing here reports the engine's own build.
/// Nothing is fetched on the user's Mac.
public enum SiteUserAgentVersions {
  /// `build` when it is of `major` (a full four-part version), else nil.
  static func of(_ major: Int, _ build: String?) -> String? {
    guard let build, build.split(separator: ".").count == 4, build.hasPrefix("\(major).") else { return nil }
    return build
  }

  public static func edgeMac(major: Int) -> String? { of(major, edgeMacByMajor[major]) }
}
