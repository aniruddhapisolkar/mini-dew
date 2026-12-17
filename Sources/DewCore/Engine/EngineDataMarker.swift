import Foundation

/// Which Chromium last opened a Dew data root: `<data root>/Engine.json`, `{"chromiumMajor": 156, ...}`.
///
/// Chromium upgrades its stores (History, Web Data, Login Data, cookies, IndexedDB, Preferences) when a newer version
/// opens a profile, and Dew's engines do no downgrade handling, so an older engine can lose or damage what a newer one
/// left. A Dew whose engine is older than the marker says so and doesn't start its engine (`decide`). Just before its
/// engine starts it raises the marker to its own Chromium (`markBeforeStart`, from `EngineWiring`), so the file means
/// "CefInitialize was called on this data": a start that crashes or hangs inside it still leaves the marker. A missing
/// file, or one that isn't a marker (bad JSON), is unknown: the engine starts and the marker is written. A file that is
/// there but can't be read passes the check and then stops the start (`markBeforeStart`): it is never written over.
public struct EngineDataMarker: Codable, Equatable, Sendable {
  /// In the Mac's data root (`LaunchOptions.resolvedUserDataDirectory`), next to `Accounts/` and the profile lock, so it
  /// covers every account's website data and Chromium's Mac-wide Local State whichever layout the engine root has.
  public static let fileName = "Engine.json"

  /// Chromium's major version (156). The only field `decide` reads.
  public var chromiumMajor: Int
  /// The whole Chromium version ("156.0.8078.80"), for people reading the file.
  public var chromiumVersion: String?
  /// The app's build (`CFBundleVersion`), nil for a local build.
  public var appBuild: Int?
  /// Which key encrypts this data's cookies, once a Dew has chosen (`CookieKeyChoice`): "v10" (Chromium 158's
  /// KeychainKeyProviderUserDataDirProtection off, the key every Dew before 158 used) or "v11" (on). Nil until then.
  /// A String, not an enum, so a value a later Dew adds never makes an older one read the whole file as no marker.
  public var cookieKey: String?
  /// Set by hand, never by Dew: `cookieKey` holds whatever the cookie databases say (`CookieKeyChoice`). For a restore
  /// of cookies from before the update into a data folder 158 has written v11 into. Kept like `cookieKey`.
  public var cookieKeyPinned: Bool?
  /// The engine root (relative to the data root) `cookieKey` was chosen for (`CookieKeyChoice`): the data root can hold
  /// another one, with or without account data, in another state.
  public var cookieKeyRoot: String?

  public init(chromiumMajor: Int, chromiumVersion: String? = nil, appBuild: Int? = nil, cookieKey: String? = nil,
              cookieKeyPinned: Bool? = nil, cookieKeyRoot: String? = nil) {
    self.chromiumMajor = chromiumMajor
    self.chromiumVersion = chromiumVersion
    self.appBuild = appBuild
    self.cookieKey = cookieKey
    self.cookieKeyPinned = cookieKeyPinned
    self.cookieKeyRoot = cookieKeyRoot
  }

  private enum CodingKeys: String, CodingKey { case chromiumMajor, chromiumVersion, appBuild, cookieKey, cookieKeyPinned, cookieKeyRoot }

  /// The cookie key and its pin can be edited by hand: a value of the wrong type (`"cookieKeyPinned": "true"`) reads
  /// as no value rather than making the whole file unreadable, which would also pass the newer-engine guard.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    chromiumMajor = try container.decode(Int.self, forKey: .chromiumMajor)
    chromiumVersion = try container.decodeIfPresent(String.self, forKey: .chromiumVersion)
    appBuild = try container.decodeIfPresent(Int.self, forKey: .appBuild)
    cookieKey = try? container.decodeIfPresent(String.self, forKey: .cookieKey)
    cookieKeyRoot = try? container.decodeIfPresent(String.self, forKey: .cookieKeyRoot)
    // A pin typed by hand as "true" or 1 is still a pin: reading it as none would let the next scan record over it.
    if let flag = try? container.decodeIfPresent(Bool.self, forKey: .cookieKeyPinned) {
      cookieKeyPinned = flag
    } else if let text = try? container.decodeIfPresent(String.self, forKey: .cookieKeyPinned) {
      cookieKeyPinned = ["true", "yes", "1"].contains(text.lowercased()) ? true : nil
    } else if let number = try? container.decodeIfPresent(Int.self, forKey: .cookieKeyPinned) {
      cookieKeyPinned = number == 1 ? true : nil
    } else {
      cookieKeyPinned = nil
    }
  }

  public enum Decision: Equatable, Sendable {
    case start
    /// The data was last opened by Chromium `dataMajor`, newer than this build's `engineMajor`.
    case refuse(dataMajor: Int, engineMajor: Int)
  }

  /// Whether a launch checks and writes the marker: someone's own Dew (the real bundle id) unless it's an unattended run
  /// (`automated`: an E2E suite or UI scenario, the engine harness, an `--e2e-output` or speed run, `--skip-onboarding`).
  /// Dev copies and the update gate's copies (another bundle id, their own data folders) skip it unless `forced`
  /// (`--engine-data-guard`, to try it by hand). Nothing else (`--no-activate`, a mock backend) turns it off: the real
  /// app's data is the data it protects.
  public static func guardApplies(productionIdentity: Bool, automated: Bool, forced: Bool) -> Bool {
    forced || (productionIdentity && !automated)
  }

  /// Whether Sparkle can replace this copy of the app where it is. It refuses a copy macOS runs from a randomized
  /// read-only place (App Translocation: an app opened from Downloads before it was moved) or from a read-only volume
  /// (the disk image itself) before it reads the feed.
  public static func canUpdateInPlace(appPath: String, onReadOnlyVolume: Bool) -> Bool {
    !onReadOnlyVolume && !appPath.contains("/AppTranslocation/")
  }

  /// The disk image new installs download, where the publisher puts it (`download/Dew.dmg`): beside the root
  /// `appcast.xml`, so a channel's feed (`stable/appcast.xml`, `beta/appcast.xml`) looks one folder up. Nil for a feed
  /// address that isn't http(s).
  public static func downloadURL(feedURL: URL) -> URL? {
    guard let scheme = feedURL.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
    var folder = feedURL.deletingLastPathComponent()
    if ["stable", "beta"].contains(folder.lastPathComponent) { folder = folder.deletingLastPathComponent() }
    return folder.appendingPathComponent("download/Dew.dmg", isDirectory: false)
  }

  /// Whether an engine of Chromium `engineMajor` may open the data root whose marker file holds `data` (nil: no file).
  /// Only a readable marker whose major is higher refuses; an unknown engine major (0 or less) never does.
  public static func decide(markerData data: Data?, engineMajor: Int) -> Decision {
    guard engineMajor > 0, let data, let marker = parse(data), marker.chromiumMajor > engineMajor else { return .start }
    return .refuse(dataMajor: marker.chromiumMajor, engineMajor: engineMajor)
  }

  /// The marker in `data`, or nil when it isn't one (not JSON, no positive whole `chromiumMajor`). Unknown fields are
  /// ignored, so a newer Dew may add some.
  public static func parse(_ data: Data) -> EngineDataMarker? {
    guard let marker = try? JSONDecoder().decode(EngineDataMarker.self, from: data), marker.chromiumMajor > 0 else { return nil }
    return marker
  }

  public func encoded() -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return (try? encoder.encode(self)) ?? Data()
  }

  public static func url(in root: URL) -> URL { root.appendingPathComponent(fileName, isDirectory: false) }

  /// The marker file's bytes in `root`, nil when there is none or it can't be read.
  public static func read(in root: URL) -> Data? { try? Data(contentsOf: url(in: root)) }

  /// What `markBeforeStart` did.
  public enum BeforeStart: Equatable, Sendable {
    /// The file was missing, not a marker (bad JSON), an older major or this major without this cookie key: it now
    /// holds this one.
    case raised
    /// The file already holds this major or a newer one (left alone), or this marker's major is unknown (0: the
    /// framework didn't load), which writes nothing.
    case unchanged
    /// The write that would have raised the major failed (`reason`), or the file is there but can't be read, so
    /// whether this start raises it is unknown: the engine must not start, or it could upgrade the data with no marker
    /// saying so (and writing over a file it can't read could lower a newer major).
    case failed(reason: String)
  }

  /// Just before the engine starts: raises the marker in `root` to `self` in one step (a temporary file renamed over the
  /// old one). It only ever raises the major; a newer marker is left as it is, an equal one too unless `self` records a
  /// cookie key it doesn't (`cookieKey`), and a file that is there but can't be read is never written over. A raise
  /// keeps the file's cookie key (and its pin) when `self` has none, so a Dew that doesn't choose one never drops it.
  public func markBeforeStart(in root: URL) -> BeforeStart {
    guard chromiumMajor > 0 else { return .unchanged }
    let file = Self.url(in: root)
    var next = self
    if FileManager.default.fileExists(atPath: file.path) {
      let data: Data
      do { data = try Data(contentsOf: file) } catch {
        return .failed(reason: "\(Self.fileName) is there but can't be read: \(error.localizedDescription)")
      }
      if let existing = Self.parse(data) {
        if existing.chromiumMajor > chromiumMajor { return .unchanged }
        if next.cookieKey == nil {
          next.cookieKey = existing.cookieKey
          next.cookieKeyRoot = existing.cookieKeyRoot
        }
        // The pin goes with the key it was set on: a recorded key that isn't it (the file's pin had no key this build
        // reads as one) doesn't become pinned.
        if next.cookieKeyPinned == nil, next.cookieKey == existing.cookieKey { next.cookieKeyPinned = existing.cookieKeyPinned }
        if existing.chromiumMajor == chromiumMajor {
          if existing.cookieKey == next.cookieKey, existing.cookieKeyPinned == next.cookieKeyPinned,
             existing.cookieKeyRoot == next.cookieKeyRoot { return .unchanged }
          // Only the key changes: the file keeps saying which build of this major last raised it.
          next.chromiumVersion = existing.chromiumVersion
          next.appBuild = existing.appBuild
        }
      }
    }
    do {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try next.encoded().write(to: file, options: .atomic)
      return .raised
    } catch {
      return .failed(reason: error.localizedDescription)
    }
  }
}
