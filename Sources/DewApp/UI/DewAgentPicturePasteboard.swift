import AppKit
import DewCore
import UniformTypeIdentifiers

/// What a paste or a drop holds as pictures for Dew Agent's field, in the order tried: picture files (from
/// Finder, a photo app), files promised as pictures (a picture dragged out of an app that writes it when dropped), else
/// picture data (a page's or a screenshot's "Copy image", a picture dragged from Safari). Picture data beside a link (a
/// picture dragged from a page carries its address as text) is the picture; beside words or rich text (a document's
/// copy, which renders its words as a picture too) it stays words.
///
/// The main thread only looks at what's there (`sources`: the types and file addresses, no file or picture data read);
/// the files and the picture data are read, and promises received, in the background (`load`), and never more than the
/// field can take.
enum DewAgentPicturePasteboard {
  /// One picture to read.
  enum Source: Sendable {
    case file(URL)
    /// A file that isn't a picture: read as a PDF or as text, or refused with why.
    case document(URL)
    /// Item `index`'s data of `type` on the pasteboard `name`, while it still holds what it did (`changeCount`): an app
    /// may give it only when asked, and a big picture takes it a while.
    case data(name: String, changeCount: Int, index: Int, type: String)
    /// A promised picture file, being written to a folder of Dew's own.
    case promised(PromisedDrop)
  }

  /// A promised picture being written into its own folder under `$TMPDIR/dew-agent-drops/`: its file once it's there.
  /// Given up (`close`: read, failed, or not written within 20 s), its folder goes, and so does anything the source writes
  /// into it later: the person's picture never sits in the temporary folder.
  final class PromisedDrop: @unchecked Sendable {
    let folder: URL
    let stream: AsyncStream<URL?>
    private let lock = NSLock()
    private var closed = false

    init(folder: URL, stream: AsyncStream<URL?>) { self.folder = folder; self.stream = stream }

    var isClosed: Bool { lock.withLock { closed } }

    func close() {
      lock.withLock { closed = true }
      try? FileManager.default.removeItem(at: folder)
    }
  }

  private static var pictureTypes: [NSPasteboard.PasteboardType] { PictureTypes.pasteboard.map { NSPasteboard.PasteboardType($0) } }

  /// The types the field and its box take in a drop beside text: files, promised files, and the picture types.
  static var dragTypes: [NSPasteboard.PasteboardType] {
    [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) } + pictureTypes
  }

  private static func fileURLs(_ pasteboard: NSPasteboard) -> [URL] {
    (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
  }

  /// Files promised in a drag (a mail's attachment, a picture out of an app that writes it when dropped).
  private static func promises(_ pasteboard: NSPasteboard) -> [NSFilePromiseReceiver] {
    (pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver]) ?? []
  }

  /// Words beside the picture data: rich text, or text that isn't just a link (a page's picture carries its address).
  static func hasWords(_ pasteboard: NSPasteboard) -> Bool {
    if pasteboard.availableType(from: [.rtf, .rtfd, NSPasteboard.PasteboardType("com.apple.flat-rtfd")]) != nil { return true }
    guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return false }
    return !isLink(text)
  }

  /// One address and nothing else (`https://…`, `file://…`, `data:image/…`). A `data:` address (which can be megabytes)
  /// is known by its start, not parsed.
  static func isLink(_ text: String) -> Bool {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let start = text.prefix(16).lowercased()
    if start.hasPrefix("data:image/") { return true }
    guard text.count <= 8_192, !text.contains(where: \.isWhitespace), let url = URL(string: text), let scheme = url.scheme?.lowercased() else {
      return false
    }
    return ["http", "https", "file", "blob"].contains(scheme)
  }

  /// Whether it holds a picture the field would take, without reading any. A drag works it out once, when it comes in
  /// (`DropLook`).
  static func hasPictures(_ pasteboard: NSPasteboard) -> Bool {
    // Files of any kind: a picture is taken as one, any other as a file, or refused with why.
    if !fileURLs(pasteboard).isEmpty { return true }
    if !promises(pasteboard).isEmpty { return true }
    return pasteboard.availableType(from: pictureTypes) != nil && !hasWords(pasteboard)
  }

  /// A drag's answer to `hasPictures`, worked out when it comes in and kept for its moves (`draggingUpdated` comes with
  /// every move of the pointer).
  struct DropLook {
    private var sequence: Int?
    private var pictures = false

    mutating func hasPictures(_ sender: NSDraggingInfo, entering: Bool) -> Bool {
      if entering || sequence != sender.draggingSequenceNumber {
        sequence = sender.draggingSequenceNumber
        pictures = DewAgentPicturePasteboard.hasPictures(sender.draggingPasteboard)
      }
      return pictures
    }
  }

  /// The pictures and files it holds, at most `limit` and in order, without reading a file or any picture's data: a
  /// promise starts being received at once (the source writes it while the drop is handled). `more`: it held more than
  /// `limit`.
  static func sources(_ pasteboard: NSPasteboard, limit: Int) -> (sources: [Source], more: Bool) {
    let files = fileURLs(pasteboard)
    if !files.isEmpty {
      return (files.prefix(limit).map { PictureTypes.isPictureFile($0) ? Source.file($0) : Source.document($0) }, files.count > limit)
    }
    let promised = promises(pasteboard)
    if !promised.isEmpty {
      return (promised.prefix(limit).map { Source.promised(receive($0)) }, promised.count > limit)
    }
    guard !hasWords(pasteboard) else { return ([], false) }
    var found: [Source] = []
    var count = 0
    for (index, item) in (pasteboard.pasteboardItems ?? []).enumerated() {
      guard let type = item.availableType(from: pictureTypes) else { continue }
      count += 1
      if found.count < limit {
        found.append(.data(name: pasteboard.name.rawValue, changeCount: pasteboard.changeCount, index: index, type: type.rawValue))
      }
    }
    return (found, count > limit)
  }

  /// The promised file written into a new folder of Dew's own (under the temporary folder), on a queue of its own.
  private static func receive(_ receiver: NSFilePromiseReceiver) -> PromisedDrop {
    let (stream, continuation) = AsyncStream<URL?>.makeStream()
    let folder = dropsFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let drop = PromisedDrop(folder: folder, stream: stream)
    let queue = OperationQueue()
    queue.qualityOfService = .userInitiated
    receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { url, error in
      // Given up already (a timeout): what came late goes too.
      if drop.isClosed {
        try? FileManager.default.removeItem(at: folder)
        return
      }
      // The first file of a promise is its picture: once finished, the stream takes no more.
      continuation.yield(error == nil ? url : nil)
      continuation.finish()
    }
    return drop
  }

  /// How the pictures came, for a test's log: "file", "promise" or "data", in order. Kept only in a test run.
  @MainActor static var lastKinds: [String] = []

  /// The folder promised pictures are written into (`PromisedDrop`).
  static var dropsFolder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("dew-agent-drops", isDirectory: true) }

  /// After a launch, in the background: the folders a quit left in the middle of a wait go (those made before `launched`;
  /// a drop since then keeps its own).
  static func clearLeftDrops(before launched: Date) {
    let manager = FileManager.default
    guard let folders = try? manager.contentsOfDirectory(at: dropsFolder, includingPropertiesForKeys: [.creationDateKey]) else { return }
    for folder in folders {
      let made = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
      if made < launched { try? manager.removeItem(at: folder) }
    }
  }

  static func firstURL(_ stream: AsyncStream<URL?>, within seconds: Double) async -> URL? {
    await withTaskGroup(of: URL?.self) { group in
      group.addTask {
        for await url in stream { return url }
        return nil
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(seconds))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }
}
