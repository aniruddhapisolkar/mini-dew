import Foundation

/// The update feeds this copy reads, by the chip it runs on. A build carries the Apple silicon feeds (`SUFeedURL`, and
/// `DewBetaFeedURL` for Nightly updates) and, when Intel builds are published, Intel's (`DewFeedURLX86_64`,
/// `DewBetaFeedURLX86_64`). An Intel Mac reads Intel's; an Apple silicon Mac reads its own, a copy under Rosetta too, so an
/// Intel copy moved to Apple silicon updates to the Apple silicon build (`isTranslated`). A build without Intel feeds
/// reads `SUFeedURL` and `DewBetaFeedURL` everywhere, as before.
public enum UpdateFeeds {
  public static let intelKey = "DewFeedURLX86_64"
  public static let intelBetaKey = "DewBetaFeedURLX86_64"

  /// Intel's feeds: an Intel Mac, and the build carries Intel's stable feed.
  public static func readsIntel(info: [String: Any]?, appleSilicon: Bool) -> Bool {
    !appleSilicon && AppVersion.value(intelKey, in: info) != nil
  }

  /// The stable feed when it isn't `SUFeedURL` (Intel's), else nil: Sparkle then reads `SUFeedURL`.
  public static func stable(info: [String: Any]? = Bundle.main.infoDictionary,
                            appleSilicon: Bool = AppcastFeed.isAppleSilicon) -> String? {
    readsIntel(info: info, appleSilicon: appleSilicon) ? AppVersion.value(intelKey, in: info) : nil
  }

  /// The beta feed for this Mac, if the build has one: Intel's on Intel (none when the build has Intel's stable feed
  /// only), else `DewBetaFeedURL`.
  public static func beta(info: [String: Any]? = Bundle.main.infoDictionary,
                          appleSilicon: Bool = AppcastFeed.isAppleSilicon) -> String? {
    AppVersion.value(readsIntel(info: info, appleSilicon: appleSilicon) ? intelBetaKey : "DewBetaFeedURL", in: info)
  }

  // MARK: The Rosetta crossover

  /// An Intel copy running under Rosetta (on Apple silicon). It reads the Apple silicon feed, whose build of its own
  /// release has its own build number: it has to count as older than that build to move to it.
  public static let isTranslated: Bool = {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
  }()

  /// Sparkle's order of two builds for a translated copy: as `standard` puts them, but the running build (`host`, on the
  /// left) comes before a release of the same build, so that release counts as newer and installs. Only "is it newer?"
  /// asks with the running build on the left; a release's floor (`sparkle:minimumUpdateVersion`) of this build still
  /// takes it.
  public static func translatedOrder(_ a: String, _ b: String, host: String, standard: ComparisonResult) -> ComparisonResult {
    standard == .orderedSame && a == host ? .orderedAscending : standard
  }
}
