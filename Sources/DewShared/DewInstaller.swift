import Foundation

/// Puts `dew` on the PATH: a link to the copy inside Dew.app, so updates to the app update it. Used by `dew install` and
/// Settings › AI (compiled into both). It never replaces a `dew` that isn't Dew's, unless told to.
public enum DewInstaller {
  public static let toolName = "dew"

  public enum Failure: Error, Equatable, CustomStringConvertible {
    /// `path` holds a file, or a link to something else, that isn't Dew's.
    case notDews(path: String)
    case notWritable(paths: [String])

    public var description: String {
      switch self {
      case .notDews(let path): return "there's already a different dew at \(path)"
      case .notWritable(let paths): return "couldn't write a link in \(paths.joined(separator: " or "))"
      }
    }
  }

  /// `/usr/local/bin` (on the PATH by default, often not writable), else `~/.local/bin`.
  public static func defaultDirectories(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
    [URL(fileURLWithPath: "/usr/local/bin", isDirectory: true), home.appendingPathComponent(".local/bin", isDirectory: true)]
  }

  /// The tool inside an app bundle. Not in Contents/MacOS: on a case-insensitive disk `Contents/MacOS/dew` is the app's
  /// own executable, `Dew`.
  public static func tool(inApp app: URL) -> URL { app.appendingPathComponent("Contents/Helpers/\(toolName)") }

  /// Where the tool was before it moved to Contents/Helpers. A link made then now reaches the app's executable.
  public static func oldTool(inApp app: URL) -> URL { app.appendingPathComponent("Contents/MacOS/\(toolName)") }

  /// The link in the first of `directories` that can take it; a link already there stays. Stops at a `dew` that isn't
  /// Dew's (with `force`, replaces it): installing further down the list would leave that one first on the PATH.
  @discardableResult
  public static func install(_ tool: URL, into directories: [URL], force: Bool = false) throws -> URL {
    let files = FileManager.default
    for directory in directories {
      let link = directory.appendingPathComponent(toolName)
      if pointsAt(tool, link: link) { return link }
      if occupied(link), !isDewsLink(link), !force { throw Failure.notDews(path: link.path) }
      try? files.createDirectory(at: directory, withIntermediateDirectories: true)
      guard files.isWritableFile(atPath: directory.path) else { continue }
      if replaceLink(link, with: tool) { return link }
    }
    throw Failure.notWritable(paths: directories.map(\.path))
  }

  /// What `install(_:into:)` would do, without doing it (`dew connect`'s plan).
  public enum Planned: Equatable {
    /// The link is there.
    case installed(URL)
    /// A link would be made here.
    case willInstall(URL)
    /// Another Dew.app's link is here (one that moved, or another build's), in a folder `install` can write: it re-points
    /// it.
    case otherDew(URL)
    /// A `dew` that isn't Dew's is here: `install` stops at it.
    case notDews(URL)
    case notWritable
  }

  public static func plan(_ tool: URL, into directories: [URL]) -> Planned {
    let files = FileManager.default
    for directory in directories {
      let link = directory.appendingPathComponent(toolName)
      if pointsAt(tool, link: link) { return .installed(link) }
      if occupied(link) {
        guard isDewsLink(link) else { return .notDews(link) }
        if files.isWritableFile(atPath: directory.path) { return .otherDew(link) }
        continue
      }
      // The folder, or the nearest one there that it would be made in.
      var existing = directory.standardizedFileURL
      while !files.fileExists(atPath: existing.path), existing.path != "/" { existing.deleteLastPathComponent() }
      if files.isWritableFile(atPath: existing.path) { return .willInstall(link) }
    }
    return .notWritable
  }

  /// Links in `directories` to `app`'s old tool (`oldTool(inApp:)`) made to point at its tool, where their folder can
  /// be written; returns them. Run at every launch, so a link made before the tool moved keeps working after the update.
  @discardableResult
  public static func repointOldLinks(app: URL, in directories: [URL]) -> [URL] {
    let old = oldTool(inApp: app), tool = tool(inApp: app), files = FileManager.default
    return directories.compactMap { directory in
      let link = directory.appendingPathComponent(toolName)
      guard pointsAt(old, link: link), files.isWritableFile(atPath: directory.path) else { return nil }
      return replaceLink(link, with: tool) ? link : nil
    }
  }

  /// The app's executable was started as `dew` (`arguments[0]`, as the shell spells it): a link that still points at
  /// the old tool and couldn't be re-pointed. Case matters: the app itself always starts as `Dew`.
  public static func startedAsOldTool(arguments: [String]) -> Bool {
    arguments.first.map { URL(fileURLWithPath: $0).lastPathComponent == toolName } ?? false
  }

  /// What the app does instead of starting when it's started as `dew`: re-points the old links on the PATH it can, and
  /// says what to run (again). It always fails the command: the app's executable never runs one.
  public static func answerOldTool(app: URL, path: String) -> String {
    let tool = tool(inApp: app).path
    let folders = path.split(separator: ":").filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: String($0), isDirectory: true) }
    let fixed = repointOldLinks(app: app, in: folders)
    let stuck = folders.map { $0.appendingPathComponent(toolName) }.filter { pointsAt(oldTool(inApp: app), link: $0) }
    var message = "dew: the dew command moved to \(tool).\n"
    for link in fixed { message += "  \(link.path) now points at it: run the command again.\n" }
    for link in stuck { message += "  \(link.path) still points at the old place. Fix it with:\n    sudo ln -sf \"\(tool)\" \"\(link.path)\"\n" }
    if fixed.isEmpty, stuck.isEmpty { message += "  Run it from there, or put it on the PATH with: \"\(tool)\" install\n" }
    return message
  }

  /// The link to this tool, if it's installed.
  public static func installedLink(to tool: URL, in directories: [URL]) -> URL? {
    directories.lazy.map { $0.appendingPathComponent(toolName) }.first { pointsAt(tool, link: $0) }
  }

  /// `directory` is one of `path`'s folders, however either spells it (a trailing slash, a link: `/tmp` for `/private/tmp`).
  public static func isOnPATH(_ directory: URL, path: String) -> Bool {
    let wanted = canonicalPath(directory.path)
    return path.split(separator: ":").contains { $0.hasPrefix("/") && canonicalPath(String($0)) == wanted }
  }

  private static func canonicalPath(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
  }

  /// The line that puts `directory` on the PATH in a shell profile.
  public static func pathLine(for directory: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
    let path = directory.standardizedFileURL.path, homePath = home.standardizedFileURL.path
    let shown = path.hasPrefix(homePath + "/") ? "$HOME" + path.dropFirst(homePath.count) : path
    return "export PATH=\"\(shown):$PATH\""
  }

  /// `link` made to point at `tool` in one step (a link beside it, renamed over it): a `dew` started meanwhile finds the
  /// old link or the new one, never none.
  private static func replaceLink(_ link: URL, with tool: URL) -> Bool {
    let temporary = link.deletingLastPathComponent().appendingPathComponent(".\(toolName)-\(UUID().uuidString)")
    guard (try? FileManager.default.createSymbolicLink(at: temporary, withDestinationURL: tool)) != nil else { return false }
    if rename(temporary.path, link.path) == 0 { return true }
    try? FileManager.default.removeItem(at: temporary)
    return false
  }

  private static func destination(of link: URL) -> String? {
    try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
  }

  private static func pointsAt(_ tool: URL, link: URL) -> Bool {
    guard let destination = destination(of: link) else { return false }
    return URL(fileURLWithPath: destination, relativeTo: link.deletingLastPathComponent()).standardizedFileURL.path == tool.standardizedFileURL.path
  }

  /// A link to some Dew.app's tool, there or gone (the app moved), or to where the tool was before Contents/Helpers.
  private static func isDewsLink(_ link: URL) -> Bool {
    guard let destination = destination(of: link) else { return false }
    return destination.hasSuffix(".app/Contents/Helpers/\(toolName)") || destination.hasSuffix(".app/Contents/MacOS/\(toolName)")
  }

  /// Something is at `link`, even a link whose target is gone.
  private static func occupied(_ link: URL) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: link.path)) != nil
  }
}
