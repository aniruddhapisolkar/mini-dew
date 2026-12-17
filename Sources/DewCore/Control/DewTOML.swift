import Foundation

/// Edits Codex's `config.toml` for `dew connect`: adds, replaces or removes one
/// `[mcp_servers.<name>]` table and leaves every other line as it was, comments too. Only that layout is edited: a server
/// written inline (`mcp_servers = { … }`) or with dotted keys (`mcp_servers.dew.command = …`) is refused, because
/// moving it would mean rewriting lines that aren't ours.
public struct DewTOML {
  public typealias Failure = DewJSONC.Failure

  enum Statement {
    /// `[a.b]` or `[[a.b]]`.
    case header(keys: [String], array: Bool)
    /// `key.parts = value`, under the last header.
    case assignment(keys: [String], value: String)
  }

  struct Line {
    var statement: Statement
    /// The statement's lines (a value can go on over several).
    var lines: Range<Int>
  }

  public let text: String
  let lines: [String]
  let statements: [Line]

  public init(_ data: Data) throws {
    guard let text = String(data: data, encoding: .utf8) else { throw Failure("the settings aren't UTF-8 text") }
    self.text = text
    var lines = text.components(separatedBy: "\n")
    if lines.last == "" { lines.removeLast() }
    self.lines = lines
    statements = try Self.scan(lines)
  }

  // MARK: Reading

  /// The `[mcp_servers.<name>]` table: its lines (with its own sub-tables, not the comments and blank lines after it) and
  /// its plain values.
  public struct Table {
    public var lines: Range<Int>
    public var values: [String: String]

    public var command: String? { values["command"].flatMap(DewTOML.string) }
    public var args: [String]? { values["args"].flatMap(DewTOML.strings) }
  }

  public func server(_ name: String) throws -> Table? {
    let ours = ["mcp_servers", name]
    var section: [String] = []
    var start: Int?, end: Int?
    var values: [String: String] = [:]
    for line in statements {
      switch line.statement {
      case .header(let keys, let array):
        let inside = keys.starts(with: ours)
        if inside, end != nil { throw Failure("[mcp_servers.\(name)] is split by other tables; put its parts together first") }
        if start != nil, end == nil, !inside { end = lastContent(before: line.lines.lowerBound) }
        if keys == ours {
          if array || start != nil { throw Failure("[mcp_servers.\(name)] is in the settings twice") }
          start = line.lines.lowerBound
        } else if keys == ["mcp_servers"], array {
          throw Failure("mcp_servers is an array of tables here; Dew can't add to it")
        }
        section = keys
      case .assignment(let keys, let value):
        let full = section + keys
        if section == ours, keys.count == 1 {
          values[keys[0]] = value
        } else if full.starts(with: ours), !section.starts(with: ours) {
          throw Failure("\(name) is set inline or with dotted keys under mcp_servers; move it to a [mcp_servers.\(name)] table of its own first")
        } else if full == ["mcp_servers"] {
          throw Failure("mcp_servers is an inline table here; Dew can't add a table to it")
        }
      }
    }
    guard let start else { return nil }
    return Table(lines: start..<(end ?? lastContent(before: lines.count)), values: values)
  }

  /// Just after the last line before `end` that isn't blank or a comment: those belong to what comes next.
  private func lastContent(before end: Int) -> Int {
    var cut = end
    while cut > 0 {
      let trimmed = lines[cut - 1].trimmingCharacters(in: .whitespaces)
      if !trimmed.isEmpty && !trimmed.hasPrefix("#") { break }
      cut -= 1
    }
    return cut
  }

  // MARK: Editing

  /// The file with `[mcp_servers.<name>]` set to `values` (in order). A table that's there is replaced where it is.
  public func setting(server name: String, to values: [(String, Value)]) throws -> Data {
    let block = ["[mcp_servers.\(Self.key(name))]"] + values.map { "\($0.0) = \($0.1.rendered)" }
    var result = lines
    if let table = try server(name) {
      result.replaceSubrange(table.lines, with: block)
    } else {
      if let last = result.last, !last.trimmingCharacters(in: .whitespaces).isEmpty { result.append("") }
      result += block
    }
    return try checked(result, name: name)
  }

  /// The file with `values` set in `[mcp_servers.<name>]` where they are (a missing one just under the header), and
  /// everything else in the table as it was: its other keys, dotted keys and sub-tables (`[mcp_servers.<name>.env]`).
  public func updating(server name: String, with values: [(String, Value)]) throws -> Data {
    guard let table = try server(name) else { return try setting(server: name, to: values) }
    let ours = ["mcp_servers", name]
    var section: [String] = []
    var found: [(key: String, lines: Range<Int>)] = []
    for line in statements {
      switch line.statement {
      case .header(let keys, _): section = keys
      case .assignment(let keys, _):
        if section == ours, keys.count == 1, values.contains(where: { $0.0 == keys[0] }) { found.append((keys[0], line.lines)) }
      }
    }
    var result = lines
    for (key, range) in found.sorted(by: { $0.lines.lowerBound > $1.lines.lowerBound }) {
      guard let value = values.first(where: { $0.0 == key })?.1 else { continue }
      // A comment at the end of a one-line value stays with it.
      let comment = range.count == 1 ? Self.trailingComment(lines[range.lowerBound]).map { " " + $0 } ?? "" : ""
      result.replaceSubrange(range, with: ["\(key) = \(value.rendered)\(comment)"])
    }
    let missing = values.filter { value in !found.contains { $0.key == value.0 } }.map { "\($0.0) = \($0.1.rendered)" }
    result.insert(contentsOf: missing, at: table.lines.lowerBound + 1)
    return try checked(result, name: name)
  }

  /// A line's `# comment`, outside its strings.
  static func trailingComment(_ line: String) -> String? {
    var quote: Character?
    var escaped = false
    for index in line.indices {
      let char = line[index]
      if let open = quote {
        if escaped { escaped = false } else if open == "\"" && char == "\\" { escaped = true } else if char == open { quote = nil }
      } else if char == "\"" || char == "'" {
        quote = char
      } else if char == "#" {
        return String(line[index...])
      }
    }
    return nil
  }

  /// The file without `[mcp_servers.<name>]` (the same file when it isn't there).
  public func removing(server name: String) throws -> Data {
    guard let table = try server(name) else { return Data(text.utf8) }
    var result = lines
    var range = table.lines
    // One blank line goes with it, so none pile up.
    if range.lowerBound > 0, result[range.lowerBound - 1].trimmingCharacters(in: .whitespaces).isEmpty,
       range.upperBound == result.count || result[range.upperBound].trimmingCharacters(in: .whitespaces).isEmpty {
      range = (range.lowerBound - 1)..<range.upperBound
    }
    result.removeSubrange(range)
    return try checked(result, name: name)
  }

  /// The new lines as a file, read back: a layout this misjudged fails here rather than reaching Codex.
  private func checked(_ result: [String], name: String) throws -> Data {
    let data = Data((result.joined(separator: "\n") + (result.isEmpty ? "" : "\n")).utf8)
    _ = try DewTOML(data).server(name)
    return data
  }

  public enum Value {
    case string(String)
    case strings([String])
    case int(Int)
    /// A value as the file had it.
    case raw(String)

    var rendered: String {
      switch self {
      case .string(let text): return DewTOML.quoted(text)
      case .strings(let list): return "[" + list.map(DewTOML.quoted).joined(separator: ", ") + "]"
      case .int(let number): return String(number)
      case .raw(let text): return text
      }
    }
  }

  // MARK: Values

  static func quoted(_ text: String) -> String {
    var result = "\""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": result += "\\\""
      case "\\": result += "\\\\"
      case "\n": result += "\\n"
      case "\t": result += "\\t"
      case "\r": result += "\\r"
      default:
        if scalar.value < 0x20 || scalar.value == 0x7F { result += String(format: "\\u%04X", scalar.value) } else { result.unicodeScalars.append(scalar) }
      }
    }
    return result + "\""
  }

  /// A key as a header part: bare when it can be.
  static func key(_ name: String) -> String {
    name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") } ? name : quoted(name)
  }

  /// A one-line string value (`"…"` or `'…'`), else nil.
  static func string(_ value: String) -> String? {
    var reader = Reader(Array(value.trimmingCharacters(in: .whitespaces).unicodeScalars))
    guard let text = reader.string(), reader.atEnd else { return nil }
    return text
  }

  /// An array of strings, else nil.
  static func strings(_ value: String) -> [String]? {
    var reader = Reader(Array(value.unicodeScalars))
    reader.skip()
    guard reader.take("[") else { return nil }
    var list: [String] = []
    while true {
      reader.skip()
      if reader.take("]") { break }
      guard let item = reader.string() else { return nil }
      list.append(item)
      reader.skip()
      if reader.take(",") { continue }
      reader.skip()
      guard reader.take("]") else { return nil }
      break
    }
    reader.skip()
    return reader.atEnd ? list : nil
  }

  struct Reader {
    let scalars: [Unicode.Scalar]
    var i = 0

    init(_ scalars: [Unicode.Scalar]) { self.scalars = scalars }

    var atEnd: Bool { i >= scalars.count }

    mutating func take(_ scalar: Unicode.Scalar) -> Bool {
      guard i < scalars.count, scalars[i] == scalar else { return false }
      i += 1
      return true
    }

    /// Spaces, line ends and comments.
    mutating func skip() {
      while i < scalars.count {
        if [" ", "\t", "\n", "\r"].contains(scalars[i]) { i += 1; continue }
        if scalars[i] == "#" {
          while i < scalars.count, scalars[i] != "\n" { i += 1 }
          continue
        }
        return
      }
    }

    mutating func string() -> String? {
      if take("'") {
        var text = String.UnicodeScalarView()
        while i < scalars.count, scalars[i] != "'", scalars[i] != "\n" { text.append(scalars[i]); i += 1 }
        return take("'") ? String(text) : nil
      }
      guard take("\"") else { return nil }
      var text = String.UnicodeScalarView()
      while i < scalars.count, scalars[i] != "\"" {
        if scalars[i] == "\n" { return nil }
        if scalars[i] == "\\" {
          i += 1
          guard i < scalars.count else { return nil }
          let escape = scalars[i]
          i += 1
          switch escape {
          case "n": text.append("\n")
          case "t": text.append("\t")
          case "r": text.append("\r")
          case "b": text.append("\u{8}")
          case "f": text.append("\u{C}")
          case "\"", "\\": text.append(escape)
          case "u", "U":
            let count = escape == "u" ? 4 : 8
            guard i + count <= scalars.count, let code = UInt32(String(String.UnicodeScalarView(scalars[i..<(i + count)])), radix: 16),
                  let scalar = Unicode.Scalar(code) else { return nil }
            text.append(scalar)
            i += count
          default: return nil
          }
          continue
        }
        text.append(scalars[i])
        i += 1
      }
      return take("\"") ? String(text) : nil
    }
  }

  // MARK: Scanning

  /// Each statement and the lines it takes: a value goes on while a bracket or a multi-line string is open.
  static func scan(_ lines: [String]) throws -> [Line] {
    var result: [Line] = []
    var index = 0
    while index < lines.count {
      let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || trimmed.hasPrefix("#") { index += 1; continue }
      let start = index
      if trimmed.hasPrefix("[") {
        let array = trimmed.hasPrefix("[[")
        var reader = Reader(Array(trimmed.unicodeScalars))
        reader.i = array ? 2 : 1
        guard let keys = keyPath(&reader, until: "]"), reader.take("]"), !array || reader.take("]") else {
          throw Failure("line \(index + 1) isn't a table header Dew can read")
        }
        reader.skip()
        guard reader.atEnd else { throw Failure("line \(index + 1) has more after its table header") }
        result.append(Line(statement: .header(keys: keys, array: array), lines: start..<(index + 1)))
        index += 1
        continue
      }
      var reader = Reader(Array(trimmed.unicodeScalars))
      guard let keys = keyPath(&reader, until: "="), reader.take("=") else { throw Failure("line \(index + 1) isn't a setting Dew can read") }
      // The value: up to the end of the line where nothing is left open.
      var value = String(String.UnicodeScalarView(reader.scalars[reader.i...]))
      var state = ValueState()
      state.feed(value)
      while !state.closed {
        index += 1
        guard index < lines.count else { throw Failure("a value from line \(start + 1) isn't closed") }
        value += "\n" + lines[index]
        state.feed("\n" + lines[index])
      }
      result.append(Line(statement: .assignment(keys: keys, value: state.withoutComment(value)), lines: start..<(index + 1)))
      index += 1
    }
    return result
  }

  /// `a.b."c d"` up to `end`.
  static func keyPath(_ reader: inout Reader, until end: Unicode.Scalar) -> [String]? {
    var keys: [String] = []
    while true {
      while reader.take(" ") || reader.take("\t") {}
      if reader.i < reader.scalars.count, reader.scalars[reader.i] == "\"" || reader.scalars[reader.i] == "'" {
        guard let key = reader.string() else { return nil }
        keys.append(key)
      } else {
        var key = String.UnicodeScalarView()
        while reader.i < reader.scalars.count {
          let scalar = reader.scalars[reader.i]
          guard scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || scalar == "-" || scalar == "_" else { break }
          key.append(scalar)
          reader.i += 1
        }
        guard !key.isEmpty else { return nil }
        keys.append(String(key))
      }
      while reader.take(" ") || reader.take("\t") {}
      if reader.take(".") { continue }
      return reader.i < reader.scalars.count && reader.scalars[reader.i] == end ? keys : nil
    }
  }

  /// Whether a value read so far has anything open: brackets, braces, or a string.
  struct ValueState {
    var depth = 0
    var multiline: String?

    var closed: Bool { depth <= 0 && multiline == nil }

    mutating func feed(_ chunk: String) {
      var chars = Array(chunk)
      var i = 0
      var inComment = false
      while i < chars.count {
        let char = chars[i]
        if inComment {
          if char == "\n" { inComment = false }
          i += 1
          continue
        }
        if let quote = multiline {
          if String(chars[i..<min(i + 3, chars.count)]) == quote { multiline = nil; i += 3; continue }
          if quote == "\"\"\"", char == "\\" { i += 2; continue }
          i += 1
          continue
        }
        switch char {
        case "#": inComment = true
        case "[", "{": depth += 1
        case "]", "}": depth -= 1
        case "\"", "'":
          let triple = String(chars[i..<min(i + 3, chars.count)])
          if triple == "\"\"\"" || triple == "'''" { multiline = triple; i += 3; continue }
          i += 1
          while i < chars.count, chars[i] != char, chars[i] != "\n" { i += char == "\"" && chars[i] == "\\" ? 2 : 1 }
        default: break
        }
        i += 1
      }
      chars.removeAll()
    }

    /// A one-line value without its trailing `# comment`.
    func withoutComment(_ value: String) -> String {
      guard !value.contains("\n") else { return value }
      var quote: Character?
      var previous: Character?
      for (offset, char) in value.enumerated() {
        if let open = quote {
          if char == open && !(open == "\"" && previous == "\\") { quote = nil }
        } else if char == "\"" || char == "'" {
          quote = char
        } else if char == "#" {
          return String(value.prefix(offset)).trimmingCharacters(in: .whitespaces)
        }
        previous = char
      }
      return value.trimmingCharacters(in: .whitespaces)
    }
  }
}
