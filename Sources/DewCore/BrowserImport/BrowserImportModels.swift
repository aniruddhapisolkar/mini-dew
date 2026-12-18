import Foundation

/// A browser Dew can import from. Declaration order is the grid order:
/// the browsers people switch from most first, then the other Chromium ones, then the channels and forks that read like
/// one of those (`base`). SigmaOS last: Setup lists it by its own rule (`SetupImport.sources`).
public enum ImportBrowser: String, CaseIterable, Sendable, Identifiable, Codable, Hashable {
  case safari, chrome, arc, dia, brave, firefox, zen, edge, comet, atlas, orion, opera, vivaldi, helium, aside, ardia, sidekick
  case chromeBeta = "chrome-beta", chromeDev = "chrome-dev", chromeCanary = "chrome-canary", chromium
  case edgeBeta = "edge-beta", edgeDev = "edge-dev", edgeCanary = "edge-canary"
  case braveBeta = "brave-beta", braveNightly = "brave-nightly", operaGX = "opera-gx", vivaldiSnapshot = "vivaldi-snapshot", whale
  case librewolf, waterfox, floorp
  /// SigmaOS on this Mac: its Core Data store in its sandbox container, read by `SigmaOSStoreReader` and
  /// merged by `SigmaOSImportService` (not `BrowserImporter`), its cookies by `SigmaOSCookieImporter`, its saved passwords
  /// by the passwords helper behind Touch ID (`ImportPermission.touchID`).
  case sigmaOS = "sigmaos"
  /// A source Dew's own build may add (`ImportSystem.sigmaOSAccount`); only setup's import step lists it, by its own rule
  /// (`SigmaOSSources`).
  case sigmaOSAccount = "sigmaos-account"

  /// How the data is stored: Chromium's profile folders, Firefox's (Zen is a Firefox), Safari's or Orion's (WebKit),
  /// SigmaOS's container.
  public enum Family: Sendable { case safari, chromium, firefox, orion, sigmaOS }

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .safari: return "Safari"
    case .chrome: return "Chrome"
    case .arc: return "Arc"
    case .dia: return "Dia"
    case .brave: return "Brave"
    case .firefox: return "Firefox"
    case .zen: return "Zen"
    case .edge: return "Edge"
    case .comet: return "Comet"
    case .atlas: return "ChatGPT Atlas"
    case .orion: return "Orion"
    case .opera: return "Opera"
    case .vivaldi: return "Vivaldi"
    case .helium: return "Helium"
    case .aside: return "Aside"
    case .ardia: return "Ardia"
    case .sidekick: return "Sidekick"
    case .chromeBeta: return "Chrome Beta"
    case .chromeDev: return "Chrome Dev"
    case .chromeCanary: return "Chrome Canary"
    case .chromium: return "Chromium"
    case .edgeBeta: return "Edge Beta"
    case .edgeDev: return "Edge Dev"
    case .edgeCanary: return "Edge Canary"
    case .braveBeta: return "Brave Beta"
    case .braveNightly: return "Brave Nightly"
    case .operaGX: return "Opera GX"
    case .vivaldiSnapshot: return "Vivaldi Snapshot"
    case .whale: return "Whale"
    case .librewolf: return "LibreWolf"
    case .waterfox: return "Waterfox"
    case .floorp: return "Floorp"
    case .sigmaOS: return "SigmaOS"
    case .sigmaOSAccount: return "SigmaOS account"
    }
  }

  /// The browser this one reads like: a channel or fork keeps the same files, in a folder of its own. It brings the same
  /// kinds with the same permissions, and a channel (`isChannel`) shares its Keychain item. Itself for the others.
  public var base: ImportBrowser {
    switch self {
    case .chromeBeta, .chromeDev, .chromeCanary, .chromium, .whale: return .chrome
    case .edgeBeta, .edgeDev, .edgeCanary: return .edge
    case .braveBeta, .braveNightly: return .brave
    case .operaGX: return .opera
    case .vivaldiSnapshot: return .vivaldi
    case .librewolf, .waterfox, .floorp: return .firefox
    default: return self
    }
  }

  /// Another edition of `base`'s own app (Chrome Canary, Opera GX): its Keychain item is `base`'s. Chromium, Whale and the
  /// Firefox forks are browsers of their own.
  public var isChannel: Bool {
    switch self {
    case .chromeBeta, .chromeDev, .chromeCanary, .edgeBeta, .edgeDev, .edgeCanary, .braveBeta, .braveNightly, .operaGX,
         .vivaldiSnapshot:
      return true
    default: return false
    }
  }

  /// The app's name in macOS's own prompts ("Dew would like to access data from “Google Chrome”").
  public var appName: String {
    switch self {
    case .chrome: return "Google Chrome"
    case .brave: return "Brave Browser"
    case .edge: return "Microsoft Edge"
    case .chromeBeta, .chromeDev, .chromeCanary, .edgeBeta, .edgeDev, .edgeCanary, .braveBeta, .braveNightly:
      // "Google Chrome Canary", "Microsoft Edge Beta", "Brave Browser Nightly".
      return base.appName + displayName.dropFirst(base.displayName.count)
    default: return displayName
    }
  }

  public var family: Family {
    switch self {
    case .safari: return .safari
    case .firefox, .zen: return .firefox
    case .orion: return .orion
    case .sigmaOS, .sigmaOSAccount: return .sigmaOS
    default: return base == self ? .chromium : base.family
    }
  }

  /// Old `iconFallback` SF Symbols (shown when the app's icon isn't available).
  public var iconFallback: String {
    switch self {
    case .safari: return "safari.fill"
    case .chrome: return "line.3.crossed.swirl.circle.fill"
    case .brave: return "flame.fill"
    case .arc: return "a.square.fill"
    case .dia: return "d.circle.fill"
    case .zen: return "z.circle.fill"
    case .comet: return "sparkle"
    case .atlas: return "globe"
    case .orion: return "circle.circle.fill"
    case .opera: return "o.circle.fill"
    case .sidekick: return "bolt.fill"
    case .vivaldi: return "v.circle.fill"
    case .helium: return "asterisk"
    case .aside: return "circle.circle"
    case .ardia: return "sun.horizon.fill"
    case .edge: return "e.circle.fill"
    case .firefox: return "f.circle.fill"
    case .chromeBeta, .chromeDev, .chromeCanary, .chromium, .edgeBeta, .edgeDev, .edgeCanary, .braveBeta, .braveNightly, .operaGX,
         .vivaldiSnapshot:
      return base.iconFallback
    case .whale: return "w.circle.fill"
    case .librewolf: return "l.circle.fill"
    case .waterfox: return "drop.circle.fill"
    case .floorp: return "f.circle"
    case .sigmaOS, .sigmaOSAccount: return "sum"
    }
  }

  /// Bundle identifiers of the apps whose data this case reads (its icon, installed check, and default-browser pick).
  /// A Chromium channel (Chrome Beta, Brave Nightly, Edge Canary) keeps its profiles in a folder of its own, so it's a
  /// case of its own. Firefox Developer Edition/Nightly and Zen Twilight share their browser's `profiles.ini` folder,
  /// so they're that browser. Orion RC stays out.
  public var bundleIdentifiers: [String] {
    switch self {
    case .safari: return ["com.apple.Safari"]
    case .chrome: return ["com.google.Chrome"]
    case .brave: return ["com.brave.Browser"]
    case .arc: return ["company.thebrowser.Browser"]
    case .dia: return ["company.thebrowser.dia"]
    case .firefox: return ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"]
    case .zen: return ["app.zen-browser.zen", "app.zen-browser.zen.twilight"]
    case .comet: return ["ai.perplexity.comet"]
    case .atlas: return ["com.openai.atlas"]
    case .orion: return ["com.kagi.kagimacOS"]
    case .opera: return ["com.operasoftware.Opera"]
    case .sidekick: return ["com.pushplaylabs.sidekick"]
    case .vivaldi: return ["com.vivaldi.Vivaldi"]
    case .helium: return ["net.imput.helium"]
    case .aside: return ["at.studio.AsideBrowser"]
    // Its nightly is a Sparkle channel of the same app, not an app of its own.
    case .ardia: return ["com.ardia.browser"]
    case .edge: return ["com.microsoft.edgemac"]
    case .chromeBeta: return ["com.google.Chrome.beta"]
    case .chromeDev: return ["com.google.Chrome.dev"]
    case .chromeCanary: return ["com.google.Chrome.canary"]
    // ungoogled-chromium is the same app with its own id since late 2026, the same folder.
    case .chromium: return ["org.chromium.Chromium", "io.ungoogled-software.ungoogled-chromium"]
    case .edgeBeta: return ["com.microsoft.edgemac.Beta"]
    case .edgeDev: return ["com.microsoft.edgemac.Dev"]
    case .edgeCanary: return ["com.microsoft.edgemac.Canary"]
    case .braveBeta: return ["com.brave.Browser.beta"]
    case .braveNightly: return ["com.brave.Browser.nightly"]
    case .operaGX: return ["com.operasoftware.OperaGX"]
    case .vivaldiSnapshot: return ["com.vivaldi.Vivaldi.snapshot"]
    case .whale: return ["com.naver.Whale"]
    case .librewolf: return ["net.librewolf.librewolf", "io.gitlab.librewolf-community.librewolf"]
    case .waterfox: return ["net.waterfox.waterfox", "org.waterfoxproject.waterfox"]
    case .floorp: return ["app.floorp.Floorp"]
    case .sigmaOS: return [SigmaOSStoreLocator.releaseBundleID, SigmaOSStoreLocator.debugBundleID]
    // No app: it shows SigmaOS's icon (`ImportSystem.icon`).
    case .sigmaOSAccount: return []
    }
  }

  public static func forBundleIdentifier(_ bundleID: String) -> ImportBrowser? {
    allCases.first { $0.bundleIdentifiers.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame } }
  }

  /// User data directory relative to the home directory.
  public var dataDirectoryPath: String {
    switch self {
    case .safari: return "Library/Safari"
    case .chrome: return "Library/Application Support/Google/Chrome"
    case .brave: return "Library/Application Support/BraveSoftware/Brave-Browser"
    case .arc: return "Library/Application Support/Arc/User Data"
    case .dia: return "Library/Application Support/Dia/User Data"
    case .firefox: return "Library/Application Support/Firefox"
    case .zen: return "Library/Application Support/zen"
    case .comet: return "Library/Application Support/Comet"
    // Atlas's app hosts a Chromium ("ChatGPT Atlas.app/Contents/Support/ChatGPT Atlas.app") that keeps its profiles here.
    case .atlas: return "Library/Application Support/com.openai.atlas/browser-data/host"
    case .orion: return "Library/Application Support/Orion"
    case .opera: return "Library/Application Support/com.operasoftware.Opera"
    case .sidekick: return "Library/Application Support/Sidekick"
    case .vivaldi: return "Library/Application Support/Vivaldi"
    case .helium: return "Library/Application Support/net.imput.helium"
    case .aside: return "Library/Application Support/Aside"
    // Ardia's app keeps its own files (its tabs and sidebar in `session.json`, `ArdiaSessionParser`) in a folder named
    // after its bundle id, the engine's profiles in `Chromium` inside it (`Default`, `Profile <id>`).
    case .ardia: return "Library/Application Support/com.ardia.browser/Chromium"
    case .edge: return "Library/Application Support/Microsoft Edge"
    case .chromeBeta: return "Library/Application Support/Google/Chrome Beta"
    case .chromeDev: return "Library/Application Support/Google/Chrome Dev"
    case .chromeCanary: return "Library/Application Support/Google/Chrome Canary"
    case .chromium: return "Library/Application Support/Chromium"
    case .edgeBeta: return "Library/Application Support/Microsoft Edge Beta"
    case .edgeDev: return "Library/Application Support/Microsoft Edge Dev"
    case .edgeCanary: return "Library/Application Support/Microsoft Edge Canary"
    case .braveBeta: return "Library/Application Support/BraveSoftware/Brave-Browser-Beta"
    case .braveNightly: return "Library/Application Support/BraveSoftware/Brave-Browser-Nightly"
    // Chrome's layout (`Local State`, `Default`), not Opera's one profile in the folder itself.
    case .operaGX: return "Library/Application Support/com.operasoftware.OperaGX"
    case .vivaldiSnapshot: return "Library/Application Support/Vivaldi Snapshot"
    case .whale: return "Library/Application Support/Naver/Whale"
    // Each keeps its own `profiles.ini` there, as Firefox does.
    case .librewolf: return "Library/Application Support/librewolf"
    case .waterfox: return "Library/Application Support/Waterfox"
    case .floorp: return "Library/Application Support/Floorp"
    // The release build's container `Data` folder; the debug build's when only that one is there
    // (`BrowserImportLocator.dataDirectory`, `SigmaOSStoreLocator.dataDirectoryToRead`).
    case .sigmaOS: return "Library/Containers/\(SigmaOSStoreLocator.releaseBundleID)/Data"
    // Nothing on this Mac.
    case .sigmaOSAccount: return ""
    }
  }

  /// Keychain generic-password service holding the key that encrypts cookies and passwords (Chromium family). The old
  /// importer used "Edge Safe Storage", which doesn't exist. Nil for ChatGPT Atlas: it keeps its
  /// key in OpenAI's own Keychain access group, which no other app can read. A channel uses its browser's item: Chromium
  /// names it by the build's branding, never by its channel.
  public var safeStorageService: String? {
    if isChannel { return base.safeStorageService }
    switch self {
    case .safari, .firefox, .zen, .orion, .atlas, .sigmaOS, .sigmaOSAccount, .librewolf, .waterfox, .floorp: return nil
    case .edge: return "Microsoft Edge Safe Storage"
    // Helium (ungoogled Chromium) names its item differently (account "Helium").
    case .helium: return "Helium Storage Key"
    default: return "\(displayName) Safe Storage"
    }
  }

  /// What can be imported, in the order the options list them.
  public var supportedTypes: [ImportDataType] {
    if base != self { return base.supportedTypes }
    switch self {
    case .arc: return [.session, .history, .cookies, .passwords, .extensions]
    // Atlas's cookies and passwords are encrypted with a key only OpenAI's apps can read.
    case .atlas: return [.session, .bookmarks, .history]
    case .safari, .firefox, .zen: return [.session, .bookmarks, .history, .cookies]
    case .orion: return [.session, .bookmarks, .history]
    // Workspaces and their pages (session), its tags as Shelves (bookmarks), history, the sites' logins (cookies), its
    // saved passwords and its extensions (from its container: `SigmaOSImportScanner.extensions`).
    case .sigmaOS: return [.session, .bookmarks, .history, .cookies, .passwords, .extensions]
    // The account's: the same but its extensions (the session has no copy of them for the store's install), its logins
    // only when its listing brings them (`SigmaOSAccountListing.bringsLogins`) and its passwords only when the helper
    // counts some here (`ImportSystem.importTypes`).
    case .sigmaOSAccount: return [.session, .bookmarks, .history, .cookies, .passwords]
    default: return [.session, .bookmarks, .history, .cookies, .passwords, .extensions]
    }
  }

  /// What it can bring (Setup's line before the count is in): a sidebar's own parts in the browser's words, else from
  /// `supportedTypes`, the first three of tabs, bookmarks, passwords, history, logins and extensions ("Tabs, bookmarks
  /// and passwords").
  public var broughtLine: String {
    switch self {
    case .arc: return "Spaces, pinned tabs and favorites"
    case .zen: return "Spaces, pinned tabs and essentials"
    case .ardia: return "Profiles, pinned tabs and top apps"
    case .dia: return "Spaces, pinned tabs and favorites"
    case .sigmaOS, .sigmaOSAccount: return "Workspaces, pinned pages and tags"
    default: break
    }
    let words: [(ImportDataType, String)] = [(.session, "tabs"), (.bookmarks, "bookmarks"), (.passwords, "passwords"),
                                             (.history, "history"), (.cookies, "logins"), (.extensions, "extensions")]
    let list = words.filter { supportedTypes.contains($0.0) }.prefix(3).map(\.1)
    guard let last = list.last else { return "" }
    let line = list.count == 1 ? last : list.dropLast().joined(separator: ", ") + " and " + last
    return line.prefix(1).uppercased() + line.dropFirst()
  }

  /// The scan can read Spaces up front (Arc, Zen and Ardia). Dia reads its encrypted Spaces only during import.
  public var importsSpaces: Bool { self == .arc || self == .zen || self == .ardia }

  /// Its tabs come from a sidebar with Spaces and Favorites (`ImportedSidebar`), with the original Space names.
  public var importsSidebar: Bool { importsSpaces || self == .dia }

  /// Its open tabs are encrypted with the "Safe Storage" key too (Dia's `tabs.db`): the Keychain is asked for them.
  public var encryptsTabs: Bool { self == .dia }

  /// macOS 27 keeps these browsers' data folders from other apps (sandboxd's default rules; Arc, Zen and the other
  /// Chromiums aren't on the list). Every read is turned down, listing the folder itself included. On 27.0.1 that showed
  /// macOS's "Data Access Blocked" notice and put a switch for the browser under Dew in System Settings › Privacy &
  /// Security › Files & Folders; on a SIP-on 27.2 a turned-down listing showed no notice, and whether it adds the
  /// switch there is unverified. Choosing **Authorize** in an
  /// open panel on the folder lets Dew read every profile in it (one made later too) through relaunches, rebuilds and
  /// restarts (tried on a SIP-on 27.2); choosing it in code grants nothing. So the import shows that panel first, and
  /// Files & Folders only when it's closed or its pick doesn't let Dew in. Nothing is read before the user picks the
  /// browser: their own pick lists the folder (an authorized one is counted then), Setup's pick of the default browser
  /// doesn't, and going on lists it again.
  ///
  /// This list is only what's known before reading. Any other browser's folder that macOS turns down gets the same panel
  /// once a read finds it refused (`BrowserImportLocator.refusedFolder`), so a browser Apple adds later still imports;
  /// what the list adds is that nothing is read before the pick, and the heads-up shows before any read.
  ///
  /// SigmaOS on every macOS: its sandbox container is another team's app data, which macOS keeps from Dew (macOS 27:
  /// every read turned down; earlier: "access data from other apps"). The same Authorize panel opens on its `Data`.
  public var dataFolderIsProtected: Bool {
    if self == .sigmaOS { return true }
    guard Self.macOSProtectsBrowserData else { return false }
    switch self {
    case .chrome, .brave, .edge, .firefox: return true
    default: return false
    }
  }

  /// macOS 27+ (`/usr/libexec/sandboxd` default rules). Tests flip it.
  nonisolated(unsafe) public static var macOSProtectsBrowserData = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27

  /// What macOS asks before `type` can be read, in the order it asks.
  public func permissions(for type: ImportDataType) -> [ImportPermission] {
    guard supportedTypes.contains(type) else { return [] }
    if family == .safari { return [.fullDiskAccess] }
    var result: [ImportPermission] = dataFolderIsProtected ? [.browserData] : []
    if type == .cookies || type == .passwords || (type == .session && encryptsTabs), family == .chromium, safeStorageService != nil {
      result.append(.keychain)
    }
    // SigmaOS's saved passwords: Dew's own Touch ID (or the Mac's password) before the helper reads them.
    if type == .passwords, family == .sigmaOS { result.append(.touchID) }
    return result
  }

  /// Every permission an import of `types` needs, in the order macOS asks.
  public func permissions(for types: Set<ImportDataType>) -> [ImportPermission] {
    var result: [ImportPermission] = []
    for type in supportedTypes where types.contains(type) {
      for permission in permissions(for: type) where !result.contains(permission) { result.append(permission) }
    }
    return result.sorted { $0.order < $1.order }
  }
}

/// A macOS permission an import needs.
public enum ImportPermission: String, Hashable, Sendable, CaseIterable {
  /// macOS 27: the browser's data folder, authorized in an open panel on it, else its switch under Dew in System
  /// Settings › Privacy & Security › Files & Folders (no prompt: the first read is turned down and adds the switch).
  case browserData
  /// Safari's history, bookmarks, tabs and cookies: the user authorizes Safari's folders in an open panel
  /// (`BrowserImportLocator.safariFolders`), else turns Dew on in System Settings › Privacy & Security › Full Disk
  /// Access. No prompt exists for either.
  case fullDiskAccess
  /// The browser's "… Safe Storage" Keychain item: macOS asks for the Mac's login password (cookies and passwords).
  case keychain
  /// SigmaOS's saved passwords: Touch ID (or the Mac's password) in Dew's own prompt, the one that guards Dew's
  /// passwords (`SigmaOSPasswordImportFlow`).
  case touchID

  var order: Int {
    switch self {
    case .fullDiskAccess: return 0
    case .browserData: return 1
    case .keychain: return 2
    case .touchID: return 3
    }
  }
}

/// Old `Migration.Option`.
public enum ImportDataType: String, CaseIterable, Sendable, Hashable, Codable {
  case history, cookies, passwords, bookmarks, session, extensions

  public var emoji: String {
    switch self {
    case .history: return "🕰"
    case .cookies: return "🍪"
    case .passwords: return "🔑"
    case .bookmarks: return "📚"
    case .session: return "✨"
    case .extensions: return "🧩"
    }
  }

  public var title: String {
    switch self {
    case .history: return "History"
    case .cookies: return "Cookies & logins"
    case .passwords: return "Passwords"
    case .bookmarks: return "Bookmarks"
    case .session: return "Open tabs"
    case .extensions: return "Extensions"
    }
  }

  /// The title for `browser`'s data ("Spaces, pinned tabs & favorites" for Arc and Zen, in their own words for Ardia and Dia).
  public func title(for browser: ImportBrowser) -> String {
    if self == .session, browser == .ardia { return "Profiles, pinned tabs & top apps" }
    if self == .session, browser.importsSidebar { return "Spaces, pinned tabs & favorites" }
    if browser.family == .sigmaOS, self == .session { return "Workspaces & pages" }
    if browser.family == .sigmaOS, self == .bookmarks { return "Tags" }
    return title
  }

  public var subtitle: String {
    switch self {
    case .history, .session: return ""
    case .cookies: return "Stay signed in to your sites in Dew."
    case .passwords: return "Saved to Dew Keychain, filled in for you."
    case .bookmarks: return "On your shelves, folders and all."
    case .extensions: return "Added from the Chrome Web Store, on in every workspace."
    }
  }

  /// The subtitle for `browser`'s data: SigmaOS's extensions come on and pinned where they were.
  public func subtitle(for browser: ImportBrowser) -> String {
    if self == .extensions, browser.family == .sigmaOS { return "Added from the Chrome Web Store, on and pinned where they were." }
    return subtitle
  }
}

/// A browser profile (Chromium `Default` / `Profile N`, a Firefox profile, or Safari's single store).
public struct ImportProfile: Sendable, Hashable, Identifiable {
  public var id: String { directory.path }
  public var name: String
  public var directory: URL
  /// The browser's own default (original) profile: the one an import puts in Personal (`BrowserImportLocator`). Stable:
  /// it doesn't follow the profile last used.
  public var isDefault: Bool
  public init(name: String, directory: URL, isDefault: Bool = false) {
    self.name = name
    self.directory = directory
    self.isDefault = isDefault
  }
}

// MARK: - Imported data (value types, read off the main actor)

public struct ImportedVisit: Sendable, Equatable {
  public var url: String
  public var title: String
  public var date: Date
  public init(url: String, title: String, date: Date) {
    self.url = url
    self.title = title
    self.date = date
  }
}

/// `id` (both cases): the browser's own lasting id for the row (Chromium's `guid`, Firefox's `guid`, Safari's
/// `WebBookmarkUUID`, Orion's when it's a UUID), nil when it keeps none. Re-importing matches on it first
/// (`ShelfImportPlan`).
public indirect enum ImportedBookmarkNode: Sendable, Equatable {
  case folder(title: String, children: [ImportedBookmarkNode], id: String? = nil)
  /// `added`: when the browser says it was bookmarked (Chrome's `date_added`, Firefox's `dateAdded`, Safari's Reading
  /// List), nil when it doesn't keep one.
  case bookmark(title: String, url: String, added: Date? = nil, id: String? = nil)

  public typealias Bookmark = (title: String, url: String, added: Date?, id: String?)

  /// Bookmarks under this node with the titles of the folders above them (outermost first), depth first.
  public func flattened(path: [String] = []) -> [(bookmark: Bookmark, folders: [String])] {
    switch self {
    case let .bookmark(title, url, added, id): return [((title, url, added, id), path)]
    case let .folder(title, children, _):
      let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
      let next = trimmed.isEmpty ? path : path + [trimmed]
      return children.flatMap { $0.flattened(path: next) }
    }
  }
}

/// Bookmarks with their top-level containers removed: the bookmarks bar's contents, everything else (other / mobile /
/// menu…), and Safari's Reading List. On Shelves (`BrowserImportApplier.shelveBookmarks`): each folder becomes a shelf
/// with its tree, the bar's loose pages a "Bar" shelf, other loose pages an "Other" shelf, the Reading List Unsorted.
public struct ImportedBookmarks: Sendable, Equatable {
  public var bar: [ImportedBookmarkNode]
  public var other: [ImportedBookmarkNode]
  /// Pages to read later (Safari's Reading List): to Unsorted, with when they were added.
  public var readingList: [ImportedBookmarkNode]
  public init(bar: [ImportedBookmarkNode], other: [ImportedBookmarkNode], readingList: [ImportedBookmarkNode] = []) {
    self.bar = bar
    self.other = other
    self.readingList = readingList
  }

  private var all: [ImportedBookmarkNode] { bar + other + readingList }

  public var count: Int { all.reduce(0) { $0 + $1.flattened().count } }

  /// Bookmarks of pages Dew can open (no `javascript:` / `chrome://`).
  public var importableCount: Int {
    all.reduce(0) { $0 + $1.flattened().filter { BrowserImporter.isImportableURL($0.bookmark.url) }.count }
  }
}

public struct ImportedSessionTab: Sendable, Equatable {
  public var url: URL
  public var title: String?
  public var overriddenTitle: String?
  public var pinned: Bool
  /// The folders the page sits in, outermost first (Arc / Zen): the page goes in folder `folders[0]`, under the divider
  /// named by the rest (`BrowserImportApplier`; one level of folders in Dew).
  public var folders: [String]
  public var displayInSideView: Bool
  /// Its folder is a tab group without a name of its own ("Group N"): Dew Agent may name it after the import.
  public var folderIsUnnamed: Bool
  public init(url: URL, title: String? = nil, overriddenTitle: String? = nil, pinned: Bool = false, folders: [String] = [],
              displayInSideView: Bool = false, folderIsUnnamed: Bool = false) {
    self.url = url
    self.title = title
    self.overriddenTitle = overriddenTitle
    self.pinned = pinned
    self.folders = folders
    self.displayInSideView = displayInSideView
    self.folderIsUnnamed = folderIsUnnamed
  }
}

/// One workspace to create (a browser window, or an Arc / Zen space).
public struct ImportedSessionWorkspace: Sendable, Equatable {
  public var title: String
  public var icon: String
  public var tabs: [ImportedSessionTab]
  /// The source's own lasting id for this space, its profile folder first ("Default/<Dia space id>"): a space imported
  /// again joins the workspace made of it then, whatever it's called now (`BrowserImportApplier.earlierImport`). Nil for
  /// a browser's windows, which have none.
  public var sourceID: String?
  public init(title: String, icon: String, tabs: [ImportedSessionTab], sourceID: String? = nil) {
    self.title = title
    self.icon = icon
    self.tabs = tabs
    self.sourceID = sourceID
  }
}

/// Arc's or Zen's sidebar: its spaces, and the favorites / essentials shown above every space (Dew's favorites).
public struct ImportedSidebar: Sendable, Equatable {
  public var workspaces: [ImportedSessionWorkspace]
  public var favorites: [ImportedSessionTab]
  public init(workspaces: [ImportedSessionWorkspace], favorites: [ImportedSessionTab]) {
    self.workspaces = workspaces
    self.favorites = favorites
  }
}

/// An extension found in a Chromium profile: from the Chrome Web Store, or loaded from a folder (`folder`).
public struct ImportedExtension: Sendable, Equatable, Identifiable {
  public var id: String
  public var name: String
  public var iconFile: URL?
  /// Its `manifest.json` as the profile has it (Chrome's `key` left out): what Dew hands the store's install call, whose
  /// check passes when the store's current version asks for no more than this copy did (`ImportExtensionInstaller`).
  public var manifest: String?
  /// On in the browser it comes from; one turned off there comes over off.
  public var isEnabled: Bool
  /// Loaded from a folder on the Mac in the other browser ("Load unpacked", developer mode), not from a store: Dew loads
  /// the same folder only when the person adds it (`dew://unpacked-extensions`). Nil for a Web Store extension.
  public var folder: URL?
  /// Its own data from the other browser (settings, sign-in), staged at import: one per source profile it came from,
  /// each going to that profile's Dew profile before it's installed (`ImportedExtensionData`). Empty: it starts fresh.
  public var data: [ImportedExtensionData] = []
  public init(id: String, name: String, iconFile: URL? = nil, manifest: String? = nil, isEnabled: Bool = true, folder: URL? = nil) {
    self.id = id
    self.name = name
    self.iconFile = iconFile
    self.manifest = manifest
    self.isEnabled = isEnabled
    self.folder = folder
  }

  /// From a folder, not the Chrome Web Store.
  public var isFromFolder: Bool { folder != nil }
}

/// A saved login (Chromium's `Login Data`), decrypted.
public struct ImportedPassword: Sendable, Equatable {
  public var host: String
  public var username: String
  public var password: String
  public init(host: String, username: String, password: String) {
    self.host = host
    self.username = username
    self.password = password
  }
}

public enum BrowserImportError: Error, Equatable, Sendable, CustomStringConvertible {
  /// The browser's data isn't there (not installed / never used / profile removed).
  case notFound(String)
  /// macOS privacy protection: Safari's data needs Full Disk Access; Chrome's, Brave's, Edge's and Firefox's need the
  /// "access data from …" permission on macOS 27.
  case permissionDenied(String)
  /// The user denied (or canceled) the Keychain prompt for the browser's "Safe Storage" key.
  case keychainDenied
  case unreadable(String)
  case unsupported
  /// The user stopped the import.
  case cancelled

  public var description: String {
    switch self {
    case .notFound(let path): return "Not found: \(path)"
    case .permissionDenied(let path): return "Access denied: \(path)"
    case .keychainDenied: return "Keychain access was denied"
    case .unreadable(let reason): return reason
    case .unsupported: return "Not supported for this browser"
    case .cancelled: return "Canceled"
    }
  }

  /// The user said no to a macOS prompt, or macOS blocks the read until they allow it.
  public var isPermission: Bool {
    switch self {
    case .permissionDenied, .keychainDenied: return true
    default: return false
    }
  }
}

/// Everything read from a browser profile. Types that failed carry their error in `failures`.
public struct BrowserImportPayload: Sendable {
  public var browser: ImportBrowser
  public var history: [ImportedVisit] = []
  public var bookmarks: ImportedBookmarks?
  public var session: [ImportedSessionWorkspace] = []
  /// Arc favorites / Zen essentials (favorites).
  public var favorites: [ImportedSessionTab] = []
  public var cookies: [CookieRecord] = []
  public var passwords: [ImportedPassword] = []
  public var extensions: [ImportedExtension] = []
  /// The site icons of the pages above, from the browser's icon store (best effort: empty when it has none or can't
  /// be read; never a failure).
  public var pageIcons = ImportedPageIcons()
  public var succeeded: Set<ImportDataType> = []
  public var failures: [ImportDataType: BrowserImportError] = [:]
  /// Cookie rows that couldn't be decrypted (wrong key, unknown format).
  public var undecryptableCookies = 0
  public var undecryptablePasswords = 0

  public init(browser: ImportBrowser) { self.browser = browser }

  /// Kinds that need the user's OK (a declined Keychain prompt, a blocked folder) to be imported.
  public var declined: Set<ImportDataType> { Set(failures.filter { $0.value.isPermission }.keys) }
}

/// Progress of `BrowserImporter.read` (called on the reading thread).
public enum BrowserImportEvent: Sendable, Equatable {
  case reading(ImportDataType)
  /// The Keychain prompt for "… Safe Storage" is about to show (it blocks until the user answers).
  case askingKeychain
  case keychainAnswered(granted: Bool)
  case read(ImportDataType, count: Int)
}

/// What an import changed (shown in the result; `extensions` feeds the install offer).
public struct BrowserImportSummary: Sendable, Equatable {
  public var browser: ImportBrowser
  public var historyItems = 0
  public var visits = 0
  public var bookmarks = 0
  /// Shelves made (an existing one of the same name takes its folder's pages: `BrowserImportApplier.shelveBookmarks`).
  public var shelves = 0
  public var workspaces = 0
  /// Workspaces created from the browser session, for Setup's Spaces tour.
  public var sessionWorkspaces = 0
  /// Pages that came in from the browser session (not the bookmarks bar's workspace), for its result row.
  public var sessionTabs = 0
  public var tabs = 0
  public var pinnedPages = 0
  public var folders = 0
  public var sidePages = 0
  public var favorites = 0
  public var cookies = 0
  public var passwords = 0
  public var extensions: [ImportedExtension] = []
  /// Folders made from tab groups without a name of their own ("Group N"), for Dew Agent to name.
  public var unnamedFolders: [UUID] = []
  public var succeeded: Set<ImportDataType> = []
  public var failures: [ImportDataType: BrowserImportError] = [:]
  /// Where each workspace it made came from, by the workspace's id ("Chrome window 1", "Arc: Design";
  /// `ImportSourcesStore`, for setup).
  public var sources: [UUID: String] = [:]
  /// The source space each workspace it made came from, by the workspace's id ("dia:Default/<space id>";
  /// `ImportSpacesStore`): the next import of that space adds to it.
  public var spaceSources: [UUID: String] = [:]

  public init(browser: ImportBrowser) { self.browser = browser }

  /// Its spaces landed as workspaces of their own (SigmaOS's workspaces too, one to one).
  public var broughtSpaces: Bool { browser.importsSidebar ? sessionWorkspaces > 0 : browser == .sigmaOS && workspaces > 0 }

  /// Kinds the user can still bring after allowing access (declined Keychain / folder prompts).
  public var declined: Set<ImportDataType> { Set(failures.filter { $0.value.isPermission }.keys) }

  /// Several profiles' results as one: the counts added, the kinds that came in from any profile, and every failure
  /// that matters even where another profile's same kind came in (a declined Keychain, a cancel, an unreadable file);
  /// a kind one profile just doesn't have (not found, not supported) is a failure only if no profile brought it.
  /// Unlike a retry's merge, one profile's success doesn't hide another's failure.
  public static func combined(_ parts: [BrowserImportSummary]) -> BrowserImportSummary? {
    guard var result = parts.first else { return nil }
    for part in parts.dropFirst() {
      result.historyItems += part.historyItems
      result.visits += part.visits
      result.bookmarks += part.bookmarks
      result.shelves += part.shelves
      result.workspaces += part.workspaces
      result.sessionWorkspaces += part.sessionWorkspaces
      result.sessionTabs += part.sessionTabs
      result.tabs += part.tabs
      result.pinnedPages += part.pinnedPages
      result.folders += part.folders
      result.sidePages += part.sidePages
      result.favorites += part.favorites
      result.cookies += part.cookies
      result.passwords += part.passwords
      result.extensions = ImportedExtension.merging(result.extensions, part.extensions)
      // Every profile's "Group N" folders, so Dew Agent names another profile's too.
      result.unnamedFolders += part.unnamedFolders
      // Every profile's workspaces are recorded (`ImportSourcesStore`), so a later import finds each again.
      result.sources.merge(part.sources) { first, _ in first }
      result.spaceSources.merge(part.spaceSources) { first, _ in first }
      result.succeeded.formUnion(part.succeeded)
      for (type, error) in part.failures where result.failures[type] == nil || Self.isAbsence(result.failures[type]!) {
        result.failures[type] = error
      }
    }
    for (type, error) in result.failures where Self.isAbsence(error) && result.succeeded.contains(type) { result.failures[type] = nil }
    return result
  }

  /// A profile doesn't have this kind (nothing to bring), as opposed to a failure.
  static func isAbsence(_ error: BrowserImportError) -> Bool {
    switch error {
    case .notFound, .unsupported: return true
    default: return false
    }
  }

  /// "3 workspaces · 48 pinned pages · 6 favorites · 1,204 history items · 812 cookies".
  public var detailText: String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    func count(_ n: Int, _ singular: String, _ plural: String) -> String? {
      n > 0 ? "\(formatter.string(from: NSNumber(value: n)) ?? "\(n)") \(n == 1 ? singular : plural)" : nil
    }
    return [
      count(workspaces, "workspace", "workspaces"),
      count(pinnedPages, "pinned page", "pinned pages"),
      count(favorites, "favorite", "favorites"),
      count(historyItems, "history item", "history items"),
      count(bookmarks, "bookmark", "bookmarks"),
      count(shelves, "new bookmark folder", "new bookmark folders"),
      count(cookies, "cookie", "cookies"),
      count(passwords, "password", "passwords"),
      // The store's: ones from folders wait on their page (`dew://unpacked-extensions`), not added.
      count(extensions.filter { !$0.isFromFolder }.count, "extension", "extensions"),
    ].compactMap { $0 }.joined(separator: " · ")
  }
}
