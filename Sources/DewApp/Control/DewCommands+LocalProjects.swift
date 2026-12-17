import DewCore
import Foundation

// `dew project`: for an agent working in a folder, the local pages Dew has open
// that this folder's project serves, what serves them, and the errors a watched project's pages threw.

extension DewCommands {
  func project(_ args: DewArguments) async throws -> Output {
    let app = try app
    guard app.localProjects.isOn else {
      throw Failure("Dew doesn't look at local pages' projects: Settings › Pages and Links › \"Show the project behind local pages\" is off")
    }
    let asked = URL(fileURLWithPath: args[option: "folder"].map { ($0 as NSString).expandingTildeInPath } ?? cwd.path,
                    relativeTo: cwd).standardizedFileURL
    let folder = ServingProcesses.canonical(asked)
    var pages: [(summary: TabSummary, tab: BrowserTab, project: LocalProject, state: LocalProjectState)] = []
    for workspace in try listedWorkspaces() {
      for summary in try listedTabs(in: workspace.id) {
        // A private page is the person's alone (`refusePrivatePage`): never listed, its errors never read.
        if Self.holdsPrivatePages, Self.isPrivatePage(summary, app: app) { continue }
        guard let tab = app.library.tab(withID: summary.id), let (_, state) = app.localProjects.state(for: tab.url) else { continue }
        let project: LocalProject
        switch state {
        case .found(let found): project = found.project
        case .notRunning(let remembered): project = LocalProject(folder: remembered.folderURL, name: remembered.name, filesRead: false)
        default: continue
        }
        guard Self.sameProject(folder, project) else { continue }
        pages.append((summary, tab, project, state))
      }
    }
    guard let first = pages.first else {
      return Output("no page Dew has open is served from \(ProjectReader.shortPath(folder)) (open its localhost page in Dew first)",
                    data: ["folder": folder.path, "pages": [Any]()])
    }
    let watched = app.localProjects.errors.list.watches(first.project.folder)
    var lines: [String] = []
    var data: [String: Any] = ["name": first.project.name, "folder": first.project.folder.path, "branch": orNull(first.project.branch),
                               "watchingErrors": watched]
    lines.append("\(first.project.name)  \(first.project.shortPath)" + (first.project.branch.map { "  (\($0))" } ?? ""))
    var rows: [[String: Any]] = []
    for page in pages {
      var row: [String: Any] = ["id": page.summary.id.uuidString, "url": page.tab.url?.absoluteString ?? "", "title": page.tab.title ?? ""]
      switch page.state {
      case .found(let found):
        row["servedBy"] = found.tool
        row["command"] = orNull(found.command)
        lines.append("  \(page.tab.url?.absoluteString ?? "")  served by \(found.tool)" + (found.command.map { ": \($0)" } ?? ""))
      default:
        row["running"] = false
        lines.append("  \(page.tab.url?.absoluteString ?? "")  not running")
      }
      if watched {
        // A page's errors are its site's content.
        _ = try await requireAgentAccess(to: page.summary)
        let errors = app.localProjects.errors.errors[page.tab.id] ?? []
        row["errors"] = errors.map { Self.errorData($0, root: page.project.root ?? page.project.folder) }
        for error in errors {
          let at = error.file.map { LocalPageErrors.relative($0, to: page.project.root ?? page.project.folder) + (error.fileLine.map { ":\($0)" } ?? "") }
          lines.append("    error: \(error.message)" + (at.map { "  (\($0))" } ?? "") + (error.repeats > 1 ? "  ×\(error.repeats)" : ""))
        }
        if errors.isEmpty { lines.append("    no errors since it loaded") }
      }
      rows.append(row)
    }
    if !watched { lines.append("Errors aren't watched for this project: its card's \"Watch for errors\" turns that on.") }
    data["pages"] = rows
    return Output(lines.joined(separator: "\n"), data: data)
  }

  /// The asked folder is the project's, inside it (a subfolder an agent works in), or its work tree above it.
  static func sameProject(_ folder: URL, _ project: LocalProject) -> Bool {
    let asked = folder.path
    let own = project.folder.standardizedFileURL.path
    if asked == own || asked.hasPrefix(own + "/") { return true }
    if let root = project.root?.standardizedFileURL.path, asked == root { return true }
    return false
  }

  static func errorData(_ error: LocalPageError, root: URL) -> [String: Any] {
    [
      "message": error.message, "exception": error.exception, "repeats": error.repeats, "stack": error.stack,
      "file": orNull(error.file.map { LocalPageErrors.relative($0, to: root) }), "line": orNull(error.fileLine), "column": orNull(error.fileColumn),
      "time": ISO8601DateFormatter().string(from: error.time),
    ]
  }
}
