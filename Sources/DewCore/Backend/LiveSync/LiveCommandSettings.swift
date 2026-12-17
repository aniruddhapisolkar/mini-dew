import Foundation

/// The keyboard and search settings (`CommandSettings`, the Shortcuts tab and General's search, quit and blur switches) as
/// live sync's records:
/// - `commandsettings/all`: every setting that goes with the account, a field each;
/// - `remap/<command id>`: a command's own shortcuts (Preferences › Shortcuts), its whole list in one field (`keys`), so
///   two Macs remapping different commands both keep theirs. No record: the command's default shortcuts. A command
///   whose saved keys read as saved (`CommandSettings.keysSavedSinceAnywhere`) also carries them in `saved`.
/// - `sitesearch/<keyword>`: one of the person's Site Search keywords (`CommandSettings.siteSearchShortcuts`), its
///   address in `address` (sealed, under an opaque id, on a sealed account). A record each, so two Macs adding different
///   keywords both keep theirs, a removal is the record's delete, and on the same keyword the later edit wins. Dew's own
///   keywords (`SiteSearch.builtIn`) are never records: only the person's are, one that replaces a built-in included.
/// - `sitesearchoff/<keyword>`: one of Dew's own keywords turned off (`CommandSettings.siteSearchOff`), `off` true (sealed,
///   under an opaque id, on a sealed account: the sealed value carries the keyword to the other Macs). Turning it on again
///   is the record's delete. Only built-in keywords are records, sent or taken.
///
/// Collections of their own, not records of `settings`: a build from before this compares `settings` as a whole and
/// would delete a record there it doesn't make, at every start; a collection it doesn't know it leaves alone. This Mac's
/// own (`CommandSettings.accountSettings`) never goes: the override key, and tips shown.
///
/// What a profile started with (`CommandSettings.untouched`) isn't sent, so a new Mac's defaults never replace the
/// keyboard the person set up on another one; the account's values replace it when they come.
///
/// At the first sync the first Mac to update keeps its keyboard, whole: until a Mac's settings met
/// the account's (`LiveSyncState.commandsJoined`), its settings go up dated `firstTime(now:)` (older than anything the
/// server has, and earlier the later they were first noted) and its remaps wait. When the account's settings come from
/// another Mac, they're applied with that Mac's remaps, and this Mac's remaps the account doesn't have go; when they're
/// this Mac's own (`isOwn`), its remaps go up. Once met, a "Reset account" doesn't start it over.
///
/// Site Search's keywords and the built-in ones turned off meet the account's together, on their own
/// (`LiveSyncState.siteSearchJoined`, `isSiteSearchFirstSync`), and add up rather than the first Mac's winning whole:
/// until the first apply after this Mac took the account's rows in (`LiveSyncService.noteSiteSearchJoined`), this Mac's
/// own stay where the account has a record of the same keyword (another Mac's address, its removal, or a built-in turned
/// on again) and go up again, and the account's others join this Mac's. They go up as edits of now, never dated
/// `firstTime(now:)`. After that the later edit wins. Rows an earlier
/// build took in and left wait to be applied (`v31-site-search-sync`), so they're never taken for ones removed here.
@MainActor
public extension LiveSyncRecords {
  nonisolated static let commandSettings = "commandsettings"
  nonisolated static let remap = "remap"
  /// The one `commandSettings` record's id.
  nonisolated static let commandSettingsID = "all"
  /// The change log's setting key for the command settings (`ModelChangeLog.touchSetting`).
  nonisolated static let commandsSetting = "live.commands"
  nonisolated static let siteSearch = "sitesearch"
  nonisolated static let siteSearchOff = "sitesearchoff"
  /// Site Search's lists: the person's keywords, and Dew's own turned off.
  nonisolated static let siteSearchCollections: Set<String> = [siteSearch, siteSearchOff]
  nonisolated static let commandCollections: Set<String> = [commandSettings, remap, siteSearch, siteSearchOff]
  /// Whether a record of these collections made here is a first sync's: until this Mac's keyboard settings met the
  /// account's (`LiveSyncState.commandsJoined`). Then the settings go up dated `firstTime(now:)` and the remaps wait.
  /// After that a new remap is an edit like any other. Site Search's never are: this Mac's stay at the first meeting
  /// (`isSiteSearchFirstSync`), so they go up as edits of now.
  nonisolated static func isFirstSync(_ key: LiveRecordKey, _ state: LiveSyncState) -> Bool {
    !siteSearchCollections.contains(key.collection) && commandCollections.contains(key.collection) && !state.commandsJoined
  }

  /// Site Search's join rule, for its keywords and the built-ins turned off alike: until they met the account's
  /// (`LiveSyncState.siteSearchJoined`), this Mac's own stay over the account's record of the same keyword (an address,
  /// a removal, a built-in turned on again) and go up again (`LiveSyncApplier.siteSearchUnion`), and the account's others
  /// are added. After that the later edit wins.
  nonisolated static func isSiteSearchFirstSync(_ state: LiveSyncState) -> Bool { !state.siteSearchJoined }

  nonisolated static let commandSettingsKey = LiveRecordKey(commandSettings, commandSettingsID)

  /// The account's `commandsettings` row is this Mac's own: written by it, or holding a value it sent (same value, same
  /// time: what it has pending), as when its push's answer was lost and another Mac wrote the row since.
  nonisolated static func isOwn(_ row: LiveRow, device: String, pending: LiveSyncState.Pending?) -> Bool {
    if row.device == device { return true }
    return pending?.fields.contains { field, mine in row.times[field] == mine.time && row.fields[field] == mine.value } ?? false
  }

  /// A record as this Mac has it, with what the server's row holds that this build doesn't write: the clash object's
  /// keys a newer Dew added stay, so this build's record isn't a change of them.
  nonisolated static func keepingUnknown(_ fields: LiveFields, base: LiveFields?) -> LiveFields {
    guard var clash = fields["clash"]?.object, let theirs = base?["clash"]?.object else { return fields }
    for (key, value) in theirs where clash[key] == nil { clash[key] = value }
    var out = fields
    out["clash"] = .object(clash)
    return out
  }

  /// When a record of these collections made here at `now` (ms) with no row of the server's goes up: before any real
  /// edit (2001, not 2026), so a row the server already has wins over it, and earlier the later it's made, so of two
  /// Macs that each send theirs before seeing the other's, the first keeps its values (equal times would go by device
  /// id). The server takes any time from 0 up to its clock.
  nonisolated static func firstTime(now: Double) -> Double { max(1, 1e12 - now / 1000) }

  /// The collections a whole library's records cover, for these sources: the command settings' only with the store. Not
  /// the extensions': they're compared on their own (`LiveSyncService.outgoingExtensions`).
  nonisolated static func structure(withCommands: Bool) -> Set<String> {
    withCommands ? structure : structure.subtracting(commandCollections)
  }

  /// The command settings' records as this Mac has them now: none while untouched.
  static func commandRecords(_ sources: LiveSyncSources) -> [LiveRecordKey: LiveFields] {
    guard let store = sources.shortcuts?.settings, !store.settings.untouched else { return [:] }
    let settings = store.settings
    var out = [LiveRecordKey(commandSettings, commandSettingsID): commandSettingsRecord(settings, local: store.searchFromAnyAppIsLocal)]
    for (id, shortcuts) in settings.remappedCommands {
      out[LiveRecordKey(remap, id)] = remapRecord(shortcuts, saved: settings.keysSavedSinceAnywhere.contains(id))
    }
    for (keyword, address) in settings.siteSearchShortcuts where syncsKeyword(keyword) {
      out[LiveRecordKey(siteSearch, keyword)] = siteSearchRecord(address)
    }
    for keyword in settings.siteSearchOff where isBuiltInKeyword(keyword) { out[LiveRecordKey(siteSearchOff, keyword)] = siteSearchOffRecord }
    return out
  }

  static func commandRecord(for key: LiveRecordKey, in sources: LiveSyncSources) -> LiveFields? {
    guard let store = sources.shortcuts?.settings, !store.settings.untouched else { return nil }
    let settings = store.settings
    switch key.collection {
    case commandSettings: return key.id == commandSettingsID ? commandSettingsRecord(settings, local: store.searchFromAnyAppIsLocal) : nil
    case remap: return settings.remappedCommands[key.id].map { remapRecord($0, saved: settings.keysSavedSinceAnywhere.contains(key.id)) }
    case siteSearch: return syncsKeyword(key.id) ? settings.siteSearchShortcuts[key.id].map(siteSearchRecord) : nil
    case siteSearchOff: return isBuiltInKeyword(key.id) && settings.siteSearchOff.contains(key.id) ? siteSearchOffRecord : nil
    default: return nil
    }
  }

  /// A Site Search keyword as a record id: one Settings saves (letters and digits, two or more, lowercase:
  /// `SiteSearchKeywords.problem`). Anything else stays on this Mac: the server's ids are at most 256 characters, and a
  /// keyword typed in Lazy Search is lowercased before it's looked up.
  nonisolated static func syncsKeyword(_ keyword: String) -> Bool {
    keyword.count >= 2 && keyword.count <= 64 && keyword == SiteSearchKeywords.normalizedKeyword(keyword)
      && keyword.allSatisfy { $0.isLetter || $0.isNumber }
  }

  nonisolated static func siteSearchRecord(_ address: String) -> LiveFields { ["address": .string(address)] }

  /// A built-in keyword turned off: a record needs a field (the server takes none without), and on a sealed account its
  /// sealed value is what carries the keyword under the opaque id.
  nonisolated static let siteSearchOffRecord: LiveFields = ["off": .bool(true)]

  /// One of Dew's own keywords, as `SiteSearch.builtIn` names it. Another (a newer Dew's built-in) is never sent from
  /// here, and one that comes waits unapplied.
  nonisolated static func isBuiltInKeyword(_ keyword: String) -> Bool { SiteSearchKeywords.replacedBuiltIn(keyword)?.keyword == keyword }

  /// A keyword record's address; nil when it isn't one Settings would save (a newer Dew's, or not readable).
  nonisolated static func siteSearchAddress(keyword: String, _ fields: LiveFields) -> String? {
    guard syncsKeyword(keyword), let address = fields["address"]?.string,
          SiteSearchKeywords.problem(keyword: keyword, address: address, in: [:]) == nil else { return nil }
    return address
  }

  /// `clash`'s `byHand` is always false: Dew no longer keeps a hand-picked clash option across a style switch, and an
  /// older Dew that reads it (and keeps a choice marked true) then moves it with the style too. Incoming ones are read past.
  ///
  /// `local`: "Search from anywhere" left out (a dev copy's own, `CommandSettingsStore.searchFromAnyAppIsLocal`): a field
  /// a record doesn't carry is never sent, and the account's value stays as it is.
  nonisolated static func commandSettingsRecord(_ s: CommandSettings, local: Bool = false) -> LiveFields {
    var record: LiveFields = [
      "style": .string(s.shortcutMappingMode.rawValue),
      "singleKeys": .bool(s.enableSingleKeyShortcuts),
      "focusToggle": .bool(s.mergeEnterAndExitFocusMode),
      "clash": .object(["choice": .string(clashName(s.shortcutPreference)), "byHand": .bool(false)]),
      "searchFromAnyApp": .bool(s.searchFromAnyApp),
      "blur": .bool(s.allowBlurBehindModals),
      "quitProtection": .bool(!s.blockAccidentalQuitProtection),
      "searchEngine": .string(s.preferredSearchEngine.rawValue),
      "expertMode": .bool(s.expertMode),
    ]
    if local { record["searchFromAnyApp"] = nil }
    return record
  }

  /// A command's shortcuts, each as its keycap tokens (`["shift", "command", "k"]`, what `Shortcut(strings:)` reads);
  /// `[]`: every one removed.
  ///
  /// `saved`: the keys read as saved (`CommandSettings.keysSavedSinceAnywhere`), not by the rules for keys saved before a
  /// default moved (`ShortcutStore.rebuild`). Then `saved` holds a copy of `keys`, and the keys read as saved wherever the
  /// two match (`remapReadsAsSaved`). A copy, not a flag: a field a record leaves out is never sent, so a Mac without the
  /// mark sends nothing over another Mac's; and an older build, which reads and sends only `keys`, changes the keys
  /// without the copy, so they read by those rules again.
  nonisolated static func remapRecord(_ shortcuts: [Shortcut], saved: Bool = false) -> LiveFields {
    let keys = LiveValue.array(shortcuts.map { .array($0.strings.map(LiveValue.string)) })
    return saved ? ["keys": keys, "saved": keys] : ["keys": keys]
  }

  /// Whether a remap record's keys read as saved: its `saved` copy matches them (`remapRecord`).
  nonisolated static func remapReadsAsSaved(_ fields: LiveFields) -> Bool {
    fields["keys"] != nil && fields["saved"] == fields["keys"]
  }

  /// A remap record's shortcuts; nil when one of them doesn't read here (a key a newer Dew knows).
  nonisolated static func remapShortcuts(_ fields: LiveFields) -> [Shortcut]? {
    guard let list = fields["keys"]?.array else { return nil }
    var out: [Shortcut] = []
    for item in list {
      // Read back exactly: an unknown key name would otherwise read as its first letter.
      guard let tokens = item.array?.compactMap(\.string), tokens.count == item.array?.count,
            let shortcut = Shortcut(strings: tokens), !shortcut.isFake, shortcut.strings == tokens else { return nil }
      out.append(shortcut)
    }
    return out
  }

  /// "When shortcuts clash" by its `dew settings shortcut-conflicts` name.
  nonisolated static func clashName(_ preference: ShortcutModePreference) -> String {
    DewSettings.conflictNames.first { $0.1 == preference }?.0 ?? String(preference.rawValue)
  }

  nonisolated static func clashPreference(_ name: String) -> ShortcutModePreference? {
    DewSettings.conflictNames.first { $0.0 == name }?.1
  }

  /// A search engine from a record: a known one, or a custom one's address template (not a newer Dew's engine name, which
  /// would read as a template here).
  nonisolated static func searchEngine(_ raw: String) -> SearchEngine? {
    let engine = SearchEngine(rawValue: raw)
    guard case .custom(let template) = engine else { return engine }
    return template.contains("://") ? engine : nil
  }
}

extension LiveSyncApplier {
  /// The command settings and remaps the plan brings, applied as they are: switching the shortcut style here doesn't
  /// move the other settings with it (`CommandEnvironment.setMappingMode`), the other Mac's are already in the record.
  /// A value this build doesn't know (a newer Dew's) is declined: this Mac's stays, held, and isn't sent over it.
  /// A remap that doesn't read here fails: it stays unapplied (tried again after each sync), so it's never taken for one
  /// deleted here. Returns how many records changed, the fields declined, and the records that failed.
  func applyCommands(_ plan: LiveApplyPlan) -> (changed: Int, declined: [LiveRecordKey: Set<String>], failed: Set<LiveRecordKey>) {
    guard let shortcuts = sources.shortcuts else { return (0, [:], []) }
    var failed = Set<LiveRecordKey>()
    let all = LiveRecordKey(LiveSyncRecords.commandSettings, LiveSyncRecords.commandSettingsID)
    var settings = shortcuts.settings.settings
    var declined: [LiveRecordKey: Set<String>] = [:]
    var changed = 0
    var took = false
    if let f = plan.upserts[all] {
      took = true
      changed += 1
      func read<T>(_ field: String, _ parse: (LiveValue) -> T?, _ set: (T) -> Void) {
        guard let value = f[field] else { return }
        if let parsed = parse(value) { set(parsed) } else { declined[all, default: []].insert(field) }
      }
      read("style", { $0.string.flatMap(ShortcutMappingMode.init(rawValue:)) }) { settings.shortcutMappingMode = $0 }
      read("singleKeys", \.bool) { settings.enableSingleKeyShortcuts = $0 }
      read("focusToggle", \.bool) { settings.mergeEnterAndExitFocusMode = $0 }
      read("clash", { $0.object?["choice"]?.string.flatMap(LiveSyncRecords.clashPreference) }) { settings.shortcutPreference = $0 }
      if !shortcuts.settings.searchFromAnyAppIsLocal { read("searchFromAnyApp", \.bool) { settings.searchFromAnyApp = $0 } }
      read("blur", \.bool) { settings.allowBlurBehindModals = $0 }
      read("quitProtection", \.bool) { settings.blockAccidentalQuitProtection = !$0 }
      read("searchEngine", { $0.string.flatMap(LiveSyncRecords.searchEngine) }) { settings.preferredSearchEngine = $0 }
      // An older Dew's `researchEngine` (Look it up's engine, which Dew no longer has) is let go.
      read("expertMode", \.bool) { settings.expertMode = $0 }
    }
    // A delete of it (no Mac makes one: it's always there) is let go: this Mac's values stay, and go up again.
    if plan.deletes.contains(all) { library.changeLog.touchSetting(LiveSyncRecords.commandsSetting) }
    for (key, fields) in plan.upserts where key.collection == LiveSyncRecords.remap {
      took = true
      // Only the `saved` copy is new (this Mac's own keys are newer, and go up with their own copy, or none).
      if fields["keys"] == nil { continue }
      guard let list = LiveSyncRecords.remapShortcuts(fields) else {
        failed.insert(key)
        continue
      }
      // Under the command's id now (`CommandSettings.currentIDs`): a Mac on an earlier build may send one it had before,
      // and the record under the id now wins. A delete stays by the id it names: a Mac that renamed its remap deletes
      // the old id's record beside the new one's.
      let id = CommandID(key.id).rawValue
      if id != key.id, plan.upserts[LiveRecordKey(LiveSyncRecords.remap, id)] != nil { continue }
      // The keys read as saved when their `saved` copy matches (`remapRecord`). Other keys than this Mac's without it
      // (an older build's, or keys saved before the mark) read by `ShortcutStore.rebuild`'s rules for keys saved before a
      // default moved. The same keys without it (this Mac's own, sent by a build without the copy) keep the mark here,
      // and the copy goes up (`LiveSyncService.applyUnapplied` notes the keyboard settings again).
      if LiveSyncRecords.remapReadsAsSaved(fields) {
        settings.keysSavedSinceAnywhere.insert(id)
      } else if settings.remappedCommands[id] != list {
        settings.keysSavedSinceAnywhere.remove(id)
      }
      settings.remappedCommands[id] = list
      changed += 1
    }
    for key in plan.deletes where key.collection == LiveSyncRecords.remap {
      took = true
      if settings.remappedCommands.removeValue(forKey: key.id) != nil { changed += 1 }
    }
    // Site Search keywords, each as the account has it. One that doesn't read here (a newer Dew's address) waits,
    // unapplied, like a remap: this Mac's own of that keyword stays meanwhile. At the first meeting (`siteSearchUnion`)
    // this Mac's own keyword, or built-in turned off, stays over the account's and goes up again.
    var keptOwn = false
    for (key, fields) in plan.upserts where key.collection == LiveSyncRecords.siteSearch {
      took = true
      guard let address = LiveSyncRecords.siteSearchAddress(keyword: key.id, fields) else {
        failed.insert(key)
        continue
      }
      if siteSearchUnion, let mine = settings.siteSearchShortcuts[key.id], mine != address {
        keptOwn = true
        continue
      }
      if settings.siteSearchShortcuts[key.id] != address {
        settings.siteSearchShortcuts[key.id] = address
        changed += 1
      }
    }
    for key in plan.deletes where key.collection == LiveSyncRecords.siteSearch {
      took = true
      if siteSearchUnion, settings.siteSearchShortcuts[key.id] != nil {
        keptOwn = true
        continue
      }
      if settings.siteSearchShortcuts.removeValue(forKey: key.id) != nil { changed += 1 }
    }
    // Built-in keywords turned off, and on again (the delete). One this build doesn't have waits, unapplied.
    for (key, fields) in plan.upserts where key.collection == LiveSyncRecords.siteSearchOff {
      took = true
      guard LiveSyncRecords.isBuiltInKeyword(key.id), fields["off"]?.bool == true else {
        failed.insert(key)
        continue
      }
      if settings.siteSearchOff.insert(key.id).inserted { changed += 1 }
    }
    for key in plan.deletes where key.collection == LiveSyncRecords.siteSearchOff {
      took = true
      if siteSearchUnion, settings.siteSearchOff.contains(key.id) {
        keptOwn = true
        continue
      }
      if settings.siteSearchOff.remove(key.id) != nil { changed += 1 }
    }
    // Noted again, so what stayed goes up over the account's.
    if keptOwn { library.changeLog.touchSetting(LiveSyncRecords.commandsSetting) }
    guard took else { return (0, declined, failed) }
    // The account's now: what goes up from here is this Mac's changes to it.
    settings.untouched = false
    let rebuild = settings.shortcutMappingMode != shortcuts.settings.settings.shortcutMappingMode
      || settings.remappedCommands != shortcuts.settings.settings.remappedCommands
      || settings.keysSavedSinceAnywhere != shortcuts.settings.settings.keysSavedSinceAnywhere
    shortcuts.settings.settings = settings
    if rebuild { shortcuts.rebuild() }
    return (changed, declined, failed)
  }
}
