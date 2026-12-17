import Foundation

/// What live sync knows, per account and profile: the server's rows as last seen (`base`), this Mac's changes not
/// confirmed yet (`pending`), and the fields of open pages that keep their own value (`held`). Saved between launches,
/// so changes made offline keep their times.
public struct LiveSyncState: Codable, Sendable, Equatable {
  public struct Base: Codable, Sendable, Equatable {
    public var fields: LiveFields
    public var times: [String: Double]
    public var deletedAt: Double?
    public var device: String

    public var isDeleted: Bool { deletedAt != nil }
    /// The latest time on the row (a field's or its delete's).
    public var newest: Double { max(deletedAt ?? 0, times.values.max() ?? 0) }
  }

  public struct PendingField: Codable, Sendable, Equatable {
    public var value: LiveValue
    /// When this Mac first had this value (ms since 1970).
    public var time: Double
    /// A workspace color change has left this Mac. Until the reply arrives, even reverting to the old base is an edit.
    var sent: Bool?
  }

  public struct Pending: Codable, Sendable, Equatable {
    public var fields: [String: PendingField] = [:]
    /// The server has no live record: every field goes, and the record comes back over a tombstone older than it.
    public var create = false
    /// Deleted here at this time (no fields then).
    public var delete: Double?
    /// That delete went up in a push (`markSent`): the server may have it, its row may be on its way back. Brought back
    /// here since (Undo), the record goes up again whole, newer than the delete (`diff`). Not sent yet, the delete is
    /// just dropped, and nothing goes.
    public var deleteSent: Bool?
    /// A cookie set: the time of the server's set it was compared with (sent as the change's `base`, so a set read
    /// against an older one than the server has is refused, however late it goes up).
    public var base: Double?
    /// A cookie set emptied by the person on purpose (Clear data, `LiveSyncService.websiteDataCleared`): sent as the
    /// change's `cleared`, so the server never takes it for part of a wipe (`live.ts` `cookieWipe`). Only on an empty set.
    public var cleared: Bool?
    /// Fields marked to go up again with the server's own value, sealed (encrypted sync's migration,
    /// `LiveSyncService.reseal`): kept when the model shows that same value (`diff`), which would otherwise drop them.
    public var resealing: Set<String>?
    /// A cookie set the server deleted, going up again as it was (`LiveSyncEngine.restoreLostCookies`): the server's
    /// value and time, `base` that time. Kept while the cookies here are still that set (`diff`, which would otherwise
    /// drop it); a change here makes it an ordinary change.
    public var restore: Bool?

    public var isEmpty: Bool { fields.isEmpty && delete == nil }

    /// A field no longer pending: not marked for a reseal either (settled, or given way).
    public mutating func drop(_ field: String) {
      fields[field] = nil
      resealing?.remove(field)
      if resealing?.isEmpty == true { resealing = nil }
    }

    /// Only the fields the record still has stay pending, or marked.
    public mutating func keepOnly(_ record: LiveFields) {
      fields = fields.filter { record[$0.key] != nil }
      resealing = resealing?.filter { fields[$0] != nil }
      if resealing?.isEmpty == true { resealing = nil }
    }
  }

  /// The account's epoch this state belongs to; nil before the first join.
  public var epoch: Int?
  /// A join is under way: the server's records are coming down (nothing goes up until they're all here).
  public var joining = false
  /// The join started on a Mac that had no state for any account (a new Mac).
  public var joinedFresh = false
  /// This Mac asked for "Reset account": the new epoch is its own, and it joins it at once (its session goes up again).
  public var resetHere = false
  /// Joining an epoch another Mac reset (since then, ms): nothing of this Mac's goes up while the account is empty, and
  /// it asks once the account has a session (or after `LiveSyncService.resetWait`, or "Sync now").
  public var afterReset: Double?
  /// This Mac's keyboard settings have met the account's (`LiveCommandSettings.swift`): the account's
  /// `commandsettings` row came, this Mac's own or another's, applied. Until then this Mac's remaps wait, and when the
  /// account's come from another Mac, this Mac's remaps the account doesn't have go (the first Mac's keyboard wins whole).
  /// Kept across a "Reset account" (that rule is the first sync's only); a new account's state starts without it.
  public var commandsJoined = false
  /// This Mac's Shelves have met the account's (`LiveSyncService.meetShelves`): once a sync had every row, this Mac's
  /// rows the account has the like of (by browser id, a folder's name in its place, a page's address in its folder) gave
  /// way, and the rest went up. Until then none of this Mac's bookmark rows is compared or sent, so a second Mac doesn't
  /// put a twin of every shelf beside the first's. Not kept across a "Reset account": the new account's rows meet again.
  public var shelvesJoined = false
  /// This Mac's extensions have met the account's (`LiveExtensions.swift`): a sync went through with them since this
  /// build. Until then its `webext` and `extdefaults` records the server has no row of go up dated older than the
  /// account's (`firstTime(now:)`), so the account's rows win. Kept across a "Reset account"; a new account's state starts
  /// without it.
  public var webextJoined = false
  /// This Mac is joining the account (a whole join) and its extensions haven't met the account's yet: an extension
  /// installed here that the account uninstalled stays, and goes up again (`LiveSyncApplier.extensionsUnion`). Set when
  /// a join starts, cleared once they met.
  public var webextUnion = false
  /// This Mac's Site Search keywords and built-ins turned off have met the account's (`LiveCommandSettings.swift`): a sync
  /// went through with them since this build. Until then this Mac's own stay over the account's record of the same keyword
  /// and go up again, and the account's others are added (`LiveSyncRecords.isSiteSearchFirstSync`). Kept across a "Reset
  /// account"; a new account's state starts without it.
  public var siteSearchJoined = false
  /// The last sequence number pulled.
  public var cursor = 0
  /// When the server last said it deleted the account's cookie sets (`LivePage.cookiesCleared`, ms), as this Mac saw it.
  public var cookiesCleared: Double?
  /// The cookie sets the server deleted that this Mac had (their keys): noted when it first saw that time
  /// (`noteCookiesCleared`), each gone once its row comes again (`receive`) or it went up again
  /// (`restoreLostCookies`). Kept across a relaunch; starts over with the epoch.
  public var cookiesLost: Set<String> = []
  /// The sync format this Mac's records go up in, and its state's rows and changes are kept in (`LiveSyncFormat.wire`):
  /// 0 until the server says it knows format 1. At 0 the records are under the names before (`LiveSyncNames.wire`), as
  /// an older Dew's; once 1, the names before move as on a Mac updated from one (`LiveSyncNames`).
  public var wireFormat = 0
  public var base: [String: Base] = [:]
  public var pending: [String: Pending] = [:]
  /// An open page's fields that kept this Mac's value over the server's: not sent while they still have it.
  public var held: [String: LiveFields] = [:]
  /// Rows taken in and not applied to the model yet: applied once a sync (or a whole join) has them all, so what a record
  /// points at is there first. One the model couldn't take (a page of a workspace this Mac doesn't have) stays, and is
  /// tried again after each sync. Never compared with the model meanwhile (it isn't this Mac's change), nor deleted from
  /// the server for being missing here.
  public var unapplied: Set<String> = []
  /// Workspaces another Mac turned incognito: kept here as they were, and not synced any more (`LiveSyncRecords`).
  public var detached: Set<String> = []
  /// End-to-end encrypted history: what the account's `synckey` rows say, and
  /// what of them was made here and hasn't reached the server yet. Starts over with the epoch.
  public var historyKeys = HistoryKeys()

  public struct HistoryKeys: Codable, Sendable, Equatable {
    /// The key the account's history is sealed with (`synckey/account`'s `keyId`); nil: readable.
    public var keyID: String?
    /// When it was made (ms).
    public var made: Double?
    /// The first Mac sent every visit it had sealed (`migrated`, ms).
    public var migrated: Double?
    /// The key wrapped with the recovery code (`synckey/recovery`), the key it wraps, and when (ms).
    public var recoveryWrapped: String?
    public var recoveryKeyID: String?
    public var recoveryMade: Double?
    /// Made here, not taken by the server yet: `account`, `migrated`, `recovery`.
    public var unsent: Set<String> = []
    /// The key the server's `synckey/account` row names, as it came back: this Mac seals nothing until it's this Mac's
    /// (a losing key's records would be refused, and are never sent).
    public var serverKeyID: String?
    /// A key being made here: noted before it's kept in the Keychain, so a quit between the two leaves the key
    /// recognisably this epoch's, and it's published next launch rather than wedging sync (`sealHistoryIfDue`).
    public var making: String?
    /// Reset account on this Mac of a sealed account: the new epoch gets a key (the same one kept, or a new one) even with
    /// `sync.encryptedHistory` off.
    public var wantsKey = false
    /// Records of sealed collections that came readable after this Mac's key was made (another Mac's, sent before the
    /// key): sent again sealed before `migrated` lets the scrub empty them. Kept across a relaunch.
    public var cameReadable: Set<String> = []
    /// The recovery wrap as the server's `synckey/recovery` row last came (its `wrapped`): the code made here is saved
    /// once it's this one, under the account's key.
    public var serverRecoveryWrapped: String?
    /// The key was made here and every record of a sealed collection goes up again sealed once the server confirms it:
    /// the base as it stands then (the confirming answer is the last readable state), so another Mac's edit sent just
    /// before isn't undone.
    public var resealDue = false
    /// The server says the account is sealed (`sealed: true` in its answers), its epoch's key there or not yet: after
    /// Reset account a sealed account stays sealed, and a Mac without the key holds its sealed
    /// collections until a Mac sends the new one.
    public var serverSealed = false
    /// The key this Mac had when the account was reset (Reset account keeps a sealed account's key unless it asks for a
    /// new one): on the Mac that reset, sent again into the new epoch with its recovery wrap; on the
    /// others, kept until the new epoch's `synckey/account` says whether it's still the account's (`mirrorKeys`).
    public var kept: String?
    /// The key came to this Mac after the account's sealed rows went by unopened: everything is downloaded again (a
    /// join waiting for it starts over), once. Kept across a relaunch, noted before the key is kept, and cleared only
    /// once the download is in, so a quit or a failed download in between doesn't leave the account's rows missing here.
    public var repullDue = false
    /// Cookie sets this Mac sent again sealed (the migration) before it wrote them here: Cookies off, or not applied yet.
    /// The server's row names this Mac then, but the set isn't one it read from its own cookies, so it's still written
    /// here when cookie sync applies it (`LiveSyncService`'s own sets aren't). Each goes once written.
    public var resealedCookies: Set<String> = []

    public init() {}

    private enum CodingKeys: String, CodingKey {
      case keyID, made, migrated, recoveryWrapped, recoveryKeyID, recoveryMade, unsent, serverKeyID, making, wantsKey, cameReadable, serverRecoveryWrapped, resealDue,
           serverSealed, kept, repullDue, resealedCookies
    }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      keyID = try c.decodeIfPresent(String.self, forKey: .keyID)
      made = try c.decodeIfPresent(Double.self, forKey: .made)
      migrated = try c.decodeIfPresent(Double.self, forKey: .migrated)
      recoveryWrapped = try c.decodeIfPresent(String.self, forKey: .recoveryWrapped)
      recoveryKeyID = try c.decodeIfPresent(String.self, forKey: .recoveryKeyID)
      recoveryMade = try c.decodeIfPresent(Double.self, forKey: .recoveryMade)
      unsent = try c.decodeIfPresent(Set<String>.self, forKey: .unsent) ?? []
      serverKeyID = try c.decodeIfPresent(String.self, forKey: .serverKeyID)
      making = try c.decodeIfPresent(String.self, forKey: .making)
      wantsKey = try c.decodeIfPresent(Bool.self, forKey: .wantsKey) ?? false
      cameReadable = try c.decodeIfPresent(Set<String>.self, forKey: .cameReadable) ?? []
      serverRecoveryWrapped = try c.decodeIfPresent(String.self, forKey: .serverRecoveryWrapped)
      resealDue = try c.decodeIfPresent(Bool.self, forKey: .resealDue) ?? false
      serverSealed = try c.decodeIfPresent(Bool.self, forKey: .serverSealed) ?? false
      kept = try c.decodeIfPresent(String.self, forKey: .kept)
      repullDue = try c.decodeIfPresent(Bool.self, forKey: .repullDue) ?? false
      resealedCookies = try c.decodeIfPresent(Set<String>.self, forKey: .resealedCookies) ?? []
    }
  }
  /// What the model showed of an `unapplied` record before its row came (the server's earlier fields with this Mac's
  /// changes): a difference from it is this Mac's own edit, made while the row waited (in the session store's write
  /// delay, or during the sync), and is noted rather than overwritten.
  public var shown: [String: LiveFields] = [:]
  /// `unapplied` deletes of records this Mac had closed too (its own close pending or sent when the row came: that close
  /// coming back, or another Mac's of the same page). One brought back here before it's applied (Undo) stays, and goes up
  /// again for every Mac (`diff`: when both Macs close the same page, ⌘Z brings it back on both). A close this Mac
  /// didn't make (a join's rows) still applies, whatever changed here meanwhile. In memory
  /// only: a quit between taking the row and applying it applies it.
  public var ownClosesBack: Set<String>?

  public init() {}

  public var hasPending: Bool { !pending.isEmpty }
}

/// What to do to the model: records to make or change (only the fields given), and records to delete.
public struct LiveApplyPlan: Sendable, Equatable {
  public var upserts: [LiveRecordKey: LiveFields] = [:]
  public var deletes: Set<LiveRecordKey> = []

  public init(upserts: [LiveRecordKey: LiveFields] = [:], deletes: Set<LiveRecordKey> = []) {
    self.upserts = upserts
    self.deletes = deletes
  }

  public var isEmpty: Bool { upserts.isEmpty && deletes.isEmpty }
}

/// What the model didn't take from a plan: fields an open page kept, and records it couldn't make.
public struct LiveApplyResult: Sendable, Equatable {
  public var declined: [LiveRecordKey: Set<String>] = [:]
  public var failed: Set<LiveRecordKey> = []
  /// The workspaces kept unsynced now, when the plan changed them (one turned incognito on another Mac, or back).
  public var detached: Set<String>?
  public init() {}
}

/// Live sync's merge rules, with no I/O: the service feeds it the model's records and the server's rows.
public enum LiveSyncEngine {
  /// Notes how the given records differ from the server's as pending changes: a record (or nil, for an item that has
  /// none here any more) per item that changed. A field keeps the time it first had its value; a new value gets `now`.
  /// Returns the keys whose state changed.
  @discardableResult
  /// `moves`: whether a record under its key now may be made from its row under the key before (`LiveSyncNames`); not
  /// before this launch's first exchange has brought the server's rows in, so a week-old copy can't make it.
  public static func diff(_ local: [LiveRecordKey: LiveFields?], state: inout LiveSyncState, now: Double, moves: Bool = true) -> Set<String> {
    var changed = Set<String>()
    // Under format 0 the records are under the names before, as the state's rows: nothing moves (`LiveSyncNames`).
    let moving = state.wireFormat >= 1
    for (key, record) in local {
      let k = key.string
      // Shelves wait for their first meeting with the account's (nothing of this Mac's is sent before).
      if key.collection == LiveSyncRecords.bookmark && !state.shelvesJoined {
        if state.pending.removeValue(forKey: k) != nil { changed.insert(k) }
        continue
      }
      if state.unapplied.contains(k) {
        // A close of an item this Mac had closed too (`ownClosesBack`), waiting to be applied, and the item is here again
        // since (Undo, Recent Pages): made again after the delete, it stays, and goes up whole, as a page made over a
        // tombstone below.
        if let fields = record, state.ownClosesBack?.contains(k) == true, let deletedAt = state.base[k]?.deletedAt {
          var pending = LiveSyncState.Pending()
          pending.create = true
          for (field, value) in fields { note(field, value, in: &pending, now: max(now, deletedAt + 1)) }
          state.pending[k] = pending
          state.held[k] = nil
          state.unapplied.remove(k)
          state.shown[k] = nil
          state.ownClosesBack?.remove(k)
          changed.insert(k)
          continue
        }
        // Waiting to be applied: only what changed here since its row came is this Mac's (nothing, when unknown).
        guard let shown = state.shown[k] else { continue }
        let before = state.pending[k]
        if let fields = record {
          var pending = state.pending[k] ?? LiveSyncState.Pending()
          for (field, value) in fields where shown[field] != value {
            if value == .null, shown[field] == nil, LiveSyncRecords.absentIsNull[key.collection]?.contains(field) == true { continue }
            note(field, value, in: &pending, now: max(now, (state.base[k]?.times[field] ?? 0) + 1))
          }
          if key.collection == LiveSyncRecords.cookies {
            if pending.base == nil { pending.base = cookieTime(state.base[k]) }
            if !isEmptyCookieSet(pending) { pending.cleared = nil }
          }
          state.pending[k] = pending.isEmpty ? nil : pending
          state.shown[k] = fields
        } else if state.base[k]?.isDeleted == false {
          // Closed here meanwhile: it stays closed.
          state.pending[k] = LiveSyncState.Pending(delete: max(now, (state.base[k]?.newest ?? 0) + 1))
          state.shown[k] = nil
          state.unapplied.remove(k)
        }
        if before != state.pending[k] { changed.insert(k) }
        continue
      }
      let before = (state.pending[k], state.held[k])
      guard let fields = record else {
        state.held[k] = nil
        if let base = state.base[k], !base.isDeleted {
          var pending = LiveSyncState.Pending(delete: state.pending[k]?.delete ?? max(now, base.newest + 1))
          // Still closed: a close that went up stays one that did.
          if state.pending[k]?.delete != nil { pending.deleteSent = state.pending[k]?.deleteSent }
          state.pending[k] = pending
        } else if state.pending[k]?.delete == nil {
          // Made and gone again before the server heard of it.
          state.pending[k] = nil
        }
        if before != (state.pending[k], state.held[k]) { changed.insert(k) }
        continue
      }
      let base = state.base[k]
      // The move waits (`LiveSyncNames`): before this launch's first exchange, and while the row under the key before
      // is in but not applied here yet (compared now, the model's value would look like this Mac's change, made now).
      if moving, base == nil, LiveSyncNames.earlierRow(key, in: state) != nil,
         !moves || LiveSyncNames.earlier(key, in: state).contains(where: { state.unapplied.contains($0.string) }) { continue }
      var pending = state.pending[k] ?? LiveSyncState.Pending()
      // Closed here, the close sent, and back since (Undo, Recent Pages): made again after that close, as over the
      // tombstone the server has or is about to have. Its row coming back with the push's answer then leaves it
      // (`receive`), and it goes up whole, newer than the delete. (Only patched back, the close's row closed it again.)
      let closedHere = pending.deleteSent == true ? pending.delete : nil
      pending.delete = nil
      pending.deleteSent = nil
      if moving, base == nil, closedHere == nil, let before = LiveSyncNames.earlierRow(key, in: state) {
        // Under its key now for the first time, its row under the key before (a favorite under `applet`, a remap under an
        // old id; `LiveSyncNames`): with that row's times, not now, so a change or a delete made since on any Mac stays
        // newer. A value that differs from that row's is this Mac's own change, and goes as one.
        pending.create = true
        for (field, value) in fields {
          let time = LiveSyncNames.time(of: field, in: before, collection: key.collection)
          let was = LiveSyncNames.value(of: field, in: before, collection: key.collection)
          note(field, value, in: &pending, now: was == value ? time : max(now, time + 1))
        }
        pending.fields = pending.fields.filter { fields[$0.key] != nil }
      } else if base == nil || base!.isDeleted || closedHere != nil {
        pending.create = true
        // Over a tombstone: later than the delete, or the server keeps it deleted.
        let after = max(base.map { ($0.deletedAt ?? 0) + 1 } ?? 0, closedHere.map { $0 + 1 } ?? 0)
        // The keyboard settings before they met the account's: the remaps wait, and the settings go up older than
        // anything the server has, so the account's values (another Mac's, not pulled yet) win, as in a join
        // (`LiveSyncRecords.firstTime(now:)`); never before what this Mac already sent, so an edit made while its first
        // push is on its way stays the newer one.
        let first = base == nil && (LiveSyncRecords.isFirstSync(key, state) || LiveSyncRecords.isExtensionsFirstSync(key, state))
        if first, key.collection == LiveSyncRecords.remap {
          if state.pending[k] != nil { state.pending[k] = nil; changed.insert(k) }
          continue
        }
        let time = first ? max(LiveSyncRecords.firstTime(now: now), (pending.fields.values.map(\.time).max() ?? 0) + 1) : max(now, after)
        for (field, value) in fields { note(field, value, in: &pending, now: time) }
        pending.keepOnly(fields)
      } else {
        pending.create = false
        var held = state.held[k]
        for (field, value) in fields {
          if let kept = held?[field] {
            // What the engine stored of the server's set: not this Mac's change (but the server's set going up again,
            // `restore`, stays).
            if kept == value { if pending.restore != true { pending.drop(field) }; continue }
            held?[field] = nil
          }
          if pending.fields[field]?.sent == true {
            note(field, value, in: &pending, now: max(now, (base!.times[field] ?? 0) + 1))
            continue
          }
          // Null over a row that never had the field says nothing (`LiveSyncRecords.absentIsNull`): a Mac just updated
          // doesn't clear what another Mac set before this one heard of it.
          if value == .null, base!.fields[field] == nil, LiveSyncRecords.absentIsNull[key.collection]?.contains(field) == true {
            pending.drop(field)
            continue
          }
          // Later than the value it replaces, whatever this Mac's clock says (a clock behind the other Mac's would lose).
          if base!.fields[field] == value {
            if pending.resealing?.contains(field) == true {
              // Marked to go up again sealed: still pending, with the server's value (an edit here and its undo leave
              // the reseal, not the edit).
              if let mine = pending.fields[field], mine.value != value {
                pending.fields[field] = LiveSyncState.PendingField(value: value, time: max(now, (base!.times[field] ?? 0) + 1, mine.time + 1))
              }
            } else if pending.restore == true, pending.fields[field]?.value == value {
              // The set going up again as the server had it: still this Mac's.
              continue
            } else {
              pending.drop(field)
            }
          } else if base!.fields[field] == nil, let old = LiveSyncNames.earlierField(field, in: key.collection, among: base!.fields.keys),
                    let was = base!.fields[old] {
            // The field under its name now for the first time (`LiveSyncNames`): with its name before's time when it's
            // that value, so an edit made since on any Mac stays newer; a different value is this Mac's change.
            let time = base!.times[old] ?? 0
            note(field, value, in: &pending, now: was == value ? time : max(now, time + 1))
          } else {
            // Later than the value it replaces, under either name (a row's name before can be the newer).
            let before = LiveSyncNames.earlierField(field, in: key.collection, among: base!.times.keys).flatMap { base!.times[$0] } ?? 0
            note(field, value, in: &pending, now: max(now, (base!.times[field] ?? 0) + 1, before + 1))
          }
        }
        pending.keepOnly(fields)
        state.held[k] = held?.isEmpty == false ? held : nil
      }
      if key.collection == LiveSyncRecords.cookies {
        pending.base = pending.isEmpty ? nil : pending.base ?? cookieTime(base)
        // Cookies again since the clear (or another set): no longer the person's clear.
        if !isEmptyCookieSet(pending) { pending.cleared = nil }
        // Changed here since: an ordinary change, newer than the set it was going up again as.
        if pending.restore == true, pending.fields.contains(where: { base?.fields[$0.key] != $0.value.value }) { pending.restore = nil }
      }
      state.pending[k] = pending.isEmpty ? nil : pending
      if before != (state.pending[k], state.held[k]) { changed.insert(k) }
    }
    return changed
  }

  /// `diff` for every record of `collections` at once (a join, live sync turned on, a library swapped in): what the
  /// server has of them that this Mac doesn't is deleted, except what isn't applied here yet (`unapplied`).
  @discardableResult
  /// `held`: keys of records that are here but don't sync for now (`LiveSyncRecords.heldAgentRecords`): left as they
  /// are, never taken for deletes. Under format 0 (`LiveSyncState.wireFormat`) the records are under the names before,
  /// as the state's rows, and none of them is a key before.
  public static func diffAll(_ all: [LiveRecordKey: LiveFields], collections: Set<String>, state: inout LiveSyncState,
                             now: Double, held: Set<String> = [], moves: Bool = true) -> Set<String> {
    let moving = state.wireFormat >= 1
    var local: [LiveRecordKey: LiveFields?] = all.mapValues { .some($0) }
    for (k, base) in state.base where !base.isDeleted && !held.contains(k) {
      guard let key = LiveRecordKey(string: k), collections.contains(key.collection), local[key] == nil else { continue }
      // A key before (`LiveSyncNames`) goes only with the move: once this launch's first exchange is in, and its row is
      // applied here.
      if moving, LiveSyncNames.current(key) != key, !moves || state.unapplied.contains(k) { continue }
      // Always there; none here is a profile still untouched (`CommandSettings.untouched`): it waits for the account's.
      if key.collection == LiveSyncRecords.commandSettings { continue }
      local[key] = .some(nil)
    }
    for k in state.pending.keys where !state.unapplied.contains(k) && !held.contains(k) {
      guard let key = LiveRecordKey(string: k), collections.contains(key.collection), local[key] == nil else { continue }
      if moving, !moves, LiveSyncNames.current(key) != key { continue }
      local[key] = .some(nil)
    }
    return diff(local, state: &state, now: now, moves: moves)
  }

  /// What `diff` compares a record with: the server's row, or what the model showed of one taken in and not applied yet
  /// (`shown`; nil: not known, and nothing is compared). Nil for none, or deleted.
  static func comparedFields(_ k: String, _ state: LiveSyncState) -> LiveFields? {
    if state.unapplied.contains(k) { return state.shown[k] }
    return state.base[k].flatMap { $0.isDeleted ? nil : $0.fields }
  }

  /// A pending cookie set with no cookies in it.
  static func isEmptyCookieSet(_ pending: LiveSyncState.Pending) -> Bool {
    pending.delete == nil && pending.fields[LiveCookies.field]?.value == .array([])
  }

  /// A cookie set's time on the server's row (0: none, or deleted).
  static func cookieTime(_ base: LiveSyncState.Base?) -> Double {
    guard let base, !base.isDeleted else { return 0 }
    return base.times[LiveCookies.field] ?? 0
  }

  /// The server says when it deleted the account's cookie sets (`LivePage.cookiesCleared`), which it does once none of
  /// the account's Macs syncs cookies, with no tombstones, so this Mac's copy still has them. A time this Mac hasn't
  /// seen: every set with cookies it has a row of is gone from the server (`cookiesLost`), each going up again as it was
  /// at the next cookie check (`restoreLostCookies`) unless its row comes first. Before the rows of the answer that says
  /// so are taken: a row there is the server's. A join only notes the time (its rows are the server's). Returns whether
  /// the state changed.
  @discardableResult
  public static func noteCookiesCleared(_ cleared: Double?, state: inout LiveSyncState) -> Bool {
    guard let cleared, cleared != state.cookiesCleared else { return false }
    state.cookiesCleared = cleared
    guard !state.joining else { return true }
    let prefix = LiveSyncRecords.cookies + "/"
    for (k, base) in state.base where k.hasPrefix(prefix) && !base.isDeleted {
      if let set = base.fields[LiveCookies.field], set != .array([]) { state.cookiesLost.insert(k) }
    }
    return true
  }

  /// After a cookie check's `diff` (`local`: what it read): each set the server deleted (`cookiesLost`) that this Mac
  /// still has as the server had it (or as the engine stored it, `held`) goes up again so: the server's value and time,
  /// `base` that time, a change (no `create`). The server takes it when it has no set of the site; a newer one there
  /// refuses it (stale) and comes here, and the same one is no change. So the account's sets are whole again for a new Mac and the phone, and an older set
  /// never goes over a newer one. A site whose cookies changed here, or went, is already an ordinary change. One not read
  /// this time (another Mac's set applied meanwhile, a profile not here) or not applied here yet waits. Returns the keys
  /// whose state changed.
  @discardableResult
  public static func restoreLostCookies(_ local: [LiveRecordKey: LiveFields?], state: inout LiveSyncState) -> Set<String> {
    var changed = Set<String>()
    for k in state.cookiesLost {
      guard let key = LiveRecordKey(string: k), let read = local[key], !state.unapplied.contains(k) else { continue }
      state.cookiesLost.remove(k)
      guard state.pending[k] == nil, let base = state.base[k], !base.isDeleted, let value = base.fields[LiveCookies.field],
            let time = base.times[LiveCookies.field], read == base.fields || (state.held[k] != nil && read == state.held[k]) else { continue }
      var pending = LiveSyncState.Pending()
      pending.fields[LiveCookies.field] = .init(value: value, time: time)
      pending.base = time
      pending.restore = true
      state.pending[k] = pending
      changed.insert(k)
    }
    return changed
  }

  private static func note(_ field: String, _ value: LiveValue, in pending: inout LiveSyncState.Pending, now: Double) {
    let previous = pending.fields[field]
    guard previous?.value != value else { return }
    let time = previous?.sent == true ? max(now, (previous?.time ?? 0) + 1) : now
    pending.fields[field] = .init(value: value, time: time, sent: previous?.sent)
  }

  /// Whether a pending change should go now rather than with the next lazy push: anything but an open page's URL, title
  /// or icon.
  public static func hasUrgent(_ state: LiveSyncState) -> Bool {
    state.pending.contains { k, pending in
      guard pending.delete == nil, !pending.create, let key = LiveRecordKey(string: k) else { return true }
      return pending.fields.keys.contains { !LiveSyncRecords.isAmbient(key, field: $0) }
    }
  }

  /// A record pending only to go up again sealed (encrypted sync's migration, `LiveSyncService.reseal`): every field it
  /// sends is the server's own value, marked for the reseal. It carries nothing of this Mac's, so a cookie set goes up so
  /// even with cookie sync off here (`changes`' `includeCookies`).
  public static func resealsOnly(_ k: String, _ state: LiveSyncState) -> Bool {
    guard let pending = state.pending[k], pending.delete == nil, !pending.fields.isEmpty, let base = state.base[k], !base.isDeleted,
          let resealing = pending.resealing else { return false }
    return pending.fields.allSatisfy { field, mine in resealing.contains(field) && base.fields[field] == mine.value }
  }

  /// The pending changes as a push sends them (at most `limit`, deletes and records in the order they're applied).
  /// Shelves' rows go parents first and their deletes deepest first (`bookmarkRank`): a push cut in several never shows
  /// another Mac a page before its folder, nor a deleted folder whose pages are still there.
  /// `skipping`: pending keys left out before the limit (writes this Mac may not send now). `includeCookies` false (cookie
  /// sync off here): cookie sets wait, but for a reseal's (`resealsOnly`).
  public static func changes(_ state: LiveSyncState, limit: Int = 500, includeCookies: Bool = true, skipping: Set<String> = []) -> [LiveChange] {
    let order = Dictionary(uniqueKeysWithValues: LiveSyncRecords.collections.enumerated().map { ($1, $0) })
    let rank = bookmarkRank(state)
    // The first `limit` in that order, without sorting them all: a first upload of 20,000 bookmarks has them all pending
    // for each of its 40 pushes. Each key's place is worked out once.
    typealias Place = (collection: Int, rank: Int, id: String, key: LiveRecordKey)
    func before(_ a: Place, _ b: Place) -> Bool { (a.collection, a.rank, a.id) < (b.collection, b.rank, b.id) }
    var first: [Place] = []
    first.reserveCapacity(min(limit, state.pending.count))
    for k in state.pending.keys {
      guard limit > 0, !skipping.contains(k), let key = LiveRecordKey(string: k),
            includeCookies || key.collection != LiveSyncRecords.cookies || resealsOnly(k, state) else { continue }
      // A collection under its name before: at format 0 in its place now (a favorite under `applet` is the live record);
      // at format 1 last, so a move's create under the name now goes before its delete under the name before.
      let earlier = state.wireFormat >= 1 ? nil : order[LiveSyncNames.current(key).collection]
      let place: Place = (order[key.collection] ?? earlier ?? 99, key.collection == LiveSyncRecords.bookmark ? rank[key.id] ?? 0 : 0, key.id, key)
      if first.count == limit {
        guard before(place, first[limit - 1]) else { continue }
        first.removeLast()
      }
      var low = 0, high = first.count
      while low < high {
        let mid = (low + high) / 2
        if before(first[mid], place) { low = mid + 1 } else { high = mid }
      }
      first.insert(place, at: low)
    }
    return first.map(\.key).map { key in
      let pending = state.pending[key.string]!
      if let delete = pending.delete { return LiveChange(collection: key.collection, id: key.id, delete: delete) }
      let set = pending.fields.mapValues { [$0.value, .number($0.time)] }
      let base = key.collection == LiveSyncRecords.cookies ? pending.base ?? cookieTime(state.base[key.string]) : nil
      let cleared = key.collection == LiveSyncRecords.cookies && pending.cleared == true && isEmptyCookieSet(pending) ? true : nil
      return LiveChange(collection: key.collection, id: key.id, set: set, create: pending.create ? true : nil, base: base, cleared: cleared)
    }
  }

  /// Where each pending bookmark row goes in a push: by depth (a folder before what's in it), then the deletes, deepest
  /// first (a folder after what was in it; and after a page moved out of it, so another Mac never finds that page left
  /// in a deleted folder). Depth from each row's parent as this Mac sends it (pending, else
  /// the server's), up to `ShelfItem.maxDepth`.
  static func bookmarkRank(_ state: LiveSyncState) -> [String: Int] {
    let prefix = LiveSyncRecords.bookmark + "/"
    func parentOf(_ k: String) -> String? {
      if let p = state.pending[k]?.fields["parent"] { return p.value.string }
      return state.base[k]?.fields["parent"]?.string
    }
    // Depths by key, each found once: up from a row until a known depth or the top, then down that chain (a loop stops
    // at `maxDepth`).
    var depths: [String: Int] = [:]
    func depth(_ k: String) -> Int {
      if let known = depths[k] { return known }
      var chain = [k]
      var topDepth = 0
      while let p = parentOf(chain[chain.count - 1]) {
        let up = prefix + p
        if let known = depths[up] { topDepth = known + 1; break }
        if chain.count > ShelfItem.maxDepth { topDepth = ShelfItem.maxDepth; break }
        chain.append(up)
      }
      for (i, key) in chain.enumerated() { depths[key] = topDepth + (chain.count - 1 - i) }
      return depths[k]!
    }
    var rank: [String: Int] = [:]
    for (k, pending) in state.pending where k.hasPrefix(prefix) {
      let d = depth(k)
      rank[String(k.dropFirst(prefix.count))] = pending.delete != nil ? 1000 + ShelfItem.maxDepth - d : d
    }
    return rank
  }

  /// Takes the server's rows in (in sequence order) and says what to apply to the model. A pending field newer than the
  /// row's stays pending (it goes up next); one the row confirms (same time and value) is done; an older one gives way.
  public static func receive(_ rows: [LiveRow], state: inout LiveSyncState) -> LiveApplyPlan {
    var plan = LiveApplyPlan()
    var shown: [String: LiveFields] = [:]
    for row in rows.sorted(by: { $0.seq < $1.seq }) {
      let k = row.key.string
      state.cursor = max(state.cursor, row.seq)
      if !state.unapplied.contains(k), shown[k] == nil, let expected = expectedFields(k, state) { shown[k] = expected }
      // A cookie set this Mac has already, as it applied it (another Mac sent it back after the server deleted it, or a
      // download of everything): not applied again. The cookies here may have changed since, not read yet (Cookies or
      // sync off); written, the site would get back cookies it replaced, and Google ends the session when it sees one.
      let had = row.key.collection == LiveSyncRecords.cookies && !row.deleted && !state.unapplied.contains(k)
        && !state.historyKeys.resealedCookies.contains(k) && state.base[k].map { !$0.isDeleted && $0.fields == row.fields && $0.times == row.times } == true
      // The server has the set again (or knows it's gone): not this Mac's to send back.
      state.cookiesLost.remove(k)
      state.base[k] = .init(fields: row.fields, times: row.times, deletedAt: row.deleted ? (row.deletedAt ?? 0) : nil, device: row.device)
      var pending = state.pending[k]
      if row.deleted {
        let deletedAt = row.deletedAt ?? 0
        if let p = pending, p.create, (p.fields.values.map(\.time).max() ?? 0) > deletedAt {
          // Made again here after the delete: it comes back with the next push.
          continue
        }
        if pending?.delete != nil { state.ownClosesBack = (state.ownClosesBack ?? []).union([k]) }
        state.pending[k] = nil
        state.held[k] = nil
        plan.upserts[row.key] = nil
        plan.deletes.insert(row.key)
        continue
      }
      plan.deletes.remove(row.key)
      state.ownClosesBack?.remove(k)
      if let delete = pending?.delete {
        if delete >= (row.times.values.max() ?? 0) { continue }
        // Changed there after it was deleted here: it stays.
        pending = nil
      }
      var apply = plan.upserts[row.key] ?? [:]
      for (field, value) in row.fields {
        let rowTime = row.times[field] ?? 0
        if let mine = pending?.fields[field] {
          if rowTime > mine.time || (rowTime == mine.time && mine.value != value) {
            pending?.drop(field)
            apply[field] = value
          } else if rowTime == mine.time {
            pending?.drop(field)
          }
        } else if let now = LiveSyncNames.fieldNow(field, in: row.key.collection), let mine = pending?.fields[now],
                  mine.time >= rowTime {
          // The field's name before, on a row this Mac has a newer change of under its name now: that change stands.
          continue
        } else if !had {
          apply[field] = value
        }
      }
      pending?.create = false
      state.pending[k] = pending.flatMap { $0.isEmpty ? nil : $0 }
      if !apply.isEmpty { plan.upserts[row.key] = apply }
    }
    for key in Array(plan.deletes) + Array(plan.upserts.keys) where state.unapplied.insert(key.string).inserted {
      state.shown[key.string] = shown[key.string]
    }
    return plan
  }

  /// What the model shows of a record, as far as live sync knows: the server's fields with this Mac's pending and held
  /// ones (nil: none, or deleted).
  static func expectedFields(_ k: String, _ state: LiveSyncState) -> LiveFields? {
    guard let base = state.base[k], !base.isDeleted, state.pending[k]?.delete == nil else {
      return state.pending[k].flatMap { $0.create ? $0.fields.mapValues(\.value) : nil }
    }
    var fields = base.fields
    for (field, p) in state.pending[k]?.fields ?? [:] { fields[field] = p.value }
    for (field, value) in state.held[k] ?? [:] { fields[field] = value }
    return fields
  }

  /// What `unapplied` says to do to the model: each record as the server has it, but for the fields this Mac changed
  /// since (they go up), and its delete unless it was made again here.
  public static func unappliedPlan(_ state: LiveSyncState) -> LiveApplyPlan {
    var plan = LiveApplyPlan()
    for k in state.unapplied {
      guard let key = LiveRecordKey(string: k), let base = state.base[k] else { continue }
      // A workspace whose colors an older build kept sealed waits for the key (`openLearned`): applied now, they'd be
      // lost, and the "no colors" left would go up over the other Mac's. A theme is JSON: sealed text is never one.
      if key.collection == LiveSyncRecords.workspace, base.fields["theme"].map(SyncKey.isSealed) == true { continue }
      let pending = state.pending[k]
      if base.isDeleted {
        if pending?.create != true { plan.deletes.insert(key) }
      } else if pending?.delete == nil {
        // A field pending here with the server's own value (a reseal of a record not in the model yet) is applied too:
        // it's the same value, and skipping it would leave the model without it. A field under its name before waits
        // too while a change of it under its name now does.
        func waiting(_ name: String, _ value: LiveValue) -> Bool { pending?.fields[name].map { $0.value != value } ?? false }
        plan.upserts[key] = base.fields.filter { field, value in
          !waiting(field, value) && LiveSyncNames.fieldNow(field, in: key.collection).map { !waiting($0, value) } != false
        }
      }
    }
    return plan
  }

  /// Deletes and workspace colors going up may be undone before the server replies.
  public static func markSent(_ changes: [LiveChange], state: inout LiveSyncState) -> Set<String> {
    var marked = Set<String>()
    for change in changes {
      let k = LiveRecordKey(change.collection, change.id).string
      if change.delete != nil, state.pending[k]?.delete != nil, state.pending[k]?.deleteSent != true {
        state.pending[k]?.deleteSent = true
        marked.insert(k)
      } else if change.collection == LiveSyncRecords.workspace, change.set?["theme"] != nil,
                let theme = state.pending[k]?.fields["theme"], theme.sent != true {
        state.pending[k]?.fields["theme"]?.sent = true
        marked.insert(k)
      }
    }
    return marked
  }

  /// Changes a push sent that came back without a row (the server had something newer, or the record was gone already):
  /// unless they changed here since, they give way to the server's row as this Mac last saw it. Called once the pull
  /// that follows the push is done (a row may come on a later page).
  @discardableResult
  public static func settle(_ keys: [LiveRecordKey], sent: [String: LiveSyncState.Pending], state: inout LiveSyncState) -> LiveApplyPlan {
    var plan = LiveApplyPlan()
    for key in keys {
      let k = key.string
      guard let pending = state.pending[k], pending == sent[k] else { continue }
      let expected = expectedFields(k, state)
      state.pending[k] = nil
      // A set sent back as the server had it, taken as no change (the server has that very set): this Mac has it already.
      if pending.restore == true { continue }
      guard let base = state.base[k] else { continue }
      if base.isDeleted { plan.deletes.insert(key) } else { plan.upserts[key] = base.fields }
      if state.unapplied.insert(k).inserted { state.shown[k] = expected }
    }
    return plan
  }

  /// After the model took a plan (`unappliedPlan`'s keys, `planned`): the fields an open page kept are held at its value,
  /// and what it took is applied; what it couldn't make stays unapplied, for the next try.
  public static func applied(_ result: LiveApplyResult, planned: Set<LiveRecordKey>, local: [LiveRecordKey: LiveFields],
                             state: inout LiveSyncState) {
    for (key, fields) in result.declined {
      guard let values = local[key] else { continue }
      var held = state.held[key.string] ?? [:]
      for field in fields { held[field] = values[field] ?? .null }
      state.held[key.string] = held
    }
    for key in planned where !result.failed.contains(key) {
      state.unapplied.remove(key.string)
      state.shown[key.string] = nil
      state.ownClosesBack?.remove(key.string)
    }
    if let detached = result.detached { state.detached = detached }
    // Nothing left to apply (no row, or this Mac's own change wins): not waiting.
    for k in state.unapplied where state.base[k] == nil {
      state.unapplied.remove(k)
      state.shown[k] = nil
    }
  }

  /// A join (the first sync for an account, or after a reset): the server's rows win; what only this Mac has goes up
  /// with the next diff.
  public static func join(_ rows: [LiveRow], epoch: Int) -> (state: LiveSyncState, plan: LiveApplyPlan) {
    var state = LiveSyncState()
    state.epoch = epoch
    let plan = receive(rows, state: &state)
    return (state, plan)
  }
}
