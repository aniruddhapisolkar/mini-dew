import Foundation

/// Command-bar category. Case order = section order in the palette and the cheat sheet
/// (Yours first).
public enum CommandCategory: String, CaseIterable, Hashable, Sendable {
  /// The person's own commands (command tweaks), shown as "Your commands": first, so they
  /// lead ⌘K's list and the cheat sheet; no section when there are none.
  case yours
  case workspaces, pages, customization, webNavigation, lazySearch, navigation, splitScreen, miniWindow, extensions
  case shelves, advanced
  /// Developer mode's tools (`DeveloperMode`): only while it's on, after Advanced.
  case developer
  case help, migration, passwordsCredentials, settingsPrivacy
  case webAppActions

  public var sectionTitle: String {
    switch self {
    case .workspaces: return "Workspaces"
    case .pages: return "Page"
    case .customization: return "Customization"
    case .webNavigation: return "Web Navigation"
    case .lazySearch: return "Lazy Search"
    case .splitScreen: return "Side Page & Sidebar"
    case .navigation: return "Navigation"
    case .extensions: return "Extensions"
    case .shelves: return "Bookmarks"
    case .advanced: return "Advanced"
    case .help: return "Help"
    case .migration: return "Migration"
    case .passwordsCredentials: return "Password Manager"
    case .settingsPrivacy: return "Settings & Privacy"
    case .webAppActions: return "Quick Actions"
    case .miniWindow: return "Mini-window"
    case .yours: return "Your commands"
    case .developer: return "Developer"
    }
  }

  /// `items` in sections, in case order: only the categories that have some (an empty Yours has no section).
  public static func sections<T>(_ items: [T], by category: (T) -> CommandCategory) -> [(CommandCategory, [T])] {
    let grouped = Dictionary(grouping: items, by: category)
    return allCases.compactMap { c in grouped[c].map { (c, $0) } }
  }
}

/// Command-bar ranking priority (`critical=4, high=3, medium=2, low=1`).
public enum CommandPriority: Int, Comparable, Sendable {
  case critical = 4, high = 3, medium = 2, low = 1
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Icon description used by command rows, lazy-search options and modal rows.
public enum IconSpec: Hashable, Sendable {
  /// SF Symbol name, single emoji or single letter/number (resolved by `IconTextKind`'s rules).
  case symbol(String)
  /// Custom asset symbol (e.g. `dew.sparkle.filled`).
  case custom(String)
  /// A bundled image asset (the known password managers' / ad blockers' logos).
  case asset(String)
  /// Favicon of a page (resolved with `FaviconURL.forPage`), falling back to an SF symbol.
  case favicon(page: URL, fallback: String)
  /// A remote image (favicon URL, extension icon…), falling back to an SF symbol.
  case image(URL, fallback: String)
  /// One of Dew's own workspaces (Agent hub, Junk drawer): its tile's glyph at rest, so a list of
  /// workspaces shows the same icon as the sidebar, not the workspace's stored symbol (the Dew mark on Agents). By
  /// its `SpecialWorkspaceGlyph` raw value: that type is SwiftUI-side, which the AppKit app's core leaves out.
  case workspaceGlyph(String)
  /// A symbol drawn for the person (`DrawnSymbol`), by its id (lowercase UUID text): drawn as SF Symbols are, at the
  /// context's size and weight (`SymbolImages.drawn`). One not here (not synced yet) draws nothing; the caller shows
  /// its own icon instead.
  case drawn(String)

  public var name: String {
    switch self {
    case .symbol(let s), .custom(let s), .asset(let s): return s
    case .favicon(let url, _), .image(let url, _): return url.absoluteString
    case .workspaceGlyph(let glyph): return glyph
    case .drawn(let id): return "custom:\(id)"
    }
  }

  /// Symbol-like icons are drawn as glyphs (no corner radius), images get radius 3.
  public var isIconLike: Bool {
    switch self {
    case .symbol, .custom, .workspaceGlyph, .drawn: return true
    case .favicon, .image, .asset: return false
    }
  }
}
