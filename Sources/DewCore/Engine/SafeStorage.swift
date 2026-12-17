import Foundation

/// The Keychain item Chromium derives its data key from. Chromium keeps its password in the login Keychain under the
/// names CEF is given (`keychain_service_name`, `keychain_account_name`): Dew's own, "Dew Safe Storage" in someone's own
/// Dew and "Dew Dev Safe Storage" in any other copy, never Chromium's default "Chromium Safe Storage".
public enum SafeStorage {
  public struct Names: Equatable, Sendable {
    public var service: String
    public var account: String
  }

  /// Someone's own Dew.
  public static let production = Names(service: "Dew Safe Storage", account: "Dew")
  /// Any other bundle id (dev copies, test runs): never the same item as someone's own Dew.
  public static let development = Names(service: "Dew Dev Safe Storage", account: "Dew")

  public static func names(bundleIdentifier: String?) -> Names {
    bundleIdentifier == DewWire.productionBundleIdentifier ? production : development
  }
}
