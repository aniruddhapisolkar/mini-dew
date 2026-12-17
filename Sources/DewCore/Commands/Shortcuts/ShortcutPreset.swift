import Foundation

/// "Set up my shortcuts like Arc": another browser's keys (`BrowserShortcutTable`) on Dew's commands, as one change the
/// person accepts on one card and undoes with one Undo. Starts from the table's style; the person's own shortcuts stay,
/// except a key the browser needs, which moves to the browser's command.
public struct ShortcutPresetPlan: Codable, Equatable, Sendable {
  /// One key the browser puts on a Dew command: a line on the card.
  public struct Key: Codable, Equatable, Sendable {
    /// As `DewKeys` writes them ("cmd+d"), and as the person reads them on their layout ("⌘D").
    public var keys: String
    public var glyphs: String
    public var command: String
    public var title: String
    /// The command that had these keys before, which loses them.
    public var from: String?
    public var fromTitle: String?
  }

  /// One command's saved keys (`CommandSettings.remappedCommands`) before and after, as `DewKeys` writes them: nil is
  /// its style's own keys.
  public struct Remap: Codable, Equatable, Sendable {
    public var command: String
    public var title: String
    public var before: [String]?
    public var after: [String]?
    /// Applying it marks the keys as saved by this Dew (`CommandSettings.keysSavedSinceAnywhere`), which they weren't:
    /// Undo takes the mark off again, so an older Dew's keys read as they did.
    public var marks = false
  }

  /// The style and what goes with it (`CommandSettings.switchMappingMode`).
  public struct Style: Codable, Equatable, Sendable {
    public var mode: ShortcutMappingMode
    public var singleKeys: Bool
    public var clashes: ShortcutModePreference

    init(_ settings: CommandSettings) {
      mode = settings.shortcutMappingMode; singleKeys = settings.enableSingleKeyShortcuts; clashes = settings.shortcutPreference
    }

    func write(to settings: inout CommandSettings) {
      settings.shortcutMappingMode = mode; settings.enableSingleKeyShortcuts = singleKeys; settings.shortcutPreference = clashes
    }
  }

  public var browser: String
  public var name: String
  public var styleBefore: Style
  public var styleAfter: Style
  public var keys: [Key]
  public var remaps: [Remap]
  /// Keys only the person sets (commands that delete or clear: `HelpShortcutRules.commandAllowed`), as "Clear unpinned
  /// tabs (⇧⌘K)".
  public var yours: [String]
  /// Keys Dew won't use, with why ("F12 on its own is macOS's").
  public var refused: [String]

  public var changesStyle: Bool { styleBefore.mode != styleAfter.mode }
  /// Nothing to change: Dew's keys already match.
  public var isEmpty: Bool { styleBefore == styleAfter && remaps.isEmpty }

  /// The card's title.
  public var title: String { "Set up shortcuts like \(name)?" }

  /// What changes (or changed), and what's the person's to set.
  public func text(applied: Bool) -> String {
    var lines: [String] = []
    if isEmpty {
      lines.append("Dew's shortcuts already match \(name)'s. Nothing was changed.")
    } else {
      lines.append(applied ? "Set up like \(name):" : "Like \(name):")
      if changesStyle { lines.append("Shortcut style: \(styleBefore.mode.title) → \(styleAfter.mode.title)") }
      for key in keys {
        lines.append("\(key.glyphs) (\(key.keys)) → \(key.title)" + (key.fromTitle.map { ", taken from \($0)" } ?? ""))
      }
    }
    if !yours.isEmpty { lines.append("Only the person sets these, in Settings › Shortcuts: \(yours.joined(separator: ", ")).") }
    if !refused.isEmpty { lines.append("Dew won't use: \(refused.joined(separator: "; ")).") }
    return lines.joined(separator: "\n")
  }
}

/// A preset as Help's undo list keeps it: the plan that was applied.
public struct ShortcutPresetChange: Codable, Equatable, Sendable {
  public var plan: ShortcutPresetPlan

  public init(plan: ShortcutPresetPlan) { self.plan = plan }

  /// "Shortcuts like Arc: Classic, 6 keys".
  public var line: String {
    var parts: [String] = []
    if plan.changesStyle { parts.append(plan.styleAfter.mode.title) }
    if !plan.keys.isEmpty { parts.append(plan.keys.count == 1 ? "1 key" : "\(plan.keys.count) keys") }
    return "Shortcuts like \(plan.name)" + (parts.isEmpty ? "" : ": " + parts.joined(separator: ", "))
  }

  /// Every key, for "undo that".
  public var fullLine: String {
    var parts: [String] = []
    if plan.changesStyle { parts.append("Shortcut style: \(plan.styleBefore.mode.name) → \(plan.styleAfter.mode.name)") }
    parts += plan.keys.map { "\($0.keys) → \($0.title)" + ($0.fromTitle.map { " (was \($0)'s)" } ?? "") }
    return "Shortcuts like \(plan.name): " + parts.joined(separator: "; ")
  }
}

@MainActor
public enum ShortcutPreset {
  /// What `table` would change now: the style, then each key on its command, worked out on a copy of the person's
  /// shortcuts so nothing changes.
  public static func plan(_ table: BrowserShortcutTable, env: CommandEnvironment) -> ShortcutPresetPlan {
    let store = env.shortcuts
    let now = env.settings.settings
    var start = now
    start.switchMappingMode(to: table.style)
    let copy = ShortcutStore(settings: CommandSettingsStore(persistence: InMemorySettingsPersistence(start)),
                             remappableOrder: store.remappableOrder, layoutID: store.layoutID)
    copy.customLayoutTables = store.customLayoutTables
    copy.extraRemappableOrder = store.extraRemappableOrder
    // The places "Favorite rows" holds: a key the person saved on Go to favorite 8 is theirs there too.
    copy.favoritePlaces = store.favoritePlaces
    let singleKeysOff = start.shortcutMappingMode == .classic && !start.enableSingleKeyShortcuts
    func title(_ id: CommandID) -> String { env.commandTitle(for: id) ?? id.rawValue }

    var keys: [ShortcutPresetPlan.Key] = []
    var yours: [String] = [], refused: [String] = []
    // The browser's keys per command, in its order: they go first in the command's list, so they're what its hints show.
    var given: [CommandID: [Shortcut]] = [:]
    var touched: [CommandID] = []
    func touch(_ id: CommandID) { if !touched.contains(id) { touched.append(id) } }

    // Keys an older Dew saved for these commands are read through rules that look at other commands' keys (New Window's
    // ⌥⌘N reads as ⌘N while Search from anywhere keeps ⌥⌘N; Lazy Search's list gets ⌘J, or ⌘J for ⇧⌘T, while no other
    // command has ⌘J). Saved again first, as they read now and marked as this Dew's, so moving a key below can't change
    // how they read: an older Dew's, or any whose reading isn't its list. All read before any is saved: saving one
    // changes how the others read.
    func plain(_ list: [Shortcut]) -> [Shortcut] { list.map { Shortcut($0.key, $0.modifiers) } }
    let older = ShortcutStore.keysSavedSinceAnywhereIDs.filter { id in
      guard let saved = start.remappedCommands[id.rawValue] else { return false }
      return !start.keysSavedSinceAnywhere.contains(id.rawValue) || plain(copy.shortcuts(for: id)) != plain(saved)
    }.sorted { $0.rawValue < $1.rawValue }
    for (id, reads) in older.map({ ($0, copy.shortcuts(for: $0)) }) {
      copy.setShortcuts(reads, for: id)
      touch(id)
    }

    for row in table.rows {
      let shortcuts = row.keys.compactMap(DewKeys.parse)
      let glyphs = shortcuts.map { store.glyphs(for: $0) }.joined(separator: ", ")
      guard case .command(let id) = row.match else { continue }
      guard HelpShortcutRules.commandAllowed(id) else { yours.append("\(row.action) (\(glyphs))"); continue }
      guard copy.remappableIDs.contains(id), env.row(id)?.fixedShortcut == nil else {
        refused.append("\(row.action) (\(glyphs)): \(title(id))'s shortcut is fixed")
        continue
      }
      for shortcut in shortcuts {
        let shown = store.glyphs(for: shortcut)
        if let problem = HelpShortcutRules.problem(shortcut, glyphs: shown, singleKeysOff: singleKeysOff) ?? copy.refusal(shortcut, for: id) {
          refused.append("\(row.action) (\(shown)): \(problem)")
          continue
        }
        if copy.shortcuts(for: id).contains(shortcut) { continue }
        var from: CommandID?
        for other in copy.standardMapping.ids where other != id && !DefaultShortcuts.popupOnly.contains(other)
          && copy.shortcuts(for: other).contains(shortcut) {
          copy.setShortcuts(copy.shortcuts(for: other).filter { $0 != shortcut }, for: other)
          touch(other)
          if from == nil { from = other }
        }
        given[id, default: []].append(shortcut)
        let first = given[id] ?? []
        copy.setShortcuts(first + copy.shortcuts(for: id).filter { !first.contains($0) }, for: id)
        touch(id)
        keys.append(.init(keys: shortcut.dewDescription, glyphs: shown, command: id.rawValue, title: title(id),
                          from: from?.rawValue, fromTitle: from.map(title)))
      }
    }

    var remaps: [ShortcutPresetPlan.Remap] = []
    for id in touched {
      let before = now.remappedCommands[id.rawValue]?.map(\.dewDescription)
      var after = copy.settings.settings.remappedCommands[id.rawValue]
      // A command back on its style's own keys is saved as that (no remap), as Settings › Shortcuts saves it.
      if let list = after, list == (copy.defaultStandardMapping[id] ?? []) { after = nil }
      let written = after?.map(\.dewDescription)
      guard written != before else { continue }
      let marks = written != nil && ShortcutStore.keysSavedSinceAnywhereIDs.contains(id) && !now.keysSavedSinceAnywhere.contains(id.rawValue)
      remaps.append(.init(command: id.rawValue, title: title(id), before: before, after: written, marks: marks))
    }
    // With no key to move and the same style, nothing reads differently: an older Dew's keys are left as they are.
    if keys.isEmpty, start.shortcutMappingMode == now.shortcutMappingMode { remaps = [] }
    return ShortcutPresetPlan(browser: table.id, name: table.name, styleBefore: .init(now), styleAfter: .init(start),
                              keys: keys, remaps: remaps, yours: yours, refused: refused)
  }

  /// Applies `plan` in one write: the style, then each command's keys.
  public static func apply(_ plan: ShortcutPresetPlan, env: CommandEnvironment) {
    var next = env.settings.settings
    next.switchMappingMode(to: plan.styleAfter.mode)
    for remap in plan.remaps { write(remap.after, for: remap.command, in: &next) }
    env.settings.settings = next
    env.shortcuts.rebuild()
  }

  /// Undo: each command's keys and the style come back where they're still what the preset set; ones the person changed
  /// since stay theirs. Returns those (their titles, "Shortcut style"), empty when everything is back.
  @discardableResult
  public static func undo(_ change: ShortcutPresetChange, env: CommandEnvironment) -> [String] {
    let plan = change.plan
    var next = env.settings.settings
    var stuck: [String] = []
    for remap in plan.remaps.reversed() {
      let now = next.remappedCommands[remap.command]?.map(\.dewDescription)
      if now == remap.after {
        write(remap.before, for: remap.command, in: &next, mark: false)
        if remap.marks { next.keysSavedSinceAnywhere.remove(remap.command) }
      } else if now != remap.before {
        stuck.append(remap.title)
      }
    }
    let style = ShortcutPresetPlan.Style(next)
    if style == plan.styleAfter { plan.styleBefore.write(to: &next) } else if style != plan.styleBefore { stuck.append("Shortcut style") }
    env.settings.settings = next
    env.shortcuts.rebuild()
    return stuck.reversed()
  }

  private static func write(_ keys: [String]?, for command: String, in settings: inout CommandSettings, mark: Bool = true) {
    if let keys {
      settings.remappedCommands[command] = keys.compactMap(DewKeys.parse)
      // As `ShortcutStore.persistRemap`: keys this Dew saves read as saved (Reopen closed page's ⇧⌘T stays its own).
      if mark, ShortcutStore.keysSavedSinceAnywhereIDs.contains(CommandID(command)) { settings.keysSavedSinceAnywhere.insert(command) }
    } else {
      settings.remappedCommands.removeValue(forKey: command)
    }
  }
}

@MainActor
public extension BrowserShortcutTable {
  /// The whole table as Dew Agent reads it, for "what's Arc's key for pinning?" or "what does ⌘D do in Safari?". Each
  /// row: the browser's words, its keys, and the Dew command that does the same job with this person's keys for it now:
  /// only keys that work (as Help's catalog says them, `hintShortcut`: not a single key while those are off, nor one
  /// that's off while a page has the keyboard). Only what the table has: the last line tells Dew Agent to say so for
  /// anything else. `asked` is the name the person used: Brave, Edge and Helium get Chrome's table, and the answer says
  /// it's Chrome's.
  func lookup(asked: String, env: CommandEnvironment) -> String {
    let store = env.shortcuts
    // The browser's keys as it lists them (a US keyboard), not moved by Dew's own layout table (`keycap`: German ⌃⇧] is
    // Dew's ⌃⇧6), which says where Dew puts its keys, not where another browser does.
    func glyphs(_ keys: [String]) -> String {
      keys.map { DewKeys.parse($0)?.glyphDescription ?? $0 }.joined(separator: " or ")
    }
    let wanted = asked.trimmingCharacters(in: .whitespacesAndNewlines)
    var lines: [String] = []
    if !wanted.isEmpty, !wanted.lowercased().contains(name.lowercased()), wanted.lowercased() != id {
      lines.append("Dew doesn't know \(wanted)'s own keys: these are \(name)'s, used for \(wanted). Say they're \(name)'s.")
    }
    func describe(_ source: Source) -> String {
      let kind: String = switch source.kind {
      case .list: ""
      case .menus: "\(name)'s own menus, "
      case .releaseNotes: "a dated release note, which a later release may have changed, "
      }
      return "\(source.title) (\(kind)\(source.url), read \(source.checked))"
    }
    let cited = sources.count > 1
    if cited {
      lines.append("\(name)'s keyboard shortcuts on macOS, each from the source in brackets:")
      lines += sources.enumerated().map { "[\($0.offset + 1)] " + describe($0.element) }
    } else if let only = sources.first {
      lines.append("\(name)'s keyboard shortcuts on macOS, from \(describe(only)):")
    }
    lines.append("Each line: \(name)'s words for it: its keys as \(name) lists them (a US keyboard) → the Dew command that "
      + "does the same job, and this person's keys for it.")
    for row in rows {
      let dew: String
      switch row.match {
      case .command(let command):
        let title = env.commandTitle(for: command) ?? command.rawValue
        let own = env.row(command)?.fixedShortcut.map { [$0] }
          ?? store.workingShortcuts(for: command)
        let browsers = Set(row.keys.compactMap(DewKeys.parse))
        // A single key says so, as Help's catalog does: "L" alone reads as a key missing its ⌘.
        func shown(_ shortcut: Shortcut) -> String {
          store.glyphs(for: shortcut) + (HelpCatalog.singleKey(shortcut).map { ", \($0)" } ?? "")
        }
        let here = own.isEmpty ? "no shortcut here"
          : "here " + own.map(shown).joined(separator: " or ") + (own.contains(where: browsers.contains) ? " (the same)" : "")
        // A command only the person gives keys (`HelpShortcutRules.commandAllowed`: clearing, deleting) says so, as the
        // preset's card does, so Dew Agent doesn't offer a card it can't put up.
        let yours = HelpShortcutRules.commandAllowed(command) ? "" : "; you can't give it keys or offer to: only the person can, in Settings › Shortcuts"
        dew = "\(title), \(here)\(yours)"
      case .none: dew = "not in Dew"
      case .builtIn: dew = "macOS's own, the same in Dew"
      }
      lines.append("- \(row.action): \(glyphs(row.keys)) → \(dew)" + (cited ? " [\(row.source + 1)]" : ""))
    }
    lines.append("That's every key Dew knows of \(name)'s. Asked about anything else \(name) does, or a key not here, say "
      + "plainly that you don't know it (\"I don't know \(name)'s shortcut for that\", \"I don't know what that key does "
      + "in \(name)\"); never name a key from memory, and never mention a table, list or rows.")
    return lines.joined(separator: "\n")
  }
}
