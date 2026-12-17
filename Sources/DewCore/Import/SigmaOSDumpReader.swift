import Foundation

/// A SigmaOS cloud session ("dump") as the SigmaOS import takes it: the same `SigmaOSSnapshot` the
/// local store gives (`SigmaOSStoreReader`), merged by `SigmaOSImportService`, plus the cookies SigmaOS saved with it.
public struct SigmaOSCloudSnapshot: Sendable {
  public var snapshot: SigmaOSSnapshot
  /// By store: SigmaOS's shared one (`"default"`) or a separate-cookies workspace's. Empty when SigmaOS synced no
  /// cookies.
  public var cookies: [SigmaOSCookieSource.Store: [CookieRecord]]

  public var cookieCount: Int { cookies.values.reduce(0) { $0 + $1.count } }

  public init(snapshot: SigmaOSSnapshot, cookies: [SigmaOSCookieSource.Store: [CookieRecord]] = [:]) {
    self.snapshot = snapshot
    self.cookies = cookies
  }
}

/// Reads a SigmaOS dump for the import (never for Dew's own cloud sessions, which have their own format). Lenient: a
/// bad entry is skipped, never a crash. Pages are repaired like the local import's
/// (`SigmaOSTabMapping`); SigmaOS's parts Dew doesn't have (todos, shared pages, remapped shortcuts, nudges) are left
/// out.
public enum SigmaOSDumpReader {
  public enum ReadError: Error, Equatable, LocalizedError {
    case notADump
    /// The dump's `properties.time` isn't the `lastDump.time` the account listed: the session changed while
    /// downloading.
    case changedWhileDownloading

    public var errorDescription: String? {
      switch self {
      case .notADump: return "Your SigmaOS data couldn't be read."
      case .changedWhileDownloading: return "Your SigmaOS data changed while it downloaded. Try again."
      }
    }
  }

  static let tagColors: Set<String> = ["red", "orange", "yellow", "green", "teal", "blue", "purple", "pink", "quick"]
  static let userAgentTitles: Set<String> = ["Chrome", "Edge", "Safari", "Mobile"]

  /// `expectedTime` is `lastDump.time` from `/users` (compared exactly).
  public static func read(_ data: Data, expectedTime: Double? = nil, now: Date = Date()) throws -> SigmaOSCloudSnapshot {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let properties = root["properties"] as? [String: Any], let time = number(properties["time"]) else { throw ReadError.notADump }
    if let expectedTime, expectedTime != time { throw ReadError.changedWhileDownloading }
    var reader = Reader(root: root, now: now)
    return reader.read(time: time)
  }

  /// A JSON number (not a boolean) as a finite Double.
  static func number(_ value: Any?) -> Double? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n.doubleValue.isFinite ? n.doubleValue : nil
  }

  static func uuid(_ value: Any?) -> UUID? { (value as? String).flatMap(UUID.init(uuidString:)) }

  /// An Int16 sentinel: a whole number in `range`, else nil.
  static func int(_ value: Any?, in range: ClosedRange<Int>) -> Int? {
    guard let d = number(value), d == d.rounded(), let i = Int(exactly: d), range.contains(i) else { return nil }
    return i
  }

  /// A URL string with a scheme and no surrounding whitespace, `http` or `https` (a page Dew opens), or `sigma`
  /// (SigmaOS's own pages, for `SigmaOSTabMapping` to map) when `sigmaOSPages`. A session from a server is never trusted
  /// with `javascript:`, `file:`, `data:` or any other scheme, whoever made it.
  static func url(_ value: Any?, sigmaOSPages: Bool = false) -> String? {
    guard let string = value as? String, !string.isEmpty, string.trimmingCharacters(in: .whitespacesAndNewlines) == string,
          let scheme = URL(string: string)?.scheme?.lowercased() else { return nil }
    return scheme == "http" || scheme == "https" || (sigmaOSPages && scheme == "sigma") ? string : nil
  }

  /// A mapped page's address Dew opens: `http`/`https`, or Dew's New Page (`SigmaOSTabMapping`'s `sigma://newpage`).
  static func opensInDew(_ string: String) -> Bool {
    url(string) != nil || string == BrowserTab.newPageURLPrefix
  }

  /// The ids in a SigmaOS extension blob (base64 of a JSON `[String]`), Web Store ids only.
  static func extensionIDs(_ value: Any?) -> [String] {
    guard let string = value as? String, let data = Data(base64Encoded: string),
          let ids = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
    return ids.filter { $0.utf8.count == 32 && $0.utf8.allSatisfy { $0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "p") } }
  }

  private struct RawWorkspace {
    var id: UUID
    var title: String
    var icon: String?
    var iconURL: String?
    var isPrivate: Bool
    var separateCookies: Bool
    var autoClosing: Bool
    var archivedTimestamp: Date?
    var tabIDs: [UUID]
    var primaryTabID: UUID?
    var secondaryTabID: UUID?
    var pinned: [String]
    var active: [String]
  }

  private struct Reader {
    let root: [String: Any]
    let now: Date
    var stats = SigmaOSImportStats()
    var warnings: [String] = []
    /// Dump workspace id → id here ("Shared with me" under another id is remapped, as SigmaOS did on load).
    var workspaceIDMap: [UUID: UUID] = [:]

    init(root: [String: Any], now: Date) {
      self.root = root
      self.now = now
    }

    func objects(_ key: String) -> [[String: Any]] {
      // Element by element: one bad entry doesn't drop the whole list.
      (root[key] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    }

    mutating func read(time: Double) -> SigmaOSCloudSnapshot {
      let userData = root["userData"] as? [String: Any]
      let workspaces = readWorkspaces(userData: userData)
      let current = uuid(userData?["currentWorkspace"]).map { workspaceIDMap[$0] ?? $0 }
      let tags = readTags(order: (userData?["allTags"] as? [Any] ?? []).compactMap(uuid))
      let history = readHistory(knownTags: Set(tags.map(\.id)))
      let preferences = readPagePreferences()
      let cookies = readCookies(workspaces: workspaces)
      stats.workspaces = workspaces.filter { !$0.isArchived }.count
      stats.archivedWorkspaces = workspaces.filter(\.isArchived).count
      stats.historyItems = history.count
      stats.visits = history.reduce(0) { $0 + $1.visits.count }
      stats.tags = tags.count
      stats.pagePreferences = preferences.count
      let snapshot = SigmaOSSnapshot(
        // Which cloud session this is (its time).
        sourceStoreUUID: "sigmaos-cloud:\(time)", userID: uuid(userData?["userId"]),
        currentWorkspaceID: workspaces.contains { $0.id == current && !$0.isArchived } ? current : nil,
        workspaces: workspaces, history: history, tags: tags, pagePreferences: preferences,
        globalPinnedExtensionIDs: extensionIDs(userData?["pinnedExtensionsData"]),
        globalActiveExtensionIDs: extensionIDs(userData?["activeExtensionsData"]), stats: stats, warnings: warnings)
      return SigmaOSCloudSnapshot(snapshot: snapshot, cookies: cookies)
    }

    // MARK: Workspaces and pages

    mutating func readWorkspaces(userData: [String: Any]?) -> [SigmaOSWorkspace] {
      // Pages by id, with their parent (the last parent listing a page wins, as SigmaOS's to-one inverse).
      var rawTabs: [UUID: SigmaOSRawTab] = [:]
      var parentOf: [UUID: UUID] = [:]
      var pkByID: [UUID: Int64] = [:]
      var skipped = 0
      for tab in objects("tabs") {
        guard let id = uuid(tab["id"]), rawTabs[id] == nil else { skipped += 1; continue }
        let pk = Int64(pkByID.count + 1)
        pkByID[id] = pk
        rawTabs[id] = SigmaOSRawTab(
          // `sigmaos-history:` wrappers are kept for `SigmaOSTabMapping` to unwrap; what it unwraps is checked below.
          pk: pk, id: id, url: (tab["url"] as? String).flatMap { URL(string: $0)?.scheme?.lowercased() == "sigmaos-history" ? $0 : url($0, sigmaOSPages: true) },
          title: tab["title"] as? String ?? "",
          overriddenTitle: tab["overriddenTitle"] as? String, faviconURL: url(tab["favicon"]),
          displayInSideView: tab["displayInSideView"] as? Bool ?? false,
          // Co-browsing isn't ported: shared pages become regular pages (as the local import does).
          isShared: false, pinned: tab["locked"] as? Bool ?? false, pinnedURL: url(tab["lockedUrl"]),
          collapseChildren: tab["collapseChildren"] as? Bool ?? false,
          parentPK: nil, hasReportData: false)
        for child in (tab["children"] as? [Any] ?? []).compactMap(uuid) { parentOf[child] = id }
      }
      for (child, parent) in parentOf {
        guard rawTabs[child] != nil, let pk = pkByID[parent] else { continue }
        rawTabs[child]?.parentPK = pk
      }
      if skipped > 0 { warnings.append("Skipped \(skipped) pages without an id or listed twice") }

      var raws: [RawWorkspace] = []
      for ws in objects("workspaces") {
        guard var id = uuid(ws["id"]) else { continue }
        let title = ws["title"] as? String ?? ""
        let original = id
        if title == "Shared with me", id != SigmaOSWorkspace.sharedWithMeID { id = SigmaOSWorkspace.sharedWithMeID }
        workspaceIDMap[original] = id
        let tabIDs = (ws["tabs"] as? [Any] ?? []).compactMap(uuid)
        if let i = raws.firstIndex(where: { $0.id == id }) {
          // A second "Shared with me": its pages join the first.
          raws[i].tabIDs += tabIDs
          continue
        }
        let isPrivate = ws["isPrivate"] as? Bool ?? false
        let iconURL = url(ws["iconUrl"]).flatMap { string -> String? in
          let scheme = URL(string: string)?.scheme?.lowercased()
          return scheme == "http" || scheme == "https" ? string : nil
        }
        raws.append(RawWorkspace(
          id: id, title: title, icon: (ws["icon"] as? String).flatMap { $0.isEmpty ? nil : $0 }, iconURL: iconURL,
          isPrivate: isPrivate, separateCookies: !isPrivate && (ws["separateCookies"] as? Bool ?? false),
          autoClosing: ws["autoClosing"] as? Bool ?? false,
          archivedTimestamp: number(ws["archivedTimestamp"]).map { Date(timeIntervalSince1970: $0) }, tabIDs: tabIDs,
          primaryTabID: uuid(ws["primaryTab"]), secondaryTabID: uuid(ws["secondaryTab"]),
          pinned: extensionIDs(ws["pinnedExtensionsData"]), active: extensionIDs(ws["activeExtensionsData"])))
      }

      // Order and archive state from userData (SigmaOS dropped workspaces in neither list); without a userData block,
      // the array order and `archivedTimestamp`.
      var ordered: [(RawWorkspace, Bool)] = []
      if let userData {
        let map = workspaceIDMap
        let activeIDs = (userData["workspaces"] as? [Any] ?? []).compactMap(uuid).map { map[$0] ?? $0 }
        let archivedIDs = (userData["archivedWorkspaces"] as? [Any] ?? []).compactMap(uuid).map { map[$0] ?? $0 }
        var placed = Set<UUID>()
        for id in activeIDs where !placed.contains(id) {
          if let raw = raws.first(where: { $0.id == id }) { ordered.append((raw, false)); placed.insert(id) }
        }
        var archived = archivedIDs.compactMap { id in placed.contains(id) ? nil : raws.first { $0.id == id } }
        // Most recently archived first, like the local import.
        archived.sort { ($0.archivedTimestamp ?? .distantPast) > ($1.archivedTimestamp ?? .distantPast) }
        for raw in archived where placed.insert(raw.id).inserted { ordered.append((raw, true)) }
      } else {
        ordered = raws.map { ($0, $0.archivedTimestamp != nil) }
      }

      var claimed = Set<UUID>()
      var result: [SigmaOSWorkspace] = []
      for (raw, isArchived) in ordered {
        // A page belongs to the first workspace listing it.
        let list = raw.tabIDs.compactMap { id -> SigmaOSRawTab? in claimed.insert(id).inserted ? rawTabs[id] : nil }
        var mapping = SigmaOSTabMapping.map(list)
        // A page whose address isn't one Dew opens (dropped above, or unwrapped from a `sigmaos-history:` link) doesn't
        // come; a page under it moves up.
        let dropped = Set(mapping.tabs.filter { !($0.url.map(SigmaOSDumpReader.opensInDew) ?? false) }.map(\.id))
        if !dropped.isEmpty {
          mapping.tabs = mapping.tabs.filter { !dropped.contains($0.id) }.map { tab in
            var tab = tab
            if let parent = tab.parentID, dropped.contains(parent) { tab.parentID = nil }
            return tab
          }
          stats.skippedUnresolvableTabs += dropped.count
        }
        stats.tabs += mapping.tabs.count
        stats.skippedFreshNewPages += mapping.skippedFreshNewPages
        stats.skippedUnresolvableTabs += mapping.skippedUnresolvable
        stats.unwrappedHistoryRestoreURLs += mapping.unwrappedHistoryRestoreURLs
        stats.detachedChildren += mapping.detachedChildren
        stats.flattenedChildren += mapping.flattenedChildren
        stats.reorderedChildren += mapping.reorderedChildren
        let shown: (UUID?) -> UUID? = { id in id.flatMap { id in mapping.tabs.first { $0.id == id }?.id } }
        result.append(SigmaOSWorkspace(
          id: raw.id, title: raw.title, icon: raw.icon, iconURL: raw.iconURL, isPrivate: raw.isPrivate, separateCookies: raw.separateCookies,
          autoClosing: raw.autoClosing, isArchived: isArchived, archivedTimestamp: isArchived ? (raw.archivedTimestamp ?? now) : nil,
          pinnedExtensionIDs: raw.pinned, activeExtensionIDs: raw.active, primaryTabID: shown(raw.primaryTabID),
          secondaryTabID: shown(raw.secondaryTabID), tabs: mapping.tabs))
      }
      return result
    }

    // MARK: Tags

    func readTags(order: [UUID]) -> [SigmaOSTag] {
      var byID: [UUID: SigmaOSTag] = [:]
      var arrayOrder: [UUID] = []
      for tag in objects("tags") {
        guard let id = uuid(tag["id"]), byID[id] == nil else { continue }
        let color = (tag["color"] as? String).flatMap { SigmaOSDumpReader.tagColors.contains($0) ? $0 : nil }
        byID[id] = SigmaOSTag(id: id, name: (tag["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Tag", color: color)
        arrayOrder.append(id)
      }
      var seen = Set<UUID>()
      return (order + arrayOrder).compactMap { id in seen.insert(id).inserted ? byID[id] : nil }
    }

    // MARK: History

    func readHistory(knownTags: Set<UUID>) -> [SigmaOSHistoryItem] {
      var items: [SigmaOSHistoryItem] = []
      var indexByURL: [String: Int] = [:]
      for object in objects("historyItems") {
        guard let address = url(object["url"]) else { continue }
        let visits = (object["historyVisits"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }.compactMap { visit -> SigmaOSVisit? in
          guard let time = number(visit["visitTime"]) else { return nil }
          return SigmaOSVisit(time: Date(timeIntervalSince1970: time), title: visit["title"] as? String,
                              score: number(visit["score"]) ?? AddToHistoryUseCase.visitScore)
        }
        let item = SigmaOSHistoryItem(
          url: address, overriddenTitle: object["overriddenTitle"] as? String, faviconURL: url(object["favicon"]),
          visitCountScore: number(object["visitCountScore"]) ?? Double(visits.count) * AddToHistoryUseCase.visitScore,
          visitCount: visits.count, lastVisitTime: visits.compactMap(\.time).max(), visits: visits,
          tagIDs: (object["tags"] as? [Any] ?? []).compactMap(uuid).filter(knownTags.contains))
        if let i = indexByURL[address] {
          // SigmaOS allowed one URL twice; here it's one item.
          items[i].visits += item.visits
          items[i].visitCount += item.visitCount
          items[i].visitCountScore += item.visitCountScore
          items[i].lastVisitTime = [items[i].lastVisitTime, item.lastVisitTime].compactMap { $0 }.max()
          items[i].overriddenTitle = items[i].overriddenTitle ?? item.overriddenTitle
          items[i].faviconURL = items[i].faviconURL ?? item.faviconURL
          items[i].tagIDs += item.tagIDs.filter { !items[i].tagIDs.contains($0) }
        } else {
          indexByURL[address] = items.count
          items.append(item)
        }
      }
      for i in items.indices { items[i].visits.sort { ($0.time ?? .distantPast) < ($1.time ?? .distantPast) } }
      return items
    }

    // MARK: Site settings

    /// Per-host rows, then SigmaOS's default row (the last host-less one) at the end, as the local import gives them.
    func readPagePreferences() -> [SigmaOSPagePreference] {
      var hosts: [SigmaOSPagePreference] = []
      var seenHosts = Set<String>()
      var defaultRow: SigmaOSPagePreference?
      let map = workspaceIDMap
      for object in objects("pagePreferences") {
        let host = (object["host"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let adBlocker = int(object["enableAdBlocker"], in: 0...1) ?? (object["enableContentBlockers"] as? Bool).map { $0 ? 1 : 0 }
        // SigmaOS stored a Float: 1.100000023841858 is 1.1.
        let zoom = number(object["zoomLevel"]).flatMap { z -> Double? in z > 0 ? (Double(String(Float(z))) ?? z) : nil }
        let openIn: String? = (object["openIn"] as? String).flatMap { value in
          if value == "sharedWithMe" || value == "quickSearch" { return "sharedWithMe" }
          guard let id = UUID(uuidString: value) else { return nil }
          return (map[id] ?? id).uuidString
        }
        let row = SigmaOSPagePreference(
          id: uuid(object["id"]), host: host, camera: int(object["enableCamera"], in: 0...3), microphone: int(object["enableMicrophone"], in: 0...3),
          location: int(object["enableLocation"], in: 0...3), notifications: int(object["enableNotifications"], in: 0...3),
          autoplay: int(object["enableAutoPlay"], in: 0...3), adBlocker: adBlocker,
          popOutsEnabled: int(object["enablePopOuts"], in: 0...1).map { $0 == 0 }, zoomFactor: zoom,
          userAgent: (object["userAgent"] as? String).flatMap { SigmaOSDumpReader.userAgentTitles.contains($0) ? $0 : nil }, openIn: openIn)
        if let host {
          if seenHosts.insert(host).inserted { hosts.append(row) }
        } else {
          defaultRow = row
        }
      }
      return hosts + (defaultRow.map { [$0] } ?? [])
    }

    // MARK: Cookies

    /// SigmaOS's cookies carry no HttpOnly or SameSite: they come in without them, as SigmaOS loaded them.
    func readCookies(workspaces: [SigmaOSWorkspace]) -> [SigmaOSCookieSource.Store: [CookieRecord]] {
      guard let stores = root["cookies"] as? [String: Any] else { return [:] }
      let separate = Set(workspaces.filter(\.separateCookies).map(\.id))
      var result: [SigmaOSCookieSource.Store: [CookieRecord]] = [:]
      for (key, value) in stores {
        let store: SigmaOSCookieSource.Store
        if key == "default" {
          store = .userDefault
        } else if let id = UUID(uuidString: key).map({ workspaceIDMap[$0] ?? $0 }), separate.contains(id) {
          store = .workspace(id)
        } else {
          continue
        }
        let records = (value as? [Any] ?? []).compactMap { $0 as? [String: Any] }.compactMap { cookie -> CookieRecord? in
          guard let domain = cookie["domain"] as? String, let name = cookie["name"] as? String, let value = cookie["value"] as? String else { return nil }
          return CookieRecord(domain: domain, name: name, path: (cookie["path"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "/", value: value,
                              isSecure: cookie["secure"] as? Bool ?? false, expiresDate: number(cookie["expires"]).map { Date(timeIntervalSince1970: $0) })
        }
        if !records.isEmpty { result[store, default: []] += records }
      }
      return result
    }
  }
}
