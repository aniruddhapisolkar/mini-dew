import Foundation
import Security

/// Dew's passkeys in the macOS Keychain, beside the logins (`KeychainPasswordStore`), with the same configuration:
/// the data-protection keychain in Dew's shared access group when the build has one (else the login keychain, as for
/// logins), iCloud-synchronizable as the logins are, and each Dew account's own.
///
/// One generic password per passkey: Dew's creator 'DewB' and the type 'DwPK'; its service the account's security
/// domain (`dew-account:<id>`, or `dew-passkeys` when the store isn't divided by account); its account
/// `<rpId>/<credential id, base64url>`; its label "github.com (octocat)". What lists need (`Passkey`: ids, names,
/// created) is JSON in the item's generic attribute, so listing never reads a key; the item's data is the P-256 private
/// key (32 bytes), read only by the authenticator after the person's Touch ID. Not Secure Enclave: a key made there
/// can never leave that Mac, so it couldn't sync (docs/passkeys-dew-store.md, "Storage").
public final class KeychainPasskeyStore: PasskeyStore, @unchecked Sendable {
  /// 'DwPK': a passkey.
  public static let itemType: UInt32 = 0x4477_504B
  public static let unscopedService = "dew-passkeys"
  public static let itemDescription = "Passkey"

  private let lock = NSLock()
  private let configuration: KeychainPasswordStore.Configuration
  private var dataProtection: Bool
  private let keychain: any KeychainItems

  public init(configuration: KeychainPasswordStore.Configuration, keychain: any KeychainItems = SystemKeychain()) {
    self.configuration = configuration
    self.dataProtection = configuration.useDataProtectionKeychain && keychain.hasDataProtectionKeychain
    self.keychain = keychain
  }

  /// Whose passkeys: the item service, or nil when the store is divided by account and none owns the open data.
  var service: String? {
    guard let account = configuration.account else { return Self.unscopedService }
    return account.accountID.map(KeychainPasswordStore.securityDomain(account:))
  }

  public var canSave: Bool { service != nil }

  public var syncsNewItems: Bool { lock.withLock { dataProtection } && configuration.synchronizable() }

  // MARK: Queries (pure; unit-tested)

  static func baseQuery(service: String, dataProtection: Bool, accessGroup: String?) -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrCreator as String: NSNumber(value: KeychainPasswordStore.creator),
      kSecAttrType as String: NSNumber(value: itemType),
      kSecAttrService as String: service,
    ]
    if dataProtection {
      query[kSecUseDataProtectionKeychain as String] = true
      if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
      query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
    }
    return query
  }

  static func itemAccount(_ passkey: Passkey) -> String { "\(passkey.rpID.lowercased())/\(passkey.credentialID.base64URLEncoded)" }

  static func credentialID(fromItemAccount account: String) -> Data? {
    account.split(separator: "/", maxSplits: 1).last.flatMap { Data(base64URLEncoded: String($0)) }
  }

  static func newItemAttributes(_ passkey: Passkey, privateKey: Data, synchronizable: Bool) throws -> [String: Any] {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    var attributes: [String: Any] = [
      kSecAttrAccount as String: itemAccount(passkey),
      kSecAttrLabel as String: "\(passkey.rpID) (\(passkey.accountName))",
      kSecAttrDescription as String: itemDescription,
      kSecAttrGeneric as String: try encoder.encode(passkey),
      kSecValueData as String: privateKey,
    ]
    if synchronizable { attributes[kSecAttrSynchronizable as String] = true }
    return attributes
  }

  static func passkey(fromAttributes item: [String: Any]) -> Passkey? {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    guard let json = item[kSecAttrGeneric as String] as? Data, var passkey = try? decoder.decode(Passkey.self, from: json),
          let account = item[kSecAttrAccount as String] as? String,
          credentialID(fromItemAccount: account) == passkey.credentialID else { return nil }
    passkey.synced = (item[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue ?? false
    return passkey
  }

  // MARK: PasskeyStore

  public func passkeys() throws -> [Passkey] {
    guard let service else { return [] }
    return try run { dataProtection, group -> Outcome<[Passkey]> in
      var query = Self.baseQuery(service: service, dataProtection: dataProtection, accessGroup: group)
      query[kSecMatchLimit as String] = kSecMatchLimitAll
      query[kSecReturnAttributes as String] = true
      let (status, result) = keychain.copyMatching(query)
      if status == errSecItemNotFound { return .success([]) }
      guard status == errSecSuccess else { return .failure(status) }
      let items = result as? [[String: Any]] ?? []
      return .success(items.compactMap(Self.passkey(fromAttributes:)).sorted { $0.created < $1.created })
    }
  }

  public func privateKey(credentialID: Data) throws -> Data? {
    guard let service, let passkey = try passkeys().first(where: { $0.credentialID == credentialID }) else { return nil }
    return try run { dataProtection, group -> Outcome<Data?> in
      var query = Self.baseQuery(service: service, dataProtection: dataProtection, accessGroup: group)
      query[kSecAttrAccount as String] = Self.itemAccount(passkey)
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      query[kSecReturnData as String] = true
      let (status, result) = keychain.copyMatching(query)
      if status == errSecItemNotFound { return .success(nil) }
      guard status == errSecSuccess else { return .failure(status) }
      return .success(result as? Data)
    }
  }

  /// The same passkey saved again (sync turned on): updated in place. A new one for an account the site already has a
  /// passkey for: added first, then the old one deleted, so a failed write never loses a key.
  public func save(_ passkey: Passkey, privateKey: Data) throws {
    guard let service else { throw PasswordStoreError.noAccount }
    let existing = try passkeys(rpID: passkey.rpID)
    let synchronizable = configuration.synchronizable()
    try run { dataProtection, group -> Outcome<Void> in
      var add = Self.baseQuery(service: service, dataProtection: dataProtection, accessGroup: group)
      add.removeValue(forKey: kSecAttrSynchronizable as String)
      guard let attributes = try? Self.newItemAttributes(passkey, privateKey: privateKey,
                                                           synchronizable: dataProtection && synchronizable) else {
        return .failure(errSecParam)
      }
      add.merge(attributes) { $1 }
      let status = keychain.add(add)
      return status == errSecSuccess ? .success(()) : .failure(status)
    }
    // The same account on the same site: the new passkey replaces it (WebAuthn §6.3.2 step 7).
    for old in existing where old.userHandle == passkey.userHandle && old.credentialID != passkey.credentialID {
      try delete(credentialID: old.credentialID)
    }
  }

  public func delete(credentialID: Data) throws {
    guard let service, let passkey = try passkeys().first(where: { $0.credentialID == credentialID }) else { return }
    try run { dataProtection, group -> Outcome<Void> in
      var query = Self.baseQuery(service: service, dataProtection: dataProtection, accessGroup: group)
      query[kSecAttrAccount as String] = Self.itemAccount(passkey)
      let status = keychain.delete(query)
      return status == errSecSuccess || status == errSecItemNotFound ? .success(()) : .failure(status)
    }
  }

  // MARK: Keychain

  private enum Outcome<T> { case success(T), failure(OSStatus) }

  /// As `KeychainPasswordStore.run`: a build that turns out to lack the data-protection keychain's entitlement uses the
  /// login keychain for the rest of the session, as its logins do.
  private func run<T>(_ body: (_ dataProtection: Bool, _ accessGroup: String?) -> Outcome<T>) throws -> T {
    let dataProtection = lock.withLock { self.dataProtection }
    switch body(dataProtection, configuration.accessGroup) {
    case .success(let value):
      return value
    case .failure(let status) where status == errSecMissingEntitlement && dataProtection:
      lock.withLock { self.dataProtection = false }
      switch body(false, nil) {
      case .success(let value): return value
      case .failure(let status): throw PasswordStoreError.keychain(status)
      }
    case .failure(let status):
      throw PasswordStoreError.keychain(status)
    }
  }
}
