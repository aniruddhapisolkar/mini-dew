import Foundation

/// Make/remove subtab compute.
@MainActor
public enum SubtabUseCase {
  /// The tab `tab` should become a child of (nearest tab above in its list sharing its parent), or nil
  /// if not allowed (no workspace, already a subtab, first tab, nothing above).
  public static func attachmentParent(for tab: BrowserTab) -> BrowserTab? {
    guard let workspace = tab.workspace else { return nil }
    guard tab.parent == nil else { return nil }
    guard workspace.tabsArray.first != tab else { return nil }
    let tabList = !tab.displayInSideView ? workspace.primaryTabs : workspace.secondaryTabs
    guard let indexInTabList = tabList.firstIndex(of: tab) else { return nil }
    let candidate = tabList[..<indexInTabList].last(where: { $0.parent == tab.parent })
    // Not across the hairline: the first page under it isn't made a subpage of the last pinned one (`PinnedSection`).
    if let candidate, PinnedSection.contains(candidate) != PinnedSection.contains(tab) { return nil }
    // Not into another folder or divider, or out of one (`FolderLayout`).
    if let candidate, !workspace.folders.isEmpty, FolderLayout.membership(of: candidate) != FolderLayout.membership(of: tab) {
      return nil
    }
    return candidate
  }
}
