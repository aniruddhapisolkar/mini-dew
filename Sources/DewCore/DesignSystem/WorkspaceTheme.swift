import Foundation

/// A workspace's own colors (`Workspace.theme`): which look a window shows, and which workspaces may have them.
///
/// The app's theme (Magic, Light, Dark, System or Personal) is every workspace's default. A workspace can have Personal
/// colors of its own in its place, whatever that default is: everything on Magic, one workspace purple. Only the
/// colors: its light or dark stays the app's (`inheritedAppearance`), as web pages have one scheme for the whole engine
/// (`EnginePreferences.applyColorScheme`), so a window and its pages always agree.
public enum WorkspaceTheme {
  /// What a window shows: the theme setting and the Personal colors the palette takes (`Palette.setting`,
  /// `Palette.customTheme`).
  public struct Effective: Equatable, Sendable {
    public var setting: ColorSchemeSetting
    public var customTheme: CustomTheme

    public init(setting: ColorSchemeSetting, customTheme: CustomTheme) {
      self.setting = setting
      self.customTheme = customTheme
    }
  }

  /// The theme a window shows, first that applies: Catch the Raccoon's night (Dark), the app's theme while the app's
  /// picker is open over the window (`previewsApp`: the window is its preview), the workspace's own colors,
  /// the app's theme. Incognito's Ink glass wins over all of them in the palette
  /// itself (`Palette.incognito`). The workspace's colors take the app's light or dark (`inheritedAppearance`), whatever
  /// they were saved with: that is never written back.
  public static func effective(app setting: ColorSchemeSetting, appTheme: CustomTheme, workspace: CustomTheme?,
                               raccoonNight: Bool = false, previewsApp: Bool = false) -> Effective {
    if raccoonNight { return Effective(setting: .dark, customTheme: appTheme) }
    guard !previewsApp, let workspace else { return Effective(setting: setting, customTheme: appTheme) }
    var theme = workspace
    theme.appearance = inheritedAppearance(setting, appTheme: appTheme)
    return Effective(setting: .custom, customTheme: theme)
  }

  /// A workspace's light or dark: the app's. Light and Dark keep theirs, Personal its own, and Magic and System follow
  /// the Mac, as their web pages do.
  public static func inheritedAppearance(_ setting: ColorSchemeSetting, appTheme: CustomTheme) -> CustomTheme.Appearance {
    switch setting {
    case .light: return .light
    case .dark: return .dark
    case .custom: return appTheme.appearance
    case .system, .magic: return .auto
    }
  }

  /// The colors a workspace's picker starts from when it has none of its own: the app's Personal colors.
  public static func seed(from appTheme: CustomTheme) -> CustomTheme { saved(appTheme, over: nil) }

  /// A workspace's colors as they're saved over what it had (`old`): with the light or dark it had (`.auto` unless a
  /// later build gave it one), whatever the seed or a preset had, so the app's light or dark never becomes part of them.
  public static func saved(_ theme: CustomTheme, over old: CustomTheme?) -> CustomTheme {
    var theme = theme
    theme.appearance = old?.appearance ?? .auto
    return theme
  }

  /// Whether a workspace may have colors of its own: not Junk drawer or Agent hub (Dew's own, which aren't the
  /// person's to edit, `BrowserActions.editWorkspace`), not the tour's Playground, and not while it's incognito (Ink
  /// glass shows there; its colors are kept for when it isn't).
  @MainActor
  public static func allows(_ ws: Workspace) -> Bool { !ws.isBuiltIn && !ws.isPrivate }
}
