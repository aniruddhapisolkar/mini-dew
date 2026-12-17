import Foundation

/// A passkey Dew keeps (docs/passkeys-dew-store.md): a WebAuthn discoverable credential for one relying party, its
/// private key in the Keychain beside the logins. This is what lists and screens see: never the key.
public struct Passkey: Equatable, Sendable, Identifiable, Codable {
  /// The credential id (16 random bytes), the passkey's identity everywhere.
  public var credentialID: Data
  /// The relying party id (the site, `github.com`), as the site gave it at create.
  public var rpID: String
  /// The site's id for the account (`user.id`, up to 64 bytes): sent back with every sign-in.
  public var userHandle: Data
  /// `user.name`: what the account is called on the site (an email, a handle).
  public var userName: String
  /// `user.displayName`.
  public var displayName: String
  public var created: Date
  /// The item syncs (iCloud Keychain): authenticatorData's BS flag. Read from the item, never stored in it.
  public var synced: Bool

  public var id: Data { credentialID }

  public init(credentialID: Data, rpID: String, userHandle: Data, userName: String, displayName: String = "",
              created: Date = Date(), synced: Bool = false) {
    self.credentialID = credentialID; self.rpID = rpID; self.userHandle = userHandle; self.userName = userName
    self.displayName = displayName; self.created = created; self.synced = synced
  }

  enum CodingKeys: String, CodingKey { case credentialID = "id", rpID = "rp", userHandle = "user", userName = "name", displayName, created }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    credentialID = try c.decode(Data.self, forKey: .credentialID)
    rpID = try c.decode(String.self, forKey: .rpID)
    userHandle = try c.decode(Data.self, forKey: .userHandle)
    userName = try c.decode(String.self, forKey: .userName)
    displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
    created = try c.decode(Date.self, forKey: .created)
    synced = false
  }

  /// What the person sees for the account: the user name, else the display name.
  public var accountName: String { userName.isEmpty ? displayName : userName }
  /// Where it's kept, as Settings says it.
  public var keptText: String { synced ? "Synced with iCloud Keychain" : "On this Mac" }
}

/// Dew's passkeys (`KeychainPasskeyStore`; `InMemoryPasskeyStore` in tests and E2E runs). Calls may block on the
/// Keychain: off the main thread where they can be.
public protocol PasskeyStore: AnyObject, Sendable {
  /// Every passkey of the open data's account (no keys).
  func passkeys() throws -> [Passkey]
  /// The P-256 private key (its raw 32 bytes) of a saved passkey; nil if it's gone. Only the authenticator reads it,
  /// after the person's Touch ID.
  func privateKey(credentialID: Data) throws -> Data?
  /// Adds a passkey. A passkey for the same relying party and user handle is replaced (WebAuthn §6.3.2 step 7).
  func save(_ passkey: Passkey, privateKey: Data) throws
  func delete(credentialID: Data) throws
  /// New passkeys sync now (the data-protection keychain, with `synchronizable` on): the BS flag of a new one.
  var syncsNewItems: Bool { get }
  /// False while each account keeps its own and none owns the open data (signed out): nothing is offered or saved.
  var canSave: Bool { get }
}

public extension PasskeyStore {
  /// The relying party's passkeys (exact rpId: WebAuthn scopes a credential to the rpId it was made for).
  func passkeys(rpID: String) throws -> [Passkey] {
    let rp = rpID.lowercased()
    return try passkeys().filter { $0.rpID.lowercased() == rp }
  }
}

/// E2E runs and tests (`PasswordsSystem.usesTestStore`): this Mac's Keychain is never touched.
public final class InMemoryPasskeyStore: PasskeyStore, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [(passkey: Passkey, key: Data)] = []
  public var syncsNewItems: Bool
  public var canSave: Bool

  public init(_ seeded: [(Passkey, Data)] = [], syncsNewItems: Bool = false, canSave: Bool = true) {
    items = seeded.map { ($0.0, $0.1) }
    self.syncsNewItems = syncsNewItems
    self.canSave = canSave
  }

  public func passkeys() throws -> [Passkey] { lock.withLock { items.map(\.passkey) } }

  public func privateKey(credentialID: Data) throws -> Data? {
    lock.withLock { items.first { $0.passkey.credentialID == credentialID }?.key }
  }

  public func save(_ passkey: Passkey, privateKey: Data) throws {
    guard canSave else { throw PasswordStoreError.noAccount }
    var passkey = passkey
    passkey.synced = syncsNewItems
    lock.withLock {
      items.removeAll {
        $0.passkey.credentialID == passkey.credentialID
          || ($0.passkey.rpID.lowercased() == passkey.rpID.lowercased() && $0.passkey.userHandle == passkey.userHandle)
      }
      items.append((passkey, privateKey))
    }
  }

  public func delete(credentialID: Data) throws {
    lock.withLock { items.removeAll { $0.passkey.credentialID == credentialID } }
  }
}
