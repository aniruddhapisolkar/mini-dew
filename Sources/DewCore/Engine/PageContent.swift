import Foundation

/// `BrowserHandle.pageContent`'s answer: the serialized `optimization_guide.proto.AnnotatedPageContent`.
public struct PageContentReply: Sendable {
  public var proto: Data
  /// The engine's own time, and the whole call's.
  public var engineMilliseconds: Double
  public var milliseconds: Double

  public init(proto: Data, engineMilliseconds: Double, milliseconds: Double) {
    self.proto = proto; self.engineMilliseconds = engineMilliseconds; self.milliseconds = milliseconds
  }
}

/// The parts of Chromium's Annotated Page Content (`components/optimization_guide/proto/features/common_quality_data.proto`)
/// that `dew snapshot` reads, decoded from the wire format by hand: field numbers are the proto's, which Chromium keeps
/// (a field that goes is `reserved`), so a newer engine's extra fields are skipped, not misread.
public struct AnnotatedPage: Equatable, Sendable {
  public struct Rect: Equatable, Sendable {
    public var x = 0, y = 0, width = 0, height = 0
    public init(x: Int = 0, y: Int = 0, width: Int = 0, height: Int = 0) { self.x = x; self.y = y; self.width = width; self.height = height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
  }

  public struct Frame: Equatable, Sendable {
    public var origin = ""
    public var opaqueOrigin = false
    public var url = ""
    public var focusedNode: Int?
    public init() {}
  }

  public struct Control: Equatable, Sendable {
    public struct Option: Equatable, Sendable {
      public var text = ""
      public var selected = false
    }
    public var name = ""
    /// Nil when Chromium left it out (a password, a one-time code) or the control has none.
    public var value: String?
    /// `FormControlType`.
    public var type = 0
    public var options: [Option] = []
    public var placeholder = ""
    public var checked = false
    public var required = false
    public var readOnly = false
    public init() {}
  }

  /// `ContentAttributeType`.
  public enum Kind: Int, Sendable {
    case unknown = 0, root = 1, container = 2, iframe = 3, paragraph = 4, heading = 5, orderedList = 6, unorderedList = 7, form = 8
    case image = 9, table = 10, tableCell = 11, text = 20, tableRow = 21, anchor = 22, listItem = 23, formControl = 24, svgRoot = 25
    case canvas = 26, video = 27, modalDialog = 28, modelessDialog = 29
  }

  public struct Node: Equatable, Sendable {
    public var kind: Kind = .unknown
    /// Blink's DOM node id (DevTools' `backendNodeId`), when Chromium gave one.
    public var domNode: Int?
    public var outerBox: Rect?
    /// What of it is in the viewport (actionable only); nil when nothing is.
    public var visibleBox: Rect?
    /// `CssPosition`: 3 fixed, 4 sticky.
    public var position = 0
    /// Present when it takes input (actionable only).
    public var interactive = false
    public var disabled = false
    /// `ClickabilityReason`s.
    public var clickable: [Int] = []
    /// `AnnotatedRole`s: landmarks, and 13 for content hidden until found.
    public var roles: [Int] = []
    /// `aria-label` / `aria-labelledby` (actionable only).
    public var label: String?
    /// A `<label>`: the node of the control it names.
    public var labelFor: Int?
    /// `AXRole` from its `role` attribute.
    public var ariaRole: Int?
    /// `RedactionDecision`.
    public var redaction = 0
    public var text: String?
    /// `TextSize`: 0 XS … 4 XL.
    public var textSize = 2
    public var url: String?
    public var caption: String?
    public var control: Control?
    /// An iframe: its document, or why Chromium left it out.
    public var frame: Frame?
    public var frameLeftOut: Int?
    public var children: [Node] = []
    public init() {}
  }

  public var root: Node?
  public var mainFrame = Frame()

  public init() {}

  public struct Malformed: Error, CustomStringConvertible {
    public var description: String { "the engine's page content couldn't be read" }
  }

  public init(proto: Data) throws {
    var page = AnnotatedPage()
    try proto.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      var reader = WireReader(raw)
      while let (field, wire) = try reader.tag() {
        switch (field, wire) {
        case (2, 2): page.root = try Self.node(reader.message(), depth: 0)
        case (3, 2): page.mainFrame = try Self.frame(reader.message())
        default: try reader.skip(wire)
        }
      }
    }
    self = page
  }

  /// Deeper than Blink builds a page (its DOM stops at 512 levels): not a page, and not worth the stack.
  static let maxDepth = 1024

  static func node(_ message: WireReader, depth: Int) throws -> Node {
    guard depth < maxDepth else { throw Malformed() }
    var reader = message, out = Node()
    while let (field, wire) = try reader.tag() {
      switch (field, wire) {
      case (1, 2): out.children.append(try node(reader.message(), depth: depth + 1))
      case (2, 2): try attributes(reader.message(), into: &out)
      default: try reader.skip(wire)
      }
    }
    return out
  }

  static func attributes(_ message: WireReader, into node: inout Node) throws {
    var reader = message
    while let (field, wire) = try reader.tag() {
      switch (field, wire) {
      case (2, 0): node.domNode = try reader.int32()
      case (3, 0): node.kind = Kind(rawValue: try reader.int32()) ?? .unknown
      case (4, 2):
        var geometry = try reader.message()
        while let (f, w) = try geometry.tag() {
          switch (f, w) {
          case (1, 2): node.outerBox = try rect(geometry.message())
          case (2, 2): node.visibleBox = try rect(geometry.message())
          case (8, 0): node.position = try geometry.int32()
          default: try geometry.skip(w)
          }
        }
      case (9, 2):
        var iframe = try reader.message()
        while let (f, w) = try iframe.tag() {
          switch (f, w) {
          case (3, 2): node.frame = try frame(iframe.message())
          case (4, 2):
            var redacted = try iframe.message()
            node.frameLeftOut = 0
            while let (rf, rw) = try redacted.tag() {
              if rf == 1, rw == 0 { node.frameLeftOut = try redacted.int32() } else { try redacted.skip(rw) }
            }
          default: try iframe.skip(w)
          }
        }
      case (10, 2):
        var text = try reader.message()
        while let (f, w) = try text.tag() {
          switch (f, w) {
          case (1, 2): node.text = try text.string()
          case (3, 2):
            var style = try text.message()
            while let (sf, sw) = try style.tag() {
              if sf == 1, sw == 0 { node.textSize = try style.int32() } else { try style.skip(sw) }
            }
          default: try text.skip(w)
          }
        }
      case (11, 2):
        let image = try strings(reader.message())
        node.caption = image[2]
        node.url = image[5]
      case (14, 2): node.url = try strings(reader.message())[1]
      case (15, _): node.roles += try reader.enums(wire)
      case (16, 2): node.label = try reader.string()
      case (20, 2): node.control = try control(reader.message())
      case (21, 2):
        node.interactive = true
        var info = try reader.message()
        while let (f, w) = try info.tag() {
          switch (f, w) {
          case (15, _): node.clickable += try info.enums(w)
          case (16, 0): node.disabled = try info.bool()
          default: try info.skip(w)
          }
        }
      case (25, 0): node.labelFor = try reader.int32()
      case (26, 0): node.ariaRole = try reader.int32()
      case (29, 0): node.redaction = try reader.int32()
      default: try reader.skip(wire)
      }
    }
  }

  static func control(_ message: WireReader) throws -> Control {
    var reader = message, control = Control()
    while let (field, wire) = try reader.tag() {
      switch (field, wire) {
      case (1, 2): control.name = try reader.string()
      case (2, 2): control.value = try reader.string()
      case (3, 0): control.type = try reader.int32()
      case (4, 2):
        var option = try reader.message(), entry = Control.Option()
        while let (f, w) = try option.tag() {
          switch (f, w) {
          case (2, 2): entry.text = try option.string()
          case (3, 0): entry.selected = try option.bool()
          default: try option.skip(w)
          }
        }
        control.options.append(entry)
      case (5, 2): control.placeholder = try reader.string()
      case (6, 0): control.checked = try reader.bool()
      case (7, 0): control.required = try reader.bool()
      case (11, 0): control.readOnly = try reader.bool()
      default: try reader.skip(wire)
      }
    }
    return control
  }

  static func frame(_ message: WireReader) throws -> Frame {
    var reader = message, frame = Frame()
    while let (field, wire) = try reader.tag() {
      switch (field, wire) {
      case (1, 2):
        var origin = try reader.message()
        while let (f, w) = try origin.tag() {
          switch (f, w) {
          case (1, 0): frame.opaqueOrigin = try origin.bool()
          case (2, 2): frame.origin = try origin.string()
          default: try origin.skip(w)
          }
        }
      case (2, 2):
        var info = try reader.message()
        while let (f, w) = try info.tag() {
          if f == 2, w == 0 { frame.focusedNode = try info.int32() } else { try info.skip(w) }
        }
      case (4, 2): frame.url = try reader.string()
      default: try reader.skip(wire)
      }
    }
    return frame
  }

  static func rect(_ message: WireReader) throws -> Rect {
    var reader = message, rect = Rect()
    while let (field, wire) = try reader.tag() {
      switch (field, wire) {
      case (1, 0): rect.x = try reader.int32()
      case (2, 0): rect.y = try reader.int32()
      case (3, 0): rect.width = try reader.int32()
      case (4, 0): rect.height = try reader.int32()
      default: try reader.skip(wire)
      }
    }
    return rect
  }

  /// A message's string fields by number (the small messages that are nothing else).
  static func strings(_ message: WireReader) throws -> [Int: String] {
    var reader = message, out: [Int: String] = [:]
    while let (field, wire) = try reader.tag() {
      if wire == 2 { out[field] = try reader.string() } else { try reader.skip(wire) }
    }
    return out
  }
}

/// Protocol Buffers' wire format, read in place.
struct WireReader {
  private let base: UnsafeRawPointer?
  private var at: Int
  private let end: Int

  init(_ buffer: UnsafeRawBufferPointer) {
    base = buffer.baseAddress; at = 0; end = buffer.count
  }

  private init(base: UnsafeRawPointer?, at: Int, end: Int) { self.base = base; self.at = at; self.end = end }

  /// The next field's number and wire type; nil at the end.
  mutating func tag() throws -> (Int, Int)? {
    guard at < end else { return nil }
    let key = try varint()
    guard key >> 3 > 0 else { throw AnnotatedPage.Malformed() }
    return (Int(key >> 3), Int(key & 7))
  }

  mutating func varint() throws -> UInt64 {
    var value: UInt64 = 0, shift: UInt64 = 0
    while true {
      guard at < end, shift < 64, let base else { throw AnnotatedPage.Malformed() }
      let byte = base.load(fromByteOffset: at, as: UInt8.self)
      at += 1
      value |= UInt64(byte & 0x7f) << shift
      if byte & 0x80 == 0 { return value }
      shift += 7
    }
  }

  /// int32 and enums: negative ones are ten bytes, two's complement.
  mutating func int32() throws -> Int { Int(Int32(truncatingIfNeeded: try varint())) }

  mutating func bool() throws -> Bool { try varint() != 0 }

  mutating func bytes() throws -> UnsafeRawBufferPointer {
    let length = try varint()
    guard length <= UInt64(end - at), let base else { throw AnnotatedPage.Malformed() }
    let slice = UnsafeRawBufferPointer(start: base + at, count: Int(length))
    at += Int(length)
    return slice
  }

  mutating func message() throws -> WireReader {
    let length = try varint()
    guard length <= UInt64(end - at) else { throw AnnotatedPage.Malformed() }
    let inner = WireReader(base: base, at: at, end: at + Int(length))
    at += Int(length)
    return inner
  }

  mutating func string() throws -> String { String(decoding: try bytes(), as: UTF8.self) }

  /// A repeated enum: packed (one length-delimited run) or one value per field.
  mutating func enums(_ wire: Int) throws -> [Int] {
    if wire == 0 { return [try int32()] }
    guard wire == 2 else { try skip(wire); return [] }
    var packed = try message(), out: [Int] = []
    while packed.at < packed.end { out.append(try packed.int32()) }
    return out
  }

  mutating func skip(_ wire: Int) throws {
    switch wire {
    case 0: _ = try varint()
    case 1: try advance(8)
    case 2: _ = try bytes()
    case 5: try advance(4)
    default: throw AnnotatedPage.Malformed()
    }
  }

  private mutating func advance(_ count: Int) throws {
    guard end - at >= count else { throw AnnotatedPage.Malformed() }
    at += count
  }
}
