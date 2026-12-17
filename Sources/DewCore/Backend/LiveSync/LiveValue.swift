import Foundation

// Live sync's wire types, Foundation only: the iOS app compiles this file and `LiveSyncAPI.swift` by path.

/// A record field's value as live sync sends it (JSON). Numbers are doubles, as they come back from the server.
public enum LiveValue: Codable, Hashable, Sendable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([LiveValue])
  case object([String: LiveValue])

  public init(from decoder: any Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() { self = .null }
    else if let b = try? c.decode(Bool.self) { self = .bool(b) }
    else if let n = try? c.decode(Double.self) { self = .number(n) }
    else if let s = try? c.decode(String.self) { self = .string(s) }
    else if let a = try? c.decode([LiveValue].self) { self = .array(a) }
    else { self = .object(try c.decode([String: LiveValue].self)) }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .null: try c.encodeNil()
    case .bool(let b): try c.encode(b)
    case .number(let n): try c.encode(n)
    case .string(let s): try c.encode(s)
    case .array(let a): try c.encode(a)
    case .object(let o): try c.encode(o)
    }
  }

  public init(_ string: String?) { self = string.map(LiveValue.string) ?? .null }
  public init(_ number: Double?) { self = number.flatMap { $0.isFinite ? LiveValue.number($0) : nil } ?? .null }
  public init(_ uuid: UUID?) { self = uuid.map { .string($0.uuidString) } ?? .null }
  public init(_ url: URL?) { self = url.map { .string($0.absoluteString) } ?? .null }

  public var string: String? { if case .string(let s) = self { return s }; return nil }
  public var number: Double? { if case .number(let n) = self { return n }; return nil }
  public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
  public var uuid: UUID? { string.flatMap(UUID.init(uuidString:)) }
  public var url: URL? { string.flatMap(URL.init(string:)) }
  public var date: Date? { number.map(Date.init(timeIntervalSince1970:)) }
  public var array: [LiveValue]? { if case .array(let a) = self { return a }; return nil }
  public var object: [String: LiveValue]? { if case .object(let o) = self { return o }; return nil }
}

/// A record's fields.
public typealias LiveFields = [String: LiveValue]

/// Which record: `collection/id`.
public struct LiveRecordKey: Hashable, Comparable, Sendable, CustomStringConvertible {
  public var collection: String
  public var id: String

  public init(_ collection: String, _ id: String) {
    self.collection = collection
    self.id = id
  }

  /// `collection/id`: the key of the state's maps (ids never hold a "/" before the collection's).
  public var string: String { "\(collection)/\(id)" }
  public init?(string: String) {
    guard let slash = string.firstIndex(of: "/") else { return nil }
    self.init(String(string[..<slash]), String(string[string.index(after: slash)...]))
  }

  public var description: String { string }
  public static func < (a: Self, b: Self) -> Bool { (a.collection, a.id) < (b.collection, b.id) }
}

/// A record as the server holds it (its `recordView`).
public struct LiveRow: Codable, Sendable, Equatable {
  public var collection: String
  public var id: String
  public var seq: Int
  public var device: String
  public var deleted: Bool
  public var fields: LiveFields
  /// Each field's time, ms since 1970.
  public var times: [String: Double]
  public var deletedAt: Double?

  public init(collection: String, id: String, seq: Int, device: String, deleted: Bool = false, fields: LiveFields = [:],
              times: [String: Double] = [:], deletedAt: Double? = nil) {
    self.collection = collection
    self.id = id
    self.seq = seq
    self.device = device
    self.deleted = deleted
    self.fields = fields
    self.times = times
    self.deletedAt = deletedAt
  }

  public var key: LiveRecordKey { LiveRecordKey(collection, id) }
}

/// A change as a push sends it: fields with their times, or a delete.
public struct LiveChange: Encodable, Sendable, Equatable {
  public var collection: String
  public var id: String
  /// `field: [value, time]`.
  public var set: [String: [LiveValue]]?
  public var create: Bool?
  public var delete: Double?
  /// A site's cookie set: the time of the set this one replaces, as this Mac last saw it (0: none). The server refuses
  /// the set when it has a newer one (`rejected`, "stale"), and this Mac takes that one.
  public var base: Double?
  /// An empty cookie set the person cleared on purpose (Clear data): the server lets it through a wipe's refusal. Never
  /// sent otherwise (an older app's push has none).
  public var cleared: Bool?

  public init(collection: String, id: String, set: [String: [LiveValue]]? = nil, create: Bool? = nil, delete: Double? = nil,
              base: Double? = nil, cleared: Bool? = nil) {
    self.collection = collection
    self.id = id
    self.set = set
    self.create = create
    self.delete = delete
    self.base = base
    self.cleared = cleared
  }
}
