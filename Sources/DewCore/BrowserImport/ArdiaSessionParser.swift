import Foundation

/// Ardia's own `session.json` (beside its engine's `Chromium` folder) → workspaces and favorites, as Arc's sidebar is read
/// (`ArcSidebarParser`). Ardia keeps its tabs there, not in Chromium's sessions (its engine's `SessionService` tracks
/// none of its windows).
///
/// What Ardia calls a profile is Arc's space: a name, an icon and its own sidebar, its data in an engine profile folder
/// (`Default` for the profile `default`, else `Profile <id>`; `dataId` names another profile's folder when several
/// share one, as Ardia's import of Arc's spaces makes). So the profiles whose folder is the one being imported become
/// workspaces, in Ardia's order: pinned rows → pinned pages, pinned groups → pinned folders (a group in a group a
/// divider, by its path), open tabs → pages, open groups → folders, the last pane of a split view → the side page.
/// Top Apps tiles (Arc's favorites) → favorites: those of the profile that owns the folder and of the profiles sharing
/// Top Apps with it (Ardia mirrors them into each, `pinKey` naming the original), once each; a tile folder's tiles
/// are favorites in its place (Dew's favorites have no folders). Another profile on that data keeps Top Apps of its own:
/// Dew has one set of favorites per profile, so those come as pinned pages in a "More favorites" folder at the top of its
/// workspace, as favorites past the favorite places do. A profile with no open
/// window keeps its pins in `parkedPins`: they come over the same way.
///
/// Read loosely (unknown fields ignored, rows Ardia itself would drop skipped) so a newer Ardia still imports.
/// Ardia's source: `apps/browser/src/state/session/savedSession.ts` and `state/browser/types.ts`
/// (github.com/ardia-browser/ardia, version 11 of the document).
public enum ArdiaSessionParser {
  /// The engine profile folder of `profileID` ("Default", "Profile work"…).
  static func folder(of profileID: String, profiles: [String: [String: Any]]) -> String {
    let data = (profiles[profileID]?["dataId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? profileID
    return data == "default" ? "Default" : "Profile \(data)"
  }

  struct Document {
    var profiles: [String: [String: Any]]
    var order: [String]

    init?(_ data: Data) {
      guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let profiles = root["profiles"] as? [String: Any] else { return nil }
      var byID: [String: [String: Any]] = [:]
      for (id, value) in profiles {
        guard let profile = value as? [String: Any], profile["name"] is String, !id.hasPrefix("incognito") else { continue }
        byID[id] = profile
      }
      self.profiles = byID
      let listed = (root["profileOrder"] as? [Any] ?? []).compactMap { $0 as? String }.filter { byID[$0] != nil }
      order = listed + byID.keys.filter { !listed.contains($0) }.sorted()
      self.root = root
    }

    let root: [String: Any]

    func profiles(in folderName: String) -> [String] {
      order.filter { ArdiaSessionParser.folder(of: $0, profiles: profiles) == folderName }
    }

    /// The profile whose own folder it is, else the first sharing it.
    func owner(of folderName: String) -> String? {
      let ids = profiles(in: folderName)
      return ids.first { ArdiaSessionParser.folder(of: $0, profiles: [:]) == folderName } ?? ids.first
    }

    func name(_ id: String) -> String? {
      (profiles[id]?["name"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }
  }

  /// Ardia's names for its engine profile folders ("Default" → "Personal"): the name of the profile that owns each.
  public static func profileNames(from data: Data) -> [String: String] {
    guard let document = Document(data) else { return [:] }
    var names: [String: String] = [:]
    for id in document.order {
      let folder = folder(of: id, profiles: document.profiles)
      guard names[folder] == nil, let owner = document.owner(of: folder), let name = document.name(owner) else { continue }
      names[folder] = name
    }
    return names
  }

  /// One tab as it stands in the sidebar: from a window, or a parked pin.
  struct Entry {
    var key: String
    var profileID: String
    var url: String
    var pinnedURL: String?
    var title: String
    var customTitle: String?
    /// "tile", "row" or nil (an open tab).
    var pin: String?
    var groupID: String?
    var side = false
  }

  /// The sidebar of the profiles whose data is `profileDirectoryName` ("Default", "Profile work"), nil when the file
  /// isn't Ardia's session.
  public static func sidebar(from data: Data, profileDirectoryName: String) -> ImportedSidebar? {
    guard let document = Document(data) else { return nil }
    let root = document.root
    let wanted = document.profiles(in: profileDirectoryName)
    guard !wanted.isEmpty else { return ImportedSidebar(workspaces: [], favorites: []) }

    var groups: [String: [String: Any]] = [:]
    for case let group as [String: Any] in root["groups"] as? [Any] ?? [] {
      if let id = group["id"] as? String { groups[id] = group }
    }
    var tabs: [String: [String: Any]] = [:]
    for case let tab as [String: Any] in root["tabs"] as? [Any] ?? [] {
      if let id = tab["id"] as? String, tab["url"] is String, tab["profileId"] is String { tabs[id] = tab }
    }
    // The last pane of each split view goes to the side (a pane may be a stack of two).
    var sideTabs = Set<String>()
    for case let split as [String: Any] in root["splits"] as? [Any] ?? [] {
      let ids = (split["slots"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }.flatMap { slot -> [String] in
        if let id = slot["tabId"] as? String { return [id] }
        return (slot["stack"] as? [Any] ?? []).compactMap { $0 as? String }
      }
      if ids.count > 1, let last = ids.last { sideTabs.insert(last) }
    }

    // Windows in Ardia's order; each lists its tabs in sidebar order (tiles, then pinned rows and groups, then the rest).
    var windows: [String: [String: Any]] = [:]
    var windowIDs: [String] = []
    for case let window as [String: Any] in root["windows"] as? [Any] ?? [] {
      guard let id = window["id"] as? String else { continue }
      windows[id] = window
      windowIDs.append(id)
    }
    let windowOrder = (root["windowOrder"] as? [Any] ?? []).compactMap { $0 as? String }.filter { windows[$0] != nil }
    windowIDs = windowOrder + windowIDs.filter { !windowOrder.contains($0) }

    var entries: [String: [Entry]] = [:]
    for windowID in windowIDs {
      for case let id as String in windows[windowID]?["tabIds"] as? [Any] ?? [] {
        guard let tab = tabs[id], let profileID = tab["profileId"] as? String, wanted.contains(profileID) else { continue }
        let groupID = innermostGroup(of: id, groups: groups)
        entries[profileID, default: []].append(entry(tab, id: id, profileID: profileID, groupID: groupID, side: sideTabs.contains(id)))
      }
    }
    // A profile with no window open keeps its pins aside (`parkedPins`): its tabs carry their group's id.
    if let parked = root["parkedPins"] as? [String: Any] {
      for profileID in wanted where entries[profileID] == nil {
        guard let park = parked[profileID] as? [String: Any] else { continue }
        for case let group as [String: Any] in park["groups"] as? [Any] ?? [] {
          guard let id = group["id"] as? String else { continue }
          var group = group
          group["pinned"] = true
          groups[id] = group
        }
        for case let tab as [String: Any] in park["tabs"] as? [Any] ?? [] {
          guard tab["url"] is String else { continue }
          let id = tab["id"] as? String ?? UUID().uuidString
          entries[profileID, default: []].append(entry(tab, id: id, profileID: profileID, groupID: tab["groupId"] as? String))
        }
      }
    }

    // Top Apps: the owner's tiles, then those of profiles sharing them with it (mirrors of one tile share a key).
    let owner = document.owner(of: profileDirectoryName) ?? wanted[0]
    let ownerShares = document.profiles[owner]?["shareTopApps"] as? Bool == true
    func sharesOwnersTopApps(_ profileID: String) -> Bool {
      profileID == owner || (ownerShares && document.profiles[profileID]?["shareTopApps"] as? Bool == true)
    }
    var favoriteKeys = Set<String>()
    var favorites: [ImportedSessionTab] = []
    for profileID in wanted where sharesOwnersTopApps(profileID) {
      for item in entries[profileID] ?? [] where item.pin == "tile" {
        guard favoriteKeys.insert(item.key).inserted, let tab = sessionTab(item, folders: []) else { continue }
        favorites.append(tab)
      }
    }

    var workspaces: [ImportedSessionWorkspace] = []
    for (index, profileID) in wanted.enumerated() {
      var unnamed: [String: String] = [:]
      var seenPins = Set<String>()
      var pinned: [ImportedSessionTab] = []
      var open: [ImportedSessionTab] = []
      if !sharesOwnersTopApps(profileID) {
        var tileKeys = Set<String>()
        for item in entries[profileID] ?? [] where item.pin == "tile" && tileKeys.insert(item.key).inserted {
          if let tab = sessionTab(item, folders: ["More favorites"]) { pinned.append(tab) }
        }
      }
      for item in entries[profileID] ?? [] where item.pin != "tile" {
        let path = groupPath(item.groupID, groups: groups, unnamed: &unnamed)
        let isRow = item.pin == "row" || item.groupID.map { groups[$0]?["pinned"] as? Bool == true } == true
        // A pin shows in every window the profile has open: once is enough.
        if isRow, !seenPins.insert(item.key).inserted { continue }
        guard var tab = sessionTab(item, pinned: isRow, folders: path.names) else { continue }
        tab.folderIsUnnamed = path.unnamed
        if isRow { pinned.append(tab) } else { open.append(tab) }
      }
      let icon = (document.profiles[profileID]?["icon"] as? String).flatMap { $0.isEmpty ? nil : ArcSidebarParser.validIcon($0) }
      workspaces.append(ImportedSessionWorkspace(title: document.name(profileID) ?? "Ardia profile \(index + 1)",
                                                 icon: icon ?? "\(min(index + 1, 50)).circle.fill", tabs: pinned + open))
    }
    return ImportedSidebar(workspaces: workspaces, favorites: favorites)
  }

  private static func entry(_ tab: [String: Any], id: String, profileID: String, groupID: String?, side: Bool = false) -> Entry {
    let pin = (tab["pin"] as? [String: Any])?["as"] as? String
    let key = (tab["pinKey"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
    func text(_ name: String) -> String? { (tab[name] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    return Entry(key: key, profileID: profileID, url: tab["url"] as? String ?? "", pinnedURL: text("pinnedUrl"),
                 title: tab["title"] as? String ?? "", customTitle: text("customTitle"),
                 pin: pin == "tile" || pin == "row" ? pin : nil, groupID: groupID, side: side)
  }

  /// A pin opens at its pinned address, as Ardia brings it back; an open tab at its page. A pin that had moved on from
  /// its address leaves that page's title behind (the page names itself once it loads); a custom name stays. Nil for a
  /// page Dew can't open.
  private static func sessionTab(_ item: Entry, pinned: Bool = true, folders: [String]) -> ImportedSessionTab? {
    let address = item.pin != nil ? (item.pinnedURL ?? item.url) : item.url
    guard BrowserImporter.isImportableURL(address), let url = URL(string: address) else { return nil }
    let title = item.title.isEmpty || address != item.url ? nil : item.title
    return ImportedSessionTab(url: url, title: title, overriddenTitle: item.customTitle,
                              pinned: pinned, folders: folders, displayInSideView: item.side)
  }

  /// The deepest group holding `tabID` (a group's tabs include those of the groups inside it).
  private static func innermostGroup(of tabID: String, groups: [String: [String: Any]]) -> String? {
    let holding = groups.filter { ($0.value["tabIds"] as? [Any] ?? []).contains { $0 as? String == tabID } }.map(\.key)
    return holding.max { depth($0, groups: groups) < depth($1, groups: groups) }
  }

  private static func depth(_ id: String, groups: [String: [String: Any]]) -> Int {
    var depth = 0
    var current = groups[id]?["parentId"] as? String
    var seen: Set<String> = [id]
    while let parent = current, seen.insert(parent).inserted, let group = groups[parent] {
      depth += 1
      current = group["parentId"] as? String
    }
    return depth
  }

  /// The names of a group and the groups around it, outermost first; a group without a name is "Group N" in its
  /// profile (`unnamed` is set when the folder Dew makes, the outermost, has no name of its own).
  private static func groupPath(_ id: String?, groups: [String: [String: Any]],
                                unnamed names: inout [String: String]) -> (names: [String], unnamed: Bool) {
    guard let id else { return ([], false) }
    var chain: [String] = []
    var current: String? = id
    while let groupID = current, !chain.contains(groupID), let group = groups[groupID] {
      chain.insert(groupID, at: 0)
      current = group["parentId"] as? String
    }
    var unnamedOuter = false
    let path = chain.enumerated().map { index, groupID -> String in
      let name = (groups[groupID]?["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !name.isEmpty { return name }
      if index == 0 { unnamedOuter = true }
      if let given = names[groupID] { return given }
      let given = "Group \(names.count + 1)"
      names[groupID] = given
      return given
    }
    return (path, unnamedOuter)
  }
}
