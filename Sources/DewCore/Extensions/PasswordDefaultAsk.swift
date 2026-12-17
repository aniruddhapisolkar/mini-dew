import Foundation

/// An extension that turns the browser's own password saving off (`ExtensionsController.passwordSavingControllers`: a
/// password manager making itself the default, from its own setting or as it starts) while Dew Keychain is the default
/// password manager: Dew asks once whether to make it the default instead, as its install's question does
/// (`ExtensionsSystem.handleNewlyInstalledDefaultCandidate`). Either answer is remembered
/// (`ExtensionSettings.passwordDefaultAsked`). One that does it as it comes in was asked by its install's question; one
/// turned down there and doing it later, by its own setting, is asked once more. Any extension is asked, not only the
/// password managers Dew knows by id (`ExtensionDefaults.isKnownPasswordManager`: the pickers' and the hidden list):
/// turning the browser's saving off is what a password manager does to be the default.
public enum PasswordDefaultAsk {
  /// How long after its install's question an extension turning saving off counts as part of that install.
  public static let installWindow: TimeInterval = 60

  public struct Decision: Equatable, Sendable {
    /// The extension to ask about now, if any.
    public var ask: String?
    /// Extensions to remember as asked, with no card: ones their install's question asked about (`installWindow`), and
    /// the default itself while it holds saving off (picked by the install's question, Settings, the card or another
    /// Mac): going back to Dew Keychain later, by any of those, is the person's answer, not a reason to ask.
    public var remember: Set<String>

    public init(ask: String? = nil, remember: Set<String> = []) {
      self.ask = ask
      self.remember = remember
    }
  }

  /// `defaultPasswordManager`: as `ExtensionsSystem.shownDefault` reads it (a pick still installing counts);
  /// `controllers`: the extensions holding
  /// the browser's saving off; `installed`: the extensions Dew lists (one turned off in a profile
  /// holds nothing there: the engine leaves it out);
  /// `installAsked`: when each install's question (this launch) asked.
  public static func decide(controllers: Set<String>, defaultPasswordManager: String, asked: Set<String>, installed: Set<String>,
                            installAsked: [String: Date], now: Date) -> Decision {
    let candidates = controllers.intersection(installed).subtracting(asked)
    guard defaultPasswordManager == ExtensionDefaults.builtIn else {
      return Decision(remember: candidates.intersection([defaultPasswordManager]))
    }
    let atInstall = candidates.filter { id in installAsked[id].map { now.timeIntervalSince($0) < installWindow } ?? false }
    return Decision(ask: candidates.subtracting(atInstall).sorted().first, remember: atInstall)
  }
}
