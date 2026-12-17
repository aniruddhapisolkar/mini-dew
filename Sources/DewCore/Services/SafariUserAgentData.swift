import Foundation

/// The "User agent" setting's Safari choice: real Safari has no `navigator.userAgentData` (nor `NavigatorUAData`), but
/// Chromium keeps the object, with no brands, under a user agent override without client hints. This script removes
/// both at document start, before the page's own scripts, in every frame whose user agent is Safari's shape: the
/// page and its same-process frames under the override (`TabRuntime.userAgentPolicy`), never a frame that kept the
/// engine's own (a cross-site frame in its own process). Workers keep theirs (scripts don't run there). This is the
/// fallback for engines without Chromium patch 0076, which removes both itself in every frame and worker whose user
/// agent comes without client hints (`needed`'s `engineHides`).
public enum SafariUserAgentData {
  public static let source = #"""
  (() => {
    const ua = navigator.userAgent;
    if (/Chrome\/|Chromium\//.test(ua) || !/Version\/[\d.]+ Safari\//.test(ua)) return;
    try { delete Navigator.prototype.userAgentData; } catch (e) {}
    try { delete globalThis.NavigatorUAData; } catch (e) {}
  })();
  """#

  /// Blank, srcdoc and blob frames too (a fresh iframe a page makes to read an untouched `navigator`): a frame that kept
  /// the object beside a top frame without it would show the change. Not a `window.open()` with no address: that
  /// window has the engine's own user agent (the override doesn't reach it), so the script leaves it as it is.
  public static let userScript = UserScript(name: "dew-safari-user-agent-data", source: source, injectionTime: .documentStart,
                                            allFrames: true, matchAboutBlank: true)

  /// Whether any site (a saved row, a private page's own row) or the default row loads as Safari: the script is only
  /// installed then. Not on an engine with Chromium patch 0076 (`engineHides`, `BrowserEngine.supportsWorkerUserAgents`):
  /// it removes both itself, in every frame and worker whose user agent comes without client hints, so the all-frames
  /// script (which turns off patch 0056's zero-JS subframe path) isn't needed.
  @MainActor
  public static func needed(in library: BrowserLibrary, engineHides: Bool) -> Bool {
    guard !engineHides else { return false }
    let rows = library.pagePreferencesArray + library.privatePagePreferences + [library.defaultPagePreference]
    return rows.contains { $0.userAgent == "Safari" }
  }
}
