import CryptoKit
import Foundation
import Security

/// The account's data key: 256 random bits every Mac of the account
/// keeps. It seals, field by field, everything synced that names a site, a page or the person's content
/// (`LiveSyncRecords.sealedFields`), and makes the opaque ids of sites, visits and cookie sets. The server only ever has
/// it wrapped (`RecoveryCode`), and knows it by a fingerprint (`id`), never the key.
public struct SyncKey: Sendable, Equatable {
  let key: SymmetricKey
  /// The fingerprint the server knows the key by (`synckey/account`'s `keyId`; 16 characters): another key, another id.
  public let id: String
  let fields: SymmetricKey
  let ids: SymmetricKey

  /// `account`: the Dew account's id (live sync's), the salt of every key derived from it.
  public init(key: SymmetricKey, account: String) {
    self.key = key
    let mac = HMAC<SHA256>.authenticationCode(for: Data("dew.sync.keyid.v1".utf8), using: key)
    id = Self.base64URL(Data(mac).prefix(12))
    func derive(_ use: String) -> SymmetricKey {
      HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(account.utf8), info: Data("dew.sync.\(use).v1".utf8), outputByteCount: 32)
    }
    fields = derive("fields")
    ids = derive("ids")
  }

  /// A fresh random key (the first Mac to seal an account, or Reset account making a new one).
  public static func random(account: String) -> SyncKey { SyncKey(key: SymmetricKey(size: .bits256), account: account) }

  /// The `account` every key is salted with, from the Dew user id: live sync's account UUID (`SyncService.accountUUID`,
  /// name-based for an id that isn't one) as `uuidString`. The iOS app, which doesn't build `SyncService`, works it out
  /// here.
  public static func account(userID: String) -> String {
    if let uuid = UUID(uuidString: userID) { return uuid.uuidString }
    var b = Array(SHA256.hash(data: Data("dew-account:\(userID)".utf8)).prefix(16))
    b[6] = (b[6] & 0x0f) | 0x50
    b[8] = (b[8] & 0x3f) | 0x80
    return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])).uuidString
  }

  public static func == (a: SyncKey, b: SyncKey) -> Bool { a.id == b.id }

  var data: Data { key.withUnsafeBytes { Data($0) } }

  static let version = "e1"

  // MARK: Fields

  /// What a sealed value holds: the value, and for a record under an opaque id, its own id (so any of its fields gives
  /// the id back).
  struct Sealed: Codable {
    var i: String?
    var v: LiveValue
  }

  /// One field's value sealed for one record: `e1.<keyId>.<base64>` (AES-GCM with a random nonce; nonce, ciphertext
  /// and tag). The associated data names the collection, the record's (server) id, the field, this key and the version,
  /// so the value can't be moved to another field, record or key. The plaintext is padded to a multiple of `block`
  /// (its length first), so lengths say less. `plainID`: the record's own id when `id` is opaque.
  public func seal(_ value: LiveValue, collection: String, id record: String, field: String, plainID: String? = nil) -> String {
    let plain = (try? JSONEncoder().encode(Sealed(i: plainID, v: value))) ?? Data()
    // Cookie sets (`LiveSyncRecords.cookies`; spelled out, as the iOS app compiles this file without the table).
    let block = collection == "cookies" ? 256 : 32
    var padded = withUnsafeBytes(of: UInt32(plain.count).bigEndian) { Data($0) } + plain
    padded.append(Data(count: (block - padded.count % block) % block))
    // Sealing with a valid key and a random nonce doesn't fail.
    let box = try! AES.GCM.seal(padded, using: fields, authenticating: aad(collection, record, field))
    return "\(Self.version).\(id).\(box.combined!.base64EncodedString())"
  }

  /// A sealed field's value (and the record's own id, when it was sealed with one); nil when it isn't this key's, this
  /// record's or this field's.
  public func open(_ sealed: String, collection: String, id record: String, field: String) -> (value: LiveValue, plainID: String?)? {
    let parts = sealed.split(separator: ".", maxSplits: 2).map(String.init)
    guard parts.count == 3, parts[0] == Self.version, parts[1] == id, let data = Data(base64Encoded: parts[2]),
          let box = try? AES.GCM.SealedBox(combined: data),
          let padded = try? AES.GCM.open(box, using: fields, authenticating: aad(collection, record, field)), padded.count >= 4 else { return nil }
    let length = Int(padded.prefix(4).reduce(0) { $0 << 8 | UInt32($1) })
    guard length <= padded.count - 4, let opened = try? JSONDecoder().decode(Sealed.self, from: padded.dropFirst(4).prefix(length)) else { return nil }
    return (opened.v, opened.i)
  }

  /// Whether `value` is a sealed value (of any key).
  /// A sealed value as the server checks it (`SEALED_VALUE`): `e1.`, a 16-character key id, `.`, then base64. A readable
  /// title that merely starts with "e1." isn't one.
  public static func isSealed(_ value: LiveValue) -> Bool {
    guard let text = value.string else { return false }
    let parts = text.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0] == Substring(version), parts[1].count == 16, !parts[2].isEmpty else { return false }
    func isIDCharacter(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-") }
    let body = parts[2]
    let padding = body.reversed().prefix { $0 == "=" }.count
    guard padding <= 2 else { return false }
    return parts[1].allSatisfy(isIDCharacter)
      && body.dropLast(padding).allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/") }
  }

  func aad(_ collection: String, _ record: String, _ field: String) -> Data {
    Data("dew.sync|\(collection)|\(record)|\(field)|\(id)|\(Self.version)".utf8)
  }

  // MARK: Opaque ids

  /// A record's id on the server where its own would say something (a site's host, a visit's url-derived uuid, a cookie
  /// set's profile and site): `s/` and an HMAC of it. The same on every Mac of the account, so dedupe holds.
  public func opaqueID(_ collection: String, _ plainID: String) -> String {
    "s/" + Self.base64URL(Data(HMAC<SHA256>.authenticationCode(for: Data("\(collection)|\(plainID)".utf8), using: ids)).prefix(16))
  }

  public static func isOpaqueID(_ id: String) -> Bool { id.hasPrefix("s/") }

  static func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}

/// The recovery code: 120 random bits written as 24
/// characters of Crockford's base32, in six groups of four (`7KQ2-M9XD-4TWB-HZ3R-P6NC-8VFA`). It wraps the account's key
/// for the server (`wrap`), so a Mac with no other way in can unwrap it (`unwrap`). Random and long, so a key comes from
/// it with HKDF alone (no slow derivation, which is for passwords people pick).
public struct RecoveryCode: Sendable, Equatable {
  public static let length = 24
  static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

  let bytes: Data

  init(bytes: Data) { self.bytes = bytes }

  /// A new code.
  public static func generate() -> RecoveryCode {
    var bytes = Data(count: 15)
    let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 15, $0.baseAddress!) }
    precondition(status == errSecSuccess, "no randomness")
    return RecoveryCode(bytes: bytes)
  }

  /// The code as typed: case, spaces and dashes don't matter, and the letters people mistake for digits are taken as
  /// them (O as 0, I and L as 1), as Crockford's base32 reads. Nil for anything else.
  public init?(_ typed: String) {
    var values: [UInt8] = []
    for ch in typed.uppercased() where ch != "-" && !ch.isWhitespace {
      let c: Character = ch == "O" ? "0" : (ch == "I" || ch == "L") ? "1" : ch
      guard let v = Self.alphabet.firstIndex(of: c) else { return nil }
      values.append(UInt8(v))
    }
    guard values.count == Self.length else { return nil }
    var out = Data()
    var buffer = 0, bits = 0
    for v in values {
      buffer = (buffer << 5) | Int(v)
      bits += 5
      if bits >= 8 {
        bits -= 8
        out.append(UInt8((buffer >> bits) & 0xFF))
      }
    }
    bytes = out
  }

  /// The 24 characters.
  public var text: String {
    var out = ""
    var buffer = 0, bits = 0
    for byte in bytes {
      buffer = (buffer << 8) | Int(byte)
      bits += 8
      while bits >= 5 {
        bits -= 5
        out.append(Self.alphabet[(buffer >> bits) & 31])
      }
    }
    return out
  }

  /// Its six groups of four, as the page shows them.
  public var groups: [String] { stride(from: 0, to: Self.length, by: 4).map { String(Array(text)[$0..<$0 + 4]) } }

  public var display: String { groups.joined(separator: "-") }

  /// The key the code wraps with, for this account only: a code is no use with another account's wrap.
  func wrapping(account: String) -> SymmetricKey {
    HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: bytes), salt: Data(account.utf8),
                           info: Data("dew.sync.recovery.v1".utf8), outputByteCount: 32)
  }

  /// The wrap's associated data: what it is, which key, whose account.
  static func aad(keyID: String, account: String) -> Data { Data("dew.sync|recovery|\(keyID)|\(account)|1".utf8) }

  /// `key` wrapped with this code, for `synckey/recovery`'s `wrapped`. Base64.
  public func wrap(_ key: SyncKey, account: String) -> String {
    let box = try! AES.GCM.seal(key.data, using: wrapping(account: account), authenticating: Self.aad(keyID: key.id, account: account))
    return box.combined!.base64EncodedString()
  }

  /// The key a wrap holds, when this is its code (and `keyID` its key's): nil for a wrong code.
  public func unwrap(_ wrapped: String, keyID: String, account: String) -> SyncKey? {
    guard let data = Data(base64Encoded: wrapped), let box = try? AES.GCM.SealedBox(combined: data),
          let raw = try? AES.GCM.open(box, using: wrapping(account: account), authenticating: Self.aad(keyID: keyID, account: account)),
          raw.count == 32 else { return nil }
    let key = SyncKey(key: SymmetricKey(data: raw), account: account)
    return key.id == keyID ? key : nil
  }
}

// MARK: Where a Mac keeps it

/// Where this Mac keeps an account's key (one per account: accounts switch on a Mac).
public protocol SyncKeyStore: Sendable {
  func load(account: String) throws -> SyncKey?
  /// Keeps `key` for `account`, replacing one kept before (a code typed after a reset with a new key on another Mac).
  func save(_ key: SyncKey, account: String) throws
  func delete(account: String)
  /// iCloud Keychain's copy of `account`'s key: nil
  /// where this store keeps none.
  func loadSynced(account: String) throws -> SyncKey?
  /// Writes iCloud Keychain's copy, or replaces it in place. False where this store keeps none.
  @discardableResult func saveSynced(_ key: SyncKey, account: String) throws -> Bool
  /// Deletes iCloud Keychain's copy: on every device signed in to the same iCloud account.
  func deleteSynced(account: String)
  /// Deletes this Mac's own copy of `account`'s key and every key set aside for it (`setAside`), never iCloud
  /// Keychain's (Remove from this Mac).
  func deleteKeptOnlyHere(account: String)
}

extension SyncKeyStore {
  /// No iCloud Keychain copy: a file, or a store that isn't the Mac app's own.
  public func loadSynced(account: String) throws -> SyncKey? { nil }
  @discardableResult public func saveSynced(_ key: SyncKey, account: String) throws -> Bool { false }
  public func deleteSynced(account: String) {}
}

extension SyncKeyStore {
  /// The name a key set aside for `account` is kept under (`setAside`).
  public static func asideAccount(_ account: String, keyID: String) -> String { "\(account).aside.\(keyID)" }

  /// A store that can't list its keys deletes the account's own only.
  public func deleteKeptOnlyHere(account: String) { delete(account: account) }

  /// A key set aside for `account`, rebuilt for the account itself (its derived keys are salted with the account's id,
  /// not the name it's kept under).
  public func loadAside(account: String, keyID: String) throws -> SyncKey? {
    try load(account: Self.asideAccount(account, keyID: keyID)).map { SyncKey(key: $0.key, account: account) }
  }

  /// Keeps `key` under another name and drops it as `account`'s: a key the server no longer names isn't lost.
  public func setAside(_ key: SyncKey, account: String) throws {
    try save(key, account: Self.asideAccount(account, keyID: key.id))
    delete(account: account)
  }
}

public enum SyncKeyFailure: Error, Equatable {
  case notAKey
  case keychain(OSStatus)
}

/// In the Keychain: a generic-password item of Dew's (service `com.dewbrowser.macos.sync-key`, account the Dew
/// account's id), never synchronizable, this device only. On the Mac it's in the data-protection Keychain under Dew's
/// own access group (`DewKeychainGroup.mac`, beside the session and Hindsight's keys: never the group the iOS app
/// shares); the login keychain only for a build without one. The iOS app names its own group (`accessGroup`). No
/// earlier build kept it under other names, so there's nothing to hand over.
///
/// iCloud Keychain's copy: the same service and account, synchronizable, in its own group
/// (`DewKeychainGroup.sync`, which the AutoFill extension never lists), `AfterFirstUnlock` (a synchronizable item can't be
/// this device only). The Mac app's store writes and reads it; a build without the data-protection Keychain keeps none.
/// The iOS app's store (its own group named) only reads it, from the group it's given (`readsSynced`): it
/// never writes or deletes it, so the phone's log out leaves the Macs' copy alone.
public struct KeychainSyncKeyStore: SyncKeyStore {
  public static let service = "com.dewbrowser.macos.sync-key"
  static let label = "Dew sync key"
  let keychain: any KeychainItems
  /// `service` but in tests against the real Keychain, which use one of their own.
  let itemService: String
  /// The Keychain access group the item lives in: Dew's Mac group by default; the iOS app names its own, so the
  /// passwords extension's shared group never has it.
  let accessGroup: String?

  /// The group iCloud Keychain's copy is in; nil: none kept.
  let syncedGroup: String?
  /// This store writes (and deletes) the copy: the Mac app's. The iOS app's only reads it.
  let writesSynced: Bool

  /// `accessGroup` nil: the Mac app's store, in Dew's Mac group, writing and reading iCloud Keychain's copy. Named (the
  /// iOS app): that group, and iCloud Keychain's copy read only, from `readsSynced` when given.
  public init(keychain: any KeychainItems = SystemKeychain(), accessGroup: String? = nil, readsSynced: String? = nil) {
    self.init(keychain: keychain, accessGroup: accessGroup, readsSynced: readsSynced, service: Self.service)
  }

  init(keychain: any KeychainItems, accessGroup: String?, readsSynced: String?, service: String) {
    self.keychain = keychain
    itemService = service
    self.accessGroup = accessGroup ?? keychain.accessGroup(DewKeychainGroup.mac)
    if accessGroup == nil {
      syncedGroup = keychain.hasDataProtectionKeychain ? keychain.accessGroup(DewKeychainGroup.sync) : nil
      writesSynced = true
    } else {
      syncedGroup = keychain.hasDataProtectionKeychain ? readsSynced : nil
      writesSynced = false
    }
  }

  func syncedQuery(_ account: String, group: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: itemService, kSecAttrAccount as String: account,
     kSecUseDataProtectionKeychain as String: true, kSecAttrAccessGroup as String: group, kSecAttrSynchronizable as String: true]
  }

  public func loadSynced(account: String) throws -> SyncKey? {
    guard let syncedGroup else { return nil }
    var read = syncedQuery(account, group: syncedGroup)
    read[kSecReturnData as String] = true
    read[kSecMatchLimit as String] = kSecMatchLimitOne
    let (status, value) = keychain.copyMatching(read)
    switch status {
    case errSecItemNotFound: return nil
    case errSecSuccess:
      guard let data = value as? Data, data.count == 32 else { throw SyncKeyFailure.notAKey }
      return SyncKey(key: SymmetricKey(data: data), account: account)
    default: throw SyncKeyFailure.keychain(status)
    }
  }

  @discardableResult public func saveSynced(_ key: SyncKey, account: String) throws -> Bool {
    guard writesSynced, let syncedGroup else { return false }
    let query = syncedQuery(account, group: syncedGroup)
    let updated = keychain.update(query, [kSecValueData as String: key.data])
    if updated == errSecSuccess { return true }
    guard updated == errSecItemNotFound else { throw SyncKeyFailure.keychain(updated) }
    var add = query
    add[kSecValueData as String] = key.data
    add[kSecAttrLabel as String] = Self.label
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
    let added = keychain.add(add)
    guard added == errSecSuccess else { throw SyncKeyFailure.keychain(added) }
    return true
  }

  public func deleteSynced(account: String) {
    guard writesSynced, let syncedGroup else { return }
    _ = keychain.delete(syncedQuery(account, group: syncedGroup))
  }

  func query(_ account: String) -> [String: Any] {
    var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: itemService,
                            kSecAttrAccount as String: account]
    if keychain.hasDataProtectionKeychain {
      q[kSecUseDataProtectionKeychain as String] = true
      if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
    }
    return q
  }

  public func load(account: String) throws -> SyncKey? {
    var read = query(account)
    read[kSecReturnData as String] = true
    read[kSecMatchLimit as String] = kSecMatchLimitOne
    let (status, value) = keychain.copyMatching(read)
    switch status {
    case errSecItemNotFound: return nil
    case errSecSuccess:
      guard let data = value as? Data, data.count == 32 else { throw SyncKeyFailure.notAKey }
      return SyncKey(key: SymmetricKey(data: data), account: account)
    default: throw SyncKeyFailure.keychain(status)
    }
  }

  public func save(_ key: SyncKey, account: String) throws {
    // Replaced in place, never deleted first: a failed add would lose the key.
    let updated = keychain.update(query(account), [kSecValueData as String: key.data])
    if updated == errSecSuccess { return }
    guard updated == errSecItemNotFound else { throw SyncKeyFailure.keychain(updated) }
    var add = query(account)
    add[kSecValueData as String] = key.data
    add[kSecAttrLabel as String] = Self.label
    add[kSecAttrSynchronizable as String] = false
    if keychain.hasDataProtectionKeychain { add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
    let added = keychain.add(add)
    guard added == errSecSuccess else { throw SyncKeyFailure.keychain(added) }
  }

  public func delete(account: String) { _ = keychain.delete(query(account)) }

  /// This Mac's copy and the keys set aside for the account: device-only items in Dew's Mac group (a query without
  /// `kSecAttrSynchronizable` never matches iCloud Keychain's copy, which is in its own group besides).
  public func deleteKeptOnlyHere(account: String) {
    delete(account: account)
    var list = query("")
    list.removeValue(forKey: kSecAttrAccount as String)
    list[kSecAttrSynchronizable as String] = false
    list[kSecReturnAttributes as String] = true
    list[kSecMatchLimit as String] = kSecMatchLimitAll
    let (status, value) = keychain.copyMatching(list)
    guard status == errSecSuccess, let rows = value as? [[String: Any]] else { return }
    let prefix = "\(account).aside."
    for name in rows.compactMap({ $0[kSecAttrAccount as String] as? String }) where name.hasPrefix(prefix) {
      delete(account: name)
    }
  }
}

/// In a file in the data folder, readable only by its owner: for dev copies and test runs, which keep no Keychain items
/// (as `FileHindsightKeyStore`).
public struct FileSyncKeyStore: SyncKeyStore {
  public let directory: URL
  public init(directory: URL) { self.directory = directory }

  func url(_ account: String) -> URL { directory.appendingPathComponent("sync-key-\(account).key") }

  public func load(account: String) throws -> SyncKey? {
    guard let data = try? Data(contentsOf: url(account)) else { return nil }
    guard data.count == 32 else { throw SyncKeyFailure.notAKey }
    return SyncKey(key: SymmetricKey(data: data), account: account)
  }

  public func save(_ key: SyncKey, account: String) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    // Made readable only by its owner from the start, then moved into place in one step.
    let temporary = directory.appendingPathComponent(".sync-key-\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: temporary.path, contents: key.data, attributes: [.posixPermissions: 0o600]) else {
      throw CocoaError(.fileWriteUnknown)
    }
    guard rename(temporary.path, url(account).path) == 0 else {
      try? FileManager.default.removeItem(at: temporary)
      throw CocoaError(.fileWriteUnknown)
    }
  }

  public func delete(account: String) { try? FileManager.default.removeItem(at: url(account)) }

  public func deleteKeptOnlyHere(account: String) {
    delete(account: account)
    // `url(asideAccount(account, keyID:))` for every key id.
    let prefix = "sync-key-\(Self.asideAccount(account, keyID: ""))"
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    for name in names where name.hasPrefix(prefix) { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
  }
}

/// In memory (tests). `iCloud`: one iCloud Keychain shared by the Macs a test signs in to it; nil keeps no copy.
public final class MemorySyncKeyStore: SyncKeyStore, @unchecked Sendable {
  private let lock = NSLock()
  private var keys: [String: SyncKey] = [:]
  public var iCloud: MemoryICloudKeychain?
  public init(iCloud: MemoryICloudKeychain? = nil) { self.iCloud = iCloud }
  public func load(account: String) throws -> SyncKey? { lock.withLock { keys[account] } }
  public func save(_ key: SyncKey, account: String) throws { lock.withLock { keys[account] = key } }
  public func delete(account: String) { lock.withLock { keys[account] = nil } }
  public func deleteKeptOnlyHere(account: String) {
    lock.withLock { keys = keys.filter { $0.key != account && !$0.key.hasPrefix("\(account).aside.") } }
  }
  public func loadSynced(account: String) throws -> SyncKey? { iCloud?.load(account) }
  @discardableResult public func saveSynced(_ key: SyncKey, account: String) throws -> Bool {
    guard let iCloud else { return false }
    iCloud.save(key, account)
    return true
  }
  public func deleteSynced(account: String) { iCloud?.save(nil, account) }
}

/// iCloud Keychain in memory (tests): what one Mac writes, the others read.
public final class MemoryICloudKeychain: @unchecked Sendable {
  private let lock = NSLock()
  private var keys: [String: SyncKey] = [:]
  /// Every write and delete, in order (account, the key's id or nil).
  public private(set) var writes: [(account: String, keyID: String?)] = []
  public init() {}
  public func load(_ account: String) -> SyncKey? { lock.withLock { keys[account] } }
  public func save(_ key: SyncKey?, _ account: String) {
    lock.withLock {
      keys[account] = key
      writes.append((account, key?.id))
    }
  }
}
