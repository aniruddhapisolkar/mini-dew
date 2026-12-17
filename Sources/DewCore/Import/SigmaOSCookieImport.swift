import Foundation

/// A WebKit cookie store of SigmaOS and the Chromium profile its cookies go to.
public struct SigmaOSCookieSource: Sendable, Equatable {
  public enum Store: Sendable, Hashable {
    /// The account's shared store (`Documents/DataStores/<userId>/WebsiteData/cookies.cookies`), or WebKit's default
    /// store when SigmaOS ran signed out.
    case userDefault
    /// A "separate cookies" workspace (`Documents/DataStores/<userId>/<workspaceId>/WebsiteData/cookies.cookies`).
    case workspace(UUID)
  }

  public var store: Store
  public var file: URL
  public var profile: ProfileKind
}

/// Which SigmaOS stores to read and where each one goes (docs/cookies.md "SigmaOS → profiles").
///
/// SigmaOS gave every account one shared store and every workspace with `separateCookies` its own store, keyed by the
/// workspace UUID, each in a cookie file of its own (docs/cookies.md "Store locations"). Private workspaces used
/// non-persistent stores (nothing to import). The SigmaOS import keeps workspace UUIDs, and Dew keys a
/// separate-cookies workspace's profile by that UUID (`Workspace.persistentProfile` → `.isolated(id: uuidString)`), so
/// a store maps to the profile of the library workspace with the same id. Private workspaces have no persistent profile
/// (nil): their stores are skipped.
public struct SigmaOSCookieImportPlan: Sendable, Equatable {
  public var sources: [SigmaOSCookieSource] = []
  /// The account whose stores are read (nil: signed out, WebKit's default store).
  public var userID: UUID?
  /// Workspace stores on disk whose workspace isn't a separate-cookies workspace (anymore) in SigmaOS's store or has
  /// no isolated profile in the library (deleted, private, cookies no longer separate). SigmaOS didn't use them.
  public var skippedWorkspaceStores = 0
  /// Separate-cookies workspaces of SigmaOS's store without a cookie file (never loaded a page).
  public var missingWorkspaceStores = 0
  /// Several account directories were found and the store gave no account: the most recently written one was used.
  public var guessedAccount = false

  public init() {}

  /// - Parameters:
  ///   - containerDataDirectory: `~/Library/Containers/<SigmaOS's bundle id>/Data`.
  ///   - userID: The account read from SigmaOS's Core Data store (`SigmaOSSnapshot.userID`); nil to discover it.
  ///   - sigmaOSWorkspaces: the workspaces in SigmaOS's store, when it could be read: only their separate-cookies,
  ///     non-private workspaces had a store in use.
  ///   - libraryProfiles: Persistent profile of every workspace (active and archived) in Dew's library; private
  ///     workspaces have none (absent).
  public static func make(containerDataDirectory: URL, userID: UUID?, sigmaOSWorkspaces: [SigmaOSWorkspace]?,
                          libraryProfiles: [UUID: ProfileKind], fileManager: FileManager = .default) -> SigmaOSCookieImportPlan {
    var plan = SigmaOSCookieImportPlan()
    let dataStores = containerDataDirectory.appendingPathComponent("Documents/DataStores", isDirectory: true)
    func exists(_ url: URL) -> Bool { fileManager.fileExists(atPath: url.path) }
    var user = userID
    if user == nil {
      let candidates = uuidDirectories(in: dataStores, fileManager: fileManager).filter {
        exists(dataStores.appendingPathComponent("\($0.uuidString)/WebsiteData/cookies.cookies"))
      }
      if candidates.count > 1 { plan.guessedAccount = true }
      user = candidates.max { modificationDate(of: cookieFile(dataStores, $0, nil), fileManager) < modificationDate(of: cookieFile(dataStores, $1, nil), fileManager) }
    }
    plan.userID = user

    if let user, exists(cookieFile(dataStores, user, nil)) {
      plan.sources.append(SigmaOSCookieSource(store: .userDefault, file: cookieFile(dataStores, user, nil), profile: .shared))
    } else if let file = WebKitCookieStores.defaultStoreFiles(home: containerDataDirectory, bundleID: SigmaOSStoreLocator.releaseBundleID).first(where: exists) {
      plan.sources.append(SigmaOSCookieSource(store: .userDefault, file: file, profile: .shared))
    }

    guard let user else { return plan }
    let separate = sigmaOSWorkspaces.map { Set($0.filter { $0.separateCookies && !$0.isPrivate }.map(\.id)) }
    var seen = Set<UUID>()
    for workspaceID in uuidDirectories(in: dataStores.appendingPathComponent(user.uuidString, isDirectory: true), fileManager: fileManager) {
      let file = cookieFile(dataStores, user, workspaceID)
      guard exists(file) else { continue }
      seen.insert(workspaceID)
      let expected = ProfileKind.isolated(id: workspaceID.uuidString)
      guard separate?.contains(workspaceID) ?? true, libraryProfiles[workspaceID] == expected else {
        plan.skippedWorkspaceStores += 1
        continue
      }
      plan.sources.append(SigmaOSCookieSource(store: .workspace(workspaceID), file: file, profile: expected))
    }
    plan.missingWorkspaceStores = separate.map { $0.subtracting(seen).count } ?? 0
    return plan
  }

  private static func cookieFile(_ dataStores: URL, _ user: UUID, _ workspace: UUID?) -> URL {
    var url = dataStores.appendingPathComponent(user.uuidString, isDirectory: true)
    if let workspace { url.appendPathComponent(workspace.uuidString, isDirectory: true) }
    return url.appendingPathComponent("WebsiteData/cookies.cookies", isDirectory: false)
  }

  /// Subdirectories named like a UUID, sorted for a stable order.
  private static func uuidDirectories(in directory: URL, fileManager: FileManager) -> [UUID] {
    let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.compactMap(UUID.init(uuidString:)).sorted { $0.uuidString < $1.uuidString }
  }

  private static func modificationDate(of url: URL, _ fileManager: FileManager) -> Date {
    ((try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date) ?? .distantPast
  }
}

/// Imports SigmaOS cookies into the engine's profiles (WebKit → model → Chromium). Counts only are reported.
@MainActor
public struct SigmaOSCookieImporter {
  /// Per-store result. `profile` is "shared" or "workspace" (never an id, name or domain).
  public struct StoreResult: Sendable, Equatable, Codable {
    public var profile: String
    /// Cookies in the file.
    public var found = 0
    public var conversion = CookieConversionReport()
    /// Cookies the engine stored.
    public var imported = 0
    /// Accepted by the conversion rules but refused by the engine (e.g. a domain cookie on a public suffix).
    public var rejectedByEngine = 0
    /// The file couldn't be read or isn't a binarycookies file.
    public var unreadable = false
  }

  public struct Summary: Sendable, Equatable, Codable {
    public var stores: [StoreResult] = []
    public var skippedWorkspaceStores = 0
    public var missingWorkspaceStores = 0
    public var guessedAccount = false

    public var found: Int { stores.reduce(0) { $0 + $1.found } }
    public var imported: Int { stores.reduce(0) { $0 + $1.imported } }
    public var skippedExpired: Int { stores.reduce(0) { $0 + $1.conversion.skippedExpired } }
    public var unreadableStores: Int { stores.filter(\.unreadable).count }
    public var profiles: Int { stores.filter { !$0.unreadable }.count }

    /// One line for logs and toasts, e.g. "1,204 cookies imported into 3 profiles (41 expired, 2 skipped)".
    public var description: String {
      let skipped = stores.reduce(0) { $0 + $1.conversion.skipped - $1.conversion.skippedExpired + $1.rejectedByEngine }
      var text = "\(imported) of \(found) cookies imported into \(profiles) profile\(profiles == 1 ? "" : "s")"
      text += " (\(skippedExpired) expired, \(skipped) skipped"
      if unreadableStores > 0 { text += ", \(unreadableStores) unreadable store\(unreadableStores == 1 ? "" : "s")" }
      return text + ")"
    }
  }

  public let engine: any BrowserEngine
  /// Engine batch size (one engine call per batch).
  public static let batchSize = 500

  public init(engine: any BrowserEngine) {
    self.engine = engine
  }

  public func run(_ plan: SigmaOSCookieImportPlan, now: Date = Date()) async -> Summary {
    var summary = Summary()
    summary.skippedWorkspaceStores = plan.skippedWorkspaceStores
    summary.missingWorkspaceStores = plan.missingWorkspaceStores
    summary.guessedAccount = plan.guessedAccount
    for source in plan.sources {
      var result = StoreResult(profile: source.store == .userDefault ? "shared" : "workspace")
      let file = source.file
      let parsed = await Task.detached(priority: .userInitiated) { () -> [CookieRecord]? in
        try? BinaryCookiesReader().parse(Data(contentsOf: file))
      }.value
      guard let parsed else {
        result.unreadable = true
        summary.stores.append(result)
        continue
      }
      await store(parsed, profile: source.profile, into: &result, now: now)
      summary.stores.append(result)
    }
    return summary
  }

  /// Cookies already read (a SigmaOS cloud session's, `SigmaOSDumpReader`), by store, each into its profile.
  public func run(records: [(store: SigmaOSCookieSource.Store, profile: ProfileKind, cookies: [CookieRecord])], now: Date = Date()) async -> Summary {
    var summary = Summary()
    for source in records {
      var result = StoreResult(profile: source.store == .userDefault ? "shared" : "workspace")
      await store(source.cookies, profile: source.profile, into: &result, now: now)
      summary.stores.append(result)
    }
    return summary
  }

  private func store(_ parsed: [CookieRecord], profile: ProfileKind, into result: inout StoreResult, now: Date) async {
    result.found = parsed.count
    let existing = Set(await engine.allCookies(profile: profile).map(\.key))
    let (cookies, report) = ChromiumCookieRules.prepare(parsed, now: now, existing: existing)
    result.conversion = report
    var stored = 0
    for start in stride(from: 0, to: cookies.count, by: Self.batchSize) {
      stored += await engine.importCookies(Array(cookies[start..<min(start + Self.batchSize, cookies.count)]), profile: profile)
    }
    await engine.flushCookies(profile: profile)
    result.imported = stored
    result.rejectedByEngine = cookies.count - stored
  }
}
