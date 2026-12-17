import Foundation

/// Which set of favorites a workspace shows (by profile): the workspaces on a profile
/// share its set, signed in with that profile's cookies — Personal's (the shared set) or another profile's own. A private
/// workspace shows the shared set, only to open (`Workspace.editableFavoriteScope`).
public enum FavoriteScope: Hashable, Sendable {
  case shared
  /// The favorites of the profile with this id (`BrowserProfile`, never Personal), loaded in it. A profile adopted from a
  /// workspace that had a profile of its own before profiles has that workspace's id, so its set kept its key.
  case profile(UUID)

  /// The Chromium profile the scope's favorites load in.
  public var engineProfile: ProfileKind {
    switch self {
    case .shared: return .shared
    case .profile(let id): return BrowserProfile.engineProfile(for: id)
    }
  }

  /// The profile whose set it is (nil: Personal's, the shared set).
  public var profileID: UUID? {
    switch self {
    case .shared: return nil
    case .profile(let id): return id
    }
  }

  /// The set of a profile (`Workspace.profileID`; nil: Personal, the shared set).
  public init(profileID: UUID?) {
    guard let profileID, profileID != BrowserProfile.personalID else { self = .shared; return }
    self = .profile(profileID)
  }

  /// As stored (`FavoriteRecord.scope`): nil for the shared set, else the profile's id.
  public var storageKey: String? {
    switch self {
    case .shared: return nil
    case .profile(let id): return id.uuidString
    }
  }

  public init?(storageKey: String?) {
    guard let storageKey else { self = .shared; return }
    guard let id = UUID(uuidString: storageKey) else { return nil }
    self = .profile(id)
  }
}

/// Where a favorite was in its workspace as a page, so unfavoriting puts it back there; a subpage goes back under its parent.
public struct FavoriteOrigin: Hashable, Sendable {
  public var workspaceID: UUID
  /// The top-level page before it, or before its parent for a subpage (nil: it, or its parent, was first). A subpage
  /// made a favorite before 2026-10-01 has its parent here.
  public var previousTabID: UUID?
  /// The page it was a subpage of (nil: a top-level page).
  public var parentTabID: UUID?
  /// A subpage: the subpage of the same parent it followed (nil: it was the first).
  public var previousSiblingID: UUID?

  public init(workspaceID: UUID, previousTabID: UUID?, parentTabID: UUID? = nil, previousSiblingID: UUID? = nil) {
    self.workspaceID = workspaceID
    self.previousTabID = previousTabID
    self.parentTabID = parentTabID
    self.previousSiblingID = previousSiblingID
  }
}

extension Workspace {
  /// The favorites this workspace shows: its profile's. A private workspace shows the shared set, the default profile's.
  public var favoriteScope: FavoriteScope {
    isPrivate ? .shared : FavoriteScope(profileID: profileID)
  }

  /// The set this workspace's pages become favorites in, its favorites added to and unfavorited into: none for a private one
  /// (nothing it opens is kept; a favorite unfavorited there would take the shared profile's page into it).
  public var editableFavoriteScope: FavoriteScope? {
    isPrivate ? nil : favoriteScope
  }
}
