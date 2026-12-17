import Foundation
import Security

/// Website logins in the macOS Keychain as internet passwords: server = host, account = username,
/// protocol https, authentication type HTML form, label "host (label or username)", description "Web form password",
/// the user label in the comment, and a creator code marking Dew's items (`creator`, 'DewB') — queries are always scoped
/// to that marker, so Dew never lists or reads other apps' passwords.
///
/// Items go to the data-protection keychain in the app's own access group (iCloud-synchronizable: Dew passes
/// `synchronizable` true) when the build can use it. Builds without a keychain entitlement
/// (every shipped build so far, and ad-hoc signed development builds) use the login keychain, chosen up front from the
/// app's entitlements (`KeychainItems.hasDataProtectionKeychain`): without one, the data-protection keychain answers a
/// read with `errSecItemNotFound`, not `errSecMissingEntitlement`, so only a write would tell, and going by that would
/// list and fill nothing at each launch until something was saved or deleted. A write that still gets
/// `errSecMissingEntitlement` switches to the login keychain for the session, and the migration runs again there.
/// SigmaOS's items live in SigmaOS's own access group, so Dew's own Keychain queries can't read them; a small
/// helper signed by SigmaOS reads them and hands them over (`SigmaOSPasswordImport`).
///
/// Each Dew account's logins are its own: with an account scope, every item
/// carries the account in its security domain (`dew-account:<id>`, part of an internet password's unique key, so two
/// accounts can each keep a login for the same site and username) and every query asks for it. The domain would sync
/// with a synchronizable item; shipped builds have no keychain entitlement, so they use the login keychain, where items
/// don't sync. Items saved before logins had an account go to the account that takes
/// the Mac's data from before accounts (`migrateItems`).
///
/// While no account owns the open data (signed out on This Mac's own, or a session not placed yet), its logins are that
/// folder's own: the domain `dew-mac:<folder>`, never synchronizable (they're only ever on this Mac). Filling one still
/// asks for Touch ID or the Mac's password, as an account's does. The account that takes the folder takes them too, as
/// it takes the folder's pages; one that opens a folder of its own leaves them with This Mac.
///
/// A login's one-time code (its authenticator seed, `OneTimeCodeSeed`) is a generic password beside it: Dew's creator
/// code and the 'DwOT' type, in the same keychain and access group, synchronizable as its login is, its service the
/// account's security domain (`dew-account:<id>`, This Mac's `dew-mac:<folder>`, or `dew-one-time-codes` when the store
/// isn't divided by account) and
/// its account "host/username" (hosts have no slash). The seed, as an `otpauth://` link, is the item's data; nothing
/// secret is in its attributes. Deleting a login deletes its code.
public final class KeychainPasswordStore: PasswordStore, @unchecked Sendable {
  /// 'DewB': every item Dew writes.
  public static let creator: UInt32 = 0x4465_7742
  public static let itemDescription = "Web form password"
  /// 'DwOT': a login's one-time code (generic password).
  public static let oneTimeCodeType: UInt32 = 0x4477_4F54
  /// The service of one-time codes not divided by account.
  public static let unscopedOneTimeCodeService = "dew-one-time-codes"

  public struct Configuration: Sendable {
    /// The data-protection keychain, when the build can use it (`KeychainItems.hasDataProtectionKeychain`).
    public var useDataProtectionKeychain: Bool
    /// Explicit access group (`$(AppIdentifierPrefix)…`); nil = the app's default group.
    public var accessGroup: String?
    /// Whether new items sync through iCloud Keychain (data-protection keychain only).
    public var synchronizable: @Sendable () -> Bool
    /// Whose logins these are. Nil: not divided by account (every Dew item, as before accounts had their own).
    public var account: PasswordAccountScope?

    public init(useDataProtectionKeychain: Bool = true, accessGroup: String? = nil, synchronizable: @escaping @Sendable () -> Bool = { false },
                account: PasswordAccountScope? = nil) {
      self.useDataProtectionKeychain = useDataProtectionKeychain
      self.accessGroup = accessGroup
      self.synchronizable = synchronizable
      self.account = account
    }
  }

  private let lock = NSLock()
  private var configuration: Configuration
  private var dataProtection: Bool
  private let keychain: any KeychainItems
  /// Whose items were migrated in this process (an account id, or "" when the store isn't divided), and in which
  /// keychain: a switch to the login keychain migrates them again there.
  private var migrated: (account: String, dataProtection: Bool)?

  public init(configuration: Configuration = Configuration(), keychain: any KeychainItems = SystemKeychain()) {
    self.configuration = configuration
    self.dataProtection = configuration.useDataProtectionKeychain && keychain.hasDataProtectionKeychain
    self.keychain = keychain
  }

  /// The security domain an account's items carry.
  public static func securityDomain(account: String) -> String { "dew-account:\(account)" }

  /// The security domain the logins of a folder no account owns carry (This Mac's own).
  public static func thisMacDomain(folder: String) -> String { "dew-mac:\(folder)" }

  // MARK: Queries (pure; unit-tested)

  /// Base query for Dew's internet passwords (`creator`), optionally for one host / account.
  public static func baseQuery(host: String? = nil, username: String? = nil, dataProtection: Bool, accessGroup: String?,
                               securityDomain: String? = nil, creator: UInt32 = creator) -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassInternetPassword,
      kSecAttrProtocol as String: kSecAttrProtocolHTTPS,
      kSecAttrAuthenticationType as String: kSecAttrAuthenticationTypeHTMLForm,
      kSecAttrCreator as String: NSNumber(value: creator),
    ]
    if let host { query[kSecAttrServer as String] = host }
    if let username { query[kSecAttrAccount as String] = username }
    if let securityDomain { query[kSecAttrSecurityDomain as String] = securityDomain }
    if dataProtection {
      query[kSecUseDataProtectionKeychain as String] = true
      if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
    }
    return query
  }

  /// Attributes of a new item (on top of `baseQuery(host:username:)`).
  public static func newItemAttributes(host: String, username: String, password: String, label: String, synchronizable: Bool) -> [String: Any] {
    var attributes: [String: Any] = [
      kSecValueData as String: Data(password.utf8),
      kSecAttrLabel as String: "\(host) (\(label.isEmpty ? username : label))",
      kSecAttrDescription as String: itemDescription,
      kSecAttrComment as String: label,
    ]
    if synchronizable { attributes[kSecAttrSynchronizable as String] = true }
    return attributes
  }

  /// Base query for one-time codes (generic passwords, 'DwOT'), optionally of one service (account) and login.
  public static func oneTimeCodeQuery(service: String?, host: String? = nil, username: String? = nil, dataProtection: Bool,
                                      accessGroup: String?) -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrCreator as String: NSNumber(value: creator),
      kSecAttrType as String: NSNumber(value: oneTimeCodeType),
    ]
    if let service { query[kSecAttrService as String] = service }
    if let host, let username { query[kSecAttrAccount as String] = oneTimeCodeAccount(host: host, username: username) }
    if dataProtection {
      query[kSecUseDataProtectionKeychain as String] = true
      if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
      query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
    }
    return query
  }

  /// A one-time code item's account: "host/username".
  public static func oneTimeCodeAccount(host: String, username: String) -> String { "\(host)/\(username)" }

  /// The login a one-time code item's account names.
  static func login(ofOneTimeCodeAccount account: String) -> SavedCredential? {
    guard let slash = account.firstIndex(of: "/") else { return nil }
    return SavedCredential(host: String(account[..<slash]), username: String(account[account.index(after: slash)...]))
  }

  // MARK: PasswordStore

  /// False while divided by account with neither an account owning the open data nor a folder of its own to keep them
  /// (`save` would throw `noAccount`).
  public var canSave: Bool { configuration.account.map { $0.accountID != nil || $0.folderName != nil } ?? true }

  public func credentials() throws -> [SavedCredential] {
    let scope = try scope()
    if case .nobody = scope { return [] }
    let domain = scope.domain
    return try run { (dataProtection, group) -> Outcome<[SavedCredential]> in
      var found: [SavedCredential] = []
      var seen = Set<String>()
      var query = Self.baseQuery(dataProtection: dataProtection, accessGroup: group, securityDomain: domain)
      query[kSecMatchLimit as String] = kSecMatchLimitAll
      query[kSecReturnAttributes as String] = true
      if dataProtection { query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny }
      let (status, result) = keychain.copyMatching(query)
      if status == errSecItemNotFound { return .success([]) }
      guard status == errSecSuccess else { return .failure(status) }
      for item in (result as? [[String: Any]]) ?? [] {
        guard let host = item[kSecAttrServer as String] as? String, let username = item[kSecAttrAccount as String] as? String else { continue }
        let credential = SavedCredential(host: host, username: username, label: item[kSecAttrComment as String] as? String ?? "")
        if seen.insert(credential.id).inserted { found.append(credential) }
      }
      return .success(found)
    }
  }

  public func password(host: String, username: String) throws -> String? {
    let scope = try scope()
    if case .nobody = scope { return nil }
    let domain = scope.domain
    return try run { (dataProtection, group) -> Outcome<String?> in
      var query = Self.baseQuery(host: host, username: username, dataProtection: dataProtection, accessGroup: group,
                                 securityDomain: domain)
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      query[kSecReturnData as String] = true
      if dataProtection { query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny }
      let (status, result) = keychain.copyMatching(query)
      if status == errSecItemNotFound { return .success(nil) }
      guard status == errSecSuccess else { return .failure(status) }
      return .success((result as? Data).flatMap { String(data: $0, encoding: .utf8) })
    }
  }

  public func save(host: String, username: String, password: String, label: String) throws {
    let scope = try scope()
    if case .nobody = scope { throw PasswordStoreError.noAccount }
    let domain = scope.domain
    let sync = configuration.synchronizable() && scope.syncs
    try run { (dataProtection, group) -> Outcome<Void> in
      // Replace rather than update: the synchronizable flag can't be changed in place.
      var match = Self.baseQuery(host: host, username: username, dataProtection: dataProtection, accessGroup: group, securityDomain: domain)
      if dataProtection { match[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny }
      let deleted = keychain.delete(match)
      guard deleted == errSecSuccess || deleted == errSecItemNotFound else { return .failure(deleted) }
      var add = Self.baseQuery(host: host, username: username, dataProtection: dataProtection, accessGroup: group, securityDomain: domain)
      add.merge(Self.newItemAttributes(host: host, username: username, password: password, label: label, synchronizable: sync && dataProtection)) { _, new in new }
      let status = keychain.add(add)
      return status == errSecSuccess ? .success(()) : .failure(status)
    }
  }

  public func delete(host: String, username: String) throws {
    let scope = try scope()
    if case .nobody = scope { return }
    let domain = scope.domain
    try run { (dataProtection, group) -> Outcome<Void> in
      var query = Self.baseQuery(host: host, username: username, dataProtection: dataProtection, accessGroup: group, securityDomain: domain)
      if dataProtection { query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny }
      let status = keychain.delete(query)
      guard status == errSecSuccess || status == errSecItemNotFound else { return .failure(status) }
      // Its one-time code goes with it.
      let code = keychain.delete(Self.oneTimeCodeQuery(service: Self.oneTimeCodeService(domain), host: host, username: username,
                                                       dataProtection: dataProtection, accessGroup: group))
      guard code == errSecSuccess || code == errSecItemNotFound else { return .failure(code) }
      return .success(())
    }
  }

  // MARK: One-time codes

  static func oneTimeCodeService(_ domain: String?) -> String { domain ?? unscopedOneTimeCodeService }

  public func oneTimeCode(host: String, username: String) throws -> OneTimeCodeSeed? {
    let scope = try scope()
    if case .nobody = scope { return nil }
    let service = Self.oneTimeCodeService(scope.domain)
    return try run { (dataProtection, group) -> Outcome<OneTimeCodeSeed?> in
      var query = Self.oneTimeCodeQuery(service: service, host: host, username: username, dataProtection: dataProtection, accessGroup: group)
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      query[kSecReturnData as String] = true
      let (status, result) = keychain.copyMatching(query)
      if status == errSecItemNotFound { return .success(nil) }
      guard status == errSecSuccess else { return .failure(status) }
      return .success((result as? Data).flatMap { String(data: $0, encoding: .utf8) }.flatMap(OneTimeCodeSeed.parse))
    }
  }

  public func saveOneTimeCode(_ seed: OneTimeCodeSeed?, host: String, username: String) throws {
    let scope = try scope()
    if case .nobody = scope { throw PasswordStoreError.noAccount }
    let service = Self.oneTimeCodeService(scope.domain)
    let sync = configuration.synchronizable() && scope.syncs
    try run { (dataProtection, group) -> Outcome<Void> in
      // Replaced rather than updated, as logins are: the synchronizable flag can't change in place.
      let match = Self.oneTimeCodeQuery(service: service, host: host, username: username, dataProtection: dataProtection, accessGroup: group)
      let deleted = keychain.delete(match)
      guard deleted == errSecSuccess || deleted == errSecItemNotFound else { return .failure(deleted) }
      guard let seed else { return .success(()) }
      var add = match
      add.removeValue(forKey: kSecAttrSynchronizable as String)
      add[kSecValueData as String] = Data(seed.link.utf8)
      add[kSecAttrLabel as String] = "\(host) (\(username)) one-time code"
      add[kSecAttrDescription as String] = "Dew one-time code"
      if sync && dataProtection { add[kSecAttrSynchronizable as String] = true }
      let status = keychain.add(add)
      return status == errSecSuccess ? .success(()) : .failure(status)
    }
  }

  public func loginsWithOneTimeCodes() throws -> Set<String> {
    let scope = try scope()
    if case .nobody = scope { return [] }
    let service = Self.oneTimeCodeService(scope.domain)
    return try run { (dataProtection, group) -> Outcome<Set<String>> in
      var query = Self.oneTimeCodeQuery(service: service, dataProtection: dataProtection, accessGroup: group)
      query[kSecMatchLimit as String] = kSecMatchLimitAll
      query[kSecReturnAttributes as String] = true
      let (status, result) = keychain.copyMatching(query)
      if status == errSecItemNotFound { return .success([]) }
      guard status == errSecSuccess else { return .failure(status) }
      let ids = ((result as? [[String: Any]]) ?? []).compactMap { item in
        (item[kSecAttrAccount as String] as? String).flatMap(Self.login(ofOneTimeCodeAccount:))?.id
      }
      return .success(Set(ids))
    }
  }

  // MARK: Removing an account from this Mac

  /// The account's logins, and their one-time codes, that only this Mac keeps (the sign-in card's Remove from this Mac).
  /// Items that sync through iCloud Keychain stay: they're the account's on its other devices too, and Dew reads them
  /// for no one until it signs in again. This Mac's own (a folder no account owns) never sync: all of them go. Returns
  /// how many logins went. Nothing without an account or a folder.
  @discardableResult
  public func deleteItemsKeptOnlyHere() throws -> Int {
    guard let domain = try scope().domain else { return 0 }
    return try run { (dataProtection, group) -> Outcome<Int> in
      var removed = 0
      var query = Self.baseQuery(dataProtection: dataProtection, accessGroup: group, securityDomain: domain)
      if dataProtection { query[kSecAttrSynchronizable as String] = false }
      query[kSecMatchLimit as String] = kSecMatchLimitAll
      query[kSecReturnAttributes as String] = true
      let (loginsStatus, logins) = keychain.copyMatching(query)
      guard loginsStatus == errSecSuccess || loginsStatus == errSecItemNotFound else { return .failure(loginsStatus) }
      for item in (logins as? [[String: Any]]) ?? [] {
        guard let host = item[kSecAttrServer as String] as? String, let username = item[kSecAttrAccount as String] as? String else { continue }
        var one = Self.baseQuery(host: host, username: username, dataProtection: dataProtection, accessGroup: group, securityDomain: domain)
        if dataProtection { one[kSecAttrSynchronizable as String] = false }
        let deleted = keychain.delete(one)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else { return .failure(deleted) }
        if deleted == errSecSuccess { removed += 1 }
      }
      var codes = Self.oneTimeCodeQuery(service: domain, dataProtection: dataProtection, accessGroup: group)
      if dataProtection { codes[kSecAttrSynchronizable as String] = false }
      var list = codes
      list[kSecMatchLimit as String] = kSecMatchLimitAll
      list[kSecReturnAttributes as String] = true
      let (status, result) = keychain.copyMatching(list)
      guard status == errSecSuccess || status == errSecItemNotFound else { return .failure(status) }
      for item in (result as? [[String: Any]]) ?? [] {
        guard let account = item[kSecAttrAccount as String] as? String else { continue }
        var one = codes
        one[kSecAttrAccount as String] = account
        let deleted = keychain.delete(one)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else { return .failure(deleted) }
      }
      return .success(removed)
    }
  }

  // MARK: Accounts

  /// Whose items this store's queries are for.
  private enum Scope {
    /// Not divided by account: every Dew item.
    case everyone
    /// Divided, but neither an account nor a folder owns the open data: nothing to read, nowhere to save.
    case nobody
    /// The account's items (its security domain).
    case account(domain: String)
    /// The open folder's own while no account owns it (`thisMacDomain`): never synchronizable.
    case thisMac(domain: String)

    var domain: String? {
      switch self {
      case .account(let domain), .thisMac(let domain): return domain
      case .everyone, .nobody: return nil
      }
    }

    /// Whether new items may sync through iCloud Keychain: never This Mac's own.
    var syncs: Bool { if case .thisMac = self { return false } else { return true } }
  }

  /// The scope for this store's queries. Migrates its items first (once per launch: a cheap listing when there's
  /// nothing left to do): the ones from before logins had an account are adopted when this account takes them, and
  /// the open folder's own (This Mac's, saved before an account took it) always are.
  private func scope() throws -> Scope {
    guard let account = configuration.account else {
      try migrateOnce(account: "", into: nil, adoptingUnscoped: false, adoptingFrom: nil)
      return .everyone
    }
    guard let id = account.accountID else {
      return account.folderName.map { .thisMac(domain: Self.thisMacDomain(folder: $0)) } ?? .nobody
    }
    let domain = Self.securityDomain(account: id)
    try migrateOnce(account: id, into: domain, adoptingUnscoped: account.adoptsUnscopedItems,
                    adoptingFrom: account.folderName.map(Self.thisMacDomain(folder:)))
    return .account(domain: domain)
  }

  /// `migrateItems`, unless this account's items were already migrated in the keychain the store uses now. Records the
  /// keychain the pass itself ran over, so a switch during or after it doesn't count as migrated there.
  private func migrateOnce(account: String, into domain: String?, adoptingUnscoped: Bool, adoptingFrom thisMac: String?) throws {
    let done = lock.withLock { migrated.map { $0.account == account && $0.dataProtection == dataProtection } ?? false }
    if done { return }
    let pass = try migrate(into: domain, adoptingUnscoped: adoptingUnscoped, adoptingFrom: thisMac)
    lock.withLock { migrated = (account, pass.dataProtection) }
  }

  /// One pass over Dew's items, each updated in place by its persistent reference (nothing deleted or copied; its
  /// password and synchronizable flag stay as they were): with `adoptingUnscoped`, an item without an account (saved
  /// before logins had one) gets `domain`, and so does one of This Mac's `thisMac` domain (the folder the account took)
  /// with its one-time code. Another account's items, and other apps' (any other creator code, or none),
  /// are never touched. An item that can't be updated is left as it was (an unscoped one whose login the account
  /// already has stays unscoped, and a This Mac one stays in its folder's domain, hidden, until that folder's data is
  /// removed). Returns how many changed.
  @discardableResult
  public func migrateItems(into domain: String?, adoptingUnscoped: Bool, adoptingFrom thisMac: String? = nil) throws -> Int {
    try migrate(into: domain, adoptingUnscoped: adoptingUnscoped, adoptingFrom: thisMac).changed
  }

  /// `migrateItems`, and the keychain it went over.
  private func migrate(into domain: String?, adoptingUnscoped: Bool, adoptingFrom thisMac: String?) throws -> (changed: Int, dataProtection: Bool) {
    try run { (dataProtection, group) -> Outcome<(changed: Int, dataProtection: Bool)> in
      var changed = 0
      guard adoptingUnscoped || thisMac != nil, let domain else { return .success((changed, dataProtection)) }
      // Every item, to find the unscoped ones; else only This Mac's.
      var query = Self.baseQuery(dataProtection: dataProtection, accessGroup: group, securityDomain: adoptingUnscoped ? nil : thisMac)
      query[kSecMatchLimit as String] = kSecMatchLimitAll
      query[kSecReturnAttributes as String] = true
      query[kSecReturnPersistentRef as String] = true
      if dataProtection { query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny }
      let (status, result) = keychain.copyMatching(query)
      if status == errSecItemNotFound { return .success((changed, dataProtection)) }
      guard status == errSecSuccess else { return .failure(status) }
      let items = (result as? [[String: Any]]) ?? []
      let fromThisMac = { (item: [String: Any]) in thisMac != nil && item[kSecAttrSecurityDomain as String] as? String == thisMac }
      let login = { (item: [String: Any]) -> String? in
        guard let host = item[kSecAttrServer as String] as? String, let username = item[kSecAttrAccount as String] as? String else { return nil }
        return "\(host)\u{1}\(username)"
      }
      // This Mac's first: for a login both have, its password is newer than one saved before accounts. An item for a
      // login the account has (or just took from This Mac) stays as it was, even where the two could sit side by side
      // (one synced, one not): the account's copy wins.
      var taken = Set(items.filter { $0[kSecAttrSecurityDomain as String] as? String == domain }.compactMap(login))
      if !adoptingUnscoped {
        // Only This Mac's were listed: the account's own logins besides.
        var own = Self.baseQuery(dataProtection: dataProtection, accessGroup: group, securityDomain: domain)
        own[kSecMatchLimit as String] = kSecMatchLimitAll
        own[kSecReturnAttributes as String] = true
        if dataProtection { own[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny }
        let (ownStatus, owned) = keychain.copyMatching(own)
        guard ownStatus == errSecSuccess || ownStatus == errSecItemNotFound else { return .failure(ownStatus) }
        taken.formUnion(((owned as? [[String: Any]]) ?? []).compactMap(login))
      }
      for item in items.filter(fromThisMac) + items.filter({ !fromThisMac($0) }) {
        let itemDomain = item[kSecAttrSecurityDomain as String] as? String ?? ""
        guard let ref = item[kSecValuePersistentRef as String] as? Data, itemDomain.isEmpty ? adoptingUnscoped : itemDomain == thisMac,
              let host = item[kSecAttrServer as String] as? String, let username = item[kSecAttrAccount as String] as? String,
              !taken.contains("\(host)\u{1}\(username)") else { continue }
        // The item by its reference, narrowed to Dew's creator, its site and username besides.
        var match = Self.baseQuery(host: host, username: username, dataProtection: dataProtection, accessGroup: group)
        match[kSecValuePersistentRef as String] = ref
        if dataProtection { match[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny }
        guard keychain.update(match, [kSecAttrSecurityDomain as String: domain]) == errSecSuccess else { continue }
        changed += 1
        // A This Mac login's one-time code goes with it (its service is the domain).
        if let thisMac, itemDomain == thisMac {
          taken.insert("\(host)\u{1}\(username)")
          let code = Self.oneTimeCodeQuery(service: thisMac, host: host, username: username, dataProtection: dataProtection, accessGroup: group)
          _ = keychain.update(code, [kSecAttrService as String: domain])
        }
      }
      return .success((changed, dataProtection))
    }
  }

  // MARK: Fallback

  private enum Outcome<T> { case success(T), failure(OSStatus) }

  /// Runs against the keychain the store uses, switching from the data-protection keychain to the login keychain once
  /// when a write shows the build lacks the entitlement after all (a read there just finds nothing). The next call
  /// migrates again, over the login keychain (`migrateOnce`).
  private func run<T>(_ body: (_ dataProtection: Bool, _ accessGroup: String?) -> Outcome<T>) throws -> T {
    let (dataProtection, group) = lock.withLock { (self.dataProtection, configuration.accessGroup) }
    switch body(dataProtection, group) {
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

/// Whose logins a `KeychainPasswordStore` keeps: the account that owns the open data (`AccountData`), readable from any
/// thread. Nil while no account owns it (signed out, or a session not yet placed): the logins are then the open folder's
/// own (`folderName`, This Mac's), and the account that takes the folder takes them.
public final class PasswordAccountScope: @unchecked Sendable {
  private let lock = NSLock()
  private var id: String?
  /// The open data is the Mac's from before accounts had their own: its account takes the logins saved before then.
  public let adoptsUnscopedItems: Bool
  /// The open folder (`AccountData.folderName`): whose logins they are while no account owns it. Nil: none (nothing to
  /// read or save then, as for a removed account's cleanup).
  public let folderName: String?

  public init(accountID: String?, adoptsUnscopedItems: Bool, folderName: String? = nil) {
    id = accountID
    self.adoptsUnscopedItems = adoptsUnscopedItems
    self.folderName = folderName
  }

  public var accountID: String? {
    get { lock.withLock { id } }
    set { lock.withLock { id = newValue } }
  }
}

/// The Keychain calls `KeychainPasswordStore` makes (`SystemKeychain`; a fake in tests, which never touch the Keychain).
public protocol KeychainItems: Sendable {
  /// Whether the build can use the data-protection keychain (it has a keychain access group); else the login keychain.
  var hasDataProtectionKeychain: Bool { get }
  func copyMatching(_ query: [String: Any]) -> (OSStatus, CFTypeRef?)
  func add(_ attributes: [String: Any]) -> OSStatus
  func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
  func delete(_ query: [String: Any]) -> OSStatus
  /// A keychain access group of this app's team by its name (`<team>.<name>`), when the build has one (its provisioning
  /// profile's); nil otherwise (the default group, or the login keychain).
  func accessGroup(_ name: String) -> String?
}

extension KeychainItems {
  public func accessGroup(_ name: String) -> String? { nil }
}

/// Dew's keychain access groups on the Mac (`Config/Dew-Distribution.entitlements`): its sessions, auto mode's seal and
/// Hindsight's keys stay the Mac's own; saved passwords, cards and addresses are shared with the iOS app (and iCloud
/// Keychain).
public enum DewKeychainGroup {
  public static let mac = "com.dewbrowser.macos"
  public static let shared = "com.dewbrowser.shared"
  /// iCloud Keychain's copy of encrypted sync's key:
  /// listed by Dew's Mac app and read by the iOS app, never by the AutoFill extension.
  public static let sync = "com.dewbrowser.sync"
}

public struct SystemKeychain: KeychainItems {
  public init() {}

  /// A Mac app reaches the data-protection keychain only through an access group. These entitlements give one, and
  /// each needs a provisioning profile, so a build that claims one has it. Shipped Dew has none
  /// (`Config/Dew.entitlements`). App groups are left out on purpose: a Mac app can claim one without a profile, and
  /// then it may not count as an access group, which would send every read to a keychain that finds nothing.
  static let accessGroupEntitlements = ["keychain-access-groups", "com.apple.application-identifier"]

  /// Every iOS app has an access group (the iOS app builds this file too).
  public var hasDataProtectionKeychain: Bool {
    #if os(macOS)
    Self.entitled
    #else
    true
    #endif
  }

  public func accessGroup(_ name: String) -> String? {
    #if os(macOS)
    Self.teamPrefix.map { $0 + name }
    #else
    nil
    #endif
  }

  #if os(macOS)
  /// "<team>." from the app identifier its provisioning profile gives it.
  private static let teamPrefix: String? = {
    guard let task = SecTaskCreateFromSelf(nil),
          let id = SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) as? String,
          let dot = id.firstIndex(of: ".") else { return nil }
    return String(id[...dot])
  }()

  private static let entitled: Bool = {
    guard let task = SecTaskCreateFromSelf(nil) else { return false }
    return accessGroupEntitlements.contains { SecTaskCopyValueForEntitlement(task, $0 as CFString, nil) != nil }
  }()
  #endif

  public func copyMatching(_ query: [String: Any]) -> (OSStatus, CFTypeRef?) {
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    return (status, result)
  }

  public func add(_ attributes: [String: Any]) -> OSStatus { SecItemAdd(attributes as CFDictionary, nil) }
  public func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
    SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
  }
  public func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}
