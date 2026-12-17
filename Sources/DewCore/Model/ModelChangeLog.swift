import Foundation

/// Records which model objects changed since the last flush. Every persisted-field setter on `BrowserTab`,
/// `Workspace`, `PageFolder`, `PageDivider`, `PagePreference` and `BrowserLibrary` (agents' threads too) reports here, item by item; the
/// persistence coordinator drains it once per coalescing window and writes only those rows (write-behind). Whether an
/// item is written or deleted is decided then, from where it is in the graph.
@MainActor
public final class ModelChangeLog {
  /// What changed since the last drain. The one list of the kinds of change: a drain hands it over as it is, and a
  /// failed save's `markChangedAgain` merges it back (`Drained.formUnion`), so a new kind needs adding only there.
  public private(set) var pending = Drained()
  private var suspended = 0

  /// Called on the first change after a drain (schedule a flush).
  public var onFirstChange: (@MainActor () -> Void)?

  public init() {}

  public var isEmpty: Bool { pending.isEmpty }

  private func record(_ change: (inout Drained) -> Void) {
    guard suspended == 0 else { return }
    let wasEmpty = isEmpty
    change(&pending)
    if wasEmpty && !isEmpty { onFirstChange?() }
  }

  public func touch(_ tab: BrowserTab) { record { $0.tabsByObject[ObjectIdentifier(tab)] = tab } }
  public func touch(_ workspace: Workspace) { record { $0.workspacesByObject[ObjectIdentifier(workspace)] = workspace } }
  public func touch(_ folder: PageFolder) { record { $0.foldersByObject[ObjectIdentifier(folder)] = folder } }
  public func touch(_ divider: PageDivider) { record { $0.dividersByObject[ObjectIdentifier(divider)] = divider } }
  public func touchFavorite(_ tab: BrowserTab) { record { $0.favoritesByObject[ObjectIdentifier(tab)] = tab } }
  public func touchProfile(_ id: UUID) { record { $0.profiles.insert(id) } }
  public func touch(_ site: PagePreference) { record { $0.sitesByObject[ObjectIdentifier(site)] = site } }
  public func removeSite(key: String) { record { $0.removedSites.insert(key) } }
  public func touchLinkRule(_ id: UUID) { record { $0.linkRules.insert(id) } }
  public func touchTweak(_ id: UUID) { record { $0.tweaks.insert(id) } }
  public func touchDrawnSymbol(_ id: UUID) { record { $0.drawnSymbols.insert(id) } }
  public func touchBookmark(_ id: String) { record { $0.bookmarks.insert(id) } }
  public func touchAgentThread(_ id: UUID) { record { $0.agentThreads.insert(id) } }
  public func touchAgentThreadEvent(_ id: UUID) { record { $0.agentThreadEvents.insert(id) } }
  public func touchSetting(_ key: String) { record { $0.settings.insert(key) } }
  public func touchCurrentWorkspace() { record { $0.currentWorkspace = true } }
  public func touchLibrary() { record { $0.library = true } }

  public func withoutRecording(_ body: () -> Void) {
    suspended += 1
    defer { suspended -= 1 }
    body()
  }

  /// The items changed, each once (an item changed twice is one row).
  public struct Drained {
    var tabsByObject: [ObjectIdentifier: BrowserTab] = [:]
    var workspacesByObject: [ObjectIdentifier: Workspace] = [:]
    var foldersByObject: [ObjectIdentifier: PageFolder] = [:]
    var dividersByObject: [ObjectIdentifier: PageDivider] = [:]
    /// Pages that are, or were, favorites.
    var favoritesByObject: [ObjectIdentifier: BrowserTab] = [:]
    public internal(set) var profiles: Set<UUID> = []
    var sitesByObject: [ObjectIdentifier: PagePreference] = [:]
    /// The keys of site rows taken out (`SiteRecord.key(for:)`).
    public internal(set) var removedSites: Set<String> = []
    public internal(set) var linkRules: Set<UUID> = []
    public internal(set) var tweaks: Set<UUID> = []
    /// Drawn symbols (`DrawnSymbol.id`).
    public internal(set) var drawnSymbols: Set<UUID> = []
    /// Shelves' rows (`ShelfItem.id`).
    public internal(set) var bookmarks: Set<String> = []
    /// Agents' threads (`AgentThread.id`).
    public internal(set) var agentThreads: Set<UUID> = []
    /// Outside agents' threads' events (`AgentThreadEvent.id`).
    public internal(set) var agentThreadEvents: Set<UUID> = []
    /// `SettingKey`s.
    public internal(set) var settings: Set<String> = []
    public internal(set) var currentWorkspace = false
    /// Everything the library holds besides the workspaces is written again, and what it no longer holds deleted (a
    /// whole library swapped in: an import, a cloud session).
    public internal(set) var library = false

    public var tabs: [BrowserTab] { Array(tabsByObject.values) }
    public var workspaces: [Workspace] { Array(workspacesByObject.values) }
    public var folders: [PageFolder] { Array(foldersByObject.values) }
    public var dividers: [PageDivider] { Array(dividersByObject.values) }
    public var favorites: [BrowserTab] { Array(favoritesByObject.values) }
    public var sites: [PagePreference] { Array(sitesByObject.values) }

    public var isEmpty: Bool {
      tabsByObject.isEmpty && workspacesByObject.isEmpty && foldersByObject.isEmpty && dividersByObject.isEmpty && favoritesByObject.isEmpty
        && profiles.isEmpty && sitesByObject.isEmpty && removedSites.isEmpty && linkRules.isEmpty && tweaks.isEmpty && drawnSymbols.isEmpty && bookmarks.isEmpty
        && agentThreads.isEmpty && agentThreadEvents.isEmpty && settings.isEmpty && !currentWorkspace && !library
    }

    /// Adds `other`'s items. An item in both keeps this side's (the same object either way).
    mutating func formUnion(_ other: Drained) {
      tabsByObject.merge(other.tabsByObject) { mine, _ in mine }
      workspacesByObject.merge(other.workspacesByObject) { mine, _ in mine }
      foldersByObject.merge(other.foldersByObject) { mine, _ in mine }
      dividersByObject.merge(other.dividersByObject) { mine, _ in mine }
      favoritesByObject.merge(other.favoritesByObject) { mine, _ in mine }
      profiles.formUnion(other.profiles)
      sitesByObject.merge(other.sitesByObject) { mine, _ in mine }
      removedSites.formUnion(other.removedSites)
      linkRules.formUnion(other.linkRules)
      tweaks.formUnion(other.tweaks)
      drawnSymbols.formUnion(other.drawnSymbols)
      bookmarks.formUnion(other.bookmarks)
      agentThreads.formUnion(other.agentThreads)
      agentThreadEvents.formUnion(other.agentThreadEvents)
      settings.formUnion(other.settings)
      currentWorkspace = currentWorkspace || other.currentWorkspace
      library = library || other.library
    }
  }

  /// What a drain took out is changed again: its save didn't go through (`SessionStore`), so the next one writes these
  /// items as they are then. Items changed since stay as they are (the same objects); recorded even inside
  /// `withoutRecording`, which only keeps new changes out.
  public func markChangedAgain(_ d: Drained) {
    let wasEmpty = isEmpty
    pending.formUnion(d)
    if wasEmpty && !isEmpty { onFirstChange?() }
  }

  public func drain() -> Drained {
    defer { pending = Drained() }
    return pending
  }
}
