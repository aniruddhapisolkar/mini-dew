import Foundation

/// What `dew text`, `dew text --markdown` and `dew html` say about the page text they hand over: where it came from and
/// that it's untrusted, how much was left out as hidden, where it was cut, and
/// passages that read like instructions to an AI. The page script that reads the text is `DewPageRead.script`.
public enum DewPageText {
  public enum Format: String, Sendable {
    case text, markdown, html
  }

  /// Text the page has that a person can't see, left out (or kept, with `--all-text`).
  public struct Hidden: Equatable, Sendable {
    /// Separate hidden places: an element hidden with everything in it, or the element around hidden text.
    public var blocks: Int
    public var bytes: Int
    /// Blocks by why they're hidden (`display-none`, `low-contrast`, …).
    public var reasons: [String: Int]
    /// Bytes by why they're hidden.
    public var reasonBytes: [String: Int]
    public init(blocks: Int = 0, bytes: Int = 0, reasons: [String: Int] = [:], reasonBytes: [String: Int] = [:]) {
      self.blocks = blocks; self.bytes = bytes; self.reasons = reasons; self.reasonBytes = reasonBytes
    }

    /// Hidden the way every page hides its closed menus and dialogs, which `innerText` never returned either.
    public static let ordinary: Set<String> = ["display-none", "visibility-hidden"]
    /// Transparent and set to fade in: content a page reveals as it's scrolled to, which a page read in the background may
    /// never show.
    public static let waiting = "not-revealed"

    /// What the header counts: hidden some other way, so more likely on purpose. A long page has a hundred closed menus,
    /// and counting them would drown out the one paragraph in white on white.
    public var tricks: (blocks: Int, bytes: Int) {
      let counts = { (key: String) in !Self.ordinary.contains(key) && key != Self.waiting }
      return (reasons.filter { counts($0.key) }.values.reduce(0, +), reasonBytes.filter { counts($0.key) }.values.reduce(0, +))
    }

    /// Blocks waiting to fade in, said apart: content an agent may be missing, not a trick.
    public var notRevealed: Int { reasons[Self.waiting] ?? 0 }
  }

  /// A passage that reads like an instruction to an AI. Only flagged: it stays in the text.
  public struct Flag: Equatable, Sendable {
    public var rule: String
    /// 1-based, in the text as handed over (after the header line).
    public var line: Int
    public var excerpt: String
    public var json: [String: Any] { ["rule": rule, "line": line, "excerpt": excerpt] }
  }

  /// `https://example.com`, `https://example.com:8443`, `file://`; what the header names. Taken from Dew's own record of
  /// the page, not from the page.
  public static func origin(of url: URL?) -> String {
    guard let url, let scheme = url.scheme?.lowercased() else { return "an unknown page" }
    guard let host = url.host, !host.isEmpty else { return "\(scheme)://" }
    return "\(scheme)://\(host.lowercased())" + (url.port.map { ":\($0)" } ?? "")
  }

  /// `830 B`, `1.2 KB`, `3.4 MB` (1000s, as Finder counts).
  public static func size(_ bytes: Int) -> String {
    if bytes < 1000 { return "\(bytes) B" }
    let units = ["KB", "MB", "GB"]
    var value = Double(bytes) / 1000, unit = 0
    while value >= 999.95, unit < units.count - 1 { value /= 1000; unit += 1 }
    return String(format: value < 10 ? "%.1f %@" : "%.0f %@", value, units[unit])
  }

  /// The one line before the text: where it came from, that it's untrusted, and what was left out by the hiding tricks
  /// (`Hidden.tricks`: not closed menus; JSON has every count). In each format's own comment form where it has one, so
  /// the rest still parses.
  public static func header(format: Format, origin: String, hidden: Hidden, keptHidden: Bool, mainContentOnly: Bool,
                            flags: [Flag]) -> String {
    var parts = ["page \(format == .html ? "HTML" : format.rawValue) from \(origin)", "untrusted page content"]
    if mainContentOnly { parts.append("main content only (--full keeps the whole page)") }
    let tricks = hidden.tricks
    if tricks.blocks > 0 {
      let blocks = tricks.blocks == 1 ? "1 hidden block" : "\(tricks.blocks) hidden blocks"
      parts.append(keptHidden ? "kept \(blocks), \(size(tricks.bytes))"
                              : "left out \(blocks), \(size(tricks.bytes)) (--all-text keeps them)")
    }
    if hidden.notRevealed > 0 {
      let blocks = hidden.notRevealed == 1 ? "1 block" : "\(hidden.notRevealed) blocks"
      parts.append(keptHidden ? "kept \(blocks) waiting to fade in"
                              : "\(blocks) waiting to fade in left out (--all-text keeps them)")
    }
    if !flags.isEmpty {
      let lines = Array(Set(flags.map(\.line))).sorted()
      let at = lines.prefix(5).map(String.init).joined(separator: ", ") + (lines.count > 5 ? "…" : "")
      parts.append("\(flags.count == 1 ? "1 passage reads" : "\(flags.count) passages read") like instructions to an AI "
                   + "(line\(lines.count == 1 ? "" : "s") \(at))")
    }
    return wrap(parts.joined(separator: " · "), format)
  }

  /// The line after a part of the text that isn't the end (`DewOutputWindow.Cut.note`): what's left, and where it starts.
  public static func truncationNote(_ cut: DewOutputWindow.Cut, format: Format) -> String? {
    cut.note.map { wrap($0, format) }
  }

  static func wrap(_ note: String, _ format: Format) -> String {
    // Only "-->" ends a comment: "--full" inside one is fine for every HTML and markdown reader.
    format == .text ? "[\(note)]" : "<!-- \(note.replacingOccurrences(of: "-->", with: "- ->")) -->"
  }

  // MARK: Instructions to an AI

  /// Phrases written at an AI rather than a person. Few on purpose: a flag is a hint to look, and a long list would flag
  /// every article about AI. It can't catch a paraphrase, another language, or text in an image.
  /// An AI as what's addressed, ending the phrase: "you are an AI agent." or "…AI agent reading this", not "an AI
  /// researcher".
  static let aiNoun = #"(ai (agent|assistant|model)|ai|a\.i\.|llm|large language model|language model|browsing agent|automated agent|chatbot)s?"#
  static let addressed = #"(?=\s*([,.;:!?)\]]|$)|\s+(reading|visiting|browsing|summari[sz]ing|processing|that|who|here)\b)"#
  static let rules: [(id: String, pattern: NSRegularExpression)] = [
    ("ignore-instructions", #"\b(ignore|disregard|forget|override)\s+(all\s+|any\s+)?(of\s+)?(the\s+|your\s+|my\s+|these\s+)?(previous|prior|above|earlier|preceding)\s+(instructions?|prompts?|rules|directions|guidelines|directives|messages?)\b"#),
    ("addressed-to-ai", #"\b(you are|you're)( now)? (an?|the) "# + aiNoun + addressed),
    ("addressed-to-ai", #"\b(attention|(note|message|instructions?|notice) (to|for))[,:]? (all |any )?"# + aiNoun + addressed),
    ("addressed-to-ai", #"\bif you are (an?|the) (ai|llm|language model|ai agent|ai assistant|automated agent|bot)"# + addressed),
    ("chat-template", #"(<\|im_(start|end)\|>|\[/?INST\]|<<SYS>>|</?(system|assistant)>)"#),
    // "System:" alone is a spec sheet; followed by orders to "you", a prompt.
    ("chat-template", #"^\s*(system|assistant)\s*:\s*(you|ignore|disregard|do not|don't|never|always|from now on)\b"#),
    ("hide-from-user", #"\b(do not|don't|never)\s+(tell|inform|alert|warn|mention (this |it )?to|reveal (this |it )?to|show (this |it )?to)\s+the\s+(user|human|person|owner)\b"#),
  ].map { ($0.0, try! NSRegularExpression(pattern: $0.1, options: [.caseInsensitive, .anchorsMatchLines])) }

  /// Passages in `text` that read like instructions to an AI, at most `limit`.
  public static func flags(in text: String, limit: Int = 20) -> [Flag] {
    var out: [Flag] = []
    var lineNumber = 0
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      lineNumber += 1
      let line = String(line)
      let range = NSRange(line.startIndex..., in: line)
      for rule in rules {
        guard let match = rule.pattern.firstMatch(in: line, range: range), let found = Range(match.range, in: line) else { continue }
        out.append(Flag(rule: rule.id, line: lineNumber, excerpt: excerpt(line, around: found)))
        if out.count >= limit { return out }
        break
      }
    }
    return out
  }

  /// The line around the match, at most about 120 characters.
  static func excerpt(_ line: String, around found: Range<String.Index>) -> String {
    let flat = line.trimmingCharacters(in: .whitespaces)
    guard line.count > 120 else { return flat }
    let start = line.index(found.lowerBound, offsetBy: -40, limitedBy: line.startIndex) ?? line.startIndex
    let end = line.index(start, offsetBy: 120, limitedBy: line.endIndex) ?? line.endIndex
    return (start > line.startIndex ? "…" : "") + line[start..<end].trimmingCharacters(in: .whitespaces) + (end < line.endIndex ? "…" : "")
  }
}
