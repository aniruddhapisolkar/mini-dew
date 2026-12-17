import Foundation

/// Which of Dew's own data formats a build reads and writes: one whole number, raised only by a change an older Dew
/// can't run on. Chromium's stores have their own guard (`EngineDataMarker`); this one covers Dew's: the databases, the
/// files in the data root and the accounts' folders, and the settings.
///
/// Builds on the same format run on the same data one after another, in any order: someone can keep several versions
/// side by side and try them. Once a build on a newer format has opened the data, an older one doesn't start on it
/// (`DataFormatMarker`, checked beside the engine's marker by `NewerEngineGuard`): it says the data needs a newer Dew.
///
/// **The rule for every change to what Dew keeps.** Dew's GRDB migrators skip migrations they don't know, and every
/// reader takes a file as it finds it, so an older build runs on whatever a newer one left. A change is safe for it
/// when it only adds: a table, a column that is nullable or has a default, rows of a new kind, a field a reader may
/// leave out, a one-time fix of values that leaves their shape alone. Keep it that way:
/// - Renaming a column, table, key or file: keep the stored name and map it in code (`CodingKeys`:
///   `case pinned = "locked"`), never rename what's on disk.
/// - Removing or moving one: add the new one first and keep writing the old one; drop the old one in a later change,
///   once the builds that read only it are long gone.
/// - A migration's id, or what its body does to an existing database: never changed. An id that has to change is
///   registered under its id now and adopted before the migrator runs (`AppDatabase.adoptEarlierMigrationIDs`), its
///   earlier row kept for the builds that know only that one; its body may then change only for a new database, which
///   must end with the same tables and columns (`FreshSchemaTests` pins the whole schema).
/// - A new value of an existing enum, or a field whose meaning changes: older readers must keep what they can't read
///   (`KeptJSONFile`), never take it for empty or a default and save over it.
/// A change that can't follow these (an older build's writes would fail, it would read nothing where the data is, or it
/// would misread it) is breaking: add it to `changes` with the next format, in the same change. The test
/// `DataFormatTests.testEveryMigrationIsClassified` makes every database migration say which it is.
public enum DataFormat {
  /// The format this build reads and writes: the newest in `changes`.
  public static var current: Int { changes.map(\.format).max() ?? 0 }

  /// A change older builds can't run on.
  public struct Change: Sendable {
    /// The format it brings. Each breaking change takes the next number; several in one release may share one.
    public var format: Int
    /// What breaks for an older build, in a line.
    public var what: String
    /// The database migrations it is (`Migration.name`), if any.
    public var migrations: [String]
  }

  /// Format 1 is the first build with this check. Older builds never read the marker, so these changes, all in builds
  /// before it or in it, broke them with nothing to stop them; they're listed so the test knows every migration.
  public static let changes: [Change] = [
    Change(format: 1, what: "Before the format check: library rows out of appState's JSON (an older build sees no favorites, "
             + "profiles or rules), dew:// pages, the sign-in token's file and keys renamed (signed out), Dew Agent's "
             + "report column and run journal renamed (no page saves), favorites' table and pinned pages' columns renamed "
             + "(no favorites, no page saves)",
           migrations: ["app:v5-dew-storage", "app:v32-dew-agent-names", "app:v35-favorite-and-pinned-names"]),
    Change(format: 2, what: "Dew Agent's earlier names go: its threads' kind and title source and drawn symbols' maker under its "
             + "id now (an older build reads its threads as an outside agent's and saves them so), its AI switches' "
             + "settings (they read as their defaults) and its seals' tokens (auto mode reads as off and asks)",
           migrations: ["app:v37-dew-agent-values"]),
  ]

  /// Database migrations an older build runs on without harm: they only add, or fix values in place (the rule above).
  public static let safeForOlderBuilds: Set<String> = [
    "app:v1", "app:v2-dew-agent-reports", "app:v3-profiles", "app:v4-page-folders", "app:v6-live-sync", "app:v8-tweaks",
    "app:v9-command-settings", "app:v9-tips", "app:v10-locked-section", "app:v11-dew-agent-reports-v1c", "app:v12-shelves",
    "app:v13-bookmark-source-id", "app:v14-bookmark-keeps-title", "app:v15-tab-title-address",
    "app:v16-bookmark-sync", "app:v17-tab-title-from-visit", "app:v18-site-engine", "app:v18-agent-threads",
    "app:v19-agent-thread-title-source", "app:v20-agent-thread-used-at", "app:v21-snooze-retired",
    "app:v22-extension-sync", "app:v23-agent-thread-events", "app:v24-agent-thread-sync", "app:v25-dew-agent-run-journal",
    "app:v26-attached-side-page", "app:v27-agent-thread-lead", "app:v28-drawn-symbols",
    "app:v29-agent-thread-attachments", "app:v30-remap-saved", "app:v31-site-search-sync",
    "app:v33-dew-agent-continuation", "app:v34-page-profile",
    // Drops `tab.snoozeDate`, which no build on format 1 reads or writes.
    "app:v36-snooze-column-gone",
    // Adds `tab.keepLoaded` (not null, false by default), which an older build never reads.
    "app:v38-keep-page-loaded",
    // Adds `workspace.theme` (nullable): an older build never reads it, and its upserts leave it as it is.
    "app:v39-workspace-theme",
    "hindsight:v1",
  ]

  /// A migration's name in the lists: its database and its identifier in that database's migrator.
  public enum Migration {
    /// `AppDatabase.migrator` (each account's `Dew.sqlite`).
    public static func app(_ id: String) -> String { "app:" + id }
    /// `HindsightStore`'s migrator (`hindsight.sqlite`).
    public static func hindsight(_ id: String) -> String { "hindsight:" + id }
  }
}

/// Which Dew data format last opened this Mac's data: `<data root>/Accounts/DataFormat.json`,
/// `{"dataFormat": 1, "raisedByBuild": 812, "raisedByVersion": "0.0.158", "raisedByPath": "/Applications/Dew.app"}`.
///
/// In `Accounts/`, not the data root: every build since accounts got folders of their own puts root items it doesn't
/// know aside in `Left over/` at launch (as builds before this one did), and `Accounts/` is on every build's list, with
/// only folders read in it. Not in `Engine.json`: published builds rewrite that file from the fields they know.
///
/// Raised, never lowered, by each launch the guard covers (`NewerEngineGuard.raiseDataFormat`), before anything
/// migrates; fields it doesn't know (a newer Dew's) are kept when it's rewritten.
public struct DataFormatMarker: Equatable, Sendable {
  public static let fileName = "DataFormat.json"

  /// The newest format a Dew opened this data with. Frozen as it is, for every build to come: `dataFormat`, a positive
  /// whole number at the top of a JSON object. A file that isn't that is taken for no marker by every older build
  /// (`parse`), set aside and written again with its lower format, so a newer Dew may add fields but never reshape this.
  public var dataFormat: Int
  /// The first build that opened it on that format (`CFBundleVersion`; nil for a local build).
  public var raisedByBuild: Int?
  /// That build's version as people see it (`CFBundleShortVersionString`, "0.0.158").
  public var raisedByVersion: String?
  /// Where that copy was (its own folder, not App Translocation's), to offer it back to an older one.
  public var raisedByPath: String?

  public init(dataFormat: Int, raisedByBuild: Int? = nil, raisedByVersion: String? = nil, raisedByPath: String? = nil) {
    self.dataFormat = dataFormat
    self.raisedByBuild = raisedByBuild
    self.raisedByVersion = raisedByVersion
    self.raisedByPath = raisedByPath
  }

  public static func url(inAccounts accounts: URL) -> URL { accounts.appendingPathComponent(fileName, isDirectory: false) }

  /// The marker file's bytes for the data root `root`, nil when there is none or it can't be read.
  public static func read(dataRoot root: URL) -> Data? {
    try? Data(contentsOf: url(inAccounts: AccountDataFolders(root: root).accountsDirectory))
  }

  /// Whether an older copy may offer to open the copy at `path` instead (`raisedByPath`), from that copy's
  /// `bundleID` and `build`: another copy of this app (`thisBundleID`, not `thisAppPath`), and for a marker a published
  /// build raised, at least that build.
  public func offersCopy(atPath path: String, bundleID: String?, build: Int?, thisAppPath: String, thisBundleID: String?) -> Bool {
    guard let bundleID, bundleID == thisBundleID,
          URL(fileURLWithPath: path).standardizedFileURL.path != URL(fileURLWithPath: thisAppPath).standardizedFileURL.path
    else { return false }
    guard let raisedByBuild else { return true }
    return (build ?? 0) >= raisedByBuild
  }

  /// The marker in `data`, or nil when it isn't one (not a JSON object, no positive whole `dataFormat`).
  public static func parse(_ data: Data) -> DataFormatMarker? {
    guard let object = JSONValue.decode(data)?.object, let format = object["dataFormat"]?.number,
          format.rounded() == format, format > 0 else { return nil }
    return DataFormatMarker(dataFormat: Int(format), raisedByBuild: object["raisedByBuild"]?.int,
                            raisedByVersion: object["raisedByVersion"]?.string, raisedByPath: object["raisedByPath"]?.string)
  }

  public enum Decision: Equatable, Sendable {
    case start
    /// The data was last opened on a newer format (`marker`) than this build's.
    case refuse(DataFormatMarker)
  }

  /// Whether a build on format `current` may open the data whose marker file holds `data` (nil: no file). Only a
  /// readable marker with a higher format refuses; a missing or unreadable one is unknown, and the launch goes on.
  public static func decide(markerData data: Data?, current: Int) -> Decision {
    guard let data, let marker = parse(data), marker.dataFormat > current else { return .start }
    return .refuse(marker)
  }

  public enum Raise: Equatable, Sendable {
    /// The file was missing, not a marker, or on an older format: it now holds this build's.
    case raised
    /// It already holds this format or a newer one: left as it is.
    case unchanged
    /// The write failed, or the file is there but can't be read (never written over): whether the data is on this
    /// format is unknown, so the launch must not go on to migrate it.
    case failed(reason: String)
  }

  /// Raises the marker in `accounts` to `self` in one step (a temporary file renamed over the old one), keeping the
  /// fields it doesn't know. A file that isn't a marker (not JSON) is set aside first (`KeptJSONFile.setAside`).
  public func raise(inAccounts accounts: URL) -> Raise {
    let fm = FileManager.default
    let file = Self.url(inAccounts: accounts)
    var object: [String: JSONValue] = [:]
    if fm.fileExists(atPath: file.path) {
      let data: Data
      do { data = try Data(contentsOf: file) } catch {
        return .failed(reason: "\(Self.fileName) is there but can't be read: \(error.localizedDescription)")
      }
      if let existing = Self.parse(data) {
        if existing.dataFormat >= dataFormat { return .unchanged }
        object = JSONValue.decode(data)?.object ?? [:]
      } else {
        KeptJSONFile.setAside(file)
      }
    }
    object["dataFormat"] = .number(Double(dataFormat))
    object["raisedByBuild"] = raisedByBuild.map { .number(Double($0)) } ?? .null
    object["raisedByVersion"] = raisedByVersion.map(JSONValue.string) ?? .null
    object["raisedByPath"] = raisedByPath.map(JSONValue.string) ?? .null
    do {
      try fm.createDirectory(at: accounts, withIntermediateDirectories: true)
      try KeptJSONFile.encoded(.object(object)).write(to: file, options: .atomic)
      return .raised
    } catch {
      return .failed(reason: error.localizedDescription)
    }
  }
}
