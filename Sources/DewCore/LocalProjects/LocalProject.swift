import Foundation

/// What Dew knows about the folder serving a local page, from a few small files in it:
/// `package.json`, its lockfile, and the `.git` it's in (read directly, never through `/usr/bin/git`, which asks to
/// install Apple's developer tools on a Mac without them).
public struct LocalProject: Equatable, Sendable {
  /// The folder the server runs in.
  public var folder: URL
  /// The git work tree it's in (where `.git` is), nil outside git or not read.
  public var root: URL?
  /// `package.json`'s name, else the folder's.
  public var name: String
  /// The checked-out branch; a short commit when detached. Nil outside git, or not read.
  public var branch: String?
  /// The repository's page, from `origin` (GitHub, GitLab, Bitbucket…), credentials left out.
  public var repository: URL?
  /// `package.json`'s `homepage`, when it's a site on the web.
  public var homepage: URL?
  /// `<manager> run dev` (or `start`) from `package.json`'s scripts and its lockfile.
  public var devScript: String?
  /// False while the folder is in one macOS guards (Documents…) and the person hasn't asked Dew to read it.
  public var filesRead: Bool

  public init(folder: URL, name: String, branch: String? = nil, repository: URL? = nil, homepage: URL? = nil,
              devScript: String? = nil, filesRead: Bool = true) {
    self.folder = folder; self.name = name; self.branch = branch; self.repository = repository; self.homepage = homepage
    self.devScript = devScript; self.filesRead = filesRead
  }

  /// "~/code/storefront".
  public var shortPath: String { ProjectReader.shortPath(folder) }

  /// The repository's pull requests for this branch (a link: Dew asks GitHub nothing).
  public var pullRequestsForBranch: URL? {
    guard let repository, repository.host() == "github.com", let branch, !branch.hasPrefix("detached") else { return nil }
    var components = URLComponents(url: repository.appendingPathComponent("pulls"), resolvingAgainstBaseURL: false)
    components?.queryItems = [URLQueryItem(name: "q", value: "is:pr head:\(branch)")]
    return components?.url
  }
}

/// The files Dew reads (a fake in tests).
public protocol ProjectFiles: Sendable {
  /// A small file's contents (nil when missing, unreadable or over 256 kB).
  func contents(_ url: URL) -> Data?
  func exists(_ url: URL) -> Bool
  /// macOS doesn't let Dew read `folder` (the person chose Don't Allow when it asked). Listing it is what makes macOS
  /// ask the first time, so this is called only for a guarded folder Dew may read.
  func refused(_ folder: URL) -> Bool
}

extension ProjectFiles {
  public func refused(_ folder: URL) -> Bool { false }
}

public struct DiskProjectFiles: ProjectFiles {
  public init() {}
  public func contents(_ url: URL) -> Data? {
    guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size <= 256 * 1024 else { return nil }
    return FileManager.default.contents(atPath: url.path)
  }
  public func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
  /// Its listing fails with "operation not permitted": macOS's privacy refusal, not a missing folder.
  public func refused(_ folder: URL) -> Bool {
    do {
      _ = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      return false
    } catch let error as NSError {
      let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0.code : nil }
      return posix == Int(EPERM)
    }
  }
}

public enum ProjectReader {
  /// Reads `folder`'s project. With `readFiles` false (a guarded folder not opened yet) only the folder's name. A
  /// worktree's git folder in a guarded place is read only with `allowGuarded` (the person let Dew read this project).
  public static func read(_ folder: URL, files: ProjectFiles, readFiles: Bool = true, allowGuarded: Bool = false) -> LocalProject {
    var project = LocalProject(folder: folder, name: folder.lastPathComponent, filesRead: readFiles)
    guard readFiles else { return project }
    if let data = files.contents(folder.appendingPathComponent("package.json")),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      if let name = json["name"] as? String, !name.isEmpty { project.name = name }
      if let home = json["homepage"] as? String, let url = URL(string: home), ["http", "https"].contains(url.scheme ?? ""),
         LocalAddress(url) == nil { project.homepage = url }
      if let scripts = json["scripts"] as? [String: Any] {
        let script = ["dev", "start", "serve"].first { scripts[$0] is String }
        if let script { project.devScript = "\(packageManager(folder, files: files)) run \(script)" }
      }
    }
    if let git = gitFolder(above: folder, files: files, allowGuarded: allowGuarded) {
      project.root = git.root
      project.branch = branch(git.dir, files: files)
      project.repository = repository(git.common, files: files)
    }
    return project
  }

  /// The package manager a lockfile says (`bun.lock`, `pnpm-lock.yaml`, `yarn.lock`), npm otherwise.
  static func packageManager(_ folder: URL, files: ProjectFiles) -> String {
    let locks: [(String, String)] = [("bun.lock", "bun"), ("bun.lockb", "bun"), ("pnpm-lock.yaml", "pnpm"), ("yarn.lock", "yarn")]
    // In a workspace the lockfile is at the root: look up a few folders.
    var dir = folder
    for _ in 0..<4 {
      if let hit = locks.first(where: { files.exists(dir.appendingPathComponent($0.0)) }) { return hit.1 }
      if files.exists(dir.appendingPathComponent("package-lock.json")) { return "npm" }
      let up = dir.deletingLastPathComponent()
      if up.path == dir.path || up.path == NSHomeDirectory() { break }
      dir = up
    }
    return "npm"
  }

  /// The git folder for `folder` (its own `.git`, or a worktree's `gitdir:`), and the common folder holding its config.
  static func gitFolder(above folder: URL, files: ProjectFiles, allowGuarded: Bool = false) -> (root: URL, dir: URL, common: URL)? {
    // A `gitdir:` or `commondir` pointing into Documents, iCloud Drive…: not read without the person's click.
    func mayRead(_ url: URL) -> Bool { allowGuarded || GuardedFolders.place(of: url) == nil }
    var dir = folder
    for _ in 0..<12 {
      let dotGit = dir.appendingPathComponent(".git")
      if files.exists(dotGit.appendingPathComponent("HEAD")) { return (dir, dotGit, dotGit) }
      if let data = files.contents(dotGit), let text = String(data: data, encoding: .utf8),
         let line = text.split(separator: "\n").first, line.hasPrefix("gitdir:") {
        let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let gitDir = path.hasPrefix("/") ? URL(fileURLWithPath: path) : dir.appendingPathComponent(path).standardizedFileURL
        guard mayRead(gitDir) else { return nil }
        var common = gitDir
        if let c = files.contents(gitDir.appendingPathComponent("commondir")).flatMap({ String(data: $0, encoding: .utf8) }) {
          let p = c.trimmingCharacters(in: .whitespacesAndNewlines)
          common = p.hasPrefix("/") ? URL(fileURLWithPath: p) : gitDir.appendingPathComponent(p).standardizedFileURL
          if !mayRead(common) { common = gitDir }
        }
        return (dir, gitDir, common)
      }
      let up = dir.deletingLastPathComponent()
      if up.path == dir.path || dir.path == NSHomeDirectory() { return nil }
      dir = up
    }
    return nil
  }

  /// `ref: refs/heads/main` → "main"; a detached head → "detached a1b2c3d".
  static func branch(_ gitDir: URL, files: ProjectFiles) -> String? {
    guard let text = files.contents(gitDir.appendingPathComponent("HEAD")).flatMap({ String(data: $0, encoding: .utf8) })?
      .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    if text.hasPrefix("ref: refs/heads/") { return String(text.dropFirst("ref: refs/heads/".count)) }
    if text.count >= 7, text.allSatisfy(\.isHexDigit) { return "detached \(text.prefix(7))" }
    return nil
  }

  /// `origin`'s web page: `git@github.com:owner/repo.git`, `https://user:token@github.com/owner/repo.git` and
  /// `ssh://git@host/owner/repo` are all `https://host/owner/repo`.
  static func repository(_ common: URL, files: ProjectFiles) -> URL? {
    guard let config = files.contents(common.appendingPathComponent("config")).flatMap({ String(data: $0, encoding: .utf8) })
    else { return nil }
    var inOrigin = false
    for raw in config.split(separator: "\n") {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("[") { inOrigin = line == "[remote \"origin\"]"; continue }
      guard inOrigin, line.hasPrefix("url") else { continue }
      let parts = line.split(separator: "=", maxSplits: 1)
      guard parts.count == 2 else { continue }
      return webPage(ofRemote: parts[1].trimmingCharacters(in: .whitespaces))
    }
    return nil
  }

  static func webPage(ofRemote remote: String) -> URL? {
    var host: String
    var path: String
    if let url = URL(string: remote), let scheme = url.scheme, ["https", "http", "ssh", "git"].contains(scheme), let h = url.host() {
      host = h
      path = url.path
    } else if let at = remote.firstIndex(of: "@"), let colon = remote[at...].firstIndex(of: ":") {
      // scp-like: git@github.com:owner/repo.git
      host = String(remote[remote.index(after: at)..<colon])
      path = "/" + remote[remote.index(after: colon)...]
    } else {
      return nil
    }
    if path.hasSuffix(".git") { path = String(path.dropLast(4)) }
    while path.hasSuffix("/") { path.removeLast() }
    let segments = path.split(separator: "/")
    guard segments.count >= 2, !host.isEmpty, !host.contains("@") else { return nil }
    host = host.lowercased()
    return URL(string: "https://\(host)/\(segments.joined(separator: "/"))")
  }

  /// "~/code/storefront" for a folder in the home folder.
  public static func shortPath(_ folder: URL) -> String {
    let path = folder.path
    for home in [NSHomeDirectory(), URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path] {
      if path == home { return "~" }
      if path.hasPrefix(home + "/") { return "~/" + path.dropFirst(home.count + 1) }
    }
    return path
  }
}

/// Folders macOS asks the person about before an app reads them (TCC): reading any file there, even checking one exists,
/// raises "Dew would like to access files in your Documents folder". Dew reads a project there only after a click.
public enum GuardedFolders {
  /// The guarded place `folder` is in, as the card names it ("Documents", "iCloud Drive"), or nil.
  public static func place(of folder: URL, home: String = NSHomeDirectory()) -> String? {
    let path = folder.path
    let resolvedHome = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
    let places: [(String, String)] = [("Desktop", "Desktop"), ("Documents", "Documents"), ("Downloads", "Downloads"),
                                      ("Library/Mobile Documents", "iCloud Drive"), ("Library/CloudStorage", "cloud storage")]
    for root in Set([home, resolvedHome]) {
      for (sub, name) in places {
        let base = root + "/" + sub
        if path == base || path.hasPrefix(base + "/") { return name }
      }
    }
    if path.hasPrefix("/Volumes/") { return "another disk" }
    return nil
  }
}

/// Changed files in a project, from a real git (Homebrew's, or Apple's developer tools' own binary: never
/// `/usr/bin/git`, whose stub asks to install the tools). Nil without one, or when it takes over a second.
public enum ProjectGit {
  static let candidates = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git",
                           "/Applications/Xcode.app/Contents/Developer/usr/bin/git"]

  public static var binary: String? { candidates.first { FileManager.default.isExecutableFile(atPath: $0) } }

  /// Changed files in the work tree at `root` (`git -C root status --porcelain`), nil without a real git or past
  /// `timeout`.
  public static func changedCount(in root: URL, timeout: TimeInterval = 1) -> Int? {
    guard let binary,
          let result = ProcessRun.run(binary, ["--no-optional-locks", "-C", root.path, "status", "--porcelain"], timeout: timeout,
                                      environment: ["GIT_OPTIONAL_LOCKS": "0", "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]),
          result.status == 0 else { return nil }
    return String(decoding: result.output, as: UTF8.self).split(separator: "\n").count
  }
}

/// A short command run to its end or killed at `timeout`, its output read as it comes (a full pipe would block it).
public enum ProcessRun {
  public static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                         environment: [String: String]? = nil) -> (status: Int32, output: Data)? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let environment { process.environment = environment }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    let output = Collected()
    let reader = pipe.fileHandleForReading
    reader.readabilityHandler = { handle in
      let data = handle.availableData
      if data.isEmpty { handle.readabilityHandler = nil } else { output.append(data) }
    }
    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    do { try process.run() } catch { reader.readabilityHandler = nil; return nil }
    if done.wait(timeout: .now() + timeout) == .timedOut {
      process.terminate()
      reader.readabilityHandler = nil
      return nil
    }
    reader.readabilityHandler = nil
    output.append(reader.readDataToEndOfFile())
    return (process.terminationStatus, output.data)
  }
}

/// Bytes gathered from a pipe's handler.
private final class Collected: @unchecked Sendable {
  private let lock = NSLock()
  private var bytes = Data()
  func append(_ data: Data) { lock.lock(); bytes.append(data); lock.unlock() }
  var data: Data { lock.lock(); defer { lock.unlock() }; return bytes }
}
