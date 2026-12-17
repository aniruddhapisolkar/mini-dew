import AppKit
import DewCore

/// "Copy All Links" and "Paste Link into Folder".
@MainActor
enum FolderLinkActions {
  /// The links, one per line, and a toast saying how many.
  static func copy(_ links: [URL], from name: String, app: AppState) {
    guard !links.isEmpty else {
      app.toasts.post(Toast(title: "No links to copy", text: "Only New Pages in \(name)", icon: "link"))
      return
    }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(links.map(\.absoluteString).joined(separator: "\n"), forType: .string)
    app.toasts.post(Toast(title: links.count == 1 ? "Copied 1 link" : "Copied \(links.count) links", text: name, icon: "link"))
  }

  /// The link on the clipboard as a page at the end of the folder (or divider), shown; a toast without one.
  static func paste(into folder: PageFolder, divider: PageDivider? = nil, app: AppState) {
    guard let url = NSPasteboard.general.string(forType: .string).flatMap(SearchNavigation.link(fromPasted:)) else {
      app.toasts.post(Toast(title: "No link to paste", text: "Copy a web address first", icon: "doc.on.clipboard"))
      return
    }
    app.actions.newPage(in: folder, divider: divider, url: url)
  }
}
