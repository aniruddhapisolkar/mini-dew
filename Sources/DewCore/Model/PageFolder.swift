import Foundation
import Observation

/// A folder of pages in a workspace's Main section. One level only: a folder inside a folder is a divider
/// (`PageDivider`), a box of pages in it
/// without another indent.
///
/// A folder holds no pages itself: a page names its folder (`BrowserTab.folderID`), and the folder's pages stay in
/// `Workspace.tabs`, kept together there (`FolderLayout.normalize`). The folder shows where its first page is; an empty
/// one shows where it was last (`anchor`).
@MainActor
@Observable
public final class PageFolder: Identifiable, Hashable, CustomStringConvertible {
  public nonisolated let id: UUID

  public var name: String { didSet { if oldValue != name { touch() } } }
  /// An emoji or an SF Symbol name; nil: the folder symbol.
  public var icon: String? { didSet { if oldValue != icon { touch() } } }
  public var isCollapsed: Bool = false { didSet { if oldValue != isCollapsed { touch() } } }
  /// In the Pinned section, above the workspace's hairline (pinned pages are a section of their own, and it can hold
  /// folders too): its pages are pinned, and Clear and Tidy leave it alone. One
  /// below the hairline holds unpinned pages. Change it through `BrowserActions.setPinned(_:for:)`, which locks or
  /// unlocks its pages with it.
  public var isPinned: Bool = false { didSet { if oldValue != isPinned { touch() } } }
  /// Top to bottom (`FolderLayout.normalize` keeps them in the order they show). Mutate through `insertDivider` /
  /// `removeDivider`.
  public private(set) var dividers: [PageDivider] = []
  /// Where the folder shows while it has no pages: before the page `anchor.before` (a Main page, or the first page of
  /// the folder it's in), else after `anchor.after`, else at the top of Main when it has only a `before` (nothing was
  /// above it), else at the end of Main. Kept up to date where it shows (`FolderLayout.normalize`), so a folder emptied
  /// by any means stays in its place.
  @ObservationIgnored public internal(set) var anchor = FolderAnchor() { didSet { if oldValue != anchor { touch() } } }

  @ObservationIgnored public internal(set) weak var workspace: Workspace? {
    didSet {
      if oldValue !== workspace { workspaceMembershipRevision = UUID() }
    }
  }
  /// Tracks removal and reinsertion of this object for the lifetime of an Undo step (2026-12-07).
  @ObservationIgnored private(set) var workspaceMembershipRevision = UUID()
  /// Its place in its workspace's list of folders (a new folder goes last; one leaving changes no other folder's).
  @ObservationIgnored public internal(set) var sortKey: Double = 0

  public nonisolated static let defaultName = "New Folder"
  public nonisolated static let defaultSymbol = "folder"

  public init(id: UUID = UUID(), name: String = PageFolder.defaultName, icon: String? = nil, isCollapsed: Bool = false,
              isPinned: Bool = false) {
    self.id = id
    self.name = name
    self.icon = icon
    self.isCollapsed = isCollapsed
    self.isPinned = isPinned
  }

  public nonisolated static func == (lhs: PageFolder, rhs: PageFolder) -> Bool { lhs === rhs }
  public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
  public nonisolated var description: String { "Folder(\(id.uuidString.prefix(8)))" }

  /// An earlier drop can be undone after a local Undo returns the folder. A later workspace change breaks that chain (2026-12-07).
  func undoWorkspaceMembershipChange(in workspace: Workspace, restoring previous: UUID, ifCurrent change: UUID, _ undo: () -> Void) {
    let ownsChange = workspaceMembershipRevision == change
    undo()
    if ownsChange, self.workspace === workspace { workspaceMembershipRevision = previous }
  }

  func touch() { workspace?.library?.changeLog.touch(self) }

  /// The folder and each of its dividers (a folder put in a workspace, or back by an undo).
  func touchAll() {
    touch()
    for divider in dividers { divider.touch() }
  }

  /// The divider at `index` gets a place (`PageDivider.sortKey`) between its neighbors; all of them get new places when
  /// there's no room left between them.
  private func placeDivider(at index: Int) {
    let lower = index > 0 ? dividers[index - 1].sortKey : nil
    let upper = index + 1 < dividers.count ? dividers[index + 1].sortKey : nil
    if let key = SortKey.between(lower, upper) {
      dividers[index].sortKey = key
      dividers[index].touch()
    } else {
      respaceDividers()
    }
  }

  private func respaceDividers() {
    for (divider, key) in zip(dividers, SortKey.spaced(count: dividers.count)) {
      divider.sortKey = key
      divider.touch()
    }
  }

  public var displayName: String { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.defaultName : name }

  public func divider(withID id: UUID) -> PageDivider? { dividers.first { $0.id == id } }

  /// Inserts `divider` at `index` (clamped), or moves it there when it's already the folder's.
  public func insertDivider(_ divider: PageDivider, at index: Int) {
    if let existing = dividers.firstIndex(of: divider) { dividers.remove(at: existing) }
    let i = min(max(0, index), dividers.count)
    dividers.insert(divider, at: i)
    divider.folder = self
    placeDivider(at: i)
  }

  public func removeDivider(_ divider: PageDivider) {
    guard let index = dividers.firstIndex(of: divider) else { return }
    divider.touch()
    dividers.remove(at: index)
    if divider.folder === self { divider.folder = nil }
  }

  /// Replaces the dividers without recording a change (session restore, a cloud session). Places that don't follow the
  /// order (tied, or dividers made without one) get new ones, the fewest that will do; loading saves them.
  public func restoreDividers(_ restored: [PageDivider]) {
    dividers = restored
    for divider in restored { divider.folder = self }
    if let keys = SortKey.rekeyed(restored.map(\.sortKey)) {
      for (i, key) in keys { restored[i].sortKey = key }
    } else {
      for (divider, key) in zip(restored, SortKey.spaced(count: restored.count)) { divider.sortKey = key }
    }
  }

  func setAnchor(_ new: FolderAnchor) { if anchor != new { anchor = new } }

  /// The dividers in the order they show (`FolderLayout.normalize`), without recording a change when it's the same.
  func setDividerOrder(_ order: [PageDivider]) {
    guard Set(order.map(ObjectIdentifier.init)) == Set(dividers.map(ObjectIdentifier.init)) else { return }
    if order != dividers { dividers = order }
    // Only the dividers out of place (or at the place of another) get new places: a drag writes the dragged one.
    guard let keys = SortKey.rekeyed(dividers.map(\.sortKey)) else { return respaceDividers() }
    for (i, key) in keys {
      dividers[i].sortKey = key
      dividers[i].touch()
    }
  }
}

/// A divider in a folder: what a folder made inside a folder becomes, separating the folder's sections. The
/// pages in it name it (`BrowserTab.dividerID`); it shows a dash, its icon and its name, and collapses like a folder.
///
/// Deliberately a box, not a heading: a heading would sweep in every page under it, put there or not. It holds only
/// the pages put in it, which show under it wherever its first one is; the folder's other pages can sit above, between
/// or under its dividers. An empty one shows where it was last (`anchor`).
@MainActor
@Observable
public final class PageDivider: Identifiable, Hashable, CustomStringConvertible {
  public nonisolated let id: UUID

  /// May be empty: the divider then shows its icon and dashes only.
  public var name: String { didSet { if oldValue != name { touch() } } }
  /// An emoji or an SF Symbol name; nil: the divider symbol.
  public var icon: String? { didSet { if oldValue != icon { touch() } } }
  public var isCollapsed: Bool = false { didSet { if oldValue != isCollapsed { touch() } } }

  /// Where the divider shows while it has no pages: before the folder's page `anchor.before`, else after its page
  /// `anchor.after`. Kept up to date where it shows (`FolderLayout.normalize`), so an emptied divider stays in its place.
  @ObservationIgnored public internal(set) var anchor = FolderAnchor() { didSet { if oldValue != anchor { touch() } } }

  @ObservationIgnored public internal(set) weak var folder: PageFolder?
  /// Its place among its folder's dividers (fractional, as pages': a move gives the moved divider a new place only).
  @ObservationIgnored public internal(set) var sortKey: Double = 0

  public nonisolated static let defaultSymbol = "square.dashed"

  public init(id: UUID = UUID(), name: String = "", icon: String? = nil, isCollapsed: Bool = false, anchor: FolderAnchor = FolderAnchor()) {
    self.id = id
    self.name = name
    self.icon = icon
    self.isCollapsed = isCollapsed
    self.anchor = anchor
  }

  public nonisolated static func == (lhs: PageDivider, rhs: PageDivider) -> Bool { lhs === rhs }
  public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
  public nonisolated var description: String { "Divider(\(id.uuidString.prefix(8)))" }

  func touch() { folder?.workspace?.library?.changeLog.touch(self) }

  func setAnchor(_ new: FolderAnchor) { if anchor != new { anchor = new } }
}

/// Where a page sits among its workspace's folders: in folder `folderID`, in its divider `dividerID` (nil: loose in the
/// folder, in no divider).
public struct FolderMembership: Hashable, Sendable, CustomStringConvertible {
  public var folderID: UUID
  public var dividerID: UUID?

  public init(folderID: UUID, dividerID: UUID? = nil) {
    self.folderID = folderID
    self.dividerID = dividerID
  }

  public var description: String {
    "in \(folderID.uuidString.prefix(8))" + (dividerID.map { "/\($0.uuidString.prefix(8))" } ?? "")
  }
}

/// An empty folder's or divider's place (`PageFolder.anchor`, `PageDivider.anchor`): before page `before`, else after
/// page `after`.
public struct FolderAnchor: Hashable, Sendable {
  public var before: UUID?
  public var after: UUID?
  public init(before: UUID? = nil, after: UUID? = nil) {
    self.before = before
    self.after = after
  }
}
