import Foundation

/// Export bookmarks: everything on Shelves as a Netscape bookmarks file, the
/// HTML layout Chrome, Safari, Firefox and the rest import. Unsorted is a folder "Unsorted" (newest first, as its card),
/// then each shelf is a folder with its whole tree in order, empty folders included. The "Bar" shelf (browser import
/// makes it from a bookmarks bar's loose pages) is marked as the toolbar folder (`PERSONAL_TOOLBAR_FOLDER`). What an
/// importer does with that is its own: Chrome puts it on the bar when its bar is empty (else everything goes in an
/// "Imported" folder there), Firefox only on a replace-all import. Pages and folders carry `ADD_DATE` (Unix seconds)
/// from when they were added; shelves' emoji aren't written (the format has no place for them).
public enum ShelfExport {
  /// What `html` wrote: the file, and the pages in it.
  public struct File: Sendable, Equatable {
    public var html: String
    public var pages: Int
  }

  /// The file's own title, as browsers write it.
  static let documentTitle = "Bookmarks"

  /// The save panel's name for the file: "Dew Bookmarks 2026-11-16.html", in the Mac's own calendar day.
  public static func defaultFileName(now: Date = Date(), timeZone: TimeZone = .current) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let day = calendar.dateComponents([.year, .month, .day], from: now)
    return String(format: "Dew Bookmarks %04d-%02d-%02d.html", day.year ?? 0, day.month ?? 0, day.day ?? 0)
  }

  /// The toast when it's written: its count, the file's name, and Show in Finder (`reveal`).
  public static func doneToast(pages: Int, fileName: String, reveal: @escaping @MainActor @Sendable () -> Void) -> Toast {
    Toast(id: toastID, title: "Exported \(pages) \("bookmark".pluralize(count: pages))", text: fileName, icon: "square.and.arrow.up.fill",
          iconColorRole: .success, action: Toast.Action(title: "Show in Finder", plain: true, perform: reveal))
  }

  /// The toast when the file couldn't be written.
  public static func failedToast(_ error: any Error) -> Toast {
    Toast(id: toastID, title: "Export failed", text: error.localizedDescription, icon: "exclamationmark.triangle.fill", iconColorRole: .failure)
  }

  public static let toastID = "shelves.exported"

  /// The toast when Shelves holds no page: no file, no panel.
  public static let nothingToast = ToastRequest(id: toastID, title: "No bookmarks to export yet", icon: "books.vertical")

  /// The whole file. Pure, so it runs off the main actor (`BrowserLibrary.exportShelves`).
  static func html(_ tree: ShelfTree) -> File {
    var out = String()
    out.reserveCapacity(4096 + tree.items.count * 120)
    var pages = 0
    out += """
    <!DOCTYPE NETSCAPE-Bookmark-file-1>
    <!-- This is an automatically generated file.
         It will be read and overwritten.
         DO NOT EDIT! -->
    <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
    <TITLE>\(documentTitle)</TITLE>
    <H1>\(documentTitle)</H1>
    <DL><p>

    """

    func indent(_ level: Int) { out += String(repeating: "    ", count: level) }

    func page(_ item: ShelfItem, level: Int) {
      guard let url = item.url else { return }
      indent(level)
      out += "<DT><A HREF=\""
      out += escape(url.absoluteString)
      out += "\" ADD_DATE=\""
      out += seconds(item.addedAt)
      out += "\">"
      out += escape(oneLine(item.displayTitle))
      out += "</A>\n"
      pages += 1
    }

    func folder(_ item: ShelfItem, name: String, level: Int, depth: Int, toolbar: Bool = false) {
      indent(level)
      out += "<DT><H3 ADD_DATE=\""
      out += seconds(item.addedAt)
      out += "\""
      if toolbar { out += " PERSONAL_TOOLBAR_FOLDER=\"true\"" }
      out += ">"
      out += escape(oneLine(name))
      out += "</H3>\n"
      indent(level)
      out += "<DL><p>\n"
      if depth < ShelfItem.maxDepth {
        for child in tree.childrenOf(item.id) {
          switch child.kind {
          case .page: page(child, level: level + 1)
          case .folder: folder(child, name: ShelfTree.folderName(child), level: level + 1, depth: depth + 1)
          }
        }
      }
      indent(level)
      out += "</DL><p>\n"
    }

    if let unsorted = tree.items[ShelfItem.unsortedID], !tree.unsortedPages.isEmpty {
      folder(unsorted, name: ShelfItem.unsortedTitle, level: 1, depth: 0)
    }
    let shelves = tree.shelves
    let bar = barShelf(shelves)
    for shelf in shelves {
      folder(shelf, name: ShelfTree.folderName(shelf), level: 1, depth: 0, toolbar: shelf.id == bar?.id)
    }
    out += "</DL><p>\n"
    return File(html: out, pages: pages)
  }

  /// The shelf marked as the toolbar folder: the first named "Bar" (case and spaces aside), the name
  /// browser import gives a bar's loose pages (`ShelfItem.barShelfTitle`). One renamed since is an ordinary folder.
  static func barShelf(_ shelves: [ShelfItem]) -> ShelfItem? {
    shelves.first { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(ShelfItem.barShelfTitle) == .orderedSame }
  }

  static func seconds(_ date: Date) -> String { String(Int64(max(0, date.timeIntervalSince1970.rounded(.down)))) }

  /// A title on one line: newlines and tabs become spaces.
  static func oneLine(_ text: String) -> String {
    guard text.contains(where: { $0.isNewline || $0 == "\t" }) else { return text }
    return String(text.map { $0.isNewline || $0 == "\t" ? " " : $0 })
  }

  /// Text and attribute values as HTML: & < > " ' as entities.
  static func escape(_ text: String) -> String {
    guard text.utf8.contains(where: { $0 == 0x26 || $0 == 0x3C || $0 == 0x3E || $0 == 0x22 || $0 == 0x27 }) else { return text }
    var out = String()
    out.reserveCapacity(text.utf8.count + 16)
    for character in text {
      switch character {
      case "&": out += "&amp;"
      case "<": out += "&lt;"
      case ">": out += "&gt;"
      case "\"": out += "&quot;"
      case "'": out += "&#39;"
      default: out.append(character)
      }
    }
    return out
  }
}

extension ShelfItem {
  /// The shelf browser import makes from a bookmarks bar's loose pages, and export writes as the toolbar folder.
  public static let barShelfTitle = "Bar"
}

extension BrowserLibrary {
  /// Whether Shelves holds any page to export.
  public var hasShelvedPages: Bool { shelfItems.values.contains { $0.isPage && $0.url != nil } }

  /// The bookmarks file for everything on Shelves (`ShelfExport`), built off the main actor. The main actor only copies
  /// the rows and the folder index if it's built (copy on write: no walk); a missing index is sorted off it too.
  public func exportShelves() async -> ShelfExport.File {
    let items = shelfItems, children = shelfIndexCache
    return await Task.detached(priority: .userInitiated) { ShelfExport.html(ShelfTree(items: items, children: children)) }.value
  }
}
