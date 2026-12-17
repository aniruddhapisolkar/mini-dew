import Foundation

/// The account's extensions and its default password manager / ad blocker as live sync's records:
/// - `webext/<Web Store id>`: an extension the account has installed (`SyncedExtension`, kept in
///   `ExtensionSettings.account`): `name`, `on` ("everywhere", "workspaces", "off"), `pinned` (while it's on
///   everywhere), and a field per workspace it's on in (`workspaceField`: "on" or "pinned", null once it isn't). The
///   record is there while the account has it: an uninstall deletes it (a tombstone the server prunes after 90 days; a Mac
///   that was away longer downloads everything again and uninstalls what the server no longer has).
/// - `extdefaults/all`: `passwordManager`, `adBlocker` ("dew", "off" or an extension id).
///
/// Collections of their own, not records of `settings`: a build from before this compares `settings` as a whole and would
/// delete a record there it doesn't make; a collection it doesn't know it leaves alone. Unpacked extensions and known ad
/// blockers (the blocker choice decides those) never go; nor does a workspace this Mac keeps unsynced (private,
/// incognito, Agents).
///
/// The first sync (`LiveSyncState.webextJoined`): a Mac joining the account adds its extensions to the account's, over an
/// uninstall elsewhere too (`LiveSyncApplier.extensionsUnion`); a Mac already syncing that updates to this build sends
/// its own dated older than the account's (`firstTime(now:)`), so the account's rows (and their tombstones) win.
@MainActor
public extension LiveSyncRecords {
  nonisolated static let webext = "webext"
  nonisolated static let extDefaults = "extdefaults"
  /// The one `extDefaults` record's id.
  nonisolated static let extDefaultsID = "all"
  nonisolated static let extDefaultsKey = LiveRecordKey(extDefaults, extDefaultsID)
  /// The change log's setting key for the extensions (`ModelChangeLog.touchSetting`).
  nonisolated static let extensionsSetting = "live.extensions"
  nonisolated static let extensionCollections: Set<String> = [webext, extDefaults]

  /// Whether a record of these collections made here is a first sync's: until this Mac's extensions met the account's
  /// (`LiveSyncState.webextJoined`). Then it goes up dated `firstTime(now:)`, older than anything the server has.
  nonisolated static func isExtensionsFirstSync(_ key: LiveRecordKey, _ state: LiveSyncState) -> Bool {
    extensionCollections.contains(key.collection) && !state.webextJoined
  }

  /// A workspace's field in a `webext` record: "w" and its id's 32 hex digits (the server takes letters and digits).
  nonisolated static func workspaceField(_ workspace: String) -> String? {
    guard let uuid = UUID(uuidString: workspace) else { return nil }
    return "w" + uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
  }

  /// The workspace (`UUID.uuidString`) a `webext` record's field is for; nil: not a workspace's field.
  nonisolated static func workspaceID(field: String) -> String? {
    guard field.count == 33, field.hasPrefix("w") else { return nil }
    let hex = String(field.dropFirst())
    guard hex.allSatisfy(\.isHexDigit) else { return nil }
    let dashed = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
    return UUID(uuidString: dashed)?.uuidString
  }

  /// A workspace this Mac has and keeps unsynced (private, incognito here or on another Mac, Agents, the Playground): an
  /// extension's place there is this Mac's own. One it doesn't have (yet) is the account's.
  static func keepsExtensions(ofWorkspace id: String, in library: BrowserLibrary) -> Bool {
    guard let uuid = UUID(uuidString: id), let ws = library.workspace(withID: uuid) else { return false }
    return !isSynced(ws, in: library)
  }

  /// The extensions' records as this Mac has them now (none without the model).
  static func extensionRecords(_ sources: LiveSyncSources) -> [LiveRecordKey: LiveFields] {
    guard let model = sources.extensions else { return [:] }
    var out: [LiveRecordKey: LiveFields] = [:]
    for (id, synced) in model.syncedExtensions {
      out[LiveRecordKey(webext, id)] = webextRecord(synced) { keepsExtensions(ofWorkspace: $0, in: sources.library) }
    }
    out[extDefaultsKey] = extDefaultsRecord(model)
    return out
  }

  static func extensionRecord(for key: LiveRecordKey, in sources: LiveSyncSources) -> LiveFields? {
    guard let model = sources.extensions else { return nil }
    switch key.collection {
    case webext:
      return model.syncedExtensions[key.id].map { webextRecord($0) { keepsExtensions(ofWorkspace: $0, in: sources.library) } }
    case extDefaults: return key.id == extDefaultsID ? extDefaultsRecord(model) : nil
    default: return nil
    }
  }

  /// The most workspace fields a record carries: the server takes 40 fields a change, and `name`, `on` and `pinned` go
  /// with a new record. Past it, the first by id go (the same ones every time, so it never sends back and forth).
  nonisolated static let maxWorkspaceFields = 37

  /// `kept`: a workspace whose place stays this Mac's (left out).
  nonisolated static func webextRecord(_ synced: SyncedExtension, kept: (String) -> Bool = { _ in false }) -> LiveFields {
    var record: LiveFields = ["name": .string(synced.name), "on": .string(synced.on.rawValue), "pinned": .bool(synced.on == .everywhere && synced.pinned)]
    if synced.on == .workspaces {
      let places = synced.workspaces.filter { !kept($0.key) }.sorted { $0.key < $1.key }.prefix(maxWorkspaceFields)
      for (workspace, pinned) in places {
        if let field = workspaceField(workspace) { record[field] = .string(pinned ? "pinned" : "on") }
      }
    }
    return record
  }

  /// The defaults' record: a field this Mac keeps its own (an unpacked default) is left out, so it's never sent.
  static func extDefaultsRecord(_ model: ExtensionsModel) -> LiveFields {
    var record: LiveFields = [:]
    if let v = model.syncedDefault(.passwordManager) { record["passwordManager"] = .string(v) }
    if let v = model.syncedDefault(.adBlocker) { record["adBlocker"] = .string(v) }
    return record
  }

  /// A `webext` record's fields (those that changed, or all of a new one) over this Mac's copy: nil when they don't make
  /// one (no copy and no `on` this build reads). A workspace kept here (`kept`) keeps this Mac's place.
  nonisolated static func syncedExtension(_ fields: LiveFields, over current: SyncedExtension?, id: String,
                                          kept: (String) -> Bool = { _ in false }) -> SyncedExtension? {
    var synced = current ?? SyncedExtension(name: ExtensionDefaults.catalogNames[id] ?? id)
    if let name = fields["name"]?.string, !name.isEmpty { synced.name = name }
    if let raw = fields["on"] {
      guard let on = raw.string.flatMap(SyncedExtension.On.init(rawValue:)) else { return current }
      synced.on = on
    } else if current == nil {
      return nil
    }
    if let pinned = fields["pinned"]?.bool { synced.pinned = pinned }
    for (field, value) in fields {
      guard let workspace = workspaceID(field: field), !kept(workspace) else { continue }
      switch value.string {
      case "pinned": synced.workspaces[workspace] = true
      case "on": synced.workspaces[workspace] = false
      default: synced.workspaces[workspace] = nil
      }
    }
    // Moving to everywhere or off leaves no workspace's place (as the manager's move does here), but for one this Mac
    // keeps unsynced: that place is this Mac's own, whatever the account's `on` (Merging: private workspaces here are
    // never changed by a record).
    if synced.on != .workspaces { synced.workspaces = synced.workspaces.filter { kept($0.key) } }
    if synced.on != .everywhere { synced.pinned = false }
    return synced
  }

  /// A `webext` record as this Mac sends it: its own (`webextRecord`), against what it showed of the account's row
  /// (`shown`; nil: none). A workspace it showed and no longer has goes null (it left it here: turned off, moved to
  /// everywhere, or the workspace deleted); one kept here is neither sent nor nulled (not this Mac's to change). On only in
  /// workspaces kept here, it says nothing of `on` (the account's off or workspaces stands, and a later move into a synced
  /// workspace goes up), unless it showed it on everywhere: that's the person's move here, and it goes up as
  /// "workspaces" (off on the other Macs).
  nonisolated static func outgoingWebext(_ mine: LiveFields, shown: LiveFields?, kept: (String) -> Bool) -> LiveFields {
    guard let shown else { return mine }
    var out = mine
    if mine["on"] == .string(SyncedExtension.On.workspaces.rawValue), !mine.keys.contains(where: { workspaceID(field: $0) != nil }),
       shown["on"] != .string(SyncedExtension.On.everywhere.rawValue) {
      out["on"] = nil
    }
    for (field, value) in shown where value != .null && mine[field] == nil {
      guard let workspace = workspaceID(field: field), !kept(workspace) else { continue }
      out[field] = .null
    }
    return out
  }
}

extension LiveSyncApplier {
  /// The extensions and defaults the plan brings (`LiveExtensions.swift`). Returns how many records changed, the fields
  /// declined (a default's "on": it stays on everywhere here, held), and the records that failed.
  func applyExtensions(_ plan: LiveApplyPlan) -> (changed: Int, declined: [LiveRecordKey: Set<String>], failed: Set<LiveRecordKey>) {
    // Without the model (not attached yet), or before Chrome's list is in (the launch's first moments), they wait.
    guard let model = sources.extensions else {
      return (0, [:], Set(plan.upserts.keys).union(plan.deletes).filter { LiveSyncRecords.extensionCollections.contains($0.collection) })
    }
    // Before Chrome's list is in (the launch's first moments), what's installed here isn't known: nothing is placed,
    // uninstalled or picked from a guess. They wait (unapplied), and go once the list is in (`LiveSyncService.noteExtensions`).
    guard model.isInstalledListCurrent else {
      let keys = Set(plan.upserts.keys).union(plan.deletes).filter { LiveSyncRecords.extensionCollections.contains($0.collection) }
      return (0, [:], keys)
    }
    var changed = 0
    var declined: [LiveRecordKey: Set<String>] = [:]
    var failed = Set<LiveRecordKey>()
    let kept = { (id: String) in LiveSyncRecords.keepsExtensions(ofWorkspace: id, in: library) }
    for key in plan.deletes.filter({ $0.collection == LiveSyncRecords.webext }).sorted() {
      // Kept over the account's uninstall (a join): its record goes up again.
      if model.takeSyncedRemoval(key.id, union: extensionsUnion) { library.changeLog.touchSetting(LiveSyncRecords.extensionsSetting) }
      changed += 1
    }
    for (key, fields) in plan.upserts.filter({ $0.key.collection == LiveSyncRecords.webext }).sorted(by: { $0.key < $1.key }) {
      guard ExtensionsModel.syncs(id: key.id) else { continue }
      guard let synced = LiveSyncRecords.syncedExtension(fields, over: model.settings.account[key.id], id: key.id, kept: kept) else {
        failed.insert(key)
        continue
      }
      if !model.takeSynced(key.id, synced) {
        declined[key] = Set(fields.keys.filter { $0 == "on" || LiveSyncRecords.workspaceID(field: $0) != nil })
      }
      changed += 1
    }
    // A delete of the defaults (no Mac makes one: it's always there; Reset account) is let go: this Mac's go up again.
    if plan.deletes.contains(LiveSyncRecords.extDefaultsKey) { library.changeLog.touchSetting(LiveSyncRecords.extensionsSetting) }
    if let f = plan.upserts[LiveSyncRecords.extDefaultsKey] {
      if let v = f["passwordManager"]?.string { model.takeSyncedDefault(v, kind: .passwordManager) }
      if let v = f["adBlocker"]?.string { model.takeSyncedDefault(v, kind: .adBlocker) }
      changed += 1
    }
    return (changed, declined, failed)
  }
}
