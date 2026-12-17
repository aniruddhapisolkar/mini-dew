import Foundation

/// Chromium "SNSS" session files (`<profile>/Sessions/Session_<time>`): a stream of commands
/// (`components/sessions/core/session_service_commands.cc`), read with bounds checks, honoring tab order, the selected
/// navigation, pinned state and closed tabs/windows (not the last navigation seen, and closed tabs stay closed). Tab
/// groups and split views (Chrome 13x+) come along: a group's tabs keep its name (`Tab.group`), and a split view's tabs
/// its id (`Tab.split`).
public enum ChromeSessionParser {
  enum Command: UInt8 {
    case setTabWindow = 0
    case setTabIndexInWindow = 2
    case updateTabNavigation = 6
    case setSelectedNavigationIndex = 7
    case setWindowType = 9
    case setPinnedState = 12
    case tabClosed = 16
    case windowClosed = 17
    case setTabGroup = 25
    case setTabGroupMetadata2 = 27
    case setSplitTab = 36
  }

  public struct Tab: Equatable, Sendable {
    public var url: String
    public var title: String
    public var pinned: Bool
    /// The tab group's name ("Group N" in the window when it has none), nil outside a group.
    public var group: String?
    /// The split view the tab is half of, nil outside one.
    public var split: String?
    /// The group has a name of its own (not "Group N").
    public var groupIsNamed: Bool

    public init(url: String, title: String, pinned: Bool, group: String? = nil, split: String? = nil, groupIsNamed: Bool = true) {
      self.url = url
      self.title = title
      self.pinned = pinned
      self.group = group
      self.split = split
      self.groupIsNamed = groupIsNamed
    }
  }

  /// Latest session file of a profile (`Sessions/Session_*`, or the pre-2021 `Current Session` / `Last Session`).
  public static func latestSessionFile(profile: URL) -> URL? {
    let fm = FileManager.default
    let sessions = profile.appendingPathComponent("Sessions", isDirectory: true)
    if let names = try? fm.contentsOfDirectory(atPath: sessions.path) {
      let candidates = names.filter { $0.hasPrefix("Session_") }
        .map { sessions.appendingPathComponent($0) }
        .sorted { lhs, rhs in
          let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
          let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
          return l == r ? lhs.lastPathComponent < rhs.lastPathComponent : l < r
        }
      if let latest = candidates.last { return latest }
    }
    for legacy in ["Current Session", "Last Session"] {
      let url = profile.appendingPathComponent(legacy)
      if fm.fileExists(atPath: url.path) { return url }
    }
    return nil
  }

  /// Windows (in first-seen order) with their open tabs (in tab-strip order). Nil if not an SNSS file.
  public static func parse(_ data: Data) -> [[Tab]]? {
    var reader = ByteReader(bytes: [UInt8](data))
    guard reader.bytes.count >= 8, reader.bytes[0..<4].elementsEqual("SNSS".utf8) else { return nil }
    reader.offset = 8

    var windowOrder: [Int32] = []
    var tabWindow: [Int32: Int32] = [:]
    var tabOrder: [Int32] = []
    var tabIndex: [Int32: Int32] = [:]
    var navigations: [Int32: [Int32: (url: String, title: String)]] = [:]
    var lastNavigation: [Int32: Int32] = [:]
    var selectedNavigation: [Int32: Int32] = [:]
    var pinned: Set<Int32> = []
    var closedTabs: Set<Int32> = []
    var closedWindows: Set<Int32> = []
    var skippedWindows: Set<Int32> = []
    var tabGroup: [Int32: String] = [:]
    var groupTitle: [String: String] = [:]
    var tabSplit: [Int32: String] = [:]

    while let size = reader.uint16(), size > 0 {
      guard let payload = reader.take(Int(size)), let id = payload.first else { break }
      var body = ByteReader(bytes: Array(payload.dropFirst()))
      guard let command = Command(rawValue: id) else { continue }
      switch command {
      case .setTabWindow:
        guard let window = body.int32(), let tab = body.int32() else { continue }
        if !windowOrder.contains(window) { windowOrder.append(window) }
        if tabWindow[tab] == nil { tabOrder.append(tab) }
        tabWindow[tab] = window
        closedTabs.remove(tab)
      case .setTabIndexInWindow:
        guard let tab = body.int32(), let index = body.int32() else { continue }
        tabIndex[tab] = index
      case .updateTabNavigation:
        // Pickle: payload size, tab id, navigation index, URL (std::string), title (std::u16string), …
        guard body.int32() != nil, let tab = body.int32(), let index = body.int32(), let url = body.pickleString() else { continue }
        let title = body.pickleString16() ?? ""
        navigations[tab, default: [:]][index] = (url, title)
        lastNavigation[tab] = index
      case .setSelectedNavigationIndex:
        guard let tab = body.int32(), let index = body.int32() else { continue }
        selectedNavigation[tab] = index
      case .setWindowType:
        guard let window = body.int32(), let type = body.int32() else { continue }
        if type == 3 { skippedWindows.insert(window) } else { skippedWindows.remove(window) } // 3 = DevTools
      case .setPinnedState:
        guard let tab = body.int32(), let flag = body.uint8() else { continue }
        if flag != 0 { pinned.insert(tab) } else { pinned.remove(tab) }
      case .tabClosed:
        guard let tab = body.int32() else { continue }
        closedTabs.insert(tab)
      case .windowClosed:
        guard let window = body.int32() else { continue }
        closedWindows.insert(window)
      case .setTabGroup, .setSplitTab:
        // Tab id, padding, a 128-bit token (two uint64), whether the tab is in one.
        guard let tab = body.int32(), body.take(4) != nil, let token = body.take(16), let member = body.uint8() else { continue }
        let key = token.map { String(format: "%02x", $0) }.joined()
        if command == .setTabGroup {
          tabGroup[tab] = member != 0 ? key : nil
        } else {
          tabSplit[tab] = member != 0 ? key : nil
        }
      case .setTabGroupMetadata2:
        // Pickle: payload size, the group's token, its title (UTF-16), color, …
        guard body.int32() != nil, let token = body.take(16), let title = body.pickleString16() else { continue }
        groupTitle[token.map { String(format: "%02x", $0) }.joined()] = title.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }

    var windows: [[Tab]] = []
    for window in windowOrder where !closedWindows.contains(window) && !skippedWindows.contains(window) {
      let tabs = tabOrder.enumerated()
        .filter { tabWindow[$0.element] == window && !closedTabs.contains($0.element) }
        .sorted { (tabIndex[$0.element] ?? Int32($0.offset), $0.offset) < (tabIndex[$1.element] ?? Int32($1.offset), $1.offset) }
        .compactMap { _, tab -> Tab? in
          guard let entries = navigations[tab] else { return nil }
          let index = selectedNavigation[tab].flatMap { entries[$0] != nil ? $0 : nil } ?? lastNavigation[tab]
          guard let index, let entry = entries[index] else { return nil }
          return Tab(url: entry.url, title: entry.title, pinned: pinned.contains(tab), group: tabGroup[tab], split: tabSplit[tab])
        }
      // Groups by name; an unnamed one is "Group N" in its window, in tab-strip order.
      var names: [String: String] = [:]
      var unnamed = 0
      let named = tabs.map { tab -> Tab in
        guard let key = tab.group else { return tab }
        var tab = tab
        let title = groupTitle[key] ?? ""
        tab.groupIsNamed = !title.isEmpty
        if let name = names[key] {
          tab.group = name
        } else if !title.isEmpty {
          names[key] = title
          tab.group = title
        } else {
          unnamed += 1
          names[key] = "Group \(unnamed)"
          tab.group = names[key]
        }
        return tab
      }
      if !named.isEmpty { windows.append(named) }
    }
    return windows
  }
}

/// Little-endian cursor over bytes (Chromium pickles are 4-byte aligned).
struct ByteReader {
  var bytes: [UInt8]
  var offset = 0

  mutating func take(_ count: Int) -> ArraySlice<UInt8>? {
    guard count >= 0, offset + count <= bytes.count else { return nil }
    defer { offset += count }
    return bytes[offset..<(offset + count)]
  }

  mutating func uint8() -> UInt8? { take(1)?.first }

  mutating func uint16() -> UInt16? {
    take(2).map { UInt16($0[$0.startIndex]) | UInt16($0[$0.startIndex + 1]) << 8 }
  }

  mutating func uint32() -> UInt32? {
    take(4).map { $0.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
  }

  mutating func int32() -> Int32? { uint32().map { Int32(bitPattern: $0) } }

  private mutating func align4() { offset = (offset + 3) & ~3 }

  mutating func pickleString() -> String? {
    guard let length = int32(), length >= 0, let raw = take(Int(length)) else { return nil }
    align4()
    return String(decoding: raw, as: UTF8.self)
  }

  mutating func pickleString16() -> String? {
    guard let length = int32(), length >= 0, let raw = take(Int(length) * 2) else { return nil }
    align4()
    let units = stride(from: raw.startIndex, to: raw.endIndex, by: 2).map { UInt16(raw[$0]) | UInt16(raw[$0 + 1]) << 8 }
    return String(decoding: units, as: UTF16.self)
  }
}
