import Foundation

/// Settings › AI › Auto mode's Configure sheet › "Let auto mode allow sign-ins": off unless the person turns it on.
/// With it on, auto mode may answer a sign-in card, strictly on the person's own words,
/// and Touch ID is skipped for that sign-in. Per Mac, as auto mode is: a trust setting doesn't switch on from another
/// device. Only the person turns it on, so its "on" is sealed as auto mode's is (`DewAgentAutoModeSeal`, its own token):
/// an "on" written outside Dew (`defaults write`, an agent's shell) reads as off. The seal is checked once
/// (`installSeal`, at the backend's start); turning it off deletes the token, so a copied digest never holds again.
public enum DewAgentSignInSettings {
  public static let autoAllowKey = "DewAgentAutoSignIns"
  public static let autoAllowSealKey = "DewAgentAutoSignInsSeal"
  /// The person answered the sign-in card's "Let auto mode allow sign-ins you ask for?" (`offersAutoAllow`): flipped its
  /// switch or pressed its ✕. Per Mac, as the switch is.
  public static let autoOfferAnsweredKey = "DewAgentAutoSignInsOfferAnswered"
  @MainActor public static var store: UserDefaults = .standard
  @MainActor public internal(set) static var seal: DewAgentAutoModeSeal?
  /// The stored "on" is Dew's own: sealed when it was read at `installSeal`, or turned on here since.
  @MainActor private static var sealedOn = false

  @MainActor public static var autoAllow: Bool {
    get { store.bool(forKey: autoAllowKey) && sealedOn }
    set {
      store.set(newValue, forKey: autoAllowKey)
      if newValue, let seal {
        let digest = seal.turnOn()
        store.set(digest, forKey: autoAllowSealKey)
        // A Keychain that won't take the token: "on" reads as off.
        sealedOn = digest != nil
      } else {
        seal?.turnOff()
        store.removeObject(forKey: autoAllowSealKey)
        sealedOn = false
      }
    }
  }

  /// The sign-in card offers the switch while it's off and the person
  /// has never answered the offer. Once they have (its switch, or its ✕), it never shows again; Settings keeps the switch.
  /// An agent writing the key only hides an offer, never turns anything on.
  @MainActor public static var offersAutoAllow: Bool { !autoAllow && !store.bool(forKey: autoOfferAnsweredKey) }

  /// The offer's question, and what hovering its switch and its ✕ says.
  public static let offerText = "Let auto mode allow sign-ins you ask for?"
  public static let switchSubtitle = "Only when you ask in your own words. Skips Touch ID. Email, banks, health and government sites always ask."
  public static let offerDismissHelp = "Don't ask again"

  /// The offer's switch, flipped by the person: sets Settings' switch, as Settings does (from the next sign-in; the card
  /// still needs its own Allow), and answers the offer for good. Another agent's flip is refused (`AgentInput`), and false.
  @MainActor @discardableResult public static func setFromOffer(_ on: Bool) -> Bool {
    if AgentInput.refuse("Only you can let auto mode allow sign-ins.") { return false }
    autoAllow = on
    store.set(true, forKey: autoOfferAnsweredKey)
    return true
  }

  /// The offer's ✕: answers it for good, the switch left as it is. Another agent's press is refused, and false.
  @MainActor @discardableResult public static func dismissOffer() -> Bool {
    if AgentInput.refuse("Only you can answer this.") { return false }
    store.set(true, forKey: autoOfferAnsweredKey)
    return true
  }

  /// Checks the stored "on" against `seal`, once the store and the Keychain are at hand (`BackendWiring`).
  @MainActor public static func installSeal(_ seal: DewAgentAutoModeSeal) {
    self.seal = seal
    sealedOn = store.bool(forKey: autoAllowKey) && seal.holds(store.string(forKey: autoAllowSealKey))
  }
}
