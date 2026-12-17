import Foundation

/// A setup plan, checked (`SetupPlanCheck`): what Dew shows in the preview and applies (`SetupApplier`), with real
/// objects instead of ids. Everything in it is allowed: every page is placed once, on its own profile; no page closes.
@MainActor
public struct SetupChange {
  public enum Target {
    case existing(Workspace)
    /// A workspace setup makes, with the id it will have (so rules can name it) and its pages' profile.
    case new(id: UUID, profileID: UUID?)
  }

  public struct DividerTarget {
    public let existing: PageDivider?
    public let name: String
    public let pages: [BrowserTab]
  }

  public struct FolderTarget {
    /// The folder there is (it comes along; from another workspace it moves over), or nil for a new one.
    public let existing: PageFolder?
    public let name: String
    public let icon: String?
    /// Pages loose in it, then the dividers with theirs.
    public let pages: [BrowserTab]
    public let dividers: [DividerTarget]
    /// A new folder made from a bookmark folder (`bf…`).
    public internal(set) var fromBookmarks = false

    public var allPages: [BrowserTab] { pages + dividers.flatMap(\.pages) }
  }

  public enum Entry {
    case page(BrowserTab)
    case folder(FolderTarget)

    public var pages: [BrowserTab] {
      switch self {
      case .page(let page): [page]
      case .folder(let folder): folder.allPages
      }
    }
  }

  public struct WorkspaceTarget {
    /// The plan's id for it (`w…` or `n…`).
    public let key: String
    public let target: Target
    public let title: String
    public let icon: String?
    public let why: String?
    /// Top of Main, pinned (those not pinned yet are pinned).
    public let pinned: [BrowserTab]
    public let entries: [Entry]

    public var isNew: Bool { if case .new = target { true } else { false } }
    public var workspace: Workspace? { if case .existing(let ws) = target { ws } else { nil } }
    public var id: UUID {
      switch target {
      case .existing(let ws): ws.id
      case .new(let id, _): id
      }
    }
    /// Every page it places, top to bottom.
    public var pages: [BrowserTab] { pinned + entries.flatMap(\.pages) }
  }

  public enum FavoriteItem {
    /// A favorite it already has.
    case keep(BrowserTab)
    /// A page that becomes a favorite (it leaves its workspace).
    case page(BrowserTab)
    /// A site the person has, opened as a new favorite.
    case site(host: String, url: URL)
    /// A bookmark, copied as a new favorite (its tab, made on Apply; `SetupChange.made`).
    case bookmark(BrowserTab)
  }

  /// A page setup makes from a bookmark (`b…`): a new tab, unloaded, that Apply puts in its workspace (or favorite set).
  /// The bookmark stays on Shelves as it is.
  public struct MadePage {
    public let tab: BrowserTab
    /// The bookmark as it was checked (its id, address and title: the fingerprint's).
    public let bookmark: ShelfItem
    /// The plan's id for it.
    public let ref: String
  }

  public struct FavoriteSetTarget {
    public let scope: FavoriteScope
    /// Its profile's name.
    public let name: String
    public let items: [FavoriteItem]
    /// Favorites it has that the plan leaves out: they go back to their workspace as pages (never closed).
    public let removed: [BrowserTab]
    public let why: String?
  }

  public struct RuleTarget {
    public let rule: LinkRule
    /// The plan's id for its workspace.
    public let workspaceKey: String
    /// The rule it replaces (the same text), if any.
    public let replacing: LinkRule?
  }

  public internal(set) var workspaces: [WorkspaceTarget] = []
  /// Every workspace setup can see, top to bottom, as they will be (`w…` / `n…`).
  public internal(set) var order: [String] = []
  public internal(set) var titles: [(page: BrowserTab, title: String)] = []
  public internal(set) var favorites: [FavoriteSetTarget] = []
  public internal(set) var rules: [RuleTarget] = []
  public internal(set) var archive: [Workspace] = []
  /// What Dew changed in the plan rather than refuse it ("Clients had 2 pages: kept them loose"), for the planner.
  public internal(set) var notes: [String] = []
  /// The pages and favorites it makes from bookmarks.
  public internal(set) var made: [MadePage] = []

  /// Whether `tab` is one setup makes from a bookmark.
  public func isMade(_ tab: BrowserTab) -> Bool { made.contains { $0.tab === tab } }
  public func madePage(_ tab: BrowserTab) -> MadePage? { made.first { $0.tab === tab } }

  // MARK: Counts (the preview's top line, the toast)

  /// Workspaces made.
  public var newWorkspaces: Int { workspaces.filter(\.isNew).count }

  /// Pages it makes from bookmarks in workspaces (not favorites): counted apart from moves.
  public var newPages: Int {
    let made = Set(self.made.map { ObjectIdentifier($0.tab) })
    return workspaces.reduce(0) { $0 + $1.pages.filter { made.contains(ObjectIdentifier($0)) }.count }
  }

  /// Pages that end up in another workspace than now (favorites made from pages included).
  public var movedPages: Int {
    var moved = 0
    for target in workspaces {
      moved += target.pages.filter { page in
        guard let ws = page.workspace else { return false }
        return ws.id != target.id
      }.count
    }
    return moved + favorites.flatMap(\.items).filter { if case .page = $0 { true } else { false } }.count
  }

  /// Folders it makes, or moves to another workspace.
  public var folders: Int {
    workspaces.reduce(0) { sum, target in
      sum + target.entries.filter { entry in
        guard case .folder(let folder) = entry else { return false }
        guard let existing = folder.existing else { return true }
        return existing.workspace?.id != target.id
      }.count
    }
  }

  /// Favorites it adds (pages and sites).
  public var addedFavorites: Int {
    favorites.flatMap(\.items).filter { if case .keep = $0 { false } else { true } }.count
  }

  public var isEmpty: Bool {
    workspaces.isEmpty && titles.isEmpty && favorites.isEmpty && rules.isEmpty && archive.isEmpty
  }
}
