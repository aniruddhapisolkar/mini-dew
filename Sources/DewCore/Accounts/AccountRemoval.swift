import Foundation
import GRDB

/// What an account's folder says about its sync, read while no one is signed in (the sign-in card's Remove from this
/// Mac question): only what the folder keeps, nothing tracked for it.
public struct StoredSync: Equatable, Sendable {
  /// Auto-sync's switches (`SyncService.Keys`, in the folder's `settings.plist`).
  public var workspaces = false
  public var cookies = false
  /// The last sync that finished (`sync.lastSync`).
  public var lastSync: Date?
  /// Changes made here the server hasn't confirmed (live sync's records with `pending`); nil: not read.
  public var unsentChanges: Int?
  /// The key the history is sealed with (live sync's `historyKeys`); nil: readable, or not read.
  public var sealedKeyID: String?
  /// When the account's recovery code was made, as this Mac recorded it, once the server has it (a code whose wrap
  /// never reached the server opens nothing).
  public var recoveryMade: Date?

  public init(workspaces: Bool = false, cookies: Bool = false, lastSync: Date? = nil, unsentChanges: Int? = nil,
              sealedKeyID: String? = nil, recoveryMade: Date? = nil) {
    self.workspaces = workspaces
    self.cookies = cookies
    self.lastSync = lastSync
    self.unsentChanges = unsentChanges
    self.sealedKeyID = sealedKeyID
    self.recoveryMade = recoveryMade
  }

  public var isOn: Bool { workspaces || cookies }
}

extension AccountDataFolders {
  /// What the folder `name` keeps about sync (`StoredSync`). Its database is opened read only, and only when it's
  /// there; what can't be read stays unknown.
  public func storedSync(folderNamed name: String) -> StoredSync {
    var sync = StoredSync()
    let folder = folderURL(name)
    if let data = try? Data(contentsOf: folder.appendingPathComponent(Self.settingsFileName)),
       let settings = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
      sync.workspaces = settings[SyncService.Keys.syncsWorkspaces] as? Bool == true
      sync.cookies = settings[SyncService.Keys.syncsCookies] as? Bool == true
      sync.lastSync = (settings[SyncService.Keys.lastSync] as? Double).map(Date.init(timeIntervalSince1970:))
    }
    let database = folder.appendingPathComponent(Self.databaseFileName)
    guard FileManager.default.fileExists(atPath: database.path) else { return sync }
    var config = Configuration()
    config.readonly = true
    config.label = "Dew account removal"
    guard let queue = try? DatabaseQueue(path: database.path, configuration: config) else { return sync }
    defer { try? queue.close() }
    _ = try? queue.read { db in
      if try db.tableExists(LiveRecordRow.databaseTableName) {
        sync.unsentChanges = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(LiveRecordRow.databaseTableName) WHERE pending IS NOT NULL")
      }
      if try db.tableExists(LiveMetaRecord.databaseTableName),
         let json = try String.fetchOne(db, sql: "SELECT value FROM \(LiveMetaRecord.databaseTableName) WHERE key = ?",
                                        arguments: [LiveMetaRecord.historyKeys]),
         let keys = try? JSONDecoder().decode(LiveSyncState.HistoryKeys.self, from: Data(json.utf8)) {
        sync.sealedKeyID = keys.keyID
        if let made = keys.recoveryMade, !keys.unsent.contains("recovery") { sync.recoveryMade = Date(timeIntervalSince1970: made / 1000) }
      }
    }
    return sync
  }
}

/// The question before Remove from this Mac. Remove deletes this Mac's copy of an encrypted account's sync key after
/// the question's warning (warn, then delete); iCloud Keychain's copy is never deleted (it's on
/// the person's other devices).
public enum RemoveFromMac {
  public static let title = "Remove from this Mac?"

  /// The question for This Mac's own data (no account, so no sync; its passwords were only ever on this Mac).
  public static let thisMacText = "Deletes the workspaces, pages, history, website logins and passwords used on this Mac without an account. You can't undo this."

  /// The question's text: what's deleted, what sync means for it, and what reading its synced data again needs.
  @MainActor
  public static func text(email: String, sync: StoredSync, iCloudKeyID: String?, now: Date = Date()) -> String {
    let deleted = "Deletes **\(email)**'s workspaces, pages, history, website logins, cards and addresses, and the passwords saved only on this Mac. You can't undo this."
    return ([deleted, syncLine(sync, now: now)] + [keyLine(sync, iCloudKeyID: iCloudKeyID)].compactMap { $0 }).joined(separator: "\n\n")
  }

  @MainActor
  static func syncLine(_ sync: StoredSync, now: Date) -> String {
    guard sync.isOn else { return "Sync is off for this account, so it's only on this Mac." }
    guard let last = sync.lastSync else { return "Sync is on but hasn't finished yet, so it's only on this Mac for now." }
    let line = "Sync is on. Last synced \(SyncService.relative(last, now: now))"
    switch sync.unsentChanges {
    case 0?: return line + ", with nothing left to sync."
    case let n? where n > 0: return line + ". \(n == 1 ? "1 change hasn't" : "\(n) changes haven't") synced and will be lost."
    default: return line + ": changes made after that are deleted with it."
    }
  }

  /// An encrypted account whose key iCloud Keychain doesn't have: what reading its synced data again takes once this
  /// Mac's key is gone. Phase 1 can't tell how many devices have the key, so it never says either way.
  static func keyLine(_ sync: StoredSync, iCloudKeyID: String?) -> String? {
    guard let sealed = sync.sealedKeyID, iCloudKeyID != sealed else { return nil }
    if let made = sync.recoveryMade {
      return "Before removing, make sure you have your recovery code (made \(made.formatted(date: .abbreviated, time: .omitted))) or another device signed in to this account. You'll need one of them to access your synced data."
    }
    return "**No recovery code was made for this account.** If no other device has its key, its synced data can't be accessed again."
  }
}
