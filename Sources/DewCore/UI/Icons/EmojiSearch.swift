import Foundation

/// The workspace and folder icon pickers' emoji table and its search.
///
/// The table is `SidebarEmojis.tsv` (DewApp's resources), made by `scripts/generate-sidebar-emojis.py` from Unicode's
/// emoji-test.txt and CLDR's English annotations: one row per emoji with its Unicode group index and its name and
/// keywords. A query matches an emoji when every word typed starts one of its words ("cat" finds 🐱, not the
/// "education" in 🎓), ignoring case and accents ("cote" finds 🇨🇮 "Côte d’Ivoire"). A query with no letters or digits
/// ("#", "*") matches anywhere in the name and keywords instead ("keycap: #"). A pasted emoji finds itself, also
/// without its emoji-style selector or with a skin tone ("❤", "👍🏽").
public enum EmojiSearch {
  public struct Row: Equatable, Sendable {
    public let emoji: String
    /// Index into emoji-test.txt's groups (0 Smileys & Emotion … 9 Flags).
    public let group: Int
    /// The emoji's name and keywords, folded (`fold`) and split into words.
    public let words: [String]
    /// The name and keywords as one folded string, for queries without letters or digits.
    public let text: String
    /// `emoji` without U+FE0F or skin tones (`baseEmoji`), what a pasted emoji is compared with.
    let base: String

    public init(emoji: String, group: Int, keywords: String) {
      self.emoji = emoji
      self.group = group
      text = EmojiSearch.fold(keywords)
      words = EmojiSearch.words(keywords)
      base = EmojiSearch.baseEmoji(emoji)
    }
  }

  /// Parses the TSV: emoji, group index, then the emoji again and its space-separated name and keywords. Lines
  /// without a group are skipped.
  public static func rows(tsv: String) -> [Row] {
    tsv.split(separator: "\n").compactMap { line in
      let parts = line.split(separator: "\t", maxSplits: 2)
      guard parts.count >= 2, let group = Int(parts[1]) else { return nil }
      let emoji = String(parts[0])
      var keywords = parts.count > 2 ? String(parts[2]) : ""
      if keywords.hasPrefix(emoji + " ") { keywords.removeFirst(emoji.count + 1) }
      return Row(emoji: emoji, group: group, keywords: keywords)
    }
  }

  /// Lowercased, without accents: "Côte" → "cote", "gyōza" → "gyoza".
  static func fold(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
  }

  /// Folded runs of letters and digits: punctuation splits words, so "flag: Japan" is ["flag", "japan"] and
  /// "woman’s" / "woman's" are both ["woman", "s"].
  static func words(_ text: String) -> [String] {
    fold(text).split { !($0.isLetter || $0.isNumber) }.map(String.init)
  }

  /// An emoji without U+FE0F (emoji style) and skin-tone modifiers, so "❤" is "❤️" and "👍🏽" is "👍".
  static func baseEmoji(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.value != 0xFE0F && !(0x1F3FB...0x1F3FF).contains($0.value) }))
  }

  /// The rows a query finds, in table order. An empty query finds nothing (the pickers show the groups instead).
  public static func search(_ rows: [Row], query: String) -> [Row] {
    let trimmed = query.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return [] }
    // A pasted emoji finds only itself: folding drops a keycap's U+FE0F and U+20E3, so "1️⃣" would otherwise search
    // for the word "1" (😍's "143", 💯's "100", the clocks).
    let base = baseEmoji(trimmed)
    let pasted = base.isEmpty ? [] : rows.filter { $0.base == base }
    if !pasted.isEmpty { return pasted }
    let queryWords = words(trimmed)
    let folded = fold(trimmed)
    return rows.filter { row in
      if queryWords.isEmpty { return row.text.contains(folded) }
      return queryWords.allSatisfy { q in row.words.contains { $0.hasPrefix(q) } }
    }
  }
}
