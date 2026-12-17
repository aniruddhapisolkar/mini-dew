import Foundation

/// A plan for a setup (`dew setup check` / `apply`): how the workspaces it changes should look, not a list of steps. Names
/// things by `SetupScope`'s ids; `SetupPlanCheck` turns it into the change Dew shows and applies, or says what's wrong.
///
/// ```json
/// {"workspaces": [
///    {"ws": "w1", "title": "Work", "icon": "💼", "why": "Weekday tools",
///     "pinned": ["p3"],
///     "items": ["p5", "g2", {"folder": "f1"},
///               {"folder": "Clients", "icon": "🗂️", "pages": ["p12"], "dividers": [{"name": "Acme", "pages": ["p40"]}]}]},
///    {"new": "n1", "title": "Recipes", "icon": "🍳", "items": ["g11"]}],
///  "order": ["w1", "n1"],
///  "titles": {"p3": "Standup"},
///  "favorites": [{"set": "s1", "items": ["a1", "p8", "host:calendar.google.com"], "why": "…"}],
///  "rules": [{"contains": "linear.app", "to": "w1"}],
///  "archive": ["w4"]}
/// ```
///
/// A page or group the plan doesn't name stays in its workspace. A workspace the plan doesn't list keeps its pages
/// (but loses those placed elsewhere).
///
/// Bookmarks (`b…`, a shelf's or folder's `bf…` for its own bookmarks) go where pages do, in `pinned`, `items`, a
/// folder's `pages` and a favorite set's `items`: each becomes a new page (a favorite) copied from it, and Shelves stay as
/// they are. `{"folder": "bf3"}` is a new folder named as the bookmark folder (unless `title` says), holding its
/// bookmarks.
public struct SetupPlan: Codable, Equatable, Sendable {
  public struct WorkspacePlan: Codable, Equatable, Sendable {
    /// An existing workspace (`w…`).
    public var ws: String?
    /// A new one, named for the plan (`n…`).
    public var new: String?
    public var title: String?
    public var icon: String?
    /// The planner's reason, shown in the preview.
    public var why: String?
    /// Pages to lock, at the top, in this order. Pages already pinned stay pinned wherever they go.
    public var pinned: [String]?
    public var items: [Item]?
    /// A new workspace's profile by name, when the structure gave one: used only when none of its pages is open already
    /// (an open page's profile decides first).
    public var profile: String?

    public init(ws: String? = nil, new: String? = nil, title: String? = nil, icon: String? = nil, why: String? = nil,
                pinned: [String]? = nil, items: [Item]? = nil, profile: String? = nil) {
      self.ws = ws; self.new = new; self.title = title; self.icon = icon; self.why = why; self.pinned = pinned; self.items = items
      self.profile = profile
    }

    // The keys a plan's JSON uses: a property renamed in code keeps its key.
    enum CodingKeys: String, CodingKey {
      case ws, new, title, icon, why, items, profile
      case pinned = "locked"
    }
  }

  /// One thing in a workspace's Main list, top to bottom: a page or group (`p…`, `g…`), or a folder.
  public enum Item: Codable, Equatable, Sendable {
    case ref(String)
    case folder(FolderPlan)

    public init(from decoder: any Decoder) throws {
      let container = try decoder.singleValueContainer()
      if let ref = try? container.decode(String.self) {
        self = .ref(ref)
      } else {
        self = .folder(try container.decode(FolderPlan.self))
      }
    }

    public func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      switch self {
      case .ref(let ref): try container.encode(ref)
      case .folder(let folder): try container.encode(folder)
      }
    }
  }

  /// `folder`: an existing folder's id (`f…`: it comes along with its pages and dividers; `title` renames it, `pages`
  /// adds to it), a bookmark folder's (`bf…`: a new one of its name, with its bookmarks), or a name: a new folder, or the
  /// one of that name already in the workspace.
  public struct FolderPlan: Codable, Equatable, Sendable {
    public var folder: String
    public var title: String?
    public var icon: String?
    public var pages: [String]?
    public var dividers: [DividerPlan]?

    public init(folder: String, title: String? = nil, icon: String? = nil, pages: [String]? = nil, dividers: [DividerPlan]? = nil) {
      self.folder = folder; self.title = title; self.icon = icon; self.pages = pages; self.dividers = dividers
    }
  }

  public struct DividerPlan: Codable, Equatable, Sendable {
    public var name: String
    public var pages: [String]
    public init(name: String, pages: [String]) { self.name = name; self.pages = pages }
  }

  /// A set's favorites as they should be, in order: favorites it keeps (`a…`), pages that become favorites (`p…`), bookmarks
  /// (`b…`, copied), and sites (`host:<site>`, one of the person's). `why` says why, above all when it replaces favorites.
  public struct FavoritePlan: Codable, Equatable, Sendable {
    public var set: String
    public var items: [String]
    public var why: String?
    public init(set: String, items: [String], why: String? = nil) { self.set = set; self.items = items; self.why = why }
  }

  /// A link from another app that has (or is) `contains` (`exactly`) opens in `to`.
  public struct RulePlan: Codable, Equatable, Sendable {
    public var contains: String?
    public var exactly: String?
    public var to: String
    public init(contains: String? = nil, exactly: String? = nil, to: String) { self.contains = contains; self.exactly = exactly; self.to = to }
  }

  public var workspaces: [WorkspacePlan]
  /// The workspaces' order, top to bottom (`w…`, `n…`). Others keep theirs, after.
  public var order: [String]?
  /// New names for pages (`p…`), ones the person hasn't renamed.
  public var titles: [String: String]?
  public var favorites: [FavoritePlan]?
  public var rules: [RulePlan]?
  /// Workspaces the plan leaves empty, to archive.
  public var archive: [String]?

  public init(workspaces: [WorkspacePlan] = [], order: [String]? = nil, titles: [String: String]? = nil,
              favorites: [FavoritePlan]? = nil, rules: [RulePlan]? = nil, archive: [String]? = nil) {
    self.workspaces = workspaces; self.order = order; self.titles = titles; self.favorites = favorites; self.rules = rules; self.archive = archive
  }

  private enum CodingKeys: String, CodingKey {
    case workspaces, order, titles, rules, archive
    case favorites = "applets"  // the key a plan's JSON uses
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    workspaces = try c.decodeIfPresent([WorkspacePlan].self, forKey: .workspaces) ?? []
    order = try c.decodeIfPresent([String].self, forKey: .order)
    titles = try c.decodeIfPresent([String: String].self, forKey: .titles)
    favorites = try c.decodeIfPresent([FavoritePlan].self, forKey: .favorites)
    rules = try c.decodeIfPresent([RulePlan].self, forKey: .rules)
    archive = try c.decodeIfPresent([String].self, forKey: .archive)
  }

  /// A plan from JSON text (a fenced block or the object alone); nil when there's none.
  public static func parse(_ text: String) -> SetupPlan? {
    guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
    return try? JSONDecoder().decode(SetupPlan.self, from: Data(text[start...end].utf8))
  }
}
