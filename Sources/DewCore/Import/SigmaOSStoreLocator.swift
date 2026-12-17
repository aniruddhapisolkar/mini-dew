import Foundation

/// Finds SigmaOS's stores and makes private copies of them to read.
///
/// SigmaOS is sandboxed, so its data lives in its container:
/// `~/Library/Containers/<bundleId>/Data/Library/Application Support/SigmaOS/Model.sqlite`
/// (+ `-wal`, `-shm`). macOS keeps another team's container from Dew (macOS 27.2: every read fails with
/// "Operation not permitted", with no prompt); the import then asks for `dataDirectoryToRead()` in the Authorize panel
/// (`BrowserImportLocator.dataDirectory`, the import's folder panel). This type only knows the paths.
///
/// Never open the live store: SigmaOS may be running. Copy it (with its WAL) first and read the
/// copy with `SigmaOSStoreReader`.
public struct SigmaOSStoreLocator: Sendable {
  /// Release build container.
  public static let releaseBundleID = "com.sigmaos.sigmaos.macos"
  /// Debug build container.
  public static let debugBundleID = "com.SigmaOS.SigmaOS"
  /// Core Data sidecar files that must travel with the store.
  public static let sidecarSuffixes = ["-wal", "-shm"]

  /// The user's real home directory (not a sandbox container's).
  public let homeDirectory: URL

  public init(homeDirectory: URL? = nil) {
    self.homeDirectory = homeDirectory ?? Self.realHomeDirectory()
  }

  /// `<home>/Library/Containers/<bundleId>/Data`.
  public func containerDataDirectory(bundleID: String) -> URL {
    homeDirectory
      .appendingPathComponent("Library/Containers", isDirectory: true)
      .appendingPathComponent(bundleID, isDirectory: true)
      .appendingPathComponent("Data", isDirectory: true)
  }

  /// Where SigmaOS kept its Core Data store: the release container first, then the debug one.
  /// The files may not exist or may not be readable (privacy protection); try to copy each in turn.
  public func candidateStoreURLs() -> [URL] {
    [Self.releaseBundleID, Self.debugBundleID].map { bundleID in
      containerDataDirectory(bundleID: bundleID)
        .appendingPathComponent("Library/Application Support/SigmaOS", isDirectory: true)
        .appendingPathComponent("Model.sqlite", isDirectory: false)
    }
  }

  /// The SigmaOS container `Data` folder Dew reads on this Mac: the one holding a store (release first), else the first
  /// that's there (SigmaOS opened, nothing saved yet: its sign-in is still there), else nil. macOS 27 keeps that folder
  /// from apps of another team, so this is the folder the Authorize panel asks for: one pick of it lets Dew read the
  /// store, its sidecars, the cookie stores and the sign-in; the container above it or a folder inside it doesn't
  /// (a SIP-on macOS 27.2 VM, 2026-11-27). Only asks whether files exist, which macOS answers for a protected folder.
  public func dataDirectoryToRead(fileManager: FileManager = .default) -> URL? {
    if let store = candidateStoreURLs().first(where: { fileManager.fileExists(atPath: $0.path) }) {
      return Self.containerDataDirectory(forStoreURL: store)
    }
    return [Self.releaseBundleID, Self.debugBundleID].map(containerDataDirectory(bundleID:))
      .first { fileManager.fileExists(atPath: $0.path) }
  }

  /// When SigmaOS last changed its store on this Mac: the later file date of `Model.sqlite` and its write-ahead log,
  /// read without opening either (as whether they exist is). Nil when there's no store, or macOS wouldn't say.
  public func storeLastChanged(fileManager: FileManager = .default) -> Date? {
    guard let store = candidateStoreURLs().first(where: { fileManager.fileExists(atPath: $0.path) }) else { return nil }
    let files = [store, URL(fileURLWithPath: store.path + "-wal")]
    return files.compactMap { (try? fileManager.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }.max()
  }

  /// Container `Data` directory of a store found at the standard location
  /// (`<Data>/Library/Application Support/SigmaOS/Model.sqlite`).
  public static func containerDataDirectory(forStoreURL storeURL: URL) -> URL {
    storeURL.deletingLastPathComponent()  // SigmaOS
      .deletingLastPathComponent()  // Application Support
      .deletingLastPathComponent()  // Library
      .deletingLastPathComponent()  // Data
  }

  /// Apple binarycookies file of the user's default WebKit data store
  /// (`Documents/DataStores/<userId>/WebsiteData/cookies.cookies`). Parse it with
  /// `BinaryCookiesReader`; `SigmaOSCookieImportPlan` maps the stores to profiles (docs/cookies.md). Private workspaces
  /// have no persisted cookies.
  public static func defaultCookieFileURL(containerDataDirectory: URL, userID: UUID) -> URL {
    dataStoreDirectory(containerDataDirectory: containerDataDirectory, userID: userID)
      .appendingPathComponent("WebsiteData/cookies.cookies", isDirectory: false)
  }

  /// Cookie file of a workspace with `separateCookies`
  /// (`Documents/DataStores/<userId>/<workspaceId>/WebsiteData/cookies.cookies`).
  public static func workspaceCookieFileURL(containerDataDirectory: URL, userID: UUID, workspaceID: UUID) -> URL {
    dataStoreDirectory(containerDataDirectory: containerDataDirectory, userID: userID)
      .appendingPathComponent(workspaceID.uuidString, isDirectory: true)
      .appendingPathComponent("WebsiteData/cookies.cookies", isDirectory: false)
  }

  private static func dataStoreDirectory(containerDataDirectory: URL, userID: UUID) -> URL {
    containerDataDirectory
      .appendingPathComponent("Documents/DataStores", isDirectory: true)
      .appendingPathComponent(userID.uuidString, isDirectory: true)
  }

  /// Copies the store and its `-wal`/`-shm` sidecars (when present) into a fresh temporary
  /// directory and returns the URL of the copied `.sqlite`. The originals are only read.
  /// On failure nothing is left behind. Delete the copy with `removeTemporaryCopy` when done.
  public func copyToTemporaryDirectory(_ storeURL: URL, fileManager: FileManager = .default) throws -> URL {
    let directory = fileManager.temporaryDirectory
      .appendingPathComponent("SigmaOSImport-\(UUID().uuidString)", isDirectory: true)
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    let destination = directory.appendingPathComponent(storeURL.lastPathComponent, isDirectory: false)
    do {
      try fileManager.copyItem(at: storeURL, to: destination)
      for suffix in Self.sidecarSuffixes {
        let source = URL(fileURLWithPath: storeURL.path + suffix)
        guard fileManager.fileExists(atPath: source.path) else { continue }
        try fileManager.copyItem(at: source, to: URL(fileURLWithPath: destination.path + suffix))
      }
    } catch {
      try? fileManager.removeItem(at: directory)
      throw error
    }
    return destination
  }

  /// Deletes a copy made by `copyToTemporaryDirectory` (its whole temporary directory).
  public func removeTemporaryCopy(_ copiedStoreURL: URL, fileManager: FileManager = .default) throws {
    let directory = copiedStoreURL.deletingLastPathComponent()
    guard directory.lastPathComponent.hasPrefix("SigmaOSImport-") else { return }
    try fileManager.removeItem(at: directory)
  }

  private static func realHomeDirectory() -> URL {
    if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
      return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
  }
}
