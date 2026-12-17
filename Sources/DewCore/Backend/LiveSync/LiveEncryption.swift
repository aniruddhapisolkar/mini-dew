import Foundation

/// Turning encrypted sync on from the app: the server's routes,
/// and what Settings' row, its dialog and the sidebar's nudge say. One way: nothing here turns it off.
extension DewAPIClient {
  /// `GET /v1/sync/encryption`.
  public struct EncryptionStatus: Decodable, Sendable, Equatable {
    public struct OlderMac: Decodable, Sendable, Equatable {
      /// When that Mac last synced (ms).
      public var lastSynced: Double

      public init(lastSynced: Double) { self.lastSynced = lastSynced }
    }

    /// The account is switched on (its next Mac to sync makes the key), or already sealed.
    public var on: Bool
    public var sealed: Bool
    /// Settings shows Turn on: the rollout is past `manual`.
    public var offer: Bool
    /// The sidebar's card may show: the rollout is at `nudge`, the account is off, and every Mac seen in 30 days seals.
    public var nudge: Bool
    /// The account's Macs seen in the last 30 days that run a Dew that doesn't seal, newest first: they pause until
    /// Dew updates.
    public var olderMacs: [OlderMac]

    public init(on: Bool, sealed: Bool = false, offer: Bool, nudge: Bool, olderMacs: [OlderMac] = []) {
      self.on = on
      self.sealed = sealed
      self.offer = offer
      self.nudge = nudge
      self.olderMacs = olderMacs
    }
  }

  public func encryptionStatus(token: String) async throws -> EncryptionStatus {
    var r = request("GET", "/v1/sync/encryption", token: token)
    r.cachePolicy = .reloadIgnoringLocalCacheData
    r.setValue("1", forHTTPHeaderField: Self.sealingHeader)
    return try Self.decode(EncryptionStatus.self, try await send(r))
  }

  /// `POST /v1/sync/encryption`: switches the account on. Refused (403 `not_offered`) while the rollout is `manual`.
  public func turnOnEncryption(token: String) async throws -> EncryptionStatus {
    var r = request("POST", "/v1/sync/encryption", token: token)
    r.setValue("1", forHTTPHeaderField: Self.sealingHeader)
    return try Self.decode(EncryptionStatus.self, try await send(r))
  }
}

/// What Settings › Account › Sync's "End-to-end encryption" row, its dialog and the sidebar's nudge say, and when the
/// nudge shows.
@MainActor
public enum EncryptionOffer {
  nonisolated public static let title = "End-to-end encryption"
  nonisolated public static let offLine = "Only your Macs and iPhone can read what Dew syncs, not Dew's server."
  nonisolated public static let onLine = "On. Only your Macs and iPhone can read what Dew syncs."
  nonisolated public static let encrypting = "Encrypting…"
  nonisolated public static let turnOn = "Turn on"

  nonisolated public static let dialogTitle = "Turn on end-to-end encryption?"
  nonisolated public static let dialogMessage = "Only your Macs and iPhone will be able to read your synced data. You can't turn this off."
  nonisolated public static let nudgeWords = "Encrypt your synced data so only your Macs can read it"
  /// An agent's Turn on (`AgentInput.refused`).
  nonisolated public static let agentRefusal = "Only you can turn on encryption."
  /// An agent's Not now on the card (two hide it for good).
  nonisolated public static let agentNotNowRefusal = "Only you can put off turning on encryption."

  /// What the row shows.
  public enum Row: Equatable {
    /// Off, and offered: Turn on.
    case off
    /// On: this Mac seals what it has (the key is made, `migrated` not sent yet).
    case encrypting
    case on
  }

  /// The row, or nil when it isn't shown: off and not offered (the rollout's `manual`), or not known yet.
  public static func row(_ live: LiveSyncService) -> Row? {
    if live.encrypting { return .encrypting }
    if live.encryptionOn { return .on }
    return live.encryption?.offer == true ? .off : nil
  }

  /// The dialog's line about the account's older Macs, if it has any.
  public static func olderMacsLine(_ macs: [DewAPIClient.EncryptionStatus.OlderMac]) -> String? {
    guard let newest = macs.first else { return nil }
    if macs.count == 1 {
      let date = Date(timeIntervalSince1970: newest.lastSynced / 1000).formatted(.dateTime.day().month(.abbreviated))
      return "A Mac that last synced on \(date) runs an older Dew. It stops syncing until Dew updates."
    }
    return "\(macs.count) of your Macs run an older Dew. They stop syncing until Dew updates."
  }

  // MARK: The nudge

  static let dismissals = "sync.encryptionNudge.dismissals"
  static let lastDismissed = "sync.encryptionNudge.lastDismissed"
  public static let againAfter: TimeInterval = 14 * 86_400

  /// The sidebar's card: once the server says so (`nudge`: the rollout's at `nudge`, the account is off and every Mac
  /// seen in 30 days seals), while this Mac doesn't know the account as on; again 14 days after a Not now; never after
  /// two. Counted per account, as the recovery code's nudge.
  public static func showsNudge(live: LiveSyncService?, defaults: UserDefaults, now: Date = Date()) -> Bool {
    guard let live, live.isActive, !live.updateRequired, !live.encryptionOn, live.encryption?.nudge == true,
          let account = live.syncedAccountID else { return false }
    switch defaults.integer(forKey: key(dismissals, account)) {
    case 0: return true
    case 1: return now.timeIntervalSince1970 - defaults.double(forKey: key(lastDismissed, account)) >= againAfter
    default: return false
    }
  }

  /// Not now: the person's alone, as Turn on is (two hide the card for good). False when refused.
  @discardableResult
  public static func nudgeNotNow(live: LiveSyncService?, defaults: UserDefaults, now: Date = Date()) -> Bool {
    if AgentInput.refuse(agentNotNowRefusal) { return false }
    guard let account = live?.syncedAccountID else { return false }
    defaults.set(defaults.integer(forKey: key(dismissals, account)) + 1, forKey: key(dismissals, account))
    defaults.set(now.timeIntervalSince1970, forKey: key(lastDismissed, account))
    return true
  }

  static func key(_ name: String, _ account: UUID) -> String { "\(name).\(account.uuidString)" }

  /// Forgets the account's Not nows (tests).
  public static func forgetNudge(live: LiveSyncService?, defaults: UserDefaults) {
    guard let account = live?.syncedAccountID else { return }
    for name in [dismissals, lastDismissed] { defaults.removeObject(forKey: key(name, account)) }
  }
}
