import AppKit
import CryptoKit

/// Page icons kept on disk, one PNG per favicon URL (`<profile>/Favicons/<SHA-256 of the URL>.png`), so a page's icon
/// shows at launch without the network or the page: icons the network can't give (a site's that needs the page's
/// cookies, saved from the engine) and every icon while the Mac is offline.
///
/// Icons are stored decoded small (≤ 96 px, `IconDecoding`), a few KB each. Best effort: a failed read is a miss and a
/// failed write is skipped. Only http(s) icons are stored: a `data:` URL carries its image and a `file:` URL is local.
public struct FaviconStore: Sendable {
  public let directory: URL

  /// `prune` limits: icons not stored again (their page loading, at most daily) for this long go, then the oldest past
  /// the count. Nothing re-downloads a stored icon: the engine stores it again whenever its page loads.
  public static let maxAge: TimeInterval = 90 * 86_400
  public static let maxCount = 3_000
  /// The same icon stored again within this time doesn't touch the disk.
  public static let restoreInterval: TimeInterval = 86_400
  /// A site's own icon found missing (`saveMiss`: a favorite's `/favicon.ico` answered 404 or with a page) isn't asked for
  /// again for this long.
  public static let missMaxAge: TimeInterval = 7 * 86_400

  public init(directory: URL) { self.directory = directory }

  public static func isStorable(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }

  /// What an icon is kept under: its URL; Google's fallback service's (`FaviconFetch.isGoogleFallback`) under a second
  /// name, because its "unknown site" globe doesn't count as an icon. A globe kept under the plain URL is never read
  /// again and goes with `prune`'s old icons; the real ones are downloaded again once, as their rows ask.
  static func key(for url: URL) -> String {
    FaviconFetch.isGoogleFallback(url) ? "google-fallback-2:" + url.absoluteString : url.absoluteString
  }

  public func fileURL(for url: URL) -> URL { file(for: url, extension: "png") }

  /// `url`'s remembered miss (`saveMiss`): an empty file beside where its icon would be.
  func missFileURL(for url: URL) -> URL { file(for: url, extension: "miss") }

  private func file(for url: URL, extension ext: String) -> URL {
    let digest = SHA256.hash(data: Data(Self.key(for: url).utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent(digest, isDirectory: false).appendingPathExtension(ext)
  }

  /// Remembers that `url` has no icon (a final miss), so the next launches don't ask for it again (`knownMissing`).
  public func saveMiss(for url: URL, now: Date = Date()) {
    guard Self.isStorable(url) else { return }
    let file = missFileURL(for: url)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    guard (try? Data().write(to: file, options: .atomic)) != nil else { return }
    try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
  }

  /// `url` was found to have no icon less than `missMaxAge` ago.
  public func knownMissing(_ url: URL, now: Date = Date()) -> Bool {
    guard Self.isStorable(url), let date = Self.modificationDate(of: missFileURL(for: url)) else { return false }
    return now.timeIntervalSince(date) < Self.missMaxAge
  }

  /// The stored icon for `url` and when it was stored; nil if there is none (or it can't be read).
  public func load(_ url: URL) -> (image: NSImage, storedAt: Date)? {
    guard Self.isStorable(url) else { return nil }
    let file = fileURL(for: url)
    guard let data = try? Data(contentsOf: file), let image = IconDecoding.image(from: data) else { return nil }
    return (image, Self.modificationDate(of: file) ?? .distantPast)
  }

  /// Stores `image` for `url`, replacing what was there. The same icon again (every load of its page delivers it) isn't
  /// rewritten: only its date is renewed for `prune`, at most once per `restoreInterval`. Returns whether the icon is
  /// stored.
  @discardableResult
  public func save(_ image: NSImage, for url: URL, now: Date = Date()) -> Bool {
    guard Self.isStorable(url), let png = Self.pngData(of: image) else { return false }
    let file = fileURL(for: url)
    if let stored = try? Data(contentsOf: file), stored == png {
      if let date = Self.modificationDate(of: file), now.timeIntervalSince(date) > Self.restoreInterval { touch(url, now: now) }
      return true
    }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try png.write(to: file, options: .atomic)
      try? FileManager.default.removeItem(at: missFileURL(for: url))
      return true
    } catch {
      return false
    }
  }

  /// Dates the stored icon `now`.
  public func touch(_ url: URL, now: Date = Date()) {
    try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: fileURL(for: url).path)
  }

  /// Removes icons stored more than `maxAge` ago, then the oldest ones past `maxCount`, and remembered misses past
  /// `missMaxAge`. Returns how many icons it removed.
  @discardableResult
  public func prune(maxAge: TimeInterval = maxAge, maxCount: Int = maxCount, now: Date = Date()) -> Int {
    guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                    options: .skipsHiddenFiles) else { return 0 }
    for file in files where file.pathExtension == "miss" {
      // A remembered miss past its age is asked for again anyway.
      if now.timeIntervalSince(Self.modificationDate(of: file) ?? .distantPast) > Self.missMaxAge {
        try? FileManager.default.removeItem(at: file)
      }
    }
    let dated = files.filter { $0.pathExtension == "png" }.map { file in
      (file, Self.modificationDate(of: file) ?? .distantPast)
    }.sorted { $0.1 > $1.1 }
    var removed = 0
    for (index, (file, date)) in dated.enumerated() where index >= maxCount || now.timeIntervalSince(date) > maxAge {
      // Stored again since the listing (an icon on screen while this runs at launch): kept.
      guard Self.modificationDate(of: file) == date else { continue }
      if (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
    }
    return removed
  }

  private static func modificationDate(of file: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
  }

  /// PNG of the image's largest bitmap, at most `IconDecoding.maxPixelSize` on the long edge.
  static func pngData(of image: NSImage) -> Data? {
    let largest = image.representations.compactMap { $0 as? NSBitmapImageRep }.max { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }
    let rep: NSBitmapImageRep
    if let largest {
      rep = largest
    } else if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
      rep = NSBitmapImageRep(cgImage: cgImage)
    } else {
      return nil
    }
    guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
    guard max(rep.pixelsWide, rep.pixelsHigh) > IconDecoding.maxPixelSize else { return png }
    guard let small = IconDecoding.thumbnail(from: png, maxPixelSize: IconDecoding.maxPixelSize) else { return nil }
    return NSBitmapImageRep(cgImage: small).representation(using: .png, properties: [:])
  }
}
