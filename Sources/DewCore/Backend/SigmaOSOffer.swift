import Foundation

/// A SigmaOS account setup's import step can list as its own source (`ImportBrowser.sigmaOSAccount`). Only Dew's own
/// build finds one.
public struct SigmaOSAccountListing: Equatable, Sendable {
  /// When the account was last used (nil: not known).
  public var lastUsed: Date?
  /// Its website logins and site settings can come over too.
  public var bringsLogins: Bool

  public init(lastUsed: Date?, bringsLogins: Bool) {
    self.lastUsed = lastUsed
    self.bringsLogins = bringsLogins
  }
}

/// Which SigmaOS rows setup's "Bring it all over" lists: this Mac's SigmaOS (`ImportBrowser.sigmaOS`), the SigmaOS
/// account (`ImportBrowser.sigmaOSAccount`), or both, newer first. Most SigmaOS users last used it
/// on this Mac and see one row. A Mac where SigmaOS was barely used also gets the account: its store is missing (the
/// local row goes), or the account was used more than a day after the store last changed. A store whose date can't be
/// read, or an account without a last use, lists both, this Mac's first.
public enum SigmaOSSources {
  public struct Listing: Equatable, Sendable {
    public var local: Bool
    public var account: Bool
    /// The account's row comes before this Mac's.
    public var accountFirst: Bool
  }

  /// How much newer the account's last use must be than this Mac's store.
  public static let newerBy: TimeInterval = 24 * 60 * 60

  /// `localListed`: this Mac's SigmaOS is on the list (`ImportSystem.listsSigmaOS`). `localStore`: its store is there.
  /// `localChanged`: the store's (or its write-ahead log's) file date, nil when it couldn't be read.
  public static func listing(account: SigmaOSAccountListing?, localListed: Bool, localStore: Bool, localChanged: Date?) -> Listing {
    guard let account else { return Listing(local: localListed, account: false, accountFirst: false) }
    guard localListed, localStore else { return Listing(local: false, account: true, accountFirst: true) }
    guard let changed = localChanged, let used = account.lastUsed else { return Listing(local: true, account: true, accountFirst: false) }
    let newer = used.timeIntervalSince(changed) > newerBy
    return Listing(local: true, account: newer, accountFirst: newer)
  }
}
