import AppKit
import Foundation

/// Arc's `StorableSidebar.json` → workspaces and favorites, one to
/// one: each space becomes a workspace with its name and icon, its pinned tabs pinned and its unpinned ("Today") tabs
/// after them; the profile's Favorites become favorites; folders keep their path (`BrowserImportApplier` makes the top
/// one a folder and the ones in it dividers); the last tab of a split view goes to the side; easels become their share
/// URL.
///
/// Arc encodes Swift enums and dictionaries as alternating arrays (`[id, item, id, item…]`,
/// `{"custom": {"_0": {"directoryBasename": "Profile 1"}}}`); this parser walks the JSON loosely instead of decoding
/// into strict types so unknown item kinds are skipped rather than failing the whole import.
public enum ArcSidebarParser {
  struct Item {
    var id: String
    var title: String?
    var childrenIDs: [String]
    var data: [String: Any]
  }

  /// The sidebar of the spaces whose profile is `profileDirectoryName` ("Default", "Profile 1"…), nil when the file
  /// isn't an Arc sidebar.
  public static func sidebar(from data: Data, profileDirectoryName: String) -> ImportedSidebar? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let containers = (root["sidebar"] as? [String: Any])?["containers"] as? [Any],
          let container = containers.compactMap({ $0 as? [String: Any] }).first(where: { $0["spaces"] != nil && $0["items"] != nil })
    else { return nil }

    var items: [String: Item] = [:]
    for case let object as [String: Any] in container["items"] as? [Any] ?? [] {
      guard let id = object["id"] as? String else { continue }
      items[id] = Item(id: id, title: object["title"] as? String, childrenIDs: object["childrenIds"] as? [String] ?? [],
                       data: object["data"] as? [String: Any] ?? [:])
    }

    let topApps = container["topAppsContainerIDs"] as? [Any] ?? []
    var favoritesID: String?
    for index in stride(from: 0, to: topApps.count - 1, by: 2) where profileName(topApps[index]) == profileDirectoryName {
      favoritesID = topApps[index + 1] as? String
    }
    // Favorites are favorites: one page each, never in a folder or to the side.
    let favorites = favoritesID.flatMap { items[$0] }.map { favorites in
      tabs(favorites, items: items, pinned: true, folders: []).map { tab -> ImportedSessionTab in
        var tab = tab
        tab.folders = []
        tab.displayInSideView = false
        return tab
      }
    } ?? []

    var workspaces: [ImportedSessionWorkspace] = []
    var spaceIndex = 0
    for case let space as [String: Any] in container["spaces"] as? [Any] ?? [] {
      guard profileName(space["profile"]) == profileDirectoryName else { continue }
      let containerIDs = space["containerIDs"] as? [Any] ?? []
      var pinnedID: String?, unpinnedID: String?
      for index in stride(from: 0, to: containerIDs.count - 1, by: 2) {
        switch containerIDs[index] as? String {
        case "pinned": pinnedID = containerIDs[index + 1] as? String
        case "unpinned": unpinnedID = containerIDs[index + 1] as? String
        default: break
        }
      }
      guard pinnedID != nil || unpinnedID != nil else { continue }
      spaceIndex += 1
      let pinned = pinnedID.flatMap { items[$0] }.map { self.tabs($0, items: items, pinned: true, folders: []) } ?? []
      let unpinned = unpinnedID.flatMap { items[$0] }.map { self.tabs($0, items: items, pinned: false, folders: []) } ?? []
      let title = (space["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      workspaces.append(ImportedSessionWorkspace(title: title ?? "Arc Space \(spaceIndex)", icon: icon(space) ?? "\(min(spaceIndex, 50)).circle.fill",
                                                 tabs: pinned + unpinned))
    }
    return ImportedSidebar(workspaces: workspaces, favorites: favorites)
  }

  /// Counts for the summary ("3 spaces · 48 pinned · 6 favorites").
  public static func counts(from data: Data, profileDirectoryName: String) -> (spaces: Int, pinned: Int, favorites: Int)? {
    guard let sidebar = sidebar(from: data, profileDirectoryName: profileDirectoryName) else { return nil }
    return (sidebar.workspaces.count, sidebar.workspaces.reduce(0) { $0 + $1.tabs.filter(\.pinned).count }, sidebar.favorites.count)
  }

  /// `{"default": {}}` → "Default"; `{"custom": {"_0": {"directoryBasename": "Profile 1"}}}` → "Profile 1".
  static func profileName(_ value: Any?) -> String? {
    guard let object = value as? [String: Any] else { return nil }
    if object["default"] != nil { return "Default" }
    guard let custom = object["custom"] as? [String: Any] else { return nil }
    let data = custom["_0"] as? [String: Any] ?? custom
    return data["directoryBasename"] as? String
  }

  /// A single emoji or an SF Symbol name (`customInfo.iconType.icon` / `emoji_v2`), else nil.
  static func icon(_ space: [String: Any]) -> String? {
    guard let iconType = (space["customInfo"] as? [String: Any])?["iconType"] as? [String: Any] else { return nil }
    let candidate = (iconType["icon"] as? String) ?? (iconType["emoji_v2"] as? String) ?? (iconType["emoji"] as? String)
      ?? (iconType["emoji"] as? Int).flatMap { UInt32(exactly: $0) }.flatMap { Unicode.Scalar($0) }.map { String(Character($0)) }
    guard let candidate, !candidate.isEmpty else { return nil }
    return validIcon(candidate)
  }

  /// `candidate` when it's one emoji or an SF Symbol name.
  static func validIcon(_ candidate: String) -> String? {
    if candidate.isSingleEmoji { return candidate }
    return NSImage(systemSymbolName: candidate, accessibilityDescription: nil) != nil ? candidate : nil
  }

  static func tabs(_ item: Item, items: [String: Item], pinned: Bool, folders: [String]) -> [ImportedSessionTab] {
    var seen = Set<String>()
    return tabs(item, items: items, pinned: pinned, folders: folders, seen: &seen)
  }

  /// Each item once (`seen`) and at most 64 levels down: a damaged file whose `childrenIds` loop back (an item listing
  /// itself or one above it) or share items recursed without end.
  private static func tabs(_ item: Item, items: [String: Item], pinned: Bool, folders: [String], seen: inout Set<String>) -> [ImportedSessionTab] {
    guard folders.count < 64, seen.insert(item.id).inserted else { return [] }
    if let tab = item.data["tab"] as? [String: Any] {
      // Web pages only, as for Zen and Chrome's windows: Arc's own pages, Chrome's and extensions' stay behind.
      guard let urlString = tab["savedURL"] as? String, BrowserImporter.isImportableURL(urlString), let url = URL(string: urlString) else { return [] }
      let savedTitle = tab["savedTitle"] as? String
      let overridden = item.title.flatMap { $0.isEmpty || $0 == savedTitle ? nil : $0 }
      return [ImportedSessionTab(url: url, title: savedTitle, overriddenTitle: overridden, pinned: pinned, folders: folders)]
    }
    if let easel = item.data["easel"] as? [String: Any] {
      guard let easelID = easel["easelID"] as? String, let url = URL(string: "https://arc.net/e/\(easelID)") else { return [] }
      return [ImportedSessionTab(url: url, title: item.title ?? "Arc easel", overriddenTitle: item.title, pinned: pinned, folders: folders)]
    }
    let isContainer = item.data["itemContainer"] != nil
    let isSplit = item.data["splitView"] != nil
    guard isContainer || isSplit || item.data["list"] != nil else { return [] }
    // Containers (pinned/unpinned/favorites) and split views don't add a level; folders (lists) do.
    var nextFolders = folders
    if item.data["list"] != nil {
      let title = (item.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      nextFolders.append(title.isEmpty ? "Folder" : title)
    }
    var children: [ImportedSessionTab] = []
    for child in item.childrenIDs.compactMap({ items[$0] }) {
      children += tabs(child, items: items, pinned: pinned, folders: nextFolders, seen: &seen)
    }
    // Tabs directly in this folder come before those of its sub-folders (one level of nesting in Dew).
    let direct = children.filter { $0.folders == nextFolders }
    let nested = children.filter { $0.folders != nextFolders }
    children = direct + nested
    if isSplit, children.count > 1 { children[children.count - 1].displayInSideView = true }
    return children
  }
}
