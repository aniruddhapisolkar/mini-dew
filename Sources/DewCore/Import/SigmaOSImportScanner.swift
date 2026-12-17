import Foundation

/// What a SigmaOS import of this Mac's store would bring, counted the way `SigmaOSImportService.apply` brings it: the
/// workspaces it makes (Shared with me goes to Junk drawer; an unused "+" workspace no site names goes), their pages, the
/// pinned ones and the Side Pages, the tags that become Shelves, history, and the sites signed in.
public struct SigmaOSImportCounts: Sendable, Equatable {
  public var workspaces = 0
  public var pages = 0
  public var pinnedPages = 0
  public var sidePages = 0
  public var tags = 0
  public var historyItems = 0
  /// Sites with a login in SigmaOS's cookie stores (each counted once); nil when none could be read.
  public var signedInSites: Int?
  /// Its extensions that can come from the Chrome Web Store (`SigmaOSImportScanner.extensions`); nil when not read.
  public var extensions: Int?

  public init() {}

  /// Counts `snapshot` (no cookies: `signedInSites` stays nil).
  public init(_ snapshot: SigmaOSSnapshot) {
    for workspace in snapshot.workspaces {
      let pages = workspace.tabs
      if workspace.isSharedWithMe, !workspace.isPrivate {
        self.pages += pages.count
        sidePages += pages.filter(\.displayInSideView).count
        continue
      }
      if workspace.isSharedWithMe && pages.isEmpty { continue }
      if SigmaOSImportService.dropsUnusedQuickWorkspace(workspace, snapshot: snapshot) { continue }
      workspaces += 1
      self.pages += pages.count
      pinnedPages += pages.filter { $0.pinned && !$0.displayInSideView }.count
      sidePages += pages.filter(\.displayInSideView).count
    }
    tags = SigmaOSImportService.tagShelfSource(tags: snapshot.tags, history: snapshot.history).tags.count
    historyItems = snapshot.history.count
  }

  /// The count of each kind the import's rows tick (`ImportDataType`): pages for workspaces, tags for Shelves.
  public var kinds: [ImportDataType: Int] {
    var counts: [ImportDataType: Int] = [.session: pages + workspaces, .bookmarks: tags, .history: historyItems]
    if let signedInSites { counts[.cookies] = signedInSites }
    if let extensions { counts[.extensions] = extensions }
    return counts
  }
}

/// Reads this Mac's SigmaOS store for the import (`ImportSystem`): a private copy of it (and its `-wal`, `-shm`), never
/// the live file, then what it holds (`SigmaOSImportCounts`) and the sites signed in from its cookie stores. Off the main
/// actor, and only once macOS lets Dew list the container's `Data` folder: a refused listing is `blocked`, nothing read.
public struct SigmaOSImportScanner: Sendable {
  public let locator: BrowserImportLocator

  public init(locator: BrowserImportLocator) { self.locator = locator }

  public struct Result: Sendable {
    public var scan: BrowserImportScan
    /// The store as read: the import merges this one (nil: nothing read).
    public var snapshot: SigmaOSSnapshot?
    /// Its container's `Data` folder, where the cookie stores are.
    public var dataDirectory: URL?
    /// Its extensions, for the store's installs (`SigmaOSImportScanner.extensions`).
    public var extensions: [ImportedExtension]

    public init(scan: BrowserImportScan, snapshot: SigmaOSSnapshot? = nil, dataDirectory: URL? = nil, extensions: [ImportedExtension] = []) {
      self.scan = scan
      self.snapshot = snapshot
      self.dataDirectory = dataDirectory
      self.extensions = extensions
    }
  }

  public func scan() -> Result {
    var scan = BrowserImportScan(browser: .sigmaOS, profiles: [])
    let sigmaOS = locator.sigmaOS
    guard let store = sigmaOS.candidateStoreURLs().first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
      return Result(scan: scan)
    }
    let data = SigmaOSStoreLocator.containerDataDirectory(forStoreURL: store)
    if ImportFileAccess.listingRefused(data) {
      scan.blocked = true
      return Result(scan: scan, dataDirectory: data)
    }
    guard let copy = try? sigmaOS.copyToTemporaryDirectory(store) else {
      scan.blocked = !ImportFileAccess.canList(data)
      return Result(scan: scan, dataDirectory: data)
    }
    defer { try? sigmaOS.removeTemporaryCopy(copy) }
    guard let snapshot = try? SigmaOSStoreReader(storeURL: copy).read() else { return Result(scan: scan, dataDirectory: data) }
    var counts = SigmaOSImportCounts(snapshot)
    counts.signedInSites = Self.signedInSites(containerDataDirectory: data, snapshot: snapshot)
    let extensions = Self.extensions(containerDataDirectory: data, snapshot: snapshot)
    counts.extensions = extensions.count
    scan.sigmaOS = counts
    scan.counts = counts.kinds
    return Result(scan: scan, snapshot: snapshot, dataDirectory: data, extensions: extensions)
  }

  /// SigmaOS's extensions, as the Chrome Web Store installs them (`ImportExtensionInstaller`): each folder of its
  /// `Documents/Extensions` named by an id shaped like the store's (SigmaOS unzipped each there; a name with `_` is an
  /// update it staged), with its `manifest.json` for the store's install call, its name and icon. Not a theme. On when
  /// SigmaOS had it on anywhere (everywhere or in a workspace); where exactly comes after its install
  /// (`ExtensionsModel.takeSigmaOSPlaces`). One the store doesn't have (an unpacked one SigmaOS copied in, whose id came
  /// from its folder) drops out at its install, as the other browsers' do (`ImportExtensionInstaller.shown`).
  public static func extensions(containerDataDirectory: URL, snapshot: SigmaOSSnapshot) -> [ImportedExtension] {
    let root = containerDataDirectory.appendingPathComponent("Documents/Extensions", isDirectory: true)
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
    let on = Set(snapshot.globalActiveExtensionIDs + snapshot.workspaces.flatMap(\.activeExtensionIDs))
    return names.sorted().compactMap { id in
      guard ChromiumImportReader.isExtensionID(id) else { return nil }
      let folder = root.appendingPathComponent(id, isDirectory: true)
      guard let manifest = BrowserImportLocator.jsonObject(at: folder.appendingPathComponent("manifest.json")), manifest["theme"] == nil,
            let install = ChromiumImportReader.installManifest(manifest) else { return nil }
      let name = ChromiumImportReader.localized(manifest["name"] as? String ?? id, manifest: manifest, directory: folder)
      return ImportedExtension(id: id, name: name, iconFile: ChromiumImportReader.iconFile(manifest: manifest, directory: folder),
                               manifest: install, isEnabled: on.contains(id))
    }
  }

  /// The sites with a cookie in the stores the import reads (`SigmaOSCookieImportPlan`, with each separate-cookies
  /// workspace's profile as the import will make it), each counted once; nil when no store could be read.
  static func signedInSites(containerDataDirectory: URL, snapshot: SigmaOSSnapshot, now: Date = Date()) -> Int? {
    var profiles: [UUID: ProfileKind] = [:]
    for workspace in snapshot.workspaces where workspace.separateCookies && !workspace.isPrivate {
      profiles[workspace.id] = .isolated(id: workspace.id.uuidString)
    }
    let plan = SigmaOSCookieImportPlan.make(containerDataDirectory: containerDataDirectory, userID: snapshot.userID,
                                            sigmaOSWorkspaces: snapshot.workspaces, libraryProfiles: profiles)
    return signedInSites(in: plan, now: now)
  }

  /// The distinct sites with a cookie still good in `plan`'s stores (nil: none of them could be read).
  public static func signedInSites(in plan: SigmaOSCookieImportPlan, now: Date = Date()) -> Int? {
    var sites = Set<String>()
    var read = false
    for source in plan.sources {
      guard let data = try? Data(contentsOf: source.file), let cookies = try? BinaryCookiesReader().parse(data) else { continue }
      read = true
      for cookie in cookies where cookie.expiresDate.map({ $0 > now }) ?? true {
        sites.insert(cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased())
      }
    }
    return read ? sites.count : nil
  }
}

/// Whether macOS let Dew read SigmaOS's folder here once (`ImportSystem.scanSigmaOS`). Only then is the folder listed
/// when SigmaOS is picked, as the other browsers' folders are, so its heads-up and counts behave like theirs. A folder
/// never allowed isn't listed before Bring it over: before macOS 27 the listing itself may bring up macOS's "access data
/// from other apps". Access taken back since (App Protection, or turned off in Privacy & Security) shows as a refused
/// listing, not a prompt: it's forgotten, and the heads-up and Bring it over's Authorize panel come back.
public enum SigmaOSFolderAccess {
  public static let readKey = "import.sigmaOS.folderRead"

  public static func wasRead(in defaults: UserDefaults) -> Bool { defaults.bool(forKey: readKey) }
  public static func noteRead(in defaults: UserDefaults) { defaults.set(true, forKey: readKey) }
  public static func noteRefused(in defaults: UserDefaults) { defaults.removeObject(forKey: readKey) }
}
