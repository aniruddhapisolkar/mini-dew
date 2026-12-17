import Foundation

/// The oldest build Dew's server answers (`GET /v1/app`'s `minBuild`, set with `updates:setMinBuild`; server
/// `lib/minBuild.ts`), and what this Dew does about it:
/// - at or above it, or no answer: nothing (offline, the server down: Dew works as ever);
/// - below it with no update downloaded: the update downloads, as Check for updates does (`download`); Dew stays usable;
/// - below it with the update downloaded and installable here: "Update Dew to keep using it" blocks (`block`) until
///   it's installed or Dew quits.
/// Never a block without a downloaded update this copy can install, so no setting can leave a Dew with nothing to do.
public enum MinimumBuild {
  public enum Step: Equatable, Sendable {
    case none
    case download
    case block
  }

  /// `currentBuild`: this copy's build, nil for a local build or test run (never held back). `minBuild`: the server's
  /// latest answer this launch. `updateReady`: Sparkle has an update downloaded. `canInstall`: it can be installed here
  /// without an administrator (updates on, a copy Sparkle can replace in a folder this user can write). `triedAtLaunch`:
  /// this launch came after "Update Dew" was chosen on this same build (the install didn't take): no block this launch.
  public static func step(currentBuild: Int?, minBuild: Int?, updateReady: Bool, canInstall: Bool, triedAtLaunch: Bool) -> Step {
    guard let currentBuild, let minBuild, currentBuild < minBuild else { return .none }
    return updateReady && canInstall && !triedAtLaunch ? .block : .download
  }

  /// Where "Update Dew" (or Quit) on the block is remembered: the build it was chosen on.
  public static let triedKey = "DewMinimumBuildTriedOnBuild"

  /// Whether this launch follows a choice on the block made on this same build; a mark from another build goes.
  public static func triedAtLaunch(currentBuild: Int?, defaults: UserDefaults) -> Bool {
    let tried = defaults.object(forKey: triedKey) as? Int
    guard let tried else { return false }
    if tried != currentBuild { defaults.removeObject(forKey: triedKey) }
    return tried == currentBuild
  }
}

/// Asks the server for its minimum at launch, hourly, and as soon as any request comes back refused for this build
/// (`DewMinimumBuildRefusal`), and calls `changed` after each answer. A failed ask keeps what this launch last heard
/// (nothing, at first): it never invents a minimum.
@MainActor
public final class MinimumBuildCheck {
  public static let interval: Duration = .seconds(60 * 60)

  /// The server's latest answer this launch.
  public private(set) var minBuild: Int?
  public var changed: () -> Void = {}

  private let fetch: @Sendable () async throws -> Int?
  private let sleep: @Sendable (Duration) async throws -> Void
  private var timer: Task<Void, Never>?
  private var observer: (any NSObjectProtocol)?
  /// Asks made, and the latest whose answer counted: an earlier ask that answers after a later one is ignored.
  private var asks = 0
  private var applied = 0

  public init(fetch: @escaping @Sendable () async throws -> Int?,
              sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
    self.fetch = fetch
    self.sleep = sleep
  }

  public func start() {
    guard timer == nil else { return }
    observer = NotificationCenter.default.addObserver(forName: DewMinimumBuildRefusal.notification, object: nil, queue: .main) { [weak self] note in
      let minBuild = note.userInfo?["minBuild"] as? Int
      MainActor.assumeIsolated { self?.refused(minBuild: minBuild) }
    }
    let sleep = self.sleep
    timer = Task { [weak self] in
      await self?.refresh()
      while !Task.isCancelled {
        do { try await sleep(Self.interval) } catch { return }
        await self?.refresh()
      }
    }
  }

  public func stop() {
    timer?.cancel()
    timer = nil
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
  }

  /// Asks now. Of asks that overlap, the latest one's answer counts.
  public func refresh() async {
    asks += 1
    let ask = asks
    // Not `try?`: it would fold the server's null (no minimum) into a failed ask.
    let answer: Int?
    do { answer = try await fetch() } catch { return }
    guard ask > applied else { return }
    applied = ask
    minBuild = answer
    changed()
  }

  /// An answer got elsewhere (a watcher's ask while an alert is up) counts as the latest.
  public func take(_ answer: Int?) {
    applied = asks
    minBuild = answer
    changed()
  }

  /// A request was refused for this build: the minimum it named counts at once (the route itself may be refused when
  /// `GET /v1/app` isn't), and the server is asked again.
  func refused(minBuild refusedAt: Int?) {
    if let refusedAt {
      applied = asks  // newer than any ask still on its way
      if refusedAt != minBuild {
        minBuild = refusedAt
        changed()
      }
    }
    Task { await refresh() }
  }
}
