import Foundation

/// A card's brand, from its number's first digits.
public enum CardBrand: String, Codable, Sendable, CaseIterable {
  case visa, mastercard, amex, discover, diners, jcb, unionPay, maestro, other

  public var name: String {
    switch self {
    case .visa: return "Visa"
    case .mastercard: return "Mastercard"
    case .amex: return "American Express"
    case .discover: return "Discover"
    case .diners: return "Diners Club"
    case .jcb: return "JCB"
    case .unionPay: return "UnionPay"
    case .maestro: return "Maestro"
    case .other: return "Card"
    }
  }

  /// What a card list says: "Visa", "Amex".
  public var shortName: String { self == .amex ? "Amex" : name }

  public static func of(_ number: String) -> CardBrand {
    let digits = CardNumber.digits(number)
    func prefix(_ n: Int) -> Int { Int(digits.prefix(n)) ?? -1 }
    guard !digits.isEmpty else { return .other }
    if digits.hasPrefix("4") { return .visa }
    if (51...55).contains(prefix(2)) || (2221...2720).contains(prefix(4)) { return .mastercard }
    if [34, 37].contains(prefix(2)) { return .amex }
    if prefix(4) == 6011 || prefix(2) == 65 || (644...649).contains(prefix(3)) { return .discover }
    if prefix(2) == 36 || (300...305).contains(prefix(3)) || [38, 39].contains(prefix(2)) { return .diners }
    if (3528...3589).contains(prefix(4)) { return .jcb }
    if prefix(2) == 62 { return .unionPay }
    if [50, 56, 57, 58, 63, 67].contains(prefix(2)) { return .maestro }
    return .other
  }
}

public enum CardNumber {
  public static func digits(_ number: String) -> String { number.filter(\.isASCII).filter(\.isNumber) }

  /// 12–19 digits passing the Luhn check (spaces and dashes aside).
  public static func isValid(_ number: String) -> Bool {
    let digits = digits(number)
    guard (12...19).contains(digits.count), number.allSatisfy({ $0.isNumber || $0 == " " || $0 == "-" }) else { return false }
    var sum = 0
    for (index, character) in digits.reversed().enumerated() {
      var value = character.wholeNumberValue ?? 0
      if index % 2 == 1 { value *= 2; if value > 9 { value -= 9 } }
      sum += value
    }
    return sum % 10 == 0
  }
}

/// A saved payment card (Settings › Passwords & AutoFill › Cards). The number lives only in the Keychain item's data
/// (`KeychainAutofillStore`), read after Touch ID to fill or show it; this is what lists show without it. The security
/// code (CVC) is never stored.
public struct SavedCard: Codable, Hashable, Sendable, Identifiable {
  public var id: UUID
  public var nickname: String
  public var brand: CardBrand
  public var lastFour: String
  /// 1–12, 0 unknown.
  public var expMonth: Int
  /// Four digits, 0 unknown.
  public var expYear: Int

  public init(id: UUID = UUID(), nickname: String = "", brand: CardBrand = .other, lastFour: String = "", expMonth: Int = 0, expYear: Int = 0) {
    self.id = id
    self.nickname = nickname
    self.brand = brand
    self.lastFour = lastFour
    self.expMonth = expMonth
    self.expYear = expYear
  }

  /// What a card's number says about it (brand, last four).
  public init(id: UUID = UUID(), number: String, nickname: String = "", expMonth: Int = 0, expYear: Int = 0) {
    let digits = CardNumber.digits(number)
    self.init(id: id, nickname: nickname, brand: CardBrand.of(digits), lastFour: String(digits.suffix(4)), expMonth: expMonth,
              expYear: Self.fullYear(expYear))
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
    nickname = (try? c.decodeIfPresent(String.self, forKey: .nickname)) ?? ""
    brand = (try? c.decodeIfPresent(CardBrand.self, forKey: .brand)) ?? .other
    lastFour = (try? c.decodeIfPresent(String.self, forKey: .lastFour)) ?? ""
    expMonth = (try? c.decodeIfPresent(Int.self, forKey: .expMonth)) ?? 0
    expYear = (try? c.decodeIfPresent(Int.self, forKey: .expYear)) ?? 0
  }

  /// "Visa •••• 4242".
  public var displayName: String { lastFour.isEmpty ? brand.shortName : "\(brand.shortName) •••• \(lastFour)" }

  /// "04/28", or "" when unknown.
  public var expiry: String {
    guard (1...12).contains(expMonth), expYear > 0 else { return "" }
    return String(format: "%02d/%02d", expMonth, expYear % 100)
  }

  /// The nickname and the expiry: "Work · Expires 04/28".
  public var summary: String {
    [nickname, expiry.isEmpty ? "" : "Expires \(expiry)"].filter { !$0.isEmpty }.joined(separator: " · ")
  }

  /// 27 → 2027; a four-digit year stays.
  public static func fullYear(_ year: Int) -> Int { (0..<100).contains(year) && year > 0 ? 2000 + year : year }
}

/// A card's secret part: the number, and the name on it. Kept only in the Keychain item's data; read after Touch ID.
public struct CardSecret: Codable, Hashable, Sendable {
  public var number: String
  public var nameOnCard: String

  public init(number: String, nameOnCard: String = "") {
    self.number = CardNumber.digits(number)
    self.nameOnCard = nameOnCard.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
