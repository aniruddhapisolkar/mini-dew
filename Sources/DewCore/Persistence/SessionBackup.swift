import Foundation
import GRDB

/// A copy of the database before live sync replaces this Mac's session with the account's
/// (`<data>/Backups/before-account-session-<time>.sqlite`).
/// Without incognito workspaces: nothing of private browsing in another copy, and the replace never touches them. Without
/// the tour's Playground too: it is practice, not the person's session.
public enum SessionBackup {
  public nonisolated static let prefix = "before-account-session-"
  /// Snapshot sync's backups (through 0.0.41), nothing reads them since live sync: removed at launch.
  public nonisolated static let snapshotSyncPrefix = "before-cloud-session-"

  /// Removes snapshot sync's backups (and their `-wal`, `-shm` or `-journal`) from every `Backups` it wrote to: the
  /// root's, from before accounts had their own data or with `--account-data=off`, and each account folder's. The
  /// folders and everything else in them stay; whatever can't be listed or removed is left, for the next launch.
  public nonisolated static func removeSnapshotSyncBackups(root: URL) {
    let fm = FileManager.default
    let accounts = root.appendingPathComponent(AccountDataFolders.directoryName, isDirectory: true)
    let folders = ((try? fm.contentsOfDirectory(atPath: accounts.path)) ?? [])
      .filter { $0 != AccountDataFolders.websiteDataDirectoryName }
      .map { accounts.appendingPathComponent($0, isDirectory: true) }
    for folder in [root] + folders {
      let backups = folder.appendingPathComponent("Backups", isDirectory: true)
      for name in (try? fm.contentsOfDirectory(atPath: backups.path)) ?? [] where name.hasPrefix(snapshotSyncPrefix) {
        try? fm.removeItem(at: backups.appendingPathComponent(name, isDirectory: false))
      }
    }
  }

  /// `Backups` beside the database's file (nil: in memory).
  public nonisolated static func directory(beside database: AppDatabase) -> URL? {
    let path = database.writer.path
    guard path.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("Backups", isDirectory: true)
  }

  /// Copies the database (SQLite online backup) into `directory`; returns the file.
  public static func copy(_ database: AppDatabase, to directory: URL, now: Date) async throws -> URL {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
    let stamp = "\(prefix)\(formatter.string(from: now))"
    return try await Task.detached(priority: .userInitiated) {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      // A name no backup has (the clocks going back an hour, a corrected clock): an older backup is never opened,
      // overwritten, or removed by the cleanup below, which only ever removes this call's own file.
      var url = directory.appendingPathComponent("\(stamp).sqlite", isDirectory: false)
      var n = 0
      while ["", "-wal", "-shm", "-journal"].contains(where: { FileManager.default.fileExists(atPath: url.path + $0) }) {
        n += 1
        url = directory.appendingPathComponent("\(stamp)-\(n).sqlite", isDirectory: false)
      }
      var destination: DatabaseQueue?
      do {
        let queue = try DatabaseQueue(path: url.path)
        destination = queue
        try database.writer.backup(to: queue)
        try queue.inDatabase { db in
          try db.execute(sql: "PRAGMA secure_delete = ON")
          // Nor the tour's Playground (legacy workspace) or ephemeral practice pages staged in a real workspace.
          // Literal prefix compare (never LIKE: `PlaygroundPages.addressPrefix` contains `%` characters).
          let playground = Workspace.playgroundWorkspaceID.uuidString
          let prefix = PlaygroundPages.addressPrefix
          try db.execute(sql: "DELETE FROM tab WHERE workspaceId IN (SELECT id FROM workspace WHERE isPrivate OR id = ?)", arguments: [playground])
          try db.execute(sql: "DELETE FROM tab WHERE substr(url, 1, length(?)) = ? COLLATE BINARY", arguments: [prefix, prefix])
          try db.execute(sql: "DELETE FROM workspace WHERE isPrivate OR id = ?", arguments: [playground])
          // One file: out of WAL, everything is in it and no -wal or -shm is left beside it.
          try db.execute(sql: "PRAGMA journal_mode = DELETE")
        }
        try queue.close()
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
      } catch {
        // A copy that failed half-way (a full disk) isn't left behind for every retry to add another.
        try? destination?.close()
        for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        throw error
      }
      return url
    }.value
  }
}
