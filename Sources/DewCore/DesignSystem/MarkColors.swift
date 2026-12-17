import Foundation

// An extension's marker color on the pages it controls, from the agents' palette (`AgentColor`).

public extension AgentColor {
  /// A color that stays with `key` (an extension's id): the same one at every launch, spread over the palette.
  static func steady(for key: String) -> AgentColor {
    // FNV-1a: Swift's own hash changes with each launch.
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in key.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x0100_0000_01b3
    }
    return allCases[Int(hash % UInt64(allCases.count))]
  }
}
