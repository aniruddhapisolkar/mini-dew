import Foundation

/// The Pinned section: pinned pages get their own section above the hairline, so Tidy and Clear act only on the pages
/// below, and folders can go in it too. A workspace's Main list shows, top to bottom, the Pinned section (its
/// pinned pages, each with its subpages, and its pinned folders, `PageFolder.isPinned`), the hairline with Tidy and
/// Clear, the New Page button, and the rest.
///
/// The rule: a Main page that isn't a subpage is above the hairline exactly when it's pinned, and a subpage is where
/// its page is. So a page pinned goes up, one unpinned comes down, a page dropped on one side takes that side's lock,
/// and every page of a pinned folder is pinned (`BrowserActions.setPinned`). `Workspace.tabs` keeps that order
/// (`FolderLayout.normalize`), so the next page, sync and the `dew` CLI follow what shows. The Side section has no
/// line and nothing pinned: a side page can't be pinned (`canPin`), and one that goes to Side lets go of its pin. A
/// pair is pinned through its main page: its row goes to the Pinned section with both halves.
@MainActor
public enum PinnedSection {
  /// Whether the entry shows above the hairline: a pinned folder, or a pinned page outside folders.
  /// Off while Classic sidebar is on (Settings › Advanced › Experimental), which turns both features off: nothing here
  /// applies, and the sidebar is as it is without the Pinned section. No line splits the
  /// list, pinned pages stay where they are ("Keep pinned pages on top" orders them as it did, `PinnedTabOrdering`),
  /// Clear closes every unpinned page, and data from before isn't touched (`repair`). The app sets it from
  /// `Preferences.pinnedSectionEnabled`, at launch and on every flip (`AppServices.pinnedSectionSwitched`).
  public static var isEnabled = true

  /// Whether `folder` is a pinned folder now: with Classic sidebar on, none is (one pinned while it was off is a plain
  /// folder until it's off again).
  public static func isPinned(_ folder: PageFolder) -> Bool { isEnabled && folder.isPinned }

  public static func holds(_ entry: FolderLayout.Entry) -> Bool {
    guard isEnabled else { return false }
    switch entry {
    case .page(let family): return family.root.pinned
    case .folder(let folder, _): return folder.isPinned
    }
  }

  /// Whether page `tab` shows above its list's line: in Main, its page (itself, or its parent) is pinned outside
  /// folders, or in a pinned folder. A side page paired with a main page where that page is (it shows in its row, which
  /// Clear leaves alone above the line); another side page never (the Side section has no line), but in Agents, whose
  /// pages beside a thread stay in its rows.
  public static func contains(_ tab: BrowserTab) -> Bool {
    guard isEnabled else { return false }
    if tab.displayInSideView {
      if let main = tab.workspace?.attachedMain(of: tab) { return contains(main) }
      return tab.pinned && canPin(tab)
    }
    let root = tab.parent.flatMap { FolderLayout.isMain($0) ? $0 : nil } ?? tab
    if let folder = FolderLayout.folder(of: root) { return folder.isPinned }
    return root.pinned
  }

  /// Whether `tab` can be pinned: a Main page. A side page can't, paired with a main page or not:
  /// the Side section has no pinned part, a page that goes to Side lets go of its pin
  /// (`BrowserActions.unpinGoingToSide`), and a pair is pinned through its main page. With Classic sidebar on too. Not
  /// in Agents, whose pages shown beside a thread stay in its rows (`BrowserActions.setBesideInHub`).
  /// A New Page can't either: it has nothing to keep. Pin is grayed out or not offered on it, and a drop that would pin
  /// it puts it at the top of Main. One made in a pinned folder takes the folder's pin with its first address
  /// (`BrowserTab.url`).
  public static func canPin(_ tab: BrowserTab) -> Bool {
    !tab.isNewPage && (!tab.displayInSideView || tab.workspace?.isAgents == true)
  }

  /// Whether a drag's pages can go to the Pinned section: a New Page goes to the top of Main instead, as in Quick. (A
  /// side page can: the drop takes it out of the Side section first.)
  public static func canPin(_ drag: TabDragSession) -> Bool {
    drag.draggedFolder != nil || !drag.roots.contains(where: \.isNewPage)
  }

  /// Whether the workspace shows a Pinned section: its list starts with a pinned page outside folders, or a pinned
  /// folder (as the rows have it: a pinned page in a folder under the hairline, data from a Mac on an earlier build,
  /// shows in that folder).
  public static func isShown(in workspace: Workspace) -> Bool {
    FolderLayout.entries(of: workspace).first.map(holds) ?? false
  }

  /// The hairline's place in `Workspace.tabs` (leaving out `excluded`, the pages being moved): the index of the first
  /// Main page under it, else right after the last Main page, else the list's end. A page put there is the last of the
  /// Pinned section when it's pinned, and the first under the New Page button when it isn't.
  public static func boundaryIndex(in workspace: Workspace, excluding excluded: (BrowserTab) -> Bool = { _ in false }) -> Int {
    boundaryIndex(in: workspace, entries: FolderLayout.entries(of: workspace, excluding: excluded))
  }

  /// `boundaryIndex`, from `entries`: the workspace's entries as they are now (`FolderLayout.entries(of:)`).
  static func boundaryIndex(in workspace: Workspace, entries: [FolderLayout.Entry]) -> Int {
    let tabs = workspace.tabs
    if let first = entries.first(where: { !holds($0) && !$0.families.isEmpty })?.families.first?.root,
       let index = tabs.firstIndex(where: { $0 === first }) {
      return index
    }
    if let last = entries.last(where: { !$0.families.isEmpty })?.families.last?.tabs.last,
       let index = tabs.firstIndex(where: { $0 === last }) {
      return index + 1
    }
    return tabs.count
  }

  /// The pages above the hairline, top to bottom (subpages too).
  public static func pages(in workspace: Workspace) -> [BrowserTab] {
    FolderLayout.entries(of: workspace).filter(holds).flatMap(\.families).flatMap(\.tabs)
  }

  /// Makes subpage `tab` a page of its own, outside folders, right above the page it was under: out of that page's
  /// family in the list, so the subpages after it stay that page's (a page's subpages are the rows right after it,
  /// `FolderLayout.entries`). Where it then shows follows its lock (`FolderLayout.normalize`).
  public static func promote(_ tab: BrowserTab) {
    guard let parent = tab.parent else { return }
    tab.parent = nil
    tab.setMembership(nil)
    if let workspace = tab.workspace, workspace === parent.workspace, let index = workspace.tabs.firstIndex(of: parent) {
      workspace.insertIntoTabs(tab, at: index)
    }
  }

  // MARK: Clear

  /// Whether Clear closes `tab`: unpinned, and not above the hairline (an unpinned subpage of a pinned page
  /// stays with it). Unlocked pages in folders under the hairline and in the split screen go, as before. A thread's chat
  /// in Agents never goes: only its row's Done archives it (`markAgentThreadDone`), so its thread keeps its row.
  public static func isClearTarget(_ tab: BrowserTab) -> Bool {
    !tab.pinned && !contains(tab) && tab.dewPage != .agentThread
  }

  /// Whether Clear closes `tab` now: a clear target that isn't open in its workspace's panes (`isPrimary`,
  /// `isSecondary`: the page you're on, and the split screen's other side, or a pair's side page, with it). Clear keeps
  /// what's open and closes the rest (2026-12-04), so it never changes the pages shown. `isClearTarget` stays the page's
  /// own rule (what Done and its tips read).
  public static func closedByClear(_ tab: BrowserTab) -> Bool {
    isClearTarget(tab) && !tab.isPrimary && !tab.isSecondary
  }

  /// The pages Clear closes, in the workspace's order: what its hover strikes through, what its question counts, and
  /// what it closes.
  public static func clearTargets(in workspace: Workspace) -> [BrowserTab] {
    workspace.tabs.filter(closedByClear)
  }

  // MARK: Existing data, and another Mac's changes

  /// The id of the pinned twin of a folder (or divider) that held pinned and unpinned pages (`repair`): made from its
  /// own, so two Macs updating on their own make the same folder, not two.
  public static func twinID(of id: UUID) -> UUID {
    var u = id.uuid
    // The last eight bytes turned by one, each with a mask: another id (ids are random), the same on every Mac, and a
    // twin's twin isn't the folder again. The version and variant bits (bytes 6 and 8) are kept as they are.
    let tail = [u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
    u.9 = tail[2] ^ 0xA5
    u.10 = tail[3] ^ 0x5A
    u.11 = tail[4] ^ 0xA5
    u.12 = tail[5] ^ 0x5A
    u.13 = tail[6] ^ 0xA5
    u.14 = tail[7] ^ 0x5A
    u.15 = tail[1] ^ 0xA5
    return UUID(uuid: u)
  }

  /// Makes the workspace follow the rule. Changes nothing in a workspace that follows it. Returns whether anything
  /// changed; the order follows with `FolderLayout.normalize`.
  ///
  /// Every time (launch, after a sync batch): a pinned subpage of a Main page under the hairline becomes a page of its own, so it
  /// goes above the hairline (a Mac on an earlier build can lock one where it is). Nothing else: a folder and its pages
  /// can come from another Mac in separate batches, and settling them in between would undo what was done there (only
  /// the one-time update may change a folder's lock or make a folder). Until then a folder
  /// shows on its own side with all its pages, and Clear spares what's pinned or above the hairline either way.
  ///
  /// `migrating` (once per Mac, the first launch with the Pinned section, `BrowserActions.repairPinnedSections`): the
  /// folders of data from before it.
  /// - A folder under the hairline whose pages are all pinned (and that has some) becomes a pinned folder.
  /// - One holding both keeps its unpinned pages; the pinned ones go to a pinned twin with its name and icon
  ///   (`twinID`, the one already there when another Mac made it): a divider holding only pinned pages goes over as it
  ///   is, one holding both gets a twin too.
  /// - An unpinned page in a pinned folder leaves it.
  ///
  /// Every time, with Classic sidebar on too: a side page lets go of its pin (`canPin`; pinned on a Mac on an earlier
  /// build, or before side pages lost theirs).
  @discardableResult
  public static func repair(_ workspace: Workspace, migrating: Bool = false) -> Bool {
    var changed = false
    for tab in workspace.tabs where tab.pinned && !canPin(tab) {
      tab.pinned = false
      tab.pinnedURL = nil
      changed = true
    }
    guard isEnabled else { return changed }
    for tab in workspace.tabs where tab.pinned && FolderLayout.isMain(tab) {
      // (Under a page above the hairline, an unpinned one in a pinned folder too, it stays: `BrowserActions.relocate`.)
      guard let parent = tab.parent, !(FolderLayout.isMain(parent) && contains(parent)) else { continue }
      promote(tab)
      changed = true
    }
    guard migrating else { return changed }
    for folder in workspace.folders {
      // Every page naming it, wherever it is now (the split screen): they come back into it.
      let roots = workspace.tabs.filter { $0.parent == nil && $0.folderID == folder.id }
      // A fresh New Page waits for its address (`BrowserActions.newPage(in:)`).
      let pinned = roots.filter(\.pinned), unpinned = roots.filter { !$0.pinned && !$0.isFreshNewPage }
      if folder.isPinned {
        for page in unpinned {
          page.setMembership(nil)
          changed = true
        }
        continue
      }
      guard !pinned.isEmpty else { continue }
      changed = true
      guard !unpinned.isEmpty else {
        folder.isPinned = true
        continue
      }
      let twin = workspace.folder(withID: twinID(of: folder.id)) ?? {
        let made = PageFolder(id: twinID(of: folder.id), name: folder.name, icon: folder.icon, isCollapsed: folder.isCollapsed,
                              isPinned: true)
        workspace.insertFolder(made)
        return made
      }()
      if !twin.isPinned { twin.isPinned = true }
      // (One that went over with its divider is the twin's already.)
      for page in pinned where page.folderID == folder.id {
        guard let id = page.dividerID, let source = folder.divider(withID: id) else {
          page.setMembership(FolderMembership(folderID: twin.id))
          continue
        }
        // A divider holding only pinned pages goes over as it is; one holding both gets a twin.
        if !unpinned.contains(where: { $0.dividerID == id }) {
          folder.removeDivider(source)
          twin.insertDivider(source, at: twin.dividers.count)
          for other in pinned where other.dividerID == id { other.setMembership(FolderMembership(folderID: twin.id, dividerID: id)) }
          continue
        }
        let divider = twin.divider(withID: twinID(of: id)) ?? {
          let made = PageDivider(id: twinID(of: id), name: source.name, icon: source.icon, isCollapsed: source.isCollapsed)
          twin.insertDivider(made, at: twin.dividers.count)
          return made
        }()
        page.setMembership(FolderMembership(folderID: twin.id, dividerID: divider.id))
      }
    }
    return changed
  }
}
