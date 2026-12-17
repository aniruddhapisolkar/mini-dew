import Foundation
import Observation

/// What loading an imported extension's folder needs from the engine (the app: the extensions controller; tests: a fake).
@MainActor public protocol FolderExtensionLoading: AnyObject {
  /// Loads the folder as Chrome's "Load unpacked" does, with nothing shown; the id Chrome gave it, or Chrome's reason.
  func load(_ folder: URL) async -> Result<String, FolderExtensionLoadError>
  /// Takes out one this import loaded (its row unticked again).
  func remove(_ id: String) async -> Bool
  /// It's still a folder with a manifest (it can move or go between the import's read and the tick).
  func folderExists(_ folder: URL) -> Bool
  /// What's in Dew now: a load answering with one of these didn't add it, so unticking leaves it.
  func installedIDs() -> Set<String>
}

public extension FolderExtensionLoading {
  func installedIDs() -> Set<String> { [] }

  func folderExists(_ folder: URL) -> Bool {
    FileManager.default.fileExists(atPath: folder.appendingPathComponent("manifest.json").path)
  }
}

public struct FolderExtensionLoadError: Error, Equatable, Sendable {
  /// Chrome's words ("Manifest file is missing or unreadable"), or the engine's.
  public var reason: String
  public init(_ reason: String) { self.reason = reason }
}

/// Where one extension from a folder is.
public enum ImportFolderExtensionState: Equatable, Sendable {
  /// Not loaded (the default: code from a folder runs only when the person adds it).
  case offered
  case adding
  case added
  /// Added, and it didn't load: why, in Chrome's words. Add tries again.
  case failed(String)
  /// Turned off after it came in: being taken out again.
  case removing

  public var isTicked: Bool {
    switch self {
    case .adding, .added, .failed: return true
    case .offered, .removing: return false
    }
  }

  public var isBusy: Bool { self == .adding || self == .removing }
}

/// The other browsers' extensions from folders on the Mac (developer mode's "Load unpacked"), as `dew://unpacked-extensions`
/// lists them, one by one: Add loads that same folder in Dew, on in every workspace (off when it was off there),
/// with Chrome's grant of everything its manifest asks for, which the row lists (`lines`). Turning an added one off takes
/// it out of Dew again ("Uninstall it"), only when Dew added it (`ownedIDs`). Nothing is copied: the folder stays
/// the extension, as in the other browser (same id, so its native app still knows it); one that moves or goes away later
/// drops out at Dew's next start, as in Chrome.
@MainActor
@Observable
public final class ImportFolderExtensions {
  public struct Item: Identifiable, Equatable, Sendable {
    public var ext: ImportedExtension
    public var state: ImportFolderExtensionState
    /// What its manifest asks for, in Chrome's words.
    public var lines: [String]
    /// Lands on (in every workspace), or off (as in the other browser).
    public var landsOn: Bool
    public var id: String { ext.id }
    /// The folder's own name, shown under the extension's (its full path in the row's help).
    public var folderName: String { ext.folder?.lastPathComponent ?? "" }
  }

  public private(set) var items: [Item]
  public var addedCount: Int { items.filter { $0.state == .added }.count }
  public var isBusy: Bool { items.contains { $0.state.isBusy } }

  @ObservationIgnored let loader: any FolderExtensionLoading
  /// Before its load: the app sets where it lands; true when it lands on.
  @ObservationIgnored public var willLoad: @MainActor (ImportedExtension) -> Bool = { $0.isEnabled }
  /// It's in, under the id Chrome gave it (the same as the other browser's unless its folder's path reads differently).
  @ObservationIgnored public var didLoad: @MainActor (_ ext: ImportedExtension, _ id: String) -> Void = { _, _ in }
  /// It didn't load, or was taken out again: what `willLoad` set no longer applies.
  @ObservationIgnored public var didNotLoad: @MainActor (ImportedExtension) -> Void = { _ in }

  /// `installed`: Dew's list (shown added); `owned`: the ones Dew added from here, imported id → the id it's installed
  /// under (taken out when turned off).
  public init(extensions: [ImportedExtension], loader: any FolderExtensionLoading, installed: Set<String> = [],
              owned: [String: String] = [:],
              lines: (ImportedExtension) -> [String] = { $0.manifest.map(ExtensionPermissionMessages.lines(forManifest:)) ?? [] }) {
    items = extensions.filter(\.isFromFolder).map {
      Item(ext: $0, state: installed.contains(owned[$0.id] ?? $0.id) ? .added : .offered, lines: lines($0), landsOn: $0.isEnabled)
    }
    self.loader = loader
    for (id, installedID) in owned where installed.contains(installedID) { loadedIDs[id] = installedID }
  }

  /// The ones Dew added from here: imported id → the id it's installed under.
  public var owned: [String: String] { loadedIDs }
  /// The ones Dew added from here (by the id they were imported under).
  public var ownedIDs: Set<String> { Set(loadedIDs.keys) }
  /// The id `id` has in Dew (another when Chrome gave its folder another).
  public func installedID(of id: String) -> String { loadedIDs[id] ?? id }
  /// Added from here, so turning it off takes it out of Dew; an added one that isn't stays as it is.
  public func canTurnOff(_ id: String) -> Bool { loadedIDs[id] != nil }
  /// After each Add or turn-off settles (the app saves `ownedIDs`).
  @ObservationIgnored public var didChange: @MainActor () -> Void = {}

  /// Dew's list changed elsewhere (the Extensions manager, another window's page): one gone from Dew is offered again,
  /// one that came in another way shows added (not Dew's to take out).
  public func reconcile(installed: Set<String>) {
    var dropped = false
    for i in items.indices where !items[i].state.isBusy {
      let id = loadedIDs[items[i].id] ?? items[i].id
      if installed.contains(id), items[i].state == .offered {
        items[i].state = .added
      } else if !installed.contains(id), items[i].state == .added {
        items[i].state = .offered
        dropped = loadedIDs.removeValue(forKey: items[i].id) != nil || dropped
      }
    }
    if dropped { didChange() } // no longer Dew's: saved, so a copy loaded again another way is never taken out
  }


  /// The row's button: Add loads it (again, after a failure); on an added one Dew added from here, takes it out again. A
  /// row still adding or being taken out waits.
  public func toggle(_ id: String) async {
    guard let index = items.firstIndex(where: { $0.id == id }), !items[index].state.isBusy else { return }
    switch items[index].state {
    case .offered: await add(index)
    case .added: await remove(index)
    case .failed: await add(index) // Add again: the folder may be back
    case .adding, .removing: break
    }
    didChange()
  }

  private func add(_ index: Int) async {
    let ext = items[index].ext
    guard let folder = ext.folder, loader.folderExists(folder) else {
      items[index].state = .failed("Its folder isn't there any more")
      return
    }
    items[index].state = .adding
    items[index].landsOn = willLoad(ext)
    let before = loader.installedIDs()
    switch await loader.load(folder) {
    case .success(let id) where before.contains(id):
      // Already in Dew under that id (the person's own copy): shown added, but it isn't this import's to take out, and
      // where it lands stays theirs.
      didNotLoad(ext)
      items[index].state = .added
    case .success(let id):
      if id != ext.id { didNotLoad(ext) } // a different id: what was set for this one doesn't apply
      items[index].state = .added
      didLoad(ext, id)
      loadedIDs[ext.id] = id
    case .failure(let error):
      items[index].state = .failed(Self.sentence(error.reason))
      didNotLoad(ext)
    }
  }

  @ObservationIgnored private var loadedIDs: [String: String] = [:]

  private func remove(_ index: Int) async {
    let ext = items[index].ext
    guard let id = loadedIDs[ext.id] else { return } // not Dew's from here (already in Dew): it stays, added
    items[index].state = .removing
    if await loader.remove(id) {
      items[index].state = .offered
      loadedIDs[ext.id] = nil
      didNotLoad(ext)
    } else {
      items[index].state = .added
    }
  }

  /// Chrome's reason as the row's sentence; the engine's own errors say only that it didn't load.
  static func sentence(_ reason: String) -> String {
    let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
    let engineErrors = ["", "load failed", "engine gone", "extension management unavailable"]
    guard !engineErrors.contains(reason) else { return "Couldn't load it" }
    return reason.hasSuffix(".") ? String(reason.dropLast()) : reason
  }
}
