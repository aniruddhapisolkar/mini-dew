import Foundation

/// Sentences that tell the person what to press: each takes the command's keys as hints show them right now
/// (`ShortcutStore.glyphs(for:)`: the mapping, their remaps, single keys off, the keyboard layout) and leaves the keys
/// out when the command has none, rather than naming a key that does nothing.
public enum ShortcutSentences {
  /// Empty Quick's line in the sidebar. `keys`: Go to Quick's.
  public static func quickEmpty(keys: String?) -> String {
    guard let keys else { return "Pages that don't have a home yet. Drop one here." }
    return "Pages that don't have a home yet. Press \(keys), or drop one here."
  }

  /// History by name, with its keys when it has some: "History (⌘Y)". `keys`: History's (`lazySearchHistory`).
  public static func history(keys: String?) -> String {
    keys.map { "History (\($0))" } ?? "History"
  }

  /// Shelves with nothing on them, and Unsorted when it's empty. `keys`: Save page's (`ShortcutStore.saveGlyphs`).
  public static func shelvesEmpty(keys: String?) -> String {
    keys.map { "Press \($0) on a page to keep it here." } ?? "Save a page to keep it here."
  }

  /// An empty shelf: saving a page again picks its shelf. `keys`: Save page's.
  public static func shelfEmpty(keys: String?) -> String {
    keys.map { "No pages yet. Press \($0) twice on a page to put it here." } ?? "No pages yet. Save a page, then pick this folder."
  }

  /// Bookmarks in Lazy Search with nothing saved, under "Nothing saved here yet". `keys`: Save page's.
  public static func bookmarksEmpty(keys: String?) -> String {
    keys.map { "– press \($0) on a page to keep it" } ?? "– save a page to keep it"
  }

  /// A setup tip: the keys to the workspace above and below; nil when neither command has any.
  public static func workspaceSteps(above: String?, below: String?) -> String? {
    switch (above, below) {
    case let (above?, below?): return "\(above) and \(below) go to the workspace above or below."
    case let (above?, nil): return "\(above) goes to the workspace above."
    case let (nil, below?): return "\(below) goes to the workspace below."
    case (nil, nil): return nil
    }
  }

  /// The zoom suggestion's line: a page's zoom stays on this Mac. `zoomIn` / `zoomOut`: Zoom in's and Zoom out's keys.
  public static func zoomStaysHere(zoomIn: String?, zoomOut: String?) -> String {
    switch (zoomIn, zoomOut) {
    case let (zoomIn?, zoomOut?): return "\(zoomIn) and \(zoomOut) only zoom it here"
    case let (keys?, nil), let (nil, keys?): return "\(keys) only zooms it here"
    case (nil, nil): return "Zooming only changes it here"
    }
  }
}
