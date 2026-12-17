import AppKit
import DewCore
import os

/// A build made with Private/ says so (`DewPrivateExpected` in its Info.plist, from Private/Config/Server.xcconfig), and
/// then must find its private side at launch: a lookup that misses (a renamed class, a stripped object file) would
/// otherwise ship Dew without its AI features and without an error. A Debug build stops; a released one logs a fault.
/// The release publisher checks the same before it publishes.
@MainActor
enum PrivateExpected {
  /// The private classes a build with Private/ must find (nil: all found, or a build without Private/).
  static func missing(bundle: Bundle = .main) -> [String]? {
    guard (bundle.object(forInfoDictionaryKey: "DewPrivateExpected") as? String) == "YES" else { return nil }
    var missing: [String] = []
    if DewExtras.core == nil { missing.append("DewCorePrivateExtras") }
    if AppExtras.object == nil { missing.append("DewAppPrivateExtras") }
    return missing.isEmpty ? nil : missing
  }

  /// Checked once at launch (`AppDelegate`).
  static func check() {
    guard let missing = missing() else { return }
    Logger(subsystem: Bundle.main.bundleIdentifier ?? "Dew", category: "build")
      .fault("Built with Private/ but missing \(missing.joined(separator: ", "), privacy: .public)")
    assertionFailure("Built with Private/ but missing \(missing.joined(separator: ", ")): Private/ wasn't compiled in")
  }
}
