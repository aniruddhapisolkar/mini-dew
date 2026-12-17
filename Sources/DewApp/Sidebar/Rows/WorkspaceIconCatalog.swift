import AppKit
import DewCore

// The workspace icon picker's emoji catalog and custom-icon store.

extension AppState {
  /// A custom workspace icon: the image is copied into this launch's data folder, the open account's
  /// (`WorkspaceIconFiles`).
  func storeWorkspaceIcon(from url: URL, for workspace: Workspace) {
    let dir = WorkspaceIconFiles.directory(in: dataDirectory)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // A name of its own each time: the icon cache keeps an image by its URL, so a new picture saved under the last one's
    // name kept showing the last one until a relaunch.
    let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension
    let dest = dir.appendingPathComponent("\(workspace.id.uuidString)-\(UUID().uuidString.prefix(8)).\(ext)")
    guard (try? FileManager.default.copyItem(at: url, to: dest)) != nil else { return }
    let previous = workspace.iconURL
    actions.editWorkspace(workspace, iconURL: .some(dest))
    // The last picture this workspace saved here goes (not a file it was pointed at elsewhere).
    if let previous, previous.isFileURL, previous != dest,
       previous.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path,
       previous.lastPathComponent.hasPrefix(workspace.id.uuidString) {
      try? FileManager.default.removeItem(at: previous)
    }
  }
}

/// Emoji data (bundled `SidebarEmojis.tsv`, made by `scripts/generate-sidebar-emojis.py` from Unicode's emoji list and
/// CLDR's English names and keywords; read and searched by `EmojiSearch`) + a Favorites row.
enum EmojiCatalog {
  struct Section { let title: String; let items: [String] }
  static let favorites = ["🐵", "💼", "📖", "💻", "💬", "📆", "🧬", "❤️", "✉️", "🧭", "🦄", "🎲", "📈", "✅", "📝", "👀", "🥑", "🧠", "🚀", "😇"]
  static let groupNames = ["Smileys & Emotion", "People & Body", "Component", "Animals & Nature", "Food & Drink",
                           "Travel & Places", "Activities", "Objects", "Symbols", "Flags"]
  nonisolated(unsafe) private static var cache: [EmojiSearch.Row]?

  static var all: [EmojiSearch.Row] {
    if let cache { return cache }
    guard let url = Bundle.main.url(forResource: "SidebarEmojis", withExtension: "tsv"),
          let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    let rows = EmojiSearch.rows(tsv: text)
    cache = rows
    return rows
  }

  /// Every emoji of `sections(matching:)` in one list, each once (the Favorites lead and aren't repeated in their groups).
  static func uniqueItems(matching query: String) -> [String] {
    var seen = Set<String>()
    return sections(matching: query).flatMap(\.items).filter { seen.insert($0).inserted }
  }

  static func sections(matching query: String) -> [Section] {
    if !query.trimmingCharacters(in: .whitespaces).isEmpty {
      return [Section(title: "Results", items: EmojiSearch.search(all, query: query).map(\.emoji))]
    }
    var out = [Section(title: "Suggested", items: favorites)]
    let grouped = Dictionary(grouping: all, by: \.group)
    for (i, name) in groupNames.enumerated() where i != 2 {
      if let items = grouped[i] { out.append(Section(title: name, items: items.map(\.emoji))) }
    }
    return out
  }
}

