import Foundation

/// Custom workspace icons (an image dropped or picked in the workspace's icon editor) are files in the open data folder,
/// `WorkspaceIcons/<workspace id>-<8 hex>.<ext>` (older ones `<workspace id>.<ext>`), saved by their full path. Icons
/// saved before each account had its own data were written to the Mac's data root (and, by dev copies, to the installed
/// app's root); at launch they're pointed at this folder's copy, or copied into it, so an account never reads another
/// folder's files.
public enum WorkspaceIconFiles {
  public static let directoryName = "WorkspaceIcons"

  public static func directory(in dataDirectory: URL) -> URL {
    dataDirectory.appendingPathComponent(directoryName, isDirectory: true)
  }

  /// Every icon saved as a file in a `WorkspaceIcons` folder other than `dataDirectory`'s: points it at this folder's
  /// file of the same name (moved here with the data), or copies the file here first when only the old one exists. An
  /// icon whose file is gone everywhere is left as it is. Returns how many workspaces changed.
  @MainActor
  @discardableResult
  public static func relocate(_ workspaces: [Workspace], to dataDirectory: URL) -> Int {
    let fm = FileManager.default
    let directory = directory(in: dataDirectory).standardizedFileURL
    var changed = 0
    for workspace in workspaces {
      guard let url = workspace.iconURL, url.isFileURL, url.deletingLastPathComponent().lastPathComponent == directoryName,
            url.deletingLastPathComponent().standardizedFileURL.path != directory.path else { continue }
      let here = directory.appendingPathComponent(url.lastPathComponent)
      if !fm.fileExists(atPath: here.path) {
        guard fm.fileExists(atPath: url.path) else { continue }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard (try? fm.copyItem(at: url, to: here)) != nil else { continue }
      }
      workspace.iconURL = here
      changed += 1
    }
    return changed
  }
}
