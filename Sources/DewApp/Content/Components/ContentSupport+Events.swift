import AppKit

// Moved from ContentSupport.swift (no behavior change).

extension NSEvent {
  /// Return / keypad Enter.
  var isReturnKey: Bool { keyCode == 36 || keyCode == 76 }
  var isEscapeKey: Bool { keyCode == 53 }
  var significantModifiers: NSEvent.ModifierFlags { modifierFlags.intersection([.command, .option, .control, .shift]) }

  /// Matches key-cap tokens like `["option", "D"]` or `["shift", "arrow.right"]`.
  func matches(keyCapTokens tokens: [String]) -> Bool {
    guard !tokens.isEmpty else { return false }
    var flags: NSEvent.ModifierFlags = []
    var key: String?
    for token in tokens {
      switch token.lowercased() {
      case "command": flags.insert(.command)
      case "option": flags.insert(.option)
      case "control": flags.insert(.control)
      case "shift": flags.insert(.shift)
      default: key = token.lowercased()
      }
    }
    guard significantModifiers == flags, let key else { return false }
    switch key {
    case "return": return isReturnKey
    case "esc", "escape": return isEscapeKey
    case "arrow.right", "→": return keyCode == 124
    case "arrow.left", "←": return keyCode == 123
    case "arrow.up", "↑": return keyCode == 126
    case "arrow.down", "↓": return keyCode == 125
    case "space": return keyCode == 49
    default: return charactersIgnoringModifiers?.lowercased() == key
    }
  }
}
