import Foundation
import IOKit

// Kept apart from `DewBackendConfig.swift`, which the iOS app compiles by path too, so no IOKit here.
extension DewBackendConfig {
  private static let cachedMachineID: String? = {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    return IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
  }()

  /// This Mac's hardware UUID (`IOPlatformUUID`), cached once for the process lifetime (or nil when IOKit doesn't say).
  public static func machineID() -> String? { cachedMachineID }
}
