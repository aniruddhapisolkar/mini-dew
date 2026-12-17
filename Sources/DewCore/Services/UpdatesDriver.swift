import Foundation

/// Runtime driver backed by `DewUpdates.framework` (Sparkle 2 + ServiceManagement), loaded lazily via
/// `DewUpdatesLoader.loadFactory()` so pre-main dyld never maps `Sparkle.framework` or `ServiceManagement.framework`.
@MainActor
public protocol AppUpdaterDriver: AnyObject {
  var readyVersion: String? { get }
  var onUpdateReady: ((String) -> Void)? { get set }
  var onUpdateLost: (() -> Void)? { get set }
  /// The Update ready card's state (`ReadyUpdateFlow`): Restarting…, Downloading…, Couldn't download, and Check for
  /// updates' answers.
  var cardState: UpdateCardState { get }
  /// The version the card is shown for: the ready update's, or while a newer build downloads, the one it replaced.
  var cardVersion: String? { get }
  var onCardState: ((UpdateCardState) -> Void)? { get set }
  var onRestartToUpdate: (() -> Void)? { get set }
  /// Someone asked (Check for updates) and the answer is in the card: bring it into sight (a main window in front, its
  /// hidden sidebar held out for a while).
  var revealCard: () -> Void { get set }

  func start()
  func checkForUpdates()
  func restartToUpdate()
  /// Try again on the card's "Couldn't download" or "Couldn't check".
  func tryAgain()
  /// "You're up to date" or "Couldn't check" had its time (`UpdateCardState.answerTime`).
  func answerSeen()
}

public protocol DewUpdatesDriverFactory: AnyObject, Sendable {
  @MainActor func makeUpdater() -> any AppUpdaterDriver
  @MainActor func runLatestUpdateAndExit() -> Never
}

/// Lazily loads `DewUpdates.framework` from `Dew.app/Contents/Frameworks` (or alongside `DewCore.framework` under xctest).
@MainActor
public enum DewUpdatesLoader {
  private final class BundleAnchor {}
  private static var cachedFactory: (any DewUpdatesDriverFactory)?
  private static var attemptedLoad = false

  public static func loadFactory() -> (any DewUpdatesDriverFactory)? {
    if let cachedFactory { return cachedFactory }
    if attemptedLoad { return nil }
    attemptedLoad = true
    if let factory = instantiateFactory() {
      cachedFactory = factory
      return factory
    }
    let candidates = candidateFrameworkURLs()
    for url in candidates {
      guard FileManager.default.fileExists(atPath: url.path),
            let bundle = Bundle(url: url) else { continue }
      do {
        try bundle.loadAndReturnError()
      } catch {
        NSLog("Dew: couldn't load DewUpdates.framework at %@: %@", url.path, String(describing: error))
        continue
      }
      if let factory = instantiateFactory() {
        cachedFactory = factory
        return factory
      }
      NSLog("Dew: loaded DewUpdates.framework at %@ but DewUpdatesFactory did not resolve (cls=%@)",
            url.path, String(describing: NSClassFromString("DewUpdatesFactory")))
    }
    NSLog("Dew: DewUpdates.framework unavailable (tried: %@)", candidates.map(\.path).joined(separator: ", "))
    return nil
  }

  private static func instantiateFactory() -> (any DewUpdatesDriverFactory)? {
    guard let cls = NSClassFromString("DewUpdatesFactory") as? NSObject.Type else { return nil }
    return cls.init() as? any DewUpdatesDriverFactory
  }

  private static func candidateFrameworkURLs() -> [URL] {
    var urls: [URL] = []
    if let frameworks = Bundle.main.privateFrameworksURL {
      urls.append(frameworks.appendingPathComponent("DewUpdates.framework", isDirectory: true))
    }
    let sibling = Bundle(for: BundleAnchor.self).bundleURL
      .deletingLastPathComponent()
      .appendingPathComponent("DewUpdates.framework", isDirectory: true)
    if !urls.contains(sibling) { urls.append(sibling) }
    return urls
  }
}
