import Foundation

/// Export as Markdown: one file per kept page, its address and when it was read on top, so
/// what Hindsight kept can go into Obsidian, Logseq or any folder an agent reads, and so it's the person's whatever
/// becomes of Hindsight.
public enum HindsightExport {
  /// A file name for `page`: the read date, then its title (or site), safe for any file system.
  public static func fileName(for page: HindsightPage, calendar: Calendar = .current) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: page.capturedAt)
    let date = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    let name = page.title.isEmpty ? (page.url.host ?? "page") : page.title
    let safe = name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" ? String($0) : " " }.joined()
      .split(separator: " ").joined(separator: " ")
    return "\(date) \(clipped(String(safe.prefix(80))).trimmingCharacters(in: .whitespaces)).md"
  }

  /// A file name has at most 255 bytes: a title of 80 characters in Thai, Hindi or Arabic (several bytes each) can have
  /// more. Cut at a character's end, leaving room for the date, a " 99" and ".md".
  static let titleBytes = 220

  private static func clipped(_ title: String) -> String {
    var bytes = 0
    var end = title.startIndex
    for index in title.indices {
      let next = title.index(after: index)
      bytes += title[index..<next].utf8.count
      if bytes > titleBytes { break }
      end = next
    }
    return String(title[..<end])
  }

  /// The file's text: a front matter with the title, address and read time, then the page's text as Dew kept it.
  public static func markdown(for page: HindsightPage) -> String {
    let title = page.title.replacingOccurrences(of: "\"", with: "'")
    let read = ISO8601DateFormatter().string(from: page.capturedAt)
    return """
      ---
      title: "\(title)"
      url: \(page.url.absoluteString)
      read: \(read)
      source: Dew Hindsight
      ---

      # \(page.title.isEmpty ? (page.url.host ?? page.url.absoluteString) : page.title)

      \(page.text)

      """
  }

  /// Writes `pages` into `folder`, a name made unique when two pages share one. Returns how many files were written.
  @discardableResult
  public static func write(_ pages: [HindsightPage], to folder: URL) throws -> Int {
    var writer = Writer(folder: folder)
    return try writer.write(pages)
  }

  /// Writes batch after batch into one folder, names unique across them.
  public struct Writer: Sendable {
    public let folder: URL
    private var used = Set<String>()

    public init(folder: URL) { self.folder = folder }

    @discardableResult
    public mutating func write(_ pages: [HindsightPage]) throws -> Int {
      try HindsightExport.write(pages, to: folder, used: &used)
    }
  }

  static func write(_ pages: [HindsightPage], to folder: URL, used: inout Set<String>) throws -> Int {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var written = 0
    for page in pages {
      var name = fileName(for: page)
      var n = 2
      while used.contains(name.lowercased()) || FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
        name = fileName(for: page).replacingOccurrences(of: ".md", with: " \(n).md")
        n += 1
      }
      used.insert(name.lowercased())
      // One page that can't be written doesn't stop the others.
      if (try? Data(markdown(for: page).utf8).write(to: folder.appendingPathComponent(name), options: .atomic)) != nil { written += 1 }
    }
    return written
  }
}
