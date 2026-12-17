import CryptoKit
import Foundation
import os

/// Each Dew account's data on a Mac in a folder of its own: one account's workspaces never live
/// alongside another account's.
///
/// The Mac's data root (`~/Library/Application Support/Dew`, or `--user-data-dir`) keeps what is the Mac's:
/// the profile lock, the session token's file (automated runs) and `Accounts/`. `Accounts/<folder>/` is one account's
/// data, laid out as the whole root was before accounts had their own (database, favicons, the account's settings in
/// `settings.plist`…), `Accounts/Chromium/` every account's website data (its Chromium profiles, named after its folder),
/// and `Accounts/accounts.json` says which account owns which folder and who is signed in.
///
/// One folder is open at a time (`AccountData`), chosen before the engine starts or opens its profiles. A session for
/// another account never runs on it: the app switches to that account's folder in place (`AccountData.place`).
public struct AccountDataFolders: Sendable {
  public let root: URL
  /// Website data an account switch in this process just let go of (the folder's name): Chromium unloads a profile
  /// lazily, so a folder put aside now leaves it where it is, and the next launch's `prepare` sets it aside
  /// (`setAsideOrphanedWebsiteData`). Set, the engine is running: website data from before accounts still to move
  /// waits for the next launch too.
  public var websiteDataInUse: Set<String> = []
  public var accountsDirectory: URL { root.appendingPathComponent(Self.directoryName, isDirectory: true) }
  /// Every account's website data (Chromium's root, `EngineWiring.engineRoot`): each account's profiles are named after
  /// its folder (`<folder>` and `<folder>.Isolated-…`), since Chromium makes profiles only directly in its root, with
  /// Chromium's Mac-wide files beside them.
  public var websiteDataDirectory: URL { accountsDirectory.appendingPathComponent(Self.websiteDataDirectoryName, isDirectory: true) }
  var registryURL: URL { accountsDirectory.appendingPathComponent(Self.registryFileName) }

  public static let directoryName = "Accounts"
  public static let websiteDataDirectoryName = "Chromium"
  /// Each account's database (`AppServices.databaseURL`).
  public static let databaseFileName = "Dew.sqlite"
  static let registryFileName = "accounts.json"
  /// In each claimed folder: whose it is (`Owner`), so the folder says so itself, and a lost registry is rebuilt.
  static let ownerFileName = "account.json"
  /// The account's own settings (its UserDefaults domain, by absolute path).
  public static let settingsFileName = "settings.plist"
  /// In a folder while the root's data is being moved into it: a registry lost meanwhile is rebuilt with the move still
  /// under way, not finished.
  static let movingMarkerFileName = ".moving-from-root"
  /// A copy into a folder under way (`moveIntoFolder`): renamed to its own name once whole.
  static let partialCopyPrefix = ".copying-"
  /// Where anything the root gets after its data was divided is put aside (`prepare`): only a build without accounts of
  /// their own writes there (a downgrade), and it's no account's to open.
  public static let leftOverDirectoryName = "Left over"
  /// In `Accounts/`: a removed folder is renamed in here first (one rename, out of every account's reach), then
  /// deleted; what a crash or a locked file leaves is emptied by the next `prepare` or removal. Never an account's folder.
  static let removedDirectoryName = ".Removed"
  var removedDirectory: URL { accountsDirectory.appendingPathComponent(Self.removedDirectoryName, isDirectory: true) }
  /// Something removed is still on disk (`deleteRemoved`).
  public var hasRemovedData: Bool {
    !((try? FileManager.default.contentsOfDirectory(atPath: removedDirectory.path)) ?? []).isEmpty
  }
  /// What stays in the root: the Mac's, not an account's. Everything else there is data from before accounts had their
  /// own, moved into a folder at the first launch that divides it (`prepare`). After that, only what a build from before
  /// accounts writes there (`preAccountItems`) is put aside in `Left over/` at each launch; anything else stays. Builds
  /// before this rule put aside every item they didn't list here, a newer Dew's files too, so a new file of the Mac's
  /// goes inside a folder older builds keep (`Accounts/`, as `DataFormatMarker` does) or is listed here.
  /// - The profile lock, the session token (automated runs and dev copies) and the Mac's settings (`--settings-in-profile`).
  /// - `dew` command line control, which is the Mac's whoever is signed in: the answers given to agents
  ///   (`agent-grants.json`, with its seal: `AgentGrantStore.sealFileNames`), the copy of Dew's agent skill (`agent-skills/`), what `dew connect` replaced in agents'
  ///   settings (`agent-backups/`), the commands' catalog for `dew mcp` while Dew is closed (`dew-catalog.json`, and its old name until it's deleted) and
  ///   the socket (`dew.sock`). Unlisted, every launch swept them into `Left over/`, and "Always allow" answers were gone
  ///   at each relaunch. The agents' prompt keys Dew may have pressed (`outside-prompt-presses.json`) too.
  /// - Which Chromium last opened the Mac's data (`EngineDataMarker`, `Engine.json`): read before this sweep, by a build
  ///   whose engine may be too old for it. Swept aside, an older Dew would never see it and open upgraded stores.
  /// - The analytics waiting to be sent (`AnalyticsClient.queueFileName`): read after this sweep, so swept aside, what a
  ///   launch left unsent never went.
  /// - No project's chat folders ("Agent Chats"): the coding agents' runs are the Mac's, and their saved
  ///   folders must stay where Continue looks for them.
  public static let machineItems: Set<String> = Set<String>([directoryName, leftOverDirectoryName, ProfileLock.fileName, tokenFileName,
                                                 settingsFileName, ".DS_Store", AgentGrantStore.fileName,
                                                 DewWire.catalogFileName, DewWire.oldCatalogFileName, DewWire.socketName, EngineDataMarker.fileName,
                                                 AnalyticsClient.queueFileName, DewAgentGuide.skillCopyFolder,
                                                 DewAgentGuide.agentBackupsFolder] + agentItemNames)
    .union(AgentGrantStore.sealFileNames)
  /// Dew's own build's agent items in the root, by name:
  /// a build without them still leaves them where they are, the Mac's, for Dew's own build to find again.
  public static let agentItemNames = ["outside-prompt-presses.json", "Agent Chats"]
  /// What a build from before accounts had their own (published until 2026-11-02) writes in the root: its database,
  /// website data, icons and settings files. Written after the root was divided
  /// (that build opened again), it's no account's: put aside in `Left over/`. Nothing else is: an item a newer Dew keeps
  /// in the root, one this build doesn't know, stays where it is (`DataFormat`'s rule). Dew Agent's items are listed by
  /// their names now (builds from before them update through a release that renamed them: `Config/update-floor`).
  public static let preAccountItems: Set<String> = {
    let databases = [databaseFileName, databaseFileName + "-wal", databaseFileName + "-shm", databaseFileName + "-journal"]
    return Set(databases + [websiteDataDirectoryName, "Favicons", "WorkspaceIcons", "ExtensionIcons", "Backups", "Sessions",
                            "DiagnosticReports", "Diagnostics", "onboarding.json", "commands.json", "extensions.json",
                            "passwords.json", "hints.json", "suggestions.json",
                            "browser-import-report.json", "UnpackedExtensions"]
               + ["DewAgent", "dew-agent-sign-ins.json", "dew-agent-files.log", "dew-agent-hindsight.log"])
  }()
  /// Whether `name` is one of `preAccountItems`, or the SigmaOS cookie import's report under the name that build gave it
  /// (by digest, `EarlierNames.digest`).
  static func isPreAccountItem(_ name: String) -> Bool {
    preAccountItems.contains(name) || EarlierNames.matches(name, "d2b37b6e8f864e377e0d25d559b64ae494207fa49fc6d205bdc976691ae354e0")
  }
  /// The session token's file (`FileDewTokenStore`), for automated runs, other servers and copies with another bundle id.
  public static let tokenFileName = "dew-account.token"
  /// The sites each profile let use the camera or microphone once (`DewEngineCore mediaOriginsFile`).
  public static let mediaOriginsFileName = "dew-media-origins.plist"
  static let log = Logger(subsystem: "com.dewbrowser.macos", category: "accounts")

  public init(root: URL) {
    self.root = root.standardizedFileURL
  }

  public func folderURL(_ name: String) -> URL { accountsDirectory.appendingPathComponent(name, isDirectory: true) }

  // MARK: The registry

  public struct Registry: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey, CaseIterable { case version, folders, signedIn, websiteDataToDelete, foldersToRemove, secretsToDelete }
    public var version = 1
    public var folders: [Folder] = []
    /// The account this Mac is signed in to, with its session token's digest: the token in the store is that account's
    /// only while the digests match (a token saved by a launch that didn't get to say whose it was isn't anyone's yet).
    public var signedIn: Session?
    /// Folders removed from this Mac whose website data is still to delete: `deleteRemoved` deletes it off the main thread
    /// once the engine doesn't have it in use, and `prepare` drops a name once it's gone (never set aside as left over).
    public var websiteDataToDelete: [String]?
    /// Folders whose data goes once no launch has them open (Delete account's "Also remove its data from this Mac"):
    /// removed by the next `prepare`, the one the sign-out's switch runs, or the next launch's after a quit or crash.
    public var foldersToRemove: [String]?
    /// Accounts removed from this Mac whose passwords kept only here and sync keys are still to delete (the app's
    /// Keychain, `AccountDataRemoval`), and This Mac's own data removed with the passwords saved on it
    /// (`thisMacSecrets`): kept until they are, so a crash in between doesn't leave them.
    public var secretsToDelete: [String]?

    public init() {}

    /// The root's data was moved into a folder already (or there was none, and the first folder was made): from then on
    /// anything new in the root is left over, never an account's.
    public var dividedRoot: Bool { folders.contains { $0.state == .ready } }

    public func folder(named name: String) -> Folder? { folders.first { $0.name == name } }
    public func folder(of accountID: String) -> Folder? { folders.first { $0.accountID == accountID && $0.state == .ready } }

    /// The accounts whose data is on this Mac, last used first: every claimed folder, except an account deleted here.
    public var storedAccounts: [StoredAccount] {
      folders.compactMap { folder -> StoredAccount? in
        guard folder.state == .ready, !folder.accountDeleted, let id = folder.accountID, let email = folder.email, !email.isEmpty else { return nil }
        let name = folder.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return StoredAccount(folderName: folder.name, accountID: id, email: email, name: name?.isEmpty == false ? name : nil,
                             signInMethod: folder.signInMethod.flatMap(DewSignInMethod.init(rawValue:)),
                             lastUsed: folder.lastUsed ?? folder.claimed ?? folder.created)
      }
      // Dates are kept to the second: a tie keeps the order of the address.
      .sorted { $0.lastUsed != $1.lastUsed ? $0.lastUsed > $1.lastUsed : $0.email < $1.email }
    }

    /// The folder no account has that a signed-out open would use (`unclaimedFolder`: the data from before accounts
    /// first), never one kept for a session no one placed (`openedForSession`).
    var freeFolderIndex: Int? {
      let free = folders.indices.filter { folders[$0].accountID == nil && folders[$0].state == .ready && folders[$0].openedForSession == nil }
      return free.first { folders[$0].fromBeforeAccounts } ?? free.first
    }

    /// The folder no account has that a signed-out open would use, by name (nil: none).
    public var freeFolderName: String? { freeFolderIndex.map { folders[$0].name } }

    /// This Mac's own data, once it was used without an account (`markUsedWithoutAccount`): the sign-in card's This Mac
    /// row. Nil when there's none, or it was never used.
    public var thisMac: ThisMacData? {
      guard let index = freeFolderIndex, let used = folders[index].lastUsed else { return nil }
      return ThisMacData(folderName: folders[index].name, lastUsed: used)
    }
  }

  public struct Folder: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
      /// The data from before accounts had their own is being moved in (`prepare` finishes it).
      case moving
      case ready
    }
    public var name: String
    /// Nil: no account's yet. The next account signed in here without a folder of its own takes it.
    public var accountID: String?
    public var email: String?
    /// The Mac's data from before accounts had their own (it goes to the first account signed in).
    public var fromBeforeAccounts = false
    public var state: State = .ready
    public var created = Date()
    public var claimed: Date?
    /// No account's yet, but opened for a stored session no launch could place (its token's digest): what that session
    /// did here (pages, website logins) is its own, so only it may take the folder. Any other account, or a signed-out
    /// launch, gets a fresh folder, and this one is put aside (`unclaimedFolder`).
    public var openedForSession: String?
    /// Items of the root's data that neither moved nor copied into this folder: tried again at each launch, into this
    /// folder (never put aside as left over).
    public var unmovedItems: [String] = []
    /// What the sign-in card's list shows of the account while no one is signed in (`AccountData.remember`): its name, how
    /// it last signed in (`DewSignInMethod`'s raw value), and when it was last used here (its session last ended). For
    /// the folder no account has, `lastUsed` says it was used without an account (`markUsedWithoutAccount`).
    public var displayName: String?
    public var signInMethod: String?
    public var lastUsed: Date?
    /// The account was deleted (Settings › Account › Delete account) while its data was open here: the data stays, but it's
    /// no longer listed on the sign-in card (that address signs in to a new account, with a folder of its own).
    public var accountDeleted = false
  }

  /// An account whose data is on this Mac, as the sign-in card lists it (`storedAccounts`).
  public struct StoredAccount: Equatable, Sendable {
    public var folderName: String
    public var accountID: String
    public var email: String
    /// Nil when this Mac never learned it (an account last used before names were kept here).
    public var name: String?
    /// How it last signed in here; nil when unknown.
    public var signInMethod: DewSignInMethod?
    public var lastUsed: Date
  }

  /// This Mac's own data, used without an account (`Registry.thisMac`).
  public struct ThisMacData: Equatable, Sendable {
    public var folderName: String
    public var lastUsed: Date
  }

  public struct Session: Codable, Equatable, Sendable {
    public var accountID: String
    public var email: String
    public var tokenDigest: String
  }

  struct Owner: Codable, Equatable {
    var accountID: String
    var email: String
  }

  public func loadRegistry() -> Registry? {
    guard let data = try? Data(contentsOf: registryURL) else { return nil }
    return try? JSONDecoder.accounts.decode(Registry.self, from: data)
  }

  /// Keeps what the file holds that this build can't read (`KeptJSONFile`): a newer Dew's fields, its folders' too. A
  /// registry this build couldn't read at all (a newer Dew's folder state) is set aside, not written over; `prepare`
  /// rebuilt this one from the folders.
  public func save(_ registry: Registry) throws {
    let folderKeys = Set(Folder.CodingKeys.allCases.map(\.rawValue))
    try KeptJSONFile.save(registry, to: registryURL, knownKeys: Set(Registry.CodingKeys.allCases.map(\.rawValue)),
                          encoder: .accounts, decoder: .accounts, nested: { stored, saving in
      KeptJSONFile.keepUnknownKeys(inListAt: "folders", matchedBy: "name", knownKeys: folderKeys, stored: stored,
                                   saving: &saving)
    })
  }

  /// The session token's digest, as the registry keeps it (never the token).
  public static func digest(token: String) -> String {
    SHA256.hash(data: Data(token.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  // MARK: Launch

  /// What the Mac's session store holds at launch.
  public struct StoredSession: Equatable, Sendable {
    public var tokenDigest: String
    /// The account the Mac's cached profile names (`DewAccount.Profile.userID`), trusted only the first time this
    /// Mac's data is divided: that's how the data goes to the account signed in when the update first runs.
    public var cachedAccountID: String?
    public var cachedEmail: String?

    public init(tokenDigest: String, cachedAccountID: String?, cachedEmail: String?) {
      self.tokenDigest = tokenDigest
      self.cachedAccountID = cachedAccountID
      self.cachedEmail = cachedEmail
    }
  }

  /// Gets the root ready to open a folder: the data from before accounts had their own moves into a folder of its own
  /// (no account's yet), once; an interrupted move is finished; and the registry matches the folders on disk. Safe to
  /// repeat after a crash at any point. `machineSettings`: the Mac's settings domain (its keys are copied into the moved
  /// data's own settings, for the account that takes it).
  ///
  /// An item that won't move is left where it is and logged, never a reason not to open: the next launches put it
  /// aside. Anything the root gets after the move (only a build without accounts of their own writes there) is put aside
  /// in `Left over/`, not given a folder: it's no account's.
  /// `settingsCopied`: called once the Mac's settings are in the moved data's own (`settings.plist`), with what was copied.
  public func prepare(machineSettings: @autoclosure () -> [String: Any]? = nil,
                      settingsCopied: ((_ settings: [String: Any], _ into: URL) -> Void)? = nil) throws -> Registry {
    let fm = FileManager.default
    try fm.createDirectory(at: accountsDirectory, withIntermediateDirectories: true)
    var registry = loadRegistry() ?? Registry()
    reconcile(&registry)
    // Delete account's removal, now that no launch has the folder open (never an account signed in here).
    if let asked = registry.foldersToRemove, !asked.isEmpty {
      var moved: [(name: String, to: URL)] = []
      for name in asked {
        do {
          if let place = try takeAway(name, in: &registry) { moved.append((name, place)) }
        } catch RemoveError.notFound {
          registry.foldersToRemove?.removeAll { $0 == name }
        } catch {
          Self.log.error("account data not removed yet: \(name, privacy: .public): \(String(describing: error), privacy: .public)")
        }
      }
      if registry.foldersToRemove?.isEmpty == true { registry.foldersToRemove = nil }
      do {
        try save(registry)
      } catch {
        // The registry still lists them, and asks again: the folders go back where they were.
        for (name, place) in moved { try? fm.moveItem(at: place, to: folderURL(name)) }
        throw error
      }
    }
    if !registry.dividedRoot, !legacyItems().isEmpty, !registry.folders.contains(where: { $0.state == .moving }) {
      registry.folders.append(Folder(name: UUID().uuidString, fromBeforeAccounts: true, state: .moving))
      try save(registry)
    }
    var cachedMachineSettings: [String: Any]??
    for index in registry.folders.indices where registry.folders[index].state == .moving {
      let folder = folderURL(registry.folders[index].name)
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      let marker = folder.appendingPathComponent(Self.movingMarkerFileName)
      if !fm.fileExists(atPath: marker.path) { try Data().write(to: marker) }
      for item in legacyItems() {
        for path in moveFromRoot(item.lastPathComponent, into: registry.folders[index].name, retrying: false)
        where !registry.folders[index].unmovedItems.contains(path) {
          registry.folders[index].unmovedItems.append(path)
        }
      }
      let resolvedSettings: [String: Any]?
      if let cached = cachedMachineSettings {
        resolvedSettings = cached
      } else {
        let loaded = machineSettings()
        cachedMachineSettings = .some(loaded)
        resolvedSettings = loaded
      }
      if let resolvedSettings {
        let file = folder.appendingPathComponent(Self.settingsFileName)
        Self.copySettings(resolvedSettings, into: file)
        settingsCopied?(resolvedSettings, file)
      }
      registry.folders[index].state = .ready
      try save(registry)
      try? fm.removeItem(at: marker)
    }
    // What didn't move before goes on to its place.
    for index in registry.folders.indices where !registry.folders[index].unmovedItems.isEmpty {
      let name = registry.folders[index].name
      let before = registry.folders[index].unmovedItems
      let prefix = Self.websiteDataDirectoryName + "/"
      let entries = before.filter { $0.hasPrefix(prefix) }
      var still = before.filter { !$0.hasPrefix(prefix) }.flatMap { path in
        // Mid-switch the engine runs on its root: the root's website data waits for the next launch.
        !websiteDataInUse.isEmpty && path == Self.websiteDataDirectoryName ? [path] : moveFromRoot(path, into: name, retrying: true)
      }
      if !entries.isEmpty {
        still += !websiteDataInUse.isEmpty ? entries
          : moveWebsiteDataFromRoot(entries.map { String($0.dropFirst(prefix.count)) }, of: name, retrying: true)
      }
      registry.folders[index].unmovedItems = still
      if registry.folders[index].unmovedItems != before { try? save(registry) }
    }
    setAsideLeftOvers(keeping: Set(registry.folders.flatMap(\.unmovedItems).map { String($0.prefix { $0 != "/" }) }))
    // Website data of a folder removed from this Mac is deleted off the main thread (`deleteRemoved`), never here before
    // the first window: only what's already gone leaves the list. What's left is never set aside (below).
    if let pending = registry.websiteDataToDelete, !pending.isEmpty {
      let still = pending.filter { !websiteData(of: $0).isEmpty }
      if still != pending {
        registry.websiteDataToDelete = still.isEmpty ? nil : still
        try? save(registry)
      }
    }
    setAsideOrphanedWebsiteData(keeping: Set(registry.websiteDataToDelete ?? []))
    return registry
  }

  /// Website data whose account folder is gone (put aside while Chromium might still have had it loaded, or a crash in
  /// the middle of putting it aside) goes to `Left over/<date>/<name>/Chromium/`, a whole profile again, never another
  /// account's.
  /// `keeping`: website data still to delete (`Registry.websiteDataToDelete`): deleted later, never put aside.
  func setAsideOrphanedWebsiteData(keeping: Set<String> = []) {
    let fm = FileManager.default
    let entries = (try? fm.contentsOfDirectory(atPath: websiteDataDirectory.path)) ?? []
    let names = Set(entries.compactMap { entry -> String? in
      let name = String(entry.prefix { $0 != "." })
      return UUID(uuidString: name) != nil ? name : nil
    })
    for name in names.sorted() where !websiteDataInUse.contains(name) && !keeping.contains(name) && !fm.fileExists(atPath: folderURL(name).path) {
      let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
      let chromium = root.appendingPathComponent(Self.leftOverDirectoryName, isDirectory: true).appendingPathComponent(stamp, isDirectory: true)
        .appendingPathComponent(name, isDirectory: true).appendingPathComponent(Self.websiteDataDirectoryName, isDirectory: true)
      for (item, profile) in websiteData(of: name) {
        do {
          try fm.createDirectory(at: chromium, withIntermediateDirectories: true)
          try fm.moveItem(at: item, to: chromium.appendingPathComponent(profile))
          Self.log.notice("put aside website data no account folder has: \(name, privacy: .public)")
        } catch {
          Self.log.error("website data of \(name, privacy: .public) not put aside: \(String(describing: error), privacy: .public)")
        }
      }
    }
  }

  // MARK: Website data

  /// The profiles of an account folder in `websiteDataDirectory` (its shared profile, `<name>`, and the ones of its
  /// workspaces with separate cookies, `<name>.Isolated-…`), with each one's name inside a profile folder of its own
  /// (`Default`, `Isolated-…`).
  func websiteData(of name: String) -> [(item: URL, profile: String)] {
    let items = (try? FileManager.default.contentsOfDirectory(at: websiteDataDirectory, includingPropertiesForKeys: nil)) ?? []
    return items.compactMap { item in
      let entry = item.lastPathComponent
      if entry == name { return (item, "Default") }
      if entry.hasPrefix(name + ".") { return (item, String(entry.dropFirst(name.count + 1))) }
      return nil
    }
  }

  /// One item of the root's data from before accounts to where this build keeps it: the engine's root entry by entry
  /// (`moveWebsiteDataFromRoot`), anything else into the folder `name`. Returns what's still to move, as paths in the
  /// root: tried again at the next launch.
  func moveFromRoot(_ path: String, into name: String, retrying: Bool) -> [String] {
    let item = root.appendingPathComponent(path)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory) else { return [] }
    if path == Self.websiteDataDirectoryName, isDirectory.boolValue {
      return moveWebsiteDataFromRoot(nil, of: name, retrying: retrying)
    }
    return moveIntoFolder(item, folderURL(name)) ? [] : [path]
  }

  /// The engine's root from before accounts (`<root>/Chromium`) into this build's (`websiteDataDirectory`), straight to
  /// where the engine opens each account's profiles (Chromium makes profiles only directly in its root): `Default` as
  /// `<name>`, `Isolated-…` as `<name>.Isolated-…`, the engine's files about them (`engineProfileFiles`) into `<name>`,
  /// and Chromium's Mac-wide files (Local State, component and GPU caches, NativeMessagingHosts, logs) into the new root
  /// as they are, so the engine starts with them as before. Its process-lock links are dropped: they only mean anything
  /// while the Chromium that made them runs, and the profile lock is held. Each entry is one rename (a copy, made whole
  /// before it's put in place, when it won't move), so repeated after a crash it carries on where it stopped.
  /// `entries`: only these (what an earlier launch couldn't move), else all. Returns what's still to move, as paths in
  /// the root (`Chromium/<entry>`).
  ///
  /// An entry whose place is taken: the first time, that's this move's own copy (the entry was locked), so it's done.
  /// `retrying` (a launch has opened the account since), that's what the engine made in its place. A profile the engine
  /// made anew is put aside in `Left over/` and the root's takes its place (it holds the account's logins from before),
  /// staged beside it first (`.staged-<profile>`), so the one in use goes aside only once the root's is out and whole.
  /// A Mac-wide file the engine wrote since stays, and the root's goes to `Left over/` with what's left of its
  /// `Chromium`.
  func moveWebsiteDataFromRoot(_ entries: [String]?, of name: String, retrying: Bool) -> [String] {
    let fm = FileManager.default
    let source = root.appendingPathComponent(Self.websiteDataDirectoryName, isDirectory: true)
    let shared = websiteDataDirectory.appendingPathComponent(name, isDirectory: true)
    do {
      try fm.createDirectory(at: websiteDataDirectory, withIntermediateDirectories: true)
    } catch {
      Self.log.error("website data from before accounts not moved yet: \(String(describing: error), privacy: .public)")
      return (entries ?? [""]).map { $0.isEmpty ? Self.websiteDataDirectoryName : Self.websiteDataDirectoryName + "/" + $0 }
    }
    // The shared profile first: the engine's files about it go inside it, only once it's there.
    let names = (entries ?? ((try? fm.contentsOfDirectory(atPath: source.path)) ?? [])).sorted { a, b in
      a == "Default" ? b != "Default" : b == "Default" ? false : a < b
    }
    var left: [String] = []
    for entry in names where entry != ".DS_Store" {
      let item = source.appendingPathComponent(entry)
      let isProfile = entry == "Default" || entry.hasPrefix("Isolated-")
      let target: URL
      if entry == "Default" {
        target = shared
      } else if entry.hasPrefix("Isolated-") {
        target = websiteDataDirectory.appendingPathComponent(name + "." + entry, isDirectory: true)
      } else {
        target = websiteDataDirectory.appendingPathComponent(entry)
      }
      let staged = websiteDataDirectory.appendingPathComponent(Self.stagedPrefix + target.lastPathComponent, isDirectory: true)
      guard fm.fileExists(atPath: item.path) || (try? fm.destinationOfSymbolicLink(atPath: item.path)) != nil
              || fm.fileExists(atPath: staged.path) else { continue }
      if retrying, isProfile, fm.fileExists(atPath: target.path) || fm.fileExists(atPath: staged.path) {
        if (fm.fileExists(atPath: staged.path) || moveOrCopy(item, to: staged)),
           !fm.fileExists(atPath: target.path) || setAsideStandIn(target, profile: entry, of: name),
           (try? fm.moveItem(at: staged, to: target)) != nil {
          continue
        }
        left.append(Self.websiteDataDirectoryName + "/" + entry)
        continue
      }
      if Self.chromiumProcessLinks.contains(entry) {
        try? fm.removeItem(at: item)
        continue
      }
      let destination: URL
      if Self.engineProfileFiles.contains(entry) {
        // Into the shared profile, once it's there.
        guard !left.contains(Self.websiteDataDirectoryName + "/Default"),
              (try? fm.createDirectory(at: shared, withIntermediateDirectories: true)) != nil else {
          left.append(Self.websiteDataDirectoryName + "/" + entry)
          continue
        }
        destination = shared.appendingPathComponent(entry)
      } else {
        destination = target
      }
      // Taken the first time: this move's own copy (see above). Retrying: what the engine wrote since stays.
      if fm.fileExists(atPath: destination.path) || moveOrCopy(item, to: destination) { continue }
      left.append(Self.websiteDataDirectoryName + "/" + entry)
    }
    if left.isEmpty { Self.log.notice("website data from before accounts moved to \(name, privacy: .public)") }
    let rest = ((try? fm.contentsOfDirectory(atPath: source.path)) ?? []).filter { $0 != ".DS_Store" }
    if rest.isEmpty { try? fm.removeItem(at: source) }
    return left
  }

  /// A profile the engine made for `name` while the root's couldn't move goes to `Left over/<date>/<name>/Chromium/`.
  private func setAsideStandIn(_ item: URL, profile: String, of name: String) -> Bool {
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    let chromium = root.appendingPathComponent(Self.leftOverDirectoryName, isDirectory: true).appendingPathComponent(stamp, isDirectory: true)
      .appendingPathComponent(name, isDirectory: true).appendingPathComponent(Self.websiteDataDirectoryName, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: chromium, withIntermediateDirectories: true)
      try FileManager.default.moveItem(at: item, to: chromium.appendingPathComponent(profile))
      Self.log.notice("put aside a profile made while the one from before accounts couldn't move: \(name, privacy: .public)")
      return true
    } catch {
      Self.log.error("profile of \(name, privacy: .public) not put aside: \(String(describing: error), privacy: .public)")
      return false
    }
  }

  /// The engine's files about a profile's pages: in the engine's root before accounts, in the account's shared profile
  /// now (`DewEngineCore accountFilesPath`).
  static let engineProfileFiles: Set<String> = [mediaOriginsFileName, "Deleted Profiles.plist"]
  /// A profile from before accounts on its way to a place the engine filled meanwhile (`moveWebsiteDataFromRoot`).
  static let stagedPrefix = ".staged-"
  /// Chromium's process-singleton links in its root.
  static let chromiumProcessLinks: Set<String> = ["SingletonLock", "SingletonSocket", "SingletonCookie", "RunningChromeVersion"]

  /// One item of the root's data into `folder`: moved, or, when it can't be moved (a locked file), copied, the root's
  /// left where it is (`moveOrCopy`). False when neither worked (logged).
  private func moveIntoFolder(_ item: URL, _ folder: URL) -> Bool {
    let target = folder.appendingPathComponent(item.lastPathComponent)
    // Moved already by an interrupted move, and written again since (only a build without this one would): the
    // folder's copy stays, the root's is put aside next to it rather than lost.
    let destination = FileManager.default.fileExists(atPath: target.path)
      ? folder.appendingPathComponent(item.lastPathComponent + ".from-root-" + UUID().uuidString.prefix(8)) : target
    return moveOrCopy(item, to: destination)
  }

  /// `item` to `destination`: moved, or, when it can't be moved (a locked file), copied, the original left where it
  /// is. The copy is made under a temporary name beside the destination and renamed into place once whole, so a quit
  /// midway never leaves the account a half copy (the next launch starts the copy again). False when neither worked
  /// (logged).
  private func moveOrCopy(_ item: URL, to destination: URL) -> Bool {
    let fm = FileManager.default
    do {
      try fm.moveItem(at: item, to: destination)
      return true
    } catch {
      let partial = destination.deletingLastPathComponent().appendingPathComponent(Self.partialCopyPrefix + destination.lastPathComponent)
      do {
        try? fm.removeItem(at: partial)
        try fm.copyItem(at: item, to: partial)
        // The copy carries the source's lock (why it couldn't move); the account's own copy mustn't be locked.
        try fm.setAttributes([.immutable: false], ofItemAtPath: partial.path)
        try fm.moveItem(at: partial, to: destination)
        Self.log.notice("copied (couldn't be moved): \(item.lastPathComponent, privacy: .public)")
        return true
      } catch let copyError {
        try? fm.removeItem(at: partial)
        Self.log.error("not moved yet: \(item.lastPathComponent, privacy: .public): \(String(describing: copyError), privacy: .public)")
        return false
      }
    }
  }

  /// What a build from before accounts wrote in the root after its data was divided (`preAccountItems`) goes to
  /// `Left over/<date>/`, logged (`keeping`: items still on their way to a folder). Anything else stays.
  func setAsideLeftOvers(keeping: Set<String> = []) {
    let items = legacyItems().filter { Self.isPreAccountItem($0.lastPathComponent) && !keeping.contains($0.lastPathComponent) }
    guard !items.isEmpty else { return }
    let fm = FileManager.default
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    let aside = root.appendingPathComponent(Self.leftOverDirectoryName, isDirectory: true).appendingPathComponent(stamp, isDirectory: true)
    for item in items {
      do {
        try fm.createDirectory(at: aside, withIntermediateDirectories: true)
        try fm.moveItem(at: item, to: aside.appendingPathComponent(item.lastPathComponent))
        Self.log.notice("put aside, no account's: \(item.lastPathComponent, privacy: .public)")
      } catch {
        Self.log.error("left in the root: \(item.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
      }
    }
  }

  /// The folder this launch opens, and the registry as it stands after choosing it (a claim, a session recorded).
  /// - A session the registry knows (the token's digest matches): its account's folder, or, for an account without one
  ///   here yet, the folder no account has.
  /// - The first launch that divides this Mac's data, signed in: the account the cached profile names takes the data.
  /// - Signed out, or a session no one has said whose it is yet: the folder no account has (the check-in places it).
  public func folderForLaunch(_ session: StoredSession?, registry: inout Registry) throws -> Folder {
    if let session {
      if let known = registry.signedIn, known.tokenDigest == session.tokenDigest {
        return try folder(for: known.accountID, email: known.email, registry: &registry)
      }
      let dividedBefore = registry.folders.contains { $0.accountID != nil }
      if !dividedBefore, let id = session.cachedAccountID, !id.isEmpty {
        registry.signedIn = Session(accountID: id, email: session.cachedEmail ?? "", tokenDigest: session.tokenDigest)
        return try folder(for: id, email: session.cachedEmail ?? "", registry: &registry)
      }
    }
    // Nobody this Mac knows of is signed in: a session from an earlier launch is no one's any more.
    if session == nil, registry.signedIn != nil {
      registry.signedIn = nil
      try save(registry)
    }
    // A session no one has placed yet runs on the folder no account has, which only it may take afterwards.
    return try unclaimedFolder(&registry, for: session?.tokenDigest, mark: session != nil)
  }

  /// `accountID`'s folder, or the unclaimed one, claimed for it.
  func folder(for accountID: String, email: String, registry: inout Registry) throws -> Folder {
    if let own = registry.folder(of: accountID) { return own }
    let free = try unclaimedFolder(&registry, for: registry.signedIn?.accountID == accountID ? registry.signedIn?.tokenDigest : nil)
    return try claim(free.name, accountID: accountID, email: email, registry: &registry)
  }

  /// The folder no account has: the Mac's data from before accounts had their own while it's there, else a new, empty
  /// one. There is at most one (each claim takes it; the next one is made when needed). One that was opened for another
  /// unplaced session (`openedForSession`) isn't given to anyone else: it's put aside, and a fresh one made. `mark`: this
  /// launch opens it for the session `digest`.
  func unclaimedFolder(_ registry: inout Registry, for digest: String?, mark: Bool = false) throws -> Folder {
    var free = registry.folders.filter { $0.accountID == nil && $0.state == .ready }
    var changed = false
    for used in free where used.openedForSession != nil && used.openedForSession != digest {
      // One that can't be put aside stays listed with its mark (never handed out), and is tried again next time.
      free.removeAll { $0.name == used.name }
      guard putAside(used.name) else { continue }
      registry.folders.removeAll { $0.name == used.name }
      changed = true
    }
    var folder: Folder
    if let existing = free.first(where: \.fromBeforeAccounts) ?? free.first {
      folder = existing
    } else {
      folder = Folder(name: UUID().uuidString)
      try FileManager.default.createDirectory(at: folderURL(folder.name), withIntermediateDirectories: true)
      registry.folders.append(folder)
      changed = true
    }
    // Not the Mac's data from before accounts: that goes to the first account placed, whoever used it (rule).
    if mark, !folder.fromBeforeAccounts, folder.openedForSession == nil, let digest, let index = registry.folders.firstIndex(where: { $0.name == folder.name }) {
      registry.folders[index].openedForSession = digest
      folder = registry.folders[index]
      changed = true
    }
    if changed { try save(registry) }
    return folder
  }

  /// A folder no account may have goes to `Left over/<date>/` (kept, out of every account's reach), logged. False when
  /// it couldn't be moved.
  func putAside(_ name: String) -> Bool {
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    let aside = root.appendingPathComponent(Self.leftOverDirectoryName, isDirectory: true).appendingPathComponent(stamp, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
      try FileManager.default.moveItem(at: folderURL(name), to: aside.appendingPathComponent(name))
      Self.log.notice("put aside a folder another session used: \(name, privacy: .public)")
      // Its website data goes with it, as a profile of its own again (`<name>/Chromium/Default`, `…/Isolated-…`), unless
      // Chromium may still have it loaded (an account switch just let go of it): then the next launch does.
      guard !websiteDataInUse.contains(name) else {
        Self.log.notice("website data of \(name, privacy: .public) put aside at the next launch (just let go of)")
        return true
      }
      let chromium = aside.appendingPathComponent(name).appendingPathComponent(Self.websiteDataDirectoryName, isDirectory: true)
      for (item, profile) in websiteData(of: name) {
        do {
          try FileManager.default.createDirectory(at: chromium, withIntermediateDirectories: true)
          try FileManager.default.moveItem(at: item, to: chromium.appendingPathComponent(profile))
        } catch {
          Self.log.error("website data of \(name, privacy: .public) not put aside: \(String(describing: error), privacy: .public)")
        }
      }
      return true
    } catch {
      Self.log.error("couldn't put aside \(name, privacy: .public): \(String(describing: error), privacy: .public)")
      return false
    }
  }

  /// `name` becomes `accountID`'s: the folder says so (`account.json`), then the registry.
  func claim(_ name: String, accountID: String, email: String, registry: inout Registry) throws -> Folder {
    // A folder is never given to a second account.
    guard let index = registry.folders.firstIndex(where: { $0.name == name }),
          registry.folders[index].accountID == nil || registry.folders[index].accountID == accountID else {
      throw CocoaError(.fileWriteNoPermission)
    }
    let owner = Owner(accountID: accountID, email: email)
    let ownerFile = folderURL(name).appendingPathComponent(Self.ownerFileName)
    try JSONEncoder.accounts.encode(owner).write(to: ownerFile, options: .atomic)
    var claimed = registry
    // Used without an account isn't when the account last used it: it's listed by when it was claimed.
    if claimed.folders[index].accountID == nil { claimed.folders[index].lastUsed = nil }
    claimed.folders[index].accountID = accountID
    claimed.folders[index].email = email
    claimed.folders[index].claimed = Date()
    claimed.folders[index].openedForSession = nil
    // Back on this Mac: Keychain items a removal of it didn't get to are this account's own again.
    claimed.secretsToDelete?.removeAll { $0 == accountID }
    if claimed.secretsToDelete?.isEmpty == true { claimed.secretsToDelete = nil }
    do {
      try save(claimed)
    } catch {
      // Not the account's after all: the folder mustn't say it is.
      try? FileManager.default.removeItem(at: ownerFile)
      throw error
    }
    registry = claimed
    return registry.folders[index]
  }

  // MARK: Removing an account's data

  /// Removes an account's data, or This Mac's own (`Registry.thisMac`), from this Mac (the sign-in card's Remove from
  /// this Mac): its folder is renamed into
  /// `.Removed/` (one rename: a crash or a file that won't delete never leaves half a folder an account could open), then
  /// the registry no longer lists it and notes its website data and Keychain items still to delete. Never the data open
  /// now (`openFolder`) or an account signed in here. Quick: the deleting is `deleteRemoved` (any thread) and the app's
  /// Keychain (`Registry.secretsToDelete`).
  public func removeAccount(folderNamed name: String, openFolder: String?) throws {
    guard name != openFolder else { throw RemoveError.open }
    var registry = loadRegistry() ?? Registry()
    reconcile(&registry)
    let moved = try takeAway(name, in: &registry)
    do {
      try save(registry)
    } catch {
      // The registry still lists it: the folder goes back where it was.
      if let moved { try? FileManager.default.moveItem(at: moved, to: folderURL(name)) }
      throw error
    }
    Self.log.notice("removed an account's data from this Mac: \(name, privacy: .public)")
  }

  /// The folder `name` out of the registry and into `.Removed/`, its website data and its secrets noted to delete: the
  /// logins saved on it without an account (`thisMacSecrets`), and an account's.
  /// Throws, changing nothing, when it isn't listed, is kept for a session no one placed, is signed in, or won't move.
  /// Where the folder went (nil: it was gone).
  @discardableResult
  func takeAway(_ name: String, in registry: inout Registry) throws -> URL? {
    guard let folder = registry.folder(named: name), folder.accountID != nil || folder.openedForSession == nil else { throw RemoveError.notFound }
    let accountID = folder.accountID
    guard accountID == nil || registry.signedIn?.accountID != accountID else { throw RemoveError.signedIn }
    let fm = FileManager.default
    var moved: URL?
    if fm.fileExists(atPath: folderURL(name).path) {
      try fm.createDirectory(at: removedDirectory, withIntermediateDirectories: true)
      let place = removedDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      try fm.moveItem(at: folderURL(name), to: place)
      moved = place
    }
    registry.folders.removeAll { $0.name == name }
    registry.foldersToRemove?.removeAll { $0 == name }
    registry.websiteDataToDelete = (registry.websiteDataToDelete ?? []).filter { $0 != name } + [name]
    // The logins saved on it without an account, which an account that took it adopts only at its first password use,
    // then the account's own.
    let secrets = [Self.thisMacSecrets(folderNamed: name)] + (accountID.map { [$0] } ?? [])
    registry.secretsToDelete = (registry.secretsToDelete ?? []).filter { !secrets.contains($0) } + secrets
    return moved
  }

  /// `Registry.secretsToDelete`'s entry for the logins saved on a folder no account had (This Mac's own), by its name. An
  /// account's entry is its id, which never has this form.
  public static func thisMacSecrets(folderNamed name: String) -> String { "this-mac:\(name)" }

  /// The folder a `thisMacSecrets` entry names; nil for an account's.
  public static func thisMacFolder(ofSecrets entry: String) -> String? {
    entry.hasPrefix("this-mac:") ? String(entry.dropFirst("this-mac:".count)) : nil
  }

  /// This Mac's own data was used without an account (the browser opened on it signed out, after Skip for now): the
  /// sign-in card lists it as This Mac from then on (`Registry.thisMac`). Written once; nothing when there's no such
  /// folder.
  public func markUsedWithoutAccount(_ registry: inout Registry) {
    guard let index = registry.freeFolderIndex, registry.folders[index].lastUsed == nil else { return }
    var marked = registry
    marked.folders[index].lastUsed = Date()
    do {
      try save(marked)
      registry = marked
    } catch {
      Self.log.error("this Mac's data not marked used: \(String(describing: error), privacy: .public)")
    }
  }

  /// `folderNamed`: only if that's the folder (the data open when Skip for now was chosen).
  public func markUsedWithoutAccount(folderNamed name: String? = nil) {
    var registry = loadRegistry() ?? Registry()
    reconcile(&registry)
    guard name == nil || registry.freeFolderName == name else { return }
    markUsedWithoutAccount(&registry)
  }

  /// Marks This Mac's own data used (`markUsedWithoutAccount`) once Skip for now was chosen on it: `skippedKey` on in its
  /// own settings (read from the file, no preferences round trip at launch), or `skippedOnMac` (a build from before the
  /// skip was kept per folder kept it in the Mac's settings). Nothing once it's marked.
  public func markUsedWithoutAccount(_ registry: inout Registry, skippedKey: String, skippedOnMac: Bool) {
    guard let index = registry.freeFolderIndex, registry.folders[index].lastUsed == nil else { return }
    let file = folderURL(registry.folders[index].name).appendingPathComponent(Self.settingsFileName)
    let settings = (try? Data(contentsOf: file)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    guard skippedOnMac || settings?[skippedKey] as? Bool == true else { return }
    markUsedWithoutAccount(&registry)
  }

  /// Deletes what removals left on disk: `.Removed/` and the website data still to delete that the engine doesn't have
  /// in use. Writes no registry: the next `prepare` drops the website data that's gone from its list. Any thread.
  public func deleteRemoved() {
    let fm = FileManager.default
    for item in (try? fm.contentsOfDirectory(at: removedDirectory, includingPropertiesForKeys: nil)) ?? [] {
      do { try fm.removeItem(at: item) } catch {
        Self.log.error("removed data not deleted yet: \(String(describing: error), privacy: .public)")
      }
    }
    for name in loadRegistry()?.websiteDataToDelete ?? [] where !websiteDataInUse.contains(name) { _ = deleteWebsiteData(of: name) }
  }

  /// The accounts whose Keychain items are still to delete (`Registry.secretsToDelete`), except one that's back on this
  /// Mac (a folder of its own, or signed in): its items are its own again, and it's dropped from the list.
  public func secretsStillToDelete() -> [String] {
    guard var registry = loadRegistry(), let pending = registry.secretsToDelete else { return [] }
    let still = pending.filter { id in registry.folder(of: id) == nil && registry.signedIn?.accountID != id }
    if still != pending {
      registry.secretsToDelete = still.isEmpty ? nil : still
      try? save(registry)
    }
    return still
  }

  /// The app deleted these accounts' Keychain items (`Registry.secretsToDelete`).
  public func secretsDeleted(_ accountIDs: [String]) {
    guard var registry = loadRegistry(), let pending = registry.secretsToDelete else { return }
    let still = pending.filter { !accountIDs.contains($0) }
    registry.secretsToDelete = still.isEmpty ? nil : still
    try? save(registry)
  }

  public enum RemoveError: Error, Equatable {
    case notFound
    /// The account is signed in here (its data may be open).
    case signedIn
    /// It's the data open now.
    case open
  }

  /// Deletes a folder's website data (its profiles in `websiteDataDirectory`). False when some of it is left.
  func deleteWebsiteData(of name: String) -> Bool {
    var whole = true
    for (item, _) in websiteData(of: name) {
      do {
        try FileManager.default.removeItem(at: item)
      } catch {
        whole = false
        Self.log.error("website data of \(name, privacy: .public) not deleted: \(String(describing: error), privacy: .public)")
      }
    }
    return whole
  }

  // MARK: Disk

  /// The root's items that are an account's data from before accounts had their own.
  func legacyItems() -> [URL] {
    let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    return items.filter { !Self.machineItems.contains($0.lastPathComponent) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  /// The registry follows the folders on disk: a folder it doesn't list (a crash after making it, a lost registry) is
  /// listed, with the owner the folder names; a listed folder that's gone is dropped, and so is a session for an account
  /// that has none.
  func reconcile(_ registry: inout Registry) {
    let fm = FileManager.default
    let names = Set(((try? fm.contentsOfDirectory(at: accountsDirectory, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
      .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        && ![Self.websiteDataDirectoryName, Self.removedDirectoryName].contains($0.lastPathComponent) }
      .map(\.lastPathComponent))
    registry.folders.removeAll { !names.contains($0.name) && $0.state == .ready }
    for name in names.sorted() where registry.folder(named: name) == nil {
      let owner = (try? Data(contentsOf: folderURL(name).appendingPathComponent(Self.ownerFileName)))
        .flatMap { try? JSONDecoder.accounts.decode(Owner.self, from: $0) }
      // A move from the root that was under way when the registry was lost carries on.
      let moving = fm.fileExists(atPath: folderURL(name).appendingPathComponent(Self.movingMarkerFileName).path)
      registry.folders.append(Folder(name: name, accountID: owner?.accountID, email: owner?.email, fromBeforeAccounts: moving,
                                     state: moving ? .moving : .ready))
    }
    // Two folders claimed for one account (only a hand-made mix-up): the first listed stays, the other isn't opened.
    var seen = Set<String>()
    registry.folders = registry.folders.filter { folder in folder.accountID.map { seen.insert($0).inserted } ?? true }
  }

  /// The Mac's settings, copied into a folder's own (keys it already has are kept: a repeated copy changes nothing).
  static func copySettings(_ settings: [String: Any], into file: URL) {
    guard !settings.isEmpty, let defaults = UserDefaults(suiteName: file.standardizedFileURL.path) else { return }
    for (key, value) in settings where defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
    defaults.synchronize()
  }
}

extension AccountDataFolders.Folder {
  enum CodingKeys: String, CodingKey, CaseIterable {
    case name, accountID, email, fromBeforeAccounts, state, created, claimed, openedForSession, unmovedItems, displayName, signInMethod, lastUsed,
         accountDeleted
  }

  /// Fields a registry from an earlier build doesn't have take their defaults.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(name: try c.decode(String.self, forKey: .name),
              accountID: try c.decodeIfPresent(String.self, forKey: .accountID),
              email: try c.decodeIfPresent(String.self, forKey: .email),
              fromBeforeAccounts: try c.decodeIfPresent(Bool.self, forKey: .fromBeforeAccounts) ?? false,
              state: try c.decodeIfPresent(State.self, forKey: .state) ?? .ready,
              created: try c.decodeIfPresent(Date.self, forKey: .created) ?? Date(),
              claimed: try c.decodeIfPresent(Date.self, forKey: .claimed),
              openedForSession: try c.decodeIfPresent(String.self, forKey: .openedForSession),
              unmovedItems: try c.decodeIfPresent([String].self, forKey: .unmovedItems) ?? [],
              displayName: try c.decodeIfPresent(String.self, forKey: .displayName),
              signInMethod: try c.decodeIfPresent(String.self, forKey: .signInMethod),
              lastUsed: try c.decodeIfPresent(Date.self, forKey: .lastUsed),
              accountDeleted: try c.decodeIfPresent(Bool.self, forKey: .accountDeleted) ?? false)
  }
}

/// The Mac's own settings, whoever is signed in: what stays in the Mac's domain once the data from before accounts took
/// the rest.
public enum MachineSettings {
  /// The server's name for this Mac and profile (`BackendWiring.deviceID`).
  public static let deviceIDKey = "deviceID"
  /// The permission guide's "Quit & Reopen" note for the launch after (`PermissionResume`).
  public static let permissionResumeKey = "permissionGuide.resume"
  /// The Dock icon picked in Settings › App icon (`AppIconController`): the Mac's, whoever is signed in.
  public static let appIconKey = "appIcon"
  /// The picture Dew put on its own bundle for Finder and Spotlight (`AppIconBundleIcon`): the Mac's, as the bundle is.
  public static let appIconOnBundleKey = "appIconOnBundle"

  /// The sign-in, the device id, the first-launch intro, what's new, crash records and the crash note, a pending browser
  /// import, the permission guide's relaunch note, the app icon and the one on Dew's bundle, whether WebKit stores were
  /// made (`RoutingEngine`), the quiet after a Not now to turning on AI agents (`AgentSwitchGate`),
  /// analytics' own (`AnalyticsClient.Keys`), and the system's and Sparkle's. Every key read from the Mac's settings is
  /// one of these, or the move deletes it from where it's read (`AccountDataTests`).
  public static func isMachineKey(_ key: String) -> Bool {
    let exact: Set<String> = [deviceIDKey, FirstLaunchIntroStore.playedKey, WhatsNewSchedule.lastSeenBuildKey, permissionResumeKey, appIconKey,
                              appIconOnBundleKey,
                              NightlyUpdates.key, NightlyUpdates.chosenKey, RoutingEngine.storesUsedKey,
                              AgentSwitchGate.quietUntilKey, AgentSwitchGate.declinedBeforeKey]
    let prefixes = [DewAccount.defaultsPrefix, "crashReports.", "crashNote.", "browserImport.", "analytics.", "SU", "NS", "Apple", "com.apple."]
    return exact.contains(key) || prefixes.contains { key.hasPrefix($0) }
  }

  /// After the move copied the Mac's settings into the folder that took the data: the account's keys go from the Mac's
  /// domain (never read there again, and another person's settings shouldn't stay behind). Only keys the folder's
  /// settings hold go.
  public static func removeAccountKeys(_ copied: [String: Any], from machine: UserDefaults, keptIn account: UserDefaults) {
    for key in copied.keys where !isMachineKey(key) && account.object(forKey: key) != nil { machine.removeObject(forKey: key) }
  }
}

/// How a session for an account is placed against the data a launch has open.
public enum AccountSessionPlacement: Equatable, Sendable {
  /// The open data is (now) that account's: the session runs here.
  case here
  /// The open data is another account's: the session runs in a launch of its own, on its account's folder.
  case elsewhere
  /// The folders couldn't be written (disk full, permissions): the session can't be placed, here or in another launch
  /// (that launch couldn't tell whose it is). It isn't used; nothing relaunches.
  case unavailable
}

/// The account folder this launch has open: the one place that says which account owns the data the app reads and
/// writes (`ownerID`), and where a session for an account goes (`place`). Built before the engine starts; nil in
/// launches whose data isn't divided by account (automated runs, `--account-data=off`).
@MainActor
public final class AccountData {
  public let folders: AccountDataFolders
  public let folderName: String
  /// The open folder: everything an account keeps on the Mac lives under it.
  public let folder: URL
  /// The account that owns the open data. Nil: no account's yet (signed out, or a session not yet placed); nothing
  /// that belongs to an account (its cloud session) is read or written for it then.
  public private(set) var ownerID: String? {
    didSet {
      passwordScope.accountID = ownerID
      ownerDidChange?()
    }
  }
  /// The account that owned the open data when this launch opened it (nil: no account's yet, such as the Mac's data from
  /// before accounts): an account that takes the data later finds auto-sync off unless it was on for it
  /// (`SyncService.accountSeen`).
  public let ownerAtLaunch: String?
  /// Whose saved passwords the Keychain store reads and writes (each account's own; `KeychainPasswordStore`).
  public nonisolated let passwordScope: PasswordAccountScope

  /// A session went elsewhere (`place` said so, and the session is stored): the app switches to its data.
  public var openElsewhere: (() -> Void)?
  /// Signed out from the app (Log out): the app switches to no account's data.
  public var signedOutByUser: (() -> Void)?
  /// An account took the open folder in this launch (what was read for no one, such as saved passwords, is read again).
  public var ownerDidChange: (() -> Void)?

  public init(folders: AccountDataFolders, folder: AccountDataFolders.Folder) {
    self.folders = folders
    folderName = folder.name
    self.folder = folders.folderURL(folder.name)
    ownerID = folder.accountID
    ownerAtLaunch = folder.accountID
    // The account that takes the Mac's data from before accounts takes the passwords saved before then too, and the one
    // that takes this folder takes those saved here without an account.
    passwordScope = PasswordAccountScope(accountID: folder.accountID, adoptsUnscopedItems: folder.fromBeforeAccounts, folderName: folder.name)
  }

  /// The account's own settings (a UserDefaults domain in its folder, by absolute path).
  public var settingsSuiteName: String { folder.appendingPathComponent(AccountDataFolders.settingsFileName).standardizedFileURL.path }

  public func owns(_ accountID: String?) -> Bool { accountID != nil && ownerID == accountID }

  /// A session for `accountID` (a sign-in's answer, or a check-in naming the stored session's account) is about to be
  /// used. The open data is that account's, or no account's while the account has no folder here (it takes this one):
  /// `.here`. Otherwise `.elsewhere`. Either way the registry now says the Mac is signed in to it, under `token`'s
  /// digest, so the next launch opens its folder once that token is the one stored.
  public func place(accountID: String, email: String, token: String) -> AccountSessionPlacement {
    var registry = folders.loadRegistry() ?? AccountDataFolders.Registry()
    folders.reconcile(&registry)
    registry.signedIn = .init(accountID: accountID, email: email, tokenDigest: AccountDataFolders.digest(token: token))
    if ownerID == accountID {
      // Its own data: it runs here even if the registry can't say so (the next launch then places it again).
      do { try folders.save(registry) } catch { AccountDataFolders.log.error("signed-in account not recorded: \(String(describing: error), privacy: .public)") }
      return .here
    }
    // A folder opened for another session that no one placed is that session's to take (`openedForSession`).
    let mark = registry.folder(named: folderName)?.openedForSession
    do {
      if ownerID == nil, registry.folder(of: accountID) == nil, mark == nil || mark == AccountDataFolders.digest(token: token) {
        _ = try folders.claim(folderName, accountID: accountID, email: email, registry: &registry)
        ownerID = accountID
        return .here
      }
      try folders.save(registry)
      return .elsewhere
    } catch {
      AccountDataFolders.log.error("session not placed: \(String(describing: error), privacy: .public)")
      return .unavailable
    }
  }

  /// Whether a sign-in as `email` would open other data than the open folder (a switch, which stops the downloads in
  /// progress): the folder is another account's, or no account's while that account has a folder of its own here, or
  /// it's kept for another session (`openedForSession`). Asked before the server says which account it is, so by the
  /// address the registry keeps; an address it doesn't know is a new account here (it takes a folder no account has).
  public func signInOpensOtherData(email: String) -> Bool {
    let registry = folders.loadRegistry() ?? AccountDataFolders.Registry()
    let address = email.lowercased()
    if ownerID != nil { return registry.folder(named: folderName)?.email?.lowercased() != address }
    if registry.folder(named: folderName)?.openedForSession != nil { return true }
    return registry.folders.contains { $0.state == .ready && $0.accountID != nil && $0.email?.lowercased() == address }
  }

  /// The session ended (`byUser`: Log out): the Mac is signed in to no one. Log out opens no account's data in place;
  /// a session the server ended keeps the card over this account's data until someone signs in.
  public func signedOut(byUser: Bool) {
    if var registry = folders.loadRegistry() {
      var changed = registry.signedIn != nil
      registry.signedIn = nil
      // The account whose data is open was last used now: first on the sign-in card's list.
      if let ownerID, let index = registry.folders.firstIndex(where: { $0.accountID == ownerID && $0.state == .ready }) {
        registry.folders[index].lastUsed = Date()
        changed = true
      }
      if changed { try? folders.save(registry) }
    }
    if byUser { signedOutByUser?() }
  }

  /// What the sign-in card shows of an account while no one is signed in (`AccountDataFolders.StoredAccount`), kept with
  /// its folder here: written only when it changed. Nothing for an account without a folder on this Mac.
  public func remember(accountID: String, name: String, method: DewSignInMethod?) {
    var registry = folders.loadRegistry() ?? AccountDataFolders.Registry()
    guard let index = registry.folders.firstIndex(where: { $0.accountID == accountID && $0.state == .ready }) else { return }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    var folder = registry.folders[index]
    if !trimmed.isEmpty { folder.displayName = trimmed }
    if let method { folder.signInMethod = method.rawValue }
    guard folder != registry.folders[index] else { return }
    registry.folders[index] = folder
    do { try folders.save(registry) } catch { AccountDataFolders.log.error("account's name not kept: \(String(describing: error), privacy: .public)") }
  }

  /// The account was deleted (Delete account): no longer listed on the sign-in card. Its data stays on this Mac, or with
  /// `removeHere` goes once no launch has it open (`Registry.foldersToRemove`, the sign-out's switch).
  public func accountWasDeleted(_ accountID: String, removeHere: Bool = false) {
    guard var registry = folders.loadRegistry(),
          let index = registry.folders.firstIndex(where: { $0.accountID == accountID }) else { return }
    registry.folders[index].accountDeleted = true
    if removeHere {
      let name = registry.folders[index].name
      registry.foldersToRemove = (registry.foldersToRemove ?? []).filter { $0 != name } + [name]
    }
    try? folders.save(registry)
  }

  /// The sign-in card's list: the accounts whose data is on this Mac, last used first.
  public var storedAccounts: [AccountDataFolders.StoredAccount] {
    var registry = folders.loadRegistry() ?? AccountDataFolders.Registry()
    folders.reconcile(&registry)
    return registry.storedAccounts
  }

  /// The list's This Mac row: this Mac's own data, once used without an account (`Registry.thisMac`).
  public var thisMac: AccountDataFolders.ThisMacData? {
    var registry = folders.loadRegistry() ?? AccountDataFolders.Registry()
    folders.reconcile(&registry)
    return registry.thisMac
  }

}

private extension JSONEncoder {
  static var accounts: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }
}

private extension JSONDecoder {
  static var accounts: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }
}
