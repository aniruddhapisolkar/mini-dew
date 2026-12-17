import Foundation

public extension IconSpec {
  /// URL of the remote image this icon shows, if any.
  var imageURL: URL? {
    switch self {
    case .favicon(let page, _): return FaviconURL.forPage(page)
    case .image(let url, _): return url
    default: return nil
    }
  }
}

/// Rules for a string icon, plus the design-system catalog's custom symbols by name (`DewSymbol`: the
/// incognito workspace's icon).
public enum IconTextKind: Equatable {
  case emoji(String)
  case symbol(String)
  case custom(DewSymbol)

  public static func classify(_ icon: String) -> IconTextKind {
    if isSingleEmoji(icon) { return .emoji(icon) }
    if Workspace.isIncognitoIcon(icon) { return .custom(.incognito) }
    if let custom = DewSymbol(rawValue: icon) { return .custom(custom) }
    if icon.count == 1, let c = icon.first, c.isLetter || c.isNumber { return .symbol("\(icon.lowercased()).circle.fill") }
    if IconText.isSFSymbol(icon) { return .symbol(icon) }
    return .symbol("circle.dashed")
  }

  public static func isSingleEmoji(_ s: String) -> Bool { s.isSingleEmoji }
}
