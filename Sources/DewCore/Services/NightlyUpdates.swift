import Foundation

/// Settings › General "Nightly updates": the beta feed (a new build every 3 hours) instead of the stable one (one a
/// day, phased). Only builds that carry a beta feed (`DewBetaFeedURL`, from `DEW_UPDATE_BETA_FEED_URL`) offer it;
/// without one the app reads `SUFeedURL` as before and shows no switch. App-wide, in the standard defaults (where
/// Sparkle keeps its own), not per profile.
///
/// Off unless set otherwise; an install that stored a value keeps it (earlier builds started new installs on
/// nightly). The server can move a Mac to either feed
/// (`updateChannel` in the account's answer), but only while nobody on this Mac has flipped
/// the switch themselves (`chosenKey`). Installs from before the marker count as not chosen. Turning it off while a
/// newer nightly is installed waits for stable to pass it (Sparkle never downgrades).
public enum NightlyUpdates {
  public static let key = "DewNightlyUpdates"
  /// Someone flipped the switch in Settings on this Mac: the server's channel no longer moves it.
  public static let chosenKey = "DewNightlyUpdatesChosen"
  /// Posted when the switch changes (`AppUpdater` checks the other feed).
  public static let didChange = Notification.Name("DewNightlyUpdatesDidChange")

  /// The beta feed this build carries for this Mac's chip, if any (`UpdateFeeds`).
  public static func betaFeedURL(info: [String: Any]? = Bundle.main.infoDictionary,
                                 appleSilicon: Bool = AppcastFeed.isAppleSilicon) -> String? {
    UpdateFeeds.beta(info: info, appleSilicon: appleSilicon)
  }

  /// The build offers the switch on this Mac.
  public static func isAvailable(info: [String: Any]? = Bundle.main.infoDictionary,
                                 appleSilicon: Bool = AppcastFeed.isAppleSilicon) -> Bool {
    betaFeedURL(info: info, appleSilicon: appleSilicon) != nil
  }

  /// The switch: off when nothing is stored (stored then, so it reads the same for the rest of the launch).
  @discardableResult
  public static func isOn(defaults: UserDefaults = .standard) -> Bool {
    if let stored = defaults.object(forKey: key) as? Bool { return stored }
    defaults.set(false, forKey: key)
    return false
  }

  /// Someone's own flip (Settings): stored, and the server's channel stops moving this Mac.
  public static func set(_ on: Bool, defaults: UserDefaults = .standard) {
    defaults.set(true, forKey: chosenKey)
    store(on, defaults: defaults)
  }

  /// Someone on this Mac chose the feed themselves.
  public static func isChosen(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: chosenKey) }

  /// The server's channel from the account's answer (`DewUser.updateChannel`): "nightly" turns the switch on and
  /// "stable" off, unless someone here chose. Nil or anything else moves nothing. True when the switch changed.
  @discardableResult
  public static func applyServerChannel(_ channel: String?, defaults: UserDefaults = .standard) -> Bool {
    guard !isChosen(defaults: defaults) else { return false }
    let on: Bool
    switch channel {
    case "nightly": on = true
    case "stable": on = false
    default: return false
    }
    return store(on, defaults: defaults)
  }

  @discardableResult
  private static func store(_ on: Bool, defaults: UserDefaults) -> Bool {
    guard isOn(defaults: defaults) != on else { return false }
    defaults.set(on, forKey: key)
    NotificationCenter.default.post(name: didChange, object: nil)
    return true
  }

  /// The feed Sparkle should read instead of `SUFeedURL`: the beta one when the switch is on, else the stable one when
  /// it isn't `SUFeedURL` (Intel's, on an Intel Mac), else nil.
  public static func feedURL(info: [String: Any]? = Bundle.main.infoDictionary, defaults: UserDefaults = .standard,
                             appleSilicon: Bool = AppcastFeed.isAppleSilicon) -> String? {
    if let beta = betaFeedURL(info: info, appleSilicon: appleSilicon), isOn(defaults: defaults) { return beta }
    return UpdateFeeds.stable(info: info, appleSilicon: appleSilicon)
  }
}
