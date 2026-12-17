import Foundation

/// Per-layout shortcut character remaps. Dew bundles tables for AZERTY, QWERTZ, Nordic and Portuguese layouts and
/// supports a local `custom.json` override
/// (`{ "<layout substrings,comma,separated>" | "always": { "<from>": "<to>" } }`). The tables move single-key and ⌥
/// shortcuts whose character a layout has no plain key for (German ⌥[ is ⌥5); ⌘ shortcuts, letters and digits follow
/// the layout without one (`ShortcutKeyCharacters`, Chrome's rules), so the tables need no AZERTY digits and no Korean
/// (Hangul) letters.
public struct KeyboardLayoutTable: Sendable, Equatable {
  /// Comma-separated substrings of the lowercased layout id (or `always`).
  public let layoutKeys: String
  public let map: [(from: Character, to: Character)]
  /// Whether ⌘ shortcuts move too. The bundled tables leave them alone: ⌘ shortcuts follow the layout as in Chrome (⌘ +
  /// a number-row key is its digit, ⌘[ is wherever the layout types "["). A `custom.json` table moves every shortcut.
  public let movesCommandShortcuts: Bool

  public init(layoutKeys: String, map: [(from: Character, to: Character)], movesCommandShortcuts: Bool = true) {
    self.layoutKeys = layoutKeys
    self.map = map
    self.movesCommandShortcuts = movesCommandShortcuts
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.layoutKeys == rhs.layoutKeys && lhs.movesCommandShortcuts == rhs.movesCommandShortcuts
      && lhs.map.elementsEqual(rhs.map) { $0.from == $1.from && $0.to == $1.to }
  }

  public func applies(toLayoutID layoutID: String) -> Bool {
    layoutKeys.split(separator: ",").contains { layoutID.lowercased().contains($0) }
  }

  public func convert(_ key: ShortcutKey) -> ShortcutKey {
    guard let conversion = map.first(where: { $0.from == key.character }) else { return key }
    return ShortcutKey(conversion.to)
  }

  /// The shortcut on this layout (its dispatch flags kept).
  public func convert(_ shortcut: Shortcut) -> Shortcut {
    guard movesCommandShortcuts || !shortcut.modifiers.contains(.command) else { return shortcut }
    let converted = convert(shortcut.key)
    guard converted != shortcut.key else { return shortcut }
    return Shortcut(converted, shortcut.modifiers, layerBehind: shortcut.layerBehind, reserved: shortcut.reserved)
  }
}

public enum KeyboardLayouts {
  public static let bundled: [KeyboardLayoutTable] = [
    // Single keys and ⌥ / ⇧ shortcuts only (`movesCommandShortcuts`). The digits stay: a digit-row key whose digit
    // needs ⇧ is that digit (`ShortcutKeyCharacters.digit`), on every AZERTY (French PC's 6 and 8 type - and _).
    KeyboardLayoutTable(layoutKeys: "french,belgian,azerty", map: [("/", ":"), ("[", "("), ("]", ")")], movesCommandShortcuts: false),
    KeyboardLayoutTable(layoutKeys: "german,austria,qwertz", map: [("[", "5"), ("]", "6"), ("/", "7")], movesCommandShortcuts: false),
    KeyboardLayoutTable(layoutKeys: "swedish,norwegian,danish,finnish,icelandic", map: [("[", "5"), ("]", "6"), ("/", "7")],
                        movesCommandShortcuts: false),
    KeyboardLayoutTable(layoutKeys: "portuguese", map: [("/", "7"), ("[", "8"), ("]", "9")], movesCommandShortcuts: false),
  ]

  /// Parses a `custom.json` table file.
  public static func parseCustom(_ data: Data) -> [KeyboardLayoutTable] {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] else { return [] }
    return object.keys.sorted().compactMap { keys in
      let pairs: [(from: Character, to: Character)] = object[keys]!.compactMap { from, to in
        guard let f = from.first, let t = to.first else { return nil }
        return (f, t)
      }.sorted { String($0.from) < String($1.from) }
      return KeyboardLayoutTable(layoutKeys: keys, map: pairs)
    }
  }

  /// The first table matching the layout id; a table keyed `always` overrides.
  /// `nil` → no table applies (shortcuts follow the layout's characters).
  public static func table(forLayoutID layoutID: String?, custom: [KeyboardLayoutTable] = []) -> KeyboardLayoutTable? {
    let tables = custom + bundled
    var selected: KeyboardLayoutTable?
    if let layoutID = layoutID?.lowercased() {
      selected = tables.first { $0.layoutKeys != "always" && $0.applies(toLayoutID: layoutID) }
    }
    if let always = tables.first(where: { $0.layoutKeys == "always" }) { selected = always }
    if let selected, selected.map.isEmpty { return nil }
    return selected
  }
}

/// ANSI (US/ABC) virtual key code → unshifted base character. Bundled so matching works (and is testable) without
/// `UCKeyTranslate`, and as the fallback when the ABC input source is unavailable.
public enum USKeyLayout {
  public static let characters: [UInt16: Character] = [
    0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v", 11: "b", 12: "q", 13: "w", 14: "e", 15: "r",
    16: "y", 17: "t", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
    30: "]", 31: "o", 32: "u", 33: "[", 34: "i", 35: "p", 36: "\r", 37: "l", 38: "j", 39: "'", 40: "k", 41: ";", 42: "\\", 43: ",",
    44: "/", 45: "n", 46: "m", 47: ".", 48: "\t", 49: " ", 50: "`", 51: "\u{08}", 53: "\u{1B}",
    // Keypad
    65: ".", 67: "*", 69: "+", 71: "\u{1B}", 75: "/", 76: "\u{03}", 78: "-", 81: "=", 82: "0", 83: "1", 84: "2", 85: "3", 86: "4",
    87: "5", 88: "6", 89: "7", 91: "8", 92: "9",
    // Navigation keys: the control characters UCKeyTranslate returns.
    115: "\u{01}", 116: "\u{0B}", 117: "\u{7F}", 119: "\u{04}", 121: "\u{0C}",
    123: "\u{1C}", 124: "\u{1D}", 125: "\u{1F}", 126: "\u{1E}",
  ]

  /// The characters the US layout types without ⇧ or ⌥ (`KeyTranslating.types`).
  public static let typed: Set<Character> = Set(KeyboardLayoutCharacters.mainBlockKeyCodes.compactMap { characters[$0] })

  /// Inverse lookup for synthesising events in tests (`"d"` → 2).
  public static func keyCode(for character: Character) -> UInt16? {
    characters.filter { $0.value == character }.map(\.key).min()
  }

  /// `NSEvent.characters` for special keys (function-key characters).
  public static func eventCharacters(forKeyCode keyCode: UInt16) -> String? {
    switch keyCode {
    case 123: return "\u{F702}"
    case 124: return "\u{F703}"
    case 125: return "\u{F701}"
    case 126: return "\u{F700}"
    case 116: return "\u{F72C}"
    case 121: return "\u{F72D}"
    case 115: return "\u{F729}"
    case 119: return "\u{F72B}"
    default: return characters[keyCode].map { String($0) }
    }
  }
}
