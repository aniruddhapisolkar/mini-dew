import Foundation

/// What Dew's Acknowledgements page (`dew://acknowledgements`) lists: the licenses of everything that
/// ships with Dew, read at every build (scripts/generate-acknowledgements.py) into the app's
/// `Acknowledgements.deflate`. Sections of entries; each entry's license texts are indexes into `texts`, kept once.
public struct Acknowledgements: Decodable, Equatable, Sendable {
  public struct Entry: Decodable, Equatable, Sendable, Identifiable {
    /// The section's id and the entry's place in it, unique on the page.
    public var id: String = ""
    public var name: String
    public var version: String?
    public var license: String?
    public var homepage: String?
    public var note: String?
    public var texts: [Int]

    private enum CodingKeys: String, CodingKey { case name, version, license, homepage, note, texts }

    public init(name: String, version: String? = nil, license: String? = nil, homepage: String? = nil, note: String? = nil,
                texts: [Int]) {
      self.name = name; self.version = version; self.license = license; self.homepage = homepage; self.note = note
      self.texts = texts
    }

    /// "7.12.0 · MIT": what the row says under the name.
    public var subtitle: String { [version, license].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ") }
  }

  public struct Section: Decodable, Equatable, Sendable, Identifiable {
    /// `dew`, `convex`, `cef`, `chromium`.
    public var id: String
    public var title: String
    public var entries: [Entry]
    /// Where the section's source code is (Chromium's).
    public var source: String?

    private enum CodingKeys: String, CodingKey { case id, title, entries, source }

    public init(id: String, title: String, entries: [Entry], source: String? = nil) {
      self.id = id; self.title = title; self.source = source
      self.entries = entries.enumerated().map { index, entry in
        var entry = entry
        entry.id = "\(id)/\(index)"
        return entry
      }
    }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      self.init(id: try c.decode(String.self, forKey: .id), title: try c.decode(String.self, forKey: .title),
                entries: try c.decode([Entry].self, forKey: .entries), source: try c.decodeIfPresent(String.self, forKey: .source))
    }
  }

  public var version: Int
  public var sections: [Section]
  public var texts: [String]

  public init(version: Int = 1, sections: [Section], texts: [String]) {
    self.version = version; self.sections = sections; self.texts = texts
  }

  /// The file's name in the app's Resources.
  public static let resourceName = "Acknowledgements.deflate"

  /// The page's data from its file: raw DEFLATE (Foundation's `.zlib`) of the JSON.
  public static func load(_ url: URL) throws -> Acknowledgements {
    let data = try (Data(contentsOf: url) as NSData).decompressed(using: .zlib) as Data
    return try JSONDecoder().decode(Acknowledgements.self, from: data)
  }

  /// The app's own, nil when the build has none (a unit test's host).
  public static func bundled(_ bundle: Bundle = .main) -> Acknowledgements? {
    guard let url = bundle.url(forResource: resourceName, withExtension: nil) else { return nil }
    return try? load(url)
  }

  /// An entry's license texts.
  public func texts(of entry: Entry) -> [String] { entry.texts.compactMap { texts.indices.contains($0) ? texts[$0] : nil } }

  /// A piece of a license text as the page draws it: `separator` is what came before it in the text ("" at the start
  /// of a text or inside a line, "\n" between lines, "\n\n" between paragraphs); `startsText`: the first piece of
  /// one of the entry's texts.
  public struct Chunk: Equatable, Sendable {
    public var text: String
    public var separator: String
    public var startsText: Bool
  }

  /// The entry's texts in pieces of at most `limit` UTF-16 units: whole paragraphs together while they fit, a longer
  /// paragraph by its lines, a longer line cut. One Text per piece, so the page lays out only the pieces in sight:
  /// some of Chromium's licenses run to 700,000 characters (ScreenAI's), which one Text would take minutes to lay out.
  public func chunks(of entry: Entry, limit: Int = 4000) -> [Chunk] {
    texts(of: entry).flatMap { text in
      var out = Self.chunks(text, limit: limit)
      if !out.isEmpty { out[0].startsText = true }
      return out
    }
  }

  public static func chunks(_ text: String, limit: Int = 4000) -> [Chunk] {
    // Windows line ends read as plain ones, so no piece ends in one. "\r\n" is one Character: look for the scalar.
    let text = text.unicodeScalars.contains("\r") ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
    var out: [Chunk] = []
    var current: String?, length = 0, separator = ""
    func flush() {
      if let current { out.append(Chunk(text: current, separator: separator, startsText: false)) }
      current = nil
      length = 0
    }
    for (p, paragraph) in text.components(separatedBy: "\n\n").enumerated() {
      let paragraphSeparator = p == 0 ? "" : "\n\n"
      let paragraphLength = paragraph.utf16.count
      if let piece = current, length + 2 + paragraphLength <= limit {
        current = piece + "\n\n" + paragraph
        length += 2 + paragraphLength
        continue
      }
      flush()
      if paragraphLength <= limit {
        (current, length, separator) = (paragraph, paragraphLength, paragraphSeparator)
        continue
      }
      // Longer than a piece: by its lines, together while they fit; a longer line cut between characters.
      for (l, line) in paragraph.components(separatedBy: "\n").enumerated() {
        let lineSeparator = l == 0 ? paragraphSeparator : "\n"
        let lineLength = line.utf16.count
        if let piece = current, length + 1 + lineLength <= limit {
          current = piece + "\n" + line
          length += 1 + lineLength
          continue
        }
        flush()
        var piece = "", pieceLength = 0, first = true
        for character in line {
          let n = character.utf16.count
          if pieceLength + n > limit, !piece.isEmpty {
            out.append(Chunk(text: piece, separator: first ? lineSeparator : "", startsText: false))
            (piece, pieceLength, first) = ("", 0, false)
          }
          piece.append(character)
          pieceLength += n
        }
        (current, length, separator) = (piece, pieceLength, first ? lineSeparator : "")
      }
    }
    flush()
    return out
  }


  /// The sections with only the entries whose name, version or license has every word of `query` (case and accents
  /// ignored); sections left empty go. An empty query keeps everything.
  public func filtered(_ query: String) -> [Section] {
    let words = Self.words(query)
    guard !words.isEmpty else { return sections }
    return sections.compactMap { section in
      let kept = section.entries.filter { Self.matches(words, [$0.name, $0.version ?? "", $0.license ?? ""]) }
      guard !kept.isEmpty else { return nil }
      var section = section
      section.entries = kept
      return section
    }
  }

  public static func words(_ query: String) -> [String] {
    query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).split(whereSeparator: \.isWhitespace).map(String.init)
  }

  /// Every word is in one of `fields`.
  public static func matches(_ words: [String], _ fields: [String]) -> Bool {
    let folded = fields.map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
    return words.allSatisfy { word in folded.contains { $0.contains(word) } }
  }
}

/// The page's "Currency rates" section: the sources of the rates Dew has on this Mac (`CurrencyRatesStore`), as the
/// rates server names them, with what each one's terms ask. Built from the
/// table itself, so it names exactly the sources Dew converts with; before the first fetch, none.
public struct CurrencyAcknowledgements: Equatable, Sendable {
  public struct Source: Equatable, Sendable, Identifiable {
    public var id: String
    /// "European Central Bank", "HMRC's monthly exchange rates": the server's words, plain.
    public var name: String
    /// The currencies Dew takes from it, sorted.
    public var currencies: [String]
    public var page: URL?
    /// Its terms of use, where they're on another page than `page`.
    public var terms: URL?
    /// The statement its license asks for (OGL v3.0's), and the license.
    public var notice: String?
    public var license: URL?
    /// What its terms ask Dew to say, in Dew's words.
    public var lines: [String]

    /// The license link's words: the license's name where the statement gives it (OGL v3.0's).
    public var licenseName: String {
      let ogl = "Open Government Licence v3.0"
      return notice?.contains(ogl) == true ? ogl : "License"
    }
  }

  public struct Peg: Equatable, Sendable, Identifiable {
    public var id: String
    /// "The Central Bank of the UAE's peg of 3.6725 AED to the US dollar".
    public var name: String
    public var page: URL?
  }

  public var sources: [Source]
  public var pegs: [Peg]

  /// The ECB's terms: cited accurately as the source, modified figures said to be (Dew's "Converted with").
  public static let ecbTerms = URL(string: "https://www.ecb.europa.eu/services/disclaimer/html/index.en.html")!

  public init(sources: [Source], pegs: [Peg]) { self.sources = sources; self.pegs = pegs }

  public init(_ rates: CurrencyRates?) {
    guard let rates else { self.init(sources: [], pegs: []); return }
    var sources: [Source] = [Source(
      id: rates.source, name: rates.sourceName, currencies: rates.rates.keys.sorted(), page: rates.sourceURL.flatMap(Self.webURL),
      terms: rates.source == "ecb" ? Self.ecbTerms : nil, notice: nil, license: nil,
      lines: rates.source == "ecb" ? ["The ECB publishes its reference rates for information purposes only. Dew calculates its conversions from them."] : [])]
    var pegs: [Peg] = []
    let byKey = Dictionary(grouping: (rates.currencySources ?? [:]).keys, by: { rates.currencySources?[$0] ?? "" })
    for key in (rates.sources ?? [:]).keys.sorted() {
      guard let source = rates.sources?[key], let codes = byKey[key], !codes.isEmpty else { continue }
      if CurrencyRates.isPeg(key) {
        pegs.append(Peg(id: key, name: Self.capitalized(source.name), page: source.url.flatMap(Self.webURL)))
        continue
      }
      // The National Bank of Kazakhstan's page is its data-usage terms.
      let url = source.url.flatMap(Self.webURL)
      sources.append(Source(
        id: key, name: Self.capitalized(source.name), currencies: codes.sorted(), page: key == "nbk" ? nil : url,
        terms: key == "nbk" ? url : nil, notice: source.notice, license: source.licenseURL.flatMap(Self.webURL),
        lines: key == "hmrc" ? ["HMRC doesn't endorse Dew or its use of the rates."] : []))
    }
    self.init(sources: sources, pegs: pegs.sorted { $0.name < $1.name })
  }

  /// The section's rows that have every word of `query` in their name, currencies or what's under them (their terms'
  /// lines and statement): a row starts closed, and the filter still finds what's in it.
  public func filtered(_ query: String) -> CurrencyAcknowledgements {
    let words = Acknowledgements.words(query)
    guard !words.isEmpty else { return self }
    return CurrencyAcknowledgements(sources: sources.filter {
      Acknowledgements.matches(words, [$0.name, "currency rates", $0.notice ?? ""] + $0.currencies + $0.lines)
    },
                                    pegs: pegs.filter { Acknowledgements.matches(words, [$0.name, "currency rates peg"]) })
  }

  public var isEmpty: Bool { sources.isEmpty && pegs.isEmpty }

  /// A link from the rates server: http or https with a host, else none.
  static func webURL(_ text: String) -> URL? {
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
          url.host?.isEmpty == false else { return nil }
    return url
  }

  static func capitalized(_ name: String) -> String { name.prefix(1).uppercased() + name.dropFirst() }
}
