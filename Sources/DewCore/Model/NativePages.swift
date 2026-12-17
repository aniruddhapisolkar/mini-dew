import Foundation

/// Dew's own pages drawn natively in the page's place, with no browser (as New Page is): `dew://agents`, the coding
/// agents' past threads, and `dew://agents/live`, the agents at work. They're opened by Dew, never loaded, and a page
/// can't open one.
public enum NativePages {
  /// `dew://agents…`: the agents' `DewPage`.
  public nonisolated static func isNative(_ url: URL?) -> Bool {
    guard let url, BrowserTab.isInternal(url), let host = url.host()?.lowercased() else { return false }
    return host == "agents"
  }

  /// The past threads page.
  public nonisolated static let agentsURL = URL(string: "dew://agents")!
  /// The live wall: the agents at work on this Mac.
  public nonisolated static let liveURL = URL(string: "dew://agents/live")!

  /// `dew://agents/live` (any trailing slash).
  public nonisolated static func isLive(_ url: URL?) -> Bool {
    guard isNative(url), let path = url?.path() else { return false }
    return path == "/live" || path == "/live/"
  }

  /// A native page's title.
  public nonisolated static func title(_ url: URL?) -> String? {
    guard isNative(url) else { return nil }
    return isLive(url) ? "Agents at work" : "Agent threads"
  }
}
