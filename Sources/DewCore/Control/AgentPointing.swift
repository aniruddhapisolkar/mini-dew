import CoreGraphics
import Foundation

/// What an agent points out to the person on a page (`dew point`):
/// a box round an element or an area, with a short label, a note beside it, or a note with an arrow to it. Drawn by Dew in
/// its own layer over the page (`AgentPointOverlay`), never in the page. Pure: the rules for the text, how long each
/// stays (`AgentPointingBook`) and where its parts go (`AgentPointingLayout`).
public enum AgentPointing {
  /// A label is a few words on the box's tag; a note, a sentence or two.
  public static let labelLimit = 40
  public static let noteLimit = 140
  /// At most this many on a page at once.
  public static let perPage = 8
  /// How long one stays without `--for`, and the longest `--for` may be.
  public static let defaultLife: TimeInterval = 120
  public static let longestLife: TimeInterval = 600

  public enum Style: String, Sendable, Equatable {
    /// A box, with a tag when it has a label.
    case box
    /// A box and a note card beside it.
    case note
    /// A note card away from it, with an arrow to the box.
    case arrow
  }

  public struct TextProblem: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(description: String) { self.description = description }
  }

  /// The text as drawn: one line, spaces collapsed, nothing invisible (control, direction-changing and other
  /// default-ignorable characters, Hangul fillers included: they could make it read as something else; an emoji's joiners
  /// and presentation selectors stay). Refused, never cut: over `limit`, or with a web address in it (Dew draws only what
  /// the agent says about the page, not where to go: `hasWebAddress`).
  public static func text(_ raw: String, limit: Int, what: String) -> Result<String, TextProblem> {
    let text = visible(raw).split(whereSeparator: { $0 == " " }).joined(separator: " ")
    guard !text.isEmpty else { return .failure(TextProblem(description: "the \(what) is empty")) }
    guard text.count <= limit else {
      return .failure(TextProblem(description: "the \(what) is \(text.count) characters: \(limit) at most"))
    }
    if hasWebAddress(text) { return .failure(TextProblem(description: "the \(what) can't have a web address in it")) }
    return .success(text)
  }

  /// `raw` with whitespace as plain spaces and nothing invisible.
  static func visible(_ raw: String) -> String {
    let scalars = Array(raw.unicodeScalars)
    var out = String.UnicodeScalarView()
    for (i, scalar) in scalars.enumerated() {
      let p = scalar.properties
      if p.isWhitespace || CharacterSet.newlines.contains(scalar) { out.append(" "); continue }
      let previous = out.last.map { $0.properties.isEmoji && !$0.isASCII } ?? false
      let next = i + 1 < scalars.count && scalars[i + 1].properties.isEmoji && !scalars[i + 1].isASCII
      // 👩‍💻: the joiner between two emoji; ❤️: the selector after one.
      if scalar == "\u{200D}", previous, next { out.append(scalar); continue }
      if scalar == "\u{FE0F}" || scalar == "\u{FE0E}", previous { out.append(scalar); continue }
      if p.isDefaultIgnorableCodePoint || p.generalCategory == .control || p.generalCategory == .format
        || p.generalCategory == .unassigned || p.generalCategory == .privateUse { continue }
      out.append(scalar)
    }
    return String(out)
  }

  /// Whether `text` names a place on the web: a scheme (`://`), `www.`, an IP address, or a word that's a host name with
  /// a known top-level domain (`evil.com/login`, `paypal-secure.co`), also written with spaced, bracketed or wide dots
  /// (`evil . com`, `evil[.]com`, `evil[dot]com`, `evil。com`). A word like `readme.md` counts too (`md` is a domain):
  /// refused rather than risk one.
  public static func hasWebAddress(_ text: String) -> Bool {
    var t = text.lowercased()
    for dot in ["\u{3002}", "\u{FF0E}", "\u{FF61}", "\u{2024}", "\u{FE52}"] { t = t.replacingOccurrences(of: dot, with: ".") }
    // Bracketed dots, and a dot with a space before it (prose puts spaces only after one: "Sign in. Click"). Not a bare
    // "dot": "Click the green dot to start" is a label.
    t = t.replacingOccurrences(of: #"\s*(\[\.\]|\(\.\)|\{\.\}|\[dot\]|\(dot\)|\{dot\})\s*|\s+\.\s*"#, with: ".",
                               options: .regularExpression)
    if t.contains("://") || t.contains("www.") { return true }
    for word in t.split(whereSeparator: { $0 == " " }) {
      let trimmed = word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
      let host = trimmed.split(whereSeparator: { "/?#:".contains($0) }).first.map(String.init) ?? ""
      if host.isIPAddress, host.contains(".") || host.contains(":") || host == "localhost" { return true }
      let labels = host.split(separator: ".", omittingEmptySubsequences: false)
      guard labels.count > 1, labels.allSatisfy({ !$0.isEmpty }), let tld = labels.last else { continue }
      if TopLevelDomains.all.contains(String(tld)) || tld.hasPrefix("xn--") { return true }
    }
    return false
  }
  /// `--for`: seconds, 1 to `longestLife`.
  public static func life(_ text: String?) -> Result<TimeInterval, TextProblem> {
    guard let text else { return .success(defaultLife) }
    guard let seconds = Double(text), seconds.isFinite, seconds >= 1, seconds <= longestLife else {
      return .failure(TextProblem(description: "--for needs seconds, 1 to \(Int(longestLife))"))
    }
    return .success(seconds)
  }

  /// `--id`: letters, digits, `-` and `_`, up to 24.
  public static func isUsableID(_ id: String) -> Bool {
    !id.isEmpty && id.count <= 24 && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
      && id.unicodeScalars.allSatisfy(\.isASCII)
  }
}

/// What's pointed out on each page, by whom, and until when. An entry goes when its time is up (`expire`), when the agent
/// clears it, when the page loads a new document or closes (`pageChanged`), when the agent is stopped or its session ends
/// (`ended`), or, for one put up with a question (`dew ask-human --point`), when the question is answered.
public struct AgentPointingBook<Key: Hashable & Sendable, Item: Equatable & Sendable>: Sendable, Equatable {
  public struct Entry: Equatable, Sendable {
    public var id: String
    public var key: Key
    public var item: Item
    /// When it goes; nil while it belongs to a question.
    public var until: Date?
    public var question: UUID?
    /// Order put up.
    public var serial: Int
  }

  public enum Refusal: Error, Equatable {
    /// The page has `AgentPointing.perPage` already.
    case full
    /// That id is another agent's on this page.
    case notYours
  }

  public private(set) var pages: [UUID: [Entry]] = [:]
  private var serial = 0

  public init() {}

  public func entries(on page: UUID) -> [Entry] { pages[page] ?? [] }

  /// What `add` did: the id, its serial (to change that entry and no later one with the same id), and the entry it
  /// replaced (to put back if what's added comes to nothing).
  public struct Added: Equatable, Sendable {
    public var id: String
    public var serial: Int
    public var replaced: Entry?
  }

  /// Puts one up (or replaces the agent's own with the same id). `id` nil: the lowest number free on the page.
  @discardableResult
  public mutating func add(_ item: Item, id: String?, on page: UUID, key: Key, life: TimeInterval?, question: UUID? = nil,
                           now: Date) -> Result<Added, Refusal> {
    var list = pages[page] ?? []
    let id = id ?? Self.freeID(in: list)
    let existing = list.firstIndex { $0.id == id }
    if let existing, list[existing].key != key { return .failure(.notYours) }
    if existing == nil, list.count >= AgentPointing.perPage { return .failure(.full) }
    serial += 1
    let entry = Entry(id: id, key: key, item: item, until: question == nil ? now.addingTimeInterval(life ?? AgentPointing.defaultLife) : nil,
                      question: question, serial: serial)
    let replaced = existing.map { list[$0] }
    if let existing { list[existing] = entry } else { list.append(entry) }
    pages[page] = list
    return .success(Added(id: id, serial: serial, replaced: replaced))
  }

  /// Changes an entry's item (the page moved it); false when it's gone. `serial`: only that very entry, not one put up
  /// since under the same id.
  @discardableResult
  public mutating func update(_ id: String, on page: UUID, serial: Int? = nil, _ change: (inout Item) -> Void) -> Bool {
    guard let index = pages[page]?.firstIndex(where: { $0.id == id && (serial == nil || $0.serial == serial) }) else { return false }
    change(&pages[page]![index].item)
    return true
  }

  /// Takes down what `add` put up (it came to nothing), and puts back what it replaced; nothing when it's gone already.
  public mutating func undo(_ added: Added, on page: UUID) {
    guard var list = pages[page], let index = list.firstIndex(where: { $0.id == added.id && $0.serial == added.serial }) else { return }
    if let replaced = added.replaced { list[index] = replaced } else { list.remove(at: index) }
    pages[page] = list.isEmpty ? nil : list
  }

  /// The agent's own on a page (`id` nil: all of them; `page` nil: on every page). Returns how many went.
  @discardableResult
  public mutating func clear(_ id: String? = nil, on page: UUID?, keys: Set<Key>) -> Int {
    remove { entryPage, entry in
      (page == nil || entryPage == page) && keys.contains(entry.key) && (id == nil || entry.id == id)
    }
  }

  /// A new document on the page, or the page closed.
  @discardableResult
  public mutating func pageChanged(_ page: UUID) -> Int { pages.removeValue(forKey: page)?.count ?? 0 }

  /// The agent stopped, or its session ended.
  @discardableResult
  public mutating func ended(_ keys: Set<Key>) -> Int { remove { _, entry in keys.contains(entry.key) } }

  /// The question it was put up with was answered (or taken back).
  @discardableResult
  public mutating func answered(_ question: UUID) -> Int { remove { _, entry in entry.question == question } }

  /// Removes what's past its time.
  @discardableResult
  public mutating func expire(now: Date) -> Int { remove { _, entry in entry.until.map { $0 <= now } ?? false } }

  /// When the next one is due to go.
  public var nextExpiry: Date? { pages.values.flatMap { $0 }.compactMap(\.until).min() }

  private mutating func remove(_ test: (UUID, Entry) -> Bool) -> Int {
    var removed = 0
    for (page, list) in pages {
      let kept = list.filter { !test(page, $0) }
      removed += list.count - kept.count
      pages[page] = kept.isEmpty ? nil : kept
    }
    return removed
  }

  static func freeID(in list: [Entry]) -> String {
    let used = Set(list.map(\.id))
    var n = 1
    while used.contains(String(n)) { n += 1 }
    return String(n)
  }
}

