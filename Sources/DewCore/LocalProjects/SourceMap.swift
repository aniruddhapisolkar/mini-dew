import Foundation

/// A dev server's source map: where a line and column of the code the page ran
/// came from in the project (`src/Cart.tsx:42:7`). Version 3 maps, as Vite, webpack, esbuild and Next serve them.
public struct SourceMap: Sendable {
  public struct Place: Equatable, Sendable {
    public var source: String
    /// 1-based, as editors count.
    public var line: Int
    public var column: Int
    public init(source: String, line: Int, column: Int) { self.source = source; self.line = line; self.column = column }
  }

  /// The map's `mappings` as sent: decoded only up to the line asked for, so a big map costs its own size, not the
  /// many times more its segments would.
  private let mappings: [UInt8]
  public let sources: [String]
  public let sourceRoot: String?
  /// What it holds, for the cache's byte budget.
  public var byteCount: Int { mappings.count + sources.reduce(0) { $0 + $1.utf8.count } }

  public init?(json data: Data) {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    // An index map (`sections`): its first section's map, which is what dev servers' single-module maps hold.
    var map = object
    if let sections = object["sections"] as? [[String: Any]], let first = sections.first?["map"] as? [String: Any] { map = first }
    guard let mappings = map["mappings"] as? String, let sources = map["sources"] as? [Any],
          mappings.utf8.allSatisfy({ Self.base64[$0] != nil || $0 == UInt8(ascii: ",") || $0 == UInt8(ascii: ";") }) else { return nil }
    self.mappings = Array(mappings.utf8)
    self.sources = sources.map { ($0 as? String) ?? "" }
    sourceRoot = (map["sourceRoot"] as? String).flatMap { $0.isEmpty ? nil : $0 }
  }

  /// The original place of 1-based `line` and `column` (a stack frame's), from the nearest segment at or before it.
  public func place(line: Int, column: Int) -> Place? {
    guard line >= 1, let segments = Self.segments(mappings, line: line - 1) else { return nil }
    let col = max(0, column - 1)
    guard let segment = segments.last(where: { $0.column <= col }) ?? segments.first,
          segment.source >= 0, segment.source < sources.count else { return nil }
    return Place(source: sources[segment.source], line: segment.line + 1, column: segment.sourceColumn + 1)
  }

  // MARK: Decoding

  private static let base64: [UInt8: Int] = {
    var table: [UInt8: Int] = [:]
    for (i, c) in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8.enumerated() { table[c] = i }
    return table
  }()

  /// Generated line `row`'s segments (0-based): every earlier line is read for the running source, line and column, but
  /// only this one's are kept. Nil past the map's end.
  static func segments(_ mappings: [UInt8], line row: Int) -> [(column: Int, source: Int, line: Int, sourceColumn: Int)]? {
    var out: [(column: Int, source: Int, line: Int, sourceColumn: Int)] = []
    var current = 0
    var source = 0, line = 0, sourceColumn = 0, column = 0
    var fields: [Int] = []
    var value = 0, shift = 0
    func endSegment() {
      guard !fields.isEmpty else { return }
      column += fields[0]
      if fields.count >= 4 {
        source += fields[1]; line += fields[2]; sourceColumn += fields[3]
        if current == row { out.append((column, source, line, sourceColumn)) }
      }
      fields.removeAll(keepingCapacity: true)
    }
    for byte in mappings {
      switch byte {
      case UInt8(ascii: ","):
        endSegment()
      case UInt8(ascii: ";"):
        endSegment()
        if current == row { return out }
        current += 1
        column = 0
      default:
        guard let digit = base64[byte] else { return nil }
        value += (digit & 31) << shift
        if digit & 32 != 0 {
          shift += 5
          if shift > 60 { return nil }
        } else {
          fields.append(value & 1 == 1 ? -(value >> 1) : value >> 1)
          value = 0
          shift = 0
        }
      }
    }
    endSegment()
    return current == row ? out : nil
  }

  // MARK: Finding it

  /// The `//# sourceMappingURL=` at the end of a script, as written (a `data:` URL or an address relative to the script).
  public static func mappingURL(in script: String) -> String? {
    // The last one counts; only the tail is searched (scripts are big, the comment ends them).
    let tail = script.suffix(256 * 1024)
    var found: String?
    for line in tail.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      for prefix in ["//# sourceMappingURL=", "//@ sourceMappingURL=", "/*# sourceMappingURL="] where trimmed.hasPrefix(prefix) {
        var value = String(trimmed.dropFirst(prefix.count))
        if value.hasSuffix("*/") { value = String(value.dropLast(2)).trimmingCharacters(in: .whitespaces) }
        found = value
        break
      }
      if found != nil { break }
    }
    return found
  }

  /// A `data:application/json;base64,…` map's bytes.
  public static func inline(_ url: String) -> Data? {
    guard url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") else { return nil }
    let meta = url[url.index(url.startIndex, offsetBy: 5)..<comma]
    let body = String(url[url.index(after: comma)...])
    if meta.hasSuffix(";base64") { return Data(base64Encoded: body) }
    return body.removingPercentEncoding.map { Data($0.utf8) }
  }

  /// A map source's file in the project, when it's one: an absolute path in the project's folder or work tree, a
  /// `webpack://name/./src/…` source, or a path relative to the map's address served from the project's folder (Vite's
  /// `/src/App.tsx`). Nil for a dependency's or anything outside the project.
  public static func file(for source: String, sourceRoot: String?, mapURL: URL, folder: URL, root: URL?) -> URL? {
    let base = (root ?? folder).standardizedFileURL.path
    func inProject(_ url: URL) -> URL? {
      let path = url.standardizedFileURL.path
      guard path.hasPrefix(base + "/"), !path.contains("/node_modules/"), !url.pathExtension.isEmpty else { return nil }
      return url.standardizedFileURL
    }
    var source = source
    if let sourceRoot, !source.hasPrefix("/"), !source.contains("://") {
      source = sourceRoot.hasSuffix("/") ? sourceRoot + source : sourceRoot + "/" + source
    }
    if source.hasPrefix("file://"), let url = URL(string: source), url.isFileURL { return inProject(url) }
    if source.hasPrefix("webpack://") || source.hasPrefix("turbopack://") {
      // webpack://<project name>/./src/App.tsx → src/App.tsx under the server's folder.
      let rest = source.drop { $0 != "/" }.dropFirst(2).drop { $0 != "/" }.dropFirst()
      var path = String(rest)
      while path.hasPrefix("./") { path.removeFirst(2) }
      if path.hasPrefix("/") { return inProject(URL(fileURLWithPath: path)) }
      return inProject(folder.appendingPathComponent(path))
    }
    // A path on this Mac (Vite and esbuild write absolute ones): the project's, or nothing. A server's own path
    // (`/src/App.tsx`) is neither, and is read below.
    let disk = ["/Users/", "/Volumes/", "/private/", "/var/", "/tmp/", "/opt/", "/home/", "/Library/", "/System/"]
    if source.hasPrefix("/"), source.hasPrefix(base + "/") || disk.contains(where: source.hasPrefix) || FileManager.default.fileExists(atPath: source) {
      return inProject(URL(fileURLWithPath: source))
    }
    // Relative to the map's address: the address's path in the server's folder.
    guard let resolved = URL(string: source, relativeTo: mapURL)?.absoluteURL, LocalAddress(resolved) != nil else { return nil }
    let path = resolved.path.removingPercentEncoding ?? resolved.path
    // Vite serves files outside its root (a linked workspace package) as `/@fs/<absolute path>`.
    if path.hasPrefix("/@fs/") { return inProject(URL(fileURLWithPath: String(path.dropFirst(4)))) }
    guard !path.isEmpty, !path.hasPrefix("/@") else { return nil }
    return inProject(folder.appendingPathComponent(String(path.drop { $0 == "/" })))
  }
}
