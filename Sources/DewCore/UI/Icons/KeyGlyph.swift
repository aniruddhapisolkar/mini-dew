import Foundation

/// What a key cap draws for a shortcut token, in one place for every key cap in the app: the standard key icons, never
/// a name like arrow.right. Tokens come spelled many ways: as the app saves them (`arrow.right`, `pageDown`, `escape`,
/// `delete`), as `KeyEquivalent` characters (`\u{F703}`, `\r`), or as the glyph itself (`→`, `⌘`). Each comes back as
/// the name every key cap draws from:
///
/// - an SF Symbol name for a key with an icon: `command`, `shift`, `arrow.right` (a right arrow, never a chevron),
///   `return`, `delete.left`, `delete.right`, `globe`, and for page up/down, home, end and clear the nearest SF Symbols
///   (`arrow.up.to.line`, `arrow.down.to.line`, `arrow.up.left`, `arrow.down.right`, `clear`): Unicode's ⇞ ⇟ ↖ ↘ ⌧
///   set in the text font don't match the icons beside them;
/// - the character itself for a key that types one, `<` and `>` too (never a chevron);
/// - a word for the keys a Mac keyboard labels with one: `space`, `tab`, `esc`.
public enum KeyGlyph {
  /// Keys a key cap writes as a word, set in the letters' font.
  public static let words: Set<String> = ["space", "tab", "esc"]

  /// The name a key cap draws `token` as: an SF Symbol name, one of `words`, or a single character.
  public static func symbol(for token: String) -> String {
    switch token {
    case "command", "⌘": return "command"
    case "option", "⌥": return "option"
    case "control", "⌃": return "control"
    case "shift", "⇧": return "shift"
    case "function": return "globe"
    case " ", "space": return "space"
    case "\t", "tab": return "tab"
    case "\u{1B}", "escape", "esc": return "esc"
    case "\r", "return": return "return"
    case "\u{7F}", "delete": return "delete.left"
    case "\u{F728}", "deleteForward": return "delete.right"
    case "\u{F703}", "arrow.right", "→": return "arrow.right"
    case "\u{F702}", "arrow.left", "←": return "arrow.left"
    case "\u{F700}", "arrow.up", "↑": return "arrow.up"
    case "\u{F701}", "arrow.down", "↓": return "arrow.down"
    case "\u{F72C}", "pageUp": return "arrow.up.to.line"
    case "\u{F72D}", "pageDown": return "arrow.down.to.line"
    case "\u{F729}", "home": return "arrow.up.left"
    case "\u{F72B}", "end": return "arrow.down.right"
    case "\u{F739}", "clear": return "clear"
    case "+": return "plus"
    case "-": return "minus"
    case "?": return "questionmark"
    case "!": return "exclamationmark"
    case "$": return "dollarsign"
    case "@": return "at"
    case "click": return "cursorarrow.rays"
    default: return token.count == 1 ? token : token.lowercased()
    }
  }

  /// SF Symbol names `symbol(for:)` returns; anything else is a word or a character, drawn as text.
  public static let symbolNames: Set<String> = [
    "command", "option", "control", "shift", "globe", "return", "delete.left", "delete.right",
    "arrow.right", "arrow.left", "arrow.up", "arrow.down", "arrow.up.to.line", "arrow.down.to.line", "arrow.up.left",
    "arrow.down.right", "clear",
    "plus", "minus", "questionmark", "exclamationmark", "dollarsign", "at", "cursorarrow.rays",
  ]

  /// A key as a key cap with its own glyph draws it: an SF Symbol, or text (a word, or the upper-cased character).
  /// A token no table knows is written as itself, never as an empty image.
  public enum Face: Equatable, Sendable { case symbol(String), text(String) }

  public static func face(for token: String) -> Face {
    let symbol = symbol(for: token)
    if symbolNames.contains(symbol) { return .symbol(symbol) }
    return .text(symbol.count == 1 ? symbol.uppercased() : symbol)
  }
}
