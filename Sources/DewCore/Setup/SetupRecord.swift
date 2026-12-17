import Foundation

/// What one setup did (`BrowserActions.applySetup`), so one Undo takes back that and nothing else: by ids, saved on this
/// Mac for a week (`SetupRecordStore`), so "Put it back" still works after a relaunch. Like Tidy's Undo, it is selective:
/// a page goes back only while it's still where setup put it, a workspace's name only while it's still setup's, and so
/// on; what the person changed since stays as they left it.
public struct SetupRecord: Codable, Equatable, Sendable {
  public struct PageBefore: Codable, Equatable, Sendable {
    public var page: UUID
    public var workspace: UUID
    /// The top-level page above it then (nil: it was first).
    public var above: UUID?
    public var folder: UUID?
    public var divider: UUID?
    public var pinned: Bool
    public var pinnedURL: URL?

    // Saved in setup-undo.json: a property renamed in code keeps its key.
    enum CodingKeys: String, CodingKey {
      case page, workspace, above, folder, divider
      case pinned = "locked"
      case pinnedURL = "lockedURL"
    }
  }

  public struct PageAfter: Codable, Equatable, Sendable {
    public var page: UUID
    public var workspace: UUID
    public var folder: UUID?
    public var divider: UUID?
    public var pinned: Bool

    // Saved in setup-undo.json: a property renamed in code keeps its key.
    enum CodingKeys: String, CodingKey {
      case page, workspace, folder, divider
      case pinned = "locked"
    }
  }

  public struct WorkspaceName: Codable, Equatable, Sendable {
    public var workspace: UUID
    public var title: String?
    public var icon: String?
    public var newTitle: String?
    public var newIcon: String?
  }

  public struct FolderChange: Codable, Equatable, Sendable {
    public var folder: UUID
    /// The workspace it was in (it moved when that's not `to`).
    public var from: UUID
    public var to: UUID
    public var name: String
    public var icon: String?
    public var newName: String
    public var newIcon: String?
  }

  public struct PageTitle: Codable, Equatable, Sendable {
    public var page: UUID
    public var title: String?
    public var newTitle: String
  }

  public struct FavoriteSetChange: Codable, Equatable, Sendable {
    /// `FavoriteScope.storageKey`.
    public var scope: String?
    /// Its favorites before, in order.
    public var before: [UUID]
    /// Pages that became favorites (where they were is in `pages`).
    public var fromPages: [UUID]
    /// Favorites setup made for a site.
    public var made: [UUID]
    /// Favorites that went back to a workspace as pages.
    public var removed: [UUID]
    /// Where each of those went (page → workspace): one the person moved since is theirs, and stays a page.
    public var removedTo: [UUID: UUID] = [:]
  }

  /// A page setup made from a bookmark, as it left it: Put it back takes it away only while it's still so.
  public struct MadePage: Codable, Equatable, Sendable {
    public var page: UUID
    public var workspace: UUID
    public var folder: UUID?
    public var divider: UUID?
    public var pinned: Bool
    public var url: URL?
    public var title: String?
    public var ownTitle: String?

    // Saved in setup-undo.json: a property renamed in code keeps its key.
    enum CodingKeys: String, CodingKey {
      case page, workspace, folder, divider, url, title, ownTitle
      case pinned = "locked"
    }
  }

  public var id = UUID()
  public var date: Date
  /// The order before of the workspaces setup can see (ids): private ones and Dew's own aren't setup's.
  public var order: [UUID] = []
  /// Their order after: Undo puts `order` back only while it's still this (the person may have reordered since).
  public var orderAfter: [UUID] = []
  public var pages: [PageBefore] = []
  public var after: [PageAfter] = []
  public var names: [WorkspaceName] = []
  public var made: [UUID] = []
  public var archived: [UUID] = []
  public var folders: [FolderChange] = []
  public var madeFolders: [UUID] = []
  public var madeDividers: [UUID] = []
  public var titles: [PageTitle] = []
  public var favorites: [FavoriteSetChange] = []
  public var rulesAdded: [UUID] = []
  /// The rules setup saved, as saved: one the person changed since is theirs, and stays.
  public var rulesMade: [LinkRule] = []
  /// Each favorite setup made (from a page or a site), when it was last shown as setup finished: Undo leaves one the person
  /// has opened since, and showing it then (the page on screen at Apply) isn't opening it.
  public var favoritesSeen: [UUID: Date] = [:]
  /// Rules a new one replaced (the same text), as they were.
  public var rulesReplaced: [LinkRule] = []
  /// Pages made from bookmarks (nil in a record from before setup read bookmarks).
  public var madePages: [MadePage]?

  // What the toast says.
  public var movedPages = 0
  public var workspacesTouched = 0

  public init(date: Date = Date()) { self.date = date }

  // The keys `setup-undo.json` is saved with, kept when a property's name changes.
  private enum CodingKeys: String, CodingKey {
    case id, date, order, orderAfter, pages, after, names, made, archived, folders, madeFolders, madeDividers, titles
    case favorites = "applets"
    case rulesAdded, rulesMade
    case favoritesSeen = "appletsSeen"
    case rulesReplaced, madePages, movedPages, workspacesTouched
  }
}

/// The last setup's record, on this Mac: a week, or until the next setup or an Undo.
public struct SetupRecordStore: Sendable {
  public static let keptFor: TimeInterval = 7 * 24 * 3600
  public let url: URL

  public init(userDataDirectory: URL) {
    url = userDataDirectory.appendingPathComponent("setup-undo.json")
  }

  public func load(now: Date = Date()) -> SetupRecord? {
    guard let data = try? Data(contentsOf: url), let record = try? JSONDecoder().decode(SetupRecord.self, from: data) else { return nil }
    guard now.timeIntervalSince(record.date) < Self.keptFor else {
      clear()
      return nil
    }
    return record
  }

  public func save(_ record: SetupRecord) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONEncoder().encode(record).write(to: url, options: .atomic)
  }

  public func clear() { try? FileManager.default.removeItem(at: url) }

  /// A record is kept and not past its week, from the file's date alone (no read): what the command bar asks each time
  /// it draws Put Back Last Setup.
  public func isKept(now: Date = Date()) -> Bool {
    guard let saved = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return false }
    return now.timeIntervalSince(saved) < Self.keptFor
  }
}
