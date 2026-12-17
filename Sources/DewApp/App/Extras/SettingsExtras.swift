import AppKit
import DewCore

extension AppExtras {
  static var settings: (any SettingsExtras)? { object as? any SettingsExtras }
}

/// Settings' private pages: AI (Dew Agent's switches, Hindsight, outside agents) and Plan & usage, and Dew Agent's row on
/// a login's card. Without them, Advanced hosts Outside agents and Agent access.
@MainActor
protocol SettingsExtras: AnyObject {
  /// Settings › AI. `navigate` shows another tab or opens a sub-page's sheet.
  func aiPage(env: CommandEnvironment, app: AppState, navigate: @escaping (PreferencesCategory) -> Void) -> NSView
  /// Settings › Plan & usage. `present` opens one of its sheets over Settings.
  func planPage(env: CommandEnvironment, app: AppState, present: @escaping (SettingsSheet) -> Void) -> NSView
  /// The row under a saved login's fields while it isn't being edited (what Dew Agent may do with it).
  func loginRow(system: PasswordsSystem, credential: SavedCredential, accent: NSColor, changed: @escaping () -> Void)
    -> (any LoginCardRow)?
}

/// A row on a saved login's card, under its fields (`SettingsExtras.loginRow`).
@MainActor
protocol LoginCardRow: NSView {
  /// The theme's accent, set again when it changes.
  var accent: NSColor { get set }
  func height(width: CGFloat) -> CGFloat
}
