import Foundation

/// What a fill puts in each kind of field: the page script gets, per field type (the `autocomplete` names), the values
/// to try, the preferred first. A text field takes the first (a field of three characters or fewer, the first that fits:
/// "US"); a `<select>` takes the option whose value or text matches any of them ("CA" or "California", "US" or "United
/// States"). The script derives the rest from these: given / middle / family names from `name`; street lines, the
/// apartment line, house number and street name from `street-address`; phone parts from `tel-national`.
public enum AutofillValues {
  public static func values(for address: SavedAddress) -> [String: [String]] {
    let a = address.trimmed
    var values: [String: [String]] = [:]
    func put(_ type: String, _ candidates: [String]) {
      var seen = Set<String>()
      let list = candidates.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
      if !list.isEmpty { values[type] = list }
    }
    put("name", [a.fullName])
    put("organization", [a.company])
    put("street-address", [a.street])
    put("address-level2", [a.city])
    put("address-level1", [a.region] + regionAlternatives(a.region))
    put("postal-code", [a.postcode])
    let code = countryCode(for: a.country)
    let name = code.flatMap { countryName(for: $0) }
    put("country", [name ?? "", a.country, code ?? ""])
    put("tel", [a.phone])
    let phone = splitPhone(a.phone)
    put("tel-national", [phone.national])
    put("tel-country-code", [phone.countryCode])
    put("email", [a.email])
    return values
  }

  /// A card's fill: number, name, expiry in the spellings forms use (the security code is never sent).
  public static func values(for card: SavedCard, secret: CardSecret) -> [String: [String]] {
    var values: [String: [String]] = [:]
    func put(_ type: String, _ candidates: [String]) {
      var seen = Set<String>()
      let list = candidates.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
      if !list.isEmpty { values[type] = list }
    }
    put("cc-number", [secret.number])
    put("cc-name", [secret.nameOnCard])
    if (1...12).contains(card.expMonth) {
      var calendar = Calendar(identifier: .gregorian)
      calendar.locale = Locale(identifier: "en_US_POSIX")
      let symbols = calendar.monthSymbols, short = calendar.shortMonthSymbols
      put("cc-exp-month", [String(format: "%02d", card.expMonth), String(card.expMonth), symbols[card.expMonth - 1], short[card.expMonth - 1]])
    }
    if card.expYear > 0 {
      put("cc-exp-year", [String(card.expYear), String(format: "%02d", card.expYear % 100)])
    }
    if (1...12).contains(card.expMonth), card.expYear > 0 {
      put("cc-exp", [String(format: "%02d/%02d", card.expMonth, card.expYear % 100), String(format: "%02d/%04d", card.expMonth, card.expYear)])
    }
    if card.brand != .other { put("cc-type", [card.brand.name, card.brand.shortName, card.brand.rawValue]) }
    return values
  }

  // MARK: Countries

  /// ISO 3166 code of a country given by code or by name (English or the Mac's language), case aside.
  public static func countryCode(for country: String) -> String? {
    let text = country.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    let regions = Locale.Region.isoRegions.filter { $0.identifier.count == 2 && $0.identifier.allSatisfy(\.isLetter) }
    if text.count == 2, let region = regions.first(where: { $0.identifier.caseInsensitiveCompare(text) == .orderedSame }) {
      return region.identifier
    }
    let folded = fold(text)
    if let alias = countryAliases[folded] { return alias }
    for locale in [Locale(identifier: "en_US"), Locale.current] {
      if let region = regions.first(where: { locale.localizedString(forRegionCode: $0.identifier).map(fold) == folded }) {
        return region.identifier
      }
    }
    return nil
  }

  public static func countryName(for code: String) -> String? {
    Locale(identifier: "en_US").localizedString(forRegionCode: code.uppercased())
  }

  static let countryAliases: [String: String] = [
    "usa": "US", "unitedstatesofamerica": "US", "america": "US", "uk": "GB", "greatbritain": "GB", "england": "GB",
    "scotland": "GB", "wales": "GB", "uae": "AE", "southkorea": "KR", "korea": "KR", "russia": "RU", "czechia": "CZ",
    "holland": "NL", "vietnam": "VN",
  ]

  static func fold(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter }
  }

  // MARK: Regions

  /// The other way of writing a US state or Canadian province ("CA" ↔ "California").
  static func regionAlternatives(_ region: String) -> [String] {
    let text = region.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return [] }
    if let name = regionNames[text.uppercased()] { return [name] }
    let folded = fold(text)
    if let code = regionNames.first(where: { fold($0.value) == folded })?.key { return [code] }
    return []
  }

  static let regionNames: [String: String] = [
    "AL": "Alabama", "AK": "Alaska", "AZ": "Arizona", "AR": "Arkansas", "CA": "California", "CO": "Colorado", "CT": "Connecticut",
    "DE": "Delaware", "DC": "District of Columbia", "FL": "Florida", "GA": "Georgia", "HI": "Hawaii", "ID": "Idaho", "IL": "Illinois",
    "IN": "Indiana", "IA": "Iowa", "KS": "Kansas", "KY": "Kentucky", "LA": "Louisiana", "ME": "Maine", "MD": "Maryland",
    "MA": "Massachusetts", "MI": "Michigan", "MN": "Minnesota", "MS": "Mississippi", "MO": "Missouri", "MT": "Montana",
    "NE": "Nebraska", "NV": "Nevada", "NH": "New Hampshire", "NJ": "New Jersey", "NM": "New Mexico", "NY": "New York",
    "NC": "North Carolina", "ND": "North Dakota", "OH": "Ohio", "OK": "Oklahoma", "OR": "Oregon", "PA": "Pennsylvania",
    "RI": "Rhode Island", "SC": "South Carolina", "SD": "South Dakota", "TN": "Tennessee", "TX": "Texas", "UT": "Utah",
    "VT": "Vermont", "VA": "Virginia", "WA": "Washington", "WV": "West Virginia", "WI": "Wisconsin", "WY": "Wyoming",
    "PR": "Puerto Rico",
    "AB": "Alberta", "BC": "British Columbia", "MB": "Manitoba", "NB": "New Brunswick", "NL": "Newfoundland and Labrador",
    "NS": "Nova Scotia", "NT": "Northwest Territories", "NU": "Nunavut", "ON": "Ontario", "PE": "Prince Edward Island",
    "QC": "Quebec", "SK": "Saskatchewan", "YT": "Yukon",
  ]

  // MARK: Phone

  /// "+1 415 555 0100" → ("+1", "415 555 0100"); a number without a leading "+" is all national.
  static func splitPhone(_ phone: String) -> (countryCode: String, national: String) {
    let text = phone.trimmingCharacters(in: .whitespaces)
    guard text.hasPrefix("+") else { return ("", text) }
    let rest = text.dropFirst()
    let digits = rest.prefix { $0.isNumber }
    guard !digits.isEmpty, digits.count <= 3, rest.count > digits.count else { return ("", text) }
    let national = rest.dropFirst(digits.count).trimmingCharacters(in: CharacterSet(charactersIn: " -().").union(.whitespaces))
    return ("+" + digits, national)
  }
}
