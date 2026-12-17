import Foundation

/// The app's extensions system as seen by commands and modals (installed on `CommandEnvironment.extensions`). When set,
/// commands use it instead of the `CommandContext` extension hooks, so `AppState` doesn't need to implement them.
@MainActor
public protocol ExtensionCommandHandling: AnyObject {
  /// Active extensions of the current workspace, launcher order.
  var activeExtensionSummaries: [ExtensionSummary] { get }
  func toggleExtensionPopup(_ extensionID: String)
  /// The "Activate the extension" shortcuts of the active extensions, as the page in front's profile has them now
  /// (`KeyEventPipeline`, step 15: the key toggles that extension's popup).
  var actionShortcuts: [ExtensionActionShortcut] { get }
  func importUnpackedExtension()
  /// The command system's modal changed (a centered popup replaced by another modal must close).
  func modalDidChange(from oldValue: Modal?, to newValue: Modal?)
  /// The default password manager when it is an active extension (P opens its popup).
  var defaultPasswordManagerExtensionID: String? { get }
  /// The other browsers' extensions from folders imports found (`dew://unpacked-extensions`), and how many of them aren't
  /// in Dew yet.
  var unpackedExtensionsFound: Int { get }
  var unpackedExtensionsToAdd: Int { get }
  /// Opens their page (`dew://unpacked-extensions`).
  func openUnpackedExtensionsPage()
}

public extension ExtensionCommandHandling {
  var actionShortcuts: [ExtensionActionShortcut] { [] }
  var unpackedExtensionsFound: Int { 0 }
  var unpackedExtensionsToAdd: Int { 0 }
  func openUnpackedExtensionsPage() {}
}

public extension CommandEnvironment {
  var activeExtensions: [ExtensionSummary] { extensions?.activeExtensionSummaries ?? context.activeExtensions }

  func toggleExtensionPopup(_ extensionID: String) {
    if let extensions { extensions.toggleExtensionPopup(extensionID) } else { context.toggleExtensionPopup(extensionID) }
  }

  func importUnpackedExtension() {
    if let extensions { extensions.importUnpackedExtension() } else { context.importUnpackedExtension() }
  }
}

/// A password-manager / ad-blocker choice (built-in, an extension, or none).
public struct ExtensionDefaultChoice: Identifiable, Equatable {
  public var id: String
  public var title: String
  public var subtitle: String?
  public var icon: IconSpec
  public var help: String?
  public var isExtension: Bool { id != ExtensionDefaults.builtIn && id != ExtensionDefaults.off }

  public init(id: String, title: String, subtitle: String? = nil, icon: IconSpec, help: String? = nil) {
    self.id = id
    self.title = title
    self.subtitle = subtitle
    self.icon = icon
    self.help = help
  }
}

/// Default password manager / ad blocker choices (Preferences › Customize, onboarding), provided by the app's extensions
/// system (installed on `CommandEnvironment.extensions`).
@MainActor
public protocol ExtensionDefaultsProviding: AnyObject {
  var passwordManagerChoices: [ExtensionDefaultChoice] { get }
  var adBlockerChoices: [ExtensionDefaultChoice] { get }
  /// Normalized id of the default password manager (`ExtensionDefaults.builtIn`, `.off` or an extension id).
  var currentPasswordManager: String { get }
  /// `ExtensionDefaults.builtIn` (Dew's, uBlock Origin Lite, not installed yet), `.off`, or an extension id (uBlock
  /// Origin Lite's once Dew installed it).
  var currentAdBlocker: String { get }
  /// A pick in the app (Settings, the choosers): one not installed yet installs in the background, and says so once
  /// it's in (or couldn't be).
  func setDefaultPasswordManager(_ id: String)
  func setDefaultAdBlocker(_ id: String)
  /// Setup's pick: quiet. Dew's own ad blocker installs once the person leaves Browse in peace (`installDewAdBlocker`).
  func setDefaultInSetup(_ id: String, kind: ExtensionDefaultKind)
  /// What the pickers show as picked (Setup's rows, Settings' `SettingsDefaultPicker`): a pick still installing
  /// (`ExtensionsModel.pendingDefaults`), else the default. Display only: the default (what fills in, what blocks) stays
  /// the current one until the pick's install is in. (Settings says "Installing <name>…" under it meanwhile.)
  func shownDefault(_ kind: ExtensionDefaultKind) -> String
  /// The pick's extension while it isn't in (Settings' rows): installing, or it didn't install (with Try again); nil
  /// when nothing waits.
  func defaultInstall(_ kind: ExtensionDefaultKind) -> DefaultExtensionInstall?
  /// Try again.
  func retryDefaultInstall(_ kind: ExtensionDefaultKind)
}

/// A default's extension still to come in, for Settings' rows (`SettingsDefaultPicker`).
public struct DefaultExtensionInstall: Equatable, Sendable {
  public var name: String
  public var isInstalling: Bool
  /// Its last try failed: the row shows the problem (while a retry runs too).
  public var hasFailed: Bool
  public init(name: String, isInstalling: Bool, hasFailed: Bool = false) {
    self.name = name
    self.isInstalling = isInstalling
    self.hasFailed = hasFailed
  }
}
