import Foundation
import Observation

/// Version history's state for Settings: the list as the server
/// answers it (`VersionHistory.entries`), the restore going on, and what failed. Settings' version history (`VersionHistorySettings`) draws it.
@MainActor @Observable
public final class VersionHistoryModel {
  public enum State: Equatable {
    case loading
    case loaded([VersionHistoryEntry])
    /// The one line that says what went wrong (design rule W9); "Try again" loads again.
    case failed(String)
  }

  public private(set) var state: State = .loading
  /// The version being restored.
  public private(set) var restoring: String?
  public private(set) var restoreError: String?
  /// The server's clock when the list came, for "today" in the titles.
  public private(set) var now = Date()

  public init() {}

  public func load(_ live: LiveSyncService?) async {
    guard let live, let token = live.account.token else {
      state = .failed("Sign in to see earlier versions.")
      return
    }
    if case .failed = state { state = .loading }
    do {
      let list = try await live.api.liveVersions(token: token)
      now = Date(timeIntervalSince1970: list.now / 1000)
      state = .loaded(VersionHistory.entries(list))
    } catch {
      state = .failed("Couldn't load earlier versions. \(DewAccount.message(error))")
    }
  }

  /// Restores `entry` on every Mac; true when it went through.
  public func restore(_ entry: VersionHistoryEntry, live: LiveSyncService?) async -> Bool {
    guard let live, restoring == nil else { return false }
    restoring = entry.id
    restoreError = nil
    defer { restoring = nil }
    do {
      try await live.restoreVersion(entry.id)
      return true
    } catch {
      restoreError = "Couldn't restore it. \(DewAccount.message(error))"
      return false
    }
  }

  public func title(_ entry: VersionHistoryEntry) -> String { VersionHistory.title(entry, now: now) }
  public func clock(_ entry: VersionHistoryEntry) -> String { VersionHistory.clock(entry, now: now) }
  public func subtitle(_ entry: VersionHistoryEntry) -> String { VersionHistory.subtitle(entry) }

  /// The confirmation: what goes back to when, on every Mac. No warning about open pages (none needed).
  public func confirmation(_ entry: VersionHistoryEntry, restore: @escaping @MainActor () -> Void, cancel: @escaping @MainActor () -> Void) -> SensitiveOperation {
    SensitiveOperation(
      title: "Restore your sidebar from \(clock(entry))?",
      message: "Your workspaces, pages and Shelves go back to how they were \(entry.ago.lowercased()), on all your Macs.",
      icon: .symbol("clock.arrow.circlepath"),
      buttons: [
        ModalButton(title: "Restore", style: .mainAction) { restore() },
        ModalButton(title: "Cancel", style: .cancelAction) { cancel() },
      ])
  }

  public static let sheetTitle = "Restore a previous version"
  public static let sheetSubtitle = "Dew keeps your sidebar and Shelves for 7 days."
  public static let empty = "No earlier versions yet."

  public static func restoredToast(_ entry: VersionHistoryEntry, clock: String) -> ToastRequest {
    ToastRequest(title: "Sidebar restored", subtitle: "From \(clock), on all your Macs.", icon: "clock.arrow.circlepath", sentiment: .positive)
  }
}
