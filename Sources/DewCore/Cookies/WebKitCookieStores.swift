import Foundation

/// Where WebKit keeps a data store's cookies (`binarycookies`, see `BinaryCookiesReader`). Verified on macOS 27 with a
/// synthetic probe app (docs/cookies.md "Store locations").
///
/// `home` is the app's home: the container's `Data` directory for a sandboxed app, the user's home otherwise.
public enum WebKitCookieStores {
  /// `WKWebsiteDataStore.default()`. macOS 27 writes `Library/Cookies/Cookies.binarycookies`; older systems used
  /// `Library/HTTPStorages/<bundle-id>.binarycookies` (listed second, for reading only). Unsandboxed apps: unverified
  /// (CFNetwork's per-app store); prefer identifier stores there.
  public static func defaultStoreFiles(home: URL, bundleID: String) -> [URL] {
    [home.appendingPathComponent("Library/Cookies/Cookies.binarycookies", isDirectory: false),
     home.appendingPathComponent("Library/HTTPStorages/\(bundleID).binarycookies", isDirectory: false)]
  }
  // A store kept in a cookie file of its own (SigmaOS's stores) uses that file as is: see
  // `SigmaOSStoreLocator.defaultCookieFileURL` / `workspaceCookieFileURL`.
}
