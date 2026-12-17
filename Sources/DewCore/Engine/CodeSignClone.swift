import Foundation

/// Chromium's code-sign clone (`MacAppCodeSignClone`, on by default): at engine start it clones the running app into a
/// temporary folder and hard-links the app's executable into the clone. That keeps the running executable reachable on
/// disk, and the running app's code signature valid, if the bundle is replaced on disk while it runs (an update staged
/// under it). When the app sits in Downloads, Desktop or Documents, that link reads out of a folder macOS guards, and
/// macOS asks "Dew would like to access files in your Downloads folder" over the welcome card. There the clone is
/// turned off; everywhere else (Applications, a translocated copy, a disk image) it stays on. Dew's updates install
/// after it quits, so only a copy replaced by hand while it runs loses what the clone keeps.
public enum CodeSignClone {
  public static let feature = "MacAppCodeSignClone"
  /// The home folders macOS asks about before an app reads them.
  static let guardedFolders = ["Downloads", "Desktop", "Documents"]

  /// Whether `bundlePath` lies inside one of `home`'s guarded folders, at any depth. The paths are compared as written,
  /// component by component and ignoring case (the default APFS volume ignores it): nothing on disk is read, so a home
  /// reached through a symlink the bundle path doesn't share isn't matched, and the clone stays on there as before.
  public static func isInGuardedFolder(bundlePath: String, home: String) -> Bool {
    let bundle = components(bundlePath)
    let homeParts = components(home)
    guard !homeParts.isEmpty, bundle.count > homeParts.count + 1,
          zip(bundle, homeParts).allSatisfy({ $0.caseInsensitiveCompare($1) == .orderedSame }) else {
      return false
    }
    let folder = bundle[homeParts.count]
    return guardedFolders.contains { $0.caseInsensitiveCompare(folder) == .orderedSame }
  }

  /// `switches` with the feature added to `disable-features`, after any features already there, when the app runs from
  /// a guarded folder; otherwise unchanged.
  public static func applying(bundlePath: String, home: String, to switches: [String: String?]) -> [String: String?] {
    guard isInGuardedFolder(bundlePath: bundlePath, home: home) else { return switches }
    var switches = switches
    let passed = switches["disable-features"].flatMap { $0 }.map { [$0] } ?? []
    switches["disable-features"] = .some((passed + [feature]).joined(separator: ","))
    return switches
  }

  /// `path`'s components, with empty ones and `.` dropped and `..` taking the one before it: text only, no disk reads.
  private static func components(_ path: String) -> [String] {
    var parts: [String] = []
    for part in path.split(separator: "/") where part != "." {
      if part == ".." { _ = parts.popLast() } else { parts.append(String(part)) }
    }
    return parts
  }
}
