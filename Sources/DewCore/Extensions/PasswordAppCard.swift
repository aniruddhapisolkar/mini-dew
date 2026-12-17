import Foundation

/// The needs-you card for a password manager whose extension fills only through its Mac app, and whose app must allow
/// Dew first (`ExtensionDefaults.KnownExtension.appDownload`: Enpass, which trusts browsers from its own list). While it
/// is the default and its extension is in, the card says what to do on this Mac: get the app, or open it and allow Dew
/// when it asks. Each card is ended here on its own (`ExtensionSettings.passwordAppCardDismissed`, `key`): Not now on
/// Get still lets Connect show once the app is in; Done on Connect ends it for good.
public enum PasswordAppCard {
  public enum Stage: String, Equatable, Sendable {
    /// Its Mac app isn't on this Mac: Get <name>.
    case getApp
    /// Its Mac app is here: Open <name>, and allow Dew when it asks.
    case connect
  }

  /// `current`: the default password manager as committed (a pick still installing isn't one yet);
  /// `extensionInstalled`: its extension is in Dew's list and on; `appFound`: its Mac app resolves on this Mac;
  /// `dismissed`: the cards ended here (`key`).
  public static func decide(current: String, extensionInstalled: Bool, appFound: Bool, dismissed: Set<String>) -> Stage? {
    guard let known = ExtensionDefaults.passwordManagers.first(where: { $0.id == current }), known.appDownload != nil,
          extensionInstalled else { return nil }
    let stage: Stage = appFound ? .connect : .getApp
    // Done on Connect ends the Get card too: the app was here.
    guard !dismissed.contains(key(current, stage)), !dismissed.contains(key(current, .connect)) else { return nil }
    return stage
  }

  /// How an ended card is kept: "<extension id>.<stage>".
  public static func key(_ id: String, _ stage: Stage) -> String { "\(id).\(stage.rawValue)" }
}
