import CryptoKit
import Foundation

/// Dew's passkey authenticator: the authenticator side of WebAuthn (Level 3 §6, "WebAuthn Authenticator Model") over a
/// `PasskeyStore`. Chromium is the client (patch 0067): it checks the origin and rpId, builds clientDataJSON and hands
/// this its hash, and turns what this returns into the page's `PublicKeyCredential`. The person's Touch ID happens
/// before (`PasskeyService`); `userVerified` says whether it did.
///
/// - Keys: ES256 only (COSE −7, P-256). New passkeys are always discoverable (§6.2.2), with a 16-byte random id.
/// - authenticatorData (§6.1): rpIdHash, flags, signCount 0 (§6.1.1: a synced key can't keep a counter), and on create
///   the attested credential data (§6.5.1: Dew's AAGUID, the id, the COSE key).
/// - Flags: UP always; UV after Touch ID; BE always (a passkey here can sync, and BE never changes, §6.1.3); BS while the
///   item syncs.
/// - Attestation "none" (§8.7), whatever the site asked for.
public final class PasskeyAuthenticator: @unchecked Sendable {
  /// Dew's AAGUID: one for every Dew passkey (sites can show which provider holds it).
  public static let aaguid = UUID(uuidString: "8acc0de4-1c3a-4248-80e4-fe003e99cffc")!
  public static let es256 = -7

  public enum Failure: Error, Equatable {
    /// The site takes no ES256 key (`pubKeyCredParams` without −7): Dew isn't offered.
    case noCommonAlgorithm
    /// `excludeCredentials` names one of Dew's passkeys for the site (after the person's consent: InvalidStateError).
    case excluded
    /// None of the passkeys asked for is here (any more).
    case notRecognized
    /// No account owns the open data.
    case noAccount
    case keychain
  }

  public struct MakeRequest: Equatable, Sendable {
    public var rpID: String
    public var clientDataHash: Data
    public var userHandle: Data
    public var userName: String
    public var displayName: String
    /// COSE algorithm ids the site takes, in its order.
    public var algorithms: [Int]
    public var excludeList: [Data]
    public init(rpID: String, clientDataHash: Data, userHandle: Data, userName: String, displayName: String,
                algorithms: [Int], excludeList: [Data] = []) {
      self.rpID = rpID; self.clientDataHash = clientDataHash; self.userHandle = userHandle; self.userName = userName
      self.displayName = displayName; self.algorithms = algorithms; self.excludeList = excludeList
    }
  }

  public struct GetRequest: Equatable, Sendable {
    public var rpID: String
    public var clientDataHash: Data
    /// Empty: any of the site's passkeys (a discoverable sign-in).
    public var allowList: [Data]
    public init(rpID: String, clientDataHash: Data, allowList: [Data] = []) {
      self.rpID = rpID; self.clientDataHash = clientDataHash; self.allowList = allowList
    }
  }

  public struct Created: Equatable, Sendable {
    public var passkey: Passkey
    public var authenticatorData: Data
    /// `{fmt: "none", attStmt: {}, authData}`.
    public var attestationObject: Data
  }

  public struct Assertion: Equatable, Sendable {
    public var passkey: Passkey
    public var authenticatorData: Data
    /// ECDSA over authenticatorData ‖ clientDataHash, DER (§6.5.5).
    public var signature: Data
  }

  let store: any PasskeyStore
  private let now: @Sendable () -> Date
  private let newKey: @Sendable () -> P256.Signing.PrivateKey
  private let newCredentialID: @Sendable () -> Data

  public init(store: any PasskeyStore, now: @escaping @Sendable () -> Date = { Date() },
              newKey: @escaping @Sendable () -> P256.Signing.PrivateKey = { P256.Signing.PrivateKey() },
              newCredentialID: @escaping @Sendable () -> Data = { PasskeyAuthenticator.randomCredentialID() }) {
    self.store = store; self.now = now; self.newKey = newKey; self.newCredentialID = newCredentialID
  }

  public static func randomCredentialID() -> Data {
    var bytes = [UInt8](repeating: 0, count: 16)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    return Data(bytes)
  }

  // MARK: Lists

  /// The site's passkeys a request can use: all of them for an empty allow list, else those it names.
  public func passkeys(rpID: String, allowList: [Data] = []) throws -> [Passkey] {
    let all: [Passkey]
    do { all = try store.passkeys(rpID: rpID) } catch { throw Failure.keychain }
    return allowList.isEmpty ? all : all.filter { allowList.contains($0.credentialID) }
  }

  /// Whether Dew can make a passkey for this request at all (checked before asking the person).
  public func supports(_ request: MakeRequest) -> Bool { request.algorithms.contains(Self.es256) }

  // MARK: authenticatorMakeCredential (§6.3.2)

  public func makeCredential(_ request: MakeRequest, userVerified: Bool) throws -> Created {
    guard supports(request) else { throw Failure.noCommonAlgorithm }
    guard store.canSave else { throw Failure.noAccount }
    if !request.excludeList.isEmpty, try !passkeys(rpID: request.rpID, allowList: request.excludeList).isEmpty {
      throw Failure.excluded
    }
    let key = newKey()
    var passkey = Passkey(credentialID: newCredentialID(), rpID: request.rpID, userHandle: request.userHandle,
                          userName: request.userName, displayName: request.displayName, created: now())
    passkey.synced = store.syncsNewItems
    let authData = Self.authenticatorData(
      rpID: request.rpID, userPresent: true, userVerified: userVerified, backedUp: passkey.synced,
      attested: Self.attestedCredentialData(credentialID: passkey.credentialID, publicKey: key.publicKey))
    do { try store.save(passkey, privateKey: key.rawRepresentation) } catch { throw Failure.keychain }
    return Created(passkey: passkey, authenticatorData: authData, attestationObject: Self.attestationObject(authData))
  }

  // MARK: authenticatorGetAssertion (§6.3.3)

  /// One assertion per usable passkey (Chromium asks the person which, when there are several).
  public func getAssertion(_ request: GetRequest, userVerified: Bool) throws -> [Assertion] {
    let candidates = try passkeys(rpID: request.rpID, allowList: request.allowList)
    var assertions: [Assertion] = []
    for passkey in candidates {
      let raw: Data?
      do { raw = try store.privateKey(credentialID: passkey.credentialID) } catch { throw Failure.keychain }
      guard let raw, let key = try? P256.Signing.PrivateKey(rawRepresentation: raw) else { continue }
      let authData = Self.authenticatorData(rpID: request.rpID, userPresent: true, userVerified: userVerified,
                                            backedUp: passkey.synced, attested: nil)
      guard let signature = try? key.signature(for: authData + request.clientDataHash) else { continue }
      assertions.append(Assertion(passkey: passkey, authenticatorData: authData, signature: signature.derRepresentation))
    }
    if assertions.isEmpty { throw Failure.notRecognized }
    return assertions
  }

  // MARK: Encoding (pure)

  public struct Flags: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let userPresent = Flags(rawValue: 0x01)
    public static let userVerified = Flags(rawValue: 0x04)
    public static let backupEligible = Flags(rawValue: 0x08)
    public static let backedUp = Flags(rawValue: 0x10)
    public static let attestedCredentialData = Flags(rawValue: 0x40)
    public static let extensionData = Flags(rawValue: 0x80)
  }

  /// §6.1: rpIdHash (32) ‖ flags (1) ‖ signCount (4, big-endian; always 0) ‖ attested credential data.
  public static func authenticatorData(rpID: String, userPresent: Bool, userVerified: Bool, backedUp: Bool,
                                       attested: Data?) -> Data {
    var flags: Flags = [.backupEligible]
    if userPresent { flags.insert(.userPresent) }
    if userVerified { flags.insert(.userVerified) }
    if backedUp { flags.insert(.backedUp) }
    if attested != nil { flags.insert(.attestedCredentialData) }
    var data = Data(SHA256.hash(data: Data(rpID.utf8)))
    data.append(flags.rawValue)
    data.append(contentsOf: [0, 0, 0, 0])
    if let attested { data.append(attested) }
    return data
  }

  /// §6.5.1: AAGUID (16) ‖ credentialIdLength (2, big-endian) ‖ credentialId ‖ the COSE key.
  public static func attestedCredentialData(credentialID: Data, publicKey: P256.Signing.PublicKey) -> Data {
    var data = withUnsafeBytes(of: aaguid.uuid) { Data($0) }
    data.append(UInt8(credentialID.count >> 8))
    data.append(UInt8(credentialID.count & 0xFF))
    data.append(credentialID)
    data.append(coseKey(publicKey).encoded)
    return data
  }

  /// The COSE_Key of an ES256 key (RFC 9053 §7.1.1): {1 (kty): 2 (EC2), 3 (alg): −7, −1 (crv): 1 (P-256), −2: x, −3: y}.
  public static func coseKey(_ publicKey: P256.Signing.PublicKey) -> CBOR {
    let point = publicKey.x963Representation // 0x04 ‖ x ‖ y
    return .map([(.int(1), .int(2)), (.int(3), .int(es256)), (.int(-1), .int(1)),
                 (.int(-2), .bytes(point[1..<33])), (.int(-3), .bytes(point[33..<65]))])
  }

  /// §6.5.4 with the "none" format (§8.7).
  public static func attestationObject(_ authenticatorData: Data) -> Data {
    CBOR.map([(.text("fmt"), .text("none")), (.text("attStmt"), .map([])), (.text("authData"), .bytes(authenticatorData))]).encoded
  }
}
