import Foundation
import GRDB

/// Where each browser keeps its data, and its profiles. `homeDirectory` is
/// injectable so tests run against fixture trees.
public struct BrowserImportLocator: Sendable {
  public let homeDirectory: URL

  public init(homeDirectory: URL? = nil) {
    self.homeDirectory = homeDirectory ?? Self.realHomeDirectory()
  }

  public func dataDirectory(for browser: ImportBrowser) -> URL {
    if browser == .sigmaOS, let data = sigmaOS.dataDirectoryToRead() { return data }
    return homeDirectory.appendingPathComponent(browser.dataDirectoryPath, isDirectory: true)
  }

  /// SigmaOS's containers under the same home.
  public var sigmaOS: SigmaOSStoreLocator { SigmaOSStoreLocator(homeDirectory: homeDirectory) }

  /// The browser has left data on this Mac (Safari always counts: its data may just be unreadable yet). Only looks at
  /// the folder itself, never inside it: that would bring up macOS 27's prompt for a protected browser.
  /// A data folder behind a folder macOS won't let Dew into (Arc's or Ardia's app folder) counts too: it's there, kept,
  /// not missing (`stat` says EACCES / EPERM, not ENOENT; nothing is listed).
  /// SigmaOS: its store is there (a container opened once with nothing saved has nothing to bring; whether a file is
  /// there is answered without listing the kept folder).
  public func hasData(for browser: ImportBrowser) -> Bool {
    guard browser != .safari else { return true }
    // Nothing of it is on this Mac.
    guard browser != .sigmaOSAccount else { return false }
    if browser == .sigmaOS { return sigmaOS.candidateStoreURLs().contains { FileManager.default.fileExists(atPath: $0.path) } }
    let path = dataDirectory(for: browser).path
    if FileManager.default.fileExists(atPath: path) { return true }
    var info = stat()
    return stat(path, &info) != 0 && (errno == EACCES || errno == EPERM)
  }

  // MARK: Profiles

  /// Chromium: the profiles in `Local State` and the `Default` / `Profile N` directories, the last used first (names
  /// from `Local State`, then `Preferences`), or the data directory itself for single-profile browsers (Opera).
  /// Firefox / Zen: `profiles.ini`, default first, only profiles with `places.sqlite`. Safari: its profiles in
  /// `SafariTabs.db` (Safari 17+), the default (`~/Library/Safari`) first, else that one alone. Orion:
  /// `Defaults`, then any other profile folder.
  ///
  /// Lists the browser's folder: for a browser macOS 27 protects (`ImportBrowser.dataFolderIsProtected`) that is what
  /// brings up its "access data from …" prompt, so call it off the main actor, once the user chose to import.
  public func profiles(for browser: ImportBrowser) -> [ImportProfile] {
    var profiles: [ImportProfile]
    switch browser.family {
    case .safari: profiles = safariProfiles()
    case .chromium:
      profiles = chromiumProfiles(root: dataDirectory(for: browser)).filter { browser != .atlas || !Self.isEmptyAtlasShell($0) }
      if browser == .ardia { profiles = ardiaNamed(profiles) }
    case .firefox: profiles = firefoxProfiles(root: dataDirectory(for: browser))
    case .orion: profiles = orionProfiles(root: dataDirectory(for: .orion))
    // One store, no profiles (`SigmaOSImportScanner`).
    case .sigmaOS: profiles = []
    }
    return Self.markingDefault(profiles, defaultID: Self.defaultProfileID(profiles, browser: browser, root: dataDirectory(for: browser)))
  }

  /// The profile that goes into Personal: the browser's own default, not the last used, so it's the same at every
  /// import. Chromium: the `Default` folder; without one,
  /// the first of `Local State`'s `profiles_order` (profiles are added to it as they're made; no browser keeps a
  /// creation time), then the lowest "Profile N". Firefox and Zen: the install's default (`firefoxProfiles` lists it
  /// first). Safari, Orion, Opera's single folder: the one there.
  static func defaultProfileID(_ profiles: [ImportProfile], browser: ImportBrowser, root: URL) -> String? {
    guard browser.family == .chromium, profiles.count > 1 else { return profiles.first?.id }
    let byFolder = Dictionary(profiles.map { ($0.directory.lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
    let order = (jsonObject(at: root.appendingPathComponent("Local State"))?["profile"] as? [String: Any])?["profiles_order"] as? [String] ?? []
    // ChatGPT Atlas: its signed-in account profile (`user-…`, one per ChatGPT account; the first of `profiles_order` when
    // there are several). Its `Default` is what it uses before sign-in.
    if browser == .atlas {
      let accounts = profiles.filter { $0.directory.lastPathComponent.hasPrefix("user-") }
      if let profile = order.lazy.compactMap({ byFolder[$0] }).first(where: { accounts.contains($0) }) ?? accounts.first { return profile.id }
    }
    if let profile = byFolder["Default"] { return profile.id }
    if let profile = order.lazy.compactMap({ byFolder[$0] }).first { return profile.id }
    let numbered = profiles.filter { $0.directory.lastPathComponent.hasPrefix("Profile ") }
      .min { $0.directory.lastPathComponent.localizedStandardCompare($1.directory.lastPathComponent) == .orderedAscending }
    return (numbered ?? profiles.first)?.id
  }

  /// Atlas's `Default` before sign-in: no history and no saved session, nothing to bring (left out, as Firefox's spare
  /// profiles without history are).
  static func isEmptyAtlasShell(_ profile: ImportProfile) -> Bool {
    let fm = FileManager.default
    guard profile.directory.lastPathComponent == "Default", !fm.fileExists(atPath: profile.directory.appendingPathComponent("History").path)
    else { return false }
    return ChromeSessionParser.latestSessionFile(profile: profile.directory) == nil
  }

  /// Ardia's own names for its profiles ("Personal"), from its session: Chromium's `Local State` only has "Your Ardia".
  private func ardiaNamed(_ profiles: [ImportProfile]) -> [ImportProfile] {
    guard let data = try? Data(contentsOf: ardiaSessionFile) else { return profiles }
    let names = ArdiaSessionParser.profileNames(from: data)
    return profiles.map { profile in
      var named = profile
      named.name = names[profile.directory.lastPathComponent] ?? profile.name
      return named
    }
  }

  /// The default flagged, and listed first (the rest keep their order).
  static func markingDefault(_ profiles: [ImportProfile], defaultID: String?) -> [ImportProfile] {
    guard let defaultID, let index = profiles.firstIndex(where: { $0.id == defaultID }) else { return profiles }
    var result = profiles
    var profile = result.remove(at: index)
    profile.isDefault = true
    return [profile] + result
  }

  /// Profiles that are a browser's own plumbing, not the user's (Dia signs in through a temporary one).
  static let internalChromiumProfileNames: Set<String> = ["Embedded_SSO_Temp"]
  static let internalChromiumProfileDirectories: Set<String> = ["System Profile", "Guest Profile"]

  func chromiumProfiles(root: URL) -> [ImportProfile] {
    let fm = FileManager.default
    guard let contents = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
    let localState = Self.jsonObject(at: root.appendingPathComponent("Local State"))?["profile"] as? [String: Any] ?? [:]
    let infoCache = localState["info_cache"] as? [String: Any] ?? [:]
    let markers = ["History", "Bookmarks", "Cookies", "Network/Cookies", "Login Data", "Preferences"]
    func hasData(_ directory: URL) -> Bool { markers.contains { fm.fileExists(atPath: directory.appendingPathComponent($0).path) } }
    // `Default` / `Profile N`, and any other profile `Local State` lists (ChatGPT Atlas: `user-<id>__<uuid>`).
    var names = Set(contents.map(\.lastPathComponent).filter { $0 == "Default" || $0.hasPrefix("Profile ") })
    names.formUnion(infoCache.keys)
    let directories = names
      .subtracting(Self.internalChromiumProfileDirectories)
      .map { root.appendingPathComponent($0, isDirectory: true) }
      .filter(hasData)
    if directories.isEmpty {
      // Opera keeps a single profile in the data directory itself.
      guard hasData(root) else { return [] }
      return [ImportProfile(name: "Default", directory: root)]
    }
    let lastUsed = localState["last_used"] as? String
    let order = localState["profiles_order"] as? [String] ?? []
    func rank(_ key: String) -> (Int, Int) {
      if key == lastUsed { return (0, 0) }
      if let index = order.firstIndex(of: key) { return (1, index) }
      return key == "Default" ? (2, 0) : (3, 0)
    }
    return directories
      .sorted { lhs, rhs in
        let l = rank(lhs.lastPathComponent), r = rank(rhs.lastPathComponent)
        if l != r { return l < r }
        return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
      }
      .compactMap { directory in
        let key = directory.lastPathComponent
        let name = ((infoCache[key] as? [String: Any])?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
          ?? Self.jsonObject(at: directory.appendingPathComponent("Preferences"))
            .flatMap { ($0["profile"] as? [String: Any])?["name"] as? String }.flatMap { $0.isEmpty ? nil : $0 }
          ?? key
        if Self.internalChromiumProfileNames.contains(name) { return nil }
        return ImportProfile(name: name, directory: directory)
      }
  }

  func orionProfiles(root: URL) -> [ImportProfile] {
    let fm = FileManager.default
    func hasData(_ directory: URL) -> Bool {
      // lint: spelling-ok Orion's own file name
      ["history", "favourites.plist", "browser_state.plist"].contains { fm.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }
    var result: [ImportProfile] = []
    let defaults = root.appendingPathComponent("Defaults", isDirectory: true)
    if hasData(defaults) { result.append(ImportProfile(name: "Default", directory: defaults)) }
    let others = (try? fm.contentsOfDirectory(at: root.appendingPathComponent("profiles", isDirectory: true), includingPropertiesForKeys: nil)) ?? []
    for directory in others.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where hasData(directory) {
      result.append(ImportProfile(name: directory.lastPathComponent, directory: directory))
    }
    return result
  }

  func firefoxProfiles(root: URL) -> [ImportProfile] {
    guard let ini = try? String(contentsOf: root.appendingPathComponent("profiles.ini"), encoding: .utf8) else { return [] }
    struct Entry { var name: String; var directory: URL; var isDefault: Bool }
    var entries: [Entry] = []
    var installDefaults: Set<String> = []
    var section: [String: String] = [:]
    var sectionName = ""
    func flush() {
      if sectionName.hasPrefix("Profile"), let path = section["Path"] {
        let isRelative = section["IsRelative"] != "0"
        let directory = isRelative ? root.appendingPathComponent(path, isDirectory: true) : URL(fileURLWithPath: path, isDirectory: true)
        entries.append(Entry(name: section["Name"] ?? directory.lastPathComponent, directory: directory, isDefault: section["Default"] == "1"))
      } else if sectionName.hasPrefix("Install"), let path = section["Default"] {
        installDefaults.insert(path)
      }
    }
    for rawLine in ini.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("["), line.hasSuffix("]") {
        flush()
        sectionName = String(line.dropFirst().dropLast())
        section = [:]
      } else if let separator = line.firstIndex(of: "=") {
        section[String(line[..<separator])] = String(line[line.index(after: separator)...])
      }
    }
    flush()
    let fm = FileManager.default
    func rank(_ entry: Entry) -> Int {
      let relative = entry.directory.path.replacingOccurrences(of: root.path + "/", with: "")
      if installDefaults.contains(relative) || installDefaults.contains(entry.directory.path) { return 0 }
      if entry.isDefault { return 1 }
      if entry.directory.lastPathComponent.contains("default") { return 2 }
      return 3
    }
    return entries
      .filter { fm.fileExists(atPath: $0.directory.appendingPathComponent("places.sqlite").path) }
      .sorted { (rank($0), $0.name) < (rank($1), $1.name) }
      .map { ImportProfile(name: $0.name, directory: $0.directory) }
  }

  /// Safari's profiles (Settings › Profiles): the default one is Safari's usual files (`~/Library/Safari`, its
  /// directory); another's directory is its folder in the container, `Safari/Profiles/<id>` (its `History.db`). The
  /// profile rows are in `SafariTabs.db`, in the container: while Dew can't read it, there's only the default.
  func safariProfiles() -> [ImportProfile] {
    let library = dataDirectory(for: .safari)
    let listed = (try? SafariImportReader.profiles(tabsDatabase: safariTabsDatabase)) ?? []
    let others = listed.filter { !$0.isDefault }
    guard !others.isEmpty else { return [ImportProfile(name: "Safari", directory: library)] }
    let defaultName = listed.first(where: \.isDefault)?.name ?? "Personal"
    return [ImportProfile(name: defaultName, directory: library)]
      + others.map { ImportProfile(name: $0.name, directory: safariProfilesDirectory.appendingPathComponent($0.id, isDirectory: true)) }
  }

  /// Where Safari keeps each profile other than the default (its `History.db`, named by the profile's id).
  public var safariProfilesDirectory: URL {
    homeDirectory.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Safari/Profiles", isDirectory: true)
  }

  /// The Safari profile `profile` is (nil: the default, Safari's usual files).
  public func safariProfileID(_ profile: ImportProfile?) -> String? {
    guard let profile, profile.directory.deletingLastPathComponent().standardizedFileURL == safariProfilesDirectory.standardizedFileURL
    else { return nil }
    return profile.directory.lastPathComponent
  }

  /// The cookie files of a Safari profile: the default's (`safariCookieFiles`), another's in its website data store
  /// (`WebKit/WebsiteDataStore/<id, lowercased>/Cookies`).
  public func safariCookieFiles(profileID: String?) -> [URL] {
    guard let profileID else { return safariCookieFiles }
    let store = homeDirectory.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/WebKit/WebsiteDataStore")
    return [profileID.lowercased(), profileID].map { store.appendingPathComponent("\($0)/Cookies/Cookies.binarycookies") }
  }

  // MARK: Browser-specific files

  public var safariCookieFiles: [URL] {
    [homeDirectory.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"),
     homeDirectory.appendingPathComponent("Library/Cookies/Cookies.binarycookies")]
  }

  /// Safari 15+ open tabs.
  public var safariTabsDatabase: URL {
    homeDirectory.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Safari/SafariTabs.db")
  }

  public var arcSidebarFile: URL {
    homeDirectory.appendingPathComponent("Library/Application Support/Arc/StorableSidebar.json")
  }

  /// Ardia's own session (its tabs, sidebar and profiles), in the app's folder beside its engine's `Chromium`.
  public var ardiaSessionFile: URL {
    dataDirectory(for: .ardia).deletingLastPathComponent().appendingPathComponent("session.json")
  }

  /// The folders a non-Safari import reads, outermost first: the data folder, and for Arc and Ardia the app's folder
  /// above it too (`arcSidebarFile`, `ardiaSessionFile` sit there). macOS keeps a folder by its exact path and a grant
  /// on one covers what's below it, not a folder above (11-27 SIP-on 27.2 probe), so each is checked on its own.
  public func accessFolders(for browser: ImportBrowser) -> [URL] {
    switch browser {
    case .arc: return [arcSidebarFile.deletingLastPathComponent(), dataDirectory(for: .arc)]
    case .ardia: return [ardiaSessionFile.deletingLastPathComponent(), dataDirectory(for: .ardia)]
    default: return [dataDirectory(for: browser)]
    }
  }

  /// The outermost of `accessFolders` macOS won't let Dew list (`ImportFileAccess.listingRefused`), nil when it lets Dew
  /// list them all. It's the one the Authorize panel opens on: refused itself, not a parent picked to cover more. One
  /// refused under a folder Dew may list (only `Arc/User Data`) is that one; a refused outer folder makes its inner
  /// ones refused too, and after its Authorize the next call names an inner one only if a rule of its own keeps it.
  public func refusedFolder(for browser: ImportBrowser) -> URL? {
    guard browser.family != .safari else { return nil }
    return accessFolders(for: browser).first(where: ImportFileAccess.listingRefused)
  }

  /// A file the import was turned down on while every one of `accessFolders` lists fine (kept on its own): the folder
  /// holding it, the one its Authorize panel opens on. Only one of `accessFolders` or a folder inside one: a grant on a
  /// folder above the kept one opens nothing below it (11-27 probe), so a file outside them gets no panel (nil).
  public func folderToAuthorize(forRefusedFile path: String, browser: ImportBrowser) -> URL? {
    guard browser.family != .safari else { return nil }
    let folder = URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL
    let inside = accessFolders(for: browser).contains { root in
      let top = root.standardizedFileURL.path
      return folder.path == top || folder.path.hasPrefix(top + "/")
    }
    return inside ? folder : nil
  }

  /// Safari's sandbox container (cookies and open tabs live under `Data/Library`).
  public var safariContainer: URL { homeDirectory.appendingPathComponent("Library/Containers/com.apple.Safari") }

  /// The folder macOS keeps private that holds Safari's `type`: `~/Library/Safari` (history, bookmarks), the container
  /// (open tabs, cookies), or `~/Library/Cookies` for cookies only there (a Safari before its container; that folder
  /// is kept private too).
  public func safariFolder(for type: ImportDataType) -> URL? {
    switch type {
    case .history, .bookmarks: return dataDirectory(for: .safari)
    case .session: return safariContainer
    case .cookies:
      let legacyOnly = FileManager.default.fileExists(atPath: safariCookieFiles[1].path)
        && !FileManager.default.fileExists(atPath: safariCookieFiles[0].path)
      return legacyOnly ? safariCookieFiles[1].deletingLastPathComponent() : safariContainer
    default: return nil
    }
  }

  /// The folders macOS keeps private that a Safari import of `types` reads, in the order the user is asked for them:
  /// `~/Library/Safari`, then the container (or `~/Library/Cookies`). Picking one of them in an open panel lets Dew
  /// read it from then on (macOS 26: picking a parent such as `~/Library` opens none), so these are exactly the folders
  /// to ask for. Folders that aren't there are left out (nothing to read).
  public func safariFolders(for types: Set<ImportDataType>) -> [URL] {
    var folders: [URL] = []
    for type in [ImportDataType.history, .bookmarks, .session, .cookies] where types.contains(type) {
      if let folder = safariFolder(for: type), !folders.contains(folder) { folders.append(folder) }
    }
    return folders.filter { FileManager.default.fileExists(atPath: $0.path) }
  }

  /// Chromium moved the cookie store to `Network/Cookies` (Chrome 96); older profiles still have `Cookies`.
  public static func chromiumCookieDatabase(in profile: URL) -> URL {
    let network = profile.appendingPathComponent("Network/Cookies")
    return FileManager.default.fileExists(atPath: network.path) ? network : profile.appendingPathComponent("Cookies")
  }

  // MARK: Helpers

  static func jsonObject(at url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  static func realHomeDirectory() -> URL {
    if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
      return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
  }
}

/// Reads a browser's files without touching the originals: SQLite databases are copied with their `-wal` / `-journal`
/// sidecars into a private temporary directory first (the browser may be running and holding locks), then opened with
/// GRDB — no `sqlite3` shell scripts.
public enum ImportFileAccess {
  /// Maps file-system errors: macOS privacy protection surfaces as EPERM / "Operation not permitted".
  static func classify(_ error: Error, url: URL) -> BrowserImportError {
    let ns = error as NSError
    let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0.code : nil }
      ?? (ns.domain == NSPOSIXErrorDomain ? ns.code : nil)
    if posix == Int(EPERM) || posix == Int(EACCES) || ns.code == NSFileReadNoPermissionError {
      return .permissionDenied(url.path)
    }
    if posix == Int(ENOENT) || ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError {
      return .notFound(url.path)
    }
    return .unreadable(ns.localizedDescription)
  }

  /// Whether macOS lets Dew list the folder now. For a folder macOS 27 protects this is what asks the user (and
  /// blocks until they answer): call it off the main actor.
  public static func canList(_ folder: URL) -> Bool {
    (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) != nil
  }

  /// Whether macOS turns down listing the folder (EPERM / EACCES): it's there and kept from Dew. A missing folder, or
  /// one Dew may list, isn't. Call it off the main actor, as `canList`.
  public static func listingRefused(_ folder: URL) -> Bool {
    do {
      _ = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      return false
    } catch {
      if case .permissionDenied = classify(error, url: folder) { return true }
      return false
    }
  }

  /// A file that looks missing may sit in a folder macOS won't let us list (privacy protection): report that as
  /// `permissionDenied` so the app asks for access instead of saying "not found".
  public static func missingFileError(_ url: URL) -> BrowserImportError {
    let folder = url.deletingLastPathComponent()
    do {
      _ = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      return .notFound(url.path)
    } catch {
      if case .permissionDenied = classify(error, url: folder) { return .permissionDenied(url.path) }
      return .notFound(url.path)
    }
  }

  public static func readData(_ url: URL) throws(BrowserImportError) -> Data {
    guard FileManager.default.fileExists(atPath: url.path) else { throw missingFileError(url) }
    do {
      return try Data(contentsOf: url)
    } catch {
      throw classify(error, url: url)
    }
  }

  /// Copies `url` (+ sidecars) to a temporary directory, opens the copy and runs `body` on it. `prepare` runs first on
  /// the connection (an encrypted database's `PRAGMA key`).
  public static func withDatabaseCopy<T>(of url: URL, prepare: (@Sendable (Database) throws -> Void)? = nil,
                                         _ body: (Database) throws -> T) throws -> T {
    let fm = FileManager.default
    guard fm.fileExists(atPath: url.path) else { throw missingFileError(url) }
    let directory = fm.temporaryDirectory.appendingPathComponent("DewBrowserImport-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: directory) }
    let copy = directory.appendingPathComponent("db.sqlite")
    do {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true)
      try fm.copyItem(at: url, to: copy)
      // Not `-shm`: a live browser's shared-memory index may be mid-update; SQLite rebuilds it from the WAL.
      for suffix in ["-wal", "-journal"] {
        let source = URL(fileURLWithPath: url.path + suffix)
        if fm.fileExists(atPath: source.path) {
          try? fm.copyItem(at: source, to: URL(fileURLWithPath: copy.path + suffix))
        }
      }
    } catch {
      throw classify(error, url: url)
    }
    let queue: DatabaseQueue
    do {
      var configuration = Configuration()
      configuration.label = "DewBrowserImport"
      if let prepare { configuration.prepareDatabase(prepare) }
      queue = try DatabaseQueue(path: copy.path, configuration: configuration)
    } catch {
      throw BrowserImportError.unreadable("Couldn't open \(url.lastPathComponent): \(error)")
    }
    defer { try? queue.close() }
    return try queue.read(body)
  }
}
