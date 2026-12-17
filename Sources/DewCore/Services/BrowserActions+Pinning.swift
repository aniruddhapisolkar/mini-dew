import Foundation

/// Locking pages and folders, and their place in the Pinned section (`PinnedSection`): a Main page
/// that's pinned goes above the workspace's hairline, one unpinned comes down under the New Page button, and a folder
/// is pinned or unpinned with its pages. Each is one Undo. A page in the Side section isn't pinned (`PinnedSection.canPin`).
extension BrowserActions {
  // MARK: The lock itself

  /// Sets the page's lock where it is, without moving it (a drop already put it in its place; `togglePin` moves it).
  /// Pinned, it keeps the address it has; a New Page has none yet and takes its first one (`BrowserTab.url`). Dew Agent
  /// names a page pinned by Lock itself (`onTabPinned`, `setPinned`) or by a drop (`applyDroppedPin`), not one pinned
  /// here with its folder.
  /// A Main page unpinned lets go of its pinned subpages: they stay above the hairline, pages of their own, as nothing
  /// under it is pinned (`PinnedSection`; the caller's `FolderLayout.normalize` puts them there).
  /// With Classic sidebar on, nothing: a drop, a folder or a section doesn't change a page's lock there.
  public func applyPin(_ pinned: Bool, to tab: BrowserTab) {
    // Nothing is pinned in Quick, whatever `PinnedSection.isEnabled` is, nor in the Side section.
    if pinned, tab.workspace?.isQuick == true || !PinnedSection.canPin(tab) { return }
    guard PinnedSection.isEnabled, tab.pinned != pinned else { return }
    tab.pinned = pinned
    tab.pinnedURL = Self.pinnedURL(pinned, for: tab)
    if !pinned, tab.parent == nil, FolderLayout.isMain(tab) {
      for child in tab.childTabs where child.pinned && FolderLayout.isMain(child) && !child.liveState.pendingDeletion {
        PinnedSection.promote(child)
      }
    }
  }

  /// The pinned address a lock gives `tab`: pinned, the address it has (a New Page none yet); unpinned, none. A
  /// favorite's is its home address (`BrowserLibrary.insertFavorite`) either way: its lock doesn't move it.
  static func pinnedURL(_ pinned: Bool, for tab: BrowserTab) -> URL? {
    if tab.isFavorite { return tab.pinnedURL ?? tab.url }
    return pinned && !tab.isNewPage ? tab.url : nil
  }

  /// A page going to the Side section, and its subpages going with it (`withSubpages`), let go of their pins: nothing
  /// is pinned there (`PinnedSection.canPin`), a page paired with a main page included. Returns the pins it took, with their pinned addresses, for the way back (`SideTrip.pins`, `repin`). The move's own
  /// Undo gives them back.
  @discardableResult
  func unpinGoingToSide(_ tab: BrowserTab, withSubpages: Bool) -> [SideTrip.Pin] {
    // (Agents keeps its pages' pins beside a thread: they stay in its rows.)
    guard tab.workspace?.isAgents != true else { return [] }
    let pages = [tab] + (withSubpages ? tab.childTabs : [])
    var pins: [SideTrip.Pin] = []
    for page in pages where page.pinned {
      pins.append(.init(tab: page, url: page.pinnedURL))
      page.pinned = false
      page.pinnedURL = nil
    }
    return pins
  }

  /// The pins a page and its subpages let go of on their way to the split screen (`unpinGoingToSide`), back with them
  /// in Main: each page still in `workspace`, where it can be pinned. The caller puts them on their side of the
  /// hairline.
  func repin(_ pins: [SideTrip.Pin], in workspace: Workspace) {
    for pin in pins {
      guard let page = pin.tab, page.workspace === workspace, !page.pinned, PinnedSection.canPin(page) else { continue }
      page.pinned = true
      page.pinnedURL = pin.url
    }
  }

  /// A page a drop locks (on the Pinned section, a slot above the hairline, the split screen's pinned pages) takes the
  /// lock as `applyPin` gives it, and Dew Agent names it as Lock does (`onTabPinned`: moving a page into Pinned renames
  /// it too). One already pinned, or unpinned by the drop, isn't named.
  public func applyDroppedPin(_ pinned: Bool, to tab: BrowserTab) {
    let wasPinned = tab.pinned
    applyPin(pinned, to: tab)
    if !wasPinned, tab.pinned {
      hints.signal(.pagePinned)
      onTabPinned?(tab)
    }
  }

  /// The folder takes `pinned`, and so does every page in it that isn't a subpage (wherever it is now: the split screen
  /// ones come back into it). Nothing moves: the folder shows on its side of the hairline with them.
  public func applyPin(_ pinned: Bool, toFolder folder: PageFolder) {
    if pinned, folder.workspace?.isQuick == true { return }
    guard PinnedSection.isEnabled else { return }
    if folder.isPinned != pinned { folder.isPinned = pinned }
    guard let workspace = folder.workspace else { return }
    for page in workspace.tabs where page.parent == nil && page.folderID == folder.id { applyPin(pinned, to: page) }
  }

  /// Pages put in a folder take its lock (rule for the Pinned section: what's above the hairline is pinned).
  func matchPin(of roots: [BrowserTab], to folder: PageFolder) {
    guard PinnedSection.isEnabled else { return }
    for root in roots where root.parent == nil { applyPin(folder.isPinned, to: root) }
  }

  /// A page back in Main (woken, unpinned, back from the split screen) whose folder is on the other side of the hairline
  /// than its lock leaves that folder: it shows on its own side.
  func leaveFolderAcrossHairline(_ tab: BrowserTab) {
    guard PinnedSection.isEnabled, tab.parent == nil, let workspace = tab.workspace, let id = tab.folderID, let folder = workspace.folder(withID: id),
          folder.isPinned != tab.pinned else { return }
    tab.setMembership(nil)
  }

  // MARK: Lock / Unlock

  public func togglePin(_ tab: BrowserTab, notify: Bool = true) {
    if !tab.pinned, tab.workspace?.isQuick == true { return refusePinInQuick() }
    // A New Page: nothing, and nothing said (Pin is grayed out or not offered on it, `PinnedSection.canPin`).
    if !tab.pinned, tab.isNewPage { return }
    if !tab.pinned, !PinnedSection.canPin(tab) { return refusePinInSide(paired: tab.workspace?.attachedMain(of: tab) != nil) }
    let undoable = setPinned(!tab.pinned, [tab])
    guard notify else { return }
    let title = tab.titleForTabRow
    let suffix = title.isEmpty ? "" : ": \(title)"
    fx.present(toast: .init(title: tab.pinned ? "Pinned\(suffix)" : "Unpinned\(suffix)", subtitle: tab.url?.host(),
                            icon: tab.pinned ? "dew.pin.fill" : "dew.pin.slash.fill", sentiment: tab.pinned ? .positive : .neutral,
                            primary: !tab.displayInSideView, showsUndo: undoable))
  }

  public func pinTabs(_ tabs: [BrowserTab], pinned: Bool) {
    if pinned, tabs.contains(where: { $0.workspace?.isQuick == true }) { return refusePinInQuick() }
    // Side pages and New Pages in the selection stay as they are: pinned are the others.
    let pinnable = pinned ? tabs.filter(PinnedSection.canPin) : tabs
    if pinnable.isEmpty, !tabs.isEmpty {
      // Only New Pages: nothing said, as on one.
      if !tabs.allSatisfy(\.isNewPage) { refusePinInSide(paired: false) }
      return
    }
    let targets = TabPinningUseCase.selectionToPin(from: pinnable)
    let undoable = setPinned(pinned, targets)
    fx.present(toast: .init(title: " \(targets.count) \(targets.count == 1 ? "page" : "pages") \(pinned ? "pinned" : "unpinned")",
                            icon: pinned ? "dew.pin.fill" : "dew.pin.slash.fill", showsUndo: undoable))
  }

  /// Locks or unlocks `tabs` and puts each in its place (`relocate`), in the order they show. One Undo for all of them:
  /// their locks, pinned addresses, pages, folders and places as they were. Returns whether it registered that Undo
  /// (not when no lock changed, nor for pages in no workspace: the toast offers Undo only then).
  @discardableResult
  private func setPinned(_ pinned: Bool, _ tabs: [BrowserTab]) -> Bool {
    // (Not in Quick or the Side section, Classic sidebar or not.)
    let changing = tabs.filter { $0.pinned != pinned && !(pinned && ($0.workspace?.isQuick == true || !PinnedSection.canPin($0))) }
    guard !changing.isEmpty else { return false }
    // Lock, Lock all and the lock commands all come here (docs/analytics.md).
    if changing.contains(where: { $0.workspace?.isPrivate != true }) { Analytics.capture(.pagePinChanged(pinned: pinned, pages: changing.count)) }
    if pinned { hints.signal(.pagePinned) }
    guard PinnedSection.isEnabled else {
      // Classic sidebar: as before the Pinned section, the lock alone (and "Keep pinned pages on top"'s order), no Undo.
      for tab in changing {
        tab.pinned = pinned
        tab.pinnedURL = Self.pinnedURL(pinned, for: tab)
        reorderForPinnedList(tab)
        if pinned { onTabPinned?(tab) }
      }
      return false
    }
    var workspaces: [Workspace] = []
    for tab in changing { if let ws = tab.workspace, !workspaces.contains(ws) { workspaces.append(ws) } }
    let snapshots = workspaces.map(PinSnapshot.init)
    // (Favorites and pages out of any list only take the lock.)
    let loose = changing.filter { $0.workspace == nil }
    for tab in loose {
      applyPin(pinned, to: tab)
      if pinned { onTabPinned?(tab) }
    }
    for workspace in workspaces {
      FolderLayout.normalize(workspace)
      let ordered = workspace.tabs.filter { tab in changing.contains { $0 === tab } }
      // A folder all of whose pages are pinned (or unpinned) here goes with them, as by its own menu, so locking a
      // folder's only page doesn't pull that page out of the folder. One that keeps other pages lets the page go
      // (`relocate`).
      var withFolder: Set<ObjectIdentifier> = []
      for folder in workspace.folders where folder.isPinned != pinned {
        // (Its pages in Main: one whose pages are in the split screen stays where it is.)
        let roots = workspace.tabs.filter { $0.parent == nil && $0.folderID == folder.id }
        guard !roots.isEmpty, roots.allSatisfy({ root in FolderLayout.isMain(root) && ordered.contains { $0 === root } }) else { continue }
        withFolder.formUnion(roots.map(ObjectIdentifier.init))
        moveAcrossHairline(folder, pinned: pinned, in: workspace)
        if pinned { roots.forEach { onTabPinned?($0) } }
      }
      // Pinned pages join the Pinned section's end one after the other; unpinned ones come under the New Page button
      // last first, so they end up in their order there.
      for tab in pinned ? ordered : ordered.reversed() where !withFolder.contains(ObjectIdentifier(tab)) {
        applyPin(pinned, to: tab)
        if pinned { onTabPinned?(tab) }
        relocate(tab)
      }
      FolderLayout.normalize(workspace)
    }
    guard !snapshots.isEmpty else { return false }
    // Each workspace's lock snapshot: its whole list.
    fx.registerUndo(title: pinned ? "Pinned" : "Unpinned", menuName: pinned ? "Pin" : "Unpin", stack: false, scope: .orderOf(workspaces),
                    undo: { for snapshot in snapshots { snapshot.restore(keepingAdditions: true) } }, cleanup: nil)
    return true
  }

  /// Puts a page whose lock just changed where the Pinned section's rule has it (`PinnedSection`):
  /// - a Main page outside folders: the Pinned section's end, or the first place under the hairline;
  /// - one in a folder on the other side of the hairline: out of that folder, to the same place;
  /// - a subpage pinned under a page that isn't above the hairline: a page of its own, at the Pinned section's end
  ///   (as Done on its page already leaves a pinned subpage on its own); under a page above it, it stays;
  /// - a subpage unpinned: it stays where it is;
  /// - a page in the split screen (one unpinned there, or in Agents, `PinnedSection.canPin`): it stays, and forgets a
  ///   folder on the other side of Main's hairline.
  private func relocate(_ tab: BrowserTab) {
    guard let workspace = tab.workspace else { return }
    guard FolderLayout.isMain(tab) else { return leaveFolderAcrossHairline(tab) }
    if let parent = tab.parent {
      guard tab.pinned, !(FolderLayout.isMain(parent) && PinnedSection.contains(parent)) else { return }
      PinnedSection.promote(tab)
    } else if let folder = FolderLayout.folder(of: tab) {
      guard folder.isPinned != tab.pinned else { return }
      tab.setMembership(nil)
    }
    let own: (BrowserTab) -> Bool = { $0 === tab || $0.parent === tab }
    moveBlock(workspace.tabs.filter(own), to: PinnedSection.boundaryIndex(in: workspace, excluding: own), in: workspace)
    if tab.pinned { putLastAboveHairline(tab) } else { putFirstUnderHairline(tab) }
  }

  /// A page that joins the Pinned section's end (pinned by Lock, dropped on the hairline) shows last there: the pinned
  /// folders without pages that showed after it (placed by their anchors, `FolderLayout.entries`) come before it
  /// (else a newly pinned subpage would show above the last folder).
  func putLastAboveHairline(_ root: BrowserTab) {
    guard PinnedSection.isEnabled, let workspace = root.workspace, !workspace.folders.isEmpty else { return }
    let entries = FolderLayout.entries(of: workspace)
    guard let place = entries.firstIndex(where: { entry in entry.families.contains { $0.root === root } }) else { return }
    for entry in entries[(place + 1)...] {
      guard case .folder(let folder, _) = entry, folder.isPinned, entry.families.isEmpty else { continue }
      folder.setAnchor(FolderAnchor(before: root.id))
    }
  }

  /// A page put first under the hairline (a New Page, one just unpinned) shows right under the New Page button: the
  /// folders without pages that showed above it there (placed by their anchors, `FolderLayout.entries`) come after it.
  func putFirstUnderHairline(_ root: BrowserTab) {
    guard PinnedSection.isEnabled, let workspace = root.workspace, !workspace.folders.isEmpty else { return }
    let entries = FolderLayout.entries(of: workspace)
    guard let place = entries.firstIndex(where: { entry in entry.families.contains { $0.root === root } }) else { return }
    for entry in entries[..<place] {
      guard case .folder(let folder, _) = entry, !folder.isPinned, entry.families.isEmpty else { continue }
      folder.setAnchor(FolderAnchor(after: root.id))
    }
  }

  /// A page put last in Main (a New Page when "Open new pages at" is Bottom) shows at the very end: unpinned folders
  /// without pages that showed after it (placed by their anchors, `FolderLayout.entries`) come before it.
  func putLastInMain(_ root: BrowserTab) {
    guard PinnedSection.isEnabled, let workspace = root.workspace, !workspace.folders.isEmpty else { return }
    let entries = FolderLayout.entries(of: workspace)
    guard let place = entries.firstIndex(where: { entry in entry.families.contains { $0.root === root } }) else { return }
    for entry in entries[(place + 1)...] {
      guard case .folder(let folder, _) = entry, !folder.isPinned, entry.families.isEmpty else { continue }
      folder.setAnchor(FolderAnchor(before: root.id))
    }
  }

  /// Keeps empty unpinned folders on the far side of `root` for its configured new-page edge.
  func putAtMainEdge(_ root: BrowserTab, position: NewPagePosition) {
    switch position {
    case .top: putFirstUnderHairline(root)
    case .bottom: putLastInMain(root)
    }
  }

  /// Before relocating an existing Main page `root` (e.g. reusing a fresh New Page after changing "Open new pages at"),
  /// re-anchors empty unpinned folders that pointed at `root` to their remaining neighbors so moving `root` never drags
  /// an empty folder across other pages.
  func detachEmptyFolderAnchors(from root: BrowserTab) {
    guard PinnedSection.isEnabled, let workspace = root.workspace, !workspace.folders.isEmpty else { return }
    let entries = FolderLayout.entries(of: workspace)
    func neighbor(_ other: FolderLayout.Entry) -> Bool {
      !other.families.isEmpty && !PinnedSection.holds(other) && !other.families.contains { $0.root === root }
    }
    for (i, entry) in entries.enumerated() {
      guard case .folder(let folder, _) = entry, !folder.isPinned, entry.families.isEmpty else { continue }
      guard folder.anchor.before == root.id || folder.anchor.after == root.id else { continue }
      folder.setAnchor(FolderAnchor(before: entries[(i + 1)...].first(where: neighbor)?.families.first?.root.id,
                                    after: entries[..<i].last(where: neighbor)?.families.last?.root.id))
    }
  }

  /// Moves `block` (pages of `workspace`, in their order) so it starts at `index` of the list as it is now.
  private func moveBlock(_ block: [BrowserTab], to index: Int, in workspace: Workspace) {
    guard !block.isEmpty else { return }
    let moving = Set(block.map(ObjectIdentifier.init))
    var array = workspace.tabs
    let before = array.prefix(max(0, index)).filter { moving.contains(ObjectIdentifier($0)) }.count
    array.removeAll { moving.contains(ObjectIdentifier($0)) }
    array.insert(contentsOf: block, at: min(max(0, index - before), array.count))
    workspace.reorderTabs(array)
  }

  // MARK: Folders

  /// "Lock Folder" / "Unlock Folder": the folder goes to the Pinned section's end with its pages pinned (each keeping
  /// the address it has), or comes down to the first place under the hairline with them unpinned. Subpages keep their
  /// own lock. Undoable.
  public func setPinned(_ pinned: Bool, for folder: PageFolder) {
    if pinned, folder.workspace?.isQuick == true { return refusePinInQuick() }
    guard PinnedSection.isEnabled, folder.isPinned != pinned, let workspace = folder.workspace else { return }
    let snapshot = PinSnapshot(workspace)
    FolderLayout.normalize(workspace)
    let count = workspace.tabs.filter { $0.folderID == folder.id && FolderLayout.isMain($0) && $0.parent == nil }.count
    if !workspace.isPrivate { Analytics.capture(.pagePinChanged(pinned: pinned, pages: count, folder: true)) }
    moveAcrossHairline(folder, pinned: pinned, in: workspace)
    fx.registerUndo(title: pinned ? "Folder pinned" : "Folder unpinned", menuName: pinned ? "Pin Folder" : "Unpin Folder", stack: false,
                    scope: .orderOf([workspace]), undo: { snapshot.restore(keepingAdditions: true) }, cleanup: nil)
    fx.present(toast: .init(title: "\(pinned ? "Pinned" : "Unpinned") “\(folder.displayName)”",
                            subtitle: count == 0 ? nil : "\(count) \(count == 1 ? "page" : "pages")",
                            icon: pinned ? "dew.pin.fill" : "dew.pin.slash.fill", sentiment: pinned ? .positive : .neutral,
                            primary: true, showsUndo: true))
  }

  /// The folder takes `pinned` with its pages and goes to its place on that side of the hairline: the Pinned section's
  /// end, or the first place under the New Page button. (Also a folder without pages dropped on the hairline or a New Page
  /// button, `TabDropResolver`.)
  func moveAcrossHairline(_ folder: PageFolder, pinned: Bool, in workspace: Workspace) {
    let own: (BrowserTab) -> Bool = { $0.folderID == folder.id && FolderLayout.isMain($0) }
    let pages = workspace.tabs.filter(own)
    // Where it goes, read while it's still on its side.
    let index = PinnedSection.boundaryIndex(in: workspace, excluding: own)
    let others = FolderLayout.entries(of: workspace, excluding: own)
    let lastAbove = others.last { PinnedSection.holds($0) && !$0.families.isEmpty }?.families.last?.root.id
    let firstUnder = others.first { !PinnedSection.holds($0) && !$0.families.isEmpty }?.families.first?.root.id
    applyPin(pinned, toFolder: folder)
    moveBlock(pages, to: index, in: workspace)
    // Without pages it shows by its anchor: after the last page above the hairline, or before the first one under it.
    folder.setAnchor(pinned ? FolderAnchor(after: lastAbove) : FolderAnchor(before: firstUnder))
    FolderLayout.normalize(workspace)
  }

  /// Lock in Quick: refused, with a toast saying to move the page out first.
  private func refusePinInQuick() {
    fx.present(toast: .init(title: "Pinning is off in \(Workspace.quickTitle)", subtitle: Self.moveOutOfQuickFirst, icon: "hand.raised.fill", sentiment: .negative))
  }

  /// Pin of a page in the Side section: refused (`PinnedSection.canPin`). A pair is pinned through its main page.
  private func refusePinInSide(paired: Bool) {
    fx.present(toast: .init(title: Self.sidePagesCantBePinned, subtitle: paired ? "Pin its main page to pin the pair." : "Move it to Main to pin it.",
                            icon: "hand.raised.fill", sentiment: .negative))
  }

  /// What Pin says on a page in the Side section (the toast, the command bar's Pin side page).
  public static let sidePagesCantBePinned = "Side pages can't be pinned"

  // MARK: Existing data

  /// Makes every workspace follow the Pinned section's rule (`PinnedSection.repair`): at launch and after a sync
  /// batch, for a Mac on an earlier build; `migrating` at the first launch with the Pinned section, for the folders of
  /// data from before it. The changes are saved and synced like any made by hand.
  public func repairPinnedSections(migrating: Bool = false) {
    for workspace in library.workspacesArray + library.archivedWorkspacesArray {
      if PinnedSection.repair(workspace, migrating: migrating) { FolderLayout.normalize(workspace) }
    }
  }
}

/// A workspace's locks, pages' parents, folders and order, to undo a lock change (`BrowserActions.setPinned`).
@MainActor
struct PinSnapshot {
  weak var workspace: Workspace?
  let folders: FolderSnapshot
  let pages: [(tab: BrowserTab, pinned: Bool, pinnedURL: URL?, parent: BrowserTab?, side: Bool)]
  let folderPins: [(folder: PageFolder, pinned: Bool)]

  init(_ workspace: Workspace) {
    self.workspace = workspace
    folders = FolderSnapshot(workspace)
    pages = workspace.tabs.map { ($0, $0.pinned, $0.pinnedURL, $0.parent, $0.displayInSideView) }
    folderPins = workspace.folders.map { ($0, $0.isPinned) }
  }

  /// Whether a page's or a folder's lock isn't what it was (a drop across the hairline: `TabDropResolver`).
  var pinsChanged: Bool {
    pages.contains { $0.tab.pinned != $0.pinned } || folderPins.contains { $0.folder.isPinned != $0.pinned }
  }

  /// Back as it was, for the pages still in the workspace: their locks, pinned addresses and parents, then the folders,
  /// each page's folder and the order (`FolderSnapshot.restore`). With `actions`, a page a drop brought from the split
  /// screen into Main (or the other way) goes back first. `keepingAdditions`: a change that made and removed no folder
  /// or divider (a lock, a drop across the hairline) leaves the ones made since alone.
  func restore(using actions: BrowserActions? = nil, keepingAdditions: Bool = false) {
    guard let workspace else { return }
    if let actions {
      for page in pages where page.tab.workspace === workspace && page.tab.parent == nil && page.tab.displayInSideView != page.side {
        actions.toggleTabInSideView(page.tab, userInitiated: false)
      }
    }
    for (folder, pinned) in folderPins where folder.isPinned != pinned { folder.isPinned = pinned }
    for page in pages where page.tab.workspace === workspace {
      if page.tab.pinned != page.pinned { page.tab.pinned = page.pinned }
      if page.tab.pinnedURL != page.pinnedURL { page.tab.pinnedURL = page.pinnedURL }
      if page.tab.parent !== page.parent, page.parent == nil || page.parent?.workspace === workspace { page.tab.parent = page.parent }
    }
    // A page in Side now (another Mac moved it since) doesn't get a pin back there (`PinnedSection.canPin`).
    for page in pages where page.tab.workspace === workspace && page.tab.pinned && !PinnedSection.canPin(page.tab) {
      page.tab.pinned = false
      page.tab.pinnedURL = nil
    }
    folders.restore(keepingAdditions: keepingAdditions)
  }
}
