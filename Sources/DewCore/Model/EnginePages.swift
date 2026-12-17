import Foundation

/// Chromium's own pages that Dew shows as its own: `dew://extensions` is Chromium's
/// `chrome://extensions` (its subpages and `?id=…` too). The app stores, shows and syncs the `dew://` address; the
/// engine loads and reports the `chrome://` one (`CEFBrowserHandle` maps both ways). Only extension management is
/// Dew's: other `chrome://` pages (settings, flags, version, gpu…) keep their own address and fail with Dew's card
/// (`DewBlockedPages.h`), and an unknown `dew://` page is still never loaded (`TabRuntime`).
public enum EnginePages {
  /// The `chrome://` hosts Dew shows under `dew://`.
  public nonisolated static let hosts: Set<String> = ["extensions"]
  public nonisolated static let engineScheme = "chrome"

  /// `dew://extensions…`.
  public nonisolated static func isEnginePage(_ url: URL?) -> Bool {
    guard let url, BrowserTab.isInternal(url), let host = url.host()?.lowercased() else { return false }
    return hosts.contains(host)
  }

  /// What the engine loads: `dew://extensions…` → `chrome://extensions…`; anything else as it is.
  public nonisolated static func engineURL(_ url: URL) -> URL {
    guard isEnginePage(url) else { return url }
    return replacingScheme(of: url, with: engineScheme)
  }

  /// What Dew shows and keeps: `chrome://extensions…` → `dew://extensions…` (Chromium's bare `chrome://extensions/`
  /// as `dew://extensions`); anything else as it is.
  public nonisolated static func appURL(_ url: URL) -> URL {
    guard url.scheme?.lowercased() == engineScheme, let host = url.host()?.lowercased(), hosts.contains(host) else { return url }
    let mapped = replacingScheme(of: url, with: BrowserTab.internalScheme)
    guard var c = URLComponents(url: mapped, resolvingAgainstBaseURL: false), c.path == "/", c.query == nil, c.fragment == nil else {
      return mapped
    }
    c.path = ""
    return c.url ?? mapped
  }

  public nonisolated static func appURL(_ url: URL?) -> URL? { url.map(appURL) }

  private nonisolated static func replacingScheme(of url: URL, with scheme: String) -> URL {
    guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
    c.scheme = scheme
    c.host = c.host?.lowercased()
    return c.url ?? url
  }
}
