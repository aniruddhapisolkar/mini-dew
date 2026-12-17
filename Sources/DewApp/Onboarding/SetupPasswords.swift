import AppKit
import DewCore

/// Passwords: who fills them in (AutoFill's menu), and what else fills in while that's picked
/// (`SetupAgentsStep.passwordsRows`), or how many came over. Picking where passwords live changes no other choice.
@MainActor
final class PasswordsColumn: SetupPageColumn {
  private let passwords: SetupSettingRow
  private let managerMenu = SetupGlassMenuPresenter()
  /// The rows under AutoFill shown: the manager picked, and the private rows' key.
  private var shownRows: String?

  init(app: AppState, system: OnboardingSystem) {
    passwords = SetupSettingRow(id: "setup.basics.passwords", title: "AutoFill", state: Self.passwordsState(system), chevron: true) {}
    let primary = SetupPrimaryButton(title: "Continue") { [weak system] in
      Task { await system?.model.next() }
    }
    super.init(app: app, system: system, title: "Your passwords", subtitle: "Choose who fills them in.", primary: primary)
    passwords.action = { [weak self] in
      guard let self else { return }
      self.managerMenu.toggle(id: "setup.passwordsMenu", choices: Self.passwordChoices(self.system), under: self.passwords)
    }
    start()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func readState() {
    super.readState()
    _ = Self.passwordsState(system)
    _ = system.agents?.passwordsRows(manager: Self.manager(system))?.key
  }

  override func refresh(animation: Animation?) {
    super.refresh(animation: animation)
    passwords.update(Self.passwordsState(system), animation: animation)
    let choice = Self.manager(system)
    let extra = system.agents?.passwordsRows(manager: choice)
    let key = "\(choice)|\(extra?.key ?? "")"
    guard shownRows != key else { return }
    shownRows = key
    var rows: [NSView] = [passwords]
    if let extra {
      rows += extra.make()
    } else if let imported = system.importedPasswords {
      rows.append(SetupText.wrapping("You brought over \(imported.count) passwords from \(imported.source).", size: 13))
    }
    setContent(SetupStack.vertical(rows, spacing: 12), animation: nil)
  }

  /// The password manager picked (`ExtensionDefaults.builtIn` until one is).
  static func manager(_ system: OnboardingSystem) -> String {
    system.extensionDefaults?.shownDefault(.passwordManager) ?? ExtensionDefaults.builtIn
  }

  override func removeFromSuperview() {
    managerMenu.close()
    super.removeFromSuperview()
  }

  static func passwordsState(_ system: OnboardingSystem) -> SetupSettingRow.State {
    let provider = system.extensionDefaults
    // An extension not installed yet installs quietly behind the setup, with no store page (`DefaultExtensionInstalls`):
    // the row shows the pick at once, as it will once it's in (Dew Keychain fills meanwhile).
    let current = provider?.shownDefault(.passwordManager) ?? ExtensionDefaults.builtIn
    let name = provider?.passwordManagerChoices.first { $0.id == current }?.title
    // What fills them in, beside the chevron (`SetupPasswordsRow.value`).
    let value: String
    switch current {
    case ExtensionDefaults.builtIn: value = "Dew Keychain"
    case ExtensionDefaults.off: value = "Off"
    default: value = name ?? "Extension"
    }
    let off = current == ExtensionDefaults.off
    return .init(detail: "", toggle: nil, symbol: off ? "key.slash" : "key", symbolColor: off ? .secondaryLabelColor : .accentMain,
                 value: value)
  }

  private static func passwordChoices(_ system: OnboardingSystem) -> [SetupGlassMenu.Choice] {
    guard let provider = system.extensionDefaults else { return [] }
    let current = provider.shownDefault(.passwordManager)
    return provider.passwordManagerChoices.map { choice in
      let builtIn = choice.id == ExtensionDefaults.builtIn
      // "On this Mac" under a manager whose Mac app is here; Dew Keychain stays as it was, first and plain.
      return SetupGlassMenu.Choice(id: choice.id, title: choice.title, subtitle: builtIn ? nil : choice.subtitle,
                                       icon: builtIn ? nil : choice.icon, logo: builtIn, selected: choice.id == current) {
        provider.setDefaultInSetup(choice.id, kind: .passwordManager)
      }
    }
  }
}
