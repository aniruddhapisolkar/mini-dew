import DewCore
import Foundation

/// A card's expiry as typed ("08/27", "0827", "8/2027"): its month and four-digit year, or nil (the add-card modal
/// and the card manager read it).
enum CardExpiry {
  static func parse(_ text: String) -> (month: Int, year: Int)? {
    let parts = text.split(whereSeparator: { !$0.isNumber }).map(String.init)
    let digits = text.filter(\.isNumber)
    let month: Int?, year: Int?
    if parts.count >= 2 { month = Int(parts[0]); year = Int(parts[1]) }
    else if digits.count == 4 || digits.count == 6 { month = Int(digits.prefix(2)); year = Int(digits.dropFirst(2)) }
    else { return nil }
    guard let month, let year, (1...12).contains(month), (0...99).contains(year) || (2000...2100).contains(year) else { return nil }
    return (month, SavedCard.fullYear(year))
  }
}
