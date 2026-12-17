import AppKit
import DewCore

extension ProjectApps {
  /// A file at a line, in the person's editor: through the editor's own address when it takes a line
  /// (`EditorLink`), else the file opened in it. With no editor installed, the file is shown in Finder: its default app
  /// could run it (a `.command` opens in Terminal).
  static func open(_ file: URL, line: Int, column: Int?, defaults: UserDefaults) {
    guard let editor = preferred(editors, key: editorKey, defaults: defaults) else {
      NSWorkspace.shared.activateFileViewerSelecting([file])
      return
    }
    if let url = EditorLink.url(bundleID: editor.bundleID, file: file, line: line, column: column) {
      NSWorkspace.shared.open([url], withApplicationAt: editor.url, configuration: NSWorkspace.OpenConfiguration())
    } else {
      NSWorkspace.shared.open([file], withApplicationAt: editor.url, configuration: NSWorkspace.OpenConfiguration())
    }
  }
}
