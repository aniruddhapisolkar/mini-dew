import Foundation

/// The "User agent" setting's Mobile choice (Chrome on an Android phone): its `navigator.platform`. The DevTools path
/// sets it with the user agent; an engine that decides pages' user agents itself (patch 0076) carries no platform, so
/// this script gives it at document start in every frame whose user agent is Chrome on Android's, blank, srcdoc and
/// blob frames included (`matchAboutBlank`). Workers keep the Mac's (scripts don't run there).
public enum MobileNavigatorPlatform {
  public static var source: String {
    #"""
    (() => {
      if (!/\(Linux; Android 10; K\) .* Mobile Safari\//.test(navigator.userAgent)) return;
      try {
        Object.defineProperty(Navigator.prototype, 'platform', { get() { return "\#(SiteUserAgent.mobilePlatform)"; },
                                                                 configurable: true, enumerable: true });
      } catch (e) {}
    })();
    """#
  }

  public static var userScript: UserScript {
    UserScript(name: "dew-mobile-navigator-platform", source: source, injectionTime: .documentStart, allFrames: true,
               matchAboutBlank: true)
  }

  /// Whether any site (a saved row, a private page's own row) or the default row is Mobile: the script is only
  /// installed then, and only for an engine that decides pages' user agents itself.
  @MainActor
  public static func needed(in library: BrowserLibrary) -> Bool {
    let rows = library.pagePreferencesArray + library.privatePagePreferences + [library.defaultPagePreference]
    return rows.contains { $0.userAgent == "Mobile" }
  }
}
