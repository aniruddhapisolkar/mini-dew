import Foundation

/// What Dew tells the user about workspace profiles (`BrowserProfile`). Extensions are installed
/// in every profile; a profile other than Personal has its own copy of each, so an extension's own sign-in / data is per
/// profile.
public enum WorkspaceProfileTexts {
  /// Workspace settings › "Profile".
  public static let profileHint =
    "Workspaces on the same profile share cookies and logins. Put this workspace on another profile to be logged in to other accounts here. Your extensions are installed in every profile, with their own sign-in."
  /// Workspace settings › "Profile" while Incognito is on.
  public static let profileWhileIncognitoHint =
    "Incognito pages don't use a profile: each has its own cookies. The workspace goes back to this profile when Incognito is off."
  /// Workspace settings › "Incognito": every page has its own cookies, deleted when the page closes.
  public static let incognitoHint =
    "History won't be saved, and cookies will be deleted when you close the page: every page has its own. Your extensions run here too."
  /// Workspace settings › "Theme": the workspace's own colors (`Workspace.theme`).
  public static let themeHint =
    "Give this workspace colors of its own, whatever the app's theme is. Pages keep the app's light or dark."
  /// Workspace settings › "Theme" while Incognito is on.
  public static let themeWhileIncognitoHint =
    "Incognito keeps its own dark look. The workspace's colors come back when Incognito is off."
  /// Extensions manager, under a workspace on a profile other than Personal.
  public static let extensionsInSeparateProfile = "This workspace's profile keeps its own sign-ins: its extensions keep their own sign-in and settings."
}
