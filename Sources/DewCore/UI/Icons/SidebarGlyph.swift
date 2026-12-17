import AppKit

/// Resolves an icon string: a single emoji renders as text, a single letter/digit becomes
/// `<x>.circle.fill`, a valid SF Symbol name renders as the symbol, anything else falls back to `circle.dashed`. A custom
/// symbol of the design-system catalog (`DewSymbol`: the incognito workspace's hat and glasses) renders as that symbol,
/// and the Dew mark (`DewMark.symbol`, Dew Agent's icon: the Agent hub's) as the mark.
public enum SidebarGlyph: Equatable {
  case emoji(String)
  case symbol(String)
  case custom(DewSymbol)
  case mark

  public static func resolve(_ icon: String) -> SidebarGlyph {
    if icon.isSingleEmoji { return .emoji(icon) }
    if Workspace.isIncognitoIcon(icon) { return .custom(.incognito) }
    if DewMark.drawsMark(icon) { return .mark }
    if let custom = DewSymbol(rawValue: icon) { return .custom(custom) }
    if icon.count == 1, let c = icon.first, c.isLetter || c.isNumber { return .symbol("\(c.lowercased()).circle.fill") }
    if !icon.isEmpty, NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil { return .symbol(icon) }
    return .symbol("circle.dashed")
  }

  public var isSymbol: Bool {
    switch self {
    case .symbol, .custom, .mark: return true
    case .emoji: return false
    }
  }
}
