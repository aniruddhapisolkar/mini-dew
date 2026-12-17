import Foundation

/// What imports found of other browsers' extensions from folders (developer mode's "Load unpacked"), for
/// `dew://unpacked-extensions` to list without opening any folder: macOS asks before an app reads a folder in Desktop,
/// Documents, Downloads or iCloud Drive, so only the import (after "Bring it over") and an Add read them. In the account's
/// data folder, on this Mac only (extensions from folders aren't synced), with each one's icon copied in.
public struct UnpackedExtensionsRecord: Codable, Equatable, Sendable {
  public struct Entry: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var folder: String
    /// The browser it came from ("Chrome").
    public var browser: String
    public var manifest: String?
    public var isEnabled: Bool
    /// Its icon's copy, a file name in the record's folder.
    public var icon: String?
    /// Dew loaded it from the page: only these are taken out of Dew when turned off there (one the person had already,
    /// or added another way, stays). Cleared once it leaves Dew's list, however it went.
    public var addedByDew: Bool
    /// The id Dew loaded it under, when Chrome gave the folder another one than the other browser's (its path read
    /// differently); nil: `id`.
    public var installedID: String?

    public init(id: String, name: String, folder: String, browser: String, manifest: String?, isEnabled: Bool,
                icon: String?, addedByDew: Bool = false, installedID: String? = nil) {
      self.id = id
      self.name = name
      self.folder = folder
      self.browser = browser
      self.manifest = manifest
      self.isEnabled = isEnabled
      self.icon = icon
      self.addedByDew = addedByDew
      self.installedID = installedID
    }

    /// The id it has (or would have) in Dew.
    public var dewID: String { installedID ?? id }
  }

  public var entries: [Entry] = []
  /// The page opened by itself after setup: it does that once.
  public var openedAfterSetup = false

  public init(entries: [Entry] = [], openedAfterSetup: Bool = false) {
    self.entries = entries
    self.openedAfterSetup = openedAfterSetup
  }

  /// Ones an import found, merged in: an entry already here takes the new name, folder, manifest and on/off, and keeps
  /// whether Dew added it (and under which id). Sorted by name.
  public mutating func merge(_ found: [Entry]) {
    for entry in found {
      if let i = entries.firstIndex(where: { $0.id == entry.id }) {
        let added = entries[i].addedByDew, installedID = entries[i].installedID
        entries[i] = entry
        entries[i].addedByDew = added
        entries[i].installedID = installedID
      } else {
        entries.append(entry)
      }
    }
    entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
}

/// `UnpackedExtensionsRecord` on disk: `record.json` and the icons' copies in one folder.
public struct UnpackedExtensionsStore: Sendable {
  public let directory: URL
  public init(directory: URL) { self.directory = directory }

  private var file: URL { directory.appendingPathComponent("record.json") }

  public func load() -> UnpackedExtensionsRecord {
    guard let data = try? Data(contentsOf: file),
          let record = try? JSONDecoder().decode(UnpackedExtensionsRecord.self, from: data) else { return UnpackedExtensionsRecord() }
    return record
  }

  public func save(_ record: UnpackedExtensionsRecord) {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    if let data = try? JSONEncoder().encode(record) { try? data.write(to: file, options: .atomic) }
  }

  public func iconURL(_ entry: UnpackedExtensionsRecord.Entry) -> URL? {
    entry.icon.map { directory.appendingPathComponent($0) }
  }

  /// An import's extensions from folders as entries, each icon copied in (the import has just read the folder: no new
  /// prompt).
  public func entries(_ found: [ImportedExtension], browser: String) -> [UnpackedExtensionsRecord.Entry] {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return found.compactMap { ext in
      guard let folder = ext.folder else { return nil }
      var icon: String?
      if let source = ext.iconFile {
        let name = "\(ext.id).\(source.pathExtension.isEmpty ? "png" : source.pathExtension.lowercased())"
        let copy = directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: copy)
        if (try? FileManager.default.copyItem(at: source, to: copy)) != nil { icon = name }
      }
      return UnpackedExtensionsRecord.Entry(id: ext.id, name: ext.name, folder: folder.path, browser: browser, manifest: ext.manifest,
                                            isEnabled: ext.isEnabled, icon: icon)
    }
  }
}

public extension UnpackedExtensionsRecord {
  /// What Dew added from the page, by the imported id: the id it's installed under.
  var owned: [String: String] {
    Dictionary(uniqueKeysWithValues: entries.filter(\.addedByDew).map { ($0.id, $0.dewID) })
  }

  /// Takes `owned` (the page's) as what Dew added; true when anything changed.
  @discardableResult
  mutating func setOwned(_ owned: [String: String]) -> Bool {
    let before = entries
    for i in entries.indices {
      let installed = owned[entries[i].id]
      entries[i].addedByDew = installed != nil
      entries[i].installedID = installed == entries[i].id ? nil : installed
    }
    return entries != before
  }

  /// Ones Dew added that aren't in Dew any more (uninstalled elsewhere): no longer Dew's, so Remove never takes out a
  /// copy loaded again another way. True when anything changed.
  @discardableResult
  mutating func forgetOwnershipNotIn(_ installed: Set<String>) -> Bool {
    var changed = false
    for i in entries.indices where entries[i].addedByDew && !installed.contains(entries[i].dewID) {
      entries[i].addedByDew = false
      entries[i].installedID = nil
      changed = true
    }
    return changed
  }
}

public extension UnpackedExtensionsRecord.Entry {
  /// As the import read it: what `ImportFolderExtensions` and the install's landing take.
  func imported(iconFile: URL?) -> ImportedExtension {
    ImportedExtension(id: id, name: name, iconFile: iconFile, manifest: manifest, isEnabled: isEnabled,
                      folder: URL(fileURLWithPath: folder, isDirectory: true))
  }
}
