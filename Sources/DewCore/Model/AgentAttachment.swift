import Foundation

/// A picture or file the person sent with a message in an outside agent's thread in the hub: what the agent is given,
/// Dew's copy of it (`path`, in the thread's folder under `root`), and what the thread shows of it (its
/// name, kind, size and thumbnail). Kept with the reply (`AgentThreadEvent.attachments`) on this Mac only: another Mac
/// sees the reply's words.
public struct AgentAttachment: Codable, Equatable, Sendable, Identifiable {
  public enum Kind: String, Codable, Sendable {
    /// A picture, as the field made it ready (a JPEG at most `DewMCPServer.imageMaxSide` on its long side).
    case picture
    case pdf
    /// A file read as text: plain text, Markdown, CSV, JSON, code; RTF and Word, whose text is beside them (`textPath`).
    case text
  }

  public var id: UUID
  /// Its name as the person attached it ("report.pdf"; "Picture 1" for a pasted picture).
  public var name: String
  public var kind: Kind
  /// The chip's word for it: "Picture", "PDF", "CSV", "Word".
  public var label: String
  /// Its type: "image/jpeg", "application/pdf", "text/csv"…
  public var mediaType: String
  public var bytes: Int
  public var pages: Int?
  /// A text file's lines (a table's rows).
  public var lines: Int?
  /// Dew's copy, which the agent reads (full path). Kept relative to the copies' folder (`root`), so a data folder that
  /// moves still finds its replies' copies.
  public var path: String {
    get { Self.absolute(storedPath) }
    set { storedPath = newValue }
  }
  /// Its text beside it (full path), for a file an agent may not read itself: a PDF's (PDFKit's), an RTF's or a Word
  /// file's. Nil for a scanned PDF (no text) and any other kind.
  public var textPath: String? {
    get { storedTextPath.map(Self.absolute) }
    set { storedTextPath = newValue }
  }
  private var storedPath: String
  private var storedTextPath: String?
  /// What the thread shows of it: a picture's or a PDF's first page, a small JPEG.
  public var thumbnail: Data?
  /// A file's kind as Dew Agent's field read it (its kind's raw value): its symbol in the thread. Nil for a
  /// picture.
  public var fileKindName: String?

  public init(id: UUID = UUID(), name: String, kind: Kind, label: String, mediaType: String, bytes: Int, pages: Int? = nil,
              lines: Int? = nil, path: String, textPath: String? = nil, thumbnail: Data? = nil, fileKindName: String? = nil) {
    self.id = id; self.name = name; self.kind = kind; self.label = label; self.mediaType = mediaType; self.bytes = bytes
    self.pages = pages; self.lines = lines; self.storedPath = path; self.storedTextPath = textPath; self.thumbnail = thumbnail
    self.fileKindName = fileKindName
  }

  public var url: URL { URL(fileURLWithPath: path) }

  // MARK: Kept relative to the copies' folder

  /// The copies' folder, set once at launch; nil in tests (paths are kept as given).
  public static var root: String? {
    get { rootBox.lock.withLock { rootBox.value } }
    set { rootBox.lock.withLock { rootBox.value = newValue.map { $0.hasSuffix("/") ? $0 : $0 + "/" } } }
  }
  private final class RootBox: @unchecked Sendable {
    let lock = NSLock()
    var value: String?
  }
  private static let rootBox = RootBox()

  /// A path as it's kept: relative to `root` when it's in it.
  static func relative(_ path: String) -> String {
    guard let root, path.hasPrefix(root) else { return path }
    return String(path.dropFirst(root.count))
  }

  /// A kept path as a full one: a relative one is in `root`.
  static func absolute(_ path: String) -> String {
    guard !path.hasPrefix("/"), let root else { return path }
    return root + path
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, kind, label, mediaType, bytes, pages, lines, path, textPath, thumbnail, fileKind
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    kind = try c.decode(Kind.self, forKey: .kind)
    label = try c.decode(String.self, forKey: .label)
    mediaType = try c.decode(String.self, forKey: .mediaType)
    bytes = try c.decode(Int.self, forKey: .bytes)
    pages = try c.decodeIfPresent(Int.self, forKey: .pages)
    lines = try c.decodeIfPresent(Int.self, forKey: .lines)
    storedPath = try c.decode(String.self, forKey: .path)
    storedTextPath = try c.decodeIfPresent(String.self, forKey: .textPath)
    thumbnail = try c.decodeIfPresent(Data.self, forKey: .thumbnail)
    fileKindName = try? c.decodeIfPresent(String.self, forKey: .fileKind)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(kind, forKey: .kind)
    try c.encode(label, forKey: .label)
    try c.encode(mediaType, forKey: .mediaType)
    try c.encode(bytes, forKey: .bytes)
    try c.encodeIfPresent(pages, forKey: .pages)
    try c.encodeIfPresent(lines, forKey: .lines)
    try c.encode(Self.relative(storedPath), forKey: .path)
    try c.encodeIfPresent(storedTextPath.map(Self.relative), forKey: .textPath)
    try c.encodeIfPresent(thumbnail, forKey: .thumbnail)
    try c.encodeIfPresent(fileKindName, forKey: .fileKind)
  }
}
