import CryptoKit
import Foundation
import GRDB

/// Hindsight's own database (`hindsight.sqlite` in the profile, beside the app's), so turning it off or deleting
/// everything is one file and the app's database and sync never see page text. SQLCipher
/// encrypts all of it, the WAL too, with the profile's key (`HindsightKeys`); a build without SQLCipher refuses to open
/// it rather than write it in the clear.
///
/// - `capture`: one row per kept page version: its address, site and time, and its title and text (compressed), with
///   the fingerprint of the text to tell a changed page.
/// - `captureWords` (FTS5, contentless): per capture, the title's and the text's words.
/// - `capturePrefixes` (FTS5, contentless, no positions): the beginnings of those words, for search as you type.
/// - `meta`: the index's word-list version.
public struct HindsightDatabase: Sendable {
  public let writer: any DatabaseWriter

  public init(_ writer: any DatabaseWriter) throws {
    self.writer = writer
    try Self.migrator.migrate(writer)
  }

  public static let fileName = "hindsight.sqlite"

  public enum Failure: Error, Equatable {
    /// The file isn't one this key opens: another key's, or not a database.
    case otherKey
    /// This build's SQLite isn't SQLCipher: the file would be written in the clear.
    case notEncrypted
  }

  /// Opens (or makes) the file at `url`, encrypted with `keys`.
  public static func open(at url: URL, keys: HindsightKeys) throws -> HindsightDatabase {
    try open(at: url, keys: keys, requireEncryption: true)
  }

  /// `requireEncryption: false` only for tests of what's kept and found, on a build without SQLCipher.
  static func open(at url: URL, keys: HindsightKeys, requireEncryption: Bool) throws -> HindsightDatabase {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    do {
      return try HindsightDatabase(DatabasePool(path: url.path, configuration: configuration(keys: keys, requireEncryption: requireEncryption)))
    } catch let error as DatabaseError where error.resultCode == .SQLITE_NOTADB {
      throw Failure.otherKey
    }
  }

  /// Each connection gives the key first (before anything reads the file), checks SQLCipher took it, overwrites what
  /// it deletes with zeros (`secure_delete`: forgotten text doesn't linger in free pages), and keeps temporary tables
  /// and sorts in memory (SQLCipher doesn't encrypt temporary files).
  static func configuration(keys: HindsightKeys?, requireEncryption: Bool = true) -> Configuration {
    var config = Configuration()
    config.label = "Hindsight"
    config.prepareDatabase { db in
      if let keys { try db.execute(sql: keys.pragma) }
      if requireEncryption, try String.fetchOne(db, sql: "PRAGMA cipher_version") == nil { throw Failure.notEncrypted }
      try db.execute(sql: "PRAGMA secure_delete = ON; PRAGMA temp_store = MEMORY")
    }
    return config
  }

  /// Whether this build's SQLite is SQLCipher (`PRAGMA cipher_version` answers).
  public static var isEncrypting: Bool {
    (try? DatabaseQueue().read { db in try String.fetchOne(db, sql: "PRAGMA cipher_version") }) != nil
  }

  /// In memory, for tests (nothing reaches a disk to encrypt).
  public static func inMemory() throws -> HindsightDatabase {
    try HindsightDatabase(DatabaseQueue(configuration: configuration(keys: nil, requireEncryption: false)))
  }

  /// The database file and its WAL and shared-memory files.
  public static func files(at url: URL) -> [URL] {
    [url, URL(fileURLWithPath: url.path + "-wal"), URL(fileURLWithPath: url.path + "-shm")]
  }

  /// Every migration follows `DataFormat`'s rule (older Dews open this database after a newer one migrated it) and is
  /// listed there, as safe for older builds or as a breaking change (`DataFormatTests` checks).
  static var migrator: DatabaseMigrator {
    var m = DatabaseMigrator()
    m.registerMigration("v1") { db in
      try db.execute(sql: """
        CREATE TABLE capture (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          uuid TEXT NOT NULL UNIQUE,
          url TEXT NOT NULL,
          site TEXT NOT NULL,
          capturedAt DATETIME NOT NULL,
          fingerprint TEXT NOT NULL,
          characters INTEGER NOT NULL,
          flags INTEGER NOT NULL DEFAULT 0,
          hiddenBytes INTEGER NOT NULL DEFAULT 0,
          content BLOB NOT NULL
        );
        CREATE INDEX capture_on_url ON capture(url, capturedAt);
        CREATE INDEX capture_on_site ON capture(site);
        CREATE INDEX capture_on_capturedAt ON capture(capturedAt);
        CREATE VIRTUAL TABLE captureWords USING fts5(title, body, content='', contentless_delete=1, tokenize='ascii');
        CREATE VIRTUAL TABLE capturePrefixes USING fts5(p, content='', contentless_delete=1, detail=none, tokenize='ascii');
        CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB);
        """)
    }
    return m
  }
}

/// A page as Hindsight keeps it.
public struct HindsightPage: Sendable, Equatable {
  public var url: URL
  public var title: String
  public var text: String
  public var capturedAt: Date
  /// Passages that read like instructions to an AI (`DewPageText.flags`), counted by the store when it was kept.
  public var flags: Int
  /// Text the page had that a person couldn't see, left out.
  public var hiddenBytes: Int

  public init(url: URL, title: String, text: String, capturedAt: Date, flags: Int = 0, hiddenBytes: Int = 0) {
    self.url = url; self.title = title; self.text = text; self.capturedAt = capturedAt; self.flags = flags; self.hiddenBytes = hiddenBytes
  }
}

/// A search result: the page, when it was read, and a passage around the words.
public struct HindsightHit: Sendable, Equatable, Identifiable {
  public var id: String
  public var url: URL
  public var title: String
  public var capturedAt: Date
  public var snippet: String
  /// The page has every word of the search; false for the any-word fallback's (`HindsightSearch.anyWord`), listed after.
  public var matchesAllWords = true
  /// Passages on the page that read like instructions to an AI (`DewPageText.flags`, counted when it was kept).
  public var flags = 0

  public init(id: String, url: URL, title: String, capturedAt: Date, snippet: String, matchesAllWords: Bool = true, flags: Int = 0) {
    self.id = id; self.url = url; self.title = title; self.capturedAt = capturedAt
    self.snippet = snippet; self.matchesAllWords = matchesAllWords; self.flags = flags
  }
}

/// What a search asks for.
public struct HindsightSearch: Sendable, Equatable {
  public var text: String
  public var from: Date?
  public var until: Date?
  /// Sites (registrable domains), any of them.
  public var sites: [String]
  public var limit: Int
  /// When the pages with every word don't fill `limit`, pages with any of its words fill the rest, after them (Lazy Search
  /// and History ask for it; off by default). Measured for Lazy Search (2026-11-10): with every word required, a
  /// question in the person's own words found nothing 36% of the time; with this, its page was in the top 5 for 98%.
  /// Common words ("the", "how") don't count alone.
  public var anyWord: Bool

  public init(_ text: String, from: Date? = nil, until: Date? = nil, sites: [String] = [], limit: Int = 20, anyWord: Bool = false) {
    self.text = text; self.from = from; self.until = until; self.sites = sites; self.limit = limit; self.anyWord = anyWord
  }
}

/// History's way to Hindsight's store (`HistoryStore.hindsightLink`): the store, or the task opening it, set at once so
/// history's clears never run between the launch and the store being open. While the store can't open (its key can't be
/// reached), history's clears and removals wait in a file beside it (`pendingFile`) and are applied once it opens, so
/// text history let go of is never kept longer than history.
public final class HindsightLink: @unchecked Sendable {
  private let lock = NSLock()
  private var opening: Task<HindsightStore?, Never>?
  private var waiting = false
  private var pendingFile: URL?

  public init() {}

  public func set(_ task: Task<HindsightStore?, Never>?) { lock.withLock { opening = task; waiting = false } }
  public func set(_ store: HindsightStore?) { set(store.map { store in Task { store } }) }

  /// Told the addresses history's forgets took (the ones asked for, or the pages a range took), so a page open at one
  /// isn't kept again while it stays there (`HindsightService.holdBack`).
  private var didForget: (@Sendable (Set<URL>) -> Void)?
  public func setDidForget(_ handler: (@Sendable (Set<URL>) -> Void)?) { lock.withLock { didForget = handler } }

  /// The store couldn't open: forgets wait in `file` from now until it does.
  public func setWaiting(file: URL) { lock.withLock { opening = nil; waiting = true; pendingFile = file } }

  /// The store once it's open; nil when there's none.
  public var store: HindsightStore? {
    get async {
      let task = lock.withLock { opening }
      return await task?.value
    }
  }

  /// A forget history asks of Hindsight.
  public enum Forget: Codable, Equatable, Sendable {
    /// What was read from `from` (nil: the start) until `until` (nil: now).
    case range(from: Date?, until: Date?)
    /// Every version of these pages.
    case urls([String])
  }

  /// Applies `forget` to the store, or keeps it for when the store opens if it can't now. What it took, for Undo.
  @discardableResult
  public func forget(_ forget: Forget) async -> HindsightStore.Removed {
    await forgetting(forget).removed
  }

  /// What a forget did: what it took from the store, or `waited`: the store can't open now (its key can't be reached),
  /// so it's written down and applied as the store opens.
  public struct Forgot: Sendable {
    public var removed = HindsightStore.Removed()
    public var waited = false
  }

  /// `forget`, saying whether it waited (Hindsight's own forgets tell the person so, rather than "nothing kept").
  public func forgetting(_ forget: Forget) async -> Forgot {
    let forgot = await take(forget)
    var urls = forgot.removed.urls
    if case let .urls(list) = forget { urls.formUnion(list.compactMap(URL.init(string:))) }
    if !urls.isEmpty, let handler = lock.withLock({ didForget }) { handler(urls) }
    return forgot
  }

  private func take(_ forget: Forget) async -> Forgot {
    while true {
      // Under one lock: the store being there, or the link waiting and the clear written down.
      enum Next { case store(Task<HindsightStore?, Never>), kept, dropped }
      let next: Next = lock.withLock {
        if let opening { return .store(opening) }
        guard waiting, let pendingFile else { return .dropped }
        Self.append(Pending(forget), to: pendingFile)
        return .kept
      }
      switch next {
      case .kept: return Forgot(waited: true)
      case .dropped: return Forgot()
      case .store(let task):
        if let store = await task.value { return Forgot(removed: (try? await store.apply(forget)) ?? HindsightStore.Removed()) }
        // The open failed: by now the link is waiting (the task sets it before it ends), or it's open again.
        if lock.withLock({ opening == task }) { return Forgot() }
      }
    }
  }

  /// A forget as `hindsight-pending.json` keeps it: addresses as SHA-256 hashes, not the addresses history let go of.
  enum Pending: Codable, Equatable, Sendable {
    case range(from: Date?, until: Date?)
    case urlHashes([String])

    init(_ forget: Forget) {
      switch forget {
      case let .range(from, until): self = .range(from: from, until: until)
      case let .urls(list): self = .urlHashes(list.map(HindsightStore.addressHash))
      }
    }

    var isEverything: Bool { self == .range(from: nil, until: nil) }
  }

  /// Applies the forgets that waited in `file`, then deletes it (keeping any written while they were applied).
  public static func applyPending(in file: URL, to store: HindsightStore) async {
    // A forget this build can't read (a newer Dew's kind) waits in the file for one that can (`KeptJSONFile`).
    guard let data = fileLock.withLock({ try? Data(contentsOf: file) }),
          let pending = KeptJSONFile.decodeList(Pending.self, from: data) else { return }
    for forget in pending {
      switch forget {
      case let .range(from, until): _ = try? await store.forget(from: from, until: until)
      case let .urlHashes(hashes): _ = try? await store.forget(addressHashes: Set(hashes))
      }
    }
    fileLock.withLock {
      let now = (try? Data(contentsOf: file)).flatMap { KeptJSONFile.decodeList(Pending.self, from: $0) } ?? []
      guard now.starts(with: pending) || now.isEmpty else { return }
      let rest = Array(now.dropFirst(pending.count))
      let unread = (try? KeptJSONFile.keptEntries(Pending.self, at: file)) ?? []
      if rest.isEmpty, unread.isEmpty {
        try? FileManager.default.removeItem(at: file)
      } else {
        try? KeptJSONFile.saveList(rest, to: file, permissions: 0o600)
      }
    }
  }

  private static let fileLock = NSLock()

  /// A clear of everything replaces what was waiting: it takes all of it anyway, a newer Dew's too. Otherwise what was
  /// waiting stays, the forgets this build can't read included (`KeptJSONFile`): a clear is never lost.
  static func append(_ forget: Pending, to file: URL) {
    fileLock.withLock {
      if forget.isEverything {
        guard let data = try? JSONEncoder().encode([forget]) else { return }
        try? data.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return
      }
      var pending = (try? Data(contentsOf: file)).flatMap { KeptJSONFile.decodeList(Pending.self, from: $0) } ?? []
      pending.append(forget)
      try? KeptJSONFile.saveList(pending, to: file, permissions: 0o600)
    }
  }
}

/// Keeps, searches and forgets what was read. Off the main actor.
public actor HindsightStore {
  let database: HindsightDatabase
  /// This store, as opened: what it removed goes back into it only (`Removed.store`).
  nonisolated let instance = UUID()

  /// Opens `database` (`HindsightDatabase.open` checked its key). An index made with another word-list version is
  /// rebuilt.
  public init(database: HindsightDatabase) throws {
    self.database = database
    try database.writer.write { db in
      if try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM meta WHERE key = 'words'") == 0 { try Self.writeMeta(db) }
    }
    try rebuildIndexIfNeeded()
  }

  private static func writeMeta(_ db: Database) throws {
    try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES ('words', ?)", arguments: [HindsightWords.version])
  }

  private static func deleteEverything(_ db: Database) throws {
    try db.execute(sql: "DELETE FROM capture; DELETE FROM captureWords; DELETE FROM capturePrefixes; DELETE FROM meta")
  }

  private nonisolated func rebuildIndexIfNeeded() throws {
    let version = try database.writer.read { db in try Int.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'words'") }
    guard version != HindsightWords.version else { return }
    try database.writer.write { db in
      try db.execute(sql: "DELETE FROM captureWords; DELETE FROM capturePrefixes")
      for row in try Row.fetchAll(db, sql: "SELECT id, content FROM capture") {
        guard let content = try? unpack(row["content"]) else { continue }
        try index(db, rowID: row["id"], title: content.title, text: content.text)
      }
      try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES ('words', ?)", arguments: [HindsightWords.version])
    }
    // The old words' segments go now rather than at the next tidy: a rebuild deletes every row of the index.
    try database.writer.write { db in
      try db.execute(sql: "INSERT INTO captureWords(captureWords) VALUES('optimize')")
      try db.execute(sql: "INSERT INTO capturePrefixes(capturePrefixes) VALUES('optimize')")
      try db.execute(sql: "DELETE FROM meta WHERE key = 'untidy'")
      try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES ('tidiedAt', ?)", arguments: [Date().timeIntervalSince1970])
    }
    if database.writer is DatabasePool { try database.writer.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) } }
  }

  // MARK: Keeping

  /// What `keep` did.
  public enum Kept: Equatable, Sendable {
    /// A new version of the page.
    case added
    /// Today's version of the page, replaced by this one (a page kept again the same day keeps only its latest).
    case replaced
    /// The same text as its latest version: only the time moved.
    case unchanged
  }

  /// Keeps `page`: a new version when its text changed since the last one on another day, else in place of today's.
  @discardableResult
  public func keep(_ page: HindsightPage, calendar: Calendar = .current,
                   shouldRecord: @Sendable () -> Bool = { true }) throws -> Kept {
    var text = page.text
    if text.count > HindsightRules.maximumCharacters { text = String(text.prefix(HindsightRules.maximumCharacters)) }
    let url = page.url.absoluteString
    let fingerprint = Self.fingerprint(text)
    // Instruction-like passages, counted here, off the main thread (`DewPageText.flags`).
    let flags = DewPageText.flags(in: text).count
    let site = AgentSite.site(of: page.url) ?? page.url.host ?? ""
    return try database.writer.write { db in
      guard shouldRecord() else { throw CancellationError() }
      let latest = try Row.fetchOne(db, sql: "SELECT id, uuid, capturedAt, fingerprint FROM capture WHERE url = ? ORDER BY capturedAt DESC LIMIT 1",
                                    arguments: [url])
      if let latest, latest["fingerprint"] as String == fingerprint {
        try db.execute(sql: "UPDATE capture SET capturedAt = ? WHERE id = ?", arguments: [page.capturedAt, latest["id"] as Int64])
        return .unchanged
      }
      let content = Content(title: page.title, text: text)
      if let latest, calendar.isDate(latest["capturedAt"] as Date, inSameDayAs: page.capturedAt) {
        let id: Int64 = latest["id"]
        try unindex(db, rowID: id)
        try db.execute(sql: """
          UPDATE capture SET capturedAt = ?, fingerprint = ?, characters = ?, flags = ?, hiddenBytes = ?, content = ? WHERE id = ?
          """, arguments: [page.capturedAt, fingerprint, text.count, flags, page.hiddenBytes, try pack(content), id])
        try index(db, rowID: id, title: content.title, text: content.text)
        return .replaced
      }
      let uuid = UUID().uuidString
      try db.execute(sql: """
        INSERT INTO capture (uuid, url, site, capturedAt, fingerprint, characters, flags, hiddenBytes, content)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, arguments: [uuid, url, site, page.capturedAt, fingerprint, text.count, flags, page.hiddenBytes, try pack(content)])
      try index(db, rowID: db.lastInsertedRowID, title: content.title, text: content.text)
      return .added
    }
  }

  /// A capture's title and text, compressed (LZFSE: page text takes about a third of the room).
  struct Content: Codable {
    var v = 1
    var title: String
    var text: String
    init(title: String, text: String) { self.title = title; self.text = text }
  }

  nonisolated func pack(_ content: Content) throws -> Data {
    let json = try JSONEncoder().encode(content)
    return (try? (json as NSData).compressed(using: .lzfse) as Data) ?? json
  }

  nonisolated func unpack(_ packed: Data) throws -> Content {
    let json = (try? (packed as NSData).decompressed(using: .lzfse) as Data) ?? packed
    return try JSONDecoder().decode(Content.self, from: json)
  }

  /// The same for the same text (whether a page changed since it was kept).
  static func fingerprint(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  /// A word as an FTS5 query term: quoted, so FTS5 reads it as words and never as its query syntax.
  nonisolated static func term(_ word: String) -> String { "\"" + word.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

  private nonisolated func index(_ db: Database, rowID: Int64, title: String, text: String) throws {
    let titleWords = HindsightWords.words(title)
    let bodyWords = HindsightWords.words(text)
    try db.execute(sql: "INSERT INTO captureWords (rowid, title, body) VALUES (?, ?, ?)",
                   arguments: [rowID, titleWords.joined(separator: " "), bodyWords.joined(separator: " ")])
    var beginnings = Set<String>()
    for word in Set(titleWords + bodyWords) { for p in HindsightWords.prefixes(of: word) { beginnings.insert(p) } }
    try db.execute(sql: "INSERT INTO capturePrefixes (rowid, p) VALUES (?, ?)",
                   arguments: [rowID, beginnings.joined(separator: " ")])
  }

  private nonisolated func unindex(_ db: Database, rowID: Int64) throws {
    try db.execute(sql: "DELETE FROM captureWords WHERE rowid = ?", arguments: [rowID])
    try db.execute(sql: "DELETE FROM capturePrefixes WHERE rowid = ?", arguments: [rowID])
  }

  // MARK: Searching

  /// Pages whose title or text has every word of the search (phrases in order, the last word as typed), best first:
  /// bm25 with the title counting more, nudged toward what was read lately. One result per address, its latest match.
  public func search(_ search: HindsightSearch, now: Date = Date()) throws -> [HindsightHit] {
    let query = HindsightWords.query(search.text)
    guard !query.isEmpty, search.limit > 0 else { return [] }
    var terms: [String] = query.phrases.map { Self.term($0.joined(separator: " ")) }
    terms += query.words.map(Self.term)
    var filters: [String] = []
    var arguments: [any DatabaseValueConvertible] = []
    // The word being typed: a short beginning from the beginnings' table (or the word itself), a longer one as an
    // FTS5 prefix of the words (few words share it, so the range is short).
    var partial: (sql: String, arguments: [any DatabaseValueConvertible])?
    if let word = query.partial {
      if word.count <= HindsightWords.prefixMaximum {
        partial = ("""
          (c.id IN (SELECT rowid FROM capturePrefixes WHERE capturePrefixes MATCH ?)
           OR c.id IN (SELECT rowid FROM captureWords WHERE captureWords MATCH ?))
          """, [Self.term(word), Self.term(word)])
      } else {
        partial = ("c.id IN (SELECT rowid FROM captureWords WHERE captureWords MATCH ?)", [Self.term(word) + "*"])
      }
    }
    var sql: String
    if terms.isEmpty, let partial {
      // Only a word being typed: the pages with a word starting so, latest first.
      sql = "SELECT c.id, c.uuid, c.url, c.capturedAt, c.flags, c.content, 0.0 AS rank FROM capture c WHERE " + partial.sql
      arguments += partial.arguments
    } else {
      sql = """
        SELECT c.id, c.uuid, c.url, c.capturedAt, c.flags, c.content, bm25(captureWords, 4.0, 1.0) AS rank
        FROM captureWords JOIN capture c ON c.id = captureWords.rowid WHERE captureWords MATCH ?
        """
      arguments.append(terms.joined(separator: " AND "))
      if let partial {
        filters.append(partial.sql)
        arguments += partial.arguments
      }
    }
    let (rangeFilters, rangeArguments) = Self.rangeFilters(search)
    filters += rangeFilters
    arguments += rangeArguments
    if !filters.isEmpty { sql += " AND " + filters.joined(separator: " AND ") }
    sql += " ORDER BY rank, c.capturedAt DESC LIMIT ?"
    arguments.append(search.limit * 4)
    let rows = try database.writer.read { db in try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments)) }

    var seen = Set<String>()
    // Each page's text, by version: the passages are made for the pages returned only, not every one looked at.
    var texts: [String: String] = [:]
    let words = query.allWords
    func scored(_ rows: [Row], allWords: Bool) -> [(hit: HindsightHit, score: Double)] {
      var scored: [(hit: HindsightHit, score: Double)] = []
      for row in rows {
        let url: String = row["url"]
        guard !seen.contains(url), let address = URL(string: url) else { continue }
        let uuid: String = row["uuid"]
        guard let content = try? unpack(row["content"]) else { continue }
        seen.insert(url)
        let capturedAt: Date = row["capturedAt"]
        let days = max(0, now.timeIntervalSince(capturedAt) / 86_400)
        let relevance = -(row["rank"] as Double? ?? 0)   // bm25 is lower for better
        let score = (relevance + 1) / (1 + days / 60)
        texts[uuid] = content.text
        let hit = HindsightHit(id: uuid, url: address, title: content.title, capturedAt: capturedAt, snippet: "",
                               matchesAllWords: allWords, flags: row["flags"] ?? 0)
        scored.append((hit, score))
      }
      return scored
    }
    let strict = scored(rows, allWords: true)
    var found = terms.isEmpty ? strict.map(\.hit) : strict.sorted { $0.score > $1.score }.map(\.hit)
    // Too few with every word: the pages with any of the words that say something, after them.
    let anyTerms = Self.anyWordTerms(query)
    if search.anyWord, found.count < search.limit, words.count >= 2, !anyTerms.isEmpty {
      var anySQL = """
        SELECT c.id, c.uuid, c.url, c.capturedAt, c.flags, c.content, bm25(captureWords, 4.0, 1.0) AS rank
        FROM captureWords JOIN capture c ON c.id = captureWords.rowid WHERE captureWords MATCH ?
        """
      var anyArguments: [any DatabaseValueConvertible] = [anyTerms.joined(separator: " OR ")]
      let (rangeFilters, rangeArguments) = Self.rangeFilters(search)
      if !rangeFilters.isEmpty { anySQL += " AND " + rangeFilters.joined(separator: " AND ") }
      anyArguments += rangeArguments
      anySQL += " ORDER BY rank, c.capturedAt DESC LIMIT ?"
      anyArguments.append(search.limit * 4)
      let anyRows = try database.writer.read { db in try Row.fetchAll(db, sql: anySQL, arguments: StatementArguments(anyArguments)) }
      found += scored(anyRows, allWords: false).sorted { $0.score > $1.score }.map(\.hit)
    }
    return found.prefix(search.limit).map { hit in
      var hit = hit
      hit.snippet = HindsightSnippet.make(texts[hit.id] ?? "", words: words)
      return hit
    }
  }

  /// A search's time range and sites, as filters on `capture c`.
  private static func rangeFilters(_ search: HindsightSearch) -> ([String], [any DatabaseValueConvertible]) {
    var filters: [String] = []
    var arguments: [any DatabaseValueConvertible] = []
    if let from = search.from { filters.append("c.capturedAt >= ?"); arguments.append(from) }
    if let until = search.until { filters.append("c.capturedAt <= ?"); arguments.append(until) }
    if !search.sites.isEmpty {
      filters.append("c.site IN (\(search.sites.map { _ in "?" }.joined(separator: ",")))")
      arguments += search.sites.map { $0.lowercased() }
    }
    return (filters, arguments)
  }

  /// The any-word fallback's terms: the search's words that say something (not "the", "how", "i"), a phrase's words one
  /// by one, and the word being typed as a beginning once it's 4 characters or more.
  static func anyWordTerms(_ query: HindsightWords.Query) -> [String] {
    var terms: [String] = []
    for word in query.phrases.flatMap({ $0 }) + query.words where !HindsightWords.isCommon(word) {
      let t = term(word)
      if !terms.contains(t) { terms.append(t) }
    }
    if let partial = query.partial, partial.count >= 4, !HindsightWords.isCommon(partial) { terms.append(term(partial) + "*") }
    return terms
  }

  /// Which of these versions are still kept (Dew Agent's "From what you read" quotes a passage only of those).
  public func kept(_ ids: [String]) throws -> Set<String> {
    guard !ids.isEmpty else { return [] }
    return try database.writer.read { db in
      let marks = ids.map { _ in "?" }.joined(separator: ",")
      return Set(try String.fetchAll(db, sql: "SELECT uuid FROM capture WHERE uuid IN (\(marks))", arguments: StatementArguments(ids)))
    }
  }

  /// A kept page, whole.
  public func read(_ id: String) throws -> HindsightPage? {
    try database.writer.read { db in
      guard let row = try Row.fetchOne(db, sql: "SELECT uuid, url, capturedAt, flags, hiddenBytes, content FROM capture WHERE uuid = ?", arguments: [id]),
            let url = URL(string: row["url"]) else { return nil }
      let content = try unpack(row["content"])
      return HindsightPage(url: url, title: content.title, text: content.text, capturedAt: row["capturedAt"], flags: row["flags"],
                           hiddenBytes: row["hiddenBytes"])
    }
  }

  /// The latest version of every kept page, newest first, `limit` at a time from `offset` (Export as Markdown).
  public func latestPages(limit: Int = .max, offset: Int = 0) throws -> [HindsightPage] {
    try database.writer.read { db in
      try Row.fetchAll(db, sql: """
        SELECT c.uuid, c.url, c.capturedAt, c.flags, c.hiddenBytes, c.content FROM capture c
        WHERE c.capturedAt = (SELECT MAX(capturedAt) FROM capture WHERE url = c.url) ORDER BY c.capturedAt DESC, c.id DESC
        LIMIT ? OFFSET ?
        """, arguments: [limit == .max ? -1 : limit, offset]).compactMap { row in
        guard let url = URL(string: row["url"]), let content = try? unpack(row["content"]) else { return nil }
        return HindsightPage(url: url, title: content.title, text: content.text, capturedAt: row["capturedAt"], flags: row["flags"],
                             hiddenBytes: row["hiddenBytes"])
      }
    }
  }

  /// The latest kept version of `url`'s page, if any ("What Hindsight kept").
  public func latest(for url: URL) throws -> String? {
    try database.writer.read { db in
      try String.fetchOne(db, sql: "SELECT uuid FROM capture WHERE url = ? ORDER BY capturedAt DESC LIMIT 1", arguments: [url.absoluteString])
    }
  }

  /// When the latest kept version of each of `urls`' pages was kept, for those it holds (Organize's local "Read <date>"
  /// note). Only dates: nothing of the page. A page it doesn't hold isn't in the answer (it may have
  /// been read before Hindsight was on, forgotten, or never kept), so its absence says nothing.
  public func lastKept(for urls: [URL]) throws -> [URL: Date] {
    try database.writer.read { db in
      var dates: [URL: Date] = [:]
      for url in urls where dates[url] == nil {
        let date = try Date.fetchOne(db, sql: "SELECT capturedAt FROM capture WHERE url = ? ORDER BY capturedAt DESC LIMIT 1",
                                     arguments: [url.absoluteString])
        if let date { dates[url] = date }
      }
      return dates
    }
  }

  /// SQLCipher's version on this store's connection; nil when its SQLite isn't SQLCipher.
  public func cipherVersion() throws -> String? {
    try database.writer.read { db in try String.fetchOne(db, sql: "PRAGMA cipher_version") }
  }

  /// How many pages are kept, and the bytes their rows hold (the file is somewhat larger: the index, free pages).
  public func stats() throws -> (pages: Int, versions: Int, bytes: Int) {
    try database.writer.read { db in
      let row = try Row.fetchOne(db, sql: "SELECT COUNT(DISTINCT url) AS pages, COUNT(*) AS versions, COALESCE(SUM(LENGTH(content)), 0) AS bytes FROM capture")
      return (row?["pages"] ?? 0, row?["versions"] ?? 0, row?["bytes"] ?? 0)
    }
  }

  // MARK: Forgetting

  /// What a forget took: how many versions and of which addresses, and for Undo (History's Remove) the rows as they
  /// were, in memory only. Only a forget of pages keeps the rows (`forget(urls:)`); a range, a site or the keep period
  /// takes them without reading their text, however many there are (Clear history of a large store).
  public struct Removed: Sendable, Equatable {
    struct Capture: Sendable, Equatable {
      var uuid: String, url: String, site: String, capturedAt: Date, fingerprint: String, characters: Int, flags: Int, hiddenBytes: Int
      var content: Data
    }
    var captures: [Capture] = []
    /// The store they came from (`HindsightStore.instance`): Undo puts them back only there, never into a store made
    /// since (Delete everything, or Hindsight turned off and on again, while History's Undo was still there).
    var store: UUID?
    /// The addresses of the pages it took, kept or not.
    var addresses: Set<String> = []
    /// How many versions it took, kept or not.
    var versions = 0
    public var isEmpty: Bool { versions == 0 }
    /// The addresses of the pages it took.
    public var urls: Set<URL> { Set(addresses.compactMap(URL.init(string:))) }
    public var count: Int { versions }
    public init() {}
  }

  /// An address as `hindsight-pending.json` keeps it.
  static func addressHash(_ url: String) -> String { SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined() }

  /// Every version of the pages whose addresses hash so (`HindsightLink`'s waiting clears).
  @discardableResult
  public func forget(addressHashes: Set<String>) throws -> Removed {
    guard !addressHashes.isEmpty else { return Removed() }
    let urls = try database.writer.read { db in try String.fetchAll(db, sql: "SELECT DISTINCT url FROM capture") }
      .filter { addressHashes.contains(Self.addressHash($0)) }
    guard !urls.isEmpty else { return Removed() }
    return try remove(where: "url IN (\(urls.map { _ in "?" }.joined(separator: ",")))", urls, keep: false)
  }

  /// A forget history asked for (`HindsightLink.Forget`).
  @discardableResult
  public func apply(_ forget: HindsightLink.Forget) throws -> Removed {
    switch forget {
    case let .range(from, until): return try self.forget(from: from, until: until)
    case let .urls(list): return try self.forget(urls: list.compactMap(URL.init(string:)))
    }
  }

  /// Every version of these pages goes, kept for Undo.
  @discardableResult
  public func forget(urls: [URL]) throws -> Removed {
    let list = urls.map(\.absoluteString)
    guard !list.isEmpty else { return Removed() }
    return try remove(where: "url IN (\(list.map { _ in "?" }.joined(separator: ",")))", list, keep: true)
  }

  /// Everything of these sites goes (registrable domains, as `AgentSite.site` gives them).
  @discardableResult
  public func forget(sites: [String]) throws -> Removed {
    let list = sites.map { $0.lowercased() }
    guard !list.isEmpty else { return Removed() }
    return try remove(where: "site IN (\(list.map { _ in "?" }.joined(separator: ",")))", list, keep: false)
  }

  /// What was read from `from` (nil: the start) until `until` (nil: now) goes.
  @discardableResult
  public func forget(from: Date?, until: Date?) throws -> Removed {
    switch (from, until) {
    case let (from?, until?): return try remove(where: "capturedAt >= ? AND capturedAt <= ?", [from, until], keep: false)
    case let (from?, nil): return try remove(where: "capturedAt >= ?", [from], keep: false)
    case let (nil, until?): return try remove(where: "capturedAt <= ?", [until], keep: false)
    case (nil, nil): return try remove(where: "1", [], keep: false)
    }
  }

  /// The keep period: text read before `before` goes. Returns how many versions went.
  @discardableResult
  public func prune(before: Date) throws -> Int {
    try remove(where: "capturedAt < ?", [before], keep: false).versions
  }

  /// How many pages have text read before `before` (Settings says so before a shorter period deletes it): pages by
  /// address, as forgetting a page and `stats` count them, so one read on five days is one, not five versions.
  public func count(before: Date) throws -> Int {
    try database.writer.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT url) FROM capture WHERE capturedAt < ?", arguments: [before]) ?? 0
    }
  }

  /// How many rows a forget takes at a time (`remove`).
  private var removalBatch = 500
  /// Tests: told each batch's size as it's unindexed, inside the forget's transaction; a throw there stands for a quit
  /// part-way.
  private var removalBatchTaken: (@Sendable (Int) throws -> Void)?

  func setRemovalBatch(_ size: Int, taken: (@Sendable (Int) throws -> Void)? = nil) {
    removalBatch = max(1, size)
    removalBatchTaken = taken
  }

  /// Unindexes and deletes the matching rows, `removalBatch` at a time, so a forget of a large store (Clear history)
  /// holds the matching ids and one batch's addresses, never every page's text: the text is read only with `keep`
  /// (History's Remove, for its Undo: the pages asked for, which it keeps anyway). The ids come first, from an index,
  /// and each batch's rows by id after, and the rows go once they're all unindexed: with a read left open, or the rows
  /// deleted between batches, FTS5 writes out what it holds at every statement, slower with every page forgotten (a
  /// 5,000-page clear took 27 s instead of 5.6). One transaction for all of it: a quit part-way rolls the whole forget
  /// back, so the store is never left half-cleared as if cleared, and history (cleared after it) still has what it had.
  private func remove(where condition: String, _ values: [any DatabaseValueConvertible], keep: Bool) throws -> Removed {
    let batch = removalBatch
    let taken = removalBatchTaken
    let columns = keep ? "id, uuid, url, site, capturedAt, fingerprint, characters, flags, hiddenBytes, content" : "id, url"
    let removed = try database.writer.write { db in
      var removed = Removed()
      removed.store = instance
      let ids = try Int64.fetchAll(db, sql: "SELECT id FROM capture WHERE \(condition)", arguments: StatementArguments(values))
      for start in stride(from: 0, to: ids.count, by: batch) {
        let chunk = Array(ids[start..<min(start + batch, ids.count)])
        let rows = try Row.fetchAll(db, sql: "SELECT \(columns) FROM capture WHERE id IN (\(chunk.map { _ in "?" }.joined(separator: ",")))",
                                    arguments: StatementArguments(chunk))
        for row in rows {
          try unindex(db, rowID: row["id"])
          removed.addresses.insert(row["url"])
          if keep {
            removed.captures.append(.init(uuid: row["uuid"], url: row["url"], site: row["site"], capturedAt: row["capturedAt"],
                                          fingerprint: row["fingerprint"], characters: row["characters"], flags: row["flags"],
                                          hiddenBytes: row["hiddenBytes"], content: row["content"]))
          }
        }
        removed.versions += rows.count
        try taken?(rows.count)
      }
      guard removed.versions > 0 else { return removed }
      try db.execute(sql: "DELETE FROM capture WHERE \(condition)", arguments: StatementArguments(values))
      // The index keeps the deleted rows' words until it's tidied: marked with the delete, so a crash can't lose it.
      try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES ('untidy', 1)")
      return removed
    }
    if removed.versions > 0 { scheduleCompaction() }
    return removed
  }

  // MARK: Compaction

  private var compaction: Task<Void, Never>?
  /// After a batch of forgets, how long until the WAL is written back.
  public var compactionDelay: TimeInterval = 2
  /// How often at most the index is rewritten without what was forgotten (`tidyIfDue`).
  public static let tidyEvery: TimeInterval = 86_400

  public func setCompactionDelay(_ delay: TimeInterval) { compactionDelay = delay }

  /// A couple of seconds after a batch of forgets: the WAL, which holds the deleted rows' old pages, is written back and
  /// emptied. The forgotten text is gone from the file then (its pages zeroed, `secure_delete`). Its words stay in the
  /// index's segments, marked deleted, until the next tidy: rewriting the whole index at every forget costs about its
  /// size in writes (1 s and 118 MB for one page of a 10,000-page index).
  private func scheduleCompaction() {
    compaction?.cancel()
    let delay = compactionDelay
    compaction = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
      guard !Task.isCancelled else { return }
      try? await self?.checkpoint()
    }
  }

  private func checkpoint() throws {
    guard database.writer is DatabasePool else { return }
    try database.writer.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
  }

  /// The index rewritten without what was forgotten, at most once a `tidyEvery` and only after a forget (the app asks
  /// while Dew isn't the active app). Returns whether it ran.
  @discardableResult
  public func tidyIfDue(now: Date = Date()) throws -> Bool {
    let (untidy, last) = try database.writer.read { db -> (Bool, Date?) in
      let untidy = try Int.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'untidy'") == 1
      let last = try Double.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'tidiedAt'").map(Date.init(timeIntervalSince1970:))
      return (untidy, last)
    }
    guard untidy, last.map({ now.timeIntervalSince($0) >= Self.tidyEvery }) ?? true else { return false }
    try compactNow()
    try database.writer.write { db in
      try db.execute(sql: "DELETE FROM meta WHERE key = 'untidy'")
      try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES ('tidiedAt', ?)", arguments: [now.timeIntervalSince1970])
    }
    return true
  }

  /// The index's segments merged without the deleted rows' words (FTS5 `optimize`), and the WAL written back and
  /// emptied. Freed pages are zeroed (`secure_delete`).
  public func compactNow() throws {
    try database.writer.write { db in
      try db.execute(sql: "INSERT INTO captureWords(captureWords) VALUES('optimize')")
      try db.execute(sql: "INSERT INTO capturePrefixes(capturePrefixes) VALUES('optimize')")
    }
    try checkpoint()
  }

  /// Undo of a forget: the rows come back, indexed again.
  public func restore(_ removed: Removed) throws {
    guard !removed.isEmpty, removed.store == instance else { return }
    try database.writer.write { db in
      for c in removed.captures {
        guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM capture WHERE uuid = ?", arguments: [c.uuid]) == 0,
              let content = try? unpack(c.content) else { continue }
        try db.execute(sql: """
          INSERT INTO capture (uuid, url, site, capturedAt, fingerprint, characters, flags, hiddenBytes, content)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          """, arguments: [c.uuid, c.url, c.site, c.capturedAt, c.fingerprint, c.characters, c.flags, c.hiddenBytes, c.content])
        try index(db, rowID: db.lastInsertedRowID, title: content.title, text: content.text)
      }
    }
  }

  /// Everything goes, and the file shrinks to match.
  public func forgetAll() throws {
    try database.writer.write { db in try Self.deleteEverything(db); try Self.writeMeta(db) }
    try compactNow()
    try database.writer.vacuum()
  }
}

/// The passage a result shows: around the first of the search's words the text has, cut at word edges. Hindsight keeps
/// pages as markdown (`dew text --markdown`), so the passage is made from the text as it reads (`plain`): no image tags,
/// links as their words, no bare addresses or markup. The kept text itself stays markdown (Dew Agent reads it whole), and
/// pages kept before this read the same.
public enum HindsightSnippet {
  public static let length = 220

  public static func make(_ text: String, words: [String]) -> String {
    let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
    func has<S: StringProtocol>(_ line: S) -> Bool { words.contains { line.range(of: $0, options: options) != nil } }
    let raw = text.split(whereSeparator: \.isNewline)
    // The first line with a word as it reads: the text is searched as it's kept, as it always was, and only a line with
    // a word in its markdown is cleaned to see whether the word is still there (cleaning takes markup away, so the
    // others can't have it; a word split by marks wasn't found before either).
    var hitLine: Int?
    var hit = ""
    var from = text.startIndex
    while hitLine == nil, from < text.endIndex,
          let next = words.lazy.compactMap({ text.range(of: $0, options: options, range: from..<text.endIndex) })
            .min(by: { $0.lowerBound < $1.lowerBound }) {
      // The line it's on: the first that ends after it.
      var low = 0
      var high = raw.count
      while low < high {
        let middle = (low + high) / 2
        if raw[middle].endIndex > next.lowerBound { high = middle } else { low = middle + 1 }
      }
      guard low < raw.count else { break }
      let clean = plain(raw[low])
      if has(clean) { hitLine = low; hit = clean } else { from = raw[low].endIndex }
    }
    // The lines around it, cleaned, as far as the passage reaches: a third of it before, all of it after.
    var before: [String] = []
    var after: [String] = []
    var next = 0
    if let hitLine {
      var lead = 0
      for line in raw[..<hitLine].reversed() where lead < length / 3 {
        let clean = plain(line)
        guard !clean.isEmpty else { continue }
        before.append(clean)
        lead += clean.count + 3
      }
      next = hitLine + 1
    }
    // From the word on: a word at the end of a long paragraph (one line) still gets the next ones after it.
    var reach = 0
    if hitLine != nil, let word = words.lazy.compactMap({ hit.range(of: $0, options: options) }).min(by: { $0.lowerBound < $1.lowerBound }) {
      reach = hit.distance(from: word.lowerBound, to: hit.endIndex)
    }
    for line in raw[next...] where reach <= length {
      let clean = plain(line)
      guard !clean.isEmpty else { continue }
      after.append(clean)
      reach += clean.count + 3
    }
    let flat = (before.reversed() + (hitLine == nil ? [] : [hit]) + after).joined(separator: " · ")
    guard !flat.isEmpty else { return "" }
    let found = words.lazy.compactMap { flat.range(of: $0, options: options) }.min { $0.lowerBound < $1.lowerBound }
    guard let found else { return clip(flat, from: flat.startIndex) }
    let lead = flat.distance(from: flat.startIndex, to: found.lowerBound)
    var start = flat.index(found.lowerBound, offsetBy: -min(lead, length / 3))
    if start > flat.startIndex, let space = flat[start..<found.lowerBound].firstIndex(of: " ") { start = flat.index(after: space) }
    return (start > flat.startIndex ? "…" : "") + clip(flat, from: start)
  }

  private static func clip(_ text: String, from start: String.Index) -> String {
    let rest = text[start...]
    guard rest.count > length else { return String(rest) }
    var end = rest.index(rest.startIndex, offsetBy: length)
    if let space = rest[rest.startIndex..<end].lastIndex(of: " ") { end = space }
    return String(rest[rest.startIndex..<end]) + "…"
  }

  /// A line of the kept markdown as it reads: heading, quote, list and definition marks, rules, table rules, code fences
  /// and a card's `[link](address)` line gone; images gone whole (`![alt](address)`, `![alt]`); links as their words;
  /// bare addresses gone, with the punctuation after them; emphasis, strike and code marks gone; table bars as spaces;
  /// escapes (`\*`) as the character, `&lt;` as `<`. Read as UTF-8: every mark is ASCII, and the bytes of any other
  /// character are never one, so they pass as they are.
  static func plain<S: StringProtocol>(_ line: S) -> String {
    let bytes = Array(line.utf8)
    var i = 0
    var end = bytes.count
    while i < end, bytes[i] == B.space || bytes[i] == B.tab { i += 1 }
    while end > i, bytes[end - 1] == B.space || bytes[end - 1] == B.tab { end -= 1 }
    // The line's own marks: a quote's `>`s, then a list item's `- ` / `1. ` or a definition's `: `, a heading's `#`s.
    func skipSpaces() { while i < end, bytes[i] == B.space { i += 1 } }
    while i < end, bytes[i] == B.greater { i += 1; skipSpaces() }
    if i + 1 < end, [B.dash, B.plus, B.star, B.colon].contains(bytes[i]), bytes[i + 1] == B.space {
      i += 2
    } else {
      var digits = i
      while digits < end, (B.zero...B.nine).contains(bytes[digits]) { digits += 1 }
      if digits > i, digits - i <= 9, digits + 1 < end, bytes[digits] == B.dot || bytes[digits] == B.rightParen,
         bytes[digits + 1] == B.space { i = digits + 2 }
    }
    skipSpaces()
    var hashes = i
    while hashes < end, bytes[hashes] == B.hash { hashes += 1 }
    if hashes > i, hashes - i <= 6, hashes == end || bytes[hashes] == B.space { i = hashes; skipSpaces() }
    let rest = bytes[i..<end]
    guard !rest.isEmpty else { return "" }
    // A rule, a table's rule, a code fence, or a card's own `[link](address)` line: nothing to read.
    if rest.allSatisfy({ "-|:= ".utf8.contains($0) }) || rest.starts(with: "```".utf8) || rest.starts(with: "~~~".utf8) { return "" }
    if rest.starts(with: "[link](".utf8), rest.firstIndex(of: B.rightParen) == end - 1 { return "" }
    var out: [UInt8] = []
    out.reserveCapacity(rest.count)
    inline(rest, into: &out)
    while out.last == B.space { out.removeLast() }
    return String(decoding: out, as: UTF8.self)
  }

  private enum B {
    static let space = UInt8(ascii: " "), tab = UInt8(ascii: "\t"), greater = UInt8(ascii: ">"), dash = UInt8(ascii: "-")
    static let plus = UInt8(ascii: "+"), star = UInt8(ascii: "*"), colon = UInt8(ascii: ":"), zero = UInt8(ascii: "0")
    static let nine = UInt8(ascii: "9"), dot = UInt8(ascii: "."), hash = UInt8(ascii: "#"), backslash = UInt8(ascii: "\\")
    static let bang = UInt8(ascii: "!"), leftBracket = UInt8(ascii: "["), rightBracket = UInt8(ascii: "]")
    static let leftParen = UInt8(ascii: "("), rightParen = UInt8(ascii: ")"), backtick = UInt8(ascii: "`")
    static let tilde = UInt8(ascii: "~"), bar = UInt8(ascii: "|"), ampersand = UInt8(ascii: "&"), less = UInt8(ascii: "<")
    /// ASCII punctuation and symbols: what markdown escapes.
    static func isMark(_ b: UInt8) -> Bool { (0x21...0x2F).contains(b) || (0x3A...0x40).contains(b) || (0x5B...0x60).contains(b) || (0x7B...0x7E).contains(b) }
    static func isSentenceEnd(_ b: UInt8) -> Bool { ".,;:!?".utf8.contains(b) }
  }

  /// A space, unless the passage is empty or already ends in one.
  private static func space(_ out: inout [UInt8]) {
    if let last = out.last, last != B.space { out.append(B.space) }
  }

  private static func inline(_ chars: ArraySlice<UInt8>, into out: inout [UInt8]) {
    var i = chars.startIndex
    while i < chars.endIndex {
      let c = chars[i]
      if c == B.backslash {
        // An escaped character is itself; a lone one at the end is a hard break.
        if i + 1 < chars.endIndex, B.isMark(chars[i + 1]) {
          out.append(chars[i + 1])
          i += 2
        } else {
          if i + 1 < chars.endIndex { out.append(c) }
          i += 1
        }
        continue
      }
      if c == B.bang, i + 1 < chars.endIndex, chars[i + 1] == B.leftBracket, let close = closing(chars, from: i + 1) {
        // An image: gone, its address and its alt words both (the alt is how it looks, not what the page says).
        i = close + 1
        if i < chars.endIndex, chars[i] == B.leftParen, let end = chars[i...].firstIndex(of: B.rightParen) { i = end + 1 }
        space(&out)
        continue
      }
      if c == B.leftBracket, let close = closing(chars, from: i), close + 1 < chars.endIndex, chars[close + 1] == B.leftParen,
         let end = chars[(close + 1)...].firstIndex(of: B.rightParen) {
        // A link: its words (an image in it goes as above).
        inline(chars[(i + 1)..<close], into: &out)
        i = end + 1
        continue
      }
      if startsAddress(chars, at: i) {
        // To the next space, less the punctuation that ends the sentence after it (and the `)` of `(address)`, which
        // goes with its `(`).
        let inParens = i > chars.startIndex && chars[i - 1] == B.leftParen
        var end = i
        while end < chars.endIndex, chars[end] != B.space { end += 1 }
        while end > i, B.isSentenceEnd(chars[end - 1]) || (inParens && chars[end - 1] == B.rightParen) {
          end -= 1
          if chars[end] == B.rightParen { break }
        }
        if inParens, end < chars.endIndex, chars[end] == B.rightParen, out.last == B.leftParen {
          out.removeLast()
          end += 1
        }
        i = end
        if i < chars.endIndex, B.isSentenceEnd(chars[i]) {
          while out.last == B.space { out.removeLast() }
        } else {
          space(&out)
        }
        continue
      }
      if c == B.star || c == B.backtick || (c == B.tilde && i + 1 < chars.endIndex && chars[i + 1] == B.tilde) {
        // Emphasis, code and strike marks (`_` the reader escapes where it isn't in a word, so a bare one is a word's).
        i += c == B.tilde ? 2 : 1
        continue
      }
      if c == B.space || c == B.bar {
        space(&out)
        i += 1
        continue
      }
      if c == B.ampersand, chars[i...].starts(with: "&lt;".utf8) {
        out.append(B.less)
        i += 4
        continue
      }
      out.append(c)
      i += 1
    }
  }

  /// The `]` that closes the `[` at `open`, past escapes and nested brackets on the line.
  private static func closing(_ chars: ArraySlice<UInt8>, from open: Int) -> Int? {
    var depth = 0
    var i = open
    while i < chars.endIndex {
      switch chars[i] {
      case B.backslash: i += 1
      case B.leftBracket: depth += 1
      case B.rightBracket:
        depth -= 1
        if depth == 0 { return i }
      default: break
      }
      i += 1
    }
    return nil
  }

  /// A bare address starting here: `http://`, `https://` or `www.` at the start of a word.
  private static func startsAddress(_ chars: ArraySlice<UInt8>, at i: Int) -> Bool {
    guard chars[i] == UInt8(ascii: "h") || chars[i] == UInt8(ascii: "w"),
          i == chars.startIndex || chars[i - 1] == B.space || chars[i - 1] == B.leftParen else { return false }
    let rest = chars[i...]
    return rest.starts(with: "https://".utf8) || rest.starts(with: "http://".utf8) || rest.starts(with: "www.".utf8)
  }
}
