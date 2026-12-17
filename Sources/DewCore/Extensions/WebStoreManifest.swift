import Compression
import Foundation

/// The manifest of an extension's current version on the Chrome Web Store, read from the package Chrome would install
/// (an import whose copy is older asks for it when the store's version wants more: Dew's prompt lists what's new).
///
/// The store's update service hands out the package (`response=redirect`: a redirect to it, or 404 for an id the store
/// doesn't have). A CRX is "Cr24", its version, a signed header, then a zip; the manifest is the zip's `manifest.json`.
public enum WebStoreManifest {
  public enum Lookup: Equatable, Sendable {
    case manifest(String)
    /// The store has no extension by that id (delisted, or another store's).
    case notOnStore
    /// The store couldn't be reached, or answered something else.
    case unreachable
  }

  /// The engine's Chromium version from its description ("Chromium 154.0.8037.58 (CEF …)"): the store hands out the
  /// package for that version. Nil when it doesn't say (a mock engine).
  public static func chromeVersion(fromEngineDescription description: String) -> String? {
    guard let range = description.range(of: #"Chromium (\d+\.\d+\.\d+\.\d+)"#, options: .regularExpression) else { return nil }
    return String(description[range].dropFirst("Chromium ".count))
  }

  /// Without the engine's: a version the store serves every current extension to.
  public static let fallbackChromeVersion = "154.0.8037.58"

  /// The package's address for `id` (Chrome's own update request, as a download).
  public static func packageURL(_ id: String, chromeVersion: String = fallbackChromeVersion) -> URL {
    let id = id.filter { ("a"..."p").contains($0) }
    return URL(string: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=\(chromeVersion)"
      + "&acceptformat=crx3&x=id%3D\(id)%26uc")!
  }

  /// Downloads the current package and reads its manifest.
  public static func fetch(_ id: String, chromeVersion: String = fallbackChromeVersion, session: URLSession = .shared,
                           timeout: TimeInterval = 60) async -> Lookup {
    var request = URLRequest(url: packageURL(id, chromeVersion: chromeVersion), timeoutInterval: timeout)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else {
      return .unreachable
    }
    if http.statusCode == 404 || http.statusCode == 204 { return .notOnStore }
    guard http.statusCode == 200, let manifest = try? manifest(fromPackage: data) else { return .unreachable }
    return .manifest(manifest)
  }

  public struct Unreadable: Error, Equatable {
    public var reason: String
  }

  /// The `manifest.json` of a CRX (version 2 or 3), or of a plain zip.
  public static func manifest(fromPackage data: Data) throws -> String {
    let bytes = [UInt8](data)
    let zip = try zipStart(bytes)
    let entry = try ZipReader(bytes: Array(bytes[zip...])).file(named: "manifest.json")
    guard let text = String(data: entry, encoding: .utf8) else { throw Unreadable(reason: "manifest isn't UTF-8") }
    // Chrome allows a byte order mark.
    return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
  }

  /// Where the zip starts: after a CRX's header, or at 0.
  static func zipStart(_ b: [UInt8]) throws -> Int {
    guard b.count >= 16, b[0] == 0x43, b[1] == 0x72, b[2] == 0x32, b[3] == 0x34 else { return 0 } // "Cr24"
    let version = le32(b, 4)
    let start: Int
    switch version {
    case 3: start = 12 + Int(le32(b, 8))
    case 2: start = 16 + Int(le32(b, 8)) + Int(le32(b, 12))
    default: throw Unreadable(reason: "CRX version \(version)")
    }
    guard start <= b.count else { throw Unreadable(reason: "CRX header runs past the package") }
    return start
  }

  static func le16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
  static func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
    UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
  }

  /// One file out of a zip, through its central directory (stored or deflated; no zip64, which a manifest never needs).
  struct ZipReader {
    let bytes: [UInt8]

    func file(named name: String) throws -> Data {
      let b = bytes
      // End of central directory: 22 bytes plus a comment of up to 64 KB, at the end.
      var end = -1
      var i = b.count - 22
      while i >= max(0, b.count - 22 - 0xFFFF) {
        if b[i] == 0x50, b[i + 1] == 0x4B, b[i + 2] == 0x05, b[i + 3] == 0x06 { end = i; break }
        i -= 1
      }
      guard end >= 0 else { throw Unreadable(reason: "not a zip") }
      let count = Int(le16(b, end + 10))
      var p = Int(le32(b, end + 16))
      for _ in 0..<count {
        guard p + 46 <= b.count, le32(b, p) == 0x0201_4B50 else { throw Unreadable(reason: "bad central directory") }
        let method = le16(b, p + 10)
        let compressed = Int(le32(b, p + 20)), size = Int(le32(b, p + 24))
        let nameLength = Int(le16(b, p + 28)), extra = Int(le16(b, p + 30)), comment = Int(le16(b, p + 32))
        let local = Int(le32(b, p + 42))
        guard p + 46 + nameLength <= b.count else { throw Unreadable(reason: "bad central directory") }
        let entryName = String(decoding: b[(p + 46)..<(p + 46 + nameLength)], as: UTF8.self)
        p += 46 + nameLength + extra + comment
        guard entryName == name else { continue }
        guard local + 30 <= b.count, le32(b, local) == 0x0403_4B50 else { throw Unreadable(reason: "bad local header") }
        let start = local + 30 + Int(le16(b, local + 26)) + Int(le16(b, local + 28))
        guard start + compressed <= b.count else { throw Unreadable(reason: "truncated") }
        let raw = Array(b[start..<(start + compressed)])
        switch method {
        case 0: return Data(raw)
        case 8: return try inflate(raw, size: size)
        default: throw Unreadable(reason: "compression method \(method)")
        }
      }
      throw Unreadable(reason: "no \(name)")
    }

    /// Raw deflate (Compression's ZLIB is RFC 1951, no header), into the size the directory gives.
    private func inflate(_ raw: [UInt8], size: Int) throws -> Data {
      guard size > 0 else { return Data() }
      // A manifest is a few KB: a directory claiming more is a broken package, not a buffer to allocate.
      guard size <= 4 << 20 else { throw Unreadable(reason: "manifest of \(size) bytes") }
      var out = [UInt8](repeating: 0, count: size)
      let written = raw.withUnsafeBufferPointer { src in
        out.withUnsafeMutableBufferPointer { dst in
          compression_decode_buffer(dst.baseAddress!, size, src.baseAddress!, raw.count, nil, COMPRESSION_ZLIB)
        }
      }
      guard written == size else { throw Unreadable(reason: "inflate gave \(written) of \(size) bytes") }
      return Data(out)
    }
  }
}
