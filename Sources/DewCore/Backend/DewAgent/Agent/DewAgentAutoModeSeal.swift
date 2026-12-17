import CryptoKit
import Foundation

/// The seal on auto mode's "on" (`DewAgentSettings.autoMode`): a random token kept in the Keychain (or, for automated runs,
/// a file in the data root, as the session token is) while auto mode is on, and gone once it's off. Defaults keep a
/// digest of it beside "on". Another program can write the setting with `defaults write`, not the token, so an "on" it
/// writes reads as off until the person confirms it; and a digest it copied while auto mode was on is worthless once
/// the person turns it off (the token is deleted) or on again (a new token): it can't be replayed.
///
/// It seals a file's contents the same way (`seal(_:)`, `holds(_:for:)`): outside agents' saved answers
/// (`AgentGrantStore`), with a token of their own.
public struct DewAgentAutoModeSeal: Sendable {
  let store: any DewTokenStore
  /// What the seal is on: auto mode's, or Dew Agent coordinating the person's agents,
  /// each with its own token, so one's digest never stands for the other's.
  let purpose: String

  /// A seal's names: its token's (a Keychain item's account after the profile's key, or a key file's name in the data
  /// root) and its purpose (part of its digest).
  public struct Name: Sendable, Equatable {
    public let token: String
    public let purpose: String
    /// Auto mode's (`DewAgentSettings.autoMode`).
    public static let autoMode = Name(token: "dew-agent-auto-mode", purpose: "dewAgentAutoMode")
    /// Dew Agent coordinating the person's agents.
    public static let agentHub = Name(token: "dew-agent-hub-coordinate", purpose: "dewAgentHubCoordinate")
    /// Auto mode allowing sign-ins (`DewAgentSignInSettings.autoAllow`).
    public static let signIns = Name(token: "dew-agent-auto-sign-ins", purpose: "dewAgentAutoSignIns")
    /// Auto mode deciding sites (`DewAgentSiteSettings.autoDecide`).
    public static let sites = Name(token: "dew-agent-auto-sites", purpose: "dewAgentAutoSites")
  }

  public init(store: any DewTokenStore, purpose: String = Name.autoMode.purpose) { self.store = store; self.purpose = purpose }

  func digest(_ token: String) -> String {
    Data(SHA256.hash(data: Data("\(purpose)=on:\(token)".utf8))).base64EncodedString()
  }

  /// Turning on: a new token in the Keychain; what `defaults` keeps beside "on". Nil when the Keychain won't take it
  /// (then "on" reads as off next launch).
  public func turnOn() -> String? { newToken().map(digest) }

  /// A new random token, kept in the store in place of the last one; nil when the store won't take it.
  private func newToken() -> String? {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
    let token = Data(bytes).base64EncodedString()
    guard (try? store.save(token)) != nil else { return nil }
    return token
  }

  func code(_ content: Data, _ token: String) -> String {
    let mac = HMAC<SHA256>.authenticationCode(for: Data("\(purpose):".utf8) + content, using: SymmetricKey(data: Data(token.utf8)))
    return Data(mac).base64EncodedString()
  }

  /// The seal of a file's `content`, under a new token: a copy of an older file with its seal doesn't hold once Dew
  /// writes the file again. Nil when the Keychain won't take the token.
  public func seal(_ content: Data) -> String? { newToken().map { code(content, $0) } }

  /// Whether `stored` is the seal of `content` under the token in the Keychain now.
  public func holds(_ stored: String?, for content: Data) -> Bool {
    guard let stored, let token = store.load() else { return false }
    return Self.same(code(content, token), stored)
  }

  /// Whether a token is kept: with none, nothing was ever sealed (or the store can't be read).
  public var hasToken: Bool { store.load() != nil }

  /// Turning off: the token goes, so no copy of the seal holds again.
  public func turnOff() { store.delete() }

  /// Whether `stored` is the seal of the token in the Keychain now.
  public func holds(_ stored: String?) -> Bool {
    guard let stored, let token = store.load() else { return false }
    return Self.same(digest(token), stored)
  }

  /// Same length, every byte compared.
  static func same(_ expected: String, _ given: String) -> Bool {
    let expected = Data(expected.utf8)
    let given = Data(given.utf8)
    guard expected.count == given.count else { return false }
    return zip(expected, given).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
  }
}

extension DewAgentAutoModeSeal {
  /// A seal turned on before Dew Agent's rename keeps holding under its names now, once, at the backend's start, before
  /// it's checked (`installSeal`): its token was kept under an earlier name, and its digest made with an earlier purpose.
  /// `names`: the token names the store keeps, asked only when there's a digest and no token under the name now (`BackendWiring.sealTokenNames`: key files' names, or Keychain items'
  /// accounts after the profile's key); `store`: the store of a name. One whose name is an earlier one of this seal's
  /// (`EarlierNames.seals`, by digest) is read; its purpose then was that name in camel case. Only when the digest kept
  /// at `key` in `defaults` is that token's under that purpose does the token go under the seal's name now, and the
  /// digest under its purpose now: "on" holds as it did, unasked. A digest that doesn't hold (written outside Dew) is
  /// left as it is, so "on" reads as off and the person is asked, as before. The earlier item stays where it is. Nothing
  /// is done when the seal has a token under its name now (moved, or turned on since).
  public static func moveEarlier(_ seal: Name, digestAt key: String, in defaults: UserDefaults, names: () -> [String],
                                 store: (String) -> any DewTokenStore, earlier: [String: Name] = EarlierNames.seals) {
    let now = store(seal.token)
    guard now.load() == nil, let stored = defaults.string(forKey: key) else { return }
    for name in names() where name != seal.token && earlier[EarlierNames.digest(name)] == seal {
      let before = DewAgentAutoModeSeal(store: store(name), purpose: camelCase(name))
      guard let token = before.store.load(), same(before.digest(token), stored) else { continue }
      guard (try? now.save(token)) != nil else { return }
      defaults.set(DewAgentAutoModeSeal(store: now, purpose: seal.purpose).digest(token), forKey: key)
      return
    }
  }

  /// "auto-mode-seal" as "autoModeSeal": a token's name as the purpose it was made with.
  static func camelCase(_ name: String) -> String {
    let words = name.split(separator: "-")
    guard let first = words.first else { return name }
    return String(first) + words.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
  }
}
