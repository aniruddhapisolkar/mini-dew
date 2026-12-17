import CryptoKit
import Foundation

/// Opening Hindsight's file with its key. A file the key can't open
/// is never deleted: the key went (a Keychain reset, another identity), or the file came from elsewhere. It's set aside
/// as it is, under a dated name, and a new file starts with a new key, so reading goes on being kept. Settings says so
/// and offers to delete the set-aside copy. A Keychain that won't answer (locked, denied) touches nothing: no key is
/// made and nothing is set aside.
public enum HindsightOpening {
  /// A file set aside because no key Dew has opens it.
  public struct LockedCopy: Equatable, Sendable {
    public var url: URL
    /// The day it was set aside (pages in it were kept before then).
    public var day: Date
    public var bytes: Int
  }

  /// Opens the store at `url`, making the key the first time, and setting aside a file no key opens.
  /// `requireEncryption: false` only for tests on a build without SQLCipher. Throws `HindsightKeyFailure.keychain` when
  /// the Keychain won't give the key.
  /// `pending`: history's clears waiting for this file (`HindsightLink`); a file set aside takes them with it, since
  /// they're about its pages, not the new file's. `allowingUI` false: no Keychain dialog (Dew's own retries).
  public static func open(at url: URL, keyStore: any HindsightKeyStore, pending: URL? = nil, allowingUI: Bool = true,
                          now: Date = Date()) throws -> HindsightStore {
    try open(at: url, keyStore: keyStore, pending: pending, allowingUI: allowingUI, now: now, requireEncryption: true)
  }

  static func open(at url: URL, keyStore: any HindsightKeyStore, pending: URL? = nil, allowingUI: Bool = true, now: Date,
                   requireEncryption: Bool) throws -> HindsightStore {
    var key: SymmetricKey?
    do {
      key = try keyStore.load(allowingUI: allowingUI)
    } catch HindsightKeyFailure.notAKey {
      // An item that isn't a key opens nothing: it goes, and a new key is made below.
      keyStore.delete()
      key = nil
    }
    if key == nil {
      // The new key first: if it can't be made, nothing is set aside.
      key = try keyStore.create()
      if FileManager.default.fileExists(atPath: url.path) { try setAside(url, pending: pending, now: now) }
    }
    let keys = HindsightKeys(key: key!)
    do {
      return try HindsightStore(database: try HindsightDatabase.open(at: url, keys: keys, requireEncryption: requireEncryption))
    } catch HindsightDatabase.Failure.otherKey {
      try setAside(url, pending: pending, now: now)
      return try HindsightStore(database: try HindsightDatabase.open(at: url, keys: keys, requireEncryption: requireEncryption))
    }
  }

  static let lockedPrefix = "hindsight-locked-"

  /// Moves the file with its WAL and shared-memory files to `hindsight-locked-<day>.sqlite` beside it, untouched
  /// (without the key its WAL can't be written back), and history's clears waiting for it to
  /// `hindsight-locked-<day>.pending.json`, to apply if the copy is ever opened.
  static func setAside(_ url: URL, pending: URL? = nil, now: Date) throws {
    let directory = url.deletingLastPathComponent()
    let day = dayFormatter.string(from: now)
    var name = lockedPrefix + day + ".sqlite"
    var n = 2
    while FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) {
      name = lockedPrefix + day + "-\(n).sqlite"
      n += 1
    }
    let target = directory.appendingPathComponent(name)
    for (from, to) in zip(HindsightDatabase.files(at: url), HindsightDatabase.files(at: target))
    where FileManager.default.fileExists(atPath: from.path) {
      try FileManager.default.moveItem(at: from, to: to)
    }
    if let pending, FileManager.default.fileExists(atPath: pending.path) {
      try FileManager.default.moveItem(at: pending, to: pendingFile(of: target))
    }
  }

  /// Where a set-aside copy keeps the clears that waited for it.
  static func pendingFile(of copy: URL) -> URL {
    copy.deletingPathExtension().appendingPathExtension("pending.json")
  }

  /// The set-aside copies in `directory`, oldest first.
  public static func lockedCopies(in directory: URL) -> [LockedCopy] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter { $0.hasPrefix(lockedPrefix) && $0.hasSuffix(".sqlite") }.sorted().compactMap { name in
      let url = directory.appendingPathComponent(name)
      let stamp = name.dropFirst(lockedPrefix.count).prefix(10)
      guard let day = dayFormatter.date(from: String(stamp)) else { return nil }
      let bytes = HindsightDatabase.files(at: url).reduce(0) {
        $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0)
      }
      return LockedCopy(url: url, day: day, bytes: bytes)
    }
  }

  /// Deletes the set-aside copies in `directory`, with their WAL and shared-memory files.
  public static func deleteLockedCopies(in directory: URL) {
    for copy in lockedCopies(in: directory) {
      for file in HindsightDatabase.files(at: copy.url) + [pendingFile(of: copy.url)] { try? FileManager.default.removeItem(at: file) }
    }
  }

  private static var dayFormatter: DateFormatter {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = Calendar(identifier: .gregorian)
    f.dateFormat = "yyyy-MM-dd"
    return f
  }
}
