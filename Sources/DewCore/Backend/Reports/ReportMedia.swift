import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The person's own screenshots and recordings on a report or a reply: each made ready on the Mac before the sheet
/// shows it (`DewReportMediaPrep.prepare`). A cleaned copy in Dew's own folder is what goes, never the person's file:
/// pictures lose their location, camera and maker data, and recordings their location and personal fields, without
/// being re-encoded. The server takes them through upload URLs
/// (`POST /v1/tickets/uploads`), checked by size and SHA-256.
public enum DewReportMediaKind: String, Codable, Sendable {
  case picture, recording
}

/// One picture or recording, ready to go.
public struct DewReportMedia: Equatable, Sendable, Identifiable {
  public let id: UUID
  public let kind: DewReportMediaKind
  /// Its name as it goes (the person's file's, with another extension when it was written as another type).
  public let name: String
  /// `image/png`, `video/quicktime`: what the upload is stored and served with.
  public let contentType: String
  /// The cleaned copy that goes.
  public let file: URL
  public let bytes: Int
  /// Lowercase hex.
  public let sha256: String
  /// A recording's length in seconds.
  public let duration: Double?
  /// A JPEG at most `DewReportMediaPrep.thumbnailSide` on its longer side: the picture, or a recording's first frame.
  public let thumbnail: Data?

  public init(id: UUID = UUID(), kind: DewReportMediaKind, name: String, contentType: String, file: URL, bytes: Int, sha256: String,
              duration: Double? = nil, thumbnail: Data? = nil) {
    self.id = id; self.kind = kind; self.name = name; self.contentType = contentType; self.file = file; self.bytes = bytes
    // One tuple: `self.duration = duration` reads to lint's animation-length rule as a Core Animation length.
    (self.sha256, self.duration, self.thumbnail) = (sha256, duration, thumbnail)
  }

  /// Under its name on the chip: "0:42 · 48 MB", "3.1 MB".
  public var detail: String {
    let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    guard let duration else { return size }
    return "\(Self.length(duration)) · \(size)"
  }

  /// "0:42", "12:05", "1:02:05".
  public static func length(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    let (h, m, s) = (total / 3600, total % 3600 / 60, total % 60)
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
  }

  /// To VoiceOver: "Picture, Screenshot.png, 3.1 MB".
  public var spoken: String { "\(kind == .picture ? "Picture" : "Recording"), \(name), \(detail)" }
}

/// What a report or reply carries of them: the server's `LIMITS` (picture, recording, mediaCount, media).
public enum DewReportMediaLimits {
  public static let picture = 20 * 1024 * 1024
  public static let recording = 100 * 1024 * 1024
  public static let count = 5
  public static let together = 200 * 1024 * 1024

  public static func each(_ kind: DewReportMediaKind) -> Int { kind == .picture ? picture : recording }

  /// Why `adding` can't join `waiting`, or nil.
  public static func refusal(adding: DewReportMedia, to waiting: [DewReportMedia]) -> DewReportMediaRefusal? {
    if waiting.count >= count { return .tooMany }
    if waiting.reduce(0, { $0 + $1.bytes }) + adding.bytes > together { return .tooMuchTogether }
    return nil
  }
}

/// Why one wasn't taken, in words for the line under the chips.
public enum DewReportMediaRefusal: Error, Equatable, Sendable {
  case notMedia(String)
  case tooLarge(String, DewReportMediaKind)
  case unreadable(String)
  case tooMany
  case tooMuchTogether

  public var message: String {
    switch self {
    case .notMedia(let name): "\(name) isn't a picture or a video. Add a screenshot or a screen recording instead."
    case .tooLarge(let name, .picture): "\(name) is over 20 MB. Save a smaller copy (Preview › Tools › Adjust Size) and add that."
    case .tooLarge(let name, .recording): "\(name) is over 100 MB. Trim it in QuickTime (Edit › Trim) and add it again."
    case .unreadable(let name): "Dew couldn't read \(name). Open it in Preview or QuickTime, save a copy, and add that."
    case .tooMany: "That's more than \(DewReportMediaLimits.count) pictures and recordings. Send the rest in another answer."
    case .tooMuchTogether: "The pictures and recordings are over 200 MB together. Send some in another answer."
    }
  }
}

public enum DewReportMediaPrep {
  public static let thumbnailSide = 240

  /// Where the cleaned copies are written: a folder of Dew's own under the temporary folder, emptied when the sheet or
  /// the thread that made them closes (`removeFolder`).
  public static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Dew report media", isDirectory: true) }

  public static func newFolder() -> URL {
    let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  public static func removeFolder(_ folder: URL) { try? FileManager.default.removeItem(at: folder) }

  /// Folders left by a run that ended before closing them: those made before `launched`.
  public static func clearLeft(before launched: Date) {
    let keys: [URLResourceKey] = [.creationDateKey]
    for folder in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)) ?? [] {
      if let made = (try? folder.resourceValues(forKeys: Set(keys)))?.creationDate, made < launched { try? FileManager.default.removeItem(at: folder) }
    }
  }

  /// The types the server takes, by the type a cleaned copy is written as.
  static let pictureTypes: [UTType: String] = [
    .png: "image/png", .jpeg: "image/jpeg", .heic: "image/heic", .heif: "image/heif", .gif: "image/gif", .tiff: "image/tiff",
  ]
  static let movieTypes: [(UTType, AVFileType, String)] = [
    (.quickTimeMovie, .mov, "video/quicktime"), (UTType("com.apple.m4v-video") ?? .mpeg4Movie, .m4v, "video/x-m4v"), (.mpeg4Movie, .mp4, "video/mp4"),
  ]

  /// `source` made ready into `folder`: a picture or a movie macOS can read, within its size. Runs off the main thread.
  public static func prepare(_ source: URL, in folder: URL) async -> Result<DewReportMedia, DewReportMediaRefusal> {
    let name = source.lastPathComponent
    guard let type = (try? source.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: source.pathExtension) else {
      return .failure(.notMedia(name))
    }
    let size = (try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    if type.conforms(to: .image) {
      // The person's file over the limit is refused before it's read; the cleaned copy is checked again (re-saving
      // can make one a little larger).
      guard size <= DewReportMediaLimits.picture else { return .failure(.tooLarge(name, .picture)) }
      return picture(source, type: type, in: folder)
    }
    // Movies only: a sound file (.m4a, .mp3) isn't a recording of the screen.
    if type.conforms(to: .movie) {
      guard size <= DewReportMediaLimits.recording else { return .failure(.tooLarge(name, .recording)) }
      return await recording(source, type: type, in: folder)
    }
    return .failure(.notMedia(name))
  }

  // MARK: Pictures

  /// Written again with only what draws it: orientation, resolution, color and an animation's timing. Location (GPS),
  /// Exif, TIFF's maker and camera fields, IPTC and XMP don't come along. PNG, GIF and TIFF stay lossless; JPEG and HEIC
  /// are saved again at 0.95; a type macOS can't write (WebP) becomes PNG.
  static func picture(_ source: URL, type: UTType, in folder: URL) -> Result<DewReportMedia, DewReportMediaRefusal> {
    let name = source.lastPathComponent
    guard let image = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
          CGImageSourceGetCount(image) > 0 else { return .failure(.unreadable(name)) }
    let outType = pictureTypes[type] != nil ? type : UTType.png
    let outName = outType == type ? name : (name as NSString).deletingPathExtension + ".png"
    let out = unique(folder.appendingPathComponent(outName))
    let count = CGImageSourceGetCount(image)
    guard let destination = CGImageDestinationCreateWithURL(out as CFURL, outType.identifier as CFString, count, nil) else {
      return .failure(.unreadable(name))
    }
    if let whole = CGImageSourceCopyProperties(image, nil) as? [CFString: Any] {
      CGImageDestinationSetProperties(destination, kept(whole, lossy: false) as CFDictionary)
    }
    for index in 0..<count {
      guard let frame = CGImageSourceCreateImageAtIndex(image, index, nil) else { return .failure(.unreadable(name)) }
      let properties = (CGImageSourceCopyPropertiesAtIndex(image, index, nil) as? [CFString: Any]) ?? [:]
      CGImageDestinationAddImage(destination, frame, kept(properties, lossy: outType == .jpeg || outType == .heic || outType == .heif) as CFDictionary)
    }
    guard CGImageDestinationFinalize(destination) else { return .failure(.unreadable(name)) }
    return finish(out, kind: .picture, contentType: pictureTypes[outType]!, duration: nil, thumbnail: thumbnail(of: out), name: name)
  }

  /// The properties a picture keeps: none that say where, when or with what it was taken.
  static func kept(_ properties: [CFString: Any], lossy: Bool) -> [CFString: Any] {
    var out: [CFString: Any] = [:]
    for key in [kCGImagePropertyOrientation, kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight, kCGImagePropertyProfileName] {
      if let value = properties[key] { out[key] = value }
    }
    let timing: [CFString] = [kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFLoopCount,
                              kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGLoopCount]
    for dictionary in [kCGImagePropertyGIFDictionary, kCGImagePropertyPNGDictionary] {
      guard let inner = properties[dictionary] as? [CFString: Any] else { continue }
      let only = inner.filter { timing.contains($0.key) }
      if !only.isEmpty { out[dictionary] = only }
    }
    if lossy { out[kCGImageDestinationLossyCompressionQuality] = 0.95 }
    return out
  }

  // MARK: Recordings

  /// Copied into a movie of the same kind without re-encoding (passthrough), its metadata through
  /// `AVMetadataItemFilter.forSharing()`: location and the person's own fields go. A movie of another kind macOS reads
  /// becomes a QuickTime movie the same way.
  static func recording(_ source: URL, type: UTType, in folder: URL) async -> Result<DewReportMedia, DewReportMediaRefusal> {
    let name = source.lastPathComponent
    let asset = AVURLAsset(url: source)
    // A movie of sound alone isn't one either.
    if let tracks = try? await asset.loadTracks(withMediaType: .video), tracks.isEmpty { return .failure(.notMedia(name)) }
    guard (try? await asset.load(.isExportable)) == true, let duration = try? await asset.load(.duration).seconds, duration.isFinite,
          let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { return .failure(.unreadable(name)) }
    let match = movieTypes.first { type.conforms(to: $0.0) } ?? (UTType.quickTimeMovie, AVFileType.mov, "video/quicktime")
    let ext = match.1 == .mov ? "mov" : match.1 == .mp4 ? "mp4" : "m4v"
    let out = unique(folder.appendingPathComponent((name as NSString).deletingPathExtension + "." + ext))
    export.metadataItemFilter = .forSharing()
    export.shouldOptimizeForNetworkUse = true
    do { try await export.export(to: out, as: match.1) } catch { return .failure(.unreadable(name)) }
    return finish(out, kind: .recording, contentType: match.2, duration: duration, thumbnail: await firstFrame(asset), name: name)
  }

  static func firstFrame(_ asset: AVAsset) async -> Data? {
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: thumbnailSide, height: thumbnailSide)
    guard let frame = try? await generator.image(at: .zero).image else { return nil }
    return jpeg(frame)
  }

  // MARK: Shared

  private static func finish(_ out: URL, kind: DewReportMediaKind, contentType: String, duration: Double?, thumbnail: Data?,
                             name: String) -> Result<DewReportMedia, DewReportMediaRefusal> {
    guard let bytes = (try? out.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, let sha = sha256(of: out) else {
      return .failure(.unreadable(name))
    }
    guard bytes <= DewReportMediaLimits.each(kind) else {
      try? FileManager.default.removeItem(at: out)
      return .failure(.tooLarge(name, kind))
    }
    return .success(DewReportMedia(kind: kind, name: out.lastPathComponent, contentType: contentType, file: out, bytes: bytes, sha256: sha,
                                   duration: duration, thumbnail: thumbnail))
  }

  /// A file's SHA-256 in hex, read 1 MB at a time.
  public static func sha256(of file: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? handle.close() }
    var hasher = SHA256()
    do {
      // nil (or empty) at the end of the file.
      while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
    } catch {
      return nil
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  static func thumbnail(of file: URL) -> Data? {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailSide,
          ] as CFDictionary) else { return nil }
    return jpeg(image)
  }

  static func jpeg(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
  }

  /// `url`, or "name 2.ext" when a file of that name is there already (two files of one name added).
  static func unique(_ url: URL) -> URL {
    guard FileManager.default.fileExists(atPath: url.path) else { return url }
    let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension, folder = url.deletingLastPathComponent()
    var n = 2
    while true {
      let next = folder.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
      if !FileManager.default.fileExists(atPath: next.path) { return next }
      n += 1
    }
  }
}

// MARK: - Uploading

/// Sends one file to an upload URL (`POST` of its bytes with its type), answering the storage id the server's storage
/// gives (`{storageId}`).
public protocol DewReportFileUploading: Sendable {
  func upload(_ file: URL, contentType: String, to url: URL, sent: @escaping @Sendable (Int64) -> Void) async throws -> String
}

/// `URLSession`'s upload from the file (never all of it in memory), with its progress; up to 150 s, as Convex gives an
/// upload 2 minutes.
public struct URLSessionReportUploader: DewReportFileUploading {
  public init() {}

  public func upload(_ file: URL, contentType: String, to url: URL, sent: @escaping @Sendable (Int64) -> Void) async throws -> String {
    var request = URLRequest(url: url, timeoutInterval: 150)
    request.httpMethod = "POST"
    request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await URLSession.shared.upload(for: request, fromFile: file, delegate: Progress(sent: sent))
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as URLError where error.code == .timedOut {
      throw DewAPIError.invalidInput("\(file.lastPathComponent) took too long to upload. Try a shorter recording.")
    } catch {
      throw DewAPIError.from(error)
    }
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw DewAPIError.http(status: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "A picture or recording didn't upload. Try again.")
    }
    struct Answer: Decodable { let storageId: String }
    guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw DewAPIError.decoding("upload answer") }
    return answer.storageId
  }

  private final class Progress: NSObject, URLSessionTaskDelegate, Sendable {
    let sent: @Sendable (Int64) -> Void
    init(sent: @escaping @Sendable (Int64) -> Void) { self.sent = sent }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
      sent(totalBytesSent)
    }
  }
}
