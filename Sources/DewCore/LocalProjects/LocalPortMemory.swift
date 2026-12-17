import Foundation

/// The project that last served a local address, kept on this Mac so the page can name it while nothing runs ("storefront
/// isn't running"). Never synced: folders are this Mac's.
public struct RememberedProject: Codable, Equatable, Sendable {
  public var folder: String
  public var name: String
  /// The tool that served it ("vite").
  public var tool: String
  /// The command to start it again, secrets left out (`bun run dev`).
  public var command: String?
  /// Linked by the person with Choose Folder… (Docker, a proxy): kept until they unlink it, never replaced by a look.
  public var manual: Bool
  public var seen: Date

  public init(folder: String, name: String, tool: String, command: String?, manual: Bool = false, seen: Date) {
    self.folder = folder; self.name = name; self.tool = tool; self.command = command; self.manual = manual; self.seen = seen
  }

  public var folderURL: URL { URL(fileURLWithPath: folder, isDirectory: true) }
}

/// Local addresses → the project last seen serving them, and the guarded folders the person let Dew read
/// (`GuardedFolders`). In the Mac's defaults; forgotten when the switch goes off.
@MainActor
public final class LocalPortMemory {
  public static let limit = 60
  static let projectsKey = "localProjects.ports"
  static let readKey = "localProjects.readFolders"

  private let defaults: UserDefaults
  public private(set) var projects: [String: RememberedProject]
  /// The guarded folders the person let Dew read, oldest first, `limit` at most.
  public private(set) var readFolderList: [String]
  public var readFolders: Set<String> { Set(readFolderList) }
  /// A look that finds the same project only writes again after this (`seen` moves on).
  static let seenEvery: TimeInterval = 24 * 3600

  public init(defaults: UserDefaults) {
    self.defaults = defaults
    projects = (defaults.data(forKey: Self.projectsKey)).flatMap { try? JSONDecoder().decode([String: RememberedProject].self, from: $0) } ?? [:]
    readFolderList = defaults.stringArray(forKey: Self.readKey) ?? []
  }

  public func project(for address: LocalAddress) -> RememberedProject? { projects[address.key] }

  /// What a look found. A link the person made by hand stays unless `manual` replaces it. The same project seen again
  /// writes nothing until a day has passed. Over `limit`, the oldest found by a look go; links made by hand stay.
  public func remember(_ project: RememberedProject, for address: LocalAddress) {
    if let old = projects[address.key] {
      if old.manual, !project.manual { return }
      var same = project
      same.seen = old.seen
      if same == old, project.seen.timeIntervalSince(old.seen) < Self.seenEvery { return }
    }
    projects[address.key] = project
    let looked = projects.filter { !$0.value.manual }
    if projects.count > Self.limit {
      for (key, _) in looked.sorted(by: { $0.value.seen < $1.value.seen }).prefix(projects.count - Self.limit) {
        projects[key] = nil
      }
    }
    save()
  }

  public func forget(_ address: LocalAddress) {
    guard projects.removeValue(forKey: address.key) != nil else { return }
    save()
  }

  public func allowRead(_ folder: URL) {
    readFolderList.removeAll { $0 == folder.path }
    readFolderList.append(folder.path)
    if readFolderList.count > Self.limit { readFolderList.removeFirst(readFolderList.count - Self.limit) }
    defaults.set(readFolderList, forKey: Self.readKey)
  }

  public func mayRead(_ folder: URL) -> Bool { readFolderList.contains(folder.path) }

  /// A guarded folder's card opens: the first time, Dew may read the folder from now on (reading it is when macOS asks,
  /// once) and this is true; after that, false, whatever the person answered macOS.
  public func firstOpen(_ folder: URL) -> Bool {
    guard !mayRead(folder) else { return false }
    allowRead(folder)
    return true
  }

  /// The switch went off: everything Dew kept goes.
  public func clear() {
    projects = [:]
    readFolderList = []
    defaults.removeObject(forKey: Self.projectsKey)
    defaults.removeObject(forKey: Self.readKey)
  }

  private func save() {
    if let data = try? JSONEncoder().encode(projects) { defaults.set(data, forKey: Self.projectsKey) }
  }
}

/// The guarded folders a card's first open is reading (`LocalPortMemory.firstOpen`: macOS may be asking), until that
/// address's look settles, whatever it found: read or refused, the card that asked opens again; anything else (the server
/// stopped during the prompt, the process table didn't answer) just ends it, so a later look can't open a card nobody
/// asked for. One that never settles goes after `expireAfter`.
public struct GuardedFirstReads: Equatable {
  public struct Asked: Equatable {
    public var tab: UUID?
    public var address: String
    public var started: Date
  }

  /// By folder path.
  public private(set) var asked: [String: Asked] = [:]
  public static let expireAfter: TimeInterval = 120

  public init() {}

  public mutating func begin(folder: String, tab: UUID?, address: String, at now: Date = Date()) {
    asked[folder] = Asked(tab: tab, address: address, started: now)
  }

  public func isAsking(_ folder: String) -> Bool { asked[folder] != nil }

  /// `address`'s look settled with `state` (nil: it had no answer): every first read for it is over. The page and folder
  /// whose card opens again when the folder was read or refused.
  public mutating func settled(address: String, state: LocalProjectState?) -> (tab: UUID, folder: String)? {
    let mine = asked.filter { $0.value.address == address }
    for folder in mine.keys { asked[folder] = nil }
    guard case .found(let found)? = state, found.guardedPlace == nil,
          let tab = mine[found.project.folder.path]?.tab else { return nil }
    return (tab, found.project.folder.path)
  }

  /// Reads started longer than `expireAfter` ago go; their folders.
  @discardableResult
  public mutating func expire(now: Date = Date()) -> [String] {
    let old = asked.filter { now.timeIntervalSince($0.value.started) >= Self.expireAfter }.map(\.key)
    for folder in old { asked[folder] = nil }
    return old
  }
}
