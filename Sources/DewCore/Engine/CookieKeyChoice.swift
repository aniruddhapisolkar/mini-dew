import Foundation
import GRDB

/// Which key encrypts a data root's cookies, chosen once per launch before the engine starts (`EngineWiring`).
///
/// Chromium 158 turned on `KeychainKeyProviderUserDataDirProtection`. In a data folder that isn't Chrome's default
/// folder (Dew's never is), it makes the old "v10" key unavailable and writes "v11" instead. When the cookie store
/// loads, a cookie that doesn't decrypt makes Chromium delete that site's whole group of cookies. So the first launch
/// of a 158 Dew on data a 156 Dew wrote signed people out of every website. The feature applies to the whole process,
/// and one engine root can hold profiles in either state: a workspace's own profile (`<account>.Isolated-<id>`) loads
/// only when it's opened, so its cookies can still be v10 next to v11 ones. The protection is turned off only when
/// that can't delete a v11 cookie:
/// - A key pinned by hand (`EngineDataMarker.cookieKeyPinned`, for a restore of cookies from before the update) is
///   used as it is, with no scan.
/// - `Engine.json` records a key this build doesn't know: **on**, as Chromium's default, and no scan.
/// - Otherwise every profile's cookie database under this launch's engine root is read, whatever the marker says (it
///   covers the whole data root; another engine root under it can be in another state). If any holds a v11 row:
///   **on**. If none does: **off** ("v10"), so the v10 ones are kept.
/// - A database, a profile folder or the root that can't be read: on data no 158 Dew ran with the protection on (the
///   marker is older than 158, missing, not a marker, or records "v10"), it adds nothing either way, since only such a
///   Dew writes v11. On data one did run (158 or newer with no key, as 0.0.102 to 0.0.105 leave it, or a recorded
///   "v11"), it might hold v11 rows: **on**, and nothing is recorded, so the next launch reads it again.
/// The choice controls the feature whatever else the launch asked for (`applying`).
/// "On" is how every 158 Dew before this one ran. It still deletes the v10 cookies of a workspace's profile never
/// opened since the update, when it is first opened: no choice for the whole process can keep both (engine fix B,
/// reading both keys, can). A recorded
/// "v10" is checked again at every launch: a downgrade to a 158 Dew without this choice, or a launch on another
/// engine root under the same data root, can leave v11 rows that "off" would delete.
public enum CookieKeyChoice {
  /// Chromium 158's feature (`chrome/common/chrome_features.cc`), on by default.
  public static let protectionFeature = "KeychainKeyProviderUserDataDirProtection"
  /// The key every Dew before Chromium 158 wrote (the feature off).
  public static let legacyKey = "v10"
  /// The key Chromium 158 writes outside Chrome's default folder (the feature on).
  public static let protectedKey = "v11"
  /// The first Chromium with the feature.
  public static let firstProtectedMajor = 158

  /// What reading the cookie databases found.
  public enum Scan: Equatable, Sendable {
    /// No database it could read holds a v11 row (also: there are no databases). `unreadable`: those it couldn't
    /// read (relative to the engine root, with why), for the log.
    case noV11(unreadable: [String])
    /// This database (relative to the engine root) holds at least one v11 row.
    case v11(String)
  }

  public struct Decision: Equatable, Sendable {
    /// "v10" (the protection off) or "v11" (on).
    public var key: String
    /// What to record in `Engine.json` (`EngineDataMarker.cookieKey`), nil to leave the file's value as it is.
    public var record: String?
    /// Why, for the launch log.
    public var reason: String
    /// The engine root `record` describes (relative to the data root), recorded with it.
    public var root: String? = nil
    /// Whether the engine starts with `protectionFeature` disabled.
    public var protectionOff: Bool { key == CookieKeyChoice.legacyKey }
  }

  /// The choice for a data root whose marker file holds `markerData` (nil: no file), for its engine root `engineRoot`
  /// (relative to the data root). A recorded key describes the engine root recorded with it (`cookieKeyRoot`): for
  /// another one, it says nothing (the marker's major still does). `scan` reads the engine root's cookie databases and
  /// is called unless the key is pinned or one this build doesn't know.
  public static func decide(markerData: Data?, engineRoot: String? = nil, scan: () -> Scan) -> Decision {
    let marker = markerData.flatMap(EngineDataMarker.parse)
    if marker?.cookieKeyPinned == true, let pinned = marker?.cookieKey, pinned == legacyKey || pinned == protectedKey {
      return Decision(key: pinned, record: nil, reason: "pinned")
    }
    if let recorded = marker?.cookieKey, recorded != legacyKey, recorded != protectedKey {
      return Decision(key: protectedKey, record: nil, reason: "recorded \(recorded), unknown to this build: protection on")
    }
    let recorded = marker?.cookieKeyRoot == engineRoot ? marker?.cookieKey : nil
    // A Dew with the protection on may have run this engine root: 0.0.102 to 0.0.105 (158 or newer, no key for it), or
    // this choice (v11). Only a recorded v10 for this very root says none did since it was recorded.
    let ranProtected = marker.map {
      recorded == protectedKey || (recorded == nil && $0.chromiumMajor >= firstProtectedMajor)
    } ?? false
    let before: String
    if let recorded {
      before = "recorded \(recorded)"
    } else if let marker {
      before = "data last opened by Chromium \(marker.chromiumMajor)"
    } else {
      before = markerData == nil ? "no marker" : "marker unreadable"
    }
    switch scan() {
    case .v11(let file):
      return Decision(key: protectedKey, record: protectedKey, reason: "\(before), v11 cookies in \(file)", root: engineRoot)
    case .noV11(let unreadable) where ranProtected && !unreadable.isEmpty:
      return Decision(key: protectedKey, record: nil,
                      reason: "\(before), couldn't read \(unreadable.joined(separator: ", ")): protection on")
    case .noV11(let unreadable):
      let skipped = unreadable.isEmpty ? "" : "; couldn't read \(unreadable.joined(separator: ", "))"
      return Decision(key: legacyKey, record: legacyKey, reason: "\(before), no v11 cookies\(skipped)", root: engineRoot)
    }
  }

  /// Chromium's encrypted cookie stores: a profile's `Cookies` (or `Network/Cookies`) and `Extension Cookies`, and the
  /// root's `Safe Browsing Network/Safe Browsing Cookies`.
  public static let storeNames = ["Cookies", "Extension Cookies", "Safe Browsing Cookies"]

  /// The cookie databases of every profile in `engineRoot` (`storeNames` in each folder and its `Network` folder,
  /// where Chromium moved them), as paths relative to the root, sorted; and what couldn't be looked into (the root, a profile
  /// folder or its `Network` folder that is there but can't be listed: a database in it would be hidden). A missing root
  /// has none.
  public static func cookieDatabases(in engineRoot: URL) -> (found: [String], unreadable: [String]) {
    let fm = FileManager.default
    let folders: [String]
    do {
      folders = try fm.contentsOfDirectory(atPath: engineRoot.path)
    } catch {
      return fm.fileExists(atPath: engineRoot.path) ? ([], ["the engine root (can't list it)"]) : ([], [])
    }
    var found: [String] = []
    var unreadable: [String] = []
    for folder in folders.sorted() {
      var isFolder: ObjCBool = false
      guard fm.fileExists(atPath: engineRoot.appendingPathComponent(folder).path, isDirectory: &isFolder), isFolder.boolValue
      else { continue }
      guard let names = try? fm.contentsOfDirectory(atPath: engineRoot.appendingPathComponent(folder).path) else {
        unreadable.append("\(folder)/ (can't list it)")
        continue
      }
      for name in storeNames where names.contains(name) { found.append("\(folder)/\(name)") }
      // The folder's own listing says whether a Network folder is there: one that can't be searched would otherwise
      // look absent.
      guard names.contains("Network") else { continue }
      guard let inner = try? fm.contentsOfDirectory(atPath: engineRoot.appendingPathComponent("\(folder)/Network").path) else {
        unreadable.append("\(folder)/Network/ (can't list it)")
        continue
      }
      for name in storeNames where inner.contains(name) { found.append("\(folder)/Network/\(name)") }
    }
    return (found, unreadable)
  }

  /// Reads every cookie database in `engineRoot` (`cookieDatabases`) read-only, and stops at the first v11 row. Before
  /// the engine starts, on the launch's thread, after the engine's framework is loaded: nothing else has them open.
  /// `encrypted_value` is a BLOB, so the prefix is compared as bytes ("v11" is X'763131').
  public static func scan(engineRoot: URL) -> Scan {
    let (databases, unlisted) = cookieDatabases(in: engineRoot)
    var unreadable = unlisted
    for relative in databases {
      let path = engineRoot.appendingPathComponent(relative).path
      do {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.label = "DewCookieKeyScan"
        let queue = try DatabaseQueue(path: path, configuration: configuration)
        defer { try? queue.close() }
        let hasV11 = try queue.read { db -> Bool? in
          // A database with no cookies table (a store Chromium created but never set up) holds no v11.
          guard try db.tableExists("cookies") else { return false }
          return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM cookies WHERE CAST(substr(encrypted_value, 1, 3) AS BLOB) = X'763131')
            """)
        } ?? false
        if hasV11 { return .v11(relative) }
      } catch {
        unreadable.append("\(relative) (\(error))")
      }
    }
    return .noV11(unreadable: unreadable)
  }

  /// `switches` with the feature set by `decision` alone, whatever the launch passed. Nothing is parsed: in every
  /// switch whose name without its leading dashes is `disable-features` or `enable-features`, each comma-separated
  /// entry that contains `protectionFeature` anywhere is dropped (`*Feature`, `Feature:params`, `Feature<trial`, with
  /// any spaces or newlines); any other switch whose name or value mentions it is dropped whole. Then off adds the bare
  /// feature to `disable-features`, after the features already there (the engine merges that list with Dew's own and
  /// CEF's). A workaround flag kept from before would otherwise turn it off with v11 cookies there and delete them.
  ///
  /// The only way a switch reaches Chromium: CEF gets a one-item argv (`DewEngineCore.mm`), so Dew's own arguments never
  /// reach Chromium; `LaunchOptions` keeps `--name` and `--name=value` (a value as the next word is never one), and
  /// `extraSwitches` is all `OnBeforeCommandLineProcessing` adds beyond Dew's own lists, which never name the feature.
  public static func applying(_ decision: Decision, to switches: [String: String?]) -> [String: String?] {
    var switches = switches
    for (key, value) in switches {
      let text = value ?? ""
      guard key.contains(protectionFeature) || text.contains(protectionFeature) else { continue }
      let name = key.drop(while: { $0 == "-" }).lowercased()
      guard name == "disable-features" || name == "enable-features" else {
        switches.removeValue(forKey: key)
        continue
      }
      let kept = text.split(separator: ",", omittingEmptySubsequences: false).filter { !$0.contains(protectionFeature) }
      let list = kept.joined(separator: ",")
      if list.isEmpty { switches.removeValue(forKey: key) } else { switches[key] = .some(list) }
    }
    if decision.protectionOff {
      let passed = switches["disable-features"].flatMap { $0 }.map { [$0] } ?? []
      switches["disable-features"] = .some((passed + [protectionFeature]).joined(separator: ","))
    }
    return switches
  }
}
