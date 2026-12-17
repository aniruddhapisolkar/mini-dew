import Foundation

/// Help's word and value helpers, which Lazy Search, shortcuts and `dew settings` use too. Dew Agent's catalog built from
/// them is the private side's (docs/public-repo.md).
public enum HelpCatalog {
  /// Words too common to rank by, and what an apostrophe leaves that's longer than a letter ("it'll", "they're",
  /// "I've"; `words` drops the one-letter ones).
  static let stopWords: Set<String> = ["a", "an", "the", "to", "of", "in", "on", "for", "and", "or", "is", "it", "i", "my", "me", "how",
                                       "do", "does", "can", "what", "where", "when", "with", "this", "that", "dew", "make", "get", "be",
                                       "ll", "re", "ve"]

  /// One-letter words don't count (a digit does): "what's" splits into "what" and "s", and that "s" would match
  /// "Chrome's" and "page's".
  static func words(_ text: String) -> [String] {
    text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
      .filter { ($0.count > 1 || $0.first?.isNumber == true) && !stopWords.contains($0) }
  }

  /// What a single-key shortcut is, in Settings' words, for Dew Agent to say so (`shortcutLine`,
  /// `BrowserShortcutTable.lookup`); nil for one with ⌘, ⌥ or ⌃. `isSingleKey` lets ⇧ through (⇧D is still a single
  /// key): then it's not "just the key".
  public static func singleKey(_ shortcut: Shortcut) -> String? {
    guard shortcut.isSingleKey else { return nil }
    return "a single-key shortcut (" + (shortcut.modifiers.contains(.shift) ? "no ⌘, ⌥ or ⌃" : "no ⌘, ⌥ or ⌃: just the key") + ")"
  }

  /// A setting's value as Help shows, compares and records it: the person's text cleaned as `dew settings` would keep
  /// it (the field keeps what they typed), so a card never shows the same text twice and Undo compares like with like.
  @MainActor
  public static func current(_ setting: DewSetting, _ env: CommandEnvironment) -> String {
    let raw = setting.get(env)
    guard let clean = setting.clean else { return raw }
    return (try? clean(raw)) ?? raw
  }
}
