import Foundation
import Observation

/// Remembers which workspaces had their loose side page (split screen) open on this Mac, so switching to a workspace
/// with no side page or with its side page closed and then returning reopens the side page only where it was left open.
///
/// Local to this Mac (never synced): non-private workspace IDs are stored in the open account's defaults as an array of
/// UUID strings. Private (incognito) workspaces are tracked in memory only while running and never written to defaults.
@MainActor
@Observable
public final class WorkspaceSidePageMemory {
  nonisolated static let defaultsKey = "workspaceSidePageOpen"

  /// Workspaces whose loose side page is remembered as open (persisted non-private and in-memory private).
  public private(set) var openWorkspaceIDs: Set<UUID> = []

  @ObservationIgnored private var persistedWorkspaceIDs: Set<UUID> = []
  @ObservationIgnored private let defaults: UserDefaults?

  public init(defaults: UserDefaults? = nil) {
    self.defaults = defaults
    if let defaults, let raw = defaults.stringArray(forKey: Self.defaultsKey) {
      let loaded = Set(raw.compactMap(UUID.init(uuidString:)))
      persistedWorkspaceIDs = loaded
      openWorkspaceIDs = loaded
    }
  }

  /// Whether `workspace` is remembered as having its loose side page open.
  public func isOpen(_ workspace: Workspace) -> Bool {
    openWorkspaceIDs.contains(workspace.id)
  }

  /// Whether the workspace with `workspaceID` is remembered as having its loose side page open.
  public func isOpen(workspaceID: UUID) -> Bool {
    openWorkspaceIDs.contains(workspaceID)
  }

  /// Updates whether `workspace` has its loose side page open. Private workspaces stay in memory only.
  public func setOpen(_ open: Bool, for workspace: Workspace) {
    let id = workspace.id
    if open {
      if !openWorkspaceIDs.contains(id) { openWorkspaceIDs.insert(id) }
      if workspace.isPrivate {
        if persistedWorkspaceIDs.remove(id) != nil { savePersisted() }
      } else if persistedWorkspaceIDs.insert(id).inserted {
        savePersisted()
      }
    } else {
      if openWorkspaceIDs.contains(id) { openWorkspaceIDs.remove(id) }
      if persistedWorkspaceIDs.remove(id) != nil { savePersisted() }
    }
  }

  /// A workspace turned private: keep any open state for this session only and remove its ID from defaults.
  public func workspaceTurnedPrivate(_ workspaceID: UUID) {
    if persistedWorkspaceIDs.remove(workspaceID) != nil { savePersisted() }
  }

  /// Removes `workspaceID` from both memory and defaults (workspace archived or deleted).
  public func forget(_ workspaceID: UUID) {
    if openWorkspaceIDs.contains(workspaceID) { openWorkspaceIDs.remove(workspaceID) }
    if persistedWorkspaceIDs.remove(workspaceID) != nil { savePersisted() }
  }

  /// Drops any workspace IDs not in `workspaceIDs` (called on launch after loading the library).
  public func prune(keeping workspaceIDs: Set<UUID>) {
    let keptOpen = openWorkspaceIDs.intersection(workspaceIDs)
    if keptOpen != openWorkspaceIDs { openWorkspaceIDs = keptOpen }
    let keptPersisted = persistedWorkspaceIDs.intersection(workspaceIDs)
    if keptPersisted != persistedWorkspaceIDs {
      persistedWorkspaceIDs = keptPersisted
      savePersisted()
    }
  }

  private func savePersisted() {
    guard let defaults else { return }
    if persistedWorkspaceIDs.isEmpty {
      defaults.removeObject(forKey: Self.defaultsKey)
    } else {
      defaults.set(persistedWorkspaceIDs.map(\.uuidString).sorted(), forKey: Self.defaultsKey)
    }
  }
}
