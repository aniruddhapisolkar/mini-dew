import Foundation
import Security

/// A saved website login (a Keychain internet password: server = host, account = username).
public struct SavedCredential: Hashable, Sendable, Identifiable {
  public var host: String
  public var username: String
  /// Optional user label, shown as "host (label)".
  public var label: String

  public init(host: String, username: String, label: String = "") {
    self.host = host
    self.username = username
    self.label = label
  }

  public var id: String { "\(host)\u{1}\(username)" }

  /// Host without "www.".
  public var prettyHost: String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }

  /// "github.com (work)".
  public var prettyHostWithLabel: String { label.isEmpty ? prettyHost : "\(prettyHost) (\(label))" }
}

public enum PasswordStoreError: Error, Equatable, Sendable, CustomStringConvertible {
  /// The Keychain refused (status code) — e.g. the user denied access.
  case keychain(OSStatus)
  case invalidHost
  case missingUsername
  case missingPassword
  /// The open data isn't any account's yet (logins are each account's own).
  case noAccount

  public var description: String {
    switch self {
    case .keychain(let status):
      return (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
    case .invalidHost: return "Invalid website"
    case .missingUsername: return "Username required"
    case .missingPassword: return "Password required"
    case .noAccount: return "Sign in to save passwords"
    }
  }
}

/// Storage of website logins. The app uses `KeychainPasswordStore`; tests and snapshots use `InMemoryPasswordStore`.
public protocol PasswordStore: Sendable {
  /// All saved logins (no secrets).
  func credentials() throws -> [SavedCredential]
  func password(host: String, username: String) throws -> String?
  /// Adds or replaces the login for (host, username).
  func save(host: String, username: String, password: String, label: String) throws
  /// Deletes the login, and its one-time code with it.
  func delete(host: String, username: String) throws
  /// The login's authenticator seed (`OneTimeCodeSeed`), read only when Dew fills or shows a code; nil when it has none.
  func oneTimeCode(host: String, username: String) throws -> OneTimeCodeSeed?
  /// Keeps `seed` beside the login (nil takes it away). Saving or replacing the login's password leaves it as it is.
  func saveOneTimeCode(_ seed: OneTimeCodeSeed?, host: String, username: String) throws
  /// The logins that have a one-time code, by `SavedCredential.id` (no seed is read).
  func loginsWithOneTimeCodes() throws -> Set<String>
  /// Whether a save can land now. False while logins are each account's own and no account owns the open data (signed
  /// out): Dew doesn't ask "Save password?" for a save that would fail.
  var canSave: Bool { get }
}

public extension PasswordStore {
  var canSave: Bool { true }

  /// Stores without one-time codes (the iOS app's own wrappers) keep none.
  func oneTimeCode(host: String, username: String) throws -> OneTimeCodeSeed? { nil }
  func saveOneTimeCode(_ seed: OneTimeCodeSeed?, host: String, username: String) throws {}
  func loginsWithOneTimeCodes() throws -> Set<String> { [] }

  /// Saves a login, with validation: host normalized, username / password required.
  func upsert(host rawHost: String, username: String, password: String, label: String = "") throws {
    guard let host = SiteMatching.normalizedHost(rawHost) else { throw PasswordStoreError.invalidHost }
    guard !username.isEmpty else { throw PasswordStoreError.missingUsername }
    guard !password.isEmpty else { throw PasswordStoreError.missingPassword }
    try save(host: host, username: username, password: password, label: label)
  }

  /// Edits a login, moving it when the host or username changed. The new item
  /// is saved before the old one goes, so a save the Keychain refuses loses nothing. Its one-time code moves with it.
  func replace(_ original: SavedCredential?, host: String, username: String, password: String, label: String) throws {
    guard let normalized = SiteMatching.normalizedHost(host) else { throw PasswordStoreError.invalidHost }
    guard !username.isEmpty else { throw PasswordStoreError.missingUsername }
    guard !password.isEmpty else { throw PasswordStoreError.missingPassword }
    try save(host: normalized, username: username, password: password, label: label)
    if let original, original.host != normalized || original.username != username {
      if let seed = try oneTimeCode(host: original.host, username: original.username) {
        try saveOneTimeCode(seed, host: normalized, username: username)
      }
      try delete(host: original.host, username: original.username)
    }
  }
}

/// Thread-safe in-memory store (tests, snapshots, previews).
public final class InMemoryPasswordStore: PasswordStore, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: (credential: SavedCredential, password: String)] = [:]
  private var codes: [String: OneTimeCodeSeed] = [:]

  public init(_ seed: [(SavedCredential, String)] = []) {
    for (credential, password) in seed { items[credential.id] = (credential, password) }
  }

  public func credentials() throws -> [SavedCredential] {
    lock.withLock { items.values.map(\.credential) }.sorted { ($0.host, $0.username) < ($1.host, $1.username) }
  }

  public func password(host: String, username: String) throws -> String? {
    lock.withLock { items[SavedCredential(host: host, username: username).id]?.password }
  }

  public func save(host: String, username: String, password: String, label: String) throws {
    let credential = SavedCredential(host: host, username: username, label: label)
    lock.withLock { items[credential.id] = (credential, password) }
  }

  public func delete(host: String, username: String) throws {
    let id = SavedCredential(host: host, username: username).id
    lock.withLock {
      items.removeValue(forKey: id)
      codes.removeValue(forKey: id)
    }
  }

  public func oneTimeCode(host: String, username: String) throws -> OneTimeCodeSeed? {
    lock.withLock { codes[SavedCredential(host: host, username: username).id] }
  }

  public func saveOneTimeCode(_ seed: OneTimeCodeSeed?, host: String, username: String) throws {
    let id = SavedCredential(host: host, username: username).id
    lock.withLock { codes[id] = seed }
  }

  public func loginsWithOneTimeCodes() throws -> Set<String> {
    lock.withLock { Set(codes.keys) }
  }
}
