import Foundation

/// Extensions the person lets agents debug. Agents use an extension's frames in a page and its pages
/// (`ExtensionFrames`) only as the person allows that extension (its own pages' site, per agent;
/// `AgentGrantStore.extensionsAllowed`); its content-script world, and its frames and pages as a `dew cdp` client's,
/// only for an extension the person loaded themselves (unpacked) and turned on in its menu in Extensions (⌥E) › Let
/// agents debug. Never a store install, never a password manager, never turned on by an agent or by Dew. Kept in
/// `ExtensionSettings.agentDebugIDs` (this Mac's, not synced) and checked against the engine's list every time: one
/// that stops being unpacked, or goes, is off.
public enum AgentDebugExtensions {
  /// What an agent's click on the menu item hears (`AgentInput.refused`).
  public static let personOnly = "Only you can let agents debug an extension."

  /// Words in an extension's name or description that make it a password manager here (letters and digits only, lower
  /// case): every store manager says "password" in its name or description; the rest are managers' names an unpacked
  /// build may go by alone ("Bitwarden"). Wide on purpose: an extension about passwords that isn't a manager can't be
  /// opened to agents either.
  static let passwordWords = ["password", "passkey", "keepass", "bitwarden", "dashlane", "lastpass", "nordpass", "protonpass",
                              "roboform", "enpass", "1password"]

  /// A password manager, by id (`ExtensionDefaults.isKnownPasswordManager`: the pickers' and the hidden list, which an
  /// unpacked build setting the manager's `key` has too), by being the one picked in Settings › Password manager
  /// (`chosen`), or by its words.
  public static func isPasswordManager(_ info: ExtensionInfo, chosen: String) -> Bool {
    if ExtensionDefaults.isKnownPasswordManager(info.id) || chosen == info.id { return true }
    let text = (info.name + " " + info.description).lowercased().filter { $0.isLetter || $0.isNumber }
    return passwordWords.contains { text.contains($0) }
  }

  /// Whether the person may let agents debug it: loaded from a folder (Chromium's unpacked location), not a manager.
  public static func isEligible(_ info: ExtensionInfo, chosenPasswordManager: String) -> Bool {
    info.isUnpacked && !isPasswordManager(info, chosen: chosenPasswordManager)
  }

  /// The ids agents may debug now: those turned on (`ids`) that are installed and still eligible.
  public static func opened(_ ids: [String], installed: [ExtensionInfo], chosenPasswordManager: String) -> Set<String> {
    Set(ids.filter { id in installed.first { $0.id == id }.map { isEligible($0, chosenPasswordManager: chosenPasswordManager) } ?? false })
  }

  /// The ids the person could turn on (`isEligible`), on or not: a refusal at one of them says where the switch is.
  public static func eligible(installed: [ExtensionInfo], chosenPasswordManager: String) -> Set<String> {
    Set(installed.filter { isEligible($0, chosenPasswordManager: chosenPasswordManager) }.map(\.id))
  }
}
