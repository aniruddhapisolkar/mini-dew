import Foundation
import GRDB

/// Reads everything selected from one browser profile into a `BrowserImportPayload` (the "export" half of the old
/// migrators). Nonisolated and synchronous: call `read` / `scan` from a background task. Each type succeeds or fails on
/// its own; nothing is written here (see `BrowserImportApplier`).
public struct BrowserImporter: Sendable {
  /// Most recent visits imported (Chrome keeps ~90 days, Safari a year).
  public static let historyVisitLimit = 100_000

  public let locator: BrowserImportLocator
  public let keyProvider: any SafeStorageKeyProvider
  /// Where the extensions' own data is staged (`ImportExtensionDataSnapshot`); nil: extensions come without it.
  public var extensionData: ExtensionDataStaging?

  /// The extensions' own data, copied at import for the ones being installed.
  public struct ExtensionDataStaging: Sendable {
    /// This import's staging folder: each profile's in a folder of its own inside.
    public var folder: URL
    /// Already in Dew: not installed from the import, so nothing of theirs is copied.
    public var skip: Set<String>
    /// Dew's engine's Chromium major version (IndexedDB from a newer one isn't copied).
    public var engineMajor: Int?
    /// The log's line for each profile's copy (counts and sizes).
    public var report: @Sendable (ImportExtensionDataSnapshot.Report) -> Void
    /// An import copies the extensions' data when it reads Extensions from a Chromium browser with Passwords and logins
    /// ticked too (their sign-ins go with the sites'); otherwise they install from the store as new. `reading`: the kinds
    /// read; `ticked`: the kinds ticked (one ticked with nothing counted isn't read).
    public static func wanted(reading: Set<ImportDataType>, ticked: Set<ImportDataType>, browser: ImportBrowser) -> Bool {
      let logins = Set(browser.supportedTypes).intersection([.passwords, .cookies])
      return browser.family == .chromium && reading.contains(.extensions) && !logins.isEmpty && logins.isSubset(of: ticked)
    }

    public init(folder: URL, skip: Set<String>, engineMajor: Int?, report: @escaping @Sendable (ImportExtensionDataSnapshot.Report) -> Void = { _ in }) {
      self.folder = folder
      self.skip = skip
      self.engineMajor = engineMajor
      self.report = report
    }
  }

  public init(locator: BrowserImportLocator = BrowserImportLocator(), keyProvider: any SafeStorageKeyProvider) {
    self.locator = locator
    self.keyProvider = keyProvider
  }

  /// Pages Dew can open: http, https and file (`chrome://`, `chrome-extension://`, `about:`, `favorites://` stay
  /// behind).
  public static func isImportableURL(_ string: String) -> Bool {
    let lower = string.prefix(8).lowercased()
    return lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("file://")
  }

  /// The order kinds are read in: the ones that never prompt first, so the Keychain prompt (cookies, passwords) comes
  /// last, once, while the rest is already in.
  public static let readOrder: [ImportDataType] = [.session, .bookmarks, .history, .extensions, .cookies, .passwords]

  /// `readOrder` for `browser`: a kind that asks the Keychain goes with cookies and passwords (Dia's tabs).
  public static func readOrder(for browser: ImportBrowser) -> [ImportDataType] {
    let asks = readOrder.filter { browser.permissions(for: $0).contains(.keychain) }
    return readOrder.filter { !asks.contains($0) } + asks
  }

  // MARK: Read

  /// Reads `types` from `profile` (the browser's first profile when nil). The Keychain is asked at most once, at the
  /// first encrypted cookie or password (or Dia's tabs), after the kinds that never ask; a "no" fails each kind that
  /// needs it without asking again. `isCancelled` is checked
  /// between kinds; `onEvent` reports progress (on this thread).
  public func read(browser: ImportBrowser, profile: ImportProfile?, types: Set<ImportDataType>, now: Date = Date(),
                   isCancelled: @Sendable () -> Bool = { false },
                   onEvent: @Sendable (BrowserImportEvent) -> Void = { _ in }) -> BrowserImportPayload {
    read(browser: browser, profiles: [profile], types: types, now: now, isCancelled: isCancelled, onEvent: onEvent).first
      ?? BrowserImportPayload(browser: browser)
  }

  /// Reads `types` from each of `profiles` in order, sharing one Keychain lookup across the run: a "no" on an earlier
  /// profile isn't asked again on later ones, yet every later profile whose encrypted files exist still records the
  /// failure so Try again recovers all of them.
  public func read(browser: ImportBrowser, profiles: [ImportProfile?], types: Set<ImportDataType>, now: Date = Date(),
                   isCancelled: @Sendable () -> Bool = { false },
                   onEvent: @Sendable (BrowserImportEvent) -> Void = { _ in }) -> [BrowserImportPayload] {
    let keys = KeyCache(browser: browser, provider: keyProvider)
    let orderedTypes = Self.readOrder(for: browser).filter(types.contains)
    let defaultProfile = profiles.contains(where: { $0 == nil }) ? locator.profiles(for: browser).first : nil
    return profiles.map { requested in
      var payload = BrowserImportPayload(browser: browser)
      let profile = requested ?? defaultProfile
      for type in orderedTypes {
        guard browser.supportedTypes.contains(type) else {
          payload.failures[type] = .unsupported
          continue
        }
        if isCancelled() {
          payload.failures[type] = .cancelled
          continue
        }
        onEvent(.reading(type))
        do {
          try read(type, browser: browser, profile: profile, into: &payload, keys: { try keys.decryptor(onEvent: onEvent) }, now: now)
          payload.succeeded.insert(type)
          onEvent(.read(type, count: payload.count(of: type)))
        } catch let error as BrowserImportError {
          payload.failures[type] = error
        } catch {
          payload.failures[type] = .unreadable(String(describing: error))
        }
      }
      // The pages' site icons, so they show before each page is visited: best effort, capped in time and size
      // (`PageIconReader`); nothing found leaves the import as it is.
      if !isCancelled(), let profile, let source = PageIconReader.source(for: browser) {
        payload.pageIcons = PageIconReader.read(source, profile: profile.directory, pages: PageIconReader.pages(of: payload))
      }
      return payload
    }
  }

  /// Copies the own data of the Web Store extensions about to be installed (not ones from folders, not ones already in
  /// Dew) into the import's staging folder, one folder per source profile.
  func stageExtensionData(_ extensions: inout [ImportedExtension], profile: URL, staging: ExtensionDataStaging) {
    let ids = extensions.filter { !$0.isFromFolder && !staging.skip.contains($0.id) }.map(\.id)
    guard !ids.isEmpty else { return }
    let folder = staging.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let (data, report) = ImportExtensionDataSnapshot.stage(ids: ids, profile: profile, into: folder, engineMajor: staging.engineMajor)
    staging.report(report)
    for i in extensions.indices { if let one = data[extensions[i].id] { extensions[i].data = [one] } }
  }

  // MARK: Safari profiles

  /// The Safari profile whose windows to read (`profileID` nil: the default). Nil when Safari has no other profile:
  /// every window, as before profiles. Throws when `profileID` isn't in `SafariTabs.db`.
  func safariSessionProfile(profileID: String?) throws -> SafariImportReader.SafariProfile? {
    let profiles = try SafariImportReader.profiles(tabsDatabase: locator.safariTabsDatabase)
    guard profileID != nil || profiles.count > 1 else { return nil }
    guard let profile = profiles.first(where: { profileID == nil ? $0.isDefault : $0.id == profileID }) else {
      throw BrowserImportError.notFound("Safari profile \(profileID ?? SafariImportReader.SafariProfile.defaultID)")
    }
    return profile
  }

  /// A Safari profile's bookmarks. Safari's profiles share one `Bookmarks.plist`: another profile brings its own
  /// Favorites folder (as its bar), the default everything but the other profiles' Favorites folders.
  func safariBookmarks(profileID: String?) throws -> ImportedBookmarks {
    let library = locator.dataDirectory(for: .safari)
    let profiles = (try? SafariImportReader.profiles(tabsDatabase: locator.safariTabsDatabase)) ?? []
    guard let profileID else {
      let others = Set(profiles.filter { !$0.isDefault }.compactMap(\.favoritesFolderID))
      return try SafariImportReader.bookmarks(libraryDirectory: library, excludingFolders: others)
    }
    guard let folder = profiles.first(where: { $0.id == profileID })?.favoritesFolderID else { return ImportedBookmarks(bar: [], other: []) }
    return try SafariImportReader.bookmarks(libraryDirectory: library, favoritesFolder: folder)
  }

  /// The "Safe Storage" key, fetched once per read.
  final class KeyCache {
    let browser: ImportBrowser
    let provider: any SafeStorageKeyProvider
    private var result: Result<ChromiumCookieDecryptor, BrowserImportError>?

    init(browser: ImportBrowser, provider: any SafeStorageKeyProvider) {
      self.browser = browser
      self.provider = provider
    }

    func decryptor(onEvent: (BrowserImportEvent) -> Void) throws(BrowserImportError) -> ChromiumCookieDecryptor {
      if let result { return try result.get() }
      onEvent(.askingKeychain)
      do {
        let decryptor = ChromiumCookieDecryptor(password: try provider.safeStoragePassword(for: browser))
        result = .success(decryptor)
        onEvent(.keychainAnswered(granted: true))
        return decryptor
      } catch {
        // A missing Safe Storage key when encrypted data exists on disk means it can't be read, not that no data exists.
        let failure: BrowserImportError = if case .notFound(let detail) = error { .unreadable(detail) } else { error }
        result = .failure(failure)
        onEvent(.keychainAnswered(granted: false))
        throw failure
      }
    }
  }

  private func read(_ type: ImportDataType, browser: ImportBrowser, profile: ImportProfile?, into payload: inout BrowserImportPayload,
                    keys: () throws -> ChromiumCookieDecryptor, now: Date) throws {
    switch browser.family {
    case .safari:
      let profileID = locator.safariProfileID(profile)
      switch type {
      case .history: payload.history = try SafariImportReader.history(libraryDirectory: profile?.directory ?? locator.dataDirectory(for: .safari))
      case .bookmarks: payload.bookmarks = try safariBookmarks(profileID: profileID)
      case .cookies: payload.cookies = try SafariImportReader.cookies(files: locator.safariCookieFiles(profileID: profileID), now: now)
      case .session:
        let windows = try SafariImportReader.session(tabsDatabase: locator.safariTabsDatabase, profile: try safariSessionProfile(profileID: profileID))
        payload.session = Self.windowWorkspaces(browser: browser, chromeWindows: windows.map(\.tabs), titles: windows.map(\.title))
      case .passwords, .extensions: throw BrowserImportError.unsupported
      }

    case .chromium:
      guard let profile else { throw ImportFileAccess.missingFileError(locator.dataDirectory(for: browser).appendingPathComponent("Default")) }
      switch type {
      case .history: payload.history = try ChromiumImportReader.history(profile: profile.directory)
      case .bookmarks: payload.bookmarks = try ChromiumImportReader.bookmarks(profile: profile.directory)
      case .extensions:
        payload.extensions = try ChromiumImportReader.extensions(profile: profile.directory)
        if let staging = extensionData { stageExtensionData(&payload.extensions, profile: profile.directory, staging: staging) }
      case .cookies:
        let cookieDatabase = BrowserImportLocator.chromiumCookieDatabase(in: profile.directory)
        guard FileManager.default.fileExists(atPath: cookieDatabase.path) else { throw ImportFileAccess.missingFileError(cookieDatabase) }
        let result = try ChromiumImportReader.cookies(profile: profile.directory, makeDecryptor: keys, now: now)
        if result.cookies.isEmpty, result.undecryptable > 0 {
          throw BrowserImportError.unreadable("None of the \(result.undecryptable) cookies could be decrypted")
        }
        payload.cookies = result.cookies
        payload.undecryptableCookies = result.undecryptable
      case .passwords:
        let result = try ChromiumImportReader.passwords(profile: profile.directory, makeDecryptor: keys)
        if result.passwords.isEmpty, result.undecryptable > 0 {
          throw BrowserImportError.unreadable("None of the \(result.undecryptable) passwords could be decrypted")
        }
        payload.passwords = result.passwords
        payload.undecryptablePasswords = result.undecryptable
      case .session:
        if browser == .arc {
          let data = try ImportFileAccess.readData(locator.arcSidebarFile)
          guard let sidebar = ArcSidebarParser.sidebar(from: data, profileDirectoryName: profile.directory.lastPathComponent) else {
            throw BrowserImportError.unreadable("Unrecognized Arc sidebar file")
          }
          payload.session = sidebar.workspaces
          payload.favorites = sidebar.favorites
        } else if browser == .ardia {
          let data = try ImportFileAccess.readData(locator.ardiaSessionFile)
          guard let sidebar = ArdiaSessionParser.sidebar(from: data, profileDirectoryName: profile.directory.lastPathComponent) else {
            throw BrowserImportError.unreadable("Unrecognized Ardia session file")
          }
          payload.session = sidebar.workspaces
          payload.favorites = sidebar.favorites
        } else if browser == .dia {
          // Dia's tabs.db is encrypted with a key from its "Safe Storage" item: the Keychain is asked only once it's there.
          let database = DiaTabsReader.tabsDatabase(profile: profile.directory)
          guard FileManager.default.fileExists(atPath: database.path) else { throw ImportFileAccess.missingFileError(database) }
          let sidebar = try DiaTabsReader.sidebar(profile: profile.directory, safeStorageKey: try keys().key)
          payload.session = sidebar.workspaces
          payload.favorites = sidebar.favorites
        } else {
          guard let file = ChromeSessionParser.latestSessionFile(profile: profile.directory) else {
            throw BrowserImportError.notFound(profile.directory.appendingPathComponent("Sessions").path)
          }
          guard let windows = ChromeSessionParser.parse(try ImportFileAccess.readData(file)) else {
            throw BrowserImportError.unreadable("Unrecognized session file")
          }
          payload.session = Self.windowWorkspaces(browser: browser, chromeWindows: windows)
        }
      }

    case .firefox:
      guard let profile else { throw ImportFileAccess.missingFileError(locator.dataDirectory(for: browser).appendingPathComponent("profiles.ini")) }
      switch type {
      case .history: payload.history = try FirefoxImportReader.history(profile: profile.directory)
      case .bookmarks: payload.bookmarks = try FirefoxImportReader.bookmarks(profile: profile.directory)
      case .cookies: payload.cookies = try FirefoxImportReader.cookies(profile: profile.directory, now: now)
      case .session:
        if browser == .zen, let sidebar = try ZenSessionParser.sidebar(profile: profile.directory) {
          payload.session = sidebar.workspaces
          payload.favorites = sidebar.favorites
          return
        }
        guard let file = FirefoxImportReader.sessionFile(profile: profile.directory) else {
          throw BrowserImportError.notFound(profile.directory.appendingPathComponent("sessionstore.jsonlz4").path)
        }
        let windows = try FirefoxImportReader.session(data: try ImportFileAccess.readData(file))
        payload.session = Self.windowWorkspaces(browser: browser, chromeWindows: windows)
      case .passwords, .extensions: throw BrowserImportError.unsupported
      }

    case .orion:
      guard let profile else { throw BrowserImportError.notFound(locator.dataDirectory(for: browser).path) }
      switch type {
      case .history: payload.history = try OrionImportReader.history(profile: profile.directory)
      case .bookmarks: payload.bookmarks = try OrionImportReader.bookmarks(profile: profile.directory)
      case .session:
        payload.session = Self.windowWorkspaces(browser: browser, windows: try OrionImportReader.session(profile: profile.directory))
      case .cookies, .passwords, .extensions: throw BrowserImportError.unsupported
      }

    // Read and merged on its own (`SigmaOSImportScanner`, `SigmaOSImportService`), never through here.
    case .sigmaOS:
      throw BrowserImportError.unsupported
    }
  }

  /// One workspace per window with openable tabs: "<Browser> window N", icon "N.circle.fill";
  /// pinned tabs become pinned pages.
  static func windowWorkspaces(browser: ImportBrowser, windows: [[(url: String, title: String, pinned: Bool)]]) -> [ImportedSessionWorkspace] {
    windowWorkspaces(browser: browser, chromeWindows: windows.map { $0.map { ChromeSessionParser.Tab(url: $0.url, title: $0.title, pinned: $0.pinned) } })
  }

  /// Chromium windows: as above, and a tab group becomes a folder of its name, the second page of a split view the
  /// side page beside the first. A window with a title (`titles`, Safari's named Tab Groups) keeps it. Opera (GX too) makes
  /// unnamed groups by itself (Tab Islands, for pages opened from one another): those leave their pages loose.
  static func windowWorkspaces(browser: ImportBrowser, chromeWindows windows: [[ChromeSessionParser.Tab]],
                               titles: [String?] = []) -> [ImportedSessionWorkspace] {
    var result: [ImportedSessionWorkspace] = []
    var untitled = 0
    for (index, window) in windows.enumerated() {
      var splitsSeen = Set<String>()
      let tabs = window.compactMap { tab -> ImportedSessionTab? in
        guard isImportableURL(tab.url), let url = URL(string: tab.url) else { return nil }
        let side = tab.split.map { !splitsSeen.insert($0).inserted } ?? false
        let folder = browser.base == .opera && !tab.groupIsNamed ? nil : tab.group
        return ImportedSessionTab(url: url, title: tab.title.isEmpty ? nil : tab.title, pinned: tab.pinned,
                                  folders: folder.map { [$0] } ?? [], displayInSideView: side,
                                  folderIsUnnamed: folder != nil && !tab.groupIsNamed)
      }
      guard !tabs.isEmpty else { continue }
      let number = result.count + 1
      let title = index < titles.count ? titles[index].flatMap { $0.isEmpty ? nil : $0 } : nil
      if title == nil { untitled += 1 }
      result.append(ImportedSessionWorkspace(title: title ?? "\(browser.displayName) window \(untitled)", icon: "\(min(number, 50)).circle.fill", tabs: tabs))
    }
    return result
  }

  // MARK: Scan

  /// What a profile holds, counted without decrypting anything (no Keychain prompt) and without changing anything. For
  /// a browser macOS 27 protects, this (like `read`) is what brings up the "access data from …" prompt.
  /// `counting: false` only checks which kinds have data (count 1 each; Arc / Zen sidebars are still read): cheap enough
  /// for every browser of the grid.
  public func scan(browser: ImportBrowser, profile: ImportProfile? = nil, counting: Bool = true) -> BrowserImportScan {
    let profiles = locator.profiles(for: browser)
    var scan = BrowserImportScan(browser: browser, profiles: profiles)
    guard let profile = profile ?? profiles.first else {
      // Kept from Dew, not missing: a browser with no data folder (installed, never opened) has nothing macOS keeps.
      // Any browser, not only the ones macOS is known to keep (`dataFolderIsProtected`): a refused listing says so.
      if browser.family == .safari {
        if !ImportFileAccess.canList(locator.dataDirectory(for: browser)) { scan.blocked = true }
      } else if locator.hasData(for: browser), locator.refusedFolder(for: browser) != nil {
        scan.blocked = true
      }
      return scan
    }
    scan.profile = profile
    for type in browser.supportedTypes {
      do {
        if !counting, type != .session || !browser.importsSpaces {
          if hasFile(type, browser: browser, profile: profile) { scan.counts[type] = 1 }
          continue
        }
        if let count = try count(type, browser: browser, profile: profile, scan: &scan) { scan.counts[type] = count }
      } catch let error as BrowserImportError {
        if case .permissionDenied(let path) = error {
          scan.blocked = true
          scan.refusedFiles[type] = path
        }
      } catch {}
    }
    return scan
  }

  /// Whether the file `type` comes from is there (no reading).
  private func hasFile(_ type: ImportDataType, browser: ImportBrowser, profile: ImportProfile) -> Bool {
    let fm = FileManager.default
    func exists(_ path: String) -> Bool { fm.fileExists(atPath: profile.directory.appendingPathComponent(path).path) }
    switch (browser.family, type) {
    case (.chromium, .history): return exists("History")
    case (.chromium, .bookmarks): return exists("Bookmarks")
    case (.chromium, .cookies): return exists("Cookies") || exists("Network/Cookies")
    // Every profile has a `Login Data` and an `Extensions` folder (the browser's own extensions): count what's in them,
    // which reads no secret, so the list doesn't say "passwords" or "extensions" for a profile without any.
    case (.chromium, .passwords): return ((try? ChromiumImportReader.passwordCount(profile: profile.directory)) ?? 0) > 0
    // Extensions from folders by their settings entries only: their folders are opened by the import, not the list.
    case (.chromium, .extensions): return ((try? ChromiumImportReader.extensionCount(profile: profile.directory)) ?? 0) > 0
    case (.chromium, .session) where browser == .ardia: return fm.fileExists(atPath: locator.ardiaSessionFile.path)
    case (.chromium, .session) where browser == .dia: return fm.fileExists(atPath: DiaTabsReader.tabsDatabase(profile: profile.directory).path)
    case (.chromium, .session): return ChromeSessionParser.latestSessionFile(profile: profile.directory) != nil
    case (.firefox, .history), (.firefox, .bookmarks): return exists("places.sqlite")
    case (.firefox, .cookies): return exists("cookies.sqlite")
    case (.firefox, .session): return FirefoxImportReader.sessionFile(profile: profile.directory) != nil
    case (.orion, .history): return exists("history")
    // lint: spelling-ok Orion's own file name
    case (.orion, .bookmarks): return exists("favourites.plist")
    case (.orion, .session): return exists("browser_state.plist")
    case (.safari, .history): return exists("History.db")
    case (.safari, .bookmarks):
      // Another profile's bookmarks are its Favorites folder in the default's file.
      guard locator.safariProfileID(profile) != nil else { return exists("Bookmarks.plist") }
      return ((try? safariBookmarks(profileID: locator.safariProfileID(profile)))?.importableCount ?? 0) > 0
    case (.safari, .cookies): return locator.safariCookieFiles(profileID: locator.safariProfileID(profile)).contains { fm.fileExists(atPath: $0.path) }
    case (.safari, .session): return fm.fileExists(atPath: locator.safariTabsDatabase.path)
    default: return false
    }
  }

  private func count(_ type: ImportDataType, browser: ImportBrowser, profile: ImportProfile, scan: inout BrowserImportScan) throws -> Int? {
    let directory = profile.directory
    switch (browser.family, type) {
    case (.chromium, .history): return try ChromiumImportReader.historyCount(profile: directory)
    case (.chromium, .bookmarks): return try ChromiumImportReader.bookmarks(profile: directory).importableCount
    case (.chromium, .cookies): return try ChromiumImportReader.cookieSiteCount(profile: directory)
    case (.chromium, .passwords): return try ChromiumImportReader.passwordCount(profile: directory)
    case (.chromium, .extensions): return try ChromiumImportReader.extensionCount(profile: directory)
    case (.chromium, .session) where browser == .arc:
      guard let sidebar = ArcSidebarParser.sidebar(from: try ImportFileAccess.readData(locator.arcSidebarFile),
                                                  profileDirectoryName: directory.lastPathComponent) else { return nil }
      scan.spaces = sidebar
      return sidebar.workspaces.reduce(sidebar.favorites.count) { $0 + $1.tabs.count }
    case (.chromium, .session) where browser == .ardia:
      guard let sidebar = ArdiaSessionParser.sidebar(from: try ImportFileAccess.readData(locator.ardiaSessionFile),
                                                     profileDirectoryName: directory.lastPathComponent) else { return nil }
      scan.spaces = sidebar
      return sidebar.workspaces.reduce(sidebar.favorites.count) { $0 + $1.tabs.count }
    // Dia's tabs.db needs the Keychain, which a count never asks: its Chromium session file (written unencrypted as well)
    // counts the open tabs, its pins included; the import reads tabs.db. A profile with tabs.db and no readable session
    // file counts 1 (only permissionDenied bubbles out, so a mid-scan rotation never drops `.session` to 0).
    case (.chromium, .session) where browser == .dia:
      guard FileManager.default.fileExists(atPath: DiaTabsReader.tabsDatabase(profile: directory).path) else { return nil }
      guard let file = ChromeSessionParser.latestSessionFile(profile: directory) else { return 1 }
      let data: Data
      do {
        data = try ImportFileAccess.readData(file)
      } catch BrowserImportError.permissionDenied(let path) {
        throw BrowserImportError.permissionDenied(path)
      } catch {
        return 1
      }
      guard let windows = ChromeSessionParser.parse(data) else { return 1 }
      return max(1, windows.reduce(0) { $0 + $1.filter { Self.isImportableURL($0.url) }.count })
    case (.chromium, .session):
      guard let file = ChromeSessionParser.latestSessionFile(profile: directory),
            let windows = ChromeSessionParser.parse(try ImportFileAccess.readData(file)) else { return nil }
      scan.windows = Self.windowWorkspaces(browser: browser, chromeWindows: windows)
      return windows.reduce(0) { $0 + $1.filter { Self.isImportableURL($0.url) }.count }
    case (.firefox, .session) where browser == .zen:
      if let sidebar = try ZenSessionParser.sidebar(profile: directory) {
        scan.spaces = sidebar
        return sidebar.workspaces.reduce(sidebar.favorites.count) { $0 + $1.tabs.count }
      }
      fallthrough
    case (.firefox, .session):
      guard let file = FirefoxImportReader.sessionFile(profile: directory) else { return nil }
      let windows = try FirefoxImportReader.session(data: try ImportFileAccess.readData(file))
      scan.windows = Self.windowWorkspaces(browser: browser, chromeWindows: windows)
      return windows.reduce(0) { $0 + $1.filter { Self.isImportableURL($0.url) }.count }
    case (.firefox, .history):
      return try ImportFileAccess.withDatabaseCopy(of: directory.appendingPathComponent("places.sqlite")) { db in
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM moz_places WHERE url LIKE 'http%' AND last_visit_date IS NOT NULL") ?? 0
      }
    case (.firefox, .bookmarks): return try FirefoxImportReader.bookmarks(profile: directory).importableCount
    case (.firefox, .cookies): return Set(try FirefoxImportReader.cookies(profile: directory).map(\.domain)).count
    case (.safari, .history):
      return try ImportFileAccess.withDatabaseCopy(of: directory.appendingPathComponent("History.db")) { db in
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM history_items") ?? 0
      }
    case (.safari, .bookmarks): return try safariBookmarks(profileID: locator.safariProfileID(profile)).importableCount
    case (.safari, .cookies): return Set(try SafariImportReader.cookies(files: locator.safariCookieFiles(profileID: locator.safariProfileID(profile))).map(\.domain)).count
    case (.safari, .session):
      let filter = try safariSessionProfile(profileID: locator.safariProfileID(profile))
      let windows = try SafariImportReader.session(tabsDatabase: locator.safariTabsDatabase, profile: filter)
      scan.windows = Self.windowWorkspaces(browser: browser, chromeWindows: windows.map(\.tabs), titles: windows.map(\.title))
      return windows.reduce(0) { $0 + $1.tabs.count }
    case (.orion, .history): return try OrionImportReader.historyCount(profile: directory)
    case (.orion, .bookmarks): return try OrionImportReader.bookmarks(profile: directory).importableCount
    case (.orion, .session):
      let windows = try OrionImportReader.session(profile: directory)
      scan.windows = Self.windowWorkspaces(browser: browser, windows: windows)
      return windows.reduce(0) { $0 + $1.filter { Self.isImportableURL($0.url) }.count }
    default: return nil
    }
  }
}

/// What a browser profile holds, before importing (`BrowserImporter.scan`).
public struct BrowserImportScan: Sendable, Equatable {
  public var browser: ImportBrowser
  public var profiles: [ImportProfile]
  /// The profile counted.
  public var profile: ImportProfile?
  /// Items per kind (sites for cookies, pages for history, tabs for open tabs). A kind without data is missing.
  public var counts: [ImportDataType: Int] = [:]
  /// Arc / Zen: the spaces, pinned tabs and favorites (essentials) that would land.
  public var spaces: ImportedSidebar?
  /// Chrome-like and Firefox: the windows as the workspaces they'd become (pinned tabs pinned, tab groups folders, a
  /// split view's second page a side page), for What comes over's rows.
  public var windows: [ImportedSessionWorkspace]?
  /// SigmaOS: what its store holds, by the rows Setup shows (`SigmaOSImportScanner`).
  public var sigmaOS: SigmaOSImportCounts?
  /// macOS kept Dew out of the browser's data (Full Disk Access, or a declined "access data from …" prompt).
  public var blocked = false
  /// The files macOS turned down while counting (their paths), by the kind each holds: the import's panel may go on the
  /// folder of one whose kind is ticked (`BrowserImportLocator.folderToAuthorize`), and only those kinds are kept out.
  public var refusedFiles: [ImportDataType: String] = [:]

  public init(browser: ImportBrowser, profiles: [ImportProfile]) {
    self.browser = browser
    self.profiles = profiles
  }

  /// Arc "3 spaces · 48 pinned · 6 favorites"; Ardia, in its words, "2 profiles · 5 pinned · 4 top apps"; Chrome
  /// "2 profiles · passwords · history".
  public var summary: String {
    if let spaces, browser.importsSpaces {
      let pinned = spaces.workspaces.reduce(0) { $0 + $1.tabs.filter(\.pinned).count }
      func count(_ n: Int, _ singular: String, _ plural: String) -> String { "\(n) \(n == 1 ? singular : plural)" }
      let favorites: (String, String) = switch browser {
      case .zen: ("essential", "essentials")
      case .ardia: ("top app", "top apps")
      default: ("favorite", "favorites")
      }
      return [browser == .ardia ? count(spaces.workspaces.count, "profile", "profiles") : count(spaces.workspaces.count, "space", "spaces"),
              "\(pinned) pinned", count(spaces.favorites.count, favorites.0, favorites.1)]
        .joined(separator: " · ")
    }
    var parts: [String] = []
    if profiles.count > 1 { parts.append("\(profiles.count) profiles") }
    let names: [(ImportDataType, String)] = [(.passwords, "passwords"), (.session, "open tabs"), (.bookmarks, "bookmarks"),
                                             (.history, "history"), (.cookies, "logins"), (.extensions, "extensions")]
    for (type, name) in names where (counts[type] ?? 0) > 0 && parts.count < 3 { parts.append(name) }
    return parts.joined(separator: " · ")
  }
}

extension BrowserImportPayload {
  /// Items read for `type` (for progress).
  public func count(of type: ImportDataType) -> Int {
    switch type {
    case .history: return history.count
    case .bookmarks: return bookmarks?.importableCount ?? 0
    case .session: return session.reduce(favorites.count) { $0 + $1.tabs.count }
    case .cookies: return cookies.count
    case .passwords: return passwords.count
    case .extensions: return extensions.count
    }
  }
}

/// The outcome of one row on the import result screen (shared by Setup and the Import window).
public enum ImportRowOutcome: Equatable, Sendable {
  /// Selected kinds for this row succeeded with no failures.
  case landed
  /// Some items landed for this row, and another kind or profile for it also failed.
  case partial
  /// At least one kind for this row failed and nothing landed for it.
  case failed
  /// Not imported (unticked or absent with no failure).
  case skipped

  /// Keeps the row at full brightness when anything for it landed (whole or partial).
  public var isLit: Bool { self == .landed || self == .partial }
  /// Shows the green completed badge only when nothing for this row failed.
  public var showsDoneBadge: Bool { self == .landed }
}

/// Shared presentation decision for one row on the import result screen (`SetupPages.swift` and `ImportSheet.swift`).
public struct ImportRowResult: Equatable, Sendable {
  public var outcome: ImportRowOutcome
  public var trailingText: String?
  public var trailingMono: Bool

  public init(outcome: ImportRowOutcome, trailingText: String?, trailingMono: Bool) {
    self.outcome = outcome
    self.trailingText = trailingText
    self.trailingMono = trailingMono
  }
}

extension BrowserImportSummary {
  /// Kinds that failed to import (a declined Keychain prompt, a blocked folder, a cancel, or an unreadable file or
  /// missing key), excluding kinds a profile simply didn't have or the browser doesn't support.
  public var failedTypes: Set<ImportDataType> {
    Set(failures.compactMap { type, error in Self.isAbsence(error) ? nil : type })
  }

  /// Items actually applied into Dew for `type` (0 for an empty read or data already in Dew).
  public func appliedCount(for type: ImportDataType) -> Int {
    switch type {
    case .history: return max(historyItems, visits)
    case .bookmarks: return max(bookmarks, shelves)
    case .session: return sessionWorkspaces + sessionTabs + favorites
    case .cookies: return cookies
    case .passwords: return passwords
    case .extensions: return extensions.count
    }
  }

  /// True when at least one new item was actually written or queued into Dew (not merely read with zero new items).
  public var hasAppliedData: Bool {
    historyItems > 0 || visits > 0 || bookmarks > 0 || shelves > 0
      || workspaces > 0 || tabs > 0 || pinnedPages > 0 || folders > 0 || sidePages > 0 || favorites > 0
      || cookies > 0 || passwords > 0 || !extensions.isEmpty
  }

  /// Whether the import UI should render the recorded outcome (heading, row outcomes, and recovery actions) instead of
  /// the pre-import "What comes over" picker. Independent of navigation stage so a total failure still renders its outcome.
  public static func showsOutcome(isImporting: Bool, isCheckingAccess: Bool, isWaitingForAccess: Bool,
                                  isFinished: Bool, summary: BrowserImportSummary?) -> Bool {
    guard !isImporting, !isCheckingAccess, !isWaitingForAccess else { return false }
    return isFinished || summary != nil
  }

  /// Onboarding's import stage for a flow's live state (shared with `OnboardingSystem.stage(of:)`).
  public static func onboardingStage(isImporting: Bool, isCheckingAccess: Bool, isWaitingForAccess: Bool,
                                     isFinished: Bool, summary: BrowserImportSummary?) -> OnboardingImportStage {
    if isImporting || isCheckingAccess { return .importing }
    if showsOutcome(isImporting: false, isCheckingAccess: false, isWaitingForAccess: isWaitingForAccess,
                    isFinished: isFinished, summary: summary) {
      return .done
    }
    return .what
  }

  /// Shared row-state decision used by both Setup (`SetupPages.swift`) and the Import window (`ImportSheet.swift`):
  /// keeps landed counts on partial rows and reserves "Didn’t come over" for rows where nothing landed.
  public static func rowResult(summary: BrowserImportSummary?, types: Set<ImportDataType>, count: String?,
                               sourceName: String) -> ImportRowResult {
    let hasFailure = summary.map { !$0.failedTypes.isDisjoint(with: types) } ?? false
    let hasSucceeded = summary.map { !$0.succeeded.isDisjoint(with: types) } ?? false
    // Only a kind that came in from some profile counts as landed (a bookmarks bar's workspace isn't the tabs').
    let hasApplied = summary.map { summary in types.contains { summary.succeeded.contains($0) && summary.appliedCount(for: $0) > 0 } } ?? false
    let outcome: ImportRowOutcome
    if hasFailure {
      outcome = hasApplied ? .partial : .failed
    } else if hasSucceeded {
      outcome = .landed
    } else {
      outcome = .skipped
    }
    switch outcome {
    case .landed:
      return ImportRowResult(outcome: .landed, trailingText: count, trailingMono: count != nil)
    case .partial:
      return ImportRowResult(outcome: .partial, trailingText: count.map { "\($0) · Some skipped" } ?? "Some skipped",
                             trailingMono: count != nil)
    case .failed:
      return ImportRowResult(outcome: .failed, trailingText: "Didn’t come over", trailingMono: false)
    case .skipped:
      return ImportRowResult(outcome: .skipped, trailingText: "Left in \(sourceName)", trailingMono: false)
    }
  }

  /// Heading for the import result screen (Setup and the Import window), decided from what was actually applied.
  public static func doneHeading(summary: BrowserImportSummary?, hasProblem: Bool = false) -> String {
    guard let summary else { return hasProblem ? "Nothing came over" : "All moved in" }
    let hasFailure = hasProblem || !summary.failedTypes.isEmpty
    if hasFailure {
      return summary.hasAppliedData ? "Partly moved in" : "Nothing came over"
    }
    if summary.hasAppliedData { return "All moved in" }
    return summary.succeeded.isEmpty ? "Nothing came over" : "Nothing new"
  }

  /// Title for the result toast, decided from what was actually applied.
  public func toastTitle(hasProblem: Bool) -> String {
    let hasFailure = hasProblem || !failedTypes.isEmpty
    if hasFailure {
      return hasAppliedData ? "Partly imported from \(browser.displayName)" : "Nothing imported from \(browser.displayName)"
    }
    if hasAppliedData { return "Imported from \(browser.displayName)" }
    return succeeded.isEmpty ? "Nothing imported from \(browser.displayName)" : "Nothing new from \(browser.displayName)"
  }
}
