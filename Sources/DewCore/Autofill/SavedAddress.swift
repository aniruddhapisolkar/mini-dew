import Foundation

/// A saved address / contact entry (Settings › Passwords & AutoFill › Addresses). Every field is optional; the label
/// ("Home", "Work") is the user's own. Kept in the Keychain (`KeychainAutofillStore`), one item per entry.
public struct SavedAddress: Codable, Hashable, Sendable, Identifiable {
  public var id: UUID
  public var label: String
  public var fullName: String
  public var company: String
  /// Street lines, one per line ("12 Main St\nApt 4").
  public var street: String
  public var city: String
  /// State, province, region or county.
  public var region: String
  public var postcode: String
  public var country: String
  public var phone: String
  public var email: String

  public init(id: UUID = UUID(), label: String = "", fullName: String = "", company: String = "", street: String = "", city: String = "",
              region: String = "", postcode: String = "", country: String = "", phone: String = "", email: String = "") {
    self.id = id
    self.label = label
    self.fullName = fullName
    self.company = company
    self.street = street
    self.city = city
    self.region = region
    self.postcode = postcode
    self.country = country
    self.phone = phone
    self.email = email
  }

  // Decoding tolerates missing keys (entries written by an older build).
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    func s(_ key: CodingKeys) -> String { (try? c.decodeIfPresent(String.self, forKey: key)) ?? "" }
    id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
    label = s(.label); fullName = s(.fullName); company = s(.company); street = s(.street); city = s(.city)
    region = s(.region); postcode = s(.postcode); country = s(.country); phone = s(.phone); email = s(.email)
  }

  /// Each field trimmed (street lines too, empty lines dropped).
  public var trimmed: SavedAddress {
    var copy = self
    func t(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    copy.label = t(label); copy.fullName = t(fullName); copy.company = t(company); copy.city = t(city); copy.region = t(region)
    copy.postcode = t(postcode); copy.country = t(country); copy.phone = t(phone); copy.email = t(email)
    copy.street = streetLines.joined(separator: "\n")
    return copy
  }

  public var streetLines: [String] {
    street.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  /// Nothing but the label is set.
  public var isEmpty: Bool {
    let t = trimmed
    return [t.fullName, t.company, t.street, t.city, t.region, t.postcode, t.country, t.phone, t.email].allSatisfy(\.isEmpty)
  }

  /// A postal address: a street line and a city or postcode (what a form must have to be offered for saving).
  public var isPostalAddress: Bool {
    let t = trimmed
    return !t.street.isEmpty && (!t.city.isEmpty || !t.postcode.isEmpty)
  }

  /// The list's title: the label, else the name, else the first street line, else the email.
  public var title: String {
    let t = trimmed
    return [t.label, t.fullName, t.streetLines.first ?? "", t.email, t.phone].first { !$0.isEmpty } ?? "Address"
  }

  /// One line under the title: "12 Main St, Springfield" (what the title doesn't already say).
  public var summary: String {
    let t = trimmed
    var parts: [String] = []
    if !t.label.isEmpty, !t.fullName.isEmpty { parts.append(t.fullName) }
    if let line = t.streetLines.first, line != title { parts.append(line) }
    if !t.city.isEmpty { parts.append(t.city) } else if !t.postcode.isEmpty { parts.append(t.postcode) }
    if parts.isEmpty { parts = [t.email, t.phone].filter { !$0.isEmpty && $0 != title } }
    return parts.joined(separator: ", ")
  }

  /// Same contents (id aside), comparing trimmed, case-insensitively, and the way a fill writes them: a form with one
  /// street box gets the lines on one ("12 Main St, Apt 4"), a country or state box the code or the name ("US" / "United
  /// States", "IL" / "Illinois"), a phone box with or without the country code, as the page formats it. Its submit is
  /// still the saved address.
  public func sameContents(as other: SavedAddress) -> Bool {
    Self.contentKey(self) == Self.contentKey(other)
  }

  static var comparedFields: [WritableKeyPath<SavedAddress, String>] {
    [\.fullName, \.company, \.street, \.city, \.region, \.postcode, \.country, \.phone, \.email]
  }

  static func contentKey(_ a: SavedAddress) -> [String] {
    let t = a.trimmed
    return comparedFields.map { comparable($0, t[keyPath: $0]) }
  }

  /// A field's value as `sameContents` compares it.
  static func comparable(_ field: WritableKeyPath<SavedAddress, String>, _ value: String) -> String {
    let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
    switch field {
    case \SavedAddress.street: return text.lowercased().filter { $0.isLetter || $0.isNumber }
    case \SavedAddress.country: return AutofillValues.countryCode(for: text) ?? text.lowercased()
    case \SavedAddress.region:
      if AutofillValues.regionNames[text.uppercased()] != nil { return text.uppercased() }
      return AutofillValues.regionAlternatives(text).first ?? text.lowercased()
    case \SavedAddress.phone:
      // Without its country code: a national-number box (or area code and number) gets "217 555 0100" for "+1 217 555 0100".
      let digits = AutofillValues.splitPhone(text).national.filter(\.isNumber)
      return digits.isEmpty ? text.lowercased() : digits
    default: return text.lowercased()
    }
  }

  /// Whether a submitted address is another version of this entry (so the prompt offers to update it, not save a
  /// second one): the same first street line and the same postcode or city, or (no street on either) the same email.
  public func isSamePlace(as other: SavedAddress) -> Bool {
    let a = trimmed, b = other.trimmed
    func norm(_ value: String) -> String { value.lowercased().filter { $0.isLetter || $0.isNumber } }
    if let lineA = a.streetLines.first, let lineB = b.streetLines.first {
      // The first line, or every line (a form with one street box gets them all on one).
      guard norm(lineA) == norm(lineB) || norm(a.street) == norm(b.street) else { return false }
      if !a.postcode.isEmpty, !b.postcode.isEmpty { return norm(a.postcode) == norm(b.postcode) }
      return norm(a.city) == norm(b.city)
    }
    return a.street.isEmpty && b.street.isEmpty && !a.email.isEmpty && a.email.lowercased() == b.email.lowercased()
  }

  /// This entry with every field the submitted one sets differently taken from it (the label and id stay; a value the
  /// form only wrote another way, as `sameContents` reads it, keeps the saved spelling).
  public func merging(_ submitted: SavedAddress) -> SavedAddress {
    var copy = self
    let s = submitted.trimmed
    for keyPath in Self.comparedFields where !s[keyPath: keyPath].isEmpty
      && Self.comparable(keyPath, s[keyPath: keyPath]) != Self.comparable(keyPath, self[keyPath: keyPath]) {
      copy[keyPath: keyPath] = s[keyPath: keyPath]
    }
    return copy
  }
}

/// Settings › Passwords & AutoFill's tabs.
public enum AutofillSection: String, CaseIterable, Sendable {
  case passwords, addresses, cards

  public var title: String {
    switch self {
    case .passwords: return "Passwords"
    case .addresses: return "Addresses"
    case .cards: return "Cards"
    }
  }
}
