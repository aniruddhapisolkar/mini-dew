import CryptoKit
import Foundation

/// Plain copies of Dew's skill (`dew skill install`, `dew connect --project`) kept current as Dew updates. Links
/// (`dew connect`) already follow the app; copies don't, so at each launch the app looks at the known places
/// (`~/.claude/skills/dew`, `$CLAUDE_CONFIG_DIR/skills/dew`, `~/.agents/skills/dew`) and at the project copies it
/// recorded, and rewrites each one that's Dew's and out of date.
///
/// A copy the person edited is left alone: Dew records hashes of what it wrote at each path (`installed.json`, in the
/// profile's `agent-skills`), and a copy that matches none of them isn't overwritten; Settings › AI › Agents lists it, with
/// Replace. A copy from before the list (no hash) counts as Dew's when it has the marker and another `dew-version`: what
/// an older Dew wrote can't be made again (its text came from that Dew's catalog), so it's kept in the backups first.
public enum DewSkillCopies {
  /// Beside the profile's own copy: `<profile>/agent-skills/installed.json`.
  public static let listFile = "installed.json"

  struct Entry: Codable, Equatable {
    var path: String
    /// SHA-256 of the last few `SKILL.md`s Dew wrote there, the newest last: a project copy that git put back to an older
    /// Dew's text (a discarded diff, a stash, another branch) is still Dew's. None: seen edited.
    var hashes: [String]
    var project: Bool

    /// With `hash` as the newest.
    func adding(_ hash: String) -> Entry {
      var entry = self
      entry.hashes = Array((hashes.filter { $0 != hash } + [hash]).suffix(DewSkillCopies.keptHashes))
      return entry
    }
  }

  static let keptHashes = 5

  /// What a look changes in the list, applied under the lock to the list as it is then.
  enum Change {
    case wrote(String, project: Bool)
    case edited(project: Bool)
    case drop
  }

  struct List: Codable, Equatable {
    var copies: [Entry] = []
  }

  /// One process writes the list (the app: `dew` commands run in it), from the launch's look and from commands at once.
  private static let lock = NSLock()

  public static func listURL(for dew: DewConnect.Dew) -> URL {
    dew.skill.deletingLastPathComponent().appendingPathComponent(listFile)
  }

  static func load(_ url: URL) -> List {
    guard let data = try? Data(contentsOf: url) else { return List() }
    return (try? JSONDecoder().decode(List.self, from: data)) ?? List()
  }

  static func save(_ list: List, to url: URL) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(list) else { return }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: url, options: .atomic)
  }

  /// The list, changed under the lock.
  static func update(_ dew: DewConnect.Dew, _ change: (inout List) -> Void) {
    lock.lock()
    defer { lock.unlock() }
    let url = listURL(for: dew)
    let before = load(url)
    var list = before
    change(&list)
    if list != before { save(list, to: url) }
  }

  public static func hash(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// `dew-version` in a skill's frontmatter (`DewAgentGuide.skill`), nil when there's none.
  public static func version(of text: String) -> String? {
    for line in text.split(separator: "\n", omittingEmptySubsequences: false).prefix(20) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard trimmed.hasPrefix("dew-version:") else { continue }
      return trimmed.dropFirst("dew-version:".count).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }
    return nil
  }

  /// Remembers a copy Dew has just written (or found already current) in `folder`, so later launches update it and can
  /// tell an edit from Dew's own text.
  public static func record(_ folder: URL, text: String, project: Bool, dew: DewConnect.Dew) {
    // A link (`dew connect`'s) follows the app already.
    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path)) == nil else { return }
    let path = folder.standardizedFileURL.path
    update(dew) { apply(.wrote(hash(text), project: project), at: path, to: &$0) }
  }

  static func apply(_ change: Change, at path: String, to list: inout List) {
    let entry = list.copies.first { $0.path == path }
    list.copies.removeAll { $0.path == path }
    switch change {
    case .wrote(let hash, let project):
      list.copies.append((entry ?? Entry(path: path, hashes: [], project: project)).adding(hash))
    case .edited(let project):
      list.copies.append(entry ?? Entry(path: path, hashes: [], project: project))
    case .drop:
      break
    }
    list.copies.sort { $0.path < $1.path }
  }

  // MARK: Which copies a launch may touch

  public enum Projects: Equatable, Sendable {
    case all
    /// Only recorded project copies inside this folder (a dev or test launch's sandbox).
    case under(URL)
    case none
  }

  /// What a launch looks at: the known places on `machine` (none without one) and which recorded project copies.
  public struct Scope: Sendable {
    public var machine: DewConnect.Machine?
    public var projects: Projects

    public init(machine: DewConnect.Machine?, projects: Projects) {
      self.machine = machine
      self.projects = projects
    }

    /// A recorded copy (a project's, or a home folder's this launch's known places don't name) it may look at.
    func allows(_ path: String) -> Bool {
      switch projects {
      case .all: return true
      case .none: return false
      case .under(let root): return path.hasPrefix(root.standardizedFileURL.path + "/")
      }
    }
  }

  /// The person's own app on its own profile: the real known places and every recorded project. A dev copy or test run
  /// (another bundle id, another profile, a mock backend, an E2E suite): only its sandbox, `DEW_OUTSIDE_AGENTS_ROOT`, as a
  /// home folder and the projects inside it; without one, nothing (rule: a dev copy never touches the person's
  /// agents).
  public static func scope(dew: DewConnect.Dew, devOrTest: Bool, machine: DewConnect.Machine, sandbox: URL?) -> Scope {
    if dew.isProduction, dew.profile == nil, !devOrTest { return Scope(machine: machine, projects: .all) }
    guard let sandbox else { return Scope(machine: nil, projects: .none) }
    return Scope(machine: DewConnect.Machine(home: sandbox, environment: [:], commandFolders: []), projects: .under(sandbox))
  }

  /// The known places: Claude Code's skills folder and the one the other agents share.
  static func knownPlaces(on machine: DewConnect.Machine) -> [URL] {
    var folders: [URL] = []
    for agent in [DewConnect.Agent.claudeCode, .codex] {
      guard let skills = DewConnect.places(agent, on: machine, project: nil).skills else { continue }
      let folder = skills.appendingPathComponent("dew", isDirectory: true).standardizedFileURL
      if !folders.contains(folder) { folders.append(folder) }
    }
    return folders
  }

  // MARK: Looking and updating

  public struct Copy: Equatable, Sendable {
    public enum State: String, Sendable {
      /// Already this Dew's text.
      case current
      /// Rewritten with this Dew's text.
      case updated
      /// Dew's, out of date, and not updated (a look that doesn't write).
      case outdated
      /// Changed since Dew wrote it: left alone.
      case edited
      /// A recorded copy that's no longer Dew's (a link, no mark) or whose repository is gone: dropped from the list.
      case dropped
    }

    public var folder: URL
    public var project: Bool
    public var state: State
  }

  /// Looks at every copy `scope` allows and, with `write`, updates the ones that are Dew's and out of date, keeping the
  /// list current. Without `write` nothing changes (Settings' look).
  @discardableResult
  public static func refresh(dew: DewConnect.Dew, scope: Scope, write: Bool = true, now: Date = Date()) -> [Copy] {
    let current = dew.skillText
    let currentHash = hash(current)
    let currentVersion = version(of: current)
    let recorded = { lock.lock(); defer { lock.unlock() }; return load(listURL(for: dew)) }()
    let known = scope.machine.map(knownPlaces) ?? []
    var folders: [(URL, Bool)] = known.map { ($0, false) }
    // Recorded copies too: projects, and home copies where the known places aren't this launch's (`dew skill install`
    // writes `~/.claude/skills/dew` while an app from the Dock has no `CLAUDE_CONFIG_DIR`, and the other way round).
    for entry in recorded.copies where scope.allows(entry.path) {
      let folder = URL(fileURLWithPath: entry.path, isDirectory: true)
      if !folders.contains(where: { $0.0.path == folder.path }) { folders.append((folder, entry.project)) }
    }
    var copies: [Copy] = []
    var records: [String: Change] = [:]
    for (folder, project) in folders {
      let entry = recorded.copies.first { $0.path == folder.path }
      let file = folder.appendingPathComponent("SKILL.md")
      // A link follows the app (`dew connect`), or is the person's own: not a copy.
      let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path)) != nil
      let data = isLink ? nil : try? Data(contentsOf: file)
      // Not there right now (a branch without it, a volume not mounted): kept, unless its repository is gone from a folder
      // that's still there (deleted or moved).
      let absent = !isLink && data == nil && !(project && repositoryGone(folder))
      guard let data, let existing = String(data: data, encoding: .utf8), existing.contains(DewAgentGuide.marker) else {
        if entry != nil, !absent {
          records[folder.path] = .drop
          copies.append(Copy(folder: folder, project: project, state: .dropped))
        }
        continue
      }
      if existing == current {
        if entry?.hashes.last != currentHash { records[folder.path] = .wrote(currentHash, project: project) }
        copies.append(Copy(folder: folder, project: project, state: .current))
        continue
      }
      let ours = entry.map { $0.hashes.contains(hash(existing)) } ?? (version(of: existing) != currentVersion)
      guard ours else {
        // Seen as edited once, edited from then on: recorded with no hash, so a later version doesn't take it for Dew's.
        if entry == nil { records[folder.path] = .edited(project: project) }
        copies.append(Copy(folder: folder, project: project, state: .edited))
        continue
      }
      guard write else {
        copies.append(Copy(folder: folder, project: project, state: .outdated))
        continue
      }
      do {
        // No hash: Dew's by its marker and version alone, so what was there is kept first.
        if entry == nil { _ = try? DewConnect.keep(data, of: file, dew: dew, stamp: stamp(now)) }
        guard try DewConnect.write(Data(current.utf8), to: file, ifStill: .some(data)) else { continue }
        records[folder.path] = .wrote(currentHash, project: project)
        copies.append(Copy(folder: folder, project: project, state: .updated))
      } catch {
        continue
      }
    }
    if write, !records.isEmpty {
      update(dew) { list in
        for (path, change) in records { apply(change, at: path, to: &list) }
      }
    }
    return copies
  }

  /// A project copy's repository (`<root>/.claude/skills/dew`, `<root>/.agents/skills/dew`) isn't there while the folder
  /// it was in is.
  static func repositoryGone(_ folder: URL) -> Bool {
    let root = folder.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let files = FileManager.default
    return !files.fileExists(atPath: root.path) && files.fileExists(atPath: root.deletingLastPathComponent().path)
  }

  /// Replaces an edited copy with this Dew's text (Settings' Replace): what was there is kept in the backups first.
  public static func replace(_ copy: Copy, dew: DewConnect.Dew, now: Date = Date()) throws {
    let file = copy.folder.appendingPathComponent("SKILL.md")
    if let data = try? Data(contentsOf: file) { _ = try DewConnect.keep(data, of: file, dew: dew, stamp: stamp(now)) }
    _ = try DewAgentGuide.install(dew.skillText, in: copy.folder, force: true)
    record(copy.folder, text: dew.skillText, project: copy.project, dew: dew)
  }

  static func stamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    return formatter.string(from: date)
  }
}
