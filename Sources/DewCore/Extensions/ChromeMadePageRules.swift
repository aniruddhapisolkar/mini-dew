import Foundation

/// What becomes of a page Chrome made by itself (an extension's `tabs.create` / `windows.create`): shown, held for the
/// tour after Set Up, or closed unseen (`TabRuntime.fateOfChromeMadeTab`). The app keeps the state
/// (`ExtensionPagesAfterTour`); these are its rules.
///
/// - A page the person's click asked for is shown, and lets the same extension's held pages come too. Chromium's tag
///   says so (patch 0060, `ExtensionOpener.isTagged`); without it, a page that comes within `clickWindow` of the person
///   opening an extension in Dew counts as that extension's click.
/// - An import's extension whose own data came over has nothing to set up: what it opens by itself is closed while it
///   installs (to `installClosing` after), and in Set Up through `afterSetupClosing` after Set Up ends.
/// - Any other import's extension: held through Set Up and its tour; outside them (Import from Browser) closed while it
///   installs, as before.
/// - A pop-up window is the person in the middle of something (an unlock or passkey confirmation, `launchWebAuthFlow`,
///   a service worker's `windows.create` for a sign-in): never held.
/// - An extension the person opened in Dew is in use: what it opens by itself comes, for the rest of the hold.
/// - Anything else: held while the hold is on, else shown.
public enum ChromeMadePageRules {
  public static let clickWindow: TimeInterval = 3
  public static let afterSetupClosing: TimeInterval = 15
  public static let installClosing: TimeInterval = 10

  /// An import's install of an extension, this launch.
  public struct ImportedInstall: Equatable, Sendable {
    public var dataCameOver: Bool
    /// nil while it installs.
    public var endedAt: Date?
    public init(dataCameOver: Bool, endedAt: Date? = nil) {
      self.dataCameOver = dataCameOver
      self.endedAt = endedAt
    }
  }

  public struct State {
    /// Pages wait now (Set Up, or the tour after it).
    public var holds: Bool
    /// Set Up is showing (not ended this launch or before).
    public var inSetup: Bool
    /// When Set Up ended this launch.
    public var setupEndedAt: Date?
    public var imports: [String: ImportedInstall]
    /// When the person last opened each extension in Dew (its icon, its pop-up's key, its side panel).
    public var openedByPerson: [String: Date]
    public init(holds: Bool, inSetup: Bool, setupEndedAt: Date? = nil, imports: [String: ImportedInstall] = [:],
                openedByPerson: [String: Date] = [:]) {
      self.holds = holds
      self.inSetup = inSetup
      self.setupEndedAt = setupEndedAt
      self.imports = imports
      self.openedByPerson = openedByPerson
    }
  }

  public struct Decision: Equatable {
    public var fate: TabRuntime.ChromeMadeTabFate
    /// The person is using this extension: its held pages come now.
    public var releases: String?
  }

  /// `popup`: a pop-up window (`OpenDisposition.newPopup`), not a tab.
  public static func decide(_ opener: ExtensionOpener?, popup: Bool = false, _ state: State, now: Date) -> Decision {
    var opener = opener
    var byClick = opener?.isTagged == true && opener?.byClick == true
    if opener?.isTagged != true, let (id, when) = state.openedByPerson.max(by: { $0.value < $1.value }),
       now.timeIntervalSince(when) <= clickWindow, opener == nil || opener?.extensionID == id {
      opener = ExtensionOpener(extensionID: id, byClick: true, isTagged: false)
      byClick = true
    }
    if byClick { return Decision(fate: .show, releases: state.holds ? opener?.extensionID : nil) }
    if let id = opener?.extensionID, let install = state.imports[id], closes(install, state, now: now) {
      return Decision(fate: .close, releases: nil)
    }
    if popup { return Decision(fate: .show, releases: nil) }
    if state.holds, let id = opener?.extensionID, state.openedByPerson[id] != nil {
      return Decision(fate: .show, releases: nil)
    }
    return Decision(fate: state.holds ? .hold : .show, releases: nil)
  }

  private static func closes(_ install: ImportedInstall, _ state: State, now: Date) -> Bool {
    let installing = install.endedAt.map { now.timeIntervalSince($0) <= installClosing } ?? true
    guard install.dataCameOver else { return !state.holds && installing }
    if installing || state.inSetup { return true }
    return state.setupEndedAt.map { now.timeIntervalSince($0) <= afterSetupClosing } ?? false
  }
}
