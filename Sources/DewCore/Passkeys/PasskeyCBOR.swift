import Foundation

/// The small part of CBOR (RFC 8949) a passkey needs: integers, byte and text strings, arrays and maps, written in
/// CTAP2's canonical form (definite lengths, shortest heads, map keys sorted by their encoded bytes: shorter first,
/// then bytewise, CTAP 2.2 §8 "Message Encoding"). `decode` reads the same subset back (tests and checks only).
public indirect enum CBOR: Equatable, Sendable {
  case unsigned(UInt64)
  case negative(Int64)
  case bytes(Data)
  case text(String)
  case array([CBOR])
  case map([(CBOR, CBOR)])

  public static func int(_ value: Int) -> CBOR { value < 0 ? .negative(Int64(value)) : .unsigned(UInt64(value)) }

  public static func == (lhs: CBOR, rhs: CBOR) -> Bool { lhs.encoded == rhs.encoded }

  /// The canonical encoding.
  public var encoded: Data {
    var out = Data()
    write(into: &out)
    return out
  }

  private static func head(_ major: UInt8, _ value: UInt64, into out: inout Data) {
    let m = major << 5
    switch value {
    case 0..<24: out.append(m | UInt8(value))
    case 24...0xFF: out.append(m | 24); out.append(UInt8(value))
    case 0x100...0xFFFF: out.append(m | 25); out.append(contentsOf: withUnsafeBytes(of: UInt16(value).bigEndian, Array.init))
    case 0x10000...0xFFFF_FFFF: out.append(m | 26); out.append(contentsOf: withUnsafeBytes(of: UInt32(value).bigEndian, Array.init))
    default: out.append(m | 27); out.append(contentsOf: withUnsafeBytes(of: value.bigEndian, Array.init))
    }
  }

  private func write(into out: inout Data) {
    switch self {
    case .unsigned(let v): Self.head(0, v, into: &out)
    case .negative(let v): Self.head(1, UInt64(-1 - v), into: &out)
    case .bytes(let d): Self.head(2, UInt64(d.count), into: &out); out.append(d)
    case .text(let s): let d = Data(s.utf8); Self.head(3, UInt64(d.count), into: &out); out.append(d)
    case .array(let items):
      Self.head(4, UInt64(items.count), into: &out)
      for item in items { item.write(into: &out) }
    case .map(let pairs):
      Self.head(5, UInt64(pairs.count), into: &out)
      let sorted = pairs.map { ($0.0.encoded, $0.1) }.sorted { a, b in
        a.0.count != b.0.count ? a.0.count < b.0.count : a.0.lexicographicallyPrecedes(b.0)
      }
      for (key, value) in sorted { out.append(key); value.write(into: &out) }
    }
  }

  // MARK: Reading (the same subset)

  public enum DecodeError: Error { case truncated, unsupported, trailing }

  /// Decodes one item that fills `data`.
  public static func decode(_ data: Data) throws -> CBOR {
    var index = data.startIndex
    let item = try read(data, &index)
    guard index == data.endIndex else { throw DecodeError.trailing }
    return item
  }

  /// Decodes one item from `index` on, moving `index` past it (authenticatorData's COSE key is followed by more).
  public static func read(_ data: Data, _ index: inout Data.Index) throws -> CBOR {
    func byte() throws -> UInt8 {
      guard index < data.endIndex else { throw DecodeError.truncated }
      defer { index += 1 }
      return data[index]
    }
    func take(_ n: Int) throws -> Data {
      guard n >= 0, data.distance(from: index, to: data.endIndex) >= n else { throw DecodeError.truncated }
      defer { index += n }
      return data[index..<(index + n)]
    }
    let first = try byte()
    let major = first >> 5
    let info = first & 0x1F
    let value: UInt64
    switch info {
    case 0..<24: value = UInt64(info)
    case 24: value = UInt64(try byte())
    case 25: value = try take(2).reduce(0) { $0 << 8 | UInt64($1) }
    case 26: value = try take(4).reduce(0) { $0 << 8 | UInt64($1) }
    case 27: value = try take(8).reduce(0) { $0 << 8 | UInt64($1) }
    default: throw DecodeError.unsupported
    }
    switch major {
    case 0: return .unsigned(value)
    case 1: return .negative(-1 - Int64(value))
    case 2: return .bytes(Data(try take(Int(value))))
    case 3:
      guard let s = String(data: try take(Int(value)), encoding: .utf8) else { throw DecodeError.unsupported }
      return .text(s)
    case 4: return .array(try (0..<value).map { _ in try read(data, &index) })
    case 5: return .map(try (0..<value).map { _ in (try read(data, &index), try read(data, &index)) })
    default: throw DecodeError.unsupported
    }
  }

  /// A map's value for `key`.
  public subscript(key: CBOR) -> CBOR? {
    guard case .map(let pairs) = self else { return nil }
    return pairs.first { $0.0 == key }?.1
  }

  public var dataValue: Data? { if case .bytes(let d) = self { return d }; return nil }
  public var intValue: Int? {
    switch self {
    case .unsigned(let v): return Int(exactly: v)
    case .negative(let v): return Int(exactly: v)
    default: return nil
    }
  }
}

extension Data {
  /// Base64url without padding (WebAuthn's JSON form of bytes).
  public var base64URLEncoded: String {
    base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// Base64url, padding optional; nil for anything else.
  public init?(base64URLEncoded string: String) {
    var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    guard !s.contains("=") || string.hasSuffix("=") else { return nil }
    s = s.replacingOccurrences(of: "=", with: "")
    while s.count % 4 != 0 { s += "=" }
    self.init(base64Encoded: s)
  }
}
