import Foundation

/// Zen's sidebar → workspaces and favorites, one to one: each space becomes a workspace with its name and icon, its
/// pinned tabs pinned and its other tabs after them; essentials become favorites; folders keep their path (the top one a
/// folder, the ones in it dividers); the last tab of a split view goes to the side.
///
/// Zen (1.18+) keeps its sidebar in `<profile>/zen-sessions.jsonlz4` (`ZenSessionManager.sys.mjs`): `spaces` (`uuid`,
/// `name`, `icon`, `position`), `tabs` (Firefox session tabs plus `zenWorkspace`, `zenEssential`, `zenSyncId`,
/// `zenStaticLabel`, `zenIsEmpty`, `groupId`), `folders` (`id`, `name`, `parentId`, `splitViewGroup`) and
/// `splitViewData` (`groupId`, `tabs`: tab ids). Older builds kept the same keys on each window of Firefox's session
/// file.
public enum ZenSessionParser {
  /// The sidebar file and its backups, newest kind first.
  public static func sidebarFiles(profile: URL) -> [URL] {
    let fm = FileManager.default
    let backups = profile.appendingPathComponent("zen-sessions-backup", isDirectory: true)
    let dated = ((try? fm.contentsOfDirectory(atPath: backups.path)) ?? [])
      .filter { $0.hasPrefix("zen-sessions-") && $0.hasSuffix(".jsonlz4") }
      .sorted(by: >)
      .map { backups.appendingPathComponent($0) }
    return ([profile.appendingPathComponent("zen-sessions.jsonlz4"), backups.appendingPathComponent("clean.jsonlz4")] + dated
      + [backups.appendingPathComponent("recovery.baklz4")])
      .filter { fm.fileExists(atPath: $0.path) }
  }

  /// The profile's sidebar from the first readable file with spaces (`zen-sessions.jsonlz4`, its backups, then the
  /// Firefox session file of older builds). Nil when none has any.
  public static func sidebar(profile: URL) throws -> ImportedSidebar? {
    var lastError: Error?
    for file in sidebarFiles(profile: profile) {
      do {
        if let sidebar = try sidebar(fileData: ImportFileAccess.readData(file)) { return sidebar }
      } catch {
        lastError = error
      }
    }
    if let file = FirefoxImportReader.sessionFile(profile: profile),
       let json = MozLz4.decode(try ImportFileAccess.readData(file)),
       let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] {
      for window in root["windows"] as? [[String: Any]] ?? [] {
        if let sidebar = sidebar(from: window) { return sidebar }
      }
    }
    if let lastError { throw lastError }
    return nil
  }

  /// A mozLz4 `zen-sessions` file.
  public static func sidebar(fileData: Data) throws -> ImportedSidebar? {
    guard let json = MozLz4.decode(fileData), let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else {
      throw BrowserImportError.unreadable("Zen's sidebar file is not a mozLz4 JSON file")
    }
    return sidebar(from: root)
  }

  /// The decoded sidebar object (or a session window with the same keys). Nil without spaces.
  public static func sidebar(from object: [String: Any]) -> ImportedSidebar? {
    let rawSpaces = (object["spaces"] as? [[String: Any]] ?? []).enumerated()
      .sorted { lhs, rhs in
        let l = lhs.element["position"] as? Double ?? Double(lhs.offset), r = rhs.element["position"] as? Double ?? Double(rhs.offset)
        return l == r ? lhs.offset < rhs.offset : l < r
      }
      .map(\.element)
    guard !rawSpaces.isEmpty else { return nil }

    struct Folder { var name: String; var parentID: String?; var isSplit: Bool }
    var folders: [String: Folder] = [:]
    for folder in object["folders"] as? [[String: Any]] ?? [] {
      guard let id = folder["id"] as? String else { continue }
      folders[id] = Folder(name: (folder["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Folder",
                           parentID: folder["parentId"] as? String, isSplit: folder["splitViewGroup"] as? Bool ?? false)
    }
    var splitGroups: [String: [String]] = [:]
    for split in object["splitViewData"] as? [[String: Any]] ?? [] {
      guard let groupID = split["groupId"] as? String else { continue }
      splitGroups[groupID] = split["tabs"] as? [String] ?? []
    }
    /// Folder names from the outermost down (a split view's group isn't a folder: its parent is).
    func path(_ groupID: String?) -> [String] {
      var names: [String] = []
      var current = groupID
      var guardCount = 0
      while let id = current, let folder = folders[id], guardCount < 16 {
        if !folder.isSplit && splitGroups[id] == nil { names.insert(folder.name, at: 0) }
        current = folder.parentID
        guardCount += 1
      }
      return names
    }

    var tabsBySpace: [String: [ImportedSessionTab]] = [:]
    var favorites: [ImportedSessionTab] = []
    let firstSpaceID = rawSpaces.first?["uuid"] as? String ?? ""
    let spaceIDs = Set(rawSpaces.compactMap { $0["uuid"] as? String })
    var seen = Set<String>()
    for tab in object["tabs"] as? [[String: Any]] ?? [] {
      if tab["zenIsEmpty"] as? Bool == true || tab["zenIsGlance"] as? Bool == true { continue }
      if let syncID = tab["zenSyncId"] as? String {
        guard seen.insert(syncID).inserted else { continue }
      }
      let entries = tab["entries"] as? [[String: Any]] ?? []
      guard !entries.isEmpty else { continue }
      let index = min(max((tab["index"] as? Int ?? entries.count) - 1, 0), entries.count - 1)
      guard let urlString = entries[index]["url"] as? String, BrowserImporter.isImportableURL(urlString),
            let url = URL(string: urlString) else { continue }
      let title = (entries[index]["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      let label = (tab["zenStaticLabel"] as? String).flatMap { $0.isEmpty || $0 == title ? nil : $0 }
      if tab["zenEssential"] as? Bool == true {
        favorites.append(ImportedSessionTab(url: url, title: title, overriddenTitle: label, pinned: true))
        continue
      }
      let groupID = tab["groupId"] as? String
      var imported = ImportedSessionTab(url: url, title: title, overriddenTitle: label, pinned: tab["pinned"] as? Bool ?? false,
                                        folders: path(groupID))
      if let groupID, let order = splitGroups[groupID], order.count > 1, let syncID = tab["zenSyncId"] as? String, syncID == order.last {
        imported.displayInSideView = true
      }
      let space = (tab["zenWorkspace"] as? String).flatMap { spaceIDs.contains($0) ? $0 : nil } ?? firstSpaceID
      tabsBySpace[space, default: []].append(imported)
    }

    var workspaces: [ImportedSessionWorkspace] = []
    for (index, space) in rawSpaces.enumerated() {
      let id = space["uuid"] as? String ?? ""
      let tabs = tabsBySpace[id] ?? []
      let name = (space["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Zen Space \(index + 1)"
      // Pinned tabs first (Zen shows them above the others), each list in its own order.
      workspaces.append(ImportedSessionWorkspace(title: name, icon: icon(space["icon"] as? String) ?? "\(min(index + 1, 50)).circle.fill",
                                                 tabs: tabs.filter(\.pinned) + tabs.filter { !$0.pinned }))
    }
    return ImportedSidebar(workspaces: workspaces, favorites: favorites)
  }

  /// An emoji as is; Zen's own icons (`chrome://browser/skin/zen-icons/selectable/<name>.svg`) as the closest SF Symbol.
  static func icon(_ value: String?) -> String? {
    guard let value, !value.isEmpty else { return nil }
    if !value.contains("/") { return ArcSidebarParser.validIcon(value) }
    let name = (value as NSString).lastPathComponent.replacingOccurrences(of: ".svg", with: "")
    guard let symbol = selectableIcons[name] else { return nil }
    return ArcSidebarParser.validIcon(symbol)
  }

  static let selectableIcons: [String: String] = [
    "airplane": "airplane", "basket": "basket.fill", "bed": "bed.double.fill", "bell": "bell.fill", "book": "book.fill",
    "bookmark": "bookmark.fill", "briefcase": "briefcase.fill", "brush": "paintbrush.fill", "bug": "ant.fill",
    "build": "hammer.fill", "cafe": "cup.and.saucer.fill", "call": "phone.fill", "card": "creditcard.fill",
    "chat": "bubble.left.fill", "checkbox": "checkmark.square.fill", "circle": "circle.fill", "cloud": "cloud.fill",
    "code": "chevron.left.forwardslash.chevron.right", "coins": "dollarsign.circle.fill", "construct": "wrench.and.screwdriver.fill",
    "cutlery": "fork.knife", "eye": "eye.fill", "fast-food": "takeoutbag.and.cup.and.straw.fill", "fish": "fish.fill",
    "flag": "flag.fill", "flame": "flame.fill", "flask": "flask.fill", "folder": "folder.fill",
    "game-controller": "gamecontroller.fill", "globe": "globe", "globe-1": "globe.americas.fill", "grid-2x2": "square.grid.2x2.fill",
    "grid-3x3": "square.grid.3x3.fill", "heart": "heart.fill", "image": "photo.fill", "inbox": "tray.fill", "key": "key.fill",
    "layers": "square.3.layers.3d", "leaf": "leaf.fill", "lightning": "bolt.fill", "location": "location.fill",
    "lock-closed": "lock.fill", "mail": "envelope.fill", "map": "map.fill", "megaphone": "megaphone.fill", "moon": "moon.fill",
    "music": "music.note", "navigate": "location.north.fill", "page": "doc.fill", "palette": "paintpalette.fill",
    "paw": "pawprint.fill", "people": "person.2.fill", "planet": "globe.europe.africa.fill", "present": "gift.fill",
    "rocket": "paperplane.fill", "school": "graduationcap.fill", "shapes": "square.on.circle.fill", "shirt": "tshirt.fill",
    "square": "square.fill", "squares": "square.on.square", "star": "star.fill", "star-1": "star.fill",
    "stats-chart": "chart.bar.fill", "sun": "sun.max.fill", "tada": "party.popper.fill", "terminal": "terminal.fill",
    "ticket": "ticket.fill", "time": "clock.fill", "trash": "trash.fill", "triangle": "triangle.fill", "video": "video.fill",
    "volume-high": "speaker.wave.3.fill", "wallet": "wallet.pass.fill", "warning": "exclamationmark.triangle.fill",
    "water": "drop.fill", "weight": "dumbbell.fill",
  ]
}
