import Foundation
import Observation

/// Settings › AI › Auto mode's Configure sheet › "Let auto mode decide sites": the same setting a chat's site card
/// sets, so it can be set here too. Off unless
/// the person turns it on, there or with "Let auto mode decide sites from now on" in a site card's Allow ⌄ menu
/// (`AutoMode.sitesItem`). With it on, in a chat in auto mode, a site card goes to auto mode first, never in a chat
/// that holds what the person read.
///
/// Per Mac, as auto mode and its sign-ins are, sealed as they are (`DewAgentAutoModeSeal`, its own token): an "on" written
/// outside Dew (`defaults write`, an agent's shell) reads as off. The seal is checked once (`installSeal`, at the
/// backend's start); turning it off deletes the token, so a copied digest never holds again. No `dew settings` key sets
/// it, and the switch and the card's item refuse another agent's input (`AgentInput`).
public enum DewAgentSiteSettings {
  public static let autoDecideKey = "DewAgentAutoSites"
  public static let autoDecideSealKey = "DewAgentAutoSitesSeal"
  @MainActor public static var store: UserDefaults = .standard
  @MainActor public internal(set) static var seal: DewAgentAutoModeSeal?
  /// The stored "on" is Dew's own: sealed when it was read at `installSeal`, or turned on here since.
  @MainActor private static var sealedOn = false

  /// Bumped on every change, so a view or a chat chip that read `autoDecide` draws again (`@Observable`).
  @MainActor @Observable public final class Changes {
    public internal(set) var count = 0
  }
  @MainActor public static let changes = Changes()

  @MainActor public static var autoDecide: Bool {
    get {
      _ = changes.count
      return store.bool(forKey: autoDecideKey) && sealedOn
    }
    set {
      store.set(newValue, forKey: autoDecideKey)
      if newValue, let seal {
        let digest = seal.turnOn()
        store.set(digest, forKey: autoDecideSealKey)
        // A Keychain that won't take the token: "on" reads as off.
        sealedOn = digest != nil
      } else {
        seal?.turnOff()
        store.removeObject(forKey: autoDecideSealKey)
        sealedOn = false
      }
      changes.count += 1
    }
  }

  /// Checks the stored "on" against `seal`, once the store and the Keychain are at hand (`BackendWiring`).
  @MainActor public static func installSeal(_ seal: DewAgentAutoModeSeal) {
    self.seal = seal
    sealedOn = store.bool(forKey: autoDecideKey) && seal.holds(store.string(forKey: autoDecideSealKey))
    changes.count += 1
  }
}
