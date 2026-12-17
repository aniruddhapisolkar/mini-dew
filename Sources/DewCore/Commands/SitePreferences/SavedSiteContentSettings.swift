import Foundation

/// Saved site rows' Location, Notifications, Auto-Play, Camera and Microphone in every persistent Chromium profile.
///
/// Chromium decides those from its own store, and an edit in Settings writes only the shared profile and the page's. So
/// a row that came from another Mac or an import, and every "separate cookies" workspace profile, never reached it:
/// Settings said Never and the site still asked. Camera and microphone too: a profile's own kept Allow is granted before
/// the row is read (`TabRuntime.answerFromSiteRow` only answers what Chromium would ask or block), and an extension's
/// offscreen document never asks at all. Their answers are rows now (a card's, `SitePreferenceRules.keepMediaAnswer`):
/// site settings are shared by every workspace's profile.
///
/// Camera and microphone answers kept in a profile before they became rows are merged into rows once per profile, the
/// first time it's used and once it has loaded (`whenProfileReady`: Chromium reads its settings only then). The merge
/// fills only what no row has a value of its own for; among the old answers it collects, Never wins
/// (`SitePreferenceRules.mergeMediaAnswers`).
///
/// Each profile keeps what was last written to it (`written`, saved across launches). The first time a profile is used
/// in a run, a row's choice the record doesn't hold yet is written (Chromium reads back its default for a site with no
/// value of its own, so a check would skip a row that equals today's default, and the site would follow the default
/// when it changes); one the record holds is only checked and written where Chromium differs. What was written there
/// before but no row holds now (a row that went back to the default or away while the profile wasn't used) is cleared. After that, a row that
/// changes (an edit, another Mac, an import) goes to every profile used in this run (`refresh`).
///
/// An inherited value is never written. For a kind with prompts (Location, Notifications) "Ask me first" isn't either:
/// it's Chromium's default, and writing ASK would undo a prompt's answer given on this Mac since. Auto-Play has no
/// prompt, so all its choices are written. A choice that goes back to what isn't written is cleared only where Chromium
/// still holds it.
@MainActor
public final class SavedSiteContentSettings {
  public typealias Choices = [ContentSettingKind: ContentSettingValue]

  /// The kinds Chromium reads from its own store, and whether "Ask me first" is written for them (`writesAsk`: no
  /// prompt answer to undo).
  public struct Kind: Sendable {
    public let permission: SitePermissionKind
    public let writesAsk: Bool
  }

  /// Camera and microphone write "Ask me first" too: a card's lasting answer is the row now, so there's none to undo.
  public static let kinds: [Kind] = [Kind(permission: .location, writesAsk: false), Kind(permission: .notifications, writesAsk: false),
                                     Kind(permission: .autoPlay, writesAsk: true), Kind(permission: .camera, writesAsk: true),
                                     Kind(permission: .microphone, writesAsk: true)]
  static let defaultsKey = "savedSiteContentSettings"
  static let mergedKey = "savedSiteContentSettings.mediaMerged"
  static let filledKey = "savedSiteContentSettings.mediaFilled"

  /// A camera / microphone answer kept in a profile: the row's host (an extension's id), the kind, the answer.
  public struct MediaAnswer: Equatable, Sendable {
    public let host: String
    public let kind: SitePermissionKind
    public let value: PagePreference.Permission
    public init(host: String, kind: SitePermissionKind, value: PagePreference.Permission) {
      self.host = host
      self.kind = kind
      self.value = value
    }
  }

  private let engine: any BrowserEngine
  private let defaults: UserDefaults?
  private let rows: () -> [PagePreference]
  /// The one-time merge of a profile's kept camera / microphone answers into rows (`filled`: what earlier merges
  /// filled); true when a row changed.
  private let mergeMedia: ((_ answers: [MediaAnswer], _ filled: inout [String: PagePreference.Permission]) -> Bool)?
  /// The profiles (`Self.key`) whose kept answers were merged (saved across launches).
  private var mediaMerged: Set<String>
  /// The profiles waiting to load for theirs.
  private var mediaMergeWaiting: Set<String> = []
  /// The merge's state, for diagnostics: the profiles merged, and those waiting to load.
  public var mediaMergeState: (merged: Set<String>, waiting: Set<String>) { (mediaMerged, mediaMergeWaiting) }
  /// What merges filled ("host|kind"): a later profile's old Never may still replace it (saved across launches).
  private var mediaFilled: [String: PagePreference.Permission]
  /// The profiles used in this run (their rows checked; they get every change).
  public private(set) var profiles: Set<ProfileKind> = []
  /// Per profile (`Self.key`), each host's choices as last written there.
  private var written: [String: [String: Choices]]

  /// `defaults` nil keeps what was written in memory only (tests).
  public init(engine: any BrowserEngine, defaults: UserDefaults?, rows: @escaping () -> [PagePreference],
              mergeMedia: ((_ answers: [MediaAnswer], _ filled: inout [String: PagePreference.Permission]) -> Bool)? = nil) {
    self.engine = engine
    self.defaults = defaults
    self.rows = rows
    self.mergeMedia = mergeMedia
    written = defaults.map(Self.load) ?? [:]
    mediaMerged = Set(defaults?.stringArray(forKey: Self.mergedKey) ?? [])
    let filled = defaults?.dictionary(forKey: Self.filledKey) as? [String: String] ?? [:]
    mediaFilled = filled.compactMapValues { $0 == "always" ? .always : $0 == "deny" ? .deny : nil }
  }

  /// The camera / microphone answers `profile` keeps (Allow, Never; not "Allow this time"), for the origins it knows.
  public static func keptMediaAnswers(engine: any BrowserEngine, profile: ProfileKind) -> [MediaAnswer] {
    engine.mediaOrigins(profile: profile).flatMap { origin -> [MediaAnswer] in
      guard let host = SitePreferenceRules.mediaRowHost(of: origin) else { return [] }
      return [SitePermissionKind.camera, .microphone].compactMap { kind in
        switch engine.contentSetting(kind.contentSetting, origin: origin, profile: profile) {
        case .allow where engine.contentSettingIsAllowedOnce(kind.contentSetting, origin: origin, profile: profile): return nil
        case .allow: return MediaAnswer(host: host, kind: kind, value: .always)
        case .block: return MediaAnswer(host: host, kind: kind, value: .deny)
        default: return nil
        }
      }
    }
  }

  /// A row's written choice per kind; a kind it leaves to Chromium's default is absent.
  public static func choices(of row: PagePreference) -> Choices {
    var out: Choices = [:]
    for kind in kinds {
      guard let value = SitePreferenceRules.permission(kind.permission, of: row)?.contentSettingValue, value != .default,
            value != .ask || kind.writesAsk else { continue }
      out[kind.permission.contentSetting] = value
    }
    return out
  }

  /// The writes that take Chromium from `before` to `after` for one origin.
  public static func writes(from before: Choices, to after: Choices) -> [ContentSettingWrite] {
    kinds.map(\.permission.contentSetting).compactMap { kind in
      if let value = after[kind] { return before[kind] == value ? nil : ContentSettingWrite(kind, value) }
      return before[kind].map { ContentSettingWrite(kind, .default, ifCurrently: $0) }
    }
  }

  /// A page is about to load in `profile`: the first time in this run, its rows are checked against Chromium (written
  /// only where it differs) and what no row holds any more is cleared. Private pages' profiles are left alone (they
  /// start from the settings changed on private pages, `TabRuntime`).
  public func profileWillLoad(_ profile: ProfileKind) {
    guard let key = Self.key(profile), !profiles.contains(profile) else { return }
    profiles.insert(profile)
    // Its kept camera / microphone answers into rows, once, when it has loaded.
    if mergeMedia != nil, !mediaMerged.contains(key), !mediaMergeWaiting.contains(key) {
      mediaMergeWaiting.insert(key)
      engine.whenProfileReady(profile) { [weak self] in self?.mergeMedia(profile, key: key) }
    }
    let current = target(Self.current(rows()), for: key)
    let before = written[key] ?? [:]
    for host in Set(before.keys).union(current.keys) {
      let now = current[host] ?? [:], was = before[host] ?? [:]
      for origin in SitePreferenceRules.origins(host: host, pageURL: nil) {
        for (kind, value) in now {
          if was[kind] == value {
            engine.reconcileContentSetting(kind, origin: origin, value: value, profile: profile)
          } else {
            engine.setContentSetting(kind, origin: origin, value: value, profile: profile)
          }
        }
        for (kind, value) in was where now[kind] == nil {
          engine.clearContentSetting(kind, origin: origin, ifCurrently: value, profile: profile)
        }
      }
    }
    if written[key] != current {
      written[key] = current
      save()
    }
  }

  /// `profile` has loaded: its kept answers into rows (marked merged only now: read before, they all read as the
  /// default); every profile used gets what changed.
  private func mergeMedia(_ profile: ProfileKind, key: String) {
    mediaMergeWaiting.remove(key)
    guard let mergeMedia, !mediaMerged.contains(key) else { refresh(); return }
    _ = mergeMedia(Self.keptMediaAnswers(engine: engine, profile: profile), &mediaFilled)
    mediaMerged.insert(key)
    defaults?.set(mediaMerged.sorted(), forKey: Self.mergedKey)
    saveFilled()
    // Its camera and microphone, held back until now, and what the merge changed, to every profile used.
    refresh()
  }

  /// The person chose `kinds` for `host` (a card's answer, an edit in Settings): theirs now, not what a merge filled, so
  /// a later profile's old Never doesn't replace it.
  public func mediaChosen(host: String, kinds: [SitePermissionKind]) {
    var changed = false
    for kind in kinds where kind == .camera || kind == .microphone {
      changed = mediaFilled.removeValue(forKey: "\(host)|\(kind.rawValue)") != nil || changed
    }
    if changed { saveFilled() }
  }

  private func saveFilled() {
    defaults?.set(mediaFilled.mapValues { $0 == .deny ? "deny" : "always" }, forKey: Self.filledKey)
  }

  /// The rows' choices for a profile: while its merge waits for it to load, its camera and microphone stay as last
  /// written there. Written before the merge reads the profile, the rows' values would be read back as its own old
  /// answers (an Allow over its Never).
  private func target(_ current: [String: Choices], for key: String) -> [String: Choices] {
    guard mediaMergeWaiting.contains(key) else { return current }
    let media: Set<ContentSettingKind> = [.camera, .microphone]
    let before = written[key] ?? [:]
    var out: [String: Choices] = [:]
    for host in Set(current.keys).union(before.keys) {
      var choices = (current[host] ?? [:]).filter { !media.contains($0.key) }
      for (kind, value) in before[host] ?? [:] where media.contains(kind) { choices[kind] = value }
      if !choices.isEmpty { out[host] = choices }
    }
    return out
  }

  /// Rows may have changed (an edit, another Mac's, an import): what differs from the last write goes to every profile
  /// used in this run.
  public func refresh() {
    let all = Self.current(rows())
    var changed = false
    for profile in profiles {
      guard let key = Self.key(profile) else { continue }
      let current = target(all, for: key)
      let before = written[key] ?? [:]
      guard before != current else { continue }
      for host in Set(before.keys).union(current.keys) {
        let writes = Self.writes(from: before[host] ?? [:], to: current[host] ?? [:])
        guard !writes.isEmpty else { continue }
        for origin in SitePreferenceRules.origins(host: host, pageURL: nil) {
          for write in writes { write.apply(to: engine, origin: origin, profile: profile) }
        }
      }
      written[key] = current
      changed = true
    }
    if changed { save() }
  }

  /// A deleted profile's record goes with its data.
  public func profileDeleted(_ profile: ProfileKind) {
    profiles.remove(profile)
    guard let key = Self.key(profile), written.removeValue(forKey: key) != nil else { return }
    save()
  }

  // MARK: Storage

  static func key(_ profile: ProfileKind) -> String? {
    switch profile {
    case .shared: return "shared"
    case .isolated(let id): return "isolated:\(id)"
    case .incognito: return nil
    }
  }

  private static func current(_ rows: [PagePreference]) -> [String: Choices] {
    var out: [String: Choices] = [:]
    for row in rows {
      guard let host = PagePreference.normalizedHost(row.host), !host.isEmpty else { continue }
      let choices = choices(of: row)
      if !choices.isEmpty { out[host] = choices }
    }
    return out
  }

  private static let names: [ContentSettingValue: String] = [.allow: "allow", .block: "block", .ask: "ask", .default: "default"]

  private func save() {
    guard let defaults else { return }
    let plist = written.mapValues { hosts in
      hosts.mapValues { choices in
        Dictionary(uniqueKeysWithValues: choices.compactMap { kind, value in Self.names[value].map { (kind.rawValue, $0) } })
      }
    }
    defaults.set(plist, forKey: Self.defaultsKey)
  }

  private static func load(_ defaults: UserDefaults) -> [String: [String: Choices]] {
    guard let plist = defaults.dictionary(forKey: defaultsKey) as? [String: [String: [String: String]]] else { return [:] }
    let values = Dictionary(uniqueKeysWithValues: names.map { ($1, $0) })
    return plist.mapValues { hosts in
      hosts.mapValues { choices in
        Dictionary(uniqueKeysWithValues: choices.compactMap { kind, value in
          ContentSettingKind(rawValue: kind).flatMap { k in values[value].map { (k, $0) } }
        })
      }
    }
  }
}
