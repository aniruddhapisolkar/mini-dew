import CryptoKit
import Foundation
import Security

/// Hindsight's key: one random 256-bit key per profile, kept outside the database,
/// from which the key SQLCipher encrypts the whole file with is derived. Every page of the file, its WAL and the search
/// index in it are encrypted; what's in them (addresses, titles, text, the index's words) can't be read without it.
public struct HindsightKeys: Sendable {
  let file: SymmetricKey

  public init(key: SymmetricKey) {
    file = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Data("dew.hindsight.file.v1".utf8), outputByteCount: 32)
  }

  /// A fresh random key (tests; `HindsightKeyStore`s make theirs the same way).
  public static func random() -> HindsightKeys { HindsightKeys(key: SymmetricKey(size: .bits256)) }

  /// SQLCipher's `PRAGMA key` with the key itself (the `x'…'` form): opening a connection skips the passphrase
  /// derivation, which is for passwords people pick, not a random key.
  var pragma: String {
    let hex = file.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    return "PRAGMA key = \"x'\(hex)'\""
  }
}

/// Where the profile's Hindsight key is kept. Loading and making a key are apart, so a key is only made when Dew decides
/// to (a missing key is never a reason to lose a file: `HindsightService` sets the file aside first).
public protocol HindsightKeyStore: Sendable {
  /// The key; nil when there's none. Throws when there's one it can't read (`HindsightKeyFailure`). `allowingUI`
  /// false: never a Keychain dialog (a locked keychain, or an item whose access list doesn't name this build, fails
  /// instead), for the retries Dew makes on its own.
  func load(allowingUI: Bool) throws -> SymmetricKey?
  /// A new key, when there's none: fails when there's one already (`HindsightKeyFailure.exists`), so a key is never
  /// replaced by accident.
  func create() throws -> SymmetricKey
  /// The key goes (Delete everything): what was kept under it can never be read again.
  func delete()
  /// Whether a read can't bring up the dialog that unlocks a locked keychain. Asking shows nothing.
  var isUnlocked: Bool { get }
}

/// Why the key couldn't be had, and whether Dew may ask again on its own.
public enum HindsightKeyProblem: Equatable, Sendable {
  /// The Keychain didn't give it (locked, unreachable): Dew asks again on its own, quietly, once it's unlocked.
  case unreachable
  /// The person refused or canceled the Keychain's dialog: only Settings' Try again asks again.
  case refused

  /// `keychainWasLocked`: the keychain was locked before the read, so a cancel was of the unlock dialog, not of letting
  /// Dew have the key: still unreachable, and a later unlock retries.
  public init(status: OSStatus, keychainWasLocked: Bool = false) {
    let refusal = status == errSecAuthFailed || status == errSecUserCanceled
    self = refusal && !keychainWasLocked ? .refused : .unreachable
  }

  /// Whether Dew's own retry, when it becomes the active app, may read now: not after a refusal (the dialog would come
  /// back at every switch), not while the keychain is locked (the read would ask to unlock it). A process-wide "no
  /// dialogs" switch would quiet it too, but for every other Keychain read in Dew at the same time (filling in a
  /// sign-in, just when Dew becomes active).
  public func retriesQuietly(keychainUnlocked: Bool) -> Bool { self == .unreachable && keychainUnlocked }
}

extension HindsightKeyStore {
  public func load() throws -> SymmetricKey? { try load(allowingUI: true) }
}

public enum HindsightKeyFailure: Error, Equatable {
  /// There's an item, but not a 256-bit key.
  case notAKey
  /// A key was to be made, but there's one already.
  case exists
  /// The Keychain answered something other than the key or "none" (locked, denied).
  case keychain(OSStatus)
}

/// The key in a file in the profile, readable only by its owner. For dev copies and test runs, which keep no Keychain
/// items (`BackendWiring.tokenStore` chooses the same way); weaker than the Keychain, since the file sits next to the
/// database it opens.
public struct FileHindsightKeyStore: HindsightKeyStore {
  public let url: URL
  public init(url: URL) { self.url = url }

  public func load(allowingUI: Bool) throws -> SymmetricKey? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    let data = try Data(contentsOf: url)
    guard data.count == 32 else { throw HindsightKeyFailure.notAKey }
    return SymmetricKey(data: data)
  }

  public func create() throws -> SymmetricKey {
    guard !FileManager.default.fileExists(atPath: url.path) else { throw HindsightKeyFailure.exists }
    let key = SymmetricKey(size: .bits256)
    let data = key.withUnsafeBytes { Data($0) }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: [.withoutOverwriting])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    return key
  }

  public func delete() { try? FileManager.default.removeItem(at: url) }

  public var isUnlocked: Bool { true }
}

/// The key in the Keychain: a generic-password item of Dew's (service `com.dewbrowser.macos.hindsight`, account the
/// profile's key), never synchronizable, readable without a prompt only by Dew. Something copying the profile folder
/// gets a database it can't read. The login keychain for now, while the app has no keychain access group; the
/// data-protection Keychain, this device only, once the app has one.
public struct KeychainHindsightKeyStore: HindsightKeyStore {
  public static let service = "com.dewbrowser.macos.hindsight"
  static let label = "Dew Hindsight"
  let account: String
  let keychain: any KeychainItems

  let unlocked: @Sendable () -> Bool

  public init(profileKey: String, keychain: any KeychainItems = SystemKeychain(),
              unlocked: @escaping @Sendable () -> Bool = KeychainHindsightKeyStore.defaultKeychainUnlocked) {
    account = profileKey
    self.keychain = keychain
    self.unlocked = unlocked
  }

  /// The data-protection Keychain has no lock of its own to ask about; the login keychain's state is read without UI.
  public var isUnlocked: Bool { keychain.hasDataProtectionKeychain || unlocked() }

  /// The default keychain's lock state (`SecKeychainGetStatus`, which shows nothing).
  public static func defaultKeychainUnlocked() -> Bool {
    var status: SecKeychainStatus = 0
    guard SecKeychainGetStatus(nil, &status) == errSecSuccess else { return false }
    return status & SecKeychainStatus(kSecUnlockStateStatus) != 0
  }

  func query() -> [String: Any] {
    var q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.service,
      kSecAttrAccount as String: account,
    ]
    if keychain.hasDataProtectionKeychain {
      q[kSecUseDataProtectionKeychain as String] = true
      if let group = keychain.accessGroup(DewKeychainGroup.mac) { q[kSecAttrAccessGroup as String] = group }
    }
    return q
  }

  public func load(allowingUI: Bool) throws -> SymmetricKey? {
    try load(query(), allowingUI: allowingUI)
  }

  private func load(_ query: [String: Any], allowingUI: Bool) throws -> SymmetricKey? {
    var read = query
    read[kSecReturnData as String] = true
    read[kSecMatchLimit as String] = kSecMatchLimitOne
    // Honored by the data-protection Keychain. The login keychain ignores it for an access list that needs the person's
    // OK (checked 2026-11-07, macOS 26.7: the read waited on the dialog), so Dew's own retries also go by
    // `HindsightKeyProblem.retriesQuietly`: never after a refusal, never while the keychain is locked.
    if !allowingUI { read[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail }
    let (status, value) = keychain.copyMatching(read)
    switch status {
    case errSecItemNotFound: return nil
    case errSecSuccess:
      guard let data = value as? Data, data.count == 32 else { throw HindsightKeyFailure.notAKey }
      return SymmetricKey(data: data)
    default: throw HindsightKeyFailure.keychain(status)
    }
  }

  /// The item that keeps `key` (never synchronizable).
  func newItem(_ key: SymmetricKey) -> [String: Any] {
    var add = query()
    add[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
    add[kSecAttrLabel as String] = Self.label
    add[kSecAttrSynchronizable as String] = false
    if keychain.hasDataProtectionKeychain { add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
    return add
  }

  public func create() throws -> SymmetricKey {
    let key = SymmetricKey(size: .bits256)
    let added = keychain.add(newItem(key))
    if added == errSecDuplicateItem { throw HindsightKeyFailure.exists }
    guard added == errSecSuccess else { throw HindsightKeyFailure.keychain(added) }
    return key
  }

  public func delete() {
    _ = keychain.delete(query())
  }
}
