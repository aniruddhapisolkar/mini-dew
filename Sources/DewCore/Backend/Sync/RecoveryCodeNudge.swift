import Foundation

/// The nudge to make a recovery code: a card under
/// the pages once this Mac has the account's key (confirmed by the server) and the account has no code saved for it;
/// again 14 days after a Not now; never after two. Settings › Account › Sync keeps its row whatever the nudge does.
/// Counted per key (`live.accountKeyID`, in `live.syncedAccountID`): a new key (Reset account with a new key) has no code
/// yet, and its card comes back. Not nows counted per account before carry over to the key the account names when
/// first read.
@MainActor
public enum RecoveryCodeNudge {
  static let dismissals = "sync.recoveryNudge.dismissals"
  static let lastDismissed = "sync.recoveryNudge.lastDismissed"
  public static let againAfter: TimeInterval = 14 * 86_400

  public static func shows(live: LiveSyncService?, defaults: UserDefaults, now: Date = Date()) -> Bool {
    guard let live, live.isActive, live.canMakeRecoveryCode, live.recoveryMade == nil, !live.recoverySaving,
          let slot = slot(live, defaults) else { return false }
    switch defaults.integer(forKey: key(dismissals, slot)) {
    case 0: return true
    case 1: return now.timeIntervalSince1970 - defaults.double(forKey: key(lastDismissed, slot)) >= againAfter
    default: return false
    }
  }

  /// Not now.
  public static func notNow(live: LiveSyncService?, defaults: UserDefaults, now: Date = Date()) {
    guard let slot = slot(live, defaults) else { return }
    defaults.set(defaults.integer(forKey: key(dismissals, slot)) + 1, forKey: key(dismissals, slot))
    defaults.set(now.timeIntervalSince1970, forKey: key(lastDismissed, slot))
  }

  /// The account and the key its Not nows are counted for, with the account's earlier count carried over to it.
  private static func slot(_ live: LiveSyncService?, _ defaults: UserDefaults) -> String? {
    guard let account = live?.syncedAccountID, let keyID = live?.accountKeyID else { return nil }
    let slot = "\(account.uuidString).\(keyID)"
    for name in [dismissals, lastDismissed] {
      let earlier = "\(name).\(account.uuidString)"
      guard let value = defaults.object(forKey: earlier) else { continue }
      if defaults.object(forKey: key(name, slot)) == nil { defaults.set(value, forKey: key(name, slot)) }
      defaults.removeObject(forKey: earlier)
    }
    return slot
  }

  static func key(_ name: String, _ slot: String) -> String { "\(name).\(slot)" }

  /// Forgets the account's Not nows, every key's (tests).
  public static func forget(live: LiveSyncService?, defaults: UserDefaults) {
    guard let account = live?.syncedAccountID else { return }
    let prefixes = [dismissals, lastDismissed].map { "\($0).\(account.uuidString)" }
    for name in defaults.dictionaryRepresentation().keys where prefixes.contains(where: name.hasPrefix) {
      defaults.removeObject(forKey: name)
    }
  }
}

/// Settings › Account › Sync's "Recovery code" row, once the account's history is sealed: what it says, and
/// its button, which opens the recovery code page.
public enum RecoveryCodeRow {
  public static let title = "Recovery code"

  @MainActor
  public static func texts(_ live: LiveSyncService) -> (subtitle: String, button: String) {
    if live.needsHistoryKey { return ("Type it to read your synced data on this Mac.", "Enter code") }
    if live.recoverySaving { return ("Saving as soon as you're online.", "Open") }
    if let made = live.recoveryMade {
      return ("Made \(made.formatted(date: .abbreviated, time: .omitted)). The way back in if you lose every Mac.", "Make a new one")
    }
    return ("Not made yet. Your way back in if you lose every Mac.", "Make one")
  }
}
