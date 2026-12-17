import AppKit
import DewCore

/// Builds the BrowserEngine for this launch.
@MainActor
enum EngineWiring {
  /// Launch flags consumed by the engine harness / self-tests; never forwarded to Chromium.
  static let harnessOnlySwitches: Set<String> = ["e2e-background", "e2e-space", "engine-selftest", "fixtures-dir", "engine-perf", "harness-url", "no-sandbox-helpers", "real-media",
                                                  "engine-quit-test", "engine-webstore-test", "system-notifications",
                                                  PowerSourceOverride.launchSwitch, NewerEngineGuard.forceSwitch,
                                                  InstallerHandoff.forceSwitch,
                                                  "installer-check-answer"]

  static let webMCPAtLaunch = false
  static func makeEngine(_ options: LaunchOptions,
                         afterFrameworkLoad: (@MainActor () -> Void)? = nil,
                         onFatalFailure: (@MainActor () -> Void)? = nil) -> any BrowserEngine {
    if options.mockEngine {
      afterFrameworkLoad?()
      return MockBrowserEngine()
    }
    afterFrameworkLoad?()
    return WebKitBrowserEngine(account: accountProfile(options), dataRoot: engineRoot(options),
                               mayAskMacOSForNotifications: !options.isDevOrTestLaunch)
  }
  /// Chromium's root (`root_cache_path`). Each account's data of its own: `Accounts/Chromium`, every account's website
  /// data, each account's profiles named after its folder (`AccountDataFolders.websiteDataDirectory`: Chromium makes
  /// profiles only directly in its root), with Chromium's Mac-wide files (Local State, GPU caches, components, logs).
  /// Otherwise the data folder's `Chromium`, as before.
  static func engineRoot(_ options: LaunchOptions) -> URL {
    if options.accountDirectory != nil {
      return AccountDataFolders(root: options.resolvedUserDataDirectory).websiteDataDirectory
    }
    return options.dataDirectory.appendingPathComponent("Chromium", isDirectory: true)
  }

  /// The open account's profiles (its folder's name), switched in place at an account switch
  /// (`BrowserEngine.closeAccountProfiles` and `openProfiles(ofAccount:)`). The engine self-test `accounts` uses two of its own.
  /// The engine harness opens no account's data (`main.swift`): `--account-data` there puts any suite on account A's
  /// profiles instead, as the app's are with account data (`run-selftest.sh profiles <out> --account-data`).
  static func accountProfile(_ options: LaunchOptions) -> String? {
    if let folder = options.accountDirectory { return folder.lastPathComponent }
#if DEW_E2E
    if let folder = Harness.hooks?.selfTestAccountFolder, options.engineHarness {
      if options.accountData == true { return folder }
      if case let .some(.some(suite)) = options.passthroughSwitches["engine-selftest"], suite.split(separator: ",").contains("accounts") {
        return folder
      }
    }
#endif
    return nil
  }

}
