import Foundation

/// Which workspaces a window's sidebar draws (the column, the workspace row and its grid, the bottom bar, the switcher
/// HUD) and what ⌘1…⌘9 go to there: the visible ones, the person's then Dew's own (Junk drawer, then Agents,
/// `Workspace.specialRank`). The "+" is always "+": no quick workspace stands for it.
@MainActor
public enum SidebarWorkspaces {
  /// The visible workspaces, in order, that the sidebar of the window showing `own` draws (the same in every window).
  public static func shown(in library: BrowserLibrary, window own: Workspace?) -> [Workspace] {
    library.visibleWorkspaces
  }
}
