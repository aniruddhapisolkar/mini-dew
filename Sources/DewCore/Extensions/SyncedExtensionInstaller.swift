import Foundation

/// Installs the account's extensions this Mac hasn't got (`ExtensionsModel.syncedInstallsWanted`, live sync's `webext`
/// records), one at a time, as the import's are (`DefaultExtensionInstaller`: a real store install of the store's
/// current version, nothing opening). The person's install on another Mac is the consent, as the import's tick is.
///
/// One that doesn't come in:
/// - for good (`isLasting`: not on the store, Chrome refused its manifest, blocklisted): not tried again until its record
///   changes (`ExtensionsModel.markWontInstall`);
/// - for now (the store unreachable, a download interrupted, a timeout, Chrome's other answers): tried again by the hourly
///   retry and at the next launch (`start(retrying: true)`), not at every row that comes in meanwhile. A retry that
///   lands while a run is under way runs once that one ends.
/// The account's data closing (or Dew quitting) stops a run there: the rest wait for the next launch.
@MainActor
public final class SyncedExtensionInstaller {
  public let model: ExtensionsModel
  private let makeStore: @MainActor () -> any WebStoreInstalling
  /// Off under automation (an E2E run turns it on).
  public var isEnabled: @MainActor () -> Bool = { true }
  public var now: @MainActor () -> Date = Date.init
  /// After a run in which some came in: their ids (the app's toast).
  public var didLand: @MainActor ([String]) -> Void = { _ in }
  /// A run left some for now: the app calls `start(retrying: true)` an hour on.
  public var scheduleRetry: @MainActor () -> Void = {}
  /// The run under way (tests wait on it).
  public private(set) var run: Task<Void, Never>?
  /// How long one that failed for now waits.
  public nonisolated static let retryInterval: TimeInterval = 3600
  private var again = false
  private var retryAfterRun = false
  /// The ones that failed for now, and when.
  private var failures: [String: Date] = [:]

  public init(model: ExtensionsModel, store: @escaping @MainActor () -> any WebStoreInstalling) {
    self.model = model
    self.makeStore = store
  }

  /// Installs what's wanted. `retrying`: the launch's look and the hourly retry, which try again what failed for now.
  public func start(retrying: Bool = false) {
    guard isEnabled() else { return }
    if run != nil {
      if retrying { retryAfterRun = true } else { again = true }
      return
    }
    if retrying { failures = [:] }
    guard !wanted().isEmpty else { return }
    run = Task { [weak self] in await self?.installAll() }
  }

  private func installAll() async {
    let store = makeStore()
    var tried = Set<String>()
    var landed: [String] = []
    var retry = false
    repeat {
      again = false
      for id in wanted() where !tried.contains(id) {
        tried.insert(id)
        let installer = DefaultExtensionInstaller(id: id, name: model.settings.account[id]?.name ?? id, store: store)
        switch await installer.install() {
        case .installed:
          landed.append(id)
        case .failed(let reason):
          if ImportExtensionInstaller.stoppingResults.contains(reason) {
            run = nil
            retryAfterRun = false
            return
          }
          if Self.isLasting(reason) {
            model.markWontInstall(id)
          } else {
            failures[id] = now()
            retry = true
          }
        case .declined, .idle, .installing:
          failures[id] = now()
          retry = true
        }
      }
    } while again
    run = nil
    if !landed.isEmpty { didLand(landed) }
    if retryAfterRun {
      retryAfterRun = false
      start(retrying: true)
    } else if retry {
      scheduleRetry()
    }
  }

  /// What to install now: the wanted ones, but one that failed for now within the retry interval.
  private func wanted() -> [String] {
    let cutoff = now().addingTimeInterval(-Self.retryInterval)
    return model.syncedInstallsWanted.filter { (failures[$0] ?? .distantPast) <= cutoff }
  }

  /// A failure that another try won't change: the store has no such extension, Chrome refuses its manifest (one asking
  /// for what this engine doesn't support, an MV2 one), or it's blocklisted. Anything else (the store unreachable, a
  /// download interrupted, a timeout, an answer Dew doesn't know) is for now.
  public nonisolated static func isLasting(_ reason: String) -> Bool {
    let r = reason.lowercased()
    return ["not on the store", "manifest file is invalid", "blocklist", "blacklist", "malware", "manifest version"].contains { r.contains($0) }
  }
}
