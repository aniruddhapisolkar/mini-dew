import Foundation

/// The statics shared code reads from the theme picker (DewApp's `ThemePicker`).
public enum ThemePickerView {
  /// What the picker (and Settings' Theme row) says in an incognito workspace, in place of its controls. The picker's
  /// card puts each sentence in its own paragraph; elsewhere it's one line. (`ThemePickerView.incognitoMessageParts`.)
  public static let incognitoMessageParts = ["Incognito has its own look.", "Switch to another workspace to change your theme."]
  public static let incognitoMessage = incognitoMessageParts.joined(separator: " ")
  /// Settings › Look's Theme row while the current workspace has colors of its own (`Workspace.theme`): the app's theme
  /// changes the other workspaces.
  public static let ownWorkspaceThemeMessage = "This workspace has its own theme."
}
