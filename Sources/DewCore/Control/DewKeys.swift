import Foundation

/// Key combinations as people and agents write them on a command line: `cmd+shift+t`, `⇧⌘T`, `ctrl+tab`, `escape`,
/// `option+arrow.up`, `D`. One parser for `dew press`, `dew key` and `dew shortcuts set`.
public enum DewKeys {
  static let modifierNames: [String: ShortcutModifiers] = [
    "cmd": .command, "command": .command, "meta": .command, "super": .command,
    "shift": .shift,
    "opt": .option, "option": .option, "alt": .option,
    "ctrl": .control, "control": .control,
    "fn": .function, "function": .function,
  ]
  static let glyphs: [Character: ShortcutModifiers] = ["⌘": .command, "⇧": .shift, "⌥": .option, "⌃": .control]
  static let keyNames: [String: ShortcutKey] = [
    "up": .upArrow, "down": .downArrow, "left": .leftArrow, "right": .rightArrow,
    "arrowup": .upArrow, "arrowdown": .downArrow, "arrowleft": .leftArrow, "arrowright": .rightArrow,
    "↑": .upArrow, "↓": .downArrow, "←": .leftArrow, "→": .rightArrow,
    "space": .space, "spacebar": .space,
    "esc": .escape, "escape": .escape, "⎋": .escape,
    "return": .return, "enter": .return, "⏎": .return, "↩": .return,
    "tab": .tab, "⇥": .tab,
    "delete": .delete, "backspace": .delete, "⌫": .delete,
    "forwarddelete": .deleteForward, "deleteforward": .deleteForward, "del": .deleteForward,
    "pageup": .pageUp, "pagedown": .pageDown, "home": .home, "end": .end, "clear": .clear,
    "plus": ShortcutKey("+"), "minus": ShortcutKey("-"),
  ]

  /// `nil` when it isn't a key combination.
  public static func parse(_ text: String) -> Shortcut? {
    var source = text.trimmingCharacters(in: .whitespaces)
    guard !source.isEmpty else { return nil }
    var modifiers: ShortcutModifiers = []
    // Glyph prefix: ⇧⌘T, ⌃⇥, fn↑.
    while let first = source.first, let flag = glyphs[first] {
      modifiers.formUnion(flag); source.removeFirst()
    }
    if source.lowercased().hasPrefix("fn"), source.count > 2, !source.dropFirst(2).hasPrefix("+") {
      modifiers.formUnion(.function); source.removeFirst(2)
    }
    // A lone "+" key, else tokens split on "+" or spaces ("cmd+shift+t", "command shift t", "cmd++").
    var tokens: [String]
    if source == "+" {
      tokens = ["+"]
    } else if source.hasSuffix("++") {
      tokens = source.dropLast(2).split(whereSeparator: { $0 == "+" || $0 == " " }).map(String.init) + ["+"]
    } else {
      tokens = source.split(whereSeparator: { $0 == "+" || $0 == " " }).map(String.init)
    }
    guard let keyToken = tokens.popLast() else { return nil }
    for token in tokens {
      guard let flag = modifierNames[token.lowercased()] else { return nil }
      modifiers.formUnion(flag)
    }
    let key: ShortcutKey
    if let named = keyNames[keyToken.lowercased()] ?? ShortcutKey(dewString: keyToken) {
      key = named
    } else if keyToken.count == 1, let character = keyToken.first {
      // Shortcuts keep letters lowercase; an uppercase one alone means ⇧ ("D" is ⇧D).
      if character.isUppercase, character.lowercased() != String(character) {
        if tokens.isEmpty && modifiers.isEmpty { modifiers.formUnion(.shift) }
        key = ShortcutKey(character.lowercased().first ?? character)
      } else {
        key = ShortcutKey(character)
      }
    } else {
      return nil
    }
    return Shortcut(key, modifiers)
  }
}

extension ShortcutKey {
  /// Keycap tokens as the app persists them ("arrow.up", "pageDown").
  init?(dewString string: String) {
    guard string.count > 1, let key = ShortcutKey(string: string), key.string == string else { return nil }
    self = key
  }
}

public extension Shortcut {
  /// The `cmd+shift+t` form `DewKeys.parse` reads back.
  var dewDescription: String {
    var parts: [String] = []
    if modifiers.contains(.control) { parts.append("ctrl") }
    if modifiers.contains(.option) { parts.append("opt") }
    if modifiers.contains(.shift) { parts.append("shift") }
    if modifiers.contains(.command) { parts.append("cmd") }
    if modifiers.contains(.function) { parts.append("fn") }
    let keyText: String
    switch key {
    case .upArrow: keyText = "up"
    case .downArrow: keyText = "down"
    case .leftArrow: keyText = "left"
    case .rightArrow: keyText = "right"
    case .space: keyText = "space"
    case .escape: keyText = "escape"
    case .return: keyText = "return"
    case .tab: keyText = "tab"
    case .delete: keyText = "delete"
    case .deleteForward: keyText = "forwarddelete"
    case .pageUp: keyText = "pageup"
    case .pageDown: keyText = "pagedown"
    case .home: keyText = "home"
    case .end: keyText = "end"
    case .clear: keyText = "clear"
    default: keyText = displayKey ?? String(key.character)
    }
    return (parts + [keyText]).joined(separator: "+")
  }
}
