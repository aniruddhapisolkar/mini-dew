import Foundation
import GRDB
import os

/// One record's live sync state as stored (`liveRecord`): the server's row as last seen, this Mac's changes not
/// confirmed yet, the fields an open page kept, and whether the record is one this Mac couldn't make.
public struct LiveRecordRow: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "liveRecord"
  /// `LiveRecordKey.string`.
  public var key: String
  public var base: String?
  public var pending: String?
  public var held: String?
  public var unapplied: Bool
  /// What the model showed of an unapplied record before its row came (`LiveSyncState.shown`).
  public var shown: String?
}

/// Live sync's account, epoch and cursor (`liveMeta`).
public struct LiveMetaRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "liveMeta"
  public var key: String
  public var value: String?

  public init(key: String, value: String?) {
    self.key = key
    self.value = value
  }

  public static let account = "account"
  public static let epoch = "epoch"
  public static let cursor = "cursor"
  public static let joining = "joining"
  /// `LiveSyncState.resetHere` ("1") and `afterReset` (ms).
  public static let resetHere = "resetHere"
  public static let afterReset = "afterReset"
  /// `LiveSyncState.commandsJoined` ("1").
  public static let commandsJoined = "commandsJoined"
  /// `LiveSyncState.shelvesJoined` ("1").
  public static let shelvesJoined = "shelvesJoined"
  /// `LiveSyncState.webextJoined` ("1").
  public static let webextJoined = "webextJoined"
  /// `LiveSyncState.webextUnion` ("1").
  public static let webextUnion = "webextUnion"
  /// `LiveSyncState.siteSearchJoined` ("1").
  public static let siteSearchJoined = "siteSearchJoined"
  /// `LiveSyncState.wireFormat` (nil: 0).
  public static let wireFormat = "wireFormat"
  /// The workspaces another Mac turned incognito, kept here unsynced (`LiveSyncState.detached`), comma-separated.
  public static let detached = "detached"
  /// `LiveSyncState.cookiesCleared` (ms) and `cookiesLost` (a JSON list of keys).
  public static let cookiesCleared = "cookiesCleared"
  public static let cookiesLost = "cookiesLost"
  /// `LiveSyncState.historyKeys`, as JSON (nil: nothing known).
  public static let historyKeys = "historyKeys"
  /// `"<sets> <cursor>"`: how many of `AppDatabase.learnedRecordSets` the build that last moved the cursor knew, and the
  /// cursor it left. Written with the cursor, so a cursor that moved without it was moved by a build from before it.
  public static let learned = "learned"
}

/// The live sync state a change batch writes, in its transaction (`ChangeBatch.live`).
public struct LiveStateWrites: Sendable, Equatable {
  /// Every row goes first (a join, another account).
  public var replaceAll = false
  public var rows: [LiveRecordRow] = []
  public var deleteKeys: [String] = []
  public var meta: [LiveMetaRecord] = []

  public var isEmpty: Bool { !replaceAll && rows.isEmpty && deleteKeys.isEmpty && meta.isEmpty }

  public func apply(_ db: Database) throws {
    if replaceAll {
      _ = try LiveRecordRow.deleteAll(db)
      _ = try LiveMetaRecord.deleteAll(db)
    }
    for key in deleteKeys { _ = try LiveRecordRow.deleteOne(db, key: key) }
    for row in rows { try row.upsert(db) }
    for m in meta { try m.upsert(db) }
  }
}

/// Live sync's state for the signed-in account (`LiveSyncState`), kept in memory on the main actor, where the model
/// is, and saved in the database with the change batch that follows each change (`SessionStore`'s write): a record's row
/// when its state changed, the cursor when it moved. Loaded when live sync starts; another account's state is dropped.
@MainActor
public final class LiveSyncLedger {
  public private(set) var state = LiveSyncState()
  public let accountID: UUID
  /// How many of `AppDatabase.learnedRecordSets` this build applies (fewer only in tests, as an older build).
  public let learned: Int
  private var dirty = Set<String>()
  private var replaceAll = false
  private var metaDirty = false

  public init(accountID: UUID, state: LiveSyncState = LiveSyncState(), replaceAll: Bool = false,
              learned: Int = AppDatabase.learnedRecordSets.count) {
    self.accountID = accountID
    self.learned = learned
    self.state = state
    self.replaceAll = replaceAll
    metaDirty = replaceAll
  }

  /// The state saved for `accountID` (an empty one, replacing what's there, for another account's or none).
  /// `learned`: how many of `AppDatabase.learnedRecordSets` this build applies. The records of the sets the build that
  /// moved the cursor last didn't know are applied again first (`applyLearnedAgain`).
  public nonisolated static func load(accountID: UUID, from database: AppDatabase,
                                      learned: Int = AppDatabase.learnedRecordSets.count) async throws -> (state: LiveSyncState, fresh: Bool) {
    await applyLearnedAgain(accountID: accountID, in: database, learned: learned)
    return try await database.writer.read { db in
      let meta = Dictionary(try LiveMetaRecord.fetchAll(db).map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
      guard meta[LiveMetaRecord.account] == accountID.uuidString else { return (LiveSyncState(), true) }
      var state = LiveSyncState()
      state.epoch = (meta[LiveMetaRecord.epoch] ?? nil).flatMap { Int($0) }
      state.cursor = (meta[LiveMetaRecord.cursor] ?? nil).flatMap { Int($0) } ?? 0
      let joining = meta[LiveMetaRecord.joining] ?? nil
      state.joining = joining != nil
      state.joinedFresh = joining == "fresh"
      state.resetHere = (meta[LiveMetaRecord.resetHere] ?? nil) == "1"
      state.afterReset = (meta[LiveMetaRecord.afterReset] ?? nil).flatMap { Double($0) }
      state.commandsJoined = (meta[LiveMetaRecord.commandsJoined] ?? nil) == "1"
      state.shelvesJoined = (meta[LiveMetaRecord.shelvesJoined] ?? nil) == "1"
      state.webextJoined = (meta[LiveMetaRecord.webextJoined] ?? nil) == "1"
      state.webextUnion = (meta[LiveMetaRecord.webextUnion] ?? nil) == "1"
      state.siteSearchJoined = (meta[LiveMetaRecord.siteSearchJoined] ?? nil) == "1"
      state.wireFormat = (meta[LiveMetaRecord.wireFormat] ?? nil).flatMap { Int($0) } ?? 0
      state.detached = Set(((meta[LiveMetaRecord.detached] ?? nil) ?? "").split(separator: ",").map(String.init))
      let decoder = JSONDecoder()
      if let keys = (meta[LiveMetaRecord.historyKeys] ?? nil).flatMap({ try? decoder.decode(LiveSyncState.HistoryKeys.self, from: Data($0.utf8)) }) {
        state.historyKeys = keys
      }
      state.cookiesCleared = (meta[LiveMetaRecord.cookiesCleared] ?? nil).flatMap { Double($0) }
      if let lost = (meta[LiveMetaRecord.cookiesLost] ?? nil).flatMap({ try? decoder.decode(Set<String>.self, from: Data($0.utf8)) }) {
        state.cookiesLost = lost
      }
      for row in try LiveRecordRow.fetchAll(db) {
        if let base = row.base.flatMap({ try? decoder.decode(LiveSyncState.Base.self, from: Data($0.utf8)) }) { state.base[row.key] = base }
        if let pending = row.pending.flatMap({ try? decoder.decode(LiveSyncState.Pending.self, from: Data($0.utf8)) }) {
          state.pending[row.key] = pending
        }
        if let held = row.held.flatMap({ try? decoder.decode(LiveFields.self, from: Data($0.utf8)) }) { state.held[row.key] = held }
        if row.unapplied { state.unapplied.insert(row.key) }
        if let shown = row.shown.flatMap({ try? decoder.decode(LiveFields.self, from: Data($0.utf8)) }) { state.shown[row.key] = shown }
      }
      return (state, false)
    }
  }

  /// Before the state is read, so its rows come back unapplied: an older build ran on this data since this one did
  /// (another copy opened for a while) and took in rows of what it didn't know, and left them marked applied. The
  /// migrations that apply them for an update ran before it did, and don't run again. This build's stamp is written
  /// when there's none, or with what it applied again; a newer build's stays (an older one opened without syncing took
  /// nothing in), and `takeWrites` writes this build's once the cursor moves.
  /// Its own write: when it fails (a full disk), it's logged and the state loads as it is, the stamp unchanged, so the
  /// next launch tries again. Never a failed load, which starts live sync over (a join: what wasn't sent yet is lost).
  nonisolated static func applyLearnedAgain(accountID: UUID, in database: AppDatabase, learned: Int) async {
    do {
      try await database.writer.write { db in
        let meta = Dictionary(try LiveMetaRecord.fetchAll(db).map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        guard meta[LiveMetaRecord.account] == accountID.uuidString else { return }
        let cursor = (meta[LiveMetaRecord.cursor] ?? nil).flatMap { Int($0) } ?? 0
        let stored = meta[LiveMetaRecord.learned] ?? nil
        if let from = learnedSince(stored, cursor: cursor) {
          guard from < learned else { return }
          for keys in AppDatabase.learnedRecordSets[from..<learned] { try AppDatabase.applyLearnedRecords(db, keys: keys) }
        }
        try LiveMetaRecord(key: LiveMetaRecord.learned, value: "\(learned) \(cursor)").upsert(db)
      }
    } catch {
      Logger(subsystem: "com.dewbrowser.macos", category: "live-sync")
        .error("applying again what an older build took in failed (next launch tries again): \(String(describing: error), privacy: .public)")
    }
  }

  /// The first of `AppDatabase.learnedRecordSets` the build that moved the cursor last didn't know, from its stamp
  /// (`LiveMetaRecord.learned`): 0 when the cursor moved since it (a build from before the stamp: it may know none of
  /// them, so all are applied again; the server's copy of a record this Mac's build didn't apply is the one to take).
  /// Nil without a stamp: the first launch of a build that writes it, after builds that knew what they took in.
  nonisolated static func learnedSince(_ stamp: String?, cursor: Int) -> Int? {
    guard let stamp else { return nil }
    let parts = stamp.split(separator: " ").compactMap { Int($0) }
    guard parts.count == 2, parts[1] == cursor else { return 0 }
    return parts[0]
  }

  /// Changes the state; `body` returns the keys whose records' state it changed (the epoch and cursor are compared).
  @discardableResult
  public func mutate<T>(_ body: (inout LiveSyncState) -> (keys: Set<String>, result: T)) -> T {
    let epoch = state.epoch, cursor = state.cursor, joining = (state.joining, state.joinedFresh), detached = state.detached
    let reset = (state.resetHere, state.afterReset), joined = (state.commandsJoined, state.shelvesJoined, state.webextJoined, state.webextUnion, state.siteSearchJoined)
    let historyKeys = state.historyKeys, wireFormat = state.wireFormat, cookies = (state.cookiesCleared, state.cookiesLost)
    let unapplied = state.unapplied, shown = Set(state.shown.keys)
    let (keys, result) = body(&state)
    dirty.formUnion(keys)
    dirty.formUnion(unapplied.symmetricDifference(state.unapplied))
    dirty.formUnion(shown.symmetricDifference(state.shown.keys))
    if state.epoch != epoch || state.cursor != cursor || (state.joining, state.joinedFresh) != joining || state.detached != detached
      || state.resetHere != reset.0 || state.afterReset != reset.1 || (state.commandsJoined, state.shelvesJoined, state.webextJoined, state.webextUnion, state.siteSearchJoined) != joined
      || state.historyKeys != historyKeys || state.wireFormat != wireFormat || state.cookiesCleared != cookies.0 || state.cookiesLost != cookies.1 {
      metaDirty = true
    }
    return result
  }

  public func mutate(_ body: (inout LiveSyncState) -> Set<String>) {
    mutate { state -> (keys: Set<String>, result: Void) in (body(&state), ()) }
  }

  /// Starts over from `state` (a join): every row is written again.
  public func replace(with state: LiveSyncState) {
    self.state = state
    replaceAll = true
    metaDirty = true
    dirty = Set(state.base.keys).union(state.pending.keys).union(state.held.keys).union(state.unapplied)
  }

  public var hasWrites: Bool { replaceAll || metaDirty || !dirty.isEmpty }

  /// `writes` (from `takeWrites`) weren't saved: their rows and meta are written again with the next batch, as the state
  /// is then.
  public func markUnsaved(_ writes: LiveStateWrites) {
    if writes.replaceAll {
      replaceAll = true
      dirty.formUnion(Set(state.base.keys).union(state.pending.keys).union(state.held.keys).union(state.unapplied))
    }
    dirty.formUnion(writes.rows.map(\.key))
    dirty.formUnion(writes.deleteKeys)
    if writes.replaceAll || !writes.meta.isEmpty { metaDirty = true }
  }

  /// What changed since the last call, as rows.
  public func takeWrites() -> LiveStateWrites? {
    guard hasWrites else { return nil }
    var writes = LiveStateWrites()
    writes.replaceAll = replaceAll
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    func json<T: Encodable>(_ value: T?) -> String? { value.flatMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) } }
    for key in dirty.sorted() {
      let base = state.base[key], pending = state.pending[key], held = state.held[key], unapplied = state.unapplied.contains(key)
      if base == nil && pending == nil && held == nil && !unapplied {
        if !replaceAll { writes.deleteKeys.append(key) }
      } else {
        writes.rows.append(LiveRecordRow(key: key, base: json(base), pending: json(pending), held: json(held), unapplied: unapplied,
                                         shown: json(state.shown[key])))
      }
    }
    if metaDirty {
      writes.meta = [LiveMetaRecord(key: LiveMetaRecord.account, value: accountID.uuidString),
                     LiveMetaRecord(key: LiveMetaRecord.epoch, value: state.epoch.map(String.init)),
                     LiveMetaRecord(key: LiveMetaRecord.cursor, value: String(state.cursor)),
                     LiveMetaRecord(key: LiveMetaRecord.joining, value: state.joining ? (state.joinedFresh ? "fresh" : "yes") : nil),
                     LiveMetaRecord(key: LiveMetaRecord.detached, value: state.detached.isEmpty ? nil : state.detached.sorted().joined(separator: ",")),
                     LiveMetaRecord(key: LiveMetaRecord.resetHere, value: state.resetHere ? "1" : nil),
                     LiveMetaRecord(key: LiveMetaRecord.afterReset, value: state.afterReset.map { String(Int($0)) }),
                     LiveMetaRecord(key: LiveMetaRecord.commandsJoined, value: state.commandsJoined ? "1" : nil),
                     LiveMetaRecord(key: LiveMetaRecord.shelvesJoined, value: state.shelvesJoined ? "1" : nil),
                     LiveMetaRecord(key: LiveMetaRecord.webextJoined, value: state.webextJoined ? "1" : nil),
                     LiveMetaRecord(key: LiveMetaRecord.webextUnion, value: state.webextUnion ? "1" : nil),
                     LiveMetaRecord(key: LiveMetaRecord.siteSearchJoined, value: state.siteSearchJoined ? "1" : nil),
                     LiveMetaRecord(key: LiveMetaRecord.wireFormat, value: state.wireFormat == 0 ? nil : String(state.wireFormat)),
                     LiveMetaRecord(key: LiveMetaRecord.cookiesCleared, value: state.cookiesCleared.map { String(Int($0)) }),
                     LiveMetaRecord(key: LiveMetaRecord.cookiesLost, value: state.cookiesLost.isEmpty ? nil : json(state.cookiesLost.sorted())),
                     LiveMetaRecord(key: LiveMetaRecord.historyKeys,
                                    value: state.historyKeys == LiveSyncState.HistoryKeys() ? nil : json(state.historyKeys)),
                     LiveMetaRecord(key: LiveMetaRecord.learned, value: "\(learned) \(state.cursor)")]
    }
    dirty.removeAll()
    replaceAll = false
    metaDirty = false
    return writes
  }
}
