import Foundation

/// Dew's own JSON files (settings, lists, the accounts' registry) written so that what this build can't read in them is
/// never saved over: a newer Dew's fields, list entries and values stay for it (`DataFormat`'s rule). Each save looks
/// at the file as it is on disk first, so a reader needs no state of its own:
/// - an object keeps the keys this build doesn't know, and the value of a known key it couldn't read (a newer enum value,
///   kept by `KeyedDecodingContainer.lenient`), unless this build changed that setting since;
/// - a list keeps the entries this build can't read, after its own;
/// - a file that isn't JSON at all, or not this build's shape, is set aside beside it (`<name>.unreadable-<time>`),
///   never written over.
/// Reading takes what it can (`decodeList`, `lenient`): one entry or value a build doesn't know never empties the file.
public enum KeptJSONFile {
  // MARK: Objects

  /// Writes `value` to `url` as a JSON object, keeping what the file there holds that this build can't read (above).
  /// `knownKeys`: every key `T` reads (its `CodingKeys`); `prepare` turns the file's bytes into what `T` decodes (old
  /// names renamed, `EarlierNames.renamed`).
  /// `nested`: keeps what inner objects hold that this build can't read, given the file's object as `T` reads it and
  /// the one about to be written (a list of records matched by their id, say).
  public static func save<T: Codable>(_ value: T, to url: URL, knownKeys: Set<String>, encoder: JSONEncoder = JSONEncoder(),
                                      decoder: JSONDecoder = JSONDecoder(), prepare: (Data) -> Data = { $0 },
                                      permissions: Int? = nil,
                                      nested: ((_ stored: [String: JSONValue], _ saving: inout [String: JSONValue]) -> Void)? = nil) throws {
    let new = try encoder.encode(value)
    guard var merged = JSONValue.decode(new)?.object else { return try write(new, to: url, permissions: permissions) }
    if let disk = existing(url) {
      let unreadable = UnreadableKeys()
      let reader = copy(decoder, unreadable: unreadable)
      // As `T` reads it (old names already renamed, so they aren't kept beside the new ones).
      let prepared = prepare(disk)
      guard let raw = JSONValue.decode(prepared)?.object, let old = try? reader.decode(T.self, from: prepared) else {
        setAside(url)
        return try write(encoded(.object(merged), like: encoder), to: url, permissions: permissions)
      }
      for (key, value) in raw where !knownKeys.contains(key) { merged[key] = value }
      // A value this build couldn't read took a default: kept as it was while this build hasn't changed that setting.
      if !unreadable.keys.isEmpty, let fallback = (try? encoder.encode(old)).flatMap(JSONValue.decode)?.object {
        for key in unreadable.keys where merged[key] == fallback[key] { merged[key] = raw[key] }
      }
      nested?(raw, &merged)
    }
    try write(encoded(.object(merged), like: encoder), to: url, permissions: permissions)
  }

  /// In `saving[key]`, a list of objects, each keeps the keys this build doesn't know (`knownKeys`) from the object in
  /// `stored[key]` with the same `id` field (a registry's folders by name, say).
  public static func keepUnknownKeys(inListAt key: String, matchedBy id: String, knownKeys: Set<String>,
                                     stored: [String: JSONValue], saving: inout [String: JSONValue]) {
    guard let before = stored[key]?.array, let after = saving[key]?.array else { return }
    var byID: [JSONValue: [String: JSONValue]] = [:]
    for item in before { if let object = item.object, let value = object[id] { byID[value] = object } }
    saving[key] = .array(after.map { item in
      guard var object = item.object, let value = object[id], let old = byID[value] else { return item }
      for (field, kept) in old where !knownKeys.contains(field) && object[field] == nil { object[field] = kept }
      return .object(object)
    })
  }

  // MARK: Lists

  /// The entries of a JSON list this build can read, skipping the others (a newer Dew's); nil when `data` isn't a list.
  public static func decodeList<T: Decodable>(_ type: T.Type, from data: Data, decoder: JSONDecoder = JSONDecoder()) -> [T]? {
    guard let items = JSONValue.decode(data)?.array else { return nil }
    return items.compactMap { decodeEntry(T.self, $0, decoder: decoder) }
  }

  /// Writes `items` to `url` as a JSON list, then the entries of the list there that this build can't read, but for
  /// those `dropping` says this save takes back (an answer the person withdrew here, whatever its shape).
  public static func saveList<T: Codable>(_ items: [T], to url: URL, encoder: JSONEncoder = JSONEncoder(),
                                          decoder: JSONDecoder = JSONDecoder(), permissions: Int? = nil,
                                          dropping: (JSONValue) -> Bool = { _ in false }) throws {
    try writeList(items, keeping: try keptEntries(T.self, at: url, decoder: decoder).filter { !dropping($0) }, to: url,
                  encoder: encoder, permissions: permissions)
  }

  /// Writes `items`, then `kept` (entries this build can't read that the caller holds, not the file's now), to `url` as
  /// a JSON list. Returns the bytes written, for a caller that seals what it wrote and nothing else.
  @discardableResult
  public static func writeList<T: Encodable>(_ items: [T], keeping kept: [JSONValue], to url: URL, encoder: JSONEncoder = JSONEncoder(),
                                             permissions: Int? = nil) throws -> Data {
    let list = ((JSONValue.decode(try encoder.encode(items))?.array) ?? []) + kept
    let data = try encoded(.array(list), like: encoder)
    try write(data, to: url, permissions: permissions)
    return data
  }

  /// The entries of the list at `url` this build can't read (kept by the next save). A file that isn't a list is set
  /// aside (none kept); no file, none.
  public static func keptEntries<T: Decodable>(_ type: T.Type, at url: URL, decoder: JSONDecoder = JSONDecoder()) throws -> [JSONValue] {
    guard let disk = existing(url) else { return [] }
    guard let items = JSONValue.decode(disk)?.array else {
      setAside(url)
      return []
    }
    return items.filter { decodeEntry(T.self, $0, decoder: decoder) == nil }
  }

  /// One entry as `T`, or nil when this build can't read it.
  public static func decodeEntry<T: Decodable>(_ type: T.Type, _ entry: JSONValue, decoder: JSONDecoder = JSONDecoder()) -> T? {
    (try? JSONEncoder().encode(entry)).flatMap { try? decoder.decode(T.self, from: $0) }
  }

  // MARK: Files

  /// Moves `url` aside to `<name>.unreadable-<seconds>` beside it (or, when that fails, leaves it): a file this build
  /// can't read is never written over, and a newer Dew, or a person, can still find it.
  public static func setAside(_ url: URL) {
    let aside = url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
    do {
      try FileManager.default.moveItem(at: url, to: aside)
      NSLog("Dew: %@ couldn't be read by this version: set aside as %@", url.lastPathComponent, aside.lastPathComponent)
    } catch {
      NSLog("Dew: %@ couldn't be read by this version, nor set aside: %@", url.lastPathComponent, String(describing: error))
    }
  }

  /// `value` as one sorted line of JSON, as `encoder` formats its output.
  public static func encoded(_ value: JSONValue, like encoder: JSONEncoder? = nil) throws -> Data {
    let out = JSONEncoder()
    out.outputFormatting = (encoder?.outputFormatting ?? []).union([.sortedKeys])
    return try out.encode(value)
  }

  private static func existing(_ url: URL) -> Data? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try? Data(contentsOf: url)
  }

  private static func write(_ data: Data, to url: URL, permissions: Int?) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
    if let permissions { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path) }
  }

  private static func copy(_ decoder: JSONDecoder, unreadable: UnreadableKeys) -> JSONDecoder {
    let reader = JSONDecoder()
    reader.dateDecodingStrategy = decoder.dateDecodingStrategy
    reader.dataDecodingStrategy = decoder.dataDecodingStrategy
    reader.keyDecodingStrategy = decoder.keyDecodingStrategy
    reader.nonConformingFloatDecodingStrategy = decoder.nonConformingFloatDecodingStrategy
    reader.userInfo = decoder.userInfo
    reader.userInfo[UnreadableKeys.userInfoKey] = unreadable
    return reader
  }
}

/// The keys whose values a lenient decode couldn't read (`KeyedDecodingContainer.lenient`), handed in through the
/// decoder's `userInfo` (`KeptJSONFile.save`).
public final class UnreadableKeys: @unchecked Sendable {
  public static let userInfoKey = CodingUserInfoKey(rawValue: "dew.unreadableKeys")!
  private let lock = NSLock()
  private var stored: Set<String> = []
  public init() {}
  public var keys: Set<String> { lock.withLock { stored } }
  func insert(_ key: String) { _ = lock.withLock { stored.insert(key) } }
}

extension KeyedDecodingContainer {
  /// The value at `key`, or nil when it's missing or this build can't read it (a newer Dew's enum value): the caller
  /// takes its default, and the next save keeps the stored value (`KeptJSONFile.save`).
  public func lenient<T: Decodable>(_ type: T.Type, forKey key: Key, in decoder: any Decoder) -> T? {
    guard contains(key) else { return nil }
    do { return try decodeIfPresent(type, forKey: key) } catch {
      (decoder.userInfo[UnreadableKeys.userInfoKey] as? UnreadableKeys)?.insert(key.stringValue)
      return nil
    }
  }
}
