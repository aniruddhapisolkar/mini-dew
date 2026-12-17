import Foundation
import Observation

/// What the import's installs need from the engine and the store (the app: the engine's extensions controller and
/// `WebStoreManifest.fetch`; tests: a fake).
@MainActor public protocol WebStoreInstalling: AnyObject {
  /// A Web Store install with nothing shown (`ExtensionsController.installFromWebStore`).
  func install(_ id: String, manifest: String, name: String) async -> (installed: Bool, result: String)
  /// The store's current version's manifest.
  func currentManifest(_ id: String) async -> WebStoreManifest.Lookup
  /// A manifest's permission lines in Chrome's words (`ExtensionPermissionMessages`); nil when it can't say.
  func permissionWarnings(forManifest manifest: String) async -> [String]?
  /// Whether it's in now (an install the engine stopped waiting for can still land).
  func isInstalled(_ id: String) async -> Bool
}

public extension WebStoreInstalling {
  func isInstalled(_ id: String) async -> Bool { false }
}

/// Where one imported extension is.
public enum ImportExtensionState: Equatable, Sendable {
  case waiting
  case adding
  case added
  /// The store's current version asks for more than the person's copy did (`lines`, in Chrome's words, the new ones;
  /// none when it can't tell which): Dew's prompt asks once the others are in.
  case needsApproval([String])
  /// Its prompt was answered no.
  case declined
  /// The store has no extension by that id.
  case notOnStore
  /// The store couldn't be reached (or the install failed another way): its store page was opened instead.
  case storePage
  /// Dew's account closed (or Dew quit) before it came in: the import stopped there.
  case stopped

  public var isSettled: Bool {
    switch self {
    case .added, .declined, .notOnStore, .storePage, .stopped: return true
    case .waiting, .adding, .needsApproval: return false
    }
  }
}

/// Installs an import's Web Store extensions by themselves, one at a time, as real store installs (they update from the
/// store), with nothing opening and nothing asking: the import's Extensions tick is the consent.
///
/// Each goes to the store's install call with the manifest of the person's copy. Chrome installs the store's current
/// version when it asks for no permission that copy didn't (an older copy is fine). When it asks for more, Chrome
/// refuses ("Manifest file is invalid"): the current version's manifest is read from the store, and what it asks for
/// beyond the copy (Chrome's lines for each) goes to Dew's prompt, after the others are in; Allow installs it.
/// Not on the store: left out of what's shown (`shown`). The store unreachable (or another failure): its store page opens, the old path, and
/// once the store is unreachable the rest go straight to theirs (each try would wait out the store page and the fetch).
/// The engine answering that the account closed (or Dew is quitting) stops it there: nothing opens, `onFinished` isn't
/// called (the account it was for is gone).
@MainActor
@Observable
public final class ImportExtensionInstaller {
  public struct Item: Identifiable, Equatable, Sendable {
    public var ext: ImportedExtension
    public var state: ImportExtensionState
    /// Where it lands: on everywhere, or off (as in the other browser). A password manager or ad blocker already
    /// picked as Dew's lands on even when it was off (`willInstall`'s answer).
    public var landsOn: Bool
    public var id: String { ext.id }
    public init(ext: ImportedExtension, state: ImportExtensionState) {
      self.ext = ext
      self.state = state
      landsOn = ext.isEnabled
    }
  }

  public private(set) var items: [Item]
  public private(set) var isRunning = false
  public private(set) var isFinished = false
  /// Why it stopped short (`stoppingResults`): "account closed", "quitting".
  public private(set) var stopReason: String?
  /// Stopped by Dew quitting (or the engine going away): what's left stays written down and the next launch installs it
  /// (`PendingExtensionInstalls`). An account closing drops it instead.
  public var resumesLater: Bool { stopReason == "quitting" || stopReason == "engine gone" }
  /// The store couldn't be reached once: the rest go to their store pages without trying.
  public private(set) var storeUnreachable = false
  /// The engine's answers that end the run: the account's profile closed under it (or its data, before the call reached
  /// the engine), or Dew is quitting.
  public static let stoppingResults: Set<String> = ["account closed", "account data closed", "quitting", "engine gone"]

  /// What the person sees: one the store has no extension by that id can't come over, so it gets no row, isn't counted
  /// and isn't named (it drops out once the store says so).
  public var shown: [Item] { items.filter { $0.state != .notOnStore } }
  public var total: Int { shown.count }
  public var addedCount: Int { items.filter { $0.state == .added }.count }
  /// Gone past the first try (added, waiting for the person's OK, or not coming): "Adding 3 of 6…" counts these.
  public var handledCount: Int { shown.filter { $0.state != .waiting && $0.state != .adding }.count }
  /// What didn't come that the end toast names: the ones whose store page opened. A denied prompt is the person's own
  /// answer, and a run cut off by the account closing or Dew quitting never reaches the toast (`stop`).
  public var notAdded: [Item] { shown.filter { $0.state == .storePage } }
  /// Still to install: not tried yet, under way, waiting for the person's OK, or cut off by the account closing or Dew
  /// quitting (what a later launch picks up).
  public var unfinished: [Item] { items.filter { !$0.state.isSettled || $0.state == .stopped } }
  public var awaitingApproval: [Item] {
    items.filter { if case .needsApproval = $0.state { return true } else { return false } }
  }

  @ObservationIgnored let store: any WebStoreInstalling
  /// Before its install: the app sets where it lands and whether it becomes a default; true when it lands on.
  @ObservationIgnored public var willInstall: @MainActor (ImportedExtension) -> Bool = { $0.isEnabled }
  /// Before its first install (the store's, or its store page when the store can't be reached): the app puts its own
  /// data from the other browser in place (`ImportExtensionDataSeeder.seed`), so its first run finds it.
  @ObservationIgnored public var prepare: @MainActor (ImportedExtension) async -> Void = { _ in }
  /// It's in.
  @ObservationIgnored public var didInstall: @MainActor (ImportedExtension) -> Void = { _ in }
  /// It won't come in from here (`storePage`: its page was opened, where the person adds it).
  @ObservationIgnored public var didNotInstall: @MainActor (_ ext: ImportedExtension, _ storePage: Bool) -> Void = { _, _ in }
  /// Dew's prompt for what the current version asks for beyond the person's copy: true on Allow.
  @ObservationIgnored public var askApproval: @MainActor (ImportedExtension, [String]) async -> Bool = { _, _ in false }
  @ObservationIgnored public var openStorePage: @MainActor (String) -> Void = { _ in }
  @ObservationIgnored public var onFinished: @MainActor () -> Void = {}

  public init(extensions: [ImportedExtension], store: any WebStoreInstalling) {
    self.items = extensions.map { Item(ext: $0, state: .waiting) }
    self.store = store
  }

  public func run() async {
    guard !isRunning, !isFinished else { return }
    isRunning = true
    var approvals: [(index: Int, manifest: String)] = []
    for index in items.indices {
      if let current = await installCopy(index) { approvals.append((index, current)) }
      if isStopped { return }
    }
    for (index, current) in approvals {
      guard case .needsApproval(let lines) = items[index].state else { continue }
      let ext = items[index].ext
      guard await askApproval(ext, lines) else {
        items[index].state = .declined
        didNotInstall(ext, false)
        continue
      }
      items[index].state = .adding
      await install(index, manifest: current)
      if isStopped { return }
    }
    isRunning = false
    isFinished = true
    onFinished()
  }

  private var isStopped = false

  /// The engine's account closed (or it's quitting): what's left stays out, quietly.
  private func stop(_ reason: String) {
    isStopped = true
    stopReason = reason
    for i in items.indices where !items[i].state.isSettled {
      items[i].state = .stopped
      didNotInstall(items[i].ext, false)
    }
    isRunning = false
    isFinished = true
  }

  /// The first try, with the person's copy; returns the current manifest when the person's OK is needed for it.
  private func installCopy(_ index: Int) async -> String? {
    let ext = items[index].ext
    items[index].state = .adding
    items[index].landsOn = willInstall(ext)
    await prepare(ext)
    if storeUnreachable {
      fallBackToStorePage(index)
      return nil
    }
    var refusedForMore = ext.manifest == nil
    if let manifest = ext.manifest {
      let answer = await store.install(ext.id, manifest: manifest, name: ext.name)
      if answer.installed || answer.result.contains("already installed") {
        added(index)
        return nil
      }
      if Self.stoppingResults.contains(answer.result) {
        stop(answer.result)
        return nil
      }
      refusedForMore = answer.result.localizedCaseInsensitiveContains("manifest file is invalid")
    }
    switch await store.currentManifest(ext.id) {
    case .notOnStore:
      items[index].state = .notOnStore
      didNotInstall(ext, false)
      return nil
    case .unreachable:
      storeUnreachable = true
      await fallBackToStorePageUnlessIn(index)
      return nil
    case .manifest(let current):
      guard refusedForMore, let wanted = await store.permissionWarnings(forManifest: current) else {
        await fallBackToStorePageUnlessIn(index)
        return nil
      }
      var had: [String] = []
      if let copy = ext.manifest { had = await store.permissionWarnings(forManifest: copy) ?? [] }
      // Chrome refused the copy, so the current version asks for more even when no new line shows here (a permission
      // worded the same, or one the lines don't cover): the prompt asks all the same, never an install unasked.
      items[index].state = .needsApproval(wanted.filter { !had.contains($0) })
      return current
    }
  }

  private func install(_ index: Int, manifest: String) async {
    let ext = items[index].ext
    let answer = await store.install(ext.id, manifest: manifest, name: ext.name)
    if answer.installed || answer.result.contains("already installed") {
      added(index)
    } else if Self.stoppingResults.contains(answer.result) {
      stop(answer.result)
    } else {
      await fallBackToStorePageUnlessIn(index)
    }
  }

  /// An install the engine stopped waiting for can land meanwhile (the store said it was installing): then it's in,
  /// with no store page.
  private func fallBackToStorePageUnlessIn(_ index: Int) async {
    if await store.isInstalled(items[index].ext.id) {
      added(index)
    } else {
      fallBackToStorePage(index)
    }
  }

  private func added(_ index: Int) {
    items[index].state = .added
    didInstall(items[index].ext)
  }

  private func fallBackToStorePage(_ index: Int) {
    items[index].state = .storePage
    didNotInstall(items[index].ext, true)
    openStorePage(items[index].ext.id)
  }
}
