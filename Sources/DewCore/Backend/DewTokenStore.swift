import Foundation
import Security

/// Where the Dew session token lives: in the Keychain, one item per profile, never logged.
public protocol DewTokenStore: Sendable {
  func load() -> String?
  func save(_ token: String) throws
  func delete()
}

/// Generic-password item, service `com.dewbrowser.macos.account`, account = the profile's key (so profiles, and
/// private test clones of a profile, never share a session). The data-protection keychain when the build can use it,
/// else the login keychain, chosen up front from the app's entitlements (`KeychainItems.hasDataProtectionKeychain`, as
/// `KeychainPasswordStore` does): without one, a data-protection read answers "not found", not "missing entitlement".
/// An entitled build still reads the login keychain after its own, where unentitled builds kept it.
///
/// A login-keychain item belongs to the app that made it, at its path: Dew at another path (its bundle renamed,
/// moved, or another build with the same team) can read it without a prompt but not delete it (-25244),
/// and its add then finds the item there (-25299). 0.0.42 signed out two testers that way, and every sign-in
/// after it failed.
/// So when the item at the profile's key is another app's, Dew keeps its own next to it (`ownAccount`), which reads
/// first, and a Log out marks that one signed out. Dew updates an item in place only when it can remove neither (say Dew
/// moved since it wrote its own): reading one Dew updated can ask for the Keychain password.
public final class KeychainDewTokenStore: DewTokenStore, @unchecked Sendable {
  public static let service = "com.dewbrowser.macos.account"
  /// What Dew's own item holds after a Log out that couldn't remove another app's item: signed out, whatever that one holds.
  static let signedOut = "signed-out"
  let account: String
  private let keychain: any KeychainItems
  private let lock = NSLock()
  private var dataProtection: Bool
  /// Only Dew's own (data-protection) keychain in a build that has one, never the login keychain after it: for a seal's
  /// token (`DewAgentAutoModeSeal`), which any program running as the person could otherwise add to the login keychain,
  /// readable by every app, without a prompt. A build without the entitlement has only the login keychain.
  private let ownKeychainOnly: Bool

  public init(profileKey: String, keychain: any KeychainItems = SystemKeychain(), ownKeychainOnly: Bool = false) {
    self.account = profileKey
    self.keychain = keychain
    self.dataProtection = keychain.hasDataProtectionKeychain
    self.ownKeychainOnly = ownKeychainOnly && keychain.hasDataProtectionKeychain
  }

  /// Dew's own item when the one at `account` is another app's.
  var ownAccount: String { account + ".dew" }

  /// The names of this service's items whose account starts with `prefix`, after it (an own item's `.dew` left off):
  /// attributes only, never a token. Dew's own (data-protection) keychain in a build that has one, else the login
  /// keychain, as a seal's store reads (`ownKeychainOnly`).
  public static func names(after prefix: String, keychain: any KeychainItems = SystemKeychain()) -> [String] {
    var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnAttributes as String: true]
    if keychain.hasDataProtectionKeychain {
      query[kSecUseDataProtectionKeychain as String] = true
      if let group = keychain.accessGroup(DewKeychainGroup.mac) { query[kSecAttrAccessGroup as String] = group }
    }
    let (status, result) = keychain.copyMatching(query)
    guard status == errSecSuccess, let items = result as? [[String: Any]] else { return [] }
    let names = items.compactMap { item -> String? in
      guard let account = item[kSecAttrAccount as String] as? String, account.hasPrefix(prefix) else { return nil }
      let name = String(account.dropFirst(prefix.count))
      return name.hasSuffix(".dew") ? String(name.dropLast(".dew".count)) : name
    }
    return Array(Set(names)).sorted()
  }

  func query(account: String, dataProtection: Bool) -> [String: Any] {
    var q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.service,
      kSecAttrAccount as String: account,
    ]
    if dataProtection {
      q[kSecUseDataProtectionKeychain as String] = true
      if let group = keychain.accessGroup(DewKeychainGroup.mac) { q[kSecAttrAccessGroup as String] = group }
    }
    return q
  }

  public func load() -> String? {
    if case .stored(let token) = read() { return token }
    return nil
  }

  private enum Stored { case none, stored(String?) }

  /// What Dew's own items hold: a token, nil (signed out, or unreadable), or `.none` when there are none.
  private func read() -> Stored {
    for dp in order() {
      for key in [ownAccount, account] {
        var q = query(account: key, dataProtection: dp)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = keychain.copyMatching(q)
        if status == errSecSuccess, let data = result as? Data {
          let token = String(data: data, encoding: .utf8)
          return .stored(token == Self.signedOut || token?.isEmpty == true ? nil : token)
        }
        if status == errSecMissingEntitlement { useLoginKeychain(); break }
        if status != errSecItemNotFound { return .stored(nil) }
      }
    }
    return .none
  }

  public func save(_ token: String) throws {
    var lastStatus: OSStatus = errSecSuccess
    for dp in order() {
      lastStatus = write(token, dataProtection: dp)
      if lastStatus == errSecSuccess { return }
      if lastStatus == errSecMissingEntitlement { useLoginKeychain(); continue }
      break
    }
    throw DewTokenStoreError(status: lastStatus)
  }

  public func delete() {
    for dp in order() {
      let status = remove(account, dataProtection: dp)
      if status == errSecMissingEntitlement { useLoginKeychain(); continue }
      if status == errSecSuccess, remove(ownAccount, dataProtection: dp) == errSecSuccess { continue }
      // A session Dew can't remove is still stored: Dew's own item, read first, says signed out.
      _ = replace(ownAccount, with: Self.signedOut, dataProtection: dp)
    }
  }

  /// The item at `account` when Dew can replace it (its own, or none), else Dew's own one next to it.
  private func write(_ value: String, dataProtection dp: Bool) -> OSStatus {
    let status = remove(account, dataProtection: dp)
    if status == errSecMissingEntitlement { return status }
    if status == errSecSuccess, remove(ownAccount, dataProtection: dp) == errSecSuccess {
      return replace(account, with: value, dataProtection: dp)
    }
    return replace(ownAccount, with: value, dataProtection: dp)
  }

  /// Adds the item, after removing the one there. Only when that one can't be removed either (another app's at both
  /// keys, say Dew moved since it wrote its own) is it updated in place.
  private func replace(_ key: String, with value: String, dataProtection dp: Bool) -> OSStatus {
    let data = Data(value.utf8)
    let removed = remove(key, dataProtection: dp)
    if removed == errSecMissingEntitlement { return removed }
    if removed == errSecSuccess {
      var q = query(account: key, dataProtection: dp)
      q[kSecValueData as String] = data
      q[kSecAttrLabel as String] = "Dew account"
      q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
      let added = keychain.add(q)
      if added != errSecDuplicateItem { return added }
    }
    return keychain.update(query(account: key, dataProtection: dp), [kSecValueData as String: data])
  }

  /// Success when the item is gone (or wasn't there); else why it's still there.
  private func remove(_ key: String, dataProtection dp: Bool) -> OSStatus {
    let status = keychain.delete(query(account: key, dataProtection: dp))
    return status == errSecItemNotFound ? errSecSuccess : status
  }

  private func useLoginKeychain() {
    guard !ownKeychainOnly else { return }
    lock.withLock { dataProtection = false }
  }
  private func order() -> [Bool] {
    if ownKeychainOnly { return [true] }
    return lock.withLock { dataProtection } ? [true, false] : [false]
  }
}

/// The Keychain wouldn't keep the session (`status`): Dew's side, not the server's.
public struct DewTokenStoreError: Error, Equatable, LocalizedError {
  public let status: OSStatus
  public var errorDescription: String? { "Couldn't save the Dew sign-in to the Keychain (\(status))." }
}

/// A file in the profile directory (mode 0600): automated runs (E2E, UI scenarios) never touch the real Keychain, and a
/// relaunch test still finds its session.
public final class FileDewTokenStore: DewTokenStore, @unchecked Sendable {
  let url: URL
  public init(url: URL) { self.url = url }

  public func load() -> String? {
    guard let data = try? Data(contentsOf: url), let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
    return s
  }

  public func save(_ token: String) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(token.utf8).write(to: url, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  public func delete() { try? FileManager.default.removeItem(at: url) }

  /// The names of the key files in `directory` (`<name>.key`, a seal's token for automated and dev runs), without `.key`.
  public static func keyNames(in directory: URL) -> [String] {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return files.filter { $0.hasSuffix(".key") }.map { String($0.dropLast(".key".count)) }.sorted()
  }
}

/// In memory (unit tests).
public final class MemoryDewTokenStore: DewTokenStore, @unchecked Sendable {
  private let lock = NSLock()
  private var token: String?
  public init(token: String? = nil) { self.token = token }
  public func load() -> String? { lock.withLock { token } }
  public func save(_ token: String) throws { lock.withLock { self.token = token } }
  public func delete() { lock.withLock { token = nil } }
}
