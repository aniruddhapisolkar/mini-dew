import CryptoKit
import Foundation
#if os(macOS)
import IOKit
#endif

/// Approving another device: a device without the
/// account's key (`SyncKey`) asks for it with a join request (`keyjoin/<its device id>`), a Mac that has it answers, both
/// show six digits worked out from both devices' one-off keys, and Allow sends the key sealed to the asker. The server
/// only relays: a key it swapped in changes the digits.
///
/// The asker commits to its key (`commit`) before it sees the answer, and the answering Mac posts its key before the
/// asker's is revealed, so a server in the middle fixes both of its keys before it knows either digit string: one guess
/// in a million per request (Bluetooth's numeric comparison).
///
/// Compiled into the iOS app by path, as `SyncKey` is: no other DewCore types.
public enum SyncJoin {
  /// The live-sync collection.
  public static let collection = "keyjoin"
  /// How long a request lasts (the server's `JOIN_TTL`).
  public static let lifetime: TimeInterval = 15 * 60
  static let label = Data("dew.join.v1".utf8)

  /// The asking device's side: a one-off key pair and nonce, made for one request and never kept.
  public struct Asker: Sendable {
    let privateKey: Curve25519.KeyAgreement.PrivateKey
    let nonceData: Data

    public init() {
      self.init(privateKey: Curve25519.KeyAgreement.PrivateKey(), nonce: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    init(privateKey: Curve25519.KeyAgreement.PrivateKey, nonce: Data) {
      self.privateKey = privateKey
      nonceData = nonce
    }

    /// Its public key and nonce, revealed once a Mac has answered (base64).
    public var pub: String { privateKey.publicKey.rawRepresentation.base64EncodedString() }
    public var nonce: String { nonceData.base64EncodedString() }
    /// What the request carries before the reveal: `SHA-256(pub ‖ nonce)`, base64.
    public var commit: String { SyncJoin.commitment(pub: privateKey.publicKey.rawRepresentation, nonce: nonceData).base64EncodedString() }

    /// The six digits for `answer` (the answering Mac's public key, base64); nil when it isn't a key.
    public func digits(answer: String, account: String) -> String? {
      guard let answerKey = SyncJoin.publicKey(answer) else { return nil }
      return SyncJoin.digits(nonce: nonceData, pubNew: privateKey.publicKey.rawRepresentation, answer: answerKey.rawRepresentation, account: account)
    }

    /// The account's key from the answering Mac's `sealed`: nil unless it opens with this request's keys, for this
    /// account and device, and is the key the account names (`keyID`).
    public func open(_ sealed: String, answer: String, account: String, device: String, keyID: String) -> SyncKey? {
      guard let answerKey = SyncJoin.publicKey(answer), let data = Data(base64Encoded: sealed),
            let box = try? AES.GCM.SealedBox(combined: data),
            let shared = try? privateKey.sharedSecretFromKeyAgreement(with: answerKey) else { return nil }
      let wrapping = SyncJoin.wrapping(shared, account: account, commit: Data(base64Encoded: commit)!, answer: answerKey.rawRepresentation)
      guard let raw = try? AES.GCM.open(box, using: wrapping, authenticating: SyncJoin.aad(keyID: keyID, account: account, device: device)),
            raw.count == 32 else { return nil }
      let key = SyncKey(key: SymmetricKey(data: raw), account: account)
      return key.id == keyID ? key : nil
    }
  }

  /// The answering Mac's side: its own one-off key pair, made when it answers a request and kept in memory until Allow.
  public struct Answerer: Sendable {
    let privateKey: Curve25519.KeyAgreement.PrivateKey

    public init() { privateKey = Curve25519.KeyAgreement.PrivateKey() }

    init(privateKey: Curve25519.KeyAgreement.PrivateKey) { self.privateKey = privateKey }

    /// Its public key, the request's `answer` (base64).
    public var answer: String { privateKey.publicKey.rawRepresentation.base64EncodedString() }

    /// The asker's revealed key checked against its commitment: the six digits, or nil when they don't match (or
    /// aren't keys).
    public func digits(commit: String, pub: String, nonce: String, account: String) -> String? {
      guard let pubData = Data(base64Encoded: pub), let nonceData = Data(base64Encoded: nonce), nonceData.count == 32,
            SyncJoin.publicKey(pub) != nil, SyncJoin.commitment(pub: pubData, nonce: nonceData).base64EncodedString() == commit else { return nil }
      return SyncJoin.digits(nonce: nonceData, pubNew: pubData, answer: privateKey.publicKey.rawRepresentation, account: account)
    }

    /// `key` sealed to the asker (the request's `sealed`), once its reveal matched its commitment. Base64.
    public func seal(_ key: SyncKey, commit: String, pub: String, nonce: String, account: String, device: String) -> String? {
      guard digits(commit: commit, pub: pub, nonce: nonce, account: account) != nil, let pubKey = SyncJoin.publicKey(pub),
            let commitData = Data(base64Encoded: commit), let shared = try? privateKey.sharedSecretFromKeyAgreement(with: pubKey) else { return nil }
      let wrapping = SyncJoin.wrapping(shared, account: account, commit: commitData, answer: privateKey.publicKey.rawRepresentation)
      let box = try? AES.GCM.seal(key.data, using: wrapping, authenticating: SyncJoin.aad(keyID: key.id, account: account, device: device))
      return box?.combined?.base64EncodedString()
    }
  }

  static func publicKey(_ base64: String) -> Curve25519.KeyAgreement.PublicKey? {
    Data(base64Encoded: base64).flatMap { try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: $0) }
  }

  static func commitment(pub: Data, nonce: Data) -> Data { Data(SHA256.hash(data: label + pub + nonce)) }

  /// `HMAC-SHA256(key: nonce, label ‖ pubNew ‖ answer ‖ account)`, as a number mod 10⁶: six digits, zeros kept.
  static func digits(nonce: Data, pubNew: Data, answer: Data, account: String) -> String {
    let mac = Data(HMAC<SHA256>.authenticationCode(for: label + pubNew + answer + Data(account.utf8), using: SymmetricKey(data: nonce)))
    let number = mac.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
    let text = String(number)
    return String(repeating: "0", count: 6 - text.count) + text
  }

  /// The key `sealed` is sealed under: HKDF of the two one-off keys' shared secret, bound to this account, request and
  /// answer.
  static func wrapping(_ shared: SharedSecret, account: String, commit: Data, answer: Data) -> SymmetricKey {
    shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(account.utf8), sharedInfo: label + commit + answer, outputByteCount: 32)
  }

  /// `sealed`'s associated data: which key, whose account, which device it's for.
  static func aad(keyID: String, account: String, device: String) -> Data { Data("dew.join|\(keyID)|\(account)|\(device)|1".utf8) }

  /// The digits as the screens show them: two groups of three ("482 913").
  public static func display(_ digits: String) -> String {
    guard digits.count == 6 else { return digits }
    return "\(digits.prefix(3)) \(digits.suffix(3))"
  }

  /// This device's model, as a request names it ("MacBook Air", "Mac mini", "iPhone"): never the computer's name, which
  /// often carries the person's (the model, so the card can say which Mac asks).
  public static let modelName: String = {
    #if os(macOS)
    // Apple silicon: the device tree's product name ("MacBook Air (M2, 2022)").
    let product = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
    defer { if product != 0 { IOObjectRelease(product) } }
    if product != 0, let data = IORegistryEntryCreateCFProperty(product, "product-name" as CFString, kCFAllocatorDefault, 0)?
      .takeRetainedValue() as? Data, let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters) {
      let name = text.components(separatedBy: " (").first?.trimmingCharacters(in: .whitespaces) ?? ""
      if !name.isEmpty { return String(name.prefix(40)) }
    }
    // Intel: the model identifier's family ("MacBookPro16,1").
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var model = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("hw.model", &model, &size, nil, 0)
    let identifier = String(cString: model)
    for (prefix, name) in [("MacBookAir", "MacBook Air"), ("MacBookPro", "MacBook Pro"), ("MacBook", "MacBook"), ("Macmini", "Mac mini"),
                           ("iMacPro", "iMac Pro"), ("iMac", "iMac"), ("MacPro", "Mac Pro")] where identifier.hasPrefix(prefix) {
      return name
    }
    return "Mac"
    #else
    // The iOS app runs on the iPhone only.
    return "iPhone"
    #endif
  }()
}
