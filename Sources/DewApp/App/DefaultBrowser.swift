import AppKit
import DewCore
import os

/// The app that opens https links, as Settings and setup show it: its bundle id and its name (made on any thread).
struct DefaultBrowserApp: Sendable {
  var url: URL?
  var bundleIdentifier: String?
  var name: String?

  init(url: URL?) {
    self.url = url
    bundleIdentifier = url.flatMap { Bundle(url: $0)?.bundleIdentifier }
    name = url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
  }

  /// macOS's default browser now (LaunchServices).
  static func current() -> DefaultBrowserApp { DefaultBrowserApp(url: DefaultBrowser.systemDefaultBrowser()) }
}

/// Whether Dew handles http(s) links, and asking macOS to make it so.
@MainActor
enum DefaultBrowser {
  nonisolated private static let log = Logger(subsystem: "com.dewbrowser.macos", category: "onboarding")

  /// LaunchServices' answer (any thread: `LaunchPrefetch` asks while the engine starts).
  nonisolated static func systemDefaultBrowser() -> URL? {
    NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
  }

  /// By bundle identifier, not by executable name.
  static var isDew: Bool {
    systemDefaultBrowser().flatMap { Bundle(url: $0)?.bundleIdentifier } == Bundle.main.bundleIdentifier
  }

  /// Dew handles http links (the first half of `askMacOS`'s change; `isDew` reads https).
  static var handlesHTTP: Bool {
    NSWorkspace.shared.urlForApplication(toOpen: URL(string: "http://example.com")!)
      .flatMap { Bundle(url: $0)?.bundleIdentifier } == Bundle.main.bundleIdentifier
  }

  /// Link routers that can hand links to Dew (matched by executable name).
  static let browserPrompters = ["OpenIn", "Choosy", "Browserosaurus", "Bumpr", "Switchbar", "Finicky", "Browserism", "Browser Ninja",
                                 "BrowserFairy", "Overbrowsered", "Velja", "Redirector", "OLW", "OpenWith"]

  /// Tests: what `status` says instead of macOS. A test copy is never the default browser, so Settings' "Links from
  /// other apps" rows (link rules too) are grayed and take no clicks without it.
  static var statusOverride: DefaultBrowserStatus?

  static var status: DefaultBrowserStatus {
    if let statusOverride { return statusOverride }
    if isDew { return .dew }
    let executable = systemDefaultBrowser().flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleExecutable"] as? String }
    return executable.map(browserPrompters.contains) == true ? .linkRouter : .other
  }

  /// Asks macOS to make Dew the http(s) handler: it shows its prompt ("Use “Dew”" / "Keep “Safari”"), and the call
  /// returns once that's answered. One ask: a yes for http sets https and HTML too (`DefaultBrowserAsk`). `false` when
  /// macOS said no (Keep, or it couldn't ask).
  static func askMacOS() async -> Bool {
    var asked = "http"
    do {
      try await DefaultBrowserAsk.run(handlesHTTP: handlesHTTP) { scheme in
        asked = scheme
        try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: scheme)
      }
      return true
    } catch {
      let scheme = asked
      log.notice("default browser: macOS didn't make Dew the \(scheme, privacy: .public) handler: \(error.localizedDescription, privacy: .public)")
      return false
    }
  }

  /// Asks macOS (`askMacOS`), then after a yes waits up to `timeout` for the change; after a no it
  /// doesn't wait for a change that won't come. Returns whether Dew is the default browser.
  static func makeDewDefault(timeout: TimeInterval = 6) async -> Bool {
    if isDew { return true }
    guard await askMacOS() else { return isDew }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if isDew { return true }
      try? await Task.sleep(nanoseconds: 200_000_000)
    }
    return isDew
  }
}
