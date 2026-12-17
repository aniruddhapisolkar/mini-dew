import Foundation

/// A dev server's output as the log drawer shows it: the last `limit` lines, colors
/// kept, a progress line rewritten in place (`\r`) shown once, every other terminal control left out. In memory only;
/// the file it's read from goes when the server stops.
public struct DevServerLog: Sendable, Equatable {
  public static let limit = 5_000

  public private(set) var lines: [String] = []
  /// Lines dropped off the top so far: a line's number (for the view's identity) is `dropped + index`.
  public private(set) var dropped = 0
  /// The line being written, not ended yet.
  public private(set) var partial = ""
  private var carriage = false
  private var pendingBytes = Data()
  /// A control sequence cut off at the end of a read: it waits for the rest.
  private var pendingText = ""

  public init() {}

  /// Every line, the unfinished one last when it has text.
  public var shownLines: [String] { partial.isEmpty ? lines : lines + [partial] }

  /// Adds output as read. A UTF-8 character split between two reads waits for its other bytes.
  public mutating func append(_ data: Data) {
    var bytes = pendingBytes + data
    pendingBytes = Data()
    // Keep an incomplete trailing UTF-8 sequence for the next read.
    var cut = bytes.count
    var back = 0
    while back < 4, cut - back - 1 >= 0 {
      let byte = bytes[bytes.startIndex + cut - back - 1]
      if byte & 0xC0 == 0x80 { back += 1; continue }
      let need = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
      if need > back + 1 { cut -= back + 1 }
      break
    }
    if cut < bytes.count {
      pendingBytes = Data(bytes[(bytes.startIndex + cut)...])
      bytes = Data(bytes[bytes.startIndex..<(bytes.startIndex + cut)])
    }
    append(String(decoding: bytes, as: UTF8.self))
  }

  public mutating func append(_ text: String) {
    var text = pendingText + text
    pendingText = ""
    if let esc = text.lastIndex(of: "\u{1B}"), !AnsiText.isComplete(text[esc...]), text.distance(from: esc, to: text.endIndex) < 64 {
      pendingText = String(text[esc...])
      text = String(text[..<esc])
    }
    for char in AnsiText.keepingColors(text) {
      switch char {
      case "\n", "\r\n":
        commit()
      case "\r":
        carriage = true
      default:
        if carriage { partial = ""; carriage = false }
        partial.append(char)
      }
    }
    if lines.count > Self.limit {
      let extra = lines.count - Self.limit
      lines.removeFirst(extra)
      dropped += extra
    }
  }

  private mutating func commit() {
    lines.append(partial)
    partial = ""
    carriage = false
  }

  /// Everything shown, colors left out: what Copy copies.
  public var plainText: String { shownLines.map(AnsiText.plain).joined(separator: "\n") }
}

/// Terminal colors in a dev server's output: what's kept, and the text's colored runs.
public enum AnsiText {
  public struct Style: Equatable, Sendable {
    /// 0–7 normal, 8–15 bright, 16–255 the 256-color cube; nil: the drawer's own text color.
    public var color: Int?
    public var bold = false
    public var dim = false
    public var italic = false
    public var underline = false
    public init(color: Int? = nil, bold: Bool = false, dim: Bool = false, italic: Bool = false, underline: Bool = false) {
      self.color = color; self.bold = bold; self.dim = dim; self.italic = italic; self.underline = underline
    }
  }

  public struct Run: Equatable, Sendable {
    public var text: String
    public var style: Style
    public init(_ text: String, _ style: Style = Style()) { self.text = text; self.style = style }
  }

  private static let escape: Character = "\u{1B}"

  /// `sequence` (from an ESC) is whole: a CSI with its final byte, an OSC with its end, or a two-character escape.
  static func isComplete(_ sequence: Substring) -> Bool {
    let chars = Array(sequence)
    guard chars.count >= 2 else { return false }
    switch chars[1] {
    case "[": return chars.dropFirst(2).contains { ($0.asciiValue.map { (0x40...0x7E).contains($0) }) ?? false }
    case "]": return chars.contains("\u{7}") || sequence.contains("\u{1B}\\")
    default: return true
    }
  }

  /// `text` with color codes (SGR, `ESC[…m`) kept and every other control sequence left out: cursor moves, clearing
  /// the screen or line, window titles and hyperlinks (OSC), bells.
  public static func keepingColors(_ text: String) -> String {
    guard text.contains(escape) || text.contains("\u{7}") || text.contains("\u{8}") else { return text }
    var out = ""
    var chars = Array(text)
    var i = 0
    while i < chars.count {
      let c = chars[i]
      if c == escape, i + 1 < chars.count {
        let next = chars[i + 1]
        if next == "[" {
          var j = i + 2
          while j < chars.count, let ascii = chars[j].asciiValue, !(0x40...0x7E).contains(ascii) { j += 1 }
          if j < chars.count, chars[j] == "m" { out.append(contentsOf: chars[i...j]) }
          i = j + 1
          continue
        }
        if next == "]" {
          // OSC: up to BEL or ESC \.
          var j = i + 2
          while j < chars.count, chars[j] != "\u{7}", !(chars[j] == escape && j + 1 < chars.count && chars[j + 1] == "\\") { j += 1 }
          i = j < chars.count && chars[j] == escape ? j + 2 : j + 1
          continue
        }
        i += 2
        continue
      }
      if c == "\u{7}" { i += 1; continue }
      if c == "\u{8}" { if !out.isEmpty { out.removeLast() }; i += 1; continue }
      out.append(c)
      i += 1
    }
    chars.removeAll()
    return out
  }

  /// The line's text without color codes.
  public static func plain(_ line: String) -> String { runs(line).map(\.text).joined() }

  /// The line in runs of one style each.
  public static func runs(_ line: String) -> [Run] {
    guard line.contains(escape) else { return line.isEmpty ? [] : [Run(line)] }
    var out: [Run] = []
    var style = Style()
    var text = ""
    let chars = Array(line)
    var i = 0
    while i < chars.count {
      if chars[i] == escape, i + 1 < chars.count, chars[i + 1] == "[" {
        var j = i + 2
        while j < chars.count, chars[j] != "m" { j += 1 }
        if !text.isEmpty { out.append(Run(text, style)); text = "" }
        apply(String(chars[(i + 2)..<min(j, chars.count)]), to: &style)
        i = j + 1
        continue
      }
      text.append(chars[i])
      i += 1
    }
    if !text.isEmpty { out.append(Run(text, style)) }
    return out
  }

  static func apply(_ params: String, to style: inout Style) {
    let codes = params.isEmpty ? [0] : params.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
    var k = 0
    while k < codes.count {
      let code = codes[k]
      switch code {
      case 0: style = Style()
      case 1: style.bold = true
      case 2: style.dim = true
      case 3: style.italic = true
      case 4: style.underline = true
      case 22: style.bold = false; style.dim = false
      case 23: style.italic = false
      case 24: style.underline = false
      case 30...37: style.color = code - 30
      case 90...97: style.color = code - 90 + 8
      case 39: style.color = nil
      case 38:
        if k + 2 < codes.count, codes[k + 1] == 5 { style.color = codes[k + 2]; k += 2 }
        else if k + 4 < codes.count, codes[k + 1] == 2 { style.color = nil; k += 4 }
      case 40...49, 100...107: break   // backgrounds: the drawer keeps its own
      default: break
      }
      k += 1
    }
  }
}

/// `src/App.tsx:42:7` in a log line: the file in the project and where in it, for the editor.
public struct DevServerFileLink: Equatable, Sendable {
  public var range: Range<String.Index>
  public var file: URL
  public var line: Int
  public var column: Int?
}

public enum DevServerFileLinks {
  // A path with an extension, then :line and maybe :column; a file:// address too.
  private static let pattern = try! NSRegularExpression(
    pattern: #"(?:file://)?((?:~/|\.{1,2}/|/)?[A-Za-z0-9_@+\-.]+(?:/[A-Za-z0-9_@+\-.\[\]()]+)*\.[A-Za-z0-9]{1,8}):(\d{1,7})(?::(\d{1,5}))?"#)

  /// The links in `plain` (a line without color codes) to files that exist in `folder`'s project (`root`, its git work
  /// tree, or `folder`). Relative paths are the server's folder's; a path outside the project isn't a link.
  public static func links(in plain: String, folder: URL, root: URL?, exists: (URL) -> Bool) -> [DevServerFileLink] {
    let ns = plain as NSString
    var out: [DevServerFileLink] = []
    let base = (root ?? folder).standardizedFileURL.path
    for match in pattern.matches(in: plain, range: NSRange(location: 0, length: ns.length)) {
      let path = ns.substring(with: match.range(at: 1))
      guard let line = Int(ns.substring(with: match.range(at: 2))), line > 0 else { continue }
      let column = match.range(at: 3).location == NSNotFound ? nil : Int(ns.substring(with: match.range(at: 3)))
      let file: URL
      if path.hasPrefix("/") { file = URL(fileURLWithPath: path) }
      else if path.hasPrefix("~/") { file = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(String(path.dropFirst(2))) }
      else { file = folder.appendingPathComponent(path) }
      let standard = file.standardizedFileURL
      guard standard.path == base || standard.path.hasPrefix(base + "/"), exists(standard),
            let range = Range(match.range, in: plain) else { continue }
      out.append(DevServerFileLink(range: range, file: standard, line: line, column: column))
    }
    return out
  }
}

extension EditorLink {
  /// A drawer link's address (`dew-file:` with the file, line and column), and back.
  public static func drawerURL(_ link: DevServerFileLink) -> URL? {
    var parts = URLComponents()
    parts.scheme = "dew-file"
    parts.path = link.file.path
    parts.queryItems = [URLQueryItem(name: "line", value: String(link.line))] + (link.column.map { [URLQueryItem(name: "column", value: String($0))] } ?? [])
    return parts.url
  }

  public static func fromDrawerURL(_ url: URL) -> (file: URL, line: Int, column: Int?)? {
    guard url.scheme == "dew-file", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let line = parts.queryItems?.first(where: { $0.name == "line" })?.value.flatMap(Int.init) else { return nil }
    let column = parts.queryItems?.first(where: { $0.name == "column" })?.value.flatMap(Int.init)
    return (URL(fileURLWithPath: parts.path), line, column)
  }
}
