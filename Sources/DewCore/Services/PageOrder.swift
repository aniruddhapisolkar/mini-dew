import Foundation

@MainActor
public enum PageOrder {
  /// Puts the workspace's pages in `roots`' order, each page's subpages after it as they are.
  /// False when it couldn't (the pages changed under it): nothing moved.
  @discardableResult
  public static func reorder(_ workspace: Workspace, roots: [BrowserTab]) -> Bool {
    var children: [ObjectIdentifier: [BrowserTab]] = [:]
    for tab in workspace.tabs { if let parent = tab.parent { children[ObjectIdentifier(parent), default: []].append(tab) } }
    let ordered = roots.flatMap { [$0] + (children[ObjectIdentifier($0)] ?? []) }
    guard ordered.count == workspace.tabs.count else { return false }
    workspace.reorderTabs(ordered)
    return true
  }
}
