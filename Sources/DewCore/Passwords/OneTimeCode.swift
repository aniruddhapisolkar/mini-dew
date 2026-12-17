import CryptoKit
import Foundation

/// A login's authenticator seed (TOTP, RFC 6238): what an authenticator app keeps for a site's two-step sign-in, read
/// from an `otpauth://totp/…` link or a bare setup key. Dew keeps it beside the login in Dew Keychain
/// (`PasswordStore.oneTimeCode(host:username:)`) and works out the current code itself, at the moment it fills one.
/// Only time-based codes: an `otpauth://hotp` (counter) link, Steam's five letters
/// and anything else are refused, so a code Dew shows is always one the site takes.
public struct OneTimeCodeSeed: Equatable, Hashable, Sendable {
  public enum Algorithm: String, CaseIterable, Sendable {
    case sha1 = "SHA1", sha256 = "SHA256", sha512 = "SHA512"
  }

  /// The shared secret (base32 in links and setup keys).
  public var secret: Data
  public var algorithm: Algorithm
  /// 6 to 8 digits (RFC 4226's range).
  public var digits: Int
  /// Seconds each code lasts (30 almost everywhere).
  public var period: Int
  /// The site's own name for it, from the link ("GitHub"); "" when it gave none.
  public var issuer: String
  /// The account the link names ("ana@example.com"); "" when it gave none.
  public var accountName: String

  public static let digitRange = 6...8
  public static let periodRange = 10...300

  public init?(secret: Data, algorithm: Algorithm = .sha1, digits: Int = 6, period: Int = 30, issuer: String = "", accountName: String = "") {
    // Under 80 bits isn't a seed a site hands out (RFC 4226 asks for 128; some older sites gave 80).
    guard secret.count >= 10, Self.digitRange.contains(digits), Self.periodRange.contains(period) else { return nil }
    self.secret = secret
    self.algorithm = algorithm
    self.digits = digits
    self.period = period
    self.issuer = issuer
    self.accountName = accountName
  }

  /// What a person pastes or an export holds: an `otpauth://totp/…` link, or a setup key alone (base32, any case, with
  /// spaces or dashes as sites show it). Nil for anything else.
  public static func parse(_ text: String) -> OneTimeCodeSeed? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed.lowercased().hasPrefix("otpauth:") { return fromLink(trimmed) }
    return Base32.decode(trimmed).flatMap { OneTimeCodeSeed(secret: $0) }
  }

  /// `otpauth://totp/Issuer:account?secret=…&issuer=…&algorithm=…&digits=…&period=…` (Google Authenticator's Key Uri
  /// Format, which the Passwords app, 1Password and Bitwarden export). The query's issuer wins over the label's.
  static func fromLink(_ link: String) -> OneTimeCodeSeed? {
    guard let components = URLComponents(string: link), components.scheme?.lowercased() == "otpauth",
          components.host?.lowercased() == "totp" else { return nil }
    var query: [String: String] = [:]
    for item in components.queryItems ?? [] where query[item.name.lowercased()] == nil {
      query[item.name.lowercased()] = item.value ?? ""
    }
    guard let secret = query["secret"].flatMap(Base32.decode) else { return nil }
    let algorithm: Algorithm
    if let named = query["algorithm"], !named.isEmpty {
      guard let known = Algorithm(rawValue: named.uppercased()) else { return nil }
      algorithm = known
    } else {
      algorithm = .sha1
    }
    func number(_ key: String, default value: Int) -> Int? {
      guard let raw = query[key], !raw.isEmpty else { return value }
      return Int(raw)
    }
    guard let digits = number("digits", default: 6), let period = number("period", default: 30) else { return nil }
    let label = String(components.path.drop { $0 == "/" })
    var issuer = query["issuer"] ?? "", account = label
    if let colon = label.firstIndex(of: ":") {
      if issuer.isEmpty { issuer = String(label[..<colon]) }
      account = String(label[label.index(after: colon)...])
    }
    return OneTimeCodeSeed(secret: secret, algorithm: algorithm, digits: digits, period: period,
                           issuer: issuer.trimmingCharacters(in: .whitespaces), accountName: account.trimmingCharacters(in: .whitespaces))
  }

  /// The seed as an `otpauth://totp` link: what Dew Keychain stores, and what parses back to the same seed.
  public var link: String {
    var components = URLComponents()
    components.scheme = "otpauth"
    components.host = "totp"
    let label = issuer.isEmpty ? accountName : accountName.isEmpty ? issuer : "\(issuer):\(accountName)"
    components.path = "/" + label
    var items = [URLQueryItem(name: "secret", value: Base32.encode(secret))]
    if !issuer.isEmpty { items.append(URLQueryItem(name: "issuer", value: issuer)) }
    items += [URLQueryItem(name: "algorithm", value: algorithm.rawValue), URLQueryItem(name: "digits", value: String(digits)),
              URLQueryItem(name: "period", value: String(period))]
    components.queryItems = items
    return components.string ?? "otpauth://totp/?secret=\(Base32.encode(secret))"
  }

  // MARK: Codes

  /// The code for `date` (RFC 6238: RFC 4226's HOTP over the period's counter).
  public func code(at date: Date) -> String {
    hotp(counter: UInt64(max(0, date.timeIntervalSince1970) / Double(period)))
  }

  /// Whole seconds the code for `date` has left (1…period).
  public func secondsLeft(at date: Date) -> Int {
    let elapsed = Int(max(0, date.timeIntervalSince1970).rounded(.down)) % period
    return period - elapsed
  }

  /// RFC 4226 HOTP: HMAC over the big-endian counter, dynamic truncation, the last `digits` digits.
  func hotp(counter: UInt64) -> String {
    var big = counter.bigEndian
    let message = Data(bytes: &big, count: 8)
    let key = SymmetricKey(data: secret)
    let mac: [UInt8]
    switch algorithm {
    case .sha1: mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
    case .sha256: mac = Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
    case .sha512: mac = Array(HMAC<SHA512>.authenticationCode(for: message, using: key))
    }
    let offset = Int(mac[mac.count - 1] & 0x0f)
    let binary = (UInt32(mac[offset] & 0x7f) << 24) | (UInt32(mac[offset + 1]) << 16) | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
    var modulus: UInt32 = 1
    for _ in 0..<digits { modulus *= 10 }
    let value = String(binary % modulus)
    return String(repeating: "0", count: digits - value.count) + value
  }

  /// "123 456" / "1234 5678": a code as Settings shows it.
  public static func spaced(_ code: String) -> String {
    guard code.count >= 6 else { return code }
    let middle = code.index(code.startIndex, offsetBy: code.count / 2)
    return "\(code[..<middle]) \(code[middle...])"
  }
}

/// What a page's one-time-code step asks for, as its words say: a code from an authenticator app (Dew fills one when the
/// login has a seed), one sent to the person's phone or email (theirs to type), or no telling.
public enum OneTimeCodeKind: String, Sendable, Equatable, CaseIterable {
  case app, phone, email, unknown

  /// The page script's word, or `unknown`.
  public init(page value: String?) { self = value.flatMap(OneTimeCodeKind.init(rawValue:)) ?? .unknown }

  /// "a code sent to your phone", for the model and the step row.
  public var described: String {
    switch self {
    case .app: return "a code from an authenticator app"
    case .phone: return "a code sent to the person's phone"
    case .email: return "a code sent to the person's email"
    case .unknown: return "a one-time code"
    }
  }

  /// The same, for the person (the step row): "a code sent to your phone".
  public var toPerson: String {
    switch self {
    case .app: return "a code from your authenticator app"
    case .phone: return "a code sent to your phone"
    case .email: return "a code sent to your email"
    case .unknown: return "a one-time code"
    }
  }
}

/// RFC 4648 base32 (setup keys and `secret=`): any case, padding, spaces and dashes allowed on the way in.
public enum Base32 {
  static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

  public static func decode(_ text: String) -> Data? {
    let cleaned = text.uppercased().filter { $0 != " " && $0 != "-" && $0 != "=" && !$0.isNewline && $0 != "\t" }
    guard !cleaned.isEmpty else { return nil }
    var buffer: UInt64 = 0, bits = 0
    var bytes: [UInt8] = []
    for character in cleaned {
      guard let index = alphabet.firstIndex(of: character) else { return nil }
      buffer = (buffer << 5) | UInt64(index)
      bits += 5
      if bits >= 8 {
        bits -= 8
        bytes.append(UInt8((buffer >> UInt64(bits)) & 0xff))
      }
    }
    return Data(bytes)
  }

  public static func encode(_ data: Data) -> String {
    var out = "", buffer: UInt64 = 0, bits = 0
    for byte in data {
      buffer = (buffer << 8) | UInt64(byte)
      bits += 8
      while bits >= 5 {
        bits -= 5
        out.append(alphabet[Int((buffer >> UInt64(bits)) & 31)])
      }
    }
    if bits > 0 { out.append(alphabet[Int((buffer << UInt64(5 - bits)) & 31)]) }
    return out
  }
}
