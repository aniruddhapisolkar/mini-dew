import Foundation

// Apple `binarycookies`: the on-disk cookie store CFNetwork writes for WebKit (every WKWebsiteDataStore flavor, Safari,
// URLSession). Layout verified against files written by WebKit on macOS 27 (docs/cookies.md; a synthetic
// probe app):
//
// - File: `"cook"`, page count (UInt32 BE), page sizes (UInt32 BE each), pages, checksum (UInt32 BE: the sum of every
//   4th byte of every page), footer `07 17 20 05`, length of the trailing plist (UInt32 BE), a binary plist
//   `{NSHTTPCookieAcceptPolicy: 2}`.
// - Page (one per exact domain string): `00 00 01 00`, cookie count (UInt32 LE), record offsets from the page start
//   (UInt32 LE each), `00 00 00 00`, records.
// - Record (little-endian): size, an unknown word (1 for cookies set through the API, 0 otherwise), flags, "has port",
//   domain/name/path/value/comment/comment-URL offsets from the record start (0 = absent), expiry and creation
//   (Float64 seconds since 2001-01-01), then NUL-terminated strings, then a binary plist `{AccessTime: <seconds since
//   2001>}` (last access), with `StoragePartition: "https://top.level"` first for partitioned cookies. Files written by
//   older systems may end the record after the strings.
// - Flags: bit 0 Secure, bit 2 HttpOnly, bits 3–4 SameSite (0 none, 1 lax, 2 unspecified, 3 strict), bit 5 host-only,
//   bit 6 set by JavaScript, bits 9 and 14 always set by current CFNetwork; partitioned cookies clear bit 9 and set
//   bits 10, 11 and 13. Files written by old systems carry no SameSite bits, which reads as `none`.
// - Session cookies are never written; expiry is capped by CFNetwork at 400 days after the cookie was stored.

public enum BinaryCookiesError: Error, Equatable, Sendable {
  /// Not a binarycookies file (bad magic) or truncated before the page table.
  case invalidFormat
}

/// Reads Apple `binarycookies` files into `CookieRecord`s (WebKit → model), bounds-checked.
public struct BinaryCookiesReader: Sendable {
  public init() {}

  public func parse(contentsOf url: URL) throws -> [CookieRecord] {
    try parse(Data(contentsOf: url))
  }

  /// Parses every readable cookie; malformed pages or records are skipped.
  public func parse(_ data: Data) throws -> [CookieRecord] {
    let bytes = [UInt8](data)
    guard bytes.count >= 8, bytes[0..<4].elementsEqual("cook".utf8) else { throw BinaryCookiesError.invalidFormat }
    let pageCount = Int(BinaryCookiesBytes.uint32BE(bytes, 4))
    guard bytes.count >= 8 + pageCount * 4 else { throw BinaryCookiesError.invalidFormat }
    var pageStart = 8 + pageCount * 4
    var cookies: [CookieRecord] = []
    for index in 0..<pageCount {
      let pageSize = Int(BinaryCookiesBytes.uint32BE(bytes, 8 + index * 4))
      guard pageSize > 0, pageStart + pageSize <= bytes.count else { break }
      cookies += parsePage(bytes, start: pageStart, end: pageStart + pageSize)
      pageStart += pageSize
    }
    return cookies
  }

  /// Page at `bytes[start..<end]`.
  private func parsePage(_ bytes: [UInt8], start: Int, end: Int) -> [CookieRecord] {
    guard end - start >= 12, BinaryCookiesBytes.uint32BE(bytes, start) == 0x0000_0100 else { return [] }
    let count = Int(BinaryCookiesBytes.uint32LE(bytes, start + 4))
    guard end - start >= 8 + count * 4 else { return [] }
    var cookies: [CookieRecord] = []
    for index in 0..<count {
      let recordStart = start + Int(BinaryCookiesBytes.uint32LE(bytes, start + 8 + index * 4))
      guard recordStart + 4 <= end else { continue }
      let size = Int(BinaryCookiesBytes.uint32LE(bytes, recordStart))
      guard size >= BinaryCookiesBytes.recordHeaderSize, recordStart + size <= end else { continue }
      if let cookie = parseRecord(bytes, start: recordStart, end: recordStart + size) { cookies.append(cookie) }
    }
    return cookies
  }

  /// Cookie record at `bytes[start..<end]` (at least 56 bytes, checked by the caller).
  private func parseRecord(_ bytes: [UInt8], start: Int, end: Int) -> CookieRecord? {
    let flags = BinaryCookiesBytes.uint32LE(bytes, start + 8)
    var stringsEnd = start + BinaryCookiesBytes.recordHeaderSize
    func string(atOffsetField field: Int) -> String? {
      let offset = Int(BinaryCookiesBytes.uint32LE(bytes, start + field))
      guard offset >= BinaryCookiesBytes.recordHeaderSize, start + offset < end else { return nil }
      guard let terminator = bytes[(start + offset)..<end].firstIndex(of: 0) else { return nil }
      stringsEnd = max(stringsEnd, terminator + 1)
      return String(decoding: bytes[(start + offset)..<terminator], as: UTF8.self)
    }
    guard let domain = string(atOffsetField: 16), let name = string(atOffsetField: 20) else { return nil }
    let path = string(atOffsetField: 24) ?? "/"
    let value = string(atOffsetField: 28) ?? ""
    _ = string(atOffsetField: 32)  // comment (not kept; only moves `stringsEnd`)
    _ = string(atOffsetField: 36)  // comment URL
    let expiry = BinaryCookiesBytes.float64LE(bytes, start + 40)
    let creation = BinaryCookiesBytes.float64LE(bytes, start + 48)
    let sameSite: CookieRecord.SameSite
    switch (flags >> 3) & 0b11 {
    case 0: sameSite = .none
    case 1: sameSite = .lax
    case 3: sameSite = .strict
    default: sameSite = .unspecified
    }
    var partitionKey: String?
    var lastAccess: Date?
    if let plistStart = bytes[stringsEnd..<end].firstIndex(where: { $0 != 0 }), end - plistStart >= 8,
       bytes[plistStart..<(plistStart + 8)].elementsEqual("bplist00".utf8),
       let extras = try? PropertyListSerialization.propertyList(from: Data(bytes[plistStart..<end]), format: nil) as? [String: Any] {
      partitionKey = (extras["StoragePartition"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      lastAccess = (extras["AccessTime"] as? NSNumber).map { Date(timeIntervalSinceReferenceDate: $0.doubleValue) }
    }
    return CookieRecord(
      domain: domain,
      name: name,
      path: path.isEmpty ? "/" : path,
      value: value,
      isSecure: flags & BinaryCookiesBytes.Flag.secure != 0,
      isHTTPOnly: flags & BinaryCookiesBytes.Flag.httpOnly != 0,
      sameSite: sameSite,
      expiresDate: expiry.isFinite && expiry != 0 ? Date(timeIntervalSinceReferenceDate: expiry) : nil,
      creationDate: creation.isFinite && creation != 0 ? Date(timeIntervalSinceReferenceDate: creation) : nil,
      lastAccessDate: lastAccess,
      partitionKey: partitionKey,
      rawFlags: flags
    )
  }
}

/// Writes `CookieRecord`s as an Apple `binarycookies` file (model → WebKit) in the layout CFNetwork writes itself.
///
/// WebKit loads the file when the data store's network session starts and rewrites it from memory afterwards, so write
/// it only while no WebKit process uses the store (before the WebKit engine starts, e.g. at an engine switch). Session
/// cookies are skipped (WebKit never persists them). Priority is not representable; partition keys are.
public struct BinaryCookiesWriter: Sendable {
  public struct Output: Sendable {
    public var data: Data
    public var written: Int
    public var skippedSession: Int
  }

  public init() {}

  /// `now` stands in for missing creation times.
  public func encode(_ cookies: [CookieRecord], now: Date = Date()) -> Output {
    var pageOrder: [String] = []
    var pages: [String: [[UInt8]]] = [:]
    var skippedSession = 0
    for cookie in cookies {
      guard cookie.expiresDate != nil else { skippedSession += 1; continue }
      let key = cookie.domain.lowercased()
      if pages[key] == nil { pageOrder.append(key) }
      pages[key, default: []].append(record(cookie, now: now))
    }
    let encodedPages = pageOrder.map { page(pages[$0]!) }
    var out = Array("cook".utf8) + BinaryCookiesBytes.be32(UInt32(encodedPages.count))
    for page in encodedPages { out += BinaryCookiesBytes.be32(UInt32(page.count)) }
    var checksum: UInt32 = 0
    for page in encodedPages {
      out += page
      for index in stride(from: 0, to: page.count, by: 4) { checksum &+= UInt32(page[index]) }
    }
    let policy = (try? PropertyListSerialization.data(fromPropertyList: ["NSHTTPCookieAcceptPolicy": 2], format: .binary, options: 0)) ?? Data()
    out += BinaryCookiesBytes.be32(checksum) + [0x07, 0x17, 0x20, 0x05] + BinaryCookiesBytes.be32(UInt32(policy.count)) + [UInt8](policy)
    return Output(data: Data(out), written: cookies.count - skippedSession, skippedSession: skippedSession)
  }

  /// Flag word for a record (see the layout notes at the top of the file).
  public static func flags(for cookie: CookieRecord) -> UInt32 {
    var flags: UInt32 = BinaryCookiesBytes.Flag.base
    if cookie.isSecure { flags |= BinaryCookiesBytes.Flag.secure }
    if cookie.isHTTPOnly { flags |= BinaryCookiesBytes.Flag.httpOnly }
    if cookie.isHostOnly { flags |= BinaryCookiesBytes.Flag.hostOnly }
    switch cookie.sameSite {
    case .none: break
    case .lax: flags |= 1 << 3
    case .unspecified: flags |= 2 << 3
    case .strict: flags |= 3 << 3
    }
    if cookie.partitionKey != nil { flags = (flags & ~BinaryCookiesBytes.Flag.unpartitioned) | BinaryCookiesBytes.Flag.partitioned }
    return flags
  }

  private func record(_ cookie: CookieRecord, now: Date) -> [UInt8] {
    let strings = [cookie.domain.lowercased(), cookie.name, cookie.path.isEmpty ? "/" : cookie.path, cookie.value].map { Array($0.utf8) + [0] }
    let access = (cookie.lastAccessDate ?? cookie.creationDate ?? now).timeIntervalSinceReferenceDate
    let extras = BinaryCookiesBytes.attributesPlist(partition: cookie.partitionKey, accessTime: access)
    var offsets: [UInt32] = []
    var cursor = UInt32(BinaryCookiesBytes.recordHeaderSize)
    for string in strings {
      offsets.append(cursor)
      cursor += UInt32(string.count)
    }
    let size = cursor + UInt32(extras.count)
    var bytes = BinaryCookiesBytes.le32(size) + BinaryCookiesBytes.le32(0) + BinaryCookiesBytes.le32(Self.flags(for: cookie)) + BinaryCookiesBytes.le32(0)
    bytes += offsets.flatMap(BinaryCookiesBytes.le32) + BinaryCookiesBytes.le32(0) + BinaryCookiesBytes.le32(0)
    bytes += BinaryCookiesBytes.le64(cookie.expiresDate?.timeIntervalSinceReferenceDate ?? 0)
    bytes += BinaryCookiesBytes.le64((cookie.creationDate ?? now).timeIntervalSinceReferenceDate)
    return bytes + strings.flatMap { $0 } + extras
  }

  private func page(_ records: [[UInt8]]) -> [UInt8] {
    var header: [UInt8] = [0x00, 0x00, 0x01, 0x00] + BinaryCookiesBytes.le32(UInt32(records.count))
    var offset = UInt32(8 + records.count * 4 + 4)
    for record in records {
      header += BinaryCookiesBytes.le32(offset)
      offset += UInt32(record.count)
    }
    return header + BinaryCookiesBytes.le32(0) + records.flatMap { $0 }
  }
}

/// Byte helpers and constants shared by the reader and the writer.
enum BinaryCookiesBytes {
  static let recordHeaderSize = 56

  enum Flag {
    static let secure: UInt32 = 1 << 0
    static let httpOnly: UInt32 = 1 << 2
    static let hostOnly: UInt32 = 1 << 5
    /// Always set by current CFNetwork (bits 9 and 14).
    static let base: UInt32 = 0x4200
    /// Bit 9: cleared on partitioned cookies.
    static let unpartitioned: UInt32 = 0x0200
    /// Bits 10, 11, 13: set on partitioned cookies (with the trailing plist).
    static let partitioned: UInt32 = 0x2C00
  }

  // Callers guarantee `offset + width <= bytes.count`.
  static func uint32BE(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | UInt32($1) }
  }

  static func uint32LE(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    bytes[offset..<(offset + 4)].reversed().reduce(0) { $0 << 8 | UInt32($1) }
  }

  static func float64LE(_ bytes: [UInt8], _ offset: Int) -> Double {
    Double(bitPattern: bytes[offset..<(offset + 8)].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
  }

  /// The binary plist CFNetwork appends to every record: `{AccessTime: <seconds since 2001>}`, plus
  /// `StoragePartition` first for partitioned cookies — byte for byte as CFNetwork encodes it (key order included;
  /// `PropertyListSerialization` would sort the keys).
  static func attributesPlist(partition: String?, accessTime: Double) -> [UInt8] {
    func int(_ value: Int) -> [UInt8] {
      value < 0x100 ? [0x10, UInt8(value)] : [0x11, UInt8(value >> 8), UInt8(value & 0xFF)]
    }
    func string(_ s: String) -> [UInt8] {
      if s.utf8.allSatisfy({ $0 < 0x80 }) {
        let bytes = Array(s.utf8)
        return (bytes.count < 15 ? [0x50 | UInt8(bytes.count)] : [0x5F] + int(bytes.count)) + bytes
      }
      let units = Array(s.utf16)
      return (units.count < 15 ? [0x60 | UInt8(units.count)] : [0x6F] + int(units.count)) + units.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }
    let time: [UInt8] = [0x23] + withUnsafeBytes(of: accessTime.bitPattern.bigEndian, Array.init)
    let objects: [[UInt8]]
    if let partition {
      objects = [[0xD2, 0x01, 0x02, 0x03, 0x04], string("StoragePartition"), string("AccessTime"), string(partition), time]
    } else {
      objects = [[0xD1, 0x01, 0x02], string("AccessTime"), time]
    }
    var out = Array("bplist00".utf8)
    var offsets: [Int] = []
    for object in objects {
      offsets.append(out.count)
      out += object
    }
    let tableOffset = out.count
    let offsetSize = tableOffset < 0x100 ? 1 : 2
    for offset in offsets { out += offsetSize == 1 ? [UInt8(offset)] : [UInt8(offset >> 8), UInt8(offset & 0xFF)] }
    out += [0, 0, 0, 0, 0, 0, UInt8(offsetSize), 1]
    out += withUnsafeBytes(of: UInt64(objects.count).bigEndian, Array.init)
    out += withUnsafeBytes(of: UInt64(0).bigEndian, Array.init)
    out += withUnsafeBytes(of: UInt64(tableOffset).bigEndian, Array.init)
    return out
  }

  static func le32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.littleEndian, Array.init) }
  static func be32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
  static func le64(_ value: Double) -> [UInt8] { withUnsafeBytes(of: value.bitPattern.littleEndian, Array.init) }
}
