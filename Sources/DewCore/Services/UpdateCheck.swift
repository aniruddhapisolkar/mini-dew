import CryptoKit
import Foundation

/// When to check again after a background update check failed (the Mac fell asleep mid-download, the network
/// dropped): 5 minutes, then twice as long each time, never longer than Sparkle's own hourly check.
public struct UpdateRetry: Sendable {
  public private(set) var failures = 0

  public init() {}

  /// Records a failure; returns the wait before the next try.
  public mutating func failed() -> Duration {
    failures += 1
    return .seconds(min(5 * 60 * (1 << min(failures - 1, 4)), 60 * 60))
  }

  public mutating func succeeded() { failures = 0 }
}

/// The newest release in the update feed (Sparkle appcast) that Sparkle 2.10 would install on this Mac, by Sparkle's own
/// rules (`SUAppcastDriver`): the highest `sparkle:version` (`CFBundleVersion`) among items in a feed signed with the
/// app's key, that aren't informational, belong to no channel, need no newer macOS (`sparkle:minimumSystemVersion`), run
/// here when they need `arm64` (`sparkle:hardwareRequirements`, the only requirement Sparkle knows), take this build
/// (`sparkle:minimumUpdateVersion`, the release's floor: older builds update through an in-between release first) and
/// have reached this Mac's phased rollout group. An item Sparkle would turn down would otherwise replace the waiting
/// update with nothing, every hour, or with the same in-between release downloaded again. Used only to notice a newer
/// build while a downloaded one waits for the restart; Sparkle reads (and verifies) the feed again before anything
/// downloads.
public enum AppcastFeed {
  public struct Release: Equatable, Sendable {
    public var build: Int
    /// `sparkle:shortVersionString` ("0.0.4"), or the build when the item has none.
    public var version: String
  }

  /// Sparkle's phased rollout groups (`SUPhasedUpdateGroupInfo`, `NUM_UPDATE_GROUPS`).
  public static let phasedGroupCount = 7

  /// - Parameters:
  ///   - publicKey: the app's `SUPublicEDKey` (base64 Ed25519). A feed without a valid signature by it has no release.
  ///   - updateGroup: this Mac's phased rollout group, 0–6 (`updateGroup(defaults:)`).
  ///   - userInitiated: Restart or Check for updates asked. Sparkle's checks someone starts ignore phasing (it passes a
  ///     group only to background checks), so the check that follows must be one too (`AppUpdater.retryNow`).
  ///   - hostBuild: the running build, for a critical update that names the builds it's critical for and for a release's
  ///     floor (none: a release with a floor is skipped, as Sparkle compares it with a build of 0).
  public static func newestRelease(in data: Data, publicKey: String?, now: Date = Date(), updateGroup: Int,
                                   userInitiated: Bool, hostBuild: Int? = nil,
                                   systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                                   appleSilicon: Bool = isAppleSilicon) -> Release? {
    guard let publicKey, let signed = verifiedContent(of: data, publicKey: publicKey) else { return nil }
    let reader = Reader()
    let parser = XMLParser(data: signed)
    parser.delegate = reader
    guard parser.parse() else { return nil }
    return reader.items
      .filter { item in
        !item.informational && !item.inChannel && (appleSilicon || !item.needsARM64)
          && (item.minimumSystemVersion.map { !isNewer($0, than: systemVersion) } ?? true)
          && takesBuild(floor: item.minimumUpdateVersion, hostBuild: hostBuild)
          && (userInitiated || item.isCritical(hostBuild: hostBuild) || item.reachedGroup(updateGroup, now: now))
      }
      .compactMap { item in item.build.map { Release(build: $0, version: item.version ?? String($0)) } }
      .max { $0.build < $1.build }
  }

  /// Whether a release with this floor (`sparkle:minimumUpdateVersion`) takes `hostBuild`, as Sparkle decides it
  /// (`SPUAppcastItemStateResolver.isMinimumUpdateVersionOK`): no floor, or one at or below the build. A floor that
  /// isn't a whole number, or no build to compare, doesn't (the publisher writes builds).
  public static func takesBuild(floor: String?, hostBuild: Int?) -> Bool {
    guard let floor = floor?.trimmingCharacters(in: .whitespacesAndNewlines), !floor.isEmpty else { return true }
    guard let hostBuild, let build = Int(floor) else { return false }
    return build <= hostBuild
  }

  /// A Mac with no way up: the feed has releases newer than `hostBuild`, every one of them has a floor above it, and no
  /// in-between release is listed (the publisher always lists one, so this means a pulled or missing one). Sparkle then
  /// finds nothing, as if Dew were up to date. Returns the lowest floor in the way, nil when there's a way up or
  /// nothing newer. Items are (`sparkle:version`, `sparkle:minimumUpdateVersion`) as the loaded feed has them, before
  /// Sparkle's other filters (macOS, phasing), which can only hold a way up back for a while.
  public static func floorInTheWay(items: [(build: String, floor: String?)], hostBuild: Int) -> Int? {
    let newer = items.filter { (Int($0.build) ?? 0) > hostBuild }
    guard !newer.isEmpty, !newer.contains(where: { takesBuild(floor: $0.floor, hostBuild: hostBuild) }) else { return nil }
    return newer.compactMap { $0.floor.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }.min()
  }

  /// This Mac's phased rollout group, as Sparkle works it out: its `SUUpdateGroupIdentifier` (a random number it stores
  /// at its first background check) mod 7. Before Sparkle stored one, the last group, so nothing phased is taken early.
  public static func updateGroup(defaults: UserDefaults = .standard) -> Int {
    guard let identifier = defaults.object(forKey: "SUUpdateGroupIdentifier") as? NSNumber else { return phasedGroupCount - 1 }
    return Int(identifier.uint32Value % UInt32(phasedGroupCount))
  }

  // MARK: Signature

  private static let signaturesPrefix = Data("<!-- sparkle-signatures:\n".utf8)

  /// The signed part of the feed, or nil when its signature is missing, malformed or not the app's. As Sparkle signs and
  /// reads it (`sign_update`, `SPUExtractAppcastContent`): the XML, then a last comment `<!-- sparkle-signatures:`
  /// with `edSignature:` (base64 Ed25519 over everything before the comment) and `length:` (that part's byte count),
  /// ending with `-->`. Sparkle verifies the part before the comment and only reports `length`; here it must match too.
  public static func verifiedContent(of data: Data, publicKey: String) -> Data? {
    guard let prefix = data.range(of: signaturesPrefix, options: .backwards),
          let suffix = data.range(of: Data("-->".utf8), in: prefix.upperBound..<data.endIndex),
          let block = String(data: data[prefix.upperBound..<suffix.lowerBound], encoding: .utf8) else { return nil }
    let content = Data(data[data.startIndex..<prefix.lowerBound])
    var signature: String?
    var length: Int64 = 0
    block.enumerateLines { line, _ in
      if line.hasPrefix("edSignature:") {
        signature = String(line.dropFirst("edSignature:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
      } else if line.hasPrefix("length:") {
        length = (String(line.dropFirst("length:".count)).trimmingCharacters(in: .whitespacesAndNewlines) as NSString).longLongValue
      }
    }
    guard let signature, let signatureBytes = Data(base64Encoded: signature), signatureBytes.count == 64,
          let keyBytes = Data(base64Encoded: publicKey.trimmingCharacters(in: .whitespacesAndNewlines)), keyBytes.count == 32,
          let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes),
          length == Int64(content.count), key.isValidSignature(signatureBytes, for: content) else { return nil }
    return content
  }

  /// Apple silicon, even for a process under Rosetta (Sparkle asks the same way).
  public static var isAppleSilicon: Bool {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
  }

  /// "15.0" against the running macOS.
  static func isNewer(_ version: String, than system: OperatingSystemVersion) -> Bool {
    let parts = version.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
    let mine = [system.majorVersion, system.minorVersion, system.patchVersion]
    for (theirs, ours) in zip(parts.prefix(3), mine) where theirs != ours { return theirs > ours }
    return false
  }

  /// `pubDate` as Sparkle reads it (`SUAppcastItem.date`).
  static func releaseDate(_ string: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.dateFormat = "E, dd MMM yyyy HH:mm:ss Z"
    return formatter.date(from: string)
  }

  private struct Item {
    var build: Int?
    var version: String?
    var minimumSystemVersion: String?
    /// The release's floor: builds below it skip it.
    var minimumUpdateVersion: String?
    var needsARM64 = false
    var informational = false
    /// `sparkle:channel`, trimmed as Sparkle reads it.
    var channel: String?
    var pubDate: String?
    var phasedRolloutInterval: String?
    var critical = false
    /// `<sparkle:criticalUpdate sparkle:version="…"/>`: critical only for builds before it.
    var criticalVersion: String?

    /// Sparkle drops a channel that's empty or has characters other than letters, digits and `_.-` (the item then has
    /// none), and without `allowedChannels` (Dew has none) skips every item that has one.
    var inChannel: Bool {
      guard let channel, !channel.isEmpty else { return false }
      var allowed = CharacterSet.alphanumerics
      allowed.insert(charactersIn: "_.-")
      return channel.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Sparkle's `isCriticalUpdateWithCriticalUpdateDictionary:`.
    func isCritical(hostBuild: Int?) -> Bool {
      guard critical else { return false }
      guard let criticalVersion, let below = Int(criticalVersion), let hostBuild else { return true }
      return hostBuild < below
    }

    /// Sparkle's `itemIsReadyForPhasedRollout:`: an item with an interval and a date waits `interval × group` seconds
    /// after its date.
    func reachedGroup(_ group: Int, now: Date) -> Bool {
      guard let phasedRolloutInterval, let pubDate, let date = AppcastFeed.releaseDate(pubDate) else { return true }
      let interval = TimeInterval((phasedRolloutInterval as NSString).integerValue)
      return now.timeIntervalSince(date) >= interval * TimeInterval(group)
    }
  }

  private final class Reader: NSObject, XMLParserDelegate {
    var items: [Item] = []
    private var item: Item?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
      text = ""
      if name == "item" { item = Item() }
      // Older feeds put the version on the enclosure.
      if name == "enclosure", var enclosing = item, enclosing.build == nil, let build = attributes["sparkle:version"] {
        enclosing.build = Int(build)
        enclosing.version = enclosing.version ?? attributes["sparkle:shortVersionString"]
        item = enclosing
      }
      // On its own or, in older feeds, inside `sparkle:tags`.
      if name == "sparkle:criticalUpdate", item != nil {
        item?.critical = true
        item?.criticalVersion = attributes["sparkle:version"]
      }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
      let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
      switch name {
      case "sparkle:version": item?.build = Int(value)
      case "sparkle:shortVersionString": item?.version = value
      case "sparkle:minimumSystemVersion": item?.minimumSystemVersion = value
      case "sparkle:minimumUpdateVersion": item?.minimumUpdateVersion = value
      case "sparkle:hardwareRequirements":
        item?.needsARM64 = value.lowercased().split(whereSeparator: { $0 == "," || $0.isWhitespace }).contains("arm64")
      case "sparkle:informationalUpdate": item?.informational = true
      case "sparkle:channel": item?.channel = value  // Sparkle trims plain elements too (SUAppcast.m)
      case "pubDate": item?.pubDate = text
      case "sparkle:phasedRolloutInterval": item?.phasedRolloutInterval = text
      case "item":
        if let item { items.append(item) }
        item = nil
      default: break
      }
      text = ""
    }
  }
}
