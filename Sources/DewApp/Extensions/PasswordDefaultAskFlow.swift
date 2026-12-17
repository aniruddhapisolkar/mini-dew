import Foundation
import DewCore

/// An extension that turned the browser's own password saving off while Dew Keychain is the default: a needs-you card
/// asks once whether to make it the default password manager (`PasswordDefaultAsk`; the card is `NeedsYou`'s
/// `.passwordDefault`).
extension ExtensionsSystem {
  /// The card's words for the extension it asks about. An extension Dew doesn't know goes by its store name, which can
  /// be long ("NordPass® Password Manager & Digital Vault"): the line names it once, and its button takes the name only
  /// when it fits beside Not now (every password manager Dew knows does).
  enum PasswordDefaultAskText {
    static let buttonNameLimit = 16
    static func title(_ name: String) -> String { "Use \(name) for passwords?" }
    static func line(_ name: String) -> String {
      "\(name) asked to replace Dew Keychain. Dew stops filling and saving passwords, and pins it to your top bar."
    }
    static func use(_ name: String) -> String { name.count <= buttonNameLimit ? "Use \(name)" : "Use it" }
    static let notNow = "Not now"
  }

  /// Works out whether the card asks, and about which extension: when the extensions holding the browser's saving off
  /// change, the installed list changes, or the default does.
  func passwordDefaultMayAsk() {
    guard controller.isInstalledListCurrent else { return }
    let decision = PasswordDefaultAsk.decide(controllers: controller.passwordSavingControllers,
                                             defaultPasswordManager: shownDefault(.passwordManager),
                                             asked: Set(model.settings.passwordDefaultAsked), installed: Set(model.installed.map(\.id)),
                                             installAsked: passwordInstallAskedAt, now: Date())
    model.notePasswordDefaultAsked(decision.remember)
    if passwordDefaultAsking != decision.ask { passwordDefaultAsking = decision.ask }
    passwordAppCardMayShow()
  }

  /// The name the card gives the extension it asks about (Dew's own for one it knows: "Bitwarden").
  var passwordDefaultAskName: String? { passwordDefaultAsking.flatMap { model.info($0)?.name } }

  /// The card's answer (✕ is Not now): either is remembered, and Use makes it the default as the install's question does.
  func answerPasswordDefaultAsk(_ id: String, use: Bool) {
    guard passwordDefaultAsking == id else { return }
    // The default changed under the card (another Mac's pick, setup, one still installing): that pick stands, and the card goes.
    guard shownDefault(.passwordManager) == ExtensionDefaults.builtIn else { return passwordDefaultMayAsk() }
    model.notePasswordDefaultAsked([id])
    passwordDefaultAsking = nil
    if use { setDefaultPasswordManager(id) }
    passwordDefaultMayAsk()
  }
}
