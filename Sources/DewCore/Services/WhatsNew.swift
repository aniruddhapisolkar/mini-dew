import Foundation

/// The "What's new" history a published build carries (`WhatsNew.json` in the app's resources). The update publisher
/// writes it from its release journal: one entry per published build, each with a short line per landed PR, newest
/// first. It is cumulative, so a build that skipped a few updates still has the notes for all of them.
public struct WhatsNewHistory: Codable, Equatable, Sendable {
  public struct Release: Codable, Equatable, Sendable {
    /// `CFBundleVersion` of the published build.
    public var build: Int
    /// `CFBundleShortVersionString`, e.g. "0.0.4".
    public var version: String
    public var notes: [String]
    /// The release's "Help:" lines (what the person should know about a change, for Dew Agent's Help; not shown in What's
    /// new). Absent in files from before them.
    public var help: [String]

    public init(build: Int, version: String, notes: [String], help: [String] = []) {
      self.build = build
      self.version = version
      self.notes = notes
      self.help = help
    }

    enum CodingKeys: String, CodingKey { case build, version, notes, help }

    public init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      build = try c.decode(Int.self, forKey: .build)
      version = try c.decode(String.self, forKey: .version)
      notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
      help = try c.decodeIfPresent([String].self, forKey: .help) ?? []
    }
  }

  public static let resourceName = "WhatsNew"
  public static let schemaVersion = 1

  public var schema: Int
  public var releases: [Release]

  public init(releases: [Release]) {
    self.schema = Self.schemaVersion
    self.releases = releases
  }

  /// The bundled history, or nil (development builds have none; an unknown schema is ignored).
  public static func load(bundle: Bundle = .main) -> WhatsNewHistory? {
    guard let url = bundle.url(forResource: resourceName, withExtension: "json"),
          let data = try? Data(contentsOf: url) else { return nil }
    return decode(data)
  }

  public static func decode(_ data: Data) -> WhatsNewHistory? {
    guard let history = try? JSONDecoder().decode(WhatsNewHistory.self, from: data), history.schema == schemaVersion else { return nil }
    return history
  }

  /// Releases with notes after `lastSeen`, up to and including `current`, newest first.
  public func releases(after lastSeen: Int, upTo current: Int) -> [Release] {
    releases.filter { $0.build > lastSeen && $0.build <= current && !$0.notes.isEmpty }.sorted { $0.build > $1.build }
  }

  /// Every release with notes up to `current`, newest first (the What's New menu item).
  public func releases(upTo current: Int) -> [Release] {
    releases(after: Int.min, upTo: current)
  }
}

/// What the update card shows (`WhatsNewModalView`): the update it is about, the releases before it, the version the
/// person came from, and the builds whose fixed reports it lists.
public struct WhatsNewCard: Equatable, Sendable {
  /// The title's version: always the running app's ("Dew 0.0.96 is here!").
  public var version: String
  /// The running build.
  public var build: Int
  /// The releases with notes on the card, newest first: every one after the update's `since` (uncapped), or the
  /// newest one from the menu. Empty on a fixes-only card.
  public var releases: [WhatsNewHistory.Release]
  /// Older releases with notes, newest first, at most `earlierLimit` (Earlier updates).
  public var earlier: [WhatsNewHistory.Release]
  /// The version the person updated from, when the history has that exact build; nil from the menu.
  public var fromVersion: String?
  /// Fixed reports listed are those fixed after `fixesAfter`, up to and including `fixesThrough`.
  public var fixesAfter: Int
  public var fixesThrough: Int
  /// Shown by itself after an update (not from the menu).
  public var afterUpdate: Bool

  public init(version: String, build: Int, releases: [WhatsNewHistory.Release], earlier: [WhatsNewHistory.Release] = [],
              fromVersion: String? = nil, fixesAfter: Int, fixesThrough: Int, afterUpdate: Bool) {
    self.version = version; self.build = build; self.releases = releases; self.earlier = earlier
    self.fromVersion = fromVersion; self.fixesAfter = fixesAfter; self.fixesThrough = fixesThrough; self.afterUpdate = afterUpdate
  }

  /// A release on the card gets its own version heading when the card holds more than one, or when it isn't the
  /// title's version (a skipped release, with no notes for the running build).
  public var releasesNeedHeadings: Bool { releases.count > 1 || releases.contains { $0.version != version } }

  /// The label before the release notes when fixed reports come first: "Also since your last update" after an update
  /// whose card holds a release other than the running one, else "Also in this update".
  public var alsoLabel: String {
    afterUpdate && releases.contains { $0.build != build } ? "Also since your last update" : "Also in this update"
  }

  /// Earlier updates' subtitle: before the oldest release on the card, or the running version on a fixes-only card.
  public var earlierBoundary: String { releases.last?.version ?? version }
}

extension WhatsNewHistory {
  /// The card after an update from `since` to `currentBuild`: every release with notes in between (uncapped), the
  /// older ones under Earlier updates (at most `earlierLimit`), the exact version of `since` from the whole history,
  /// and the reports fixed in (since, currentBuild].
  public func card(afterUpdateFrom since: Int, currentBuild: Int, currentVersion: String, earlierLimit: Int = 10) -> WhatsNewCard {
    WhatsNewCard(version: currentVersion, build: currentBuild, releases: releases(after: since, upTo: currentBuild),
                 earlier: Array(releases(upTo: since).prefix(earlierLimit)),
                 fromVersion: releases.first { $0.build == since }?.version,
                 fixesAfter: since, fixesThrough: currentBuild, afterUpdate: true)
  }

  /// The card from What's New in the menu: the newest release with notes, the ones before it under Earlier updates,
  /// and the reports fixed in that release (after the release before it). Nil with no notes at all.
  public func menuCard(currentBuild: Int, currentVersion: String, earlierLimit: Int = 10) -> WhatsNewCard? {
    let noted = releases(upTo: currentBuild)
    guard let selected = noted.first else { return nil }
    let earlier = Array(noted.dropFirst().prefix(earlierLimit))
    return WhatsNewCard(version: currentVersion, build: currentBuild, releases: [selected], earlier: earlier,
                        fixesAfter: earlier.first?.build ?? selected.build - 1, fixesThrough: selected.build, afterUpdate: false)
  }
}

/// When the What's new modal shows: once per newly installed build, per profile (the profile's defaults keep the last
/// build it was shown). A profile with no record yet (a fresh install, the first launch after the bootstrap DMG, a new
/// profile) records the current build without showing anything.
public enum WhatsNewSchedule {
  public static let lastSeenBuildKey = "whatsNewLastSeenBuild"

  public enum Decision: Equatable {
    /// Nothing to do.
    case none
    /// Record `currentBuild` as seen without showing anything.
    case record
    /// Show these releases, then record `currentBuild` as seen.
    case show([WhatsNewHistory.Release])
  }

  public static func decide(history: WhatsNewHistory, currentBuild: Int, lastSeen: Int?) -> Decision {
    guard let lastSeen else { return .record }
    if lastSeen == currentBuild { return .none }
    // Older than what this profile already saw (a downgrade): just re-baseline.
    if lastSeen > currentBuild { return .record }
    let releases = history.releases(after: lastSeen, upTo: currentBuild)
    return releases.isEmpty ? .record : .show(releases)
  }
}
