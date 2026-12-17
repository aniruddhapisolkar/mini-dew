import Foundation

/// What Dew knows about a local page's address.
public enum LocalProjectState: Equatable, Sendable {
  case looking
  case found(LocalProjectFound)
  case cantTell(CantTell)
  /// Nothing listens on it, and Dew remembers the project that served it (the refused page's, or a look's).
  case notRunning(RememberedProject)
  /// Nothing Dew can see listens on it.
  case nothing
}

public struct LocalProjectFound: Equatable, Sendable {
  public var project: LocalProject
  /// The tool serving it ("vite"), or the remembered one for a folder linked by hand.
  public var tool: String
  /// What starts it again (`bun run dev`).
  public var command: String?
  /// Other devices on the network can open it (it listens on every interface).
  public var allInterfaces: Bool
  /// Files changed in its git work tree, when a real git answered in time.
  public var changed: Int?
  /// The guarded place it's in ("Documents") while Dew hasn't read it: the card's first open reads it, and macOS asks.
  public var guardedPlace: String?
  /// The guarded place macOS didn't let Dew read (Don't Allow): the card works without the project's details and says
  /// where to allow it.
  public var refusedPlace: String?
  /// Linked by the person (Choose Folder…).
  public var manual: Bool

  public init(project: LocalProject, tool: String, command: String?, allInterfaces: Bool, changed: Int?, guardedPlace: String?,
              refusedPlace: String? = nil, manual: Bool) {
    self.project = project; self.tool = tool; self.command = command; self.allInterfaces = allInterfaces; self.changed = changed
    self.guardedPlace = guardedPlace; self.refusedPlace = refusedPlace; self.manual = manual
  }
}

public enum LocalProjectLook {
  /// One look at `address` (off the main thread): who listens, its folder, and the folder's files, unless macOS guards
  /// the folder and the person hasn't let Dew read it (`mayRead`), in which case nothing in it is touched, git included.
  /// A folder the person linked by hand (`manual`) wins over what listens. Nothing listening, with a project remembered
  /// for the address, is that project not running. A `*.test` name that doesn't resolve to this Mac isn't local. Nil
  /// when the process table couldn't be read in time: what's shown stays.
  public static func find(_ address: LocalAddress, manual: RememberedProject?, remembered: RememberedProject? = nil,
                          mayRead: Set<String>, table: ListeningTable, files: ProjectFiles,
                          resolvesHere: (String) -> Bool = LocalAddress.resolvesToLoopback,
                          changedCount: (URL) -> Int? = { ProjectGit.changedCount(in: $0) }) -> LocalProjectState? {
    if address.host.hasSuffix(".test"), !resolvesHere(address.host) { return .nothing }
    /// The folder's project, the guarded place it's in while not read yet, and the one macOS refused.
    func project(_ folder: URL) -> (LocalProject, String?, String?) {
      let place = GuardedFolders.place(of: folder)
      let allowed = mayRead.contains(folder.path)
      // Let to read a guarded folder: its listing first (what makes macOS ask); refused, nothing in it is read.
      let refused = place != nil && allowed && files.refused(folder)
      let read = (place == nil || allowed) && !refused
      return (ProjectReader.read(folder, files: files, readFiles: read, allowGuarded: allowed && !refused),
              read || refused ? nil : place, refused ? place : nil)
    }
    // Git only in a work tree Dew found, and only where it may read.
    func changed(_ project: LocalProject, place: String?) -> Int? {
      guard place == nil, let root = project.root else { return nil }
      return changedCount(root)
    }
    let answer = ServingProcesses.serving(port: address.port, table: table)
    if answer == .unknown { return nil }
    if let manual {
      let (p, place, refused) = project(manual.folderURL)
      var tool = manual.tool
      var allInterfaces = false
      if case .served(let server) = answer { tool = server.tool; allInterfaces = server.allInterfaces }
      return .found(LocalProjectFound(project: p, tool: tool, command: manual.command ?? p.devScript, allInterfaces: allInterfaces,
                                      changed: changed(p, place: place ?? refused), guardedPlace: place, refusedPlace: refused,
                                      manual: true))
    }
    switch answer {
    case .served(let server):
      let (p, place, refused) = project(server.folder)
      let unread = place ?? refused
      return .found(LocalProjectFound(project: p, tool: server.tool, command: server.command(project: unread == nil ? p : nil),
                                      allInterfaces: server.allInterfaces, changed: changed(p, place: unread), guardedPlace: place,
                                      refusedPlace: refused, manual: false))
    case .cantTell(let reason): return .cantTell(reason)
    case .nothing: return remembered.map { .notRunning($0) } ?? .nothing
    case .unknown: return nil
    }
  }
}
