import Foundation

/// Records and fields under the names they had before sync formats 1 and 2, read as their names now. Until format 1 a
/// favorite was a record of `applet`, a page's, folder's or favorite's pin its `locked` and `lockedUrl` fields, and three
/// of the account's settings and some command ids had the old words (`EarlierNames`). Until format 2 Dew Agent's settings
/// record, its AI switches' fields and Set Up with Dew's remap had Dew Agent's earlier names, known here only by their
/// digests (`EarlierNames.agentID`, `.agentSwitches`, `.commandIDsByDigest`); a thread's kind and title source, a drawn
/// symbol's maker and the Ask Dew button's token had its earlier id too, which their readers take as theirs now. They
/// still come in: from the account's rows a Mac on a later format hasn't moved yet, and from a version history restore
/// of a copy made before.
///
/// The first Mac on format 1 moves them as it diffs (`LiveSyncRecords.structure` names the old collection, so a record
/// there is one this Mac no longer has, and goes): it sends each favorite under `favorite` and deletes it under `applet`,
/// a remap likewise. So for a while the account can hold both keys of one item, and a pull can bring the old key's
/// delete before, with or after the new key's record. One rule keeps that from losing anything: an item is there while
/// either of its keys is a live row on the server. A delete of one key goes to the model only when the other isn't live.
///
/// A Mac moves only once the server knows format 1 (`LiveSyncFormat.wire`). Until then it writes format 1's names before
/// (`wire`), as an older Dew does, and nothing here moves. Format 2's names before are never written: a Mac sends
/// nothing of its own until it writes format 2 (`LiveSyncService`), so the names now go up only behind the raise.
public enum LiveSyncNames {
  /// A record's key in `format`: under format 0, a favorite under `applet` and a remap of a renamed command under its id
  /// before; under format 1, as it is.
  public static func wire(_ key: LiveRecordKey, format: Int) -> LiveRecordKey {
    guard format < 1 else { return key }
    if key.collection == LiveSyncRecords.favorite { return LiveRecordKey(EarlierNames.favoriteCollection, key.id) }
    if key.collection == LiveSyncRecords.remap, let id = commandIDsBefore[key.id] { return LiveRecordKey(LiveSyncRecords.remap, id) }
    return key
  }

  /// A record's fields in `format`, for a record of `collection` (its collection now): under format 0, the pin's and
  /// the settings' fields under their names before.
  public static func wire(_ fields: LiveFields, in collection: String, format: Int) -> LiveFields {
    guard format < 1 else { return fields }
    let renamed = renamedFields(collection)
    guard !renamed.isEmpty else { return fields }
    var out = fields
    for (old, now) in renamed {
      guard let value = out.removeValue(forKey: now) else { continue }
      out[old] = value
    }
    return out
  }

  /// Records (or nil, for an item that has none) in `format`.
  public static func wire(_ records: [LiveRecordKey: LiveFields?], format: Int) -> [LiveRecordKey: LiveFields?] {
    guard format < 1 else { return records }
    var out: [LiveRecordKey: LiveFields?] = [:]
    for (key, fields) in records { out[wire(key, format: format)] = fields.map { wire($0, in: key.collection, format: format) } }
    return out
  }

  public static func wire(_ records: [LiveRecordKey: LiveFields], format: Int) -> [LiveRecordKey: LiveFields] {
    guard format < 1 else { return records }
    var out: [LiveRecordKey: LiveFields] = [:]
    for (key, fields) in records { out[wire(key, format: format)] = wire(fields, in: key.collection, format: format) }
    return out
  }

  /// What the model didn't take of a plan under the names now, in `format`: fields an open page kept, and records it
  /// couldn't make, by the keys the state has them under.
  public static func wire(_ result: LiveApplyResult, format: Int) -> LiveApplyResult {
    guard format < 1 else { return result }
    var out = result
    out.declined = [:]
    for (key, fields) in result.declined {
      let renamed = renamedFields(key.collection)
      let before = Dictionary(uniqueKeysWithValues: renamed.map { ($0.value, $0.key) })
      out.declined[wire(key, format: format), default: []].formUnion(fields.map { before[$0] ?? $0 })
    }
    out.failed = Set(result.failed.map { wire($0, format: format) })
    return out
  }

  /// The pin and favorite commands' ids before, by their id now (`EarlierNames.pinAndFavoriteCommandIDs`).
  static let commandIDsBefore = Dictionary(EarlierNames.pinAndFavoriteCommandIDs.map { ($0.value, $0.key) }) { first, _ in first }

  /// The key now of a record under a name from before.
  public static func current(_ key: LiveRecordKey) -> LiveRecordKey {
    if key.collection == EarlierNames.favoriteCollection { return LiveRecordKey(LiveSyncRecords.favorite, key.id) }
    if key.collection == LiveSyncRecords.remap,
       let id = EarlierNames.commandIDs[key.id] ?? EarlierNames.now(key.id, in: EarlierNames.commandIDsByDigest) {
      return LiveRecordKey(LiveSyncRecords.remap, id)
    }
    if key.collection == LiveSyncRecords.settings, EarlierNames.matches(key.id, EarlierNames.agentID) {
      return LiveRecordKey(LiveSyncRecords.settings, LiveSyncRecords.dewAgentID)
    }
    return key
  }

  /// The keys from before that name the same item as `key` (a key now). Format 2's are known only by their digests, so
  /// they're the ones among `keys` (the state's rows, a plan's) that name it.
  static func earlier(_ key: LiveRecordKey) -> [LiveRecordKey] { earlier(key, among: [String]()) }

  static func earlier(_ key: LiveRecordKey, among keys: some Sequence<String>) -> [LiveRecordKey] {
    var out: [LiveRecordKey]
    switch key.collection {
    case LiveSyncRecords.favorite: out = [LiveRecordKey(EarlierNames.favoriteCollection, key.id)]
    case LiveSyncRecords.remap: out = EarlierNames.commandIDs.filter { $0.value == key.id }.map { LiveRecordKey(LiveSyncRecords.remap, $0.key) }
    default: out = []
    }
    guard hasEarlierKeysByDigest(key) else { return out }
    let prefix = key.collection + "/"
    for k in keys where k.hasPrefix(prefix) {
      guard let other = LiveRecordKey(string: k), other != key, current(other) == key, !out.contains(other) else { continue }
      out.append(other)
    }
    return out
  }

  /// Whether `key` (a key now) had a key before, known only by its digest: Dew Agent's settings record, and the remaps of
  /// the commands in `EarlierNames.commandIDsByDigest`.
  static func hasEarlierKeysByDigest(_ key: LiveRecordKey) -> Bool {
    key == LiveRecordKey(LiveSyncRecords.settings, LiveSyncRecords.dewAgentID)
      || key.collection == LiveSyncRecords.remap && EarlierNames.commandIDsByDigest.values.contains(key.id)
  }

  /// The keys from before of `key` among the state's rows (`earlier(_:among:)`).
  static func earlier(_ key: LiveRecordKey, in state: LiveSyncState) -> [LiveRecordKey] { earlier(key, among: state.base.keys) }

  /// A collection's fields before format 1, with their names now.
  static func renamedFields(_ collection: String) -> [String: String] {
    switch collection {
    case LiveSyncRecords.page, LiveSyncRecords.folder, LiveSyncRecords.favorite, EarlierNames.favoriteCollection: return EarlierNames.pinFields
    case LiveSyncRecords.settings: return EarlierNames.settingFields
    default: return [:]
    }
  }

  /// A field's name now, for its name before in a record of `collection` (format 1's, or format 2's by digest); nil for a
  /// name that's no field's before.
  static func fieldNow(_ field: String, in collection: String) -> String? {
    if let now = renamedFields(collection)[field] { return now }
    guard collection == LiveSyncRecords.settings else { return nil }
    return EarlierNames.now(field, in: EarlierNames.agentSwitches)
  }

  /// The name before of a field now, in a record of `collection`, among `names` (a row's fields).
  static func earlierField(_ field: String, in collection: String, among names: some Sequence<String>) -> String? {
    if let old = renamedFields(collection).first(where: { $0.value == field })?.key { return old }
    guard collection == LiveSyncRecords.settings, EarlierNames.agentSwitches.values.contains(field) else { return nil }
    return names.first { $0 != field && fieldNow($0, in: collection) == field }
  }

  /// A record's fields under their names now. A field's name before counts only where the row (`times`) has no newer
  /// or as new a value under its name now, whether or not that one is given here (a field this Mac has a change of
  /// waiting isn't): a row a Mac on format 1 has moved keeps the old field, older than the new one, for good. With no
  /// times known, the name now wins when given.
  public static func current(_ fields: LiveFields, in collection: String, times: [String: Double]? = nil) -> LiveFields {
    let renamed = Dictionary(fields.keys.compactMap { old in fieldNow(old, in: collection).map { (old, $0) } }) { first, _ in first }
    guard !renamed.isEmpty else { return fields }
    var out = fields.filter { renamed[$0.key] == nil }
    for (old, now) in renamed.sorted(by: { $0.key < $1.key }) {
      guard let value = fields[old] else { continue }
      if let newer = times?[now], newer >= (times?[old] ?? -1) { continue }
      if times?[now] == nil, times?[old] == nil, out[now] != nil { continue }
      out[now] = value
    }
    return out
  }

  /// The live row this Mac's state has under a key before of `key` (a key now), when there's none under `key`.
  static func earlierRow(_ key: LiveRecordKey, in state: LiveSyncState) -> LiveSyncState.Base? {
    for old in earlier(key, in: state) {
      if let row = state.base[old.string], !row.isDeleted { return row }
    }
    return nil
  }

  /// When a field now was last set on a row that may still have it under its name before: its own time, else its name
  /// before's, else the row's newest.
  static func time(of field: String, in row: LiveSyncState.Base, collection: String) -> Double {
    if let time = row.times[field] { return time }
    if let old = earlierField(field, in: collection, among: row.times.keys), let time = row.times[old] { return time }
    return row.newest
  }

  /// A field now's value on a row that may still have it under its name before.
  static func value(of field: String, in row: LiveSyncState.Base, collection: String) -> LiveValue? {
    row.fields[field] ?? earlierField(field, in: collection, among: row.fields.keys).flatMap { row.fields[$0] }
  }

  /// Changes this Mac made under the names before and hasn't sent (a Mac paused on format 0, updated since): under the
  /// names now, with the times they were made, so an edit made elsewhere since stays newer. A change of a favorite or a
  /// remap goes to its key now; the delete of its key before comes from the full diff, as for any key before.
  /// `keys`: favorites' and remaps' changes too (once this launch's first exchange is in, `LiveSyncService.movesReady`);
  /// fields of a record under its key now always.
  public static func movePending(_ state: inout LiveSyncState, keys: Bool = true) {
    for (k, pending) in state.pending {
      guard let key = LiveRecordKey(string: k) else { continue }
      let now = current(key)
      if now != key {
        guard keys else { continue }
        var moved = state.pending[now.string] ?? LiveSyncState.Pending()
        if let delete = pending.delete, moved.fields.isEmpty, !moved.create, moved.delete == nil { moved.delete = delete }
        if pending.create { moved.create = true }
        for (field, change) in pending.fields {
          let name = fieldNow(field, in: key.collection) ?? field
          if let had = moved.fields[name], had.time >= change.time { continue }
          moved.fields[name] = change
        }
        state.pending[now.string] = moved
        state.pending[k] = nil
      } else if pending.fields.keys.contains(where: { fieldNow($0, in: key.collection) != nil }) {
        var fields = pending.fields
        for old in pending.fields.keys.sorted() {
          guard let name = fieldNow(old, in: key.collection), let change = fields.removeValue(forKey: old) else { continue }
          if let had = fields[name], had.time >= change.time { continue }
          fields[name] = change
        }
        var updated = pending
        updated.fields = fields
        state.pending[k] = updated
      }
    }
  }

  /// Whether a plan names anything only as before format 1 or 2: a key, or a field without its name now beside it (a row
  /// a Mac on a later format has moved keeps the old field, unread).
  public static func hasEarlierNames(_ plan: LiveApplyPlan) -> Bool {
    plan.deletes.contains { current($0) != $0 }
      || plan.upserts.contains { key, fields in
        current(key) != key || fields.keys.contains { old in fieldNow(old, in: key.collection).map { fields[$0] == nil } ?? false }
      }
  }

  /// The plan with every key and field under its name now. `row`: the server's row for a key, as this Mac's state has
  /// it (the pull's rows are in by now), for the rule above and for times. When both keys of an item are live (between
  /// a move and its delete reaching here, or after a restore of a version from before), each field is the newer of the
  /// two rows'; within a row with both names of a field, the newer too. `keys`: the state's rows' keys, where format 2's
  /// keys before are found (`earlier(_:among:)`), with the plan's own.
  public static func current(_ plan: LiveApplyPlan, row: (LiveRecordKey) -> LiveSyncState.Base?) -> LiveApplyPlan {
    current(plan, keys: [String](), row: row)
  }

  public static func current(_ plan: LiveApplyPlan, keys: some Collection<String>,
                             row: (LiveRecordKey) -> LiveSyncState.Base?) -> LiveApplyPlan {
    func live(_ key: LiveRecordKey) -> LiveSyncState.Base? { row(key).flatMap { $0.isDeleted ? nil : $0 } }
    func earlier(_ key: LiveRecordKey) -> [LiveRecordKey] {
      guard hasEarlierKeysByDigest(key) else { return Self.earlier(key) }
      return Self.earlier(key, among: Array(keys) + plan.upserts.keys.map(\.string) + plan.deletes.map(\.string))
    }
    var out = LiveApplyPlan()
    for key in plan.upserts.keys.sorted() {
      let now = current(key)
      guard out.upserts[now] == nil else { continue }
      let rows = ([now] + earlier(now)).compactMap { k in live(k).map { (k, $0) } }
      if rows.count > 1 {
        var merged: [String: (value: LiveValue, time: Double)] = [:]
        for (k, base) in rows {
          for (field, value) in base.fields {
            let name = fieldNow(field, in: k.collection) ?? field, time = base.times[field] ?? base.newest
            if let had = merged[name], had.time > time || (had.time == time && k != now) { continue }
            merged[name] = (value, time)
          }
        }
        // Only the fields the pull brought: one this Mac has a change of waiting isn't among them, and stays as it is here.
        let given = Set(([now] + earlier(now)).flatMap { k in
          (plan.upserts[k]?.keys).map { $0.map { fieldNow($0, in: k.collection) ?? $0 } } ?? []
        })
        out.upserts[now] = merged.filter { given.contains($0.key) }.mapValues(\.value)
      } else if let fields = plan.upserts[now] ?? plan.upserts[key] {
        let given = plan.upserts[now] != nil ? now : key
        if given != now, live(now) != nil { continue }
        out.upserts[now] = current(fields, in: now.collection, times: row(given)?.times)
      }
    }
    for key in plan.deletes {
      let now = current(key)
      guard out.upserts[now] == nil else { continue }
      let others = ([now] + earlier(now)).filter { $0 != key }
      if others.contains(where: { live($0) != nil }) { continue }
      out.deletes.insert(now)
    }
    return out
  }
}
