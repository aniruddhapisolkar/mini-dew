import Foundation

// Preferences › Shortcuts' names for a clash, for its page (ShortcutsPreferences.swift).

extension CommandEnvironment {
  /// Every command's name for a clash on Preferences › Shortcuts: its row's title, or for a command with keys and no
  /// row, `Commands.shortcutOnlyName`.
  public func shortcutNames(_ paletteCommands: [PaletteCommand]) -> [CommandID: String] {
    var names = Dictionary(paletteCommands.map { ($0.id, $0.row.title) }, uniquingKeysWith: { first, _ in first })
    for id in registry.ids where names[id] == nil {
      if let name = Commands.shortcutOnlyName(id, rowTitles: names) { names[id] = name }
    }
    return names
  }
}
