import Foundation

/// A join's question (`LiveSyncService.joinQuestion`): this Mac and the account both have a session. Counts only.
public struct LiveJoinQuestion: Equatable, Sendable {
  public struct Count: Equatable, Sendable {
    public var workspaces = 0
    public var pages = 0

    public init(workspaces: Int = 0, pages: Int = 0) {
      self.workspaces = workspaces
      self.pages = pages
    }
  }

  public var mac: Count
  public var account: Count
  /// The account's epoch it was asked for: an answer to it doesn't hold after a reset.
  public var epoch: Int?

  public init(mac: Count, account: Count, epoch: Int? = nil) {
    self.mac = mac
    self.account = account
    self.epoch = epoch
  }
}

/// The join's two answers. There's no "replace the account with this Mac's": "Reset account" clears
/// the account and this Mac sends its session again; the other Macs wait for it, then ask.
public enum LiveJoinChoice: Sendable, Equatable {
  /// Both sessions: the account's values win for what both have, the rest of this Mac's goes up.
  case combine
  /// The account's session replaces this Mac's workspaces, pages, folders, dividers and favorites, after a backup.
  case useAccount
}
