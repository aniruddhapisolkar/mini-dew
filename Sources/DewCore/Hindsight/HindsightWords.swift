import Foundation
import NaturalLanguage

/// How Hindsight splits text into words for its index and for a search. Words come
/// from the system's word tokenizer (which segments Chinese and Japanese too), folded for case, accents and width, so
/// "Café" finds "cafe".
public enum HindsightWords {
  /// The index's word list changes when this does: an index made with another version is rebuilt from the kept text.
  public static let version = 2

  /// The shortest beginning of a word a search matches as typed ("hydr" finds "hydration").
  public static let prefixMinimum = 3
  /// The longest beginning the beginnings' table holds; a longer one is an FTS5 prefix query on the words.
  public static let prefixMaximum = 6

  /// The words of `text`, folded, in order.
  public static func words(_ text: String) -> [String] {
    guard !text.isEmpty else { return [] }
    let tokenizer = NLTokenizer(unit: .word)
    tokenizer.string = text
    var words: [String] = []
    words.reserveCapacity(text.utf8.count / 6)
    tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
      // "o'brien", "3.14", "v1.2": the system keeps them whole, the index's tokenizer splits them at ASCII punctuation.
      // Split here too, so a word is always one of its tokens: the index and a search see the same words, and a word
      // never becomes a phrase (which the beginnings' table, without positions, can't match).
      for piece in fold(text[range]).split(whereSeparator: isSeparator) where piece.count <= 64 {
        words.append(String(piece))
      }
      return true
    }
    return words
  }

  /// Inside a word: ASCII that isn't a letter or digit (as FTS5's `ascii` tokenizer reads it), other punctuation and
  /// symbols (a curly apostrophe like a straight one). Marks stay: they're part of the letters of many scripts.
  static func isSeparator(_ c: Character) -> Bool {
    c.isASCII ? !(c.isLetter || c.isNumber) : (c.isPunctuation || c.isSymbol || c.isWhitespace)
  }

  /// Lowercased, without accents, half-width.
  public static func fold<S: StringProtocol>(_ word: S) -> String {
    String(word).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
  }

  /// The beginnings of `word` a search can match while it's typed: `prefixMinimum` up to `prefixMaximum` characters,
  /// shorter than the word itself (the whole word is in the index already).
  public static func prefixes(of word: String) -> [String] {
    let count = word.count
    guard count > prefixMinimum else { return [] }
    return (prefixMinimum...min(prefixMaximum, count - 1)).map { String(word.prefix($0)) }
  }

  /// Too common to find a page by on its own (the any-word fallback leaves it out): English function words, the
  /// question words people start with, and the words people use to describe that they read something.
  public static func isCommon(_ word: String) -> Bool { word.count < 2 || common.contains(word) }

  static let common: Set<String> = [
    "a", "about", "after", "all", "an", "and", "any", "are", "article", "as", "at", "be", "been", "but", "by", "can", "could",
    "did", "do", "does", "for", "from", "get", "got", "had", "has", "have", "how", "i", "if", "in", "into", "is", "it", "its",
    "just", "last", "me", "more", "my", "not", "of", "on", "one", "or", "our", "page", "post", "read", "saw", "should", "so",
    "some", "something", "than", "that", "the", "their", "them", "then", "there", "these", "they", "thing", "this", "those",
    "to", "too", "very", "was", "we", "week", "were", "what", "when", "where", "which", "who", "why", "will", "with", "would",
    "you", "your",
  ]

  /// A search, read: phrases in quotes, words, and the last word as a beginning when it isn't finished (no space after
  /// it).
  public struct Query: Equatable, Sendable {
    public var phrases: [[String]] = []
    public var words: [String] = []
    /// The word being typed, matched as a beginning.
    public var partial: String?
    public var isEmpty: Bool { phrases.isEmpty && words.isEmpty && partial == nil }
    /// Every word of it, for finding them in the text (snippets, the check after a cut-off beginning).
    public var allWords: [String] { phrases.flatMap { $0 } + words + (partial.map { [$0] } ?? []) }
  }

  public static func query(_ text: String) -> Query {
    var query = Query()
    var rest = Substring(text)
    // "Quoted phrases" first; an unclosed quote takes the rest.
    var plain = ""
    while let open = rest.firstIndex(of: "\"") {
      plain += rest[..<open] + " "
      let after = rest.index(after: open)
      let close = rest[after...].firstIndex(of: "\"") ?? rest.endIndex
      let phrase = words(String(rest[after..<close]))
      if phrase.count == 1 { query.words += phrase } else if !phrase.isEmpty { query.phrases.append(phrase) }
      rest = close < rest.endIndex ? rest[rest.index(after: close)...] : ""
    }
    plain += rest
    var bare = words(plain)
    let finished = plain.last.map { $0.isWhitespace || $0.isPunctuation } ?? true
    if !finished, let last = bare.last, last.count >= prefixMinimum {
      query.partial = last
      bare.removeLast()
    }
    query.words += bare
    return query
  }
}
