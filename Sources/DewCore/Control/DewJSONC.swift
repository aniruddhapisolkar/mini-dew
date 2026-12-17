import Foundation

/// Edits one entry of an agent's JSON settings file (`dew connect`) and leaves every other byte as it
/// was: other servers, other settings, the file's own indentation, and the comments and trailing commas of JSONC (VS
/// Code's, Gemini CLI's and OpenCode's settings take them). Only `{ "<section>": { "<key>": … } }` is ever touched.
public struct DewJSONC {
  public struct Failure: Error, Equatable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
    init(_ message: String) { self.message = message }
  }

  final class Node {
    enum Kind { case object, array, scalar }
    let kind: Kind
    let start: Int
    var end = 0
    var members: [Member] = []
    init(_ kind: Kind, start: Int) {
      self.kind = kind
      self.start = start
    }
  }

  struct Member {
    var key: String
    var keyStart: Int
    var value: Node
    /// The comma after the value, when there's one.
    var comma: Int?
  }

  public let bytes: [UInt8]
  let root: Node
  /// The file started with a byte order mark, which goes back on what's written.
  let bom: Bool

  /// An empty or missing file reads as `{}`.
  public init(_ data: Data) throws {
    var bytes = [UInt8](data)
    bom = bytes.starts(with: [0xEF, 0xBB, 0xBF])
    if bom { bytes.removeFirst(3) }
    if bytes.allSatisfy({ Self.isSpace($0) }) { bytes = Array("{}\n".utf8) }
    self.bytes = bytes
    var parser = Parser(bytes: bytes)
    root = try parser.document()
    guard root.kind == .object else { throw Failure("the settings aren't a JSON object") }
  }

  // MARK: Reading

  /// `section.key`'s value, as plain JSON (comments and trailing commas taken out); nil when there's none.
  public func value(_ section: String, _ key: String) throws -> Any? {
    guard let object = try object(section) else { return nil }
    guard let member = try member(key, in: object) else { return nil }
    return try JSONSerialization.jsonObject(with: Self.strict(bytes[member.value.start..<member.value.end]), options: [.fragmentsAllowed])
  }

  /// `section` is there but isn't an object: nothing can go in it.
  func object(_ section: String) throws -> Node? {
    guard let member = try member(section, in: root) else { return nil }
    guard member.value.kind == .object else { throw Failure("\"\(section)\" isn't an object") }
    return member.value
  }

  func member(_ key: String, in object: Node) throws -> Member? {
    let found = object.members.filter { $0.key == key }
    if found.count > 1 { throw Failure("\"\(key)\" is in the settings twice; remove one first") }
    return found.first
  }

  // MARK: Editing

  /// The file with `section.key` set to `value` (an object written as `DewJSONC.Ordered`), the section made if it isn't
  /// there.
  public func setting(_ section: String, _ key: String, to value: Ordered) throws -> Data {
    let unit = indentUnit()
    if let object = try object(section) {
      if let existing = try member(key, in: object) {
        let indent = lineIndent(at: existing.keyStart)
        return splice(existing.value.start..<existing.value.end, with: value.rendered(indent: indent, unit: unit))
      }
      return insert(key, value, into: object, unit: unit)
    }
    return insert(section, .object([(key, value)]), into: root, unit: unit)
  }

  /// The file without `section.key` (the same file when it isn't there).
  public func removing(_ section: String, _ key: String) throws -> Data {
    guard let object = try object(section), let member = try member(key, in: object) else { return Data((bom ? [0xEF, 0xBB, 0xBF] : []) + bytes) }
    let members = object.members
    let index = members.firstIndex { $0.keyStart == member.keyStart }!
    if let comma = member.comma {
      // The member, its comma, and its line when it has one of its own.
      var start = member.keyStart
      while start > 0, bytes[start - 1] == 0x20 || bytes[start - 1] == 0x09 { start -= 1 }
      var end = comma + 1
      if start == 0 || bytes[start - 1] == 0x0A {
        while end < bytes.count, bytes[end] == 0x20 || bytes[end] == 0x09 { end += 1 }
        if end < bytes.count, bytes[end] == 0x0A { end += 1 }
      } else {
        start = member.keyStart
      }
      return splice(start..<end, with: "")
    }
    if index > 0, let previousComma = members[index - 1].comma {
      return splice(previousComma..<member.value.end, with: "")
    }
    // The only member.
    return splice((object.start + 1)..<(object.end - 1), with: "")
  }

  private func insert(_ key: String, _ value: Ordered, into object: Node, unit: String) -> Data {
    let entry = { (indent: String) in "\(Ordered.quoted(key)): \(value.rendered(indent: indent, unit: unit))" }
    if let last = object.members.last {
      let indent = lineIndent(at: last.keyStart)
      // After a trailing comma, with one of its own: taking it out again leaves the file as it was.
      if let comma = last.comma { return splice((comma + 1)..<(comma + 1), with: "\n\(indent)\(entry(indent)),") }
      return splice(last.value.end..<last.value.end, with: ",\n\(indent)\(entry(indent))")
    }
    let outer = lineIndent(at: object.start), inner = outer + unit
    let inside = (object.start + 1)..<(object.end - 1)
    // `{}` or `{ }`; anything else inside (a comment) stays.
    if bytes[inside].allSatisfy({ Self.isSpace($0) }) {
      return splice(inside, with: "\n\(inner)\(entry(inner))\n\(outer)")
    }
    return splice((object.start + 1)..<(object.start + 1), with: "\n\(inner)\(entry(inner)),")
  }

  private func splice(_ range: Range<Int>, with text: String) -> Data {
    var result = bytes
    result.replaceSubrange(range, with: Array(text.utf8))
    return Data((bom ? [0xEF, 0xBB, 0xBF] : []) + result)
  }

  /// The spaces or tabs `position`'s line starts with.
  private func lineIndent(at position: Int) -> String {
    var start = position
    while start > 0, bytes[start - 1] != 0x0A { start -= 1 }
    var end = start
    while end < bytes.count, bytes[end] == 0x20 || bytes[end] == 0x09 { end += 1 }
    return String(decoding: bytes[start..<end], as: UTF8.self)
  }

  /// The file's own: its first top-level member's indent, else two spaces.
  private func indentUnit() -> String {
    guard let first = root.members.first else { return "  " }
    let indent = lineIndent(at: first.keyStart)
    return indent.isEmpty || lineIndent(at: root.start) == indent ? "  " : indent
  }

  static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }

  /// JSONC as plain JSON: comments and trailing commas out, strings untouched.
  static func strict<C: Collection>(_ source: C) -> Data where C.Element == UInt8 {
    let input = Array(source)
    var output: [UInt8] = []
    output.reserveCapacity(input.count)
    var i = 0
    while i < input.count {
      let byte = input[i]
      if byte == 0x22 {
        let start = i
        i += 1
        while i < input.count, input[i] != 0x22 { i += input[i] == 0x5C ? 2 : 1 }
        i = min(i + 1, input.count)
        output += input[start..<i]
        continue
      }
      if byte == 0x2F, i + 1 < input.count, input[i + 1] == 0x2F {
        while i < input.count, input[i] != 0x0A { i += 1 }
        continue
      }
      if byte == 0x2F, i + 1 < input.count, input[i + 1] == 0x2A {
        i += 2
        while i + 1 < input.count, !(input[i] == 0x2A && input[i + 1] == 0x2F) { i += 1 }
        i += 2
        continue
      }
      if byte == 0x2C {
        // A comma with only space and comments before the closing bracket goes.
        var j = i + 1
        while j < input.count {
          if isSpace(input[j]) { j += 1; continue }
          if input[j] == 0x2F, j + 1 < input.count, input[j + 1] == 0x2F {
            while j < input.count, input[j] != 0x0A { j += 1 }
            continue
          }
          if input[j] == 0x2F, j + 1 < input.count, input[j + 1] == 0x2A {
            j += 2
            while j + 1 < input.count, !(input[j] == 0x2A && input[j + 1] == 0x2F) { j += 1 }
            j += 2
            continue
          }
          break
        }
        if j < input.count, input[j] == 0x7D || input[j] == 0x5D { i += 1; continue }
      }
      output.append(byte)
      i += 1
    }
    return Data(output)
  }

  // MARK: Values written

  /// A JSON value whose keys keep their order when written.
  public indirect enum Ordered {
    case string(String)
    case strings([String])
    case bool(Bool)
    case int(Int)
    case object([(String, Ordered)])
    /// Anything `JSONSerialization` read (a setting the person added), written on one line.
    case json(Any)

    /// As `JSONSerialization` reads it.
    public var plain: Any {
      switch self {
      case .string(let text): return text
      case .strings(let list): return list
      case .bool(let flag): return flag
      case .int(let number): return number
      case .object(let pairs): return Dictionary(pairs.map { ($0.0, $0.1.plain) }, uniquingKeysWith: { $1 })
      case .json(let value): return value
      }
    }

    func rendered(indent: String, unit: String) -> String {
      switch self {
      case .string(let text): return Self.quoted(text)
      case .strings(let list): return "[" + list.map(Self.quoted).joined(separator: ", ") + "]"
      case .bool(let flag): return flag ? "true" : "false"
      case .int(let number): return String(number)
      case .object(let pairs):
        guard !pairs.isEmpty else { return "{}" }
        let inner = indent + unit
        return "{\n" + pairs.map { "\(inner)\(Self.quoted($0.0)): \($0.1.rendered(indent: inner, unit: unit))" }.joined(separator: ",\n") + "\n\(indent)}"
      case .json(let value):
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes, .sortedKeys])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "null"
      }
    }

    static func quoted(_ text: String) -> String {
      let data = try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])
      let array = data.map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
      return String(array.dropFirst().dropLast())
    }
  }

  // MARK: Parsing

  struct Parser {
    let bytes: [UInt8]
    var i = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    mutating func document() throws -> Node {
      skip()
      let node = try value()
      skip()
      guard i == bytes.count else { throw failure("more after the settings' closing brace") }
      return node
    }

    func failure(_ what: String) -> Failure {
      let line = bytes[..<min(i, bytes.count)].reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
      return Failure("not valid JSON at line \(line): \(what)")
    }

    /// Spaces and comments.
    mutating func skip() {
      while i < bytes.count {
        if isSpace(bytes[i]) { i += 1; continue }
        if bytes[i] == 0x2F, i + 1 < bytes.count, bytes[i + 1] == 0x2F {
          while i < bytes.count, bytes[i] != 0x0A { i += 1 }
          continue
        }
        if bytes[i] == 0x2F, i + 1 < bytes.count, bytes[i + 1] == 0x2A {
          i += 2
          while i + 1 < bytes.count, !(bytes[i] == 0x2A && bytes[i + 1] == 0x2F) { i += 1 }
          i = min(i + 2, bytes.count)
          continue
        }
        return
      }
    }

    mutating func value() throws -> Node {
      guard i < bytes.count else { throw failure("it ends early") }
      switch bytes[i] {
      case 0x7B: return try object()
      case 0x5B: return try array()
      case 0x22:
        let node = Node(.scalar, start: i)
        _ = try string()
        node.end = i
        return node
      default:
        let node = Node(.scalar, start: i)
        while i < bytes.count, !isSpace(bytes[i]), ![0x2C, 0x7D, 0x5D, 0x2F].contains(bytes[i]) { i += 1 }
        guard i > node.start else { throw failure("a value is missing") }
        node.end = i
        return node
      }
    }

    mutating func object() throws -> Node {
      let node = Node(.object, start: i)
      i += 1
      skip()
      while i < bytes.count, bytes[i] != 0x7D {
        guard bytes[i] == 0x22 else { throw failure("a name in quotes was expected") }
        let keyStart = i
        let key = try string()
        skip()
        guard i < bytes.count, bytes[i] == 0x3A else { throw failure("a colon was expected") }
        i += 1
        skip()
        var member = Member(key: key, keyStart: keyStart, value: try value(), comma: nil)
        skip()
        if i < bytes.count, bytes[i] == 0x2C {
          member.comma = i
          i += 1
          skip()
        } else if i < bytes.count, bytes[i] != 0x7D {
          throw failure("a comma was expected")
        }
        node.members.append(member)
      }
      guard i < bytes.count else { throw failure("a closing brace is missing") }
      i += 1
      node.end = i
      return node
    }

    mutating func array() throws -> Node {
      let node = Node(.array, start: i)
      i += 1
      skip()
      while i < bytes.count, bytes[i] != 0x5D {
        _ = try value()
        skip()
        if i < bytes.count, bytes[i] == 0x2C {
          i += 1
          skip()
        } else if i < bytes.count, bytes[i] != 0x5D {
          throw failure("a comma was expected")
        }
      }
      guard i < bytes.count else { throw failure("a closing bracket is missing") }
      i += 1
      node.end = i
      return node
    }

    mutating func string() throws -> String {
      let start = i
      i += 1
      while i < bytes.count, bytes[i] != 0x22 { i += bytes[i] == 0x5C ? 2 : 1 }
      guard i < bytes.count else { throw failure("a string isn't closed") }
      i += 1
      let literal = Data(bytes[start..<i])
      guard let text = try? JSONSerialization.jsonObject(with: literal, options: [.fragmentsAllowed]) as? String else {
        throw failure("a string can't be read")
      }
      return text
    }
  }
}
