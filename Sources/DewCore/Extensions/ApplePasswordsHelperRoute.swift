import Foundation

/// Whether Apple's iCloud Passwords helper (`PasswordManagerBrowserExtensionHelper`, in Safari's cryptex) starts for
/// Dew. macOS enforces the helper's parent launch constraint, kept in its code signature: the browser that starts it must
/// be on Apple's list (signing id and team), or, in newer helpers, hold Apple's browser passkey entitlement, which Dew's
/// release has. Dew reads that constraint instead of guessing from a version number: it is what macOS checks, and the
/// helper ships with Safari, whose versions don't line up with macOS's.
public enum ApplePasswordsHelperRoute: Equatable, Sendable {
  /// The constraint names the passkey entitlement or this app's bundle id: macOS lets Dew start it.
  case accepts
  /// The constraint names neither: macOS stops the helper, and the extension can't connect.
  case refuses
  /// No helper here, or a signature Dew can't read.
  case unknown

  public static let entitlement = "com.apple.developer.web-browser.public-key-credential"
  public static let helperExecutable = "/System/Cryptexes/App/System/Library/CoreServices/"
    + "PasswordManagerBrowserExtensionHelper.app/Contents/MacOS/PasswordManagerBrowserExtensionHelper"

  /// This Mac's helper, for the app with `bundleID`.
  public static func current(bundleID: String) -> Self {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: helperExecutable), options: .alwaysMapped) else { return .unknown }
    return of(executable: data, bundleID: bundleID)
  }

  /// The route `executable`'s parent constraint gives the app with `bundleID`. The constraint is DER; a key or an
  /// identifier in it is a UTF8String (tag 0x0c, its length, its bytes), so each is looked for whole.
  public static func of(executable: Data, bundleID: String) -> Self {
    guard let constraint = parentConstraint(in: executable) else { return .unknown }
    return [entitlement, bundleID].contains { constraint.range(of: derString($0)) != nil } ? .accepts : .refuses
  }

  /// A DER UTF8String: tag, length (one byte under 128, else 0x8n and n bytes of length, big-endian), bytes.
  static func derString(_ s: String) -> Data {
    let bytes = Data(s.utf8)
    var length = withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { Data($0) }
    length = length.drop { $0 == 0 }
    let header = bytes.count < 128 ? Data([UInt8(bytes.count)]) : Data([0x80 | UInt8(length.count)]) + length
    return Data([0x0c]) + header + bytes
  }

  /// The parent launch constraint blob (code signature slot 9, magic 0xfade8181) of `executable`'s slice for this
  /// Mac's architecture (the first slice when none matches).
  static func parentConstraint(in executable: Data) -> Data? {
    let file = [UInt8](executable)
    func u32(_ at: Int, big: Bool) -> Int? {
      guard at >= 0, at + 4 <= file.count else { return nil }
      let b = file[at..<at + 4].map(UInt32.init)
      return Int(big ? b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3] : b[3] << 24 | b[2] << 16 | b[1] << 8 | b[0])
    }
    #if arch(arm64)
    let cpu = 0x0100_000c
    #else
    let cpu = 0x0100_0007
    #endif
    var slice = 0
    if u32(0, big: true) == 0xcafe_babe, let count = u32(4, big: true) {  // fat: 20-byte entries, big-endian
      let offsets = (0..<min(count, 16)).compactMap { i -> (Int, Int)? in
        guard let type = u32(8 + i * 20, big: true), let offset = u32(16 + i * 20, big: true) else { return nil }
        return (type, offset)
      }
      guard let first = offsets.first else { return nil }
      slice = (offsets.first { $0.0 == cpu } ?? first).1
    }
    guard u32(slice, big: false) == 0xfeed_facf, let commands = u32(slice + 16, big: false) else { return nil }
    var at = slice + 32, signature: Int?
    for _ in 0..<min(commands, 512) {
      guard let cmd = u32(at, big: false), let size = u32(at + 4, big: false), size >= 8 else { return nil }
      if cmd == 0x1d { signature = u32(at + 8, big: false).map { slice + $0 } }  // LC_CODE_SIGNATURE: dataoff
      at += size
    }
    guard let blob = signature, u32(blob, big: true) == 0xfade_0cc0, let count = u32(blob + 8, big: true) else { return nil }
    for i in 0..<min(count, 64) where u32(blob + 12 + i * 8, big: true) == 9 {
      guard let offset = u32(blob + 16 + i * 8, big: true), u32(blob + offset, big: true) == 0xfade_8181,
            let length = u32(blob + offset + 4, big: true), length >= 8, blob + offset + length <= file.count else { return nil }
      return Data(file[(blob + offset)..<(blob + offset + length)])
    }
    return nil
  }
}
