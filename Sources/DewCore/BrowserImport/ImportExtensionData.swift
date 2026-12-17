import Foundation

/// An imported extension's own data: what it keeps in the other browser's profile under its id (its settings, sign-in,
/// cache), so it comes over as it was there instead of as a fresh install.
///
/// At import its folders are copied from the other browser's profile into a staging folder of Dew's
/// (`ImportExtensionDataSnapshot.stage`), never opened in place. Right before its install, the staged folders go into
/// the Chromium profile its source profile's cookies go to (`ImportExtensionDataSeeding.seed`), so its first run there
/// finds them. Chromium deletes these folders only when the extension is uninstalled.
public struct ImportedExtensionData: Sendable, Equatable, Codable {
  /// The staged copy: the store folders at their profile-relative paths.
  public var folder: URL
  /// The profile-relative folders staged (`ImportExtensionDataSnapshot.storePaths`).
  public var stores: [String]
  /// The Dew profile it goes to, as its Chromium profile: nil for the shared one (Personal), else the isolated
  /// profile's id (`ProfileKind.isolated(id:)`). Set when the source profile's import is applied
  /// (`BrowserImportApplier`): the same profile its cookies go to.
  public var isolatedProfileID: String?

  public init(folder: URL, stores: [String], isolatedProfileID: String? = nil) {
    self.folder = folder
    self.stores = stores
    self.isolatedProfileID = isolatedProfileID
  }

  public var profile: ProfileKind { isolatedProfileID.map { .isolated(id: $0) } ?? .shared }
}

public extension ImportedExtension {
  /// `list` with `others` added: one already there (from another source profile) keeps its first copy and takes the
  /// other's data too, since each source profile's data goes to its own Dew profile.
  static func merging(_ list: [ImportedExtension], _ others: [ImportedExtension]) -> [ImportedExtension] {
    var result = list
    for other in others {
      if let index = result.firstIndex(where: { $0.id == other.id }) {
        result[index].data += other.data
      } else {
        result.append(other)
      }
    }
    return result
  }
}

/// Copies imported extensions' own folders out of the other browser's profile (read-only: files are copied, never
/// opened; on APFS the copies are clones, so they take no space until either side changes).
public enum ImportExtensionDataSnapshot {
  /// One extension's own folders in a Chromium profile that come over, profile-relative: chrome.storage.local and
  /// .sync (a LevelDB each), and its IndexedDB (the LevelDB store and its blobs).
  ///
  /// Left behind: localStorage (one database for every origin, open while Dew runs), an IndexedDB store on Chromium's
  /// SQLite backend (`sqliteIndexedDB`: Dew's engine reads LevelDB stores only), managed storage, and what Chrome keeps
  /// about it in shared stores (alarms, rules, registered scripts: the extension makes those again) or its prefs (granted
  /// optional permissions, site access).
  public static func storePaths(_ id: String) -> [String] {
    ["Local Extension Settings/\(id)", "Sync Extension Settings/\(id)"] + indexedDBPaths(id)
  }

  static func indexedDBPaths(_ id: String) -> [String] {
    ["IndexedDB/chrome-extension_\(id)_0.indexeddb.leveldb", "IndexedDB/chrome-extension_\(id)_0.indexeddb.blob"]
  }

  /// Where Chromium's SQLite IndexedDB backend (Google's field trial) keeps an extension's databases: not copied, and
  /// with it there, its LevelDB store isn't either. Chromium uses one backend per origin, but with both on disk (the
  /// trial's stage changed between launches, or a migration left the LevelDB files) which one the browser reads
  /// depends on its trial stage (LevelDB in every stage but UseSqliteOnly), so the LevelDB one may be the stale one.
  static func sqliteIndexedDB(_ id: String) -> String { "IndexedDB/chrome-extension_\(id)_0" }

  /// LevelDB's lock and logs: not data.
  static let skippedFiles: Set<String> = ["LOCK", "LOG", "LOG.old"]

  /// What `stage` did, for the log: counts and sizes only.
  public struct Report: Equatable, Sendable {
    public var staged = 0
    public var bytes: Int64 = 0
    /// IndexedDB left out: the source's Chromium is newer than Dew's engine (Chromium drops a store with a newer schema).
    public var newerIndexedDB = 0
    /// IndexedDB on Chromium's SQLite backend: none of the extension's IndexedDB comes (`sqliteIndexedDB`).
    public var sqliteIndexedDB = 0
    /// Copies taken again because a file changed meanwhile (the browser was writing).
    public var retries = 0
    /// Not copied: not enough free space on the staging folder's volume (another volume than the source: no clones).
    public var noSpace = false

    public var line: String {
      "staged=\(staged) bytes=\(bytes) newerIndexedDB=\(newerIndexedDB) sqliteIndexedDB=\(sqliteIndexedDB) retries=\(retries) noSpace=\(noSpace)"
    }
  }

  /// Copies the folders of `ids` from `profile` into `staging/<id>/` (at their profile-relative paths). Only ids with
  /// some data come back. IndexedDB only when the browser's version (its `Last Version`) isn't newer than
  /// `engineMajor`, and the extension has no SQLite store (`sqliteIndexedDB`). A folder that changed while it was copied (the browser running) is copied again, up to 3 times, then
  /// kept as it is (Chromium repairs a LevelDB copied mid-write, or starts it fresh). On another volume than the source
  /// (no clones) nothing is copied unless the volume has room for it with 1 GB to spare.
  public static func stage(ids: [String], profile: URL, into staging: URL, engineMajor: Int?,
                           onChange: (URL) -> Void = { _ in }) -> (data: [String: ImportedExtensionData], report: Report) {
    let fm = FileManager.default
    var report = Report()
    let sourceMajor = lastVersionMajor(profile: profile)
    let copiesIndexedDB = sourceMajor == nil || engineMajor == nil || sourceMajor! <= engineMajor!
    var plan: [(id: String, paths: [String])] = []
    for id in ids where ChromiumImportReader.isExtensionID(id) {
      var paths = storePaths(id).filter { fm.fileExists(atPath: profile.appendingPathComponent($0).path) }
      if !copiesIndexedDB, paths.contains(where: indexedDBPaths(id).contains) {
        paths.removeAll(where: indexedDBPaths(id).contains)
        report.newerIndexedDB += 1
      }
      if fm.fileExists(atPath: profile.appendingPathComponent(sqliteIndexedDB(id)).path) {
        report.sqliteIndexedDB += 1
        paths.removeAll(where: indexedDBPaths(id).contains)
      }
      if !paths.isEmpty { plan.append((id, paths)) }
    }
    guard !plan.isEmpty else { return ([:], report) }
    if !sameVolume(profile, staging) {
      let needed = plan.flatMap { item in item.paths.map { listing(profile.appendingPathComponent($0)).values.reduce(0) { $0 + $1.size } } }
        .reduce(0, +)
      let free = freeSpace(at: staging)
      if let free, free < needed + 1_000_000_000 {
        report.noSpace = true
        return ([:], report)
      }
    }
    var result: [String: ImportedExtensionData] = [:]
    for (id, paths) in plan {
      let folder = staging.appendingPathComponent(id, isDirectory: true)
      var staged: [String] = []
      for path in paths {
        let target = folder.appendingPathComponent(path, isDirectory: true)
        let copy = copyConsistently(profile.appendingPathComponent(path, isDirectory: true), to: target, onChange: onChange)
        report.retries += copy.retries
        guard copy.ok else { continue }
        report.bytes += copy.bytes
        staged.append(path)
      }
      guard !staged.isEmpty else {
        try? fm.removeItem(at: folder)
        continue
      }
      result[id] = ImportedExtensionData(folder: folder, stores: staged)
      report.staged += 1
    }
    return (result, report)
  }

  /// The major version of the browser that last ran the profile (`Last Version` in its data folder); nil when unknown.
  static func lastVersionMajor(profile: URL) -> Int? {
    let file = profile.deletingLastPathComponent().appendingPathComponent("Last Version")
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
    return Int(text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").first ?? "")
  }

  struct FileStamp: Equatable { var size: Int64; var modified: Date? }

  /// Every file under `folder` (relative path → size and date), the skipped ones left out.
  static func listing(_ folder: URL) -> [String: FileStamp] {
    let fm = FileManager.default
    let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
    guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: keys) else { return [:] }
    let base = folder.standardizedFileURL.resolvingSymlinksInPath().path
    var result: [String: FileStamp] = [:]
    for case let url as URL in walker {
      guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
            !skippedFiles.contains(url.lastPathComponent) else { continue }
      let path = url.standardizedFileURL.resolvingSymlinksInPath().path
      guard path.hasPrefix(base + "/") else { continue }
      result[String(path.dropFirst(base.count + 1))] = FileStamp(size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate)
    }
    return result
  }

  /// Copies `source`'s files to `target` (clones on APFS) until a copy starts and ends with the same files, sizes and
  /// dates, at most 3 times. `onChange` runs after each copy, before the check (tests: a write meanwhile).
  static func copyConsistently(_ source: URL, to target: URL, onChange: (URL) -> Void) -> (ok: Bool, bytes: Int64, retries: Int) {
    let fm = FileManager.default
    var retries = 0
    for attempt in 1...3 {
      let before = listing(source)
      try? fm.removeItem(at: target)
      do {
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        for name in before.keys.sorted() {
          let to = target.appendingPathComponent(name)
          try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
          do {
            try fm.copyItem(at: source.appendingPathComponent(name), to: to)
          } catch where !fm.fileExists(atPath: source.appendingPathComponent(name).path) {
            continue // removed meanwhile (a compaction): the check below sees it
          }
        }
      } catch {
        try? fm.removeItem(at: target)
        return (false, 0, retries)
      }
      onChange(source)
      let after = listing(source)
      let bytes = listing(target).values.reduce(0) { $0 + $1.size }
      if after == before || attempt == 3 { return (true, bytes, retries) }
      retries += 1
    }
    return (false, 0, retries)
  }

  static func sameVolume(_ a: URL, _ b: URL) -> Bool {
    func volume(_ url: URL) -> NSObject? {
      var probe = url
      while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
      return (try? probe.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
    }
    guard let va = volume(a), let vb = volume(b) else { return false }
    return va.isEqual(vb)
  }

  static func freeSpace(at url: URL) -> Int64? {
    var probe = url
    while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
    return (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
  }
}

/// Puts staged extension data into a Chromium profile's folder before the extension is installed there, and takes it
/// out again when it won't be. Never over data the profile already has.
public enum ImportExtensionDataSeeding {
  public struct Result: Equatable, Sendable {
    /// Put in place (profile-relative).
    public var seeded: [String] = []
    /// Left out: the profile already has data there (the extension's own, or an earlier seed).
    public var skipped: [String] = []
    public var failed: [String] = []
    public init(seeded: [String] = [], skipped: [String] = [], failed: [String] = []) {
      self.seeded = seeded
      self.skipped = skipped
      self.failed = failed
    }
  }

  /// Copies each of `data`'s stores into `profile` (clones on APFS): into a temporary name next to it, then renamed, so
  /// Chromium never finds half a folder. A store whose folder is already there (and not empty) is skipped, also when
  /// it fills while its copy is made (the extension installed meanwhile and wrote): only an empty folder is replaced.
  /// `beforeMove` runs right before a copy is put in place.
  public static func seed(_ data: ImportedExtensionData, into profile: URL, beforeMove: (URL) -> Void = { _ in }) -> Result {
    let fm = FileManager.default
    var result = Result()
    for store in data.stores {
      let target = profile.appendingPathComponent(store, isDirectory: true)
      if let items = try? fm.contentsOfDirectory(atPath: target.path), !items.isEmpty {
        result.skipped.append(store)
        continue
      }
      let temporary = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).dew-\(UUID().uuidString)")
      do {
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: data.folder.appendingPathComponent(store, isDirectory: true), to: temporary)
        beforeMove(target)
        // rmdir removes only an empty folder: one with files in it now is the extension's own.
        if fm.fileExists(atPath: target.path), rmdir(target.path) != 0 {
          try? fm.removeItem(at: temporary)
          result.skipped.append(store)
          continue
        }
        try fm.moveItem(at: temporary, to: target)
        result.seeded.append(store)
      } catch {
        try? fm.removeItem(at: temporary)
        result.failed.append(store)
      }
    }
    return result
  }

  /// Takes `stores` (ones `seed` put there) out of `profile`: the extension won't be installed from the import.
  public static func remove(_ stores: [String], from profile: URL) {
    for store in stores { try? FileManager.default.removeItem(at: profile.appendingPathComponent(store, isDirectory: true)) }
  }
}

/// The import's extension data from staging to profile and away again, around `ImportExtensionInstaller`'s installs
/// (the app wires it to the engine: `profileFolder`, what the shared profile has installed).
///
/// - `seed`: before an extension's first install, each of its data goes into its profile (`ImportExtensionDataSeeding`),
///   recorded (the Mac's settings, `browserImport.seededExtensionData`) until it's settled.
/// - `added`: its staged copies go; what was seeded stays (it's the extension's data now).
/// - `notAdded`: by why it didn't come: declined or not on the store, its staged copies go and what was seeded comes
///   out; its store page opened (the person may still add it there), the staged copies go and the seeded data stays
///   (the launch sweep takes it out after 7 days if it never came); cut off by the account closing or Dew quitting,
///   everything stays for the run a later launch resumes.
/// - `sweep` (at launch): seeded data of this account's extensions still not installed after 7 days comes out; staging
///   folders no pending install needs, a day old, go.
@MainActor
public final class ImportExtensionDataSeeder {
  /// What one seed put where, kept until the extension is settled.
  public struct Record: Codable, Equatable, Sendable {
    public var account: String
    public var id: String
    public var profileFolder: URL
    public var stores: [String]
    public var date: Date
  }

  public static let recordKey = "browserImport.seededExtensionData"
  /// The staging folder's name in the data folder (the account's, or a `--user-data-dir` profile's).
  public static let stagingFolderName = "Imported extension data"
  public static let keepsSeededFor: TimeInterval = 7 * 86_400

  let profileFolder: @MainActor (ProfileKind) async -> URL?
  let installedInShared: @MainActor (String) -> Bool
  let defaults: UserDefaults
  let account: String

  public init(account: String, defaults: UserDefaults, profileFolder: @escaping @MainActor (ProfileKind) async -> URL?,
              installedInShared: @escaping @MainActor (String) -> Bool) {
    self.account = account
    self.defaults = defaults
    self.profileFolder = profileFolder
    self.installedInShared = installedInShared
  }

  public static func stagingRoot(in dataDirectory: URL) -> URL {
    dataDirectory.appendingPathComponent(stagingFolderName, isDirectory: true)
  }

  public var records: [Record] {
    defaults.data(forKey: Self.recordKey).flatMap { try? JSONDecoder().decode([Record].self, from: $0) } ?? []
  }

  private func save(_ records: [Record]) {
    if records.isEmpty { return defaults.removeObject(forKey: Self.recordKey) }
    if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: Self.recordKey) }
  }

  /// Puts each of `ext`'s data into its profile. The shared profile's is left out when the extension is installed
  /// there already; any profile keeps data it already has.
  @discardableResult
  public func seed(_ ext: ImportedExtension, now: Date = Date()) async -> [ImportExtensionDataSeeding.Result] {
    var done: [ImportExtensionDataSeeding.Result] = []
    for data in ext.data {
      if data.profile == .shared, installedInShared(ext.id) {
        done.append(.init(skipped: data.stores))
        continue
      }
      guard let folder = await profileFolder(data.profile) else {
        done.append(.init(failed: data.stores))
        continue
      }
      let result = await Task.detached(priority: .userInitiated) { ImportExtensionDataSeeding.seed(data, into: folder) }.value
      if !result.seeded.isEmpty {
        save(records + [Record(account: account, id: ext.id, profileFolder: folder, stores: result.seeded, date: now)])
      }
      done.append(result)
    }
    return done
  }

  /// It's in: its staged copies go, and the record of what was seeded (that's its data now). "In" is the shared profile's
  /// install: an isolated profile's copy comes only once it's on there (it landed off, or isn't on in that profile's
  /// workspaces), so until then the data seeded there waits unread (Chromium never opens it without the extension), and
  /// the copy made later starts from it, the import's snapshot. Nothing sweeps it: it's the person's own, in their own
  /// profile.
  public func added(_ ext: ImportedExtension) {
    removeStaged(ext)
    save(records.filter { !($0.account == account && $0.id == ext.id) })
  }

  /// It won't come from the import, for the reason its `state` says (`ImportExtensionInstaller`'s): cut off
  /// (`.stopped`) keeps everything for the resumed run; its store page (`.storePage`) keeps what was seeded; anything
  /// else takes the seeded data out. The staged copies go unless it was cut off.
  public func notAdded(_ ext: ImportedExtension, state: ImportExtensionState) {
    guard state != .stopped else { return }
    removeStaged(ext)
    guard state != .storePage else { return }
    var left: [Record] = []
    for record in records {
      if record.account == account, record.id == ext.id, !installedInShared(ext.id) {
        ImportExtensionDataSeeding.remove(record.stores, from: record.profileFolder)
      } else {
        left.append(record)
      }
    }
    save(left)
  }

  /// At launch: this account's seeded data whose extension still isn't installed after 7 days comes out (an installed
  /// one's record just goes); staging folders under `stagingRoot` that no pending install refers to (`keep`) and that
  /// are a day old go.
  public func sweep(stagingRoot: URL?, keep: Set<URL>, now: Date = Date()) {
    var left: [Record] = []
    for record in records {
      guard record.account == account else {
        left.append(record)
        continue
      }
      if installedInShared(record.id) || !FileManager.default.fileExists(atPath: record.profileFolder.path) { continue }
      if now.timeIntervalSince(record.date) < Self.keepsSeededFor {
        left.append(record)
        continue
      }
      ImportExtensionDataSeeding.remove(record.stores, from: record.profileFolder)
    }
    save(left)
    guard let stagingRoot, let runs = try? FileManager.default.contentsOfDirectory(at: stagingRoot, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
    let kept = keep.map { $0.standardizedFileURL.path }
    for run in runs {
      let path = run.standardizedFileURL.path
      if kept.contains(where: { $0.hasPrefix(path + "/") }) { continue }
      let date = (try? run.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
      if now.timeIntervalSince(date) >= 86_400 { try? FileManager.default.removeItem(at: run) }
    }
  }

  /// Removes `ext`'s staged folders, and the folders above them up to the run's when they're left empty.
  func removeStaged(_ ext: ImportedExtension) {
    let fm = FileManager.default
    for data in ext.data {
      try? fm.removeItem(at: data.folder)
      var parent = data.folder.deletingLastPathComponent()
      for _ in 0..<2 {
        guard let items = try? fm.contentsOfDirectory(atPath: parent.path), items.filter({ $0 != ".DS_Store" }).isEmpty else { break }
        try? fm.removeItem(at: parent)
        parent.deleteLastPathComponent()
      }
    }
  }
}
