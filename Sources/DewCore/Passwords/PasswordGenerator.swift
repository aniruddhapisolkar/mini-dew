import Foundation

/// 8–28 characters; at least one of each enabled class (upper, lower,
/// numbers, special `!@#$%^&*(){}[]:?/\|`), the rest drawn from all enabled classes, shuffled; at least one class
/// stays on. Uses the system CSPRNG unless a generator is injected (tests).
public struct PasswordGenerator: Sendable, Equatable {
  public static let lengthRange = 8...28
  public static let uppercase = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
  public static let lowercase = Array("abcdefghijklmnopqrstuvwxyz")
  public static let numbers = Array("0123456789")
  public static let special = Array("!@#$%^&*(){}[]:?/\\|")

  public var length: Int
  public var uppercase: Bool
  public var lowercase: Bool
  public var numbers: Bool
  public var special: Bool

  public init(length: Int = 8, uppercase: Bool = true, lowercase: Bool = true, numbers: Bool = true, special: Bool = true) {
    self.length = min(max(length, Self.lengthRange.lowerBound), Self.lengthRange.upperBound)
    self.uppercase = uppercase
    self.lowercase = lowercase
    self.numbers = numbers
    self.special = special
  }

  var classes: [[Character]] {
    [(lowercase, Self.lowercase), (uppercase, Self.uppercase), (numbers, Self.numbers), (special, Self.special)].filter(\.0).map(\.1)
  }

  /// The last enabled class can't be turned off.
  public func allowsToggle(to isOn: Bool) -> Bool {
    isOn || classes.count > 1
  }

  public func generate() -> String {
    var rng = SystemRandomNumberGenerator()
    return generate(using: &rng)
  }

  public func generate<R: RandomNumberGenerator>(using rng: inout R) -> String {
    let classes = self.classes.isEmpty ? [Self.lowercase] : self.classes
    var characters = classes.map { $0.randomElement(using: &rng)! }
    let all = classes.flatMap { $0 }
    while characters.count < length { characters.append(all.randomElement(using: &rng)!) }
    return String(characters.shuffled(using: &rng))
  }
}
